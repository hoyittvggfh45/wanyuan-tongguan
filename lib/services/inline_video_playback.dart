// Note: 短剧 tab 的内联播放会话、播放器池复用策略，以及有意省略的能力 —
// 见 .agents/notes/implemented/feature/2026-09-20-inline-drama-playback.md

import 'dart:async';
import 'dart:io' show File;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../models/media_item.dart';
import '../widgets/player/player_video_layout.dart';
import 'api_client.dart';
import 'drama_download_store.dart';
import 'drama_mute_preferences.dart';
import 'episode_source_cache.dart';
import 'fair_memory.dart';
import 'hongguo_fallback.dart';
import 'library_store.dart';
import 'long_press_seek.dart';
import 'native_player.dart';
import 'playback_fallback.dart';
import 'playback_issue.dart';
import 'play_route_save.dart';
import 'playback_resume.dart';
import 'player_history.dart';
import 'player_menu_preferences.dart';
import 'player_panel_preferences.dart';
import 'player_preferences.dart';
import 'player_enhance.dart';
import 'player_pool.dart';
import 'screen_awake.dart';
import 'quality_memory.dart';
import 'user_facing_error.dart';

/// The inline playback session of one 短剧 feed page.
///
/// A session owns at most one [NativePlayer] at a time and never outlives its
/// page: [activate] invalidates the in-flight generation, releases the previous
/// player and waits for that release before creating the next one, so two
/// ExoPlayer instances can never be alive together. A late `create` from a
/// superseded activation is disposed instead of being adopted.
///
/// Progress is saved when a player is stopped or released, using the same
/// fields as the full page player (`player_page.dart`). On a fresh create
/// the saved position is restored too (see [PlaybackResume]): previously
/// only the episode index was resumed and every re-entry restarted the
/// episode from zero. Deliberately *not*
/// implemented in this round: 累计阅读时长/统计、诊断日志 — the inline feed
/// only starts, stops and remembers where the viewer was. 倍速（面板选档 +
/// 长按快进）与横滑 seek 已在会话内支持。
///
/// 完播连播（2026-11-29 补）：会话订 completedStream，按全局播放顺序
/// [PlayOrderMode]（与全页播放页同一口径，默认自动连播）推进——自动
/// 连播时切到同剧下一集，起播前已把下一集地址预解析进 [_sources] 缓存
/// （见 [_prefetchNextEpisode]），切集直接命中；单集循环回开头重播；
/// 最后一集或「播完暂停」停在完播态（[completed] 置真），不回跳第一集。
class InlineVideoPlayback {
  InlineVideoPlayback({
    this.directoryLoader,
    this.contentLoader,
    this.playerFactory,
    EpisodeSourceCache? sources,
    this.historyStore,
    PlayerPool? pool,
    this.firstFrameTimeout = const Duration(seconds: 15),
  }) : pool = pool ?? PlayerPool() {
    // 页内播放（点播详情/短剧/刷剧共用本会话）播放中顶住屏幕：
    // 此前只有整页播放页与短剧 feed 接了常亮，详情页内播不开全屏
    // 看一会就被系统自动锁屏黑屏（2027-01-01 群友补丁119反馈）。
    // 暂停/完播 playing 落 false 即释放，不挡系统锁屏。
    playing.addListener(_syncScreenAwake);
    // The address cache is page-local: it keeps {url,keyHex} for at most six
    // entries (current + next five) with a ten minute TTL and never
    // downloads media bytes.
    _sources =
        sources ??
        EpisodeSourceCache(
          loader: (chapter) async {
            // 自带核心（无站 loader）番茄取流失败走红果兜底，与 EXO
            // 整页同口径；站 loader 剧名重名会串台，不兜。
            if (contentLoader != null) {
              return EpisodeSource.fromResponse(await _content(chapter.itemId));
            }
            final index = _episodes.indexOf(chapter);
            return episodeSourceWithHongguoFallback(
              primary: () async =>
                  EpisodeSource.fromResponse(await _content(chapter.itemId)),
              seriesTitle: _active?.title ?? '',
              episodeIndex: index >= 0 ? index : (_activeIndex ?? 0),
            );
          },
        );
  }

  /// The page's shared player pool (`ShortPlayerSharePool`). A parked player is
  /// paused, not released, so swiping back resumes the same decoder
  /// (`gq3/b.java`, `jq3/x.java:4681-4690`).
  final PlayerPool pool;

  /// Test/tuning seams, mirroring the injectable seams of `PlayerPage`.
  final Future<List<List<Chapter>>> Function(String id, String tab)?
  directoryLoader;
  final Future<Map<String, dynamic>> Function(String itemId, String tab)?
  contentLoader;
  final NativePlayer Function()? playerFactory;
  final ReaderStore? historyStore;

  /// 首帧看门狗窗口（与整页播放页 FirstFrameDeadline 同口径
  /// 15 秒）；测试可注入短窗口。
  final Duration firstFrameTimeout;
  late final EpisodeSourceCache _sources;

  /// Texture of the current player, `null` while nothing is mounted.
  final ValueNotifier<int?> textureId = ValueNotifier<int?>(null);

  /// Whether the current player already produced a frame. `create` completing
  /// only means the texture and decoder were allocated.
  final ValueNotifier<bool> firstFrame = ValueNotifier<bool>(false);

  /// User-facing text of the last failure, `null` while the session is healthy.
  final ValueNotifier<String?> error = ValueNotifier<String?>(null);

  /// Playback was requested and the current episode has not completed.
  final ValueNotifier<bool> playing = ValueNotifier<bool>(false);

  final String _screenAwakeOwner = ScreenAwake.owner('inline-video');

  void _syncScreenAwake() =>
      unawaited(ScreenAwake.set(_screenAwakeOwner, playing.value));

  /// 当前集已播完且停在完播态：最后一集播完、或播放顺序是「播完暂停」
  /// 时置真。自动连播切集途中不置真；任何新激活、seek、恢复播放都会
  /// 清掉。宿主面（内嵌播放器）据此画明确的已播完呈现与重播入口。
  final ValueNotifier<bool> completed = ValueNotifier<bool>(false);

  /// Id of the drama this session is currently targeting. Set synchronously at
  /// the start of [activate], cleared by [release].
  final ValueNotifier<String?> activeId = ValueNotifier<String?>(null);

  /// Quarter turns the texture still needs (native rotation correction).
  final ValueNotifier<int> rotation = ValueNotifier<int>(0);

  /// Video pixel size of the current episode, `Size.zero` until the decoder
  /// reports one. The feed lays the texture out with the same contain rule as
  /// the full page player, so a landscape drama is not squeezed into a 9:16
  /// box; `PlayerVideoLayout` turns an unknown (0×0) size into that fallback.

  /// Playback position and duration of the current episode, for the card's
  /// seek bar (`cjt.xml`, 16dp tall).
  final ValueNotifier<Duration> position = ValueNotifier<Duration>(
    Duration.zero,
  );
  final ValueNotifier<Duration> duration = ValueNotifier<Duration>(
    Duration.zero,
  );

  /// Whether playback is muted.
  ///
  /// 官方信息流播放器的静音直接取会话态 `needMutePlay`（`tm3/b.java` 初始
  /// false；`holder/a.java:640 setIsMute(needMutePlay)`）——**出厂默认有声**，
  /// 只有用户开过「开启应用时默认静音」或在更多面板开「静音播放」才静音并
  /// 出现「取消静音」药丸（`mq3/c.java` + `bvf.xml`）。这里取同一默认，
  /// 冷启动静音由 [DramaMutePreferences] 决定（见 `_DramaPageState`）。
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  /// Playback rate. 面板倍速行选过的档位是会话级状态（换集由
  /// [_applyPlaybackPrefs] 重放），冷启动初值读 [PlayerPreferences] 的
  /// 全局播放配置——官方 jm3 倍速行写的也是全局配置，全页播放页读同一份。
  final ValueNotifier<double> rate = ValueNotifier<double>(1.0);

  /// True while the viewer holds an out-of-band long press. 「2倍速快进中」
  /// 提示必须挂这里而不是 `rate == 2`：更多面板也能选 2x，那不是快进中
  /// （官方 `cjx.xml` 的速度提示只属于按住期间的速度层）。
  final ValueNotifier<bool> boosting = ValueNotifier<bool>(false);

