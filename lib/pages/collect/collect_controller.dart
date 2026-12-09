import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_repair.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/services/sync/bangumi_sync_service.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/repositories/collect_crud_repository.dart';
import 'package:mobx/mobx.dart';
import 'package:kazumi/services/logging/logger.dart';

part 'collect_controller.g.dart';

// [my修改 20261206] 移除 openWeb（"打开网页"按钮按用户决定删除——原按钮
// 只删本地不删 bgm，且引导用户离开应用）；新增 removeRemoteAndLocal
// （真正删除本地与 Bangumi 收藏）。
// Bangumi 官方 API 的收藏接口只有 POST/PATCH、无 DELETE，真正删除只能走
// 网页登录态（removeSubjectCollectWeb），故删除路径为 removeRemoteAndLocal。
enum _BangumiDeleteSyncAction {
  deleteLocalOnly,
  markAbandoned,
  removeRemoteAndLocal,
  cancel,
}

class CollectController = _CollectController with _$CollectController;

abstract class _CollectController with Store {
  _CollectController(this._collectCrudRepository);

  final ICollectCrudRepository _collectCrudRepository;

  @observable
  ObservableList<CollectedBangumi> collectibles =
      ObservableList<CollectedBangumi>();

  /// [my优化] 批量挂起刷新: 批量迁移时每条收藏的增删都会触发
  /// loadCollectibles 全量重建 (add/delete 内部调用), 条目多时是
  /// N 次列表重建; 批量期间挂起, 结束统一刷一次
  int _loadSuppressCount = 0;

  void loadCollectibles() {
    if (_loadSuppressCount > 0) return;
    collectibles.clear();
    collectibles.addAll(_collectCrudRepository.getAllCollectibles());
  }

  /// [my优化] 批量操作区间: 区间内的 loadCollectibles 被挂起,
  /// [action] 结束后强制刷新一次
  Future<T> suppressLoads<T>(Future<T> Function() action) async {
    _loadSuppressCount++;
    try {
      return await action();
    } finally {
      _loadSuppressCount--;
      if (_loadSuppressCount == 0) loadCollectibles();
    }
  }

  int getCollectType(BangumiItem bangumiItem) {
    final type = _collectCrudRepository.getCollectType(bangumiItem.id);
    if (type != 0) return type;
    // [my新增] bgm 注入条目 (详情页, 真实 bgm id) 反查里番区原条目类型:
    // 本地收藏键是哈希 id, 按真实 id 直查必得未追 — 经映射路由回原条目
    final hashId = BgmWebService.reverseCollectId(bangumiItem.id);
    if (hashId == null) return 0;
    return _collectCrudRepository.getCollectType(hashId);
  }

  /// [my新增] bgm 注入条目反查里番区存活原条目 (哈希 id)。null = 无。
  int? _reverseAdultAssocId(int bgmId) {
    return BgmWebService.reverseCollectId(bgmId);
  }

  /// [my修改] 仅本地收藏 (跳过 Bangumi 同步): 用于无真实 bangumi id 的
  /// 直连源条目 (本地哈希 id), 同步对不存在条目无意义。
  @action
  Future<void> addCollectLocalOnly(
    BangumiItem bangumiItem, {
    type = 1,
    int section = 0,
  }) async {
    await _collectCrudRepository.addCollectible(
      bangumiItem,
      type,
      section: section,
    );
    await GStorage.appendCollectChange(
      bangumiId: bangumiItem.id,
      action: 1,
      type: type,
    );
    loadCollectibles();
  }

  /// [my新增] 迁移收藏分区 (0=表番 ⇄ 1=里番), 保留原类型与时间
  @action
  Future<void> setCollectSection(int id, int section) async {
    await _collectCrudRepository.setCollectSection(id, section);
    loadCollectibles();
  }

