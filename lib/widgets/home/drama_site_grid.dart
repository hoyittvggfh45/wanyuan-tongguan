import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../../actress/actress_avatar.dart' show ActressAvatarImage;
import '../../hiker/haikuo_site_client.dart';
import '../../models/media_item.dart';
import '../../services/backend_transport.dart';
import '../../services/content_filter.dart';
import '../../services/drama_site_content.dart';
import '../../services/drama_site_play.dart';
import '../../services/drama_sites.dart';
import '../../services/hope_plugin.dart' show HopeContentClient;
import 'secondary_filter_bar.dart';
import '../../services/local_media_proxy.dart';
import '../../services/poster_cache.dart';
import '../../services/shell_proxy_url.dart';
import '../../services/m3u_export.dart';
import '../../services/mixed_layout.dart';
import '../../services/m3u_export_db.dart';
import '../../services/midnight_gate.dart';
import '../../services/section_refresh_gate.dart';
import '../../services/site_library.dart';
import '../../services/site_health_tracking_client.dart';
import '../../services/xbpq_content.dart';
import '../../services/source_registry.dart';
import '../film_strip/film_strip_preview.dart' show FilmStripSource;
import '../series_detail/moyi_detail_theme.dart';
import 'home_feed_states.dart';
import 'home_media_card.dart';
import 'home_shelf.dart';

/// 外站短剧列表：只在选了有取数客户端的站时出现，替掉原站首页流。
/// 卡片点开走原始详情页与播放页，翻页用底部按钮，不走原站分页。
class DramaSiteGrid extends StatefulWidget {
  const DramaSiteGrid({
    super.key,
    required this.siteId,
    required this.categoryId,
    required this.gridWidth,
    this.client,
    this.showFilterBar = true,
    this.showCategoryRow = true,
    this.showSubCategoryRow = true,
    this.autoSaveToDb = false,
    this.browseCategory,
    this.dbSink,
    this.columns = 3,
    this.mixedLayout = false,
    this.ruleColType = '',
    this.sectionCacheScope,
  });

  final String siteId;
  final String categoryId;
  final double gridWidth;

  /// 网格列数：默认 3 列（短剧区、浏览页沿用）；影视页两网格传 4 列。
  final int columns;

  /// 按条目级 col_type 混排（banner 通栏 / n 列网格 / 单列横条 /
  /// 纯文字行各画各的）。规则自带 UI 的浏览页打开；其余页面关着，
  /// 行为与以前完全一致。
  final bool mixedLayout;

  /// 规则级 col_type：条目自己没声明版式时用它分段。
  final String ruleColType;

  /// 六板块 24 小时节流的区名（2026-12-14 用户令）：给了才启用
  /// 按站缓存——本区每个站第一次切过去真加载，24 小时内再切回
  /// 来直接出该站（该分类）落盘缓存不重新拉，满 24 小时才真
  /// 刷新重新计时，各站计时互不影响；手动重试 / 刷新真拉并
  /// 重新计时。浏览页（site_browse）不给，保持每次真加载。
  final String? sectionCacheScope;

  /// 测试注入的客户端；为空时走登记表取客户端。
  final DramaSiteContentClient? client;

  /// 卡片上方筛选行开关：影视页午夜区按原始版不放这一排，
  /// 分类走右上角分类按钮；其余页默认开。
  final bool showFilterBar;

  /// 筛选区一级分类行开关（2026-12-27 用户截图补丁90点播
  /// 疯狂的鸡巴：一级分类重复了，顶部已有分类行筛选区又摆
  /// 一行）：父页顶部已有一级分类行（首页点播影视分类条/
  /// 短剧分类条）时传 false，筛选区只留二级/标签/排序/字母，
  /// 不再重复摆一级；父页没顶行（影视页站网格）保持默认摆。
  final bool showCategoryRow;

  /// 筛选区二级分类行开关：浏览页顶部下钻条已摆每级子行时
  /// 传 false，免得二级也重复；其余页默认摆。
  final bool showSubCategoryRow;

  /// 浏览自动爬取开关：只在浏览页打开，首页/影视/午夜网格默认不开。
  /// 开启时每页取到的视频列表存进本地库（只插新条，见
  /// saveBrowsedCatalogToDb）；dbSink 为空时不存。
  final bool autoSaveToDb;

  /// 当前分类对象（名、路径、父级），存库时用；为空时以 categoryId
  /// 充当分类名。
  final DramaSiteCategory? browseCategory;

  /// 存库目标；为空时不存，避免测试与未传库的页面触到真实 Hive。
  final M3uExportDbSink? dbSink;

  @override
  State<DramaSiteGrid> createState() => _DramaSiteGridState();
}

class _DramaSiteGridState extends State<DramaSiteGrid> {
  DramaSiteContentClient? _client;
  List<DramaSiteItem> _items = [];

  /// 已展示视频的 id：翻页追加时按 id 去重，同一条视频不重复出卡。
  /// 切站点/切分类时 [_loadFirst] 重置。
  final Set<String> _seenIds = <String>{};
  int _page = 1;
  bool _hasMore = false;
  bool _loading = false;
  bool _loadingMore = false;

  /// 后台静默刷新中（已有旧内容上屏时）：只在顶部挂一条小提示，
  /// 不整页转圈。刷新失败 [_refreshError] 明示，旧内容保留。
  bool _refreshing = false;
  String? _refreshError;

  /// 进程内网格快照：网格 State 被切站/切分类/页栈重排销毁后
  /// 重建时，initState 同步种子旧内容第一帧即出，不等落盘读、
  /// 不等取客户端（2026-12-18 点播每次打开重新加载定根）。
  /// 键同落盘缓存键（区+站+分类+筛选）；无区名不记。
  static final Map<String, SectionGridSnapshot> _memoryCache = {};

  /// 本次加载下一页是不是失败了：失败时哨兵停住不再自动重试，
  /// 底部改摆「加载失败，点我重试」，点后才继续。
  bool _loadMoreFailed = false;
  String? _error;

  /// 本次加载失败是不是超时：超时与回空/解析失败是两回事，超时
  /// 显示「加载超时，请重试」，回空显示「暂无内容」。
  bool _errorIsTimeout = false;
  bool _gateBlocked = false;
  List<XbpqFilterGroup> _filterGroups = [];
  Map<String, String> _filters = {};

  /// 二级分类与标签筛选统一条（2026-12-27 用户截图令照图
  /// 更新、所有视频区统一）：站分类行（一级）+ 子分类行
  /// （二级）+ 站方筛选组（标签）+ 排序 + 标题/番号字母。
  /// [_pickedCategoryId] 是条上点选的分类，空 = 用调用方给
  /// 的 categoryId；排序/字母是壳侧维度，对已加载条目筛排，
  /// 字母命中太少时自动续拉下一页补齐（见 _maybeFillLetter）。
  List<DramaSiteCategory> _siteCategories = [];
  String? _pickedCategoryId;
  String _sort = '';
  String _letter = '';
  int _letterFillPages = 0;

