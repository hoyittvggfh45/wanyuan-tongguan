import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/home_cell.dart';
import '../models/media_item.dart';
import '../services/api_client.dart';
import '../services/app_log.dart';
import '../services/backend_transport.dart';
import '../services/drama_site_content.dart';
import '../services/home_feed_cache.dart';
import '../services/home_page_affinity.dart';
import '../services/midnight_gate.dart';
import '../services/section_refresh_gate.dart';
import '../services/source_registry.dart';
import '../services/user_facing_error.dart';
import '../widgets/home/home_tab_bar.dart';

typedef HomepageLoader =
    Future<HomepagePage> Function({int tabType, int offset, String? sessionId});

/// 生产加载器（[ApiClient.homepagePage]）的形状。
///
/// 顶栏选中下标是这一页自己的状态，测试里的 loader 只关心 `tabType`，
/// 所以注入点保持 [HomepageLoader] 的宽签名，真正要下发的下标在
/// [_loadInitial] / [_loadNext] 里按形状喂给生产加载器。
typedef HomepageLoaderWithIndex =
    Future<HomepagePage> Function({
      int tabType,
      int offset,
      String? sessionId,
      int? tabIndex,
      int? lastTabIndex,
    });
typedef SearchTabsLoader =
    Future<List<SearchTab>> Function(String query, {int page});
typedef CategorySearchLoader = Future<List<SearchTab>> Function({int offset});

/// Immutable view-model of the home recommendation feed.
class HomeState {
  final List<MediaItem> items;

  /// The same page keeping upstream block boundaries (see [HomeCell]).
  ///
  /// Empty when the payload had no recognisable blocks, or when the page came
  /// from the disk cache. Callers that render blocks must fall back to [items]
  /// rather than showing nothing.
  final List<HomeCell> cells;

  /// 这份 [cells] 属于哪个顶栏分类（加载它的那个 tab 的下标）。
  ///
  /// 渲染区块前必须拿它和 [tabIndex] 比一次：上游曾把 `tab_index` 写死成 0，
  /// 于是「听书」里画出了推荐榜。请求侧已经修好，这里让数据自己声明归属，
  /// 页面就不必猜这份区块是谁的。`null` 表示来源没有声明（旧快照/测试构造），
  /// 此时按原来的方式照常渲染。
  final int? cellsTabIndex;

  final int tabIndex;

  /// 服务端下发的顶栏分类（`data.tab_item`）。空时调用方用 [HomeNotifier.tabs]
  /// 的本地兜底表。
  final List<HomeTabItem> tabs;

  final bool isLoading;
  final bool isLoadMore;
  final bool hasMore;
  final String? error;

  const HomeState({
    this.items = const [],
    this.cells = const [],
    this.cellsTabIndex,
    this.tabs = const [],
    this.tabIndex = 0,
    this.isLoading = false,
    this.isLoadMore = false,
    this.hasMore = true,
    this.error,
  });

