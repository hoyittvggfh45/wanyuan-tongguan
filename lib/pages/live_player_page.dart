import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/live_api.dart';
import '../services/live_drm.dart';
import '../services/live_platform.dart';
import '../services/live_settings.dart';
import '../services/live_sleep_timer.dart';
import '../services/live_sources.dart';
import '../services/live_speed_tracker.dart';
import '../services/live_store.dart';
import '../services/native_player.dart';
import '../services/playback_fallback.dart';
import '../services/player_preferences.dart';
import '../services/player_display_preferences.dart';
import '../services/player_system_ui.dart';
import '../services/screen_awake.dart';
import '../widgets/live_video_surface.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'live_status_panel.dart';

/// 直播全屏播放页：对齐火蚁TV live_player_screen.dart 的手机端控件层。
///
/// 画面直接用 NativePlayer（与点播同一路原生播放器），只做直播要做的事：
/// 上/下一个频道、频道列表、切换线路、睡眠定时、全屏、方向跟随画面比例。
/// 直播没有进度条与选集面板；顶栏只显示频道名与源名。
/// 控件布局照火蚁TV 复用的点播 PlayerControls（手机端）：
/// 顶栏 [返回 + 标题 + 旋转]，中部 [上一集 / 播放 / 下一集]，
/// 工具行 [睡眠定时 | 倍速 1x | 线路 | 选集]。
/// 方向跟随画面比例：竖屏流全屏仍是竖屏，横屏流全屏是横屏；
/// 用户按过旋转按钮后以手动选择为准，不再自动跟随。
/// 返回键两步走：先退出沉浸式（恢复系统栏），再按退出本页。
class LivePlayerPage extends StatefulWidget {
  const LivePlayerPage({
    super.key,
    required this.channels,
    required this.startIndex,
    required this.source,
    this.startRoute = 0,
    this.shuajuLive = false,
    this.groupId = '',
    this.fromFavourites = false,
  });

  final List<LiveChannel> channels;
  final int startIndex;
  final LiveSource source;

  /// 进全屏时的起始线路（内嵌页当前线路带过来，两页线路状态
  /// 不再各走各的）。
  final int startRoute;

  /// 刷剧直播形态（用户 2026-12-18 令照点播刷剧加一个）：
  /// 竖屏全屏钉死、上滑下一频道下滑上一频道，方向不跟随
  /// 画面比例横过来。频道表就是直播页当前源/当前分类的表
  /// （内置源与成人直播都在站点选择里，没开 18 成人源不进
  /// 表、刷剧里自然也刷不到）。
  final bool shuajuLive;

  /// 当前分组 id（直播页带过来）：全屏里换频道/线路写记忆
  /// 播放时一并记，下次进直播区恢复到同一分组。浏览页直达
  /// 全屏时为空，恢复落该源第一分组再按频道身份对。
  final String groupId;

  /// 频道表来自收藏视图：写记忆时记频道自己的源与分组。
  final bool fromFavourites;

  @override
  State<LivePlayerPage> createState() => _LivePlayerPageState();
}

class _LivePlayerPageState extends State<LivePlayerPage> {
  late List<LiveChannel> _channels;
  late int _index;
  late LiveSource _source;

  final _sleepTimer = LiveSleepTimer.instance;
  final _speedTracker = LiveSpeedTracker();

  NativePlayer? _player;
  List<StreamSubscription<dynamic>> _subs = [];
  int _generation = 0;
  int _route = 0;
  final Set<int> _triedRoutes = <int>{};
  bool _initVideo = true;
  String? _error;

  /// 当前倍速（照录屏改造批：原「1x」是只弹提示的假钮，改真变速）。
  double _rate = 1;

  /// 静音/铺满（与内嵌页触控层同口径，用户 2026-12-15 令
  /// 直播加上点播那套触控按钮）：切频道带过去，不重置。
  bool _muted = false;
  bool _fillScreen = false;

  /// 当前报错是不是 DRM 明示：是的话报错卡不给「重新连接」。
  bool _errorIsDrm = false;

