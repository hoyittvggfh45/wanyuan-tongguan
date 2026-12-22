import 'dart:async';

import '../services/desktop_platform.dart';
// 书架页：官方免费小说书架形态的本地重设计（三 tab + 页头分层 +
// 三档版式 + 编辑态）。设计 token、版式/排序枚举集中在
// lib/widgets/shelf/shelf_design.dart（docs/system_design.md）。
//
// 不伪造能力：分组 / 云同步 / 导入图书 / 最近删除均无数据源，
// 不放占位控件；书架内本地搜索也刻意不做（规模小，筛选胶囊 + 排序 + 顶栏
// 全局搜索已覆盖，详见 system_design.md §2）。被砍掉的官方能力与版式偏好
// key 的语义迁移见
// .agents/notes/implemented/feature/2026-09-20-official-bookshelf.md
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/media_item.dart';
import '../services/book_open_preferences.dart';
import '../services/app_log.dart';
import '../services/book_updates.dart';
import '../services/cover_url_expiry.dart';
import '../services/drama_site_play.dart';
import '../services/drama_sites.dart' show isShortDramaSite;
import '../services/site_id_utils.dart' show adultSiteIdForUnifiedId;
import '../services/chapter_cache_store.dart';
import '../services/connectivity_status.dart';
import '../services/imported_book_store.dart';
import '../services/library_store.dart';
import '../services/history_shelf_sync.dart';
import '../services/media_history_store.dart';
import '../services/nonvideo_play.dart';
import '../services/poster_cache.dart';
import '../services/reader_history.dart';
import '../services/reading_progress.dart';
import '../services/shelf_organize_store.dart';
import '../services/shelf_store.dart';
import '../services/favorite_enrich.dart';
import '../services/film_detail_fill.dart' show resolveFilmCode;
import '../services/source_registry.dart';
import '../services/update_check_gate.dart';
import '../widgets/bookshelf_card.dart';
import '../widgets/home/home_design.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/shelf/shelf_design.dart';
import '../widgets/shelf/shelf_empty.dart';
import '../widgets/shelf/shelf_pagination.dart';
import '../widgets/tab_swipe_area.dart';
import 'cached_book_reader.dart';
import 'cached_books_page.dart';
import 'detail_page.dart';
import 'reader_page.dart';
import 'search_page.dart';

import '../actress/actress_adapter_repository.dart' show XiuxianAppRepository;
import '../actress/actress_library_db.dart' show ActressLibraryDbFallback;
import '../actress/actress_work_detail_page.dart' show ActressWorkDetailPage;
import '../services/play_route_save.dart';

part 'library_page_actions.dart';
part 'library_shelf_chrome.dart';
part 'library_shelf_entry.dart';
part 'library_shelf_organize.dart';
part 'library_shelf_views.dart';
part 'library_shelf_widgets.dart';

/// 版式偏好：0 宫格 / 1 双列 / 2 列表，与 [BookshelfLayout] 的枚举下标一致。
/// 6.0 以前的版本在这里存的是列数 (2..6)，读取时迁移成宫格。
const _bookshelfLayoutPreference = 'bookshelf_layout';

/// 顶栏一级 tab：小说 / 漫画 / 听书 / 短剧 / 影视。音乐 tab
/// 2026-12-17 用户令全删：存量音乐收藏归入不展示的
/// [ShelfSection.music] 桶，不再有入口（数据不硬删）。
const _tabTitles = ['小说', '漫画', '听书', '短剧', '影视'];

/// 音乐条目判据（只作分桶哨兵，无展示入口）：音频 kind 里，
/// 来源站登记的内容分型是音乐的。
bool _isMusicItem(MediaItem item) {
  final source = item.source;
  if (!source.startsWith('engine:')) return false;
  final entry = SourceRegistry.instance.customById(
    source.substring('engine:'.length),
  );
  return entry?.contentType == ContentType.music;
}

