import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:kazumi/bean/card/network_img_layer.dart';
import 'package:kazumi/bean/widget/empty_state_widget.dart';
import 'package:kazumi/bean/widget/kazumi_menu.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_layout.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/pages/collect/collect_entry_rating.dart';
import 'package:kazumi/pages/collect/collect_library_query.dart';
import 'package:kazumi/pages/direct_search/series_detector.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:waterfall_flow/waterfall_flow.dart';

part 'collect_library_card.dart';
part 'collect_library_controls.dart';
part 'collect_cover_ratio.dart';

const _collectCategories = <CollectType?>[
  null,
  CollectType.watching,
  CollectType.planToWatch,
  CollectType.watched,
  CollectType.onHold,
  CollectType.abandoned,
];

class CollectLibraryView extends StatefulWidget {
  const CollectLibraryView({
    super.key,
    required this.entries,
    required this.showRating,
    required this.onOpen,
    required this.onChangeType,
    required this.canEdit,
    required this.layout,
    required this.onLayoutChanged,
    this.isAdultSection = false,
    this.onMoveToMain,
    this.onMoveToAdult,
  });

  final List<CollectedBangumi> entries;
  final bool showRating;
  final ValueChanged<BangumiItem> onOpen;
  final void Function(BangumiItem, CollectType) onChangeType;
  final bool Function(BangumiItem) canEdit;
  final CollectLayout layout;
  final ValueChanged<CollectLayout> onLayoutChanged;

  /// [my新增] 里番区标记: 卡片菜单显示"移回追番"而非仅取消收藏
  final bool isAdultSection;

  /// [my新增] 移回表番区回调 (isAdultSection 时使用)
  final void Function(BangumiItem)? onMoveToMain;

  /// [my新增] 移到里番区回调 (追番页使用, bgm 错标 R18 的手动兜底)
  final void Function(BangumiItem)? onMoveToAdult;

  @override
  State<CollectLibraryView> createState() => _CollectLibraryViewState();
}

