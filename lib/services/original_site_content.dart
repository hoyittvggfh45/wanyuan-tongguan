import '../models/media_item.dart';
import 'api_client.dart';
import 'drama_playback.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'episode_source_cache.dart';

/// 番茄短剧（original）的蜘蛛客户端适配：把原生番茄接口包成
/// DramaSiteContentClient，让导出、浏览、网格走同一套口径。
///
/// 分类与随包登记表一致：全部/推荐/看剧/漫剧。全部与看剧走
/// 看剧流（tab_type=8），推荐走视频流（16），漫剧走动态漫流（24）；
/// 此前只回“全部”，分类条被这一颗占位冲掉（2026-12-21 用户报
/// 番茄短剧分类和翻页呢）。目录按各分类自己的游标顺序翻页；
/// 调用方直接要第 N 页（网格 24 小时缓存命中时首屏不出网络、
/// 新客户端游标还在第 0 页，点加载更多直接要第 2 页）时，
/// 从头顺序走游标补齐到该页，不抛跳页错（2026-12-24 用户报
/// 番茄短剧全部分类不能翻页：旧口径跳页抛 StateError，网格
/// 把它记成加载更多失败、重试同一页永远失败）。
/// 详情走短剧目录，取流走短剧 content（stream）。
/// 导出模型每条只记一个地址：详情多集时记第一集可播地址。
class OriginalContentClient extends DramaSiteContentClient {
  OriginalContentClient({
    Future<HomepagePage> Function({
      int tabType,
      int tabIndex,
      int offset,
      String? sessionId,
    })?
    homepageLoader,
    Future<List<List<Chapter>>> Function(String seriesId)? directoryLoader,
    Future<Map<String, dynamic>> Function(String seriesId)? detailLoader,
    Future<Map<String, dynamic>> Function(String itemId)? contentLoader,
  }) : _homepageLoader =
           homepageLoader ??
           (({
             int tabType = 8,
             int tabIndex = 2,
             int offset = 0,
             String? sessionId,
           }) => ApiClient.instance.homepagePage(
             tabType: tabType,
             offset: offset,
             sessionId: sessionId,
             // 只带 tab_type 时后端补 tab_index=0，等于永远要
             // 推荐流的区块；下标按 HomeNotifier.tabs 对齐各频道。
             tabIndex: tabIndex,
           )),
       _directoryLoader =
           directoryLoader ??
           ((seriesId) =>
               ApiClient.instance.directoryChapters(seriesId, tab: '短剧')),
       _detailLoader =
           detailLoader ?? ((seriesId) => ApiClient.instance.detail(seriesId)),
       _contentLoader =
           contentLoader ??
           ((itemId) =>
               ApiClient.instance.content(itemId, tab: '短剧', mode: 'stream'));

  final Future<HomepagePage> Function({
    int tabType,
    int tabIndex,
    int offset,
    String? sessionId,
  })
  _homepageLoader;
  final Future<List<List<Chapter>>> Function(String seriesId) _directoryLoader;
  final Future<Map<String, dynamic>> Function(String seriesId) _detailLoader;
  final Future<Map<String, dynamic>> Function(String itemId) _contentLoader;

  /// 顺序翻页游标按分类各记一份：切分类/预取下一页互不串游标；
  /// 页码倒退或重进该分类时从头开始。
  final Map<String, _OriginalFeedCursor> _cursors = {};

  /// 同分类 catalog 串行尾：网格预取下一页与用户点加载更多会
  /// 并发要同一页，不串行两路同读一个游标、重复取同一 offset
  /// 还互相覆盖 lastPage。串行后第二路命中已取页缓存直接回。
  final Map<String, Future<void>> _catalogTails = {};

  static const _categoryTabs = <String, ({int tabType, int tabIndex})>{
    'all': (tabType: 8, tabIndex: 2),
    'recommend': (tabType: 16, tabIndex: 7),
    'watch': (tabType: 8, tabIndex: 2),
    'manju': (tabType: 24, tabIndex: 4),
  };

