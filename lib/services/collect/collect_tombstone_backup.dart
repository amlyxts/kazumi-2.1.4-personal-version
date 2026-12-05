import 'dart:convert';
import 'dart:io';

import 'package:webdav_client/webdav_client.dart' as webdav;

import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/collect/collect_module.dart';

/// [my新增 20261206] 删除传播安全网 — 因墓碑（另一设备的删除记录）被移除
/// 的本机收藏，先无损写本机 JSON 备份，再上传坚果云（远端保留 30 天）。
/// 全部为静态函数；写盘用"写临时文件再改名"。
///
/// 无损范围（对 Hive 持久化字段）：BangumiItem 全部 @HiveField
/// （id/type/name/nameCn/summary/airDate/airWeekday/rank/images/tags/
/// alias/ratingScore/votes/votesCount/info——info 是直连条目的播放地址，
/// 不能丢）+ CollectedBangumi 的 type/section/time/bgmAssoc（bgm 关联
/// 不能丢）。metaTags 尽力保留（非 Hive 持久化）；interest 非 Hive 持久化
/// 且无现成序列化（User 图谱），不在备份范围内。不要照搬
/// CollectExportService._entryToJson——它不含 bgmAssoc 等字段，不是无损的。
class CollectTombstoneBackup {
  /// 远端备份保留期（§6.4：云端保留 30 天）。
  static const Duration remoteRetention = Duration(days: 30);

  /// 远端备份文件名前缀（/kazumiSync/removedCollectibles.<设备>.<时间>.json）。
  static const String remoteNamePrefix = 'removedCollectibles.';

  /// 本机备份文件 kind 标识。
  static const String backupKind = 'kazumi-collect-tombstone-removed';

  // ---- a. 无损编解码 ----

  /// [my新增 20261206] 条目 → JSON（无损，见类注释的范围说明）。
  static Map<String, dynamic> entryToJson(CollectedBangumi entry) {
    final item = entry.bangumiItem;
    return {
      'bangumiItem': {
        'id': item.id,
        'type': item.type,
        'name': item.name,
        'nameCn': item.nameCn,
        'summary': item.summary,
        'airDate': item.airDate,
        'airWeekday': item.airWeekday,
        'rank': item.rank,
        'images': item.images,
        'tags': [
          for (final tag in item.tags)
            {
              'name': tag.name,
              'count': tag.count,
              'totalCount': tag.totalCount,
            },
        ],
        'alias': item.alias,
        'ratingScore': item.ratingScore,
        'votes': item.votes,
        'votesCount': item.votesCount,
        'info': item.info,
        // 尽力保留（非 Hive 持久化字段）
        'metaTags': item.metaTags,
        'nsfwFlag': item.nsfwFlag,
      },
      'type': entry.type,
      'section': entry.section,
      // ISO-8601 UTC，跨设备/恢复工具可读。
      'time': entry.time.toUtc().toIso8601String(),
      'bgmAssoc': entry.bgmAssoc,
    };
  }

