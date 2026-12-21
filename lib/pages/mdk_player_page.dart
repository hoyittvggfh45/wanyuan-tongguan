import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:fvp/fvp.dart' as fvp;
import 'package:video_player/video_player.dart';

import '../models/media_item.dart';
import '../services/api_client.dart';
import '../services/app_log.dart';
import '../services/drama_download_store.dart';
import '../services/episode_source_cache.dart';
import '../services/hongguo_fallback.dart';
import '../services/follow_stats.dart';
import '../services/intro_outro_skip.dart';
import '../services/library_store.dart';
import '../services/loopback_preheat.dart';
import '../services/mdk_subtitle_overlay.dart';
import '../services/mounted_subtitle_kernel.dart';
import '../services/playback_fallback.dart';
import '../services/playback_resume.dart';
import '../services/player_history.dart';
import '../services/player_kernel.dart';
import '../services/player_menu_preferences.dart';
import '../services/player_display_preferences.dart';
import '../services/player_preferences.dart';
import '../services/player_tracks.dart';
import '../services/subtitle_online.dart';
import '../services/subtitle_sub_convert.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import '../widgets/player/player_embed_menu.dart' show showSkipSettingsDialog;

/// MDK 内核的全屏播放页（第三内核批）：经 [KernelPlayerPage] 在
/// 用户选了 MDK 内核时构建，与 EXO 的 PlayerPage、MPV 的
/// MpvPlayerPage 三页并列。播放面走官方 video_player 接口，原生
/// 实现由 fvp（libmdk）在本页首次打开时 registerWith 接管——与
/// 火蚁 MdkVideoPane 同一条宿主路线；注册只在本页发生，EXO／
/// MPV 两条既有链不经过 video_player、不受影响。
///
/// 与另两页对齐的契约（逐项同口径，不另起一套）：
/// - 取源：同一个 EpisodeSourceCache loader（contentLoader 优先、
///   缺省 ApiClient.content）＋离线下载优先。
/// - 记忆播放：同一个 PlayerHistory 条目形状、同一套
///   PlaybackResume 位置判定；保存时机同为暂停／切集／完播／退出
///   ＋5 秒心跳。
/// - 回环预热：起播前同样过 LoopbackPreheat.ensureForUrl。
/// - 自动连播：完播后按 PlayerPreferences 的自动连播偏好进下一集。
/// - 画面填充：默认铺满画框（放大裁边、三核同口径），菜单可切
///   回完整显示、留带底色为黑。
/// - 切核：失败或用户在内核对话框里改选时，带当前集与位置经
///   回调回门面重建（切 EXO 走 forceExo、切 MPV 走偏好路由）。
///
/// 本页与另两页的能力差（字幕走外挂叠加、无内嵌轨枚举、无画中
/// 画／后台播放等）见本批报告三核能力差表；遇到 MDK 播不了的
/// 内容（加密离线文件、内核注册／初始化失败、开流失败）一律给
/// 中文原因＋「切回 EXO」入口，英文原文只进日志不上屏。
class MdkPlayerPage extends StatefulWidget {
  const MdkPlayerPage({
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
    required this.onSwitchKernel,
    this.onSourceFailed,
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
  /// 原始参数＋forceExo 重建 PlayerPage 替换本页。
  final void Function(int episodeIndex, Duration? position) onFallbackToExo;

  /// 改选其它偏好内核（如 MPV）：调用方先把偏好落盘，本回调让
  /// 门面以全量原始参数、不带 forceExo 重建，路由按新偏好走。
  final void Function(int episodeIndex, Duration? position) onSwitchKernel;

  /// 本集地址播放失败时回调（见 PlayerPage.onSourceFailed）：
  /// 本页在失败点先逐出自己的 [_sources] 条目，再经此逐出页外
  /// 解析缓存，保证手动重试重新取址。
  final void Function(Chapter episode)? onSourceFailed;

  @override
  State<MdkPlayerPage> createState() => _MdkPlayerPageState();
}

class _MdkPlayerPageState extends State<MdkPlayerPage>
    with WidgetsBindingObserver {
  /// fvp 注册全应用只做一次（与火蚁同口径）：注册失败记住结论，
  /// 后续打开 MDK 页直接落中文错误面，不反复试。
  static bool _fvpRegisterAttempted = false;
  static bool _fvpRegisterFailed = false;

  late final EpisodeSourceCache _sources;
  late final PlayerHistory _history;
  DramaDownloadStore get _downloadStore =>
      widget.store ?? HiveDramaDownloadStore.instance;

  VideoPlayerController? _controller;
  Timer? _progressTimer;
  Timer? _hideTimer;

  late int _index;
  bool _loading = true;
  bool _playing = false;
  bool _buffering = true;
  bool _started = false;
  bool _completed = false;
  bool _completedFired = false;
  bool _errorFired = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  String? _errorText;
  bool _errorSuggestsExo = false;
  List<ExternalSubtitle> _externalSubs = const [];
  bool _defaultSubApplied = false;

  /// 在线挂载字幕是否已在本页生效（G2）：生效时默认外挂轨不抢，
  /// 卸载／关掉时清叠加并恢复默认外挂轨选择。
  bool _onlineSubApplied = false;
  String _subtitleLabel = '关闭';
  List<SubCue> _overlayCues = const [];
  String _overlayText = '';
  double _rate = 1.0;

  /// 画面填充（2026-11-30 用户定版、三核同口径）：默认铺满画框
  /// （放大裁边），菜单里可切回完整显示（留带时底色为黑）。
  bool _fillFrame = true;
  bool _controlsVisible = true;
  Map<String, dynamic>? _saved;
  // 观影心跳：只计有效时长（暂停/缓冲/位置不前进/seek 跳变不计）。
  final WatchHeartbeat _heartbeat = WatchHeartbeat();
  int _loadGeneration = 0;
  final Set<String> _triedLineFlags = <String>{};
  final Set<int> _triedEpisodeIndexes = <int>{};
  (int, Duration)? _lineSwitchResume;
  bool _disposed = false;

  /// 片头片尾：与短剧播放页 / MPV 页同一份落盘偏好（按剧存秒数、
  /// 总开关共享），起播改起始位置、按秒粒度判片尾。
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
    unawaited(_loadSkipSettings());
    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    try {
      _saved = await _history.load(widget.bookId);
    } catch (_) {
      // 本机历史读不到不挡起播（与 PlayerPage 同口径）。
      _saved = null;
    }
    if (_disposed) return;
    if (widget.eps.isEmpty) {
      setState(() {
        _loading = false;
        _errorText = '没有可播放的集数';
      });
      return;
    }
    await _loadEpisode(_index);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // MDK 页不做后台播放：切后台即暂停（与 MPV 页同口径）。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_controller?.pause());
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
    _hideTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _disposeController();
    super.dispose();
  }

  void _disposeController() {
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      controller.removeListener(_onControllerValue);
      unawaited(controller.dispose());
    }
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

  static String? _localFilePath(String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.scheme == 'file') {
      try {
        return uri.toFilePath();
      } catch (_) {
        return null;
      }
    }
    if (uri != null && uri.scheme.isEmpty && url.startsWith('/')) return url;
    return null;
  }

