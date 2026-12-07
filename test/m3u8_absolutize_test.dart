import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/video_source/video_source_format.dart';
import 'package:kazumi/utils/m3u8_parser.dart';
import 'package:kazumi/webview/video/video_webview_controller.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my新增 20261208] 2.4.9 m3u8 enhance 验证 (闲时任务 S7, §6):
/// 6.1 absolutizeUris 十个必写用例; 6.3 非 GET 可控集成测试
/// (notifySniffedSource 绝对化+落盘+本地路径进播放)。
///
/// 测试子类暴露 @protected 成员; path_provider 用平台接口假体
/// (dev_dependencies 既有 path_provider_platform_interface)。

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getTemporaryPath() async => basePath;
}

class _TestController extends VideoWebviewController<int> {
  @override
  Future<void> init() async {}

  @override
  Future<void> loadUrl(String url, bool useLegacyParser, {int offset = 0}) async {}

  @override
  Future<void> unloadPage() async {}

  @override
  Future<void> dispose() async {}

  // 暴露 protected 供测试驱动
  Future<void> sniff(
    String url, {
    String? method,
    String? body,
    VideoSourceFormat format = VideoSourceFormat.auto,
  }) {
    return notifySniffedSource(url,
        method: method, body: body, format: format);
  }
}

void main() {
  const base = 'https://cdn.example.com/vod/ep1/index.m3u8';

  group('M3u8Parser.absolutizeUris (§6.1)', () {
    test('1. 普通分片相对 URI 绝对化', () {
      expect(
        M3u8Parser.absolutizeUris('#EXTM3U\nseg-1.ts\n', base),
        '#EXTM3U\nhttps://cdn.example.com/vod/ep1/seg-1.ts\n',
      );
    });

    test('2. 上级目录相对 (../seg.ts)', () {
      expect(
        M3u8Parser.absolutizeUris('../seg.ts', base),
        'https://cdn.example.com/vod/seg.ts',
      );
    });

    test('3. 协议相对 (//host/x.ts) 继承 scheme', () {
      expect(
        M3u8Parser.absolutizeUris('//cdn2.example.com/x.ts', base),
        'https://cdn2.example.com/x.ts',
      );
    });

    test('4. 绝对 URI 原样保留', () {
      const line = 'https://other.com/a.ts? q=1';
      expect(M3u8Parser.absolutizeUris(line, base), line);
    });

    test('5. 查询参数保留', () {
      expect(
        M3u8Parser.absolutizeUris('seg.ts?token=x', base),
        'https://cdn.example.com/vod/ep1/seg.ts?token=x',
      );
    });

    test('6. %XX 不二次编码, 空格/中文一次性正确编码', () {
      // 已编码 %20 保持原样 (不出现 %2520)
      expect(
        M3u8Parser.absolutizeUris('seg%201.ts', base),
        'https://cdn.example.com/vod/ep1/seg%201.ts',
      );
      // 裸空格编码一次
      expect(
        M3u8Parser.absolutizeUris('seg 1.ts', base),
        'https://cdn.example.com/vod/ep1/seg%201.ts',
      );
      // 中文按 UTF-8 编码一次 (不出现双重编码/乱码)
      expect(
        M3u8Parser.absolutizeUris('中文.ts', base),
        'https://cdn.example.com/vod/ep1/%E4%B8%AD%E6%96%87.ts',
      );
    });

    test('7. EXT-X-KEY URI 属性替换', () {
      const content = '#EXTM3U\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x1\n'
          'seg-1.ts\n';
      expect(
        M3u8Parser.absolutizeUris(content, base),
        '#EXTM3U\n'
            '#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/vod/ep1/key.bin",IV=0x1\n'
            'https://cdn.example.com/vod/ep1/seg-1.ts\n',
      );
    });

    test('8. EXT-X-MAP URI 属性替换', () {
      const content = '#EXTM3U\n'
          '#EXT-X-MAP:URI="init.mp4"\n';
      expect(
        M3u8Parser.absolutizeUris(content, base),
        '#EXTM3U\n'
            '#EXT-X-MAP:URI="https://cdn.example.com/vod/ep1/init.mp4"\n',
      );
    });

    test('9. 非 URI 标签/注释不变, 含 URI 的标签通用替换', () {
      const content = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '# a comment line\n'
          '#EXTINF:6.0,\n';
      expect(M3u8Parser.absolutizeUris(content, base), content);
    });

    test('10. 空行/首尾空白保留 + 幂等', () {
      const content = '\n#EXTM3U\n  seg-1.ts  \n\n#EXT-X-ENDLIST\n';
      final once = M3u8Parser.absolutizeUris(content, base);
      final twice = M3u8Parser.absolutizeUris(once, base);
      expect(once, contains('\n\n'));
      expect(once.split('\n').where((l) => l.trim() == 'seg-1.ts'), isEmpty);
      expect(twice, once);
    });
  });

  group('notifySniffedSource 非 GET 集成 (§6.2/§6.3)', () {
    late Directory tempDir;
    late _TestController controller;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('kazumi_m3u8_test');
      PathProviderPlatform.instance = _TestPaths(tempDir.path);
      controller = _TestController();
    });

    tearDown(() async {
      controller.disposeEventControllers();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('POST 播放列表: 绝对化落盘 + 本地路径 + hls 进播放', () async {
      final events = <VideoParserEvent>[];
      final firstEvent = Completer<VideoParserEvent>();
      controller.onVideoURLParser.listen((e) {
        events.add(e);
        if (!firstEvent.isCompleted) firstEvent.complete(e);
      });

      const body = '#EXTM3U\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
          'seg-1.ts\n'
          '../seg2.ts\n';
      await controller.sniff(
        'https://api.example.com/playlist.php',
        method: 'POST',
        body: body,
      );
      // 广播流回调经微任务投递, 等首个事件到达再断言
      final event =
          await firstEvent.future.timeout(const Duration(seconds: 5));

      expect(events.length, 1);
      // 以本地文件路径进入播放 (hls)
      expect(p.isAbsolute(event.url), isTrue);
      expect(event.url.endsWith('.m3u8'), isTrue);
      expect(event.format, VideoSourceFormat.hls);

      final file = File(event.url);
      expect(await file.exists(), isTrue);
      final written = await file.readAsString();
      expect(written, contains('#EXT-X-KEY:METHOD=AES-128,URI="https://api.example.com/key.bin"'));
      expect(written, contains('https://api.example.com/seg-1.ts'));
      expect(written, contains('https://api.example.com/seg2.ts'));
      expect(written.startsWith('#EXTM3U'), isTrue);
    });

    test('同内容幂等 (md5 命名可覆盖), 异内容不同文件 (§6.2.3/§6.2.4)', () async {
      const body = '#EXTM3U\nseg-1.ts\n';
      await controller.sniff('https://a.example.com/x.php',
          method: 'POST', body: body);
      await controller.sniff('https://a.example.com/x.php',
          method: 'POST', body: body);
      await controller.sniff('https://b.example.com/other.php',
          method: 'POST', body: '#EXTM3U\nseg-9.ts\n');

      final files = tempDir.listSync().whereType<File>().toList();
      expect(files.length, 2);
      for (final f in files) {
        expect(p.basename(f.path), startsWith('kazumi_'));
        expect(f.lengthSync(), greaterThan(0));
      }
    });

    test('GET (含 null method) 原路透传, 不写文件 (§6.2.8)', () async {
      final events = <VideoParserEvent>[];
      controller.onVideoURLParser.listen(events.add);

      await controller.sniff(
        'https://cdn.example.com/live.m3u8',
        method: 'GET',
        format: VideoSourceFormat.hls,
      );
      await controller.sniff('https://cdn.example.com/direct.mp4');

      expect(events.length, 2);
      expect(events[0].url, 'https://cdn.example.com/live.m3u8');
      expect(events[0].format, VideoSourceFormat.hls);
      expect(events[1].url, 'https://cdn.example.com/direct.mp4');
      expect(events[1].format, VideoSourceFormat.auto);
      expect(tempDir.listSync().whereType<File>(), isEmpty);
    });
  });
}
