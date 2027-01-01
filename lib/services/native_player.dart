import 'platform_channel.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'app_log.dart';
import 'audio_preferences.dart';
import 'loopback_preheat.dart';
import 'player_preferences.dart';
import 'player_tracks.dart';
import 'preview_player_budget.dart';
import '../auth/tg_group_auth.dart';

// create 的签名里带 ExternalSubtitle（A8 外挂字幕），随本文件一并
// 导出，免得每个调用/假实现文件都得再引一遍 player_tracks。
export 'player_tracks.dart';

// Codec metadata only: never log the whole platform payload or exception text.
final _decoderToken = RegExp(r'^[A-Za-z0-9_.+/-]{1,160}$');

Map<String, Object> _safeDecoderDiagnostics(Object? value) {
  if (value is! Map) return const {};
  String? token(Object? raw) =>
      raw is String && _decoderToken.hasMatch(raw) ? raw : null;
  return {
    for (final key in ['name', 'mimeType', 'diagnosticInfo'])
      if (token(value[key]) case final String safe) key: safe,
    if (value['fallbackDecoders'] case final List fallbacks)
      'fallbackDecoders': [
        for (final name in fallbacks.take(8))
          if (token(name) case final String safe) safe,
      ],
  };
}

class NativePlaybackException implements Exception {
  final String message;
  final int? errorCode;
  final int? httpStatusCode;

  const NativePlaybackException(
    this.message, {
    this.errorCode,
    this.httpStatusCode,
  });

  factory NativePlaybackException.fromEvent(Object? value) {
    if (value is Map) {
      return NativePlaybackException(
        value['message'] is String
            ? value['message'] as String
            : 'Player error',
        errorCode: value['errorCode'] is int ? value['errorCode'] as int : null,
        httpStatusCode: value['httpStatusCode'] is int
            ? value['httpStatusCode'] as int
            : null,
      );
    }
    // Creation/probe errors and older hosts still send a plain string.
    return NativePlaybackException(value is String ? value : 'Player error');
  }

  @override
  String toString() => 'NativePlaybackException: $message';
}

/// 宿主播放信息（getPlaybackInfo）：当前音/视频格式、带宽估算、
/// 解码器名与倍速/音高。宿主取不到的字段不下发，这里一律给缺省值，
/// 调用方按 0 / '' 判断「未知」，不要当真实值显示。
class PlayerPlaybackInfo {
  const PlayerPlaybackInfo({
    this.videoWidth = 0,
    this.videoHeight = 0,
    this.videoMimeType = '',
    this.videoCodecs = '',
    this.videoBitrate = 0,
    this.audioBitrate = 0,
    this.bandwidthEstimate = 0,
    this.frameRate = 0,
    this.audioMimeType = '',
    this.audioCodecs = '',
    this.audioSampleRate = 0,
    this.audioChannelCount = 0,
    this.decoderName = '',
    this.rate = 1,
    this.pitch = 1,
  });

  final int videoWidth;
  final int videoHeight;
  final String videoMimeType;
  final String videoCodecs;

  /// 码率单位均为 bps。
  final int videoBitrate;
  final int audioBitrate;
  final int bandwidthEstimate;
  final double frameRate;
  final String audioMimeType;
  final String audioCodecs;
  final int audioSampleRate;
  final int audioChannelCount;
  final String decoderName;
  final double rate;
  final double pitch;

  factory PlayerPlaybackInfo.fromMap(Map<dynamic, dynamic> map) {
    int asInt(Object? value) => value is num ? value.toInt() : 0;
    double asDouble(Object? value, double fallback) =>
        value is num ? value.toDouble() : fallback;
    String asText(Object? value) => value is String ? value : '';
    final video = map['videoFormat'];
    final audio = map['audioFormat'];
    final params = map['playbackParameters'];
    final videoMap = video is Map ? video : const <dynamic, dynamic>{};
    final audioMap = audio is Map ? audio : const <dynamic, dynamic>{};
    final paramsMap = params is Map ? params : const <dynamic, dynamic>{};
    return PlayerPlaybackInfo(
      videoWidth: asInt(videoMap['width']),
      videoHeight: asInt(videoMap['height']),
      videoMimeType: asText(videoMap['sampleMimeType']),
      videoCodecs: asText(videoMap['codecs']),
      videoBitrate: asInt(videoMap['bitrate']),
      audioBitrate: asInt(audioMap['bitrate']),
      bandwidthEstimate: asInt(map['bandwidthEstimate']),
      frameRate: asDouble(videoMap['frameRate'], 0),
      audioMimeType: asText(audioMap['sampleMimeType']),
      audioCodecs: asText(audioMap['codecs']),
      audioSampleRate: asInt(audioMap['sampleRate']),
      audioChannelCount: asInt(audioMap['channelCount']),
      decoderName: asText(map['decoderName']),
      rate: asDouble(paramsMap['speed'] ?? map['speed'], 1),
      pitch: asDouble(paramsMap['pitch'] ?? map['pitch'], 1),
    );
  }
}

/// Flutter-side wrapper of the native ExoPlayer host.
class NativePlayer {
  NativePlayer({
    this.audioOnly = false,
    this.preview = false,
    this.systemTts = false,
    this.listening = false,
    this.ambience = false,
  });

  /// 听书/朗读会话的出声口：建成起就压制预览、直到销毁才
  /// 放开，暂停与换章间隙也不放——旧口径暂停即注销，章节
  /// 切换/缓冲那一瞬首页预览整批重新起播解码，叠加听书
  /// 本身把进程推过查杀线（2026-12-25 二报仍重启）。
  /// 音乐迷你条同为 audioOnly 但不算听书会话，不压预览。
  final bool listening;

