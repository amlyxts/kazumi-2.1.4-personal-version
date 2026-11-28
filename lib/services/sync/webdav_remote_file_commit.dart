import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:kazumi/services/logging/logger.dart';

/// [my修复 F1 20261128] WebDAV 发布安全序列（修 P0-2 发布窗口丢文件）。
///
/// 坚果云实测（探针汇总见 `项目分阶段修复实施计划_20261128.md` §〇）：
/// - PUT 覆盖已有文件中断会留下半截目标 → 绝不允许直写目标；
/// - COPY/MOVE 到已存在目标 = 409（Overwrite:T 也不行）→ 只能"目标不存在"场景；
/// - COPY 到不存在目标 = 原子 test-and-set → 可构建跨设备竞争锁；
/// - 无 ETag/If-Match 条件保护 → 用内容代际比对做事后冲突检测。
///
/// 发布序列（安全等级 A：竞争锁 + 版本化恢复点 + 代际比对 + 每步校验）：
///   0. 获取锁: PUT 声明 → COPY 声明到 `$dest.lock`（201=获锁 / 409=冲突
///      中止——超阈值疑似失效 lockStale / 活跃冲突 lockConflict，均不自动
///      删除既有锁，须人工确认旧发布进程停止后清理）
///   1. PUT 内容 → `$dest.cache.DEVICE.txId`（旧残留一致可复用）
///   2. GET 临时件回读校验（大小+MD5 == 本地）
///   3. 恢复点: COPY 目标 → `$dest.prev.DEVICE.NNN` → 回读校验
///   4. 代际比对: 再 GET 目标与恢复点内容比对（不一致=并发发布 → 放弃覆盖）
///   5. DELETE 目标
///   6. MOVE 临时件 → 目标（失败退避 15/30/60s ×3；仍败=保留 temp+prev 报告，
///      禁止 PUT 目标兜底）
///   7. GET 目标校验 == 本地（失败 → 校验锁仍归我后，COPY 最新恢复点重建旧版；
///      锁被抢时不触碰目标）
///   8. 释放锁（GET 校验 txId 后 DELETE；每关键阶段校验锁仍归我）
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
  })  : _now = now,
        _delay = delay,
        moveRetryBackoff =
            moveRetryBackoff ?? const [Duration(seconds: 15), Duration(seconds: 30), Duration(seconds: 60)];

  final String Function() newTxId;
  final DateTime Function()? _now;
  final Future<void> Function(Duration delay)? _delay;
  final Duration lockStaleThreshold;

  /// MOVE 失败退避序列（15/30/60s，探针实测坚果云限流下的安全节奏）。
  final List<Duration> moveRetryBackoff;

  /// 每设备保留的恢复点份数（发布成功且目标校验通过后清理第 3 份起）。
  final int recoveryPointsToKeep;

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
}) =>
    {
      'holder': holder,
      'txId': txId,
      'createdAt': createdAt,
      'target': target,
    };

class WebDavRemoteFileCommitter {
  const WebDavRemoteFileCommitter();

  /// 按安全序列把本地文件发布为远端目标（覆盖语义）。
  ///
  /// [deviceId] 为调用方解析出的每设备稳定标识（8 位 hex，不含点）；
  /// [scratchDirectory] 用于回读校验的临时落盘（调用方负责创建与清理）。
  Future<void> publishFile({
    required String sourceFilePath,
    required String destinationPath,
    required WebDavPublishOps ops,
    required Directory scratchDirectory,
    required String deviceId,
    required WebDavPublishConfig config,
  }) async {
    final txId = config.newTxId();
    final parentPath = _parentOf(destinationPath);
    final lockPath = '$destinationPath.lock';
    final stagingPath = '$destinationPath.lock.staging.$deviceId.$txId';
    final tempPrefix = '$destinationPath.cache.$deviceId.';
    final prevPrefix = '$destinationPath.prev.$deviceId.';
    final tempPath = '$tempPrefix$txId';

    // ---- 0. 获取锁（COPY 竞争 test-and-set）----
    await _writeLockClaim(
        stagingPath, deviceId, txId, destinationPath, scratchDirectory, ops);
    final copyStatus = await ops.copyNoOverwrite(stagingPath, lockPath);
    if (copyStatus != 201 && copyStatus != 204) {
      // [my修复 F1b 20261128] 锁冲突统一安全语义（审查修正）：删除
      // isOwnStale 自动删锁重竞争分支。同设备多实例共享同一持久化
      // deviceId——另一活实例正持锁时自动删锁 = 双获竞争；发布阻塞超
      // 阈值后恢复的旧进程所依赖的锁也会被新进程拆除（其阶段校验失去
      // 协调依据）。现统一，对任意持有者：
      // - 超阈值 → lockStale 疑似失效，不自动删除；必须确认旧发布进程
      //   已停止后人工/受控清理，再重走发布；
      // - 未超阈值 → lockConflict 活跃冲突（含同设备另一实例情形）。
      // 两种情况都保留 claim 证据（staging 不删）并中止发布。
      final holder = await _readLockClaim(lockPath, ops);
      final holderId = holder?['holder']?.toString();
      final createdAt = (holder?['createdAt'] as num?)?.toInt();
      final isStale = createdAt != null &&
          DateTime.now()
              .isAfter(DateTime.fromMillisecondsSinceEpoch(createdAt * 1000)
                  .add(config.lockStaleThreshold));
      if (isStale) {
        throw WebDavPublishException(
          WebDavPublishFailureKind.lockStale,
          '发布锁疑似失效（持有者 ${holderId ?? '未知'}，超 '
          '${config.lockStaleThreshold.inSeconds}s——按设计不自动回收，'
          '确认旧发布进程已停止后人工清理该锁，再重试发布）',
          details: {
            'lock': lockPath,
            'holder': holderId,
            'holderTxId': holder?['txId'],
            'createdAt': createdAt,
            'myClaim': stagingPath,
          },
        );
      }
      // 保留 claim 证据（staging 不删），报告锁冲突。
      throw WebDavPublishException(
        WebDavPublishFailureKind.lockConflict,
        holderId == deviceId
            ? '发布锁被本设备另一实例持有（同 deviceId）；若确认当前无其他'
                '实例在发布，请人工清理该锁后重试'
            : '发布锁被其他设备/实例持有（COPY 竞争失败 status=$copyStatus）',
        details: {
          'lock': lockPath,
          'holder': holder?['holder'],
          'holderTxId': holder?['txId'],
          'createdAt': holder?['createdAt'],
          'myClaim': stagingPath,
        },
      );
    }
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
      // 释放前确认锁仍归我，防止误删他人锁。
      if (await _verifyLockIsOurs(lockPath, txId, ops)) {
        try {
          await ops.delete(lockPath);
        } catch (_) {}
      }
    }

