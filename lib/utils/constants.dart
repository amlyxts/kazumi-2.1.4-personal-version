import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/services/storage/storage.dart';

class StyleString {
  static const double cardSpace = 8;
  static const double safeSpace = 12;
  static BorderRadius mdRadius = BorderRadius.circular(10);
  static const Radius imgRadius = Radius.circular(12);
  static const double aspectRatio = 16 / 10;
}

const String customAppFontFamily = "MI_Sans_Regular";

/// Opts into the newer Material progress indicator appearance while Flutter
/// still exposes the compatibility flag.
const ProgressIndicatorThemeData progressIndicatorTheme2024 =
    // ignore: deprecated_member_use
    ProgressIndicatorThemeData(year2023: false);

/// Opts into the newer Material slider appearance while Flutter still exposes
/// the compatibility flag.
const SliderThemeData sliderTheme2024 = SliderThemeData(
  // ignore: deprecated_member_use
  year2023: false,
  showValueIndicator: ShowValueIndicator.onDrag,
);

const _pageTransitionBuilders = <TargetPlatform, PageTransitionsBuilder>{
  TargetPlatform.android: CupertinoPageTransitionsBuilder(),
  TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
  TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
  TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
  TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
};

const PageTransitionsTheme pageTransitionsTheme2024 =
    PageTransitionsTheme(builders: _pageTransitionBuilders);

// Applied only to the settings navigator; fullscreen routes use the app theme.
final PageTransitionsTheme settingsPageTransitionsTheme = PageTransitionsTheme(
  builders: {
    ..._pageTransitionBuilders,
    TargetPlatform.linux: const FadeForwardsPageTransitionsBuilder(),
    TargetPlatform.windows: const FadeForwardsPageTransitionsBuilder(),
  },
);

/// Layout breakpoint according to google:
/// https://developer.android.com/develop/ui/compose/layouts/adaptive/use-window-size-classes.
///
/// **It's only a suggestion since not every device meet the breakpoint requirement.
/// You need to build layout with some more judgements.**
///
/// Some example device(portrait) width x height:
///
/// * iPhone SE3: 375 x 667
/// * iPhone 16: 393 x 852
/// * iPad Pro 11-inch: 834 x 1210
/// * HW MATE60 Pro: 387.7 x 836.9
/// * OHOS in floating window: 387.7 x 631.7 or 218.1
class LayoutBreakpoint {
  static const Map<String, double> compact = {'width': 600, 'height': 480};
  static const Map<String, double> medium = {'width': 840, 'height': 900};
}

/// 随机UA列表
const List<String> userAgentsList = [
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36',
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36',
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36',
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36 Edg/141.0.0.0',
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:125.0) Gecko/20100101 Firefox/125.0',
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.1',
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.1 Safari/605.1.15',
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36 Edg/134.0.0.0',
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36 Edg/136.0.0.0',
];

/// 随机HTTP请求头accept-language字段列表
const List<String> acceptLanguageList = [
  'zh-CN,zh;q=0.9',
  'zh-CN,zh;q=0.9,en;q=0.8,en-GB;q=0.7,en-US;q=0.6',
  'zh-CN,zh-TW;q=0.9,zh;q=0.8,en-US;q=0.7,en;q=0.6',
];

/// Bangumi API 文档要求的UA格式
Map<String, String> bangumiHTTPHeader = {
  'user-agent':
      'Predidit/Kazumi/${ApiEndpoints.version} (Android) (https://github.com/Predidit/Kazumi)',
  'referer': '',
  'content-type': 'application/json'
};

