import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_error_mapper.dart';
import 'package:kazumi/request/core/network_exception.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/network/bangumi_acceleration.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/bangumi_mirror_credentials.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:kazumi/utils/crypto.dart';

class BangumiClient {
  BangumiClient._();

  static final BangumiClient instance = BangumiClient._();

  // [my修复] bgm 备用 API 域名 (bgmapi.com) 20261121 起对全部 API 请求
  // 返回空 200 (实测 me/collections/subjects 均空体, 主域名 bgm.tv 正常)
  // — 镜像不可用时自动换主域名重试一次; 回退成功后会话内直接走主域名,
  // 避免每条请求重复付出一次失败成本。collections POST 为幂等的收藏
  // 状态更新, 回退不会产生重复副作用。
  //
  // [my修复·20261126] N5: 20261123 起 bgmapi.com 由"空 200"恶化为 404/超时
  // (镜像整域不可用, 手机网络与代理路由均实测; 主域名 bgm.tv 正常) — 原
  // 回退只认空体, 镜像故障时请求直接失败 (新版 iOS 包 bgm 连接必然失败)。
  // 回退判据扩为"镜像整域故障":
  //   ① 响应体非 JSON (空体/CF 拦截页) — 旧"空 200"形态与其升级形态;
  //   ② HTTP 403/404/5xx — 域级不可用与 CF 拦截, 重试主域名语义不变;
  //   ③ 连接/收发超时、连接错误、未知网络错误 — 域名不可达的常见表现。
  // 401/429 属账号级语义 (token 失效/限流), 两域名表现一致, 重试无意义
  // 故不回退; 取消 (用户主动) 与证书错误同理不回退。
  static bool _preferMainHost = false;

  bool get _useMainHost => _preferMainHost;

  /// 测试钩子: 归零会话级域名偏好 (静态标志跨用例持久)。
  void resetSessionPreference() {
    _preferMainHost = false;
  }

  Future<dynamic> get(
    String url, {
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    String? accessToken,
    CancelToken? cancelToken,
  }) async {
    final response = await _request(
      method: 'GET',
      url: url,
      queryParameters: queryParameters,
      requiresAuth: requiresAuth,
      accessToken: accessToken,
      cancelToken: cancelToken,
    );
    return response;
  }