  HomeState copyWith({
    List<MediaItem>? items,
    List<HomeCell>? cells,
    int? cellsTabIndex,
    bool clearCellsTabIndex = false,
    List<HomeTabItem>? tabs,
    int? tabIndex,
    bool? isLoading,
    bool? isLoadMore,
    bool? hasMore,
    String? error,
    bool clearError = false,
  }) {
    return HomeState(
      items: items ?? this.items,
      cells: cells ?? this.cells,
      // 区块换了归属要能一起改；没给就沿用上一次的归属。
      cellsTabIndex: clearCellsTabIndex
          ? null
          : (cellsTabIndex ?? this.cellsTabIndex),
      tabs: tabs ?? this.tabs,
      tabIndex: tabIndex ?? this.tabIndex,
      isLoading: isLoading ?? this.isLoading,
      isLoadMore: isLoadMore ?? this.isLoadMore,
      hasMore: hasMore ?? this.hasMore,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// Mutable pagination state owned by exactly one tab.
class _TabFeed {
  List<MediaItem> items = [];

  /// Upstream blocks for the current page; empty when none were recognised.
  List<HomeCell> cells = [];

  /// 追加页的书：区块管线渲染 `cells`，而分页响应不再带区块结构，新拉的
  /// 书若只进 [items] 就永远进不了网格。这里按去重顺序攒着，发布 state
  /// 时拼进流区块（见 [_streamCellsFor]）。
  final List<MediaItem> appendedStreamItems = [];

  /// 服务端下发的顶栏分类，跟区块一起按整页替换（分页响应里只有第一页
  /// 带 `tab_item`，跟其他光标字段一样不能在追加时被空值冲掉）。
  List<HomeTabItem> tabs = [];
  int offset = 0;
  String? sessionId;
  int searchPage = 0;
  Map<String, int> searchPages = const {};
  Map<String, int> searchOffsets = const {};
  bool manjuSearchExhausted = false;
  bool mangaSearchExhausted = false;
  final Set<String> seen = {};
  bool recommendExhausted = false;
  bool hasMore = true;
  bool loaded = false;

  /// The card the user is currently on, reported by the page as it renders
  /// feeds. Persisted with the snapshot so the next cold start can resume from
  /// it (officially the landing cache keeps one video plus its position,
  /// `recordNextVideoData`, and consumes it once on the first response).
  String? lastVid;

  /// Set when a load seeded its list from the snapshot's resume point; the
  /// first network response then appends instead of replacing (official
  /// `onMoreDataLoaded` path, `Te` → `uf`), and is cleared right after.
  String? resumedVid;

  void reset() {
    items = [];
    cells = [];
    appendedStreamItems.clear();
    offset = 0;
    sessionId = null;
    searchPage = 0;
    searchPages = const {};
    searchOffsets = const {};
    manjuSearchExhausted = false;
    mangaSearchExhausted = false;
    seen.clear();
    recommendExhausted = false;
    hasMore = true;
    loaded = false;
    // A cancelled load must not leave its resume intent behind; lastVid is
    // deliberately kept — it tracks the card on screen across refreshes.
    resumedVid = null;
  }

  /// 发布给 UI 的区块：流区块（384/385 家族）的卡片后面接上追加页的书。
  ///
  /// 只补「无限流」那一个区块——追加页的书本来就是它的续页；其他区块
  /// （排行榜等）保持上游原样。快照缓存存的也是这份拼好的（恢复后网格
  /// 与滚动位置所见一致）。
  List<HomeCell> cellsForView() {
    if (appendedStreamItems.isEmpty) return cells;
    return [
      for (final cell in cells)
        switch (cell.showType) {
          384 => HomeCell(
            showType: cell.showType,
            name: cell.name,
            id: cell.id,
            style: cell.style,
            items: cell.items,
            children: [
              for (final child in cell.children)
                child.showType == 385
                    ? HomeCell(
                        showType: child.showType,
                        name: child.name,
                        id: child.id,
                        style: child.style,
                        items: [...child.items, ...appendedStreamItems],
                        children: child.children,
                        url: child.url,
                        extra: child.extra,
                      )
                    : child,
            ],
            url: cell.url,
            extra: cell.extra,
          ),
          _ => cell,
        },
    ];
  }
}

class _FetchedFeed {
  final List<MediaItem> items;

  /// Upstream blocks, when this page came from the bookstore tab feed.
  /// Empty for search/other sources, which have no block structure.
  final List<HomeCell> cells;

  /// 服务端下发的顶栏分类；空表示这页没带 `tab_item`。
  final List<HomeTabItem> tabs;
  final int? nextOffset;
  final String? sessionId;
  final int searchPage;
  final Map<String, int> searchPages;
  final Map<String, int> searchOffsets;
  final bool manjuSearchExhausted;
  final bool mangaSearchExhausted;
  final bool searchCanAdvance;
  final bool recommendExhausted;
  final bool hasMore;

  const _FetchedFeed({
    required this.items,
    this.cells = const [],
    this.tabs = const [],
    required this.nextOffset,
    required this.sessionId,
    required this.searchPage,
    this.searchPages = const {},
    this.searchOffsets = const {},
    this.manjuSearchExhausted = false,
    this.mangaSearchExhausted = false,
    this.searchCanAdvance = false,
    required this.recommendExhausted,
    required this.hasMore,
  });
}

class _Attempt<T> {
  final T? value;
  final Object? error;

  const _Attempt.value(T this.value) : error = null;
  const _Attempt.error(this.error) : value = null;
}

Future<_Attempt<T>> _attempt<T>(Future<T> future) async {
  try {
    return _Attempt<T>.value(await future);
  } catch (error) {
    return _Attempt<T>.error(error);
  }
}

/// The manju group of the combined feed, with the search cursor state that
/// continues it once the uncursored recommendation stream runs out.
typedef _AllManjuGroup = ({
  List<MediaItem> items,
  int? searchOffset,
  bool searchCanAdvance,
  bool searchExhausted,
  bool hasMore,
});

/// The manju group once the previous page already exhausted its search cursor:
/// empty, with no page left to advance to.
const _AllManjuGroup _emptyManjuGroup = (
  items: <MediaItem>[],
  searchOffset: null,
  searchCanAdvance: false,
  searchExhausted: true,
  hasMore: false,
);

/// Loads and pages the homepage feeds. Each async operation captures its tab
/// and feed before the first await, so switching tabs can never redirect a
/// late response into a different tab's cache.
/// 成人推荐源：已启用、名字带 🔞、内容类型在 types 里的登记源。
/// 只看登记信息（不探客户端）：取数时拿不到客户端或没有分类的源再跳过。
/// 缺省只认小说与漫画（首页推荐口径，用户只点了小说与漫画）；
/// 成人小说聚合页按当前子 tab 传类型（小说/漫画/听书各取各的），
/// 否则听书 tab 会被缺省口径滤空。
List<SourceEntry> adultRecommendSources(
  List<SourceEntry> entries, {
  Set<ContentType> types = const {ContentType.novel, ContentType.comic},
}) => [
  for (final entry in entries)
    if (entry.enabled &&
        MidnightGate.isAdultName(entry.name) &&
        types.contains(entry.contentType))
      entry,
];

/// 成人推荐卡：沿用站内条目字段，source 打 `engine:` 前缀，走站内详情链路
/// （首页点卡按此前缀分流，不进番茄详情页）。聚合页的听书也走同一映射。
MediaItem adultRecommendItem(DramaSiteItem item, SourceEntry entry) =>
    MediaItem(
      id: item.id,
      title: item.title,
      cover: item.cover,
      // 封面头别丢：防盗链图床没 Referer 直接 403（听书源大面积
      // 没封面的一环），网格卡靠 coverHeaders 带头取图。
      coverHeaders: item.picHeaders,
      author: '',
      badge: '',
      ep: item.remark,
      kind: switch (entry.contentType) {
        ContentType.comic => 'manga',
        ContentType.audio => 'audio',
        ContentType.music => 'music',
        _ => 'book',
      },
      seriesId: item.id,
      source: 'engine:${entry.id}',
    );

/// 核心站推荐卡（通用）：与成人版同一映射，source 打 `engine:<siteId>`，
/// 点卡时按此前缀分流，客户端经 dramaSiteContentClient 解析到核心阅读客户端。
MediaItem coreReadingRecommendItem(
  DramaSiteItem item,
  String siteId,
  ContentType type,
) => MediaItem(
  id: item.id,
  title: item.title,
  cover: item.cover,
  // 封面头别丢：防盗链图床没 Referer 直接 403（听书源大面积
  // 没封面的一环），网格卡靠 coverHeaders 带头取图。
  coverHeaders: item.picHeaders,
  author: '',
  badge: '',
  ep: item.remark,
  kind: switch (type) {
    ContentType.comic => 'manga',
    ContentType.audio => 'audio',
    ContentType.music => 'music',
    _ => 'book',
  },
  seriesId: item.id,
  source: 'engine:$siteId',
);

/// 核心站成人推荐卡：即通用版（成人页沿用此名）。
MediaItem coreAdultRecommendItem(
  DramaSiteItem item,
  String siteId,
  ContentType type,
) => coreReadingRecommendItem(item, siteId, type);

class HomeNotifier extends Notifier<HomeState> {
  static const tabs = ['全部', '小说', '短剧', '影视', '漫剧', '漫画', '听书', '视频'];
  static const tabKinds = {
    '小说': 'book',
    '短剧': 'video',
    // 首页「影视」是站驱动的 tab（走影视区站表 + DramaSiteGrid，不拉书城流）：
    // 种类 video 只决定卡片过滤口径，tabType 不给——没有对应的书城流。
    '影视': 'video',
    '漫剧': 'manju',
    '漫画': 'manga',
    '听书': 'audio',
    // The 短剧 tab's 推荐 channel. `BookstoreTabType.video_feed = 16`; the
    // bookstore strip happens to label 16 「视频」, while the seriesmall tab
    // shows the same feed under 「推荐」 (用户截图与 ap3.xml 的兜底名都如此).
    '视频': 'video',
  };
  static const tabTypes = {'小说': 2, '短剧': 8, '漫剧': 24, '听书': 5, '视频': 16};

  /// 服务端 `tab_type`（官方 `BookstoreTabType`）→ 卡片种类。
  ///
  /// 服务端下发的 `data.tab_item` 有 11 项（推荐/小说/经典/知识/听书/看剧/
  /// 视频/短篇/漫画/新书/商城），与本地 7 项兜底表既不同长也不同序。若用本地
  /// 表按服务端下标取名字，点「经典」（服务端下标 2）会去拉 `tab_type=8`
  /// （短剧）——串台。所以索引落在服务端表内时，种类与 `tab_type` 都从那一项
  /// 自己的类型推。
  static const _kindByTabType = <int, String>{
    2: 'book', // recommend
    3: 'book', // new_book
    5: 'audio', // audio
    8: 'video', // video_episode（看剧）
    9: 'manga', // comic
    11: 'book', // classic
    12: 'book', // knowledge2
    15: 'book', // ecom_book
    16: 'video', // video_feed
    24: 'manju', // dynamic_comic
    25: 'book', // novel
    31: 'book', // latest_published_book
    103: 'book', // ugc_story（短篇）
  };

  /// 一个顶栏分类的身份：显示名、卡片种类、要请求的 `tab_type`。
  ///
  /// [tabType] 为 null 表示这一项没有可请求的书城流（官方 `female`/`male`
  /// 这类性别入口），只能走搜索兜底。
  ///
  /// 索引口径由 [usesLocalTabs] 决定，**不能靠 state.tabs 是否为空来猜**：
  /// 短剧页（`dramaProvider`）用本地表下标驱动自己的频道条，它的 state.tabs
  /// 同样会被服务端那 11 项填满，若跟着服务端下标解析，它的「短剧」（本地 2）
  /// 就会变成服务端的「经典」。
  /// 首页「网盘」档的卡片种类：没有书城流，内容区直接画网盘页主体。
  static const panKind = 'pan';

  /// 网盘档在本地表里的下标：以 homeCategories 里「网盘」的位置
  /// 为准（现与本地 tabs 的「视频」位同格），不写死数字、不移位
  /// 既有下标。
  int get panTabIndex =>
      homeCategories.indexWhere((c) => c.label == panHomeCategoryLabel);

  /// 这一格是不是网盘档：只认首页实例（[panTabEnabled]）+ 本地表
  /// 口径。短剧页的 dramaProvider 同用本地表，它的第 7 格是「视频」
  /// 频道（推荐），不许被网盘特判抢走，故缺省关、只首页开。
  bool isPanTab(int tabIndex) =>
      panTabEnabled && usesLocalTabs && tabIndex == panTabIndex;

  /// 首页核心模块区的卡片种类：没有书城流，内容区直接
  /// 内嵌 vpm 模块（用户 2026-12-23 21:20 令 vpm 当做
  /// 核心模块区域，所有 vpm 不分音乐/其它都进这一区）。
  static const coreModuleKind = 'module';

  /// 核心模块区在本地表里的下标：以 homeCategories 里「模块」的
  /// 位置为准，不写死数字。
  int get coreModuleTabIndex =>
      homeCategories.indexWhere((c) => c.label == coreModuleHomeCategoryLabel);

  /// 这一格是不是核心模块区：只认首页实例
  /// （[coreModuleTabEnabled]）+ 本地表口径，短剧页实例
  /// 不被模块特判抢走（同网盘档）。
  bool isCoreModuleTab(int tabIndex) =>
      coreModuleTabEnabled && usesLocalTabs && tabIndex == coreModuleTabIndex;

  ({String name, String kind, int? tabType}) identityOf(int tabIndex) {
    if (isPanTab(tabIndex)) {
      return (name: panHomeCategoryLabel, kind: panKind, tabType: null);
    }
    if (isCoreModuleTab(tabIndex)) {
      return (
        name: coreModuleHomeCategoryLabel,
        kind: coreModuleKind,
        tabType: null,
      );
    }
    final server = state.tabs;
    if (!usesLocalTabs && tabIndex >= 0 && tabIndex < server.length) {
      final tab = server[tabIndex];
      final type = tab.type;
      return (
        name: tab.title,
        kind: _kindByTabType[type] ?? 'book',
        // 0/1 是官方 female/male 性别入口，没有对应的书城流。
        tabType: type <= 1 ? null : type,
      );
    }
    final name = tabIndex >= 0 && tabIndex < tabs.length
        ? tabs[tabIndex]
        : tabs.first;
    return (
      name: name,
      kind: tabKinds[name] ?? 'book',
      tabType: tabTypes[name],
    );
  }

  final HomepageLoaderWithIndex _indexedHomepageLoader;
  final SearchTabsLoader _searchLoader;
  final CategorySearchLoader _mangaSearchLoader;
  final CategorySearchLoader _manjuSearchLoader;
  final Future<List<MediaItem>> Function()? _adultRecommendationsLoader;
  final Future<List<MediaItem>> Function()? _coreComicLoader;

  /// 拉一页首页流，带上顶栏选中下标——上游按 `tab_index` 决定回哪个分类
  /// 的区块。测试注入的加载器在构造期已适配成同一形状（多余参数被忽略）。
  ///
  /// [tabIndex] 缺省取当前顶栏选中项，而不是传进来的 `tabType` 对应的位置：
  /// 「全部」在内部是以小说（`tab_type=2`）去拉的，顶栏上却停在第 0 项，
  /// 拿 `tabType` 反推会把 2 报成 1。
  Future<HomepagePage> _fetchHomepage({
    required int tabType,
    int? tabIndex,
    int offset = 0,
    String? sessionId,
  }) => _indexedHomepageLoader(
    tabType: tabType,
    offset: offset,
    sessionId: sessionId,
    tabIndex: tabIndex ?? state.tabIndex,
    lastTabIndex: _lastTabIndex,
  );

  /// 这一页能不能当成本分类的载荷（判定与日志都在 [homePageAffinity]）。
  ///
  /// 上游的回答不可信时（回答别的分类、或区块族与分类轴不匹配）整页拒绝：
  /// 拿它当自己这份，就是真机上「听书」里画出推荐/小说的排行榜与猜你喜欢，
  /// 再经 `_forceKind` 把小说变成「听书」。
  bool _answersTab(HomepagePage page, int tabType, String kind) =>
      homePageAffinity(page, tabType: tabType, kind: kind) ==
      HomePageAffinity.ours;

  final HomeFeedCache? _feedCache;
  final int initialTabIndex;

  /// 顶栏下标的口径：`true` 表示这一页的分类条由本地 [tabs] 表驱动。
  ///
  /// 短剧页（[dramaProvider]）的频道条是本地表下标拼的
  /// （`drama_page.dart` 的 `dramaChannels` 全用 `HomeNotifier.tabs.indexOf`），
  /// 而它的 `state.tabs` 同样会被服务端那 11 项填满。若跟着服务端下标解析，
  /// 它的「短剧」（本地下标 2）就会变成服务端的「经典」——所以这一页必须
  /// 固定走本地表，不能靠 `state.tabs` 空不空来猜。
  final bool usesLocalTabs;

  /// 首页网盘档特判开关：只有首页的 homeProvider 打开（见类上
  /// [isPanTab] 的说明），短剧页实例保持关闭。
  final bool panTabEnabled;

  /// 首页核心模块区特判开关：只有首页的 homeProvider 打开，
  /// 短剧页实例保持关闭（同 [panTabEnabled] 口径）。
  final bool coreModuleTabEnabled;

  /// 短剧区随机显示开关：只有短剧页的 dramaProvider 打开。
  ///
  /// 打开时，每批新到的卡片在落表前洗一次牌——用户每次打开短剧区
  /// （走 [load]）看到的顺序都不一样；同一次浏览内已展示的顺序永不
  /// 重排，追加页只洗新批次再接上，分页去重（`seen` 集）与服务端游标
  /// 都与顺序无关，不重不漏。首页实例保持关闭、原序不动。
  final bool shuffleOnLoad;

  /// 是否用落地缓存续接上次停留的那张卡（`HomeFeedCache`）。
  ///
  /// 短剧区同样打开（2026-12-20 用户令重启保留不要加载）：
  /// 快照先上屏，后台真拉回来尾段洗牌。关掉时 [load] 整页
  /// 替换、快照不播种。
  final bool resumeFeedCache;

  /// 六板块 24 小时刷新节流开关（2026-12-14 用户令）：只有首页
  /// homeProvider 打开。打开时短剧 / 影视 / 漫画 / 漫剧 / 小说 /
  /// 听书六个板块第一次真加载，24 小时内再打开 / 切回直接出
  /// 落盘快照不刷新，满 24 小时才真刷新重新计时；手动刷新照常
  /// 真拉并重新计时。底栏短剧区 dramaProvider 保持关闭——它有
  /// 「每次打开随机显示」的旧令（2026-11-29），不被本令覆盖。
  final bool sectionRefresh24h;

  final SectionRefreshGate _sectionGate;

  /// 受 24 小时节流的六个板块（顶栏名）。推荐 / 网盘不在内：
  /// 推荐照旧每次打开刷新，网盘不拉书城流。
  static const throttledSections = {'短剧', '影视', '漫画', '漫剧', '小说', '听书'};

  /// 本板块的节流键；不在六板块内返回 null（不节流）。
  String? _sectionGateKey(int tabIndex) {
    if (!sectionRefresh24h) return null;
    final name = identityOf(tabIndex).name;
    return throttledSections.contains(name) ? 'feed:$tabIndex:$name' : null;
  }

  /// 洗牌种子来源（测试缝）：缺省用系统随机源，每次 [load] 新起一个
  /// [Random]；测试注入固定/序列种子即可断言两次打开顺序不同。
  final int Function()? _shuffleSeedSource;

  /// 本轮 [load] 的洗牌随机源：[load] 时新建，[loadMore] 的追加批次
  /// 沿用同一个（整轮是一个随机流，已落表的顺序不再动）。
  Random? _shuffleRandom;

  Random _newShuffleRandom() {
    final source = _shuffleSeedSource;
    return source == null ? Random() : Random(source());
  }

  HomeNotifier({
    /// 只关心 `tabType` 的加载器（测试注入点）。给了它就不再看下标，所以
    /// 这里在构造期直接把它适配成带下标的形状。
    HomepageLoader? homepageLoader,

    /// 需要顶栏下标的加载器；缺省走 [ApiClient.homepagePage]。
    HomepageLoaderWithIndex? indexedHomepageLoader,
    SearchTabsLoader? searchLoader,
    CategorySearchLoader? mangaSearchLoader,
    CategorySearchLoader? manjuSearchLoader,
    HomeFeedCache? feedCache,
    // 成人推荐的测试注入点：缺省走真实的 _adultRecommendations
    //（读登记表与午夜门禁，引擎客户端在测试环境不可用）。
    // 参数名刻意与私有字段名不同（公开名供测试传参），故不用
    // initializing formal，prefer_initializing_formals 提示忽略。
    Future<List<MediaItem>> Function()? adultRecommendationsLoader,
    Future<List<MediaItem>> Function()? coreComicLoader,
    this.initialTabIndex = 0,
    this.usesLocalTabs = false,
    this.panTabEnabled = false,
    this.coreModuleTabEnabled = false,
    this.shuffleOnLoad = false,
    this.resumeFeedCache = true,
    this.sectionRefresh24h = false,
    SectionRefreshGate? sectionGate,
    int Function()? shuffleSeedSource,
  }) : _feedCache = feedCache ?? HomeFeedCache.instance,
       _sectionGate = sectionGate ?? SectionRefreshGate.instance,
       _shuffleSeedSource =
           shuffleSeedSource, // ignore: prefer_initializing_formals
       _adultRecommendationsLoader =
           adultRecommendationsLoader, // ignore: prefer_initializing_formals
       _coreComicLoader =
           coreComicLoader, // ignore: prefer_initializing_formals
       // 注入的 loader 只认 `tabType`；生产路径要额外带上顶栏下标，所以
       // 缺省时直接用带下标的那个（见 [HomepageLoaderWithIndex]）；注入的
       // 测试加载器只认 `tabType`，这里补一层适配，多余的下标参数丢弃。
       _indexedHomepageLoader =
           indexedHomepageLoader ??
           (homepageLoader == null
               ? ApiClient.instance.homepagePage
               : ({
                   int tabType = 2,
                   int offset = 0,
                   String? sessionId,
                   int? tabIndex,
                   int? lastTabIndex,
                 }) => homepageLoader(
                   tabType: tabType,
                   offset: offset,
                   sessionId: sessionId,
                 )),
       _searchLoader = searchLoader ?? ApiClient.instance.searchTabs,
       _mangaSearchLoader =
           mangaSearchLoader ??
           (searchLoader == null
               ? _searchManga
               : ({int offset = 0}) =>
                     searchLoader('漫画', page: offset ~/ 10 + 1)),
       _manjuSearchLoader =
           manjuSearchLoader ??
           (searchLoader == null
               ? _searchManju
               : ({int offset = 0}) =>
                     searchLoader('漫剧', page: offset ~/ 10 + 1));

  static Future<List<SearchTab>> _searchManga({int offset = 0}) =>
      ApiClient.instance.searchTabs('漫画', tabType: 8, offset: offset);

  static Future<List<SearchTab>> _searchManju({int offset = 0}) =>
      ApiClient.instance.searchTabs('漫剧', tabType: 11, offset: offset);

  Future<List<SearchTab>> _searchByType(
    String name, {
    int page = 1,
    int offset = 0,
  }) => switch (name) {
    '漫画' => _mangaSearchLoader(offset: offset),
    '漫剧' => _manjuSearchLoader(offset: offset),
    _ => _searchLoader(name, page: page),
  };

  final Map<int, _TabFeed> _feeds = {};
  int _generation = 0;

  /// In-flight feed request. Cancelled when a newer load supersedes it, when
  /// the tab changes, and on dispose, so leaving the page stops the upstream
  /// work instead of only ignoring its result.
  BackendRequest? _activeRequest;

  /// Tabs whose appends are waiting on the debounced snapshot write; see
  /// [_scheduleSave].
  final Set<int> _dirtySaveTabs = {};
  Timer? _saveDebounce;

  /// 上一次选中的顶栏下标，随请求发给上游（官方 `lastTabIndex`）。
  ///
  /// 上游按 `tab_index` 决定回哪个 tab 的 `cell_data`，只带 `tab_type` 时
  /// 拿回的是推荐流的区块——「听书」里显示推荐榜就是这么来的。这里记住
  /// 切换前的位置，切走后第一次加载就能把「从哪来」一起告诉上游。
  int? _lastTabIndex;

  /// The category this feed opens on. The home page starts on 全部; a page that
  /// is locked to one channel starts on that channel and never shows the strip.
  @override
  HomeState build() {
    ++_generation;
    // Leaving the page (or rebuilding the provider) stops whatever is in
    // flight instead of only ignoring its result. The pending snapshot write
    // dies with it: _feeds is cleared below, so there is nothing left to save.
    ref.onDispose(() {
      _activeRequest?.cancel();
      _saveDebounce?.cancel();
      _autoRetryTimer?.cancel();
    });
    _activeRequest?.cancel();
    _feeds.clear();
    _shuffleRandom = null;
    return HomeState(tabIndex: initialTabIndex);
  }

  _TabFeed _feedFor(int tabIndex) => _feeds.putIfAbsent(tabIndex, _TabFeed.new);

  /// Reloads the selected tab from page one.
  ///
  /// A manual refresh (pull-to-refresh, error retry) always replaces the list
  /// (official `SaasClientReqType.Refresh` path). A background first load may
  /// resume from the snapshot's last viewed card: the list is trimmed to start
  /// at that card and the network response is appended after it, so the video
  /// on screen never flips to a different one (official landing-cache flow,
  /// `Se` → `sf(listOf(cache))` + `Te` → `uf` append).
  /// 首屏自动重试计数（见 load 的 catch 分支）：成功一次就归零。
  int _autoRetries = 0;

  /// 待发的首屏自动重试定时器：新一程 load / dispose 时真取消，
  /// 不留一个到点才发现代次已过期的悬空定时器（此前用
  /// Future.delayed，离页后仍挂满 1.5 秒）。
  Timer? _autoRetryTimer;

  Future<void> load({bool manualRefresh = false}) async {
    // 新一程 load 取代待发的自动重试（手动刷新 / 切 tab 后重拉
    // 都不该再被旧重试打断或留悬空定时器）。
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    final tabIndex = state.tabIndex;
    final generation = ++_generation;
    final feed = _feedFor(tabIndex)..reset();
    // 短剧区随机显示：每次 load（新打开 / 下拉刷新 / 错误重试）新起一轮
    // 洗牌随机源，本轮内（含后续 loadMore 追加）沿用同一个。
    if (shuffleOnLoad) _shuffleRandom = _newShuffleRandom();
    // 网盘档不拉书城流：内容区直接画网盘页主体，这里只置空闲态
    // （无条目、无区块、不报错、没有下一页）。
    if (isPanTab(tabIndex) || isCoreModuleTab(tabIndex)) {
      feed.loaded = true;
      feed.hasMore = false;
      state = state.copyWith(
        items: const [],
        cells: const [],
        cellsTabIndex: tabIndex,
        isLoading: false,
        isLoadMore: false,
        hasMore: false,
        clearError: true,
      );
      return;
    }
    // 启动闸门已不等可选缓存：预热在途时先等它结束再读快照，保持冷启动
    // 仍先展示缓存页，而不是被骨架/网络结果抢跑。(sync30 6fcbec73a1)
    final pendingWarmUp = _feedCache?.pendingWarmUp;
    if (pendingWarmUp != null) {
      await pendingWarmUp;
      if (!ref.mounted ||
          generation != _generation ||
          state.tabIndex != tabIndex) {
        return;
      }
    }
    // 六板块 24 小时节流（2026-12-14 用户令）：非手动打开时，24 小时
    // 内真刷新过且落盘快照还在，直接出快照不拉网络；满 24 小时 /
    // 没记录 / 快照空或损坏才往下真加载。手动刷新不进这里，真拉后
    // 在成功落地处重新计时。
    final gateKey = manualRefresh ? null : _sectionGateKey(tabIndex);
    if (gateKey != null) {
      final cached = _feedCache?.load(tabIndex);
      if (cached != null &&
          cached.items.isNotEmpty &&
          await _sectionGate.isFresh(gateKey)) {
        if (!ref.mounted ||
            generation != _generation ||
            state.tabIndex != tabIndex) {
          return;
        }
        feed.items = cached.items;
        feed.cells = cached.cells;
        feed.hasMore = cached.hasMore;
        feed.loaded = true;
        feed.lastVid = cached.lastVid;
        // 快照卡计入已见：之后滑到底 loadMore 拉回的第一页同卡
        // 去重掉，不重复出卡（游标没恢复，追加从第一页续）。
        final tabKind = identityOf(tabIndex).kind;
        for (final item in cached.items) {
          if (item.id.isEmpty) continue;
          feed.seen.add('${item.kind}:${item.id}');
          feed.seen.add('$tabKind:${item.id}');
        }
        state = state.copyWith(
          items: feed.items,
          cells: feed.cellsForView(),
          cellsTabIndex: tabIndex,
          isLoading: false,
          isLoadMore: false,
          hasMore: feed.hasMore,
          clearError: true,
        );
        AppLog.d('home', '24小时节流命中 tab=$tabIndex items=${feed.items.length}');
        return;
      }
    }
    // Stale-while-revalidate: show the last rendered cards while the network
    // refresh runs. The cursors stay reset, so the response replaces page one.
    final snapshot = (manualRefresh || !resumeFeedCache)
        ? null
        : _feedCache?.load(tabIndex);
    if (snapshot != null) {
      final resumeIndex = snapshot.lastVid == null
          ? -1
          : snapshot.items.indexWhere((item) => item.id == snapshot.lastVid);
      if (resumeIndex > 0) {
        // Resume from the card the user was last on: earlier cards are
        // dropped, matching the official single-video landing cache.
        feed.items = snapshot.items.sublist(resumeIndex);
        feed.resumedVid = snapshot.lastVid;
        // Seed the reported position too: if the user never swipes this
        // session, the next save keeps the same resume point.
        feed.lastVid = snapshot.lastVid;
      } else if (resumeIndex == 0) {
        // Resume point is already the first card; nothing to trim, but the
        // response must still append instead of replacing the visible card.
        feed.resumedVid = snapshot.lastVid;
        feed.lastVid = snapshot.lastVid;
        feed.items = snapshot.items;
      } else {
        // No resume point (or it fell out of the snapshot): show the full
        // snapshot and let the response replace it wholesale, as before.
        feed.items = snapshot.items;
      }
      if (feed.resumedVid != null) {
        // Every snapshot card counts as seen (the client-side equivalent of
        // the official `filterIds` request parameter): a fresh response that
        // still contains them is deduplicated away on append.
        //
        // The fetched items come back through `_forceKind`, relabelled to
        // this tab's kind before `_applyFetched` dedupes them — so the seen
        // set must also carry the tab-kind key, not only the snapshot's own
        // kind. Otherwise a card whose snapshot kind differs from the tab
        // kind (e.g. a video card resumed on the 听书 tab) is appended a
        // second time when the fresh page still contains it.
        final tabKind = identityOf(tabIndex).kind;
        for (final item in snapshot.items) {
          if (item.id.isEmpty) continue;
          feed.seen.add('${item.kind}:${item.id}');
          feed.seen.add('$tabKind:${item.id}');
        }
      }
      if (snapshot.cells.isNotEmpty) {
        // Seed the block structure too, so the first frame renders the
        // shelf (rank block + book grid). Without it the page can only draw
        // the flat `items` grid and flips to blocks once the network answers
        // — a flash of a different layout on every cold start. Older
        // snapshots have no cells and keep that previous behaviour.
        feed.cells = snapshot.cells;
      }
    }
    state = state.copyWith(
      items: feed.items,
      cells: feed.cellsForView(),
      cellsTabIndex: tabIndex,
      isLoading: true,
      isLoadMore: false,
      hasMore: true,
      clearError: true,
    );

    _activeRequest?.cancel();
    final request = _activeRequest = BackendRequest();

    try {
      final fetched = await ApiClient.instance.withCancellation(
        request,
        () => _loadInitial(tabIndex),
      );
      if (!ref.mounted ||
          generation != _generation ||
          state.tabIndex != tabIndex) {
        return;
      }
      final resume = feed.resumedVid != null;
      final resumeVid = feed.resumedVid;
      feed.resumedVid = null;
      _applyFetched(feed, fetched, replace: !resume);
      if (shuffleOnLoad &&
          resume &&
          feed.items.length > 2 &&
          (feed.lastVid == null || feed.lastVid == resumeVid)) {
        // 随机显示与快照续接的合流：续接卡是用户上次停在的那张，必须
        // 留在首位不翻面；但它之后的部分（快照余段＋本次回包）本会话
        // 还没人看过，整段重新洗牌——否则快照会把上一轮的洗牌结果
        // 原样冻住，每次打开又变回同一副面孔。用户在加载期间已经滑走
        // （lastVid 变了）就跳过，别把他正在看的卡换掉。
        final head = feed.items.first;
        final tail = feed.items.sublist(1)
          ..shuffle(_shuffleRandom ??= _newShuffleRandom());
        feed.items = [head, ...tail];
      }
      state = state.copyWith(
        items: feed.items,
        cells: feed.cellsForView(),
        cellsTabIndex: tabIndex,
        tabs: feed.tabs,
        isLoading: false,
        isLoadMore: false,
        hasMore: feed.hasMore,
      );
      // 上报只在翻页时发生：看第一张卡没滑动就没有 lastVid——兜底用
      // 当前列表首卡（它就是本次会话实际展示的第一张），让续接链在
      // 下一次冷启动成立。整页替换立即落盘，并清掉翻页留下的待写防抖。
      _saveDebounce?.cancel();
      _dirtySaveTabs.clear();
      _autoRetries = 0;
      _writeSnapshot(tabIndex);
      // 六板块真刷新成功（首次 / 满 24 小时 / 手动）重新计时；
      // 拉回空列表不计时，下次打开仍真加载重试。
      final refreshedKey = _sectionGateKey(tabIndex);
      if (refreshedKey != null && feed.items.isNotEmpty) {
        unawaited(_sectionGate.markRefreshed(refreshedKey));
      }
      AppLog.d(
        'home',
        '整页落地 tab=$tabIndex resume=$resume items=${feed.items.length} '
            'cells=${describeHomeCells(feed.cells)} '
            'kinds=${_kindCounts(feed.items)}',
      );
    } catch (error) {
      if (!ref.mounted ||
          generation != _generation ||
          state.tabIndex != tabIndex) {
        return;
      }
      feed.hasMore = false;
      // The seeded snapshot (or nothing, on a cold start) stays on screen;
      // the error surface only takes over when there is nothing to show.
      state = state.copyWith(
        error: userFacingError(error),
        isLoading: false,
        isLoadMore: false,
        hasMore: false,
      );
      // 自动重试（2026-12-03 用户令：首页"没有自动加载"）：首屏空着
      // 等用户手点太难受——静默再拉两次，失败一多就停手交给错误面，
      // 免得一直空转烧流量。
      if (!manualRefresh && feed.items.isEmpty && _autoRetries < 2) {
        _autoRetries++;
        final retryGeneration = generation;
        _autoRetryTimer?.cancel();
        _autoRetryTimer = Timer(const Duration(milliseconds: 1500), () {
          if (!ref.mounted ||
              retryGeneration != _generation ||
              state.tabIndex != tabIndex) {
            return;
          }
          unawaited(load());
        });
      }
    }
  }

  /// Restores a cached tab immediately. Incrementing the generation happens
  /// even on a cache hit, which invalidates requests started by the old tab.
  void selectTab(int index) {
    // 上限跟着下标口径走：走服务端表时是它下发的分类数（首页 11 个），走本地
    // 表时是本地那 7 个。用错口径会把短剧页的「短剧」（本地下标 2）拦掉或
    // 放进越界下标。
    final limit = usesLocalTabs || state.tabs.isEmpty
        ? tabs.length
        : state.tabs.length;
    if (index == state.tabIndex || index < 0 || index >= limit) return;
    // 记住切换前的位置：下一次加载要把它当 `last_tab_index` 交给上游，
    // 上游据此知道用户是从哪个分类过来的。
    _lastTabIndex = state.tabIndex;
    ++_generation;
    _activeRequest?.cancel();
    final cached = _feeds[index];
    state = state.copyWith(
      tabIndex: index,
      items: cached?.items ?? const [],
      // cells / tabs 必须跟着换：切到新 tab 时沿用上一个 tab 的区块会让
      // 首页显示别的 tab 的内容；而回到首页时旧的 cells 已随 feed 重建，
      // 不显式清空就会渲染出上一页的块。
      cells: cached?.cellsForView() ?? const [],
      // 区块的归属跟着换到新分类：缓存里那份就是这个分类的。
      cellsTabIndex: cached == null ? null : index,
      clearCellsTabIndex: cached == null,
      tabs: state.tabs,
      isLoading: false,
      isLoadMore: false,
      hasMore: cached?.hasMore ?? true,
      clearError: true,
    );
    if (cached == null || !cached.loaded) load();
  }

  /// Appends the next page to the selected feed.
  Future<void> loadMore() async {
    if (state.isLoading || state.isLoadMore || !state.hasMore) return;
    final tabIndex = state.tabIndex;
    final generation = _generation;
    final feed = _feedFor(tabIndex);
    state = state.copyWith(isLoadMore: true, clearError: true);

    _activeRequest?.cancel();
    final request = _activeRequest = BackendRequest();

    try {
      final fetched = await ApiClient.instance.withCancellation(
        request,
        () => _loadNext(tabIndex, feed),
      );
      if (!ref.mounted ||
          generation != _generation ||
          state.tabIndex != tabIndex) {
        return;
      }
      _applyFetched(feed, fetched, replace: false);
      state = state.copyWith(
        items: feed.items,
        cells: feed.cellsForView(),
        cellsTabIndex: tabIndex,
        isLoadMore: false,
        hasMore: feed.hasMore,
      );
      AppLog.d(
        'home',
        '追加落地 tab=$tabIndex items=${feed.items.length} '
            'cells=${describeHomeCells(feed.cells)} '
            'kinds=${_kindCounts(feed.items)}',
      );
      _scheduleSave(tabIndex);
    } catch (error) {
      if (!ref.mounted ||
          generation != _generation ||
          state.tabIndex != tabIndex) {
        return;
      }
      // Stop automatic bottom-of-grid retry loops; the error reaches the
      // stream footer's retry state (hasMore alone would read as 「已显示全部
      // 内容」, which lies about a failed page). Pull-to-refresh resets both.
      feed.hasMore = false;
      state = state.copyWith(
        error: userFacingError(error),
        isLoadMore: false,
        hasMore: false,
      );
    }
  }

  /// 重试上一页失败的追加。
  ///
  /// [loadMore] 失败时会把 `feed.hasMore` 与 `state.hasMore` 一起置 false（免得
  /// 滚动到底反复自动重试）。流尾的「加载失败，点击重试」是用户的显式动作，
  /// 必须先把游标恢复，否则 [loadMore] 会以「没有下一页」直接返回，按钮成了
  /// 摆设。
  Future<void> retryLoadMore() async {
    if (state.isLoading || state.isLoadMore) return;
    _feedFor(state.tabIndex).hasMore = true;
    state = state.copyWith(hasMore: true, clearError: true);
    await loadMore();
  }

  /// Writes one tab's current feed to the snapshot store, fire-and-forget.
  ///
  /// 上报只在翻页时发生：看第一张卡没滑动就没有 lastVid——兜底用当前列表
  /// 首卡（它就是本次会话实际展示的第一张），让续接链在下一次冷启动成立。
  void _writeSnapshot(int tabIndex) {
    final feed = _feeds[tabIndex];
    final cache = _feedCache;
    if (feed == null || cache == null || feed.items.isEmpty) return;
    final savedVid = feed.lastVid ?? feed.items.first.id;
    unawaited(
      cache.save(
        tabIndex,
        feed.items,
        hasMore: feed.hasMore,
        lastVid: savedVid,
        cells: feed.cellsForView(),
      ),
    );
  }

  /// Debounced [_writeSnapshot] for pagination.
  ///
  /// A snapshot write encodes up to [HomeFeedCache.maxItems] cards plus the
  /// whole block tree on the UI isolate; firing one per appended page lands
  /// exactly on the frame the new cards render. Debouncing coalesces a paging
  /// burst into one write per tab of its final state. `load()` keeps writing
  /// immediately: it replaces page one (pull-to-refresh, tab entry) and is not
  /// a burst.
  void _scheduleSave(int tabIndex) {
    _dirtySaveTabs.add(tabIndex);
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(seconds: 2), () {
      _saveDebounce = null;
      if (!ref.mounted) return;
      final tabs = _dirtySaveTabs.toSet();
      _dirtySaveTabs.clear();
      for (final tab in tabs) {
        _writeSnapshot(tab);
      }
    });
  }

  /// Records the card currently on screen so the next snapshot save can store
  /// the resume point. The page reports this as the user swipes.
  void noteCurrentVid(String vid) {
    if (vid.isEmpty) return;
    _feedFor(state.tabIndex).lastVid = vid;
  }

  Future<_FetchedFeed> _loadInitial(int tabIndex) async {
    // 网盘/核心模块区兜底（loadMore 等路径万一走到这里）：
    // 回空页，不搜「网盘」/「模块」。
    if (isPanTab(tabIndex) || isCoreModuleTab(tabIndex)) {
      return const _FetchedFeed(
        items: [],
        nextOffset: null,
        sessionId: null,
        searchPage: 0,
        recommendExhausted: true,
        hasMore: false,
      );
    }
    final identity = identityOf(tabIndex);
    final name = identity.name;
    if (name == '全部') return _loadAllInitial();

    final kind = identity.kind;
    final tabType = identity.tabType;
    // 搜索兜底的关键词：推荐流（`tab_type=2`）本身就是小说推荐，拿「推荐」
    // 去搜既不是有效书名也匹配不到搜索结果的 tab；用「小说」才能命中。
    final searchName = tabType == 2 ? '小说' : name;
    Object? loaderFailure;
    if (tabType != null) {
      try {
        final page = await _fetchHomepage(tabType: tabType);
        if (!_answersTab(page, tabType, kind)) {
          // 上游回答的是别的分类：这份 cells/items 不是这一页的内容。宁可退回
          // 搜索，也不要画别人的榜和书（再经 `_forceKind` 重标成本分类）。
          loaderFailure = StateError('响应不属于 tab_type=$tabType');
        } else {
          final items = _forceKind(page.items, kind);
          final nextOffset = page.nextOffset;
          final canAdvance = nextOffset != null && nextOffset > 0;
          // 准入条件必须包含 cells：官方书城区块（`tab_type=2`）的书全嵌在
          // `cell_data` 里，`parseMediaItems` 不一定能拉平出 items。只看 items
          // 会把一整页区块当成「空响应」丢掉，然后退回搜索路径，cells 全丢——
          // 这正是真机上区块一个都不出现、首页退回旧网格的原因。
          if (items.isNotEmpty || page.cells.isNotEmpty || canAdvance) {
            return _FetchedFeed(
              items: items,
              cells: page.cells,
              tabs: page.tabs,
              nextOffset: canAdvance ? nextOffset : null,
              sessionId: page.sessionId,
              searchPage: 0,
              recommendExhausted: !canAdvance,
              // Search remains available after recommendations are exhausted.
              hasMore: true,
            );
          }
        }
      } catch (loaderError) {
        // Older backends may not expose recommendations; search below keeps the
        // tab usable — but only when it actually produces something. An empty
        // fallback is a dead page and must surface the original error (the
        // stream footer's retry state depends on it).
        loaderFailure = loaderError;
      }
    }
    return _initialFromSearch(searchName, kind, loaderFailure);
  }

  /// 分类首页的搜索兜底（流不可用 / 回答的是别的分类时走这里）。
  ///
  /// [loaderFailure] 是流那边失败的原因；搜索也拿不出东西时把错误透传出去，
  /// 而不是给一张谎报「暂无内容」的空页（流尾重试态靠它）。
  Future<_FetchedFeed> _initialFromSearch(
    String searchName,
    String kind,
    Object? loaderFailure,
  ) async {
    List<SearchTab> search;
    try {
      search = await _searchByType(searchName);
    } catch (error) {
      // 漫画自带源兜底（2026-12-14 用户报障「漫画自带的打不开」）：
      // 漫画区合并流只有番茄搜索一条路，搜索一挂整区只剩成人轨道
      // +「网络异常」错误面。搜索失败时回落自带核心漫画站目录，
      // 漫画区照样能打开；核心站也拿不到才透传原错误。
      if (searchName == '漫画') {
        final core = await _coreComicItems();
        if (core.isNotEmpty) return _coreComicFeed(core);
      }
      rethrow;
    }
    final items = _searchItems(search, searchName, kind);
    if (items.isEmpty && searchName == '漫画') {
      final core = await _coreComicItems();
      if (core.isNotEmpty) return _coreComicFeed(core);
    }
    if (items.isEmpty && loaderFailure != null) {
      throw loaderFailure;
    }
    final progress = _searchProgress(search, searchName, items, offset: 0);
    return _FetchedFeed(
      items: items,
      nextOffset: null,
      sessionId: null,
      searchPage: 1,
      searchOffsets: {
        if (progress.nextOffset != null) searchName: progress.nextOffset!,
      },
      searchCanAdvance: progress.hasCursor,
      recommendExhausted: true,
      hasMore: progress.hasMore,
    );
  }

  _FetchedFeed _coreComicFeed(List<MediaItem> items) => _FetchedFeed(
    items: items,
    nextOffset: null,
    sessionId: null,
    searchPage: 1,
    recommendExhausted: true,
    hasMore: false,
  );

  /// 自带核心漫画站目录（非成人站，成人站走成人轨道）：每站首分类
  /// 第一页前 10 条混排，单站失败只跳过该站，整体 10 秒封顶。
  Future<List<MediaItem>> _coreComicItems() async {
    if (_coreComicLoader != null) {
      try {
        return await _coreComicLoader();
      } catch (_) {
        return const [];
      }
    }
    try {
      final siteIds = [
        for (final id in coreReadingSiteIds)
          if (coreReadingKinds[id] == 'comic' &&
              !coreAdultReadingSiteIds.contains(id))
            id,
      ];
      Future<List<MediaItem>> fetch(String siteId) async {
        try {
          final client = readingSiteContentClient(siteId);
          if (client == null) return const [];
          final categories = await client.categories();
          if (categories.isEmpty) return const [];
          final page = await client.catalog(categories.first.id, 1);
          return [
            for (final item in page.items.take(10))
              coreReadingRecommendItem(item, siteId, ContentType.comic),
          ];
        } catch (_) {
          return const [];
        }
      }

      final groups = await Future.wait(siteIds.map(fetch)).timeout(
        const Duration(seconds: 10),
        onTimeout: () => const <List<MediaItem>>[],
      );
      return [for (final group in groups) ...group];
    } catch (_) {
      return const [];
    }
  }

  /// 推荐 tab 的成人推荐：门禁未开返回空；门禁已开时从成人小说 / 漫画源
  /// 各取首分类第一页前 6 条，置于推荐流最前面。单源失败只跳过该源，
  /// 整体 10 秒封顶，不拖慢推荐流；取不到源时推荐流保持原样。
  Future<List<MediaItem>> _adultRecommendations() async {
    try {
      await SourceRegistry.instance.load();
      await MidnightGate.ensureLoaded();
      if (!MidnightGate.activated.value) return const [];
      final sources = adultRecommendSources(SourceRegistry.instance.custom);
      final novels = sources
          .where((entry) => entry.contentType == ContentType.novel)
          .take(4);
      final comics = sources
          .where((entry) => entry.contentType == ContentType.comic)
          .take(4);
      Future<List<MediaItem>> fetch(SourceEntry entry) async {
        try {
          final client = await SourceRegistry.instance.clientFor(entry.id);
          if (client == null) return const [];
          final categories = await client.categories();
          if (categories.isEmpty) return const [];
          final page = await client.catalog(categories.first.id, 1);
          return [
            for (final item in page.items.take(6))
              adultRecommendItem(item, entry),
          ];
        } catch (_) {
          return const [];
        }
      }

      final both =
          await Future.wait([
            Future.wait(novels.map(fetch)),
            Future.wait(comics.map(fetch)),
          ]).timeout(
            const Duration(seconds: 10),
            onTimeout: () => const <List<List<MediaItem>>>[[], []],
          );
      final novelItems = [for (final items in both[0]) ...items].take(6);
      final comicItems = [for (final items in both[1]) ...items].take(6);
      return [...novelItems, ...comicItems];
    } catch (_) {
      return const [];
    }
  }

  /// "全部" combines the novel recommendation stream with first pages for
  /// the other supported categories.
  /// Loads the "全部" tab.
  ///
  /// The official bookstore tab (`tab_type=2`) shows its own blocks and nothing
  /// else, so once the recommendation stream answers we stop there: the former
  /// cross-media interleave — mixing short drama, manju, manga and audio search
  /// results into the same card list — is gone. Those sources keep their own
  /// tabs.
  ///
  /// The interleave survives as a degraded path only: when the recommendation
  /// stream fails outright, mixing the other sources keeps the tab usable
  /// instead of blanking it.
  Future<_FetchedFeed> _loadAllInitial() async {
    // 成人推荐与小说推荐流并行取：门禁未开或取不到源时为空；整体 10 秒
    // 封顶——登记或门禁读取万一拖住，也不挡主链路出首屏。
    final adultFuture =
        (_adultRecommendationsLoader?.call() ?? _adultRecommendations())
            .timeout(
              const Duration(seconds: 10),
              onTimeout: () => const <MediaItem>[],
            );
    final recommendation = await _attempt(_loadInitial(1));
    final page = recommendation.value;
    if (page != null && (page.items.isNotEmpty || page.cells.isNotEmpty)) {
      final adultItems = await adultFuture;
      return _FetchedFeed(
        items: [...adultItems, ...page.items],
        cells: page.cells,
        tabs: page.tabs,
        nextOffset: page.nextOffset,
        sessionId: page.sessionId,
        searchPage: page.searchPage,
        searchPages: {'小说': page.searchPage},
        recommendExhausted: page.recommendExhausted,
        hasMore: page.items.isNotEmpty || page.nextOffset != null,
      );
    }
    return _loadAllInterleaved(recommendation, adultFuture);
  }

  /// Degraded path for [loadAll]: the recommendation stream is unavailable, so
  /// mix whatever the other sources returned.
  /// 成人卡与主链路一样只在首屏前置：[adultFuture] 是 _loadAllInitial 里
  /// 已启动的那一份，不重复取；翻页不走这里，不会每页重复前置。
  Future<_FetchedFeed> _loadAllInterleaved(
    _Attempt<_FetchedFeed> recommendation,
    Future<List<MediaItem>> adultFuture,
  ) => _assembleAllSources(
    recommendationFuture: Future.value(recommendation),
    videoFuture: _attempt(_searchLoader('短剧')),
    manjuFuture: _attempt(_loadAllManju()),
    mangaFuture: _attempt(_mangaSearchLoader()),
    audioFuture: _attempt(_searchLoader('听书')),
    adultFuture: adultFuture,
    previous: null,
  );

  /// 「全部」多源兜底页的公共组装。
  ///
  /// 首次页（[previous] 为 null）与翻页只在来源的请求参数和上一页游标上
  /// 不同：等待、全失败时的错误透传、各来源的分组顺序与交错、结果游标的
  /// 组装都走这一份实现。
  Future<_FetchedFeed> _assembleAllSources({
    required Future<_Attempt<_FetchedFeed>> recommendationFuture,
    required Future<_Attempt<List<SearchTab>>> videoFuture,
    required Future<_Attempt<_AllManjuGroup>> manjuFuture,
    required Future<_Attempt<List<SearchTab>>> mangaFuture,
    required Future<_Attempt<List<SearchTab>>> audioFuture,
    required Future<List<MediaItem>> adultFuture,
    required _TabFeed? previous,
  }) async {
    final initial = previous == null;
    final videoPage = (previous?.searchPages['短剧'] ?? 0) + 1;
    final audioPage = (previous?.searchPages['听书'] ?? 0) + 1;
    final recommendation = await recommendationFuture;
    final video = await videoFuture;
    final manju = await manjuFuture;
    final manga = await mangaFuture;
    final audio = await audioFuture;
    List<MediaItem> adultItems = const [];
    try {
      adultItems = await adultFuture;
    } catch (_) {
      adultItems = const [];
    }
    if (recommendation.value == null &&
        video.value == null &&
        manju.value == null &&
        manga.value == null &&
        audio.value == null) {
      throw recommendation.error ??
          video.error ??
          manju.error ??
          manga.error ??
          audio.error ??
          StateError(initial ? '首页加载失败' : '首页分页失败');
    }

    final manjuGroup = manju.value;
    final manjuItems = manjuGroup?.items ?? const <MediaItem>[];
    final mangaItems = _searchItems(
      manga.value ?? const <SearchTab>[],
      '漫画',
      'manga',
    );
    final mangaProgress = _searchProgress(
      manga.value ?? const <SearchTab>[],
      '漫画',
      mangaItems,
      offset: previous?.searchOffsets['漫画'] ?? 0,
    );
    final groups = <List<MediaItem>>[
      if (recommendation.value != null) recommendation.value!.items,
      if (video.value != null) _searchItems(video.value!, '短剧', 'video'),
      manjuItems,
      mangaItems,
      if (audio.value != null) _searchItems(audio.value!, '听书', 'audio'),
    ];
    final recommendationPage = recommendation.value;
    // 成人卡与主链路一样放最前面；翻页传的是空 future，这里不产生重复。
    final items = [...adultItems, ..._interleave(groups)];
    // 翻页时推荐源失败、其余兜底源也没产出，不能当成一页空「成功」——否则
    // loadMore 的成功状态会让流尾把加载失败谎报成「已显示全部内容」。
    if (!initial && items.isEmpty && recommendationPage == null) {
      throw recommendation.error ?? StateError('翻页失败');
    }
    final novelPage = recommendationPage?.searchPage ?? (initial ? 0 : null);
    return _FetchedFeed(
      items: items,
      nextOffset: recommendationPage?.nextOffset,
      sessionId: recommendationPage?.sessionId ?? previous?.sessionId,
      searchPage: (previous?.searchPage ?? 0) + 1,
      searchPages: {
        ...?previous?.searchPages,
        '小说': ?novelPage,
        if (video.value != null) '短剧': videoPage,
        if (audio.value != null) '听书': audioPage,
      },
      searchOffsets: {
        ...?previous?.searchOffsets,
        if (manjuGroup?.searchOffset != null) '漫剧': manjuGroup!.searchOffset!,
        if (mangaProgress.nextOffset != null) '漫画': mangaProgress.nextOffset!,
      },
      searchCanAdvance:
          (manjuGroup?.searchCanAdvance ?? false) || mangaProgress.hasCursor,
      manjuSearchExhausted:
          (previous?.manjuSearchExhausted ?? false) ||
          (manjuGroup?.searchExhausted ?? false),
      mangaSearchExhausted:
          (previous?.mangaSearchExhausted ?? false) ||
          (manga.value != null && !mangaProgress.hasMore),
      recommendExhausted:
          recommendationPage?.recommendExhausted ??
          (previous?.recommendExhausted ?? true),
      hasMore:
          items.isNotEmpty ||
          recommendationPage?.nextOffset != null ||
          (manjuGroup?.hasMore ?? false) ||
          mangaProgress.hasMore,
    );
  }

  /// The manju group of the combined feed.
  ///
  /// Prefers the dedicated manju stream (`tab_type=24`) over search, for the
  /// same reason the 漫剧 tab already does: the upstream attaches cover badges
  /// to that stream's cards, while search cells carry mostly uncoloured genre
  /// labels. The stream has no page cursor, so search still serves the pages
  /// after the first.
  Future<_AllManjuGroup> _loadAllManju() async {
    try {
      final page = await _fetchHomepage(tabType: tabTypes['漫剧']!);
      final items = _forceKind(page.items, 'manju');
      if (items.isNotEmpty) {
        return (
          items: items,
          // Search has not been consulted yet, so paging starts at its first
          // page and there is still a source to advance to.
          searchOffset: 0,
          searchCanAdvance: true,
          searchExhausted: false,
          hasMore: true,
        );
      }
    } catch (_) {
      // Older backends may not expose the stream; fall through to search.
    }
    return _loadManjuSearch();
  }

  /// The manju group served by search alone: the pagination path, and the
  /// fallback when the dedicated stream has no cards.
  Future<_AllManjuGroup> _loadManjuSearch({int offset = 0}) async {
    final tabs = await _manjuSearchLoader(offset: offset);
    final items = _searchItems(tabs, '漫剧', 'manju');
    final progress = _searchProgress(tabs, '漫剧', items, offset: offset);
    return (
      items: items,
      searchOffset: progress.nextOffset,
      searchCanAdvance: progress.hasCursor,
      searchExhausted: !progress.hasMore,
      hasMore: progress.hasMore,
    );
  }

  /// 卡片种类的紧凑统计，给日志用（`book:12,audio:1`）。
  ///
  /// `_forceKind` 会把流转下来的卡片统一重标成本分类的种类，所以这一行是
  /// 「最终会被当成本分类画出来多少张、各是什么」——听书里冒出小说时，这里
  /// 能直接看到是不是搜索兜底追加进来的。
  static String _kindCounts(List<MediaItem> items) {
    if (items.isEmpty) return '-';
    final counts = <String, int>{};
    for (final item in items) {
      counts.update(item.kind, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts.entries.map((e) => '${e.key}:${e.value}').join(',');
  }

  Future<_FetchedFeed> _loadNext(int tabIndex, _TabFeed feed) async {
    final identity = identityOf(tabIndex);
    final name = identity.name;
    if (name == '全部') return _loadAllNext(feed);

    final kind = identity.kind;
    final searchName = identity.tabType == 2 ? '小说' : name;
    final tabType = identity.tabType;
    Object? loaderFailure;
    if (tabType != null && !feed.recommendExhausted) {
      // 流翻页失败先自动重试同 offset 一次（2026-12-18 用户截图
      // 听书翻页加载失败：3 本后流尾只剩「加载失败，点击重试」，
      // 一次瞬时失败/错分类响应就整页停摆）。重试仍失败才落
      // 搜索兜底，搜索再空才把原因抛给流尾明示。
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final page = await _fetchHomepage(
            tabType: tabType,
            offset: feed.offset,
            sessionId: feed.sessionId,
          );
          // 追加页同样要认领归属：拿回别的分类的下一页并追加进来，就是
          // 「听书」翻页后冒出一堆推荐/小说卡片的直接渠道。
          if (!_answersTab(page, tabType, kind)) {
            throw StateError('响应不属于 tab_type=$tabType');
          }
          loaderFailure = null;
          final items = _forceKind(page.items, kind);
          final nextOffset = page.nextOffset;
          final canAdvance = nextOffset != null && nextOffset > feed.offset;
          // Duplicate or empty pages can still lead to fresh recommendations.
          // Only an advancing cursor is safe to request again.
          if (canAdvance || items.any((item) => _isUnseen(feed, item))) {
            return _FetchedFeed(
              items: items,
              nextOffset: canAdvance ? nextOffset : null,
              sessionId: page.sessionId,
              searchPage: feed.searchPage,
              recommendExhausted: !canAdvance,
              hasMore: true,
            );
          }
          break;
        } catch (loaderError) {
          loaderFailure = loaderError;
          if (attempt == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            continue;
          }
          // Fall through to search. A recommendation outage should not make
          // the whole category stop paginating — unless the fallback is
          // empty too, in which case the original error surfaces (below).
          AppLog.w(
            'home',
            'tab_type=$tabType 流翻页失败（offset=${feed.offset}），'
                '改走搜索兜底: $loaderError',
          );
        }
      }
    }

    // 搜索兜底翻页：空页/整页已见/单页抛错自动换下一页连取
    // 最多 3 页（听书搜索第 2 页起听书桶常为空、只回综合等固定
    // 桶，旧口径一空就抛流的错，3 本后直接加载失败）。漫画/
    // 漫剧有自己的游标续取口径，不进这里连取，免得跳过游标页。
    // 只在流已失败或听书区连取：小说等区搜索重复页停下是既有
    // 游标口径（连取会烧掉后续页码、打乱翻页记账），不扩散。
    final canSkipSearchPages =
        searchName != '漫画' &&
        searchName != '漫剧' &&
        (loaderFailure != null || kind == 'audio');
    var pageNumber = feed.searchPage;
    final searchOffset = feed.searchOffsets[searchName] ?? 0;
    Object? searchFailure;
    for (var attempt = 0; attempt < 3; attempt++) {
      pageNumber += 1;
      List<SearchTab> searchTabs;
      try {
        searchTabs = await _searchByType(
          searchName,
          page: pageNumber,
          offset: searchOffset,
        );
      } catch (error) {
        searchFailure = error;
        if (canSkipSearchPages && attempt < 2) continue;
        rethrow;
      }
      final items = _searchItems(searchTabs, searchName, kind);
      AppLog.d(
        'home',
        'tab=$tabIndex 搜索兜底 query=$searchName page=$pageNumber '
            'buckets=${_searchBuckets(searchTabs)} 取到=${items.length}',
      );
      final progress = _searchProgress(
        searchTabs,
        searchName,
        items,
        offset: searchOffset,
      );
      final hasFresh = items.any((item) => _isUnseen(feed, item));
      if (canSkipSearchPages && !hasFresh && attempt < 2) continue;
      if (items.isEmpty && loaderFailure != null) {
        throw loaderFailure;
      }
      return _FetchedFeed(
        items: items,
        nextOffset: null,
        sessionId: feed.sessionId,
        searchPage: pageNumber,
        searchOffsets: {
          ...feed.searchOffsets,
          if (progress.nextOffset != null) searchName: progress.nextOffset!,
        },
        searchCanAdvance: progress.hasCursor,
        recommendExhausted: true,
        hasMore: progress.hasMore,
      );
    }
    throw searchFailure ?? loaderFailure ?? StateError('翻页失败');
  }

  Future<_FetchedFeed> _loadAllNext(_TabFeed feed) {
    // Novel recommendations and search have their own cursor. In particular,
    // the first fallback search must start at page one even if the other
    // categories have already loaded several pages.
    final bookFeed = _TabFeed()
      ..offset = feed.offset
      ..sessionId = feed.sessionId
      ..searchPage = feed.searchPages['小说'] ?? 0
      ..recommendExhausted = feed.recommendExhausted;
    bookFeed.seen.addAll(feed.seen);
    final videoPage = (feed.searchPages['短剧'] ?? 0) + 1;
    final audioPage = (feed.searchPages['听书'] ?? 0) + 1;
    final manjuOffset = feed.searchOffsets['漫剧'] ?? 0;
    final mangaOffset = feed.searchOffsets['漫画'] ?? 0;
    return _assembleAllSources(
      recommendationFuture: _attempt(_loadNext(1, bookFeed)),
      videoFuture: _attempt(_searchLoader('短剧', page: videoPage)),
      manjuFuture: feed.manjuSearchExhausted
          ? Future.value(const _Attempt<_AllManjuGroup>.value(_emptyManjuGroup))
          : _attempt(_loadManjuSearch(offset: manjuOffset)),
      mangaFuture: feed.mangaSearchExhausted
          ? Future.value(const _Attempt<List<SearchTab>>.value([]))
          : _attempt(_mangaSearchLoader(offset: mangaOffset)),
      audioFuture: _attempt(_searchLoader('听书', page: audioPage)),
      // 翻页不重复前置成人卡：成人卡只在首屏出现一次。
      adultFuture: Future.value(const <MediaItem>[]),
      previous: feed,
    );
  }

  void _applyFetched(
    _TabFeed feed,
    _FetchedFeed fetched, {
    required bool replace,
  }) {
    final fresh = <MediaItem>[];
    for (final item in fetched.items) {
      final key = '${item.kind}:${item.id}';
      if (item.id.isNotEmpty && feed.seen.add(key)) fresh.add(item);
    }
    // 短剧区随机显示：只洗新到的这一批，已落表的顺序永不重排——同一次
    // 浏览内顺序稳定，翻页不重不漏（去重已在上面按 seen 集做完，与顺序
    // 无关）。快照播种段不在 fresh 里，续接卡的首位不被洗牌动。
    if (shuffleOnLoad && fresh.length > 1) {
      fresh.shuffle(_shuffleRandom ??= _newShuffleRandom());
    }
    feed
      ..items = replace ? fresh : [...feed.items, ...fresh]
      // 区块只在整页替换时跟着换：追加一页时上游给的是同一批块的续页，
      // 把新块接在后面会让标题重复出现。
      //
      // 但「续播」路径（replace=false）不一样：它保的是 items 不清空，区块
      // 本来就没有旧值可保——从落地缓存恢复时 feed.cells 是空的，若也跳过
      // 赋值，首页就永远拿不到区块，只能退回旧网格。真机冷启动必命中落地
      // 缓存，所以这条路径就是「真机上区块一个都不出现」的根因。
      ..cells = (replace || feed.cells.isEmpty) ? fetched.cells : feed.cells
      // 追加页的书拼进流区块（见 cellsForView）——续播路径的第一页例外：
      // 它本来就是整页区块，只是 items 保留了缓存，别把首页书重复拼一遍。
      ..appendedStreamItems.addAll(
        (!replace &&
                feed.cells.where((c) => c.showType == 384).isNotEmpty &&
                feed.resumedVid == null)
            ? fresh
            : const <MediaItem>[],
      )
      ..tabs = fetched.tabs.isNotEmpty ? fetched.tabs : feed.tabs
      ..offset = fetched.nextOffset ?? feed.offset
      ..sessionId = fetched.sessionId ?? feed.sessionId
      ..searchPage = fetched.searchPage
      ..searchPages = fetched.searchPages
      ..searchOffsets = fetched.searchOffsets
      ..manjuSearchExhausted = fetched.manjuSearchExhausted
      ..mangaSearchExhausted = fetched.mangaSearchExhausted
      ..recommendExhausted = fetched.recommendExhausted
      ..hasMore = fetched.hasMore
      ..loaded = true;

    // If a page contained only duplicates and no source has a known cursor,
    // stop cleanly instead of repeatedly requesting the same page.
    if (!replace &&
        fresh.isEmpty &&
        fetched.nextOffset == null &&
        !fetched.searchCanAdvance) {
      feed.hasMore = false;
    }
  }

  /// 搜索兜底的桶摘要，给日志用（`听书:0,综合:10`）。
  static String _searchBuckets(List<SearchTab> tabs) => tabs.isEmpty
      ? '-'
      : tabs.map((tab) => '${tab.title}:${tab.items.length}').join(',');

  bool _isUnseen(_TabFeed feed, MediaItem item) =>
      item.id.isNotEmpty && !feed.seen.contains('${item.kind}:${item.id}');

  List<MediaItem> _searchItems(
    List<SearchTab> searchTabs,
    String label,
    String kind,
  ) {
    searchTabs = separateManjuSearchTabs(searchTabs);
    final matching = searchTabs.where(
      (tab) =>
          tab.title.isNotEmpty &&
          (tab.title.contains(label) || label.contains(tab.title)),
    );
    // 搜索结果是按「哪一条 tab」分桶的，而桶名就是分类身份。点名了本分类就
    // 只认那一条；一条都没点名时只能借**没有分类身份**的桶，而且只有书类
    // （小说/推荐）可以借「综合」这种混合桶——它装的就是一般小说。
    //
    // 之前「没点名就借所有桶」正是分类页冒出别人的内容的渠道：搜索第 2 页
    // 起只回综合/听书等固定几条，听书那条是空的，于是综合桶里的推荐/小说
    // 卡片被当成了听书的内容（再经 `_forceKind` 重标成听书）。
    final selected = matching.isNotEmpty
        ? matching
        : searchTabs
              .where((tab) {
                final namespace = _searchTabKind(tab.title);
                // 没点名分类的混合桶（综合…）只给书籍类：它装的就是一般小说。
                // 同一条内容轴上的桶可以互借（小说 ← 书籍），别的轴不借。
                return namespace == null ? kind == 'book' : namespace == kind;
              })
              .take(1);
    return selected
        .expand((tab) => tab.items)
        .where((item) => item.kind == kind)
        .toList(growable: false);
  }

  /// 搜索桶（tab）名字点名的分类。`null` = 混合桶（综合、搜索、无标题…）。
  static String? _searchTabKind(String title) {
    if (title.isEmpty) return null;
    for (final entry in const {
      '有声': 'audio',
      '听书': 'audio',
      '短剧': 'video',
      '看剧': 'video',
      '漫剧': 'manju',
      '漫画': 'manga',
      '书籍': 'book',
      '小说': 'book',
    }.entries) {
      if (title.contains(entry.key)) return entry.value;
    }
    return null;
  }

  // Note: 首页漫画与漫剧都保留 v1 搜索游标，重复页不等于结束；见
  // .agents/notes/implemented/bug-fix/2026-09-10-search-categories.md
  ({bool hasMore, int? nextOffset, bool hasCursor}) _searchProgress(
    List<SearchTab> tabs,
    String label,
    List<MediaItem> items, {
    required int offset,
  }) {
    if (label != '漫剧' && label != '漫画') {
      return (hasMore: items.isNotEmpty, nextOffset: null, hasCursor: false);
    }
    for (final tab in separateManjuSearchTabs(tabs)) {
      if (tab.title != label ||
          (tab.hasMore == null && tab.nextOffset == null)) {
        continue;
      }
      final next = tab.nextOffset;
      final advances = tab.hasMore != false && next != null && next > offset;
      return (
        hasMore: advances,
        nextOffset: advances ? next : null,
        hasCursor: advances,
      );
    }
    // Compatibility with loaders lacking cursor metadata. The dedicated
    // category search requests ten results; known upstream cursors win above.
    return (
      hasMore: items.isNotEmpty,
      nextOffset: items.isEmpty ? null : offset + 10,
      hasCursor: false,
    );
  }

  List<MediaItem> _forceKind(List<MediaItem> items, String kind) {
    // copyWith rather than a hand-written rebuild: rebuilding by hand dropped
    // the cover badge (and would drop any future field) on every home tab.
    //
    // 书类分类（推荐/小说/经典…）只看书：上游的小说流里混着短剧、漫画和
    // 听书卡，过去这里把它们统统改标成「小说」再画出来，首页因此以混排为主。
    // 现在以书为主，别的媒介留在自己的分类，这里直接滤掉；过滤必须发生在
    // 重标之前，否则卡片一旦被改成 book，页面就再也分不出来了。
    return items
        .where((item) => item.kind != 'manju' || kind == 'manju')
        .where((item) => kind != 'book' || item.kind == 'book')
        .map((item) => item.copyWith(kind: kind))
        .toList(growable: false);
  }

  /// Round-robin groups so the combined feed does not show a solid block of
  /// one category before the next category begins.
  List<MediaItem> _interleave(List<List<MediaItem>> groups) {
    final result = <MediaItem>[];
    final maxLength = groups.fold<int>(
      0,
      (max, group) => group.length > max ? group.length : max,
    );
    for (var index = 0; index < maxLength; index++) {
      for (final group in groups) {
        if (index < group.length) result.add(group[index]);
      }
    }
    return result;
  }
}

final homeProvider = NotifierProvider<HomeNotifier, HomeState>(
  // 2026-10-24 用户决定：首页顶栏回到本地七分类（推荐/小说/短剧/影视/
  // 漫剧/漫画/听书），不用服务端下发的 11 项——服务端表里没有「短剧/漫剧」，
  // 过滤不出这套组合，所以身份口径整条走本地表（同 dramaProvider 的
  // usesLocalTabs 机制）。
  () => HomeNotifier(
    usesLocalTabs: true,
    panTabEnabled: true,
    // vpm 核心模块区（2026-12-23 21:20 用户令）：只首页
    // 实例开模块区特判，内容区内嵌模块不跳转页面。
    coreModuleTabEnabled: true,
    // 六板块 24 小时刷新节流（2026-12-14 用户令），只首页开。
    sectionRefresh24h: true,
  ),
);

// Note: 底部导航的短剧目的地用第二个 HomeNotifier 实例而不是复用 homeProvider，
// 理由与被否掉的方案见
// .agents/notes/implemented/feature/2026-09-20-bottom-short-drama-tab.md

/// Index of 短剧 inside [HomeNotifier.tabs].
final dramaTabIndex = HomeNotifier.tabs.indexOf('短剧');

/// The bottom navigation's 短剧 destination.
///
/// It is a second instance of the same notifier rather than a category of
/// [homeProvider]: two tabs watching one provider would move together, so
/// switching the home page to 听书 would replace the 短剧 tab's feed as well.
final dramaProvider = NotifierProvider<HomeNotifier, HomeState>(
  () => HomeNotifier(
    initialTabIndex: dramaTabIndex,
    usesLocalTabs: true,
    // 短剧区每次打开随机显示（用户 2026-11-29 令）：只这个实例开，
    // 首页与最近/收藏（本地源、不经 feed）都不受影响。
    shuffleOnLoad: true,
    // 重启保留上次内容（2026-12-20 用户令每次重启进入短剧/
    // 点播区都加载、保留不要加载，覆盖此前不续接落地缓存口径）：
    // 落盘快照先上屏不转圈，后台真拉回来尾段洗牌换新批。
  ),
);
