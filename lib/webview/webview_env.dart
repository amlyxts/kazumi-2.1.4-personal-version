import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/network/proxy_utils.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:webview_windows/webview_windows.dart';

/// [my新增] WebView2 全局环境集中初始化 — WebView2 环境为进程级单次
/// 初始化 ("Subsequent calls are silently ignored"), 代理参数取决于
/// 谁先初始化: 此前视频解析/验证码/bgm 取页三处各自带参或裸初始化竞速,
/// bgm 取页裸初始化时 WebView2 跟随系统代理——系统代理关 (Clash 开关
/// 切换实测) 则 bgm.tv 直连死 → 网页搜索超时。统一: 按应用代理设置
/// 派生 Chromium 参数, 任一 webview 首次使用前调用本方法。
class WebViewEnv {
  WebViewEnv._();

  static bool _prepared = false;

  /// 源站域名绕过: 这些站直连可达且经代理出口反而失败 (dm84.tv 实测),
  /// 让 WebView 对源站直连。bgm.tv 不在名单内 → 照常走代理。
  static const String _sourceBypass =
      '*.2kdm.com;*.dmbus.cc;*.dm84.tv;*.7sefun.top;*.moonci.com;*.lmm85.com;*.xifanacg.com;*.hhplayer.com;*.agedm.io;*.akianime.cc;*.baimaodm.com;*.cycani.org;*.ezdmw.org;*.gugu3.com;*.mgnacg.com;*.sorani.net;*.sbdl.cc;*.xfdm.pro;*.dcc3.com;*.omofun.in;*.skr2.cc';

  /// 幂等: 首次调用按应用代理设置初始化全局环境, 后续调用 no-op。
  static Future<void> prepare() async {
    if (_prepared) return;
    _prepared = true;
    try {
      final bool proxyEnable = GStorage.getSetting(SettingsKeys.proxyEnable);
      if (!proxyEnable) {
        // 应用代理关闭时显式禁用 WebView2 的系统代理解析: 与 dio 直连
        // 行为一致 (dm84.tv 实测: 直连 0.5s / 经 Clash 必挂)
        await WebviewController.initializeEnvironment(
          additionalArguments: '--no-proxy-server',
        );
        KazumiLogger().i('WebViewEnv: 已禁用系统代理解析 (直连模式)');
        return;
      }
      final String proxyUrl = GStorage.getSetting(SettingsKeys.proxyUrl);
      final formattedProxy = ProxyUtils.getFormattedProxyUrl(proxyUrl);
      if (formattedProxy == null) {
        // 代理地址异常: 回退系统代理行为 (与旧行为一致), 由调用方超时
        // 报错引导用户检查代理
        KazumiLogger().w('WebViewEnv: 代理地址格式异常, 环境回退系统代理');
        return;
      }
      await WebviewController.initializeEnvironment(
        additionalArguments:
            '--proxy-server=$formattedProxy --proxy-bypass-list=$_sourceBypass',
      );
      KazumiLogger().i(
          'WebViewEnv: 代理参数就绪 $formattedProxy (源站域已绕过)');
    } catch (e) {
      KazumiLogger().e('WebViewEnv: 环境初始化失败 $e');
    }
  }
}
