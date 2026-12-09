import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;
import 'package:path_provider/path_provider.dart';
import 'package:kazumi/modules/history/history_sync.dart';
import 'package:kazumi/modules/danmaku/danmaku_shield_sync.dart';
import 'package:kazumi/modules/collect/adult_bgm_assoc_merge.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_repair.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/collect/collect_tombstone_backup.dart';
import 'package:kazumi/services/sync/history_sync_service.dart';
import 'package:kazumi/services/sync/webdav_lock_registry.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:kazumi/utils/async_serial_queue.dart';
import 'package:kazumi/utils/async_single_flight.dart';

/// [my新增 20261206] 最近一次发布失败记录（任何失败类型都记），供设置页
/// "最近同步状态"只读展示；该目标发布成功后清除。
/// [my优化 20261206] 收藏条目内容指纹（覆盖全部 Hive 持久化字段），用于
/// "内容无变化则跳过发布"。非持久化字段（metaTags/interest/nsfwFlag）不
/// 参与比较——云端同样不携带它们。map 字段按键排序，避免序列化顺序造成
/// 假差异。
@visibleForTesting
String collectibleFingerprint(CollectedBangumi entry) {
  final item = entry.bangumiItem;
  final images = {
    for (final key in (item.images.keys.toList()..sort()))
      key: item.images[key],
  };
  final tags = [
    for (final tag in item.tags)
      {'name': tag.name, 'count': tag.count, 'totalCount': tag.totalCount},
  ]..sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
  final alias = item.alias.toList()..sort();
  final assoc = entry.bgmAssoc == null
      ? null
      : {
          for (final key in (entry.bgmAssoc!.keys.toList()..sort()))
            key: entry.bgmAssoc![key],
        };
  return jsonEncode({
    'id': item.id,
    'type': item.type,
    'name': item.name,
    'nameCn': item.nameCn,
    'summary': item.summary,
    'airDate': item.airDate,
    'airWeekday': item.airWeekday,
    'rank': item.rank,
    'images': images,
    'tags': tags,
    'alias': alias,
    'ratingScore': item.ratingScore,
    'votes': item.votes,
    'votesCount': item.votesCount,
    'info': item.info,
    'collectType': entry.type,
    'section': entry.section,
    'time': entry.time.millisecondsSinceEpoch,
    'bgmAssoc': assoc,
  });
}

/// [my优化 20261206] 变更记录指纹（覆盖全部 Hive 字段）。
@visibleForTesting
String collectChangeFingerprint(CollectedBangumiChange change) => jsonEncode({
  'id': change.id,
  'bangumiID': change.bangumiID,
  'action': change.action,
  'type': change.type,
  'timestamp': change.timestamp,
});

@visibleForTesting
bool collectiblesEquivalent(
  List<CollectedBangumi> a,
  List<CollectedBangumi> b,
) {
  if (a.length != b.length) return false;
  final fa = a.map(collectibleFingerprint).toList()..sort();
  final fb = b.map(collectibleFingerprint).toList()..sort();
  for (var i = 0; i < fa.length; i++) {
    if (fa[i] != fb[i]) return false;
  }
  return true;
}

@visibleForTesting
bool collectChangesEquivalent(
  List<CollectedBangumiChange> a,
  List<CollectedBangumiChange> b,
) {
  if (a.length != b.length) return false;
  final fa = a.map(collectChangeFingerprint).toList()..sort();
  final fb = b.map(collectChangeFingerprint).toList()..sort();
  for (var i = 0; i < fa.length; i++) {
    if (fa[i] != fb[i]) return false;
  }
  return true;
}

class WebDavPublishFailureRecord {
  const WebDavPublishFailureRecord({
    required this.targetPath,
    required this.reason,
    required this.time,
    this.holderDeviceId,
  });

  final String targetPath;
  final String reason;
  final DateTime time;

  /// 锁类失败的持有者 deviceId（取自异常 details['holder']，可能为空）。
  final String? holderDeviceId;
}

/// [my新增 A4.2 20261209] 远端关联文件存在但结构损坏 — 中止本次同步专用
/// 异常 (禁止按空数据合并后覆盖远端; 不自动修复、不上传)。
class AdultBgmAssocCorruptException implements Exception {
  const AdultBgmAssocCorruptException(this.reason);
  final String reason;

  @override
  String toString() => 'adultBgmAssoc 远端文件损坏: $reason';
}

/// [my新增 A4] merge 回调产出: 待发布 payload + 本地应用变更数 (反馈用)。
class AdultBgmAssocSyncOutcome {
  const AdultBgmAssocSyncOutcome({
    required this.payload,
    required this.appliedChanges,
  });
  final String payload;
  final int appliedChanges;
}

/// [my修复 F1 20261128] 生产 WebDavPublishOps：基于 webdav_client 原始请求
/// 拿精确 HTTP 状态码（规避包内 wdCopyMove 把 409 当"父目录缺失"无限重试的
/// 陷阱——坚果云对"目标已存在"返回的正是 409 DuplicateName，锁的原子
/// test-and-set 必须区分 201/409）。
class _WebDavClientPublishOps implements WebDavPublishOps {
  _WebDavClientPublishOps(this.client);

  final webdav.Client client;

  Future<Response<dynamic>> _req(
    String method,
    String path, {
    dynamic data,
    void Function(Options)? optionsHandler,
  }) {
    return client.c.req<dynamic>(
      client,
      method,
      path,
      data: data,
      optionsHandler: optionsHandler,
    );
  }

  String _destinationHeader(String destinationPath) {
    final base = client.uri.endsWith('/') ? client.uri : '${client.uri}/';
    final relative = destinationPath.startsWith('/')
        ? destinationPath.substring(1)
        : destinationPath;
    return Uri.encodeFull('$base$relative');
  }

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    final data = await File(localFilePath).readAsBytes();
    final resp = await _req('PUT', remotePath, data: data);
    return resp.statusCode ?? 0;
  }

  @override
  Future<WebDavGetResult> getBytes(String remotePath) async {
    final resp = await _req(
      'GET',
      remotePath,
      optionsHandler: (options) => options.responseType = ResponseType.bytes,
    );
    final status = resp.statusCode ?? 0;
    final data = resp.data;
    if (status == 200 && data is List<int>) {
      return WebDavGetResult(status, data);
    }
    return WebDavGetResult(status, null);
  }

  @override
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath) async {
    final resp = await _req(
      'COPY',
      sourcePath,
      optionsHandler: (options) {
        options.headers?['destination'] = _destinationHeader(destinationPath);
        options.headers?['overwrite'] = 'F';
      },
    );
    return resp.statusCode ?? 0;
  }

  @override
  Future<int> moveNoOverwrite(String sourcePath, String destinationPath) async {
    final resp = await _req(
      'MOVE',
      sourcePath,
      optionsHandler: (options) {
        options.headers?['destination'] = _destinationHeader(destinationPath);
        options.headers?['overwrite'] = 'F';
      },
    );
    return resp.statusCode ?? 0;
  }

  @override
  Future<int> delete(String remotePath) async {
    final resp = await _req('DELETE', remotePath);
    return resp.statusCode ?? 0;
  }

  @override
  Future<List<String>> listNames(String parentPath) async {
    final entries = await client.readDir(parentPath);
    return [
      for (final entry in entries)
        if (entry.isDir != true && (entry.name ?? '').isNotEmpty)
          entry.name ?? '',
    ];
  }
}

