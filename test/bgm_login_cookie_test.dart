import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';

/// [my修复 20261206] “浏览器登录自动取”一闪即退的回归测试（纯函数部分）。
///
/// 缺陷：登录页每 1.5s 读一次 WebView 的 cookie，只要**存在** chii_auth
/// 就判定“已登录”并保存返回。WebView2 共享存储里残留已失效的旧 chii_auth
/// 时，一进登录页即被判定已登录 → 页面一闪即退 → 存回的仍是旧 cookie
/// （2026-12-06 实测：登录状态失效后点“浏览器登录自动取”出现该现象）。
/// 修复：进入页面时记下 chii_auth 基线，只有它变化（真的重新登录）才
/// 自动保存返回。
void main() {
  group('chiiAuthValue', () {
    test('取出 chii_auth 的值', () {
      expect(
        BgmWebService.chiiAuthValue(
          '_ga=1; chii_cookietime=2592000; chii_auth=abc123; x=2',
        ),
        'abc123',
      );
    });

    test('值里含等号时完整保留', () {
      expect(
        BgmWebService.chiiAuthValue('chii_auth=ab=cd==; other=1'),
        'ab=cd==',
      );
    });

    test('deleted 视为不存在（登出标记）', () {
      expect(BgmWebService.chiiAuthValue('chii_auth=deleted'), isNull);
      expect(
        BgmWebService.chiiAuthValue('a=1; chii_auth=deleted; b=2'),
        isNull,
      );
    });

    test('空值 / 缺失 / 名字不完全匹配 → null', () {
      expect(BgmWebService.chiiAuthValue('chii_auth='), isNull);
      expect(
        BgmWebService.chiiAuthValue('chii_sec_id=abc; chii_theme=light'),
        isNull,
      );
      expect(BgmWebService.chiiAuthValue('xchii_auth=abc'), isNull);
      expect(BgmWebService.chiiAuthValue(''), isNull);
    });

    test('名字/值两侧空白被裁剪', () {
      expect(BgmWebService.chiiAuthValue('  chii_auth =  v1  ; a=b'), 'v1');
    });
  });

  group('shouldAutoCaptureChiiAuth', () {
    test('进入时没有 chii_auth，登录后出现 → 抓取', () {
      expect(
        BgmWebService.shouldAutoCaptureChiiAuth(
          baseline: null,
          cookies: 'chii_auth=new1',
        ),
        isTrue,
      );
    });

    test('chii_auth 与基线相同（旧凭据仍在）→ 不抓取（原缺陷点）', () {
      expect(
        BgmWebService.shouldAutoCaptureChiiAuth(
          baseline: 'old',
          cookies: 'a=1; chii_auth=old; b=2',
        ),
        isFalse,
        reason: '残留旧凭据不能判定为已登录，否则登录页一闪即退',
      );
    });

    test('chii_auth 变为新值 → 抓取', () {
      expect(
        BgmWebService.shouldAutoCaptureChiiAuth(
          baseline: 'old',
          cookies: 'a=1; chii_auth=new2',
        ),
        isTrue,
      );
    });

    test('登出（deleted / 缺失）→ 不抓取', () {
      expect(
        BgmWebService.shouldAutoCaptureChiiAuth(
          baseline: 'old',
          cookies: 'chii_auth=deleted',
        ),
        isFalse,
      );
      expect(
        BgmWebService.shouldAutoCaptureChiiAuth(
          baseline: null,
          cookies: 'chii_theme=light',
        ),
        isFalse,
      );
    });
  });
}
