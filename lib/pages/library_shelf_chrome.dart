part of 'library_page.dart';

/// 书架页的页头部分：一级 tab 栏、L2 工具栏 / 收藏筛选行，以及编辑态的
/// 顶栏与底栏。原来都写在 `library_page.dart` 的状态类里，把那个文件推过
/// 了行数预算，按职责挪到这里。
mixin _LibraryShelfChrome on _LibraryShelfOrganize {
  /// 顶部一级 tab（选中 18sp w600，指示条宽度动画）+ 右侧搜索 / 更多。
  Widget _tabRow(HomePalette palette) {
    return Padding(
      padding: const EdgeInsets.only(
        top: ShelfTokens.spaceM,
        bottom: 7,
        left: ShelfTokens.screenPadding,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            // 360dp 窄屏上 5 个 tab 的标签宽度会超出一行（实测溢 27px），
            // 给这一条留横向滚动，别把页头顶成黄黑条；大屏上照旧一行排满。
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var index = 0; index < _tabTitles.length; index++) ...[
                    if (index > 0) const SizedBox(width: 20),
                    _TabButton(
                      label: _tabTitles[index],
                      selected: _tab == index,
                      palette: palette,
                      onTap: () => _selectTab(index),
                    ),
                  ],
                ],
              ),
            ),
          ),
          _IconAction(
            key: const Key('library-search-button'),
            tooltip: '搜索',
            icon: LucideIcons.search,
            color: palette.eink ? palette.ink : Colors.white,
            onTap: _openSearch,
          ),
          const SizedBox(width: 6),
          PopupMenuButton<_MenuAction>(
            key: const Key('library-more-button'),
            tooltip: '更多',
            color: palette.eink ? palette.surface : moyiSheetFillNow,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(
                color: palette.eink ? palette.line : moyiDarkCardBorder,
                width: 0.6,
              ),
            ),
            elevation: 4,
            onSelected: _handleMenu,
            itemBuilder: (context) => [
              for (final action in _MenuAction.values)
                PopupMenuItem(
                  key: Key('library-menu-${action.name}'),
                  value: action,
                  // 当前版式选中时不可再点。
                  enabled: action.layout != null
                      ? action.layout != _layout
                      : true,
                  child: Row(
                    children: [
                      Icon(
                        action.icon,
                        size: 16,
                        color: action.layout == _layout
                            ? (palette.eink ? palette.muted : moyiMutedOnDark)
                            : (palette.eink ? palette.ink : Colors.white),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        action.label,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: action.layout == _layout
                              ? FontWeight.w400
                              : FontWeight.w500,
                          color: action.layout == _layout
                              ? (palette.eink ? palette.muted : moyiMutedOnDark)
                              : (palette.eink ? palette.ink : Colors.white),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.only(
                right: ShelfTokens.screenPadding,
                left: 6,
                bottom: 2,
              ),
              child: Icon(
                LucideIcons.ellipsis,
                size: 22,
                color: palette.eink ? palette.ink : Colors.white,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// L2 工具栏（小说 / 漫画 / 听书三 tab 共用）：左今日已读胶囊，右版式分段控件。
  ///
  /// 2026-10-13 按用户要求删掉排序 / 筛选 / 编辑三个入口：排序退回固定「最近
  /// 阅读优先」，类型筛选整个移除，编辑改由卡片长按进入（见 `_longPress`）。
  /// 页头因此少一行；只剩两个控件，[Row] 即可放下，无需再折行。
  Widget _toolbar(HomePalette palette) {
    return Padding(
      padding: const EdgeInsets.only(
        top: ShelfTokens.spaceXS,
        bottom: ShelfTokens.spaceS,
        left: ShelfTokens.screenPadding,
        right: ShelfTokens.screenPadding,
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: palette.eink ? palette.soft : moyiDarkCardFill,
              borderRadius: BorderRadius.circular(ShelfTokens.radiusChip),
              // 与未选中的 HomeChip 同款：常规外观无描边，墨水屏下用一圈
              // 黑线把白底胶囊从白画布上分出来。
              border: palette.eink ? Border.all(color: palette.line) : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  LucideIcons.clock,
                  size: ShelfTokens.iconInline,
                  color: palette.eink ? palette.muted : moyiMutedOnDark,
                ),
                const SizedBox(width: 5),
                Text(
                  '今日已读$_todayMinutes分钟',
                  style: TextStyle(
                    fontSize: ShelfTokens.subtitle,
                    fontWeight: FontWeight.w500,
                    color: palette.eink ? palette.ink : moyiBodyOnDark,
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          _LayoutSegments(
            current: _layout,
            palette: palette,
            onChanged: _setLayout,
          ),
        ],
      ),
    );
  }

  /// 影视 tab 的来源分流条：全部 / 演员库 / 各来源站。
  ///
  /// 影视一档里的条目来自完全不同的地方（演员库追剧、内置影视站、用户
  /// 自建源），混在一起看只能靠标题猜；按来源分个组，点一下就只看那一类。
  /// 只有一个来源时不显示——分不出东西，白占一行。
  Widget _filmSourceBar(HomePalette palette) {
    final sources = _filmSources;
    final chips = <String>['', ...sources];
    return SizedBox(
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: ShelfTokens.screenPadding,
        ),
        itemCount: chips.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final value = chips[index];
          final label = index == 0 ? '全部' : value;
          final selected = _filmSource == value;
          final count = index == 0
              ? _films.length
              : _films
                    .where((entry) => shelfFilmSourceOf(entry.item) == value)
                    .length;
          return GestureDetector(
            key: Key('shelf-film-source-${index == 0 ? 'all' : value}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _selectFilmSource(value),
            child: Container(
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: selected
                    ? (palette.eink ? palette.ink : moyiGold)
                    : (palette.eink ? palette.soft : moyiDarkCardFill),
                borderRadius: BorderRadius.circular(ShelfTokens.radiusChip),
                border: palette.eink && !selected
                    ? Border.all(color: palette.line)
                    : null,
              ),
              child: Text(
                '$label $count',
                style: TextStyle(
                  fontSize: ShelfTokens.subtitle,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? (palette.eink ? palette.canvas : Colors.black)
                      : (palette.eink ? palette.ink : moyiBodyOnDark),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 分组条：有自定义分组时显示，全部 / 未分组 / 各组横滑切换。
  Widget _groupStrip(HomePalette palette) {
    final chips = <(String, String)>[
      ('', '全部'),
      (shelfUnfiledGroup, '未分组'),
      for (final group in _organize.groups) (group, group),
    ];
    return SizedBox(
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: ShelfTokens.screenPadding,
        ),
        itemCount: chips.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final (value, label) = chips[index];
          final selected = _organize.group == value;
          return GestureDetector(
            key: Key('shelf-group-chip-${value.isEmpty ? 'all' : value}'),
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (selected) return;
              _organize.group = value;
              _organizeChanged();
            },
            child: Container(
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: selected
                    ? (palette.eink ? palette.ink : moyiGold)
                    : (palette.eink ? palette.soft : moyiDarkCardFill),
                borderRadius: BorderRadius.circular(ShelfTokens.radiusChip),
                border: palette.eink && !selected
                    ? Border.all(color: palette.line)
                    : null,
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: ShelfTokens.subtitle,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? (palette.eink ? palette.canvas : Colors.black)
                      : (palette.eink ? palette.ink : moyiBodyOnDark),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 编辑态顶部操作栏（by1.xml）：全选 / 已选择 N 本 / 完成。
  Widget _editBar(HomePalette palette) {
    return Container(
      height: ShelfTokens.editBarHeight,
      padding: const EdgeInsets.symmetric(horizontal: ShelfTokens.spaceS),
      decoration: BoxDecoration(
        color: palette.eink ? palette.canvas : Colors.transparent,
        border: Border(
          bottom: BorderSide(
            color: palette.eink ? palette.line : moyiDarkCardBorder,
            width: 0.5,
          ),
        ),
      ),
      child: Row(
        children: [
          TextButton(
            key: const Key('shelf-select-all'),
            onPressed: _toggleSelectAll,
            style: TextButton.styleFrom(
              foregroundColor: palette.eink ? palette.ink : Colors.white,
              padding: const EdgeInsets.symmetric(
                horizontal: ShelfTokens.spaceM,
              ),
            ),
            child: const Text(
              '全选',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Center(
              child: Text(
                '已选择 ${_selected.length} 本',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: palette.eink ? palette.ink : Colors.white,
                ),
              ),
            ),
          ),
          TextButton(
            key: const Key('shelf-edit-done'),
            onPressed: _exitEdit,
            style: TextButton.styleFrom(
              foregroundColor: palette.eink ? HomePalette.accent : moyiGold,
              padding: const EdgeInsets.symmetric(
                horizontal: ShelfTokens.spaceL,
              ),
            ),
            child: const Text(
              '完成',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  /// 编辑态底功能栏（amb.xml）：每个条目 24dp 图标 + 11sp 文案。
  ///
  /// 官方底栏还有找相似书 / 移动至分组 / 分享为书单 / 加入桌面 / 云同步 /
  /// 导入图书 / 最近删除，这些本地都没有数据源，不伪造入口；
  /// 有数据支撑的只有「移出书架」（可撤销故直接执行）。
  Widget _editBottomBar(HomePalette palette) {
    return _SlideUp(
      child: RepaintBoundary(
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: palette.eink ? palette.surface : moyiSheetFillNow,
            border: Border(
              top: BorderSide(
                color: palette.eink ? palette.line : moyiDarkCardBorder,
                width: 0.6,
              ),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(
                  alpha: palette.dark ? 0.28 : 0.05,
                ),
                blurRadius: 16,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: ShelfTokens.spaceL,
                vertical: ShelfTokens.spaceXS,
              ),
              child: Row(
                children: [
                  _BottomAction(
                    key: const Key('shelf-remove-action'),
                    icon: LucideIcons.bookmark_x,
                    label: '移出书架',
                    color: palette.eink ? palette.ink : Colors.white,
                    onTap: _selected.isEmpty ? null : _removeFromShelf,
                  ),
                  const Spacer(),
                  _BottomAction(
                    key: const Key('shelf-pin-action'),
                    icon: LucideIcons.pin,
                    label: _allSelectedPinned ? '取消置顶' : '置顶',
                    color: palette.eink ? palette.ink : Colors.white,
                    onTap: _selected.isEmpty ? null : _togglePinSelected,
                  ),
                  const SizedBox(width: 24),
                  _BottomAction(
                    key: const Key('shelf-move-group-action'),
                    icon: LucideIcons.folder,
                    label: '移动至分组',
                    color: palette.eink ? palette.ink : Colors.white,
                    onTap: _selected.isEmpty ? null : _moveSelectedToGroup,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
