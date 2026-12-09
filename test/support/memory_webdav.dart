// [my新增 A6.1 20261209] 内存 WebDAV 测试夹具 — 语义与
// test/webdav_service_test.dart 的 _MemoryWebDavClient/_MemoryPublishOps
// 同构 (坚果云实测行为同构: PUT 新建 201/覆盖 204; COPY/MOVE 目标已存在
// 409; DELETE 204; GET 200/404), 供多测试文件复用。零真实云端请求。
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:kazumi/services/sync/webdav_remote_file_commit.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

/// 内存 WebDAV Client (含故障注入缝: 读失败/写失败/上传计数)。
class MemoryWebDavClient implements webdav.Client {
  MemoryWebDavClient() : c = webdav.WdDio();

  final files = <String, String>{};
  final uploadedPaths = <String>[];

  /// 注入: 下 N 次 GET 返回 500 (网络失败模拟)。
  int failReads = 0;

  /// 注入: 下 N 次上传抛错 (发布失败模拟)。
  int failUploads = 0;

  /// 上传前钩子 (同步中产生新变更场景用)。
  Future<void> Function()? beforeUpload;

  @override
  final webdav.WdDio c;

  @override
  void setHeaders(Map<String, dynamic> headers) => c.options.headers = headers;

  @override
  Future<void> ping([CancelToken? cancelToken]) async {}

  @override
  Future<void> mkdir(String path, [CancelToken? cancelToken]) async {}

  @override
  Future<List<webdav.File>> readDir(
    String path, [
    CancelToken? cancelToken,
  ]) async {
    return [
      for (final entry in files.entries)
        if (entry.key.startsWith('$path/'))
          webdav.File(
            name: entry.key.substring(path.length + 1),
            isDir: false,
            size: entry.value.length,
          ),
    ];
  }

  @override
  Future<void> read2File(
    String path,
    String savePath, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final contents = files[path];
    if (contents == null) throw StateError('File missing: $path');
    await File(savePath).writeAsString(contents);
  }

  @override
  Future<void> writeFromFile(
    String localFilePath,
    String path, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    await beforeUpload?.call();
    if (failUploads > 0) {
      failUploads--;
      throw StateError('Upload failed (injected)');
    }
    uploadedPaths.add(path);
    files[path] = await File(localFilePath).readAsString();
  }

  @override
  Future<void> remove(String path, [CancelToken? cancelToken]) async {
    files.remove(path);
  }

  @override
  Future<void> rename(
    String oldPath,
    String newPath,
    bool overwrite, [
    CancelToken? cancelToken,
  ]) async {
    files[newPath] = files.remove(oldPath)!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 内存发布低层操作语义 (PUT/COPY/MOVE/DELETE/GET 精确状态码)。
class MemoryPublishOps implements WebDavPublishOps {
  MemoryPublishOps(this.client);
  final MemoryWebDavClient client;

  @override
  Future<int> putFromFile(String localFilePath, String remotePath) async {
    final existed = client.files.containsKey(remotePath);
    await client.writeFromFile(localFilePath, remotePath);
    return existed ? 204 : 201;
  }

  @override
  Future<WebDavGetResult> getBytes(String remotePath) async {
    if (client.failReads > 0) {
      client.failReads--;
      return const WebDavGetResult(500, null);
    }
    final contents = client.files[remotePath];
    if (contents == null) return const WebDavGetResult(404, null);
    return WebDavGetResult(200, utf8.encode(contents));
  }

  @override
  Future<int> copyNoOverwrite(String sourcePath, String destinationPath) async {
    if (client.files.containsKey(destinationPath)) return 409;
    final source = client.files[sourcePath];
    if (source == null) return 404;
    client.files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> moveNoOverwrite(String sourcePath, String destinationPath) async {
    if (client.files.containsKey(destinationPath)) return 409;
    final source = client.files[sourcePath];
    if (source == null) return 404;
    client.files.remove(sourcePath);
    client.files[destinationPath] = source;
    return 201;
  }

  @override
  Future<int> delete(String remotePath) async {
    client.files.remove(remotePath);
    return 204;
  }

  @override
  Future<List<String>> listNames(String parentPath) async {
    final prefix = parentPath.endsWith('/') ? parentPath : '$parentPath/';
    return [
      for (final key in client.files.keys)
        if (key.startsWith(prefix) &&
            !key.substring(prefix.length).contains('/'))
          key.substring(prefix.length),
    ];
  }
}
