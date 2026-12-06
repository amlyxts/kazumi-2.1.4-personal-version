part of 'collect_library_view.dart';

/// [my新增] 集数角标 (显示层剥裸尾数字的伴随后缀): 弱化小号数字缀于
/// 标题后; 无集数返回空 span。语义层各处仍用原始完整名。
TextSpan _episodeSuffix(int? episode, ColorScheme colors) => TextSpan(
      text: episode == null ? '' : '  $episode',
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w700,
        color: colors.onSurfaceVariant,
      ),
    );

class _CollectPosterCard extends StatelessWidget {
  const _CollectPosterCard({
    super.key,
    required this.entry,
    required this.showRating,
    required this.showStatus,
    required this.onOpen,
    required this.onChangeType,
    this.isAdultSection = false,
    this.onMoveToMain,
    this.onMoveToAdult,
    this.naturalHeight = false,
  });

  final CollectedBangumi entry;
  final bool isAdultSection;
  final void Function(BangumiItem)? onMoveToMain;
  final void Function(BangumiItem)? onMoveToAdult;
  final bool showRating;
  final bool showStatus;
  final VoidCallback onOpen;
  final ValueChanged<CollectType>? onChangeType;

  /// [my新增 v2] 瀑布流档: 自撑高度 (封面自然比例 + footer 自然高度),
  /// 不消费外部 extent; false (cards 档) 行为与原实现逐像素一致。
  final bool naturalHeight;

  static const _coverRatio = 0.65;
  static bool _isCompact(double width) => width < 160;
  static double _titleHeight(TextScaler scaler, {bool compact = false}) =>
      (scaler.scale(compact ? 13 : 14) * 2.7).ceilToDouble();
  static double _detailsHeight(TextScaler scaler) =>
      (scaler.scale(12) * 1.4).ceilToDouble();
  static double _statusHeight(TextScaler scaler) =>
      (scaler.scale(11) * 1.4).ceilToDouble();
  static bool _stackCompactActions(double width, TextScaler scaler,
          {required bool showRating, required bool showStatus}) =>
      (showRating && scaler.scale(12) * 2.5 > width - 56) ||
      (showStatus && scaler.scale(11) * 2 > width - 56);
  static double _compactActionsHeight(double width, TextScaler scaler,
      {required bool showRating, required bool showStatus}) {
    final detailsHeight = (showRating ? _detailsHeight(scaler) : 0.0) +
        (showStatus ? _statusHeight(scaler) : 0.0) +
        (showRating && showStatus ? 2.0 : 0.0);
    return _stackCompactActions(width, scaler,
            showRating: showRating, showStatus: showStatus)
        ? detailsHeight + 48
        : detailsHeight.clamp(48.0, double.infinity);
  }

