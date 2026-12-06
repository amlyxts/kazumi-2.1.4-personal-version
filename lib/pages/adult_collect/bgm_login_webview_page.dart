import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart';
import 'package:webview_windows/webview_windows.dart';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/plugin/webview_page_fetch_service.dart';
import 'package:kazumi/services/storage/storage.dart';

/// [my修复 20261206] 从 cookie 串提取 chii_auth 的有效值（不存在或 deleted
/// → null）。cookie 串形态与 WebView2 getCookies 输出一致
/// （`name=value; name=value`）。
@visibleForTesting
String? chiiAuthValue(String cookies) {
  for (final part in cookies.split(';')) {
    final seg = part.trim();
    final eq = seg.indexOf('=');
    if (eq <= 0) continue;
    if (seg.substring(0, eq).trim() != 'chii_auth') continue;
    final value = seg.substring(eq + 1).trim();
    if (value.isEmpty || value == 'deleted') return null;
    return value;
  }
  return null;
}

/// [my修复 20261206] 是否应当自动抓取：当前 chii_auth 存在且与进入登录页时
/// 的基线不同（= 用户真的重新登录过）。
///
/// 原实现只看"存在 chii_auth"就保存返回：浏览器里残留过期/失效的旧
/// chii_auth 时，登录页一闪即退、存回的仍是旧 cookie（2026-12-06 实测）。
@visibleForTesting
bool shouldAutoCaptureChiiAuth({
  required String? baseline,
  required String cookies,
}) {
  final current = chiiAuthValue(cookies);
  return current != null && current != baseline;
}

/// [my新增] bgm 内嵌浏览器登录页 — bgm 登录 POST 有指纹级反爬 (非浏览器
/// 传输一律"验证码错误", 自动登录不可达), 改用真 WebView 让用户手动登录:
/// 真浏览器指纹 + 人填验证码 (5 位区分大小写) 必过; 轮询检测到登录态
/// cookie (chii_auth, httpOnly 可由平台 CookieManager 原生读出) 后自动
/// 提取入库, 搜索线立即可用。
///
/// 平台双实现:
/// - Windows: WebView2 可见控件 (webview_windows), getCookies 返回整串
/// - iOS/Android: InAppWebView widget (flutter_inappwebview),
///   PlatformCookieManager 按名判定 chii_auth; cookie store 与 headless
///   取页共享默认持久存储, 登录态直接被搜索通道复用; UA 取 fetch 服务
///   同款 (会话与 UA 绑定时两侧一致才有效)
class BgmLoginWebviewPage extends StatefulWidget {
  const BgmLoginWebviewPage({super.key});

  @override
  State<BgmLoginWebviewPage> createState() => _BgmLoginWebviewPageState();
}

class _BgmLoginWebviewPageState extends State<BgmLoginWebviewPage> {
  static const _loginUrl = 'https://bgm.tv/login';
  static const _bgmOrigin = 'https://bgm.tv';

  final WebviewController _windowsController = WebviewController();
  Timer? _pollTimer;
  bool _initialized = false;
  bool _saved = false;
  String _error = '';

