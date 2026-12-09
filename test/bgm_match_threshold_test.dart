// [my新增 B1 20261209] 匹配阈值可配置 — 阈值读取/边界回退 + 纯逻辑裁决
// (三路打分取最大 / 阈值含等号 / 歧义边距 0.08 / 单候选豁免)。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

BgmWebSubject _cand(int id, String name) => BgmWebSubject(id: id, name: name);

void main() {
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_bgm_thresh_test_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    expect(
      directory.uri.pathSegments.where((p) => p.isNotEmpty).last,
      startsWith('kazumi_bgm_thresh_test_'),
    );
    await directory.delete(recursive: true);
  });

  tearDown(() async {
    await GStorage.putSetting(SettingsKeys.bgmMatchThreshold, 0.6);
  });

  group('B1.1 阈值读取与回退', () {
    test('默认 0.6; 合法存储值原样返回', () {
      expect(BgmWebService.readBgmMatchThreshold(), 0.6);
      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, 0.5);
      expect(BgmWebService.readBgmMatchThreshold(), 0.5,
          reason: '0.5 保持旧行为可用');
      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, 0.9);
      expect(BgmWebService.readBgmMatchThreshold(), 0.9);
      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, 0.95);
      expect(BgmWebService.readBgmMatchThreshold(), 0.95, reason: '区间上界含');
    });

    test('越界/NaN/非数字存储值 → 回退默认 0.6 (不抛错)', () {
      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, 0.0);
      expect(BgmWebService.readBgmMatchThreshold(), 0.6, reason: '越界回退');
      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, 1.0);
      expect(BgmWebService.readBgmMatchThreshold(), 0.6);
      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, double.nan);
      expect(BgmWebService.readBgmMatchThreshold(), 0.6);
      // 非数字存储 (raw int): getSetting<double> 类型不符 → 默认
      GStorage.putSettingRaw(SettingsKeys.bgmMatchThreshold, 1);
      expect(BgmWebService.readBgmMatchThreshold(), 0.6);
    });
  });

  group('B1 三路打分', () {
    double sim(String a, String b) =>
        a == b ? 1.0 : (a.isEmpty || b.isEmpty ? 0.0 : 0.3);

    test('三路取最大', () {
      final s = BgmWebService.bgmMatchScore(
        title: 'A',
        nameCn: 'B',
        cleanTitle: 'C',
        candidateName: 'B',
        similarity: sim,
      );
      expect(s, 1.0);
      expect(
        BgmWebService.bgmMatchScore(
          title: 'X',
          nameCn: '',
          cleanTitle: 'X',
          candidateName: 'X',
          similarity: sim,
        ),
        1.0,
      );
    });
  });

  group('B1 判定边界 (阈值含等号 + 歧义边距)', () {
    test('score == threshold 通过 (含等号); threshold - ε 不通过', () {
      final single = [_cand(1, 'a')];
      // 单候选: best=0.6
      final atThreshold = BgmWebService.decideBgmMatch(
        candidates: single,
        scores: const [0.6],
        threshold: 0.6,
      );
      expect(atThreshold.auto, isTrue, reason: '0.6 >= 0.6 含等号');
      final below = BgmWebService.decideBgmMatch(
        candidates: single,
        scores: const [0.599999],
        threshold: 0.6,
      );
      expect(below.auto, isFalse);
      expect(below.best, isNotNull, reason: '未达阈值仍给出最优候选供手动参考');
    });

    test('双候选分差 0.07 (< 0.08) → 歧义进手动队列 (即使达阈值)', () {
      final d = BgmWebService.decideBgmMatch(
        candidates: [_cand(1, 'a'), _cand(2, 'b')],
        scores: const [0.8, 0.73],
        threshold: 0.6,
      );
      expect(d.ambiguous, isTrue);
      expect(d.auto, isFalse, reason: '歧义 → 手动确认队列');
      expect(d.best!.id, 1);
    });

    test('双候选分差 0.09 (>= 0.08) → 自动', () {
      final d = BgmWebService.decideBgmMatch(
        candidates: [_cand(1, 'a'), _cand(2, 'b')],
        scores: const [0.8, 0.71],
        threshold: 0.6,
      );
      expect(d.ambiguous, isFalse);
      expect(d.auto, isTrue);
      expect(d.runnerUpScore, 0.71);
    });

    test('仅 1 个候选 → 歧义豁免, 达阈值即自动', () {
      final d = BgmWebService.decideBgmMatch(
        candidates: [_cand(1, 'a')],
        scores: const [0.6],
        threshold: 0.6,
      );
      expect(d.ambiguous, isFalse);
      expect(d.auto, isTrue);
      expect(d.runnerUpScore, 0.0);
    });

    test('无候选 → 不自动', () {
      final d = BgmWebService.decideBgmMatch(
        candidates: const [],
        scores: const [],
        threshold: 0.6,
      );
      expect(d.best, isNull);
      expect(d.auto, isFalse);
    });

    test('阈值 0.9 → 高标准 (0.85 达 0.6 阈值的候选不再自动)', () {
      final d = BgmWebService.decideBgmMatch(
        candidates: [_cand(1, 'a')],
        scores: const [0.85],
        threshold: 0.9,
      );
      expect(d.auto, isFalse, reason: '0.9 下几乎全进手动队列');
      expect(d.bestScore, 0.85);
    });
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
