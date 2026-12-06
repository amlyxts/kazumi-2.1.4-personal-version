import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
