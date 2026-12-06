import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/sync/webdav_lock_registry.dart';

/// [my修复 F1 20261128] WebDAV 发布安全序列（修 P0-2 发布窗口丢文件）。
///
/// 坚果云实测（探针汇总见 `项目分阶段修复实施计划_20261128.md` §〇）：
/// - PUT 覆盖已有文件中断会留下半截目标 → 绝不允许直写目标；
/// - COPY/MOVE 到已存在目标 = 409（Overwrite:T 也不行）→ 只能"目标不存在"场景；
/// - COPY 到不存在目标 = 原子 test-and-set → 可构建跨设备竞争锁；
/// - 无 ETag/If-Match 条件保护 → 用内容代际比对做事后冲突检测。
///
/// 发布序列（安全等级 A：竞争锁 + 版本化恢复点 + 代际比对 + 每步校验）：
///   0. 获取锁: 写前登记（登记表记录先于锁存在）→ PUT 声明 → COPY 声明到
///      `$dest.lock`。COPY 未成功时回读锁裁决：锁内 txId 是本次 = COPY
///      歧义实际成功；锁登记在本机且不在途 = 本机泄漏锁，删除后重抢一次；
///      其余（未登记/他人锁）→ 删自己的暂存声明并中止——超阈值疑似失效
///      lockStale / 活跃冲突 lockConflict，均不自动删除既有锁，须人工确认
///      旧发布进程停止后清理（F1b 语义不变）
///   1. PUT 内容 → `$dest.cache.DEVICE.txId`（旧残留一致可复用）
///   2. GET 临时件回读校验（大小+MD5 == 本地）
///   3. 恢复点: COPY 目标 → `$dest.prev.DEVICE.NNN` → 回读校验
///   4. 代际比对: 再 GET 目标与恢复点内容比对（不一致=并发发布 → 放弃覆盖）
///   5. DELETE 目标
///   6. MOVE 临时件 → 目标（失败退避 15/30/60s ×3；仍败=保留 temp+prev 报告，
///      禁止 PUT 目标兜底）
///   7. GET 目标校验 == 本地（失败 → 校验锁仍归我后，COPY 最新恢复点重建旧版；
///      锁被抢时不触碰目标）
///   8. 释放锁（读锁校验 txId 后 DELETE；读失败按状态重试，耗尽保留登记待
///      下次清理；每关键阶段校验锁仍归我）
///
/// 泄漏自愈：登记表 + 在途集合证明"本机既往事务已结束"的锁可安全删除
/// （见 [WebDavRemoteFileCommitter.cleanupRegisteredLocks] 与抢锁重试）。
///
/// 中断恢复：temp 残留→回读复用；prev 残留→序号递增；目标缺失→先 COPY
/// 最新恢复点重建旧版再重走。
///
/// 读取端多级回退见 [WebDavRemoteFileReader]。

/// 与远端的低层操作接口。生产实现走 webdav_client 原始请求（拿精确状态码，
/// 规避包内 wdCopyMove 对 409 的无限父目录重试陷阱）；测试实现用内存模拟。
abstract class WebDavPublishOps {
  /// PUT 本地文件 → 远端路径，返回 HTTP 状态码（201/204）。
  Future<int> putFromFile(String localFilePath, String remotePath);

  /// GET 远端文件，返回状态码与内容（200 时 bytes 非空；404 时 bytes 为空）。
  Future<WebDavGetResult> getBytes(String remotePath);

  /// COPY（overwrite=F 原始语义），返回精确状态码（201=目标不存在成功，
  /// 409=目标已存在/竞争失败）。
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath);

  /// MOVE（overwrite=F 原始语义），返回精确状态码（201=成功）。
  Future<int> moveNoOverwrite(String sourcePath, String destinationPath);

  /// DELETE，返回状态码（204/200/404 均视为目标不存在或删除成功）。
  Future<int> delete(String remotePath);

  /// 列出父目录下的文件名（不含目录）；父目录不存在返回空表。
  Future<List<String>> listNames(String parentPath);
}

enum WebDavPublishFailureKind {
  /// 锁被其他设备/实例持有（保留 claim 证据，中止发布）。
  lockConflict,

  /// 锁疑似失效（持有者时间戳超阈值，不限持有者设备）——按设计不自动
  /// 回收，必须确认旧发布进程已停止后人工/受控清理。
  lockStale,

  /// 内容代际比对不一致：检测到并发发布，放弃本次覆盖（目标完好），
  /// 调用方应重新拉取-合并-重走。
  generationConflict,

  /// 临时件回读校验失败（上传中断残留半截文件）。
  tempVerifyFailed,

  /// MOVE 重试耗尽仍失败（temp+prev 保留，目标可能缺失）。
  moveFailed,

  /// 目标切换后校验失败（已尝试恢复点重建旧版）。
  verifyFailedRestored,

  /// 中断恢复时从恢复点重建旧目标失败。
  restoreFailed,
}

class WebDavPublishException implements Exception {
  const WebDavPublishException(this.kind, this.message, {this.details});

  final WebDavPublishFailureKind kind;
  final String message;
  final Map<String, dynamic>? details;

  @override
  String toString() =>
      'WebDavPublishException(${kind.name}): $message'
      '${details == null ? '' : ' details=$details'}';
}

