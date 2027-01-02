import 'dart:async';
import 'dart:io' show File;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../auth/tg_group_auth.dart' show TgGroupAuth;
import '../cloud_drive/auto_offline.dart';
import '../cloud_drive/cloud_115_offline.dart'
    show pan115CodeKeyOf, pan115ExtractCode, pan115FileForCode;
import '../cloud_drive/cloud_drive_factory.dart';
import '../cloud_drive/cloud_drive_settings.dart';
import '../cloud_drive/cloud_providers.dart'
    show CloudDriveException, pan115IsVip;
import '../cloud_drive/drive_code_play.dart';
import '../cloud_drive/magnet_offline.dart';
import '../cloud_drive/magnet_p2p_engine.dart';
import '../cloud_drive/magnet_play.dart';
import '../models/media_item.dart' show Chapter, MediaItem;
import '../pages/hongguo_login_page.dart';
import '../pages/kernel_player_page.dart' show KernelPlayerPage;
import '../pages/shuaju_page.dart' show ShuajuPage;
import '../services/drama_playback.dart' show DramaPlaySource;
import '../services/player_enhance.dart' show theaterStageHeight;
import '../services/episode_source_cache.dart' show EpisodeSource;
import '../services/library_store.dart' show LibraryStore;
import '../services/shelf_store.dart' show ShelfStore;
import '../services/fixad_m3u8.dart' show FixAdService;
import '../services/local_media_proxy.dart'
    show
        LocalMediaProxy,
        isMissavShieldCdnUrl,
        isGetAvCdnUrl,
        getAvCdnHeaders,
        missavShieldHeaders,
        shieldCdnLast;
import '../services/native_player.dart' show NativePlayer;
import '../services/preview_player_budget.dart';
import '../services/play_route_save.dart';
import '../services/page_line_playback.dart';
import '../services/player_history.dart' show PlayerHistory;
import '../services/subtitle_online.dart'
    show SubtitleLibrary, SubtitleWorkInfo, parseSubtitleDurationMinutes;
import '../services/playback_resume.dart' show PlaybackResume;
import 'actress_avatar.dart';
import 'actress_adapter_http.dart'
    show FeedProbeFetch, feedProbePlayable, probeStreamHead;
import 'actress_adapter_repository.dart' show AppRepository;
import 'actress_adapter_store.dart' show LocalStore;
import 'actress_error_text.dart';
import 'actress_inline_works.dart';
import 'actress_inline_player.dart';
import 'actress_crosssite_probe.dart'
    show
        CrossSiteLine,
        CrossSiteProbeResult,
        CrossSiteProbeService,
        CrossSiteRowPlan,
        CrossSiteVersion,
        planCrossSiteRows;
import '../services/film_detail_fill.dart'
    show
        FilmDetailFill,
        FilmFillCast,
        censorVerdictOf,
        filmFillCoreComplete,
        needsZhTranslation,
        readFilmFillOverlay,
        translateTextToZh,
        writeFilmFillOverlay;
import 'actress_javbus_web.dart';
import 'actress_javdb_api.dart';
import 'actress_onewk_web.dart' show onewkDefaultFetch;
import 'actress_javdb_image.dart';
import 'actress_line_cache.dart';
import 'actress_line_reservation.dart';
import 'actress_expired_play_url_purge.dart';
import 'actress_play_url_backfill.dart';
import 'play_url_expiry.dart';
import 'javdb_detail_sections.dart';
import 'actress_still_capture.dart';
import 'actress_tag_code.dart';
import 'actress_tag_works_page.dart';
import 'actress_library_db.dart' show ActressLibraryDbFallback;
import 'actress_magnet_import.dart';
import 'actress_magnet_state.dart';
import 'actress_magnet_web_sources.dart';
import 'actress_models.dart' show actressCanonicalCode, actressNameKey;
import 'actress_neon.dart';
import 'actress_online_parse.dart' show OnlineDetailInfo, OnlineVideoCard;
import 'actress_online_sources.dart';
import 'actress_py_lines.dart';
import 'code_meta_section.dart'
    show assembleDualLines, dualLineSummary, loadCodeMetaForDrama;
import 'whos_fallback.dart' show whosSourceId;
import '../widgets/watch_together_entry.dart' show openWatchTogether;

import 'package:fqapp/widgets/xp/xp_dialog.dart';

// whosSourceId 只用于本地库番号元数据（code_meta_section 的
// 三站元数据按 whos 源 id 索引），是本地库数据管线，不是
// 在线 who's 线路（2026-11-27 已按令删除，见 _appendOnlineLines）。

/// 一条已取到的可播目标：直链 + 播放请求头。
class ActressPlayTarget {
  const ActressPlayTarget(this.url, [this.headers = const {}]);

  final String url;
  final Map<String, String> headers;
}

/// 起播前地址加工（生产走本地代理带头，测试可注入直通）。
typedef ActressPlayUrlPrep =
    Future<String> Function(String url, Map<String, String> headers);

enum _LineStatus { searching, ready, failed, empty }

/// 详情页里的一条播放线路：本地库线路开页即 ready；在线线路
/// （123AV / PH）打开详情后按番号后台搜，搜到才 ready。
/// 取流结果按线缓存，海报竞速共用同一份 resolver 期约，不
/// 重复取。线路列表自 2026-11-27 起不上屏（用户令隐藏），
/// 线路只作竞速与自动换线的内部结构，状态文案不上屏。
class _Line {
  _Line({required this.id, required this.label, this.target, this.resolver})
    : status = target != null ? _LineStatus.ready : _LineStatus.searching;

  final String id;
  final String label;
  ActressPlayTarget? target;
  final Future<ActressPlayTarget?> Function()? resolver;
  Future<ActressPlayTarget?>? resolveFuture;
  _LineStatus status;
  var verified = false;
  var nowPlaying = false;
  String note = '';

  Future<ActressPlayTarget?> resolve() {
    final current = target;
    if (current != null) return Future.value(current);
    final existing = resolveFuture;
    if (existing != null) return existing;
    late final Future<ActressPlayTarget?> future;
    future = () async {
      try {
        final found = await resolver?.call();
        if (found != null) {
          target = found;
        } else if (identical(resolveFuture, future)) {
          // 探空不许把空结果永久缓存（2026-12-20 互通换
          // 链定根）：本地库线播死后在线搜线要能真重搜，
          // 此前空期约恒回 null，在线线永远切不过去。
          resolveFuture = null;
        }
        return found;
      } catch (_) {
        // 失败不许把拒绝期约永久缓存：一次超时/被墙后，
        // 换线、重试、后补线再问这条线必须能真重搜（此前
        // resolveFuture 恒回同一份拒绝，整页会话内这条线
        // 永久判死，只有手动重试清主线期约才救得回）。
        if (identical(resolveFuture, future)) resolveFuture = null;
        rethrow;
      }
    }();
    return resolveFuture = future;
  }
}

/// 作品详情页（2026-11-27 用户令，照 AvPlay 本尊版式 + 本
/// App 口径）：
///
/// 钉顶栏（小海报 + 番号 + 标题，右侧搜索/更多）→ 大海报区
/// （毛玻璃底 + 海报，海报正中央圆形播放键；点海报在**页内
/// 起播**，海报区原地变播放器钉顶，下方照常滚动，不跳播放
/// 器页）→ 大标题（旁带「翻译」切换：JavDB 给了原名/译名
/// 才出，没数据不出）→ 信息卡（番号可点复制 / 发行日期 /
/// 长度 / 制作商 / 系列 / 导演 / 评分——评分只认 JavDB 接口
/// 真数据，没数据不显示、不编；右上评分缎带同理）→ 简介
/// （有才显示）→ 相关分类 chips → 演员区（全部演员含男演
/// 员，头像本地库优先、JavDB 补）→ 剧照区（横滑 + 全部 N；
/// 来源：在线详情页自带剧照、JavDB 预览图；两者都没有时走
/// 截帧兜底——在线解析验活拿到流后无头截帧、缓存回填，见
/// actress_still_capture.dart；再没有就不显示）→ 下载链接
/// （只有 JavDB 真返回磁力才出；2026-11-27 改令：打开页
/// 拿到链接就自动提交 115 离线一条最优的，不用点，点按
/// 提交保留为手动兜底、长按复制；同日续令加磁力播放：
/// 区顶主入口/每行播放钮经 115 离线落盘后页内直接播网
/// 盘那一份，等待状态实显、可取消等待；115 会员状态读
/// 得到且在期才贴「115 网盘 · 会员」标）→ 她们还演出过
/// （本地库按演员查，JavDB actor_movies 填空位）→ 你可能
/// 也喜欢（本地库相关作品，JavDB relative_movies 填空位）。
/// 播放线路不上屏（2026-11-27 用户令隐藏）：海报键背后自
/// 动竞速——网盘（115 里已有的成品）＋在线源＋本地女优库
/// 三池全部线路同尺验活、谁先验活谁先播，总闸 40 秒；全
/// 灭在播放区显示「暂无可播线
/// 路」，绝不无限转圈。裁决：AvPlay 的「在线平台」行与隐
/// 藏令相撞，以隐藏令为准，不摆平台行。
class ActressWorkDetailPage extends StatefulWidget {
  const ActressWorkDetailPage.local({
    super.key,
    required String vodId,
    String title = '',
    String poster = '',
    required this.fallback,
    required this.repository,
    this.onlineFetch,
    this.javdbClient,
    this.javdbProbeService,
    this.stillCapturer,
    this.stillCache,
    this.probeFetch,
    this.playerFactory,
    this.playUrlPrep,
    this.lineCache,
    this.lineReservation,
    this.playUrlBackfill,
    this.expiredPlayUrlPurge,
    this.magnetOffline,
    this.autoOffline,
    this.drivePlayFinder,
    this.magnetPlay,
    this.magnetStateResolver,
    this.pan115VipProbe,
    this.onActress,
    this.onTag,
    this.onSearchCode,
    this.savedRoute,
    this.embedded = false,
    this.onClose,
    this.raceGate = const Duration(seconds: 40),
    this.lateLineWindow = const Duration(seconds: 35),
  }) : localVodId = vodId,
       onlineSource = null,
       onlineCard = null,
       entryCode = null,
       entryTitle = title,
       entryPoster = poster;

  const ActressWorkDetailPage.online({
    super.key,
    required ActressOnlineSource source,
    required OnlineVideoCard card,
    required this.fallback,
    required this.repository,
    this.onlineFetch,
    this.javdbClient,
    this.javdbProbeService,
    this.stillCapturer,
    this.stillCache,
    this.probeFetch,
    this.playerFactory,
    this.playUrlPrep,
    this.lineCache,
    this.lineReservation,
    this.playUrlBackfill,
    this.expiredPlayUrlPurge,
    this.magnetOffline,
    this.autoOffline,
    this.drivePlayFinder,
    this.magnetPlay,
    this.magnetStateResolver,
    this.pan115VipProbe,
    this.onActress,
    this.onTag,
    this.onSearchCode,
    this.savedRoute,
    this.embedded = false,
    this.onClose,
    this.raceGate = const Duration(seconds: 40),
    this.lateLineWindow = const Duration(seconds: 35),
  }) : localVodId = null,
       onlineSource = source,
       onlineCard = card,
       entryCode = null,
       entryTitle = '',
       entryPoster = '';

  /// 按番号入口（只有番号与标题/封面的场合）：没有自有源
  /// 线路，全部线路（123AV / PH / 本地库）打开后按番号
  /// 后台搜。
  const ActressWorkDetailPage.byCode({
    super.key,
    required String code,
    String title = '',
    String poster = '',
    required this.fallback,
    required this.repository,
    this.onlineFetch,
    this.javdbClient,
    this.javdbProbeService,
    this.stillCapturer,
    this.stillCache,
    this.probeFetch,
    this.playerFactory,
    this.playUrlPrep,
    this.lineCache,
    this.lineReservation,
    this.playUrlBackfill,
    this.expiredPlayUrlPurge,
    this.magnetOffline,
    this.autoOffline,
    this.drivePlayFinder,
    this.magnetPlay,
    this.magnetStateResolver,
    this.pan115VipProbe,
    this.onActress,
    this.onTag,
    this.onSearchCode,
    this.savedRoute,
    this.embedded = false,
    this.onClose,
    this.raceGate = const Duration(seconds: 40),
    this.lateLineWindow = const Duration(seconds: 35),
  }) : localVodId = null,
       onlineSource = null,
       onlineCard = null,
       entryCode = code,
       entryTitle = title,
       entryPoster = poster;

  final String? localVodId;
  final ActressOnlineSource? onlineSource;
  final OnlineVideoCard? onlineCard;
  final String? entryCode;
  final String entryTitle;
  final String entryPoster;
  final ActressLibraryDbFallback fallback;
  final AppRepository repository;
  final ActressOnlineFetch? onlineFetch;
  final JavdbApiClient? javdbClient;

  /// JavDB 三件在线播放页签的探活服务（测试/预览注入缝）；为空时组件以仓储现建。
  final CrossSiteProbeService? javdbProbeService;

  /// 剧照截帧器（JavDB 无剧照时的兜底）：测试注入假实现，
  /// 生产缺省走 MediaKitStillCapturer。
  final ActressStillCapturer? stillCapturer;

  /// 截帧缓存：测试注入临时目录版，生产缺省走 App 缓存目录。
  final ActressStillCache? stillCache;
  final FeedProbeFetch? probeFetch;
  final NativePlayer Function()? playerFactory;
  final ActressPlayUrlPrep? playUrlPrep;

  /// 搜线线路缓存（测试注入内存后端；生产缺省走
  /// SharedPreferences 本体，见 actress_line_cache.dart）。
  final ActressLineCache? lineCache;

  /// 持久预约线路存储（测试注入；生产走缺省
  /// SharedPreferences 本体，见 actress_line_reservation.dart）。
  final ActressLineReservation? lineReservation;

  /// 无播放链接补链写回（测试注入记录型假件；生产缺省走
  /// [ActressPlayUrlBackfiller] 写回女优库 video_play_urls，
  /// 见 actress_play_url_backfill.dart）。
  final ActressPlayUrlBackfillFn? playUrlBackfill;

  /// 删除本部过期播放链接（测试注入假件；生产缺省走
  /// [ActressExpiredPlayUrlPurger] 删生效库过期行，见
  /// actress_expired_play_url_purge.dart）。
  final ActressExpiredPlayUrlPurgeFn? expiredPlayUrlPurge;

  /// 磁力点按 → 115 离线提交的判定单元（测试注入假件；生产
  /// 缺省走引擎的登录判据 + 离线客户端，见 _prodMagnetSubmitter）。
  final MagnetOfflineSubmitter? magnetOffline;

  /// 打开详情页自动离线编排器（2026-11-27 改令：不用点，
  /// 拿到下载链接就自动交一条最优的；测试注入假件，生产
  /// 缺省见 _prodAutoOffline）。开关关着时不跑，点按提交
  /// 仍是手动兜底。
  final ActressAutoOffline? autoOffline;

  /// 竞速第三池（网盘池）：按番号在他 115 里找成品文件取
  /// 直链（测试注入假件，生产缺省见 _prodDriveFinder）。
  final DriveCodePlayFinder? drivePlayFinder;

  /// 磁力播放等待器：磁力经 115 离线落盘后页内直接播网
  /// 盘那一份（测试注入假件，生产缺省见 _prodMagnetPlayer）。
  final MagnetPlayWaiter? magnetPlay;

  /// 库内磁力三态解析器（测试注入假件；生产缺省现建默认
  /// 解析器，接 115 任务/已提交表/查盘，见 actress_magnet_state）。
  final MagnetDriveStateResolver? magnetStateResolver;

  /// 115 会员状态探针：回 true 才贴「会员」标；回 null/
  /// false 不贴（读不到不臆造）。测试注入假件，生产缺省
  /// 见 _prodVipProbe。
  final Future<bool?> Function()? pan115VipProbe;
  final void Function(String name)? onActress;
  final void Function(String tag)? onTag;
  final void Function(String code)? onSearchCode;

  /// 书架保存的播放线路（从书架打开时带进来）：本地直链仍
  /// 为首选，其次按这条原来源原线路续播，在线只作备选。
  /// 为空时读播放历史里保存的线路。
  final PlayRouteRecord? savedRoute;

  /// 页内嵌形态（榜单点作品不跳转）：宿主搜索与页签不变，
  /// 本详情只占宿主下方区域，返回只关本详情回女优作品。
  final bool embedded;
  final VoidCallback? onClose;

  /// 主竞速总闸（本地 + Dart 直连 + py 同层线）：到点还没
  /// 有验活赢家就转入后补线等待，不许无限转圈。测试可调短。
  final Duration raceGate;

  /// 后补线（MJV 现拉，整链约 45 秒）在主竞速全灭后额外
  /// 等待的窗口：窗口内后补线验活即接上起播，窗口耗尽才
  /// 定「暂无可播线路」。测试可调短。
  final Duration lateLineWindow;

  @override
  State<ActressWorkDetailPage> createState() => _ActressWorkDetailPageState();
}

class _ActressWorkDetailPageState extends State<ActressWorkDetailPage> {
  late final ActressOnlineClient _onlineClient = ActressOnlineClient();
  late final JavdbApiClient _javdb = widget.javdbClient ?? JavdbApiClient();

  /// py 桥（MissAV / 潮流索引 / MJV 现拉三线共用）：经
  /// 仓储既有 py 机件调种子蜘蛛，验活探针与竞速同源。
  late final ActressPyBridge _pyBridge = ActressPyBridge(
    widget.repository,
    verifyFetch: widget.probeFetch,
  );

  /// 后补线（MJV 现拉）：不进主竞速总闸，开页即后台现拉，
  /// 主线先播后它验活完只入换线池；主线全灭时在
  /// [lateLineWindow] 窗口内等它接上（见 _playBest）。
  final _lateLines = <_Line>[];

  ActressOnlineFetch get _fetch => widget.onlineFetch ?? _onlineClient.get;

  var _loading = true;
  String? _loadError;

  /// 补全链是否全部落定（成败都算）：详情页底线说明的显
  /// 示判定用——全链跑完仍没补到任何资料才出中文说明，
  /// 补全途中不闪。
  var _fillSettled = false;

  var _code = '';
  var _title = '';

  /// 译名/原名（JavDB origin_title 或 JavDB 标题，与当前标
  /// 题不同才有）：大标题旁出「翻译」切换，没数据不显示。
  var _altTitle = '';
  var _showAltTitle = false;

  /// 下载链接（JavDB 磁力真数据）：没数据整区不出、不编造。
  var _magnets = <JavdbMagnet>[];

  /// 库内磁力线路（本地库 video_play_urls 里 play_from 为
  /// magnet 或地址本身是 magnet: 的行）：只有本地入口、库里
  /// 真有才出「磁力（库内）」区，与 JavDB 下载链接区分开。
  var _dbMagnets = <String>[];

  /// 库内磁力的网盘三态（整部作品一份，解析器带查盘确认
  /// 后合成，见 _resolveDbMagnetState）。
  MagnetDriveState? _dbMagnetState;

  var _poster = '';
  var _date = '';
  var _duration = '';
  var _maker = '';
  var _publisher = '';
  var _series = '';
  var _director = '';
  var _score = '';
  var _scoreCount = 0;
  var _synopsis = '';
  var _synopsisZh = '';
  var _altTitleZh = '';
  var _typeName = '';

  /// 本地线路时效汇总（2027-01-01 用户令）：有时效线路才有
  /// 值，信息卡里摆一行到期提示；无时效信息为 null 不占位。
  PlayExpirySummary? _playExpiry;

  /// 本地线路原始三元组（url/来源/附属表到期日）：删过期
  /// 后本地重算时效行与线路池用，不必整页重拉详情。
  var _localPlayLines = <PlayLineExpiryInput>[];

  /// 删除过期链接在飞防重入。
  var _expiryPurgeBusy = false;

  late final ActressExpiredPlayUrlPurger _defaultExpiredPurger =
      ActressExpiredPlayUrlPurger();

  ActressExpiredPlayUrlPurgeFn get _expiredPurge =>
      widget.expiredPlayUrlPurge ??
      (({required String vodId}) =>
          _defaultExpiredPurger.deleteExpired(vodId: vodId));
  var _tags = <String>[];
  var _cast = <({String name, String avatar})>[];

  /// 当前页看作品（2026-12-16 用户令：点女优头像不跳转）：
  /// 点演员行头像把她的作品内嵌覆盖详情页，返回行/系统
  /// 返回关覆盖层回本片详情，不推新路由、不退详情页。
  String? _inlineActressName;

  /// 同番号互补头像表（归一化名 → 地址）：开页后从本地库其
  /// 他同番号行查回，演员区 ActressAvatar 第三级用；只存显
  /// 示层状态，不回写库。
  final _sameCodeAvatars = <String, String>{};
  final _stills = <String>[];
  final _lines = <_Line>[];
  var _alsoStarred = <Map<String, dynamic>>[];
  var _mayLike = <Map<String, dynamic>>[];

  /// 追剧（写本机书架）在飞的防重入位。
  var _shelfBusy = false;

  String? _playingLineId;

  /// 已登录网盘 id 集（详情页网盘线路显隐判据：未登录不显
  /// 该网盘线路，2026-12-14 用户令）。开页异步读引擎，读到
  /// 前网盘线不显示，读到后登录了的才出现。
  Set<String> _loggedInProviders = const {};
  String? _playingUrl;
  Duration _lastInlinePosition = Duration.zero;

  /// 当前起播线路的原始目标（代理加工前的 url + 请求头）：
  /// 线路缓存落存时按它记账，见 _handlePlaybackStarted。
  ActressPlayTarget? _playingTarget;

  /// 本页真出画过的线路 id 集：缓存线播死删缓存的判定用
  /// ——真播成功过的来源中途报错不误删（与火蚁同口径）。
  final _startedLineIds = <String>{};

  /// 系统自动预约的线路 id（2026-11-30 预搜＋预约切线）：
  /// 预搜/搜线结果落定后由 [_refreshAutoReservation] 按
  /// 「已探明（ready）＞已验活＞地址已备＞分层＞池序」挑
  /// 最优候选记下，播中判死时先切它、再回落既有池序扫描。
  /// 只活在本页会话内，退出即清，不落盘、不上屏（线路隐
  /// 藏令不动，预约无任何界面行）。
  String? _autoReservedLineId;

  /// 生产线路缓存本体（widget 未注入时用；独立小存储，
  /// 不写合并库本体）。
  late final ActressLineCache _defaultLineCache = ActressLineCache();

  ActressLineCache get _lineCache => widget.lineCache ?? _defaultLineCache;

  /// 无链接补链写回本体（widget 未注入时用）。
  late final ActressPlayUrlBackfiller _defaultPlayUrlBackfiller =
      ActressPlayUrlBackfiller();

  ActressPlayUrlBackfillFn get _playUrlBackfill =>
      widget.playUrlBackfill ?? _defaultPlayUrlBackfiller.backfill;

  /// 按番号/在线入口在本地库反查到的作品 id（补链写回
  /// 落行用；本地入口直接用 localVodId）。反查到作品但
  /// 没播放链接时也记——那正是要补的对象。
  String? _resolvedLocalVodId;

  /// 本页已尝试写回的补链地址（同址只写一次，验活赢家
  /// 与真出画两个钩子共用这本账）。
  final _backfillTriedUrls = <String>{};

  /// 本页已把补链写进库：之后其余线不再重复写（库里已
  /// 有链接，写回器本身也会拒，这里先省一次开库）。
  var _backfillDone = false;

  /// 生产持久预约存储本体（widget 未注入时用）。判死切线序
  /// 的第二顺位（裁决 #6）：预搜会话自动预约 → 持久预约 →
  /// 池序，见 [_onInlinePlaybackError]。
  late final ActressLineReservation _defaultLineReservation =
      ActressLineReservation();

  ActressLineReservation get _lineReservation =>
      widget.lineReservation ?? _defaultLineReservation;