  /// 胶片带静音预览播放器：起播不走 [beforePlay] 门禁——预览是
  /// 无声的，不该把正在听的听书/音频会话暂停掉；也不参与
  /// 「新播放暂停旧播放」的互斥（并发上限由胶片带自己管，≤3）。
  final bool preview;

  /// 自带朗读逐句播放器：它就是朗读会话本身的出声口，起播不走
  /// [beforePlay] 门禁——门禁会先暂停当前朗读会话，等于每句一出声
  /// 就把自己停掉（其他书源强制走自带朗读时必中，表现为点了听书
  /// 没声音、续播也起不来）。会话起播前已 pauseOthers，不会与别的
  /// 媒体叠声；别的媒体起播时门禁照旧暂停朗读会话并连带停本播放器。
  final bool systemTts;

  /// 场景音效混音播放器：低音量循环混在听书旁白下（战场枪炮
  /// 等）。豁免播放互斥门禁与 pauseOthers——它起播不能顶停
  /// 旁白，旁白起播也不能顶停它；跟随听书播放/暂停由
  /// SceneAmbienceMixer 同步。
  final bool ambience;

  static const _channel = AppMethodChannel('fqapp/native_player');
  static const _events = AppEventChannel('fqapp/native_player/events');
  static const _methodTimeout = Duration(seconds: 10);
  static const _createTimeout = Duration(seconds: 25);

  /// The app's listening owner coordinates audio with video playback. The
  /// generation below cancels a pending play if another player pauses it.
  static Future<void> Function(NativePlayer)? beforePlay;

  static Future<void> pauseOthers([NativePlayer? active]) async {
    for (final player in _instances.values.toList(growable: false)) {
      if (!identical(player, active) &&
          !player.ambience &&
          player._playWhenReady) {
        await player.pause();
      }
    }
  }

  static void Function(String action)? _onRemoteAction;
  static void Function(Duration position)? _onRemoteSeek;
  static VoidCallback? _onBecomingNoisy;
  static int? _floatingHandlerOwner;
  static void Function(String action)? _onFloatingAction;
  static final Map<int, ({NativePlayer player, bool stopped})>
  _startingFloating = {};
  static ({int owner, NativePlayer player})? _floatingBinding;
  static int _floatingMove = 0;

  bool get isFloating =>
      identical(_floatingBinding?.player, this) ||
      _startingFloating.values.any(
        (start) => !start.stopped && identical(start.player, this),
      );

  static void _bindFloating(int owner, int playerId) {
    final current = _floatingBinding;
    if (current != null && current.owner > owner) return;
    final player = _instances[playerId];
    if (player != null) _floatingBinding = (owner: owner, player: player);
  }

  static void _clearFloatingBinding(int owner) {
    if (_floatingBinding?.owner != owner) return;
    ++_floatingMove;
    _floatingBinding = null;
  }

  static void setFloatingCommandHandler({
    required int owner,
    required void Function(String action) onAction,
  }) {
    if (_floatingHandlerOwner case final int current when current > owner) {
      return;
    }
    _floatingHandlerOwner = owner;
    _onFloatingAction = onAction;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  static void clearFloatingCommandHandler(int owner) {
    if (_floatingHandlerOwner != owner) return;
    _floatingHandlerOwner = null;
    _onFloatingAction = null;
  }

  static void setRemoteCommandHandler({
    void Function(String action)? onAction,
    void Function(Duration position)? onSeek,
    VoidCallback? onBecomingNoisy,
  }) {
    _onRemoteAction = onAction;
    _onRemoteSeek = onSeek;
    _onBecomingNoisy = onBecomingNoisy;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  static void clearRemoteCommandHandler() {
    _onRemoteAction = null;
    _onRemoteSeek = null;
    _onBecomingNoisy = null;
  }

  static StreamSubscription<dynamic>? _globalEventSub;
  static final Map<int, NativePlayer> _instances = {};
  static final Map<int, List<dynamic>> _pendingEvents = {};
  static final Map<int, Timer> _pendingExpiry = {};
  static final Map<int, Timer> _retiredExpiry = {};

  static void _ensureGlobalListener() {
    _channel.setMethodCallHandler(_handleMethodCall);
    if (_globalEventSub != null) return;
    late final StreamSubscription<dynamic> subscription;
    subscription = _events.receiveBroadcastStream().listen(
      _dispatchEvent,
      onError: (Object error, StackTrace stackTrace) {
        if (identical(_globalEventSub, subscription)) {
          _globalEventSub = null;
        }
        for (final player in _instances.values.toList(growable: false)) {
          player._handleChannelError(error, stackTrace);
        }
        _clearPendingEvents();
      },
      onDone: () {
        if (identical(_globalEventSub, subscription)) {
          _globalEventSub = null;
        }
        final error = StateError('Native player event channel closed');
        for (final player in _instances.values.toList(growable: false)) {
          player._handleChannelError(error, StackTrace.current);
        }
        _clearPendingEvents();
      },
      cancelOnError: true,
    );
    _globalEventSub = subscription;
  }

  static Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onNotificationAction':
        final raw = call.arguments;
        final action = raw is Map
            ? raw['action'] as String?
            : raw is String
            ? raw
            : null;
        if (action == 'seek') {
          // 锁屏媒体卡进度条拖动：原生 onSeekTo 带 positionMs 下来。
          final positionMs = raw is Map ? raw['positionMs'] : null;
          if (positionMs is num) {
            _onRemoteSeek?.call(
              Duration(milliseconds: positionMs.toInt().clamp(0, 1 << 62)),
            );
          }
        } else if (action != null) {
          _onRemoteAction?.call(action);
        }
      case 'onAudioBecomingNoisy':
        _onBecomingNoisy?.call();
      case 'onFloatingAction':
        final raw = call.arguments;
        if (raw is Map &&
            raw['owner'] == _floatingHandlerOwner &&
            raw['owner'] is int &&
            raw['action'] is String) {
          _onFloatingAction?.call(raw['action'] as String);
        }
      case 'onFloatingStopped':
        final raw = call.arguments;
        final owner = raw is Map ? raw['owner'] : null;
        if (owner is int) {
          _clearFloatingBinding(owner);
          if (_startingFloating[owner] case final start?) {
            _startingFloating[owner] = (player: start.player, stopped: true);
          }
          if (_floatingHandlerOwner == owner) _onFloatingAction?.call('stop');
        }
    }
    return null;
  }

