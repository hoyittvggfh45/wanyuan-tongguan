import 'dart:async';

import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/fixad_m3u8.dart' show FixAdService;
import '../services/long_press_seek.dart';
import '../services/native_player.dart' show NativePlayer;
import '../services/pip_window.dart';
import '../services/player_menu_preferences.dart';
import '../services/player_preferences.dart';
import '../services/screen_awake.dart';
import '../services/subtitle_online.dart';
import '../widgets/player/display_mode_surface.dart';
import '../widgets/player/long_press_seek_indicator.dart';
import '../widgets/player/player_track_picker.dart';
import '../widgets/player/seek_scrub_mapping.dart';

/// 作品详情页内嵌播放器（2026-11-27 用户令：详情页点海报在
/// 页内起播、不跳播放器页，与片库详情页的播放形态对齐）：
/// 海报区原地变播放器，钉在详情页顶部，下方内容照常滚动。
///
/// 只吃一个已备好的可播地址（带请求头的线路在外层先经本地
/// 代理注册成裸地址再递进来）；自带播放/暂停键、进度条与
/// 失败态（失败原因上屏 + 重试/换线由外层接），加载有总时
/// 限——超时落错误态，不许无限转圈。
///
/// 全屏走片库详情页同款路径（2026-11-27 修复「演员库不能
/// 全屏」）：本控件只带全屏按钮，点按时先销毁自己的播放器
/// （避免与整页播放器两台原生播放器抢解码器，同
/// FilmInlinePlayer 的做法），再把当前进度经 [onFullscreen]
/// 交给外层，外层推整页 PlayerPage 续播；不传 [onFullscreen]
/// 就不出全屏按钮，不留死入口。
class ActressInlinePlayer extends StatefulWidget {
  const ActressInlinePlayer({
    super.key,
    required this.url,
    this.poster = '',
    this.title = '',
    this.playerFactory,
    this.onPlaybackError,
    this.onPlaybackStarted,
    this.onFullscreen,
    this.onProgressReport,
    this.onBack,
    this.showBackButton = true,
    this.onOpenEpisodes,
    this.onTheaterChanged,
    this.startPosition,
    this.loadTimeout = const Duration(seconds: 30),
  });

  /// 已备好的可播地址（裸直链或本地代理地址）。
  final String url;

  /// 作品标识（番号/标题）：只给画中画悬浮窗当标签用，可空。
  final String title;

  /// 起播前/失败时垫底显示的海报地址。
  final String poster;

  /// 测试注入播放器实现；默认真 NativePlayer。
  final NativePlayer Function()? playerFactory;

  /// 播放出错（原生报错/起播超时）时回调外层（外层可自动
  /// 换下一条已验活线路）；参数是给用户看的原因。
  final void Function(String message)? onPlaybackError;

  /// 真出画信号：播放中且进度已过零时回调一次（每次起播
  /// 只报一次）。只是把地址递给播放器、还没真播起来不报
  /// ——线路缓存的保存时机钉在它上面（搜到没播成不存）。
  final void Function()? onPlaybackStarted;

  /// 全屏：点按时本控件先销毁自有播放器，再把当前播放
  /// 进度交给外层推整页播放器。为空则不显示全屏按钮。
  final void Function(Duration position)? onFullscreen;

  /// 记忆播放的进度回报：播放中每 5 秒节流一次，暂停/退后台/
  /// 控件销毁时补报一次。外层据此落历史条目，下次打开同作品
  /// 续播。此前内嵌面从不落进度，退页即丢、只有绕全屏一圈才
  /// 有记忆——本回调就是补这个缺口的线。
  final void Function(Duration position, Duration duration)? onProgressReport;

  /// 顶栏返回（与点播 FilmInlinePlayer 同版式）：外层处理
  /// 返回上一级；不传则本控件自己 maybePop。
  final VoidCallback? onBack;

  /// 是否画播放器顶栏返回。详情页顶部已有常显返回时关掉，
  /// 避免页顶与播放器两个返回叠着（2026-12-20 用户实报）；
  /// 挂载库舞台无页顶返回，保持默认画。
  final bool showBackButton;

  /// 选集钮：外层把选集区滚到可见处（点播同款）。
  final VoidCallback? onOpenEpisodes;

  /// 剧场模式开关：外层放开/收回舞台限高（点播同款）。
  final ValueChanged<bool>? onTheaterChanged;

  /// 起播位置（从整页播放器退回时续播用）：经原生 create
  /// 的 startMs 下发，零/空则从头播。
  final Duration? startPosition;

  /// 起播总时限：create + 首帧超过它落错误态。
  final Duration loadTimeout;