/// 可选硬件解码器
const Map<String, String> hardwareDecodersList = {
  'auto': '启用任意可用解码器',
  'auto-safe': '启用最佳解码器',
  'auto-copy': '启用带拷贝功能的最佳解码器',
  'd3d11va': 'DirectX11 (windows8 及以上)',
  'd3d11va-copy': 'DirectX11 (windows8 及以上) (非直通)',
  'videotoolbox': 'VideoToolbox (macOS / iOS)',
  'videotoolbox-copy': 'VideoToolbox (macOS / iOS) (非直通)',
  'vaapi': 'VAAPI (Linux)',
  'vaapi-copy': 'VAAPI (Linux) (非直通)',
  'nvdec': 'NVDEC (NVIDIA独占)',
  'nvdec-copy': 'NVDEC (NVIDIA独占) (非直通)',
  'drm': 'DRM (Linux)',
  'drm-copy': 'DRM (Linux) (非直通)',
  'vulkan': 'Vulkan (全平台) (实验性)',
  'vulkan-copy': 'Vulkan (全平台) (实验性) (非直通)',
  'dxva2': 'DXVA2 (Windows7 及以上)',
  'dxva2-copy': 'DXVA2 (Windows7 及以上) (非直通)',
  'vdpau': 'VDPAU (Linux)',
  'vdpau-copy': 'VDPAU (Linux) (非直通)',
  'mediacodec': 'MediaCodec (Android)',
  'mediacodec-copy': 'MediaCodec (Android) (非直通)',
  'cuda': 'CUDA (NVIDIA独占) (过时)',
  'cuda-copy': 'CUDA (NVIDIA独占) (过时) (非直通)',
  'crystalhd': 'CrystalHD (全平台) (过时)',
  'rkmpp': 'Rockchip MPP (仅部分Rockchip芯片)',
};

/// [my修复 F14 20261128] 平台专属硬件解码器归属（审查 P2-6：iOS 可选
/// d3d11va 等无关条目）。通用条目（auto 系列/全平台）不在表内。
const Map<String, Set<String>> _decoderPlatformSpecific = {
  'd3d11va': {'windows'},
  'd3d11va-copy': {'windows'},
  'dxva2': {'windows'},
  'dxva2-copy': {'windows'},
  'videotoolbox': {'macos', 'ios'},
  'videotoolbox-copy': {'macos', 'ios'},
  'vaapi': {'linux'},
  'vaapi-copy': {'linux'},
  'vdpau': {'linux'},
  'vdpau-copy': {'linux'},
  'drm': {'linux'},
  'drm-copy': {'linux'},
  'nvdec': {'windows', 'linux'},
  'nvdec-copy': {'windows', 'linux'},
  'cuda': {'windows', 'linux'},
  'cuda-copy': {'windows', 'linux'},
  'mediacodec': {'android'},
  'mediacodec-copy': {'android'},
  'rkmpp': {'android', 'linux'},
};

/// 按当前平台裁剪的可选硬件解码器（展示用）。存储键不受影响——已保存的
/// 跨平台值依旧合法（mpv 侧不受支持即回退软解），仅列表展示按平台收敛。
Map<String, String> hardwareDecodersListForPlatform() {
  final isWindows = Platform.isWindows;
  final isMacos = Platform.isMacOS;
  final isIos = Platform.isIOS;
  final isAndroid = Platform.isAndroid;
  final isLinux = Platform.isLinux;
  return {
    for (final e in hardwareDecodersList.entries)
      if (switch (_decoderPlatformSpecific[e.key]) {
        null => true, // 通用条目 (auto 系列/vulkan/crystalhd)
        final platforms =>
          (platforms.contains('windows') && isWindows) ||
              (platforms.contains('macos') && isMacos) ||
              (platforms.contains('ios') && isIos) ||
              (platforms.contains('android') && isAndroid) ||
              (platforms.contains('linux') && isLinux),
      })
        e.key: e.value,
  };
}

/// Android 可选视频渲染器
const Map<String, String> androidVideoRenderersList = {
  'auto': '自动选择',
  'gpu': '基于 OpenGL, 通用和稳健的选项',
  'gpu-next': '基于 Vulkan, 在新设备上表现最好',
  'mediacodec_embed': '功耗最低，不支持超分辨率',
};

/// 超分辨率滤镜
const List<String> mpvAnime4KShaders = [
  'Anime4K_Clamp_Highlights.glsl',
  'Anime4K_Restore_CNN_VL.glsl',
  'Anime4K_Upscale_CNN_x2_VL.glsl',
  'Anime4K_AutoDownscalePre_x2.glsl',
  'Anime4K_AutoDownscalePre_x4.glsl',
  'Anime4K_Upscale_CNN_x2_M.glsl'
];

