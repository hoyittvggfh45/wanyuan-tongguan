import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'music_library_store.dart';
import 'native_player.dart';

/// 音乐自带播放器（2026-12-16 用户令：音乐播放不要进听书
/// 界面，要麦动界面、音乐自带播放器）。
///
/// 此前内置源/本地音频点歌都推听书 AudioPage，用户明确不要。
/// 本控制器是音乐自己的播放内核：队列、上下首、暂停、进度、
/// 播放模式（顺序/单曲循环/随机）全在这里，底层仍走既有
/// NativePlayer 纯音频通道（不新增原生通道，热补丁可带），
/// 取流由调用方注入（内置源现取直链、本地文件直达），
/// 不编造地址。版式只借麦动点歌台组织方式自研，不搬代码。
enum MusicPlaybackMode { sequence, repeatOne, shuffle }

extension MusicPlaybackModeLabel on MusicPlaybackMode {
  String get label => switch (this) {
    MusicPlaybackMode.sequence => '顺序播放',
    MusicPlaybackMode.repeatOne => '单曲循环',
    MusicPlaybackMode.shuffle => '随机播放',
  };
}

/// 底层引擎抽象，单测用假引擎，不碰原生通道。
abstract class MusicPlayerEngine {
  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  /// 播放意图（playWhenReady），不是 isPlaying：缓冲时 isPlaying
  /// 为 false，拿它判暂停会把暂停键变成再点一次播放，停不下来。
  Stream<bool> get intentStream;
  Stream<bool> get completedStream;
  Stream<Object> get errorStream;
  Future<void> load(String url);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> dispose();
}

/// NativePlayer 一次 create 只能播一首，切歌换新实例。
class NativeMusicEngine implements MusicPlayerEngine {
  NativePlayer? _player;
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _completed = StreamController<bool>.broadcast();
  final _error = StreamController<Object>.broadcast();
  final List<StreamSubscription<dynamic>> _subs = [];

  void _bind(NativePlayer player) {
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs
      ..clear()
      ..add(player.positionStream.listen(_position.add))
      ..add(player.durationStream.listen(_duration.add))
      ..add(player.playWhenReadyStream.listen(_playing.add))
      ..add(player.completedStream.listen(_completed.add))
      ..add(player.errorStream.listen(_error.add));
  }

  @override
  Stream<Duration> get positionStream => _position.stream;
  @override
  Stream<Duration> get durationStream => _duration.stream;
  @override
  Stream<bool> get intentStream => _playing.stream;
  @override
  Stream<bool> get completedStream => _completed.stream;
  @override
  Stream<Object> get errorStream => _error.stream;

  @override
  Future<void> load(String url) async {
    final old = _player;
    _player = null;
    if (old != null) await old.dispose();
    final player = NativePlayer(audioOnly: true);
    _player = player;
    _bind(player);
    await player.create(url, '');
  }

  @override
  Future<void> play() async => _player?.play();

  @override
  Future<void> pause() async => _player?.pause();

  @override
  Future<void> seek(Duration position) async => _player?.seek(position);

  @override
  Future<void> dispose() async {
    for (final sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    await _player?.dispose();
    _player = null;
    await _position.close();
    await _duration.close();
    await _playing.close();
    await _completed.close();
    await _error.close();
  }
}

/// 一首歌 → 可播地址。取不到抛错，控制器如实显示。
typedef MusicUrlResolver = Future<String> Function(MusicTrack track);

class MusicPlayerController extends ChangeNotifier {
  MusicPlayerController({
    required MusicUrlResolver resolver,
    MusicPlayerEngine? engine,
    Random? random,
  }) : _resolver = resolver,
       _engine = engine ?? NativeMusicEngine(),
       _random = random ?? Random() {
    _subs = [
      _engine.positionStream.listen((value) {
        _position = value;
        notifyListeners();
      }),
      _engine.durationStream.listen((value) {
        _duration = value;
        notifyListeners();
      }),
      _engine.intentStream.listen((value) {
        _playing = value;
        notifyListeners();
      }),
      _engine.completedStream.listen((done) {
        if (done) unawaited(_onCompleted());
      }),
      _engine.errorStream.listen((error) {
        _loading = false;
        _playing = false;
        _error = '播放出错：$error';
        notifyListeners();
      }),
    ];
  }

  final MusicUrlResolver _resolver;
  final MusicPlayerEngine _engine;
  final Random _random;
  late final List<StreamSubscription<dynamic>> _subs;

  List<MusicTrack> _queue = const [];
  int _index = -1;
  bool _playing = false;
  bool _loading = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  MusicPlaybackMode _mode = MusicPlaybackMode.sequence;
  String? _error;
  int _generation = 0;
  bool _disposed = false;

  List<MusicTrack> get queue => _queue;
  int get index => _index;
  MusicTrack? get current =>
      _index >= 0 && _index < _queue.length ? _queue[_index] : null;
  bool get hasTrack => current != null;
  bool get playing => _playing;
  bool get loading => _loading;
  Duration get position => _position;
  Duration get duration => _duration;
  MusicPlaybackMode get mode => _mode;
  String? get error => _error;