  /// fvp 的原生库名（与其内部加载口径一致）：先探库再注册——
  /// registerWith 本身不立刻碰原生库，库缺失时异常是在它内部的
  /// 异步回调里抛的，外层 try 兜不住；探库失败就直接判注册失败，
  /// 不再调 registerWith，免得未捕获异常漏到界面层。
  static bool _fvpLibraryLoadable() {
    final String name;
    if (Platform.isWindows) {
      name = 'fvp.dll';
    } else if (Platform.isIOS || Platform.isMacOS) {
      name = 'fvp.framework/fvp';
    } else {
      name = 'libfvp.so';
    }
    try {
      DynamicLibrary.open(name);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// fvp 注册（懒做、全应用一次）：video_player 的平台实现切到
  /// MDK。失败回 false，调用方落中文错误面。
  bool _ensureFvpRegistered() {
    if (_fvpRegisterAttempted) return !_fvpRegisterFailed;
    _fvpRegisterAttempted = true;
    if (!_fvpLibraryLoadable()) {
      _fvpRegisterFailed = true;
      AppLog.w('mdk', 'MDK 内核注册失败：原生库加载不了');
      return false;
    }
    try {
      fvp.registerWith();
    } catch (error, stack) {
      _fvpRegisterFailed = true;
      AppLog.w('mdk', 'MDK 内核注册失败', error: error, stack: stack);
    }
    return !_fvpRegisterFailed;
  }

  /// 读片头片尾偏好（总开关 + 本剧秒数）。读不到按「不跳」播。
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
      // 偏好读不出来不挡起播。
    }
  }

  /// 起播位置叠加片头：续播点已越过片头时保持续播点不动（绝不回拉）。
  Duration? _withIntroSkip(Duration? resume) {
    final targetMs = introSkipTargetMs(
      enabled: _skipEnabled,
      settings: _skipSettings,
      startMs: resume?.inMilliseconds ?? 0,
      durationMs: 0,
    );
    if (targetMs == null) return resume;
    return Duration(milliseconds: targetMs);
  }