  /// folder 页内下钻（2026-12-20 用户令）：演员大全点头像不跳
  /// 新页面，本页内切换成她的作品列表，带返回上一级/面包屑。
  /// [_ancestors] 存每一级快照（条目/页码/筛选），返回直接还原
  /// 不重新拉；[_drillId] 为空表示在分类根层。
  final List<_DrillFrame> _ancestors = [];
  String? _drillId;
  String _drillTitle = '';

  String get _effectiveCategoryId =>
      _drillId ?? _pickedCategoryId ?? widget.categoryId;
  bool get _drilled => _drillId != null;

  Future<void> _onItemTap(DramaSiteItem item) async {
    // 通用 folder（女优/分类目录卡）页内下钻；网盘文件夹条目
    // kind 为空不进这里，照旧走 openDramaSiteItem 的 rooted 页。
    if (item.isFolder) {
      _drillInto(item);
      return;
    }
    // 混合源小说/漫画分类名还没解析回来就点卡，分类信号是
    // 数字 id 判不出阅读形态会落视频播放器：先等分类名。
    if (widget.browseCategory == null && _resolvedCategoryName == null) {
      await _ensureCategoryName();
      if (!mounted) return;
    }
    openDramaSiteItem(
      context,
      widget.siteId,
      item,
      categoryName: _categoryName,
    );
  }

  void _drillInto(DramaSiteItem item) {
    setState(() {
      _ancestors.add(
        _DrillFrame(
          drillId: _drillId,
          title: _drilled ? _drillTitle : _categoryName,
          items: _items,
          page: _page,
          hasMore: _hasMore,
          seenIds: Set.of(_seenIds),
          filters: _filters,
          filterGroups: _filterGroups,
        ),
      );
      _drillId = item.drillId;
      _drillTitle = item.title;
      _items = [];
      _seenIds.clear();
      _page = 1;
      _hasMore = false;
      _error = null;
      _refreshError = null;
      _filters = {};
      _filterGroups = [];
      _prefetchedPage = null;
      _prefetchedForPage = 0;
    });
    _loadFirst();
  }

  /// 回到第 [index] 级祖先（面包屑点按/返回上一级共用）：
  /// 还原该级快照，其上层级丢弃，不重新拉网络。
  void _drillBackTo(int index) {
    if (index < 0 || index >= _ancestors.length) return;
    final frame = _ancestors[index];
    setState(() {
      _ancestors.removeRange(index, _ancestors.length);
      _drillId = frame.drillId;
      _drillTitle = frame.drillId == null ? '' : frame.title;
      _items = frame.items;
      _seenIds
        ..clear()
        ..addAll(frame.seenIds);
      _page = frame.page;
      _hasMore = frame.hasMore;
      _filters = frame.filters;
      _filterGroups = frame.filterGroups;
      _loading = false;
      _error = null;
      _refreshError = null;
      _prefetchedPage = null;
      _prefetchedForPage = 0;
    });
    // 作废在途请求，晚回来的下钻层结果不许覆盖还原的列表。
    _loadGen++;
  }

