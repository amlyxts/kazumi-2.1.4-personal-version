// [my新增] 插件/设置云同步服务 — WebDAV 第五、六路。
// 插件: 并集合并 (按插件名), 修复侧载重装后逐个重装规则源之痛。
// 设置: 快照式同步 (排除名单外的键), 最近写入优先。
// 机制仿弹幕对齐/屏蔽词: 启动拉取一次 + 变更防抖推送。
import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webdav.dart';

class AssetsSyncService {
  AssetsSyncService._();

  static final AssetsSyncService instance = AssetsSyncService._();

  Timer? _pushTimer;
  Timer? _startupPullTimer;
  bool _started = false;
  StreamSubscription<void>? _settingsSub;

  void start() {
    if (_started) return;
    _started = true;
    // 启动拉取 (延迟, 避开启动网络高峰; 弹幕预热同款)
    // 句柄保留给 stopForTest：测试结束时取消，避免延迟拉取落到别的用例。
    _startupPullTimer = Timer(const Duration(seconds: 8), () {
      _startupPullTimer = null;
      unawaited(_pullPlugins());
      unawaited(_pullSettings());
    });
    // 插件变更防抖推送
    try {
      final controller = inject<PluginsController>();
      controller.pluginList.observe((_) => _schedulePush());
    } catch (_) {}
    // 设置变更防抖推送。[my修复 20261206] 触发源从"设置框任何写入"收窄为
    // "同步范围内（排除名单之外）的设置写入"：_pushSettings / _pullSettings /
    // syncSettingsNow 每次都写 webDavSettingsSyncUpdatedAt（排除名单内），
    // 原订阅不过滤 → 推送写时间戳 → 再触发 → 3 秒后又推送，设置同步开启
    // 即无限循环（实测每 ~5.5s 发布一次 settings.json，两分钟 22 次，随即
    // 坚果云 503）。排除名单内的键本就不参与同步，不应触发推送。
    _settingsSub ??= GStorage.syncableSettingsChanges.listen((_) {
      _schedulePush();
    });
  }

  /// [my新增 20261206] 测试缝：停止自动推送（取消设置订阅、挂起的推送与
  /// 延迟拉取），使进程级单例可在用例间复位。生产代码不调用。
  @visibleForTesting
  void stopForTest() {
    _startupPullTimer?.cancel();
    _startupPullTimer = null;
    _pushTimer?.cancel();
    _pushTimer = null;
    _settingsSub?.cancel();
    _settingsSub = null;
    _started = false;
  }

  void _schedulePush() {
    _pushTimer?.cancel();
    _pushTimer = Timer(const Duration(seconds: 3), () {
      unawaited(_pushPlugins());
      unawaited(_pushSettings());
    });
  }

  // ====== 插件 ======

  PluginsController? _pluginsController() {
    try {
      return inject<PluginsController>();
    } catch (_) {
      return null;
    }
  }

