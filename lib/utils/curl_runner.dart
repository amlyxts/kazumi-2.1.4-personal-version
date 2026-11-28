import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kazumi/request/core/network_config.dart';

/// [my修复 F17 20261128] curl 可执行文件解析（P2-8 部分）：
/// Windows 维持 System32 探测（系统 curl 走 Schannel 指纹，过盾必需；
/// PATH 上的 git/MSYS curl 多为 OpenSSL 指纹，反而可能被 bgm/CF 边缘
/// 拦截，故不走 PATH）；POSIX 直接返回 'curl' 交由 PATH 解析——此前
/// 四处硬编码 Windows 路径使 Linux/macOS 的 bgm 搜索/webLogin 恒报
/// "curl.exe 不可用"。
String? curlExecutable() {
  if (Platform.isWindows) {
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final exe = '$root\\System32\\curl.exe';
    return File(exe).existsSync() ? exe : null;
  }
  return 'curl';
}

/// [my重构 F18 20261128] 统一 curl 执行器（长期技术债 P2-8：bgm/FS/
/// 源搜索/评论四处包装各自手写参数拼装与响应解析，改代理/UA 逻辑容易
/// 漏一处）。仅内部重构，行为不变——各调用方的代理来源、UA 缺省、
/// 超时、退出码语义保持原样。
class CurlHttpRequest {
  CurlHttpRequest({
    required this.url,
    this.method = 'GET',
    this.userAgent = '',
    this.cookie = '',
    this.body,
    this.contentType,
    this.followRedirects = false,
    this.maxTimeSeconds = 25,
    this.proxyArgs = const [],
  });

  final String url;
  final String method;
  final String userAgent;
  final String cookie;

  /// POST 载荷（--data-raw 原样传；调用方自行编码）。
  final String? body;
  final String? contentType;
  final bool followRedirects;
  final int maxTimeSeconds;

  /// 代理参数（如 ['-x','http://host:port']；无代理 = const []）。
  final List<String> proxyArgs;
}

/// 统一响应：状态行取最后一个 HTTP 块（-L 链正确收敛到最终状态；
/// 无 -L 时与原单块解析等价）；头名小写、后者覆盖；set-cookie/location
/// 单列（bgm 网页线依赖）。
class CurlHttpResponse {
  CurlHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.setCookies,
    required this.location,
    required this.bodyBytes,
    required this.exitCode,
    required this.elapsedMs,
  });

  final int statusCode;
  final Map<String, String> headers;
  final List<String> setCookies;
  final String? location;
  final Uint8List bodyBytes;
  final int exitCode;
  final int elapsedMs;

  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

/// [my重构 F18] 统一执行器：head/body 落共享临时目录（每次调用唯一文件名，
/// 防并发覆盖），解析响应头块。进程级失败（无法启动 curl）抛异常，由调用
/// 方按各自语义处理；非零退出码不在此处定夺（保留在 [CurlHttpResponse]）。
Future<CurlHttpResponse> runCurl(CurlHttpRequest request) async {
  final exe = curlExecutable();
  if (exe == null) {
    throw Exception('curl 不可用（未找到系统 curl）');
  }
  final workDir = _workDir ??=
      await Directory.systemTemp.createTemp('kazumi-curl-runner-');
  final token = DateTime.now().microsecondsSinceEpoch;
  final headFile = '${workDir.path}${Platform.pathSeparator}h$token.txt';
  final bodyFile = '${workDir.path}${Platform.pathSeparator}b$token.txt';
  final sw = Stopwatch()..start();
  try {
    final r = await Process.run(exe, [
      '-s',
      '--max-time',
      '${request.maxTimeSeconds}',
      '-D',
      headFile,
      '-o',
      bodyFile,
      ...request.proxyArgs,
      if (request.userAgent.isNotEmpty) ...['-A', request.userAgent],
      if (request.cookie.isNotEmpty) ...['-H', 'Cookie: ${request.cookie}'],
      if (request.contentType != null) ...['-H', 'Content-Type: ${request.contentType}'],
      if (request.method == 'POST' && request.body != null) ...[
        '-X',
        'POST',
        '--data-raw',
        request.body!,
      ],
      if (request.followRedirects) '-L',
      request.url,
    ]);
    final elapsed = sw.elapsedMilliseconds;
    String headText = '';
    Uint8List bodyBytes = Uint8List(0);
    try {
      headText = await File(headFile).readAsString();
    } catch (_) {}
    try {
      bodyBytes = await File(bodyFile).readAsBytes();
    } catch (_) {}
    var statusCode = 0;
    final headers = <String, String>{};
    final setCookies = <String>[];
    String? location;
    for (final rawLine in headText.split('\n')) {
      final line = rawLine.trim();
      final m = RegExp(r'^HTTP/[\d.]+\s+(\d{3})').firstMatch(line);
      if (m != null) {
        statusCode = int.parse(m.group(1)!);
        continue;
      }
      final i = line.indexOf(':');
      if (i <= 0) continue;
      final name = line.substring(0, i).toLowerCase();
      final value = line.substring(i + 1).trim();
      if (name == 'set-cookie') {
        setCookies.add(value);
      } else if (name == 'location') {
        location = value;
      }
      headers[name] = value;
    }
    return CurlHttpResponse(
      statusCode: statusCode,
      headers: headers,
      setCookies: setCookies,
      location: location,
      bodyBytes: bodyBytes,
      exitCode: r.exitCode,
      elapsedMs: elapsed,
    );
  } finally {
    for (final f in [headFile, bodyFile]) {
      try {
        await File(f).delete();
      } catch (_) {}
    }
  }
}

Directory? _workDir;

/// [my修复 F17] NetworkConfig 代理参数便捷构造（FS/源搜索/评论三处原有的
/// "白名单域名走代理" 拼装收口）：无代理返回空列表。
List<String> curlProxyArgsFor(Uri url) {
  final proxy = NetworkConfig.fromSettings().proxyForUri(url);
  if (proxy == null) return const [];
  return ['-x', 'http://${proxy.host}:${proxy.port}'];
}
