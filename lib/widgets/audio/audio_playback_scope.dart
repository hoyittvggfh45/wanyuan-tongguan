part of '../../pages/audio_page.dart';

/// Owns one listening session for the lifetime of the app's Navigator.
class AudioPlaybackScope extends StatefulWidget {
  const AudioPlaybackScope({
    super.key,
    required this.navigatorKey,
    required this.child,
    this.recentListen,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  /// Supplies the cold-start idle capsule. Null disables it.
  final RecentListenLoader? recentListen;

  static Future<void> startSystemTts(BuildContext context, SystemTtsBook book) {
    final owner = context.findAncestorStateOfType<_AudioPlaybackScopeState>();
    if (owner == null) throw StateError('当前阅读入口不支持持续朗读');
    return owner.startSystemTts(book);
  }

  /// 在后台起播，不打开听书页；实现见 [ReaderAudioBridge]（同库 part）。
  @visibleForTesting
  static BackgroundStartHandler? startListeningOverride;

  static Future<bool> startListeningInBackground(
    BuildContext context,
    AudioPage request,
  ) => ReaderAudioBridge.startListeningInBackground(context, request);

  /// 段落锚点跳转（双击跳读用）：与「从本页播放」同一套寻址。
  static bool jumpToParagraph(
    BuildContext context,
    String chapterId, {
    required int? paraIndex,
    required int ordinal,
  }) => ReaderAudioBridge.jumpToParagraph(
    context,
    chapterId,
    paraIndex: paraIndex,
    ordinal: ordinal,
  );

  @visibleForTesting
  static ParagraphJumpHandler? jumpToParagraphOverride;

  /// 把正在进行的朗读跳到 [position]（阅读页双击跳读用）。
  ///
  /// 只有智能朗读 / 真人讲书这类走播放器的会话能被跳转；系统朗读（本地 TTS）
  /// 没有可 seek 的音频流，返回 false 让调用方提示。
  static bool seekActive(BuildContext context, Duration position) {
    final owner = context.findAncestorStateOfType<_AudioPlaybackScopeState>();
    return owner?.seekActive(position) ?? false;
  }

  /// 阅读页那枚「暂停播放 / 继续播放」胶囊：切换这本书的播放状态。
  ///
  /// 对应官方 `ReaderPlayerButton`（`ajo.xml` 的 `TextView j53`）。没有正在
  /// 控制这本书的会话时返回 false；音频与系统 TTS 都路由到各自的控制器。
  static bool togglePlayback(BuildContext context, String bookId) {
    final owner = context.findAncestorStateOfType<_AudioPlaybackScopeState>();
    return owner?.togglePlayback(bookId) ?? false;
  }

  /// 阅读页手动翻页：把这本书的播放暂停。
  ///
  /// 官方 `handlePlayWhenPageChange`（`AudioSyncReaderController.java:1242-1295`）
  /// 在同章翻页时 `pausePlayer()` 并亮出「原进度 / 从本页听」。和
  /// [togglePlayback] 不同，这里只在正在播时暂停；已经是暂停态时调用不会反着
  /// 播起来。
  static void pauseIfPlaying(BuildContext context, String bookId) {
    context.findAncestorStateOfType<_AudioPlaybackScopeState>()?.pauseIfPlaying(
      bookId,
    );
  }

  /// 把朗读切到 [chapterId]，并从 [position] 起播（双击跳读，可跨章）。
  ///
  /// 同章就是 seek；换章走 [_openChapter]，它会释放旧播放器、按给定位置起播，
  /// 顺带把进度记下来。找不到这一章（书的章节列表对不上）返回 false。
  static bool jumpToChapter(
    BuildContext context,
    String chapterId,
    Duration position,
  ) => ReaderAudioBridge.jumpToChapter(context, chapterId, position);

  /// 测试缝：拦截句级/段首毫秒跳转（双击跳读用例）。
  @visibleForTesting
  static ChapterJumpHandler? jumpToChapterOverride;

  /// 取指定章节的逐句字幕（阅读页跨章双击跳读用）。
  ///
  /// 正在播的那章直接给会话里已有的轨，不重复请求；其它章按需取一次并缓存。
  /// 取不到（这本书没有生成语音文本）时返回空轨，不算错误。
  static Future<SubtitleTrack> timelineForChapter(
    BuildContext context,
    String chapterId,
  ) {
    final owner = context.findAncestorStateOfType<_AudioPlaybackScopeState>();
    if (owner == null) return Future.value(SubtitleTrack.empty);
    return owner.timelineForChapter(chapterId);
  }

  @override
  State<AudioPlaybackScope> createState() => _AudioPlaybackScopeState();
}

class _AudioPlaybackScopeState extends State<AudioPlaybackScope>
    with WidgetsBindingObserver {
  _AudioPlaybackController? _session;
  SystemTtsPlayback? _tts;
  SystemTtsPlayback? _ttsPage;
  Future<void> _queue = Future<void>.value();
  final _views = <_AudioPageState>{};
  bool _rebuildPending = false;
  _AudioPlaybackController? _openingAudio;
  late final Future<void> Function(NativePlayer) _playGate = _beforePlay;

  /// Rebuilds the capsule, which lives in the Navigator's Overlay instead of
  /// under this widget.
  final _tick = ValueNotifier<int>(0);
  AudioFloatingRoutes? _routes;
  RecentListen? _recent;
  bool _resuming = false;
  bool _readerVoicePickerOpen = false;
  Object? _toastedError;

  /// 跨章跳读要用的字幕轨缓存，键 = `音色|章节 id`。
  ///
  /// 会话只持有正在播那章的轨，阅读页停在别的章时拿不到字幕；这里按章补取
  /// 一次并缓存。键里带音色，换音色后旧条目自然不再命中。
  final _timelineCache = <String, SubtitleTrack>{};
  final _timelinePending = <String, Future<SubtitleTrack>>{};

  bool _wasListeningPlaying = false;
  String? _lastListeningChapter;
  bool _dexGuardActive = false;

  /// 切后台那一拍的时刻与听书页是否当前页：回前台据此把
  /// 听书页带回来（问题一：返回桌面听着听着重新打开进首页）。
  DateTime? _backgroundedAt;
  bool _listeningPageWasCurrent = false;

  @override
  void initState() {
    super.initState();
    NativePlayer.beforePlay = _playGate;
    WidgetsBinding.instance.addObserver(this);
    ListeningSession.instance.addListener(_onListeningSessionChanged);
    unawaited(_loadRecent());
  }

  /// 听书起播即清图片缓存（首页封面解码图可占 48MB）：听书
  /// 页盖住首页后那些图一时用不上，先把内存还给系统，离
  /// 查杀线远一点；回首页图片按需重解。只在起播边沿清一次。
  void _onListeningSessionChanged() {
    final session = ListeningSession.instance;
    final playing = session.playing;
    // 起播清一次还不够：听一章十几分钟，底栏头像/列表轮换
    // 等残余解图会把 48MB 图片缓存慢慢填回去。换章再清一
    // 次，把内存峰值按章重置（三报听一段时间就重启）。
    final chapterKey = '${session.bookId}|${session.chapterId}';
    if (playing &&
        (!_wasListeningPlaying || chapterKey != _lastListeningChapter)) {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    }
    if (playing) _lastListeningChapter = chapterKey;
    _wasListeningPlaying = playing;
    // 原生后台补丁闹钟每 15 分钟唤醒查信号（Dart 防护认不
    // 到它）：会话在场经 dex 通道取消闹钟，结束重排。旧 dex
    // 没这口静默失败，随本包 dex 一起下发后生效。
    if (session.active != _dexGuardActive) {
      _dexGuardActive = session.active;
      unawaited(
        const MethodChannel('fqapp/hotpatch_dex')
            .invokeMethod<bool>('listeningGuard', {'active': _dexGuardActive})
            .timeout(const Duration(milliseconds: 300))
            .catchError((Object _) => false),
      );
    }
  }

  bool get _listeningPageCurrent {
    if (_tts != null && !_tts!.closed && _ttsPage != null) return true;
    for (final view in _views) {
      if (!view.mounted) continue;
      final route = ModalRoute.of(view.context);
      if (route != null && route.isCurrent && route.isActive) return true;
    }
    return false;
  }

  /// 回前台把听书页带回来（2026-12-26 问题一）：听书时返回
  /// 桌面、听着听着重新打开软件，旧口径停在首页，用户手动
  /// 再进听书页容易起第二路声音一前一后各读各的。会话还
  /// 在播就直接把现有会话的页带到前台（复用同一播放器，
  /// 不新建会话），判定口径见
  /// [shouldRestoreListeningPageOnResume]。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _backgroundedAt ??= DateTime.now();
      if (_listeningPageCurrent) _listeningPageWasCurrent = true;
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    final backgroundedAt = _backgroundedAt;
    final pageWasCurrent = _listeningPageWasCurrent;
    _backgroundedAt = null;
    _listeningPageWasCurrent = false;
    if (backgroundedAt == null) return;
    final session = _session;
    final tts = _tts;
    final active =
        (session != null && !session._closed) || (tts != null && !tts.closed);
    final wantPlay =
        (session != null &&
            !session._closed &&
            session._wantPlay &&
            !session._completed) ||
        (tts != null && !tts.closed && tts.wantPlay);
    if (!shouldRestoreListeningPageOnResume(
      sessionActive: active,
      wantPlay: wantPlay,
      pageCurrent: _listeningPageCurrent,
      pageWasCurrent: pageWasCurrent,
      backgrounded: DateTime.now().difference(backgroundedAt),
    )) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = _session;
      if (current != null && !current._closed && current._wantPlay) {
        if (!_listeningPageCurrent) _openAudio(current);
        return;
      }
      final currentTts = _tts;
      if (currentTts != null && !currentTts.closed && currentTts.wantPlay) {
        _openTts(currentTts);
      }
    });
  }

  /// 系统内存预警：听书在场先清图片缓存让路，不等查杀。
  @override
  void didHaveMemoryPressure() {
    if (!ListeningSession.instance.active) return;
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final routes = AudioFloatingRouteScope.read(context);
    if (identical(routes, _routes)) return;
    _routes?.unmount();
    _routes = routes;
    routes?.mount(_buildCapsule);
  }

  Future<void> _loadRecent() async {
    final loader = widget.recentListen;
    if (loader == null) return;
    RecentListen? recent;
    try {
      recent = await loader();
    } catch (_) {
      // The idle capsule is a convenience; history read failures hide it.
      return;
    }
    if (!mounted || recent == null || _session != null || _tts != null) return;
    _recent = recent;
    _changed();
    // 上一进程在播状态下没了（被杀/崩溃）：标记还在且新鲜就
    // 自动回听书页按保存进度续播，不把人丢回首页（用户
    // 2026-12-25 二报「还是会重启返回首页」）。正常暂停/
    // 关闭会清标记，不会误触发；恢复后短时又死靠标记里的
    // restoredAtMs 拦住死循环，只亮胶囊。
    final marker = await ListeningRestoreStore.instance.read();
    if (!mounted || _session != null || _tts != null) return;
    if (!shouldAutoRestoreListening(
      marker,
      recentBookId: recent.bookId,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    )) {
      return;
    }
    await ListeningRestoreStore.instance.markRestored(marker!);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _session != null || _tts != null) return;
    if (!identical(_recent, recent)) return;
    // 冷启动刚回来网络常还没通，目录拉取失败旧口径只弹一句
    // 就丢回首页、还被防循环标记挡 15 分钟（三报）。退避
    // 重试三次，真失败才亮胶囊等用户点。
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(seconds: attempt * 4));
        if (!mounted || _session != null || _tts != null) return;
        if (!identical(_recent, recent)) return;
      }
      final ok = await _resumeRecent(recent, open: true, quiet: attempt < 2);
      if (ok) return;
    }
  }

  /// 挂起听书/朗读的其他媒体播放器与其停播监听：对方暂停或销毁后
  /// 自动续播听书，用户离开听书界面去逛、点开视频再回来不用重按播放。
  NativePlayer? _suspendingPlayer;
  StreamSubscription<bool>? _suspendingWatch;

  void _watchSuspendingPlayer(NativePlayer player) {
    if (identical(_suspendingPlayer, player)) return;
    unawaited(_suspendingWatch?.cancel());
    _suspendingPlayer = player;
    _suspendingWatch = player.playWhenReadyStream.listen((ready) {
      if (!ready) _resumeAfterSuspendingPlayer(player);
    }, onDone: () => _resumeAfterSuspendingPlayer(player));
  }

  void _resumeAfterSuspendingPlayer(NativePlayer player) {
    if (!identical(_suspendingPlayer, player)) return;
    _suspendingPlayer = null;
    unawaited(_suspendingWatch?.cancel());
    _suspendingWatch = null;
    final session = _session;
    if (session != null && !session._closed) {
      unawaited(session._resumeAfterOtherMedia());
    }
    final tts = _tts;
    if (tts != null && !tts.closed) {
      unawaited(tts.resumeAfterOtherMedia());
    }
  }

  Future<void> _beforePlay(NativePlayer player) async {
    final session = _session;
    if (session != null &&
        !session._closed &&
        identical(player, session._player)) {
      // 听书自己起播：取消挂起监听，别的媒体照旧被顶停。
      _suspendingPlayer = null;
      unawaited(_suspendingWatch?.cancel());
      _suspendingWatch = null;
      session._suspendedForOtherMedia = false;
      await _tts?.pause();
      await NativePlayer.pauseOthers(player);
      return;
    }
    // 其他媒体起播只挂起听书/朗读、保留播放意图，对方停下自动续播；
    // 旧逻辑硬暂停清意图，离开听书界面点开任何视频听书就再也回不来。
    _watchSuspendingPlayer(player);
    await _tts?.suspendForOtherMedia();
    if (session != null && !session._closed) {
      await session._suspendForOtherMedia();
    }
  }

  /// 见 [AudioPlaybackScope.seekActive]。会话没就绪（还在缓冲、已关闭）时
  /// 返回 false，不排队 —— 跳读是用户的即时动作，晚半拍就没意义了。
  bool seekActive(Duration position) {
    final session = _session;
    if (session == null || session._closed || !session._ready) return false;
    unawaited(session._seekTo(position));
    return true;
  }

  /// 阅读页的书 id 是否属于这个会话：音频书自己的 id，或时间轴别名到的
  /// 原著（真人讲书的「边听边读」打开原著后仍要能控制播放）。
  bool _sessionBookMatches(String bookId) {
    final session = _session;
    if (session == null || session._closed) return false;
    return session._bookId == bookId || session._linkedNovelBookId == bookId;
  }

  /// 把阅读页的章节 id 解析成播放器使用的音频章节 id。
  ///
  /// 智能朗读两边相同，直接命中；真人讲书的阅读页传的是原著章节 id，只有
  /// 时间轴映射到的当前集才能换回音频章节。其它原著章节没有反查表，返回
  /// null —— 宁可不跳，也不串到别的音频章。
  String? _audioChapterIdFor(String readerChapterId) {
    final session = _session;
    if (session == null || session._closed || readerChapterId.isEmpty) {
      return null;
    }
    if (session._chapters.any((c) => c.itemId == readerChapterId)) {
      return readerChapterId;
    }
    if (session._timeTrack.novelItemId != readerChapterId) return null;
    if (session._index < 0 || session._index >= session._chapters.length) {
      return null;
    }
    return session._chapters[session._index].itemId;
  }

  /// 见 [AudioPlaybackScope.togglePlayback]。
  bool togglePlayback(String bookId) {
    final tts = _tts;
    if (tts != null && !tts.closed && tts.book.bookId == bookId) {
      unawaited(tts.toggle());
      return true;
    }
    final session = _session;
    if (session == null || session._closed) return false;
    // 只控制「正在听的那本」：阅读页可能翻到别的书，那与本会话无关。
    if (!_sessionBookMatches(bookId) || !session._ready) return false;
    unawaited(session._togglePlayback());
    return true;
  }

  /// 见 [AudioPlaybackScope.pauseIfPlaying]。
  void pauseIfPlaying(String bookId) {
    final tts = _tts;
    if (tts != null && !tts.closed && tts.book.bookId == bookId) {
      if (tts.wantPlay || tts.loading) unawaited(tts.pause());
      return;
    }
    final session = _session;
    if (session == null || session._closed) return;
    if (!_sessionBookMatches(bookId) || !session._ready) return;
    if (session._wantPlay) unawaited(session._pauseForOtherMedia());
  }

  /// 见 [AudioPlaybackScope.jumpToChapter]。换章要重新加载音频源，所以不像
  /// [seekActive] 那样要求 _ready —— 正在缓冲中跳读也是合法操作。
  /// 见 [AudioPlaybackScope.timelineForChapter]。
  Future<SubtitleTrack> timelineForChapter(String chapterId) {
    final session = _session;
    if (session == null || session._closed) {
      return Future.value(SubtitleTrack.empty);
    }
    final audioChapterId = _audioChapterIdFor(chapterId);
    if (audioChapterId == null) return Future.value(SubtitleTrack.empty);
    final index = session._chapters.indexWhere(
      (c) => c.itemId == audioChapterId,
    );
    if (index < 0) return Future.value(SubtitleTrack.empty);
    // 正在播的就是这一章：会话里的轨最新，直接给。
    if (index == session._index && session._subtitles.isNotEmpty) {
      return Future.value(session._subtitles);
    }
    final key = '${session._toneId}|$audioChapterId';
    final cached = _timelineCache[key];
    if (cached != null) return Future.value(cached);
    final pending = _timelinePending[key];
    if (pending != null) return pending;
    final future = _loadTimeline(
      key,
      session._loadSubtitles(audioChapterId, session._toneId),
    );
    _timelinePending[key] = future;
    return future;
  }

  Future<SubtitleTrack> _loadTimeline(
    String key,
    Future<SubtitleTrack> load,
  ) async {
    try {
      final track = await load;
      // 命中不了的章不再重复请求；超过 8 条就丢最旧的一条。
      if (_timelineCache.length >= 8) {
        _timelineCache.remove(_timelineCache.keys.first);
      }
      _timelineCache[key] = track;
      return track;
    } finally {
      _timelinePending.remove(key);
    }
  }

  bool jumpToChapter(String chapterId, Duration position) {
    final session = _session;
    if (session == null || session._closed) return false;
    final audioChapterId = _audioChapterIdFor(chapterId);
    if (audioChapterId == null) return false;
    final index = session._chapters.indexWhere(
      (c) => c.itemId == audioChapterId,
    );
    if (index < 0) return false;
    if (index == session._index) {
      if (!session._ready) return false;
      unawaited(session._seekTo(position));
    } else {
      unawaited(session._openChapter(index, position: position));
    }
    return true;
  }

  /// 停掉没人认领的旧声音（问题一双声音）：已登记播放器全
  /// 暂停、系统朗读引擎全停。带超时上限：通道无响应时不能
  /// 把新会话起播拖死，停不掉也照常起播（原生跨实例互斥
  /// 随下一整包兜底）。
  Future<void> _stopOrphanVoices() async {
    try {
      await NativePlayer.pauseOthers().timeout(
        const Duration(milliseconds: 300),
      );
    } catch (_) {}
    try {
      await SystemTts.stopOrphan().timeout(const Duration(milliseconds: 300));
    } catch (_) {}
  }

  Future<_AudioPlaybackController?> acquire(AudioPage request) {
    final next = _queue.then((_) async {
      if (!mounted) return null;
      await _closeTts();
      if (!mounted) return null;
      final current = _session;
      if (current != null &&
          !current._closed &&
          _sessionBookMatches(request.bookId)) {
        // 别名书（真人讲书的原著）：阅读页传的是原著 id，会话记的是音频
        // 专辑 id。命中别名时只复用，不关闭重开。
        final aliased = current._bookId != request.bookId;
        if ((!request.resumeSession || request.startPosition != null) &&
            request.chapters.isNotEmpty) {
          final chapter =
              request.chapters[request.startIndex.clamp(
                0,
                request.chapters.length - 1,
              )];
          final audioChapterId = _audioChapterIdFor(chapter.itemId);
          if (audioChapterId != null) {
            final index = current._chapters.indexWhere(
              (c) => c.itemId == audioChapterId,
            );
            if (index >= 0) {
              // 同书同章且没带明确起点（位置/段落/音色）就是
              // 「重新进入听书界面」：直接复用正在播的会话，
              // 不重开章节。旧口径照样 _openChapter 按保存进
              // 度重起一路，后台那路没停干净就两个声音一前
              // 一后各读各的（2026-12-26 问题一）。明确选了
              // 别的章、或带起点/换音色，才走重开。
              final sameChapterLive =
                  index == current._index &&
                  request.startPosition == null &&
                  request.startParagraph == null &&
                  (request.initialToneId == null ||
                      request.initialToneId == current._toneId);
              if (sameChapterLive) return current;
              unawaited(
                current._openChapter(
                  index,
                  position: request.startPosition,
                  paragraph: request.startParagraph,
                  fraction: request.startFraction,
                  toneId: request.initialToneId,
                  restoreHistory: true,
                  autoplay: request.autoplay,
                ),
              );
              return current;
            }
          }
          // 别名章节映射不到当前音频集：保持当前播放，拿原著 id 新建会话
          // 只会得到一个不存在的音频书。
          if (aliased) return current;
          // A refreshed directory can remove an old chapter. Start the exact
          // requested directory instead of silently retaining another chapter.
        } else {
          return current;
        }
      }
      await _closeCurrent();
      if (!mounted) return null;
      // 新会话起播前把没人认领的旧声音停掉：回桌面后导航/
      // 引擎被重置时旧播放器可能还活着却不在本会话账上，
      // 不先停就与新会话叠成两个声音（问题一）。已登记的
      // 播放器全暂停、系统朗读引擎全停，再起新会话。
      await _stopOrphanVoices();
      if (!mounted) return null;
      final session = _AudioPlaybackController(request);
      _session = session;
      _recent = null;
      session.onStop = () => unawaited(stop(session));
      session.addListener(_changed);
      session.start();
      _changed();
      return session;
    });
    _queue = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> stop(_AudioPlaybackController session) {
    final next = _queue.then((_) async {
      if (identical(_session, session)) await _closeCurrent();
    });
    _queue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _closeCurrent() async {
    final session = _session;
    _session = null;
    session?.removeListener(_changed);
    _changed();
    if (session != null) _retireViews(session);
    await session?.close();
  }

  Future<void> startSystemTts(SystemTtsBook book) {
    final next = _queue.then((_) async {
      if (!mounted || book.chapters.isEmpty) return;
      await _closeCurrent();
      await _closeTts();
      if (!mounted) return;
      // 同 acquire：新朗读会话起播前停掉孤儿旧声音防叠声。
      await _stopOrphanVoices();
      if (!mounted) return;
      late final SystemTtsPlayback session;
      session = SystemTtsPlayback(
        book,
        beforePlay: () async {
          if (mounted && identical(_tts, session)) {
            await NativePlayer.pauseOthers();
          }
        },
        onStop: () => unawaited(stopTts(session)),
      );
      _tts = session;
      _recent = null;
      session.addListener(_changed);
      session.start();
      _changed();
    });
    _queue = next.catchError((Object _) {});
    return next;
  }

  Future<void> stopTts(SystemTtsPlayback session) {
    final next = _queue.then((_) async {
      if (identical(_tts, session)) await _closeTts();
    });
    _queue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _closeTts() async {
    final session = _tts;
    _tts = null;
    session?.removeListener(_changed);
    _changed();
    await session?.close();
  }

  /// 已关闭的朗读页点「重新朗读」：按原书起新会话并让本页换绑，
  /// 不再停在「朗读已关闭」死页上只能退出重进。
  Future<SystemTtsPlayback?> _restartTts(SystemTtsPlayback old) async {
    await startSystemTts(old.book);
    final session = _tts;
    if (session == null || session.closed) return null;
    _ttsPage = session;
    return session;
  }

  void _openTts(SystemTtsPlayback session) {
    if (session.closed ||
        !identical(_tts, session) ||
        identical(_ttsPage, session)) {
      return;
    }
    final navigator = widget.navigatorKey.currentState;
    if (navigator == null) return;
    _ttsPage = session;
    unawaited(
      navigator
          .push<void>(
            MaterialPageRoute<void>(
              builder: (_) => SystemTtsPlaybackPage(
                session: session,
                onClose: (current) => unawaited(stopTts(current)),
                onRestart: () => _restartTts(session),
              ),
            ),
          )
          .whenComplete(() {
            if (identical(_ttsPage, session)) _ttsPage = null;
          }),
    );
  }

  void registerView(_AudioPageState view) {
    _views.add(view);
  }

  void unregisterView(_AudioPageState view) {
    _views.remove(view);
  }

  void _changed() {
    if (!mounted || _rebuildPending) return;
    _rebuildPending = true;
    // Session acquisition can notify while descendant pages attach.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rebuildPending = false;
      if (!mounted) return;
      _tick.value++;
      _toastNewError();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ListeningSession.instance.removeListener(_onListeningSessionChanged);
    if (identical(NativePlayer.beforePlay, _playGate)) {
      NativePlayer.beforePlay = null;
    }
    unawaited(_suspendingWatch?.cancel());
    _suspendingWatch = null;
    _suspendingPlayer = null;
    final session = _session;
    _session = null;
    session?.removeListener(_changed);
    // Descendant audio/reader views finish detaching before close broadcasts.
    if (session != null) unawaited(Future<void>.microtask(session.close));
    final tts = _tts;
    _tts = null;
    tts?.removeListener(_changed);
    if (tts != null) unawaited(Future<void>.microtask(tts.close));
    _routes?.unmount();
    _routes = null;
    _tick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
