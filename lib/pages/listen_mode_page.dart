import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../models/media_item.dart';
import '../services/api_client.dart';
import '../services/app_theme.dart';
import '../services/audio_floating_routes.dart';
import '../services/audio_preferences.dart';
import '../services/episode_source_cache.dart';
import '../services/library_store.dart';
import '../services/listening_session.dart';
import '../services/local_media_proxy.dart';
import '../services/poster_cache.dart';
import '../services/shell_proxy_url.dart';
import '../services/media_history_store.dart';
import '../services/native_player.dart';
import '../services/player_preferences.dart';
import '../widgets/home/home_design.dart';
import '../widgets/listen_progress_bar.dart';

/// 听书模式页（官方 `jm3.d0.y()` 的 `ShortSeriesLaunchArgs.setIsListenMode`
/// 语义）：独立于视频播放页的音频页——封面、剧名/集名、进度条、上一集/
/// 播放暂停/下一集与选集入口，播完自动连播到下一集。
///
/// 与官方的差异（取证与取舍 — 见
/// .agents/notes/implemented/feature/2026-09-29-listen-mode-and-font-scale.md）：
/// 官方是独立 Activity + 服务端听书数据链路；本页复用现有取流缓存，自建
/// [NativePlayer] 实例只听不看。后台续听靠 `ListenKeepAliveService` 前台
/// 服务保活（MIUI 会冻结无前台组件的后台进程）；在后台听书开关开启时
/// 后台照常出声。退出时回传最终进度，宿主把它写回视频播放页。
class ListenModePage extends StatefulWidget {
  const ListenModePage({
    super.key,
    required this.seriesTitle,
    required this.coverUrl,
    required this.episodes,
    required this.initialIndex,
    required this.resolveSource,
    this.historyId,
    this.historyStore,
    this.playerFactory,
    this.onAddToShelf,
  });

  final String seriesTitle;
  final String coverUrl;
  final List<Chapter> episodes;
  final int initialIndex;

  /// 记忆身份（剧 id）。非空时本页自己按集 + 集内秒数记忆：以前只在
  /// 退出把位置回传宿主，进程被杀 / 直接返回桌面就全丢了（用户口径
  /// 「所有播放/阅读全部要有记忆」）。这里用自己的 `listen` 历史作用域
  /// 落盘，不碰宿主那套（宿主的站点卡片续播仍按原 kind 记录）。
  final String? historyId;

  /// 测试/多库注入；生产用 [LibraryStore.instance]。
  final ReaderStore? historyStore;

  /// 解析某集的播放地址（宿主传 [EpisodeSourceCache] 的取流链路）。
  final Future<EpisodeSource?> Function(Chapter episode) resolveSource;

  /// 测试注入点；生产用 [NativePlayer.new]。
  final NativePlayer Function()? playerFactory;

  /// 引擎播放页内收藏：非空时顶栏显示收藏按钮；空时不显示
  /// （原站听书走自己的收藏，不混用引擎书架）。
  final VoidCallback? onAddToShelf;

  @override
  State<ListenModePage> createState() => _ListenModePageState();
}

