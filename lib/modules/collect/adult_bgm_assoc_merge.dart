// [my新增 A1 20261209] 里番 bgm 关联同步 — 合并引擎 (纯函数, 无 IO)。
//
// 规格: 闲时任务_里番关联同步与匹配阈值_iOS收尾_本地_20261209.md §3-A1 /
// 里番bgm关联同步_方案C_实施计划_20261208.md §3。要点:
// - 条目并集按 ts 新者胜; ts 相等以规范化 JSON 的 UTF-8 字节无符号字典序
//   裁决 (较大者胜; 字节完全相同 = 同一数据, 零变化不计数冲突) —
//   保证 merge(A,B) == merge(B,A) 双端收敛;
// - 墓碑并集取 max; 跨表裁决 t >= e 删除 / e > t 保留且丢墓碑;
// - 旧数据无 ts 按 0 (墓碑时间必然 > 0 → 删除赢);
// - 幂等: 合并结果再与同 payload 合并无变化;
// - AdultBgmAssocWatermark: 每键时间戳高水位 (本地条目/墓碑 + 已合并远端),
//   本地写入取 ts 时严格大于全部已知历史 (A1.1 单调递增, 防 "同毫秒先删
//   后关联" 被 t >= e 误判)。
//
// 唯一比较口径 (硬性): 规范化 JSON → UTF-8 字节 → 无符号逐字节字典序。
// 不使用 String.compareTo / UTF-16 code unit 序或任何混合口径。
import 'dart:convert';
import 'dart:typed_data';

/// 关联条目值 (adultBgmMap 值结构: bgmId/nameCn/name/score/coverUrl/
/// srcTitle [+ts])。旧数据可缺 ts (按 0)。
typedef AdultBgmAssocEntry = Map<String, dynamic>;

/// 条目 ts 读取 — 旧数据/缺失/类型不符按 0 (A1 旧数据迁移口径)。
int adultBgmAssocTsOf(AdultBgmAssocEntry entry) =>
    (entry['ts'] as num?)?.toInt() ?? 0;

/// UTF-8 字节无符号字典序比较 (唯一比较口径): 返回负数表示 a 较小,
/// 正数表示 a 较大, 0 = 字节完全相同。短序列为前缀时短者小。
int compareAdultBgmAssocBytes(Uint8List a, Uint8List b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    final d = a[i] - b[i];
    if (d != 0) return d;
  }
  return a.length - b.length;
}

/// 规范化关联条目为确定性 JSON 字符串 (A1.2 硬性):
/// - null 字段删除 (与缺失等价); 空字符串保留;
/// - bgmId/ts 归一 int; score 归一 double (NaN/Infinity 归 0.0,
///   jsonEncode 不支持非有限数);
/// - 其余字段递归规范化: 键按 UTF-8 字节序升序重排 (含嵌套对象),
///   数组保持原序;
/// - 序列化 = jsonEncode → UTF-8 字节, 比较走 [compareAdultBgmAssocBytes]。
String canonicalAdultBgmAssocJson(AdultBgmAssocEntry entry) =>
    jsonEncode(_canonicalAssocEntry(entry));

dynamic _canonicalAssocValue(dynamic value) {
  if (value is Map) {
    final out = <String, dynamic>{};
    final keys = value.keys.map((k) => k.toString()).toList()
      ..sort(_compareUtf8StringOrder);
    for (final key in keys) {
      final v = value[key];
      if (v == null) continue; // null 与缺失等价
      out[key] = _canonicalAssocValue(v);
    }
    return out;
  }
  if (value is List) {
    return [for (final e in value) _canonicalAssocValue(e)];
  }
  return value;
}

/// 语义字段归一 (bgmId/ts → int, score → double) 后再递归规范化。
dynamic _canonicalAssocEntryField(dynamic value) {
  if (value is num) {
    final d = value.toDouble();
    if (!d.isFinite) return 0.0;
    return d;
  }
  return _canonicalAssocValue(value);
}

