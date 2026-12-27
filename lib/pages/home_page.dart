import 'dart:async';

import '../actress/whos_crawl_launcher.dart';
import '../actress/whos_local_library.dart' show WhosLocalWork;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cloud_drive/cloud_multimedia_body.dart';
import '../cloud_drive/cloud_offline_panel.dart';
import '../hiker/hiker_sites.dart';
import '../models/home_cell.dart';
import '../models/media_item.dart';
import '../services/api_client.dart';
import '../services/app_variant.dart';
import '../services/app_log.dart';
import '../services/app_update.dart';
import '../services/hot_update.dart';
import '../services/book_open_preferences.dart';
import '../services/chapter_cache_store.dart';
import '../services/core_novel_categories.dart';
import '../services/desktop_platform.dart';
import '../services/drama_site_content.dart';
import '../services/drama_site_play.dart';
import '../services/drama_sites.dart';
import '../services/site_thumb_cache.dart';
import '../services/midnight_gate.dart';
import '../services/site_library.dart';
import '../services/source_registry.dart';
import '../services/home_continue_preferences.dart';
import '../services/home_page_affinity.dart';
import '../services/library_store.dart';
import '../services/reading_zone_sites.dart';
import '../services/section_refresh_gate.dart';
import '../services/video_category_tags.dart';
import '../services/zone_source_gate.dart';
import '../widgets/home/drama_site_grid.dart';
import '../widgets/home/reading_site_grid.dart';
import '../widgets/home/home_film_zone.dart';
import '../widgets/home/home_imported_works_zone.dart';
import '../widgets/home/home_moyi_card.dart';
import '../widgets/home/home_moyi_carousel.dart';
import '../widgets/home/home_moyi_style.dart';
import '../widgets/site_grid_dialog.dart';
import '../widgets/home/home_cell_blocks.dart';
import '../widgets/app_update_prompt.dart';
import '../widgets/film_strip/film_site_strip.dart';
import '../widgets/film_strip/film_strip_preview.dart';
import '../widgets/home/home_cell_renderers.dart';
import '../widgets/home/home_design.dart';
import '../widgets/startup_gate.dart' show startupLocalDataReady;
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/home/home_feed_states.dart';
import '../cloud_drive/cloud_drive_client.dart' show CloudDriveContentClient;
import '../cloud_drive/cloud_drive_engine.dart' show CloudDriveEngine;
import '../widgets/home/home_hero.dart';
import '../widgets/home/home_scrape_progress_button.dart';
import '../widgets/home/home_media_card.dart';
import '../widgets/home/home_reading_row.dart';
import '../widgets/home/home_shelf.dart';
import '../widgets/home_shuffle_rail.dart';
import '../widgets/home/home_skeleton.dart';
import '../widgets/home/home_tab_bar.dart';
import '../services/music_mini_player.dart';
import '../services/vpm_module.dart';
import '../widgets/music_mini_player_host.dart';
import '../widgets/home/pinned_sliver_header.dart';
import '../widgets/tab_swipe_area.dart';
import 'adult_novels_page.dart';
import 'cached_book_reader.dart';
import 'category_page.dart';
import 'core_novel_category_page.dart';
import 'detail_page.dart';
import 'rank_page.dart';
import 'search_page.dart';
import 'home_provider.dart';
import 'home_tab_switch.dart';
import 'video_page.dart';
import '../widgets/site_import_flow.dart';

/// 书城首页：以书为主的书架。
///
/// 版式（用户 2026-10-26 起的设计方向）：
///
/// ```
/// 品牌行（头像 + 标题 + 搜索/刷新/分类圆钮）
/// 分类条（吸顶）
/// 继续阅读          ← 只有「推荐」且有阅读史：一行字，无封面无卡面
/// 排行榜            ← 上游 RankCellV3，横滑大封面 + 名次
/// 为你推荐 / 分类名  ← 统一的书籍网格
/// 流尾 / 加载中 / 重试
/// ```
///
/// 「推荐」只画书：上游的卡片流是混排（短剧、漫剧、听书都夹在里面），这里按
/// 当前分类的种类过滤，其余媒介留在各自分类里。上游的其余区块仍然按
/// `show_type` 分发（见 [HomeCellRenderers]），没登记的类型不会让页面变空。
///
/// 推荐页版式按魔蚁box首页重做：顶部品牌行 + 大轮播 + 「热播推荐 / 猜你想看」
/// 两段 3 列卡片（见 [_moyiSections]、[MoyiHeroCarousel]）；其它分类仍是
/// 原来的书架网格。
class HomePage extends ConsumerStatefulWidget {
  const HomePage({
    super.key,
    this.cacheStore,
    this.readerStore,
    this.scrollController,
    this.lockedZoneLabel,
    this.active = true,
    this.tabId,
    this.tabPickerIds = const [],
    this.onPickTab,
    this.hmysTestOverride,
  });

  /// 鸿蒙影视实验版分区锁（用户 2026-12-14 定版）：底栏小说/影视/
  /// 漫画/听书等页签各开一页锁本区，顶部只显本区站点分类，
  /// 分区条不画、横滑不切区。正式版恒 null，零变化。
  final String? lockedZoneLabel;

  /// 本页是否当前底栏页签（锁区页切回时重新对位本区）。
  final bool active;

  /// 返回选择页签（实验版）：本页底栏页签 id + 可选页签序列 +
  /// 选中回调；顶部黑底返回条已全删（用户 2026-12-14 令），
  /// 返回走底栏首槽，此三参保留供壳层传参口径不变。正式版恒空。
  final String? tabId;
  final List<String> tabPickerIds;
  final ValueChanged<String>? onPickTab;

  /// 测试注入实验版判定（真机走编译期 kHmysTest）。
  final bool? hmysTestOverride;

  final ChapterCache? cacheStore;
  final ReaderStore? readerStore;

  /// 首页 feed 的滚动控制器，由壳层持有。
  ///
  /// 官方「重复点击底部书城 tab 回顶部」发生在底部栏
  /// （`onBottomTabRepeatClick` → `scrollToPosition(0)`），不在首页内部，
  /// 所以控制器要能被外面拿到。为 null 时首页自建并自行释放，测试与独立
  /// 使用不受影响。
  final ScrollController? scrollController;

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  late final ScrollController _scroll =
      widget.scrollController ?? ScrollController();

  /// 分类条吸顶的位置靠它量：品牌行的高度就是内容区的第一行。
  final GlobalKey _heroKey = GlobalKey();
  late final _homeTabs = HomeTabSwitch(_scroll, ref, _heroKey);

  /// 当前短剧站点：只在短剧分类下显示为品牌行副标题，头像点按切站。
  /// 有取数客户端的站切站即换内容，未接通的站照旧走原站流。
  String _dramaSiteId = DramaSitePreferences.selectedId;

  /// 当前短剧站点的分类：随站点变化，换站时回到该站第一个分类。
  String _dramaCategoryId = dramaSiteById(
    DramaSitePreferences.selectedId,
  ).categories.first.id;

  /// 当前影视站点：只在影视分类下显示为品牌行副标题，头像点按切站。
  /// 与底部导航影视区共用同一把选择（`video_zone_site_id`），
  /// 两边切站互相记得；短剧的选择另记（`drama_site_id`），各记各的。
  String? _filmSiteId;
  bool _filmSiteLoading = true;

  /// 影视选站代次：后台装载续跑回来时只认最新一程，旧程
  /// 结果不许盖掉用户后来切的站。
  int _filmSiteLoadGeneration = 0;

  /// 首页轮播片源：短剧区 + 影视区混合随机洗牌（每次进首页一轮，
  /// 只视频；无视频数据为空、轮播隐藏，不拿小说漫画凑）。
  List<MediaItem> _heroCarouselItems = const [];
  bool _heroCarouselLoading = false;
  bool _heroCarouselReloadPending = false;

  /// 轮播里导入库兜底条目的原作品：点开与卡内预览按 id 回查。
  Map<String, WhosLocalWork> _heroImportedWorks = const {};

  /// 当前影视站点的分类：随站点变化，换站时回到该站第一个真实分类。
  String _filmCategoryId = 'all';

  /// 影视站的真实分类：客户端分类优先（导入站的
  /// 真实分类都在这里），取不到时退回站点登记的分类；取到后分类条
  /// 用它，不再只显示全部。
  List<DramaSiteCategory>? _filmCategories;
  String _filmCategoriesSiteId = '';
  DateTime? _filmCategoriesRetryAt;

  /// 引擎导入站的真实分类：从蜘蛛 homeContent 的 class 列表取，
  /// 取到后分类条用它，不再只显示全部；取不到时退回站点登记的分类。
  List<DramaSiteCategory>? _engineCategories;
  String _engineCategoriesSiteId = '';
  DateTime? _engineCategoriesLastTry;

  /// 小说区合并分类：一般小说核心站（去成人站）的分类按名合并，
  /// 只在小说分类下取一次，取到后分类条用它；取不到时分类条不出现。
  List<MergedNovelCategory>? _novelCategories;
  var _loadingNovelCategories = false;

  /// 小说 / 听书 / 漫画三区的「当前源」（2026-12-02 补源切换，漫画
  /// 同日续补）：null = 多源合并默认态（合并分类、番茄流、成人
  /// 轨道照旧）；非 null = 单源态，本区 tab 改画该源自己的分类
  /// 与目录（ReadingSiteGrid）。选择一区一把持久化
  /// （ReadingZone.preferenceKey），与影视 / 短剧各记各的、互不
  /// 干扰。
  String? _novelSiteId;
  String? _audioSiteId;
  String? _comicSiteId;

  /// 单源态下该源的真实分类与当前分类：随源变，换源时回到第一个
  /// 真实分类；取法与影视站同款（客户端分类优先，取不到回落
  /// 「全部」）。'author' 是主播索引、不是作品分类，不进条（与
  /// 成人聚合取数同款跳过）。
  List<DramaSiteCategory>? _novelSiteCategories;
  String _novelSiteCategoriesSiteId = '';
  String _novelSiteCategoryId = 'all';
  List<DramaSiteCategory>? _audioSiteCategories;
  String _audioSiteCategoriesSiteId = '';
  String _audioSiteCategoryId = 'all';
  List<DramaSiteCategory>? _comicSiteCategories;
  String _comicSiteCategoriesSiteId = '';
  String _comicSiteCategoryId = 'all';

  Future<void> _refreshEngineCategories(String siteId) async {
    final custom = SourceRegistry.instance.customById(siteId);
    // 全部登记形态都刷真实分类（2026-12-18 市场短剧全打不开
    // 定根）：此前只认 py/jar/js，B6 把 Hope 短剧归位短剧区
    // 后分类条永远停在回落伪分类 'all'，网格喂 'all' 全灭；
    // idj/xbpq/legado/市场 py 同病。裸内置站 custom 为空，
    // 分类走随包登记表不进这里。
    if (custom == null) {
      if (mounted && _engineCategories != null) {
        setState(() {
          _engineCategories = null;
          _engineCategoriesSiteId = '';
        });
      }
      return;
    }
    // 失败/空回包不钉死（2026-12-18 短剧复查）：旧逻辑一进
    // 门就记 siteId，分类拉失败整场会话停在伪分类 'all' 不再
    // 重试；现成功才钉，失败 60 秒冷却后切回本区自动再拉。
    if (_engineCategoriesSiteId == siteId && _engineCategories != null) {
      return;
    }
    final lastTry = _engineCategoriesLastTry;
    if (_engineCategoriesSiteId == siteId &&
        lastTry != null &&
        DateTime.now().difference(lastTry) < const Duration(seconds: 60)) {
      return;
    }
    _engineCategoriesSiteId = siteId;
    _engineCategoriesLastTry = DateTime.now();
    // 分类条按站 24 小时缓存（2026-12-14 用户令）：24 小时内切回
    // 该站直接出落盘分类，不现拉；满 24 小时才真拉重新计时。
    final cateKey = SectionRefreshGate.categoriesKey(
      scope: 'drama',
      siteId: siteId,
    );
    final cachedCate = await SectionRefreshGate.instance.freshCategories(
      cateKey,
    );
    if (!mounted || _dramaSiteId != siteId) return;
    // 只剩「全部」的落盘缓存是旧占位（番茄短剧曾被客户端只回
    // 全部冲掉登记分类并缓存 24 小时）：不认它，继续真拉；
    // 真拉也只回全部时同样不覆盖登记表分类。
    bool hasReal(List<DramaSiteCategory> cats) =>
        cats.any((c) => c.id != 'all' || c.displayName.trim() != '全部');
    if (cachedCate != null && cachedCate.isNotEmpty && hasReal(cachedCate)) {
      setState(() {
        _engineCategories = cachedCate;
        _dramaCategoryId = cachedCate.first.id;
      });
      return;
    }
    try {
      final client = await SourceRegistry.instance.clientFor(siteId);
      if (!mounted || _dramaSiteId != siteId || client == null) return;
      final categories = await client.categories();
      if (!mounted || _dramaSiteId != siteId) return;
      if (categories.isNotEmpty && hasReal(categories)) {
        unawaited(
          SectionRefreshGate.instance.saveCategories(cateKey, categories),
        );
      }
      if (categories.isEmpty || !hasReal(categories)) return;
      setState(() {
        _engineCategories = categories;
        _dramaCategoryId = categories.first.id;
      });
    } catch (_) {}
  }

