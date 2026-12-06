import 'dart:async';
import 'dart:io';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:path_provider/path_provider.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/hive_registrar.g.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_sync_merger.dart';
import 'package:kazumi/modules/search/search_history_module.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/services/collect/collect_tombstone_backup.dart';
import 'package:kazumi/services/storage/history_storage_coordinator.dart';
import 'package:kazumi/services/download/download_path_migration.dart';

import 'package:kazumi/services/storage/settings_keys.dart';
export 'package:kazumi/services/storage/settings_keys.dart';

/// [my新增 20261206] patchCollectibles 的结果：因墓碑（另一设备的删除）
/// 被移除的本机条目 + 本机备份文件（无移除时为 null）。备份文件名即远端
/// 命名所需的时间戳串（`yyyyMMdd-HHmmss.json`）。
class CollectPatchResult {
  const CollectPatchResult({required this.removedEntries, this.backupFile});

  final List<CollectedBangumi> removedEntries;
  final File? backupFile;
}

class GStorage {
  /// Don't use favorites box, it's replaced by collectibles.
  static late Box<BangumiItem> favorites;
  static late Box<CollectedBangumi> collectibles;
  static late Box<History> histories;
  static late Box<CollectedBangumiChange> collectChanges;
  static late Box<String> shieldList;
  static late final Box<dynamic> _setting;
  static late Box<SearchHistory> searchHistory;
  static late Box<DownloadRecord> downloads;

  /// Hive directory path, initialized during init()
  static String? _hivePath;

  /// Queue to serialize write operations
  static Future<void> _collectChangesWriteQueue = Future.value();

  /// Next ID
  static int _nextCollectChangeId = 0;

  /// Flag to indicate if the next ID has initialized
  static bool _collectChangeIdInitialized = false;

  /// Ensure collect-related write sequentially
  static Future<T> _runCollectChangesWriteExclusive<T>(
    Future<T> Function() action,
  ) {
    final completer = Completer<T>();
    final previousWrite = _collectChangesWriteQueue;

    _collectChangesWriteQueue = (() async {
      try {
        await previousWrite;
      } catch (_) {}

      try {
        completer.complete(await action());
      } catch (e, stackTrace) {
        completer.completeError(e, stackTrace);
      }
    })();

    return completer.future;
  }

  /// init id generator
  static void _initializeNextCollectChangeIdLocked() {
    if (_collectChangeIdInitialized) {
      return;
    }

    var maxExistingId = 0;
    for (final key in collectChanges.keys) {
      if (key is int && key > maxExistingId) {
        maxExistingId = key;
      }
    }

    _nextCollectChangeId = maxExistingId;
    _collectChangeIdInitialized = true;
  }

  /// Generate id for collect change
  static int _generateCollectChangeIdLocked() {
    _initializeNextCollectChangeIdLocked();

    final currentSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // Ensure ID is greater than any existing ID, or equal to current timestamp.
    var nextId = _nextCollectChangeId < currentSeconds
        ? currentSeconds
        : _nextCollectChangeId + 1;
    while (collectChanges.containsKey(nextId)) {
      nextId++;
    }
    _nextCollectChangeId = nextId;
    return nextId;
  }

