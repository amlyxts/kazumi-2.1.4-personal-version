import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart';
import 'package:kazumi/services/flaresolverr/flaresolverr_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/utils/http_headers.dart';
import 'package:kazumi/webview/webview_env.dart';
import 'package:webview_windows/webview_windows.dart';

/// [my新增] 隐藏 WebView 页面取回服务 — 规则引擎「挑战回退」链的主力通道。
///
/// 直连命中挑战 (CF / 雷池 WAF / JS 渲染壳) 时, 用真实浏览器内核取页:
/// 挑战在 WebView 内自动求解 (实测 3-8s), cookie 留存在 WebView 会话内,
/// 同站后续取页走快速通道 (1-3s)。WebView 不可用 (Linux / 运行时缺失)
/// 时抛异常, 由调用方兜底 FlareSolverr。
///
/// 平台: Windows = webview_windows HeadlessWebview (captcha/视频解析同款
/// 模式); Android/iOS/macOS = flutter_inappwebview 平台接口 Headless
/// (源直连 captcha 流同款模式); Linux 未支持。
/// 单实例常驻 (挑战只需解一次), 取页串行化。
class WebviewPageFetchService {
  WebviewPageFetchService._();

  static final WebviewPageFetchService instance = WebviewPageFetchService._();

  Future<void>? _tail = Future<void>.value();
  PlatformHeadlessInAppWebView? _mobileWebview;
  HeadlessWebview? _windowsWebview;
  bool _windowsEnvReady = false;
  String? _mobileUa;

  /// [my新增] 移动端 headless WebView 的 UA (惰性生成, 进程内稳定)。
  /// bgm 登录 WebView 用同一 UA — bgm 反爬可能把会话与 UA 绑定, 两侧
  /// 一致登录态才被搜索通道复用。
  String get mobileUa => _mobileUa ??= getRandomUA();

  bool get _supported =>
      Platform.isWindows ||
      Platform.isAndroid ||
      Platform.isIOS ||
      Platform.isMacOS;

  /// 取回页面 HTML; 挑战页会轮询等待自解, 超时抛 [TimeoutException]。
  Future<String> fetchHtml(
    String url, {
    Duration timeout = const Duration(seconds: 20),
  }) {
    final task = _tail!.then((_) => _fetchHtml(url, timeout));
    _tail = task.then<void>((_) {}, onError: (_) {});
    return task;
  }

  Future<String> _fetchHtml(String url, Duration timeout) async {
    if (!_supported) {
      throw UnsupportedError('WebviewPageFetchService: 当前平台不支持隐藏取页');
    }
    KazumiLogger().i('WebviewFetch: 取页 $url');
    final deadline = DateTime.now().add(timeout);
    try {
      final html = Platform.isWindows
          ? await _fetchWindows(url, deadline)
          : await _fetchMobile(url, deadline);
      KazumiLogger().i('WebviewFetch: 成功 len=${html.length}');
      // [my诊断] KAZUMI_SKIP_DUMP=<dir> 时落盘渲染后 HTML (选择器修复取证)
      final dumpDir = Platform.environment['KAZUMI_SKIP_DUMP'];
      if (dumpDir != null && dumpDir.isNotEmpty) {
        try {
          final u = Uri.parse(url);
          var safe = '${u.host}${u.path.replaceAll('/', '_')}';
          safe = safe.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
          if (safe.length > 80) safe = safe.substring(0, 80);
          File('$dumpDir/${safe}_${u.hashCode.abs() % 10000}.html')
              .writeAsStringSync(html, flush: true);
        } catch (_) {}
      }
      return html;
    } catch (e) {
      KazumiLogger().w('WebviewFetch: 失败 $url: $e');
      rethrow;
    }
  }

  // ===== Windows (webview_windows HeadlessWebview) =====

