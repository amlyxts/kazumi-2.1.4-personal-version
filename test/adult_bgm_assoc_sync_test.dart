// [my新增 A6.1 20261209] 里番 bgm 关联同步 — 14 场景矩阵 (任务文档 §3-A6.1)。
// 全部用内存 WebDAV (test/support/memory_webdav.dart), 零真实云端请求。
// 场景: 双端并发 / 删除防复活 / 删除后重关联 / 首次迁移 / 旧版本设置同步
// 兼容 / 远端损坏 / 网络失败恢复 / 同步禁用 / start 幂等 / 同步中新变更 /
// 幂等防回声 / 损坏远端+本地删除 / 删除写入崩溃 / 重关联写入崩溃。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/adult_bgm_assoc_sync_service.dart';
import 'package:kazumi/services/sync/assets_sync_service.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'support/memory_webdav.dart';

const _assocPath = '/kazumiSync/adultBgmAssoc.json';
const _settingsPath = '/kazumiSync/settings.json';

Map<String, dynamic> _entry(int bgmId, int ts) => {
  'bgmId': bgmId,
  'nameCn': '名$bgmId',
  'name': 'n$bgmId',
  'score': 8.0,
  'coverUrl': '',
  'srcTitle': '',
  'ts': ts,
};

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
  final webDav = WebDav();
  late Directory directory;
  late PathProviderPlatform originalPaths;
  late MemoryWebDavClient client;
  var clock = 10000;

  /// 设备切换 (双端场景): 直接写存储两键 + 重建内存态 (模拟另一台设备)。
  Future<void> becomeDevice({
    Map<String, dynamic> entries = const {},
    Map<String, int> tombstones = const {},
  }) async {
    await GStorage.putSetting(SettingsKeys.adultBgmMap, jsonEncode(entries));
    await GStorage.putSetting(
      SettingsKeys.adultBgmMapTombstones,
      jsonEncode(tombstones),
    );
    BgmWebService.resetAssocStateForTest();
  }

  /// 发布次数 = 锁 staging 件上传数 (_publishRemoteFile 先传 staging 再
  /// MOVE 到目标, 目标本体不经 writeFromFile)。
  int assocPublishCount() => client.uploadedPaths
      .where((p) => p.startsWith('$_assocPath.lock.staging'))
      .length;

  Map<String, dynamic> remotePayload() {
    final raw = client.files[_assocPath];
    expect(raw, isNotNull, reason: '远端文件应已发布');
    final decoded = jsonDecode(raw!) as Map;
    return {
      'entries': Map.from(decoded['entries'] as Map),
      'tombstones': Map.from(decoded['tombstones'] as Map? ?? {}),
    };
  }

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp(
      'kazumi_assoc_sync_test_',
    );
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
    await GStorage.collectibles.clear();
  });

  setUp(() async {
    clock = 10000;
    BgmWebService.assocNowMillis = () => clock;
    await GStorage.putSetting(SettingsKeys.adultBgmMap, '');
    await GStorage.putSetting(SettingsKeys.adultBgmMapTombstones, '');
    await GStorage.putSetting(SettingsKeys.webDavEnableAdultBgmAssocSync, true);
    await GStorage.putSetting(SettingsKeys.webDavEnable, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableSettingsSync, false);
    await GStorage.putSetting(SettingsKeys.adultBgmAssocSyncUpdatedAt, 0);
    await GStorage.putSetting(SettingsKeys.adultBgmAssocSyncLastFailure, '');
    BgmWebService.resetAssocStateForTest();
    client = MemoryWebDavClient();
    webDav.client = client;
    webDav.publishOpsOverride = MemoryPublishOps(client);
    webDav.initialized = true;
    final tempDir = Directory('${directory.path}/webdavTemp');
    if (!tempDir.existsSync()) tempDir.createSync(recursive: true);
    webDav.webDavLocalTempDirectory = tempDir;
    final service = AdultBgmAssocSyncService.instance;
    service.stopForTest();
    service.webDavOverride = webDav;
  });

  tearDown(() async {
    AdultBgmAssocSyncService.instance.stopForTest();
    AdultBgmAssocSyncService.instance.webDavOverride = null;
    AssetsSyncService.instance.webDavOverride = null;
    BgmWebService.assocNowMillis = () => DateTime.now().millisecondsSinceEpoch;
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    expect(
      directory.uri.pathSegments.where((p) => p.isNotEmpty).last,
      startsWith('kazumi_assoc_sync_test_'),
    );
    await directory.delete(recursive: true);
  });

  group('场景 1-4: 双端合并语义', () {
    test('1 双端并发: A/B 各自修改不同键后互相合并 → 两键都保留, 最终一致', () async {
      // A 关联 k1 并发布
      await becomeDevice(entries: {'100': _entry(1, 100)});
      final service = AdultBgmAssocSyncService.instance;
      await service.syncNow();
      expect(remotePayload()['entries'].keys, ['100']);
      // B (本地 k2) 同步 → 远端并集
      await becomeDevice(entries: {'200': _entry(2, 200)});
      await service.syncNow();
      expect((remotePayload()['entries'] as Map).keys.toSet(), {'100', '200'});
      // A 再同步 → 双方最终状态一致
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await service.syncNow();
      final aLive = BgmWebService.loadMap().keys.toSet();
      expect(aLive, {'100', '200'});
      // B 视角复核
      await becomeDevice(entries: {'200': _entry(2, 200)});
      await service.syncNow();
      expect(BgmWebService.loadMap().keys.toSet(), aLive);
    });

    test('2 删除防复活: B 删键 K, A 持旧条目, 各方向合并 → K 最终删除', () async {
      final service = AdultBgmAssocSyncService.instance;
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await service.syncNow();
      // B 删除 k=100 (墓碑 t=200)
      await becomeDevice(tombstones: {'100': 200});
      await service.syncNow();
      expect(remotePayload()['entries'], isEmpty);
      expect(remotePayload()['tombstones']['100'], 200);
      // A 仍持旧条目 (墓碑尚未落地) → 同步后被墓碑压过
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await service.syncNow();
      expect(
        BgmWebService.loadMap().containsKey('100'),
        isFalse,
        reason: '墓碑赢, 删除落地',
      );
      expect(BgmWebService.loadTombstones()['100'], 200);
      // 重复合并不复活
      await service.syncNow();
      expect(BgmWebService.loadMap().containsKey('100'), isFalse);
      expect(remotePayload()['entries'], isEmpty);
    });

    test('3 删除后重新关联: ts 单调递增 → 条目恢复, 墓碑清除, B 合并后也恢复', () async {
      final service = AdultBgmAssocSyncService.instance;
      // 建立: A 有条目 + B 删除 (墓碑 200) 已同步
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await service.syncNow();
      await becomeDevice(tombstones: {'100': 200});
      await service.syncNow();
      // A 重新关联 (高水位含远端墓碑 200 → ts = now)
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await service.syncNow(); // A 先落地墓碑
      await BgmWebService.associate(
        '100',
        bgmId: 1,
        nameCn: '',
        name: 'a',
        score: 1,
        coverUrl: '',
      );
      final newTs = BgmWebService.loadMap()['100']!['ts'] as int;
      expect(newTs, greaterThan(200), reason: 'A1.1 单调化 (高水位含墓碑)');
      await service.syncNow();
      expect(remotePayload()['entries'].keys, ['100']);
      expect(remotePayload()['tombstones'], isEmpty, reason: 'e > t 丢墓碑');
      // B (仍持旧条目+旧墓碑) 合并后同样恢复
      await becomeDevice(
        entries: {'100': _entry(1, 100)},
        tombstones: {'100': 200},
      );
      await service.syncNow();
      expect(BgmWebService.loadMap().containsKey('100'), isTrue);
      expect(BgmWebService.loadTombstones().containsKey('100'), isFalse);
    });

    test('4 首次迁移: 本地旧 map (无 ts) — 远端空→保留并推送; 远端墓碑→旧条目被删', () async {
      final service = AdultBgmAssocSyncService.instance;
      // (a) 远端为空: 旧条目保留并推送 (ts=0 语义参与合并)
      await becomeDevice(
        entries: {
          '100': {
            'bgmId': 1,
            'nameCn': '',
            'name': 'old',
            'score': 8.0,
          }, // 无 ts
        },
      );
      await service.syncNow();
      expect(BgmWebService.loadMap().containsKey('100'), isTrue);
      expect((remotePayload()['entries'] as Map)['100'], isNotNull);
      // (b) 远端含墓碑: 旧条目 (ts=0) 被删
      client.files.remove(_assocPath);
      client.uploadedPaths.clear();
      await becomeDevice(
        entries: {
          '200': {'bgmId': 2, 'nameCn': '', 'name': 'old2', 'score': 8.0},
        },
      );
      // 远端预置墓碑 (模拟对端已删除)
      client.files[_assocPath] = jsonEncode({
        '_updatedAt': 1,
        'entries': {},
        'tombstones': {'200': 500},
      });
      // 条目存在 → 删除落地同时清条目字段
      await GStorage.putCollectible(
        CollectedBangumi(_item(200), DateTime.now(), 2, section: 1),
      );
      await service.syncNow();
      expect(BgmWebService.loadMap().containsKey('200'), isFalse);
      expect(GStorage.collectibles.get(200)!.bgmAssoc, isNull);
    });
  });

  group('场景 5-7: 通道兼容与故障', () {
    test('5 旧版本设置同步兼容: settings.json 含 adultBgmMap → 新版忽略该键', () async {
      // 本地真实数据 + 本地更新时间落后 (触发 pull 应用)
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await GStorage.putSetting(SettingsKeys.webDavSettingsSyncUpdatedAt, 0);
      // 旧客户端推送的 settings.json 含 adultBgmMap
      client.files[_settingsPath] = jsonEncode({
        '_updatedAt': 9999999999999,
        '_data': {
          'adultBgmMap': jsonEncode({
            '999': {'bgmId': 1},
          }),
          'defaultVolume': 42.0,
        },
      });
      await GStorage.putSetting(SettingsKeys.webDavEnableSettingsSync, true);
      await GStorage.putSetting(SettingsKeys.webDavEnable, true);
      AssetsSyncService.instance.webDavOverride = webDav;
      final applied = await AssetsSyncService.instance.syncSettingsNow();
      expect(applied, greaterThan(0), reason: 'defaultVolume 等正常键照常应用');
      // adultBgmMap 本地数据不被覆盖 (排除名单过滤)
      expect(BgmWebService.loadMap().containsKey('999'), isFalse);
      expect(BgmWebService.loadMap().containsKey('100'), isTrue);
      // 新版 export 不含该键 (回传 payload 无 adultBgmMap)
      final uploaded = jsonDecode(client.files[_settingsPath]!) as Map;
      expect((uploaded['_data'] as Map).containsKey('adultBgmMap'), isFalse);
    });

    test('6 远端 JSON 损坏 → 中止: 不发布、本地不变、错误可观测', () async {
      client.files[_assocPath] = 'CORRUPT{{{not json';
      await becomeDevice(entries: {'100': _entry(1, 100)});
      final service = AdultBgmAssocSyncService.instance;
      await expectLater(
        service.syncNow(),
        throwsA(isA<AdultBgmAssocCorruptException>()),
      );
      expect(client.uploadedPaths, isEmpty, reason: '禁止发布');
      expect(
        BgmWebService.loadMap().containsKey('100'),
        isTrue,
        reason: '本地数据不变',
      );
      final failure = GStorage.getSetting(
        SettingsKeys.adultBgmAssocSyncLastFailure,
      );
      expect(failure, isNotEmpty, reason: '错误可观测 (最近失败记录)');
      expect(failure, contains('损坏'));
    });

    test('7 网络失败恢复: 读失败/发布失败各一次, 随后恢复 → 无重复无丢数据', () async {
      final service = AdultBgmAssocSyncService.instance;
      // 读失败一次
      client.failReads = 1;
      await becomeDevice(entries: {'100': _entry(1, 100)});
      await expectLater(service.syncNow(), throwsA(anything));
      expect(client.uploadedPaths, isEmpty);
      expect(
        BgmWebService.loadMap().containsKey('100'),
        isTrue,
        reason: '本地不变',
      );
      // 恢复后下次同步成功
      await service.syncNow();
      expect((remotePayload()['entries'] as Map)['100'], isNotNull);
      // 发布失败一次 (本地 merge 幂等, 数据不重复)
      client.failUploads = 1;
      await becomeDevice(
        entries: {'100': _entry(1, 100), '200': _entry(2, 200)},
      );
      await expectLater(service.syncNow(), throwsA(anything));
      expect(assocPublishCount(), 1, reason: '失败的那次未落盘');
      // 恢复: 下次同步补齐且不丢不重
      await service.syncNow();
      expect((remotePayload()['entries'] as Map).keys.toSet(), {'100', '200'});
    });
  });

  group('场景 8-10: 开关与调度', () {
    test('8 同步禁用: 自动防抖不调度, 启动拉取不执行, 手动同步明确提示未开启', () async {
      await GStorage.putSetting(
        SettingsKeys.webDavEnableAdultBgmAssocSync,
        false,
      );
      final service = AdultBgmAssocSyncService.instance;
      // 手动同步: 明确抛出未开启 (不静默失败)
      await expectLater(service.syncNow(), throwsA(isA<Exception>()));
      // 自动路径: 本地变更 + 启动挂载 → 防抖 (2s) 与启动拉取 (5s) 窗口后
      // 仍零请求
      service.start();
      await BgmWebService.associate(
        '100',
        bgmId: 1,
        nameCn: '',
        name: 'a',
        score: 1,
        coverUrl: '',
      );
      await Future<void>.delayed(const Duration(milliseconds: 6200));
      expect(client.uploadedPaths, isEmpty, reason: '关闭态零请求');
      expect(client.files.containsKey(_assocPath), isFalse);
    });

    test('9 start() 重复调用: 订阅/定时器不重复, 只产生一次同步调度', () async {
      final service = AdultBgmAssocSyncService.instance;
      service.start();
      service.start();
      service.start();
      await BgmWebService.associate(
        '100',
        bgmId: 1,
        nameCn: '',
        name: 'a',
        score: 1,
        coverUrl: '',
      );
      await Future<void>.delayed(const Duration(milliseconds: 2800));
      expect(assocPublishCount(), 1, reason: '防抖去重 + single-flight → 单次发布');
    });

    test('10 同步中产生新变更 → 本轮结束后自动补推, 远端最终包含新条目', () async {
      var lateAdded = false;
      client.beforeUpload = () async {
        if (lateAdded) return;
        lateAdded = true;
        // 模拟同步进行中用户关联新条目 (epoch 增长)
        await BgmWebService.associate(
          '200',
          bgmId: 2,
          nameCn: '',
          name: 'late',
          score: 1,
          coverUrl: '',
        );
      };
      await becomeDevice(entries: {'100': _entry(1, 100)});
      final service = AdultBgmAssocSyncService.instance;
      final applied = await service.syncNow();
      expect(applied, greaterThanOrEqualTo(0));
      expect(assocPublishCount(), greaterThanOrEqualTo(2), reason: '补推一轮');
      expect((remotePayload()['entries'] as Map).keys.toSet(), {
        '100',
        '200',
      }, reason: '远端最终包含同步中产生的新条目');
    });
  });

  group('场景 11-14: 幂等与崩溃恢复', () {
    test('11 幂等: applyMerged 同一结果连续两次 → 第二次零写入/零事件/零调度', () async {
      // 远端预置条目 → 首次同步应用 >0
      client.files[_assocPath] = jsonEncode({
        '_updatedAt': 1,
        'entries': {'100': _entry(1, 50)},
        'tombstones': {},
      });
      final service = AdultBgmAssocSyncService.instance;
      final applied1 = await service.syncNow();
      expect(applied1, 1);
      final epochAfterFirst = BgmWebService.assocLocalEpoch;
      // 第二次同步: 零应用、零 localUserChange、epoch 不变 (无再调度)
      final events = <AdultBgmAssocChangeEvent>[];
      final sub = BgmWebService.assocChanges
          .where((e) => e.source == AdultBgmAssocChangeSource.localUserChange)
          .listen(events.add);
      final applied2 = await service.syncNow();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(applied2, 0, reason: '幂等: 零变更');
      expect(events, isEmpty, reason: '防回声: 零 localUserChange → 零调度');
      expect(BgmWebService.assocLocalEpoch, epochAfterFirst);
    });

    test('12 损坏远端 + 本地有删除: 不发布, 两边数据原样', () async {
      client.files[_assocPath] = '{"entries": broken';
      await becomeDevice(
        entries: {'100': _entry(1, 100)},
        tombstones: {'200': 300},
      );
      final before = BgmWebService.loadMap().keys.toSet();
      final beforeTombs = Map.of(BgmWebService.loadTombstones());
      final service = AdultBgmAssocSyncService.instance;
      await expectLater(
        service.syncNow(),
        throwsA(isA<AdultBgmAssocCorruptException>()),
      );
      expect(client.uploadedPaths, isEmpty);
      expect(BgmWebService.loadMap().keys.toSet(), before);
      expect(BgmWebService.loadTombstones(), beforeTombs);
      expect(client.files[_assocPath], '{"entries": broken', reason: '远端原样');
    });

    test('13 删除写入崩溃: 只写墓碑未删条目 → 重启判删, 同步后条目清除', () async {
      // 正常关联 (e=10000)
      await BgmWebService.associate(
        '100',
        bgmId: 1,
        nameCn: '',
        name: 'a',
        score: 1,
        coverUrl: '',
      );
      await GStorage.putCollectible(
        CollectedBangumi(_item(100), DateTime.now(), 2, section: 1),
      );
      await BgmWebService.associate(
        '100',
        bgmId: 1,
        nameCn: '',
        name: 'a',
        score: 1,
        coverUrl: '',
      );
      // 模拟"只写墓碑即中止": 墓碑 t=20000 > e, 条目仍存于 map
      await becomeDevice(
        entries: {'100': BgmWebService.loadMap()['100']!},
        tombstones: {'100': 20000},
      );
      expect(
        BgmWebService.assocFor(GStorage.collectibles.get(100)!),
        isNull,
        reason: '重启后读取守卫判删, 无用户可见闪烁',
      );
      // 同步 (远端空) → 合并裁决删除落地
      final service = AdultBgmAssocSyncService.instance;
      await service.syncNow();
      expect(BgmWebService.loadMap().containsKey('100'), isFalse);
      expect(GStorage.collectibles.get(100)!.bgmAssoc, isNull);
      expect(remotePayload()['entries'], isEmpty);
      expect(remotePayload()['tombstones']['100'], 20000);
    });

    test('14 重关联写入崩溃: 只写新条目未清墓碑 → 重启判存, 同步后墓碑清除', () async {
      // 崩溃半态: 新条目 e=250 + 旧墓碑 t=200 并存
      await becomeDevice(
        entries: {'100': _entry(1, 250)},
        tombstones: {'100': 200},
      );
      await GStorage.putCollectible(
        CollectedBangumi(
          _item(100),
          DateTime.now(),
          2,
          section: 1,
          bgmAssoc: _entry(1, 250),
        ),
      );
      expect(
        BgmWebService.assocFor(GStorage.collectibles.get(100)!),
        isNotNull,
        reason: 'e > t → 判存',
      );
      // 同步 → 墓碑丢弃, 条目上云
      final service = AdultBgmAssocSyncService.instance;
      await service.syncNow();
      expect(BgmWebService.loadTombstones().containsKey('100'), isFalse);
      expect(remotePayload()['tombstones'], isEmpty);
      expect((remotePayload()['entries'] as Map)['100'], isNotNull);
      // 对端 (旧条目+旧墓碑) 合并后同样恢复
      await becomeDevice(
        entries: {'100': _entry(1, 100)},
        tombstones: {'100': 200},
      );
      await service.syncNow();
      expect(BgmWebService.loadMap().containsKey('100'), isTrue);
      expect(BgmWebService.loadTombstones().containsKey('100'), isFalse);
    });
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
