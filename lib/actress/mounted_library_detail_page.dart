// 挂载库作品详情页（2026-11-29 挂载库批，用户 21:02/21:05
// 两令）：
//
// - 进页先出 db 的四样（标题/封面/分类/播放链接）；四样之
//   外（演员/日期/评分/标签/剧照等）一律开页时从站点按需
//   补——db 里就算有别的值也不读（读取器根本不取）。
// - 总原则：只补缺的/坏的，好的不动。标题是哈希串/乱码、
//   封面为空/加载失败、播放链接点播时探活判死，才去站点取
//   回替换；取回值写进覆盖层（[MountedOverlayStore]），读
//   取优先于 db 原值，修过不再重取。
// - 播放链接判死 → 按番号走现行跨站索引链（与演员库详情
//   页同一套：kActressLineSources 并发搜＋测速）取现行链
//   接替换续播；无番号/站点也没有 → 中文说明，不假播。
// - 播放失败自动补线（2026-12-05 用户真机实报补）：起播
//   前探活只判得死「有 HTTP 响应」的线，域名整段不可达时
//   探活回「验不出」照常播、播中才报错——内嵌播放器一报
//   错就自动按番号补线（Dart 五源＋py 快源 AVDB/MJV 同池
//   竞速），补到的线追加进线路行并自动播最快的一条、再
//   报错换下一条；补线中/补不到都有中文状态上屏，不再静
//   默吞掉只留「重试这条线路」。原线是 who's 老域名时另
//   给续命提示，引导去数据库管理换域名（播放层不偷改）。
// - 磁力集走磁力批的 MagnetLineLauncher（凡人口径只走 115
//   离线链，裁决 #8：P2P 不搬），与片库磁力同一入口。
// - 播放形态（2026-12-05 同查同改，用户令挂载作品走点播
//   区标准详情页口径）：起播在本页舞台内嵌播（Actress-
//   InlinePlayer，与演员库作品详情页同一组件），不再
//   push 独立播放页；全屏是内嵌播放器上的主动动作（借
//   用整页播放器、退出回本页续播）。此前本页是自造简易
//   页＋pushPlayer 跳播放页，与 DS 线被实锤的病同形。
// - 补全全程后台跑、不挡播放；全链失败时页面只缺信息、
//   不报错，播放照常。
// - 简介：现行站点补全链（JavDB 接口模型/CodeMeta）没有简
//   介字段——按「找不到留空不编造」，本页不设简介来源、
//   整区不出（覆盖层里预留了 synopsis 字段，将来链有了再
//   接）。信息来源清单见本批报告。

import 'dart:async';

import 'package:flutter/material.dart';

import '../cloud_drive/magnet_p2p_engine.dart';
import '../models/media_item.dart' show Chapter;
import '../pages/kernel_player_page.dart' show KernelPlayerPage;
import '../services/library_store.dart' show LibraryStore;
import '../services/fixad_m3u8.dart' show FixAdService;
import '../services/local_media_proxy.dart' show LocalMediaProxy;
import '../services/native_player.dart' show NativePlayer;
import '../services/play_route_save.dart' show PlayRouteRecord;
import '../services/player_history.dart' show PlayerHistory;
import '../services/playback_resume.dart' show PlaybackResume;
import 'actress_adapter_repository.dart';
import 'actress_crosssite_probe.dart';
import 'actress_adapter_store.dart';
import 'actress_adapter_models.dart';
import 'actress_avatar.dart';
import 'actress_inline_player.dart';
import 'actress_magnet_enrich.dart';
import 'actress_magnet_play.dart';
import 'actress_models.dart';
import 'actress_online_detail.dart';
import 'actress_play.dart';
import 'actress_db_manage_page.dart';
import 'mounted_line_refill.dart';
import 'code_meta_section.dart';
import 'jav_code_meta.dart';
import 'javdb_api.dart';
import 'javdb_image.dart';
import 'mounted_library.dart';
import '../services/player_enhance.dart' show theaterStageHeight;
import '../widgets/series_detail/moyi_detail_theme.dart';

typedef MountedCodeMetaLoader =
    Future<CodeMeta?> Function({
      required String dramaId,
      required String title,
      required String sourceId,
    });

typedef MountedStillsLoader =
    Future<List<String>> Function({
      required String code,
      JavdbApiClient? client,
    });

typedef MountedReplacementProbe =
    Future<List<ActressPlayCandidate>> Function(String avId);

typedef MountedPlayHandler =
    void Function(DramaDetail detail, int initialIndex);

/// 封面图（挂载库两页共用）：网络图＋占位；加载失败经
/// [onLoadError] 回报（详情页据此触发封面替换）。
class MountedCoverImage extends StatelessWidget {
  const MountedCoverImage({
    super.key,
    required this.url,
    this.onLoadError,
    this.iconSize = 30,
  });

  final String url;
  final VoidCallback? onLoadError;
  final double iconSize;

  Widget _placeholder(BuildContext context) => Container(
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    alignment: Alignment.center,
    child: Icon(
      Icons.movie_outlined,
      size: iconSize,
      color: Theme.of(context).colorScheme.outline,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return _placeholder(context);
    // JavDB 图床的字节带加密、普通网络图组件解不出：走字
    // 节通道组件（自带解密与占位）。其余图床走网络图，失
    // 败经回调回报（详情页据此换站点海报）。
    if (trimmed.contains('jdbstatic.com')) {
      return JavdbImage(url: trimmed);
    }
    return Image.network(
      trimmed,
      fit: BoxFit.cover,
      errorBuilder: (context, error, stack) {
        onLoadError?.call();
        return _placeholder(context);
      },
      loadingBuilder: (context, child, progress) =>
          progress == null ? child : _placeholder(context),
    );
  }
}

class MountedLibraryDetailPage extends StatefulWidget {
  const MountedLibraryDetailPage({
    super.key,
    required this.mountPath,
    required this.mountName,
    required this.item,
    required this.repository,
    required this.store,
    this.overlayStore,
    this.javdbClientFactory,
    this.codeMetaLoader,
    this.stillsLoader,
    this.replacementProbe,
    this.playProbe,
    this.magnetLauncher,
    this.onPlay,
    this.playerFactory,
    this.onOpenDbManage,
    this.refillService,
  });

  final String mountPath;
  final String mountName;
  final MountedLibraryItem item;
  final AppRepository repository;
  final LocalStore store;

  // —— 测试注入口（生产走默认接线） ——
  final MountedOverlayStore? overlayStore;
  final JavdbApiClient Function()? javdbClientFactory;
  final MountedCodeMetaLoader? codeMetaLoader;
  final MountedStillsLoader? stillsLoader;
  final MountedReplacementProbe? replacementProbe;
  final MountedPlayProbe? playProbe;
  final MagnetLineLauncher? magnetLauncher;
  final MountedPlayHandler? onPlay;