  Future<void> _loadHeroCarousel() async {
    if (_heroCarouselLoading) {
      _heroCarouselReloadPending = true;
      return;
    }
    _heroCarouselLoading = true;
    final gateAtStart = MidnightGate.activated.value;
    try {
      Future<List<MediaItem>> drama() async {
        try {
          await SourceRegistry.instance.load();
          // 站点库未装载完不走 clientFor 的 120 秒冷启等待，
          // 轮播先用随机影视/导入库兜底，下次进首页再补短剧源。
          // 短剧裸 id 多以 seed_/jar:/sql 平行行登记，只查直连行
          // 会把明明能播的内置短剧整批判空（首页轮播消失定根）。
          if (SourceRegistry.instance.backingEntryForDramaSite(_dramaSiteId) ==
              null) {
            return const [];
          }
          final client = await SourceRegistry.instance.clientFor(_dramaSiteId);
          if (client == null) return const [];
          final categories = await client.categories();
          for (final category in categories) {
            if (category.id == 'author') continue;
            final page = await client.catalog(category.id, 1);
            if (page.items.isEmpty) continue;
            // 首页推荐必须视频（2026-12-12 用户令）：轮播片源同样
            // 滤目录卡（folder），先滤再取数，不够就少推。
            return [
              for (final item
                  in page.items
                      .where(
                        (item) =>
                            !item.isFolder &&
                            item.id.isNotEmpty &&
                            item.title.isNotEmpty,
                      )
                      .take(12))
                MediaItem(
                  id: item.id,
                  title: item.title,
                  cover: item.cover,
                  author: '',
                  badge: '',
                  ep: item.remark,
                  kind: 'video',
                  seriesId: item.id,
                  coverHeaders: item.picHeaders,
                  source: 'engine:$_dramaSiteId',
                ),
            ];
          }
        } catch (_) {}
        return const [];
      }

      Future<List<WhosLocalWork>> imported() async {
        try {
          return await loadHomeImportedWorks(limit: 12);
        } catch (_) {
          return const [];
        }
      }

      final results = await Future.wait<Object>([
        drama().timeout(
          const Duration(seconds: 10),
          onTimeout: () => const <MediaItem>[],
        ),
        loadShuffleFilmItems(limit: 12),
        imported().timeout(
          const Duration(seconds: 10),
          onTimeout: () => const <WhosLocalWork>[],
        ),
      ]);
      if (!mounted) return;
      // 取数途中 18 开关变了：旧结果整批作废，finally 后按新
      // 开关重取，避免关 18 后成人条目又被旧程写回首页。
      if (MidnightGate.activated.value != gateAtStart) {
        _heroCarouselReloadPending = true;
        return;
      }
      final onlineItems = moyiHeroMixedItems(
        drama: results[0] as List<MediaItem>,
        film: results[1] as List<MediaItem>,
      );
      final importedWorks = results[2] as List<WhosLocalWork>;
      // 在线站冷启/全挂时不能让轮播整段消失：导入库已在首页
      // 下方出卡，就用同一批本地作品补齐轮播（18 门禁在取数
      // helper 内，没开 18 不会进来）。在线条目优先，本地只补位。
      final seenTitles = {for (final item in onlineItems) item.title.trim()};
      final carouselItems = [...onlineItems];
      for (final work in importedWorks) {
        if (carouselItems.length >= 6) break;
        final item = homeImportedWorkItem(work);
        if (item.title.trim().isEmpty || !seenTitles.add(item.title.trim())) {
          continue;
        }
        carouselItems.add(item);
      }
      setState(() {
        _heroImportedWorks = {for (final work in importedWorks) work.id: work};
        _heroCarouselItems = carouselItems;
      });
    } catch (_) {
      // 取不到就隐藏轮播，不拿书凑、不报错。
    } finally {
      _heroCarouselLoading = false;
      if (_heroCarouselReloadPending && mounted) {
        _heroCarouselReloadPending = false;
        unawaited(_loadHeroCarousel());
      }
    }
  }

  Future<void> _refreshNovelCategories() async {
    if (_novelCategories != null || _loadingNovelCategories) return;
    _loadingNovelCategories = true;
    try {
      // 合并分类条 24 小时缓存（2026-12-14 用户令）：命中不现拉
      // 各核心站分类，满 24 小时才真拉重新计时。
      const mergedKey = 'cate:novel-merged';
      var categories = await SectionRefreshGate.instance
          .freshMergedNovelCategories(mergedKey);
      if (categories == null) {
        categories = await loadCoreNovelCategories(
          isEnabled: SourceRegistry.instance.isBuiltinEnabled,
        );
        if (categories.isNotEmpty) {
          unawaited(
            SectionRefreshGate.instance.saveMergedNovelCategories(
              mergedKey,
              categories,
            ),
          );
        }
      }
      if (!mounted) return;
      setState(() {
        _novelCategories = categories;
        _loadingNovelCategories = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingNovelCategories = false;
      });
    }
  }

  /// 影视站选择：与底部导航影视区同一把选择（`video_zone_site_id`），
  /// 站表走影视区现有的统一表（`visibleVideoZoneSites`，含午夜区站，
  /// 门禁已删、全部站直接可见）。保存过的选择若不在表里，回落到
  /// 第一个站；一个站都没有时保持空，影视 tab 显示空态。登记表读
  /// 不到也不让首页崩：失败就当没有站。
  Future<void> _loadFilmSite() async {
    final generation = ++_filmSiteLoadGeneration;
    String? picked;
    // 重启保留上次内容（2026-12-20 用户截图整页「正在刷新
    // 内容」令每次重启都要加载能不能保留不要加载）：定根是
    // 选站要等 18 开关+站点库装载对账（冷启可达 20 秒）全
    // 跑完才建网格，落盘网格缓存根本没机会上屏。先只读保存
    // 的站号（SharedPreferences）+落盘旧分类立即定站建网格，
    // 网格命中落盘缓存第一帧出上次内容、后台静默刷新；下面
    // 的重对账照跑，选站变了才换站、失败不清空已上屏内容。
    // 已知成人站名且 18 未开不种子（网格内门禁再复核一遍）。
    try {
      final savedFast = await currentVideoZoneSiteId();
      if (!mounted || generation != _filmSiteLoadGeneration) return;
      if (savedFast != null &&
          savedFast.isNotEmpty &&
          savedFast != _filmSiteId) {
        final knownName =
            SourceRegistry.instance.customById(savedFast)?.name ??
            dramaSiteNameOrNull(savedFast) ??
            '';
        if (MidnightGate.activated.value ||
            !MidnightGate.isAdultName(knownName)) {
          final staleFast = await SectionRefreshGate.instance.staleCategories(
            SectionRefreshGate.categoriesKey(scope: 'film', siteId: savedFast),
          );
          if (!mounted || generation != _filmSiteLoadGeneration) return;
          setState(() {
            _filmSiteId = savedFast;
            _filmSiteLoading = false;
            if (staleFast != null && staleFast.isNotEmpty) {
              _filmCategories = staleFast;
              _filmCategoriesSiteId = savedFast;
              final firstReal = staleFast
                  .where((c) => c.id != 'all')
                  .firstOrNull;
              _filmCategoryId = (firstReal ?? staleFast.first).id;
            }
          });
        }
      }
    } catch (_) {}
    try {
      // 冷启竞态（2026-12-15 全区检查）：选站前先等 18 开关
      // 读盘（未加载时 activated=false，站表整表空）与站点库
      // 装载对账（插件库副槽解析慢时登记表还没行），否则首屏
      // 「暂无影视站源」或落首站、停在点播页不自愈。
      // 全新装首启装载（614 站导入+落盘）在容器里常超 20 秒：
      // 超时不许弃选——先用随包名单兜底表选站上屏，装载在
      // 后台跑完再续跑一程换真登记行（2026-12-17 147 真机
      // 装完打开点播暂无影视站源定根：超时后 picked=null 且
      // 无人重试，停在点播页永远空）。
      await MidnightGate.ensureLoaded();
      var loadTimedOut = false;
      try {
        await SiteLibraryService.instance.ensureLoadedForRead().timeout(
          const Duration(seconds: 20),
        );
        await SourceRegistry.instance.syncSqlSites();
      } catch (_) {
        loadTimedOut = true;
      }
      if (loadTimedOut) {
        unawaited(() async {
          try {
            await SiteLibraryService.instance.ensureLoadedForRead();
            await SourceRegistry.instance.syncSqlSites();
          } catch (_) {}
          if (!mounted || generation != _filmSiteLoadGeneration) return;
          await _loadFilmSite();
        }());
      }
      await SourceRegistry.instance.load();
      final saved = await currentVideoZoneSiteId();
      final entries = await SourceRegistry.instance
          .customWithBundledRosterFallback();
      final sites = visibleVideoZoneSites(entries);
      // 海阔壳内站不在登记表里，单独认：保存的是可壳内一体化的
      // 海阔站就原样恢复（二期），并顺手焐热站名缓存供站名片同步取。
      final savedIsHikerShell = await isHikerShellSiteId(saved);
      if (savedIsHikerShell) {
        await hikerPluginZoneEntries();
      }
      picked = sites.any((site) => site.id == saved)
          ? saved
          : savedIsHikerShell
          ? saved
          : (sites.isEmpty ? null : sites.first.id);
    } catch (_) {
      picked = null;
    }
    if (!mounted || generation != _filmSiteLoadGeneration) return;
    // 冷启先拿落盘旧分类定首分类（任意年龄，2026-12-18 点播
    // 每次打开重新加载定根）：网格第一帧就按真实分类建并命中
    // 该分类缓存，不再先按伪分类 'all' 建一次、分类回来换
    // key 重建一次整页转圈。切回本区同站同分类不重读不重置。
    List<DramaSiteCategory>? staleCate;
    if (picked != null && picked != _filmSiteId) {
      staleCate = await SectionRefreshGate.instance.staleCategories(
        SectionRefreshGate.categoriesKey(scope: 'film', siteId: picked),
      );
      if (!mounted || generation != _filmSiteLoadGeneration) return;
    }
    // 重对账失败/选不出站时不清空快速种子已上屏的上次内容。
    if (picked == null && _filmSiteId != null) {
      setState(() => _filmSiteLoading = false);
      return;
    }
    setState(() {
      _filmSiteId = picked;
      _filmSiteLoading = false;
      if (staleCate != null && staleCate.isNotEmpty) {
        _filmCategories = staleCate;
        _filmCategoriesSiteId = picked!;
        final firstReal = staleCate.where((c) => c.id != 'all').firstOrNull;
        _filmCategoryId = (firstReal ?? staleCate.first).id;
      }
    });
    if (picked != null) _refreshFilmCategories(picked);
  }

  /// 当前影视站的显示名：导入站读登记名，海阔站读规则名缓存，
  /// 核心站读站表名。
  String? get _filmSiteName {
    final id = _filmSiteId;
    if (id == null) return null;
    return SourceRegistry.instance.customById(id)?.name ??
        hikerSiteNameSync(id) ??
        dramaSiteById(id).name;
  }

  String? _readingSiteIdOf(ReadingZone zone) => switch (zone) {
    ReadingZone.novel => _novelSiteId,
    ReadingZone.audio => _audioSiteId,
    ReadingZone.comic => _comicSiteId,
  };

  String _readingSiteCategoryIdOf(ReadingZone zone) => switch (zone) {
    ReadingZone.novel => _novelSiteCategoryId,
    ReadingZone.audio => _audioSiteCategoryId,
    ReadingZone.comic => _comicSiteCategoryId,
  };

  /// 小说 / 听书 / 漫画三区当前源的启动装载：读持久化选择，存过的
  /// 源若已不在当前可见站表里（被删 / 被关 / 境界锁住）就清掉、
  /// 回多源合并默认态，不留野 id。登记表读不到也不让首页崩：
  /// 失败就当没选过。
  Future<void> _loadReadingZoneSelections() async {
    for (final zone in ReadingZone.values) {
      String? picked;
      try {
        await SourceRegistry.instance.load();
        final saved = await savedReadingZoneSiteId(zone);
        if (saved != null) {
          final entries = readingZoneSiteEntries(
            zone,
            SourceRegistry.instance.custom,
          );
          if (entries.any((entry) => entry.id == saved)) {
            picked = saved;
          } else {
            await saveReadingZoneSiteId(zone, null);
          }
        }
      } catch (_) {
        picked = null;
      }
      if (!mounted) return;
      setState(() {
        switch (zone) {
          case ReadingZone.novel:
            _novelSiteId = picked;
          case ReadingZone.audio:
            _audioSiteId = picked;
          case ReadingZone.comic:
            _comicSiteId = picked;
        }
      });
      if (picked != null) _refreshReadingSiteCategories(zone, picked);
    }
  }

  /// 单源态该源的真实分类：客户端分类优先（核心阅读站走核心阅读
  /// 工厂、导入源走登记表，与网格取数同一路），取不到时回落只有
  /// 「全部」；换源后旧源的结果不落地（站号守）。
  Future<void> _refreshReadingSiteCategories(
    ReadingZone zone,
    String siteId,
  ) async {
    final cachedSiteId = switch (zone) {
      ReadingZone.novel => _novelSiteCategoriesSiteId,
      ReadingZone.audio => _audioSiteCategoriesSiteId,
      ReadingZone.comic => _comicSiteCategoriesSiteId,
    };
    final cachedCategories = switch (zone) {
      ReadingZone.novel => _novelSiteCategories,
      ReadingZone.audio => _audioSiteCategories,
      ReadingZone.comic => _comicSiteCategories,
    };
    if (cachedSiteId == siteId && cachedCategories != null) return;
    switch (zone) {
      case ReadingZone.novel:
        _novelSiteCategoriesSiteId = siteId;
      case ReadingZone.audio:
        _audioSiteCategoriesSiteId = siteId;
      case ReadingZone.comic:
        _comicSiteCategoriesSiteId = siteId;
    }
    List<DramaSiteCategory>? categories;
    // 分类条按源 24 小时缓存（2026-12-14 用户令），同影视 / 短剧。
    final cateKey = SectionRefreshGate.categoriesKey(
      scope: 'reading-${zone.name}',
      siteId: siteId,
    );
    categories = await SectionRefreshGate.instance.freshCategories(cateKey);
    try {
      final client = categories != null
          ? null
          : readingSiteContentClient(siteId) ??
                await SourceRegistry.instance.clientFor(siteId);
      if (client != null) {
        final fetched = await client.categories();
        // 只拿「真有分类」的返回覆盖登记分类：客户端只回一颗「全部」
        // 时（占位/取不到），别把站点登记里的真分类冲掉——上次就是
        // 这里把影视区分类条冲成只剩「全部」。
        final real = fetched.where(
          (c) => c.id != 'all' || c.displayName.trim() != '全部',
        );
        if (real.isNotEmpty) {
          categories = fetched;
          unawaited(
            SectionRefreshGate.instance.saveCategories(cateKey, fetched),
          );
        }
      }
    } catch (_) {}
    if (!mounted || _readingSiteIdOf(zone) != siteId) return;
    // 混合源分类按区分流：comic· 只进漫画区、不进小说区。
    final usable = filterCategoriesForContentType(
      (categories ?? const <DramaSiteCategory>[])
          .where((c) => c.id.isNotEmpty && c.id != 'author')
          .toList(),
      zone.contentType,
    );
    final firstReal = usable.where((c) => c.id != 'all').firstOrNull;
    setState(() {
      switch (zone) {
        case ReadingZone.novel:
          _novelSiteCategories = usable.isEmpty ? null : usable;
          _novelSiteCategoryId = usable.isEmpty
              ? 'all'
              : (firstReal ?? usable.first).id;
        case ReadingZone.audio:
          _audioSiteCategories = usable.isEmpty ? null : usable;
          _audioSiteCategoryId = usable.isEmpty
              ? 'all'
              : (firstReal ?? usable.first).id;
        case ReadingZone.comic:
          _comicSiteCategories = usable.isEmpty ? null : usable;
          _comicSiteCategoryId = usable.isEmpty
              ? 'all'
              : (firstReal ?? usable.first).id;
      }
    });
  }