/// 超分辨率滤镜 (轻量)
/// [my修复] 对齐官方 Mode B 完整链 (Clamp → Restore_Soft_M → Upscale_M →
/// AutoDown×2 → Upscale_M): 原组合 (Restore_M+Restore_S 连跑 + M/S 混插)
/// 非官方配方, 双重修复过度平滑致线稿发糊
const List<String> mpvAnime4KShadersLite = [
  'Anime4K_Clamp_Highlights.glsl',
  'Anime4K_Restore_CNN_Soft_M.glsl',
  'Anime4K_Upscale_CNN_x2_M.glsl',
  'Anime4K_AutoDownscalePre_x2.glsl',
  'Anime4K_AutoDownscalePre_x4.glsl',
  'Anime4K_Upscale_CNN_x2_M.glsl'
];

/// FSRCNNX 实拍超分着色器
const List<String> mpvFSRCNNXShadersLite = ['FSRCNNX_x2_8_0_4_1.glsl'];
const List<String> mpvFSRCNNXShaders = ['FSRCNNX_x2_16_0_4_1.glsl'];

// [my修改] ArtCNN: 专为动漫线稿训练的 CNN 超分 (2024+ 社区新秀, 线稿干净度
// 超过 Anime4K v4 / FSRCNNX), x2 放大后由 mpv 缩放至屏幕分辨率。
// C4F32 = 高精度权重档, 建议 GTX 1660 / RX 6600 级以上, 1080p 输出中档卡即可流畅。
const List<String> mpvArtCNNShaders = ['ArtCNN_C4F32.glsl'];

/// [my修改] 画质增强三件套 (agyild/Shiandow 系): KrigBilateral 色度升采样 +
/// SSimSuperRes 感知超分 (比 FSRCNNX 少振铃) + SSimDownscaler 高质量降采样。
/// 组合对老番/颗粒源友好, 均为 hook 型着色器, 中档 GPU 可流畅运行。
const List<String> mpvEnhanceShaders = [
  'KrigBilateral.glsl',
  'SSimSuperRes.glsl',
  'SSimDownscaler.glsl',
];

// [my修改] 本地视频体系仅桌面端可用，iOS/Android 移动端不提供该功能
final bool kSupportsLocalVideo = !(Platform.isAndroid || Platform.isIOS);

// [my修改] 超分在 iOS 上禁用: Anime4K CNN 需 compute shader, iOS GLES 路径
// 跑不动; FSRCNNX 高负载在 A 系芯片掉帧 (实机反馈效率档也卡)。入口隐藏 +
// 启动强制 off, mpv 不再加载任何超分着色器。
final bool kDisableSuperResolution = Platform.isIOS;

// [my修改] 验证码 OCR 自动识别 iOS 启用 (20261120): 外部 OCR 渠道为用户
// 配置的 HTTP API, iOS 可用; 移动端 WebView 截图链待实机验证 — OCR 失效
// 时回落弹窗手输 (source_captcha_flow 既有结构: 手输面板为基线, 最多
// 自动 3 张后交回手输焦点), 与桌面行为一致。
final bool kDisableCaptchaOcr = false;

// [my修改] 去色带 deband 在 iOS 上禁用 (开关随超分设置页一并隐藏, 此门控
// 防存量配置在启动时生效), 低清片源色带交给源站画质本身。
final bool kDisablePlayerDeband = Platform.isIOS;

/// [my修改] R18 相关页签 (源直连搜索 / 里番收藏) 显隐: 平台基线
/// (iOS 默认仅表番, 桌面默认全开) + 用户设置覆盖 (showAdultTabs,
/// 未写入时回退平台基线, 写入后恒用显式值), 改动重启生效。数据层
/// 不受影响: 里番收藏经 WebDAV 同步在库, 只是不展示入口; 追番视图
/// 本就过滤 section=1。getter 兜底: 设置框未初始化 (单测/极早期
/// 访问) 时回退平台基线。
bool get kSupportsR18Tabs {
  try {
    final raw = GStorage.getSettingRaw(SettingsKeys.showAdultTabs);
    return raw ?? !Platform.isIOS;
  } catch (_) {
    return !Platform.isIOS;
  }
}