  Future<void> _pullPlugins() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isPluginSyncEnabled) return;
    final controller = _pluginsController();
    if (controller == null) return;
    try {
      await webDav.syncPlugins(
        merge: (remoteJson) async {
          // 并集: 云端有本地没有的插件落本地; 本地为准的重名保留本地
          final localJson = controller.exportPluginsJson();
          final merged = controller.mergePluginsJson(localJson, remoteJson);
          if (merged.imported > 0) {
            await controller.importPluginsJson(merged.json);
            KazumiLogger().i(
              'AssetsSync: plugins pulled from webdav, imported ${merged.imported}',
            );
          }
          return merged.json;
        },
        export: () => controller.exportPluginsJson(),
      );
    } catch (e) {
      KazumiLogger().w('AssetsSync: plugin sync failed', error: e);
    }
  }

  Future<void> _pushPlugins() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isPluginSyncEnabled) return;
    final controller = _pluginsController();
    if (controller == null) return;
    try {
      await webDav.syncPlugins(
        // [my修复] 推送也走并集 (本地 ∪ 云端): 原实现"本地为准"直接覆盖
        // 云端, 插件少的设备 (实测 iOS 新装 1 条) 会 stom 掉多的 (PC 54 条),
        // 之后所有设备拉取都拿不到全量。并集后删除不再跨设备传播 (取舍记录
        // 在案: 插件删除属低频操作, 各设备独立删即可)。
        merge: (remoteJson) async {
          final localJson = controller.exportPluginsJson();
          final merged = controller.mergePluginsJson(localJson, remoteJson);
          return merged.json;
        },
        export: () => controller.exportPluginsJson(),
      );
    } catch (e) {
      KazumiLogger().w('AssetsSync: plugin push failed', error: e);
    }
  }

  // ====== 设置 ======

  Map<String, dynamic> _exportSettings() {
    final out = <String, dynamic>{};
    for (final key in SettingsKeys.all) {
      if (SettingsKeys.settingsSyncExcluded.contains(key.name)) continue;
      final v = GStorage.getSettingRaw(key);
      if (v != null) out[key.name] = v;
    }
    return out;
  }

  /// [my新增] 手动设置同步 (拉取+推送, 返回云端应用的键数) — 设置页手动
  /// 按钮用; 语义与自动拉取一致 (最近写入优先, 排除名单过滤)。
  Future<int> syncSettingsNow() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isSettingsSyncEnabled) {
      throw Exception('设置同步未启用或 WebDAV 未配置');
    }
    var applied = 0;
    await webDav.syncSettings(
      merge: (remote, remoteUpdatedAt) async {
        final localUpdatedAt = GStorage.getSetting(
          SettingsKeys.webDavSettingsSyncUpdatedAt,
        );
        if (remoteUpdatedAt > localUpdatedAt && remote.isNotEmpty) {
          for (final e in remote.entries) {
            if (SettingsKeys.settingsSyncExcluded.contains(e.key)) {
              continue;
            }
            final key = SettingsKeys.byName(e.key);
            if (key == null) continue;
            await GStorage.putSettingRaw(key, e.value);
            applied++;
          }
          // [my修复 F3 20261128] 批量应用后一次 flush：硬崩溃不丢整批
          await GStorage.flushSettings();
        }
        GStorage.putSetting(
          SettingsKeys.webDavSettingsSyncUpdatedAt,
          DateTime.now().millisecondsSinceEpoch,
        );
        return _exportSettings();
      },
      export: _exportSettings,
      localUpdatedAt: () => DateTime.now().millisecondsSinceEpoch,
    );
    return applied;
  }

  Future<void> _pullSettings() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isSettingsSyncEnabled) return;
    try {
      await webDav.syncSettings(
        merge: (remote, remoteUpdatedAt) async {
          final localUpdatedAt = GStorage.getSetting(
            SettingsKeys.webDavSettingsSyncUpdatedAt,
          );
          // 最近写入优先; 首次 (本地 0) 采用云端
          if (remoteUpdatedAt > localUpdatedAt && remote.isNotEmpty) {
            var applied = 0;
            for (final e in remote.entries) {
              if (SettingsKeys.settingsSyncExcluded.contains(e.key)) {
                continue;
              }
              final key = SettingsKeys.byName(e.key);
              if (key == null) continue; // 版本差异: 云端有本地无的键
              await GStorage.putSettingRaw(key, e.value);
              applied++;
            }
            // [my修复 F3 20261128] 批量应用后一次 flush：硬崩溃不丢整批
            await GStorage.flushSettings();
            KazumiLogger().i(
              'AssetsSync: settings pulled from webdav, applied $applied',
            );
          }
          GStorage.putSetting(
            SettingsKeys.webDavSettingsSyncUpdatedAt,
            DateTime.now().millisecondsSinceEpoch,
          );
          return _exportSettings();
        },
        export: _exportSettings,
        localUpdatedAt: () => DateTime.now().millisecondsSinceEpoch,
      );
    } catch (e) {
      KazumiLogger().w('AssetsSync: settings sync failed', error: e);
    }
  }

  Future<void> _pushSettings() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isSettingsSyncEnabled) return;
    try {
      await webDav.syncSettings(
        merge: (remote, remoteUpdatedAt) async => _exportSettings(),
        export: _exportSettings,
        localUpdatedAt: () => DateTime.now().millisecondsSinceEpoch,
      );
      GStorage.putSetting(
        SettingsKeys.webDavSettingsSyncUpdatedAt,
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (e) {
      KazumiLogger().w('AssetsSync: settings push failed', error: e);
    }
  }

  WebDav? _webDav() {
    try {
      return webDavOverride ?? inject<WebDav>();
    } catch (_) {
      return null;
    }
  }

  /// [my新增 20261206] WebDav 注入点（单测用；生产恒为 null，走 DI 容器）。
  @visibleForTesting
  WebDav? webDavOverride;
}