  /// 起播停滞看门狗（与内嵌页同款 15 秒）：buffering / 等首帧
  /// 超时落报错卡带重试，DRM 频道除外（不起播、无从重试）。
  Timer? _bufferWatchdog;
  Timer? _audioAssuranceTimer;
  bool _audioReloaded = false;
  static const _bufferStallLimit = Duration(seconds: 15);

  /// DRM 明示文案（与内嵌页同口径）。
  static const _drmBlockedMessage = '该频道带 DRM 加密，当前播放器无法解密，暂时播不了';
  bool _playing = false;
  final String _screenAwakeOwner = ScreenAwake.owner('live-player');
  bool _controlsVisible = true;
  Timer? _hideTimer;
  bool _panel = false;
  bool _immersed = false;
  bool _landscape = true;
  bool _rotated = false;

  LiveChannel get _channel => _channels[_index];

  void _pauseForSleep() {
    unawaited(_player?.pause());
  }

  // 睡眠定时到期时调的暂停动作：存成字段，dispose 时按身份比对清掉。
  late final VoidCallback _pauseForSleepHandler = _pauseForSleep;

  @override
  void initState() {
    super.initState();
    _channels = widget.channels;
    _index = widget.startIndex.clamp(0, widget.channels.length - 1);
    _route = widget.startRoute;
    _source = widget.source;
    if (widget.shuajuLive) {
      // 刷剧直播钉死竖屏：_rotated 置真后方向不再跟随画面
      // 比例，横屏流也竖着刷（完整显示留黑边不裁）。
      _landscape = false;
      _rotated = true;
    }
    _sleepTimer.addListener(_sleepChanged);
    _sleepTimer.pausePlayback = _pauseForSleepHandler;
    // 睡眠定时默认时长：与内嵌页共用同一单例与同一默认应用
    //（已在倒计时时不重复起算，见 live_settings.dart）。
    unawaited(applyLiveSleepDefault());
    unawaited(_loadChannel(_index));
    unawaited(_enterFullscreenSystemUi());
    _scheduleHide();
  }

  void _sleepChanged() {
    if (mounted) setState(() {});
  }

  /// 起播停滞看门狗：从起播/进入 buffering 开始计时，15 秒内
  /// 没等到首帧或缓冲结束就落报错卡（带重试，与内嵌页同款）。
  void _armBufferWatchdog(int generation, NativePlayer player) {
    _bufferWatchdog?.cancel();
    _bufferWatchdog = Timer(_bufferStallLimit, () {
      if (!_isCurrentLoad(generation, player)) return;
      if (_tryNextRoute()) return;
      if (mounted) {
        setState(() {
          _error = '直播信号停滞：超过 15 秒没有新画面，请重新连接或换一个频道';
          _errorIsDrm = false;
          _initVideo = false;
        });
      }
    });
  }

  void _disarmBufferWatchdog() {
    _bufferWatchdog?.cancel();
    _bufferWatchdog = null;
  }

  /// 线路失效自动切换（2026-12-20 用户令全部区域）：当前线
  /// 判死切下一条没试过的线路，全试完回 false 交报错卡。
  bool _tryNextRoute() {
    if (!mounted || _channels.isEmpty) return false;
    _triedRoutes.add(_route);
    final next = nextUntriedRoute(_route, _channel.urls.length, _triedRoutes);
    if (next == null) return false;
    _route = next;
    unawaited(_loadChannel(_index, keepRoute: true, autoRouteSwitch: true));
    return true;
  }