/// [my修改] 播放器外挂字幕/双语同显菜单仅非 iOS 平台 — 字幕功能服务于
/// 本地文件日语学习场景 (kitsunekko 日字), iOS 端不提供入口。
final bool kSupportsExternalSubtitles = !Platform.isIOS;

/// [my修改] 超分档位仅非 iOS — mpv 着色器在 iOS Metal 后端实测卡顿
/// (且多数档位静默不生效), iOS 锁定关闭避免选了白费电。
final bool kSupportsSuperResolution = !Platform.isIOS;

// [my修改] 本地视频在历史记录中使用的虚拟插件名（adapterName），
// 非空才能让 canRecord 为 true、进度得以持久化。
const String localVideoPluginName = 'local';

/// [my新增] 测试实例标签 — 仅 build_test.bat 传
/// `--dart-define=KAZUMI_INSTANCE_LABEL=[test]` 时非空，用于把窗口标题与
/// 托盘提示和正式版区分开（同机双开时一眼分辨）。正式构建不传 → 空串，
/// 行为与上游一致。
const String kInstanceLabel =
    String.fromEnvironment('KAZUMI_INSTANCE_LABEL');

/// [my修改] 本地视频支持的视频扩展名与外挂字幕扩展名
const List<String> localVideoExtensions = [
  'mp4', 'mkv', 'avi', 'mov', 'wmv', 'flv', 'ts', 'm2ts', 'webm', 'm4v', 'rmvb'
];

const List<String> localSubtitleExtensions = ['srt', 'ass', 'ssa', 'vtt', 'sub'];

/// 可选播放倍速
const List<double> defaultPlaySpeedList = [
  16.0,
  8.0,
  5.0,
  4.0,
  3.0,
  2.5,
  2.0,
  1.75,
  1.5,
  1.25,
  1.0,
  0.75,
  0.5,
];

/// 距视频结尾在此阈值内视为"已看完"：
/// 保存历史时进度归零，续播起点落在其中时从头播放
const Duration nearEndWatchedThreshold = Duration(seconds: 5);

const String danmakuOnSvg = '''
    <svg xmlns="http://www.w3.org/2000/svg" data-pointer="none" viewBox="0 0 24 24">
      <path fill="#FFFFFF" fill-rule="evenodd" d="M11.989 4.828c-.47 0-.975.004-1.515.012l-1.71-2.566a1.008 1.008 0 0 0-1.678 1.118l.999 1.5c-.681.018-1.403.04-2.164.068a4.013 4.013 0 0 0-3.83 3.44c-.165 1.15-.245 2.545-.245 4.185 0 1.965.115 3.67.35 5.116a4.012 4.012 0 0 0 3.763 3.363l.906.046c1.205.063 1.808.095 3.607.095a.988.988 0 0 0 0-1.975c-1.758 0-2.339-.03-3.501-.092l-.915-.047a2.037 2.037 0 0 1-1.91-1.708c-.216-1.324-.325-2.924-.325-4.798 0-1.563.076-2.864.225-3.904.14-.977.96-1.713 1.945-1.747 2.444-.087 4.465-.13 6.063-.131 1.598 0 3.62.044 6.064.13.96.034 1.71.81 1.855 1.814.075.524.113 1.962.141 3.065v.002c.01.342.017.65.025.88a.987.987 0 1 0 1.974-.068c-.008-.226-.016-.523-.025-.856v-.027c-.03-1.118-.073-2.663-.16-3.276-.273-1.906-1.783-3.438-3.74-3.507-.9-.032-1.743-.058-2.531-.078l1.05-1.46a1.008 1.008 0 0 0-1.638-1.177l-1.862 2.59c-.38-.004-.744-.007-1.088-.007h-.13Zm.521 4.775h-1.32v4.631h2.222v.847h-2.618v1.078h2.618l.003.678c.36.026.714.163 1.01.407h.11v-1.085h2.694v-1.078h-2.695v-.847H16.8v-4.63h-1.276a8.59 8.59 0 0 0 .748-1.42L15.183 7.8a14.232 14.232 0 0 1-.814 1.804h-1.518l.693-.308a8.862 8.862 0 0 0-.814-1.408l-1.045.352c.297.396.572.847.825 1.364Zm-4.18 3.564.154-1.485h1.98V8.294h-3.2v.98H9.33v1.43H7.472l-.308 3.453h2.277c0 1.166-.044 1.925-.12 2.277-.078.352-.386.528-.936.528-.308 0-.616-.022-.902-.055l.297 1.067.062.005c.285.02.551.04.818.04 1.001-.067 1.562-.419 1.694-1.057.11-.638.176-1.903.176-3.795h-2.2Zm7.458.11v-.858h-1.254v.858h1.254Zm-2.376-.858v.858h-1.199v-.858h1.2Zm-1.199-.946h1.2v-.902h-1.2v.902Zm2.321 0v-.902h1.254v.902h-1.254Z" clip-rule="evenodd"/>
      <path fill="#00AEEC" fill-rule="evenodd" d="M22.846 14.627a1 1 0 0 0-1.412.075l-5.091 5.703-2.216-2.275-.097-.086-.008-.005a1 1 0 0 0-1.322 1.493l2.963 3.041.093.083.007.005a1 1 0 0 0 1.354-.124l5.81-6.505.08-.102.005-.008a1 1 0 0 0-.166-1.295Z" clip-rule="evenodd"/>
    </svg>
    ''';