  /// 片尾判定：命中就 seek 到总时长，走既有的完播 → 自动连播那条路。
  void _maybeSkipOutro(Duration position, Duration duration) {
    if (!_skipEnabled || _completed || _completedFired) return;
    if (_index < 0 || _index >= widget.eps.length) return;
    final episode = widget.eps[_index];
    if (_outroSkipFired.contains(episode.itemId)) return;
    final controller = _controller;
    if (controller == null) return;
    final durationMs = duration.inMilliseconds;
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
    unawaited(controller.seekTo(Duration(milliseconds: durationMs)));
  }

  /// 片头片尾设置弹窗（与另两页同一个组件），存本剧并立即生效。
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
    _disposeController();
    _completedFired = false;
    _errorFired = false;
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
      _overlayCues = const [];
      _overlayText = '';
    });
    final episode = widget.eps[index];
    try {
      final offline = await _offlineSource(episode);
      final source = offline ?? await _sources.request(episode).future;
      if (_disposed || generation != _loadGeneration) return;
      if (offline != null && source.keyHex.isNotEmpty) {
        // 离线缓存是加密字节，解密在 EXO 宿主里，libmdk 读不了。
        setState(() {
          _loading = false;
          _errorText = '这集是加密保存的离线文件，MDK 内核暂时解不了，请切回 EXO 播放';
          _errorSuggestsExo = true;
        });
        return;
      }
      await LoopbackPreheat.instance.ensureForUrl(source.url);
      final subs = await prepareExternalSubtitles(
        source.subs,
        videoUrl: source.url,
      );
      if (_disposed || generation != _loadGeneration) return;
      if (!_ensureFvpRegistered()) {
        setState(() {
          _loading = false;
          _errorText = 'MDK 内核启动失败，这台设备可能缺少所需组件，请切回 EXO 播放';
          _errorSuggestsExo = true;
        });
        return;
      }
      final localPath = _localFilePath(source.url);
      final controller = localPath != null
          ? VideoPlayerController.file(File(localPath))
          : VideoPlayerController.networkUrl(
              Uri.parse(source.url),
              httpHeaders: source.headers,
            );
      _controller = controller;
      controller.addListener(_onControllerValue);
      try {
        await controller.initialize();
      } catch (error, stack) {
        AppLog.w('mdk', 'MDK 初始化失败', error: error, stack: stack);
        if (_disposed || generation != _loadGeneration) return;
        _evictFailedSource(episode);
        if (_tryAlternateLine()) return;
        setState(() {
          _loading = false;
          _errorText = '视频加载失败，可能是网络不稳定或这条线路暂时不可用，可以重试或切回 EXO 播放';
          _errorSuggestsExo = true;
        });
        return;
      }
      if (_disposed || generation != _loadGeneration) return;
      final start = _withIntroSkip(_resumeStartFor(index));
      if (start != null && start > Duration.zero) {
        await controller.seekTo(start);
      }
      try {
        _rate = await PlayerPreferences.loadPlaybackRate();
        await controller.setPlaybackSpeed(_rate);
      } catch (_) {
        // 倍速套不上不挡播放。
      }
      setState(() {
        _externalSubs = subs;
        _loading = false;
      });
      await controller.play();
      // 在线挂载已在入页前挂好时（详情预取／自动挂载），本集先挂
      // 在线字幕再看默认轨；无挂载时本调用是空操作。
      _applyMountedSubtitleToOverlay();
      _applyDefaultSubtitleOnce();
      _pokeControls();
    } catch (error, stack) {
      AppLog.w('mdk', 'MDK 起播失败', error: error, stack: stack);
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
  /// （集对上才套位置、看完不续）读本机历史——与另两页同一套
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

  void _onControllerValue() {
    final controller = _controller;
    if (controller == null || _disposed) return;
    final value = controller.value;
    if (value.hasError && !_errorFired) {
      _errorFired = true;
      AppLog.w('mdk', 'MDK 播放错误：${value.errorDescription ?? ''}');
      if (_index >= 0 && _index < widget.eps.length) {
        _evictFailedSource(widget.eps[_index]);
      }
      if (_tryAlternateLine()) return;
      if (_errorText == null) {
        setState(() {
          _errorText = '播放中断了，可能是网络不稳定或这条线路暂时不可用，可以重试或切回 EXO 播放';
          _errorSuggestsExo = true;
        });
      }
      return;
    }
    final overlay = _overlayCues.isEmpty
        ? ''
        : (subtitleCueAt(_overlayCues, value.position)?.text ?? '');
    final completedNow =
        value.isInitialized &&
        value.duration > Duration.zero &&
        value.position >= value.duration &&
        !value.isPlaying;
    final changed =
        value.isPlaying != _playing ||
        value.isBuffering != _buffering ||
        value.duration != _duration ||
        value.position.inSeconds != _position.inSeconds ||
        overlay != _overlayText;
    _playing = value.isPlaying;
    _buffering = value.isBuffering;
    _duration = value.duration;
    _position = value.position;
    if (value.isInitialized) _maybeSkipOutro(value.position, value.duration);
    if (!_started &&
        (value.position > Duration.zero || value.duration > Duration.zero)) {
      _started = true;
    }
    if (overlay != _overlayText) _overlayText = overlay;
    if (changed && !_disposed) setState(() {});
    if (completedNow && !_completedFired) {
      _completedFired = true;
      unawaited(_onCompleted());
    }
  }

  void _applyDefaultSubtitleOnce() {
    if (_defaultSubApplied || _onlineSubApplied || _externalSubs.isEmpty) {
      return;
    }
    // 字幕显示总开关关着时不自动挂任何字幕（已关过的用户不强改）。
    if (!PlayerMenuPreferences.subtitleVisible.value) return;
    _defaultSubApplied = true;
    final picked = pickDefaultExternalSubtitle(_externalSubs);
    if (picked != null && mdkOverlaySubtitleSupported(picked)) {
      unawaited(_selectOverlaySubtitle(picked, silent: true));
    }
  }

  /// 字幕显示总开关 live 联动：关=立即清掉叠加字幕；开=重走
  /// 在线挂载→默认外挂轨的默认选中（开关在设置页改时本页也跟上）。
  void _onSubtitleVisibleChanged() {
    if (_disposed) return;
    if (!PlayerMenuPreferences.subtitleVisible.value) {
      if (mounted) {
        setState(() {
          _overlayCues = const [];
          _overlayText = '';
          _subtitleLabel = '关闭';
        });
      }
      return;
    }
    _onlineSubApplied = false;
    _defaultSubApplied = false;
    _applyMountedSubtitleToOverlay();
    _applyDefaultSubtitleOnce();
  }

  /// 在线挂载字幕面接（G2）：监听 `mountedSubtitle`，有值时把
  /// `MountedSubtitle.cues` 直转 MDK 的 `SubCue` 列填
  /// `_overlayCues`（`delayMs` 已折进起止时间，见
  /// `mountedSubtitleOverlayCues`）；变 null／关掉／无 cue
  /// 时清叠加并恢复默认外挂轨选择。ASS 样式丢弃只取文本，与
  /// 现有 MDK 叠加路口径一致；字号倍率本页叠加层不消费（与
  /// 站内轨同口径）。
  void _onMountedSubtitleChanged() {
    _applyMountedSubtitleToOverlay();
  }

  void _applyMountedSubtitleToOverlay() {
    if (_disposed) return;
    // 字幕显示总开关关着时不叠加在线字幕（开关再打开时由
    // _onSubtitleVisibleChanged 重走本调用）。
    if (!PlayerMenuPreferences.subtitleVisible.value) return;
    final mounted = mountedSubtitle.value;
    final cues = mountedSubtitleOverlayCues(mounted);
    if (cues.isEmpty) {
      if (!_onlineSubApplied) return;
      _onlineSubApplied = false;
      _defaultSubApplied = false;
      setState(() {
        _overlayCues = const [];
        _overlayText = '';
        _subtitleLabel = '关闭';
      });
      _applyDefaultSubtitleOnce();
      return;
    }
    _onlineSubApplied = true;
    _defaultSubApplied = true;
    setState(() {
      _overlayCues = cues;
      _subtitleLabel = mounted?.name ?? '在线字幕';
      _overlayText = subtitleCueAt(cues, _position)?.text ?? '';
    });
  }

  Future<void> _selectOverlaySubtitle(
    ExternalSubtitle sub, {
    bool silent = false,
  }) async {
    final cues = await loadMdkOverlayCues(sub);
    if (_disposed) return;
    if (cues == null) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('这条字幕没有取到，可以切到 EXO 或 MPV 看字幕')),
        );
      }
      return;
    }
    setState(() {
      _overlayCues = cues;
      _subtitleLabel = sub.label;
      _overlayText = subtitleCueAt(cues, _position)?.text ?? '';
    });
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
    _hideTimer = Timer(const Duration(seconds: 4), () {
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
    final controller = _controller;
    if (controller == null) return;
    if (_completed) {
      _completedFired = false;
      await controller.seekTo(Duration.zero);
      setState(() => _completed = false);
      await controller.play();
      return;
    }
    if (_playing) {
      await controller.pause();
      unawaited(_persistProgress());
    } else {
      await controller.play();
    }
    _pokeControls();
  }

  void _switchToExo() {
    unawaited(_persistProgress());
    widget.onFallbackToExo(_index, _started ? _position : null);
  }

  void _switchToKernel() {
    unawaited(_persistProgress());
    widget.onSwitchKernel(_index, _started ? _position : null);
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
                groupValue: PlaybackKernel.mdk,
                title: Text(kernel.label),
                subtitle: Text(kernel.description),
                onChanged: (value) => Navigator.of(context).pop(value),
              ),
          ],
        ),
      ),
    );
    if (selected == null || selected == PlaybackKernel.mdk) return;
    await PlayerPreferences.setKernel(selected);
    if (!mounted) return;
    if (selected == PlaybackKernel.exo) {
      _switchToExo();
    } else {
      _switchToKernel();
    }
  }

  Future<void> _showSubtitleSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text('字幕'),
              subtitle: Text('MDK 页字幕是外挂字幕叠加显示，暂不支持内嵌字幕轨'),
            ),
            ListTile(
              leading: Icon(
                _subtitleLabel == '关闭'
                    ? Icons.check
                    : Icons.subtitles_off_outlined,
              ),
              title: const Text('关闭字幕'),
              onTap: () {
                Navigator.of(context).pop();
                // 选单里关字幕=把显示总开关也关掉：以后起播不自动挂，
                // 再想开进选单点一条字幕或去设置页开。
                unawaited(PlayerMenuPreferences.setSubtitleVisible(false));
                setState(() {
                  _overlayCues = const [];
                  _overlayText = '';
                  _subtitleLabel = '关闭';
                });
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
                  if (!mdkOverlaySubtitleSupported(sub)) {
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('这种字幕格式 MDK 页暂时显示不了，可以切到 EXO 或 MPV 看'),
                      ),
                    );
                    return;
                  }
                  unawaited(PlayerMenuPreferences.setSubtitleVisible(true));
                  await _selectOverlaySubtitle(sub);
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

  void _cycleRate() {
    final rates = PlayerPreferences.playbackRates;
    final current = rates.indexOf(_rate);
    final next = rates[(current + 1) % rates.length];
    setState(() => _rate = next);
    unawaited(() async {
      await _controller?.setPlaybackSpeed(next);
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
    final controller = _controller;
    final initialized = controller != null && controller.value.isInitialized;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: _toggleControls,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (initialized)
              Positioned.fill(
                child: FittedBox(
                  fit:
                      PlayerDisplayPreferences.modeNotifier.value ==
                          PlayerDisplayMode.fill
                      ? BoxFit.fill
                      : _fillFrame
                      ? BoxFit.cover
                      : BoxFit.contain,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    width: controller.value.size.width,
                    height: controller.value.size.height,
                    child: VideoPlayer(controller),
                  ),
                ),
              )
            else
              const ColoredBox(color: Colors.black),
            if (_overlayText.isNotEmpty && _errorText == null)
              Positioned(
                left: 24,
                right: 24,
                bottom: _controlsVisible ? 110 : 30,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _overlayText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        height: 1.35,
                      ),
                    ),
                  ),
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
            colors: [Colors.black87, Colors.transparent],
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
                  'MDK',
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
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Colors.black87, Colors.transparent],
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
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                  Expanded(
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
                              unawaited(
                                _controller?.seekTo(
                                  Duration(milliseconds: value.round()),
                                ),
                              );
                              _pokeControls();
                            }
                          : null,
                    ),
                  ),
                  Text(
                    _fmt(_duration),
                    style: const TextStyle(color: Colors.white, fontSize: 12),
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
                      } else if (value == 'fit') {
                        final mode = PlayerDisplayPreferences.cycleMode();
                        setState(
                          () => _fillFrame = mode != PlayerDisplayMode.fit,
                        );
                        _pokeControls();
                      } else if (value == 'skip') {
                        unawaited(_showSkipSettings());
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
                        value: 'fit',
                        child: Text(
                          '画面模式 · ${PlayerDisplayPreferences.modeNotifier.value.label}',
                        ),
                      ),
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
