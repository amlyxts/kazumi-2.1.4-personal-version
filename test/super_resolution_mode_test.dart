import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/pages/player/controller/player_super_resolution.dart';

// [my修复] 超分档位回退上游三档后的迁移验证 (闲时任务 2026-12-07):
// 枚举只剩 off/efficiency/quality; 旧自加档位存档 (4/5/6/7) 读档时
// 自动映射到效率/质量档, 不丢用户设置; 未知值回关闭。
void main() {
  group('SuperResolutionMode 档位迁移', () {
    test('上游三档 storageValue 保持不变', () {
      expect(SuperResolutionMode.off.storageValue, 1);
      expect(SuperResolutionMode.efficiency.storageValue, 2);
      expect(SuperResolutionMode.quality.storageValue, 3);
    });

    test('1/2/3 → off/efficiency/quality 原样读取', () {
      expect(SuperResolutionMode.fromStorageValue(1),
          SuperResolutionMode.off);
      expect(SuperResolutionMode.fromStorageValue(2),
          SuperResolutionMode.efficiency);
      expect(SuperResolutionMode.fromStorageValue(3),
          SuperResolutionMode.quality);
    });

    test('旧档 4 (FSRCNNX 效率) → efficiency', () {
      expect(SuperResolutionMode.fromStorageValue(4),
          SuperResolutionMode.efficiency);
    });

    test('旧档 5/6/7 (FSRCNNX 质量/ArtCNN/画质增强) → quality', () {
      expect(SuperResolutionMode.fromStorageValue(5),
          SuperResolutionMode.quality);
      expect(SuperResolutionMode.fromStorageValue(6),
          SuperResolutionMode.quality);
      expect(SuperResolutionMode.fromStorageValue(7),
          SuperResolutionMode.quality);
    });

    test('未知值 (0/99/-1) → off', () {
      expect(SuperResolutionMode.fromStorageValue(0), SuperResolutionMode.off);
      expect(
          SuperResolutionMode.fromStorageValue(99), SuperResolutionMode.off);
      expect(
          SuperResolutionMode.fromStorageValue(-1), SuperResolutionMode.off);
    });

    test('枚举只剩 3 个档位', () {
      expect(SuperResolutionMode.values.length, 3);
      expect(
        SuperResolutionMode.values.map((m) => m.name).toSet(),
        {'off', 'efficiency', 'quality'},
      );
    });

    test('文案对齐上游 2.4.8 三档', () {
      expect(SuperResolutionMode.off.label, '关闭');
      expect(SuperResolutionMode.efficiency.label, '效率档');
      expect(SuperResolutionMode.quality.label, '质量档');
      expect(SuperResolutionMode.efficiency.description, contains('Anime4K'));
      expect(SuperResolutionMode.quality.description, contains('Anime4K'));
    });
  });
}
