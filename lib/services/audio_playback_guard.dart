part of '../pages/audio_page.dart';

/// 应用睡眠定时档位。
///
/// 分钟档沿用原来的「到点暂停」；「听完本章」不挂计时器，只置一个标志，
/// 由 [_onChapterFinished] 在章末兑现。
void _applySleepTimerChoice(
  _AudioPlaybackController c,
  SleepTimerChoice? choice,
) {
  if (c._closed) return;
  c._sleepTimer?.cancel();
  c._sleepTimer = null;
  c._sleepTimerTick?.cancel();
  c._sleepTimerTick = null;

  final next = choice ?? const SleepTimerChoice.off();
  final atChapterEnd = next.endOfChapter;
  if (c._sleepAtChapterEnd != atChapterEnd) {
    c._sleepAtChapterEnd = atChapterEnd;
    unawaited(AudioPreferences.instance.setSleepAtChapterEnd(atChapterEnd));
  }

  final minutes = next.minutes;
  if (minutes == null) {
    c._update(() => c._sleepRemaining = null);
    c._publishMoreState();
    return;
  }

  c._update(() => c._sleepRemaining = Duration(minutes: minutes));
  c._publishMoreState();
  c._sleepTimer = Timer(Duration(minutes: minutes), () {
    c._sleepTimer = null;
    c._sleepTimerTick?.cancel();
    if (c._closed) return;
    c._update(() {
      c._sleepRemaining = null;
      c._wantPlay = false;
    });
    c._publishMoreState();
    final player = c._player;
    if (player != null && player.isCreated) {
      unawaited(c._pause(player, c._generation));
    }
  });
  _startSleepTicker(c);
}

/// 睡眠定时的秒级倒计时刷新。
void _startSleepTicker(_AudioPlaybackController c) {
  c._sleepTimerTick?.cancel();
  c._sleepTimerTick = Timer.periodic(const Duration(seconds: 1), (_) {
    final remaining = c._sleepRemaining;
    if (remaining == null || c._closed) return;
    final next = remaining - const Duration(seconds: 1);
    c._update(() => c._sleepRemaining = next > Duration.zero ? next : null);
    c._publishMoreState();
    if (next <= Duration.zero) c._sleepTimerTick?.cancel();
  });
}

/// 立即打开下一章连播（无倒计时窗口）。
///
/// 后台没有可取消的界面，3 秒窗口只剩风险：章末若先报暂停，原生释放
/// 唤醒锁、通知变可划除，卓易通容器随即冻结进程，Dart 倒计时定时器
/// 走不完，听书就停在章末（用户切其他软件后台播一集就停）。后台章末、
/// 倒计时中切后台、回前台发现章已播完待连播，都走这里无缝接上。
void _advanceToNextChapter(_AudioPlaybackController c) {
  _cancelAdvanceCountdown(c);
  if (c._closed || c._index + 1 >= c._chapters.length) return;
  // 标记自动连播：打开失败走 autonext 重试（丢预取缓存退避重开），
  // 不与手动切章失败一样直接上屏停播。
  c._autoNextIndex = c._index + 1;
  c._autoNextAttempts = 0;
  unawaited(c._openChapter(c._index + 1, autoNext: true));
}

/// 启动连播倒计时；归零后打开下一章。
///
/// 倒计时窗口是前台给用户取消的机会；后台直接无缝连播，不等定时器。
void _beginAdvanceCountdown(
  _AudioPlaybackController c, {
  int seconds = kAdvanceCountdownSeconds,
}) {
  _cancelAdvanceCountdown(c);
  if (c._closed || seconds <= 0) return;
  if (!c._appActive) {
    _advanceToNextChapter(c);
    return;
  }
  c._advanceRemaining = seconds;
  c._advanceCountdown.value = seconds;
  c._advanceTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
    if (c._closed) {
      timer.cancel();
      return;
    }
    final next = (c._advanceRemaining ?? 1) - 1;
    if (next > 0) {
      c._advanceRemaining = next;
      c._advanceCountdown.value = next;
      return;
    }
    timer.cancel();
    c._advanceTimer = null;
    c._advanceRemaining = null;
    c._advanceCountdown.value = null;
    if (c._closed) return;
    _advanceToNextChapter(c);
  });
}

/// 中止连播倒计时（取消 / 暂停 / 选集 / 离开页面）。
void _cancelAdvanceCountdown(_AudioPlaybackController c) {
  c._advanceTimer?.cancel();
  c._advanceTimer = null;
  c._advanceRemaining = null;
  if (c._advanceCountdown.value != null) {
    c._advanceCountdown.value = null;
  }
}

/// 用户点「取消连播」：倒计时作废，播放意图一并清掉。
///
/// 连播空窗里意图是保留的（保活不报暂停）；只取消倒计时不清意图的话，
/// 之后点播放钮会被当成暂停、第一下没反应，回前台补接也会误连播。
void _cancelAdvanceByUser(_AudioPlaybackController c) {
  _cancelAdvanceCountdown(c);
  if (c._closed) return;
  c._update(() => c._wantPlay = false);
  c._syncForeground();
}

/// 章已播完、连播意图还在却没在倒计时（倒计时被其他媒体挂起的暂停
/// 顺带取消、或后台冻结错过了定时器）：补上连播，不停在章末。
void _maybeResumeAdvance(_AudioPlaybackController c, {bool immediate = false}) {
  if (c._closed ||
      !c._completed ||
      !c._wantPlay ||
      !c._autoAdvance ||
      c._sleepAtChapterEnd ||
      c._advanceRemaining != null ||
      c._autoNextIndex != null ||
      c._index + 1 >= c._chapters.length) {
    return;
  }
  if (immediate) {
    _advanceToNextChapter(c);
  } else {
    _beginAdvanceCountdown(c);
  }
}