  /// 内嵌播放器/全屏借用页的播放器工厂（测试注入；生产
  /// 缺省走真 NativePlayer，与作品详情页同口径）。
  final NativePlayer Function()? playerFactory;

  /// 死域名续命提示的「去更换」动作（测试注入；生产缺省
  /// 推数据库管理页，用户在那页对这份库点「更换播放源码
  /// 链接」）。
  final VoidCallback? onOpenDbManage;

  /// 后台补线服务（测试注入；生产缺省走应用级单例——任
  /// 务不随本页销毁取消，补好落覆盖层并弹窗提醒）。
  final MountedLineRefillService? refillService;

  @override
  State<MountedLibraryDetailPage> createState() =>
      _MountedLibraryDetailPageState();
}

class _MountedLibraryDetailPageState extends State<MountedLibraryDetailPage> {
  MountedRowOverlay? _overlay;
  bool _playBusy = false;
  bool _magnetBusy = false;
  String _magnetStatus = '';

  /// 磁力边下边播会话（2026-12-21 用户令数据库磁力也要能
  /// 播放）：挂载库磁力集先本机 P2P 边下边播，离页停会话。
  MagnetP2pSession? _magnetP2pSession;
  Timer? _magnetP2pStatsTimer;
  bool _coverRepairStarted = false;
  String? _code;

  // —— 页内嵌播状态（2026-12-05 同查同改） ——
  /// 正在舞台里播的地址（已加工：带头线路经本地代理注册
  /// 成裸地址）；为空＝舞台还是海报态。
  String? _playingUrl;

  /// 正在播那条的原始地址（去广告包裹前）：包裹地址播报
  /// 错时同线回退原链重试，不判死本地线。
  String? _playingRawUrl;

  /// 正在播那一集的标识（历史条目的集键，与跳页时代
  /// pushPlayer 章节 itemId 同值＝集地址/候选集 id）。
  String? _playingEpisodeId;
  DramaDetail? _playingDetail;
  int _playingIndex = 0;

  /// 正在播的历史键（与跳页时代 pushPlayer 的 bookId 同
  /// 值：'actress:'＋DramaDetail 的 drama.id），旧历史与
  /// 续播点不因改内嵌而丢。
  String? _playingBookId;

  /// 本次起播的续播点（读历史算出；全屏回来时按回读刷新）。
  Duration? _resumePosition;

  /// 本轮手动点播里，播中报错的自动补线是否已经搜过一轮
  /// （搜过还全灭就不再重复搜，防循环；手动再点集重置）。
  bool _autoRefillDone = false;

  /// 补线进行中（状态行转圈＋防并发重复触发）。
  bool _refillBusy = false;

  /// 补线状态文案（补线中/已补上/补不到都上屏，不静默）。
  String _lineStatus = '';

  /// 本页按番号补到的候选线（按测速排序）：追加显示在原
  /// 线路行下面，用户能看见、能点播；自动起播先播最快的
  /// 一条，再报错按序换下一条。
  List<ActressPlayCandidate> _refillCandidates = const [];

  /// 补线候选里已经试播过的集键（候选集 id），换下一条
  /// 时跳过试过的。
  final Set<String> _refillPlayedKeys = <String>{};

  /// 本页会话内的补线单飞期约：同一页里重复触发（开页全
  /// 线判死、点集判死、播中报错）共用一场，不重复搜。
  Future<bool>? _refillFlight;

  /// 本页是否正盯着服务里的一场补线（销毁时交还，任务
  /// 本身不取消）。
  bool _serviceWatched = false;

  /// 剧场模式（点播同款）：舞台放大，详情压到下方。
  bool _theater = false;
  final ScrollController _scroll = ScrollController();

  MountedLineRefillService get _refillService =>
      widget.refillService ?? MountedLineRefillService.instance;

  @override
  void dispose() {
    _magnetP2pStatsTimer?.cancel();
    final session = _magnetP2pSession;
    if (session != null) MagnetP2pEngine.instance.stop(session.handle);
    _scroll.dispose();
    if (_serviceWatched) {
      _refillService.unwatch(widget.mountPath, widget.item.rowKey);
    }
    super.dispose();
  }

  MountedOverlayStore get _overlayStore =>
      widget.overlayStore ?? MountedOverlayStore.instance;

  MountedLibraryItem get _item => widget.item.withOverlay(_overlay);
  String get _title => _item.displayTitle;
  String get _cover => _item.displayCover;
  List<MountedPlayEpisode> get _episodes => _item.episodes;

  @override
  void initState() {
    super.initState();
    _overlay = widget.item.overlay;
    _code = _resolveCode(_overlay);
    unawaited(_boot());
  }

  Future<void> _boot() async {
    if (_overlay == null) {
      final stored = await _overlayStore.read(
        widget.mountPath,
        widget.item.rowKey,
      );
      if (!mounted) return;
      if (stored != null) {
        setState(() {
          _overlay = stored;
          _code = _resolveCode(stored);
        });
      }
    }
    await _enrich();
    unawaited(_checkAllLinesDead());
  }

  /// 开页全线判死检查（后台，不挡页面）：在线线路逐条探
  /// 活，全部拿到「死」的实证（验不出不算）才触发后台补
  /// 线——用户什么都不点、光打开页面，死库也会自己在后
  /// 台修。探活走点集同源的 playProbe 接缝。
  Future<void> _checkAllLinesDead() async {
    final urlEpisodes = [
      for (final episode in _episodes)
        if (!episode.isMagnet) episode,
    ];
    if (urlEpisodes.isEmpty) return;
    final probe = widget.playProbe ?? defaultMountedPlayProbe;
    List<bool?> verdicts;
    try {
      verdicts = await Future.wait([
        for (final episode in urlEpisodes) probe(episode.url),
      ]);
    } catch (_) {
      return;
    }
    if (!mounted) return;
    if (verdicts.every((verdict) => verdict == false)) {
      _autoRefillDone = true;
      _setLineStatus('这部作品的线路都播不了，已在后台按番号补线，补好会提醒你');
      unawaited(_refillLines());
    }
  }

  String? _resolveCode(MountedRowOverlay? overlay) {
    final fromOverlay = overlay?.code.trim() ?? '';
    if (fromOverlay.isNotEmpty) return fromOverlay;
    final item = widget.item;
    return extractAvId(title: item.title, id: item.code, sourceId: item.code) ??
        extractAvId(title: overlay?.title ?? '', id: '', sourceId: '');
  }

  JavdbApiClient _client() =>
      widget.javdbClientFactory?.call() ?? JavdbApiClient();

  Future<CodeMeta?> _loadCodeMeta({
    required String title,
    required String sourceId,
  }) {
    final injected = widget.codeMetaLoader;
    if (injected != null) {
      return injected(
        dramaId: 'mounted:${widget.item.rowKey}',
        title: title,
        sourceId: sourceId,
      );
    }
    return loadCodeMetaForDrama(
      dramaId: 'mounted:${widget.item.rowKey}',
      title: title,
      sourceId: sourceId,
      dbCastLoader: (_) async => emptyDbCodeCast,
    );
  }