/// 发布参数（测试可注入短退避/假时钟）。
class WebDavPublishConfig {
  const WebDavPublishConfig({
    required this.newTxId,
    DateTime Function()? now,
    Future<void> Function(Duration delay)? delay,
    this.lockStaleThreshold = const Duration(seconds: 120),
    List<Duration>? moveRetryBackoff,
    this.recoveryPointsToKeep = 2,
    this.releaseReadRetries = 3,
    List<Duration>? releaseReadBackoff,
    this.verifyReadRetries = 2,
    List<Duration>? verifyReadBackoff,
  }) : _now = now,
       _delay = delay,
       moveRetryBackoff =
           moveRetryBackoff ??
           const [
             Duration(seconds: 15),
             Duration(seconds: 30),
             Duration(seconds: 60),
           ],
       // [my新增 20261206] 释放锁读重试（12-02 事故：读锁 503 被判"锁
       // 不是我的"不删 → 泄漏）。等待走 [delay]（测试注入空操作）。
       releaseReadBackoff =
           releaseReadBackoff ??
           const [
             Duration(seconds: 1),
             Duration(seconds: 2),
             Duration(seconds: 4),
           ],
       // [my优化 20261206] 发布中途锁校验的读重试（读失败不再直接判"锁被
       // 抢"：坚果云暂时性错误会造成误中止并遗留待清理的锁）。
       verifyReadBackoff =
           verifyReadBackoff ??
           const [Duration(seconds: 1), Duration(seconds: 2)];

  final String Function() newTxId;
  final DateTime Function()? _now;
  final Future<void> Function(Duration delay)? _delay;
  final Duration lockStaleThreshold;

  /// MOVE 失败退避序列（15/30/60s，探针实测坚果云限流下的安全节奏）。
  final List<Duration> moveRetryBackoff;

  /// 每设备保留的恢复点份数（发布成功且目标校验通过后清理第 3 份起）。
  final int recoveryPointsToKeep;

  /// [my新增 20261206] 释放锁时读锁失败/异常状态的重试次数（首次读取
  /// 之外）。重试耗尽仍失败 → 保留登记，待下次发布/启动时清理。
  final int releaseReadRetries;

  /// [my新增 20261206] 释放锁读重试的退避序列（与 [releaseReadRetries]
  /// 对齐；超长时取最后一档）。
  final List<Duration> releaseReadBackoff;

  /// [my优化 20261206] 发布中途锁校验的读重试次数（读失败/异常状态码时）。
  final int verifyReadRetries;

  /// [my优化 20261206] 发布中途锁校验读重试的退避序列（超长取最后一档）。
  final List<Duration> verifyReadBackoff;

  DateTime now() => _now?.call() ?? DateTime.now();
  Future<void> delay(Duration d) => _delay?.call(d) ?? Future<void>.delayed(d);
}

/// GET 结果（状态码 + 可选内容字节）。
class WebDavGetResult {
  const WebDavGetResult(this.statusCode, this.bytes);
  final int statusCode;
  final List<int>? bytes;
}

/// 锁声明文件内容（lock claim）。
Map<String, dynamic> _lockClaim({
  required String holder,
  required String txId,
  required int createdAt,
  required String target,
}) => {
  'holder': holder,
  'txId': txId,
  'createdAt': createdAt,
  'target': target,
};

class WebDavRemoteFileCommitter {
  const WebDavRemoteFileCommitter();

  /// [my新增 20261206] 本进程在途发布事务号集合。登记记录里的 txId 不在
  /// 此集合 ⇒ 该事务已结束或进程已死 ⇒ 其登记的锁可安全删除（安全前提：
  /// 同一数据目录仅一个进程，见 §4.4）。static 保证跨实例（const 构造）
  /// 一致。
  static final Set<String> _inFlightTxIds = <String>{};

