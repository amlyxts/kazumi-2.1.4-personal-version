import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/pages/direct_search/series_detector.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/device.dart';

// [my新增·问题3] 里番直连收藏播放链 — 原 adult_collect_page._open 的
// "plugin 同域匹配 → 取播放列表 → 惰性升级 → 跳播放页"整段抽出为公共
// 方法: 收藏页直接点卡与详情页"开始观看"(直连场景) 两处共用。
// entry 必须传库内原件 (info=收藏内嵌播放页地址; 惰性升级依赖其
// id/类型), 不接受展示副本。
class DirectCollectPlayer {
  DirectCollectPlayer._();

  /// 直连播放: 匹配与收藏站点同域的规则源 → 取线路 → 旧格式惰性升级
  /// (upgradeToSeries+合并同作品) → 跳播放页 (与源搜索同款交互)。
  static Future<void> play({
    required KazumiDialogController dialogs,
    required CollectedBangumi entry,
  }) async {
    final item = entry.bangumiItem;
    final src = item.info.trim();
    if (src.isEmpty) {
      // 旧收藏 (info 落库前收的) 或跨设备来的: 指引用户去源直连页重收
      KazumiDialog.showToast(message: '此收藏缺播放地址, 请从源直连浏览页重新收藏');
      return;
    }
    final plugins = inject<PluginsController>().pluginList;
    final siteHost = Uri.tryParse(src)?.host ?? '';
    Plugin? plugin;
    for (final p in plugins) {
      if ((Uri.tryParse(p.baseUrl)?.host ?? '') == siteHost) {
        plugin = p;
        break;
      }
    }
    if (plugin == null) {
      KazumiDialog.showToast(message: '未找到与收藏站点同域的规则源');
      return;
    }
    if (dialogs.isRunning) return;
    await dialogs.run((task) async {
      final roads = await task.loading(
        message: '正在获取播放列表',
        barrierDismissible: isDesktop(),
        action: () => plugin!.queryChapterRoads(src),
      );
      if (roads.isEmpty) {
        throw Exception('未获取到播放线路');
      }
      // 旧格式条目惰性升级: 打开时取到播放列表并判定为系列 →
      // 把该条目改写为作品条目 (id/名称/锚点), 并合并同作品的其他旧收藏;
      // 之后播放/历史/收藏均按作品归一。类型沿用被升级条目。
      BangumiItem playItem = item;
      if (entry.type != 0) {
        // 升级前快照 (升级会删兄弟条目, 升级后列表已刷不回旧键归属)
        final snapshot =
            List<CollectedBangumi>.of(inject<CollectController>().collectibles);
        final (status, upgradedItem, _) = await SeriesDetector.upgradeToSeries(
          pluginName: plugin!.name,
          item: item,
          roads: roads,
          type: entry.type,
          add: (it, t) => inject<CollectController>()
              .addCollectLocalOnly(it, type: t, section: 1),
          delete: (it) =>
              inject<CollectController>().deleteCollectLocalOnly(it),
          all: snapshot,
        );
        if (status == SeriesDetector.seriesUpgradeCreated) {
          playItem = upgradedItem;
          // [my新增] 系列升级换 id 后迁移 bgm 关联 (防关联键失效: 封面
          // 回退源站图 + bgm 同步寻址断裂); 旧键 = 原条目 + 被合并兄弟
          final removedIds = <int>{item.id};
          for (final sibling in SeriesDetector.findSameSeriesSiblings(
              upgradedItem, snapshot)) {
            removedIds.add(sibling.bangumiItem.id);
          }
          migrateAssociationsAfterUpgrade(upgradedItem, removedIds);
        }
      }
      // 起始集 = 收藏条目指向的链接 (系列条目=锚点即第一集, 旧单集条目=
      // 所收的那集); 有历史时播放页自动恢复上次看到的集数
      var startRoad = 0;
      int? startEpisode;
      final roadIndex = roads.indexWhere((r) => r.data.contains(src));
      if (roadIndex >= 0) {
        startRoad = roadIndex;
        startEpisode = roads[roadIndex].data.lastIndexOf(src) + 1;
      }
      task.withContext((context) => context.pushNamed(
            '/video/',
            arguments: OnlineVideoPlaybackArgs(
              bangumiItem: playItem,
              plugin: plugin!,
              title: playItem.nameCn.isNotEmpty ? playItem.nameCn : playItem.name,
              src: src,
              roads: roads,
              startEpisode: startEpisode,
              startRoad: startRoad,
            ),
          ));
    }, onError: (error, stackTrace) {
      KazumiLogger().w('DirectCollectPlayer: play failed', error: error);
      KazumiDialog.showToast(message: '获取播放列表失败，请重试');
    });
  }