  @action
  Future<void> deleteCollectLocalOnly(BangumiItem bangumiItem) async {
    await _collectCrudRepository.deleteCollectible(bangumiItem.id);
    await GStorage.appendCollectChange(
      bangumiId: bangumiItem.id,
      // [my修复] 原记 action 2 (改类型语义) — 合并回放对 action 2 需要
      // 本地存活条目重建, 刚删除的条目查不到 → 恒 no-op, 删除永不传播
      // 到 WebDAV, 云端副本每次同步复活 (20261121 实测: 用户误删 2 条 +
      // 3 条旧 stale 全部被合并复活)。改记 action 3 (删除) 与
      // _deleteCollectLocally 对齐, 回放 removeWhere 正确传播。
      action: 3,
      type: 5,
    );
    loadCollectibles();
  }

  /// [my修复 F4 20261128] 取消收藏统一入口（修 P1-1 三套语义中"源搜索
  /// 取消不联动 bgm 删除"的缺口，语义已由用户拍板）：
  /// 1. 有关联映射（adultBgmMap 本地键 → 真实 bgm id，勾选 bgm 收藏流
  ///    入库）→ 先删 bgm 网站收藏（webview 通道，API 无删除端点）；
  /// 2. 远端删除成功 → 清映射 + 删本地（WebDAV 变更日志照记，删除传播）；
  /// 3. 远端删除失败 → 保留映射与本地条目不静默清理：bgmWebRemoveFailed
  ///    置位供 UI 显示重试入口 + toast 提示，下次取消即重试；
  /// 4. 无关联（纯直连收藏，从无 bgm 关联）→ 仅本地删除（现状语义）；
  /// 5. 平台无 webview 通道 → 维持旧语义（仅本地删，远端跳过）。
  /// 返回 true = 已取消；false = 远端删除失败已保留（可重试）。
  ///
  /// 内存失败标志（非 mobx observable：调用方操作后本就 setState 刷新，
  /// 无需响应式订阅）。
  bool bgmWebRemoveFailed = false;

  /// [my新增] 测试注入点：替换 bgm 网页删除通道（单测不起 webview）。
  @visibleForTesting
  Future<bool> Function(int bgmId)? bgmWebRemoverForTest;

  Future<bool> cancelCollect(BangumiItem bangumiItem) async {
    final assoc = BgmWebService.loadMap()[bangumiItem.id.toString()];
    final bgmId = assoc == null ? null : BgmWebService.mapBgmId(assoc);
    if (bgmId == null || !BgmWebService.webviewFetchSupported) {
      bgmWebRemoveFailed = false;
      await deleteCollectLocalOnly(bangumiItem);
      return true;
    }
    bool removed;
    try {
      removed = bgmWebRemoverForTest != null
          ? await bgmWebRemoverForTest!(bgmId)
          : await BgmWebService.removeSubjectCollectWeb(bgmId);
    } catch (e) {
      KazumiLogger().w('Collect: bgm web remove failed id=$bgmId', error: e);
      removed = false;
    }
    if (!removed) {
      // 远端失败：保留映射与本地条目，不静默清理（下次取消重试）
      bgmWebRemoveFailed = true;
      KazumiDialog.showToast(message: 'bgm 删除失败，已保留收藏与关联，可重试');
      return false;
    }
    // [my修改 A3 20261209] await: 解除关联现为多段落盘 (墓碑→删条目,
    // A3.1 顺序保证), 调用方 (取消收藏/重试) 需等语义落地再继续。
    await BgmWebService.removeAssociation(bangumiItem.id.toString());
    bgmWebRemoveFailed = false;
    await deleteCollectLocalOnly(bangumiItem);
    return true;
  }

