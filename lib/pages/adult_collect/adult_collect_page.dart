import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:flutter_mobx/flutter_mobx.dart';
import 'package:kazumi/bean/appbar/sys_app_bar.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/modules/collect/collect_layout.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_repair.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/pages/adult_collect/bgm_associate_dialog.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/pages/direct_search/series_detector.dart';
import 'package:kazumi/pages/history/history_controller.dart';
import 'package:kazumi/pages/adult_collect/adult_random_pick_sheet.dart';
import 'package:kazumi/pages/adult_collect/direct_collect_player.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/pages/collect/collect_library_view.dart';
import 'package:kazumi/services/collect/collect_export_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/device.dart';

// [my重写] 里番收藏页 — 与追番页同构 (复用 CollectLibraryView 全套:
// 分类 Tab/搜索/排序/双布局/卡片交互), 数据源只喂 section==1。
// 布局记忆独立 (adultCollectLayout); 卡片点击: 有 bgm 匹配开条目页,
// 未匹配直接播放; 长按菜单含"移回追番"。
class AdultCollectPage extends StatefulWidget {
  const AdultCollectPage({super.key});

  @override
  State<AdultCollectPage> createState() => _AdultCollectPageState();
}

class _AdultCollectPageState extends State<AdultCollectPage>
    with KazumiDialogOwner {
  final CollectController _collectController = inject<CollectController>();
  late CollectLayout _layout;

  @override
  void initState() {
    super.initState();
    _collectController.loadCollectibles();
    _layout = CollectLayout.fromValue(
        GStorage.getSetting(SettingsKeys.adultCollectLayout));
  }

  void _changeLayout(CollectLayout layout) {
    setState(() => _layout = layout);
    // [my修复] putSetting 是异步 Future — 未 await 时页面销毁可能中断
    // 落盘; 补 await + 日志 (布局记忆丢失排查)
    () async {
      await GStorage.putSetting(SettingsKeys.adultCollectLayout, layout.name);
      KazumiLogger().i(
          'AdultCollect: layout saved = ${layout.name}');
    }();
  }

  /// 卡片点击: 真实 bgm 条目 (同 id 在表番区) 开条目页 (同追番);
  /// [my新增·问题3] 已做 bgm 映射关联的直连条目也开详情页 (bgm API 未
  /// 认证对 nsfw 404, 调用方用 getBangumiInfoByIDAuth 预取全量后注入,
  /// info_page 的未认证拉取对 nsfw 得 null 会保留传入条目; 播放地址搬进
  /// 详情条目, "开始观看"凭此走直连); 未关联条目凭收藏内嵌的播放地址
  /// (BangumiItem.info = 播放页 URL) 直接恢复播放 — 跨设备收藏也能一键播。
  Future<void> _open(CollectedBangumi entry) async {
    final item = entry.bangumiItem;
    final isRealBgmEntry = _collectController.collectibles
        .any((c) => c.bangumiItem.id == item.id && c.section != 1);
    if (isRealBgmEntry) {
      if (context.mounted) context.pushNamed('/info/', arguments: item);
      return;
    }
    if (CollectSectionRepair.isDirectSourceItem(item)) {
      final bgmId = _resolveBgmSyncId(item);
      if (bgmId != null) {
        final info = await BangumiApi.getBangumiInfoByIDAuth(bgmId);
        if (info != null) {
          info.info = item.info;
          if (mounted) context.pushNamed('/info/', arguments: info);
          return;
        }
        KazumiDialog.showToast(message: 'bgm 详情获取失败, 已直接恢复播放');
      }
    }
    // [my重构·问题3] 直连播放整段抽到 DirectCollectPlayer (详情页
    // "开始观看"共用), 行为不变
    await DirectCollectPlayer.play(dialogs: dialogs, entry: entry);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: SysAppBar(
        needTopOffset: false,
        toolbarHeight: 72,
        title: Text(
          '里番收藏',
          style: Theme.of(context)
              .textTheme
              .headlineSmall
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
        actions: [
          IconButton(
            tooltip: '随机选片',
            icon: const Icon(Icons.casino_rounded),
            onPressed: _showRandomPick,
          ),
          IconButton(
            tooltip: '从追番导入',
            icon: const Icon(Icons.move_down_rounded),
            onPressed: _showImportPicker,
          ),
          IconButton(
            tooltip: '修复误迁移条目',
            icon: const Icon(Icons.healing_rounded),
            onPressed: _showSectionRepair,
          ),
          IconButton(
            tooltip: '全部作品化迁移',
            icon: const Icon(Icons.merge_type_rounded),
            onPressed: _migrateAllToSeries,
          ),
          // [my新增·问题4] 手动检查收藏更新 (定时机制不做, 桌面端 app
          // 关闭即失效 — 遗留项见实现报告)
          IconButton(
            tooltip: '检查收藏更新',
            icon: const Icon(Icons.update_rounded),
            onPressed: _checkCollectUpdates,
          ),
          IconButton(
            tooltip: '导出收藏 JSON',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: _exportCollectibles,
          ),
          IconButton(
            tooltip: 'bgm 关联 (自动匹配元数据)',
            icon: const Icon(Icons.auto_awesome_rounded),
            onPressed: _showBgmAssociate,
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        // [my修复] Observer 包裹: loadCollectibles 改的是 ObservableList,
        // 页面不包 Observer 时切分类/移回追番/修复迁回后列表不刷新
        // (追番页同位置一直有 Observer)
        child: Observer(
          builder: (_) => CollectLibraryView(
            // 只喂里番区条目 (section 过滤在页面层, 与追番页对称)
            // [my新增·问题1] 已做 bgm 映射关联的条目封面优先用映射里的
            // bgm 封面 (源站缩略图 CDN 大量加载失败), 换的是展示副本,
            // 落库数据不动; 未关联条目原样 (保持源站封面现状)
            entries: _collectController.collectibles
                .where((c) => c.section == 1)
                .map(_withBgmCover)
                .toList(),
            showRating: GStorage.getSetting(SettingsKeys.showRating),
            layout: _layout,
            onLayoutChanged: _changeLayout,
            canEdit: (_) => true,
            onOpen: (item) {
              final entry = _collectController.collectibles.firstWhere(
                (c) => c.bangumiItem.id == item.id,
                orElse: () => CollectedBangumi(item, DateTime.now(), 0),
              );
              _open(entry);
            },
            onChangeType: (item, type) => unawaited(_changeType(item, type)),
            isAdultSection: true,
            onMoveToMain: (item) async {
              await _collectController.setCollectSection(item.id, 0);
              if (mounted) KazumiDialog.showToast(message: '已移回追番 (表番区)');
            },
          ),
        ),
      ),
    );
  }

  /// [my新增] 导出里番区收藏为 JSON (手动备份/跨设备分享, 免服务器):
  /// 仅 section==1; 空库提示不弹文件框; 对话只报条目数 (敏感纪律)。
  Future<void> _exportCollectibles() async {
    final entries = _collectController.collectibles
        .where((c) => c.section == 1)
        .toList(growable: false);
    if (entries.isEmpty) {
      KazumiDialog.showToast(message: '没有可导出的直连收藏');
      return;
    }
    try {
      final result = await CollectExportService.exportDirectCollectibles(
          _collectController.collectibles);
      if (result == null) return; // 用户取消
      if (mounted) {
        KazumiDialog.showToast(message: '已导出 ${result.count} 条直连收藏');
      }
    } catch (e) {
      KazumiLogger().w('AdultCollect: export failed', error: e);
      if (mounted) KazumiDialog.showToast(message: '导出失败，请稍后重试');
    }
  }

  // —— [my新增] bgm 关联 (cookie 网页搜索自动匹配 + 手动 ID + 管理) ——

  /// [my重构] 弹窗整块分出 BgmAssociateDialog (账号/自动匹配/合并/管理/
  /// cookie), 页面只留触发与页面级回调 (合并刷列表、关闭刷新)
  Future<void> _showBgmAssociate() async {
    await KazumiDialog.show(
      builder: (_) => BgmAssociateDialog(
        onMerge: _mergeByBgmMap,
        onClosed: () {
          _collectController.loadCollectibles();
          KazumiDialog.dismiss();
          if (mounted) setState(() {});
        },
      ),
    );
  }

  /// [my新增] 按 bgm 映射合并同作品 + 去角标 (纯本地, 不查章节):
  /// 作品化迁移依赖章节列表, 网络挂时留旧格式 (实测 16 次迁移失败=
  /// HanimeOne 章节查询连接错误) → 裸尾集数条目带角标滞留。bgm 映射
  /// 已把"同一作品的多个单集条目"指向同一 bgm 条目, 直接按组:
  /// - 组内多条 → 保留最早收藏的一条 (类型/时间沿用), 其余删除
  /// - 保留条目名带裸尾集数 (角标源) → 改名为 bgm 中文名
  /// - 单条带角标且已映射 → 改名
  /// [my修复] 删重复不再解除映射 (旧版会 removeAssociation): 被删条目
  /// 经 WebDAV 恢复/重收藏复活时, 残留键让关联自动复活 (20261120 白屏
  /// 事故根因——映射解除后条目复活即裸奔)。孤儿键对全部读路径不可达
  /// (按存活条目 id 直查), 管理页可识别可手动清理。
  Future<void> _mergeByBgmMap() async {
    final map = BgmWebService.loadMap();
    if (map.isEmpty) {
      KazumiDialog.showToast(message: '暂无 bgm 映射, 先跑自动匹配并同步');
      return;
    }
    final entries = _collectController.collectibles
        .where((c) => c.section == 1)
        .toList();
    final byBgm = <int, List<CollectedBangumi>>{};
    for (final c in entries) {
      final id = _resolveBgmSyncId(c.bangumiItem, entry: c);
      if (id != null) byBgm.putIfAbsent(id, () => []).add(c);
    }
    var merged = 0, renamed = 0;
    final hasBareTail = RegExp(r'[\s　]+\d+$');
    for (final e in byBgm.entries) {
      // [my重构] 字段读取走共享 mapBgmId/mapName (各处映射解析收口)
      final m = map.values.firstWhere(
          (v) => BgmWebService.mapBgmId(v) == e.key,
          orElse: () => const {});
      final bgmName = BgmWebService.mapName(m);
      if (bgmName.isEmpty) continue;
      final list = e.value;
      CollectedBangumi keep;
      if (list.length > 1) {
        list.sort((a, b) => a.time.compareTo(b.time));
        keep = list.first;
        for (final c in list.skip(1)) {
          await _collectController.deleteCollectLocalOnly(c.bangumiItem);
          merged++;
        }
      } else {
        keep = list.first;
      }
      if (hasBareTail.hasMatch(keep.bangumiItem.name.trim()) &&
          keep.bangumiItem.name != bgmName) {
        // [my重构] 改名副本走共享 _renamedItem (沿用 metaTags/interest)
        // [my新增] 改名重建携带 bgmAssoc (防关联字段随重建丢失)
        final item = _renamedItem(keep.bangumiItem, bgmName);
        await GStorage.putCollectible(CollectedBangumi(
            item, keep.time, keep.type,
            section: 1, bgmAssoc: keep.bgmAssoc));
        renamed++;
      }
    }
    _collectController.loadCollectibles();
    if (mounted) setState(() {});
    KazumiDialog.showToast(message: '按映射合并 $merged 条, 去角标改名 $renamed 条');
  }

  /// [my重构] 条目改名副本 — 按映射合并与作品化迁移两处重复的"按新名
  /// 构造 BangumiItem 副本"。keepExtras=false 时 metaTags/interest 复位
  /// 默认 (对齐迁移线原有行为, 不吞旧值)。
  /// [my新增·问题1] name 可空 (null = 名字原样) + 可选 images 覆盖 —
  /// 供封面展示副本复用 (只换图不换名)。
  BangumiItem _renamedItem(BangumiItem old, String? name,
      {bool keepExtras = true, Map<String, String>? images}) {
    return BangumiItem(
      id: old.id,
      type: old.type,
      name: name ?? old.name,
      nameCn: name ?? old.nameCn,
      summary: old.summary,
      airDate: old.airDate,
      airWeekday: old.airWeekday,
      rank: old.rank,
      images: images ?? old.images,
      tags: old.tags,
      alias: old.alias,
      ratingScore: old.ratingScore,
      votes: old.votes,
      votesCount: old.votesCount,
      info: old.info,
      metaTags: keepExtras ? old.metaTags : const [],
      interest: keepExtras ? old.interest : null,
    );
  }

  /// [my新增·问题1] 封面展示副本 — 已做 bgm 映射关联且 coverUrl 非空的
  /// 条目, 卡片封面优先用映射的 bgm 封面 (bangumi CDN 稳定可达)。
  /// 只改喂给列表的展示条目 (id/名字/播放地址等全不动), 落库数据不受
  /// 影响; 未关联或 coverUrl 为空原样返回 (保持源站封面现状)。
  /// [my新增] 关联读取走 assocFor 双源; 展示副本携带 bgmAssoc 字段。
  CollectedBangumi _withBgmCover(CollectedBangumi entry) {
    final assoc = BgmWebService.assocFor(entry);
    final coverUrl = (assoc?['coverUrl'] as String?) ?? '';
    if (coverUrl.isEmpty) return entry;
    return CollectedBangumi(
      _renamedItem(entry.bangumiItem, null,
          images: {'large': coverUrl, 'common': coverUrl}),
      entry.time,
      entry.type,
      section: entry.section,
      bgmAssoc: entry.bgmAssoc,
    );
  }

  /// [my新增] 解析 bgm 同步目标 id: 真实 bgm 条目用自身 id; 源直连条目
  /// (哈希 id) 按 bgm 关联元数据寻址 (bgm 勾选收藏流入库)。null = 无
  /// 同步目标。
  /// [my新增] 关联读取走 assocFor 双源 (条目自带 bgmAssoc 优先, 回退
  /// adultBgmMap 本机存量)。
  int? _resolveBgmSyncId(BangumiItem item, {CollectedBangumi? entry}) {
    if (!CollectSectionRepair.isDirectSourceItem(item)) return item.id;
    final assoc = entry != null
        ? BgmWebService.assocFor(entry)
        : BgmWebService.loadMap()[item.id.toString()];
    if (assoc == null) return null;
    // [my重构] 字段读取走共享 mapBgmId (各处映射解析收口)
    return BgmWebService.mapBgmId(assoc);
  }

  Future<void> _changeType(BangumiItem item, CollectType type) async {
    // [my新增·问题1] 展示副本防线: 列表喂的可能是封面替换后的展示条目,
    // 落库前按 id 找回库内原件, 保住"只换显示不落库"; 找不到才用传入值
    CollectedBangumi? targetEntry;
    for (final c in _collectController.collectibles) {
      if (c.bangumiItem.id == item.id) {
        targetEntry = c;
        break;
      }
    }
    final target = targetEntry?.bangumiItem ?? item;
    if (type == CollectType.none) {
      // [my新增] bgm 联动删除: API 无删除端点 (实测 405/404), 走 webview
      // GET /subject/{id}/remove?gh= (eraseSubjectCollect 复刻, GET 不触
      // 发指纹墙)
      final bgmId = _resolveBgmSyncId(target, entry: targetEntry);
      await _collectController.deleteCollectLocalOnly(target);
      if (mounted) KazumiDialog.showToast(message: '已取消收藏');
      if (bgmId != null && Platform.isWindows) {
        final removed = await BgmWebService.removeSubjectCollectWeb(bgmId);
        if (mounted) {
          KazumiDialog.showToast(
              message: removed
                  ? '已在 bgm 同步删除收藏'
                  : 'bgm 删除未成功 (可网页端手动删)');
        }
      }
      return;
    }
    try {
      // 里番区改类型: 本地落库 (section 保持 1, 不进 Bangumi 拉取合并)
      await _collectController.addCollectLocalOnly(target,
          type: type.value, section: 1);
      // [my新增] 类型变更同步 bgm: 真实 bgm 条目用自身 id; 源直连条目按
      // 关联元数据寻址 (bgm 勾选收藏流入库)
      final bgmId = _resolveBgmSyncId(target, entry: targetEntry);
      if (bgmId != null) {
        final token =
            GStorage.getSetting<String>(SettingsKeys.bangumiAccessToken);
        if (token.trim().isNotEmpty) {
          try {
            final ok =
                await BangumiApi.updateBangumiByType(bgmId, type.value);
            KazumiLogger().i(
                'AdultCollect: bgm type sync id=$bgmId type=${type.value} ok=$ok');
            if (mounted && ok) {
              KazumiDialog.showToast(message: '已同步到 bgm (${type.label})');
            }
          } catch (e) {
            KazumiLogger().w('AdultCollect: bgm type sync failed', error: e);
          }
        }
      }
    } catch (_) {
      KazumiDialog.showToast(message: '修改收藏状态失败，请稍后重试');
    }
  }

  /// 随机选片: 加权轮盘从"想看"抽三选一, 点选即播 (复用卡片播放链)
  Future<void> _showRandomPick() async {
    await showAdultRandomPickSheet(
      context,
      collectController: _collectController,
      historyController: inject<HistoryController>(),
      onPlay: (item) => _open(CollectedBangumi(item, DateTime.now(),
          CollectType.planToWatch.value, section: 1)),
    );
  }

  /// [my新增] 全部作品化迁移: 逐条解析播放列表判定系列, 旧格式单集收藏
  /// 升级为作品条目 (类型沿用), 并合并同作品重复收藏。耗时与条目数成正比。
  Future<void> _migrateAllToSeries() async {
    if (dialogs.isRunning) return;
    final entries = _collectController.collectibles
        .where((c) =>
            c.section == 1 &&
            CollectSectionRepair.isDirectSourceItem(c.bangumiItem) &&
            c.bangumiItem.info.trim().isNotEmpty)
        .toList();
    if (entries.isEmpty) {
      KazumiDialog.showToast(message: '没有可迁移的条目');
      return;
    }
    final confirmed = await KazumiDialog.show<bool>(
      builder: (context) => AlertDialog(
        title: const Text('全部作品化迁移', style: TextStyle(fontSize: 16)),
        content: Text(
          '将逐条解析 ${entries.length} 个收藏的播放列表, 把旧格式单集收藏'
          '升级为作品条目, 并合并同作品的重复收藏。\n\n'
          '需要网络, 每条约数秒, 期间请保持应用开启。',
          style: const TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('开始迁移'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await dialogs.run((task) async {
      await task.loading(
        message: '正在批量作品化收藏…',
        barrierDismissible: isDesktop(),
        // [my优化] 批量区间挂起逐条刷新, 结束统一刷一次
        action: () => _collectController.suppressLoads(() async {
          final plugins = inject<PluginsController>().pluginList;
          var upgraded = 0;
          var merged = 0;
          var cleaned = 0;
          var failed = 0;
          final doneIds = <int>{};
          for (final entry in entries) {
            final item = entry.bangumiItem;
            if (doneIds.contains(item.id)) continue;
            doneIds.add(item.id);
            try {
              final src = item.info.trim();
              final host = Uri.tryParse(src)?.host ?? '';
              Plugin? plugin;
              for (final p in plugins) {
                if ((Uri.tryParse(p.baseUrl)?.host ?? '') == host) {
                  plugin = p;
                  break;
                }
              }
              if (plugin == null) {
                failed++;
                continue;
              }
              final roads = await plugin.queryChapterRoads(src);
              final (status, upgradedItem, mergedCount) =
                  await SeriesDetector.upgradeToSeries(
                pluginName: plugin.name,
                item: item,
                roads: roads,
                type: entry.type,
                add: (it, t) => _collectController.addCollectLocalOnly(it,
                    type: t, section: 1),
                delete: (it) =>
                    _collectController.deleteCollectLocalOnly(it),
                all: _collectController.collectibles,
              );
              if (status == SeriesDetector.seriesUpgradeCreated) {
                upgraded++;
                merged += mergedCount;
                doneIds.add(item.id);
                // [my新增] 升级换 id → 迁移 bgm 关联键 (旧键 = 原条目 +
                // 被合并兄弟; suppressLoads 区间内列表未刷, 仍含旧条目)
                final removedIds = <int>{item.id};
                for (final sibling in SeriesDetector.findSameSeriesSiblings(
                    upgradedItem, _collectController.collectibles)) {
                  doneIds.add(sibling.bangumiItem.id);
                  removedIds.add(sibling.bangumiItem.id);
                }
                DirectCollectPlayer.migrateAssociationsAfterUpgrade(
                    upgradedItem, removedIds);
                continue;
              }
              if (status == SeriesDetector.seriesUpgradeUnchanged) {
                doneIds.add(item.id);
                continue;
              }
              // NoChange = 非系列/空线路: 只做命名清洗 (剥带量词的
                // 集数标记; id 不变 → 历史不脱钩)
                final currentName = item.nameCn.isNotEmpty
                    ? item.nameCn
                    : item.name;
                final cleanName = SeriesDetector.namingName(currentName);
                if (cleanName != currentName && cleanName.length >= 2) {
                  // [my重构] 改名副本走共享 _renamedItem (metaTags/
                  // interest 复位默认, 沿用迁移线原行为)
                  await _collectController.updateLocalCollect(
                    _renamedItem(item, cleanName, keepExtras: false),
                  );
                  cleaned++;
                }
            } catch (error) {
              failed++;
              KazumiLogger().w('AdultCollect: migrate entry failed',
                  error: error);
            }
          }
          if (!mounted) return;
          KazumiDialog.showToast(
              message: '作品化完成：升级 $upgraded 条，合并 $merged 条'
                  '${cleaned > 0 ? "，改名 $cleaned 条" : ""}'
                  '${failed > 0 ? "，失败 $failed 条" : ""}');
        }),
      );
    }, onError: (error, stackTrace) {
      KazumiLogger().w('AdultCollect: migrate all failed', error: error);
      KazumiDialog.showToast(message: '迁移中断，请稍后重试');
    });
  }

  /// [my新增·问题4] 手动检查收藏更新: 对全部直连收藏 (section==1 且
  /// info 非空) 逐条重取播放列表跑 upgradeToSeries — 源站新增内容后,
  /// 尚未归并的旧单集条目被合并进系列锚点条目 (锚点=列表最老一集链接,
  /// 新集自动出现)。复用迁移链同款确认弹窗 + dialogs.run + 逐条日志;
  /// 条目间 1.5s 限速 (同自动匹配, 防源站限流)。
  Future<void> _checkCollectUpdates() async {
    if (dialogs.isRunning) return;
    final entries = _collectController.collectibles
        .where((c) =>
            c.section == 1 &&
            CollectSectionRepair.isDirectSourceItem(c.bangumiItem) &&
            c.bangumiItem.info.trim().isNotEmpty)
        .toList();
    if (entries.isEmpty) {
      KazumiDialog.showToast(message: '没有可检查的收藏');
      return;
    }
    final confirmed = await KazumiDialog.show<bool>(
      builder: (context) => AlertDialog(
        title: const Text('检查收藏更新', style: TextStyle(fontSize: 16)),
        content: Text(
          '将逐条重取 ${entries.length} 个收藏的播放列表, 把源站新增内容'
          '合并进对应系列条目。\n\n'
          '需要网络, 条目间限速 1.5 秒, 期间请保持应用开启。',
          style: const TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('开始检查'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await dialogs.run((task) async {
      await task.loading(
        message: '正在检查收藏更新…',
        barrierDismissible: isDesktop(),
        action: () => _collectController.suppressLoads(() async {
          final plugins = inject<PluginsController>().pluginList;
          var checked = 0;
          var merged = 0;
          var failed = 0;
          final doneIds = <int>{};
          for (final entry in entries) {
            final item = entry.bangumiItem;
            if (doneIds.contains(item.id)) continue;
            doneIds.add(item.id);
            // 条目间限速 (同自动匹配的 1.5s, 防源站限流)
            if (checked > 0) {
              await Future<void>.delayed(const Duration(milliseconds: 1500));
            }
            checked++;
            try {
              final src = item.info.trim();
              final host = Uri.tryParse(src)?.host ?? '';
              Plugin? plugin;
              for (final p in plugins) {
                if ((Uri.tryParse(p.baseUrl)?.host ?? '') == host) {
                  plugin = p;
                  break;
                }
              }
              if (plugin == null) {
                failed++;
                continue;
              }
              final roads = await plugin.queryChapterRoads(src);
              final (status, upgradedItem, mergedCount) =
                  await SeriesDetector.upgradeToSeries(
                pluginName: plugin.name,
                item: item,
                roads: roads,
                type: entry.type,
                add: (it, t) => _collectController.addCollectLocalOnly(it,
                    type: t, section: 1),
                delete: (it) =>
                    _collectController.deleteCollectLocalOnly(it),
                all: _collectController.collectibles,
              );
              if (status == SeriesDetector.seriesUpgradeCreated) {
                merged += mergedCount;
                doneIds.add(item.id);
                // [my新增] 升级换 id → 迁移 bgm 关联键 (同迁移按钮收口)
                final removedIds = <int>{item.id};
                for (final sibling in SeriesDetector.findSameSeriesSiblings(
                    upgradedItem, _collectController.collectibles)) {
                  doneIds.add(sibling.bangumiItem.id);
                  removedIds.add(sibling.bangumiItem.id);
                }
                DirectCollectPlayer.migrateAssociationsAfterUpgrade(
                    upgradedItem, removedIds);
              }
              KazumiLogger().i(
                  'AdultCollect: update check id=${item.id} status=$status merged=$mergedCount');
            } catch (error) {
              failed++;
              KazumiLogger().w('AdultCollect: update check entry failed',
                  error: error);
            }
          }
          if (!mounted) return;
          KazumiDialog.showToast(
              message: '检查更新完成：检查 $checked 条，新合并 $merged 条'
                  '${failed > 0 ? "，失败 $failed 条" : ""}');
        }),
      );
    }, onError: (error, stackTrace) {
      KazumiLogger().w('AdultCollect: update check failed', error: error);
      KazumiDialog.showToast(message: '检查更新中断，请稍后重试');
    });
  }

  /// [my新增] 修复旧版同步 bug 留下的分区错乱: 源直连条目 (info 带
  /// 播放页地址 / 哈希 id) 被错误记成表番时, 批量迁回里番区。
  Future<void> _showSectionRepair() async {
    final candidates = CollectSectionRepair.findMisplacedDirectCollectibles(
        _collectController.collectibles);
    if (candidates.isEmpty) {
      KazumiDialog.showToast(message: '未发现误迁移条目');
      return;
    }
    final confirmed = await KazumiDialog.show<bool>(
      builder: (context) => AlertDialog(
        title: Text(
          '发现 ${candidates.length} 条误迁移条目',
          style: const TextStyle(fontSize: 16),
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '这些条目由源直连页收藏, 本应属于里番区, 但被旧版同步写成了表番。',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 280),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final c in candidates)
                      Text(
                        '· ${c.bangumiItem.nameCn.isNotEmpty ? c.bangumiItem.nameCn : c.bangumiItem.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text('迁回里番区 (${candidates.length})'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    for (final c in candidates) {
      await _collectController.setCollectSection(c.bangumiItem.id, 1);
    }
    if (!mounted) return;
    KazumiDialog.showToast(
      message: '已迁回 ${candidates.length} 条；请到 WebDAV 设置重建收藏云快照',
    );
  }

  /// 从追番 (表番区) 批量导入
  Future<void> _showImportPicker() async {
    final candidates = _collectController.collectibles
        .where((c) => c.section != 1)
        .toList()
      ..sort((a, b) => b.time.compareTo(a.time));
    if (candidates.isEmpty) {
      KazumiDialog.showToast(message: '表番区没有可导入的收藏');
      return;
    }
    final selected = <int>{};
    await KazumiDialog.show(
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('从追番导入到里番区', style: TextStyle(fontSize: 16)),
          content: SizedBox(
            width: 420,
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final c in candidates)
                  CheckboxListTile(
                    dense: true,
                    value: selected.contains(c.bangumiItem.id),
                    title: Text(
                      c.bangumiItem.nameCn.isNotEmpty
                          ? c.bangumiItem.nameCn
                          : c.bangumiItem.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                    onChanged: (v) => setDialogState(() => v == true
                        ? selected.add(c.bangumiItem.id)
                        : selected.remove(c.bangumiItem.id)),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: KazumiDialog.dismiss,
              child: Text('取消',
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.outline)),
            ),
            TextButton(
              onPressed: () async {
                for (final id in selected) {
                  await _collectController.setCollectSection(id, 1);
                }
                KazumiDialog.dismiss();
                KazumiDialog.showToast(message: '已导入 ${selected.length} 条');
              },
              child: Text('导入 (${selected.length})'),
            ),
          ],
        ),
      ),
    );
  }
}
