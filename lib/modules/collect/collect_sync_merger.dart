import 'package:kazumi/modules/bangumi/bangumi_collection.dart';
import 'package:kazumi/modules/bangumi/sync_priority.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_repair.dart';
import 'package:kazumi/modules/collect/collect_type_mapper.dart';

class CollectiblesMergeResult {
  const CollectiblesMergeResult({
    required this.collectibles,
    required this.changes,
    this.tombstonedLocalEntries = const [],
  });

  final List<CollectedBangumi> collectibles;
  final List<CollectedBangumiChange> changes;

  /// [my新增 20261206] 被墓碑过滤掉、且合并前本机存活（localCollectibles
  /// 里有）的条目 — 供上层备份后再回写。只出现在远端快照里的条目被过滤
  /// 时不算本机丢失，不放进此列表。默认 const [] 保证既有构造方零改动。
  final List<CollectedBangumi> tombstonedLocalEntries;
}

class BangumiUploadMutation {
  const BangumiUploadMutation({required this.bangumiId, required this.type});

  final int bangumiId;
  final int type;
}

class BangumiLocalMutation {
  const BangumiLocalMutation({
    required this.collectible,
    required this.changeAction,
  });

  final CollectedBangumi collectible;
  final int changeAction;
}

class BangumiCollectiblesMergePlan {
  const BangumiCollectiblesMergePlan({
    required this.localOnlyUploads,
    required this.remoteOnlyPuts,
    required this.conflictUploads,
    required this.conflictLocalUpdates,
  });

  final List<BangumiUploadMutation> localOnlyUploads;
  final List<BangumiLocalMutation> remoteOnlyPuts;
  final List<BangumiUploadMutation> conflictUploads;
  final List<BangumiLocalMutation> conflictLocalUpdates;

  int get totalOperations =>
      localOnlyUploads.length +
      remoteOnlyPuts.length +
      conflictUploads.length +
      conflictLocalUpdates.length;
}