  /// 按安全序列把本地文件发布为远端目标（覆盖语义）。
  ///
  /// [deviceId] 为调用方解析出的每设备稳定标识（8 位 hex，不含点）；
  /// [scratchDirectory] 用于回读校验的临时落盘（调用方负责创建与清理）；
  /// [lockRegistry] 为发布锁登记表（可选，默认空实现——行为与未接入
  /// 登记表前一致）。
  ///
  /// [my修复 20261206] 锁泄漏自愈：写前登记（记录先于锁存在）→ 抢锁
  /// 失败时删除自己的暂存声明 → 释放阶段读失败按状态重试、耗尽保留登记
  /// → 抢锁遇"本机登记且不在途"的遗留锁自动清理后重抢（未登记的锁仍
  /// 维持 F1b 人工确认语义，绝不自动删除）。
  Future<void> publishFile({
    required String sourceFilePath,
    required String destinationPath,
    required WebDavPublishOps ops,
    required Directory scratchDirectory,
    required String deviceId,
    required WebDavPublishConfig config,
    WebDavLockRegistry? lockRegistry,
  }) async {
    final registry = lockRegistry ?? const WebDavNoopLockRegistry();
    final txId = config.newTxId();
    final parentPath = _parentOf(destinationPath);
    final lockPath = '$destinationPath.lock';
    final stagingPath = '$destinationPath.lock.staging.$deviceId.$txId';
    final tempPrefix = '$destinationPath.cache.$deviceId.';
    final prevPrefix = '$destinationPath.prev.$deviceId.';
    final tempPath = '$tempPrefix$txId';

    _inFlightTxIds.add(txId);
    // [my新增 20261206] 写前登记（先于锁声明上传）：进程在任何时刻被杀
    // 都不会出现"有锁无记录"。登记失败不阻断发布——降级为修复前现状
    // （泄漏锁退回人工清理），记 WARNING。
    try {
      await registry.add(
        WebDavLockRecord(
          lockPath: lockPath,
          txId: txId,
          target: destinationPath,
          createdAt: config.now().millisecondsSinceEpoch ~/ 1000,
        ),
      );
    } catch (e) {
      KazumiLogger().w('WebDavPublish: 发布锁登记写入失败（本次若泄漏将退回人工清理）', error: e);
    }

    try {
      // ---- 0. 获取锁（COPY 竞争 test-and-set）----
      await _writeLockClaim(
        stagingPath,
        deviceId,
        txId,
        destinationPath,
        scratchDirectory,
        ops,
      );
      await _acquireLockOrCleanup(
        ops: ops,
        config: config,
        registry: registry,
        deviceId: deviceId,
        txId: txId,
        destinationPath: destinationPath,
        lockPath: lockPath,
        stagingPath: stagingPath,
      );
      if (!await _verifyLockIsOurs(lockPath, txId, ops)) {
        throw WebDavPublishException(
          WebDavPublishFailureKind.lockConflict,
          '锁回读校验失败（被第三方覆盖或内容不符）',
          details: {'lock': lockPath, 'txId': txId},
        );
      }

      var lockHeld = true;
      Future<void> releaseLock() async {
        if (!lockHeld) return;
        lockHeld = false;
        // [my修复 20261206] 释放不再"读失败 = 锁不是我的"：读失败/异常
        // 状态码按重试额度重试，仍失败则保留登记待下次清理；全程绝不
        // 向外抛（不影响发布结果）。读取次数精确可控（测试计数断言），
        // 需要状态码，故直接用 ops.getBytes（_readLockClaim 把非 200 都
        // 压成 null，分不清 404 和 503）。
        try {
          var settled = false;
          for (
            var attempt = 0;
            attempt <= config.releaseReadRetries;
            attempt++
          ) {
            WebDavGetResult read;
            try {
              read = await ops.getBytes(lockPath);
            } catch (_) {
              read = const WebDavGetResult(0, null); // 网络层故障按"其他"处理
            }
            if (read.statusCode == 200) {
              final claim = _parseLockClaimBytes(read.bytes);
              final holderTxId = claim?['txId']?.toString();
              if (claim != null && holderTxId == txId) {
                var deleted = false;
                try {
                  await ops.delete(lockPath);
                  deleted = true;
                } catch (_) {}
                if (deleted) {
                  try {
                    await registry.remove(lockPath, txId);
                  } catch (_) {}
                }
                // DELETE 失败 → 保留登记，结束（下次启动/发布时再删）。
                settled = true;
                break;
              }
              if (claim != null) {
                // 200 但锁是别人的：绝不删除；移除本次记录（锁非本事务持有）。
                try {
                  await registry.remove(lockPath, txId);
                } catch (_) {}
                settled = true;
                break;
              }
              // 200 但内容不可解析 → 当作"其他状态"走重试。
            } else if (read.statusCode == 404) {
              // 锁已不存在：移除本次记录，不重试。
              try {
                await registry.remove(lockPath, txId);
              } catch (_) {}
              settled = true;
              break;
            }
            if (attempt < config.releaseReadRetries) {
              final backoff =
                  config.releaseReadBackoff[attempt.clamp(
                    0,
                    config.releaseReadBackoff.length - 1,
                  )];
              await config.delay(backoff);
            }
          }
          if (!settled) {
            KazumiLogger().w('WebDavPublish: 发布锁释放失败，已登记待清理（lock=$lockPath）');
          }
        } catch (_) {
          // 释放的任何意外都不影响发布结果。
        }
      }

      try {
        // [my优化 20261206] 目录列表只取一次：残留扫描、恢复点序号、清理
        // 共用（原先 3 次 LIST）。失败时为 null，各步骤退回各自 LIST/GET。
        List<String>? parentNames;
        try {
          parentNames = await ops.listNames(parentPath);
        } catch (_) {
          parentNames = null;
        }

        // [my优化 20261206] 目标存在性检查与内容读取合并为一次 GET（原先
        // "存在性 GET + 内容 GET"各一次）。目标缺失 = 上次发布在"删除目标
        // 后"中断 → 从恢复点重建旧版，重建后补读一次内容。
        var destBytes = await _tryGetBytes(destinationPath, ops);
        if (destBytes == null) {
          final restored = await _restoreNewestRecoveryPoint(
            destinationPath: destinationPath,
            parentPath: parentPath,
            ops: ops,
            parentNames: parentNames,
          );
          if (restored) {
            KazumiLogger().i('WebDavPublish: 检测到目标缺失（上次发布中断），已从恢复点重建旧版');
            destBytes = await _tryGetBytes(destinationPath, ops);
          }
        }

        // ---- 1+2. 临时件上传 + 回读校验（旧残留一致可复用）----
        final uploaded = await _uploadAndVerifyTemp(
          sourceFilePath: sourceFilePath,
          tempPath: tempPath,
          tempPrefix: tempPrefix,
          scratchDirectory: scratchDirectory,
          ops: ops,
          parentNames: parentNames,
        );
        if (!uploaded) {
          throw const WebDavPublishException(
            WebDavPublishFailureKind.tempVerifyFailed,
            '临时件回读校验失败（中断残留或上传不完整）',
          );
        }

        // ---- 3+4. 恢复点 + 内容代际比对 ----
        String? newPrevPath;
        if (destBytes != null) {
          final prevSeq = await _nextRecoveryPointSeq(
            prevPrefix,
            parentPath,
            ops,
            parentNames: parentNames,
          );
          final prevPath = '$prevPrefix${_formatSeq(prevSeq)}';
          newPrevPath = prevPath;
          final copyPrevStatus = await ops.copyNoOverwrite(
            destinationPath,
            prevPath,
          );
          if (copyPrevStatus != 201 && copyPrevStatus != 204) {
            // 目标完好，只是恢复点建立失败 → 中止（安全侧）。
            throw WebDavPublishException(
              WebDavPublishFailureKind.moveFailed,
              '恢复点建立失败（COPY status=$copyPrevStatus），目标未动',
              details: {'prev': prevPath},
            );
          }
          final prevBytes = await _tryGetBytes(prevPath, ops);
          if (prevBytes == null || !_bytesEqual(prevBytes, destBytes)) {
            // 恢复点与目标不一致（COPY 半途/服务端异常）→ 删恢复点、中止。
            try {
              await ops.delete(prevPath);
            } catch (_) {}
            throw WebDavPublishException(
              WebDavPublishFailureKind.moveFailed,
              '恢复点回读校验失败，目标未动',
              details: {'prev': prevPath},
            );
          }
          // [my优化 20261206] 删掉恢复点创建后这次锁校验：它与"删除目标前"
          // 那次之间只隔一次代际比对 GET，后者紧邻 DELETE，足以拦截抢锁
          //（本次发布不删目标，风险窗口不增加）。
          // 代际比对：恢复点建立后再 GET 目标，与恢复点内容比对。
          final destNow = await _tryGetBytes(destinationPath, ops);
          if (destNow == null || !_bytesEqual(destNow, destBytes)) {
            // 并发发布检测：有其他设备刚发布了新版本 → 放弃覆盖（不删目标），
            // 保留 temp/.prev，由调用方重新合并后重走。
            throw const WebDavPublishException(
              WebDavPublishFailureKind.generationConflict,
              '内容代际比对不一致：检测到并发发布，放弃本次覆盖（目标完好）',
            );
          }
        }

        if (!await _verifyLockIsOursRetrying(ops, config, lockPath, txId)) {
          throw const WebDavPublishException(
            WebDavPublishFailureKind.lockConflict,
            '删除目标前发现锁被抢，中止发布',
          );
        }

        // ---- 5. DELETE 目标 ----
        try {
          await ops.delete(destinationPath);
        } catch (_) {
          if (await _tryGetBytes(destinationPath, ops) != null) rethrow;
        }

        // ---- 6. MOVE 临时件 → 目标（退避重试）----
        var moved = false;
        WebDavPublishException? moveError;
        for (final backoff in config.moveRetryBackoff) {
          final moveStatus = await ops.moveNoOverwrite(
            tempPath,
            destinationPath,
          );
          if (moveStatus == 201 || moveStatus == 204) {
            moved = true;
            break;
          }
          moveError = WebDavPublishException(
            WebDavPublishFailureKind.moveFailed,
            'MOVE 临时件失败 status=$moveStatus（保留 temp+prev，禁止 PUT 目标兜底）',
            details: {'temp': tempPath, 'attemptBackoff': backoff.toString()},
          );
          await config.delay(backoff);
          if (!await _verifyLockIsOursRetrying(ops, config, lockPath, txId)) {
            throw const WebDavPublishException(
              WebDavPublishFailureKind.lockConflict,
              'MOVE 重试期间锁被抢，中止发布',
            );
          }
        }
        if (!moved) {
          throw moveError ??
              const WebDavPublishException(
                WebDavPublishFailureKind.moveFailed,
                'MOVE 临时件失败（重试耗尽）',
              );
        }

        // ---- 7. 目标校验 ----
        final finalBytes = await _tryGetBytes(destinationPath, ops);
        final localBytes = await File(sourceFilePath).readAsBytes();
        if (finalBytes == null || !_bytesEqual(finalBytes, localBytes)) {
          // [my修复 F1b] 重建含 DELETE（恢复点覆盖语义）——执行前必须确认
          // 锁仍归我；锁被抢时不触碰目标（可能是抢锁方正在写的内容），
          // temp 保留可人工恢复。
          final lockStillOurs = await _verifyLockIsOursRetrying(
            ops,
            config,
            lockPath,
            txId,
          );
          var restored = false;
          if (lockStillOurs) {
            restored = await _restoreNewestRecoveryPoint(
              destinationPath: destinationPath,
              parentPath: parentPath,
              ops: ops,
            );
          }
          throw WebDavPublishException(
            WebDavPublishFailureKind.verifyFailedRestored,
            !lockStillOurs
                ? '目标校验失败且锁已非我方持有——不触碰目标（避免干扰持锁方），'
                      '临时件保留可人工恢复'
                : restored
                ? '目标校验失败，已从恢复点重建旧版'
                : '目标校验失败且无可用恢复点（目标保持缺失，临时件保留可人工恢复）',
            details: {'temp': tempPath, 'lockStillOurs': lockStillOurs},
          );
        }

        // ---- 成功：清理旧恢复点（保留最新 N 份/设备）+ 自己的残留临时件/声明 ----
        await _cleanupOwnArtifacts(
          destinationPath: destinationPath,
          parentPath: parentPath,
          tempPrefix: tempPrefix,
          prevPrefix: prevPrefix,
          stagingPrefix: '$destinationPath.lock.staging.$deviceId.',
          // 成功路径上临时件已被 MOVE 成目标，不必再 DELETE（省一个请求）；
          // 失败路径不会走到清理。
          tempPath: null,
          stagingPath: stagingPath,
          newPrevPath: newPrevPath,
          parentNames: parentNames,
          keepPrev: config.recoveryPointsToKeep,
          ops: ops,
        );
      } finally {
        await releaseLock();
      }
    } finally {
      // [my新增 20261206] 事务收尾：无论成败，txId 移出在途集合（此后
      // 其登记记录即视为"事务已结束"，锁可被自愈清理）。
      _inFlightTxIds.remove(txId);
    }
  }

