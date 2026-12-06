import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/danmaku/danmaku_shield_sync.dart';
import 'package:kazumi/repositories/danmaku_shield_repository.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/danmaku_shield_sync_service.dart';
import 'package:kazumi/services/sync/webdav_lock_registry.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

void main() {
  final webDav = WebDav();
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_webdav_test_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  setUp(() async {
    await GStorage.resetSettings(SettingsKeys.byGroup(SettingGroup.webdav));
    await GStorage.resetSettings([
      SettingsKeys.danmakuShieldSyncDeviceId,
      SettingsKeys.danmakuShieldSyncState,
    ]);
    await GStorage.shieldList.clear();
    webDav.initialized = false;
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    expect(
      directory.absolute.path.startsWith(Directory.systemTemp.absolute.path),
      isTrue,
    );
    expect(
      directory.uri.pathSegments.where((part) => part.isNotEmpty).last,
      startsWith('kazumi_webdav_test_'),
    );
    await directory.delete(recursive: true);
  });

  test('disabling WebDAV clears all dependent flags', () async {
    await GStorage.putSetting(SettingsKeys.webDavEnable, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableHistory, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableCollect, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);

    await webDav.setEnabled(false);

    expect(GStorage.getSetting(SettingsKeys.webDavEnable), isFalse);
    expect(GStorage.getSetting(SettingsKeys.webDavEnableHistory), isFalse);
    expect(GStorage.getSetting(SettingsKeys.webDavEnableCollect), isFalse);
    expect(
      GStorage.getSetting(SettingsKeys.webDavEnableDanmakuShield),
      isFalse,
    );
  });

  test('failed WebDAV initialization clears the previous connection', () async {
    webDav.initialized = true;

    await expectLater(webDav.init(), throwsException);

    expect(webDav.initialized, isFalse);
    await expectLater(webDav.setEnabled(true), throwsException);
    expect(GStorage.getSetting(SettingsKeys.webDavEnable), isFalse);
  });

  group('danmaku shield sync', () {
    late DanmakuShieldRepository repository;
    late DanmakuShieldSyncService service;
    const deviceA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const deviceB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    const root = '/kazumiSync/danmakuShield';
    late _MemoryWebDavClient client;

    Future<void> switchDevice(String id, {String state = ''}) async {
      await GStorage.shieldList.clear();
      await GStorage.putSetting(SettingsKeys.danmakuShieldSyncDeviceId, id);
      await GStorage.putSetting(SettingsKeys.danmakuShieldSyncState, state);
      await repository.initialize();
    }

    /// 发布锁登记表（pendingLocks.json 及其临时/损坏留存件）按设计落在
    /// webdavTemp 下；断言"同步后临时目录为空"时排除它们。
    Future<void> expectNoLeftoverSyncFiles() async {
      final leftovers = await webDav.webDavLocalTempDirectory
          .list(followLinks: false)
          .where(
            (entity) =>
                !entity.uri.pathSegments.last.startsWith('pendingLocks.json'),
          )
          .toList();
      expect(leftovers, isEmpty);
    }

    DanmakuShieldSyncState uploaded(String id) =>
        DanmakuShieldSyncState.decode(client.files['$root/$id.json']!);

    setUp(() async {
      repository = DanmakuShieldRepository();
      service = DanmakuShieldSyncService(repository, webDav);
      client = _MemoryWebDavClient();
      webDav.client = client;
      // [my修复 F1] 发布安全序列低层操作用内存语义替身（覆盖锁/恢复点/
      // 代际比对全序列，无需真实 WebDAV）
      webDav.publishOpsOverride = _MemoryPublishOps(client);
      webDav.initialized = true;
      webDav.webDavLocalTempDirectory = Directory(
        '${directory.path}/webdavTemp',
      );
      await GStorage.putSetting(SettingsKeys.webDavEnable, true);
      await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);
      await GStorage.putSetting(
        SettingsKeys.danmakuShieldSyncDeviceId,
        deviceA,
      );
    });

    tearDown(() async {
      await service.dispose();
      await repository.dispose();
    });

    test(
      'uploads existing rules on first sync and imports them on a new device',
      () async {
        await GStorage.shieldList.putAll({'剧透': '剧透', '/广告+/': '/广告+/'});

        await service.sync();

        expect(uploaded(deviceA).rules, unorderedEquals(['剧透', '/广告+/']));
        expect(client.files.keys, ['$root/$deviceA.json']);
        await switchDevice(deviceB);
        await repository.setRule('引战', deleted: false);
        await service.sync();

        expect(
          GStorage.shieldList.values,
          unorderedEquals(['剧透', '/广告+/', '引战']),
        );
        expect(uploaded(deviceB).rules, unorderedEquals(['剧透', '/广告+/', '引战']));
        expect(
          client.files.keys,
          unorderedEquals(['$root/$deviceA.json', '$root/$deviceB.json']),
        );
        await expectNoLeftoverSyncFiles();
      },
    );

    test(
      'offline deletions propagate to stale devices and allow re-adding',
      () async {
        await repository.setRule('剧透', deleted: false);
        await service.sync();
        final stateA = GStorage.getSetting(SettingsKeys.danmakuShieldSyncState);
        await switchDevice(deviceB);
        await service.sync();

        await GStorage.putSetting(
          SettingsKeys.webDavEnableDanmakuShield,
          false,
        );
        await repository.setRule('剧透', deleted: true);
        await service.syncIfEnabled();
        expect(uploaded(deviceB).rules, ['剧透']);
        await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);
        await service.sync();
        final stateB = GStorage.getSetting(SettingsKeys.danmakuShieldSyncState);

        await switchDevice(deviceA, state: stateA);
        await service.sync();
        expect(GStorage.shieldList.values, isEmpty);
        expect(uploaded(deviceA).entries['剧透']!.deleted, isTrue);

        await repository.setRule('剧透', deleted: false);
        await service.sync();
        await switchDevice(deviceB, state: stateB);
        await service.sync();
        expect(GStorage.shieldList.values, ['剧透']);
      },
    );

    test('failed upload preserves local changes for retry', () async {
      await repository.setRule('广告', deleted: false);
      await service.sync();
      await repository.setRule('广告', deleted: true);
      client.failUpload = true;

      await expectLater(service.sync(), throwsStateError);

      expect(GStorage.shieldList.values, isEmpty);
      expect(uploaded(deviceA).rules, ['广告']);
      client.failUpload = false;
      await service.sync();
      expect(uploaded(deviceA).rules, isEmpty);
      expect(uploaded(deviceA).entries['广告']!.deleted, isTrue);
      await expectNoLeftoverSyncFiles();
    });

    test(
      'invalid remote files never partially apply or overwrite data',
      () async {
        await repository.setRule('本地', deleted: false);
        final before = GStorage.getSetting(SettingsKeys.danmakuShieldSyncState);
        client.files['$root/$deviceA.json'] = DanmakuShieldSyncState([
          const DanmakuShieldSyncEntry(
            rule: '远端',
            updatedAt: 1,
            deviceId: deviceA,
            deleted: false,
          ),
        ]).encode();
        client.files['$root/$deviceB.json'] = '{invalid';
        final remoteBefore = Map.of(client.files);

        await expectLater(service.sync(), throwsFormatException);

        expect(GStorage.shieldList.values, ['本地']);
        expect(
          GStorage.getSetting(SettingsKeys.danmakuShieldSyncState),
          before,
        );
        expect(client.files, remoteBefore);
        await expectNoLeftoverSyncFiles();
      },
    );

    test('an edit during upload is included in the queued sync', () async {
      await repository.setRule('原有', deleted: false);
      final uploading = Completer<void>();
      final resume = Completer<void>();
      client.beforeUpload = () async {
        client.beforeUpload = null;
        uploading.complete();
        await resume.future;
      };
      final first = service.sync();
      await uploading.future;
      await repository.setRule('新增', deleted: false);
      await repository.setRule('原有', deleted: true);
      final second = service.sync();
      resume.complete();
      await Future.wait([first, second]);

      expect(uploaded(deviceA).rules, ['新增']);
      expect(uploaded(deviceA).entries['原有']!.deleted, isTrue);
      expect(GStorage.shieldList.values, ['新增']);
    });

    test(
      'corrupt sync metadata does not prevent offline edits or restart',
      () async {
        const corrupt = '{"version":1,"entries":[';
        await GStorage.putSetting(SettingsKeys.webDavEnable, false);
        await GStorage.shieldList.put('旧规则', '旧规则');
        await GStorage.putSetting(SettingsKeys.danmakuShieldSyncState, corrupt);

        await repository.setRule('/广告+/', deleted: false);
        await repository.setRule('旧规则', deleted: true);
        expect(repository.getRules(), ['/广告+/']);

        final restarted = DanmakuShieldRepository();
        addTearDown(restarted.dispose);
        await restarted.initialize();
        expect(restarted.getRules(), ['/广告+/']);
        final saved = DanmakuShieldSyncState.decode(
          GStorage.getSetting(SettingsKeys.danmakuShieldSyncState),
        );
        expect(saved.entries['旧规则']!.deleted, isTrue);
      },
    );
  });

  // [my新增 20261206] 发布锁登记表（pendingLocks.json）接线测试：
  // _init 内的启动清理 + 损坏文件改名留存。经 clientOverride /
  // publishOpsOverride 全程零网络。
  group('publish lock registry', () {
    late Directory tempDirectory;
    late _MemoryWebDavClient client;
    File registryFile() =>
        File('${tempDirectory.path}${Platform.pathSeparator}pendingLocks.json');

    setUp(() async {
      tempDirectory = Directory('${directory.path}/webdavTemp');
      await tempDirectory.create(recursive: true);
      await GStorage.putSetting(
        SettingsKeys.webDavURL,
        'https://webdav.example.invalid/dav',
      );
      client = _MemoryWebDavClient();
      webDav.clientOverride = client;
      webDav.publishOpsOverride = _MemoryPublishOps(client);
      webDav.initialized = true;
    });

    tearDown(() async {
      webDav.clientOverride = null;
    });

    test(
      'startup cleanup deletes a registered stale lock and empties the registry file',
      () async {
        const lockPath = '/kazumiSync/plugins.json.lock';
        await registryFile().writeAsString(
          jsonEncode({
            'version': 1,
            'records': [
              {
                'lockPath': lockPath,
                'txId': 'regTx1',
                'target': 'plugins.json',
                'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              },
            ],
          }),
          flush: true,
        );
        client.files[lockPath] = jsonEncode({
          'holder': 'deadbeef',
          'txId': 'regTx1',
          'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'target': 'plugins.json',
        });

        await webDav.init();

        expect(
          client.files.containsKey(lockPath),
          isFalse,
          reason: '登记命中的遗留锁应被删除',
        );
        final decoded = jsonDecode(await registryFile().readAsString());
        expect(decoded['records'], isEmpty, reason: '登记文件被清空');
      },
    );

    test(
      'corrupt registry file is renamed aside and treated as empty',
      () async {
        await registryFile().writeAsString(
          '{"version":1,"records":[',
          flush: true,
        );

        await webDav.init();

        expect(registryFile().existsSync(), isFalse, reason: '原文件被改名留存');
        final leftovers = await tempDirectory
            .list()
            .where(
              (entity) =>
                  entity is File &&
                  entity.path
                      .split(Platform.pathSeparator)
                      .last
                      .startsWith('pendingLocks.json.corrupt-'),
            )
            .toList();
        expect(leftovers, hasLength(1), reason: '损坏文件改名留存');
      },
    );

    // [my修复 20261206] 首次创建路径：登记表文件尚不存在时 load() 必须返回
    // 可修改列表。此前返回 const [] → add 抛 "Cannot add to an unmodifiable
    // list" → 文件永远创建不出来，登记表在生产环境整体失效
    // (日常版日志 2026-12-06 13:09 起连续 22 次"发布锁登记写入失败")。
    test(
      'registry file does not exist yet: add creates it and keeps a list',
      () async {
        final registry = WebDavFileLockRegistry(registryFile());
        const first = WebDavLockRecord(
          lockPath: '/kazumiSync/plugins.json.lock',
          txId: 'tx-1',
          target: 'plugins.json',
          createdAt: 1,
        );
        const second = WebDavLockRecord(
          lockPath: '/kazumiSync/plugins.json.lock',
          txId: 'tx-2',
          target: 'plugins.json',
          createdAt: 2,
        );

        await registry.add(first);
        await registry.add(second);

        expect(registryFile().existsSync(), isTrue);
        expect((await registry.load()).map((r) => r.txId), [
          'tx-1',
          'tx-2',
        ], reason: '同一把锁允许多条记录');

        await registry.remove(first.lockPath, first.txId);
        expect((await registry.load()).map((r) => r.txId), ['tx-2']);
        await registry.remove(first.lockPath, second.txId);
        expect(await registry.load(), isEmpty);
      },
    );

    test(
      'fresh profile: a successful publish creates the registry file and clears its own record',
      () async {
        webDav.webDavLocalTempDirectory = tempDirectory;
        final repository = DanmakuShieldRepository();
        addTearDown(repository.dispose);
        final service = DanmakuShieldSyncService(repository, webDav);
        addTearDown(service.dispose);
        await GStorage.putSetting(SettingsKeys.webDavEnable, true);
        await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);
        await GStorage.putSetting(
          SettingsKeys.danmakuShieldSyncDeviceId,
          'a' * 32,
        );
        await GStorage.shieldList.put('剧透', '剧透');

        await service.sync();

        expect(registryFile().existsSync(), isTrue, reason: '首次发布即应创建登记表文件');
        final decoded = jsonDecode(await registryFile().readAsString()) as Map;
        expect(decoded['version'], 1);
        expect(decoded['records'], isEmpty, reason: '发布成功并释放锁后，本次记录应已移除');
      },
    );
  });
}

