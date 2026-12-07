import 'dart:io';

enum SuperResolutionMode {
  off(
    storageValue: 1,
    label: '关闭',
    description: '默认禁用超分辨率',
  ),
  // [my修复] 档位回退上游三档 (2.4.8): 删除自加 ArtCNN / FSRCNNX×2 /
  // 画质增强, 文案对齐上游; storageValue 保持上游编号, 旧档位读档时迁移。
  efficiency(
    storageValue: 2,
    label: '效率档',
    description: 'Anime4K S/M 模型，开销较低',
  ),
  quality(
    storageValue: 3,
    label: '质量档',
    description: 'Anime4K VL 模型，需要较强图形性能',
  );

  const SuperResolutionMode({
    required this.storageValue,
    required this.label,
    required this.description,
  });

  final int storageValue;
  final String label;
  final String description;

  static SuperResolutionMode fromStorageValue(int value) {
    // [my修复] 旧自加档位迁移: 4 (FSRCNNX 效率) → 效率档;
    // 5/6/7 (FSRCNNX 质量 / ArtCNN / 画质增强) → 质量档; 未知值 → 关闭。
    switch (value) {
      case 1:
        return SuperResolutionMode.off;
      case 2:
        return SuperResolutionMode.efficiency;
      case 3:
        return SuperResolutionMode.quality;
      case 4:
        return SuperResolutionMode.efficiency;
      case 5:
      case 6:
      case 7:
        return SuperResolutionMode.quality;
      default:
        return SuperResolutionMode.off;
    }
  }
}

// [my新增] 移植上游 2.4.8 计算着色器: 超分着色器类型 (片段/计算)。
// 计算着色器画面与原版一致, 通常更快; 仅 Windows/Linux/Android 可选
// (2.4.9 加入 Android)。
enum SuperResolutionShader {
  fragment(
    storageValue: 1,
    label: '片段着色器',
    description: 'Anime4K 原版，兼容性最好',
  ),
  compute(
    storageValue: 2,
    label: '计算着色器',
    description: '画面与原版一致，通常更快',
  );

  const SuperResolutionShader({
    required this.storageValue,
    required this.label,
    required this.description,
  });

  final int storageValue;
  final String label;
  final String description;

  /// Compute variants are offered on Windows, Linux, and Android.
  static bool get selectable =>
      Platform.isWindows || Platform.isLinux || Platform.isAndroid;

  static SuperResolutionShader fromStorageValue(int value) {
    if (!selectable) {
      return SuperResolutionShader.fragment;
    }
    return SuperResolutionShader.values.firstWhere(
      (shader) => shader.storageValue == value,
      orElse: () => SuperResolutionShader.fragment,
    );
  }
}
