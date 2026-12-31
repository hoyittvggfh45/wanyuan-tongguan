import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/media_item.dart';
import '../../services/episode_source_cache.dart';
import '../../services/inline_video_playback.dart';
import '../../services/library_store.dart';
import '../../services/long_press_seek.dart';
import '../../services/local_media_proxy.dart';
import '../../services/native_player.dart';
import '../../services/pip_window.dart';
import '../../services/playback_resume.dart';
import '../../services/player_enhance.dart';
import '../../services/player_history.dart';
import '../../services/shell_proxy_url.dart';
import '../player/display_mode_surface.dart';
import '../player/long_press_seek_indicator.dart';
import '../player/player_track_picker.dart';
import '../player/seek_scrub_mapping.dart';

/// 影视区详情页顶部的内联播放器：照火蚁TV播放详情页的版式。
///
/// 上面是 16:9 黑色播放器（点海报直接播），下面由详情页接毛玻璃详情区。
/// 播放会话复用短剧信息流那套 [InlineVideoPlayback]（自建实例、自带播放器
/// 池，不碰短剧区那个共享会话），取流走调用方给的 [contentLoader]（影视区
/// 是站客户端的取流，短剧区默认的番茄接口不走这里）。
///
/// 顶栏（返回 / MPV 徽标 / 方向 / 全屏）与底部控制行（倍速 /
/// 画质 / 选集 / 画中画 / 全屏）照目标截图摆。播放器后端是原生
/// ExoPlayer（MPV 徽标只是照火蚁TV的版式画的标签，引擎没换——第 14 轮
/// 撤 libmpv 时云端门禁要求 Android 保留 ExoPlayer）。
///
/// 2026-11-28 控件九项修法（用户实测火蚁内嵌播放后点名、凡人照单全
/// 收，只动内嵌控件层、全屏控件不动）：返回键与核心徽标缩小、顶栏贴
/// 画面最上边、控件层（顶栏/中央/底栏）整层一起隐一起显、投屏钮整
/// 个删除、触控钮去掉圆形/胶囊深色底板、画中画接通本应用既有的悬浮
/// 窗服务（点钮即把画面搬进悬浮小窗；需悬浮窗权限，无权限给实话）。
class FilmInlinePlayer extends StatefulWidget {
  const FilmInlinePlayer({
    super.key,
    required this.seriesId,
    required this.title,
    required this.coverUrl,
    required this.episodes,
    required this.episodeIndex,
    this.contentLoader,
    this.playerFactory,
    this.onBack,
    this.onFullscreen,
    this.onOpenEpisodes,
    this.onEpisodeChanged,
    this.onTheaterChanged,
  });

  /// 剧 id：历史存档与取流共用这一份。
  final String seriesId;
  final String title;
  final String coverUrl;

  /// 全集目录（选集切换与取流都从这里取）。
  final List<Chapter> episodes;

  /// 当前集下标（父级持有；切集由父级改这个值 + 调 [playEpisode]）。
  final int episodeIndex;

  /// 取流：(itemId, tab) -> 取流响应。影视区传站客户端的取流；
  /// 不传则走番茄接口（短剧默认），影视区不要不传。
  final Future<Map<String, dynamic>> Function(String itemId, String tab)?
  contentLoader;

  /// 测试缝：注入假播放器。
  final NativePlayer Function()? playerFactory;

  /// 顶栏返回：父级处理（详情页返回上一级）。
  final VoidCallback? onBack;

  /// 全屏：内联会话先存档 + 销毁播放器，再由父级推整页播放器
  /// （整页播放器从历史续看）。
  final VoidCallback? onFullscreen;

  /// 选集按钮：父级把选集区滚到可见处。
  final VoidCallback? onOpenEpisodes;

  /// 会话自行推进集号（完播自动连播）时报给父级：父级持有的集号
  /// （选集高亮、集名、历史）要跟着对齐。手动选集是父级先改集号再
  /// 调 [FilmInlinePlayerState.playEpisode]，不会经这里重复报。
  final ValueChanged<int>? onEpisodeChanged;

  /// 剧场模式开关变化（批7）：父级据此放开钉顶播放器的限高，
  /// 播放区放大沉浸、详情压到下方；关掉恢复 16:9。
  final ValueChanged<bool>? onTheaterChanged;

  @override
  State<FilmInlinePlayer> createState() => FilmInlinePlayerState();
}

