import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/modules/bangumi/bangumi_collection.dart';
import 'package:kazumi/modules/bangumi/bangumi_collection_type.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/sync_priority.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_repair.dart';
import 'package:kazumi/modules/collect/collect_sync_merger.dart';
import 'package:kazumi/modules/collect/collect_sync_plan.dart';
import 'package:kazumi/modules/collect/collect_type.dart';

void main() {
  group('CollectSyncPlan', () {
    test('keeps WebDAV history-only mode out of collectible sync', () {
      const plan = CollectSyncPlan(
        webDavEnabled: true,
        webDavCollectiblesEnabled: false,
        bangumiEnabled: false,
      );

      expect(plan.shouldSyncWebDavCollectibles, isFalse);
      expect(plan.shouldSyncBangumi, isFalse);
      expect(plan.canSync, isFalse);
    });

    test('allows Bangumi-only sync while WebDAV is enabled for history', () {
      const plan = CollectSyncPlan(
        webDavEnabled: true,
        webDavCollectiblesEnabled: false,
        bangumiEnabled: true,
      );

      expect(plan.shouldSyncWebDavCollectibles, isFalse);
      expect(plan.shouldSyncBangumi, isTrue);
      expect(plan.canSync, isTrue);
    });

    test('allows WebDAV-only collectible sync', () {
      const plan = CollectSyncPlan(
        webDavEnabled: true,
        webDavCollectiblesEnabled: true,
        bangumiEnabled: false,
      );

      expect(plan.shouldSyncWebDavCollectibles, isTrue);
      expect(plan.shouldSyncBangumi, isFalse);
      expect(plan.canSync, isTrue);
    });

    test('uploads back to WebDAV only after both sources finished', () {
      const plan = CollectSyncPlan(
        webDavEnabled: true,
        webDavCollectiblesEnabled: true,
        bangumiEnabled: true,
      );

      expect(
        plan.shouldUploadWebDavAfterBangumi(
          webDavSynced: true,
          bangumiSynced: true,
        ),
        isTrue,
      );
      expect(
        plan.shouldUploadWebDavAfterBangumi(
          webDavSynced: true,
          bangumiSynced: false,
        ),
        isFalse,
      );
    });
  });

  group('CollectSyncMerger', () {
    test('merges local change log into WebDAV collectibles', () {
      final mergeResult = CollectSyncMerger.mergeWebDav(
        localCollectibles: [
          _collect(1, CollectType.watching, 10),
          _collect(2, CollectType.watched, 20),
          _collect(3, CollectType.abandoned, 30),
        ],
        localChanges: [
          _change(10, 1, 1, CollectType.watching, 10),
          _change(11, 2, 2, CollectType.watched, 20),
          _change(12, 3, 3, CollectType.abandoned, 30),
        ],
        remoteCollectibles: [
          _collect(2, CollectType.planToWatch, 5),
          _collect(3, CollectType.watching, 5),
          _collect(4, CollectType.onHold, 5),
        ],
        remoteChanges: [_change(9, 4, 1, CollectType.onHold, 5)],
      );

      expect(_typesById(mergeResult.collectibles), {
        1: CollectType.watching.value,
        2: CollectType.watched.value,
        4: CollectType.onHold.value,
      });
      expect(mergeResult.changes.map((change) => change.id), [9, 10, 11, 12]);
    });

    test(
      'keeps bgmAssoc through merge copy (local-only and remote entries)',
      () {
        const assoc = {
          'bgmId': 505266,
          'nameCn': 'n',
          'name': 'o',
          'score': 3.5,
          'coverUrl': 'https://lain.bgm.tv/x.jpg',
          'srcTitle': 's',
        };
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [
            // 本地独有条目 (远端无) — 经 _copyCollectible 保留
            _collect(1, CollectType.watching, 10, section: 1, bgmAssoc: assoc),
          ],
          localChanges: const [],
          remoteCollectibles: [
            // 远端条目 (本机也有) — 合并回放重建
            _collect(2, CollectType.watched, 5, section: 1, bgmAssoc: assoc),
          ],
          remoteChanges: const [],
        );

        expect(mergeResult.collectibles, hasLength(2));
        for (final c in mergeResult.collectibles) {
          expect(c.section, 1);
          expect(c.bgmAssoc?['bgmId'], 505266);
          expect(c.bgmAssoc?['coverUrl'], 'https://lain.bgm.tv/x.jpg');
          expect(c.bgmAssoc?['srcTitle'], 's');
        }
      },
    );

    test('keeps bgmAssoc through local change replay', () {
      const assoc = {'bgmId': 338672, 'srcTitle': 's'};
      final mergeResult = CollectSyncMerger.mergeWebDav(
        localCollectibles: [
          _collect(1, CollectType.watching, 10, section: 1, bgmAssoc: assoc),
        ],
        localChanges: [
          // 里番区改类型 (action=2 update) — 回放重建不丢关联字段
          _change(10, 1, 2, CollectType.watched, 20),
        ],
        remoteCollectibles: const [],
        remoteChanges: const [],
      );

      final replayed = mergeResult.collectibles.single;
      expect(replayed.type, CollectType.watched.value);
      expect(replayed.section, 1);
      expect(replayed.bgmAssoc?['bgmId'], 338672);
    });

    // [my新增 20261206] 删除跨设备传播（缺陷 C）：合并结果以"本机∪远端变更
    // 记录中该条目最新一条"为准，是删除则不进入合并结果；同秒冲突保留；
    // 无记录条目保留；删除后有更新的新增或更新记录则保留（改状态也算重新
    // 确认）。被过滤且合并前本机存活的条目进 tombstonedLocalEntries 供备份。
    group('删除跨设备传播（墓碑过滤）', () {
      test('远端删除记录 + 本地独有条目 → 不进合并结果，进 tombstoned', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [_collect(1, CollectType.watching, 10)],
          localChanges: const [],
          remoteCollectibles: const [],
          remoteChanges: [_change(100, 1, 3, CollectType.watching, 20)],
        );

        expect(_typesById(mergeResult.collectibles), isEmpty);
        expect(
          mergeResult.tombstonedLocalEntries.map((e) => e.bangumiItem.id),
          [1],
        );
      });

      test('远端快照有、本地没有 + 本机删除被回传 → 不复活，tombstoned 为空', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: const [],
          localChanges: [_change(100, 1, 3, CollectType.watching, 10)],
          remoteCollectibles: [_collect(1, CollectType.watching, 5)],
          remoteChanges: [
            // 本机的删除记录被对端原样回传（同 id）
            _change(100, 1, 3, CollectType.watching, 10),
          ],
        );

        expect(_typesById(mergeResult.collectibles), isEmpty);
        expect(
          mergeResult.tombstonedLocalEntries,
          isEmpty,
          reason: '只出现在远端快照的条目不算本机丢失',
        );
      });

      test('删除之后有更新的新增记录 → 保留（改状态算重新确认）', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [_collect(1, CollectType.watching, 10)],
          localChanges: [_change(101, 1, 1, CollectType.watched, 10)],
          remoteCollectibles: [_collect(1, CollectType.watching, 5)],
          remoteChanges: [_change(100, 1, 3, CollectType.watching, 5)],
        );

        expect(_typesById(mergeResult.collectibles), {
          1: CollectType.watched.value,
        });
        expect(mergeResult.tombstonedLocalEntries, isEmpty);
      });

      test('删除之后有更新的更新记录 → 保留，状态为更新记录的状态', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [_collect(1, CollectType.watching, 10)],
          localChanges: [_change(101, 1, 2, CollectType.watched, 10)],
          remoteCollectibles: [_collect(1, CollectType.watching, 5)],
          remoteChanges: [_change(100, 1, 3, CollectType.watching, 5)],
        );

        expect(_typesById(mergeResult.collectibles), {
          1: CollectType.watched.value,
        });
      });

      test('删除与新增时间戳相同 → 保留（宁多留）', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [_collect(1, CollectType.watching, 10)],
          localChanges: [_change(101, 1, 1, CollectType.watched, 10)],
          remoteCollectibles: [_collect(1, CollectType.watching, 5)],
          remoteChanges: [_change(100, 1, 3, CollectType.watching, 10)],
        );

        expect(_typesById(mergeResult.collectibles), {
          1: CollectType.watched.value,
        });
      });

      test('本地独有且无任何变更记录 → 保留（里番清空事故不重演）', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [
            _collect(1, CollectType.watching, 10, section: 1),
          ],
          localChanges: const [],
          remoteCollectibles: const [],
          remoteChanges: const [],
        );

        expect(_typesById(mergeResult.collectibles), {
          1: CollectType.watching.value,
        });
        expect(mergeResult.tombstonedLocalEntries, isEmpty);
      });

      test('只有新增/更新记录，没有删除 → 照常保留', () {
        final mergeResult = CollectSyncMerger.mergeWebDav(
          localCollectibles: [_collect(1, CollectType.watching, 10)],
          localChanges: [
            _change(100, 1, 1, CollectType.watching, 5),
            _change(101, 1, 2, CollectType.watched, 10),
          ],
          remoteCollectibles: const [],
          remoteChanges: const [],
        );

        expect(_typesById(mergeResult.collectibles), {
          1: CollectType.watched.value,
        });
      });
    });

    test('plans Bangumi changes after local and WebDAV already diverged', () {
      final webDavResult = CollectSyncMerger.mergeWebDav(
        localCollectibles: [_collect(1, CollectType.watching, 10)],
        localChanges: [_change(10, 1, 1, CollectType.watching, 10)],
        remoteCollectibles: [
          _collect(2, CollectType.watched, 5),
          _collect(4, CollectType.onHold, 5),
        ],
        remoteChanges: [
          _change(9, 2, 1, CollectType.watched, 5),
          _change(8, 4, 1, CollectType.onHold, 5),
        ],
      );

      final bangumiPlan = CollectSyncMerger.planBangumi(
        localCollectibles: webDavResult.collectibles,
        remoteCollections: [
          _remote(1, BangumiCollectionType.watched, 40),
          _remote(2, BangumiCollectionType.watched, 20),
          _remote(3, BangumiCollectionType.onHold, 30),
        ],
        priority: BangumiSyncPriority.bangumiFirst,
      );

      expect(bangumiPlan.totalOperations, 3);
      expect(bangumiPlan.localOnlyUploads.map((upload) => upload.bangumiId), [
        4,
      ]);
      expect(
        bangumiPlan.localOnlyUploads.single.type,
        CollectType.onHold.value,
      );
      expect(
        bangumiPlan.remoteOnlyPuts.map(
          (mutation) => mutation.collectible.bangumiItem.id,
        ),
        [3],
      );
      expect(
        bangumiPlan.conflictLocalUpdates.map(
          (mutation) => mutation.collectible.bangumiItem.id,
        ),
        [1],
      );
      expect(
        bangumiPlan.conflictLocalUpdates.single.collectible.type,
        CollectType.watched.value,
      );
      expect(bangumiPlan.conflictUploads, isEmpty);
    });

    test(
      'uses local priority and skips unsupported Bangumi collection types',
      () {
        final plan = CollectSyncMerger.planBangumi(
          localCollectibles: [_collect(1, CollectType.watching, 10)],
          remoteCollections: [
            _remote(1, BangumiCollectionType.watched, 40),
            _remote(2, BangumiCollectionType.unknown, 50),
          ],
          priority: BangumiSyncPriority.localFirst,
        );

        expect(plan.totalOperations, 1);
        expect(plan.conflictUploads.single.bangumiId, 1);
        expect(plan.conflictUploads.single.type, CollectType.watching.value);
        expect(plan.remoteOnlyPuts, isEmpty);
        expect(plan.conflictLocalUpdates, isEmpty);
      },
    );

    test(
      'resolves conflicts with timeFirst (local newer, remote newer, same moment)',
      () {
        final plan = CollectSyncMerger.planBangumi(
          localCollectibles: [
            // id 1: local newer (timestamp 50 vs remote 10)
            _collect(1, CollectType.watching, 50),
            // id 2: remote newer (timestamp 10 vs remote 50)
            _collect(2, CollectType.planToWatch, 10),
            // id 3: same moment (timestamp 30 vs remote 30) -> default to local (conflictUploads)
            _collect(3, CollectType.onHold, 30),
            // id 4: local only
            _collect(4, CollectType.watched, 20),
          ],
          remoteCollections: [
            _remote(1, BangumiCollectionType.watched, 10),
            _remote(2, BangumiCollectionType.watched, 50),
            _remote(3, BangumiCollectionType.abandoned, 30),
            // id 5: remote only
            _remote(5, BangumiCollectionType.planToWatch, 40),
          ],
          priority: BangumiSyncPriority.timeFirst,
        );

        expect(plan.totalOperations, 5);
        // local only upload
        expect(plan.localOnlyUploads.map((u) => u.bangumiId), [4]);
        expect(plan.localOnlyUploads.single.type, CollectType.watched.value);
        // remote only put
        expect(plan.remoteOnlyPuts.map((p) => p.collectible.bangumiItem.id), [
          5,
        ]);
        expect(
          plan.remoteOnlyPuts.single.collectible.type,
          CollectType.planToWatch.value,
        );
        // conflict uploads: id 1 (local newer), id 3 (same moment)
        expect(plan.conflictUploads.map((u) => u.bangumiId), [1, 3]);
        expect(
          plan.conflictUploads.firstWhere((u) => u.bangumiId == 1).type,
          CollectType.watching.value,
        );
        expect(
          plan.conflictUploads.firstWhere((u) => u.bangumiId == 3).type,
          CollectType.onHold.value,
        );
        // conflict local updates: id 2 (remote newer)
        expect(
          plan.conflictLocalUpdates.map((u) => u.collectible.bangumiItem.id),
          [2],
        );
        expect(
          plan.conflictLocalUpdates.single.collectible.type,
          CollectType.watched.value,
        );
      },
    );
  });

  group('CollectSectionRepair', () {
    test('detects direct-source entries by playback URL or hash id', () {
      expect(
        CollectSectionRepair.isDirectSourceCollectible(
          _collect(
            1,
            CollectType.watching,
            10,
            info: 'https://example.com/watch?v=abc',
          ),
        ),
        isTrue,
      );
      expect(
        CollectSectionRepair.isDirectSourceCollectible(
          _collect(123456789, CollectType.watching, 10),
        ),
        isTrue,
      );
      expect(
        CollectSectionRepair.isDirectSourceCollectible(
          _collect(12345, CollectType.watching, 10),
        ),
        isFalse,
      );
    });

    test('flags only direct entries recorded in the main section', () {
      final misplaced = _collect(
        1,
        CollectType.watching,
        10,
        info: 'https://example.com/watch?v=a',
      );
      final inAdultSection = _collect(
        2,
        CollectType.watching,
        10,
        section: 1,
        info: 'https://example.com/watch?v=b',
      );
      final normal = _collect(3, CollectType.watching, 10);

      final found = CollectSectionRepair.findMisplacedDirectCollectibles([
        misplaced,
        inAdultSection,
        normal,
      ]);

      expect(found.map((c) => c.bangumiItem.id), [1]);
    });

    test('excludes direct-source entries from Bangumi upload plans', () {
      final plan = CollectSyncMerger.planBangumi(
        localCollectibles: [
          _collect(1, CollectType.watching, 10),
          _collect(
            123456789,
            CollectType.watching,
            20,
            info: 'https://example.com/watch?v=hash',
          ),
        ],
        remoteCollections: const [],
        priority: BangumiSyncPriority.localFirst,
      );

      expect(plan.localOnlyUploads.map((upload) => upload.bangumiId), [1]);
    });
  });

  group('BangumiSyncPriority', () {
    test('fromValue maps correctly including timeFirst and fallback', () {
      expect(BangumiSyncPriority.fromValue(0), BangumiSyncPriority.localFirst);
      expect(
        BangumiSyncPriority.fromValue(1),
        BangumiSyncPriority.bangumiFirst,
      );
      expect(BangumiSyncPriority.fromValue(2), BangumiSyncPriority.timeFirst);
      expect(
        BangumiSyncPriority.fromValue(999),
        BangumiSyncPriority.localFirst,
      );
      expect(BangumiSyncPriority.timeFirst.value, 2);
      expect(BangumiSyncPriority.timeFirst.label, '最新优先');
    });
  });

  group('BangumiCollection.fromJson', () {
    test('parses normal JSON correctly', () {
      final collection = BangumiCollection.fromJson({
        'updated_at': '2026-08-30T14:00:00Z',
        'type': 2,
        'subject': {
          'id': 12345,
          'date': '2026-04-01',
          'name': 'Original Name',
          'name_cn': '中文名',
          'short_summary': '这是一部动画',
          'score': 8.5,
          'eps': 24,
          'rank': 42,
          'images': {'large': 'https://example.com/large.jpg'},
          'tags': [
            {'name': '科幻', 'count': 100},
          ],
        },
      });

      expect(collection.bangumiId, 12345);
      expect(collection.name, 'Original Name');
      expect(collection.nameCn, '中文名');
      expect(collection.shortSummary, '这是一部动画');
      expect(collection.score, 8.5);
      expect(collection.eps, 24);
      expect(collection.rank, 42);
      expect(collection.type, BangumiCollectionType.watched);
      expect(collection.updatedAt, DateTime.parse('2026-08-30T14:00:00Z'));
      expect(collection.images['large'], 'https://example.com/large.jpg');
      expect(collection.tags.length, 1);
    });

    test(
      'handles missing or malformed fields defensively while requiring valid updated_at',
      () {
        final collection = BangumiCollection.fromJson({
          'updated_at': '2026-08-30T14:00:00Z',
          'type': 1,
          'subject': {
            'id': 999,
            'score': 7, // integer instead of double
            // missing short_summary, eps, rank, images, tags
          },
        });

        expect(collection.bangumiId, 999);
        expect(collection.score, 7.0);
        expect(collection.shortSummary, '');
        expect(collection.eps, 0);
        expect(collection.rank, 0);
        expect(collection.updatedAt, DateTime.parse('2026-08-30T14:00:00Z'));
        expect(collection.images['large'], '');
        expect(collection.tags, isEmpty);
      },
    );

    test('throws FormatException on missing, empty, or invalid updated_at', () {
      expect(
        () => BangumiCollection.fromJson({
          'type': 1,
          'subject': {'id': 999},
        }),
        throwsA(isA<FormatException>()),
      );

      expect(
        () => BangumiCollection.fromJson({
          'updated_at': '',
          'type': 1,
          'subject': {'id': 999},
        }),
        throwsA(isA<FormatException>()),
      );

      expect(
        () => BangumiCollection.fromJson({
          'updated_at': 'invalid-date-string',
          'type': 1,
          'subject': {'id': 999},
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('falls back to subject_id when subject.id is missing', () {
      final collection = BangumiCollection.fromJson({
        'updated_at': '2026-08-30T14:00:00Z',
        'subject_id': 888,
        'type': 1,
        'subject': {'name': 'Fallback Name'},
      });
      expect(collection.bangumiId, 888);
      expect(collection.name, 'Fallback Name');
    });

    test('throws FormatException when subject id is missing or invalid', () {
      expect(
        () => BangumiCollection.fromJson({
          'type': 1,
          'subject': {'name': 'No ID'},
        }),
        throwsA(isA<FormatException>()),
      );

      expect(
        () => BangumiCollection.fromJson({
          'subject_id': 0,
          'type': 1,
          'subject': {'id': 0, 'name': 'Zero ID'},
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

CollectedBangumi _collect(
  int id,
  CollectType type,
  int timestamp, {
  int section = 0,
  String info = '',
  Map<String, dynamic>? bgmAssoc,
}) {
  return CollectedBangumi(
    _item(id, info: info),
    DateTime.fromMillisecondsSinceEpoch(timestamp * 1000),
    type.value,
    section: section,
    bgmAssoc: bgmAssoc,
  );
}

CollectedBangumiChange _change(
  int id,
  int bangumiId,
  int action,
  CollectType type,
  int timestamp,
) {
  return CollectedBangumiChange(id, bangumiId, action, type.value, timestamp);
}

BangumiCollection _remote(int id, BangumiCollectionType type, int timestamp) {
  return BangumiCollection(
    id,
    '2026-01-01',
    DateTime.fromMillisecondsSinceEpoch(timestamp * 1000),
    type,
    'subject $id',
    '条目 $id',
    '',
    0,
    12,
    0,
    const {'large': '', 'common': '', 'medium': '', 'small': '', 'grid': ''},
    const [],
  );
}

BangumiItem _item(int id, {String info = ''}) {
  return BangumiItem(
    id: id,
    type: 2,
    name: 'subject $id',
    nameCn: '条目 $id',
    summary: '',
    airDate: '2026-01-01',
    airWeekday: 4,
    rank: 0,
    images: const {
      'large': '',
      'common': '',
      'medium': '',
      'small': '',
      'grid': '',
    },
    tags: const <BangumiTag>[],
    alias: const [],
    ratingScore: 0,
    votes: 0,
    votesCount: const [],
    info: info,
  );
}

Map<int, int> _typesById(List<CollectedBangumi> collectibles) {
  return {
    for (final collectible in collectibles)
      collectible.bangumiItem.id: collectible.type,
  };
}
