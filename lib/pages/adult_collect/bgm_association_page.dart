import 'dart:math' show min;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';

/// [my新增] bgm 已关联管理页 — 从 ✨ 弹窗分出 (原内嵌 200px 列表拥挤):
/// 搜索过滤 / 封面缩略 / 本地条目对照 / 修改映射 / 解除关联 / 打开 bgm 条目页。
class BgmAssociationPage extends StatefulWidget {
  const BgmAssociationPage({super.key});

  @override
  State<BgmAssociationPage> createState() => _BgmAssociationPageState();
}

class _BgmAssociationPageState extends State<BgmAssociationPage>
    with KazumiDialogOwner {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<(String, Map<String, dynamic>, String, String?)> _rows() {
    final map = BgmWebService.loadMap();
    final localById = {
      for (final c in GStorage.collectibles.values)
        c.bangumiItem.id.toString(): c,
    };
    final out =
        <(String, Map<String, dynamic>, String, String?)>[];
    map.forEach((key, v) {
      final local = localById[key];
      // [my重构] 字段读取走共享 mapName (各处映射解析收口)
      final bgmName = BgmWebService.mapName(v, fallback: '?');
      final localName = local == null
          ? null
          : (local.bangumiItem.nameCn.isNotEmpty
              ? local.bangumiItem.nameCn
              : local.bangumiItem.name);
      final q = _query.trim().toLowerCase();
      if (q.isNotEmpty &&
          !bgmName.toLowerCase().contains(q) &&
          !(localName?.toLowerCase().contains(q) ?? false) &&
          !(v['bgmId'].toString().contains(q))) {
        return;
      }
      out.add((key, v, bgmName, localName));
    });
    out.sort((a, b) => a.$3.compareTo(b.$3));
    return out;
  }

  Future<void> _unlink(String key) async {
    final confirmed = await KazumiDialog.show<bool>(
      builder: (context) => AlertDialog(
        title: const Text('解除关联', style: TextStyle(fontSize: 16)),
        content: const Text('解除后该条目的改分类/删除不再同步 bgm。确定？'),
        actions: [
          TextButton(
            onPressed: KazumiDialog.dismiss,
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('解除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    BgmWebService.removeAssociation(key);
    if (mounted) setState(() {});
  }

  /// [my新增] 修改映射 — 直接改绑到新 bgm ID (认证详情取元数据回填),
  /// 免"解除关联 → 重跑自动匹配"的绕路。仅改本地映射 (封面/显示名/
  /// 同步寻址), 不动 bgm 网站收藏; 之后该条目改分类/取消会 POST 到新 ID。
  Future<void> _relink(String key, Map<String, dynamic> v) async {
    final currentId = BgmWebService.mapBgmId(v) ?? 0;
    final controller = TextEditingController(
        text: currentId > 0 ? '$currentId' : '');
    final newId = await KazumiDialog.show<int>(
      builder: (context) => AlertDialog(
        title: const Text('修改映射', style: TextStyle(fontSize: 16)),
        content: SizedBox(
          width: min(420, MediaQuery.sizeOf(context).width - 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('当前映射: bgm $currentId',
                  style: const TextStyle(fontSize: 13)),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                keyboardType: TextInputType.number,
                style: const TextStyle(fontSize: 13),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '输入新的 bgm 条目 ID (纯数字)',
                  helperText:
                      '条目页网址 bgm.tv/subject/{ID} 里的数字；仅改本地映射，不改动 bgm 网站收藏',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: KazumiDialog.dismiss,
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final id = int.tryParse(controller.text.trim());
              if (id == null || id <= 0) {
                KazumiDialog.showToast(message: '请输入有效的 bgm ID');
                return;
              }
              Navigator.of(context).pop(id);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (newId == null || newId == currentId) return;
    await dialogs.run((task) async {
      final info = await task.loading(
        message: '正在获取 bgm 条目信息…',
        action: () => BangumiApi.getBangumiInfoByIDAuth(newId),
      );
      if (!mounted) return;
      if (info == null) {
        KazumiDialog.showToast(message: 'bgm 条目获取失败 (ID 不存在或网络异常)');
        return;
      }
      BgmWebService.associateFromInfo(key, newId, info,
          srcTitle: (v['srcTitle'] as String?) ?? '');
      KazumiDialog.showToast(message: '已改绑到 bgm $newId');
      setState(() {});
    }, onError: (error, stackTrace) {
      KazumiLogger().w('BgmAssociation: relink failed id=$newId',
          error: error);
      KazumiDialog.showToast(message: '修改映射失败，请稍后重试');
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows();
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text('bgm 已关联 (${rows.length} 条)',
            style: const TextStyle(fontSize: 16)),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: TextField(
              controller: _searchController,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 18),
                hintText: '搜名称 / bgm ID',
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close, size: 16),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text('暂无关联',
                        style: TextStyle(
                            fontSize: 13,
                            color: theme.colorScheme.onSurfaceVariant)))
                : ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (context, index) {
                      final (key, v, bgmName, localName) = rows[index];
                      final bgmId = BgmWebService.mapBgmId(v) ?? 0;
                      final score = v['score'];
                      final cover = (v['coverUrl'] as String?) ?? '';
                      return ListTile(
                        dense: true,
                        leading: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 40,
                            height: 56,
                            child: cover.isEmpty
                                ? const ColoredBox(
                                    color: Colors.black12,
                                    child: SizedBox.shrink())
                                : CachedNetworkImage(
                                    imageUrl: cover,
                                    fit: BoxFit.cover,
                                    errorWidget: (_, __, ___) =>
                                        const ColoredBox(
                                            color: Colors.black12,
                                            child: SizedBox.shrink()),
                                  ),
                          ),
                        ),
                        title: Text(bgmName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13)),
                        subtitle: Text(
                          'bgm $bgmId · 评分 $score'
                          '${localName == null ? ' · 本地条目不存在' : ' · $localName'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: const Icon(Icons.open_in_new, size: 18),
                              tooltip: '打开 bgm 条目页',
                              onPressed: bgmId <= 0
                                  ? null
                                  : () => launchUrl(
                                        Uri.parse(
                                            'https://bgm.tv/subject/$bgmId'),
                                        mode: LaunchMode.externalApplication,
                                      ),
                            ),
                            // [my新增] 直接改绑新 bgm ID (免解除→重跑匹配)
                            IconButton(
                              icon: const Icon(Icons.edit_rounded, size: 18),
                              tooltip: '修改映射',
                              onPressed: () => _relink(key, v),
                            ),
                            IconButton(
                              icon: const Icon(Icons.link_off, size: 18),
                              tooltip: '解除关联',
                              onPressed: () => _unlink(key),
                            ),
                          ],
                        ),
                        onTap: bgmId <= 0
                            ? null
                            : () => launchUrl(
                                  Uri.parse('https://bgm.tv/subject/$bgmId'),
                                  mode: LaunchMode.externalApplication,
                                ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