  /// 下钻面包屑：返回上一级钮 + 路径（分类名 › … › 当前），
  /// 祖先可点回跳。系统返回键同样先退一级不退页（PopScope）。
  Widget _breadcrumbBar() {
    final labels = [for (final f in _ancestors) f.title, _drillTitle];
    return Padding(
      key: const ValueKey('drill-breadcrumb'),
      padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 8),
      child: Row(
        children: [
          PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) _drillBackTo(_ancestors.length - 1);
            },
            child: const SizedBox.shrink(),
          ),
          TextButton.icon(
            key: const ValueKey('drill-back'),
            onPressed: () => _drillBackTo(_ancestors.length - 1),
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
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < labels.length; i++) ...[
                    if (i > 0)
                      Text(
                        ' › ',
                        style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                      ),
                    GestureDetector(
                      key: ValueKey('drill-crumb-$i'),
                      onTap: i < _ancestors.length
                          ? () => _drillBackTo(i)
                          : null,
                      child: Text(
                        labels[i],
                        style: TextStyle(
                          fontSize: 12,
                          color: i == labels.length - 1
                              ? Colors.white
                              : moyiMutedOnDark,
                          fontWeight: i == labels.length - 1
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 本网格卡片的 kind：短剧站 'video'（下标「短剧」），影视站
  /// 'film'（下标「影视」）。站名先问登记表（jar/py 内置站），再问
  /// 短剧站表；两边都没有时按影视站算，不拿首站名字冒充。
  /// 当前分类名（混合站分流信号）：分类是漫画/小说/听书时条目
  /// 按阅读形态打开，同站视频分类照常。调用方没传 browseCategory
  /// 时（影视/点播/短剧网格）自己按分类 id 查名——此前只回
  /// categoryId（数字 id），小说·/漫画·分类条目判不出阅读形态，
  /// 点进影视详情播放器报壳解析（2026-12-20 8k影视截图）。
  String? _resolvedCategoryName;
  static final Map<String, List<DramaSiteCategory>> _categoryCache = {};

  String get _categoryName =>
      widget.browseCategory?.name ?? _resolvedCategoryName ?? widget.categoryId;

  Future<void> _ensureCategoryName() async {
    if (widget.browseCategory != null ||
        widget.categoryId.isEmpty ||
        widget.categoryId == 'all') {
      return;
    }
    // 登记表已提取分类先查，不联网。
    final entry = SourceRegistry.instance.customById(widget.siteId);
    final raw = entry?.extra['extractedCategories'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map && '${item['id'] ?? ''}' == widget.categoryId) {
          final name = '${item['name'] ?? ''}'.trim();
          if (name.isNotEmpty) {
            _resolvedCategoryName = name;
            return;
          }
        }
      }
    }
    try {
      var categories = _categoryCache[widget.siteId];
      if (categories == null) {
        final client =
            widget.client ??
            await SourceRegistry.instance.clientFor(widget.siteId);
        if (client == null) return;
        categories = await client.categories().timeout(
          const Duration(seconds: 20),
        );
        _categoryCache[widget.siteId] = categories;
      }
      for (final category in categories) {
        if (category.id == widget.categoryId) {
          if (mounted && _resolvedCategoryName != category.name) {
            setState(() => _resolvedCategoryName = category.name);
          } else {
            _resolvedCategoryName = category.name;
          }
          return;
        }
      }
    } catch (_) {
      // 查不到名保持 categoryId 兜底，不挡列表。
    }
  }

  /// 过滤结果缓存：build 每帧都可能跑（滚动中父级重建/翻页），
  /// 旧实现每次对全部已加载条目（翻几页后几百条）逐条跑过滤
  /// 判定（正则/归一）。条目表/配置/已看集任一换新才重算。
  List<DramaSiteItem>? _visibleCache;
  String _visibleCacheSortLetter = '';
  List<DramaSiteItem>? _visibleCacheItems;
  ContentFilterConfig? _visibleCacheConfig;
  Set<String>? _visibleCacheWatched;

  List<DramaSiteItem> _visibleItems() {
    final prefs = ContentFilterPreferences.instance;
    final config = prefs.config.value;
    final watched = prefs.watchedIds;
    final cached = _visibleCache;
    if (cached != null &&
        _visibleCacheSortLetter == '$_sort|$_letter' &&
        identical(_visibleCacheItems, _items) &&
        identical(_visibleCacheConfig, config) &&
        identical(_visibleCacheWatched, watched)) {
      return cached;
    }
    var visible = ContentFilter.visibleSiteItems(
      config,
      _items,
      watchedIds: watched,
    );
    if (_letter.isNotEmpty) {
      visible = [
        for (final item in visible)
          if (secondaryLetterMatches(title: item.title, letter: _letter)) item,
      ];
    }
    visible = secondarySorted(
      visible,
      _sort,
      titleOf: (item) => item.title,
      remarkOf: (item) => item.remark,
    );
    _visibleCache = visible;
    _visibleCacheSortLetter = '$_sort|$_letter';
    _visibleCacheItems = _items;
    _visibleCacheConfig = config;
    _visibleCacheWatched = watched;
    return visible;
  }

  String get _cardKind {
    final id = widget.siteId;
    final name =
        SourceRegistry.instance.customById(id)?.name ??
        dramaSiteNameOrNull(id) ??
        '';
    return videoCardKindForSite(id, name);
  }

  void _onGateChanged() {
    if (!mounted) return;
    _loadFirst();
  }

  /// 浏览自动存库：fire-and-forget，不等结果、不挡界面，
  /// 写库失败由 helper 内部静默。
  void _autoSave(List<DramaSiteItem> items) {
    final dbSink = widget.dbSink;
    if (!widget.autoSaveToDb || dbSink == null || items.isEmpty) return;
    final category =
        widget.browseCategory ??
        DramaSiteCategory(widget.categoryId, widget.categoryId);
    // 站名查不到回空，不拿首站名冒充（2026-12-18 复查：首站
    // 是成人站时，未知站会被误判午夜区整页挡住）。
    final siteName =
        SourceRegistry.instance.customById(widget.siteId)?.name ??
        dramaSiteNameOrNull(widget.siteId) ??
        '';
    unawaited(
      saveBrowsedCatalogToDb(
        siteId: widget.siteId,
        siteName: siteName,
        category: category,
        items: items,
        dbSink: dbSink,
      ),
    );
  }

  Future<DramaSiteCatalogPage> _catalog(
    DramaSiteContentClient client,
    String categoryId,
    int page,
  ) {
    final xbpq = _xbpqOf(client);
    if (xbpq != null && _filters.isNotEmpty) {
      return xbpq.catalogFiltered(categoryId, page, _filters);
    }
    // 海阔规则站（三期）：筛选与二级分类的选择同样回灌规则
    // 请求，与 XBPQ 站共用这套筛选行。
    final haikuo = _haikuoOf(client);
    if (haikuo != null && _filters.isNotEmpty) {
      return haikuo.catalogFiltered(categoryId, page, _filters);
    }
    final hope = _hopeOf(client);
    if (hope != null && _filters.isNotEmpty) {
      return hope.catalogFiltered(categoryId, page, _filters);
    }
    return _catalogWithAllFallback(client, categoryId, page);
  }

  /// 首屏空回包阶梯兜底：伪分类 'all' 空换真实分类
  /// （2026-12-18 短剧复查）；真实父分类空换子分类/all
  /// （2026-12-23 点播暂无内容）。全空才如实回空/抛错。
  Future<DramaSiteCatalogPage> _catalogWithAllFallback(
    DramaSiteContentClient client,
    String categoryId,
    int page,
  ) async {
    if (page != 1) return client.catalog(categoryId, page);
    _fallbackCategoryId = null;
    DramaSiteCatalogPage? first;
    Object? firstError;
    try {
      first = await client.catalog(categoryId, page);
      if (first.items.isNotEmpty) return first;
    } catch (e) {
      firstError = e;
    }
    // 阶梯候选：all 空换真实分类；真实分类（父分类）空先换
    // 子分类、再换 all 首页（2026-12-23 点播截图：黄色仓库
    // jar 站首分类父分类回空、胶卷带走 all 有货、网格暂无
    // 内容）。至多试 4 个防慢站超时叠加。
    var candidates = <String>[
      if (categoryId != 'all' && categoryId.isNotEmpty) 'all',
    ];
    try {
      final categories = await client.categories();
      if (categoryId == 'all' || categoryId.isEmpty) {
        candidates = [
          for (final c in categories)
            if (c.id.isNotEmpty && c.id != 'all' && c.id != 'author') c.id,
        ];
      } else {
        candidates = [
          for (final c in categories)
            if (c.parentId == categoryId && c.id.isNotEmpty) c.id,
          'all',
        ];
      }
    } catch (_) {
      // 分类表取不到仍试 all 首页候选。
    }
    for (final candidate in candidates.take(4)) {
      if (candidate == categoryId) continue;
      try {
        final retry = await client.catalog(candidate, page);
        if (retry.items.isNotEmpty) {
          _fallbackCategoryId = candidate;
          return retry;
        }
      } catch (_) {
        // 单个候选失败继续下一候选。
      }
    }
    if (first != null) return first;
    throw firstError ?? StateError('该站源当前不可用');
  }

  /// XBPQ 扩展 API 要真客户端：健康记录包装层（clientFor 出口）
  /// 先拆包再判类型，其余调用走包装层原样。
  XbpqContentClient? _xbpqOf(DramaSiteContentClient client) {
    final raw = unwrapSiteClient(client);
    return raw is XbpqContentClient ? raw : null;
  }

  HaikuoSiteContentClient? _haikuoOf(DramaSiteContentClient client) {
    final raw = unwrapSiteClient(client);
    return raw is HaikuoSiteContentClient ? raw : null;
  }

  HopeContentClient? _hopeOf(DramaSiteContentClient client) {
    final raw = unwrapSiteClient(client);
    return raw is HopeContentClient ? raw : null;
  }

  /// 站分类表（分类行/二级分类行数据源）：走进程内分类缓存，
  /// 取不到不摆分类行、其余筛选行照常。
  Future<void> _loadSiteCategories(DramaSiteContentClient client) async {
    var categories = _categoryCache[widget.siteId];
    if (categories == null) {
      try {
        categories = await client.categories().timeout(
          const Duration(seconds: 20),
        );
        _categoryCache[widget.siteId] = categories;
      } catch (_) {
        return;
      }
    }
    if (mounted && _siteCategories != categories) {
      setState(() => _siteCategories = categories!);
    }
  }

  void _pickCategory(String id) {
    if (id == _effectiveCategoryId) return;
    setState(() {
      _pickedCategoryId = id;
      _filters = {};
      _filterGroups = [];
      _items = [];
      _seenIds.clear();
      _page = 1;
      _hasMore = false;
      _error = null;
      _letterFillPages = 0;
      _resolvedCategoryName = null;
    });
    unawaited(_ensureCategoryName());
    _loadFirst();
  }

  /// 字母筛选命中太少自动续拉：已加载里命中不足一屏且还有
  /// 下一页时连拉至多 8 页补齐，拉完仍少就如实摆命中数。
  void _maybeFillLetter() {
    if (_letter.isEmpty || _loading || _loadingMore || !_hasMore) return;
    if (_letterFillPages >= 8) return;
    if (_visibleItems().length >= 12) return;
    _letterFillPages++;
    unawaited(_loadMore().then((_) => _maybeFillLetter()));
  }

  Widget _filterBar() {
    // 照截图四行：分类（一级，父页顶部已有分类行时不重复摆）/
    // 二级分类/标签（站方筛选组）/
    // 排序/标题·番号。分类行只摆顶级分类，当前分类有子分类
    // 时多一行二级分类；站方没给筛选组的站没有标签行，不编
    // 假标签。排序/字母恒摆（壳侧统一维度）。
    final tops = [
      for (final c in _siteCategories)
        if (c.parentId.isEmpty && c.id.isNotEmpty) c,
    ];
    final current = _effectiveCategoryId;
    final parentId = _siteCategories
        .where((c) => c.id == current)
        .map((c) => c.parentId)
        .firstOrNull;
    final subParent = (parentId != null && parentId.isNotEmpty)
        ? parentId
        : current;
    final subs = [
      for (final c in _siteCategories)
        if (c.parentId == subParent && c.id.isNotEmpty) c,
    ];
    return SecondaryFilterBar(
      padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 8),
      groups: [
        if (widget.showCategoryRow && tops.length > 1)
          SecondaryFilterGroup(
            label: '分类',
            options: [for (final c in tops) (value: c.id, name: c.name)],
            selected: (parentId != null && parentId.isNotEmpty)
                ? parentId
                : current,
            onPick: _pickCategory,
          ),
        if (widget.showSubCategoryRow && subs.isNotEmpty)
          SecondaryFilterGroup(
            label: '二级分类',
            options: [
              (value: subParent, name: '全部'),
              for (final c in subs) (value: c.id, name: c.name),
            ],
            selected: current,
            onPick: _pickCategory,
          ),
        for (final group in _filterGroups)
          SecondaryFilterGroup(
            label: group.key,
            options: [
              for (final o in group.options) (value: o.value, name: o.name),
            ],
            selected: _filters[group.key] ?? '',
            onPick: (value) {
              setState(() {
                _filters = {..._filters, group.key: value};
                _letterFillPages = 0;
              });
              _loadFirst(keepItems: true);
            },
            avatarFor: isActressCategoryName(group.key)
                ? (value, name) => name == '全部'
                      ? null
                      : ClipOval(
                          child: SizedBox(
                            width: 22,
                            height: 22,
                            child: ActressAvatarImage(
                              name: name,
                              candidates: [
                                for (final o in group.options)
                                  if (o.value == value && o.cover.isNotEmpty)
                                    o.cover,
                              ],
                              placeholder: ColoredBox(
                                color: const Color(0xFF1E2030),
                                child: Center(
                                  child: Text(
                                    name.characters.first,
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 11,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        )
                : null,
          ),
        SecondaryFilterGroup(
          label: '排序',
          options: secondarySortOptions,
          selected: _sort,
          onPick: (value) => setState(() => _sort = value),
        ),
        SecondaryFilterGroup(
          label: '标题/番号',
          options: secondaryLetterOptions,
          selected: _letter,
          onPick: (value) {
            setState(() {
              _letter = value;
              _letterFillPages = 0;
            });
            _maybeFillLetter();
          },
        ),
      ],
    );
  }

  /// 下一页预加载：首页加载完就后台取下一页，点「加载更多」时
  /// 直接拼上，不再等一次接口；预取失败不报错，下次点按钮再取。
  DramaSiteCatalogPage? _prefetchedPage;
  int _prefetchedForPage = 0;

  /// 首屏阶梯兜底实际命中的分类（父分类空→子分类/all）：
  /// 翻页/预取跟它走，不再回原空分类取第 2 页空转。
  String? _fallbackCategoryId;

  void _prefetchNext(int nextPage) {
    final client = _client;
    if (client == null || !_hasMore || _prefetchedForPage == nextPage) return;
    _prefetchedForPage = nextPage;
    _catalog(client, _fallbackCategoryId ?? _effectiveCategoryId, nextPage)
        .then((page) {
          if (mounted && _page + 1 == nextPage) {
            _prefetchedPage = page;
          }
        })
        .catchError((_) {});
  }

  /// 同步种子进程内快照：命中即旧内容第一帧上屏。18 门禁未开
  /// 且站名成人时不种子（门禁判定在 _loadFirst 再复核一遍）。
  void _seedFromMemory() {
    final key = _sectionCacheKey;
    if (key == null) return;
    final snapshot = _memoryCache[key];
    if (snapshot == null || snapshot.items.isEmpty) return;
    final siteName =
        SourceRegistry.instance.customById(widget.siteId)?.name ??
        dramaSiteNameOrNull(widget.siteId) ??
        '';
    if (!MidnightGate.activated.value && MidnightGate.isAdultName(siteName)) {
      return;
    }
    _items = snapshot.items;
    _seenIds
      ..clear()
      ..addAll(snapshot.items.map((item) => item.id));
    _page = 1;
    _hasMore = snapshot.hasMore;
    _loading = false;
  }

  @override
  void initState() {
    super.initState();
    MidnightGate.activated.addListener(_onGateChanged);
    ContentFilterPreferences.instance.config.addListener(_onFilterChanged);
    unawaited(ContentFilterPreferences.instance.load());
    _seedFromMemory();
    unawaited(_ensureCategoryName());
    _loadFirst();
  }

  @override
  void dispose() {
    MidnightGate.activated.removeListener(_onGateChanged);
    ContentFilterPreferences.instance.config.removeListener(_onFilterChanged);
    super.dispose();
  }

  void _onFilterChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(DramaSiteGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.siteId != widget.siteId ||
        oldWidget.categoryId != widget.categoryId) {
      _client = null;
      _prefetchedPage = null;
      _prefetchedForPage = 0;
      _filterGroups = [];
      _filters = {};
      _siteCategories = [];
      _pickedCategoryId = null;
      _sort = '';
      _letter = '';
      _items = [];
      _ancestors.clear();
      _drillId = null;
      _drillTitle = '';
      _resolvedCategoryName = null;
      _seedFromMemory();
      unawaited(_ensureCategoryName());
      _loadFirst();
    }
  }

  /// 是不是超时错：ApiClient 的 [BackendRequestAborted]（timedOut）
  /// 与 widget 层 `.timeout()` 的 [TimeoutException] 都算；取消
  /// （timedOut 为 false）不算。
  static bool _isTimeoutError(Object error) =>
      error is TimeoutException ||
      (error is BackendRequestAborted && error.timedOut);

  /// 加载失败文案：超时只留一句「加载超时，请重试」，不把
  /// `TimeoutException after 0:00:45…` 这类英文原文贴出来；
  /// 证书过期（站方证书到期）不把原始握手报错整段贴出来，只留
  /// 一句人话，标出这是坏站问题、不是应用问题；StateError 只贴
  /// 自带 message（「Bad state:」是异常外壳、不是文案）；其余
  /// 错误仍如实显示原文。
  static String _friendlyLoadError(Object error) {
    if (_isTimeoutError(error)) return '加载超时，请重试';
    final text = error.toString();
    if (text.contains('CERTIFICATE_VERIFY_FAILED') ||
        text.contains('certificate has expired')) {
      return '该站证书已过期（站方证书到期，需站方续期），换个站看看。';
    }
    if (error is StateError) return error.message;
    // 设备池注册失败的原始错误带完整注册链接（cdid/openudid），绝不
    // 上屏（2026-12-17 用户截图整段 URL 显示在短剧首页）。
    if (text.contains('get device:') ||
        text.contains('device_register') ||
        text.contains('re-register empty-key')) {
      return '设备注册失败，请检查网络、VPN 或私人 DNS 后重试';
    }
    if (text.contains('http://') || text.contains('https://')) {
      return '加载失败，请稍后重试';
    }
    return text;
  }

  /// 加载代次：切分类/切站后旧请求晚回来不许覆盖新分类列表
  /// （海阔规则取数慢时旧分类结果回填，看着像每分类都一样）。
  int _loadGen = 0;

  /// 本网格的 24 小时缓存键：区 + 站 + 分类 + 筛选，换站 / 换
  /// 分类 / 换筛选各记各的。没给区名（浏览页）返回 null 不节流。
  String? get _sectionCacheKey {
    final scope = widget.sectionCacheScope;
    // 下钻层不进 24 小时分类缓存：键只认分类根层，女优作品
    // 列表写进去会污染分类首屏。
    if (scope == null || _drilled) return null;
    final filters = _filters.entries
        .where((e) => e.value.isNotEmpty)
        .map((e) => '${e.key}=${e.value}')
        .join('&');
    return SectionRefreshGate.gridKey(
      scope: scope,
      siteId: widget.siteId,
      categoryId: _effectiveCategoryId,
      extra: filters,
    );
  }

  Future<void> _loadFirst({bool keepItems = false, bool manual = false}) async {
    final gen = ++_loadGen;
    // 缓存优先（2026-12-18 点播每次打开重新加载定根）：旧实现
    // 先等 18 开关读盘 + 取客户端（冷启可等 120 秒）才读 24
    // 小时缓存，期间整页转圈；过期缓存又整份丢掉真拉网络。
    // 现顺序：先读落盘缓存（任意年龄）立即上屏，24 小时内
    // 新鲜就不再拉网络只后台备客户端供翻页；过期 / 手动刷新
    // 后台静默真拉，成功替换、失败保留旧内容明示。无缓存
    // （首次）才整页加载态。
    final cacheKey = _sectionCacheKey;
    SectionGridSnapshot? cached;
    if (cacheKey != null && _items.isEmpty) {
      cached = await SectionRefreshGate.instance.staleGrid(cacheKey);
      if (!mounted || gen != _loadGen) return;
      if (cached != null && cached.items.isNotEmpty) {
        _memoryCache[cacheKey] = cached;
        setState(() {
          _items = cached!.items;
          _seenIds
            ..clear()
            ..addAll(cached.items.map((item) => item.id));
          _page = 1;
          _hasMore = cached.hasMore;
          _loading = false;
          _error = null;
        });
      }
    } else if (cacheKey != null) {
      cached = _memoryCache[cacheKey];
    }
    final cacheFresh =
        cached != null &&
        SectionRefreshGate.withinInterval(cached.savedAt, DateTime.now());
    if (_items.isEmpty && !keepItems) {
      setState(() => _loading = true);
    }
    await MidnightGate.ensureLoaded();
    if (!mounted || gen != _loadGen) return;
    // 站名查不到回空，不拿首站名冒充（2026-12-18 复查：首站
    // 是成人站时，未知站会被误判午夜区整页挡住）。
    final siteName =
        SourceRegistry.instance.customById(widget.siteId)?.name ??
        dramaSiteNameOrNull(widget.siteId) ??
        '';
    if (!MidnightGate.activated.value && MidnightGate.isAdultName(siteName)) {
      setState(() {
        _loading = false;
        _refreshing = false;
        _error = null;
        _items = [];
        _gateBlocked = true;
      });
      return;
    }
    final client =
        widget.client ?? await SourceRegistry.instance.clientFor(widget.siteId);
    if (!mounted || gen != _loadGen) return;
    _client = client;
    if (client == null) {
      // 有旧内容时客户端取不到不清空：保留旧内容明示刷新失败。
      if (_items.isNotEmpty) {
        setState(() {
          _loading = false;
          _refreshing = false;
          _refreshError = '刷新失败，显示的是上次内容';
        });
        return;
      }
      // 客户端为空多半是站点库没装上/登记行缺失（app 侧），
      // 把装载失败原因带上屏，别只剩一句「不可用」分不清
      // 是站的问题还是软件的问题。
      String? hint;
      try {
        hint = await SiteLibraryService.instance.bundledLoadFailureHintZh();
      } catch (_) {}
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _error = hint ?? '该站源当前不可用';
        _errorIsTimeout = false;
      });
      return;
    }
    final hope = _hopeOf(client);
    final hopeGroups = hope == null
        ? const <XbpqFilterGroup>[]
        : await hope
              .filterGroupsAsync(_effectiveCategoryId)
              .catchError((_) => const <XbpqFilterGroup>[]);
    if (!mounted || gen != _loadGen) return;
    unawaited(_loadSiteCategories(client));
    setState(() {
      _gateBlocked = false;
      _loadMoreFailed = false;
      _prefetchedPage = null;
      _prefetchedForPage = 0;
      _filterGroups =
          _xbpqOf(client)?.filterGroups(_effectiveCategoryId) ??
          _haikuoOf(client)?.filterGroups(_effectiveCategoryId) ??
          hopeGroups;
    });
    // 24 小时内新鲜缓存：不出网络请求（2026-12-14 用户令），
    // 客户端已备好供翻页/筛选；手动刷新不进这里。
    if (!manual && cacheFresh && _items.isNotEmpty) {
      setState(() {
        _loading = false;
        _refreshing = false;
        _refreshError = null;
        _error = null;
      });
      return;
    }
    final hadItems = _items.isNotEmpty;
    setState(() {
      _loading = !hadItems && !keepItems;
      _refreshing = hadItems;
      if (!hadItems) {
        _error = null;
        _errorIsTimeout = false;
      }
    });
    try {
      final page = await _catalog(client, _effectiveCategoryId, 1);
      if (!mounted || gen != _loadGen) return;
      // 后台刷新回空不许把旧内容冲掉（站方瞬时空回包）：
      // 有旧内容且新页空，保留旧内容明示。
      if (page.items.isEmpty && hadItems) {
        setState(() {
          _loading = false;
          _refreshing = false;
          _refreshError = '刷新暂无新内容，显示的是上次内容';
        });
        return;
      }
      setState(() {
        _items = page.items;
        _seenIds
          ..clear()
          ..addAll(page.items.map((item) => item.id));
        _page = 1;
        _hasMore = page.hasMore;
        _loading = false;
        _refreshing = false;
        _refreshError = null;
        _error = null;
      });
      _autoSave(page.items);
      // 真加载成功落盘并（重新）计时：首次 / 满 24 小时 / 手动
      // 刷新都走这里，空回包 saveGrid 内部不存。进程内快照
      // 同步更新，网格重建第一帧即出。
      final saveKey = _sectionCacheKey;
      if (saveKey != null && page.items.isNotEmpty) {
        _memoryCache[saveKey] = SectionGridSnapshot(
          items: page.items,
          hasMore: page.hasMore,
          savedAt: DateTime.now(),
        );
        unawaited(
          SectionRefreshGate.instance.saveGrid(
            saveKey,
            page.items,
            hasMore: page.hasMore,
          ),
        );
      }
      if (page.hasMore) _prefetchNext(2);
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        if (hadItems) {
          // 刷新失败保留旧内容明示，不整页报错。
          _refreshError = '刷新失败，显示的是上次内容';
        } else {
          _error = _friendlyLoadError(e);
          _errorIsTimeout = _isTimeoutError(e);
        }
      });
    }
  }

  Future<void> _loadMore() async {
    final client = _client;
    if (client == null || _loadingMore || !_hasMore) return;
    final prefetched = _prefetchedPage;
    if (prefetched != null && _prefetchedForPage == _page + 1) {
      final fresh = _dedupe(prefetched.items);
      setState(() {
        _items = [..._items, ...fresh];
        _page += 1;
        _hasMore = prefetched.hasMore;
        _loadMoreFailed = false;
        _prefetchedPage = null;
        _prefetchedForPage = 0;
      });
      _autoSave(fresh);
      if (prefetched.hasMore) _prefetchNext(_page + 1);
      return;
    }
    setState(() {
      _loadingMore = true;
      _loadMoreFailed = false;
    });
    final gen = _loadGen;
    final categoryId = _fallbackCategoryId ?? _effectiveCategoryId;
    try {
      final page = await _catalog(client, categoryId, _page + 1);
      if (!mounted ||
          gen != _loadGen ||
          categoryId != (_fallbackCategoryId ?? _effectiveCategoryId)) {
        return;
      }
      final fresh = _dedupe(page.items);
      setState(() {
        _items = [..._items, ...fresh];
        _page += 1;
        _hasMore = page.hasMore;
        _loadingMore = false;
      });
      _autoSave(fresh);
      if (page.hasMore) _prefetchNext(_page + 1);
    } catch (_) {
      if (!mounted) return;
      // 加载下一页失败：不吞掉状态——哨兵靠 [_loadMoreFailed]
      // 停住不再自动重试，底部摆重试按钮，点后才继续；列表本身
      // 不卡死，已加载的卡片照常能点。
      setState(() {
        _loadingMore = false;
        _loadMoreFailed = true;
      });
    }
  }

  /// 追加页去重：只留没展示过的 id，已展示过的同一条不重复出卡。
  List<DramaSiteItem> _dedupe(List<DramaSiteItem> items) {
    return [
      for (final item in items)
        if (_seenIds.add(item.id)) item,
    ];
  }

  /// 加载下一页失败后的手动重试：清失败标记再取同一页。
  Future<void> _retryLoadMore() async {
    if (_loadingMore || !_hasMore) return;
    setState(() => _loadMoreFailed = false);
    await _loadMore();
  }

  /// 后台刷新状态小提示（有旧内容时）：刷新中 / 刷新失败保留
  /// 旧内容，不整页转圈、不整页报错。
  List<Widget> _refreshNoticeSlivers() {
    if (_items.isEmpty) return const [];
    final text = _refreshing ? '正在后台刷新…' : _refreshError;
    if (text == null) return const [];
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 8),
          child: Text(
            text,
            style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
          ),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    // 整页转圈只给首次无缓存：有旧内容时后台刷新不挡屏。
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
    if (_gateBlocked) {
      return SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            children: [
              Text(
                '该站属于午夜区，午夜区未开启时不显示',
                style: TextStyle(color: moyiBodyOnDark),
              ),
            ],
          ),
        ),
      );
    }
    if (_error != null && _items.isEmpty) {
      if (_drilled) {
        return SliverMainAxisGroup(
          slivers: [
            SliverToBoxAdapter(child: _breadcrumbBar()),
            SliverToBoxAdapter(
              child: HomeFeedError(
                headline: '故事还在路上',
                message: _errorIsTimeout ? '加载超时，请重试。' : '暂时无法加载该站点，稍后再试一次。',
                detail: _error!,
                onRetry: () => _loadFirst(manual: true),
              ),
            ),
          ],
        );
      }
      return SliverToBoxAdapter(
        child: HomeFeedError(
          headline: '故事还在路上',
          // 超时单独说「加载超时，请重试」：超时是兜底健壮性问题，
          // 不是站解析失效，别跟回空/解析失败混成一句。
          message: _errorIsTimeout ? '加载超时，请重试。' : '暂时无法加载该站点，稍后再试一次。',
          detail: _error!,
          onRetry: () => _loadFirst(manual: true),
        ),
      );
    }
    if (_items.isEmpty) {
      return SliverMainAxisGroup(
        slivers: [
          if (_drilled) SliverToBoxAdapter(child: _breadcrumbBar()),
          if (widget.showFilterBar) SliverToBoxAdapter(child: _filterBar()),
          SliverToBoxAdapter(
            child: HomeFeedEmpty(
              title: '暂无内容',
              message: '换个分类，或刷新发现新故事',
              actionLabel: '刷新推荐',
              onRefresh: () => _loadFirst(manual: true),
            ),
          ),
        ],
      );
    }
    // 视频卡片列数固定，不跟随书架的响应列数（窄屏/大字号会掉到
    // 两列、宽屏会到四列以上）：默认三列（短剧区），影视页传 4 列。
    final dramaGridColumns = widget.columns;
    final cardWidth =
        (widget.gridWidth - (dramaGridColumns - 1) * homeGridGap) /
        dramaGridColumns;
    final scaler = MediaQuery.textScalerOf(context);
    // 混排:规则把 banner / 网格 / 横条 / 文字行混在一份列表里时,
    // 按 col_type 分段画,别一股脑塞进同一个网格。
    final visibleItems = _visibleItems();
    // kind 每 build 只查一次登记表，不逐卡查。
    final cardKind = _cardKind;
    final mixed =
        widget.mixedLayout &&
        itemsNeedMixedLayout(visibleItems, ruleColType: widget.ruleColType);
    if (mixed) {
      return SliverMainAxisGroup(
        slivers: [
          if (_drilled) SliverToBoxAdapter(child: _breadcrumbBar()),
          if (widget.showFilterBar) SliverToBoxAdapter(child: _filterBar()),
          ..._refreshNoticeSlivers(),
          ..._mixedSlivers(
            buildMixedBlocks(
              visibleItems,
              ruleColType: widget.ruleColType,
              fallbackColumns: dramaGridColumns,
            ),
            cardWidth: cardWidth,
            scaler: scaler,
            cardKind: cardKind,
          ),
          ..._tailSlivers(),
        ],
      );
    }
    // id→下标预建 Map：findChildIndexCallback 逐卡 indexWhere
    // 在翻页数百条后是 O(可见×全表)（2026-12-18 卡顿审计）。
    final indexById = <String, int>{
      for (var i = 0; i < visibleItems.length; i++) visibleItems[i].id: i,
    };
    return SliverMainAxisGroup(
      slivers: [
        if (_drilled) SliverToBoxAdapter(child: _breadcrumbBar()),
        if (widget.showFilterBar) SliverToBoxAdapter(child: _filterBar()),
        ..._refreshNoticeSlivers(),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: homeGutter),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: dramaGridColumns,
              crossAxisSpacing: homeGridGap,
              mainAxisSpacing: 20,
              mainAxisExtent: homeCardExtent(context, cardWidth, scaler),
            ),
            delegate: SliverChildBuilderDelegate(
              (context, index) {
                final item = visibleItems[index];
                return HomeMediaCard(
                  key: ValueKey('site-card-${item.id}'),
                  item: MediaItem(
                    id: item.id,
                    title: item.title,
                    cover: item.cover,
                    author: '',
                    badge: '',
                    ep: item.remark,
                    kind: cardKind,
                    coverHeaders: item.picHeaders,
                    categoryLabel: item.category,
                    actressAvatarName: item.isActressFolderIn(_categoryName)
                        ? item.title
                        : '',
                  ),
                  coverWidth: cardWidth,
                  previewId: 'site:${widget.siteId}:${item.id}',
                  previewResolver: item.isFolder
                      ? null
                      : () async {
                          final source = await resolveSitePreviewSource(
                            widget.siteId,
                            item,
                          );
                          return source == null
                              ? null
                              : FilmStripSource(
                                  source.url,
                                  keyHex: source.keyHex,
                                );
                        },
                  onTap: () => _onItemTap(item),
                );
              },
              childCount: visibleItems.length,
              // 卡片状态（封面重试/预览层）跟条目走：翻页追加/
              // 过滤后下标变了不串卡重载封面、不重启预览。
              findChildIndexCallback: (key) {
                if (key is! ValueKey<String>) return null;
                return indexById[key.value.replaceFirst('site-card-', '')];
              },
            ),
          ),
        ),
        ..._tailSlivers(),
      ],
    );
  }

  /// 列表尾部的翻页状态(加载中 / 失败重试 / 加载更多 / 到底)与
  /// 触底哨兵:网格分支与混排分支共用一套,不各写一份。
  List<Widget> _tailSlivers() {
    return [
      if (_loadingMore)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 8),
                Text('加载中…', style: TextStyle(color: moyiBodyOnDark)),
              ],
            ),
          ),
        )
      else if (_loadMoreFailed)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: OutlinedButton(
              key: const ValueKey('drama_site_grid_retry'),
              onPressed: _retryLoadMore,
              child: const Text('加载失败，点我重试'),
            ),
          ),
        )
      else if (_hasMore)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: OutlinedButton(
              onPressed: _loadMore,
              child: const Text('加载更多'),
            ),
          ),
        )
      else
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 24),
            child: Center(
              child: Text(
                '没有更多了',
                style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
              ),
            ),
          ),
        ),
      // 触底自动加载哨兵：滑到底自动取下一页；加载中/失败/
      // 到底时不触发。内容不满一屏时哨兵不触发，短列表仍由
      // 上面的「加载更多」按钮翻页。
      SliverToBoxAdapter(
        child: _AutoLoadSentinel(
          enabled: _hasMore && !_loadingMore && !_loadMoreFailed,
          onNearBottom: _loadMore,
        ),
      ),
    ];
  }

  /// 混排分段 → slivers。每段自己的版式自己画:
  /// - banner:通栏宽幅,标题压在底部渐变上;
  /// - grid:与老网格同一套卡片与尺寸;
  /// - row:单列横条(左封面右标题/备注);
  /// - text:纯文字行(没有封面也照样出,不画空图框)。
  List<Widget> _mixedSlivers(
    List<MixedBlock> blocks, {
    required double cardWidth,
    required TextScaler scaler,
    required String cardKind,
  }) {
    final slivers = <Widget>[];
    for (final block in blocks) {
      switch (block.kind) {
        case MixedBlockKind.banner:
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 16),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) => Padding(
                    padding: EdgeInsets.only(
                      bottom: index == block.items.length - 1 ? 0 : 12,
                    ),
                    child: _MixedBannerCard(
                      item: block.items[index],
                      onTap: () => _onItemTap(block.items[index]),
                    ),
                  ),
                  childCount: block.items.length,
                ),
              ),
            ),
          );
        case MixedBlockKind.grid:
          final columns = block.columns.clamp(1, 5);
          final blockIndexById = <String, int>{
            for (var i = 0; i < block.items.length; i++) block.items[i].id: i,
          };
          final width =
              (widget.gridWidth - (columns - 1) * homeGridGap) / columns;
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 16),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: homeGridGap,
                  mainAxisSpacing: 20,
                  mainAxisExtent: homeCardExtent(context, width, scaler),
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final item = block.items[index];
                    return HomeMediaCard(
                      key: ValueKey('site-card-${item.id}'),
                      item: MediaItem(
                        id: item.id,
                        title: item.title,
                        cover: item.cover,
                        author: '',
                        badge: '',
                        ep: item.remark,
                        kind: cardKind,
                        coverHeaders: item.picHeaders,
                        categoryLabel: item.category,
                        actressAvatarName: item.isActressFolderIn(_categoryName)
                            ? item.title
                            : '',
                      ),
                      coverWidth: width,
                      previewId: 'site:${widget.siteId}:${item.id}',
                      previewResolver: item.isFolder
                          ? null
                          : () async {
                              final source = await resolveSitePreviewSource(
                                widget.siteId,
                                item,
                              );
                              return source == null
                                  ? null
                                  : FilmStripSource(
                                      source.url,
                                      keyHex: source.keyHex,
                                    );
                            },
                      onTap: () => _onItemTap(item),
                    );
                  },
                  childCount: block.items.length,
                  findChildIndexCallback: (key) {
                    if (key is! ValueKey<String>) return null;
                    return blockIndexById[key.value.replaceFirst(
                      'site-card-',
                      '',
                    )];
                  },
                ),
              ),
            ),
          );
        case MixedBlockKind.row:
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 8),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) => _MixedRowCard(
                    item: block.items[index],
                    onTap: () => _onItemTap(block.items[index]),
                  ),
                  childCount: block.items.length,
                ),
              ),
            ),
          );
        case MixedBlockKind.text:
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 8),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) => _MixedTextRow(
                    item: block.items[index],
                    onTap: () => _onItemTap(block.items[index]),
                  ),
                  childCount: block.items.length,
                ),
              ),
            ),
          );
      }
    }
    return slivers;
  }
}