  /// Append a new collect change
  static Future<CollectedBangumiChange> appendCollectChange({
    required int bangumiId,
    required int action,
    required int type,
    int? timestamp,
  }) {
    return _runCollectChangesWriteExclusive(() async {
      final change = CollectedBangumiChange(
        _generateCollectChangeIdLocked(),
        bangumiId,
        action,
        type,
        timestamp ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000),
      );
      await collectChanges.put(change.id, change);
      await collectChanges.flush();
      return change;
    });
  }

  /// Update an existing collect change
  static Future<void> putCollectChange(CollectedBangumiChange change) {
    return _runCollectChangesWriteExclusive(() async {
      _initializeNextCollectChangeIdLocked();
      if (change.id > _nextCollectChangeId) {
        _nextCollectChangeId = change.id;
      }
      await collectChanges.put(change.id, change);
      await collectChanges.flush();
    });
  }

  /// Put a collectible using the same write queue
  static Future<void> putCollectible(CollectedBangumi collectible) {
    return _runCollectChangesWriteExclusive(() async {
      await collectibles.put(collectible.bangumiItem.id, collectible);
      await collectibles.flush();
    });
  }

  /// Delete a collectible using the shared collect write queue.
  static Future<void> deleteCollectible(int bangumiId) {
    return _runCollectChangesWriteExclusive(() async {
      await collectibles.delete(bangumiId);
      await collectibles.flush();
    });
  }

  static Future init() async {
    _hivePath = '${(await getApplicationSupportDirectory()).path}/hive';

    Hive.registerAdapters();

    // Open each box with automatic recovery on corruption
    favorites = await _openBoxSafe<BangumiItem>('favorites');
    collectibles = await _openBoxSafe<CollectedBangumi>('collectibles');
    histories = await _openBoxSafe<History>('histories');
    _setting = await _openBoxSafe<dynamic>('setting');
    collectChanges = await _openBoxSafe<CollectedBangumiChange>(
      'collectchanges',
    );
    shieldList = await _openBoxSafe<String>('shieldList');
    searchHistory = await _openBoxSafe<SearchHistory>('searchHistory');
    downloads = await _openBoxSafe<DownloadRecord>('downloads');
    if (Platform.isIOS) {
      await rebaseIosDownloadPaths(downloads);
    }
  }

  /// Open a Hive box with automatic recovery on corruption.
  /// If the box is corrupted, delete it and create a new empty one.
  static Future<Box<T>> _openBoxSafe<T>(String boxName) async {
    try {
      return await Hive.openBox<T>(boxName);
    } catch (e) {
      KazumiLogger().e(
        'GStorage: Box "$boxName" corrupted, attempting recovery',
        error: e,
      );

      // Delete the corrupted box files
      await _deleteBoxFiles(boxName);

      // Try to open again (will create a new empty box)
      try {
        final box = await Hive.openBox<T>(boxName);
        KazumiLogger().i(
          'GStorage: Box "$boxName" recovered successfully (data lost)',
        );
        return box;
      } catch (e2) {
        KazumiLogger().e(
          'GStorage: Failed to recover box "$boxName"',
          error: e2,
        );
        rethrow;
      }
    }
  }

  /// Delete Hive box files for a given box name
  static Future<void> _deleteBoxFiles(String boxName) async {
    if (_hivePath == null) return;

    final boxFile = File('$_hivePath/$boxName.hive');
    final lockFile = File('$_hivePath/$boxName.lock');

    try {
      if (await boxFile.exists()) {
        await boxFile.delete();
        KazumiLogger().i('GStorage: Deleted corrupted box file: $boxName.hive');
      }
      if (await lockFile.exists()) {
        await lockFile.delete();
        KazumiLogger().i('GStorage: Deleted lock file: $boxName.lock');
      }
    } catch (e) {
      KazumiLogger().e(
        'GStorage: Failed to delete box files for "$boxName"',
        error: e,
      );
    }
  }

  static Future<void> backupBox(String boxName, String backupFilePath) async {
    final appDocumentDir = await getApplicationSupportDirectory();
    final hiveBoxFile = File('${appDocumentDir.path}/hive/$boxName.hive');
    if (await hiveBoxFile.exists()) {
      await hiveBoxFile.copy(backupFilePath);
      KazumiLogger().i('GStorage: backup success: $backupFilePath');
    } else {
      KazumiLogger().w('GStorage: Hive box does not exist: $boxName');
    }
  }

  static Future<void> patchHistory(String backupFilePath) async {
    final backupFile = File(backupFilePath);
    final backupContent = await backupFile.readAsBytes();
    final tempBox = await Hive.openBox('tempHistoryBox', bytes: backupContent);
    try {
      final tempBoxItems = tempBox.toMap().entries;
      await HistoryStorageCoordinator().run(() async {
        for (final tempBoxItem in tempBoxItems) {
          final tempHistory = tempBoxItem.value as History;
          tempHistory.entryKind = HistoryEntryKind.normalize(
            tempHistory.entryKind,
          );
          final targetKey = tempHistory.key;
          final existing = histories.get(targetKey);
          if (existing == null ||
              existing.lastWatchTime.isBefore(tempHistory.lastWatchTime)) {
            await histories.put(targetKey, tempHistory);
          }
        }
      });
    } finally {
      await tempBox.close();
    }
  }

  static Future<List<CollectedBangumi>> getCollectiblesFromFile(
    String backupFilePath,
  ) async {
    final backupFile = File(backupFilePath);
    final backupContent = await backupFile.readAsBytes();
    final tempBox = await Hive.openBox(
      'tempCollectiblesBox',
      bytes: backupContent,
    );
    final tempBoxItems = tempBox.toMap().entries;
    KazumiLogger().i(
      'WebDav: get collectibles from file. tempCollectiblesBox length ${tempBoxItems.length}',
    );

    final List<CollectedBangumi> collectibles = [];
    for (var tempBoxItem in tempBoxItems) {
      collectibles.add(tempBoxItem.value);
    }
    await tempBox.close();
    return collectibles;
  }

  static Future<List<CollectedBangumiChange>> getCollectChangesFromFile(
    String backupFilePath,
  ) async {
    final backupFile = File(backupFilePath);
    final backupContent = await backupFile.readAsBytes();
    final tempBox = await Hive.openBox(
      'tempCollectChangesBox',
      bytes: backupContent,
    );
    final tempBoxItems = tempBox.toMap().entries;
    KazumiLogger().i(
      'WebDav: get collectChanges from file. tempCollectChangesBox length ${tempBoxItems.length}',
    );

    final List<CollectedBangumiChange> collectChanges = [];
    for (var tempBoxItem in tempBoxItems) {
      collectChanges.add(tempBoxItem.value);
    }
    await tempBox.close();
    return collectChanges;
  }

  /// [my修改 20261206] 合并云端收藏并回写（带删除传播安全网）：
  /// 1. 升级过渡（写队列外执行——写队列不可重入，见
  ///    [_applyTombstoneBaselineTransitionIfNeeded]）；
  /// 2. 合并 → 若有因墓碑被移除的本机条目，先写本机备份（写失败记
  ///    WARNING 并抛出，中止本次合并、不回写收藏盒）；
  /// 3. 回写收藏盒与变更日志（原有逻辑）；
  /// 4. 返回结果（被移除条目 + 本机备份文件）供调用方上传/提示。
  static Future<CollectPatchResult> patchCollectibles(
    List<CollectedBangumi> remoteCollectibles,
    List<CollectedBangumiChange> remoteChanges, {
    required Directory removedBackupDirectory,
  }) async {
    await _applyTombstoneBaselineTransitionIfNeeded();
    return await _runCollectChangesWriteExclusive(() async {
      final mergeResult = CollectSyncMerger.mergeWebDav(
        localCollectibles: collectibles.values.toList(),
        localChanges: collectChanges.values.toList(),
        remoteCollectibles: remoteCollectibles,
        remoteChanges: remoteChanges,
      );

      // [my新增 20261206] 先备份再回写：备份失败 → 中止本次合并，收藏盒
      // 保持原样（宁可不同步，不丢条目）。
      File? backupFile;
      if (mergeResult.tombstonedLocalEntries.isNotEmpty) {
        try {
          final backup = await CollectTombstoneBackup.writeLocal(
            entries: mergeResult.tombstonedLocalEntries,
            directory: removedBackupDirectory,
          );
          backupFile = backup.file;
        } catch (e) {
          KazumiLogger().w('Collect: 墓碑备份写入失败，中止本次合并（收藏盒未回写）', error: e);
          rethrow;
        }
      }

      // Update local storage
      await collectibles.clear();
      for (var collect in mergeResult.collectibles) {
        await collectibles.put(collect.bangumiItem.id, collect);
      }
      await collectibles.flush();

      await collectChanges.clear();
      for (var change in mergeResult.changes) {
        await collectChanges.put(change.id, change);
      }
      await collectChanges.flush();

      _collectChangeIdInitialized = false;
      _initializeNextCollectChangeIdLocked();

      return CollectPatchResult(
        removedEntries: mergeResult.tombstonedLocalEntries,
        backupFile: backupFile,
      );
    });
  }

  /// [my新增 20261206] 删除传播升级过渡（一次性，标记键
  /// collectTombstoneBaselineApplied 置位后不再执行）：给"本机现存且本机
  /// 日志最新记录是删除"的条目补一条 action=2 记录——以现状为准，防止
  /// 新删除规则生效时历史删除记录让现存收藏凭空消失。只看本机日志，不
  /// 依赖远端数据。
  /// 必须在收藏写队列**外**调用（_runCollectChangesWriteExclusive 不可
  /// 重入，内部再调 appendCollectChange 会死锁）。
  static Future<void> _applyTombstoneBaselineTransitionIfNeeded() async {
    if (GStorage.getSetting(SettingsKeys.collectTombstoneBaselineApplied)) {
      return;
    }
    final latestById = <int, CollectedBangumiChange>{};
    for (final change in collectChanges.values) {
      final existing = latestById[change.bangumiID];
      if (existing == null || change.timestamp >= existing.timestamp) {
        latestById[change.bangumiID] = change;
      }
    }
    var transitioned = 0;
    for (final collect in collectibles.values.toList()) {
      final latest = latestById[collect.bangumiItem.id];
      if (latest != null && latest.action == 3) {
        await appendCollectChange(
          bangumiId: collect.bangumiItem.id,
          action: 2,
          type: collect.type,
        );
        transitioned++;
      }
    }
    await GStorage.putSetting(
      SettingsKeys.collectTombstoneBaselineApplied,
      true,
    );
    if (transitioned > 0) {
      KazumiLogger().w('Collect: 删除传播过渡 — $transitioned 条现存收藏以现状为准');
    }
  }

  static T getSetting<T>(
    SettingKey<T> key, {
    SettingContext context = const SettingContext(),
  }) {
    final defaultValue = key.resolveDefault(context);
    final storedValue = _setting.get(key.name);
    if (storedValue is T) {
      return storedValue;
    }
    return defaultValue;
  }

  static Future<void> putSetting<T>(SettingKey<T> key, T value) async {
    await _setting.put(key.name, value);
  }

  /// [my新增] 设置云同步用: 原始读写 (类型由存储值自描述)。
  static dynamic getSettingRaw(SettingKey<Object?> key) =>
      _setting.get(key.name);

  static Future<void> putSettingRaw(SettingKey<Object?> key, dynamic value) {
    return _setting.put(key.name, value);
  }

  /// [my修复 F3 20261128] 关键写入分级：设置同步批量拉取应用结束后一次
  /// flush（硬崩溃不丢整批应用结果；~130 个键的日常单点写入仍走 Hive WAL，
  /// 不逐键 fsync 放大 IO）。
  static Future<void> flushSettings() => _setting.flush();

  /// [my新增] 设置框全量变更流 (设置云同步的推送触发源)。
  static Stream<void> get settingChanges => _setting.watch().map((_) {});

  /// [my新增 20261206] 设置云同步的推送触发源：只对"会参与同步的设置"
  /// （已注册且不在排除名单内）的写入发事件。
  ///
  /// 不用 [settingChanges]（设置框任何写入都发）：设置同步自身每次推送/
  /// 拉取都会写 `webDavSettingsSyncUpdatedAt`（排除名单内），用它做触发源
  /// 会形成"推送 → 写时间戳 → 再推送"的无限循环。
  static final Set<String> _syncableSettingNames = SettingsKeys.all
      .where((key) => !SettingsKeys.settingsSyncExcluded.contains(key.name))
      .map((key) => key.name)
      .toSet();

  static Stream<void> get syncableSettingsChanges => _setting
      .watch()
      .where((event) => _syncableSettingNames.contains(event.key))
      .map((_) {});

  static Stream<void> watchSettings(Iterable<SettingKey<Object?>> keys) {
    final names = keys.map((key) => key.name).toSet();
    return _setting
        .watch()
        .where((event) => names.contains(event.key))
        .map((_) {});
  }

  static List<String> getStringListSettingByName(
    String key, {
    List<String> defaultValue = const [],
  }) {
    final storedValue = _setting.get(key);
    if (storedValue is List) {
      return storedValue.whereType<String>().toList();
    }
    return defaultValue;
  }

  static Future<void> putStringListSettingByName(
    String key,
    List<String> value,
  ) async {
    await _setting.put(key, value);
  }

  static Future<void> resetSettings(Iterable<SettingKey<Object?>> keys) async {
    await _setting.deleteAll(keys.map((key) => key.name));
    await _setting.flush();
  }

  static Future<void> resetPlayerSettings() async {
    await resetSettings(SettingsKeys.byGroup(SettingGroup.player));
  }

  static Future<void> resetDanmakuSettings() async {
    await resetSettings(SettingsKeys.byGroup(SettingGroup.danmaku));
  }

  GStorage._();
}
