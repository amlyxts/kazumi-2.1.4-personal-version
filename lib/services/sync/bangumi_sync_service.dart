import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_sync_merger.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/modules/bangumi/sync_priority.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/request/core/network_exception.dart';
import 'package:kazumi/utils/async_rate_limiter.dart';
import 'package:kazumi/utils/async_serial_queue.dart';

class BangumiSyncService extends ChangeNotifier {
  String _username = '';
  String get username => initialized ? _username : '';

  String? _verifiedToken;
  bool get initialized =>
      _verifiedToken != null && _verifiedToken == _configuredToken;

  bool _isConnecting = false;
  bool get isConnecting => _isConnecting;

  String? _lastError;
  String? get lastError => _lastError;

  final _operations = AsyncSerialQueue();

  String get _configuredToken =>
      GStorage.getSetting(SettingsKeys.bangumiAccessToken).trim();

  BangumiSyncService._internal();
  static final BangumiSyncService _instance = BangumiSyncService._internal();
  factory BangumiSyncService() => _instance;

  @visibleForTesting
  void resetForTesting() {
    _verifiedToken = null;
    _username = '';
    _lastError = null;
    notifyListeners();
  }

  Future<void> ping() => _operations.run(_connectConfiguredToken);

  Future<void> setEnabled(bool enabled) {
    return _operations.run(() async {
      if (enabled) {
        await _connectConfiguredToken();
      }
      await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, enabled);
      notifyListeners();
    });
  }

  Future<String> _validateToken(String token) async {
    if (token.isEmpty) {
      throw StateError('请先连接 Bangumi 账号');
    }
    final user = await BangumiApi.getCurrentUser(accessToken: token);
    final name = user?.username;
    if (name == null || name.trim().isEmpty) {
      throw const FormatException('Bangumi 用户信息不完整');
    }
    return name;
  }

  Future<void> _connectConfiguredToken() async {
    _isConnecting = true;
    _lastError = null;
    notifyListeners();
    try {
      final token = _configuredToken;
      final name = await _validateToken(token);
      _verifiedToken = token;
      _username = name;
    } catch (e) {
      _verifiedToken = null;
      _username = '';
      _lastError = describeError(e);
      KazumiLogger().w('Bangumi: connection failed', error: e);
      rethrow;
    } finally {
      _isConnecting = false;
      notifyListeners();
    }
  }

  // Validate draft credentials before exposing them to other requests.
  Future<void> saveToken(String value) {
    return _operations.run(() async {
      final token = value.trim();
      _isConnecting = true;
      notifyListeners();
      try {
        final name = await _validateToken(token);
        await GStorage.putSetting(SettingsKeys.bangumiAccessToken, token);
        _verifiedToken = token;
        _username = name;
        _lastError = null;
      } catch (e) {
        if (token == _configuredToken) {
          _verifiedToken = null;
          _username = '';
          _lastError = describeError(e);
        }
        rethrow;
      } finally {
        _isConnecting = false;
        notifyListeners();
      }
    });
  }

  static String describeError(Object error) {
    if (error is NetworkException) {
      switch (error.statusCode) {
        case 401:
          return 'Access Token 无效或已过期，请在「Bangumi 账号」中更换';
        case 403:
          return 'Bangumi 拒绝访问，请检查 Token 权限或稍后重试';
        case 429:
          return 'Bangumi 请求过于频繁，请稍后重试';
      }
      if (error.statusCode != null) {
        return 'Bangumi 服务请求失败（HTTP ${error.statusCode}），请稍后重试';
      }
      return error.message;
    }
    if (error is FormatException || error is TypeError) {
      return 'Bangumi 返回的用户信息格式异常，请稍后重试';
    }
    if (error is StateError) return error.message.toString();
    return 'Bangumi 操作失败，请稍后重试';
  }

  Future<bool> syncCollectibleWhenIdle(int bangumiId, int localType) {
    return _operations.run(() async {
      if (!initialized) await _connectConfiguredToken();
      return BangumiApi.updateBangumiByType(
        bangumiId,
        localType,
      );
    });
  }

  Future<void> _applyLocalMutation(BangumiLocalMutation mutation) async {
    await GStorage.putCollectible(mutation.collectible);
    // Remote changes must also reach WebDAV's incremental change log.
    await GStorage.appendCollectChange(
      bangumiId: mutation.collectible.bangumiItem.id,
      action: mutation.changeAction,
      type: mutation.collectible.type,
    );
  }

  Future<void> syncCollectibles({
    void Function(String message, int current, int total)? onProgress,
  }) {
    return _operations.run(() async {
      try {
        if (!GStorage.getSetting(SettingsKeys.bangumiSyncEnable)) {
          throw StateError('请先开启 Bangumi 同步');
        }
        await _connectConfiguredToken();
        onProgress?.call('开始同步 Bangumi 状态', 0, 0);

        final priority = BangumiSyncPriority.fromValue(
          GStorage.getSetting(SettingsKeys.bangumiSyncPriority),
        );

        final remoteCollection = await BangumiApi.getBangumiCollectibles(
          username: username,
          limit: 50,
          onProgress: onProgress,
        );

        // [my新增] nsfw 归区信号 (2026-11-19 版): bgm 收藏列表对 nsfw 条目
        // "返回但脱敏" (subject name/name_cn 全空), 脱敏 = nsfw 信号。
        // [my修复·20261121] bgm 合规行为再变更 (实测): 收藏流不再脱敏
        // (全部条目带真名) 且 subject 无 nsfw 字段 — 旧信号整体失效,
        // bgm 账号的 R18 收藏全部以真实身份落表番区 (追番页混入里番内容,
        // 且与里番区原直连条目成对重复)。信号重建两层:
        // ①映射反查: remote id 命中本地里番区原条目的 bgmAssoc 或本地
        //   已有同 id 里番条目 → 作品已在里番区收藏, 追番区的真实 id 条
        //   目属冗余 (自愈删除; plan 前从远端剔除, 防每次同步重新拉回);
        // ②认证详情判定: 未命中的待定条目逐个取认证详情 (v0 subjects 带
        //   nsfw 字段, BangumiItem.fromJson 解析为瞬态 nsfwFlag), true →
        //   归里番区; 判定 false 的 id 记入本机缓存键 (不进同步), 免重复
        //   探测。详情取不到 (网络/无 token) 保守按非 nsfw 处理且不缓存。
        final redactedIds = <int>{
          for (final c in remoteCollection)
            if (c.name.isEmpty && c.nameCn.isEmpty) c.bangumiId,
        };

        final assocReverse = <int, int>{};
        for (final c in GStorage.collectibles.values) {
          final bgmId = c.bgmAssoc == null
              ? null
              : BgmWebService.mapBgmId(c.bgmAssoc!);
          if (bgmId == null) continue;
          assocReverse[bgmId] = c.bangumiItem.id;
        }
        // map 键兜底 (双源读取语义, 与 assocFor 一致)
        for (final e in BgmWebService.loadMap().entries) {
          final bgmId = BgmWebService.mapBgmId(e.value);
          final keyId = int.tryParse(e.key);
          if (bgmId == null || keyId == null) continue;
          if (!GStorage.collectibles.containsKey(keyId)) continue;
          assocReverse[bgmId] ??= keyId;
        }
        final localS1Ids = <int>{
          for (final c in GStorage.collectibles.values)
            if (c.section == 1) c.bangumiItem.id,
        };
        final skipRemoteIds = <int>{
          for (final c in remoteCollection)
            if (localS1Ids.contains(c.bangumiId) ||
                assocReverse.containsKey(c.bangumiId))
              c.bangumiId,
        };

        final localS0Ids = <int>{
          for (final c in GStorage.collectibles.values)
            if (c.section == 0) c.bangumiItem.id,
        };
        final verifiedIds = <int>{};
        try {
          verifiedIds.addAll((jsonDecode(GStorage.getSetting(
                      SettingsKeys.bgmSyncNsfwChecked)) as List? ??
                  const [])
              .whereType<num>()
              .map((v) => v.toInt()));
        } catch (e) {
          KazumiLogger().w('BangumiSync: nsfw checked cache unreadable',
              error: e);
        }
        // 探测集 = 新建候选 (本地无收藏的远端条目) ∪ 存量 s0 与远端交集
        // (含错区嫌疑与冲突) − 冗余 − 脱敏 − 已缓存
        final probeIds = <int>{
          for (final c in remoteCollection)
            if (!localS0Ids.contains(c.bangumiId) &&
                !skipRemoteIds.contains(c.bangumiId) &&
                !redactedIds.contains(c.bangumiId) &&
                !verifiedIds.contains(c.bangumiId))
              c.bangumiId,
          for (final id in localS0Ids)
            if (remoteCollection.any((c) => c.bangumiId == id) &&
                !skipRemoteIds.contains(id) &&
                !redactedIds.contains(id) &&
                !verifiedIds.contains(id))
              id,
        };
        final nsfwConfirmed = <int>{};
        if (probeIds.isNotEmpty) {
          final probeList = probeIds.toList()..sort();
          // [my优化] 并行探测 (同收藏流分页取数同款模式: 限速 200ms +
          // 3 并发) — 串行 250ms/条 对 300+ 存量首轮要 10 分钟; 缓存每
          // 20 条增量落盘, 中断可续不重探
          final limiter = AsyncRateLimiter(const Duration(milliseconds: 200));
          var probed = 0;
          Future<void> probeOne(int id) async {
            await limiter.acquire();
            final detail = await BangumiApi.getBangumiInfoByIDAuth(id);
            if (detail == null) {
              KazumiLogger().w(
                  'BangumiSync: nsfw probe unavailable id=$id, keep as normal');
            } else if (detail.nsfwFlag) {
              nsfwConfirmed.add(id);
            } else {
              verifiedIds.add(id);
            }
            probed++;
            onProgress?.call(
                '正在识别 bgm 收藏中的里番条目 ($probed/${probeList.length})',
                0,
                0);
            if (probed % 20 == 0 && verifiedIds.isNotEmpty) {
              await GStorage.putSetting(SettingsKeys.bgmSyncNsfwChecked,
                  jsonEncode(verifiedIds.toList()..sort()));
            }
          }

          const probeConcurrency = 3;
          final workerCount = probeList.length < probeConcurrency
              ? probeList.length
              : probeConcurrency;
          int next = 0;
          Future<void> worker() async {
            while (next < probeList.length) {
              final id = probeList[next++];
              await probeOne(id);
            }
          }

          await Future.wait(List.generate(workerCount, (_) => worker()));
          if (verifiedIds.isNotEmpty) {
            await GStorage.putSetting(SettingsKeys.bgmSyncNsfwChecked,
                jsonEncode(verifiedIds.toList()..sort()));
          }
        }
        final nsfwIds = <int>{...redactedIds, ...nsfwConfirmed};

        // 自愈 ②: 冗余真实 id 条目删除 — 作品已在里番区 (映射原条目),
        // 追番区的真实 id 副本成对重复; 删除本地并记变更 (bgm 网站收藏
        // 不动, 原条目后续类型变更时经反查路由再 POST)
        // [my修复 F3 20261128] 删除改走 deleteCollectible (写队列+flush):
        // 裸 box.delete 绕过收藏写队列, 崩溃窗口内删除可回卷成幽灵条目。
        for (final c in GStorage.collectibles.values.toList()) {
          if (c.section == 0 && skipRemoteIds.contains(c.bangumiItem.id)) {
            await GStorage.deleteCollectible(c.bangumiItem.id);
            await GStorage.appendCollectChange(
              bangumiId: c.bangumiItem.id,
              action: 3,
              type: 5,
            );
            KazumiLogger().i(
                'BangumiSync: redundant real-id collectible ${c.bangumiItem.id} removed (adult twin exists)');
          }
        }

        // [my修复] 自愈 ③: 里番区内冗余真实 id 副本删除 — 映射表
        // (adultBgmMap) 曾未注册同步 (20261128), 手机等设备首跑 bgm 收藏流
        // 时反查落空, 给已有直连条目 (哈希 id + info, 映射可反查) 的作品又
        // 建了一份真实 id 副本 → 成对重复 (iOS 实测)。反查命中即冗余:
        // 删除副本并记变更 (bgm 网站收藏不动, 直连条目继续代表该收藏)。
        // 纯 bgm 收藏 (无直连孪生) 不受影响 —— 其 id 不在反查表中。
        // [my修复 F3] 删除改走 deleteCollectible (写队列+flush，同自愈②)。
        for (final c in GStorage.collectibles.values.toList()) {
          if (c.section == 1 &&
              assocReverse.containsKey(c.bangumiItem.id) &&
              c.bangumiItem.id != assocReverse[c.bangumiItem.id]) {
            await GStorage.deleteCollectible(c.bangumiItem.id);
            await GStorage.appendCollectChange(
              bangumiId: c.bangumiItem.id,
              action: 3,
              type: c.type,
            );
            KazumiLogger().i(
                'BangumiSync: redundant real-id adult twin ${c.bangumiItem.id} removed (direct entry ${assocReverse[c.bangumiItem.id]} represents it)');
          }
        }

        // 自愈 ①: 已确认 nsfw 的本地 s0 存量迁里番区 (脱敏时代原逻辑)
        if (nsfwIds.isNotEmpty) {
          onProgress?.call('正在处理 bgm nsfw 条目归区', 0, 0);
          final locals = GStorage.collectibles.values.toList();
          for (final local in locals) {
            if (local.section != 0 ||
                !nsfwIds.contains(local.bangumiItem.id)) {
              continue;
            }
            // [my重构] 取详情+构造里番区条目走共享 _adultSectionCollectible
            await GStorage.putCollectible(
                await _adultSectionCollectible(local));
            await GStorage.appendCollectChange(
              bangumiId: local.bangumiItem.id,
              action: 2,
              type: local.type,
            );
            KazumiLogger().i(
                'BangumiSync: nsfw collectible ${local.bangumiItem.id} moved to adult section');
          }
        }

        // [my修改] 里番区 (section=1) 永不上传 Bangumi — 从本地侧剔除;
        // [my修复] 已在里番区的作品同时从远端剔除 (冗余防回拉, 见上)
        final mergePlan = CollectSyncMerger.planBangumi(
          localCollectibles: GStorage.collectibles.values
              .where((c) => c.section != 1)
              .toList(),
          remoteCollections: remoteCollection
              .where((c) => !skipRemoteIds.contains(c.bangumiId))
              .toList(),
          priority: priority,
        );
        final totalOperations = mergePlan.totalOperations;

        if (totalOperations == 0) {
          onProgress?.call('未发现状态差异，无需同步', 1, 1);
          return;
        }

        int syncedCount = 0;
        if (mergePlan.localOnlyUploads.isNotEmpty) {
          onProgress?.call('正在上传本地新增状态', syncedCount, totalOperations);
          for (final upload in mergePlan.localOnlyUploads) {
            final updated = await BangumiApi.updateBangumiByType(
              upload.bangumiId,
              upload.type,
            );
            if (!updated) {
              onProgress?.call('上传本地新增状态失败', syncedCount, totalOperations);
              throw Exception('同步失败：条目 ${upload.bangumiId} 上传到 Bangumi 失败');
            }
            syncedCount++;
            onProgress?.call('正在上传本地新增状态', syncedCount, totalOperations);
          }
        }

        if (mergePlan.remoteOnlyPuts.isNotEmpty) {
          onProgress?.call('正在补全本地缺失状态', syncedCount, totalOperations);
          for (final mutation in mergePlan.remoteOnlyPuts) {
            await _applyLocalMutation(
                await _patchNsfwMutation(mutation, nsfwIds));
            syncedCount++;
            onProgress?.call('正在补全本地缺失状态', syncedCount, totalOperations);
          }
        }

        if (mergePlan.conflictUploads.isNotEmpty) {
          onProgress?.call(
              '${priority.label}：正在上传冲突状态', syncedCount, totalOperations);
          for (final upload in mergePlan.conflictUploads) {
            final updated = await BangumiApi.updateBangumiByType(
              upload.bangumiId,
              upload.type,
            );
            if (!updated) {
              throw Exception('同步失败：条目 ${upload.bangumiId} 上传到 Bangumi 失败');
            }
            syncedCount++;
            onProgress?.call(
                '${priority.label}：正在上传冲突状态', syncedCount, totalOperations);
          }
        }
        if (mergePlan.conflictLocalUpdates.isNotEmpty) {
          onProgress?.call(
              '${priority.label}：正在更新本地冲突状态', syncedCount, totalOperations);
          for (final mutation in mergePlan.conflictLocalUpdates) {
            await _applyLocalMutation(
                await _patchNsfwMutation(mutation, nsfwIds));
            syncedCount++;
            onProgress?.call(
                '${priority.label}：正在更新本地冲突状态', syncedCount, totalOperations);
          }
        }
        onProgress?.call('Bangumi 状态同步完成', 1, 1);
      } catch (e) {
        KazumiLogger().e('Bangumi sync failed', error: e);
        rethrow;
      }
    });
  }

  /// [my新增] 脱敏 (nsfw) 条目补全: 认证按 ID 直取全量元数据并归里番区
  /// (section=1); 详情拉取失败时仍归区 (脱敏数据总好过硬塞表番区)。
  Future<BangumiLocalMutation> _patchNsfwMutation(
      BangumiLocalMutation mutation, Set<int> nsfwIds) async {
    final id = mutation.collectible.bangumiItem.id;
    if (!nsfwIds.contains(id)) return mutation;
    return BangumiLocalMutation(
      collectible: await _adultSectionCollectible(mutation.collectible),
      changeAction: mutation.changeAction,
    );
  }

  /// [my重构] nsfw 归区公共帮手 — 自愈循环与 _patchNsfwMutation 重复的
  /// "认证取详情 + 构造 section=1 条目"统一。getBangumiInfoByIDAuth
  /// 内部吞错恒返 null (不抛), 失败回退脱敏原条目。
  /// [my修复] 重建携带 bgmAssoc (归区重建丢字段 = 关联丢失同类 bug)
  Future<CollectedBangumi> _adultSectionCollectible(
      CollectedBangumi c) async {
    final detail = await BangumiApi.getBangumiInfoByIDAuth(c.bangumiItem.id);
    return CollectedBangumi(detail ?? c.bangumiItem, c.time, c.type,
        section: 1, bgmAssoc: c.bgmAssoc);
  }
}