  Future<void> _loadChannel(
    int index, {
    bool keepRoute = false,
    bool autoRouteSwitch = false,
  }) async {
    if (!autoRouteSwitch) {
      _triedRoutes.clear();
      _audioReloaded = false;
    }
    final generation = ++_generation;
    final channel = _channels[index];
    _sleepTimer.clearSleepPaused();
    _speedTracker.reset();
    if (!keepRoute) _route = 0;
    await _teardownPlayer();
    if (!mounted || generation != _generation) return;
    setState(() {
      _index = index;
      _initVideo = true;
      _error = null;
      _errorIsDrm = false;
      _playing = false;
    });
    // DRM 明示：判定带 DRM 的频道不起播、不重连，直接落明示
    // 报错卡（报错卡按 _errorIsDrm 不给「重新连接」入口）。
    // 魔蚁主树此处分流 EXO pane（5203915，TvboxPlayerPlugin 的
    // drm 参数 + dash 模块），本应用无对应通路（NativePlayer 插件
    // 无 MediaDrm、gradle 无 dash 模块），能归一化也统一出明示卡。
    if (liveDrmForChannel(channel) != null) {
      setState(() {
        _error = _drmBlockedMessage;
        _errorIsDrm = true;
        _initVideo = false;
      });
      return;
    }
    final player = NativePlayer();
    _player = player;
    _subscribe(player, generation);
    _armBufferWatchdog(generation, player);
    try {
      // 平台房间地址是明文 http FLV：直接给 ExoPlayer 会被 App 的明文
      // 策略拦掉（列表能拉、一点播就失败），先走本地中继转成 127.0.0.1。
      // 多线路频道按当前线路取地址（火蚁TV playRoute 语义）；单线路
      // 频道 urls 只有一条，_route 恒为 0。api 源（bilibili）列表里
      // 只有房间号没有直链，播之前按 token 现取播放地址；解析出的直链
      // 写回本页列表（收藏视图传进来的是不可改列表，写不进也不影响
      // 本次播放，见下 try/catch）。
      final route = _route.clamp(0, channel.urls.length - 1);
      var rawUrl = channel.urls[route];
      if (rawUrl.isEmpty && _source.protocol == LiveProtocol.api) {
        rawUrl = await resolveLiveApiPlayUrl(_source, channel);
        if (rawUrl.isEmpty) throw StateError('该频道暂时无法播放');
        final fixed = channel.copyWith(url: rawUrl, urls: [rawUrl]);
        try {
          _channels[index] = fixed;
        } catch (_) {}
      }
      final playUrl = await playableLiveUrl(rawUrl);
      await player.create(playUrl, '');
      if (!_isCurrentLoad(generation, player)) {
        await player.dispose();
        return;
      }
      if (player.lastError case final Object error) throw error;
      if (!_isCurrentLoad(generation, player)) return;
      await player.play();
      // 切频道/切线路新建的播放器带上当前倍速（1x 时不调）与静音。
      if (_rate != 1) await player.setRate(_rate);
      await player.setVolume(_muted ? 0 : 1);
      if (!_isCurrentLoad(generation, player)) return;
      _armAudioAssurance(generation, player);
      if (mounted) setState(() {});
    } catch (error) {
      if (!_isCurrentLoad(generation, player)) return;
      _disarmBufferWatchdog();
      if (_tryNextRoute()) return;
      if (mounted) {
        setState(() {
          _error = error.toString();
          _initVideo = false;
        });
      }
    }
  }

  bool _isCurrentLoad(int generation, NativePlayer player) =>
      mounted && generation == _generation && identical(_player, player);

  void _subscribe(NativePlayer player, int generation) {
    _subs = [
      player.textureIdStream.listen((_) {
        if (_isCurrentLoad(generation, player) && mounted) setState(() {});
      }),
      player.firstFrameStream.listen((_) {
        if (_isCurrentLoad(generation, player) && mounted) {
          _disarmBufferWatchdog();
          setState(() => _initVideo = false);
          _followVideoRatio(player);
        }
      }),
      player.playingStream.listen((playing) {
        if (_isCurrentLoad(generation, player) && mounted) {
          setState(() => _playing = playing);
          unawaited(ScreenAwake.set(_screenAwakeOwner, playing));
        }
      }),
      player.bufferingStream.listen((_) {
        if (_isCurrentLoad(generation, player) && mounted) {
          // 缓冲开始重新计时，缓冲结束撤掉看门狗（与内嵌页同款）。
          if (player.buffering) {
            _armBufferWatchdog(generation, player);
          } else {
            _disarmBufferWatchdog();
          }
          setState(() {});
        }
      }),
      player.videoSizeStream.listen((_) {
        if (_isCurrentLoad(generation, player) && mounted) {
          setState(() {});
          _followVideoRatio(player);
        }
      }),
      player.errorStream.listen((error) {
        if (_isCurrentLoad(generation, player) && mounted) {
          _disarmBufferWatchdog();
          if (_tryNextRoute()) return;
          setState(() {
            _error = error.toString();
            _initVideo = false;
          });
        }
      }),
    ];
  }