class _ListenModePageState extends State<ListenModePage>
    with WidgetsBindingObserver {
  NativePlayer? _player;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  bool _switching = false;
  bool _popped = false;

  late int _index = widget.initialIndex.clamp(0, widget.episodes.length - 1);
  String _episodeTitle(int i) =>
      widget.episodes.isEmpty ? '' : widget.episodes[i].title;

  static const _rates = <double>[0.75, 1.0, 1.25, 1.5, 2.0];
  double _rate = 1.0;

  /// 播放位置（原生位置流约 5Hz）：只喂给进度区，不触发整页重建。
  final ValueNotifier<Duration> _position = ValueNotifier(Duration.zero);

  /// 总时长：`create` 完成时原生可能还不知道时长，`duration` 事件随后才到；
  /// 页面位置流不再整页 setState，所以它也必须有自己的通知。
  final ValueNotifier<Duration> _duration = ValueNotifier(Duration.zero);

  /// 记忆作用域 `listen:<剧id>`：与宿主（站点卡片续播）那套历史分开存，
  /// 各写各的，互不覆盖。
  late final ReaderStore? _historyStore = (widget.historyId ?? '').isEmpty
      ? null
      : scopedHistoryStore(
          widget.historyStore ?? LibraryStore.instance,
          'listen',
        );

  /// 播放中每 5 秒落一次盘（一次 Hive 写，不堵播放）。
  Timer? _persistTimer;

  /// 用户播放意图：原生被焦点/噪音暂停时 playWhenReady 会被清掉，
  /// 靠这个意图在心跳里把播放拉回来（锁屏黑屏自动暂停修复）。
  bool _wantPlay = false;

  // Official listen mode is ShortSeriesActivity, which hides the capsule.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AudioFloatingRouteScope.configure(context, hidden: true);
  }

  /// 听视频会话 id：此前本页不发布 ListeningSession，补丁/
  /// 站点库/女优库等防护全认不到这条听书路，照跑重活叠加
  /// 查杀（三报仍重启）。前缀防与小说 bookId 撞车误跟随。
  String get _sessionId =>
      'listen-mode:${widget.historyId ?? widget.seriesTitle}';

  @override
  void initState() {
    super.initState();
    ListeningSession.instance.begin(_sessionId);
    WidgetsBinding.instance.addObserver(this);
    unawaited(AudioPreferences.instance.load());
    NativePlayer.setRemoteCommandHandler(
      onAction: _handleRemoteAction,
      onSeek: (position) => unawaited(_player?.seek(position)),
      onBecomingNoisy: _handleBecomingNoisy,
    );
    unawaited(_startWithResume());
    _persistTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_player?.playWhenReady ?? false) unawaited(_savePosition());
      // 非自愿暂停看门狗：意图还在、播放器却被系统/容器暂停
      // （锁屏焦点丢失/噪音广播），重新 play 夺回；用户真暂停
      // 已清 _wantPlay，不会被拉起来。
      final player = _player;
      if (_wantPlay &&
          player != null &&
          player.isCreated &&
          !player.playing &&
          !player.buffering) {
        unawaited(player.play());
        unawaited(_startForeground());
      }
    });
    PlayerPreferences.loadPlaybackRate().then((rate) {
      if (!mounted) return;
      _rate = _rates.contains(rate) ? rate : 1.0;
      unawaited(_player?.setRate(_rate));
      if (mounted) setState(() {});
    });
  }

  /// 起播：先读上次听到哪儿，再交给 [_load]。
  ///
  /// 只恢复「同一集里的秒数」：宿主传进来的 [ListenModePage.initialIndex]
  /// 是用户当场点的集，属于明确的起播点，不拿历史去抢它。
  Future<void> _startWithResume() async {
    final startAt = await _loadSavedPosition();
    if (!mounted || _popped) return;
    await _load(_index, autoplay: true, startAt: startAt);
  }

  Future<Duration> _loadSavedPosition() async {
    final store = _historyStore;
    if (store == null || widget.episodes.isEmpty) return Duration.zero;
    try {
      final saved = await store.historyEntry(widget.historyId!);
      if (saved == null) return Duration.zero;
      final episode = saved['episode'];
      final position = saved['position'];
      if (episode is! num || position is! num || !position.isFinite) {
        return Duration.zero;
      }
      if (episode.toInt() != _index) return Duration.zero;
      if (saved['chapterId'] != widget.episodes[_index].itemId) {
        return Duration.zero;
      }
      final seconds = position.toDouble();
      if (seconds <= 0) return Duration.zero;
      return Duration(milliseconds: (seconds * 1000).round());
    } catch (_) {
      return Duration.zero;
    }
  }

  /// 把「第几集 + 本集听到多少秒」写进 `listen` 历史。
  ///
  /// 调用点：起播后巡检（5 秒一次）、切集前、退出、进后台。
  Future<void> _savePosition() async {
    final store = _historyStore;
    final player = _player;
    if (store == null || player == null || widget.episodes.isEmpty) return;
    if (_index < 0 || _index >= widget.episodes.length) return;
    final episode = widget.episodes[_index];
    final position = player.position;
    final duration = player.duration;
    try {
      await store.addHistory({
        'id': widget.historyId!,
        'kind': 'listen',
        'title': widget.seriesTitle,
        'cover': widget.coverUrl,
        'chapterId': episode.itemId,
        'episode': _index,
        'position': position.inMilliseconds / 1000,
        'duration': duration.inMilliseconds / 1000,
        // 单集有声没有「页」，progress 只给列表页兜底排序用。
        'progress': 0.0,
        'maxScroll': 0.0,
        'time': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (_) {
      // 存储失败不影响播放。
    }
  }

  void _handleRemoteAction(String action) {
    if (!mounted) return;
    switch (action) {
      case 'playPause':
        unawaited(_togglePlay());
      case 'play':
        if (!(_player?.playWhenReady ?? false)) unawaited(_togglePlay());
      case 'pause':
        if (_player?.playWhenReady ?? false) unawaited(_togglePlay());
      case 'prev':
        if (_index > 0) unawaited(_step(-1));
      case 'next':
        if (_index < widget.episodes.length - 1) unawaited(_step(1));
      case 'stop':
        _wantPlay = false;
        unawaited(_player?.pause());
        unawaited(_stopForeground());
        if (mounted) setState(() {});
    }
  }

  void _handleBecomingNoisy() {
    if (!mounted) return;
    // 后台/锁屏的噪音广播多半是容器息屏拆虚拟音频路由，不是用户
    // 拔耳机：保留播放意图，心跳看门狗续播，不杀保活。前台照旧暂停。
    if (WidgetsBinding.instance.lifecycleState !=
            AppLifecycleState.resumed &&
        AudioPreferences.instance.backgroundPlayback.value &&
        _wantPlay) {
      unawaited(_startForeground());
      return;
    }
    _wantPlay = false;
    unawaited(_player?.pause());
    unawaited(_stopForeground());
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 进后台先落一次盘：进程被系统回收也不丢进度。
    if (state != AppLifecycleState.resumed) {
      unawaited(_savePosition());
    }
    if (state != AppLifecycleState.resumed &&
        !AudioPreferences.instance.backgroundPlayback.value) {
      unawaited(_player?.pause());
      unawaited(_stopForeground());
      if (mounted) setState(() {});
    } else if (state != AppLifecycleState.resumed &&
        (_player?.playWhenReady ?? false)) {
      // 切后台瞬间刷新前台保活（inactive 时还来得及），防加载/缓冲中
      // 保活服务没钉住就被系统冻结回收。
      unawaited(_startForeground());
    }
  }

  @override
  void dispose() {
    _popped = true;
    ListeningSession.instance.clearIfBook(_sessionId);
    _persistTimer?.cancel();
    // 顺序要紧：先按还没释放的播放器读一次位置，再释放。
    unawaited(_savePosition());
    WidgetsBinding.instance.removeObserver(this);
    NativePlayer.clearRemoteCommandHandler();
    _completedSub?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _position.dispose();
    _duration.dispose();
    unawaited(_stopForeground());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _load(
    int index, {
    required bool autoplay,
    Duration startAt = Duration.zero,
  }) async {
    if (_switching || widget.episodes.isEmpty) return;
    _switching = true;
    // messenger 要等首个 await 之后再取：initState 的同步前缀里
    // dependOnInheritedWidget 会触发框架断言。
    ScaffoldMessengerState? messenger;
    try {
      // 切集前先把上一集的进度落盘（_index 此时还是旧集）。
      unawaited(_savePosition());
      final source = await widget.resolveSource(widget.episodes[index]);
      if (!mounted || _popped) return;
      messenger = ScaffoldMessenger.maybeOf(context);
      if (source == null || source.url.isEmpty) {
        messenger?.showSnackBar(const SnackBar(content: Text('本集暂时无法收听')));
        return;
      }
      // 选当前画质档（同一地址），没有档位信息就用主地址。
      final variants = source.variants;
      final variant = variants.isEmpty
          ? null
          : variants.firstWhere(
              (v) => v.url == source.url,
              orElse: () => variants.first,
            );
      final url = variant?.url ?? source.url;
      final keyHex = variant?.keyHex ?? source.keyHex;
      // 旧播放器释放后立即把字段置空：否则下面任何一步抛异常都会让 `_player`
      // 继续指向已释放的句柄，播放按钮可点却静默无响应。
      final previous = _player;
      _player = null;
      await previous?.dispose();
      NativePlayer? created;
      try {
        final player =
            (widget.playerFactory ??
            () => NativePlayer(audioOnly: true, listening: true))();
        created = player;
        await player.create(url, keyHex);
        await player.setRate(_rate);
        // 续听：同一集接着上次的秒数播；跨集由宿主卡片续播另管。
        if (startAt > Duration.zero) {
          await player.seek(startAt);
        }
        _wantPlay = autoplay;
        if (autoplay) unawaited(player.play());
        _completedSub?.cancel();
        _completedSub = player.completedStream.listen((completed) {
          if (completed) _onEpisodeEnded();
        });
        _positionSub?.cancel();
        _positionSub = player.positionStream.listen((position) {
          if (mounted && !_switching) _position.value = position;
        });
        _durationSub?.cancel();
        _durationSub = player.durationStream.listen((duration) {
          if (mounted && !_switching) _duration.value = duration;
        });
        if (!mounted) return;
        setState(() {
          _player = player;
          _index = index;
          _position.value = player.position;
          // 新集重置；已经拿到时长（事件早于订阅）时沿用播放器的值。
          _duration.value = player.duration;
        });
        // 所有权已交给 `_player`，不能在这里释放。
        created = null;
        unawaited(_startForeground());
      } finally {
        // 创建/初始化失败，或页面已卸载：新建的播放器不能泄漏。
        await created?.dispose();
      }
    } catch (_) {
      // `messenger` 要等首个 await 之后才能取（见上），而这里正是那条 await
      // 抛出的路径——不补取一次，取流失败会被静默吞掉，界面毫无提示。
      final state =
          messenger ?? (mounted ? ScaffoldMessenger.maybeOf(context) : null);
      state?.showSnackBar(const SnackBar(content: Text('本集暂时无法收听')));
    } finally {
      _switching = false;
    }
  }

  void _onEpisodeEnded() {
    // 听完一章不再加修为（2026-11-29 燃料更换，修为只来自
    // 游戏爆女优入库）。
    if (!mounted || _index >= widget.episodes.length - 1) return;
    // 官方听书列表连播：下一集自动接上。
    unawaited(_load(_index + 1, autoplay: true));
  }

  Future<void> _togglePlay() async {
    final player = _player;
    if (player == null) return;
    if (player.playWhenReady) {
      _wantPlay = false;
      await player.pause();
      await _startForeground();
    } else {
      _wantPlay = true;
      await player.play();
      await _startForeground();
    }
    if (mounted) setState(() {});
  }

  Future<void> _step(int delta) async {
    final target = _index + delta;
    if (target < 0 || target >= widget.episodes.length) return;
    await _load(target, autoplay: true);
  }

  Future<void> _startForeground() {
    if (!AudioPreferences.instance.backgroundPlayback.value) {
      return _stopForeground();
    }
    final player = _player;
    return NativePlayer.startListenForeground(
      title: widget.seriesTitle,
      episode: _episodeTitle(_index),
      // 通知左上角与系统媒体卡片显示的就是这张封面（对齐官方）。
      coverUrl: widget.coverUrl,
      playing: player?.playWhenReady ?? true,
      hasPrev: _index > 0,
      hasNext: _index < widget.episodes.length - 1,
      // 位置 + 倍速交给系统外推；总时长决定媒体卡片两侧的时间。
      positionMs: player?.position.inMilliseconds ?? 0,
      durationMs: player?.duration.inMilliseconds ?? 0,
      speed: _rate,
    );
  }

  Future<void> _stopForeground() => NativePlayer.stopListenForeground();

  Future<void> _seekTo(double value) async {
    final player = _player;
    if (player == null || player.duration.inMilliseconds <= 0) return;
    final target = Duration(
      milliseconds: (value * player.duration.inMilliseconds).round(),
    );
    // 拖动结束才走到这里：先把滑块钉在目标位置，等位置流回填。
    _position.value = target;
    await player.seek(target);
    if (!mounted) return;
    await _startForeground();
  }

  void _exitWithResult() =>
      Navigator.pop(context, (_index, _player?.position ?? Duration.zero));

  @override
  Widget build(BuildContext context) {
    final player = _player;
    final playing = player?.playWhenReady ?? false;
    final colors = _listenColors;
    // 返回时把「听到哪一集 + 进度」一起交给宿主：听书页可能已自动连播
    // 跨集，宿主要跟到那一集续看（官方 sync_progress_strategy_listen_mode）。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitWithResult();
      },
      child: Scaffold(
        key: const ValueKey('listen-page'),
        backgroundColor: colors.background,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          foregroundColor: colors.foreground,
          elevation: 0,
          leading: IconButton(
            key: const ValueKey('listen-page-back'),
            onPressed: _exitWithResult,
            icon: const Icon(LucideIcons.arrow_left),
          ),
          title: Text(
            widget.seriesTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          actions: [
            if (widget.onAddToShelf != null)
              IconButton(
                tooltip: '收藏',
                icon: const Icon(Icons.bookmark_add_outlined),
                onPressed: widget.onAddToShelf,
              ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: Center(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    // 系列海报全应用都是竖版：信息流卡与官方详情页封面
                    // 都是 5/7。这里给出明确框，而不是只给宽度——只给宽度时
                    // 高度由图片自身撑，受限时 BoxFit.cover 会裁掉海报；失败
                    // 占位也从正方形改成同一比例（issue #85）。
                    child: SizedBox(
                      width: 220,
                      height: 308,
                      child: Builder(
                        builder: (context) {
                          final resolved = resolveCoverUrl(
                            ApiClient.instance.absoluteUrl(widget.coverUrl),
                            proxyBase: LocalMediaProxy.instance.baseUrl,
                          );
                          if (resolved.url.isEmpty) {
                            return const SizedBox.expand();
                          }
                          return CachedNetworkImage(
                            cacheManager: PosterCache.instance,
                            imageUrl: resolved.url,
                            httpHeaders: resolved.headers,
                            key: const ValueKey('listen-cover'),
                            fit: BoxFit.cover,
                            fadeInDuration: Duration.zero,
                            fadeOutDuration: Duration.zero,
                            placeholder: (_, _) => const SizedBox.expand(),
                            errorWidget: (_, _, _) => const SizedBox.expand(),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '第 ${_index + 1} 集 · ${_episodeTitle(_index)}',
                      key: const ValueKey('listen-episode-title'),
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: colors.foreground,
                      ),
                    ),
                    const SizedBox(height: 4),
                    ListenProgressBar(
                      position: _position,
                      duration: _duration,
                      onSeek: _seekTo,
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          key: const ValueKey('listen-prev'),
                          onPressed: _index > 0
                              ? () => unawaited(_step(-1))
                              : null,
                          icon: const Icon(LucideIcons.skip_back, size: 40),
                          color: colors.foreground,
                          disabledColor: colors.disabled,
                        ),
                        const SizedBox(width: 24),
                        IconButton(
                          key: const ValueKey('listen-play'),
                          onPressed: player == null
                              ? null
                              : () => unawaited(_togglePlay()),
                          icon: Icon(
                            playing
                                ? LucideIcons.circle_pause
                                : LucideIcons.circle_play,
                            size: 64,
                          ),
                          color: colors.accent,
                        ),
                        const SizedBox(width: 24),
                        IconButton(
                          key: const ValueKey('listen-next'),
                          onPressed: _index < widget.episodes.length - 1
                              ? () => unawaited(_step(1))
                              : null,
                          icon: const Icon(LucideIcons.skip_forward, size: 40),
                          color: colors.foreground,
                          disabledColor: colors.disabled,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      children: [
                        for (final rate in _rates) _ratePill(context, rate),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }

  /// 整页配色：官方深色 #121212 / OLED 纯黑 / 墨水屏白底黑字。
  ///
  /// 深色下 AppBar 与按钮本来就是透明 + 白字；墨水屏必须单独翻成黑字。
  ({Color background, Color foreground, Color accent, Color disabled})
  get _listenColors {
    final palette = HomePalette.of(context);
    if (palette.eink) {
      return (
        background: palette.canvas,
        foreground: palette.ink,
        accent: palette.ink,
        disabled: palette.ink.withValues(alpha: 0.35),
      );
    }
    return (
      background: oledActive() ? Colors.black : const Color(0xFF121212),
      foreground: Colors.white,
      accent: const Color(0xFFFA6725),
      disabled: const Color(0x33FFFFFF),
    );
  }

  Widget _ratePill(BuildContext context, double rate) {
    final selected = rate == _rate;
    final palette = HomePalette.of(context);
    final eink = palette.eink;
    final background = eink
        ? (selected ? palette.ink : palette.canvas)
        : (selected ? const Color(0xFFFA6725) : const Color(0x14FFFFFF));
    final foreground = eink
        ? (selected ? palette.canvas : palette.ink)
        : (selected ? Colors.white : const Color(0x99FFFFFF));
    return InkWell(
      key: ValueKey('listen-rate-$rate'),
      onTap: () async {
        await _player?.setRate(rate);
        await PlayerPreferences.savePlaybackRate(rate);
        if (mounted) setState(() => _rate = rate);
        // 倍速是系统进度条外推的乘数，改了就得同步一次。
        unawaited(_startForeground());
      },
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(14),
          border: eink && !selected ? Border.all(color: palette.line) : null,
        ),
        child: Text(
          '${rate == rate.roundToDouble() ? rate.toInt() : rate}x',
          style: TextStyle(fontSize: 12, color: foreground),
        ),
      ),
    );
  }
}
