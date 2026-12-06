import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/download/download_manager.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

// [my修复] 直链多连接下载 206/续传/强 ETag 缺口补强的专项集成测试
// (移植上游 2.4.7 3ae13bfb 测试的本地回环 HttpServer 模式到并行架构):
// 覆盖 正常 206 分段拼装 / 服务器无视 Range 回退单连接 / Content-Range
// 起点不一致快速失败 / 无强 ETag 弃片 / If-Range 校验失败弃片重探测一次 /
// 强 ETag 一致按段续传。

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 8MB + 4 字节: 越过并行门槛 (>= 8MB), 连接数默认 4 → 3 段
  final payloadA = List.generate(8 * 1024 * 1024 + 4, (i) => i % 251);
  final payloadB = List.generate(payloadA.length, (i) => (i * 7 + 13) % 251);
  const etagA = '"parallel-v1"';
  const etagB = '"parallel-v2"';
  late Directory root;
  late Directory directory;
  late HttpServer server;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalOverrides;
  late Level originalLogLevel;
  late DownloadEpisode episode;
  // 每次请求登记: (range 请求头, if-range 请求头, 是否 m3u8 探测)
  final requests = <({String? range, String? ifRange})>[];

  String? currentEtag = etagA;
  List<int> currentPayload = payloadA;
  // 分段响应模式: normal / wrongStart / ignoreRange
  String segmentMode = 'normal';

  File getFile(String name) => File('${directory.path}/$name');

  void servePartial(HttpResponse response, int start, int end,
      {String? contentRange, List<int>? body, String? etag}) {
    response.statusCode = HttpStatus.partialContent;
    if (contentRange != null) {
      response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
    }
    if (etag != null) {
      response.headers.set(HttpHeaders.etagHeader, etag);
    }
    response.add(body ?? currentPayload.sublist(start, end + 1));
  }

  setUpAll(() async {
    originalLogLevel = Logger.level;
    Logger.level = Level.off;
    DioFactory.reset();
    originalOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    originalPaths = PathProviderPlatform.instance;
    root = await Directory.systemTemp.createTemp('kazumi-parallel-ranges-');
    PathProviderPlatform.instance = _Paths(root.path);
    Hive.init(root.path);
    await GStorage.init();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.headers.contentType = ContentType('video', 'mp4');
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final ifRange = request.headers.value(HttpHeaders.ifRangeHeader);
      requests.add((range: range, ifRange: ifRange));
      try {
        if (range == null) {
          if (segmentMode == 'ignoreRange') {
            // 无视 Range 的服务器: 普通 GET 也全量 200 (8MB 超过 m3u8 探测
            // 的 2MB 上限 → 触发"响应过大"按直链处理)
            request.response.statusCode = HttpStatus.ok;
            request.response.add(currentPayload);
          } else {
            // M3U8 探测 (无 Range 的普通 GET): 返回非 #EXTM3U 内容
            request.response.add(utf8.encode('this-is-not-a-playlist'));
          }
        } else if (segmentMode == 'ignoreRange') {
          // 服务器无视 Range: 一律 200 全量 (无 content-range)
          request.response.statusCode = HttpStatus.ok;
          request.response
              .add(range == 'bytes=0-0' ? currentPayload.sublist(0, 64) : currentPayload);
        } else {
          final match =
              RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range) ;
          final start = int.parse(match?.group(1) ?? '0');
          final end = int.parse(match?.group(2) ?? '0');
          if (start == 0 && end == 0) {
            // 并行探测: 1 字节 206 + 强 ETag
            servePartial(
              request.response,
              0,
              0,
              contentRange: 'bytes 0-0/${currentPayload.length}',
              body: currentPayload.sublist(0, 1),
              etag: currentEtag,
            );
          } else if (segmentMode == 'wrongStart') {
            // Content-Range 起点与请求偏移不一致
            servePartial(
              request.response,
              start,
              end,
              contentRange:
                  'bytes ${start + 128}-${end + 128}/${currentPayload.length}',
              etag: currentEtag,
            );
          } else if (ifRange != null && ifRange != currentEtag) {
            // If-Range 校验失败: 200 全量 (RFC 7233)
            request.response.statusCode = HttpStatus.ok;
            request.response.add(currentPayload.sublist(0, 256));
          } else {
            final clampedEnd = end >= currentPayload.length
                ? currentPayload.length - 1
                : end;
            servePartial(
              request.response,
              start,
              clampedEnd,
              contentRange: 'bytes $start-$clampedEnd/${currentPayload.length}',
              etag: currentEtag,
            );
          }
        }
        await request.response.close();
      } on IOException {
        // 下载器主动取消时响应可能已被关闭
      }
    });
  });

  setUp(() async {
    requests.clear();
    currentEtag = etagA;
    currentPayload = payloadA;
    segmentMode = 'normal';
    directory = await root.createTemp('episode-');
    episode = DownloadEpisode(
      1,
      'episode',
      0,
      DownloadStatus.pending,
      0,
      0,
      0,
      '',
      directory.path,
      '',
      null,
      '',
      0,
      '',
    );
  });

  tearDownAll(() async {
    DioFactory.reset();
    await server.close(force: true);
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    HttpOverrides.global = originalOverrides;
    await root.delete(recursive: true);
    Logger.level = originalLogLevel;
  });

  Future<void> runDownload({bool resume = false}) async {
    final request = DownloadRequest(
      recordKey: 'record',
      bangumiId: 1,
      pluginName: 'test',
      episodeNumber: 1,
      m3u8Url: 'http://127.0.0.1:${server.port}/video.mp4',
      httpHeaders: {},
      adBlockerEnabled: false,
      episode: episode,
    );
    final manager = DownloadManager();
    final done = Completer<void>();
    manager.onProgress = (recordKey, episodeNumber, current, speed) {
      if (!done.isCompleted &&
          (current.status == DownloadStatus.completed ||
              current.status == DownloadStatus.failed ||
              current.status == DownloadStatus.paused)) {
        done.complete();
      }
    };
    if (resume) {
      await manager.resume(request);
    } else {
      await manager.enqueue(request);
    }
    await done.future.timeout(const Duration(seconds: 30));
  }

  String urlOf() => 'http://127.0.0.1:${server.port}/video.mp4';
  String etagResourceOf() => sha256.convert(utf8.encode(urlOf())).toString();

  /// 预置"上一轮中断"的并行现场: meta + part0/part1 各 1MB 正确前缀 +
  /// 强 ETag sidecar (强 ETag 场景下旧分片可信, 内容必须是源前缀)
  Future<void> seedInterruptedState({
    required String etag,
    List<int>? payload,
    bool writeEtag = true,
  }) async {
    const segment0Start = 2796204; // 3 段时的第 1 段起点
    const prefixLen = 1024 * 1024;
    final source = payload ?? payloadA;
    await getFile('video.mp4.tmp.pmeta').writeAsString(
        '{"total":${source.length},"bounds":[2796204,5592408,${source.length}]}');
    await getFile('video.mp4.tmp.part0')
        .writeAsBytes(source.sublist(0, prefixLen));
    await getFile('video.mp4.tmp.part1')
        .writeAsBytes(source.sublist(segment0Start, segment0Start + prefixLen));
    if (writeEtag) {
      await getFile('video.mp4.tmp.etag')
          .writeAsString('${etagResourceOf()}\n$etag', encoding: latin1);
    }
  }

  test('并行 206 分段下载: 拼装完整且 sidecar 清理干净', () async {
    await runDownload();

    expect(episode.status, DownloadStatus.completed,
        reason: episode.errorMessage);
    final file = getFile('video.mp4');
    expect(await file.length(), payloadA.length);
    expect(await file.readAsBytes(), orderedEquals(payloadA));
    expect(episode.totalBytes, payloadA.length);
    expect(episode.progressPercent, 1.0);
    // 残留文件清理: tmp/meta/etag/分片 均不落盘
    expect(getFile('video.mp4.tmp').existsSync(), isFalse);
    expect(getFile('video.mp4.tmp.pmeta').existsSync(), isFalse);
    expect(getFile('video.mp4.tmp.etag').existsSync(), isFalse);
    expect(getFile('video.mp4.tmp.part0').existsSync(), isFalse);
    // 请求序列: M3U8 探测 + 1 字节探测 + 3 个分段
    final rangeRequests =
        requests.where((r) => r.range != null).toList();
    expect(rangeRequests.first.range, 'bytes=0-0');
    expect(rangeRequests.where((r) => r.range != 'bytes=0-0').length, 3);
  });

  test('服务器无视 Range: 并行让路, 单连接路径完成', () async {
    segmentMode = 'ignoreRange';
    await runDownload();

    expect(episode.status, DownloadStatus.completed,
        reason: episode.errorMessage);
    expect(await getFile('video.mp4').length(), payloadA.length);
    expect(await getFile('video.mp4').readAsBytes(), orderedEquals(payloadA));
    // 并行未接管: 不产生 meta/分片
    expect(getFile('video.mp4.tmp.pmeta').existsSync(), isFalse);
    expect(getFile('video.mp4.tmp.part0').existsSync(), isFalse);
  });

  test('Content-Range 起点不一致: 任务快速失败 (不静默写坏文件)', () async {
    segmentMode = 'wrongStart';
    await runDownload();

    expect(episode.status, DownloadStatus.failed);
  });

  test('无强 ETag sidecar: 续传弃片重新探测', () async {
    await seedInterruptedState(etag: etagA, writeEtag: false);
    await runDownload(resume: true);

    expect(episode.status, DownloadStatus.completed,
        reason: episode.errorMessage);
    // 弃片重下: 最终文件与源一致 (垃圾分片不残留)
    expect(await getFile('video.mp4').readAsBytes(), orderedEquals(payloadA));
    expect(getFile('video.mp4.tmp.etag').existsSync(), isFalse);
    // 弃片后重新探测
    expect(requests.any((r) => r.range == 'bytes=0-0'), isTrue);
  });

  test('If-Range 校验失败 (资源变更): 弃片重探测一次后完成新资源', () async {
    await seedInterruptedState(etag: etagA);
    currentEtag = etagB;
    currentPayload = payloadB;
    await runDownload(resume: true);

    expect(episode.status, DownloadStatus.completed,
        reason: episode.errorMessage);
    expect(
        await getFile('video.mp4').readAsBytes(), orderedEquals(payloadB));
    // 旧分片请求确实带了 If-Range (旧 etag)
    final segmentRequestsWithOldTag = requests
        .where((r) => r.range != null && r.range != 'bytes=0-0')
        .where((r) => r.ifRange == etagA)
        .length;
    expect(segmentRequestsWithOldTag, greaterThanOrEqualTo(1));
    // 重探测保存了新 etag; 拼装完成后清理
    expect(getFile('video.mp4.tmp.etag').existsSync(), isFalse);
  });

  test('强 ETag 一致: 按段续传, 保留旧分片且不重探测', () async {
    await seedInterruptedState(etag: etagA);
    await runDownload(resume: true);

    expect(episode.status, DownloadStatus.completed,
        reason: episode.errorMessage);
    expect(await getFile('video.mp4').readAsBytes(), orderedEquals(payloadA));
    // 无弃片 → 不应再次出现 1 字节探测
    final probesAfterFirst =
        requests.skipWhile((r) => r.range == null).toList();
    expect(
        probesAfterFirst.where((r) => r.range == 'bytes=0-0'), isEmpty);
    // 续传请求带 If-Range
    expect(
        requests.any((r) => r.ifRange == etagA && r.range != 'bytes=0-0'),
        isTrue);
    expect(getFile('video.mp4.tmp.etag').existsSync(), isFalse);
  });
}