  /// 无声自检（与内嵌页同口径）：1.2 秒选轨/恢复音量，4 秒
  /// 复检仍无音轨就换线，单线路整流重拉一次，不无限重试。
  void _armAudioAssurance(int generation, NativePlayer player) {
    _audioAssuranceTimer?.cancel();
    var checks = 0;
    void schedule(Duration delay) {
      _audioAssuranceTimer = Timer(delay, () async {
        if (!_isCurrentLoad(generation, player)) return;
        checks++;
        final hasAudio = await player.ensureAudioTrackSelected(
          muted: _muted,
        );
        if (!_isCurrentLoad(generation, player) || hasAudio) return;
        // 还没出首帧/仍在缓冲时音轨没枚举到不算无声，
        // 延后复检（最多三轮），不误换线。
        if (checks < 2 || (!player.firstFrameRendered && checks < 4)) {
          schedule(const Duration(milliseconds: 2800));
          return;
        }
        if (_tryNextRoute()) return;
        if (!_audioReloaded) {
          _audioReloaded = true;
          unawaited(
            _loadChannel(_index, keepRoute: true, autoRouteSwitch: true),
          );
        }
      });
    }

    schedule(const Duration(milliseconds: 1200));
  }

  /// 拆旧播放器并等它彻底释放：首次进直播时多路自愈重载
  /// 并发建播，旧播放器 dispose 未完新播放器就 play，两边
  /// 抢音频焦点，旧的释放时放弃焦点把新的压成无声（画面
  /// 在播）——切一次站点重建播放器就恢复，正是这个竞态。
  /// 起播路径必须 await 本方法再建新播放器，与切源后一致。
  Future<void> _teardownPlayer() async {
    _disarmBufferWatchdog();
    _audioAssuranceTimer?.cancel();
    _audioAssuranceTimer = null;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs = [];
    final player = _player;
    _player = null;
    if (player != null) await player.dispose();
  }

  /// 全屏方向跟随画面比例：竖屏流全屏仍是竖屏，横屏流全屏是横屏。
  /// 用户按过旋转按钮后以手动选择为准，不再自动跟随。
  void _followVideoRatio(NativePlayer player) {
    if (_rotated) return;
    final width = player.videoWidth;
    final height = player.videoHeight;
    if (width <= 0 || height <= 0) return;
    final landscape = width >= height;
    if (landscape == _landscape) return;
    _landscape = landscape;
    unawaited(_applyOrientation());
  }

  Future<void> _toggleRotate() async {
    _rotated = true;
    setState(() => _landscape = !_landscape);
    await _applyOrientation();
    await PlayerSystemUi.hide();
    _immersed = true;
  }