  /// [my新增 20261206] 抢锁流程（替换旧"COPY 一次 + 失败即抛"）：
  /// COPY 未成功时回读锁，按锁内容与登记表裁决：
  /// - 锁内 txId == 本次 → COPY 实际成功（服务端已复制，仅状态码异常）；
  /// - 首次尝试且登记表命中 (lock, 锁内 txId) 且该 txId 不在途 → 本机
  ///   既往事务泄漏的锁，删除后重抢一次（F1b 的"未登记不自动删"不变）；
  /// - 404 且首次 → 锁刚被释放，重抢一次；
  /// - 其余 → 未登记/他人锁，维持现状退出。
  /// 未获锁时：删除自己的暂存声明（文件名含本机 deviceId 与本次 txId，
  /// 只有本进程可能创建）、移除本次登记，再按持有者信息抛出 lockStale /
  /// lockConflict（读不到持有者时按 lockConflict，文案注明无法读取）。
  /// 读锁过程抛异常（网络层故障）→ 同样清理后把该异常原样抛出。
  Future<void> _acquireLockOrCleanup({
    required WebDavPublishOps ops,
    required WebDavPublishConfig config,
    required WebDavLockRegistry registry,
    required String deviceId,
    required String txId,
    required String destinationPath,
    required String lockPath,
    required String stagingPath,
  }) async {
    Map<String, dynamic>? holderClaim;
    var copyStatus = 0;
    for (var attempt = 1; attempt <= 2; attempt++) {
      copyStatus = await ops.copyNoOverwrite(stagingPath, lockPath);
      if (copyStatus == 201 || copyStatus == 204) {
        return; // 获锁
      }
      // COPY 未成功 → 回读锁（原始状态码，区分 404/503）。
      WebDavGetResult read;
      try {
        read = await ops.getBytes(lockPath);
      } catch (_) {
        // 网络层故障：清理后把该异常原样抛出。
        await _cleanupAbortedAcquisition(
          lockPath,
          txId,
          stagingPath,
          registry,
          ops,
        );
        rethrow;
      }
      if (read.statusCode == 200) {
        holderClaim = _parseLockClaimBytes(read.bytes);
        final holderTxId = holderClaim?['txId']?.toString();
        if (holderTxId == txId) {
          return; // COPY 歧义：实际已成功
        }
        var registered = false;
        if (holderTxId != null) {
          try {
            registered = (await registry.load()).any(
              (record) =>
                  record.lockPath == lockPath && record.txId == holderTxId,
            );
          } catch (_) {
            registered = false; // 登记读不到 = 视为未登记（安全侧）
          }
        }
        if (attempt == 1 &&
            registered &&
            holderTxId != null &&
            !_inFlightTxIds.contains(holderTxId)) {
          // 本机既往事务泄漏的锁：txId 已不在途 = 事务已结束或进程已死。
          try {
            await ops.delete(lockPath);
          } catch (_) {
            break; // 删不掉 → 不重抢（下次发布/启动清理再试）
          }
          try {
            await registry.remove(lockPath, holderTxId);
          } catch (_) {}
          KazumiLogger().w('WebDavPublish: 已自动清理本机遗留锁（lock=$lockPath，登记事务已结束）');
          continue; // 重抢一次
        }
        break; // 未登记的锁：维持现状（F1b 人工确认语义）
      } else if (read.statusCode == 404 && attempt == 1) {
        continue; // 锁刚被别人释放，重抢一次
      } else {
        break;
      }
    }
    // 未获锁：清理自己的暂存与登记，按持有者信息抛出。
    await _cleanupAbortedAcquisition(
      lockPath,
      txId,
      stagingPath,
      registry,
      ops,
    );
    final holderId = holderClaim?['holder']?.toString();
    final createdAt = (holderClaim?['createdAt'] as num?)?.toInt();
    final isStale =
        createdAt != null &&
        DateTime.now().isAfter(
          DateTime.fromMillisecondsSinceEpoch(
            createdAt * 1000,
          ).add(config.lockStaleThreshold),
        );
    if (isStale) {
      throw WebDavPublishException(
        WebDavPublishFailureKind.lockStale,
        '发布锁疑似失效（持有者 ${holderId ?? '未知'}，超 '
        '${config.lockStaleThreshold.inSeconds}s——按设计不自动回收，'
        '确认旧发布进程已停止后人工清理该锁，再重试发布）',
        details: {
          'lock': lockPath,
          'holder': holderId,
          'holderTxId': holderClaim?['txId'],
          'createdAt': createdAt,
        },
      );
    }
    throw WebDavPublishException(
      WebDavPublishFailureKind.lockConflict,
      holderClaim == null
          ? '发布锁被其他设备/实例持有，且无法读取持有者信息'
                '（COPY 竞争失败 status=$copyStatus）'
          : holderId == deviceId
          ? '发布锁被本设备另一实例持有（同 deviceId）；若确认当前无其他'
                '实例在发布，请人工清理该锁后重试'
          : '发布锁被其他设备/实例持有（COPY 竞争失败 status=$copyStatus）',
      details: {
        'lock': lockPath,
        'holder': holderClaim?['holder'],
        'holderTxId': holderClaim?['txId'],
        'createdAt': holderClaim?['createdAt'],
      },
    );
  }

