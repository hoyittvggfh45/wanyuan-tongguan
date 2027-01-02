import 'dart:async';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../actress/actress_adapter_models.dart' show AppFailure;
import '../actress/actress_adapter_player.dart' show pushPlayer;
import '../actress/actress_adapter_repository.dart' show XiuxianAppRepository;
import '../actress/actress_adapter_store.dart' show LocalStore;
import '../actress/actress_crosssite_probe.dart'
    show CrossSiteLine, CrossSiteRowPlan, CrossSiteVersion, planCrossSiteRows;
import '../actress/actress_javdb_api.dart' show JavdbApiClient;
import '../actress/actress_widgets.dart';
import '../actress/code_meta_section.dart';
import '../actress/jav_code_meta.dart';
import '../actress/actress_magnet_web_sources.dart'
    show MagnetWebHit, WebMagnetSupplement;
import '../actress/javdb_detail_sections.dart';
import '../cloud_drive/auto_offline.dart' show SubmittedOfflineLinks;
import '../cloud_drive/cloud_115_offline.dart'
    show pan115CodeKeyOf, pan115ExtractCode;
import '../cloud_drive/cloud_drive_factory.dart';
import '../cloud_drive/drive_code_play.dart';
import '../cloud_drive/magnet_offline.dart' show sanitizeMagnetLink;
import '../cloud_drive/magnet_play.dart';
import '../models/media_item.dart';
import '../models/playlet_comment.dart';
import '../models/series_detail.dart'
    show CastMember, SeriesDetail, SeriesRelateBook;
import '../models/related_series.dart';
import '../services/episode_frame_capture.dart';
import '../services/episode_source_cache.dart' show EpisodeSource;
import '../services/tmdb_detail_fill.dart';
import '../tmdb/tmdb_config.dart' show TmdbConfig;
import '../tmdb/tmdb_metadata.dart' show TmdbEpisode;
import '../widgets/watch_together_entry.dart';
import '../widgets/player/related_series_sheet.dart';
import '../services/api_client.dart';
import '../services/backend_transport.dart';
import '../services/drama_site_content.dart' show DramaSiteItem;
import '../services/detail_stills_resolver.dart';
import '../services/detail_related_items.dart';
import '../services/film_detail_fill.dart';
import '../services/review_aggregate.dart' show ShortReview;
import '../services/hongguo_seasons.dart';
import '../services/library_store.dart';
import '../services/native_player.dart' show NativePlayer;
import '../services/nonvideo_play.dart' show PlayUrlKind, classifyPlayUrl;
import '../services/play_route_save.dart';
import '../services/player_history.dart';
import '../services/shelf_store.dart';
import '../services/watched_episodes.dart' show WatchedEpisodes, watchedIndexes;
import '../widgets/home/home_design.dart';
import '../widgets/home/home_media_card.dart';
import '../widgets/home/home_shelf.dart' show homeCardExtent;
import '../widgets/player/playlet_comment_panel.dart';
import '../widgets/player/story_player_panel.dart' show SeriesStatus;
import '../widgets/series_detail/hongguo_seasons_section.dart';
import '../widgets/series_detail/series_detail_book.dart';
import '../widgets/series_detail/series_detail_common.dart';
import '../widgets/series_detail/series_detail_episodes.dart';
import '../widgets/series_detail/series_detail_episode_stills.dart';
import '../widgets/series_detail/series_detail_hero.dart';
import '../widgets/series_detail/series_detail_info.dart';
import '../widgets/series_detail/series_detail_reviews.dart';
import '../widgets/series_detail/series_detail_theme.dart';
import '../widgets/series_detail/series_detail_top_bar.dart';
import '../widgets/series_detail/film_inline_player.dart';
import '../widgets/series_detail/film_stills_gallery.dart';
import '../widgets/series_detail/film_short_reviews.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'detail_page.dart' show openBookDetail;
import 'kernel_player_page.dart' show KernelPlayerPage;
import 'shuaju_page.dart';

import 'package:fqapp/widgets/xp/xp_dialog_shell.dart';

/// 影视区（外站）详情数据：从 `DramaSiteDetail` 直译过来，不经过短剧的
/// `SeriesDetail`（短剧详情接口没有站原字段）。
///
/// 字段来源：`synopsis` = 站详情简介；`extra` = 站原字段（演员 / 年份 /
/// 地区 / 分类 / 播放线路名等，键就是源字段名）；`stills` = 详情页自带
/// 剧照（核心详情 `extra['stills']`、TVBox 详情 `stills` 字段），
/// 没有的站为空，详情页不画剧照区。
class FilmSiteDetail {
  const FilmSiteDetail({
    this.synopsis = '',
    this.extra = const {},
    this.stills = const [],
  });

  final String synopsis;
  final Map<String, String> extra;
  final List<String> stills;
}

/// 短剧详情：版式照 PR #200（`feat/series-detail-redesign`，提交 `2c3a3e3`）
/// 定稿的设计稿右机——设计稿本身不在仓库里，版式规则以下面这段为准。
///
/// 自上而下：顶栏（只有返回）→ 头部 → 播放 / 收藏 → 选集 → 简介 →
/// 剧评 → 原著小说。页面跟随应用主题（浅色 / 深色 / 墨水屏 / OLED）；
/// 剧集主色只留作顶栏后面的一条淡色带。详情接口返回空不算失败，
/// 目录失败只在选集区块内联重试。
/// Note: 入口数据复用与占位裁撤见
/// .agents/notes/implemented/bug-fix/2026-09-30-series-detail-usability.md
class SeriesDetailPage extends StatefulWidget {
  const SeriesDetailPage({
    super.key,
    required this.seriesId,
    this.kind = 'video',
    this.title = '',
    this.cover = '',
    this.episodes = const [],
    this.startIndex,
    this.initialDetail,
    this.hasPlaybackProgress = false,
    this.historyStore,
    this.onPlaySelection,
    this.onFullscreenSelection,
    this.watchedIds = const <String>{},
    this.seriesLoader,
    this.commentLoader,
    this.directoryLoader,
    this.onPlayEpisode,
    this.siteDetailLoader,
    this.contentLoader,
    this.relatedLoader,
    this.homeRelatedLoader,
    this.worksLoader,
    this.seasonsLoader,
    this.onSeasonTap,
    this.onOpenRelatedFilm,
    this.onOpenRelatedSeries,
    this.onFilmCategoryTap,
    this.siteSearchLoader,
    this.filmFillLoader,
    this.detailRelatedLoader,
    this.shortReviewsLoader,
    this.tmdbDetailLoader,
    this.engineSiteId = '',
    this.shelfSiteId = '',
    this.shelfKind = 'video',
    this.savedRoute,
    this.javdbClient,
    this.playerFactory,
    this.inlineVideoPlayback = true,
  });

  /// 影视区顶部内联播放器开关（默认开）。
  ///
  /// 小说 / 漫画 / 听书站（阅读区）必须关掉：那类站的「集」是章节，
  /// 取流回来的是 `novel://` / `pics://` / 音频直链，塞给视频播放器
  /// 只会报「获取播放地址失败」——之前小说站详情页顶部一直挂着一块
  /// 16:9 黑框、点章节全是播放失败，根因就是这里没分流。关掉之后，
  /// 选集与进页自动播都改走整页分流（小说进阅读器、漫画进看图、
  /// 听书进听书页，见 `openDramaSitePlayback`）。
  final bool inlineVideoPlayback;

  final String seriesId;
  final String kind;

  /// 引擎站（导入站）详情页：收藏写引擎书架条目，否则沿用原短剧收藏。
  final String engineSiteId;

  /// 收藏绑定的来源站 id（2026-12-06 补）：`engineSiteId` 只对「导入站」
  /// 形态置真，内置影视站 / MacCMS 站是空的——那种站进来的片子收藏后
  /// 条目 id 就只剩一串站点地址，书架点开时认不出来源站，掉进书籍详情
  /// 页去请求书城接口，用户看到「简介加载失败 / 该书不存在或已停止合作」。
  /// 这里单独记站点，凡是站点进来的都绑上，收藏条目一律是
  /// `engine:<站>:<书目>`，书架点开才能直接回影视播放。
  final String shelfSiteId;

  /// 引擎站收藏进书架分区用的 kind（video 进影视架，其余进书架）。
  final String shelfKind;

  /// 书架保存的播放线路（从书架打开时带进来）：续播集 id
  /// 对不上时按原线路找同一集，不串到别的线路。为空时读
  /// 历史条目里保存的线路。
  final PlayRouteRecord? savedRoute;
  final ValueChanged<RelatedSeries>? onOpenRelatedSeries;

  /// 详情接口回来前的兜底标题/封面（宿主播放页已拉过一次 seriesDetail）。
  final String title;
  final String cover;

  /// 剧集目录：宿主已有，避免二次拉目录。
  final List<Chapter> episodes;

  /// 宿主当前集优先；null 时从本地历史恢复。
  final int? startIndex;
  final SeriesDetail? initialDetail;
  final bool hasPlaybackProgress;
  final ReaderStore? historyStore;

  /// 携带已加载目录，feed 开播放器时无需再次请求。
  final void Function(int index, List<Chapter> episodes, SeriesDetail detail)?
  onPlaySelection;

  /// 内嵌播放器全屏交接（影视区站客户端路径）：与选集播放分开，
  /// 宿主据此推「进页即横屏全屏 + 退出退页」的整页播放器；返回的
  /// Future 完成（整页退出）后本页按历史进度恢复内嵌续播。为空时
  /// 全屏回落 [onPlaySelection] 旧路。
  final FutureOr<void> Function(
    int index,
    List<Chapter> episodes,
    SeriesDetail detail,
  )?
  onFullscreenSelection;

  /// 已看集 id（映射成下标给选集格子灰字）。
  final Set<String> watchedIds;

  /// 测试注入缝；默认走 `ApiClient.seriesDetail`。
  final Future<SeriesDetail> Function(String seriesId)? seriesLoader;

  /// 测试注入缝；默认走 `ApiClient.playletComments`。
  final Future<PlayletCommentPage> Function(String seriesId)? commentLoader;

  /// 目录加载器（测试缝）。宿主（播放页）已拉过目录时直接传 [episodes]；
  /// 从 feed 等没有目录的入口进来时，页面自己拉（官方详情页也持有目录），
  /// 缺省走 `ApiClient.directoryChapters(id, tab: '短剧')`。
  final Future<List<List<Chapter>>> Function(String seriesId)? directoryLoader;

  /// 点选集格或播放钮的目标行为。默认推整页播放器；宿主播放页打开
  /// 详情时传入「关闭详情 + 切集」，不叠第二个播放器。
  final ValueChanged<int>? onPlayEpisode;

  /// 影视区专属：外站详情加载器（`openDramaSiteItem` 传，内部调站
  /// `detail`，与 `directoryLoader` 共用同一份缓存详情，不多请求一次）。
  /// 为空 = 短剧入口，简介 / 线路 / 剧照三区一律不画，短剧流程零改动。
  final Future<FilmSiteDetail> Function(String seriesId)? siteDetailLoader;

  /// 影视区专属：内联播放器的取流（`openDramaSiteItem` 传站客户端的
  /// 取流，(itemId, tab) -> 取流响应）。为空时内联播放器走番茄接口，
  /// 影视区不要不传。
  final Future<Map<String, dynamic>> Function(String itemId, String tab)?
  contentLoader;

  /// 影视区专属：同站相关推荐加载器（`openDramaSiteItem` 传，按详情
  /// 分类匹配同分类目录，取不到退本站首页）。为空时不画推荐视频区。
  /// 推荐视频取本站同分类（魔蚁 `_recommendedSection` / `_loadRecommended`
  /// 同一套算法：同分类优先、凑不满 6 个用本站其他补、排除当前这部）。
  final Future<List<DramaSiteItem>> Function(String seriesId)? relatedLoader;

  /// 影视区专属：本站首页相关推荐加载器（`openDramaSiteItem` 传本站
  /// 首页目录）。魔蚁的相关推荐取详情接口自带的 `related` 列表，
  /// 修仙版站详情解析里没有 `related` 字段，改取本站首页、并排除
  /// 推荐视频区已展示的条目与当前这部。为空时不画相关推荐区。
  final Future<List<DramaSiteItem>> Function(String seriesId)?
  homeRelatedLoader;

  /// 详情页「作品」区（REPORT_V4 方案 A）：海阔女优页那种一次给几十张
  /// 作品卡、以前被整条丢弃的站，从这里全量取；空 / 失败整块不画。
  final Future<List<DramaSiteItem>> Function(String seriesId)? worksLoader;

  /// 红果专属（运维三件批件三）：「全部季」聚合加载器（官方相关
  /// 作品 + 标题词干聚合）。只有红果入口传；为空时不画全部季区。
  final Future<List<HongguoSeasonEntry>> Function(String seriesId)?
  seasonsLoader;

  /// 红果专属：点「全部季」里已上线季的卡（进该季详情页）。
  final void Function(HongguoSeasonEntry entry)? onSeasonTap;

  /// 影视区专属：点推荐卡片的打开方式（`openDramaSiteItem` 传，调
  /// `openDramaSiteItem` 进新详情页）。为空时点卡片不做事。
  final void Function(DramaSiteItem item)? onOpenRelatedFilm;

  /// 影视区专属：点魔蚁详情区分类标签的打开方式（`openDramaSiteItem`
  /// 传，调 `openFilmCategoryTag`：先按标签名匹配本站分类进浏览页，
  /// 匹配不到退站源搜索）。为空时标签只展示、不可点；短剧分支不传，
  /// 短剧头项标签保持原样不动。
  final ValueChanged<String>? onFilmCategoryTap;

  /// 影视区专属：同站同名搜索加载器（`openDramaSiteItem` 传站客户端
  /// 的 `search`）。非 JAV 片（提不出番号）时用它按标题在同站搜同名
  /// 条目回填空缺的封面 / 简介 / 演员 / 剧照。为空时不回填。
  final Future<List<DramaSiteItem>> Function(String query)? siteSearchLoader;

  /// 影视区专属：番号补全加载器（测试缝）。非空时页面用它代替直调
  /// `fillFilmDetailByCode`；生产为空走真服务，第二个参数是当前
  /// 已匹配到的 `_codeMeta`。
  final Future<FilmDetailFill> Function(String code, CodeMeta? meta)?
  filmFillLoader;

  /// 关联推荐加载器（测试缝，12.90）：非空时页面用它代替直调
  /// `loadDetailRelatedItems`；生产为空走真服务（本地库同女优
  /// 优先、JavDB 相关补位）。参数是番号与演员名表。
  final Future<List<DramaSiteItem>> Function(
    String code,
    List<String> actressNames,
  )?
  detailRelatedLoader;

  /// 短评聚合加载器（测试缝）；生产为空走共享聚合服务
  /// （JavDB 网页 / JavLibrary / 站内评论三源去重）。
  final Future<List<ShortReview>> Function(String code)? shortReviewsLoader;

  /// TMDB 详情补全加载器（测试/预览注入缝）；生产为空走
  /// [TmdbDetailFillService]，与网盘刮削共用 key 配置和本地缓存。
  final Future<TmdbDetailFill?> Function()? tmdbDetailLoader;

  /// JavDB 三件用的客户端（测试/预览注入缝）；为空时页面现建一个。
  final JavdbApiClient? javdbClient;

  /// 内联播放器的播放器工厂（测试缝，透传给 [FilmInlinePlayer]）；
  /// 生产为空走真播放器。
  final NativePlayer Function()? playerFactory;

  @override
  State<SeriesDetailPage> createState() => _SeriesDetailPageState();
}

class _SeriesDetailPageState extends State<SeriesDetailPage> {
  /// 选集一段 50 集（1–50 / 51–80 …）。
  static const _pageSize = 50;

  SeriesDetail _detail = SeriesDetail.empty;
  bool _detailDone = false;
  bool _detailFailed = false;
  bool _episodesFailed = false;
  bool _commentsLoading = true;
  bool _commentsFailed = false;
  bool _historyDone = false;
  bool _hasProgress = false;
  bool _shelfBusy = false;
  int _currentIndex = 0;
  Map<String, dynamic>? _savedHistory;
  Set<String> _watchedIds = {};
  Set<int> _watched = {};
  final BackendRequest _requests = BackendRequest();

