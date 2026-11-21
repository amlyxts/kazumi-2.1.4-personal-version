import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_error_mapper.dart';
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
  // — 响应体为空时自动换主域名重试一次; 回退成功后会话内直接走主域名,
  // 避免每条请求重复付出一次失败成本。collections POST 为幂等的收藏
  // 状态更新, 回退不会产生重复副作用。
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
    final response = await _send(
      method: method,
      url: effectiveUrl,
      data: data,
      queryParameters: queryParameters,
      requiresAuth: requiresAuth,
      accessToken: accessToken,
      cancelToken: cancelToken,
    );
    if (!_looksEmpty(response) || !_isMirrorApiHost(effectiveUrl)) {
      return response;
    }
    // 空响应 → 换主域名重试一次 (幂等端点)
    KazumiLogger().w(
        'BangumiClient: empty response from mirror, retry via main host');
    final retried = await _send(
      method: method,
      url: _swapToMainHost(effectiveUrl),
      data: data,
      queryParameters: queryParameters,
      requiresAuth: requiresAuth,
      accessToken: accessToken,
      cancelToken: cancelToken,
    );
    if (!_looksEmpty(retried)) {
      _preferMainHost = true;
    }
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

  bool _looksEmpty(dynamic data) =>
      data == null || (data is String && data.trim().isEmpty);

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