/// 可选播放器日志等级
/// LogLevel 0: 错误 1: 警告 2: 简略 3: 详细 4: 调试（隐藏） 5: 全部（隐藏）
const Map<int, String> playerLogLevelMap = {
  0: "错误",
  1: "警告",
  2: "简略",
  3: "详细",
  // 以下两个级别被MPV官方支持，但是输出内容过于冗长，暂时隐藏
  // 4: "调试",
  // 5: "全部",
};

final List<String> defaultAnimeTags = const [
  '日常',
  '原创',
  '校园',
  '搞笑',
  '奇幻',
  '百合',
  '恋爱',
  '悬疑',
  '热血',
  '后宫',
  '机战',
  '轻改',
  '偶像',
  '治愈',
  '异世界',
];

// 播放器默认快捷键
final Map<String, List<String>> defaultShortcuts = const {
  'playorpause': [' '],
  'forward': ['Arrow Right'],
  'rewind': ['Arrow Left'],
  'next': ['N'],
  'prev': ['P'],
  'volumeup': ['Arrow Up'],
  'volumedown': ['Arrow Down'],
  'togglemute': ['M'],
  'fullscreen': ['F'],
  'exitfullscreen': ['Escape'],
  'toggledanmaku': ['D'],
  'screenshot': ['S'],
  'skip': ['K'],
  'speed1': ['1'],
  'speed2': ['2'],
  'speed3': ['3'],
  'speedup': ['X'],
  'speeddown': ['Z'],
};

// 键位别名
final Map<String, String> keyAliases = {
  ' ': '空格',
  'Arrow Up': '↑',
  'Arrow Down': '↓',
  'Arrow Left': '←',
  'Arrow Right': '→',
  'Enter': '回车',
  'Tab': 'Tab',
  'Escape': 'Esc',
  'Backspace': '退格',
};

//功能中文名对应
final Map<String, String> shortcutsChineseName = {
  'playorpause': '播放 / 暂停',
  'forward': '快进 / 长按倍速',
  'rewind': '快退',
  'next': '下一集',
  'prev': '上一集',
  'volumeup': '音量加',
  'volumedown': '音量减',
  'togglemute': '静音',
  'fullscreen': '全屏',
  'exitfullscreen': '退出全屏',
  'toggledanmaku': '弹幕开关',
  'screenshot': '截图',
  'skip': '跳过',
  'speed1': '倍速：1x',
  'speed2': '倍速：2x',
  'speed3': '倍速：3x',
  'speedup': '倍速加',
  'speeddown': '倍速减',
};
