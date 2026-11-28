import 'dart:io';

import 'package:kazumi/services/logging/logger.dart';

/// [my修复 F15 20261128] KAZUMI_SKIP_DUMP 全路径覆盖（审查 P2-9：原只覆盖
/// 取页成功路径；超时转储曾无条件写系统临时目录，不尊重开关）。
///
/// 设 `KAZUMI_SKIP_DUMP=<dir>` 时，取页/超时/FlareSolverr 求解/视频嗅探各
/// 路径统一落盘取证；未设 = 一律不落盘（诊断增强，默认行为不变——超时
/// 转储从"无条件写"收敛为"开关内写"，转储消息中的路径为空即未落盘）。
class DiagnosticDump {
  DiagnosticDump._();

  static String? _dirCache;
  static bool _dirCacheResolved = false;

  /// 转储目录（KAZUMI_SKIP_DUMP）；未设置/为空 = null。
  static String? get dumpDir {
    if (!_dirCacheResolved) {
      final raw = Platform.environment['KAZUMI_SKIP_DUMP'];
      _dirCache = (raw == null || raw.isEmpty) ? null : raw;
      _dirCacheResolved = true;
    }
    return _dirCache;
  }

  static String _safeName(String url) {
    final u = Uri.tryParse(url);
    var safe = '${u?.host ?? 'unknown'}${u?.path.replaceAll('/', '_') ?? ''}';
    safe = safe.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
    if (safe.length > 80) safe = safe.substring(0, 80);
    return '${safe}_${(u?.hashCode ?? url.hashCode).abs() % 10000}';
  }

  /// 落盘文本取证。返回文件路径；未设开关或写失败 = ''（调用方按空处理）。
  static Future<String> dumpText(
    String kind,
    String url,
    String content, {
    String ext = 'html',
  }) async {
    final dir = dumpDir;
    if (dir == null) return '';
    try {
      await Directory(dir).create(recursive: true);
      final file = File(
          '$dir/${kind}_${_safeName(url)}_${DateTime.now().millisecondsSinceEpoch % 100000}.$ext');
      await file.writeAsString(content, flush: true);
      return file.path;
    } catch (e) {
      KazumiLogger().w('DiagnosticDump: 落盘失败 ($kind): $e');
      return '';
    }
  }
}
