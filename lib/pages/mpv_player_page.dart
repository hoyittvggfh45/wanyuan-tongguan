import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:path_provider/path_provider.dart';

import '../models/media_item.dart';
import '../models/playlet_comment.dart';
import '../services/anime4k_shaders.dart';
import '../services/api_client.dart';
import '../services/app_log.dart';
import '../services/drama_download_store.dart';
import '../services/episode_source_cache.dart';
import '../services/hongguo_fallback.dart';
import '../services/library_store.dart';
import '../services/loopback_preheat.dart';
import '../services/mounted_subtitle_kernel.dart';
import '../services/mpv_subtitle_delivery.dart';
import '../services/playback_fallback.dart';
import '../services/playback_resume.dart';
import '../services/player_history.dart';
import '../services/player_display_preferences.dart';
import '../services/player_kernel.dart';
import '../services/player_menu_preferences.dart';
import '../services/player_panel_preferences.dart';
import '../services/player_preferences.dart';
import '../services/follow_stats.dart';
import '../services/intro_outro_skip.dart';
import '../services/player_tracks.dart';
import '../services/subtitle_online.dart';
import '../widgets/player/player_embed_menu.dart' show showSkipSettingsDialog;
import '../widgets/player/playlet_danmaku_layer.dart';
import '../widgets/player/playlet_danmaku_loader.dart';
import '../widgets/player/playlet_danmaku_settings.dart';
import '../widgets/player/unified_chrome_spec.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';

/// MPV 画面模式 → media_kit Video 的 fit（镜像批铺满）：等比铺满
/// （zoom）放大裁边 cover、完整画面（fit）contain，与 EXO 面
/// 同一档位语义；默认档位由 [PlayerPanelPreferences.loadFillScreen]
/// 与存过的画面模式共同决定（未存恒铺满，见偏好文件头）。
BoxFit mpvVideoFitForMode(PlayerDisplayMode mode) => switch (mode) {
  PlayerDisplayMode.zoom => BoxFit.cover,
  PlayerDisplayMode.fill => BoxFit.fill,
  PlayerDisplayMode.fit => BoxFit.contain,
};

/// MPV 内核的全屏播放页（多内核批）：经 [KernelPlayerPage] 在
/// 用户选了 MPV 内核时构建，与 EXO 的 PlayerPage 并列。
///
/// 与 PlayerPage 对齐的契约（逐项同口径，不另起一套）：
/// - 取源：同一个 EpisodeSourceCache loader（contentLoader 优先、
///   缺省 ApiClient.content）＋离线下载优先；只是不做 EXO 的
///   .sub→SRT 转换，字幕走 prepareMpvSubtitles 原样递交。
/// - 记忆播放：同一个 PlayerHistory 条目形状、同一套
///   PlaybackResume 位置判定；保存时机同为暂停／切集／完播／退出
///   ＋5 秒心跳。
/// - 回环预热：起播前同样过 LoopbackPreheat.ensureForUrl。
/// - 自动连播：完播后按 PlayerPreferences 的自动连播偏好进下一集。
///
/// 弹幕自运维三件批件二起与 EXO 页共用同一套取数／排程／渲染
/// （仅红果入口注入 [MpvPlayerPage.danmakuFetcher] 时启用）。
/// 本页仍不承载的 EXO 页能力（热评／跳片头片尾／画中画／
/// 悬浮窗／预热下一集等）见本批报告能力差表；遇到 MPV 播不了
/// 的内容（加密离线文件、内核起不来、开流失败）一律给中文原因
/// ＋「切回 EXO」入口，经 [onFallbackToExo] 由门面以全量参数
/// 重建 PlayerPage，不丢 contentLoader 等注入。
class MpvPlayerPage extends StatefulWidget {
  const MpvPlayerPage({
    super.key,
    required this.bookId,
    this.kind = 'video',
    required this.title,
    this.cover = '',
    required this.eps,
    required this.startIndex,
    this.startPosition,
    this.contentLoader,
    this.historyStore,
    this.store,
    this.shortSeries = false,
    this.sourceScopeId,
    required this.onFallbackToExo,
    this.onSwitchToMdk,
    this.onSourceFailed,
    this.danmakuFetcher,
  });

  final String bookId;
  final String kind;
  final String title;
  final String cover;
  final List<Chapter> eps;
  final int startIndex;
  final Duration? startPosition;
  final Future<Map<String, dynamic>> Function(Chapter)? contentLoader;
  final ReaderStore? historyStore;
  final DramaDownloadStore? store;
  final bool shortSeries;

  /// 来源站 id（与 PlayerPage.sourceScopeId 同口径）：播放历史
  /// 落 `engine:<站>`，书架自动入架靠它认站续播。
  final String? sourceScopeId;

  /// 切回 EXO：参数为当前集下标与当前播放位置，门面据此以全量
  /// 原始参数重建 PlayerPage 替换本页。
  final void Function(int episodeIndex, Duration? position) onFallbackToExo;

  /// 改选 MDK（第三内核批）：调用方先把偏好落盘，本回调让门面
  /// 以全量原始参数、不带 forceExo 重建，路由按新偏好落 MDK 页。
  /// 为空时改选 MDK 退化为切回 EXO（不丢用户所在集与位置）。
  final void Function(int episodeIndex, Duration? position)? onSwitchToMdk;

  /// 本集地址播放失败时回调（见 PlayerPage.onSourceFailed）：
  /// 本页在失败点先逐出自己的 [_sources] 条目，再经此逐出页外
  /// 解析缓存，保证手动重试重新取址。
  final void Function(Chapter episode)? onSourceFailed;

  /// 弹幕取数（运维三件批件二）：与 EXO 页同一个接缝。仅红果
  /// 入口注入（官方时间轴评论、匿名只读）；为空时本页不画
  /// 弹幕层、菜单里也没有弹幕入口。
  final Future<PlayletCommentPage> Function(DanmakuFetchRequest request)?
  danmakuFetcher;

  @override
  State<MpvPlayerPage> createState() => _MpvPlayerPageState();
}