  static void _dispatchEvent(dynamic event) {
    if (event is! Map) return;
    final rawPlayerId = event['playerId'];
    if (rawPlayerId is! num) return;
    final playerId = rawPlayerId.toInt();
    if (_retiredExpiry.containsKey(playerId)) return;
    final instance = _instances[playerId];
    if (instance != null) {
      instance._handleEvent(event);
      return;
    }

    final pending = _pendingEvents.putIfAbsent(playerId, () => []);
    if (pending.length < 16) pending.add(event);
    _pendingExpiry[playerId]?.cancel();
    _pendingExpiry[playerId] = Timer(const Duration(seconds: 15), () {
      _pendingEvents.remove(playerId);
      _pendingExpiry.remove(playerId);
    });
  }

  static void _clearPendingEvents() {
    _pendingEvents.clear();
    for (final timer in _pendingExpiry.values) {
      timer.cancel();
    }
    _pendingExpiry.clear();
  }

  static void _retire(int playerId) {
    _pendingEvents.remove(playerId);
    _pendingExpiry.remove(playerId)?.cancel();
    _retiredExpiry.remove(playerId)?.cancel();
    _retiredExpiry[playerId] = Timer(const Duration(seconds: 30), () {
      _retiredExpiry.remove(playerId);
    });
  }

  int? _playerId;
  int? _textureId;
  bool _disposed = false;
  bool _creationFailed = false;
  Future<int>? _createFuture;
  Future<void>? _disposeFuture;
  Future<void>? _nativeRelease;
  int _seekGeneration = 0;
  int _appliedSeekGeneration = 0;
  int _playWhenReadyGeneration = 0;

  /// 是否纯音频（听书）。原生侧据此决定倍速用哪种变速实现：视频/短剧
  /// 仍用 Media3 内建的 Sonic，否则视频倍速会跟着变（音频处理与视频渲染
  /// 必须同步走同一套计时）。见 issue #129。
  final bool audioOnly;

  int? get textureId => _textureId;
  int? get playerId => _playerId;
  bool get isCreated => _textureId != null && !_disposed;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _playWhenReady = false;
  bool _completed = false;
  bool _buffering = false;
  bool _firstFrameRendered = false;
  int _videoWidth = 0;
  int _videoHeight = 0;
  int _videoRotationCorrection = 0;
  Object? _lastError;

  Duration get position => _position;
  Duration get duration => _duration;
  bool get playing => _playing;

  /// Playback intent stays true while ExoPlayer is buffering or suppressed.
  bool get playWhenReady => _playWhenReady;
  bool get completed => _completed;
  bool get buffering => _buffering;
  bool get firstFrameRendered => _firstFrameRendered;
  int get videoWidth => _videoWidth;
  int get videoHeight => _videoHeight;

  /// Clockwise rotation not applied by the native texture backend.
  int get videoRotationCorrection => _videoRotationCorrection;

  /// 画面显示宽高比（已计入旋转修正）：90/270 时宽高互换。
  /// 直播两处播放区用它包 AspectRatio，画面按原始比例显示、不拉伸
  /// （多余处留黑边）；尺寸未到时回 16:9 占位，首帧尺寸一到就按
  /// 真实比例重铺。
  double get displayAspectRatio {
    if (_videoWidth <= 0 || _videoHeight <= 0) return 16 / 9;
    final swapped = (_videoRotationCorrection ~/ 90) % 2 == 1;
    final width = swapped ? _videoHeight : _videoWidth;
    final height = swapped ? _videoWidth : _videoHeight;
    return width / height;
  }

  Object? get lastError => _lastError;

  final _positionCtrl = StreamController<Duration>.broadcast();
  final _durationCtrl = StreamController<Duration>.broadcast();
  final _playingCtrl = StreamController<bool>.broadcast();
  final _playWhenReadyCtrl = StreamController<bool>.broadcast();
  final _completedCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _firstFrameCtrl = StreamController<bool>.broadcast();
  final _videoSizeCtrl = StreamController<Size>.broadcast();
  final _textureIdCtrl = StreamController<int>.broadcast();
  final _errorCtrl = StreamController<Object>.broadcast();
  final _cuesCtrl = StreamController<List<String>>.broadcast();

  Stream<Duration> get positionStream => _positionCtrl.stream;
  Stream<Duration> get durationStream => _durationCtrl.stream;
  Stream<bool> get playingStream => _playingCtrl.stream;
  Stream<bool> get playWhenReadyStream => _playWhenReadyCtrl.stream;
  Stream<bool> get completedStream => _completedCtrl.stream;
  Stream<bool> get bufferingStream => _bufferingCtrl.stream;
  Stream<bool> get firstFrameStream => _firstFrameCtrl.stream;
  Stream<Size> get videoSizeStream => _videoSizeCtrl.stream;
  Stream<Object> get errorStream => _errorCtrl.stream;

