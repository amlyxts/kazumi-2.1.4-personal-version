import 'dart:io';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:kazumi/webview/video/impl/video_webview_android_impl.dart';
import 'package:kazumi/webview/video/impl/video_webview_impl.dart';
import 'package:kazumi/webview/video/impl/video_webview_windows_impl.dart';
import 'package:kazumi/webview/video/impl/video_webview_linux_impl.dart';
import 'package:kazumi/webview/video/impl/video_webview_apple_impl.dart';
import 'package:kazumi/services/platform/webview_feature_service.dart';
import 'package:kazumi/services/video_source/video_source_format.dart';
import 'package:kazumi/utils/m3u8_parser.dart';
import 'package:kazumi/utils/media.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

typedef VideoParserEvent = ({
  String url,
  int offset,
  VideoSourceFormat format,
});

abstract class VideoWebviewController<T> {
  // WebView controller.
  T? webviewController;

  // Retry count
  int count = 0;
  // Last watched position
  int offset = 0;
  bool isIframeLoaded = false;
  bool isVideoSourceLoaded = false;

  /// [my修复 F7 20261128] 会话稳定 UA（解析服务在创建 WebView 前注入）：
  /// 嗅探 WebView 与 mpv/下载共用同一 UA，修复 UA 分裂（null = 未注入，
  /// impl 回退旧随机行为）。Windows WebView2 通道暂不支持设置 UA（备案）。
  String? sessionUserAgent;

  /// WebView initialization method.
  Future<void> init();

  final StreamController<bool> initEventController =
      StreamController<bool>.broadcast();

  // Stream to notify when the webview is initialized
  Stream<bool> get onInitialized => initEventController.stream;

  final StreamController<String> logEventController =
      StreamController<String>.broadcast();

  // Stream to subscribe to webview logs
  Stream<String> get onLog => logEventController.stream;

  final StreamController<bool> videoLoadingEventController =
      StreamController<bool>.broadcast();

  // Stream to notify when the video source is loaded
  Stream<bool> get onVideoLoading => videoLoadingEventController.stream;

  // Stream to notify when a video source URL is resolved, including its
  // playback offset and any format information confirmed by the parser.
  final StreamController<VideoParserEvent> _videoParserEventController =
      StreamController<VideoParserEvent>.broadcast();

  Stream<VideoParserEvent> get onVideoURLParser =>
      _videoParserEventController.stream;

  @protected
  void notifyVideoSourceResolved(
    String url, {
    VideoSourceFormat format = VideoSourceFormat.auto,
  }) {
    _videoParserEventController.add((
      url: url,
      offset: offset,
      format: format,
    ));
  }

  /// Playlists fetched by non-GET requests cannot be replayed by URL, so they
  /// are played from a local copy of [body].
  /// [my新增 20261208] 对齐 upstream-2.4.9 (b0545471): 非 GET 嗅探到的播放
  /// 列表无法按 URL 重放, 绝对化后落本地临时 m3u8 (内容 md5 命名, 同内容
  /// 幂等覆盖) 再播放; 日志只含 method + url, 不含 body/header/凭据。
  @protected
  Future<void> notifySniffedSource(
    String url, {
    String? method,
    String? body,
    VideoSourceFormat format = VideoSourceFormat.auto,
  }) async {
    if (method == null || body == null || method.toUpperCase() == 'GET') {
      notifyVideoSourceResolved(url, format: format);
      return;
    }
    final playlist = M3u8Parser.absolutizeUris(body, url);
    final name = 'kazumi_${md5.convert(utf8.encode(playlist))}.m3u8';
    final file = File(path.join(await getPlayerTempPath(), name));
    await file.writeAsString(playlist);
    logEventController.add('Loading $method playlist body from $url');
    notifyVideoSourceResolved(file.path, format: VideoSourceFormat.hls);
  }

  /// [my修复 F19 20261128] HLS 判定（平台无关 demuxer hint）：URL 路径
  /// .m3u8 → hls，其余 auto。Windows 通道有原生 m3u8 事件；其余平台在
  /// 嗅探回调（JS 通道）按 URL 形态判定，播放侧 demuxer hint 消费端
  /// (player_playback_controller) 零改动。
  @protected
  VideoSourceFormat detectFormatFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.path.toLowerCase().endsWith('.m3u8')) {
      return VideoSourceFormat.hls;
    }
    return VideoSourceFormat.auto;
  }

  void disposeEventControllers() {
    if (!initEventController.isClosed) {
      initEventController.close();
    }
    if (!logEventController.isClosed) {
      logEventController.close();
    }
    if (!videoLoadingEventController.isClosed) {
      videoLoadingEventController.close();
    }
    if (!_videoParserEventController.isClosed) {
      _videoParserEventController.close();
    }
  }

  /// WebView load URL method.
  Future<void> loadUrl(String url, bool useLegacyParser, {int offset = 0});

  /// WebView unload page method.
  Future<void> unloadPage();

  /// WebView dispose method.
  Future<void> dispose();
}

class VideoWebviewControllerFactory {
  static VideoWebviewController getController() {
    if (Platform.isWindows) {
      return VideoWebviewWindowsImpl();
    }
    if (Platform.isLinux) {
      return VideoWebviewLinuxImpl();
    }
    if (Platform.isMacOS || Platform.isIOS) {
      return VideoWebviewAppleImpl();
    }
    if (Platform.isAndroid &&
        WebViewFeatureService.isDocumentStartScriptSupported) {
      return VideoWebviewAndroidImpl();
    }
    return VideoWebviewImpl();
  }
}
