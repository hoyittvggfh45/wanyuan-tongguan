import 'dart:async';

import 'package:flutter/material.dart';

import '../widgets/series_detail/moyi_detail_theme.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../models/media_item.dart';
import '../services/episode_source_cache.dart';
import '../services/player_display_preferences.dart';
import '../watch_together/watch_room_session.dart';

/// 「一起看」房间页。
///
/// 协议层在 [WatchRoomSession]（MQTT over WebSocket，主题即房间），
/// 这一页只负责三件事：起播、把房主的位置广播出去、按房主的指令
/// 校正客人的播放器。客人侧进度条只读——和原版一样，拖动权只在
/// 房主手上。
class WatchRoomPage extends StatefulWidget {
  const WatchRoomPage({
    super.key,
    required this.roomId,
    required this.nickname,
    required this.isHost,
    required this.title,
    required this.eps,
    required this.startIndex,
    required this.resolver,
    this.password = '',
    this.session,
  });

  final String roomId;
  final String nickname;
  final bool isHost;
  final String title;
  final List<Chapter> eps;
  final int startIndex;
  final String password;

  /// 房主侧取流（客人不取流，直接播房主给的地址）。
  final Future<EpisodeSource> Function(Chapter episode) resolver;

  /// 测试注入用；正常入口不传，页面自己建会话。
  final WatchRoomSession? session;

  @override
  State<WatchRoomPage> createState() => _WatchRoomPageState();
}

class _WatchRoomPageState extends State<WatchRoomPage> {
  late final WatchRoomSession _session;
  VideoPlayerController? _controller;
  Timer? _syncTimer;
  Timer? _danmakuTimer;
  final TextEditingController _chatInput = TextEditingController();
  final ScrollController _chatScroll = ScrollController();
  final List<RoomChat> _chats = <RoomChat>[];
  final List<_Danmaku> _danmaku = <_Danmaku>[];
  List<WatchRoomMember> _members = const <WatchRoomMember>[];
  bool _connecting = true;
  bool _connected = false;
  bool _loadingVideo = false;
  String? _error;

  /// 开播代际：切集/重试时旧的那次取流回来不能覆盖新状态。
  int _loadGeneration = 0;
  int _currentIndex = 0;
  String _currentTitle = '';
  String _playingUrl = '';

  /// 当前这个播放地址是几点拿到的：CDN token 放久了就废，房主侧据此
  /// 决定要不要重新取流再推。
  DateTime _playingUrlAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 房主已经离开房间：客人这边不再跟播，自己接着播（房主走了
  /// 不代表这场就散了——这是用户明确定下的口径）。
  bool _hostLeft = false;

  /// 能不能自己控播放：房主本来就能控；客人要等房主走了才接管。
  bool get _canControl => widget.isHost || _hostLeft;
  bool _showChat = true;

  // ---- 播放器下面那排功能按钮的状态 ----
  bool _muted = false;
  bool _showDanmaku = true;

  /// 客人：是否跟着房主的进度走（关掉就自己播，聊天照旧）。
  bool _followHost = true;

  /// 自动连播下一集（房主开着才有意义；房主走了客人自己也能用）。
  bool _autoNext = false;
  bool _endHandled = false;

