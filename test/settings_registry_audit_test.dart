import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/storage/settings_keys.dart';

/// [my修复 F10/F11 20261128] 设置键同步分类审计（防回归）：
/// - F10: 跳过偏好 3 键 + 画质偏好 2 键注册进 all（全局同步，用户决定 3）、
///   不在排除名单；
/// - F11: displayMode（桌面窗口模式）注册但移入排除（每设备本机属性）；
/// - 有意不注册键保持未注册（凭据/派生数据/平台本地，防未来审计误判）；
/// - 排除名单无孤儿条目（每个名字都对应注册键——孤儿条目是无效防御）。
void main() {
  const f10Keys = [
    'autoSkipOpEd',
    'autoSkipOpManualSeconds',
    'autoSkipEdManualSeconds',
    'playerDebandEnable',
    'playerMotionCompensationEnable',
  ];

  test('F10 跳过偏好与画质偏好已注册且不在排除名单', () {
    for (final name in f10Keys) {
      expect(SettingsKeys.byName(name), isNotNull, reason: '$name 应注册进 all');
      expect(SettingsKeys.settingsSyncExcluded.contains(name), isFalse,
          reason: '$name 不应被排除');
    }
  });

  test('F11 displayMode 注册但每设备排除', () {
    expect(SettingsKeys.byName('displayMode'), isNotNull);
    expect(SettingsKeys.settingsSyncExcluded.contains('displayMode'), isTrue);
  });

  test('有意不注册键保持未注册（凭据/派生数据/平台本地）', () {
    const intentionallyUnregistered = [
      // localVideo 三键
      'localVideoLastDirectory',
      'localVideoCategories',
      'localVideoCategoryAssign',
      // 派生缓存/历史/一次性状态
      'collectCoverRatioCache',
      'directSearchKeywordHistory',
      'directSearchClaims',
      // 单机安全决策
      'webDavTrustSelfSigned',
      // bgm 凭据与状态
      'bgmSyncNsfwChecked',
      'bgmWebCookie',
      'bgmAccountEmail',
      'bgmAccountPassword',
      // F1 发布设备标识（每设备本地，锁语义依赖独立）
      'webDavPublishDeviceId',
      // 删除传播过渡标记（一次性，只看本机日志，每设备各做一次）
      'collectTombstoneBaselineApplied',
    ];
    for (final name in intentionallyUnregistered) {
      expect(SettingsKeys.byName(name), isNull, reason: '$name 应保持未注册');
    }
  });

  test('排除名单无孤儿条目（每个名字都对应注册键）', () {
    final orphans = [
      for (final name in SettingsKeys.settingsSyncExcluded)
        if (SettingsKeys.byName(name) == null) name,
    ];
    expect(orphans, isEmpty, reason: '排除名单含未注册键: $orphans');
  });

  test('F2 历史身份 V2 与序列号在排除名单且已注册', () {
    for (final name in ['historyDeviceIdV2', 'historySyncSequence']) {
      expect(SettingsKeys.byName(name), isNotNull);
      expect(SettingsKeys.settingsSyncExcluded.contains(name), isTrue);
    }
  });

  test('A2 里番bgm关联通道: 四新键注册且在排除名单', () {
    // 方案C独立通道的 4 个键: 开关/墓碑/成功时间/失败记录 — 全部只随
    // 新通道走或只属本机, 不入设置同步。
    const assocKeys = [
      'webDavEnableAdultBgmAssocSync',
      'adultBgmMapTombstones',
      'adultBgmAssocSyncUpdatedAt',
      'adultBgmAssocSyncLastFailure',
    ];
    for (final name in assocKeys) {
      expect(SettingsKeys.byName(name), isNotNull, reason: '$name 应注册进 all');
      expect(SettingsKeys.settingsSyncExcluded.contains(name), isTrue,
          reason: '$name 应在同步排除名单 (新通道/本机键)');
    }
    // 开关默认 false (首次开启须版本+备份确认)
    expect(SettingsKeys.webDavEnableAdultBgmAssocSync.defaultValue, isFalse);
  });

  test('A2 adultBgmMap 移入排除名单 (设置同步整包漫游退役)', () {
    expect(SettingsKeys.byName('adultBgmMap'), isNotNull, reason: '键本体仍注册 (读取侧消费)');
    expect(SettingsKeys.settingsSyncExcluded.contains('adultBgmMap'), isTrue,
        reason: '关联漫游改由方案C独立通道负责, 设置同步不再携带');
  });

  test('B1 匹配阈值注册且每设备排除', () {
    expect(SettingsKeys.byName('bgmMatchThreshold'), isNotNull);
    expect(SettingsKeys.settingsSyncExcluded.contains('bgmMatchThreshold'), isTrue,
        reason: '每设备据真实收藏自行调, 不随设置同步漫游');
  });
}
