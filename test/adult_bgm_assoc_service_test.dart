// [my新增 A3 20261209] bgm_web_service 关联数据模型业务测试:
// A3.1 写入顺序 + 崩溃恢复 / A3.2 applyMerged 幂等 / A3.3 事件分源
// (防同步回声) / A3.4 读取侧墓碑规则 / A1.1 单调 ts 落地 / 迁移备份。
// 全部走 GStorage 内存 Hive (setUpAll 临时目录), 零网络。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/modules/collect/adult_bgm_assoc_merge.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

BangumiItem _item(int id) => BangumiItem.fromJson({
  'id': id,
  'type': 2,
  'name': 'direct-$id',
  'name_cn': '',
  'summary': '',
  'date': '2024-01-01',
  'rating': {'rank': 0, 'score': 0.0, 'total': 0},
  'images': {'large': '', 'common': ''},
});

void main() {
  late Directory directory;
  late PathProviderPlatform originalPathProvider;
  var clock = 1000;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_assoc_test_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    expect(
      directory.uri.pathSegments.where((p) => p.isNotEmpty).last,
      startsWith('kazumi_assoc_test_'),
    );
    await directory.delete(recursive: true);
  });

  setUp(() async {
    clock = 1000;
    await GStorage.putSetting(SettingsKeys.adultBgmMap, '');
    await GStorage.putSetting(SettingsKeys.adultBgmMapTombstones, '');
    await GStorage.collectibles.clear();
    BgmWebService.resetAssocStateForTest();
    // 确定性时钟 (A1.1 单调化测试用)
    BgmWebService.assocNowMillis = () => clock;
  });

  tearDown(() {
    BgmWebService.assocNowMillis = () => DateTime.now().millisecondsSinceEpoch;
  });

  CollectedBangumi _collect(int id) => GStorage.collectibles.get(id)!;

  /// 预置里番区收藏 (条目字段双写需要条目存在, 孤儿键 no-op)。
  Future<void> _seedCollect(int id) async {
    await GStorage.putCollectible(
      CollectedBangumi(_item(id), DateTime.now(), 2, section: 1),
    );
  }

  test('A3 associate 写入单调 ts 并双写条目字段', () async {
    await _seedCollect(3001);
    await BgmWebService.associate(
      '3001',
      bgmId: 42,
      nameCn: '名',
      name: 'n',
      score: 8.0,
      coverUrl: '',
    );
    final v = BgmWebService.loadMap()['3001']!;
    expect(v['ts'], 1000, reason: '首次写入 ts = now');
    expect(_collect(3001).bgmAssoc!['ts'], 1000, reason: '双写字段含 ts');
  });

  test('A1.1 同毫秒先删后关联 → ts 严格递增, 条目存活', () async {
    await BgmWebService.associate(
      '3002',
      bgmId: 1,
      nameCn: '',
      name: 'a',
      score: 1,
      coverUrl: '',
    );
    expect(BgmWebService.loadMap()['3002']!['ts'], 1000);
    await BgmWebService.removeAssociation(
      '3002',
    ); // 墓碑 ts=1001? now=1000, 高水位1000 → 1001
    final tombTs = BgmWebService.loadTombstones()['3002'];
    clock = tombTs!; // 同一毫秒重新关联
    await BgmWebService.associate(
      '3002',
      bgmId: 2,
      nameCn: '',
      name: 'b',
      score: 2,
      coverUrl: '',
    );
    final newTs = BgmWebService.loadMap()['3002']!['ts'] as int;
    expect(newTs, greaterThan(tombTs), reason: '重关联 ts 必须严格大于墓碑');
    expect(BgmWebService.loadMap().containsKey('3002'), isTrue);
    expect(
      BgmWebService.loadTombstones().containsKey('3002'),
      isFalse,
      reason: '重关联清除墓碑',
    );
  });

  test('A1.1 时钟回拨 → 仍严格递增', () async {
    await BgmWebService.associate(
      '3003',
      bgmId: 1,
      nameCn: '',
      name: 'a',
      score: 1,
      coverUrl: '',
    );
    clock = 1; // 时钟大幅回拨
    await BgmWebService.associate(
      '3003',
      bgmId: 1,
      nameCn: '',
      name: 'a2',
      score: 1,
      coverUrl: '',
    );
    final values = BgmWebService.loadMap()['3003']!;
    expect(values['ts'] as int, 1001, reason: '高水位 +1, 不随回拨倒退');
  });

  test('A1.1 远端高水位 (已合并更大 ts) → 本地新写入仍严格更大', () async {
    final remoteMerged = AdultBgmAssocMergeResult(
      entries: {
        '3004': {'bgmId': 9, 'ts': 99999},
      },
      tombstones: {'3005': 123456},
      deletedKeys: {},
      stats: const AdultBgmAssocMergeStats(added: 2, removed: 0, conflicted: 0),
    );
    await BgmWebService.applyMerged(remoteMerged);
    await BgmWebService.associate(
      '3004',
      bgmId: 10,
      nameCn: '',
      name: 'x',
      score: 1,
      coverUrl: '',
    );
    expect(BgmWebService.loadMap()['3004']!['ts'], 100000);
    clock = 123456;
    await BgmWebService.associate(
      '3005',
      bgmId: 10,
      nameCn: '',
      name: 'y',
      score: 1,
      coverUrl: '',
    );
    expect(BgmWebService.loadMap()['3005']!['ts'], 123457);
  });

  test(
    'A3.4 assocFor: t=100 墓碑 + e=200 条目 → 读到关联; t=200 + e=100 → 空',
    () async {
      // e=200 条目 (条目字段带 ts=200), 本机墓碑 t=100
      final entry = _item(3101);
      await GStorage.putCollectible(
        CollectedBangumi(
          entry,
          DateTime.now(),
          2,
          section: 1,
          bgmAssoc: {'bgmId': 7, 'ts': 200},
        ),
      );
      await GStorage.putSetting(
        SettingsKeys.adultBgmMapTombstones,
        jsonEncode({'3101': 100}),
      );
      BgmWebService.resetAssocStateForTest();
      expect(
        BgmWebService.assocFor(_collect(3101)),
        isNotNull,
        reason: '旧墓碑不得屏蔽 ts 更新的新关联',
      );
      // t=200 vs e=100 → 删除
      await GStorage.putCollectible(
        CollectedBangumi(
          entry,
          DateTime.now(),
          2,
          section: 1,
          bgmAssoc: {'bgmId': 7, 'ts': 100},
        ),
      );
      await GStorage.putSetting(
        SettingsKeys.adultBgmMapTombstones,
        jsonEncode({'3101': 200}),
      );
      BgmWebService.resetAssocStateForTest();
      expect(BgmWebService.assocFor(_collect(3101)), isNull);
    },
  );

  test('A3.4 旧数据无 ts (0) 且墓碑存在 → 判删; loadMap 存活视图剔除', () async {
    await GStorage.putSetting(
      SettingsKeys.adultBgmMap,
      jsonEncode({
        '3201': {'bgmId': 3}, // 无 ts → 0
        '3202': {'bgmId': 4, 'ts': 500},
      }),
    );
    await GStorage.putSetting(
      SettingsKeys.adultBgmMapTombstones,
      jsonEncode({'3201': 100}),
    );
    BgmWebService.resetAssocStateForTest();
    final live = BgmWebService.loadMap();
    expect(live.containsKey('3201'), isFalse);
    expect(live.containsKey('3202'), isTrue);
  });

  test('A3.4 reverseCollectId 逐键守卫: 墓碑压过的条目字段不可反查', () async {
    final entry = _item(3301);
    await GStorage.putCollectible(
      CollectedBangumi(
        entry,
        DateTime.now(),
        2,
        section: 1,
        bgmAssoc: {'bgmId': 77, 'ts': 100},
      ),
    );
    await GStorage.putSetting(
      SettingsKeys.adultBgmMapTombstones,
      jsonEncode({'3301': 200}),
    );
    BgmWebService.resetAssocStateForTest();
    expect(BgmWebService.reverseCollectId(77), isNull);
    // ts 更新后 (重关联) 反查恢复
    await GStorage.putCollectible(
      CollectedBangumi(
        entry,
        DateTime.now(),
        2,
        section: 1,
        bgmAssoc: {'bgmId': 77, 'ts': 300},
      ),
    );
    BgmWebService.resetAssocStateForTest();
    expect(BgmWebService.reverseCollectId(77), 3301);
  });

  test('A3.1 崩溃恢复·删除只写墓碑: 重启后 assocFor 判删, 合并后条目清除', () async {
    await _seedCollect(3401);
    // 正常关联 (e=1000)
    await BgmWebService.associate(
      '3401',
      bgmId: 5,
      nameCn: '',
      name: 'a',
      score: 1,
      coverUrl: '',
    );
    final rawAfterAssociate = BgmWebService.loadMap()['3401']!;
    // 模拟"只写墓碑即中止": 手工写墓碑, 条目保留在存储
    await GStorage.putSetting(
      SettingsKeys.adultBgmMapTombstones,
      jsonEncode({'3401': 999999}),
    );
    await GStorage.putSetting(
      SettingsKeys.adultBgmMap,
      jsonEncode({'3401': Map<String, dynamic>.of(rawAfterAssociate)}),
    );
    // 重启 (重建缓存/高水位)
    BgmWebService.resetAssocStateForTest();
    expect(
      BgmWebService.assocFor(_collect(3401)),
      isNull,
      reason: 't >= e → 删除态, 不产生用户可见的闪烁关联',
    );
    // 合并 (本地原始态 vs 远端空) → 条目被清除
    final merged = mergeAdultBgmAssoc(
      localEntries: Map.of(BgmWebService.loadMap()),
      localTombstones: Map.of(BgmWebService.loadTombstones()),
      remoteEntries: {},
      remoteTombstones: {},
    );
    await BgmWebService.applyMerged(merged);
    expect(merged.entries.containsKey('3401'), isFalse);
    final storedRaw =
        jsonDecode(GStorage.getSetting(SettingsKeys.adultBgmMap) as String)
            as Map;
    expect(storedRaw.containsKey('3401'), isFalse, reason: '合并落地后条目从存储清除');
    expect(_collect(3401).bgmAssoc, isNull, reason: '条目字段同步清空');
  });

  test('A3.1 崩溃恢复·重关联只写条目: 重启后 assocFor 判存 (e > t), 合并后墓碑清除', () async {
    await _seedCollect(3402);
    // 先建立关联 + 删除 (墓碑 t=1001)
    await BgmWebService.associate(
      '3402',
      bgmId: 5,
      nameCn: '',
      name: 'a',
      score: 1,
      coverUrl: '',
    );
    await BgmWebService.removeAssociation('3402');
    final tombTs = BgmWebService.loadTombstones()['3402']!;
    // 模拟"只写新条目未清墓碑即中止": 新条目 ts = tombTs + 5
    final reentry = Map<String, dynamic>.of(<String, dynamic>{
      'bgmId': 6,
      'nameCn': '',
      'name': 'b',
      'score': 2.0,
      'coverUrl': '',
      'srcTitle': '',
      'ts': tombTs + 5,
    });
    await GStorage.putSetting(
      SettingsKeys.adultBgmMap,
      jsonEncode({'3402': reentry}),
    );
    BgmWebService.resetAssocStateForTest();
    expect(
      BgmWebService.assocFor(_collect(3402)),
      isNotNull,
      reason: 'e > t → 条目存活',
    );
    // 合并 → 墓碑被丢弃
    final merged = mergeAdultBgmAssoc(
      localEntries: Map.of(BgmWebService.loadMap()),
      localTombstones: Map.of(BgmWebService.loadTombstones()),
      remoteEntries: {},
      remoteTombstones: {},
    );
    expect(merged.tombstones.containsKey('3402'), isFalse, reason: 'e > t 丢墓碑');
    await BgmWebService.applyMerged(merged);
    expect(BgmWebService.loadTombstones().containsKey('3402'), isFalse);
  });

  test('A3.2 applyMerged 幂等: 同一 merged 结果连续两次 → 第二次零写入零事件', () async {
    await BgmWebService.associate(
      '3501',
      bgmId: 1,
      nameCn: '',
      name: 'a',
      score: 1,
      coverUrl: '',
    );
    final remote = AdultBgmAssocMergeResult(
      entries: {
        '3501': BgmWebService.loadMap()['3501']!,
        '3502': {'bgmId': 8, 'ts': 55},
      },
      tombstones: {'3503': 66},
      deletedKeys: {},
      stats: const AdultBgmAssocMergeStats(added: 1, removed: 0, conflicted: 0),
    );
    final applied1 = await BgmWebService.applyMerged(remote);
    expect(applied1, greaterThan(0));
    final epochAfterAssociate = BgmWebService.assocLocalEpoch;
    expect(epochAfterAssociate, 1);
    final events = <AdultBgmAssocChangeEvent>[];
    final sub = BgmWebService.assocChanges.listen(events.add);
    await Future<void>.delayed(Duration.zero);
    events.clear();
    final applied2 = await BgmWebService.applyMerged(remote);
    expect(applied2, 0, reason: '幂等: 零变更');
    await Future<void>.delayed(Duration.zero);
    expect(
      events.where(
        (e) => e.source == AdultBgmAssocChangeSource.localUserChange,
      ),
      isEmpty,
      reason: '零 localUserChange (防回声)',
    );
    expect(
      BgmWebService.assocLocalEpoch,
      epochAfterAssociate,
      reason: 'applyMerged 不推 epoch',
    );
    await sub.cancel();
  });

  test(
    'A3.3 事件分源: applyMerged 只发 remoteApplied; associate 发 localUserChange',
    () async {
      final events = <AdultBgmAssocChangeEvent>[];
      final sub = BgmWebService.assocChanges.listen(events.add);
      await BgmWebService.associate(
        '3601',
        bgmId: 1,
        nameCn: '',
        name: 'a',
        score: 1,
        coverUrl: '',
      );
      // merged 结果须含本地存活条目 (真实流程 merge 并集产出; 本地键只可能
      // 经 deletedKeys 消失)
      final merged = AdultBgmAssocMergeResult(
        entries: {
          '3601': BgmWebService.loadMap()['3601']!,
          '3602': {'bgmId': 2, 'ts': 77},
        },
        tombstones: {},
        deletedKeys: {},
        stats: const AdultBgmAssocMergeStats(
          added: 1,
          removed: 0,
          conflicted: 0,
        ),
      );
      await BgmWebService.applyMerged(merged);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      final local = events
          .where((e) => e.source == AdultBgmAssocChangeSource.localUserChange)
          .toList();
      final remote = events
          .where((e) => e.source == AdultBgmAssocChangeSource.remoteApplied)
          .toList();
      expect(local.map((e) => e.key), ['3601']);
      expect(remote.map((e) => e.key), ['3602']);
      expect(BgmWebService.assocLocalEpoch, 1, reason: '仅本地变更推 epoch');
    },
  );

  test('A3.2 applyMerged 删除落地: deletedKeys 清条目 bgmAssoc 字段', () async {
    await _seedCollect(3701);
    await BgmWebService.associate(
      '3701',
      bgmId: 3,
      nameCn: '',
      name: 'a',
      score: 1,
      coverUrl: '',
    );
    expect(_collect(3701).bgmAssoc, isNotNull);
    final merged = AdultBgmAssocMergeResult(
      entries: {},
      tombstones: {'3701': 1500}, // t >= e (条目 ts=1000) → 删除态成立
      deletedKeys: {'3701'},
      stats: const AdultBgmAssocMergeStats(added: 0, removed: 1, conflicted: 0),
    );
    await BgmWebService.applyMerged(merged);
    expect(_collect(3701).bgmAssoc, isNull, reason: '删除态条目字段清空 (随收藏同步传播)');
    expect(BgmWebService.loadMap().containsKey('3701'), isFalse);
    expect(BgmWebService.loadTombstones()['3701'], 1500);
  });

  test('§10 迁移备份: 存在无 ts 旧条目时写当日备份, 幂等跳过', () async {
    await GStorage.putSetting(
      SettingsKeys.adultBgmMap,
      jsonEncode({
        '3801': {'bgmId': 1}, // 旧数据无 ts
      }),
    );
    BgmWebService.resetAssocStateForTest();
    final backupDir = Directory('${directory.path}/backup_test');
    await backupDir.create(recursive: true);
    final path1 = await BgmWebService.backupRawMapForMigration(to: backupDir);
    expect(path1, isNotNull);
    expect(File(path1!).existsSync(), isTrue);
    final decoded = jsonDecode(File(path1).readAsStringSync()) as Map;
    expect(decoded.containsKey('3801'), isTrue);
    // 当日已备份 → 跳过
    final path2 = await BgmWebService.backupRawMapForMigration(to: backupDir);
    expect(path2, isNull);
    // 全部带 ts (已迁移) → 不写
    await GStorage.putSetting(
      SettingsKeys.adultBgmMap,
      jsonEncode({
        '3801': {'bgmId': 1, 'ts': 9},
      }),
    );
    BgmWebService.resetAssocStateForTest();
    final path3 = await BgmWebService.backupRawMapForMigration(to: backupDir);
    expect(path3, isNull);
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