class FilmInlinePlayerState extends State<FilmInlinePlayer>
    with WidgetsBindingObserver {
  late final InlineVideoPlayback _session;
  bool _started = false;
  bool _starting = false;
  bool _controlsVisible = true;

  /// 刷剧全屏外壳接管中：同一会话同一纹理只在刷剧页画，详情页
  /// 这边不重复挂 Texture（同 textureId 两处挂载会抢画面），
  /// 播放器本身不停不销毁，回程摘掉标记原地接着画。
  bool _externalSurface = false;
  Timer? _hideTimer;
  int _generation = 0;

  /// 剧场模式（批7）：播放区放大沉浸，详情压到下方；再点恢复。
  bool _theater = false;
  bool get theater => _theater;

  /// 倍速 HUD（批7）：点倍速钮循环换档时在画面中央亮一下当前
  /// 档位，到时自隐；长按快进的屏显是另一套（LongPressSeek）。
  SpeedHudState _speedHud = const SpeedHudState();
  bool _speedHudVisible = false;
  Timer? _speedHudTimer;

  /// 画中画（悬浮窗）所有者 id：点画中画钮接通后非空；回前台、切集、
  /// 进全屏、控件销毁时都要收掉，避免小窗占着已被换掉的播放器。
  int? _pipOwner;

  /// 拖动预览位置（毫秒，拖进度条或横滑画面时非空）：这段时间里进度
  /// 条与时间文字都以它为准，会话的位置回声（seek 落地前还是旧位置）
  /// 不许把拇指拽回去；松手才真正 seek 一次。此前没有这一层：
  /// onChanged 每动一下就 seek 一次、回声一到进度就弹回旧位置，
  /// 真机上就是「拖不动 / 不能滑动快进」。
  double? _scrubMs;

  /// 横滑起点：先证明横向主导才接管，避免竖着划详情页时误触快进。
  Offset? _swipeOrigin;
  Duration _swipeStart = Duration.zero;

  /// 方向档（方向菜单三档）：竖屏档钉死不自动全屏；横屏档/跟随
  /// 系统时设备转横自动进横屏全屏。默认跟随系统。
  PlaybackOrientationMode _orientationMode = PlaybackOrientationMode.auto;

  /// 上次窗口是否横屏：只在竖→横的边沿触发自动全屏，横屏里
  /// 尺寸微调不重复交接；全屏退出回详情时设备若仍横着，不会
  /// 立刻又被送回去（没有新的边沿）。
  bool _wasLandscape = false;

  /// 自动全屏交接进行中：防 didChangeMetrics 连发重复销毁会话。
  bool _autoFullscreenBusy = false;

  InlineVideoPlayback get session => _session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = InlineVideoPlayback(
      contentLoader: widget.contentLoader,
      directoryLoader: (id, tab) async => [widget.episodes],
      playerFactory: widget.playerFactory,
    );
    _session.playing.addListener(_onPlayingChanged);
    _session.activeVid.addListener(_syncEpisodeWithSession);
    PipWindowService.instance.inPipMode.addListener(_onSystemPipChanged);
  }

  /// 会话集号变化时与父级对齐：自动连播推进后 activeVid 换成新集，
  /// 会话的集号与父级持有的不一致就报上去。手动选集时父级已先改
  /// 集号，比对相等、不会重复报。
  void _syncEpisodeWithSession() {
    if (!mounted) return;
    final index = _session.activeEpisodeIndex;
    if (index == null || index == widget.episodeIndex) return;
    widget.onEpisodeChanged?.call(index);
  }

  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    _hideTimer?.cancel();
    _speedHudTimer?.cancel();
    final pipOwner = _pipOwner;
    _pipOwner = null;
    if (pipOwner != null) unawaited(NativePlayer.stopFloating(pipOwner));
    _session.playing.removeListener(_onPlayingChanged);
    _session.activeVid.removeListener(_syncEpisodeWithSession);
    PipWindowService.instance.inPipMode.removeListener(_onSystemPipChanged);
    unawaited(_session.dispose());
    super.dispose();
  }

  @override
  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final view = views.isEmpty ? null : views.first;
    if (view == null) return;
    final size = view.physicalSize / view.devicePixelRatio;
    final landscape = size.width > size.height;
    final edge = landscape && !_wasLandscape;
    _wasLandscape = landscape;
    if (!edge || _autoFullscreenBusy) return;
    // 转横自动横屏全屏：只在已起播、有播放器、方向档不钉竖屏时。
    // 此前转横只是详情页跟着横过来、内嵌舞台还是 16:9 一块，
    // 用户观感是「无法横屏全屏」；交接走与全屏钮同一条路
    // （存档进度→整页横屏续播→退出回内嵌续播）。
    if (_orientationMode == PlaybackOrientationMode.portrait) return;
    if (!_started || !_hasPlayer || _session.error.value != null) return;
    _autoFullscreenBusy = true;
    unawaited(
      _openFullscreen().whenComplete(() => _autoFullscreenBusy = false),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 悬浮小窗在桌面/其他应用上层播；用户回到本应用就收窗回内嵌面
    // （与整页播放器 _stopFloating 的回程口径一致）。
    if (state == AppLifecycleState.resumed && _pipOwner != null) {
      unawaited(_stopPip());
    }
  }

  /// 收掉画中画悬浮窗（若开着）。原生侧按 owner 退休，迟到的停窗
  /// 不会误伤别的所有者。
  Future<void> _stopPip() async {
    final owner = _pipOwner;
    _pipOwner = null;
    if (owner != null) await NativePlayer.stopFloating(owner);
  }

  /// 画中画：把当前会话播放器搬进系统悬浮小窗（本应用既有的悬浮窗
  /// 服务，与整页播放器切后台小窗同一套）。要悬浮窗权限：没有就打开
  /// 系统设置页并给一句实话，不假装已进小窗。
  Future<void> _enterPip() async {
    if (!_started || !_hasPlayer) {
      _pipSnack('先开始播放，再用画中画');
      return;
    }
    if (_pipOwner != null) {
      _pipSnack('已经在画中画小窗里播放了');
      return;
    }
    final player = _session.player;
    final playerId = player?.playerId;
    if (player == null || playerId == null) {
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
      final episode = widget.episodes.isEmpty
          ? null
          : widget.episodes[widget.episodeIndex.clamp(
              0,
              widget.episodes.length - 1,
            )];
      final size = _session.videoSize.value;
      await NativePlayer.startFloating(
        owner: owner,
        playerId: playerId,
        title: widget.title,
        episode: episode?.title ?? '',
        playing: _session.playing.value,
        hasPrev: widget.episodeIndex > 0,
        hasNext: widget.episodeIndex + 1 < widget.episodes.length,
        positionMs: _session.position.value.inMilliseconds,
        durationMs: _session.duration.value.inMilliseconds,
        speed: _session.rate.value,
        videoWidth: size.width.round(),
        videoHeight: size.height.round(),
      );
      await NativePlayer.showFloating(owner);
      if (!mounted) {
        await NativePlayer.stopFloating(owner);
        return;
      }
      _pipOwner = owner;
      _showControlsTemporarily();
    } catch (_) {
      _pipSnack('画中画启动失败，这台设备可能不支持悬浮窗');
    }
  }

  void _pipSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _onPlayingChanged() {
    if (_session.playing.value) {
      _armHideTimer();
    } else {
      _hideTimer?.cancel();
    }
    // 系统画中画参数保鲜：内嵌会话在播时按 Home 也能自动进窗（开关
    // 开时）；暂停即把播放态同步成假，原生不会误进窗。
    final size = _session.videoSize.value;
    unawaited(
      PipWindowService.instance.updateParams(
        videoWidth: size.width.round(),
        videoHeight: size.height.round(),
        playbackActive: _session.playing.value,
      ),
    );
  }

  /// 系统画中画进/出窗：进窗即收起控件层（小窗里只剩画面），出窗
  /// 后控件随点按恢复（与全屏播放页同一口径）。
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
    if (!_started || !_hasPlayer) {
      _pipSnack('先开始播放，再用画中画小窗');
      return;
    }
    final size = _session.videoSize.value;
    final outcome = await PipWindowService.instance.enterPip(
      videoWidth: size.width.round(),
      videoHeight: size.height.round(),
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

  // 本播放器只挂影视区详情页：历史 kind 记 film，历史自动入架
  // 进影视区，不扫进短剧区。
  MediaItem get _series => MediaItem(
    id: widget.seriesId,
    seriesId: widget.seriesId,
    title: widget.title,
    cover: widget.coverUrl,
    author: '',
    badge: '',
    ep: '',
    kind: 'film',
  );

  bool get _hasPlayer => _session.hasPlayer;

  /// 从指定集起播（海报播放钮与选集格子都走这里）。
  /// [reuseIfSame] 刷剧回程用：会话已在播同一集就原地接着播，
  /// 不重新取流不转圈；切集/换线仍走 activate 重载。
  Future<void> playEpisode(int index, {bool reuseIfSame = false}) async {
    if (widget.episodes.isEmpty) return;
    final reuseTarget = index.clamp(0, widget.episodes.length - 1);
    if (reuseIfSame &&
        _session.hasPlayer &&
        _session.error.value == null &&
        _session.activeEpisodeIndex == reuseTarget) {
      _externalSurface = false;
      if (mounted) {
        setState(() {
          _started = true;
          _starting = false;
          _controlsVisible = true;
        });
      }
      _armHideTimer();
      return;
    }
    // 切集会换播放器：悬浮小窗还占着旧播放器时先收窗。
    await _stopPip();
    final target = index.clamp(0, widget.episodes.length - 1);
    final generation = ++_generation;
    setState(() {
      _started = true;
      _starting = true;
      _controlsVisible = true;
    });
    _armHideTimer();
    Duration? resume;
    try {
      final saved = await PlayerHistory(
        LibraryStore.instance,
      ).load(widget.seriesId);
      if (!mounted || generation != _generation) return;
      // 续播衔接（批7 核对补齐）：走统一判定——集对上才套位置、
      // 开头几秒等于没看、剩不到 5 秒等于看完从头播。此前这里
      // 裸读 position，进详情自动播会把已看完的一集续到片尾
      // 立刻完播/连播，跳过重看。
      resume = PlaybackResume.resumePositionForEpisode(
        saved: saved,
        episodes: widget.episodes,
        episodeIndex: target,
      );
    } catch (_) {
      // 本地历史读不到不阻断起播。
    }
    if (!mounted || generation != _generation) return;
    await _session.activate(
      _series,
      startEpisodeIndex: target,
      startPosition: resume,
    );
    if (!mounted || generation != _generation) return;
    setState(() => _starting = false);
    _armHideTimer();
  }

  Future<void> _togglePlay() async {
    if (!_started || _starting) {
      if (!_started) await playEpisode(widget.episodeIndex);
      return;
    }
    if (!_hasPlayer) {
      await playEpisode(widget.episodeIndex);
      return;
    }
    // 完播态下按播放 = 从头重播本集：先 seek 回零再恢复，不靠播放器
    // 对 ended 状态的兜底（原生已 ended 时直接 play 未必会重头播）。
    if (_session.completed.value) {
      await _replayFromStart();
      return;
    }
    if (_session.playing.value) {
      await _session.pause();
    } else {
      await _session.resume();
    }
    _showControlsTemporarily();
  }

  /// 从头重播本集（完播态的中央钮与双击手势共用）。
  Future<void> _replayFromStart() async {
    await _session.seek(Duration.zero);
    if (!mounted) return;
    await _session.resume();
    _showControlsTemporarily();
  }

  Future<void> _retry() async {
    await playEpisode(widget.episodeIndex);
  }

  Future<void> _cycleRate() async {
    final next = nextPlayerSpeed(_session.rate.value);
    await _session.selectRate(next);
    if (!mounted) return;
    // 倍速 HUD：换档即在画面中央亮当前档，到时自隐（连点续命）。
    setState(() {
      _speedHud = _speedHud.show(next, DateTime.now().millisecondsSinceEpoch);
      _speedHudVisible = true;
    });
    _speedHudTimer?.cancel();
    _speedHudTimer = Timer(
      const Duration(milliseconds: SpeedHudState.displayMs),
      () {
        if (mounted) setState(() => _speedHudVisible = false);
      },
    );
    _showControlsTemporarily();
  }

  /// 字幕快捷钮（批7）：开字幕轨选择层（内嵌/外挂轨都在宿主
  /// 枚举里，含「关闭字幕」与在线字幕）；播放器未就绪给实话。
  Future<void> _pickSubtitle() async {
    final player = _session.player;
    if (!_started || player == null || !player.isCreated) {
      _pipSnack('先开始播放，再选字幕');
      return;
    }
    await showPlayerTrackPicker(
      context: context,
      player: player,
      section: PlayerTrackSection.subtitles,
      seriesTitle: widget.title,
    );
    if (mounted) _showControlsTemporarily();
  }

  /// 剧场模式切换（批7）：播放区放大沉浸/恢复 16:9，父级放开
  /// 或收回钉顶限高；不重建播放器，进度与画面不断。
  void _toggleTheater() {
    setState(() => _theater = !_theater);
    widget.onTheaterChanged?.call(_theater);
    _showControlsTemporarily();
  }

  Future<void> _pickQuality() async {
    final variants = _session.variants;
    if (variants.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已是自动画质')));
      }
      return;
    }
    final current = _session.currentVariant;
    // 档位表按清晰度高→低排（批7）：上游顺序不保证最优在前，
    // 不能再假设 variants[0] 是最高档。返回值带 auto 标记区分
    // 「选了自动」与「划掉弹层没选」——此前两者都是 null，划掉
    // 也会误切到第一档。
    final sorted = sortedVariantsByQuality(variants);
    final picked =
        await showModalBottomSheet<({bool auto, EpisodeVariant? variant})>(
          context: context,
          builder: (sheetContext) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ListTile(title: Text('画质'), dense: true),
                for (final variant in sorted)
                  ListTile(
                    title: Text(variant.name),
                    trailing: current?.url == variant.url
                        ? const Icon(Icons.check_rounded)
                        : null,
                    onTap: () => Navigator.pop(sheetContext, (
                      auto: false,
                      variant: variant,
                    )),
                  ),
                ListTile(
                  title: const Text('自动（最高画质）'),
                  trailing: current == null
                      ? const Icon(Icons.check_rounded)
                      : null,
                  onTap: () =>
                      Navigator.pop(sheetContext, (auto: true, variant: null)),
                ),
              ],
            ),
          ),
        );
    if (!mounted || picked == null) return;
    if (picked.variant != null) {
      await _session.switchVariant(picked.variant!);
    } else if (picked.auto) {
      // 选「自动」= 上最高清晰度档（全是线路档时回第一条线路）。
      final target = highestQualityVariant(variants) ?? sorted.first;
      await _session.switchVariant(target);
    }
    _showControlsTemporarily();
  }

  void _openOrientationMenu() {
    showMenu<PlaybackOrientationMode>(
      context: context,
      position: const RelativeRect.fromLTRB(1000, 80, 16, 1000),
      items: const [
        PopupMenuItem(
          value: PlaybackOrientationMode.portrait,
          child: Text('竖屏播放'),
        ),
        PopupMenuItem(
          value: PlaybackOrientationMode.landscape,
          child: Text('横屏全屏'),
        ),
        PopupMenuItem(value: PlaybackOrientationMode.auto, child: Text('跟随系统')),
      ],
    ).then((mode) {
      if (mode == null || !mounted) return;
      _orientationMode = mode;
      switch (mode) {
        case PlaybackOrientationMode.portrait:
          unawaited(
            SystemChrome.setPreferredOrientations([
              DeviceOrientation.portraitUp,
            ]),
          );
        case PlaybackOrientationMode.landscape:
          _openFullscreen();
        case PlaybackOrientationMode.auto:
          unawaited(SystemChrome.setPreferredOrientations([]));
      }
    });
  }

  Future<void> _openFullscreen() async {
    if (!_started || !_hasPlayer) {
      widget.onFullscreen?.call();
      return;
    }
    // 全屏要销毁内嵌这台播放器：悬浮小窗先收，免得占着已销毁的实例。
    await _stopPip();
    // 整页播放器自己建一个原生实例：先把内联这台存档 + 销毁，
    // 不然两台 ExoPlayer 并存会抢解码器。
    await _session.disposePlayer();
    if (!mounted) return;
    setState(() {
      _starting = false;
      _controlsVisible = true;
    });
    widget.onFullscreen?.call();
  }

  /// 挂起内嵌会话供外部全屏页接管：与 [_openFullscreen] 同一条
  /// 交接（悬浮小窗先收、进度先存档、播放器销毁），只差不推整页播放器。
  Future<void> suspendForExternalPlayback() async {
    await _stopPip();
    await _session.disposePlayer();
    if (!mounted) return;
    setState(() {
      _starting = false;
      _controlsVisible = true;
    });
  }

  /// 进刷剧：同一会话交刷剧页共用（2026-12-30 用户令来回切换
  /// 接着播不重新加载）。只收悬浮小窗、摘掉本页纹理挂载，
  /// 播放器不停不销毁不重新取流；回程 [endSharedExternalPlayback]
  /// 摘标记原地接着画。会话还没起播时刷剧页经同一会话起播。
  Future<void> prepareSharedExternalPlayback() async {
    await _stopPip();
    _externalSurface = true;
    if (mounted) setState(() {});
  }

  /// 刷剧回程：恢复本页纹理挂载并与会话实际状态对齐（刷剧里
  /// 切过集/暂停过都以会话为准），不重新起播。
  void endSharedExternalPlayback() {
    _externalSurface = false;
    if (!mounted) return;
    setState(() {
      if (_session.hasPlayer) _started = true;
      _starting = false;
      _controlsVisible = true;
    });
    _armHideTimer();
  }

  void _showControlsTemporarily() {
    setState(() => _controlsVisible = true);
    _armHideTimer();
  }

  /// 拖动收尾：预览清掉、真正 seek 只发一次（经会话发，弹幕游标等
  /// 收尾动作都挂在会话的 seek 上，一次到位）。
  void _commitScrub() {
    final scrub = _scrubMs;
    _swipeOrigin = null;
    if (scrub == null) return;
    setState(() => _scrubMs = null);
    unawaited(_session.seek(Duration(milliseconds: scrub.round())));
    _showControlsTemporarily();
  }

  void _cancelScrub() {
    _swipeOrigin = null;
    if (_scrubMs != null) setState(() => _scrubMs = null);
  }

  /// 横滑快进（与主播放页 chrome 同规则：相对位移，整屏宽最多 ±90 秒）。
  /// 总时长未知（直播式/未就绪）时不接管，与进度条的禁用门一致。
  void _startSwipeSeek(DragStartDetails details) {
    if (_session.duration.value <= Duration.zero) return;
    _swipeOrigin = details.localPosition;
    _swipeStart = _session.position.value;
    _hideTimer?.cancel();
    if (!_controlsVisible) setState(() => _controlsVisible = true);
  }

  void _updateSwipeSeek(DragUpdateDetails details) {
    final origin = _swipeOrigin;
    if (origin == null) return;
    if (_scrubMs == null) {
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
      duration: _session.duration.value,
    );
    setState(() => _scrubMs = target.inMilliseconds.toDouble());
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    if (!_session.playing.value) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _session.playing.value) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  String _format(Duration value) {
    final hours = value.inHours;
    final minutes = value.inMinutes % 60;
    final seconds = value.inSeconds % 60;
    final tail =
        '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    return hours > 0 ? '$hours:$tail' : tail;
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    // 剧场模式（批7）：舞台高放大沉浸；普通态保持 16:9 全宽
    // （横屏限高由父级钉顶容器负责，剧场时父级放开）。
    final stageHeight = theaterStageHeight(
      screenWidth: screen.width,
      screenHeight: screen.height,
      theater: _theater,
    );
    return SizedBox(
      height: _theater ? stageHeight : null,
      child: AspectRatio(
        aspectRatio: _theater ? screen.width / stageHeight : 16 / 9,
        child: Container(
          key: const ValueKey('film-inline-player'),
          color: Colors.black,
          child: AnimatedBuilder(
            animation: Listenable.merge([
              _session.textureId,
              _session.firstFrame,
              _session.error,
              _session.playing,
              _session.completed,
              _session.position,
              _session.duration,
              _session.rate,
              _session.longPressSeek,
              _session.videoSize,
            ]),
            builder: (context, _) => _buildBody(),
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    final textureId = _session.textureId.value;
    final error = _session.error.value;
    final playing = _session.playing.value;
    final firstFrame = _session.firstFrame.value;
    final loading = _starting || (_started && _hasPlayer && !firstFrame);
    final showPoster = textureId == null || !firstFrame;
    final episode = widget.episodes.isEmpty
        ? null
        : widget.episodes[widget.episodeIndex.clamp(
            0,
            widget.episodes.length - 1,
          )];
    return Stack(
      fit: StackFit.expand,
      children: [
        if (textureId != null && !_externalSurface)
          _videoTexture(textureId)
        else if (widget.coverUrl.isNotEmpty)
          _poster()
        else
          const ColoredBox(color: Colors.black),
        if (showPoster && widget.coverUrl.isNotEmpty && textureId == null)
          Container(color: Colors.black.withValues(alpha: 0.35)),
        // 手势层在遮罩之下、控制键之下：点画面切控制显隐、双击切播放/暂停；
        // 暂停钮、重试钮与顶栏/底栏都在它上面，各自收自己的点按。
        if (_started && _hasPlayer && error == null)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                if (_controlsVisible) {
                  setState(() => _controlsVisible = false);
                  _hideTimer?.cancel();
                } else {
                  _showControlsTemporarily();
                }
              },
              onDoubleTap: _togglePlay,
              // 长按才出现快进/快退：左半屏快退、右半屏倍速快进，
              // 松手恢复；短按/横滑/拖进度条不触发。
              onLongPressStart: (details) {
                HapticFeedback.lightImpact();
                unawaited(
                  _session.startLongPressSeek(
                    longPressSeekDirectionFor(
                      details.localPosition.dx,
                      context.size?.width ?? 0,
                    ),
                  ),
                );
              },
              onLongPressEnd: (_) => unawaited(_session.endLongPressSeek()),
              onLongPressCancel: () => unawaited(_session.endLongPressSeek()),
              onScaleUpdate: handlePinchStretch,
              onHorizontalDragStart: _startSwipeSeek,
              onHorizontalDragUpdate: _updateSwipeSeek,
              onHorizontalDragEnd: (_) => _commitScrub(),
              onHorizontalDragCancel: _cancelScrub,
              child: const SizedBox.expand(),
            ),
          ),
        if (error != null)
          _errorOverlay(error)
        else if (loading)
          _loadingOverlay(episode)
        // 完播态（最后一集播完或「播完暂停」档）：明确的已播完呈现，
        // 排在暂停态之前——同样是停着，语义是「看完了」不是「暂停了」。
        else if (_session.completed.value && !playing)
          _completedOverlay(episode)
        // 控件层整层同显同隐（九项修法第 2 项）：中央暂停钮不再自成
        // 一层——未起播时它就是起播入口常驻；起播后跟顶栏/底栏共用
        // 同一个 _controlsVisible，隐时一起隐、显时一起显。
        else if (!_started || (!playing && _controlsVisible))
          _pausedOverlay(episode),
        if (_session.longPressSeek.value != null)
          LongPressSeekIndicator(state: _session.longPressSeek.value!),
        // 倍速 HUD（批7）：换档瞬间中央亮档位，不挡手势（IgnorePointer）。
        if (_speedHudVisible)
          IgnorePointer(
            child: Center(
              child: Container(
                key: const ValueKey('film-inline-speed-hud'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  _speedHud.label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ),
        if (_controlsVisible || !_started) _topBar(),
        // 全屏只留底栏一个：未起播也显底栏，免得删顶栏后起播前
        // 没有全屏入口。
        if ((_controlsVisible || !_started) && error == null) _bottomControls(),
      ],
    );
  }

  Widget _videoTexture(int textureId) {
    final size = _session.videoSize.value;
    final turns = _session.rotation.value;
    // 显示比例:90/270 旋转时宽高互换,与直播 displayAspectRatio 同口径;
    // 用编码比例排盒再 RotatedBox 会把竖画面拉回横盒变形(用户报拉伸)。
    final swapped = turns % 2 == 1;
    final aspect = size.width > 0 && size.height > 0
        ? (swapped ? size.height / size.width : size.width / size.height)
        : 16 / 9;
    return DisplayModeVideoSurface(
      aspectRatio: aspect,
      quarterTurns: turns,
      child: Texture(
        key: const ValueKey('film-inline-texture'),
        textureId: textureId,
        filterQuality: FilterQuality.medium,
      ),
    );
  }

  Widget _poster() {
    // 封面形态不止旧壳代理一种（proxy://、http 明文图、回环不透明
    // 形态都会在手机上失败），统一走 resolveCoverUrl 换地址。
    final resolved = resolveCoverUrl(
      widget.coverUrl,
      proxyBase: LocalMediaProxy.instance.baseUrl,
    );
    return CachedNetworkImage(
      imageUrl: resolved.url,
      httpHeaders: resolved.headers,
      fit: BoxFit.cover,
      errorWidget: (_, _, _) => const ColoredBox(color: Colors.black),
      placeholder: (_, _) => const ColoredBox(color: Colors.black),
    );
  }

  Widget _loadingOverlay(Chapter? episode) {
    return Container(
      color: Colors.black.withValues(alpha: 0.45),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 44,
              height: 44,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFFF6B4A)),
              ),
            ),
            if (episode != null) ...[
              const SizedBox(height: 12),
              Text(
                '正在准备播放 · ${episode.title}',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _pausedOverlay(Chapter? episode) {
    if (widget.episodes.isEmpty) {
      return const Center(
        child: Text(
          '暂无剧集',
          style: TextStyle(color: Colors.white70, fontSize: 13),
        ),
      );
    }
    return Center(
      child: IconButton.filled(
        key: const ValueKey('film-inline-play'),
        tooltip: '播放',
        onPressed: _togglePlay,
        icon: const Icon(Icons.play_arrow_rounded, size: 40),
        style: IconButton.styleFrom(
          minimumSize: const Size(64, 64),
          backgroundColor: Colors.white.withValues(alpha: 0.92),
          foregroundColor: Colors.black87,
        ),
      ),
    );
  }

  /// 完播态呈现：重播钮 + 「已播完」字样。不自动回跳第一集、不黑屏
  /// 假死——停在最后一帧上，用户点重播才从头来。
  Widget _completedOverlay(Chapter? episode) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton.filled(
            key: const ValueKey('film-inline-replay'),
            tooltip: '从头重播',
            onPressed: _replayFromStart,
            icon: const Icon(Icons.replay_rounded, size: 36),
            style: IconButton.styleFrom(
              minimumSize: const Size(64, 64),
              backgroundColor: Colors.white.withValues(alpha: 0.92),
              foregroundColor: Colors.black87,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            episode == null ? '已播完' : '已播完 · ${episode.title}',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
        ],
      ),
    );
  }

  Widget _errorOverlay(String message) {
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.all(16),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.error_outline_rounded,
              color: Colors.white70,
              size: 32,
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton(
                  key: const ValueKey('film-inline-retry'),
                  onPressed: _retry,
                  child: const Text('重试'),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  key: const ValueKey('film-inline-error-fullscreen'),
                  onPressed: _openFullscreen,
                  child: const Text('全屏播放'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 内嵌控件层小触控口径（九项修法第 1/5/7/8/9 项）：按钮触控区
  /// 36dp（IconButton 默认会撑到 48，这里用定尺盒子压住）、图标
  /// 直接落在画面上不要底板。
  Widget _barButton({
    required Key key,
    required String tooltip,
    required VoidCallback? onPressed,
    required IconData icon,
    double iconSize = 20,
  }) {
    return SizedBox.square(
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
  }

  Widget _topBar() {
    return Positioned(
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
        // 第 8 项：顶栏贴画面最上边排布（上内边距 0）。
        padding: const EdgeInsets.fromLTRB(2, 0, 4, 10),
        child: Row(
          children: [
            _barButton(
              key: const ValueKey('film-inline-back'),
              tooltip: '返回',
              onPressed: widget.onBack,
              icon: Icons.arrow_back_ios_new_rounded,
              iconSize: 19,
            ),
            const Spacer(),
            _coreBadge(),
            const SizedBox(width: 2),
            _barButton(
              key: const ValueKey('film-inline-orientation'),
              tooltip: '方向控制',
              onPressed: _openOrientationMenu,
              icon: Icons.screen_rotation_alt_rounded,
            ),
          ],
        ),
      ),
    );
  }

  /// 播放器后端徽标：照火蚁TV的版式画成 MPV（用户点的图就是这个样子）。
  /// 底下真是原生 ExoPlayer——第 14 轮撤 libmpv 时云端门禁要求 Android
  /// 保留 ExoPlayer，引擎没换；点徽标只说明这一点，不切换后端。
  /// 九项修法第 5/9 项：胶囊再缩小一档，且去掉深色底板与描边，字直接
  /// 落在画面上（加一层轻投影保可读）。
  Widget _coreBadge() {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const ValueKey('film-inline-core'),
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('当前播放器：原生 ExoPlayer')));
        },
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
    );
  }

  Widget _bottomControls() {
    final position = _session.position.value;
    final duration = _session.duration.value;
    final rate = _session.rate.value;
    final qualityLabel = _qualityLabel();
    final max = duration.inMilliseconds.toDouble();
    final value = max > 0
        ? position.inMilliseconds.toDouble().clamp(0, max).toDouble()
        : 0.0;
    // 拖动中以预览位置为准：进度条与左端时间都跟着手指走，不被会话
    // 的位置回声拽回旧位置。
    final shownMs = _scrubMs ?? value;
    final shownPosition = Duration(milliseconds: shownMs.round());
    return Positioned(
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
            // 播放快捷条（批7 核对补齐）：倍速 / 清晰度 / 字幕一排
            // 文字钮在左，选集 / 剧场 / 画中画 / 系统画中画 / 全屏
            // 图标钮在右。此前缺字幕钮（字幕只能进整页播放器选）、
            // 缺剧场钮。
            Row(
              children: [
                _pillButton(
                  key: const ValueKey('film-inline-speed'),
                  label: playerSpeedLabel(rate),
                  tooltip: '倍速',
                  onPressed: _cycleRate,
                ),
                const SizedBox(width: 4),
                _pillButton(
                  key: const ValueKey('film-inline-quality'),
                  label: qualityLabel,
                  tooltip: '清晰度',
                  onPressed: _pickQuality,
                ),
                const SizedBox(width: 4),
                const DisplayModeCycleButton(
                  buttonKey: ValueKey('film-inline-display-mode'),
                ),
                const SizedBox(width: 4),
                _pillButton(
                  key: const ValueKey('film-inline-subtitle'),
                  label: '字幕',
                  tooltip: '字幕',
                  onPressed: () => unawaited(_pickSubtitle()),
                ),
                const Spacer(),
                _barButton(
                  key: const ValueKey('film-inline-episodes'),
                  tooltip: '选集',
                  onPressed: widget.onOpenEpisodes,
                  icon: Icons.grid_view_rounded,
                ),
                _barButton(
                  key: const ValueKey('film-inline-theater'),
                  tooltip: _theater ? '退出剧场模式' : '剧场模式',
                  onPressed: _toggleTheater,
                  icon: _theater
                      ? Icons.theaters_rounded
                      : Icons.theaters_outlined,
                  iconSize: 19,
                ),
                _barButton(
                  key: const ValueKey('film-inline-pip'),
                  tooltip: '画中画',
                  onPressed: () => unawaited(_enterPip()),
                  icon: Icons.picture_in_picture_alt_rounded,
                  iconSize: 19,
                ),
                _barButton(
                  key: const ValueKey('film-inline-system-pip'),
                  tooltip: '系统画中画',
                  onPressed: () => unawaited(_enterSystemPip()),
                  icon: Icons.picture_in_picture_rounded,
                  iconSize: 19,
                ),
                _barButton(
                  key: const ValueKey('film-inline-fullscreen'),
                  tooltip: '全屏',
                  onPressed: _openFullscreen,
                  icon: Icons.fullscreen_rounded,
                  iconSize: 21,
                ),
              ],
            ),
            Row(
              children: [
                Text(
                  _format(shownPosition),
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
                      value: shownMs,
                      max: max > 0 ? max : 1.0,
                      onChangeStart: max > 0
                          ? (v) {
                              _hideTimer?.cancel();
                              setState(() => _scrubMs = v);
                            }
                          : null,
                      onChanged: max > 0
                          ? (v) {
                              // 拖动中只更新预览，不发 seek：每动一下就
                              // seek 一次会把原生侧塞满过期目标，位置
                              // 回声还会把进度拽回旧位置。
                              setState(() => _scrubMs = v);
                            }
                          : null,
                      onChangeEnd: max > 0 ? (_) => _commitScrub() : null,
                    ),
                  ),
                ),
                Text(
                  _format(duration),
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _qualityLabel() {
    final current = _session.currentVariant;
    if (current != null) return current.name;
    return '自动';
  }

  /// 文字钮（倍速/画质）：九项修法第 9 项——去掉胶囊深色底板与描边，
  /// 文字直接落在画面上（轻投影保可读），只留涟漪反馈。
  Widget _pillButton({
    required Key key,
    required String label,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Material(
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
  }
}

/// 方向菜单的三档：竖屏留在详情页、横屏进整页全屏、自动跟随系统。
enum PlaybackOrientationMode { portrait, landscape, auto }