  static double extent(double width, TextScaler scaler,
      {required bool showRating, required bool showStatus}) {
    final footerHeight = _isCompact(width)
        ? 12 +
            _titleHeight(scaler, compact: true) +
            _compactActionsHeight(width, scaler,
                showRating: showRating, showStatus: showStatus)
        : 16 +
            (_titleHeight(scaler) +
                    (showRating || showStatus ? 4 + _detailsHeight(scaler) : 0))
                .clamp(48.0, double.infinity);
    return width / _coverRatio + footerHeight;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final item = entry.bangumiItem;
    final title = CollectLibraryQuery.titleOf(entry);
    // [my新增] 显示层剥裸尾数字 + 集数角标 (方案一 b): 匹配/存储不动,
    // 语义层 (Semantics label) 仍用原始完整名
    final (displayTitle, episodeNo) = SeriesDetector.displayNameParts(title);
    final year = DateTime.tryParse(item.airDate)?.year;
    final type = CollectType.fromValue(entry.type);
    // [my修复 20261206] 展示评分走有效评分（条目自带优先，回退 bgm 关联
    // 评分）：里番直连条目 ratingScore=0，但关联元数据里带着 bgm 评分。
    final rating = effectiveRatingOf(entry);
    final hasRating = showRating && rating > 0;
    final showDetails = showStatus || showRating;

    Widget detailLine(String value, {bool status = false}) => SizedBox(
          height: status ? _statusHeight(scaler) : _detailsHeight(scaler),
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: status ? 11 : 12,
              height: 1.4,
              color: colors.onSurfaceVariant,
            ),
          ),
        );

    return LayoutBuilder(builder: (context, constraints) {
      final compact = _isCompact(constraints.maxWidth);
      final titleBlock = ExcludeSemantics(
        child: SizedBox(
          height: _titleHeight(scaler, compact: compact),
          child: Text.rich(
            TextSpan(
                text: displayTitle,
                children: [_episodeSuffix(episodeNo, colors)]),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontSize: compact ? 13 : 14,
              height: 1.35,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
      final detailsBlock = ExcludeSemantics(
        child: compact
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (showRating)
                    detailLine(hasRating ? rating.toStringAsFixed(1) : ''),
                  if (showStatus) ...[
                    if (showRating) const SizedBox(height: 2),
                    detailLine(type.label, status: true),
                  ],
                ],
              )
            : detailLine([
                if (hasRating) '${rating.toStringAsFixed(1)} 分',
                if (showStatus) type.label,
              ].join(' · ')),
      );
      final menu = _CollectEntryMenu(
        entry: entry,
        onChanged: onChangeType,
        isAdultSection: isAdultSection,
        onMoveToMain: onMoveToMain,
        onMoveToAdult: onMoveToAdult,
      );
      final footer = compact
          ? Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: titleBlock,
                  ),
                  SizedBox(
                    height: _compactActionsHeight(constraints.maxWidth, scaler,
                        showRating: showRating, showStatus: showStatus),
                    child: _stackCompactActions(constraints.maxWidth, scaler,
                            showRating: showRating, showStatus: showStatus)
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 8),
                                child: detailsBlock,
                              ),
                              Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: menu,
                              ),
                            ],
                          )
                        : Padding(
                            padding: const EdgeInsetsDirectional.only(start: 8),
                            child: Row(
                              children: [Expanded(child: detailsBlock), menu],
                            ),
                          ),
                  ),
                ],
              ),
            )
          : Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 0, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        titleBlock,
                        if (showDetails) ...[
                          const SizedBox(height: 4),
                          detailsBlock,
                        ],
                      ],
                    ),
                  ),
                  menu,
                ],
              ),
            );

      return Material(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(compact ? 16 : 20),
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          button: true,
          label: [
            title,
            type.label,
            if (year != null) '$year 年',
            if (hasRating) '${rating.toStringAsFixed(1)} 分',
          ].join('，'),
          child: InkWell(
            onTap: onOpen,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: naturalHeight ? MainAxisSize.min : MainAxisSize.max,
              children: [
                ExcludeSemantics(
                  child: naturalHeight
                      ? _CollectCover(item: item, naturalRatio: true)
                      : AspectRatio(
                          aspectRatio: _coverRatio,
                          child: _CollectCover(item: item),
                        ),
                ),
                if (naturalHeight) footer else Expanded(child: footer),
              ],
            ),
          ),
        ),
      );
    });
  }
}

class _CollectListTile extends StatelessWidget {
  const _CollectListTile({
    super.key,
    required this.entry,
    required this.showRating,
    required this.onOpen,
    required this.onChangeType,
    this.isAdultSection = false,
    this.onMoveToMain,
    this.onMoveToAdult,
  });

  final CollectedBangumi entry;
  final bool showRating;
  final VoidCallback onOpen;
  final ValueChanged<CollectType>? onChangeType;
  final bool isAdultSection;
  final void Function(BangumiItem)? onMoveToMain;
  final void Function(BangumiItem)? onMoveToAdult;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final item = entry.bangumiItem;
    final title = CollectLibraryQuery.titleOf(entry);
    // [my新增] 显示层剥裸尾数字 + 集数角标 (方案一 b), 语义层用原名
    final (displayTitle, episodeNo) = SeriesDetector.displayNameParts(title);
    final airDate = DateTime.tryParse(item.airDate);
    // [my修复 20261206] 与海报卡同一口径（含 bgm 关联评分回退）。
    final rating = effectiveRatingOf(entry);
    final metadata = [
      if (airDate != null) '${airDate.year} 年',
      if (showRating && rating > 0) '${rating.toStringAsFixed(1)} 分',
    ];

