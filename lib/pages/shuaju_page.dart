import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/media_item.dart';
import '../services/inline_video_playback.dart';
import '../services/library_store.dart' show ReaderStore;
import '../services/native_player.dart';
import '../services/shuaju_mode.dart';
import '../widgets/player/display_mode_surface.dart';

/// 刷剧模式页（移植自鸿蒙 DS 刷剧模式：`binge_mode.dart` +
/// `binge_chrome_layer.dart` + `kernel_fullscreen_page.dart` 的刷剧 chrome）。
///
/// DS 原版是 GetX + PlayerKernel 全屏路由；视界版改走视界既有链：
/// 播放会话直接复用影视区内联播放器那套 [InlineVideoPlayback]
///（同一 contentLoader 取流、同一完播自动连播、同一记忆播放落盘），
/// 不另起播放旁路、不碰鉴权。
///
/// 形态（对标 DS §四 + 用户截图）：
/// - 竖屏全屏、黑底；进页钉死竖屏，退出恢复跟随系统；
/// - 上滑下一集、下滑上一集（DS：上滑切集 + 选集胶囊两条路）；
/// - 播完自动下一集（会话的完播连播；最后一集停完播态）；
/// - 顶栏集数标题 + 右上角 `当前集/总集数`（截图里的 `1/109`），
///   底部片名 + `第N集 · 全M集` 副行 + 进度条 + 选集胶囊；
/// - 返回键/系统返回退出回详情，返回值是最后停的集下标；共享会话
///   不销毁，回详情同一台播放器接着播。
class ShuajuPage extends StatefulWidget {
  const ShuajuPage({
    super.key,
    required this.seriesId,
    required this.title,
    required this.coverUrl,
    required this.episodes,
    this.startIndex = 0,
    this.contentLoader,
    this.playerFactory,
    this.historyStore,
    this.lineName = '',
    this.lineCount = 1,
    this.remarks = '',
    this.sharedSession,
    this.seriesKind = 'video',
  });

  /// 剧 id：历史存档与取流共用这一份（与内联播放器同一口径）。
  final String seriesId;
  final String title;
  final String coverUrl;

  /// 全集目录（切集与取流都从这里取）。
  final List<Chapter> episodes;

  /// 进页起播集下标（详情页当前集/续看集）。
  final int startIndex;

  /// 取流：(itemId, tab) -> 取流响应。影视区传站客户端的取流，
  /// 与内联播放器同一个，不另开一条。
  final Future<Map<String, dynamic>> Function(String itemId, String tab)?
  contentLoader;

  /// 测试缝：注入假播放器。
  final NativePlayer Function()? playerFactory;

  /// 历史存档注入（测试缝；不传则会话走默认 LibraryStore）。
  final ReaderStore? historyStore;

  /// 底部副行用的线路名/线路数（站原字段；单线路不显示）。
  final String lineName;
  final int lineCount;

  /// 完结判定用的备注（站原字段）。
  final String remarks;

  /// 详情页内嵌播放器交过来的同一播放会话（2026-12-30 用户令：
  /// 正常播放与刷剧来回切换接着播不重新加载）。传了就共用这一台
  /// 播放器：进页不重新取流、退出不销毁，只换界面外壳；切集/换线
  /// 才经会话 activate 重载。不传（演员库等入口）照旧自建会话。
  final InlineVideoPlayback? sharedSession;

  /// 历史 kind：影视详情交接传 film，与内嵌播放器同口径。
  final String seriesKind;

  @override
  State<ShuajuPage> createState() => ShuajuPageState();
}

class ShuajuPageState extends State<ShuajuPage> {
  late final InlineVideoPlayback _session;
  late int _currentIndex;
  bool _started = false;
  bool _starting = false;
  bool _controlsVisible = true;
  Timer? _hideTimer;

  /// 首次进页的切集提示（上滑下一集 · 下滑上一集），亮几秒自隐。
  bool _hintVisible = true;
  Timer? _hintTimer;

  /// 拖动预览位置（毫秒）：拖进度条期间进度条与时间文字以它为准，
  /// 松手才真正 seek 一次（与内联播放器同一做法）。
  double? _scrubMs;

  /// 本次竖滑累计位移（上滑为负）：与松手速度一起判切集方向。
  double _dragDy = 0;

  InlineVideoPlayback get session => _session;

  MediaItem get _series => MediaItem(
    id: widget.seriesId,
    seriesId: widget.seriesId,
    title: widget.title,
    cover: widget.coverUrl,
    author: '',
    badge: '',
    ep: '',
    kind: widget.seriesKind,
  );

