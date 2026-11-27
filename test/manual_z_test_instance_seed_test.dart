// 手动工具 (非 CI): 测试实例设置隔离 —— 把快照来的正式版设置改成"测试版专用":
//   · 关闭 WebDAV 全部同步 (总开关 + 收藏/历史/弹幕盾/对齐/插件列表/设置)
//   · 关闭 Bangumi 同步并清空 token
//   · 清空三个跨端设备 ID (需要时会自行重新生成, 不再冒充正式设备)
//   · 下载目录指向测试实例自己的 downloads
// 其余设置 (代理/规则/播放/超时等) 保持与正式版一致, 保证"一样的"。
//
// 防呆: 目标目录必须是 kazumi-test, 且绝不等于正式实例目录 —— 写错就 fail。
//
// 运行: ../seed_test_instance.bat (推荐, 会先复制快照再调本工具), 或
//   KAZUMI_TEST_APPDATA="%APPDATA%\com.example\kazumi-test" \
//   ../tools/flutter3477/bin/flutter.bat test --no-pub test/manual_z_test_instance_seed_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart' as hive_flutter;
import 'package:kazumi/services/storage/settings_keys.dart';
import 'package:kazumi/services/storage/storage.dart';

const _realAppData =
    r'C:\Users\liuxuan\AppData\Roaming\com.example\kazumi';
const _defaultTestAppData =
    r'C:\Users\liuxuan\AppData\Roaming\com.example\kazumi-test';

void main() {
  testWidgets('测试实例设置隔离', (WidgetTester tester) async {
    final testAppData = (Platform.environment['KAZUMI_TEST_APPDATA'] ?? '')
        .trim()
        .isNotEmpty
        ? Platform.environment['KAZUMI_TEST_APPDATA']!.trim()
        : _defaultTestAppData;

    // 防呆: 只允许写测试实例目录
    expect(testAppData.toLowerCase(),
        isNot(equals(_realAppData.toLowerCase())),
        reason: '拒绝写入正式实例目录');
    expect(testAppData.toLowerCase(), endsWith('kazumi-test'),
        reason: '目标目录必须以 kazumi-test 结尾 (实际: $testAppData)');
    expect(Directory('$testAppData/hive').existsSync(), isTrue,
        reason: '测试实例 hive 不存在, 请先让 seed_test_instance.bat 完成复制');

    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => testAppData);

    final changed = <String>[];
    await tester.runAsync(() async {
      hive_flutter.Hive.init('$testAppData/hive');
      await GStorage.init();

      Future<void> putBool(SettingKey<bool> key, bool value) async {
        final before = GStorage.getSetting(key);
        await GStorage.putSetting(key, value);
        changed.add('${key.name}: $before -> $value');
      }

      Future<void> putString(SettingKey<String> key, String value,
          {String shown = ''}) async {
        final before = GStorage.getSetting(key);
        await GStorage.putSetting(key, value);
        changed.add('${key.name}: '
            '${before.isEmpty ? "(空)" : "(有值)"} -> '
            '${shown.isNotEmpty ? shown : (value.isEmpty ? "(清空)" : value)}');
      }

      // 1) WebDAV: 总开关 + 全部子同步全关 (测试版不得读写云端)
      await putBool(SettingsKeys.webDavEnable, false);
      await putBool(SettingsKeys.webDavEnableHistory, false);
      await putBool(SettingsKeys.webDavEnableCollect, false);
      await putBool(SettingsKeys.webDavEnableDanmakuShield, false);
      await putBool(SettingsKeys.webDavEnableDanmakuAlignment, false);
      await putBool(SettingsKeys.webDavEnablePluginSync, false);
      await putBool(SettingsKeys.webDavEnableSettingsSync, false);

      // 2) Bangumi: 关闭同步并清 token (测试版不得写真实账号)
      await putBool(SettingsKeys.bangumiSyncEnable, false);
      await putString(SettingsKeys.bangumiAccessToken, '');

      // 3) 设备 ID 清空 (需要时由应用自行重新生成, 不再冒充正式设备)
      await putString(SettingsKeys.historySyncDeviceId, '');
      await putString(SettingsKeys.danmakuShieldSyncDeviceId, '');
      await putString(SettingsKeys.danmakuAlignmentDeviceId, '');

      // 4) 下载目录指向测试实例
      final testDownloads = '$testAppData\\downloads';
      Directory(testDownloads).createSync(recursive: true);
      await putString(SettingsKeys.downloadDirectory, testDownloads);
      await putString(SettingsKeys.downloadDirectoryBookmark, '');

      // 回读校验 (关键项)
      expect(GStorage.getSetting(SettingsKeys.webDavEnable), isFalse);
      expect(GStorage.getSetting(SettingsKeys.webDavEnablePluginSync), isFalse);
      expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isFalse);
      expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken), isEmpty);
      expect(GStorage.getSetting(SettingsKeys.downloadDirectory), testDownloads);

      // 数据对齐结果 (证明快照可用: 盒子能被正常打开且条数非零)
      final pluginsFile = File('$testAppData/plugins/v2/plugins.json');
      final pluginCount = pluginsFile.existsSync()
          ? (jsonDecode(pluginsFile.readAsStringSync()) as List).length
          : 0;
      changed.add('parity: collectibles=${GStorage.collectibles.length} '
          'histories=${GStorage.histories.length} '
          'plugins=$pluginCount');

      await hive_flutter.Hive.close();
    });

    // ignore: avoid_print
    print('---- 测试实例设置隔离结果 ($testAppData) ----');
    for (final line in changed) {
      // ignore: avoid_print
      print('  $line');
    }
    // ignore: avoid_print
    print('---- 完成: 云同步已关闭, 测试写入不会传播到正式账号/设备 ----');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
