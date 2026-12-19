part of 'library_page.dart';

/// 书架页的动作部分：页头、更多菜单、编辑栏共用的动作，以及打开书籍与
/// 移出书架 / 删除历史。原来都写在 `library_page.dart` 的状态类里，把那个
/// 文件推过了行数预算，按职责挪到这里。
mixin _LibraryPageActions on _LibraryPageStateBase {
  // 整理弹层在 library_shelf_organize.dart 实现，菜单在这里分发。
  Future<void> _openSortSheet();
  Future<void> _openFilterSheet();
  Future<void> _openGroupSheet();
  Future<void> _confirmClearSection();
  bool _matchesOrganize(_ShelfEntry entry);

  void _selectTab(int tab) {
    if (tab == _tab) return;
    setState(() {
      _tab = tab;
      // 编辑态与选中集合属于当前 tab，切 tab 时回到浏览态。
      _editing = false;
      _selected.clear();
      _entered.clear();
      _pager.reset();
      _invalidateVisibleEntries();
    });
    if (tab == 0) unawaited(_refreshUpdates());
  }

  /// 影视 tab 的来源分流（'' = 全部）。
  void _selectFilmSource(String source) {
    if (source == _filmSource) return;
    setState(() {
      _filmSource = source;
      _selected.clear();
      _entered.clear();
      _pager.reset();
      _invalidateVisibleEntries();
    });
  }

  Future<void> _setLayout(BookshelfLayout layout) async {
    if (layout == _layout) return;
    final generation = ++_layoutGeneration;
    setState(() {
      _layout = layout;
      // 版式切换后入场动画重播一次（新视图首屏），滚动回看仍不重放。
      _entered.clear();
    });
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!await preferences.setInt(_bookshelfLayoutPreference, layout.index)) {
        throw StateError('Bookshelf layout was not saved');
      }
    } catch (_) {
      if (mounted && generation == _layoutGeneration) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('布局已更新，但未能保存')));
      }
    }
  }

  void _handleMenu(_MenuAction action) {
    final layout = action.layout;
    if (layout != null) {
      _setLayout(layout);
      return;
    }
    if (action == _MenuAction.importBook) {
      unawaited(_importLocalBooks(folder: false));
      return;
    }
    if (action == _MenuAction.importFolder) {
      unawaited(_importLocalBooks(folder: true));
      return;
    }
    if (action == _MenuAction.sortShelf) {
      unawaited(_openSortSheet());
      return;
    }
    if (action == _MenuAction.filterShelf) {
      unawaited(_openFilterSheet());
      return;
    }
    if (action == _MenuAction.groupShelf) {
      unawaited(_openGroupSheet());
      return;
    }
    if (action == _MenuAction.editShelf) {
      _enterEdit();
      return;
    }
    if (action == _MenuAction.clearSection) {
      unawaited(_confirmClearSection());
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CachedBooksPage()),
    );
  }

  /// 导入本地图书：多选文件或扫描文件夹批量导入（上游
  /// pickBookFiles/_runBatchImport），逐本入架、失败逐本记账，
  /// 一本坏不拖垮整批；同名已导入的跳过不双卡。
  Future<void> _importLocalBooks({required bool folder}) async {
    if (_importingBook) return;
    setState(() => _importingBook = true);
    try {
      final outcome = await ImportedBookStore.instance.pickAndImportMany(
        folder: folder,
      );
      if (outcome == null || !mounted) return;
      for (final book in outcome.imported) {
        await ShelfStore.instance.add(book.toMediaItem());
      }
      if (!mounted) return;
      _load();
      final parts = <String>[
        if (outcome.imported.isNotEmpty) '已导入 ${outcome.imported.length} 本',
        if (outcome.skipped.isNotEmpty) '跳过 ${outcome.skipped.length} 本',
        if (outcome.failures.isNotEmpty) '失败 ${outcome.failures.length} 本',
      ];
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(parts.isEmpty ? '没有可导入的图书' : parts.join('，'))),
      );
    } catch (e) {
      if (mounted) {
        final message = switch (e) {
          FormatException() => e.message,
          PlatformException() => e.message ?? '文件选择器未就绪，请重试',
          _ => '请重试',
        };
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('导入失败：$message')));
      }
    } finally {
      if (mounted) setState(() => _importingBook = false);
    }
  }

  void _openSearch() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const SearchPage()),
    );
  }

  /// 书架页顶部的「正在打开」细提示：点下去立刻出现，打开结束自己消失。
  Widget _openingIndicator() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        children: [
          SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(moyiGold),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '正在打开《${_openingTitle ?? ''}》…',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: moyiMutedOnDark, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  /// 演员库收藏的引用（`local:<vodId>` / `code:<番号>`）；不是演员库条目返回 null。
  ///
  /// 新版本写入时 source 带 `actress:` 前缀；更早的收藏只剩
  /// `id = code:<番号>`，这里两种都认，不让老条目掉到别的详情链上。
  String? _actressRefOf(MediaItem item) {
    if (!isActressShelfItem(item)) return null;
    final source = item.source.trim();
    if (source.startsWith('actress:')) {
      final ref = source.substring('actress:'.length).trim();
      if (ref.isNotEmpty) return ref;
    }
    final id = item.id.trim();
    if (id.startsWith('actress:')) {
      final ref = id.substring('actress:'.length).trim();
      // 老自动入架记录 id 是历史键 actress:work:<vodId/番号>：
      // 归一 local:<原 id> 回本地库拿数据库播放链接，不许
      // 解析成番号 WORK:<…> 去在线站重搜被盾拦。
      if (ref.toLowerCase().startsWith('work:')) {
        return ShelfStore.normalizeActressShelfId(id);
      }
      if (ref.isNotEmpty) return ref;
    }
    if (id.toLowerCase().startsWith('code:work:')) {
      return ShelfStore.normalizeActressShelfId(id);
    }
    if (id.startsWith('code:') || id.startsWith('local:')) return id;
    return null;
  }

  /// 优先用缓存续读；未命中时保留离线阅读与详情页加载入口。
  ///
  /// 外层只负责「打开中」状态与防连点：点下去立刻出一条进度提示，
  /// 真要做的活（判分区、取目录、跳页）都在 [_openResolved] 里。
  Future<void> _open(MediaItem item, {bool importedResume = false}) async {
    if (_openingItemId == item.id) return;
    if (mounted) {
      setState(() {
        _openingItemId = item.id;
        _openingTitle = item.title;
      });
    }
    try {
      await _openResolved(item, importedResume: importedResume);
    } finally {
      _openingItemId = null;
      _openingTitle = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _openResolved(
    MediaItem item, {
    bool importedResume = false,
  }) async {
    // 先定分区：书架分 tab 和这里走哪条详情链用同一份判据，避免「影视
    // 条目被当书打开」这种错位（旧版本存的条目 kind / source 经常残缺）。
    final section = shelfSectionOf(item);

    // 站内条目（任何内置源加进来的书/漫画/听书）统一走这条：站 id 与书目
    // id 由 engineItemRef 兜底解析，老条目丢了 seriesId 也照样能开。
    // 演员库追剧条目（source = actress:local:<vodId> / actress:code:<番号>，
    // 老条目只有 id = code:<番号> / local:<vodId>）：点开回演员库那一页，
    // 续播走页内同一套播放历史——书架不另起一套播放器，两个面的进度才
    // 不会各记各的。
    final actressRef = _actressRefOf(item);
    if (actressRef != null) {
      // 书架保存的播放线路带进详情：本地直链首选、其次原
      // 来源原线路，在线只作备选。
      final savedRoute = item.playRouteId.isEmpty && item.playRouteUrl.isEmpty
          ? null
          : PlayRouteRecord(
              origin:
                  playRouteOriginFromWire(item.playRouteOrigin) ??
                  classifyPlayRouteOrigin(
                    routeId: item.playRouteId,
                    source: item.source,
                  ),
              routeId: normalizePlayRouteId(item.playRouteId),
              label: item.playRouteLabel,
              // 保存的实际链接带进详情直接播，不重新搜索。
              url: item.playRouteUrl,
              headers: item.playRouteHeaders,
              episodeId: item.episodeId ?? '',
            );
      final page = actressRef.startsWith('local:')
          ? ActressWorkDetailPage.local(
              vodId: actressRef.substring('local:'.length),
              title: item.title,
              poster: item.cover,
              fallback: ActressLibraryDbFallback.shared,
              repository: XiuxianAppRepository.shared,
              savedRoute: savedRoute,
            )
          : ActressWorkDetailPage.byCode(
              code: actressRef.startsWith('code:')
                  ? actressRef.substring('code:'.length)
                  : actressRef,
              title: item.title,
              poster: item.cover,
              fallback: ActressLibraryDbFallback.shared,
              repository: XiuxianAppRepository.shared,
              savedRoute: savedRoute,
            );
      await Navigator.push(
        context,
        MaterialPageRoute<void>(builder: (_) => page),
      );
      return;
    }
    final engineRef = engineItemRef(item);
    if (engineRef != null) {
      // 站内条目（影视 / 小说 / 漫画 / 听书）统一走站内播放链。
      // 带上分区声明的形态：小说 tab 进阅读器、漫画 tab 进看图、听书 tab
      // 进听书播放器——不再只靠站方第一条集数的地址形态去猜（猜成 video
      // 就会被送进视频内核，书架里点开就是黑屏 / 打不开）。
      await openEngineShelfItem(
        context,
        item,
        ref: engineRef,
        preferKind: shelfOpenKindOf(section),
      );
      return;
    }
    if (section == ShelfSection.drama) {
      // 短剧历史/追剧：进详情页内播，记忆播放续集数+位置。
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) =>
              DetailPage(item: item, readerStore: widget.readerStore),
        ),
      );
      return;
    }
    if (section == ShelfSection.film) {
      // 旧版本存的影视收藏：id 是站点自带地址（hiker://… / 播放页链接）
      // 或一条认不出来源的片子。以前这里直接往下走，就掉进书籍详情页，
      // 拿番号去请求书城接口，用户看到「简介加载失败 / 该书不存在或已
      // 停止合作」。现在这一支只走影视兜底，认得出就播，认不出明说。
      await openOrphanedVideoShelfItem(context, item);
      return;
    }
    if (ImportedBookStore.isLocalBookId(item.id)) {
      await _openLocalBook(item);
      return;
    }
    final preferences = BookOpenPreferences.instance;
    await preferences.load();
    if (!mounted) return;
    if ((importedResume || preferences.shelfDirectReader.value) &&
        await openRecentBook(
          context,
          item,
          cache: widget.cacheStore,
          readerStore: widget.readerStore,
          directoryLoader: widget.directoryLoader,
        )) {
      return;
    }
    if (!mounted) return;
    // 离线直读只对小说有意义：只有小说有章节缓存。漫画/听书/影视在这里
    // 会先白探一次网络状态、再空跑一遍缓存查询，纯白等（点开慢的一环）。
    if (section == ShelfSection.novel) {
      if (await _openCached(item)) return;
    }
    if (!mounted) return;
    if (importedResume) {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => DetailPage(
            item: item,
            readerStore: widget.readerStore,
            autoOpenReader: true,
          ),
        ),
      );
      return;
    }
    await openBookDetail(context, item, entry: BookOpenEntry.shelf);
  }

  Future<void> _openLocalBook(MediaItem item) async {
    final store = ImportedBookStore.instance;
    final book = await store.book(item.id);
    if (!mounted) return;
    if (book == null || book.chapters.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('本地书籍文件不可用')));
      return;
    }
    final readerStore = widget.readerStore ?? LibraryStore.instance;
    Map<String, dynamic>? saved;
    try {
      saved = await ReaderHistory(readerStore).load(book.id);
    } catch (_) {}
    if (!mounted) return;
    var startIndex = book.chapters.indexWhere(
      (chapter) => chapter.itemId == saved?['chapterId']?.toString(),
    );
    if (startIndex < 0) {
      final episode = num.tryParse(saved?['episode']?.toString() ?? '');
      startIndex = episode != null && episode.isFinite
          ? episode.toInt().clamp(0, book.chapters.length - 1).toInt()
          : 0;
    }
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => ReaderPage(
          bookId: book.id,
          title: book.title,
          chapters: book.chapters,
          startIndex: startIndex,
          localOnly: true,
          readerStore: readerStore,
          chapterLoader: (chapter) =>
              store.chapterText(book.id, chapter.itemId),
        ),
      ),
    );
  }

  /// 离线直读：只有小说有章节缓存，且必须在无网时才抢在详情页前面。
  Future<bool> _openCached(MediaItem item) async {
    final cache = widget.cacheStore ?? ChapterCacheStore.instance;
    final book = await cachedBookForOfflineOpen(
      item,
      cache: cache,
      connectivity: await (widget.connectivity ?? currentConnectivity)(),
    );
    if (book == null || !mounted) return false;
    return openCachedBook(
      context,
      book: book,
      cache: cache,
      readerStore: widget.readerStore,
    );
  }

  /// 空书架上的「查看离线缓存」入口：书架空不等于本地没内容。
  void _openCachedBooks() => Navigator.push(
    context,
    MaterialPageRoute<void>(builder: (_) => const CachedBooksPage()),
  );

  /// 影视 tab 里的来源分组（按条目出现顺序，去重）。
  List<String> get _filmSources {
    final seen = <String>{};
    final out = <String>[];
    for (final entry in _films) {
      final name = shelfFilmSourceOf(entry.item);
      if (seen.add(name)) out.add(name);
    }
    return out;
  }

  /// 当前 tab 可见条目（全量，非翻页窗口）：排序+筛选+同键去重
  /// 后缓存，数据代次/tab/来源不变时多处调用共用同一份，
  /// 不再每帧全量重排。全选/清空作用于全量，不只已放行窗口。
  List<_ShelfEntry> get _visibleEntries {
    final key = '$_dataGeneration|$_tab|$_filmSource';
    final cached = _visibleCache;
    if (cached != null && _visibleCacheKey == key) return cached;
    final sorted = switch (_tab) {
      1 => _sortShelf(_comics),
      2 => _sortShelf(_audios),
      3 => _sortShelf(_dramas),
      4 => _sortShelf([
        for (final entry in _films)
          if (_filmSource.isEmpty ||
              shelfFilmSourceOf(entry.item) == _filmSource)
            entry,
      ]),
      _ => _sortShelf(_novels),
    };
    final entries = [
      for (final entry in dedupeShelfEntries(sorted, (e) => e.selectionKey))
        if (_matchesOrganize(entry)) entry,
    ];
    _visibleCacheKey = key;
    _visibleCache = entries;
    return entries;
  }

  bool get _allSelected {
    final entries = _visibleEntries;
    return entries.isNotEmpty &&
        entries.every((entry) => _selected.contains(entry.selectionKey));
  }

  void _toggleSelected(_ShelfEntry entry) {
    setState(() {
      if (!_selected.add(entry.selectionKey)) {
        _selected.remove(entry.selectionKey);
      }
    });
  }

  void _toggleSelectAll() {
    final entries = _visibleEntries;
    final keys = [for (final entry in entries) entry.selectionKey];
    final allSelected = _allSelected;
    setState(() {
      // 取消只作用于当前可见条目：筛选态下不悄悄清掉看不见的选择。
      if (allSelected) {
        _selected.removeAll(keys);
      } else {
        _selected.addAll(keys);
      }
    });
  }

  void _enterEdit([_ShelfEntry? entry]) {
    setState(() {
      _editing = true;
      if (entry != null) _selected.add(entry.selectionKey);
    });
  }

  void _exitEdit() {
    setState(() {
      _editing = false;
      _selected.clear();
    });
  }

  /// 非编辑态长按条目：触感反馈后进编辑态并选中该项。
  void _longPress(_ShelfEntry entry) {
    HapticFeedback.mediumImpact();
    _enterEdit(entry);
  }

  /// 三个书架 tab 的「移出书架」：只把条目移出本地收藏库，阅读历史保留。
  ///
  /// 决策：可逆操作勿扰——移出书架有 4s 撤销窗口，直接执行，不再弹确认
  /// 对话框（原对话框的「阅读记录会保留」说明挪进 SnackBar 语义里）。
  Future<void> _removeFromShelf() async {
    final current = switch (_tab) {
      1 => _comics,
      2 => _audios,
      3 => _dramas,
      4 => _films,
      _ => _novels,
    };
    final selected = [
      for (final entry in current)
        if (_selected.contains(entry.selectionKey)) entry,
    ];
    if (selected.isEmpty) return;
    // 撤销要按原 addedAt 恢复：移出前把 ShelfRecord 快照留在闭包里。
    final records = [
      for (final entry in selected)
        ShelfRecord(
          item: entry.item,
          addedAt: DateTime.fromMillisecondsSinceEpoch(entry.addedAt),
        ),
    ];
    final keys = [for (final entry in selected) ShelfStore.keyOf(entry.item)];
    final localBooks = [
      for (final entry in selected)
        if (ImportedBookStore.isLocalBookId(entry.item.id)) entry.item.id,
    ];
    final removed = {for (final entry in selected) entry.selectionKey};
    // The list is updated before the write lands: leaving the selection on
    // screen until the disk round trip finishes reads as a dead button.
    _exitEdit();
    setState(() {
      _dataGeneration++;
      _invalidateVisibleEntries();
      final kept = [
        for (final entry in current)
          if (!removed.contains(entry.selectionKey)) entry,
      ];
      switch (_tab) {
        case 1:
          _comics = kept;
        case 2:
          _audios = kept;
        case 3:
          _dramas = kept;
        case 4:
          _films = kept;
        default:
          _novels = kept;
      }
    });
    try {
      await ShelfStore.instance.removeKeys(keys);
      for (final id in localBooks) {
        try {
          await ImportedBookStore.instance.deleteBook(id);
        } catch (_) {}
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('移出书架失败，请重试')));
        // A failed write means the optimistic list was wrong: reload it.
        _load();
      }
      return;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已移出 ${selected.length} 本，阅读记录会保留'),
        duration: const Duration(seconds: 4),
        // 带 action 的 SnackBar 默认 persist，duration 不生效，撤销条会挂在根
        // messenger 上跨页常驻（#211）；读屏时仍保留，好让用户够得到撤销。
        persist: MediaQuery.accessibleNavigationOf(context),
        action: SnackBarAction(
          key: const Key('shelf-undo-button'),
          label: '撤销',
          onPressed: () => _undoRemove(records),
        ),
      ),
    );
  }

  /// 撤销移出：按原 addedAt 写回。仅内存级——进程死亡即失效（SnackBar 已
  /// 过期），诚实不做伪恢复。
  Future<void> _undoRemove(List<ShelfRecord> records) async {
    try {
      await ShelfStore.instance.restoreAll(records);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('撤销失败，请重新添加')));
        // 恢复失败意味着乐观列表可能与磁盘不一致：回真。
        _load();
      }
    }
  }
}
