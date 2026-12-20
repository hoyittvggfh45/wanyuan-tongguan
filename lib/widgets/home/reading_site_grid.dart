import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../pages/home_provider.dart' show coreReadingRecommendItem;
import '../../pages/site_verify_page.dart';
import '../../services/legado_content.dart' show LegadoContentClient;
import '../../services/site_cookie_store.dart';
import '../../services/drama_site_content.dart';
import '../../services/drama_site_play.dart';
import '../../services/section_refresh_gate.dart';
import '../../services/source_registry.dart';
import '../../services/user_facing_error.dart';
import '../../services/zone_source_gate.dart';
import '../series_detail/moyi_detail_theme.dart';
import 'home_feed_states.dart';
import 'home_media_card.dart';
import 'home_shelf.dart';

/// 阅读区（小说 / 听书 / 漫画）单源目录网格：本区选了某个具体源
/// 时替掉多源合并流，画该源自己的目录（与短剧 / 影视区选站后画
/// DramaSiteGrid 同一个位置、同一套状态形态）。分类由首页的
/// 阅读区分类条切换（categoryId 传入），翻页走底部「加载更多」。
///
/// 取数客户端：核心阅读站走 readingSiteContentClient（与合并
/// 分类页同一路），其余源（导入书源、站点库阅读站）走登记表
/// clientFor。卡片映射走 coreReadingRecommendItem（source 打
/// `engine:<siteId>` 前缀），点卡走 openDramaSiteItem 站内详情
/// 链路——小说进阅读详情、听书进听书详情、漫画进漫画详情，与
/// 合并流点卡去向一致，保证「切换后消费端用新源」：目录、详情、
/// 章节都出自所选源。
class ReadingSiteGrid extends StatefulWidget {
  const ReadingSiteGrid({
    super.key,
    required this.siteId,
    required this.zone,
    required this.categoryId,
    required this.gridWidth,
    this.client,
  });

  final String siteId;
  final ReadingZone zone;
  final String categoryId;
  final double gridWidth;

  /// 测试注入的客户端；为空时走核心阅读工厂 / 登记表解析。
  final DramaSiteContentClient? client;

  @override
  State<ReadingSiteGrid> createState() => _ReadingSiteGridState();
}

class _ReadingSiteGridState extends State<ReadingSiteGrid> {
  DramaSiteContentClient? _client;
  List<DramaSiteItem> _items = [];
  final Set<String> _seenIds = <String>{};
  int _page = 1;
  bool _hasMore = false;
  bool _loading = true;
  bool _loadingMore = false;
  bool _loadMoreFailed = false;
  String? _loadMoreError;
  String? _error;
  bool _errorIsTimeout = false;

  /// 只有搜索、没有发现页的书源（WASM 插件未声明 discover /
  /// Legado 没给发现规则）：本页直接给站内搜索框，搜到的书
  /// 照常进详情、阅读器与自带朗读，不再整页报能力错误。
  /// 伪分类 'all' 兜底后真正取数的分类（2026-12-18 听书不能
  /// 翻页选书）：选源落地先喂 'all'，一批听书源对 'all' 回空/
  /// 抛错，分类条又要等分类接口回来才切真分类，期间整格空着
  /// 没书可选、更谈不上翻页。网格自己换首个真实分类重试并
  /// 记住它，翻页接着同一真分类取，不回 'all'。
  String? _effectiveCategoryId;

  /// folder 页内下钻（2026-12-20 用户令，通用所有源）：目录卡
  /// 点开本页内换列表、顶部分类不变，带返回上一级/面包屑，
  /// 不跳新页面。与点播网格同一口径。
  final List<
    ({
      String? drillId,
      String title,
      List<DramaSiteItem> items,
      int page,
      bool hasMore,
      Set<String> seenIds,
    })
  >
  _ancestors = [];
  String? _drillId;
  String _drillTitle = '';
  bool get _drilled => _drillId != null;