/// 条目级规范化: 先做 null 删除与语义字段归一, 再递归键排序。
Map<String, dynamic> _canonicalAssocEntry(AdultBgmAssocEntry entry) {
  final out = <String, dynamic>{};
  for (final e in entry.entries) {
    if (e.value == null) continue;
    switch (e.key) {
      case 'bgmId':
      case 'ts':
        out[e.key] = e.value is num ? (e.value as num).toInt() : e.value;
        break;
      case 'score':
        out[e.key] = _canonicalAssocEntryField(e.value);
        break;
      default:
        out[e.key] = _canonicalAssocValue(e.value);
    }
  }
  // 键按 UTF-8 字节序升序重排 (与整体唯一口径一致)
  return Map<String, dynamic>.from(_canonicalAssocValue(out) as Map);
}

/// 字符串按 UTF-8 字节序比较 (规范化键排序用, 与整体比较同一口径)。
int _compareUtf8StringOrder(String a, String b) =>
    compareAdultBgmAssocBytes(utf8.encode(a), utf8.encode(b));

/// 两条目规范化字节是否完全相同 (= 同一数据, 无变化不写入)。
bool adultBgmAssocEntriesEqual(AdultBgmAssocEntry a, AdultBgmAssocEntry b) =>
    compareAdultBgmAssocBytes(
      utf8.encode(canonicalAdultBgmAssocJson(a)),
      utf8.encode(canonicalAdultBgmAssocJson(b)),
    ) == 0;

class AdultBgmAssocMergeStats {
  /// 远端新进条目数 (合并前本地没有的键)。
  final int added;

  /// 本地条目被删除数 (墓碑裁决, == deletedKeys 中本地原有条目的键数)。
  final int removed;

  /// 同键两侧条目内容被仲裁次数 (ts 胜负 / 字节序裁决; 字节完全相同
  /// 视为同一数据, 不计数)。
  final int conflicted;

  const AdultBgmAssocMergeStats({
    required this.added,
    required this.removed,
    required this.conflicted,
  });

  @override
  bool operator ==(Object other) =>
      other is AdultBgmAssocMergeStats &&
      other.added == added &&
      other.removed == removed &&
      other.conflicted == conflicted;

  @override
  int get hashCode => Object.hash(added, removed, conflicted);

  @override
  String toString() =>
      'AdultBgmAssocMergeStats(added: $added, removed: $removed, conflicted: $conflicted)';
}

class AdultBgmAssocMergeResult {
  /// 合并后存活条目 (跨表裁决后)。
  final Map<String, AdultBgmAssocEntry> entries;

  /// 合并后墓碑 (并集取 max; e > t 的键被丢弃)。
  final Map<String, int> tombstones;

  /// 本次合并判定为删除的键 (条目移除, 墓碑保留)。
  final Set<String> deletedKeys;

  final AdultBgmAssocMergeStats stats;

  const AdultBgmAssocMergeResult({
    required this.entries,
    required this.tombstones,
    required this.deletedKeys,
    required this.stats,
  });
}

