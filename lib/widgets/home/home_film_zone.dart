import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/media_item.dart';
import '../../pages/video_page.dart';
import '../../services/api_client.dart';
import '../../services/content_filter.dart';
import '../../services/drama_site_content.dart';
import '../../services/drama_site_play.dart';
import '../../services/source_registry.dart';
import '../film_strip/film_strip_preview.dart' show FilmStripSource;
import '../series_detail/moyi_detail_theme.dart';
import 'home_feed_states.dart';
import 'home_media_card.dart';
import 'home_shelf.dart';

/// 推荐页顶部的「点播」区（原「影视」，2026-12-21 用户令改叫点播）：短剧区后面平铺推荐影视。
///
/// 不再是一排站点圆片、站点也不当一级分类：直接从已解锁的影视站
/// 里取内容，拼成一张视频卡片网格（三列）平铺展示，卡片点开走
/// 原站详情页（与点播页网格同路）。
///
/// 取数方式：每次取窗口内 3 个站的「全部」分类第 1 页（并行，单站
/// 30 秒超时），每站最多留 6 张，拼成一屏推荐；某站取不到就跳过
/// 该站（页脚记一笔，不卡住整区）。点「换一批」换下 3 个站；
/// 修为到了新档位，解锁的站自动进池子，未解锁的站完全不显示。
///
/// 只放点播（电影/剧集）：短剧站已从点播区站表摘掉（见
/// [visibleVideoZoneSites]），阅读站也不在这里（小说/漫画/听书
/// 走各自的分站区）；短剧区本身原样不动。
class HomeFilmZone extends StatefulWidget {
  const HomeFilmZone({
    super.key,
    required this.gridWidth,
    this.sites,
    this.clientForSite,
  });

  final double gridWidth;

  /// 注入可见站表（页测用）：为空时按当前修为从核心登记表现取。
  final List<({String id, String name, String kind})>? sites;

  /// 注入取数客户端（页测用）：为空时按站 id 自行取客户端。
  final DramaSiteContentClient? Function(String siteId)? clientForSite;

  @override
  State<HomeFilmZone> createState() => _HomeFilmZoneState();
}

/// 一窗取的站数：3 站拼一屏推荐，又不至于一次拉爆。
const int _filmWindowSize = 3;

/// widget 层 `.timeout()` 相对 ApiClient 预算的余量：ApiClient 的超时
/// 是主预算（分类 30 秒、目录 45 秒），widget 的超时只当兜底——防
/// 非核心客户端没有自己的超时一直挂起；比 ApiClient 多 5 秒，
/// 不盖帽 ApiClient 的预算，超时的错以 ApiClient 的为准。
const Duration _clientTimeoutMargin = Duration(seconds: 5);

/// 每站最多留的卡片数：3 站 × 6 张 = 一屏 18 张。
const int _filmItemsPerSite = 6;

/// 一屏推荐至少凑到的卡数：首窗 3 站回空/失败/只回占位垃圾卡时
/// 继续往后取站补齐（2026-12-21 用户截图：点播区只剩一张
/// 「分类暂时打不开」占位卡、没有推荐），不再首窗定生死。
const int _filmMinItems = 9;

/// 单轮最多试的站数：补齐有上限，慢站不把整区拖死；试满仍不够
/// 就如实摆已取到的。
const int _filmMaxSitesPerLoad = 12;

/// 站点回的占位/报错垃圾卡（不是真作品）：标题是提示文案的
/// 不进推荐，免得整区只剩一张「分类暂时打不开」。
bool _isJunkFilmItem(DramaSiteItem item) {
  final title = item.title.trim();
  if (title.isEmpty || item.id.trim().isEmpty) return true;
  const junkMarks = [
    '暂时打不开',
    '稍后重试',
    '请稍后',
    '系统提示',
    '加载失败',
    '暂无内容',
    '没有找到',
    '页面不存在',
  ];
  return junkMarks.any(title.contains);
}

/// 一站取到的推荐卡片。
class _FilmSiteItems {
  const _FilmSiteItems({required this.siteId, required this.items});

