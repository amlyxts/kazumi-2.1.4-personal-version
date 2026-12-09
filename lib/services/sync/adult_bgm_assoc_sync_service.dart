// [my新增 A4 20261209] 里番 bgm 关联独立同步服务 (方案C)。
// 仿 DanmakuShieldSyncService/AssetsSyncService: 只订阅 localUserChange
// (remoteApplied 是同步自身回声, 再推送成环 — A3.3) → 2s 防抖 → 读远端 →
// 纯函数合并 → 本地落地 → 发布; 启动延迟拉取一次; 失败只记日志与失败记录
// (白名单脱敏), 不阻塞本地关联操作; 不发无谓轮询。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/modules/collect/adult_bgm_assoc_merge.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webdav.dart';

class AdultBgmAssocSyncService {
  AdultBgmAssocSyncService._();

  static final AdultBgmAssocSyncService instance = AdultBgmAssocSyncService._();

  StreamSubscription<AdultBgmAssocChangeEvent>? _subscription;
  Timer? _debounceTimer;
  Timer? _startupPullTimer;
  bool _started = false;

  /// [A4.3] single-flight 串行队列: 启动拉取/防抖自动同步/手动同步全部
  /// 串行 — 禁止两路合并/发布并行 (本地写入前若存在"已读取未应用"的远端
  /// 更新, 由串行保证先完成该次合并再取高水位, A1.1)。
  Future<void> _queue = Future<void>.value();

  /// [A4.3] 补推轮数上限 (同步期间持续产生新变更时的防风暴护栏)。
  static const int _maxCatchUpRounds = 3;

  /// [my新增] WebDav 注入点 (单测用; 生产恒为 null, 走 DI 容器)。
  @visibleForTesting
  WebDav? webDavOverride;

  WebDav? _webDav() {
    try {
      return webDavOverride ?? inject<WebDav>();
    } catch (_) {
      return null;
    }
  }

  /// [A4.3] start() 幂等: 重复调用不重复订阅、不重复挂定时器。
  void start() {
    if (_started) return;
    _started = true;
    // 启动延迟拉取一次 (避开启动网络高峰; 调度点二次检查开关, A4.4)
    _startupPullTimer = Timer(const Duration(seconds: 5), () {
      _startupPullTimer = null;
      unawaited(syncIfEnabled());
    });
    // 只订阅本地用户变更 (A3.3 硬性)
    _subscription ??= BgmWebService.assocChanges
        .where((e) => e.source == AdultBgmAssocChangeSource.localUserChange)
        .listen((_) => _scheduleDebounce());
  }

  /// [测试缝] 停止自动同步 (取消订阅/挂起定时器), 进程级单例复位用。
  /// 生产代码不调用。
  @visibleForTesting
  void stopForTest() {
    _startupPullTimer?.cancel();
    _startupPullTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _subscription?.cancel();
    _subscription = null;
    _started = false;
  }

  void _scheduleDebounce() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(seconds: 2), () {
      // 调度点二次检查开关 (A4.4: 关闭时已排队的防抖任务不执行)
      unawaited(syncIfEnabled());
    });
  }

  /// 自动同步 (开关未开启则静默跳过; 失败只记日志/失败记录, 不抛出)。
  Future<void> syncIfEnabled() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isAdultBgmAssocSyncEnabled) return;
    try {
      await syncNow();
    } catch (e, stackTrace) {
      KazumiLogger().w(
        'AdultBgmAssocSync: 自动同步失败; 本地变更不受影响',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// 手动/自动同步入口 (读+合并+落地+发布, 串行化)。返回本次应用的变更
  /// 数; 未开启/未配置抛异常 (手动同步反馈用, 不静默失败)。
  ///
  /// [A4.3] 同步开始前记录本地变更序号 (epoch); 结束后比对 — 同步期间
  /// 产生的新变更立即补推一轮 (防抖合并), 直到稳定或达轮数上限。
  Future<int> syncNow() {
    final run = _queue.then((_) => _runSyncCycle());
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<int> _runSyncCycle() async {
    final webDav = _webDav();
    if (webDav == null || !webDav.isAdultBgmAssocSyncEnabled) {
      throw Exception('里番关联同步未开启或 WebDAV 未配置');
    }
    var applied = 0;
    var rounds = 0;
    while (true) {
      rounds++;
      final epochBefore = BgmWebService.assocLocalEpoch;
      applied += await _syncRound(webDav);
      if (BgmWebService.assocLocalEpoch == epochBefore ||
          rounds >= _maxCatchUpRounds) {
        break;
      }
      KazumiLogger().i('AdultBgmAssocSync: 同步期间有新变更, 补推一轮');
    }
    return applied;
  }

  Future<int> _syncRound(WebDav webDav) async {
    var applied = 0;
    try {
      final outcome = await webDav.syncAdultBgmAssoc(
        merge: (remote) async {
          // §10: 首次迁移前一次性本地备份 (自限频, 失败不阻塞)
          await BgmWebService.backupRawMapForMigration();
          final merged = mergeAdultBgmAssoc(
            localEntries: BgmWebService.loadMap(),
            localTombstones: BgmWebService.loadTombstones(),
            remoteEntries: remote.entries,
            remoteTombstones: remote.tombstones,
          );
          applied = await BgmWebService.applyMerged(merged);
          // payload 基于"发布前一刻"的合并结果重新 export (A4.1/A4.3:
          // 冲突重试与补推都走这里, 不复用旧 payload)
          return AdultBgmAssocSyncOutcome(
            payload: encodeAdultBgmAssocPayload(
              entries: merged.entries,
              tombstones: merged.tombstones,
              updatedAt: BgmWebService.assocNowMillis(),
            ),
            appliedChanges: applied,
          );
        },
      );
      applied = outcome?.appliedChanges ?? 0;
      // [A4.4] 上次成功同步时间只在完整成功 (读+合并+发布均成功) 后更新;
      // 部分失败/失败不更新。失败记录保留 (最近一次失败供排查, 规格允许),
      // 成功只更新成功时间。
      await GStorage.putSetting(
        SettingsKeys.adultBgmAssocSyncUpdatedAt,
        BgmWebService.assocNowMillis(),
      );
      KazumiLogger().i('AdultBgmAssocSync: 同步成功 (应用 $applied 条变更)');
    } on AdultBgmAssocCorruptException catch (e) {
      // A4.2: 损坏远端 → 本地数据不动, 错误可观测
      _recordFailure('read: 远端文件损坏 (${e.reason})');
      rethrow;
    } catch (e) {
      _recordFailure(_sanitizeReason(e));
      rethrow;
    }
    return applied;
  }

  /// [A4.4] 失败原因白名单脱敏: 只允许 阶段/错误类型/HTTP 状态码 —
  /// 禁止 Cookie、Token、Authorization、请求头/体、播放/源地址等敏感
  /// 内容进设置键与日志 (落盘前裁剪)。
  String _sanitizeReason(Object error) {
    final type = error.runtimeType.toString();
    final status = RegExp(r'HTTP (\d{3})').firstMatch(error.toString());
    return status == null ? type : '$type (HTTP ${status.group(1)})';
  }

  void _recordFailure(String reason) {
    // 双保险: reason 截断 (防意外长文本)
    final safe = reason.length > 120 ? reason.substring(0, 120) : reason;
    unawaited(
      GStorage.putSetting(
        SettingsKeys.adultBgmAssocSyncLastFailure,
        jsonEncode({'ts': BgmWebService.assocNowMillis(), 'reason': safe}),
      ),
    );
    KazumiLogger().w('AdultBgmAssocSync: 同步失败 ($safe)');
  }
}