  // ---- 客人侧取流的兜底 ----
  /// 房主给的地址 + 请求头（重起播必须一起带上，少了 referer/UA
  /// 盗链 CDN 直接 403——之前就是这么把客人卡在「看不了」上的）。
  String _guestUrl = '';
  Map<String, String> _guestHeaders = const <String, String>{};
  int _guestFailCount = 0;
  Timer? _guestRetryTimer;
  DateTime _lastUrlFailAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 房主侧重新取流的节流时间。
  DateTime _lastHostRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 客人收到的最后一帧房主进度（状态条用）。
  int _hostPositionMs = 0;
  bool _hostPlaying = false;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.startIndex;
    _currentTitle = widget.title;
    _session =
        widget.session ??
        WatchRoomSession(
          roomId: widget.roomId,
          nickname: widget.nickname,
          isHost: widget.isHost,
          password: widget.password,
        );
    _session.onConnectionChanged = (connected) {
      if (!mounted) return;
      setState(() => _connected = connected);
      if (!connected) return;
      // 首连失败后靠会话自己重连上来的：_boot 已经 return 了，没人
      // 再触发开播/要状态，房主会卡在黑屏、客人永远等不到地址。
      // 重连成功在这里补上这一步。
      if (widget.isHost) {
        if (_controller == null && !_loadingVideo) {
          setState(() => _error = null);
          unawaited(_loadEpisode(_currentIndex, announce: true));
          _startHostSync();
        }
      } else if (_controller == null) {
        _session.requestState();
      }
    };
    _session.onMembersChanged = (members) {
      if (!mounted) return;
      setState(() => _members = members);
    };
    _session.onChat = _onChat;
    _session.onState = _onGuestState;
    _session.onPlay = _onGuestPlay;
    _session.onSeek = _onGuestSeek;
    _session.onPause = _onGuestPause;
    _session.onResume = _onGuestResume;
    _session.onSync = _onGuestSync;
    _session.onNeedState = () {
      if (!mounted || !widget.isHost) return;
      // 新人进房：状态帧会话自己会补；地址放久了（>20s，CDN token 一般
      // 撑不了多久）顺手重取一次，省得新进来的客人拿到死链。
      if (DateTime.now().difference(_playingUrlAt).inSeconds >= 20) {
        unawaited(_refreshHostSource());
      }
    };
    _session.onUrlFail = () {
      if (!mounted || !widget.isHost) return;
      unawaited(_refreshHostSource());
    };
    _session.onHostLeft = (member) {
      if (!mounted || widget.isHost || _hostLeft) return;
      setState(() {
        _hostLeft = true;
        _chats.add(
          RoomChat(
            name: '系统',
            text: '房主 ${member.name} 离开了，你这边继续播，可以自己暂停和拖进度',
            system: true,
          ),
        );
      });
      _scrollChatToEnd();
    };
    unawaited(_boot());
  }

  Future<void> _boot() async {
    final ok = await _session.connect();
    if (!mounted) return;
    setState(() {
      _connecting = false;
      _connected = ok;
      if (!ok) _error = '连不上房间服务器，检查一下网络再重试';
    });
    if (!ok) return;
    if (widget.isHost) {
      // connect() 内部已回调 onConnectionChanged(true)，那边可能已经
      // 触发开播；这里别再重复开一次。
      if (_controller == null && !_loadingVideo) {
        await _loadEpisode(_currentIndex, announce: true);
      }
      _startHostSync();
    } else {
      _session.requestState();
    }
  }

  void _startHostSync() {
    _syncTimer?.cancel();
    var ticks = 0;
    _syncTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      final controller = _controller;
      if (controller == null || !controller.value.isInitialized) return;
      _session.sendSync(
        positionMs: controller.value.position.inMilliseconds,
        playing: controller.value.isPlaying,
      );
      // 每 15 秒把 retain 的状态帧再刷一遍：中途进房的人（包括别的
      // 客户端写的客人端）靠这一帧拿地址 + 请求头。
      if (++ticks % 5 == 0) _session.resendState();
    });
  }

  /// 房主重新取一次当前集的流，把新地址推给房间。
  ///
  /// 触发：客人报「播不了 / 要新地址」、客人进房时地址已经放旧了、
  /// 房主自己的播放器报错（这种才连自己一起重启）。
  /// [restartSelf] 为 false 时，房主自己的画面不动——地址换一份新的给
  /// 客人就够，不能因为有人进房就把房主正在看的片子重启一遍。
  Future<void> _refreshHostSource({bool restartSelf = false}) async {
    if (!widget.isHost) return;
    final now = DateTime.now();
    if (now.difference(_lastHostRefreshAt).inMilliseconds < 4000) return;
    _lastHostRefreshAt = now;
    if (widget.eps.isEmpty) return;
    final index = _currentIndex.clamp(0, widget.eps.length - 1);
    final episode = widget.eps[index];
    final positionMs = _controller?.value.position.inMilliseconds ?? 0;
    final playing = _controller?.value.isPlaying ?? true;
    try {
      final source = await widget.resolver(episode);
      if (!mounted || index != _currentIndex) return;
      if (restartSelf) {
        final ok = await _startPlayer(
          source,
          index,
          episode.title,
          positionMs,
          autoplay: playing,
        );
        if (!mounted) return;
        if (!ok) {
          setState(() {
            _loadingVideo = false;
            _error = '这一集开播失败，地址可能已失效，点重新开播再试';
          });
          return;
        }
      }
      _playingUrl = source.url;
      _playingUrlAt = DateTime.now();
      _session.sendPlay(
        url: source.url,
        title: episode.title,
        positionMs: positionMs,
        headers: source.headers,
        episodeIndex: index,
      );
    } catch (_) {
      // 取不到就静默留着上一帧，等下一轮客人再要。
    }
  }

  Future<void> _loadEpisode(
    int index, {
    bool announce = false,
    bool isRetry = false,
  }) async {
    if (index < 0 || index >= widget.eps.length) {
      if (mounted) {
        setState(() => _error = '这一集不在目录里，换一集试试');
      }
      return;
    }
    final generation = ++_loadGeneration;
    final episode = widget.eps[index];
    setState(() {
      _loadingVideo = true;
      _error = null;
      _currentIndex = index;
      _currentTitle = episode.title;
    });
    _endHandled = false;
    try {
      final source = await widget.resolver(episode);
      if (!mounted || generation != _loadGeneration) return;
      final ok = await _startPlayer(source, index, episode.title, 0);
      if (!mounted || generation != _loadGeneration) return;
      if (!ok) {
        // 起播失败（地址被 CDN 拒/初始化超时）：以前这里静默 return，
        // 房主黑屏卡在「等待房主开播…」还没有任何按钮。先自动重取
        // 一次新地址再试，还不行就诚实报错 + 给重新开播按钮。
        if (!isRetry) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (!mounted || generation != _loadGeneration) return;
          await _loadEpisode(index, announce: announce, isRetry: true);
          return;
        }
        setState(() {
          _loadingVideo = false;
          _error = '这一集开播失败，地址可能已失效，点重新开播再试';
        });
        return;
      }
      _playingUrl = source.url;
      _playingUrlAt = DateTime.now();
      if (announce) {
        _session.sendPlay(
          url: source.url,
          title: episode.title,
          positionMs: 0,
          headers: source.headers,
          episodeIndex: index,
        );
      }
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loadingVideo = false;
        _error = '这一集取不到播放地址：$error';
      });
    }
  }

  /// 房主重新开播：没连上房间先重连，连上了直接重取当前集开播。
  Future<void> _retryHostStart() async {
    if (_loadingVideo) return;
    if (!_connected) {
      setState(() {
        _connecting = true;
        _error = null;
      });
      final ok = await _session.connect();
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _connected = ok;
        if (!ok) _error = '连不上房间服务器，检查一下网络再重试';
      });
      if (!ok) return;
    }
    await _loadEpisode(_currentIndex, announce: widget.isHost);
    if (widget.isHost) _startHostSync();
  }

  /// 起播一集。返回是否真的初始化成功——客人侧要拿这个结果决定
  /// 要不要找房主要新地址，不能再像以前那样失败了也当起好了。
  Future<bool> _startPlayer(
    EpisodeSource source,
    int index,
    String title,
    int positionMs, {
    bool autoplay = true,
  }) async {
    final old = _controller;
    _controller = null;
    try {
      // dispose 也可能挂住（旧核卡死）：超时就放着不管，不能堵开播。
      await old?.dispose().timeout(const Duration(seconds: 3));
    } catch (_) {
      // 旧核已经烂掉了，dispose 报错不影响新的。
    }
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(source.url),
      httpHeaders: source.headers,
    );
    try {
      // 初始化挂住不能无限等：超时按起播失败走，界面才有报错和重试。
      await controller.initialize().timeout(const Duration(seconds: 25));
    } catch (_) {
      try {
        await controller.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
      if (!mounted) return false;
      setState(() {
        _loadingVideo = false;
      });
      return false;
    }
    if (!mounted) {
      try {
        await controller.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
      return false;
    }
    _controller = controller;
    controller.addListener(_onPlayerTick);
    if (positionMs > 0) {
      try {
        await controller.seekTo(Duration(milliseconds: positionMs));
      } catch (_) {}
    }
    if (autoplay) {
      try {
        await controller.play();
      } catch (_) {}
    }
    final volume = _muted ? 0.0 : 1.0;
    try {
      await controller.setVolume(volume);
    } catch (_) {}
    setState(() {
      _loadingVideo = false;
      _error = null;
      _currentIndex = index;
      _currentTitle = title;
    });
    return true;
  }

  /// 播放器状态变化：自动连播 + 播到一半报错（地址过期）时自动救一次。
  void _onPlayerTick() {
    final controller = _controller;
    if (controller == null || !mounted) return;
    final value = controller.value;
    if (!value.isInitialized) return;

    if (value.hasError) {
      final now = DateTime.now();
      if (now.difference(_lastUrlFailAt).inSeconds <= 6) return;
      _lastUrlFailAt = now;
      if (widget.isHost) {
        unawaited(_refreshHostSource(restartSelf: true));
      } else {
        _session.sendUrlFail();
        _session.requestState();
        unawaited(
          _startGuestSource(
            _guestUrl,
            _guestHeaders,
            _currentIndex,
            _currentTitle,
            value.position.inMilliseconds,
            true,
          ),
        );
      }
      return;
    }

    if (!_autoNext) return;
    final duration = value.duration.inMilliseconds;
    if (duration <= 0) return;
    final position = value.position.inMilliseconds;
    if (position < 500) {
      _endHandled = false;
      return;
    }
    if (position < duration - 800) return;
    if (_endHandled) return;
    _endHandled = true;
    if (!_canControl) return;
    if (_currentIndex + 1 < widget.eps.length) {
      _hostSwitchEpisode(_currentIndex + 1);
    }
  }

  // ---------------- 客人侧：跟着房主走 ----------------

  void _onChat(RoomChat chat) {
    if (!mounted) return;
    setState(() {
      _chats.add(chat);
      if (_chats.length > 200) _chats.removeAt(0);
      if (!chat.system) _pushDanmaku('${chat.name}: ${chat.text}');
    });
    _scrollChatToEnd();
  }

  void _onGuestState(RoomPlayState state) {
    if (!mounted || widget.isHost) return;
    if (state.password.isNotEmpty && state.password != widget.password) {
      setState(() => _error = '房间密码不对，进不去这个房间');
      return;
    }
    if (state.headers.isNotEmpty && state.url.isNotEmpty) {
      _guestHeaders = state.headers;
    }
    if (state.url.isEmpty) return;
    if (!_followHost) return;
    final ready = _controller?.value.isInitialized ?? false;
    if (state.url == _playingUrl && ready) {
      // 同一集：只补状态，不重起播（重起播会闪一下黑屏）。
      if (!state.playing && (_controller?.value.isPlaying ?? false)) {
        unawaited(_controller!.pause());
      }
      return;
    }
    _guestUrl = state.url;
    unawaited(
      _startGuestSource(
        state.url,
        state.headers.isEmpty ? _guestHeaders : state.headers,
        state.episodeIndex ?? _currentIndex,
        state.title,
        state.positionMs,
        state.playing,
      ),
    );
  }

  /// 客人起播房主给的地址。
  ///
  /// 失败不再是一锤子买卖：告诉房主要新地址（房主会重新取流推送），
  /// 自己也排队重试几次，直到画面出来或者次数用完。
  Future<void> _startGuestSource(
    String url,
    Map<String, String> headers,
    int index,
    String title,
    int positionMs,
    bool playing,
  ) async {
    if (!mounted) return;
    _guestRetryTimer?.cancel();
    _guestRetryTimer = null;
    _guestUrl = url;
    if (headers.isNotEmpty) _guestHeaders = headers;
    final effective = headers.isNotEmpty ? headers : _guestHeaders;
    setState(() => _loadingVideo = true);
    final ok = await _startPlayer(
      EpisodeSource(url, '', const [], null, const [], effective),
      index,
      title.isEmpty ? _currentTitle : title,
      positionMs,
      autoplay: playing,
    );
    if (!mounted) return;
    if (ok) {
      _guestFailCount = 0;
      setState(() {
        _error = null;
        _loadingVideo = false;
      });
      return;
    }
    _guestFailCount++;
    _session.sendUrlFail();
    _session.requestState();
    setState(() {
      _loadingVideo = false;
      _error = '画面还没取到，正在向房主要新地址…（第 $_guestFailCount 次）';
    });
    // 房主给的地址可能是绑了房主 IP / token 的（盗链 CDN 常见），
    // 连着两次不行就用客人自己的线路再取一次同名的这一集。
    if (_guestFailCount >= 2) {
      final selfSource = await _resolveSameEpisode(index, title);
      if (!mounted) return;
      if (selfSource != null) {
        final picked = await _startPlayer(
          selfSource,
          index,
          title.isEmpty ? _currentTitle : title,
          positionMs,
          autoplay: playing,
        );
        if (!mounted) return;
        if (picked) {
          _guestFailCount = 0;
          setState(() {
            _loadingVideo = false;
            _error = null;
          });
          return;
        }
      }
    }
    if (_guestFailCount >= 6) {
      setState(() {
        _error = '这条线路的地址取不到，让房主换一集试试';
      });
      return;
    }
    final seconds = (2 * _guestFailCount).clamp(2, 10);
    _guestRetryTimer = Timer(Duration(seconds: seconds), () {
      if (!mounted || widget.isHost) return;
      unawaited(
        _startGuestSource(url, effective, index, title, positionMs, playing),
      );
    });
  }

  /// 客人用自己这边的线路取「同一集」的流：房主给的地址失效、又绑了
  /// 房主 IP 的时候，这是唯一能出画面的路。按标题对集，对不上就不用
  /// （宁可等房主换地址，也不能放错集）。
  Future<EpisodeSource?> _resolveSameEpisode(int index, String title) async {
    if (widget.eps.isEmpty) return null;
    Chapter? match;
    final want = title.trim();
    if (want.isNotEmpty) {
      for (final episode in widget.eps) {
        if (episode.title.trim() == want) {
          match = episode;
          break;
        }
      }
    }
    if (match == null) return null;
    try {
      return await widget.resolver(match);
    } catch (_) {
      return null;
    }
  }

  void _onGuestPlay(RoomPlayCommand command) {
    if (!mounted || widget.isHost) return;
    if (command.url.isEmpty) return;
    if (command.headers.isNotEmpty) _guestHeaders = command.headers;
    if (!_followHost) return;
    _playingUrl = command.url;
    _guestUrl = command.url;
    unawaited(
      _startGuestSource(
        command.url,
        command.headers,
        command.episodeIndex ?? _currentIndex,
        command.title,
        command.positionMs,
        true,
      ),
    );
  }

  void _onGuestSeek(int positionMs) {
    if (widget.isHost || !_followHost) return;
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    unawaited(controller.seekTo(Duration(milliseconds: positionMs)));
  }

  void _onGuestPause(int positionMs) {
    if (widget.isHost || !_followHost) return;
    final controller = _controller;
    if (controller == null) return;
    unawaited(controller.pause());
    if (positionMs > 0) {
      unawaited(controller.seekTo(Duration(milliseconds: positionMs)));
    }
  }

  void _onGuestResume(int positionMs) {
    if (widget.isHost || !_followHost) return;
    final controller = _controller;
    if (controller == null) return;
    if (positionMs > 0) {
      unawaited(controller.seekTo(Duration(milliseconds: positionMs)));
    }
    unawaited(controller.play());
  }

  /// 位置差超过 1500ms 才校正；状态不一致才跟着切（协议原口径）。
  void _onGuestSync(RoomSync sync) {
    if (!mounted || widget.isHost) return;
    setState(() {
      _hostPositionMs = sync.positionMs;
      _hostPlaying = sync.playing;
    });
    if (!_followHost) return;
    if (sync.url.isNotEmpty && sync.url != _playingUrl) {
      _playingUrl = sync.url;
      _guestUrl = sync.url;
      // 这里的 headers 必须用房主之前给的（sync 报文里没有头），
      // 传空表会被盗链 CDN 403 掉——这是「别人进来看不见」的老病根。
      unawaited(
        _startGuestSource(
          sync.url,
          _guestHeaders,
          sync.episodeIndex ?? _currentIndex,
          _currentTitle,
          sync.positionMs,
          sync.playing,
        ),
      );
      return;
    }
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      // 之前起播失败过、地址又没变：sync 到一次就再试一次。
      if (sync.url.isNotEmpty &&
          _guestFailCount > 0 &&
          _guestRetryTimer == null) {
        unawaited(
          _startGuestSource(
            sync.url,
            _guestHeaders,
            sync.episodeIndex ?? _currentIndex,
            _currentTitle,
            sync.positionMs,
            sync.playing,
          ),
        );
      }
      return;
    }
    if (controller.value.hasError) return;
    final current = controller.value.position.inMilliseconds;
    if ((current - sync.positionMs).abs() > 1500) {
      unawaited(controller.seekTo(Duration(milliseconds: sync.positionMs)));
    }
    if (sync.playing && !controller.value.isPlaying) {
      unawaited(controller.play());
    } else if (!sync.playing && controller.value.isPlaying) {
      unawaited(controller.pause());
    }
  }

  // ---------------- 房主侧：控制即广播 ----------------

  void _hostTogglePlay() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final position = controller.value.position.inMilliseconds;
    if (controller.value.isPlaying) {
      unawaited(controller.pause());
      if (widget.isHost) _session.sendPause(position);
    } else {
      unawaited(controller.play());
      if (widget.isHost) _session.sendResume(position);
    }
    setState(() {});
  }

  void _hostSeekTo(Duration position) {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    unawaited(controller.seekTo(position));
    if (widget.isHost) _session.sendSeek(position.inMilliseconds);
    setState(() {});
  }

  void _hostSwitchEpisode(int index) {
    if (!_canControl) return;
    // 房主在的时候切集要广播给全房；房主走了客人自己切，不广播。
    unawaited(_loadEpisode(index, announce: widget.isHost));
  }

  // ---------------- 弹幕 ----------------

  void _pushDanmaku(String text) {
    _danmaku.add(_Danmaku(text: text, row: _danmaku.length % 4));
    if (_danmaku.length > 16) _danmaku.removeAt(0);
    _danmakuTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        _danmaku.removeWhere(
          (d) => DateTime.now().difference(d.at).inSeconds > 8,
        );
        if (_danmaku.isEmpty) {
          _danmakuTimer?.cancel();
          _danmakuTimer = null;
        }
      });
    });
  }

  void _scrollChatToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScroll.hasClients) return;
      _chatScroll.jumpTo(_chatScroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    _danmakuTimer?.cancel();
    _guestRetryTimer?.cancel();
    unawaited(_session.leave());
    _controller?.dispose();
    _chatInput.dispose();
    _chatScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: moyiSheetFillNow,
      appBar: AppBar(
        backgroundColor: moyiSheetFillNow,
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '一起看 · 房间 ${widget.roomId}',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            Text(
              _currentTitle.isEmpty ? widget.title : _currentTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, color: Color(0xFFB4A5CE)),
            ),
          ],
        ),
        actions: <Widget>[
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Chip(
              visualDensity: VisualDensity.compact,
              backgroundColor: moyiDarkCardFill,
              side: const BorderSide(color: Color(0x55B14BFF)),
              label: Text(
                widget.isHost ? '房主' : (_hostLeft ? '自己播' : '跟播'),
                style: const TextStyle(fontSize: 11, color: Color(0xFFD9CDEF)),
              ),
            ),
          ),
          IconButton(
            tooltip: '聊天',
            onPressed: () => setState(() => _showChat = !_showChat),
            icon: const Icon(Icons.forum_outlined),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          if (_connecting)
            const LinearProgressIndicator(minHeight: 2)
          else if (!_connected)
            Container(
              width: double.infinity,
              color: const Color(0xFF3A1030),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: const Text(
                '房间连接断开，正在重连…',
                style: TextStyle(fontSize: 12, color: Color(0xFFFFB4D5)),
              ),
            ),
          _playerArea(),
          _statusStrip(),
          _actionBar(),
          if (_members.isNotEmpty) _memberStrip(),
          if (_showChat) Expanded(child: _chatArea()),
        ],
      ),
    );
  }

  /// 画面铺满（默认，少黑边、画面大）/ 完整画面（不裁切）两档。
  bool _fillScreen = true;

  /// 播放器下面那一条状态：连没连上、跟不跟房主、房主播到哪儿。
  Widget _statusStrip() {
    final ready = _controller?.value.isInitialized ?? false;
    String text;
    Color color = const Color(0xFF9C8DBB);
    if (_connecting) {
      text = '正在连接房间…';
    } else if (!_connected) {
      text = '连接断开，正在重连…';
      color = const Color(0xFFFFB4D5);
    } else if (widget.isHost) {
      text = '你是房主 · 进度每 3 秒同步给房间';
    } else if (_hostLeft) {
      text = '房主已离开，你可以自己控进度';
    } else if (!_followHost) {
      text = '已关闭跟随 · 自己播，点「跟随房主」重新同步';
    } else if (!ready) {
      text = '已连接 · 等房主把画面推过来…';
    } else {
      final pos = _fmt(Duration(milliseconds: _hostPositionMs));
      text = '已连接 · 跟随房主 · 房主进度 $pos ${_hostPlaying ? '播放中' : '已暂停'}';
    }
    return Container(
      width: double.infinity,
      color: const Color(0xFF0E0819),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: Row(
        children: <Widget>[
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: _connected
                  ? const Color(0xFF3BE38B)
                  : const Color(0xFFFF7AA8),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: color),
            ),
          ),
        ],
      ),
    );
  }

  /// 播放器下面那排功能按钮：声音 / 全屏 / 比例 / 自动 / 退出房间，
  /// 客人多一个「跟随房主」，全房都有「弹幕」。
  Widget _actionBar() {
    final ready = _controller?.value.isInitialized ?? false;
    return Container(
      color: const Color(0xFF0E0819),
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 2),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            _RoomActionButton(
              key: const ValueKey('watch-room-sound'),
              icon: _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
              label: '声音',
              active: !_muted,
              onTap: _toggleMute,
            ),
            _RoomActionButton(
              key: const ValueKey('watch-room-fullscreen'),
              icon: Icons.fullscreen_rounded,
              label: '全屏',
              enabled: ready,
              onTap: _openFullscreen,
            ),
            _RoomActionButton(
              key: const ValueKey('watch-room-fit'),
              icon: Icons.aspect_ratio_rounded,
              label: '比例',
              active: _fillScreen,
              onTap: () {
                final mode = PlayerDisplayPreferences.cycleMode();
                setState(() => _fillScreen = mode != PlayerDisplayMode.fit);
              },
            ),
            _RoomActionButton(
              key: const ValueKey('watch-room-auto'),
              icon: Icons.playlist_play_rounded,
              label: '自动',
              active: _autoNext,
              onTap: () {
                setState(() => _autoNext = !_autoNext);
                _endHandled = false;
              },
            ),
            _RoomActionButton(
              key: const ValueKey('watch-room-exit'),
              icon: Icons.logout_rounded,
              label: '退出房间',
              onTap: _exitRoom,
            ),
            if (!widget.isHost)
              _RoomActionButton(
                key: const ValueKey('watch-room-follow'),
                icon: _followHost
                    ? Icons.waving_hand_rounded
                    : Icons.pan_tool_alt_outlined,
                label: '跟随房主',
                active: _followHost,
                onTap: _toggleFollowHost,
              )
            else
              _RoomActionButton(
                key: const ValueKey('watch-room-episodes'),
                icon: Icons.video_library_outlined,
                label: '选集',
                onTap: _showEpisodeSheet,
              ),
            _RoomActionButton(
              key: const ValueKey('watch-room-danmaku'),
              icon: Icons.subtitles_rounded,
              label: '弹幕',
              active: _showDanmaku,
              onTap: () => setState(() => _showDanmaku = !_showDanmaku),
            ),
          ],
        ),
      ),
    );
  }

  /// 手动再要一次：先把失败计数归零，然后重新起播 + 喊房主刷新地址。
  void _retryGuestSource() {
    if (widget.isHost) return;
    _guestFailCount = 0;
    if (!_connected) {
      // 没连上房间时「重新要地址」发不出去，先重连；连上后
      // onConnectionChanged 会自动 requestState。
      setState(() => _error = '正在重新连接房间…');
      unawaited(_session.connect());
      return;
    }
    _session.sendUrlFail();
    _session.requestState();
    if (_guestUrl.isEmpty) {
      setState(() => _error = '还没收到房主的播放地址，稍等一下');
      return;
    }
    unawaited(
      _startGuestSource(
        _guestUrl,
        _guestHeaders,
        _currentIndex,
        _currentTitle,
        0,
        true,
      ),
    );
  }

  void _toggleMute() {
    final next = !_muted;
    setState(() => _muted = next);
    final controller = _controller;
    if (controller != null) {
      unawaited(controller.setVolume(next ? 0 : 1));
    }
  }

  void _toggleFollowHost() {
    final next = !_followHost;
    setState(() => _followHost = next);
    if (next) {
      _guestFailCount = 0;
      _session.requestState();
    }
  }

  void _exitRoom() {
    Navigator.of(context).maybePop();
  }

  Future<void> _openFullscreen() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _RoomFullscreenPage(
          controller: controller,
          title: _currentTitle.isEmpty ? widget.title : _currentTitle,
          canControl: _canControl,
          muted: _muted,
          onTogglePlay: _hostTogglePlay,
          onSeek: _hostSeekTo,
        ),
      ),
    );
    await SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (mounted) setState(() {});
  }

  Widget _playerArea() {
    final controller = _controller;
    if (controller == null) return _playerSurface(null);
    // 跟着播放器状态重建：进度条/时间/出错提示才会实时动。
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, _, _) => _playerSurface(controller),
    );
  }

  Widget _playerSurface(VideoPlayerController? controller) {
    final ready = controller != null && controller.value.isInitialized;
    final media = MediaQuery.of(context);
    final landscape = media.size.width > media.size.height;
    // 画面区自适应屏幕：竖屏吃 46% 屏高（原来死守 16:9 只占 26%，
    // 下面空一大块），横屏吃满整屏；视频按自身宽高比铺进这块区域。
    final areaHeight = landscape ? media.size.height : media.size.height * 0.46;
    final size = controller?.value.size;
    final hasSize = ready && size != null && size.width > 0 && size.height > 0;
    final ratio = hasSize ? size.width / size.height : 16 / 9;
    return Container(
      color: Colors.black,
      width: double.infinity,
      height: areaHeight,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          if (ready)
            Positioned.fill(
              // 默认 cover：铺满整块画面区，横屏片在竖屏手机上左右略裁，
              // 但换来画面大一倍；想看不裁的原画面点右上角切换。
              child:
                  PlayerDisplayPreferences.modeNotifier.value ==
                      PlayerDisplayMode.fill
                  ? SizedBox.expand(child: VideoPlayer(controller))
                  : _fillScreen && hasSize
                  ? FittedBox(
                      fit: BoxFit.cover,
                      clipBehavior: Clip.hardEdge,
                      child: SizedBox(
                        width: size.width,
                        height: size.height,
                        child: VideoPlayer(controller),
                      ),
                    )
                  : Center(
                      child: AspectRatio(
                        aspectRatio: ratio,
                        child: VideoPlayer(controller),
                      ),
                    ),
            )
          else if (_loadingVideo || _connecting)
            const Center(
              child: SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              ),
            )
          else if (_canControl)
            // 房主（或房主走了接管的客人）没起播时不能写「等待房主
            // 开播」——自己就是房主，要给明确的开播入口。
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Text(
                    '还没开播',
                    style: TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  TextButton.icon(
                    key: const ValueKey('watch-room-host-start'),
                    onPressed: () => unawaited(_retryHostStart()),
                    icon: const Icon(Icons.play_arrow, size: 16),
                    label: const Text('开播', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            )
          else
            const Center(
              child: Text(
                '等待房主开播…',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ),
          if (_error != null)
            Container(
              padding: const EdgeInsets.all(16),
              color: Colors.black54,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  if (_canControl) ...<Widget>[
                    const SizedBox(height: 8),
                    TextButton.icon(
                      key: const ValueKey('watch-room-host-retry'),
                      onPressed: () => unawaited(_retryHostStart()),
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('重新开播', style: TextStyle(fontSize: 12)),
                    ),
                  ] else ...<Widget>[
                    const SizedBox(height: 8),
                    TextButton.icon(
                      key: const ValueKey('watch-room-retry-url'),
                      onPressed: _retryGuestSource,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text(
                        '重新要地址',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          if (ready)
            Positioned(
              top: 6,
              right: 6,
              child: GestureDetector(
                key: const ValueKey('watch-room-fit-toggle'),
                onTap: () {
                  final mode = PlayerDisplayPreferences.cycleMode();
                  setState(() => _fillScreen = mode != PlayerDisplayMode.fit);
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    PlayerDisplayPreferences.modeNotifier.value.shortLabel,
                    style: const TextStyle(fontSize: 11, color: Colors.white),
                  ),
                ),
              ),
            ),
          if (_showDanmaku)
            IgnorePointer(
              child: SizedBox.expand(
                child: Stack(
                  children: <Widget>[
                    for (final item in _danmaku)
                      Positioned(
                        top: 12.0 + item.row * 26,
                        right: 8,
                        child: Text(
                          item.text,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            shadows: <Shadow>[
                              Shadow(color: Colors.black, blurRadius: 3),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (ready) _controls(controller),
        ],
      ),
    );
  }

  Widget _controls(VideoPlayerController controller) {
    final value = controller.value;
    final position = value.position;
    final duration = value.duration;
    final maxMs = duration.inMilliseconds <= 0
        ? 1.0
        : duration.inMilliseconds.toDouble();
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: <Color>[Color(0xCC000000), Colors.transparent],
          ),
        ),
        child: Row(
          children: <Widget>[
            IconButton(
              iconSize: 20,
              onPressed: _canControl ? _hostTogglePlay : null,
              icon: Icon(
                value.isPlaying ? Icons.pause : Icons.play_arrow,
                color: _canControl ? Colors.white : Colors.white38,
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 2,
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 5,
                  ),
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 10,
                  ),
                ),
                child: Slider(
                  value: position.inMilliseconds
                      .clamp(0, maxMs.toInt())
                      .toDouble(),
                  max: maxMs,
                  activeColor: const Color(0xFFB14BFF),
                  inactiveColor: Colors.white24,
                  // 客人只读：onChanged 为 null 时 Slider 不吃手势。
                  onChanged: _canControl
                      ? (v) => _hostSeekTo(Duration(milliseconds: v.round()))
                      : null,
                ),
              ),
            ),
            Text(
              '${_fmt(position)} / ${_fmt(duration)}',
              style: const TextStyle(fontSize: 11, color: Colors.white70),
            ),
            IconButton(
              iconSize: 20,
              tooltip: '选集',
              onPressed: _canControl ? _showEpisodeSheet : null,
              icon: Icon(
                Icons.list,
                color: _canControl ? Colors.white : Colors.white38,
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _fmt(Duration d) {
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Widget _memberStrip() {
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        itemCount: _members.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, index) {
          final member = _members[index];
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF1A0F2B),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: const Color(0x55B14BFF)),
            ),
            alignment: Alignment.center,
            child: Text(
              member.isHost ? '👑 ${member.name}' : member.name,
              style: const TextStyle(fontSize: 12, color: Color(0xFFD9CDEF)),
            ),
          );
        },
      ),
    );
  }

  Widget _chatArea() {
    return Container(
      color: const Color(0xFF0B0617),
      child: Column(
        children: <Widget>[
          Expanded(
            child: ListView.builder(
              controller: _chatScroll,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              itemCount: _chats.length,
              itemBuilder: (context, index) {
                final chat = _chats[index];
                if (chat.system) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Text(
                      chat.text,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF8E7CB0),
                      ),
                    ),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: RichText(
                    text: TextSpan(
                      children: <InlineSpan>[
                        TextSpan(
                          text: '${chat.name}：',
                          style: const TextStyle(
                            fontSize: 13,
                            color: Color(0xFF33E1FF),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        TextSpan(
                          text: chat.text,
                          style: const TextStyle(
                            fontSize: 13,
                            color: Color(0xFFEDE6F7),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _chatInput,
                      style: const TextStyle(fontSize: 13),
                      textInputAction: TextInputAction.send,
                      decoration: InputDecoration(
                        hintText: widget.isHost ? '说点什么…' : '聊天（拖动进度只有房主能做）',
                        hintStyle: const TextStyle(
                          color: Color(0xFF7E6E9C),
                          fontSize: 12,
                        ),
                        isDense: true,
                        filled: true,
                        fillColor: const Color(0xFF1A0F2B),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                      ),
                      onSubmitted: _sendChat,
                    ),
                  ),
                  IconButton(
                    onPressed: () => _sendChat(_chatInput.text),
                    icon: const Icon(Icons.send, color: Color(0xFFB14BFF)),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _sendChat(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    _session.sendChat(trimmed);
    _chatInput.clear();
    setState(() {
      _chats.add(RoomChat(name: '我', text: trimmed));
      _pushDanmaku('我: $trimmed');
    });
    _scrollChatToEnd();
  }

  void _showEpisodeSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: moyiSheetFillNow,
      builder: (context) => ListView.builder(
        itemCount: widget.eps.length,
        itemBuilder: (context, index) {
          final selected = index == _currentIndex;
          return ListTile(
            dense: true,
            title: Text(
              widget.eps[index].title,
              style: TextStyle(
                fontSize: 13,
                color: selected ? const Color(0xFF33E1FF) : Colors.white70,
              ),
            ),
            trailing: selected ? const Icon(Icons.play_arrow, size: 18) : null,
            onTap: () {
              Navigator.pop(context);
              _hostSwitchEpisode(index);
            },
          );
        },
      ),
    );
  }
}

class _Danmaku {
  _Danmaku({required this.text, required this.row}) : at = DateTime.now();

  final String text;
  final int row;
  final DateTime at;
}

/// 播放器下面那排按钮的一颗：图标 + 小字，选中态高亮。
class _RoomActionButton extends StatelessWidget {
  const _RoomActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = true,
    this.enabled = true,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final color = !enabled
        ? const Color(0xFF4A4059)
        : active
        ? const Color(0xFF33E1FF)
        : const Color(0xFF9C8DBB);
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: 62,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 20, color: color),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 横屏全屏页：复用房间页那一只 controller，进度/播放回调仍走房主的
/// 那几个口，客人那边只读。
class _RoomFullscreenPage extends StatefulWidget {
  const _RoomFullscreenPage({
    required this.controller,
    required this.title,
    required this.canControl,
    required this.onTogglePlay,
    required this.onSeek,
    this.muted = false,
  });

  final VideoPlayerController controller;
  final String title;
  final bool canControl;
  final VoidCallback onTogglePlay;
  final void Function(Duration position) onSeek;
  final bool muted;

  @override
  State<_RoomFullscreenPage> createState() => _RoomFullscreenPageState();
}

class _RoomFullscreenPageState extends State<_RoomFullscreenPage> {
  bool _chromeVisible = true;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _chromeVisible = !_chromeVisible),
        child: SafeArea(
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: ValueListenableBuilder<VideoPlayerValue>(
                  valueListenable: widget.controller,
                  builder: (context, value, _) {
                    if (!value.isInitialized) {
                      return const Center(
                        child: Text(
                          '画面加载中…',
                          style: TextStyle(color: Colors.white54, fontSize: 12),
                        ),
                      );
                    }
                    return Center(
                      child: AspectRatio(
                        aspectRatio: value.aspectRatio,
                        child: VideoPlayer(widget.controller),
                      ),
                    );
                  },
                ),
              ),
              if (_chromeVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 10),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: <Color>[Color(0xB3000000), Colors.transparent],
                      ),
                    ),
                    child: Row(
                      children: <Widget>[
                        IconButton(
                          tooltip: '退出全屏',
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: const Icon(
                            Icons.fullscreen_exit_rounded,
                            color: Colors.white,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        if (widget.muted)
                          const Padding(
                            padding: EdgeInsets.only(right: 10),
                            child: Icon(
                              Icons.volume_off_rounded,
                              size: 16,
                              color: Colors.white54,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              if (_chromeVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 12, 8, 6),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: <Color>[Color(0xCC000000), Colors.transparent],
                      ),
                    ),
                    child: ValueListenableBuilder<VideoPlayerValue>(
                      valueListenable: widget.controller,
                      builder: (context, value, _) {
                        final duration = value.duration;
                        final maxMs = duration.inMilliseconds <= 0
                            ? 1.0
                            : duration.inMilliseconds.toDouble();
                        return Row(
                          children: <Widget>[
                            IconButton(
                              onPressed: widget.canControl
                                  ? widget.onTogglePlay
                                  : null,
                              icon: Icon(
                                value.isPlaying
                                    ? Icons.pause
                                    : Icons.play_arrow,
                                color: widget.canControl
                                    ? Colors.white
                                    : Colors.white38,
                              ),
                            ),
                            Expanded(
                              child: Slider(
                                value: value.position.inMilliseconds
                                    .clamp(0, maxMs.toInt())
                                    .toDouble(),
                                max: maxMs,
                                activeColor: const Color(0xFFB14BFF),
                                inactiveColor: Colors.white24,
                                onChanged: widget.canControl
                                    ? (v) => widget.onSeek(
                                        Duration(milliseconds: v.round()),
                                      )
                                    : null,
                              ),
                            ),
                            Text(
                              '${_WatchRoomPageState._fmt(value.position)} / '
                              '${_WatchRoomPageState._fmt(duration)}',
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
