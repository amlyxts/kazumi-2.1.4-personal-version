import 'package:kazumi/services/player/syncplay_endpoint.dart';

enum SettingGroup {
  player,
  danmaku,
  theme,
  interface,
  proxy,
  webdav,
  download,
  bangumi,
  collect,
  sync,
  update,
  misc,
}

class SettingContext {
  const SettingContext({this.compactLayout = false});

  final bool compactLayout;
}

class SettingKey<T> {
  const SettingKey(
    this.name,
    this.defaultValue, {
    required this.group,
    this.defaultResolver,
  });

  final String name;
  final T defaultValue;
  final SettingGroup group;
  final T Function(SettingContext context)? defaultResolver;

  T resolveDefault(SettingContext context) {
    return defaultResolver?.call(context) ?? defaultValue;
  }
}

// Add new settings here. SettingsKeys is the public typed registry used by
// callers; new keys can use literal string names directly.
class SettingsKeys {
  static const hAenable = SettingKey<bool>(
    _SettingBoxKey.hAenable,
    true,
    group: SettingGroup.player,
  );
  static const hardwareDecoder = SettingKey<String>(
    _SettingBoxKey.hardwareDecoder,
    'auto-safe',
    group: SettingGroup.player,
  );
  static const searchEnhanceEnable = SettingKey<bool>(
    _SettingBoxKey.searchEnhanceEnable,
    true,
    group: SettingGroup.misc,
  );
  static const autoUpdate = SettingKey<bool>(
    _SettingBoxKey.autoUpdate,
    true,
    group: SettingGroup.update,
  );
  static const checkPluginUpdateOnStartup = SettingKey<bool>(
    'checkPluginUpdateOnStartup',
    true,
    group: SettingGroup.update,
  );
  static const alwaysOntop = SettingKey<bool>(
    _SettingBoxKey.alwaysOntop,
    false,
    group: SettingGroup.misc,
  );
  static const defaultPlaySpeed = SettingKey<double>(
    _SettingBoxKey.defaultPlaySpeed,
    1.0,
    group: SettingGroup.player,
  );
  static const defaultShortcutForwardPlaySpeed = SettingKey<double>(
    _SettingBoxKey.defaultShortcutForwardPlaySpeed,
    2.0,
    group: SettingGroup.player,
  );
  static const defaultAspectRatioType = SettingKey<int>(
    _SettingBoxKey.defaultAspectRatioType,
    1,
    group: SettingGroup.player,
  );
  static const buttonSkipTime = SettingKey<int>(
    _SettingBoxKey.buttonSkipTime,
    80,
    group: SettingGroup.player,
  );
  static const arrowKeySkipTime = SettingKey<int>(
    _SettingBoxKey.arrowKeySkipTime,
    10,
    group: SettingGroup.player,
  );
  // [my新增] 自动跳过片头片尾: 社区数据源 (aniskip) 无数据时回退手动秒数。
  // 总开关默认关 (尊重用户); 秒数 0 = 不跳。
  static const autoSkipOpEd = SettingKey<bool>(
    'autoSkipOpEd',
    false,
    group: SettingGroup.player,
  );
  static const autoSkipOpManualSeconds = SettingKey<int>(
    'autoSkipOpManualSeconds',
    0,
    group: SettingGroup.player,
  );
  static const autoSkipEdManualSeconds = SettingKey<int>(
    'autoSkipEdManualSeconds',
    0,
    group: SettingGroup.player,
  );

  /// [my新增] 跳过数据源镜像 (自建 frp 反代, iOS 无代理环境用): base 形如
  /// http://host:31033, token 为镜像校验头; 两键不注册 all → 不云同步
  /// (镜像地址含家网拓扑属个人隐私)。留空 = 默认直连/走代理。
  static const skipMirrorBase = SettingKey<String>(
    'skipMirrorBase',
    '',
    group: SettingGroup.player,
  );
  static const skipMirrorToken = SettingKey<String>(
    'skipMirrorToken',
    '',
    group: SettingGroup.player,
  );

  /// [my新增] 跳过区间错标黑名单 (SkipTimeService 用, JSON: skipId → 元数据;
  /// 非用户设置, 派生数据; 不注册 all → 不云同步)
  static const skipBlacklist = SettingKey<String>(
    'skipBlacklist',
    '',
    group: SettingGroup.player,
  );

  /// bgm 原名 → MAL id 映射持久缓存 (SkipTimeService 用, 每番一条; 非用户
  /// 设置, 派生数据; 不注册 all → 不云同步)
  static const skipTimeIdMap = SettingKey<String>(
    'skipTimeIdMap',
    '',
    group: SettingGroup.player,
  );