  @action
  Future<void> addCollect(BangumiItem bangumiItem, {type = 1}) async {
    // [my新增] bgm 注入条目 (详情页, 真实 bgm id) 反查里番区原条目:
    // 收藏操作路由回原条目 (类型本地更新 + bgm POST), 不建重复哈希
    // 条目、不丢映射。反查命中即路由 — [my修复] 勿以 getCollectType==0
    // 为前置: getCollectType 自身带反查回退, 对注入条目恒返回原条目
    // 类型 (≠0), 该前置会让路由成为死代码, 重复条目照建 (实测复现)。
    final rerouteId = _reverseAdultAssocId(bangumiItem.id);
    if (rerouteId != null && rerouteId != bangumiItem.id) {
      final original = _collectCrudRepository.getCollectible(rerouteId);
      if (original != null) {
        if (type == 0) {
          await deleteCollect(original.bangumiItem);
          return;
        }
        if (type != getCollectType(original.bangumiItem)) {
          await addCollectLocalOnly(
            original.bangumiItem,
            type: type,
            section: 1,
          );
          await _syncBangumiCollectIfEnabled(bangumiItem.id, type);
        }
        return;
      }
    }
    // [my新增] nsfw 分流 (防错误同步核心): 真实 bgm id 的 nsfw 条目 (认证
    // 详情/收藏流 fromJson 置位, 详情页 CollectButton/历史页/候选流任何入口
    // 到达) 一律落里番区 (section=1) 并同步 bgm (nsfw 收藏 POST 放行, 实测
    // 202); 取消=本地删 + bgm 网页联动 — 修复安卓污染根因: 这类条目无源站
    // 链接, 走直连判非、落表番区、被 WebDAV 带上云端混进追番页。nsfwFlag
    // 只可能来自 API JSON (真实 id), 哈希直连条目不经 fromJson 恒为 false,
    // 不受影响。置于通用 type==0 删除之前 (否则取消分支不可达)。
    if (bangumiItem.nsfwFlag) {
      if (type == 0) {
        await _deleteCollectLocally(bangumiItem);
        unawaited(_removeRealBgmIdCollectFromWeb(bangumiItem.id));
        return;
      }
      await addCollectLocalOnly(bangumiItem, type: type, section: 1);
      await _syncBangumiCollectIfEnabled(bangumiItem.id, type);
      return;
    }

    if (type == 0) {
      await deleteCollect(bangumiItem);
      return;
    }

    // [my新增] 直连源条目 (info=源站播放页 URL / 哈希 id) 不是 bgm 条目:
    // 只落本地并固定里番区。历史页的收藏入口此前走本方法, 会把它写成
    // 表番并触发一次注定 404 的 Bangumi 同步 (脏数据入口之一)。
    if (CollectSectionRepair.isDirectSourceItem(bangumiItem)) {
      await addCollectLocalOnly(bangumiItem, type: type, section: 1);
      return;
    }

    // [my修改] 本地优先: 先落本地与变更日志 (WebDAV 增量随日志走), Bangumi
    // 同步尽力而为 — 失败只提示不回滚 (此前同步失败会取消本次修改, 网络
    // 抖动时本地也改不动)。未同步的差异由后续手动/自动全量同步收敛。
    final int currentCollectType = getCollectType(bangumiItem);
    final int collectChangeAction = currentCollectType == 0 ? 1 : 2;

    await _collectCrudRepository.addCollectible(bangumiItem, type);
    await GStorage.appendCollectChange(
      bangumiId: bangumiItem.id,
      action: collectChangeAction,
      type: type,
    );
    loadCollectibles();

    await _syncBangumiCollectIfEnabled(bangumiItem.id, type);
  }

  @action
  Future<void> deleteCollect(BangumiItem bangumiItem) async {
    // [my修改 20261206] 主体抽为 deleteCollectWithNotice（远端删除失败
    // 重弹窗时需携带说明文案），本入口保持原签名（notice 为空）。
    await deleteCollectWithNotice(bangumiItem);
  }

