// [my新增] T1 收集时分流机制单测:
// 1. BangumiItem.fromJson 的 nsfw 位解析 (true 置位 / 缺省与 false 不置位)
// 2. addCollect 对 nsfwFlag 条目落 section=1 (里番区) 并触发 bgm POST
// 3. 对照: 非 nsfw 真实 id 条目原路径落 section=0
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/repositories/collect_crud_repository.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

BangumiItem _item(int id, {Object? nsfw}) => BangumiItem.fromJson({
      'id': id,
      'type': 2,
      'name': 'item-$id',
      'name_cn': '',
      'summary': '',
      'date': '2024-01-01',
      'rating': {'rank': 0, 'score': 0.0, 'total': 0},
      'images': {'large': '', 'common': ''},
      'nsfw': ?nsfw,
    });

void main() {
  late Directory directory;
  late PathProviderPlatform originalPathProvider;
  late _BangumiAdapter adapter;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_nsfw_test_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  setUp(() async {
    await GStorage.putSetting(SettingsKeys.bangumiAccessToken, 'test-token');
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, true);
    await GStorage.putSetting(SettingsKeys.bangumiImmediateSyncToastEnable, false);
    await GStorage.collectibles.clear();
    await GStorage.collectChanges.clear();
    DioFactory.reset();
    adapter = _BangumiAdapter();
    DioFactory.bangumiDio.httpClientAdapter.close();
    DioFactory.bangumiDio.httpClientAdapter = adapter;
  });

  tearDownAll(() async {
    DioFactory.bangumiDio.close(force: true);
    DioFactory.reset();
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    final testRoot = directory.absolute.path;
    expect(testRoot.startsWith(Directory.systemTemp.absolute.path), isTrue);
    expect(directory.uri.pathSegments.where((part) => part.isNotEmpty).last,
        startsWith('kazumi_nsfw_test_'));
    await directory.delete(recursive: true);
  });

  test('fromJson parses nsfw flag (true sets, absent/false keep default)', () {
    expect(_item(101, nsfw: true).nsfwFlag, isTrue);
    expect(_item(102).nsfwFlag, isFalse);
    expect(_item(103, nsfw: false).nsfwFlag, isFalse);
  });

  test('addCollect routes nsfwFlag item to adult section and posts to bgm',
      () async {
    final controller = CollectController(CollectCrudRepository());
    await controller.addCollect(_item(2001, nsfw: true), type: 3);
    final stored = GStorage.collectibles.get(2001);
    expect(stored, isNotNull);
    expect(stored!.section, 1);
    // 落库条目携带原条目 (真实 bgm id 本体)
    expect(stored.bangumiItem.id, 2001);
    // bgm 同步: POST 收藏状态 (nsfw 收藏放行)
    expect(
      adapter.requests.any((r) =>
          r.method == 'POST' && r.uri.path.contains('/2001')),
      isTrue,
    );
    // 变更日志 action=1 (WebDAV 增量随日志走)
    expect(
      GStorage.collectChanges.values
          .any((c) => c.bangumiID == 2001 && c.action == 1),
      isTrue,
    );
  });

  test('addCollect keeps normal item in section 0 (unchanged path)', () async {
    final controller = CollectController(CollectCrudRepository());
    await controller.addCollect(_item(3001), type: 2);
    final stored = GStorage.collectibles.get(3001);
    expect(stored, isNotNull);
    expect(stored!.section, 0);
    expect(
      adapter.requests.any((r) =>
          r.method == 'POST' && r.uri.path.contains('/3001')),
      isTrue,
    );
  });
}

ResponseBody _json(Object data, {int status = 200}) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      },
    );

class _BangumiAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Future<ResponseBody> Function(RequestOptions) respond =
      (request) async => request.method == 'POST'
          ? _json({})
          : _json({'id': 123, 'username': 'tester', 'avatar': {}});

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}
