import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/bean/appbar/sys_app_bar.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/pages/settings/sync/bgm_web_login_page.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my新增 20261206] "bgm 网页登录"独立页（账号 / cookie）的界面测试：
/// 标题、两块区域、已保存状态行、按钮齐全；预置的邮箱/密码/cookie 正确回填。
///
/// 只做渲染断言，不点任何按钮：testWidgets 的测试体跑在假时钟里，按钮里的
/// Hive 落盘 I/O 不会完成（见 collect_delete_dialog_test.dart 文件头的说明）。
void main() {
  late Directory directory;
  late PathProviderPlatform originalPathProvider;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_bgm_login_page_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await GStorage.putSetting(SettingsKeys.bgmAccountEmail, 'user@example.com');
    await GStorage.putSetting(SettingsKeys.bgmAccountPassword, 'secret-pass');
    await GStorage.putSetting(
      SettingsKeys.bgmWebCookie,
      '_ga=1; chii_cookietime=2592000; chii_auth=abc123; chii_theme=light',
    );
  });

  testWidgets('展示账号与 cookie 两块区域，已保存状态正确', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: BgmWebLoginPage()));
    await tester.pumpAndSettle();

    // 标题与两块区域。
    expect(find.text('bgm 网页登录'), findsOneWidget);
    expect(find.text('账号（自动登录，密码仅存本地）'), findsOneWidget);
    expect(find.text('登录 cookie'), findsOneWidget);

    // 预置值回填。
    expect(find.text('user@example.com'), findsOneWidget);
    expect(find.textContaining('chii_auth=abc123'), findsOneWidget);

    // 已保存状态行：含 chii_auth 时显示“已保存”。
    expect(find.textContaining('已保存登录 cookie'), findsOneWidget);
    expect(find.textContaining('含 chii_auth'), findsOneWidget);
  }, skip: !Platform.isWindows && !Platform.isIOS && !Platform.isAndroid);

  testWidgets('按钮齐全：保存账号并验证 / 保存 cookie / 浏览器登录自动取', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: BgmWebLoginPage()));
    await tester.pumpAndSettle();

    expect(find.text('保存账号并验证'), findsOneWidget);
    expect(find.text('保存 cookie'), findsOneWidget);
    expect(find.text('浏览器登录自动取'), findsOneWidget);
  }, skip: !Platform.isWindows && !Platform.isIOS && !Platform.isAndroid);

  // 清空 cookie 放在组级 setUp（真实异步）：测试体里写 Hive 在假时钟下
  // 不会完成（会挂到超时）。
  _regressionTests();

  group('未保存 cookie', () {
    setUp(() async {
      await GStorage.putSetting(SettingsKeys.bgmWebCookie, '');
    });

    testWidgets('状态行显示“未保存”', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: BgmWebLoginPage()));
      await tester.pumpAndSettle();

      expect(find.text('未保存登录 cookie'), findsOneWidget);
      expect(find.textContaining('已保存登录 cookie'), findsNothing);
    }, skip: !Platform.isWindows && !Platform.isIOS && !Platform.isAndroid);
  });
}

// [my新增] 从别处 push 进入新页面时，AppBar 必须提供可用的返回按钮
// （里番"bgm 关联"弹窗与追番同步设置页都用 MaterialPageRoute 推入）。
void _regressionTests() {
  testWidgets('推入的页面有返回按钮，点击可回到上一页', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const BgmWebLoginPage()),
              ),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    final back = find.byIcon(Icons.arrow_back);
    expect(back, findsOneWidget, reason: '推入页应有返回按钮');
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(find.text('go'), findsOneWidget, reason: '返回后应回到上一页');
  });

  // [my修复 20261206] SysAppBar 的默认返回按钮此前只调 Modular 的
  // context.maybePop()：命令式推入的页面弹不掉（返回箭头点了没反应）。
  testWidgets('SysAppBar 默认返回按钮对命令式推入的页面有效', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => Scaffold(
                    appBar: SysAppBar(title: const Text('sys-page')),
                    body: const SizedBox.expand(),
                  ),
                ),
              ),
              child: const Text('go-sys'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-sys'));
    await tester.pumpAndSettle();
    expect(find.text('sys-page'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('go-sys'), findsOneWidget, reason: '返回后应回到上一页');
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