  /// [my新增 20261206] 抢锁失败后的清理：删除自己的暂存声明（失败忽略）、
  /// 移除本次登记记录。在途集合由 publishFile 的 finally 统一移除。
  Future<void> _cleanupAbortedAcquisition(
    String lockPath,
    String txId,
    String stagingPath,
    WebDavLockRegistry registry,
    WebDavPublishOps ops,
  ) async {
    try {
      await ops.delete(stagingPath);
    } catch (_) {}
    try {
      await registry.remove(lockPath, txId);
    } catch (_) {}
  }

  /// [my新增 20261206] 启动清理：对本机登记的遗留锁逐个核对锁内 txId 后
  /// 处理（200 且一致 → 删锁删记录；200 不一致 → 锁是别人的不碰、删记录；
  /// 404 → 删记录；其他状态/读抛异常 → 保留记录下次再试）。
  /// 调用方须在发布串行队列内（此刻无本进程在途发布）；登记为空时零请求。
  /// 本函数不向外抛（清理失败不影响初始化）。
  Future<void> cleanupRegisteredLocks(
    WebDavPublishOps ops,
    WebDavLockRegistry registry,
  ) async {
    List<WebDavLockRecord> records;
    try {
      records = await registry.load();
    } catch (e) {
      KazumiLogger().w('WebDavPublish: 启动清理读登记表失败，跳过', error: e);
      return;
    }
    for (final record in records) {
      WebDavGetResult read;
      try {
        read = await ops.getBytes(record.lockPath);
      } catch (_) {
        continue; // 保留记录，下次再试
      }
      if (read.statusCode == 200) {
        final claim = _parseLockClaimBytes(read.bytes);
        final holderTxId = claim?['txId']?.toString();
        if (claim != null && holderTxId == record.txId) {
          try {
            await ops.delete(record.lockPath);
            await registry.remove(record.lockPath, record.txId);
          } catch (_) {
            // 删除/移除失败 → 保留记录下次再试
          }
        } else if (claim != null) {
          // 锁是别人的（txId 对不上）→ 不碰，记录已无意义，移除。
          try {
            await registry.remove(record.lockPath, record.txId);
          } catch (_) {}
        }
        // 200 但内容不可解析 → 保守保留记录，下次再试。
      } else if (read.statusCode == 404) {
        try {
          await registry.remove(record.lockPath, record.txId);
        } catch (_) {}
      }
      // 其他状态码 → 保留记录，下次再试。
    }
  }

