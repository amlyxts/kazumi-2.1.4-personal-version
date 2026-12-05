import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/services/collect/collect_tombstone_backup.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

/// [my新增 20261206] 删除传播安全网单测：升级过渡（一次性补 action=2）、
/// 墓碑移除 + 本机备份、无损编解码、远端上传（内存替身，零网络）、
/// 过期筛选。全部内存/临时目录，零外部请求。
BangumiItem _item(
  int id, {
  String info = '',
  List<BangumiTag> tags = const [],
  Map<String, String> images = const {
    'large': 'https://lain.bgm.tv/pic/cover/l/1.jpg',
    'common': '',
  },
}) {
  return BangumiItem(
    id: id,
    type: 2,
    name: 'subject-$id',
    nameCn: '条目-$id',
    summary: 'summary-$id',
    airDate: '2026-01-01',
    airWeekday: 4,
    rank: 100 + id % 50,
    images: images,
    tags: tags,
    alias: ['alias-$id'],
    ratingScore: 7.5,
    votes: 120,
    votesCount: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
    info: info,
  );
}

CollectedBangumi _entry(
  int id, {
  int section = 0,
  Map<String, dynamic>? bgmAssoc,
  String info = '',
  List<BangumiTag> tags = const [],
}) {
  return CollectedBangumi(
    _item(id, info: info, tags: tags),
    DateTime.fromMillisecondsSinceEpoch(1767000000 * 1000),
    2,
    section: section,
    bgmAssoc: bgmAssoc,
  );
}