enum _MenuAction {
  importBook('导入本地图书（多选）', null, LucideIcons.plus),
  importFolder('扫描文件夹导入', null, LucideIcons.folder_open),
  sortShelf('排序', null, LucideIcons.arrow_up_down),
  filterShelf('筛选', null, LucideIcons.list_filter),
  groupShelf('分组', null, LucideIcons.folder),
  editShelf('编辑书架', null, LucideIcons.pencil),
  switchGrid('切换为宫格', BookshelfLayout.grid, LucideIcons.layout_grid),
  switchDouble('切换为双列', BookshelfLayout.doubleColumn, LucideIcons.columns_2),
  switchList('切换为列表', BookshelfLayout.list, LucideIcons.list),
  cachedBooks('离线缓存', null, LucideIcons.download),
  clearSection('清空本分区', null, LucideIcons.trash);

  const _MenuAction(this.label, this.layout, this.icon);

  final String label;
  final BookshelfLayout? layout;
  final IconData icon;
}

/// 页面动效时长统一入口：无障碍「移除动画」开启时全部退化为瞬时切换。
Duration _motionDuration(BuildContext context, int milliseconds) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : Duration(milliseconds: milliseconds);

/// 书架页：L1 标题栏（tab + 搜索 + 更多；菜单承载版式/清空历史/离线缓存）/
/// L2 工具栏（今日已读 + 版式分段；收藏 tab 为类型筛选 + 版式分段）/
/// L3 内容区（三档版式）+ 编辑态（长按卡片进入，提供全选与移出书架）。
/// 列表数据分别来自 [ShelfStore]（本地加入书架集合，按官方分工拆进
/// 书架与收藏两个 tab）与 [LibraryStore]（阅读历史）。
class LibraryPage extends StatefulWidget {
  /// 空书架上的「去书城找书」要切到首页 tab；由 RootShell 注入，测试里可以为
  /// 空，此时按钮不响应。
  final VoidCallback? onBrowse;

  /// 收藏 tab 空态上的「找短剧」要切到短剧 tab；由 RootShell 注入，测试里
  /// 可以为空，此时按钮不响应。
  final VoidCallback? onFindDrama;

  /// 离线直读要用的三件外部依赖；都缺省走真实实现，注入后测试可完全离线
  /// （与缓存页、详情页的注入同一套路）。
  final ChapterCache? cacheStore;
  final ReaderStore? readerStore;
  final Future<ConnectivityView> Function()? connectivity;
  final BookDirectoryLoader? directoryLoader;
  final BookChapterCountLoader? chapterCountLoader;
  final BookUpdateBatchLoader? updateBatchLoader;
  final BookUpdateSnapshotLoader? updateSnapshotLoader;

  /// 后台检查目录更新的最短间隔；下拉刷新总是强制检查。测试可传
  /// [Duration.zero]，让每次可见 / 回前台都真正重查。
  final Duration updateCheckInterval;

