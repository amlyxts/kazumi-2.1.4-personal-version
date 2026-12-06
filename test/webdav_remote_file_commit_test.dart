import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/sync/webdav_lock_registry.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:logger/logger.dart';

/// [my新增 20261206] GET 注入计划：从第 [fromRead] 次读取（计数含未注入
/// 的读取）开始按 [queue] 依次返回/抛出；队列耗尽后走正常语义。
class _GetPlan {
  _GetPlan(this.fromRead, this.queue);
  final int fromRead;
  final List<Object> queue; // WebDavGetResult | Exception
}

/// [my修复 F1 20261128] 发布安全序列单测：内存模拟坚果云语义
/// （PUT 覆盖=204 / COPY·MOVE 目标已存在=409 / COPY 新建=201 / DELETE=204）。
class _FakeOps implements WebDavPublishOps {
  _FakeOps();

  /// path → 内容
  final Map<String, List<int>> files = {};

  /// 失败注入：返回状态码覆盖（默认 null 走正常语义）
  int Function(String source, String destination)? copyHook;
  int Function(String source, String destination)? moveHook;
  int Function(String path)? putHook;

  /// GET 钩子（可在返回前模拟并发发布：篡改目标内容）
  void Function(String path)? getHook;

  /// [my新增 20261206] 按路径的 GET 注入（模拟 503/网络故障等既有用例
  /// 覆盖不了的响应）
  final Map<String, _GetPlan> getPlans = {};

  /// [my新增 20261206] 按路径的 GET 次数（释放/启动清理的读取计数断言用）
  final Map<String, int> getReadCounts = {};

  /// [my新增 20261206] DELETE 钩子：返回 true = 让该次删除抛异常
  bool Function(String path)? deleteHook;

  /// [my新增 20261206] DELETE 调用记录（零请求类断言用）
  final List<String> deleteCalls = [];

  final List<String> putCalls = [];

  /// [my优化 20261206] 所有远端请求计数（PUT/GET/COPY/MOVE/DELETE/LIST），
  /// 用于断言"一次发布用了多少个请求"（坚果云按请求数限流）。
  int requests = 0;

  bool _exists(String path) => files.containsKey(path);

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    requests++;
    putCalls.add(remotePath);
    if (putHook != null) {
      final overridden = putHook!(remotePath);
      if (overridden != 0) return overridden;
    }
    files[remotePath] = await File(localFilePath).readAsBytes();
    return _exists(remotePath) ? 204 : 201;
  }

  @override
  Future<WebDavGetResult> getBytes(String remotePath) async {
    requests++;
    final readNo = (getReadCounts[remotePath] ?? 0) + 1;
    getReadCounts[remotePath] = readNo;
    final plan = getPlans[remotePath];
    if (plan != null && readNo >= plan.fromRead && plan.queue.isNotEmpty) {
      final item = plan.queue.removeAt(0);
      if (item is Exception) throw item;
      return item as WebDavGetResult;
    }
    getHook?.call(remotePath);
    final content = files[remotePath];
    if (content == null) return const WebDavGetResult(404, null);
    return WebDavGetResult(200, List<int>.of(content));
  }

  @override
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath) async {
    requests++;
    if (copyHook != null) {
      final overridden = copyHook!(sourcePath, destinationPath);
      if (overridden != 0) return overridden;
    }
    if (_exists(destinationPath)) return 409;
    final source = files[sourcePath];
    if (source == null) return 404;
    files[destinationPath] = List<int>.of(source);
    return 201;
  }

  @override
  Future<int> moveNoOverwrite(String sourcePath, String destinationPath) async {
    requests++;
    if (moveHook != null) {
      final overridden = moveHook!(sourcePath, destinationPath);
      if (overridden != 0) return overridden;
    }
    if (_exists(destinationPath)) return 409;
    final source = files[sourcePath];
    if (source == null) return 404;
    files.remove(sourcePath);
    files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> delete(String remotePath) async {
    requests++;
    deleteCalls.add(remotePath);
    if (deleteHook?.call(remotePath) ?? false) {
      throw Exception('DELETE failed (injected): $remotePath');
    }
    files.remove(remotePath);
    return 204;
  }

  @override
  Future<List<String>> listNames(String parentPath) async {
    requests++;
    final prefix = parentPath.endsWith('/') ? parentPath : '$parentPath/';
    return files.keys
        .where(
          (path) =>
              path.startsWith(prefix) &&
              !path.substring(prefix.length).contains('/'),
        )
        .map((path) => path.substring(prefix.length))
        .toList();
  }
}

