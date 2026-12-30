import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'native_player.dart';
import 'novel_tts_preferences.dart';

/// 听书场景音效（2026-12-30 用户令：抗战小说要有真实枪声炮声
/// 场景声音、现场说书那种）。素材全部程序自合成（噪声塑形+
/// 低频轰鸣+短促爆裂），不搬任何有版权录音；生成 30 秒循环
/// wav 落应用存储，独立播放器低音量混在旁白下面，暂停/切章
/// 跟随听书播放状态同步，音量不盖人声。
enum SceneAmbienceKind {
  battlefield('battlefield', '战场枪炮'),
  rainNight('rain', '雨夜'),
  windSnow('wind', '风雪'),
  forest('forest', '山林'),
  city('city', '城市街道'),
  seaside('sea', '海边'),
  indoor('indoor', '室内安静');

  const SceneAmbienceKind(this.id, this.label);
  final String id;
  final String label;

  static SceneAmbienceKind? fromId(String? id) {
    for (final kind in values) {
      if (kind.id == id) return kind;
    }
    return null;
  }
}

const _sceneKeywords = <SceneAmbienceKind, List<String>>{
  SceneAmbienceKind.battlefield: [
    '抗战',
    '战场',
    '枪声',
    '炮弹',
    '炮声',
    '机枪',
    '冲锋',
    '战壕',
    '鬼子',
    '八路',
    '子弹',
    '爆炸',
    '轰炸',
    '狙击',
    '部队',
    '军人',
    '士兵',
    '团长',
    '连长',
    '营长',
    '司令',
  ],
  SceneAmbienceKind.rainNight: [
    '雨夜',
    '下雨',
    '雨声',
    '暴雨',
    '雷声',
    '闪电',
    '雨幕',
    '淋雨',
    '屋檐',
  ],
  SceneAmbienceKind.windSnow: ['风雪', '大雪', '雪花', '寒风', '北风', '冰雪', '雪地', '狂风'],
  SceneAmbienceKind.forest: [
    '山林',
    '森林',
    '树林',
    '山间',
    '鸟鸣',
    '溪流',
    '竹林',
    '深山',
    '林间',
  ],
  SceneAmbienceKind.city: [
    '街道',
    '城市',
    '马路',
    '汽车',
    '人群',
    '市场',
    '商场',
    '车站',
    '都市',
    '霓虹',
  ],
  SceneAmbienceKind.seaside: ['海边', '海浪', '大海', '沙滩', '海风', '渔船', '码头', '浪花'],
  SceneAmbienceKind.indoor: [
    '房间',
    '屋里',
    '室内',
    '客厅',
    '卧室',
    '书房',
    '茶馆',
    '酒楼',
    '客栈',
  ],
};

/// 按正文关键词计分判场景：命中最多的胜出，全不命中回 null
/// （不硬塞环境声）。战场权重最高——抗战文里雨雪山林词也会
/// 出现，但枪炮才是用户要的现场感。
SceneAmbienceKind? detectSceneAmbience(String text) {
  if (text.isEmpty) return null;
  SceneAmbienceKind? best;
  var bestScore = 0;
  for (final entry in _sceneKeywords.entries) {
    var score = 0;
    for (final keyword in entry.value) {
      var at = text.indexOf(keyword);
      while (at >= 0 && score < 60) {
        score += entry.key == SceneAmbienceKind.battlefield ? 3 : 2;
        at = text.indexOf(keyword, at + keyword.length);
      }
    }
    if (score > bestScore) {
      bestScore = score;
      best = entry.key;
    }
  }
  return bestScore >= 3 ? best : null;
}