class _CollectLibraryViewState extends State<CollectLibraryView>
    with TickerProviderStateMixin {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  final _libraryFocus = FocusNode();
  // [my修复] 移植上游 2.4.5 7cd576fb: 头部随列表滚动 — 按分类的
  // ScrollController 删除, 改 NestedScrollView 外层控制器统一回顶。
  final _nestedScrollKey = GlobalKey<NestedScrollViewState>();
  late TabController _tabController;
  bool? _disableAnimations;
  CollectType? _selectedType = CollectType.watching;
  PageStorageBucket _resultsStorage = PageStorageBucket();
  CollectSort _sort = CollectSort.recentlyChanged;
  String _query = '';
  bool _searchExpanded = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (_disableAnimations == disableAnimations) return;
    if (_disableAnimations != null) {
      _tabController.dispose();
    }
    _disableAnimations = disableAnimations;
    _tabController = TabController(
      length: _collectCategories.length,
      initialIndex: _collectCategories.indexOf(_selectedType),
      animationDuration: disableAnimations ? Duration.zero : null,
      vsync: this,
    )..addListener(_onCategoryChanged);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    _libraryFocus.dispose();
    super.dispose();
  }

  void _jumpToTop() {
    final outer = _nestedScrollKey.currentState?.outerController;
    if (outer != null && outer.hasClients) outer.jumpTo(0);
  }

  void _resetResults() {
    // Reset saved offsets for unmounted categories too.
    _resultsStorage = PageStorageBucket();
    _jumpToTop();
  }

  void _focusSearch() {
    _jumpToTop();
    setState(() => _searchExpanded = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    _libraryFocus.requestFocus();
    _searchController.clear();
    setState(() {
      if (_query.isNotEmpty) _resetResults();
      _searchExpanded = false;
      _query = '';
    });
  }

  void _search(String value) {
    setState(() {
      _query = value;
      _resetResults();
    });
  }

  void _onCategoryChanged() {
    final type = _collectCategories[_tabController.index];
    if (type == _selectedType) return;
    _libraryFocus.requestFocus();
    setState(() => _selectedType = type);
  }

  @override
  Widget build(BuildContext context) {
    final query = CollectLibraryQuery(widget.entries, _query);
    final platform = Theme.of(context).platform;
    final mobile =
        platform == TargetPlatform.android || platform == TargetPlatform.iOS;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _focusSearch,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _focusSearch,
        const SingleActivator(LogicalKeyboardKey.escape): _closeSearch,
      },
      child: Focus(
        focusNode: _libraryFocus,
        autofocus: true,
        child: LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 600;
          // [my修复] 移植上游 7cd576fb: 头部进 NestedScrollView 后,
          // 矮窗也能随滚动收起头部, 不再按 maxHeight 降级为固定头部。
          final paged = mobile &&
              MediaQuery.orientationOf(context) == Orientation.portrait;
          final width = constraints.maxWidth.clamp(0.0, 1560.0);
          final inset =
              (constraints.maxWidth - width) / 2 + (compact ? 16.0 : 32.0);
          final contentWidth = constraints.maxWidth - inset * 2;
          final header = _header(query, compact: compact);
          return PageStorage(
            bucket: _resultsStorage,
            // [my修复] 移植上游 7cd576fb: 头部进 headerSliverBuilder,
            // 手机竖屏头部随列表滚动收起 (桌面行为不变); 拖动时收回搜索焦点。
            child: NotificationListener<ScrollUpdateNotification>(
              onNotification: (notification) {
                if (notification.dragDetails != null &&
                    notification.metrics.axis == Axis.vertical &&
                    _searchFocus.hasFocus) {
                  _libraryFocus.requestFocus();
                }
                return false;
              },
              child: NestedScrollView(
                key: _nestedScrollKey,
                physics: const ClampingScrollPhysics(),
                scrollBehavior: ScrollConfiguration.of(context).copyWith(
                  overscroll: false,
                  scrollbars: false,
                ),
                headerSliverBuilder: (context, innerBoxIsScrolled) => [
                  SliverPadding(
                    padding: EdgeInsets.symmetric(horizontal: inset),
                    sliver: SliverToBoxAdapter(child: header),
                  ),
                ],
                body: paged
                    ? TabBarView(
                        controller: _tabController,
                        children: [
                          for (final type in _collectCategories)
                            HeroMode(
                              enabled: type == _selectedType,
                              child: _results(query, type,
                                  inset: inset, contentWidth: contentWidth),
                            ),
                        ],
                      )
                    : _results(query, _selectedType,
                        inset: inset, contentWidth: contentWidth),
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _header(CollectLibraryQuery query, {required bool compact}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _CollectCategories(
                controller: _tabController,
                count: query.count,
              ),
            ),
            if (!compact)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: Text(
                  '${query.count(_selectedType)} 部',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        // [my修复] 窄窗第二行不再用固定 Row (计数+排序+搜索+布局最小约
        // 264px, 窄窗溢出把搜索按钮挤出可视区 — 用户实测"缩小后没了")。
        // 宽窗保持原布局 (搜索框左); 窄窗改 Wrap 自动换行, 任意宽度不裁切。
        if (!compact)
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 360),
                    child: _searchBar(),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              _buildSortMenu(showLabel: true),
              const SizedBox(width: 8),
              _buildLayoutSwitch(),
            ],
          )
        else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${query.count(_selectedType)} 部',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              _buildSortMenu(showLabel: false),
              IconButton(
                tooltip: _searchExpanded ? '收起搜索' : '搜索收藏',
                isSelected: _searchExpanded,
                selectedIcon: const Icon(Icons.search_off_rounded),
                icon: const Icon(Icons.search_rounded),
                onPressed: _searchExpanded ? _closeSearch : _focusSearch,
              ),
              _buildLayoutSwitch(),
            ],
          ),
        if (compact && _searchExpanded) ...[
          const SizedBox(height: 12),
          _searchBar(),
        ],
        const SizedBox(height: 20),
      ],
    );
  }

  Widget _searchBar() => Semantics(
        label: '搜索收藏',
        child: SearchBar(
          controller: _searchController,
          focusNode: _searchFocus,
          leading: const Icon(Icons.search_rounded, size: 22),
          trailing: [
            if (_query.isNotEmpty)
              IconButton(
                tooltip: '清除搜索',
                onPressed: () {
                  _searchController.clear();
                  _search('');
                },
                icon: const Icon(Icons.close_rounded),
              ),
          ],
          elevation: const WidgetStatePropertyAll(0),
          backgroundColor: WidgetStatePropertyAll(
              Theme.of(context).colorScheme.surfaceContainerLow),
          padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 16)),
          constraints: const BoxConstraints(minHeight: 48),
          onChanged: _search,
          onSubmitted: (_) => _libraryFocus.requestFocus(),
        ),
      );

  Widget _buildSortMenu({required bool showLabel}) => _CollectSortMenu(
        value: _sort,
        showLabel: showLabel,
        onChanged: (value) => setState(() {
          _sort = value;
          _resetResults();
        }),
      );

  Widget _buildLayoutSwitch() => _CollectLayoutSwitch(
        value: widget.layout,
        onChanged: (layout) {
          if (layout != widget.layout) _resetResults();
          widget.onLayoutChanged(layout);
        },
      );

  Widget _results(CollectLibraryQuery query, CollectType? type,
      {required double inset, required double contentWidth}) {
    return Builder(builder: (context) {
      final entries = query.results(type, _sort);
      return ScrollbarTheme(
        data: ScrollbarTheme.of(context).copyWith(crossAxisMargin: 0),
        child: CustomScrollView(
          key: PageStorageKey('collect-results-${type?.value ?? 'all'}'),
          // [my修复] 桌面端必须显式 primary: true — PrimaryScrollController
          // 默认只在移动平台自动继承 (_kMobilePlatforms), Windows 上 body
          // 会自建 controller 与外层 NestedScrollView 断链 → 头部不随列表
          // 滚动、outerController 回顶失效 (用户实测: 修复"没生效")。
          primary: true,
          semanticChildCount: entries.length,
          slivers: [
            if (entries.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: inset),
                  child: _emptyState(query.count(null), type: type),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                    inset, 0, inset, 24 + MediaQuery.paddingOf(context).bottom),
                sliver: switch (widget.layout) {
                  CollectLayout.cards =>
                    _grid(entries, contentWidth, type: type),
                  CollectLayout.waterfall =>
                    _waterfall(entries, contentWidth, type: type),
                  _ => _list(entries, contentWidth),
                },
              ),
          ],
        ),
      );
    });
  }

  Widget _list(List<CollectedBangumi> entries, double contentWidth) {
    const spacing = 12.0;
    final textScale = (MediaQuery.textScalerOf(context).scale(14) / 14)
        .clamp(1.0, double.infinity);
    final minWidth = 300 + 160 * (textScale - 1);
    final preferredWidth = 400 + 160 * (textScale - 1);
    final maxColumns =
        ((contentWidth + spacing) / (minWidth + spacing)).floor().clamp(1, 12);
    final columns = ((contentWidth + spacing) / (preferredWidth + spacing))
        .ceil()
        .clamp(1, maxColumns);

    Widget tile(int index) => IndexedSemantics(
          index: index,
          child: _CollectListTile(
            key: ValueKey('collect-${entries[index].bangumiItem.id}'),
            entry: entries[index],
            showRating: widget.showRating,
            onOpen: () => widget.onOpen(entries[index].bangumiItem),
            onChangeType: _changeTypeFor(entries[index]),
            isAdultSection: widget.isAdultSection,
            onMoveToMain: widget.onMoveToMain,
            onMoveToAdult: widget.onMoveToAdult,
          ),
        );

    return SliverList.builder(
      itemCount: (entries.length + columns - 1) ~/ columns,
      addSemanticIndexes: false,
      itemBuilder: (context, row) {
        final first = row * columns;
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: columns == 1
              ? tile(first)
              : IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: spacing,
                    children: [
                      for (var column = 0; column < columns; column++)
                        Expanded(
                          child: first + column < entries.length
                              ? tile(first + column)
                              : const SizedBox(),
                        ),
                    ],
                  ),
                ),
        );
      },
    );
  }

  ValueChanged<CollectType>? _changeTypeFor(CollectedBangumi entry) =>
      widget.canEdit(entry.bangumiItem)
          ? (type) => widget.onChangeType(entry.bangumiItem, type)
          : null;

  Widget _grid(List<CollectedBangumi> entries, double contentWidth,
      {required CollectType? type}) {
    final portrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    final spacing = portrait ? (contentWidth < 600 ? 8.0 : 12.0) : 16.0;
    final scaler = MediaQuery.textScalerOf(context);
    final textScale = (scaler.scale(14) / 14).clamp(1.0, double.infinity);
    final minWidth =
        (contentWidth < 600 ? 136.0 : 172.0) + 32 * (textScale - 1);
    // [my修复] 竖屏不再写死 3 列 (原 portrait ? 3 在极窄竖窗退化为 ~65px
    // 邮票卡): 按最小卡宽 96 自适应, 上限 3 列 — 手机常规宽度 (≥~300dp
    // 内容宽) 仍 3 列不变; 320dp 老机/极窄竖窗降 2 列, <~200dp 降 1 列大卡。
    final columns = portrait
        ? ((contentWidth + spacing) / (96.0 + spacing)).floor().clamp(1, 3)
        : ((contentWidth + spacing) / (minWidth + spacing)).floor().clamp(1, 6);
    final width = (contentWidth - spacing * (columns - 1)) / columns;
    return SliverGrid.builder(
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        crossAxisSpacing: spacing,
        mainAxisSpacing: portrait ? 12 : spacing,
        mainAxisExtent: _CollectPosterCard.extent(width, scaler,
            showRating: widget.showRating, showStatus: type == null),
      ),
      itemCount: entries.length,
      itemBuilder: (context, index) => _CollectPosterCard(
        key: ValueKey('collect-${entries[index].bangumiItem.id}'),
        entry: entries[index],
        showRating: widget.showRating,
        showStatus: type == null,
        onOpen: () => widget.onOpen(entries[index].bangumiItem),
        onChangeType: _changeTypeFor(entries[index]),
        isAdultSection: widget.isAdultSection,
        onMoveToMain: widget.onMoveToMain,
        onMoveToAdult: widget.onMoveToAdult,
      ),
    );
  }

  /// [my新增 v2] 瀑布流档: SliverWaterfallFlow (惰性 sliver, 列数/间距
  /// 算法与 _grid 同源); 卡片走 naturalHeight 自撑高度, 封面按自然比例。
  Widget _waterfall(List<CollectedBangumi> entries, double contentWidth,
      {required CollectType? type}) {
    final portrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    final spacing = portrait ? (contentWidth < 600 ? 8.0 : 12.0) : 16.0;
    final scaler = MediaQuery.textScalerOf(context);
    final textScale = (scaler.scale(14) / 14).clamp(1.0, double.infinity);
    final minWidth =
        (contentWidth < 600 ? 136.0 : 172.0) + 32 * (textScale - 1);
    // [my修复] 竖屏列数自适应 (与 _grid 同源), 极窄竖窗不再挤成邮票卡
    final columns = portrait
        ? ((contentWidth + spacing) / (96.0 + spacing)).floor().clamp(1, 3)
        : ((contentWidth + spacing) / (minWidth + spacing)).floor().clamp(1, 6);
    return SliverWaterfallFlow(
      gridDelegate: SliverWaterfallFlowDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        crossAxisSpacing: spacing,
        mainAxisSpacing: portrait ? 12 : spacing,
      ),
      delegate: SliverChildBuilderDelegate(
        (context, index) => _CollectPosterCard(
          key: ValueKey('collect-${entries[index].bangumiItem.id}'),
          entry: entries[index],
          showRating: widget.showRating,
          showStatus: type == null,
          naturalHeight: true,
          onOpen: () => widget.onOpen(entries[index].bangumiItem),
          onChangeType: _changeTypeFor(entries[index]),
          isAdultSection: widget.isAdultSection,
          onMoveToMain: widget.onMoveToMain,
        ),
        childCount: entries.length,
      ),
    );
  }

  Widget _emptyState(int matchCount, {required CollectType? type}) {
    final searching = _query.trim().isNotEmpty;
    final String title;

    if (searching) {
      title = matchCount > 0 ? '当前分类没有匹配的番剧' : '没有找到匹配的番剧';
    } else if (matchCount == 0) {
      title = '还没有收藏的番剧';
    } else {
      title = switch (type) {
        CollectType.watching => '还没有在追的番剧',
        CollectType.planToWatch => '还没有想看的番剧',
        CollectType.watched => '还没有看过的番剧',
        CollectType.onHold => '没有搁置的番剧',
        CollectType.abandoned => '没有弃追的番剧',
        _ => '还没有收藏的番剧',
      };
    }
    return GeneralEmptyState(
      icon: searching ? Icons.search_off_rounded : Icons.video_library_outlined,
      title: title,
    );
  }
}