  /// [my新增 20261206] 追番区条目的真正取消收藏：先删 Bangumi 网页收藏
  /// （API 无 DELETE，走网页登录态），成功才删本地——顺序沿用里番页 F4：
  /// 本地先删而 bgm 上还在的话，下次 Bangumi 全量同步会把条目当"远端有、
  /// 本地没有"重新拉回来。寻址用条目自身 id（真实 bgm 条目即真实 id；
  /// 里番区哈希条目不走此路径，见前置判断）。
  /// 返回 false = 前置不满足或远端删除失败（本地未动，提示由调用方负责）。
  Future<bool> cancelCollectOnBgm(BangumiItem item) async {
    // 直连条目不在 Bangumi 上；无 webview 通道的平台无法走网页删除。
    if (CollectSectionRepair.isDirectSourceItem(item) ||
        !BgmWebService.webviewFetchSupported) {
      return false;
    }
    bool removed;
    try {
      removed = bgmWebRemoverForTest != null
          ? await bgmWebRemoverForTest!(item.id)
          : await BgmWebService.removeSubjectCollectWeb(item.id);
    } catch (e) {
      KazumiLogger().w(
        'Collect: bgm web remove failed id=${item.id}',
        error: e,
      );
      removed = false;
    }
    if (!removed) {
      // 远端失败：什么都不删，不弹提示（调用方重弹窗让用户决定）。
      return false;
    }
    await deleteCollectLocalOnly(item);
    return true;
  }

  /// [my新增 20261206] 取消收藏主体（[notice] 非空时在弹窗中先显示说明，
  /// 用于远端删除失败后的重弹窗）。调用链在 deleteCollect 的 mobx action
  /// 内执行（递归重弹窗亦然），observable 变更始终处于 action 上下文。
  Future<void> deleteCollectWithNotice(
    BangumiItem bangumiItem, {
    String? notice,
  }) async {
    // [my新增] 直连源条目不在 Bangumi 上, 直接本地删除, 不弹 bgm 对话框
    if (CollectSectionRepair.isDirectSourceItem(bangumiItem)) {
      await _deleteCollectLocally(bangumiItem);
      return;
    }
    final action = await _resolveBangumiDeleteSyncAction(
      bangumiItem,
      notice: notice,
    );
    switch (action) {
      case _BangumiDeleteSyncAction.markAbandoned:
        await addCollect(bangumiItem, type: CollectType.abandoned.value);
        return;

      // [my新增 20261206] 先删 bgm（网页登录态），成功才删本地；失败保留
      // 本地条目并重弹窗带说明——不做自动兜底：用户确认的是"删除"，登录
      // 失效时不自动改成"标记为抛弃"，由用户在重弹窗里自己选。
      case _BangumiDeleteSyncAction.removeRemoteAndLocal:
        final removed = await cancelCollectOnBgm(bangumiItem);
        if (!removed) {
          await deleteCollectWithNotice(
            bangumiItem,
            notice:
                '删除 Bangumi 收藏失败，登录可能已失效。收藏已保留。'
                '可重试，或改用“标记为抛弃”。',
          );
        }
        return;

      case _BangumiDeleteSyncAction.deleteLocalOnly:
        await _deleteCollectLocally(bangumiItem);
        return;

      case _BangumiDeleteSyncAction.cancel:
      case null:
        return;
    }
  }

  /// [my新增] 取消收藏联动 bgm 网页删除 — API 无删除端点, 映射寻址到
  /// bgmId 时经 webview 通道移除 bgm 网站收藏 (Windows/iOS webview 通
  /// 道)。返回 false = 无映射/平台不支持/删除失败, 调用方按语境提示。
  Future<bool> removeCollectFromBgmWeb(BangumiItem bangumiItem) async {
    final assoc = BgmWebService.loadMap()[bangumiItem.id.toString()];
    final bgmId = assoc == null ? null : BgmWebService.mapBgmId(assoc);
    if (bgmId == null || !BgmWebService.webviewFetchSupported) {
      return false;
    }
    try {
      return await BgmWebService.removeSubjectCollectWeb(bgmId);
    } catch (e) {
      KazumiLogger().w('Collect: bgm web remove failed id=$bgmId', error: e);
      return false;
    }
  }

