import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/assets_sync_service.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

/// [my修复 20261206] 设置自动推送自触发循环（回归测试）。
///
/// 缺陷：自动推送的触发源是"设置框任何写入"，而设置同步自身每次推送/拉取
/// 都写 `webDavSettingsSyncUpdatedAt`（排除名单内）→ 推送 → 写时间戳 → 再
/// 触发 → 3 秒防抖后又推送，设置同步开启即无限循环（日常版实测每 ~5.5s
/// 发布一次 settings.json，两分钟 22 次，随即坚果云 503）。
/// 修复：触发源改为 `GStorage.syncableSettingsChanges`（只对同步范围内的
/// 设置写入发事件）。
///
/// 两层覆盖：
/// - 触发流：排除名单内的键（含同步时间戳）不发事件，同步范围内的键发；
/// - 服务层：`AssetsSyncService.instance.start()` 启动自动推送订阅后，做一次
///   手动设置同步，等过防抖窗口，确认没有被自触发的二次发布。
///   `start()` 对依赖注入的访问都有 try/catch，无 DI 容器时只有设置订阅
///   生效——正是本缺陷所在的那条路径。
/// 全程内存 WebDAV 替身，零外部请求。
void main() {
  late Directory directory;
  late PathProviderPlatform originalPathProvider;
  final webDav = WebDav();
  late _MemoryWebDavClient client;

  const settingsPath = '/kazumiSync/settings.json';

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_push_loop_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    await directory.delete(recursive: true);
  });

  setUp(() async {
    client = _MemoryWebDavClient();
    webDav.clientOverride = client;
    // WebDav.client 是 late 字段：不走 init() 时必须显式赋值。
    webDav.client = client;
    webDav.publishOpsOverride = _MemoryPublishOps(client);
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    await GStorage.putSetting(SettingsKeys.webDavURL, 'https://dav.invalid');
    await GStorage.putSetting(SettingsKeys.webDavEnable, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableSettingsSync, true);
    await GStorage.putSetting(SettingsKeys.webDavSettingsSyncUpdatedAt, 0);
  });

  tearDown(() async {
    webDav.clientOverride = null;
  });

  /// settings.json 的发布次数 = 对该目标的 PUT 次数（每次发布先写临时件再
  /// MOVE 成目标；目标文件 PUT 一次，临时件 PUT 一次 → 两次 PUT 记一次发布）。
  int settingsPublishCount() {
    var count = 0;
    for (final path in client.putCalls) {
      if (path == settingsPath || path.startsWith('$settingsPath.cache.')) {
        count++;
      }
    }
    return count;
  }

  /// 等发布完全静止：连续 300ms 没有新的 PUT 视为本次发布序列结束
  ///（发布是"PUT 临时件→恢复点→MOVE→校验→释放锁"多步，计数在第一个 PUT
  /// 就增长，若不等待，用例可能在发布中途结束、Hive 关闭导致后续写入抛错）。
  Future<void> waitForQuiet({
    Duration quiet = const Duration(milliseconds: 300),
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 4));
    var last = client.putCalls.length;
    var quietSince = DateTime.now();
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (client.putCalls.length != last) {
        last = client.putCalls.length;
        quietSince = DateTime.now();
      } else if (DateTime.now().difference(quietSince) >= quiet) {
        return;
      }
    }
  }

  /// 等待，直到 [condition] 满足或超时（真实时钟）。
  Future<bool> waitFor(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (condition()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return condition();
  }

  group('GStorage.syncableSettingsChanges', () {
    /// 等一个很短的静默期，收集期间收到的事件数。
    Future<int> collectEvents(
      Stream<void> stream,
      Future<void> Function() action,
    ) async {
      var count = 0;
      final sub = stream.listen((_) => count++);
      await action();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await sub.cancel();
      return count;
    }

    test('同步时间戳（排除名单内）不触发 —— 它是自触发循环的源头', () async {
      final count = await collectEvents(
        GStorage.syncableSettingsChanges,
        () =>
            GStorage.putSetting(SettingsKeys.webDavSettingsSyncUpdatedAt, 111),
      );
      expect(count, 0);
    });

    test('对照：旧的 settingChanges 对同步时间戳会触发（缺陷的触发路径）', () async {
      final count = await collectEvents(
        GStorage.settingChanges,
        () =>
            GStorage.putSetting(SettingsKeys.webDavSettingsSyncUpdatedAt, 222),
      );
      expect(count, 1, reason: '旧触发源会因同步自身的写入而再次推送');
    });

    test('另一个排除键（登录凭据）也不触发', () async {
      final count = await collectEvents(
        GStorage.syncableSettingsChanges,
        () => GStorage.putSetting(SettingsKeys.bangumiAccessToken, 'token-x'),
      );
      expect(count, 0);
    });

    test('同步范围内的设置写入触发一次', () async {
      final key = SettingsKeys.autoUpdate;
      expect(
        SettingsKeys.settingsSyncExcluded.contains(key.name),
        isFalse,
        reason: '该键须在同步范围内，用例才有意义',
      );
      final before = GStorage.getSetting(key);
      final count = await collectEvents(
        GStorage.syncableSettingsChanges,
        () => GStorage.putSetting(key, !before),
      );
      expect(count, 1);
    });

    test('未注册的键（有意不注册的本机标记）不触发', () async {
      final key = SettingsKeys.collectTombstoneBaselineApplied;
      expect(SettingsKeys.byName(key.name), isNull);
      final count = await collectEvents(
        GStorage.syncableSettingsChanges,
        () => GStorage.putSetting(key, true),
      );
      expect(count, 0);
    });
  });

  // AssetsSyncService 是进程级单例且 start() 只生效一次（_started 标志），多个
  // 用例会互相干扰，所以服务层并成一个用例、按时间顺序断言。
  test('AssetsSyncService: 启动自动推送后，同步不自触发；真实设置变更仍会推送', () async {
    // 经注入点提供 WebDav（无 DI 容器时 _webDav() 会返回 null，发布路径跑不
    // 起来）；插件分支仍被 try/catch 跳过，设置订阅生效。延迟 8 秒的启动
    // 拉取在用例结束时会随 stopForTest 取消。
    AssetsSyncService.instance.webDavOverride = webDav;
    AssetsSyncService.instance.start();
    addTearDown(() {
      AssetsSyncService.instance.stopForTest();
      AssetsSyncService.instance.webDavOverride = null;
    });

    // ① 静默：没有任何写入时不发布。
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(settingsPublishCount(), 0);

    // ② 一次手动设置同步：应发布，且同步自身的写入不再触发二次发布。
    final applied = await AssetsSyncService.instance.syncSettingsNow();
    expect(applied, 0, reason: '云端无设置可应用');
    final afterFirstSync = settingsPublishCount();
    expect(afterFirstSync, greaterThan(0), reason: '本次同步应发布设置');
    await Future<void>.delayed(const Duration(milliseconds: 4500));
    expect(
      settingsPublishCount(),
      afterFirstSync,
      reason: '同步自身的写入不应再触发推送（修复前此处会持续增长）',
    );

    // ③ 同步范围内的设置变更：仍应照常触发自动推送（防抖 3s + 发布耗时）。
    final key = SettingsKeys.autoUpdate;
    await GStorage.putSetting(key, !GStorage.getSetting(key));
    final grew = await waitFor(
      () => settingsPublishCount() > afterFirstSync,
      timeout: const Duration(seconds: 8),
    );
    expect(grew, isTrue, reason: '真实设置变更应照常触发推送');
    // 等这次推送跑完再结束用例（否则 Hive 关闭时推送里的后续写入会抛错）。
    await waitForQuiet();
  });
}

