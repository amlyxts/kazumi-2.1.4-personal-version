import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart';
import 'package:webview_windows/webview_windows.dart';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/plugin/webview_page_fetch_service.dart';
import 'package:kazumi/services/storage/storage.dart';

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
            WebviewPopupWindowPolicy.deny);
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
    _startPolling();
  }

  void _startPolling() {
    _pollTimer = Timer.periodic(
        const Duration(milliseconds: 1500), (_) => _checkLogin());
  }

  Future<void> _checkLogin() async {
    if (_saved || !mounted) return;
    try {
      if (Platform.isWindows) {
        final cookies =
            await _windowsController.getCookies(_bgmOrigin) ?? '';
        if (cookies.contains('chii_auth=') &&
            !cookies.contains('chii_auth=deleted')) {
          await _saveAndExit(cookies.trim());
        }
        return;
      }
      // iOS: 原生 CookieManager 按名判定 (子串判定在 Cookie 列表上不
      // 可靠, deleted 语义按 value 判)
      final cookieManager =
          PlatformCookieManager(const PlatformCookieManagerCreationParams());
      final cookies =
          await cookieManager.getCookies(url: WebUri(_bgmOrigin));
      Cookie? auth;
      for (final c in cookies) {
        if (c.name == 'chii_auth') {
          auth = c;
          break;
        }
      }
      final authValue = auth?.value ?? '';
      if (auth != null && authValue.isNotEmpty && authValue != 'deleted') {
        // 拼接完整 cookie 串 (与 Windows getCookies 输出同形态入库)
        final cookieStr =
            cookies.map((c) => '${c.name}=${c.value}').join('; ');
        await _saveAndExit(cookieStr);
      }
    } catch (_) {}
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
                ? Center(child: Text(_error, style: const TextStyle(fontSize: 13)))
                : !_initialized
                    ? const Center(child: CircularProgressIndicator())
                    : Platform.isWindows
                        ? Webview(_windowsController)
                        : PlatformInAppWebViewWidget(
                            PlatformInAppWebViewWidgetCreationParams(
                              initialUrlRequest: URLRequest(
                                  url: WebUri(_loginUrl)),
                              initialSettings: InAppWebViewSettings(
                                userAgent:
                                    WebviewPageFetchService.instance.mobileUa,
                              ),
                            ),
                          ).build(context),
          ),
          Material(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Padding(
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  const Icon(Icons.info_outline, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '在上方网页中登录 bgm.tv (验证码 5 位区分大小写)。'
                      '登录成功后自动提取 cookie 并返回, 无需任何手动操作。',
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant),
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
