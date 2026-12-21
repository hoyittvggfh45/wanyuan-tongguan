part of '../comic_reader_page.dart';

/// 漫画阅读器的会话逻辑：章节加载、位置记录、阅读时长与章节跳转。
///
/// 从 `comic_reader_page.dart` 拆出的 part，和 `reader_page.dart` 的
/// `reader/reader_page_progress.dart` 同一组织方式：这里只搬代码，行为不变。
extension _ComicReaderSession on _ComicReaderPageState {
  /// 记住目录，让「最近阅读/书架」下次能跳过详情页直接进漫画。
  ///
  /// 写入失败不影响阅读：拿不到目录最多是下次仍走详情页。
  Future<void> _rememberCatalogue() async {
    try {
      final store = widget.cache ?? ChapterCacheStore.instance;
      await store.saveBook(
        CachedBook(
          id: widget.bookId,
          title: widget.title,
          cover: widget.cover,
          chapters: widget.chapters,
        ),
      );
    } catch (_) {
      // 缓存不可写时保持原有入口。
    }
  }

  Future<void> _loadChapter() async {
    if (widget.chapters.isEmpty) return;
    final generation = ++_loadGeneration;
    final chapter = _chapter;
    _saveTimer?.cancel();
    ++_restoreTicket;
    // 换章后由新的 PageController(initialPage) 决定翻页起点。
    _pageController?.dispose();
    _pageController = null;
    _setState(() {
      _loading = true;
      _error = null;
      _progressReady = false;
      _restoring = true;
      _sessionActive = false;
      _images = const [];
      _ratios = const [];
      _readyImages.clear();
      _precachedPages.clear();
      _layout = null;
      _restoreAnchor = null;
      _visiblePage = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    // Serialized history reads also wait for the departing reader's save.
    final history = _history.load(widget.bookId).catchError((Object _) => null);
    try {
      _imageRequest?.cancel();
      // 近章尾预取过下一章就直接用那份结果（可能还在飞，await 同一份）；
      // 预取失败/为空不报错，落到下面正常请求兜底重拉一次。
      List<ComicImage>? images;
      if (_prefetchChapterIndex == _chapterIndex &&
          _nextChapterPrefetch != null) {
        final prefetch = _nextChapterPrefetch!;
        _nextChapterPrefetch = null;
        _prefetchChapterIndex = null;
        _prefetchRequest = null;
        images = await prefetch;
        if (!mounted || generation != _loadGeneration) return;
        if (images != null && images.isEmpty) images = null;
      } else {
        _cancelPrefetch();
      }
      if (images == null) {
        final request = _imageRequest = BackendRequest();
        images = await _requestChapterImages(chapter, request);
      }
      if (!mounted || generation != _loadGeneration) return;
      final chapterImages = images;
      if (chapterImages.isEmpty) {
        throw const ApiException('本章暂无可阅读图片');
      }
      final saved = await history;
      if (!mounted || generation != _loadGeneration) return;
      var position = 0.0;
      if (saved?['chapterId']?.toString() == chapter.itemId &&
          saved?['positionUnit'] == 'comic-page') {
        final value = saved?['position'];
        if (value is num && value.isFinite) {
          position = value.toDouble().clamp(
            0.0,
            chapterImages.length.toDouble(),
          );
        }
      }
      _setState(() {
        _images = List.unmodifiable(chapterImages);
        _ratios = chapterImages.map(_initialRatio).toList();
        _restoreAnchor = position;
        _lastPosition = position;
        _visiblePage = position.floor().clamp(0, chapterImages.length - 1);
        ++_layoutRevision;
        _loading = false;
      });
      _precacheNeighbors(_visiblePage);
      _maybePrefetchNextChapter();
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      _setState(() {
        _error = userFacingError(error);
        _loading = false;
      });
    }
  }

  /// 一章的图片列表请求：正常加载与下一章预取共用同一条路。
  Future<List<ComicImage>> _requestChapterImages(
    Chapter chapter,
    BackendRequest request,
  ) => _api.withCancellation(request, () async {
    final loader = widget.chapterLoader;
    if (loader != null) return loader(chapter);
    return _api.comicImages(chapter.itemId, bookId: widget.bookId);
  });

  bool get _hasFollowingChapter => _chapterIndex + 1 < widget.chapters.length;

  /// 是否已读到近章尾（最后 3 页内）：此时预取下一章，
  /// 切章时不用再等一轮列表请求。
  bool _isNearEnd(int page) => _images.isNotEmpty && page >= _images.length - 3;

  void _cancelPrefetch() {
    _prefetchRequest?.cancel();
    _prefetchRequest = null;
    _nextChapterPrefetch = null;
    _prefetchChapterIndex = null;
  }

  /// 预取下一章图片列表并暖好其前两页图。失败静默吞掉存 null，
  /// 切章时由 [_loadChapter] 正常请求兜底，预取绝不把错误带上屏。
  void _maybePrefetchNextChapter() {
    if (!_hasFollowingChapter || _images.isEmpty) return;
    if (!_isNearEnd(_visiblePage)) return;
    final nextIndex = _chapterIndex + 1;
    if (_prefetchChapterIndex == nextIndex && _nextChapterPrefetch != null) {
      return;
    }
    _cancelPrefetch();
    final request = _prefetchRequest = BackendRequest();
    _prefetchChapterIndex = nextIndex;
    _nextChapterPrefetch = () async {
      try {
        final images = await _requestChapterImages(
          widget.chapters[nextIndex],
          request,
        );
        if (images.isEmpty) return null;
        if (mounted && _prefetchChapterIndex == nextIndex) {
          for (final image in images.take(2)) {
            _precacheImage(image);
          }
        }
        return images;
      } catch (_) {
        return null;
      }
    }();
  }

  void _precacheImage(ComicImage image) {
    if (!mounted) return;
    final base =
        widget.imageProviderFactory?.call(image) ??
        defaultComicImageProvider(image);
    // 与图块同一包装，预加载才命中同一份内存缓存条目。
    final provider = einkModeNotifier.value ? EinkImageProvider(base) : base;
    unawaited(
      precacheImage(provider, context, onError: (_, _) {}).catchError((_) {}),
    );
  }

  /// 预加载当前页前后各两页：翻页卷页露出邻页、条漫下滑时图已在
  /// 内存缓存里，不再白屏等解码。只进内存缓存，不落盘（能力 URL）。
  void _precacheNeighbors(int center) {
    if (_images.isEmpty) return;
    for (var offset = -2; offset <= 2; offset++) {
      if (offset == 0) continue;
      final index = center + offset;
      if (index < 0 || index >= _images.length) continue;
      if (!_precachedPages.add(index)) continue;
      _precacheImage(_images[index]);
    }
  }

  String get _comicModeKey => ComicReadingMode.keyForBook(widget.bookId);

  ComicReadingMode get _readingMode =>
      _pagedMode ? ComicReadingMode.paged : ComicReadingMode.strip;

  /// 读回阅读模式：本书存过用本书的，没存过用全局默认，都没有条漫。
  /// 偏好回来得比首章慢时只在用户还没手动切换过的前提下套用，
  /// 套用时保持当前页不变。
  Future<void> _loadReadingModes() async {
    if (_readingModesReady) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      final mode =
          ComicReadingMode.parse(preferences.getString(_comicModeKey)) ??
          ComicReadingMode.parse(
            preferences.getString(ComicReadingMode.defaultKey),
          );
      _readingModesReady = true;
      if (!mounted || mode == null || _modeTouched) return;
      if (mode.isPaged != _pagedMode) {
        _changeReadingMode(mode, persist: false);
      }
    } catch (_) {
      _readingModesReady = true;
      // 偏好不可读时保持条漫默认，不影响阅读。
    }
  }

  Future<void> _saveReadingMode() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_comicModeKey, _readingMode.storageValue);
      await preferences.setString(
        ComicReadingMode.defaultKey,
        _readingMode.storageValue,
      );
    } catch (_) {
      // 存不下最多下次仍是默认模式。
    }
  }

  static double _initialRatio(ComicImage image) {
    final width = image.width;
    final height = image.height;
    return width != null && height != null && width > 0 && height > 0
        ? (width / height).clamp(0.01, 20.0)
        : 2 / 3;
  }

  double _logicalPosition() {
    if (_pagedMode) {
      final controller = _pageController;
      if (controller != null && controller.hasClients) {
        final page = controller.page;
        if (page != null && page.isFinite) return page.roundToDouble();
      }
      return _lastPosition;
    }
    if (_layout == null || !_scroll.hasClients) return _lastPosition;
    final scroll = _scroll.position;
    if (scroll.hasContentDimensions &&
        scroll.maxScrollExtent > 0 &&
        scroll.pixels >= scroll.maxScrollExtent - 1 &&
        _readyImages.contains(_images.length - 1)) {
      return _images.length.toDouble();
    }
    return _layout!.positionAtOffset(scroll.pixels);
  }

  void _updateImageSize(int generation, int index, int width, int height) {
    if (!mounted || generation != _loadGeneration || index >= _images.length) {
      return;
    }
    _readyImages.add(index);
    final ratio = (width / height).clamp(0.01, 20.0);
    if ((_ratios[index] - ratio).abs() > 0.0001) {
      // Capture against the layout that is on screen, before changing heights.
      _restoreAnchor ??= _logicalPosition();
      _restoring = true;
      _setState(() {
        _ratios[index] = ratio;
        ++_layoutRevision;
      });
    } else {
      _recordVisiblePosition();
    }
  }

  void _imageFailed(int generation, int index) {
    if (!mounted || generation != _loadGeneration) return;
    _readyImages.remove(index);
    if (_visiblePage == index) {
      _settleReadTime();
      _sessionActive = false;
    }
  }

  ComicPageLayout _layoutFor(double width) {
    if (_layout != null &&
        _layoutWidth == width &&
        _builtLayoutRevision == _layoutRevision) {
      return _layout!;
    }
    _restoreAnchor ??= _logicalPosition();
    _restoring = true;
    _layout = ComicPageLayout(
      _ratios.map((ratio) => (width / ratio).clamp(96.0, width * 100)),
    );
    _layoutWidth = width;
    _builtLayoutRevision = _layoutRevision;
    _scheduleRestore();
    return _layout!;
  }

  /// 首帧后完成位置恢复。
  ///
  /// 条漫模式依赖滚动偏移，翻页模式由 [PageController.initialPage] 定位，
  /// 只需解除 [_restoring] 让同一套进度记录逻辑接管。
  void _scheduleRestore() {
    final generation = _loadGeneration;
    final ticket = ++_restoreTicket;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _loadGeneration ||
          ticket != _restoreTicket) {
        return;
      }
      if (_pagedMode) {
        final controller = _pageController;
        if (controller == null || !controller.hasClients) return;
        _restoring = false;
        _recordVisiblePosition();
        return;
      }
      if (!_scroll.hasClients || _layout == null) return;
      final anchor = _restoreAnchor ?? 0;
      _restoreAnchor = null;
      _scroll.jumpTo(
        _layout!
            .offsetForPosition(anchor)
            .clamp(0.0, _scroll.position.maxScrollExtent),
      );
      _restoring = false;
      _recordVisiblePosition();
    });
  }

  void _recordVisiblePosition() {
    if (_restoring || _images.isEmpty) return;
    if (!_pagedMode && !_scroll.hasClients) return;
    final position = _logicalPosition();
    final page = position.floor().clamp(0, _images.length - 1);
    if (_visiblePage != page) {
      _setState(() => _visiblePage = page);
      _precacheNeighbors(page);
      _maybePrefetchNextChapter();
    }
    if (!_readyImages.contains(page)) {
      _settleReadTime();
      _sessionActive = false;
      return;
    }
    _lastPosition = position;
    final firstDisplay = !_progressReady;
    _progressReady = true;
    _startReadTime();
    if (firstDisplay) unawaited(_saveProgress(createHistory: true));
  }

  void _onScroll() {
    _saveTimer?.cancel();
    if (_restoring) return;
    _recordVisiblePosition();
    if (!_progressReady) return;
    _saveTimer = Timer(const Duration(milliseconds: 500), () {
      _settleReadTime();
      unawaited(_saveProgress());
    });
  }

  /// 翻页模式的位置回调：与滚动模式共用同一套记录/保存路径。
  void _onPageChanged(int page) {
    if (_visiblePage != page) {
      _setState(() => _visiblePage = page);
      _precacheNeighbors(page);
      _maybePrefetchNextChapter();
    }
    if (_restoring) return;
    _recordVisiblePosition();
    if (!_progressReady) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), () {
      _settleReadTime();
      unawaited(_saveProgress());
    });
  }

  int _currentPageIndex() {
    if (_images.isEmpty) return 0;
    return _logicalPosition().floor().clamp(0, _images.length - 1).toInt();
  }

  /// 条漫/翻页模式互切，当前页保持不变，并记下偏好。
  void _togglePagedMode() {
    _modeTouched = true;
    _changeReadingMode(
      _pagedMode ? ComicReadingMode.strip : ComicReadingMode.paged,
    );
  }

  void _changeReadingMode(ComicReadingMode mode, {bool persist = true}) {
    if (mode.isPaged == _pagedMode) {
      if (persist) unawaited(_saveReadingMode());
      return;
    }
    final paged = mode.isPaged;
    if (_loading || _images.isEmpty) {
      // 章节还没到（多半是偏好读回套用）：只记模式，不建控制器，
      // 免得 initialPage=0 盖掉随后恢复的阅读页；图到后视口按
      // _visiblePage 建控制器。
      _setState(() => _pagedMode = paged);
      if (persist) unawaited(_saveReadingMode());
      return;
    }
    final page = _currentPageIndex();
    final stale = _pageController;
    _setState(() {
      _pagedMode = paged;
      if (paged) {
        _visiblePage = page;
        if (_readyImages.contains(page)) _lastPosition = page.toDouble();
        _restoring = false;
        _pageController = PageController(initialPage: page, keepPage: false);
      } else {
        _pageController = null;
        _restoreAnchor = page.toDouble();
        _restoring = true;
      }
    });
    stale?.dispose();
    if (!paged) {
      // 布局可能命中缓存，不会自动排队恢复回调，这里显式回到当前页。
      _scheduleRestore();
    }
    _precacheNeighbors(page);
    if (persist) unawaited(_saveReadingMode());
  }

  void _startReadTime() {
    if (_appActive &&
        _progressReady &&
        !_sessionActive &&
        _readyImages.contains(_visiblePage)) {
      _readStart = DateTime.now();
      _sessionActive = true;
    }
  }

  void _settleReadTime() {
    if (!_sessionActive) return;
    final now = DateTime.now();
    final seconds = now.difference(_readStart).inMilliseconds / 1000;
    _readStart = now;
    if (seconds >= 1) {
      unawaited(
        _readerStore
            .accumulateReadTime(widget.bookId, 'manga', seconds)
            .catchError((Object _) {}),
      );
      // 阅读时长只记进阅读统计；修为记账已随 2026-11-29
      // 燃料更换摘除（修为只来自游戏爆女优入库）。
    }
  }

  Future<void> _saveProgress({bool createHistory = false}) async {
    if (!_progressReady || _images.isEmpty) return;
    // Only a successfully displayed image advances the durable position.
    // _logicalPosition falls back to _lastPosition when no controller is
    // attached, and _lastPosition itself only moves on displayed pages.
    if (!_restoring) {
      final position = _logicalPosition();
      final page = position.floor().clamp(0, _images.length - 1);
      if (_readyImages.contains(page)) _lastPosition = position;
    }
    final isLastChapter = _chapterIndex >= widget.chapters.length - 1;
    final pagedLastPage =
        _pagedMode && isLastChapter && _lastPosition >= _images.length - 1;
    final completed =
        pagedLastPage ||
        (isLastChapter &&
            _images.isNotEmpty &&
            _lastPosition / _images.length >= 0.95);
    await _history.save({
      'id': widget.bookId,
      'bookId': widget.bookId,
      'kind': 'manga',
      'title': widget.title,
      'cover': widget.cover,
      'chapterId': _chapter.itemId,
      'episode': _chapterIndex,
      'chapterCount': widget.chapters.length,
      'position': _lastPosition,
      'maxScroll': _images.length.toDouble(),
      'positionUnit': 'comic-page',
      'progress': pagedLastPage
          ? 1.0
          : ((_chapterIndex + _lastPosition / _images.length) /
                    widget.chapters.length)
                .clamp(0.0, 1.0),
      if (completed) 'completed': true,
      'time': DateTime.now().millisecondsSinceEpoch,
    }, createHistory: createHistory);
  }

  void _changeChapter(int index) {
    if (index < 0 ||
        index >= widget.chapters.length ||
        index == _chapterIndex) {
      return;
    }
    _saveTimer?.cancel();
    _settleReadTime();
    unawaited(
      _saveProgress(),
    ); // Snapshot is captured before changing chapters.
    // 读完一章不再加修为（2026-11-29 燃料更换，修为只来自
    // 游戏爆女优入库）。
    _setState(() => _chapterIndex = index);
    unawaited(_loadChapter());
  }

  void _reloadChapter() {
    _settleReadTime();
    unawaited(_saveProgress());
    unawaited(_loadChapter());
  }

  Future<void> _showDirectory() async {
    final selected = await showComicDirectorySheet(
      context: context,
      chapters: widget.chapters,
      currentIndex: _chapterIndex,
    );
    if (mounted && selected != null) _changeChapter(selected);
  }

  Future<void> _showImage(int index) => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => ComicImageViewer(
        image: _images[index],
        pageNumber: index + 1,
        providerFactory: widget.imageProviderFactory,
        aspectRatio: _ratios[index],
      ),
    ),
  );

  PageController _ensurePageController() => _pageController ??= PageController(
    initialPage: _visiblePage,
    keepPage: false,
  );

  void _updateImageSizeForGeneration(int index, int width, int height) =>
      _updateImageSize(_loadGeneration, index, width, height);

  void _imageFailedForGeneration(int index) =>
      _imageFailed(_loadGeneration, index);
}
