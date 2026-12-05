import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/navigation.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/repositories/collect_crud_repository.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my新增 20261206] 追番页"取消收藏"确认弹窗的界面测试：
/// 三个按钮 / 无"打开网页" / 取消与点遮罩不改动 / 远端删除失败重弹带说明且
/// 条目保留 / 标记为抛弃沿用原行为 / 远端删除成功先 bgm 后本地 / 窄宽度不溢出。
///
/// 零外部请求：bgm 网页删除经 bgmWebRemoverForTest 注入；"标记为抛弃"触发的
/// Bangumi 立即同步在未配置 token 时联网前即失败。弹窗只在 Bangumi 同步开启
/// 时出现；"删除本地和 Bangumi"按钮只在支持内置浏览器的平台显示
/// （Windows/iOS/Android），其余平台整组跳过。
///
/// 测试环境约束（testWidgets 的测试体跑在假时钟 FakeAsync 里，维护时注意）：
/// - Hive 落盘的真实 I/O 在测试体里不会完成 → 两个收藏盒换成内存盒；
/// - GStorage 的收藏写队列是静态 Future 链。await 一个"已完成、但创建于别的
///   zone"的 Future 时，续体会排进**创建它的那个 zone** 的微任务队列；已结束
///   的测试的假时钟 zone 不会再被刷新，等它就永远挂起。因此：
///   1. setUp 播种直接写盒，不经过写队列；
///   2. 全文件只允许**最后一个**用例在测试体里经由写队列写入（它之前队列
///      未被动过，之后也没有再用到）。
void main() {
  const titleText = '取消收藏';
  const cancelText = '取消';
  const abandonText = '标记为抛弃';
  const deleteText = '删除本地和 Bangumi';
  const bodyText = '同时删除本地收藏和 Bangumi 上的收藏。';
  const failureNotice = '删除 Bangumi 收藏失败，登录可能已失效。';
  const itemId = 8101;
  // testWidgets 的 skip 只接受布尔值；跳过原因见文件头注释。
  final unsupportedPlatform = !BgmWebService.webviewFetchSupported;

  late Directory directory;
  late PathProviderPlatform originalPathProvider;
  late CollectController controller;
  var boxSeq = 0;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp(
      'kazumi_delete_dialog_test_',
    );
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
    // 关掉落盘的两个收藏盒，setUp 里换成内存盒（写入经微任务完成）。
    await GStorage.collectibles.close();
    await GStorage.collectChanges.close();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPathProvider;
    await directory.delete(recursive: true);
  });

  /// 直接写盒播种一条"在看"的追番区条目（不经 GStorage 的收藏写队列）。
  Future<void> seedWatching() async {
    final box = GStorage.collectibles;
    await box.put(
      itemId,
      CollectedBangumi(
        _bgmItem(itemId),
        DateTime.now(),
        CollectType.watching.value,
        section: 0,
      ),
    );
    await box.flush();
  }

  /// 每个用例一对全新的内存盒（仓储层构造时即持有盒引用，须先换盒再建控制器）。
  setUp(() async {
    boxSeq++;
    GStorage.collectibles = await Hive.openBox<CollectedBangumi>(
      'collectibles_mem_$boxSeq',
      bytes: Uint8List(0),
    );
    GStorage.collectChanges = await Hive.openBox<CollectedBangumiChange>(
      'collectchanges_mem_$boxSeq',
      bytes: Uint8List(0),
    );
    await GStorage.putSetting(SettingsKeys.bangumiSyncEnable, true);
    controller = CollectController(CollectCrudRepository());
    controller.bgmWebRemoverForTest = (_) async => true;
    await seedWatching();
  });

  bool hasDeleteRecord(int id) => GStorage.collectChanges.values.any(
    (change) => change.bangumiID == id && change.action == 3,
  );

  Future<void> mountApp(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavigatorKey,
        scaffoldMessengerKey: rootScaffoldMessengerKey,
        navigatorObservers: [KazumiDialog.observer],
        home: Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () =>
                  unawaited(controller.deleteCollect(_bgmItem(itemId))),
              child: const Text('trigger'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openDialog(WidgetTester tester) async {
    await tester.tap(find.text('trigger'));
    await tester.pumpAndSettle();
    expect(find.text(titleText), findsOneWidget);
  }

  /// 让 toast 的计时器走完，避免测试结束时留有未完成的 Timer。
  Future<void> drainToasts(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  }

  /// 让真实事件循环转一圈，再回到假时钟。
  ///
  /// 写队列的静态链若在测试体外（真实 zone）被首次触碰，测试体里第一次续写
  /// 到它时需要真实事件循环推一把；此后同一次测试内的队尾都在假时钟 zone
  /// 里，不再需要。保险起见每次触发写入后都调用。
  Future<void> nudgeRealEventLoop(WidgetTester tester) async {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump();
    }
  }

  testWidgets('B1: 标题、三个按钮，无"打开网页"，无旧标题', (tester) async {
    await mountApp(tester);
    await openDialog(tester);

    expect(find.text(cancelText), findsOneWidget);
    expect(find.text(abandonText), findsOneWidget);
    expect(find.text(deleteText), findsOneWidget);
    expect(find.text('打开网页'), findsNothing);
    expect(find.text('Bangumi 不支持删除收藏'), findsNothing);
    expect(find.textContaining(bodyText), findsOneWidget);
    expect(
      find.textContaining(failureNotice),
      findsNothing,
      reason: '首次打开不带失败说明',
    );
    // 主按钮是实心（FilledButton），"标记为抛弃"是文字按钮。
    expect(find.widgetWithText(FilledButton, deleteText), findsOneWidget);
    expect(find.widgetWithText(TextButton, abandonText), findsOneWidget);

    await tester.tap(find.text(cancelText));
    await tester.pumpAndSettle();
  }, skip: unsupportedPlatform);

  testWidgets('B2: 「取消」与点遮罩都不改动条目', (tester) async {
    final remoteCalls = <int>[];
    controller.bgmWebRemoverForTest = (id) async {
      remoteCalls.add(id);
      return true;
    };
    await mountApp(tester);

    await openDialog(tester);
    await tester.tap(find.text(cancelText));
    await tester.pumpAndSettle();
    expect(find.text(titleText), findsNothing);
    expect(GStorage.collectibles.get(itemId), isNotNull);

    await openDialog(tester);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text(titleText), findsNothing);
    expect(GStorage.collectibles.get(itemId), isNotNull);
    expect(hasDeleteRecord(itemId), isFalse);
    expect(remoteCalls, isEmpty);
  }, skip: unsupportedPlatform);

  testWidgets('B7: 远端删除失败 → 重弹同一弹窗并带说明，条目保留，可重试或取消', (tester) async {
    final remoteCalls = <int>[];
    controller.bgmWebRemoverForTest = (id) async {
      remoteCalls.add(id);
      return false;
    };
    await mountApp(tester);

    await openDialog(tester);
    await tester.tap(find.text(deleteText));
    await tester.pumpAndSettle();

    expect(find.text(titleText), findsOneWidget, reason: '重弹同一弹窗');
    expect(find.textContaining(failureNotice), findsOneWidget);
    expect(find.text(deleteText), findsOneWidget, reason: '主按钮仍在，可重试');
    expect(find.text(abandonText), findsOneWidget, reason: '可改选标记为抛弃');
    expect(GStorage.collectibles.get(itemId), isNotNull, reason: '本地未删');
    expect(hasDeleteRecord(itemId), isFalse);
    expect(remoteCalls, [itemId], reason: '以条目自身 id 寻址');

    // 重试仍然失败 → 再次重弹（不自动兜底成"标记为抛弃"）。
    await tester.tap(find.text(deleteText));
    await tester.pumpAndSettle();
    expect(find.textContaining(failureNotice), findsOneWidget);
    expect(GStorage.collectibles.get(itemId)?.type, CollectType.watching.value);
    expect(remoteCalls, [itemId, itemId]);

    await tester.tap(find.text(cancelText));
    await tester.pumpAndSettle();
    expect(find.text(titleText), findsNothing);
  }, skip: unsupportedPlatform);

  testWidgets('B8: 从默认宽度到 320 逻辑像素，三个按钮都在屏幕内且不溢出', (tester) async {
    const widths = [1280.0, 800.0, 600.0, 480.0, 400.0, 320.0];
    addTearDown(tester.view.reset);
    for (final width in widths) {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1.0;
      await mountApp(tester);
      await openDialog(tester);

      expect(tester.takeException(), isNull, reason: '宽度 $width 不应有布局溢出');
      final screen = Offset.zero & Size(width, 800);
      for (final label in [cancelText, abandonText, deleteText]) {
        final rect = tester.getRect(find.text(label));
        expect(
          screen.contains(rect.topLeft) && screen.contains(rect.bottomRight),
          isTrue,
          reason: '宽度 $width：「$label」应完整落在屏幕内',
        );
      }

      await tester.tap(find.text(cancelText));
      await tester.pumpAndSettle();
    }
  }, skip: unsupportedPlatform);

  // 必须是最后一个用例：唯一在测试体里经由收藏写队列写入的用例（见文件头）。
  testWidgets('B3+B4（替身）: 标记为抛弃沿用原行为；删除成功时先删 bgm 后删本地', (tester) async {
    final remoteCalls = <int>[];
    var entryPresentWhenRemoteCalled = false;
    controller.bgmWebRemoverForTest = (id) async {
      remoteCalls.add(id);
      entryPresentWhenRemoteCalled = GStorage.collectibles.get(itemId) != null;
      return true;
    };
    await mountApp(tester);

    // B3：「标记为抛弃」= 改为抛弃类型，不触碰 bgm 收藏。
    await openDialog(tester);
    await tester.tap(find.text(abandonText));
    await nudgeRealEventLoop(tester);
    await tester.pumpAndSettle();
    await drainToasts(tester);
    expect(find.text(titleText), findsNothing);
    expect(
      GStorage.collectibles.get(itemId)?.type,
      CollectType.abandoned.value,
    );
    expect(remoteCalls, isEmpty);

    // 复位为"在看"，准备 B4。
    await seedWatching();
    await openDialog(tester);
    await tester.tap(find.text(deleteText));
    await nudgeRealEventLoop(tester);
    await tester.pumpAndSettle();

    expect(remoteCalls, [itemId]);
    expect(
      entryPresentWhenRemoteCalled,
      isTrue,
      reason: '先删 bgm、成功才删本地（否则下次 Bangumi 同步会拉回）',
    );
    expect(find.text(titleText), findsNothing);
    expect(GStorage.collectibles.get(itemId), isNull);
    expect(hasDeleteRecord(itemId), isTrue, reason: '删除传播：action=3');
  }, skip: unsupportedPlatform);
}

/// 追番区的普通 bgm 条目（id < 1e8、info 为空 → 非源站直连条目，会弹窗）。
BangumiItem _bgmItem(int id) => BangumiItem.fromJson({
  'id': id,
  'type': 2,
  'name': 'subject-$id',
  'name_cn': '',
  'summary': '',
  'date': '2026-01-01',
  'rating': {'rank': 0, 'score': 0.0, 'total': 0},
  'images': {'large': '', 'common': ''},
});

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