  const LibraryPage({
    super.key,
    this.onBrowse,
    this.onFindDrama,
    this.cacheStore,
    this.readerStore,
    this.connectivity,
    this.directoryLoader,
    this.chapterCountLoader,
    this.updateBatchLoader,
    this.updateSnapshotLoader,
    this.updateCheckInterval = const Duration(minutes: 10),
  });

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

/// 书架页状态的共享字段与生命周期。拆出去的动作 / 页头 / 内容区 mixin
/// （library_page_actions.dart、library_shelf_chrome.dart、
/// library_shelf_views.dart）都 `on` 这个 mixin，从而共用同一份状态。
/// 一次批量更新探测覆盖的书数：官方 `bookapi/multi-detail` 单批上限。
const int _updateProbeBatchSize = 100;

mixin _LibraryPageStateBase on State<LibraryPage>, WidgetsBindingObserver {
  int _tab = 0;
  BookshelfLayout _layout = BookshelfLayout.grid;
  int _layoutGeneration = 0;
  bool _editing = false;
  bool _importingBook = false;

  /// 正在打开的书名（null = 没有进行中的打开）。
  ///
  /// 为什么要有这个：站内条目的打开链要真打一次上游（目录、必要时取第一条
  /// 流），慢站上要好几秒；这几秒里界面一点反应都没有，用户就会觉得
  /// 「点了没反应 / 书架卡死」。有了它，点下去立刻在工具栏下出一条细进度
  /// 条 + 书名，进页面后自己消失。
  String? _openingTitle;

  /// 同一次打开还没结束：防止连点把同一条链跑两遍（重复请求更慢）。
  String? _openingItemId;
  final Set<String> _selected = {};
  int _todayMinutes = 0;
  List<_ShelfEntry> _novels = const [];
  List<_ShelfEntry> _comics = const [];
  List<_ShelfEntry> _audios = const [];

  /// 短剧类：kind 为 video/manju（历史自动入架 + 追剧收藏）。
  List<_ShelfEntry> _dramas = const [];

  /// 影视类（演员库追剧 / 影视区追剧）：kind 为 film。
  List<_ShelfEntry> _films = const [];

  /// 影视 tab 的来源分流：'' 表示全部，其余是 [shelfFilmSourceOf] 的分组名。
  String _filmSource = '';
  bool _visible = false;
  final Map<String, int> _latestChapterCounts = {};
  final _updateChecks = UpdateCheckGate();

  /// 已完成入场动画的条目下标：HomeEntrance 只在首屏（index 0–5）播一次，
  /// 滚动回看不重放（HomeEntrance 的 animate 开关约定）。
  final Set<int> _entered = {};

  /// 增量翻页窗口：上千条书架先露一页、滚近尾部逐页放行
  /// （见 shelf_pagination.dart）。切 tab/筛选回第一页，数据
  /// 重载只钳制不重置，正在看的位置不被后台刷新打回去。
  final ShelfPager _pager = ShelfPager();
  bool _growScheduled = false;
  bool _precacheScheduled = false;

  /// 下一页封面已预取的地址：同址不重复发请求。
  final Set<String> _precachedCovers = {};

  /// 可见条目缓存（排序+筛选+去重的结果）：getter 每帧被内容区、
  /// 全选判定、页头多处调用，无缓存时每处都全量重排一遍。
  /// 数据代次/tab/来源任一变即失效重算。
  int _dataGeneration = 0;
  String? _visibleCacheKey;
  List<_ShelfEntry>? _visibleCache;

  /// 排序/筛选/分组/置顶整理态（菜单整理入口，偏好落盘）。
  ShelfOrganizeState _organize = ShelfOrganizeState();

  void _invalidateVisibleEntries() {
    _visibleCacheKey = null;
    _visibleCache = null;
  }

  /// 收藏补全本会话已试条目键：补不到不反复发请求（空结果
  /// 不钉死数据，但同会话不轰炸四源）。
  final Set<String> _favoriteEnrichTried = {};
  bool _favoriteEnrichRunning = false;
  late final Listenable _historyChanges;
  late final Listenable _readTimeChanges;
  late final ValueListenable<int> _shelfChanges;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _historyChanges = LibraryStore.instance.historyListenable
      ..addListener(_storeChanged);
    _readTimeChanges = LibraryStore.instance.readTimeListenable
      ..addListener(_storeChanged);
    _shelfChanges = ShelfStore.instance.listenable..addListener(_storeChanged);
    _loadLayoutPreference();
    unawaited(
      ShelfOrganizeStore.load().then((state) {
        if (!mounted) return;
        setState(() {
          _organize = state;
          _dataGeneration++;
          _invalidateVisibleEntries();
        });
      }),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible == visible) return;
    _visible = visible;
    // Catch up once when returning from another tab or an opaque route.
    if (visible) {
      _load();
      unawaited(_refreshUpdates());
      unawaited(_enrichFavorites());
    }
  }

  /// Retained pages stay off the rebuild path while hidden: a write only marks
  /// them dirty and the snapshot is reloaded on the next visit.
  void _storeChanged() {
    if (_visible) _load();
  }

  /// 可见 / 回前台的重查走最短间隔；下拉刷新用 `force: true` 绕过。
  Future<void> _refreshUpdates({bool force = false}) => _updateChecks.run(
    _checkUpdates,
    interval: widget.updateCheckInterval,
    force: force,
  );