    try {
      // 中断恢复：上一次进程在"删除目标后"中断 → 目标缺失但 temp+prev 完整。
      await _restoreTargetFromRecoveryIfNeeded(
        destinationPath: destinationPath,
        parentPath: parentPath,
        ops: ops,
      );

      // ---- 1+2. 临时件上传 + 回读校验（旧残留一致可复用）----
      final uploaded = await _uploadAndVerifyTemp(
        sourceFilePath: sourceFilePath,
        tempPath: tempPath,
        tempPrefix: tempPrefix,
        scratchDirectory: scratchDirectory,
        ops: ops,
      );
      if (!uploaded) {
        throw const WebDavPublishException(
          WebDavPublishFailureKind.tempVerifyFailed,
          '临时件回读校验失败（中断残留或上传不完整）',
        );
      }

      // ---- 3+4. 恢复点 + 内容代际比对 ----
      final destBytes = await _tryGetBytes(destinationPath, ops);
      if (destBytes != null) {
        final prevSeq = await _nextRecoveryPointSeq(prevPrefix, parentPath, ops);
        final prevPath = '$prevPrefix${_formatSeq(prevSeq)}';
        final copyPrevStatus = await ops.copyNoOverwrite(destinationPath, prevPath);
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
        if (!await _verifyLockIsOurs(lockPath, txId, ops)) {
          throw const WebDavPublishException(
            WebDavPublishFailureKind.lockConflict,
            '恢复点创建后发现锁被抢，中止发布',
          );
        }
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

      if (!await _verifyLockIsOurs(lockPath, txId, ops)) {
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
        final moveStatus =
            await ops.moveNoOverwrite(tempPath, destinationPath);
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
        if (!await _verifyLockIsOurs(lockPath, txId, ops)) {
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
        final lockStillOurs = await _verifyLockIsOurs(lockPath, txId, ops);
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
        keepPrev: config.recoveryPointsToKeep,
        ops: ops,
      );
    } finally {
      await releaseLock();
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
    final claimFile = File('${scratch.path}${Platform.pathSeparator}claim.json');
    await claimFile.writeAsString(
      jsonEncode(_lockClaim(
        holder: deviceId,
        txId: txId,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        target: _nameOf(destinationPath),
      )),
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

  Future<Map<String, dynamic>?> _readLockClaim(
    String lockPath,
    WebDavPublishOps ops,
  ) async {
    final bytes = await _tryGetBytes(lockPath, ops);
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
  }) async {
    final localBytes = await File(sourceFilePath).readAsBytes();
    // 中断恢复：检查本设备旧临时件残留。
    final parentPath = _parentOf(tempPath);
    final staleTemps = <String>[];
    try {
      for (final name in await ops.listNames(parentPath)) {
        if (name.startsWith(_nameOf(tempPrefix)) &&
            (name.length > _nameOf(tempPrefix).length)) {
          staleTemps.add('$parentPath/$name');
        }
      }
    } catch (_) {}
    for (final stale in staleTemps) {
      final staleBytes = await _tryGetBytes(stale, ops);
      if (staleBytes != null && _bytesEqual(staleBytes, localBytes)) {
        // 内容一致 → 复用旧临时件（可能已被 MOVE 改名失败场景遗留）。
        KazumiLogger().i('WebDavPublish: 复用一致的中断残留临时件 $stale');
        if (stale != tempPath) {
          // 旧 txId 的临时件 → MOVE 到本次 txId 的临时名（同目录，目标不存在）。
          final st = await ops.moveNoOverwrite(stale, tempPath);
          if (st != 201 && st != 204) {
            try {
              await ops.delete(stale);
            } catch (_) {}
          }
        }
      } else {
        try {
          await ops.delete(stale);
        } catch (_) {}
      }
    }

    // 若复用后 temp 已存在且一致则跳过上传。
    final existing = await _tryGetBytes(tempPath, ops);
    if (existing != null && _bytesEqual(existing, localBytes)) {
      return true;
    }
    try {
      await ops.delete(tempPath);
    } catch (_) {}
    final status = await ops.putFromFile(sourceFilePath, tempPath);
    if (status != 201 && status != 204) {
      KazumiLogger().w('WebDavPublish: 临时件上传失败 status=$status');
      return false;
    }
    // 回读校验（大小 + MD5）。
    final readBack = await _tryGetBytes(tempPath, ops);
    return readBack != null && _bytesEqual(readBack, localBytes);
  }

  /// 中断恢复：目标缺失但存在恢复点 → 先 COPY 最新恢复点重建旧版。
  Future<void> _restoreTargetFromRecoveryIfNeeded({
    required String destinationPath,
    required String parentPath,
    required WebDavPublishOps ops,
  }) async {
    final existing = await _tryGetBytes(destinationPath, ops);
    if (existing != null) return;
    final restored = await _restoreNewestRecoveryPoint(
      destinationPath: destinationPath,
      parentPath: parentPath,
      ops: ops,
    );
    if (restored) {
      KazumiLogger().i(
          'WebDavPublish: 检测到目标缺失（上次发布中断），已从恢复点重建旧版');
    }
  }

  /// 从最新恢复点（跨设备全取、序号降序）重建目标。返回是否成功。
  Future<bool> _restoreNewestRecoveryPoint({
    required String destinationPath,
    required String parentPath,
    required WebDavPublishOps ops,
  }) async {
    final destName = _nameOf(destinationPath);
    final candidates = <_PrevCandidate>[];
    try {
      for (final name in await ops.listNames(parentPath)) {
        final parsed = _parsePrevName(name, destName);
        if (parsed != null) candidates.add(parsed);
      }
    } catch (_) {}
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
    WebDavPublishOps ops,
  ) async {
    var maxSeq = 0;
    final destName = _nameOf(prevPrefix);
    // prevPrefix 的文件名部分形如 "settings.json.prev.DEVICE."，
    // 匹配同名前缀的现有恢复点取最大序号 + 1（本设备前缀独立递增）。
    final namePrefix = destName;
    try {
      for (final name in await ops.listNames(parentPath)) {
        if (!name.startsWith(namePrefix)) continue;
        final tail = name.substring(namePrefix.length);
        final seq = int.tryParse(tail);
        if (seq != null && seq > maxSeq) maxSeq = seq;
      }
    } catch (_) {}
    return maxSeq + 1;
  }

  Future<void> _cleanupOwnArtifacts({
    required String destinationPath,
    required String parentPath,
    required String tempPrefix,
    required String prevPrefix,
    required String stagingPrefix,
    required int keepPrev,
    required WebDavPublishOps ops,
  }) async {
    List<String> names;
    try {
      names = await ops.listNames(parentPath);
    } catch (_) {
      return;
    }
    final tempNamePrefix = _nameOf(tempPrefix);
    final prevNamePrefix = _nameOf(prevPrefix);
    final stagingNamePrefix = _nameOf(stagingPrefix);
    final prevSeqs = <int, String>{};
    for (final name in names) {
      // 只清理本设备前缀的文件，不碰其他设备的。
      if (name.startsWith(tempNamePrefix) ||
          name.startsWith(stagingNamePrefix)) {
        try {
          await ops.delete('$parentPath/$name');
        } catch (_) {}
        continue;
      }
      if (name.startsWith(prevNamePrefix)) {
        final seq = int.tryParse(name.substring(prevNamePrefix.length));
        if (seq != null) prevSeqs[seq] = name;
      }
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
        KazumiLogger().w(
          'WebDavPublish: 目标缺失/损坏，已从恢复点回退读取 ${candidate.name}',
        );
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
  final normalized =
      path.endsWith('/') && path.length > 1 ? path.substring(0, path.length - 1) : path;
  final index = normalized.lastIndexOf('/');
  return index <= 0 ? '/' : normalized.substring(0, index);
}

String _nameOf(String path) {
  final normalized =
      path.endsWith('/') && path.length > 1 ? path.substring(0, path.length - 1) : path;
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