  Future<void> _applyOrientation() async {
    try {
      await SystemChrome.setPreferredOrientations(
        _landscape
            ? const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]
            : const [
                DeviceOrientation.portraitUp,
                DeviceOrientation.portraitDown,
              ],
      );
    } catch (_) {}
  }

  Future<void> _enterFullscreenSystemUi() async {
    await PlayerSystemUi.hide();
    _immersed = true;
    await _applyOrientation();
  }

  Future<void> _exitFullscreenSystemUi() async {
    try {
      await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]);
    } catch (_) {}
    await PlayerSystemUi.show();
    _immersed = false;
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (_panel) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleHide();
  }

  void _showControls() {
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    _scheduleHide();
  }

  /// 记忆播放：用户在全屏里真换了频道/线路才写上次选择
  /// （与直播页同一份落盘）；进全屏的初始起播不写，免得
  /// 自动回落的源开一次全屏就被记成上次源。
  void _rememberPlayback(LiveChannel channel, int route) {
    unawaited(
      LiveStore.instance.saveLastSelection(
        LiveLastSelection.forPlayback(
          sourceId: _source.id,
          groupId: widget.groupId,
          channel: channel,
          route: route,
          fromFavourites: widget.fromFavourites,
        ),
      ),
    );
  }

  void _switchChannel(int index) {
    if (index < 0 || index >= _channels.length || index == _index) return;
    _rememberPlayback(_channels[index], 0);
    unawaited(_loadChannel(index));
  }

  void _nextChannel() => _switchChannel((_index + 1) % _channels.length);

  void _prevChannel() =>
      _switchChannel((_index - 1 + _channels.length) % _channels.length);

  Future<void> _togglePlay() async {
    final player = _player;
    if (player == null) return;
    _sleepTimer.clearSleepPaused();
    if (_playing) {
      await player.pause();
    } else {
      await player.play();
    }
  }

  void _toggleMuted() {
    setState(() => _muted = !_muted);
    unawaited(_player?.setVolume(_muted ? 0 : 1));
    _showControls();
  }

  void _toggleFill() {
    // 触控循环三档：完整 → 等比铺满 → 拉伸铺满（全局档）。
    final mode = PlayerDisplayPreferences.cycleMode();
    setState(() => _fillScreen = mode != PlayerDisplayMode.fit);
    _showControls();
  }

  Future<void> _showSleepTimer() async {
    _panel = true;
    await showLiveSleepTimerDialog(context);
    _panel = false;
    if (mounted) {
      setState(() {});
      _showControls();
    }
  }

  /// 倍速选择（真变速）：档位与点播同一份倍率表，选中即调宿主
  /// setRate。直播流没有可回看的缓冲时变速会逐渐漂移回直播点，
  /// 这是直播的固有边界，按钮本身不再是假的。
  Future<void> _showSpeedPicker() async {
    _panel = true;
    final picked = await showModalBottomSheet<double>(
      context: context,
      backgroundColor: const Color(0xFF1B1B1F),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '倍速',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            for (final rate in PlayerPreferences.playbackRates)
              ListTile(
                key: ValueKey('live-rate-$rate'),
                title: Text(
                  '${rate == rate.roundToDouble() ? rate.toInt() : rate}x',
                  style: const TextStyle(color: Colors.white),
                ),
                trailing: rate == _rate
                    ? const Icon(Icons.check, color: Colors.white)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(rate),
              ),
          ],
        ),
      ),
    );
    _panel = false;
    if (picked == null || !mounted) return;
    setState(() => _rate = picked);
    await _player?.setRate(picked);
    _showControls();
  }

  /// 火蚁TV _selectRoute：多线路弹线路选择表，单线路 toast。
  /// 修仙版现有源都只给一条线路，平时走 toast；切线通路与线路表按
  /// 火蚁TV 形态接好，有多条数据的源进来即能用。
  Future<void> _selectRoute() async {
    final channel = _channel;
    if (channel.urls.length < 2) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前频道只有一条线路'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    _panel = true;
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      backgroundColor: moyiSheetFillNow,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var index = 0; index < channel.urls.length; index++)
              ListTile(
                dense: true,
                leading: Icon(Icons.route_rounded, color: moyiMutedOnDark),
                title: Text(
                  '线路 ${index + 1}',
                  style: const TextStyle(color: Colors.white),
                ),
                onTap: () => Navigator.pop(context, index),
              ),
          ],
        ),
      ),
    );
    _panel = false;
    if (!mounted) return;
    setState(() {});
    _showControls();
    if (picked != null && picked != _route) {
      _route = picked;
      _rememberPlayback(_channel, picked);
      unawaited(_loadChannel(_index, keepRoute: true));
    }
  }

  Future<void> _openChannelSheet() async {
    _panel = true;
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      backgroundColor: moyiSheetFillNow,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${_source.name} · ${_channels.length} 个频道',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _channels.length,
                itemBuilder: (context, index) {
                  final channel = _channels[index];
                  final selected = index == _index;
                  return ListTile(
                    dense: true,
                    selected: selected,
                    selectedTileColor: moyiDarkCardFill,
                    selectedColor: Colors.white,
                    title: Text(
                      channel.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: selected ? Colors.white : moyiBodyOnDark,
                      ),
                    ),
                    onTap: () => Navigator.pop(context, index),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
    _panel = false;
    if (!mounted) return;
    setState(() {});
    _showControls();
    if (picked != null) _switchChannel(picked);
  }

  void _exit() {
    // 不能用 Navigator.maybePop：本页 PopScope(canPop: false) 会让
    // maybePop 走 onPopInvokedWithResult(false) 而不真正退栈，
    // onPopInvoked 又调回 _liveBack/_exit，形成死循环退不出去。
    // 直接 pop 绕过 canPop 拦截（与 listen_mode_page 的 _exitWithResult
    // 同款做法）；pop 成功后 onPopInvokedWithResult(true) 会再调一次，
    // 被 didPop 守卫挡住，不会重复退栈。
    Navigator.pop(context);
  }

  void _liveBack() {
    if (_immersed) {
      unawaited(PlayerSystemUi.show());
      setState(() => _immersed = false);
      return;
    }
    _exit();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _speedTracker.dispose();
    _sleepTimer.removeListener(_sleepChanged);
    if (_sleepTimer.pausePlayback == _pauseForSleepHandler) {
      _sleepTimer.pausePlayback = null;
    }
    unawaited(_exitFullscreenSystemUi());
    unawaited(ScreenAwake.set(_screenAwakeOwner, false));
    _teardownPlayer();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final channel = _channel;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _liveBack();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              onTap: _toggleControls,
              // 火蚁TV 式上下滑切频道：上滑下一个、下滑上一个。
              onVerticalDragEnd: (details) {
                final velocity = details.primaryVelocity ?? 0;
                if (velocity < -200) {
                  _nextChannel();
                } else if (velocity > 200) {
                  _prevChannel();
                }
              },
              behavior: HitTestBehavior.opaque,
              child: _videoArea(),
            ),
            if (_error != null)
              Positioned.fill(
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: .82),
                  child: Theme(
                    data: ThemeData.dark(),
                    // DRM 明示卡不给「重新连接」（重连也解不了密），
                    // 只留「换个频道」这个有效入口。
                    child: LiveStatusPanel(
                      title: _errorIsDrm ? '该频道带 DRM 加密' : '直播暂时中断',
                      message: _error!,
                      icon: _errorIsDrm
                          ? Icons.lock_rounded
                          : Icons.wifi_off_rounded,
                      action: _errorIsDrm ? null : '重新连接',
                      onRetry: _errorIsDrm
                          ? null
                          : () => unawaited(
                              _loadChannel(_index, keepRoute: true),
                            ),
                      secondaryAction: TextButton(
                        style: TextButton.styleFrom(foregroundColor: moyiCyan),
                        onPressed: _openChannelSheet,
                        child: const Text('换个频道'),
                      ),
                    ),
                  ),
                ),
              )
            else if (_controlsVisible) ...[
              _topBar(channel),
              Positioned(left: 0, right: 0, bottom: 0, child: _bottomBar()),
              if (widget.shuajuLive) _shuajuLiveHint(channel),
            ] else if (widget.shuajuLive)
              _shuajuLiveHint(channel),
          ],
        ),
      ),
    );
  }

  /// 刷剧直播底部信息：频道名 + 当前/总数 + 上下滑提示，
  /// 控件显隐都在（照点播刷剧底部片名副行口径）。
  Widget _shuajuLiveHint(LiveChannel channel) {
    return Positioned(
      left: 16,
      right: 16,
      bottom: _controlsVisible ? 96 : 28,
      child: IgnorePointer(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              channel.title,
              key: const ValueKey('live-shuaju-title'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w600,
                shadows: [Shadow(color: Colors.black87, blurRadius: 6)],
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${_index + 1}/${_channels.length} · 上滑下一频道 · 下滑上一频道',
              key: const ValueKey('live-shuaju-hint'),
              style: const TextStyle(
                color: Color(0xCCFFFFFF),
                fontSize: 12,
                shadows: [Shadow(color: Colors.black87, blurRadius: 6)],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar(LiveChannel channel) {
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.black54, Colors.transparent],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 24),
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
              onPressed: _exit,
              tooltip: '退出全屏',
            ),
            Expanded(
              child: Text(
                '${channel.title} · ${_source.name}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 16),
              ),
            ),
            // 网速：火蚁TV 顶栏的 networkSpeedLabel 位。采样来自 LiveRelay
            // 中继字节（见 live_speed_tracker.dart）；采不到时不显示。
            ValueListenableBuilder<String?>(
              valueListenable: _speedTracker.speedText,
              builder: (context, value, _) {
                if (value == null) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    value,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                );
              },
            ),
            IconButton(
              icon: const Icon(
                Icons.screen_rotation_alt_rounded,
                color: Colors.white,
              ),
              onPressed: _toggleRotate,
              tooltip: '旋转与全屏',
            ),
            IconButton(
              key: const ValueKey('live-player-fullscreen-exit'),
              icon: const Icon(
                Icons.fullscreen_exit_rounded,
                color: Colors.white,
              ),
              onPressed: _exit,
              tooltip: '退出全屏',
            ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black54, Colors.transparent],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(8, 24, 8, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                icon: const Icon(
                  Icons.skip_previous_rounded,
                  color: Colors.white,
                ),
                onPressed: _channels.length > 1 ? _prevChannel : null,
                tooltip: '上一集',
              ),
              const SizedBox(width: 16),
              IconButton(
                icon: Icon(
                  _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: 32,
                ),
                onPressed: _togglePlay,
                tooltip: _playing ? '暂停播放' : '开始播放',
              ),
              const SizedBox(width: 16),
              IconButton(
                icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
                onPressed: _channels.length > 1 ? _nextChannel : null,
                tooltip: '下一集',
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                icon: const Icon(Icons.bedtime_outlined, color: Colors.white),
                onPressed: _showSleepTimer,
                tooltip: _sleepTimer.active
                    ? '睡眠定时 · ${_sleepTimer.label}'
                    : '睡眠定时',
              ),
              TextButton(
                key: const ValueKey('live-rate-button'),
                onPressed: () => unawaited(_showSpeedPicker()),
                child: Text(
                  '${_rate == _rate.roundToDouble() ? _rate.toInt() : _rate}x',
                  style: const TextStyle(color: Colors.white),
                ),
              ),
              TextButton(
                onPressed: _selectRoute,
                child: Text(
                  _channel.urls.length > 1
                      ? '线路 ${_channel.urls.length}'
                      : '线路',
                  style: const TextStyle(color: Colors.white),
                ),
              ),
              IconButton(
                key: const ValueKey('live-player-mute'),
                icon: Icon(
                  _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                  color: Colors.white,
                ),
                onPressed: _toggleMuted,
                tooltip: _muted ? '取消静音' : '静音',
              ),
              IconButton(
                key: const ValueKey('live-player-fill'),
                icon: Icon(
                  _fillScreen
                      ? Icons.fit_screen_rounded
                      : Icons.aspect_ratio_rounded,
                  color: Colors.white,
                ),
                onPressed: _toggleFill,
                tooltip: _fillScreen ? '完整显示' : '铺满画面',
              ),
              IconButton(
                icon: const Icon(Icons.grid_view_rounded, color: Colors.white),
                onPressed: _openChannelSheet,
                tooltip: '选集',
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _videoArea() {
    final player = _player;
    final texture = player?.textureId;
    final waiting =
        _initVideo ||
        texture == null ||
        player == null ||
        !player.firstFrameRendered ||
        player.videoWidth <= 0 ||
        player.videoHeight <= 0;
    return Container(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 画面层与内嵌页共用：完整显示保比例留黑边，铺满档
          // 等比放大裁剪，永不拉伸压扁。
          if (texture != null)
            LiveVideoSurface(
              player: player!,
              textureKey: const ValueKey('live-player-texture'),
              fill: _fillScreen,
            ),
          if (_error == null && (waiting || player.buffering))
            const Center(
              child: SizedBox(
                width: 38,
                height: 38,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
            ),
        ],
      ),
    );
  }
}