  Future<void> _checkUpdates() async {
    final cache = widget.cacheStore ?? ChapterCacheStore.instance;
    // 缺书名/封面的条目排前面，导入后未补全元数据的书优先补齐（9e2da301）。
    final books =
        <MediaItem>[
          for (final entry in _novels)
            if (!ImportedBookStore.isLocalBookId(entry.item.id)) entry.item,
        ]..sort((a, b) {
          bool missing(MediaItem i) =>
              i.title.isEmpty ||
              i.title == '未知作品' ||
              i.cover.isEmpty ||
              isCoverUrlExpiredOrExpiring(i.cover);
          if (missing(a) == missing(b)) return 0;
          return missing(a) ? -1 : 1;
        });
    var changed = false;
    for (final item in books) {
      try {
        final book = await cache.savedCatalogue(item.id);
        if (!mounted) return;
        if (book != null &&
            book.chapters.length > (_latestChapterCounts[item.id] ?? 0)) {
          _latestChapterCounts[item.id] = book.chapters.length;
          changed = true;
        }
      } catch (_) {}
    }
    if (!mounted) return;
    // 本地缓存扫描不需要网络：先发现的变化马上刷新，不跟着整轮网络探测等。
    if (changed && _visible) {
      _load();
      changed = false;
    }
    final hasCustomNetworkLoader =
        widget.chapterCountLoader != null ||
        widget.updateBatchLoader != null ||
        widget.updateSnapshotLoader != null;
    if (widget.cacheStore == null || hasCustomNetworkLoader) {
      final network = await (widget.connectivity ?? probeConnectivity)();
      if (network?.online == true) {
        if (widget.chapterCountLoader != null) {
          // 自定义 loader（测试与插件）只有单本入口，保持逐本小批并发
          // （活树原口径）。
          changed |= await _probeUpdatesOneByOne(books);
        } else {
          // 批量详情快照（sync30 书架过期封面刷新）：快照应用带
          // refreshCover 回填，批量失败/整批空在 _probeUpdatesBatch
          // 内降级逐本，更新角标不静默失效。
          changed |= await _probeUpdatesBatch(books);
        }
      }
    }
    // One rebuild for the whole sweep instead of one per batch.
    if (!mounted) return;
    if (changed && _visible) _load();
  }

  Future<bool> _probeUpdatesOneByOne(List<MediaItem> books) async {
    var changed = false;
    for (var i = 0; i < books.length; i += 3) {
      if (!mounted || !_visible) break;
      await Future.wait(
        books.skip(i).take(3).map((item) async {
          try {
            final count = await widget.chapterCountLoader!(item.id);
            if (!mounted || count <= 0) return;
            changed |= _applyChapterCount(item, count);
          } catch (_) {
            // 单本更新检测失败不清空进度或阻止其他书籍更新。
          }
        }),
      );
    }
    return changed;
  }

  /// 批量探测（上游 14be739fb7 适配）：优先批量详情，批量抛错或整批
  /// 无结果时记诊断日志并降级逐本 `/detail`，避免批量端点受限时整页
  /// 更新角标静默失效。本地 [loadBookUpdateSnapshots] 内部已有逐本
  /// 回落，这里再加页面层兜底（注入的 batch loader 不走内部回落）。
  Future<bool> _probeUpdatesBatch(List<MediaItem> books) async {
    final batchLoader = widget.updateBatchLoader ?? loadBookUpdateSnapshots;
    final singleLoader = widget.updateSnapshotLoader ?? loadBookUpdateSnapshot;
    var changed = false;
    var batchUnavailable = false;
    for (var start = 0; start < books.length; start += _updateProbeBatchSize) {
      if (!mounted || !_visible) break;
      final batch = books
          .skip(start)
          .take(_updateProbeBatchSize)
          .toList(growable: false);
      if (batchUnavailable) {
        changed |= await _probeSnapshotsOneByOne(batch, singleLoader);
        continue;
      }
      Map<String, BookUpdateSnapshot>? snapshots;
      try {
        snapshots = await batchLoader([for (final item in batch) item.id]);
      } catch (error, stack) {
        AppLog.w(
          'shelf',
          '批量更新探测失败（${batch.length} 本），回退逐本探测',
          error: error,
          stack: stack,
        );
        batchUnavailable = true;
      }
      if (!mounted || !_visible) break;
      if (snapshots != null &&
          !batch.any((item) => snapshots!.containsKey(item.id))) {
        AppLog.w('shelf', '批量更新探测返回空结果（${batch.length} 本），回退逐本探测');
        batchUnavailable = true;
      }
      if (batchUnavailable) {
        changed |= await _probeSnapshotsOneByOne(batch, singleLoader);
        continue;
      }
      for (final item in batch) {
        final snap = snapshots![item.id];
        if (snap == null) continue;
        changed |= await _applyUpdateSnapshot(item, snap);
      }
      await Future<void>.delayed(Duration.zero);
    }
    return changed;
  }