  bool get _hasPlayer => _session.hasPlayer;

  String get _episodeTitle =>
      shuajuEpisodeTitle(_currentEpisodeTitle, _currentIndex);

  String get _currentEpisodeTitle {
    if (widget.episodes.isEmpty) return '';
    return widget
        .episodes[_currentIndex.clamp(0, widget.episodes.length - 1)]
        .title;
  }

  String get _subtitle => shuajuSubtitle(
    episodeNumber: _currentIndex + 1,
    total: widget.episodes.length,
    lineName: widget.lineName,
    lineCount: widget.lineCount,
    remarks: widget.remarks,
  );

  String get _episodesLabel => shuajuEpisodesLabel(
    finished: shuajuIsFinished(widget.remarks, widget.episodes.length),
    total: widget.episodes.length,
  );

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.episodes.isEmpty
        ? 0
        : widget.startIndex.clamp(0, widget.episodes.length - 1);
    // 竖屏全屏：进页钉死竖屏（DS 进刷剧的方向快照口径），退出恢复。
    unawaited(
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
    );
    _session =
        widget.sharedSession ??
        InlineVideoPlayback(
          directoryLoader: (id, tab) async => [widget.episodes],
          contentLoader: widget.contentLoader,
          playerFactory: widget.playerFactory,
          historyStore: widget.historyStore,
        );
    _session.activeVid.addListener(_syncEpisodeWithSession);
    _hintTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _hintVisible = false);
    });
    // 共享会话已在播（详情页正常播放交接）：同流同集同进度直接接管，
    // 不 activate、不重新取流、不转圈；集号以会话实际在播的为准
    // （进页瞬间完播连播可能已推进）。会话还没起播/已报错才起播，
    // 起播也走同一会话，回详情继续共用。
    final sharedIndex = _session.activeEpisodeIndex;
    if (widget.sharedSession != null &&
        _session.hasPlayer &&
        _session.error.value == null &&
        sharedIndex != null &&
        widget.episodes.isNotEmpty) {
      _currentIndex = sharedIndex.clamp(0, widget.episodes.length - 1);
      _started = true;
      _starting = false;
      _armHideTimer();
    } else if (widget.episodes.isNotEmpty) {
      _starting = true;
      _started = true;
      unawaited(_activateCurrent());
    }
  }

  /// 会话集号变化时与页级集号对齐：完播自动连播推进后 activeVid 换成
  /// 新集，页级集号（顶栏标题、计数、选集高亮）跟着对齐。手动切集是
  /// 页级先改集号再调 activate，比对相等、不会重复报（与内联播放器
  /// `_syncEpisodeWithSession` 同一做法）。
  void _syncEpisodeWithSession() {
    if (!mounted) return;
    final index = _session.activeEpisodeIndex;
    if (index == null || index == _currentIndex) return;
    // 自动连播落到禁用集：直接跳到下一条可播集，不进取流、不报错。
    if (widget.episodes[index].disabled) {
      final next = shuajuNextIndex(
        index,
        widget.episodes.length,
        isDisabled: (i) => widget.episodes[i].disabled,
      );
      if (next != null) {
        unawaited(_switchTo(next));
      }
      return;
    }
    setState(() => _currentIndex = index);
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _hintTimer?.cancel();
    _session.activeVid.removeListener(_syncEpisodeWithSession);
    // 退出恢复方向跟随系统（与内联播放器方向菜单「跟随系统」同一口径）。
    unawaited(SystemChrome.setPreferredOrientations([]));
    // 共享会话归详情页所有：退出刷剧不销毁播放器，回详情接着播；
    // 自建会话照旧随页销毁。
    if (widget.sharedSession == null) unawaited(_session.dispose());
    super.dispose();
  }

  Future<void> _activateCurrent() async {
    await _session.activate(_series, startEpisodeIndex: _currentIndex);
    if (!mounted) return;
    setState(() => _starting = false);
    _armHideTimer();
  }

  /// 切到指定集（上滑/下滑/选集胶囊共用）：禁用集不进取流，
  /// 直接给一句实话。起播位置由会话按落盘历史自动续播。
  Future<void> _switchTo(int index) async {
    if (widget.episodes.isEmpty) return;
    final target = index.clamp(0, widget.episodes.length - 1);
    if (widget.episodes[target].disabled) {
      _snack('该剧集暂不可播放');
      return;
    }
    setState(() {
      _currentIndex = target;
      _starting = true;
      _controlsVisible = true;
    });
    _armHideTimer();
    await _session.activate(_series, startEpisodeIndex: target);
    if (!mounted) return;
    setState(() => _starting = false);
    _armHideTimer();
  }

  void _swipeNext() {
    final next = shuajuNextIndex(
      _currentIndex,
      widget.episodes.length,
      isDisabled: (i) => widget.episodes[i].disabled,
    );
    if (next == null) {
      _snack('已经是最后一集');
      return;
    }
    unawaited(_switchTo(next));
  }

  void _swipePrev() {
    final prev = shuajuPrevIndex(
      _currentIndex,
      isDisabled: (i) => widget.episodes[i].disabled,
    );
    if (prev == null) {
      _snack('已经是第一集');
      return;
    }
    unawaited(_switchTo(prev));
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    final step = shuajuSwipeStep(
      dy: _dragDy,
      velocity: details.primaryVelocity ?? 0,
    );
    _dragDy = 0;
    if (step > 0) {
      _swipeNext();
    } else if (step < 0) {
      _swipePrev();
    }
  }

  Future<void> _togglePlay() async {
    if (!_started || _starting) {
      if (!_started) await _switchTo(_currentIndex);
      return;
    }
    if (!_hasPlayer) {
      await _switchTo(_currentIndex);
      return;
    }
    // 完播态下按播放 = 从头重播本集：先 seek 回零再恢复。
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

  Future<void> _replayFromStart() async {
    await _session.seek(Duration.zero);
    if (!mounted) return;
    await _session.resume();
    _showControlsTemporarily();
  }

  Future<void> _retry() async {
    await _switchTo(_currentIndex);
  }

  /// 退出回详情：返回值是最后停的集下标；共享会话不销毁接着播。
  void _exit() {
    Navigator.of(context).pop<int>(_currentIndex);
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _showControlsTemporarily() {
    setState(() => _controlsVisible = true);
    _armHideTimer();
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

  void _commitScrub() {
    final scrub = _scrubMs;
    if (scrub == null) return;
    setState(() => _scrubMs = null);
    unawaited(_session.seek(Duration(milliseconds: scrub.round())));
    _showControlsTemporarily();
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
    return PopScope(
      canPop: false,
      // 系统返回：拦下默认 pop，带最后集号回详情。
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _exit();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: AnimatedBuilder(
          animation: Listenable.merge([
            _session.textureId,
            _session.firstFrame,
            _session.error,
            _session.playing,
            _session.completed,
            _session.position,
            _session.duration,
            _session.videoSize,
          ]),
          builder: (context, _) => _buildBody(),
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
    final episode = widget.episodes.isEmpty
        ? null
        : widget.episodes[_currentIndex.clamp(0, widget.episodes.length - 1)];
    return Stack(
      fit: StackFit.expand,
      children: [
        if (textureId != null)
          _videoTexture(textureId)
        else if (widget.coverUrl.isNotEmpty)
          _poster()
        else
          const ColoredBox(color: Colors.black),
        // 手势层：点画面切控制显隐、双击切播放/暂停、竖滑切集。
        // 暂停钮、重试钮与顶栏/底栏都在它上面，各自收自己的点按。
        if (_started && _hasPlayer && error == null)
          Positioned.fill(
            child: GestureDetector(
              key: const ValueKey('shuaju-video-area'),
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
              onScaleUpdate: handlePinchStretch,
              onVerticalDragStart: (_) => _dragDy = 0,
              onVerticalDragUpdate: (details) => _dragDy += details.delta.dy,
              onVerticalDragEnd: _onVerticalDragEnd,
              onVerticalDragCancel: () => _dragDy = 0,
              child: const SizedBox.expand(),
            ),
          ),
        if (error != null)
          _errorOverlay(error)
        else if (loading)
          _loadingOverlay(episode)
        else if (_session.completed.value && !playing)
          _completedOverlay(episode)
        else if (!_started || (!playing && _controlsVisible))
          _pausedOverlay(episode),
        if (_hintVisible && _started && error == null)
          IgnorePointer(
            child: Center(
              child: Container(
                key: const ValueKey('shuaju-swipe-hint'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Text(
                  '上滑下一集 · 下滑上一集',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            ),
          ),
        if (_controlsVisible) _topBar(),
        if (_controlsVisible && _started && _hasPlayer && error == null)
          _bottomInfo(),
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
        key: const ValueKey('shuaju-texture'),
        textureId: textureId,
        filterQuality: FilterQuality.medium,
      ),
    );
  }

  Widget _poster() {
    return CachedNetworkImage(
      imageUrl: widget.coverUrl,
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
        key: const ValueKey('shuaju-play'),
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

  /// 完播态：重播钮 + 「已播完」字样 + 下一集入口（有下一集时）。
  /// 最后一集播完不回跳第一集，停在最后一帧上。
  Widget _completedOverlay(Chapter? episode) {
    final next = shuajuNextIndex(
      _currentIndex,
      widget.episodes.length,
      isDisabled: (i) => widget.episodes[i].disabled,
    );
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton.filled(
            key: const ValueKey('shuaju-replay'),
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
          if (next != null) ...[
            const SizedBox(height: 12),
            FilledButton(
              key: const ValueKey('shuaju-next-episode'),
              onPressed: () => unawaited(_switchTo(next)),
              style: FilledButton.styleFrom(
                backgroundColor: Colors.white.withValues(alpha: 0.92),
                foregroundColor: Colors.black87,
              ),
              child: const Text('下一集'),
            ),
          ],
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
                  key: const ValueKey('shuaju-retry'),
                  onPressed: _retry,
                  child: const Text('重试'),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  key: const ValueKey('shuaju-error-exit'),
                  onPressed: _exit,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white54),
                  ),
                  child: const Text('退出刷剧'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar() {
    final topInset = MediaQuery.paddingOf(context).top;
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
        padding: EdgeInsets.fromLTRB(2, topInset, 8, 10),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 36,
              child: IconButton(
                key: const ValueKey('shuaju-back'),
                tooltip: '返回',
                onPressed: _exit,
                padding: EdgeInsets.zero,
                iconSize: 19,
                icon: const Icon(
                  Icons.arrow_back_ios_new_rounded,
                  color: Colors.white,
                ),
              ),
            ),
            Expanded(
              child: Text(
                _episodeTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(width: 8),
            // 当前集/总集数（截图里的 `1/109`）。
            Container(
              key: const ValueKey('shuaju-counter'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                shuajuCounter(_currentIndex, widget.episodes.length),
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
    );
  }

  Widget _bottomInfo() {
    final position = _session.position.value;
    final duration = _session.duration.value;
    final max = duration.inMilliseconds.toDouble();
    final value = max > 0
        ? position.inMilliseconds.toDouble().clamp(0, max).toDouble()
        : 0.0;
    final shownMs = _scrubMs ?? value;
    final shownPosition = Duration(milliseconds: shownMs.round());
    final bottomInset = MediaQuery.paddingOf(context).bottom;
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
        padding: EdgeInsets.fromLTRB(16, 24, 16, bottomInset + 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: Color(0xB8FFFFFF)),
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
                          ? (v) => setState(() => _scrubMs = v)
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
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: _episodesCapsule()),
                const SizedBox(width: 12),
                const DisplayModeCycleButton(
                  buttonKey: ValueKey('shuaju-display-mode'),
                ),
                const SizedBox(width: 12),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    setState(() => _controlsVisible = false);
                    _hideTimer?.cancel();
                  },
                  child: Container(
                    width: 44,
                    height: 34,
                    decoration: BoxDecoration(
                      color: const Color(0x61000000),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(
                      Icons.visibility_off_outlined,
                      size: 18,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 选集胶囊：`选集 · 已完结 · 全N集`，点开底部选集表。
  Widget _episodesCapsule() {
    return GestureDetector(
      key: const ValueKey('shuaju-episodes'),
      behavior: HitTestBehavior.opaque,
      onTap: () => unawaited(_openEpisodeSheet()),
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: const Color(0x6B000000),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _episodesLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.white),
              ),
            ),
            const Icon(Icons.keyboard_arrow_up, size: 18, color: Colors.white),
          ],
        ),
      ),
    );
  }

  Future<void> _openEpisodeSheet() async {
    final picked = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: const Color(0xFF16161A),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              dense: true,
              title: Text(
                '选集',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Flexible(
              child: GridView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 2.2,
                ),
                itemCount: widget.episodes.length,
                itemBuilder: (context, index) {
                  final episode = widget.episodes[index];
                  final current = index == _currentIndex;
                  return FilledButton(
                    key: ValueKey('shuaju-episode-$index'),
                    onPressed: episode.disabled
                        ? null
                        : () => Navigator.pop(sheetContext, index),
                    style: FilledButton.styleFrom(
                      backgroundColor: current
                          ? const Color(0xFFFF6B4A)
                          : Colors.white.withValues(alpha: 0.12),
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: Colors.white.withValues(
                        alpha: 0.06,
                      ),
                      disabledForegroundColor: Colors.white38,
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      textStyle: const TextStyle(fontSize: 13),
                    ),
                    child: Text(
                      shuajuEpisodeTitle(episode.title, index),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _switchTo(picked);
  }
}