  void _drillInto(DramaSiteItem item) {
    setState(() {
      _ancestors.add((
        drillId: _drillId,
        title: _drilled ? _drillTitle : '分类',
        items: _items,
        page: _page,
        hasMore: _hasMore,
        seenIds: Set.of(_seenIds),
      ));
      _drillId = item.drillId;
      _drillTitle = item.title;
      _items = [];
      _seenIds.clear();
      _page = 1;
      _hasMore = false;
      _error = null;
    });
    unawaited(_loadFirst(manual: true));
  }

  void _drillBack() {
    if (_ancestors.isEmpty) return;
    final frame = _ancestors.removeLast();
    setState(() {
      _drillId = frame.drillId;
      _drillTitle = frame.drillId == null ? '' : frame.title;
      _items = frame.items;
      _seenIds
        ..clear()
        ..addAll(frame.seenIds);
      _page = frame.page;
      _hasMore = frame.hasMore;
      _loading = false;
      _error = null;
    });
  }

  Widget _breadcrumbBar() {
    final labels = [for (final f in _ancestors) f.title, _drillTitle];
    return Padding(
      key: const ValueKey('reading-drill-breadcrumb'),
      padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 8),
      child: Row(
        children: [
          PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) _drillBack();
            },
            child: const SizedBox.shrink(),
          ),
          TextButton.icon(
            key: const ValueKey('reading-drill-back'),
            onPressed: _drillBack,
            icon: const Icon(Icons.arrow_back, size: 16),
            label: const Text('返回上一级'),
            style: TextButton.styleFrom(
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              labels.join(' › '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
            ),
          ),
        ],
      ),
    );
  }

  bool _searchOnly = false;
  bool _searching = false;
  bool _searched = false;
  String? _searchError;
  final TextEditingController _searchController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadFirst());
  }

  @override
  void didUpdateWidget(ReadingSiteGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.siteId != widget.siteId) {
      // 换源必须换客户端：清掉上一个源解析出的客户端，别拿旧源
      // 的目录冒充新源（首页按源 + 分类给网格换 Key 时 State 本就
      // 重建，这里是同 Key 直改 siteId 的兜底）。
      _client = null;
      _searchOnly = false;
      _searched = false;
      _searchError = null;
      _searchController.clear();
    }
    if (oldWidget.siteId != widget.siteId ||
        oldWidget.categoryId != widget.categoryId) {
      _effectiveCategoryId = null;
      _ancestors.clear();
      _drillId = null;
      _drillTitle = '';
      unawaited(_loadFirst());
    }
  }

  Future<DramaSiteContentClient?> _resolveClient() async {
    if (_client != null) return _client;
    var client = widget.client ?? readingSiteContentClient(widget.siteId);
    client ??= await SourceRegistry.instance.clientFor(widget.siteId);
    _client = client;
    return client;
  }

  /// 取一页目录：'all'/空伪分类首屏空回包或抛错时，换本站
  /// 首个真实分类重试一次并记住（同点播网格口径，翻页接着
  /// 真分类取）；真分类也空才如实回空/抛错，不吞站方故障。
  Future<DramaSiteCatalogPage> _catalog(
    DramaSiteContentClient client,
    int page,
  ) async {
    final categoryId = _drillId ?? _effectiveCategoryId ?? widget.categoryId;
    if (page != 1 || (categoryId != 'all' && categoryId.isNotEmpty)) {
      return client
          .catalog(categoryId, page)
          .timeout(const Duration(seconds: 45));
    }
    DramaSiteCatalogPage? first;
    Object? firstError;
    try {
      first = await client
          .catalog(categoryId, page)
          .timeout(const Duration(seconds: 45));
      if (first.items.isNotEmpty) return first;
    } catch (e) {
      firstError = e;
    }
    try {
      final categories = filterCategoriesForContentType(
        await client.categories().timeout(const Duration(seconds: 45)),
        widget.zone.contentType,
      );
      for (final category in categories) {
        if (category.id.isEmpty ||
            category.id == 'all' ||
            category.id == 'author') {
          continue;
        }
        final retry = await client
            .catalog(category.id, page)
            .timeout(const Duration(seconds: 45));
        if (retry.items.isNotEmpty) {
          _effectiveCategoryId = category.id;
          return retry;
        }
      }
    } catch (_) {
      if (firstError != null) throw firstError;
    }
    if (first != null) return first;
    throw firstError ?? StateError('该站源当前不可用');
  }

  /// 24 小时缓存键：区 + 站 + 分类（2026-12-14 用户令，六板块
  /// 节流）：每个源第一次切过去真加载，24 小时内再切回来出该源
  /// 落盘缓存，满 24 小时才真刷新；各源计时互不影响。
  String get _sectionCacheKey => SectionRefreshGate.gridKey(
    scope: 'reading-${widget.zone.name}',
    siteId: widget.siteId,
    categoryId: widget.categoryId,
  );

  Future<void> _loadFirst({bool manual = false}) async {
    // 缓存优先（同点播网格口径）：先出任意年龄落盘缓存，
    // 24 小时内新鲜不拉网络，过期后台真拉、失败保留旧内容；
    // 首次无缓存才整页加载态。
    SectionGridSnapshot? cached;
    if (_items.isEmpty && !_drilled) {
      cached = await SectionRefreshGate.instance.staleGrid(_sectionCacheKey);
      if (!mounted) return;
      if (cached != null && cached.items.isNotEmpty) {
        _seenIds
          ..clear()
          ..addAll(cached.items.map((item) => item.id));
        setState(() {
          _items = cached!.items;
          _page = 1;
          _hasMore = cached.hasMore;
          _loading = false;
          _error = null;
        });
        if (!manual &&
            SectionRefreshGate.withinInterval(cached.savedAt, DateTime.now())) {
          return;
        }
      }
    }
    setState(() {
      _loading = _items.isEmpty;
      if (_items.isEmpty) {
        _error = null;
        _errorIsTimeout = false;
      }
      _loadMoreFailed = false;
      _loadMoreError = null;
    });
    try {
      final client = await _resolveClient();
      if (!mounted) return;
      if (client == null) {
        setState(() {
          if (_items.isEmpty) {
            _hasMore = false;
            _error = '该站源当前不可用';
          }
          _loading = false;
        });
        return;
      }
      _searchOnly =
          client is SearchOnlyContentClient &&
          (client as SearchOnlyContentClient).searchOnly;
      if (_searchOnly) {
        // 没有发现页可拉：停在站内搜索态等用户输词，不走目录
        // 缓存、不撞不存在的 discover 能力。已搜出的结果在
        // 同源重建时保留（_searched 时不清空）。
        setState(() {
          if (!_searched) _items = [];
          _hasMore = false;
          _loading = false;
          _error = null;
        });
        return;
      }
      final page = await _catalog(client, 1);
      if (!mounted) return;
      if (page.items.isEmpty && _items.isNotEmpty) {
        setState(() => _loading = false);
        return;
      }
      _seenIds
        ..clear()
        ..addAll(page.items.map((item) => item.id));
      setState(() {
        _items = page.items;
        _page = 1;
        _hasMore = page.hasMore;
        _loading = false;
      });
      // 真加载成功落盘并（重新）计时，空回包内部不存；下钻层
      // 不写分类缓存，免污染分类首屏。
      if (!_drilled) {
        unawaited(
          SectionRefreshGate.instance.saveGrid(
            _sectionCacheKey,
            page.items,
            hasMore: page.hasMore,
          ),
        );
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (_items.isEmpty) {
          _error = '加载超时';
          _errorIsTimeout = true;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (_items.isEmpty) _error = e.toString();
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore) return;
    setState(() {
      _loadingMore = true;
      _loadMoreFailed = false;
      _loadMoreError = null;
    });
    try {
      final client = await _resolveClient();
      if (!mounted) return;
      if (client == null) throw StateError('该站源当前不可用');
      // 整页都是已见条目（站方翻页回第一页/游标不动）时自动
      // 续取下一页，最多连取 3 页：停在原地看着就是「不能
      // 翻页」。空 id 条目不占去重位，免得第一条空 id 把后面
      // 全挡掉。单页抛错先自动重试同页一次，仍失败跳下一页
      // 连试（2026-12-18 听书翻页加载失败：一页坏死整格停摆，
      // 手点重试还是同一坏页）；3 页全失败才上屏原因等手点。
      var next = _page;
      var hasMore = _hasMore;
      var succeeded = false;
      Object? lastError;
      final fresh = <DramaSiteItem>[];
      for (var attempt = 0; attempt < 3 && hasMore; attempt++) {
        next += 1;
        DramaSiteCatalogPage? page;
        for (var retry = 0; retry < 2; retry++) {
          try {
            page = await _catalog(client, next);
            break;
          } catch (e) {
            lastError = e;
            if (retry == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 400));
              if (!mounted) return;
            }
          }
        }
        if (!mounted) return;
        if (page == null) continue;
        succeeded = true;
        hasMore = page.hasMore;
        for (final item in page.items) {
          if (item.id.isEmpty || _seenIds.add(item.id)) fresh.add(item);
        }
        if (fresh.isNotEmpty) break;
      }
      if (!succeeded && lastError != null) throw lastError;
      setState(() {
        _page = next;
        _hasMore = hasMore;
        _items = [..._items, ...fresh];
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _loadMoreFailed = true;
        _loadMoreError = userFacingError(e);
      });
    }
  }

  Future<void> _runSearch() async {
    final query = _searchController.text.trim();
    if (query.isEmpty || _searching) return;
    setState(() {
      _searching = true;
      _searchError = null;
    });
    try {
      final client = await _resolveClient();
      if (!mounted) return;
      if (client == null) throw StateError('该站源当前不可用');
      final items = await client
          .search(query)
          .timeout(const Duration(seconds: 45));
      if (!mounted) return;
      final seen = <String>{};
      setState(() {
        _items = [
          for (final item in items)
            if (item.id.isNotEmpty && seen.add(item.id)) item,
        ];
        _searched = true;
        _searching = false;
        _hasMore = false;
      });
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searched = true;
        _searchError = '搜索超时，请重试';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searched = true;
        _searchError = e is StateError ? e.message : '搜索失败，请重试';
      });
    }
  }

  Widget _searchHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(homeGutter, 12, homeGutter, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const ValueKey('reading-site-search-field'),
            controller: _searchController,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _runSearch(),
            decoration: InputDecoration(
              hintText: '输入书名或作者，在本站搜索',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searching
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : IconButton(
                      key: const ValueKey('reading-site-search-button'),
                      icon: const Icon(Icons.arrow_forward),
                      tooltip: '搜索',
                      onPressed: _runSearch,
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '这个书源没有发现页，搜到的书打开后可阅读、也可听读。',
            style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
          ),
        ],
      ),
    );
  }

  /// CF/浏览器验证态：当前站源内打开验证页，完成后回流重试，
  /// 不让用户绕「我的›模組」（2026-12-20 輕小說文庫截图）。
  bool get _isVerifyChallenge =>
      _error != null && SiteCookieStore.isVerifyChallengeError(_error!);

  Future<String> _verifyUrl() async {
    final entry = SourceRegistry.instance.customById(widget.siteId);
    final candidates = <String>[
      '${entry?.extra['bookSourceUrl'] ?? ''}',
      '${entry?.extra['url'] ?? ''}',
      entry?.address ?? '',
    ];
    final client = _client;
    if (client is LegadoContentClient) candidates.insert(0, client.source.url);
    for (final candidate in candidates) {
      final text = candidate.trim().split('##').first;
      if (text.startsWith('http')) return text;
    }
    // py/js 源：从源码里找第一个站点地址作验证入口。
    final path = entry?.extra['path'];
    if (path is String && path.isNotEmpty) {
      try {
        final text = await File(path).readAsString();
        final match = RegExp(
          r'https?://[^\s"'
          "'"
          '<>]+',
        ).firstMatch(text);
        if (match != null) return match.group(0)!;
      } catch (_) {}
    }
    return '';
  }

  Future<void> _openVerify() async {
    final url = await _verifyUrl();
    if (!mounted) return;
    if (url.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('没找到本站验证地址，换个源试试')));
      return;
    }
    final entry = SourceRegistry.instance.customById(widget.siteId);
    final done = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => SiteVerifyPage(title: entry?.name ?? '本站', url: url),
      ),
    );
    if (!mounted || done != true) return;
    _client = null;
    await _loadFirst(manual: true);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _items.isEmpty) {
      if (!_drilled) {
        return const SliverToBoxAdapter(child: HomeFeedLoading());
      }
      return SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(child: _breadcrumbBar()),
          const SliverToBoxAdapter(child: HomeFeedLoading()),
        ],
      );
    }
    if (_searchOnly && _items.isEmpty) {
      return SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(child: _searchHeader(context)),
          SliverToBoxAdapter(
            child: _searchError != null
                ? HomeFeedError(
                    headline: '没搜成',
                    message: _searchError!,
                    detail: '',
                    onRetry: _runSearch,
                  )
                : HomeFeedEmpty(
                    title: _searched ? '本站没搜到' : '搜书开始阅读',
                    message: _searched ? '换个书名或作者再试试' : '输入书名或作者，在本站搜索',
                    actionLabel: _searched ? '重新搜索' : '搜索',
                    onRefresh: _runSearch,
                  ),
          ),
        ],
      );
    }
    if (_error != null && _items.isEmpty) {
      return SliverToBoxAdapter(
        child: HomeFeedError(
          headline: '故事还在路上',
          message: _errorIsTimeout
              ? '加载超时，请重试。'
              : _isVerifyChallenge
              ? '本站触发了浏览器验证，在本页完成验证后自动重试，不用去别处。'
              : '暂时无法加载该站源，稍后再试一次。',
          detail: _isVerifyChallenge
              ? '本站需要先过一次人机验证（Cloudflare）。点下面「浏览器验证」在本页完成，回来自动重试。'
              : _error!,
          onRetry: () => _loadFirst(manual: true),
          secondaryLabel: _isVerifyChallenge ? '浏览器验证' : null,
          onSecondary: _isVerifyChallenge ? _openVerify : null,
        ),
      );
    }
    if (_items.isEmpty) {
      return SliverToBoxAdapter(
        child: HomeFeedEmpty(
          title: '暂无内容',
          message: '换个分类，或刷新发现新故事',
          actionLabel: '重新加载',
          onRefresh: () => _loadFirst(manual: true),
        ),
      );
    }
    const columns = 3;
    final scaler = MediaQuery.textScalerOf(context);
    return SliverMainAxisGroup(
      slivers: [
        if (_drilled) SliverToBoxAdapter(child: _breadcrumbBar()),
        if (_searchOnly) SliverToBoxAdapter(child: _searchHeader(context)),
        // 卡宽按 sliver 实际拿到的横向约束算，不信调用方传的
        // gridWidth：格子真实宽度由约束决定（视口宽 - 两侧
        // homeGutter 内边距），mainAxisExtent 却按 gridWidth 推
        // 时两者一旦对不上（调用方口径不同 / 约束变化），封面
        // 按真实格宽长高、格高却按旧宽算，Column 直接溢出。
        // 首页传的 gridWidth 本就是视口宽 - 2*gutter，换算结果
        // 与原来逐像素一致，布局不变。
        SliverLayoutBuilder(
          builder: (context, constraints) {
            final cardWidth =
                (constraints.crossAxisExtent -
                    homeGutter * 2 -
                    (columns - 1) * homeGridGap) /
                columns;
            return SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: homeGutter),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: homeGridGap,
                  mainAxisSpacing: 20,
                  mainAxisExtent: homeCardExtent(context, cardWidth, scaler),
                ),
                delegate: SliverChildBuilderDelegate((context, index) {
                  final item = _items[index];
                  return HomeMediaCard(
                    item: coreReadingRecommendItem(
                      item,
                      widget.siteId,
                      widget.zone.contentType,
                    ),
                    coverWidth: cardWidth,
                    // 核心阅读站传 readingCore：hongguo 听书与视频
                    // 站撞 id，不传会拿视频客户端打听书详情必失败
                    // （2026-12-15 全区检查，搜索路早已传、网格漏）。
                    onTap: () {
                      // 空 id 条目点开详情必失败且看着像没反应：
                      // 明示换一本，不静默。
                      if (item.id.isEmpty) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('这本书条目不完整，换一本试试')),
                        );
                        return;
                      }
                      if (item.isFolder) {
                        _drillInto(item);
                        return;
                      }
                      openDramaSiteItem(
                        context,
                        widget.siteId,
                        item,
                        readingCore: coreReadingSiteIds.contains(widget.siteId),
                        // 本区形态最强：小说区/漫画区/听书区条目
                        // 一律进对应阅读详情目录，混合源（如 8k）
                        // 不进视频详情播放器。
                        preferReadingKind: widget.zone.coreKindKey,
                        categoryName: widget.zone.label,
                      );
                    },
                  );
                }, childCount: _items.length),
              ),
            );
          },
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Center(
              child: _loadingMore
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : _loadMoreFailed
                  ? TextButton(
                      onPressed: _loadMore,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '加载失败，点我重试',
                            style: TextStyle(color: moyiBodyOnDark),
                          ),
                          if (_loadMoreError != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                _loadMoreError!,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: moyiMutedOnDark,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                        ],
                      ),
                    )
                  : _hasMore
                  ? TextButton(
                      onPressed: _loadMore,
                      child: Text(
                        '加载更多',
                        style: TextStyle(color: moyiBodyOnDark),
                      ),
                    )
                  : Text(
                      _searchOnly ? '点开书籍即可阅读、听读' : '没有更多了',
                      style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
                    ),
            ),
          ),
        ),
        // 触底自动翻页哨兵（2026-12-18 听书不能翻页）：此前
        // 阅读网格只有底部一颗小「加载更多」按钮，滑到底不
        // 自动取下一页，与点播/短剧网格口径不一致，看着就是
        // 不能翻页。滑近底部自动取，按钮保留给短列表。
        SliverToBoxAdapter(
          child: _ReadingAutoLoadSentinel(
            enabled: _hasMore && !_loadingMore && !_loadMoreFailed,
            onNearBottom: _loadMore,
          ),
        ),
      ],
    );
  }
}