/// 下钻祖先层快照：返回时整层还原，不重新拉网络。
class _DrillFrame {
  const _DrillFrame({
    required this.drillId,
    required this.title,
    required this.items,
    required this.page,
    required this.hasMore,
    required this.seenIds,
    required this.filters,
    required this.filterGroups,
  });

  /// 该层下钻 id；null 为分类根层。
  final String? drillId;
  final String title;
  final List<DramaSiteItem> items;
  final int page;
  final bool hasMore;
  final Set<String> seenIds;
  final Map<String, String> filters;
  final List<XbpqFilterGroup> filterGroups;
}

/// 混排 banner 卡:通栏 16:9,封面铺满,标题压在底部渐变上。
class _MixedBannerCard extends StatelessWidget {
  const _MixedBannerCard({required this.item, required this.onTap});

  final DramaSiteItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      key: ValueKey('mixed-banner-${item.id}'),
      onTap: onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _MixedCover(
                cover: item.cover,
                headers: item.picHeaders,
                title: item.title,
              ),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xB3000000)],
                    stops: [0.45, 1],
                  ),
                ),
              ),
              Positioned(
                left: 12,
                right: 12,
                bottom: 10,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                    ),
                    if (item.remark.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          item.remark,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: moyiMutedOnDark,
                            fontSize: 11,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 混排横条:左封面(3:4 小图)右标题 + 备注,单列一条。
class _MixedRowCard extends StatelessWidget {
  const _MixedRowCard({required this.item, required this.onTap});

  final DramaSiteItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      key: ValueKey('mixed-row-${item.id}'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 74,
              child: AspectRatio(
                aspectRatio: 3 / 4,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: _MixedCover(
                    cover: item.cover,
                    headers: item.picHeaders,
                    title: item.title,
                    decodeWidth: 74,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                  if (item.remark.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        item.remark,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: moyiMutedOnDark,
                          fontSize: 12,
                          height: 1.3,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 混排纯文字行:一条一行,没有封面不画图框。
class _MixedTextRow extends StatelessWidget {
  const _MixedTextRow({required this.item, required this.onTap});

  final DramaSiteItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      key: ValueKey('mixed-text-${item.id}'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            if (item.cover.isNotEmpty) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 34,
                  height: 34,
                  child: _MixedCover(
                    cover: item.cover,
                    headers: item.picHeaders,
                    title: item.title,
                    decodeWidth: 34,
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
            if (item.remark.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text(
                  item.remark,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: moyiMutedOnDark, fontSize: 11),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 混排段的封面:有地址就加载,没有/加载失败退成名字首字占位
/// （照演员库头像口径）,卡片形状不塌、不留空白块。
class _MixedCover extends StatefulWidget {
  const _MixedCover({
    required this.cover,
    this.headers = const {},
    this.title = '',
    this.decodeWidth,
  });

  final String cover;
  final Map<String, String> headers;
  final String title;

  /// 显示宽（dp）：按格宽解码，旧实现裸 Image.network 全尺寸
  /// 解码（banner/横条/文字行封面原图几千像素），滚动解码卡顿。
  final double? decodeWidth;

  @override
  State<_MixedCover> createState() => _MixedCoverState();
}

class _MixedCoverState extends State<_MixedCover> {
  bool _plain = false;

  String get cover => widget.cover;
  Map<String, String> get headers => widget.headers;
  String get title => widget.title;
  double? get decodeWidth => widget.decodeWidth;

  Widget _placeholder() {
    final name = title.trim();
    return ColoredBox(
      color: const Color(0xFF1E2030),
      child: name.isEmpty
          ? const SizedBox.expand()
          : Center(
              child: Text(
                name.characters.first,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.55),
                  fontSize: 40,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 与网格卡同口径换地址+带头：裸 Image.network 取 proxy://、
    // http 明文、防盗链封面必失败（混排段整段没封面）。
    final resolved = cover.isEmpty
        ? (url: '', headers: null)
        : resolveCoverUrl(
            cover,
            proxyBase: LocalMediaProxy.instance.baseUrl,
            extraHeaders: headers,
          );
    if (resolved.url.isEmpty) return _placeholder();
    final width = decodeWidth;
    // data:image 封面走内存图（网络图组件认不了 data URI）。
    final dataBytes = decodeDataImageUri(resolved.url);
    if (dataBytes != null) {
      return Image.memory(
        dataBytes,
        fit: BoxFit.cover,
        cacheWidth: width == null
            ? 720
            : (width * MediaQuery.devicePixelRatioOf(context)).ceil(),
        frameBuilder: (context, child, frame, _) =>
            frame == null ? _placeholder() : child,
        errorBuilder: (context, error, stack) => _placeholder(),
      );
    }
    // 缓存路失败改裸图直取（全站没封面兜底，同 StoryCover）。
    if (_plain) {
      return Image.network(
        resolved.url,
        headers: resolved.headers,
        fit: BoxFit.cover,
        cacheWidth: width == null
            ? 720
            : (width * MediaQuery.devicePixelRatioOf(context)).ceil(),
        frameBuilder: (context, child, frame, _) =>
            frame == null ? _placeholder() : child,
        errorBuilder: (context, error, stack) => _placeholder(),
      );
    }
    return CachedNetworkImage(
      cacheManager: PosterCache.instance,
      imageUrl: resolved.url,
      httpHeaders: resolved.headers,
      fit: BoxFit.cover,
      memCacheWidth: width == null
          ? 720
          : (width * MediaQuery.devicePixelRatioOf(context)).ceil(),
      fadeInDuration: Duration.zero,
      fadeOutDuration: Duration.zero,
      placeholder: (_, _) => _placeholder(),
      errorWidget: (context, error, stack) => _placeholder(),
      errorListener: (_) {
        if (mounted && !_plain) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _plain = true);
          });
        }
      },
    );
  }
}

/// 触底自动加载哨兵：放在列表末尾的零高组件，监听外层滚动位置，
/// 滑到底（剩余内容不足 400）就调 [onNearBottom]。
///
/// 列表本身是 sliver、没有自己的 ScrollController，所以不用
/// NotificationListener，改在哨兵里拿 `Scrollable.of(context)`
/// 的 position 监听；哨兵只有滑进视口附近才会被建出来，平时
/// 不触发。连续自动加载超过 5 次还没填满视口就停住（防站方
/// 小页 endless），剩下的由底部「加载更多」按钮接手；用户一滚
/// 动、或一次加载成功后仍有剩余内容，计数清零。
class _AutoLoadSentinel extends StatefulWidget {
  const _AutoLoadSentinel({required this.enabled, required this.onNearBottom});

  /// 能不能触发：有下一页、没在加载、没失败时才为真。
  final bool enabled;

  /// 滑到底时的回调（一般是取下一页）。
  final VoidCallback onNearBottom;

  @override
  State<_AutoLoadSentinel> createState() => _AutoLoadSentinelState();
}

class _AutoLoadSentinelState extends State<_AutoLoadSentinel> {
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
  void didUpdateWidget(_AutoLoadSentinel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 失败重试/切页后重新可用：连锁计数清零，允许再次自动加载。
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
    // 内容不满一屏：滑不动，没有“底”可言，不自动加载。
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