    return Material(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(24),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          // Isolate menu focus and taps from card navigation.
          Positioned.fill(
            child: Semantics(
              button: true,
              label: [title, ...metadata].join('，'),
              child: InkWell(onTap: onOpen),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 16, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: IgnorePointer(
                    child: SizedBox(
                      width: 80,
                      height: 120,
                      child: _CollectCover(
                        item: item,
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ExcludeSemantics(
                        child: IgnorePointer(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 76),
                            child: Padding(
                              padding: const EdgeInsets.only(top: 4, bottom: 8),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text.rich(
                                    TextSpan(
                                        text: displayTitle,
                                        children: [
                                          _episodeSuffix(episodeNo, colors)
                                        ]),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        theme.textTheme.titleMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      height: 1.35,
                                    ),
                                  ),
                                  if (metadata.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 8),
                                      child: Text(
                                        metadata.join('  ·  '),
                                        style:
                                            theme.textTheme.bodySmall?.copyWith(
                                          color: colors.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      _CollectEntryMenu(
                        entry: entry,
                        onChanged: onChangeType,
                        showStatusLabel: true,
                        isAdultSection: isAdultSection,
                        onMoveToMain: onMoveToMain,
                        onMoveToAdult: onMoveToAdult,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CollectCover extends StatefulWidget {
  const _CollectCover({
    required this.item,
    this.borderRadius,
    this.naturalRatio = false,
  });
  final BangumiItem item;
  final BorderRadius? borderRadius;

  /// [my新增 v2] 瀑布流档: 自身包 AspectRatio(自然比例) 并异步解析回填;
  /// false 时由父级包固定比例 (原行为)。
  final bool naturalRatio;

  @override
  State<_CollectCover> createState() => _CollectCoverState();
}

class _CollectCoverState extends State<_CollectCover> {
  String get _src =>
      widget.item.images['large'] ?? widget.item.images['common'] ?? '';

  double get _ratio => widget.naturalRatio
      ? _CoverRatioResolver.ratioFor(_src)
      : _CollectPosterCard._coverRatio;

  void _resolve() {
    if (!widget.naturalRatio) return;
    final before = _CoverRatioResolver.ratioFor(_src);
    _CoverRatioResolver.resolve(_src, onResolved: () {
      // [my修复] 比例没变 (缓存命中) 不重建 — 消灭瀑布流首建后的无谓跳动
      if (mounted && _CoverRatioResolver.ratioFor(_src) != before) {
        setState(() {});
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(_CollectCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id) _resolve();
  }

  @override
  Widget build(BuildContext context) {
    final cover = LayoutBuilder(
      builder: (context, constraints) => Hero(
        tag: widget.item.id,
        transitionOnUserGestures: true,
        flightShuttleBuilder: NetworkImgLayer.heroFlightShuttleBuilder,
        child: NetworkImgLayer(
          src: _src,
          width: constraints.maxWidth,
          height: constraints.maxHeight,
          borderRadius: widget.borderRadius,
        ),
      ),
    );
    if (!widget.naturalRatio) return cover;
    return AspectRatio(aspectRatio: _ratio, child: cover);
  }
}

class _CollectEntryMenu extends StatelessWidget {
  const _CollectEntryMenu({
    required this.entry,
    required this.onChanged,
    this.showStatusLabel = false,
    this.isAdultSection = false,
    this.onMoveToMain,
    this.onMoveToAdult,
  });
  final CollectedBangumi entry;
  final ValueChanged<CollectType>? onChanged;
  final bool showStatusLabel;

  /// [my新增] 里番区: 菜单含"移回追番" (section 1→0)
  final bool isAdultSection;
  final void Function(BangumiItem)? onMoveToMain;

  /// [my新增] 追番页: 菜单含"移到里番区" (bgm 错标 R18 的手动归区兜底)
  final void Function(BangumiItem)? onMoveToAdult;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final type = CollectType.fromValue(entry.type);
    final title = CollectLibraryQuery.titleOf(entry);
    return KazumiMenuButton(
      enabled: onChanged != null,
      style: MenuStyle(
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(showStatusLabel ? 16 : 20),
        )),
      ),
      menuChildren: [
        for (final status
            in CollectType.values.where((type) => type.isCollected))
          KazumiMenuItem(
            selected: status == type,
            onPressed: onChanged == null || status == type
                ? null
                : () => onChanged!(status),
            label: status.label,
          ),
        const Divider(indent: 16, endIndent: 16),
        if (isAdultSection && onMoveToMain != null)
          KazumiMenuItem(
            onPressed: () => onMoveToMain!(entry.bangumiItem),
            label: '移回追番 (表番区)',
          ),
        if (!isAdultSection && onMoveToAdult != null)
          KazumiMenuItem(
            onPressed: () => onMoveToAdult!(entry.bangumiItem),
            label: '移到里番区',
          ),
        KazumiMenuItem(
          onPressed:
              onChanged == null ? null : () => onChanged!(CollectType.none),
          label: '取消收藏',
          destructive: true,
        ),
      ],
      builder: (context, toggle) {
        return showStatusLabel
            ? Tooltip(
                message: '调整《$title》的观看状态',
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 12, 0),
                  ),
                  onPressed: toggle,
                  iconAlignment: IconAlignment.end,
                  icon: const Icon(Icons.expand_more_rounded, size: 18),
                  label: Text(type.label),
                ),
              )
            : IconButton(
                tooltip: '管理《$title》 · ${type.label}',
                onPressed: toggle,
                style: IconButton.styleFrom(
                  foregroundColor: colors.onSurfaceVariant,
                  minimumSize: const Size(48, 48),
                  visualDensity: VisualDensity.standard,
                ),
                icon: const Icon(Icons.more_horiz_rounded, size: 20),
              );
      },
    );
  }
}