  /// 小说 / 听书 / 漫画区源切换：点头像弹与影视 / 短剧同一个切换弹窗，
  /// 只列本区源（站表走 readingZoneSiteEntries，区判据在
  /// zone_source_gate 单点，切换名单与本区站点列表同一份表）。
  /// 点一项即切换并持久化；选「多源合并（默认）」回合并态；
  /// 弹窗里删 / 藏了当前源就回落合并态。
  Future<void> _openReadingSiteList(
    ReadingZone zone, {
    List<String> landOnSiteIds = const [],
  }) async {
    // 秒开不加载（2026-12-16 用户令）：内存站表直接出弹窗，
    // 装载对账转后台，弹窗自己不再触发装载等待。
    _kickSiteLibraryBackground();
    final entries = readingZoneSiteEntries(
      zone,
      SourceRegistry.instance.custom,
    );
    const String? loadFailureHint = null;
    SiteGridEntry? landing;
    for (final id in landOnSiteIds) {
      landing = entries.where((entry) => entry.id == id).firstOrNull;
      if (landing != null) break;
    }
    // 源分区定版：可选项只有「多源合并」一个（本区一个真源都
    // 没有）时不弹空列表，但明示原因不许点了没反应。阅读区
    // 核心站常驻、真源恒 ≥1，此闸主要防站表异常全空。
    if (!shouldOpenZoneSourcePicker(entries.length)) {
      await _fallBackReadingSiteIfHidden(zone);
      _showZonePickerHint(
        zoneSourcePickerUnavailableHint(
          zoneLabel: zone.label,
          // entries 含「多源合并」伪项，真源数要扣掉它。
          switchableCount: entries.length - 1,
        ),
      );
      return;
    }
    final currentId = _readingSiteIdOf(zone);
    final picked = await showSiteGridDialog(
      context: context,
      onCrawlSite: (entry) => openWhosCrawlForSite(context, entry),
      sites: entries,
      selectedId: currentId ?? readingZoneMergedSiteId,
      builtinEmptyHint: loadFailureHint,
      initialZone:
          landing?.zone ??
          entries
              .where(
                (entry) => entry.id == (currentId ?? readingZoneMergedSiteId),
              )
              .firstOrNull
              ?.zone ??
          SiteGridZone.builtin,
      focusSiteId: landing?.id,
      // 内置/扩展/导入三区分开（同影视/短剧弹窗口径）。
      enablePluginZone: true,
      // B5：阅读区不并 idj（idj 只有影视/短剧形态，串进来
      // 会被当阅读源保存）。
      idjTypes: const {},
      // 「多源合并」是默认态伪项、不是真站，不挂长按删/藏。
      onDeleteSite: (entry) => entry.id == readingZoneMergedSiteId
          ? Future<bool>.value(false)
          : deleteSiteGridEntry(entry),
      onImport: () => _importSitesThenReopenReadingList(zone),
      entriesRefresher: () =>
          readingZoneSiteEntries(zone, SourceRegistry.instance.custom),
    );
    if (!mounted) return;
    if (picked == null) {
      // 弹窗里删/藏了当前源：不在可见表里就回落合并态，别留野 id。
      await _fallBackReadingSiteIfHidden(zone);
      return;
    }
    await _applyReadingSitePick(zone, picked);
  }

  /// 落地一次阅读区选源结果（选「多源合并」= 清选择回默认态）。
  Future<void> _applyReadingSitePick(ReadingZone zone, String picked) async {
    final siteId = picked == readingZoneMergedSiteId ? null : picked;
    await saveReadingZoneSiteId(zone, siteId);
    if (!mounted) return;
    setState(() {
      switch (zone) {
        case ReadingZone.novel:
          _novelSiteId = siteId;
          _novelSiteCategoryId = 'all';
          _novelSiteCategories = null;
          _novelSiteCategoriesSiteId = '';
        case ReadingZone.audio:
          _audioSiteId = siteId;
          _audioSiteCategoryId = 'all';
          _audioSiteCategories = null;
          _audioSiteCategoriesSiteId = '';
        case ReadingZone.comic:
          _comicSiteId = siteId;
          _comicSiteCategoryId = 'all';
          _comicSiteCategories = null;
          _comicSiteCategoriesSiteId = '';
      }
    });
    if (siteId != null) _refreshReadingSiteCategories(zone, siteId);
  }

  /// 当前源已不在可见表里（弹窗里删 / 藏、或表已变）时清掉选择、
  /// 回多源合并默认态；还在表里就不动。
  Future<void> _fallBackReadingSiteIfHidden(ReadingZone zone) async {
    final currentId = _readingSiteIdOf(zone);
    if (currentId == null) return;
    final entries = readingZoneSiteEntries(
      zone,
      SourceRegistry.instance.custom,
    );
    if (entries.any((entry) => entry.id == currentId)) return;
    await saveReadingZoneSiteId(zone, null);
    if (!mounted) return;
    setState(() {
      switch (zone) {
        case ReadingZone.novel:
          _novelSiteId = null;
          _novelSiteCategoryId = 'all';
          _novelSiteCategories = null;
          _novelSiteCategoriesSiteId = '';
        case ReadingZone.audio:
          _audioSiteId = null;
          _audioSiteCategoryId = 'all';
          _audioSiteCategories = null;
          _audioSiteCategoriesSiteId = '';
        case ReadingZone.comic:
          _comicSiteId = null;
          _comicSiteCategoryId = 'all';
          _comicSiteCategories = null;
          _comicSiteCategoriesSiteId = '';
      }
    });
  }

  /// 阅读区切换弹窗的导入钮回调：导完重开本区弹窗、落到新源上。
  Future<void> _importSitesThenReopenReadingList(ReadingZone zone) async {
    final result = await runSiteImportFlow(
      context,
      importZone: zone.contentType,
    );
    if (!mounted) return;
    await _openReadingSiteList(zone, landOnSiteIds: result.importedSiteIds);
  }

  /// 单源态下品牌行副标题用的源名：核心站读核心站名表、导入源读
  /// 登记名；合并态回 null（副标题用分类名）。
  String? _readingSiteNameOf(ReadingZone zone) {
    final id = _readingSiteIdOf(zone);
    if (id == null) return null;
    return coreReadingSiteNames[id] ??
        SourceRegistry.instance.customById(id)?.name ??
        id;
  }

  /// 切站弹窗右上角导入钮（2026-11-29 用户令，照魔蚁站点列表
  /// 同位钮）：弹窗已由 + 钮关掉，这里走导入分流框（本地多选 /
  /// 远程配置，见 site_import_flow.dart），不跳站源管理页；
  /// 导完重开对应弹窗、落到新站所在区并滚动定位。
  Future<void> _importSitesThenReopenFilmList() async {
    final result = await runSiteImportFlow(
      context,
      includeHikerRoute: true,
      importZone: ContentType.video,
    );
    if (!mounted) return;
    await _openFilmSiteList(landOnSiteIds: result.importedSiteIds);
  }

  Future<void> _importSitesThenReopenDramaList() async {
    final result = await runSiteImportFlow(context);
    if (!mounted) return;
    await _openSiteList(landOnSiteIds: result.importedSiteIds);
  }

  /// 站点列表秒开：装载对账只在后台跑，不挡弹窗（2026-12-16）。
  void _kickSiteLibraryBackground() {
    unawaited(() async {
      try {
        await SiteLibraryService.instance.ensureLoadedForRead();
        await SourceRegistry.instance.syncSqlSites();
      } catch (_) {}
    }());
  }

