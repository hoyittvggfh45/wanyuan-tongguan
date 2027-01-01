import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../actress/actress_adapter_repository.dart';
import '../actress/actress_adapter_store.dart';
import '../actress/actress_global_search.dart';
import '../actress/actress_library_db.dart';
import '../actress/actress_inline_works.dart';
import '../actress/actress_list_page.dart';
import '../actress/actress_nvku_page.dart';
import '../actress/actress_work_detail_page.dart';
import '../models/media_item.dart';
import '../models/media_id.dart';
import '../models/search_discovery.dart';
import '../models/shuqi_book.dart';
import '../services/api_client.dart';
import '../services/backend_transport.dart';
import '../services/drama_site_play.dart';
import '../services/drama_site_search.dart';
import '../services/drama_sites.dart';
import '../services/desktop_platform.dart';
import '../services/search_history_store.dart';
import '../services/source_registry.dart';
import '../services/user_facing_error.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/home/home_media_card.dart';
import '../widgets/home/home_shelf.dart';
import '../widgets/media_card.dart';
import '../cloud_drive/cloud_drive_client.dart' show CloudDriveContentClient;
import '../cloud_drive/cloud_drive_engine.dart' show CloudDriveEngine;
import '../services/drama_site_content.dart' show DramaSiteItem;
import '../widgets/home_shuffle_rail.dart' show searchScrapedWorks;
import '../widgets/search/actress_search_sections.dart';
import '../widgets/search/search_content_toolbar.dart';
import '../widgets/search/search_discovery.dart';
import '../widgets/search/search_scope_bar.dart';
import 'detail_page.dart';
import 'search_shuqi.dart';

import 'package:fqapp/widgets/xp/xp_dialog.dart';

import '../widgets/xp/xp_window_kit.dart';

typedef SearchPageLoader =
    Future<List<SearchTab>> Function(
      String query, {
      required int tabType,
      required int offset,
    });

/// Query suggestions for the search field.
///
/// Note: 联想词取 `query_result`、热搜词两层嵌套且有空 cell — 见
/// .agents/notes/implemented/feature/2026-09-11-discovery-pages.md
typedef SearchSuggestLoader =
    Future<List<SearchSuggestion>> Function(String query);

/// The hot search board.
typedef HotSearchLoader = Future<HotSearch> Function();

class SearchPage extends StatefulWidget {
  final String? initialQuery;
  final SearchPageLoader? searchLoader;
  final Future<MediaItem?> Function(String id)? idSearchLoader;
  final SearchHistoryRepository? historyStore;

  /// 打开时选中的分类页签。分区入口把语境带进来：短剧分区从漫剧频道进
  /// 搜索落「漫剧」，其余频道落「短剧」；缺省仍是「综合」。
  final SearchCategory initialCategory;

  /// 「站源」页签只搜这些站（分类页点标签时传该标签名下的站 id；
  /// 不传则搜全部可见站）。搜的范围跟着这页走：框里改词重搜仍只在
  /// 这些站里搜，不会悄悄扩回全站。
  final Set<String>? initialSiteIds;

  /// Optional discovery sources. Leaving them null fetches from the backend
  /// unless another loader was injected, which marks the caller as offline (the
  /// rule the other pages follow).
  final SearchSuggestLoader? suggestLoader;
  final HotSearchLoader? hotSearchLoader;

  /// 书旗搜索。留空走后端；注入后视为离线，与 [searchLoader] 同一约定。
  final ShuqiSearchLoader? shuqiSearchLoader;

  /// 全局搜索的演员库段取数（综合页签）。留空走生产取数
  /// （当前生效的那本女优库）；注入其它 loader 时按离线约定
  /// 不走生产（见 _actressLoader）。
  final ActressGlobalSearchLoader? actressSearchLoader;

  /// 演员库段门禁覆盖：留空按修仙门禁（修为到元婴
  /// xp≥3000 才出段，与演员库页签同一道锁）；测试注入。
  final bool? actressSearchEnabled;

  /// 演员库段的跳转页构造（测试注入）：点演员卡进演员页、
  /// 点作品卡进作品详情页、两段「更多」进演员库。留空走
  /// 生产页（演员库原生页下钻 / 作品详情页）。
  final Widget Function(BuildContext context, String name)? actressPageBuilder;
  final Widget Function(BuildContext context, String vodId)?
  actressWorkPageBuilder;
  final Widget Function(BuildContext context, String query)?
  actressMoreActressesBuilder;
  final Widget Function(BuildContext context, String query)?
  actressMoreWorksBuilder;

  /// 打开即把焦点落在输入框并弹键盘（电视遥控搜索进页即落在输入框的
  /// 手机等价做法）。缺省 false：只在红果发现页的搜索入口传 true，
  /// 其他入口不改行为、不无故弹键盘。
  final bool autofocus;

  const SearchPage({
    super.key,
    this.initialQuery,
    this.searchLoader,
    this.idSearchLoader,
    this.historyStore,
    this.suggestLoader,
    this.hotSearchLoader,
    this.shuqiSearchLoader,
    this.actressSearchLoader,
    this.actressSearchEnabled,
    this.actressPageBuilder,
    this.actressWorkPageBuilder,
    this.actressMoreActressesBuilder,
    this.actressMoreWorksBuilder,
    this.initialCategory = SearchCategory.general,
    this.initialSiteIds,
    this.autofocus = false,
  });

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  static const _paginationThreshold = 480.0;
  static const _categories = SearchCategory.values;
  static const _listViewPreference = 'search_list_view';
  static const _minimumScorePreference = 'search_minimum_score';

  /// The thresholds the dropdown offers; storage may only hold one of these.
  static const _scoreThresholds = <double>[0, 8, 9];

  final TextEditingController _ctrl = TextEditingController();
  final ScrollController _scrollController = ScrollController(
    keepScrollOffset: false,
  );
  List<_SearchFeed> _feeds = [for (final _ in _categories) _SearchFeed()];
  List<DramaSiteSearchResult> _siteResults = const [];
  bool _siteLoading = false;
  String _siteQuery = '';

  /// 全局搜索（综合 / 分类型页签下的站源结果）：按页签缓存，换词清掉。
  /// 与「站源」页签的 [_siteResults] 分开：那页签只搜站表站，这里搜
  /// 全部内置站 + 核心阅读站（见 searchAllSites）。
  Map<int, List<DramaSiteSearchResult>> _globalResultsByTab = {};
  Set<int> _globalLoadingTabs = {};
  String _globalQuery = '';

  /// 全局搜索的演员库段（只在综合页签）：与站源段一样按词
  /// 缓存，换词清掉；取数回 null（没库/未解锁）时段不出。
  ActressGlobalSearchResult? _actressResult;
  bool _actressLoading = false;
  String _actressQuery = '';

  /// 当前页看作品（2026-12-16 用户令：点女优头像不跳转）：
  /// 点演员卡把她的作品内嵌覆盖搜索结果，返回行/系统返回
  /// 关覆盖层回搜索结果，不推新路由。null = 没打开。
  String? _inlineActressName;

  /// 全剧搜索的网盘段（2026-12-12 用户令「包括网盘在内」）：
  /// 刮削到的网盘视频与库内作品一起出，点开直达详情播放。
  /// 与演员库段同路并行、按词缓存；没刮削成果时段不出。
  List<MediaItem> _cloudItems = const [];
  int _cloudTotal = 0;
  bool _cloudLoading = false;
  String _cloudQuery = '';
  String _query = '';
  String? _idQuery;
  int _tabIndex = 0;
  int _requestGeneration = 0;
  double _minimumScore = 0;
  bool _listView = false;