/// 生成一段循环场景 wav（16bit PCM 单声道 22050Hz，30 秒）。
/// 确定性种子：同一场景每次生成同一文件，缓存可复用。
Uint8List synthesizeSceneWav(
  SceneAmbienceKind kind, {
  int seconds = 30,
  int sampleRate = 22050,
}) {
  final total = seconds * sampleRate;
  final samples = Float64List(total);
  final random = Random(0x5eed + kind.index * 7919);

  // 基础底噪：棕噪（低频隆隆）+ 白噪经一阶低通（雨/风/浪）。
  var brown = 0.0;
  var low = 0.0;
  final noise = Float64List(total);
  final rumble = Float64List(total);
  for (var i = 0; i < total; i++) {
    final white = random.nextDouble() * 2 - 1;
    brown = (brown + 0.02 * white) / 1.02;
    rumble[i] = brown * 3.5;
    low += 0.18 * (white - low);
    noise[i] = low;
  }

  double swell(double t, double period, double phase) =>
      0.5 + 0.5 * sin(2 * pi * (t / period + phase));

  void addBurst(
    double atSeconds,
    double duration,
    double amplitude,
    double decay,
    double lowpass,
  ) {
    final start = (atSeconds * sampleRate).round();
    final length = (duration * sampleRate).round();
    var state = 0.0;
    for (var i = 0; i < length && start + i < total; i++) {
      final white = random.nextDouble() * 2 - 1;
      state += lowpass * (white - state);
      final env = exp(-decay * i / sampleRate);
      samples[start + i] += state * amplitude * env;
    }
  }

  void addBoom(double atSeconds, double amplitude, double freq) {
    final start = (atSeconds * sampleRate).round();
    final length = (2.2 * sampleRate).round();
    for (var i = 0; i < length && start + i < total; i++) {
      final t = i / sampleRate;
      final env = exp(-2.6 * t) * min(1.0, t * 40);
      samples[start + i] +=
          sin(2 * pi * freq * t) * amplitude * env +
          rumble[start + i] * amplitude * 0.7 * env;
    }
  }

  void addChirp(double atSeconds, double baseFreq) {
    final start = (atSeconds * sampleRate).round();
    final length = (0.22 * sampleRate).round();
    for (var i = 0; i < length && start + i < total; i++) {
      final t = i / sampleRate;
      final freq = baseFreq * (1 + 0.35 * sin(2 * pi * 9 * t));
      final env = sin(pi * i / length);
      samples[start + i] += sin(2 * pi * freq * t) * 0.05 * env;
    }
  }

  for (var i = 0; i < total; i++) {
    final t = i / sampleRate;
    samples[i] += switch (kind) {
      SceneAmbienceKind.battlefield => rumble[i] * 0.16 + noise[i] * 0.03,
      SceneAmbienceKind.rainNight =>
        noise[i] * 0.5 + rumble[i] * 0.08 * swell(t, 17, 0),
      SceneAmbienceKind.windSnow =>
        noise[i] * (0.25 + 0.55 * swell(t, 7, 0.2)) + rumble[i] * 0.1,
      SceneAmbienceKind.forest => noise[i] * 0.14 + rumble[i] * 0.04,
      SceneAmbienceKind.city =>
        rumble[i] * 0.3 + noise[i] * 0.12 * swell(t, 5, 0.4),
      SceneAmbienceKind.seaside =>
        noise[i] * (0.15 + 0.6 * pow(swell(t, 9, 0), 2)) + rumble[i] * 0.12,
      SceneAmbienceKind.indoor => rumble[i] * 0.05 + noise[i] * 0.02,
    };
  }

  switch (kind) {
    case SceneAmbienceKind.battlefield:
      // 远近枪声：短促爆裂（高频、快衰减）成串，远炮低频轰鸣。
      var at = 0.4;
      while (at < seconds - 1) {
        final burstCount = 2 + random.nextInt(6);
        for (var b = 0; b < burstCount; b++) {
          addBurst(
            at + b * (0.11 + random.nextDouble() * 0.08),
            0.09,
            0.55 + random.nextDouble() * 0.4,
            55,
            0.85,
          );
        }
        at += 1.2 + random.nextDouble() * 3.2;
      }
      at = 1.0;
      while (at < seconds - 2.5) {
        addBoom(
          at,
          0.5 + random.nextDouble() * 0.35,
          42 + random.nextDouble() * 22,
        );
        at += 3.5 + random.nextDouble() * 5;
      }
    case SceneAmbienceKind.rainNight:
      var at = 4.0;
      while (at < seconds - 3) {
        addBoom(at, 0.22, 55);
        at += 9 + random.nextDouble() * 8;
      }
    case SceneAmbienceKind.forest:
      var at = 0.8;
      while (at < seconds - 1) {
        addChirp(at, 2600 + random.nextDouble() * 1600);
        at += 1.4 + random.nextDouble() * 3;
      }
    case SceneAmbienceKind.city:
      var at = 2.0;
      while (at < seconds - 2) {
        // 远处车流掠过：噪声包络隆起。
        addBurst(at, 1.6, 0.16, 1.4, 0.12);
        at += 4 + random.nextDouble() * 5;
      }
    case SceneAmbienceKind.indoor:
      // 挂钟滴答，极轻。
      for (var at = 0.5; at < seconds; at += 1.0) {
        addBurst(at, 0.03, 0.06, 90, 0.9);
      }
    case SceneAmbienceKind.windSnow:
    case SceneAmbienceKind.seaside:
      break;
  }

  // 循环接缝淡入淡出 0.4 秒，防咔哒。
  final fade = (0.4 * sampleRate).round();
  for (var i = 0; i < fade; i++) {
    final gain = i / fade;
    samples[i] *= gain;
    samples[total - 1 - i] *= gain;
  }

  final bytes = BytesBuilder();
  final header = ByteData(44);
  void writeAscii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      header.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  writeAscii(0, 'RIFF');
  header.setUint32(4, 36 + total * 2, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  writeAscii(36, 'data');
  header.setUint32(40, total * 2, Endian.little);
  bytes.add(header.buffer.asUint8List());
  final pcm = ByteData(total * 2);
  for (var i = 0; i < total; i++) {
    final value = (samples[i].clamp(-1.0, 1.0) * 32767).round();
    pcm.setInt16(i * 2, value, Endian.little);
  }
  bytes.add(pcm.buffer.asUint8List());
  return bytes.takeBytes();
}

/// 场景声混音器：独立播放器循环低音量，跟随听书播放/暂停。
/// 听书控制器在起播/暂停/结束时调 [syncPlaying]；章节正文
/// 判出场景后调 [setScene]。开关与强度读听书音色偏好。
class SceneAmbienceMixer {
  SceneAmbienceMixer._();
  static final SceneAmbienceMixer instance = SceneAmbienceMixer._();

  NativePlayer? _player;
  SceneAmbienceKind? _scene;
  bool _wantPlaying = false;
  bool _starting = false;
  StreamSubscription<dynamic>? _completedSub;

  SceneAmbienceKind? get scene => _scene;

  static Future<Directory> packDirectory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/scene_ambience_pack');
    await dir.create(recursive: true);
    return dir;
  }

  /// 场景音效包：全部场景 wav 本机生成落盘（离线可用），
  /// 返回总字节数。已生成的不重做。
  static Future<int> ensurePack({
    void Function(double progress)? onProgress,
  }) async {
    final dir = await packDirectory();
    var total = 0;
    for (var i = 0; i < SceneAmbienceKind.values.length; i++) {
      final kind = SceneAmbienceKind.values[i];
      final file = File('${dir.path}/${kind.id}.wav');
      if (!await file.exists() || await file.length() == 0) {
        await file.writeAsBytes(synthesizeSceneWav(kind), flush: true);
      }
      total += await file.length();
      onProgress?.call((i + 1) / SceneAmbienceKind.values.length);
    }
    return total;
  }

  static Future<int> packBytes() async {
    final dir = await packDirectory();
    var total = 0;
    for (final kind in SceneAmbienceKind.values) {
      final file = File('${dir.path}/${kind.id}.wav');
      if (await file.exists()) total += await file.length();
    }
    return total;
  }

  static Future<bool> packReady() async {
    final dir = await packDirectory();
    for (final kind in SceneAmbienceKind.values) {
      final file = File('${dir.path}/${kind.id}.wav');
      if (!await file.exists() || await file.length() == 0) return false;
    }
    return true;
  }

  static Future<void> deletePack() async {
    await instance.stop();
    final dir = await packDirectory();
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  Future<File> _sceneFile(SceneAmbienceKind kind) async {
    final dir = await packDirectory();
    final file = File('${dir.path}/${kind.id}.wav');
    if (!await file.exists() || await file.length() == 0) {
      await file.writeAsBytes(synthesizeSceneWav(kind), flush: true);
    }
    return file;
  }

  /// 章节场景（自动判定或手动选择）。null 表示本章无场景声。
  Future<void> setScene(SceneAmbienceKind? kind) async {
    if (kind == _scene) return;
    _scene = kind;
    await _restartIfNeeded();
  }

  /// 听书播放状态同步：播则场景声起、停则场景声停。
  Future<void> syncPlaying(bool playing) async {
    _wantPlaying = playing;
    if (!playing) {
      try {
        await _player?.pause();
      } catch (_) {}
      return;
    }
    await _restartIfNeeded();
  }

  Future<void> stop() async {
    _wantPlaying = false;
    _scene = null;
    await _completedSub?.cancel();
    _completedSub = null;
    final player = _player;
    _player = null;
    try {
      await player?.dispose();
    } catch (_) {}
  }

  Future<void> _restartIfNeeded() async {
    final prefs = NovelTtsPreferences.current;
    final kind = SceneAmbienceKind.fromId(prefs.sceneManualId) ?? _scene;
    if (!_wantPlaying || !prefs.sceneEnabled || kind == null) {
      try {
        await _player?.pause();
      } catch (_) {}
      return;
    }
    if (_starting) return;
    _starting = true;
    try {
      final old = _player;
      _player = null;
      await _completedSub?.cancel();
      _completedSub = null;
      try {
        await old?.dispose();
      } catch (_) {}
      final file = await _sceneFile(kind);
      // ambience 标记豁免播放互斥门禁：它就是混在旁白下的，
      // 不能被旁白起播顶停、也不能顶停旁白。
      final player = NativePlayer(audioOnly: true, ambience: true);
      _player = player;
      await player.create('file://${file.path}', '');
      // 强度 0..1 映射音量 0.04..0.32，恒低于人声不盖字。
      await player.setVolume(0.04 + prefs.sceneIntensity * 0.28);
      _completedSub = player.completedStream.listen((completed) async {
        if (!completed || !identical(_player, player)) return;
        try {
          await player.seek(Duration.zero);
          if (_wantPlaying) await player.play();
        } catch (_) {}
      });
      if (_wantPlaying) await player.play();
    } catch (_) {
      // 场景声起不来不挡听书正文。
    } finally {
      _starting = false;
    }
  }

  /// 开关/强度/手动场景改动后即时生效。
  Future<void> refresh() => _restartIfNeeded();
}