  Future<void> _writeLockClaim(
    String stagingPath,
    String deviceId,
    String txId,
    String destinationPath,
    Directory scratchDirectory,
    WebDavPublishOps ops,
  ) async {
    final scratch = await scratchDirectory.createTemp('claim-');
    final claimFile = File(
      '${scratch.path}${Platform.pathSeparator}claim.json',
    );
    await claimFile.writeAsString(
      jsonEncode(
        _lockClaim(
          holder: deviceId,
          txId: txId,
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          target: _nameOf(destinationPath),
        ),
      ),
      flush: true,
    );
    final status = await ops.putFromFile(claimFile.path, stagingPath);
    if (status != 201 && status != 204) {
      throw WebDavPublishException(
        WebDavPublishFailureKind.lockConflict,
        '锁声明写入失败 status=$status',
        details: {'claim': stagingPath},
      );
    }
    try {
      await scratch.delete(recursive: true);
    } catch (_) {}
  }

  Future<bool> _verifyLockIsOurs(
    String lockPath,
    String txId,
    WebDavPublishOps ops,
  ) async {
    final claim = await _readLockClaim(lockPath, ops);
    return claim != null && claim['txId'] == txId;
  }

  /// [my优化 20261206] 发布中途的锁归属校验：读失败/异常状态码时按
  /// [WebDavPublishConfig.verifyReadRetries] 重试，只有读到内容且 txId
  /// 不符才判"锁被抢"；重试耗尽仍无法确认 → 抛 lockConflict（带明确
  /// 文案），由调用方按现有语义中止发布。
  ///
  /// 原实现把一次读失败直接当成"锁被抢"：坚果云暂时性错误会误中止发布，
  /// 并因释放阶段同样读失败留下待清理的锁（2026-12-06 21:55 实测）。
  Future<bool> _verifyLockIsOursRetrying(
    WebDavPublishOps ops,
    WebDavPublishConfig config,
    String lockPath,
    String txId,
  ) async {
    for (var attempt = 0; attempt <= config.verifyReadRetries; attempt++) {
      WebDavGetResult read;
      try {
        read = await ops.getBytes(lockPath);
      } catch (_) {
        read = const WebDavGetResult(0, null);
      }
      if (read.statusCode == 200) {
        final claim = _parseLockClaimBytes(read.bytes);
        if (claim != null) return claim['txId']?.toString() == txId;
        // 200 但内容不可解析 → 无法确认，走重试。
      } else if (read.statusCode == 404) {
        return false; // 锁已不存在：明确非我方持有
      }
      if (attempt < config.verifyReadRetries) {
        final backoff =
            config.verifyReadBackoff[attempt.clamp(
              0,
              config.verifyReadBackoff.length - 1,
            )];
        await config.delay(backoff);
      }
    }
    throw WebDavPublishException(
      WebDavPublishFailureKind.lockConflict,
      '无法确认发布锁归属（连续读取失败，服务端错误或网络不稳），已中止发布',
      details: {'lock': lockPath, 'txId': txId},
    );
  }

  Future<Map<String, dynamic>?> _readLockClaim(
    String lockPath,
    WebDavPublishOps ops,
  ) async {
    final bytes = await _tryGetBytes(lockPath, ops);
    return _parseLockClaimBytes(bytes);
  }

