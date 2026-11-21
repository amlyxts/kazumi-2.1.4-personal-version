// [my重构] bgm 关联弹窗 — 从 adult_collect_page 分出独立 StatefulWidget:
// 账号配置 / 自动匹配并同步 / 按映射合并入口 / 已关联管理入口 / cookie 区
// 整块内聚于此; 页面只留触发按钮与页面级方法 (合并与关闭刷新走回调注入)。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/pages/adult_collect/bgm_association_page.dart';
import 'package:kazumi/pages/adult_collect/bgm_candidate_picker.dart';
import 'package:kazumi/pages/adult_collect/bgm_login_webview_page.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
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
  final TextEditingController _bgmEmailController = TextEditingController();
  final TextEditingController _bgmPasswordController = TextEditingController();
  // [my新增] 手动 cookie 粘贴
  final TextEditingController _bgmCookieController = TextEditingController();
  String _bgmMatchProgress = '';

  // [my重构] 进度文案集中定义 — 登录/自动/手动各 pass 共用的固定段
  static const _msgLoggingIn = '正在登录 bgm…';
  static const _msgLoginOk = 'bgm 登录成功, cookie 已就绪';
  static const _msgMatching = '匹配并同步中…';

  @override
  void initState() {
    super.initState();
    _bgmEmailController.text =
        GStorage.getSetting(SettingsKeys.bgmAccountEmail).trim();
    _bgmPasswordController.text =
        GStorage.getSetting(SettingsKeys.bgmAccountPassword).trim();
    _bgmCookieController.text =
        GStorage.getSetting(SettingsKeys.bgmWebCookie).trim();
  }

  @override
  void dispose() {
    _bgmEmailController.dispose();
    _bgmPasswordController.dispose();
    _bgmCookieController.dispose();
    super.dispose();
  }

  void _setProgress(String msg) => setState(() => _bgmMatchProgress = msg);

  /// Exception 前缀剥离 — 服务层异常信息已自带 "bgm …" 语境, 屏显不叠前缀
  String _exText(Object e) =>
      e.toString().replaceFirst(RegExp(r'^\s*Exception:\s*'), '');

  @override
  Widget build(BuildContext context) {
    final map = BgmWebService.loadMap();
    final hasAccount = _bgmEmailController.text.trim().isNotEmpty &&
        _bgmPasswordController.text.trim().isNotEmpty;
    final unmapped = _collectController.collectibles
        .where((c) =>
            c.section == 1 &&
            !map.containsKey(c.bangumiItem.id.toString()))
        .toList();
    return AlertDialog(
      title: const Text('bgm 关联 (里番)'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('bgm.tv 账号 (自动登录, 密码仅存本地):',
                style: TextStyle(fontSize: 12)),
            TextField(
              controller: _bgmEmailController,
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(hintText: '邮箱'),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _bgmPasswordController,
              obscureText: true,
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(hintText: '密码'),
            ),
            const SizedBox(height: 8),
            Row(children: [
              ElevatedButton(
                onPressed: _saveAccount,
                child: const Text('保存账号'),
              ),
              const SizedBox(width: 10),
              ElevatedButton(
                // [my修改] Windows 无需账号 (搜索走 WebView 共享会话)
                onPressed: (Platform.isWindows || hasAccount)
                    ? () => _runAutoMatchAndSync(unmapped)
                    : null,
                child: Text(unmapped.isEmpty
                    ? '无未关联条目'
                    : '自动匹配并同步 (${unmapped.length} 条)'),
              ),
            ]),
            if (_bgmMatchProgress.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_bgmMatchProgress,
                    style: const TextStyle(fontSize: 12)),
              ),
            // [my新增] 手动 cookie 粘贴 — bgm 登录 POST 有指纹级
            // 反爬 (curl/dart 一律"验证码错误", 实机浏览器人工答案
            // 才放行), 自动登录保留为尽力而为; 浏览器 DevTools 复制
            // Cookie 头一次贴入即永久可用 (搜索只读, chii_auth 长效)
            const SizedBox(height: 6),
            // [my新增] 按映射合并/去角标 — 纯本地清理存量旧格式
            ElevatedButton(
              onPressed: widget.onMerge,
              child: const Text('按映射合并同作品 / 去角标'),
            ),
            const Divider(height: 20),
            const Text('手动贴 cookie (推荐, 免登录):',
                style: TextStyle(fontSize: 12)),
            const SizedBox(height: 6),
            TextField(
              controller: _bgmCookieController,
              style: const TextStyle(fontSize: 11),
              maxLines: 3,
              decoration: const InputDecoration(
                  hintText:
                      '浏览器打开 bgm.tv 登录后: F12 → 网络 → 任一请求 → 请求标头 → 复制 Cookie: 整段值'),
            ),
            const SizedBox(height: 6),
            ElevatedButton(
              onPressed: _saveCookie,
              child: const Text('保存 cookie'),
            ),
            const SizedBox(width: 10),
            // [my新增] 内嵌浏览器登录: 真指纹过 bgm 反爬, 登录成功
            // 自动提取 cookie (含 httpOnly chii_auth) 入库
            // [my新增] iOS/Android 移植同款入口 (InAppWebView + CookieManager)
            if (Platform.isWindows || Platform.isIOS || Platform.isAndroid)
              ElevatedButton(
                onPressed: _loginViaWebview,
                child: const Text('浏览器登录自动取'),
              ),
            const Divider(height: 20),
            // [my重构] 已关联管理从弹窗内嵌列表分出单页 (列表拥挤,
            // 管理场景需要搜索/对照/批量操作空间)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.list_alt, size: 16),
                label: Text('已关联管理 (${map.length} 条)'),
                onPressed: () async {
                  await Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const BgmAssociationPage()));
                  if (context.mounted) setState(() {});
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: widget.onClosed,
          child: const Text('关闭'),
        ),
      ],
    );
  }

  /// 保存账号: 落设置后即时验证登录
  Future<void> _saveAccount() async {
    GStorage.putSetting(SettingsKeys.bgmAccountEmail,
        _bgmEmailController.text.trim());
    GStorage.putSetting(SettingsKeys.bgmAccountPassword,
        _bgmPasswordController.text.trim());
    // [my修复] 保存即验证登录 (自动登录闭环接线):
    // 成功 cookie 落库, 失败屏显原因 (密码错/验证码等)
    _setProgress(_msgLoggingIn);
    try {
      await BgmWebService.ensureCookie();
      _setProgress(_msgLoginOk);
    } catch (e) {
      _setProgress(_exText(e));
    }
  }

  /// 保存手动粘贴的 cookie (非 Windows 主路径)
  Future<void> _saveCookie() async {
    final c = _bgmCookieController.text.trim();
    if (c.isEmpty) {
      KazumiDialog.showToast(message: '请先粘贴 cookie');
      return;
    }
    await GStorage.putSetting(SettingsKeys.bgmWebCookie, c);
    BgmWebService.resetCookieOverride();
    KazumiDialog.showToast(message: 'cookie 已保存, 网页搜索立即可用');
  }

  /// 内嵌浏览器登录 (仅 Windows): 成功后回填 cookie 输入框
  Future<void> _loginViaWebview() async {
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const BgmLoginWebviewPage()),
    );
    if (ok == true) {
      setState(() => _bgmCookieController.text =
          GStorage.getSetting(SettingsKeys.bgmWebCookie));
    }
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
    final token =
        GStorage.getSetting<String>(SettingsKeys.bangumiAccessToken);
    final (done, synced, manual) = await _autoMatchPass(unmapped, token);
    // [my新增] 手动确认阶段: 自动没把握的逐条弹"当前名字 + 候选"
    // 让用户挑 (可跳过)
    if (manual.isNotEmpty) {
      _setProgress('自动完成, 待手动确认 ${manual.length} 条…');
    }
    final (manualDone, syncedAll) =
        await _manualConfirmPass(manual, token, synced);
    // [my重构] 原此处连发两条完成文案 (第一条立即被覆盖, 死文案), 收敛为一条
    _setProgress('完成: 新关联 $done 条, 同步 bgm $syncedAll 条');
  }

  /// [my重构] 自动 pass: 逐条搜索 (条目间 1.5s 限速) → 三路相似度取最大
  /// ≥0.5 → 认证详情 → 关联入库 + POST 同步; 低分/无候选/详情失败 →
  /// 手动确认队列。返回 (自动关联数, 已同步数, 待手动确认队列)。
  Future<(int, int, List<(CollectedBangumi, List<BgmWebSubject>)>)>
      _autoMatchPass(List<CollectedBangumi> unmapped, String token) async {
    var done = 0;
    var synced = 0;
    // [my新增] 自动匹配失败条目 → 手动确认队列
    final manual = <(CollectedBangumi, List<BgmWebSubject>)>[];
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
        KazumiLogger()
            .i('BgmMatch #$idx: "$title" -> ${cands.length} candidates');
        BgmWebSubject? best;
        var bestScore = 0.0;
        final cleanTitle = BgmWebService.cleanSearchTitle(title);
        for (final cand in cands) {
          // [my新增] 清洗后标题也参与对比 (尾集数剥除后与系列级
          // 条目名对齐)
          final s1 = SkipTimeService.similarity(title, cand.name);
          final s2 = SkipTimeService.similarity(
              c.bangumiItem.nameCn, cand.name);
          final s3 = SkipTimeService.similarity(cleanTitle, cand.name);
          final sc = [s1, s2, s3].reduce((a, b) => a > b ? a : b);
          if (sc > bestScore) {
            bestScore = sc;
            best = cand;
          }
        }
        KazumiLogger().i(
            'BgmMatch #$idx: best=${best?.id} score=${bestScore.toStringAsFixed(2)}');
        if (best != null && bestScore >= 0.5) {
          // [my修复] 认证直取: nsfw 条目未认证一律 404,
          // 非认证通道永远关联不上
          final info = await BangumiApi.getBangumiInfoByIDAuth(best.id);
          if (info != null) {
            // [my新增·问题3] srcTitle = 匹配时用的本地条目名 (映射关联
            // 时刻的源侧名字), 方案 A 按名回源检索的前置数据
            BgmWebService.associateFromInfo(key, best.id, info,
                srcTitle: title);
            done++;
            // [my新增] 同步收藏状态到 bgm 账号 (存量收藏批量补
            // 上传; type=0 跳过)
            if (await _syncTypeToBgm(best.id, c.type, token)) {
              synced++;
            }
          } else {
            KazumiLogger()
                .w('BgmMatch #$idx: 认证详情获取失败 id=${best.id}');
            manual.add((c, cands));
          }
        } else {
          // [my新增] 低分/无候选 → 手动确认队列
          manual.add((c, cands));
        }
      } catch (e) {
        KazumiLogger().w('BgmMatch #$idx: entry failed "$title"', error: e);
      }
      _setProgress(
          '$_msgMatching 关联$done/同步$synced / 共${unmapped.length} (${c.bangumiItem.nameCn})');
    }
    return (done, synced, manual);
  }

  /// [my重构] 手动确认 pass: 自动没把握的逐条弹候选 (可跳过/可手输 ID),
  /// 原地关联不建孤儿。返回 (手动关联数, 累计同步数)。
  Future<(int, int)> _manualConfirmPass(
      List<(CollectedBangumi, List<BgmWebSubject>)> manual,
      String token,
      int synced) async {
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
            c.bangumiItem.id.toString(), picked, info,
            srcTitle: title);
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