/// [A1] 关联合并引擎 (纯函数)。规则:
/// 1. 条目并集: 同键比较 ts, 新者胜; ts 相等以规范化 UTF-8 字节序裁决,
///    较大者胜; 字节完全相同 = 同一数据 (任取一侧, 结果等价);
/// 2. 墓碑并集: 同键取 max(ts);
/// 3. 跨表裁决: 同键同时有条目 e 与墓碑 t: t >= e → 删除 (条目移除,
///    墓碑保留, 计入 deletedKeys); e > t → 保留条目并丢弃墓碑;
/// 4. 旧数据无 ts 按 0; 墓碑时间必然 > 0 → 删除赢;
/// 5. 幂等: merge(result, 同 payload) 无变化。
AdultBgmAssocMergeResult mergeAdultBgmAssoc({
  required Map<String, AdultBgmAssocEntry> localEntries,
  required Map<String, int> localTombstones,
  required Map<String, AdultBgmAssocEntry> remoteEntries,
  required Map<String, int> remoteTombstones,
}) {
  // 1. 条目并集 (逐键裁决)
  final mergedEntries = <String, AdultBgmAssocEntry>{};
  var conflicted = 0;
  final allKeys = <String>{...localEntries.keys, ...remoteEntries.keys};
  for (final key in allKeys) {
    final local = localEntries[key];
    final remote = remoteEntries[key];
    if (local == null) {
      mergedEntries[key] = remote!;
      continue;
    }
    if (remote == null) {
      mergedEntries[key] = local;
      continue;
    }
    final localTs = adultBgmAssocTsOf(local);
    final remoteTs = adultBgmAssocTsOf(remote);
    if (localTs == remoteTs) {
      // ts 相等 → 规范化 UTF-8 字节序, 较大者胜; 完全相同 = 同一数据。
      final cmp = compareAdultBgmAssocBytes(
        utf8.encode(canonicalAdultBgmAssocJson(local)),
        utf8.encode(canonicalAdultBgmAssocJson(remote)),
      );
      if (cmp == 0) {
        mergedEntries[key] = local; // 同一数据, 任取 (规范化后等价)
      } else {
        conflicted++;
        mergedEntries[key] = cmp > 0 ? local : remote;
      }
    } else {
      conflicted++;
      mergedEntries[key] = localTs > remoteTs ? local : remote;
    }
  }

  // 2. 墓碑并集 (同键取 max)
  final mergedTombstones = <String, int>{...localTombstones};
  for (final e in remoteTombstones.entries) {
    final cur = mergedTombstones[e.key];
    if (cur == null || e.value > cur) mergedTombstones[e.key] = e.value;
  }

  // 3. 跨表裁决 (t >= e 删除; e > t 保留且丢墓碑)
  final deletedKeys = <String>{};
  for (final key in mergedEntries.keys.toList()) {
    final tombstoneTs = mergedTombstones[key];
    if (tombstoneTs == null) continue;
    if (tombstoneTs >= adultBgmAssocTsOf(mergedEntries[key]!)) {
      mergedEntries.remove(key);
      deletedKeys.add(key); // 墓碑保留
    } else {
      mergedTombstones.remove(key); // 重新关联明确覆盖旧删除
    }
  }

  // 统计
  var added = 0;
  var removed = 0;
  for (final key in mergedEntries.keys) {
    if (!localEntries.containsKey(key)) added++;
  }
  for (final key in localEntries.keys) {
    if (!mergedEntries.containsKey(key)) removed++;
  }

  return AdultBgmAssocMergeResult(
    entries: mergedEntries,
    tombstones: mergedTombstones,
    deletedKeys: deletedKeys,
    stats: AdultBgmAssocMergeStats(
      added: added,
      removed: removed,
      conflicted: conflicted,
    ),
  );
}

/// [A1.1] 每键时间戳高水位表 — 同一按键写入关联/解除时, ts 必须严格大于
/// 该键全部已知历史最大值 (本地条目/本地墓碑/已合并的最新远端条目与墓碑)。
/// 进程重启后由本地已合并状态 (条目/墓碑) 重建, 故不丢高水位;
/// 每次合并后须以远端状态 observeAll (内存高水位随合并更新)。
class AdultBgmAssocWatermark {
  final Map<String, int> _highWater = {};

  /// 该键已知最大时间戳 (无记录 = 0)。
  int knownMax(String key) => _highWater[key] ?? 0;

  void observe(String key, int ts) {
    if (ts > knownMax(key)) _highWater[key] = ts;
  }

  /// 以条目/墓碑状态灌入高水位 (本地加载重建与每次合并后的远端灌入共用)。
  void observeAll({
    Map<String, AdultBgmAssocEntry>? entries,
    Map<String, int>? tombstones,
  }) {
    if (entries != null) {
      for (final e in entries.entries) {
        observe(e.key, adultBgmAssocTsOf(e.value));
      }
    }
    if (tombstones != null) {
      for (final e in tombstones.entries) {
        observe(e.key, e.value);
      }
    }
  }

