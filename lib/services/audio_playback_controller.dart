part of '../pages/audio_page.dart';

// Note: 会话持有播放器，页面只订阅；见
// .agents/notes/implemented/architecture/2026-10-15-persistent-audio-session.md.
class _AudioPlaybackController extends ChangeNotifier
    with WidgetsBindingObserver {
  _AudioPlaybackController(this.request);
  final AudioPage request;
  bool _closed = false;
  Future<void>? _closing;
  VoidCallback? onStop;

  void _update(VoidCallback action) {
    if (_closed) return;
    action();
    notifyListeners();
  }

  /// 听书语速范围。滑条按 0.1 一档。
  ///
  /// 上限之所以能到 3.0：变速走的是 native/audio_tempo 里移植的 YAE atempo，
  /// 其接受范围是 0.5–100（`sp_atempo.c` 的 YAE_ATEMPO_MIN/MAX），不是 ffmpeg
  /// 原版那种单级 0.5–2。
  static const minRate = 0.5;
  static const maxRate = 3.0;

  /// 偏好里存的、路由里传的倍速是否可用。
  ///
  /// 以前是拿一张固定档位表 `contains` 比对；滑条改成 0.1 步进后，1.1 / 1.6
  /// 这种值不在表里，会被判为非法而回落到 1.0 —— 所以改成范围判断。
  static bool isSupportedRate(double rate) =>
      rate.isFinite && rate >= minRate && rate <= maxRate;

  static const _defaultVoice = AudioVoice(id: '0', label: '默认音色');

  late String _bookId;
  late String _title;
  late String _cover;
  Map<String, String> _coverHeaders = const {};
  late List<Chapter> _chapters;
  late int _index;
  late final AudioHistory _history;
  int _settingsGeneration = 0;
  Future<void> _settingsReady = Future<void>.value();
  final _subscriptions = <StreamSubscription<dynamic>>[];
  final _listenTime = Stopwatch();
  Future<void> _releases = Future<void>.value();
  NativePlayer? _player;
  int? _activeIndex;
  bool _hasPlayed = false;
  int _generation = 0;
  int _seekGeneration = 0;
  Timer? _saveTimer;
  Timer? _backgroundRetryTimer;
  int _backgroundRetryCount = 0;

  /// 缓冲卡死检测（锁屏黑屏听着听着就停止）：息屏后网络休眠/连接
  /// 半开/原生加密流读阻塞时，ExoPlayer 停在 buffering 不报错，
  /// 位置不再前进，非自愿暂停看门狗又把 buffering 排除在外，于是
  /// 无声停住永不恢复。心跳里记位置连续不动的拍数，满 6 拍
  /// （30 秒）判定卡死，清取流缓存重开本章续播。
  Duration? _stallPosition;
  int _stallTicks = 0;

  /// 自动连播目标章与已重试次数（上游 autonext_retry / _discardNextAudio
  /// 行为）：连播打开下一章失败时先丢弃预取的过期取流缓存再退避重开，
  /// 不直接判死停播；手动切章接管即清掉。
  int? _autoNextIndex;
  int _autoNextAttempts = 0;
  Timer? _autoNextRetryTimer;
  // 小米公平运行内存 KILL 广播的刷盘注销函数，见 reader_page.dart。
  VoidCallback? _unregisterFairMemoryFlush;
  bool _appActive = true;

  /// 灵动岛胶囊是否已发出去显示（原生侧视图状态的 Dart 侧镜像）。
  bool _capsuleVisible = false;

  /// 本次后台会话里悬浮窗权限已确认拿不到：不再重复查权限，回前台清掉。
  bool _capsuleUnavailable = false;
  bool _loading = true;
  bool _wantPlay = true;

  /// 被其他媒体（离开听书界面后点开的视频/详情自动播）临时挂起：
  /// 播放意图保留、播放器暂停，对方停下/退出后自动续播。旧逻辑直接
  /// 清意图，于是非停留在听书界面不可，离开去逛一圈回来听书已停。
  bool _suspendedForOtherMedia = false;
  bool _completed = false;
  bool _autoAdvance = true;
  String? _error;
  String _toneId = '0';
  String _excerpt = '';
  int _excerptGeneration = 0;
  double _rate = 1;
  // Position ticks (~5Hz) rebuild progress/read-along listeners, not the page.
  final ValueNotifier<Duration> _position = ValueNotifier(Duration.zero);
  final ValueNotifier<double?> _seekPreview = ValueNotifier(null);
  Duration _duration = Duration.zero;
  List<AudioVoice> _voices = const [_defaultVoice];
  AudioExtras _extras = const AudioExtras();
  SubtitleTrack _subtitles = SubtitleTrack.empty;

  /// 当前字幕轨是否由本地估算生成（服务端没有文稿时的兜底）。
  bool _subtitlesEstimated = false;

  /// 听书 → 正文的同步映射（官方 AudioTimePoint）。驱动阅读页的朗读高亮。
  ///
  /// 没有映射时是空的，此时高亮退回字幕插值那套；两者都没有就不高亮——
  /// 猜一个位置比不高亮更糟。
  AudioTimeTrack _timeTrack = AudioTimeTrack.empty;

  /// 本章的时间点请求是否已经有结果（成功或空）。
  ///
  /// 页面要区分「还在拉取」和「拉完了但没有时间轴」：前者不该闪烁地露出
  /// 入口，后者该把入口永久藏掉。空轨本身分不出这两种状态，所以单独记。
  bool _timeTrackReady = false;

  // Modal routes rebuild independently of the player page. See
  // .agents/notes/implemented/bug-fix/2026-09-16-cross-review-boundaries.md.
  final _readAlong = ValueNotifier<_ReadAlongSnapshot>((
    chapterTitle: '',
    track: SubtitleTrack.empty,
    position: Duration.zero,
    duration: Duration.zero,
    timeTrackReady: false,
    textItemId: '',
    novelItemId: '',
    novelChapterTitle: '',
  ));
  final _moreState = ValueNotifier<_MoreSnapshot>((
    loading: true,
    autoAdvance: true,
    sleepMinutes: null,
    sleepAtChapterEnd: false,
  ));
  Timer? _sleepTimer;
  Duration? _sleepRemaining;

  /// 睡眠定时选的是「听完本章」而不是分钟档（官方 `cip`）。
  bool _sleepAtChapterEnd = false;

  /// 连播倒计时的 3 秒窗口（官方 `te`「%s后播放下一集」）。
  Timer? _advanceTimer;
  int? _advanceRemaining;
  final ValueNotifier<int?> _advanceCountdown = ValueNotifier<int?>(null);

  /// 跳过片头/片尾（按书，打开章节时读入）。
  AudioSkipPoints _skipPoints = AudioSkipPoints.none;

  /// 片尾跳过的重入闸：一次播放只允许触发一次完成。
  bool _skipOutroFired = false;

  /// 本章是否因为 NO_THIS_TONE 换过音色（决定错误文案是否带「已为你换用」）。
  bool _toneSwitchedForChapter = false;
  bool _inShelf = false;
  bool _switchingVersion = false;
  final Map<String, AudioSource> _audioSourceCache = {};
  final Map<String, Future<AudioSource>> _pendingSources = {};
  Timer? _sleepTimerTick;

  /// 预取后 2 章的取流地址进缓存（只缓存 URL 字符串，不建播放器、
  /// 不拉音频字节——真预缓冲见 _syncListenClock 的放宽触发与
  /// 章末倒计时；URL 缓存让换章少一次 playinfo 往返）。
  /// 之前只预取 +1 章、缓存上限 5 条，连播长书时刚预取就被顶掉。
  void _prefetchNextAudioChapter() {
    if (request.sourceLoader != null || !_autoAdvance) {
      return;
    }
    for (var offset = 1; offset <= 2; offset++) {
      final nextIndex = _index + offset;
      if (nextIndex >= _chapters.length) break;
      final nextId = _chapters[nextIndex].itemId;
      final cacheKey = '$nextId|$_toneId';
      if (_audioSourceCache.containsKey(cacheKey)) continue;
      unawaited(
        _loadSourceWithRetry(
          nextId,
        ).catchError((Object _) => AudioSource(itemId: nextId, url: '')),
      );
    }
  }

  /// Resolves the listening-page decorations. See [AudioExtras].
  Future<AudioExtras> _loadExtras() {
    final loader = request.extrasLoader;
    if (loader != null) return loader(_bookId);
    if (request.sourceLoader != null ||
        request.voicesLoader != null ||
        request.playerFactory != null) {
      return Future.value(const AudioExtras());
    }
    return _defaultAudioExtras(_bookId);
  }

  /// Resolves 边听边读 subtitles. Books without generated speech text answer
  /// with an empty track, so this is never treated as an error.
  Future<SubtitleTrack> _loadSubtitles(String itemId, String toneId) {
    final loader = request.subtitleLoader;
    if (loader != null) return loader(itemId, toneId);
    if (request.sourceLoader != null || request.playerFactory != null) {
      return Future.value(SubtitleTrack.empty);
    }
    return ApiClient.instance.chapterTimeline(itemId, toneId: toneId);
  }

  /// Resolves the 听书 → 正文 mapping that drives listen-along highlighting.
  ///
  /// Same shape as [_loadSubtitles]: optional, and an empty answer is normal
  /// (the book has no generated timeline for this tone).
  Future<AudioTimeTrack> _loadTimePoints(String itemId, String toneId) {
    final loader = request.timePointLoader;
    if (loader != null) return loader(itemId, toneId);
    if (request.sourceLoader != null || request.playerFactory != null) {
      return Future.value(AudioTimeTrack.empty);
    }
    return ApiClient.instance.chapterTimePoints(
      _bookId,
      itemId,
      toneId: toneId,
      // 真人讲书的音频时间轴先取 req_type=2；这一版上游对部分书拒绝它，
      // ApiClient 会在失败时回落一次到 3 并记住，不在这里重试。
      reqType: _mode == 'narrator' ? 2 : 3,
    );
  }

  bool _current(int generation, [NativePlayer? player]) =>
      !_closed &&
      generation == _generation &&
      (player == null || identical(player, _player));

  bool get _ready =>
      !_closed && !_loading && _error == null && (_player?.isCreated ?? false);

  void start() {
    WidgetsBinding.instance.addObserver(this);
    // 小米公平运行内存：KILL 广播到达时刷一次听书进度，避免被杀丢进度。
    _unregisterFairMemoryFlush = FairMemoryService.instance
        .registerFlushHandler(_persistProgress);
    NativePlayer.setRemoteCommandHandler(
      onAction: _handleRemoteAction,
      onSeek: (position) => unawaited(_seekTo(position)),
      onBecomingNoisy: _handleBecomingNoisy,
    );
    unawaited(AudioPreferences.instance.load());
    AudioPreferences.instance.backgroundPlayback.addListener(
      _preferencesChanged,
    );
    AudioPreferences.instance.audioCapsule.addListener(
      _capsulePreferenceChanged,
    );
    _history = AudioHistory(request.historyStore ?? LibraryStore.instance);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _appActive = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _bookId = request.bookId;
    ListeningSession.instance.begin(_bookId);
    _title = request.title;
    _cover = request.cover;
    _coverHeaders = request.coverHeaders;
    _chapters = request.chapters;
    _index = _chapters.isEmpty
        ? 0
        : request.startIndex.clamp(0, _chapters.length - 1);
    _settingsReady = _prepareSettings();
    // 跳过片头/片尾按书存：这里预热一次，绝不放进开章关键路径——
    // 读盘一旦挂住，_loading 会一直为真，转圈动画会让页面永远不收敛。
    unawaited(AudioPreferences.instance.ensureSkipPoints(_bookId));
    if (_chapters.isEmpty) {
      _loading = false;
    } else {
      unawaited(
        _openChapter(
          _index,
          restoreHistory: true,
          autoplay: request.autoplay,
          position: request.startPosition,
          paragraph: request.startParagraph,
          fraction: request.startFraction,
        ),
      );
    }
  }

  Future<void> _prepareSettings({String? forceToneId}) async {
    final generation = ++_settingsGeneration;
    final history = _history.load(_bookId).catchError((Object _) => null);
    final voices = () async {
      try {
        return await (request.voicesLoader?.call() ??
                ApiClient.instance.audioVoices(_bookId))
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        return <AudioVoice>[_defaultVoice];
      }
    }();
    final extras = _loadExtrasSafely();
    final saved = await history;
    final available = await voices;
    if (_closed || generation != _settingsGeneration) return;
    final byId = <String, AudioVoice>{'0': _defaultVoice};
    for (final voice in available) {
      if (voice.id.trim().isNotEmpty && voice.label.trim().isNotEmpty) {
        byId[voice.id] = voice;
      }
    }
    final savedTone = saved?['toneId'];
    final savedRate = saved?['rate'];
    final initialTone = request.initialToneId?.trim();
    // Only a saved voice that the decorations endpoint knows is worth waiting
    // for before the first source request. Letting /tones, /related or /detail
    // gate playback for everyone else is the p09 defect; the wait is bounded
    // so a slow or hung decorations call can never block playback forever.
    AudioExtras? resolved;
    if ((initialTone == null || initialTone.isEmpty) &&
        savedTone is String &&
        savedTone.trim().isNotEmpty &&
        !byId.containsKey(savedTone)) {
      try {
        resolved = await extras.timeout(const Duration(seconds: 3));
      } catch (_) {
        resolved = null;
      }
      if (_closed || generation != _settingsGeneration) return;
      if (resolved != null) _mergeToneVoices(resolved, byId);
    }
    _update(() {
      if (resolved != null) _extras = resolved;
      _voices = List.unmodifiable(byId.values);
      if (generation == 1) {
        if (savedTone is String && byId.containsKey(savedTone)) {
          _toneId = savedTone;
        }
        if (initialTone != null && initialTone.isNotEmpty) {
          _toneId = initialTone;
        }
        if (savedRate is num && isSupportedRate(savedRate.toDouble())) {
          _rate = savedRate.toDouble();
        }
        final initialRate = request.initialRate;
        if (initialRate != null && isSupportedRate(initialRate)) {
          _rate = initialRate;
        }
      }
      if (forceToneId != null && forceToneId.isNotEmpty) {
        _toneId = forceToneId;
      }
      if (saved?['autoAdvance'] case final bool enabled) {
        _autoAdvance = enabled;
      }
      // 是否已在书架以本地收藏库为准；收藏库不可用时退回历史里的旧字段，
      // 以免没有 Hive 的环境丢掉标记。
      _inShelf = _resolveShelf(saved);
    });
    _publishMoreState();
    unawaited(_publishExtras(extras, generation));
  }

  Future<AudioExtras> _loadExtrasSafely() async {
    try {
      return await _loadExtras().timeout(const Duration(seconds: 10));
    } catch (_) {
      return const AudioExtras();
    }
  }

  /// Mirrors the upstream tone list as-is: same names, same order. Two
  /// different tones may share a display name (the official panel shows them
  /// as two cards distinguished by their description); the ids stay distinct.
  List<AudioTone> _uniqueTones(List<AudioTone> tones) {
    final seen = <String>{};
    final out = <AudioTone>[];
    for (final tone in tones) {
      if (!seen.add('${tone.id}\u0000${tone.title}')) continue;
      out.add(tone);
    }
    return out;
  }

  void _mergeToneVoices(AudioExtras loaded, Map<String, AudioVoice> byId) {
    // Real tone names beat the CSV fallback's placeholder labels. 真人讲书
    // narrators only arrive here; AudioToneSet.fromPayload recovers their
    // exact ids from book_infos and never drops a narrator entry.
    final tones = _uniqueTones([
      ...loaded.tones.ttsTones,
      ...loaded.tones.narratorTones,
    ]);
    final labels = <String, String>{
      for (final voice in byId.values) voice.label: voice.id,
    };
    for (final tone in tones) {
      final id = tone.id.trim();
      final title = tone.title.trim();
      if (id.isEmpty || title.isEmpty) continue;
      var label = title;
      if (labels.containsKey(label) && labels[label] != id) {
        label = '$title（$id）';
        var bump = 2;
        while (labels.containsKey(label) && labels[label] != id) {
          label = '$title（$id·${bump++})';
        }
      }
      labels[label] = id;
      byId[id] = AudioVoice(id: id, label: label);
    }
  }

  int _extrasRetryGeneration = -1;
  Timer? _extrasRetryTimer;

  Future<void> _publishExtras(
    Future<AudioExtras> extras, [
    int? generation,
  ]) async {
    AudioExtras loaded;
    try {
      loaded = await extras;
    } catch (_) {
      loaded = const AudioExtras();
    }
    if (_closed) return;
    if (generation != null && generation != _settingsGeneration) return;
    final byId = <String, AudioVoice>{
      for (final voice in _voices) voice.id: voice,
    };
    _mergeToneVoices(loaded, byId);
    _update(() {
      _extras = loaded;
      _voices = List.unmodifiable(byId.values);
    });
    _retryExtrasIfNarratorMissing(loaded, generation);
  }

  /// 真人讲书只靠 extras.tones.narratorTones 出入口；extras 三路并行
  /// 任一路慢过 10 秒超时、或 tones 一路瞬时失败，整份 extras 就空了，
  /// 智能朗读还能靠详情 CSV 兜底显示、真人入口却整场消失且永不重试
  /// （2026-12-24 用户两次报真人讲书没有修复回来）。真人为空时延迟
  /// 单独重拉一次 tones，拉到就合并发布，不动已显示的详情/相关。
  void _retryExtrasIfNarratorMissing(AudioExtras loaded, int? generation) {
    if (_offline || loaded.tones.narratorTones.isNotEmpty) return;
    final gen = generation ?? _settingsGeneration;
    if (_extrasRetryGeneration == gen) return;
    _extrasRetryGeneration = gen;
    final bookId = _bookId;
    _extrasRetryTimer?.cancel();
    _extrasRetryTimer = Timer(const Duration(milliseconds: 1500), () async {
      if (_closed || gen != _settingsGeneration || bookId != _bookId) return;
      AudioToneSet tones;
      try {
        tones = await ApiClient.instance
            .bookTones(bookId)
            .timeout(const Duration(seconds: 12));
      } catch (_) {
        return;
      }
      if (_closed || gen != _settingsGeneration || bookId != _bookId) return;
      if (tones.narratorTones.isEmpty && tones.ttsTones.isEmpty) return;
      final merged = AudioExtras(
        tones: tones,
        related: _extras.related,
        detail: _extras.detail,
      );
      final byId = <String, AudioVoice>{
        for (final voice in _voices) voice.id: voice,
      };
      _mergeToneVoices(merged, byId);
      _update(() {
        _extras = merged;
        _voices = List.unmodifiable(byId.values);
      });
    });
  }

  void _syncForeground() {
    if (_closed || _index < 0 || _index >= _chapters.length) return;
    if (!AudioPreferences.instance.backgroundPlayback.value) {
      unawaited(NativePlayer.stopListenForeground());
      return;
    }
    final player = _player;
    // 后台保活认播放意图，不认瞬时缓冲态：ExoPlayer 缓冲时 playing=false，
    // 若据此上报暂停，通知变可划除、媒体会话变暂停、原生唤醒锁随之释放，
    // 息屏后 CPU/网络一休眠缓冲耗尽就自动停。加载/缓冲/换章期间只要用户
    // 还想听，就持续上报播放中把前台服务与唤醒锁钉住；真暂停 wantPlay=false。
    // 连播空窗（章已播完、倒计时/自动开下一章在途）同样报播放中：
    // 报暂停会让原生释放唤醒锁、通知变可划除，后台进程随即被容器
    // 冻结，下一章永远开不出来。真停播（末章/听完本章/用户暂停）
    // 意图已清，这里自然回暂停。
    final isPlaying =
        _wantPlay &&
        !_suspendedForOtherMedia &&
        _error == null &&
        (!_completed || _advanceRemaining != null || _autoNextIndex != null);
    unawaited(
      NativePlayer.startListenForeground(
        title: _title,
        episode: _chapters[_index].title,
        // 通知大图 / 媒体卡封面用的是当前书籍封面，不是应用图标。
        coverUrl: _cover,
        playing: isPlaying,
        hasPrev: _index > 0,
        hasNext: _index < _chapters.length - 1,
        // 位置 + 倍速交给系统外推，媒体卡片的进度条才会动；总时长是两侧时间的来源。
        positionMs: player?.position.inMilliseconds ?? 0,
        durationMs: _duration.inMilliseconds,
        speed: _rate,
      ),
    );
    if (_capsuleVisible) {
      // 胶囊已在屏上：播放/暂停/切章/拖动时同步胶囊内容与图标。
      unawaited(
        NativePlayer.updateAudioCapsule(
          title: _title,
          episode: _chapters[_index].title,
          coverUrl: _cover,
          playing: isPlaying,
        ),
      );
    } else if (!_appActive) {
      // 后台播着但胶囊没出来（切后台瞬间正好在缓冲/加载）：状态一变就补。
      unawaited(_maybeShowAudioCapsule());
    }
  }

  void _handleRemoteAction(String action) {
    if (_closed) return;
    switch (action) {
      case 'playPause':
        unawaited(_togglePlayback());
      // 锁屏发明确 play/pause：按意图幂等，已在播不误暂停、已暂停不误播。
      case 'play':
        if (!_wantPlay) unawaited(_togglePlayback());
      case 'pause':
        if (_wantPlay) unawaited(_togglePlayback());
      case 'prev':
        if (_index > 0) unawaited(_openChapter(_index - 1));
      case 'next':
        if (_index < _chapters.length - 1) unawaited(_openChapter(_index + 1));
      case 'stop':
        if (onStop case final stop?) {
          stop();
        } else {
          unawaited(close());
        }
      case 'capsuleTap':
        // 胶囊点按：原生侧已撤掉视图并拉起应用，这里只收起 Dart 侧的
        // 胶囊态；不动播放、不导航（回前台的 resumed 回调也会调一次
        // hide，幂等）。
        _capsuleVisible = false;
    }
  }

  void _handleBecomingNoisy() {
    // 锁屏黑屏自动暂停定根之一：卓易通容器息屏时拆虚拟音频路由，
    // 系统发 BECOMING_NOISY，旧逻辑一律 _pauseForOtherMedia 把
    // wantPlay 清掉，锁屏就自动暂停且永不自恢复。后台/锁屏时这不是
    // 用户拔耳机意图，保留播放意图，心跳看门狗会把被原生暂停的
    // 播放器重新拉起；前台时用户在场，照旧暂停防外放。
    if (!_appActive &&
        AudioPreferences.instance.backgroundPlayback.value &&
        _wantPlay) {
      _syncForeground();
      return;
    }
    unawaited(_pauseForOtherMedia());
  }

  /// 其他媒体起播时挂起听书：只暂停播放器、保留播放意图，对方停下
  /// 后由 [_resumeAfterOtherMedia] 自动续播，不再清意图逼用户守在
  /// 听书界面。用户真暂停/睡眠定时仍走清意图的硬暂停，不会被拉起。
  Future<void> _suspendForOtherMedia() async {
    if (_closed || !_wantPlay || _suspendedForOtherMedia) return;
    _suspendedForOtherMedia = true;
    _listenTime.stop();
    final player = _player;
    if (player != null && player.isCreated) {
      await _pause(player, _generation);
    }
    _syncForeground();
    _update(() {});
  }

  /// 挂起听书的其他媒体已停下/退出：意图还在就自动续播。
  Future<void> _resumeAfterOtherMedia() async {
    if (!_suspendedForOtherMedia) return;
    _suspendedForOtherMedia = false;
    if (_closed || !_wantPlay || _error != null) return;
    // 挂起恰好落在连播空窗：挂起的暂停顺带取消了倒计时，对方停下后
    // 补上连播，不停在章末等用户回来点。
    if (_completed) {
      _maybeResumeAdvance(this);
      return;
    }
    final player = _player;
    if (player == null || !player.isCreated) return;
    // 还在取流加载：加载完成走 _play 时挂起标记已清，会自然起播。
    if (_loading) return;
    await _play(player, _generation);
  }

  Future<void> _pauseForOtherMedia() async {
    _backgroundRetryTimer?.cancel();
    _suspendedForOtherMedia = false;
    if (_closed || !_wantPlay) return;
    _update(() => _wantPlay = false);
    _listenTime.stop();
    final player = _player;
    if (player != null && player.isCreated) {
      await _pause(player, _generation);
    }
    _syncForeground();
  }

  void _preferencesChanged() {
    if (_closed) return;
    if (!_appActive && !AudioPreferences.instance.backgroundPlayback.value) {
      unawaited(_pauseForOtherMedia());
    }
    if (!AudioPreferences.instance.backgroundPlayback.value) {
      // 后台开关关了，前台服务跟着停，胶囊随服务一起没；Dart 侧旗子也收掉。
      _hideAudioCapsule();
    }
    _syncForeground();
  }

  void _capsulePreferenceChanged() {
    if (_closed) return;
    if (!AudioPreferences.instance.audioCapsule.value) {
      _hideAudioCapsule();
    } else {
      _capsuleUnavailable = false;
      if (!_appActive) unawaited(_maybeShowAudioCapsule());
    }
  }

  /// 切后台且听书在播时显示灵动岛胶囊。条件镜像视频悬浮窗的 `_canFloat`：
  /// 胶囊开关开 + 后台开关开 + 真在播 + 无错误 + 悬浮窗权限。权限拿不到
  /// 时静默跳过（诚实降级：通知栏 + 锁屏媒体卡照常），不弹系统设置。
  Future<void> _maybeShowAudioCapsule() async {
    if (_closed ||
        _capsuleVisible ||
        _capsuleUnavailable ||
        _appActive ||
        _index < 0 ||
        _index >= _chapters.length) {
      return;
    }
    if (!AudioPreferences.instance.audioCapsule.value ||
        !AudioPreferences.instance.backgroundPlayback.value) {
      return;
    }
    if (!_wantPlay || _completed || _loading || _error != null) return;
    final player = _player;
    if (player == null || !player.playing) return;
    // 先占位：hidden 与 paused 会连着到，避免两次权限查询与两次 show。
    _capsuleVisible = true;
    final granted = await NativePlayer.canDrawOverlays();
    if (_closed || _appActive || !granted) {
      _capsuleVisible = false;
      if (!granted && !_closed && !_appActive) _capsuleUnavailable = true;
      return;
    }
    // 权限查询期间状态可能已变（通知栏暂停、切章）：按最新状态再判一次。
    if (!_wantPlay || _completed || _error != null) {
      _capsuleVisible = false;
      return;
    }
    await NativePlayer.showAudioCapsule(
      title: _title,
      episode: _chapters[_index].title,
      coverUrl: _cover,
      playing: true,
    );
  }

  void _hideAudioCapsule() {
    if (!_capsuleVisible) return;
    _capsuleVisible = false;
    unawaited(NativePlayer.hideAudioCapsule());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_closed) return;
    _appActive = state == AppLifecycleState.resumed;
    if (!_appActive) {
      // 切换到后台或锁屏时立即持久化当前进度，防止后续被系统杀后台导致进度丢失。
      unawaited(_persistProgress());
      // 若后台听书开关关闭，切后台自动暂停播放并移除前台通知。
      if (!AudioPreferences.instance.backgroundPlayback.value) {
        unawaited(_pauseForOtherMedia());
        unawaited(NativePlayer.stopListenForeground());
      } else if (_advanceRemaining != null) {
        // 倒计时窗口里切走：后台没有取消界面，别把连播押在 Dart
        // 定时器上（容器冻结进程就走不完），立即无缝开下一章。
        _advanceToNextChapter(this);
      } else if (_completed && !_suspendedForOtherMedia) {
        // 章已播完待连播却没在倒计时（被挂起暂停顺带取消等）：切
        // 后台前立即补接，不把停在章末的状态带进后台。
        _maybeResumeAdvance(this, immediate: true);
      } else if (_wantPlay && !_completed) {
        // inactive 仍属前台过渡态，此时刷新前台服务还来得及；等 hidden/paused
        // 后再启动会被后台启动限制拒掉。切后台瞬间把保活服务钉死，不等
        // 下一次 playing 事件（缓冲中可能长时间没有）。
        _syncForeground();
      }
    }
    // 灵动岛胶囊：确认切后台（hidden/paused）才显示，回前台收起。
    // inactive 不做事：前台服务在播时已常驻，不存在视频悬浮窗那种
    // “后台启动前台服务被拒”的窗口，视图创建本身也很轻，不必预启动。
    if (state == AppLifecycleState.resumed) {
      _capsuleUnavailable = false;
      _hideAudioCapsule();
      // 后台冻结错过了章末连播（定时器没走完/倒计时被取消）：意图
      // 还在就立即补接下一章，不停在章末。用户取消过连播意图已清，
      // 不会被误拉起。
      if (_advanceRemaining != null) {
        _advanceToNextChapter(this);
      } else {
        _maybeResumeAdvance(this, immediate: true);
      }
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      unawaited(_maybeShowAudioCapsule());
    }
    _syncListenClock();
    if (!_closed) _update(() {});
  }

  Future<void> _openChapter(
    int index, {
    bool restoreHistory = false,
    Duration? position,
    ({int? paraIndex, int ordinal})? paragraph,
    double? fraction,
    String? toneId,
    bool autoplay = true,
    bool? completed,
    bool persistCurrent = true,
    bool autoNext = false,
  }) async {
    if (_closed || index < 0 || index >= _chapters.length) return;
    // 任何换章动作都意味着用户自己接管了，倒计时窗口必须作废。
    _cancelAdvanceCountdown(this);
    if (!autoNext) {
      _autoNextRetryTimer?.cancel();
      _autoNextRetryTimer = null;
      _autoNextIndex = null;
      _autoNextAttempts = 0;
    }
    final generation = ++_generation;
    ++_seekGeneration;
    _saveTimer?.cancel();
    _stallPosition = null;
    _stallTicks = 0;
    _listenTime.stop();
    if (persistCurrent) unawaited(_persistProgress());
    final released = _releasePlayer();
    _update(() {
      _index = index;
      _loading = true;
      _error = null;
      _completed = false;
      _position.value = position ?? Duration.zero;
      _duration = Duration.zero;
      _seekPreview.value = null;
      _subtitles = SubtitleTrack.empty;
      _subtitlesEstimated = false;
      _timeTrack = AudioTimeTrack.empty;
      _timeTrackReady = false;
      _wantPlay =
          autoplay &&
          (_appActive || AudioPreferences.instance.backgroundPlayback.value);
    });
    _publishReadAlong();
    _publishMoreState();
    // 取流/建播放器之前先把前台保活服务拉起来：加载期间切后台时进程已有
    // 前台身份，不会在 FGS 还没启动时就被冻结、之后又因后台启动限制起不来。
    if (_wantPlay) _syncForeground();
    unawaited(_loadExcerpt(_chapters[index].itemId));
    NativePlayer? candidate;
    try {
      // 首章取流不等音色设置走完：_prepareSettings 里真正慢的是
      // 音色列表（8 秒封顶）与装饰请求（符合条件时再等 3 秒），
      // 而取流只认音色。候选音色在设置回来前就已确定——显式 toneId
      // > 请求的初始音色 > 本地历史已存音色 > 当前音色，历史是
      // 磁盘读、不走网络。先按候选音色取流（只在真实网络取流时；
      // 注入 loader 要求精确调用，不推测、不乘不并），设置回来
      // 音色没变就直接用这一份，变了就丢弃重取：取流地址按音色
      // 分键缓存，旧音色结果不会污染新音色，只多一次上游请求。
      // 直接提前取流会取到旧音色地址的担心不存在——用不上的
      // 那份永远不会进播放器。
      Map<String, dynamic>? saved;
      if (restoreHistory) {
        try {
          saved = await _history.load(_bookId);
        } catch (_) {
          // Listening can still start when local storage is unavailable.
        }
      }
      final itemId = _chapters[index].itemId;
      String? savedTone;
      final rawSavedTone = saved?['toneId'];
      if (rawSavedTone is String && rawSavedTone.trim().isNotEmpty) {
        savedTone = rawSavedTone.trim();
      }
      final initialTone = request.initialToneId?.trim();
      final candidateTone = toneId ??
          (initialTone != null && initialTone.isNotEmpty
              ? initialTone
              : null) ??
          savedTone ??
          _toneId;
      if (toneId != null) _toneId = toneId;
      _skipOutroFired = false;
      _toneSwitchedForChapter = false;
      final bool speculate = request.sourceLoader == null;
      if (speculate) _toneId = candidateTone;
      final Future<AudioSource>? speculativeSource = speculate
          ? _loadSourceWithRetry(itemId)
          : null;
      if (speculativeSource != null) {
        // 无论后面用不用这一份，先挂一个吞错的监听，避免丢弃时
        // 变成未处理异步错误；真正 await 时错误仍会原样抛出。
        unawaited(speculativeSource.then((_) {}, onError: (_) {}));
      }
      await _settingsReady;
      if (!_current(generation)) return;
      final sameChapter = resumeAudioChapterIndex(saved, _chapters) == index;
      final resume =
          position ??
          (sameChapter ? _savedDuration(saved?['position']) : Duration.zero);
      final savedDuration = sameChapter
          ? _savedDuration(saved?['duration'])
          : Duration.zero;
      // A position handed in from outside is a deliberate start point, not a
      // resume: the chapter's saved "played to the end" state must not turn it
      // into a replay-from-zero or a skip to the next chapter.
      // A start position handed in from outside is a deliberate new start, not
      // a resume: a chapter saved as "played to the end" must not turn it into
      // a replay-from-zero on the next play tap, nor skip to the next chapter.
      final wasCompleted =
          completed ??
          (position == null && sameChapter && saved?['completed'] == true);
      final AudioSource source;
      if (speculativeSource != null && _toneId == candidateTone) {
        source = await speculativeSource;
      } else {
        source = await _loadSourceWithRetry(itemId);
      }
      if (!_current(generation)) return;
      final uri = Uri.tryParse(source.url);
      // 离线命中给的是 `file://<path>`：本地文件桥不经 HTTP，没有 host。
      final isLocalFile = uri != null && uri.scheme == 'file';
      if (source.itemId != itemId ||
          uri == null ||
          !(isLocalFile || const ['https', 'http'].contains(uri.scheme)) ||
          (!isLocalFile && uri.host.isEmpty)) {
        throw const FormatException('Invalid audio source');
      }
      await released;
      if (!_current(generation)) return;
      final player = candidate =
          request.playerFactory?.call() ??
          NativePlayer(audioOnly: true, listening: true);
      _player = player;
      await player.create(source.url, source.keyHex);
      if (!_current(generation, player)) {
        await player.dispose();
        return;
      }
      if (player.lastError case final Object error) throw error;
      _subscribe(player, generation);
      await player.setRate(_rate);
      if (!_current(generation, player)) return;
      final duration = player.duration > Duration.zero
          ? player.duration
          : (source.duration ?? Duration.zero) > Duration.zero
          ? source.duration!
          : savedDuration;
      // 跳过片头只对「从头开始」生效：带进来的 resume 位置是用户的真实进度，
      // 不能再被片头跳点覆盖。这里同步读缓存，不 await 读盘。
      _skipPoints = AudioSkipPoints(
        introSeconds: AudioPreferences.instance.skipIntroSeconds(_bookId),
        outroSeconds: AudioPreferences.instance.skipOutroSeconds(_bookId),
      );
      final introSeek = resume <= Duration.zero
          ? _skipPoints.introSeek(duration)
          : null;
      // 段落锚定（从本段听/从本页播放，正文没有 `<span start_time>` 的章）：
      // 阅读页算不出毫秒，把段落交给这里，用本章 /timepoints 换算起播点。
      // 拉到的轨直接喂给朗读高亮，下面的高亮刷新就不必重复请求。换算失败
      // 保持外部传入的位置（阅读页会传 Duration.zero = 从章首开始），绝不
      // 回退到历史进度——锚定请求要的正是"这一段"，不是"上次听到的地方"。
      var timeTrackReady = false;
      Duration? anchorPosition;
      if (paragraph != null && paragraph.ordinal >= 0) {
        try {
          final track = await _loadTimePoints(itemId, source.toneId).timeout(
            const Duration(seconds: 8),
          );
          if (!_current(generation)) return;
          _timeTrack = track;
          _timeTrackReady = true;
          timeTrackReady = true;
          final ms = startMsForParagraph(
            track,
            paraIndex: paragraph.paraIndex,
            ordinal: paragraph.ordinal,
          );
          if (ms != null) anchorPosition = Duration(milliseconds: ms);
        } catch (_) {
          // 没有映射不是错误：这本书没生成过时间轴，或请求超时。
        }
      }
      final restoredPosition =
          anchorPosition ??
          _estimatedFromFraction(fraction, duration) ??
          introSeek ??
          _boundedPosition(resume, duration);
      if (restoredPosition > Duration.zero) {
        await player.seek(restoredPosition);
        if (!_current(generation, player)) return;
      }
      _update(() {
        _activeIndex = index;
        _toneId = source.toneId;
        _duration = duration;
        _position.value = _boundedPosition(player.position, duration);
        _completed = wasCompleted;
        if (wasCompleted) _wantPlay = false;
        _loading = false;
      });
      _publishReadAlong();
      _publishMoreState();
      // Subtitles are decoration: they arrive whenever the book has generated
      // speech text and are ignored otherwise.
      unawaited(_refreshSubtitles(generation, itemId, source.toneId));
      // 同步映射决定阅读页的朗读高亮；与字幕同时拉取，两个请求互不依赖。
      // 段落锚定已经拉过并且命中时跳过，避免同一章重复请求。
      if (!timeTrackReady) {
        unawaited(_refreshTimePoints(generation, itemId, source.toneId));
      } else {
        _publishListeningSession(playing: _player?.playing ?? false);
      }
      if (_wantPlay) await _play(player, generation);
      if (!_current(generation, player)) return;
      if (_autoNextIndex == index) {
        _autoNextIndex = null;
        _autoNextAttempts = 0;
      }
      _syncForeground();
      _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (_closed || !identical(player, _player)) return;
        if (player.playing) unawaited(_persistProgress());
        // 每 5 秒回一次真实位置：系统进度条靠外推前进，缓冲/卡顿时会跑偏。
        // 缓冲中也要心跳刷新保活：旧逻辑只在 playing 时同步，息屏缓冲一久
        // 前台服务/唤醒锁无人续命，系统回收后就自动停播。
        if (_wantPlay && (!_completed || _advanceRemaining != null)) {
          _syncForeground();
        }
        // 连播空窗心跳补接：倒计时被取消/错过而意图还在时，心跳把
        // 下一章接上（挂起中不抢，等对方停下走恢复路）。
        if (_completed && !_suspendedForOtherMedia) {
          _maybeResumeAdvance(this);
        }
        // 非自愿暂停看门狗（锁屏黑屏自动暂停）：音频焦点被容器/系统
        // 永久抢走、噪音广播等会让 ExoPlayer 自己暂停，Dart 的
        // wantPlay 仍是真、旧心跳只刷保活不重播，于是锁屏一直停在
        // 暂停。用户真暂停/睡眠定时都会先清 wantPlay，所以这里只要
        // 意图还在、没在加载缓冲没出错、播放器却停着，就重新 play
        // 把焦点与播放一起夺回；来电期间焦点申请会被系统挡下，
        // 挂断后下一拍心跳自动续上，不与通话抢声。
        if (_wantPlay &&
            !_suspendedForOtherMedia &&
            !_completed &&
            !_loading &&
            _error == null &&
            player.isCreated &&
            !player.playing &&
            !player.buffering) {
          unawaited(_play(player, _generation));
        }
        // 缓冲卡死自愈（锁屏黑屏听着听着就停止）：buffering 中或
        // 声称在播、位置却连续 30 秒不动，是连接半开/原生读阻塞，
        // 不会自己好、也不会报错。清取流缓存按当前位重开本章，
        // 走与后台断流同一条退避重试路，保活不断。真暂停/挂起/
        // 加载/出错/章末都不进这里；位置一动就清零重数。
        final stallEligible =
            _wantPlay &&
            !_suspendedForOtherMedia &&
            !_completed &&
            !_loading &&
            _error == null &&
            player.isCreated &&
            (player.buffering || player.playing);
        if (!stallEligible) {
          _stallPosition = null;
          _stallTicks = 0;
        } else {
          final pos = player.position;
          final last = _stallPosition;
          if (last == null ||
              pos > last + const Duration(seconds: 1) ||
              pos < last) {
            _stallPosition = pos;
            _stallTicks = 0;
          } else if (++_stallTicks >= 6) {
            _stallPosition = null;
            _stallTicks = 0;
            _scheduleBackgroundRetry(pos);
          }
        }
      });
      _syncListenClock();
    } catch (error) {
      if (_current(generation)) {
        _fail(error, generation);
      } else {
        await candidate?.dispose();
      }
    }
  }

  /// Fetches one chapter's audio source.
  ///
  /// The backend picks a pooled device per upstream request, so a dropped
  /// connection or a 5xx can hit a single draw; only those transient failures
  /// are retried (see [isTransientNetworkFailure]). An injected loader is
  /// exact and is never multiplied.
  ///
  /// A pure-TTS book has no default voice: the playinfo endpoint answers
  /// NO_THIS_TONE for tone 0, so the first selectable voice is retried once.
  Future<AudioSource> _loadSourceWithRetry(String itemId) async {
    // 已下载的章节直接命中本地文件：离线可播，在线也不重复拉流。本地命中
    // 排在注入 loader 之前，测试才能覆盖「离线优先」这条真实顺序。
    final local = await _localSource(itemId, _toneId);
    if (local != null) return local;
    final loader = request.sourceLoader;
    if (loader != null) {
      return loader(
        itemId,
        toneId: _toneId,
      ).timeout(request.sourceLoadTimeout);
    }
    final cacheKey = '$itemId|$_toneId';
    final cached = _audioSourceCache[cacheKey];
    if (cached != null) return cached;
    // 在途去重：_syncListenClock 每 5 秒 tick 都可能再触发预取，
    // 没进缓存前重复调用会把同一章的 playinfo 再发一遍；在途的
    // 直接并进同一个 Future。注入 loader 与本地命中在上面已返回，
    // 不参与去重（注入 loader 要求精确调用、不乘不并）。
    final pending = _pendingSources[cacheKey];
    if (pending != null) return pending;
    final future = _fetchAndCacheSource(itemId, _toneId, cacheKey);
    _pendingSources[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_pendingSources[cacheKey], future)) {
        _pendingSources.remove(cacheKey);
      }
    }
  }

  /// 取流网络段（供 [_loadSourceWithRetry] 去重后调用）：只这一段
  /// 发请求、写缓存；调用方保证同键同一时间只有一个实例在跑。
  Future<AudioSource> _fetchAndCacheSource(
    String itemId,
    String toneId,
    String cacheKey,
  ) async {
    AudioSource result;
    try {
      result = await _fetchSource(itemId, toneId);
    } on ApiException catch (error) {
      if (toneId != '0' ||
          !error.message.contains('NO_THIS_TONE') ||
          !_current(_generation)) {
        rethrow;
      }
      final fallback = _firstSelectableTone();
      if (fallback == null) rethrow;
      // 只给当前章记换音色：预取下章时也可能走到这条回退，
      // 之前无条件置位会让当前章的错误文案误带「已为你换用」。
      if (_chapters.isNotEmpty &&
          _index >= 0 &&
          _index < _chapters.length &&
          _chapters[_index].itemId == itemId) {
        _toneSwitchedForChapter = true;
      }
      final tone = fallback;
      result = await _fetchSource(itemId, tone);
    }
    _audioSourceCache[cacheKey] = result;
    while (_audioSourceCache.length > 10) {
      _audioSourceCache.remove(_audioSourceCache.keys.first);
    }
    return result;
  }

  /// 默认音色与换音色回退共用同一套重试策略。每次尝试最多等 30 秒；超时、
  /// 404/403 和业务错误码（NO_THIS_TONE、审核失败）再试也是同一个结果，
  /// 只有网络中断、HTTP 408/429/5xx 值得再来一次——否则一次失败最坏要拖
  /// 近三分钟才告诉用户。
  Future<AudioSource> _fetchSource(String itemId, String toneId) =>
      retryTransient(
        () => ApiClient.instance
            .audioSource(itemId, bookId: _bookId, toneId: toneId)
            .timeout(const Duration(seconds: 30)),
        shouldRetry: isTransientNetworkFailure,
      );

  /// 离线命中：当前音色下这一章已下载完成时直接用本地文件。
  ///
  /// 记录箱没就绪、记录不存在，或文件被外部删掉，都只意味着「这次不能
  /// 离线」，一律返回 null 让调用方继续走在线取流。
  Future<AudioSource?> _localSource(String itemId, String toneId) async {
    final store = request.downloadStore ?? HiveAudioDownloadStore.instance;
    if (!store.isReady) return null;
    try {
      final cached = await store.chapter(itemId, toneId: toneId);
      // itemId 跨书可能撞号：离线记录属于别的书时不能拿来播（上游 e3d964b3）。
      if (cached == null || cached.bookId != _bookId) return null;
      // 用同步探测：这一层会在 widget 测试的 fake-async 区域里跑，真异步
      // 文件 I/O 在那里永不完成（CRIT-014 同源）。
      if (!File(cached.filePath).existsSync()) return null;
      return cached.toSource();
    } catch (_) {
      return null;
    }
  }

  /// First non-default voice the page knows, for books without a default one.
  String? _firstSelectableTone() {
    for (final tone in _extras.tones.ttsTones) {
      if (tone.id.trim().isNotEmpty) return tone.id;
    }
    for (final tone in _extras.tones.narratorTones) {
      if (tone.id.trim().isNotEmpty) return tone.id;
    }
    for (final voice in _voices) {
      if (voice.id != '0' && voice.id.trim().isNotEmpty) return voice.id;
    }
    return null;
  }

  /// Loads the 边听边读 track for a chapter and publishes it if the chapter is
  /// still the active one.
  Future<void> _refreshSubtitles(
    int generation,
    String itemId,
    String toneId,
  ) async {
    try {
      var track = await _loadSubtitles(itemId, toneId);
      var estimated = false;
      if (track.isEmpty) {
        // 官方只显示服务端文稿；这里给没有文稿的书补一条估算轨，
        // 用正文 + `/timepoints` 反推（见 audio_subtitle_synth.dart）。
        final synth = await _synthesizeSubtitles(this, itemId);
        if (synth != null && synth.isNotEmpty) {
          track = synth;
          estimated = true;
        }
      }
      if (!_current(generation)) return;
      _subtitles = track;
      _subtitlesEstimated = estimated;
      _publishReadAlong();
    } catch (_) {
      // Optional timeline failures must not escape the unawaited request or
      // interrupt playback. The chapter was already reset to an empty track.
    }
  }

  /// Loads the 听书 → 正文 mapping for a chapter and publishes it if the
  /// chapter is still the active one.
  Future<void> _refreshTimePoints(
    int generation,
    String itemId,
    String toneId,
  ) async {
    try {
      final track = await _loadTimePoints(itemId, toneId);
      if (!_current(generation)) return;
      _timeTrack = track;
    } catch (_) {
      // 没有映射不是错误：这本书没生成过时间轴，或者章节文本已变化。保留
      // 上一次的空值，阅读页就不高亮。
      if (!_current(generation)) return;
    }
    // 无论有没有时间轴，这一章的请求都已经有结果了：页面据此决定是继续等
    // 还是永久藏掉依赖时间轴的入口。
    _timeTrackReady = true;
    // The chapter may already be playing: publish once so the page snapshot
    // carries the new timeline without waiting for the next position tick.
    _publishReadAlong();
    _publishListeningSession(playing: _player?.playing ?? false);
  }

  void _publishReadAlong() {
    if (_closed || _index < 0 || _index >= _chapters.length) return;
    final preview = _seekPreview.value;
    _readAlong.value = (
      chapterTitle: _chapters[_index].title,
      track: _subtitles,
      duration: _duration,
      position: preview == null
          ? _position.value
          : Duration(milliseconds: preview.round()),
      // 章节时间轴：订阅者据此把音频位置映射到原著正文。没有时间轴时
      // `timeTrackReady` 仍会变成 true，好让页面区分「还没拉到」和「没有」。
      timeTrackReady: _timeTrackReady,
      textItemId: _timeTrack.textItemId,
      novelItemId: _timeTrack.novelItemId,
      novelChapterTitle: _timeTrack.novelChapterTitle,
    );
  }

  void _publishMoreState() {
    if (_closed) return;
    _moreState.value = (
      loading: _loading,
      autoAdvance: _autoAdvance,
      sleepMinutes: _sleepRemaining?.inMinutes,
      sleepAtChapterEnd: _sleepAtChapterEnd,
    );
  }

  static Duration _savedDuration(Object? value) {
    if (value is! num || !value.isFinite || value <= 0) return Duration.zero;
    final milliseconds = value * 1000;
    if (!milliseconds.isFinite || milliseconds >= 0x7fffffffffffffff) {
      return Duration.zero;
    }
    return Duration(milliseconds: milliseconds.round());
  }

  /// Publishes the current narration state so an open reader can follow the
  /// playback (听书跟随翻页).
  void _publishListeningSession({bool playing = true}) {
    if (_index < 0 || _index >= _chapters.length) return;
    final chapter = _chapters[_index];
    final position = _boundedPosition(
      _player?.position ?? _position.value,
      _duration,
    );
    final cueIndex = _subtitles.indexAt(position);
    ListeningSession.instance.update(
      bookId: _bookId,
      chapterId: chapter.itemId,
      chapterTitle: chapter.title,
      position: position,
      duration: _duration,
      playing: playing && !_completed,
      // 当前音色：阅读页「从本页播放」要沿用它重新起播。
      toneId: _toneId,
      // 音频朗读没有 TTS 那种字符范围回调，只能把字幕里当前这句报上去，
      // 由阅读页自己到正文里找位置（见 reader_page 的 _locateCue）。
      cue: cueIndex < 0 ? null : _subtitles.cues[cueIndex].text,
      // 这句读到什么时候结束：下一句的起点。阅读页据此决定翻不翻页。
      cueEndsAtMs: cueIndex < 0 ? null : _subtitles.endMsAt(cueIndex),
      // 整条字幕轨换个引用就行，阅读页据此建索引；同一个对象不会触发通知。
      subtitles: _subtitles,
      // 官方通道：当前毫秒正在读的「第几段第几个字」。有它时高亮不用猜。
      audioParaRange: _paraRangeAt(position),
      // 真人讲书的阅读页别名：音频书/章节 id → 原著书/章节 id。阅读页据此
      // 继续匹配会话；没有时间轴映射时章节别名为空，阅读页退回不匹配。
      novelBookId: _linkedNovelBookId,
      novelChapterId: _linkedNovelChapterId.isEmpty
          ? null
          : _linkedNovelChapterId,
    );
  }

  /// The text range the backend says is spoken at [position], or null.
  ///
  /// Title points are dropped: the reader's title block is not a paragraph the
  /// backend numbers, so a title range would land on the wrong text.
  ({
    int startPara,
    int startOff,
    int endPara,
    int endOff,
    int? elemIndex,
    int? elemOff,
  })?
  _paraRangeAt(Duration position) {
    final point = _timeTrack.pointAt(position);
    if (point == null || !point.isBody) return null;
    // positionV2 narrows the start to one inline `<blk>`; it is optional, and
    // the reader falls back to the paragraph offset when the chapter did not
    // record element boundaries.
    final hasElement = point.hasElementCoordinate;
    return (
      startPara: point.startPara,
      startOff: point.startParaOff,
      endPara: point.endPara,
      endOff: point.endParaOff,
      elemIndex: hasElement ? point.startElementIndex : null,
      elemOff: hasElement ? point.startElementOffset : null,
    );
  }

  static Duration _boundedPosition(Duration position, Duration duration) {
    if (position < Duration.zero) return Duration.zero;
    return duration > Duration.zero && position > duration
        ? duration
        : position;
  }

  /// 段落锚点查不到时间轴时，按正文读进度折算起播位置。
  ///
  /// [fraction] 是阅读页给的比例（该段在本章正文里的字符位置 / 全章字数）。
  /// 折算假设音频平均语速，误差随章节长度增长；它的价值不在精度，而在
  /// **不落到章首** —— 精确时间轴拿不到时，「差几十秒」远好于「整章重播」。
  /// 时长未知（源没报 duration）或比例无效时返回 null，交给原有回落链。
  static Duration? _estimatedFromFraction(double? fraction, Duration duration) {
    if (fraction == null || !fraction.isFinite) return null;
    if (duration <= Duration.zero) return null;
    final clamped = fraction <= 0
        ? 0.0
        : (fraction >= 1 ? 1.0 : fraction);
    if (clamped <= 0) return null;
    return _boundedPosition(
      Duration(milliseconds: (duration.inMilliseconds * clamped).round()),
      duration,
    );
  }

  void _subscribe(NativePlayer player, int generation) {
    _subscriptions.addAll([
      player.positionStream.listen((position) {
        if (!_current(generation, player)) return;
        // Notifier-only: the 5Hz tick rebuilds the progress row, not the page.
        _position.value = _boundedPosition(position, _duration);
        _publishReadAlong();
        // 场景音效逐句跟随：当前字幕句号+播放比例报混音器，
        // 播到哪句切哪类环境声、拟声句叠一次性音效。无时间线
        // 登记的书（番茄原生等）混音器内直接跳过。
        if (_index >= 0 && _index < _chapters.length) {
          SceneAmbienceMixer.instance.syncScenePosition(
            _chapters[_index].itemId,
            cueIndex: _subtitles.indexAt(_position.value),
            fraction: _duration.inMilliseconds > 0
                ? _position.value.inMilliseconds / _duration.inMilliseconds
                : 0,
          );
        }
        // 片尾跳过：进入尾部区间就按「本章播完」处理，复用同一条完成路径，
        // 用 _skipOutroFired 挡住重复触发。
        if (!_completed &&
            !_skipOutroFired &&
            _skipPoints.atOutro(_position.value, _duration)) {
          _skipOutroFired = true;
          _handleChapterCompleted(this, player, generation);
        }
        // Publish the REAL playing state: a paused seek also fires this
        // stream, and publishing playing=true would yank the reader back to
        // the narrated page while paused.
        _publishListeningSession(playing: player.playing);
      }),
      player.durationStream.listen((duration) {
        if (!_current(generation, player) || duration <= Duration.zero) return;
        _update(() {
          _duration = duration;
          _position.value = _boundedPosition(_position.value, duration);
        });
        _publishReadAlong();
        // 总时长是系统媒体卡片两侧时间的来源，一拿到就得同步一次。
        _syncForeground();
      }),
      player.playingStream.listen((playing) {
        if (!_current(generation, player)) return;
        // Creation acknowledges prepare(), and API duration can be known
        // before the CDN is readable. Keep the last successful chapter until
        // this candidate actually starts foreground playback.
        if (playing && _wantPlay) _backgroundRetryCount = 0;
        if (playing && !_hasPlayed && _activeIndex == _index && _wantPlay) {
          _hasPlayed = true;
          unawaited(_persistProgress());
        }
        _syncListenClock();
        _syncForeground();
        _publishListeningSession(playing: playing && _wantPlay);
        _update(() {});
      }),
      player.bufferingStream.listen((_) {
        if (!_current(generation, player)) return;
        _syncListenClock();
        _update(() {});
      }),
      player.completedStream.listen((completed) {
        if (!_current(generation, player) ||
            _activeIndex != _index ||
            !completed) {
          return;
        }
        _handleChapterCompleted(this, player, generation);
      }),
      player.errorStream.listen((error) => _fail(error, generation)),
    ]);
  }

  void _syncListenClock() {
    final player = _player;
    if (_wantPlay &&
        !_completed &&
        !_loading &&
        _error == null &&
        player != null &&
        player.playing &&
        !player.buffering) {
      _listenTime.start();
    } else {
      _listenTime.stop();
    }
    // 预取不等起播：本章还在缓冲时就把后 2 章的取流地址先取回来，
    // 之前要求 playing 且 !buffering，缓冲久时预取根本不启动。
    if (_wantPlay && !_loading && _error == null && player != null) {
      _prefetchNextAudioChapter();
    }
  }

  Future<void> _persistProgress() {
    final player = _player;
    final index = _activeIndex;
    if (player == null || index == null || !_hasPlayed) {
      return Future<void>.value();
    }
    // 在播心跳落重启恢复标记（与进度同拍）：进程被杀后冷
    // 启动靠它自动回听书页续播，不再丢回首页。暂停/关闭/
    // 出错/听完都清标记，正常停下不触发自动恢复。
    if (_wantPlay && player.playing && !_completed) {
      unawaited(ListeningRestoreStore.instance.markPlaying(_bookId));
    }
    final duration = player.duration > Duration.zero
        ? player.duration
        : _duration;
    final position = _boundedPosition(player.position, duration);
    final seconds =
        _listenTime.elapsedMicroseconds / Duration.microsecondsPerSecond;
    _listenTime.reset();
    return _history.save({
      'id': _bookId,
      'bookId': _bookId,
      'kind': 'audio',
      'title': _title,
      'cover': _cover,
      'chapterId': _chapters[index].itemId,
      'episodeId': _chapters[index].itemId,
      'episode': index,
      // Lets the cold-start capsule show whole-book progress.
      'chapterCount': _chapters.length,
      'position': position.inMilliseconds / 1000,
      'duration': duration.inMilliseconds / 1000,
      'maxScroll': duration.inMilliseconds / 1000,
      'progress': duration > Duration.zero
          ? position.inMilliseconds / duration.inMilliseconds
          : 0.0,
      'toneId': _toneId,
      'rate': _rate,
      'autoAdvance': _autoAdvance,
      'inShelf': _inShelf,
      'completed': _completed,
      'time': DateTime.now().millisecondsSinceEpoch,
    }, listenedSeconds: seconds);
  }

  Future<void> _releasePlayer() {
    final player = _player;
    _player = null;
    _activeIndex = null;
    _hasPlayed = false;
    final cancellations = [
      for (final sub in _subscriptions) sub.cancel().catchError((Object _) {}),
    ];
    _subscriptions.clear();
    _releases = _releases.then((_) async {
      await Future.wait(cancellations);
      if (player == null) return;
      try {
        if (player.isCreated) await player.pause();
      } catch (_) {
        // Release still has to run if the platform cannot acknowledge pause.
      }
      try {
        await player.dispose();
      } catch (_) {
        // The Flutter engine may already be shutting down.
      }
    });
    return _releases;
  }

  /// 后台断流/缓冲卡死共用的自愈重开：清可能已过期的取流缓存，
  /// 退避后按 [position] 重开本章；保活全程报播放中钉住唤醒锁。
  /// 不设次数上限、退避封顶 60 秒——锁屏断网几分钟回来还要能
  /// 自己续上，用户暂停/关闭会清 wantPlay 并取消定时器。
  void _scheduleBackgroundRetry(Duration position) {
    if (_closed ||
        !_wantPlay ||
        _completed ||
        _index < 0 ||
        _index >= _chapters.length) {
      return;
    }
    _backgroundRetryCount++;
    final retryIndex = _index;
    _audioSourceCache.remove('${_chapters[retryIndex].itemId}|$_toneId');
    _update(() {
      _loading = true;
      _error = null;
    });
    _syncForeground();
    _backgroundRetryTimer?.cancel();
    final backoffSeconds = _backgroundRetryCount * 5 > 60
        ? 60
        : _backgroundRetryCount * 5;
    _backgroundRetryTimer = Timer(Duration(seconds: backoffSeconds), () {
      if (_closed || !_wantPlay) return;
      unawaited(
        _openChapter(retryIndex, position: position, persistCurrent: false),
      );
    });
  }

  void _fail(Object error, int generation) {
    if (!_current(generation)) return;
    // 自动连播失败自愈（上游 autonext_retry）：下一章多半命中预取时
    // 缓存的签名链，停顿久了链已过期，或取流瞬时失败。丢弃本章及
    // 其后预取缓存（同一批预取、一起过期），退避重开本章，最多 2 次；
    // 前后台都走——连播是用户没在看的操作，失败上屏等于自动停播。
    if (_autoNextIndex == _index &&
        _autoNextAttempts < 2 &&
        _wantPlay &&
        !_completed &&
        _index >= 0 &&
        _index < _chapters.length) {
      _autoNextAttempts++;
      final retryIndex = _index;
      for (
        var i = retryIndex;
        i < _chapters.length && i <= retryIndex + 2;
        i++
      ) {
        _audioSourceCache.remove('${_chapters[i].itemId}|$_toneId');
      }
      _update(() {
        _loading = true;
        _error = null;
      });
      _syncForeground();
      _autoNextRetryTimer?.cancel();
      _autoNextRetryTimer = Timer(Duration(seconds: _autoNextAttempts), () {
        if (_closed || !_wantPlay || _autoNextIndex != retryIndex) return;
        unawaited(
          _openChapter(retryIndex, persistCurrent: false, autoNext: true),
        );
      });
      return;
    }
    _autoNextIndex = null;
    _autoNextAttempts = 0;
    // 后台瞬时断流自愈：息屏后网络/CPU 休眠常让播放器报一次 IO 错误，
    // 旧逻辑直接判死、停前台服务、释放播放器，用户回来只见自动停播。
    // 后台且用户还想听时保留保活服务，按退避重开本章续播（清掉可能已
    // 过期的取流缓存）；前台错误照旧上屏，不掩盖真问题。重试不设
    // 次数上限：锁屏一久网络可能断几分钟，旧口径 5 次耗尽就停服务
    // 清意图，正是「听着听着就停止」；退避封顶 60 秒一直重试到
    // 网络回来或用户自己暂停/关闭。
    if (!_appActive &&
        _wantPlay &&
        !_completed &&
        AudioPreferences.instance.backgroundPlayback.value &&
        _index >= 0 &&
        _index < _chapters.length) {
      _scheduleBackgroundRetry(_position.value);
      return;
    }
    ListeningSession.instance.clear();
    unawaited(ListeningRestoreStore.instance.clear());
    unawaited(NativePlayer.stopListenForeground());
    ++_generation;
    _saveTimer?.cancel();
    _listenTime.stop();
    unawaited(_persistProgress());
    unawaited(_releasePlayer());
    _update(() {
      _loading = false;
      _wantPlay = false;
      // Signed URLs and backend response bodies must not appear in the UI.
      // 官方对「音色下架 / 章节审核中」有专门文案（ug / uj），能识别就用它，
      // 识别不到才回落到通用提示。
      _error =
          audioPlayErrorMessage(error, switchedTone: _toneSwitchedForChapter) ??
          (error is TimeoutException
              ? '加载超时，请检查网络后重试。'
              // 官方 `f4` = 「播放出错，请稍后重试」。
              : '播放出错，请稍后重试');
    });
    _publishMoreState();
  }

  Future<void> _play(NativePlayer player, int generation) async {
    if (!_current(generation, player) ||
        !_wantPlay ||
        _suspendedForOtherMedia) {
      return;
    }
    if (!_appActive && !AudioPreferences.instance.backgroundPlayback.value) {
      await _pauseForOtherMedia();
      return;
    }
    await player.play();
    if (!_current(generation, player)) return;
    if (!_wantPlay) await player.pause();
    // 场景音效跟随听书起播（开关/场景判定在混音器内）。
    unawaited(SceneAmbienceMixer.instance.syncPlaying(_wantPlay));
    if (!_current(generation, player)) return;
    _syncListenClock();
    _syncForeground();
    _update(() {});
  }

  Future<void> _pause(NativePlayer player, int generation) async {
    unawaited(SceneAmbienceMixer.instance.syncPlaying(false));
    unawaited(ListeningRestoreStore.instance.clear());
    _cancelAdvanceCountdown(this);
    _publishListeningSession(playing: false);
    try {
      await player.pause();
      if (_current(generation, player)) {
        await _persistProgress();
        _syncForeground();
      }
    } catch (error) {
      _fail(error, generation);
    }
  }

  Future<void> _togglePlayback() async {
    final player = _player;
    if (!_ready || player == null) return;
    final generation = _generation;
    if (_wantPlay) {
      // 挂起中按暂停是真暂停：清挂起标记，对方停下后不再自动续播。
      _suspendedForOtherMedia = false;
      _update(() => _wantPlay = false);
      _listenTime.stop();
      await _pause(player, generation);
      _syncForeground();
      return;
    }
    // A replay seek must remain cancellable by backgrounding or pausing.
    _suspendedForOtherMedia = false;
    _update(() => _wantPlay = true);
    try {
      if (_completed) {
        await player.seek(Duration.zero);
        if (!_current(generation, player)) return;
        _update(() {
          _position.value = Duration.zero;
          _completed = false;
        });
        _publishReadAlong();
      }
      await _play(player, generation);
      if (_current(generation, player)) {
        await _persistProgress();
        _syncForeground();
      }
    } catch (error) {
      _fail(error, generation);
    }
  }

  Future<void> _seekTo(Duration position) async {
    final player = _player;
    if (!_ready || player == null) return;
    final generation = _generation;
    final seekGeneration = ++_seekGeneration;
    final target = _boundedPosition(position, _duration);
    _seekPreview.value = target.inMilliseconds.toDouble();
    _publishReadAlong();
    try {
      await player.seek(target);
      if (!_current(generation, player) || seekGeneration != _seekGeneration) {
        return;
      }
      _update(() {
        _completed = false;
      });
      _seekPreview.value = null;
      _position.value = target;
      _publishReadAlong();
      await _persistProgress();
      _syncForeground();
    } catch (error) {
      _fail(error, generation);
    }
  }

  Future<void> _setRate(double rate) async {
    final player = _player;
    if (!_ready || player == null) return;
    final generation = _generation;
    // Carry the selected speed into a chapter opened before this reply.
    _update(() => _rate = rate);
    try {
      await player.setRate(rate);
      if (!_current(generation, player)) return;
      await _persistProgress();
      _syncForeground();
    } catch (error) {
      _fail(error, generation);
    }
  }

  /// Whether a voice can be selected for playback at all.
  ///
  /// A fixed recording needs an exact associated novel before its TTS voices
  /// can be offered. `0` is synthetic; narrator and offline IDs use other paths.
  bool _selectableTone(String toneId) {
    if (_ttsBookId == null) return false;
    final id = toneId.trim();
    if (id.isEmpty || id == '0') return false;
    if (_narratorTones.any((tone) => tone.id == id)) return false;
    if (_extras.tones.offlineTones.any((tone) => tone.id == id)) return false;
    return true;
  }

  /// TTS plays on the ebook's chapter IDs, even when the panel was opened
  /// from a fixed recording. Never send its tone to the recording's chapters.
  String? get _ttsBookId {
    if (!_extras.tones.hasFixedTone) return _bookId;
    final id = _extras.tones.relatedNovel?.id;
    return id != null && id.isNotEmpty && id != _bookId ? id : null;
  }

  List<AudioTone> get _ttsTones =>
      _ttsBookId == null ? const [] : _extras.tones.ttsTones;

  /// 这部剧/录音关联的原著书 id；书本身就是文本（智能朗读）时为 null。
  ///
  /// 「边听边读」打开的是这本原著，阅读页用的书 id 与章节 id 都和音频不是
  /// 一套。会话把它作为别名发布，阅读页才能继续匹配播放状态。
  String? get _linkedNovelBookId {
    final novel = _extras.tones.relatedNovel;
    if (novel == null) return null;
    final id = novel.id.trim();
    return id.isEmpty || id == _bookId ? null : id;
  }

  /// 当前集在时间轴上对应的原著章节 id；没有映射时为空。
  String get _linkedNovelChapterId => _timeTrack.novelItemId;

  List<AudioTone> get _narratorTones => _extras.tones.narratorTones;

  /// Current family, derived from the selected tone so the voice card always
  /// describe what is actually playing: `tts` (智能朗读) or `narrator` (真人讲书).
  ///
  /// A fixed recording starts on its narrator. Selecting intelligent reading
  /// opens the associated novel instead of relabeling the current recording.
  String get _mode =>
      _extras.tones.hasFixedTone ||
          _narratorTones.any((tone) => tone.id == _toneId)
      ? 'narrator'
      : 'tts';

  Future<void> _loadExcerpt(String itemId) async {
    final generation = ++_excerptGeneration;
    String? text;
    if (request.excerptLoader != null) {
      try {
        text = await request.excerptLoader!(itemId);
      } catch (_) {
        text = null;
      }
    } else if (!_offline) {
      try {
        final summary = await ApiClient.instance.chapterSummaries(_bookId, [
          itemId,
        ]);
        text = summary.forItem(itemId);
      } catch (_) {
        text = null;
      }
    }
    if (_closed || generation != _excerptGeneration) return;
    _update(() => _excerpt = text?.trim() ?? '');
  }

  bool get _offline =>
      request.sourceLoader != null ||
      request.voicesLoader != null ||
      request.playerFactory != null ||
      request.extrasLoader != null;

  /// 听书条目的归一化模型：本地收藏库同时服务书架页与这一页。
  MediaItem get _shelfItem => MediaItem(
    id: _bookId,
    title: _title,
    cover: _cover,
    author: '',
    badge: '',
    ep: _chapters.isEmpty ? '' : '${_chapters.length}',
    kind: 'audio',
  );

  /// 以 [ShelfStore] 为准；收藏库没起来时（例如纯离线测试环境）退回历史里的
  /// 旧 `inShelf` 字段。
  bool _resolveShelf(Map<String, dynamic>? saved) {
    final store = ShelfStore.instance;
    if (store.isReady) return store.containsItem(_shelfItem);
    return saved?['inShelf'] == true;
  }

  /// Stop playback before a route can open another native player. The restored
  /// route stays paused at its own position until the user explicitly plays.
  /// Note: .agents/notes/implemented/bug-fix/2026-09-17-reviewed-runtime-boundaries.md
  Future<_RoutePlayback?> _suspendForRoute(int generation) async {
    await _persistProgress();
    if (!_current(generation)) return null;
    final snapshot = (
      index: _index,
      position: _player?.position ?? _position.value,
      completed: _completed,
      autoplay: _wantPlay,
    );
    _update(() => _wantPlay = false);
    unawaited(ListeningRestoreStore.instance.clear());
    _publishListeningSession(playing: false);
    final suspendedGeneration = ++_generation;
    ++_seekGeneration;
    _saveTimer?.cancel();
    _listenTime.stop();
    await _releasePlayer();
    return _current(suspendedGeneration) ? snapshot : null;
  }

  Future<void> _restoreAfterRoute(_RoutePlayback? snapshot) async {
    if (_closed || snapshot == null) return;
    await _openChapter(
      snapshot.index,
      position: snapshot.position,
      autoplay: false,
      completed: snapshot.completed,
    );
  }

  Future<void> _switchBookVersion(
    String targetId, {
    required String title,
    required String cover,
    required String toneId,
  }) async {
    if (_closed ||
        _switchingVersion ||
        targetId.isEmpty ||
        targetId == _bookId) {
      return;
    }
    var generation = _generation;
    _update(() => _switchingVersion = true);
    try {
      final chapters = await (request.directoryLoader ?? _defaultDirectory)(
        targetId,
      ).timeout(const Duration(seconds: 20));
      if (!_current(generation)) return;
      if (chapters.isEmpty) throw const FormatException('所选声音版本暂无目录');
      final start = _chapters.isEmpty ? 0 : _narratorChapterIndex(chapters);
      await _persistProgress();
      if (!_current(generation)) return;
      generation = ++_generation;
      ++_seekGeneration;
      _saveTimer?.cancel();
      _listenTime.stop();
      await _releasePlayer();
      if (!_current(generation)) return;
      _update(() {
        _bookId = targetId;
        _title = title;
        _cover = cover;
        _chapters = List<Chapter>.unmodifiable(chapters);
        _index = start;
        _toneId = toneId;
        _extras = const AudioExtras();
        _excerpt = '';
        _error = null;
        _position.value = Duration.zero;
        _duration = Duration.zero;
        _subtitles = SubtitleTrack.empty;
        _subtitlesEstimated = false;
        _timeTrack = AudioTimeTrack.empty;
      });
      _settingsReady = _prepareSettings(forceToneId: toneId);
      await _openChapter(
        start,
        restoreHistory: true,
        toneId: toneId,
        autoplay: _wantPlay,
        persistCurrent: false,
      );
    } finally {
      _update(() => _switchingVersion = false);
    }
  }

  /// `/api/directory` answers per volume, and the listening page wants one
  /// flat chapter list.
  Future<List<Chapter>> _defaultDirectory(String bookId) async {
    final volumes = await ApiClient.instance.directoryChapters(
      bookId,
      tab: '听书',
    );
    return [for (final volume in volumes) ...volume];
  }

  /// Index in [chapters] holding the same content as the chapter playing here.
  ///
  /// The two versions number the same text their own way (`第一章合着…` vs
  /// `001 合着…`), so the ordinal prefix is stripped before comparing; a
  /// version whose titles do not line up falls back to the same position.
  int _narratorChapterIndex(List<Chapter> chapters) {
    final want = _chapterCore(_chapters[_index].title);
    if (want.isNotEmpty) {
      for (var i = 0; i < chapters.length; i++) {
        if (_chapterCore(chapters[i].title) == want) return i;
      }
    }
    // Some versions drop the chapter title and only number the installments
    // (`麻衣风水师01` for `第1章 八鬼抬轿`), often with an extra teaser in
    // front (`麻衣风水师00片花`). A positional fallback would land on the
    // teaser there, so match the ordinal number first.
    final ordinal = _chapterOrdinal(_chapters[_index].title);
    if (ordinal != null) {
      for (var i = 0; i < chapters.length; i++) {
        if (_chapterOrdinal(chapters[i].title) == ordinal) return i;
      }
    }
    return _index < chapters.length ? _index : 0;
  }

  /// First number a chapter title carries: `第1章 …`, `001 …` and
  /// `麻衣风水师01` all yield `1`; a title without any number yields `null`.
  static int? _chapterOrdinal(String title) {
    final match = RegExp(r'\d+').firstMatch(title);
    return match == null ? null : int.tryParse(match.group(0)!);
  }

  /// `第一章合着，我是出生头子！？` / `001 合着，我是出生头子！？`
  /// both reduce to `合着，我是出生头子！？`.
  static String _chapterCore(String title) => title
      .trim()
      .replaceFirst(
        RegExp(
          r'^(?:第\s*[0-9零一二三四五六七八九十百千]+\s*[章节集回话]?|\d+)'
          r'\s*[、.，,：:·\-]?\s*',
        ),
        '',
      )
      .trim();

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    unawaited(SceneAmbienceMixer.instance.stop());
    _unregisterFairMemoryFlush?.call();
    _unregisterFairMemoryFlush = null;
    ++_generation;
    ++_seekGeneration;
    ++_settingsGeneration;
    _saveTimer?.cancel();
    _backgroundRetryTimer?.cancel();
    _extrasRetryTimer?.cancel();
    _autoNextRetryTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTimerTick?.cancel();
    _listenTime.stop();
    WidgetsBinding.instance.removeObserver(this);
    AudioPreferences.instance.backgroundPlayback.removeListener(
      _preferencesChanged,
    );
    AudioPreferences.instance.audioCapsule.removeListener(
      _capsulePreferenceChanged,
    );
    _hideAudioCapsule();
    NativePlayer.clearRemoteCommandHandler();
    ListeningSession.instance.clear();
    unawaited(ListeningRestoreStore.instance.clear());
    final saved = _persistProgress().catchError((Object _) {});
    final released = _releasePlayer();
    notifyListeners();
    // The foreground-service stop is best-effort: every other call site
    // fire-and-forgets it, and awaiting the platform reply here would block
    // session teardown forever if the platform never answers (engine
    // shutdown, or a widget test with no channel mock), which in turn
    // stalls the acquire queue waiting on close().
    unawaited(NativePlayer.stopListenForeground());
    await Future.wait([saved, released]);
    // Views/sheets may still be detaching during close; their listenables
    // remain readable until they release this controller for collection.
  }
}