  final String siteId;
  final List<DramaSiteItem> items;
}

class _HomeFilmZoneState extends State<HomeFilmZone> {
  int _windowStart = 0;
  List<_FilmSiteItems> _sections = [];
  int _failed = 0;
  bool _loading = false;
  bool _loaded = false;

  /// 取数代次：修为变化/换站表时新一轮取数自增，旧一轮回来时
  /// 代次对不上就丢弃，不拿旧窗口覆盖新池子。
  int _loadGeneration = 0;

  /// 影视池：只留视频站（kind == 'video'），短剧与阅读站不在此列。
  List<({String id, String name, String kind})> get _pool {
    final sites = widget.sites ?? visibleFilmZoneSites();
    return [
      for (final site in sites)
        if (site.kind == 'video') site,
    ];
  }

  @override
  void initState() {
    super.initState();
    ContentFilterPreferences.instance.config.addListener(_onFilterChanged);
    unawaited(ContentFilterPreferences.instance.load());
    // 打开推荐页即取第一窗推荐，不等用户点站。
    unawaited(_loadWindow());
  }

  void _onFilterChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    ContentFilterPreferences.instance.config.removeListener(_onFilterChanged);
    super.dispose();
  }

  @override
  void didUpdateWidget(HomeFilmZone oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sites != oldWidget.sites) {
      _windowStart = 0;
      unawaited(_loadWindow());
    }
  }

  Future<DramaSiteContentClient?> _clientFor(String siteId) async {
    final injected = widget.clientForSite;
    if (injected != null) return injected(siteId);
    return dramaSiteContentClient(siteId) ??
        await SourceRegistry.instance.clientFor(siteId);
  }

  /// 取一站推荐：null = 该站失败（超时/报错），跳过并记入 `_failed`；
  /// 空列表的 [_FilmSiteItems] = 该站正常回空，不是失败，不记失败——
  /// 核心正常回空与核心调用超时是两回事，别把空列表算成失败。
  Future<_FilmSiteItems?> _fetchOne(
    ({String id, String name, String kind}) site,
  ) async {
    try {
      final client = await _clientFor(site.id);
      if (client == null) return null;
      // 先取真实首分类再取列表：核心站登记里只有「全部」兜底，
      // `catalog('all')` 对多数核心站是空的（mjv011 的 all 地址
      // 只回 1822 字节跳转页、avyan 回「系统提示」页）。分类
      // 取不到就回落 'all'，行为与原来一致；超时按 ApiClient 的
      // 分类预算 + 余量，不盖帽。
      var categoryId = 'all';
      try {
        final categories = await client.categories().timeout(
          ApiClient.dramaCategoriesTimeout + _clientTimeoutMargin,
        );
        final usable = categories
            .where((c) => c.id.isNotEmpty && c.id != 'all')
            .toList();
        if (usable.isNotEmpty) {
          categoryId = usable.first.id;
        } else if (categories.isNotEmpty) {
          categoryId = categories.first.id;
        }
      } catch (_) {}
      final page = await client
          .catalog(categoryId, 1)
          .timeout(ApiClient.dramaCatalogTimeout + _clientTimeoutMargin);
      // 首页推荐必须视频（2026-12-12 用户令）：目录卡（女优/
      // 分类/标签 folder）不进影视区推荐，先滤再取数，
      // 不够就少推，不拿文件夹凑。
      return _FilmSiteItems(
        siteId: site.id,
        items: page.items
            .where((item) => !item.isFolder && !_isJunkFilmItem(item))
            .take(_filmItemsPerSite)
            .toList(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadWindow() async {
    final pool = _pool;
    if (pool.isEmpty) return;
    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _failed = 0;
    });
    // 分窗续取：每窗 3 站并行，凑够一屏推荐（或试满站数上限/
    // 池子取完）才停。首窗全空/全失败/只回垃圾卡时自动往后补，
    // 不再只剩一张占位卡（2026-12-21 用户截图）。
    final got = <_FilmSiteItems>[];
    var failed = 0;
    var tried = 0;
    var total = 0;
    while (total < _filmMinItems &&
        tried < _filmMaxSitesPerLoad &&
        tried < pool.length) {
      final window = [
        for (var i = 0; i < _filmWindowSize && tried + i < pool.length; i++)
          pool[(_windowStart + tried + i) % pool.length],
      ];
      final results = await Future.wait([
        for (final site in window) _fetchOne(site),
      ]);
      if (!mounted || generation != _loadGeneration) return;
      tried += window.length;
      for (final result in results) {
        if (result == null) {
          failed++;
        } else {
          got.add(result);
          total += result.items.length;
        }
      }
    }
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _sections = got;
      _failed = failed;
      _loading = false;
      _loaded = true;
      // 换一批从本轮试过的站之后接着取，不重复摆刚试过的窗。
      _nextWindowStart = (_windowStart + tried) % pool.length;
    });
  }

  int _nextWindowStart = 0;

  void _nextWindow() {
    final pool = _pool;
    if (pool.length <= _filmWindowSize) return;
    setState(() {
      _windowStart = _nextWindowStart;
      _sections = [];
      _loaded = false;
    });
    unawaited(_loadWindow());
  }

  @override
  Widget build(BuildContext context) {
    final pool = _pool;
    const columns = 3;
    final cardWidth =
        (widget.gridWidth - (columns - 1) * homeGridGap) / columns;
    final scaler = MediaQuery.textScalerOf(context);
    final total = _sections.fold<int>(0, (sum, s) => sum + s.items.length);
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: HomeSectionHeader(
            key: const Key('film-zone-header'),
            title: '点播',
          ),
        ),
        if (pool.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                '暂无可显示的点播站',
                style: TextStyle(color: moyiMutedOnDark),
              ),
            ),
          )
        else if (_loading && !_loaded)
          const SliverToBoxAdapter(child: HomeFeedLoading())
        else if (total == 0)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 全失败（超时/报错）与全回空是两回事：前者说取不到、
                  // 后者如实说暂无内容，不把空列表说成取不到。
                  Text(
                    _failed > 0 ? '推荐点播暂时取不到，稍后再试一次。' : '推荐点播暂无内容。',
                    style: TextStyle(color: moyiMutedOnDark),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: _loading ? null : _loadWindow,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          )
        else ...[
          for (final section in _sections)
            if (ContentFilter.visibleSiteItems(
              ContentFilterPreferences.instance.config.value,
              section.items,
              watchedIds: ContentFilterPreferences.instance.watchedIds,
            ) case final visibleItems when visibleItems.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: homeGutter),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: homeGridGap,
                  mainAxisSpacing: 20,
                  mainAxisExtent: homeCardExtent(context, cardWidth, scaler),
                ),
                delegate: SliverChildBuilderDelegate((context, index) {
                  final item = visibleItems[index];
                  return HomeMediaCard(
                    item: MediaItem(
                      id: item.id,
                      title: item.title,
                      cover: item.cover,
                      author: '',
                      badge: '',
                      ep: item.remark,
                      kind: 'film',
                    ),
                    coverWidth: cardWidth,
                    previewId: 'site:${section.siteId}:${item.id}',
                    previewResolver: item.isFolder
                        ? null
                        : () async {
                            final source = await resolveSitePreviewSource(
                              section.siteId,
                              item,
                            );
                            return source == null
                                ? null
                                : FilmStripSource(
                                    source.url,
                                    keyHex: source.keyHex,
                                  );
                          },
                    onTap: () =>
                        openDramaSiteItem(context, section.siteId, item),
                  );
                }, childCount: visibleItems.length),
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  if (_failed > 0)
                    Expanded(
                      child: Text(
                        '$_failed 个站取不到，已跳过',
                        style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                      ),
                    )
                  else
                    const Spacer(),
                  if (pool.length > _filmWindowSize)
                    OutlinedButton(
                      key: const ValueKey('film-zone-next-batch'),
                      onPressed: _loading ? null : _nextWindow,
                      child: Text(_loading ? '加载中…' : '换一批'),
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}