  /// 搜索来源：false = 番茄（默认），true = 书旗。
  ///
  /// 书旗没有番茄那套综合/小说/短剧分类，切到书旗时结果落在第一个 feed 里，
  /// 分类页签置灰并停止响应点击；退出书旗只能点「番茄」。
  bool _shuqiSource = false;

  /// 进入书旗前停留的番茄分类；点「番茄」时回到这里，而不是重置到综合。
  int _fanqieTab = 0;

  bool _layoutChosen = false;

  /// 版式偏好是否已经从本地读完。读完之前不套用「矮窗口默认列表」规则，
  /// 免得先按窗口给一个默认值、再被存档覆盖。
  bool _layoutPreferenceLoaded = false;

  /// 本地存档里的版式；null 表示用户从没手动选过，按窗口给默认值。
  bool? _savedLayout;
  Future<void> _layoutWrite = Future<void>.value();

  /// Guards against a late preference read overwriting a choice the user
  /// already made while the read was in flight (same contract as
  /// [_layoutChosen]).
  bool _scoreChosen = false;
  Future<void> _scoreWrite = Future<void>.value();

  /// In-flight search / id-lookup. Superseded searches and page disposal cancel
  /// it so a fast typist does not leave a queue of upstream requests behind.
  BackendRequest? _activeRequest;
  List<String> _history = const [];
  bool _historyLoading = true;
  int _historyGeneration = 0;

  /// Live text in the field, which differs from [_query] while it is edited.
  String _draft = '';
  HotSearch _hot = HotSearch.empty;
  List<SearchSuggestion> _suggestions = const [];
  Timer? _suggestDebounce;
  Timer? _draftDebounce;
  int _suggestGeneration = 0;

  /// 全局 / 站源搜索的可取消超时计时器：`Future.timeout` 的计时器外部
  /// 无句柄可取消，页面 dispose 时会留下 pending timer；这里改走显式
  /// Timer + Completer 赛跑（见 [_withCancellableSearchTimeout]），
  /// 计时器落定后撤掉、dispose 时全部取消。两处搜索可能同时在途，
  /// 所以用集合而不是单个句柄。
  final Set<Timer> _searchTimeouts = {};

  SearchHistoryRepository get _historyStore =>
      widget.historyStore ?? SearchHistoryStore.instance;

  /// The viewer is editing the field rather than reading the executed query.
  bool get _refining => _draft.trim() != _query;

  /// Suggestions are only useful while the text differs from the executed
  /// query, i.e. the user is refining rather than reading results.
  bool get _showSuggestions => _suggestions.isNotEmpty && _refining;

  SearchSuggestLoader get _suggestLoader =>
      widget.suggestLoader ??
      (widget.searchLoader != null || widget.idSearchLoader != null
          ? (_) async => const <SearchSuggestion>[]
          : ApiClient.instance.searchSuggestions);

  HotSearchLoader get _hotLoader =>
      widget.hotSearchLoader ??
      (widget.searchLoader != null || widget.idSearchLoader != null
          ? () async => HotSearch.empty
          : ApiClient.instance.hotSearch);

  @override
  void initState() {
    super.initState();
    // 首帧就停在该页签：分区入口（短剧/漫剧）进来的搜索不该先闪「综合」。
    _tabIndex = _categories.indexOf(widget.initialCategory);
    _scrollController.addListener(_onScroll);
    _loadHistory();
    unawaited(_loadLayout());
    unawaited(_loadMinimumScore());
    unawaited(_loadHotSearch());
    final initial = widget.initialQuery?.trim() ?? '';
    if (initial.isNotEmpty) {
      _ctrl.text = initial;
      _draft = initial;
      _search(initial);
    }
  }