  @override
  Future<List<DramaSiteCategory>> categories() async {
    return const [
      DramaSiteCategory('all', '全部'),
      DramaSiteCategory('recommend', '推荐'),
      DramaSiteCategory('watch', '看剧'),
      DramaSiteCategory('manju', '漫剧'),
    ];
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) {
    final tail = _catalogTails[categoryId] ?? Future<void>.value();
    final result = tail.then((_) => _catalogLocked(categoryId, page));
    _catalogTails[categoryId] = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<DramaSiteCatalogPage> _catalogLocked(
    String categoryId,
    int page,
  ) async {
    final cursor = _cursors.putIfAbsent(categoryId, _OriginalFeedCursor.new);
    if (page <= 1) {
      cursor.reset();
      return _fetchPage(categoryId, cursor, 1);
    }
    // 同页重复要（预取与点按撞同一页、失败重试同一页）：回已取
    // 的那一页，不再打网络、不推进游标。
    if (page == cursor.lastPage && cursor.lastResult != null) {
      return cursor.lastResult!;
    }
    if (cursor.exhausted && page > cursor.lastPage) {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    if (page != cursor.lastPage + 1) {
      // 跳页/新客户端直接要第 N 页（网格缓存命中首屏不出网络、
      // 游标还在第 0 页就点加载更多要第 2 页）：短剧流是游标
      // 不是页码，从头顺序走游标补齐前面的页再回目标页，不抛
      // 错让网格记成加载更多失败后重试同一页永远失败。
      cursor.reset();
      for (var p = 1; p < page; p++) {
        await _fetchPage(categoryId, cursor, p);
        if (cursor.exhausted) {
          return const DramaSiteCatalogPage(items: [], hasMore: false);
        }
      }
    }
    return _fetchPage(categoryId, cursor, page);
  }

  Future<DramaSiteCatalogPage> _fetchPage(
    String categoryId,
    _OriginalFeedCursor cursor,
    int page,
  ) async {
    final tab = _categoryTabs[categoryId] ?? _categoryTabs['all']!;
    final offset = cursor.nextOffset ?? 0;
    final feed = await _homepageLoader(
      tabType: tab.tabType,
      tabIndex: tab.tabIndex,
      offset: offset,
      sessionId: cursor.sessionId,
    );
    cursor.lastPage = page;
    cursor.sessionId = feed.sessionId ?? cursor.sessionId;
    // 上游有时只回卡片不回 next_offset（或回不前进的游标）：旧口径
    // 直接判到底，网格没有「加载更多」、滑到底也不续。只要本页有
    // 新卡就按已取条数推进 offset 继续翻；下一页回空或整页重复
    // 才判到底，不会无限翻同一页。
    final fresh = [
      for (final item in feed.items)
        if (item.id.isEmpty || cursor.seenIds.add(item.id)) item,
    ];
    final upstreamNext = feed.nextOffset;
    if (feed.items.isEmpty || fresh.isEmpty) {
      cursor.exhausted = true;
      cursor.nextOffset = null;
    } else {
      cursor.exhausted = false;
      cursor.nextOffset = upstreamNext != null && upstreamNext > offset
          ? upstreamNext
          : offset + feed.items.length;
    }
    final result = DramaSiteCatalogPage(
      items: [
        for (final item in feed.items)
          DramaSiteItem(
            id: item.id,
            title: item.title,
            cover: item.cover,
            remark: item.ep,
          ),
      ],
      hasMore: !cursor.exhausted,
    );
    cursor.lastResult = result;
    return result;
  }

  String _firstString(Map<String, dynamic> data, List<String> keys) {
    for (final key in keys) {
      final value = data[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
      if (value != null && value is! String && '$value'.trim().isNotEmpty) {
        return '$value'.trim();
      }
    }
    return '';
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final volumes = await _directoryLoader(seriesId);
    var title = '';
    var cover = '';
    var synopsis = '';
    try {
      final envelope = await _detailLoader(seriesId);
      final data = envelope['data'] is Map
          ? Map<String, dynamic>.from(envelope['data'] as Map)
          : <String, dynamic>{};
      title = _firstString(data, ['book_name', 'title', 'name']);
      cover = _firstString(data, ['cover', 'thumb_pic', 'thumb', 'pic']);
      synopsis = _firstString(data, [
        'abstract',
        'synopsis',
        'description',
        'intro',
      ]);
    } catch (_) {
      // 书详情拿不到不影响目录与取流：标题与简介留空，导出时
      // 用列表封面兜底，浏览详情页仍能看到选集。
    }
    final episodes = <DramaSiteEpisode>[];
    for (final volume in volumes) {
      for (final chapter in volume) {
        episodes.add(
          DramaSiteEpisode(
            videoId: '\u0001${chapter.itemId}',
            title: chapter.title,
            seriesId: seriesId,
          ),
        );
      }
    }
    return DramaSiteDetail(
      id: seriesId,
      title: title,
      cover: cover,
      synopsis: synopsis,
      episodes: episodes,
    );
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final parts = episode.videoId.split('\u0001');
    if (parts.length < 2 || parts.sublist(1).join('\u0001').isEmpty) {
      throw StateError('选集缺少播放信息');
    }
    final playId = parts.sublist(1).join('\u0001');
    final response = await _contentLoader(playId);
    final source = EpisodeSource.fromResponse(response);
    return DramaPlaySource(
      url: source.url,
      keyHex: source.keyHex,
      variants: [
        for (final variant in source.variants)
          DramaPlayVariant(
            name: variant.name,
            url: variant.url,
            keyHex: variant.keyHex,
            height: variant.height,
          ),
      ],
    );
  }
}

class _OriginalFeedCursor {
  int lastPage = 0;
  int? nextOffset;
  String? sessionId;
  bool exhausted = false;
  DramaSiteCatalogPage? lastResult;
  final Set<String> seenIds = <String>{};

  void reset() {
    lastPage = 0;
    nextOffset = null;
    sessionId = null;
    exhausted = false;
    lastResult = null;
    seenIds.clear();
  }
}