  Future<String> _fetchWindows(String url, DateTime deadline) async {
    final wv = _windowsWebview ??= await _initWindows();
    await wv.loadUrl(url);
    // [my新增] SPA 稳定窗口: 数据在 readyState 之后异步到达, 连续两轮
    // 长度不变才返回 (每轮 1.5s, 即至少多等 1.5s 换完整性)
    var lastLen = -1;
    var sawContent = false;
    var lastHtml = '';
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final html = await _windowsHtml(wv);
      if (html.isEmpty) continue;
      sawContent = true;
      lastHtml = html;
      if (FlareSolverrService.isChallengeBody(html)) {
        lastLen = -1;
        continue;
      }
      if (html.length == lastLen) return html;
      lastLen = html.length;
    }
    // [my诊断] 超时转储最后一次页面 + 命中标记 — 区分"页面未加载"与
    // "挑战未自解/内容误伤", 转储文件供离线取证 (20261121 bgm 搜索超时)
    final dumpPath = await _dumpTimeoutPage(url, lastHtml);
    final marker = lastHtml.isEmpty
        ? '页面从未加载'
        : (FlareSolverrService.challengeMarker(lastHtml).isEmpty
            ? '无挑战标记'
            : FlareSolverrService.challengeMarker(lastHtml));
    throw TimeoutException(sawContent
        ? 'WebviewFetch: 挑战未在时限内自解 (Windows) '
            '[标记: $marker] 页面转储: $dumpPath'
        : 'WebviewFetch: 页面未加载 (Windows) — 请检查应用代理/网络');
  }

  /// [my诊断] 超时页面转储 (系统临时目录), 供离线取证
  static Future<String> _dumpTimeoutPage(String url, String html) async {
    if (html.isEmpty) return '';
    try {
      final u = Uri.parse(url);
      var safe = '${u.host}${u.path.replaceAll('/', '_')}';
      safe = safe.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
      if (safe.length > 60) safe = safe.substring(0, 60);
      final file = File(
          '${Directory.systemTemp.path}/kazumi_timeout_${safe}_${DateTime.now().millisecondsSinceEpoch % 100000}.html');
      await file.writeAsString(html, flush: true);
      return file.path;
    } catch (_) {
      return '';
    }
  }

  Future<HeadlessWebview> _initWindows() async {
    // [my修复] 环境初始化收口 WebViewEnv.prepare (带应用代理参数) —
    // 旧裸初始化使 WebView2 跟随系统代理, 系统代理关时 bgm.tv 直连死
    if (!_windowsEnvReady) {
      await WebViewEnv.prepare();
      _windowsEnvReady = true;
    }
    final wv = HeadlessWebview();
    await wv.run();
    await wv.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
    return wv;
  }

  Future<String> _windowsHtml(HeadlessWebview wv) async {
    try {
      // complete 才采集; interactive 但 DOM 已大于 20KB 也放行 (防死页)
      final r = await wv.executeScript(
          "document.readyState === 'complete' || "
          "(document.readyState === 'interactive' && "
          "document.body && document.body.innerHTML.length > 20000) "
          "? document.documentElement.outerHTML : '';");
      final s = r?.toString() ?? '';
      // webview_windows 返回 JSON 编码的字符串值, 防御性解包
      if (s.length > 1 && s.codeUnitAt(0) == 0x22) {
        try {
          return jsonDecode(s) as String? ?? s;
        } catch (_) {
          return s;
        }
      }
      return s;
    } catch (_) {
      return '';
    }
  }

  // ===== Android / iOS / macOS (flutter_inappwebview 平台接口) =====

  Future<String> _fetchMobile(String url, DateTime deadline) async {
    final wv = _mobileWebview ??= await _initMobile();
    final c = wv.webViewController;
    if (c == null) {
      throw StateError('WebviewFetch: headless controller 缺失');
    }
    await c.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
    var lastLen = -1;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final html = await _mobileHtml(c);
      if (html.isEmpty) continue;
      if (FlareSolverrService.isChallengeBody(html)) {
        lastLen = -1;
        continue;
      }
      if (html.length == lastLen) return html;
      lastLen = html.length;
    }
    throw TimeoutException('WebviewFetch: 挑战未在时限内自解 (移动端)');
  }

  Future<PlatformHeadlessInAppWebView> _initMobile() async {
    final wv = PlatformHeadlessInAppWebView(
      PlatformHeadlessInAppWebViewCreationParams(
        initialSettings: InAppWebViewSettings(
          userAgent: mobileUa,
          cacheEnabled: true,
          // 取 HTML 不需要图片渲染; 脚本 (挑战求解) 必须放行
          blockNetworkImage: true,
          loadsImagesAutomatically: false,
          transparentBackground: true,
        ),
      ),
    );
    await wv.run();
    return wv;
  }

  Future<String> _mobileHtml(PlatformInAppWebViewController c) async {
    try {
      final r = await c.evaluateJavascript(
          source:
              "document.readyState === 'complete' || "
              "(document.readyState === 'interactive' && "
              "document.body && document.body.innerHTML.length > 20000) "
              "? document.documentElement.outerHTML : '';");
      return r?.toString() ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> dispose() async {
    try {
      await _mobileWebview?.dispose();
    } catch (_) {}
    _mobileWebview = null;
    try {
      await _windowsWebview?.dispose();
    } catch (_) {}
    _windowsWebview = null;
    _tail = Future<void>.value();
  }
}