/// [my新增 20261206] 最小内存发布操作替身（上传用例）。
class _MemoryPublishOps implements WebDavPublishOps {
  final files = <String, String>{};

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    final existed = files.containsKey(remotePath);
    files[remotePath] = await File(localFilePath).readAsString();
    return existed ? 204 : 201;
  }

  @override
  Future<WebDavGetResult> getBytes(String remotePath) async {
    final content = files[remotePath];
    if (content == null) return const WebDavGetResult(404, null);
    return WebDavGetResult(200, utf8.encode(content));
  }

  @override
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath) async {
    if (files.containsKey(destinationPath)) return 409;
    final source = files[sourcePath];
    if (source == null) return 404;
    files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> moveNoOverwrite(String sourcePath, String destinationPath) async {
    if (files.containsKey(destinationPath)) return 409;
    final source = files[sourcePath];
    if (source == null) return 404;
    files.remove(sourcePath);
    files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> delete(String remotePath) async {
    files.remove(remotePath);
    return 204;
  }

  @override
  Future<List<String>> listNames(String parentPath) async {
    final prefix = parentPath.endsWith('/') ? parentPath : '$parentPath/';
    return [
      for (final key in files.keys)
        if (key.startsWith(prefix) &&
            !key.substring(prefix.length).contains('/'))
          key.substring(prefix.length),
    ];
  }
}

void main() {
  late Directory directory;
  late Directory backupDirectory;
  late PathProviderPlatform originalPathProvider;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_tomb_test_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    expect(
      directory.absolute.path.startsWith(Directory.systemTemp.absolute.path),
      isTrue,
    );
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await GStorage.collectibles.clear();
    await GStorage.collectChanges.clear();
    backupDirectory = Directory(
      '${directory.path}${Platform.pathSeparator}removedBackup',
    );
  });

  Future<void> putEntry(CollectedBangumi entry) async {
    await GStorage.collectibles.put(entry.bangumiItem.id, entry);
    await GStorage.collectibles.flush();
  }

  group('升级过渡（以现状为准）', () {
    test('标记未置位 + 现存条目最新本机记录是删除 → 补 action=2；置位；合并后仍在', () async {
      final entry = _entry(7001);
      await putEntry(entry);
      // 预置删除记录，时间戳早于当前（补的更新记录一定比它新）
      await GStorage.appendCollectChange(
        bangumiId: 7001,
        action: 3,
        type: 5,
        timestamp: (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 600,
      );
      expect(
        GStorage.getSetting(SettingsKeys.collectTombstoneBaselineApplied),
        isFalse,
      );

      final patch = await GStorage.patchCollectibles(
        const [],
        const [],
        removedBackupDirectory: backupDirectory,
      );

      // 补了一条 action=2 记录（当前 type）
      final updates = GStorage.collectChanges.values
          .where((c) => c.bangumiID == 7001 && c.action == 2)
          .toList();
      expect(updates, hasLength(1));
      expect(updates.single.type, entry.type);
      expect(
        GStorage.getSetting(SettingsKeys.collectTombstoneBaselineApplied),
        isTrue,
        reason: '标记置位',
      );
      // 随后合并该条目仍在（回放修复 + 墓碑过滤按最新记录放行）
      expect(GStorage.collectibles.get(7001), isNotNull);
      expect(patch.removedEntries, isEmpty);
      expect(patch.backupFile, isNull);
    });

    test('过渡只做一次（第二次 patchCollectibles 不再补记录）', () async {
      // 共享 Hive：前一个用例已把标记置位，这里复位以驱动一次全新过渡。
      await GStorage.putSetting(
          SettingsKeys.collectTombstoneBaselineApplied, false);
      final entry = _entry(7002);
      await putEntry(entry);
      await GStorage.appendCollectChange(
        bangumiId: 7002,
        action: 3,
        type: 5,
        timestamp: (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 600,
      );

      await GStorage.patchCollectibles(
        const [],
        const [],
        removedBackupDirectory: backupDirectory,
      );
      final afterFirst = GStorage.collectChanges.values
          .where((c) => c.bangumiID == 7002 && c.action == 2)
          .length;

      await GStorage.patchCollectibles(
        const [],
        const [],
        removedBackupDirectory: backupDirectory,
      );
      final afterSecond = GStorage.collectChanges.values
          .where((c) => c.bangumiID == 7002 && c.action == 2)
          .length;

      expect(afterFirst, 1);
      expect(afterSecond, 1, reason: '第二次不再补记录');
    });
  });

  group('墓碑移除与备份', () {
    test('移除 2 条本机条目 → 备份 count=2；收藏盒两条都已移除', () async {
      await putEntry(_entry(7101));
      await putEntry(_entry(7102));
      final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final patch = await GStorage.patchCollectibles(const [], [
        // 远端（另一设备）的删除记录，比本地任何记录都新
        CollectedBangumiChange(900001, 7101, 3, 5, nowSeconds),
        CollectedBangumiChange(900002, 7102, 3, 5, nowSeconds),
      ], removedBackupDirectory: backupDirectory);

      expect(patch.removedEntries.map((e) => e.bangumiItem.id).toSet(), {
        7101,
        7102,
      });
      expect(patch.backupFile, isNotNull);
      expect(patch.backupFile!.existsSync(), isTrue);

      final decoded = jsonDecode(await patch.backupFile!.readAsString()) as Map;
      expect(decoded['kind'], CollectTombstoneBackup.backupKind);
      expect(decoded['count'], 2);
      final ids = (decoded['entries'] as List)
          .map((e) => (e['bangumiItem'] as Map)['id'])
          .toSet();
      expect(ids, {7101, 7102});

      expect(GStorage.collectibles.get(7101), isNull);
      expect(GStorage.collectibles.get(7102), isNull);
    });

    test('备份写入失败 → 抛出；收藏盒内容未变', () async {
      await putEntry(_entry(7201));
      // 备份目录指向一个实际是文件的路径 → create 必失败
      final occupied = File(
        '${directory.path}${Platform.pathSeparator}occupied-as-file',
      );
      await occupied.writeAsString('x', flush: true);

      await expectLater(
        GStorage.patchCollectibles(const [], [
          CollectedBangumiChange(
            910001,
            7201,
            3,
            5,
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ),
        ], removedBackupDirectory: Directory(occupied.path)),
        throwsA(anything),
      );

      expect(GStorage.collectibles.get(7201), isNotNull, reason: '中止合并，收藏盒未回写');
    });
  });

  group('无损编解码', () {
    test('section 1 直连条目（bgmAssoc/info/images/tags）往返逐字段相等', () async {
      const assoc = {
        'bgmId': 505266,
        'nameCn': '中文名',
        'name': 'orig',
        'score': 3.5,
        'coverUrl': 'https://lain.bgm.tv/x.jpg',
        'srcTitle': 'src',
      };
      final entry = _entry(
        7301,
        section: 1,
        bgmAssoc: assoc,
        info: 'https://example.com/play/7301',
        tags: [
          BangumiTag(name: '里番', count: 12, totalCount: 34),
          BangumiTag(name: '原创', count: 1, totalCount: 2),
        ],
      );

      final json = CollectTombstoneBackup.entryToJson(entry);
      final restored = CollectTombstoneBackup.entryFromJson(json);

      expect(restored, isNotNull);
      final restoredItem = restored!.bangumiItem;
      final originalItem = entry.bangumiItem;
      expect(restoredItem.id, originalItem.id);
      expect(restoredItem.type, originalItem.type);
      expect(restoredItem.name, originalItem.name);
      expect(restoredItem.nameCn, originalItem.nameCn);
      expect(restoredItem.summary, originalItem.summary);
      expect(restoredItem.airDate, originalItem.airDate);
      expect(restoredItem.airWeekday, originalItem.airWeekday);
      expect(restoredItem.rank, originalItem.rank);
      expect(restoredItem.images, originalItem.images);
      expect(restoredItem.tags.length, originalItem.tags.length);
      for (var i = 0; i < originalItem.tags.length; i++) {
        expect(restoredItem.tags[i].name, originalItem.tags[i].name);
        expect(restoredItem.tags[i].count, originalItem.tags[i].count);
        expect(
          restoredItem.tags[i].totalCount,
          originalItem.tags[i].totalCount,
        );
      }
      expect(restoredItem.alias, originalItem.alias);
      expect(restoredItem.ratingScore, originalItem.ratingScore);
      expect(restoredItem.votes, originalItem.votes);
      expect(restoredItem.votesCount, originalItem.votesCount);
      expect(restoredItem.info, originalItem.info, reason: '直连条目播放地址不能丢');
      expect(restored.type, entry.type);
      expect(restored.section, entry.section);
      expect(restored.time.isAtSameMomentAs(entry.time), isTrue);
      expect(restored.bgmAssoc, entry.bgmAssoc, reason: 'bgm 关联不能丢');
    });
  });

  group('上传与过期清理', () {
    test('上传：远端路径以 /kazumiSync/removedCollectibles. 开头；内容可解析', () async {
      final backup = await CollectTombstoneBackup.writeLocal(
        entries: [_entry(7401), _entry(7402)],
        directory: backupDirectory,
      );
      final ops = _MemoryPublishOps();
      final webDav = WebDav();
      webDav.publishOpsOverride = ops;
      webDav.webDavLocalTempDirectory = backupDirectory.parent;

      final ok = await webDav.uploadRemovedCollectiblesBackup(backup.file);

      expect(ok, isTrue);
      expect(ops.files.keys, hasLength(1));
      final remotePath = ops.files.keys.single;
      expect(remotePath, startsWith('/kazumiSync/removedCollectibles.'));
      expect(remotePath, contains(backup.stamp), reason: '远端命名含时间戳串');
      final decoded = jsonDecode(ops.files[remotePath]!) as Map;
      expect(decoded['kind'], CollectTombstoneBackup.backupKind);
      expect(decoded['count'], 2);
    });

    test('过期筛选：31 天前的选中；29 天前的不选；目录/别的前缀/mTime 缺失不选', () async {
      final now = DateTime.now();
      final files = [
        webdav.File(
          name: 'removedCollectibles.devA.31d.json',
          isDir: false,
          mTime: now.subtract(const Duration(days: 31)),
        ),
        webdav.File(
          name: 'removedCollectibles.devA.29d.json',
          isDir: false,
          mTime: now.subtract(const Duration(days: 29)),
        ),
        webdav.File(
          name: 'removedCollectibles.dir',
          isDir: true,
          mTime: now.subtract(const Duration(days: 40)),
        ),
        webdav.File(
          name: 'otherfile.json',
          isDir: false,
          mTime: now.subtract(const Duration(days: 40)),
        ),
        webdav.File(name: 'removedCollectibles.noTime.json', isDir: false),
      ];

      final expired = CollectTombstoneBackup.expiredRemoteNames(files, now);

      expect(expired, ['removedCollectibles.devA.31d.json']);
    });
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