  /// 字幕文本通道：Texture 输出下宿主不画字幕，当前 cues 的文本经
  /// 事件通道下发，界面层自己渲染。每条事件是当前时刻的全部 cue 文本。
  Stream<List<String>> get cuesStream => _cuesCtrl.stream;

  /// Fires when native swaps the output surface (software-decoder fallback
  /// moves from SurfaceProducer to SurfaceTexture in #2) and the Texture
  /// widget must rebuild with the new id. The old id stops producing frames.
  Stream<int> get textureIdStream => _textureIdCtrl.stream;

  final _createdCompleter = Completer<int>();

  /// 起播位置（毫秒）：> 0 才下发；原生在 prepare() 前应用，不是装载后再 seek。
  /// [subtitles] 为外挂字幕（A8）：随 create 一并下发，宿主在建
  /// MediaItem 时挂载（仅直链路径；加密流路径不挂载，轨道枚举与
  /// 切换仍可用）。挂载失败不挡播放。
  Future<int> create(
    String cdnUrl,
    String keyHex, {
    int? startMs,
    List<ExternalSubtitle> subtitles = const [],
  }) {
    if (_disposed) {
      return Future<int>.error(StateError('NativePlayer is disposed'));
    }
    return _createFuture ??= _create(cdnUrl, keyHex, startMs, subtitles);
  }

  Future<int> _create(
    String cdnUrl,
    String keyHex,
    int? startMs,
    List<ExternalSubtitle> subtitles,
  ) async {
    // 正式视频 create 开始即压制预览（不等建成，起播缓冲窗口
    // 内预览不再叠播）；失败/暂停/销毁注销，入池暂停不长期
    // 压死列表预览。听书/朗读同样压制（2026-12-24 自动重启
    // 定根：纯音频此前不压制，听书页后面 8 个预览解码器继续
    // 解码叠加补丁下载，进程被杀后前台服务拉起像自动重启）。
    if (!preview && !audioOnly && !systemTts) {
      PreviewPlayerBudget.instance.formalStarted(this);
    }
    if (listening || systemTts) {
      PreviewPlayerBudget.instance.listeningStarted(this);
    }
    // 回环预热：流地址落在 127.0.0.1/localhost 时，先确认对应本地
    // 服务（本地代理/直播中继）在听、没在听先拉起再取流，避免冷启
    // 首开连接被拒。非回环地址零动作；预热永不抛错、失败照旧取流。
    await LoopbackPreheat.instance.ensureForUrl(cdnUrl);
    _ensureGlobalListener();
    // An early native error can finish this future before the reply supplies an
    // id; observe it now, the await below still rethrows to create's caller.
    _createdCompleter.future.ignore();
    try {
      final reply = _channel
          .invokeMapMethod<String, dynamic>('create', {
            'cdnUrl': cdnUrl,
            'keyHex': keyHex,
            if (subtitles.isNotEmpty)
              'subtitles': [for (final sub in subtitles) sub.toJson()],
            // 起播位置：原生在 prepare() 前应用，省一次「先按 0 开流再 seek」。
            if (startMs != null && startMs > 0) 'startPositionMs': startMs,
            // 解码器偏好必须是**已解析的值**：create 在起播关键路径上，await 读盘会让没有
            // 初始化插件的测试与冷启动挂住；由 `DecoderPreferenceCache` 在启动/变更时维护。
            'videoDecoder': DecoderPreferenceCache.current.name,
            // 渲染方式（表面/纹理）同样是已解析的内存值：偏好在启动时
            // load、菜单切换时同步更新，起播路径不 await 读盘；原生按
            // 此值分流 SurfaceProducer／SurfaceTexture 两条真路径。
            'renderMode': PlayerPreferences.renderMode.value.id,
            // 纯音频播放器才带上变速引擎：视频用内建 Sonic（音频与视频必须同步计时），
            // 只有听书能选系统混音器变速（issue #129）。值同样取内存里的偏好（启动时
            // load 过），理由与解码器偏好相同：起播路径上不能 await 读盘。
            if (audioOnly) ...{
              'audioOnly': true,
              'audioRateEngine': AudioRateEngineCache.current.name,
            },
            // 静音预览不抢音频焦点：原生据此关 handleAudioFocus，
            // 离开听书界面逛列表时预览起播不会把听书顶停。
            if (preview) 'preview': true,
          })
          .then((result) async {
            final rawPlayerId = result?['playerId'];
            if (rawPlayerId is! num) {
              throw StateError('Native player returned no playerId');
            }
            final playerId = _playerId = rawPlayerId.toInt();
            // Keep observing the original reply even after timeout. Otherwise
            // a late native allocation would never be released.
            if (_disposed || _creationFailed) {
              await _releaseNative();
              throw StateError('NativePlayer was disposed during creation');
            }
            return playerId;
          });
      final playerId = await reply.timeout(_methodTimeout);
      if (_disposed) {
        throw StateError('NativePlayer was disposed during creation');
      }

      _instances[playerId] = this;
      _pendingExpiry.remove(playerId)?.cancel();
      final pending = _pendingEvents.remove(playerId);
      if (pending != null) {
        for (final event in pending) {
          _handleEvent(event);
        }
      }

      await _createdCompleter.future.timeout(_createTimeout);
      if (_disposed) {
        throw StateError('NativePlayer was disposed during creation');
      }
      // _textureId comes from the event handler, not the completer: a replayed
      // textureChanged already superseded the created id, so assigning the stale
      // completer value here would resurrect the dead texture.
      if (_textureId == null) {
        throw StateError('Native player returned no texture id');
      }
      if (startMs != null && startMs > 0) {
        _position = Duration(milliseconds: startMs);
        _positionCtrl.add(_position);
      }
      return _textureId!;
    } catch (_) {
      _creationFailed = true;
      PreviewPlayerBudget.instance.formalStopped(this);
      PreviewPlayerBudget.instance.listeningStopped(this);
      await _releaseNative();
      rethrow;
    }
  }

