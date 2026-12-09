import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/repositories/collect_crud_repository.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my修复 F4 20261128] 收藏取消统一入口单测（修 P1-1 源搜索取消不联动
/// bgm 删除的缺口，语义已由用户拍板）：
/// 1. 无关联映射（纯直连收藏）→ 仅本地删除；
/// 2. 有关联映射 + bgm 网页删除成功 → 清映射 + 删本地（变更日志照记）；
/// 3. 有关联映射 + bgm 网页删除失败 → 映射与本地条目全部保留 +
///    bgmWebRemoveFailed 置位（不静默清理）；
/// 4. 失败后重试成功 → 收敛（标志清除、删除完成）。
/// bgm 网页删除通道经 bgmWebRemoverForTest 注入，单测不起 webview。
BangumiItem _directItem(int id) => BangumiItem.fromJson({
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
  late CollectController controller;

  setUpAll(() async {
    // KazumiDialog.showToast 走 GlobalKey 查 ScaffoldMessenger，需要绑定。
    TestWidgetsFlutterBinding.ensureInitialized();
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_cancel_test_');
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
    await GStorage.collectibles.clear();
    await GStorage.collectChanges.clear();
    // 映射静态缓存隔离。[my修改 A3 20261209] loadMap 改存活视图 (返回
    // 副本, 内联变更不再落存储), 清缓存改走 resetAssocStateForTest +
    // 清存储两键 (含墓碑)。
    await GStorage.putSetting(SettingsKeys.adultBgmMap, '');
    await GStorage.putSetting(SettingsKeys.adultBgmMapTombstones, '');
    BgmWebService.resetAssocStateForTest();
    controller = CollectController(CollectCrudRepository());
  });

  test('无关联映射：仅本地删除（现状语义）', () async {
    final item = _directItem(3001);
    await controller.addCollectLocalOnly(item, type: 2, section: 1);
    expect(GStorage.collectibles.get(3001), isNotNull);

    final ok = await controller.cancelCollect(item);

    expect(ok, isTrue);
    expect(GStorage.collectibles.get(3001), isNull);
    expect(controller.bgmWebRemoveFailed, isFalse);
    // 删除传播：变更日志 action=3
    expect(
      GStorage.collectChanges.values.any(
        (c) => c.bangumiID == 3001 && c.action == 3,
      ),
      isTrue,
    );
  });

  test('有关联映射 + 远端删除成功：清映射 + 删本地', () async {
    final item = _directItem(3002);
    await controller.addCollectLocalOnly(item, type: 2, section: 1);
    BgmWebService.associateFromInfo(item.id.toString(), 8899, item);
    expect(BgmWebService.loadMap()[item.id.toString()], isNotNull);
    final removedIds = <int>[];
    controller.bgmWebRemoverForTest = (bgmId) async {
      removedIds.add(bgmId);
      return true;
    };

    final ok = await controller.cancelCollect(item);

    expect(ok, isTrue);
    // 远端以映射的真实 bgm id 寻址
    expect(removedIds, [8899]);
    // 映射已清
    expect(BgmWebService.loadMap()[item.id.toString()], isNull);
    // 本地已删
    expect(GStorage.collectibles.get(3002), isNull);
    expect(controller.bgmWebRemoveFailed, isFalse);
    expect(
      GStorage.collectChanges.values.any(
        (c) => c.bangumiID == 3002 && c.action == 3,
      ),
      isTrue,
    );
  });

  test('有关联映射 + 远端删除失败：映射与本地条目保留，失败标志置位', () async {
    final item = _directItem(3003);
    await controller.addCollectLocalOnly(item, type: 2, section: 1);
    BgmWebService.associateFromInfo(item.id.toString(), 8901, item);
    controller.bgmWebRemoverForTest = (_) async => false;

    final ok = await controller.cancelCollect(item);

    expect(ok, isFalse);
    // 不静默清理：本地条目与映射全部保留
    expect(GStorage.collectibles.get(3003), isNotNull);
    expect(BgmWebService.loadMap()[item.id.toString()], isNotNull);
    expect(controller.bgmWebRemoveFailed, isTrue);
    // 不记删除变更（删除未发生）
    expect(
      GStorage.collectChanges.values.any(
        (c) => c.bangumiID == 3003 && c.action == 3,
      ),
      isFalse,
    );
  });

  test('失败后重试成功：收敛（标志清除、映射清理、本地删除）', () async {
    final item = _directItem(3004);
    await controller.addCollectLocalOnly(item, type: 2, section: 1);
    BgmWebService.associateFromInfo(item.id.toString(), 8902, item);
    var failOnce = true;
    controller.bgmWebRemoverForTest = (_) async {
      if (failOnce) {
        failOnce = false;
        return false;
      }
      return true;
    };

    expect(await controller.cancelCollect(item), isFalse);
    expect(controller.bgmWebRemoveFailed, isTrue);

    expect(await controller.cancelCollect(item), isTrue);
    expect(controller.bgmWebRemoveFailed, isFalse);
    expect(GStorage.collectibles.get(3004), isNull);
    expect(BgmWebService.loadMap()[item.id.toString()], isNull);
  });

  // [my新增 20261206] 追番页取消收藏（删除本地和 Bangumi）：追番区条目
  // （info 空、id < 1e8，非直连）经 cancelCollectOnBgm 走条目自身 id 寻址
  // 的网页删除通道，先远端后本地。弹窗本身不自动化（需真实界面导航栈），
  // 由用户在 PC 上人工验证。
  group('追番页取消收藏（cancelCollectOnBgm）', () {
    test('远端删除成功：返回 true，本地已删，变更日志 action=3，'
        '以条目自身 id 寻址', () async {
      final item = _directItem(3011);
      await controller.addCollectLocalOnly(item, type: 2, section: 0);
      expect(GStorage.collectibles.get(3011), isNotNull);
      final removedIds = <int>[];
      controller.bgmWebRemoverForTest = (bgmId) async {
        removedIds.add(bgmId);
        return true;
      };

      final ok = await controller.cancelCollectOnBgm(item);

      expect(ok, isTrue);
      expect(removedIds, [3011], reason: '以条目自身 id 寻址（不经映射表）');
      expect(GStorage.collectibles.get(3011), isNull, reason: '先远端后本地');
      expect(
        GStorage.collectChanges.values.any(
          (c) => c.bangumiID == 3011 && c.action == 3,
        ),
        isTrue,
        reason: '删除传播：变更日志 action=3',
      );
    });

    test('远端删除失败：返回 false，本地条目保留，无删除记录', () async {
      final item = _directItem(3012);
      await controller.addCollectLocalOnly(item, type: 2, section: 0);
      controller.bgmWebRemoverForTest = (_) async => false;

      final ok = await controller.cancelCollectOnBgm(item);

      expect(ok, isFalse);
      expect(GStorage.collectibles.get(3012), isNotNull, reason: '本地保留');
      expect(
        GStorage.collectChanges.values.any(
          (c) => c.bangumiID == 3012 && c.action == 3,
        ),
        isFalse,
        reason: '删除未发生，不记变更',
      );
    });

    test('Bangumi 同步关闭时 deleteCollect 不弹窗，直接本地删除（防回归）', () async {
      // bangumiSyncEnable 默认 false，无需改设置。
      final item = _directItem(3013);
      await controller.addCollectLocalOnly(item, type: 2, section: 0);

      await controller.deleteCollect(item);

      expect(GStorage.collectibles.get(3013), isNull);
      expect(
        GStorage.collectChanges.values.any(
          (c) => c.bangumiID == 3013 && c.action == 3,
        ),
        isTrue,
      );
    });
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
