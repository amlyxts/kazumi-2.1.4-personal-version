import 'dart:async';
import 'package:webview_windows/webview_windows.dart';
import 'package:kazumi/webview/video/video_webview_controller.dart';
import 'package:kazumi/webview/webview_env.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/video_source/video_source_format.dart';

class VideoWebviewWindowsImpl
    extends VideoWebviewController<WebviewController> {
  final List<StreamSubscription> subscriptions = [];

  HeadlessWebview? headlessWebview;

  // [my修改] 每次加载的全响应日志计数, 防止站点资源请求刷爆日志
  int _sourceLogCount = 0;

  @override
  Future<void> init() async {
    await _setupProxy();
    headlessWebview ??= HeadlessWebview();
    await headlessWebview!.run();
    await headlessWebview!.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
    // [my修改] 可见性伪装 + 自动播放: 解析 WebView 无头运行时页面可见性为
    // hidden, 部分站点播放器检查可见性会拒绝出流; 注入覆写让页面视为可见,
    // 并周期性播放页面中的 video 元素 (点击播放型站点的拟人化)。
    await headlessWebview!
        .addScriptToExecuteOnDocumentCreated(_visibilitySpoofScript);
    initEventController.add(true);
  }

  /// 注入每个文档创建时机的伪装+自动播放脚本
  static const String _visibilitySpoofScript = '''
(function() {
  if (window.__kazumiVisSpoof) return;
  window.__kazumiVisSpoof = true;
  try {
    Object.defineProperty(document, 'visibilityState', {
      get: function() { return 'visible'; },
      configurable: true
    });
    Object.defineProperty(document, 'hidden', {
      get: function() { return false; },
      configurable: true
    });
    document.hasFocus = function() { return true; };
  } catch (e) {}
  var n = 0;
  var t = setInterval(function() {
    n++;
    if (n > 60) { clearInterval(t); return; }
    var vids = document.querySelectorAll('video');
    for (var i = 0; i < vids.length; i++) {
      if (vids[i].paused) {
        try { vids[i].play(); } catch (e) {}
      }
    }
  }, 1000);
})();
''';

  Future<void> _setupProxy() async {
    // [my重构] 代理参数集中到 WebViewEnv.prepare — 视频/验证码/bgm 取页
    // 三处 webview 共享全局环境 (进程级单次初始化), 谁先初始化谁定参数,
    // 各自带参/裸初始化竞速导致 bgm 取页随系统代理漂移 (实测 20261121),
    // 统一收口: 代理参数按应用设置派生, 源站绕过名单保留
    await WebViewEnv.prepare();
  }

  @override
  Future<void> loadUrl(String url, bool useLegacyParser,
      {int offset = 0}) async {
    await unloadPage();
    count = 0;
    this.offset = offset;
    isIframeLoaded = false;
    isVideoSourceLoaded = false;
    _sourceLogCount = 0;
    videoLoadingEventController.add(true);
    // [my修改] 全响应日志: 解析超时/无出流时能看到 WebView 实际加载了什么
    // (含 iframe 内请求), 用于诊断站点播放器链路卡在哪一跳。
    subscriptions.add(headlessWebview!.onSourceLoaded.listen((data) {
      if (_sourceLogCount >= 80) return;
      _sourceLogCount++;
      final String url = data['url'] ?? '';
      if (url.isEmpty) return;
      final String contentType = data['contentType'] ?? '';
      logEventController.add('RES ${data['method'] ?? 'GET'} '
          '${contentType.isEmpty ? '-' : contentType} $url');
    }));
    subscriptions.add(headlessWebview!.onM3USourceLoaded.listen((data) {
      if (headlessWebview == null) return;
      String url = data['url'] ?? '';
      if (url.isEmpty) {
        return;
      }
      unloadPage();
      isIframeLoaded = true;
      isVideoSourceLoaded = true;
      videoLoadingEventController.add(false);
      logEventController.add('Loading m3u8 source: $url');
      // [my修复 20261208] 非 GET 播放列表走本地临时文件 (2.4.9);
      // method/responseBody 由 webview_windows fork 742668be 提供
      notifySniffedSource(
        url,
        method: data['method'],
        body: data['responseBody'],
        format: VideoSourceFormat.hls,
      );
    }));
    subscriptions.add(headlessWebview!.onVideoSourceLoaded.listen((data) {
      if (headlessWebview == null) return;
      String url = data['url'] ?? '';
      if (url.isEmpty) {
        return;
      }
      unloadPage();
      isIframeLoaded = true;
      isVideoSourceLoaded = true;
      videoLoadingEventController.add(false);
      logEventController.add('Loading video source: $url');
      notifyVideoSourceResolved(url);
    }));
    await headlessWebview!.loadUrl(url);
  }

  @override
  Future<void> unloadPage() async {
    for (final s in subscriptions) {
      try {
        s.cancel();
      } catch (_) {}
    }
    subscriptions.clear();
    await redirect2Blank();
  }

  @override
  Future<void> dispose() async {
    for (final s in subscriptions) {
      try {
        s.cancel();
      } catch (_) {}
    }
    subscriptions.clear();
    await headlessWebview?.dispose();
    headlessWebview = null;
    disposeEventControllers();
  }

  // The webview_windows package does not have a method to unload the current page.
  // The loadUrl method opens a new tab, which can lead to memory leaks.
  // Directly disposing of the webview controller would require reinitialization when switching episodes, which is costly.
  // Therefore, this method is used to redirect to a blank page instead.
  Future<void> redirect2Blank() async {
    if (headlessWebview == null) return;
    try {
      await headlessWebview!.executeScript('''
        window.location.href = 'about:blank';
      ''');
    } catch (e) {
      KazumiLogger().d('WebView: redirect2Blank skipped (likely disposed): $e');
    }
  }
}