  Future<void> play() {
    // TG 鉴权运行时触发点：每次正式播放重新验凭证（预览不触发）。
    // 凭证失效 → 锁内置源 + 2 分钟倒计时；不挡本次播放起播，
    // 已验证用户零感知。
    if (!preview && !systemTts && !ambience) {
      unawaited(TgGroupAuth.instance.guardRuntime('playback'));
    }
    return _setPlayWhenReady(true);
  }

  Future<void> pause() => _setPlayWhenReady(false);

  Future<void> _setPlayWhenReady(bool value) async {
    if (_disposed) return;
    if (!preview && !audioOnly && !systemTts) {
      if (value) {
        PreviewPlayerBudget.instance.formalStarted(this);
      } else {
        PreviewPlayerBudget.instance.formalStopped(this);
      }
    }
    if ((listening || systemTts) && value) {
      // 只登记不注销：暂停/换章间隙预览不许回潮，销毁才放开。
      PreviewPlayerBudget.instance.listeningStarted(this);
    }
    final generation = ++_playWhenReadyGeneration;
    final previous = _playWhenReady;
    _updatePlayWhenReady(value);
    try {
      if (value && !preview && !systemTts && !ambience) {
        await beforePlay?.call(this);
        if (_disposed || generation != _playWhenReadyGeneration) return;
      }
      await _invoke(value ? 'play' : 'pause');
    } catch (_) {
      if (!_disposed && generation == _playWhenReadyGeneration) {
        _updatePlayWhenReady(previous);
      }
      rethrow;
    }
  }

  void _updatePlayWhenReady(bool value) {
    if (_playWhenReady == value) return;
    _playWhenReady = value;
    _playWhenReadyCtrl.add(value);
  }

  Future<void> seek(Duration position) async {
    final generation = ++_seekGeneration;
    await _invoke('seek', {'positionMs': position.inMilliseconds});
    // Record every acknowledged seek: if a later overlapping seek fails, the
    // position ExoPlayer actually accepted must survive the stale pre-seek value.
    if (_disposed || generation <= _appliedSeekGeneration) return;
    _appliedSeekGeneration = generation;
    // ExoPlayer acknowledges seek before its next position tick. Preserve the
    // accepted position for immediate exit/reentry and during initial buffering.
    _position = position;
    _completed = false;
    _positionCtrl.add(position);
  }

  Future<void> setVolume(double volume) =>
      _invoke('setVolume', {'volume': volume});