  Future<bool> _probeSnapshotsOneByOne(
    List<MediaItem> batch,
    BookUpdateSnapshotLoader singleLoader,
  ) async {
    var changed = false;
    for (var i = 0; i < batch.length; i += 3) {
      if (!mounted || !_visible) break;
      await Future.wait(
        batch.skip(i).take(3).map((item) async {
          try {
            final snap = await singleLoader(item.id);
            if (!mounted) return;
            if (await _applyUpdateSnapshot(item, snap)) changed = true;
          } catch (_) {
            // 单本更新检测失败不清空进度或阻止其他书籍更新。
          }
        }),
      );
    }
    return changed;
  }

  /// 应用一本的更新快照：元数据回填（含过期封面刷新，refreshCover）
  /// 与更新角标章数。封面是否真换由 [shouldReplaceShelfCover] 把关，
  /// 同资产未临期不 churn PosterCache 键。
  Future<bool> _applyUpdateSnapshot(
    MediaItem item,
    BookUpdateSnapshot snap,
  ) async {
    await ShelfStore.instance.backfillMetadata(
      item,
      title: snap.title,
      cover: snap.cover,
      author: snap.author,
      refreshCover: true,
    );
    if (snap.chapterCount <= 0) return false;
    return _applyChapterCount(item, snap.chapterCount);
  }