class _MpvPlayerPageState extends State<MpvPlayerPage>
    with WidgetsBindingObserver {
  late final EpisodeSourceCache _sources;
  late final PlayerHistory _history;
  DramaDownloadStore get _downloadStore =>
      widget.store ?? HiveDramaDownloadStore.instance;

  mk.Player? _player;
  mkv.VideoController? _controller;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Timer? _progressTimer;
  Timer? _hideTimer;

  late int _index;
  bool _loading = true;
  bool _playing = false;
  bool _buffering = true;
  bool _started = false;
  bool _completed = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  String? _errorText;
  bool _errorSuggestsExo = false;
  List<ExternalSubtitle> _externalSubs = const [];
  bool _defaultSubApplied = false;

  /// 在线挂载字幕是否已在本页生效（G1）：生效时默认外挂轨不抢，
  /// 卸载／关掉时恢复默认外挂轨选择。
  bool _onlineSubApplied = false;
  String _subtitleLabel = '关闭';

  /// 红果弹幕（运维三件批件二）：时间轴／调度／开关／设置与
  /// EXO 页同一套实现与同一份落盘偏好，两核表现一致。取数器
  /// 为空 = 本次入口不是红果内容，整套不启用。
  final DanmakuTimeline _danmaku = DanmakuTimeline();
  final ValueNotifier<Duration> _danmakuPosition = ValueNotifier(Duration.zero);
  DanmakuLoader? _danmakuLoader;
  bool _danmakuEnabled = DanmakuPreference.defaultEnabled;
  DanmakuSettings _danmakuSettings = const DanmakuSettings();
  Timer? _danmakuProgressTimer;

  /// 画面模式（铺满批）：与 EXO 面同一份落盘状态（loadMode＋
  /// loadFillScreen 推导，见 _bootstrap），默认等比铺满。
  PlayerDisplayMode _displayMode = PlayerDisplayMode.fit;

  /// 画质增强（VodPlus 融合批）：Anime4K 着色器档位，落盘记忆、
  /// 改档即时写 libmpv 的 glsl-shaders 属性；默认关。
  Anime4kPreset _anime4k = Anime4kPreset.off;
  double _rate = 1.0;
  bool _controlsVisible = true;
  Map<String, dynamic>? _saved;
  // 观影心跳：只计有效时长（暂停/缓冲/位置不前进/seek 跳变不计）。
  final WatchHeartbeat _heartbeat = WatchHeartbeat();
  int _loadGeneration = 0;
  final Set<String> _triedLineFlags = <String>{};
  final Set<int> _triedEpisodeIndexes = <int>{};
  (int, Duration)? _lineSwitchResume;
  bool _disposed = false;

  /// 片头片尾（影视侧补全）：与短剧播放页同一份落盘偏好
  /// （[IntroOutroSkipStore]：按剧存秒数、总开关共享），起播时改写
  /// 起始位置、按秒粒度判片尾；判定规约见 intro_outro_skip.dart。
  IntroOutroSkipSettings _skipSettings = const IntroOutroSkipSettings();
  bool _skipEnabled = true;
  final Set<String> _outroSkipFired = <String>{};

  @override
  void initState() {
    super.initState();
    _index = widget.eps.isEmpty
        ? 0
        : widget.startIndex.clamp(0, widget.eps.length - 1);
    _sources = EpisodeSourceCache(
      loader: (episode) async {
        // 自带核心番茄取流失败走红果兜底，与 EXO 整页同口径；
        // 站 loader 不兜（剧名重名串台）。
        if (widget.contentLoader != null) {
          return EpisodeSource.fromResponse(
            await widget.contentLoader!(episode),
          );
        }
        final index = widget.eps.indexOf(episode);
        return episodeSourceWithHongguoFallback(
          primary: () async => EpisodeSource.fromResponse(
            await ApiClient.instance.content(
              episode.itemId,
              tab: '短剧',
              mode: 'stream',
              timeout: ApiClient.dramaPlayTimeout,
            ),
          ),
          seriesTitle: widget.title,
          episodeIndex: index >= 0 ? index : _index,
        );
      },
    );
    _history = PlayerHistory(widget.historyStore ?? LibraryStore.instance);
    WidgetsBinding.instance.addObserver(this);
    mountedSubtitle.addListener(_onMountedSubtitleChanged);
    PlayerMenuPreferences.subtitleVisible.addListener(
      _onSubtitleVisibleChanged,
    );
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _onProgressTick();
    });
    _setupDanmaku();
    unawaited(_loadSkipSettings());
    unawaited(_loadAnime4k());
    unawaited(_bootstrap());
  }

  /// 弹幕装配（仅红果入口）：调度器与 EXO 页同构——回包并进
  /// 时间轴、超限裁剪回告调度器；1 秒心跳喂进度补数（与 EXO
  /// 页同节流，不挂高频位置流）。
  void _setupDanmaku() {
    final fetcher = widget.danmakuFetcher;
    if (fetcher == null) return;
    _danmakuLoader = DanmakuLoader(
      fetch: fetcher,
      onLoad: (page) {
        if (_disposed || !mounted) return;
        setState(() {
          final retention = _danmaku.load(
            page,
            focusMs: _position.inMilliseconds,
          );
          if (retention.dropped) {
            _danmakuLoader?.noteRetainedRange(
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
    unawaited(_loadDanmakuPreferences());
    _danmakuProgressTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_danmakuEnabled || !_playing || _buffering || _errorText != null) {
        return;
      }
      _danmakuLoader?.onProgress(_position.inMilliseconds);
    });
  }

  Future<void> _loadDanmakuPreferences() async {
    try {
      final enabled = await DanmakuPreference.load();
      final settings = await DanmakuSettings.load();
      if (_disposed || !mounted) return;
      setState(() {
        _danmakuEnabled = enabled;
        _danmakuSettings = settings;
      });
      _danmakuLoader?.setEnabled(enabled);
    } catch (_) {
      // 偏好读不到保持默认开启，不挡播放。
    }
  }

  void _toggleDanmaku() {
    final next = !_danmakuEnabled;
    setState(() => _danmakuEnabled = next);
    _danmakuLoader?.setEnabled(next);
    unawaited(DanmakuPreference.save(next));
  }

  void _showDanmakuSettings() {
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.black87,
      builder: (_) => SafeArea(
        child: PlayletDanmakuSettingsPanel(
          settings: _danmakuSettings,
          landscape: landscape,
          onChanged: (settings) {
            if (!mounted) return;
            setState(() => _danmakuSettings = settings);
            unawaited(DanmakuSettings.save(settings));
          },
          onReset: () {
            if (!mounted) return;
            setState(() => _danmakuSettings = const DanmakuSettings());
            unawaited(DanmakuSettings.save(const DanmakuSettings()));
          },
        ),
      ),
    );
  }

  Future<void> _bootstrap() async {
    try {
      _saved = await _history.load(widget.bookId);
    } catch (_) {
      // 本机历史读不到不挡起播（与 PlayerPage 同口径）。
      _saved = null;
    }
    if (_disposed) return;
    // 画面模式与 EXO 面同推导（见 _loadDisplayMode）：并发加载、
    // 不挡起播，读完 setState 换 fit 即可。
    unawaited(_loadDisplayMode());
    if (widget.eps.isEmpty) {
      setState(() {
        _loading = false;
        _errorText = '没有可播放的集数';
      });
      return;
    }
    await _loadEpisode(_index);
  }

  /// 画面模式推导（PlayerPage._loadPanelPreferences 同口径）：
  /// 存过档位按档位、没存过按撑满开关（默认铺满）。偏好读不到
  /// 就保持默认等比铺满，不挡起播。
  Future<void> _loadDisplayMode() async {
    try {
      final portrait =
          MediaQuery.orientationOf(context) == Orientation.portrait;
      final fillScreen = await PlayerPanelPreferences.loadFillScreen(
        portrait: portrait,
      );
      final savedMode = await PlayerDisplayPreferences.loadMode();
      if (_disposed || !mounted) return;
      setState(() {
        _displayMode = savedMode != null && savedMode.appliableNow
            ? savedMode
            : fillScreen
            ? PlayerDisplayMode.zoom
            : PlayerDisplayMode.fit;
      });
    } catch (_) {
      // 偏好读不到：保持默认等比铺满。
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // MPV 页本批不做后台播放：切后台即暂停（EXO 页的悬浮窗／
    // 后台播放能力不随内核切换带过来，见报告能力差表）。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_player?.pause());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _loadGeneration++;
    mountedSubtitle.removeListener(_onMountedSubtitleChanged);
    PlayerMenuPreferences.subtitleVisible.removeListener(
      _onSubtitleVisibleChanged,
    );
    unawaited(_persistProgress());
    _progressTimer?.cancel();
    _danmakuProgressTimer?.cancel();
    _danmakuLoader?.dispose();
    _danmakuPosition.dispose();
    _hideTimer?.cancel();
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    WidgetsBinding.instance.removeObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    final player = _player;
    _player = null;
    if (player != null) unawaited(player.dispose());
    super.dispose();
  }

  // ── 取源与起播 ─────────────────────────────────────────────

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

  /// 读片头片尾偏好（总开关 + 本剧秒数）。读不到按关闭处理，不挡起播。
  Future<void> _loadSkipSettings() async {
    try {
      final enabled = await IntroOutroSkipStore.loadEnabled();
      final settings = await IntroOutroSkipStore.loadFor(widget.bookId);
      if (_disposed) return;
      setState(() {
        _skipEnabled = enabled;
        _skipSettings = settings;
      });
    } catch (_) {
      // 偏好读不出来就按「不跳」播，不影响出画面。
    }
  }

  /// 起播位置叠加片头：续播点已越过片头时保持续播点不动（绝不回拉）。
  Duration? _withIntroSkip(Duration? resume) {
    final targetMs = introSkipTargetMs(
      enabled: _skipEnabled,
      settings: _skipSettings,
      startMs: resume?.inMilliseconds ?? 0,
      // 起播时总时长还未知：按「片头先行」口径判，比例抑制等时长出来
      // 再在片尾那边生效。
      durationMs: 0,
    );
    if (targetMs == null) return resume;
    return Duration(milliseconds: targetMs);
  }

  /// 片尾判定：命中就 seek 到总时长，走既有的完播 → 自动连播那条路
  /// （不另起一套切集逻辑）。末集不跳，让它自然播完。
  void _maybeSkipOutro(Duration position) {
    if (!_skipEnabled || _completed) return;
    if (_index < 0 || _index >= widget.eps.length) return;
    final episode = widget.eps[_index];
    if (_outroSkipFired.contains(episode.itemId)) return;
    final player = _player;
    if (player == null) return;
    final durationMs = _duration.inMilliseconds;
    if (!outroSkipDue(
      enabled: _skipEnabled,
      settings: _skipSettings,
      positionMs: position.inMilliseconds,
      durationMs: durationMs,
      hasNextEpisode: _index + 1 < widget.eps.length,
    )) {
      return;
    }
    _outroSkipFired.add(episode.itemId);
    unawaited(player.seek(Duration(milliseconds: durationMs)));
  }

  /// 片头片尾设置弹窗（与短剧播放页同一个弹窗组件），存本剧并立即生效。
  Future<void> _showSkipSettings() async {
    final saved = await showSkipSettingsDialog(
      context,
      introSeconds: _skipEnabled ? _skipSettings.introSeconds : 0,
      outroSeconds: _skipEnabled ? _skipSettings.outroSeconds : 0,
    );
    if (saved == null || _disposed) return;
    final next = IntroOutroSkipSettings(
      introSeconds: saved.$1,
      outroSeconds: saved.$2,
    );
    setState(() {
      _skipSettings = next;
      _skipEnabled = true;
      _outroSkipFired.clear();
    });
    await IntroOutroSkipStore.saveFor(widget.bookId, next);
    await IntroOutroSkipStore.saveEnabled(true);
  }

  /// 读画质增强偏好（VodPlus 融合批）。读盘失败按「关」处理。
  Future<void> _loadAnime4k() async {
    final preset = await loadAnime4kPreset();
    if (_disposed || !mounted) return;
    if (preset != _anime4k) setState(() => _anime4k = preset);
    await _applyAnime4k();
  }

  /// 改档：内存即时生效 + 落盘 + 写 mpv 属性。
  Future<void> _setAnime4k(Anime4kPreset preset) async {
    if (_disposed) return;
    setState(() => _anime4k = preset);
    unawaited(saveAnime4kPreset(preset));
    await _applyAnime4k();
    _pokeControls();
  }

  /// 把当前档位的 GLSL 串联串交给 libmpv 的 `glsl-shaders` 属性。
  /// 播放器还没起来（或不是 NativePlayer）时静默跳过，下次起播补上。
  Future<void> _applyAnime4k() async {
    final player = _player;
    if (player == null) return;
    final platform = player.platform;
    if (platform is! mk.NativePlayer) return;
    try {
      final cacheDir = await getTemporaryDirectory();
      final chain = await anime4kShaderChain(
        _anime4k,
        cacheDir: Directory(cacheDir.path),
      );
      await platform.setProperty('glsl-shaders', chain);
    } catch (error) {
      // 着色器没挂上不挡播放（关掉档位就恢复原样）。
      AppLog.w('mpv', 'Anime4K 画质增强设置失败：$error');
    }
  }

  /// 画质增强档位选择面板。
  Future<void> _showAnime4kSheet() async {
    final picked = await showModalBottomSheet<Anime4kPreset>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(dense: true, title: Text('画质增强（Anime4K）')),
            for (final preset in Anime4kPreset.values)
              ListTile(
                leading: Icon(
                  preset == _anime4k
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                ),
                title: Text(preset.label),
                subtitle: preset.description.isEmpty
                    ? null
                    : Text(preset.description),
                onTap: () => Navigator.of(context).pop(preset),
              ),
          ],
        ),
      ),
    );
    if (picked != null && picked != _anime4k) unawaited(_setAnime4k(picked));
  }

  Future<void> _loadEpisode(int index, {bool autoLineSwitch = false}) async {
    if (index < 0 || index >= widget.eps.length) return;
    if (!autoLineSwitch) {
      _triedLineFlags.clear();
      _triedEpisodeIndexes.clear();
    }
    final generation = ++_loadGeneration;
    await _persistProgress();
    if (_disposed || generation != _loadGeneration) return;
    // 切集后心跳按本集重计（完播「有效观看比」按集算，不跨集累加）。
    _heartbeat.reset();
    setState(() {
      _index = index;
      _loading = true;
      _buffering = true;
      _started = false;
      _completed = false;
      _errorText = null;
      _errorSuggestsExo = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _externalSubs = const [];
      _defaultSubApplied = false;
      _onlineSubApplied = false;
      _subtitleLabel = '关闭';
    });
    // 弹幕切集：整池作废后按本集 vid 与续播起点重灌（与 EXO 页
    // 的 _startDanmakuForEpisode 同口径）。
    _danmaku.reset();
    _danmakuPosition.value = Duration.zero;
    final episode = widget.eps[index];
    _danmakuLoader?.reset(
      vid: episode.itemId,
      startMs: _resumeStartFor(index)?.inMilliseconds ?? 0,
    );
    try {
      final offline = await _offlineSource(episode);
      final source = offline ?? await _sources.request(episode).future;
      if (_disposed || generation != _loadGeneration) return;
      if (offline != null && source.keyHex.isNotEmpty) {
        // 离线缓存是加密字节，解密在 EXO 宿主里，libmpv 读不了。
        setState(() {
          _loading = false;
          _errorText = '这集是加密保存的离线文件，MPV 内核暂时解不了，请切回 EXO 播放';
          _errorSuggestsExo = true;
        });
        return;
      }
      await LoopbackPreheat.instance.ensureForUrl(source.url);
      final subs = await prepareMpvSubtitles(source);
      if (_disposed || generation != _loadGeneration) return;
      final player = await _ensurePlayer();
      if (player == null) return; // _ensurePlayer 已置错误态
      final start = _withIntroSkip(_resumeStartFor(index));
      await player.open(
        mk.Media(source.url, httpHeaders: source.headers, start: start),
        play: true,
      );
      if (_disposed || generation != _loadGeneration) return;
      try {
        _rate = await PlayerPreferences.loadPlaybackRate();
        await player.setRate(_rate);
      } catch (_) {
        // 倍速套不上不挡播放。
      }
      setState(() {
        _externalSubs = subs;
        _loading = false;
      });
      // 在线挂载已在入页前挂好时（详情预取／自动挂载），本集取到
      // 外挂轨后立即挂上，不等默认轨；无挂载时本调用是空操作。
      unawaited(_applyMountedSubtitle());
      _pokeControls();
    } catch (error, stack) {
      AppLog.w('mpv', 'MPV 起播失败', error: error, stack: stack);
      if (_disposed || generation != _loadGeneration) return;
      _evictFailedSource(episode);
      if (_tryAlternateLine()) return;
      setState(() {
        _loading = false;
        _errorText = '视频加载失败，可能是网络不稳定或这条线路暂时不可用，可以重试或切回 EXO 播放';
        _errorSuggestsExo = true;
      });
    }
  }

  /// 线路失效自动切换（2026-12-20 用户令全部区域）：当前线
  /// 判死切下一条没试过的线路同序号集，位置带过去续播；
  /// 全部试完回 false 交既有报错。快播完不换线。
  bool _tryAlternateLine() {
    if (_disposed || _index < 0 || _index >= widget.eps.length) return false;
    if (_duration > Duration.zero &&
        _position > Duration.zero &&
        _duration - _position <= const Duration(seconds: 5)) {
      return false;
    }
    _triedLineFlags.add(episodeLineFlag(widget.eps[_index].itemId));
    _triedEpisodeIndexes.add(_index);
    final alternate = alternateLineEpisodeIndex(
      [for (final ep in widget.eps) ep.itemId],
      _index,
      _triedLineFlags,
      triedIndexes: _triedEpisodeIndexes,
    );
    if (alternate == null) return false;
    if (_position > Duration.zero) {
      _lineSwitchResume = (alternate, _position);
    }
    unawaited(_loadEpisode(alternate, autoLineSwitch: true));
    return true;
  }

  /// 失败逐出：页内取址缓存与页外解析缓存（站源）一起逐出本集，
  /// 否则手动重试会原样命中同一条死地址（本页没有 EXO 页的
  /// 静默回退阶梯，重试重新取址是唯一的自动备路）。
  void _evictFailedSource(Chapter episode) {
    _sources.invalidate(episode.itemId);
    widget.onSourceFailed?.call(episode);
  }

  /// 续播起点：显式入口位置只对入页那一集生效；其余按统一判定
  /// （集对上才套位置、看完不续）读本机历史——与内嵌播放同一套
  /// PlaybackResume.resumePositionForEpisode。
  Duration? _resumeStartFor(int index) {
    final anchor = _lineSwitchResume;
    if (anchor != null && anchor.$1 == index) return anchor.$2;
    if (index == widget.startIndex && widget.startPosition != null) {
      return widget.startPosition;
    }
    return PlaybackResume.resumePositionForEpisode(
      saved: _saved,
      episodes: widget.eps,
      episodeIndex: index,
    );
  }

  Future<mk.Player?> _ensurePlayer() async {
    if (_player != null) return _player;
    try {
      mk.MediaKit.ensureInitialized();
      final player = mk.Player(
        configuration: const mk.PlayerConfiguration(
          title: 'fanren-mpv',
          logLevel: mk.MPVLogLevel.error,
        ),
      );
      await player.setPlaylistMode(mk.PlaylistMode.none);
      _controller = mkv.VideoController(player);
      _player = player;
      _wirePlayer(player);
      unawaited(_applyAnime4k());
      return player;
    } catch (error, stack) {
      AppLog.w('mpv', 'MPV 内核启动失败', error: error, stack: stack);
      if (!_disposed) {
        setState(() {
          _loading = false;
          _errorText = 'MPV 内核启动失败，这台设备可能缺少所需组件，请切回 EXO 播放';
          _errorSuggestsExo = true;
        });
      }
      return null;
    }
  }

  void _wirePlayer(mk.Player player) {
    _subscriptions.addAll([
      player.stream.playing.listen((playing) {
        if (_disposed) return;
        setState(() => _playing = playing);
      }),
      player.stream.buffering.listen((buffering) {
        if (_disposed) return;
        setState(() => _buffering = buffering);
      }),
      player.stream.position.listen((position) {
        if (_disposed) return;
        // 弹幕层的位置校准走 ValueNotifier（不触发整页 setState），
        // 层内帧时钟在两次回报之间外推。
        _danmakuPosition.value = position;
        if (position.inSeconds != _position.inSeconds) {
          setState(() => _position = position);
        }
        if (!_started && position > Duration.zero) {
          setState(() => _started = true);
        }
        _maybeSkipOutro(position);
      }),
      player.stream.duration.listen((duration) {
        if (_disposed) return;
        if (duration != _duration) setState(() => _duration = duration);
        if (!_started && duration > Duration.zero) {
          setState(() => _started = true);
        }
        _applyDefaultSubtitleOnce();
      }),
      player.stream.completed.listen((completed) {
        if (_disposed || !completed) return;
        unawaited(_onCompleted());
      }),
      player.stream.error.listen((error) {
        if (_disposed || error.isEmpty) return;
        AppLog.w('mpv', 'MPV 播放错误：$error');
        if (_errorText != null) return;
        if (_index >= 0 && _index < widget.eps.length) {
          _evictFailedSource(widget.eps[_index]);
        }
        if (_tryAlternateLine()) return;
        setState(() {
          _errorText = '播放中断了，可能是网络不稳定或这条线路暂时不可用，可以重试或切回 EXO 播放';
          _errorSuggestsExo = true;
        });
      }),
    ]);
  }

  void _applyDefaultSubtitleOnce() {
    if (_defaultSubApplied || _onlineSubApplied) {
      return;
    }
    // 字幕显示总开关关着时不自动挂任何字幕（已关过的用户不强改）。
    if (!PlayerMenuPreferences.subtitleVisible.value) return;
    final picked = pickDefaultExternalSubtitle(_externalSubs);
    if (picked != null) {
      _defaultSubApplied = true;
      unawaited(_selectExternalSubtitle(picked));
      return;
    }
    // 无外挂可挂时补内嵌轨默认选中：宿主默认不一定选内嵌轨。
    // 轨道未就绪（空表）时不标记已应用，等下一次时长回调再试。
    final player = _player;
    if (player == null) return;
    final embedded = player.state.tracks.subtitle
        .where((track) => track.id != 'no' && track.id != 'auto')
        .toList();
    if (embedded.isEmpty) return;
    _defaultSubApplied = true;
    mk.SubtitleTrack? chosen;
    for (final track in embedded) {
      final lang = (track.language ?? '').toLowerCase();
      final title = (track.title ?? '').toLowerCase();
      if (defaultSubtitleLangPrefs.any(
        (pref) => lang.startsWith(pref) || title.startsWith(pref),
      )) {
        chosen = track;
        break;
      }
    }
    chosen ??= embedded.firstWhere(
      (track) =>
          (track.title ?? '').contains('中文') ||
          (track.title ?? '').contains('简体') ||
          (track.title ?? '').contains('繁体'),
      orElse: () => embedded.first,
    );
    unawaited(_selectEmbeddedSubtitle(chosen));
  }

  /// 字幕显示总开关 live 联动：关=立即停掉当前字幕轨；开=重走
  /// 在线挂载→默认外挂/内嵌轨的默认选中（开关在设置页改时本页也跟上）。
  void _onSubtitleVisibleChanged() {
    if (_disposed) return;
    if (!PlayerMenuPreferences.subtitleVisible.value) {
      final player = _player;
      if (player != null) {
        unawaited(() async {
          try {
            await player.setSubtitleTrack(mk.SubtitleTrack.no());
          } catch (_) {}
          if (!_disposed) setState(() => _subtitleLabel = '关闭');
        }());
      }
      return;
    }
    _onlineSubApplied = false;
    _defaultSubApplied = false;
    unawaited(_applyMountedSubtitle());
    _applyDefaultSubtitleOnce();
  }

  Future<void> _selectEmbeddedSubtitle(mk.SubtitleTrack track) async {
    final player = _player;
    if (player == null) return;
    try {
      await player.setSubtitleTrack(track);
      if (!_disposed) {
        setState(
          () => _subtitleLabel = (track.title?.isNotEmpty ?? false)
              ? track.title!
              : (track.language?.isNotEmpty ?? false)
              ? track.language!
              : '内嵌字幕',
        );
      }
    } catch (_) {
      // 字幕挂不上不挡播放。
    }
  }

  /// 在线挂载字幕面接（G1）：监听 `mountedSubtitle`，有值时把
  /// 缓存文件包成 `ExternalSubtitle(file://…)` 走现有
  /// `_selectExternalSubtitle`（MPV/libass 原生吃 ASS）；变
  /// null／关掉／无 cue 时恢复默认外挂轨选择。缓存文件尚在
  /// 落盘（下载刚返回）时不标记已应用，默认轨先顶上，下一次
  /// 挂载变化再挂。
  void _onMountedSubtitleChanged() {
    unawaited(_applyMountedSubtitle());
  }

  Future<void> _applyMountedSubtitle() async {
    if (_disposed) return;
    // 字幕显示总开关关着时不挂在线字幕（开关再打开时由
    // _onSubtitleVisibleChanged 重走本调用）。
    if (!PlayerMenuPreferences.subtitleVisible.value) return;
    final generation = _loadGeneration;
    final mounted = mountedSubtitle.value;
    if (mounted == null || !mounted.enabled || mounted.cues.isEmpty) {
      if (_onlineSubApplied) _restoreDefaultSubtitle();
      return;
    }
    // 同步占位：在线字幕优先，默认轨不再抢；文件凭据无效时
    // 下面再放开回落默认轨。
    _onlineSubApplied = true;
    _defaultSubApplied = true;
    final ext = await mpvExternalSubtitleForMounted(mounted);
    if (_disposed || generation != _loadGeneration) return;
    if (ext == null) {
      _onlineSubApplied = false;
      _defaultSubApplied = false;
      _applyDefaultSubtitleOnce();
      return;
    }
    await _selectExternalSubtitle(ext);
  }

  void _restoreDefaultSubtitle() {
    if (!PlayerMenuPreferences.subtitleVisible.value) return;
    _onlineSubApplied = false;
    _defaultSubApplied = false;
    final picked = pickDefaultExternalSubtitle(_externalSubs);
    if (picked != null) {
      _defaultSubApplied = true;
      unawaited(_selectExternalSubtitle(picked));
      return;
    }
    final player = _player;
    if (player == null) return;
    unawaited(() async {
      try {
        await player.setSubtitleTrack(mk.SubtitleTrack.no());
      } catch (_) {}
      if (!_disposed) setState(() => _subtitleLabel = '关闭');
    }());
  }

  Future<void> _selectExternalSubtitle(ExternalSubtitle sub) async {
    final player = _player;
    if (player == null) return;
    try {
      await player.setSubtitleTrack(
        mk.SubtitleTrack.uri(sub.url, title: sub.label, language: sub.lang),
      );
      if (!_disposed) setState(() => _subtitleLabel = sub.label);
    } catch (_) {
      // 字幕挂不上不挡播放。
    }
  }

  // ── 进度落盘（与 PlayerPage 同条目形状） ──────────────────

  void _onProgressTick() {
    _heartbeat.tick(
      at: DateTime.now(),
      positionSeconds: _position.inMilliseconds / 1000.0,
      playing: _playing && !_buffering && _started,
    );
    unawaited(_persistProgress());
  }

  Future<void> _persistProgress() async {
    if (!_started || _index < 0 || _index >= widget.eps.length) return;
    final durationMs = _duration > Duration.zero ? _duration.inMilliseconds : 0;
    final rawPositionMs = _position.inMilliseconds;
    final positionMs = durationMs > 0
        ? rawPositionMs.clamp(0, durationMs)
        : (rawPositionMs < 0 ? 0 : rawPositionMs);
    final entry = <String, dynamic>{
      'id': widget.bookId,
      'kind': widget.kind,
      'title': widget.title,
      'bookId': widget.bookId,
      'seriesId': widget.bookId,
      'episodeId': widget.eps[_index].itemId,
      'chapterId': widget.eps[_index].itemId,
      'episode': _index,
      'progress': durationMs > 0 ? positionMs / durationMs : 0.0,
      'position': positionMs / 1000,
      'duration': durationMs / 1000,
      'maxScroll': durationMs / 1000,
      'cover': widget.cover,
      'source': widget.sourceScopeId == null
          ? 'fanqie'
          : 'engine:${widget.sourceScopeId}',
      'completed': isCompleted(
        positionSeconds: positionMs / 1000,
        durationSeconds: durationMs / 1000,
        effectiveSeconds: _heartbeat.totalCredited,
      ),
      'time': DateTime.now().millisecondsSinceEpoch,
    };
    _saved = entry;
    final seconds = _heartbeat.drain();
    try {
      await _history.save(entry, watchedSeconds: seconds);
    } catch (_) {
      // 落盘失败不挡播放（与 PlayerHistory 调用方同口径）。
    }
  }

  Future<void> _onCompleted() async {
    // 先按完播落盘：位置＝时长，统一判定下次打开从头播。
    _position = _duration;
    await _persistProgress();
    if (_disposed) return;
    var autoAdvance = false;
    try {
      autoAdvance = await PlayerPreferences.loadAutoAdvance();
    } catch (_) {}
    if (_disposed) return;
    if (autoAdvance && _index + 1 < widget.eps.length) {
      await _loadEpisode(_index + 1);
    } else {
      setState(() => _completed = true);
    }
  }

  // ── 交互与界面 ─────────────────────────────────────────────

  void _pokeControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _hideTimer?.cancel();
    _hideTimer = Timer(UnifiedChromeSpec.controlsHideDelay, () {
      if (!_disposed && _playing && _errorText == null) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _pokeControls();
  }

  Future<void> _togglePlay() async {
    final player = _player;
    if (player == null) return;
    if (_completed) {
      await player.seek(Duration.zero);
      setState(() => _completed = false);
      await player.play();
      return;
    }
    if (_playing) {
      await player.pause();
      unawaited(_persistProgress());
    } else {
      await player.play();
    }
    _pokeControls();
  }

  void _switchToExo() {
    unawaited(_persistProgress());
    widget.onFallbackToExo(_index, _started ? _position : null);
  }

  Future<void> _showKernelDialog() async {
    final selected = await showDialog<PlaybackKernel>(
      context: context,
      builder: (context) => XpAlertDialog(
        title: const Text('播放器内核'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final kernel in PlaybackKernel.values)
              RadioListTile<PlaybackKernel>(
                value: kernel,
                groupValue: PlaybackKernel.mpv,
                title: Text(kernel.label),
                subtitle: Text(kernel.description),
                onChanged: (value) => Navigator.of(context).pop(value),
              ),
          ],
        ),
      ),
    );
    if (selected == null || selected == PlaybackKernel.mpv) return;
    await PlayerPreferences.setKernel(selected);
    if (!mounted) return;
    if (selected == PlaybackKernel.mdk && widget.onSwitchToMdk != null) {
      unawaited(_persistProgress());
      widget.onSwitchToMdk!(_index, _started ? _position : null);
      return;
    }
    _switchToExo();
  }

  Future<void> _showSubtitleSheet() async {
    final player = _player;
    if (player == null) return;
    final embedded = player.state.tracks.subtitle
        .where((track) => track.id != 'no' && track.id != 'auto')
        .toList();
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('字幕')),
            ListTile(
              leading: Icon(
                _subtitleLabel == '关闭'
                    ? Icons.check
                    : Icons.subtitles_off_outlined,
              ),
              title: const Text('关闭字幕'),
              onTap: () async {
                Navigator.of(context).pop();
                // 选单里关字幕=把显示总开关也关掉：以后起播不自动挂，
                // 再想开进选单点一条字幕或去设置页开。
                unawaited(PlayerMenuPreferences.setSubtitleVisible(false));
                await player.setSubtitleTrack(mk.SubtitleTrack.no());
                if (!_disposed) setState(() => _subtitleLabel = '关闭');
              },
            ),
            for (final sub in _externalSubs)
              ListTile(
                leading: Icon(
                  _subtitleLabel == sub.label
                      ? Icons.check
                      : Icons.subtitles_outlined,
                ),
                title: Text('外挂字幕 · ${sub.label}'),
                onTap: () async {
                  Navigator.of(context).pop();
                  unawaited(PlayerMenuPreferences.setSubtitleVisible(true));
                  await _selectExternalSubtitle(sub);
                },
              ),
            for (final track in embedded)
              ListTile(
                leading: const Icon(Icons.subtitles_outlined),
                title: Text(
                  (track.title?.isNotEmpty ?? false)
                      ? track.title!
                      : (track.language?.isNotEmpty ?? false)
                      ? track.language!
                      : '内嵌字幕 ${track.id}',
                ),
                onTap: () async {
                  Navigator.of(context).pop();
                  unawaited(PlayerMenuPreferences.setSubtitleVisible(true));
                  try {
                    await player.setSubtitleTrack(track);
                    if (!_disposed) {
                      setState(
                        () => _subtitleLabel =
                            track.title ?? track.language ?? '内嵌字幕',
                      );
                    }
                  } catch (_) {}
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _showEpisodeSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: widget.eps.length,
          itemBuilder: (context, i) {
            final ep = widget.eps[i];
            return ListTile(
              leading: Icon(
                i == _index
                    ? Icons.play_circle_fill
                    : Icons.play_circle_outline,
              ),
              title: Text(
                ep.title.isNotEmpty ? ep.title : '第 ${i + 1} 集',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () {
                Navigator.of(context).pop();
                if (i != _index) unawaited(_loadEpisode(i));
              },
            );
          },
        ),
      ),
    );
  }

  /// 画面模式切换（铺满批）：与 EXO 面 PlayerPage._setDisplayMode
  /// 同两支落盘（saveMode＋saveFillScreen），两面互通；三档含拉伸。
  void _setDisplayMode(PlayerDisplayMode mode) {
    setState(() => _displayMode = mode);
    unawaited(PlayerDisplayPreferences.saveMode(mode));
    unawaited(
      PlayerPanelPreferences.saveFillScreen(mode != PlayerDisplayMode.fit),
    );
    _pokeControls();
  }

  void _cycleDisplayMode() {
    final appliable = PlayerDisplayMode.values
        .where((mode) => mode.appliableNow)
        .toList();
    final next =
        appliable[(appliable.indexOf(_displayMode) + 1) % appliable.length];
    _setDisplayMode(next);
  }

  void _cycleRate() {
    final rates = PlayerPreferences.playbackRates;
    final current = rates.indexOf(_rate);
    final next = rates[(current + 1) % rates.length];
    setState(() => _rate = next);
    unawaited(() async {
      await _player?.setRate(next);
      await PlayerPreferences.savePlaybackRate(next);
    }());
    _pokeControls();
  }

  String _fmt(Duration d) {
    final total = d.inSeconds < 0 ? 0 : d.inSeconds;
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final episodeLabel = widget.eps.length > 1 ? '第 ${_index + 1} 集' : '';
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: _toggleControls,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_controller != null)
              mkv.Video(
                controller: _controller!,
                controls: null,
                // 画面模式（铺满批）：默认等比铺满 cover，可在
                // 「更多」菜单切回完整画面 contain，与 EXO 互通。
                fit: mpvVideoFitForMode(_displayMode),
                // 统一规格写死黑填充，防默认漂移露出非黑留带。
                fill: UnifiedChromeSpec.stageFillColor,
              )
            else
              const ColoredBox(color: Colors.black),
            // 红果弹幕层（运维三件批件二）：与 EXO 页同一渲染层，
            // 只在红果入口（danmakuFetcher 非空）时叠；条目为空
            // 时层内自然不画。
            if (widget.danmakuFetcher != null)
              Positioned.fill(
                child: PlayletDanmakuLayer(
                  entries: _danmaku.entries,
                  position: _danmakuPosition,
                  rate: _rate,
                  playing: _playing && !_buffering,
                  enabled: _danmakuEnabled,
                  landscape:
                      MediaQuery.orientationOf(context) ==
                      Orientation.landscape,
                  settings: _danmakuSettings,
                ),
              ),
            if ((_loading || _buffering) && _errorText == null)
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            if (_errorText != null) _buildErrorSurface(),
            if (_errorText == null && _completed)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      '已播完',
                      style: TextStyle(color: Colors.white, fontSize: 16),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => unawaited(_togglePlay()),
                      icon: const Icon(Icons.replay),
                      label: const Text('重新播放'),
                    ),
                  ],
                ),
              ),
            if (_controlsVisible && _errorText == null) ...[
              _buildTopBar(episodeLabel),
              _buildBottomBar(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildErrorSurface() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.white70, size: 44),
            const SizedBox(height: 14),
            Text(
              _errorText!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: const Text('返回'),
                ),
                OutlinedButton(
                  onPressed: () => unawaited(_loadEpisode(_index)),
                  child: const Text('重试'),
                ),
                if (_errorSuggestsExo)
                  FilledButton(
                    onPressed: _switchToExo,
                    child: const Text('切回 EXO 播放'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(String episodeLabel) {
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: UnifiedChromeSpec.topGradientColors,
            stops: UnifiedChromeSpec.topGradientStops,
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.white),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (episodeLabel.isNotEmpty)
                      Text(
                        episodeLabel,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Text(
                  'MPV',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(width: 12),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    final maxMs = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds.toDouble()
        : 1.0;
    final valueMs = _position.inMilliseconds
        .clamp(0, _duration.inMilliseconds)
        .toDouble();
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: UnifiedChromeSpec.bottomGradientColors,
            stops: UnifiedChromeSpec.bottomGradientStops,
          ),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const SizedBox(width: 12),
                  Text(
                    _fmt(_position),
                    style: const TextStyle(
                      color: UnifiedChromeSpec.timeCurrentColor,
                      fontSize: 12,
                    ),
                  ),
                  Expanded(
                    // 统一规格显式配色：不设色时 Slider 圆钮/已播轨会
                    // 按 Flutter 回退链吃主题 primary（真机截图紫钮
                    // 的同类漏网），必须写死规格值。
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        activeTrackColor: UnifiedChromeSpec.seekProgressColor(
                          shortSeries: widget.shortSeries,
                        ),
                        inactiveTrackColor: UnifiedChromeSpec.seekTrackColor(
                          shortSeries: widget.shortSeries,
                        ),
                        thumbColor: UnifiedChromeSpec.seekThumbColor(
                          shortSeries: widget.shortSeries,
                        ),
                        trackHeight: UnifiedChromeSpec.seekTrackHeight,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: UnifiedChromeSpec.seekThumbRadius,
                          disabledThumbRadius:
                              UnifiedChromeSpec.seekThumbRadius,
                        ),
                      ),
                      child: Slider(
                        value: valueMs,
                        max: maxMs,
                        onChanged: _duration > Duration.zero
                            ? (value) {
                                setState(
                                  () => _position = Duration(
                                    milliseconds: value.round(),
                                  ),
                                );
                              }
                            : null,
                        onChangeEnd: _duration > Duration.zero
                            ? (value) {
                                final target = Duration(
                                  milliseconds: value.round(),
                                );
                                unawaited(_player?.seek(target));
                                // seek 后弹幕按新位置补数（调度器
                                // 自己清游标重取，与 EXO 页同口径）。
                                _danmakuLoader?.onSeek(target.inMilliseconds);
                                _pokeControls();
                              }
                            : null,
                      ),
                    ),
                  ),
                  Text(
                    _fmt(_duration),
                    style: const TextStyle(
                      color: UnifiedChromeSpec.timeTotalColor,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  IconButton(
                    icon: const Icon(Icons.skip_previous, color: Colors.white),
                    onPressed: _index > 0
                        ? () => unawaited(_loadEpisode(_index - 1))
                        : null,
                  ),
                  IconButton(
                    iconSize: 38,
                    icon: Icon(
                      _playing ? Icons.pause_circle : Icons.play_circle,
                      color: Colors.white,
                    ),
                    onPressed: () => unawaited(_togglePlay()),
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_next, color: Colors.white),
                    onPressed: _index + 1 < widget.eps.length
                        ? () => unawaited(_loadEpisode(_index + 1))
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.subtitles, color: Colors.white),
                    onPressed: () => unawaited(_showSubtitleSheet()),
                  ),
                  TextButton(
                    onPressed: _cycleRate,
                    child: Text(
                      '${_rate}x',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                  PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert, color: Colors.white),
                    onSelected: (value) {
                      if (value == 'kernel') {
                        unawaited(_showKernelDialog());
                      } else if (value == 'episodes') {
                        unawaited(_showEpisodeSheet());
                      } else if (value == 'display') {
                        _cycleDisplayMode();
                      } else if (value == 'danmaku') {
                        _toggleDanmaku();
                      } else if (value == 'danmakuSettings') {
                        _showDanmakuSettings();
                      } else if (value == 'skip') {
                        unawaited(_showSkipSettings());
                      } else if (value == 'anime4k') {
                        unawaited(_showAnime4kSheet());
                      }
                    },
                    itemBuilder: (context) => [
                      const PopupMenuItem(value: 'episodes', child: Text('选集')),
                      PopupMenuItem(
                        value: 'skip',
                        child: Text(
                          _skipEnabled &&
                                  (_skipSettings.introSeconds > 0 ||
                                      _skipSettings.outroSeconds > 0)
                              ? '片头 ${_skipSettings.introSeconds}s · 片尾 ${_skipSettings.outroSeconds}s'
                              : '片头片尾',
                        ),
                      ),
                      PopupMenuItem(
                        value: 'display',
                        child: Text('画面模式 · ${_displayMode.label}'),
                      ),
                      PopupMenuItem(
                        value: 'anime4k',
                        child: Text('画质增强 · ${_anime4k.label}'),
                      ),
                      // 弹幕入口只在红果内容出现（与 EXO 页同口径：
                      // 其他站不显示弹幕入口）。
                      if (widget.danmakuFetcher != null) ...[
                        PopupMenuItem(
                          value: 'danmaku',
                          child: Text(_danmakuEnabled ? '弹幕 · 开' : '弹幕 · 关'),
                        ),
                        const PopupMenuItem(
                          value: 'danmakuSettings',
                          child: Text('弹幕设置'),
                        ),
                      ],
                      const PopupMenuItem(
                        value: 'kernel',
                        child: Text('播放器内核'),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
