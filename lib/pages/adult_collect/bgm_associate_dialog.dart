// [my重构] bgm 关联弹窗 — 从 adult_collect_page 分出独立 StatefulWidget:
// 自动匹配并同步 / 按映射合并入口 / 已关联管理入口 / 账号与登录跳转;
// 页面只留触发按钮与页面级方法 (合并与关闭刷新走回调注入)。
// [my拆分 20261206] 账号密码与 cookie 获取/更新抽到独立页
// `BgmWebLoginPage`（追番同步设置页也有入口），这里只留跳转。
import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';

import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/pages/adult_collect/bgm_association_page.dart';
import 'package:kazumi/pages/adult_collect/bgm_candidate_picker.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/pages/settings/sync/bgm_web_login_page.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/skip/skip_time_service.dart';
import 'package:kazumi/services/storage/storage.dart';

class BgmAssociateDialog extends StatefulWidget {
  const BgmAssociateDialog({
    super.key,
    required this.onMerge,
    required this.onClosed,
  });

  /// 「按映射合并同作品 / 去角标」— 页面级方法 (需刷页面列表), 回调注入
  final Future<void> Function() onMerge;

  /// 「关闭」— 刷列表 + 关弹窗 + 刷页面, 回调注入
  final VoidCallback onClosed;

  @override
  State<BgmAssociateDialog> createState() => _BgmAssociateDialogState();
}

class _BgmAssociateDialogState extends State<BgmAssociateDialog> {
  final CollectController _collectController = inject<CollectController>();
  String _bgmMatchProgress = '';

  // [my新增 B1] 匹配阈值 (滑条选择即写盘; 初始读存储, 非法值已回退默认)
  late double _matchThreshold = BgmWebService.readBgmMatchThreshold();

  // [my重构] 进度文案集中定义 — 自动/手动各 pass 共用的固定段
  static const _msgMatching = '匹配并同步中…';

  void _setProgress(String msg) => setState(() => _bgmMatchProgress = msg);

  /// Exception 前缀剥离 — 服务层异常信息已自带 "bgm …" 语境, 屏显不叠前缀
  String _exText(Object e) =>
      e.toString().replaceFirst(RegExp(r'^\s*Exception:\s*'), '');