  /// 音量增益（超 100%，批4）：ExoPlayer volume 上限 1.0，超出
  /// 部分原生走 LoudnessEnhancer 按 [gainDb] 放大。返回是否真
  /// 生效——设备/会话不支持时回 false，界面须如实提示。
  Future<bool> setVolumeGain(double gainDb) async {
    if (_disposed) return false;
    final playerId = _playerId;
    if (playerId == null) return false;
    try {
      final ok = await _channel
          .invokeMethod<bool>('setVolumeGain', {
            'id': playerId,
            'gainDb': gainDb,
          })
          .timeout(_methodTimeout);
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setRate(double rate) => _invoke('setRate', {'rate': rate});

  /// 枚举当前视频轨/音轨/字幕轨（同步批 A8，视轨后加）：宿主未就绪或
  /// 没有任何轨道时回空表，不抛错——菜单据此决定显不显示轨道区。
  Future<
    ({
      List<PlayerTrackInfo> audio,
      List<PlayerTrackInfo> video,
      List<PlayerTrackInfo> subtitles,
    })
  >
  getTracks() async {
    const empty = (
      audio: <PlayerTrackInfo>[],
      video: <PlayerTrackInfo>[],
      subtitles: <PlayerTrackInfo>[],
    );
    if (_disposed) return empty;
    final playerId = _playerId;
    if (playerId == null) return empty;
    try {
      final reply = await _channel
          .invokeMapMethod<String, dynamic>('getTracks', {'id': playerId})
          .timeout(_methodTimeout);
      if (reply == null) return empty;
      List<PlayerTrackInfo> parse(Object? raw) => <PlayerTrackInfo>[
        if (raw is List)
          for (final entry in raw)
            if (entry is Map) PlayerTrackInfo.fromMap(entry),
      ];
      return (
        audio: parse(reply['audio']),
        video: parse(reply['video']),
        subtitles: parse(reply['text']),
      );
    } catch (_) {
      return empty;
    }
  }

  /// 取播放信息（格式/码率/带宽估算/解码器/倍速）：未创建或宿主
  /// 失败回 null，不抛错——信息面板据此决定显不显示。
  Future<PlayerPlaybackInfo?> getPlaybackInfo() async {
    if (_disposed) return null;
    final playerId = _playerId;
    if (playerId == null) return null;
    try {
      final reply = await _channel
          .invokeMapMethod<String, dynamic>('getPlaybackInfo', {'id': playerId})
          .timeout(_methodTimeout);
      if (reply == null) return null;
      return PlayerPlaybackInfo.fromMap(reply);
    } catch (_) {
      return null;
    }
  }

  /// 选视频轨：[trackId] 为 getTracks 回的宿主轨道 id。
  Future<void> selectVideoTrack(String trackId) =>
      _invoke('selectVideoTrack', {'trackId': trackId});

  /// 选音轨：[trackId] 为 getTracks 回的宿主轨道 id。
  Future<void> selectAudioTrack(String trackId) =>
      _invoke('selectAudioTrack', {'trackId': trackId});

  /// 直播无声兜底（2027-01-01 用户报直播有时候没有声音）：
  /// 部分 FLV/HLS 流音轨晚到或默认选轨落空，画面在播却无声，
  /// 且不报错。起播后延时自检：有音轨但一条没选中就显式选
  /// 第一条，并重申音量（焦点被预览/其他播放器压过时恢复）。
  /// 返回宿主当前是否枚举到音轨，调用方据此决定换线/重拉。
  /// 枚举失败按「有」处理，不误杀正在播的流。
  Future<bool> ensureAudioTrackSelected({required bool muted}) async {
    if (_disposed) return true;
    try {
      final tracks = await getTracks();
      if (_disposed) return true;
      if (tracks.audio.isEmpty) return false;
      if (!tracks.audio.any((track) => track.selected)) {
        await selectAudioTrack(tracks.audio.first.id);
      }
      await setVolume(muted ? 0 : 1);
      return true;
    } catch (_) {
      return true;
    }
  }

  /// 选字幕轨：[trackId] 为 null 表示关闭字幕。
  Future<void> selectSubtitleTrack(String? trackId) =>
      _invoke('selectSubtitleTrack', {'trackId': trackId});

  Future<void> _invoke(
    String method, [
    Map<String, dynamic> arguments = const {},
  ]) async {
    if (_disposed) return;
    final playerId = _playerId;
    if (playerId == null) throw StateError('NativePlayer is not created');
    await _channel
        .invokeMethod<void>(method, {'id': playerId, ...arguments})
        .timeout(_methodTimeout);
  }

  static Future<void> setKeepScreenOn(bool on) async {
    await _channel
        .invokeMethod<void>('setKeepScreenOn', {'on': on})
        .timeout(_methodTimeout);
  }

  /// [positionMs] / [durationMs] / [speed] 喂给系统媒体卡片：位置 + 倍速由系统外推，
  /// 总时长决定卡片两侧的时间。缺省 0/0/1 时卡片显示 00:00，所以调用方要尽量给真实值。
  ///
  /// [coverUrl] 是当前在读/在听内容的封面地址。官方（`dn2/i.java`
  /// `PlayNotificationImpl`）把它下载成 Bitmap 后同时写进通知的
  /// `setLargeIcon` 与媒体会话的 `METADATA_KEY_ALBUM_ART`，系统媒体卡片、
  /// 锁屏与通知左上角显示的都是它；拿不到或下载失败时退回应用图标。
  static Future<void> startListenForeground({
    required String title,
    required String episode,
    String coverUrl = '',
    bool playing = true,
    bool hasPrev = true,
    bool hasNext = true,
    int positionMs = 0,
    int durationMs = 0,
    double speed = 1,
  }) async {
    try {
      // No .timeout() here on purpose: the call is best-effort and the
      // plugin replies synchronously, while Future.timeout() leaves a
      // pending 10s timer that breaks widget tests under FakeAsync when
      // the fire-and-forget call is still in flight at test end.
      await _channel.invokeMethod<void>('startListenForeground', {
        'title': title,
        'episode': episode,
        'coverUrl': coverUrl,
        'playing': playing,
        'hasPrev': hasPrev,
        'hasNext': hasNext,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'speed': speed,
      });
    } catch (_) {
      // Best effort when channel/platform is unavailable or testing.
    }
  }

  static Future<void> stopListenForeground() async {
    try {
      // Same as startListenForeground: no .timeout(), see above.
      await _channel.invokeMethod<void>('stopListenForeground');
    } catch (_) {
      // Best effort when channel/platform is unavailable or testing.
    }
  }

  /// 灵动岛胶囊：切后台且听书在播时显示的系统悬浮胶囊（封面 + 标题 +
  /// 播放/暂停 + 关闭）。视图由已常驻的 ListenKeepAliveService 持有，不新
  /// 建服务；调用方发 show 前先查悬浮窗权限，拿不到就不发（诚实降级，
  /// 只留通知栏控制）。与 [startListenForeground] 同款 best-effort、无
  /// timeout：调用点在生命周期回调里，平台无响应时绝不能拖住。
  static Future<void> showAudioCapsule({
    required String title,
    required String episode,
    String coverUrl = '',
    bool playing = true,
  }) async {
    try {
      await _channel.invokeMethod<void>('showAudioCapsule', {
        'title': title,
        'episode': episode,
        'coverUrl': coverUrl,
        'playing': playing,
      });
    } catch (_) {
      // Best effort when channel/platform is unavailable or testing.
    }
  }

  static Future<void> hideAudioCapsule() async {
    try {
      await _channel.invokeMethod<void>('hideAudioCapsule');
    } catch (_) {
      // Best effort when channel/platform is unavailable or testing.
    }
  }

  static Future<void> updateAudioCapsule({
    required String title,
    required String episode,
    String coverUrl = '',
    bool playing = true,
  }) async {
    try {
      await _channel.invokeMethod<void>('updateAudioCapsule', {
        'title': title,
        'episode': episode,
        'coverUrl': coverUrl,
        'playing': playing,
      });
    } catch (_) {
      // Best effort when channel/platform is unavailable or testing.
    }
  }

  /// 悬浮窗权限：Android 需要用户在系统设置里允许“显示在其他应用的上层”。
  static Future<bool> canDrawOverlays() async {
    try {
      final granted = await _channel
          .invokeMethod<bool>('canDrawOverlays')
          .timeout(_methodTimeout);
      return granted ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 打开系统悬浮窗权限设置页。返回 false 表示当前平台不需要或无法打开。
  static Future<bool> requestOverlayPermission() async {
    try {
      final opened = await _channel.invokeMethod<bool>(
        'requestOverlayPermission',
      );
      return opened ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 当前可用音频输出的设备类型表（安卓 AudioDeviceInfo.type
  /// 原值，归类见 player_enhance 的 classifyAudioDeviceType）。
  /// 通道缺失/读不到回空表，调用方按「读不到」呈现，不编造。
  static Future<List<int>> listAudioOutputTypes() async {
    try {
      final types = await _channel.invokeMethod<List<dynamic>>(
        'listAudioOutputs',
      );
      return [for (final type in types ?? const []) (type as num).toInt()];
    } catch (_) {
      return const [];
    }
  }

  /// 打开系统声音设置页：媒体输出路由由系统决定，蓝牙/有线
  /// 切换在系统里做（应用内不假装强制路由）。
  static Future<bool> openSoundSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openSoundSettings') ?? false;
    } catch (_) {
      return false;
    }
  }

  // Allocation precedes permissions and acquires no focus/service/surface.
  static Future<int> allocateFloatingOwner() async {
    _channel.setMethodCallHandler(_handleMethodCall);
    var abandoned = false;
    final operation = _channel.invokeMethod<int>('allocateFloatingOwner');
    unawaited(
      operation.then<void>((owner) {
        if (abandoned && owner != null && owner > 0) {
          unawaited(stopFloating(owner));
        }
      }, onError: (Object _) {}),
    );
    try {
      final owner = await operation.timeout(_methodTimeout);
      if (owner == null || owner <= 0) {
        throw StateError('Invalid floating owner');
      }
      return owner;
    } catch (_) {
      abandoned = true;
      rethrow;
    }
  }

  static Future<void> startFloating({
    required int owner,
    required int playerId,
    required String title,
    required String episode,
    bool playing = true,
    bool hasPrev = true,
    bool hasNext = true,
    int positionMs = 0,
    int durationMs = 0,
    double speed = 1,
    int videoWidth = 0,
    int videoHeight = 0,
  }) async {
    final player = _instances[playerId];
    if (player == null) throw StateError('Floating player unavailable');
    // Keep the submitted player's lifecycle intent until the bounded native
    // reply settles. The page pauses it on failure if it is still backgrounded.
    _startingFloating[owner] = (player: player, stopped: false);
    try {
      await _channel
          .invokeMethod<void>('startFloating', {
            'owner': owner,
            'playerId': playerId,
            'title': title,
            'episode': episode,
            'playing': playing,
            'hasPrev': hasPrev,
            'hasNext': hasNext,
            'positionMs': positionMs,
            'durationMs': durationMs,
            'speed': speed,
            'videoWidth': videoWidth,
            'videoHeight': videoHeight,
          })
          .timeout(_methodTimeout);
      if (_startingFloating[owner]?.stopped != false) {
        throw StateError('Floating start retired');
      }
      if (_floatingBinding == null || _floatingBinding!.owner <= owner) {
        ++_floatingMove;
        _bindFloating(owner, playerId);
      }
    } catch (_) {
      await stopFloating(owner);
      rethrow;
    } finally {
      _startingFloating.remove(owner);
    }
  }

  static Future<void> showFloating(int owner) async {
    try {
      await _channel
          .invokeMethod<void>('showFloating', {'owner': owner})
          .timeout(_methodTimeout);
    } catch (_) {
      // Retirement fences any late command on native, even after a timeout.
    }
  }

  static Future<void> updateFloating({
    required int owner,
    String? title,
    String? episode,
    bool? playing,
    bool? hasPrev,
    bool? hasNext,
    int? positionMs,
    int? durationMs,
    double? speed,
  }) async {
    try {
      await _channel
          .invokeMethod<void>('updateFloating', {
            'owner': owner,
            'title': title,
            'episode': episode,
            'playing': playing,
            'hasPrev': hasPrev,
            'hasNext': hasNext,
            'positionMs': positionMs,
            'durationMs': durationMs,
            'speed': speed,
          })
          .timeout(_methodTimeout);
    } catch (_) {
      // State updates cannot cross native ownership retirement.
    }
  }

  static Future<void> stopFloating(int owner) async {
    if (_startingFloating[owner] case final start?) {
      _startingFloating[owner] = (player: start.player, stopped: true);
    }
    _clearFloatingBinding(owner);
    try {
      await _channel
          .invokeMethod<void>('stopFloating', {'owner': owner})
          .timeout(_methodTimeout);
    } catch (_) {
      // An old stop never clears another owner's binding or service.
    }
  }

  static Future<void> swapFloatingPlayer({
    required int owner,
    required int playerId,
  }) async {
    if (_floatingBinding?.owner != owner) {
      throw StateError('Floating owner retired');
    }
    final move = ++_floatingMove;
    await _channel
        .invokeMethod<void>('swapFloatingPlayer', {
          'owner': owner,
          'playerId': playerId,
        })
        .timeout(_methodTimeout);
    if (_floatingBinding?.owner == owner && _floatingMove == move) {
      _bindFloating(owner, playerId);
    }
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    PreviewPlayerBudget.instance.formalStopped(this);
    PreviewPlayerBudget.instance.listeningStopped(this);
    if (_createFuture != null && !_createdCompleter.isCompleted) {
      _createdCompleter.completeError(StateError('NativePlayer disposed'));
    }
    await _releaseNative();
    await Future.wait<void>([
      _positionCtrl.close(),
      _durationCtrl.close(),
      _playingCtrl.close(),
      _playWhenReadyCtrl.close(),
      _completedCtrl.close(),
      _bufferingCtrl.close(),
      _firstFrameCtrl.close(),
      _videoSizeCtrl.close(),
      _textureIdCtrl.close(),
      _errorCtrl.close(),
      _cuesCtrl.close(),
    ]);
  }

  Future<void> _releaseNative() {
    final playerId = _playerId;
    if (playerId == null) return Future<void>.value();
    return _nativeRelease ??= _disposeNative(playerId);
  }

  Future<void> _disposeNative(int playerId) async {
    _instances.remove(playerId);
    _retire(playerId);
    try {
      await _channel
          .invokeMethod<void>('dispose', {'id': playerId})
          .timeout(_methodTimeout);
    } catch (error) {
      // 本地状态已摘除，原生 teardown 仍尽力而为：失败不吞掉诊断（日志里
      // 只留类型，异常文本可能带原生载荷），并清掉记忆化，让下一次释放
      // （dispose 重入、迟到的 create 回复）还能重试。
      AppLog.w(
        'player-native',
        'dispose failed playerId=$playerId (${error.runtimeType})',
      );
      _nativeRelease = null;
    }
  }

  void _handleChannelError(Object error, StackTrace stackTrace) {
    if (_disposed) return;
    _lastError = error;
    if (!_createdCompleter.isCompleted) {
      _createdCompleter.completeError(error, stackTrace);
    }
    if (!_errorCtrl.isClosed) _errorCtrl.add(error);
  }

  void _handleEvent(dynamic event) {
    if (_disposed || event is! Map) return;
    final type = event['type'] as String?;
    switch (type) {
      case 'created':
        final value = event['value'];
        if (value is num) {
          _textureId = value.toInt();
          if (!_createdCompleter.isCompleted) {
            _createdCompleter.complete(value.toInt());
          }
        }
      case 'textureChanged':
        final value = event['value'];
        if (value is num) {
          _textureId = value.toInt();
          // The swap moves decoder output to a legacy SurfaceTexture, which
          // applies the format rotation itself (#36). A videoSize event that
          // landed before the swap still carries the pre-swap correction
          // (e.g. 90 for a rotated source); keeping it would rotate the
          // already-rotated texture a second time, stretching a landscape
          // picture up to fullscreen. Reset it and re-emit the geometry so
          // size/rotation subscribers refresh (the feed reads rotation from
          // its own notifier, not from the player, on rebuild).
          _videoRotationCorrection = 0;
          if (!_videoSizeCtrl.isClosed) {
            _videoSizeCtrl.add(
              Size(_videoWidth.toDouble(), _videoHeight.toDouble()),
            );
          }
          if (!_textureIdCtrl.isClosed) _textureIdCtrl.add(_textureId!);
        }
      case 'error':
        final error = NativePlaybackException.fromEvent(event['value']);
        final value = event['value'];
        AppLog.d(
          'player-decoder',
          jsonEncode({
            'playerId': _playerId,
            'phase': 'failed',
            'errorCode': error.errorCode,
            'httpStatusCode': error.httpStatusCode,
            ..._safeDecoderDiagnostics(value is Map ? value['decoder'] : null),
          }),
        );
        _lastError = error;
        if (!_createdCompleter.isCompleted) {
          _createdCompleter.completeError(error);
        }
        if (!_errorCtrl.isClosed) _errorCtrl.add(error);
      case 'cues':
        final value = event['value'];
        if (value is List && !_cuesCtrl.isClosed) {
          _cuesCtrl.add(<String>[for (final cue in value) cue.toString()]);
        }
      case 'decoderInitialized':
        AppLog.d(
          'player-decoder',
          jsonEncode({
            'playerId': _playerId,
            'phase': 'initialized',
            ..._safeDecoderDiagnostics(event['value']),
          }),
        );
      case 'position':
        final value = event['value'];
        if (value is! num) return;
        _position = Duration(milliseconds: value.toInt());
        _positionCtrl.add(_position);
      case 'duration':
        final value = event['value'];
        if (value is! num) return;
        final ms = value.toInt();
        // ExoPlayer 未知时长回的是 C.TIME_UNSET（一个巨大负数），当「还不知道」处理，
        // 别把它当成真实时长往下传。
        if (ms <= 0) return;
        _duration = Duration(milliseconds: ms);
        _durationCtrl.add(_duration);
      case 'playing':
        final value = event['value'];
        if (value is! bool) return;
        _playing = value;
        _playingCtrl.add(_playing);
      case 'playWhenReady':
        final value = event['value'];
        if (value is! bool) return;
        ++_playWhenReadyGeneration;
        _updatePlayWhenReady(value);
      case 'completed':
        final value = event['value'];
        if (value is! bool) return;
        _completed = value;
        _completedCtrl.add(_completed);
      case 'buffering':
        final value = event['value'];
        if (value is! bool) return;
        _buffering = value;
        _bufferingCtrl.add(_buffering);
      case 'firstFrame':
        _firstFrameRendered = true;
        _firstFrameCtrl.add(true);
      case 'videoSize':
        final width = event['width'];
        final height = event['height'];
        if (width is num && height is num) {
          _videoWidth = width.toInt();
          _videoHeight = height.toInt();
          final rotation = event['rotationCorrection'];
          _videoRotationCorrection =
              rotation is num && const [90, 180, 270].contains(rotation)
              ? rotation.toInt()
              : 0;
          // 诊断：issue #11 竖版源在换档后被塞进横向盒子导致拉伸。这里把
          // 原生上报的原始字段全量抛出，用来区分「尺寸本身是编码尺寸」还是
          // 「布局/旋转约定不一致」。
          AppLog.d(
            'video-size',
            'w=$_videoWidth h=$_videoHeight rawRotation=$rotation '
                'applied=$_videoRotationCorrection '
                'formatRotation=${event['formatRotation']} '
                'producerHandles=${event['handlesCropAndRotation']}',
          );
          _videoSizeCtrl.add(Size(width.toDouble(), height.toDouble()));
        }
    }
  }
}