  /// [my修复 20261206] 进入登录页时浏览器里已有的 chii_auth（含旧/失效的）。
  /// 只有它变化后才自动保存返回，避免旧 cookie 让页面一闪即退。
  String? _baselineChiiAuth;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    if (Platform.isWindows) {
      try {
        await _windowsController.initialize();
        await _windowsController.setPopupWindowPolicy(
          WebviewPopupWindowPolicy.deny,
        );
        // [my修复 20261206] 基线须在加载登录页之前取（共享 cookie 存储里
        // 可能残留失效的旧 chii_auth）。
        try {
          _baselineChiiAuth = chiiAuthValue(await _readCookies());
        } catch (_) {}
        await _windowsController.loadUrl(_loginUrl);
        if (mounted) setState(() => _initialized = true);
        _startPolling();
      } catch (e) {
        if (mounted) setState(() => _error = 'WebView 初始化失败: $e');
      }
      return;
    }
    // iOS: widget 自加载初始 URL, 直接开轮询
    if (mounted) setState(() => _initialized = true);
    try {
      _baselineChiiAuth = chiiAuthValue(await _readCookies());
    } catch (_) {}
    _startPolling();
  }

  void _startPolling() {
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 1500),
      (_) => _checkLogin(),
    );
  }

  Future<void> _checkLogin() async {
    if (_saved || !mounted) return;
    try {
      final cookies = await _readCookies();
      if (shouldAutoCaptureChiiAuth(
        baseline: _baselineChiiAuth,
        cookies: cookies,
      )) {
        await _saveAndExit(cookies);
      }
    } catch (_) {}
  }

  /// [my修复 20261206] 读取浏览器当前 bgm.tv cookie
  /// （Windows: WebView2 整串；移动端: Cookie 列表按同形态拼接）。
  Future<String> _readCookies() async {
    if (Platform.isWindows) {
      // getCookies 的平台返回类型在不同版本下不一致（String / Object），
      // 统一转字符串。
      final raw = await _windowsController.getCookies(_bgmOrigin);
      return raw.toString().trim();
    }
    final cookieManager = PlatformCookieManager(
      const PlatformCookieManagerCreationParams(),
    );
    final cookies = await cookieManager.getCookies(url: WebUri(_bgmOrigin));
    return cookies.map((c) => '${c.name}=${c.value}').join('; ');
  }

  /// [my修复 20261206] 手动兜底：用户确认已登录后点按钮直接保存并返回
  /// （自动检测因页面结构/时序没触发时的出口）。
  Future<void> _saveNow() async {
    if (_saved) return;
    try {
      final cookies = await _readCookies();
      if (chiiAuthValue(cookies) == null) {
        KazumiDialog.showToast(message: '还没检测到登录 cookie，请先在网页里完成登录');
        return;
      }
      await _saveAndExit(cookies);
    } catch (e) {
      KazumiDialog.showToast(message: '读取 cookie 失败: $e');
    }
  }

  Future<void> _saveAndExit(String cookie) async {
    _saved = true;
    _pollTimer?.cancel();
    await GStorage.putSetting(SettingsKeys.bgmWebCookie, cookie);
    BgmWebService.resetCookieOverride();
    if (!mounted) return;
    KazumiDialog.showToast(message: 'bgm 登录成功, cookie 已自动入库');
    Navigator.of(context).pop(true);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('bgm 浏览器登录', style: TextStyle(fontSize: 16)),
        actions: [
          // [my修复 20261206] 手动兜底：自动检测没触发时的出口。
          TextButton(onPressed: _saveNow, child: const Text('保存 cookie 并返回')),
          IconButton(
            icon: const Icon(Icons.close),
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(_saved),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _error.isNotEmpty
                ? Center(
                    child: Text(_error, style: const TextStyle(fontSize: 13)),
                  )
                : !_initialized
                ? const Center(child: CircularProgressIndicator())
                : Platform.isWindows
                ? Webview(_windowsController)
                : PlatformInAppWebViewWidget(
                    PlatformInAppWebViewWidgetCreationParams(
                      initialUrlRequest: URLRequest(url: WebUri(_loginUrl)),
                      initialSettings: InAppWebViewSettings(
                        userAgent: WebviewPageFetchService.instance.mobileUa,
                      ),
                    ),
                  ).build(context),
          ),
          Material(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  const Icon(Icons.info_outline, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '在上方网页中登录 bgm.tv (验证码 5 位区分大小写)。'
                      '登录成功后自动提取 cookie 并返回；'
                      '若没有自动返回，点右上角「保存 cookie 并返回」。'
                      // [my修复 20261206] 残留旧凭据时说明为什么不会立即返回。
                      '${_baselineChiiAuth == null ? '' : '（浏览器里还留着旧的登录凭据，重新登录成功后会更新）'}',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