  // —— 按需补全：只补缺/坏且未查结的字段 ——

  Future<void> _enrich() async {
    final item = widget.item;
    var overlay = _overlay ?? const MountedRowOverlay();
    final settled = {...overlay.settled};
    var dirty = false;
    void mark(String field) {
      if (settled.add(field)) dirty = true;
    }

    final code = _code;
    final titleBroken =
        overlay.title == null && mountedTitleLooksBroken(item.title);
    final coverBroken =
        overlay.cover == null && mountedCoverLooksBroken(item.cover);
    final needJavdb =
        titleBroken ||
        coverBroken ||
        !settled.contains('date') ||
        !settled.contains('score') ||
        !settled.contains('tags') ||
        !settled.contains('stills') ||
        !settled.contains('extra') ||
        !settled.contains('cast');

    if (needJavdb) {
      final client = _client();
      final hit = await _findJavdbMovie(client, code, item.title);
      if (hit != null) {
        JavdbMovieExtra? extra;
        try {
          extra = await client.movieExtra(hit.id);
        } catch (_) {
          extra = null;
        }
        if (titleBroken) {
          final siteTitle = hit.title.trim();
          if (siteTitle.isNotEmpty && !mountedTitleLooksBroken(siteTitle)) {
            overlay = overlay.copyWith(title: siteTitle);
            dirty = true;
          }
        }
        if (coverBroken) {
          var poster = hit.coverUrl.trim();
          final extraPoster = (extra?.poster ?? '').trim();
          if (extraPoster.isNotEmpty) poster = extraPoster;
          if (poster.isNotEmpty && !mountedCoverLooksBroken(poster)) {
            overlay = overlay.copyWith(cover: poster);
            dirty = true;
          }
        }
        if (!settled.contains('date')) {
          if (hit.releaseDate.trim().isNotEmpty) {
            overlay = overlay.copyWith(dateText: hit.releaseDate.trim());
            dirty = true;
          }
          mark('date');
        }
        if (extra != null) {
          if (!settled.contains('score')) {
            final score = extra.score.trim();
            if (score.isNotEmpty) {
              overlay = overlay.copyWith(
                scoreText: extra.scoreCount > 0
                    ? '评分 $score（共 ${extra.scoreCount} 人评分）'
                    : '评分 $score',
              );
              dirty = true;
            }
            mark('score');
          }
          if (!settled.contains('tags')) {
            if (extra.tags.isNotEmpty) {
              overlay = overlay.copyWith(tags: extra.tags);
              dirty = true;
            }
            mark('tags');
          }
          if (!settled.contains('extra')) {
            if (extra.extraInfo.isNotEmpty) {
              overlay = overlay.copyWith(extraInfo: extra.extraInfo);
              dirty = true;
            }
            mark('extra');
          }
          if (!settled.contains('stills')) {
            final stills = <String>{
              ...extra.stills,
              ...hit.previewImages,
            }.where((url) => url.trim().isNotEmpty).toList();
            if (stills.isNotEmpty) {
              overlay = overlay.copyWith(stills: stills);
              dirty = true;
            }
            mark('stills');
          }
          if (!settled.contains('cast') && extra.actors.isNotEmpty) {
            overlay = overlay.copyWith(
              cast: [
                for (final actor in extra.actors)
                  (name: actor.name, avatar: actor.avatarUrl),
              ],
            );
            dirty = true;
            mark('cast');
          }
        }
      }
    }

    // JavDB 已补到的先上屏：后面元数据链慢/卡住时不许把已
    // 补到的标题/演员/评分一起扣住不显示。
    if (dirty && mounted) {
      setState(() {
        _overlay = overlay.copyWith(settled: settled);
        _code = _resolveCode(overlay);
      });
    }

    // 演员主链（与演员库/播放页补全同一套 CodeMeta 链，演
    // 员库已导入库不参与：dbCastLoader 传空实现）。
    if (!settled.contains('cast')) {
      CodeMeta? meta;
      try {
        meta = await _loadCodeMeta(
          title: overlay.title ?? item.title,
          sourceId: code ?? '',
        );
      } catch (_) {
        meta = null;
      }
      if (meta != null) {
        final cast = <({String name, String avatar})>[
          for (var i = 0; i < meta.female.length; i++)
            (
              name: meta.female[i],
              avatar: i < meta.femaleAvatars.length
                  ? meta.femaleAvatars[i]
                  : '',
            ),
          for (var i = 0; i < meta.male.length; i++)
            (
              name: meta.male[i],
              avatar: i < meta.maleAvatars.length ? meta.maleAvatars[i] : '',
            ),
        ];
        if (cast.isNotEmpty) {
          overlay = overlay.copyWith(cast: cast);
          dirty = true;
        }
        mark('cast');
        if (!settled.contains('date') && meta.year != null) {
          overlay = overlay.copyWith(dateText: '${meta.year}');
          dirty = true;
          mark('date');
        }
        if (!settled.contains('extra')) {
          final rows = <(String, String)>[
            if (meta.director.trim().isNotEmpty) ('导演', meta.director.trim()),
            if (meta.maker.trim().isNotEmpty) ('片商', meta.maker.trim()),
          ];
          if (rows.isNotEmpty) {
            overlay = overlay.copyWith(extraInfo: rows);
            dirty = true;
          }
          mark('extra');
        }
      }
    }

    // 剧照补链（JavDB 详情页剧照，与详情页补全同一函数）。
    if (!settled.contains('stills') && code != null) {
      List<String> stills = const [];
      try {
        final injected = widget.stillsLoader;
        stills = injected != null
            ? await injected(code: code, client: _client())
            : await actressJavdbStillsSupplement(
                current: const [],
                code: code,
                client: _client(),
              );
      } catch (_) {
        stills = const [];
      }
      if (stills.isNotEmpty) {
        overlay = overlay.copyWith(stills: stills);
        dirty = true;
        mark('stills');
      }
    }

    if (dirty) {
      overlay = overlay.copyWith(settled: settled);
      await _overlayStore.write(widget.mountPath, widget.item.rowKey, overlay);
      if (!mounted) return;
      setState(() {
        _overlay = overlay;
        _code = _resolveCode(overlay);
      });
    }
  }

