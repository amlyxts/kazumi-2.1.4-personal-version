import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

/// [my优化 20261206] "内容无变化则跳过发布"（坚果云请求限额）。
///
/// 背景：坚果云按请求数限流（600/30min），一次收藏同步要发两个文件、每次
/// 发布十余个请求；重复点同步（内容没变）纯属浪费额度。
/// 覆盖：
/// 1. 内容指纹比较能区分全部持久化字段（避免"该发的不发"）；
/// 2. 一次"空同步"（内容与云端一致）不产生任何发布请求；
/// 3. 有本地改动时照常发布。
void main() {
  late Directory base;
  late PathProviderPlatform originalPathProvider;
  final webDav = WebDav();
  late _MemoryWebDavClient client;

  setUpAll(() async {
    Logger.level = Level.off;
    base = await Directory.systemTemp.createTemp('kazumi_skip_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(base.path);
    final hiveDir = Directory('${base.path}/hive');
    await hiveDir.create(recursive: true);
    Hive.init(hiveDir.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    await base.delete(recursive: true);
  });

  setUp(() async {
    await GStorage.collectibles.clear();
    await GStorage.collectChanges.clear();
    client = _MemoryWebDavClient();
    webDav.client = client;
    webDav.publishOpsOverride = _MemoryPublishOps(client);
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${base.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    await GStorage.putSetting(SettingsKeys.webDavURL, 'https://dav.invalid');
    await GStorage.putSetting(SettingsKeys.webDavEnable, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableCollect, true);
  });

  test('指纹比较：持久化字段变化都能被识别', () {
    final a = _entry(1);
    final b = _entry(1);
    expect(collectiblesEquivalent([a], [b]), isTrue);

    // 逐字段变更都应判为"不同"。
    final changed = <String, CollectedBangumi>{
      'type': _entry(1, type: 2),
      'section': _entry(1, section: 1),
      'time': _entry(1, time: DateTime.fromMillisecondsSinceEpoch(2)),
      'bgmAssoc': _entry(1, bgmAssoc: {'bgmId': 7}),
      'info': _entry(1, info: 'https://example.com/x'),
      'name': _entry(1, name: 'other'),
      'tags': _entry(1, tags: [BangumiTag(name: 't', count: 1, totalCount: 2)]),
    };
    changed.forEach((field, entry) {
      expect(
        collectiblesEquivalent([a], [entry]),
        isFalse,
        reason: '字段 $field 变化应被识别',
      );
    });

    // 条目数量变化。
    expect(collectiblesEquivalent([a], [a, _entry(2)]), isFalse);

    // 变更日志指纹。
    final c1 = CollectedBangumiChange(10, 1, 1, 2, 100);
    final c1Copy = CollectedBangumiChange(10, 1, 1, 2, 100);
    expect(collectChangesEquivalent([c1], [c1Copy]), isTrue);
    expect(
      collectChangesEquivalent(
        [c1],
        [CollectedBangumiChange(10, 1, 3, 2, 100)],
      ),
      isFalse,
    );
    expect(
      collectChangesEquivalent(
        [c1],
        [CollectedBangumiChange(11, 1, 1, 2, 100)],
      ),
      isFalse,
    );
    expect(
      collectChangesEquivalent(
        [c1],
        [CollectedBangumiChange(10, 1, 1, 2, 101)],
      ),
      isFalse,
    );
  });

  test('空同步跳过发布：第二次同步不产生任何发布请求', () async {
    await GStorage.putCollectible(_entry(1));
    await GStorage.appendCollectChange(bangumiId: 1, action: 1, type: 1);

    // 第一次：云端为空 → 发布两个文件。
    await webDav.syncCollectibles();
    expect(
      client.putCalls.where((p) => p.contains('collectibles.tmp')).isNotEmpty,
      isTrue,
    );
    expect(
      client.putCalls.where((p) => p.contains('collectchanges.tmp')).isNotEmpty,
      isTrue,
    );

    // 第二次：内容与云端一致 → 跳过发布。
    client.putCalls.clear();
    await webDav.syncCollectibles();
    expect(client.putCalls, isEmpty, reason: '内容无变化不应再发布');
    expect(GStorage.collectibles.get(1), isNotNull, reason: '本地条目不受跳过影响');
  });

  test('有本地改动时照常发布', () async {
    await GStorage.putCollectible(_entry(1));
    await GStorage.appendCollectChange(bangumiId: 1, action: 1, type: 1);
    await webDav.syncCollectibles();

    // 新增一条本地条目 → 内容变化 → 必须发布。
    await GStorage.putCollectible(_entry(2));
    await GStorage.appendCollectChange(bangumiId: 2, action: 1, type: 1);
    client.putCalls.clear();
    await webDav.syncCollectibles();
    expect(
      client.putCalls.where((p) => p.contains('collectibles.tmp')).isNotEmpty,
      isTrue,
      reason: '本地有改动必须发布',
    );
  });
}

CollectedBangumi _entry(
  int id, {
  int type = 1,
  int section = 0,
  DateTime? time,
  String info = '',
  String name = 'entry',
  List<BangumiTag> tags = const [],
  Map<String, dynamic>? bgmAssoc,
}) {
  return CollectedBangumi(
    BangumiItem(
      id: id,
      type: 2,
      name: name,
      nameCn: '',
      summary: '',
      airDate: '2024-01-01',
      airWeekday: 4,
      rank: 0,
      images: const {'large': 'l', 'common': 'c'},
      tags: tags,
      alias: const ['a'],
      ratingScore: 7.0,
      votes: 10,
      votesCount: const [1, 2, 3],
      info: info,
    ),
    time ?? DateTime.fromMillisecondsSinceEpoch(1700000000000),
    type,
    section: section,
    bgmAssoc: bgmAssoc,
  );
}

/// 内存 WebDAV 客户端（readDir 列出 client.files）。
class _MemoryWebDavClient implements webdav.Client {
  _MemoryWebDavClient() : c = webdav.WdDio();

  /// 路径 → 字节内容（收藏盒是二进制 Hive 文件，不能按字符串处理）。
  final files = <String, List<int>>{};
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
        if (entry.key.startsWith('$path/') &&
            !entry.key.substring(path.length + 1).contains('/'))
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

class _MemoryPublishOps implements WebDavPublishOps {
  _MemoryPublishOps(this.client);
  final _MemoryWebDavClient client;

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    client.putCalls.add(remotePath);
    final existed = client.files.containsKey(remotePath);
    client.files[remotePath] = await File(localFilePath).readAsBytes();
    return existed ? 204 : 201;
  }

  @override
  Future<WebDavGetResult> getBytes(String remotePath) async {
    final contents = client.files[remotePath];
    if (contents == null) return const WebDavGetResult(404, null);
    return WebDavGetResult(200, List<int>.of(contents));
  }

  @override
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath) async {
    if (client.files.containsKey(destinationPath)) return 409;
    final source = client.files[sourcePath];
    if (source == null) return 404;
    client.files[destinationPath] = List<int>.of(source);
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
