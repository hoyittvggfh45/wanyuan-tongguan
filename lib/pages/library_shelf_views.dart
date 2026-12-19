part of 'library_page.dart';

/// 书架页的内容区：空态、宫格 / 双列 / 列表三档版式与点按分发。原来都
/// 写在 `library_page.dart` 的状态类里，把那个文件推过了行数预算，按职责
/// 挪到这里。
mixin _LibraryShelfViews on _LibraryShelfChrome {
  Widget _content(HomePalette palette) {
    final entries = _visibleEntries;
    if (entries.isEmpty && _tabEntryCount > 0 && _organize.hasActiveFilter) {
      // 筛选/分组把列表筛空：明示原因并给清除入口，不装成书架没书。
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ShelfEmptyHint(text: '当前筛选下暂无内容'),
            TextButton(
              key: const Key('shelf-clear-filters-empty'),
              onPressed: () {
                _organize.clearFilters();
                _organizeChanged();
              },
              child: const Text('清除筛选'),
            ),
          ],
        ),
      );
    }
    if (entries.isEmpty) {
      // 空态按 tab 区分：小说为空给「去书城找书 + 查看离线缓存」；
      // 漫画 / 听书为空给一行提示（视频类不进书架，没有收藏空态）。
      if (_tab == 0) {
        return ShelfEmptyState(
          onBrowse: widget.onBrowse,
          onCachedBooks: _openCachedBooks,
        );
      }
      return ShelfEmptyHint(
        text: switch (_tab) {
          1 => '暂无漫画',
          3 => '暂无短剧',
          4 => '暂无影视',
          _ => '暂无听书',
        },
      );
    }
    // 增量翻页：只渲染已放行窗口，滚近尾部/近底逐页放行，
    // 页脚手动加载兜底。总量一页内不出现页脚，行为与旧版一致。
    _pager.syncTotal(entries.length);
    final shown = entries.take(_pager.visibleCount).toList(growable: false);
    _scheduleCoverPrecache(entries);
    final body = switch (_layout) {
      BookshelfLayout.grid => _grid(shown),
      BookshelfLayout.doubleColumn => _doubleGrid(shown),
      BookshelfLayout.list => _list(shown),
    };
    // 版式切换：fade+scale 220ms（无障碍关闭动画时瞬时）。
    final content = AnimatedSwitcher(
      duration: _motionDuration(context, 220),
      switchInCurve: Curves.easeOutCubic,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween(begin: 0.96, end: 1.0).animate(animation),
          child: child,
        ),
      ),
      child: KeyedSubtree(
        key: ValueKey('shelf-content-${_layout.name}'),
        child: body,
      ),
    );
    if (entries.length <= _pager.pageSize) return content;
    return Column(
      children: [
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              final metrics = notification.metrics;
              if (_pager.shouldGrowForScroll(
                metrics.pixels,
                metrics.maxScrollExtent,
              )) {
                _scheduleGrowShelfWindow();
              }
              return false;
            },
            child: content,
          ),
        ),
        _paginationFooter(entries.length),
      ],
    );
  }

  /// 翻页页脚：还有下一页时给手动「加载更多」（自动预取被手势/
  /// 版式挡住时的兜底重试口），放完明示全部，不留假死按钮。
  Widget _paginationFooter(int total) {
    final hasMore = _pager.hasMore;
    return Padding(
      key: const Key('shelf-load-more-footer'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            hasMore
                ? '已显示 ${_pager.visibleCount} / 共 $total 本'
                : '已显示全部 $total 本',
            style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
          ),
          if (hasMore) ...[
            const SizedBox(width: 12),
            TextButton(
              key: const Key('shelf-load-more-button'),
              onPressed: _growShelfWindow,
              child: const Text('加载更多'),
            ),
          ],
        ],
      ),
    );
  }

  /// 建到窗口尾部附近：排程放行下一页（build 期不 setState）。
  /// 内容不满一屏时尾部首帧即建到，靠它逐页续载填满。
  void _maybeGrowForIndex(int index) {
    if (_pager.shouldGrowForIndex(index)) _scheduleGrowShelfWindow();
  }

  void _scheduleGrowShelfWindow() {
    if (_growScheduled || !_pager.hasMore) return;
    _growScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _growScheduled = false;
      if (mounted) _growShelfWindow();
    });
  }

  void _growShelfWindow() {
    if (!_pager.grow()) return;
    setState(() {});
    _scheduleCoverPrecache(_visibleEntries);
  }

  /// 预取下一页封面（至多 24 张、同址去重、失败静默）：滚到时
  /// 封面已在 PosterCache 里，不逐卡闪占位。只预取远程封面，
  /// 本地文件封面建卡时直读不预取。
  void _scheduleCoverPrecache(List<_ShelfEntry> entries) {
    if (_precacheScheduled || !_pager.hasMore) return;
    final start = _pager.visibleCount;
    final urls = <String>[];
    for (final entry in entries.skip(start).take(24)) {
      final cover = entry.item.cover.trim();
      final lower = cover.toLowerCase();
      if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
        continue;
      }
      if (_precachedCovers.add(cover)) urls.add(cover);
    }
    if (urls.isEmpty) return;
    _precacheScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _precacheScheduled = false;
      if (!mounted) return;
      for (final url in urls) {
        unawaited(
          precacheImage(
            CachedNetworkImageProvider(url, cacheManager: PosterCache.instance),
            context,
            onError: (_, _) {},
          ).catchError((_) {}),
        );
      }
    });
  }

  Widget _grid(List<_ShelfEntry> entries) {
    return LayoutBuilder(
      builder: (context, constraints) => GridView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        key: const Key('shelf-grid-view'),
        padding: const EdgeInsets.fromLTRB(
          ShelfTokens.screenPadding,
          ShelfTokens.spaceXS,
          ShelfTokens.screenPadding,
          ShelfTokens.contentBottomInset,
        ),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: isWindowsDesktop
              ? (constraints.maxWidth / 170).floor().clamp(3, 10)
              : ShelfTokens.gridColumns,
          crossAxisSpacing: ShelfTokens.gridSpacing,
          mainAxisSpacing: ShelfTokens.gridRunSpacing,
          childAspectRatio: shelfGridChildAspectRatio(
            context,
            availableWidth: constraints.maxWidth,
            columns: isWindowsDesktop
                ? (constraints.maxWidth / 170).floor().clamp(3, 10)
                : ShelfTokens.gridColumns,
          ),
        ),
        itemCount: entries.length,
        itemBuilder: (context, index) {
          _maybeGrowForIndex(index);
          final entry = entries[index];
          return HomeEntrance(
            index: index,
            animate: index < 6 && _entered.add(index),
            child: BookshelfGridCard(
              key: ValueKey('shelf-grid-${entry.selectionKey}'),
              item: entry.item,
              badgeText: entry.badgeText,
              infoText: entry.infoText,
              editing: _editing,
              selected: _selected.contains(entry.selectionKey),
              onTap: () => _tap(entry),
              onLongPress: () => _longPress(entry),
            ),
          );
        },
      ),
    );
  }

  Widget _doubleGrid(List<_ShelfEntry> entries) {
    return LayoutBuilder(
      builder: (context, constraints) => GridView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        key: const Key('shelf-double-view'),
        padding: const EdgeInsets.fromLTRB(
          ShelfTokens.screenPadding,
          ShelfTokens.spaceXS,
          ShelfTokens.screenPadding,
          ShelfTokens.contentBottomInset,
        ),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          crossAxisSpacing: ShelfTokens.gridSpacing,
          mainAxisSpacing: ShelfTokens.gridSpacing,
          childAspectRatio: shelfDoubleChildAspectRatio(
            context,
            availableWidth: constraints.maxWidth,
          ),
        ),
        itemCount: entries.length,
        itemBuilder: (context, index) {
          _maybeGrowForIndex(index);
          final entry = entries[index];
          return HomeEntrance(
            index: index,
            animate: index < 6 && _entered.add(index),
            child: BookshelfDoubleCard(
              key: ValueKey('shelf-double-${entry.selectionKey}'),
              item: entry.item,
              badgeText: entry.badgeText,
              subtitleText: entry.subtitleText,
              editing: _editing,
              selected: _selected.contains(entry.selectionKey),
              onTap: () => _tap(entry),
              onLongPress: () => _longPress(entry),
            ),
          );
        },
      ),
    );
  }

  Widget _list(List<_ShelfEntry> entries) {
    return ListView.separated(
      physics: const AlwaysScrollableScrollPhysics(),
      key: const Key('shelf-list-view'),
      padding: const EdgeInsets.only(
        top: ShelfTokens.spaceXS,
        bottom: ShelfTokens.contentBottomInset,
      ),
      itemCount: entries.length,
      separatorBuilder: (context, index) {
        final palette = HomePalette.of(context);
        return Divider(
          height: 0.5,
          thickness: 0.5,
          color: palette.eink ? palette.line : moyiDarkCardBorder,
        );
      },
      itemBuilder: (context, index) {
        _maybeGrowForIndex(index);
        final entry = entries[index];
        return HomeEntrance(
          index: index,
          animate: index < 6 && _entered.add(index),
          child: BookshelfListCard(
            key: ValueKey('shelf-list-${entry.selectionKey}'),
            item: entry.item,
            progressText: entry.readingText,
            metaText: entry.metaText,
            progress: entry.progress,
            editing: _editing,
            selected: _selected.contains(entry.selectionKey),
            onTap: () => _tap(entry),
            onLongPress: () => _longPress(entry),
          ),
        );
      },
    );
  }

  void _tap(_ShelfEntry entry) {
    if (_editing) {
      _toggleSelected(entry);
    } else {
      _open(entry.item, importedResume: entry.importedResume);
    }
  }
}