  bool _applyChapterCount(MediaItem item, int count) {
    final changed = _latestChapterCounts[item.id] != count;
    _latestChapterCounts[item.id] = count;
    return changed;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_visible && state == AppLifecycleState.resumed) {
      unawaited(_refreshUpdates());
    }
  }

  /// 收藏补全（2026-12-09 新学批3）：影视收藏条目缺封面/
  /// 作者且能提番号时，四源顺序补全后只填空位回写书架。
  /// 每轮至多 12 条、并发 2；补不到留原样，下会话再试。
  Future<void> _enrichFavorites() async {
    if (_favoriteEnrichRunning) return;
    _favoriteEnrichRunning = true;
    try {
      final pending = <(String, String)>[]; // (shelfKey, code)
      for (final record in ShelfStore.instance.records()) {
        final item = record.item;
        if (item.kind != 'film' && item.kind != 'video') continue;
        if (item.cover.trim().isNotEmpty && item.author.trim().isNotEmpty) {
          continue;
        }
        final key = ShelfStore.keyOf(item);
        if (_favoriteEnrichTried.contains(key)) continue;
        final code = resolveFilmCode(
          id: item.seriesId ?? item.id,
          title: item.title,
        );
        if (code.isEmpty) continue;
        pending.add((key, code));
        if (pending.length >= 12) break;
      }
      for (var i = 0; i < pending.length; i += 2) {
        if (!mounted) return;
        await Future.wait(
          pending.skip(i).take(2).map((entry) async {
            _favoriteEnrichTried.add(entry.$1);
            try {
              final fill = await favoriteEnricher.enrich(entry.$2);
              if (fill.isEmpty) return;
              await ShelfStore.instance.fillMissingFields(
                entry.$1,
                title: fill.title,
                cover: fill.cover,
                author: fill.cast.join(' / '),
              );
            } catch (_) {
              // 单条补全失败不拖垮书架，下会话再试。
            }
          }),
        );
      }
    } finally {
      _favoriteEnrichRunning = false;
    }
  }

  void _load() {
    if (!mounted) return;
    // 历史自动入架：旧历史迁移 + 新观看/阅读同步（签名去重，不重复写）。
    unawaited(HistoryShelfSync.sync());
    final history = LibraryStore.instance.historySnapshot();
    setState(() {
      _dataGeneration++;
      _invalidateVisibleEntries();
      final records = ShelfStore.instance.records();
      // 一次算出每条记录的真实分区，五个 tab 共用这一份结果（以前每个
      // tab 各按 kind 过滤一遍，旧条目 kind 记错就会同时漏进错的分区）。
      final bySection = <ShelfSection, List<ShelfRecord>>{};
      for (final record in records) {
        bySection
            .putIfAbsent(shelfSectionOf(record.item), () => <ShelfRecord>[])
            .add(record);
      }
      _novels = _shelfEntries(
        bySection[ShelfSection.novel] ?? const [],
        history,
      );
      _comics = _shelfEntries(
        bySection[ShelfSection.comic] ?? const [],
        history,
      );
      _audios = _shelfEntries(
        bySection[ShelfSection.audio] ?? const [],
        history,
      );
      _dramas = _shelfEntries(
        bySection[ShelfSection.drama] ?? const [],
        history,
      );
      _films = _shelfEntries(bySection[ShelfSection.film] ?? const [], history);
      // 影视来源筛选跟着条目走：那一类被删空了就退回「全部」，不然会停在
      // 一个空列表上，看着像书架坏了。
      if (_filmSource.isNotEmpty &&
          !_films.any(
            (entry) => shelfFilmSourceOf(entry.item) == _filmSource,
          )) {
        _filmSource = '';
      }
      // 选中集合随数据回真：条目在别处被移出 / 删除后，它的键不该继续占着
      // 「已选择 N 本」，也不该把全选判定带偏。
      final available = {
        for (final entry in switch (_tab) {
          1 => _comics,
          2 => _audios,
          3 => _dramas,
          4 => _films,
          _ => _novels,
        })
          entry.selectionKey,
      };
      _selected.removeWhere((key) => !available.contains(key));
      _todayMinutes = _todayReadMinutes();
    });
  }

  /// 书架条目（关联阅读历史取进度/时间），按 [_sortShelf] 的固定排序输出。
  List<_ShelfEntry> _shelfEntries(
    List<ShelfRecord> records,
    List<Map<String, dynamic>> history,
  ) {
    final byIdentity = <String, Map<String, dynamic>>{
      for (final entry in history)
        '${entry['kind'] ?? 'book'}:${historyContentId(entry)}': entry,
    };
    Map<String, dynamic>? historyFor(MediaItem item) {
      final contentId = item.seriesId ?? item.id;
      final exact = byIdentity['${item.kind}:$contentId'];
      if (exact != null || (item.kind != 'video' && item.kind != 'manju')) {
        return exact;
      }
      // 漫剧收藏 kind 修复（上游 a259a56）：旧记录收藏记 video、播放
      // 历史记 manju（或反过来），回落到兄弟 kind 才能对上进度。
      final siblingKind = item.kind == 'manju' ? 'video' : 'manju';
      return byIdentity['$siblingKind:$contentId'];
    }

    return [
      for (final record in records)
        _ShelfEntry.fromRecord(
          record,
          historyFor(record.item),
          latestChapterCount: _latestChapterCounts[record.item.id],
        ),
    ];
  }

  /// 书架排序：置顶恒最前，其余按菜单选的排序方式（默认最近
  /// 阅读优先：有阅读记录按时间倒序、没有按加入时间倒序）。
  List<_ShelfEntry> _sortShelf(List<_ShelfEntry> entries) {
    final sorted = [...entries];
    sorted.sort((a, b) {
      final pinA = _organize.pinned.contains(a.selectionKey) ? 0 : 1;
      final pinB = _organize.pinned.contains(b.selectionKey) ? 0 : 1;
      if (pinA != pinB) return pinA.compareTo(pinB);
      switch (_organize.sort) {
        case ShelfSortMode.recentAdded:
          return b.addedAt.compareTo(a.addedAt);
        case ShelfSortMode.title:
          final byTitle = a.item.title.toLowerCase().compareTo(
            b.item.title.toLowerCase(),
          );
          return byTitle != 0 ? byTitle : b.addedAt.compareTo(a.addedAt);
        case ShelfSortMode.author:
          final authorA = a.item.author.trim();
          final authorB = b.item.author.trim();
          if (authorA.isEmpty != authorB.isEmpty) {
            return authorA.isEmpty ? 1 : -1;
          }
          final byAuthor = authorA.toLowerCase().compareTo(
            authorB.toLowerCase(),
          );
          return byAuthor != 0
              ? byAuthor
              : a.item.title.toLowerCase().compareTo(
                  b.item.title.toLowerCase(),
                );
        case ShelfSortMode.recentRead:
          final left = a.readTime ?? 0;
          final right = b.readTime ?? 0;
          if (left != right) return right.compareTo(left);
          return b.addedAt.compareTo(a.addedAt);
      }
    });
    return sorted;
  }

  int _todayReadMinutes() {
    final now = DateTime.now();
    final key = '${now.year}-${now.month}-${now.day}';
    var seconds = 0.0;
    for (final days in LibraryStore.instance.readTimeSnapshot().values) {
      seconds += days[key] ?? 0;
    }
    return seconds ~/ 60;
  }

  Future<void> _loadLayoutPreference() async {
    final generation = _layoutGeneration;
    try {
      final preferences = await SharedPreferences.getInstance();
      final saved = preferences.get(_bookshelfLayoutPreference);
      if (!mounted ||
          generation != _layoutGeneration ||
          saved is! int ||
          saved < 0) {
        return;
      }
      if (saved >= BookshelfLayout.values.length) {
        // 旧语义（每行封面数 2..6）迁移成宫格，并把新值写回去。
        setState(() => _layout = BookshelfLayout.grid);
        await preferences.setInt(
          _bookshelfLayoutPreference,
          BookshelfLayout.grid.index,
        );
        return;
      }
      setState(() => _layout = BookshelfLayout.values[saved]);
    } catch (_) {
      // A layout preference is optional; retain the default and all data.
      // Note: .agents/notes/implemented/bug-fix/2026-09-17-persistent-data-and-web-cancellation.md
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _historyChanges.removeListener(_storeChanged);
    _readTimeChanges.removeListener(_storeChanged);
    _shelfChanges.removeListener(_storeChanged);
    super.dispose();
  }
}

