import '../services/desktop_platform.dart';
import '../services/hongguo_fallback.dart';
import '../services/audio_floating_routes.dart';
import '../services/app_log.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/audio_extra.dart' show RelatedWork;
import '../models/media_item.dart';
import '../models/playlet_comment.dart';
import '../models/series_detail.dart';
import '../models/related_series.dart';
import '../widgets/player/related_series_sheet.dart';
import 'detail_page.dart' show openBookDetail;
import 'series_detail_page.dart' show SeriesDetailPage;
import '../services/api_client.dart';
import '../services/danmu_api_client.dart';
import '../services/backend_transport.dart' show BackendRequest;
import '../services/decoder_compatibility.dart';
import '../services/hongguo_account_sync.dart';
import '../services/intro_outro_skip.dart';
import '../services/play_route_save.dart';
import '../services/playback_resume.dart';
import '../services/player_panel_preferences.dart';
import '../services/playlet_interaction_posting.dart';
import '../services/watched_episodes.dart';
import '../services/nonvideo_play.dart';
import '../services/web_page_fetch.dart';
import '../services/web_sniff.dart';
import '../services/page_line_playback.dart'
    show PageLineRefreshBudget, isPageLineUrl;
import '../services/screen_awake.dart';
import 'listen_mode_page.dart';
import 'pics_viewer_page.dart';
import 'reader_page.dart';
import '../services/episode_source_cache.dart';
import '../services/fair_memory.dart';
import '../services/drama_cache_preferences.dart';
import '../services/drama_download_store.dart';
import '../services/drama_downloader.dart';
import '../services/connectivity_status.dart';
import 'drama_download_sheet.dart';
import '../services/library_store.dart';
import '../services/native_player.dart';
import '../services/pip_window.dart';
import '../services/playback_fallback.dart';
import '../actress/cross_play_fallback.dart';
import '../services/player_tracks.dart';
import '../services/subtitle_sub_convert.dart';
import '../services/subtitle_online.dart';
import '../services/app_update.dart';
import '../services/playback_issue.dart';
import '../services/player_failure_report.dart';
import '../services/player_history.dart';
import '../services/player_layout_preferences.dart';
import '../services/player_load_diagnostics.dart';
import '../services/player_display_preferences.dart';
import '../services/player_preferences.dart';
import '../services/player_menu_preferences.dart';
import '../services/player_sleep_timer.dart';
import '../services/drama_mute_preferences.dart';
import '../services/hls_ad_filter.dart';
import '../services/fixad_m3u8.dart';
import '../services/danmaku_xml.dart';
import '../services/player_style_config.dart';
import '../services/player_enhance.dart';
import '../services/quality_memory.dart';
import '../services/season_autoplay.dart';
import '../services/swipe_guide_store.dart';
import '../widgets/home/home_design.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/player/playlet_comment_panel.dart';
import '../widgets/player/playlet_comment_composer.dart';
import '../widgets/player/playlet_danmaku_layer.dart';
import '../widgets/player/playlet_danmaku_loader.dart';
import '../widgets/player/playlet_danmaku_settings.dart';
import '../widgets/player/player_persistent_progress.dart';
import '../widgets/player/player_embed_menu.dart';
import '../widgets/player/story_player_panel.dart';
import '../widgets/player/player_feedback.dart';
import '../widgets/player/player_split_panel.dart';
import '../widgets/player/player_toast.dart';
import '../widgets/video_player_chrome.dart';

import 'package:fqapp/widgets/xp/xp_dialog.dart';

part 'player_page_preload.dart';
part 'player_page_progress.dart';

class PlayerPage extends StatefulWidget {
  final String bookId;
  final String kind;
  final String title;
  final String cover;
  final List<Chapter> eps;
  final int startIndex;

  /// Explicit entry position; null preserves the episode's saved progress.
  final Duration? startPosition;
  final Future<Map<String, dynamic>> Function(Chapter)? contentLoader;
  final NativePlayer Function()? playerFactory;
  final ReaderStore? historyStore;
  final SeriesDetail? initialSeriesDetail;
  final PlayerLoadDiagnostics? loadDiagnostics;

  /// 引擎站作用域 id（站点 id）：跳过片头片尾按「站::剧」存设置时
  /// 用它拼剧键。站内入口（drama_site_play）传；其余入口不传，
  /// 只按 bookId 存（平台剧 id 本身全局唯一）。
  final String? sourceScopeId;

  /// 本集取到的地址播放失败时回调：取流层若在页外还有一层解析缓存
  /// （站源的 DramaPlaySourceCache），由入口方据此逐出该集缓存，
  /// 保证静默重试与手动重试都重新解析、不拿死地址重播。页内的
  /// [_sources] 失效由本页自己在 _fail 里做，两层缺一不可。
  final void Function(Chapter episode)? onSourceFailed;

  /// 底部 band 装饰数据的可注入 loader（默认走 ApiClient，best-effort：
  /// 失败就缺省，不打扰播放）。测试注入用。
  final Future<SeriesDetail> Function(String bookId)? seriesLoader;

  /// 弹幕取数的可注入实现（默认走 ApiClient.playletDanmaku）。测试注入用，
  /// 与 [seriesLoader] 同一套缝。
  final Future<PlayletCommentPage> Function(DanmakuFetchRequest request)?
  danmakuFetcher;

  /// 热评取数的可注入实现（默认走 ApiClient.playletHotComments），参数是
  /// 剧集 id 与当前集 vid。测试注入用，与 [danmakuFetcher] 同一套缝。
  final Future<PlayletCommentPage> Function(String seriesId, String vid)?
  hotCommentsLoader;

  /// 官方短剧播放页形态（`apf.xml`）：竖屏无运输条、单击=播放/暂停。
  /// 详情页的电影/电视剧走通用形态（默认 false）。
  final bool shortSeries;

  /// 播放页信息层的 AI 声明行。
  final bool aiGenerated;

  /// 引擎播放页内收藏：非空时播放器顶栏显示收藏按钮；空时不显示
  /// （原站短剧走自己的追剧，不混用引擎书架）。
  final VoidCallback? onAddToShelf;

  /// 进页即全屏（并请求横屏）。官方 feed 卡片右侧的横屏钮不是「观看全集」
  /// 的同一条路：它 `transformToLandActivity` → 起独立
  /// `ShortSeriesLandActivity`（`jq3/x.java:4499-4538`，manifest 锁
  /// `userLandscape`），页面一起来就是横屏全屏。本地用同一个播放页承载，
  /// 靠这个参数在进页时置全屏态。
  final bool openFullScreen;

  /// 借来的全屏页（详情页内嵌播放器交接）：本页只为全屏播放存在，
  /// 退出全屏（底栏全屏键/顶栏返回/系统返回）= 直接退页回详情页，
  /// 由详情页恢复内嵌舞台续播；不落竖屏整页形态（用户 2026-11-27
  /// 实报）。与 [openFullScreen] 成对由交接方传入，普通整页播放
  /// 不传（退出全屏留在页内是那边的既有语义）。
  final bool popOnFullscreenExit;

  /// 离线下载引擎与缓存的注入缝（测试用）。缺省用全局单例 —— 生产环境
  /// 下载队列就是进程级的一个，测试里换成假实现才不碰 Hive 与真网。
  final DramaDownloader? downloader;
  final DramaDownloadStore? store;

  /// 番茄主线取流失败（报错/超时/空地址）时的红果兜底：默认走红果
  /// 网页线（[HongguoFallback]），测试可注入假实现。
  final Future<EpisodeSource?> Function(Chapter episode)? hongguoFallback;

  /// 点播演员库互通换链注入缝（测试用）：本页线路全失效时
  /// 按番号取互通线路（数据库在前、在线搜索在后）。缺省走
  /// [crossPlayLines] 真查库加在线搜。

  final Future<List<CrossPlayLine>> Function(String code)? crossFallbackLoader;

  /// 互动发表层的可注入实现（默认走真实接口）。测试注入用，与
  /// [danmakuFetcher] 同一套缝。
  final PlayletInteractionPosting? interactionPosting;