  /// [my新增 20261206] 解析锁声明内容（不可解析 → null）。与状态码判断
  /// 分离：抢锁/释放/启动清理需要区分 404 与 503，直接用 ops.getBytes 的
  /// 状态码，不能走 _readLockClaim（它把所有非 200 压成 null）。
  Map<String, dynamic>? _parseLockClaimBytes(List<int>? bytes) {
    if (bytes == null) return null;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// 上传临时件并回读校验。上次中断残留的同设备临时件内容一致时直接复用
  /// （跳过上传）；不一致时清掉残留重传。返回 false = 回读校验失败。
  Future<bool> _uploadAndVerifyTemp({
    required String sourceFilePath,
    required String tempPath,
    required String tempPrefix,
    required Directory scratchDirectory,
    required WebDavPublishOps ops,
    List<String>? parentNames,
  }) async {
    final localBytes = await File(sourceFilePath).readAsBytes();
    // 中断恢复：检查本设备旧临时件残留。
    final parentPath = _parentOf(tempPath);
    // [my优化 20261206] 复用发布开始的目录列表；列表不可用时才现场 LIST。
    List<String>? names = parentNames;
    if (names == null) {
      try {
        names = await ops.listNames(parentPath);
      } catch (_) {}
    }
    final staleTemps = <String>[];
    for (final name in names ?? const <String>[]) {
      if (name.startsWith(_nameOf(tempPrefix)) &&
          (name.length > _nameOf(tempPrefix).length)) {
        staleTemps.add('$parentPath/$name');
      }
    }
    var stagingReused = false;
    for (final stale in staleTemps) {
      final staleBytes = await _tryGetBytes(stale, ops);
      if (staleBytes != null && _bytesEqual(staleBytes, localBytes)) {
        // 内容一致 → 复用旧临时件（可能已被 MOVE 改名失败场景遗留）。
        KazumiLogger().i('WebDavPublish: 复用一致的中断残留临时件 $stale');
        if (stale != tempPath) {
          // 旧 txId 的临时件 → MOVE 到本次 txId 的临时名（同目录，目标不存在）。
          final st = await ops.moveNoOverwrite(stale, tempPath);
          if (st == 201 || st == 204) {
            stagingReused = true;
          } else {
            try {
              await ops.delete(stale);
            } catch (_) {}
          }
        } else {
          stagingReused = true; // stale 本身就叫 tempPath
        }
      } else {
        try {
          await ops.delete(stale);
        } catch (_) {}
      }
    }

    // 若复用后 temp 已存在且一致则跳过上传。
    // [my优化 20261206] 有目录列表、列表中无本次临时件名、也没把残留件
    // MOVE 过来时，省掉这次 GET（常态 404，纯属多余）。
    final tempName = _nameOf(tempPath);
    final tempMayExist =
        names == null || names.contains(tempName) || stagingReused;
    if (tempMayExist) {
      final existing = await _tryGetBytes(tempPath, ops);
      if (existing != null && _bytesEqual(existing, localBytes)) {
        return true;
      }
      // 仅当临时件可能已存在（内容不同）时才需要先删再传。
      try {
        await ops.delete(tempPath);
      } catch (_) {}
    }
    final status = await ops.putFromFile(sourceFilePath, tempPath);
    if (status != 201 && status != 204) {
      KazumiLogger().w('WebDavPublish: 临时件上传失败 status=$status');
      return false;
    }
    // 回读校验（大小 + MD5）。
    final readBack = await _tryGetBytes(tempPath, ops);
    return readBack != null && _bytesEqual(readBack, localBytes);
  }

  /// 从最新恢复点（跨设备全取、序号降序）重建目标。返回是否成功。
  Future<bool> _restoreNewestRecoveryPoint({
    required String destinationPath,
    required String parentPath,
    required WebDavPublishOps ops,
    List<String>? parentNames,
  }) async {
    final destName = _nameOf(destinationPath);
    final candidates = <_PrevCandidate>[];
    List<String>? names = parentNames;
    if (names == null) {
      try {
        names = await ops.listNames(parentPath);
      } catch (_) {}
    }
    for (final name in names ?? const <String>[]) {
      final parsed = _parsePrevName(name, destName);
      if (parsed != null) candidates.add(parsed);
    }
    if (candidates.isEmpty) return false;
    candidates.sort((a, b) {
      final bySeq = b.seq.compareTo(a.seq);
      return bySeq != 0 ? bySeq : a.device.compareTo(b.device);
    });
    for (final candidate in candidates) {
      final prevPath = '$parentPath/${candidate.name}';
      // COPY 不支持覆盖（坚果云 409）：目标存在（校验失败残留的坏内容）
      // 时先删再 COPY。目标此时已不可用（半截/损坏），删除安全——若后续
      // COPY 仍失败，temp+prev 保留可继续人工/下次恢复。
      try {
        await ops.delete(destinationPath);
      } catch (_) {}
      final status = await ops.copyNoOverwrite(prevPath, destinationPath);
      if (status == 201 || status == 204) {
        return true;
      }
    }
    return false;
  }

  Future<int> _nextRecoveryPointSeq(
    String prevPrefix,
    String parentPath,
    WebDavPublishOps ops, {
    List<String>? parentNames,
  }) async {
    var maxSeq = 0;
    final destName = _nameOf(prevPrefix);
    // prevPrefix 的文件名部分形如 "settings.json.prev.DEVICE."，
    // 匹配同名前缀的现有恢复点取最大序号 + 1（本设备前缀独立递增）。
    final namePrefix = destName;
    List<String>? names = parentNames;
    if (names == null) {
      try {
        names = await ops.listNames(parentPath);
      } catch (_) {}
    }
    for (final name in names ?? const <String>[]) {
      if (!name.startsWith(namePrefix)) continue;
      final tail = name.substring(namePrefix.length);
      final seq = int.tryParse(tail);
      if (seq != null && seq > maxSeq) maxSeq = seq;
    }
    return maxSeq + 1;
  }

  Future<void> _cleanupOwnArtifacts({
    required String destinationPath,
    required String parentPath,
    required String tempPrefix,
    required String prevPrefix,
    required String stagingPrefix,
    required String? tempPath,
    required String stagingPath,
    required String? newPrevPath,
    required List<String>? parentNames,
    required int keepPrev,
    required WebDavPublishOps ops,
  }) async {
    // [my优化 20261206] 复用发布开始时取的目录列表（原先清理阶段再 LIST
    // 一次）；本次发布新建的临时件/暂存声明/恢复点不在列表里，按已知名
    // 直接删。列表取不到时退回现场 LIST（失败则放弃清理）。
    List<String>? names = parentNames;
    if (names == null) {
      try {
        names = await ops.listNames(parentPath);
      } catch (_) {
        return;
      }
    }
    final tempNamePrefix = _nameOf(tempPrefix);
    final prevNamePrefix = _nameOf(prevPrefix);
    final stagingNamePrefix = _nameOf(stagingPrefix);
    final prevSeqs = <int, String>{};
    final knownOwn = <String>{stagingPath, ?tempPath};
    for (final name in names) {
      // 只清理本设备前缀的文件，不碰其他设备的。
      if (name.startsWith(tempNamePrefix) ||
          name.startsWith(stagingNamePrefix)) {
        knownOwn.add('$parentPath/$name');
        continue;
      }
      if (name.startsWith(prevNamePrefix)) {
        final seq = int.tryParse(name.substring(prevNamePrefix.length));
        if (seq != null) prevSeqs[seq] = name;
      }
    }
    if (newPrevPath != null) {
      final newName = _nameOf(newPrevPath);
      final newSeq = int.tryParse(newName.substring(prevNamePrefix.length));
      if (newSeq != null) prevSeqs[newSeq] = newName;
    }
    for (final path in knownOwn) {
      try {
        await ops.delete(path);
      } catch (_) {}
    }
    // 恢复点按序号降序保留最新 [keepPrev] 份，删第 N+1 份起。
    final sortedSeqs = prevSeqs.keys.toList()..sort((a, b) => b.compareTo(a));
    for (final seq in sortedSeqs.skip(keepPrev)) {
      try {
        await ops.delete('$parentPath/${prevSeqs[seq]}');
      } catch (_) {}
    }
  }

  Future<List<int>?> _tryGetBytes(
    String remotePath,
    WebDavPublishOps ops,
  ) async {
    final result = await ops.getBytes(remotePath);
    if (result.statusCode == 200) return result.bytes;
    return null;
  }
}

/// [my修复 F1 20261128] 读取端多级回退：
/// GET 目标 404/读取失败/内容解析失败
///   → 枚举 `$dest.prev.DEVICE.NNN`（多设备全取，按序号降序）
///   → 逐个尝试下载+解析（首个成功即用）
///   → 全部失败 → 返回 null（触发上层本地重发布自愈）。
class WebDavRemoteFileReader {
  const WebDavRemoteFileReader();