  /// feed 等入口没带目录时自拉的剧集（宿主传了 [SeriesDetailPage.episodes]
  /// 就以宿主为准，不重复请求）。
  List<Chapter> _loadedEpisodes = const [];
  bool _episodesDone = false;
  PlayletCommentPage? _comments;

  /// 影视区站详情（简介 / 原字段 / 剧照）：短剧入口不加载。
  FilmSiteDetail? _filmDetail;
  bool _filmDetailDone = false;
  bool _filmDetailFailed = false;

  /// TMDB 详情补全：评分 / 简介 / 海报背景 / 演员 / 集剧照标题时长。
  /// 只补站内缺失字段；成人与番号内容不查，没配 key 或匹配不到时为
  /// null，页面与补全前一致。结果由 TmdbService 本地缓存。
  TmdbDetailFill? _tmdbFill;
  bool _tmdbFillStarted = false;

  /// 未填 TMDB key：选集区给可感知提示，不静默全同封面。
  bool _tmdbKeyMissing = false;

  /// 集下标 → 第一帧本地文件；无 TMDB 集图时懒截可见集。
  final Map<int, String> _frameStills = {};
  final Map<int, DateTime> _frameTriedAt = {};
  bool _frameCaptureEnabled = false;
  int _frameStartedThisPage = 0;
  static const Duration _frameTriedCooldown = Duration(minutes: 1);
  static const int _framePageCap = 24;

  /// 影视区头区演员行匹配结果（番号 → 演员与导演）：站详情回来后按
  /// 番号查三站元数据 + who's 索引（与 CodeMetaSection 同一份匹配，
  /// 见 actress/code_meta_section.dart）。null = 未匹配到或尚未查完，
  /// 头区不画演员行。只在影视区入口查，短剧没有番号不查。
  CodeMeta? _codeMeta;
  int _codeMetaGeneration = 0;

  /// 影视区番号补全结果（JavDB 按番号补的资料：原名 / 发行日期 /
  /// 制作商 / 评分 / 剧照等）。null = 还没回来或没补到；补全只跑
  /// 一次，失败吞错、页面照常。
  FilmDetailFill? _fill;
  int _fillGeneration = 0;
  bool _fillStarted = false;

  /// 集后到时用集标题重提番号补全只重试一次（12.89）。
  bool _fillRetriedWithEpisodes = false;

  /// 补全是否已落定（JAV 补全或非 JAV 搜索回填跑完，成败都算）。
  /// 底线说明要等落定后才判断「全空」。
  bool _fillSettled = false;

  /// 非 JAV 同站同名搜索回填：命中条目的站详情（只填空位，生效
  /// getter 里排在本站详情与番号补全之后）与命中条目的封面。
  FilmSiteDetail? _searchFill;
  String _searchFillCover = '';

  /// 大标题翻译切换：true 时标题处显示补全回来的原名
  /// （`_fill.originTitle`），只影响这一处标题，不影响播放器标题。
  bool _showOriginTitle = false;

  /// 影视区推荐视频：同站同分类（relatedLoader 那套算法），取 6 个；
  /// 没回来或取不到时整块不占位，不留空白块。
  List<DramaSiteItem> _recommendedItems = const [];
  bool _recommendedDone = false;
  bool _recommendedStarted = false;

  /// 影视区相关推荐：本站首页（homeRelatedLoader），排除推荐视频区
  /// 已展示的条目与当前这部，取 6 个；没回来或取不到时整块不占位。
  List<DramaSiteItem> _relatedItems = const [];
  bool _relatedDone = false;
  bool _relatedStarted = false;

  /// 关联推荐（12.90 用户令）：本地库同女优/同类 + JavDB
  /// 相关作品，带封面的真作品。非空时推荐视频区取前 6、
  /// 相关推荐区取接下来 6，本站目录推荐整块让位——不拿
  /// 文件夹/分类卡凑数。补全落定后按番号+演员名取一次。
  List<DramaSiteItem> _dbRelatedItems = const [];
  bool _dbRelatedStarted = false;

  /// 详情页「作品」区：全量（不设 12 张上限），点卡进作品详情页。
  List<DramaSiteItem> _worksItems = const [];
  bool _worksDone = false;
  bool _worksStarted = false;

  /// 推荐区卡片列宽档：与魔蚁详情页同一档（列宽 150→85；390 宽手机
  /// 4 列、单卡约 82 宽，原横排卡 120 宽）。两块推荐区共用。
  static const _recommendColumnWidth = 85.0;

  /// 有站详情加载器 = 影视区入口；短剧入口 loader 为空。
  bool get _isFilmSite => widget.siteDetailLoader != null;

  /// 统一内嵌播放器（2026-12-19 用户令短剧也统一按照点播
  /// 那边来）：影视站与短剧详情都钉顶 FilmInlinePlayer、选
  /// 集内嵌起播，海报墙背景同挂；只有宿主播放页打开的详情
  /// （onPlayEpisode 在，点选集是关详情回宿主切集）不重复
  /// 挂播放器，阅读区（inlineVideoPlayback 关）不挂。
  /// onPlaySelection 不能当关门条件：真实入口
  /// openDramaSiteItem 与短剧 feed 恒传它（全屏/整页分流
  /// 回落），拿它关门会把点播与短剧详情的播放器和海报墙
  /// 一起关掉、只剩黑底加底部大钮（2026-12-19 用户实报）。
  bool get _unifiedInlinePlayer =>
      widget.inlineVideoPlayback && widget.onPlayEpisode == null;

  final ScrollController _scroll = ScrollController();

  /// 影视区内联播放器的键：选集切集与全屏都经它调播放器。
  final _inlinePlayerKey = GlobalKey<FilmInlinePlayerState>();

  /// 剧场模式（批7）：内联播放器放大沉浸时为 true，钉顶容器
  /// 放开横屏限高，详情压到播放区下方小条。
  bool _theaterMode = false;

  /// 进页自动播（2026-11-30 用户令「所有视频进入详情页自动
  /// 播放」）：影视风味只裁决一次——本站有可播集走内联起播；
  /// 本站无可播线路（目录为空/全禁用/加载失败）改开在线搜线
  /// 的进页自动播门（[_entryAutoPlayOnline]）。短剧风味不走
  /// 这里（无内联面，宿主契约是关详情回宿主播放，见报告）。
  bool _entryAutoPlayDone = false;
  bool _nonVideoRouted = false;
  bool _entryAutoPlayOnline = false;

  /// 网盘/本站无视频时在线磁力补位（2026-12-13 用户令）：
  /// 库内磁力为空时按番号现查磁力站，查到进磁力区。
  List<MagnetWebHit> _webMagnets = const [];
  bool _webMagnetStarted = false;
  bool _webMagnetSettled = false;

  /// 刮削无视频自动离线（2026-12-13 用户令）：无可播集但有
  /// 磁力时自动离线一条（115 优先、查重闸防重复占额度），
  /// 进度明示，离线成功实时注入网盘集内联起播。
  bool _autoOfflineStarted = false;
  String _autoOfflineNote = '';
  Chapter? _offlineEpisode;
  String _offlinePlayUrl = '';
  Map<String, String> _offlinePlayHeaders = const {};