  const PlayerPage({
    super.key,
    required this.bookId,
    this.kind = 'video',
    required this.title,
    this.cover = '',
    required this.eps,
    required this.startIndex,
    this.startPosition,
    this.contentLoader,
    this.playerFactory,
    this.historyStore,
    this.loadDiagnostics,
    this.sourceScopeId,
    this.onSourceFailed,
    this.seriesLoader,
    this.initialSeriesDetail,
    this.danmakuFetcher,
    this.hotCommentsLoader,
    this.interactionPosting,
    this.shortSeries = false,
    this.aiGenerated = false,
    this.openFullScreen = false,
    this.popOnFullscreenExit = false,
    this.onAddToShelf,
    this.downloader,
    this.store,
    this.hongguoFallback,
    this.crossFallbackLoader,
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  late int _index;
  late String _historyKind = widget.kind;
  int? _activeIndex;
  bool _hasDisplayed = false;
  NativePlayer? _player;
  Timer? _progressTimer;
  // 小米公平运行内存 KILL 广播的刷盘注销函数，见 reader_page.dart。
  VoidCallback? _unregisterFairMemoryFlush;
  bool _initVideo = false;
  bool _paging = false;

  /// 悬浮窗播放中（#24）：应用切后台后画面搬进系统悬浮窗继续播。
  /// 服务在 inactive（仍属前台过渡态）时启动，hidden 确认切后台后显示；
  /// 回前台 / 页面销毁 / 打开听视频时停掉并恢复 Flutter 纹理。
  int? _floatingOwner;
  _FloatingAttempt? _pendingFloating;
  bool get _floating => _floatingOwner != null;

  /// 最近一次生命周期状态：悬浮窗启动是异步的，启动完成时要按当前
  /// 状态收尾（已回前台就立刻停，已切后台就立即显示）。
  AppLifecycleState _lastLifecycleState = AppLifecycleState.resumed;
  Completer<void>? _pagingSettled;
  int? _pendingCompletion;
  NativePlayer? _pendingAutoplay;
  PlaybackIssue? _error;
  PlayerFailureReport? _failureReport;
  String _versionText = '';
  int _loadGeneration = 0;

  /// 红果兜底生效的提示本页只弹一次（每集都弹会盖住画面）。
  bool _hongguoNoticed = false;

  /// 最近一次红果兜不到的原因与它放出的集数（用来把失败提示说具体）。
  HongguoMiss _hongguoMiss = HongguoMiss.none;
  int _hongguoCoveredEpisodes = 0;

  /// 非视频内容改道只做一次：预取与回退阶梯会重复取流，别连推好几个页面。
  bool _nonVideoRouted = false;

  final Stopwatch _watchTime = Stopwatch();
  final List<StreamSubscription<dynamic>> _subs = [];
  Future<void> _releases = Future<void>.value();
  late final EpisodeSourceCache _sources;

  DramaDownloadStore get _downloadStore =>
      widget.store ?? HiveDramaDownloadStore.instance;

  DramaDownloader get _downloader =>
      widget.downloader ?? DramaDownloader.instance;
  late final PlayerLoadDiagnostics _diagnostics;
  PlayerLoadTrace? _loadTrace;
  Timer? _prefetchTimer;
  int? _prefetchQueuedGeneration;

  /// 边看边往后缓存（见 [_scheduleAutoCache]）。
  Timer? _autoCacheTimer;

  /// 已经为哪一集排过自动缓存，避免同一集反复入队。
  int? _autoCacheFor;

  /// 待触发的调度是为哪一集排的（同一集反复出首帧不推迟截止时间）。
  int? _autoCacheTimerIndex;

  /// 播放器最近一次**实际选中**的档位高度（按 [QualityMemory] 的名字套用，
  /// 或用户在画质菜单里换档）。null = 没选过档，播的是上游默认流。
  int? _renditionHeight;
  int? _prefetchAttemptedGeneration;

  /// 静默重试只在这之前发起：网络整个卡死时，加载封面不能一直挂着，
  /// 到点就把错误和「重试」交给用户。重试次数由回退阶梯（A6）
  /// 的已试集合封顶，不再单独计数。
  DateTime _silentRetryUntil = DateTime.now();
  static const _silentRetryWindow = Duration(seconds: 20);

  /// 播放失败自动回退会话（同步批 A6）：一集一份，装载时 reset；
  /// 最近一次失败的分类由 _fail 写入，静默重试按它问阶梯。
  final PlaybackFallbackController _fallback = PlaybackFallbackController();
  PlaybackFailureKind _lastFailureKind = PlaybackFailureKind.other;

  /// 已试判死的线路 flag（取址失败自动换备选线路用，防循环）。
  final Set<String> _triedLineFlags = <String>{};

  /// 已试判死的集下标（无 flag 直链集换备选记账，防来回弹）。
  final Set<int> _triedEpisodeIndexes = <int>{};

  /// 页面线路（91三级/黄果/591AV）播放中签名过期自动换链
  /// 预算：同集现换新链续播，换来的链立刻又死才换备选线。
  final PageLineRefreshBudget _pageLineRefresh = PageLineRefreshBudget();

  /// 点播演员库互通换链（2026-12-20 用户令）：本页线路全
  /// 失效后按番号查演员库数据库线路、再在线搜索同番号线
  /// 路逐条续播。队列按集取一次，试过的地址记账不回锅，
  /// 队列耗尽才落报错。
  final List<CrossPlayLine> _crossQueue = <CrossPlayLine>[];
  final Set<String> _crossTriedUrls = <String>{};
  String? _crossFetchedFor;
  bool _crossFetching = false;
  (String, CrossPlayLine)? _crossOverride;

  /// 首帧看门狗（F1）：create 后 arm、首帧到即解除；到期未出首帧
  /// 以 FirstFrameTimeoutException 走 _fail。此前这一段完全无界：
  /// 源已拿到、播放器既不出首帧也不发错误事件时，加载浮层会无限
  /// 转圈，「已出画后位置不动」的卡死守卫又进不去。
  final FirstFrameDeadline _firstFrameDeadline = FirstFrameDeadline();
  Timer? _firstFrameTimer;

  /// 会话内切软解前记住的解码偏好：退出播放页时恢复，不落盘。
  VideoDecoderPreference? _decoderBeforeFallback;
  bool _lastAutoplay = true;

  /// 当前集快播完时在后台建好的下一集播放器（见 [_updateWarmNext]）。
  _WarmEpisode? _warm;

  /// 「左右滑动可调整进度」首次引导（每台设备一次，`of3/a`）。
  bool _seekHintVisible = false;
  Timer? _seekHintTimer;

  /// 已看集（选集面板灰字）。
  ///
  /// 官方按 **vid 逐集**记录（`hj3/r0.java:445` 的 `bf3.b.b.q(seriesId, vid)`），
  /// 本地同样以**剧集 id** 为准：`_watchedIds` 是持久化的稳定集合，
  /// 渲染时再映射成下标（`watchedIndexes`）。
  /// 曾经这里用「续播点之前的集都算已看」推断，跳集时会标错，已废弃。
  Set<String> _watchedIds = <String>{};
  WatchedEpisodes get _watched =>
      WatchedEpisodes(widget.historyStore ?? LibraryStore.instance);

  /// 底部 band 装饰（官方截图第二十二轮）：完结状态与原著书卡，
  /// best-effort 拉取，失败保持缺省。
  SeriesDetail? _seriesDetail;
  String? _seriesStatus;
  RelatedWork? _originalBook;

  /// 官方入口计数（`SeriesCommentView` 读 `du4.a.e()` 并回写 videoData）；
  /// 0 表示「还没有人评论」，入口按官方文案显示「评论」。
  int _commentCount = 0;
  bool _externalPanelOpen = false;
  bool _switchingSeries = false;

  /// chrome 的 seek 栏（带圆点的进度条）当前在屏与否：chrome 在 build
  /// 里算出、变化时回调进来。常驻进度细条只在它不在屏时显示；
  /// 初始按「在屏」算，免得首帧闪出两条进度。
  final ValueNotifier<bool> _chromeSeekBarVisible = ValueNotifier<bool>(true);

  /// 选集面板头部用的剧信息（官方 `aa8.xml:7-15`）。
  String _seriesTitle = '';
  String _seriesCover = '';
  String _episodeLabel = '';

  /// 官方「画面撑满」（SP `is_fill_screen`）。
  bool _fillScreen = false;

  /// 画面模式（对照 hongguoTV `VideoFrameMode`）：适应 / 等比铺满
  /// 走现有 `is_fill_screen` 通道（见 [_setDisplayMode]）；拉伸铺满
  /// 待播放器布局接线（`player_display_preferences.dart` 文件头）。
  PlayerDisplayMode _displayMode = PlayerDisplayMode.fit;

  /// 用户旋转角（对照 hongguoTV `VideoRotation`）：0°/180° 可直接
  /// 叠加在元数据修正角上；90°/270° 待画面布局接线。
  int _userRotation = 0;

  /// 定时停止（对照 hongguoTV `SleepTimer`）：进程内有效，不落盘，
  /// 由 5 秒进度心跳与每集播完事件驱动（见 [_pollSleepTimer]）。
  final PlayerSleepTimer _sleepTimer = PlayerSleepTimer();

  /// 跨季连播开关（对照 hongguoTV `seasonAutoplay`，默认关）与
  /// 自动连播（对照 `autoNext`，跨季的另一道门）。
  bool _seasonAutoplay = false;
  bool _autoAdvance = true;

  /// 跳过片头片尾（同步批 A7）：本剧设置 + 总开关，进页时随播放
  /// 控制偏好一起读；片尾每集只触发一次，触发过的集记在这里。
  IntroOutroSkipSettings _skipSettings = const IntroOutroSkipSettings();
  bool _skipEnabled = true;
  final Set<String> _outroSkipFiredFor = <String>{};

  String get _skipDramaKey => widget.sourceScopeId == null
      ? widget.bookId
      : '${widget.sourceScopeId}::${widget.bookId}';

  /// 字幕偏移按站记忆的站点 key：引擎/海阔站用 sourceScopeId，
  /// 平台剧统一 'platform' 桶。
  String get _subtitleSiteKey => widget.sourceScopeId ?? 'platform';

  /// 进集/换集恢复该站字幕快照（偏移套已挂字幕；无挂载且同片
  /// 按缓存/本地凭据重挂选中源），失败静默不打扰播放。
  void _restoreSubtitleSnapshot() {
    unawaited(
      SubtitleSiteMemory.restoreForSite(
        _subtitleSiteKey,
        keyword: AutoSubtitle.keywordForTitle(widget.title),
      ),
    );
  }

  /// 官方「默认静音」：**不落盘**，只在进程内（`tm3/b.java:17-20`）。
  bool _defaultMute = PlayerPanelPreferences.defaultMute;

  PlayerHistory get _history =>
      PlayerHistory(widget.historyStore ?? LibraryStore.instance);
  Duration _duration = Duration.zero;
  bool _playing = false;

  /// 本页在「屏幕常亮」账本上的持有者名（见 [ScreenAwake]）。
  final String _screenAwakeOwner = ScreenAwake.owner('player');

  /// 本机是否支持系统画中画（initState 异步查一次，未知前按不支持、
  /// 小窗钮不摆）。与 #24 悬浮窗是两套机制，见 [PipWindowService]。
  bool _pipSupported = false;

  Future<void> _loadPipSupport() async {
    final supported = await PipWindowService.instance.isSupported();
    if (mounted && supported != _pipSupported) {
      setState(() => _pipSupported = supported);
    }
  }

  bool _current(int generation, [NativePlayer? player]) =>
      mounted &&
      generation == _loadGeneration &&
      (player == null || identical(player, _player));

  /// 入页续播点：本机历史与云端记录归并后的结果（见
  /// [PlaybackResume]）。只在入页那次起播里用，切集后不再参考。
  PlaybackResumePoint? _entryResumePoint;

  /// 入页云端跳集只做一次：云端点指到别的集时重起一次 [_loadVideo]，
  /// 避免两边来回跳。
  bool _entryResumeApplied = false;

  /// 学到的失败档位（跨启动记忆）：起播失败记一条，下次起播直接
  /// 跳过该档位。见 [DecoderFallbackPlan]。
  DecoderLessons _decoderLessons = DecoderLessons();

  /// 静默卡死检测（播着、没缓冲、位置 20 秒不动时触发一次降档重建）。
  final PlaybackStallGuard _stallGuard = PlaybackStallGuard();

  /// 互动发表层（默认真实接口）。
  PlayletInteractionPosting get _interactionPosting =>
      widget.interactionPosting ?? PlayletInteractionPosting.defaults();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 小米公平运行内存：KILL 广播到达时刷一次播放进度，避免被杀丢进度。
    _unregisterFairMemoryFlush = FairMemoryService.instance
        .registerFlushHandler(_persistProgress);
    // 看剧期间不许系统按超时息屏；走统一账本，和阅读页/短剧 feed 不互踩。
    unawaited(ScreenAwake.set(_screenAwakeOwner, true));
    unawaited(PlayerPreferences.loadFloatingWindow());
    unawaited(PlayerPreferences.loadPipAutoEnter());
    unawaited(_loadPipSupport());
    // 照录屏改造批：菜单偏好（屏显/播放顺序/长按倍速/常驻进度/字幕
    // 样式）进页读一次；播放顺序变化时同步旧自动连播字段（跨季门禁
    // 与回退链还读它）。
    unawaited(PlayerMenuPreferences.loadAll());
    // 字幕快照恢复（进集）：详情预取挂上的字幕补套该站偏移。
    _restoreSubtitleSnapshot();
    PlayerMenuPreferences.playOrder.addListener(_syncAutoAdvanceFromPlayOrder);
    _index = widget.eps.isEmpty
        ? 0
        : widget.startIndex.clamp(0, widget.eps.length - 1);
    // 入页续播的云端点在下面 [_loadVideo] 的 history 阶段同步读
    // 登录组的缓存（`cachedResumeForSeries`，不发请求）。注意：
    // 播放页不主动调账号服务 `init()`——它在测试区打不开加密箱
    // 会挂起（留一个 pending Timer，测完报「Timer 还在跑」），
    // 生产上初始化由登录页负责；没初始化时缓存就是空的，本机点兜底。
    unawaited(
      DecoderLessonStore.load().then((lessons) {
        _decoderLessons = lessons;
      }),
    );
    // 已看集来自持久化记录，**不**从续播下标推断（F07 的核心修正）。
    unawaited(_loadWatched());
    // 「左右滑动可调整进度」每台设备一次（`of3/a`）。只在 store 已初始化时
    // 判定，测试里未打开的 box 不显示；横滑或超时后写回并隐藏。
    if (SwipeGuideStore.instance.ready &&
        !SwipeGuideStore.instance.seekHintShown) {
      _seekHintVisible = true;
      _seekHintTimer = Timer(const Duration(seconds: 5), _consumeSeekHint);
    }
    _diagnostics = widget.loadDiagnostics ?? PlayerLoadDiagnostics();
    // 失败诊断里要带应用版本：进页时异步取一次缓存住，取不到就留空，
    // 不让版本查询挡起播（与上游 AboutPage.versionText 常量等价的本地落法）。
    unawaited(() async {
      try {
        final version = await AppUpdateChecker.instance.currentVersion();
        if (mounted) _versionText = version.toString();
      } catch (_) {
        // 版本只是诊断附带信息，失败保持空串。
      }
    }());
    _sources = EpisodeSourceCache(
      loader: (episode) async {
        // 互通换链命中的集：直接播互通线路（带原头经本地
        // 代理加工），不回原站取流。
        final cross = _crossOverride;
        if (cross != null && cross.$1 == episode.itemId) {
          final line = cross.$2;
          return EpisodeSource(
            await prepCrossPlayUrl(line),
            '',
            const [],
            null,
            const [],
            line.headers,
            line.url,
          );
        }
        // 这部剧先前已经证明番茄取不到、靠红果兜上的，就别再空等番茄那条：
        // 直接先问红果，红果也给不出才回番茄主线重试一遍。
        if (widget.contentLoader == null &&
            hongguoProvenFor(_fallbackTitle())) {
          final early = await _resolveHongguoFallback(episode);
          if (early != null) return early;
        }
        try {
          final payload =
              await (widget.contentLoader?.call(episode) ??
                  ApiClient.instance.content(
                    episode.itemId,
                    tab: widget.kind == 'manju' ? '漫剧' : '短剧',
                    mode: 'stream',
                    timeout: ApiClient.dramaPlayTimeout,
                  ));
          // 站源给的若不是视频（小说正文 / 漫画图集 / 听书音频），别交给
          // 视频内核（fromResponse 只认 http/https，会直接抛「获取播放
          // 地址失败」）。这里就地改道到对应页面，播放页自己退出。
          if (widget.contentLoader != null) {
            final rawUrl = _rawPlayUrlOf(payload);
            final kind = rawUrl == null
                ? PlayUrlKind.video
                : classifyPlayUrl(rawUrl);
            if (kind != PlayUrlKind.video) {
              _scheduleNonVideoRoute(kind, episode);
              throw const ApiException('这一集不是视频，已切到对应页面');
            }
          }
          return EpisodeSource.fromResponse(payload);
        } catch (error) {
          // 主线拿不到可播地址（报错/超时/空地址）才走红果备线；
          // 兜到就用真地址，兜不到按下面分两句说清：番茄主线自己的接口
          // 现在对匿名设备一律回 200 空 body，报「视频取流失败」等于什么
          // 都没说；站点 loader 的错误则原样上抛（那是站点自己的话）。
          final fallback = await _resolveHongguoFallback(episode);
          if (fallback != null) return fallback;
          if (widget.contentLoader == null) {
            // 番茄主线现在对匿名设备一律回空，红果兜不到时把到底是哪种情况
            // 说清楚：是没这部剧，还是有剧但这集超出红果放出的范围。
            throw ApiException(
              _hongguoMiss == HongguoMiss.beyondEpisodeRange
                  ? '番茄线路暂时不可用；红果只放出前 $_hongguoCoveredEpisodes 集，这一集没有'
                  : '番茄线路暂时不可用，红果也没找到这部剧',
            );
          }
          rethrow;
        }
      },
    );
    if (widget.eps.isEmpty) {
      _error = PlaybackIssue.empty;
    } else {
      unawaited(_loadVideo());
    }
    unawaited(_loadBandExtras());
    unawaited(_loadHotComments());
    unawaited(_loadDanmakuPreference());
    unawaited(_loadDanmakuSettings());
    unawaited(_loadPlaybackControlPreferences());
    // FIXAD 开关值预热：菜单构建读的是同步通知值，进页先加载
    // 一次落盘值，避免上次会话开着而菜单首开显示为关。
    unawaited(FixAdPreference.load());
    // 进度心跳每秒喂一次调度器：进预取区间补拉下一批、落未覆盖处补数。
    // 不挂在 200ms 进度流上，也不逐帧（上批逐帧滚动只属于渲染层）。
    _danmakuProgressTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _maybeSkipOutro();
      if (!_danmakuEnabled || !_playing || !_appActive) return;
      final player = _player;
      if (player == null || player.buffering || _paging || _error != null) {
        return;
      }
      _danmakuLoader.onProgress(player.position.inMilliseconds);
    });
  }

  /// 跳过片尾（同步批 A7）：1 秒心跳里判触发点，每集只触发一次；
  /// 命中后 seek 到总时长，走 completedStream 的既有完播流程
  /// （落进度、修为、定时停止、自动连播都在那条路上，不另起切集）。
  void _maybeSkipOutro() {
    if (!_playing || !_appActive || _paging || _error != null) return;
    final player = _player;
    if (player == null || player.buffering) return;
    if (_index < 0 || _index >= widget.eps.length) return;
    final episodeKey = '${widget.bookId}:${widget.eps[_index].itemId}';
    if (_outroSkipFiredFor.contains(episodeKey)) return;
    final durationMs = player.duration.inMilliseconds;
    if (!outroSkipDue(
      enabled: _skipEnabled,
      settings: _skipSettings,
      positionMs: player.position.inMilliseconds,
      durationMs: durationMs,
      hasNextEpisode: _index + 1 < widget.eps.length,
    )) {
      return;
    }
    _outroSkipFiredFor.add(episodeKey);
    unawaited(player.seek(Duration(milliseconds: durationMs)));
  }

  void _setSkipSettings(IntroOutroSkipSettings settings) {
    setState(() => _skipSettings = settings);
    unawaited(IntroOutroSkipStore.saveFor(_skipDramaKey, settings));
  }

  /// 外挂字幕预处理挂点（.sub 批）：在取源出口统一办——文本
  /// .sub 转 SRT 落缓存、本地文件同目录同名字幕自动配对。
  /// 挂在这里而不是起播流中段：起播流里多插一次 await 会打乱
  /// 预热接管与静默重试的时序（player_warm_next 回归实证）；
  /// 取源出口对起播／预热／离线源一视同仁，create 与默认挂载
  /// 拿到的都是处理后的 subs，externalUrl 比对天然一致。
  /// 全程 best-effort，失败原样返回。
  Future<EpisodeSource> _withPreparedSubs(EpisodeSource source) async {
    final hasSubFile = source.subs.any(
      (sub) => sub.format.toLowerCase() == 'sub',
    );
    final uri = Uri.tryParse(source.url);
    final isLocal = uri != null && uri.scheme == 'file';
    if (!hasSubFile && !isLocal) return source;
    final subs = await prepareExternalSubtitles(
      source.subs,
      videoUrl: source.url,
    );
    return source.withSubs(subs);
  }

  /// 外挂字幕默认挂载（同步批 A8）：轨道是宿主异步就绪的，轮询
  /// 几次等外挂轨出现，按语言偏好挑一条选中；已选中或超时都
  /// 静默收工，任何失败不挡播放（魔蚁同口径）。
  /// 字幕显示总开关关着时不自动挂任何字幕（已关过的用户不强改）。
  /// 无外挂可挂时补内嵌轨默认选中：宿主默认不选内嵌轨，不补的
  /// 话「字幕默认开」对内嵌字幕视频是空话。
  Future<void> _applyDefaultSubtitle(
    NativePlayer player,
    int generation,
    List<ExternalSubtitle> subs,
  ) async {
    if (!PlayerMenuPreferences.subtitleVisible.value) return;
    final preferred = pickDefaultExternalSubtitle(subs);
    for (var attempt = 0; attempt < 6; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!_current(generation, player)) return;
      try {
        final tracks = await player.getTracks();
        if (preferred != null) {
          for (final track in tracks.subtitles) {
            if (track.externalUrl != preferred.url) continue;
            if (!track.selected) {
              await player.selectSubtitleTrack(track.id);
            }
            return;
          }
          // 外挂轨可能还没就绪，等下一轮；最后一轮才回落内嵌轨。
          if (attempt < 5) continue;
        }
        final embedded = pickDefaultEmbeddedSubtitleTrack(tracks.subtitles);
        if (embedded != null) {
          if (!embedded.selected) {
            await player.selectSubtitleTrack(embedded.id);
          }
          return;
        }
      } catch (_) {
        return;
      }
    }
  }

  /// 热评（官方 `SeriesHotCommentView`）：与评论计数同源，来自
  /// `comment/list` 的 `comment_source=4/count=20` 那次请求，
  /// 由 [hotOf] 在本地筛出（**不是接口字段**）。
  List<PlayletComment> _hotComments = const [];

  /// 弹幕（官方 `DanmakuRequestHelper`）：按 vid 取数，时间单位毫秒。
  /// 时间轴对象负责切集清空与去重（官方 container/l.java 的规则）。
  final DanmakuTimeline _danmaku = DanmakuTimeline();
  bool _danmakuEnabled = DanmakuPreference.defaultEnabled;

  /// 弹幕设置（官方 `danmaku_config` 五项，默认值同官方）。
  DanmakuSettings _danmakuSettings = const DanmakuSettings();

  /// 外部加载的弹幕（照录屏改造批 D1/D2）：只活在当前集，切集即
  /// 清空（D4）；与官方弹幕合并进同一时间轴显示。
  List<PlayletComment> _externalDanmaku = const [];

  /// 播放顺序 → 旧自动连播字段的同步（菜单里改顺序时即时跟上）。
  void _syncAutoAdvanceFromPlayOrder() {
    _autoAdvance =
        PlayerMenuPreferences.playOrder.value == PlayOrderMode.autoNext;
  }

  /// 分段预加载 + seek 补数的调度器；一次只飞一个请求，旧响应按
  /// 代际作废。取数实现可注入（[PlayerPage.danmakuFetcher]）。
  late final DanmakuLoader _danmakuLoader = DanmakuLoader(
    fetch: widget.danmakuFetcher ?? _fetchDanmaku,
    onLoad: (page) {
      if (!mounted) return;
      final focus = _player?.position.inMilliseconds ?? 0;
      setState(() {
        final retention = _danmaku.load(page, focusMs: focus);
        if (retention.dropped) {
          _danmakuLoader.noteRetainedRange(
            minOffsetMs: retention.minOffsetMs,
            maxOffsetMs: retention.maxOffsetMs,
            droppedBehind: retention.droppedBehind,
            droppedAhead: retention.droppedAhead,
            emptied: retention.emptied,
          );
        }
      });
    },
  );

  /// 历史进度的 seek 发生在调度器 reset 之前时，先记在这里。
  /// 只对这一集有效，切走就丢。
  int? _danmakuResumeIndex;
  int? _danmakuResumeMs;

  /// 在飞的弹幕请求取消柄：切集与销毁时作废（官方 `w()` dispose 的等价）。
  BackendRequest? _danmakuFlight;

  /// 进度心跳（1 秒节流）。
  Timer? _danmakuProgressTimer;

  /// 底部 band 装饰，一个 `seriesDetail` 请求全出：完结状态
  /// （`series_status`：官方 `SeriesStatus` 1=已完结/0=更新中/3=今日更新/
  /// 4=断更）、原著书卡（`video_relate_book`）与评论计数
  /// （`comment_cnt`，官方入口「评论/抢首评」的判据）。
  /// 自吞异常——band 是装饰，接口再差也不能影响播放。
  Future<void> _loadBandExtras() async {
    final initial = widget.initialSeriesDetail;
    final series = initial != null && !initial.isEmpty
        ? initial
        : await (widget.seriesLoader?.call(widget.bookId) ??
                  ApiClient.instance.seriesDetail(widget.bookId))
              .catchError((Object _) => SeriesDetail.empty);
    if (!mounted) return;
    // 评论计数与评论入口同源：有计数才显示入口（官方该项默认 gone，
    // 由数据驱动显隐，见 res/layout/cjs.xml:11 与 SeriesCommentView.java:479-491）。
    if (series.commentCount > 0) _commentCount = series.commentCount;
    final status = switch (series.status) {
      1 => '已完结',
      0 => '连载中',
      3 => '今日更新',
      4 => '断更',
      _ => null,
    };
    final book = series.originalBook;
    final episodes = series.episodeCount > 0
        ? series.episodeCount
        : widget.eps.length;
    setState(() {
      _seriesDetail = series;
      _seriesStatus = status;
      _seriesTitle = series.title;
      // 自动字幕起播兜底：详情没预取到（直达播放页）时这里搜挂，
      // 同片本会话只试一次、缓存直挂，失败静默。
      unawaited(
        AutoSubtitle.autoMountForTitle(
          series.title.isNotEmpty ? series.title : widget.title,
          siteKey: _subtitleSiteKey,
        ),
      );
      _seriesCover = series.cover;
      _episodeLabel = seriesEpisodeLabel(
        status: series.status,
        count: episodes,
        currentIndex: _index,
      );
      _commentCount = series.commentCount;
      _originalBook = book == null
          ? null
          : RelatedWork(
              kind: 'book',
              id: book.id,
              title: book.title,
              cover: book.cover,
              label: '原著小说',
            );
    });
  }

  /// 官方右栏评论入口：竖屏走底部评论面板（`CommentDialogHelper`）。
  /// 面板数据走短剧剧评链路（`gx1/m.java:168-181`），与播放页共用剧集 id。
  Future<void> _withPlayerOverlay(Future<void> Function() open) async {
    if (_externalPanelOpen || _switchingSeries || !mounted) return;
    setState(() => _externalPanelOpen = true);
    try {
      await open();
    } finally {
      if (mounted) setState(() => _externalPanelOpen = false);
    }
  }

  /// Pause the player while a route pushed from this page is on top, and
  /// resume on return if the page still shows the same episode with the
  /// same player.
  ///
  /// In-app pushes do not change AppLifecycleState, so without this the
  /// video keeps playing behind DetailPage / ReaderPage / AudioPage
  /// (#39). Callers that drive their own load from the pushed route
  /// (detail's onPlayEpisode / onOpenRelatedSeries) update [_index] /
  /// [_switchingSeries] / [_player] synchronously on pop, so the guards
  /// below see their effect before resuming and the resume never fights
  /// their load. A pause failure must not block the navigation.
  Future<void> _pauseWhileRouteOnTop(Future<void> Function() push) async {
    final player = _player;
    final wasPlaying = _playing;
    final indexBefore = _index;
    if (player != null && wasPlaying) {
      try {
        await player.pause();
      } catch (_) {
        // Best-effort: the route still opens; a failed pause only means
        // the video may keep playing behind it.
      }
    }
    if (!mounted) return;
    await push();
    if (!mounted || !wasPlaying) return;
    if (!identical(_player, player)) return;
    if (_index != indexBefore || _switchingSeries) return;
    await player?.play();
  }

  /// 标题行「剧名 >」→ 剧集详情页（官方 `ql3/v0.a1()` 默认分支：
  /// `openShortSeriesDetailActivity`，页面名 `series_detail`）。
  ///
  /// 详情页在上时暂停播放，返回后按原状态续看；从详情再往深走（关联
  /// 原著 → 阅读/听书）时视频也不会在下面一直播（#39）。
  /// 详情页点「继续播放/选集」只是关掉详情并切集，不叠第二个播放器。
  void _openSeriesDetail() {
    if (!widget.shortSeries || widget.bookId.isEmpty) return;
    unawaited(
      _withPlayerOverlay(
        () => _pauseWhileRouteOnTop(
          () => Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => SeriesDetailPage(
                seriesId: widget.bookId,
                kind: widget.kind,
                title: _seriesTitle,
                cover: _seriesCover,
                episodes: widget.eps,
                startIndex: _index,
                watchedIds: _watchedIds,
                initialDetail: _seriesDetail,
                historyStore: widget.historyStore,
                hasPlaybackProgress:
                    (_player?.position.inMilliseconds ?? 0) > 0,
                seriesLoader: widget.seriesLoader,
                onOpenRelatedSeries: (entry) {
                  Navigator.of(context).pop();
                  unawaited(_switchRelatedSeries(entry));
                },
                onPlayEpisode: (index) {
                  // 详情页就在本播放器之上，pop 一次即回到播放页。
                  Navigator.of(context).pop();
                  if (index != _index) _selectEpisode(index);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openRelatedSeries() => _withPlayerOverlay(() async {
    // 横屏与选集抽屉/视频设置同一形态：右侧面板（宽屏上的底部弹层会被拉
    // 成一条通栏）。竖屏仍是官方底部 sheet。
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height;
    final entry = landscape
        ? await RelatedSeriesSheet.showSidePanel(context, widget.bookId)
        : await RelatedSeriesSheet.show(context, widget.bookId);
    if (entry != null && mounted) await _switchRelatedSeries(entry);
  });

  Future<void> _switchRelatedSeries(RelatedSeries entry) async {
    if (!mounted ||
        _switchingSeries ||
        entry.unavailable ||
        entry.id == widget.bookId) {
      return;
    }
    setState(() => _switchingSeries = true);
    final wasPlaying = _playing || _initVideo;
    // Persist before detaching; no old decoder or late autoplay may survive
    // into the next series. Keep the route alive: replacing it would complete
    // the feed's awaited push early and restart its inline player underneath.
    ++_loadGeneration;
    _pendingAutoplay = null;
    _prefetchTimer?.cancel();
    _progressTimer?.cancel();
    _dropWarm();
    _watchTime.stop();
    _loadTrace?.finish('relatedSeries');
    try {
      // Capture progress synchronously, then release even if storage is slow.
      final saved = _persistProgress();
      await _teardownPlayer();
      await saved;
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => SeriesDetailPage(
            seriesId: entry.id,
            kind: entry.kind,
            title: entry.title,
            cover: entry.cover,
            historyStore: widget.historyStore,
            seriesLoader: widget.seriesLoader,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _switchingSeries = false);
        await _loadVideo(autoplay: wasPlaying);
      }
    }
  }

  void _openComments() {
    if (!widget.shortSeries) return;
    unawaited(
      _withPlayerOverlay(
        () => PlayletCommentPanel.show(
          context,
          seriesId: widget.bookId,
          total: _commentCount,
          poster: _interactionPosting,
        ),
      ),
    );
  }

  /// 热评数据：官方与评论计数同源（`comment/list` 的
  /// `comment_source=4/count=20` 那次请求，`a13/w.java:563-599`），
  /// 本地筛出 `dataType in {4,9}` 的条目。best-effort：失败就不显示胶囊。
  ///
  /// 请求按**当前集**的 vid 取（官方 `groupID = jVar.y()` 是单集 vid），
  /// 切集重拉；晚到的旧集响应按 vid 丢弃。
  Future<void> _loadHotComments() async {
    if (!widget.shortSeries || widget.bookId.isEmpty) return;
    final vid = widget.eps.isEmpty ? '' : widget.eps[_index].itemId;
    try {
      final loader = widget.hotCommentsLoader;
      final page = loader != null
          ? await loader(widget.bookId, vid)
          : await ApiClient.instance.playletHotComments(
              widget.bookId,
              vid: vid,
            );
      final current = widget.eps.isEmpty ? '' : widget.eps[_index].itemId;
      if (!mounted || current != vid) return;
      setState(() {
        if (page.totalCount > 0) _commentCount = page.totalCount;
        _hotComments = page.hotComments;
      });
    } catch (_) {
      // 热评是装饰，接口失败不能影响播放。
    }
  }

  /// 热评点击：官方的联动是发 `show_hot_comment_dialog` 并带
  /// `hot_comment_id`/`hot_reply_id`（Reply 型用父评论 id 当
  /// `hot_comment_id`）。本地等价是打开评论面板并滚到该条；
  /// Reply 型再带回复 id，面板自动进楼并用 source=1002 定位楼层。
  void _openHotComment(PlayletComment comment) {
    final isReply = comment.dataType == UgcRelativeType.reply;
    final target = isReply ? comment.parentCommentId : comment.id;
    unawaited(
      _withPlayerOverlay(
        () => PlayletCommentPanel.show(
          context,
          seriesId: widget.bookId,
          total: _commentCount,
          focusCommentId: target,
          focusReplyId: isReply ? comment.id : '',
          poster: _interactionPosting,
        ),
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AudioFloatingRouteScope.configure(context, hidden: true);
    // 画面撑满的缺省值取决于竖/横屏（`FillScreenDataManager.a()` 的
    // `e.q()` 分支），因此要等 MediaQuery 可用之后才能读。
    unawaited(_loadPanelPreferences());
  }

  /// 云端续播上报：本机落盘后，顺手把同一条进度报给登录组
  ///（`HongguoAccountService.reportProgress`，同一集 30 秒内只传一次，
  /// 未登录静默丢弃）。只报红果短剧：剧集 id 与集 id 都必须是纯数字，
  /// 否则服务端直接拒收（登录组 `uploadProgress` 的校验）。
  Future<void> _reportCloudProgress(
    int index,
    Map<String, dynamic> entry,
  ) async {
    if (!widget.shortSeries) return;
    final seriesId = widget.bookId;
    final episodeId = '${entry['episodeId'] ?? ''}';
    if (!RegExp(r'^[0-9]{1,30}$').hasMatch(seriesId) ||
        !RegExp(r'^[0-9]{1,30}$').hasMatch(episodeId)) {
      return;
    }
    final position = entry['position'];
    final duration = entry['duration'];
    final positionMs = position is num
        ? (position.toDouble() * 1000).round()
        : 0;
    final durationMs = duration is num
        ? (duration.toDouble() * 1000).round()
        : 0;
    try {
      await HongguoAccountService.instance.reportProgress(
        seriesId: seriesId,
        episodeId: episodeId,
        episodeIndex: index,
        positionMs: positionMs,
        durationMs: durationMs,
        episodeCount: widget.eps.length,
        title: widget.title,
        cover: widget.cover,
      );
    } catch (_) {
      // 云端续播是 best-effort：失败只影响另一台设备的续播，
      // 本机历史已经落盘，不阻塞播放。
    }
  }

  /// 解码失败记一条教训：当前档位下次起播直接跳过（跨启动生效）。
  /// 只有归类为解码失败（`PlaybackIssue.decoding`）时才记，
  /// 网络/取流失败不记，避免把好的档位误伤。
  void _recordDecoderLesson() {
    final name = _currentVariantName();
    if (name == null || name.isEmpty) return;
    final key = _decoderLessons.remember(
      DecoderFallbackPlan.lessonKeyForName(name),
      null,
      null,
    );
    if (key == null) return;
    unawaited(DecoderLessonStore.save(_decoderLessons));
  }

  /// 静默卡死恢复：降一档清晰度重建播放器（位置从刚落盘的本机
  /// 历史里恢复）。只在播着、没缓冲、位置 20 秒不动时由心跳触发，
  /// 同一集最多两次（[PlaybackStallGuard] 内计数）。
  void _recoverFromStall() {
    if (!mounted || _switchingSeries || _error != null) return;
    unawaited(
      _loadVideo(
        refresh: true,
        autoplay: _lastAutoplay,
        avoidVariant: _currentVariantName(),
      ),
    );
  }

  /// 读取持久化的已看集，并把旧历史记录迁移一次。
  ///
  /// 迁移只标记**旧记录里那一集**，绝不补造中间的集（工单 F07 的硬要求）。
  Future<void> _loadWatched() async {
    if (!widget.shortSeries || widget.bookId.isEmpty) return;
    try {
      final saved = await _history.load(widget.bookId);
      final migrated = await _watched.migrateFromHistory(
        seriesId: widget.bookId,
        saved: saved,
        episodes: widget.eps,
      );
      final ids = await _watched.ids(widget.bookId);
      if (!mounted) return;
      setState(
        () => _watchedIds = migrated.isEmpty ? ids : {...ids, ...migrated},
      );
    } catch (_) {
      // 已看标记是装饰，读不到就当没有。
    }
  }

  /// 标记一集已看（按剧集 id）。同一集只写一次存储：进度保存点里
  /// 含 5 秒定时器，不去重会反复落盘。
  Future<void> _markWatched(int index) async {
    if (!widget.shortSeries ||
        widget.bookId.isEmpty ||
        index < 0 ||
        index >= widget.eps.length) {
      return;
    }
    final id = widget.eps[index].itemId;
    if (id.isEmpty || _watchedIds.contains(id)) return;
    // 进度保存点会在页面销毁（dispose）时触发，元素已 defunct，
    // 不能 setState；直接改字段，可见态由下一次既有 rebuild 带出。
    _watchedIds = {..._watchedIds, id};
    await _watched.mark(widget.bookId, [id]);
  }

  /// 更多面板的两个开关：画面撑满读 SP，默认静音取进程内静态值。
  ///
  /// 两者都只改播放器的表现，不动进度：官方切换后不 pause 也不 seek
  /// （画面撑满 `FillScreenDataManager`；默认静音 `tm3/b`）。
  Future<void> _loadPanelPreferences() async {
    final portrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    final fillScreen = await PlayerPanelPreferences.loadFillScreen(
      portrait: portrait,
    );
    // 画面模式与撑满开关同一份状态：存过档位就按档位走（等比铺满 =
    // 撑满开、完整画面 = 撑满关），没存过就按撑满开关推导档位。
    final savedMode = await PlayerDisplayPreferences.loadMode();
    if (!mounted) return;
    setState(() {
      _fillScreen = fillScreen;
      _defaultMute = PlayerPanelPreferences.defaultMute;
      if (savedMode != null && savedMode.appliableNow) {
        _displayMode = savedMode;
        _fillScreen = savedMode != PlayerDisplayMode.fit;
      } else {
        _displayMode = _fillScreen
            ? PlayerDisplayMode.zoom
            : PlayerDisplayMode.fit;
      }
    });
    // 照录屏改造批：设置页「默认静音」原行写的是另一支偏好
    // （drama_mute_when_cold_start）。入口迁进播放器菜单后以那支为
    // 准对齐一次：盘上有这个键（= 用户动过那一行）才按它初始化，
    // 没动过保持页面现行值，两边都不丢。
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey('drama_mute_when_cold_start')) {
        final muted = prefs.getBool('drama_mute_when_cold_start') ?? false;
        if (mounted && muted != _defaultMute) {
          setState(() => _defaultMute = muted);
          PlayerPanelPreferences.setDefaultMute(muted);
        }
      }
    } catch (_) {
      // 对齐失败不影响起播：保持页面现行值。
    }
  }

  /// 旋转角、跨季开关与自动连播的落盘值（画面模式在
  /// [_loadPanelPreferences] 里与撑满开关一起对齐）。
  Future<void> _loadPlaybackControlPreferences() async {
    final rotation = await PlayerDisplayPreferences.loadRotation();
    final seasonAutoplay = await SeasonAutoplayPreference.load();
    final autoAdvance = await PlayerPreferences.loadAutoAdvance().catchError(
      (Object _) => true,
    );
    final skipEnabled = await IntroOutroSkipStore.loadEnabled();
    final skipSettings = await IntroOutroSkipStore.loadFor(_skipDramaKey);
    final fallbackMode = await PlaybackFallbackMode.load();
    if (!mounted) return;
    setState(() {
      // 存过的 90°/270° 本次还渲染不了（要 chrome 重新排矩形），
      // 先按 0° 起播，不让它在 RotatedBox 里把画面拉变形。
      _userRotation = PlayerRotation.appliableNow(rotation) ? rotation : 0;
      _seasonAutoplay = seasonAutoplay;
      _autoAdvance = autoAdvance;
      _skipEnabled = skipEnabled;
      _skipSettings = skipSettings;
      _fallback.mode = fallbackMode;
    });
  }

  void _setFillScreen(bool enabled) {
    setState(() {
      _fillScreen = enabled;
      _displayMode = enabled ? PlayerDisplayMode.zoom : PlayerDisplayMode.fit;
    });
    unawaited(PlayerPanelPreferences.saveFillScreen(enabled));
    unawaited(PlayerDisplayPreferences.saveMode(_displayMode));
  }

  /// 画面模式切换三档：完整 / 等比铺满 / 拉伸铺满（2026-12-19
  /// 拉伸接通 chrome 布局），全局档同步各区。
  void _setDisplayMode(PlayerDisplayMode mode) {
    setState(() {
      _displayMode = mode;
      _fillScreen = mode != PlayerDisplayMode.fit;
    });
    unawaited(PlayerDisplayPreferences.saveMode(mode));
    unawaited(PlayerPanelPreferences.saveFillScreen(_fillScreen));
  }

  /// 旋转角切换：只认 0°/180°（`RotatedBox` 叠加角，不动画面矩形）；
  /// 90°/270° 待画面布局接线，弹层里已置灰，这里再拦一道。
  void _setUserRotation(int degrees) {
    final normalized = PlayerRotation.normalize(degrees);
    if (!PlayerRotation.appliableNow(normalized)) return;
    setState(() => _userRotation = normalized);
    unawaited(PlayerDisplayPreferences.saveRotation(normalized));
  }

  void _setSeasonAutoplay(bool enabled) {
    setState(() => _seasonAutoplay = enabled);
    unawaited(SeasonAutoplayPreference.save(enabled));
  }

  /// 定时停止到期（分钟档）：暂停当前播放并落一次进度。5 秒进度
  /// 心跳里调用，到期即停，不等下一集；用户手动点播放可恢复，
  /// 计时器本身已经清掉，不会再拦。
  void _pollSleepTimer() {
    if (!_sleepTimer.poll()) return;
    final player = _player;
    if (player != null) unawaited(player.pause());
    if (_floatingOwner case final int owner) {
      unawaited(NativePlayer.updateFloating(owner: owner, playing: false));
    }
    unawaited(_persistProgress());
    if (!mounted) return;
    PlayerToast.show(context, '定时停止：已暂停播放');
  }

  /// 跨季连播的接线点：门禁（跨季开关 + 自动连播 + 末集 + 没被定时
  /// 拦住）已按对照 `finishSeason` 落位；树里没有「季」模型与下一季
  /// 数据源，`hasNextSeason` 目前恒为 false，本轮只落门禁与开关，
  /// 不会误把「相关剧集」当成下一季播。数据源接上后在这里按开关
  /// 加载下一季第一集。
  void _maybeContinueToNextSeason() {
    if (!shouldContinueToNextSeason(
      seasonAutoplay: _seasonAutoplay,
      autoAdvance: _autoAdvance,
      isLastEpisode: true,
      sleepStopped: false,
      hasNextSeason: false,
    )) {
      return;
    }
  }

  /// 画面模式循环（统一菜单行）：完整 → 等比铺满 → 拉伸铺满，
  /// 回新档名给菜单行刷新。
  String _cycleDisplayMode() {
    final appliable = PlayerDisplayMode.values
        .where((mode) => mode.appliableNow)
        .toList();
    final next =
        appliable[(appliable.indexOf(_displayMode) + 1) % appliable.length];
    _setDisplayMode(next);
    return next.label;
  }

  /// 旋转循环（统一菜单行）：当前可落地的只有 0°/180°。
  String _cycleRotation() {
    final next = _userRotation == 0 ? 180 : 0;
    _setUserRotation(next);
    return '$next°';
  }

  /// 解码偏好切换（统一菜单 M12–M14）：落盘 + 以新偏好重载当前集
  /// 生效（create 时才读偏好），并给用户一个明确反馈。
  Future<void> _changeDecoderPreference(
    VideoDecoderPreference preference,
  ) async {
    await DecoderPreferenceCache.set(preference);
    if (!mounted) return;
    PlayerToast.show(context, '解码已切换为${preference.label}，正在重载');
    await _loadVideo(refresh: true);
  }

  void _setDefaultMute(bool enabled) {
    setState(() => _defaultMute = enabled);
    PlayerPanelPreferences.setDefaultMute(enabled);
    // 与设置页原行同一支偏好同写（入口迁移后只有一个值，见
    // _loadPanelPreferences 的对齐）。
    unawaited(DramaMutePreferences.instance.set(enabled));
    // 官方默认静音是「起播时的音量」，切换时立刻作用到当前播放器，
    // 与官方「开启时默认静音/关闭默认静音」的即时反馈一致。
    final player = _player;
    if (player != null) {
      unawaited(
        player.setVolume(enabled ? 0 : 1).catchError((Object _) {
          // 音量设置失败不影响播放，也不该冒泡到 onError。
        }),
      );
    }
  }

  /// 官方开关落盘（`video_danmaku_switch_sp`）。开关状态就绪后才允许
  /// 发首批请求：关闭弹幕的用户一条请求都不该有（官方禁用时根本不建
  /// 弹幕视图）。
  Future<void> _loadDanmakuPreference() async {
    final enabled = await DanmakuPreference.load();
    if (!mounted) return;
    setState(() => _danmakuEnabled = enabled);
    _danmakuLoader.setEnabled(enabled);
    if (enabled) _loadDanmaku();
  }

  /// 弹幕设置（官方 `danmaku_config`）：字号/透明度/速度/行数横竖屏密度。
  Future<void> _loadDanmakuSettings() async {
    final settings = await DanmakuSettings.load();
    if (!mounted) return;
    setState(() => _danmakuSettings = settings);
  }

  /// 弹幕取数的默认实现：每次请求挂一个取消柄，切集/销毁时作废在飞
  /// 请求（`ApiClient.withCancellation` 的既有机制，不另建链路）。
  Future<PlayletCommentPage> _fetchDanmaku(DanmakuFetchRequest request) {
    final flight = BackendRequest();
    _danmakuFlight = flight;
    return ApiClient.instance.withCancellation(flight, () {
      return ApiClient.instance.playletDanmaku(
        request.vid,
        seriesId: widget.bookId,
        startOffsetMs: request.startOffsetMs,
        duration: _duration,
        cursor: request.cursor,
      );
    });
  }

  /// 官方取数（`DanmakuRequestHelper.java:314-329`）：`:group_id` 是当前
  /// vid，剧集 id 进 `business_param.book_id`，时间毫秒。best-effort：
  /// 失败不显示弹幕，不影响播放。调度（预取/补数/竞态）都在
  /// [DanmakuLoader] 里。
  void _loadDanmaku() {
    // 照录屏改造批：拆 shortSeries 形态门——任何入口都尝试取数；
    // 非官方集的 vid 在官方接口取不到弹幕时自然为空，不挡播放。
    if (widget.eps.isEmpty) return;
    final vid = widget.eps[_index].itemId;
    if (vid.isEmpty) return;
    _danmakuFlight?.cancel();
    _danmakuFlight = null;
    // 首批按官方 ON_VIDEO_PLAY 在起始位置取数：初始与切集都是 0，
    // 开关重新打开时按当前集的播放位置续取。历史进度如果已经知道、
    // 但播放器还没把这一集标成活跃，用记下的恢复位置，避免先向 0ms
    // 要一页然后被 hasMore=false 卡住。
    final resumed = _activeIndex == _index;
    final resumeMs = _danmakuResumeIndex == _index ? _danmakuResumeMs : null;
    _danmakuResumeIndex = null;
    _danmakuResumeMs = null;
    final startMs = resumed
        ? (_player?.position.inMilliseconds ?? 0)
        : (resumeMs ?? 0);
    _danmakuLoader.reset(vid: vid, startMs: startMs < 0 ? 0 : startMs);
    // danmu-api 服务消费端：装了市场弹幕服务时按标题自动
    // 匹配外部弹幕并入时间轴（没装 prefs 为空直接回空）。
    final episodeIndex = _index;
    unawaited(
      DanmuApiClient.fetchForTitle(
        title: _seriesTitle.isNotEmpty ? _seriesTitle : widget.title,
        episodeIndex: episodeIndex,
      ).then((entries) {
        if (!mounted || _index != episodeIndex || entries.isEmpty) return;
        _mergeExternalDanmaku(entries);
      }),
    );
  }

  void _rememberDanmakuResume(int index, int positionMs) {
    if (positionMs <= 0) return;
    if (index < 0 || index >= widget.eps.length) return;
    if (_danmakuLoader.videoId == widget.eps[index].itemId) return;
    _danmakuResumeIndex = index;
    _danmakuResumeMs = positionMs;
  }

  /// chrome 上报的最终 seek 目标（官方 `ON_SEEK_FINISH`）：调度器自行
  /// 判断目标是否已被覆盖、是否需要清游标重拉。
  void _onDanmakuSeek(Duration target) {
    _danmakuLoader.onSeek(target.inMilliseconds);
  }

  /// 外部弹幕合并（照录屏改造批 D3）：解析出的条目并进当前时间轴，
  /// 与官方弹幕一起显示；条数回给调用方做提示。
  int _mergeExternalDanmaku(List<PlayletComment> entries) {
    if (entries.isEmpty) return 0;
    _externalDanmaku = [..._externalDanmaku, ...entries];
    setState(() {
      _danmaku.load(entries);
    });
    return entries.length;
  }

  /// 弹幕加载 · 输入 XML 地址（D1）：拉取 → 解析 → 合并。失败如实
  /// 提示，不假装加载成功。
  Future<void> _loadExternalDanmakuFromUrl() async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('输入弹幕 XML 地址'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(hintText: 'https://…（B 站格式弹幕 XML）'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('加载'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (url == null || url.isEmpty || !mounted) return;
    try {
      final response = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      if (!mounted) return;
      if (response.statusCode != 200) {
        PlayerToast.show(context, '弹幕加载失败：服务器返回 ${response.statusCode}');
        return;
      }
      final count = _mergeExternalDanmaku(parseDanmakuXml(response.body));
      PlayerToast.show(context, count > 0 ? '已加载 $count 条弹幕' : '这个地址里没有可用的弹幕');
    } catch (_) {
      if (mounted) PlayerToast.show(context, '弹幕加载失败：地址打不开');
    }
  }

  /// 弹幕加载 · 本地 XML 文件（D2）：系统文件选择器选 .xml → 解析
  /// → 合并。
  Future<void> _loadExternalDanmakuFromFile() async {
    try {
      final file = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(label: '弹幕 XML', extensions: ['xml']),
        ],
      );
      if (file == null || !mounted) return;
      final text = await file.readAsString();
      if (!mounted) return;
      final count = _mergeExternalDanmaku(parseDanmakuXml(text));
      PlayerToast.show(context, count > 0 ? '已加载 $count 条弹幕' : '这个文件里没有可用的弹幕');
    } catch (_) {
      if (mounted) PlayerToast.show(context, '弹幕加载失败：文件读不出来');
    }
  }

  /// 官方开关切换：落盘 + Toast 文案（`i95/i.java:339-346`）。重新打开时
  /// 调度器整池重灌，按当前播放位置续取（官方重新 start 的语义）。
  Future<void> _toggleDanmaku() async {
    final enabled = !_danmakuEnabled;
    setState(() => _danmakuEnabled = enabled);
    _danmakuLoader.setEnabled(enabled);
    if (enabled) _loadDanmaku();
    await DanmakuPreference.save(enabled);
    if (!mounted) return;
    PlayerToast.show(
      context,
      enabled ? danmakuEnabledToast : danmakuDisabledToast,
    );
  }

  /// 选集面板头部下方的关联原著（官方 `a1.java:1819-1828`）。
  ///
  /// 官方三个条件都要满足：配置 `relate_book_in_episodes_dialog`（默认关）、
  /// `videoRelateBook.bookInfo` 非空、且不在 `SeriesDeliverUserRelateBookRevert`
  /// 的回滚实验里。本地只有前两条可判，第三条的开关未接入。
  EpisodeRelateBook? get _episodeRelateBook {
    if (!PlayerStyleConfig.instance.relateBookInEpisodesDialog) return null;
    return _relateBook;
  }

  EpisodeRelateBook? get _relateBook {
    final book = _originalBook;
    if (book == null) return null;
    return EpisodeRelateBook(id: book.id, title: book.title, cover: book.cover);
  }

  /// 原著书卡点击 → 原著详情页（audio 页同一条 MediaItem 跳转链路）。
  ///
  /// 进详情前暂停，返回后按原状态续看；否则视频会在书详情乃至从详情
  /// 再进的阅读/听书下面一直播（#39）。
  void _openOriginalBook() {
    final book = _originalBook;
    if (book == null) return;
    unawaited(
      _pauseWhileRouteOnTop(
        () => openBookDetail(
          context,
          MediaItem(
            id: book.id,
            title: book.title,
            cover: book.cover,
            author: '',
            badge: book.label,
            ep: '',
            kind: 'book',
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    PlayerMenuPreferences.playOrder.removeListener(
      _syncAutoAdvanceFromPlayOrder,
    );
    // 会话内切软解（A6）只在本页有效：退出时把解码偏好缓存恢复原值。
    if (_decoderBeforeFallback != null) {
      DecoderPreferenceCache.current = _decoderBeforeFallback!;
      _decoderBeforeFallback = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    _unregisterFairMemoryFlush?.call();
    _unregisterFairMemoryFlush = null;
    unawaited(ScreenAwake.set(_screenAwakeOwner, false));
    unawaited(_stopFloating());
    _progressTimer?.cancel();
    _prefetchTimer?.cancel();
    _autoCacheTimer?.cancel();
    _dropWarm();
    _danmakuProgressTimer?.cancel();
    _danmakuFlight?.cancel();
    _danmakuLoader.dispose();
    _seekHintTimer?.cancel();
    _chromeSeekBarVisible.dispose();
    _sources.dispose();
    _loadTrace?.finish('disposed');
    ++_loadGeneration;
    _pagingSettled?.complete();
    _pagingSettled = null;
    _watchTime.stop();
    unawaited(_persistProgress());
    unawaited(_teardownPlayer());
    // 提示挂在根 Overlay 上，页面退出必须摘掉，否则会飘到下一页上。
    PlayerToast.hide();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lastLifecycleState = state;
    _loadTrace?.setAppActive(playbackAppIsActive(state));
    _syncWatchClock();
    if (playbackAppIsActive(state)) {
      unawaited(_stopFloating());
      _resumePendingAutoplay();
    } else {
      unawaited(_persistProgress());
      // 系统画中画在播时小窗里就是这个播放器：不另起悬浮窗（两套
      // 小窗机制不叠加）、也不拆预热播放器。
      final inSystemPip = PipWindowService.instance.inPipMode.value;
      // 真正退到后台（不是悬浮窗）就不再占着第二个解码器。
      if (!_floating && !inSystemPip) _dropWarm();
      if (state == AppLifecycleState.inactive) {
        // 悬浮窗在仍属前台的过渡态启动服务（后台启动前台服务会被系统拒绝），
        // 等 hidden 确认切后台后再显示悬浮窗；只是下拉通知栏时 resumed 会
        // 跟着来，服务随即停掉，悬浮窗全程不出现。
        if (_canFloat() && !inSystemPip) unawaited(_startFloating());
      } else if (state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused) {
        if (_floatingOwner case final int owner) {
          unawaited(NativePlayer.showFloating(owner));
        }
      }
    }
    if (state == AppLifecycleState.detached) {
      // 进程要没了：最后再刷一次进度（被杀广播的 FairMemory 兜底
      // 之外，detached 这里也补一次；写不完也认了）。
      unawaited(_persistProgress());
      unawaited(_stopFloating());
    }
    _updatePrefetch();
  }

  /// 是否满足进悬浮窗的条件：开关开 + 正在播 + 播放器就绪。
  bool _canFloat() =>
      !isWindowsDesktop &&
      !_floating &&
      !_externalPanelOpen &&
      !_switchingSeries &&
      PlayerPreferences.floatingWindow.value &&
      _player != null &&
      _playing &&
      _error == null;

  String _episodeTitle() => widget.eps.isEmpty ? '' : widget.eps[_index].title;

  // Install attempt identity synchronously, before allocation or permissions.
  Future<void> _startFloating() {
    final pending = _pendingFloating;
    if (pending != null) return pending.settled.future;
    final player = _player;
    final playerId = player?.playerId;
    if (!_canFloat() ||
        _lastLifecycleState != AppLifecycleState.inactive ||
        player == null ||
        playerId == null) {
      return Future<void>.value();
    }
    final attempt = _FloatingAttempt(player, playerId);
    _pendingFloating = attempt;
    unawaited(_runFloatingStart(attempt));
    return attempt.settled.future;
  }

  bool _currentFloatingStart(_FloatingAttempt attempt) =>
      mounted &&
      identical(_pendingFloating, attempt) &&
      !attempt.retired &&
      identical(_player, attempt.player) &&
      attempt.player.playerId == attempt.playerId &&
      _canFloat() &&
      _lastLifecycleState != AppLifecycleState.resumed &&
      _lastLifecycleState != AppLifecycleState.detached;

  Future<void> _runFloatingStart(_FloatingAttempt attempt) async {
    var accepted = false;
    try {
      final owner = await NativePlayer.allocateFloatingOwner();
      attempt.owner = owner;
      if (!_currentFloatingStart(attempt)) return;
      final allowed = await NativePlayer.canDrawOverlays();
      // A permission result is not authority to start an FGS from hidden/paused.
      if (!allowed ||
          !_currentFloatingStart(attempt) ||
          _lastLifecycleState != AppLifecycleState.inactive) {
        return;
      }
      await NativePlayer.startFloating(
        owner: owner,
        playerId: attempt.playerId,
        title: _seriesTitle.isNotEmpty ? _seriesTitle : widget.title,
        episode: _episodeTitle(),
        playing: _playing,
        hasPrev: _index > 0,
        hasNext: _index + 1 < widget.eps.length,
        positionMs: attempt.player.position.inMilliseconds,
        durationMs: attempt.player.duration.inMilliseconds,
        videoWidth: attempt.player.videoWidth,
        videoHeight: attempt.player.videoHeight,
      );
      if (!_currentFloatingStart(attempt)) return;
      _floatingOwner = owner;
      _pendingFloating = null;
      accepted = true;
      NativePlayer.setFloatingCommandHandler(
        owner: owner,
        onAction: (action) => _handleFloatingRemoteAction(owner, action),
      );
      if (_lastLifecycleState == AppLifecycleState.hidden ||
          _lastLifecycleState == AppLifecycleState.paused) {
        await NativePlayer.showFloating(owner);
        if (!mounted ||
            _floatingOwner != owner ||
            _lastLifecycleState == AppLifecycleState.resumed ||
            _lastLifecycleState == AppLifecycleState.detached) {
          NativePlayer.clearFloatingCommandHandler(owner);
          await NativePlayer.stopFloating(owner);
        }
      }
    } catch (_) {
      // Unsuccessful/late starts compensate their own allocation in finally.
    } finally {
      final pauseOnFailure =
          !accepted &&
          _currentFloatingStart(attempt) &&
          (_lastLifecycleState == AppLifecycleState.hidden ||
              _lastLifecycleState == AppLifecycleState.paused);
      if (pauseOnFailure) {
        try {
          await attempt.player.pause();
        } catch (_) {}
      }
      if (identical(_pendingFloating, attempt)) _pendingFloating = null;
      if (attempt.owner case final int owner when !accepted) {
        await NativePlayer.stopFloating(owner);
      }
      attempt.settled.complete();
    }
  }

  Future<void> _retirePendingFloating() {
    final attempt = _pendingFloating;
    _pendingFloating = null;
    if (attempt == null) return Future<void>.value();
    attempt.retired = true;
    final owner = attempt.owner;
    return owner == null
        ? Future<void>.value()
        : NativePlayer.stopFloating(owner);
  }

  Future<void> _stopFloating() {
    final pending = _retirePendingFloating();
    final owner = _floatingOwner;
    _floatingOwner = null;
    if (owner != null) NativePlayer.clearFloatingCommandHandler(owner);
    return Future.wait<void>([
      pending,
      if (owner != null) NativePlayer.stopFloating(owner),
    ]).then<void>((_) {});
  }

  // Established episode swaps retain the same service/focus owner.
  Future<void> _swapFloatingPlayer(NativePlayer player) async {
    final owner = _floatingOwner;
    final playerId = player.playerId;
    if (owner == null || playerId == null) return;
    try {
      await NativePlayer.swapFloatingPlayer(owner: owner, playerId: playerId);
    } catch (_) {
      if (_floatingOwner == owner) await _stopFloating();
      return;
    }
    if (!mounted || _floatingOwner != owner || !identical(_player, player)) {
      return;
    }
    await NativePlayer.updateFloating(
      owner: owner,
      episode: _episodeTitle(),
      playing: _playing,
      hasPrev: _index > 0,
      hasNext: _index + 1 < widget.eps.length,
      positionMs: player.position.inMilliseconds,
      durationMs: player.duration.inMilliseconds,
    );
  }

  void _handleFloatingRemoteAction(int owner, String action) {
    if (!mounted || _floatingOwner != owner) return;
    final player = _player;
    switch (action) {
      case 'playPause':
        if (player == null) return;
        if (_playing) {
          unawaited(player.pause());
        } else {
          unawaited(player.play());
        }
      case 'prev':
        if (_index > 0) unawaited(_selectEpisode(_index - 1));
      case 'next':
        if (_index + 1 < widget.eps.length) {
          unawaited(_selectEpisode(_index + 1));
        }
      case 'stop':
        if (player != null) unawaited(player.pause());
        unawaited(_stopFloating());
      case 'fullscreen':
        unawaited(_stopFloating());
    }
  }

  void _onPagingChanged(bool paging) {
    if (_paging == paging) return;
    _paging = paging;
    if (paging) {
      _pagingSettled = Completer<void>();
    } else {
      _pagingSettled?.complete();
      _pagingSettled = null;
      final completedGeneration = _pendingCompletion;
      _pendingCompletion = null;
      if (completedGeneration != null &&
          _current(completedGeneration) &&
          _activeIndex == _index) {
        unawaited(
          _selectEpisode(_index + 1, expectedGeneration: completedGeneration),
        );
      } else {
        _resumePendingAutoplay();
      }
    }
    _updatePrefetch();
  }

  /// 首次横滑或超时后收起引导并写回「已显示」（chrome 在
  /// `_startDragSeek`/`_endDragSeek` 里回调）。
  void _consumeSeekHint() {
    _seekHintTimer?.cancel();
    _seekHintTimer = null;
    if (!_seekHintVisible) return;
    setState(() => _seekHintVisible = false);
    unawaited(SwipeGuideStore.instance.markSeekHintShown());
  }

  Future<bool> _waitForPaging(int generation, [NativePlayer? player]) async {
    while (_current(generation, player) && _paging) {
      await _pagingSettled!.future;
    }
    return _current(generation, player);
  }

  bool get _appActive {
    final state = WidgetsBinding.instance.lifecycleState;
    return playbackAppIsActive(state);
  }

  void _resumePendingAutoplay() {
    final generation = _loadGeneration;
    unawaited(
      _tryAutoplay(generation).catchError((Object error) {
        _fail(error, generation);
      }),
    );
  }

  Future<void> _tryAutoplay(int generation) async {
    final player = _pendingAutoplay;
    if (isWindowsDesktop && player != null) {
      AppLog.d(
        'desktop-autoplay',
        'active=$_appActive lifecycle=${WidgetsBinding.instance.lifecycleState} paging=$_paging current=${_current(generation, player)}',
      );
    }
    if (player == null ||
        !_current(generation, player) ||
        (!_appActive && !_floating) ||
        _paging) {
      return;
    }
    _pendingAutoplay = null;
    _loadTrace?.playRequested();
    await player.play();
    if (_current(generation, player) && !_appActive && !_floating) {
      // The lifecycle can change while the platform acknowledges play.
      _pendingAutoplay = player;
      await player.pause();
    }
  }

  bool _canPrefetch(int generation, NativePlayer player) =>
      _current(generation, player) &&
      !_switchingSeries &&
      _appActive &&
      !_paging &&
      !_initVideo &&
      _error == null &&
      _activeIndex == _index &&
      player.firstFrameRendered &&
      player.playing &&
      !player.buffering &&
      _index + 1 < widget.eps.length;

  void _updatePrefetch() {
    final generation = _loadGeneration;
    final player = _player;
    if (player == null || !_canPrefetch(generation, player)) {
      _prefetchTimer?.cancel();
      _prefetchTimer = null;
      return;
    }
    if (_prefetchTimer != null ||
        _prefetchQueuedGeneration == generation ||
        _prefetchAttemptedGeneration == generation) {
      return;
    }
    final next = widget.eps[_index + 1];
    _prefetchTimer = Timer(const Duration(milliseconds: 750), () {
      _prefetchTimer = null;
      if (!_canPrefetch(generation, player)) return;
      _prefetchQueuedGeneration = generation;
      unawaited(
        _sources
            .prefetch(
              next,
              stillWanted: () {
                if (!_canPrefetch(generation, player)) return false;
                _prefetchAttemptedGeneration = generation;
                return true;
              },
            )
            .whenComplete(() {
              if (_prefetchQueuedGeneration == generation) {
                _prefetchQueuedGeneration = null;
              }
              if (_current(generation, player)) _updatePrefetch();
            }),
      );
    });
  }

  /// 挂上首帧看门狗：到期仍没出首帧（含一直 buffering）就把这次
  /// 装载按「加载超时无画面」失败掉，交给 _fail 的回退阶梯与错误
  /// 层，并随 _fail 既有路径失效页内坏地址缓存。后台/翻页中帧本
  /// 来就不会渲染，不判卡死，顺延一个窗口再看。
  void _armFirstFrameWatchdog(NativePlayer player, int generation) {
    _firstFrameTimer?.cancel();
    _firstFrameDeadline.arm(DateTime.now());
    _firstFrameTimer = Timer(_firstFrameDeadline.timeout, () {
      _firstFrameTimer = null;
      if (!_current(generation, player)) return;
      if (player.firstFrameRendered) return;
      if (!_appActive || _paging) {
        _armFirstFrameWatchdog(player, generation);
        return;
      }
      if (!_firstFrameDeadline.expired(DateTime.now())) return;
      _fail(const FirstFrameTimeoutException(), generation);
    });
  }

  void _satisfyFirstFrameWatchdog() {
    _firstFrameDeadline.satisfy();
    _firstFrameTimer?.cancel();
    _firstFrameTimer = null;
  }

  void _disarmFirstFrameWatchdog() {
    _firstFrameDeadline.disarm();
    _firstFrameTimer?.cancel();
    _firstFrameTimer = null;
  }

  void _onFirstFrame(NativePlayer player, int generation) {
    if (!_current(generation, player) || !player.firstFrameRendered) return;
    _satisfyFirstFrameWatchdog();
    _loadTrace?.firstFrame();
    if (!_initVideo && _activeIndex == _index) {
      _loadTrace?.finish('firstFrame');
      if (!_hasDisplayed) {
        // Native create acknowledges preparation, not a usable CDN/decoder.
        // Keep the previous resume record until this episode is visible.
        // Note: .agents/notes/implemented/bug-fix/2026-09-17-reviewed-runtime-boundaries.md
        _hasDisplayed = true;
        // 首帧只更新续播记录。官方「已看」= `video_progress` SP 有该 vid 的
        // 条目（`com/dragon/read/video/d.java:56-58`），而 SP 只在**暂停/
        // 切集/保存进度**时写入（`video/d.java:122-126` 的调用点）——
        // 播放开始不写。因此已看标记挂在 _persistProgress 的保存点上，
        // 不在首帧（工单 F07「未出首帧/看完即走」用例）。
        unawaited(_persistProgress(markWatched: false));
        _syncWatchClock();
      }
    }
    _updatePrefetch();
    _updateWarmNext();
    _scheduleAutoCache(player);
  }

  Future<void> _teardownPlayer() {
    _disarmFirstFrameWatchdog();
    unawaited(_retirePendingFloating());
    // 这一集的调度还没到点就作废：换集/换流后的 2 秒不该再去排它。
    _autoCacheTimer?.cancel();
    _autoCacheTimer = null;
    _autoCacheTimerIndex = null;
    final old = _player;
    _player = null;
    _activeIndex = null;
    _hasDisplayed = false;
    _pendingAutoplay = null;
    _pendingCompletion = null;
    final cancellations = [
      for (final subscription in _subs) subscription.cancel(),
    ];
    _subs.clear();
    final release = () async {
      await Future.wait(cancellations);
      if (old != null) {
        try {
          if (old.isCreated) await old.pause();
        } finally {
          await old.dispose();
        }
      }
    }();
    // Every new session waits for all previously detached players, even if a
    // later request supersedes the request which initiated their teardown.
    _releases = Future.wait([
      _releases,
      release,
    ]).then<void>((_) {}).catchError((Object _) {});
    return _releases;
  }

  /// [silent] 是 [_retrySilently] 发起的重试：不重置重试次数，
  /// [avoidVariant] 是刚失败的那一档（清晰度名；站源主地址不在
  /// variants 表里时传主地址本身，见 variantAfterFailure）。
  Future<void> _loadVideo({
    bool refresh = false,
    bool autoplay = true,
    bool silent = false,
    String? avoidVariant,
  }) async {
    if (!mounted || _switchingSeries || widget.eps.isEmpty) return;
    _loadTrace?.finish('superseded');
    final generation = ++_loadGeneration;
    final index = _index;
    final episode = widget.eps[index];
    if (!silent) {
      _silentRetryUntil = DateTime.now().add(_silentRetryWindow);
      // 新的一集一次回退会话（A6）：阶梯已试清零，档位保持已读值。
      _fallback.reset();
    }
    _lastAutoplay = autoplay;
    final trace = _loadTrace = _diagnostics.begin(
      attempt: generation,
      episode: index + 1,
      trigger: silent
          ? 'autoRetry'
          : refresh
          ? 'retry'
          : generation == 1
          ? 'initial'
          : 'switch',
      appActive: _appActive,
    );
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
    final upcoming = upcomingChapters(widget.eps, index);
    _sources.retainOnly({
      episode.itemId,
      for (final chapter in upcoming) chapter.itemId,
    });
    _progressTimer?.cancel();
    _watchTime.stop();
    unawaited(_persistProgress());
    final release = _teardownPlayer();
    // 重试一律重新取流：预热的播放器可能就是用旧地址建的。
    final warm = refresh ? null : _takeWarm(episode.itemId);
    if (refresh) _dropWarm();
    _watchTime.reset();
    setState(() {
      _initVideo = true;
      _error = null;
      _failureReport = null;
      _duration = Duration.zero;
      _playing = false;
    });

    NativePlayer? candidate;
    NativePlayer? adopted;
    try {
      EpisodeSource? warmSource;
      if (warm != null) {
        trace.source = 'warm';
        // 通常早已就绪；还在建的话，等它比从头再建一遍快。
        final ok = await warm.ready;
        if (ok && warm.player.lastError == null && _current(generation)) {
          adopted = warm.player;
          warmSource = warm.source;
        } else {
          unawaited(warm.player.dispose());
          if (!_current(generation)) return;
        }
      }
      final EpisodeSource source;
      int? renditionHeight;
      if (warmSource != null) {
        source = warmSource;
        renditionHeight = warm!.renditionHeight;
      } else {
        (source, renditionHeight) = await _episodeSource(
          episode,
          refresh: refresh,
          avoidVariant: avoidVariant,
          trace: trace,
        );
      }
      if (!_current(generation)) {
        await adopted?.dispose();
        return;
      }
      // 本集地址拿到手再发往后 5 集的预取：预取先发会抢在当前集前面
      // （取流顺序变成 2、3、1…），慢接口下还会拖首帧。
      _prefetchUpcomingSources(index, upcoming);
      _currentSource = source;
      // 回退阶梯按本集实际条件收窄（A6）：没有第二路流就去掉
      // 换变体步；当前已是软解就去掉换解码路步。
      _fallback.configure(
        ladder: <PlaybackFallbackStep>[
          PlaybackFallbackStep.refreshSource,
          if (source.variants.any((v) => v.url != source.url))
            PlaybackFallbackStep.switchVariant,
          if (DecoderPreferenceCache.current != VideoDecoderPreference.software)
            PlaybackFallbackStep.decoderSoft,
        ],
      );
      // 取流响应携带的分集方向：目录里没有时由它补上「全屏观看」的判据。
      if (source.vertical case final bool vertical) {
        _episodeVerticals[episode.itemId] = vertical;
      }
      // 每次装载都重新认领：换集后没选过档就是 null，不留上一集的高度。
      _renditionHeight = renditionHeight;
      final sourceUri = Uri.tryParse(source.url);
      final isRemote =
          sourceUri != null &&
          (sourceUri.scheme == 'http' || sourceUri.scheme == 'https') &&
          sourceUri.host.isNotEmpty;
      if (!isRemote && sourceUri?.scheme != 'file') {
        throw const ApiException('获取播放地址失败');
      }
      trace.stage('releaseWait');
      await release;
      if (!_current(generation)) {
        await adopted?.dispose();
        return;
      }
      trace.stage('history');
      Map<String, dynamic>? saved;
      try {
        saved = await _history.load(widget.bookId);
      } catch (_) {
        // Local storage is optional for starting a video.
      }
      // 入页续播：本机 + 云端归并（[PlaybackResume.resolve]），云端读
      // 登录组的缓存（不发请求、不等 init）。只在云端点赢了、且指到
      // 别的集时重起一次；本机点指到别的集时沿用旧行为（播 startIndex），
      // 不跳集。显式入口（startPosition）优先，不跳集。
      if (!_hasDisplayed &&
          widget.shortSeries &&
          widget.startPosition == null) {
        final cloud = HongguoAccountService.instance.cachedResumeForSeries(
          widget.bookId,
        );
        final point = PlaybackResume.resolve(
          saved: saved,
          cloud: cloud,
          seriesId: widget.bookId,
          episodes: widget.eps,
        );
        if (point != null && point.episodeIndex == index) {
          _entryResumePoint = point;
        } else if (point != null &&
            point.fromCloud &&
            point.episodeIndex != index &&
            !_entryResumeApplied) {
          _entryResumeApplied = true;
          _entryResumePoint = point;
          await adopted?.dispose();
          if (!_current(generation)) return;
          setState(() => _index = point.episodeIndex);
          unawaited(_loadVideo(autoplay: autoplay, refresh: refresh));
          return;
        }
      }
      trace.stage('pagingBeforeCreate');
      if (!await _waitForPaging(generation)) {
        await adopted?.dispose();
        return;
      }
      if (saved?['kind'] == 'manju') _historyKind = 'manju';
      // 起播位置要在 create 之前算：原生把它当初始播放位置，在 prepare() 之前
      // 应用，避免「先按 0 开流、再 seek 到存档进度」多出来的一次开流往返。
      // 锚点等 create 成功后再消费：创建失败重试时它是唯一比历史存档新的进度。
      final pendingResume = _listenResume;
      final listenResumeMs = pendingResume != null && pendingResume.$1 == index
          ? pendingResume.$2.inMilliseconds
          : -1;
      final rawPosition = saved?['position'];
      final savedPosition = rawPosition is num ? rawPosition.toDouble() : 0.0;
      final rawDuration = saved?['duration'];
      final savedDuration = rawDuration is num && rawDuration.isFinite
          ? rawDuration.toDouble()
          : 0.0;
      final initialPosition = !_hasDisplayed && index == widget.startIndex
          ? widget.startPosition
          : null;
      // 入页续播点（本机 + 云端归并）：显式入口（听书回传/调用方
      // startPosition）优先于它；它只对入页那一集生效。
      final entryPoint =
          _entryResumePoint != null && _entryResumePoint!.episodeIndex == index
          ? _entryResumePoint
          : null;
      final requestedMs = listenResumeMs >= 0
          ? listenResumeMs.toDouble()
          : initialPosition?.inMilliseconds.toDouble() ??
                (entryPoint != null
                    ? entryPoint.positionMs.toDouble()
                    : savedPosition * 1000);
      final resumeDurationMs = entryPoint != null && entryPoint.durationMs > 0
          ? entryPoint.durationMs.toDouble()
          : savedDuration * 1000;
      // 记录已播到末尾的不给起播位置（从头播）；记录没时长时由首个时长事件再校正。
      var startMs =
          (listenResumeMs >= 0 ||
                  initialPosition != null ||
                  resumeEpisodeIndex(saved, widget.eps) == index ||
                  (entryPoint != null && entryPoint.positionMs > 0)) &&
              requestedMs.isFinite &&
              requestedMs > 0 &&
              requestedMs < 0x7fffffffffffffff &&
              (resumeDurationMs <= 0 || requestedMs < resumeDurationMs)
          ? requestedMs.round()
          : null;
      // 跳过片头（A7）：起播位置落在片头内时直接改写初始位置，
      // 省掉开流后再 seek 的一次往返；续播点已越过片头时判定
      // 返回 null，不回拉。总时长只知存档值，未知时片头先行。
      final introTarget = introSkipTargetMs(
        enabled: _skipEnabled,
        settings: _skipSettings,
        startMs: startMs ?? 0,
        durationMs: resumeDurationMs.round(),
      );
      if (introTarget != null) startMs = introTarget;
      trace.stage('create');
      final player = candidate =
          adopted ?? widget.playerFactory?.call() ?? NativePlayer();
      _player = player;
      if (adopted == null) {
        await player.create(
          source.url,
          source.keyHex,
          startMs: startMs,
          subtitles: source.subs,
        );
      } else if (startMs != null) {
        // 预热时还不知道续播点，按 0 建的；有续播点就在起播前跳过去。
        await player.seek(Duration(milliseconds: startMs));
      }
      if (!_current(generation, player)) {
        await player.dispose();
        return;
      }
      if (player.lastError case final Object error) throw error;
      if (_listenResume == pendingResume) _listenResume = null;
      trace.stage('initialize');
      _subscribe(player, generation, startMs: startMs);
      _onFirstFrame(player, generation);
      _armFirstFrameWatchdog(player, generation);
      // 外挂字幕默认挂载（A8）：按语言偏好挑一条，轨道就绪后选中；
      // 无外挂时补内嵌轨默认选中；字幕显示开关关着时不挂。
      // 全程 best-effort，失败不挡播放。
      unawaited(_applyDefaultSubtitle(player, generation, source.subs));
      setState(() {});
      var rate = 1.0;
      try {
        rate = await PlayerPreferences.loadPlaybackRate();
      } catch (_) {}
      if (!_current(generation, player)) return;
      await player.setRate(rate);
      if (!_current(generation, player)) return;
      // 官方「默认静音」是**起播音量**（`tm3/b.java:17-20` 的静态标志），每次新建
      // 播放器都要重新套一遍。音量失败不能拖垮播放：官方音量只是表现层。
      try {
        await player.setVolume(_defaultMute ? 0 : 1);
      } catch (_) {
        // 忽略：默认音量不成立时保持播放器的默认音量。
      }
      if (!_current(generation, player)) return;

      final knownMs = player.duration.inMilliseconds;
      if (startMs != null && knownMs > 0 && startMs >= knownMs) {
        await player.seek(Duration.zero);
        if (!_current(generation, player)) return;
      }
      if (startMs != null && (knownMs == 0 || startMs < knownMs)) {
        // chrome 的 onSeeked 只覆盖手势；恢复进度不通知的话，首批 hasMore=false 后
        // 调度器仍停在 0ms，目标位置补不到。越界（已 seek 到 0）时不设锚点。
        _rememberDanmakuResume(index, startMs);
        if (widget.shortSeries &&
            _danmakuLoader.videoId == widget.eps[index].itemId) {
          _danmakuResumeIndex = _danmakuResumeMs = null;
          _onDanmakuSeek(Duration(milliseconds: startMs));
        }
      }

      trace.stage('pagingBeforePlay');
      if (!await _waitForPaging(generation, player)) return;
      setState(() {
        _activeIndex = index;
        _duration = player.duration;
        _playing = player.playing;
        _initVideo = false;
      });
      trace.stage('autoplayWait');
      _onFirstFrame(player, generation);
      _pendingAutoplay = autoplay ? player : null;
      if (_floating) await _swapFloatingPlayer(player);
      if (!_current(generation, player)) return;
      await _tryAutoplay(generation);
      if (!_current(generation, player)) return;
      _onFirstFrame(player, generation);
      _updatePrefetch();
      _syncWatchClock();
      // 系统画中画参数先同步一帧：起播后立刻按 Home 也能自动进窗。
      unawaited(
        PipWindowService.instance.updateParams(
          videoWidth: player.videoWidth,
          videoHeight: player.videoHeight,
          playbackActive: _playing,
        ),
      );
      _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        // A paused episode must not keep re-stamping its history record.
        // 5s 心跳与听书页一致：暂停/切集/退出都另有即时保存，只在这里兜底。
        if (_playing) {
          unawaited(_persistProgress());
        }
        // 系统画中画参数保鲜：自动进窗靠原生持有的这份参数（比例随
        // 尺寸到手刷新、播放态随暂停/恢复刷新），5 秒一同步足够。
        unawaited(
          PipWindowService.instance.updateParams(
            videoWidth: _player?.videoWidth ?? 0,
            videoHeight: _player?.videoHeight ?? 0,
            playbackActive: _playing,
          ),
        );
        // 静默卡死：播着、没缓冲、位置 20 秒不动，降一档重建。
        // 误触发的代价只是一次重建（位置从刚落盘的历史恢复）。
        if (_playing &&
            _player != null &&
            !_player!.buffering &&
            _hasDisplayed &&
            _error == null &&
            _stallGuard.offer(
              episodeId: widget.eps[_index].itemId,
              positionMs: _player!.position.inMilliseconds,
              playing: _playing,
              buffering: _player!.buffering,
              now: DateTime.now(),
            )) {
          _recoverFromStall();
        }
        _pollSleepTimer();
        _updateWarmNext();
      });
    } catch (error) {
      if (_current(generation)) {
        _fail(error, generation);
      } else {
        await candidate?.dispose();
      }
    }
  }

  void _fail(Object error, int generation) {
    if (!_current(generation)) return;
    // 回退阶梯（A6）按这次失败的分类走，先记下来。
    _lastFailureKind = classifyPlaybackFailure(error);
    // 解码失败记一条教训：当前档位下次起播直接跳过（跨启动生效）。
    if (PlaybackIssue.fromError(error) == PlaybackIssue.decoding) {
      _recordDecoderLesson();
    }
    final errorCode = error is NativePlaybackException ? error.errorCode : null;
    final httpStatusCode = switch (error) {
      NativePlaybackException() => error.httpStatusCode,
      ApiException() => error.statusCode,
      _ => null,
    };
    _loadTrace?.fail(
      errorCode: errorCode,
      httpStatusCode: httpStatusCode,
      errorCategory: switch (error) {
        FormatException() => 'format',
        StateError() => 'state',
        _ => PlaybackIssue.fromError(error).name,
      },
    );
    _sources.invalidate(widget.eps[_index].itemId);
    // 页外解析缓存（站源）同步逐出：否则重试时页内缓存虽已失效，
    // loader 仍会命中页外缓存把同一条死地址秒回（取址阶段 0ms）。
    widget.onSourceFailed?.call(widget.eps[_index]);
    if (_retrySilently()) return;
    if (_tryPostDisplayDecoderFallback()) return;
    // 页面线路播放中签名过期/403：同集重新取流现换新链、
    // 带进度续播，不判死换源（2027-01-01 用户令自动实时
    // 更新）。取流走 contentLoader 现备地址，页面线每次都
    // 现换签名链。预算防死循环，耗尽落回下面自动换线。
    if (!_switchingSeries &&
        isPageLineUrl(_currentSource?.originalUrl ?? '')) {
      final position = _player?.position ?? Duration.zero;
      final duration = _player?.duration ?? Duration.zero;
      final nearEnd =
          duration > Duration.zero &&
          position > Duration.zero &&
          duration - position <= const Duration(seconds: 5);
      if (!nearEnd &&
          _pageLineRefresh.tryRefresh(
            widget.eps[_index].itemId,
            position,
          )) {
        if (position > Duration.zero) {
          _listenResume = (_index, position);
        }
        unawaited(_persistProgress());
        unawaited(
          _loadVideo(refresh: true, autoplay: _lastAutoplay, silent: true),
        );
        return;
      }
    }
    // 自动换备选线路（2026-12-20 用户令全部区域线路失效自动
    // 切换）：出画前失败、已出画中途失效都切集表里下一条没
    // 试过的线路同序号集续播，位置带过去；全部线路试完才落
    // 报错。快播完（剩 5 秒内）报错不换线，免得片尾反复重开。
    if (!_switchingSeries) {
      final position = _player?.position ?? Duration.zero;
      final duration = _player?.duration ?? Duration.zero;
      final nearEnd =
          duration > Duration.zero &&
          position > Duration.zero &&
          duration - position <= const Duration(seconds: 5);
      if (!nearEnd) {
        _triedLineFlags.add(episodeLineFlag(widget.eps[_index].itemId));
        _triedEpisodeIndexes.add(_index);
        final alternate = alternateLineEpisodeIndex(
          [for (final ep in widget.eps) ep.itemId],
          _index,
          _triedLineFlags,
          triedIndexes: _triedEpisodeIndexes,
        );
        if (alternate != null) {
          if (position > Duration.zero) {
            _listenResume = (alternate, position);
          }
          unawaited(_persistProgress());
          unawaited(_selectEpisode(alternate, autoLineSwitch: true));
          return;
        }
      }
    }
    // 互通换链：本页线路全试完仍有番号可查时，先按番号
    // 查演员库数据库线路、再在线搜索同番号线路续播（点播
    // 在线链死切库链、演员库全屏库链死切在线链同一口径）；
    // 互通队列也耗尽才落下面报错。
    if (!_switchingSeries && _tryCrossFallback(error, generation)) return;
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
    // 失败报告在拆播放器前冻结：重试与切集都不能改掉这次失败的现场
    // （上游 #497 同口径；样本只认同一次尝试、同集数、结果为 error 的那份）。
    final issue = PlaybackIssue.fromError(error);
    final sample = _diagnostics.latestSample;
    final failureReport = PlayerFailureReport(
      version: _versionText,
      title: widget.title,
      bookId: widget.bookId,
      episodeId: widget.eps[_index].itemId,
      episode: _index + 1,
      attempt: generation,
      issue: issue,
      sample:
          sample?.attempt == generation &&
              sample?.episode == _index + 1 &&
              sample?.outcome == 'error'
          ? sample
          : null,
      duringPlayback: _hasDisplayed,
      errorCode: errorCode,
      httpStatusCode: httpStatusCode,
      upstreamCode: error is ApiException ? error.upstreamCode : null,
    );
    ++_loadGeneration;
    _progressTimer?.cancel();
    _watchTime.stop();
    unawaited(_persistProgress());
    unawaited(_teardownPlayer());
    // 悬浮窗里播失败：通知状态改成暂停，用户可用悬浮窗 / 通知的关闭收起。
    if (_floatingOwner case final int owner) {
      unawaited(NativePlayer.updateFloating(owner: owner, playing: false));
    }
    setState(() {
      _error = issue;
      _failureReport = failureReport;
      _initVideo = false;
      _playing = false;
    });
  }

  /// 互通换链尝试：有番号且（队列还有线 / 还没为本集取
  /// 过互通线）时接管这次失败，异步取线后逐条续播；接
  /// 管回 true，_fail 不落报错。队列取空/耗尽时把原失败
  /// 交回 _fail 落报错（_crossFetchedFor 已记，不再重取
  /// 形成死循环）。
  bool _tryCrossFallback(Object error, int generation) {
    if (_crossFetching || widget.eps.isEmpty) return false;
    final episode = widget.eps[_index];
    final code = crossPlayCode(
      title: widget.title,
      id: '${episode.title} ${episode.itemId} ${widget.bookId}',
    );
    if (code == null) return false;
    if (_crossQueue.isEmpty && _crossFetchedFor == episode.itemId) {
      return false;
    }
    final position = _player?.position ?? Duration.zero;
    final duration = _player?.duration ?? Duration.zero;
    if (duration > Duration.zero &&
        position > Duration.zero &&
        duration - position <= const Duration(seconds: 5)) {
      return false;
    }
    _crossFetching = true;
    unawaited(() async {
      try {
        if (_crossFetchedFor != episode.itemId) {
          _crossFetchedFor = episode.itemId;
          final current = _currentSource;
          if (current != null) {
            _crossTriedUrls.add(current.url);
            if (current.originalUrl.isNotEmpty) {
              _crossTriedUrls.add(current.originalUrl);
            }
          }
          final loader = widget.crossFallbackLoader;
          final lines = loader != null
              ? await loader(code)
              : await crossPlayLines(code, excludeUrls: _crossTriedUrls);
          for (final line in lines) {
            if (!_crossTriedUrls.contains(line.url) &&
                !_crossQueue.any((row) => row.url == line.url)) {
              _crossQueue.add(line);
            }
          }
        }
      } catch (_) {
        // 互通取线失败当队列为空，落回原报错。
      } finally {
        _crossFetching = false;
      }
      if (!mounted || !_current(generation)) return;
      if (_crossQueue.isEmpty) {
        _fail(error, generation);
        return;
      }
      final line = _crossQueue.removeAt(0);
      _crossTriedUrls.add(line.url);
      _crossOverride = (episode.itemId, line);
      if (position > Duration.zero) {
        _listenResume = (_index, position);
      }
      unawaited(_persistProgress());
      await _loadVideo(refresh: true, autoplay: _lastAutoplay, silent: true);
    }());
    return true;
  }

  /// 会话内切软解（A6 的 decoderSoft 步）：只改内存里的解码偏好
  /// 缓存，不落盘；原值记下来，退出播放页时恢复。
  void _engageSessionSoftwareDecoder() {
    _decoderBeforeFallback ??= DecoderPreferenceCache.current;
    DecoderPreferenceCache.current = VideoDecoderPreference.software;
  }

  /// 已出画面的集中途失败（A6）：静默重试只管出画前；出画后还剩
  /// 「换解码路」一步可走——阶梯里排在前面的换地址/换变体步对
  /// 已出画的集不再适用，advance 时顺手消费掉，直到拿到
  /// decoderSoft 或走完。命中后先落进度再重建，从存档点续播。
  bool _tryPostDisplayDecoderFallback() {
    if (!_hasDisplayed || _switchingSeries || !mounted) return false;
    while (true) {
      final step = _fallback.advance(_lastFailureKind);
      if (step == null) return false;
      if (step == PlaybackFallbackStep.decoderSoft) {
        _engageSessionSoftwareDecoder();
        unawaited(_persistProgress());
        unawaited(
          _loadVideo(refresh: true, autoplay: _lastAutoplay, silent: true),
        );
        return true;
      }
    }
  }

  /// The source the current player was created from (includes the rendition
  /// list). The session-level quality choice lives in [QualityMemory],
  /// shared with the feed: the official client keeps the resolution on the
  /// engine for the session only; no cross-launch preference exists there,
  /// so none is stored here either.
  EpisodeSource? _currentSource;

  /// 按集记住的 `vertical`（官方 `VideoInfo.vertical`）。目录回包若已带该
  /// 字段，[Chapter.vertical] 优先；这里兜住「目录没有、取流响应才有」的
  /// 情况——播放页「全屏观看」的显隐只看当前集。
  final Map<String, bool> _episodeVerticals = {};

  /// 听书页回传的续看锚点 (集号, 进度)：[_openListenMode] 在自动连播跨集
  /// 时设置，只对匹配集的下一次 [_loadVideo] 生效一次——此时本地历史
  /// 存档还停在原集，听书进度比它新。
  (int, Duration)? _listenResume;

  /// Switches the playing episode to [variant]: reopen the crypto stream on
  /// the new rendition, keep the playback position and rate, and report the
  /// seek to the danmaku scheduler. The official client switches resolutions
  /// inside one engine session; here every rendition is its own encrypted
  /// URL, so an equivalent switch reopens the stream on the same episode.
  Future<void> _switchVariant(EpisodeVariant variant) async {
    final source = _currentSource;
    final player = _player;
    if (source == null || player == null || _initVideo) return;
    if (source.variants.every((v) => v.url != variant.url)) return;
    if (variant.url == source.url) return;
    final generation = ++_loadGeneration;
    final resume = player.position;
    final resumeMs = resume.inMilliseconds;
    final wasPlaying = _playing;
    final episode = widget.eps[_index];
    QualityMemory.remember(
      widget.bookId,
      variant.name,
      height: variantQualityScore(variant),
    );
    // 预热的下一集还是旧档位：作废，快播完时按新档位重新预热。
    _dropWarm();
    _currentSource = source.withVariant(variant);
    _renditionHeight = variant.height > 0 ? variant.height : null;
    final release = _teardownPlayer();
    NativePlayer? candidate;
    try {
      await release;
      if (!_current(generation)) return;
      final fresh = candidate = widget.playerFactory?.call() ?? NativePlayer();
      _player = fresh;
      // `_teardownPlayer` 把 `_activeIndex` 一并清空了，换档换的是同一集的
      // 另一路流，所以必须补回来：它为 null 时 `enabled`（下传给 chrome）
      // 恒假，chrome 的 `_ready` 随之恒假，于是①单击画面不再切播放/暂停
      // （`_togglePlayback` 的 `!_ready` 早退）②`fitVideo` 落到 viewport
      // 而不是按源尺寸算出的 `layout.video`，画面被拉满整屏——换档后画面
      // 拉伸与点击失效是同一个真因，直到换集才会恢复。
      // Note: 换档清空 `_activeIndex` 引发的四个后果与本位置的取值依据 —
      // 见 .agents/notes/implemented/bug-fix/2026-10-14-quality-switch-clears-active-index.md
      _activeIndex = _index;
      await fresh.create(
        variant.url,
        variant.keyHex,
        startMs: resumeMs,
        subtitles: source.subs,
      );
      if (!_current(generation, fresh)) {
        await fresh.dispose();
        return;
      }
      if (fresh.lastError case final Object error) throw error;
      _subscribe(fresh, generation, startMs: resumeMs > 0 ? resumeMs : null);
      _onFirstFrame(fresh, generation);
      _armFirstFrameWatchdog(fresh, generation);
      setState(() {});
      var rate = 1.0;
      try {
        rate = await PlayerPreferences.loadPlaybackRate();
      } catch (_) {}
      if (!_current(generation, fresh)) return;
      await fresh.setRate(rate);
      if (!_current(generation, fresh)) return;
      try {
        await fresh.setVolume(_defaultMute ? 0 : 1);
      } catch (_) {}
      if (!_current(generation, fresh)) return;
      if (resumeMs > 0) {
        _rememberDanmakuResume(_index, resumeMs);
        if (widget.shortSeries && _danmakuLoader.videoId == episode.itemId) {
          _danmakuResumeIndex = _danmakuResumeMs = null;
          _onDanmakuSeek(resume);
        }
      }
      if (_floating) await _swapFloatingPlayer(fresh);
      if (!_current(generation, fresh)) return;
      if (wasPlaying) _pendingAutoplay = fresh;
      await _tryAutoplay(generation);
      if (!_current(generation, fresh)) return;
      setState(() => _playing = fresh.playWhenReady);
    } catch (error) {
      if (_current(generation)) {
        _fail(error, generation);
      } else {
        await candidate?.dispose();
      }
    }
  }

  void _subscribe(NativePlayer player, int generation, {int? startMs}) {
    _subs.addAll([
      player.bufferingStream.listen((_) {
        if (!_current(generation, player)) return;
        setState(() {});
        _syncWatchClock();
        _updatePrefetch();
      }),
      player.videoSizeStream.listen((_) {
        if (_current(generation, player)) setState(() {});
      }),
      player.textureIdStream.listen((_) {
        if (_current(generation, player)) setState(() {});
      }),
      player.firstFrameStream.listen((_) {
        if (!_current(generation, player)) return;
        _onFirstFrame(player, generation);
        setState(() {});
      }),
      player.durationStream.listen((duration) {
        if (!_current(generation, player)) return;
        // 起播时还不知道时长（MP4 头没解析完）：首个时长事件里退回从头，
        // 否则一进页面就停在片尾、play() 也推不动。
        if (startMs != null && startMs! >= duration.inMilliseconds) {
          startMs = null; // 只校正一次，后面的时长更新不再 seek。
          _danmakuResumeIndex = _danmakuResumeMs = null;
          unawaited(player.seek(Duration.zero));
        }
        if (_duration != duration) setState(() => _duration = duration);
      }),
      player.playingStream.listen((playing) {
        if (!_current(generation, player)) return;
        // 官方在暂停时写 video_progress：心跳改成 5s 后不能只靠它兜底。
        if (_playing && !playing) unawaited(_persistProgress());
        if (_playing != playing) setState(() => _playing = playing);
        // 暂停就放开常亮，让系统锁屏照常生效。
        unawaited(ScreenAwake.set(_screenAwakeOwner, playing));
        _syncWatchClock();
        _updatePrefetch();
        // 悬浮窗通知里的播放状态跟着变（系统按最后同步的位置 + 倍速外推）。
        if (_floatingOwner case final int owner) {
          unawaited(
            NativePlayer.updateFloating(
              owner: owner,
              playing: playing,
              positionMs: player.position.inMilliseconds,
              durationMs: player.duration.inMilliseconds,
            ),
          );
        }
      }),
      player.completedStream.listen((completed) {
        if (!_current(generation, player) || _activeIndex != _index) {
          return;
        }
        if (!completed) {
          _pendingCompletion = null;
          return;
        }
        // Completion must persist even when there is no next episode or a
        // paging gesture delays it. Each snapshot settles only new watch time.
        // Note: .agents/notes/implemented/bug-fix/2026-09-17-persistent-data-and-web-cancellation.md
        unawaited(_persistProgress(completed: true));
        // 定时停止（集数档/分钟档到期）：本集播完即停，不再自动进下一集。
        // 放在 `_paging` 分支之前：切集手势拖住时也不能把到期的定时带过去。
        if (_sleepTimer.episodeEnded()) {
          return;
        }
        // 播放顺序（照录屏改造批 M5）：单集循环回开头重播本集、
        // 播完暂停停在末尾，都排在自动连播之前。
        final playOrder = PlayerMenuPreferences.playOrder.value;
        if (playOrder == PlayOrderMode.singleLoop) {
          unawaited(
            player
                .seek(Duration.zero)
                .then((_) => player.play())
                .catchError((Object _) {}),
          );
          return;
        }
        if (playOrder == PlayOrderMode.stopAtEnd) {
          return;
        }
        if (_paging) {
          _pendingCompletion = generation;
          return;
        }
        if (_index + 1 >= widget.eps.length) {
          // 本季最后一集：跨季门禁见 [_maybeContinueToNextSeason]；
          // 门禁不通过时沿用旧行为（下面 `_selectEpisode` 越界即停）。
          _maybeContinueToNextSeason();
          return;
        }
        unawaited(_selectEpisode(_index + 1, expectedGeneration: generation));
      }),
      player.errorStream.listen((error) => _fail(error, generation)),
    ]);
  }

  void _syncWatchClock() {
    final state = WidgetsBinding.instance.lifecycleState;
    final active = playbackAppIsActive(state);
    if (active &&
        !_switchingSeries &&
        _hasDisplayed &&
        _playing &&
        !(_player?.buffering ?? true) &&
        _error == null) {
      _watchTime.start();
    } else {
      _watchTime.stop();
    }
  }

  /// 保存当前集的续播进度；除首帧外的所有调用点都对应官方
  /// `video_progress` 的写入时机（暂停/切集/完成/退出），同时把该集
  /// 记为已看——官方「已看」判据就是这条进度记录存在
  /// （`br3/p0.java:47` -> `video/d.java:56-58`）。
  // Note: 已看标记曾挂首帧，2026-09-27 对齐官方保存点 —
  // 见 .agents/notes/implemented/bug-fix/2026-09-27-playlet-evidence-flips.md
  Future<void> _persistProgress({
    bool markWatched = true,
    bool completed = false,
  }) {
    final player = _player;
    final index = _activeIndex;
    if (player == null || index == null || !_hasDisplayed) {
      return Future<void>.value();
    }
    if (markWatched) unawaited(_markWatched(index));
    // Capture identity and progress before any await. All writes (including a
    // new episode's history entry) share this queue to preserve their order.
    final history = _historyEntry(index, player, completed: completed);
    // 云端续播上报（best-effort，不阻塞本机落盘）：登录组 30 秒节流，
    // 未登录静默丢弃。
    unawaited(_reportCloudProgress(index, history));
    final seconds =
        _watchTime.elapsedMicroseconds / Duration.microsecondsPerSecond;
    _watchTime.reset();
    // 观看时长只记进历史进度；修为记账已随 2026-11-29 燃料
    // 更换摘除（修为只来自游戏爆女优入库）。
    return _history.save(history, watchedSeconds: seconds);
  }

  Future<void> _selectEpisode(
    int index, {
    int? expectedGeneration,
    bool autoLineSwitch = false,
  }) {
    if (!mounted ||
        _switchingSeries ||
        index < 0 ||
        index >= widget.eps.length ||
        index == _index ||
        (expectedGeneration != null && !_current(expectedGeneration))) {
      return Future<void>.value();
    }
    // 手动切集重新计换线账：此前判死的线路不挡新一轮自动切换。
    if (!autoLineSwitch) {
      _triedLineFlags.clear();
      _triedEpisodeIndexes.clear();
      _crossQueue.clear();
      _crossTriedUrls.clear();
      _crossFetchedFor = null;
      _crossOverride = null;
    }
    setState(() {
      _index = index;
      // 切集：官方清时间线整池重灌（container/l.java:1496-1528）。
      _danmaku.reset();
      // 外部弹幕只活在当前集（D4）：切集一并清空。
      _externalDanmaku = const [];
      // 热评按集取：先撤掉上一集的，免得新集画面上挂着旧热评。
      _hotComments = const [];
    });
    _loadDanmaku();
    // 换集恢复字幕快照：偏移重套、同片选中源重挂。
    _restoreSubtitleSnapshot();
    unawaited(_loadHotComments());
    // _loadVideo invalidates prior work synchronously; no network or history
    // operation may delay recording the user's newest target.
    return _loadVideo();
  }

  @override
  Widget build(BuildContext context) {
    // 系统画中画里只留画面：全部控件收起，点小窗由系统展开回全屏、
    // 模式事件把 inPipMode 置假后整套 chrome 自动恢复（同一个播放器
    // 不重建，进度不丢）。
    return ValueListenableBuilder<bool>(
      valueListenable: PipWindowService.instance.inPipMode,
      builder: (context, inPip, _) {
        if (inPip) return _videoArea();
        // 设置页切「播放页布局」后要立刻换形态：偏好走全局 notifier，回到播放页
        // 时 chrome 与分屏面板一起重建，不依赖路由回弹时的偶然 build。
        return ValueListenableBuilder<PlayerLayoutMode>(
          valueListenable: PlayerLayoutPreferences.mode,
          builder: (context, layoutMode, _) => Stack(
            fit: StackFit.expand,
            children: [
              _chrome(layoutMode),
              // 左缘播放控制浮钮已按改造批删除：它的全部功能（定时/
              // 跳片头片尾/音轨字幕/画面模式/旋转/跨季连播）迁进统一
              // 「更多」菜单（见 _buildEmbedActions）。
              if (!_externalPanelOpen &&
                  !_switchingSeries &&
                  widget.shortSeries &&
                  _danmakuEnabled)
                _danmakuSendButton(),
              // 系统画中画浮钮：右缘中部（左缘是弹幕钮，互不打架）。
              if (PipWindowService.buttonVisible(
                supported: _pipSupported,
                hasPlayer: _player != null,
                playing: _playing,
                hasError: _error != null,
                inPip: inPip,
              ))
                _pipButton(),
            ],
          ),
        );
      },
    );
  }

  /// 系统画中画浮钮（右缘中部圆形钮，样式与左缘弹幕钮同款）。
  Widget _pipButton() {
    return Positioned(
      right: 8,
      top: 0,
      bottom: 0,
      child: Center(
        child: Material(
          key: const ValueKey('player-pip-button'),
          color: Colors.black.withValues(alpha: 0.45),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => unawaited(_enterSystemPip()),
            child: const SizedBox(
              width: 40,
              height: 40,
              child: Icon(
                Icons.picture_in_picture_alt,
                color: Colors.white,
                size: 22,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 点小窗钮进系统画中画：比例按当前视频真实尺寸算；权限被系统
  /// 关掉时弹中文引导（可直达系统设置），不露英文原文。
  Future<void> _enterSystemPip() async {
    final player = _player;
    if (player == null || !_playing || _error != null) {
      PlayerToast.show(context, PipWindowService.notPlayingMessage);
      return;
    }
    final outcome = await PipWindowService.instance.enterPip(
      videoWidth: player.videoWidth,
      videoHeight: player.videoHeight,
    );
    if (!mounted) return;
    switch (outcome) {
      case PipEnterOutcome.entered:
        break;
      case PipEnterOutcome.unsupported:
        PlayerToast.show(context, PipWindowService.unsupportedMessage);
      case PipEnterOutcome.permissionDenied:
        await _showPipPermissionGuide();
      case PipEnterOutcome.failed:
        PlayerToast.show(context, PipWindowService.failedMessage);
    }
  }

  Future<void> _showPipPermissionGuide() async {
    final goSettings = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text(PipWindowService.permissionGuideTitle),
        content: const Text(PipWindowService.permissionGuideBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('去系统设置'),
          ),
        ],
      ),
    );
    if (goSettings == true) {
      await PipWindowService.instance.openPermissionSettings();
    }
  }

  /// 发弹幕浮钮：挂在左缘中部（播放控制浮钮删除后它回到正中）。
  /// 只在短剧页 + 弹幕开启时出现；点开底部输入条发当前
  /// 时间点的弹幕，成功后立即插进本地时间轴，不用等服务端回包。
  Widget _danmakuSendButton() {
    return Positioned(
      left: 8,
      top: 0,
      bottom: 0,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: Colors.black.withValues(alpha: 0.45),
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _openDanmakuComposer,
                child: const SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(
                    Icons.chat_bubble_outline,
                    color: Colors.white,
                    size: 22,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openDanmakuComposer() async {
    if (!widget.shortSeries || widget.eps.isEmpty) return;
    final player = _player;
    if (player == null || _error != null) {
      PlayerToast.show(context, '视频还在加载，稍后再发弹幕');
      return;
    }
    final vid = widget.eps[_index].itemId;
    final offsetMs = player.position.inMilliseconds;
    await _withPlayerOverlay(
      () => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: moyiSheetFillNow,
        shape: homeSheetShape(HomePalette.of(context), top: 16),
        builder: (context) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: PlayletCommentComposer(
            hintText: '发弹幕…（最多 50 字）',
            maxLength: danmakuMaxLength,
            loginHint: _interactionPosting.loginHint,
            onSend: (text) async {
              final result = await _interactionPosting.postDanmaku(
                vid: vid,
                seriesId: widget.bookId,
                text: text,
                offsetMs: offsetMs,
              );
              return result.isOk ? null : result.message;
            },
            onSent: (text) {
              // 先插本地时间轴：服务端回包要等下次取数，用户自己这条
              // 立刻就能在画面上看到（id 是本地临时 id，服务端回包
              // 带真实 id 时可能短暂重一条，下次取数去重后消失）。
              _danmaku.load([
                PlayletComment(
                  id: 'local-${DateTime.now().millisecondsSinceEpoch}',
                  text: text,
                  offsetMs: offsetMs,
                  userName: '我',
                ),
              ], focusMs: offsetMs);
              Navigator.maybePop(context);
              PlayerToast.show(context, '弹幕已发送');
            },
          ),
        ),
      ),
    );
  }

  /// 统一「更多」菜单的页面级数据/动作（照录屏改造批）：每次 build
  /// 组装一份当前快照，控制层打开菜单时用。原左缘浮钮的全部功能
  /// 都在这里汇合（定时/跳片头片尾/解码/画面模式/旋转/跨季连播/
  /// 迁移的设置页行）。
  PlayerEmbedPageActions _buildEmbedActions() {
    final source = _currentSource;
    return PlayerEmbedPageActions(
      seriesTitle: _seriesTitle.isNotEmpty ? _seriesTitle : widget.title,
      episodeLabel: widget.eps.length > 1 ? '第 ${_index + 1} 集' : '',
      sourceLabel: _embedSourceLabel(),
      source: source,
      sleepTimer: _sleepTimer,
      introSkipSeconds: _skipEnabled ? _skipSettings.introSeconds : 0,
      outroSkipSeconds: _skipEnabled ? _skipSettings.outroSeconds : 0,
      onSkipSettingsChanged: (intro, outro) {
        final next = IntroOutroSkipSettings(
          introSeconds: intro,
          outroSeconds: outro,
        );
        _setSkipSettings(next);
        if (!_skipEnabled) {
          unawaited(IntroOutroSkipStore.saveEnabled(true));
          setState(() => _skipEnabled = true);
        }
      },
      onReload: () => unawaited(_loadVideo(refresh: true)),
      decoder: DecoderPreferenceCache.current,
      onDecoderChanged: _changeDecoderPreference,
      backgroundPlay: PlayerPreferences.floatingWindow.value,
      onBackgroundPlayChanged: (value) {
        unawaited(PlayerPreferences.setFloatingWindow(value));
        setState(() {});
      },
      pipAutoEnter: PlayerPreferences.pipAutoEnter.value,
      onPipAutoEnterChanged: (value) {
        unawaited(PlayerPreferences.setPipAutoEnter(value));
        setState(() {});
      },
      kernel: PlayerPreferences.kernel.value,
      onKernelChanged: (value) {
        unawaited(PlayerPreferences.setKernel(value));
        setState(() {});
      },
      // 渲染方式只在 EXO 面构建处接线（本页即 EXO 全屏页）：
      // MPV/MDK 面没有这个概念，不摆行也不读此偏好。
      renderMode: PlayerPreferences.renderMode.value,
      onRenderModeChanged: (value) {
        unawaited(PlayerPreferences.setRenderMode(value));
        setState(() {});
      },
      mutedDefault: _defaultMute,
      onMutedDefaultChanged: _setDefaultMute,
      adBlockEnabled: AdBlockPreference.enabledListenable.value,
      onAdBlockChanged: (value) =>
          unawaited(AdBlockPreference.setEnabled(value)),
      // 智能去广告（FIXAD）：与 DS 三点面板同口径——写同一 Pref，
      // 在播切换保进度重载，当前集按新开关值重新走取源收口（开→
      // 包 /fixad 清洗，关→直链原样）。与上方「去广告」（B1 代理
      // 内过滤）两套机制、互不影响。
      fixAdEnabled: FixAdPreference.enabledListenable.value,
      onFixAdChanged: (value) {
        unawaited(FixAdPreference.setEnabled(value));
        unawaited(_loadVideo(refresh: true));
      },
      fallbackMode: _fallback.mode,
      onFallbackModeChanged: (mode) {
        setState(() => _fallback.mode = mode);
        unawaited(PlaybackFallbackMode.save(mode));
      },
      layoutMode: PlayerLayoutPreferences.mode.value,
      onLayoutModeChanged: (mode) {
        // 先改全局通知值（本页 chrome 就挂在它上面，立即生效），
        // 再落盘——与原设置页 _setPlayerLayout 的写序一致。
        PlayerLayoutPreferences.mode.value = mode;
        unawaited(PlayerLayoutPreferences.save(mode));
      },
      episodeIndex: _index,
      episodeCount: widget.eps.length,
      onOpenListenMode: widget.eps.isNotEmpty
          ? () => unawaited(_openListenMode())
          : null,
      onOpenDownload: widget.shortSeries && widget.eps.isNotEmpty
          ? () => unawaited(_openDownloadSheet())
          : null,
      onOpenQuality:
          _currentSource != null && _currentSource!.variants.length > 1
          ? () => unawaited(_openQualityPickerFromMenu())
          : null,
      onLoadDanmakuUrl: () => unawaited(_loadExternalDanmakuFromUrl()),
      onLoadDanmakuFile: () => unawaited(_loadExternalDanmakuFromFile()),
      displayModeLabel: _displayMode.label,
      onCycleDisplayMode: _cycleDisplayMode,
      rotationLabel: '$_userRotation°',
      onCycleRotation: _cycleRotation,
      seasonAutoplay: _seasonAutoplay,
      onSeasonAutoplayChanged: _setSeasonAutoplay,
    );
  }

  /// 播放源名（播放地址/信息弹窗用）：站源播放带站名时用站名，
  /// 官方短剧用剧名兜底——只报手里真有的，不编造线路名。
  String _embedSourceLabel() {
    final scope = widget.sourceScopeId;
    if (scope != null && scope.isNotEmpty) return scope;
    return _seriesTitle.isNotEmpty ? _seriesTitle : widget.title;
  }

  /// 「播放信息」弹窗的页面侧数据（宿主实时字段由控制层补）。
  Future<PlayerInfoData> _loadEmbedInfo() async {
    final source = _currentSource;
    return PlayerInfoData(
      seriesTitle: _seriesTitle.isNotEmpty ? _seriesTitle : widget.title,
      episodeLabel: widget.eps.length > 1 ? '第 ${_index + 1} 集' : '',
      sourceLabel: _embedSourceLabel(),
      sourceUrl: source?.url ?? '',
      decoderPrefLabel: DecoderPreferenceCache.current.label,
      position: _player?.position ?? Duration.zero,
      duration: _duration,
      rate: 1,
      episodeIndex: _index,
      episodeCount: widget.eps.length,
    );
  }

  /// 菜单里的「清晰度」行：复用页面既有清晰度选择（选档走
  /// _switchVariant）。页面没有独立面板函数时退回轨道/档位弹层。
  Future<void> _openQualityPickerFromMenu() async {
    final source = _currentSource;
    if (source == null || source.variants.length <= 1) return;
    final picked = await showModalBottomSheet<EpisodeVariant>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final variant in source.variants)
              ListTile(
                title: Text(variant.name),
                trailing: variant.url == source.url
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(variant),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    PlayerToast.show(context, '清晰度已成功切换至${picked.name}');
    unawaited(_switchVariant(picked));
  }

  Widget _chrome(PlayerLayoutMode layoutMode) {
    // 官方播放页开关来自 config.json（`PlayerBottomStyleConfig` 等），
    // 每次 build 重读，配置变化无需重启页面。
    final style = PlayerStyleConfig.instance;
    return VideoPlayerChrome(
      layoutMode: layoutMode,
      splitPanel: _buildSplitPanel(),
      player: _player,
      title: widget.title,
      episodes: widget.eps,
      currentIndex: _index,
      playingIndex: _activeIndex,
      duration: _duration,
      playing: _playing,
      shortSeries: widget.shortSeries,
      currentEpisodeVertical: widget.eps.isEmpty
          ? null
          : widget.eps[_index].vertical ??
                _episodeVerticals[widget.eps[_index].itemId],
      openFullScreen: widget.openFullScreen,
      popOnFullscreenExit: widget.popOnFullscreenExit,
      watchedEpisodes: watchedIndexes(_watchedIds, widget.eps),
      interactionBlocked: _externalPanelOpen || _switchingSeries,
      aiGenerated: widget.aiGenerated,
      showSeekHint: _seekHintVisible,
      onSeekHintConsumed: _consumeSeekHint,
      seriesStatus: _seriesStatus,
      originalBook: _originalBook,
      onOpenOriginalBook: _openOriginalBook,
      // 选集面板的关联原著条：官方由
      // `series_relate_book_config_v659.relate_book_in_episodes_dialog`
      // 控制且**默认 false**，本地照官方默认（配置里可打开）。
      relateBook: _episodeRelateBook,
      onOpenRelateBook: _episodeRelateBook == null ? null : _openOriginalBook,
      coverUrl: ApiClient.instance.absoluteUrl(widget.cover),
      enabled:
          _player != null &&
          _activeIndex != null &&
          !_initVideo &&
          _error == null,
      onPagingChanged: _onPagingChanged,
      onSelectEpisode: _selectEpisode,
      onError: (error) => _fail(error, _loadGeneration),
      commentCount: _commentCount,
      onComments: widget.shortSeries ? _openComments : null,
      hotComments: _hotComments,
      onHotCommentTap: widget.shortSeries ? _openHotComment : null,
      seriesTitle: _seriesTitle,
      synopsis: _seriesDetail?.intro ?? '',
      // 官方播放页标题行「剧名 >」（ql3/v0 `a1()`）与选集面板头部箭头
      // 都进剧集详情页（`series_detail`）。
      onOpenSeriesDetail: widget.shortSeries ? _openSeriesDetail : null,
      onAddToShelf: widget.onAddToShelf,
      onOpenRelatedSeries:
          widget.shortSeries && (_seriesDetail?.hasRelatedSeries ?? false)
          ? () => unawaited(_openRelatedSeries())
          : null,
      seriesCover: _seriesCover,
      episodeLabel: _episodeLabel,
      fillScreen: _fillScreen,
      displayMode: _displayMode,
      // 照录屏改造批：拆 shortSeries 形态门——撑满/默认静音/弹幕
      // 开关与设置对所有入口的播放页开放（演员库全屏同享）。
      onFillScreenChanged: _setFillScreen,
      defaultMute: _defaultMute,
      onDefaultMuteChanged: _setDefaultMute,
      danmaku: _danmaku.entries,
      danmakuEnabled: _danmakuEnabled,
      onToggleDanmaku: _toggleDanmaku,
      danmakuSettings: _danmakuSettings,
      onDanmakuSettingsChanged: (settings) =>
          setState(() => _danmakuSettings = settings),
      // 统一「更多」菜单（照录屏改造批）：页面级数据/动作 + 播放
      // 信息组装，全形态共用。
      embedActions: _buildEmbedActions(),
      embedLoadInfo: _loadEmbedInfo,
      // 听视频（官方 `jm3.d0.y()`）：暂停视频页播放，打开听书页；关闭时
      // 回传进度写回视频页续看。
      onOpenListenMode: widget.shortSeries && widget.eps.isNotEmpty
          ? () => unawaited(_openListenMode())
          : null,
      // 离线缓存（官方 `jm3.u`）：面板行 → 选集下载弹窗（弹窗头部可进
      // 管理页）。feed 面板未接（保持占位）。
      onOpenOfflineCache: widget.shortSeries && widget.eps.isNotEmpty
          ? () => unawaited(_openDownloadSheet())
          : null,
      // 官方 `oi3/k.P()` 门：上游只有单流时不显示清晰度行。
      qualityVariants: _currentSource?.variants ?? const [],
      currentQualityUrl: _currentSource?.url,
      onQualitySelected: (variant) {
        // 官方 `bgw`：切换的 Toast 立即出，不等换流完成。
        PlayerToast.show(context, '清晰度已成功切换至${variant.name}');
        unawaited(_switchVariant(variant));
      },
      onSeeked: _onDanmakuSeek,
      // 常驻进度细条的显隐就接这个：seek 栏在屏时细条藏起来，
      // seek 栏不在屏时细条才出现，两条进度不重叠。
      onSeekBarVisibilityChanged: (visible) =>
          _chromeSeekBarVisible.value = visible,
      newPlayerBottomStyle: style.useNewPlayerBottomStyle,
      hasBanner: style.hasBanner,
      padNewBottomStyle: style.padNewBottomStyle,
      reverseClearScreen: style.reverseClearScreen,
      landscapeLockEnabled: style.landscapeLockEnabled,
      child: _videoArea(),
    );
  }

  /// 分屏下半区（竖屏）/ 右侧栏（横屏）。非短剧返回 null，chrome 自动
  /// 退回沉浸式整屏；桌面走 [DesktopVideoChrome]，不会走到这里。
  Widget? _buildSplitPanel() {
    if (!widget.shortSeries) return null;
    final relatedSeries = (_seriesDetail?.hasRelatedSeries ?? false)
        ? () => unawaited(_openRelatedSeries())
        : null;
    final hasEpisodes = widget.eps.isNotEmpty;
    return PlayerSplitPanel(
      seriesId: widget.bookId,
      title: _seriesTitle.isNotEmpty ? _seriesTitle : widget.title,
      cover: ApiClient.instance.absoluteUrl(_seriesCover),
      episodeLabel: _episodeLabel,
      status: _seriesStatus,
      synopsis: _seriesDetail?.intro ?? '',
      episodes: widget.eps,
      currentIndex: _index,
      playingIndex: _activeIndex,
      playing: _playing,
      watched: watchedIndexes(_watchedIds, widget.eps),
      commentCount: _commentCount,
      onSelectEpisode: (index) => unawaited(_selectEpisode(index)),
      onOpenSeriesDetail: widget.bookId.isEmpty ? null : _openSeriesDetail,
      onOpenRelatedSeries: relatedSeries,
      // 简介不是选集弹窗，不受 relate_book_in_episodes_dialog 的实验门控制。
      relateBook: _relateBook,
      onOpenRelateBook: _relateBook == null ? null : _openOriginalBook,
      onOpenListenMode: hasEpisodes ? () => unawaited(_openListenMode()) : null,
      onOpenDownload: hasEpisodes
          ? () => unawaited(_openDownloadSheet())
          : null,
      // 分屏里发评论/加载分页后，页面的评论入口计数（整屏右栏与热评弹窗）
      // 也要跟上，不能只更新下半区 Tab。
      onCommentTotalChanged: (total) {
        if (!mounted || total <= 0 || total == _commentCount) return;
        setState(() => _commentCount = total);
      },
    );
  }

  /// 选集下载弹窗（官方 `jm3.u` 的面板行语义）：先把剧集目录交给下载
  /// 引擎，弹窗内选集并入队；管理页从弹窗头部进入。
  Future<void> _openDownloadSheet() async {
    await DramaDownloadSheet.show(
      context,
      seriesId: widget.bookId,
      title: _seriesTitle,
      cover: widget.cover,
      episodes: widget.eps,
      currentIndex: _index,
      // 画质只列这部剧真实给到的档位，避免"选了 720 实际只有 360"。
      qualities: _currentSource?.variants ?? const [],
    );
  }

  /// 已缓存的集 → 本地取流结果（`file://` + keyHex，回放时原生层从磁盘
  /// 读加密字节解密）；记录在但文件被清掉则返回 null 回退在线。
  ///
  /// store 未就绪（Hive 未初始化的测试环境）直接跳过，不触碰 openBox。
  Future<EpisodeSource?> _offlineSource(Chapter episode) async {
    final store = _downloadStore;
    if (!store.isReady) return null;
    try {
      final cached = await store.episode(episode.itemId);
      if (cached == null) return null;
      if (!File(cached.filePath).existsSync()) return null;
      return cached.toSource();
    } catch (_) {
      return null;
    }
  }

  /// 番茄主线取不到这一集的地址时，按「剧名 + 集号」问红果网页端要
  /// 同剧同集的正片地址。
  ///
  /// 判据是「这条播放页走的是番茄自己的 content 接口」——`contentLoader`
  /// 为空就是 `ApiClient.content(tab:'短剧')`（红果与它同源同内容）。第三方
  /// 影视/短剧聚合站一定带自己的 loader，那些站的剧名与红果大量重名，按名字
  /// 匹配会串台，所以站点 loader 一律不兜。
  ///
  /// 12.8 之前的判据写成 `kind != '短剧'`，而 kind 实际是站点类型
  /// （`video` / `manju`，见 drama_page 的 tab 映射），恒不等于 `短剧`，
  /// 于是这条兜底从来没被执行过——番茄取流一空就只剩「取流失败」。
  /// 兜不到返回 null，由原错误继续往上抛。
  /// 兜底匹配用的剧名：详情加载到就用详情标题，否则退当前页标题。
  String _fallbackTitle() =>
      _seriesTitle.isNotEmpty ? _seriesTitle : widget.title;

  /// 登记一次非视频改道：一帧后推对应页面（本帧里还在建播放器）。
  void _scheduleNonVideoRoute(PlayUrlKind kind, Chapter episode) {
    if (_nonVideoRouted) return;
    _nonVideoRouted = true;
    final resolved = widget.eps.indexOf(episode);
    final index = resolved < 0 ? _index : resolved;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _routeNonVideoPlayback(kind, index);
    });
  }

  /// 站源取流响应里的原始播放地址（不经过 [EpisodeSource.fromResponse]：  /// 那个封装只认 http/https，`novel://`、`pics://` 会被它当失败抛掉，
  /// 分流要在它之前做）。
  static String? _rawPlayUrlOf(Map<String, dynamic> payload) {
    final data = payload['data'] is Map
        ? Map<String, dynamic>.from(payload['data'] as Map)
        : payload;
    final raw = (data['video_url'] ?? data['main_url'] ?? '').toString().trim();
    return raw.isEmpty ? null : raw;
  }

  /// 非视频内容改道：小说进阅读器、漫画进看图、听书进听书页。
  ///
  /// 只在站源取流（`contentLoader` 非空）回来是 `novel://` / `pics://` /
  /// 音频直链时走这里；番茄内容永远是视频，不经过本方法。改道用
  /// pushReplacement，播放页自己退出，用户按返回直接回详情页。
  void _routeNonVideoPlayback(PlayUrlKind kind, int index) {
    final loader = widget.contentLoader;
    if (loader == null || widget.eps.isEmpty) return;
    final start = index.clamp(0, widget.eps.length - 1);
    Future<String> resolveUrl(Chapter chapter) async {
      try {
        final payload = await loader(chapter);
        return _rawPlayUrlOf(payload) ?? '';
      } on ShellParseNeededError catch (error) {
        // 改道进阅读器后逐章取流仍可能回 parse=1 章节页：章节页
        // 地址在错误里，抓页抽正文、抽不到离屏 WebView 渲染再抽，
        // 组 novel:// 载荷回阅读器，不再报需要壳解析。
        var html = await sniffPageHtml(error.pageUrl, headers: error.headers);
        var text = extractNovelTextFromHtml(html);
        if (!looksLikeNovelText(text)) {
          try {
            html = await WebViewPageFetcher.fetch(error.pageUrl);
            text = extractNovelTextFromHtml(html);
          } catch (_) {}
        }
        if (looksLikeNovelText(text)) {
          return 'novel://${jsonEncode({'title': chapter.title, 'content': text})}';
        }
        final images = extractComicImageUrlsFromHtml(html, error.pageUrl);
        if (images.isNotEmpty) return 'pics://${images.join('&&')}';
        rethrow;
      }
    }

    final navigator = Navigator.of(context);
    switch (kind) {
      case PlayUrlKind.novel:
        unawaited(
          navigator.pushReplacement(
            MaterialPageRoute<void>(
              builder: (_) => ReaderPage(
                bookId: widget.bookId,
                title: widget.title,
                cover: widget.cover,
                chapters: widget.eps,
                startIndex: start,
                localOnly: true,
                chapterLoader: (chapter) async =>
                    novelTextOfPlayUrl(await resolveUrl(chapter)),
                shelfItem: MediaItem(
                  id: widget.bookId,
                  title: widget.title,
                  cover: widget.cover,
                  author: '',
                  badge: '',
                  ep: '',
                  kind: 'book',
                  source: widget.sourceScopeId == null
                      ? ''
                      : 'engine:${widget.sourceScopeId}',
                  seriesId: widget.bookId,
                ),
              ),
            ),
          ),
        );
      case PlayUrlKind.pics:
        unawaited(
          navigator.pushReplacement(
            MaterialPageRoute<void>(
              builder: (_) => PicsViewerPage(
                seriesTitle: widget.title,
                cover: widget.cover,
                bookId: widget.bookId,
                episodes: widget.eps,
                startIndex: start,
                resolve: (chapter) async =>
                    comicImageUrlsOfPlayUrl(await resolveUrl(chapter)),
              ),
            ),
          ),
        );
      case PlayUrlKind.audio:
        unawaited(
          navigator.pushReplacement(
            MaterialPageRoute<void>(
              builder: (_) => ListenModePage(
                seriesTitle: widget.title,
                coverUrl: widget.cover,
                episodes: widget.eps,
                initialIndex: start,
                historyId: widget.bookId,
                resolveSource: (chapter) async =>
                    EpisodeSource(await resolveUrl(chapter)),
              ),
            ),
          ),
        );
      case PlayUrlKind.video:
        return;
    }
  }

  Future<EpisodeSource?> _resolveHongguoFallback(Chapter episode) async {
    final injected = widget.hongguoFallback;
    if (injected != null) return injected(episode);
    if (widget.contentLoader != null) return null;
    final title = _fallbackTitle();
    if (title.trim().isEmpty) return null;
    var index = widget.eps.indexOf(episode);
    if (index < 0) index = _index;
    try {
      final fallback = HongguoFallback();
      final source = await fallback.resolve(
        seriesTitle: title,
        episodeIndex: index,
      );
      if (source == null) {
        // 兜不到就把原因留下来，让播放失败的提示能说清是哪一种。
        _hongguoMiss = fallback.miss;
        _hongguoCoveredEpisodes = fallback.coveredEpisodes;
      }
      if (source != null) markHongguoProven(title);
      if (source != null && mounted && !_hongguoNoticed) {
        _hongguoNoticed = true;
        // 一整页只提示一次：用户至少要知道画面来自红果，不是番茄自己给的。
        PlayerToast.show(context, '番茄取流不通，本剧已切红果线路播放');
      }
      return source;
    } catch (_) {
      return null;
    }
  }

  /// 听书页与播放页共用的取流入口：离线优先，在线走取流缓存。
  Future<EpisodeSource?> _resolveSource(Chapter episode) async {
    final offline = await _offlineSource(episode);
    if (offline != null) return offline;
    return _sources.request(episode).future;
  }

  /// 听视频（官方 `jm3.d0.y()` 的听书模式页语义）：视频页暂停，推入独立
  /// 听书页；关闭时把「听到哪一集 + 进度」写回视频页续看（官方的
  /// `sync_progress_strategy_listen_mode` 进度同步的本地等价）。
  Future<void> _openListenMode() => _withPlayerOverlay(_pushListenMode);

  Future<void> _pushListenMode() async {
    final stopped = _stopFloating();
    final player = _player;
    final wasPlaying = _playing;
    if (player != null) await player.pause();
    // 听视频接手播放：先收起悬浮窗，避免两个播放面同时占着播放器。
    await stopped;
    if (!mounted) return;
    final result = await Navigator.of(context).push<(int, Duration)>(
      MaterialPageRoute<(int, Duration)>(
        builder: (_) => ListenModePage(
          seriesTitle: _seriesTitle,
          coverUrl: widget.cover,
          episodes: widget.eps,
          initialIndex: _index,
          historyId: widget.bookId,
          resolveSource: _resolveSource,
        ),
      ),
    );
    if (!mounted || player == null) return;
    final (listenIndex, position) = result ?? (_index, Duration.zero);
    final targetIndex = listenIndex >= 0 && listenIndex < widget.eps.length
        ? listenIndex
        : _index;
    if (targetIndex != _index) {
      // 听书页自动连播跨了集：切到那一集，进度由 _loadVideo 消费
      // [_listenResume] 恢复；起播交给切集链路自己的自动播放。
      if (position > Duration.zero) _listenResume = (targetIndex, position);
      await _selectEpisode(targetIndex);
      return;
    }
    if (position > Duration.zero) {
      await player.seek(position);
    }
    if (wasPlaying) await player.play();
  }

  Widget _videoArea() {
    final generation = _loadGeneration;
    void retry() {
      if (_current(generation)) unawaited(_loadVideo(refresh: true));
    }

    final player = _player;
    final texture = player?.textureId;
    // 加载期不铺封面：封面是竖图，铺进 16:9 盒里会被裁成一条，也容易让人
    // 以为盒子尺寸来自封面（实际是屏幕/解码尺寸）。这里只留黑底 + 加载圈。
    final waiting =
        _initVideo ||
        texture == null ||
        player == null ||
        !player.firstFrameRendered ||
        player.videoWidth <= 0 ||
        player.videoHeight <= 0;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (texture != null)
          RotatedBox(
            // 用户旋转角叠加在元数据修正角上：只认 0°/180°，90°/270°
            // 会改画面宽高、要 chrome 重新排矩形，见 _setUserRotation。
            quarterTurns:
                (_player!.videoRotationCorrection + _userRotation) ~/ 90 % 4,
            child: isWindowsDesktop
                ? DesktopPlatform.instance.videoSurface(
                    texture,
                    key: const ValueKey('player-texture'),
                  )
                : Texture(
                    key: const ValueKey('player-texture'),
                    textureId: texture,
                  ),
          ),
        if (_error != null)
          PlayerErrorFeedback(
            key: const ValueKey('player-error'),
            issue: _error!,
            report: _failureReport,
            onRetry: widget.eps.isEmpty ? null : retry,
          ),
        if (_error == null && (waiting || _player!.buffering))
          PlayerLoadingFeedback(
            key: ValueKey('player-loading-$generation'),
            label: waiting ? '正在加载第 ${_index + 1} 集' : null,
            onRetry: retry,
          ),
        // 常驻进度细条（对照 hongguoTV `PlaybackProgressDisplay`）：
        // 贴在视频画面底缘；展示方式走菜单偏好（照录屏改造批 M11）：
        // 自动 = 只在 chrome 的 seek 栏不在屏时显示（改造前行为）；
        // 始终展示 = 与 seek 栏同屏也不藏；不展示 = 永不出现。
        // 显隐状态由 chrome 的 `onSeekBarVisibilityChanged` 回调
        // 推进这里，不另起 Timer。
        if (_error == null && !waiting)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              child: ValueListenableBuilder<PersistentProgressMode>(
                valueListenable: PlayerMenuPreferences.progressMode,
                builder: (context, progressMode, _) =>
                    ValueListenableBuilder<bool>(
                      valueListenable: _chromeSeekBarVisible,
                      builder: (context, seekBarVisible, _) =>
                          PlayerPersistentProgress(
                            player: _player,
                            duration: _duration,
                            visible: switch (progressMode) {
                              PersistentProgressMode.always => true,
                              PersistentProgressMode.auto => !seekBarVisible,
                              PersistentProgressMode.never => false,
                            },
                          ),
                    ),
              ),
            ),
          ),
      ],
    );
  }
}

class _FloatingAttempt {
  _FloatingAttempt(this.player, this.playerId);
  final NativePlayer player;
  final int playerId;
  final Completer<void> settled = Completer<void>();
  int? owner;
  bool retired = false;
}