class WebDav {
  static const String _syncRootPath = '/kazumiSync';
  static const String _historyRootPath = '$_syncRootPath/history';
  static const String _historyChangesPath = '$_historyRootPath/changes';
  static const String _historySnapshotPath = '$_historyRootPath/snapshot.json';
  static const String _danmakuShieldPath = '$_syncRootPath/danmakuShield';

  late String webDavURL;
  late String webDavUsername;
  late String webDavPassword;
  late Directory webDavLocalTempDirectory;
  late webdav.Client client;

  bool initialized = false;
  static const Duration _staleRunDirectoryAge = Duration(hours: 24);

  final AsyncSingleFlight<void> _historySyncSingleFlight =
      AsyncSingleFlight<void>();
  final AsyncSerialQueue _webDavOperationQueue = AsyncSerialQueue();
  final WebDavRemoteFileCommitter _remoteFileCommitter =
      const WebDavRemoteFileCommitter();
  final WebDavRemoteFileReader _remoteFileReader =
      const WebDavRemoteFileReader();

  /// [my修复 F1] 发布低层操作注入点（单测用内存 WebDAV 语义替代真实请求，
  /// 同时覆盖锁/恢复点/代际比对全序列）。
  @visibleForTesting
  WebDavPublishOps? publishOpsOverride;

  /// [my新增 20261206] client 注入点（单测用：_init 需 ping 通过才会走到
  /// 启动清理；配合 publishOpsOverride 实现零网络初始化测试）。
  @visibleForTesting
  webdav.Client? clientOverride;

  /// [my新增 20261206] 目标路径 → 最近一次发布失败（设置页只读展示）。
  final Map<String, WebDavPublishFailureRecord> lastPublishFailures = {};

  /// [my新增 20261206] 锁类失败连续计数（按目标路径，发布成功清零）。
  final Map<String, int> _lockFailureStreaks = {};

  /// [my新增 20261206] 本次运行已弹过"连续锁失败"提示的目标（每目标一次）。
  final Set<String> _lockToastShown = {};

  /// [my新增 20261206] 发布锁登记表（本机文件 pendingLocks.json，永不同步、
  /// 不含凭据）。懒创建（webDavLocalTempDirectory 在 _init 里才就绪）。
  WebDavLockRegistry? _lockRegistry;

  WebDavLockRegistry get _publishLockRegistry {
    final existing = _lockRegistry;
    if (existing != null) return existing;
    final created = WebDavFileLockRegistry(
      File(
        '${webDavLocalTempDirectory.path}${Platform.pathSeparator}pendingLocks.json',
      ),
    );
    _lockRegistry = created;
    return created;
  }

  String? _cachedPublishDeviceId;

  bool get isHistorySyncing => _historySyncSingleFlight.isRunning;

  WebDav._internal();
  static final WebDav _instance = WebDav._internal();
  factory WebDav() => _instance;

  Future<void> init() => _runWebDavExclusive(_init);

  Future<void> _init() async {
    initialized = false;
    var directory = await getApplicationSupportDirectory();
    webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    webDavURL = GStorage.getSetting(SettingsKeys.webDavURL);
    webDavUsername = GStorage.getSetting(SettingsKeys.webDavUsername);
    webDavPassword = GStorage.getSetting(SettingsKeys.webDavPassword);
    if (webDavURL.isEmpty) {
      throw Exception('请先填写WebDAV URL');
    }
    // [my新增 20261206] 测试可注入内存 client（生产恒为 null）。
    client =
        clientOverride ??
        webdav.newClient(
          webDavURL,
          user: webDavUsername,
          password: webDavPassword,
          debug: false,
        );
    client.setHeaders({'accept-charset': 'utf-8'});
    client.c.options.contentType = 'application/octet-stream';
    // [my新增] 自建 WebDAV 服务器自签证书信任开关 (默认关; 仅自建
    // rclone serve webdav 等场景使用, 公共云盘保持关闭)。
    // createHttpClient=握手期接受自签 (OS 拒绝发生在 badCertificateCallback
    // 阶段, validateCertificate 管不到); validateCertificate=叶证书二道确认。
    if (GStorage.getSetting(SettingsKeys.webDavTrustSelfSigned)) {
      final adapter = client.c.httpClientAdapter;
      if (adapter is IOHttpClientAdapter) {
        adapter.createHttpClient = () =>
            HttpClient()..badCertificateCallback = (cert, host, port) => true;
        adapter.validateCertificate = (cert, host, port) => true;
      }
    }
    try {
      await client.ping();
      await _ensureRemoteDirectory(_syncRootPath);
      await _ensureLocalTempDirectory();
      // [my新增 20261206] 启动清理：删除本机登记且事务已结束的遗留发布锁
      // （12-02 泄漏锁阻塞发布 2.5 天的教训）。_init 在串行队列内执行，
      // 此刻无本进程发布在途；清理失败不影响初始化；登记为空时零请求。
      try {
        await _remoteFileCommitter.cleanupRegisteredLocks(
          _publishOps(),
          _publishLockRegistry,
        );
      } catch (e) {
        KazumiLogger().w('WebDav: 启动清理发布锁登记失败（跳过）', error: e);
      }
      initialized = true;
      KazumiLogger().i('WebDav: webDav backup directory ready');
    } catch (e) {
      KazumiLogger().e('WebDav: WebDAV ping failed', error: e);
      rethrow;
    }
  }