  /// [my新增] 封面自然比例持久缓存 (瀑布流档, url → w/h): 首次进页逐卡
  /// 解析会有可感跳动, 持久化后二次进页按存值直接首建。派生数据, 不注册
  /// all → 不云同步。
  static const collectCoverRatioCache = SettingKey<String>(
    'collectCoverRatioCache',
    '',
    group: SettingGroup.collect,
  );
  static const danmakuEnhance = SettingKey<bool>(
    _SettingBoxKey.danmakuEnhance,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuBorder = SettingKey<bool>(
    _SettingBoxKey.danmakuBorder,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuBorderSize = SettingKey<double>(
    _SettingBoxKey.danmakuBorderSize,
    1.5,
    group: SettingGroup.danmaku,
  );
  static const danmakuOpacity = SettingKey<double>(
    _SettingBoxKey.danmakuOpacity,
    1.0,
    group: SettingGroup.danmaku,
  );
  static final danmakuFontSize = SettingKey<double>(
    _SettingBoxKey.danmakuFontSize,
    25.0,
    group: SettingGroup.danmaku,
    defaultResolver: (context) => context.compactLayout ? 16.0 : 25.0,
  );
  static const danmakuTop = SettingKey<bool>(
    _SettingBoxKey.danmakuTop,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuScroll = SettingKey<bool>(
    _SettingBoxKey.danmakuScroll,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuBottom = SettingKey<bool>(
    _SettingBoxKey.danmakuBottom,
    false,
    group: SettingGroup.danmaku,
  );
  static const danmakuMassive = SettingKey<bool>(
    _SettingBoxKey.danmakuMassive,
    false,
    group: SettingGroup.danmaku,
  );
  static const danmakuDeduplication = SettingKey<bool>(
    _SettingBoxKey.danmakuDeduplication,
    false,
    group: SettingGroup.danmaku,
  );
  static const danmakuChConvert = SettingKey<int>(
    'danmakuChConvert',
    0,
    group: SettingGroup.danmaku,
  );
  static const danmakuArea = SettingKey<double>(
    _SettingBoxKey.danmakuArea,
    1.0,
    group: SettingGroup.danmaku,
  );
  static const danmakuColor = SettingKey<bool>(
    _SettingBoxKey.danmakuColor,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuDuration = SettingKey<double>(
    _SettingBoxKey.danmakuDuration,
    8.0,
    group: SettingGroup.danmaku,
  );
  static const danmakuLineHeight = SettingKey<double>(
    _SettingBoxKey.danmakuLineHeight,
    1.6,
    group: SettingGroup.danmaku,
  );
  static const danmakuTimeOffset = SettingKey<double>(
    _SettingBoxKey.danmakuTimeOffset,
    0.0,
    group: SettingGroup.danmaku,
  );
  static const danmakuEnabledByDefault = SettingKey<bool>(
    _SettingBoxKey.danmakuEnabledByDefault,
    false,
    group: SettingGroup.danmaku,
  );
  static const danmakuBiliBiliSource = SettingKey<bool>(
    _SettingBoxKey.danmakuBiliBiliSource,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuGamerSource = SettingKey<bool>(
    _SettingBoxKey.danmakuGamerSource,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuDanDanSource = SettingKey<bool>(
    _SettingBoxKey.danmakuDanDanSource,
    true,
    group: SettingGroup.danmaku,
  );
  static const danmakuFontWeight = SettingKey<int>(
    _SettingBoxKey.danmakuFontWeight,
    4,
    group: SettingGroup.danmaku,
  );
  static const danmakuFollowSpeed = SettingKey<bool>(
    _SettingBoxKey.danmakuFollowSpeed,
    true,
    group: SettingGroup.danmaku,
  );
  static const themeMode = SettingKey<String>(
    _SettingBoxKey.themeMode,
    'system',
    group: SettingGroup.theme,
  );
  static const themeColor = SettingKey<String>(
    _SettingBoxKey.themeColor,
    'default',
    group: SettingGroup.theme,
  );
  static const privateMode = SettingKey<bool>(
    _SettingBoxKey.privateMode,
    false,
    group: SettingGroup.player,
  );
  static const autoPlay = SettingKey<bool>(
    _SettingBoxKey.autoPlay,
    true,
    group: SettingGroup.player,
  );
  static const autoPlayNext = SettingKey<bool>(
    _SettingBoxKey.autoPlayNext,
    true,
    group: SettingGroup.player,
  );
  static const playResume = SettingKey<bool>(
    _SettingBoxKey.playResume,
    true,
    group: SettingGroup.player,
  );
  static const showPlayerError = SettingKey<bool>(
    _SettingBoxKey.showPlayerError,
    false,
    group: SettingGroup.player,
  );
  static const oledEnhance = SettingKey<bool>(
    _SettingBoxKey.oledEnhance,
    false,
    group: SettingGroup.theme,
  );
  static const displayMode = SettingKey<String?>(
    _SettingBoxKey.displayMode,
    null,
    group: SettingGroup.interface,
  );
  static const enableGitProxy = SettingKey<bool>(
    _SettingBoxKey.enableGitProxy,
    true,
    group: SettingGroup.proxy,
  );
  static const enableBangumiProxy = SettingKey<bool>(
    _SettingBoxKey.enableBangumiProxy,
    true,
    group: SettingGroup.proxy,
  );
  static const imageAcceleration = SettingKey<String>(
    'imageAcceleration',
    'ech',
    group: SettingGroup.proxy,
  );
  // An unset mode inherits the old mirror switch (enabled by default).
  static const bangumiAcceleration = SettingKey<String>(
    'bangumiAcceleration',
    '',
    group: SettingGroup.proxy,
  );
  static const enableSystemProxy = SettingKey<bool>(
    _SettingBoxKey.enableSystemProxy,
    false,
    group: SettingGroup.proxy,
  );
  static const defaultStartupPage = SettingKey<String>(
    _SettingBoxKey.defaultStartupPage,
    '/tab/popular/',
    group: SettingGroup.interface,
  );
  static const webDavEnable = SettingKey<bool>(
    _SettingBoxKey.webDavEnable,
    false,
    group: SettingGroup.webdav,
  );
  static const webDavEnableHistory = SettingKey<bool>(
    _SettingBoxKey.webDavEnableHistory,
    false,
    group: SettingGroup.webdav,
  );
  static const webDavEnableCollect = SettingKey<bool>(
    _SettingBoxKey.webDavEnableCollect,
    false,
    group: SettingGroup.webdav,
  );
  static const webDavEnableDanmakuShield = SettingKey<bool>(
    'webDavEnableDanmakuShield',
    false,
    group: SettingGroup.webdav,
  );
  static const danmakuShieldSyncDeviceId = SettingKey<String>(
    'danmakuShieldSyncDeviceId',
    '',
    group: SettingGroup.sync,
  );
  static const danmakuShieldSyncState = SettingKey<String>(
    'danmakuShieldSyncState',
    '',
    group: SettingGroup.sync,
  );
  static const webDavURL = SettingKey<String>(
    _SettingBoxKey.webDavURL,
    '',
    group: SettingGroup.webdav,
  );
  static const webDavUsername = SettingKey<String>(
    _SettingBoxKey.webDavUsername,
    '',
    group: SettingGroup.webdav,
  );
  static const webDavPassword = SettingKey<String>(
    _SettingBoxKey.webDavPassword,
    '',
    group: SettingGroup.webdav,
  );
  static const lowMemoryMode = SettingKey<bool>(
    _SettingBoxKey.lowMemoryMode,
    false,
    group: SettingGroup.player,
  );
  // Null preserves the legacy lowMemoryMode choice until a policy is selected.
  static const lowMemoryPolicy = SettingKey<String?>(
    'lowMemoryPolicy',
    null,
    group: SettingGroup.player,
  );
  static const showWindowButton = SettingKey<bool>(
    _SettingBoxKey.showWindowButton,
    false,
    group: SettingGroup.theme,
  );
  static const useDynamicColor = SettingKey<bool>(
    _SettingBoxKey.useDynamicColor,
    false,
    group: SettingGroup.theme,
  );
  static const exitBehavior = SettingKey<int>(
    _SettingBoxKey.exitBehavior,
    2,
    group: SettingGroup.interface,
  );
  static const playerDebugMode = SettingKey<bool>(
    _SettingBoxKey.playerDebugMode,
    false,
    group: SettingGroup.player,
  );
  static const syncPlayEndPoint = SettingKey<String>(
    _SettingBoxKey.syncPlayEndPoint,
    defaultSyncPlayEndPoint,
    group: SettingGroup.player,
  );
  static const syncPlayUserName = SettingKey<String>(
    'syncPlayUserName',
    '',
    group: SettingGroup.player,
  );
  static const androidEnableOpenSLES = SettingKey<bool>(
    _SettingBoxKey.androidEnableOpenSLES,
    true,
    group: SettingGroup.player,
  );
  static const androidVideoRenderer = SettingKey<String>(
    _SettingBoxKey.androidVideoRenderer,
    'auto',
    group: SettingGroup.player,
  );
  static const androidAutoEnterPIP = SettingKey<bool>(
    _SettingBoxKey.androidAutoEnterPIP,
    false,
    group: SettingGroup.player,
  );
  static const defaultSuperResolutionMode = SettingKey<int>(
    _SettingBoxKey.defaultSuperResolutionMode,
    1,
    group: SettingGroup.player,
  );
  static const disableSuperResolutionWarning = SettingKey<bool>(
    _SettingBoxKey.disableSuperResolutionWarning,
    false,
    group: SettingGroup.player,
  );
  // [my新增 20261208] 2.4.9 计算着色器开关: 1=fragment(默认), 2=compute;
  // 与旧三档 superResolutionMode 独立存储, 不支持平台由
  // SuperResolutionShader.fromStorageValue 回落 fragment
  static const superResolutionShader = SettingKey<int>(
    _SettingBoxKey.superResolutionShader,
    1,
    group: SettingGroup.player,
  );
  static const playerDisableAnimations = SettingKey<bool>(
    _SettingBoxKey.playerDisableAnimations,
    false,
    group: SettingGroup.player,
  );
  static const playerLogLevel = SettingKey<int>(
    _SettingBoxKey.playerLogLevel,
    2,
    group: SettingGroup.player,
  );
  static const timelineNotShowAbandonedBangumis = SettingKey<bool>(
    _SettingBoxKey.timelineNotShowAbandonedBangumis,
    false,
    group: SettingGroup.collect,
  );
  static const timelineNotShowWatchedBangumis = SettingKey<bool>(
    _SettingBoxKey.timelineNotShowWatchedBangumis,
    false,
    group: SettingGroup.collect,
  );
  static const timelineOnlyShowWatchingBangumis = SettingKey<bool>(
    _SettingBoxKey.timelineOnlyShowWatchingBangumis,
    false,
    group: SettingGroup.collect,
  );
  static const useSystemFont = SettingKey<bool>(
    _SettingBoxKey.useSystemFont,
    false,
    group: SettingGroup.theme,
  );
  static const forceAdBlocker = SettingKey<bool>(
    _SettingBoxKey.forceAdBlocker,
    false,
    group: SettingGroup.player,
  );
  static const backgroundPlayback = SettingKey<bool>(
    _SettingBoxKey.backgroundPlayback,
    false,
    group: SettingGroup.player,
  );
  static const proxyEnable = SettingKey<bool>(
    _SettingBoxKey.proxyEnable,
    false,
    group: SettingGroup.proxy,
  );
  // [my修改] FlareSolverr (本地 CF 挑战求解服务): 地址留空 = 功能关闭。
  // 代理地址用于让 FlareSolverr 的无头浏览器与应用走同一代理出口,
  // 否则求解得到的 cf_clearance 因出口 IP 不匹配对本应用无效。
  static const flareSolverrUrl = SettingKey<String>(
    'flareSolverrUrl',
    '',
    group: SettingGroup.proxy,
  );
  static const flareSolverrProxy = SettingKey<String>(
    'flareSolverrProxy',
    '',
    group: SettingGroup.proxy,
  );
  // [my修改] 过盾产物持久化 (cf_clearance cookies + 绑定 UA): 重启后浏览页
  // dio 快速通道可即刻复用, 首屏不必等 FlareSolverr 求解; 失效时挑战检测自动回退。
  static const flareSolverrCookies = SettingKey<String>(
    'flareSolverrCookies',
    '',
    group: SettingGroup.proxy,
  );
  static const flareSolverrUA = SettingKey<String>(
    'flareSolverrUA',
    '',
    group: SettingGroup.proxy,
  );
  // [my修改] 用户自配的追加代理白名单 (逗号分隔域名), 站名不写入代码。
  static const proxyWhitelistExtra = SettingKey<String>(
    'proxyWhitelistExtra',
    '',
    group: SettingGroup.proxy,
  );
  // [my修改] 源直连浏览的站点首页 (卡片结构解析基准), 站名不写入代码。
  static const directSearchSite = SettingKey<String>(
    'directSearchSite',
    '',
    group: SettingGroup.proxy,
  );
  // [my修改] 源直连浏览的手动认领 (卡片 href → bgm 条目 id/评分), 自动匹配
  // 漏网时用户手动绑定; JSON map 落设置框, 绑定关系只存本地。
  // [my修复 F13 20261128] 遗留死键标注（审查 P2-4）: 认领功能已下线
  // (direct_search_page 注释见代码备份), 本键仅 collect_export_service
  // 导出兼容读取; 有意不注册同步; 勿复用/勿删——旧导出文件兼容性依赖。
  static const directSearchClaims = SettingKey<String>(
    'directSearchClaims',
    '',
    group: SettingGroup.proxy,
  );
  // [my新增] 源直连浏览的站内搜索历史: JSON 字符串数组 (新在前, 上限 20),
  // 供输入框下拉回填; 与主搜索页 Bangumi 搜索历史 (Hive box) 互不混用,
  // 不注册进 all → 不参与云同步, R18 关键词只留本地 (同 directSearchClaims)。
  static const directSearchKeywordHistory = SettingKey<String>(
    'directSearchKeywordHistory',
    '',
    group: SettingGroup.proxy,
  );
  static const proxyConfigured = SettingKey<bool>(
    _SettingBoxKey.proxyConfigured,
    false,
    group: SettingGroup.proxy,
  );
  static const proxyUrl = SettingKey<String>(
    _SettingBoxKey.proxyUrl,
    '',
    group: SettingGroup.proxy,
  );
  static const proxyTestUrl = SettingKey<String>(
    _SettingBoxKey.proxyTestUrl,
    '',
    group: SettingGroup.proxy,
  );
  static const showRating = SettingKey<bool>(
    _SettingBoxKey.showRating,
    true,
    group: SettingGroup.interface,
  );
  static const defaultCollectLayout = SettingKey<String>(
    'defaultCollectLayout',
    'list',
    group: SettingGroup.interface,
  );
  // [my新增] 里番收藏页布局记忆 (与追番页独立)
  static const adultCollectLayout = SettingKey<String>(
    'adultCollectLayout',
    'cards',
    group: SettingGroup.collect,
  );
  static const downloadParallelEpisodes = SettingKey<int>(
    _SettingBoxKey.downloadParallelEpisodes,
    2,
    group: SettingGroup.download,
  );

  // [my修改] 验证码 OCR 自动识别 + 自定义规则仓库
  static const captchaOcrEnable = SettingKey<bool>(
    'captchaOcrEnable',
    true,
    group: SettingGroup.misc,
  );
  static const captchaOcrChannels = SettingKey<String>(
    'captchaOcrChannels',
    '',
    group: SettingGroup.misc,
  );
  // [my修复 F20 20261128] OCR 渠道 API Key 本地存储（用户决定 2：普通配置
  // 同步、API Key 本地）。按 channelId 索引 {"ch_xxx":"sk-..."}，有意不注册
  // 进 all → 永不上云。
  static const captchaOcrChannelSecrets = SettingKey<String>(
    'captchaOcrChannelSecrets',
    '',
    group: SettingGroup.misc,
  );
  static const customRuleRepos = SettingKey<String>(
    'customRuleRepos',
    '',
    group: SettingGroup.misc,
  );

  // [my修改] 本地视频 + 画面去色带
  static const localVideoLastDirectory = SettingKey<String>(
    'localVideoLastDirectory',
    '',
    group: SettingGroup.misc,
  );
  static const localVideoCategories = SettingKey<String>(
    'localVideoCategories',
    '[]',
    group: SettingGroup.misc,
  );
  static const localVideoCategoryAssign = SettingKey<String>(
    'localVideoCategoryAssign',
    '{}',
    group: SettingGroup.misc,
  );
  static const playerDebandEnable = SettingKey<bool>(
    'playerDebandEnable',
    false,
    group: SettingGroup.player,
  );
  // [my修改] 运动补偿 (display-resample + interpolation): 消除 24fps 源在
  // 非整数倍刷新率屏上的顿挫; 120Hz(=5x24) 屏收益最大, 非"补帧"。
  static const playerMotionCompensationEnable = SettingKey<bool>(
    'playerMotionCompensationEnable',
    false,
    group: SettingGroup.player,
  );
  static const downloadParallelSegments = SettingKey<int>(
    _SettingBoxKey.downloadParallelSegments,
    3,
    group: SettingGroup.download,
  );
  // [my新增] 直链视频 (单文件 mp4) 的并行连接数: 文件切 N 段 Range 并行
  // 下载 (实测 4 连接 ~2.1x)。仅对直链路径生效, m3u8 走分片并发数。
  static const downloadDirectConnections = SettingKey<int>(
    'downloadDirectConnections',
    4,
    group: SettingGroup.download,
  );
  // [my新增] 弹幕集数对齐: 锚点表 (源集→episodeId), WebDAV 同步开关与设备id
  static const danmakuAlignmentMap = SettingKey<String>(
    'danmakuAlignmentMap',
    '',
    group: SettingGroup.danmaku,
  );
  static const webDavEnableDanmakuAlignment = SettingKey<bool>(
    'webDavEnableDanmakuAlignment',
    false,
    group: SettingGroup.sync,
  );
  static const danmakuAlignmentDeviceId = SettingKey<String>(
    'danmakuAlignmentDeviceId',
    '',
    group: SettingGroup.sync,
  );
  // [my新增] 插件/设置云同步开关 (第五/六路)
  static const webDavEnablePluginSync = SettingKey<bool>(
    'webDavEnablePluginSync',
    false,
    group: SettingGroup.sync,
  );
  static const webDavEnableSettingsSync = SettingKey<bool>(
    'webDavEnableSettingsSync',
    false,
    group: SettingGroup.sync,
  );
  // [my新增] 信任 WebDAV 自签证书 (自建 rclone serve webdav 等场景):
  // 默认关; 信任策略属单机安全决策, 不注册 all → 不云同步。
  static const webDavTrustSelfSigned = SettingKey<bool>(
    'webDavTrustSelfSigned',
    false,
    group: SettingGroup.webdav,
  );
  static const webDavSettingsSyncUpdatedAt = SettingKey<int>(
    'webDavSettingsSyncUpdatedAt',
    0,
    group: SettingGroup.sync,
  );
  // [my新增] 源直连浏览页缓存磁盘持久化 (App 重启后首屏秒开, SWR 刷新)
  static const directSearchPageCache = SettingKey<String>(
    'directSearchPageCache',
    '',
    group: SettingGroup.proxy,
  );
  // [my重构] 原独立键 hideDirectHistory (隐藏直连历史) 已退役并入
  // showAdultTabs 里番总开关: 总闸关 = 历史强制隐直连条目且"直连"档
  // 随之隐藏; 键定义移除, 存量框值留存无副作用。
  // [my新增] 里番内容显隐开关: 关=仅表番 (隐藏里番收藏/源搜索入口),
  // 开=表番+里番。基线随平台 (iOS 默认关, 桌面默认开) — 键默认值仅
  // 占位, 真实平台基线在 kSupportsR18Tabs getter 用 getSettingRaw 兜底
  // (未写入时回退平台基线)。每设备独立决策, 不入设置云同步。
  static const showAdultTabs = SettingKey<bool>(
    'showAdultTabs',
    false,
    group: SettingGroup.misc,
  );

  // [my新增] 里番区随机选片: 抽取/跳过历史 (JSON) 与全局衰减标记
  static const adultRandomPickHistory = SettingKey<String>(
    'adultRandomPickHistory',
    '',
    group: SettingGroup.collect,
  );
  // [my新增] 里番区 bgm 关联映射 (JSON: 收藏键 → {bgmId, nameCn, score})
  // bgm API 搜索端点屏蔽 nsfw (合规), 故用网页 cookie 搜索 + 按 ID 直取
  // [my修改 A2 20261209] 原随设置同步整包漫游 (20261128 注册) 已退役:
  // 整值覆盖会跨设备互踩 (探查报告 20261208), 改由方案C独立通道
  // (adultBgmAssoc.json 逐条合并+墓碑) 负责, 本键移入同步排除名单。
  static const adultBgmMap = SettingKey<String>(
    'adultBgmMap',
    '',
    group: SettingGroup.collect,
  );
  // [my新增 A2 20261209] 关联墓碑 (JSON: 收藏键 → 解除时刻 ms) — 删除跨
  // 设备传播的唯一依据; 只随新通道走, 不入设置同步 (排除名单)。
  static const adultBgmMapTombstones = SettingKey<String>(
    'adultBgmMapTombstones',
    '',
    group: SettingGroup.collect,
  );
  // [my新增 A2 20261209] 里番 bgm 关联独立同步通道: 开关 (默认 false,
  // 首次开启须完成设备版本+数据备份两项确认) / 上次成功同步时间 (仅完整
  // 成功后更新) / 最近失败记录 ({ts, reason} JSON, 白名单脱敏, 本机键)。
  // 三键均排除设置同步 (通道状态只属本机+新文件)。
  static const webDavEnableAdultBgmAssocSync = SettingKey<bool>(
    'webDavEnableAdultBgmAssocSync',
    false,
    group: SettingGroup.sync,
  );
  // [my新增 B1 20261209] bgm 自动匹配相似度阈值 (默认 0.6, 原 0.5 硬编码
  // 偏低致错配)。合法区间 [0.5, 0.95]; 非法存储值读取时回退默认。
  // 每设备策略 (用户据真实收藏自行调), 排除设置同步。
  static const bgmMatchThreshold = SettingKey<double>(
    'bgmMatchThreshold',
    0.6,
    group: SettingGroup.collect,
  );
  static const adultBgmAssocSyncUpdatedAt = SettingKey<int>(
    'adultBgmAssocSyncUpdatedAt',
    0,
    group: SettingGroup.sync,
  );
  static const adultBgmAssocSyncLastFailure = SettingKey<String>(
    'adultBgmAssocSyncLastFailure',
    '',
    group: SettingGroup.sync,
  );
  // [my新增] bgm 同步 nsfw 判定缓存 (认证详情判为非 nsfw 的 bgm id,
  // JSON 数组) — 收藏流不再脱敏 (20261121) 后逐条探测有 API 成本, 本机
  // 缓存免重复探测; 派生数据不入云同步 (不注册进 all)
  static const bgmSyncNsfwChecked = SettingKey<String>(
    'bgmSyncNsfwChecked',
    '[]',
    group: SettingGroup.collect,
  );
  // [my新增] bgm.tv 网页 cookie (自动登录捕获; 也可从浏览器手动提取)
  static const bgmWebCookie = SettingKey<String>(
    'bgmWebCookie',
    '',
    group: SettingGroup.collect,
  );
  // [my新增] bgm 账号 (cookie 过期自动重登用; 明文本地存储, 与 WebDAV 同级)
  static const bgmAccountEmail = SettingKey<String>(
    'bgmAccountEmail',
    '',
    group: SettingGroup.collect,
  );
  static const bgmAccountPassword = SettingKey<String>(
    'bgmAccountPassword',
    '',
    group: SettingGroup.collect,
  );
  static const downloadDanmaku = SettingKey<bool>(
    _SettingBoxKey.downloadDanmaku,
    true,
    group: SettingGroup.download,
  );
  static const downloadDirectory = SettingKey<String>(
    _SettingBoxKey.downloadDirectory,
    '',
    group: SettingGroup.download,
  );
  // macOS only: security-scoped bookmark that keeps downloadDirectory
  // writable across app restarts under the sandbox.
  static const downloadDirectoryBookmark = SettingKey<String>(
    'downloadDirectoryBookmark',
    '',
    group: SettingGroup.download,
  );
  static const shortcutDialogShown = SettingKey<bool>(
    _SettingBoxKey.shortcutDialogShown,
    false,
    group: SettingGroup.misc,
  );
  static const onboardingCompleted = SettingKey<bool>(
    'onboardingCompleted',
    false,
    group: SettingGroup.misc,
  );
  static const bangumiSyncEnable = SettingKey<bool>(
    _SettingBoxKey.bangumiSyncEnable,
    false,
    group: SettingGroup.bangumi,
  );
  static const bangumiAccessToken = SettingKey<String>(
    _SettingBoxKey.bangumiAccessToken,
    '',
    group: SettingGroup.bangumi,
  );
  static const bangumiSyncPriority = SettingKey<int>(
    _SettingBoxKey.bangumiSyncPriority,
    0,
    group: SettingGroup.bangumi,
  );
  static const bangumiImmediateSyncToastEnable = SettingKey<bool>(
    _SettingBoxKey.bangumiImmediateSyncToastEnable,
    true,
    group: SettingGroup.bangumi,
  );
  static const brightnessVolumeGesture = SettingKey<bool>(
    _SettingBoxKey.brightnessVolumeGesture,
    true,
    group: SettingGroup.player,
  );

  /// [my修复 F2 20261128] 历史同步设备身份 V2（修 P0-1 跨设备身份漫游）。
  /// 旧键 historySyncDeviceId 是注册同步的共享身份——手机/PC 拿到同一 id 后
  /// 双端 (id,seq) 冲突互删日志。V2 有意注册进 all 但同时列入排除名单：
  /// 每设备本地生成、永不上云。旧键保留现值不删（旧版本兼容锚点 + 回滚路径）。
  static const historyDeviceIdV2 = SettingKey<String>(
    'historyDeviceIdV2',
    '',
    group: SettingGroup.sync,
  );
  static const historySyncDeviceId = SettingKey<String>(
    _SettingBoxKey.historySyncDeviceId,
    '',
    group: SettingGroup.sync,
  );
  // [my修复 F2] 序列号改每设备本地（原注册同步会让对端低序列回写回退本地
  // 计数）；V2 身份首次发布前由云端现存日志最大 seq 引导（防 (id,seq) 冲突）。
  static const historySyncSequence = SettingKey<int>(
    _SettingBoxKey.historySyncSequence,
    0,
    group: SettingGroup.sync,
  );
  // [my修复 F1 20261128] WebDAV 发布安全序列的设备标识（锁声明/设备临时件/
  // 恢复点文件名后缀）。有意不注册进 all → 每设备独立生成（8 位 hex，不含
  // 点，恢复点文件名解析依赖此约束）；跨设备同名会破坏锁竞争语义。
  static const webDavPublishDeviceId = SettingKey<String>(
    'webDavPublishDeviceId',
    '',
    group: SettingGroup.sync,
  );
  // [my新增 20261206] 删除传播升级过渡标记（一次性）：新删除规则生效前，
  // "本机现存且本机日志最新记录是删除"的条目补 action=2 记录（以现状为准）。
  // 有意不注册进 all → 不上云、每台设备各做一次（过渡只看本机日志，与
  // webDavPublishDeviceId 同样的每设备本地语义）。
  static const collectTombstoneBaselineApplied = SettingKey<bool>(
    'collectTombstoneBaselineApplied',
    false,
    group: SettingGroup.sync,
  );
  static const historySyncSnapshotInitialized = SettingKey<bool>(
    _SettingBoxKey.historySyncSnapshotInitialized,
    false,
    group: SettingGroup.sync,
  );
  static const playerControllerLayerDisappearTime = SettingKey<int>(
    'playerControllerLayerDisappearTime',
    4000,
    group: SettingGroup.player,
  );
  static const defaultVolume = SettingKey<double>(
    'defaultVolume',
    100.0,
    group: SettingGroup.player,
  );
  static const playerMuted = SettingKey<bool>(
    'playerMuted',
    false,
    group: SettingGroup.player,
  );

  static final List<SettingKey<Object?>> all = [
    hAenable,
    hardwareDecoder,
    searchEnhanceEnable,
    autoUpdate,
    checkPluginUpdateOnStartup,
    alwaysOntop,
    defaultPlaySpeed,
    defaultShortcutForwardPlaySpeed,
    defaultAspectRatioType,
    buttonSkipTime,
    arrowKeySkipTime,
    danmakuEnhance,
    danmakuBorder,
    danmakuBorderSize,
    danmakuOpacity,
    danmakuFontSize,
    danmakuTop,
    danmakuScroll,
    danmakuBottom,
    danmakuMassive,
    danmakuDeduplication,
    danmakuChConvert,
    danmakuArea,
    danmakuColor,
    danmakuDuration,
    danmakuLineHeight,
    danmakuTimeOffset,
    danmakuEnabledByDefault,
    danmakuBiliBiliSource,
    danmakuGamerSource,
    danmakuDanDanSource,
    danmakuFontWeight,
    danmakuFollowSpeed,
    themeMode,
    themeColor,
    privateMode,
    autoPlay,
    autoPlayNext,
    playResume,
    showPlayerError,
    oledEnhance,
    displayMode,
    enableGitProxy,
    enableBangumiProxy,
    imageAcceleration,
    bangumiAcceleration,
    enableSystemProxy,
    defaultStartupPage,
    webDavEnable,
    webDavEnableHistory,
    webDavEnableCollect,
    webDavEnableDanmakuShield,
    danmakuShieldSyncDeviceId,
    danmakuShieldSyncState,
    webDavURL,
    webDavUsername,
    webDavPassword,
    lowMemoryMode,
    lowMemoryPolicy,
    showWindowButton,
    useDynamicColor,
    exitBehavior,
    playerDebugMode,
    syncPlayEndPoint,
    syncPlayUserName,
    androidEnableOpenSLES,
    androidVideoRenderer,
    androidAutoEnterPIP,
    defaultSuperResolutionMode,
    disableSuperResolutionWarning,
    superResolutionShader,
    playerDisableAnimations,
    playerLogLevel,
    timelineNotShowAbandonedBangumis,
    timelineNotShowWatchedBangumis,
    timelineOnlyShowWatchingBangumis,
    useSystemFont,
    forceAdBlocker,
    backgroundPlayback,
    proxyEnable,
    proxyConfigured,
    proxyUrl,
    proxyTestUrl,
    showRating,
    defaultCollectLayout,
    adultCollectLayout,
    downloadParallelEpisodes,
    downloadParallelSegments,
    downloadDirectConnections,
    danmakuAlignmentMap,
    webDavEnableDanmakuAlignment,
    danmakuAlignmentDeviceId,
    webDavEnablePluginSync,
    webDavEnableSettingsSync,
    webDavSettingsSyncUpdatedAt,
    directSearchPageCache,
    adultRandomPickHistory,
    // [my修改 A2 20261209] adultBgmMap 注册保留 (键本体仍被读取侧消费),
    // 但已移入同步排除名单 — 关联漫游改由方案C独立通道负责 (原 20261128
    // "随设置同步漫游"注释口径作废, 见键定义处)。
    adultBgmMap,
    adultBgmMapTombstones,
    webDavEnableAdultBgmAssocSync,
    adultBgmAssocSyncUpdatedAt,
    adultBgmAssocSyncLastFailure,
    bgmMatchThreshold,
    showAdultTabs,
    downloadDanmaku,
    downloadDirectory,
    downloadDirectoryBookmark,
    shortcutDialogShown,
    onboardingCompleted,
    bangumiSyncEnable,
    bangumiAccessToken,
    bangumiSyncPriority,
    bangumiImmediateSyncToastEnable,
    brightnessVolumeGesture,
    historySyncDeviceId,
    historyDeviceIdV2,
    historySyncSequence,
    historySyncSnapshotInitialized,
    playerControllerLayerDisappearTime,
    defaultVolume,
    playerMuted,
    // [my修复 F10 20261128] 跳过偏好 3 键 + 画质偏好 2 键补注册同步
    // （用户决定 3：跳过偏好漫游；跳过数据本身 skipBlacklist/skipTimeIdMap
    // 仍每设备本地；iOS 门控照旧在消费端生效）。跳过 3 键按 F3 分级为
    // 关键写入（写入点 flush）。
    autoSkipOpEd,
    autoSkipOpManualSeconds,
    autoSkipEdManualSeconds,
    playerDebandEnable,
    playerMotionCompensationEnable,
    // [my新增] 配置网络类键补注册同步 (T2): 代理白名单补充/直连源站/
    // FlareSolverr 四键 (服务地址+代理+会话凭据 cookies/UA — 用户点名
    // 同步, 凭据张力已在任务报告备案)/跳过镜像两键 (base+token, 同上)/
    // 自定义规则仓库 (存储=设置键, 非独立 box)
    proxyWhitelistExtra,
    directSearchSite,
    flareSolverrUrl,
    flareSolverrProxy,
    flareSolverrCookies,
    flareSolverrUA,
    skipMirrorBase,
    skipMirrorToken,
    customRuleRepos,
  ];

  /// [my新增] 设置云同步排除名单: 敏感凭据/一次性流程标记/平台相关项
  /// 不入云 (跨设备指错路径或泄露凭据)。
  /// [my修改] T2: 界面设置整块移入排除 (用户要求不同步 — 每设备观感
  /// 独立); flareSolverrCookies/UA 移出排除进同步 (用户点名, 会话凭据
  /// 同步张力已备案)。
  /// [my修复] 20261128 实锤回摆: 代理与 FlareSolverr 类键是"本机回环路由"
  /// 属性 (PC=127.0.0.1:7897 / localhost:8191), 跨设备同步 = 手机收到一个
  /// 不存在的代理端点 → 白名单域名全断、全源播放失败 (用户实测, 关代理即
  /// 恢复)。全部移入排除; T2 的"用户点名同步"决定就此推翻。
  static const Set<String> settingsSyncExcluded = {
    // [my新增 A2 20261209] 里番 bgm 关联: 映射改走方案C独立通道
    // (adultBgmAssoc.json 逐条合并+墓碑, 开关独立), 设置同步不再携带 —
    // 整值覆盖跨设备互踩已实证 (探查报告 20261208 §三)。墓碑/同步状态
    // 三键只属新通道+本机。
    'adultBgmMap',
    'adultBgmMapTombstones',
    'webDavEnableAdultBgmAssocSync',
    'adultBgmAssocSyncUpdatedAt',
    'adultBgmAssocSyncLastFailure',
    // [my新增 B1] 匹配阈值每设备策略 (用户据真实收藏自行调), 不同步
    'bgmMatchThreshold',
    // [my] 里番内容显隐: 每设备决策 (iOS 基线关/桌面基线开),
    // 同步会互相覆盖; 原隐藏直连历史开关已并入此总闸
    'showAdultTabs',
    // [my新增 20261208] 超分相关设置: 每设备决策 (功能不再按平台隐藏,
    // iOS 默认关闭), 用户要求不纳入设置同步 — 防桌面已开启的档位
    // 覆盖 iOS 默认状态。键名为 SettingKey.name (档位为历史存储名
    // defaultSuperResolutionType)。
    'defaultSuperResolutionType',
    'superResolutionShader',
    'superResolutionWarn',
    'bangumiAccessToken',
    'proxyConfigured',
    // [my修复] 代理开关/地址/测速键 + FlareSolverr 地址与代理/会话凭据:
    // 见上方 20261128 注释
    'proxyEnable',
    'proxyUrl',
    'proxyTestUrl',
    'flareSolverrUrl',
    'flareSolverrProxy',
    'flareSolverrCookies',
    'flareSolverrUA',
    'shortcutDialogShown',
    'onboardingCompleted',
    'defaultStartupPage',
    'downloadDirectory',
    'downloadDirectoryBookmark',
    'webDavURL',
    'webDavUsername',
    // [my修复 F10 20261128] 原条目写 'webDavPassword'——注册键的存储名是
    // legacy 名 'webDavPasswd'（_SettingBoxKey），排除从未生效 → WebDAV
    // 密码一直随设置同步上云（审计测试实测捕获）。改用真实注册名；
    // 云端 settings.json 里已泄漏的历史值由 F12 两端换包后清理。
    'webDavPasswd',
    'webDavEnable',
    'webDavEnableHistory',
    'webDavEnableCollect',
    'webDavEnableDanmakuShield',
    'webDavEnableDanmakuAlignment',
    'webDavEnablePluginSync',
    'webDavEnableSettingsSync',
    'webDavSettingsSyncUpdatedAt',
    'danmakuAlignmentDeviceId',
    'danmakuShieldSyncDeviceId',
    'danmakuShieldSyncState',
    'historySyncSnapshotInitialized',
    // [my修复 F2 20261128] 历史身份 V2 与序列号：每设备本地（见键定义处注释）
    'historyDeviceIdV2',
    'historySyncSequence',
    // [my新增] 界面设置块 (interface_settings.dart 读写全部键): 每设备
    // 观感独立, 不跨设备同步
    'showRating',
    'defaultCollectLayout',
    'adultCollectLayout',
    'exitBehavior',
    // [my修复 F11 20261128] displayMode（桌面窗口模式）移入排除：
    // 每设备窗口形态本机属性（F2-2 实证项），跨设备同步指错形态。
    'displayMode',
  };

  /// [my新增] 按名称查键 (设置云同步合并用; 版本差异时云端多出的键安全跳过)
  static SettingKey<Object?>? byName(String name) {
    for (final key in all) {
      if (key.name == name) return key;
    }
    return null;
  }

  static List<SettingKey<Object?>> byGroup(SettingGroup group) {
    return [
      for (final key in all)
        if (key.group == group) key,
    ];
  }

  SettingsKeys._();
}

// Historical Hive key names used by settings created before the typed registry.
// Keep these strings stable so existing users keep their saved settings.
// New settings do not need to be added here unless they intentionally reuse an
// existing persisted key.
class _SettingBoxKey {
  static const String hAenable = 'hAenable',
      hardwareDecoder = 'hardwareDecoder',
      searchEnhanceEnable = 'searchEnhanceEnable',
      autoUpdate = 'autoUpdate',
      alwaysOntop = 'alwaysOntop',
      defaultPlaySpeed = 'defaultPlaySpeed',
      defaultShortcutForwardPlaySpeed = 'defaultShortcutForwardPlaySpeed',
      defaultAspectRatioType = 'defaultAspectRatioType',
      buttonSkipTime = 'buttonSkipTime',
      arrowKeySkipTime = 'arrowKeySkipTime',
      danmakuEnhance = 'danmakuEnhance',
      danmakuBorder = 'danmakuBorder',
      danmakuBorderSize = 'danmakuBorderSize',
      danmakuOpacity = 'danmakuOpacity',
      danmakuFontSize = 'danmakuFontSize',
      danmakuTop = 'danmakuTop',
      danmakuScroll = 'danmakuScroll',
      danmakuBottom = 'danmakuBottom',
      danmakuMassive = 'danmakuMassive',
      danmakuDeduplication = 'danmakuDeduplication',
      danmakuArea = 'danmakuArea',
      danmakuColor = 'danmakuColor',
      danmakuDuration = 'danmakuDuration',
      danmakuLineHeight = 'danmakuLineHeight',
      danmakuTimeOffset = 'danmakuTimeOffset',
      danmakuEnabledByDefault = 'danmakuEnabledByDefault',
      danmakuBiliBiliSource = 'danmakuBiliBiliSource',
      danmakuGamerSource = 'danmakuGamerSource',
      danmakuDanDanSource = 'danmakuDanDanSource',
      danmakuFontWeight = 'danmakuFontWeight',
      danmakuFollowSpeed = 'danmakuFollowSpeed',
      themeMode = 'themeMode',
      themeColor = 'themeColor',
      privateMode = 'privateMode',
      autoPlay = 'autoPlay',
      autoPlayNext = 'autoPlayNext',
      playResume = 'playResume',
      showPlayerError = 'showPlayerError',
      oledEnhance = 'oledEnhance',
      displayMode = 'displayMode',
      enableGitProxy = 'enableGitProxy',
      enableBangumiProxy = 'enableBangumiProxy',
      enableSystemProxy = 'enableSystemProxy',
      defaultStartupPage = 'defaultStartupPage',
      webDavEnable = 'webDavEnable',
      webDavEnableHistory = 'webDavEnableHistory',
      webDavEnableCollect = 'webDavEnableCollect',
      webDavURL = 'webDavURL',
      webDavUsername = 'webDavUsername',
      webDavPassword = 'webDavPasswd',
      lowMemoryMode = 'lowMemoryMode',
      showWindowButton = 'showWindowButton',
      useDynamicColor = 'useDynamicColor',
      exitBehavior = 'exitBehavior',
      playerDebugMode = 'playerDebugMode',
      syncPlayEndPoint = 'syncPlayEndPoint',
      androidEnableOpenSLES = 'androidEnableOpenSLES',
      androidVideoRenderer = 'androidVideoRenderer',
      androidAutoEnterPIP = 'androidAutoEnterPIP',
      defaultSuperResolutionMode = 'defaultSuperResolutionType',
      disableSuperResolutionWarning = 'superResolutionWarn',
      superResolutionShader = 'superResolutionShader',
      playerDisableAnimations = 'playerDisableAnimations',
      playerLogLevel = 'playerLogLevel',
      timelineNotShowAbandonedBangumis = 'timelineNotShowAbandonedBangumis',
      timelineNotShowWatchedBangumis = 'timelineNotShowWatchedBangumis',
      timelineOnlyShowWatchingBangumis = 'timelineOnlyShowWatchingBangumis',
      useSystemFont = 'useSystemFont',
      forceAdBlocker = 'forceAdBlocker',
      backgroundPlayback = 'backgroundPlayback',
      proxyEnable = 'proxyEnable',
      proxyConfigured = 'proxyConfigured',
      proxyUrl = 'proxyUrl',
      proxyTestUrl = 'proxyTestUrl',
      showRating = 'showRating',
      downloadParallelEpisodes = 'downloadParallelEpisodes',
      downloadParallelSegments = 'downloadParallelSegments',
      downloadDanmaku = 'downloadDanmaku',
      downloadDirectory = 'downloadDirectory',
      shortcutDialogShown = 'shortcutDialogShown',
      bangumiSyncEnable = 'bangumiSyncEnable',
      bangumiAccessToken = 'bangumiAccessToken',
      bangumiSyncPriority = 'bangumiSyncPriority',
      bangumiImmediateSyncToastEnable = 'bangumiImmediateSyncToastEnable',
      brightnessVolumeGesture = 'brightnessVolumeGesture',
      historySyncDeviceId = 'historySyncDeviceId',
      historySyncSequence = 'historySyncSequence',
      historySyncSnapshotInitialized = 'historySyncSnapshotInitialized';
}
