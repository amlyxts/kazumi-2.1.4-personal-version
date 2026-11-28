import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/services/plugin/plugin_cookie_manager.dart';

/// [my修复 F7 20261128] 媒体请求头策略单测：
/// 1. Cookie 按域附加三例：本域命中 / 无关域不附加 / 未验证规则不附加；
/// 2. 会话稳定 UA：规则 UA 优先；空 UA 每 App 会话随机一次后稳定复用；
/// 3. buildMediaHttpHeaders 口径：UA+Referer+Cookie 齐备，跨域无 cookie 头。
Plugin _plugin({String ua = '', String referer = ''}) => Plugin(
      api: '1',
      type: 'anime',
      name: 'f7-test',
      version: '1.0',
      muliSources: false,
      useWebview: true,
      useNativePlayer: true,
      usePost: false,
      useLegacyParser: false,
      adBlocker: false,
      userAgent: ua,
      baseUrl: 'https://cdn.example.com',
      searchURL: '',
      searchList: '',
      searchName: '',
      searchResult: '',
      chapterRoads: '',
      chapterResult: '',
      referer: referer,
    );

void main() {
  setUp(() async {
    // 清空测试插件的会话状态（Cookie jar / UA 记录）。
    final manager = PluginCookieManager.instance;
    await manager.saveFromWebView('f7-test', 'about:blank', '');
    await manager.saveFromWebView('f7-other', 'about:blank', '');
  });

  test('cookieHeaderForUrl 本域命中', () async {
    final manager = PluginCookieManager.instance;
    await manager.saveFromWebView(
      'f7-test',
      'https://cdn.example.com/play/1.html',
      'token=abc; sid=xyz',
      userAgent: 'UA-From-Webview',
    );
    final header = await manager.cookieHeaderForUrl(
        'f7-test', 'https://cdn.example.com/video/ep1.m3u8');
    expect(header, contains('token=abc'));
    expect(header, contains('sid=xyz'));
  });

  test('cookieHeaderForUrl 无关域不附加（跨域永不外带）', () async {
    final manager = PluginCookieManager.instance;
    await manager.saveFromWebView(
      'f7-test',
      'https://cdn.example.com/play/1.html',
      'token=abc',
      userAgent: 'UA-From-Webview',
    );
    final header = await manager
        .cookieHeaderForUrl('f7-test', 'https://other-cdn.example.net/v.m3u8');
    expect(header, isEmpty);
    // bgm.tv 域 Cookie 不会出现在视频请求上（安全边界示例）
    await manager.saveFromWebView(
      'f7-test',
      'https://bgm.tv/subject/1',
      'bgm_session=secret',
    );
    final videoHeader = await manager.cookieHeaderForUrl(
        'f7-test', 'https://cdn.example.com/video/ep1.m3u8');
    expect(videoHeader, isNot(contains('bgm_session')));
  });

  test('未验证规则不附加 + 会话稳定 UA 优先级', () async {
    final header = await PluginCookieManager.instance
        .cookieHeaderForUrl('f7-other', 'https://cdn.example.com/v.m3u8');
    expect(header, isEmpty);

    // 规则 UA 优先
    final withUa = _plugin(ua: 'Rule-UA');
    expect(withUa.sessionUserAgent, 'Rule-UA');
    expect(withUa.sessionUserAgent, 'Rule-UA', reason: '规则 UA 恒定');

    // 空 UA：会话内稳定复用（两次取值一致）
    final randomUa = _plugin();
    final first = randomUa.sessionUserAgent;
    final second = randomUa.sessionUserAgent;
    expect(first, isNotEmpty);
    expect(first, second);
  });

  test('buildMediaHttpHeaders：UA+Referer+Cookie 齐备，跨域无 cookie', () async {
    final manager = PluginCookieManager.instance;
    await manager.saveFromWebView(
      'f7-test',
      'https://cdn.example.com/play/1.html',
      'token=abc',
      userAgent: 'UA-From-Webview',
    );
    final plugin = _plugin(ua: 'Rule-UA', referer: 'https://cdn.example.com/');
    final headers =
        await plugin.buildMediaHttpHeaders('https://cdn.example.com/v.m3u8');
    expect(headers['user-agent'], 'Rule-UA');
    expect(headers['referer'], 'https://cdn.example.com/');
    expect(headers['cookie'], contains('token=abc'));

    final crossHeaders = await plugin
        .buildMediaHttpHeaders('https://elsewhere.example.org/v.m3u8');
    expect(crossHeaders.containsKey('cookie'), isFalse);
    expect(crossHeaders['user-agent'], 'Rule-UA');
  });
}