class _MemoryWebDavClient implements webdav.Client {
  _MemoryWebDavClient() : c = webdav.WdDio();

  final files = <String, String>{};
  bool failUpload = false;
  Future<void> Function()? beforeUpload;

  // [my新增 20261206] _init 连接期调用（真实 WdDio 实例离线构造，仅作为
  // options 载体；请求全走 publishOpsOverride 的内存语义）。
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
  Future<void> read2File(
    String path,
    String savePath, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final contents = files[path];
    if (contents == null) throw StateError('File missing: $path');
    await File(savePath).writeAsString(contents);
  }

  @override
  Future<void> writeFromFile(
    String localFilePath,
    String path, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    await beforeUpload?.call();
    if (failUpload) throw StateError('Upload failed');
    files[path] = await File(localFilePath).readAsString();
  }

  @override
  Future<void> remove(String path, [CancelToken? cancelToken]) async {
    files.remove(path);
  }

  @override
  Future<void> rename(
    String oldPath,
    String newPath,
    bool overwrite, [
    CancelToken? cancelToken,
  ]) async {
    files[newPath] = files.remove(oldPath)!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// [my修复 F1] 内存 WebDAV 发布操作语义（坚果云实测行为同构）：
/// PUT 新建 201/覆盖 204；COPY/MOVE 目标已存在 409（原子 test-and-set）；
/// DELETE 204；GET 200/404。
class _MemoryPublishOps implements WebDavPublishOps {
  _MemoryPublishOps(this.client);
  final _MemoryWebDavClient client;

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    final existed = client.files.containsKey(remotePath);
    await client.writeFromFile(localFilePath, remotePath);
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
  _TestPaths(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}
