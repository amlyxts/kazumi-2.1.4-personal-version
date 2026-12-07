import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/pages/player/controller/player_super_resolution.dart';
import 'package:kazumi/utils/constants.dart';

// [my修复] 超分档位回退上游三档后的迁移验证 (闲时任务 2026-12-07):
// 枚举只剩 off/efficiency/quality; 旧自加档位存档 (4/5/6/7) 读档时
// 自动映射到效率/质量档, 不丢用户设置; 未知值回关闭。
// [my新增 20261208] 2.4.9 计算着色器扩展 (闲时任务 S7): SuperResolutionShader
// 枚举/回落、六条链常量断言 (§5.3)、桌面/Mobile compute 映射 (§5.4)、
// 链引用资产存在 (§5.7 前半)、三档能力不回退 (§5.10)。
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

  group('SuperResolutionShader 枚举与回落 (§5.5)', () {
    test('storageValue: fragment=1, compute=2', () {
      expect(SuperResolutionShader.fragment.storageValue, 1);
      expect(SuperResolutionShader.compute.storageValue, 2);
    });

    test('fromStorageValue 正常读取', () {
      expect(SuperResolutionShader.fromStorageValue(1),
          SuperResolutionShader.fragment);
      expect(SuperResolutionShader.fromStorageValue(2),
          SuperResolutionShader.compute);
    });

    test('未知设置值 (99/0/-1) 安全回落 fragment', () {
      expect(SuperResolutionShader.fromStorageValue(99),
          SuperResolutionShader.fragment);
      expect(SuperResolutionShader.fromStorageValue(0),
          SuperResolutionShader.fragment);
      expect(SuperResolutionShader.fromStorageValue(-1),
          SuperResolutionShader.fragment);
    });

    test('测试宿主 (Windows) selectable=true 且枚举两项齐全', () {
      // dart:io Platform 不可 mock: 本断言绑定宿主平台 (CI/本机均 Windows)。
      // iOS/macOS 行为以代码审查为准: selectable = Windows||Linux||Android,
      // fromStorageValue 对 !selectable 平台直接回落 fragment,
      // 见报告 S7 小节; 不为注入改源码 (§5.6)。
      expect(Platform.isWindows, isTrue);
      expect(SuperResolutionShader.selectable, isTrue);
      expect(SuperResolutionShader.values.length, 2);
    });

    test('文案对齐上游', () {
      expect(SuperResolutionShader.fragment.label, '片段着色器');
      expect(SuperResolutionShader.compute.label, '计算着色器');
    });
  });

  group('片段链常量 (upstream-2.4.9 简化链 §5.3)', () {
    test('质量链 = Clamp + Restore_CNN_VL', () {
      expect(mpvAnime4KShaders, [
        'Anime4K_Clamp_Highlights.glsl',
        'Anime4K_Restore_CNN_VL.glsl',
      ]);
    });

    test('效率链 = Clamp + Restore_CNN_M + Restore_CNN_S', () {
      expect(mpvAnime4KShadersLite, [
        'Anime4K_Clamp_Highlights.glsl',
        'Anime4K_Restore_CNN_M.glsl',
        'Anime4K_Restore_CNN_S.glsl',
      ]);
    });
  });

  group('计算链常量 (桌面/Mobile 变体映射 §5.4)', () {
    test('桌面 Compute 质量链 = Clamp + VL_Compute', () {
      expect(mpvAnime4KShadersCompute, [
        'Anime4K_Clamp_Highlights.glsl',
        'Anime4K_Restore_CNN_VL_Compute.glsl',
      ]);
    });

    test('桌面 Compute 效率链 = Clamp + M_Compute + S_Compute', () {
      expect(mpvAnime4KShadersLiteCompute, [
        'Anime4K_Clamp_Highlights.glsl',
        'Anime4K_Restore_CNN_M_Compute.glsl',
        'Anime4K_Restore_CNN_S_Compute.glsl',
      ]);
    });

    test('Android Mobile Compute 质量链 = Clamp + VL_Compute_Mobile', () {
      expect(mpvAnime4KShadersComputeMobile, [
        'Anime4K_Clamp_Highlights.glsl',
        'Anime4K_Restore_CNN_VL_Compute_Mobile.glsl',
      ]);
    });

    test('Android Mobile Compute 效率链 = Clamp + M/S_Compute_Mobile', () {
      expect(mpvAnime4KShadersLiteComputeMobile, [
        'Anime4K_Clamp_Highlights.glsl',
        'Anime4K_Restore_CNN_M_Compute_Mobile.glsl',
        'Anime4K_Restore_CNN_S_Compute_Mobile.glsl',
      ]);
    });

    test('效率与质量计算链互不相同', () {
      expect(
        mpvAnime4KShadersLiteCompute.join(','),
        isNot(mpvAnime4KShadersCompute.join(',')),
      );
    });
  });

  group('链引用的资产文件存在 (§5.7 前半)', () {
    const assetDir = 'assets/shaders';
    final allChains = [
      mpvAnime4KShaders,
      mpvAnime4KShadersLite,
      mpvAnime4KShadersCompute,
      mpvAnime4KShadersLiteCompute,
      mpvAnime4KShadersComputeMobile,
      mpvAnime4KShadersLiteComputeMobile,
    ];

    Set<String> assetFileNames() {
      return Directory(assetDir).listSync().map((e) {
        return e.path.replaceAll('\\', '/').split('/').last;
      }).toSet();
    }

    test('六条链引用的每个 glsl 都在 assets/shaders/ 下', () {
      for (final chain in allChains) {
        for (final file in chain) {
          expect(File('$assetDir/$file').existsSync(), isTrue,
              reason: '$assetDir/$file 缺失');
        }
      }
    });

    test('6 个 Compute 资产就位 (3 桌面 + 3 Mobile)', () {
      final files = assetFileNames();
      const computeFiles = [
        'Anime4K_Restore_CNN_M_Compute.glsl',
        'Anime4K_Restore_CNN_S_Compute.glsl',
        'Anime4K_Restore_CNN_VL_Compute.glsl',
        'Anime4K_Restore_CNN_M_Compute_Mobile.glsl',
        'Anime4K_Restore_CNN_S_Compute_Mobile.glsl',
        'Anime4K_Restore_CNN_VL_Compute_Mobile.glsl',
      ];
      for (final f in computeFiles) {
        expect(files.contains(f), isTrue, reason: '$f 缺失');
      }
    });

    test('已删除旧 shader 不在资产目录', () {
      final files = assetFileNames();
      const removed = [
        'Anime4K_Upscale_CNN_x2_VL.glsl',
        'Anime4K_Upscale_CNN_x2_M.glsl',
        'Anime4K_AutoDownscalePre_x2.glsl',
        'Anime4K_AutoDownscalePre_x4.glsl',
        'Anime4K_Restore_CNN_Soft_M.glsl',
      ];
      for (final f in removed) {
        expect(files.contains(f), isFalse, reason: '$f 应已删除');
      }
    });
  });
}