  @override
  Widget build(BuildContext context) {
    final map = BgmWebService.loadMap();
    final unmapped = _collectController.collectibles
        .where(
          (c) =>
              c.section == 1 && !map.containsKey(c.bangumiItem.id.toString()),
        )
        .toList();
    return AlertDialog(
      title: const Text('bgm 关联 (里番)'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // [my拆分 20261206] 账号 / cookie 已抽到独立页：这里只留跳转
            // （单一数据源，避免两处各一份输入框）。
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.account_circle_outlined, size: 16),
                label: const Text('bgm 账号与登录 (cookie)'),
                onPressed: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const BgmWebLoginPage()),
                  );
                  if (context.mounted) setState(() {});
                },
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              '里番关联：把里番区里的直连收藏匹配到 bgm 作品。',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 8),
            // [my新增 B1] 匹配阈值滑条 (0.50–0.95, 步长 0.05, 选择即写盘;
            // 歧义双候选分差 < 0.08 仍进手动确认队列)
            Row(
              children: [
                const Text('匹配阈值', style: TextStyle(fontSize: 12)),
                Expanded(
                  child: Slider(
                    value: _matchThreshold,
                    min: BgmWebService.bgmMatchThresholdMin,
                    max: BgmWebService.bgmMatchThresholdMax,
                    divisions: 9,
                    label: _matchThreshold.toStringAsFixed(2),
                    onChanged: (v) {
                      setState(() => _matchThreshold = v);
                      // 选择即写盘 (Hive put 轻量; 阈值属每设备策略)
                      GStorage.putSetting(SettingsKeys.bgmMatchThreshold, v);
                    },
                  ),
                ),
                Text(
                  _matchThreshold.toStringAsFixed(2),
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                ElevatedButton(
                  onPressed: unmapped.isEmpty
                      ? null
                      : () => _runAutoMatchAndSync(unmapped),
                  child: Text(
                    unmapped.isEmpty
                        ? '无未关联条目'
                        : '自动匹配并同步 (${unmapped.length} 条)',
                  ),
                ),
                ElevatedButton(
                  onPressed: widget.onMerge,
                  child: const Text('按映射合并同作品 / 去角标'),
                ),
              ],
            ),
            if (_bgmMatchProgress.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _bgmMatchProgress,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            // [my重构] 已关联管理从弹窗内嵌列表分出单页 (列表拥挤,
            // 管理场景需要搜索/对照/批量操作空间)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.list_alt, size: 16),
                label: Text('已关联管理 (${map.length} 条)'),
                onPressed: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const BgmAssociationPage(),
                    ),
                  );
                  if (context.mounted) setState(() {});
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: widget.onClosed, child: const Text('关闭')),
      ],
    );
  }

  /// [my重构] 自动匹配并同步 — 原巨型 onPressed 闭包拆成自动 pass
  /// (_autoMatchPass) + 手动确认 pass (_manualConfirmPass), 此方法只做
  /// 编排与进度文案切换。
  Future<void> _runAutoMatchAndSync(List<CollectedBangumi> unmapped) async {
    _setProgress(_msgMatching);
    // [my修复] 匹配前先 ensureCookie (自动登录接线): 此前裸调
    // search, 新会话逐条静默失败
    try {
      await BgmWebService.ensureCookie();
    } catch (e) {
      _setProgress('cookie 线不可用: ${_exText(e)}');
      return;
    }
    final token = GStorage.getSetting<String>(SettingsKeys.bangumiAccessToken);
    final (done, synced, manual) = await _autoMatchPass(unmapped, token);
    // [my新增] 手动确认阶段: 自动没把握的逐条弹"当前名字 + 候选"
    // 让用户挑 (可跳过)
    if (manual.isNotEmpty) {
      _setProgress('自动完成, 待手动确认 ${manual.length} 条…');
    }
    final (manualDone, syncedAll) = await _manualConfirmPass(
      manual,
      token,
      synced,
    );
    // [my重构] 原此处连发两条完成文案 (第一条立即被覆盖, 死文案), 收敛为一条
    _setProgress('完成: 新关联 $done 条, 同步 bgm $syncedAll 条');
  }

  /// [my重构] 自动 pass: 逐条搜索 (条目间 1.5s 限速) → 三路相似度取最大
  /// ≥ 阈值 (可配, 默认 0.6, 原 0.5 硬编码) 且无歧义 (双候选分差 < 0.08
  /// 转手动) → 认证详情 → 关联入库 + POST 同步; 低分/无候选/歧义/详情
  /// 失败 → 手动确认队列。返回 (自动关联数, 已同步数, 待手动确认队列)。
  Future<(int, int, List<(CollectedBangumi, List<BgmWebSubject>)>)>
  _autoMatchPass(List<CollectedBangumi> unmapped, String token) async {
    var done = 0;
    var synced = 0;
    // [my新增] 自动匹配失败条目 → 手动确认队列
    final manual = <(CollectedBangumi, List<BgmWebSubject>)>[];
    // [my新增 B1] 阈值每轮读一次 (对话框滑条即时生效)
    final threshold = BgmWebService.readBgmMatchThreshold();
    var idx = 0;
    for (final c in unmapped) {
      idx++;
      final key = c.bangumiItem.id.toString();
      final title = c.bangumiItem.nameCn.isNotEmpty
          ? c.bangumiItem.nameCn
          : c.bangumiItem.name;
      // [my新增] 条目间限速间隔 — bgm 网页搜索连发会触发限流
      // (首轮实测第 2 条起全失败)
      if (idx > 1) {
        await Future<void>.delayed(const Duration(milliseconds: 1500));
      }
      try {
        final cands = await BgmWebService.search(title);
        KazumiLogger().i(
          'BgmMatch #$idx: "$title" -> ${cands.length} candidates',
        );
        // [my新增 B1] 打分与裁决收口纯函数 (阈值含等号 + 歧义边距)
        final cleanTitle = BgmWebService.cleanSearchTitle(title);
        final scores = <double>[
          for (final cand in cands)
            BgmWebService.bgmMatchScore(
              title: title,
              nameCn: c.bangumiItem.nameCn,
              cleanTitle: cleanTitle,
              candidateName: cand.name,
              similarity: SkipTimeService.similarity,
            ),
        ];
        final decision = BgmWebService.decideBgmMatch(
          candidates: cands,
          scores: scores,
          threshold: threshold,
        );
        final best = decision.best;
        KazumiLogger().i(
          'BgmMatch #$idx: best=${best?.id} score=${decision.bestScore.toStringAsFixed(2)}'
          ' threshold=$threshold ambiguous=${decision.ambiguous}',
        );
        if (decision.auto && best != null) {
          // [my修复] 认证直取: nsfw 条目未认证一律 404,
          // 非认证通道永远关联不上
          final info = await BangumiApi.getBangumiInfoByIDAuth(best.id);
          if (info != null) {
            // [my新增·问题3] srcTitle = 匹配时用的本地条目名 (映射关联
            // 时刻的源侧名字), 方案 A 按名回源检索的前置数据
            BgmWebService.associateFromInfo(
              key,
              best.id,
              info,
              srcTitle: title,
            );
            done++;
            // [my新增] 同步收藏状态到 bgm 账号 (存量收藏批量补
            // 上传; type=0 跳过)
            if (await _syncTypeToBgm(best.id, c.type, token)) {
              synced++;
            }
          } else {
            KazumiLogger().w('BgmMatch #$idx: 认证详情获取失败 id=${best.id}');
            manual.add((c, cands));
          }
        } else {
          // [my新增] 低分/无候选/歧义 → 手动确认队列
          if (decision.ambiguous) {
            KazumiLogger().i(
              'BgmMatch #$idx: 分差 < ${BgmWebService.bgmMatchAmbiguityMargin} → 手动确认',
            );
          }
          manual.add((c, cands));
        }
      } catch (e) {
        KazumiLogger().w('BgmMatch #$idx: entry failed "$title"', error: e);
      }
      _setProgress(
        '$_msgMatching 关联$done/同步$synced / 共${unmapped.length} (${c.bangumiItem.nameCn})',
      );
    }
    return (done, synced, manual);
  }

  /// [my重构] 手动确认 pass: 自动没把握的逐条弹候选 (可跳过/可手输 ID),
  /// 原地关联不建孤儿。返回 (手动关联数, 累计同步数)。
  Future<(int, int)> _manualConfirmPass(
    List<(CollectedBangumi, List<BgmWebSubject>)> manual,
    String token,
    int synced,
  ) async {
    var manualDone = 0;
    for (final (c, cands0) in manual) {
      final title = c.bangumiItem.nameCn.isNotEmpty
          ? c.bangumiItem.nameCn
          : c.bangumiItem.name;
      var cands = cands0;
      try {
        if (cands.isEmpty) {
          cands = await BgmWebService.search(title);
        }
      } catch (_) {}
      if (cands.isEmpty) continue;
      final picked = await showBgmCandidateDialog(context, title, cands);
      if (picked == null) continue;
      try {
        final info = await BangumiApi.getBangumiInfoByIDAuth(picked);
        if (info == null) continue;
        // [my新增·问题3] srcTitle 同自动 pass = 本地条目名 (源侧名字)
        BgmWebService.associateFromInfo(
          c.bangumiItem.id.toString(),
          picked,
          info,
          srcTitle: title,
        );
        manualDone++;
        if (await _syncTypeToBgm(picked, c.type, token)) {
          synced++;
        }
        _setProgress('手动确认中… $manualDone/${manual.length}');
      } catch (_) {}
    }
    return (manualDone, synced);
  }

  /// [my重构] 收藏状态 POST 同步收口 — 自动/手动两 pass 重复的
  /// "token 预检 + updateBangumiByType + 成功计数" (日志两 pass 统一)。
  Future<bool> _syncTypeToBgm(int bgmId, int type, String token) async {
    if (type == 0 || token.trim().isEmpty) return false;
    try {
      final ok = await BangumiApi.updateBangumiByType(bgmId, type);
      KazumiLogger().i('BgmMatch: POST id=$bgmId type=$type ok=$ok');
      return ok;
    } catch (_) {
      return false;
    }
  }
}