/// 书架页状态：共享字段与生命周期在 [_LibraryPageStateBase]，动作 / 页头 /
/// 内容区分别由三个 part 文件里的 mixin 提供；这里只留 build。
class _LibraryPageState extends State<LibraryPage>
    with
        WidgetsBindingObserver,
        _LibraryPageStateBase,
        _LibraryPageActions,
        _LibraryShelfOrganize,
        _LibraryShelfChrome,
        _LibraryShelfViews {
  // -------------------------------------------------------------------------
  // Build.
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return PopScope<Object?>(
      // 编辑态拦下系统返回 / 侧滑：先退出编辑态，而不是把整页 pop 掉。
      // 书架页是 RootShell 里 LazyIndexedStack 的一个 child、不是独立路由，
      // 不拦的话返回事件会一路冒泡到根路由 —— 表现就是「侧滑直接退出应用」。
      canPop: !_editing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _editing) _exitEdit();
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: MoyiPageBackground(
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                // L1 标题栏：编辑态与浏览态淡切。
                AnimatedSwitcher(
                  duration: _motionDuration(context, 200),
                  child: _editing
                      ? KeyedSubtree(
                          key: const ValueKey('library-edit-bar'),
                          child: _editBar(palette),
                        )
                      : KeyedSubtree(
                          key: const ValueKey('library-tab-row'),
                          child: _tabRow(palette),
                        ),
                ),
                if (!_editing) _toolbar(palette),
                if (!_editing && _openingTitle != null) _openingIndicator(),
                if (!_editing && _tab == 4 && _filmSources.length > 1)
                  _filmSourceBar(palette),
                if (!_editing && _organize.groups.isNotEmpty)
                  _groupStrip(palette),
                Expanded(
                  child: TabSwipeArea(
                    index: _tab,
                    count: _tabTitles.length,
                    onSelect: _selectTab,
                    // 编辑态里横向拖动留给列表自身（多选/滑动删除的起手）。
                    enabled: !_editing,
                    // 只让内容跟手横移：标题栏与工具条固定在顶上，切换后立刻
                    // 显示新的选中项。
                    child: RefreshIndicator(
                      onRefresh: () => _refreshUpdates(force: true),
                      child: _content(palette),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        bottomNavigationBar: _editing ? _editBottomBar(palette) : null,
      ),
    );
  }
}