class CollectSyncMerger {
  static CollectiblesMergeResult mergeWebDav({
    required List<CollectedBangumi> localCollectibles,
    required List<CollectedBangumiChange> localChanges,
    required List<CollectedBangumi> remoteCollectibles,
    required List<CollectedBangumiChange> remoteChanges,
  }) {
    // [my修复] 基底 = 远端 ∪ 本地独有条目。原实现以远端为唯一基底,
    // 本地独有的收藏 (典型: 里番区, 云端 collectibles.tmp 由旧版本
    // 上传、不含它们) 若 changes 中无 action=1 记录, 合并结果直接
    // 丢弃 → patchCollectibles 清库回写后本地条目消失 (里番收藏
    // 清空的另一半根因)。本地独有条目无条件保留, 由 changes 回放
    // 决定其最终 type。
    final mergedCollectibles = remoteCollectibles
        .map(_copyCollectible)
        .toList();
    final remoteIds = remoteCollectibles.map((c) => c.bangumiItem.id).toSet();
    for (final local in localCollectibles) {
      if (!remoteIds.contains(local.bangumiItem.id)) {
        mergedCollectibles.add(_copyCollectible(local));
      }
    }
    final newLocalChanges = localChanges.where((localChange) {
      return !remoteChanges.any(
        (remoteChange) => remoteChange.id == localChange.id,
      );
    }).toList()..sort((a, b) => a.timestamp.compareTo(b.timestamp));

    for (final change in newLocalChanges) {
      if (change.action == 3) {
        mergedCollectibles.removeWhere(
          (item) => item.bangumiItem.id == change.bangumiID,
        );
        continue;
      }

      final localCollectible = _findCollectible(
        localCollectibles,
        change.bangumiID,
      );
      if (localCollectible == null) {
        continue;
      }

      final changedCollectible = CollectedBangumi(
        localCollectible.bangumiItem,
        localCollectible.time,
        change.type,
        // [my修复] 变更回放保留原条目 section (里番区改类型不丢分区)
        section: localCollectible.section,
        // [my修复] 变更回放保留 bgmAssoc (同类丢失防复发)
        bgmAssoc: localCollectible.bgmAssoc,
      );
      final index = mergedCollectibles.indexWhere(
        (item) => item.bangumiItem.id == change.bangumiID,
      );

      if (change.action == 1) {
        if (index == -1) {
          mergedCollectibles.add(changedCollectible);
        } else {
          mergedCollectibles[index] = changedCollectible;
        }
      } else if (change.action == 2) {
        // [my修复 20261206] 更新记录晚于删除记录时（典型：删除传播升级
        // 过渡补的 action=2"以现状为准"记录），条目已被前一条删除回放
        // removeWhere（index=-1），原实现直接跳过 = 过渡无效、条目照样
        // 消失。更新比删除新 ⇒ 条目应以更新状态存在：缺失时按本地现存
        // 条目重建（changedCollectible 本就以 localCollectibles 为基底）。
        if (index == -1) {
          mergedCollectibles.add(changedCollectible);
        } else {
          mergedCollectibles[index] = changedCollectible;
        }
      }
    }

    // [my修复 20261206] 删除跨设备传播（缺陷 C）：回放之后按"本机∪远端
    // 变更记录中该条目最新一条"过滤，是删除则不进入合并结果。
    // 根因：原规则是"云端快照 ∪ 本地独有条目"，远端删除记录只用于回放
    // "本机新变更"，从不作用于本地独有条目；且本机删除记录被对端原样
    // 回传后不再回放 → 一台设备取消收藏后被另一台传回复活，追番区条目
    // 还会在下次 Bangumi 全量同步时被重新上传到 bgm。
    // - 无任何变更记录的条目保留（"里番收藏被清空"事故不重演）；
    // - 同秒且恰有一条是删除 → 取非删除那条（宁可多留）；
    // - 删除之后有更新的新增或更新记录 → 保留（改状态也算重新确认）；
    // - 被过滤且合并前本机存活的条目进 tombstonedLocalEntries 供上层备份。
    final allChanges = [...localChanges, ...remoteChanges];
    CollectedBangumiChange? latestChangeFor(int bangumiId) {
      CollectedBangumiChange? latest;
      for (final change in allChanges) {
        if (change.bangumiID != bangumiId) continue;
        if (latest == null) {
          latest = change;
          continue;
        }
        if (change.timestamp > latest.timestamp) {
          latest = change;
        } else if (change.timestamp == latest.timestamp &&
            (latest.action == 3) != (change.action == 3)) {
          // 同秒且恰有一方是删除 → 取非删除（宁可多留）。
          latest = change.action == 3 ? latest : change;
        }
      }
      return latest;
    }

    final tombstonedLocalEntries = <CollectedBangumi>[];
    final survivedCollectibles = <CollectedBangumi>[];
    for (final entry in mergedCollectibles) {
      final latest = latestChangeFor(entry.bangumiItem.id);
      if (latest != null && latest.action == 3) {
        if (localCollectibles.any(
          (local) => local.bangumiItem.id == entry.bangumiItem.id,
        )) {
          tombstonedLocalEntries.add(entry);
        }
        continue;
      }
      survivedCollectibles.add(entry);
    }
    mergedCollectibles
      ..clear()
      ..addAll(survivedCollectibles);

    final mergedChanges = <int, CollectedBangumiChange>{
      for (final change in remoteChanges) change.id: change,
      for (final change in newLocalChanges) change.id: change,
    }.values.toList();

    return CollectiblesMergeResult(
      collectibles: mergedCollectibles,
      changes: mergedChanges,
      tombstonedLocalEntries: tombstonedLocalEntries,
    );
  }