  Future<void> setEnabled(bool enabled) async {
    if (enabled && !initialized) await init();
    if (!enabled) {
      // Collection sync reads its own flag independently of the master switch.
      await GStorage.putSetting(SettingsKeys.webDavEnableHistory, false);
      await GStorage.putSetting(SettingsKeys.webDavEnableCollect, false);
      await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, false);
      // [my新增 A4] 里番 bgm 关联独立通道同属总闸下位开关, 总闸关时清零
      await GStorage.putSetting(SettingsKeys.webDavEnableAdultBgmAssocSync, false);
    }
    await GStorage.putSetting(SettingsKeys.webDavEnable, enabled);
  }

  Future<T> _runWebDavExclusive<T>(Future<T> Function() action) {
    return _webDavOperationQueue.run(action);
  }

  bool get isDanmakuShieldSyncEnabled =>
      GStorage.getSetting(SettingsKeys.webDavEnable) &&
      GStorage.getSetting(SettingsKeys.webDavEnableDanmakuShield);

  static const String _danmakuAlignmentPath = '$_syncRootPath/danmakuAlignment';

  /// [my新增 A4 20261209] 里番 bgm 关联独立同步通道 (方案C) — 单文件
  /// `/kazumiSync/adultBgmAssoc.json`, 逐条合并 + 墓碑。
  static const String _adultBgmAssocPath = '$_syncRootPath/adultBgmAssoc.json';

  bool get isAdultBgmAssocSyncEnabled =>
      GStorage.getSetting(SettingsKeys.webDavEnable) &&
      GStorage.getSetting(SettingsKeys.webDavEnableAdultBgmAssocSync);

  bool get isDanmakuAlignmentSyncEnabled =>
      GStorage.getSetting(SettingsKeys.webDavEnable) &&
      GStorage.getSetting(SettingsKeys.webDavEnableDanmakuAlignment);

  /// [my新增] 弹幕对齐表同步 (仿弹幕屏蔽词: per-device JSON, 合并回调
  /// 在服务层做时间戳新旧取舍)。
  static const String _pluginsPath = '$_syncRootPath/plugins.json';
  static const String _settingsPath = '$_syncRootPath/settings.json';

  bool get isPluginSyncEnabled =>
      GStorage.getSetting(SettingsKeys.webDavEnable) &&
      GStorage.getSetting(SettingsKeys.webDavEnablePluginSync);

  bool get isSettingsSyncEnabled =>
      GStorage.getSetting(SettingsKeys.webDavEnable) &&
      GStorage.getSetting(SettingsKeys.webDavEnableSettingsSync);

  /// [my新增] 插件清单同步: 并集合并 (按插件名), 回调在控制器层做合并裁决。
  /// [my修复 F1 20261128] 读取端多级回退 (目标缺失/损坏 → 全设备恢复点降序
  /// 回退) + 代际比对冲突时重新合并重走 (最多 1 次重试)。
  Future<void> syncPlugins({
    required Future<String> Function(String remoteJson) merge,
    required String Function() export,
  }) {
    return _runWebDavExclusive(() async {
      if (!isPluginSyncEnabled) return;
      if (!initialized) await _init();
      await _ensureLocalTempDirectory();
      await _ensureRemoteDirectory(_syncRootPath);
      final runDirectory = await webDavLocalTempDirectory.createTemp(
        'plugin-sync-',
      );
      try {
        var merged = '';
        for (var attempt = 1; attempt <= 2; attempt++) {
          final recovered = await _remoteFileReader
              .readWithRecoveryFallback<String>(
                destinationPath: _pluginsPath,
                ops: _publishOps(),
                tryDecode: (bytes) async {
                  final decoded = jsonDecodeOrNull(utf8.decode(bytes));
                  // 合法 JSON 即认为内容完整（半截 PUT 会解析失败）。
                  return decoded != null ? utf8.decode(bytes) : null;
                },
              );
          if (!isPluginSyncEnabled) return;
          merged = await merge(recovered ?? '');
          final upload = File('${runDirectory.path}/local.json');
          await upload.writeAsString(merged, flush: true);
          try {
            await _publishRemoteFile(
              sourceFilePath: upload.path,
              destinationPath: _pluginsPath,
            );
            break;
          } on WebDavPublishException catch (e) {
            if (e.kind == WebDavPublishFailureKind.generationConflict &&
                attempt < 2) {
              KazumiLogger().w(
                'WebDav: plugins.json 检测到并发发布，重新合并后重走',
                error: e,
              );
              continue;
            }
            rethrow;
          }
        }
      } finally {
        await runDirectory.delete(recursive: true);
      }
    });
  }

  /// [my新增] 设置快照同步 (排除名单外的键), 最近写入优先 (updatedAt)。
  /// [my修复 F1 20261128] 读取端多级回退 + 代际比对冲突重新合并重走。
  Future<void> syncSettings({
    required Future<Map<String, dynamic>> Function(
      Map<String, dynamic> remote,
      int remoteUpdatedAt,
    )
    merge,
    required Map<String, dynamic> Function() export,
    required int Function() localUpdatedAt,
  }) {
    return _runWebDavExclusive(() async {
      if (!isSettingsSyncEnabled) return;
      if (!initialized) await _init();
      await _ensureRemoteDirectory(_syncRootPath);
      final runDirectory = await webDavLocalTempDirectory.createTemp(
        'settings-sync-',
      );
      try {
        var merged = <String, dynamic>{};
        for (var attempt = 1; attempt <= 2; attempt++) {
          var remote = <String, dynamic>{};
          var remoteUpdatedAt = 0;
          final recoveredRoot = await _remoteFileReader
              .readWithRecoveryFallback<Map<String, dynamic>>(
                destinationPath: _settingsPath,
                ops: _publishOps(),
                tryDecode: (bytes) async {
                  final decoded = jsonDecodeOrNull(utf8.decode(bytes));
                  return decoded is Map<String, dynamic> ? decoded : null;
                },
              );
          if (recoveredRoot != null) {
            remote = recoveredRoot['_data'] is Map<String, dynamic>
                ? Map<String, dynamic>.from(recoveredRoot['_data'] as Map)
                : recoveredRoot;
            remoteUpdatedAt =
                (recoveredRoot['_updatedAt'] as num?)?.toInt() ?? 0;
          }
          if (!isSettingsSyncEnabled) return;
          merged = await merge(remote, remoteUpdatedAt);
          final payload = jsonEncode({
            '_updatedAt': localUpdatedAt(),
            '_data': merged,
          });
          final upload = File('${runDirectory.path}/local.json');
          await upload.writeAsString(payload, flush: true);
          try {
            await _publishRemoteFile(
              sourceFilePath: upload.path,
              destinationPath: _settingsPath,
            );
            break;
          } on WebDavPublishException catch (e) {
            if (e.kind == WebDavPublishFailureKind.generationConflict &&
                attempt < 2) {
              KazumiLogger().w(
                'WebDav: settings.json 检测到并发发布，重新合并后重走',
                error: e,
              );
              continue;
            }
            rethrow;
          }
        }
      } finally {
        await runDirectory.delete(recursive: true);
      }
    });
  }

  Future<void> syncDanmakuAlignment({
    required String deviceId,
    required Future<Map<String, dynamic>> Function(Map<String, dynamic>) merge,
    required Map<String, dynamic> Function() export,
  }) {
    return _runWebDavExclusive(() async {
      if (!isDanmakuAlignmentSyncEnabled) return;
      if (!initialized) await _init();
      await _ensureLocalTempDirectory();
      await _ensureRemoteDirectory(_danmakuAlignmentPath);
      final runDirectory = await webDavLocalTempDirectory.createTemp(
        'danmaku-align-sync-',
      );
      try {
        var remote = <String, dynamic>{};
        final entries = await client.readDir(_danmakuAlignmentPath);
        for (final entry in entries) {
          final name = entry.name ?? '';
          if (entry.isDir == true || !name.endsWith('.json')) continue;
          final file = File('${runDirectory.path}/$name');
          await client.read2File('$_danmakuAlignmentPath/$name', file.path);
          final decoded = jsonDecodeOrNull(await file.readAsString());
          if (decoded is Map<String, dynamic>) {
            remote = _mergeFlatAlignment(remote, decoded);
          }
        }
        if (!isDanmakuAlignmentSyncEnabled) return;
        final merged = await merge(remote);
        final upload = File('${runDirectory.path}/local.json');
        await upload.writeAsString(jsonEncode(merged), flush: true);
        final destination = '$_danmakuAlignmentPath/$deviceId.json';
        await _publishRemoteFile(
          sourceFilePath: upload.path,
          destinationPath: destination,
        );
      } finally {
        await runDirectory.delete(recursive: true);
      }
    });
  }

  /// 扁平对齐 JSON 的并集合并 (深一层 srcEp 并集, 值保留远端原样 —
  /// 新旧裁决交给服务层 merge 回调)
  Map<String, dynamic> _mergeFlatAlignment(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
  ) {
    final out = Map<String, dynamic>.of(a);
    for (final e in b.entries) {
      if (e.value is Map) {
        final existing = out[e.key];
        if (existing is Map) {
          out[e.key] = {...existing, ...e.value as Map};
        } else {
          out[e.key] = e.value;
        }
      }
    }
    return out;
  }

  dynamic jsonDecodeOrNull(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  /// [my新增 A4] 里番 bgm 关联同步: 读远端 → merge 回调 (合并 + 本地落地
  /// + export payload) → 发布。generationConflict 重试 ≤2 (A4.1 每轮
  /// 重读 + 重合并, 禁止重放旧 payload)。
  ///
  /// 读取语义 (A4.2 硬性): 404 = 不存在 → 首次同步, 以空远端初始化;
  /// 200 + 解析失败 = 损坏 → 抛 [AdultBgmAssocCorruptException] 中止
  /// (readWithRecoveryFallback 的"恢复点回退"与本通道"损坏即中止"冲突,
  /// 故改显式三态读, 仍为 1 次请求); 其他状态码 = 读取失败中止。
  Future<AdultBgmAssocSyncOutcome?> syncAdultBgmAssoc({
    required Future<AdultBgmAssocSyncOutcome> Function(
      AdultBgmAssocPayload remote,
    )
    merge,
  }) {
    return _runWebDavExclusive(() async {
      if (!isAdultBgmAssocSyncEnabled) return null;
      if (!initialized) await _init();
      await _ensureLocalTempDirectory();
      await _ensureRemoteDirectory(_syncRootPath);
      final runDirectory = await webDavLocalTempDirectory.createTemp(
        'adult-bgm-assoc-sync-',
      );
      try {
        AdultBgmAssocSyncOutcome? outcome;
        for (var attempt = 1; attempt <= 2; attempt++) {
          final get = await _publishOps().getBytes(_adultBgmAssocPath);
          AdultBgmAssocPayload remote;
          if (get.statusCode == 404) {
            remote = AdultBgmAssocPayload.empty; // 不存在 → 首次同步初始化
          } else if (get.statusCode == 200 && get.bytes != null) {
            try {
              remote = decodeAdultBgmAssocPayload(utf8.decode(get.bytes!));
            } on AdultBgmAssocPayloadFormatException catch (e) {
              throw AdultBgmAssocCorruptException(e.reason);
            } on FormatException catch (e) {
              throw AdultBgmAssocCorruptException('utf8/json 解码失败 ($e)');
            }
          } else {
            throw Exception('adultBgmAssoc 读取失败 (HTTP ${get.statusCode})');
          }
          if (!isAdultBgmAssocSyncEnabled) return null;
          outcome = await merge(remote);
          final upload = File('${runDirectory.path}/local.json');
          await upload.writeAsString(outcome.payload, flush: true);
          try {
            await _publishRemoteFile(
              sourceFilePath: upload.path,
              destinationPath: _adultBgmAssocPath,
            );
            break;
          } on WebDavPublishException catch (e) {
            if (e.kind == WebDavPublishFailureKind.generationConflict &&
                attempt < 2) {
              KazumiLogger().w(
                'WebDav: adultBgmAssoc.json 检测到并发发布，重新合并后重走',
                error: e,
              );
              continue; // A4.1: 重读 + 重合并 (merge 回调内重新 export)
            }
            rethrow;
          }
        }
        return outcome;
      } finally {
        await runDirectory.delete(recursive: true);
      }
    });
  }

  Future<void> syncDanmakuShield({
    required String deviceId,
    required Future<DanmakuShieldSyncState> Function(DanmakuShieldSyncState)
    merge,
  }) {
    // Queue every request: an edit during an upload needs another pass.
    return _runWebDavExclusive(() async {
      if (!isDanmakuShieldSyncEnabled) return;
      if (!initialized) await _init();
      await _ensureLocalTempDirectory();
      await _ensureRemoteDirectory(_danmakuShieldPath);
      final runDirectory = await webDavLocalTempDirectory.createTemp(
        'danmaku-shield-sync-',
      );
      try {
        var remote = DanmakuShieldSyncState();
        final entries = await client.readDir(_danmakuShieldPath);
        var index = 0;
        for (final entry in entries) {
          final name = entry.name ?? '';
          if (entry.isDir == true ||
              !RegExp(r'^[0-9a-f]{32}\.json$').hasMatch(name)) {
            continue;
          }
          final file = File('${runDirectory.path}/remote-${index++}.json');
          await client.read2File('$_danmakuShieldPath/$name', file.path);
          remote = remote.merge(
            DanmakuShieldSyncState.decode(await file.readAsString()),
          );
        }
        if (!isDanmakuShieldSyncEnabled) return;
        final merged = await merge(remote);
        final upload = File('${runDirectory.path}/local.json');
        await upload.writeAsString(merged.encode(), flush: true);
        // Per-device files prevent simultaneous uploads from losing edits.
        final destination = '$_danmakuShieldPath/$deviceId.json';
        await _publishRemoteFile(
          sourceFilePath: upload.path,
          destinationPath: destination,
        );
      } finally {
        try {
          await runDirectory.delete(recursive: true);
        } catch (e) {
          KazumiLogger().w(
            'WebDav: failed to clean danmaku shield sync files',
            error: e,
          );
        }
      }
    });
  }

  Future<void> _updateBox(String boxName) async {
    var directory = await getApplicationSupportDirectory();
    final localFilePath = '${directory.path}/hive/$boxName.hive';
    final tempFilePath = '${webDavLocalTempDirectory.path}/$boxName.tmp';
    final webDavPath = '$_syncRootPath/$boxName.tmp';
    await File(localFilePath).copy(tempFilePath);
    await _publishRemoteFile(
      sourceFilePath: tempFilePath,
      destinationPath: webDavPath,
    );
    try {
      await File(tempFilePath).delete();
    } catch (_) {}
  }

  Future<void> syncHistory() {
    return _historySyncSingleFlight.run(() async {
      try {
        await _runWebDavExclusive(_syncHistory);
      } catch (e) {
        KazumiLogger().e('WebDav: history sync failed', error: e);
        rethrow;
      }
    });
  }

  Future<void> updateCollectibles() async {
    try {
      await _runWebDavExclusive(() async {
        await _updateBox('collectibles');
        if (GStorage.collectChanges.isNotEmpty) {
          await _updateBox('collectchanges');
        }
      });
    } catch (e) {
      KazumiLogger().e('WebDav: update collectibles failed', error: e);
      rethrow;
    }
  }

  /// [my修复 F1 20261128] 读取远端收藏 box（带恢复点多级回退）：
  /// 目标缺失/下载失败/内容解析失败 → 枚举全设备恢复点降序回退。
  /// 内容解析也纳入 tryDecode（中断残留的半截 Hive 文件解析必失败）。
  Future<List<CollectedBangumi>> _readRemoteCollectibles(
    Directory scratchDirectory,
  ) async {
    final localFile = File(
      '${scratchDirectory.path}${Platform.pathSeparator}collectibles.tmp',
    );
    final result = await _remoteFileReader
        .readWithRecoveryFallback<List<CollectedBangumi>>(
          destinationPath: '$_syncRootPath/collectibles.tmp',
          ops: _publishOps(),
          tryDecode: (bytes) async {
            await localFile.writeAsBytes(bytes, flush: true);
            return GStorage.getCollectiblesFromFile(localFile.path);
          },
        );
    return result ?? const [];
  }

  Future<List<CollectedBangumiChange>> _readRemoteCollectChanges(
    Directory scratchDirectory,
  ) async {
    final localFile = File(
      '${scratchDirectory.path}${Platform.pathSeparator}collectchanges.tmp',
    );
    final result = await _remoteFileReader
        .readWithRecoveryFallback<List<CollectedBangumiChange>>(
          destinationPath: '$_syncRootPath/collectchanges.tmp',
          ops: _publishOps(),
          tryDecode: (bytes) async {
            await localFile.writeAsBytes(bytes, flush: true);
            return GStorage.getCollectChangesFromFile(localFile.path);
          },
        );
    return result ?? const [];
  }

  /// [my新增] 修复收藏分区并重建云端快照 (一次串行事务内完成):
  /// 1. 下载云端 collectibles/collectchanges 并合并进本地 (不丢其他设备变更);
  /// 2. 把被旧版同步 bug 误记为表番的源直连条目迁回里番区 (section=1);
  /// 3. 用修复后的本地库整包覆盖云端快照。
  /// 返回迁回的条目数。
  Future<int> repairCollectSectionsAndRebuildSnapshot() async {
    try {
      return await _runWebDavExclusive(() async {
        final files = await client.readDir(_syncRootPath);
        final collectiblesExists = files.any(
          (file) => file.name == 'collectibles.tmp',
        );
        final changesExists = files.any(
          (file) => file.name == 'collectchanges.tmp',
        );
        List<CollectedBangumi> remoteCollectibles = [];
        List<CollectedBangumiChange> remoteChanges = [];
        final scratch = await webDavLocalTempDirectory.createTemp(
          'collect-repair-',
        );
        try {
          if (collectiblesExists) {
            remoteCollectibles = await _readRemoteCollectibles(scratch);
          }
          if (changesExists) {
            remoteChanges = await _readRemoteCollectChanges(scratch);
          }
        } catch (e) {
          KazumiLogger().e('WebDav: read remote collectibles failed', error: e);
          throw Exception('WebDav: read remote collectibles failed');
        } finally {
          try {
            await scratch.delete(recursive: true);
          } catch (_) {}
        }
        if (remoteCollectibles.isNotEmpty || remoteChanges.isNotEmpty) {
          // [my修改 20261206] 传入墓碑备份目录，合并后收尾（上传/清理/提示）。
          final patch = await GStorage.patchCollectibles(
            remoteCollectibles,
            remoteChanges,
            removedBackupDirectory: _removedCollectiblesBackupDirectory(),
          );
          await _afterTombstoneRemoval(patch);
        }
        final repaired = GStorage.collectibles.values
            .where(CollectSectionRepair.isMisplacedDirectCollectible)
            .toList();
        for (final collectible in repaired) {
          collectible.section = 1;
          await GStorage.putCollectible(collectible);
        }
        await GStorage.collectibles.flush();
        await GStorage.collectChanges.flush();
        // [my优化 20261206] 同为"无变化跳过发布"（见 _syncCollectibles）。
        if (collectiblesEquivalent(
          GStorage.collectibles.values.toList(),
          remoteCollectibles,
        )) {
          KazumiLogger().i('WebDav: 修复后收藏快照无变化，跳过发布');
        } else {
          await _updateBox('collectibles');
        }
        if (GStorage.collectChanges.isNotEmpty) {
          if (collectChangesEquivalent(
            GStorage.collectChanges.values.toList(),
            remoteChanges,
          )) {
            KazumiLogger().i('WebDav: 修复后变更日志无变化，跳过发布');
          } else {
            await _updateBox('collectchanges');
          }
        }
        KazumiLogger().i(
          'WebDav: repaired ${repaired.length} misplaced collect sections',
        );
        return repaired.length;
      });
    } catch (e) {
      KazumiLogger().e('WebDav: repair collect sections failed', error: e);
      rethrow;
    }
  }

  Future<void> syncCollectibles() async {
    return _runWebDavExclusive(_syncCollectibles);
  }

  /// [my修复 F1 20261128] box 读取走恢复点多级回退（半截目标不再阻断同步）。
  Future<void> _syncCollectibles() async {
    final files = await client.readDir(_syncRootPath);
    final collectiblesExists = files.any(
      (file) => file.name == 'collectibles.tmp',
    );
    final changesExists = files.any(
      (file) => file.name == 'collectchanges.tmp',
    );
    if (!collectiblesExists && !changesExists) {
      await _updateBox('collectibles');
      if (GStorage.collectChanges.isNotEmpty) {
        await _updateBox('collectchanges');
      }
      return;
    }

    final scratch = await webDavLocalTempDirectory.createTemp('collect-sync-');
    var remoteCollectibles = const <CollectedBangumi>[];
    var remoteChanges = const <CollectedBangumiChange>[];
    try {
      remoteCollectibles = collectiblesExists
          ? await _readRemoteCollectibles(scratch)
          : const <CollectedBangumi>[];
      remoteChanges = changesExists
          ? await _readRemoteCollectChanges(scratch)
          : const <CollectedBangumiChange>[];
      if (remoteChanges.isNotEmpty || remoteCollectibles.isNotEmpty) {
        // [my修改 20261206] 传入墓碑备份目录，合并后收尾（上传/清理/提示）。
        final patch = await GStorage.patchCollectibles(
          remoteCollectibles,
          remoteChanges,
          removedBackupDirectory: _removedCollectiblesBackupDirectory(),
        );
        await _afterTombstoneRemoval(patch);
      }
    } finally {
      try {
        await scratch.delete(recursive: true);
      } catch (_) {}
    }
    // [my优化 20261206] 内容无变化则跳过发布：一次"空同步"（重复点同步）
    // 从 ~34 个请求（两次发布）降到只读。坚果云限额按请求数计（600/30min）。
    if (collectiblesEquivalent(
      GStorage.collectibles.values.toList(),
      remoteCollectibles,
    )) {
      KazumiLogger().i('WebDav: 收藏快照无变化，跳过发布');
    } else {
      await _updateBox('collectibles');
    }
    if (GStorage.collectChanges.isNotEmpty) {
      if (collectChangesEquivalent(
        GStorage.collectChanges.values.toList(),
        remoteChanges,
      )) {
        KazumiLogger().i('WebDav: 收藏变更日志无变化，跳过发布');
      } else {
        await _updateBox('collectchanges');
      }
    }
  }

  // ---- [my新增 20261206] 删除传播安全网：墓碑备份收尾 ----

  /// 墓碑移除条目的本机备份落盘目录（patchCollectibles 写、本函数组上传）。
  Directory _removedCollectiblesBackupDirectory() => Directory(
    '${webDavLocalTempDirectory.path}${Platform.pathSeparator}removedByCollectSync',
  );

  /// 收藏同步后的墓碑收尾：上传备份（唯一名、不走锁、best-effort）→
  /// 清过期远端备份（30 天）→ 移除 ≥20 条 toast 一次。调用点已在
  /// _runWebDavExclusive 内。WARNING 只记数量，不记条目标题。
  Future<void> _afterTombstoneRemoval(CollectPatchResult patch) async {
    if (patch.backupFile == null) return;
    var uploaded = false;
    try {
      uploaded = await uploadRemovedCollectiblesBackup(patch.backupFile!);
    } catch (_) {}
    await _cleanupExpiredRemovedCollectibles();
    KazumiLogger().w(
      'Collect: 同步移除 ${patch.removedEntries.length} 条收藏'
      '（另一设备的删除），已备份，上传=${uploaded ? '成功' : '失败'}',
    );
    if (patch.removedEntries.length >= 20) {
      try {
        KazumiDialog.showToast(
          message: '已按其他设备的删除移除 ${patch.removedEntries.length} 条收藏，已备份',
        );
      } catch (_) {}
    }
  }

  /// 上传本机墓碑备份到
  /// `/kazumiSync/removedCollectibles.<发布设备号>.<时间戳>.json`。
  /// 文件名唯一、不覆盖任何东西，**不走发布锁**。状态码非 200/201/204 或
  /// 网络层故障 → 只记 WARNING 返回 false（本机那份仍在，同步不中断）。
  @visibleForTesting
  Future<bool> uploadRemovedCollectiblesBackup(File backupFile) async {
    try {
      final name = backupFile.uri.pathSegments.last;
      // 本机备份文件名 = <yyyyMMdd-HHmmss>.json（writeLocal 约定），时间戳
      // 串直接从文件名推出（与 CollectPatchResult 的两字段约定一致）。
      if (!name.endsWith('.json')) {
        KazumiLogger().w('Collect: 墓碑备份文件名异常，跳过上传');
        return false;
      }
      final stamp = name.substring(0, name.length - '.json'.length);
      final remotePath =
          '$_syncRootPath/'
          '${CollectTombstoneBackup.remoteNamePrefix}'
          '${await _publishDeviceId()}.$stamp.json';
      final status = await _publishOps().putFromFile(
        backupFile.path,
        remotePath,
      );
      if (status != 200 && status != 201 && status != 204) {
        KazumiLogger().w('Collect: 墓碑备份上传失败 status=$status（本机备份仍在）');
        return false;
      }
      return true;
    } catch (e) {
      KazumiLogger().w('Collect: 墓碑备份上传失败（本机备份仍在）', error: e);
      return false;
    }
  }

  /// 清理过期远端墓碑备份（>30 天；逐个删除，失败忽略）。零网络副作用
  /// 上限：一次 readDir + N 个 DELETE，均在发布串行队列内。
  Future<void> _cleanupExpiredRemovedCollectibles() async {
    try {
      final files = await client.readDir(_syncRootPath);
      final expired = CollectTombstoneBackup.expiredRemoteNames(
        files,
        DateTime.now(),
      );
      for (final name in expired) {
        try {
          await _publishOps().delete('$_syncRootPath/$name');
        } catch (_) {}
      }
    } catch (_) {
      // 清理失败不影响同步。
    }
  }

  Future<void> _syncHistory() async {
    await _ensureHistoryStorage();
    final historySync = HistorySyncService();
    final deviceId = await historySync.getDeviceId();
    final runDirectory = await _createHistorySyncRunDirectory();

    try {
      final downloads = await _downloadHistorySyncFiles(
        runDirectory: runDirectory,
        deviceId: deviceId,
      );
      final snapshotReadResult = await _readRemoteHistorySnapshot(
        historySync,
        downloads.snapshotFile,
      );
      var remoteSnapshot = snapshotReadResult.snapshot;
      var importedLegacyHistory = false;

      if (_isEmptyHistorySnapshot(remoteSnapshot) &&
          downloads.eventFiles.isEmpty) {
        importedLegacyHistory = await _tryImportLegacyHistory(runDirectory);
        if (importedLegacyHistory) {
          remoteSnapshot = await historySync.buildSnapshotFromLocal();
        }
      }

      final snapshotInitialized = GStorage.getSetting(
        SettingsKeys.historySyncSnapshotInitialized,
      );
      // [my修复 F2] V2 身份切换后首次发布前（幂等）：用云端现存日志最大 seq
      // 引导本地序列计数，防 (id,seq) 冲突（零额外网络请求，文件已下载）。
      await historySync.bootstrapSequenceFromFiles(
        downloads.eventFiles.map((eventFile) => eventFile.localFile),
      );
      final localBatch = await historySync.prepareLocalLogs(
        runDirectory: runDirectory,
        forceCheckpoint:
            snapshotInitialized != true ||
            snapshotReadResult.needsRepair ||
            downloads.currentDeviceLogOversized ||
            importedLegacyHistory,
      );
      final mergedRemoteSnapshot = await _mergeRemoteHistoryEventFiles(
        historySync: historySync,
        snapshot: remoteSnapshot,
        eventFiles: downloads.eventFiles,
      );
      // Salvage interrupted local writes; reject malformed remote files as a whole.
      final mergedFromFiles = await historySync.mergeEventFiles(
        snapshot: mergedRemoteSnapshot,
        eventFiles: localBatch.files,
        inMemoryEvents: await historySync.buildLocalStateEvents(),
        tolerateMalformedLines: true,
      );

      final mergedSnapshot = await historySync.reconcileAndApplySnapshot(
        mergedFromFiles,
      );

      if (localBatch.shouldCheckpoint) {
        final snapshotFile = File(
          '${runDirectory.path}${Platform.pathSeparator}snapshot.json',
        );
        await historySync.writeSnapshotFile(mergedSnapshot, snapshotFile);
        await _publishHistorySnapshot(snapshotFile: snapshotFile);
        await historySync.completeCheckpoint(localBatch);
        await _removeDeviceHistoryChanges(deviceId);
        await GStorage.putSetting(
          SettingsKeys.historySyncSnapshotInitialized,
          true,
        );
      } else {
        final uploadFile = await historySync.copyActiveLogForUpload(
          runDirectory,
        );
        if (uploadFile != null) {
          await _publishDeviceHistoryChanges(
            sourceFile: uploadFile,
            deviceId: deviceId,
          );
        }
      }
    } finally {
      try {
        if (await runDirectory.exists()) {
          await runDirectory.delete(recursive: true);
        }
      } catch (e) {
        KazumiLogger().w(
          'WebDav: failed to clean history sync temp directory',
          error: e,
        );
      }
    }
  }

  bool _isEmptyHistorySnapshot(HistorySyncSnapshot snapshot) {
    return snapshot.histories.isEmpty &&
        snapshot.itemVersions.isEmpty &&
        snapshot.progressVersions.isEmpty &&
        snapshot.deletedVersions.isEmpty &&
        snapshot.clearVersion == null;
  }

  Future<_HistorySnapshotReadResult> _readRemoteHistorySnapshot(
    HistorySyncService historySync,
    File? snapshotFile,
  ) async {
    if (snapshotFile == null) {
      return _HistorySnapshotReadResult(
        snapshot: HistorySyncSnapshot.empty(),
        needsRepair: false,
      );
    }

    try {
      return _HistorySnapshotReadResult(
        snapshot: await historySync.readSnapshotFile(snapshotFile),
        needsRepair: false,
      );
    } catch (e, stackTrace) {
      KazumiLogger().w(
        'WebDav: invalid history snapshot, rebuilding from event logs',
        error: e,
        stackTrace: stackTrace,
      );
      return _HistorySnapshotReadResult(
        snapshot: HistorySyncSnapshot.empty(),
        needsRepair: true,
      );
    }
  }

  Future<HistorySyncSnapshot> _mergeRemoteHistoryEventFiles({
    required HistorySyncService historySync,
    required HistorySyncSnapshot snapshot,
    required List<_DownloadedHistoryEventFile> eventFiles,
  }) async {
    final eventFilesByPath = {
      for (final eventFile in eventFiles)
        eventFile.localFile.path: eventFile.remoteName,
    };
    return historySync.mergeRemoteEventFiles(
      snapshot: snapshot,
      eventFiles: eventFiles.map((eventFile) => eventFile.localFile),
      onInvalidFile: (file, error, stackTrace) async {
        final remoteName = eventFilesByPath[file.path]!;
        KazumiLogger().w(
          'WebDav: invalid remote history event log $remoteName, skipping',
          error: error,
          stackTrace: stackTrace,
        );
        await _quarantineRemoteHistoryEventFile(remoteName);
      },
    );
  }

  Future<Directory> _createHistorySyncRunDirectory() async {
    await _cleanupStaleHistorySyncRunDirectories();
    return webDavLocalTempDirectory.createTemp('history-sync-run-');
  }

  Future<void> _cleanupStaleHistorySyncRunDirectories() async {
    await _ensureLocalTempDirectory();
    final staleBefore = DateTime.now().subtract(_staleRunDirectoryAge);
    await for (final entity in webDavLocalTempDirectory.list(
      followLinks: false,
    )) {
      if (entity is! Directory) {
        continue;
      }
      final name = entity.path.split(Platform.pathSeparator).last;
      if (!name.startsWith('history-sync-run-')) {
        continue;
      }
      try {
        final stat = await entity.stat();
        // A recent directory may belong to another running Kazumi process.
        if (stat.modified.isAfter(staleBefore)) {
          continue;
        }
        await entity.delete(recursive: true);
      } catch (e) {
        KazumiLogger().w(
          'WebDav: failed to remove stale history sync directory $name',
          error: e,
        );
      }
    }
  }

  Future<_HistorySyncDownloads> _downloadHistorySyncFiles({
    required Directory runDirectory,
    required String deviceId,
  }) async {
    // [my修复 F1 20261128] 快照读取走恢复点多级回退：目标缺失/半截（GET 失败
    // 或 JSON 解析失败）→ 枚举全设备 snapshot.json.prev.* 降序回退，全部失败
    // → null（视为无快照，走事件日志重建，与旧行为一致）。
    File? snapshotFile = await _readRemoteHistorySnapshotFile(runDirectory);

    final eventFiles = <_DownloadedHistoryEventFile>[];
    var currentDeviceLogOversized = false;
    final changeEntries = await client.readDir(_historyChangesPath);
    var index = 0;
    for (final entry in changeEntries) {
      final name = entry.name ?? '';
      if (!name.endsWith('.jsonl') || entry.size == 0) {
        continue;
      }
      final localFile = File(
        '${runDirectory.path}${Platform.pathSeparator}'
        'remote-events-${index++}.jsonl',
      );
      await client.read2File('$_historyChangesPath/$name', localFile.path);
      if (name == '$deviceId.jsonl' &&
          await localFile.length() >
              HistorySyncService.checkpointLogThresholdBytes) {
        currentDeviceLogOversized = true;
      }
      eventFiles.add(
        _DownloadedHistoryEventFile(remoteName: name, localFile: localFile),
      );
    }

    return _HistorySyncDownloads(
      snapshotFile: snapshotFile,
      eventFiles: eventFiles,
      currentDeviceLogOversized: currentDeviceLogOversized,
    );
  }

  /// [my修复 F1] 下载远端历史快照（带恢复点回退 + 解析校验）。
  /// tryDecode 用真正的快照解析器校验内容——半截 JSON 在此被判定无效并
  /// 自动回退到下一个恢复点候选。
  Future<File?> _readRemoteHistorySnapshotFile(Directory runDirectory) async {
    final localFile = File(
      '${runDirectory.path}${Platform.pathSeparator}remote-snapshot.json',
    );
    final historySync = HistorySyncService();
    final recoveredPath = await _remoteFileReader
        .readWithRecoveryFallback<String>(
          destinationPath: _historySnapshotPath,
          ops: _publishOps(),
          tryDecode: (bytes) async {
            await localFile.writeAsBytes(bytes, flush: true);
            await historySync.readSnapshotFile(localFile); // 解析失败 = 内容无效
            return localFile.path;
          },
        );
    return recoveredPath == null ? null : File(recoveredPath);
  }

  Future<void> _publishHistorySnapshot({required File snapshotFile}) {
    return _publishRemoteFile(
      sourceFilePath: snapshotFile.path,
      destinationPath: _historySnapshotPath,
    );
  }

  Future<void> _publishDeviceHistoryChanges({
    required File sourceFile,
    required String deviceId,
  }) {
    final destinationPath = '$_historyChangesPath/$deviceId.jsonl';
    return _publishRemoteFile(
      sourceFilePath: sourceFile.path,
      destinationPath: destinationPath,
    );
  }

  /// [my修复 F1 20261128] 发布安全序列（修 P0-2 发布窗口丢文件）：
  /// 竞争锁（COPY test-and-set）→ 设备临时件 → 回读校验 → 版本化恢复点 →
  /// 内容代际比对 → 删目标 → MOVE → 目标校验 → 清恢复点（每设备留 2 份）→
  /// 释放锁。中断可续（temp 复用 / prev 重建 / 目标缺失自动恢复旧版）。
  /// 旧版兼容：云端布局不变，新增的 .lock/.cache./.prev. 文件旧构建忽略。
  /// [my新增 20261206] 接入发布锁登记表（与启动清理同一实例）；发布成败
  /// 记入 lastPublishFailures / 连续锁失败计数（满 3 次 toast 一次）。
  Future<void> _publishRemoteFile({
    required String sourceFilePath,
    required String destinationPath,
  }) async {
    final scratch = await webDavLocalTempDirectory.createTemp('publish-');
    try {
      await _remoteFileCommitter.publishFile(
        sourceFilePath: sourceFilePath,
        destinationPath: destinationPath,
        ops: _publishOps(),
        scratchDirectory: scratch,
        deviceId: await _publishDeviceId(),
        config: WebDavPublishConfig(newTxId: _newPublishTxId),
        lockRegistry: _publishLockRegistry,
      );
      // [my新增 20261206] 发布成功：清除该目标的失败状态与连续计数。
      lastPublishFailures.remove(destinationPath);
      _lockFailureStreaks.remove(destinationPath);
    } catch (e) {
      _recordPublishFailure(destinationPath, e);
      rethrow;
    } finally {
      try {
        await scratch.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// [my新增 20261206] 目标路径 → 中文名（失败提示/设置页状态行用）：
  /// plugins.json=插件、settings.json=设置、collectibles.tmp/collectchanges.tmp=
  /// 收藏，其余按目标名。
  static String publishTargetLabel(String destinationPath) {
    final name = destinationPath.split('/').last;
    switch (name) {
      case 'plugins.json':
        return '插件';
      case 'settings.json':
        return '设置';
      case 'collectibles.tmp':
      case 'collectchanges.tmp':
        return '收藏';
      default:
        return name;
    }
  }

  /// [my新增 20261206] 记录发布失败：任何失败类型都进 lastPublishFailures
  /// （设置页展示）；只有锁类失败计入连续计数，满 3 次 toast 一次（每次
  /// 运行每目标至多一次）。toast 包 try/catch——界面未就绪时不能影响发布
  /// 流程（先例：external_playback_launcher.dart）。
  void _recordPublishFailure(String destinationPath, Object e) {
    String reason;
    String? holder;
    var isLockFailure = false;
    if (e is WebDavPublishException) {
      final holderValue = e.details == null ? null : e.details!['holder'];
      holder = holderValue?.toString();
      reason = '${e.kind.name}: ${e.message}';
      isLockFailure =
          e.kind == WebDavPublishFailureKind.lockStale ||
          e.kind == WebDavPublishFailureKind.lockConflict;
    } else {
      reason = e.toString();
    }
    lastPublishFailures[destinationPath] = WebDavPublishFailureRecord(
      targetPath: destinationPath,
      reason: reason,
      time: DateTime.now(),
      holderDeviceId: (holder == null || holder.isEmpty) ? null : holder,
    );
    if (isLockFailure) {
      final streak = (_lockFailureStreaks[destinationPath] ?? 0) + 1;
      _lockFailureStreaks[destinationPath] = streak;
      if (streak >= 3 && !_lockToastShown.contains(destinationPath)) {
        _lockToastShown.add(destinationPath);
        try {
          KazumiDialog.showToast(
            message:
                '${publishTargetLabel(destinationPath)}同步已连续失败：'
                '云端发布锁被占用，请到 WebDAV 设置查看',
          );
        } catch (_) {}
      }
    }
  }

  WebDavPublishOps _publishOps() =>
      publishOpsOverride ?? _WebDavClientPublishOps(client);

  /// 发布用设备标识（每设备独立、首次使用生成、8 位 hex 不含点——恢复点
  /// 文件名解析依赖此约束）。
  Future<String> _publishDeviceId() async {
    final cached = _cachedPublishDeviceId;
    if (cached != null && cached.isNotEmpty) return cached;
    var id = GStorage.getSetting(SettingsKeys.webDavPublishDeviceId);
    if (id.isEmpty) {
      final random = Random.secure();
      id = List.generate(8, (_) => random.nextInt(16).toRadixString(16)).join();
      await GStorage.putSetting(SettingsKeys.webDavPublishDeviceId, id);
    }
    _cachedPublishDeviceId = id;
    return id;
  }

  /// 事务 id（时间戳 base36 + 随机 hex，不含点）。
  String _newPublishTxId() {
    final random = Random.secure();
    final buffer = StringBuffer(
      DateTime.now().millisecondsSinceEpoch.toRadixString(36),
    );
    for (var i = 0; i < 6; i++) {
      buffer.write(random.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }

  Future<void> _removeDeviceHistoryChanges(String deviceId) async {
    final remotePath = '$_historyChangesPath/$deviceId.jsonl';
    try {
      await client.remove(remotePath);
    } catch (e) {
      KazumiLogger().w(
        'WebDav: failed to remove checkpointed device history log',
        error: e,
      );
    }
  }

  Future<void> _quarantineRemoteHistoryEventFile(String remoteName) {
    final sourcePath = '$_historyChangesPath/$remoteName';
    final quarantinePath =
        '$sourcePath.invalid.'
        '${DateTime.now().millisecondsSinceEpoch}';
    return _quarantineRemoteFile(
      sourcePath: sourcePath,
      quarantinePath: quarantinePath,
      description: 'history event log $remoteName',
    );
  }

  Future<void> _ensureHistoryStorage() async {
    await _ensureLocalTempDirectory();
    await _ensureRemoteDirectory(_syncRootPath);
    await _ensureRemoteDirectory(_historyRootPath);
    await _ensureRemoteDirectory(_historyChangesPath);
  }

  Future<void> _ensureLocalTempDirectory() async {
    if (!await webDavLocalTempDirectory.exists()) {
      await webDavLocalTempDirectory.create(recursive: true);
    }
  }

  Future<void> _ensureRemoteDirectory(String path) async {
    try {
      await client.mkdir(path);
    } catch (e) {
      if (!await _remoteEntryExists(path)) {
        rethrow;
      }
    }
  }

  Future<bool> _remoteEntryExists(String path) async {
    final normalized = path.endsWith('/') && path.length > 1
        ? path.substring(0, path.length - 1)
        : path;
    final index = normalized.lastIndexOf('/');
    final parent = index <= 0 ? '/' : normalized.substring(0, index);
    final name = normalized.substring(index + 1);
    try {
      final files = await client.readDir(parent);
      return files.any((file) => file.name == name);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _tryImportLegacyHistory(Directory runDirectory) async {
    final syncEntries = await client.readDir(_syncRootPath);
    if (!syncEntries.any((file) => file.name == 'histories.tmp')) {
      return false;
    }

    const fileName = 'histories.tmp';
    final existingFile = File(
      '${runDirectory.path}${Platform.pathSeparator}$fileName',
    );
    try {
      await client.read2File('$_syncRootPath/$fileName', existingFile.path);
    } catch (e, stackTrace) {
      KazumiLogger().w(
        'WebDav: failed to download legacy history backup, skipping import',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }

    try {
      await GStorage.patchHistory(existingFile.path);
      KazumiLogger().i('WebDav: imported legacy history backup');
      return true;
    } catch (e, stackTrace) {
      KazumiLogger().w(
        'WebDav: invalid legacy history backup, skipping import',
        error: e,
        stackTrace: stackTrace,
      );
      await _quarantineLegacyHistoryBackup();
      return false;
    }
  }

  Future<void> _quarantineLegacyHistoryBackup() async {
    final quarantinePath =
        '$_syncRootPath/histories.invalid.'
        '${DateTime.now().millisecondsSinceEpoch}.tmp';
    await _quarantineRemoteFile(
      sourcePath: '$_syncRootPath/histories.tmp',
      quarantinePath: quarantinePath,
      description: 'legacy history backup',
    );
  }

  Future<void> _quarantineRemoteFile({
    required String sourcePath,
    required String quarantinePath,
    required String description,
  }) async {
    try {
      await client.rename(sourcePath, quarantinePath, false);
      KazumiLogger().w('WebDav: moved invalid $description to $quarantinePath');
    } catch (e, stackTrace) {
      KazumiLogger().w(
        'WebDav: failed to quarantine invalid $description',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> ping() async {
    try {
      await client.ping();
    } catch (e) {
      KazumiLogger().e('WebDav: WebDav ping failed', error: e);
      rethrow;
    }
  }
}

class _HistorySyncDownloads {
  const _HistorySyncDownloads({
    required this.snapshotFile,
    required this.eventFiles,
    required this.currentDeviceLogOversized,
  });

  final File? snapshotFile;
  final List<_DownloadedHistoryEventFile> eventFiles;
  final bool currentDeviceLogOversized;
}

class _DownloadedHistoryEventFile {
  const _DownloadedHistoryEventFile({
    required this.remoteName,
    required this.localFile,
  });

  final String remoteName;
  final File localFile;
}

class _HistorySnapshotReadResult {
  const _HistorySnapshotReadResult({
    required this.snapshot,
    required this.needsRepair,
  });

  final HistorySyncSnapshot snapshot;
  final bool needsRepair;
}
