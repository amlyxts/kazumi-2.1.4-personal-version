import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/bean/settings/settings_detail_scaffold.dart';
import 'package:kazumi/bean/widget/state_presentation.dart';
import 'package:kazumi/bean/widget/tonal_card.dart';
import 'package:kazumi/pages/adult_collect/bgm_login_webview_page.dart';
import 'package:kazumi/pages/settings/sync/sync_settings_widgets.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';

/// [my新增 20261206] bgm 网页登录与 cookie 管理（独立页）。
///
/// 原先"账号 / 密码 / 手动贴 cookie / 浏览器登录自动取"整块埋在
/// "bgm 关联 (里番)" 弹窗里；但这两项是**全局凭据**——里番网页搜索、
/// 追番"删除本地和 Bangumi"、源站搜索的网页抓取都依赖同一份登录状态，
/// 和"里番关联"这件事本身无关。抽成独立页后：
/// - 追番板块从 设置 → 同步设置 → 追番同步 进入；
/// - 里番关联弹窗只保留一个跳转入口（单一数据源，不再两处各一份输入框）。
class BgmWebLoginPage extends StatefulWidget {
  const BgmWebLoginPage({super.key});

  @override
  State<BgmWebLoginPage> createState() => _BgmWebLoginPageState();
}

class _BgmWebLoginPageState extends State<BgmWebLoginPage> {
  final TextEditingController _emailController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _cookieController = TextEditingController();

  bool _busy = false;
  bool _failed = false;
  bool _passwordVisible = false;
  String _message = '';

  @override
  void initState() {
    super.initState();
    _emailController.text = GStorage.getSetting(
      SettingsKeys.bgmAccountEmail,
    ).trim();
    _passwordController.text = GStorage.getSetting(
      SettingsKeys.bgmAccountPassword,
    ).trim();
    _cookieController.text = GStorage.getSetting(
      SettingsKeys.bgmWebCookie,
    ).trim();
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    _cookieController.dispose();
    super.dispose();
  }

  void _setMessage(String message, {bool failed = false}) {
    if (!mounted) return;
    setState(() {
      _message = message;
      _failed = failed;
    });
  }

  /// Exception 前缀剥离 — 服务层异常信息已自带 "bgm …" 语境。
  String _exText(Object e) =>
      e.toString().replaceFirst(RegExp(r'^\s*Exception:\s*'), '');

  /// 保存账号：落设置后即时验证登录（自动登录通道，尽力而为）。
  Future<void> _saveAccount() async {
    if (_busy) return;
    setState(() => _busy = true);
    await GStorage.putSetting(
      SettingsKeys.bgmAccountEmail,
      _emailController.text.trim(),
    );
    await GStorage.putSetting(
      SettingsKeys.bgmAccountPassword,
      _passwordController.text.trim(),
    );
    _setMessage('正在登录 bgm…');
    try {
      await BgmWebService.ensureCookie();
      _setMessage('bgm 登录成功，cookie 已就绪');
    } catch (e) {
      _setMessage(_exText(e), failed: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 保存手动粘贴的 cookie。
  Future<void> _saveCookie() async {
    final cookie = _cookieController.text.trim();
    if (cookie.isEmpty) {
      KazumiDialog.showToast(message: '请先粘贴 cookie');
      return;
    }
    await GStorage.putSetting(SettingsKeys.bgmWebCookie, cookie);
    BgmWebService.resetCookieOverride();
    _setMessage('cookie 已保存，网页搜索与删除收藏立即可用');
  }

  /// 内嵌浏览器登录：成功后回填 cookie 输入框。
  Future<void> _loginViaWebview() async {
    if (_busy) return;
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const BgmLoginWebviewPage()),
    );
    if (ok == true && mounted) {
      _cookieController.text = GStorage.getSetting(
        SettingsKeys.bgmWebCookie,
      ).trim();
      _setMessage('登录成功，cookie 已更新');
    }
  }

  @override
  Widget build(BuildContext context) {
    final savedCookie = GStorage.getSetting(SettingsKeys.bgmWebCookie).trim();
    final hasAuth = BgmWebService.chiiAuthValue(savedCookie) != null;
    final theme = Theme.of(context);
    final hintStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return SettingsDetailScaffold(
      // [my修复 20261206] 本页以 MaterialPageRoute 命令式推入，显式给
      // BackButton（默认走 Navigator.maybePop），不依赖 SysAppBar 的
      // Modular 路由回退。
      leading: const BackButton(),
      title: const Text('bgm 网页登录'),
      body: SyncPageBody(
        maxWidth: 720,
        children: [
          const SyncPageIntro(
            icon: Icons.account_circle_outlined,
            title: 'bgm.tv 登录',
            description:
                '里番网页搜索、追番“删除本地和 Bangumi”、源站搜索的网页抓取'
                '都使用这里的登录状态。凭据只保存在本机。',
          ),
          TonalCard(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('账号（自动登录，密码仅存本地）'),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _emailController,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: '邮箱',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _passwordController,
                    enabled: !_busy,
                    obscureText: !_passwordVisible,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: '密码',
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        tooltip: _passwordVisible ? '隐藏密码' : '显示密码',
                        onPressed: () => setState(
                          () => _passwordVisible = !_passwordVisible,
                        ),
                        icon: Icon(
                          _passwordVisible
                              ? Icons.visibility_off_rounded
                              : Icons.visibility_rounded,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerRight,
                    child: StateActionButton.tonal(
                      onPressed: _busy ? null : _saveAccount,
                      text: _busy ? '请稍候…' : '保存账号并验证',
                      icon: Icons.login_rounded,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    Platform.isWindows
                        ? 'Windows 上优先使用下方“浏览器登录自动取”；账号自动登录为尽力而为。'
                        : '账号自动登录用于网页搜索通道；失败时可用下方浏览器登录。',
                    style: hintStyle,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          TonalCard(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('登录 cookie'),
                  const SizedBox(height: 6),
                  Text(
                    hasAuth
                        ? '已保存登录 cookie（${savedCookie.length} 字符，含 chii_auth）'
                        : '未保存登录 cookie',
                    style: hintStyle,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _cookieController,
                    enabled: !_busy,
                    style: const TextStyle(fontSize: 12),
                    maxLines: 4,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText:
                          '可直接粘贴：浏览器登录 bgm.tv 后 F12 → 网络 → '
                          '任一请求 → 请求标头 → 复制 Cookie: 整段值',
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      StateActionButton.tonal(
                        onPressed: _busy ? null : _saveCookie,
                        text: '保存 cookie',
                        icon: Icons.save_rounded,
                      ),
                      if (Platform.isWindows ||
                          Platform.isIOS ||
                          Platform.isAndroid)
                        StateActionButton.tonal(
                          onPressed: _busy ? null : _loginViaWebview,
                          text: '浏览器登录自动取',
                          icon: Icons.open_in_browser_rounded,
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '浏览器登录会在应用内打开 bgm.tv 登录页，登录成功后自动提取 '
                    'cookie（含 httpOnly 的 chii_auth）并返回。',
                    style: hintStyle,
                  ),
                ],
              ),
            ),
          ),
          if (_message.isNotEmpty) ...[
            const SizedBox(height: 16),
            SyncFeedback(message: _message, error: _failed, busy: _busy),
          ],
        ],
      ),
    );
  }
}