  /// [my新增] 真实 bgm id 条目 (nsfw 分流新建, 无映射) 的 bgm 网页收藏
  /// 移除 — removeCollectFromBgmWeb 经映射寻址, 对这类条目恒 no-op,
  /// 这里直用条目自身 id (尽力而为, 失败静默)。
  Future<bool> _removeRealBgmIdCollectFromWeb(int bgmId) async {
    if (!BgmWebService.webviewFetchSupported) {
      return false;
    }
    try {
      return await BgmWebService.removeSubjectCollectWeb(bgmId);
    } catch (e) {
      KazumiLogger().w('Collect: bgm web remove failed id=$bgmId', error: e);
      return false;
    }
  }

  Future<void> _deleteCollectLocally(BangumiItem bangumiItem) async {
    await _collectCrudRepository.deleteCollectible(bangumiItem.id);
    await GStorage.appendCollectChange(
      bangumiId: bangumiItem.id,
      action: 3,
      type: 5,
    );
    loadCollectibles();
    // [my新增] 取消收藏联动 bgm 网页删除 (后台进行, 不阻塞本地流程;
    // 无映射/非 webview 平台静默跳过)
    unawaited(removeCollectFromBgmWeb(bangumiItem));
  }

  /// [my修改 20261206] 确认弹窗重做（用户决策）：标题"取消收藏"；三选——
  /// 取消 / 标记为抛弃（原文案与行为不变，登录失效时的备选，不自动兜底）/
  /// 删除本地和 Bangumi（主按钮，仅 webview 平台显示；API 无 DELETE，走
  /// 网页登录态）。"打开网页（仅删本地）"按钮按用户决定移除。
  /// [notice] 非空时先显示说明（远端删除失败重弹窗），再显示固定文案。
  Future<_BangumiDeleteSyncAction?> _resolveBangumiDeleteSyncAction(
    BangumiItem bangumiItem, {
    String? notice,
  }) async {
    final bool syncEnable = GStorage.getSetting(SettingsKeys.bangumiSyncEnable);
    if (!syncEnable) {
      return _BangumiDeleteSyncAction.deleteLocalOnly;
    }

    return KazumiDialog.show<_BangumiDeleteSyncAction>(
      clickMaskDismiss: true,
      builder: (context) => AlertDialog(
        title: const Text('取消收藏'),
        content: Text(
          '${notice == null ? '' : '$notice\n\n'}'
          '同时删除本地收藏和 Bangumi 上的收藏。删除后，这条收藏会从你的 '
          'Bangumi 账号中移除。',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(context).pop(_BangumiDeleteSyncAction.cancel);
            },
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context).pop(_BangumiDeleteSyncAction.markAbandoned);
            },
            child: const Text('标记为抛弃'),
          ),
          // API 无 DELETE：真正删除需网页登录态，仅 webview 平台提供。
          if (BgmWebService.webviewFetchSupported)
            FilledButton(
              onPressed: () {
                Navigator.of(
                  context,
                ).pop(_BangumiDeleteSyncAction.removeRemoteAndLocal);
              },
              child: const Text('删除本地和 Bangumi'),
            ),
        ],
      ),
    );
  }

  Future<bool> _syncBangumiCollectIfEnabled(
    int bangumiId,
    int localType,
  ) async {
    final bool syncEnable = GStorage.getSetting(SettingsKeys.bangumiSyncEnable);
    final bool showImmediateSyncToast = GStorage.getSetting(
      SettingsKeys.bangumiImmediateSyncToastEnable,
    );

    if (!syncEnable) {
      return true;
    }

    final bangumi = BangumiSyncService();
    try {
      if (showImmediateSyncToast) {
        KazumiDialog.showToast(message: '正在同步到 Bangumi...');
      }
      final bool synced = await bangumi.syncCollectibleWhenIdle(
        bangumiId,
        localType,
      );
      if (synced && showImmediateSyncToast) {
        KazumiDialog.showToast(message: '已同步到 Bangumi');
        return true;
      } else if (!synced) {
        KazumiDialog.showToast(message: '本地已保存；同步到 Bangumi 失败，稍后同步会自动重试');
        KazumiLogger().w(
          'Bangumi: immediate collect sync did not complete. bangumiId=$bangumiId, type=$localType',
        );
        return false;
      }
      return true;
    } catch (e, stackTrace) {
      KazumiDialog.showToast(
        message: '本地已保存；同步到 Bangumi 失败：${BangumiSyncService.describeError(e)}',
      );
      KazumiLogger().e(
        'Bangumi: immediate collect sync failed. bangumiId=$bangumiId, type=$localType',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<void> updateLocalCollect(BangumiItem bangumiItem) async {
    await _collectCrudRepository.updateCollectible(bangumiItem);
    loadCollectibles();
  }

  void _reportSyncError(
    String message,
    ValueChanged<String> onError, {
    Object? error,
  }) {
    if (error != null) {
      KazumiLogger().e(message, error: error);
    }
    onError(message);
  }

  Future<bool> _connectWebDav(ValueChanged<String> onError) async {
    final bool webDavCollectEnable = GStorage.getSetting(
      SettingsKeys.webDavEnableCollect,
    );
    if (!webDavCollectEnable) {
      _reportSyncError('请开启 WebDAV 收藏同步', onError);
      return false;
    }
    if (!WebDav().initialized) {
      _reportSyncError('WebDAV 未连接，请检查配置', onError);
      return false;
    }
    try {
      await WebDav().ping();
    } catch (e) {
      _reportSyncError('WebDAV 连接失败，请检查网络或配置', onError, error: e);
      return false;
    }
    return true;
  }

  Future<bool> syncCollectibles({required ValueChanged<String> onError}) async {
    if (!await _connectWebDav(onError)) return false;
    try {
      await WebDav().syncCollectibles();
    } catch (e) {
      _reportSyncError('WebDAV 同步失败，请检查连接', onError, error: e);
      return false;
    }
    loadCollectibles();
    return true;
  }

  // Upload without merging again after Bangumi updates the local collection.
  Future<bool> uploadCollectiblesToWebDav({
    required ValueChanged<String> onError,
  }) async {
    if (!await _connectWebDav(onError)) return false;
    try {
      await WebDav().updateCollectibles();
    } catch (e) {
      _reportSyncError('WebDAV 回传失败，请检查连接', onError, error: e);
      return false;
    }
    return true;
  }

  Future<void> migrateCollect() async {
    final favorites = _collectCrudRepository.getFavorites();
    if (favorites.isNotEmpty) {
      int count = 0;
      for (BangumiItem bangumiItem in favorites) {
        // Migration must work before Bangumi is initialized.
        final int currentCollectType = getCollectType(bangumiItem);
        final int collectChangeAction = currentCollectType == 0 ? 1 : 2;
        await _collectCrudRepository.addCollectible(bangumiItem, 1);
        await GStorage.appendCollectChange(
          bangumiId: bangumiItem.id,
          action: collectChangeAction,
          type: 1,
        );
        count++;
      }
      await _collectCrudRepository.clearFavorites();
      loadCollectibles();
      KazumiLogger().d(
        'GStorage: detected $count uncategorized favorites, migrated to collectibles',
      );
    }
  }

  Future<bool> syncCollectiblesBangumi({
    required void Function(String message, int current, int total) onProgress,
    required ValueChanged<String> onError,
  }) async {
    final bool syncEnable = GStorage.getSetting(SettingsKeys.bangumiSyncEnable);
    if (!syncEnable) {
      _reportSyncError('请开启 Bangumi 同步', onError);
      return false;
    }

    try {
      await BangumiSyncService().syncCollectibles(onProgress: onProgress);
    } catch (e) {
      _reportSyncError(BangumiSyncService.describeError(e), onError, error: e);
      return false;
    }
    loadCollectibles();
    return true;
  }
}