  /// 持久预约读取（备忘：进页后第一次被问起时起跑，之后同
  /// 一页内复用同一 Future；读不到/没预约回 null，不挡页）。
  Future<ReservedActressLine?>? _persistentReservationFuture;

  Future<ReservedActressLine?> _persistentReservation() {
    final existing = _persistentReservationFuture;
    if (existing != null) return existing;
    if (_code.isEmpty) return Future.value(null);
    return _persistentReservationFuture = _lineReservation.reservationFor(
      _code,
    );
  }

  /// 持久预约的 sourceId → 本页线路：预约的来源命名空间是
  /// 站点/蜘蛛源 id（drama.source 口径），本页线路 id 带家
  /// 别前缀（dart-/py-/xsite-…）与缓存前缀（cache:），逐层
  /// 剥开比对；对不上回 null（落回池序，行为不变）。
  _Line? _lineForReservedSource(String sourceId) {
    final want = sourceId.trim();
    if (want.isEmpty) return null;
    for (final line in _lines) {
      var id = line.id;
      if (id.startsWith(_cacheLinePrefix)) {
        id = id.substring(_cacheLinePrefix.length);
      }
      if (id == want) return line;
      if (id.startsWith('dart-') && id.substring(5) == want) return line;
      if (id.startsWith('py-') && id.substring(3) == want) return line;
      if (id.startsWith('xsite-')) {
        final rest = id.substring(6);
        final bar = rest.indexOf('|');
        final source = bar >= 0 ? rest.substring(0, bar) : rest;
        if (source == want) return line;
      }
    }
    return null;
  }

  /// 线路池里缓存线的 id 前缀：缓存线以「cache:」+ 原搜线
  /// 线路 id 入池，与原线并存（原线照常后台搜、播成后覆
  /// 盖缓存），优先级由 _playBest 的分层裁决。
  static const _cacheLinePrefix = 'cache:';

  /// 可入缓存的线路 id（搜线三摊：Dart 直连源 / py 桥 /
  /// JavDB 跨站页签线）。数据库线路（local-*）、网盘池与
  /// 磁力网盘线（115 直链是会话链）不入缓存。
  static bool _isSearchLineId(String id) =>
      id.startsWith('dart-') || id.startsWith('py-') || id.startsWith('xsite-');

  /// 记忆播放的历史键：与全屏 PlayerPage 打开本作品时用的
  /// bookId 逐字一致（全屏那边就是这个式子），内嵌与全屏共用
  /// 同一条目、互相续得上。
  String get _historyBookId => 'actress:work:${widget.localVodId ?? _code}';

  /// 从整页播放器退回详情页时的续播位置：全屏往返的恢复起播
  /// 与新线路起播都从历史条目按统一判定算（见 _startPlayback /
  /// _openFullscreenPlayer），不再一律清零——清零就是此前内嵌
  /// 面没有记忆播放的原因。
  Duration? _resumePosition;

  /// 保存的播放线路（书架带入或历史读回）：竞速分层用，
  /// 本地直链之后、缓存与在线备选之前。
  PlayRouteRecord? _savedRoute;
  var _savedRouteLoaded = false;

  /// 线路缓存入池期约：竞速前等它落定（短超时），保存的
  /// 在线线路若以缓存线形态在池里，不被竞速抢先漏掉。
  Future<void>? _cachedLinesFuture;
  var _playBusy = false;
  String? _playError;
  final _autoTried = <String>{};
  bool _switchingLine = false;

  /// 去广告包裹地址起播超时已同线重试包裹一次的线路 id：
  /// 清洗慢被超时打断时先重试包裹（清洗多半已进缓存），
  /// 不直接回退带广告原链；再失败才走终端兜底。
  final _wrappedTimeoutRetried = <String>{};

  /// 页面线路（91三级/黄果/591AV）播放中签名过期自动换链
  /// 预算：同线现换新链续播，换来的链立刻又死才判死换线。
  final _pageLineRefresh = PageLineRefreshBudget();
  static bool _stillCaptureBusy = false;
  var _watchReported = false;
  var _browseReported = false;
  var _generation = 0;

  bool get _isOnlineEntry => widget.onlineCard != null;

  @override
  void initState() {
    super.initState();
    unawaited(_loadLoggedInProviders());
    if (_isOnlineEntry) {
      final card = widget.onlineCard!;
      final source = widget.onlineSource!;
      // 番号全源统一提取（2026-11-27）：此前只有 123AV 提，
      // 其余源番号为空、补全链与竞速线全部早退、详情页全
      // 空白（用户实报 UMSO-659）。
      _code = actressOnlineCardCode(source, card);
      _title = card.title;
      _poster = card.cover;
      _loading = false;
      _setupLinesForOnlineEntry();
      _startSupplements();
      _kickAutoPlay();
    } else if (widget.entryCode != null) {
      // 番号入口先归一（2026-11-30 自查 #2）：JavDB 等在线
      // 段给的番号带渠道序号前缀（003T28-276），原串直搜
      // 各站必然搜不到——进页先剥成规范形 T28-276 再装配
      // 线路，与键集口径一致（火蚁 003T28-276 实报同款）。
      _code = actressCanonicalCode(widget.entryCode!);
      _title = widget.entryTitle;
      _poster = widget.entryPoster;
      _loading = false;
      _appendOnlineLines();
      _startSupplements();
      _kickAutoPlay();
    } else {
      unawaited(_loadLocalDetail());
    }
  }

  @override
  void dispose() {
    _generation++;
    // 离页即停磁力播放轮询，别在后台空转。
    _magnetPlayGen++;
    (widget.magnetPlay ?? _prodMagnetPlayer).cancel();
    _magnetP2pStatsTimer?.cancel();
    final session = _magnetP2pSession;
    if (session != null) MagnetP2pEngine.instance.stop(session.handle);
    super.dispose();
  }

  // ================= 数据装配 =================