  /// JavDB 三件客户端：注入优先，否则现建（本页此前没有现成实例）。
  late final JavdbApiClient _javdb = widget.javdbClient ?? JavdbApiClient();

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.startIndex ?? 0;
    _hasProgress = widget.hasPlaybackProgress || _currentIndex > 0;
    _watchedIds = {...widget.watchedIds};
    _syncEpisodes();
    final initial = widget.initialDetail;
    if (initial != null && !initial.isEmpty) {
      _detail = initial;
      _detailDone = true;
    }
    unawaited(_loadHistory());
    unawaited(_loadLoggedInProviders());
    if (!_detailDone) unawaited(_loadDetail());
    unawaited(_loadEpisodes());
    unawaited(_loadComments());
    if (_isFilmSite) unawaited(_loadFilmDetail());
    unawaited(_probeFrameCapture());
  }

  @override
  void dispose() {
    _requests.cancel();
    _scroll.dispose();
    super.dispose();
  }

  Future<T> _request<T>(Future<T> Function() body) =>
      ApiClient.instance.withCancellation(_requests, body);

  Future<void> _loadHistory() async {
    try {
      final store = widget.historyStore ?? LibraryStore.instance;
      final values = await Future.wait<Object?>([
        PlayerHistory(store).load(widget.seriesId),
        WatchedEpisodes(store).ids(widget.seriesId),
      ]);
      if (!mounted) return;
      _savedHistory = values[0] as Map<String, dynamic>?;
      _watchedIds.addAll(values[1] as Set<String>);
    } catch (_) {
      // 本地历史不可用不阻断目录和播放。
    }
    if (!mounted) return;
    setState(() {
      _historyDone = true;
      _syncEpisodes();
    });
    _maybeEntryAutoPlay();
  }

  void _syncEpisodes() {
    if (_episodes.isNotEmpty) {
      if (widget.startIndex == null) {
        // 先认历史集 id（自带线路 flag）；对不上再按保存的
        // 播放线路在原线路内找同一集（书架带入优先、其次
        // 历史字段），不漂移到别的线路的第一集。
        final savedIndex =
            resumeEpisodeIndex(_savedHistory, _episodes) ??
            resumeEpisodeIndexForSavedRoute(
              episodes: _episodes,
              saved:
                  widget.savedRoute ??
                  PlayRouteRecord.fromFields(_savedHistory),
              savedEpisodeTitle:
                  _savedHistory?['episodeTitle']?.toString() ?? '',
              savedEpisodeIndex: (_savedHistory?['episode'] as num?)?.toInt(),
            );
        _currentIndex = savedIndex ?? 0;
        _hasProgress = savedIndex != null;
      }
      _currentIndex = _currentIndex.clamp(0, _episodes.length - 1);
    }
    _watched = watchedIndexes(_watchedIds, _episodes);
  }

  Future<void> _loadDetail() async {
    setState(() {
      _detailDone = false;
      _detailFailed = false;
    });
    try {
      final detail = await _request(
        () =>
            widget.seriesLoader?.call(widget.seriesId) ??
            ApiClient.instance.seriesDetail(widget.seriesId, strict: true),
      );
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _detailDone = true;
        // 空回包不是失败：目录能给的照常渲染，简介 / 演员自然为空。
        _detailFailed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _detailDone = true;
        _detailFailed = true;
      });
    }
  }

  Future<void> _loadFilmDetail() async {
    final loader = widget.siteDetailLoader;
    if (loader == null) return;
    setState(() {
      _filmDetailDone = false;
      _filmDetailFailed = false;
    });
    try {
      final detail = await _request(() => loader(widget.seriesId));
      if (!mounted) return;
      setState(() {
        _filmDetail = detail;
        _filmDetailDone = true;
        _filmDetailFailed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _filmDetailDone = true;
        _filmDetailFailed = true;
      });
    }
    _loadCodeMeta();
    // 番号补全 / 非 JAV 回填与元数据并行：元数据资产/库读取慢时
    // 不许挡住补全（信息卡占位先出、补全永不启动的实报根因）。
    unawaited(_loadFilmFill());
    _loadRecommended();
    unawaited(_loadWorks());
    unawaited(_loadTmdbDetail());
  }

  /// 影视区头区演员行：站详情回来后按番号查三站元数据 + who's 索引
  ///（与 CodeMetaSection 同一份匹配）。代次守卫：重试后旧结果不再
  /// 写回。查不到时 _codeMeta 为 null，头区不画演员行、简介区演员照常。
  Future<void> _loadCodeMeta() async {
    if (!_isFilmSite) return;
    final generation = ++_codeMetaGeneration;
    final meta = await loadCodeMetaForDrama(
      dramaId: widget.seriesId,
      title: _titleText,
      sourceId: widget.engineSiteId,
      remark: _detail.episodeLabel,
    );
    if (!mounted || generation != _codeMetaGeneration) return;
    setState(() => _codeMeta = meta);
  }

  /// 影视区资料补全（只跑一次，失败吞错）：先用 id / 标题 / 备注提
  /// 番号——提到走 JavDB 番号补全（测试缝 [SeriesDetailPage.filmFillLoader]
  /// 优先，否则真服务 `fillFilmDetailByCode`）；提不到番号走非 JAV
  /// 同站同名搜索回填。代次守卫照 `_codeMetaGeneration` 先例。
  /// 提番号的附加文本：集标题（网盘刮削番号在集文件名里）
  /// ＋站详情 extra 值。
  List<String> _fillCodeTexts() => [
    for (final episode in _episodes.take(6)) episode.title,
    ...?_filmDetail?.extra.values,
  ];

  String _resolveFillCode() => resolveFilmCode(
    id: widget.seriesId,
    title: _titleText,
    remark: _detail.episodeLabel,
    extraTexts: _fillCodeTexts(),
  );

  /// 集后到兜底：补全已落定且为空、现能从集标题提番号时
  /// 重跑番号补全一次（12.89 定根修复）。
  void _maybeRetryFilmFill() {
    if (_fillRetriedWithEpisodes || !_fillSettled || !_isFilmSite) return;
    if (_fill != null && !_fill!.isEmpty) return;
    if (_searchFill != null) return;
    final code = _resolveFillCode();
    if (code.isEmpty) return;
    _fillRetriedWithEpisodes = true;
    _fillStarted = false;
    _fillSettled = false;
    unawaited(_loadFilmFill());
  }

  Future<void> _loadFilmFill() async {
    if (_fillStarted || !_isFilmSite) return;
    _fillStarted = true;
    final code = _resolveFillCode();
    if (code.isEmpty) {
      await _loadSearchFill();
      return;
    }
    final generation = ++_fillGeneration;
    try {
      final loader = widget.filmFillLoader;
      if (loader == null) {
        // 落盘秒显（2026-12-12 用户令）：先读本地覆盖层
        // 立即上屏，核心齐全不再联网；残份先显、后台补缺
        // 更新落盘，不让用户每次打开等整条补全链重跑。
        final cached = (await readFilmFillOverlay(code))?.fill;
        if (!mounted || generation != _fillGeneration) return;
        if (cached != null) {
          setState(() => _fill = cached);
          if (filmFillCoreComplete(cached)) {
            setState(() => _fillSettled = true);
            unawaited(_loadDbRelated());
            return;
          }
        }
      }
      final fill = loader != null
          ? await loader(code, _codeMeta)
          : await _callRealFilmFill(code);
      if (!mounted || generation != _fillGeneration) return;
      setState(() {
        _fill = fill;
        _fillSettled = true;
      });
      unawaited(_loadDbRelated());
      if (loader == null) unawaited(_maybeTranslateOwnSynopsis(code));
    } catch (_) {
      if (!mounted || generation != _fillGeneration) return;
      setState(() => _fillSettled = true);
      unawaited(_loadDbRelated());
    }
  }

  /// 本站简介外文自动翻译（2026-12-12 用户令）：补全链
  /// 只译补全简介，本站自带外文简介在这里译，译文随
  /// 信息卡落盘覆盖层，下次打开直接中文；失败回原文。
  Future<void> _maybeTranslateOwnSynopsis(String code) async {
    final own = _filmDetail?.synopsis ?? '';
    if (!needsZhTranslation(own)) return;
    if ((_fill?.synopsisZh ?? '').isNotEmpty &&
        own == (_fill?.synopsis ?? '')) {
      return;
    }
    final zh = await translateTextToZh(own);
    if (!mounted || zh.isEmpty) return;
    final merged = FilmDetailFill(code: code, synopsis: own, synopsisZh: zh);
    await writeFilmFillOverlay(merged, source: 'translate');
    if (!mounted) return;
    setState(() {
      final current = _fill;
      _fill = current == null
          ? merged
          : FilmDetailFill(
              code: current.code.isEmpty ? code : current.code,
              cover: current.cover,
              synopsis: own,
              cast: current.cast,
              director: current.director,
              maker: current.maker,
              publisher: current.publisher,
              series: current.series,
              releaseDate: current.releaseDate,
              durationText: current.durationText,
              score: current.score,
              scoreCount: current.scoreCount,
              originTitle: current.originTitle,
              tags: current.tags,
              stills: current.stills,
              onewkStills: current.onewkStills,
              ltxlibStills: current.ltxlibStills,
              javbusStills: current.javbusStills,
              javlibraryStills: current.javlibraryStills,
              magnets: current.magnets,
              synopsisZh: zh,
              originTitleZh: current.originTitleZh,
            );
    });
  }

  /// 在线磁力补位：本站无可播集或库内磁力为空时按番号查
  /// 磁力站（只查一次，落盘复用见 WebMagnetSupplement）。
  Future<void> _maybeLoadWebMagnets() async {
    if (_webMagnetStarted || !_isFilmSite) return;
    // 测试缝对称：注入假补全时不跑真磁力联网（定时器污染）。
    if (widget.filmFillLoader != null) return;
    final code = _resolveFillCode();
    if (code.isEmpty) return;
    if ((_fill?.magnets ?? const []).isNotEmpty) return;
    _webMagnetStarted = true;
    try {
      final hits = await WebMagnetSupplement.instance.resolveOnOpen(code);
      if (!mounted) return;
      setState(() {
        _webMagnets = hits;
        _webMagnetSettled = true;
      });
      unawaited(_maybeAutoOfflineMagnet());
    } catch (_) {
      if (mounted) setState(() => _webMagnetSettled = true);
    }
  }

  /// 无视频自动离线一条：无可播集+有磁力才跑一次。115 优先
  /// （查重闸：指纹/任务命中不重交不占新额度）；进度帧落磁力
  /// 区状态行；就绪注入「115网盘」集并内联起播，实时可播。
  Future<void> _maybeAutoOfflineMagnet() async {
    if (_autoOfflineStarted || !_isFilmSite) return;
    if (widget.filmFillLoader != null) return;
    if (_episodes.any((e) => !e.disabled)) return;
    final dbMagnets = _fill?.magnets ?? const <String>[];
    final magnets = dbMagnets.isNotEmpty
        ? dbMagnets
        : [for (final hit in _webMagnets) hit.link.url];
    if (magnets.isEmpty) return;
    final code = _resolveFillCode();
    if (code.isEmpty) return;
    final ranked = rankedMagnetPlayLinks([
      for (final url in magnets) (name: code, url: url),
    ]);
    if (ranked.isEmpty) return;
    _autoOfflineStarted = true;
    // 刮削文件夹路径：离线保存到这个文件夹里，落盘即在原
    // 文件夹马上可播（2026-12-13 用户补令）。
    final folderId = _filmExtra('folder_id').isNotEmpty
        ? _filmExtra('folder_id')
        : (_filmExtra('dir').isNotEmpty
              ? _filmExtra('dir')
              : _filmExtra('cid'));
    final folderPath = _filmExtra('folder_path').isNotEmpty
        ? _filmExtra('folder_path')
        : _filmExtra('path');
    if (mounted) {
      setState(
        () => _autoOfflineNote = folderPath.isNotEmpty
            ? '无视频，已自动离线一条磁力到 115 文件夹：$folderPath'
            : '无视频，已自动离线一条磁力到 115…',
      );
    }
    final finder = DriveCodePlayFinder(
      isLoggedIn: () async => (await CloudDriveFactory.engine()).pan115LoggedIn,
      search: (keyword) async =>
          (await CloudDriveFactory.engine()).searchPan115Files(keyword),
      directLink: (file) async =>
          (await CloudDriveFactory.engine()).pan115DirectLink(file),
    );
    final waiter = MagnetPlayWaiter(
      isLoggedIn: () async => (await CloudDriveFactory.engine()).pan115LoggedIn,
      findInDrive: finder.find,
      wasSubmitted: SubmittedOfflineLinks.contains,
      markSubmitted: SubmittedOfflineLinks.add,
      taskExists: (code, infoHash) async {
        final engine = await CloudDriveFactory.engine();
        final client = engine.pan115OfflineClient();
        if (client == null) return false;
        final key = pan115CodeKeyOf(code);
        for (final task in await client.listTasks()) {
          if (infoHash.isNotEmpty && task.infoHash == infoHash) return true;
          final extracted = pan115ExtractCode(task.name);
          if (extracted != null && pan115CodeKeyOf(extracted) == key) {
            return true;
          }
        }
        return false;
      },
      submit: (url) async {
        final engine = await CloudDriveFactory.engine();
        final client = engine.pan115OfflineClient(wpPathId: folderId);
        if (client == null) throw StateError('未登录 115 网盘');
        return client.submitOffline(url);
      },
      listTasks: () async {
        final engine = await CloudDriveFactory.engine();
        final client = engine.pan115OfflineClient();
        if (client == null) return const [];
        return client.listTasks();
      },
    );
    final result = await waiter.runCandidates(
      code: code,
      urls: [for (final link in ranked) link.url],
      onProgress: (progress) {
        if (!mounted || progress.message.isEmpty) return;
        setState(() => _autoOfflineNote = progress.message);
      },
    );
    if (!mounted) return;
    if (result.phase == MagnetPlayPhase.ready && result.hit != null) {
      setState(() {
        _offlinePlayUrl = result.hit!.url;
        _offlinePlayHeaders = result.hit!.headers;
        _offlineEpisode = Chapter(
          itemId: '115-offline:$code',
          title: '115网盘 · $code',
          volumeName: '115网盘',
        );
        _currentIndex = 0;
        _autoOfflineNote = '离线成功，正在播放';
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _playInline(0);
      });
    } else {
      setState(() => _autoOfflineNote = result.message);
    }
  }

  /// 关联推荐取数（12.90）：补全落定后按番号 + 演员名走
  /// 本地库/JavDB 关联数据，只跑一次、失败整区不显。番号
  /// 与演员都提不到就不取（短剧/非 JAV 不硬凑关联）。
  Future<void> _loadDbRelated() async {
    unawaited(_maybeLoadWebMagnets());
    unawaited(_maybeAutoOfflineMagnet());
    if (_dbRelatedStarted || !_isFilmSite) return;
    // 测试缝对称：注入了假补全却没注入假关联时不跑真关联
    // 取数（真链路带联网/库定时器，会污染假时钟用例）。
    if (widget.filmFillLoader != null && widget.detailRelatedLoader == null) {
      return;
    }
    final code = _resolveFillCode();
    final actressNames = [for (final person in _mergedCast()) person.name];
    if (code.isEmpty && actressNames.isEmpty) return;
    _dbRelatedStarted = true;
    try {
      final loader = widget.detailRelatedLoader;
      final items = loader != null
          ? await loader(code, actressNames)
          : await loadDetailRelatedItems(
              code: code,
              actressNames: actressNames,
            );
      if (!mounted) return;
      setState(() {
        _dbRelatedItems = items
            .where((item) => !item.isFolder)
            .take(12)
            .toList(growable: false);
      });
    } catch (_) {
      // 关联取不到整区不显，本站推荐兜底照旧。
    }
  }

  /// 真补全服务调用：放到根区跑——服务内部有联网超时定时器，
  /// 挂在页面区里会被测试的假时钟扣住不放（旧详情页测试因此收尾
  /// 报定时器未消）；结果经 Completer 回到页面区再 setState。
  /// 生产环境页面区与根区是同一套调度，行为不变。
  Future<FilmDetailFill> _callRealFilmFill(String code) {
    final completer = Completer<FilmDetailFill>();
    final meta = _codeMeta;
    Zone.root.run(() async {
      try {
        completer.complete(
          await fillFilmDetailByCode(code: code, codeMeta: meta),
        );
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  /// 标题归一（同名判定用）：去首尾空白、去掉全部空白、小写。
  static String _normalizeSearchTitle(String value) =>
      value.replaceAll(RegExp(r'\s+'), '').trim().toLowerCase();

  /// 非 JAV 回填：同站按标题搜同名条目（标题归一相等、id 不同），
  /// 命中且本站生效封面 / 简介 / 演员 / 剧照有任一为空时，拉命中
  /// 条目的站详情只填空位。全程吞错、只跑一次（由 _loadFilmFill 的
  /// `_fillStarted` 守卫保证）。
  Future<void> _loadSearchFill() async {
    final search = widget.siteSearchLoader;
    final detailLoader = widget.siteDetailLoader;
    if (search == null) {
      if (mounted) setState(() => _fillSettled = true);
      unawaited(_loadDbRelated());
      return;
    }
    try {
      final results = await search(_titleText);
      if (!mounted) return;
      final wanted = _normalizeSearchTitle(_titleText);
      DramaSiteItem? hit;
      if (wanted.isNotEmpty) {
        for (final item in results) {
          if (item.id == widget.seriesId) continue;
          if (_normalizeSearchTitle(item.title) == wanted) {
            hit = item;
            break;
          }
        }
      }
      if (hit == null || detailLoader == null) {
        setState(() => _fillSettled = true);
        unawaited(_loadDbRelated());
        return;
      }
      final hasGap =
          _coverText.isEmpty ||
          _effectiveSynopsis().isEmpty ||
          _mergedCast().isEmpty ||
          _effectiveStills().isEmpty;
      if (!hasGap) {
        setState(() => _fillSettled = true);
        unawaited(_loadDbRelated());
        return;
      }
      final detail = await detailLoader(hit.id);
      if (!mounted) return;
      setState(() {
        _searchFill = detail;
        _searchFillCover = hit!.cover;
        _fillSettled = true;
      });
      unawaited(_loadDbRelated());
    } catch (_) {
      if (!mounted) return;
      setState(() => _fillSettled = true);
      unawaited(_loadDbRelated());
    }
  }

  /// 生效番号（信息卡番号行用）：补全已回来时只认补全回填的番号
  /// （补全全空、连番号都没回填时不画番号行，免得空卡冒充有资料）；
  /// 补全还没回来时先用现提的番号占位。
  String get _filmCode {
    final fill = _fill;
    if (fill != null) return fill.code;
    if (!_isFilmSite) return '';
    return _resolveFillCode();
  }

  /// 生效简介：本站详情优先，其次番号补全，其次同名搜索
  /// 回填；外文简介有落盘译文时默认中文显示（2026-12-12
  /// 用户令），译文只对它翻译的那份原文生效。
  String _effectiveSynopsis() {
    final own = _filmDetail?.synopsis ?? '';
    final zh = _fill?.synopsisZh ?? '';
    if (own.isNotEmpty) {
      if (zh.isNotEmpty && own == (_fill?.synopsis ?? '')) return zh;
      return own;
    }
    final filled = _fill?.synopsis ?? '';
    if (filled.isNotEmpty) return zh.isNotEmpty ? zh : filled;
    final searched = _searchFill?.synopsis ?? '';
    if (searched.isNotEmpty) return searched;
    return _tmdbFill?.metadata.overview ?? '';
  }

  /// 生效剧照（2026-12-09 定版）：只放本片真实剧照，
  /// 优先级 站点自带 → JavDB → 1wk → ltxlib → JavBus（按番号）→
  /// 同站同名回填；站点剧照混入他作封面（推荐/相关/作品
  /// 区封面同图）整表丢弃，不拿别作封面凑数。全空隐藏
  /// 剧照区；非成人无番号时落 TMDB 背景图（口径不变）。
  List<String> _effectiveStills() {
    final own = _siteStills();
    if (own.isNotEmpty) return own;
    return _tmdbFill?.backdropUrls.take(24).toList() ?? const [];
  }

  List<String> _siteStills() {
    return resolveDetailStills(
      siteStills: _filmDetail?.stills ?? const [],
      javdbStills: _fill?.stills ?? const [],
      onewkStills: _fill?.onewkStills ?? const [],
      ltxlibStills: _fill?.ltxlibStills ?? const [],
      javbusStills: _fill?.javbusStills ?? const [],
      javlibraryStills: _fill?.javlibraryStills ?? const [],
      searchFillStills: _searchFill?.stills ?? const [],
      cover: _effectiveCover(),
      otherCovers: [
        for (final item in _recommendedItems) item.cover,
        for (final item in _relatedItems) item.cover,
        for (final item in _worksItems) item.cover,
      ],
    );
  }

  /// 生效封面（未补绝对地址的原值）：页面封面优先，其次番号补全，
  /// 其次搜索回填命中条目的封面。播放器封面不走这里。
  String _effectiveCover() {
    if (_coverText.isNotEmpty) return _coverText;
    final filled = _fill?.cover ?? '';
    if (filled.isNotEmpty) return filled;
    if (_searchFillCover.isNotEmpty) return _searchFillCover;
    return _tmdbFill?.posterUrl ?? '';
  }

  /// 生效导演：站原字段 → 番号补全 → 番号元数据，依次取第一个非空。
  String _effectiveDirector() {
    for (final value in [
      _filmExtra('director'),
      _fill?.director ?? '',
      _codeMeta?.director ?? '',
    ]) {
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  /// 合并演员（头区演员行吃这一份）：番号元数据在前 → 番号补全里
  /// 没出现过的追加 → 站字段（本站 + 搜索回填）里没出现过的追加
  /// （头像从补全演员表按归一名查）。名字一律按归一名去重。
  List<({String name, String avatar})> _mergedCast() {
    final result = <({String name, String avatar})>[];
    final seen = <String>{};
    void add(String name, String avatar) {
      final trimmed = name.trim();
      if (trimmed.isEmpty) return;
      if (seen.add(_normalizeName(trimmed))) {
        result.add((name: trimmed, avatar: avatar));
      }
    }

    for (final actor in _codeMeta?.castWithAvatars ?? const []) {
      add(actor.name, actor.avatarUrl);
    }
    final fillCast = _fill?.cast ?? const [];
    for (final actor in fillCast) {
      add(actor.name, actor.avatar);
    }
    final fillAvatarByName = <String, String>{
      for (final actor in fillCast)
        if (actor.avatar.isNotEmpty) _normalizeName(actor.name): actor.avatar,
    };
    for (final key in const ['actor', 'actress']) {
      for (final name in _splitFilmField(_filmExtra(key))) {
        add(name, fillAvatarByName[_normalizeName(name)] ?? '');
      }
      for (final name in _splitFilmField(_searchFill?.extra[key] ?? '')) {
        add(name, fillAvatarByName[_normalizeName(name)] ?? '');
      }
    }
    return result;
  }

  /// 名字归一（与魔蚁详情页同一口径）：去首尾空白；“々”展开成前一字
  ///（佐々木 → 佐佐木）。简介区演员去重用。
  String _normalizeName(String name) {
    final out = StringBuffer();
    for (var i = 0; i < name.length; i++) {
      final ch = name[i];
      if (ch == '々' && out.isNotEmpty) {
        out.write(name[i - 1]);
      } else {
        out.write(ch);
      }
    }
    return out.toString().trim();
  }

  /// 头像地址是否“像能加载”：与演员库汇总同一口径——非空、且 URI 的
  /// path 不是空也不是只有 `/`（裸域名如 https://v.hersav.me/ 跳过，
  /// 当成没有头像、回落首字圆圈）。
  static String _validAvatarUrl(String url) {
    if (url.isEmpty) return '';
    final path = Uri.tryParse(url)?.path ?? '';
    if (path.isEmpty || path == '/') return '';
    return url;
  }

  /// 影视区推荐视频：同站同分类（relatedLoader 那套算法），取 6 个；
  /// 取不到整块不画。只拉一次；拉完再拉相关推荐（去重要排除这里的 id）。
  Future<void> _loadRecommended() async {
    final loader = widget.relatedLoader;
    if (loader == null) {
      // 没有推荐加载器 = 推荐视频区不存在，仍要放行相关推荐去重。
      if (mounted) setState(() => _recommendedDone = true);
      _loadRelated();
      return;
    }
    if (_recommendedStarted) return;
    _recommendedStarted = true;
    try {
      final items = await _request(() => loader(widget.seriesId));
      if (!mounted) return;
      setState(() {
        // 推荐只推视频不推文件夹（12.89）：加载器已滤，这里再守一道。
        _recommendedItems = items
            .where((item) => !item.isFolder)
            .take(6)
            .toList(growable: false);
        _recommendedDone = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _recommendedDone = true);
    }
    _loadRelated();
  }

  /// 影视区相关推荐：本站首页（homeRelatedLoader），排除推荐视频区
  /// 已展示的条目与当前这部，取 6 个；取不到整块不画，不留空白块。
  /// 只拉一次；推荐视频还没回来时先等它（去重要排除那边的 id）。
  Future<void> _loadRelated() async {
    final loader = widget.homeRelatedLoader;
    if (loader == null || _relatedStarted) return;
    if (!_recommendedDone) return;
    _relatedStarted = true;
    try {
      final items = await _request(() => loader(widget.seriesId));
      if (!mounted) return;
      final shown = _recommendedItems.map((item) => item.id).toSet();
      final picked = <DramaSiteItem>[];
      for (final item in items) {
        if (item.id == widget.seriesId) continue;
        if (item.title.isEmpty) continue;
        if (item.isFolder) continue;
        if (shown.contains(item.id)) continue;
        if (picked.any((other) => other.id == item.id)) continue;
        picked.add(item);
        if (picked.length >= 6) break;
      }
      setState(() {
        _relatedItems = picked;
        _relatedDone = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _relatedDone = true);
    }
  }

  /// 详情页「作品」区：只拉一次，失败整块不画。与推荐区互不阻塞。
  Future<void> _loadWorks() async {
    final loader = widget.worksLoader;
    if (loader == null || _worksStarted) return;
    _worksStarted = true;
    try {
      final items = await _request(() => loader(widget.seriesId));
      if (!mounted) return;
      setState(() {
        // 作品区只出真作品，目录卡不进（12.90 同推荐口径）。
        _worksItems = items
            .where((item) => !item.isFolder)
            .toList(growable: false);
        _worksDone = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _worksDone = true);
    }
  }

  /// 影视区站原字段（短剧入口 `_filmDetail` 为 null 时返回空串）。
  String _filmExtra(String key) => _filmDetail?.extra[key] ?? '';

  List<String> _splitFilmField(String value) => value
      .split(RegExp(r'[,，、/｜|]+'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList(growable: false);

  /// 已登录网盘 id 集（网盘线路显隐判据：未登录不显该网盘
  /// 线路，2026-12-14 用户令）。开页异步读，读到前网盘线不显。
  Set<String> _loggedInProviders = const {};

  Future<void> _loadLoggedInProviders() async {
    try {
      final engine = await CloudDriveFactory.engine();
      if (!mounted) return;
      setState(() => _loggedInProviders = engine.loggedInDriveIds().toSet());
    } catch (_) {
      // 读不到保持空集：网盘线不显示，不误显。
    }
  }

  /// 影视区播放线路名（真实来源标注，2026-12-14 用户令）：
  /// 来自网盘显具体网盘名且对应网盘登录了才显示，来自本地
  /// 显本地，来自在线显站线路原名。站原字段 `vod_play_from`
  /// 等多线路用 `$$$` 隔开；没有线路信息时按来源站类别给一行，
  /// 不再一律「在线播放」串标。
  List<String> _filmLines() {
    final site = widget.shelfSiteId.isNotEmpty
        ? widget.shelfSiteId
        : widget.engineSiteId;
    String? labelOf(String raw) {
      if (!playLineVisible(
        routeId: raw,
        source: site,
        loggedInProviders: _loggedInProviders,
      )) {
        return null;
      }
      return playLineSourceLabel(routeId: raw, source: site, rawLabel: raw);
    }

    for (final key in const ['vod_play_from', 'play_from', 'from', 'source']) {
      final raw = _filmExtra(key);
      if (raw.isEmpty) continue;
      final lines = <String>[];
      for (final part
          in raw
              .split('\$\$\$')
              .expand((part) => part.split(','))
              .map((part) => part.trim())
              .where((part) => part.isNotEmpty)) {
        final label = labelOf(part);
        if (label != null && !lines.contains(label)) lines.add(label);
      }
      if (lines.isNotEmpty) return lines;
      // 原字段全是未登录网盘线：不显示，不退回在线串标。
      return const [];
    }
    final fallback = labelOf('');
    return fallback == null ? const [] : [fallback];
  }

  /// 影视区头项状态行：集数标签 + 年份 / 地区 / 备注（站原字段）。
  String _filmStatusLine() {
    final parts = <String>[];
    if (_detail.episodeLabel.isNotEmpty) parts.add(_detail.episodeLabel);
    for (final key in const ['year', 'area', 'remarks']) {
      final value = _filmExtra(key);
      if (value.isNotEmpty) parts.add(value);
    }
    return parts.join(' · ');
  }

  /// 影视区头项分类标签：站原字段 `category` + `tags`。
  List<String> _filmCategories() {
    final seen = <String>{};
    final result = <String>[];
    for (final value in [_filmExtra('category'), _filmExtra('tags')]) {
      for (final part in _splitFilmField(value)) {
        if (seen.add(part)) result.add(part);
      }
    }
    return result;
  }

  /// 影视区演员：站原字段 `actor` / `actress`，逗号 / 顿号分隔。
  /// 头区演员行已显示的人这里不再重复（魔蚁 `_visibleTags` 同一口径：
  /// 名字归一后比对，头区有的名字从简介区演员行里去掉）。
  List<CastMember> _filmCast() {
    final seen = <String>{};
    final result = <CastMember>[];
    // 头区演员行（合并演员）已显示的人这里不再重复：排除集是合并
    // 演员的全部名字（番号元数据 + 番号补全 + 站字段）。
    final shown = {
      ..._mergedCast().map((a) => _normalizeName(a.name)),
      ...?_tmdbFill?.metadata.cast.map((a) => _normalizeName(a.name)),
    };
    for (final key in const ['actor', 'actress']) {
      for (final name in [
        ..._splitFilmField(_filmExtra(key)),
        ..._splitFilmField(_searchFill?.extra[key] ?? ''),
      ]) {
        if (shown.contains(_normalizeName(name))) continue;
        if (seen.add(name)) result.add(CastMember(actor: name));
      }
    }
    return result;
  }

  Future<void> _loadComments() async {
    setState(() {
      _commentsLoading = true;
      _commentsFailed = false;
    });
    try {
      final page = await _request(
        () =>
            widget.commentLoader?.call(widget.seriesId) ??
            ApiClient.instance.playletComments(widget.seriesId, count: 10),
      );
      if (!mounted) return;
      setState(() {
        _comments = page;
        _commentsLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _commentsLoading = false;
        _commentsFailed = true;
      });
    }
  }

  Future<void> _loadEpisodes() async {
    if (widget.episodes.isNotEmpty || widget.seriesId.isEmpty) {
      _episodesDone = true;
      _maybeEntryAutoPlay();
      _maybeRetryFilmFill();
      unawaited(_loadTmdbDetail());
      return;
    }
    setState(() {
      _episodesDone = false;
      _episodesFailed = false;
    });
    try {
      final volumes = await _request(
        () =>
            widget.directoryLoader?.call(widget.seriesId) ??
            ApiClient.instance.directoryChapters(
              widget.seriesId,
              tab: widget.kind == 'manju' ? '漫剧' : '短剧',
            ),
      );
      if (!mounted) return;
      setState(() {
        _loadedEpisodes = volumes
            .expand((volume) => volume)
            .toList(growable: false);
        _episodesDone = true;
        _syncEpisodes();
      });
      _maybeEntryAutoPlay();
      _maybeRetryFilmFill();
      unawaited(_loadTmdbDetail());
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _episodesDone = true;
        _episodesFailed = true;
      });
      _maybeEntryAutoPlay();
      unawaited(_loadTmdbDetail());
    }
  }

  /// 生效剧集：宿主带的优先，否则用自拉的。
  List<Chapter> get _episodes {
    final base = widget.episodes.isNotEmpty ? widget.episodes : _loadedEpisodes;
    if (base.any((e) => !e.disabled)) return base;
    final offline = _offlineEpisode;
    return offline == null ? base : [offline];
  }

  String get _titleText =>
      _detail.title.isNotEmpty ? _detail.title : widget.title;

  String get _coverText =>
      _detail.cover.isNotEmpty ? _detail.cover : widget.cover;

  /// 选集区头部右侧的状态文案（官方实机：`已完结 共105集 ›`）。
  String? get _episodeStatusText {
    final count = _detail.episodeCount > 0
        ? _detail.episodeCount
        : _episodes.length;
    return switch (_detail.status) {
      SeriesStatus.finished => count > 0 ? '已完结 共$count集' : '已完结',
      SeriesStatus.updating => count > 0 ? '更新至$count集' : '更新中',
      SeriesStatus.updateToday => '今日更新',
      SeriesStatus.updateStop => '断更',
      _ => null,
    };
  }

  /// 播放钮文案。目录失败不再是「重试加载」——重试在选集区块里；
  /// 这里只是不可播。
  String get _playLabel {
    if (!_episodesDone || !_historyDone) return '加载中…';
    if (_episodes.isEmpty)
      return _filmCode.isNotEmpty
          ? '找源中…'
          : (_episodesFailed ? '暂不可播放' : '暂无剧集');
    if (_episodes[_currentIndex].disabled) return '暂不可播放';
    return _hasProgress ? '继续播放 · 第${_currentIndex + 1}集' : '立即播放';
  }

  bool get _playable =>
      _episodesDone &&
      _historyDone &&
      _episodes.isNotEmpty &&
      !_episodes[_currentIndex].disabled;

  /// 实机状态行 = `episodeLabel · 播放量`，没有追更段（官方 `bp` 布局
  /// 只有集数与播放量）。
  String _statusLine() {
    final parts = <String>[];
    if (_detail.episodeLabel.isNotEmpty) parts.add(_detail.episodeLabel);
    if (_detail.playCount > 0) parts.add('${_detail.playLabel}次播放');
    return parts.join(' · ');
  }

  /// 进页自动播裁决（影视风味，只跑一次）：等历史落定才定起播
  /// 集（断点续播口径——[_currentIndex] 由 [_syncEpisodes] 按
  /// 历史对齐，内联起播内部再按同一历史取续播点）。本站有可
  /// 播集 → 下一帧走 [_playInline] 内联起播（当前集禁用时顺延
  /// 第一条可播集，全禁用则不起）；本站无可播线路 → 开在线
  /// 搜线的进页自动播门，第一条探到的可用线经宿主回调推整页
  /// 播放器（内核门面）。全灭时两边都不动，停在详情页看既有
  /// 错误态/空态，不关页不跳走。
  void _maybeEntryAutoPlay() {
    if (_entryAutoPlayDone || !_unifiedInlinePlayer) return;
    // 阅读区（小说 / 漫画 / 听书）不自动起播：进详情先看简介与目录，
    // 点章节才进阅读器 / 看图 / 听书（与影视区「进页自动播」同一门，
    // 但阅读区不该一点开就被顶进正文）。
    if (!widget.inlineVideoPlayback) {
      _entryAutoPlayDone = true;
      return;
    }
    if (!_historyDone) return;
    _entryAutoPlayDone = true;
    final hasPlayable = _episodes.any((episode) => !episode.disabled);
    if (!hasPlayable) {
      if (!_isFilmSite) return;
      if (!_entryAutoPlayOnline) {
        setState(() => _entryAutoPlayOnline = true);
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      var target = _currentIndex.clamp(0, _episodes.length - 1);
      if (_episodes[target].disabled) {
        target = _episodes.indexWhere((episode) => !episode.disabled);
        if (target < 0) return;
      }
      _playInline(target);
    });
  }

  /// 影视区选集点按：不在这里推整页播放器，改由顶部内联播放器起播
  /// 该集（照火蚁TV详情页点选集直接播）。短剧仍走 [_play]。
  void _playInline(int index) {
    if (_episodes.isEmpty) return;
    // 阅读区（小说 / 漫画 / 听书）不挂视频播放器：选集直接走整页分流
    // （onPlaySelection → openDramaSitePlayback → 阅读器 / 看图 / 听书）。
    if (!widget.inlineVideoPlayback) {
      _play(index);
      return;
    }
    final target = index.clamp(0, _episodes.length - 1);
    if (_episodes[target].disabled) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该剧集暂不可播放')));
      return;
    }
    setState(() => _currentIndex = target);
    _scrollToPlayer();
    unawaited(_inlinePlayerKey.currentState?.playEpisode(target));
  }

  /// 切集后把详情内容滚回顶部（播放器已固定在顶部常驻，滚回 0 是
  /// 让选集区回到播放器正下方）。
  void _scrollToPlayer() {
    if (!_scroll.hasClients) return;
    unawaited(
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      ),
    );
  }

  /// 刷剧入口可见：影视区内联播放链完整（有目录、有可播集、取流口在）。
  /// 短剧/小说/漫画/听书不走这条路（它们没有内联播放器 + 站取流链）。
  bool get _shuajuAvailable =>
      _isFilmSite &&
      widget.inlineVideoPlayback &&
      widget.contentLoader != null &&
      _episodes.isNotEmpty &&
      _episodes.any((episode) => !episode.disabled);

  /// 进刷剧：内嵌播放会话整台交刷剧页共用（2026-12-30 用户令
  /// 正常播放与刷剧来回切换接着播不重新加载）——不销毁、不重新
  /// 取流，只换界面外壳；退出同一台播放器回详情接着播，刷剧里
  /// 切过集也以会话实际集号为准。切集/换线才重载。
  Future<void> _openShuaju() async {
    if (!_shuajuAvailable) return;
    final inline = _inlinePlayerKey.currentState;
    await inline?.prepareSharedExternalPlayback();
    if (!mounted) return;
    final lines = _filmLines();
    final lastIndex = await Navigator.of(context).push<int>(
      MaterialPageRoute<int>(
        builder: (_) => ShuajuPage(
          seriesId: widget.seriesId,
          title: _titleText,
          coverUrl: ApiClient.instance.absoluteUrl(_coverText),
          episodes: _episodes,
          startIndex: _currentIndex.clamp(0, _episodes.length - 1),
          contentLoader: widget.contentLoader,
          playerFactory: widget.playerFactory,
          historyStore: widget.historyStore,
          lineName: lines.isEmpty ? '' : lines.first,
          lineCount: lines.length,
          remarks: _filmExtra('remarks'),
          sharedSession: inline?.session,
          seriesKind: 'film',
        ),
      ),
    );
    if (!mounted) return;
    inline?.endSharedExternalPlayback();
    final sessionIndex = inline?.session.activeEpisodeIndex;
    final target = (sessionIndex ?? lastIndex ?? _currentIndex).clamp(
      0,
      _episodes.length - 1,
    );
    if (_episodes.isEmpty || _episodes[target].disabled) return;
    setState(() => _currentIndex = target);
    // 同集同会话原地接着播；会话没播放器（刷剧里报错/未起播）
    // 才经 playEpisode 起播。
    await inline?.playEpisode(target, reuseIfSame: true);
  }

  /// 内联播放器的全屏钮：内联会话已先存档 + 销毁播放器，这里只推整页
  /// 播放器（整页从历史续看；回来后点海报播放钮按最新历史续播）。
  void _openInlineFullscreen() {
    final fullscreenSelection = widget.onFullscreenSelection;
    if (fullscreenSelection != null) {
      final target = _currentIndex;
      unawaited(
        Future<void>.sync(
          () => fullscreenSelection(target, _episodes, _detail),
        ).then((_) async {
          // 整页全屏退出回详情：内嵌播放器交接时已销毁，按整页
          // 落盘的历史进度原地恢复续播（与下方 _play 回程同口径）。
          if (!mounted) return;
          await _inlinePlayerKey.currentState?.playEpisode(target);
        }),
      );
      return;
    }
    final selection = widget.onPlaySelection;
    if (selection != null) {
      selection(_currentIndex, _episodes, _detail);
      return;
    }
    if (widget.onPlayEpisode != null) {
      widget.onPlayEpisode!(_currentIndex);
      return;
    }
    _play(_currentIndex, fromInlineFullscreen: true);
  }

  void _play(int index, {bool fromInlineFullscreen = false}) {
    if (_episodes.isEmpty) return;
    final target = index.clamp(0, _episodes.length - 1);
    if (_episodes[target].disabled) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该剧集暂不可播放')));
      return;
    }
    if (widget.onPlaySelection != null) {
      widget.onPlaySelection!(target, _episodes, _detail);
      return;
    }
    if (widget.onPlayEpisode != null) {
      widget.onPlayEpisode!(target);
      return;
    }
    final push = Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => KernelPlayerPage(
          bookId: widget.seriesId,
          // 历史 kind 与收藏同口径（影视 film / 短剧 video），
          // 历史自动入架按真实类型分区。
          kind: widget.shelfKind,
          title: _titleText.isEmpty ? '第${target + 1}集' : _titleText,
          cover: _coverText,
          eps: _episodes,
          startIndex: target,
          shortSeries: true,
          initialSeriesDetail: _detail,
          historyStore: widget.historyStore,
          // 内嵌全屏交接：进页即全屏、退出全屏直接退页；普通选集
          // 播放不带这两个标记，仍是整页播放语义。
          openFullScreen: fromInlineFullscreen,
          popOnFullscreenExit: fromInlineFullscreen,
        ),
      ),
    );
    if (!fromInlineFullscreen) {
      unawaited(push);
      return;
    }
    // 全屏交接的回程：整页退回来后，内嵌会话的播放器在交接时已
    // 销毁，这里按历史进度重新激活内嵌舞台续播（playEpisode 自带
    // 历史续播点读取），形态回到详情页内的 16:9 舞台。
    unawaited(
      push.then((_) async {
        if (!mounted) return;
        await _inlinePlayerKey.currentState?.playEpisode(target);
      }),
    );
  }

  void _openOriginalBook(SeriesRelateBook book) {
    unawaited(
      openBookDetail(
        context,
        MediaItem(
          id: book.id,
          title: book.title,
          cover: book.cover,
          author: '',
          badge: '原著小说',
          ep: '',
          kind: 'book',
        ),
      ),
    );
  }

  void _openAllComments() {
    unawaited(
      PlayletCommentPanel.show(
        context,
        seriesId: widget.seriesId,
        total: _comments?.totalCount ?? _detail.commentCount,
      ),
    );
  }

  Future<void> _openRelatedSeries() async {
    final entry = await RelatedSeriesSheet.show(context, widget.seriesId);
    if (!mounted || entry == null) return;
    final open = widget.onOpenRelatedSeries;
    if (open != null) {
      open(entry);
      return;
    }
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => SeriesDetailPage(
            seriesId: entry.id,
            kind: entry.kind,
            title: entry.title,
            cover: entry.cover,
            historyStore: widget.historyStore,
            seriesLoader: widget.seriesLoader,
            directoryLoader: widget.directoryLoader,
            commentLoader: widget.commentLoader,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    // 全页深紫蓝渐变底：内层组件靠深色主题取浅色字（影视区魔蚁详情同款
    // 做法），墨水屏不强制、保持黑白；剧照背景那套不动。
    final darkPage = !palette.eink;
    return Theme(
      data: Theme.of(
        context,
      ).copyWith(brightness: darkPage ? Brightness.dark : Brightness.light),
      child: Scaffold(
        key: const ValueKey('series-detail-page'),
        backgroundColor: Colors.transparent,
        // 点播与短剧详情顶部都有内联播放器，不再要底部大播放钮；
        // 只有宿主播放页/阅读区详情保留。
        bottomNavigationBar: _unifiedInlinePlayer
            ? null
            : _bottomPlayBar(palette),
        body: Stack(
          children: [
            Positioned.fill(child: _backdrop(palette)),
            SafeArea(
              child: Column(
                children: [
                  // 返回箭头在播放器顶栏里，这里不再另画顶栏；
                  // 无内嵌播放器的详情保留原顶栏。
                  if (!_unifiedInlinePlayer)
                    SeriesDetailTopBar(
                      onBack: () => Navigator.of(context).maybePop(),
                    ),
                  // 影视区：内联播放器固定在顶部，不进滚动区（2026-11-24
                  // 用户令：详情页上下滑时播放器跟着走，要固定住）。只有
                  // 下面的详情内容（魔蚁详情 / 剧照 / 推荐）可以上下滑。
                  if (_unifiedInlinePlayer) _pinnedFilmPlayer(),
                  Expanded(
                    child: CustomScrollView(
                      key: const ValueKey('series-detail-content'),
                      controller: _scroll,
                      slivers: [
                        if (_isFilmSite) ...[
                          // 影视区新顺序（照火蚁TV播放详情页）：魔蚁详情（海报 /
                          // 标题 + 追剧小芯片 / 集数 / 站源 / 选集 / 简介）→
                          // 本片剧照 → 相关推荐；内联播放器已固定在滚动区外，
                          // 不在这里。播放线路折进「站源」行，不再单独成区；
                          // 剧评 / 原著是短剧专属，影视区没有。
                          SliverToBoxAdapter(child: _filmMoyiDetail()),
                          SliverToBoxAdapter(child: _filmSeasonsSection()),
                          SliverToBoxAdapter(child: _filmStillsSection()),
                          SliverToBoxAdapter(child: _filmWorksSection()),
                          SliverToBoxAdapter(child: _filmRecommendedSection()),
                          SliverToBoxAdapter(child: _filmRelatedSection()),
                        ] else ...[
                          SliverToBoxAdapter(child: _hero()),
                          SliverToBoxAdapter(child: _episodeSection()),
                          SliverToBoxAdapter(child: _dramaInfoCardBlock()),
                          SliverToBoxAdapter(child: _introSection()),
                          SliverToBoxAdapter(child: _reviewsSection()),
                          if (_detail.originalBook != null)
                            SliverToBoxAdapter(
                              child: SeriesDetailBookSection(
                                book: _detail.originalBook!,
                                onOpen: () =>
                                    _openOriginalBook(_detail.originalBook!),
                              ),
                            ),
                        ],
                        const SliverToBoxAdapter(child: SizedBox(height: 24)),
                      ],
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

  /// 详情页底部大播放钮（照对方详情页的底部「继续观看」按钮）：与头部
  /// 播放钮同文案、同动作（播当前/续看集），头部钮保留；海报本身不点播。
  Widget _bottomPlayBar(HomePalette palette) => SafeArea(
    top: false,
    child: ColoredBox(
      color: moyiSheetFillNow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: FilledButton(
          key: const ValueKey('series-detail-bottom-play-button'),
          onPressed: _playable ? () => _play(_currentIndex) : null,
          style: FilledButton.styleFrom(
            backgroundColor: seriesAccent(palette),
            foregroundColor: seriesOnAccent(palette),
            disabledBackgroundColor: moyiDarkCardFill,
            disabledForegroundColor: moyiMutedOnDark,
            elevation: 0,
            minimumSize: const Size.fromHeight(52),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: const StadiumBorder(),
            textStyle: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
          child: Text(_playLabel),
        ),
      ),
    ),
  );

  /// 整页背景图地址：生效剧照优先，其次 TMDB 背景、海报回落。
  String _filmBackgroundUrl() {
    final stills = _effectiveStills();
    if (stills.isNotEmpty) {
      return ApiClient.instance.absoluteUrl(stills.first);
    }
    final tmdb = _tmdbFill?.backdropUrl ?? '';
    if (tmdb.isNotEmpty) return tmdb;
    return ApiClient.instance.absoluteUrl(_effectiveCover());
  }

  /// 整页背景层（Stack 底层 Positioned.fill）：背景图全页面
  /// 显示（2026-12-13 用户令），原只包头区一块、选集/剧照/
  /// 推荐区黑底；改整页铺满，滚动全程背景都在。全透明口径：
  /// 中性黑底+中性渐变罩，不带主题红。点播与短剧详情
  /// 都铺海报墙；无内嵌播放器的详情保持中性黑底。
  Widget _backdrop(HomePalette palette) {
    if (!_unifiedInlinePlayer) return const ColoredBox(color: Colors.black);
    return MoyiDetailBackground(
      imageUrl: _filmBackgroundUrl(),
      child: const SizedBox.expand(),
    );
  }

  Widget _hero() => ValueListenableBuilder<int>(
    valueListenable: ShelfStore.instance.listenable,
    builder: (context, _, _) => SeriesDetailHero(
      title: _titleText,
      coverUrl: ApiClient.instance.absoluteUrl(_coverText),
      // 影视区：状态行 / 分类标签走站原字段（年份 / 地区 / 备注 / 分类），
      // 短剧走详情接口的原字段。
      statusLine: _isFilmSite ? _filmStatusLine() : _statusLine(),
      categories: _isFilmSite ? _filmCategories() : _detail.categories,
      playLabel: _playLabel,
      playEnabled: _playable,
      onPlay: () => _play(_currentIndex),
      saved: ShelfStore.instance.containsShelfItem(
        kind: widget.shelfKind,
        id: _shelfItemId,
        seriesId: widget.seriesId,
      ),
      shelfEnabled: widget.seriesId.isNotEmpty,
      shelfBusy: _shelfBusy,
      onToggleShelf: _toggleShelf,
    ),
  );

  Widget _episodeSection() => SeriesDetailEpisodes(
    episodes: _episodes,
    currentIndex: _currentIndex,
    watched: _watched,
    initialRange: _currentIndex ~/ _pageSize,
    pageSize: _pageSize,
    statusText: _episodes.isEmpty ? null : _episodeStatusText,
    hasRelatedSeries: _detail.hasRelatedSeries,
    onOpenRelatedSeries: _openRelatedSeries,
    loading: !_episodesDone,
    failed: _episodesFailed,
    onRetry: () => unawaited(_loadEpisodes()),
    // 点选集格进内联播放器起播该集；无内嵌播放器走整页分流。
    onSelect: _unifiedInlinePlayer ? _playInline : _play,
    stillResolver: _episodeStillResolver,
    episodeMeta: _tmdbEpisodeMeta,
    onNeedStill: _requestFrameStill,
    stillHint: _tmdbKeyMissing
        ? '未填 TMDB key：选集剧照先截每集第一帧，填 key 后出 TMDB 集剧照（网盘刮削设置）'
        : null,
  );

  /// 选集剧照解析器：只在影视区给。
  ///
  /// 短剧、小说、漫画、听书的「集」是剧集/章节名，源没有每集剧照，硬套
  /// 图墙只是把封面重复铺一屏；影视区才有详情剧照与 TMDB 集图可用。
  EpisodeStillResolver? get _episodeStillResolver {
    if (!_isFilmSite) return null;
    return EpisodeStillResolver(
      episodes: _episodes,
      seriesStills: _effectiveStills(),
      seriesCover: _effectiveCover(),
      tmdbStills: _tmdbFill?.episodeStillsFor(_episodeTitles) ?? const {},
      frameFiles: _frameStills,
      captureEnabled: _frameCaptureEnabled && widget.contentLoader != null,
      absoluteUrl: ApiClient.instance.absoluteUrl,
    );
  }

  List<String> get _episodeTitles => [
    for (final episode in _episodes) episode.title,
  ];

  Map<int, TmdbEpisode> get _tmdbEpisodeMeta =>
      _tmdbFill?.episodeMetaFor(_episodeTitles) ?? const {};

  Future<void> _probeFrameCapture() async {
    if (!_isFilmSite) return;
    final ok = await EpisodeFrameCapture.instance.isSupported();
    if (!mounted || !ok || _frameCaptureEnabled) return;
    setState(() => _frameCaptureEnabled = true);
  }

  /// 可见瓦片缺真剧照时排截第一帧：封面兜底不挡触发，截好换真画面。
  /// 并发闸在 EpisodeFrameCapture（2 路），本页再封顶 24 集防拉流风暴。
  void _requestFrameStill(int index) {
    if (!_isFilmSite || !_frameCaptureEnabled || widget.contentLoader == null) {
      return;
    }
    if (_frameStartedThisPage >= _framePageCap) return;
    if (index < 0 || index >= _episodes.length) return;
    final resolver = _episodeStillResolver;
    if (resolver == null || !resolver.needsFrame(index)) return;
    final triedAt = _frameTriedAt[index];
    if (triedAt != null &&
        DateTime.now().difference(triedAt) < _frameTriedCooldown) {
      return;
    }
    _frameTriedAt[index] = DateTime.now();
    _frameStartedThisPage++;
    unawaited(_captureFrameStill(index, _episodes[index]));
  }

  Future<void> _captureFrameStill(int index, Chapter episode) async {
    final loader = widget.contentLoader;
    if (loader == null) return;
    final key = '${widget.shelfSiteId}|${widget.seriesId}|${episode.itemId}';
    try {
      final remembered = EpisodeFrameCapture.instance.cachedPath(key);
      if (remembered != null) {
        if (mounted) setState(() => _frameStills[index] = remembered);
        return;
      }
      final payload = await loader(episode.itemId, 'video');
      final source = EpisodeSource.fromResponse(payload);
      if (source.url.isEmpty && source.originalUrl.isEmpty) return;
      final path = await EpisodeFrameCapture.instance.capture(
        key: key,
        url: source.url,
        headers: source.headers,
        originalUrl: source.originalUrl,
      );
      if (!mounted || path == null || path.isEmpty) return;
      setState(() => _frameStills[index] = path);
    } catch (_) {
      // 截帧失败保持封面/集号兜底，不挡选集。
    }
  }

  /// TMDB 详情补全只跑一次。等站详情回来再查，才能拿到年份/地区/
  /// 分类做匹配，并先排除番号与成人内容；站详情失败时仍可按标题查。
  Future<void> _loadTmdbDetail() async {
    if (!_isFilmSite || _tmdbFillStarted || !_filmDetailDone) return;
    if (_episodes.isEmpty && !_episodesDone) return;
    _tmdbFillStarted = true;
    final categories = _filmCategories();
    final adult =
        _filmCode.isNotEmpty ||
        isAdultTmdbDetailTitle(_titleText) ||
        categories.any(isAdultTmdbDetailTitle) ||
        isAdultTmdbDetailTitle(widget.shelfSiteId) ||
        isAdultTmdbDetailTitle(widget.engineSiteId);
    if (adult) return;
    try {
      if (widget.tmdbDetailLoader == null) {
        final config = await TmdbConfig.load();
        if (!config.available && mounted) {
          setState(() => _tmdbKeyMissing = true);
        }
      }
      final loader = widget.tmdbDetailLoader;
      final fill = loader != null
          ? await loader()
          : await TmdbDetailFillService.instance.load(
              title: _titleText,
              year: _filmExtra('year').isNotEmpty
                  ? _filmExtra('year')
                  : _filmExtra('release_date'),
              category: categories.join(' '),
              episodeCount: _episodes.isNotEmpty
                  ? _episodes.length
                  : _detail.episodeCount,
            );
      if (!mounted || fill == null) return;
      setState(() => _tmdbFill = fill);
    } catch (_) {
      // 补全失败只影响增强信息，站内详情与播放照常。
    }
  }

  /// 短剧布局信息卡（2026-12-12 用户令：所有播放详情
  /// 界面同一套信息卡）：短剧没有番号那套数据，有什么
  /// 显什么——类别/演员取站详情真字段，取不到整行隐藏、
  /// 整卡无行不占位。
  Widget _dramaInfoCardBlock() {
    final rows = <({String label, String value, String keyName})>[
      if (_detail.categories.isNotEmpty)
        (
          label: '类别',
          value: _detail.categories.join('、'),
          keyName: 'drama-info-categories',
        ),
      if (_detail.cast.isNotEmpty)
        (
          label: '演员',
          value: [for (final c in _detail.cast) c.actor].join('、'),
          keyName: 'drama-info-cast',
        ),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Container(
        key: const ValueKey('drama-info-card'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: moyiCardDecoration(radius: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final row in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 76,
                      child: Text(
                        '${row.label}：',
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: Colors.white54,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        row.value,
                        key: ValueKey(row.keyName),
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: Colors.white,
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

  Widget _introSection() => SeriesDetailIntroSection(
    loading: !_detailDone,
    failed: _detailFailed,
    intro: _detail.intro,
    cast: _detail.cast,
    onRetry: () => unawaited(_loadDetail()),
  );

  /// JavDB 在线播放页签的线路起播：走 App 既有播放链
  /// （pushPlayer → PlayerPage，取流走仓储 resolve）。仓储与
  /// store 本页没有现成字段，照 main.dart / search_page.dart 里
  /// pushPlayer 调用方的同法取共享单例（XiuxianAppRepository.shared
  /// + LocalStore.instance）。AppFailure 的 message 已是中文，直接提示。
  /// 预约切线（2026-11-30）：起播失败时先自动切用户预约的
  /// 那条线，切成就不提示；预约线就是刚失败的这条、或预约
  /// 线也切不成，才把原失败原因提示出来。
  Future<void> _playJavdbOnlineLine(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async {
    final error = await _tryPushJavdbOnlineLine(version, line);
    if (error == null || !mounted) return;
    final reservedVersion = _reservedJavdbVersion;
    final reservedLine = _reservedJavdbLine;
    if (reservedVersion != null &&
        reservedLine != null &&
        !_sameJavdbLine(reservedVersion, reservedLine, version, line)) {
      final reservedError = await _tryPushJavdbOnlineLine(
        reservedVersion,
        reservedLine,
      );
      if (reservedError == null || !mounted) return;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
  }

  /// 预约登记（组件 onReserveChanged 同步过来）：只活在本
  /// 页会话内，退出即清，不落盘、不跨作品串。
  CrossSiteVersion? _reservedJavdbVersion;
  CrossSiteLine? _reservedJavdbLine;

  bool _sameJavdbLine(
    CrossSiteVersion aVersion,
    CrossSiteLine aLine,
    CrossSiteVersion bVersion,
    CrossSiteLine bLine,
  ) =>
      aLine.episodeIndex == bLine.episodeIndex &&
      aVersion.label == bVersion.label &&
      aVersion.detail.drama.id == bVersion.detail.drama.id &&
      aVersion.detail.drama.source == bVersion.detail.drama.source;

  /// 页签线路起播本体：成功回 null，失败回中文原因（手点由
  /// 调用方提示，自动播静默换下一行）。搜到的线路经
  /// pushPlayer 进 PlayerPage 即是本页的真线路（播放页内可
  /// 切线），不另建线路池——本页线路体系就是本站剧集 + 播
  /// 放页，归属不冲突（火蚁对账③）。
  Future<String?> _tryPushJavdbOnlineLine(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async {
    try {
      await pushPlayer<void>(
        context,
        detail: version.detail,
        initialIndex: line.episodeIndex,
        repository: XiuxianAppRepository.shared,
        store: LocalStore.instance,
      );
      return null;
    } on AppFailure catch (error) {
      return error.message;
    }
  }

  /// JavDB 页签自动播：本页内嵌播放器只吃本站剧集、无外部
  /// 线路入口，自动播走 pushPlayer 开播放页（形态与演员页
  /// 不同，2026-11-28 已报用户知悉）。本页数据库只带磁力
  /// （复制用、既有口径不在本页接播放链），没有可让路的数
  /// 据库播放线路，新令 6 的数据库优先在本页无对象，自动播
  /// 不压住。
  Future<bool> _autoPlayJavdbOnlineLine(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async => await _tryPushJavdbOnlineLine(version, line) == null;

  /// 本地站探活计划（JavDB 在线页签用）：用共享 LocalStore
  /// 现算 planCrossSiteRows（当前站以 engineSiteId 剔除），
  /// 页面生命周期内只算一次；站表读不到回空表（页签只剩
  /// 固定六家），不挡页签主链。
  List<CrossSiteRowPlan>? _javdbLocalPlans;

  List<CrossSiteRowPlan> get _localPlansForJavdbSections {
    final cached = _javdbLocalPlans;
    if (cached != null) return cached;
    List<CrossSiteRowPlan> plans;
    try {
      final store = LocalStore.instance;
      plans = planCrossSiteRows(
        sites: store.visibleSources,
        siteVisible: store.siteVisible,
        currentSourceId: widget.engineSiteId,
      );
    } catch (_) {
      plans = const [];
    }
    return _javdbLocalPlans = plans;
  }

  /// 影视区简介：简介与演员都走站详情（`synopsis` / `actor` 原字段），
  /// 复用短剧简介区同一套展开 / 演员横排版式。站详情没回来时整块不画，
  /// 只有真的请求失败才给区块内重试。
  Widget _filmIntroSection() => SeriesDetailIntroSection(
    loading: !_filmDetailDone,
    failed: _filmDetailFailed,
    intro: _effectiveSynopsis(),
    cast: _filmCast(),
    onRetry: () => unawaited(_loadFilmDetail()),
  );

  /// 影视区顶部内联播放器：固定在详情页顶部，不跟详情内容一起滑走
  /// （2026-11-24 用户令）。竖屏按 16:9 全宽；横屏时 16:9 全宽会
  /// 超出可用高，限高到屏高的 62% 并居中，保证下面的滚动区仍有
  /// 空间、Column 不溢出。
  Widget _pinnedFilmPlayer() {
    final size = MediaQuery.sizeOf(context);
    final player = _filmPlayer();
    // 剧场模式：播放区放大沉浸（高度由播放器按 theaterStageHeight
    // 算），钉顶容器不再限高，详情只剩下方小条可滑。
    if (_theaterMode) return player;
    if (size.width <= size.height) return player;
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: size.height * 0.62),
        child: player,
      ),
    );
  }

  /// 影视区顶部内联播放器（照火蚁TV播放详情页）：16:9 黑色播放器，
  /// 点海报直接播；全屏走整页播放器，选集钮把选集区滚到可见处。
  Widget _filmPlayer() => FilmInlinePlayer(
    key: _inlinePlayerKey,
    seriesId: widget.seriesId,
    title: _titleText,
    coverUrl: ApiClient.instance.absoluteUrl(_coverText),
    episodes: _episodes,
    episodeIndex: _currentIndex,
    // 无站取流口（短剧 feed 入口）传 null 走会话默认番茄
    // 接口；包装成回空址的闭包会把默认取流挡死，播放器
    // 挂上了也取不到流。
    contentLoader: widget.contentLoader == null
        ? null
        : (itemId, tab) async {
            if (itemId.startsWith('115-offline:') &&
                _offlinePlayUrl.isNotEmpty) {
              return {
                'video_url': _offlinePlayUrl,
                'headers': _offlinePlayHeaders,
              };
            }
            final payload = await widget.contentLoader!(itemId, tab);
            // 播放器支持阅读（2026-12-20 用户令进播放器也要播放器
            // 支持阅读）：内联取流回来是小说正文/漫画图集/音频时
            // 不塞视频内核，改道整页分流进阅读器/看图/听书。
            final rawUrl =
                '${payload['video_url'] ?? payload['main_url'] ?? ''}'.trim();
            if (rawUrl.isNotEmpty &&
                classifyPlayUrl(rawUrl) != PlayUrlKind.video &&
                !_nonVideoRouted) {
              _nonVideoRouted = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _play(_currentIndex);
              });
              throw StateError('这一集不是视频，已切到阅读页面');
            }
            return payload;
          },
    playerFactory: widget.playerFactory,
    onBack: () => Navigator.of(context).maybePop(),
    onFullscreen: _openInlineFullscreen,
    onTheaterChanged: (theater) {
      if (mounted && theater != _theaterMode) {
        setState(() => _theaterMode = theater);
      }
    },
    onEpisodeChanged: (index) {
      // 内嵌会话完播自动连播推进了集号：页级集号（选集高亮、集名）
      // 跟着对齐。不滚屏——用户正在看钉顶的播放器。
      if (mounted && index != _currentIndex) {
        setState(() => _currentIndex = index);
      }
    },
    onOpenEpisodes: () {
      // 选集区在魔蚁详情里；滚到播放器下方一点让它露出来。
      if (!_scroll.hasClients) return;
      unawaited(
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        ),
      );
    },
  );

  /// 影视区魔蚁详情区（照魔蚁 box 详情页）：背景是本片剧照原图整幅显示，
  /// **不模糊**（旧毛玻璃的 `ImageFilter.blur` 已拆掉），只盖一层深紫蓝
  /// 渐变罩保证文字可读；没有剧照时回落到海报原图，仍不模糊。
  ///
  /// 自上而下是海报 + 标题（标题行右侧平铺追剧 / 刷剧 / 一起看小芯片，
  /// 2026-12-10 用户令）/ 集数（金字）/ 站源卡片 / 选集 / 简介；详情
  /// 工具行（分享 / 复制 / 刷新 / 页面净化）已整行删掉（同日用户令）。
  /// 整块强制深色（播放器界面本来就是深色），与应用浅色主题无关；
  /// 选集与简介两区复用现有组件，靠深色主题取浅色字。
  /// 播放线路不单独成区：线路名折进「站源」卡片（见 [_filmSourceLines]）。
  Widget _filmMoyiDetail() {
    // 生效封面：页面封面为空时回落番号补全 / 搜索回填的封面（只影响
    // 这里的海报与背景，播放器封面不动）。
    final cover = ApiClient.instance.absoluteUrl(_effectiveCover());
    final lines = _filmLines();
    final count = _episodes.isNotEmpty
        ? _episodes.length
        : (_detail.episodeCount > 0 ? _detail.episodeCount : 0);
    // 背景图已提到整页底层全页面显示（见 _backdrop），头区
    // 本身透明，不再单独包一块背景。
    return Theme(
      data: Theme.of(context).copyWith(brightness: Brightness.dark),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 标题区布局（12.89 用户参考图）：小封面独立占左
                // 一列；封面右边信息区第一行标题平铺占右侧整宽
                // 换行（芯片不再占标题右边把标题挤成窄列）；
                // 标题下面信息胶囊/分类标签/集数行，再下面追剧/
                // 刷剧/一起看小芯片一行；站源卡、选集照旧在后。
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _filmPoster(cover),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _filmTitleRow(),
                          ..._filmMetaLines(),
                          ..._filmInfoCapsules(),
                          const SizedBox(height: 8),
                          // 分类标签（站原字段 category + tags，见 _filmCategories）：
                          // 横排小标签，照原始版 fqapp 可点，点后按
                          // 标签筛出本站电影；没数据时整行不占位。
                          ..._filmCategoryTags(),
                          if (count > 0)
                            Text(
                              '共 $count 集 · 当前第 ${_currentIndex + 1} 集',
                              key: const ValueKey('film-detail-episode-count'),
                              style: moyiGoldLineStyle,
                            ),
                          const SizedBox(height: 8),
                          Row(children: _titleActionChips()),
                        ],
                      ),
                    ),
                  ],
                ),
                // 头区演员行（番号匹配）：演员小头像 + 只留名字，放在
                // 分类标签行下面、站源卡片上面；查不到不画本行。
                ..._filmActorRow(),
                const SizedBox(height: 12),
                // 站源卡片：圆角卡片 + 紫色描边，线路名在卡片里各占一行。
                // 线路全被未登录网盘过滤时整卡不画，不留空卡。
                if (lines.isNotEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: moyiCardDecoration(radius: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _filmSourceLines(lines),
                    ),
                  ),
                // 追剧 / 刷剧 / 一起看已上移至标题行小芯片（2026-12-10
                // 用户令），这里不再另占一整行大按钮；详情工具行
                // （分享 / 复制 / 刷新 / 页面净化开关）整行已删
                // （同日用户令：那行没有用，开关一起去掉，不留空行）。
                // 信息卡（番号补全）：站源卡片之后、选集之前；
                // 整卡无任何行时不画。
                ..._filmInfoCardBlock(),
                // 磁力区（番号补全的磁力项）：库里这个番号挂
                // 有磁力才画，信息卡之后、选集之前。
                ..._filmMagnetBlock(),
              ],
            ),
          ),
          // 选集与简介复用现有区（自带左右 16 间距，与上面对齐）。
          _episodeSection(),
          _filmIntroSection(),
          // 短评区（三源聚合去重）：有番号才挂，拿不到整区
          // 隐藏；站内评论取站详情原字段。
          if (_filmCode.isNotEmpty)
            FilmShortReviewsSection(
              code: _filmCode,
              siteExtra: _filmDetail?.extra ?? const {},
              loader: widget.shortReviewsLoader,
            ),
          ..._filmTmdbCastSection(),
          // JavDB 三件（评论/相关清单/在线播放）：只挂影视布局
          // （_filmMoyiDetail，磁力区所在的那套；短剧布局不走
          // 这里），且只在有番号时挂——无番号作品整块不出现。
          if (javdbSectionsVisibleFor(_filmCode))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: JavdbDetailSections(
                code: _filmCode,
                client: _javdb,
                repository: XiuxianAppRepository.shared,
                onPlayLine: _playJavdbOnlineLine,
                localPlans: _localPlansForJavdbSections,
                onAutoPlayLine: _autoPlayJavdbOnlineLine,
                // 进页自动播（2026-11-30）：本站无可播线路
                // 落定后开门，在线搜线第一条可用自动开播。
                entryAutoPlay: _entryAutoPlayOnline,
                // 预约切线（2026-11-30）：片库页开预约模
                // 式，点候选 = 预约，起播判死先切预约线。
                reserveEnabled: true,
                onReserveChanged: (version, line) {
                  _reservedJavdbVersion = version;
                  _reservedJavdbLine = line;
                },
              ),
            ),
          _filmFillEmptyNote(),
        ],
      ),
    );
  }

  /// 大标题行：补全回来的原名与原标题不同时，标题旁出「[翻译]」
  /// 可点切换（只切这一处标题显示，不影响播放器标题）。
  Widget _filmTitleRow() {
    final origin = _fill?.originTitle ?? '';
    final originZh = _fill?.originTitleZh ?? '';
    final hasOrigin = origin.isNotEmpty && origin != _titleText;
    // 有落盘中文译名默认译好呈现，[翻译] 切回原名对照。
    final defaultTitle = originZh.isNotEmpty ? originZh : _titleText;
    final shown = hasOrigin && _showOriginTitle ? origin : defaultTitle;
    if (!hasOrigin) {
      return Text(
        _titleText,
        key: const ValueKey('film-detail-title'),
        style: moyiTitleStyle,
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(
            shown,
            key: const ValueKey('film-detail-title'),
            style: moyiTitleStyle,
          ),
        ),
        const SizedBox(width: 6),
        InkWell(
          key: const ValueKey('film-detail-title-translate'),
          borderRadius: BorderRadius.circular(6),
          onTap: () => setState(() => _showOriginTitle = !_showOriginTitle),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Text(
              '[翻译]',
              style: TextStyle(fontSize: 13, color: moyiGold),
            ),
          ),
        ),
      ],
    );
  }

  /// 信息卡的行（只收真有值的）：照 TG 帖格式排——番号 /
  /// 发行日期 / 长度 / 导演 / 制作商 / 发行商 / 类别
  /// （有码/无码、演员同卡；系列/评分在后）。
  /// 拿到什么显什么，拿不到整行
  /// 隐藏不编造（2026-12-12 用户令）。
  List<({String label, String value, String keyName})> _filmInfoRows() {
    final fill = _fill;
    final rows = <({String label, String value, String keyName})>[];
    final code = _filmCode;
    if (code.isNotEmpty) {
      rows.add((label: '番号', value: code, keyName: 'film-info-code'));
    }
    final censor = censorVerdictOf(code, fill: fill);
    if (censor.isNotEmpty) {
      rows.add((label: '有码/无码', value: censor, keyName: 'film-info-censor'));
    }
    if (fill != null && fill.releaseDate.isNotEmpty) {
      rows.add((
        label: '发行日期',
        value: fill.releaseDate,
        keyName: 'film-info-release-date',
      ));
    }
    if (fill != null && fill.durationText.isNotEmpty) {
      rows.add((
        label: '长度',
        value: fill.durationText,
        keyName: 'film-info-duration',
      ));
    }
    final director = _effectiveDirector();
    if (director.isNotEmpty) {
      rows.add((label: '导演', value: director, keyName: 'film-info-director'));
    }
    if (fill != null && fill.maker.isNotEmpty) {
      rows.add((label: '制作商', value: fill.maker, keyName: 'film-info-maker'));
    }
    if (fill != null && fill.publisher.isNotEmpty) {
      rows.add((
        label: '发行商',
        value: fill.publisher,
        keyName: 'film-info-publisher',
      ));
    }
    // 类别：补全标签为主，站原分类补位，去重合并。
    final categories = <String>[];
    final seenCategories = <String>{};
    for (final tag in [...?fill?.tags, ..._filmCategories()]) {
      final value = tag.trim();
      if (value.isNotEmpty && seenCategories.add(value)) {
        categories.add(value);
      }
    }
    if (categories.isNotEmpty) {
      rows.add((
        label: '类别',
        value: categories.join('、'),
        keyName: 'film-info-categories',
      ));
    }
    final castNames = [for (final a in _mergedCast()) a.name];
    if (castNames.isNotEmpty) {
      rows.add((
        label: '演员',
        value: castNames.join('、'),
        keyName: 'film-info-cast',
      ));
    }
    if (fill != null && fill.series.isNotEmpty) {
      rows.add((label: '系列', value: fill.series, keyName: 'film-info-series'));
    }
    if (fill != null && fill.score.isNotEmpty) {
      rows.add((
        label: '评分',
        value: fill.scoreCount > 0
            ? '${fill.score} · 共 ${fill.scoreCount} 人评分'
            : fill.score,
        keyName: 'film-info-score',
      ));
    }
    return rows;
  }

  /// 信息卡块（带上方间距）：整卡无任何行时整块不占位；评分非空时
  /// 卡片右上角挂金色缎带（照演员库信息卡缎带）。
  List<Widget> _filmInfoCardBlock() {
    final rows = _filmInfoRows();
    if (rows.isEmpty) return const [];
    final score = _fill?.score ?? '';
    return [
      const SizedBox(height: 12),
      Stack(
        key: const ValueKey('film-info-card'),
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: moyiCardDecoration(radius: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final row in rows)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 76,
                          child: Text(
                            '${row.label}：',
                            style: const TextStyle(
                              fontSize: 13,
                              height: 1.5,
                              color: Colors.white54,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            row.value,
                            key: ValueKey(row.keyName),
                            style: const TextStyle(
                              fontSize: 13,
                              height: 1.5,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (score.isNotEmpty)
            Positioned(
              right: 14,
              top: 0,
              child: Container(
                key: const ValueKey('film-info-score-ribbon'),
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
                decoration: const BoxDecoration(
                  color: Color(0xFFF2B33D),
                  borderRadius: BorderRadius.vertical(
                    bottom: Radius.circular(4),
                  ),
                ),
                child: Text(
                  score,
                  style: const TextStyle(
                    color: Color(0xFF4A2F00),
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
        ],
      ),
    ];
  }

  /// 磁力区（2026-11-28 验收线：片库作品按番号反查到磁力就
  /// 要显示）：数据只认补全服务从女优库 detail 带回的
  /// magnetUrls 全量，库里没有就是不画、不编造。逐条列出，
  /// 点按复制链接；115 离线播放在演员库作品详情里走（同一
  /// 番号），这里只做显示与复制，不另接播放链。
  List<Widget> _filmMagnetBlock() {
    final dbMagnets = _fill?.magnets ?? const <String>[];
    final magnets = dbMagnets.isNotEmpty
        ? dbMagnets
        : [for (final hit in _webMagnets) hit.link.url];
    if (magnets.isEmpty) {
      // 网盘没有就找磁力（2026-12-13）：无可播集时明示找源
      // 状态，不静默空区。
      if (_episodes.isEmpty && _filmCode.isNotEmpty) {
        return [
          const SizedBox(height: 12),
          Text(
            _webMagnetSettled
                ? '本站/网盘暂无视频，在线线路与磁力都没找到，稍后再试。'
                : '本站/网盘暂无视频，正在找在线线路与磁力…',
            key: const ValueKey('film-detail-no-video-searching'),
            style: const TextStyle(
              fontSize: 13,
              height: 1.5,
              color: Colors.white70,
            ),
          ),
        ];
      }
      return const [];
    }
    return [
      const SizedBox(height: 12),
      Container(
        key: const ValueKey('film-detail-db-magnets'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: moyiCardDecoration(radius: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              dbMagnets.isNotEmpty ? '磁力链接（女优库）' : '磁力链接（在线补位）',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            if (_autoOfflineNote.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                _autoOfflineNote,
                key: const ValueKey('film-detail-auto-offline-note'),
                style: const TextStyle(fontSize: 12.5, color: Colors.white70),
              ),
            ],
            const SizedBox(height: 4),
            const Text(
              '无视频时已自动离线一条到 115，离线成功实时播放；点按磁力复制链接。',
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: Colors.white54,
              ),
            ),
            for (var i = 0; i < magnets.length; i++)
              InkWell(
                key: ValueKey('film-detail-db-magnet-$i'),
                onTap: () async {
                  await Clipboard.setData(
                      ClipboardData(text: sanitizeMagnetLink(magnets[i])));
                  if (!mounted) return;
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('磁力链接已复制')));
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.cloud_download_outlined,
                        size: 16,
                        color: Colors.white54,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          magnets[i],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Icon(
                        Icons.copy_outlined,
                        size: 15,
                        color: Colors.white54,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    ];
  }

  /// 底线说明：站详情回来且补全已落定，生效简介 / 演员 / 剧照全空
  /// 且信息卡无行时，出这一行（与演员库页同文案），明说没补到、
  /// 播放不受影响；有任一资料时不画。
  Widget _filmFillEmptyNote() {
    if (!_filmDetailDone || !_fillSettled) return const SizedBox.shrink();
    if (_effectiveSynopsis().isNotEmpty) return const SizedBox.shrink();
    if (_mergedCast().isNotEmpty) return const SizedBox.shrink();
    if (_effectiveStills().isNotEmpty) return const SizedBox.shrink();
    if (_filmInfoRows().isNotEmpty || _tmdbFill != null) {
      return const SizedBox.shrink();
    }
    return const Padding(
      padding: EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Text(
        '详细资料暂时没补到（各源都没查到这部片的资料），播放不受影响。',
        key: ValueKey('film-detail-fill-empty-note'),
        style: TextStyle(fontSize: 13, height: 1.5, color: Colors.white70),
      ),
    );
  }

  /// 魔蚁详情头项的海报：96×136 圆角 12 + 紫色描边（对照图里卡片的
  /// 紫色描边）。封面为空时给深紫占位，不拿剧照冒充海报。封面按原
  /// 比例完整放进框里（contain，不裁左右、不拉变形），比例不合的
  /// 空边由同图模糊铺满补齐。
  Widget _filmPoster(String cover) {
    return Container(
      key: const ValueKey('film-detail-poster'),
      width: 96,
      height: 136,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: moyiPurple.withValues(alpha: 0.55), width: 1),
      ),
      child: cover.isEmpty
          ? ColoredBox(
              color: moyiDarkCardFill,
              child: Icon(
                Icons.movie_outlined,
                color: Colors.white54,
                size: 32,
              ),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                // 补边层：同图 cover 铺满整框再模糊，封面比例与框
                // 不合时完整显示不露空边。
                ImageFiltered(
                  imageFilter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                  child: CachedNetworkImage(
                    imageUrl: cover,
                    fit: BoxFit.cover,
                    errorWidget: (_, _, _) =>
                        ColoredBox(color: moyiDarkCardFill),
                    placeholder: (_, _) => ColoredBox(color: moyiDarkCardFill),
                  ),
                ),
                // 主图层：整图按原比例放进框里，不裁左右、不拉变形。
                CachedNetworkImage(
                  imageUrl: cover,
                  fit: BoxFit.contain,
                  errorWidget: (_, _, _) => ColoredBox(
                    color: moyiDarkCardFill,
                    child: Icon(
                      Icons.movie_outlined,
                      color: Colors.white54,
                      size: 32,
                    ),
                  ),
                  placeholder: (_, _) => ColoredBox(color: moyiDarkCardFill),
                ),
              ],
            ),
    );
  }

  /// 参考图式信息胶囊：年份 / 地区优先站内字段，缺失才用 TMDB；
  /// TMDB 评分单独成徽标。没有真数据就不画，不拿分类冒充地区。
  /// 标题下信息行（12.89 用户参考图）：主演/又名/导演一行，
  /// 片商/上市时间/系列一行，小灰签式。有才显、没有留空不
  /// 编造。数据：主演走合并演员（站/补全/元数据），导演走
  /// 生效导演，片商/上市时间/系列/又名走番号补全（本地库
  /// 优先＋站点链，补到写覆盖层），站 extra 兜底。
  List<Widget> _filmMetaLines() {
    final fill = _fill;
    final cast = _mergedCast().map((c) => c.name).take(4).join(' / ');
    final origin = fill?.originTitle ?? '';
    final director = _effectiveDirector();
    final maker = (fill?.maker.isNotEmpty ?? false)
        ? fill!.maker
        : _filmExtra('maker');
    final release = (fill?.releaseDate.isNotEmpty ?? false)
        ? fill!.releaseDate
        : _filmExtra('date');
    final series = fill?.series ?? '';
    final line1 = [
      if (cast.isNotEmpty) '主演：$cast',
      if (origin.isNotEmpty && origin != _titleText) '又名：$origin',
      if (director.isNotEmpty) '导演：$director',
    ];
    final line2 = [
      if (maker.isNotEmpty) '片商：$maker',
      if (release.isNotEmpty) '上市时间：$release',
      if (series.isNotEmpty) '系列：$series',
    ];
    if (line1.isEmpty && line2.isEmpty) return const [];
    const style = TextStyle(fontSize: 12, height: 1.5, color: Colors.white60);
    return [
      const SizedBox(height: 6),
      if (line1.isNotEmpty)
        Text(
          line1.join('  '),
          key: const ValueKey('film-detail-meta-line1'),
          style: style,
        ),
      if (line2.isNotEmpty)
        Text(
          line2.join('  '),
          key: const ValueKey('film-detail-meta-line2'),
          style: style,
        ),
    ];
  }

  List<Widget> _filmInfoCapsules() {
    final meta = _tmdbFill?.metadata;
    final year = _filmExtra('year').isNotEmpty
        ? _filmExtra('year')
        : (meta?.year ?? '');
    final area = _filmExtra('area').isNotEmpty
        ? _filmExtra('area')
        : (meta?.originCountries.isNotEmpty ?? false)
        ? tmdbCountryLabel(meta!.originCountries.first)
        : '';
    final rating = meta?.voteAverage;
    if (year.isEmpty && area.isEmpty && rating == null) return const [];
    Widget capsule(String text, {Key? key, bool ratingBadge = false}) =>
        Container(
          key: key,
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(
            color: ratingBadge
                ? const Color(0xFF01B4E4).withValues(alpha: 0.9)
                : Colors.white.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 12,
              height: 1.4,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        );
    return [
      const SizedBox(height: 8),
      Wrap(
        key: const ValueKey('film-detail-info-capsules'),
        spacing: 6,
        runSpacing: 6,
        children: [
          if (year.isNotEmpty)
            capsule(year, key: const ValueKey('film-detail-year')),
          if (area.isNotEmpty)
            capsule(area, key: const ValueKey('film-detail-area')),
          if (rating != null && rating > 0)
            capsule(
              'TMDB ${rating.toStringAsFixed(1)}',
              key: const ValueKey('film-detail-tmdb-rating'),
              ratingBadge: true,
            ),
        ],
      ),
    ];
  }

  /// TMDB 演员阵容：头像 + 名字 + 角色横滚；无数据整区不画。
  List<Widget> _filmTmdbCastSection() {
    final fill = _tmdbFill;
    final cast = fill?.metadata.cast ?? const [];
    if (fill == null || cast.isEmpty) return const [];
    return [
      Padding(
        key: const ValueKey('film-detail-tmdb-cast-section'),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '演员阵容',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 112,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: cast.length,
                separatorBuilder: (_, _) => const SizedBox(width: 14),
                itemBuilder: (_, index) {
                  final member = cast[index];
                  final avatar = fill.castAvatarUrl(member);
                  return SizedBox(
                    width: 72,
                    child: Column(
                      children: [
                        CircleAvatar(
                          radius: 30,
                          backgroundColor: Colors.white12,
                          backgroundImage: avatar.isEmpty
                              ? null
                              : CachedNetworkImageProvider(avatar),
                          child: avatar.isEmpty
                              ? Text(
                                  member.name.isEmpty
                                      ? '?'
                                      : member.name.characters.first,
                                  style: const TextStyle(color: Colors.white),
                                )
                              : null,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          member.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.white,
                          ),
                        ),
                        if (member.character.isNotEmpty)
                          Text(
                            member.character,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white60,
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    ];
  }

  /// 魔蚁详情区顶部的分类标签行：站原字段 `category` + `tags`
  /// 拆开去重后的横排小标签（`_filmCategories`）。站详情没回来
  /// （标签为空）时整行不占位；回调为空时只展示、不可点。
  List<Widget> _filmCategoryTags() {
    final categories = _filmCategories();
    if (categories.isEmpty) return const [];
    return [
      Wrap(
        key: const ValueKey('film-detail-categories'),
        spacing: 6,
        runSpacing: 6,
        children: [for (final name in categories) _filmCategoryTag(name)],
      ),
      const SizedBox(height: 8),
    ];
  }

  /// 一颗分类标签：紫底 + 紫描边胶囊 + 白字（魔蚁主题深色区里可读）。
  /// 回调在时包一层 InkWell 可点，点后把标签名交给
  /// [onFilmCategoryTap]；回调为空时就是普通展示块。
  Widget _filmCategoryTag(String name) {
    final onTap = widget.onFilmCategoryTap;
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      decoration: BoxDecoration(
        color: moyiPurple.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: moyiPurple.withValues(alpha: 0.6), width: 1),
      ),
      child: Text(
        name,
        style: const TextStyle(fontSize: 12, height: 1.5, color: Colors.white),
      ),
    );
    if (onTap == null) return chip;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('film-detail-category-$name'),
        borderRadius: BorderRadius.circular(99),
        onTap: () => onTap(name),
        child: chip,
      ),
    );
  }

  /// 头区演员行（番号匹配，魔蚁 `_castChipsRow` 同一套）：演员小头像 +
  /// 只留名字（不带角色），点名字走站内标签搜索（与分类标签同一入口）；
  /// 导演跟一只“导演：X” chip。查不到元数据、或既无导演又无演员时
  /// 不占位。放在分类标签行下面、站源卡片上面。
  List<Widget> _filmActorRow() {
    if ((_tmdbFill?.metadata.cast.isNotEmpty ?? false)) return const [];
    // 吃合并演员（番号元数据 + 番号补全 + 站字段，见 _mergedCast）；
    // 导演走生效导演（站字段 → 补全 → 元数据）。都没有时不占位。
    final cast = _mergedCast();
    final director = _effectiveDirector();
    if (cast.isEmpty && director.isEmpty) return const [];
    final onTap = widget.onFilmCategoryTap;
    return [
      const SizedBox(height: 10),
      Wrap(
        key: const ValueKey('film-detail-cast-row'),
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final actor in cast)
            _filmActorChip(actor.name, actor.avatar, onTap),
          if (director.isNotEmpty)
            Chip(
              key: const ValueKey('film-detail-director'),
              label: Text('导演：$director'),
              backgroundColor: moyiPurple.withValues(alpha: 0.35),
              side: BorderSide(color: moyiPurple.withValues(alpha: 0.6)),
              labelStyle: const TextStyle(fontSize: 12, color: Colors.white),
            ),
        ],
      ),
    ];
  }

  /// 一颗演员 chip：小头像（真照片，没有时回落名字首字圆圈）+ 只留名字。
  /// 回调在时可点（站内搜这个演员），回调为空时只展示。
  Widget _filmActorChip(
    String name,
    String avatarUrl,
    ValueChanged<String>? onTap,
  ) {
    final avatar = ActressAvatar(
      avatarUrl: _validAvatarUrl(avatarUrl),
      name: name,
      radius: 12,
    );
    const labelStyle = TextStyle(fontSize: 12, color: Colors.white);
    if (onTap == null) {
      return Chip(
        key: ValueKey('film-detail-cast-$name'),
        avatar: avatar,
        label: Text(name),
        backgroundColor: moyiPurple.withValues(alpha: 0.35),
        side: BorderSide(color: moyiPurple.withValues(alpha: 0.6)),
        labelStyle: labelStyle,
      );
    }
    return ActionChip(
      key: ValueKey('film-detail-cast-$name'),
      avatar: avatar,
      label: Text(name),
      onPressed: () => onTap(name),
      backgroundColor: moyiPurple.withValues(alpha: 0.35),
      side: BorderSide(color: moyiPurple.withValues(alpha: 0.6)),
      labelStyle: labelStyle,
    );
  }

  /// 「站源」行：首行带「站源：」前缀，多线路各占一行（照目标图
  /// MissAV / MissAV镜像两行的样子）。线路名取站原字段，无线路
  /// 信息默认「在线播放」。
  List<Widget> _filmSourceLines(List<String> lines) {
    final widgets = <Widget>[];
    for (var i = 0; i < lines.length; i++) {
      widgets.add(
        Text(
          i == 0 ? '站源： ${lines[i]}' : lines[i],
          key: ValueKey('film-detail-source-$i'),
          style: const TextStyle(
            fontSize: 13,
            height: 1.5,
            color: Colors.white70,
          ),
        ),
      );
    }
    return widgets;
  }

  /// 一起看的取流：与页内内联播放器同一个 contentLoader，不另开一条。
  Future<EpisodeSource> _resolveWatchTogetherSource(Chapter episode) async {
    final loader = widget.contentLoader;
    if (loader == null) throw StateError('这一页没有取流口，开不了房间');
    final payload = await loader(episode.itemId, 'video');
    return EpisodeSource.fromResponse(payload);
  }

  /// 标题行小芯片（2026-12-10 用户令）：「追剧 / 刷剧 / 一起看」跟标题
  /// 同一行平铺，不再占一整行大按钮。
  ///
  /// 尺寸：高 26（原来 44）、字号 12（原来 14）、横向内边距 8（原来
  /// 14）、无图标无下拉箭头，纯文字；颜色照原来（追剧 / 一起看粉紫渐
  /// 变，刷剧棕色 0xFF9C4A2F）。key 照旧，单测按 key 找按钮不受影响。
  /// 文案照用户叫法缩成两字：「追剧」（已收藏时「已追剧」）。
  Widget _titleActionChip({
    required Key key,
    required String label,
    required VoidCallback? onPressed,
    bool gradient = true,
    bool enabled = true,
  }) {
    final active = enabled && onPressed != null;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(13),
        onTap: active ? onPressed : null,
        child: Ink(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            gradient: active && gradient ? moyiPrimaryGradient : null,
            color: active
                ? (gradient ? null : const Color(0xFF9C4A2F))
                : Colors.white.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: active ? Colors.white : Colors.white54,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 标题行右侧的芯片组：追剧常驻（写本机书架，点按切换收藏态）；刷剧
  /// 只在内联播放链完整且有可播集时出现（见 [_shuajuAvailable]）；
  /// 一起看只在内联播放链完整时出现。
  List<Widget> _titleActionChips() {
    final chips = <Widget>[
      ValueListenableBuilder<int>(
        valueListenable: ShelfStore.instance.listenable,
        builder: (context, _, _) {
          final saved = ShelfStore.instance.containsShelfItem(
            kind: widget.shelfKind,
            id: _shelfItemId,
            seriesId: widget.seriesId,
          );
          return _titleActionChip(
            key: const ValueKey('film-detail-follow'),
            label: saved ? '已追剧' : '追剧',
            enabled: !_shelfBusy && widget.seriesId.isNotEmpty,
            onPressed: _toggleShelf,
          );
        },
      ),
    ];
    if (_shuajuAvailable) {
      chips.addAll([
        const SizedBox(width: 6),
        _titleActionChip(
          key: const ValueKey('film-detail-shuaju'),
          label: '刷剧',
          gradient: false,
          onPressed: () => unawaited(_openShuaju()),
        ),
      ]);
    }
    if (widget.inlineVideoPlayback &&
        widget.contentLoader != null &&
        _episodes.isNotEmpty) {
      chips.addAll([
        const SizedBox(width: 6),
        _titleActionChip(
          key: const ValueKey('film-detail-watch-together'),
          label: '一起看',
          onPressed: () => openWatchTogether(
            context,
            title: _titleText,
            eps: _episodes,
            startIndex: _currentIndex.clamp(0, _episodes.length - 1),
            resolver: _resolveWatchTogetherSource,
          ),
        ),
      ]);
    }
    return chips;
  }

  /// 影视区本片剧照：取详情页自带剧照（`FilmSiteDetail.stills`），横排
  /// 滑动，点一张全屏看。站没给剧照就不画本区，不拿封面冒充。
  Widget _filmStillsSection() {
    final stills = _effectiveStills();
    if (stills.isEmpty) {
      return const SizedBox.shrink(
        key: ValueKey('series-detail-stills-section'),
      );
    }
    return SeriesSection(
      key: const ValueKey('series-detail-stills-section'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SeriesSectionHeader(
            title: '本片剧照',
            action: InkWell(
              key: const ValueKey('film-stills-all'),
              borderRadius: BorderRadius.circular(6),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      FilmStillsGalleryPage(stills: stills, title: _titleText),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(
                  '全部 ${stills.length} >',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
              ),
            ),
          ),
          SizedBox(
            height: 96,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: stills.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                final url = ApiClient.instance.absoluteUrl(stills[i]);
                return GestureDetector(
                  onTap: () => _openStill(url),
                  child: Container(
                    width: 160,
                    height: 96,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: moyiPurple.withValues(alpha: 0.55),
                        width: 1,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: CachedNetworkImage(
                      imageUrl: url,
                      width: 160,
                      height: 96,
                      fit: BoxFit.cover,
                      placeholder: (_, _) =>
                          const SizedBox(width: 160, height: 96),
                      errorWidget: (_, _, _) => const SizedBox(
                        width: 160,
                        height: 96,
                        child: Icon(Icons.broken_image),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 红果「全部季」区（运维三件批件三）：只有红果入口注入
  /// seasonsLoader/onSeasonTap 时才画；聚合不足两季或取数失败
  /// 时区块自己收成零高（见 HongguoSeasonsSection）。
  Widget _filmSeasonsSection() {
    final loader = widget.seasonsLoader;
    final onTap = widget.onSeasonTap;
    if (loader == null || onTap == null) {
      return const SizedBox.shrink(
        key: ValueKey('series-detail-seasons-section'),
      );
    }
    return HongguoSeasonsSection(
      loader: () => loader(widget.seriesId),
      onOpenSeason: onTap,
    );
  }

  /// 影视区推荐视频：本站同分类（relatedLoader 那套算法），取 6 个，
  /// 小卡片网格（与魔蚁 `_recommendedSection` 同一套列宽档）。
  /// 没回来或取不到时整块不占位，不留空白块；点卡片进详情页。
  Widget _filmRecommendedSection() {
    // 关联数据优先（12.90）：本地库/JavDB 真作品前 6；
    // 关联为空才回本站同分类推荐（已滤目录卡）。
    final items = _dbRelatedItems.isNotEmpty
        ? _dbRelatedItems.take(6).toList(growable: false)
        : _recommendedItems;
    if (items.isEmpty || (_dbRelatedItems.isEmpty && !_recommendedDone)) {
      return const SizedBox.shrink(
        key: ValueKey('series-detail-recommended-section'),
      );
    }
    return _recommendGrid(
      sectionKey: 'series-detail-recommended-section',
      cardPrefix: 'film-recommended-card',
      title: '推荐视频',
      items: items,
    );
  }

  /// 影视区相关推荐：本站首页（homeRelatedLoader），排除推荐视频区
  /// 已展示的条目与当前这部，取 6 个，小卡片网格。
  /// 没回来或取不到时整块不占位，不留空白块；点卡片进详情页。
  Widget _filmRelatedSection() {
    // 关联数据接下来 6 条；关联已出但不够 7 条就少推，
    // 不回本站首页目录凑（12.90 用户令）。关联为空才回
    // 本站首页推荐（已滤目录卡）。
    final items = _dbRelatedItems.isNotEmpty
        ? _dbRelatedItems.skip(6).take(6).toList(growable: false)
        : _relatedItems;
    if (items.isEmpty || (_dbRelatedItems.isEmpty && !_relatedDone)) {
      return const SizedBox.shrink(
        key: ValueKey('series-detail-related-section'),
      );
    }
    return _recommendGrid(
      sectionKey: 'series-detail-related-section',
      cardPrefix: 'film-related-card',
      title: '相关推荐',
      items: items,
    );
  }

  /// 详情页「作品」区：女优页那种一次几十张的作品卡，海报网格全量画，
  /// 点卡进作品自己的详情页再播（REPORT_V4 方案 A）。
  Widget _filmWorksSection() {
    if (!_worksDone || _worksItems.isEmpty) {
      return const SizedBox.shrink(
        key: ValueKey('series-detail-works-section'),
      );
    }
    return _recommendGrid(
      sectionKey: 'series-detail-works-section',
      cardPrefix: 'film-works-card',
      title: '作品',
      items: _worksItems,
    );
  }

  /// 推荐区小卡片网格（两块推荐区共用，魔蚁 `_recommendedSection` /
  /// `_relatedSection` 同一套列宽档）：列宽档 150→85，390 宽手机 4 列、
  /// 单卡约 82 宽（原横排卡 120 宽）；卡片是影视网格的 HomeMediaCard
  ///（封面 5:7 + 标题两行 + 一行副标题，卡高按 homeCardExtent 算）。
  Widget _recommendGrid({
    required String sectionKey,
    required String cardPrefix,
    required String title,
    required List<DramaSiteItem> items,
  }) {
    final scaler = MediaQuery.textScalerOf(context);
    return SeriesSection(
      key: ValueKey(sectionKey),
      bottom: 8,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SeriesSectionHeader(title: title),
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = (constraints.maxWidth / _recommendColumnWidth)
                  .floor()
                  .clamp(2, 6);
              final tileWidth =
                  (constraints.maxWidth - (columns - 1) * 10) / columns;
              return GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: 10,
                  mainAxisSpacing: 10,
                  mainAxisExtent: homeCardExtent(context, tileWidth, scaler),
                ),
                itemCount: items.length,
                itemBuilder: (_, index) {
                  final item = items[index];
                  return HomeMediaCard(
                    key: ValueKey('$cardPrefix-${item.id}'),
                    item: MediaItem(
                      id: item.id,
                      title: item.title,
                      cover: item.cover,
                      author: '',
                      badge: '',
                      ep: item.remark,
                      kind: 'film',
                      coverHeaders: item.picHeaders,
                    ),
                    coverWidth: tileWidth,
                    onTap: () => _openRelatedFilm(item),
                  );
                },
              );
            },
          ),
        ],
      ),
    );
  }

  /// 点推荐卡进详情页：正在播时先停当前这部（内联播放器停播），
  /// 再走 onOpenRelatedFilm 进新详情页（魔蚁 `_openRelated` 同一套：
  /// 播着片点推荐先停当前，否则旧片音频继续）；没在播时照旧只进详情页。
  Future<void> _openRelatedFilm(DramaSiteItem item) async {
    try {
      await _inlinePlayerKey.currentState?.session.pause();
    } catch (_) {
      // 播放器还没起播或已销毁时 pause 不挡进详情页。
    }
    widget.onOpenRelatedFilm?.call(item);
  }

  void _openStill(String url) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => XpDialogShell(
        title: '查看图片',
        maxWidth: 620,
        maxHeight: MediaQuery.sizeOf(context).height * 0.82,
        contentColor: Colors.black,
        child: Stack(
          children: [
            InteractiveViewer(
              child: CachedNetworkImage(
                imageUrl: url,
                fit: BoxFit.contain,
                errorWidget: (_, _, _) => const Padding(
                  padding: EdgeInsets.all(32),
                  child: Text('剧照加载失败', style: TextStyle(color: Colors.white)),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                icon: const Icon(Icons.close, color: Colors.white),
                onPressed: () => Navigator.pop(dialogContext),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _reviewsSection() => SeriesDetailReviews(
    comments: _comments?.comments ?? const <PlayletComment>[],
    total: _comments?.totalCount ?? _detail.commentCount,
    loading: _commentsLoading,
    failed: _commentsFailed,
    onRetry: () => unawaited(_loadComments()),
    onShowAll: _openAllComments,
  );

  // ---- 收藏 ----

  /// 收藏绑定的来源站 id（`engine:<站>`）；没有来源站时为空串——
  /// 内置短剧那种确实没有站点，才退回纯 seriesId 收藏。
  String get _shelfSourceId {
    final site = widget.shelfSiteId.isNotEmpty
        ? widget.shelfSiteId
        : widget.engineSiteId;
    return site.isEmpty ? '' : 'engine:$site';
  }

  /// 收藏条目的 id：有来源站就是 `engine:<站>:<书目>`，书架点开时能直接
  /// 认出站来回影视播放；没有来源站才退回 seriesId。
  String get _shelfItemId {
    final source = _shelfSourceId;
    return source.isEmpty ? widget.seriesId : '$source:${widget.seriesId}';
  }

  /// 当前集的播放线路记录（收藏保存用，与历史同口径）：
  /// 内嵌正在播时带实际链接，书架打开直接播保存链接不
  /// 重新取流；没在播退到线路名（打开走既有取流）。
  PlayRouteRecord get _currentRoute {
    final site = widget.shelfSiteId.isNotEmpty
        ? widget.shelfSiteId
        : widget.engineSiteId;
    final playing = _inlinePlayerKey.currentState?.session.savedRouteFor(
      source: site,
    );
    if (playing != null && playing.hasSavedUrl) return playing;
    final routeId = _episodes.isEmpty
        ? ''
        : playRouteIdOfEpisodeItemId(
            _episodes[_currentIndex.clamp(0, _episodes.length - 1)].itemId,
          );
    return PlayRouteRecord.of(
      routeId: routeId,
      label: routeId,
      source: site,
      episodeId: _episodes.isEmpty
          ? ''
          : _episodes[_currentIndex.clamp(0, _episodes.length - 1)].itemId,
    );
  }

  Future<void> _toggleShelf() async {
    if (_shelfBusy) return;
    final shelf = ShelfStore.instance;
    if (!shelf.isReady) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('本地收藏暂不可用，请稍后重试')));
      return;
    }
    setState(() => _shelfBusy = true);
    try {
      final isEngine = _shelfSourceId.isNotEmpty;
      final added = await shelf.toggle(
        MediaItem(
          id: _shelfItemId,
          seriesId: widget.seriesId,
          title: _titleText,
          cover: _coverText,
          author: '',
          badge: isEngine
              ? (_shelfSourceId.startsWith('engine:localdb:') ? '本地库' : '')
              : '短剧',
          ep: _detail.episodeLabel,
          kind: widget.shelfKind,
          source: _shelfSourceId,
          // 书架保留播放器当前线路（本地/网盘/在线各存各
          // 的）：当前集 id 的 flag 是线路名，来源类别按来
          // 源站判；打开按原线路续播。
          playRouteOrigin: _currentRoute.origin.wire,
          playRouteId: _currentRoute.routeId,
          playRouteLabel: _currentRoute.label,
          playRouteUrl: _currentRoute.url,
          playRouteHeaders: _currentRoute.headers,
          episodeId: _currentRoute.episodeId.isEmpty
              ? null
              : _currentRoute.episodeId,
        ),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(added ? '已收藏到本机书架' : '已取消收藏')));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('收藏失败，请重试')));
    } finally {
      if (mounted) setState(() => _shelfBusy = false);
    }
  }
}