/// 内存 WebDAV 客户端（_init / ping / mkdir 用）。
class _MemoryWebDavClient implements webdav.Client {
  _MemoryWebDavClient() : c = webdav.WdDio();

  final files = <String, String>{};
  final putCalls = <String>[];

  @override
  final webdav.WdDio c;

  @override
  void setHeaders(Map<String, dynamic> headers) => c.options.headers = headers;

  @override
  Future<void> ping([CancelToken? cancelToken]) async {}

  @override
  Future<void> mkdir(String path, [CancelToken? cancelToken]) async {}

  @override
  Future<List<webdav.File>> readDir(
    String path, [
    CancelToken? cancelToken,
  ]) async {
    return [
      for (final entry in files.entries)
        if (entry.key.startsWith('$path/'))
          webdav.File(
            name: entry.key.substring(path.length + 1),
            isDir: false,
            size: entry.value.length,
          ),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 内存发布操作（坚果云语义同构，见 webdav_service_test 的同名类）。
class _MemoryPublishOps implements WebDavPublishOps {
  _MemoryPublishOps(this.client);
  final _MemoryWebDavClient client;

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    client.putCalls.add(remotePath);
    final existed = client.files.containsKey(remotePath);
    client.files[remotePath] = await File(localFilePath).readAsString();
    return existed ? 204 : 201;
  }

  @override
  Future<WebDavGetResult> getBytes(String remotePath) async {
    final contents = client.files[remotePath];
    if (contents == null) return const WebDavGetResult(404, null);
    return WebDavGetResult(200, utf8.encode(contents));
  }

  @override
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath) async {
    if (client.files.containsKey(destinationPath)) return 409;
    final source = client.files[sourcePath];
    if (source == null) return 404;
    client.files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> moveNoOverwrite(String sourcePath, String destinationPath) async {
    if (client.files.containsKey(destinationPath)) return 409;
    final source = client.files[sourcePath];
    if (source == null) return 404;
    client.files.remove(sourcePath);
    client.files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> delete(String remotePath) async {
    client.files.remove(remotePath);
    return 204;
  }

  @override
  Future<List<String>> listNames(String parentPath) async {
    final prefix = parentPath.endsWith('/') ? parentPath : '$parentPath/';
    return [
      for (final key in client.files.keys)
        if (key.startsWith(prefix) &&
            !key.substring(prefix.length).contains('/'))
          key.substring(prefix.length),
    ];
  }
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