/// 触底哨兵：监听所在滚动位置，离底部不足 400 时回调取下一
/// 页；连锁上限防短页/重复页无限自动取。内容不满一屏不触发，
/// 短列表仍由「加载更多」按钮翻页（同点播网格哨兵口径）。
class _ReadingAutoLoadSentinel extends StatefulWidget {
  const _ReadingAutoLoadSentinel({
    required this.enabled,
    required this.onNearBottom,
  });

  final bool enabled;
  final VoidCallback onNearBottom;

  @override
  State<_ReadingAutoLoadSentinel> createState() =>
      _ReadingAutoLoadSentinelState();
}

class _ReadingAutoLoadSentinelState extends State<_ReadingAutoLoadSentinel> {
  static const _nearBottomThreshold = 400.0;
  static const _maxChainedLoads = 5;

  ScrollPosition? _position;
  var _chained = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.of(context).position;
    if (position != _position) {
      _position?.removeListener(_check);
      _position = position;
      _position?.addListener(_check);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void didUpdateWidget(_ReadingAutoLoadSentinel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.enabled && widget.enabled) _chained = 0;
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    _position?.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (!widget.enabled || !mounted) return;
    final position = _position;
    if (position == null || !position.hasContentDimensions) return;
    if (position.maxScrollExtent <= 0) return;
    if (position.extentAfter >= _nearBottomThreshold) {
      _chained = 0;
      return;
    }
    if (_chained >= _maxChainedLoads) return;
    _chained++;
    widget.onNearBottom();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