  Future<void> _loadLayout() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!mounted) return;
      final saved = preferences.get(_listViewPreference);
      _savedLayout = saved is bool ? saved : null;
      _layoutPreferenceLoaded = true;
      if (_layoutChosen) return;
      setState(() => _listView = _savedLayout ?? _defaultListView(context));
    } catch (_) {
      // Search remains usable if local preferences cannot be read.
    }
  }

  /// 没有已保存偏好时的版式：横屏或高度不足 480 的窗口用无封面列表，
  /// 给结果留出更多行。
  bool _defaultListView(BuildContext context) =>
      MediaQuery.orientationOf(context) == Orientation.landscape ||
      MediaQuery.sizeOf(context).height < 480;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 窗口尺寸变化（旋转、拖动桌面窗口）时，只要用户还没手动选过版式，
    // 默认值就跟着窗口走。
    if (_layoutPreferenceLoaded && !_layoutChosen && _savedLayout == null) {
      _listView = _defaultListView(context);
    }
  }

  /// Restores the rating threshold the viewer picked last time.
  ///
  /// The dropdown used to reset to 「评分不限」 on every visit, so a viewer who
  /// only reads well-rated works had to re-pick the threshold after each
  /// search. Only the two offered thresholds are accepted; anything else in
  /// storage is treated as 「不限」 rather than filtered invisibly.
  Future<void> _loadMinimumScore() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!mounted || _scoreChosen) return;
      final saved = preferences.getDouble(_minimumScorePreference);
      if (saved == null || !_scoreThresholds.contains(saved)) return;
      setState(() => _minimumScore = saved);
    } catch (_) {
      // Search remains usable if local preferences cannot be read.
    }
  }

  void _selectMinimumScore(double value) {
    setState(() {
      _scoreChosen = true;
      _minimumScore = value;
    });
    // Serialize rapid picks so the final user choice is persisted last.
    _scoreWrite = _scoreWrite.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        if (!await preferences.setDouble(_minimumScorePreference, value)) {
          throw StateError('Search rating threshold was not saved');
        }
      } catch (_) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('评分筛选未保存，本次选择仍有效')));
      }
    });
  }

  void _toggleLayout() {
    final value = !_listView;
    setState(() {
      _layoutChosen = true;
      _listView = value;
    });
    // Serialize rapid toggles so the final user choice is persisted last.
    _layoutWrite = _layoutWrite.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        if (!await preferences.setBool(_listViewPreference, value)) {
          throw StateError('Search layout was not saved');
        }
      } catch (_) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('视图设置未保存，本次选择仍有效')));
      }
    });
  }

  /// 书旗条目没有上游评分，且评分下拉在书旗模式下禁用；阈值不能过滤整批结果。
  bool _matchesScore(MediaItem item) =>
      _idQuery != null ||
      _shuqiSource ||
      _minimumScore == 0 ||
      (item.score != null && item.score! >= _minimumScore);

  Future<void> _loadHotSearch() async {
    final hot = await _hotLoader();
    if (!mounted || hot.isEmpty) return;
    setState(() => _hot = hot);
  }

  /// Debounced so a fast typist does not issue a request per keystroke.
  void _onQueryChanged(String value) {
    _suggestDebounce?.cancel();
    // Invalidate at the edit, before the debounce window. A response for the
    // previous draft must not become selectable under the new text.
    final generation = ++_suggestGeneration;
    // 输入不卡：逐字 setState 会整页重建结果网格。只在跨越
    // 「编辑中/结果态」边界或联想词可见时立即重建，其余合并
    // 100ms 一次（历史过滤/联想词到达时自然刷新）。
    final wasRefining = _refining;
    final hadSuggestions = _suggestions.isNotEmpty;
    _draft = value;
    _suggestions = const [];
    if (wasRefining != _refining || hadSuggestions) {
      _draftDebounce?.cancel();
      setState(() {});
    } else {
      _draftDebounce?.cancel();
      _draftDebounce = Timer(const Duration(milliseconds: 100), () {
        if (mounted) setState(() {});
      });
    }
    final query = value.trim();
    if (query.isEmpty) {
      _showHistory();
      return;
    }
    // 书旗没有番茄的联想词接口；未提交的文字只用来过滤本地历史。
    if (_shuqiSource) return;
    _suggestDebounce = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(_fetchSuggestions(query, generation)),
    );
  }

  Future<void> _fetchSuggestions(String query, int generation) async {
    final suggestions = await _suggestLoader(query);
    // A late response must not overwrite a newer query's suggestions.
    if (!mounted ||
        generation != _suggestGeneration ||
        query != _draft.trim()) {
      return;
    }
    setState(() => _suggestions = suggestions);
  }

  Future<void> _loadHistory() async {
    final generation = _historyGeneration;
    try {
      final history = await _historyStore.load();
      if (!mounted || generation != _historyGeneration) return;
      setState(() {
        _history = history;
        _historyLoading = false;
      });
    } catch (_) {
      if (mounted && generation == _historyGeneration) {
        setState(() => _historyLoading = false);
      }
    }
  }

  Future<void> _search(String q, {bool asKeyword = false}) async {
    final query = normalizeSearchQuery(q);
    if (query.isEmpty) return;
    _suggestDebounce?.cancel();
    if (_ctrl.text != query) {
      _ctrl.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }
    FocusManager.instance.primaryFocus?.unfocus();
    _rememberQuery(query);
    ++_requestGeneration;
    // Picking a suggestion runs a different query than the text typed so far, so
    // the draft follows the executed query; otherwise the suggestion panel would
    // linger over the results it just produced.
    ++_suggestGeneration;
    setState(() {
      _query = query;
      _draft = query;
      _siteResults = const [];
      _siteQuery = '';
      _siteLoading = false;
      _globalResultsByTab = {};
      _globalLoadingTabs = {};
      _globalQuery = '';
      _actressResult = null;
      _actressLoading = false;
      _actressQuery = '';
      _suggestions = const [];
      // 书旗 id 是另一套命名空间，按 id 直查不适用。
      _idQuery = (_shuqiSource || asKeyword) ? null : mediaIdFromSearch(query);
      _feeds = [for (final _ in _categories) _SearchFeed()];
    });
    if (_shuqiSource) {
      _activeRequest?.cancel();
      await _searchShuqi(query, _requestGeneration);
      return;
    }
    await _loadTab(_tabIndex);
  }

  /// 切换搜索来源。进入书旗时记住当前番茄分类并清掉作品 ID 状态；点回
  /// 「番茄」恢复那个分类，避免用户被悄悄重置到综合。
  void _selectSource(bool shuqi) {
    if (shuqi == _shuqiSource) return;
    setState(() {
      if (shuqi) _fanqieTab = _tabIndex;
      _shuqiSource = shuqi;
      _tabIndex = shuqi ? 0 : _fanqieTab;
      // 书旗 id 是另一套命名空间，切来源后 ID 提示与 ID 结果都失效。
      _idQuery = null;
      _suggestions = const [];
      ++_suggestGeneration;
      _feeds = [for (final _ in _categories) _SearchFeed()];
    });
    // 未提交的联想词请求属于番茄，切来源后不该再回来。
    _suggestDebounce?.cancel();
    _activeRequest?.cancel();
    ++_requestGeneration;
    if (_query.isEmpty) return;
    unawaited(
      shuqi ? _searchShuqi(_query, _requestGeneration) : _loadTab(_tabIndex),
    );
  }

  /// 书旗搜索：单次返回、服务端不支持分页，结果全量落在第一个 feed。
  Future<void> _searchShuqi(String query, int generation) async {
    final feed = _feeds[0];
    setState(() {
      feed.loading = true;
      feed.error = null;
    });
    try {
      final loader = widget.shuqiSearchLoader ?? ApiClient.instance.shuqiSearch;
      final items = await loadShuqiSearch(loader, query);
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        feed.items
          ..clear()
          ..addAll(items);
        feed.seen
          ..clear()
          ..addAll(items.map((item) => '${item.kind}:${item.id}'));
        feed.hasMore = false;
        feed.initialized = true;
        feed.loading = false;
      });
    } catch (error) {
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        feed.loading = false;
        feed.error = userFacingError(error);
      });
    }
  }

  void _rememberQuery(String query) {
    final generation = ++_historyGeneration;
    setState(() {
      _history = mergeSearchHistory(_history, query);
      _historyLoading = false;
    });
    unawaited(_persistQuery(query, generation));
  }

  Future<void> _persistQuery(String query, int generation) async {
    try {
      final history = await _historyStore.add(query);
      if (mounted && generation == _historyGeneration) {
        setState(() => _history = history);
      }
    } catch (_) {
      // Search remains available even if local history persistence fails.
    }
  }

  Future<void> _removeHistory(String query) async {
    final generation = ++_historyGeneration;
    setState(() {
      final normalized = normalizeSearchQuery(query).toLowerCase();
      _history = _history
          .where((item) => item.toLowerCase() != normalized)
          .toList(growable: false);
    });
    try {
      final history = await _historyStore.remove(query);
      if (mounted && generation == _historyGeneration) {
        setState(() => _history = history);
      }
    } catch (_) {}
  }

  Future<void> _confirmClearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => XpAlertDialog(
        title: const Text('清空搜索历史'),
        content: const Text('确定清空全部搜索记录吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(
              foregroundColor: XpPalette.destructiveInk,
            ),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    ++_historyGeneration;
    setState(() => _history = const []);
    try {
      await _historyStore.clear();
    } catch (_) {}
  }

  void _showHistory() {
    _suggestDebounce?.cancel();
    _activeRequest?.cancel();
    ++_requestGeneration;
    ++_suggestGeneration;
    setState(() {
      _query = '';
      _idQuery = null;
      _draft = '';
      _suggestions = const [];
      _globalResultsByTab = {};
      _globalLoadingTabs = {};
      _globalQuery = '';
      _actressResult = null;
      _actressLoading = false;
      _actressQuery = '';
      _feeds = [for (final _ in _categories) _SearchFeed()];
    });
  }

  void _clearSearchInput() {
    _ctrl.clear();
    _showHistory();
  }

  Future<void> _loadMore() {
    if (_shuqiSource) {
      return _feeds[0].error != null
          ? _searchShuqi(_query, _requestGeneration)
          : Future<void>.value();
    }
    return _loadTab(_tabIndex);
  }

  Future<void> _loadId(String id) async {
    if (_feeds.first.loading || _feeds.first.initialized) return;
    final generation = _requestGeneration;
    setState(() {
      for (final feed in _feeds) {
        feed.loading = true;
        feed.error = null;
      }
    });
    try {
      _activeRequest?.cancel();
      final request = _activeRequest = BackendRequest();
      final item = await ApiClient.instance.withCancellation(
        request,
        () => (widget.idSearchLoader ?? ApiClient.instance.lookupMediaById)(id),
      );
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        for (var index = 0; index < _categories.length; index++) {
          final feed = _feeds[index];
          final kind = _categories[index].kind;
          if (item != null && (kind == null || kind == item.kind)) {
            feed.items.add(item);
          }
          feed.initialized = true;
          feed.loading = false;
          feed.hasMore = false;
        }
      });
    } catch (error) {
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        for (final feed in _feeds) {
          feed.loading = false;
          feed.error = userFacingError(error);
        }
      });
    }
  }

  // Note: 分类来源、游标与请求隔离见 .agents/notes/implemented/bug-fix/2026-09-10-search-categories.md
  List<DramaSiteSearchResult> get _globalResultsForTab =>
      _globalResultsByTab[_tabIndex] ?? const [];
  bool get _globalLoadingForTab => _globalLoadingTabs.contains(_tabIndex);

  /// 页签对应的全局搜索范围：综合不过滤；小说 / 漫画 / 听书按类型；
  /// 短剧 / 漫剧按视频站 + 短剧判据（站侧没有漫剧细分，与短剧同一池）。
  ({Set<ContentType>? types, bool shortDramaOnly}) _globalScopeFor(
    SearchCategory category,
  ) {
    switch (category) {
      case SearchCategory.general:
        return (types: null, shortDramaOnly: false);
      case SearchCategory.book:
        return (types: {ContentType.novel}, shortDramaOnly: false);
      case SearchCategory.video:
      case SearchCategory.manju:
        return (
          types: {ContentType.video, ContentType.mixed},
          shortDramaOnly: true,
        );
      case SearchCategory.manga:
        return (types: {ContentType.comic}, shortDramaOnly: false);
      case SearchCategory.audio:
        return (types: {ContentType.audio}, shortDramaOnly: false);
      case SearchCategory.sites:
        return (types: null, shortDramaOnly: false);
    }
  }

  /// 与 `Future.timeout(60 秒)` 同样的超时语义，但计时器显式持有、可
  /// 取消：源 Future 先落定则撤计时器；60 秒到时按 [timeoutValue] 落定；
  /// 页面 dispose 时 [_searchTimeouts] 里的计时器全部取消，不留
  /// pending timer。源 Future 本身不停（与 `Future.timeout` 一致，
  /// 只是超时后不再等它）；调用方仍按原有 generation 守卫处理过期结果。
  Future<T> _withCancellableSearchTimeout<T>(Future<T> source, T timeoutValue) {
    // 必须用同步完成器：`Future.timeout` 内部就是 Completer.sync()，
    // 完成时当轮就递到 await；普通 Completer 要多一个 microtask，
    // 单次 pump 后加载标记还没清掉，会多出一个转圈（回归见
    // search_page_test 'out of order category responses…'）。
    final completer = Completer<T>.sync();
    late final Timer timer;
    void finish() {
      _searchTimeouts.remove(timer);
      timer.cancel();
    }

    timer = Timer(const Duration(seconds: 60), () {
      _searchTimeouts.remove(timer);
      if (!completer.isCompleted) completer.complete(timeoutValue);
    });
    _searchTimeouts.add(timer);
    source.then(
      (value) {
        if (completer.isCompleted) return;
        finish();
        completer.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        finish();
        completer.completeError(error, stackTrace);
      },
    );
    return completer.future;
  }

  /// 综合 / 分类型页签下的全局站源搜索：与番茄后端搜索并行跑，按页签
  /// 缓存（换页签不重搜、换词重搜）；单站失败不影响整批（服务层保证）。
  Future<void> _ensureGlobalSearch() async {
    if (_shuqiSource || _query.isEmpty || _idQuery != null) return;
    final tabIndex = _tabIndex;
    if (_categories[tabIndex] == SearchCategory.sites) return;
    final query = _query;
    final needsReset = _globalQuery != query;
    if (!needsReset &&
        (_globalResultsByTab.containsKey(tabIndex) ||
            _globalLoadingTabs.contains(tabIndex))) {
      return;
    }
    final generation = _requestGeneration;
    setState(() {
      if (needsReset) {
        _globalResultsByTab = {};
        _globalLoadingTabs = {};
        _globalQuery = query;
      }
      _globalLoadingTabs = {..._globalLoadingTabs, tabIndex};
    });
    final scope = _globalScopeFor(_categories[tabIndex]);
    // 整体预算 60 秒：单站预算是 50 秒（见 searchGlobalTargets），整体
    // 封顶必须比它宽松，不截正常结果；但 searchAllSites 里本地库合并
    // 那段没有单站超时兜底——真机上 Hive 一旦卡住、测试假环境里异步
    // 文件操作永不落定（CRIT-014），这句 await 会永远挂在这里，加载
    // 标记清不掉、「正在搜索全部站点」转圈转到天荒地老、pumpAndSettle
    // 跟着超时。超时用可取消计时器（见 _withCancellableSearchTimeout，
    // 不用 Future.timeout：它的计时器外部无句柄，dispose 撤不掉）；
    // 超时 / 报错都按空结果处理，番茄结果不受影响；加载标记在下面的
    // setState 里一定清掉，不留永久转圈。
    // 渐进上屏：快站结果先显示，不等几百站全搜完；120ms
    // 合并一次 setState，防结果洪峰逐站重建整页。
    final progressive = <DramaSiteSearchResult>[];
    Timer? flush;
    void onResult(DramaSiteSearchResult result) {
      if (!mounted || generation != _requestGeneration) return;
      if (progressive.any((r) => r.siteId == result.siteId)) return;
      progressive.add(result);
      flush ??= Timer(const Duration(milliseconds: 120), () {
        flush = null;
        if (!mounted || generation != _requestGeneration) return;
        setState(() {
          _globalResultsByTab = {
            ..._globalResultsByTab,
            tabIndex: List.of(progressive),
          };
        });
      });
    }

    List<DramaSiteSearchResult> results;
    try {
      results = await _withCancellableSearchTimeout(
        searchAllSites(
          query,
          types: scope.types,
          shortDramaOnly: scope.shortDramaOnly,
          siteIds: widget.initialSiteIds,
          onResult: onResult,
        ),
        const <DramaSiteSearchResult>[],
      );
    } catch (_) {
      results = const [];
    } finally {
      flush?.cancel();
    }
    // 超时兜底回空时保留已渐进上屏的结果，不闪没。
    if (results.isEmpty && progressive.isNotEmpty) {
      results = List.of(progressive);
    }
    if (!mounted) return;
    if (generation != _requestGeneration) {
      // 过期请求不写结果，但要把加载标记清掉：切来源会换 generation 而
      // 查询不变，不清的话该页签会被 loading 守卫永久拦住、再也搜不出。
      setState(() {
        _globalLoadingTabs = {..._globalLoadingTabs}..remove(tabIndex);
      });
      return;
    }
    setState(() {
      _globalResultsByTab = {..._globalResultsByTab, tabIndex: results};
      _globalLoadingTabs = {..._globalLoadingTabs}..remove(tabIndex);
    });
  }

  /// 演员库段常开（门禁已删，空壳版去游戏，2026-12-10）。
  bool get _actressSearchEnabled => widget.actressSearchEnabled ?? true;

  /// 演员库段取数：注入优先；没注入但页面带了别的 loader
  /// （离线/测试形态）时不走生产，与联想词/热搜同一约定。
  ActressGlobalSearchLoader? get _actressLoader {
    if (widget.actressSearchLoader != null) return widget.actressSearchLoader;
    if (widget.searchLoader != null ||
        widget.idSearchLoader != null ||
        widget.shuqiSearchLoader != null) {
      return null;
    }
    return loadActressGlobalSearch;
  }

  bool get _onGeneralTab => _categories[_tabIndex] == SearchCategory.general;

  /// 演员库段对当前结果态是否可见（加载中也算：不出段的话
  /// 番茄空态会抢先收尾）。只在综合页签、非书旗、非 ID 直查
  /// 时存在；_actressResult 只在这些条件下被写入，这里再按
  /// 页签收一遍，切走页签不串段。
  bool get _showActress =>
      _onGeneralTab &&
      (_actressLoading ||
          (_actressResult != null && !_actressResult!.isEmpty) ||
          // 网盘段同理：只有网盘命中时也不让番茄空态抢先收尾。
          _cloudLoading ||
          _cloudItems.isNotEmpty);

  /// 综合页签下的演员库段搜索：与全局站源搜索并行跑，按词
  /// 缓存（换页签不重搜、换词重搜）；没库/取数失败回 null，
  /// 段静默不出，不影响番茄与站源结果。超时与全局段同口径
  /// （60 秒可取消计时器，见 _withCancellableSearchTimeout）。
  Future<void> _ensureActressSearch() async {
    if (_shuqiSource || _query.isEmpty || _idQuery != null) return;
    if (!_onGeneralTab) return;
    if (!_actressSearchEnabled) return;
    final loader = _actressLoader;
    if (loader == null) return;
    if (_actressQuery == _query &&
        (_actressResult != null || _actressLoading)) {
      return;
    }
    final generation = _requestGeneration;
    final query = _query;
    setState(() {
      _actressLoading = true;
      _actressQuery = query;
      _actressResult = null;
    });
    ActressGlobalSearchResult? result;
    try {
      result = await _withCancellableSearchTimeout<ActressGlobalSearchResult?>(
        loader(query),
        null,
      );
    } catch (_) {
      result = null;
    }
    if (!mounted) return;
    setState(() {
      _actressLoading = false;
      // 过期词的结果不写，但加载标记要清（与全局段同口径）。
      if (generation == _requestGeneration) _actressResult = result;
    });
  }

  /// 网盘段搜索：刮削池内存匹配（池子进程级缓存，见
  /// searchScrapedWorks），与演员库段并行、按词缓存；离线
  /// 注入形态（测试）不走生产，与演员库段同一约定。
  Future<void> _ensureCloudSearch() async {
    if (_shuqiSource || _query.isEmpty || _idQuery != null) return;
    if (!_onGeneralTab) return;
    if (widget.searchLoader != null ||
        widget.idSearchLoader != null ||
        widget.shuqiSearchLoader != null) {
      return;
    }
    if (_cloudQuery == _query && (_cloudTotal > 0 || _cloudLoading)) {
      return;
    }
    final generation = _requestGeneration;
    final query = _query;
    setState(() {
      _cloudLoading = true;
      _cloudQuery = query;
      _cloudItems = const [];
      _cloudTotal = 0;
    });
    final result = await searchScrapedWorks(query, limit: 12);
    if (!mounted) return;
    setState(() {
      _cloudLoading = false;
      if (generation == _requestGeneration) {
        _cloudItems = result.items;
        _cloudTotal = result.total;
      }
    });
  }

  /// 网盘段 sliver：段头带命中总数，网格卡与演员库作品卡
  /// 同形态；没命中整段不出（诚实空态由综合页其余段收尾）。
  List<Widget> _cloudSectionSlivers(BuildContext context, double width) {
    if (!_onGeneralTab || _cloudItems.isEmpty) return const [];
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(homeGutter, 20, homeGutter, 8),
          child: Text(
            '网盘 · 刮削作品（共 $_cloudTotal 部）',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: homeGutter),
        sliver: SliverGrid(
          gridDelegate: homeShelfDelegate(context, width),
          delegate: SliverChildBuilderDelegate((context, i) {
            final item = _cloudItems[i];
            return ActressSearchWorkCard(
              row: {
                'vodId': item.id,
                'title': item.title,
                'pic': item.cover,
                'code': item.ep,
              },
              onTap: () => unawaited(_openCloudWorkFromSearch(item)),
            );
          }, childCount: _cloudItems.length),
        ),
      ),
    ];
  }

  /// 网盘作品点开：先种条目再直达详情播放，不进网盘界面、
  /// 不下钻文件夹（与首页推荐刮削条目同一条路）。
  Future<void> _openCloudWorkFromSearch(MediaItem item) async {
    final siteId = item.source.startsWith('engine:')
        ? item.source.substring('engine:'.length)
        : item.source;
    if (siteId.startsWith('cloud:') && item.ep.isNotEmpty) {
      try {
        final client = await SourceRegistry.instance.clientFor(siteId);
        if (client is CloudDriveContentClient) {
          await client.seedFileEntry(
            fileId: CloudDriveEngine.fileIdOf(item.seriesId ?? item.id),
            fileName: item.ep,
            isFolder: false,
          );
        }
      } catch (_) {
        // 种不成也照常开详情，详情侧如实报错不假装。
      }
      if (!mounted) return;
    }
    await openDramaSiteItem(
      context,
      siteId,
      DramaSiteItem(
        id: item.seriesId ?? item.id,
        title: item.title,
        cover: item.cover,
        remark: item.ep,
      ),
    );
  }

  Future<void> _loadSiteSearch() async {
    if (_query.isEmpty || _siteLoading || _siteQuery == _query) return;
    final generation = _requestGeneration;
    setState(() => _siteLoading = true);
    // 与 _ensureGlobalSearch 同款封顶：searchAllDramaSites 末尾的本地库合并
    // 没有整体超时兜底，测试假环境里异步文件操作永不落定（CRIT-014），
    // 真机上 Hive 卡住或抛错时 _siteLoading 同样清不掉、站源页签被守卫
    // 永久拦住。超时用可取消计时器（见 _withCancellableSearchTimeout，
    // 不用 Future.timeout：它的计时器外部无句柄，dispose 撤不掉）；
    // 超时 / 报错按空结果处理，加载标记一定清掉。
    final progressive = <DramaSiteSearchResult>[];
    Timer? flush;
    void onResult(DramaSiteSearchResult result) {
      if (!mounted || generation != _requestGeneration) return;
      if (progressive.any((r) => r.siteId == result.siteId)) return;
      progressive.add(result);
      flush ??= Timer(const Duration(milliseconds: 120), () {
        flush = null;
        if (!mounted || generation != _requestGeneration) return;
        setState(() => _siteResults = List.of(progressive));
      });
    }

    List<DramaSiteSearchResult> results;
    try {
      results = await _withCancellableSearchTimeout(
        searchAllDramaSites(
          _query,
          siteIds: widget.initialSiteIds,
          onResult: onResult,
        ),
        const <DramaSiteSearchResult>[],
      );
    } catch (_) {
      results = const [];
    } finally {
      flush?.cancel();
    }
    if (results.isEmpty && progressive.isNotEmpty) {
      results = List.of(progressive);
    }
    if (!mounted) return;
    if (generation != _requestGeneration) {
      // 过期请求不写结果，但要把加载标记清掉，否则站源页签再也搜不出。
      setState(() => _siteLoading = false);
      return;
    }
    setState(() {
      _siteResults = results;
      _siteQuery = _query;
      _siteLoading = false;
    });
  }

  Future<void> _loadTab(int index) async {
    if (_shuqiSource) return;
    if (_categories[index] == SearchCategory.sites) {
      return _loadSiteSearch();
    }
    if (_idQuery != null) return _loadId(_idQuery!);
    // 全局站源搜索与番茄后端搜索并行：覆盖 _search / _selectTab /
    // _selectSource / _loadMore 全部入口；分页重复调 _loadTab 时缓存
    // 命中不再重跑（见 _ensureGlobalSearch 的守卫）。
    unawaited(_ensureGlobalSearch());
    // 演员库段同路并行（只在综合页签、门禁内细判）。
    unawaited(_ensureActressSearch());
    // 网盘段同路并行（全剧搜索包括网盘，2026-12-12 用户令）。
    unawaited(_ensureCloudSearch());
    final feed = _feeds[index];
    if (_query.isEmpty || feed.loading || (feed.initialized && !feed.hasMore)) {
      return;
    }

    final generation = _requestGeneration;
    final category = _categories[index];
    final offset = feed.nextOffset;
    setState(() {
      feed.loading = true;
      feed.error = null;
    });

    try {
      final loader = widget.searchLoader ?? ApiClient.instance.searchTabs;
      _activeRequest?.cancel();
      final request = _activeRequest = BackendRequest();
      final tabs = await ApiClient.instance.withCancellation(
        request,
        () => loader(_query, tabType: category.tabType, offset: offset),
      );
      if (!mounted || generation != _requestGeneration) return;

      final sources = tabs
          .where(
            (tab) =>
                tab.title == category.sourceTitle ||
                tab.title == category.title,
          )
          .toList();
      final page = separateManjuSearchTabs(sources).firstWhere(
        (tab) =>
            tab.title == category.title ||
            (category == SearchCategory.book &&
                tab.title == category.sourceTitle),
        orElse: () => SearchTab(title: category.title, items: []),
      );
      final before = feed.items.where(_matchesScore).length;
      setState(() {
        for (final item in page.items) {
          if (item.id.isEmpty ||
              (category.kind != null && item.kind != category.kind)) {
            continue;
          }
          if (feed.seen.add('${item.kind}:${item.id}')) feed.items.add(item);
        }
        final next = page.nextOffset;
        feed.hasMore = page.hasMore != false && next != null && next > offset;
        if (feed.hasMore) feed.nextOffset = next!;
        feed.initialized = true;
        feed.loading = false;
      });
      // A filtered-empty or duplicate page can still advance. Leave a manual
      // continuation instead of chaining requests without new visible results.
      if (feed.items.where(_matchesScore).length > before) {
        _scheduleLoadMoreIfNeeded(index, generation);
      }
    } catch (e) {
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        feed.loading = false;
        feed.error = userFacingError(e);
      });
    }
  }

  void _onScroll() {
    if (_idQuery != null) return;
    final feed = _feeds[_tabIndex];
    if (!_scrollController.hasClients ||
        !feed.initialized ||
        feed.error != null) {
      return;
    }
    if (_scrollController.position.extentAfter < _paginationThreshold) {
      _loadMore();
    }
  }

  void _scheduleLoadMoreIfNeeded(int index, int generation) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && index == _tabIndex && generation == _requestGeneration) {
        _onScroll();
      }
    });
  }

  @override
  void dispose() {
    ++_requestGeneration;
    ++_suggestGeneration;
    _activeRequest?.cancel();
    _suggestDebounce?.cancel();
    _draftDebounce?.cancel();
    // 可取消超时计时器：在途搜索的 60 秒计时器在这里撤掉，不留
    // pending timer（Future.timeout 的计时器做不到这一点）。
    for (final timer in _searchTimeouts) {
      timer.cancel();
    }
    _searchTimeouts.clear();
    _scrollController.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final feed = _feeds[_tabIndex];

    return PopScope(
      canPop: _inlineActressName == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _inlineActressName = null);
      },
      child: MoyiPageBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            titleSpacing: 0,
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            title: Container(
              constraints: const BoxConstraints(minHeight: 40),
              margin: const EdgeInsets.only(right: homeGutter),
              decoration: BoxDecoration(
                color: moyiDarkCardFill,
                border: Border.all(color: moyiDarkCardBorder),
                borderRadius: BorderRadius.circular(20),
              ),
              child: TextField(
                controller: _ctrl,
                autofocus: widget.autofocus,
                textInputAction: TextInputAction.search,
                style: const TextStyle(fontSize: 14, color: Colors.white),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '搜索名称或作品 ID',
                  hintStyle: TextStyle(fontSize: 13.5, color: moyiMutedOnDark),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  suffixIconConstraints: const BoxConstraints(minWidth: 48),
                  suffixIcon: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _ctrl,
                    builder: (context, value, _) => Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (value.text.isNotEmpty)
                          IconButton(
                            tooltip: '清空',
                            icon: Icon(
                              LucideIcons.x,
                              size: 16,
                              color: moyiMutedOnDark,
                            ),
                            onPressed: _clearSearchInput,
                          ),
                        IconButton(
                          tooltip: '搜索',
                          icon: Icon(
                            LucideIcons.search,
                            size: 17,
                            color: moyiGold,
                          ),
                          onPressed: () => _search(_ctrl.text),
                        ),
                      ],
                    ),
                  ),
                ),
                onChanged: _onQueryChanged,
                onSubmitted: _search,
              ),
            ),
          ),
          // 结果与作品同页切换（IndexedStack 保活结果；
          // Visibility 保活层会挡上层点击，不用）。
          body: IndexedStack(
            index: _inlineActressName == null ? 0 : 1,
            children: [
              Column(
                children: [
                  SearchScopeBar(
                    categories: [
                      for (final category in _categories) category.title,
                    ],
                    selectedIndex: _tabIndex,
                    shuqi: _shuqiSource,
                    onSelectCategory: _selectTab,
                    onSelectSource: _selectSource,
                  ),
                  Expanded(
                    child: Align(
                      alignment: Alignment.topCenter,
                      // 与首页同一个阅读宽度：非 Windows 压到 840dp 并居中。
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: isWindowsDesktop ? double.infinity : 840,
                        ),
                        child: _content(context, feed),
                      ),
                    ),
                  ),
                ],
              ),
              _inlineActressName == null
                  ? const SizedBox.shrink()
                  : _inlineActressWorks(context),
            ],
          ),
        ),
      ),
    );
  }

  /// 当前页作品覆盖层：测试注入 builder 时摆注入件（带返回
  /// 行），生产走按名内嵌作品（本地有人详情、没人按名搜）。
  Widget _inlineActressWorks(BuildContext context) {
    final name = _inlineActressName!;
    final builder = widget.actressPageBuilder;
    if (builder != null) {
      return ColoredBox(
        key: const ValueKey('search-inline-actress'),
        color: moyiSheetFillNow,
        child: Column(
          children: [
            Row(
              children: [
                TextButton.icon(
                  key: const ValueKey('search-inline-actress-back'),
                  onPressed: () => setState(() => _inlineActressName = null),
                  icon: const Icon(Icons.arrow_back_rounded),
                  label: const Text('返回'),
                ),
                Expanded(child: Text(name)),
              ],
            ),
            Expanded(child: builder(context, name)),
          ],
        ),
      );
    }
    return ActressInlineWorks(
      key: ValueKey('search-inline-actress-$name'),
      name: name,
      repository: XiuxianAppRepository.shared,
      store: LocalStore.instance,
      onClose: () => setState(() => _inlineActressName = null),
    );
  }

  Widget _content(BuildContext context, _SearchFeed feed) {
    if (_showSuggestions) {
      return SearchSuggestionList(suggestions: _suggestions, onSelect: _search);
    }
    // 输入框里的文字还没执行：只留过滤后的历史，不闪回热搜，也不显示
    // 属于结果区的工具条。
    if (_refining) return _discoveryView(context, showToolbar: false);
    if (_query.isEmpty) return _discoveryView(context, showToolbar: true);
    return _resultsView(context, feed);
  }

  Widget _resultsView(BuildContext context, _SearchFeed feed) {
    if (_categories[_tabIndex] == SearchCategory.sites) {
      return _siteResultsView(context);
    }
    // 全局站源结果与番茄结果并列：站源有结果 / 加载中时，不再只按番茄
    // 的空态 / 失败态收尾，站源区照常展示（失败壳的重试脚仍在 _resultItems 里）。
    // 演员库段同理（综合页签）：段在就不让番茄空态抢先收尾。
    final showGlobal = _globalResultsForTab.isNotEmpty || _globalLoadingForTab;
    if (!feed.initialized && feed.loading && !showGlobal && !_showActress) {
      return _resultsShell(
        context,
        const Center(child: CircularProgressIndicator()),
      );
    }
    if (!feed.initialized &&
        feed.error != null &&
        !showGlobal &&
        !_showActress) {
      return _resultsShell(
        context,
        Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  feed.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                _paginationFooter(context, feed),
              ],
            ),
          ),
        ),
      );
    }
    final items = feed.items.where(_matchesScore).toList(growable: false);
    if (items.isEmpty && !showGlobal && !_showActress) {
      return _resultsShell(
        context,
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _idQuery != null
                    ? (_feeds.first.items.isEmpty
                          ? '未找到该 ID 对应的作品'
                          : '该分类下没有匹配的作品')
                    : (!_shuqiSource && _minimumScore > 0
                          ? '已加载结果中暂无达到评分的作品'
                          : (feed.hasMore ? '当前页暂无匹配结果' : '无结果')),
                style: TextStyle(color: moyiBodyOnDark),
              ),
              if (_idQuery == null && !_shuqiSource && _minimumScore > 0)
                TextButton(
                  onPressed: () => setState(() => _minimumScore = 0),
                  style: TextButton.styleFrom(foregroundColor: moyiGold),
                  child: const Text('清除评分筛选'),
                ),
              if (feed.hasMore || feed.loading || feed.error != null)
                _paginationFooter(context, feed),
            ],
          ),
        ),
      );
    }
    return _resultItems(context, feed, items);
  }

  /// 结果态的外壳：工具条是内容区第一行，ID 提示行只在结果态出现。
  /// 空结果 / 首屏加载 / 首屏失败没有可滚动内容，也沿用同一层工具条。
  Widget _resultsShell(BuildContext context, Widget body) => Column(
    children: [
      _toolbar(context),
      if (_idQuery != null)
        SearchIdLookupHint(
          onKeywordSearch: () => _search(_ctrl.text, asKeyword: true),
        ),
      Expanded(child: body),
    ],
  );

  Widget _toolbar(BuildContext context) => SearchContentToolbar(
    shuqi: _shuqiSource,
    scoreEnabled: _idQuery == null,
    minimumScore: _minimumScore,
    onMinimumScore: _selectMinimumScore,
    listView: _listView,
    onToggleLayout: _toggleLayout,
    showRatingHint: _idQuery == null && !_shuqiSource && _minimumScore > 0,
  );

  /// 空查询时的发现区：搜索历史在前、热搜在后（版式在 [SearchDiscoveryView]）。
  Widget _discoveryView(BuildContext context, {required bool showToolbar}) =>
      SearchDiscoveryView(
        leading: showToolbar ? _toolbar(context) : null,
        hot: _shuqiSource ? HotSearch.empty : _hot,
        history: _history,
        historyLoading: _historyLoading,
        filter: normalizeSearchQuery(_ctrl.text).toLowerCase(),
        onSearch: _search,
        onClearHistory: _confirmClearHistory,
        onRemoveHistory: _removeHistory,
      );

  Widget _siteResultsView(BuildContext context) {
    if (_siteLoading && _siteResults.isEmpty) {
      return _resultsShell(
        context,
        const Center(child: CircularProgressIndicator()),
      );
    }
    if (_siteResults.isEmpty) {
      return _resultsShell(
        context,
        Center(
          child: Text('站源里没有搜到相关内容', style: TextStyle(color: moyiBodyOnDark)),
        ),
      );
    }
    return _resultsShell(
      context,
      LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          return CustomScrollView(
            slivers: [
              for (final group in _siteResults)
                SliverMainAxisGroup(
                  slivers: [
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                        child: Text(
                          '${group.siteName} · ${group.items.length} 部',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: homeGutter,
                      ),
                      sliver: SliverGrid(
                        gridDelegate: homeShelfDelegate(context, width),
                        delegate: SliverChildBuilderDelegate((context, i) {
                          final item = group.items[i];
                          return HomeMediaCard(
                            item: MediaItem(
                              id: item.id,
                              title: item.title,
                              cover: item.cover,
                              author: '',
                              badge: '',
                              ep: item.remark,
                              kind: videoCardKindForSite(
                                group.siteId,
                                group.siteName,
                              ),
                            ),
                            coverWidth: homeShelfCardWidth(context, width),
                            onTap: () =>
                                openDramaSiteItem(context, group.siteId, item),
                          );
                        }, childCount: group.items.length),
                      ),
                    ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _resultItems(
    BuildContext context,
    _SearchFeed feed,
    List<MediaItem> items,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // 网格与首页同一套：16dp 栏距、12dp 列距、HomeMediaCard。
        final width = constraints.maxWidth - homeGutter * 2;
        return CustomScrollView(
          key: ValueKey((
            _requestGeneration,
            _tabIndex,
            _minimumScore,
            _listView,
          )),
          controller: _scrollController,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            SliverToBoxAdapter(child: _toolbar(context)),
            if (_idQuery != null)
              SliverToBoxAdapter(
                child: SearchIdLookupHint(
                  onKeywordSearch: () => _search(_ctrl.text, asKeyword: true),
                ),
              ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(homeGutter, 12, homeGutter, 0),
              sliver: _listView
                  ? SliverList.builder(
                      itemCount: items.length,
                      itemBuilder: (context, i) =>
                          _resultRow(context, items[i]),
                    )
                  : SliverGrid(
                      gridDelegate: homeShelfDelegate(context, width),
                      delegate: SliverChildBuilderDelegate((context, i) {
                        final item = items[i];
                        return HomeMediaCard(
                          item: item,
                          coverWidth: homeShelfCardWidth(context, width),
                          showLength: true,
                          onTap: () => _openItem(item),
                        );
                      }, childCount: items.length),
                    ),
            ),
            ..._actressSectionSlivers(context, width),
            ..._cloudSectionSlivers(context, width),
            ..._globalSectionSlivers(context, width),
            if (_idQuery == null)
              SliverToBoxAdapter(child: _paginationFooter(context, feed)),
          ],
        );
      },
    );
  }

  /// 综合页签下的演员库两段：番茄网格之下、全部站点区之上。
  /// 组件与版式在 actress_search_sections.dart；这里只管页签
  /// 守卫与跳转落点。
  List<Widget> _actressSectionSlivers(BuildContext context, double width) {
    if (!_onGeneralTab) return const [];
    return actressSearchSectionSlivers(
      context: context,
      width: width,
      loading: _actressLoading,
      result: _actressResult,
      onActress: _openActressFromSearch,
      onWork: _openActressWorkFromSearch,
      onMoreActresses: _openActressMoreFromSearch,
      onMoreWorks: _openActressWorksMoreFromSearch,
    );
  }

  void _pushActressRoute(Widget page) {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
  }

  /// 演员卡落点：当前页看她的作品（2026-12-16 用户令：
  /// 点女优头像不跳转页面），内嵌覆盖搜索结果，返回回结果。
  void _openActressFromSearch(String name) {
    setState(() => _inlineActressName = name);
  }

  /// 作品卡落点：作品详情页（页内起播那条现行链）。详情页里
  /// 再点演员/标签/番号时，先退详情再落到演员库对应下钻，
  /// 与演员库页内回调同口径。
  void _openActressWorkFromSearch(Map<String, dynamic> row) {
    final vodId = (row['vodId'] ?? '').toString();
    if (vodId.isEmpty) return;
    final builder = widget.actressWorkPageBuilder;
    _pushActressRoute(
      builder != null
          ? builder(context, vodId)
          : ActressWorkDetailPage.local(
              vodId: vodId,
              fallback: ActressLibraryDbFallback.shared,
              repository: XiuxianAppRepository.shared,
              onActress: (name) {
                Navigator.of(context).pop();
                _openActressFromSearch(name);
              },
              onTag: (tag) {
                Navigator.of(context).pop();
                _pushActressRoute(
                  // 标签下钻落点（整搬批切片 4）：退役原生页的
                  // 按标签筛作品随整搬撤下，改落演员库主页按
                  // 标签词搜作品流；按人筛标签在人物页内另有
                  // 标签弹窗（模块自带）。
                  ActressNvkuPage(
                    repository: XiuxianAppRepository.shared,
                    store: LocalStore.instance,
                    initialQuery: tag,
                  ),
                );
              },
              onSearchCode: (code) {
                Navigator.of(context).pop();
                _pushActressRoute(SearchPage(initialQuery: code));
              },
            ),
    );
  }

  /// 演员段「更多」落点：女优名单页按名筛选。
  void _openActressMoreFromSearch() {
    final builder = widget.actressMoreActressesBuilder;
    _pushActressRoute(
      builder != null
          ? builder(context, _query)
          : ActressListPage(
              repository: XiuxianAppRepository.shared,
              store: LocalStore.instance,
              externalSearch: TextEditingController(text: _query),
            ),
    );
  }

  /// 作品段「更多」落点：演员库统一搜索（女优库段按番号/
  /// 片名出作品，与页内手打搜索同一条路）。
  void _openActressWorksMoreFromSearch() {
    final builder = widget.actressMoreWorksBuilder;
    _pushActressRoute(
      builder != null
          ? builder(context, _query)
          : ActressNvkuPage(
              repository: XiuxianAppRepository.shared,
              store: LocalStore.instance,
              initialQuery: _query,
            ),
    );
  }

  /// 综合 / 分类型页签下的「全部站点」区：番茄网格之下、分页脚之上。
  /// 加载中显示一行提示；有结果按站分组、组头标站名 + 类型 + 部数；
  /// 搜完没结果就不出这个区（不跟番茄空态抢话）。
  List<Widget> _globalSectionSlivers(BuildContext context, double width) {
    final results = _globalResultsForTab;
    if (_globalLoadingForTab && results.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(homeGutter, 20, homeGutter, 8),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: moyiMutedOnDark,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '正在搜索全部站点…',
                  style: TextStyle(fontSize: 13, color: moyiMutedOnDark),
                ),
              ],
            ),
          ),
        ),
      ];
    }
    if (results.isEmpty) return const [];
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(homeGutter, 20, homeGutter, 4),
          child: Text(
            _globalLoadingForTab
                ? '全部站点 · 已出 ${results.length} 个站，继续搜索中…'
                : '全部站点 · ${results.length} 个站有结果',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
        ),
      ),
      for (final group in results)
        SliverMainAxisGroup(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  homeGutter,
                  12,
                  homeGutter,
                  8,
                ),
                child: Text(
                  '${group.siteName} · ${globalSearchTypeLabel(group.contentType)} · ${group.items.length} 部',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: homeGutter),
              sliver: SliverGrid(
                gridDelegate: homeShelfDelegate(context, width),
                delegate: SliverChildBuilderDelegate((context, i) {
                  final item = group.items[i];
                  return HomeMediaCard(
                    item: MediaItem(
                      id: item.id,
                      title: item.title,
                      cover: item.cover,
                      author: '',
                      badge: '',
                      ep: item.remark,
                      kind: _globalCardKind(group),
                    ),
                    coverWidth: homeShelfCardWidth(context, width),
                    onTap: () => openDramaSiteItem(
                      context,
                      group.siteId,
                      item,
                      readingCore: group.readingCore,
                      // 搜索分组已按品类分好：形态信号传下去，混合源
                      // 小说不落影视详情丢听书入口。
                      preferReadingKind: switch (group.contentType) {
                        ContentType.novel => 'novel',
                        ContentType.comic => 'comic',
                        ContentType.audio => 'audio',
                        _ => '',
                      },
                    ),
                  );
                }, childCount: group.items.length),
              ),
            ),
          ],
        ),
    ];
  }

  /// 全局搜索卡片 kind：阅读站按内容类型（小说 / 漫画 / 听书），视频站
  /// 沿用站源视图的短剧 / 影视判据。
  String _globalCardKind(DramaSiteSearchResult group) =>
      switch (group.contentType) {
        ContentType.novel => 'book',
        ContentType.comic => 'manga',
        ContentType.audio => 'audio',
        ContentType.music => 'music',
        _ => videoCardKindForSite(group.siteId, group.siteName),
      };

  Widget _resultRow(BuildContext context, MediaItem item) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openItem(item),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 13),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: moyiDarkCardBorder, width: 0.5),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                // Length is what separates a 500-chapter grind from a
                // 100-chapter one, so it belongs next to the kind instead of
                // only on the detail page. Novels carry `word_number`;
                // dramas/manju carry an episode count in `ep`.
                [
                  if (item.author.isNotEmpty) item.author,
                  kindLabels[item.kind] ?? item.kind,
                  if (mediaLengthLabel(item).isNotEmpty) mediaLengthLabel(item),
                  if (item.score != null)
                    '${item.score!.toStringAsFixed(1)}分'
                  // 书旗条目没有上游评分，不再逐行补「暂无评分」。
                  else if (!isShuqiItem(item))
                    '暂无评分',
                ].join(' · '),
                style: TextStyle(color: moyiMutedOnDark, fontSize: 11.5),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 流尾三态：加载中 / 失败可重试 / 没有更多了。文案与首页流尾一致，字号
  /// 按搜索页的次级信息降到 12sp；文字用次级色，底部让出系统导航栏。
  Widget _paginationFooter(BuildContext context, _SearchFeed feed) {
    final style = TextStyle(fontSize: 12, height: 1.2, color: moyiMutedOnDark);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    if (feed.loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: moyiMutedOnDark,
            ),
          ),
        ),
      );
    }
    if (feed.error != null) {
      return Padding(
        padding: EdgeInsets.only(top: 16, bottom: 24 + safeBottom),
        child: GestureDetector(
          onTap: _loadMore,
          behavior: HitTestBehavior.opaque,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Center(child: Text('加载失败，点击重试', style: style)),
          ),
        ),
      );
    }
    if (!feed.hasMore) {
      return Padding(
        padding: EdgeInsets.only(top: 16, bottom: 24 + safeBottom),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(width: 12, height: 1, color: moyiMutedOnDark),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text('没有更多了', style: style),
              ),
              Container(width: 12, height: 1, color: moyiMutedOnDark),
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.only(top: 8, bottom: 24 + safeBottom),
      child: Center(
        child: TextButton(
          onPressed: _loadMore,
          style: TextButton.styleFrom(
            foregroundColor: moyiMutedOnDark,
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text(
            '加载更多',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
          ),
        ),
      ),
    );
  }

  void _selectTab(int index) {
    // 书旗来源下分类页签置灰，退出书旗只能点范围条右端的「番茄」。
    if (_shuqiSource || index == _tabIndex) return;
    setState(() => _tabIndex = index);
    if (_query.isEmpty) return;
    final feed = _feeds[index];
    if (!feed.initialized && feed.error == null) {
      _loadTab(index);
    } else {
      _scheduleLoadMoreIfNeeded(index, _requestGeneration);
    }
  }

  void _openItem(MediaItem item) {
    openBookDetail(context, item);
  }
}

/// 搜索页的分类页签。
///
/// 公开是给分区入口用的：短剧分区的搜索要带上频道语境（漫剧频道落「漫剧」、
/// 其余频道落「短剧」），[SearchPage.initialCategory] 直接收这个枚举。
enum SearchCategory {
  general('综合', 1),
  book('小说', 3, 'book'),
  video('短剧', 11, 'video'),
  manju('漫剧', 11, 'manju'),
  manga('漫画', 8, 'manga'),
  audio('听书', 2, 'audio'),
  sites('站源', 0);

  const SearchCategory(this.title, this.tabType, [this.kind]);

  final String title;
  final int tabType;
  final String? kind;

  String get sourceTitle => switch (this) {
    book => '书籍',
    manju => '短剧',
    _ => title,
  };
}

class _SearchFeed {
  final items = <MediaItem>[];
  final seen = <String>{};
  bool initialized = false;
  bool loading = false;
  bool hasMore = false;
  int nextOffset = 0;
  String? error;
}