  /// [tryDecode] 收到目标/恢复点字节后尝试解码；返回 null 表示内容无效
  /// （半截文件/损坏），继续尝试下一个候选。
  Future<T?> readWithRecoveryFallback<T>({
    required String destinationPath,
    required WebDavPublishOps ops,
    required Future<T?> Function(List<int> bytes) tryDecode,
  }) async {
    // 1. 目标本体。
    final direct = await _tryRead(destinationPath, ops, tryDecode);
    if (direct != null) return direct;

    // 2. 恢复点回退。
    final parentPath = _parentOf(destinationPath);
    final destName = _nameOf(destinationPath);
    final candidates = <_PrevCandidate>[];
    try {
      for (final name in await ops.listNames(parentPath)) {
        final parsed = _parsePrevName(name, destName);
        if (parsed != null) candidates.add(parsed);
      }
    } catch (_) {}
    candidates.sort((a, b) {
      final bySeq = b.seq.compareTo(a.seq);
      return bySeq != 0 ? bySeq : a.device.compareTo(b.device);
    });
    for (final candidate in candidates) {
      final recovered = await _tryRead(
        '$parentPath/${candidate.name}',
        ops,
        tryDecode,
      );
      if (recovered != null) {
        KazumiLogger().w('WebDavPublish: 目标缺失/损坏，已从恢复点回退读取 ${candidate.name}');
        return recovered;
      }
    }
    return null;
  }

  Future<T?> _tryRead<T>(
    String remotePath,
    WebDavPublishOps ops,
    Future<T?> Function(List<int> bytes) tryDecode,
  ) async {
    try {
      final result = await ops.getBytes(remotePath);
      if (result.statusCode != 200 || result.bytes == null) return null;
      return await tryDecode(result.bytes!);
    } catch (_) {
      return null;
    }
  }
}

class _PrevCandidate {
  const _PrevCandidate(this.name, this.device, this.seq);
  final String name;
  final String device;
  final int seq;
}

/// 解析 `$destName.prev.DEVICE.NNN` 命名（设备名不含点）。
_PrevCandidate? _parsePrevName(String name, String destName) {
  final marker = '$destName.prev.';
  if (!name.startsWith(marker)) return null;
  final tail = name.substring(marker.length);
  final lastDot = tail.lastIndexOf('.');
  if (lastDot <= 0 || lastDot == tail.length - 1) return null;
  final device = tail.substring(0, lastDot);
  final seq = int.tryParse(tail.substring(lastDot + 1));
  if (device.isEmpty || device.contains('.') || seq == null) return null;
  return _PrevCandidate(name, device, seq);
}

String _parentOf(String path) {
  final normalized = path.endsWith('/') && path.length > 1
      ? path.substring(0, path.length - 1)
      : path;
  final index = normalized.lastIndexOf('/');
  return index <= 0 ? '/' : normalized.substring(0, index);
}

String _nameOf(String path) {
  final normalized = path.endsWith('/') && path.length > 1
      ? path.substring(0, path.length - 1)
      : path;
  final index = normalized.lastIndexOf('/');
  return index < 0 ? normalized : normalized.substring(index + 1);
}

String _formatSeq(int seq) => seq.toString().padLeft(3, '0');

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  final digestA = crypto.md5.convert(a).toString();
  final digestB = crypto.md5.convert(b).toString();
  return digestA == digestB;
}