  /// 站点认亲：有番号按番号搜＋番号重合认亲；无番号按标题
  /// 搜＋标题归一等值/包含认亲（保守，宁缺勿错认）。
  Future<JavdbMovie?> _findJavdbMovie(
    JavdbApiClient client,
    String? code,
    String dbTitle,
  ) async {
    try {
      if (code != null && code.isNotEmpty) {
        final movies = await client.searchMovies(code);
        for (final movie in movies) {
          if (avCodeKeysOverlap(movie.number, code)) return movie;
        }
        return null;
      }
      final query = dbTitle.trim();
      if (query.isEmpty || mountedTitleLooksBroken(query)) return null;
      final movies = await client.searchMovies(query);
      final wanted = _normalizeForMatch(query);
      for (final movie in movies) {
        final got = _normalizeForMatch(movie.title);
        if (got.isEmpty) continue;
        if (got == wanted ||
            (wanted.length >= 8 &&
                (got.contains(wanted) || wanted.contains(got)))) {
          return movie;
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static String _normalizeForMatch(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]+'), '');

  /// 封面字段看着没坏、但图真加载失败时走这里：按番号/标
  /// 题去 JavDB 取海报替换（只跑一次，修过的不再折腾）。
  void _onCoverLoadError() {
    if (_coverRepairStarted || !mounted) return;
    if ((_overlay?.cover ?? '').isNotEmpty) return;
    _coverRepairStarted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_repairCoverFromSite());
    });
  }

  Future<void> _repairCoverFromSite() async {
    final client = _client();
    final hit = await _findJavdbMovie(client, _code, widget.item.title);
    if (hit == null) return;
    var poster = hit.coverUrl.trim();
    try {
      final extra = await client.movieExtra(hit.id);
      if (extra.poster.trim().isNotEmpty) {
        poster = extra.poster.trim();
      }
    } catch (_) {
      // 海报取不到就用搜索命中的封面。
    }
    if (poster.isEmpty || mountedCoverLooksBroken(poster)) return;
    final overlay = (_overlay ?? const MountedRowOverlay()).copyWith(
      cover: poster,
    );
    await _overlayStore.write(widget.mountPath, widget.item.rowKey, overlay);
    if (!mounted) return;
    setState(() => _overlay = overlay);
  }

  // —— 播放 ——

  /// 起播分发：测试注入了 onPlay 就走注入（旧测试缝）；
  /// 生产走页内嵌播——不再 push 独立播放页（2026-12-05
  /// 同查同改：挂载作品与演员库作品详情页同一内嵌口径）。
  void _dispatchPlay(DramaDetail detail, int initialIndex) {
    final handler = widget.onPlay;
    if (handler != null) {
      handler(detail, initialIndex);
      return;
    }
    unawaited(_startInline(detail, initialIndex));
  }

  /// 页内起播：经仓储 resolve 取可播地址（挂载集是直链、
  /// 直接回；候选集同理），带请求头的先经本地代理注册成
  /// 裸地址再递内嵌播放器（与作品详情页同一加工口径）。
  Future<void> _startInline(DramaDetail detail, int initialIndex) async {
    final episodes = detail.episodes;
    if (episodes.isEmpty) return;
    final index = initialIndex.clamp(0, episodes.length - 1);
    final episode = episodes[index];
    final PlaybackPlan plan;
    try {
      plan = await widget.repository.resolve(detail.drama, episode);
    } catch (_) {
      if (mounted) _snack('这条链接暂时取不到播放地址，请稍后再试');
      return;
    }
    if (!mounted) return;
    var url = await FixAdService.instance.applyToUrl(
      plan.url,
      plan.headers,
      prewarmFirst: true,
    );
    if (url == plan.url && plan.headers.isNotEmpty) {
      url = await LocalMediaProxy.instance.register(
        targetUrl: plan.url,
        headers: plan.headers,
      );
    }
    if (!mounted) return;
    // 记忆播放：bookId 与跳页时代 pushPlayer 同键
    // （'actress:'＋drama.id），旧历史/续播不丢；续播点按
    // 统一判定读历史算（看完/开头几秒不续）。原同步口
    // resumeStartForScope 恒回 0、从来不是真续播源（真源
    // 一直是 PlayerHistory），改内嵌后直接读真源。
    final bookId = 'actress:${detail.drama.id}';
    Duration? resume;
    try {
      final saved = await PlayerHistory(LibraryStore.instance).load(bookId);
      resume = PlaybackResume.resumePositionFromEntry(saved);
    } catch (_) {
      // 历史读不到不挡起播：从头播。
    }
    if (!mounted) return;
    setState(() {
      _playingBookId = bookId;
      _playingDetail = detail;
      _playingIndex = index;
      _playingEpisodeId = episode.id;
      _playingUrl = url;
      _playingRawUrl = plan.url;
      _resumePosition = resume;
    });
  }

  /// 内嵌播放进度回写历史（字段形与作品详情页的内嵌回写
  /// 一致）：退页再进、或全屏借用页回来，都按这条续播。
  void _saveInlineProgress(Duration position, Duration duration) {
    final bookId = _playingBookId;
    final episodeId = _playingEpisodeId;
    if (bookId == null || episodeId == null) return;
    final positionMs = position.inMilliseconds;
    final durationMs = duration.inMilliseconds > 0
        ? duration.inMilliseconds
        : positionMs;
    unawaited(
      PlayerHistory(LibraryStore.instance).save({
        'id': bookId,
        'kind': 'video',
        'title': _title,
        'bookId': bookId,
        'seriesId': bookId,
        'episodeId': episodeId,
        'chapterId': episodeId,
        'episode': 0,
        'progress': durationMs > 0 ? positionMs / durationMs : 0.0,
        'position': positionMs / 1000,
        'duration': durationMs / 1000,
        'maxScroll': durationMs / 1000,
        'cover': _cover,
        // 挂载库是本地线路：随历史保存，不与在线/网盘串。
        ...PlayRouteRecord.of(
          routeId: 'local-mounted',
          label: '本地库',
        ).toFields(),
        'time': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  /// 全屏（内嵌播放器上的主动动作）：先收掉内嵌面，借整
  /// 页播放器从当前进度续播；退出按历史回读位置回舞台续
  /// 播——与作品详情页 _openFullscreenPlayer 同法。
  Future<void> _openFullscreenPlayer(Duration position) async {
    final url = _playingUrl;
    final bookId = _playingBookId;
    final episodeId = _playingEpisodeId;
    if (url == null || bookId == null) return;
    setState(() => _playingUrl = null);
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => KernelPlayerPage(
          bookId: bookId,
          kind: 'video',
          title: _title,
          cover: _cover,
          // 全屏带全部候选集作备选线路（2026-12-20 线路失效
          // 自动切换）：当前线失效播放页自动切下一条续播。
          eps: [
            for (var i = 0; i < (_playingDetail?.episodes.length ?? 0); i++)
              Chapter(
                itemId: '线路${i + 1}\u0001${_playingDetail!.episodes[i].id}',
                title: _playingDetail!.episodes[i].title,
                volumeName: '',
              ),
            if ((_playingDetail?.episodes.length ?? 0) == 0)
              Chapter(
                itemId: episodeId ?? bookId,
                title: _title,
                volumeName: '',
              ),
          ],
          startIndex: _playingIndex,
          startPosition: position,
          openFullScreen: true,
          // 借来的全屏页：退出全屏直接退页，回本页恢复内嵌续播。
          popOnFullscreenExit: true,
          shortSeries: false,
          contentLoader: (chapter) async {
            final detail = _playingDetail;
            if (detail == null) return {'video_url': url, 'key_hex': ''};
            final id = chapter.itemId.split('\u0001').last;
            final episode = detail.episodes
                .where((row) => row.id == id)
                .firstOrNull;
            if (episode == null) return {'video_url': url, 'key_hex': ''};
            if (episode.id == episodeId) {
              return {'video_url': url, 'key_hex': ''};
            }
            final plan = await widget.repository.resolve(detail.drama, episode);
            // 换线带原线路 Referer/Cookie/UA 头经本地代理
            // （同内嵌口径），不裸链直连触发机器人拦截。
            var prepared = await FixAdService.instance.applyToUrl(
              plan.url,
              plan.headers,
            );
            if (prepared == plan.url && plan.headers.isNotEmpty) {
              prepared = await LocalMediaProxy.instance.register(
                targetUrl: plan.url,
                headers: plan.headers,
              );
            }
            return {
              'video_url': prepared,
              'key_hex': '',
              if (plan.headers.isNotEmpty) 'headers': plan.headers,
              'original_url': plan.url,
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
        back = PlaybackResume.resumePositionFromEntry(saved) ?? Duration.zero;
      }
    } catch (_) {
      // 历史读不到就按进全屏前的位置续。
    }
    if (!mounted) return;
    setState(() {
      _playingUrl = url;
      _resumePosition = back;
    });
  }

  /// 页内起播后真报错（起播前探活判不死的线靠这条兜）：
  /// 先在已补到的候选里换下一条没试过的；没有候选就自动
  /// 按番号补线一轮；都试完还播不了，状态行如实说明并保
  /// 留原线路。全程状态上屏，不再静默吞掉（2026-12-05
  /// 真机实报：死线报错后只剩「重试这条线路」、没有自动
  /// 补——就是这条链此前把结果丢弃了）。
  void _onInlinePlaybackError(String message) {
    if (!mounted) return;
    // 内嵌 fixad 终端兜底：包裹地址播报错先同线回退原始
    // 直链（带广告但能播），不判死本地线去补在线线。
    final raw = _playingRawUrl;
    if (raw != null &&
        raw != _playingUrl &&
        FixAdService.instance.noteWrappedFailed(_playingUrl)) {
      setState(() => _playingUrl = raw);
      return;
    }
    final next = _nextUnplayedCandidate();
    if (next != null) {
      _refillPlayedKeys.add(_candidateKey(next));
      _setLineStatus('这条线路也播不了，换下一条新线路…');
      _dispatchPlay(next.detail, next.episodeIndex);
      return;
    }
    if (_autoRefillDone) {
      _setLineStatus('找到的新线路也播不了，原线路保留在下面，可以稍后重试');
      return;
    }
    _autoRefillDone = true;
    unawaited(_refillLines(failedUrl: _playingEpisodeId));
  }

  void _setLineStatus(String text) {
    if (!mounted) return;
    setState(() => _lineStatus = text);
  }

  /// 候选的试播键：取它将播那一集的 id（与挂载集的集键
  /// 同口径＝集地址/候选集 id）。
  String _candidateKey(ActressPlayCandidate candidate) {
    final episodes = candidate.detail.episodes;
    if (episodes.isEmpty) return '';
    final index = candidate.episodeIndex.clamp(0, episodes.length - 1);
    return episodes[index].id;
  }

  ActressPlayCandidate? _nextUnplayedCandidate() {
    for (final candidate in _refillCandidates) {
      final key = _candidateKey(candidate);
      if (key.isNotEmpty && !_refillPlayedKeys.contains(key)) {
        return candidate;
      }
    }
    return null;
  }

  /// 补线候选行的标题：候选将播那一集的集名，空回「正片」。
  String _refillRowTitle(ActressPlayCandidate candidate) {
    final episodes = candidate.detail.episodes;
    if (episodes.isEmpty) return '正片';
    final index = candidate.episodeIndex.clamp(0, episodes.length - 1);
    final title = episodes[index].title.trim();
    return title.isEmpty ? '正片' : title;
  }

  /// 点补线候选行：直接播这条候选（记入已试播，播中再报
  /// 错时自动换下一条）。
  void _playCandidate(ActressPlayCandidate candidate) {
    _refillPlayedKeys.add(_candidateKey(candidate));
    _dispatchPlay(candidate.detail, candidate.episodeIndex);
  }

  DramaDetail _episodesDetail(List<MountedPlayEpisode> urlEpisodes) {
    final code = _code;
    return DramaDetail(
      Drama(
        id: 'mounted:${widget.mountPath}|${widget.item.rowKey}',
        source: 'mounted',
        sourceId: widget.item.rowKey,
        title: _title,
        cover: _cover,
        category: widget.item.category,
        tags: [if (code != null && code.isNotEmpty) code],
      ),
      [
        for (var i = 0; i < urlEpisodes.length; i++)
          Episode({
            'id': urlEpisodes[i].url,
            'title': urlEpisodes[i].displayName,
            'direct': true,
          }, i + 1),
      ],
    );
  }

  Future<void> _playEpisode(int index) async {
    final episodes = _episodes;
    if (index < 0 || index >= episodes.length || _playBusy) return;
    // 手动点集：页内报错的自动补线额度重置（自动补线自己
    // 触发的那次起播不经这里，不会重置、防循环成立）。
    _autoRefillDone = false;
    final episode = episodes[index];
    if (episode.isMagnet) {
      await _playMagnet();
      return;
    }
    setState(() => _playBusy = true);
    try {
      final probe = widget.playProbe ?? defaultMountedPlayProbe;
      final verdict = await probe(episode.url);
      if (!mounted) return;
      if (verdict == false) {
        final replaced = await _refillLines(failedUrl: episode.url);
        if (!mounted) return;
        if (!replaced) {
          _snack(
            _code == null
                ? '这条播放链接已经失效，这部作品没有番号，没法去站点找新链接'
                : '这条播放链接已经失效，站点那边也没找到新链接',
          );
        }
        return;
      }
      final urlEpisodes = [
        for (final row in _episodes)
          if (!row.isMagnet) row,
      ];
      final urlIndex = urlEpisodes.indexOf(episode);
      _dispatchPlay(_episodesDetail(urlEpisodes), urlIndex < 0 ? 0 : urlIndex);
    } finally {
      if (mounted) setState(() => _playBusy = false);
    }
  }

  /// 按番号补线（本页会话单飞）：生产走后台补线服务
  /// （任务不随本页销毁取消、补好落覆盖层、补成弹窗提
  /// 醒）；本页还活着时把结果应用到本页——候选全部落线
  /// 路行、最快的一条自动起播，并记「已提醒」（用户亲见
  /// 补好，不再弹窗）。测试注入 replacementProbe 时走直
  /// 查路径（同口径应用，落盘在本页写覆盖层）。
  Future<bool> _refillLines({String? failedUrl}) {
    final existing = _refillFlight;
    if (existing != null) return existing;
    final flight = _refillLinesRun(failedUrl: failedUrl);
    _refillFlight = flight;
    return flight;
  }

  Future<bool> _refillLinesRun({String? failedUrl}) async {
    final code = _code;
    if (code == null || code.isEmpty) {
      _setLineStatus('这部作品没有番号，没法按番号在线找新线路');
      return false;
    }
    setState(() {
      _refillBusy = true;
      _lineStatus = '正在后台按番号 $code 补线，你可以先离开，补好会提醒你';
    });
    List<ActressPlayCandidate> candidates;
    var viaService = false;
    if (widget.replacementProbe != null) {
      try {
        candidates = await widget.replacementProbe!(code);
      } catch (_) {
        candidates = const [];
      }
    } else {
      _serviceWatched = true;
      final outcome = await _refillService.enqueue(
        mountPath: widget.mountPath,
        mountName: widget.mountName,
        item: widget.item,
        code: code,
        failedUrl: failedUrl,
        watched: true,
      );
      candidates = outcome?.candidates ?? const [];
      viaService = outcome != null;
      if (outcome != null && outcome.success) {
        // 本页亲见补好＝用户已知情：落已提醒标记，别再弹。
        unawaited(
          _refillService.markNoticeDone(widget.mountPath, widget.item.rowKey),
        );
      }
    }
    if (!mounted) return candidates.isNotEmpty;
    final sorted = [...candidates]
      ..sort((a, b) => (a.probeMs ?? 1 << 30).compareTo(b.probeMs ?? 1 << 30));
    setState(() {
      _refillBusy = false;
      _refillCandidates = sorted;
    });
    if (sorted.isEmpty) {
      _setLineStatus('在线也没找到能播的新线路，原线路保留在下面，可以重试或稍后再来');
      return false;
    }
    final best = sorted.first;
    if (!viaService) {
      // 直查路径（测试缝）：落盘在本页——赢家整组是直链
      // 才写覆盖层（py 蜘蛛 id 不许混进覆盖层喂坏下次）。
      final newEpisodes = [
        for (final episode in best.detail.episodes)
          MountedPlayEpisode(
            name: episode.title,
            url: episode.id,
            sourceLabel: best.detail.drama.source,
          ),
      ].where((episode) => episode.url.trim().isNotEmpty).toList();
      final allDirect =
          newEpisodes.isNotEmpty &&
          newEpisodes.every(
            (episode) =>
                episode.url.startsWith('http://') ||
                episode.url.startsWith('https://'),
          );
      if (allDirect) {
        final overlay = (_overlay ?? const MountedRowOverlay()).copyWith(
          playEpisodes: newEpisodes,
          code: code,
        );
        await _overlayStore.write(
          widget.mountPath,
          widget.item.rowKey,
          overlay,
        );
        if (mounted) setState(() => _overlay = overlay);
      }
    } else {
      // 服务已落盘（或退内存缓存）：把覆盖层最新账读回来
      // 叠到本页，下次点集直接走新线。
      try {
        final fresh = await _overlayStore.read(
          widget.mountPath,
          widget.item.rowKey,
        );
        if (mounted && fresh != null) setState(() => _overlay = fresh);
      } catch (_) {
        // 读不回不挡起播：候选行里照样能点、能播。
      }
    }
    if (!mounted) return true;
    _refillPlayedKeys.add(_candidateKey(best));
    _setLineStatus(
      '已按番号找到 ${sorted.length} 条新线路，正在播最快的一条'
      '（${best.detail.drama.source}），其余在下面「在线补线」里',
    );
    _dispatchPlay(best.detail, best.episodeIndex);
    return true;
  }

  Future<void> _playMagnet() async {
    if (_magnetBusy) return;
    _autoRefillDone = false;
    final magnets = [
      for (final episode in _episodes)
        if (episode.isMagnet) episode.url,
    ];
    if (magnets.isEmpty) return;
    setState(() {
      _magnetBusy = true;
      _magnetStatus = '正在准备磁力播放…';
    });
    // 磁力边下边播第一路（2026-12-21 用户令）：引擎在就先
    // 本机 P2P 边下边播，不必登 115；逐条试、全失败才回落
    // 115 离线链。测试注入假启动器时不走引擎。
    if (widget.magnetLauncher == null && MagnetP2pEngine.instance.available) {
      try {
        for (final magnet in magnets) {
          if (mounted) {
            setState(() => _magnetStatus = '正在连接磁力边下边播…');
          }
          final result = await MagnetP2pEngine.instance.start(magnet);
          final session = result.session;
          if (session == null) continue;
          if (!mounted) {
            MagnetP2pEngine.instance.stop(session.handle);
            return;
          }
          _magnetP2pSession = session;
          _dispatchPlay(
            DramaDetail(
              Drama(
                id: 'mounted-magnet-p2p:${widget.item.rowKey}',
                source: 'magnet-p2p',
                sourceId: widget.item.rowKey,
                title: _title,
                cover: _cover,
              ),
              [
                Episode({
                  'id': session.url,
                  'title': '磁力边下边播',
                  'direct': true,
                }, 1),
              ],
            ),
            0,
          );
          _magnetP2pStatsTimer?.cancel();
          _magnetP2pStatsTimer = Timer.periodic(const Duration(seconds: 2), (
            _,
          ) {
            if (!mounted || _magnetP2pSession?.handle != session.handle) {
              return;
            }
            final stats = MagnetP2pEngine.instance.stats(session.handle);
            if (stats == null) return;
            setState(() => _magnetStatus = magnetP2pStatusText(stats));
          });
          if (mounted) {
            setState(() {
              _magnetBusy = false;
              _magnetStatus = '磁力边下边播已开始，边下边看';
            });
          }
          return;
        }
      } catch (_) {
        // 引擎异常回落 115，不挡磁力播放。
      }
      if (!mounted) return;
      setState(() => _magnetStatus = '边下边播没连上，改走 115 离线…');
    }
    try {
      final launcher =
          widget.magnetLauncher ??
          MagnetLineLauncher(
            gateway: actressPan115GatewayOf(widget.repository),
          );
      final outcome = await launcher.play(
        code: _code ?? '',
        magnetUrls: magnets,
        onStatus: (status) {
          if (mounted) setState(() => _magnetStatus = status);
        },
      );
      if (!mounted) return;
      switch (outcome.kind) {
        case MagnetLineOutcomeKind.drive:
          final drive = outcome.driveOutcome;
          if (drive == null) {
            _snack('磁力暂时播不了，请稍后再试');
          } else {
            switch (drive.kind) {
              case MagnetPlayOutcomeKind.playable:
                _dispatchPlay(
                  DramaDetail(
                    Drama(
                      id: 'mounted-magnet:${widget.item.rowKey}',
                      source: 'pan115',
                      sourceId: widget.item.rowKey,
                      title: _title,
                      cover: _cover,
                    ),
                    [
                      Episode({
                        'id': drive.url,
                        'title': '正片',
                        'direct': true,
                        'headers': drive.headers,
                      }, 1),
                    ],
                  ),
                  0,
                );
              case MagnetPlayOutcomeKind.needsLogin:
                _snack('115 网盘还没登录：去「网盘」页登录 115 后再点磁力就能播');
              case MagnetPlayOutcomeKind.submitted:
              case MagnetPlayOutcomeKind.downloading:
              case MagnetPlayOutcomeKind.failed:
                _snack(drive.message);
            }
          }
        case MagnetLineOutcomeKind.failed:
          _snack(outcome.message);
      }
    } finally {
      if (mounted) {
        setState(() {
          _magnetBusy = false;
          _magnetStatus = '';
        });
      }
    }
  }

  /// 原库播放字段里带 who's 老域名（已停服）时，线路区给
  /// 续命提示。判据只读原字段：覆盖层换过线也不撤——库本
  /// 身没续命前，这份库的原始线路一直是死的。
  bool get _hasOldWhosDomain =>
      widget.item.rawPlay.contains('v-proxy.imgcaches.cc');

  /// 续命入口：去数据库管理，对这份库用「更换播放源码链
  /// 接」把老域名一键换成现行域名。播放层只提示、不偷改
  /// 域名（外来库只读口径不变）。
  void _openDbManage() {
    final injected = widget.onOpenDbManage;
    if (injected != null) {
      injected();
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const ActressDbManagePage()),
    );
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  // —— 界面 ——

  /// 第一条可点播（非磁力）集的下标；没有点播集（纯磁力
  /// 作品）回 -1、舞台不出播放键（磁力从集列表起）。
  int get _firstUrlEpisodeIndex {
    final episodes = _episodes;
    for (var i = 0; i < episodes.length; i++) {
      if (!episodes[i].isMagnet) return i;
    }
    return -1;
  }

  /// 海报/播放器舞台（钉顶，与作品详情页同式）：未起播是
  /// 封面（按海报框居中完整显示）＋正中播放键；起播后原
  /// 地换成内嵌播放器，播放就在本页里发生、不跳页。
  Widget _stage() {
    final playingUrl = _playingUrl;
    final screen = MediaQuery.sizeOf(context);
    final stageHeight = theaterStageHeight(
      screenWidth: screen.width,
      screenHeight: screen.height,
      theater: _theater,
    );
    return SizedBox(
      height: _theater ? stageHeight : null,
      child: AspectRatio(
        key: const ValueKey('mounted-stage'),
        aspectRatio: _theater ? screen.width / stageHeight : 16 / 9,
        child: playingUrl != null
            ? ActressInlinePlayer(
                key: ValueKey('mounted-inline-$_playingEpisodeId-$playingUrl'),
                url: playingUrl,
                poster: _cover,
                title: _code ?? _title,
                playerFactory: widget.playerFactory,
                onPlaybackError: _onInlinePlaybackError,
                onFullscreen: (position) =>
                    unawaited(_openFullscreenPlayer(position)),
                onProgressReport: _saveInlineProgress,
                onBack: () => Navigator.of(context).maybePop(),
                onOpenEpisodes: () {
                  if (_scroll.hasClients) {
                    _scroll.animateTo(
                      0,
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeOut,
                    );
                  }
                },
                onTheaterChanged: (theater) {
                  if (mounted && theater != _theater) {
                    setState(() => _theater = theater);
                  }
                },
                startPosition: _resumePosition,
              )
            : Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: Colors.black),
                  // 封面完整显示不裁不拉伸（点播同口径）。
                  Positioned.fill(
                    child: FittedBox(
                      fit: BoxFit.contain,
                      child: SizedBox(
                        width: 300,
                        height: 450,
                        child: MountedCoverImage(
                          url: _cover,
                          onLoadError: _onCoverLoadError,
                          iconSize: 44,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.black54, Colors.transparent],
                        ),
                      ),
                      padding: const EdgeInsets.fromLTRB(2, 0, 12, 10),
                      child: Row(
                        children: [
                          SizedBox.square(
                            dimension: 36,
                            child: IconButton(
                              key: const ValueKey('mounted-stage-back'),
                              tooltip: '返回',
                              onPressed: () => Navigator.of(context).maybePop(),
                              padding: EdgeInsets.zero,
                              icon: const Icon(
                                Icons.arrow_back_ios_new_rounded,
                                color: Colors.white,
                                size: 19,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              '挂载库 · ${widget.mountName}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_firstUrlEpisodeIndex >= 0)
                    Center(
                      child: Material(
                        color: Colors.black45,
                        shape: const CircleBorder(),
                        child: IconButton(
                          key: const ValueKey('mounted-stage-play'),
                          icon: const Icon(
                            Icons.play_arrow,
                            color: Colors.white,
                            size: 34,
                          ),
                          onPressed: _playBusy
                              ? null
                              : () => unawaited(
                                  _playEpisode(_firstUrlEpisodeIndex),
                                ),
                        ),
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final overlay = _overlay ?? const MountedRowOverlay();
    final episodes = _episodes;
    final code = _code;
    // 与点播详情统一（2026-12-19 用户令按照点播那边来）：
    // 深色魔蚁版式——整页背景图+渐变罩、钉顶播放器（顶栏
    // 返回在播放器里）、海报+标题头区、站源卡、选集。不再
    // 是浅色 AppBar+列表的另一套样子。
    return Theme(
      data: Theme.of(context).copyWith(brightness: Brightness.dark),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            // 整页背景（点播 MoyiDetailBackground 同式：黑底+
            // 背景图 cover 顶对齐+中性渐变罩；这里用普通网络
            // 图不用缓存图组件，免缓存管理器定时器挂测试/首帧）。
            const Positioned.fill(child: ColoredBox(color: Colors.black)),
            if (_cover.isNotEmpty)
              Positioned.fill(
                child: Image.network(
                  _cover,
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Color(0x59000000),
                      Color(0xCC000000),
                    ],
                    stops: [0, 0.45, 1],
                  ),
                ),
              ),
            ),
            SafeArea(
              child: Column(
                children: [
                  _stage(),
                  Expanded(
                    child: ListView(
                      controller: _scroll,
                      padding: const EdgeInsets.only(bottom: 32),
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: SizedBox(
                                      width: 92,
                                      height: 138,
                                      child: MountedCoverImage(
                                        url: _cover,
                                        onLoadError: _onCoverLoadError,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 14),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(_title, style: moyiTitleStyle),
                                        if (episodes.isNotEmpty) ...[
                                          const SizedBox(height: 6),
                                          Text(
                                            '共 ${episodes.length} 集',
                                            style: moyiGoldLineStyle,
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  if (widget.item.category.isNotEmpty)
                                    _chip(widget.item.category),
                                  if (code != null && code.isNotEmpty)
                                    _chip(code),
                                  const _MountedBadge(),
                                ],
                              ),
                              if (overlay.scoreText.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Text(overlay.scoreText),
                              ],
                              if (overlay.dateText.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text('上市时间：${overlay.dateText}'),
                              ],
                              const SizedBox(height: 12),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: moyiCardDecoration(radius: 12),
                                child: Text(
                                  '站源：  挂载库 · ${widget.mountName}（本地库）',
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                              const SizedBox(height: 16),
                              const Text(
                                '选集',
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (_lineStatus.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Row(
                                  key: const ValueKey('mounted-line-status'),
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (_refillBusy)
                                      const Padding(
                                        padding: EdgeInsets.only(
                                          top: 2,
                                          right: 8,
                                        ),
                                        child: SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        ),
                                      ),
                                    Expanded(
                                      child: Text(
                                        _lineStatus,
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.primary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              const SizedBox(height: 6),
                              if (episodes.isEmpty)
                                const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 8),
                                  child: Text('这个作品没有播放链接'),
                                )
                              else
                                for (var i = 0; i < episodes.length; i++)
                                  ListTile(
                                    key: ValueKey('mounted-episode-$i'),
                                    contentPadding: EdgeInsets.zero,
                                    leading: Icon(
                                      episodes[i].isMagnet
                                          ? Icons.link
                                          : Icons.play_circle_outline,
                                    ),
                                    title: Text(episodes[i].displayName),
                                    subtitle: episodes[i].isMagnet
                                        ? const Text('磁力播放（引擎直播 / 115 离线）')
                                        : (episodes[i].sourceLabel.isNotEmpty
                                              ? Text(episodes[i].sourceLabel)
                                              : null),
                                    trailing: (_playBusy || _magnetBusy)
                                        ? const SizedBox(
                                            width: 18,
                                            height: 18,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : null,
                                    onTap: () => unawaited(_playEpisode(i)),
                                  ),
                              if (_magnetStatus.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Text(_magnetStatus),
                                ),
                              if (_refillCandidates.isNotEmpty) ...[
                                const SizedBox(height: 14),
                                const Text(
                                  '在线补线（按番号找到）',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                for (
                                  var i = 0;
                                  i < _refillCandidates.length;
                                  i++
                                )
                                  ListTile(
                                    key: ValueKey('mounted-refill-$i'),
                                    contentPadding: EdgeInsets.zero,
                                    leading: const Icon(
                                      Icons.play_circle_outline,
                                    ),
                                    title: Text(
                                      _refillRowTitle(_refillCandidates[i]),
                                    ),
                                    subtitle: Text(
                                      '来源：${_refillCandidates[i].detail.drama.source}',
                                    ),
                                    onTap: () =>
                                        _playCandidate(_refillCandidates[i]),
                                  ),
                              ],
                              if (_hasOldWhosDomain) ...[
                                const SizedBox(height: 14),
                                Container(
                                  key: const ValueKey(
                                    'mounted-dead-domain-hint',
                                  ),
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        '这部作品的线路用的是 who\'s 老域名'
                                        '（v-proxy.imgcaches.cc），这个域名已经停了，'
                                        '原线路多半播不了。去数据库管理用「更换播放'
                                        '源码链接」，能把这份库里的老域名一键换成现'
                                        '行域名续命（只换这一个域名，别家线路不动）。',
                                        style: TextStyle(
                                          fontSize: 13,
                                          height: 1.45,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      TextButton(
                                        key: const ValueKey(
                                          'mounted-dead-domain-action',
                                        ),
                                        onPressed: _openDbManage,
                                        child: const Text('去更换播放源码链接'),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                              if (overlay.extraInfo.isNotEmpty) ...[
                                const SizedBox(height: 16),
                                for (final row in overlay.extraInfo)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 4),
                                    child: Text('${row.$1}：${row.$2}'),
                                  ),
                              ],
                              if (overlay.tags.isNotEmpty) ...[
                                const SizedBox(height: 16),
                                const Text(
                                  '标签',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final tag in overlay.tags) _chip(tag),
                                  ],
                                ),
                              ],
                              if (overlay.cast.isNotEmpty) ...[
                                const SizedBox(height: 20),
                                const Text(
                                  '演员',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                SizedBox(
                                  height: 92,
                                  child: ListView.separated(
                                    scrollDirection: Axis.horizontal,
                                    itemCount: overlay.cast.length,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(width: 12),
                                    itemBuilder: (context, index) {
                                      final person = overlay.cast[index];
                                      return SizedBox(
                                        width: 64,
                                        child: Column(
                                          children: [
                                            ClipOval(
                                              child: SizedBox(
                                                width: 56,
                                                height: 56,
                                                child: ActressAvatarImage(
                                                  name: person.name,
                                                  candidates: [person.avatar],
                                                  // 头像是站点链刚取回的现行地址，不再
                                                  // 按名查册（查册会碰女优库/名册那套，
                                                  // 挂载库与之分开）。
                                                  lookup: false,
                                                  placeholder: Container(
                                                    color: Theme.of(context)
                                                        .colorScheme
                                                        .surfaceContainerHighest,
                                                    alignment: Alignment.center,
                                                    child: const Icon(
                                                      Icons.person_outline,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(height: 6),
                                            Text(
                                              person.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontSize: 12,
                                              ),
                                            ),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ],
                              if (overlay.stills.isNotEmpty) ...[
                                const SizedBox(height: 20),
                                const Text(
                                  '剧照',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                GridView.builder(
                                  shrinkWrap: true,
                                  physics: const NeverScrollableScrollPhysics(),
                                  gridDelegate:
                                      const SliverGridDelegateWithFixedCrossAxisCount(
                                        crossAxisCount: 3,
                                        mainAxisSpacing: 6,
                                        crossAxisSpacing: 6,
                                        childAspectRatio: 4 / 3,
                                      ),
                                  itemCount: overlay.stills.length,
                                  itemBuilder: (context, index) =>
                                      JavdbImage(url: overlay.stills[index]),
                                ),
                              ],
                              if (overlay.synopsis.isNotEmpty) ...[
                                const SizedBox(height: 20),
                                const Text(
                                  '简介',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(overlay.synopsis),
                              ],
                              const SizedBox(height: 24),
                              Text(
                                '挂载库：分类、标题、封面、播放链接取自这个数据库，'
                                '其余信息打开时从站点补；哪样坏了才换哪样，好的不动。'
                                '播放就在本页里播，点全屏才进整页播放器。',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context).colorScheme.outline,
                                ),
                              ),
                            ],
                          ),
                        ),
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

  Widget _chip(String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: moyiCardDecoration(radius: 999),
    child: Text(text, style: const TextStyle(fontSize: 12)),
  );
}

class _MountedBadge extends StatelessWidget {
  const _MountedBadge();

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: moyiPurpleDeep,
      borderRadius: BorderRadius.circular(999),
    ),
    child: const Text('挂载库', style: TextStyle(fontSize: 12)),
  );
}