  Future<void> _loadLocalDetail() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final result = await widget.fallback
          .handle({'op': 'detail', 'vodId': widget.localVodId!})
          .timeout(const Duration(seconds: 20));
      if (!mounted || generation != _generation) return;
      if (result['ok'] != true || result['item'] is! Map) {
        // 本地库没有这部（书架老记录归一 local:<番号>、或库
        // 换了）：不卡死在错误页，回落按番号入口——本地库按
        // 番号反查 + 在线线路照常搜，保存链接在场时 _playBest
        // 先播保存链接不搜（2026-12-16 书架线路批）。
        final code = actressCanonicalCode(widget.localVodId!);
        if (code.isNotEmpty && !_localFallbackTried) {
          _localFallbackTried = true;
          setState(() {
            _loading = false;
            _loadError = null;
            _code = code;
            if (_title.isEmpty) _title = widget.entryTitle;
            if (_poster.isEmpty) _poster = widget.entryPoster;
          });
          _appendOnlineLines();
          _startSupplements();
          _kickAutoPlay();
          return;
        }
        setState(() {
          _loading = false;
          _loadError = actressDbErrorText(
            result['error'],
            fallback: '详情没拉到，点按重试',
          );
        });
        return;
      }
      final item = Map<String, dynamic>.from(result['item'] as Map);
      _resolvedLocalVodId = widget.localVodId;
      setState(() {
        _loading = false;
        _code = (item['vodId'] ?? widget.localVodId!).toString();
        _title = (item['title'] ?? '').toString();
        _poster = (item['pic'] ?? '').toString();
        _date = (item['date'] ?? '').toString();
        _typeName = (item['typeName'] ?? '').toString();
        _synopsis = (item['content'] ?? '').toString().trim();
        // 剧照播种（2026-11-29 瘦身批）：桥 detail 回的库内
        // stills 先落位（瘦身库存 videos.stills，现网数据为
        // 空、字段先通；完整库不回此键时行为不变），在线/
        // JavDB/截帧补全随后照旧往 _stills 里加。
        final localStills = [
          for (final row in (item['stills'] as List? ?? const []))
            if (row.toString().isNotEmpty) row.toString(),
        ];
        if (localStills.isNotEmpty) {
          _stills
            ..clear()
            ..addAll(localStills);
        }
        _tags = cleanActressDetailTags([
          for (final row in (item['tags'] as List? ?? const [])) row.toString(),
        ]);
        _recordTags();
        _cast = [
          for (final row in (item['actressInfo'] as List? ?? const []))
            if (row is Map)
              (
                name: (row['name'] ?? '').toString(),
                avatar: (row['avatar'] ?? '').toString(),
              ),
        ];
        if (_cast.isEmpty) {
          _cast = [
            for (final row in (item['actresses'] as List? ?? const []))
              (name: row.toString(), avatar: ''),
          ];
        }
        _dbMagnets = [
          for (final row in (item['magnetUrls'] as List? ?? const []))
            if (row.toString().isNotEmpty) row.toString(),
        ];
        _dbMagnetState = null;
        // 库内线路只收直链：磁力行走磁力区/网盘链，不冒充
        // 本地直链进竞速（磁力排前面会把真直链挤掉、验活
        // 必挂，在线备选反而抢了首选——292MY-997 定根）。
        final rawPlayUrls = item['playUrls'] as List? ?? const [];
        final rawPlaySources = item['playSources'] as List? ?? const [];
        // 线路时效汇总（到期显示）：附属表 expires_at / URL
        // e 参数 / play_from 文案三路判定，口径见
        // play_url_expiry.dart。只算汇总一行，线路列表本身
        // 仍不上屏（2026-11-27 隐藏令不变）。
        final rawPlayExpiries = item['playExpiries'] as List? ?? const [];
        _localPlayLines = [
          for (var i = 0; i < rawPlayUrls.length; i++)
            PlayLineExpiryInput(
              url: _playUrlText(rawPlayUrls[i]),
              source: i < rawPlaySources.length
                  ? rawPlaySources[i].toString()
                  : '',
              metaExpiresAt: i < rawPlayExpiries.length
                  ? rawPlayExpiries[i].toString()
                  : '',
            ),
        ];
        _playExpiry = summarizePlayExpiry([
          for (final line in _localPlayLines)
            playUrlExpiryOf(
              url: line.url,
              source: line.source,
              metaExpiresAt: line.metaExpiresAt,
            ),
        ]);
        // surrit 盾线沉本地线队尾（补丁123 MissAV 线修复）：
        // who's/8k 先播、MissAV 备选，单线仍播它。只排库内线。
        final playEntries = shieldCdnLast(<({String url, String source})>[
          for (var i = 0; i < rawPlayUrls.length; i++)
            if (isDirectPlayUrl(_playUrlText(rawPlayUrls[i])) ||
                isPageLineUrl(_playUrlText(rawPlayUrls[i])))
              (
                url: _playUrlText(rawPlayUrls[i]),
                source: dbPlaySourceDisplayName(
                  i < rawPlaySources.length ? rawPlaySources[i].toString() : '',
                ),
              ),
        ], (e) => e.url);
        _lines
          ..clear()
          ..addAll([
            for (var i = 0; i < playEntries.length; i++)
              _Line(
                id: 'local-$i',
                // 数据库线路标记站点来源（黄色仓库/8k影库等），
                // 没标记才退「本地 · 线路N」。
                label: playEntries[i].source.isNotEmpty
                    ? playEntries[i].source
                    : (playEntries.length > 1 ? '本地 · 线路${i + 1}' : '本地'),
                target: ActressPlayTarget(playEntries[i].url),
              ),
          ]);
        _mayLike = [
          for (final row in (item['related'] as List? ?? const []))
            if (row is Map) Map<String, dynamic>.from(row),
        ];
      });
      if (_dbMagnets.isNotEmpty) {
        unawaited(_resolveDbMagnetState());
      }
      // 增量覆盖层磁力并入（2026-12-09 磁力增量入库）：
      // 导入库本体不动，增量作品磁力汇进库内磁力行可播。
      unawaited(() async {
        final extra = await MagnetImportStore.instance.magnetUrlsForCode(_code);
        if (!mounted || generation != _generation || extra.isEmpty) return;
        setState(() {
          _dbMagnets = {..._dbMagnets, ...extra}.toList();
        });
        unawaited(_resolveDbMagnetState());
      }());
      _appendOnlineLines();
      _startSupplements();
      _kickAutoPlay();
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _loadError = actressErrorText(error, fallback: '详情没拉到，点按重试');
      });
    }
  }

  void _setupLinesForOnlineEntry() {
    final source = widget.onlineSource!;
    final card = widget.onlineCard!;
    _lines.add(
      _Line(
        id: 'dart-${source.id}',
        label: source.label,
        resolver: () async {
          final play = await source
              .resolvePlay(card, fetch: _fetch)
              .timeout(const Duration(seconds: 35));
          _fillFromOnlineInfo(play.detail);
          return ActressPlayTarget(play.streamUrl, play.headers);
        },
      ),
    );
    _appendOnlineLines(includeSelf: false);
  }

  /// 在线线追加（本地作品与在线作品共用）：网盘池（115 按
  /// 番号找成品）一条、123AV/PH/18AV 走 Dart 直连、MissAV
  /// 与潮流索引走 py 桥（同层竞速）、（在线作品时）本地库
  /// 按番号反查一条；MJV 现拉整链约 45 秒、超过主竞速总
  /// 闸，单独作后补线（_lateLines），不进主竞速。竞速参与
  /// 者：本地女优库（开页即在的本地线路 / 按番号反查）＋
  /// 网盘池＋123AV → PH → 18AV → MissAV → 潮流索引。
  /// 2026-11-27 用户令：演员库删除 who's 在线
  /// 线路（片库 who's py 站本体不动）。加完即启动后台
  /// 搜索，互不阻塞。
  void _appendOnlineLines({bool includeSelf = true}) {
    if (_code.isEmpty) return;
    // 竞速第三池（网盘池，2026-11-27 令）：115 里按番号找
    // 得到的成品文件。与其余线路同口径：开页即后台开搜、
    // 边搜边验，找片器自带 12 秒超时、超时/未登入自动弃
    // 池，不拖慢其余两池。
    if (!_lines.any((line) => line.id == 'cloud-pan115')) {
      _lines.add(
        _Line(id: 'cloud-pan115', label: '115网盘', resolver: _resolveDriveLine),
      );
    }
    for (final source in kActressLineSources) {
      if (!includeSelf && source.id == widget.onlineSource?.id) continue;
      if (_lines.any((line) => line.id == 'dart-${source.id}')) continue;
      _lines.add(
        _Line(
          id: 'dart-${source.id}',
          label: source.label,
          resolver: () => _resolveDartLine(source),
        ),
      );
    }
    if (widget.onlineSource?.id != 'missav') {
      _lines.add(
        _Line(
          id: 'py-missav',
          label: 'MissAV',
          resolver: () => _pyBridge
              .playMissavByCode(_code)
              .timeout(const Duration(seconds: 35)),
        ),
      );
    }
    if (widget.onlineSource?.id != 'chaoliu') {
      _lines.add(
        _Line(
          id: 'py-chaoliu-index',
          label: '潮流',
          resolver: () => _pyBridge
              .playChaoliuIndex(_code)
              .timeout(const Duration(seconds: 35)),
        ),
      );
    }
    _lateLines.add(
      _Line(
        id: 'py-mjv-live',
        label: 'MJV',
        resolver: () => _pyBridge
            .playChaoliuLive(_code)
            .timeout(const Duration(seconds: 90)),
      ),
    );
    if (_isOnlineEntry || widget.entryCode != null || _localFallbackTried) {
      _lines.add(
        _Line(id: 'local-by-code', label: '本地', resolver: _resolveLocalByCode),
      );
    }
    // 本地优先不后台搜在线（2026-12-17 用户令）：本地直链
    // 在场、或本地按番号反查还没落定（在线/番号入口，库
    // 里可能就有直链）、或书架保存链接已带入时，在线线只
    // 留 resolver 作播死换线备选，不开页就白搜被墙站点。
    // 本地/保存落定无果后由 _playBest 的优先门放行后台搜。
    final hasLocalDirect = _lines.any(
      (line) => line.id.startsWith('local-') && line.target != null,
    );
    final hasLocalResolver = _lines.any(
      (line) =>
          line.id.startsWith('local-') &&
          line.target == null &&
          line.resolver != null,
    );
    final hasSavedUrl = widget.savedRoute?.hasSavedUrl ?? false;
    final holdOnlineSearch = hasLocalDirect || hasLocalResolver || hasSavedUrl;
    for (final line in _lines) {
      if (holdOnlineSearch && !line.id.startsWith('local-')) continue;
      if (line.resolver != null && line.status == _LineStatus.searching) {
        unawaited(_runLineSearch(line));
      }
    }
    // 后补线（MJV 现拉）同口径：本地/保存优先未落定前不
    // 后台现拉（此前无条件开拉，本地在场也白跑 45 秒链）；
    // 放行后开拉，resolve 期约已缓存，_playBest 等它时不
    // 重复取。主竞速全灭时 _waitLateWinner 也会现拉兜底。
    if (!holdOnlineSearch) {
      for (final line in _lateLines) {
        if (line.resolver != null && line.status == _LineStatus.searching) {
          unawaited(_runLineSearch(line));
        }
      }
    }
    // 线路缓存入池（2026-11-29 对齐火蚁）：上次搜线真播成
    // 功过的线路开页即备好地址进池，点播放时不必再等搜线
    // ——缓存只在播放键背后摆线，线路行照旧不上屏（隐藏
    // 令不动）。优先级数据库线路＞缓存＞搜线由 _playBest
    // 分层裁决，不靠入池顺序。
    _cachedLinesFuture = _loadCachedLines();
    unawaited(_cachedLinesFuture);
  }

  /// 读本作品的缓存线路并入池：插在数据库线路之后、搜线
  /// 之前（池内顺序同时是播中自动换线的尝试顺序）。缓存
  /// 读不到/为空静默跳过，绝不挡开页与竞速。
  Future<void> _loadCachedLines() async {
    if (_code.isEmpty) return;
    final List<CachedActressLine> cached;
    try {
      cached = await _lineCache.linesFor(_code);
    } catch (_) {
      return; // 缓存本体已吞错，这里只兜注入假件的异常。
    }
    if (!mounted || cached.isEmpty) return;
    setState(() {
      var insertAt = 0;
      for (var i = 0; i < _lines.length; i++) {
        if (_lines[i].id.startsWith('local-')) insertAt = i + 1;
      }
      for (final line in cached) {
        final id = '$_cacheLinePrefix${line.sourceId}';
        if (_lines.any((row) => row.id == id)) continue;
        _lines.insert(
          insertAt++,
          _Line(
            id: id,
            // 缓存旧标注按真实来源归一（本地旧标女优库改本地，
            // 网盘显具体网盘名），不沿用串标。
            label: playLineSourceLabel(
              routeId: line.sourceId,
              rawLabel: line.sourceLabel,
            ),
            target: ActressPlayTarget(line.url, line.headers),
          ),
        );
      }
    });
    _refreshAutoReservation();
  }

  Future<void> _runLineSearch(_Line line) async {
    try {
      final target = await line.resolve();
      if (!mounted) return;
      setState(() {
        if (target != null) {
          line.status = _LineStatus.ready;
        } else {
          line.status = _LineStatus.empty;
          line.note = '未找到';
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        line.status = _LineStatus.failed;
        line.note = _lineErrorText(error);
      });
    }
    // 搜线落定即重挑自动预约（新候选可能更优）。
    _refreshAutoReservation();
  }

  /// 本地/保存优先门落定无果后放行在线后台搜（含后补
  /// 线）：只起还没起跑的线，已在飞/已落定的不重复搜。
  void _kickOnlineSearches() {
    for (final line in [..._lines, ..._lateLines]) {
      if (line.resolver != null &&
          line.target == null &&
          line.status == _LineStatus.searching &&
          line.resolveFuture == null) {
        unawaited(_runLineSearch(line));
      }
    }
  }

  /// 线路分层（与 _playBest 竞速分层同口径）：数据库线路
  /// 0、缓存线路 1、搜线 2。
  int _tierOfLine(_Line line) => line.id.startsWith('local-')
      ? 0
      : line.id.startsWith(_cacheLinePrefix)
      ? 1
      : 2;

  /// 挑自动预约线：正在播的、已试判死的、探空/探失败的都
  /// 不够格；还在搜（没落定、地址也没备着）的同样不够格
  /// ——预约必须是预搜「落定」的候选，判死切过去要能立刻
  /// 解址起播，不能先卡在它自己的搜索上。够格里按（已探
  /// 明 ready 在前、已验活在前、地址已备在前、分层、池序）
  /// 取最优。没有够格的回 null。
  _Line? _pickAutoReservedLine() {
    _Line? best;
    List<int>? bestKey;
    for (var i = 0; i < _lines.length; i++) {
      final line = _lines[i];
      if (line.id == _playingLineId) continue;
      if (_autoTried.contains(line.id)) continue;
      if (line.status == _LineStatus.empty ||
          line.status == _LineStatus.failed) {
        continue;
      }
      if (line.target == null && line.resolver == null) continue;
      // 未落定（还在搜）且地址没备着：不作预约，只留给
      // 报错换线的池序回落（既有口径）。
      if (line.status != _LineStatus.ready && line.target == null) {
        continue;
      }
      final key = <int>[
        line.status == _LineStatus.ready ? 0 : 1,
        line.verified ? 0 : 1,
        line.target != null ? 0 : 1,
        _tierOfLine(line),
        i,
      ];
      var better = bestKey == null;
      if (bestKey != null) {
        for (var k = 0; k < key.length; k++) {
          if (key[k] != bestKey[k]) {
            better = key[k] < bestKey[k];
            break;
          }
        }
      }
      if (better) {
        best = line;
        bestKey = key;
      }
    }
    return best;
  }

  /// 重挑自动预约并记下（内部状态，不上屏、不触发重建）。
  void _refreshAutoReservation() {
    if (!mounted) return;
    _autoReservedLineId = _pickAutoReservedLine()?.id;
    // 持久预约读取顺手起跑（备忘去重，不挡任何事）：判死
    // 当口只等落定，不现读现等。
    unawaited(_persistentReservation());
  }

  Future<ActressPlayTarget?> _resolveDartLine(
    ActressOnlineSource source,
  ) async {
    final cards = await source
        .fetchCards(
          primaryId: source.defaultPrimaryId,
          secondaryId: source.defaultSecondaryId,
          // 种子用规范形（渠道前缀已剥）：带前缀原样搜站方
          // 只会查无此物；命中判定仍用原始 _code（判定侧全
          // 归一，两种写法同结果）。
          query: actressCanonicalCode(_code),
          page: 1,
          fetch: _fetch,
        )
        .timeout(const Duration(seconds: 30));
    OnlineVideoCard? hit;
    for (final card in cards) {
      if (actressOnlineCardMatches(source: source, card: card, code: _code)) {
        hit = card;
        break;
      }
    }
    if (hit == null) return null;
    final play = await source
        .resolvePlay(hit, fetch: _fetch)
        .timeout(const Duration(seconds: 35));
    _fillFromOnlineInfo(play.detail);
    return ActressPlayTarget(play.streamUrl, play.headers);
  }

  Future<ActressPlayTarget?> _resolveLocalByCode() async {
    // 国产/黄色仓库作品 vod_id 是 hsck_<数字> 这类库内 id，
    // 不是番号：先拿它当 vodId 直查详情取库内播放链接，
    // 查到直接播，不绕搜索、更不去在线站补链（2026-12-14
    // 用户令：本地数据库有播放链接为什么还要从 AV01 补）。
    // 番号归一会把 hsck_1000 改成 HSCK-1000，库内 vod_id
    // 原形是 hsck_1000：两种形态都直查一遍。
    for (final candidate in <String>{
      _code,
      _code.toLowerCase(),
      _code.toLowerCase().replaceAll('-', '_'),
    }) {
      if (!candidate.contains('_')) continue;
      final direct = await widget.fallback
          .handle({'op': 'detail', 'vodId': candidate})
          .timeout(const Duration(seconds: 20));
      if (direct['ok'] == true && direct['item'] is Map) {
        _resolvedLocalVodId = candidate;
        final item = Map<String, dynamic>.from(direct['item'] as Map);
        for (final row in (item['playUrls'] as List? ?? const [])) {
          final url = _playUrlText(row);
          if (isDirectPlayUrl(url) || isPageLineUrl(url))
            return ActressPlayTarget(url);
        }
      }
    }
    final search = await widget.fallback
        .handle({'op': 'search', 'q': _code, 'page': 1})
        .timeout(const Duration(seconds: 20));
    if (search['ok'] != true) return null;
    String? vodId;
    for (final row in (search['items'] as List? ?? const [])) {
      if (row is Map &&
          (row['vodId'] ?? '').toString().toLowerCase() ==
              _code.toLowerCase()) {
        vodId = (row['vodId'] ?? '').toString();
        break;
      }
    }
    if (vodId == null) return null;
    // 反查到作品先记 id：它没有播放链接时详情搜到的线
    // 要写回这一行（无链接补链），不能等有链接才记。
    _resolvedLocalVodId = vodId;
    final detail = await widget.fallback
        .handle({'op': 'detail', 'vodId': vodId})
        .timeout(const Duration(seconds: 20));
    if (detail['ok'] != true || detail['item'] is! Map) return null;
    final item = Map<String, dynamic>.from(detail['item'] as Map);
    // 库内磁力一并收割（2026-11-28 验收线：哪个入口进来、只
    // 要番号在库里挂有磁力，详情页就必须显示磁力区）：在线/
    // 按番号入口原本只取播放线路，磁力区永远是空的，这里补
    // 上——与本地入口同一份 detail 数据、同一判定，不另查。
    // 作品可能只有磁力没有播放线路，所以收割放在线路判空
    // 之前。
    final magnets = [
      for (final row in (item['magnetUrls'] as List? ?? const []))
        if (row.toString().isNotEmpty) row.toString(),
    ];
    if (magnets.isNotEmpty && mounted) {
      // 双线路都要有：库内磁力与已有磁力并集，不因已有
      // 一条就丢其余（2026-12-30 用户令）。
      setState(() => _dbMagnets = {..._dbMagnets, ...magnets}.toList());
      unawaited(_resolveDbMagnetState());
    }
    if (_mayLike.isEmpty) {
      setState(() {
        _mayLike = [
          for (final row in (item['related'] as List? ?? const []))
            if (row is Map) Map<String, dynamic>.from(row),
        ];
      });
    }
    final rawSources = item['playSources'] as List? ?? const [];
    final rawUrls = item['playUrls'] as List? ?? const [];
    final dual = assembleDualLines([
      for (final row in rawUrls)
        if (isDirectPlayUrl(_playUrlText(row)) ||
            isPageLineUrl(_playUrlText(row)))
          _playUrlText(row),
    ], magnets);
    // 按番号反查的库内线同口径：surrit 沉队尾（来源标记
    // 按原下标取，降序后标签可能与线错位一格——来源名只
    // 是显示、且 DB 层已先排过序，这里是远程旧回包兜底）。
    final urls = shieldCdnLast(dual.playUrls, (u) => u);
    if (urls.isEmpty) return null;
    // 库内多条播放链接全挂（首条经本线 target，其余各成
    // 一线带来源名），不只取第一条丢掉 8k 等其余线路。
    for (var i = 1; i < urls.length; i++) {
      final id = 'local-code-$i';
      if (_lines.any((line) => line.id == id)) continue;
      final source = dbPlaySourceDisplayName(
        i < rawSources.length ? rawSources[i].toString() : '',
      );
      _lines.add(
        _Line(
          id: id,
          label: source.isNotEmpty ? source : '本地 · 线路${i + 1}',
          target: ActressPlayTarget(urls[i]),
        ),
      );
    }
    return ActressPlayTarget(urls.first);
  }

  /// 标签关联番号落覆盖层（2026-12-09 令）：补全拿到标签
  /// 就记，点标签可筛同标签番号；失败静默不挡详情。
  void _recordTags() {
    if (_code.trim().isEmpty || _tags.isEmpty) return;
    unawaited(ActressTagCodeStore.shared.recordTagsForCode(_code, _tags));
  }

  void _openTag(String tag) {
    final handler = widget.onTag;
    if (handler != null) {
      handler(tag);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ActressTagWorksPage(
          tag: tag,
          fallback: widget.fallback,
          repository: widget.repository,
        ),
      ),
    );
  }

  /// 在线详情信息回填：只补空位，不覆盖已有（本地库优先）。
  void _fillFromOnlineInfo(OnlineDetailInfo info) {
    if (!mounted) return;
    setState(() {
      if (_title.isEmpty || _title == _code) {
        if (info.title.isNotEmpty) _title = info.title;
      }
      if (_poster.isEmpty && info.poster.isNotEmpty) _poster = info.poster;
      if (_date.isEmpty) _date = info.date;
      if (_duration.isEmpty) _duration = info.duration;
      if (_maker.isEmpty) _maker = info.maker;
      for (final tag in cleanActressDetailTags(info.tags)) {
        if (!_tags.contains(tag) && _tags.length < 20) _tags.add(tag);
      }
      _recordTags();
      for (final still in info.stills) {
        if (!_stills.contains(still) && _stills.length < 24) {
          _stills.add(still);
        }
      }
      if (_cast.isEmpty && info.actresses.isNotEmpty) {
        _cast = [for (final name in info.actresses) (name: name, avatar: '')];
      }
    });
  }

  // ================= 后台补充（不挡开页） =================

  /// 字幕提前入库（2026-12-24 用户令：拿数据库里面的番号
  /// 和其他相关信息核对字幕、提前把字幕写入数据库）：开页
  /// 先按番号+已有信息预取，补全落定后带齐女优/日期/时长/
  /// 厂商再补一轮（首轮 miss 不挡第二轮）。只入库不挂载，
  /// 起播时字幕层先查库秒挂；8k 内部编号无番号不搜。
  void _prefetchSubtitle({bool ignoreMiss = false}) {
    if (_code.isEmpty || isInternal8kCode(_code)) return;
    unawaited(
      SubtitleLibrary.prefetch(
        SubtitleWorkInfo(
          code: _code,
          title: _title,
          actresses: [for (final c in _cast) c.name],
          releaseDate: _date,
          durationMinutes: parseSubtitleDurationMinutes(_duration),
          maker: _maker,
        ),
        ignoreMiss: ignoreMiss,
      ),
    );
  }

  void _startSupplements() {
    _fillSettled = false;
    _prefetchSubtitle();
    final fills = <Future<void>>[
      _loadCodeMeta(),
      _loadSameCodeFill(),
      // JavDB 补充跑完（成败都算）再看剧照：仍为空才走截帧兜底；
      // 磁力网页补位同理挂在 JavDB 之后（本地/JavDB 磁力都空
      // 才查，见 _loadWebMagnetSupplement）。
      // 落盘秒显（2026-12-12 用户令）：先读本地覆盖层填
      // 空位上屏，核心齐全不再联网补全；残份后台补缺、
      // 补完更新落盘，下次打开就是补全后的样子。
      _loadOverlayFill().then((_) async {
        // 8k 内部编号（国产无番号）不走 JAV 补全：查不到回
        // 首页导航曾把类别污染成整排菜单带字幕。
        if (!_overlayCoreComplete && !isInternal8kCode(_code)) {
          await _loadJavdbSupplement();
          await _loadJavbusSupplement();
        }
        await _captureStillsFallback();
        if (!isInternal8kCode(_code)) await _loadWebMagnetSupplement();
        await _translateForeignTexts();
        await _persistOverlayFill();
      }),
      _loadAlsoStarred(),
    ];
    // 在线入口：开页就后台拉本源详情（剧照/演员/信息回填），
    // 不等点播才在线路解析里顺带回填——剧照区要开页就有。
    final source = widget.onlineSource;
    final card = widget.onlineCard;
    if (source != null && card != null) {
      fills.add(() async {
        try {
          final info = await source
              .fetchInfo(card, fetch: _fetch)
              .timeout(const Duration(seconds: 30));
          if (info != null) _fillFromOnlineInfo(info);
        } catch (_) {
          // 本源详情拉不到不挡页：其余补充链照常。
        }
      }());
    }
    // 全部补全路都落定后记一笔：详情页底线说明（全链补不
    // 到时给中文说明、不留空白）靠它判定，见 _scrollBody。
    unawaited(
      Future.wait(fills).whenComplete(() {
        if (mounted) setState(() => _fillSettled = true);
        // 补全落定：女优/日期/时长/厂商齐了再核对预取一轮。
        _prefetchSubtitle(ignoreMiss: true);
      }),
    );
  }

  /// 同番号互补（2026-11-27 用户令）：本行简介为空、同行演
  /// 员没头像时，从本地库**其他同番号行**借——简介取最长的
  /// 一份（兜底层已选好），头像按归一化名对到本页演员（异
  /// 名不串）。只填空位：本行简介已有绝不覆盖；头像只作
  /// ActressAvatar 的第三级外源，本行地址优先。来源只限库
  /// 内同番号行，不外呼、不编造、不回写库。
  Future<void> _loadSameCodeFill() async {
    final vodId = widget.localVodId ?? '';
    if (vodId.isEmpty && _code.isEmpty) return;
    final generation = _generation;
    try {
      final result = await widget.fallback
          .handle({'op': 'sameCode', 'vodId': vodId, 'code': _code})
          .timeout(const Duration(seconds: 20));
      if (!mounted || generation != _generation) return;
      if (result['ok'] != true) return;
      final content = (result['content'] ?? '').toString().trim();
      final avatars = <String, String>{};
      for (final row in (result['avatars'] as List? ?? const [])) {
        if (row is! Map) continue;
        final name = (row['name'] ?? '').toString();
        final url = (row['avatar'] ?? '').toString().trim();
        if (name.isEmpty || url.isEmpty) continue;
        final key = actressNameKey(name);
        final existing = avatars[key];
        // 同名多份时优先地址可用的那份（占位形态不占坑）。
        if (existing == null ||
            (!actressAvatarUrlUsable(existing) &&
                actressAvatarUrlUsable(url))) {
          avatars[key] = url;
        }
      }
      if (content.isEmpty && avatars.isEmpty) return;
      setState(() {
        if (_synopsis.isEmpty && content.isNotEmpty) _synopsis = content;
        _sameCodeAvatars.addAll(avatars);
      });
    } catch (_) {
      // 同番号互补拉不到不挡页：其余补充链照常。
    }
  }

  Future<void> _loadCodeMeta() async {
    if (_code.isEmpty) return;
    try {
      final meta = await loadCodeMetaForDrama(
        dramaId: _code,
        title: _title,
        sourceId: whosSourceId,
      );
      if (!mounted || meta == null) return;
      setState(() {
        if (_director.isEmpty) _director = meta.director;
        if (_maker.isEmpty) _maker = meta.maker;
        if (_date.isEmpty && meta.year != null) _date = '${meta.year}';
        if (_cast.isEmpty) {
          _cast = [
            for (final row in meta.castWithAvatars)
              (name: row.name, avatar: row.avatarUrl),
          ];
        } else {
          final avatars = {
            for (final row in meta.castWithAvatars) row.name: row.avatarUrl,
          };
          _cast = [
            for (final person in _cast)
              (
                name: person.name,
                avatar: person.avatar.isNotEmpty
                    ? person.avatar
                    : (avatars[person.name] ?? ''),
              ),
          ];
        }
      });
      unawaited(_loadAlsoStarred());
    } catch (_) {
      // 元数据资源缺失/损坏不挡详情页。
    }
  }

  /// 覆盖层核心字段齐全（开页读落盘后判定）：齐全跳过
  /// JavDB/JavBus 联网补全，直接用落盘资料。
  var _overlayCoreComplete = false;

  /// 读本地覆盖层秒显：只填空位不覆盖本地库已有资料。
  Future<void> _loadOverlayFill() async {
    if (_code.isEmpty) return;
    final entry = await readFilmFillOverlay(_code);
    if (!mounted || entry == null) return;
    final fill = entry.fill;
    _overlayCoreComplete = filmFillCoreComplete(fill);
    setState(() {
      if (_poster.isEmpty) _poster = fill.cover;
      if (_date.isEmpty) _date = fill.releaseDate;
      if (_duration.isEmpty) _duration = fill.durationText;
      if (_maker.isEmpty) _maker = fill.maker;
      if (_publisher.isEmpty) _publisher = fill.publisher;
      if (_series.isEmpty) _series = fill.series;
      if (_director.isEmpty) _director = fill.director;
      if (_score.isEmpty) {
        _score = fill.score;
        _scoreCount = fill.scoreCount;
      }
      if (_synopsis.isEmpty) _synopsis = fill.synopsis;
      if (_synopsisZh.isEmpty) _synopsisZh = fill.synopsisZh;
      if (_altTitleZh.isEmpty) _altTitleZh = fill.originTitleZh;
      if (_altTitle.isEmpty &&
          fill.originTitle.isNotEmpty &&
          fill.originTitle != _title) {
        _altTitle = fill.originTitle;
      }
      for (final tag in cleanActressDetailTags(fill.tags)) {
        if (!_tags.contains(tag) && _tags.length < 20) _tags.add(tag);
      }
      if (_cast.isEmpty && fill.cast.isNotEmpty) {
        _cast = [
          for (final person in fill.cast)
            (name: person.name, avatar: person.avatar),
        ];
      }
      for (final still in [
        ...fill.stills,
        ...fill.onewkStills,
        ...fill.ltxlibStills,
        ...fill.javbusStills,
        ...fill.javlibraryStills,
      ]) {
        if (!_stills.contains(still) && _stills.length < 24) {
          _stills.add(still);
        }
      }
      if (_magnets.isEmpty && fill.magnets.isNotEmpty) {
        _magnets = [
          for (final url in fill.magnets) JavdbMagnet(name: '', url: url),
        ];
      }
    });
    _recordTags();
  }

  /// 外文简介/译名自动翻译中文（2026-12-12 用户令）：
  /// 译文随信息卡落盘，下次打开直接中文；失败回原文。
  Future<void> _translateForeignTexts() async {
    if (_synopsisZh.isEmpty && needsZhTranslation(_synopsis)) {
      final zh = await translateTextToZh(_synopsis);
      if (mounted && zh.isNotEmpty) setState(() => _synopsisZh = zh);
    }
    if (_altTitleZh.isEmpty && needsZhTranslation(_altTitle)) {
      final zh = await translateTextToZh(_altTitle);
      if (mounted && zh.isNotEmpty) setState(() => _altTitleZh = zh);
    }
  }

  /// 补全落定后把当前信息卡资料落盘覆盖层（带来源与
  /// 时间，合并只填空位不洗旧资料），下次打开秒显。
  Future<void> _persistOverlayFill() async {
    if (_code.isEmpty) return;
    await writeFilmFillOverlay(
      FilmDetailFill(
        code: _code,
        cover: _poster,
        synopsis: _synopsis,
        cast: [
          for (final person in _cast)
            FilmFillCast(name: person.name, avatar: person.avatar),
        ],
        director: _director,
        maker: _maker,
        publisher: _publisher,
        series: _series,
        releaseDate: _date,
        durationText: _duration,
        score: _score,
        scoreCount: _scoreCount,
        originTitle: _altTitle,
        tags: _tags,
        stills: _stills.take(24).toList(growable: false),
        synopsisZh: _synopsisZh,
        originTitleZh: _altTitleZh,
        magnets: [
          for (final magnet in _magnets)
            if (magnet.url.isNotEmpty) magnet.url,
          ..._dbMagnets,
        ],
      ),
      source: 'actress_detail',
    );
  }

  Future<void> _loadJavdbSupplement() async {
    if (_code.isEmpty) return;
    final result = await actressJavdbSupplement(code: _code, client: _javdb);
    if (!mounted || result == null) return;
    final movie = result.movie;
    final extra = result.extra;
    setState(() {
      // 评分只认接口真数据：有才显示（含缎带），没给保持空。
      if (_score.isEmpty) {
        _score = extra.score.isNotEmpty ? extra.score : movie.score;
        _scoreCount = extra.scoreCount;
      }
      if (_poster.isEmpty) {
        if (extra.poster.isNotEmpty) {
          _poster = extra.poster;
        } else if (movie.poster.isNotEmpty) {
          _poster = movie.poster;
        }
      }
      if (_date.isEmpty && movie.releaseDate.isNotEmpty) {
        _date = movie.releaseDate;
      }
      // 简介联网补全（2026-11-29 瘦身批）：本地库没简介
      //（瘦身库根本不存简介）时用 JavDB 详情补全的简介填
      // 空位——这正是瘦身定版「详情数据不落库、联网现取」
      // 的落点；本地已有的不覆盖，取不到保持空、页面按既
      // 有口径不显示简介区。
      if (_synopsis.isEmpty && extra.synopsis.isNotEmpty) {
        _synopsis = extra.synopsis;
      }
      // duration 字段单位是分钟（jar 路线实证），照原值显示。
      if (_duration.isEmpty && movie.durationMinutes > 0) {
        _duration = '${movie.durationMinutes} 分钟';
      }
      // 译名/原名：与当前标题不同才留，标题旁出「翻译」切换。
      if (_altTitle.isEmpty) {
        for (final candidate in [extra.originTitle, movie.title]) {
          if (candidate.isNotEmpty && candidate != _title) {
            _altTitle = candidate;
            break;
          }
        }
      }
      for (final (label, value) in extra.extraInfo) {
        if (label == '系列' && _series.isEmpty) _series = value;
        if (label == '制作商' && _maker.isEmpty) _maker = value;
        if (label == '发行商' && _publisher.isEmpty) _publisher = value;
        if (label == '导演' && _director.isEmpty) _director = value;
      }
      for (final tag in cleanActressDetailTags(extra.tags)) {
        if (!_tags.contains(tag) && _tags.length < 20) _tags.add(tag);
      }
      _recordTags();
      // 搜索信封自带的预览图也是剧照真数据（详情没给时兜底）。
      for (final still in [...extra.stills, ...movie.previewImages]) {
        if (!_stills.contains(still) && _stills.length < 24) {
          _stills.add(still);
        }
      }
      if (_magnets.isEmpty && result.magnets.isNotEmpty) {
        _magnets = result.magnets;
      }
      // JavDB 的相关推荐 / 演员其他作品只填空位：本地库已给
      // 的两排横卡优先，不覆盖。
      if (_mayLike.isEmpty && extra.relativeMovies.isNotEmpty) {
        _mayLike = [for (final row in extra.relativeMovies) _javdbRow(row)];
      }
      if (_alsoStarred.isEmpty && extra.actorMovies.isNotEmpty) {
        _alsoStarred = [for (final row in extra.actorMovies) _javdbRow(row)];
      }
      if (extra.actors.isNotEmpty) {
        final byName = {for (final actor in extra.actors) actor.name: actor};
        final known = {for (final person in _cast) person.name};
        _cast = [
          for (final person in _cast)
            (
              name: person.name,
              avatar: person.avatar.isNotEmpty
                  ? person.avatar
                  : (byName[person.name]?.avatarUrl ?? ''),
            ),
          for (final actor in extra.actors)
            if (!known.contains(actor.name))
              (name: actor.name, avatar: actor.avatarUrl),
        ];
      }
    });
    // 下载链接刚落地：自动离线一轮（内部有守卫，重复回调
    // 不重跑；失败不重试、不弹窗）。
    unawaited(_runAutoOffline());
    // 会员探针只跑一次：是 115 会员才在下载区贴「会员」标。
    _probeVipOnce();
  }

  /// JavBus 网页资料补位（2026-12-12 信息卡统一令）：
  /// JavDB 接口账号已封时元数据全空、信息卡只剩番号；
  /// JavDB 补充落定后核心字段（演员/制作商/发行日期）
  /// 仍有缺才按番号查 JavBus，只填空位。所有播放详情
  /// 界面同一套信息卡、同一补全口径，取不到整行隐藏。
  Future<void> _loadJavbusSupplement() async {
    if (_code.isEmpty) return;
    if (_cast.isNotEmpty &&
        _maker.isNotEmpty &&
        _publisher.isNotEmpty &&
        _director.isNotEmpty &&
        _date.isNotEmpty) {
      return;
    }
    try {
      final info = await javbusInfoForCode(
        onewkDefaultFetch,
        _code,
        cover: _poster,
      ).timeout(const Duration(seconds: 12));
      if (!mounted || info.isEmpty) return;
      setState(() {
        if (_poster.isEmpty) _poster = info.cover;
        if (_date.isEmpty) _date = info.releaseDate;
        if (_duration.isEmpty) _duration = info.durationText;
        if (_director.isEmpty) _director = info.director;
        if (_maker.isEmpty) _maker = info.maker;
        if (_publisher.isEmpty) _publisher = info.publisher;
        if (_series.isEmpty) _series = info.series;
        for (final tag in cleanActressDetailTags(info.genres)) {
          if (!_tags.contains(tag) && _tags.length < 20) _tags.add(tag);
        }
        if (_cast.isEmpty) {
          _cast = [for (final name in info.cast) (name: name, avatar: '')];
        }
        for (final still in info.stills) {
          if (!_stills.contains(still) && _stills.length < 24) {
            _stills.add(still);
          }
        }
      });
      _recordTags();
    } catch (_) {
      // JavBus 路失败留空，不挡详情页。
    }
  }

  /// 磁力网页补位（2026-11-30 演员库站点更新批，照火蚁
  /// 现行换法接在补位链尾）：本地库磁力（_dbMagnets）与
  /// JavDB 磁力（_magnets）都空时才按番号去 javpk → 1wk
  /// 现查（[WebMagnetSupplement]，名单/合并口径见
  /// actress_magnet_web_sources.dart），查到转成与 JavDB
  /// 磁力同形的条目填进 _magnets 走既有磁力区（点按复制/
  /// 点播/自动离线同一套）。只补空缺：任一已有磁力在场
  /// 就不查、不覆盖。来源标注（JavPK/1wk）随补位缓存留
  /// 痕（MagnetWebHit），本页磁力区没有来源标注位（JavDB
  /// 磁力同样不标来源），转换时不另拼进标题。
  Future<void> _loadWebMagnetSupplement() async {
    if (_code.isEmpty) return;
    if (_magnets.isNotEmpty || _dbMagnets.isNotEmpty) return;
    try {
      final hits = await WebMagnetSupplement.instance.resolveOnOpen(_code);
      if (!mounted || hits.isEmpty) return;
      // 等待期间本地/JavDB 磁力可能已到手：只补空缺。
      if (_magnets.isNotEmpty || _dbMagnets.isNotEmpty) return;
      setState(() {
        _magnets = [
          for (final hit in hits)
            JavdbMagnet(
              name: hit.link.name.isNotEmpty ? hit.link.name : _code,
              url: hit.link.url,
              sizeLabel: hit.link.sizeLabel,
              dateLabel: hit.link.date.length == 8
                  ? '${hit.link.date.substring(0, 4)}-'
                        '${hit.link.date.substring(4, 6)}-'
                        '${hit.link.date.substring(6, 8)}'
                  : '',
              hd: hit.link.tags.any(
                (tag) => tag.contains('高清') || tag.toUpperCase().contains('HD'),
              ),
              cnsub: hit.link.tags.any((tag) => tag.contains('字幕')),
            ),
        ];
      });
      // 与 JavDB 磁力落地同一套后续：自动离线一轮 + 会员探针。
      unawaited(_runAutoOffline());
      _probeVipOnce();
    } catch (_) {
      // 补位失败静默：磁力区保持空，不挡详情页。
    }
  }

  /// JavdbMovie → 横卡行（与本地库行同形：vodId 用番号，点
  /// 开走本地详情页按番号入口的既有行为）。
  Map<String, dynamic> _javdbRow(JavdbMovie movie) => {
    'vodId': movie.number,
    'title': movie.title,
    'pic': movie.poster,
  };

  /// 磁力条目长按 / 行尾复制按钮：复制磁力链接并提示。
  Future<void> _copyMagnet(int index) async {
    if (index < 0 || index >= _magnets.length) return;
    await Clipboard.setData(
        ClipboardData(text: sanitizeMagnetLink(_magnets[index].url)));
    // dn 方括号编码后再复制，粘到网盘不被解析器拒收。
    if (!mounted) return;
    _snack('已复制');
  }

  /// 正在提交离线的磁力条目下标（提交期间该条目转圈且点按
  /// 无效，其余条目点按也被 [_onMagnetTap] 的在飞守卫拦下，
  /// 防重复提交）。
  int? _magnetBusyIndex;

  /// 自动离线只在本次打开跑一轮的守卫（失败也不连环重试）。
  var _autoOfflineTried = false;

  /// 自动离线状态小字（下载区里一行，空 = 不显示）：已自
  /// 动离线/盘里已有/未登入跳过/失败原因。[_autoOfflineNoteGood]
  /// 区分成功类（绿字）与提示类（暗字）。
  var _autoOfflineNote = '';
  var _autoOfflineNoteGood = false;

  /// 已提交过离线的下载行下标（自动交的那条 + 手动点按成
  /// 功的行），行上打「已提交」标。
  final _submittedMagnetRows = <int>{};

  /// 生产磁力提交器：登录判据与引擎 pan115LoggedIn 同口径
  /// （凭证存储里 pan115 的 cookie 非空），提交走引擎的
  /// 115 离线客户端。测试经 widget.magnetOffline 注入假件。
  late final MagnetOfflineSubmitter _prodMagnetSubmitter =
      MagnetOfflineSubmitter(
        isLoggedIn: () async {
          final engine = await CloudDriveFactory.engine();
          return engine.pan115LoggedIn;
        },
        submit: (url) async {
          final engine = await CloudDriveFactory.engine();
          final client = engine.pan115OfflineClient();
          if (client == null) {
            throw CloudDriveException('未登录 115 网盘');
          }
          return client.submitOffline(url);
        },
      );

  /// 生产自动离线编排器：开关读 CloudDriveSettings（网盘
  /// 页 115 区的「详情页自动离线」，默认开）；登录判据与提
  /// 交走引擎；查重走离线任务列表（infohash/任务名番号）与
  /// 网盘按番号搜；指纹落 SharedPreferences。测试经
  /// widget.autoOffline 注入假件。
  late final ActressAutoOffline _prodAutoOffline = ActressAutoOffline(
    isEnabled: () async => (await CloudDriveSettings.load()).actressAutoOffline,
    isLoggedIn: () async {
      final engine = await CloudDriveFactory.engine();
      return engine.pan115LoggedIn;
    },
    wasSubmitted: SubmittedOfflineLinks.contains,
    markSubmitted: SubmittedOfflineLinks.add,
    taskExists: (code, infoHash) async {
      final engine = await CloudDriveFactory.engine();
      final client = engine.pan115OfflineClient();
      if (client == null) return false;
      final tasks = await client.listTasks();
      final key = pan115CodeKeyOf(code);
      for (final task in tasks) {
        if (infoHash.isNotEmpty && task.infoHash == infoHash) return true;
        if (key.isEmpty) continue;
        final extracted = pan115ExtractCode(task.name);
        if (extracted != null && pan115CodeKeyOf(extracted) == key) {
          return true;
        }
      }
      return false;
    },
    driveHasFile: (code) async {
      final engine = await CloudDriveFactory.engine();
      final files = await engine.searchPan115Files(code);
      return pan115FileForCode(files, code) != null;
    },
    submit: (url) async {
      final engine = await CloudDriveFactory.engine();
      final client = engine.pan115OfflineClient();
      if (client == null) {
        throw CloudDriveException('未登录 115 网盘');
      }
      return client.submitOffline(url);
    },
  );

  /// 下载链接落地后自动离线一轮（2026-11-27 改令）：守卫
  /// 保证一次打开最多跑一轮；结果只落下载区一行状态小字，
  /// 不弹窗、不挡播放。未登入也只是小字提示，不弹引导窗
  /// （引导窗只留给手动点按）。
  Future<void> _runAutoOffline() async {
    if (_autoOfflineTried || _magnets.isEmpty) return;
    _autoOfflineTried = true;
    final runner = widget.autoOffline ?? _prodAutoOffline;
    final result = await runner.run(
      code: _code,
      links: [for (final m in _magnets) (name: m.name, url: m.url)],
    );
    if (!mounted || result.message.isEmpty) return;
    setState(() {
      _autoOfflineNote = result.message;
      _autoOfflineNoteGood =
          result.outcome == AutoOfflineOutcome.submitted ||
          result.outcome == AutoOfflineOutcome.alreadySubmitted ||
          result.outcome == AutoOfflineOutcome.alreadyInTasks ||
          result.outcome == AutoOfflineOutcome.alreadyInDrive;
      if (result.outcome == AutoOfflineOutcome.submitted ||
          result.outcome == AutoOfflineOutcome.alreadySubmitted) {
        final index = _magnets.indexWhere((m) => m.url == result.chosenUrl);
        if (index >= 0) _submittedMagnetRows.add(index);
      }
    });
  }

  /// 生产网盘池找片器：登录判据/搜索/取链全走引擎既有链。
  /// 测试经 widget.drivePlayFinder 注入假件。
  late final DriveCodePlayFinder _prodDriveFinder = DriveCodePlayFinder(
    isLoggedIn: () async {
      final engine = await CloudDriveFactory.engine();
      return engine.pan115LoggedIn;
    },
    search: (keyword) async {
      final engine = await CloudDriveFactory.engine();
      return engine.searchPan115Files(keyword);
    },
    directLink: (file) async {
      final engine = await CloudDriveFactory.engine();
      return engine.pan115DirectLink(file);
    },
  );

  /// 网盘线解析：115 里按番号找到成品文件就取直链作候选，
  /// 找不到/未登入/超时由找片器回 null（弃池）。
  Future<ActressPlayTarget?> _resolveDriveLine() async {
    final finder = widget.drivePlayFinder ?? _prodDriveFinder;
    final hit = await finder.find(_code);
    if (hit == null) return null;
    return ActressPlayTarget(hit.url, hit.headers);
  }

  /// 磁力播放当前等待帧（null = 没在等）：等待态在海报区
  /// （未起播时）与下载区状态行（已起播时）两处实显。
  MagnetPlayProgress? _magnetPlayProgress;

  /// 磁力边下边播会话（2026-12-21 用户令数据库磁力也要能
  /// 播放）：引擎在本机起 HTTP 流边下边播，不必登 115；离
  /// 页/取消/换一条时停会话删媒体留 .torrent。
  MagnetP2pSession? _magnetP2pSession;
  Timer? _magnetP2pStatsTimer;

  /// 磁力播放代次：取消/新一轮都会推进，迟到的旧轮结果
  /// 不许覆写新状态。
  var _magnetPlayGen = 0;

  /// 115 会员标：探针确认是在期会员才 true、才贴标；读
  /// 不到/不是会员保持 false（不臆造）。
  var _pan115Vip = false;
  var _vipProbeStarted = false;

  /// 生产磁力播放等待器：找片走网盘池同款找片器，查重
  /// 闸与自动离线共用指纹表/任务查重，提交走离线客户
  /// 端。测试经 widget.magnetPlay 注入假件。
  late final MagnetPlayWaiter _prodMagnetPlayer = MagnetPlayWaiter(
    isLoggedIn: () async {
      final engine = await CloudDriveFactory.engine();
      return engine.pan115LoggedIn;
    },
    findInDrive: (code) =>
        (widget.drivePlayFinder ?? _prodDriveFinder).find(code),
    wasSubmitted: SubmittedOfflineLinks.contains,
    markSubmitted: SubmittedOfflineLinks.add,
    taskExists: _prodAutoOffline.taskExists,
    submit: (url) async {
      final engine = await CloudDriveFactory.engine();
      final client = engine.pan115OfflineClient();
      if (client == null) {
        throw CloudDriveException('未登录 115 网盘');
      }
      return client.submitOffline(url);
    },
    listTasks: () async {
      final engine = await CloudDriveFactory.engine();
      final client = engine.pan115OfflineClient();
      if (client == null) return const [];
      return client.listTasks();
    },
  );

  /// 生产会员探针：引擎读账号信息 → pan115IsVip 判定；
  /// 任何失败回 null（不贴标、不挡播放）。
  Future<bool?> _prodVipProbe() async {
    final engine = await CloudDriveFactory.engine();
    final info = await engine.pan115AccountInfo();
    if (info == null) return null;
    return pan115IsVip(info);
  }

  /// 会员探针只跑一次（下载链接落地时触发）：确认会员才
  /// 点亮网盘状态小字的「会员」字样。
  void _probeVipOnce() {
    if (_vipProbeStarted) return;
    _vipProbeStarted = true;
    unawaited(() async {
      bool? vip;
      try {
        vip = await (widget.pan115VipProbe ?? _prodVipProbe)();
      } catch (_) {
        vip = null;
      }
      if (!mounted || vip != true) return;
      setState(() => _pan115Vip = true);
    }());
  }

  /// 磁力播放入口：[specificUrl] 给定时播那一条磁力（行
  /// 尾播放钮）；不给走优选挑最优一条（区顶主入口）。等
  /// 待期间状态实显、可取消；就绪后验活再页内起播网盘
  /// 那一份（不跳页）。自动离线已交过的片，等待器先查
  /// 盘/认查重闸，不重复提交；自动离线开关关着也不影响
  /// 这个手动入口。
  Future<void> _startMagnetPlay({String? specificUrl}) async {
    if (_magnetPlayProgress != null || _magnets.isEmpty) return;
    final ranked = rankedMagnetPlayLinks([
      for (final m in _magnets) (name: m.name, url: m.url),
    ]);
    final urls = [
      ?specificUrl,
      for (final link in ranked)
        if (link.url != specificUrl) link.url,
    ];
    if (urls.isEmpty) {
      _snack('没有可用的磁力链接');
      return;
    }
    await _runMagnetPlayWaiter(urls);
  }

  /// 库内磁力三态合成：解析器带查盘确认（网盘里真有这部片
  /// 才升「网盘可播」）；合成失败保持无副标，不挡详情页。
  Future<void> _resolveDbMagnetState() async {
    if (_dbMagnets.isEmpty || _code.isEmpty) return;
    try {
      final resolver = widget.magnetStateResolver ?? MagnetDriveStateResolver();
      final state = await resolver.resolveForWork(
        code: _code,
        magnetUrls: _dbMagnets,
      );
      if (!mounted) return;
      setState(() => _dbMagnetState = state);
    } catch (_) {
      // 三态读不到就不贴副标，磁力行照常能点播。
    }
  }

  /// 复制一条磁力链接（行内复制钮与长按共用）。
  Future<void> _copyDbMagnet(String url) async {
    await Clipboard.setData(ClipboardData(text: sanitizeMagnetLink(url)));
    if (!mounted) return;
    _snack('磁力链接已复制');
  }

  /// 库内磁力行点播：与 JavDB 磁力同一条 MagnetPlayWaiter
  /// 链（查盘 → 查重闸 → 提交 → 轮询），未登入同走登录引导。
  Future<void> _startDbMagnetPlay(String url) async {
    if (_magnetPlayProgress != null) return;
    await _runMagnetPlayWaiter([
      url,
      for (final other in _dbMagnets)
        if (other != url) other,
    ]);
  }

  /// 磁力播放等待器一轮：等待帧实显、就绪验活起播、未登入
  /// 引导、失败给中文原因。JavDB 磁力与库内磁力共用。
  Future<void> _runMagnetPlayWaiter(List<String> urls) async {
    // 磁力边下边播第一路（2026-12-21 用户令）：引擎在就先
    // 本机 P2P 边下边播（数据库磁力/JavDB 磁力同路，不必
    // 登 115）；逐条试、状态行回报进度速率节点；全失败才
    // 回落 115 离线链。测试注入假等待器时不走引擎。
    if (widget.magnetPlay == null && MagnetP2pEngine.instance.available) {
      if (await _runMagnetP2p(urls)) return;
      if (!mounted) return;
    }
    final waiter = widget.magnetPlay ?? _prodMagnetPlayer;
    final gen = ++_magnetPlayGen;
    setState(() {
      _magnetPlayProgress = const MagnetPlayProgress(
        MagnetPlayPhase.looking,
        message: '正在准备磁力播放…',
      );
    });
    final result = await waiter.runCandidates(
      code: _code,
      urls: urls,
      onProgress: (progress) {
        if (!mounted || gen != _magnetPlayGen) return;
        if (progress.isWaiting) {
          setState(() => _magnetPlayProgress = progress);
        }
      },
    );
    if (!mounted || gen != _magnetPlayGen) return;
    setState(() => _magnetPlayProgress = null);
    switch (result.phase) {
      case MagnetPlayPhase.ready:
        // 网盘那一份已就绪：库内磁力副标同步升「网盘可播」。
        if (_dbMagnets.isNotEmpty) {
          setState(() => _dbMagnetState = MagnetDriveState.drivePlayable);
        }
        await _playMagnetDriveHit(result);
      case MagnetPlayPhase.notLoggedIn:
        await _showMagnetLoginDialog();
      case MagnetPlayPhase.failed:
      case MagnetPlayPhase.timedOut:
        _snack(result.message);
      default:
        break; // cancelled 等：静默回原样。
    }
  }

  /// 磁力边下边播一轮：逐条磁力起引擎会话，起成以「磁力
  /// 边下边播」线页内起播本机流并轮询状态行；全失败回
  /// false 让上层回落 115。取消（代次推进）即停会话。
  Future<bool> _runMagnetP2p(List<String> urls) async {
    final gen = ++_magnetPlayGen;
    setState(() {
      _magnetPlayProgress = const MagnetPlayProgress(
        MagnetPlayPhase.looking,
        message: '正在连接磁力边下边播…',
      );
    });
    for (final url in urls) {
      if (!url.trim().toLowerCase().startsWith('magnet:')) continue;
      final result = await MagnetP2pEngine.instance.start(url);
      if (!mounted || gen != _magnetPlayGen) {
        final session = result.session;
        if (session != null) {
          MagnetP2pEngine.instance.stop(session.handle);
        }
        return true;
      }
      final session = result.session;
      if (session == null) continue;
      _magnetP2pSession = session;
      setState(() => _magnetPlayProgress = null);
      var line = _lines.where((row) => row.id == 'magnet-p2p').firstOrNull;
      final target = ActressPlayTarget(session.url, const {});
      if (line == null) {
        line = _Line(id: 'magnet-p2p', label: '磁力边下边播', target: target);
        _lines.add(line);
      } else {
        line.target = target;
      }
      line.verified = true;
      await _startPlayback(line, target);
      if (!mounted) return true;
      _snack('磁力边下边播已开始，边下边看');
      _magnetP2pStatsTimer?.cancel();
      _magnetP2pStatsTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (!mounted || _magnetP2pSession?.handle != session.handle) return;
        final stats = MagnetP2pEngine.instance.stats(session.handle);
        if (stats == null) return;
        setState(() {
          _magnetPlayProgress = MagnetPlayProgress(
            MagnetPlayPhase.waiting,
            message: magnetP2pStatusText(stats),
            percent: stats.progress,
          );
        });
      });
      return true;
    }
    if (mounted && gen == _magnetPlayGen) {
      setState(() => _magnetPlayProgress = null);
    }
    return false;
  }

  /// 取消磁力播放等待：等待器置标收尾，页面立刻回原样，
  /// 播放键照常走三池竞速，不锁死。
  void _cancelMagnetPlay() {
    _magnetPlayGen++;
    (widget.magnetPlay ?? _prodMagnetPlayer).cancel();
    _magnetP2pStatsTimer?.cancel();
    final session = _magnetP2pSession;
    _magnetP2pSession = null;
    if (session != null) MagnetP2pEngine.instance.stop(session.handle);
    if (!mounted) return;
    setState(() => _magnetPlayProgress = null);
  }

  /// 磁力播放就绪：网盘直链先同尺验活，再以「115网盘」
  /// 线页内起播（与竞速赢家同一条 _startPlayback 路）。
  Future<void> _playMagnetDriveHit(MagnetPlayProgress result) async {
    final hit = result.hit;
    if (hit == null) return;
    final target = ActressPlayTarget(hit.url, hit.headers);
    if (!await _verify(target)) {
      if (!mounted) return;
      _snack('网盘文件已就绪，但取到的链接暂时播不了，请稍后再试');
      return;
    }
    if (!mounted) return;
    var line = _lines.where((row) => row.id == 'pan115-magnet').firstOrNull;
    if (line == null) {
      line = _Line(id: 'pan115-magnet', label: '115网盘', target: target);
      _lines.add(line);
    } else {
      line.target = target;
    }
    line.verified = true;
    await _startPlayback(line, target);
    if (!mounted) return;
    _snack(result.message);
  }

  /// 磁力条目点按分流（2026-11-27 用户新令，取代原「点按只
  /// 复制」）：115 已登录 → 提交离线并弹成败提示（不许静默）；
  /// 未登录 → 弹引导去登录。判定与文案在 MagnetOfflineSubmitter
  /// 里（可测），本方法只负责忙碌态与弹窗/提示出口。
  /// 自动离线（打开即交）落地后，点按只作手动兜底。
  Future<void> _onMagnetTap(int index) async {
    if (index < 0 || index >= _magnets.length) return;
    if (_magnetBusyIndex != null) return;
    final submitter = widget.magnetOffline ?? _prodMagnetSubmitter;
    setState(() => _magnetBusyIndex = index);
    MagnetTapResult result;
    try {
      result = await submitter.tap(_magnets[index].url);
    } finally {
      if (mounted) setState(() => _magnetBusyIndex = null);
    }
    if (!mounted) return;
    switch (result.outcome) {
      case MagnetTapOutcome.submitted:
        setState(() => _submittedMagnetRows.add(index));
        _snack(result.message);
      case MagnetTapOutcome.failed:
        _snack(result.message);
      case MagnetTapOutcome.notLoggedIn:
        await _showMagnetLoginDialog();
      case MagnetTapOutcome.busy:
        break; // 已有提交在飞，本次点按忽略。
    }
  }

  /// 未登录 115 时的磁力点按引导弹窗：「去登录」跳登入中心
  /// （网盘区就在那页里）。
  Future<void> _showMagnetLoginDialog() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('未登录 115 网盘'),
        content: const Text('提交离线下载需要先登录 115 网盘，登录后点按磁力就能直接提交到 115 离线下载。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('去登录'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const HongguoLoginPage()));
  }

  /// 删除本部过期播放链接（2027-01-01 用户令）：时效行
  /// 点按入口，只删已过期线路（无时效/未过期/无标记全
  /// 保留），先确认再删，删完本地重算时效行并把过期线
  /// 从线路池摘掉，不整页重拉、不打断正在播的画面。
  Future<void> _deleteExpiredPlayUrls() async {
    final expiry = _playExpiry;
    if (_expiryPurgeBusy || expiry == null || expiry.expiredCount <= 0) {
      return;
    }
    final vodId = (_resolvedLocalVodId ?? widget.localVodId ?? _code).trim();
    if (vodId.isEmpty) return;
    // 确认数以库里实扫为准（详情线路有条数上限，汇总数
    // 可能少于库里真过期数）；注入假件时用汇总数。
    var deleteCount = expiry.expiredCount;
    if (widget.expiredPlayUrlPurge == null) {
      setState(() => _expiryPurgeBusy = true);
      try {
        deleteCount = (await _defaultExpiredPurger.scan(vodId: vodId)).lines;
      } catch (error) {
        if (!mounted) return;
        _snack('删除失败：${actressErrorText(error, fallback: '库读不到')}');
        return;
      } finally {
        if (mounted) setState(() => _expiryPurgeBusy = false);
      }
      if (!mounted) return;
      if (deleteCount <= 0) {
        _snack('没有可删的过期链接');
        return;
      }
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('删除过期播放链接'),
        content: Text(
          '将删除本部 $deleteCount 条已过期的本地播放链接，'
          '无时效和未过期的线路保留。删掉的链接不能恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('work-detail-expiry-purge-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('删除', style: TextStyle(color: Neon.pink)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _expiryPurgeBusy = true);
    try {
      final deleted = await _expiredPurge(vodId: vodId);
      if (!mounted) return;
      final expiredIndexes = expiredPlayLineIndexes(_localPlayLines).toSet();
      final expiredUrls = {
        for (final index in expiredIndexes) _localPlayLines[index].url,
      };
      setState(() {
        _localPlayLines = [
          for (var i = 0; i < _localPlayLines.length; i++)
            if (!expiredIndexes.contains(i)) _localPlayLines[i],
        ];
        _playExpiry = summarizePlayExpiry([
          for (final line in _localPlayLines)
            playUrlExpiryOf(
              url: line.url,
              source: line.source,
              metaExpiresAt: line.metaExpiresAt,
            ),
        ]);
        _lines.removeWhere(
          (line) =>
              line.id.startsWith('local-') &&
              expiredUrls.contains(line.target?.url),
        );
      });
      _snack(deleted > 0 ? '已删除 $deleted 条过期播放链接' : '没有可删的过期链接');
    } catch (error) {
      if (!mounted) return;
      _snack('删除失败：${actressErrorText(error, fallback: '库写不进去')}');
    } finally {
      if (mounted) setState(() => _expiryPurgeBusy = false);
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// 剧照截帧兜底（JavDB 没给剧照时）：先读缓存，命中直接
  /// 回填；没命中才从现行在线解析（本地线路 / 123AV / PH
  /// 按番号解析 → 验活）拿一条能播的流，无头截多帧、落缓
  /// 存再回填。全程异步、不挡开页；任何一步失败就让剧照区
  /// 保持不出，不弹窗、不拿封面冒充。截到的帧以 file: 引用
  /// 进 _stills（渲染处按前缀分流，见 actressStillImage）。
  Future<void> _captureStillsFallback() async {
    if (!mounted || _code.isEmpty || _stills.isNotEmpty) return;
    final cache = widget.stillCache ?? ActressStillCache();
    ActressPlayTarget? target;
    var sourceId = '';
    // 缓存按来源分键：逐线先查缓存，任一命中即回填。
    for (final line in _lines) {
      final cached = await cache.read(_code, line.id);
      if (!mounted) return;
      if (cached.isNotEmpty) {
        setState(() {
          for (final path in cached.take(6)) {
            final ref = 'file:$path';
            if (!_stills.contains(ref)) _stills.add(ref);
          }
        });
        return;
      }
    }
    for (final line in _lines) {
      try {
        final found = await line.resolve().timeout(const Duration(seconds: 35));
        if (found == null) continue;
        if (!await _verify(found)) continue;
        target = found;
        sourceId = line.id;
        break;
      } catch (_) {
        // 单线失败继续下一条。
      }
    }
    if (!mounted || target == null) return;
    // 截帧另起一台 mpv 同流播放：正式播放中不叠第二台解码器，
    // 全局只许一路截帧（2026-12-22 国产点开退出叠加项）。
    // 等正式播放停下最多 20 秒，等不到跳过截帧留空剧照区。
    for (
      var i = 0;
      i < 40 &&
          mounted &&
          (PreviewPlayerBudget.instance.formalActive.value > 0 ||
              _stillCaptureBusy);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (!mounted ||
        PreviewPlayerBudget.instance.formalActive.value > 0 ||
        _stillCaptureBusy) {
      return;
    }
    _stillCaptureBusy = true;
    final captureTarget = target;
    final capturer = widget.stillCapturer ?? const MediaKitStillCapturer();
    final frames = await () async {
      try {
        return await capturer
            .captureFrames(
              url: captureTarget.url,
              headers: captureTarget.headers,
              count: 5,
            )
            .timeout(const Duration(seconds: 90), onTimeout: () => const []);
      } finally {
        _stillCaptureBusy = false;
      }
    }();
    if (!mounted || frames.isEmpty) return;
    final paths = await cache.write(_code, sourceId, frames);
    if (!mounted) return;
    setState(() {
      if (paths.isNotEmpty) {
        for (final path in paths.take(6)) {
          final ref = 'file:$path';
          if (!_stills.contains(ref)) _stills.add(ref);
        }
      } else {
        // 落盘失败：帧只在内存里没法引用，宁可不出也不假装。
      }
    });
  }

  Future<void> _loadAlsoStarred() async {
    if (_cast.isEmpty || _alsoStarred.isNotEmpty) return;
    try {
      final result = await widget.fallback
          .handle({'op': 'works', 'actress': _cast.first.name, 'page': 1})
          .timeout(const Duration(seconds: 20));
      if (!mounted || result['ok'] != true) return;
      setState(() {
        _alsoStarred = [
          for (final row in (result['items'] as List? ?? const []))
            if (row is Map &&
                (row['vodId'] ?? '').toString().toLowerCase() !=
                    _code.toLowerCase())
              Map<String, dynamic>.from(row),
        ].take(10).toList();
      });
    } catch (_) {
      // 查不到就整区不显示，不编数据。
    }
  }

  /// 线路内部失败原因：只留中文人话，异常原文一律吞掉映射
  /// （2026-11-27 错误文案中文化令）。线路不上屏后这只是内
  /// 部记录口径，仍不许把英文异常原文带出去。
  String _lineErrorText(Object error) =>
      actressErrorText(error, fallback: '取地址失败');

  // ================= 起播（页内） =================

  Future<bool> _verify(ActressPlayTarget target) async {
    // 页面线路（91三级/黄果/591AV）验活认换链成功，不探页面 HTML。
    if (isPageLineUrl(target.url)) {
      return await resolvePageLinePlayUrl(target.url) != null;
    }
    try {
      final uri = Uri.tryParse(target.url);
      if (uri == null || uri.host.isEmpty) return false;
      final probe = widget.probeFetch ?? probeStreamHead;
      final response = await probe(
        target.url,
        target.headers,
        const Duration(seconds: 5),
      );
      return feedProbePlayable(uri, response);
    } catch (_) {
      return false;
    }
  }

  /// 海报播放键：全部线路竞速——本地线路直接验活，在线线
  /// 路边搜边验，谁先验活谁先播；主竞速总闸 [raceGate]
  /// （40 秒）。MJV 现拉后补线不进主竞速：主线先出结果
  /// 先播，后补线随后验活完只入换线池（播中报错时经
  /// _onInlinePlaybackError 自动换上）；主线全灭时不在
  /// 总闸处提前定死「暂无可播线路」，再给后补线
  /// [lateLineWindow] 的窗口等它接上，窗口耗尽才定。
  /// 进页自动起播（裁决 #13，2026-11-30 用户令「所有视频
  /// 进入详情页自动播放」在演员库作品详情页的落点）：三入
  /// 口线路装配完各调一次（备忘挡重入），走既有 [_playBest]
  /// 分层竞速——数据库线路优先、缓存其次、在线竞速第一条
  /// 验活的开播，断点续播在 _startPlayback 内照旧；全灭停
  /// 在本页、海报区出中文「暂无可播线路」（_playBest 既有
  /// 收尾）。海报播放键保留：全灭后点它重试。自动播只走
  /// 本页播放门面（_playBest → _startPlayback），不另起旁
  /// 路；JavDB 区探到的跨站线经 onProbeFound 进同一线路
  /// 池，区内自动播的「未开页签」门在本页已摘（见
  /// JavdbDetailSections 的 autoPlayNeedsTabOpen 传参）。
  var _autoPlayKicked = false;
  var _localFallbackTried = false;

  void _kickAutoPlay() {
    if (_autoPlayKicked) return;
    _autoPlayKicked = true;
    unawaited(_playBest());
  }

  /// 本地直链线：库内 play_url 直达地址。首选且免验活——
  /// 探活判定（HEAD/清单头）会误杀带防盗链的库内 m3u8，
  /// 误杀后在线备选抢首选、被盾拦死（292MY-997：库内有
  /// hsck 直链却走了 AV01 在线查找）。直链真播不了时播放
  /// 器报错、既有自动换线落到在线备选，不卡死。
  bool _isLocalDirectLine(_Line line, ActressPlayTarget target) =>
      line.id.startsWith('local-') &&
      (isDirectPlayUrl(target.url) || isPageLineUrl(target.url));

  /// 库内 playUrls 行取地址：本地库回字符串，远程分片旧形
  /// 回 {url, from} 映射——两种都认（2026-12-17 本地数据
  /// 库不能播放定根：远程形被当字符串判直链全过滤，本地
  /// 线一条进不了竞速）。远程端已对齐字符串形，这里留双
  /// 认挡存量缓存/旧分片。
  static String _playUrlText(Object? row) {
    if (row is Map) {
      return (row['url'] ?? row['play_url'] ?? row['playUrl'] ?? '')
          .toString()
          .trim();
    }
    return (row ?? '').toString().trim();
  }

  /// 读保存的播放线路：书架带入优先，其次历史条目字段，
  /// 老历史只有集 id（线路池 id）也认。读不到当没保存。
  Future<void> _loadSavedRoute() async {
    if (_savedRouteLoaded) return;
    _savedRouteLoaded = true;
    _savedRoute = widget.savedRoute;
    if (_savedRoute == null || _savedRoute!.isEmpty) {
      try {
        final saved = await PlayerHistory(
          LibraryStore.instance,
        ).load(_historyBookId);
        _savedRoute =
            PlayRouteRecord.fromFields(saved) ??
            (() {
              final routeId = playRouteIdOfEpisodeItemId(
                saved?['episodeId']?.toString() ?? '',
              );
              return routeId.isEmpty
                  ? null
                  : PlayRouteRecord.of(routeId: routeId);
            })();
      } catch (_) {
        // 历史读不到不挡起播：按无保存线路竞速。
      }
    }
    _insertSavedUrlLine();
  }

  /// 保存的实际链接入池为最高层线路（2026-12-16 用户令：
  /// 书架打开直接播保存链接，不重新搜索）：演员库保存的
  /// 是本地数据库播放链接、站点保存的是那个站点链接，
  /// 打开就播这一条；播不了播放器报错再经既有自动换线
  /// 落到其余线路（那时才搜）。免验活：探活会误杀带防
  /// 盗链的直链，这条链接上次真播过。
  void _insertSavedUrlLine() {
    final saved = _savedRoute;
    if (saved == null || !saved.hasSavedUrl || !mounted) return;
    final id = 'saved:${saved.routeId}';
    if (_lines.any((line) => line.id == id)) return;
    setState(() {
      _lines.insert(
        0,
        _Line(
          id: id,
          label: saved.label.isNotEmpty ? saved.label : saved.origin.label,
          target: ActressPlayTarget(saved.url, saved.headers),
        ),
      );
    });
  }

  Future<void> _playBest() async {
    if (_playBusy || _playingUrl != null) return;
    if (_lines.isEmpty && _lateLines.isEmpty) {
      setState(() => _playError = '暂无可播线路');
      return;
    }
    // 手动重试（全灭后点海报播放键）：上一轮失败/探空的
    // 线清掉期约重搜——失败可重试是口径（2026-11-30 自
    // 查 #3）；探空也不能永久判死：py 桥把取数失败吞成
    // 空回、Dart 源被盾拦也回空表，用户明确点重试时必须
    // 真重搜（含后补线）。自动首播时 _playError 为空、不
    // 触发本段，自动换线仍跳过探空线不空转。
    if (_playError != null) {
      var resetAny = false;
      for (final line in [..._lines, ..._lateLines]) {
        if ((line.status == _LineStatus.failed ||
                line.status == _LineStatus.empty) &&
            line.resolver != null &&
            line.target == null) {
          line.resolveFuture = null;
          line.status = _LineStatus.searching;
          line.note = '';
          resetAny = true;
          unawaited(_runLineSearch(line));
        }
      }
      if (resetAny) {
        // 等重搜落定再竞速（单线搜索自带超时，不会久等）。
        await Future.wait([
          for (final line in [..._lines, ..._lateLines])
            if (line.status == _LineStatus.searching)
              // 单线重搜失败只让该线落 failed（_runLineSearch 已记），
              // 这里等落定不许把异常抛成未处理异步错误。
              line.resolve().then((_) => null, onError: (_) => null),
        ]).timeout(widget.raceGate, onTimeout: () => const []);
      }
    }
    // 保存线路与缓存线先落定再竞速（都带短超时，读不到不
    // 挡起播）：保存的在线线路以缓存线形态入池时不被漏掉。
    await _loadSavedRoute().timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
    final cachedLines = _cachedLinesFuture;
    if (cachedLines != null) {
      await cachedLines.timeout(const Duration(seconds: 3), onTimeout: () {});
    }
    if (!mounted) return;
    setState(() {
      _playBusy = true;
      _playError = null;
    });
    // 优先级分层（2026-12-13 线路保存 + AV01 定根同批钉死）：
    // ① 本地直链（local-*，库内 play_url）恒首选、免验活，
    // 在线线路（AV01 等）只作备选不抢首选；② 保存的线路
    // （书架/历史原来源原线路，本地就本地、网盘就网盘、在
    // 线就在线）；③ 缓存线路；④ 其余搜线。低层先验活只能
    // 候选暂存，高层全部落定才轮得到它；高层有可用者立即
    // 胜出。总闸到点时已有候选就用候选。
    final savedRoute = _savedRoute;
    int tierOf(_Line line) {
      // 本地优先（2026-12-17 用户令本地播放线路优先、在线被墙
      // 不报错）：本地直链恒最高层，保存的在线链接次之——此前
      // 保存线 -1 压过本地，在线被机器人验证拦就报错给用户看。
      if (line.id.startsWith('local-')) return 0;
      if (line.id.startsWith('saved:')) return 1;
      if (savedRoute != null &&
          normalizePlayRouteId(line.id) == savedRoute.routeId) {
        return 2;
      }
      if (line.id.startsWith(_cacheLinePrefix)) return 3;
      return 4;
    }

    // 本地/保存优先门（本地优先漏网定根）：此前竞速对池
    // 里每条线无条件调 resolve()，本地直链明明开页即在，
    // 在线线照样全部被搜一遍（后台搜抑制形同虚设），在
    // 线/番号入口本地反查未落定时在线也抢先开搜。先只解
    // 最高优先层（本地层，有本地就不看保存层；无本地才
    // 看保存链接层）：有可用者直接起播，在线 resolver 一
    // 次都不碰、只留播死换线；优先层落定无果（或久等超
    // 12 秒）才放行在线后台搜并进全池竞速。
    final preferred = [
      for (final line in _lines)
        if (tierOf(line) == 0) line,
    ];
    if (preferred.isEmpty) {
      preferred.addAll([
        for (final line in _lines)
          if (tierOf(line) == 1) line,
      ]);
    }
    if (preferred.isNotEmpty) {
      final cap = widget.raceGate < const Duration(seconds: 12)
          ? widget.raceGate
          : const Duration(seconds: 12);
      final settled = await Future.wait([
        for (final line in preferred)
          () async {
            try {
              final target = await line.resolve();
              if (target == null) return null;
              if (line.id.startsWith('saved:') ||
                  _isLocalDirectLine(line, target) ||
                  await _verify(target)) {
                line.verified = true;
                return (line, target);
              }
              return null;
            } catch (_) {
              return null;
            }
          }(),
      ]).timeout(cap, onTimeout: () => const []);
      if (!mounted) return;
      final winner = settled
          .whereType<(_Line, ActressPlayTarget)>()
          .firstOrNull;
      if (winner != null) {
        setState(() => _playBusy = false);
        _maybeBackfillPlayUrl(winner.$1, winner.$2);
        await _startPlayback(winner.$1, winner.$2);
        unawaited(_adoptLateLines());
        return;
      }
      _kickOnlineSearches();
    }

    final remaining = <int, int>{};
    for (final line in _lines) {
      remaining[tierOf(line)] = (remaining[tierOf(line)] ?? 0) + 1;
    }
    final completer = Completer<(_Line, ActressPlayTarget)?>();
    (_Line, ActressPlayTarget)? held;
    // 高层线路久等不落定（在线搜索超时 35 秒级）时不把已
    // 验活的候选无限压住：候选暂存满 12 秒就先播它，高层
    // 迟到只入换线池。本地直链开页即在、瞬间胜出，不受此
    // 限影响（AV01 口径的本地首选不打折）。
    Timer? heldDeadline;
    void armHeldDeadline() {
      if (heldDeadline != null || completer.isCompleted) return;
      final wait = widget.raceGate < const Duration(seconds: 12)
          ? widget.raceGate
          : const Duration(seconds: 12);
      heldDeadline = Timer(wait, () {
        if (!completer.isCompleted && held != null) {
          completer.complete(held);
        }
      });
    }

    void maybeComplete() {
      if (completer.isCompleted) {
        heldDeadline?.cancel();
        return;
      }
      final candidate = held;
      if (candidate != null) {
        final heldTier = tierOf(candidate.$1);
        var higherSettled = true;
        for (var t = 0; t < heldTier; t++) {
          if ((remaining[t] ?? 0) > 0) {
            higherSettled = false;
            break;
          }
        }
        if (higherSettled) {
          heldDeadline?.cancel();
          completer.complete(candidate);
          return;
        }
        armHeldDeadline();
      }
      if (remaining.values.every((count) => count == 0)) {
        heldDeadline?.cancel();
        completer.complete(held);
      }
    }

    if (_lines.isEmpty) completer.complete(null);
    for (final line in _lines) {
      unawaited(() async {
        try {
          final target = await line.resolve();
          // 竞速现解的线也要落状态：此前只靠后台搜包装写
          // 状态，被本地优先抑制后台搜的在线线在竞速里失
          // 败后状态恒 searching，手动重试按 failed 清期
          // 约永远清不到它（与 resolveFuture 永久拒绝叠加
          // 成整页判死）。
          if (line.status == _LineStatus.searching) {
            line.status = target != null
                ? _LineStatus.ready
                : _LineStatus.empty;
          }
          if (target != null &&
              (line.id.startsWith('saved:') ||
                  _isLocalDirectLine(line, target) ||
                  await _verify(target))) {
            line.verified = true;
            if (held == null || tierOf(line) < tierOf(held!.$1)) {
              held = (line, target);
            }
          }
        } catch (error) {
          if (line.status == _LineStatus.searching) {
            line.status = _LineStatus.failed;
            line.note = _lineErrorText(error);
          }
          // 单线失败不拖垮竞速，其余线继续。
        } finally {
          remaining[tierOf(line)] = (remaining[tierOf(line)] ?? 1) - 1;
          maybeComplete();
          // 每条线落定都可能改自动预约的最优人选。
          _refreshAutoReservation();
        }
      }());
    }
    final winner = await completer.future.timeout(
      widget.raceGate,
      onTimeout: () => held,
    );
    heldDeadline?.cancel();
    if (!mounted) return;
    if (winner != null) {
      setState(() => _playBusy = false);
      _maybeBackfillPlayUrl(winner.$1, winner.$2);
      await _startPlayback(winner.$1, winner.$2);
      // 主线已播：后补线继续在后台拉，验活后入换线池。
      unawaited(_adoptLateLines());
      return;
    }
    // 主竞速全灭：后补线还在拉就等它，不提前定死。
    final lateWinner = await _waitLateWinner();
    if (!mounted) return;
    setState(() => _playBusy = false);
    if (lateWinner == null) {
      // 两态分开（2026-11-30 自查 #3）：有线是「查找失败」
      // （网络/站点异常）时如实报失败原因，不许冒充「暂无
      // 可播线路」；全部线都探空（确实没有）才报暂无。
      // 海报播放键即重试入口（失败线会重搜，见 _playBest
      // 开头）。
      // 在线被墙不报错（2026-12-17 用户令）：失败原因只认本地/
      // 保存线，在线站人机校验之类不许上屏吓用户。
      final failed = _lines
          .where(
            (line) =>
                line.status == _LineStatus.failed &&
                (line.id.startsWith('local-') || line.id.startsWith('saved:')),
          )
          .toList();
      setState(() {
        _playError = failed.isNotEmpty
            ? '线路查找失败：${failed.first.note}，点播放键重试'
            : '暂无可播线路，点播放键重试';
      });
      return;
    }
    _maybeBackfillPlayUrl(lateWinner.$1, lateWinner.$2);
    await _startPlayback(lateWinner.$1, lateWinner.$2);
  }

  /// 等后补线（MJV 现拉）在 [lateLineWindow] 内出结果并
  /// 验活：首个验活的返回；全灭/超时返回 null。resolve
  /// 期约与开页后台搜索共用同一份，不重复取。
  Future<(_Line, ActressPlayTarget)?> _waitLateWinner() async {
    if (_lateLines.isEmpty) return null;
    final completer = Completer<(_Line, ActressPlayTarget)?>();
    var remaining = _lateLines.length;
    for (final line in _lateLines) {
      unawaited(() async {
        try {
          final target = await line.resolve();
          if (target != null && await _verify(target)) {
            line.verified = true;
            if (!completer.isCompleted) completer.complete((line, target));
          }
        } catch (_) {
          // 后补线单线失败不拖垮其余后补线。
        } finally {
          remaining--;
          if (remaining == 0 && !completer.isCompleted) {
            completer.complete(null);
          }
        }
      }());
    }
    return completer.future.timeout(
      widget.lateLineWindow,
      onTimeout: () => null,
    );
  }

  /// 后补线事后入池：主线已起播后，后补线拉到并验活就
  /// 追加进 _lines（target 已缓存），播中报错时既有自动
  /// 换线机件会把它换上；拉不到/验不活就静默丢弃。
  Future<void> _adoptLateLines() async {
    // 本地/保存线正在播时不后台现拉后补线（本地优先）：
    // 真播死时换线路径会把后补线现解现试，不必提前白拉。
    final playingId = _playingLineId ?? '';
    if (playingId.startsWith('local-') || playingId.startsWith('saved:')) {
      return;
    }
    for (final line in _lateLines) {
      try {
        final target = await line.resolve();
        if (!mounted || target == null) continue;
        if (!await _verify(target)) continue;
        line.verified = true;
        // 后补线验活入池同样是补到的线：无库内链接时写回
        // 保存，不等它真被换上播（主线播着时它可能一直
        // 只作备选，但链接已验活、值得落库）。
        _maybeBackfillPlayUrl(line, target);
        if (!mounted) return;
        setState(() {
          if (!_lines.any((row) => row.id == line.id)) _lines.add(line);
        });
        _refreshAutoReservation();
      } catch (_) {
        // 后补线入池失败静默：主线照常播。
      }
    }
  }

  /// 起播地址加工（内嵌与全屏换线同口径）：原线路
  /// Referer/Cookie/UA 头经本地代理带上，点播能播的链演员
  /// 库同口径播，不裸链直连触发机器人拦截（2026-12-20 用户
  /// 令）。去广告清洗、surrit 盾 CDN 中继同在此收口。
  Future<String> _prepPlayUrl(String rawUrl, Map<String, String> headers) {
    final prep =
        widget.playUrlPrep ??
        (String url, Map<String, String> headers) async {
          // 有时效页面线路存详情页/选集页地址，起播前现换
          // 签名链，带 UA+Referer 经本地代理播放。
          if (isPageLineUrl(url)) {
            final resolved = await resolvePageLinePlayUrl(url);
            if (resolved != null) {
              return LocalMediaProxy.instance.register(
                targetUrl: resolved,
                headers: pageLineHeaders(url),
              );
            }
          }
          if (isMissavShieldCdnUrl(url)) {
            return LocalMediaProxy.instance.register(
              targetUrl: url,
              headers: missavShieldHeaders(headers),
            );
          }
          if (isGetAvCdnUrl(url)) {
            return LocalMediaProxy.instance.register(
              targetUrl: url,
              headers: getAvCdnHeaders(),
            );
          }
          final cleaned = await FixAdService.instance.applyToUrl(
            url,
            headers,
            prewarmFirst: true,
          );
          if (cleaned != url) return cleaned;
          if (headers.isEmpty) return url;
          return LocalMediaProxy.instance.register(
            targetUrl: url,
            headers: headers,
          );
        };
    return prep(rawUrl, headers);
  }

  Future<void> _startPlayback(
    _Line line,
    ActressPlayTarget target, {
    bool autoLineSwitch = false,
    Duration? resumeOverride,
  }) async {
    final url = await _prepPlayUrl(target.url, target.headers);
    if (!mounted) return;
    // 记忆播放：起播前读本作品的历史条目，按统一判定算续播
    // 位置（看完/开头几秒不续）。此前这里恒清零，内嵌面永远
    // 从头播——全屏存下的进度也接不上。
    Duration? resume = resumeOverride;
    if (resume == null) {
      try {
        final saved = await PlayerHistory(
          LibraryStore.instance,
        ).load(_historyBookId);
        resume = PlaybackResume.resumePositionFromEntry(saved);
      } catch (_) {
        // 历史读不到不挡起播：从头播。
      }
    }
    if (!mounted) return;
    // 自动换线不清空已试账：清了会切回刚判死的线来回弹
    // （2026-12-20 线路失效自动切换定根）。手动起播才重计。
    if (!autoLineSwitch) _autoTried.clear();
    _autoTried.add(line.id);
    _playingTarget = target;
    setState(() {
      _playingLineId = line.id;
      _playingUrl = url;
      _resumePosition = resume;
      _playError = null;
      for (final row in _lines) {
        row.nowPlaying = row.id == line.id;
      }
    });
    // 起播落定：为新一条正在播的线重挑自动预约（排除它自己）。
    _refreshAutoReservation();
  }

  /// 无播放链接自动补链保存（2026-12-21 用户令：新增女
  /// 优番号无播放链接，详情自动补播放链接写入保存、下次
  /// 能看）：库内没有可播直达线时，在线搜到并验活（或真
  /// 出画）的直链写回女优库 video_play_urls 标真实来源，
  /// 下次打开走库内本地线直接播、作品在列表与计数里也
  /// 不再按无链接隐藏；同时记线路缓存备选带请求头，整
  /// 包更新顶替库文件后仍先播缓存线再重新写回。已有库
  /// 内线、本地线本身、网盘会话链都不写；写回器另有
  /// 「库里已有 http 行拒写」的权威门，本页判定只是省
  /// 一次开库。全部后台跑，不挡起播。
  void _maybeBackfillPlayUrl(_Line line, ActressPlayTarget target) {
    if (_backfillDone || _hasPlayableDbLine) return;
    final url = target.url.trim();
    if (!isDirectPlayUrl(url)) return;
    final sourceId = line.id.startsWith(_cacheLinePrefix)
        ? line.id.substring(_cacheLinePrefix.length)
        : line.id;
    final eligible = _isSearchLineId(sourceId) || line.id.startsWith('saved:');
    if (!eligible) return;
    if (!_backfillTriedUrls.add(url)) return;
    // 带请求头的形态进线路缓存备选（不冒充播放成功）：
    // 库里只存裸直链，Referer/Cookie 靠缓存带回。
    if (_isSearchLineId(sourceId) && _code.isNotEmpty) {
      unawaited(
        _lineCache.recordPrepared(
          _code,
          CachedActressLine(
            sourceId: sourceId,
            sourceLabel: line.label,
            url: url,
            headers: target.headers,
            savedAtMs: 0,
            lastSuccessAtMs: 0,
          ),
        ),
      );
    }
    unawaited(() async {
      final wrote = await _playUrlBackfill(
        vodId: widget.localVodId ?? _resolvedLocalVodId ?? _code,
        code: _code,
        url: url,
        sourceLabel: line.label,
      );
      if (wrote) _backfillDone = true;
    }());
  }

  /// 真出画回调（内嵌播放器 playing＋进度>0 才报）：搜线
  /// 线路（含缓存线本身）此刻才落缓存——只是搜到/验活/递
  /// 给播放器都不算数（与火蚁保存时机同口径）。数据库线
  /// 路、网盘池、磁力网盘线不入缓存：库线在场缓存不抢先
  /// 是优先级的事，把库线存进缓存则是无用且易陈旧。
  /// 缓存线真播成 = 刷新它的成功时间（同源覆盖同一份）。
  void _handlePlaybackStarted() {
    final lineId = _playingLineId;
    final target = _playingTarget;
    if (lineId == null || target == null || _code.isEmpty) return;
    _startedLineIds.add(lineId);
    // 真出画兜底补链：验活赢家钩子没覆盖到的起播路
    // （播中自动换线换上的搜线等）在这里写回保存；
    // 同址账挡重复，已写过的不会再写。
    final startedLine = _lines.where((row) => row.id == lineId).firstOrNull;
    if (startedLine != null) _maybeBackfillPlayUrl(startedLine, target);
    // 观看排行上报：本页真出画只报一次，带女优/作品/这条
    // 真播成的库内线路，面板排行点开直接播。
    if (!_watchReported) {
      _watchReported = true;
      final label =
          _lines.where((row) => row.id == lineId).firstOrNull?.label ?? '';
      unawaited(
        TgGroupAuth.instance
            .reportWatch(
              actresses: [
                for (final person in _cast)
                  {'name': person.name, 'avatar': person.avatar},
              ],
              work: {
                'code': _code,
                'title': _title,
                'cover': _poster,
                'play_url': target.url,
                'play_from': label,
                'headers': target.headers,
              },
            )
            .catchError((_) => false),
      );
    }
    // 真出画的这条就是保存线路：本页重试/收藏/历史都认它。
    _savedRoute = _currentRoute;
    _savedRouteLoaded = true;
    final sourceId = lineId.startsWith(_cacheLinePrefix)
        ? lineId.substring(_cacheLinePrefix.length)
        : lineId;
    if (!_isSearchLineId(sourceId)) return;
    final label =
        _lines.where((row) => row.id == lineId).firstOrNull?.label ?? '';
    unawaited(
      _lineCache.recordSuccess(
        _code,
        CachedActressLine(
          sourceId: sourceId,
          sourceLabel: label,
          url: target.url,
          headers: target.headers,
          savedAtMs: 0,
          lastSuccessAtMs: 0,
        ),
      ),
    );
  }

  /// 页内播放器报错：自动换线——判死切线序（裁决 #6）：
  /// ① 系统自动预约（2026-11-30，预搜落定的最优候选，会
  /// 话级）→ ② 持久预约（用户此前给这部作品指定过的备选
  /// 线路，跨会话落盘）→ ③ 既有池序第一条还没试过的线路
  /// （先验活再换）；试过的线都记进 [_autoTried] 不重复
  /// 试，全试完就把错误留在播放器区，不死循环。
  void _onInlinePlaybackError(String message) {
    if (!mounted || _switchingLine) return;
    _switchingLine = true;
    // 内嵌 fixad 终端兜底：正在播的是去广告包裹地址且播
    // 报错，先同线以原始直链重试一次（带广告但能播），不
    // 把本地线判死切在线——在线被墙时那等于整部不能播。
    // 原链再报错时 playingUrl 已非包裹形，落回下面换线。
    final playingTarget = _playingTarget;
    final playingLine = _lines
        .where((row) => row.id == _playingLineId)
        .firstOrNull;
    if (playingTarget != null &&
        playingLine != null &&
        message.contains('起播超时') &&
        FixAdService.isWrappedUrl(_playingUrl) &&
        _wrappedTimeoutRetried.add(playingLine.id)) {
      unawaited(
        _startPlayback(
          playingLine,
          playingTarget,
        ).whenComplete(() => _switchingLine = false),
      );
      return;
    }
    if (playingTarget != null &&
        playingLine != null &&
        FixAdService.instance.noteWrappedFailed(_playingUrl)) {
      unawaited(
        _startPlayback(
          playingLine,
          playingTarget,
        ).whenComplete(() => _switchingLine = false),
      );
      return;
    }
    // 页面线路播放中签名过期/403：先同线现换新链、带进度
    // 续播，不判死换源让用户手动重试（2027-01-01 用户令
    // 自动实时更新）。预算防死循环：换来的链立刻又死两次
    // 才落回下面自动换线。_startPlayback 内 _prepPlayUrl
    // 对页面地址现换链，resumeOverride 恢复进度。
    if (playingTarget != null &&
        playingLine != null &&
        isPageLineUrl(playingTarget.url) &&
        _pageLineRefresh.tryRefresh(playingLine.id, _lastInlinePosition)) {
      unawaited(
        _startPlayback(
          playingLine,
          playingTarget,
          autoLineSwitch: true,
          resumeOverride: _lastInlinePosition > Duration.zero
              ? _lastInlinePosition
              : null,
        ).whenComplete(() => _switchingLine = false),
      );
      return;
    }
    final current = _playingLineId;
    if (current != null) {
      _autoTried.add(current);
      // 缓存线播死（本页从没真出画过就报错）：删掉该家缓
      // 存，下面既有自动换线会落到搜线重新搜；本页已真播
      // 成功过的缓存来源中途报错不误删（与火蚁同口径）。
      if (current.startsWith(_cacheLinePrefix) &&
          !_startedLineIds.contains(current) &&
          _code.isNotEmpty) {
        unawaited(
          _lineCache.removeLine(
            _code,
            current.substring(_cacheLinePrefix.length),
          ),
        );
      }
    }
    // 判死当口重挑预约（池状态可能刚被迟到的搜线结果改过）。
    _refreshAutoReservation();
    final switchLoop = () async {
      final attempts = <_Line>[];
      // ① 会话自动预约（预搜落定的最优候选）。
      final reservedId = _autoReservedLineId;
      if (reservedId != null) {
        final reserved = _lines
            .where((row) => row.id == reservedId)
            .firstOrNull;
        if (reserved != null && !_autoTried.contains(reserved.id)) {
          attempts.add(reserved);
        }
      }
      // ② 持久预约（裁决 #6 第二顺位）：读取在进页后已起
      // 跑（见 _refreshAutoReservation 的预热），这里只等它
      // 落定；读不到/对不上当没预约，落回池序。
      final persistent = await _persistentReservation();
      if (!mounted) return;
      if (persistent != null) {
        final line = _lineForReservedSource(persistent.sourceId);
        if (line != null &&
            !_autoTried.contains(line.id) &&
            !attempts.any((row) => row.id == line.id)) {
          attempts.add(line);
        }
      }
      // ③ 池序全部还没试过的可播线路（JUNY-117 定根：此前
      // 只挑第一条，它取流失败就收场，后面能播的备选从不
      // 试）：逐条试到出画为止，试过的记账防循环。
      for (final line in _lines) {
        if (_autoTried.contains(line.id)) continue;
        if (attempts.any((row) => row.id == line.id)) continue;
        // 已探空的线路没有可播地址，挑中它只会让换线空转
        // 收场（网盘池未登入时恒为空线）：跳过，落到后面
        // 真能搜的线路上——缓存线播死回落重搜靠这一步成
        // 立。已失败的不在此列：失败多为一次超时/被墙，
        // resolve 期约已不缓存拒绝，排到队尾真重搜一次。
        if (line.status == _LineStatus.empty ||
            line.status == _LineStatus.failed) {
          continue;
        }
        if (line.target != null || line.resolver != null) {
          attempts.add(line);
        }
      }
      // ④ 此前查找失败/探空的线队尾重试（resolve 会真重
      // 搜，探空期约已不缓存），再接后补线现解（本地优先
      // 下后补线此前没后台拉，播死换线到这里才现拉，不提
      // 前白跑）。本地数据库线全死时在线搜索线靠这一步切
      // 过去（2026-12-20 用户令演员库库链失效在线搜索同
      // 番号线路一样要能切换播放）。
      for (final line in [..._lines, ..._lateLines]) {
        if (_autoTried.contains(line.id)) continue;
        if (attempts.any((row) => row.id == line.id)) continue;
        if (line.target != null || line.resolver != null) {
          attempts.add(line);
        }
      }
      for (final candidate in attempts) {
        _autoTried.add(candidate.id);
        try {
          final target = await candidate.resolve().timeout(
            const Duration(seconds: 40),
          );
          if (!mounted || target == null) continue;
          if (!_isLocalDirectLine(candidate, target) &&
              !await _verify(target)) {
            continue;
          }
          candidate.verified = true;
          await _startPlayback(
            candidate,
            target,
            autoLineSwitch: true,
            resumeOverride: _lastInlinePosition > Duration.zero
                ? _lastInlinePosition
                : null,
          );
          return;
        } catch (_) {
          // 这条切不成，试下一条（预约 → 池序）。
        }
      }
      // 全试完：停在当前错误态，等用户点海报重试。
    }();
    unawaited(switchLoop.whenComplete(() => _switchingLine = false));
  }

  /// 全屏（同片库详情页路径）：内嵌播放器点全屏时已先销毁
  /// 自有播放器并把进度递来；这里卸载内嵌控件、推整页
  /// PlayerPage（openFullScreen 进页即横屏全屏，与片库同一
  /// 套播放页/全屏机制，音轨字幕/跳过片头片尾等能力随播放
  /// 页自带）。取流直接回当前已备好的地址，不重走竞速。
  /// 退出整页后回读它存进历史的进度（读不到就用进全屏时
  /// 的进度兜底），原地恢复内嵌播放，进度不丢。
  /// 内嵌播放进度落盘（记忆播放）：条目形状与全屏 PlayerPage
  /// 写的逐字同形、同一个键（[_historyBookId]），两个面共用
  /// 一条记忆。episodeId 记当次线路 id（与全屏面一致）；恢复
  /// 时不按线路对位——同一作品换线路也续同一时间轴。
  /// watchedSeconds 不传：观看时长/修为由全屏面与会话各自的
  /// 既有记账负责，这里不重复记。
  /// 当前正在播的线路记录（没在播时退到已保存的那条）：
  /// 历史与书架保存都记这一条，两边一致。
  PlayRouteRecord? get _currentRoute {
    final lineId = _playingLineId;
    if (lineId != null && lineId.isNotEmpty) {
      final label =
          _lines.where((row) => row.id == lineId).firstOrNull?.label ?? '';
      // 实际链接随线路保存：历史/书架打开直接播这条链接，
      // 不重新搜索（本地库链接/站点链接原样存）。
      return PlayRouteRecord.of(
        routeId: lineId.startsWith('saved:')
            ? lineId.substring('saved:'.length)
            : lineId,
        label: label,
        url: _playingTarget?.url ?? '',
        headers: _playingTarget?.headers ?? const {},
        episodeId: lineId,
      );
    }
    return _savedRoute;
  }

  void _saveInlineProgress(Duration position, Duration duration) {
    final bookId = _historyBookId;
    final durationMs = duration.inMilliseconds;
    final positionMs = position.inMilliseconds.clamp(
      0,
      durationMs > 0 ? durationMs : position.inMilliseconds,
    );
    unawaited(
      PlayerHistory(LibraryStore.instance).save({
        'id': bookId,
        'kind': 'video',
        'title': _title.isEmpty ? _code : _title,
        'bookId': bookId,
        'seriesId': bookId,
        'episodeId': _playingLineId ?? bookId,
        'chapterId': _playingLineId ?? bookId,
        'episode': 0,
        'progress': durationMs > 0 ? positionMs / durationMs : 0.0,
        'position': positionMs / 1000,
        'duration': durationMs / 1000,
        'maxScroll': durationMs / 1000,
        'cover': _poster,
        // 来源身份随历史保存：自动入架靠它认演员库条目
        // （local:<vodId>/code:<番号>），此前不写，入架拿
        // 历史键 actress:work:… 当 id，打开解析成番号
        // WORK:… 本地库对不上只能重搜被盾拦。
        'source': _shelfSource,
        'badge': '演员库',
        // 播放线路+实际链接随历史保存（本地/网盘/在线各存
        // 各的），与书架保存同一条；打开直接播保存链接。
        ...?_currentRoute?.toFields(),
        'time': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  Future<void> _openFullscreenPlayer(Duration position) async {
    final url = _playingUrl;
    final lineId = _playingLineId;
    if (url == null) return;
    final bookId = _historyBookId;
    final title = _title.isEmpty ? _code : _title;
    // 全屏带全部线路作备选集（2026-12-20 线路失效自动切
    // 换）：当前线失效播放页自动切下一条续播，不再只有一
    // 条线报错收场。集 id 带线路 flag 供换线判定对位。
    final lineRows = [
      for (final line in [..._lines, ..._lateLines])
        if (line.target != null || line.resolver != null) line,
    ];
    final startAt = lineRows.indexWhere((line) => line.id == lineId);
    setState(() => _playingUrl = null);
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => KernelPlayerPage(
          bookId: bookId,
          kind: 'video',
          title: title,
          cover: _poster,
          eps: lineRows.isEmpty
              ? [
                  Chapter(
                    itemId: lineId ?? bookId,
                    title: title,
                    volumeName: '',
                  ),
                ]
              : [
                  for (final line in lineRows)
                    Chapter(
                      itemId: '${line.label}\u0001${line.id}',
                      title: line.label,
                      volumeName: '',
                    ),
                ],
          startIndex: startAt < 0 ? 0 : startAt,
          startPosition: position,
          openFullScreen: true,
          // 借来的全屏页：退出全屏直接退页，回到本页恢复内嵌
          // 舞台续播（下方 push 返回后的恢复逻辑接住）。
          popOnFullscreenExit: true,
          shortSeries: false,
          contentLoader: (chapter) async {
            final id = chapter.itemId.split('\u0001').last;
            // 当前线也每次现备地址：页面线路（91三级/黄果/
            // 591AV）签名过期后播放页重试/换链回来时现换新
            // 链，不回进全屏时那条旧签名链；original_url 带
            // 页面地址供播放页认页面线自动换链续播。
            if (id == lineId && _playingTarget != null) {
              final target = _playingTarget!;
              final prepared = await _prepPlayUrl(
                target.url,
                target.headers,
              );
              return {
                'video_url': prepared,
                'key_hex': '',
                if (target.headers.isNotEmpty) 'headers': target.headers,
                'original_url': target.url,
              };
            }
            if (id == lineId) return {'video_url': url, 'key_hex': ''};
            final line = lineRows.where((row) => row.id == id).firstOrNull;
            final target = await line?.resolve();
            if (target == null) throw StateError('这条线路取不到播放地址');
            // 换线带原线路头经本地代理（同内嵌口径），不裸链
            // 直连触发机器人拦截。
            final prepared = await _prepPlayUrl(target.url, target.headers);
            return {
              'video_url': prepared,
              'key_hex': '',
              if (target.headers.isNotEmpty) 'headers': target.headers,
              'original_url': target.url,
            };
          },
          playerFactory: widget.playerFactory,
        ),
      ),
    );
    if (!mounted) return;
    var back = position;
    try {
      final saved = await PlayerHistory(LibraryStore.instance).load(bookId);
      if (saved != null) {
        // 有条目就按统一判定：看完/开头几秒回零，不再把满位
        // 位置原样塞回内嵌面（此前读裸 position，看完一遍再
        // 回来会停在片尾）。
        back = PlaybackResume.resumePositionFromEntry(saved) ?? Duration.zero;
      }
    } catch (_) {
      // 历史读不到不挡恢复：用进全屏时的进度兜底。
    }
    if (!mounted) return;
    setState(() {
      _playingLineId = lineId;
      _playingUrl = url;
      _resumePosition = back;
    });
  }

  // ================= 界面 =================

  /// 整页背景图：本片剧照优先、海报回落。
  String get _backdropUrl => _stills.isNotEmpty ? _stills.first : _poster;

  /// 浏览量上报（2026-12-21 用户令 app 排行榜按用户播放浏览量
  /// 排）：进详情且番号/女优已落定只报一次 kind=browse，与真
  /// 出画的播放上报分开计，榜单按播放+浏览合计排。build 里
  /// 守卫调用，报过/数据没齐直接返回，不挡界面。
  void _maybeReportBrowse() {
    if (_browseReported || _code.isEmpty || _cast.isEmpty) return;
    _browseReported = true;
    unawaited(
      TgGroupAuth.instance
          .reportWatch(
            kind: 'browse',
            actresses: [
              for (final person in _cast)
                {'name': person.name, 'avatar': person.avatar},
            ],
            work: {'code': _code, 'title': _title, 'cover': _poster},
          )
          .catchError((_) => false),
    );
  }

  @override
  Widget build(BuildContext context) {
    _maybeReportBrowse();
    final backdrop = _backdropUrl;
    return PopScope(
      canPop: !widget.embedded && _inlineActressName == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_inlineActressName != null) {
          setState(() => _inlineActressName = null);
        } else if (widget.embedded) {
          widget.onClose?.call();
        }
      },
      child: Scaffold(
        // 全透明口径：底只用中性黑，不带主题红。
        backgroundColor: Colors.black,
        // 详情与女优作品同页切换（IndexedStack 保活详情；
        // 覆盖层叠放时下层按钮会挡上层点击，不用 Stack 叠）。
        body: IndexedStack(
          index: _inlineActressName == null ? 0 : 1,
          children: [
            TickerMode(
              enabled: (_inlineActressName == null ? 0 : 1) == 0,
              child: Stack(
                children: [
                  const Positioned.fill(child: ColoredBox(color: Colors.black)),
                  // 背景图全页面显示（2026-12-13 用户令）：原只铺在
                  // 滚动区上半（contain 顶对齐），选集/推荐区黑底；
                  // 改整页底层 cover 铺满，顶栏/海报区/滚动区全程
                  // 透出同一张背景，滚动到哪背景都在。
                  if (backdrop.isNotEmpty)
                    Positioned.fill(
                      key: const ValueKey('work-detail-backdrop'),
                      child: ActressNetImage(
                        url: backdrop,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                      ),
                    ),
                  // 中性黑渐变罩保文字可读：上部透明透出原图，向下
                  // 渐深但背景仍透出，不带红色、不黑死下半页。
                  const Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.transparent,
                            Color(0x59000000),
                            Color(0x8C000000),
                          ],
                          stops: [0.0, 0.45, 1.0],
                        ),
                      ),
                    ),
                  ),
                  SafeArea(
                    bottom: false,
                    child: Column(
                      children: [
                        _topBar(),
                        _posterArea(),
                        Expanded(child: _scrollBody()),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            TickerMode(
              enabled: (_inlineActressName == null ? 0 : 1) == 1,
              child: _inlineActressName == null
                  ? const SizedBox.shrink()
                  : ActressInlineWorks(
                      key: ValueKey(
                        'work-detail-inline-actress-$_inlineActressName',
                      ),
                      name: _inlineActressName!,
                      repository: widget.repository,
                      store: LocalStore.instance,
                      onClose: () => setState(() => _inlineActressName = null),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶部突出横条已摘（2026-12-13 用户令）：番号+标题栏
  /// 不再占一行割背景，只留浮在背景上的返回/搜索/更多钮。
  Widget _topBar() {
    return Row(
      children: [
        IconButton(
          key: const ValueKey('work-detail-back'),
          icon: Icon(Icons.arrow_back_rounded, color: Neon.text),
          onPressed: widget.embedded
              ? widget.onClose
              : () => Navigator.of(context).pop(),
        ),
        const Spacer(),
        IconButton(
          key: const ValueKey('work-detail-search'),
          tooltip: '按番号搜索',
          icon: Icon(Icons.search_rounded, color: Neon.textDim),
          onPressed: _code.isEmpty
              ? null
              : () => widget.onSearchCode?.call(_code),
        ),
        IconButton(
          key: const ValueKey('work-detail-more'),
          tooltip: '更多',
          icon: Icon(Icons.more_vert_rounded, color: Neon.textDim),
          onPressed: () => unawaited(_showMoreSheet()),
        ),
      ],
    );
  }

  Future<void> _showMoreSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141414),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_code.isNotEmpty)
              ListTile(
                leading: Icon(Icons.copy_rounded, color: Neon.cyan),
                title: Text('复制番号', style: TextStyle(color: Neon.text)),
                onTap: () async {
                  await Clipboard.setData(ClipboardData(text: _code));
                  if (!sheetContext.mounted) return;
                  Navigator.of(sheetContext).pop();
                  if (!mounted) return;
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('番号已复制')));
                },
              ),
            ListTile(
              leading: Icon(Icons.title_rounded, color: Neon.cyan),
              title: Text('复制标题', style: TextStyle(color: Neon.text)),
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: _title));
                if (!sheetContext.mounted) return;
                Navigator.of(sheetContext).pop();
                if (!mounted) return;
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('标题已复制')));
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// 磁力播放等待态（海报区原地）：毛玻璃底不变，中央摆
  /// 状态实显（提交/秒下/离线中 x%/排队）+ 取消等待。取
  /// 消后回海报态，播放键照常走三池竞速。
  Widget _magnetWaitStage() {
    final progress = _magnetPlayProgress!;
    return Stack(
      key: const ValueKey('work-detail-magnet-wait'),
      fit: StackFit.expand,
      children: [
        if (_poster.isNotEmpty)
          ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
            child: ActressNetImage(url: _poster),
          )
        else
          const ColoredBox(color: Color(0xFF171021)),
        const ColoredBox(color: Color(0x59000000)),
        Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(
                  color: Colors.white,
                  strokeWidth: 2.5,
                ),
                const SizedBox(height: 14),
                Text(
                  progress.message,
                  key: const ValueKey('work-detail-magnet-wait-message'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
                if (progress.percent != null) ...[
                  const SizedBox(height: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 220),
                    child: LinearProgressIndicator(
                      value: progress.percent,
                      color: Neon.cyan,
                      backgroundColor: Colors.white24,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                TextButton(
                  key: const ValueKey('work-detail-magnet-play-cancel'),
                  onPressed: _cancelMagnetPlay,
                  child: const Text(
                    '取消等待',
                    style: TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 海报/播放器区（钉顶）：未起播是页面底色 + 海报按自身
  /// 比例完整显示 + 正中央圆形播放键；起播后原地换成内嵌
  /// 播放器。
  bool _theater = false;

  Widget _posterArea() {
    final playingUrl = _playingUrl;
    final screen = MediaQuery.sizeOf(context);
    final stageHeight = theaterStageHeight(
      screenWidth: screen.width,
      screenHeight: screen.height,
      theater: _theater,
    );
    // 页内嵌时宿主搜索/页签占顶，舞台高度封顶，避免小屏
    // 或横屏下海报区把下方详情挤溢出；整页形态口径不变。
    final embeddedStageHeight = widget.embedded
        ? (screen.width * 9 / 16).clamp(0.0, screen.height * 0.42)
        : null;
    return SizedBox(
      height: _theater ? stageHeight : embeddedStageHeight,
      child: AspectRatio(
        key: const ValueKey('work-detail-stage'),
        aspectRatio: _theater ? screen.width / stageHeight : 16 / 9,
        child: playingUrl != null
            ? ActressInlinePlayer(
                key: ValueKey('inline-$_playingLineId-$_playingUrl'),
                url: playingUrl,
                poster: _poster,
                title: _code.isNotEmpty ? _code : _title,
                playerFactory: widget.playerFactory,
                onPlaybackError: _onInlinePlaybackError,
                onPlaybackStarted: _handlePlaybackStarted,
                onFullscreen: (position) =>
                    unawaited(_openFullscreenPlayer(position)),
                onProgressReport: (position, duration) {
                  _lastInlinePosition = position;
                  _saveInlineProgress(position, duration);
                },
                onBack: widget.embedded
                    ? widget.onClose
                    : () => Navigator.of(context).maybePop(),
                // 页顶已有常显返回/搜索/更多，播放器不再画
                // 第二个返回（2026-12-20 用户实报双返回）。
                showBackButton: false,
                onTheaterChanged: (theater) {
                  if (mounted && theater != _theater) {
                    setState(() => _theater = theater);
                  }
                },
                startPosition: _resumePosition,
              )
            : _magnetPlayProgress != null
            ? _magnetWaitStage()
            : Stack(
                fit: StackFit.expand,
                children: [
                  // 舞台透明：整页背景图透出（2026-12-13 全页
                  // 背景令），不另铺黑底、不模糊补边。
                  // 海报按自身比例完整显示：框随图比例走——宽图
                  // 宽度占满舞台、高度按比例；舞台本身是最大高
                  // 度上限（16/10 钉顶区兼内嵌播放器框），高图超
                  // 限时在上限内 contain 整图、两侧留白为底色。
                  // 全程不裁、不拉变形、不模糊填充。
                  if (_poster.isNotEmpty)
                    ActressNetImage(
                      url: _poster,
                      fit: BoxFit.contain,
                      onRetry: () => setState(() {}),
                    )
                  else
                    Center(
                      child: Text(
                        _code.isEmpty ? '暂无海报' : _code,
                        style: TextStyle(color: Neon.textDim),
                      ),
                    ),
                  Positioned.fill(
                    child: GestureDetector(
                      key: const ValueKey('work-detail-poster-play'),
                      behavior: HitTestBehavior.translucent,
                      onTap: () => unawaited(_playBest()),
                    ),
                  ),
                  // 播放键在海报正中央（2026-11-27 用户令，由右下改居中）。
                  // IgnorePointer：键只是视觉提示，点击穿透到海报
                  // 手势层（整张海报可点起播），别让键挡住点按。
                  Center(
                    child: IgnorePointer(
                      child: Container(
                        key: const ValueKey('work-detail-play-button'),
                        width: 54,
                        height: 54,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: .45),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white24),
                        ),
                        child: _playBusy
                            ? const Padding(
                                padding: EdgeInsets.all(15),
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 2.5,
                                ),
                              )
                            : const Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 32,
                              ),
                      ),
                    ),
                  ),
                  // 状态文案只是视觉提示、IgnorePointer 穿透到海报
                  // 手势层（同播放键）：此前文案压在手势层上且可
                  // 命中，点「暂无可播线路，点播放键重试」文案本
                  // 身被 Text 吃掉、重试永不触发，与整张海报可点
                  // 起播口径相悖（A8 回归定根）。
                  if (_playBusy)
                    const Positioned(
                      left: 0,
                      right: 0,
                      bottom: 16,
                      child: IgnorePointer(
                        child: Text(
                          '正在搜索可播线路…',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12),
                        ),
                      ),
                    ),
                  if (_playError != null && !_playBusy)
                    Positioned(
                      left: 14,
                      right: 14,
                      bottom: 14,
                      child: IgnorePointer(
                        child: Text(
                          _playError!,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFFFF9E9E),
                            fontSize: 12,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  Widget _scrollBody() {
    if (_loading) {
      return Center(child: CircularProgressIndicator(color: Neon.pink));
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _loadError!,
                textAlign: TextAlign.center,
                style: TextStyle(color: Neon.textDim, fontSize: 13),
              ),
              const SizedBox(height: 14),
              ActressNeonPill(
                detailTransparent: true,
                label: '重试',
                selected: true,
                onTap: () => unawaited(_loadLocalDetail()),
              ),
            ],
          ),
        ),
      );
    }
    // 背景图已提到整页底层全页面显示（见 build），滚动区
    // 本身透明，选集/推荐区不再黑底。
    return ListView(
      key: const ValueKey('work-detail-scroll'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 36),
      children: [
        // 统一版式（2026-12-12 用户令）：与网盘/影视详情
        // 同一顺序——海报左标题右头区（标题/集数/分类/演员/
        // 追剧刷剧一起看芯片）→ 站源卡 → 信息卡全字段 →
        // 磁力 → 选集 → 简介 → 演员 → 剧照 → 相关推荐；
        // 演员库特有数据（女优关联/磁力/JavDB 三件）保留
        // 在统一版式内不丢。
        _unifiedHeader(),
        const SizedBox(height: 12),
        _sourceCard(),
        const SizedBox(height: 12),
        _infoCard(),
        const SizedBox(height: 12),
        Text(
          dualLineSummary(
            playCount: _lines.length,
            magnetCount: {
              ..._dbMagnets,
              for (final m in _magnets) m.url,
            }.length,
            settled: _fillSettled,
          ),
          key: const ValueKey('work-detail-dual-lines'),
          style: TextStyle(color: Neon.textDim, fontSize: 12.5),
        ),
        if (_magnets.isNotEmpty || _dbMagnets.isNotEmpty) ...[
          const SizedBox(height: 18),
          _sectionTitle('磁力链接'),
          const SizedBox(height: 8),
          if (_magnets.isNotEmpty) _magnetsSection(),
          if (_dbMagnets.isNotEmpty) ...[
            if (_magnets.isNotEmpty) const SizedBox(height: 10),
            _dbMagnetsSection(),
          ],
        ],
        const SizedBox(height: 18),
        _episodeSection(),
        // 底线（2026-11-27 用户实报详情页全空白后定）：补全
        // 链全部落定、仍没补到任何资料时，给一行中文说明，
        // 不留海报标题以下全空白；番号信息卡与播放入口在
        // 上面照常。有任何一区补到内容，这行就不出。
        if (_fillSettled &&
            _synopsis.isEmpty &&
            _cast.isEmpty &&
            _stills.isEmpty &&
            _tags.isEmpty &&
            _magnets.isEmpty &&
            _alsoStarred.isEmpty &&
            _mayLike.isEmpty) ...[
          const SizedBox(height: 12),
          Text(
            _code.isNotEmpty
                ? '详细资料暂时没补到（各源都没查到这部片的资料），播放不受影响。'
                : '这部片暂时没有更多资料，播放不受影响。',
            key: const ValueKey('work-detail-fill-note'),
            style: TextStyle(color: Neon.textDim, fontSize: 12.5),
          ),
        ],
        if (_synopsis.isNotEmpty) ...[
          const SizedBox(height: 16),
          _sectionTitle('简介'),
          const SizedBox(height: 6),
          Text(
            // 有落盘译文默认中文显示，翻译失败回原文。
            _synopsisZh.isNotEmpty ? _synopsisZh : _synopsis,
            style: TextStyle(color: Neon.textDim, fontSize: 13, height: 1.55),
          ),
        ],
        if (_tags.isNotEmpty) ...[
          const SizedBox(height: 18),
          _sectionTitle('相关分类'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tag in _tags)
                ActressNeonPill(
                  detailTransparent: true,
                  label: tag,
                  selected: false,
                  onTap: () => _openTag(tag),
                ),
            ],
          ),
        ],
        if (_cast.isNotEmpty) ...[
          const SizedBox(height: 18),
          _sectionTitle('演员'),
          const SizedBox(height: 8),
          _castRow(),
        ],
        if (_stills.isNotEmpty) ...[
          const SizedBox(height: 18),
          Row(
            children: [
              _sectionTitle('剧照'),
              const Spacer(),
              if (_stills.length > 3)
                InkWell(
                  key: const ValueKey('work-detail-stills-all'),
                  onTap: () => _openStills(0, all: true),
                  child: Text(
                    '全部 ${_stills.length} >',
                    style: TextStyle(color: Neon.textDim, fontSize: 12),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          _stillsRow(),
        ],
        // 播放线路列表不上屏（2026-11-27 用户令隐藏）：海报
        // 播放键背后自动竞速（本地 → 123AV → PH），全灭在播
        // 放区显示「暂无可播线路」；线路状态文案不上屏。
        // 裁决：AvPlay 的「在线平台」行与隐藏令相撞，以隐藏
        // 令为准——不摆线路/平台列表、不单列平台行。
        if (_alsoStarred.isNotEmpty || _mayLike.isNotEmpty) ...[
          const SizedBox(height: 18),
          _sectionTitle('相关推荐'),
        ],
        if (_alsoStarred.isNotEmpty) ...[
          const SizedBox(height: 12),
          _sectionTitle('她们还演出过'),
          const SizedBox(height: 8),
          _worksRail(_alsoStarred, 'also'),
        ],
        if (_mayLike.isNotEmpty) ...[
          const SizedBox(height: 18),
          _sectionTitle('你可能也喜欢'),
          const SizedBox(height: 8),
          _worksRail(_mayLike, 'like'),
        ],
        // JavDB 三件（评论/相关清单/在线播放）：滚动内容最末尾的
        // 独立内容区，与海报播放键背后的竞速/隐藏线路口径无关；
        // 番号解析无精确命中时组件自己不渲染。在线页签除固定
        // 六家外一并搜本地站（localPlans）；探到的线路经
        // onProbeFound 接入本页线路池当真线路（新令 5），自动
        // 播受数据库优先压住（新令 6，见 _javdbAutoPlaySuppressed）。
        if (_code.isNotEmpty) ...[
          const SizedBox(height: 18),
          JavdbDetailSections(
            code: _code,
            client: _javdb,
            repository: widget.repository,
            onPlayLine: _playJavdbOnlineLine,
            probeService: widget.javdbProbeService,
            localPlans: _localPlansForJavdbSections,
            onAutoPlayLine: _autoPlayJavdbOnlineLine,
            onProbeFound: _adoptCrossSiteResult,
            autoPlaySuppressed: _javdbAutoPlaySuppressed,
            // 裁决 #13：本页进页自动起播，预搜批「未开页签
            // 不自动播」的门在本页摘除（片库详情页仍保留）。
            autoPlayNeedsTabOpen: false,
          ),
        ],
      ],
    );
  }

  /// 本地站探活计划（JavDB 在线页签用）：照 ActressPlayChain
  /// 的取法，用共享 LocalStore 现算 planCrossSiteRows，页面
  /// 生命周期内只算一次。站表读不到时回空表（页签只剩固定
  /// 六家），不挡页签主链。当前作品来源（数据库/ Dart 在线
  /// 源）不是计划里的站，不需要剔除；与六家同站的去重在组
  /// 件合并时做。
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
      );
    } catch (_) {
      plans = const [];
    }
    return _javdbLocalPlans = plans;
  }

  /// 数据库已有可播直达线路：本地详情 playUrls 线（开页即带
  /// target）或按番号反查线已解出地址。
  bool get _hasPlayableDbLine {
    for (final line in _lines) {
      if (line.id.startsWith('local-') && line.target != null) return true;
    }
    return false;
  }

  /// 新令 6「数据库有就播放数据库」的自动播压住判定：库内
  /// 磁力（_dbMagnets，走磁力播放流）在场、可播数据库线路在
  /// 场、或按番号反查还没落定（在搜）——任一成立都不自动
  /// 播搜到的线路；全部落定且一条都没有，才放行自动播。
  bool get _javdbAutoPlaySuppressed {
    if (_dbMagnets.isNotEmpty) return true;
    if (_hasPlayableDbLine) return true;
    for (final line in _lines) {
      if (line.id == 'local-by-code' && line.status == _LineStatus.searching) {
        return true;
      }
    }
    return false;
  }

  /// 跨站线路在本页线路池里的 id：站 id + 版本 + 集序号，
  /// 同一条线复用同一个 _Line，不重复登记。
  String _crossSiteLineId(CrossSiteVersion version, CrossSiteLine line) =>
      'xsite-${version.detail.drama.source}|${version.label}|'
      '${line.episodeIndex}';

  /// 新令 5「搜出来自动接入播放线路」：把页签探到的一条线路
  /// 登记进本页线路池（追加在既有线路之后——数据库线路恒在
  /// 前，搜到的只作备选），成为真线路：海报竞速可挑、播中
  /// 报错自动换线会换到、点 chip 播的就是池里这一条。只追
  /// 加不覆盖，回写天然无竞态覆盖问题。
  _Line _registerCrossSiteLine(CrossSiteVersion version, CrossSiteLine line) {
    final id = _crossSiteLineId(version, line);
    for (final row in _lines) {
      if (row.id == id) return row;
    }
    final created = _Line(
      id: id,
      label: version.label,
      resolver: () => _resolveCrossSiteTarget(version, line),
    );
    // 探活已 found：状态直接 ready，地址点播/竞速时按需解。
    created.status = _LineStatus.ready;
    _lines.add(created);
    // 跨站候选入池即纳入自动预约挑选（探明存在、ready 在前）。
    _refreshAutoReservation();
    return created;
  }

  /// 跨站线路取址：取版本详情里线路对应的集，走仓储 resolve
  /// 解可播地址；解不出回 null（不抛、不提示，出口在调用方）。
  Future<ActressPlayTarget?> _resolveCrossSiteTarget(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async {
    final episodes = version.detail.episodes;
    if (line.episodeIndex < 0 || line.episodeIndex >= episodes.length) {
      return null;
    }
    try {
      final plan = await widget.repository.resolve(
        version.detail.drama,
        episodes[line.episodeIndex],
      );
      if (plan.url.isEmpty) return null;
      return ActressPlayTarget(plan.url, plan.headers);
    } catch (_) {
      return null;
    }
  }

  /// 探到线路的接入回写（组件 onProbeFound）：接入守卫（火
  /// 蚁对账 ①②）——回写前以当下状态再验：数据库已有可播直
  /// 达线路时，搜到的线路不进主线路池（页签内仍可手点播），
  /// 防探活途中数据库线路刚落定还往池里塞备选造成优先级混
  /// 乱。归属上只写本页自有线路池，不另起第二套线路体系，
  /// 与本页开页补线流程（_appendOnlineLines）不双重补线。
  void _adoptCrossSiteResult(CrossSiteProbeResult result) {
    if (!mounted) return;
    if (_hasPlayableDbLine) return;
    for (final version in result.versions) {
      for (final line in version.lines) {
        _registerCrossSiteLine(version, line);
      }
    }
  }

  /// JavDB 在线播放页签的线路起播（手点）：走
  /// [_startCrossSiteLine]，解不出地址只给中文提示，不动竞
  /// 速与隐藏线路口径。
  Future<void> _playJavdbOnlineLine(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async {
    if (await _startCrossSiteLine(version, line)) return;
    if (!mounted) return;
    _snack('这条线路暂时播不了');
  }

  /// JavDB 页签自动播：先登记进备选池，再以当下状态复验数
  /// 据库优先（守卫②）——压住判定成立就只入池不起播；放行
  /// 才走与手点同一条起播路。返回是否真起播。
  Future<bool> _autoPlayJavdbOnlineLine(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async {
    _registerCrossSiteLine(version, line);
    if (_javdbAutoPlaySuppressed) return false;
    // 裁决 #13 后本页开页即由 _playBest 竞速起播：竞速进行
    // 中或已起播时，区内自动播不再另起一条抢播（探到的线
    // 已登记进线路池，竞速/换线自会用到）——报「已处理」
    // 让区内自动播收手；竞速全灭后探到的线仍可经海报键
    // 重跑 _playBest 命中。
    if (_playBusy || _playingUrl != null) return true;
    return _startCrossSiteLine(version, line);
  }

  /// 页签线路起播（手点与自动播共用）：登记进线路池后走仓
  /// 储 resolve → 既有 _startPlayback 在海报区内嵌起播（与
  /// 竞速赢家同一条路）。解出的地址写回池里那条线，竞速/
  /// 换线复用同一份；解不出返回 false。
  Future<bool> _startCrossSiteLine(
    CrossSiteVersion version,
    CrossSiteLine line,
  ) async {
    final playLine = _registerCrossSiteLine(version, line);
    var target = playLine.target;
    target ??= await _resolveCrossSiteTarget(version, line);
    if (target == null) return false;
    playLine.target = target;
    playLine.verified = true;
    _maybeBackfillPlayUrl(playLine, target);
    await _startPlayback(playLine, target);
    return true;
  }

  Widget _sectionTitle(String text) => Text(
    text,
    style: TextStyle(
      color: Neon.text,
      fontSize: 15,
      fontWeight: FontWeight.w700,
    ),
  );

  /// 统一头区（照网盘/影视详情）：海报左列、标题右侧平铺，
  /// 标题下集数/分类/演员，追剧/刷剧/一起看小芯片一行。
  Widget _unifiedHeader() {
    return Row(
      key: const ValueKey('work-detail-unified-header'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 104,
          height: 146,
          decoration: detailTransparentCardDecoration(radius: 10),
          clipBehavior: Clip.antiAlias,
          child: _poster.isEmpty
              ? Center(
                  child: Icon(
                    Icons.movie_outlined,
                    color: Neon.textDim,
                    size: 34,
                  ),
                )
              : ActressNetImage(url: _poster),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      _showAltTitle && _altTitle.isNotEmpty
                          ? _altTitle
                          : (_altTitleZh.isNotEmpty
                                ? _altTitleZh
                                : (_title.isEmpty ? _code : _title)),
                      key: const ValueKey('work-detail-title'),
                      style: TextStyle(
                        color: Neon.text,
                        // 全部详情页标题统一 10（2026-12-13 用户令）。
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        height: 1.4,
                      ),
                    ),
                  ),
                  if (_altTitle.isNotEmpty)
                    InkWell(
                      key: const ValueKey('work-detail-translate-toggle'),
                      onTap: () =>
                          setState(() => _showAltTitle = !_showAltTitle),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
                        child: Text(
                          '[翻译]',
                          style: TextStyle(color: Neon.cyan, fontSize: 13),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '共 1 集 · 当前第 1 集',
                style: TextStyle(
                  color: Neon.pink,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (_tags.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final tag in _tags.take(6))
                      ActressNeonPill(
                        detailTransparent: true,
                        label: tag,
                        selected: false,
                        onTap: () => _openTag(tag),
                      ),
                  ],
                ),
              ],
              if (_cast.isNotEmpty) ...[
                const SizedBox(height: 8),
                // 头区演员行（照点播影视详情 _filmActorRow）：
                // 追剧芯片上方小头像 + 名字，点开当前页看她的
                // 作品（与下方演员区同一入口）；此前头区只有
                // 名字纯文字，用户2026-12-19报追剧旁边没有
                // 演员头像。头像走 ActressAvatar 多地址兜底链
                // （本行地址 → 同番号互补 → JavDB/潮流按名），
                // 与下方演员区同一份数据、同一缓存。
                Wrap(
                  key: const ValueKey('work-detail-header-cast'),
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final person in _cast)
                      InkWell(
                        key: ValueKey('work-detail-header-cast-${person.name}'),
                        onTap: () =>
                            setState(() => _inlineActressName = person.name),
                        borderRadius: BorderRadius.circular(99),
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(3, 3, 10, 3),
                          decoration: detailTransparentCardDecoration(
                            radius: 99,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ClipOval(
                                child: SizedBox(
                                  width: 26,
                                  height: 26,
                                  child: ActressAvatar(
                                    name: person.name,
                                    avatarUrl: person.avatar,
                                    sameCodeAvatarUrl:
                                        _sameCodeAvatars[actressNameKey(
                                          person.name,
                                        )] ??
                                        '',
                                    javdbClient: _javdb,
                                    coverFallback: _poster.trim().isEmpty
                                        ? null
                                        : () async => [_poster],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                person.name,
                                style: TextStyle(
                                  color: Neon.text,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              _shelfAndRoomButtons(),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _loadLoggedInProviders() async {
    try {
      final engine = await CloudDriveFactory.engine();
      if (!mounted) return;
      setState(() => _loggedInProviders = engine.loggedInDriveIds().toSet());
    } catch (_) {
      // 读不到登录态保持空集：网盘线不显示，不误显。
    }
  }

  /// 一条线路的真实来源标注 + 是否可显示：网盘显具体网盘名
  /// 且对应网盘登录了才显示，本地显本地，在线显站点名。
  String? _visibleLineLabel(_Line line) {
    if (!playLineVisible(
      routeId: line.id,
      loggedInProviders: _loggedInProviders,
    )) {
      return null;
    }
    return playLineSourceLabel(routeId: line.id, rawLabel: line.label);
  }

  /// 站源卡第二行起的线路名（真实来源，不串标）：在播线路
  /// 优先；没在播显第一条已就绪的可显示线路；都没有时在线
  /// 入口显站点名、本地入口显本地。网盘未登录不显示网盘线，
  /// 也不拿网盘池有线冒充在播来源。
  List<String> _sourceLineLabels() {
    // 数据库线路多来源（黄色仓库 + 8k影库等）各占一行标记，
    // 在播来源排最前。
    final dbLabels = <String>[];
    for (final line in _lines) {
      if (!line.id.startsWith('local-')) continue;
      final label = _visibleLineLabel(line);
      if (label == null || label == '本地' || dbLabels.contains(label)) {
        continue;
      }
      if (line.id == _playingLineId) {
        dbLabels.insert(0, label);
      } else {
        dbLabels.add(label);
      }
    }
    if (dbLabels.isNotEmpty) return dbLabels.take(4).toList();
    for (final line in _lines) {
      if (line.id != _playingLineId) continue;
      final label = _visibleLineLabel(line);
      if (label != null) return [label];
    }
    for (final line in _lines) {
      if (line.status != _LineStatus.ready) continue;
      final label = _visibleLineLabel(line);
      if (label != null) return [label];
    }
    final online = widget.onlineSource;
    if (online != null) return [online.label];
    if (_lines.any(
      (line) =>
          classifyPlayRouteOrigin(routeId: line.id) == PlayRouteOrigin.local,
    )) {
      return const ['本地'];
    }
    return const [];
  }

  /// 站源卡（照网盘/影视详情）：演员库来源一行，在线入口
  /// 再加在线播放一行；线路列表不上屏口径不变。
  Widget _sourceCard() {
    return Container(
      key: const ValueKey('work-detail-source-card'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: detailTransparentCardDecoration(radius: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('站源：演员库', style: TextStyle(color: Neon.text, fontSize: 13.5)),
          // 显示是哪个网盘/哪条线路（2026-12-13 用户令）：
          // 在播线路优先，其次网盘池线路，不只显「在线播放」。
          for (final label in _sourceLineLabels()) ...[
            const SizedBox(height: 6),
            Text(
              '站源：$label',
              style: TextStyle(color: Neon.text, fontSize: 13.5),
            ),
          ],
        ],
      ),
    );
  }

  /// 选集区（照网盘/影视详情）：单部作品一集卡，点卡走
  /// 本页既有播放入口（线路竞速不变、不摆线路列表）。
  Widget _episodeSection() {
    return Column(
      key: const ValueKey('work-detail-episodes'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle('选集'),
        const SizedBox(height: 8),
        Row(
          children: [
            ActressNeonPill(
              detailTransparent: true,
              label: '正序',
              selected: true,
              onTap: () {},
            ),
            const SizedBox(width: 8),
            ActressNeonPill(
              detailTransparent: true,
              label: '方块',
              selected: false,
              onTap: () {},
            ),
          ],
        ),
        const SizedBox(height: 10),
        InkWell(
          key: const ValueKey('work-detail-episode-1'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => unawaited(_playBest()),
          child: Container(
            width: 168,
            decoration: detailTransparentCardDecoration(radius: 12),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  height: 94,
                  width: double.infinity,
                  child: _poster.isEmpty
                      ? const ColoredBox(color: Color(0xFF1A1A1A))
                      : ActressNetImage(url: _poster),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _code.isEmpty ? '第1集' : '$_code · 第1集',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Neon.pink,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '第1集',
                        style: TextStyle(color: Neon.textDim, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 进刷剧（与影视详情同一刷剧页）：分集是本页线路池，
  /// 取流回本页线路 resolve，与一起看同一口径。
  Future<void> _openShuaju() async {
    final eps = <Chapter>[
      for (final line in _lines)
        if (line.status != _LineStatus.failed &&
            line.status != _LineStatus.empty)
          Chapter(itemId: line.id, title: line.label, volumeName: ''),
    ];
    if (eps.isEmpty) {
      _toast('这部片还没搜到可用线路，等线路出来再刷剧');
      return;
    }
    final start = eps.indexWhere((e) => e.itemId == _playingLineId);
    await Navigator.of(context).push<int>(
      MaterialPageRoute<int>(
        builder: (_) => ShuajuPage(
          seriesId: _shelfId,
          title: _workTitle,
          coverUrl: _poster,
          episodes: eps,
          startIndex: start >= 0 ? start : 0,
          contentLoader: (itemId, tab) async {
            final source = await _resolveRoomEpisode(
              Chapter(itemId: itemId, title: '', volumeName: ''),
            );
            return DramaPlaySource(
              url: source.url,
              headers: source.headers,
            ).toResponse();
          },
        ),
      ),
    );
  }

  /// 追剧/刷剧/一起看小芯片行（照网盘/影视详情标题行
  /// 芯片）：追剧写本机书架，一起看拿本页线路池当分集。
  Widget _shelfAndRoomButtons() {
    Widget chip({
      required Key key,
      required String label,
      required VoidCallback? onPressed,
    }) {
      return InkWell(
        key: key,
        borderRadius: BorderRadius.circular(13),
        onTap: onPressed,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: Neon.pink.withValues(alpha: .85),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        ),
      );
    }

    return Wrap(
      key: const ValueKey('work-detail-entry-buttons'),
      spacing: 6,
      runSpacing: 6,
      children: [
        ValueListenableBuilder<int>(
          valueListenable: ShelfStore.instance.listenable,
          builder: (context, _, _) {
            final saved = ShelfStore.instance.contains('film', _shelfId);
            return chip(
              key: const ValueKey('work-detail-follow'),
              label: saved ? '已追剧' : '追剧',
              onPressed: _shelfId.isNotEmpty && !_shelfBusy
                  ? () => unawaited(_toggleShelf())
                  : null,
            );
          },
        ),
        chip(
          key: const ValueKey('work-detail-shuaju'),
          label: '刷剧',
          onPressed: () => unawaited(_openShuaju()),
        ),
        chip(
          key: const ValueKey('work-detail-watch-together'),
          label: '一起看',
          onPressed: () => unawaited(_openWatchTogetherRoom()),
        ),
      ],
    );
  }

  /// 追剧的稳定键：本地库作品按 vodId（重装后重新灌库也对得上），
  /// 在线作品按番号；两样都没有时退到播放历史的 bookId。
  String get _shelfId {
    final local = widget.localVodId;
    if (local != null && local.trim().isNotEmpty)
      return 'local:${local.trim()}';
    final code = _code.trim();
    if (code.isNotEmpty) return 'code:$code';
    return _historyBookId;
  }

  /// 书架条目里记的打开地址：书架页据此回本页（演员库）。
  String get _shelfSource {
    final local = widget.localVodId;
    if (local != null && local.trim().isNotEmpty) {
      return 'actress:local:${local.trim()}';
    }
    return 'actress:code:${_code.trim()}';
  }

  String get _workTitle => _title.isEmpty ? _code : _title;

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _toggleShelf() async {
    if (_shelfBusy) return;
    final shelf = ShelfStore.instance;
    if (!shelf.isReady) {
      _toast('本地收藏暂不可用，请稍后重试');
      return;
    }
    setState(() => _shelfBusy = true);
    try {
      final added = await shelf.toggle(
        MediaItem(
          id: _shelfId,
          seriesId: _shelfId,
          title: _workTitle,
          cover: _poster,
          author: _cast.isEmpty ? '' : _cast.first.name,
          badge: '演员库',
          ep: '',
          kind: 'film',
          source: _shelfSource,
          // 书架保留播放器当前线路（本地/网盘/在线各存各
          // 的），从书架打开按原线路续播。
          playRouteOrigin: _currentRoute?.origin.wire ?? '',
          playRouteId: _currentRoute?.routeId ?? '',
          playRouteLabel: _currentRoute?.label ?? '',
          playRouteUrl: _currentRoute?.url ?? '',
          playRouteHeaders: _currentRoute?.headers ?? const {},
        ),
      );
      _toast(added ? '已加入追剧，书架「影视」里能找到' : '已取消追剧');
    } catch (_) {
      _toast('追剧失败，请重试');
    } finally {
      if (mounted) setState(() => _shelfBusy = false);
    }
  }

  /// 开一起看：分集就是本页线路池（已定死取不到地址的线路不放进去，
  /// 免得房间里点开一片死格）；真正取流在客人/房主播到那一集时才跑。
  Future<void> _openWatchTogetherRoom() async {
    final eps = <Chapter>[
      for (final line in _lines)
        if (line.status != _LineStatus.failed &&
            line.status != _LineStatus.empty)
          Chapter(itemId: line.id, title: line.label, volumeName: ''),
    ];
    if (eps.isEmpty) {
      _toast('这部片还没搜到可用线路，等线路出来再开房间');
      return;
    }
    final start = eps.indexWhere((e) => e.itemId == _playingLineId);
    await openWatchTogether(
      context,
      title: _workTitle,
      eps: eps,
      startIndex: start >= 0 ? start : 0,
      resolver: _resolveRoomEpisode,
    );
  }

  /// 房间取流：按分集 id 回本页线路池，取到直链和头就交出去。
  Future<EpisodeSource> _resolveRoomEpisode(Chapter chapter) async {
    _Line? matched;
    for (final row in _lines) {
      if (row.id == chapter.itemId) {
        matched = row;
        break;
      }
    }
    if (matched == null) throw StateError('这条线路已经不在本页了');
    final target = await matched.resolve();
    if (target == null) throw StateError('这条线路取不到播放地址');
    return EpisodeSource(
      target.url,
      '',
      const [],
      null,
      const [],
      target.headers,
    );
  }

  Widget _infoCard() {
    // 照 TG 帖格式排（2026-12-12 用户令）：番号/发行日期/
    // 长度/导演/制作商/发行商，系列/类型/评分在后；
    // 类别在标签区、演员在演员区，不重复摆。拿到什么
    // 显什么，拿不到整行隐藏。
    final censor = censorVerdictOf(
      _code,
      fill: FilmDetailFill(
        maker: _maker,
        publisher: _publisher,
        releaseDate: _date,
        cast: [for (final person in _cast) FilmFillCast(name: person.name)],
      ),
    );
    final rows = <(String, String, bool)>[
      if (_code.isNotEmpty) ('番号', _code, true),
      if (censor.isNotEmpty) ('有码/无码', censor, false),
      if (_date.isNotEmpty) ('发行日期', _date, false),
      if (_duration.isNotEmpty) ('长度', _duration, false),
      if (_director.isNotEmpty) ('导演', _director, false),
      if (_maker.isNotEmpty) ('制作商', _maker, false),
      if (_publisher.isNotEmpty) ('发行商', _publisher, false),
      if (_tags.isNotEmpty) ('类别', _tags.join('、'), false),
      if (_cast.isNotEmpty)
        ('演员', [for (final person in _cast) person.name].join('、'), false),
      if (_series.isNotEmpty) ('系列', _series, false),
      if (_typeName.isNotEmpty) ('类型', _typeName, false),
      if (_score.isNotEmpty)
        ('评分', _scoreCount > 0 ? '$_score（共 $_scoreCount 人评分）' : _score, false),
    ];
    final expiry = _playExpiry;
    if (rows.isEmpty && expiry == null) return const SizedBox.shrink();
    return Stack(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
          decoration: detailTransparentCardDecoration(radius: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (label, value, copyable) in rows)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 76,
                        child: Text(
                          '$label：',
                          style: TextStyle(color: Neon.textDim, fontSize: 13.5),
                        ),
                      ),
                      Expanded(
                        child: copyable
                            ? InkWell(
                                key: const ValueKey('work-detail-copy-code'),
                                onTap: () async {
                                  await Clipboard.setData(
                                    ClipboardData(text: value),
                                  );
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('番号已复制')),
                                  );
                                },
                                child: Text(
                                  value,
                                  style: TextStyle(
                                    color: Neon.text,
                                    fontSize: 13.5,
                                    decoration: TextDecoration.underline,
                                  ),
                                ),
                              )
                            : Text(
                                value,
                                style: TextStyle(
                                  color: Neon.text,
                                  fontSize: 13.5,
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              // 线路时效一行（2027-01-01 用户令）：有时效线路
              // 才出，30 天内琥珀提醒、已过期用播放错误同款
              // 浅红；无时效信息整行不出、不占位。
              if (expiry != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 76,
                        child: Text(
                          '链接时效：',
                          style: TextStyle(color: Neon.textDim, fontSize: 13.5),
                        ),
                      ),
                      Expanded(
                        child: expiry.expiredCount > 0
                            ? InkWell(
                                key: const ValueKey(
                                  'work-detail-play-expiry-purge',
                                ),
                                onTap: _expiryPurgeBusy
                                    ? null
                                    : () =>
                                          unawaited(_deleteExpiredPlayUrls()),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        expiry.text,
                                        key: const ValueKey(
                                          'work-detail-play-expiry',
                                        ),
                                        style: TextStyle(
                                          color: const Color(0xFFFF9E9E),
                                          fontSize: 13.5,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      _expiryPurgeBusy ? '删除中…' : '删除过期',
                                      style: TextStyle(
                                        color: Neon.pink,
                                        fontSize: 13.5,
                                        decoration: TextDecoration.underline,
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            : Text(
                                expiry.text,
                                key: const ValueKey(
                                  'work-detail-play-expiry',
                                ),
                                style: TextStyle(
                                  color: expiry.expiringSoon
                                      ? const Color(0xFFF2B33D)
                                      : Neon.text,
                                  fontSize: 13.5,
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        // 评分缎带：只有 JavDB 接口给了真评分才挂，没数据不挂、
        // 不编数字（用户令）。
        if (_score.isNotEmpty)
          Positioned(
            right: 14,
            top: 0,
            child: Container(
              key: const ValueKey('work-detail-score-ribbon'),
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
              decoration: const BoxDecoration(
                color: Color(0xFFF2B33D),
                borderRadius: BorderRadius.vertical(bottom: Radius.circular(4)),
              ),
              child: Text(
                _score,
                style: const TextStyle(
                  color: Color(0xFF4A2F00),
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 下载链接区：只有 JavDB 真返回磁力条目才出现；条目带
  /// 高清标记/体积/日期等字段有啥摆啥。打开页时自动离线
  /// 一轮（见 _runAutoOffline），状态只在这里摆一行小字；
  /// 点按条目走 115 离线提交分流（手动兜底，见
  /// _onMagnetTap），长按条目与行尾复制按钮复制磁力链接
  /// 并提示「已复制」；交过的行打「已提交」标。
  Widget _magnetsSection() {
    return Container(
      key: const ValueKey('work-detail-magnets'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
      decoration: detailTransparentCardDecoration(radius: 12),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '点按磁力提交到 115 离线下载，长按复制链接',
                    style: TextStyle(color: Neon.textDim, fontSize: 12),
                  ),
                ),
                TextButton.icon(
                  key: const ValueKey('work-detail-magnet-play'),
                  onPressed: _magnetPlayProgress != null
                      ? null
                      : () => unawaited(_startMagnetPlay()),
                  icon: const Icon(Icons.play_circle_fill_rounded, size: 18),
                  label: const Text('磁力播放'),
                  style: TextButton.styleFrom(
                    foregroundColor: Neon.cyan,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                ),
              ],
            ),
          ),
          if (_pan115Vip)
            const Padding(
              key: ValueKey('work-detail-pan115-vip'),
              padding: EdgeInsets.only(top: 1, bottom: 3),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '115 网盘 · 会员',
                  style: TextStyle(color: Color(0xFF55B16C), fontSize: 12),
                ),
              ),
            ),
          if (_magnetPlayProgress != null && _playingUrl != null)
            Padding(
              key: const ValueKey('work-detail-magnet-wait-note'),
              padding: const EdgeInsets.only(top: 1, bottom: 3),
              child: Row(
                children: [
                  const SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _magnetPlayProgress!.message,
                      style: TextStyle(color: Neon.textDim, fontSize: 12),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('work-detail-magnet-play-cancel-note'),
                    onPressed: _cancelMagnetPlay,
                    child: const Text('取消等待', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          if (_autoOfflineNote.isNotEmpty)
            Padding(
              key: const ValueKey('work-detail-auto-offline-note'),
              padding: const EdgeInsets.only(top: 1, bottom: 3),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _autoOfflineNote,
                  style: TextStyle(
                    color: _autoOfflineNoteGood
                        ? const Color(0xFF55B16C)
                        : Neon.textDim,
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          for (var i = 0; i < _magnets.length; i++)
            InkWell(
              key: ValueKey('work-detail-magnet-$i'),
              onTap: _magnetBusyIndex == i
                  ? null
                  : () => unawaited(_onMagnetTap(i)),
              onLongPress: () => unawaited(_copyMagnet(i)),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 9),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _magnets[i].name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: Neon.text, fontSize: 13),
                          ),
                        ),
                        if (_magnets[i].hd)
                          Container(
                            margin: const EdgeInsets.only(left: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: const Color(0xFF55B16C),
                              ),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              '高清',
                              style: TextStyle(
                                color: Color(0xFF55B16C),
                                fontSize: 11,
                              ),
                            ),
                          ),
                        if (_magnets[i].cnsub)
                          Container(
                            margin: const EdgeInsets.only(left: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              border: Border.all(color: Neon.cyan),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '字幕',
                              style: TextStyle(color: Neon.cyan, fontSize: 11),
                            ),
                          ),
                        if (_submittedMagnetRows.contains(i))
                          Container(
                            key: ValueKey('work-detail-magnet-submitted-$i'),
                            margin: const EdgeInsets.only(left: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: const Color(0xFF55B16C),
                              ),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              '已提交',
                              style: TextStyle(
                                color: Color(0xFF55B16C),
                                fontSize: 11,
                              ),
                            ),
                          ),
                        if (_magnetBusyIndex == i)
                          const Padding(
                            padding: EdgeInsets.only(left: 8),
                            child: SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        IconButton(
                          key: ValueKey('work-detail-magnet-play-$i'),
                          tooltip: '磁力播放',
                          icon: Icon(
                            Icons.play_circle_outline_rounded,
                            size: 18,
                            color: Neon.cyan,
                          ),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 30,
                            minHeight: 30,
                          ),
                          onPressed: _magnetPlayProgress != null
                              ? null
                              : () => unawaited(
                                  _startMagnetPlay(
                                    specificUrl: _magnets[i].url,
                                  ),
                                ),
                        ),
                        IconButton(
                          key: ValueKey('work-detail-magnet-copy-$i'),
                          icon: Icon(
                            Icons.copy_outlined,
                            size: 16,
                            color: Neon.textDim,
                          ),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 30,
                            minHeight: 30,
                          ),
                          onPressed: () => unawaited(_copyMagnet(i)),
                        ),
                      ],
                    ),
                    if (_magnets[i].sizeLabel.isNotEmpty ||
                        _magnets[i].dateLabel.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Row(
                          children: [
                            if (_magnets[i].sizeLabel.isNotEmpty)
                              Text(
                                _magnets[i].sizeLabel,
                                style: TextStyle(
                                  color: Neon.textDim,
                                  fontSize: 12,
                                ),
                              ),
                            if (_magnets[i].dateLabel.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(left: 10),
                                child: Text(
                                  _magnets[i].dateLabel,
                                  style: TextStyle(
                                    color: Neon.textDim,
                                    fontSize: 12,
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
        ],
      ),
    );
  }

  /// 磁力（库内）区：本地库自带的磁力线路，与 JavDB「下载
  /// 链接」区分开。每行带整部作品的网盘三态副标（解析器带
  /// 查盘确认合成）；点按走 MagnetPlayWaiter 链点播，长按
  /// 复制链接。等待帧与 JavDB 磁力共用 _magnetPlayProgress，
  /// 在本区内实显。
  Widget _dbMagnetsSection() {
    final state = _dbMagnetState;
    final stateColor = state == null
        ? null
        : switch (state) {
            MagnetDriveState.drivePlayable => const Color(0xFF55B16C),
            MagnetDriveState.offlineRunning => const Color(0xFFE8A33D),
            MagnetDriveState.notDownloaded => const Color(0xFF9E9E9E),
          };
    return Container(
      key: const ValueKey('work-detail-db-magnets'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
      decoration: detailTransparentCardDecoration(radius: 12),
      child: Column(
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2, bottom: 2),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '库里自带的磁力链接，点按走 115 网盘离线播放，长按复制链接',
                style: TextStyle(color: Neon.textDim, fontSize: 12),
              ),
            ),
          ),
          if (_magnetPlayProgress != null)
            Padding(
              key: const ValueKey('work-detail-db-magnet-wait-note'),
              padding: const EdgeInsets.only(top: 1, bottom: 3),
              child: Row(
                children: [
                  const SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _magnetPlayProgress!.message,
                      style: TextStyle(color: Neon.textDim, fontSize: 12),
                    ),
                  ),
                  TextButton(
                    onPressed: _cancelMagnetPlay,
                    child: const Text('取消等待', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          for (var i = 0; i < _dbMagnets.length; i++)
            InkWell(
              key: ValueKey('work-detail-db-magnet-$i'),
              onTap: _magnetPlayProgress != null
                  ? null
                  : () => unawaited(_startDbMagnetPlay(_dbMagnets[i])),
              onLongPress: () => unawaited(_copyDbMagnet(_dbMagnets[i])),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 9),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.cloud_download_outlined,
                          size: 16,
                          color: Neon.textDim,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _dbMagnets[i],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: Neon.text, fontSize: 12.5),
                          ),
                        ),
                        // 显式复制钮（2026-11-28 验收线「点按复
                        // 制」）：不用长按也能一眼看到能复制，
                        // 与点行走 115 播放并存。
                        IconButton(
                          key: ValueKey('work-detail-db-magnet-copy-$i'),
                          icon: Icon(
                            Icons.copy_outlined,
                            size: 16,
                            color: Neon.textDim,
                          ),
                          tooltip: '复制磁力链接',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 30,
                            minHeight: 30,
                          ),
                          onPressed: () =>
                              unawaited(_copyDbMagnet(_dbMagnets[i])),
                        ),
                        Icon(
                          Icons.play_circle_outline_rounded,
                          size: 18,
                          color: Neon.cyan,
                        ),
                      ],
                    ),
                    if (state != null && stateColor != null)
                      Padding(
                        key: ValueKey('work-detail-db-magnet-state-$i'),
                        padding: const EdgeInsets.only(top: 3, left: 24),
                        child: Text(
                          '115 · ${state.label}',
                          style: TextStyle(color: stateColor, fontSize: 12),
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _castRow() {
    return SizedBox(
      height: 122,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _cast.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (context, index) {
          final person = _cast[index];
          return InkWell(
            key: ValueKey('work-detail-cast-${person.name}'),
            // 当前页看她的作品：内嵌覆盖详情页，不跳转。
            onTap: () => setState(() => _inlineActressName = person.name),
            borderRadius: BorderRadius.circular(10),
            child: Container(
              width: 84,
              padding: const EdgeInsets.all(4),
              decoration: detailTransparentCardDecoration(radius: 10),
              child: Column(
                children: [
                  Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(
                      color: Colors.white12,
                      borderRadius: BorderRadius.circular(7),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ActressAvatar(
                      name: person.name,
                      avatarUrl: person.avatar,
                      sameCodeAvatarUrl:
                          _sameCodeAvatars[actressNameKey(person.name)] ?? '',
                      javdbClient: _javdb,
                      coverFallback: _poster.trim().isEmpty
                          ? null
                          : () async => [_poster],
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    person.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Neon.text,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _stillsRow() {
    return SizedBox(
      height: 104,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _stills.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          return InkWell(
            key: ValueKey('work-detail-still-$index'),
            onTap: () => _openStills(index),
            child: AspectRatio(
              aspectRatio: 16 / 10,
              child: Container(
                decoration: detailTransparentCardDecoration(radius: 8),
                clipBehavior: Clip.antiAlias,
                child: actressStillImage(_stills[index]),
              ),
            ),
          );
        },
      ),
    );
  }

  void _openStills(int index, {bool all = false}) {
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => all
            ? _StillsAllPage(stills: _stills, code: _code)
            : _StillsViewerPage(stills: _stills, initialIndex: index),
      ),
    );
  }

  Widget _worksRail(List<Map<String, dynamic>> rows, String prefix) {
    return SizedBox(
      height: 180,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: rows.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (context, index) {
          final row = rows[index];
          final vodId = (row['vodId'] ?? '').toString();
          final pic = (row['pic'] ?? '').toString();
          return InkWell(
            key: ValueKey('work-detail-$prefix-$vodId'),
            onTap: vodId.isEmpty
                ? null
                : () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => ActressWorkDetailPage.local(
                        vodId: vodId,
                        fallback: widget.fallback,
                        repository: widget.repository,
                        onlineFetch: widget.onlineFetch,
                        javdbClient: widget.javdbClient,
                        stillCapturer: widget.stillCapturer,
                        stillCache: widget.stillCache,
                        probeFetch: widget.probeFetch,
                        playerFactory: widget.playerFactory,
                        playUrlPrep: widget.playUrlPrep,
                        onActress: widget.onActress,
                        onTag: widget.onTag,
                        onSearchCode: widget.onSearchCode,
                      ),
                    ),
                  ),
            child: SizedBox(
              width: 92,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 92,
                    height: 122,
                    decoration: detailTransparentCardDecoration(radius: 8),
                    clipBehavior: Clip.antiAlias,
                    child: pic.isEmpty
                        ? const SizedBox.shrink()
                        : ActressNetImage(url: pic),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    (row['title'] ?? '').toString(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Neon.text, fontSize: 11.5),
                  ),
                  Text(
                    vodId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Neon.textDim, fontSize: 10),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 剧照图渲染分流：网络图走 ActressNetImage（JavDB 图床自
/// 动解密）；截帧落盘的本地帧以 file: 引用，走 Image.file。
Widget actressStillImage(String ref, {BoxFit fit = BoxFit.cover}) {
  if (ref.startsWith('file:')) {
    return Image.file(
      File(ref.substring(5)),
      fit: fit,
      errorBuilder: (context, error, stack) =>
          const ColoredBox(color: Color(0xFF1B1426)),
    );
  }
  return ActressNetImage(url: ref, fit: fit);
}

/// 剧照全览页：两列网格，点任意一张进全屏浏览。
class _StillsAllPage extends StatelessWidget {
  const _StillsAllPage({required this.stills, required this.code});

  final List<String> stills;
  final String code;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 全透明口径：底只用中性黑承接海报留白，不带主题红。
      backgroundColor: Colors.black,
      appBar: actressNeonAppBar(
        title: Text(
          '剧照 · ${stills.length}',
          style: const TextStyle(fontSize: 16),
        ),
      ),
      body: GridView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: stills.length,
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 16 / 10,
        ),
        itemBuilder: (context, index) => InkWell(
          onTap: () => Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) =>
                  _StillsViewerPage(stills: stills, initialIndex: index),
            ),
          ),
          child: Container(
            decoration: detailTransparentCardDecoration(radius: 8),
            clipBehavior: Clip.antiAlias,
            child: actressStillImage(stills[index]),
          ),
        ),
      ),
    );
  }
}

/// 剧照全屏浏览：左右滑翻页，带页码。
class _StillsViewerPage extends StatefulWidget {
  const _StillsViewerPage({required this.stills, required this.initialIndex});

  final List<String> stills;
  final int initialIndex;

  @override
  State<_StillsViewerPage> createState() => _StillsViewerPageState();
}

class _StillsViewerPageState extends State<_StillsViewerPage> {
  late final PageController _controller = PageController(
    initialPage: widget.initialIndex,
  );
  late var _index = widget.initialIndex;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          '${_index + 1} / ${widget.stills.length}',
          style: const TextStyle(fontSize: 15),
        ),
      ),
      body: PageView.builder(
        controller: _controller,
        itemCount: widget.stills.length,
        onPageChanged: (index) => setState(() => _index = index),
        itemBuilder: (context, index) => InteractiveViewer(
          child: Center(
            child: actressStillImage(widget.stills[index], fit: BoxFit.contain),
          ),
        ),
      ),
    );
  }
}
