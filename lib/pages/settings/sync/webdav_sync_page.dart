import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/bean/settings/settings_detail_scaffold.dart';
import 'package:kazumi/bean/settings/settings_list.dart';
import 'package:kazumi/bean/widget/state_presentation.dart';
import 'package:kazumi/pages/settings/sync/sync_settings_widgets.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/services/sync/assets_sync_service.dart';
import 'package:kazumi/services/sync/adult_bgm_assoc_sync_service.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/sync/danmaku_shield_sync_service.dart';

class WebDavSyncPage extends StatefulWidget {
  const WebDavSyncPage({super.key, required this.danmakuShieldSync});

  final DanmakuShieldSyncService danmakuShieldSync;

  @override
  State<WebDavSyncPage> createState() => _WebDavSyncPageState();
}

class _WebDavSyncPageState extends State<WebDavSyncPage> {
  bool _busy = false;
  bool _failed = false;
  String? _message;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      _message = '正在连接 WebDAV…';
    });
    try {
      await action();
    } catch (e) {
      KazumiLogger().w('WebDAV settings operation failed', error: e);
      if (mounted) {
        _failed = true;
        _message = '未能完成，请检查网络或服务器配置后重试。';
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setEnabled(bool enabled) => _run(() async {
    await WebDav().setEnabled(enabled);
    _message = null;
  });

  Future<void> _syncHistory() => _run(() async {
    final webDav = WebDav();
    if (!webDav.initialized) {
      await webDav.init();
    } else if (!webDav.isHistorySyncing) {
      await webDav.ping();
    }
    if (mounted) setState(() => _message = '正在同步观看记录…');
    await webDav.syncHistory();
    _message = '观看记录已同步';
  });

  /// [my新增] 手动应用设置同步 (最近写入优先, 应用的键数屏显)。
  Future<void> _syncSettingsNow() => _run(() async {
    if (mounted) setState(() => _message = '正在同步应用设置…');
    final applied = await AssetsSyncService.instance.syncSettingsNow();
    _message = applied > 0 ? '应用设置已同步 (从云端应用 $applied 项)' : '应用设置已同步 (云端无新增)';
  });

  /// [my新增] 手动插件列表同步 (并集合并, 错误屏显) — 启动自动拉取之外的
  /// 即时通道; iOS 静默失败的可见化诊断入口。
  Future<void> _syncPlugins() => _run(() async {
    final webDav = WebDav();
    if (!webDav.initialized) {
      await webDav.init();
    } else if (!webDav.isPluginSyncEnabled) {
      await webDav.ping();
    }
    if (mounted) setState(() => _message = '正在同步插件列表…');
    final controller = inject<PluginsController>();
    var imported = 0;
    await webDav.syncPlugins(
      merge: (remoteJson) async {
        final localJson = controller.exportPluginsJson();
        final merged = controller.mergePluginsJson(localJson, remoteJson);
        imported = merged.imported;
        if (merged.imported > 0) {
          await controller.importPluginsJson(merged.json);
          KazumiLogger().i(
            'WebDAV: plugins manual sync imported ${merged.imported}',
          );
        }
        return merged.json;
      },
      export: () => controller.exportPluginsJson(),
    );
    _message = imported > 0 ? '插件列表已同步 (新导入 $imported 个)' : '插件列表已同步 (云端无新增)';
  });

  Future<void> _configure() async {
    await context.pushNamed('/settings/webdav/editor');
    if (mounted) {
      setState(() {
        _message = null;
        _failed = false;
      });
    }
  }

  Future<void> _syncDanmakuShield() => _run(() async {
    if (mounted) setState(() => _message = '正在同步弹幕屏蔽词…');
    await widget.danmakuShieldSync.sync();
    _message = '弹幕屏蔽词已同步';
  });

  /// [my新增 A5 20261209] 手动里番关联同步 (读+合并+落地+发布)。
  /// 成功/失败都给明确反馈; 失败原因摘要取自白名单脱敏的"最近失败"记录。
  Future<void> _syncAdultBgmAssoc() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      _message = '正在同步里番关联…';
    });
    try {
      final webDav = WebDav();
      if (!webDav.initialized) {
        await webDav.init();
      } else {
        await webDav.ping();
      }
      final applied = await AdultBgmAssocSyncService.instance.syncNow();
      if (mounted) {
        _message = '已同步（应用 $applied 条变更）';
        setState(() {});
      }
    } catch (e) {
      KazumiLogger().w('WebDAV: adult bgm assoc manual sync failed', error: e);
      if (mounted) {
        _failed = true;
        _message = '同步失败：${_assocLastFailureReason()}（详情见下方状态）';
        setState(() {});
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// [my新增 A2/A5] 首次开启确认 (两项确认缺一不开):
  /// 设备版本确认 + 数据备份确认 (首次同步自动留档原始 adultBgmMap)。
  Future<bool> _confirmAssocSyncEnable() async {
    final confirmed = await KazumiDialog.show<bool>(
      clickMaskDismiss: false,
      builder: (context) => AlertDialog(
        title: const Text('开启里番 bgm 关联同步'),
        content: const Text(
          '开启前请确认以下两点：\n\n'
          '1. 设备版本：两台设备均已升级到含本功能的版本'
          '（旧版本不识别本通道，其上的关联改动不会进入本同步）；\n\n'
          '2. 数据备份：首次同步会自动把本地 adultBgmMap 原值备份到'
          '应用数据目录（adultBgmMap_pre_migration_日期.json），'
          '之后按"逐条合并"接入云端，已知晓。\n\n'
          '说明：这是"里番 bgm 关联"的独立同步通道，与 FlareSolverr '
          '设置无关；解除关联（删除）也会同步到其他设备。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('暂不开启'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('已确认，开启'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  /// [A5] 时间格式化 (yyyy-MM-dd HH:mm); 0/负值 = "无"。
  String _fmtAssocTime(int ms) {
    if (ms <= 0) return '无';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }

  /// [A4.4] 最近失败原因 (写入侧已按白名单脱敏: 阶段/错误类型/HTTP 状态码,
  /// 不含 Cookie/Token/请求头/地址), 展示侧仅取 reason 字段。
  String _assocLastFailureReason() {
    final raw = GStorage.getSetting(
      SettingsKeys.adultBgmAssocSyncLastFailure,
    ).trim();
    if (raw.isEmpty) return '未知原因';
    try {
      final decoded = jsonDecode(raw);
      return (decoded['reason'] as String?) ?? '未知原因';
    } catch (_) {
      return '未知原因';
    }
  }

  /// [A5 硬性] 两个时间独立展示: 上次成功同步 / 最近失败; 从未则"无"。
  String _assocStatusText() {
    final okAt = GStorage.getSetting(SettingsKeys.adultBgmAssocSyncUpdatedAt);
    final raw = GStorage.getSetting(
      SettingsKeys.adultBgmAssocSyncLastFailure,
    ).trim();
    var failText = '无';
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        final ts = (decoded['ts'] as num?)?.toInt() ?? 0;
        failText =
            '${_fmtAssocTime(ts)} · ${(decoded['reason'] as String?) ?? ''}';
      } catch (_) {
        failText = '记录损坏';
      }
    }
    return '上次成功同步：${_fmtAssocTime(okAt)}\n最近失败：$failText';
  }

  /// [my新增] 修复旧版同步 bug 造成的分区错乱: 合并云端 → 迁回误记
  /// 为表番的源直连条目 → 以本地为准重建云端快照。
  Future<void> _repairCollectSections() async {
    final confirmed = await KazumiDialog.show<bool>(
      builder: (context) => AlertDialog(
        title: const Text('修复收藏分区并重建云快照'),
        content: const Text(
          '将先合并云端收藏到本地, 把被旧版同步误记为表番的源直连条目'
          '迁回里番区, 然后以本地为准覆盖云端收藏快照。\n\n'
          '用于修复“里番跑进追番 / 里番收藏清空”的问题。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('开始修复'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _run(() async {
      final webDav = WebDav();
      if (!webDav.initialized) {
        await webDav.init();
      } else {
        await webDav.ping();
      }
      if (mounted) setState(() => _message = '正在合并云端收藏…');
      final count = await webDav.repairCollectSectionsAndRebuildSnapshot();
      _message = count > 0 ? '已迁回 $count 条并重建云快照' : '未发现误迁移条目，云快照已按本地重建';
    });
  }

  /// [my新增 20261206] "最近同步状态"文案：记录每个目标最近一次发布失败
  /// （任何失败类型都记），显示目标、原因、时间、持有者 deviceId 前 4 位；
  /// 该目标发布成功后清除。全部正常时显示"正常"。只读展示，不加按钮。
  String _publishStatusText() {
    final failures = WebDav().lastPublishFailures;
    if (failures.isEmpty) return '正常';
    return failures.values
        .map((failure) {
          final label = WebDav.publishTargetLabel(failure.targetPath);
          final time =
              '${failure.time.hour.toString().padLeft(2, '0')}:${failure.time.minute.toString().padLeft(2, '0')}';
          final holder = failure.holderDeviceId;
          final holderText = (holder == null || holder.isEmpty)
              ? ''
              : '，持有者 ${holder.substring(0, holder.length.clamp(0, 4))}';
          return '$label：${failure.reason}（$time$holderText）';
        })
        .join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final enabled = GStorage.getSetting(SettingsKeys.webDavEnable);
    final history = GStorage.getSetting(SettingsKeys.webDavEnableHistory);
    final collect = GStorage.getSetting(SettingsKeys.webDavEnableCollect);
    final shield = GStorage.getSetting(SettingsKeys.webDavEnableDanmakuShield);
    final pluginSync = GStorage.getSetting(SettingsKeys.webDavEnablePluginSync);
    final settingsSync = GStorage.getSetting(
      SettingsKeys.webDavEnableSettingsSync,
    );
    // [my新增 A5] 里番 bgm 关联独立开关
    final assocSync = GStorage.getSetting(
      SettingsKeys.webDavEnableAdultBgmAssocSync,
    );
    final url = GStorage.getSetting(SettingsKeys.webDavURL).trim();
    final configured = url.isNotEmpty;
    final host = Uri.tryParse(url)?.host;
    return PopScope(
      canPop: !_busy,
      child: SettingsDetailScaffold(
        title: const Text('多设备同步'),
        body: SyncPageBody(
          maxWidth: 720,
          children: [
            const SyncPageIntro(
              icon: Icons.devices_rounded,
              title: 'WebDAV',
              description: '连接自己的云盘，同步观看记录、收藏与弹幕屏蔽词。',
            ),
            SettingsSection(
              margin: EdgeInsets.zero,
              tiles: [
                SettingsTile(
                  leading: Icons.dns_rounded,
                  title: Text(configured ? '同步服务器' : '连接你的云盘'),
                  description: Text(
                    configured
                        ? (host == null || host.isEmpty ? '已保存服务器地址' : host)
                        : '需要支持 WebDAV 的云盘或服务器',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  enabled: !_busy,
                  onPressed: (_) => _configure(),
                ),
                SettingsTile.switchTile(
                  leading: Icons.cloud_sync_rounded,
                  title: const Text('启用 WebDAV'),
                  description: Text(
                    configured
                        ? (enabled ? '已开启，选择下方要同步的内容' : '开启后选择要同步的内容')
                        : '请先配置服务器',
                  ),
                  initialValue: enabled,
                  enabled: configured && !_busy,
                  onToggle: (value) => _setEnabled(value ?? !enabled),
                ),
                // [my新增 20261206] 最近发布失败状态（只读展示，无按钮；
                // 全部正常时显示"正常"）。
                SettingsTile(
                  leading: Icons.info_outline_rounded,
                  title: const Text('最近同步状态'),
                  description: Text(
                    _publishStatusText(),
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            SettingsSection(
              title: const Text('同步内容'),
              margin: EdgeInsets.zero,
              tiles: [
                SettingsTile.switchTile(
                  leading: Icons.history_rounded,
                  title: const Text('观看记录'),
                  description: const Text('自动同步播放进度与历史记录'),
                  initialValue: history,
                  enabled: enabled && !_busy,
                  onToggle: (value) async {
                    await GStorage.putSetting(
                      SettingsKeys.webDavEnableHistory,
                      value ?? !history,
                    );
                    if (mounted) setState(() {});
                  },
                ),
                SettingsTile.switchTile(
                  leading: Icons.favorite_rounded,
                  title: const Text('收藏'),
                  description: const Text('在收藏页同步所有追番分类'),
                  initialValue: collect,
                  enabled: enabled && !_busy,
                  onToggle: (value) async {
                    await GStorage.putSetting(
                      SettingsKeys.webDavEnableCollect,
                      value ?? !collect,
                    );
                    if (mounted) setState(() {});
                  },
                ),
                SettingsTile.switchTile(
                  leading: Icons.filter_alt_rounded,
                  title: const Text('弹幕屏蔽词'),
                  description: const Text('启动和修改规则后自动同步，包含关键词与正则表达式'),
                  initialValue: shield,
                  enabled: enabled && !_busy,
                  onToggle: (value) async {
                    final syncEnabled = value ?? !shield;
                    await GStorage.putSetting(
                      SettingsKeys.webDavEnableDanmakuShield,
                      syncEnabled,
                    );
                    if (!mounted) return;
                    setState(() {});
                    if (syncEnabled) await _syncDanmakuShield();
                  },
                ),
                SettingsTile.switchTile(
                  leading: Icons.extension_rounded,
                  title: const Text('插件列表'),
                  description: const Text('同步规则源清单, 重装免逐个重装'),
                  initialValue: pluginSync,
                  enabled: enabled && !_busy,
                  onToggle: (value) async {
                    await GStorage.putSetting(
                      SettingsKeys.webDavEnablePluginSync,
                      value ?? !pluginSync,
                    );
                    if (mounted) setState(() {});
                  },
                ),
                SettingsTile.switchTile(
                  leading: Icons.tune_rounded,
                  title: const Text('应用设置'),
                  description: const Text('同步代理/播放器/下载等设置 (登录凭据不入云)'),
                  initialValue: settingsSync,
                  enabled: enabled && !_busy,
                  onToggle: (value) async {
                    await GStorage.putSetting(
                      SettingsKeys.webDavEnableSettingsSync,
                      value ?? !settingsSync,
                    );
                    if (mounted) setState(() {});
                  },
                ),
                // [my新增 A5 20261209] 里番 bgm 关联独立同步 (方案C)。
                // 首次开启须完成设备版本+数据备份两项确认; 未确认保持关闭。
                SettingsTile.switchTile(
                  leading: Icons.link_rounded,
                  title: const Text('同步里番 bgm 关联'),
                  description: const Text(
                    '独立通道逐条合并，删除也会同步；与 FlareSolverr 设置无关',
                  ),
                  initialValue: assocSync,
                  enabled: enabled && !_busy,
                  onToggle: (value) async {
                    final target = value ?? !assocSync;
                    if (target) {
                      final confirmed = await _confirmAssocSyncEnable();
                      if (!confirmed) {
                        if (mounted) setState(() {});
                        return; // 未确认保持关闭
                      }
                    }
                    await GStorage.putSetting(
                      SettingsKeys.webDavEnableAdultBgmAssocSync,
                      target,
                    );
                    if (mounted) setState(() {});
                    if (target) await _syncAdultBgmAssoc(); // 开启即首推
                  },
                ),
                // [A5 硬性] 上次成功同步 / 最近失败 两个时间独立展示
                SettingsTile(
                  leading: Icons.schedule_rounded,
                  title: const Text('里番关联同步状态'),
                  description: Text(
                    _assocStatusText(),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            SettingsSection(
              title: const Text('维护'),
              margin: EdgeInsets.zero,
              tiles: [
                SettingsTile(
                  leading: Icons.healing_rounded,
                  title: const Text('修复收藏分区并重建云快照'),
                  description: const Text('把误记为表番的源直连条目迁回里番区，再以本地为准覆盖云端收藏'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  enabled: enabled && collect && !_busy,
                  onPressed: (_) => _repairCollectSections(),
                ),
              ],
            ),
            StateActionButton(
              onPressed: enabled && !_busy ? _syncHistory : null,
              text: _busy ? '请稍候…' : '立即同步观看记录',
              icon: Icons.sync_rounded,
            ),
            StateActionButton.tonal(
              onPressed: enabled && shield && !_busy
                  ? _syncDanmakuShield
                  : null,
              text: '立即同步弹幕屏蔽词',
              icon: Icons.sync_rounded,
            ),
            StateActionButton.tonal(
              onPressed: enabled && pluginSync && !_busy ? _syncPlugins : null,
              text: '立即同步插件列表',
              icon: Icons.sync_rounded,
            ),
            StateActionButton.tonal(
              onPressed: enabled && settingsSync && !_busy
                  ? _syncSettingsNow
                  : null,
              text: '立即同步应用设置',
              icon: Icons.sync_rounded,
            ),
            // [my新增 A5] 手动里番关联同步 (开关关闭时禁用; 关闭态手动点击
            // 走不到 — 服务侧 syncNow 也会明确抛"未开启", 不静默)
            StateActionButton.tonal(
              onPressed: enabled && assocSync && !_busy
                  ? _syncAdultBgmAssoc
                  : null,
              text: '立即同步里番关联',
              icon: Icons.sync_rounded,
            ),
            if (_message != null)
              SyncFeedback(message: _message!, error: _failed, busy: _busy),
          ],
        ),
      ),
    );
  }
}