  /// 下一个可写 ts (A1.1 硬性公式):
  /// ts = max(nowMillis, localEntryTs+1, localTombstoneTs+1,
  ///          lastSeenRemoteTs+1) — knownMax 即三者的 max, 故 max+1 等价。
  int nextTs(String key, {required int nowMillis}) {
    final base = knownMax(key);
    return nowMillis > base ? nowMillis : base + 1;
  }
}

/// [A4] 远端载荷结构 (`/kazumiSync/adultBgmAssoc.json`):
/// `{"_updatedAt": ms, "entries": {key: 条目对象}, "tombstones": {key: ms}}`。
class AdultBgmAssocPayload {
  final Map<String, AdultBgmAssocEntry> entries;
  final Map<String, int> tombstones;
  final int updatedAt;

  const AdultBgmAssocPayload({
    required this.entries,
    required this.tombstones,
    required this.updatedAt,
  });

  static const AdultBgmAssocPayload empty = AdultBgmAssocPayload(
    entries: {},
    tombstones: {},
    updatedAt: 0,
  );
}

/// [A4.2] 载荷存在但结构非法 (JSON 损坏/结构不符) — 上层必须中止本次同步
/// (禁止按空数据合并后覆盖远端), 不自动修复、不上传。
class AdultBgmAssocPayloadFormatException implements Exception {
  const AdultBgmAssocPayloadFormatException(this.reason);
  final String reason;

  @override
  String toString() => 'AdultBgmAssocPayloadFormat: $reason';
}

/// 解码远端载荷。根须为 JSON 对象; entries (若有) 须为 "键 → 对象" 映射;
/// tombstones (若有) 须为 "键 → 数字" 映射; 其余顶层键忽略 (前向兼容)。
/// 结构非法抛 [AdultBgmAssocPayloadFormatException]; 文件不存在 (404) 由
/// 上层先行区分, 不经此函数。
AdultBgmAssocPayload decodeAdultBgmAssocPayload(String raw) {
  final dynamic decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (e) {
    throw AdultBgmAssocPayloadFormatException('json 解析失败 ($e)');
  }
  if (decoded is! Map) {
    throw const AdultBgmAssocPayloadFormatException('根节点不是 JSON 对象');
  }
  final entries = <String, AdultBgmAssocEntry>{};
  final rawEntries = decoded['entries'];
  if (rawEntries != null) {
    if (rawEntries is! Map) {
      throw const AdultBgmAssocPayloadFormatException('entries 不是对象');
    }
    rawEntries.forEach((key, value) {
      if (value is! Map) {
        throw AdultBgmAssocPayloadFormatException('entries[$key] 不是对象');
      }
      entries[key.toString()] = Map<String, dynamic>.from(value);
    });
  }
  final tombstones = <String, int>{};
  final rawTombstones = decoded['tombstones'];
  if (rawTombstones != null) {
    if (rawTombstones is! Map) {
      throw const AdultBgmAssocPayloadFormatException('tombstones 不是对象');
    }
    rawTombstones.forEach((key, value) {
      if (value is! num) {
        throw AdultBgmAssocPayloadFormatException('tombstones[$key] 不是数字');
      }
      tombstones[key.toString()] = value.toInt();
    });
  }
  return AdultBgmAssocPayload(
    entries: entries,
    tombstones: tombstones,
    updatedAt: (decoded['_updatedAt'] as num?)?.toInt() ?? 0,
  );
}

/// 编码远端载荷 (发布用)。条目走语义字段归一 + 键排序, 同一状态产出
/// 字节稳定的 payload。
String encodeAdultBgmAssocPayload({
  required Map<String, AdultBgmAssocEntry> entries,
  required Map<String, int> tombstones,
  required int updatedAt,
}) {
  return jsonEncode({
    '_updatedAt': updatedAt,
    'entries': _canonicalAssocValue({
      for (final e in entries.entries) e.key: _canonicalAssocEntry(e.value),
    }),
    'tombstones': _canonicalAssocValue(tombstones),
  });
}