  /// [my新增 20261206] JSON → 条目（[entryToJson] 的逆操作）。缺字段按
  /// Hive 读取默认值兜底（旧备份兼容）。
  static CollectedBangumi? entryFromJson(Map<String, dynamic> json) {
    try {
      final rawItem = json['bangumiItem'];
      if (rawItem is! Map) return null;
      final item = Map<String, dynamic>.from(rawItem);
      final timeRaw = json['time'];
      final time = timeRaw is String
          ? DateTime.parse(timeRaw).toLocal()
          : DateTime.now();
      return CollectedBangumi(
        BangumiItem(
          id: (item['id'] as num?)?.toInt() ?? 0,
          type: (item['type'] as num?)?.toInt() ?? 2,
          name: item['name']?.toString() ?? '',
          nameCn: item['nameCn']?.toString() ?? '',
          summary: item['summary']?.toString() ?? '',
          airDate: item['airDate']?.toString() ?? '',
          airWeekday: (item['airWeekday'] as num?)?.toInt() ?? 0,
          rank: (item['rank'] as num?)?.toInt() ?? 0,
          images: item['images'] is Map
              ? Map<String, String>.from(
                  (item['images'] as Map).map(
                    (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
                  ),
                )
              : const {},
          tags: item['tags'] is List
              ? [
                  for (final rawTag in item['tags'] as List)
                    if (rawTag is Map)
                      BangumiTag(
                        name: rawTag['name']?.toString() ?? '',
                        count: (rawTag['count'] as num?)?.toInt() ?? 0,
                        totalCount:
                            (rawTag['totalCount'] as num?)?.toInt() ?? 0,
                      ),
                ]
              : const <BangumiTag>[],
          alias: item['alias'] is List
              ? List<String>.from(
                  (item['alias'] as List).map((e) => e?.toString() ?? ''),
                )
              : const <String>[],
          ratingScore: (item['ratingScore'] as num?)?.toDouble() ?? 0.0,
          votes: (item['votes'] as num?)?.toInt() ?? 0,
          votesCount: item['votesCount'] is List
              ? List<int>.from(
                  (item['votesCount'] as List).map(
                    (e) => (e as num?)?.toInt() ?? 0,
                  ),
                )
              : const <int>[],
          info: item['info']?.toString() ?? '',
          metaTags: item['metaTags'] is List
              ? List<String>.from(
                  (item['metaTags'] as List).map((e) => e?.toString() ?? ''),
                )
              : const <String>[],
        ),
        time,
        (json['type'] as num?)?.toInt() ?? 1,
        section: (json['section'] as num?)?.toInt() ?? 0,
        bgmAssoc: json['bgmAssoc'] is Map
            ? Map<String, dynamic>.from(
                (json['bgmAssoc'] as Map).map(
                  (k, v) => MapEntry(k.toString(), v),
                ),
              )
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  // ---- b. 写本机备份文件 ----

  /// [my新增 20261206] 写本机备份：`<目录>/<yyyyMMdd-HHmmss>.json`（时间用
  /// UTC，文件名时间串同时用于远端命名）。返回文件与时间戳串。
  static Future<CollectTombstoneBackupResult> writeLocal({
    required List<CollectedBangumi> entries,
    required Directory directory,
    DateTime? now,
  }) async {
    final moment = (now ?? DateTime.now()).toUtc();
    final stamp =
        '${moment.year.toString().padLeft(4, '0')}'
        '${moment.month.toString().padLeft(2, '0')}'
        '${moment.day.toString().padLeft(2, '0')}'
        '-${moment.hour.toString().padLeft(2, '0')}'
        '${moment.minute.toString().padLeft(2, '0')}'
        '${moment.second.toString().padLeft(2, '0')}';
    await directory.create(recursive: true);
    final file = File('${directory.path}${Platform.pathSeparator}$stamp.json');
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({
        'kind': backupKind,
        'version': 1,
        'createdAt': moment.toIso8601String(),
        'count': entries.length,
        'entries': [for (final entry in entries) entryToJson(entry)],
      }),
      flush: true,
    );
    await temp.rename(file.path);
    return CollectTombstoneBackupResult(file: file, stamp: stamp);
  }

  // ---- c. 过期筛选 ----

  /// [my新增 20261206] 纯函数：从同步流程已有的 readDir('/kazumiSync')
  /// 结果里筛出"不是目录、名字以 removedCollectibles. 开头、修改时间早于
  /// 保留期（30 天）前"的文件名。mTime 缺失的条目一律不选（无法判定）。
  static List<String> expiredRemoteNames(
    List<webdav.File> files,
    DateTime now,
  ) {
    final cutoff = now.subtract(remoteRetention);
    return [
      for (final file in files)
        if (file.isDir != true &&
            (file.name ?? '').startsWith(remoteNamePrefix))
          if (file.mTime != null && file.mTime!.isBefore(cutoff)) file.name!,
    ];
  }

  CollectTombstoneBackup._();
}

/// [my新增 20261206] writeLocal 的返回：本机备份文件 + 用于远端命名的
/// 时间戳串（与文件名一致）。
class CollectTombstoneBackupResult {
  const CollectTombstoneBackupResult({required this.file, required this.stamp});

  final File file;
  final String stamp;
}