/// 章节播完后的分流：听完本章 → 章末连播 → 其它。
void _onChapterFinished(
  _AudioPlaybackController c, {
  required bool shouldAdvance,
  required NativePlayer player,
  required int generation,
}) {
  // 「听完本章」优先于连播：停在章末并把档位清掉（一次性语义）。
  if (c._sleepAtChapterEnd) {
    c._sleepAtChapterEnd = false;
    unawaited(AudioPreferences.instance.setSleepAtChapterEnd(false));
    c._publishMoreState();
    unawaited(c._pause(player, generation));
    return;
  }
  if (shouldAdvance && c._index + 1 < c._chapters.length) {
    _beginAdvanceCountdown(c);
    return;
  }
  unawaited(c._pause(player, generation));
}

/// 章节播完（自然播完或命中片尾跳过）的统一出口。
///
/// 放在这里而不是控制器里：控制器文件已顶到行数预算，而这个方法是纯编排，
/// 不持有任何自己的状态。
void _handleChapterCompleted(
  _AudioPlaybackController c,
  NativePlayer player,
  int generation,
) {
  if (c._closed || c._completed) return;
  // 将要连播时播放意图不许清：旧逻辑章末先清意图、向前台服务报暂停，
  // 原生释放唤醒锁后容器冻结进程，3 秒倒计时走不完，后台播一集就停。
  // 意图保留到下一章起播（界面播放态认 _wantPlay && !_completed，
  // 空窗里仍显播放钮）；听完本章/末章/关连播才真清意图停播。
  final shouldAdvance =
      c._wantPlay &&
      c._autoAdvance &&
      !c._sleepAtChapterEnd &&
      c._index + 1 < c._chapters.length;
  c._update(() {
    c._completed = true;
    c._wantPlay = shouldAdvance;
    c._position.value = _AudioPlaybackController._boundedPosition(
      player.position,
      c._duration,
    );
  });
  c._publishReadAlong();
  c._listenTime.stop();
  // 听完停下（不连播）清重启恢复标记；连播空窗保留，
  // 空窗里被杀冷启动照样回听书页续下一章。
  if (!shouldAdvance) {
    unawaited(ListeningRestoreStore.instance.clear());
  }
  unawaited(c._persistProgress());
  _onChapterFinished(
    c,
    shouldAdvance: shouldAdvance,
    player: player,
    generation: generation,
  );
  // 连播已排上（倒计时/后台立即开下一章）后再同步保活：空窗里仍报
  // 播放中钉住唤醒锁，不给容器冻结进程的窗口。
  c._syncForeground();
  // _openChapter resets completion before its source is ready.
  // The next player's playing event will publish the actual start.
  c._publishListeningSession(playing: false);
  // 官方 onPlayCompletion（d.java:92-100）收起播放/同步按钮；阅读页据此
  // 停止显示，下一章起播时由 update(playing:true) 清掉。
  ListeningSession.instance.markCompleted();
}

/// 控制器对外的只读查询与跳过配置写入。
///
/// 用 extension 而不是往类里加成员：控制器文件已经顶到行数预算，而这些
/// 都只是对既有私有状态的薄封装。
extension _AudioPlaybackQueries on _AudioPlaybackController {
  /// 连播倒计时剩余秒数；null 表示当前没有在倒计时。
  ValueNotifier<int?> get advanceCountdown => _advanceCountdown;

  /// 当前是否停在本轮目录的最后一章。
  bool get atLastChapter => _index + 1 >= _chapters.length;

  /// 睡眠定时是否停在「听完本章」。
  bool get sleepAtChapterEnd => _sleepAtChapterEnd;

  /// 当前字幕轨是否由本地估算生成（服务端没有文稿时的兜底）。
  bool get subtitlesEstimated => _subtitlesEstimated;

  /// 当前这本书的跳过片头/片尾配置。
  AudioSkipPoints get skipPoints => _skipPoints;

  /// 写入跳过片头/片尾（按书持久化）。
  Future<void> setSkipPoints(AudioSkipPoints points) async {
    _skipPoints = points;
    _skipOutroFired = false;
    await AudioPreferences.instance.setSkipIntroSeconds(
      _bookId,
      points.introSeconds,
    );
    await AudioPreferences.instance.setSkipOutroSeconds(
      _bookId,
      points.outroSeconds,
    );
    _publishMoreState();
  }
}

/// 没有服务端文稿时，用章节正文 + 已有时轴反推一条近似字幕轨。
///
/// 注入 loader（测试）与离线环境直接跳过：那两种情况下没有正文来源，
/// 也不该在播放链路上发网络请求。
Future<SubtitleTrack?> _synthesizeSubtitles(
  _AudioPlaybackController c,
  String itemId,
) async {
  if (c.request.sourceLoader != null ||
      c.request.playerFactory != null ||
      c._offline) {
    return null;
  }
  final duration = c._duration;
  if (duration <= Duration.zero) return null;
  try {
    final text = await ApiClient.instance.contentText(itemId);
    if (text.trim().isEmpty) return null;
    return await SubtitleSynthesis.buildAsync(
      text: text,
      duration: duration,
      anchors: c._timeTrack,
    );
  } catch (_) {
    return null;
  }
}