  @override
  State<ActressInlinePlayer> createState() => _ActressInlinePlayerState();
}

class _ActressInlinePlayerState extends State<ActressInlinePlayer>
    with WidgetsBindingObserver {
  NativePlayer? _player;
  final _subs = <StreamSubscription<dynamic>>[];
  int? _textureId;
  var _firstFrame = false;
  var _startedNotified = false;
  var _failedStamp = -1;
  var _playing = false;
  final String _screenAwakeOwner = ScreenAwake.owner('actress-inline');
  var _completed = false;
  var _buffering = true;
  var _position = Duration.zero;
  var _duration = Duration.zero;
  String? _error;
  var _stamp = 0;
  Timer? _loadTimer;

  // 照录屏改造批：内嵌面与主播放页同一口径——倍速档（与主播放页
  // 同一份倍率表/落盘值）、长按倍速（倍率走菜单偏好）、控制栏
  // 播放中自动隐藏（隐藏时单击只亮栏、不切播放）。
  double _rate = 1;
  var _controlsVisible = true;
  var _boosting = false;

  /// 长按快进/快退屏显（左半屏快退、右半屏倍速快进），松手清。
  LongPressSeekState? _longPressSeek;
  final LongPressRewinder _rewinder = LongPressRewinder();
  Timer? _hideTimer;

  /// 拖动预览比例（拖进度条或横滑画面时非空）：这段时间里进度条与
  /// 时间文字都以它为准，原生每 200ms 回来的位置回声（seek 落地前
  /// 还是旧位置）不许把拇指拽回去；松手才真正 seek 一次（与主播放
  /// 页 chrome 的 `_finishSeek` 同口径）。此前内嵌面没有这一层：
  /// onChanged 每动一下就 seek 一次、回声一到拇指就弹回旧位置，
  /// 真机上就是「拖不动 / 不能滑动快进」。
  double? _scrubFraction;

  /// 横滑起点：先证明横向主导才接管，避免竖着划详情页时误触快进。
  Offset? _swipeOrigin;
  Duration _swipeStart = Duration.zero;

  /// 画中画（悬浮窗）所有者 id：接通后非空；回前台、换线路、进
  /// 全屏、控件销毁时收掉（与片库内嵌同一套悬浮窗服务与口径）。
  int? _pipOwner;

  /// 视频真实尺寸与旋转（点播同口径）：Texture 按真实宽高
  /// 比完整显示、不拉伸不变形，多余处留黑边。此前 Texture
  /// 直接撑满 16/10 舞台，画面被拉变形（用户 2026-12-19
  /// 报「都没有比例」）。
  Size _videoSize = Size.zero;
  int _rotationTurns = 0;

  /// 剧场模式（点播同款）：舞台放大沉浸，外层放开限高。
  bool _theater = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    PipWindowService.instance.inPipMode.addListener(_onSystemPipChanged);
    unawaited(_loadRate());
    // 自动字幕（网盘刮削/演员库详情定根：内嵌面此前零字幕接线，
    // 只有站点详情/整页播放器搜挂）：按番号/标题搜挂，字幕层
    // 在 build 里渲染 mountedSubtitle，默认开、设置可关。
    if (widget.title.isNotEmpty) {
      unawaited(AutoSubtitle.autoMountForTitle(widget.title));
    }
    _start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // 退后台先把进度报出去：进程可能随后被杀，靠销毁回调
      // 兜底来不及。
      _reportProgress(force: true);
    }
    if (state == AppLifecycleState.resumed && _pipOwner != null) {
      unawaited(_stopPip());
    }
  }

  /// 进度回报节流点：播放中靠位置流每 5 秒报一次，其余时机
  /// （暂停/退后台/销毁）强制报。位置为零不报（等于没看）。
  DateTime? _lastProgressReportAt;

  void _reportProgress({bool force = false}) {
    final callback = widget.onProgressReport;
    if (callback == null || _position <= Duration.zero) return;
    final now = DateTime.now();
    final last = _lastProgressReportAt;
    if (!force &&
        last != null &&
        now.difference(last) < const Duration(seconds: 5)) {
      return;
    }
    _lastProgressReportAt = now;
    callback(_position, _duration);
  }

  Future<void> _stopPip() async {
    final owner = _pipOwner;
    _pipOwner = null;
    if (owner != null) await NativePlayer.stopFloating(owner);
  }

  /// 画中画：把当前播放器搬进系统悬浮小窗（本应用既有悬浮窗服务）。
  /// 要悬浮窗权限：没有就打开系统设置页并给一句实话，不假装已进。
  Future<void> _enterPip() async {
    final player = _player;
    if (player == null || _error != null || !_firstFrame) {
      _pipSnack('先开始播放，再用画中画');
      return;
    }
    if (_pipOwner != null) {
      _pipSnack('已经在画中画小窗里播放了');
      return;
    }
    final playerId = player.playerId;
    if (playerId == null) {
      _pipSnack('播放器还没就绪，画中画用不了');
      return;
    }
    try {
      if (!await NativePlayer.canDrawOverlays()) {
        await NativePlayer.requestOverlayPermission();
        _pipSnack('画中画需要悬浮窗权限：在系统设置里允许后，再点一次画中画');
        return;
      }
      final owner = await NativePlayer.allocateFloatingOwner();
      await NativePlayer.startFloating(
        owner: owner,
        playerId: playerId,
        title: widget.title,
        episode: '',
        playing: _playing,
        hasPrev: false,
        hasNext: false,
        positionMs: _position.inMilliseconds,
        durationMs: _duration.inMilliseconds,
        speed: _rate,
        videoWidth: player.videoWidth,
        videoHeight: player.videoHeight,
      );
      await NativePlayer.showFloating(owner);
      if (!mounted) {
        await NativePlayer.stopFloating(owner);
        return;
      }
      _pipOwner = owner;
      _showControls();
    } catch (_) {
      _pipSnack('画中画启动失败，这台设备可能不支持悬浮窗');
    }
  }

  /// 系统画中画进/出窗：进窗即收起控件（小窗里只剩画面），出窗后
  /// 控件随点按恢复（与全屏播放页同一口径）。
  void _onSystemPipChanged() {
    if (!mounted) return;
    if (PipWindowService.instance.inPipMode.value) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      setState(() {});
    }
  }

  /// 系统画中画：整个应用进系统小窗，与上面的悬浮窗（应用自绘）
  /// 是两套机制。权限被系统关掉时给中文实话并打开系统设置页，
  /// 不假装已进窗。
  Future<void> _enterSystemPip() async {
    final player = _player;
    if (player == null || _error != null || !_firstFrame) {
      _pipSnack('先开始播放，再用画中画小窗');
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
        _pipSnack(PipWindowService.unsupportedMessage);
      case PipEnterOutcome.permissionDenied:
        _pipSnack('画中画权限未开启：允许后，再点一次画中画小窗');
        await PipWindowService.instance.openPermissionSettings();
      case PipEnterOutcome.failed:
        _pipSnack(PipWindowService.failedMessage);
    }
  }

  void _pipSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _loadRate() async {
    final rate = await PlayerPreferences.loadPlaybackRate();
    if (!mounted) return;
    setState(() => _rate = rate);
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 3500), () {
      if (mounted && _playing && _error == null) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _showControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _scheduleHide();
  }

  @override
  void didUpdateWidget(ActressInlinePlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) _start();
  }

  @override
  void dispose() {
    // 销毁前最后一报：退页/换线路时把进度交给外层落盘。
    _reportProgress(force: true);
    _stamp++;
    WidgetsBinding.instance.removeObserver(this);
    PipWindowService.instance.inPipMode.removeListener(_onSystemPipChanged);
    final pipOwner = _pipOwner;
    _pipOwner = null;
    if (pipOwner != null) unawaited(NativePlayer.stopFloating(pipOwner));
    _loadTimer?.cancel();
    _hideTimer?.cancel();
    _rewinder.stop();
    unawaited(ScreenAwake.set(_screenAwakeOwner, false));
    _teardownPlayer();
    super.dispose();
  }

  void _teardownPlayer() {
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    final player = _player;
    _player = null;
    if (player != null) unawaited(player.dispose());
  }

  Future<void> _start() async {
    final stamp = ++_stamp;
    // 换线路会重建播放器：悬浮小窗还占着旧实例时先收窗。
    unawaited(_stopPip());
    _loadTimer?.cancel();
    _teardownPlayer();
    final startAt = widget.startPosition ?? Duration.zero;
    setState(() {
      _textureId = null;
      _firstFrame = false;
      _startedNotified = false;
      _playing = false;
      _completed = false;
      _buffering = true;
      _videoSize = Size.zero;
      _rotationTurns = 0;
      _position = startAt;
      _duration = Duration.zero;
      _error = null;
    });
    final factory = widget.playerFactory ?? () => NativePlayer();
    final player = factory();
    _player = player;
    _subs.add(
      player.textureIdStream.listen((id) {
        if (mounted && stamp == _stamp) setState(() => _textureId = id);
      }),
    );
    _subs.add(
      player.videoSizeStream.listen((size) {
        if (!mounted || stamp != _stamp) return;
        setState(() {
          _videoSize = size;
          _rotationTurns = (player.videoRotationCorrection ~/ 90) % 4;
        });
      }),
    );
    _subs.add(
      player.firstFrameStream.listen((_) {
        if (!mounted || stamp != _stamp) return;
        _loadTimer?.cancel();
        setState(() => _firstFrame = true);
      }),
    );
    _subs.add(
      player.playingStream.listen((playing) {
        if (mounted && stamp == _stamp) {
          setState(() => _playing = playing);
          // 页内播放中顶住屏幕，暂停释放（同点播详情口径）。
          unawaited(ScreenAwake.set(_screenAwakeOwner, playing));
          // 系统画中画参数保鲜：内嵌在播时按 Home 也能自动进窗。
          unawaited(
            PipWindowService.instance.updateParams(
              videoWidth: player.videoWidth,
              videoHeight: player.videoHeight,
              playbackActive: playing,
            ),
          );
          _maybeNotifyStarted();
          if (playing) {
            _scheduleHide();
          } else {
            // 暂停即落点：把当前进度报给外层存下。
            _reportProgress(force: true);
            _hideTimer?.cancel();
            if (!_controlsVisible) setState(() => _controlsVisible = true);
          }
        }
      }),
    );
    _subs.add(
      player.bufferingStream.listen((buffering) {
        if (mounted && stamp == _stamp) {
          setState(() => _buffering = buffering);
        }
      }),
    );
    _subs.add(
      player.positionStream.listen((position) {
        if (mounted && stamp == _stamp) {
          setState(() => _position = position);
          _maybeNotifyStarted();
          // 播放中 5 秒节流回报（_reportProgress 内部节流）。
          if (_playing) _reportProgress();
        }
      }),
    );
    _subs.add(
      player.durationStream.listen((duration) {
        if (mounted && stamp == _stamp) setState(() => _duration = duration);
      }),
    );
    _subs.add(
      player.completedStream.listen((done) {
        if (!mounted || stamp != _stamp || !done) return;
        // 作品是单片、没有下一集：停在完播态（出「已播完」+ 重播
        // 入口），不黑屏假死。此前没订这个流，播完只停在末帧、
        // 再按播放键靠播放器对 ended 状态的兜底，行为不保证。
        _hideTimer?.cancel();
        setState(() {
          _completed = true;
          _playing = false;
          _controlsVisible = true;
        });
      }),
    );
    _subs.add(
      player.errorStream.listen((error) {
        if (!mounted || stamp != _stamp) return;
        // 异常原文不上屏（2026-11-27 规矩：界面不许露英文异常
        // 原文，如「NativePlaybackException: Playback failed」）：
        // 失败面只给中文人话，换线/补线由外层经回调接。
        _fail('播放失败：这条线路打不开，可能已失效或网络不通', stamp);
      }),
    );
    // 去广告包裹地址起播超时放宽到 75 秒：清洗整体超时
    // 60 秒（照 DS），30 秒判死会走终端兜底回退带广告
    // 原链（2026-12-22 用户截图 ADN-424 贴片没跳过）。
    _loadTimer = Timer(
      FixAdService.isWrappedUrl(widget.url)
          ? const Duration(seconds: 75)
          : widget.loadTimeout,
      () {
        if (!mounted || stamp != _stamp || _firstFrame) return;
        _fail('起播超时，这条线路可能已失效', stamp);
      },
    );
    try {
      final textureId = await player.create(
        widget.url,
        '',
        startMs: startAt > Duration.zero ? startAt.inMilliseconds : null,
      );
      if (!mounted || stamp != _stamp) return;
      setState(() {
        _textureId = textureId;
        _playing = player.playing;
        _duration = player.duration;
      });
      await player.setVolume(1);
      await player.play();
      if (_rate != 1) await player.setRate(_rate);
      _showControls();
    } catch (error) {
      if (!mounted || stamp != _stamp) return;
      _fail('起播失败：这条线路打不开，可能已失效或网络不通', stamp);
    }
  }

  /// 真出画判定（与火蚁 onPlaybackStarted 同语义）：正在
  /// 播放且进度已过零、且不在错误态，才算这条线路真播起
  /// 来了；每次起播（每个 _stamp）只报一次。
  void _maybeNotifyStarted() {
    if (_startedNotified || !_playing || _error != null) return;
    if (_position <= Duration.zero) return;
    _startedNotified = true;
    widget.onPlaybackStarted?.call();
  }

  void _fail(String message, int stamp) {
    // 每 stamp 只报一次：errorStream 连发+超时+create 异常
    // 多次回调会起多个换线循环并发试线（闪退反馈）。
    if (!mounted || stamp != _stamp || stamp == _failedStamp) return;
    _failedStamp = stamp;
    _loadTimer?.cancel();
    setState(() {
      _error = message;
      _buffering = false;
    });
    widget.onPlaybackError?.call(message);
  }

  Future<void> _togglePlay() async {
    final player = _player;
    if (player == null || _error != null) return;
    if (_completed) {
      // 完播态重播：先 seek 回零再播。原生已 ended 时直接 play
      // 未必从头播，必须显式归零。
      setState(() {
        _completed = false;
        _position = Duration.zero;
      });
      await player.seek(Duration.zero);
      if (!mounted) return;
      await player.play();
      return;
    }
    if (_playing) {
      await player.pause();
    } else {
      await player.play();
    }
  }

  /// 单击：控制栏隐藏时只亮栏（不切播放），在屏时才切播放/暂停。
  void _onTap() {
    if (!_controlsVisible) {
      _showControls();
      return;
    }
    unawaited(_togglePlay());
    _scheduleHide();
  }

  /// 倍速档循环（与主播放页同一份倍率表），落盘口径同主播放页。
  Future<void> _cycleRate() async {
    final rates = PlayerPreferences.playbackRates;
    final next = rates[(rates.indexOf(_rate) + 1) % rates.length];
    setState(() => _rate = next);
    await _player?.setRate(next);
    unawaited(PlayerPreferences.savePlaybackRate(next));
    _showControls();
  }

  /// 长按入口：左半屏快退（定时 seek 回退）、右半屏倍速快进，
  /// 屏显大图标+已退秒数/倍速，松手 [_endBoost] 恢复并收起。
  void _startLongPressSeek(LongPressSeekDirection direction) {
    if (_longPressSeek != null || !_playing || _error != null) return;
    if (direction == LongPressSeekDirection.forward) {
      _boosting = true;
      setState(
        () => _longPressSeek = LongPressSeekState(
          direction: direction,
          boostRate: PlayerMenuPreferences.boostRate.value,
        ),
      );
      unawaited(_player?.setRate(PlayerMenuPreferences.boostRate.value));
      return;
    }
    setState(
      () => _longPressSeek = const LongPressSeekState(
        direction: LongPressSeekDirection.rewind,
      ),
    );
    _rewinder.start(
      position: _position,
      duration: _duration,
      seek: (target) {
        if (mounted) setState(() => _position = target);
        unawaited(_player?.seek(target));
      },
      onTick: (rewound) {
        if (mounted && (_longPressSeek?.isRewind ?? false)) {
          setState(
            () => _longPressSeek = LongPressSeekState(
              direction: LongPressSeekDirection.rewind,
              rewound: rewound,
            ),
          );
        }
      },
    );
  }

  void _endBoost() {
    _rewinder.stop();
    if (_longPressSeek != null && mounted) {
      setState(() => _longPressSeek = null);
    } else {
      _longPressSeek = null;
    }
    if (!_boosting) return;
    _boosting = false;
    unawaited(_player?.setRate(_rate));
  }

  /// 当前应显示的进度比例：拖动中以预览为准，否则按真实位置。
  double get _displayFraction {
    final scrub = _scrubFraction;
    if (scrub != null) return scrub;
    final total = _duration.inMilliseconds;
    return total == 0 ? 0 : (_position.inMilliseconds / total).clamp(0.0, 1.0);
  }

  /// 当前应显示的时间：拖动中显示将要跳到的目标时间。
  Duration get _displayPosition {
    final scrub = _scrubFraction;
    if (scrub == null) return _position;
    return Duration(milliseconds: (scrub * _duration.inMilliseconds).round());
  }

  /// 拖动收尾：预览清掉、位置先乐观落到目标、真正 seek 只发一次。
  void _commitScrub() {
    final scrub = _scrubFraction;
    _swipeOrigin = null;
    if (scrub == null) return;
    final target = Duration(
      milliseconds: (scrub * _duration.inMilliseconds).round(),
    );
    setState(() {
      _scrubFraction = null;
      _position = target;
      // 拖离结尾即离开完播态。
      _completed = false;
    });
    unawaited(_player?.seek(target));
    _scheduleHide();
  }

  void _cancelScrub() {
    _swipeOrigin = null;
    if (_scrubFraction != null) setState(() => _scrubFraction = null);
    _scheduleHide();
  }

  /// 横滑快进（与主播放页 chrome 同规则：相对位移，整屏宽最多 ±90 秒）。
  /// 总时长未知（直播式/未就绪）时不接管，与进度条的禁用门一致。
  void _startSwipeSeek(DragStartDetails details) {
    if (_duration <= Duration.zero || _error != null) return;
    _swipeOrigin = details.localPosition;
    _swipeStart = _position;
    _hideTimer?.cancel();
    if (!_controlsVisible) setState(() => _controlsVisible = true);
  }

  void _updateSwipeSeek(DragUpdateDetails details) {
    final origin = _swipeOrigin;
    if (origin == null) return;
    if (_scrubFraction == null) {
      final dx = details.localPosition.dx - origin.dx;
      final dy = details.localPosition.dy - origin.dy;
      if (dx.abs() < kTouchSlop || dx.abs() < dy.abs()) return;
    }
    final width = context.size?.width ?? 0;
    if (width <= 0) return;
    final target = swipeSeekTarget(
      start: _swipeStart,
      dx: details.localPosition.dx - origin.dx,
      width: width,
      duration: _duration,
    );
    setState(
      () => _scrubFraction = target.inMilliseconds / _duration.inMilliseconds,
    );
  }

  /// 全屏（同 FilmInlinePlayer 的交接法）：先把自有播放器
  /// 销毁，再把当前进度交给外层推整页播放器——整页播放器
  /// 会另建一台原生实例，两台并存会抢解码器。交接后本控件
  /// 回到海报垫底态，外层随即卸载本控件并推页。
  void _openFullscreen() {
    final callback = widget.onFullscreen;
    if (callback == null || _error != null) return;
    final position = _position;
    unawaited(_stopPip());
    _stamp++;
    _loadTimer?.cancel();
    _teardownPlayer();
    if (mounted) {
      setState(() {
        _textureId = null;
        _firstFrame = false;
        _playing = false;
        _buffering = false;
      });
    }
    callback(position);
  }

  String _clock(Duration value) {
    final total = value.inSeconds;
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  // —— 与点播 FilmInlinePlayer 同版式控件（2026-12-19 用户令
  // 演员库/挂载库播放器统一按照点播那边来）：顶栏返回/MPV/
  // 方向，底栏倍速/画质/字幕/选集/剧场/画中画/全屏（全屏只留
  // 底栏一个，2026-12-21 用户令全屏控件多了上那个删除）
  // + 进度行。原单行底栏（暂停+进度+倍速+画中画+全屏）与
  // 点播两套样子，用户实报不一样，收成同一套。
  Widget _barButton({
    required Key key,
    required String tooltip,
    required VoidCallback? onPressed,
    required IconData icon,
    double iconSize = 20,
  }) => SizedBox.square(
    dimension: 36,
    child: IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      iconSize: iconSize,
      icon: Icon(icon, color: Colors.white),
    ),
  );

  Widget _pillButton({
    required Key key,
    required String label,
    required String tooltip,
    required VoidCallback onPressed,
  }) => Material(
    color: Colors.transparent,
    child: InkWell(
      key: key,
      borderRadius: BorderRadius.circular(10),
      onTap: onPressed,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            shadows: [Shadow(color: Color(0x99000000), blurRadius: 4)],
          ),
        ),
      ),
    ),
  );

  Widget _topBar() => Positioned(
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
      padding: const EdgeInsets.fromLTRB(2, 0, 4, 10),
      child: Row(
        children: [
          if (widget.showBackButton)
            _barButton(
              key: const ValueKey('inline-player-back'),
              tooltip: '返回',
              onPressed:
                  widget.onBack ?? () => Navigator.of(context).maybePop(),
              icon: Icons.arrow_back_ios_new_rounded,
              iconSize: 19,
            ),
          const Spacer(),
          Material(
            color: Colors.transparent,
            child: InkWell(
              key: const ValueKey('inline-player-core'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('当前播放器：原生 ExoPlayer')),
              ),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Text(
                  'MPV',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.8,
                    shadows: [Shadow(color: Color(0x99000000), blurRadius: 4)],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          _barButton(
            key: const ValueKey('inline-player-orientation'),
            tooltip: '方向控制',
            onPressed: _openOrientationMenu,
            icon: Icons.screen_rotation_alt_rounded,
          ),
        ],
      ),
    ),
  );

  void _openOrientationMenu() {
    showMenu<String>(
      context: context,
      position: const RelativeRect.fromLTRB(1000, 80, 16, 1000),
      items: const [
        PopupMenuItem(value: 'portrait', child: Text('竖屏播放')),
        PopupMenuItem(value: 'landscape', child: Text('横屏全屏')),
        PopupMenuItem(value: 'auto', child: Text('跟随系统')),
      ],
    ).then((mode) {
      if (mode == null || !mounted) return;
      switch (mode) {
        case 'portrait':
          unawaited(
            SystemChrome.setPreferredOrientations([
              DeviceOrientation.portraitUp,
            ]),
          );
        case 'landscape':
          _openFullscreen();
        case 'auto':
          unawaited(SystemChrome.setPreferredOrientations([]));
      }
    });
  }

  Future<void> _pickSubtitle() async {
    final player = _player;
    if (player == null || !player.isCreated || _error != null) {
      _pipSnack('先开始播放，再选字幕');
      return;
    }
    await showPlayerTrackPicker(
      context: context,
      player: player,
      section: PlayerTrackSection.subtitles,
      seriesTitle: widget.title,
    );
    if (mounted) _showControls();
  }

  void _toggleTheater() {
    setState(() => _theater = !_theater);
    widget.onTheaterChanged?.call(_theater);
    _showControls();
  }

  Widget _bottomControls() => Positioned(
    left: 0,
    right: 0,
    bottom: 0,
    child: Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Colors.black87],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(8, 16, 8, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              _pillButton(
                key: const ValueKey('inline-player-rate'),
                label:
                    '${_rate == _rate.roundToDouble() ? _rate.toInt() : _rate}x',
                tooltip: '倍速',
                onPressed: () => unawaited(_cycleRate()),
              ),
              const SizedBox(width: 4),
              _pillButton(
                key: const ValueKey('inline-player-quality'),
                label: '自动',
                tooltip: '清晰度',
                onPressed: () => ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('已是自动画质'))),
              ),
              const SizedBox(width: 4),
              const DisplayModeCycleButton(
                buttonKey: ValueKey('inline-player-display-mode'),
              ),
              const SizedBox(width: 4),
              _pillButton(
                key: const ValueKey('inline-player-subtitle'),
                label: '字幕',
                tooltip: '字幕',
                onPressed: () => unawaited(_pickSubtitle()),
              ),
              const Spacer(),
              if (widget.onOpenEpisodes != null)
                _barButton(
                  key: const ValueKey('inline-player-episodes'),
                  tooltip: '选集',
                  onPressed: widget.onOpenEpisodes,
                  icon: Icons.grid_view_rounded,
                ),
              _barButton(
                key: const ValueKey('inline-player-theater'),
                tooltip: _theater ? '退出剧场模式' : '剧场模式',
                onPressed: _toggleTheater,
                icon: _theater
                    ? Icons.theaters_rounded
                    : Icons.theaters_outlined,
                iconSize: 19,
              ),
              _barButton(
                key: const ValueKey('inline-player-pip'),
                tooltip: '画中画',
                onPressed: () => unawaited(_enterPip()),
                icon: Icons.picture_in_picture_alt_rounded,
                iconSize: 19,
              ),
              _barButton(
                key: const ValueKey('inline-player-system-pip'),
                tooltip: '系统画中画',
                onPressed: () => unawaited(_enterSystemPip()),
                icon: Icons.picture_in_picture_rounded,
                iconSize: 19,
              ),
              if (widget.onFullscreen != null)
                _barButton(
                  key: const ValueKey('inline-player-fullscreen'),
                  tooltip: '全屏',
                  onPressed: _openFullscreen,
                  icon: Icons.fullscreen_rounded,
                  iconSize: 21,
                ),
            ],
          ),
          Row(
            children: [
              _barButton(
                key: const ValueKey('inline-player-toggle'),
                tooltip: _playing ? '暂停' : '播放',
                onPressed: () => unawaited(_togglePlay()),
                icon: _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                iconSize: 22,
              ),
              Text(
                _clock(_displayPosition),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                    activeTrackColor: Colors.white,
                    inactiveTrackColor: Colors.white38,
                    thumbColor: Colors.white,
                  ),
                  child: Slider(
                    key: const ValueKey('inline-player-seek'),
                    value: _displayFraction,
                    onChangeStart: _duration.inMilliseconds == 0
                        ? null
                        : (value) {
                            _hideTimer?.cancel();
                            setState(() => _scrubFraction = value);
                          },
                    onChanged: _duration.inMilliseconds == 0
                        ? null
                        : (value) => setState(() => _scrubFraction = value),
                    onChangeEnd: _duration.inMilliseconds == 0
                        ? null
                        : (_) => _commitScrub(),
                  ),
                ),
              ),
              Text(
                _clock(_duration),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final textureId = _textureId;
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (textureId != null)
            DisplayModeVideoSurface(
              // 显示比例:90/270 旋转宽高互换,否则 RotatedBox 拉伸变形。
              aspectRatio: _videoSize.width > 0 && _videoSize.height > 0
                  ? (_rotationTurns % 2 == 1
                        ? _videoSize.height / _videoSize.width
                        : _videoSize.width / _videoSize.height)
                  : 16 / 9,
              quarterTurns: _rotationTurns,
              child: Texture(
                key: const ValueKey('inline-player-texture'),
                textureId: textureId,
                filterQuality: FilterQuality.medium,
              ),
            )
          else if (widget.poster.isNotEmpty)
            Image.network(
              widget.poster,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          if (_error == null && _firstFrame)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _onTap,
                onLongPressStart: (details) => _startLongPressSeek(
                  longPressSeekDirectionFor(
                    details.localPosition.dx,
                    context.size?.width ?? 0,
                  ),
                ),
                onLongPressEnd: (_) => _endBoost(),
                onLongPressCancel: _endBoost,
                onScaleUpdate: handlePinchStretch,
                onHorizontalDragStart: _startSwipeSeek,
                onHorizontalDragUpdate: _updateSwipeSeek,
                onHorizontalDragEnd: (_) => _commitScrub(),
                onHorizontalDragCancel: _cancelScrub,
                // 与片库内嵌面同结构给一层占满子控件（命中更稳）。
                child: const SizedBox.expand(),
              ),
            ),
          if (_longPressSeek != null)
            LongPressSeekIndicator(state: _longPressSeek!),
          // 外挂字幕层：自动搜挂/缓存直挂的 cue 按播放位置渲染，
          // 字幕显示总开关关着不渲染（与主播放页同口径）。首帧
          // 前（启动转圈）不渲染：位置还是 0、第一条 cue 会在
          // 画面出来前先挂在黑屏上（启动播放就有字幕）。
          if (_error == null && _firstFrame)
            Positioned(
              left: 16,
              right: 16,
              bottom: 52,
              child: IgnorePointer(
                child: ValueListenableBuilder<bool>(
                  valueListenable: PlayerMenuPreferences.subtitleVisible,
                  builder: (context, visible, _) {
                    if (!visible) return const SizedBox.shrink();
                    return ValueListenableBuilder<MountedSubtitle?>(
                      valueListenable: mountedSubtitle,
                      builder: (context, mounted, _) {
                        final text = mounted?.textAt(_position) ?? '';
                        if (text.isEmpty) return const SizedBox.shrink();
                        return Text(
                          text,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 15 * (mounted?.fontScale ?? 1),
                            height: 1.3,
                            shadows: const [
                              Shadow(color: Colors.black, blurRadius: 4),
                              Shadow(
                                color: Colors.black,
                                offset: Offset(1, 1),
                                blurRadius: 2,
                              ),
                            ],
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          if (!_firstFrame && _error == null)
            const Center(
              child: CircularProgressIndicator(color: Colors.white70),
            ),
          if (_firstFrame && _buffering)
            const Center(
              child: CircularProgressIndicator(color: Colors.white70),
            ),
          // 完播态排在两个转圈浮层之后：转圈没有 IgnorePointer、
          // 会占住中央命中，排在后面重播钮才真点得到。
          if (_completed && _error == null)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton.filled(
                    key: const ValueKey('inline-player-replay'),
                    tooltip: '从头重播',
                    onPressed: () => unawaited(_togglePlay()),
                    icon: const Icon(Icons.replay_rounded, size: 32),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(56, 56),
                      backgroundColor: Colors.white.withValues(alpha: 0.92),
                      foregroundColor: Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '已播完',
                    style: TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ],
              ),
            ),
          if (_error == null &&
              _firstFrame &&
              !_playing &&
              !_completed &&
              _controlsVisible)
            Center(
              child: IconButton.filled(
                key: const ValueKey('inline-player-center-play'),
                tooltip: '播放',
                onPressed: () => unawaited(_togglePlay()),
                icon: const Icon(Icons.play_arrow_rounded, size: 40),
                style: IconButton.styleFrom(
                  minimumSize: const Size(64, 64),
                  backgroundColor: Colors.white.withValues(alpha: 0.92),
                  foregroundColor: Colors.black87,
                ),
              ),
            ),
          if (_error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 10),
                    OutlinedButton(
                      onPressed: () => unawaited(_start()),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white38),
                      ),
                      child: const Text('重试这条线路'),
                    ),
                  ],
                ),
              ),
            ),
          if (_error == null && _controlsVisible) _topBar(),
          // 全屏只留底栏一个：首帧前也显底栏，免得删顶栏后没有
          // 全屏入口。
          if (_error == null && _controlsVisible) _bottomControls(),
        ],
      ),
    );
  }
}
