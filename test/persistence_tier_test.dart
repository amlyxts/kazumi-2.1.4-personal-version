import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/services/storage/settings_keys.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my修复 F3 20261128] 持久化分级加固验证：
/// 关键写入（设置同步批量应用 / 盾元数据 / 历史序列号）走 GStorage 写入 +
/// flushSettings 后，关闭并重开同一 Hive box，值必须存活（WAL 已落盘）。
/// （"任务管理器强杀进程后设置无回退"为人工验收项，不在单测覆盖面。）
void main() {
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_persist_tier_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    // GStorage._setting 为 late final，整个测试生命周期只 init 一次。
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    await directory.delete(recursive: true);
  });

  test('flushSettings 后 close→reopen 同一 box 值存活（WAL 已落盘）', () async {
    await GStorage.resetSettings([
      SettingsKeys.historySyncSequence,
      SettingsKeys.danmakuShieldSyncState,
    ]);

    // 关键写入点 1：设置同步批量应用路径（putSettingRaw + flushSettings）。
    await GStorage.putSettingRaw(SettingsKeys.historySyncSequence, 42);
    // 关键写入点 2：盾元数据路径（DanmakuShieldRepository._save 同序列）。
    await GStorage.putSetting(
        SettingsKeys.danmakuShieldSyncState, 'state-v1');
    // 与两处写入点共用的落盘动作。
    await GStorage.flushSettings();

    // 关闭全部 box 后按名重开同一 setting box（不经 GStorage.init——
    // 其静态引用为 late final），直接验证 flush 后的数据在磁盘上。
    await Hive.close();
    final reopened = await Hive.openBox<dynamic>('setting');

    expect(reopened.get(SettingsKeys.historySyncSequence.name), 42);
    expect(reopened.get(SettingsKeys.danmakuShieldSyncState.name), 'state-v1');
    await reopened.close();
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