  /// 切换列表弹不了 / 打开失败时亮明原因（不许点了没反应）。
  void _showZonePickerHint(String hint) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(hint), duration: const Duration(seconds: 4)),
    );
  }

  /// 影视站切换入口：组表/弹窗任一步抛错都要明示，不许异步
  /// 异常被吞成「点了没反应」（2026-12-14 鸿蒙群反馈）。
  Future<void> _openFilmSiteList({
    List<String> landOnSiteIds = const [],
  }) async {
    try {
      await _openFilmSiteListInner(landOnSiteIds: landOnSiteIds);
    } catch (_) {
      _showZonePickerHint('影视站点列表打开失败，请稍后重试；仍不行可重启软件再试');
    }
  }

  /// 影视站切换：点头像弹居中弹窗，站点四列网格，点一项即切换并持久化
  /// （与影视区共用同一把选择，两边互相记得）。
  /// [landOnSiteIds] 是刚导入的新站 id（导入流重开时传）：表里
  /// 第一个命中的新站决定打开的区与滚动定位；平时不传。
  Future<void> _openFilmSiteListInner({
    List<String> landOnSiteIds = const [],
  }) async {
    // 算计数前先走装载就绪口＋对账（2026-11-29 复盘）：冷启
    // 那程没装上时在这里补装，不再整场全 0。
    // 装载最多等 3 秒（2026-11-30 站点打不开）：包内站点库要解析
    // 45MB 转储再落 588 份代码，真机首启几十秒；干等会让「站源」
    // 弹窗看着像点不开。超时先拿名单（roster 直读兜底）出弹窗，
    // 装载在后台继续，点站时由登记表那侧再等一程。
    // 秒开不加载（2026-12-16 用户令）：内存站表直接出弹窗，
    // 装载对账/剪切板/海阔表转后台或弹窗内对账，不串行等。
    _kickSiteLibraryBackground();
    final entries = videoZoneSiteEntries(SourceRegistry.instance.custom);
    const String? loadFailureHint = null;
    final entriesWithHiker = entries;
    SiteGridEntry? landing;
    for (final id in landOnSiteIds) {
      landing = entriesWithHiker.where((entry) => entry.id == id).firstOrNull;
      if (landing != null) break;
    }
    // 源分区定版（2026-12-01）：可切换的影视站为 0、或只有当前
    // 在用这一个时不弹空列表，但明示原因（2026-12-14 反馈定根：
    // 这里曾只数登记表 entries、漏数海阔插件区站——空壳模式下
    // 内置影视站摘除、登记表影视站≈0，海阔站明明有十几个却被
    // 误判没站可切，点头像静默无反应、恒停默认海阔站；影视页
    // 同弹窗数的整表 entriesWithHiker 是对的，两处统一数整表）。
    if (!shouldOpenZoneSourcePicker(entriesWithHiker.length)) {
      await _fallBackFilmSiteIfHidden();
      _showZonePickerHint(
        zoneSourcePickerUnavailableHint(
          zoneLabel: '影视',
          switchableCount: entriesWithHiker.length,
          currentSiteName: entriesWithHiker.firstOrNull?.name ?? _filmSiteName,
        ),
      );
      return;
    }
    final picked = await showSiteGridDialog(
      context: context,
      onCrawlSite: (entry) => openWhosCrawlForSite(context, entry),
      sites: entriesWithHiker,
      selectedId: _filmSiteId,
      builtinEmptyHint: loadFailureHint,
      // 初始区也按整表找当前站：当前站是海阔站时落在扩展区，
      // 不再误落空着的内置区（同上定根批）。
      initialZone:
          landing?.zone ??
          entriesWithHiker
              .where((entry) => entry.id == _filmSiteId)
              .firstOrNull
              ?.zone ??
          SiteGridZone.builtin,
      focusSiteId: landing?.id,
      enablePluginZone: true,
      idjTypes: const {'video'},
      enableHikerInPluginZone: true,
      entriesRefresher: () =>
          videoZoneSiteEntries(SourceRegistry.instance.custom),
      onUninstallHiker: (entry) => uninstallHikerSite(entry.id),
      onShareHiker: (entry) async =>
          await siteOrHikerCloudShareCodeForSite(entry.id),
      onExportHiker: (entry) => exportHikerRuleFile(entry.id),
      onExportHikerBatch: (entries) =>
          exportHikerRulesZip([for (final entry in entries) entry.id]),
      onDeleteSite: deleteSiteGridEntry,
      onImport: _importSitesThenReopenFilmList,
      // 站点透视（C1）：片库 / 影视 / 短剧选站弹窗启用站内封面。
      thumbCache: SiteThumbCache.instance,
      thumbFetcher: fetchSiteHomeCover,
    );
    if (!mounted) return;
    // 三期零回落：海阔规则站与普通站同路——落当前站、主浏览面
    // 直接换成该站内容，选站路径上不再 push 运行页。
    if (picked == null) {
      // 弹窗里删/藏了当前站：当前站不在可见表里就回落到首站，别留野 id。
      await _fallBackFilmSiteIfHidden();
      return;
    }
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(videoZoneSitePreferenceKey, picked);
    } catch (_) {}
    if (mounted) {
      setState(() {
        _filmSiteId = picked;
        _filmCategoryId = 'all';
        _filmCategories = null;
        _filmCategoriesSiteId = '';
      });
      _refreshFilmCategories(picked);
    }
  }

  /// 弹窗里删/藏了当前影视站：当前站不在可见表里就回落到首站（或空）。
  Future<void> _fallBackFilmSiteIfHidden() async {
    final entries = videoZoneSiteEntries(SourceRegistry.instance.custom);
    final resolved = resolveCurrentSiteId(_filmSiteId, [
      for (final entry in entries) entry.id,
      // 海阔壳内站不在登记表里：不补这份名单，当前站是海阔站
      // 时会被误判隐藏而换掉（二期）。
      ...await hikerShellSiteIds(),
    ]);
    if (resolved == _filmSiteId) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (resolved == null) {
        await preferences.remove(videoZoneSitePreferenceKey);
      } else {
        await preferences.setString(videoZoneSitePreferenceKey, resolved);
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _filmSiteId = resolved;
      _filmCategoryId = 'all';
      _filmCategories = null;
      _filmCategoriesSiteId = '';
    });
    if (resolved != null) _refreshFilmCategories(resolved);
  }

  /// 影视站的真实分类：客户端分类优先，取不到退回站点登记的分类。
  /// 核心站登记里只有「全部」兜底，`catalog('all')` 对多数站是空的，
  /// 所以初始分类取第一个真实分类（非 'all'），取不到才回落 'all'。
  /// 换站后旧站的结果不落地（站号守）。
  Future<void> _refreshFilmCategories(String siteId) async {
    if (_filmCategoriesSiteId == siteId && _filmCategories != null) {
      // 已有分类（含落盘旧分类种子）：只在过期时后台真拉更新，
      // 不重置当前分类，网格 key 不变不重建不重载。
      final cateKey = SectionRefreshGate.categoriesKey(
        scope: 'film',
        siteId: siteId,
      );
      if (await SectionRefreshGate.instance.isFresh(cateKey)) return;
      if (!mounted || _filmSiteId != siteId) return;
      // 过期走下面真拉，但保留当前分类与旧分类条上屏。
    } else {
      _filmCategoriesSiteId = siteId;
    }
    List<DramaSiteCategory>? categories = _filmCategories;
    if (categories == null && allDramaSites.any((site) => site.id == siteId)) {
      categories = dramaSiteById(siteId).categories;
    }
    // 分类条按站 24 小时缓存（2026-12-14 用户令）：新鲜命中
    // 直接用不现拉；过期先出旧分类，后台真拉成功再换。
    final cateKey = SectionRefreshGate.categoriesKey(
      scope: 'film',
      siteId: siteId,
    );
    final freshCate = await SectionRefreshGate.instance.freshCategories(
      cateKey,
    );
    if (freshCate != null) {
      categories = freshCate;
    } else {
      categories ??= await SectionRefreshGate.instance.staleCategories(cateKey);
      if (categories != null && mounted && _filmSiteId == siteId) {
        final usable = categories.where((c) => c.id.isNotEmpty).toList();
        if (usable.isNotEmpty && _filmCategories == null) {
          setState(() {
            _filmCategories = usable;
            if (!usable.any((c) => c.id == _filmCategoryId)) {
              final firstReal = usable.where((c) => c.id != 'all').firstOrNull;
              _filmCategoryId = (firstReal ?? usable.first).id;
            }
          });
        }
      }
      try {
        final client =
            dramaSiteContentClient(siteId) ??
            await SourceRegistry.instance.clientFor(siteId);
        if (client != null) {
          final fetched = await client.categories();
          // 同阅读区守卫：只回「全部」占位不覆盖、不落缓存，
          // 一次瞬时空回包不许把分类条冻成只剩「全部」。
          final real = fetched.where(
            (c) => c.id != 'all' || c.displayName.trim() != '全部',
          );
          if (real.isNotEmpty) {
            categories = fetched;
            unawaited(
              SectionRefreshGate.instance.saveCategories(cateKey, fetched),
            );
          }
        }
      } catch (_) {}
    }
    if (!mounted || _filmSiteId != siteId) return;
    final usable = filterCategoriesForContentType(
      (categories ?? const <DramaSiteCategory>[])
          .where((c) => c.id.isNotEmpty)
          .toList(),
      ContentType.video,
    );
    if (usable.isEmpty) return;
    setState(() {
      _filmCategories = usable;
      // 当前分类还在新表里就不动：后台刷新不许把用户停在的
      // 分类重置回首分类、网格换 key 整页重载。
      if (!usable.any((c) => c.id == _filmCategoryId)) {
        final firstReal = usable.where((c) => c.id != 'all').firstOrNull;
        _filmCategoryId = (firstReal ?? usable.first).id;
      }
    });
  }

  /// 进过一次内容之后就是「切分类」，不再是冷启动：前者不能铺整页骨架。
  bool _hadContent = false;

  /// 各分类上一次渲染出的内容 slivers：横滑时直接拿它铺「正在进来」那一侧。
  ///
  /// 只缓存进过的分类；没进过的退回骨架。宽度或字号变了就整份丢掉——这些
  /// sliver 是按当时的栅格宽度建好的，换个尺寸复用会把旧版式画进新窗口。
  final Map<int, List<Widget>> _previewBodies = {};
  double? _previewGridWidth;
  double? _previewTextScale;

  Timer? _loadMoreTimer;
  bool _visible = false;

  /// Item keys whose entrance animation already played. A sliver disposes the
  /// children that leave its cache extent, so without this each scroll back up
  /// the feed replays a fade layer for every card it re-mounts.
  final _entered = <String>{};

  /// The fallback grid, reused while it still describes the same feed.
  Widget? _gridSliver;
  List<MediaItem>? _gridItems;
  int? _gridTabIndex;
  double? _gridWidth;
  double? _gridTitleScale;
  double? _gridMetaScale;

  /// The block pipeline's content slivers, given the same reuse contract.
  ///
  /// Without this cache, every state publish during pagination — `isLoadMore`
  /// turning on and back off — rebuilt the whole block list with fresh grid
  /// slivers and child delegates, and `SliverChildBuilderDelegate
  /// .shouldRebuild` is always true, so every mounted card rebuilt twice per
  /// page load. `cellsForView()` mints a new list whenever a page appends, so
  /// the identity check below is also exactly the invalidation signal.
  List<Widget>? _blocksBody;
  List<HomeCell>? _blocksCells;
  int? _blocksTabIndex;
  String? _blocksLeadKey;
  double? _blocksWidth;
  double? _blocksTitleScale;
  double? _blocksMetaScale;

  /// 魔蚁式两段网格（热播推荐 / 猜你想看）的缓存，与 [_gridSliver] 同一规矩：
  /// 只在同一份推荐流、同一 tab、同一宽度与字号下复用。
  List<Widget>? _moyiSlivers;

  /// Last logged render shape; keeps the diagnostic to one line per change.
  String? _loggedShape;

  /// 阅读史存在 Hive 里，不经过 provider；「继续阅读」那一行要跟着阅读
  /// 进度换书，所以页面自己订阅盒子的变更。
  Listenable? _historyListenable;

  /// 是否还有已装 vpm 模块（还没扫过先按有，扫完纠正）：
  /// 最后一个卸掉顶部「模块」页签连同一起消失，不留空
  /// 页签（用户 2026-12-24 00:32 令「卸载就要连页签
  /// 一起卸载」）；再装任一 vpm 页签回来。
  bool _hasVpmModules =
      VpmModuleStore.instance.hasInstalledModules.value ?? true;

  /// 核心模块区宿主实例：正式版无锁首页，或实验版锁「推荐」
  /// 的首页页签（tabId=home）。现行真机 UI 是后者——此前
  /// 内嵌请求与模块区渲染都只认无锁实例，锁推荐首页把请求
  /// 吞掉、切回首页又被锁区对位打回推荐，点唱KTV 永远打
  /// 不开（用户 2026-12-24 00:30 视频）。其余锁区页（影视/
  /// 小说/漫画/听书）不接模块区。
  bool get _isModuleAreaHost =>
      widget.lockedZoneLabel == null || widget.tabId == 'home';

  /// 锁区对位：把共享 homeProvider 切到本区（底栏分区页切回时
  /// didUpdateWidget 再对位，内容/顶部站点分类恒为本区）。
  /// 首页页签正内嵌模块时不对位，免得点唱KTV/MusicK 切回
  /// 首页的同一帧被打回「推荐」。
  void _alignLockedZone() {
    final label = widget.lockedZoneLabel;
    if (label == null || !widget.active) return;
    if (widget.tabId == 'home' &&
        MusicMiniPlayerController.instance.inline) {
      return;
    }
    final index = homeCategories.indexWhere((c) => c.label == label);
    if (index < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.active) return;
      if (widget.tabId == 'home' &&
          MusicMiniPlayerController.instance.inline) {
        return;
      }
      ref.read(homeProvider.notifier).selectTab(index);
    });
  }

  @override
  void didUpdateWidget(HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      _alignLockedZone();
      // 冷启时站点库/导入库还没就绪会取空；切回首页必须重试，
      // 不能把一次取空钉死成整段轮播消失。
      if (_heroCarouselItems.isEmpty) unawaited(_loadHeroCarousel());
      // 顶部分类切换站点变化显示（2026-12-14 用户补令）：实验版
      // 各分区页各持一份站选择，在别的分区页/影视页切了站点，
      // 切回本区时重读站选择，顶部站点分类条与内容网格随新站
      // 变化，不停在旧站。切分类本身由分类条 setState + 内容
      // 网格按 站+分类 key 重建即时跟随。正式版无锁区页，零变化。
      if (widget.lockedZoneLabel != null) {
        unawaited(_loadFilmSite());
        unawaited(_loadReadingZoneSelections());
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _alignLockedZone();
    _scroll.addListener(_onScroll);
    // 所有 vpm 模块内嵌打开请求（市场/底栏/迷你条）：选中
    // 顶部核心模块区，模块在内容区展开不跳转页面。锁区页不接。
    _lastInlineTabRequest = MusicMiniPlayerController.instance.inlineTabRequest;
    MusicMiniPlayerController.instance.addListener(_onInlineTabRequest);
    VpmModuleStore.instance.hasInstalledModules.addListener(
      _onVpmModulesPresenceChanged,
    );
    // 首页懒构建时内嵌请求可能先到（底栏点唱KTV 才切回
    // 首页建页）：请求计数已被上面记成已处理，不补选模块
    // 档就永远停在推荐。已内嵌则建页后补选一次。
    if (_isModuleAreaHost && MusicMiniPlayerController.instance.inline) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !MusicMiniPlayerController.instance.inline) return;
        final moduleIndex = homeCategories.indexWhere(
          (c) => c.label == coreModuleHomeCategoryLabel,
        );
        if (moduleIndex >= 0) _homeTabs.select(moduleIndex);
      });
    }
    final store = LibraryStore.instance;
    if (store.isInitialized) {
      _historyListenable = store.historyListenable
        ..addListener(_onLocalDataChanged);
    }
    // 界面先行（2026-12-22）：本地箱可能还没开好，装载
    // 就绪后补订阅历史变更并刷新继续阅读行。
    startupLocalDataReady.addListener(_onStartupLocalDataReady);
    // 关闭「继续阅读」是个持久化开关，加载完成后要重画这一行。
    HomeContinuePreferences.instance.dismissedId.addListener(
      _onLocalDataChanged,
    );
    unawaited(HomeContinuePreferences.instance.load());
    MidnightGate.activated.addListener(_onHeroGateChanged);
    unawaited(_loadHeroCarousel());
    unawaited(
      DramaSitePreferences.load().then((_) async {
        if (!mounted) return;
        // 以前短剧站表里混着影视站，存过的选择可能是影视站：不在
        // 短剧表里就回落到第一个短剧站并持久化，短剧区不再接着
        // 播影视站的内容。
        await SourceRegistry.instance.load();
        // B7：短剧站表已过 18 门，开关还没装载完（默认关）
        // 时算表会把存过的成人短剧站误判不在表、回落并持久
        // 化覆盖，先等开关装载。
        await MidnightGate.ensureLoaded();
        if (!mounted) return;
        final sites = SourceRegistry.instance.visibleShortDramaSites(
          types: {ContentType.video, ContentType.mixed},
        );
        final picked = DramaSitePreferences.selectedId;
        if (sites.any((site) => site.id == picked)) {
          setState(() => _dramaSiteId = picked);
          return;
        }
        final fallback = sites.isEmpty ? 'original' : sites.first.id;
        // 短剧表空了（全部被关掉/删掉）时只在内存里回落到 original
        // 当展示兜底，不持久化：否则每次启动都会把一个不在可见表里
        // 的站写回偏好，禁用的站照样显示、回落逻辑下次还得再跑一遍。
        if (sites.isNotEmpty) await DramaSitePreferences.save(fallback);
        if (!mounted) return;
        setState(() {
          _dramaSiteId = fallback;
          _dramaCategoryId = dramaSiteById(fallback).categories.first.id;
          _engineCategories = null;
          _engineCategoriesSiteId = '';
        });
      }),
    );
    unawaited(_loadFilmSite());
    unawaited(_loadReadingZoneSelections());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(homeProvider.notifier).load();
    });
    // 软件更新启动弹窗（B8）：首帧后异步查一次，一次启动最多弹
    // 一次、24 小时节流、「稍后再说」只跳本版，都在检查器里管；
    // 这里只负责有结果时把弹窗端出来，全程不挡首页。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final pending = await AppUpdateChecker.instance.pendingUpdatePrompt();
      if (pending == null || !mounted) return;
      // 整包不用安装走热更新（2026-12-21 用户令）：先查热更新，
      // 补丁目标版覆盖最新整包即内容已热更下发，不弹下载安装
      // 弹窗，重启提示走热更新自己的弹窗；未覆盖才弹整包安装。
      final hotState = await HotUpdateService.instance.checkManually(
        userInitiated: false,
      );
      if (!mounted) return;
      if (wholePackageUpdateRoute(
            current: pending.current,
            latest: pending.latest,
            hotCoveredTargetVersionCode: hotState.coveredTargetVersionCode,
            hotCheckFinished: true,
          ) ==
          WholePackageUpdateRoute.hotUpdate) {
        return;
      }
      await showAppUpdatePrompt(
        context,
        current: pending.current,
        latest: pending.latest,
      );
    });
  }

  void _onLocalDataChanged() {
    if (mounted) setState(() {});
  }

  void _onStartupLocalDataReady() {
    if (!mounted) return;
    final store = LibraryStore.instance;
    if (_historyListenable == null && store.isInitialized) {
      _historyListenable = store.historyListenable
        ..addListener(_onLocalDataChanged);
    }
    setState(() {});
  }

  void _onHeroGateChanged() {
    if (!mounted) return;
    if (!MidnightGate.activated.value) {
      // 关 18 立即摘掉导入库兜底条目，再按普通站重取轮播。
      setState(() {
        _heroCarouselItems = [
          for (final item in _heroCarouselItems)
            if (!item.source.startsWith('imported:')) item,
        ];
        _heroImportedWorks = const {};
      });
    }
    unawaited(_loadHeroCarousel());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible == visible) return;
    _visible = visible;
    // Muting tickers does not stop this page's pagination timer.
    // Note: .agents/notes/implemented/bug-fix/2026-09-17-persistent-data-and-web-cancellation.md
    if (!_visible) {
      _loadMoreTimer?.cancel();
      _loadMoreTimer = null;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onScroll());
    }
  }

  @override
  void dispose() {
    MusicMiniPlayerController.instance.removeListener(_onInlineTabRequest);
    VpmModuleStore.instance.hasInstalledModules.removeListener(
      _onVpmModulesPresenceChanged,
    );
    _loadMoreTimer?.cancel();
    _historyListenable?.removeListener(_onLocalDataChanged);
    HomeContinuePreferences.instance.dismissedId.removeListener(
      _onLocalDataChanged,
    );
    MidnightGate.activated.removeListener(_onHeroGateChanged);
    startupLocalDataReady.removeListener(_onStartupLocalDataReady);
    // 外部传入的控制器归壳层所有，这里不能释放。
    if (widget.scrollController == null) _scroll.dispose();
    super.dispose();
  }

  int _lastInlineTabRequest = 0;

  void _onVpmModulesPresenceChanged() {
    final has = VpmModuleStore.instance.hasInstalledModules.value;
    if (has == null || has == _hasVpmModules) return;
    if (!has) {
      // 最后一个 vpm 已卸载：关掉残留保活视图/迷你条，
      // 正停在模块档就回推荐档，顶部页签随 setState 摘掉。
      unawaited(MusicMiniPlayerController.instance.closeModule());
      final moduleIndex = homeCategories.indexWhere(
        (c) => c.label == coreModuleHomeCategoryLabel,
      );
      if (ref.read(homeProvider).tabIndex == moduleIndex) {
        _homeTabs.select(0);
      }
    }
    if (mounted) setState(() => _hasVpmModules = has);
  }

  void _onInlineTabRequest() {
    final request = MusicMiniPlayerController.instance.inlineTabRequest;
    if (request == _lastInlineTabRequest) return;
    _lastInlineTabRequest = request;
    if (!mounted || !_isModuleAreaHost) return;
    // 内嵌请求即有模块要打开：presence 还没扫到也先把
    // 顶部「模块」页签摆回来，不吞打开请求。
    if (!_hasVpmModules) setState(() => _hasVpmModules = true);
    final moduleIndex = homeCategories.indexWhere(
      (c) => c.label == coreModuleHomeCategoryLabel,
    );
    if (moduleIndex >= 0) _homeTabs.select(moduleIndex);
  }

  void _onScroll() {
    if (!mounted || !_visible) return;
    if (!_scroll.hasClients) {
      final state = ref.read(homeProvider);
      if (state.error == null && _visibleItems(state).isEmpty) _maybeLoadMore();
      return;
    }
    final position = _scroll.position;
    if (position.pixels >= position.maxScrollExtent - 600) _maybeLoadMore();
  }

  /// Short and empty pages must continue even without a user scroll event.
  void _maybeLoadMore() {
    if (!mounted || !_visible || _loadMoreTimer != null) return;
    final state = ref.read(homeProvider);
    if (state.isLoading || state.isLoadMore || !state.hasMore) return;
    _loadMoreTimer = Timer(const Duration(milliseconds: 500), () {
      _loadMoreTimer = null;
      if (mounted) _onScroll();
    });
    ref.read(homeProvider.notifier).loadMore();
  }

  /// 下拉与冷启动错误里的「重试」都走手动刷新：手动刷新会跳过续接快照，
  /// 用服务端的第一页整体替换列表（官方 `SaasClientReqType.Refresh`）。

  Future<void> _refresh() {
    unawaited(_loadHeroCarousel());
    return ref.read(homeProvider.notifier).load(manualRefresh: true);
  }

  /// 追加失败后 footer 的重试：`loadMore` 失败会把 `hasMore` 置 false，必须
  /// 让 notifier 先把游标恢复，否则重试会被「已经没有下一页」挡住。
  Future<void> _retryLoadMore() =>
      ref.read(homeProvider.notifier).retryLoadMore();

  /// 当前分类的种类：「推荐」与「全部」都会落到 `book`。
  String _kindOf(HomeState state) =>
      ref.read(homeProvider.notifier).identityOf(state.tabIndex).kind;

  List<MediaItem> _visibleItems(HomeState state) {
    final kind = _kindOf(state);
    return [
      for (final item in state.items)
        if (item.kind == kind) item,
    ];
  }

  /// 当前分类的区块，或空表示这份 `cells` 不属于这里。
  ///
  /// 归属由数据自己声明（[HomeState.cellsTabIndex]），不再靠页面猜：上游曾把
  /// `tab_index` 写死成 0 返回推荐流，于是「听书」里画出了推荐榜。请求侧已经
  /// 修好，这里再兜一道——不属于当前分类的区块一律不画，别把别人的内容
  /// 当成自己这份。
  List<HomeCell> _cellsOfCurrentTab(HomeState state) {
    final cells = state.cells;
    if (cells.isEmpty) return const [];
    final owner = state.cellsTabIndex;
    if (owner == null) return cells;
    return owner == state.tabIndex ? cells : const [];
  }

  /// 顶栏分类：固定用本地七分类（推荐/小说/短剧/影视/漫剧/漫画/听书）。
  ///
  /// 2026-10-24 用户决定回退服务端 11 项方案——服务端表没有「短剧/漫剧」，
  /// 跨媒介入口只能本地给；点击身份由 `homeProvider` 的 `usesLocalTabs`
  /// 本地表驱动，与这里的下标一一对应。
  List<HomeCategory> _categoriesOf(HomeState state) =>
      visibleHomeCategories(hasVpmModules: _hasVpmModules);

  /// 实验版首页不用顶部头像行（用户 2026-12-14 20:43 令整行删除）；
  /// 各区锁区页的头像切站行保留，正式版零变化。
  bool get _hideHeroRow =>
      (widget.hmysTestOverride ?? kHmysUi) && widget.lockedZoneLabel == '推荐';

  @override
  Widget build(BuildContext context) {
    // 核心模块区进出（用户 2026-12-23 21:20 令 vpm 当做
    // 核心模块区域）：切走模块档内嵌收起成迷你条保活
    // 不停播；市场/底栏/迷你条请求内嵌打开时自动选中
    // 顶部「模块」档。
    ref.listen(homeProvider.select((s) => s.tabIndex), (prev, next) {
      final moduleIndex = homeCategories.indexWhere(
        (c) => c.label == coreModuleHomeCategoryLabel,
      );
      if (prev == moduleIndex && next != moduleIndex) {
        MusicMiniPlayerController.instance.leaveInline();
      }
    });
    final state = ref.watch(homeProvider);
    final palette = HomePalette.of(context);
    final categories = _categoriesOf(state);
    final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
    // 全页强制深紫蓝渐变底（魔蚁主题）：内层组件靠深色主题取浅色字（与
    // 影视详情魔蚁区同款做法），墨水屏不强制、保持黑白。
    final darkPage = !palette.eink;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: MoyiPageBackground(
        child: Theme(
          data: Theme.of(
            context,
          ).copyWith(brightness: darkPage ? Brightness.dark : Brightness.light),
          child: Align(
            alignment: Alignment.topCenter,
            // 阅读宽度：手机/平板压 840（一屏三到五列，再宽眼睛就散）。
            //
            // 桌面不吃固定 1440：2560 的窗口里只占一半多，两侧各空 560dp。
            // 宽度交给窗口后，列数由 homeShelfColumns 按「一格 190dp，钳 6–9 列」
            // 反推（见 `widgets/home/home_shelf.dart`）：默认六列、全屏九列，
            // 窗口再宽只把卡片放大，不会往格子里塞更多小封面。
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth:
                    isWindowsDesktop || MediaQuery.sizeOf(context).width >= 840
                    ? double.infinity
                    : 840,
              ),
              child: SafeArea(
                bottom: false,
                // 冷启动失败不再整页替换：品牌行与分类条留在原位，错误信息进
                // feed 里滚动，用户换个分类或下拉都能继续用。
                child: RefreshIndicator(
                  color: HomePalette.accent,
                  backgroundColor: moyiSheetFillNow,
                  onRefresh: _refresh,
                  // The grid is measured once here, outside the sliver: a sliver's
                  // constraints carry the scroll offset, so measuring inside one
                  // re-ran the builder and rebuilt every visible card per frame.
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final gridWidth = constraints.maxWidth - homeGutter * 2;
                      final content = _contentSlivers(state, gridWidth);
                      // 魔蚁式大轮播的片源：推荐页取推荐流前 6 张有封面的，
                      // 其它分类不出现（那几页画自己的站目录/书架）。
                      final carouselItems = state.tabIndex == 0
                          ? _heroCarouselItems
                          : const <MediaItem>[];
                      _rememberPreviewBody(
                        state.tabIndex,
                        content,
                        gridWidth,
                        textScale,
                      );
                      return TabSwipeArea(
                        index: state.tabIndex,
                        // 锁区页横滑不切区（实验版底栏分区独立）。
                        count: widget.lockedZoneLabel == null
                            ? categories.length
                            : 1,
                        onSelect: widget.lockedZoneLabel == null
                            ? _homeTabs.select
                            : (_) {},
                        // 拖动时把邻页真正画出来：缓存过的分类直接复用上次的
                        // sliver 树，没进过的铺骨架。没有它，移开的那一侧只能
                        // 露页面底色——深色主题下就是一块黑面板。
                        previewBuilder: (target) =>
                            _buildTabPreview(target, textScale: textScale),
                        // 顶栏靠反向位移钉住，重绘边界会把它的右半截裁掉。
                        isolateChild: false,
                        child: CustomScrollView(
                          key: const Key('home_feed'),
                          controller: _scroll,
                          // 顶栏用反向位移钉在屏幕上（SwipeStationary），会被画到
                          // 视口之外。视口默认 Clip.hardEdge 只认自己的 bounds，会把
                          // 品牌行右半截和末位标签裁掉；裁剪统一交给 TabSwipeArea
                          // 外层的 ClipRect。
                          clipBehavior: Clip.none,
                          physics: const BouncingScrollPhysics(
                            parent: AlwaysScrollableScrollPhysics(),
                          ),
                          slivers: [
                            // 各锁区顶部黑底白字「返回选择页签」条
                            // 全删（用户 2026-12-14 18:27 点播区令、
                            // 18:33 扩到其他区域，演员库不用）：头像
                            // 品牌行上移顶到最上，各区分类行紧跟
                            // 品牌行、占头像行原来的位置，返回走
                            // 底栏首槽返回按钮。
                            // 影视区固定区（2026-12-09 用户令）：分类胶囊行
                            // 及以上（品牌行/顶部分类/胶卷带/分类行）全部
                            // 固定，只有下方视频网格滚动。
                            if (!_hideHeroRow)
                              if (_isFilmTab(state))
                                PinnedSliverHeader(
                                  extent: HomeHero.brandRowHeight,
                                  child: _heroChild(state.tabIndex),
                                )
                              else
                                _heroSliver(state.tabIndex),
                            // 锁区页不画顶部分区条：顶部只显本区
                            // 站点分类（下方各区分类条）。
                            if (widget.lockedZoneLabel == null)
                              SliverPersistentHeader(
                                pinned: true,
                                delegate: HomeTabBarDelegate(
                                  selectedIndex: state.tabIndex,
                                  onSelect: _homeTabs.select,
                                  categories: categories,
                                  extent: HomeTabBarDelegate.extentFor(
                                    textScale,
                                  ),
                                  dark: true,
                                  eink: palette.eink,
                                  oled: palette.oled,
                                ),
                              ),
                            // 短剧胶卷带只留短剧区（DramaPage）一条
                            // （12.72 集成去重）：首页短剧页签不再重复摆。
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '短剧')
                              _dramaCategoryStrip(),
                            // 点播（影视）锁区（用户 2026-12-14
                            // 18:27 令）：黑条删掉后头像品牌行上移
                            // 顶替，分类胶囊行放到头像行原来的位置
                            // ——紧跟品牌行、排在胶卷带之前。正式版
                            // 影视页签顺序不变（胶卷带在分类行上方）。
                            if (_isFilmTab(state) &&
                                widget.lockedZoneLabel == '影视')
                              _filmCategorySliver(),
                            // 胶片轮播带（2026-12-08 用户令）：影视区分类
                            // 导航行正上方，从右到左滚动、可见卡静音
                            // 预览播放。数据 = 当前站首页推荐前 8 张
                            // 有封面的 engine 卡；无数据整条隐藏。
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '影视')
                              PinnedSliverHeader(
                                extent: _filmSiteId == null
                                    ? 0
                                    : kFilmStripPreviewHeight,
                                child: _filmStripChild(state),
                              ),
                            // 点播（影视）锁区（用户 2026-12-14
                            // 18:28 令）：胶卷轮播与下方视频列表
                            // 之间一条美化线条分开。分类已上移到
                            // 胶卷带之前，胶卷带正下方就是视频
                            // 网格。正式版胶卷带下方是分类行，
                            // 不加线零变化。
                            if (_isFilmTab(state) &&
                                widget.lockedZoneLabel == '影视')
                              _filmStripDividerSliver(),
                            if (_isFilmTab(state) &&
                                widget.lockedZoneLabel != '影视')
                              _filmCategorySliver(),
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '小说')
                              // 单源态画当前源的分类条，合并态画合并
                              // 分类条（点一项进混排目录页）。
                              _novelSiteId != null
                                  ? _readingSiteCategoryStrip(ReadingZone.novel)
                                  : _novelCategoryStrip(),
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '听书' &&
                                _audioSiteId != null)
                              _readingSiteCategoryStrip(ReadingZone.audio),
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '漫画' &&
                                _comicSiteId != null)
                              _readingSiteCategoryStrip(ReadingZone.comic),
                            // 第 20 轮改版：原来三 tab 顶部那张「成人小说 / 漫画 /
                            // 听书」大卡片已删，改成排行榜式卡片轨道（封面 +
                            // TOP 角标 + 标题 + 热度行，点卡直达、右端「更多」
                            // 进聚合页）。聚合页本身保留。成人轨道是多源
                            // 合并态的内容，小说 / 听书 / 漫画切到单源态时
                            // 不出现（单源态只画该源自己的目录）。
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '小说' &&
                                _novelSiteId == null)
                              const AdultCardRailSliver(),
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '漫画' &&
                                _comicSiteId == null)
                              const AdultCardRailSliver(
                                type: ContentType.comic,
                              ),
                            if (state.tabIndex >= 0 &&
                                state.tabIndex < homeCategories.length &&
                                homeCategories[state.tabIndex].label == '听书' &&
                                _audioSiteId == null)
                              const AdultCardRailSliver(
                                type: ContentType.audio,
                              ),
                            // 魔蚁式大轮播：推荐页分类条下方、内容区上方，
                            // 整卡点击进当前 hero 的详情页内播（无按钮）。
                            if (state.tabIndex == 0 && carouselItems.isNotEmpty)
                              SliverToBoxAdapter(
                                child: MoyiHeroCarousel(
                                  large: _hideHeroRow,
                                  items: carouselItems,
                                  onOpen: _openItem,
                                  // 成人电影同样自动预览（2026-12-09
                                  // 用户令）：预览层不设成人开关，
                                  // 进区门禁口径不变。
                                  resolvePreview: (item) async {
                                    if (item.source.startsWith('imported:')) {
                                      final work = _heroImportedWorks[item.id];
                                      return work != null &&
                                              importedWorkPreviewable(
                                                work.playUrl,
                                              )
                                          ? FilmStripSource(work.playUrl)
                                          : null;
                                    }
                                    if (!item.source.startsWith('engine:')) {
                                      return null;
                                    }
                                    final source =
                                        await resolveSitePreviewSource(
                                          item.source.substring(
                                            'engine:'.length,
                                          ),
                                          DramaSiteItem(
                                            id: item.seriesId ?? item.id,
                                            title: item.title,
                                            cover: item.cover,
                                            remark: item.ep,
                                          ),
                                        );
                                    return source == null
                                        ? null
                                        : FilmStripSource(
                                            source.url,
                                            keyHex: source.keyHex,
                                          );
                                  },
                                ),
                              ),
                            // 全局「影视」区（用户 2026-11-05 令）：只在推荐页
                            // 顶部出现，核心里所有站点的视频、小说、漫画、听书
                            // 都在这里；成人站按修仙境界解锁，未解锁的不显示。
                            // 放在内容区之外（不进 _contentSlivers 的缓存），
                            // 跟品牌行、分类条一样属于页面级区块。
                            // 随机推荐（2026-12-08 用户令）：成人站 + 随机影视站
                            // 各抽几条混排，不露来源；点卡片走站内详情 → 播放器，
                            // 不跳转到该站点。
                            if (state.tabIndex == 0)
                              HomeShuffleFilmRail(onOpen: _openItem),
                            // 导入库作品段（2026-12-09 用户令）：演员库
                            // 导入数据库作品上首页卡片流，排影视区前
                            // （导入库优先）；18 关/未导入整段不显示。
                            if (state.tabIndex == 0)
                              HomeImportedWorksZone(gridWidth: gridWidth),
                            if (state.tabIndex == 0)
                              HomeFilmZone(gridWidth: gridWidth),
                            ...content,
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 品牌行。横滑切分类时它不跟着走：它属于「页面」，不属于「内容」。
  /// 短剧分类下品牌行副标题是短剧站点名，影视分类下是影视站点名
  /// （走影视区站表，点头像切影视站）；小说 / 听书 / 漫画分类下是
  /// 本区当前源名（单源态显示源名、合并态显示分类名，点头像切
  /// 本区源）。头像点按按源分区定版分流（决策在
  /// services/zone_source_gate.dart）：影视切影视站、短剧/推荐/
  /// 漫剧切短剧站、小说切小说源、听书切听书源、漫画切漫画源，
  /// 网盘头像弹离线面板（2026-12-12 用户令：弹窗形态与站点
  /// 列表同款，内容是离线输入框，不是站点列表；旧实现除影视
  /// 外一律弹短剧站表，在小说/听书分类下点头像弹出短剧源，
  /// 是混列根源，已摘除）。
  bool _isFilmTab(HomeState state) =>
      state.tabIndex >= 0 &&
      state.tabIndex < homeCategories.length &&
      homeCategories[state.tabIndex].label == '影视';

  SliverToBoxAdapter _heroSliver(int tabIndex) =>
      SliverToBoxAdapter(child: _heroChild(tabIndex));

  Widget _heroChild(int tabIndex) {
    final label = tabIndex >= 0 && tabIndex < homeCategories.length
        ? homeCategories[tabIndex].label
        : null;
    return SwipeStationary(
      child: HomeHero(
        key: _heroKey,
        onSearch: _openSearch,
        onRefresh: _refresh,
        // 网盘档顶栏刷新钮换刮削旋转进度（12.89 用户令）；
        // 其余分类保留刷新钮，下拉刷新仍在。
        scrapeProgressButton: label == panHomeCategoryLabel
            ? const HomeScrapeProgressButton()
            : null,
        onCategory: _openCategory,
        brandSubtitle: label == '短剧'
            ? dramaSiteById(_dramaSiteId).name
            : label == '影视'
            ? _filmSiteName
            : label == '小说'
            ? (_readingSiteNameOf(ReadingZone.novel) ?? label)
            : label == '听书'
            ? (_readingSiteNameOf(ReadingZone.audio) ?? label)
            : label == '漫画'
            ? (_readingSiteNameOf(ReadingZone.comic) ?? label)
            : label,
        onSiteTap: switch (homeAvatarSiteActionForTabLabel(label)) {
          HomeAvatarSiteAction.film => _openFilmSiteList,
          HomeAvatarSiteAction.drama => _openSiteList,
          HomeAvatarSiteAction.novel => () => _openReadingSiteList(
            ReadingZone.novel,
          ),
          HomeAvatarSiteAction.audio => () => _openReadingSiteList(
            ReadingZone.audio,
          ),
          HomeAvatarSiteAction.comic => () => _openReadingSiteList(
            ReadingZone.comic,
          ),
          HomeAvatarSiteAction.pan => () => showPanOfflineDialog(context),
          HomeAvatarSiteAction.none => null,
        },
      ),
    );
  }

  /// 短剧站点列表：只列短剧站，影视站不进（`visibleShortDramaSites`）。
  /// 点头像弹居中弹窗，站点四列网格，点一项即切换并持久化。
  /// 弹窗内分内置区 / 导入区两区（修仙版不要插件系统），区内全是短剧组；
  /// 长按删/藏（导入站真删、内置站隐藏），删/藏了当前站就回落到首站。
  /// [landOnSiteIds] 是刚导入的新站 id（导入流重开时传）：表里
  /// 第一个命中的新站决定打开的区与滚动定位；平时不传。
  Future<void> _openSiteList({List<String> landOnSiteIds = const []}) async {
    // 同影视弹窗：先装载就绪＋对账，再算短剧站表。
    // 装载最多等 3 秒（2026-11-30 站点打不开）：包内站点库要解析
    // 45MB 转储再落 588 份代码，真机首启几十秒；干等会让「站源」
    // 弹窗看着像点不开。超时先拿名单（roster 直读兜底）出弹窗，
    // 装载在后台继续，点站时由登记表那侧再等一程。
    _kickSiteLibraryBackground();
    final sites = _shortDramaPickerSites();
    final builtinIds = {for (final site in allDramaSites) site.id};
    SiteGridZone zoneFor(String siteId) {
      // 插件站登记进了短剧站表（allDramaSites），按登记 kind 改判
      // 插件区，不能跟着站表误判内置区。
      final row = SourceRegistry.instance.customById(siteId);
      if (row != null && siteDisplayZoneOfEntry(row) == 'plugin') {
        return SiteGridZone.plugin;
      }
      return builtinIds.contains(siteId)
          ? SiteGridZone.builtin
          : SiteGridZone.import;
    }

    final entries = <SiteGridEntry>[
      for (final site in sites)
        (
          id: site.id,
          name: site.name,
          zone: zoneFor(site.id),
          group: SiteGridGroup.shortDrama,
        ),
    ];
    SiteGridEntry? landing;
    for (final id in landOnSiteIds) {
      landing = entries.where((entry) => entry.id == id).firstOrNull;
      if (landing != null) break;
    }
    // 源分区定版（2026-12-01）：可切换的短剧站为 0、或只有当前
    // 在用这一个时不弹空列表，但明示原因不许点了没反应。
    if (!shouldOpenZoneSourcePicker(entries.length)) {
      await _fallBackDramaSiteIfHidden();
      _showZonePickerHint(
        zoneSourcePickerUnavailableHint(
          zoneLabel: '短剧',
          switchableCount: entries.length,
          currentSiteName: entries.firstOrNull?.name,
        ),
      );
      return;
    }
    final picked = await showSiteGridDialog(
      context: context,
      onCrawlSite: (entry) => openWhosCrawlForSite(context, entry),
      sites: entries,
      selectedId: _dramaSiteId,
      initialZone: landing?.zone ?? zoneFor(_dramaSiteId),
      focusSiteId: landing?.id,
      enablePluginZone: true,
      idjTypes: const {'shortdrama'},
      onDeleteSite: deleteSiteGridEntry,
      onImport: _importSitesThenReopenDramaList,
      entriesRefresher: () {
        final builtinIds = {for (final site in allDramaSites) site.id};
        return [
          for (final site in _shortDramaPickerSites())
            (
              id: site.id,
              name: site.name,
              zone:
                  SourceRegistry.instance.customById(site.id) != null &&
                      siteDisplayZoneOfEntry(
                            SourceRegistry.instance.customById(site.id)!,
                          ) ==
                          'plugin'
                  ? SiteGridZone.plugin
                  : builtinIds.contains(site.id)
                  ? SiteGridZone.builtin
                  : SiteGridZone.import,
              group: SiteGridGroup.shortDrama,
            ),
        ];
      },
      // 站点透视（C1）：片库 / 影视 / 短剧选站弹窗启用站内封面。
      thumbCache: SiteThumbCache.instance,
      thumbFetcher: fetchSiteHomeCover,
    );
    if (!mounted) return;
    if (picked == null) {
      // 弹窗里删/藏了当前站：当前站不在可见表里就回落到首站，别留野 id。
      await _fallBackDramaSiteIfHidden();
      return;
    }
    await DramaSitePreferences.save(picked);
    if (mounted) {
      setState(() {
        _dramaSiteId = picked;
        _dramaCategoryId = dramaSiteById(picked).categories.first.id;
        _engineCategories = null;
        _engineCategoriesSiteId = '';
      });
    }
  }

  /// 当前短剧站已不在可见表里（弹窗里删/藏、或没弹列表前表已变）
  /// 时回落到可见表首站并持久化；还在表里就不动。
  Future<void> _fallBackDramaSiteIfHidden() async {
    final fresh = _shortDramaPickerSites();
    final resolved = resolveCurrentSiteId(_dramaSiteId, [
      for (final site in fresh) site.id,
    ]);
    if (resolved == null || resolved == _dramaSiteId) return;
    await DramaSitePreferences.save(resolved);
    if (!mounted) return;
    setState(() {
      _dramaSiteId = resolved;
      _dramaCategoryId = dramaSiteById(resolved).categories.first.id;
      _engineCategories = null;
      _engineCategoriesSiteId = '';
    });
  }

  /// 短剧区切换弹窗的站表（与 [_openSiteList] 同一份过滤）：只列短剧站，
  /// legado 导入站须有探索页（`hasExplore`）才进。
  List<DramaSite> _shortDramaPickerSites() {
    return SourceRegistry.instance
        .visibleShortDramaSites(types: {ContentType.video, ContentType.mixed})
        .where((site) {
          final entry = SourceRegistry.instance.customById(site.id);
          if (entry?.kind != SourceKind.legadoImport) return true;
          return entry!.extra['hasExplore'] == true;
        })
        .toList();
  }

  /// 短剧站点的分类条：放在分类条下方、内容上方，只在短剧分类下出现。
  /// 分类随站点变化：原站是番茄频道，红果、HGTV、红果镜像用各自的实测分类，
  /// 其余站的分类尚未实测映射前只显示全部，不编造。
  /// 引擎导入站的分类从蜘蛛 class 列表动态取，取到后替换全部。
  Widget _dramaCategoryStrip() {
    final site = dramaSiteById(_dramaSiteId);
    if (_engineCategoriesSiteId != _dramaSiteId || _engineCategories == null) {
      _refreshEngineCategories(_dramaSiteId);
    }
    final categories =
        (_engineCategories != null && _engineCategoriesSiteId == _dramaSiteId)
        ? _engineCategories!
        : site.categories;
    return SliverToBoxAdapter(
      child: SizedBox(
        height: 36,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          children: [
            for (final category in categories)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: GestureDetector(
                  onTap: () => setState(() => _dramaCategoryId = category.id),
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      gradient: category.id == _dramaCategoryId
                          ? moyiSelectedGradient
                          : null,
                      color: category.id == _dramaCategoryId
                          ? null
                          : moyiDarkCardFill,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      category.displayName,
                      style: TextStyle(
                        fontSize: 12,
                        color: category.id == _dramaCategoryId
                            ? Colors.white
                            : moyiBodyOnDark,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 影视站点的分类条：放在分类条下方、内容上方，只在影视分类下出现。
  /// 分类随站点变化（客户端分类优先，取不到退回站点登记的分类）；
  /// 点一项切分类，网格即换内容。分类还在取时先占 36 高防版式跳动。
  ///
  /// 分类多时不再让你一路横滑（海阔规则站的 class_name 动辄几十上百
  /// 个，横向滑着找等于找不着）：前 [inlineMax] 个照旧排成一行，末尾
  /// 一颗「全部分类 N」弹出四列网格一次摊开——与演员库一级分类弹窗
  /// 同一套口径（用户 2026-12-06 令）。分类少的站维持原样，不硬塞
  /// 一颗多余的按钮。
  /// 影视区排名胶卷带：分类胶囊行正上方，当前站热门/排名作品
  /// 卡自取数（见 FilmSiteStrip）。旧实现从书城流筛 engine 卡
  /// 恒为空、整条被隐藏（12.70 真机不见胶卷带定根）。
  Widget _filmStripChild(HomeState state) {
    final siteId = _filmSiteId;
    if (siteId == null) return const SizedBox.shrink();
    return FilmSiteStrip(
      key: ValueKey('film-site-strip-$siteId'),
      siteId: siteId,
      categoryId: _filmCategoryId,
    );
  }

  /// 影视分类胶囊行 sliver：正式版排胶卷带下方，点播锁区排
  /// 品牌行正下方（头像行原位），两处共用同一行不分叉。
  Widget _filmCategorySliver() => PinnedSliverHeader(
    extent: _filmCategoryExtent(),
    child: KeyedSubtree(
      key: const Key('film_category_row'),
      child: _filmCategoryChild(),
    ),
  );

  /// 胶卷轮播与视频列表之间的美化分隔线（点播锁区，用户
  /// 2026-12-14 18:28 令）：金色渐变细线两端淡出、中央一颗
  /// 小菱形，跟品牌行金字同色系；随固定区常驻，视频网格在
  /// 线下方滚动，分界不跟着滚走。
  Widget _filmStripDividerSliver() => PinnedSliverHeader(
    extent: 18,
    child: KeyedSubtree(
      key: const Key('film_strip_divider'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            Expanded(child: _filmStripDividerLine(toCenter: true)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Transform.rotate(
                angle: math.pi / 4,
                child: Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: moyiGold,
                    borderRadius: BorderRadius.circular(1.5),
                  ),
                ),
              ),
            ),
            Expanded(child: _filmStripDividerLine(toCenter: false)),
          ],
        ),
      ),
    ),
  );

  Widget _filmStripDividerLine({required bool toCenter}) => Container(
    height: 1.2,
    decoration: BoxDecoration(
      gradient: LinearGradient(
        colors: toCenter
            ? [moyiGold.withValues(alpha: 0), moyiGold.withValues(alpha: 0.85)]
            : [moyiGold.withValues(alpha: 0.85), moyiGold.withValues(alpha: 0)],
      ),
    ),
  );

  double _filmCategoryExtent() {
    if (_filmSiteId == null) return 0;
    final categories = _filmCategories;
    if (categories != null && categories.isEmpty) return 0;
    return 48;
  }

  Widget _filmCategoryChild() {
    final siteId = _filmSiteId;
    if (siteId == null) return const SizedBox.shrink();
    if (_filmCategoriesSiteId != siteId) {
      _refreshFilmCategories(siteId);
    } else if (_filmCategories == null) {
      // 同站分类取失败后也要能重试（旧逻辑只在换站时重试，
      // 分类条空白到底）；30 秒冷却防 build 风暴。
      final now = DateTime.now();
      if (_filmCategoriesRetryAt == null ||
          now.difference(_filmCategoriesRetryAt!) >
              const Duration(seconds: 30)) {
        _filmCategoriesRetryAt = now;
        _refreshFilmCategories(siteId);
      }
    }
    final categories = _filmCategories;
    if (categories == null) {
      return const SizedBox(height: 48);
    }
    if (categories.isEmpty) return const SizedBox.shrink();
    const inlineMax = 9;
    final overflow = categories.length > inlineMax + 2;
    var inline = categories;
    if (overflow) {
      inline = categories.take(inlineMax).toList();
      // 当前选中的分类必须留在这一行里，否则高亮项被折进弹窗，
      // 用户看不出自己在哪个分类（横排看不出状态＝版式说谎）。
      if (!inline.any((category) => category.id == _filmCategoryId)) {
        final selected = categories
            .where((category) => category.id == _filmCategoryId)
            .firstOrNull;
        if (selected != null) inline = [...inline, selected];
      }
    }
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
        children: [
          for (final category in inline) _filmCategoryChip(category),
          if (overflow)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                key: const ValueKey('film-category-all-button'),
                onTap: () => _openFilmCategoryPicker(categories),
                child: Container(
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: moyiBodyOnDark.withValues(alpha: 0.35),
                    ),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    '全部分类 ${categories.length}',
                    style: TextStyle(fontSize: 12, color: moyiBodyOnDark),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 切分类网格回顶（固定区不动）；分页追加不走这里、不回顶。
  void _selectFilmCategory(String id) {
    setState(() => _filmCategoryId = id);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// 分类条上的一颗：选中态走品红渐变，与短剧条同款。
  Widget _filmCategoryChip(DramaSiteCategory category) {
    final selected = category.id == _filmCategoryId;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        key: ValueKey('film-category-${category.id}'),
        onTap: () => _selectFilmCategory(category.id),
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            gradient: selected ? moyiSelectedGradient : null,
            color: selected ? null : moyiDarkCardFill,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            category.displayName,
            style: TextStyle(
              fontSize: 12,
              color: selected ? Colors.white : moyiBodyOnDark,
            ),
          ),
        ),
      ),
    );
  }

  /// 全部分类弹窗：四列网格一次摊开，点一格直接切分类并收起。
  Future<void> _openFilmCategoryPicker(
    List<DramaSiteCategory> categories,
  ) async {
    final picked = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final media = MediaQuery.of(dialogContext);
        return Dialog(
          backgroundColor: Theme.of(dialogContext).colorScheme.surface,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 36,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 460,
              maxHeight: media.size.height * 0.72,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '选择分类',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('film-category-close'),
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: () => Navigator.of(dialogContext).pop(),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: GridView.count(
                      key: const ValueKey('film-category-grid'),
                      crossAxisCount: 4,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      childAspectRatio: 2.1,
                      children: [
                        for (final category in categories)
                          _filmCategoryCell(dialogContext, category),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted || picked == null || picked == _filmCategoryId) return;
    _selectFilmCategory(picked);
  }

  /// 弹窗里一格：当前分类高亮，点了带分类 id 关窗。
  Widget _filmCategoryCell(
    BuildContext dialogContext,
    DramaSiteCategory category,
  ) {
    final scheme = Theme.of(dialogContext).colorScheme;
    final selected = category.id == _filmCategoryId;
    return OutlinedButton(
      key: ValueKey('film-category-cell-${category.id}'),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        backgroundColor: selected
            ? scheme.primary.withValues(alpha: 0.16)
            : null,
        side: BorderSide(
          color: selected ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      onPressed: () => Navigator.of(dialogContext).pop(category.id),
      child: Text(
        category.displayName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12),
      ),
    );
  }

  /// 小说区合并分类条：放在分类条下方、内容上方，只在小说分类下出现。
  /// 分类是一般小说核心站按名合并的（与短剧条同款式，点一项进混排目录页，
  /// 不在原地过滤）；取不到时不出现，加载中先占 36 高防版式跳动。
  Widget _novelCategoryStrip() {
    if (_novelCategories == null) {
      unawaited(_refreshNovelCategories());
      return const SliverToBoxAdapter(child: SizedBox(height: 36));
    }
    final categories = _novelCategories!;
    if (categories.isEmpty) return const SliverToBoxAdapter();
    return SliverToBoxAdapter(
      child: SizedBox(
        height: 36,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          children: [
            for (final category in categories)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: GestureDetector(
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => CoreNovelCategoryPage(category: category),
                    ),
                  ),
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: moyiDarkCardFill,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      category.name,
                      style: TextStyle(fontSize: 12, color: moyiBodyOnDark),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 单源态的分类条：小说 / 听书 / 漫画分类切到单源态时出现，画
  /// 当前源自己的分类（与影视站分类条同款式、同交互：点一项原地
  /// 过滤，不跳页）；取不到分类时先占 36 高防版式跳动。
  Widget _readingSiteCategoryStrip(ReadingZone zone) {
    final siteId = _readingSiteIdOf(zone);
    if (siteId == null) return const SliverToBoxAdapter();
    final categoriesSiteId = switch (zone) {
      ReadingZone.novel => _novelSiteCategoriesSiteId,
      ReadingZone.audio => _audioSiteCategoriesSiteId,
      ReadingZone.comic => _comicSiteCategoriesSiteId,
    };
    if (categoriesSiteId != siteId) {
      _refreshReadingSiteCategories(zone, siteId);
    }
    final categories = switch (zone) {
      ReadingZone.novel => _novelSiteCategories,
      ReadingZone.audio => _audioSiteCategories,
      ReadingZone.comic => _comicSiteCategories,
    };
    if (categories == null) {
      return const SliverToBoxAdapter(child: SizedBox(height: 36));
    }
    if (categories.isEmpty) return const SliverToBoxAdapter();
    final selectedId = _readingSiteCategoryIdOf(zone);
    return SliverToBoxAdapter(
      child: SizedBox(
        height: 36,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          children: [
            for (final category in categories)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: GestureDetector(
                  onTap: () => setState(() {
                    switch (zone) {
                      case ReadingZone.novel:
                        _novelSiteCategoryId = category.id;
                      case ReadingZone.audio:
                        _audioSiteCategoryId = category.id;
                      case ReadingZone.comic:
                        _comicSiteCategoryId = category.id;
                    }
                  }),
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      gradient: category.id == selectedId
                          ? moyiSelectedGradient
                          : null,
                      color: category.id == selectedId
                          ? null
                          : moyiDarkCardFill,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      category.displayName,
                      style: TextStyle(
                        fontSize: 12,
                        color: category.id == selectedId
                            ? Colors.white
                            : moyiBodyOnDark,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 记下当前分类这一帧的内容 slivers，供横滑时预渲染邻页。
  void _rememberPreviewBody(
    int tabIndex,
    List<Widget> slivers,
    double gridWidth,
    double textScale,
  ) {
    if (_previewGridWidth != gridWidth || _previewTextScale != textScale) {
      _previewBodies.clear();
      _previewGridWidth = gridWidth;
      _previewTextScale = textScale;
    }
    _previewBodies[tabIndex] = slivers;
  }

  /// 横滑时「正在进来」的那一页。
  ///
  /// 只铺内容区（品牌行、分类条由当前页的 [SwipeStationary] 钉住），并用
  /// [_previewContentTop] 对齐到切换后内容所在的第一行——新分类从自己的
  /// 第一行开始显示，与 [HomeTabSwitch] 的落点一致。没进过的分类铺骨架，
  /// 至少不是一块底色。
  Widget _buildTabPreview(int target, {required double textScale}) {
    if (target < 0 || target >= homeCategories.length) {
      return const SizedBox.shrink();
    }
    // 核心模块区预览不复用缓存 sliver（内嵌 PlatformView 不能
    // 两处同挂），横滑进来先显占位，落定后内嵌展开。
    if (homeCategories[target].label == coreModuleHomeCategoryLabel) {
      return MoyiPageBackground(
        child: CustomScrollView(
          physics: const NeverScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(
              child: SizedBox(height: _previewContentTop(textScale)),
            ),
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text('模块', style: TextStyle(color: Colors.white)),
              ),
            ),
          ],
        ),
      );
    }
    final body = _previewBodies[target];
    return MoyiPageBackground(
      child: CustomScrollView(
        physics: const NeverScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(
            child: SizedBox(height: _previewContentTop(textScale)),
          ),
          if (body != null)
            ...body
          else
            const SliverToBoxAdapter(child: HomeSkeleton()),
        ],
      ),
    );
  }

  /// 切到邻页后，内容区第一行在屏幕上的 y。
  ///
  /// 顶栏高度 + 分类条高度 - 落点。落点与 [HomeTabSwitch] 一致：滚过顶栏
  /// 就停在顶栏高度（分类条吸顶），否则原地不动。
  double _previewContentTop(double textScale) {
    final hero = _heroKey.currentContext?.size?.height ?? 0;
    final bar = HomeTabBarDelegate.extentFor(textScale);
    final pixels = _scroll.hasClients ? _scroll.position.pixels : 0.0;
    final landing = pixels > hero ? hero : pixels;
    return math.max(bar, hero + bar - landing);
  }

  List<Widget> _contentSlivers(HomeState state, double gridWidth) {
    // 网盘档：不画书城流与其余分类的内容，内容区直接渲染网盘
    // 多媒体主体（海报墙浏览已登录网盘，对齐主聊魔蚁多媒体网盘；
    // 登录/凭证/上传/离线管理仍在 CloudDriveScreen，从主体里的
    // 「管理」按钮与未登录空态进入）。主体自带内部滚动（网格），
    // 用 SliverFillRemaining 给它剩余视口高度，不套娃滚动。
    // 核心模块区：不画书城流，内容区直接内嵌 vpm 模块
    // （进模块不跳转页面）；宿主实例含锁「推荐」的首页
    // 页签，其余锁区页不内嵌。
    if (_isModuleAreaHost &&
        _hasVpmModules &&
        state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == coreModuleHomeCategoryLabel) {
      return [
        SliverFillRemaining(
          hasScrollBody: true,
          child: CoreModuleAreaView(onLeaveTab: () => _homeTabs.select(0)),
        ),
      ];
    }
    if (state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == panHomeCategoryLabel) {
      return const [
        SliverFillRemaining(hasScrollBody: true, child: CloudMultimediaBody()),
      ];
    }
    // 小说 / 听书 / 漫画单源态：本区选了具体源时不画书城流，改画
    // 该源自己的目录网格（分类条在上方按源切换），与影视页画当前
    // 影视站目录同一路；合并态（没选源）照旧走下面的书城流。
    if (state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == '小说' &&
        _novelSiteId != null) {
      return [
        ReadingSiteGrid(
          key: ValueKey('novel-site-$_novelSiteId-$_novelSiteCategoryId'),
          siteId: _novelSiteId!,
          zone: ReadingZone.novel,
          categoryId: _novelSiteCategoryId,
          gridWidth: gridWidth,
        ),
        _bottomSpacer(context),
      ];
    }
    if (state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == '听书' &&
        _audioSiteId != null) {
      return [
        ReadingSiteGrid(
          key: ValueKey('audio-site-$_audioSiteId-$_audioSiteCategoryId'),
          siteId: _audioSiteId!,
          zone: ReadingZone.audio,
          categoryId: _audioSiteCategoryId,
          gridWidth: gridWidth,
        ),
        _bottomSpacer(context),
      ];
    }
    if (state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == '漫画' &&
        _comicSiteId != null) {
      return [
        ReadingSiteGrid(
          key: ValueKey('comic-site-$_comicSiteId-$_comicSiteCategoryId'),
          siteId: _comicSiteId!,
          zone: ReadingZone.comic,
          categoryId: _comicSiteCategoryId,
          gridWidth: gridWidth,
        ),
        _bottomSpacer(context),
      ];
    }
    // 选了有取数客户端的外站时，短剧页不再画原站首页流，改画该站列表；
    // 原站与未接通的站照旧走下面的原站流。
    if (state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == '短剧' &&
        SourceRegistry.instance.hasDramaContentClient(_dramaSiteId)) {
      return [
        DramaSiteGrid(
          key: ValueKey('drama-site-$_dramaSiteId-$_dramaCategoryId'),
          siteId: _dramaSiteId,
          categoryId: _dramaCategoryId,
          gridWidth: gridWidth,
          // 顶部已有短剧分类条，筛选区不再重复摆一级分类行。
          showCategoryRow: false,
          // 短剧区按站 24 小时缓存（2026-12-14 用户令）。
          sectionCacheScope: 'drama',
        ),
        _bottomSpacer(context),
      ];
    }
    // 影视页：不画书城流，改画当前影视站的目录网格（与底部导航影视区
    // 同一路：站表、分类、卡片点开都走现有影视详情链路）。站选择还在
    // 读时先给加载态；一个已解锁站都没有时给空态（去站源管理加站）。
    if (state.tabIndex >= 0 &&
        state.tabIndex < homeCategories.length &&
        homeCategories[state.tabIndex].label == '影视') {
      if (_filmSiteLoading) {
        return const [SliverToBoxAdapter(child: HomeFeedLoading())];
      }
      final filmSiteId = _filmSiteId;
      if (filmSiteId == null) {
        return [
          SliverFillRemaining(
            hasScrollBody: false,
            child: HomeFeedEmpty(
              title: '暂无影视站源',
              message:
                  '核心影视站见影视区；要加站去站源管理添加 MacCMS 站点，'
                  '或导入 Python / Jar / JS 蜘蛛。',
              actionLabel: '重新加载',
              onRefresh: () => _loadFilmSite(),
            ),
          ),
        ];
      }
      return [
        DramaSiteGrid(
          key: ValueKey('film-site-$filmSiteId-$_filmCategoryId'),
          siteId: filmSiteId,
          categoryId: _filmCategoryId,
          gridWidth: gridWidth,
          // 顶部已有影视分类条，筛选区不再重复摆一级分类行。
          showCategoryRow: false,
          // 影视区按站 24 小时缓存（2026-12-14 用户令）。
          sectionCacheScope: 'film',
        ),
        _bottomSpacer(context),
      ];
    }
    if (state.error != null &&
        state.items.isEmpty &&
        _cellsOfCurrentTab(state).isEmpty) {
      return [
        SliverToBoxAdapter(
          child: HomeFeedError(
            headline: '故事还在路上',
            message: '暂时无法加载推荐，稍后再试一次。',
            detail: state.error!,
            onRetry: _refresh,
          ),
        ),
      ];
    }

    final items = _visibleItems(state);
    if (items.isNotEmpty) _hadContent = true;
    final now = _readingNow(state);
    final lead = now?.item;
    final blockBody = _blockBodySlivers(
      state,
      gridWidth,
      kind: _kindOf(state),
      lead: lead,
    );
    _logShape(state, blockBody != null);

    // 短页要能自己续上：没有滚动事件时，也让页面在布局后检查一次是否
    // 已经到底（内容不足一屏时 `maxScrollExtent` 为 0）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _onScroll();
    });
    if (blockBody != null) {
      return [
        if (now != null) _continueRow(now),
        ...blockBody,
        _footer(state),
        _bottomSpacer(context),
      ];
    }
    if (items.isNotEmpty) {
      return [
        if (now != null) _continueRow(now),
        ..._fallbackGrid(state, items, gridWidth, lead: lead),
        _footer(state),
        _bottomSpacer(context),
      ];
    }
    if (state.isLoading || state.hasMore) {
      if (!state.isLoading) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _maybeLoadMore());
      }
      // `alx.xml` points its `SkeletonLayout` at `cmc`, so a cold first load
      // paints the skeleton rather than a spinner. 切分类不是冷启动：满屏脉冲
      // 骨架 + 顶栏被带回来，正是「整页重新加载」的观感，用轻量提示代替。
      if (_hadContent) {
        return const [SliverToBoxAdapter(child: HomeFeedLoading())];
      }
      return const [SliverToBoxAdapter(child: HomeSkeleton())];
    }
    return [
      SliverFillRemaining(
        hasScrollBody: false,
        child: HomeFeedEmpty(
          title: '暂无内容',
          message: '换个分类，或刷新发现新故事',
          actionLabel: '刷新推荐',
          onRefresh: _refresh,
        ),
      ),
    ];
  }

  /// 「继续阅读」显示哪一本：只在推荐页、有阅读史、且这一本没被关掉时出现。
  ReadingNow? _readingNow(HomeState state) {
    if (state.tabIndex != 0) return null;
    final now = latestReadingNow();
    if (now == null) return null;
    return HomeContinuePreferences.instance.isDismissed(now.item) ? null : now;
  }

  Widget _continueRow(ReadingNow now) => SliverToBoxAdapter(
    child: HomeContinueRow(
      now: now,
      onOpen: () => _resumeItem(now.item),
      onDismiss: () => HomeContinuePreferences.instance.dismiss(now.item),
    ),
  );

  void _logShape(HomeState state, bool blocks) {
    // 设备日志：分类页到底画的是区块还是卡片网格、画了多少张。听书出问题时
    // 这一行直接说明它被画成了哪一种版式。
    final shape = blocks
        ? 'blocks tab=${state.tabIndex} '
              'cells=${describeHomeCells(_cellsOfCurrentTab(state))}'
        : 'grid tab=${state.tabIndex} items=${_visibleItems(state).length}';
    if (shape == _loggedShape) return;
    _loggedShape = shape;
    AppLog.d('home', '渲染 $shape');
  }

  /// The block pipeline's content slivers, reused verbatim while they still
  /// describe the same cells, width, text scale and lead book.
  List<Widget>? _blockBodySlivers(
    HomeState state,
    double gridWidth, {
    required String kind,
    required MediaItem? lead,
  }) {
    // 每个书城分类都渲染自己那份 `cell_data`（官方 `m0` 对 `tab_type` 一视
    // 同仁地建区块），所以这里不再只放行「推荐」。没带区块的分类照旧落到
    // 下面的兜底网格，不会被空掉。
    final cells = _cellsOfCurrentTab(state);
    if (cells.isEmpty) return null;
    registerDefaultHomeCells(
      onOpenRankBoard: _openRanks,
      loadBoard: _loadRankPreview,
    );

    final scaler = MediaQuery.textScalerOf(context);
    final titleScale = scaler.scale(15);
    final metaScale = scaler.scale(11);
    final leadKey = lead == null ? null : '${lead.kind}:${lead.id}';
    final cached = _blocksBody;
    if (cached != null &&
        identical(_blocksCells, cells) &&
        _blocksTabIndex == state.tabIndex &&
        _blocksLeadKey == leadKey &&
        _blocksWidth == gridWidth &&
        _blocksTitleScale == titleScale &&
        _blocksMetaScale == metaScale) {
      return cached;
    }
    _blocksCells = cells;
    _blocksTabIndex = state.tabIndex;
    _blocksLeadKey = leadKey;
    _blocksWidth = gridWidth;
    _blocksTitleScale = titleScale;
    _blocksMetaScale = metaScale;

    final slivers = <Widget>[];
    final entries = <MediaItem>[];
    final seen = <String>{};
    var rendered = false;
    for (final cell in cells) {
      // 只有真拿到 widget 才算处理过。handles() 为真但 build() 返回 null 时
      // 要落到 card 分支，否则这个块会被静默跳过。
      final custom = HomeCellRenderers.handles(cell.showType)
          ? HomeCellRenderers.build(context, cell, onOpen: _openItem)
          : null;
      if (custom != null) {
        slivers.add(SliverToBoxAdapter(child: custom));
        rendered = true;
        continue;
      }
      if (!isHomeGridBlock(cell)) continue;
      for (final item in homeCellEntries(cell)) {
        // 以书为主：推荐页的卡片流里混着短剧、漫画和听书，这里只留当前
        // 分类的书；其余媒介在自己的分类里出现。
        if (item.kind != kind) continue;
        final key = '${item.kind}:${item.id}';
        // 主视觉已经在上面独占一张卡，网格里不再重复。
        if (key == leadKey || !seen.add(key)) continue;
        entries.add(item);
      }
    }
    if (entries.isNotEmpty) {
      // 多个卡片流合并成一个网格：推荐页按魔蚁式拆成「热播推荐 / 猜你想看」
      // 两段（前 6 张热播、其余猜你想看），其它分类仍是一个以分类名命名的
      // 段落；块与块之间的边界对读书的人没有意义。
      if (state.tabIndex == 0) {
        slivers.addAll(_moyiSections(entries, gridWidth));
      } else {
        slivers.add(
          SliverToBoxAdapter(
            child: HomeSectionHeader(title: _gridTitle(state)),
          ),
        );
        slivers.add(_gridBody(entries, gridWidth));
      }
      rendered = true;
    }
    if (!rendered) {
      // 这份 `cells` 一个块都没画出来（听书的 337、老后端的未知类型…）：
      // **必须把缓存清掉**。`_blocksCells` 已经在上面改成了这份列表，
      // 若把 `_blocksBody`（上上个分类建的那套 widget）留着，下一次带着
      // **同一份列表实例**的重建就会命中缓存、把上一个分类的排行榜画到
      // 当前分类上——真机上「听书第二次加载变成推荐」就是这么来的。
      _blocksBody = null;
      _blocksCells = null;
      _blocksTabIndex = null;
      _blocksLeadKey = null;
      _blocksWidth = null;
      _blocksTitleScale = null;
      _blocksMetaScale = null;
      return null;
    }
    return _blocksBody = slivers;
  }

  /// 兜底：上游没给区块时，把当前分类的条目排成同一个书架网格。
  List<Widget> _fallbackGrid(
    HomeState state,
    List<MediaItem> items,
    double gridWidth, {
    required MediaItem? lead,
  }) {
    final leadKey = lead == null ? null : '${lead.kind}:${lead.id}';
    final entries = [
      for (final item in items)
        if ('${item.kind}:${item.id}' != leadKey) item,
    ];
    if (entries.isEmpty) return const [];
    final scaler = MediaQuery.textScalerOf(context);
    final titleScale = scaler.scale(15);
    final metaScale = scaler.scale(11);
    // 推荐页的兜底网格同样走魔蚁式两段（热播推荐 / 猜你想看），
    // 缓存与普通网格同一套失效条件。
    if (state.tabIndex == 0) {
      final cached = _moyiSlivers;
      if (cached != null &&
          identical(_gridItems, state.items) &&
          _gridTabIndex == state.tabIndex &&
          _gridWidth == gridWidth &&
          _gridTitleScale == titleScale &&
          _gridMetaScale == metaScale) {
        return cached;
      }
      _gridItems = state.items;
      _gridTabIndex = state.tabIndex;
      _gridWidth = gridWidth;
      _gridTitleScale = titleScale;
      _gridMetaScale = metaScale;
      return _moyiSlivers = _moyiSections(entries, gridWidth);
    }
    final cached = _gridSliver;
    if (cached != null &&
        identical(_gridItems, state.items) &&
        _gridTabIndex == state.tabIndex &&
        _gridWidth == gridWidth &&
        _gridTitleScale == titleScale &&
        _gridMetaScale == metaScale) {
      return [
        SliverToBoxAdapter(child: HomeSectionHeader(title: _gridTitle(state))),
        cached,
      ];
    }
    _gridItems = state.items;
    _gridTabIndex = state.tabIndex;
    _gridWidth = gridWidth;
    _gridTitleScale = titleScale;
    _gridMetaScale = metaScale;
    final sliver = _gridBody(entries, gridWidth);
    return [
      SliverToBoxAdapter(child: HomeSectionHeader(title: _gridTitle(state))),
      _gridSliver = sliver,
    ];
  }

  /// One book grid: cover, title, one meta line, nothing else.
  Widget _gridBody(List<MediaItem> entries, double gridWidth) {
    final cardWidth = homeShelfCardWidth(context, gridWidth);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: homeGutter),
      sliver: SliverGrid(
        gridDelegate: homeShelfDelegate(context, gridWidth),
        delegate: SliverChildBuilderDelegate((context, index) {
          final item = entries[index];
          final key = '${item.kind}:${item.id}';
          return HomeEntrance(
            key: ValueKey(key),
            index: index,
            // Only the first appearance of an item animates; see HomeEntrance.
            animate: _entered.add(key),
            child: HomeMediaCard(
              item: item,
              coverWidth: cardWidth,
              onTap: () => _openItem(item),
            ),
          );
        }, childCount: entries.length),
      ),
    );
  }

  /// 魔蚁式两段网格（推荐页专用）：「热播推荐」取推荐流前
  /// [moyiHotSectionCount] 张、段头右端「全部 >」进频道分类页；
  /// 「猜你想看」取其余，余下不足一张时该段不出现。
  /// 数据仍是推荐流本身，不编假数据、不换一批乱序。
  List<Widget> _moyiSections(List<MediaItem> entries, double gridWidth) {
    final hot = entries.take(moyiHotSectionCount).toList();
    final rest = entries.skip(moyiHotSectionCount).toList();
    return [
      SliverToBoxAdapter(
        child: MoyiSectionHeader(
          title: '热播推荐',
          actionLabel: '全部',
          onAction: _openCategory,
        ),
      ),
      _moyiGrid(hot, gridWidth),
      if (rest.isNotEmpty) ...[
        const SliverToBoxAdapter(child: MoyiSectionHeader(title: '猜你想看')),
        _moyiGrid(rest, gridWidth),
      ],
    ];
  }

  /// 魔蚁式 3 列卡片网格：圆角 + 紫色描边 + 有 HD 才标的角标
  /// （见 [MoyiMediaCard]），标题叠在封面底部。
  Widget _moyiGrid(List<MediaItem> entries, double gridWidth) {
    final cardWidth = homeShelfCardWidth(context, gridWidth);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: homeGutter),
      sliver: SliverGrid(
        gridDelegate: moyiGridDelegate(context, gridWidth),
        delegate: SliverChildBuilderDelegate((context, index) {
          final item = entries[index];
          final key = '${item.kind}:${item.id}';
          return HomeEntrance(
            key: ValueKey(key),
            index: index,
            // Only the first appearance of an item animates; see HomeEntrance.
            animate: _entered.add(key),
            child: MoyiMediaCard(
              item: item,
              coverWidth: cardWidth,
              onTap: () => _openItem(item),
            ),
          );
        }, childCount: entries.length),
      ),
    );
  }

  /// 非推荐页的段落名就是分类名；推荐页不用它，推荐页是魔蚁式
  /// 「热播推荐 / 猜你想看」两段（见 [_moyiSections]）。
  String _gridTitle(HomeState state) {
    return ref.read(homeProvider.notifier).identityOf(state.tabIndex).name;
  }

  /// 流尾三态：加载中 / 追加失败可重试 / 已到底。
  Widget _footer(HomeState state) {
    if (state.isLoadMore) {
      return SliverToBoxAdapter(
        child: HomeStreamFooter.loading(onRetry: _retryLoadMore),
      );
    }
    if (state.error != null) {
      return SliverToBoxAdapter(
        child: HomeStreamFooter.retry(
          onRetry: _retryLoadMore,
          message: state.error,
        ),
      );
    }
    if (!state.hasMore) {
      return const SliverToBoxAdapter(child: HomeStreamFooter.done());
    }
    return const SliverToBoxAdapter(child: SizedBox.shrink());
  }

  SliverToBoxAdapter _bottomSpacer(BuildContext context) =>
      SliverToBoxAdapter(child: SizedBox(height: homeBottomClearance(context)));

  /// 官方搜索行右上角的「分类」入口（`alx.xml` `i_y`）。官方点它走
  /// `turnToCategoryTab` → `//category` 路由（`BookCategoryActivity` →
  /// `KmpCategoryFragment`）；这里打开同结构的分类页。
  void _openCategory() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CategoryPage()),
    );
  }

  void _openSearch() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const SearchPage()),
    );
  }

  /// The rank board. Its catalogue (and the rank id the entries endpoint needs)
  /// only exist inside the novel homepage response the app already fetches.
  ///
  /// Note: 榜单目录与 rank_id 的来源 — 见
  /// .agents/notes/implemented/feature/2026-09-11-discovery-pages.md
  void _openRanks() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const RankPage()),
    );
  }

  /// Reloads the homepage rank preview for one board.
  ///
  /// Official flow: `RankMixContentHolder.K7` fetches the picked board through
  /// the same rank endpoint and swaps the preview in place, so the page stays
  /// put. Only the first page is needed — the rail scrolls the rest.
  Future<List<MediaItem>> _loadRankPreview(String rankId, int algo) async {
    final board = await ApiClient.instance.rankBoard(
      rankId: rankId,
      algo: algo,
    );
    return [
      for (final entry in board.entries)
        if (entry.id.isNotEmpty) entry.toMediaItem(),
    ];
  }

  void _openItem(MediaItem item) {
    if (item.source.startsWith('imported:')) {
      final work = _heroImportedWorks[item.id];
      if (work != null) unawaited(openHomeImportedWork(context, work));
      return;
    }
    // 成人推荐卡（source 带 engine: 前缀）：走站内详情链路，不进番茄详情页
    //（番茄详情拿这个 id 查不到书）；番茄与书旗卡保持原路由。
    if (item.source.startsWith('engine:')) {
      final siteId = item.source.substring('engine:'.length);
      unawaited(_openEngineItem(siteId, item));
      return;
    }
    openBookDetail(context, item);
  }

  /// 引擎条目打开：网盘刮削条目（siteId=cloud:<盘>、ep 带
  /// 原文件名）先种条目再直达详情播放，不进网盘界面、不下
  /// 钻文件夹（12.89 首页推荐混入刮削视频）；其余站原路。
  Future<void> _openEngineItem(String siteId, MediaItem item) async {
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
      // 合并态/成人轨道的核心阅读卡（听书/小说/漫画）同样传
      // readingCore（2026-12-18 听书不能选书）：hongguo 等 id
      // 与视频站撞名，不传会拿视频客户端打听书详情、落视频
      // 详情页暂无剧集，看着就是选不了书。单源网格与搜索路
      // 早已传，合并点卡漏了这一处。只认阅读形态卡：视频卡
      // （kind video/film）传了会把红果短剧打成听书
      // （2026-12-21 用户报红果怎么变成听书）。
      readingCore:
          coreReadingSiteIds.contains(siteId) &&
          (item.kind == 'book' || item.kind == 'manga' || item.kind == 'audio'),
      // 合并流卡片形态（book/manga/audio）同样是最强信号：
      // 混合源小说/漫画卡不进视频详情播放器。
      preferReadingKind: switch (item.kind) {
        'book' => 'novel',
        'manga' => 'comic',
        'audio' => 'audio',
        _ => '',
      },
    );
  }

  Future<void> _resumeItem(MediaItem item) async {
    if (await openRecentBook(
      context,
      item,
      cache: widget.cacheStore,
      readerStore: widget.readerStore,
    )) {
      return;
    }
    if (!mounted) return;
    await openBookDetail(context, item, entry: BookOpenEntry.shelf);
  }
}
