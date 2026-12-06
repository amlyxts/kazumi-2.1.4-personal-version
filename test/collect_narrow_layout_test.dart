import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/modules/collect/collect_layout.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/pages/collect/collect_library_view.dart';

// [my修复] 收藏页头部窄窗自适应回归测试 (用户实测: 窄窗下搜索按钮被挤出、
// 分类被横向裁切)。覆盖 <480 换行 chips + Wrap 第二行在极窄宽度不溢出,
// 宽窗仍走 TabBar。

Widget _harness({required CollectLayout layout}) => MaterialApp(
      home: Scaffold(
        body: CollectLibraryView(
          entries: const <CollectedBangumi>[],
          showRating: true,
          layout: layout,
          onLayoutChanged: (_) {},
          canEdit: (_) => true,
          onOpen: (_) {},
          onChangeType: (_, _) {},
        ),
      ),
    );

void main() {
  Future<void> pumpAt(WidgetTester tester, Size size,
      {CollectLayout layout = CollectLayout.cards}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_harness(layout: layout));
    await tester.pumpAndSettle();
  }

  testWidgets('220px 极窄窗: 头部不溢出, 全部分类/搜索按钮可见', (tester) async {
    await pumpAt(tester, const Size(220, 640));
    expect(tester.takeException(), isNull);
    // 窄窗分类走换行 chips: 6 个全部可见 (不再横向裁切)
    for (final label in ['全部', '在看', '想看', '看过', '搁置', '抛弃']) {
      expect(find.text(label), findsOneWidget, reason: '分类 $label 应可见');
    }
    // 搜索按钮 (此前被第二行溢出挤出可视区)
    expect(find.byTooltip('搜索收藏'), findsOneWidget);
    // 布局切换三钮 + 排序按钮仍在
    expect(find.byTooltip('列表布局'), findsOneWidget);
    expect(find.byTooltip('卡片布局'), findsOneWidget);
    expect(find.byTooltip('瀑布流布局'), findsOneWidget);
  });

  testWidgets('400px 窄窗: 不溢出, 分类全可见, 搜索按钮在', (tester) async {
    await pumpAt(tester, const Size(400, 720));
    expect(tester.takeException(), isNull);
    for (final label in ['全部', '在看', '想看', '看过', '搁置', '抛弃']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.byTooltip('搜索收藏'), findsOneWidget);
  });

  testWidgets('宽窗 (1280): 仍用 TabBar, 搜索框可见, 不溢出', (tester) async {
    await pumpAt(tester, const Size(1280, 800));
    expect(tester.takeException(), isNull);
    expect(find.byType(TabBar), findsOneWidget);
    expect(find.text('全部'), findsOneWidget);
    // 宽窗搜索框 (SearchBar) 常驻
    expect(find.byType(SearchBar), findsOneWidget);
  });

  testWidgets('220px 三种布局切换均不溢出', (tester) async {
    for (final layout in CollectLayout.values) {
      await pumpAt(tester, const Size(220, 640), layout: layout);
      expect(tester.takeException(), isNull,
          reason: '布局 ${layout.name} 在 220px 宽不应溢出');
    }
  });
}