  /// 长按快进/快退屏显状态（左半屏快退、右半屏倍速快进），
  /// 只在按住期间非 null，松手/释放即清。屏显挂这里而不是
  /// [boosting]：快退不走倍速，也要出大图标+已退秒数。
  final ValueNotifier<LongPressSeekState?> longPressSeek =
      ValueNotifier<LongPressSeekState?>(null);

  final LongPressRewinder _rewinder = LongPressRewinder();

  /// itemId of the episode the session is decoding, null while nothing is
  /// mounted. 弹幕取数按 vid（CRIT-009 的时间轴也是每集一条），feed 页在
  /// 这个值变化时整池重灌；在集目录到达后才置值，所以它天然是「真正在
  /// 播的那一集」，与 [activeId]（剧目标，同步置位）不同。
  final ValueNotifier<String?> activeVid = ValueNotifier<String?>(null);

  /// The final seek target of the last seek（官方 `ON_SEEK_FINISH`）。拖动
  /// 进度条、换画质回跳都用它通知弹幕调度器清游标补数；值本身没有
  /// 「消费一次」的语义，页面侧按需要读取。
  final ValueNotifier<Duration> seeked = ValueNotifier<Duration>(Duration.zero);

  /// Video pixel size of the current episode, `Size.zero` until the decoder
  /// reports one. The feed lays the texture out with the same contain rule as
  /// the full page player, so a landscape drama is not squeezed into a 9:16
  /// box; `PlayerVideoLayout` turns an unknown (0×0) size into that fallback.
  final ValueNotifier<Size> videoSize = ValueNotifier<Size>(Size.zero);

  /// 本集是否为横版片源，`null` 表示还没判出来。
  ///
  /// 官方那颗横屏钮的显隐看数据层的 `saasVideoData.isVertical()`
  /// （`vk3/a.java:32`），换集后立刻成立。本地源数据没有这个字段，只能等
  /// 解码器报尺寸；但一旦报过就是确定的，不能因为换集时 [videoSize] 被重置
  /// 成 `Size.zero` 就退回「未知」——那正是「上划一集后钮就再也不出现」的
  /// 成因。所以结论在这里单独记一份，随集切换一起清空。
  final ValueNotifier<bool?> landscapeSource = ValueNotifier<bool?>(null);

  bool _muted = false;
  bool _coldStartMuteApplied = false;
  bool _coldStartRateApplied = false;
  double _rate = 1.0;
  bool _boosting = false;
  double _preBoostRate = 1.0;

  /// The tab a directory/content request must use. Only one activation runs at
  /// a time, so a single field is enough for the shared address cache loader.
  String _tab = '短剧';

  final Map<String, List<Chapter>> _directories = {};

  /// 入池那一刻每部剧正在播的目录与集号，键与 [PlayerPool] 一致。复用
  /// 出池时还原——否则 `_episodes`/`_activeIndex` 还停留在新激活的剧上，
  /// 之后一次进度持久化就会把别的剧的 episodeId 写进这部剧的历史。
  final Map<String, ({List<Chapter> episodes, int index})> _parkedPlayback = {};
  final List<StreamSubscription<dynamic>> _subs = [];
  Future<void> _releases = Future<void>.value();

  NativePlayer? _player;
  MediaItem? _active;
  List<Chapter> _episodes = const [];
  int? _activeIndex;
  int _generation = 0;

  /// 首帧看门狗：内嵌面此前没有——流卡在 buffering 不报错时
  /// 永远转圈，既不重取新链也不换档（整页播放页有
  /// FirstFrameDeadline + 静默阶梯，上游 player_page_recovery
  /// 亦有解码恢复）。到期未出首帧按失败走 [_fail] 的
  /// 重取→换档阶梯。
  late final FirstFrameDeadline _firstFrameDeadline = FirstFrameDeadline(
    timeout: firstFrameTimeout,
  );
  Timer? _firstFrameTimer;

  /// 已自动换档重试过的集（seriesId|itemId）：重取新链仍败后
  /// 换一条备选线路/档位再试一次，出首帧即清。
  final _variantRetried = <String>{};

  /// 换档重试要避开的坏地址（集键 -> url）：下一次 activate
  /// 解析出同址时改挑备选档，消费即清。
  final _pendingAvoidVariant = <String, String>{};
  bool _hasDisplayed = false;
  bool _wantsPlay = true;
  bool _playIssued = false;

  /// 本台播放器这一轮「播到结尾」是否已被 [_onPlaybackCompleted] 消费。
  /// 原生侧同一次完播可能重复上报，闩住防重复切集；新建播放器（每次
  /// [_subscribe]）、seek、resume 时复位，让「看完→回退→再看完」还能
  /// 再触发一次。
  bool _completionHandled = false;
  bool _disposed = false;

  /// 被杀广播刷盘注销函数：内联面此前没注册，播放中被系统杀
  /// 掉丢最近一段进度（整页播放器/阅读/听书/漫画都有）。
  void Function()? _unregisterFairMemoryFlush;
  bool _reusedFromPool = false;

  /// True while a player instance exists (playing or paused).
  bool get hasPlayer => _player != null;

  /// Whether the session intends to play once the current activation or
  /// resume finishes. A manual [pause] clears it; [resume] sets it again.
  bool get wantsPlay => _wantsPlay;

  /// True while an activation still intends to play but has not issued `play`
  /// yet: the player does not exist, is still being created, or exists but the
  /// activation has not reached its play step.
  ///
  /// A viewer who pauses the created player directly (the desktop chrome does
  /// exactly that) leaves [wantsPlay] true but has already been past the play
  /// step, so this is false for them.
  bool get awaitingPlayback => _wantsPlay && !_playIssued;

  /// Shared desktop transport; ownership remains with this session.
  NativePlayer? get player => _player;

  /// The drama this session targets, null before the first activation. The
  /// title/cover follow the feed item that started it（听书页与下载弹窗的
  /// 头部信息同源）。
  MediaItem? get activeSeries => _active;

  /// Directory of the playing drama, empty while nothing is mounted or the
  /// activation has not reached the directory yet. 听视频与离线缓存行的
  /// 数据源：列表非空才显示（与官方面板行同门）。
  List<Chapter> get episodes => _episodes;

  /// Index of the playing episode in [episodes], null while unknown.
  int? get activeEpisodeIndex => _activeIndex;

  /// The episode the session is decoding, null while unknown.
  Chapter? get activeEpisode {
    final index = _activeIndex;
    if (index == null || index < 0 || index >= _episodes.length) return null;
    return _episodes[index];
  }

  /// True while the current player is a decoder taken back out of [pool].
  ///
  /// A reused player already has its texture, its size and its position, so
  /// [activate] must not reset those notifiers or seek back to the start.
  bool get reusedFromPool => _reusedFromPool;

  PlayerHistory get _history =>
      PlayerHistory(historyStore ?? LibraryStore.instance);

  bool _current(int generation, [NativePlayer? player]) =>
      !_disposed &&
      generation == _generation &&
      (player == null || identical(player, _player));

  bool _playbackRequested(NativePlayer player) =>
      player.playing || (player.playWhenReady && !player.completed);

  Future<Map<String, dynamic>> _content(String itemId) {
    final loader = contentLoader;
    if (loader != null) return loader(itemId, _tab);
    return ApiClient.instance.content(itemId, tab: _tab, mode: 'stream');
  }

  /// The series directory, cached once per page session. A single-episode
  /// search result has no directory, so it falls back to its own item id.
  ///
  /// `tab` is a named parameter of the client, so it is passed by name: a tear
  /// off used positionally degrades to a `dynamic` call.
  Future<List<Chapter>> _episodesFor(
    String contentId,
    String tab,
    MediaItem series,
  ) async {
    final key = '$contentId|$tab';
    final cached = _directories[key];
    if (cached != null) return cached;
    final loader = directoryLoader;
    final volumes = loader != null
        ? await loader(contentId, tab)
        : await ApiClient.instance.directoryChapters(contentId, tab: tab);
    final List<List<Chapter>> resolved =
        volumes.isEmpty && series.episodeId != null
        ? [
            [
              Chapter(
                itemId: series.episodeId!,
                title: series.title,
                volumeName: '剧集',
              ),
            ],
          ]
        : volumes;
    final episodes = <Chapter>[for (final volume in resolved) ...volume];
    if (episodes.isNotEmpty) _directories[key] = episodes;
    return episodes;
  }