  Future<dynamic> post(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    CancelToken? cancelToken,
  }) async {
    final response = await _request(
      method: 'POST',
      url: url,
      data: data,
      queryParameters: queryParameters,
      requiresAuth: requiresAuth,
      cancelToken: cancelToken,
    );
    return response;
  }

  Future<dynamic> _request({
    required String method,
    required String url,
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    String? accessToken,
    CancelToken? cancelToken,
  }) async {
    final effectiveUrl =
        _useMainHost ? _swapToMainHost(url) : url;
    final onMirror = _isMirrorApiHost(effectiveUrl);

    Future<dynamic> send(String targetUrl) => _send(
          method: method,
          url: targetUrl,
          data: data,
          queryParameters: queryParameters,
          requiresAuth: requiresAuth,
          accessToken: accessToken,
          cancelToken: cancelToken,
        );

    dynamic response;
    var mirrorUnavailable = false;
    try {
      response = await send(effectiveUrl);
      mirrorUnavailable = onMirror && _looksBroken(response);
    } on NetworkException catch (error) {
      if (!onMirror || !_isMirrorOutage(error)) rethrow;
      mirrorUnavailable = true;
      KazumiLogger().w(
          'BangumiClient: mirror error, will retry via main host: $error');
    }
    if (!mirrorUnavailable) {
      return response;
    }
    // 镜像整域故障 → 换主域名重试一次 (幂等端点)。重试抛出即两域皆不可用,
    // 偏好不变; 只要主域名应答 (含 POST 的 202 空体) 即会话固定主域名。
    final retried = await send(_swapToMainHost(effectiveUrl));
    _preferMainHost = true;
    return retried;
  }

  Future<dynamic> _send({
    required String method,
    required String url,
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    String? accessToken,
    CancelToken? cancelToken,
  }) async {
    try {
      final options = Options(
        headers: _headers(
          requiresAuth: requiresAuth,
          accessToken: accessToken,
          url: url,
          method: method,
          data: data,
        ),
      );
      final response = method == 'GET'
          ? await DioFactory.bangumiDio.get(
              url,
              queryParameters: queryParameters,
              options: options,
              cancelToken: cancelToken,
            )
          : await DioFactory.bangumiDio.post(
              url,
              data: data,
              queryParameters: queryParameters,
              options: options,
              cancelToken: cancelToken,
            );
      return response.data;
    } on DioException catch (e) {
      throw await NetworkErrorMapper.mapException(e);
    }
  }

  // 非 JSON 响应体 = 镜像异常 (空 200 / CF 拦截页等)。bgm 各端点恒返
  // JSON 对象/数组, 顶层字符串只可能是错误页, 故一律视为不可用。
  bool _looksBroken(dynamic data) => data == null || data is String;

  // 镜像整域故障判定 (仅状态码/网络层), 见 _preferMainHost 注释。
  static bool _isMirrorOutage(NetworkException error) {
    switch (error.type) {
      case NetworkExceptionType.badResponse:
        final status = error.statusCode;
        return status == 403 ||
            status == 404 ||
            (status != null && status >= 500);
      case NetworkExceptionType.connectionTimeout:
      case NetworkExceptionType.receiveTimeout:
      case NetworkExceptionType.sendTimeout:
      case NetworkExceptionType.connectionError:
      case NetworkExceptionType.unknown:
        return true;
      case NetworkExceptionType.badCertificate:
      case NetworkExceptionType.cancel:
      case NetworkExceptionType.parseError:
        return false;
    }
  }

  bool _isMirrorApiHost(String url) =>
      Uri.parse(url).host ==
      Uri.parse(ApiEndpoints.bangumiAuthAPIMirrorDomain).host;

  String _swapToMainHost(String url) {
    final uri = Uri.parse(url);
    final main = Uri.parse(ApiEndpoints.bangumiAPIDomain);
    return uri.replace(host: main.host).toString();
  }

  Map<String, dynamic> _headers({
    required bool requiresAuth,
    String? accessToken,
    required String url,
    required String method,
    Object? data,
  }) {
    final headers = <String, dynamic>{...bangumiHTTPHeader};
    final bangumiSyncEnable = GStorage.getSetting(
      SettingsKeys.bangumiSyncEnable,
    );
    final token =
        (accessToken ??
                GStorage.getSetting<String>(SettingsKeys.bangumiAccessToken))
            .trim();
    if ((requiresAuth || bangumiSyncEnable) && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    if (_shouldSignProtectedMirrorRequest(url, method)) {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final body = data == null ? '' : jsonEncode(data);
      headers['X-AppId'] = bangumiMirrorCredentials['id'];
      headers['X-Timestamp'] = timestamp;
      headers['X-Signature'] = generateBangumiMirrorSearchSignature(
        method: method,
        path: Uri.parse(url).path,
        body: body,
        timestamp: timestamp,
      );
    }
    return headers;
  }

  bool _shouldSignProtectedMirrorRequest(String url, String method) {
    final uri = Uri.parse(url);
    if (BangumiAcceleration.current != BangumiAcceleration.mirror ||
        !ApiEndpoints.bangumiPublicApiHosts.contains(uri.host)) {
      return false;
    }
    final path = uri.path;
    if (method == 'POST' && path == '/v0/search/subjects') {
      return true;
    }
    if (method != 'GET') {
      return false;
    }
    return path.startsWith('/p1/subjects/') && path.endsWith('/comments') ||
        path.startsWith('/p1/episodes/') && path.endsWith('/comments') ||
        path.startsWith('/p1/characters/') && path.endsWith('/comments');
  }
}