  bool isCurrent(MusicTrack track) => current?.key == track.key;

  Future<void> playQueue(List<MusicTrack> tracks, int startIndex) async {
    if (tracks.isEmpty) return;
    _queue = List.unmodifiable(tracks);
    await _playAt(startIndex.clamp(0, tracks.length - 1));
  }

  Future<void> _playAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    final generation = ++_generation;
    _index = index;
    _playing = true;
    _loading = true;
    _error = null;
    _position = Duration.zero;
    _duration = Duration.zero;
    notifyListeners();
    try {
      final url = await _resolver(_queue[index]);
      if (_disposed || generation != _generation) return;
      if (url.trim().isEmpty) throw StateError('取不到播放地址');
      await _engine.load(url);
      if (_disposed || generation != _generation) return;
      await _engine.play();
      if (_disposed || generation != _generation) return;
      _playing = true;
    } catch (e) {
      if (_disposed || generation != _generation) return;
      _playing = false;
      _error = e is StateError ? e.message : '播放失败：$e';
    } finally {
      if (!_disposed && generation == _generation) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  Future<void> toggle() async {
    if (!hasTrack) return;
    if (_playing) {
      // 加载中也要能暂停：作废在飞的起播，免得取流回来又自动出声。
      _generation++;
      _loading = false;
      _playing = false;
      notifyListeners();
      await _engine.pause();
    } else {
      if (_loading) return;
      // 播完停在队尾时再点播放，从头重播当前首。
      if (_duration > Duration.zero && _position >= _duration) {
        await _playAt(_index);
        return;
      }
      await _engine.play();
      _playing = true;
    }
    notifyListeners();
  }

  Future<void> next() async {
    if (_queue.isEmpty) return;
    await _playAt(_nextIndex(manual: true));
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    // 已播超过 3 秒先回本首开头，与主流音乐播放器一致。
    if (_position > const Duration(seconds: 3)) {
      await seek(Duration.zero);
      return;
    }
    await _playAt((_index - 1 + _queue.length) % _queue.length);
  }

  int _nextIndex({required bool manual}) {
    if (_queue.length == 1) return 0;
    return switch (_mode) {
      MusicPlaybackMode.repeatOne =>
        manual ? (_index + 1) % _queue.length : _index,
      MusicPlaybackMode.shuffle => _randomIndex(),
      MusicPlaybackMode.sequence => (_index + 1) % _queue.length,
    };
  }

  int _randomIndex() {
    var next = _random.nextInt(_queue.length);
    if (next == _index) next = (next + 1) % _queue.length;
    return next;
  }

  Future<void> _onCompleted() async {
    if (_disposed || _queue.isEmpty) return;
    // 顺序模式播到队尾停住，不绕回第一首无限循环。
    if (_mode == MusicPlaybackMode.sequence && _index >= _queue.length - 1) {
      _playing = false;
      notifyListeners();
      return;
    }
    await _playAt(_nextIndex(manual: false));
  }

  Future<void> seek(Duration position) async {
    final target = position < Duration.zero
        ? Duration.zero
        : (_duration > Duration.zero && position > _duration
              ? _duration
              : position);
    _position = target;
    notifyListeners();
    await _engine.seek(target);
  }

  void cycleMode() {
    _mode = switch (_mode) {
      MusicPlaybackMode.sequence => MusicPlaybackMode.repeatOne,
      MusicPlaybackMode.repeatOne => MusicPlaybackMode.shuffle,
      MusicPlaybackMode.shuffle => MusicPlaybackMode.sequence,
    };
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    unawaited(_engine.dispose());
    super.dispose();
  }
}

/// LRC 歌词一行。只解析源真回的歌词，不编造。
class MusicLyricLine {
  const MusicLyricLine(this.at, this.text);
  final Duration at;
  final String text;
}

List<MusicLyricLine> parseLrc(String body) {
  final lines = <MusicLyricLine>[];
  final stamp = RegExp(r'\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]');
  for (final raw in body.split('\n')) {
    final matches = stamp.allMatches(raw).toList();
    if (matches.isEmpty) continue;
    final text = raw.replaceAll(stamp, '').trim();
    if (text.isEmpty) continue;
    for (final match in matches) {
      final minutes = int.parse(match.group(1)!);
      final seconds = int.parse(match.group(2)!);
      final frac = match.group(3) ?? '0';
      final millis = int.parse(frac.padRight(3, '0').substring(0, 3));
      lines.add(
        MusicLyricLine(
          Duration(minutes: minutes, seconds: seconds, milliseconds: millis),
          text,
        ),
      );
    }
  }
  lines.sort((a, b) => a.at.compareTo(b.at));
  return lines;
}

/// 当前进度对应歌词行下标，没有返回 -1。
int lyricIndexAt(List<MusicLyricLine> lines, Duration position) {
  var index = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].at <= position) {
      index = i;
    } else {
      break;
    }
  }
  return index;
}