  /// [my新增] 系列升级换 id 后的 bgm 关联迁移 — upgradeToSeries 生成的
  /// 作品条目用新哈希 id (插件名+锚点), 原单集条目 (及被合并删除的兄弟)
  /// 的 adultBgmMap 关联键随之失效: 不迁移则封面回退源站图、改分类/删除
  /// 的 bgm 同步寻址断裂。旧键关联搬到新键 (同作品语义等价); 继承序:
  /// 新键已有关联 (收藏流已建/重放) 优先保留, 否则拾第一个旧键。
  static void migrateAssociationsAfterUpgrade(
      BangumiItem seriesItem, Iterable<int> oldIds) {
    final map = BgmWebService.loadMap();
    final newKey = seriesItem.id.toString();
    final staleKeys = <String>[];
    for (final oldId in oldIds) {
      final key = oldId.toString();
      if (key == newKey) continue;
      if (map.containsKey(key)) staleKeys.add(key);
    }
    if (staleKeys.isEmpty) return;
    final heir = map[newKey] ?? map[staleKeys.first];
    for (final key in staleKeys) {
      map.remove(key);
    }
    map[newKey] = heir!;
    BgmWebService.saveMap();
    // [my新增] heir 同步写进新系列条目身上 (bgmAssoc 随条目走, 快照/
    // 重收藏场景不再依赖本机 map)
    final entry = GStorage.collectibles.get(seriesItem.id);
    if (entry != null) {
      entry.bgmAssoc = heir;
      GStorage.putCollectible(entry);
    }
    KazumiLogger().i(
        'DirectCollectPlayer: bgm association rekeyed -> $newKey (${staleKeys.length} stale key(s) removed)');
  }

  /// 按条目 id 找库内收藏原件: 先按 id 直查 (哈希 id 条目, 历史页进详情
  /// 的场景); 查不到再按关联元数据反查 (条目自带 bgmAssoc 优先 — 随快照
  /// 走的关联, 本机 map 可能没有键; 回退 adultBgmMap)。多单集映射同一
  /// bgm 时优先 info 与详情页一致的条目 (锚点/集数对齐)。
  static CollectedBangumi? entryById(int id, {String preferInfo = ''}) {
    final collectibles = inject<CollectController>().collectibles;
    for (final c in collectibles) {
      if (c.bangumiItem.id == id) return c;
    }
    CollectedBangumi? fallback;
    // 条目自带 bgmAssoc 反查 (WebDAV 恢复/跨设备场景: 字段随条目走,
    // adultBgmMap 本机无键)
    for (final c in collectibles) {
      final assoc = BgmWebService.assocFor(c);
      if (assoc == null || BgmWebService.mapBgmId(assoc) != id) continue;
      if (preferInfo.isNotEmpty &&
          c.bangumiItem.info.trim() == preferInfo) {
        return c;
      }
      fallback ??= c;
    }
    if (fallback != null) return fallback;
    final map = BgmWebService.loadMap();
    for (final e in map.entries) {
      if (BgmWebService.mapBgmId(e.value) != id) continue;
      final keyId = int.tryParse(e.key);
      if (keyId == null) continue;
      for (final c in collectibles) {
        if (c.bangumiItem.id != keyId) continue;
        if (preferInfo.isNotEmpty &&
            c.bangumiItem.info.trim() == preferInfo) {
          return c;
        }
        fallback ??= c;
      }
    }
    return fallback;
  }
}
