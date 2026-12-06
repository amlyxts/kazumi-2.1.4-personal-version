import 'dart:convert';
import 'dart:io';

import 'package:kazumi/services/logging/logger.dart';

/// [my新增 20261206] 发布锁登记表 — 记录本机"可能仍持有"的发布锁，支撑
/// 泄漏锁自愈。
///
/// 背景（12-02 事故）：发布途中坚果云 503，释放锁前读锁也得到 503，被
/// 当成"锁不是我的"而不删；F1b 又规定失效锁不自动回收 → 该目标此后每次
/// 发布都被自己的泄漏锁阻塞。登记表让"本机既往事务泄漏的锁"可以被证明
/// 已无主（txId 不在本进程在途集合），从而安全删除；未登记的锁一律
/// 维持 F1b 人工确认语义。
///
/// 安全前提（与 `webdav_remote_file_commit.dart` 一致）：同一数据目录
/// 只有一个进程（Windows 单实例锁 + Hive 文件锁），txId 每次发布唯一。
///
/// **登记表是列表**：同一把锁可同时有多条记录（如一把遗留锁的旧记录 +
/// 本次发布刚写的新记录）。不能做成"一把锁只存一条"——否则本次的新
/// 记录会覆盖遗留记录，自愈就找不到它了。

/// 单条登记记录。
class WebDavLockRecord {
  const WebDavLockRecord({
    required this.lockPath,
    required this.txId,
    required this.target,
    required this.createdAt,
  });

  /// 锁的远端路径，如 `/kazumiSync/plugins.json.lock`。
  final String lockPath;

  /// 本次发布事务号（唯一，仅本进程知道）。
  final String txId;

  /// 发布目标，如 `plugins.json`。
  final String target;

  /// 记录创建时间（秒）。
  final int createdAt;

  Map<String, dynamic> toJson() => {
    'lockPath': lockPath,
    'txId': txId,
    'target': target,
    'createdAt': createdAt,
  };

  /// 字段缺失/为空的记录视为无效（返回 null 并被丢弃）。
  static WebDavLockRecord? fromJson(Map<String, dynamic> json) {
    final lockPath = json['lockPath']?.toString() ?? '';
    final txId = json['txId']?.toString() ?? '';
    if (lockPath.isEmpty || txId.isEmpty) return null;
    return WebDavLockRecord(
      lockPath: lockPath,
      txId: txId,
      target: json['target']?.toString() ?? '',
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
    );
  }
}

abstract class WebDavLockRegistry {
  Future<List<WebDavLockRecord>> load();

  /// 追加记录，不覆盖既有条目（同一把锁允许多条）。
  Future<void> add(WebDavLockRecord record);

  /// 按（锁路径, 事务号）精确删除一条记录。
  Future<void> remove(String lockPath, String txId);
}

/// [my新增 20261206] 空实现（默认值）：什么都不做。保证既有调用方和既有
/// 测试零改动（不传登记表 = 行为与修复前完全一致）。
class WebDavNoopLockRegistry implements WebDavLockRegistry {
  const WebDavNoopLockRegistry();

  @override
  Future<List<WebDavLockRecord>> load() async => const [];

  @override
  Future<void> add(WebDavLockRecord record) async {}

  @override
  Future<void> remove(String lockPath, String txId) async {}
}

/// [my新增 20261206] 内存实现（单测用）：直接读出当前记录列表供断言。
class WebDavMemoryLockRegistry implements WebDavLockRegistry {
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

/// [my新增 20261206] 生产实现：本地 JSON 文件
/// `webDavLocalTempDirectory/pendingLocks.json`。不进 `SettingsKeys`、
/// 永不同步、不含凭据。
///
/// - 写入用"写临时文件再改名"，避免半截文件；
/// - JSON 损坏或读失败：把原文件改名留存（`pendingLocks.json.corrupt-<时间戳>`，
///   不让下一次写入悄悄覆盖掉可能还有用的记录），按空表继续，记 WARNING，
///   不抛。
class WebDavFileLockRegistry implements WebDavLockRegistry {
  WebDavFileLockRegistry(this.file);

  final File file;

  /// 读取当前记录。**始终返回可修改的列表**（文件不存在 / 读失败 / 损坏 /
  /// 格式不符时为空表）——[add] 与 [remove] 直接在返回值上增删后再写回。
  ///
  /// [my修复 20261206] 空表路径原返回 `const []`（不可修改），首次运行时
  /// 文件尚不存在，`add` 追加即抛 "Cannot add to an unmodifiable list"：
  /// 文件永远创建不出来，登记表在生产环境整体失效（发布本身不受影响，
  /// 但泄漏锁自愈不生效）。空表一律返回可增长列表。
  @override
  Future<List<WebDavLockRecord>> load() async {
    String raw;
    try {
      raw = await file.readAsString();
    } on PathNotFoundException {
      return <WebDavLockRecord>[];
    } on FileSystemException catch (e) {
      KazumiLogger().w('WebDavLockRegistry: 登记表读取失败，按空表处理', error: e);
      return <WebDavLockRecord>[];
    }
    try {
      final decoded = jsonDecode(raw);
      final list = decoded is Map<String, dynamic> ? decoded['records'] : null;
      if (list is! List) return <WebDavLockRecord>[];
      final records = <WebDavLockRecord>[];
      for (final item in list) {
        if (item is Map) {
          final record = WebDavLockRecord.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (record != null) records.add(record);
        }
      }
      return records;
    } catch (e) {
      // 损坏：改名留存后按空表继续（不抛）。
      try {
        await file.rename(
          '${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}',
        );
      } catch (_) {}
      KazumiLogger().w('WebDavLockRegistry: 登记表文件损坏，已改名留存并按空表处理', error: e);
      return <WebDavLockRecord>[];
    }
  }

  @override
  Future<void> add(WebDavLockRecord record) async {
    final records = await load();
    records.add(record);
    await _writeAll(records);
  }

  @override
  Future<void> remove(String lockPath, String txId) async {
    final records = await load();
    final before = records.length;
    records.removeWhere(
      (record) => record.lockPath == lockPath && record.txId == txId,
    );
    if (records.length == before) return;
    await _writeAll(records);
  }

  Future<void> _writeAll(List<WebDavLockRecord> records) async {
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({
        'version': 1,
        'records': [for (final record in records) record.toJson()],
      }),
      flush: true,
    );
    await temp.rename(file.path);
  }
}