  static BangumiCollectiblesMergePlan planBangumi({
    required List<CollectedBangumi> localCollectibles,
    required List<BangumiCollection> remoteCollections,
    required BangumiSyncPriority priority,
  }) {
    // [my加固] 直连源条目 (哈希 id / 带源站播放页 URL) 不是真实 Bangumi
    // 条目, 上传必然 404 并中断整轮同步。旧版脏数据可能把它们写成
    // section=0 混进表番集, 这里在生成上传计划前无条件豁免。
    final localMap = {
      for (final item in localCollectibles)
        if (!CollectSectionRepair.isDirectSourceCollectible(item))
          item.bangumiItem.id: item,
    };
    final remoteMap = <int, BangumiCollection>{};
    for (final item in remoteCollections) {
      final remoteCollectType = item.type.toCollectType();
      if (!remoteCollectType.isCollected) {
        continue;
      }
      remoteMap[item.bangumiId] = item;
    }

    final localOnlyIds =
        localMap.keys.toSet().difference(remoteMap.keys.toSet()).toList()
          ..sort();
    final remoteOnlyIds =
        remoteMap.keys.toSet().difference(localMap.keys.toSet()).toList()
          ..sort();
    final sharedIds =
        localMap.keys.toSet().intersection(remoteMap.keys.toSet()).toList()
          ..sort();
    final mismatchIds = <int>[];
    for (final id in sharedIds) {
      if (localMap[id]!.type != remoteMap[id]!.type.toCollectType().value) {
        mismatchIds.add(id);
      }
    }

    final localOnlyUploads = [
      for (final id in localOnlyIds)
        BangumiUploadMutation(bangumiId: id, type: localMap[id]!.type),
    ];
    final remoteOnlyPuts = [
      for (final id in remoteOnlyIds)
        BangumiLocalMutation(
          collectible: _fromBangumiCollection(remoteMap[id]!),
          changeAction: 1,
        ),
    ];

    final conflictUploads = <BangumiUploadMutation>[];
    final conflictLocalUpdates = <BangumiLocalMutation>[];
    if (priority == BangumiSyncPriority.localFirst) {
      for (final id in mismatchIds) {
        conflictUploads.add(
          BangumiUploadMutation(bangumiId: id, type: localMap[id]!.type),
        );
      }
    } else if (priority == BangumiSyncPriority.bangumiFirst) {
      for (final id in mismatchIds) {
        conflictLocalUpdates.add(
          BangumiLocalMutation(
            collectible: _fromBangumiCollection(remoteMap[id]!),
            changeAction: 2,
          ),
        );
      }
    } else if (priority == BangumiSyncPriority.timeFirst) {
      for (final id in mismatchIds) {
        final localTime = localMap[id]!.time;
        final remoteTime = remoteMap[id]!.updatedAt;
        if (localTime.isAfter(remoteTime) ||
            localTime.isAtSameMomentAs(remoteTime)) {
          conflictUploads.add(
            BangumiUploadMutation(bangumiId: id, type: localMap[id]!.type),
          );
        } else {
          conflictLocalUpdates.add(
            BangumiLocalMutation(
              collectible: _fromBangumiCollection(remoteMap[id]!),
              changeAction: 2,
            ),
          );
        }
      }
    }

    return BangumiCollectiblesMergePlan(
      localOnlyUploads: localOnlyUploads,
      remoteOnlyPuts: remoteOnlyPuts,
      conflictUploads: conflictUploads,
      conflictLocalUpdates: conflictLocalUpdates,
    );
  }

  static CollectedBangumi _fromBangumiCollection(BangumiCollection remote) {
    final localType = remote.type.toCollectType();
    return CollectedBangumi(
      remote.toBangumiItem(),
      remote.updatedAt,
      localType.value,
    );
  }

  static CollectedBangumi? _findCollectible(
    List<CollectedBangumi> collectibles,
    int bangumiId,
  ) {
    for (final collectible in collectibles) {
      if (collectible.bangumiItem.id == bangumiId) {
        return collectible;
      }
    }
    return null;
  }

  static CollectedBangumi _copyCollectible(CollectedBangumi collectible) {
    // [my修复] 保留 section — 此前构造不带该参数 (默认 0), WebDAV 合并
    // 回写后里番区条目全部变表番 (迁移到追番 + 里番收藏清空的根因)
    // [my修复] 保留 bgmAssoc — 同类丢失: 合并重建不带该字段, 一次同步
    // 后关联元数据全清空并回传云端 (封面打回源站图 + bgm 寻址断裂)
    return CollectedBangumi(
      collectible.bangumiItem,
      collectible.time,
      collectible.type,
      section: collectible.section,
      bgmAssoc: collectible.bgmAssoc,
    );
  }

  CollectSyncMerger._();
}