  /// Start [series] from its resume episode (or the first one).
  ///
  /// A drama that is still parked in [pool] is **reused**: its decoder, texture,
  /// video size and playback position all survive, so swiping back shows the
  /// paused frame immediately instead of rebuilding a player (official
  /// `gq3.b.a.f(playerKey)` / `jq3/x.java:1771`).
  ///
  /// Otherwise any earlier activation is invalidated first: its directory
  /// request, its `create` and its subscriptions can no longer touch this
  /// session, and the previous player is parked (not destroyed).
  ///
  /// [startEpisodeIndex] / [startPosition] come from the listen mode page's
  /// write-back（官方 `sync_progress_strategy_listen_mode`）: both are
  /// explicit overrides of the history resume, consumed only by the fresh
  /// create path — a caller that hands them in has just torn the session down,
  /// so the pool is empty by construction.
  Future<void> activate(
    MediaItem series, {
    int? startEpisodeIndex,
    Duration? startPosition,
  }) async {
    if (_disposed) return;
    _unregisterFairMemoryFlush ??= FairMemoryService.instance
        .registerFlushHandler(_persistProgress);
    final generation = ++_generation;
    final contentId = series.seriesId ?? series.id;
    final tab = series.kind == 'manju' ? '漫剧' : '短剧';
    // The drama being left still belongs to the old player, so its progress is
    // captured before the state below is replaced. Writes queue behind each
    // other per store, so the next read still sees this entry.
    final previous = _player;
    final previousId = _active == null ? null : _poolKey(_active!);
    if (previous != null) unawaited(_persistProgress());
    _tab = tab;
    _active = series;
    _hasDisplayed = false;
    _wantsPlay = true;
    _playIssued = false;
    _reusedFromPool = false;
    activeId.value = series.id;
    firstFrame.value = false;
    error.value = null;
    playing.value = false;
    completed.value = false;
    completed.value = false;
    // The previous player is parked rather than released when a new drama
    // takes over: that is what makes a swipe back instant. Its subscriptions
    // are dropped here so it stops driving this session's notifiers.
    _detachSubscriptions();
    _player = null;
    if (previous != null && previousId != null && previousId != contentId) {
      _parkWithState(previousId, previous);
    } else if (previous != null && previousId == contentId) {
      // Same drama re-activated (next episode / retry): the old decoder is
      // stale and is not parked. Its destruction has to join the [_releases]
      // chain — [switchVariant] and [_teardown] both do that, because "only
      // one native player alive at a time" is the contract [release]
      // documents. Disposing it on the side let the new decoder be created
      // while the old one was still tearing down: two native players briefly
      // coexisted, which surfaces as "playback failed" on the next episode
      // (MediaCodec slot contention on Android, an unclosed media session on
      // the desktop side).
      _retire(previous);
    }

    // Reuse path: the pool still holds this drama's paused decoder.
    if (await _reuseParked(contentId, generation) != null) {
      _prefetchNextEpisode();
      return;
    }

    // Restart the value notifiers now: either nothing was parked, or the parked
    // entry above was rejected.
    _activeIndex = null;
    rotation.value = 0;
    videoSize.value = Size.zero;
    // 换剧即换片源，横竖结论跟着作废（同一部剧内换集不会走到这里）。
    landscapeSource.value = null;
    // The progress bar belongs to one episode, so it restarts empty.
    position.value = Duration.zero;
    duration.value = Duration.zero;
    // Nothing is parked for this drama, so the previous player (if it was
    // parked just above) waits for its own release; a new one is created only
    // after that release finished.
    final release = _releases;

    NativePlayer? candidate;
    try {
      final episodes = await _episodesFor(contentId, tab, series);
      if (!_current(generation)) return;
      if (episodes.isEmpty) throw const ApiException('剧集列表暂时无法加载');
      Map<String, dynamic>? saved;
      try {
        saved = await _history.load(contentId);
      } catch (_) {
        // Local storage is optional for starting a video.
      }
      if (!_current(generation)) return;
      final index =
          (startEpisodeIndex ?? resumeEpisodeIndex(saved, episodes) ?? 0).clamp(
            0,
            episodes.length - 1,
          );
      _episodes = episodes;
      _activeIndex = index;
      // 记忆播放：显式 startPosition 优先；没有时按统一判定从历史条目
      // 算续播位置（集对上才套、开头几秒不续、看完不续，见
      // [PlaybackResume.resumePositionForEpisode]）。此前这里只恢复了
      // 集下标、位置从不应用，重进短剧页永远从集头播。
      final effectiveStart =
          startPosition ??
          PlaybackResume.resumePositionForEpisode(
            saved: saved,
            episodes: episodes,
            episodeIndex: index,
          );
      // 续播位置先挂上进度条再等首帧；弹幕调度器读 [position] 做
      // 首批起始毫秒，方向才会对（听书回传位置同理）。
      if (effectiveStart != null && effectiveStart > Duration.zero) {
        position.value = effectiveStart;
      }
      activeVid.value = episodes[index].itemId;
      var source = await _sources.request(episodes[index]).future;
      // 会话内记住的画质选择（官方=引擎当前档）：按画质名在本集自己
      // 的 variants 里找，找到就用；没选过档时自动上最高清晰度
      // （批7，只在完整阶梯上切，备选线路不冒充，见
      // [resolveAutoVariant]）。记忆由 [QualityMemory] 在 Feed 与
      // 播放页之间共享；只记名、不搬 variant 对象——variant 的
      // URL 属于它自己的集。
      await QualityMemory.load();
      final autoVariant = resolveAutoVariant(
        source.variants,
        currentUrl: source.url,
        rememberedName: QualityMemory.nameFor(contentId),
        rememberedHeight: QualityMemory.heightFor(contentId),
      );
      if (autoVariant != null) source = source.withVariant(autoVariant);
      // 换档重试避档：上一轮这条地址起播失败（看门狗/报错），
      // 重取回来的还是同址就改挑备选线路/档位（与整页
      // _retrySilently 的 switchVariant 步同口径）；重取已换了
      // 新址则不避，签名刷新本身就是修复。
      final avoidKey = '$contentId|${episodes[index].itemId}';
      final avoidUrl = _pendingAvoidVariant.remove(avoidKey);
      if (avoidUrl != null && avoidUrl == source.url) {
        final alternate = variantAfterFailure(
          source.variants,
          currentVariantNameOf(source) ?? source.url,
          source.url,
        );
        if (alternate != null) source = source.withVariant(alternate);
      }
      _currentSource = source;
      if (!_current(generation)) return;
      final uri = Uri.tryParse(source.url);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        throw const ApiException('获取播放地址失败');
      }
      // A parked player is only torn down here, and only its own release is
      // awaited: the pool keeps the *other* entries alive on purpose.
      await release;
      if (!_current(generation)) return;
      final player = candidate = playerFactory?.call() ?? NativePlayer();
      _player = player;
      // 外挂字幕随源下发挂载（批7 补齐：此前内嵌会话把 subs 丢
      // 在取流层，详情页字幕钮无轨可选；与整页播放器同口径）。
      await player.create(source.url, source.keyHex, subtitles: source.subs);
      if (!_current(generation, player)) {
        if (identical(_player, player)) _player = null;
        await player.dispose();
        return;
      }
      if (player.lastError case final Object failure) throw failure;
      _subscribe(player, generation);
      _armFirstFrameWatchdog(player, generation);
      textureId.value = player.textureId;
      _adoptVideoSize(player);
      rotation.value = player.videoRotationCorrection ~/ 90;
      // A new player always starts unmuted at 1x; the viewer's own choices have
      // to be pushed back on it before the first frame shows.
      await _applyPlaybackPrefs(player);
      if (!_current(generation, player)) return;
      if (effectiveStart != null && effectiveStart > Duration.zero) {
        // 越界（听完一整集）就从头起播；时长未知时信任调用方。
        final total = player.duration;
        if (total <= Duration.zero || effectiveStart < total) {
          await player.seek(effectiveStart);
          if (!_current(generation, player)) return;
        }
      }
      if (player.firstFrameRendered) _onFirstFrame(player, generation);
      if (_wantsPlay) {
        _playIssued = true;
        await player.play();
        if (!_current(generation, player)) return;
        playing.value = _playbackRequested(player);
      }
      // 本集已起播：把下一集地址预解析进缓存，完播切集直接命中。
      _prefetchNextEpisode();
    } catch (failure) {
      if (_current(generation)) {
        await _fail(failure);
      } else if (candidate != null) {
        // A superseded activation must not leave a native allocation behind.
        await candidate.dispose();
      }
    }
  }

  /// Start [series] from an already verified playable address.
  ///
  /// 混入成人卡的起播口：地址是取数时验活过的（详情有集 + 取流回视频
  /// 直链 + 本地代理映射），不再走番茄目录/取流链——混入卡没有番茄
  /// 目录，拿站方 id 去撞番茄接口只会失败。除取流外与 [activate] 同
  /// 合同：同一时刻最多一个原生播放器、滑走入池、滑回接回池里那台、
  /// 世代作废晚到的创建；静音/倍速仍走会话级偏好（与短剧卡同默认）。
  /// 没有目录与集号：进度不写历史（混入卡也不记冷启动续接），弹幕
  /// vid 保持空（不拉番茄弹幕/热评）。地址本身非法时按失败处理
  /// （卡片显示错误层、可重试），不抛错。
  Future<void> activateDirect(
    MediaItem series,
    String url, {
    String keyHex = '',
  }) async {
    if (_disposed) return;
    final generation = ++_generation;
    final contentId = _poolKey(series);
    final previous = _player;
    final previousId = _active == null ? null : _poolKey(_active!);
    if (previous != null) unawaited(_persistProgress());
    _active = series;
    _hasDisplayed = false;
    _wantsPlay = true;
    _playIssued = false;
    _reusedFromPool = false;
    activeId.value = series.id;
    firstFrame.value = false;
    error.value = null;
    playing.value = false;
    _detachSubscriptions();
    _player = null;
    if (previous != null && previousId != null && previousId != contentId) {
      _parkWithState(previousId, previous);
    } else if (previous != null && previousId == contentId) {
      _retire(previous);
    }

    // 地址非法时在这里才报失败：旧播放器已经入池/退役，[_fail] 不会
    // 误删正在播的上一张卡的解码器；错误挂在这张卡名下，卡片显示
    // 错误层、可重试，不抛错。
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      await _fail(const ApiException('获取播放地址失败'));
      return;
    }

    // Reuse path: the pool still holds this card's paused decoder.
    if (await _reuseParked(contentId, generation) != null) return;

    _activeIndex = null;
    rotation.value = 0;
    videoSize.value = Size.zero;
    // 换卡即换片源，横竖结论跟着作废。
    landscapeSource.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    // 直接地址没有目录：进度写回（[_persistProgress]）与弹幕 vid 都按
    // 「无集」处理，不写历史、不拉弹幕。
    _episodes = const [];
    activeVid.value = null;
    _currentSource = EpisodeSource(url, keyHex);
    final release = _releases;

    NativePlayer? candidate;
    try {
      await release;
      if (!_current(generation)) return;
      final player = candidate = playerFactory?.call() ?? NativePlayer();
      _player = player;
      await player.create(url, keyHex);
      if (!_current(generation, player)) {
        if (identical(_player, player)) _player = null;
        await player.dispose();
        return;
      }
      if (player.lastError case final Object failure) throw failure;
      _subscribe(player, generation);
      _armFirstFrameWatchdog(player, generation);
      textureId.value = player.textureId;
      _adoptVideoSize(player);
      rotation.value = player.videoRotationCorrection ~/ 90;
      await _applyPlaybackPrefs(player);
      if (!_current(generation, player)) return;
      if (player.firstFrameRendered) _onFirstFrame(player, generation);
      if (_wantsPlay) {
        _playIssued = true;
        await player.play();
        if (!_current(generation, player)) return;
        playing.value = _playbackRequested(player);
      }
    } catch (failure) {
      if (_current(generation)) {
        await _fail(failure);
      } else if (candidate != null) {
        await candidate.dispose();
      }
    }
  }

  /// The pool key of one drama. Matches the official pool's per-`vid` keying
  /// (`jq3/x.java:4687 gq3.b.a.g(str2 /*vid*/, ...)`) with this app's content
  /// id, which is what a feed card stands for.
  static String _poolKey(MediaItem series) => series.seriesId ?? series.id;

  /// The source the current player was created from, including the rendition
  /// list. Null while nothing plays.
  EpisodeSource? _currentSource;

  /// Renditions of the playing episode, best-quality first. Empty while
  /// nothing plays or the upstream offered a single stream (the panel hides
  /// the quality row then, mirroring the official `oi3/k.P()` gate).
  List<EpisodeVariant> get variants => _currentSource?.variants ?? const [];

  /// 当前正在播的线路+实际链接（书架保存用）：链接存代理
  /// 映射前的原始地址，打开直接播保存链接不重新取流。
  PlayRouteRecord? savedRouteFor({required String source}) {
    final index = _activeIndex;
    if (index == null || index >= _episodes.length) return null;
    final current = _currentSource;
    final routeId = playRouteIdOfEpisodeItemId(_episodes[index].itemId);
    return PlayRouteRecord.of(
      routeId: routeId,
      label: routeId,
      source: source,
      url: _currentSource?.url ?? '',
      originalUrl: current?.originalUrl ?? '',
      headers: current?.headers ?? const {},
      episodeId: _episodes[index].itemId,
    );
  }

  /// The rendition the current player streams. Null = auto (best stream).
  EpisodeVariant? get currentVariant {
    final source = _currentSource;
    if (source == null) return null;
    for (final variant in source.variants) {
      if (variant.url == source.url) return variant;
    }
    return null;
  }

  /// Switches the playing episode to [variant]: reopen the crypto stream on
  /// the new rendition and seek back to where the viewer was. The official
  /// client switches resolutions inside one engine session; here every
  /// rendition is its own encrypted URL, so an equivalent switch reopens the
  /// stream on the same episode. Selection is remembered for the session.
  Future<void> switchVariant(EpisodeVariant variant) async {
    final source = _currentSource;
    final player = _player;
    final series = _active;
    if (source == null || player == null || series == null || _disposed) return;
    if (source.variants.every((v) => v.url != variant.url)) return;
    if (variant.url == source.url) return;
    final generation = ++_generation;
    final resume = position.value;
    final resumeWantsPlay = _wantsPlay && _playbackRequested(player);
    _detachSubscriptions();
    if (identical(_player, player)) _player = null;
    _currentSource = source.withVariant(variant);
    QualityMemory.remember(
      _poolKey(series),
      variant.name,
      height: variantQualityScore(variant),
    );
    // A replacement texture must not inherit the previous rendition's frame,
    // size, or rotation. The layer keeps its cover until the new stream is ready.
    textureId.value = null;
    firstFrame.value = false;
    videoSize.value = Size.zero;
    rotation.value = 0;
    var release = _releases;
    NativePlayer? candidate;
    try {
      // A rendition change makes the parked decoder stale, so the old player
      // is disposed (destructive) instead of parked, and the new stream is
      // created only after that dispose finished.
      release = _releases = release.then((_) => player.dispose());
      await release;
      if (!_current(generation)) return;
      final fresh = candidate = playerFactory?.call() ?? NativePlayer();
      _player = fresh;
      // 换档重建播放器：外挂字幕跟着新实例重新挂载，不丢字幕。
      await fresh.create(variant.url, variant.keyHex, subtitles: source.subs);
      if (!_current(generation, fresh)) {
        if (identical(_player, fresh)) _player = null;
        await fresh.dispose();
        return;
      }
      if (fresh.lastError case final Object failure) throw failure;
      _subscribe(fresh, generation);
      _armFirstFrameWatchdog(fresh, generation);
      textureId.value = fresh.textureId;
      _adoptVideoSize(fresh);
      rotation.value = fresh.videoRotationCorrection ~/ 90;
      await _applyPlaybackPrefs(fresh);
      if (!_current(generation, fresh)) return;
      await fresh.seek(resume);
      seeked.value = resume;
      if (!_current(generation, fresh)) return;
      if (resumeWantsPlay || _wantsPlay) {
        await fresh.play();
        if (!_current(generation, fresh)) return;
      }
      playing.value = _playbackRequested(fresh);
      if (fresh.firstFrameRendered) _onFirstFrame(fresh, generation);
    } catch (failure) {
      if (_current(generation)) {
        await _fail(failure);
      } else if (candidate != null) {
        await candidate.dispose();
      }
    }
  }

  /// Prefetches the directory and initial episode stream for [nextSeries] in the background.
  Future<void> prefetchNextDrama(MediaItem nextSeries) async {
    if (_disposed) return;
    final generation = _generation;
    final contentId = nextSeries.seriesId ?? nextSeries.id;
    final tab = nextSeries.kind == 'manju' ? '漫剧' : '短剧';
    try {
      final episodes = await _episodesFor(contentId, tab, nextSeries);
      if (_disposed || generation != _generation || episodes.isEmpty) return;
      final first = episodes.first;
      // 先向页内缓存要地址（与下面 prefetch 同一条待定请求，不多发一次网络），
      // 拿到后另写进跨页共享存储，供播放页（ApiClient 默认路径）直接用。
      final request = _sources.request(first);
      await _sources.prefetch(
        first,
        stillWanted: () => !_disposed && generation == _generation,
      );
      try {
        final source = await request.future;
        if (!_disposed && generation == _generation) {
          SharedEpisodePrefetch.instance.put(
            bookId: contentId,
            itemId: first.itemId,
            source: source,
          );
        }
      } catch (_) {
        // 取流失败是静默的，播放页届时正常再取。
      }
    } catch (_) {
      // Speculative prefetch errors are silent.
    }
  }

  /// Take back a decoder this card left in [pool] (swiped away and back):
  /// its texture, size and position survive, so the card resumes from the
  /// paused frame instead of rebuilding a player. Returns the player on
  /// success, null when nothing was parked or the parked entry went stale
  /// (disposed there). Shared by [activate] and [activateDirect]: a mix
  /// card parks with no episodes, so the restored directory is empty and
  /// [activeVid] stays null for it.
  Future<NativePlayer?> _reuseParked(String contentId, int generation) async {
    final parked = pool.acquire(contentId);
    if (parked == null) return null;
    final player = parked.player;
    try {
      await player.pause();
    } catch (_) {
      // A parked player is already paused; a refusal is not fatal.
    }
    if (!_current(generation) || !player.isCreated) {
      // The entry went stale while the request was in flight.
      await player.dispose();
      return null;
    }
    _player = player;
    _reusedFromPool = true;
    // 还原这部剧入池时的目录与集号：`_persistProgress` 要靠它们把
    // 进度写到正确的 episodeId 下（见 [_parkedPlayback]）。
    final restored = _parkedPlayback.remove(contentId);
    _episodes = restored?.episodes ?? const [];
    _activeIndex = restored?.index;
    activeVid.value = activeEpisode?.itemId;
    _subscribe(player, generation);
    _armFirstFrameWatchdog(player, generation);
    textureId.value = player.textureId;
    _adoptVideoSize(player);
    rotation.value = player.videoRotationCorrection ~/ 90;
    position.value = player.position;
    duration.value = player.duration;
    if (player.firstFrameRendered) _onFirstFrame(player, generation);
    await _resumeReused(player, generation);
    return player;
  }

  /// Drop the player subscriptions without touching the player itself. Used
  /// when a player is parked: it must stop feeding this session's notifiers,
  /// but stay alive for the pool.
  void _detachSubscriptions() {
    _disarmFirstFrameWatchdog();
    for (final subscription in _subs) {
      unawaited(subscription.cancel());
    }
    _subs.clear();
  }

  /// Continue a player that came back from [pool]: push the viewer's mute/rate
  /// choices again and start it if the feed wants playback.
  Future<void> _resumeReused(NativePlayer player, int generation) async {
    await _applyPlaybackPrefs(player);
    if (!_current(generation, player)) return;
    if (!_wantsPlay) return;
    _playIssued = true;
    try {
      await player.play();
    } catch (failure) {
      if (_current(generation, player)) await _fail(failure);
      return;
    }
    if (_current(generation, player)) {
      playing.value = _playbackRequested(player);
    }
  }

  /// Stop playback, keeping the current player so [resume] can restart it
  /// without another create. Used for a muted tab, the app going to the
  /// background, a feed drag and any route pushed on top of the feed.
  Future<void> pause() async {
    if (_disposed) return;
    _wantsPlay = false;
    final player = _player;
    if (player == null || !player.isCreated) {
      playing.value = false;
      return;
    }
    await _persistProgress();
    // Saving progress can take longer than the interruption that asked for the
    // pause: a drag that ends, a tab that comes back or a route that pops sets
    // the intent back to "wants play" while this write is still in flight. The
    // pause must not land afterwards, or the card stays frozen on its last
    // frame with nothing left to restart it.
    if (!identical(player, _player) || _wantsPlay || _disposed) return;
    try {
      await player.pause();
    } catch (_) {
      // A player that refuses to pause is about to be released anyway.
    }
    if (identical(player, _player) && !_wantsPlay) playing.value = false;
  }

  /// Restart the paused player. Does nothing after [release].
  Future<void> resume() async {
    if (_disposed) return;
    _wantsPlay = true;
    // 恢复播放即离开完播态：完播闩复位，再播到结尾还能再推进一次。
    _completionHandled = false;
    completed.value = false;
    final player = _player;
    if (player == null || !player.isCreated || error.value != null) return;
    final generation = _generation;
    _playIssued = true;
    try {
      await player.play();
    } catch (failure) {
      if (_current(generation, player)) await _fail(failure);
      return;
    }
    if (identical(player, _player)) playing.value = _playbackRequested(player);
  }

  /// Unmute / mute the current episode. The hint pill (`mq3.c`) flips this;
  /// once unmuted the session stays unmuted across cards — the same rule as
  /// the official `needMutePlay`, which only a viewer action can turn back on.
  ///
  /// 官方的静音会话态是**全局单例**（`tm3.b`），feed 药丸写 `a()/m()` 后
  /// 全屏播放页经广播跟随；这里同步到 [PlayerPanelPreferences] 单例，
  /// 让同一会话内打开的全屏播放页与 feed 保持一致（官方广播语义的等价物）。
  Future<void> setVolume(double value) async {
    value = value.clamp(0, 1);
    _muted = value == 0;
    muted.value = _muted;
    PlayerPanelPreferences.setDefaultMute(_muted);
    final player = _player;
    if (player != null && player.isCreated) {
      await player.setVolume(value);
    }
  }

  Future<void> toggleMute() async {
    _muted = !_muted;
    muted.value = _muted;
    PlayerPanelPreferences.setDefaultMute(_muted);
    final player = _player;
    if (player == null || !player.isCreated) return;
    try {
      await player.setVolume(_muted ? 0.0 : 1.0);
    } catch (_) {
      // A player that refuses a volume change is on its way out.
    }
  }

  /// 长按带外的临时 2 倍速快进。按住期间生效，松手回到按之前的速率——
  /// 面板选过 1.25x 时必须回到 1.25x，所以恢复点在 startBoost 捕获，
  /// 不能像旧实现那样硬编码回 1.0。
  Future<void> startBoost() async {
    if (_boosting) return;
    _boosting = true;
    boosting.value = true;
    _preBoostRate = _rate;
    await setRate(2.0);
  }

  Future<void> endBoost() async {
    if (!_boosting) return;
    _boosting = false;
    boosting.value = false;
    await setRate(_preBoostRate);
  }

  /// 长按快进/快退入口（左快退、右快进）。快进走既有倍速层
  /// [startBoost]；快退定时 seek 回退并累计已退秒数供屏显。
  Future<void> startLongPressSeek(LongPressSeekDirection direction) async {
    if (longPressSeek.value != null) return;
    if (direction == LongPressSeekDirection.forward) {
      longPressSeek.value = const LongPressSeekState(
        direction: LongPressSeekDirection.forward,
        boostRate: 2,
      );
      await startBoost();
      return;
    }
    longPressSeek.value = const LongPressSeekState(
      direction: LongPressSeekDirection.rewind,
    );
    _rewinder.start(
      position: position.value,
      duration: duration.value,
      seek: (target) => unawaited(seek(target)),
      onTick: (rewound) {
        if (longPressSeek.value?.isRewind ?? false) {
          longPressSeek.value = LongPressSeekState(
            direction: LongPressSeekDirection.rewind,
            rewound: rewound,
          );
        }
      },
    );
  }

  /// 松手/取消/释放：停快退、恢复倍速、收屏显。中带开面板那支
  /// 从未 start，调用无副作用（各门自挡）。
  Future<void> endLongPressSeek() async {
    _rewinder.stop();
    if (longPressSeek.value != null) longPressSeek.value = null;
    await endBoost();
  }

  /// 更多面板倍速行的选档。官方 jm3 倍速行写全局播放配置，feed 与全页
  /// 播放页读同一份，所以这里同步持久化，冷启动与全页播放页跟随。
  Future<void> selectRate(double value) async {
    await setRate(value);
    await PlayerPreferences.savePlaybackRate(value);
  }

  /// Seek to [target] (`ExpandSeekBarDragFrameLayout`, the card's progress bar).
  Future<void> seek(Duration target) async {
    final player = _player;
    if (player == null || !player.isCreated) return;
    // 跳离结尾即离开完播态：完播闩复位，再播到结尾还能再推进一次。
    _completionHandled = false;
    completed.value = false;
    final total = player.duration;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (total > Duration.zero && target > total ? total : target);
    position.value = clamped;
    seeked.value = clamped;
    await player.seek(clamped);
  }

  /// 听书页的取流入口：离线优先，在线走会话的取流
  /// 缓存——与全页播放页 `_resolveSource` 同构。失败返回 null，由听书页
  /// 呈现错误态，不抛穿。
  Future<EpisodeSource?> resolveListenSource(Chapter episode) async {
    final store = HiveDramaDownloadStore.instance;
    if (store.isReady) {
      try {
        final cached = await store.episode(episode.itemId);
        if (cached != null && File(cached.filePath).existsSync()) {
          return cached.toSource();
        }
      } catch (_) {
        // 离线索引读不出来就当没有缓存。
      }
    }
    try {
      return await _sources.request(episode).future;
    } catch (_) {
      return null;
    }
  }

  /// 听书页关闭后的进度写回（官方 `sync_progress_strategy_listen_mode` 的
  /// 本地等价）：把「听到哪一集 + 进度」写进播放历史，下一次激活按它续看。
  /// 会话自己不管听书页的生命周期，所以目录与集号由调用方传入（在
  /// `disposePlayer` 清空会话状态之前捕获）。
  Future<void> persistListenProgress(
    MediaItem series,
    List<Chapter> episodes,
    int index,
    Duration position,
  ) {
    if (index < 0 || index >= episodes.length) {
      return Future<void>.value();
    }
    final contentId = series.seriesId ?? series.id;
    final positionMs = position.inMilliseconds.clamp(0, 1 << 40);
    return _history.save({
      'id': contentId,
      'kind': series.kind,
      'title': series.title,
      'bookId': contentId,
      'seriesId': contentId,
      'episodeId': episodes[index].itemId,
      'chapterId': episodes[index].itemId,
      'episode': index,
      // 听书页只回传集内进度，总长未知：progress 置 0，续看按 position。
      'progress': 0.0,
      'position': positionMs / 1000,
      'duration': 0.0,
      'maxScroll': 0.0,
      'cover': series.cover,
      // 播放线路随历史保存，与全屏播放器同口径。
      ...PlayRouteRecord.of(
        routeId: playRouteIdOfEpisodeItemId(_episodes[index].itemId),
        label: playRouteIdOfEpisodeItemId(_episodes[index].itemId),
        source: series.source,
      ).toFields(),
      'episodeTitle': _episodes[index].title,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Switch the playback rate. 长按快进（[startBoost]/[endBoost]）与更多
  /// 面板的倍速行都落在这里；native 回复失败不致命，播放器可能正在销毁。
  Future<void> setRate(double value) async {
    if (value == _rate) return;
    _rate = value;
    rate.value = value;
    final player = _player;
    if (player == null || !player.isCreated) return;
    try {
      await player.setRate(value);
    } catch (_) {
      // Same as above: a failed rate change must not break playback.
    }
  }

  /// Park the current player instead of destroying it, saving progress once.
  ///
  /// This is the swipe-away path: the official feed keeps the paused player in
  /// `ShortPlayerSharePool` under its `vid`
  /// (`jq3/x.java:4681-4690 cacheSharePlayerAndUnBindCurPlayer`), so coming back
  /// to the drama resumes the same decoder. [dispose] is the destructive one.
  ///
  /// Callers that are about to open a *second* native player (the full page
  /// player) must use [disposePlayer] instead, because two ExoPlayer instances
  /// must never be alive at once.
  Future<void> release() async {
    if (_disposed) return;
    unawaited(endLongPressSeek());
    final generation = ++_generation;
    await _persistProgress();
    // A new activation may have started while the write was in flight; it owns
    // the player and the notifiers now.
    if (_disposed || generation != _generation) return;
    activeId.value = null;
    activeVid.value = null;
    firstFrame.value = false;
    playing.value = false;
    completed.value = false;
    error.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    _parkCurrent();
  }

  /// Destroy the current player **and empty the pool**, rather than parking it.
  ///
  /// Used before pushing the full page player, which creates a native instance
  /// of its own: parked decoders must go too, or the pool would keep a second
  /// (third…) ExoPlayer alive alongside the page's own.
  Future<void> disposePlayer() async {
    if (_disposed) return;
    unawaited(endLongPressSeek());
    final generation = ++_generation;
    // Capture the snapshot now, but stop native audio before waiting for the
    // history store. Grid/list navigation must not leave a hidden player live.
    final progress = _persistProgress();
    activeId.value = null;
    activeVid.value = null;
    firstFrame.value = false;
    playing.value = false;
    completed.value = false;
    error.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    await _teardown();
    if (!_disposed && generation == _generation) {
      await pool.releaseAll();
      // 池已清空，入池集号记录也随之作废。
      _parkedPlayback.clear();
    }
    await progress;
  }

  /// Page teardown: destroy the current player, the whole pool, the page-local
  /// directory cache and the value notifiers.
  ///
  /// The official client frees the share pool when it leaves the feed
  /// (`ShortSeriesImpl.java:165 sharePlayerPoolRelease` → `gq3/b.java:47 h()`).
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _unregisterFairMemoryFlush?.call();
    _unregisterFairMemoryFlush = null;
    _rewinder.stop();
    ++_generation;
    await _persistProgress();
    await _teardown();
    await pool.dispose();
    _directories.clear();
    _parkedPlayback.clear();
    _sources.dispose();
    activeId.dispose();
    activeVid.dispose();
    seeked.dispose();
    textureId.dispose();
    firstFrame.dispose();
    playing.removeListener(_syncScreenAwake);
    unawaited(ScreenAwake.set(_screenAwakeOwner, false));
    playing.dispose();
    completed.dispose();
    rotation.dispose();
    videoSize.dispose();
    position.dispose();
    duration.dispose();
    muted.dispose();
    rate.dispose();
    boosting.dispose();
    longPressSeek.dispose();
    error.dispose();
  }

  /// Leave the feed entirely: destroy the current player **and** empty the pool.
  ///
  /// Used when the viewer switches to a poster grid (看剧 / 漫剧) or a local
  /// channel (最近 / 收藏), none of which plays inline. The official client
  /// also frees its shared pool when it leaves the video feed:
  /// `ShortSeriesImpl.java:165 sharePlayerPoolRelease` → `gq3/b.java:47 h()`.
  Future<void> releaseAll() => disposePlayer();

  /// Move the current player into [pool] under its drama's key.
  ///
  /// The player is detached from this session's notifiers but keeps decoding
  /// resources, which is exactly the trade the official pool makes. If there is
  /// no active drama there is nothing to key it by, so it is destroyed instead.
  void _parkCurrent() {
    final player = _player;
    final series = _active;
    if (player == null) return;
    _detachSubscriptions();
    _player = null;
    if (series == null || !player.isCreated) {
      unawaited(player.dispose());
      return;
    }
    _parkWithState(_poolKey(series), player);
  }

  /// Park [player] under [key], remembering which episode it was decoding so
  /// the reuse path can restore [_episodes]/[_activeIndex] — the progress
  /// write-back and the danmaku vid both read them（见 [_parkedPlayback]）。
  void _parkWithState(String key, NativePlayer player) {
    final index = _activeIndex;
    if (index != null && index >= 0 && index < _episodes.length) {
      _parkedPlayback[key] = (episodes: _episodes, index: index);
    } else {
      _parkedPlayback.remove(key);
    }
    pool.park(key, player);
  }

  void _subscribe(NativePlayer player, int generation) {
    // 每台新播放器都是一轮新的「播到结尾」：完播闩复位。
    _completionHandled = false;
    _subs.addAll([
      player.firstFrameStream.listen((_) {
        if (_current(generation, player)) _onFirstFrame(player, generation);
      }),
      player.completedStream.listen((done) {
        if (!done || !_current(generation, player)) return;
        if (_completionHandled) return;
        _completionHandled = true;
        unawaited(_onPlaybackCompleted(player, generation));
      }),
      player.playWhenReadyStream.listen((_) {
        if (_current(generation, player)) {
          playing.value = _playbackRequested(player);
        }
      }),
      player.errorStream.listen((failure) {
        if (_current(generation, player)) unawaited(_fail(failure));
      }),
      player.videoSizeStream.listen((size) {
        if (!_current(generation, player)) return;
        // Refresh the rotation correction with the size: both arrive on the same
        // event, and a correction that lands after `create` would otherwise be
        // missed (rotated material would stay sideways).
        rotation.value = player.videoRotationCorrection ~/ 90;
        // A freshly created decoder reports 0×0 before the real size arrives.
        // Adopting that after a size we already trust would letterbox the video
        // as if it were 9:16 for a frame -- the same rule the orientation fix
        // applied to auto-advance (`_appliedVideoSize`).
        if (size.width <= 0 || size.height <= 0) return;
        videoSize.value = size;
        // 横竖判据必须跟着真实尺寸走。新建/复用播放器那两处
        // `_adoptVideoSize` 读的是创建当下的大小，此时通常还是 0×0，
        // 真正尺寸只在这里到达——漏了这一步 `landscapeSource` 会一直是
        // null，feed 的横屏钮就永远不出现（用户实测回归）。
        landscapeSource.value =
            size.width / size.height >= PlayerVideoLayout.landscapeRatio;
      }),
      player.textureIdStream.listen((id) {
        if (_current(generation, player)) textureId.value = id;
      }),
      // The card's progress bar reads these two (`cjt.xml`).
      player.positionStream.listen((value) {
        if (_current(generation, player)) position.value = value;
      }),
      player.durationStream.listen((value) {
        if (_current(generation, player)) duration.value = value;
      }),
    ]);
  }

  /// Re-apply the session's mute/rate to a freshly created player.
  ///
  /// Both are viewer choices that outlive one episode, and a new `NativePlayer`
  /// always starts unmuted at 1×, so they have to be pushed again after every
  /// `create` — the same reason resume/position are re-established here.
  Future<void> _applyPlaybackPrefs(NativePlayer player) async {
    // 冷启动静音读持久化设置（官方 `open_mute_when_cold_start`，默认 false
    // ＝有声）。只在会话内第一次建播放器时读一次：之后 `_muted` 完全由用户
    // 操作接管——官方 `needMutePlay` 被用户解除后，会话内不再自动静音。
    if (!_coldStartMuteApplied) {
      _coldStartMuteApplied = true;
      await DramaMutePreferences.instance.load();
      _muted = DramaMutePreferences.instance.muteWhenColdStart.value;
      muted.value = _muted;
    }
    // 冷启动倍速读全局播放配置（面板倍速行的持久化目标），会话内只读一次；
    // 之后 `_rate` 完全由面板选档与快进接管。
    if (!_coldStartRateApplied) {
      _coldStartRateApplied = true;
      _rate = await PlayerPreferences.loadPlaybackRate();
      rate.value = _rate;
    }
    // 播放顺序（自动连播/单集循环/播完暂停）同为全局菜单偏好：顺手
    // 读一次盘（loadAll 自带幂等门，重复调直接返回），让直达内嵌面、
    // 没先开过全页播放页的会话也按用户存过的档走，而不是永远停在
    // 内存默认值（自动连播）上误判「播完暂停」用户的心意。
    await PlayerMenuPreferences.loadAll();
    try {
      await player.setVolume(_muted ? 0.0 : 1.0);
    } catch (_) {
      // Volume is best effort: a player that rejects it still plays.
    }
    if (_rate != 1.0) {
      try {
        await player.setRate(_rate);
      } catch (_) {
        // Same.
      }
    }
  }

  /// Adopt the decoder's size once it is known. A 0×0 answer means "not yet"
  /// rather than portrait, so it never replaces a size we already trust.
  void _adoptVideoSize(NativePlayer player) {
    final width = player.videoWidth;
    final height = player.videoHeight;
    if (width <= 0 || height <= 0) return;
    videoSize.value = Size(width.toDouble(), height.toDouble());
    // 与 `PlayerVideoLayout.fillsFrame` 同一道门槛：宽高比达到
    // `landscapeRatio` 才算横版片源。判出来就不再回退成未知。
    landscapeSource.value = width / height >= PlayerVideoLayout.landscapeRatio;
  }

  void _onFirstFrame(NativePlayer player, int generation) {
    if (!_current(generation, player) || !player.firstFrameRendered) return;
    _satisfyFirstFrameWatchdog();
    if (!_hasDisplayed) _hasDisplayed = true;
    firstFrame.value = true;
    // 真出画了：本集自动重取/换档额度恢复，下次断链还能再救。
    _freshRetried.clear();
    _variantRetried.clear();
  }

  /// 挂首帧看门狗：已出首帧（入池复用）直接满足不挂；用户
  /// 已暂停/切后台（!_wantsPlay）时帧本来就不会渲染，顺延
  /// 一个窗口再看，不误判卡死。
  void _armFirstFrameWatchdog(NativePlayer player, int generation) {
    _firstFrameTimer?.cancel();
    if (player.firstFrameRendered) {
      _firstFrameDeadline.satisfy();
      _firstFrameTimer = null;
      return;
    }
    _firstFrameDeadline.arm(DateTime.now());
    _firstFrameTimer = Timer(_firstFrameDeadline.timeout, () {
      _firstFrameTimer = null;
      if (!_current(generation, player)) return;
      if (player.firstFrameRendered) return;
      if (!_wantsPlay) {
        _armFirstFrameWatchdog(player, generation);
        return;
      }
      if (!_firstFrameDeadline.expired(DateTime.now())) return;
      unawaited(_fail(const FirstFrameTimeoutException()));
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

  /// 边播边预解析下一集的播放地址（只解析地址、不下载媒体字节）：
  /// 完播切集时 [_sources] 直接命中缓存，不现等解析。只有「自动连播」
  /// 档才预取——单集循环/播完暂停没有下一集需求，不白发请求。预取
  /// 失败静默：缓存会把失败条目淘汰，切集时按现行链现解析并由宿主面
  /// 给出加载中反馈。
  void _prefetchNextEpisode() {
    if (PlayerMenuPreferences.playOrder.value != PlayOrderMode.autoNext) {
      return;
    }
    final index = _activeIndex;
    if (index == null || index + 1 >= _episodes.length) return;
    final generation = _generation;
    final next = _episodes[index + 1];
    unawaited(
      _sources.prefetch(
        next,
        stillWanted: () =>
            !_disposed && generation == _generation && _activeIndex == index,
      ),
    );
  }

  /// 本集播完后的推进（与全页播放页 completed 处理器同一口径）：
  /// 先把完播进度落盘，再按播放顺序分流——单集循环回开头重播本集；
  /// 自动连播且有下一集就切过去（地址多半已预解析，见
  /// [_prefetchNextEpisode]；没预解析成则在新一轮 [activate] 里现解析，
  /// 宿主面出加载态）；最后一集或「播完暂停」停在完播态（[completed]
  /// 置真），不自动回跳第一集。切集走 [activate] 的同剧再激活路：
  /// 进度按新集记、倍速/静音由 [_applyPlaybackPrefs] 在新播放器上重放。
  Future<void> _onPlaybackCompleted(NativePlayer player, int generation) async {
    if (!_current(generation, player)) return;
    playing.value = false;
    // 完播也要落进度（官方 video_progress 的完成写入点）：这一集从此
    // 算看完，续看/已看标记都靠它。
    await _persistProgress(completed: true);
    if (!_current(generation, player)) return;
    final order = PlayerMenuPreferences.playOrder.value;
    if (order == PlayOrderMode.singleLoop) {
      try {
        await player.seek(Duration.zero);
        if (!_current(generation, player)) return;
        position.value = Duration.zero;
        seeked.value = Duration.zero;
        // 同一台播放器重播：下一轮完播还要能再触发，闩先复位再起播。
        _completionHandled = false;
        await player.play();
        if (_current(generation, player)) {
          playing.value = _playbackRequested(player);
        }
      } catch (failure) {
        if (_current(generation, player)) await _fail(failure);
      }
      return;
    }
    final index = _activeIndex;
    final series = _active;
    if (order == PlayOrderMode.autoNext &&
        series != null &&
        index != null &&
        index + 1 < _episodes.length) {
      await activate(series, startEpisodeIndex: index + 1);
      return;
    }
    // 最后一集或「播完暂停」：停在完播态，宿主面画已播完呈现。
    completed.value = true;
  }

  /// 已自动重取过的集（seriesId|itemId）：每集只自动重取一次，
  /// 出首帧即清，防死链无限重试。
  final _freshRetried = <String>{};

  Future<void> _fail(Object failure) async {
    if (_disposed) return;
    // 网盘直链是会话链（115 f 校验/过期即 403「视频暂时无法
    // 播放」，HEYZO-2821 实报）：失败先逐出本集源缓存，否则
    // 重试按钮 10 分钟内一直命中同一条死链；再自动重取一次
    // 新链起播（115 重取时引擎探到直链被拒会落转码兜底），
    // 重取仍败才显错误层。
    final series = _active;
    final index = _activeIndex;
    final episodeId = (index != null && index >= 0 && index < _episodes.length)
        ? _episodes[index].itemId
        : null;
    if (episodeId != null) _sources.invalidate(episodeId);
    final retryKey = series == null || episodeId == null
        ? null
        : '${series.seriesId ?? series.id}|$episodeId';
    final issue = PlaybackIssue.fromError(failure);
    // 自动重取放宽到除缺源/空目录外全分类（2026-12-19 用户报
    // 列表预览能播、详情无法播放）：详情比预览多过一层 fixad
    // 清洗包裹，清洗清单播坏时原生多报解码/未知错误，旧口径
    // 只对 unavailable/service 重取，免包裹原链兜底（invalidate
    // 已置标记）永远轮不到，直接显无法播放。每集只重取一次、
    // 出首帧清额度，不会死循环。
    if (series != null &&
        index != null &&
        retryKey != null &&
        !_freshRetried.contains(retryKey) &&
        issue != PlaybackIssue.missing &&
        issue != PlaybackIssue.empty) {
      _freshRetried.add(retryKey);
      await _teardown();
      if (_disposed) return;
      await activate(series, startEpisodeIndex: index);
      return;
    }
    // 第二阶梯换档/换线：重取新链仍败（或本集已重取过），且
    // 本集有备选线路/档位时，避开刚失败的地址换一条再试
    // 一次——此前内嵌面到此直接显错误层，备选线路永远轮不到
    // （整页有 switchVariant 步，内嵌缺）。换档仍败才报错。
    final failedSource = _currentSource;
    if (series != null &&
        index != null &&
        retryKey != null &&
        failedSource != null &&
        !_variantRetried.contains(retryKey) &&
        issue != PlaybackIssue.missing &&
        issue != PlaybackIssue.empty &&
        variantAfterFailure(
              failedSource.variants,
              currentVariantNameOf(failedSource) ?? failedSource.url,
              failedSource.url,
            ) !=
            null) {
      _variantRetried.add(retryKey);
      _pendingAvoidVariant[retryKey] = failedSource.url;
      await _teardown();
      if (_disposed) return;
      await activate(series, startEpisodeIndex: index);
      return;
    }
    // 直达卡（无目录集号）失败重取一次：地址是验活过的，
    // 签名过期/偶发卡死时同址重建一次，出首帧清额度。
    if (series != null &&
        index == null &&
        failedSource != null &&
        failedSource.url.isNotEmpty &&
        issue != PlaybackIssue.missing &&
        issue != PlaybackIssue.empty) {
      final directKey = 'direct|${_poolKey(series)}|${failedSource.url}';
      if (!_freshRetried.contains(directKey)) {
        _freshRetried.add(directKey);
        final url = failedSource.url;
        final keyHex = failedSource.keyHex;
        await _teardown();
        if (_disposed) return;
        await activateDirect(series, url, keyHex: keyHex);
        return;
      }
    }
    ++_generation;
    error.value = failure is NativePlaybackException
        ? PlaybackIssue.fromError(failure).title
        : userFacingError(failure);
    firstFrame.value = false;
    playing.value = false;
    await _teardown();
  }

  /// Detach the current player and queue its **release**. Every later creation
  /// waits for this future, so native instances are never created back to back.
  ///
  /// This is the destructive path: [release] parks a player instead, and only
  /// this method (via [disposePlayer], [dispose] and [_fail]) actually frees one.
  Future<void> _teardown() {
    final old = _player;
    _player = null;
    _episodes = const [];
    _activeIndex = null;
    activeVid.value = null;
    _hasDisplayed = false;
    if (!_disposed) textureId.value = null;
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
    _releases = Future.wait([
      _releases,
      release,
    ]).then<void>((_) {}).catchError((Object _) {});
    return _releases;
  }

  /// Queue [player]'s **destructive** release behind every earlier one, keeping
  /// the chain in [_releases] so the next `create` waits for it.
  ///
  /// Same contract as [_teardown], minus the session-state reset: the caller is
  /// mid-`activate` and is about to install its own state, so only the native
  /// side is touched here. Pausing first keeps a decoder that still holds an
  /// audio track from being audible until the release lands.
  void _retire(NativePlayer player) {
    final release = () async {
      try {
        if (player.isCreated) await player.pause();
      } catch (_) {
        // A decoder that refuses to pause still has to be released.
      }
      await player.dispose();
    }();
    _releases = Future.wait([
      _releases,
      release,
    ]).then<void>((_) {}).catchError((Object _) {});
  }

  Map<String, dynamic> _historyEntry(
    MediaItem series,
    String contentId,
    int index,
    NativePlayer player, {
    bool completed = false,
  }) {
    final durationMs = player.duration > Duration.zero
        ? player.duration.inMilliseconds
        : 0;
    final rawPositionMs = player.position.inMilliseconds;
    final positionMs = durationMs > 0
        ? rawPositionMs.clamp(0, durationMs)
        : rawPositionMs < 0
        ? 0
        : rawPositionMs;
    final unitProgress = completed
        ? 1.0
        : durationMs > 0
        ? positionMs / durationMs
        : 0.0;
    return {
      'id': contentId,
      'kind': series.kind,
      // 来源身份随历史走：历史自动入架靠它判真实分区。
      'source': series.source,
      'badge': series.badge,
      'title': series.title,
      'bookId': contentId,
      'seriesId': contentId,
      'episodeId': _episodes[index].itemId,
      'chapterId': _episodes[index].itemId,
      'episode': index,
      if (_episodes.isNotEmpty) 'chapterCount': _episodes.length,
      'progress': unitProgress,
      if (completed) 'completed': true,
      'position': positionMs / 1000,
      'duration': durationMs / 1000,
      'maxScroll': durationMs / 1000,
      'cover': series.cover,
      // 播放线路+实际链接随历史保存（此前内嵌面不写，自动
      // 入架的影视条目没有线路，打开只能重新取流，站点被
      // 盾拦就播不了）：集 id flag 是线路名，链接存原始地
      // 址，书架打开直接播保存链接。
      ...?savedRouteFor(source: series.source)?.toFields(),
      'episodeTitle': _episodes[index].title,
      'time': DateTime.now().millisecondsSinceEpoch,
    };
  }

  /// Saves the current episode once. Only an episode that actually produced a
  /// frame may write: `create` completing is not a usable video, and the
  /// previous resume entry must survive a failed start.
  Future<void> _persistProgress({bool completed = false}) {
    final player = _player;
    final index = _activeIndex;
    final series = _active;
    if (player == null ||
        index == null ||
        series == null ||
        index >= _episodes.length ||
        !_hasDisplayed) {
      return Future<void>.value();
    }
    final contentId = series.seriesId ?? series.id;
    return _history.save(
      _historyEntry(series, contentId, index, player, completed: completed),
    );
  }
}