/// [my新增 20261206] 内存登记表（断言用）。
class _MemoryRegistry implements WebDavLockRegistry {
  final List<WebDavLockRecord> records = [];

  @override
  Future<List<WebDavLockRecord>> load() async => List.of(records);

  @override
  Future<void> add(WebDavLockRecord record) async {
    records.add(record);
  }

  @override
  Future<void> remove(String lockPath, String txId) async {
    records.removeWhere(
      (record) => record.lockPath == lockPath && record.txId == txId,
    );
  }
}

void main() {
  setUpAll(() {
    Logger.level = Level.off;
  });

  late Directory scratch;
  late File sourceFile;
  late _FakeOps ops;
  const deviceId = 'devA1234';
  const destPath = '/kazumiSync/settings.json';
  const lockPath = '/kazumiSync/settings.json.lock';

  WebDavPublishConfig config({List<Duration>? backoff}) => WebDavPublishConfig(
    newTxId: () => Random.secure().nextInt(0x7fffffff).toRadixString(36),
    delay: (_) async {},
    moveRetryBackoff: backoff ?? const [Duration.zero],
    lockStaleThreshold: const Duration(seconds: 120),
  );

  /// [my新增 20261206] 构造锁声明内容（抢锁/释放/启动清理用例的预置锁）。
  List<int> claimBytes({
    required String holder,
    required String txId,
    int? createdAt,
  }) => utf8.encode(
    jsonEncode({
      'holder': holder,
      'txId': txId,
      'createdAt': createdAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'target': 'settings.json',
    }),
  );

  Future<void> publish({
    String content = 'v2',
    WebDavLockRegistry? registry,
  }) async {
    await sourceFile.writeAsString(content, flush: true);
    await const WebDavRemoteFileCommitter().publishFile(
      sourceFilePath: sourceFile.path,
      destinationPath: destPath,
      ops: ops,
      scratchDirectory: scratch,
      deviceId: deviceId,
      config: config(),
      lockRegistry: registry,
    );
  }

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('kazumi_publish_test_');
    sourceFile = File('${scratch.path}${Platform.pathSeparator}source.json');
    ops = _FakeOps();
  });

  tearDown(() async {
    await scratch.delete(recursive: true);
  });

  test('首次发布（目标不存在）：无恢复点，目标正确，锁已释放', () async {
    await publish(content: 'v1');
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v1'));
    expect(ops.files.containsKey('/kazumiSync/settings.json.lock'), isFalse);
    expect(ops.files.keys.where((p) => p.contains('.prev.')), isEmpty);
  });

  test('第二次发布：建立恢复点 001，目标切换', () async {
    await publish(content: 'v1');
    await publish(content: 'v2');
    expect(
      ops.files['/kazumiSync/settings.json.prev.$deviceId.001'],
      utf8.encode('v1'),
    );
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v2'));
  });

  test('恢复点保留最新 2 份：第 4 次发布后清理第 1 份', () async {
    await publish(content: 'v1');
    await publish(content: 'v2'); // prev.001 = v1
    await publish(content: 'v3'); // prev.002 = v2
    await publish(content: 'v4'); // prev.003 = v3 → 001 被清理
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v4'));
    final prevs =
        ops.files.keys
            .where((p) => p.startsWith('/kazumiSync/settings.json.prev.'))
            .toList()
          ..sort();
    expect(prevs, [
      '/kazumiSync/settings.json.prev.$deviceId.002',
      '/kazumiSync/settings.json.prev.$deviceId.003',
    ]);
  });

  test('代际比对：恢复点建立后目标被并发篡改 → 放弃覆盖，目标完好', () async {
    await publish(content: 'v1');
    final lockPath = '/kazumiSync/settings.json.lock';
    // 模拟并发设备：发布序列对目标共 2 次 GET（存在性+内容合并为一次，
    // 第 2 次为代际比对）。在第 2 次（代际比对）前改写目标 = 并发方抢先
    // 发布。[my优化 20261206] 原为 3 次（存在性/内容/代际各一次）。
    var destGets = 0;
    ops.getHook = (path) {
      if (path == '/kazumiSync/settings.json') {
        destGets++;
        if (destGets == 2) {
          ops.files['/kazumiSync/settings.json'] = utf8.encode('rival');
        }
      }
    };
    await expectLater(
      publish(content: 'v2'),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.generationConflict,
        ),
      ),
    );
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('rival'));
    expect(ops.files.containsKey(lockPath), isFalse, reason: '锁应已释放');
  });

  // [my修改 20261206] 断言有意反转：抢锁失败现在删除自己的暂存声明
  // （原"保留 claim 证据"——证据价值由锁文件内容与登记表取代）。
  test('锁冲突：他设备持锁 → 中止且删除自己的暂存声明', () async {
    final registry = _MemoryRegistry();
    final rivalClaim = claimBytes(holder: 'rival9999', txId: 't1');
    ops.files[lockPath] = rivalClaim;
    await expectLater(
      publish(registry: registry),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.lockConflict,
        ),
      ),
    );
    // 他人锁原样不动
    expect(ops.files[lockPath], rivalClaim);
    // 没有上传临时件
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
    // 目标未动
    expect(ops.files[destPath], isNull);
    // 抢锁失败即删除自己的暂存声明（staging 不在）
    expect(
      ops.files.keys.any(
        (p) =>
            p.startsWith('/kazumiSync/settings.json.lock.staging.$deviceId.'),
      ),
      isFalse,
    );
    // 登记表为空（抢锁失败即移除本次记录）
    expect(registry.records, isEmpty);
  });

  test('异设备过期锁：lockStale，不自动回收', () async {
    ops.files['/kazumiSync/settings.json.lock'] = utf8.encode(
      jsonEncode({
        'holder': 'rival9999',
        'txId': 't1',
        'createdAt':
            (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000) - 600,
        'target': 'settings.json',
      }),
    );
    await expectLater(
      publish(),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.lockStale,
        ),
      ),
    );
    // 未回收他人锁
    expect(ops.files['/kazumiSync/settings.json.lock'], isNotNull);
  });

  test('[F1b] 本设备过期锁（长时间阻塞/崩溃遗留）：统一标记疑似失效，'
      '不自动删除——阻塞旧进程恢复后其锁仍完好', () async {
    const oldTxId = 'blocked-old-tx';
    final oldClaim = utf8.encode(
      jsonEncode({
        'holder': deviceId,
        'txId': oldTxId,
        'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600,
        'target': 'settings.json',
      }),
    );
    ops.files['/kazumiSync/settings.json.lock'] = oldClaim;

    await expectLater(
      publish(content: 'v1'),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.lockStale,
        ),
      ),
    );
    // 锁未被自动删除（旧 txId 原样保留 = 阻塞旧进程恢复后阶段校验仍通过）
    expect(ops.files['/kazumiSync/settings.json.lock'], oldClaim);
    // 未继续发布（无临时件上传）
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
  });

  test('[F1b] 同设备多实例竞争：本设备新鲜锁视为活跃冲突（lockConflict），'
      '不删除', () async {
    final rivalClaim = utf8.encode(
      jsonEncode({
        'holder': deviceId, // 同 deviceId = 本机另一实例
        'txId': 'other-instance-tx',
        'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'target': 'settings.json',
      }),
    );
    ops.files['/kazumiSync/settings.json.lock'] = rivalClaim;

    await expectLater(
      publish(content: 'v1'),
      throwsA(
        isA<WebDavPublishException>()
            .having(
              (e) => e.kind,
              'kind',
              WebDavPublishFailureKind.lockConflict,
            )
            .having((e) => e.message, 'message', contains('另一实例')),
      ),
    );
    expect(ops.files['/kazumiSync/settings.json.lock'], rivalClaim);
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
  });

  test('[F1b] 锁恢复：人工确认旧进程停止并受控清理锁后，发布成功', () async {
    // 1. 预置本设备过期锁 → 发布被拒（lockStale），锁不被自动删除
    final oldClaim = utf8.encode(
      jsonEncode({
        'holder': deviceId,
        'txId': 'blocked-old-tx',
        'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600,
        'target': 'settings.json',
      }),
    );
    ops.files['/kazumiSync/settings.json.lock'] = oldClaim;
    await expectLater(
      publish(content: 'v1'),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.lockStale,
        ),
      ),
    );
    expect(ops.files['/kazumiSync/settings.json.lock'], oldClaim);
    // 2. 模拟"确认旧进程已停止后"的人工/受控清理（非发布流程自动行为）
    await ops.delete('/kazumiSync/settings.json.lock');
    // 3. 重走发布 → 成功，完成后锁释放
    await publish(content: 'v1');
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v1'));
    expect(ops.files.containsKey('/kazumiSync/settings.json.lock'), isFalse);
  });

  test('[F1b] 锁回读校验失败（获锁后被第三方覆盖）：不删除他人锁，'
      '不继续发布', () async {
    final rivalClaim = utf8.encode(
      jsonEncode({
        'holder': 'rival9999',
        'txId': 'rival-tx',
        'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'target': 'settings.json',
      }),
    );
    var lockCopied = false;
    ops.copyHook = (source, destination) {
      if (destination == '/kazumiSync/settings.json.lock') {
        lockCopied = true;
      }
      return 0; // 我方 COPY 正常成功
    };
    ops.getHook = (path) {
      if (lockCopied && path == '/kazumiSync/settings.json.lock') {
        ops.files['/kazumiSync/settings.json.lock'] = rivalClaim;
      }
    };
    await expectLater(
      publish(content: 'v1'),
      throwsA(
        isA<WebDavPublishException>()
            .having(
              (e) => e.kind,
              'kind',
              WebDavPublishFailureKind.lockConflict,
            )
            .having((e) => e.message, 'message', contains('锁回读校验失败')),
      ),
    );
    // 他人锁原样保留（txId 不符 → 绝不 DELETE）
    expect(ops.files['/kazumiSync/settings.json.lock'], rivalClaim);
    // 未继续发布（无临时件上传）
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
  });

  test('中断恢复：目标缺失但有恢复点 → 先重建旧版再完成新发布', () async {
    // 模拟上次发布在 DELETE 后中断：恢复点 v1 留存、目标缺失、temp 残留。
    ops.files['/kazumiSync/settings.json.prev.$deviceId.001'] = utf8.encode(
      'v1',
    );
    ops.files['/kazumiSync/settings.json.cache.$deviceId.staleTx'] = utf8
        .encode('half-written-body-not-matching');
    await publish(content: 'v2');
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v2'));
    // 旧 temp（内容不符）应被清理
    expect(
      ops.files.keys.any(
        (p) => p.startsWith('/kazumiSync/settings.json.cache.$deviceId.'),
      ),
      isFalse,
    );
  });

  test('中断恢复：同内容残留临时件复用（不重复上传）', () async {
    await publish(content: 'v1');
    // 预置一个内容一致的历史 temp（模拟上传后中断、目标未切换）。
    ops.files['/kazumiSync/settings.json.cache.$deviceId.oldTx'] = utf8.encode(
      'v2',
    );
    final putsBefore = ops.putCalls.length;
    await publish(content: 'v2');
    // 复用 = 不应出现对该残留路径之外的新临时 PUT（claim PUT 仍会发生）。
    final tempPuts = ops.putCalls
        .skip(putsBefore)
        .where((p) => p.startsWith('/kazumiSync/settings.json.cache.'))
        .length;
    expect(tempPuts, 0, reason: '内容一致的残留临时件应复用而非重传');
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v2'));
  });

  test('MOVE 重试耗尽：moveFailed，temp+prev 保留（禁止 PUT 兜底）', () async {
    await publish(content: 'v1');
    // 目标删除后 MOVE 一直失败（模拟服务端持续 409/异常）。
    ops.moveHook = (source, destination) {
      if (destination == '/kazumiSync/settings.json' &&
          source.contains('.cache.')) {
        return 409;
      }
      return 0;
    };
    await expectLater(
      publish(content: 'v2'),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.moveFailed,
        ),
      ),
    );
    // temp 保留可恢复
    expect(
      ops.files.keys.any(
        (p) => p.startsWith('/kazumiSync/settings.json.cache.$deviceId.'),
      ),
      isTrue,
    );
    // 恢复点保留
    expect(
      ops.files.keys.any(
        (p) => p.startsWith('/kazumiSync/settings.json.prev.'),
      ),
      isTrue,
    );
    // 禁止 PUT 目标兜底
    expect(ops.putCalls.any((p) => p == '/kazumiSync/settings.json'), isFalse);
  });

  test('目标校验失败：从最新恢复点重建旧版', () async {
    await publish(content: 'v1');
    // 校验阶段 GET 目标返回篡改内容（模拟半截/异常），恢复点仍可回退。
    var verifyGet = false;
    ops.getHook = (path) {
      if (path == '/kazumiSync/settings.json' && verifyGet) {
        ops.files['/kazumiSync/settings.json'] = utf8.encode('corrupted');
      }
    };
    ops.moveHook = (source, destination) {
      if (destination == '/kazumiSync/settings.json' &&
          source.contains('.cache.')) {
        verifyGet = true; // MOVE 成功后进入校验阶段
      }
      return 0;
    };
    await expectLater(
      publish(content: 'v2'),
      throwsA(
        isA<WebDavPublishException>().having(
          (e) => e.kind,
          'kind',
          WebDavPublishFailureKind.verifyFailedRestored,
        ),
      ),
    );
    // 旧版已重建
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v1'));
  });

  test('[F1b] 校验失败阶段锁已被抢：不触碰目标（不执行恢复 DELETE/COPY）', () async {
    await publish(content: 'v1');
    // MOVE 成功后：锁被第三方覆盖 + 目标校验读到异常内容。
    var verifyGet = false;
    final rivalClaim = utf8.encode(
      jsonEncode({
        'holder': 'rival9999',
        'txId': 'rival-tx',
        'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'target': 'settings.json',
      }),
    );
    ops.getHook = (path) {
      if (path == '/kazumiSync/settings.json' && verifyGet) {
        ops.files['/kazumiSync/settings.json'] = utf8.encode('corrupted');
      }
    };
    ops.moveHook = (source, destination) {
      if (destination == '/kazumiSync/settings.json' &&
          source.contains('.cache.')) {
        verifyGet = true;
        // 模拟 MOVE 后、校验前锁被抢
        ops.files['/kazumiSync/settings.json.lock'] = rivalClaim;
      }
      return 0;
    };
    await expectLater(
      publish(content: 'v2'),
      throwsA(
        isA<WebDavPublishException>()
            .having(
              (e) => e.kind,
              'kind',
              WebDavPublishFailureKind.verifyFailedRestored,
            )
            .having((e) => e.message, 'message', contains('锁已非我方持有')),
      ),
    );
    // 未执行恢复（目标保持异常内容，未被改写为 v1）
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('corrupted'));
    // 他人锁未被删除
    expect(ops.files['/kazumiSync/settings.json.lock'], rivalClaim);
  });

  // [my新增 20261206] 锁泄漏自愈：登记表 + 释放重试 + 抢锁失败清理 +
  // 启动清理。全部内存替身，零外部请求。
  group('锁泄漏自愈（登记表）', () {
    /// 释放阶段开始的读锁基线：发布流程 DELETE 目标时刻的锁读取数。
    /// 释放阶段读取数 = 结束时总数 - 基线（不依赖对发布内部流程的硬编码）。
    var releaseBaselineAtDestDelete = 0;

    void armReleaseBaseline() {
      ops.deleteHook = (path) {
        if (path == destPath) {
          // 只在第一次 DELETE 目标时记录基线。
          ops.deleteHook = (path) => false;
          releaseBaselineAtDestDelete = ops.getReadCounts[lockPath] ?? 0;
        }
        return false;
      };
    }

    int releasePhaseReads() =>
        (ops.getReadCounts[lockPath] ?? 0) - releaseBaselineAtDestDelete;

    test('释放时读锁：前 2 次返回 503，第 3 次返回 200 → 删锁并清登记', () async {
      final registry = _MemoryRegistry();
      armReleaseBaseline();
      ops.getPlans[lockPath] = _GetPlan(3, [
        const WebDavGetResult(503, null),
        const WebDavGetResult(503, null),
        // 第 3 次注入耗尽 → 正常语义读到自己的锁（200）→ DELETE
      ]);
      await publish(content: 'v1', registry: registry);
      expect(ops.files[destPath], utf8.encode('v1'), reason: '发布正常返回');
      expect(ops.files.containsKey(lockPath), isFalse, reason: '锁已删');
      expect(registry.records, isEmpty, reason: '登记为空');
      expect(releasePhaseReads(), 3, reason: '释放阶段对锁共读 3 次');
    });

    test('释放时读锁每次都抛异常 → 不抛；锁仍在；登记保留', () async {
      final registry = _MemoryRegistry();
      armReleaseBaseline();
      ops.getPlans[lockPath] = _GetPlan(3, [
        Exception('net-1'),
        Exception('net-2'),
        Exception('net-3'),
        Exception('net-4'), // 1 次读取 + 3 次重试全失败
      ]);
      await publish(content: 'v1', registry: registry);
      expect(ops.files[destPath], utf8.encode('v1'));
      expect(ops.files.containsKey(lockPath), isTrue, reason: '锁仍在');
      expect(registry.records.length, 1, reason: '登记保留该 txId');
      expect(releasePhaseReads(), 4, reason: '共读 4 次（1+3 重试）');
    });

    test('释放时读锁返回 404 → 只读 1 次（不重试），登记为空', () async {
      final registry = _MemoryRegistry();
      armReleaseBaseline();
      ops.getPlans[lockPath] = _GetPlan(3, [const WebDavGetResult(404, null)]);
      await publish(content: 'v1', registry: registry);
      expect(registry.records, isEmpty);
      expect(releasePhaseReads(), 1, reason: '404 不重试');
    });

    test('释放时读到的锁内容是别人的 txId → 不删他人锁；登记为空', () async {
      final registry = _MemoryRegistry();
      final rivalClaim = claimBytes(holder: 'rival9999', txId: 'rival-tx');
      // DELETE 目标后（进入释放阶段前）锁被第三方覆盖。
      ops.deleteHook = (path) {
        if (path == destPath) {
          releaseBaselineAtDestDelete = ops.getReadCounts[lockPath] ?? 0;
          ops.files[lockPath] = rivalClaim;
        }
        return false;
      };
      await publish(content: 'v1', registry: registry);
      expect(ops.files[lockPath], rivalClaim, reason: '他人锁原样保留');
      expect(registry.records, isEmpty);
    });

    test('释放时读锁正常（是自己的）但 DELETE 抛异常 → 不抛；登记保留', () async {
      final registry = _MemoryRegistry();
      ops.deleteHook = (path) => path == lockPath;
      await publish(content: 'v1', registry: registry);
      expect(ops.files[destPath], utf8.encode('v1'), reason: '发布不受影响');
      expect(ops.files.containsKey(lockPath), isTrue, reason: '锁未删掉');
      expect(registry.records.length, 1, reason: '登记保留待下次清理');
    });

    test('启动清理·命中：登记 (L, R1)，云端锁 txId=R1 → 锁被删；登记为空', () async {
      final registry = _MemoryRegistry();
      await registry.add(
        const WebDavLockRecord(
          lockPath: lockPath,
          txId: 'R1',
          target: 'settings.json',
          createdAt: 0,
        ),
      );
      ops.files[lockPath] = claimBytes(holder: deviceId, txId: 'R1');
      await const WebDavRemoteFileCommitter().cleanupRegisteredLocks(
        ops,
        registry,
      );
      expect(ops.files.containsKey(lockPath), isFalse, reason: '锁被删');
      expect(registry.records, isEmpty, reason: '登记为空');
    });

    test('启动清理·不匹配：云端锁 txId=R2 → 锁不动；登记为空', () async {
      final registry = _MemoryRegistry();
      await registry.add(
        const WebDavLockRecord(
          lockPath: lockPath,
          txId: 'R1',
          target: 'settings.json',
          createdAt: 0,
        ),
      );
      final cloudClaim = claimBytes(holder: 'rival9999', txId: 'R2');
      ops.files[lockPath] = cloudClaim;
      await const WebDavRemoteFileCommitter().cleanupRegisteredLocks(
        ops,
        registry,
      );
      expect(ops.files[lockPath], cloudClaim, reason: '锁是别人的，不碰');
      expect(registry.records, isEmpty);
    });

    test('启动清理·锁不存在（404）→ 登记为空；零次 DELETE', () async {
      final registry = _MemoryRegistry();
      await registry.add(
        const WebDavLockRecord(
          lockPath: lockPath,
          txId: 'R1',
          target: 'settings.json',
          createdAt: 0,
        ),
      );
      await const WebDavRemoteFileCommitter().cleanupRegisteredLocks(
        ops,
        registry,
      );
      expect(registry.records, isEmpty);
      expect(ops.deleteCalls, isEmpty, reason: '锁已不在，不应发 DELETE');
    });

    test('启动清理·读锁抛异常 → 登记保留；锁不动；不抛', () async {
      final registry = _MemoryRegistry();
      await registry.add(
        const WebDavLockRecord(
          lockPath: lockPath,
          txId: 'R1',
          target: 'settings.json',
          createdAt: 0,
        ),
      );
      ops.files[lockPath] = claimBytes(holder: deviceId, txId: 'R1');
      ops.getPlans[lockPath] = _GetPlan(1, [Exception('net-down')]);
      await const WebDavRemoteFileCommitter().cleanupRegisteredLocks(
        ops,
        registry,
      );
      expect(registry.records.length, 1, reason: '保留记录下次再试');
      expect(ops.files.containsKey(lockPath), isTrue, reason: '锁不动');
    });

    test('发布遇遗留锁且命中登记（锁龄 10s，未超 120s 阈值）→ 自动清理后'
        '发布成功（无需等阈值；同时验证登记表的列表语义）', () async {
      final registry = _MemoryRegistry();
      const leakedTx = 'leakedTx01';
      final leakedClaim = claimBytes(
        holder: deviceId,
        txId: leakedTx,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 10,
      );
      ops.files[lockPath] = leakedClaim;
      // 遗留锁的旧记录（本次发布的新记录会在写前追加 → 列表语义）
      await registry.add(
        WebDavLockRecord(
          lockPath: lockPath,
          txId: leakedTx,
          target: 'settings.json',
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
        ),
      );
      await publish(content: 'v2', registry: registry);
      expect(ops.files[destPath], utf8.encode('v2'), reason: '发布成功');
      expect(ops.files.containsKey(lockPath), isFalse, reason: '锁已释放');
      expect(registry.records, isEmpty, reason: '遗留记录与本次记录都已移除');
    });

    test('发布遇未登记的同设备过期锁 → 仍抛 lockStale（F1b 语义不变）；'
        '锁不动；自己的 staging 已删；登记为空', () async {
      final registry = _MemoryRegistry();
      final staleClaim = claimBytes(
        holder: deviceId,
        txId: 'blocked-old-tx',
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600,
      );
      ops.files[lockPath] = staleClaim;
      await expectLater(
        publish(content: 'v1', registry: registry),
        throwsA(
          isA<WebDavPublishException>().having(
            (e) => e.kind,
            'kind',
            WebDavPublishFailureKind.lockStale,
          ),
        ),
      );
      expect(ops.files[lockPath], staleClaim, reason: '未登记的锁不自动删');
      expect(
        ops.files.keys.any(
          (p) =>
              p.startsWith('/kazumiSync/settings.json.lock.staging.$deviceId.'),
        ),
        isFalse,
        reason: '自己的暂存声明已删',
      );
      expect(registry.records, isEmpty);
    });

    test('COPY 歧义：服务端实际把 staging 写进了锁但返回 500 → 回读确认'
        '后发布继续并成功', () async {
      final registry = _MemoryRegistry();
      ops.copyHook = (source, destination) {
        if (destination == lockPath) {
          // 模拟服务端已完成复制但响应异常
          ops.files[lockPath] = List<int>.of(ops.files[source] ?? const []);
          return 500;
        }
        return 0;
      };
      await publish(content: 'v1', registry: registry);
      expect(ops.files[destPath], utf8.encode('v1'), reason: '发布继续并成功');
    });

    test('抢锁失败，且读锁时抛异常 → 自己的 staging 已删；登记为空；'
        '该异常原样抛出', () async {
      final registry = _MemoryRegistry();
      // 预置他人新鲜锁 → COPY 必失败（409）
      ops.files[lockPath] = claimBytes(holder: 'rival9999', txId: 't1');
      final boom = Exception('net-down');
      ops.getPlans[lockPath] = _GetPlan(1, [boom]);
      await expectLater(
        publish(content: 'v1', registry: registry),
        throwsA(same(boom)),
      );
      expect(
        ops.files.keys.any(
          (p) =>
              p.startsWith('/kazumiSync/settings.json.lock.staging.$deviceId.'),
        ),
        isFalse,
        reason: '自己的 staging 已删',
      );
      expect(registry.records, isEmpty);
    });
  });

  // [my优化 20261206] 请求数断言（坚果云按请求数限流 600/30min）：
  // 发布序列合并重复请求后的精确请求数。
  group('请求数（发布序列优化）', () {
    test('首次发布（目标不存在）= 14 个请求', () async {
      await publish(content: 'v1');
      expect(ops.requests, 14);
    });

    test('目标已存在时一次发布 = 17 个请求', () async {
      await publish(content: 'v1');
      ops.requests = 0;
      ops.getReadCounts.clear();
      await publish(content: 'v2');
      expect(ops.requests, 17);
    });
  });

  group('读取端多级回退', () {
    test('目标存在且解析成功 → 直接用目标', () async {
      ops.files['/kazumiSync/settings.json'] = utf8.encode('{"a":1}');
      final result = await const WebDavRemoteFileReader()
          .readWithRecoveryFallback<Map<String, dynamic>>(
            destinationPath: '/kazumiSync/settings.json',
            ops: ops,
            tryDecode: (bytes) async =>
                jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          );
      expect(result, {'a': 1});
    });

    test('目标缺失 → 回退最新恢复点（序号降序跨设备）', () async {
      ops.files['/kazumiSync/settings.json.prev.devB2222.001'] = utf8.encode(
        '{"v":"old"}',
      );
      ops.files['/kazumiSync/settings.json.prev.devB2222.002'] = utf8.encode(
        '{"v":"new"}',
      );
      final result = await const WebDavRemoteFileReader()
          .readWithRecoveryFallback<Map<String, dynamic>>(
            destinationPath: '/kazumiSync/settings.json',
            ops: ops,
            tryDecode: (bytes) async =>
                jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          );
      expect(result, {'v': 'new'});
    });

    test('目标为半截内容（解析失败）→ 回退恢复点', () async {
      ops.files['/kazumiSync/settings.json'] = utf8.encode('{"a":1,"bro');
      ops.files['/kazumiSync/settings.json.prev.devB2222.001'] = utf8.encode(
        '{"v":"ok"}',
      );
      final result = await const WebDavRemoteFileReader()
          .readWithRecoveryFallback<Map<String, dynamic>>(
            destinationPath: '/kazumiSync/settings.json',
            ops: ops,
            tryDecode: (bytes) async =>
                jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          );
      expect(result, {'v': 'ok'});
    });

    test('目标与全部恢复点不可用 → null（触发上层自愈）', () async {
      final result = await const WebDavRemoteFileReader()
          .readWithRecoveryFallback<Map<String, dynamic>>(
            destinationPath: '/kazumiSync/settings.json',
            ops: ops,
            tryDecode: (bytes) async =>
                jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          );
      expect(result, isNull);
    });
  });
}
