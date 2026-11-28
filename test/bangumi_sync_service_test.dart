import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/repositories/collect_crud_repository.dart';
import 'package:kazumi/request/clients/bangumi_client.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_exception.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/bangumi_sync_service.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

void main() {
  final bangumi = BangumiSyncService();
  late Directory directory;
  late PathProviderPlatform originalPathProvider;
  late _BangumiAdapter adapter;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_bangumi_test_');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  setUp(() async {
    bangumi.resetForTesting();
    BangumiClient.instance.resetSessionPreference();
    await GStorage.putSetting(SettingsKeys.bangumiAccessToken, 'saved-token');
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, true);
    await GStorage.putSetting(SettingsKeys.enableBangumiProxy, false);
    await GStorage.collectibles.clear();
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
        startsWith('kazumi_bangumi_test_'));
    await directory.delete(recursive: true);
  });

  test('startup connection failure preserves enabled preference and can retry',
      () async {
    adapter.respond = (request) => throw DioException(
          requestOptions: request,
          type: DioExceptionType.connectionTimeout,
        );
    await expectLater(bangumi.ping(), throwsA(isA<NetworkException>()));
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
    expect(bangumi.initialized, isFalse);
    expect(bangumi.isConnecting, isFalse);
    expect(bangumi.lastError, contains('超时'));

    adapter.respond = (_) async => _user();
    await bangumi.ping();
    expect(bangumi.initialized, isTrue);
    expect(bangumi.username, 'saved-user');
    expect(bangumi.lastError, isNull);
  });

  test('enabling sends authorization while sync is disabled', () async {
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, false);
    await bangumi.setEnabled(true);
    expect(
        adapter.requests.single.headers['Authorization'], 'Bearer saved-token');
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
  });

  test('ECH image acceleration preserves Bangumi API mirror routing', () async {
    final previousMode = GStorage.getSetting<String>(
      SettingsKeys.imageAcceleration,
    );
    addTearDown(
      () => GStorage.putSetting(SettingsKeys.imageAcceleration, previousMode),
    );
    await GStorage.putSetting(SettingsKeys.imageAcceleration, 'ech');
    await GStorage.putSetting(SettingsKeys.enableBangumiProxy, true);
    for (final url in [
      'https://api.bgm.tv/v0/subjects/1',
      'https://next.bgm.tv/p1/subjects/1?test=value',
    ]) {
      await BangumiClient.instance.get(url);
      expect(
        adapter.requests.last.uri,
        Uri.parse(url).replace(host: 'api.kazumi.fyi'),
      );
    }
  });

  test('failed draft validation preserves credentials and connected account',
      () async {
    await bangumi.ping();
    adapter.respond = (_) async => _json({}, status: 401);
    await expectLater(
        bangumi.saveToken('invalid-draft'), throwsA(isA<NetworkException>()));
    expect(
        adapter.requests.last.headers['Authorization'], 'Bearer invalid-draft');
    expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken), 'saved-token');
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
    expect(bangumi.initialized, isTrue);
    expect(bangumi.username, 'saved-user');
    expect(bangumi.isConnecting, isFalse);
  });

  test('draft validation is isolated and only commits after success', () async {
    final response = Completer<ResponseBody>();
    final started = Completer<void>();
    adapter.respond = (request) async {
      if (request.uri.path == '/v0/me') {
        started.complete();
        return response.future;
      }
      return _json({});
    };
    final saving = bangumi.saveToken('  replacement-token  ');
    await started.future;
    expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken), 'saved-token');
    await BangumiClient.instance.get('https://api.bgm.tv/v0/subjects/1');
    expect(
        adapter.requests.last.headers['Authorization'], 'Bearer saved-token');
    response.complete(_user('replacement-user'));
    await saving;
    expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken),
        'replacement-token');
    expect(bangumi.username, 'replacement-user');
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
  });

  test('revalidating an expired saved token updates status without disabling',
      () async {
    await bangumi.ping();
    adapter.respond = (_) async => _json({}, status: 401);
    await expectLater(
        bangumi.saveToken('saved-token'), throwsA(isA<NetworkException>()));
    expect(bangumi.initialized, isFalse);
    expect(bangumi.lastError, contains('无效或已过期'));
    expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken), 'saved-token');
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
  });

  test('saving a token while disabled does not enable sync', () async {
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, false);
    await bangumi.saveToken('replacement-token');
    expect(bangumi.initialized, isTrue);
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isFalse);
  });

  test('empty draft does not erase the saved token', () async {
    await expectLater(bangumi.saveToken('   '), throwsStateError);
    expect(GStorage.getSetting(SettingsKeys.bangumiAccessToken), 'saved-token');
    expect(adapter.requests, isEmpty);
    expect(bangumi.isConnecting, isFalse);
  });

  for (final status in [401, 403, 429, 503]) {
    test('HTTP $status leaves a persistent actionable connection error',
        () async {
      adapter.respond = (_) async => _json({}, status: status);
      await expectLater(bangumi.ping(), throwsA(isA<NetworkException>()));
      expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isTrue);
      expect(
          bangumi.lastError,
          contains(switch (status) {
            401 => '无效或已过期',
            403 => '拒绝访问',
            429 => '请求过于频繁',
            _ => 'HTTP 503',
          }));
    });
  }

  test('malformed user response does not enable sync', () async {
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, false);
    adapter.respond = (_) async => _json({'id': 123, 'avatar': {}});
    await expectLater(bangumi.setEnabled(true), throwsFormatException);
    expect(bangumi.lastError, contains('格式异常'));
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isFalse);
  });

  test('busy connection checks serialize without clearing a valid session',
      () async {
    await bangumi.ping();
    final response = Completer<void>();
    final started = Completer<void>();
    adapter.respond = (_) async {
      if (!started.isCompleted) started.complete();
      await response.future;
      return _user();
    };
    final first = bangumi.ping();
    await started.future;
    final second = bangumi.ping();
    expect(bangumi.initialized, isTrue);
    expect(bangumi.username, 'saved-user');
    response.complete();
    await Future.wait([first, second]);
    expect(bangumi.initialized, isTrue);
  });

  test('immediate sync reconnects after initialization failure', () async {
    adapter.respond = (_) async => _json({}, status: 503);
    await expectLater(bangumi.ping(), throwsA(isA<NetworkException>()));
    adapter.respond =
        (request) async => request.method == 'POST' ? _json({}) : _user();
    expect(await bangumi.syncCollectibleWhenIdle(123, 1), isTrue);
    expect(adapter.requests.last.method, 'POST');
    expect(bangumi.initialized, isTrue);
    expect(bangumi.lastError, isNull);
  });

  test('manual collection sync reconnects instead of rejecting uninitialized',
      () async {
    adapter.respond = (request) async => request.uri.path == '/v0/me'
        ? _user()
        : _json({'data': [], 'total': 0, 'limit': 50});
    final errors = <String>[];
    final controller = CollectController(CollectCrudRepository());
    expect(
        await controller.syncCollectiblesBangumi(
            onProgress: (message, current, total) {}, onError: errors.add),
        isTrue);
    expect(errors, isEmpty);
    expect(bangumi.initialized, isTrue);
  });

  test('queued disable prevents subsequent full sync requests', () async {
    final response = Completer<ResponseBody>();
    final started = Completer<void>();
    adapter.respond = (_) {
      started.complete();
      return response.future;
    };
    final connecting = bangumi.ping();
    await started.future;
    final disabling = bangumi.setEnabled(false);
    final syncing = expectLater(bangumi.syncCollectibles(), throwsStateError);
    response.complete(_user());
    await Future.wait([connecting, disabling, syncing]);
    expect(GStorage.getSetting(SettingsKeys.bangumiSyncEnable), isFalse);
    expect(adapter.requests, hasLength(1));
  });
  test('empty mirror responses fall back to the main api host', () async {
    // [my新增·20261121] bgmapi.com 对 API 请求返回空 200 (整域降级) —
    // BangumiClient 空响应自动换 bgm.tv 重试, 回退成功后会话走主域名
    adapter.respond = (request) async {
      if (request.uri.host == 'api.bgmapi.com') {
        return ResponseBody.fromString('', 200);
      }
      if (request.uri.path == '/v0/me') return _user();
      return _json({});
    };
    await bangumi.ping();
    expect(bangumi.initialized, isTrue);
    expect(adapter.requests.last.uri.host, 'api.bgm.tv');
    // 后续请求直接走主域名 (会话偏好)
    adapter.requests.clear();
    await bangumi.syncCollectibleWhenIdle(123, 1);
    expect(
        adapter.requests.any((r) => r.uri.host == 'api.bgmapi.com'), isFalse);
  });

  // [my新增·20261126] N5: 镜像由"空 200"恶化为 404/超时 — 回退判据扩展到
  // 状态码与网络层故障, 任一形态都必须在同一请求内换主域名成功
  for (final entry in {
    '404': (RequestOptions request) async => _json({}, status: 404),
    'connection timeout': (RequestOptions request) async => throw DioException(
          requestOptions: request,
          type: DioExceptionType.connectionTimeout,
        ),
    'receive timeout': (RequestOptions request) async => throw DioException(
          requestOptions: request,
          type: DioExceptionType.receiveTimeout,
        ),
    'CF blocking page': (RequestOptions request) async =>
        ResponseBody.fromString(
          '<html><body>blocked</body></html>',
          200,
          headers: {
            Headers.contentTypeHeader: ['text/html']
          },
        ),
  }.entries) {
    test('mirror ${entry.key} falls back to the main api host', () async {
      adapter.respond = (request) async {
        if (request.uri.host == 'api.bgmapi.com') {
          return entry.value(request);
        }
        if (request.uri.path == '/v0/me') return _user();
        return _json({});
      };
      await bangumi.ping();
      expect(bangumi.initialized, isTrue);
      expect(adapter.requests.last.uri.host, 'api.bgm.tv');
      // 回退成功后会话固定主域名: 下一条请求不再先撞镜像
      adapter.requests.clear();
      await bangumi.ping();
      expect(adapter.requests.single.uri.host, 'api.bgm.tv');
    });
  }

  for (final status in [401, 429]) {
    test('mirror HTTP $status does not fall back to the main api host',
        () async {
      // 账号级语义 (token 失效/限流): 两个域名表现一致, 重试无意义
      adapter.respond = (_) async => _json({}, status: status);
      await expectLater(bangumi.ping(), throwsA(isA<NetworkException>()));
      expect(adapter.requests, hasLength(1));
      expect(adapter.requests.single.uri.host, 'api.bgmapi.com');
    });
  }

  test('failed main-host fallback keeps the mirror preference for next time',
      () async {
    adapter.respond = (request) async {
      if (request.uri.host == 'api.bgmapi.com') return _json({}, status: 404);
      throw DioException(
        requestOptions: request,
        type: DioExceptionType.connectionTimeout,
      );
    };
    await expectLater(bangumi.ping(), throwsA(isA<NetworkException>()));
    expect(
        adapter.requests.map((r) => r.uri.host), ['api.bgmapi.com', 'api.bgm.tv']);

    // 两个域名都失败属网络故障, 不能把偏好钉在主域名 — 下次仍先试镜像
    adapter.requests.clear();
    adapter.respond = (request) async {
      if (request.uri.host == 'api.bgmapi.com') return _user();
      return _json({});
    };
    await bangumi.ping();
    expect(adapter.requests.single.uri.host, 'api.bgmapi.com');
  });

  test('mirror fallback also covers collection writes', () async {
    adapter.respond = (request) async {
      if (request.uri.host == 'api.bgmapi.com') return _json({}, status: 404);
      if (request.uri.path == '/v0/me') return _user();
      return _json({});
    };
    expect(await bangumi.syncCollectibleWhenIdle(123, 1), isTrue);
    expect(adapter.requests.last.method, 'POST');
    expect(adapter.requests.last.uri.host, 'api.bgm.tv');
  });

  test('bgm collection stream rebuilds nsfw signal after masking removed',
      () async {
    // [my新增·20261121] bgm 收藏流不再脱敏且 subject 无 nsfw 字段 —
    // 信号重建: 映射反查剔除冗余 + 认证详情 nsfw 判定 + 本机缓存
    await GStorage.putSetting(SettingsKeys.bgmSyncNsfwChecked, '[]');
    BangumiItem mkItem(int id, String name, String info) => BangumiItem(
          id: id,
          type: 2,
          name: name,
          nameCn: name,
          summary: '',
          airDate: '',
          airWeekday: 1,
          rank: 0,
          images: const {},
          tags: [],
          alias: [],
          ratingScore: 0,
          votes: 0,
          votesCount: [],
          info: info,
        );
    // s1 哈希原条目, 映射 bgmId 7003 (该作品已在里番区收藏)
    await GStorage.putCollectible(CollectedBangumi(
      mkItem(9001, 'src-twin', 'https://example.com/play'),
      DateTime.now(),
      2,
      section: 1,
      bgmAssoc: {'bgmId': 7003, 'nameCn': ''},
    ));
    // s0 存量错区条目 (7001 与远端同类型 — 走存量探测路径)
    await GStorage.putCollectible(
        CollectedBangumi(mkItem(7001, 'legacy', ''), DateTime.now(), 2));

    adapter.respond = (request) async {
      final path = request.uri.path;
      if (path == '/v0/me') return _user();
      if (path.startsWith('/v0/users/')) {
        return _json({
          'total': 3,
          'limit': 50,
          'offset': 0,
          'data': [
            {
              'subject_id': 7001,
              'type': 2,
              'updated_at': '2026-01-01T00:00:00+09:00',
              'subject': {'id': 7001, 'name': 'a', 'name_cn': 'A'},
            },
            {
              'subject_id': 7002,
              'type': 4,
              'updated_at': '2026-01-01T00:00:00+09:00',
              'subject': {'id': 7002, 'name': 'b', 'name_cn': 'B'},
            },
            {
              'subject_id': 7003,
              'type': 2,
              'updated_at': '2026-01-01T00:00:00+09:00',
              'subject': {'id': 7003, 'name': 'c', 'name_cn': 'C'},
            },
          ],
        });
      }
      if (path == '/v0/subjects/7001') {
        return _json({
          'id': 7001,
          'name': 'a',
          'name_cn': 'A',
          'nsfw': true,
          'rating': {'rank': 0, 'score': 0, 'total': 0},
          'images': {},
        });
      }
      if (path == '/v0/subjects/7002') {
        return _json({
          'id': 7002,
          'name': 'b',
          'name_cn': 'B',
          'nsfw': false,
          'rating': {'rank': 0, 'score': 0, 'total': 0},
          'images': {},
        });
      }
      return _json({}, status: 404);
    };

    await bangumi.syncCollectibles();

    // 7001: 存量错区 → 认证详情 nsfw:true → 迁里番区
    final c7001 = GStorage.collectibles.get(7001);
    expect(c7001, isNotNull);
    expect(c7001!.section, 1);
    // 7002: 新建 → 详情 nsfw:false → 表番区
    final c7002 = GStorage.collectibles.get(7002);
    expect(c7002, isNotNull);
    expect(c7002!.section, 0);
    // 7003: 已有映射原条目 → 冗余剔除, 不新建; 原条目不受影响
    expect(GStorage.collectibles.get(7003), isNull);
    expect(GStorage.collectibles.get(9001), isNotNull);
    // 冗余剔除不探测, 判定缓存写入
    expect(adapter.requests.any((r) => r.uri.path == '/v0/subjects/7003'),
        isFalse);
    expect(
        GStorage.getSetting(SettingsKeys.bgmSyncNsfwChecked), contains('7002'));

    // 二次同步: s1 剔除 + 缓存生效 → 零详情探测, 数据不再漂移
    adapter.requests.clear();
    await bangumi.syncCollectibles();
    expect(
        adapter.requests.any((r) => r.uri.path.startsWith('/v0/subjects/')),
        isFalse);
    expect(GStorage.collectibles.get(7002)!.section, 0);
    expect(GStorage.collectibles.get(7003), isNull);
    expect(GStorage.collectibles.get(9001)!.section, 1);
  });

  // [my新增] 自愈 ③: 手机等设备在映射未同步时代跑归区, 会给已有直连条目
  // (哈希 id + bgmAssoc 映射) 的作品再建一份真实 id 副本 → 成对重复。
  // bgm 收藏流应删除副本 (记删除变更), 直连条目与纯 bgm 收藏不受影响。
  test('redundant real-id adult twins are self-healed during sync', () async {
    await GStorage.putSetting(SettingsKeys.bgmSyncNsfwChecked, '[]');
    BangumiItem mkItem(int id, String name) => BangumiItem(
          id: id,
          type: 2,
          name: name,
          nameCn: name,
          summary: '',
          airDate: '',
          airWeekday: 1,
          rank: 0,
          images: const {},
          tags: [],
          alias: [],
          ratingScore: 0,
          votes: 0,
          votesCount: [],
          info: '',
        );
    // A: 直连条目 (哈希 id 9001, 里番区, 映射 bgmId=7001)
    await GStorage.putCollectible(CollectedBangumi(
      mkItem(9001, 'src-twin'),
      DateTime.now(),
      2,
      section: 1,
      bgmAssoc: {'bgmId': 7001, 'nameCn': ''},
    ));
    // B: 冗余真实 id 副本 (id=7001, 里番区, 无 info)
    await GStorage.putCollectible(CollectedBangumi(
      mkItem(7001, 'bgm-twin'),
      DateTime.now(),
      2,
      section: 1,
    ));
    // C: 纯 bgm 收藏 (id=7005, 里番区, 无直连孪生 — 不可删)
    await GStorage.putCollectible(CollectedBangumi(
      mkItem(7005, 'pure-bgm'),
      DateTime.now(),
      2,
      section: 1,
    ));

    adapter.respond = (request) async {
      final path = request.uri.path;
      if (path == '/v0/me') return _user();
      if (path.startsWith('/v0/users/')) {
        return _json({
          'total': 2,
          'limit': 50,
          'offset': 0,
          'data': [
            {
              'subject_id': 7001,
              'type': 2,
              'updated_at': '2026-01-01T00:00:00+09:00',
              'subject': {'id': 7001, 'name': 'bgm-twin', 'name_cn': ''},
            },
            {
              'subject_id': 7005,
              'type': 2,
              'updated_at': '2026-01-01T00:00:00+09:00',
              'subject': {'id': 7005, 'name': 'pure-bgm', 'name_cn': ''},
            },
          ],
        });
      }
      return _json({});
    };

    await bangumi.syncCollectibles();

    // 冗余副本删除, 直连条目与纯 bgm 收藏保留
    expect(GStorage.collectibles.get(7001), isNull);
    expect(GStorage.collectibles.get(9001), isNotNull);
    expect(GStorage.collectibles.get(9001)!.section, 1);
    expect(GStorage.collectibles.get(7005), isNotNull);
    // 副本删除不触发 bgm 网站删除 (只走本地+变更传播)
    expect(
        adapter.requests
            .any((r) => r.method == 'POST' && r.uri.path.contains('7001')),
        isFalse);
    // 删除变更已记录 (action 3 → 传播给其他设备)
    final changes = GStorage.collectChanges.values
        .where((c) => c.bangumiID == 7001 && c.action == 3)
        .toList();
    expect(changes, isNotEmpty);
  });
}


ResponseBody _json(Object data, {int status = 200}) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      },
    );

ResponseBody _user([String username = 'saved-user']) => _json({
      'id': 123,
      'username': username,
      'avatar': <String, String>{},
    });

class _BangumiAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Future<ResponseBody> Function(RequestOptions) respond = (_) async => _user();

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
