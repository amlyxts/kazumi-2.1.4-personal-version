import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:logger/logger.dart';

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

  final List<String> putCalls = [];

  bool _exists(String path) => files.containsKey(path);

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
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
    getHook?.call(remotePath);
    final content = files[remotePath];
    if (content == null) return const WebDavGetResult(404, null);
    return WebDavGetResult(200, List<int>.of(content));
  }

  @override
  Future<int> copyNoOverwrite(
      String sourcePath, String destinationPath) async {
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
  Future<int> moveNoOverwrite(
      String sourcePath, String destinationPath) async {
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
    files.remove(remotePath);
    return 204;
  }

  @override
  Future<List<String>> listNames(String parentPath) async {
    final prefix =
        parentPath.endsWith('/') ? parentPath : '$parentPath/';
    return files.keys
        .where((path) => path.startsWith(prefix) &&
            !path.substring(prefix.length).contains('/'))
        .map((path) => path.substring(prefix.length))
        .toList();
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

  WebDavPublishConfig config({List<Duration>? backoff}) => WebDavPublishConfig(
        newTxId: () => Random.secure()
            .nextInt(0x7fffffff)
            .toRadixString(36),
        delay: (_) async {},
        moveRetryBackoff: backoff ?? const [Duration.zero],
        lockStaleThreshold: const Duration(seconds: 120),
      );

  Future<void> publish({String content = 'v2'}) async {
    await sourceFile.writeAsString(content, flush: true);
    await const WebDavRemoteFileCommitter().publishFile(
      sourceFilePath: sourceFile.path,
      destinationPath: '/kazumiSync/settings.json',
      ops: ops,
      scratchDirectory: scratch,
      deviceId: deviceId,
      config: config(),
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
    final prevs = ops.files.keys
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
    // 模拟并发设备：发布序列对目标共 3 次 GET（中断恢复检查 / 恢复点捕获 /
    // 代际比对）。在第 3 次（代际比对）前改写目标 = 并发方抢先发布。
    var destGets = 0;
    ops.getHook = (path) {
      if (path == '/kazumiSync/settings.json') {
        destGets++;
        if (destGets == 3) {
          ops.files['/kazumiSync/settings.json'] = utf8.encode('rival');
        }
      }
    };
    await expectLater(
      publish(content: 'v2'),
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.generationConflict)),
    );
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('rival'));
    expect(ops.files.containsKey(lockPath), isFalse, reason: '锁应已释放');
  });

  test('锁冲突：他设备持锁 → 中止且保留 claim 证据', () async {
    ops.files['/kazumiSync/settings.json.lock'] = utf8.encode(
      jsonEncode({
        'holder': 'rival9999',
        'txId': 't1',
        'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'target': 'settings.json',
      }),
    );
    await expectLater(
      publish(),
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.lockConflict)),
    );
    // claim 证据保留（staging 文件在）
    expect(
      ops.files.keys
          .any((p) => p.startsWith('/kazumiSync/settings.json.lock.staging.$deviceId.')),
      isTrue,
    );
    expect(ops.files['/kazumiSync/settings.json'], isNull);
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
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.lockStale)),
    );
    // 未回收他人锁
    expect(ops.files['/kazumiSync/settings.json.lock'], isNotNull);
  });

  test('[F1b] 本设备过期锁（长时间阻塞/崩溃遗留）：统一标记疑似失效，'
      '不自动删除——阻塞旧进程恢复后其锁仍完好', () async {
    const oldTxId = 'blocked-old-tx';
    final oldClaim = utf8.encode(jsonEncode({
      'holder': deviceId,
      'txId': oldTxId,
      'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600,
      'target': 'settings.json',
    }));
    ops.files['/kazumiSync/settings.json.lock'] = oldClaim;

    await expectLater(
      publish(content: 'v1'),
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.lockStale)),
    );
    // 锁未被自动删除（旧 txId 原样保留 = 阻塞旧进程恢复后阶段校验仍通过）
    expect(ops.files['/kazumiSync/settings.json.lock'], oldClaim);
    // 未继续发布（无临时件上传）
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
  });

  test('[F1b] 同设备多实例竞争：本设备新鲜锁视为活跃冲突（lockConflict），'
      '不删除', () async {
    final rivalClaim = utf8.encode(jsonEncode({
      'holder': deviceId, // 同 deviceId = 本机另一实例
      'txId': 'other-instance-tx',
      'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'target': 'settings.json',
    }));
    ops.files['/kazumiSync/settings.json.lock'] = rivalClaim;

    await expectLater(
      publish(content: 'v1'),
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.lockConflict)
          .having((e) => e.message, 'message', contains('另一实例'))),
    );
    expect(ops.files['/kazumiSync/settings.json.lock'], rivalClaim);
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
  });

  test('[F1b] 锁恢复：人工确认旧进程停止并受控清理锁后，发布成功', () async {
    // 1. 预置本设备过期锁 → 发布被拒（lockStale），锁不被自动删除
    final oldClaim = utf8.encode(jsonEncode({
      'holder': deviceId,
      'txId': 'blocked-old-tx',
      'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600,
      'target': 'settings.json',
    }));
    ops.files['/kazumiSync/settings.json.lock'] = oldClaim;
    await expectLater(
      publish(content: 'v1'),
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.lockStale)),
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
    final rivalClaim = utf8.encode(jsonEncode({
      'holder': 'rival9999',
      'txId': 'rival-tx',
      'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'target': 'settings.json',
    }));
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
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.lockConflict)
          .having((e) => e.message, 'message', contains('锁回读校验失败'))),
    );
    // 他人锁原样保留（txId 不符 → 绝不 DELETE）
    expect(ops.files['/kazumiSync/settings.json.lock'], rivalClaim);
    // 未继续发布（无临时件上传）
    expect(ops.putCalls.any((p) => p.contains('.cache.')), isFalse);
  });

  test('中断恢复：目标缺失但有恢复点 → 先重建旧版再完成新发布', () async {
    // 模拟上次发布在 DELETE 后中断：恢复点 v1 留存、目标缺失、temp 残留。
    ops.files['/kazumiSync/settings.json.prev.$deviceId.001'] =
        utf8.encode('v1');
    ops.files['/kazumiSync/settings.json.cache.$deviceId.staleTx'] =
        utf8.encode('half-written-body-not-matching');
    await publish(content: 'v2');
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v2'));
    // 旧 temp（内容不符）应被清理
    expect(
      ops.files.keys
          .any((p) => p.startsWith('/kazumiSync/settings.json.cache.$deviceId.')),
      isFalse,
    );
  });

  test('中断恢复：同内容残留临时件复用（不重复上传）', () async {
    await publish(content: 'v1');
    // 预置一个内容一致的历史 temp（模拟上传后中断、目标未切换）。
    ops.files['/kazumiSync/settings.json.cache.$deviceId.oldTx'] =
        utf8.encode('v2');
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
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind', WebDavPublishFailureKind.moveFailed)),
    );
    // temp 保留可恢复
    expect(
      ops.files.keys
          .any((p) => p.startsWith('/kazumiSync/settings.json.cache.$deviceId.')),
      isTrue,
    );
    // 恢复点保留
    expect(
      ops.files.keys
          .any((p) => p.startsWith('/kazumiSync/settings.json.prev.')),
      isTrue,
    );
    // 禁止 PUT 目标兜底
    expect(
      ops.putCalls.any((p) => p == '/kazumiSync/settings.json'),
      isFalse,
    );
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
      throwsA(isA<WebDavPublishException>().having(
          (e) => e.kind, 'kind', WebDavPublishFailureKind.verifyFailedRestored)),
    );
    // 旧版已重建
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('v1'));
  });

  test('[F1b] 校验失败阶段锁已被抢：不触碰目标（不执行恢复 DELETE/COPY）',
      () async {
    await publish(content: 'v1');
    // MOVE 成功后：锁被第三方覆盖 + 目标校验读到异常内容。
    var verifyGet = false;
    final rivalClaim = utf8.encode(jsonEncode({
      'holder': 'rival9999',
      'txId': 'rival-tx',
      'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'target': 'settings.json',
    }));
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
      throwsA(isA<WebDavPublishException>()
          .having((e) => e.kind, 'kind',
              WebDavPublishFailureKind.verifyFailedRestored)
          .having((e) => e.message, 'message', contains('锁已非我方持有'))),
    );
    // 未执行恢复（目标保持异常内容，未被改写为 v1）
    expect(ops.files['/kazumiSync/settings.json'], utf8.encode('corrupted'));
    // 他人锁未被删除
    expect(ops.files['/kazumiSync/settings.json.lock'], rivalClaim);
  });

  group('读取端多级回退', () {
    test('目标存在且解析成功 → 直接用目标', () async {
      ops.files['/kazumiSync/settings.json'] = utf8.encode('{"a":1}');
      final result =
          await const WebDavRemoteFileReader().readWithRecoveryFallback<Map<String, dynamic>>(
        destinationPath: '/kazumiSync/settings.json',
        ops: ops,
        tryDecode: (bytes) async =>
            jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
      );
      expect(result, {'a': 1});
    });

    test('目标缺失 → 回退最新恢复点（序号降序跨设备）', () async {
      ops.files['/kazumiSync/settings.json.prev.devB2222.001'] =
          utf8.encode('{"v":"old"}');
      ops.files['/kazumiSync/settings.json.prev.devB2222.002'] =
          utf8.encode('{"v":"new"}');
      final result =
          await const WebDavRemoteFileReader().readWithRecoveryFallback<Map<String, dynamic>>(
        destinationPath: '/kazumiSync/settings.json',
        ops: ops,
        tryDecode: (bytes) async =>
            jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
      );
      expect(result, {'v': 'new'});
    });

    test('目标为半截内容（解析失败）→ 回退恢复点', () async {
      ops.files['/kazumiSync/settings.json'] = utf8.encode('{"a":1,"bro');
      ops.files['/kazumiSync/settings.json.prev.devB2222.001'] =
          utf8.encode('{"v":"ok"}');
      final result =
          await const WebDavRemoteFileReader().readWithRecoveryFallback<Map<String, dynamic>>(
        destinationPath: '/kazumiSync/settings.json',
        ops: ops,
        tryDecode: (bytes) async =>
            jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
      );
      expect(result, {'v': 'ok'});
    });

    test('目标与全部恢复点不可用 → null（触发上层自愈）', () async {
      final result =
          await const WebDavRemoteFileReader().readWithRecoveryFallback<Map<String, dynamic>>(
        destinationPath: '/kazumiSync/settings.json',
        ops: ops,
        tryDecode: (bytes) async =>
            jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
      );
      expect(result, isNull);
    });
  });
}
