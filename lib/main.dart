import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:kazumi/app_module.dart';
import 'package:kazumi/app_widget.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/bean/settings/theme_provider.dart';
import 'package:path_provider/path_provider.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/download/download_directory_service.dart';
import 'package:kazumi/services/flaresolverr/flaresolverr_service.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:kazumi/services/network/metered_network_service.dart';
import 'package:kazumi/services/network/ech_http_licenses.dart';
import 'package:kazumi/services/network/proxy_manager.dart';
import 'package:kazumi/services/network/system_proxy_service.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'package:kazumi/pages/error/storage_error_page.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:kazumi/utils/device.dart';
import 'package:kazumi/services/platform/desktop_window_config.dart';
import 'package:kazumi/services/platform/webview_feature_service.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/navigation.dart';
import 'package:kazumi/utils/qa_driver.dart';
import 'package:kazumi/utils/qa_local_driver.dart';

// [my修改] 支持命令行参数 (--qa-play 无头画质测试驱动)
void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // [my修改] 路线②画质测试驱动: --qa-play 无头模式 (规则→搜索→取集→嗅探直链→JSON→退出), 不进主界面
  if (args.contains('--qa-play')) {
    await runQaDriver(args);
    return;
  }
  // [my修改] R1 外挂字幕验证驱动: --qa-local <视频路径> (两阶段实测外挂字幕加载)
  if (args.contains('--qa-local')) {
    await runQaLocalDriver(args);
    return;
  }
  registerEchHttpLicenses();
  MediaKit.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      statusBarColor: Colors.transparent,
    ));
  }

  if (Platform.isAndroid) {
    await WebViewFeatureService.initialize();
  }

  try {
    final hivePath = '${(await getApplicationSupportDirectory()).path}/hive';
    await Hive.initFlutter(hivePath);
    await GStorage.init();
  } catch (e) {
    debugPrint('Storage initialization failed: $e');

    if (isDesktop()) {
      await windowManager.ensureInitialized();
      windowManager.waitUntilReadyToShow(null, () async {
        // window_manager controls desktop visibility to avoid startup flicker.
        await windowManager.show();
        await windowManager.focus();
      });
    }
    runApp(MaterialApp(
        title: '初始化失败',
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [
          Locale.fromSubtags(
              languageCode: 'zh', scriptCode: 'Hans', countryCode: "CN")
        ],
        locale: const Locale.fromSubtags(
            languageCode: 'zh', scriptCode: 'Hans', countryCode: "CN"),
        builder: (context, child) {
          return const StorageErrorPage();
        }));
    return;
  }
  await DownloadDirectoryService().restoreAccess();
  // [my提速] 启动即预热 CF 过盾 cookies (原延迟 5s): fire-and-forget
  // 不阻塞启动; FS 持久会话在此创建。源直连页在预热未完成且无页面
  // 缓存时会等待其完成 (warmupFuture)。
  unawaited(FlareSolverrService.warmupDirectSearch());
  final showWindowButton = DesktopWindowConfig.showWindowButton;
  if (isDesktop()) {
    await windowManager.ensureInitialized();
    final lowResolution = await isLowResolution();
    final windowOptions = WindowOptions(
      size: lowResolution ? const Size(840, 600) : const Size(1280, 860),
      center: true,
      skipTaskbar: false,
      // macOS embeds native buttons in the Flutter view.
      titleBarStyle: (Platform.isMacOS || !showWindowButton)
          ? TitleBarStyle.hidden
          : TitleBarStyle.normal,
      windowButtonVisibility: showWindowButton,
      // [my新增] 测试实例构建带 kInstanceLabel(=[test]) → 窗口标题可区分
      title: 'Kazumi$kInstanceLabel',
    );
    // [my修复] 移植上游 2.4.5 f122ec97: 隐藏标题栏下启动期窗口会连续两次
    // resize, 中间栅格化的首帧会把 Windows 交换链钉在过期尺寸上, 之后每帧
    // 都被拉伸。deferFirstFrame 挡住首帧, 等 waitUntilReadyToShow 稳定后放行。
    if (Platform.isWindows) WidgetsBinding.instance.deferFirstFrame();
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      if (Platform.isWindows) WidgetsBinding.instance.allowFirstFrame();
      // window_manager controls desktop visibility to avoid startup flicker.
      await windowManager.show();
      await windowManager.focus();
    });
  }
  if (Platform.isWindows) {
    SystemProxyService.init();
  }
  await MeteredNetworkService.refresh();
  ProxyManager.applyProxy();
  runApp(
    ModularApp(
      module: appModule,
      navigatorKey: rootNavigatorKey,
      navigatorObservers: [KazumiDialog.observer, rootRouteObserver],
      defaultTransition: TransitionType.material,
      provide: (scoped) {
        scoped.addChangeNotifier<ThemeProvider>(ThemeProvider.new);
      },
      child: const AppWidget(),
    ),
  );
}
