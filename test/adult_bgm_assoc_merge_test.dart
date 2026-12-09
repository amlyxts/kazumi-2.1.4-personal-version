// [my新增 A1 20261209] 合并引擎单测 — 13 组 (规格要求 ≥11 组):
// 并集/冲突(ts 新者胜+字节序裁决)/墓碑/迁移/幂等/重新关联/坏数据 +
// 单调时间戳(同毫秒先删后关联/时钟回拨/远端高水位)/规范化字节序/时钟偏差。
// 纯函数测试, 无 IO 无网络。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/modules/collect/adult_bgm_assoc_merge.dart';

AdultBgmAssocEntry entry({
  int bgmId = 789,
  String nameCn = '示例',
  String name = 'Example',
  double score = 8.1,
  int ts = 0,
  String cover = 'https://c',
  String srcTitle = '源站名',
}) =>
    {
      'bgmId': bgmId,
      'nameCn': nameCn,
      'name': name,
      'score': score,
      'coverUrl': cover,
      'srcTitle': srcTitle,
      if (ts > 0) 'ts': ts,
    };

void main() {
  group('A1 并集', () {
    test('两端各有独有条目 → 合并全保留', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {'100': entry(bgmId: 1)},
        localTombstones: {},
        remoteEntries: {'200': entry(bgmId: 2)},
        remoteTombstones: {'300': 1000},
      );
      expect(r.entries.keys.toSet(), {'100', '200'});
      expect(r.tombstones, {'300': 1000});
      expect(r.deletedKeys, isEmpty);
      expect(r.stats.added, 1);
      expect(r.stats.removed, 0);
    });

    test('空输入容错 — 双侧全空 → 空结果', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {},
        localTombstones: {},
        remoteEntries: {},
        remoteTombstones: {},
      );
      expect(r.entries, isEmpty);
      expect(r.tombstones, isEmpty);
    });
  });

  group('A2 冲突 — ts 新者胜', () {
    test('远端较新 → 远端胜; 本地较新 → 本地胜', () {
      final a = {'k': entry(ts: 100)};
      final b = {'k': entry(ts: 200, bgmId: 999)};
      expect(
        mergeAdultBgmAssoc(
          localEntries: a,
          localTombstones: {},
          remoteEntries: b,
          remoteTombstones: {},
        ).entries['k']!['bgmId'],
        999,
      );
      expect(
        mergeAdultBgmAssoc(
          localEntries: b,
          localTombstones: {},
          remoteEntries: a,
          remoteTombstones: {},
        ).entries['k']!['bgmId'],
        999,
      );
    });

    test('merge(A,B) == merge(B,A) (交换律)', () {
      final a = {'k1': entry(ts: 100), 'k2': entry(ts: 300, bgmId: 2)};
      final b = {
        'k1': entry(ts: 200, bgmId: 11),
        'k2': entry(ts: 300, bgmId: 2, name: '同 ts 内容不同'),
        'k3': entry(ts: 50),
      };
      final ab = mergeAdultBgmAssoc(
        localEntries: a,
        localTombstones: {'k9': 5},
        remoteEntries: b,
        remoteTombstones: {'k8': 7},
      );
      final ba = mergeAdultBgmAssoc(
        localEntries: b,
        localTombstones: {'k8': 7},
        remoteEntries: a,
        remoteTombstones: {'k9': 5},
      );
      // 条目规范化字节一致
      expect(ab.entries.keys.toSet(), ba.entries.keys.toSet());
      for (final key in ab.entries.keys) {
        expect(
          canonicalAdultBgmAssocJson(ab.entries[key]!),
          canonicalAdultBgmAssocJson(ba.entries[key]!),
        );
      }
      expect(ab.tombstones, ba.tombstones);
      expect(ab.deletedKeys, ba.deletedKeys);
    });
  });

  group('A2 同 ts 字节序裁决 (A1.2 较大者胜)', () {
    test('构造 A>B 字节序 → 无论输入侧序, A 恒胜', () {
      // 规范化 JSON 键序一致, 唯一差异是 name 字段值: "zzz" (0x7a…) 的
      // UTF-8 字节 > "aaa" (0x61…) → A 胜。
      final a = {'k': {'bgmId': 1, 'name': 'zzz', 'ts': 100}};
      final b = {'k': {'bgmId': 1, 'name': 'aaa', 'ts': 100}};
      // 规范化后 name 字段 "zzz" 字节序 > "aaa" → A 胜
      final ab = mergeAdultBgmAssoc(
        localEntries: a,
        localTombstones: {},
        remoteEntries: b,
        remoteTombstones: {},
      );
      final ba = mergeAdultBgmAssoc(
        localEntries: b,
        localTombstones: {},
        remoteEntries: a,
        remoteTombstones: {},
      );
      expect(ab.entries['k']!['name'], 'zzz');
      expect(ba.entries['k']!['name'], 'zzz');
      expect(ab.stats.conflicted, 1);
      expect(ba.stats.conflicted, 1);
    });

    test('字节完全相同 → 同一数据: 无变化、不计数冲突', () {
      final a = {'k': {'bgmId': 1, 'score': 8.0, 'ts': 100, 'note': null}};
      final b = {'k': {'score': 8, 'ts': 100, 'bgmId': 1}};
      final ab = mergeAdultBgmAssoc(
        localEntries: a,
        localTombstones: {},
        remoteEntries: b,
        remoteTombstones: {},
      );
      final ba = mergeAdultBgmAssoc(
        localEntries: b,
        localTombstones: {},
        remoteEntries: a,
        remoteTombstones: {},
      );
      expect(ab.stats.conflicted, 0, reason: '同一数据不计数冲突');
      expect(ba.stats.conflicted, 0);
      expect(
        canonicalAdultBgmAssocJson(ab.entries['k']!),
        canonicalAdultBgmAssocJson(ba.entries['k']!),
      );
    });
  });

  group('A3 墓碑', () {
    test('t >= e → 删除: 条目移除、墓碑保留、计入 deletedKeys', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: 100)},
        localTombstones: {},
        remoteEntries: {},
        remoteTombstones: {'k': 100},
      );
      expect(r.entries, isEmpty);
      expect(r.tombstones, {'k': 100});
      expect(r.deletedKeys, {'k'});
      expect(r.stats.removed, 1);
    });

    test('e > t → 条目保留且墓碑被丢弃', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: 200)},
        localTombstones: {'k': 100},
        remoteEntries: {},
        remoteTombstones: {},
      );
      expect(r.entries['k'], isNotNull);
      expect(r.tombstones, isEmpty);
      expect(r.deletedKeys, isEmpty);
    });

    test('双侧墓碑并集取 max', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {},
        localTombstones: {'k': 300},
        remoteEntries: {},
        remoteTombstones: {'k': 500, 'k2': 1},
      );
      expect(r.tombstones['k'], 500);
      expect(r.tombstones['k2'], 1);
    });
  });

  group('A4 旧数据迁移 (无 ts 按 0)', () {
    test('旧条目 (无 ts) vs 墓碑 → 删除', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {'k': entry()}, // 无 ts → 0
        localTombstones: {},
        remoteEntries: {},
        remoteTombstones: {'k': 1000},
      );
      expect(r.entries, isEmpty);
      expect(r.deletedKeys, {'k'});
    });

    test('旧条目无墓碑 → 保留 (照常使用)', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {'k': entry()},
        localTombstones: {},
        remoteEntries: {},
        remoteTombstones: {},
      );
      expect(r.entries['k'], isNotNull);
    });

    test('旧条目 vs 新条目 (带 ts) → 新者胜', () {
      final r = mergeAdultBgmAssoc(
        localEntries: {'k': entry(bgmId: 1)},
        localTombstones: {},
        remoteEntries: {'k': entry(bgmId: 2, ts: 5)},
        remoteTombstones: {},
      );
      expect(r.entries['k']!['bgmId'], 2);
    });
  });

  group('A5 幂等', () {
    test('合并结果再与同 payload 合并 → 无变化 (统计归零)', () {
      final localEntries = {'k1': entry(ts: 100), 'k2': entry(ts: 200, bgmId: 3)};
      final localTombstones = {'k9': 400};
      final remoteEntries = {'k1': entry(ts: 300, bgmId: 7), 'k3': entry(ts: 50)};
      final remoteTombstones = {'k2': 500};

      final first = mergeAdultBgmAssoc(
        localEntries: localEntries,
        localTombstones: localTombstones,
        remoteEntries: remoteEntries,
        remoteTombstones: remoteTombstones,
      );
      final second = mergeAdultBgmAssoc(
        localEntries: first.entries,
        localTombstones: first.tombstones,
        remoteEntries: remoteEntries,
        remoteTombstones: remoteTombstones,
      );
      expect(second.stats.added, 0);
      expect(second.stats.removed, 0);
      expect(second.stats.conflicted, 0);
      expect(second.deletedKeys, isEmpty);
      expect(second.tombstones, first.tombstones);
      expect(second.entries.keys.toSet(), first.entries.keys.toSet());
    });
  });

  group('A6 重新关联 (删除后恢复)', () {
    test('删 K 后重关联 (ts 单调递增) → 条目恢复、墓碑清除, 双向合并一致', () {
      // 删除: 墓碑 t=100, 条目 e=50
      final deleted = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: 50)},
        localTombstones: {},
        remoteEntries: {},
        remoteTombstones: {'k': 100},
      );
      expect(deleted.entries, isEmpty);
      // 重关联: 新条目 e=200 (A1.1 单调化保证 > 100)
      final reassociated = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: 200, bgmId: 555)},
        localTombstones: {'k': 100},
        remoteEntries: {},
        remoteTombstones: {},
      );
      expect(reassociated.entries['k']!['bgmId'], 555);
      expect(reassociated.tombstones, isEmpty);
      // 对端 (仍持旧条目+旧墓碑) 合并后同样恢复
      final onRemote = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: 50)},
        localTombstones: {'k': 100},
        remoteEntries: reassociated.entries,
        remoteTombstones: {},
      );
      expect(onRemote.entries['k']!['bgmId'], 555);
      expect(onRemote.tombstones, isEmpty);
    });
  });

  group('A7 坏数据容错', () {
    test('缺字段/null 值/NaN score 不抛错', () {
      final bad = <String, AdultBgmAssocEntry>{
        'k1': {'bgmId': 1}, // 缺大多数字段
        'k2': {'bgmId': null, 'name': null, 'score': null}, // 全 null
        'k3': {'score': double.nan}, // NaN score
        'k4': {'ts': '不是数字'}, // 类型不符 → ts 按 0
      };
      final r = mergeAdultBgmAssoc(
        localEntries: bad,
        localTombstones: {'k1': 1},
        remoteEntries: {},
        remoteTombstones: {},
      );
      expect(r.entries.containsKey('k1'), isFalse, reason: 'ts=0 被墓碑压过');
      expect(r.entries['k2'], isNotNull);
      expect(r.entries['k3'], isNotNull);
      expect(r.entries['k4'], isNotNull);
    });
  });

  group('A8 单调时间戳 · 同毫秒先删后关联 (A1.1)', () {
    test('now == prevTombstoneTs → nextTs 严格更大 → 条目存活、墓碑被清除', () {
      final wm = AdultBgmAssocWatermark();
      wm.observeAll(tombstones: {'k': 100});
      // 同一毫秒: now == 100 (先删后关联)
      final ts = wm.nextTs('k', nowMillis: 100);
      expect(ts, 101, reason: '必须严格大于墓碑 ts');
      // 合并验证: e=101 > t=100 → 存活 + 墓碑清除
      final r = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: ts)},
        localTombstones: {'k': 100},
        remoteEntries: {},
        remoteTombstones: {},
      );
      expect(r.entries['k'], isNotNull);
      expect(r.tombstones, isEmpty);
    });

    test('now == prevEntryTs → nextTs 严格更大', () {
      final wm = AdultBgmAssocWatermark();
      wm.observeAll(entries: {'k': entry(ts: 500)});
      expect(wm.nextTs('k', nowMillis: 500), 501);
    });
  });

  group('A9 单调时间戳 · 时钟回拨 (A1.1)', () {
    test('now < prevTs → 仍严格递增', () {
      final wm = AdultBgmAssocWatermark();
      wm.observeAll(entries: {'k': entry(ts: 1000)});
      expect(wm.nextTs('k', nowMillis: 500), 1001);
      wm.observe('k', 1001);
      expect(wm.nextTs('k', nowMillis: 400), 1002, reason: '高水位随写入增长');
    });

    test('本地条目+墓碑+远端三者取 max+1', () {
      final wm = AdultBgmAssocWatermark();
      wm.observeAll(entries: {'k': entry(ts: 100)});
      wm.observeAll(tombstones: {'k': 300});
      wm.observeAll(entries: {'k': entry(ts: 700)}, tombstones: {'k': 200});
      expect(wm.knownMax('k'), 700);
      expect(wm.nextTs('k', nowMillis: 650), 701);
    });
  });

  group('A10 单调时间戳 · 远端高水位 (A1.1 已合并远端)', () {
    test('远端有更大 ts (已合并) → 本地新写入仍严格更大', () {
      final localWm = AdultBgmAssocWatermark();
      localWm.observeAll(entries: {'k': entry(ts: 100)});
      // 合并进远端大 ts 条目/墓碑
      final merged = mergeAdultBgmAssoc(
        localEntries: {'k': entry(ts: 100)},
        localTombstones: {},
        remoteEntries: {'k': entry(ts: 99999, bgmId: 42)},
        remoteTombstones: {'k2': 123456},
      );
      // 每次合并后灌入远端高水位
      localWm.observeAll(entries: merged.entries, tombstones: merged.tombstones);
      expect(localWm.knownMax('k'), 99999);
      expect(localWm.knownMax('k2'), 123456);
      final ts = localWm.nextTs('k', nowMillis: 200);
      expect(ts, 100000, reason: '本地新写入必须压过已合并远端值');
    });
  });

  group('A11 规范化 JSON 字节序 (A1.2 唯一口径)', () {
    test('键序不同 / 8 vs 8.0 / null vs 缺失 → 规范化字节完全相等', () {
      final a = {'bgmId': 8, 'score': 8.0, 'name': 'x', 'note': null, 'ts': 1};
      final b = {'ts': 1, 'score': 8, 'name': 'x', 'bgmId': 8.0};
      expect(
        canonicalAdultBgmAssocJson(a),
        canonicalAdultBgmAssocJson(b),
      );
      expect(
        compareAdultBgmAssocBytes(
          utf8.encode(canonicalAdultBgmAssocJson(a)),
          utf8.encode(canonicalAdultBgmAssocJson(b)),
        ),
        0,
      );
    });

    test('空字符串保留 (与缺失不等价)', () {
      final a = {'srcTitle': ''};
      final b = <String, dynamic>{};
      expect(
        canonicalAdultBgmAssocJson(a) == canonicalAdultBgmAssocJson(b),
        isFalse,
      );
    });

    test('字节序比较 = 无符号逐字节, 短前缀者小', () {
      int cmp(String a, String b) => compareAdultBgmAssocBytes(
            Uint8List.fromList(utf8.encode(a)),
            Uint8List.fromList(utf8.encode(b)),
          );
      expect(cmp('a', 'b'), isNegative);
      expect(cmp('b', 'a'), isPositive);
      expect(cmp('ab', 'ab'), 0);
      expect(cmp('a', 'ab'), isNegative, reason: '短者为前缀时短者小');
      expect(cmp('\u00ff', '\u0100'), isNegative, reason: '按码点 UTF-8 编码字节序 (C3 BF < C4 80)');
    });

    test('跨平台模拟 — 同一字节序列比较结果与调用序无关', () {
      final json1 = canonicalAdultBgmAssocJson(entry(ts: 42, nameCn: '中文名'));
      final json2 = canonicalAdultBgmAssocJson(entry(ts: 42, nameCn: '中文名'));
      final bytes1 = utf8.encode(json1);
      final bytes2 = utf8.encode(json2);
      expect(compareAdultBgmAssocBytes(bytes1, bytes2), 0);
      expect(compareAdultBgmAssocBytes(bytes2, bytes1), 0);
      // 同一二进制序列在任何平台/调用序下结果一致 (确定性)
      expect(json1, json2);
    });
  });

  group('A12 时钟偏差 (A1.3 预期但不理想行为留档)', () {
    test('A 钟快 +10 分钟: A 的旧内容条目 (大 ts) 赢过 B 的新内容条目', () {
      // B 内容更新 (bgmId=2, 真实时间更晚), 但 B 钟慢;
      // A 内容旧 (bgmId=1), A 钟快 10 分钟 → ts 更大 → A 胜。
      // 显式登记: 这是"预期但不理想" — 时钟偏差偏向快钟设备 (无法在客户端
      // 可靠校正); 纠正手段 = 在目标设备重新关联/解除 (产生更大 ts)。
      final aFastClockOldContent = {'k': entry(bgmId: 1, ts: 1000000)};
      final bSlowClockNewContent = {'k': entry(bgmId: 2, ts: 900000)};
      final r = mergeAdultBgmAssoc(
        localEntries: aFastClockOldContent,
        localTombstones: {},
        remoteEntries: bSlowClockNewContent,
        remoteTombstones: {},
      );
      expect(r.entries['k']!['bgmId'], 1, reason: '快钟旧内容赢 — 预期但不理想');
    });

    test('两端同 ts 时收敛不受时钟影响', () {
      final a = {'k': entry(bgmId: 1, ts: 500, name: 'same')};
      final b = {'k': entry(bgmId: 1, ts: 500, name: 'same')};
      final r = mergeAdultBgmAssoc(
        localEntries: a,
        localTombstones: {},
        remoteEntries: b,
        remoteTombstones: {},
      );
      expect(r.stats.conflicted, 0, reason: '同一数据零仲裁');
      expect(r.entries['k']!['bgmId'], 1);
    });
  });

  group('A13 载荷编解码 (A4 通道共用)', () {
    test('encode → decode 往返一致; 顶层未知键忽略', () {
      final payload = encodeAdultBgmAssocPayload(
        entries: {'k': entry(ts: 42)},
        tombstones: {'k2': 43},
        updatedAt: 44,
      );
      final decoded = decodeAdultBgmAssocPayload(payload);
      expect(decoded.updatedAt, 44);
      expect(decoded.entries['k']!['ts'], 42);
      expect(decoded.tombstones['k2'], 43);
      final decoded2 = decodeAdultBgmAssocPayload(
        '{"_extra": 1, "entries": {"k": {"ts": 42}}, "tombstones": {"k2": 43}, "_updatedAt": 44}',
      );
      expect(decoded2.updatedAt, 44);
    });

    test('结构损坏 → 抛 PayloadFormatException (A4.2 中止依据)', () {
      expect(() => decodeAdultBgmAssocPayload('not json'),
          throwsA(isA<AdultBgmAssocPayloadFormatException>()));
      expect(() => decodeAdultBgmAssocPayload('[1,2]'),
          throwsA(isA<AdultBgmAssocPayloadFormatException>()));
      expect(() => decodeAdultBgmAssocPayload('{"entries": 1}'),
          throwsA(isA<AdultBgmAssocPayloadFormatException>()));
      expect(() => decodeAdultBgmAssocPayload('{"entries": {"k": 1}}'),
          throwsA(isA<AdultBgmAssocPayloadFormatException>()));
      expect(() => decodeAdultBgmAssocPayload('{"tombstones": {"k": "x"}}'),
          throwsA(isA<AdultBgmAssocPayloadFormatException>()));
    });
  });
}
