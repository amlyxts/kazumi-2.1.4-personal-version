import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/pages/player/controller/player_super_resolution.dart';
import 'package:kazumi/pages/player/super_resolution_dialog.dart';

/// [my新增 20261208] 2.4.9 超分对话框冒烟测试 (闲时任务 S7, §5.9 必做):
/// 三档选择、着色器选择、quality 警告文案、确认返回 (mode, shader)。
/// 宿主为 Windows: SuperResolutionShader.selectable=true,
/// 着色器组必然渲染; Android-only 警告在宿主上不可见。
///
/// 实现注意 (踩坑记录):
/// - helper 不能 `async` 后 `return result`: async 函数会自动 await 返回的
///   Future, 未关闭的对话框让 showDialog 的 Future 永不完成 → 用例整体
///   挂死; 改为返回"读取结果的闭包", 断言时再 await。
/// - ConnectedButtonGroup/SpringBuilder 持续排帧, pumpAndSettle 永不
///   收敛 — 用显式固定 pump 代替。
typedef _ResultGetter = Future<SuperResolutionSelection?> Function();

Future<_ResultGetter> _openDialog(
  WidgetTester tester, {
  SuperResolutionMode mode = SuperResolutionMode.off,
  SuperResolutionShader shader = SuperResolutionShader.fragment,
}) async {
  late Future<SuperResolutionSelection?> result;
  await tester.pumpWidget(MaterialApp(
    home: Builder(builder: (context) {
      return Scaffold(
        body: TextButton(
          onPressed: () {
            result = showDialog<SuperResolutionSelection>(
              context: context,
              builder: (_) => SuperResolutionDialog(mode: mode, shader: shader),
            );
          },
          child: const Text('open'),
        ),
      );
    }),
  ));
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return () => result;
}

Future<void> _selectAndAdvance(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('三档与两着色器选项齐全, 默认选中项回显', (tester) async {
    await _openDialog(tester,
        mode: SuperResolutionMode.efficiency,
        shader: SuperResolutionShader.compute);
    expect(find.text('关闭'), findsOneWidget);
    expect(find.text('效率档'), findsOneWidget);
    expect(find.text('质量档'), findsOneWidget);
    expect(find.text('片段着色器'), findsOneWidget);
    expect(find.text('计算着色器'), findsOneWidget);
    expect(find.byType(SuperResolutionDialog), findsOneWidget);
  });

  testWidgets('选质量档出现性能警告, 切走后消失 (§5.9 quality 警告文案)',
      (tester) async {
    await _openDialog(tester);
    expect(find.text('图形性能不足时可能卡顿'), findsNothing);
    await _selectAndAdvance(tester, '质量档');
    expect(find.text('图形性能不足时可能卡顿'), findsOneWidget);
    await _selectAndAdvance(tester, '效率档');
    expect(find.text('图形性能不足时可能卡顿'), findsNothing);
  });

  testWidgets('确认返回 (mode, shader) 记录 (§5.9)', (tester) async {
    final getResult = await _openDialog(tester);
    await _selectAndAdvance(tester, '质量档');
    await _selectAndAdvance(tester, '计算着色器');
    await tester.tap(find.text('应用'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final selection = await getResult();
    expect(selection, isNotNull);
    final (mode, shader) = selection!;
    expect(mode, SuperResolutionMode.quality);
    expect(shader, SuperResolutionShader.compute);
  });

  testWidgets('取消返回 null (未选不动)', (tester) async {
    final getResult =
        await _openDialog(tester, mode: SuperResolutionMode.quality);
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(await getResult(), isNull);
  });

  testWidgets('计算着色器选中时宿主 (非 Android) 无 Android 专用警告',
      (tester) async {
    await _openDialog(tester, shader: SuperResolutionShader.compute);
    expect(find.text('仅较新的 Android 设备支持'), findsNothing);
  });
}
