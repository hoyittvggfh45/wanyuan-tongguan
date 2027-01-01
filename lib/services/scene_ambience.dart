import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'audio_subtitle_synth.dart';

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
    '阵地',
    '掩体',
    '步枪',
    '手榴弹',
    '迫击炮',
    '坦克',
    '敌军',
    '战斗',
    '开火',
    '枪口',
    '弹药',
    '战火',
    '硝烟',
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
    '雨点',
    '大雨',
    '雨水',
    '淋湿',
    '打雷',
  ],
  SceneAmbienceKind.windSnow: [
    '风雪',
    '大雪',
    '雪花',
    '寒风',
    '北风',
    '冰雪',
    '雪地',
    '狂风',
    '大风',
    '冷风',
    '风声',
    '呼啸',
    '积雪',
  ],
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
    '鸟叫',
    '虫鸣',
    '草丛',
    '树木',
    '山上',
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
    '街上',
    '路边',
    '车流',
    '喇叭声',
    '行人',
  ],
  SceneAmbienceKind.seaside: [
    '海边',
    '海浪',
    '大海',
    '沙滩',
    '海风',
    '渔船',
    '码头',
    '浪花',
    '海面',
    '海岸',
    '浪涛',
  ],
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
    '屋内',
    '房内',
    '桌边',
    '床边',
    '安静的房间',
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

  return _wavFromSamples(samples, sampleRate);
}

/// 一次性拟声音效：播到拟声句叠一记，不整章循环。
enum SceneOneShot {
  gunfire('gunfire', '枪声'),
  cannon('cannon', '炮声'),
  aircraft('aircraft', '飞机轰鸣'),
  footsteps('footsteps', '脚步声'),
  knock('knock', '敲门声'),
  phone('phone', '电话铃'),
  bird('bird', '鸟鸣'),
  thunder('thunder', '雷声');

  const SceneOneShot(this.id, this.label);
  final String id;
  final String label;
}

/// 拟声/动作触发表：命中即叠一次性音效，并给所在句定场景。
/// 顺序有讲究：飞机在炮声前，「飞机轰鸣」不误判成炮轰。
const _oneShotTriggers = <(SceneOneShot, SceneAmbienceKind?, List<String>)>[
  (
    SceneOneShot.aircraft,
    SceneAmbienceKind.battlefield,
    ['飞机', '轰炸机', '投弹', '俯冲', '螺旋桨'],
  ),
  (
    SceneOneShot.gunfire,
    SceneAmbienceKind.battlefield,
    ['哒哒', '突突', '枪声', '开枪', '枪响', '射击', '机枪', '砰砰', '枪口'],
  ),
  (
    SceneOneShot.cannon,
    SceneAmbienceKind.battlefield,
    ['轰轰', '轰隆', '炮声', '炮弹', '爆炸', '炸响', '迫击炮', '手榴弹'],
  ),
  (SceneOneShot.thunder, SceneAmbienceKind.rainNight, ['雷声', '打雷', '闪电']),
  (SceneOneShot.bird, SceneAmbienceKind.forest, ['鸟鸣', '鸟叫', '鸟儿叫']),
  (SceneOneShot.knock, SceneAmbienceKind.indoor, ['敲门', '敲了敲门']),
  (
    SceneOneShot.phone,
    SceneAmbienceKind.indoor,
    ['电话铃', '手机响', '铃声响', '电话响', '手机铃'],
  ),
  (SceneOneShot.footsteps, null, ['脚步声', '脚步']),
];

/// 时间线上一句的场景判定。
class SceneTimelineCue {
  const SceneTimelineCue({
    required this.index,
    required this.text,
    required this.startChar,
    required this.endChar,
    required this.kind,
    required this.intensity,
    required this.oneShots,
    required this.carried,
  });

  final int index;
  final String text;
  final int startChar;
  final int endChar;

  /// null = 无场景线索且余韵已散，安静不硬凑。
  final SceneAmbienceKind? kind;

  /// 0..1：关键词越密/拟声越强，环境声越足。
  final double intensity;
  final List<SceneOneShot> oneShots;

  /// 本句无新线索、靠上一场景余韵渐弱延续。
  final bool carried;

  String get label {
    final base = kind?.label ?? '安静';
    if (oneShots.isEmpty) return base;
    return '$base · ${oneShots.map((s) => s.label).join('、')}';
  }
}

/// 本章场景音效时间线：逐句判定，绑字幕句号/播放进度推进。
/// 切句与字幕轨同一套 [SubtitleSynthesis.splitSentences]，
/// 句号与字幕 cue 一一对应，播到哪句切哪类环境声。
class SceneTimeline {
  const SceneTimeline(this.cues, this.totalChars);

  final List<SceneTimelineCue> cues;
  final int totalChars;

  bool get isEmpty => cues.isEmpty;

  SceneTimelineCue? cueAtIndex(int index) =>
      index >= 0 && index < cues.length ? cues[index] : null;

  /// 字幕还没载入时按播放比例折算句号（字符均摊，与字幕估算同口径）。
  SceneTimelineCue? cueAtFraction(double fraction) {
    if (cues.isEmpty || totalChars <= 0) return null;
    final char = (fraction.clamp(0.0, 1.0) * totalChars).floor();
    var found = cues.first;
    for (final cue in cues) {
      if (cue.startChar > char) break;
      found = cue;
    }
    return found;
  }
}

/// 逐句判场景：拟声触发优先，其次关键词计分；无线索句靠
/// 上一场景余韵渐弱（每句乘 0.55），连着 3 句无线索散到安静，
/// 不整章一类循环硬凑（2026-12-30 用户真机视频令：场景音效
/// 要根据小说文字来播放环境音效）。
SceneTimeline buildSceneTimeline(String text) {
  final sentences = SubtitleSynthesis.splitSentences(text);
  final cues = <SceneTimelineCue>[];
  var offset = 0;
  SceneAmbienceKind? prevKind;
  var prevIntensity = 0.0;
  var carryRun = 0;
  for (var i = 0; i < sentences.length; i++) {
    final sentence = sentences[i];
    final shots = <SceneOneShot>[];
    SceneAmbienceKind? triggerKind;
    for (final (shot, kind, words) in _oneShotTriggers) {
      if (words.any(sentence.contains)) {
        shots.add(shot);
        triggerKind ??= kind;
      }
    }
    // 关键词计分（单句口径：一个强词就够定场景）。
    SceneAmbienceKind? bestKind;
    var bestScore = 0;
    var bestHits = 0;
    for (final entry in _sceneKeywords.entries) {
      var hits = 0;
      for (final keyword in entry.value) {
        var at = sentence.indexOf(keyword);
        while (at >= 0) {
          hits++;
          at = sentence.indexOf(keyword, at + keyword.length);
        }
      }
      final score = hits * (entry.key == SceneAmbienceKind.battlefield ? 3 : 2);
      if (score > bestScore) {
        bestScore = score;
        bestHits = hits;
        bestKind = entry.key;
      }
    }
    SceneAmbienceKind? kind;
    double intensity;
    var carried = false;
    if (shots.isNotEmpty) {
      kind = triggerKind ?? bestKind ?? prevKind;
      intensity = 1;
      carryRun = 0;
    } else if (bestKind != null && bestScore >= 2) {
      kind = bestKind;
      intensity = (0.5 + 0.16 * bestHits).clamp(0.5, 1.0);
      carryRun = 0;
    } else if (prevKind != null && carryRun < 3) {
      kind = prevKind;
      carryRun++;
      intensity = prevIntensity * pow(0.55, carryRun).toDouble();
      carried = true;
      if (intensity < 0.08) {
        kind = null;
        intensity = 0;
      }
    } else {
      kind = null;
      intensity = 0;
      carryRun = 0;
    }
    if (kind != null && !carried) {
      prevKind = kind;
      prevIntensity = intensity;
    } else if (kind == null) {
      prevKind = null;
      prevIntensity = 0;
    }
    cues.add(
      SceneTimelineCue(
        index: i,
        text: sentence,
        startChar: offset,
        endChar: offset + sentence.length,
        kind: kind,
        intensity: intensity,
        oneShots: shots,
        carried: carried,
      ),
    );
    offset += sentence.length;
  }
  return SceneTimeline(cues, offset);
}

/// 一次性拟声 wav 自合成（16bit PCM 单声道 22050Hz）。
Uint8List synthesizeOneShotWav(SceneOneShot shot, {int sampleRate = 22050}) {
  final seconds = switch (shot) {
    SceneOneShot.aircraft => 3.0,
    SceneOneShot.cannon => 2.4,
    SceneOneShot.thunder => 2.6,
    SceneOneShot.phone => 2.0,
    SceneOneShot.gunfire => 1.6,
    SceneOneShot.footsteps => 1.8,
    SceneOneShot.bird => 1.4,
    SceneOneShot.knock => 1.2,
  };
  final total = (seconds * sampleRate).round();
  final samples = Float64List(total);
  final random = Random(0xbeef + shot.index * 104729);
  var brown = 0.0;
  final rumble = Float64List(total);
  for (var i = 0; i < total; i++) {
    final white = random.nextDouble() * 2 - 1;
    brown = (brown + 0.02 * white) / 1.02;
    rumble[i] = brown * 3.5;
  }
  void burst(double at, double dur, double amp, double decay, double lp) {
    final start = (at * sampleRate).round();
    final length = (dur * sampleRate).round();
    var state = 0.0;
    for (var i = 0; i < length && start + i < total; i++) {
      final white = random.nextDouble() * 2 - 1;
      state += lp * (white - state);
      samples[start + i] += state * amp * exp(-decay * i / sampleRate);
    }
  }

  void boom(double at, double amp, double freq, double decay) {
    final start = (at * sampleRate).round();
    final length = ((seconds - at) * sampleRate).round();
    for (var i = 0; i < length && start + i < total; i++) {
      final t = i / sampleRate;
      final env = exp(-decay * t) * min(1.0, t * 40);
      samples[start + i] +=
          sin(2 * pi * freq * t) * amp * env +
          rumble[start + i] * amp * 0.8 * env;
    }
  }

  void tone(double at, double dur, double freq, double amp) {
    final start = (at * sampleRate).round();
    final length = (dur * sampleRate).round();
    for (var i = 0; i < length && start + i < total; i++) {
      final t = i / sampleRate;
      final env = sin(pi * i / length);
      samples[start + i] += sin(2 * pi * freq * t) * amp * env;
    }
  }

  switch (shot) {
    case SceneOneShot.gunfire:
      for (var b = 0; b < 9; b++) {
        burst(0.05 + b * 0.13, 0.09, 0.95, 55, 0.85);
      }
      boom(0.05, 0.18, 70, 6);
    case SceneOneShot.cannon:
      burst(0.02, 0.25, 0.9, 18, 0.5);
      boom(0.02, 0.85, 46, 2.2);
      boom(0.9, 0.4, 55, 2.8);
    case SceneOneShot.aircraft:
      var low = 0.0;
      for (var i = 0; i < total; i++) {
        final t = i / sampleRate;
        final white = random.nextDouble() * 2 - 1;
        low += 0.06 * (white - low);
        final env = sin(pi * t / seconds);
        samples[i] +=
            low * 1.5 * env +
            sin(2 * pi * (68 + 26 * t) * t) * 0.16 * env +
            rumble[i] * 0.3 * env;
      }
    case SceneOneShot.footsteps:
      for (var b = 0; b < 5; b++) {
        burst(0.1 + b * 0.36, 0.12, 0.5, 26, 0.16);
      }
    case SceneOneShot.knock:
      for (var b = 0; b < 3; b++) {
        burst(0.08 + b * 0.34, 0.08, 0.85, 42, 0.3);
        boom(0.08 + b * 0.34, 0.3, 120, 16);
      }
    case SceneOneShot.phone:
      for (var ring = 0; ring < 2; ring++) {
        for (var b = 0; b < 4; b++) {
          tone(0.1 + ring * 1.0 + b * 0.16, 0.12, 1560, 0.14);
        }
      }
    case SceneOneShot.bird:
      for (var b = 0; b < 4; b++) {
        final at = 0.08 + b * 0.32;
        final start = (at * sampleRate).round();
        final length = (0.2 * sampleRate).round();
        final base = 2800 + random.nextDouble() * 1200;
        for (var i = 0; i < length && start + i < total; i++) {
          final t = i / sampleRate;
          final freq = base * (1 + 0.35 * sin(2 * pi * 9 * t));
          samples[start + i] +=
              sin(2 * pi * freq * t) * 0.09 * sin(pi * i / length);
        }
      }
    case SceneOneShot.thunder:
      burst(0.03, 0.4, 0.7, 10, 0.35);
      boom(0.03, 0.7, 52, 1.8);
  }
  final fade = (0.05 * sampleRate).round();
  for (var i = 0; i < fade && i < total; i++) {
    samples[total - 1 - i] *= i / fade;
  }
  return _wavFromSamples(samples, sampleRate);
}

Uint8List _wavFromSamples(Float64List samples, int sampleRate) {
  final total = samples.length;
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
    pcm.setInt16(
      i * 2,
      (samples[i].clamp(-1.0, 1.0) * 32767).round(),
      Endian.little,
    );
  }
  bytes.add(pcm.buffer.asUint8List());
  return bytes.takeBytes();
}

/// 场景声混音器：独立播放器循环低音量，逐句跟随正文时间线
/// 交叉淡入淡出切环境类，拟声句叠一次性音效；手动选场景
/// 锁定一类不跟随。听书控制器在位置推进时调
/// [syncScenePosition]、起播/暂停调 [syncPlaying]。
class SceneAmbienceMixer {
  SceneAmbienceMixer._();
  static final SceneAmbienceMixer instance = SceneAmbienceMixer._();

  NativePlayer? _loopPlayer;
  SceneAmbienceKind? _loopKind;
  double _loopVolume = 0;
  StreamSubscription<dynamic>? _completedSub;
  Timer? _fadeTimer;
  int _applyGeneration = 0;
  final List<NativePlayer> _oneShotPlayers = [];

  /// 各章时间线（预合成下一章先登记不激活，播到那章才切）。
  final Map<String, SceneTimeline> _timelines = {};
  String? _activeItemId;
  int _cueIndex = -1;
  SceneTimelineCue? _cue;
  bool _wantPlaying = false;

  /// 声音设置明示当前场景（自动跟随/手动锁定/安静）。
  final ValueNotifier<String> currentLabel = ValueNotifier('安静');

  SceneAmbienceKind? get scene => _cue?.kind;
  SceneTimelineCue? get cue => _cue;

  static Future<Directory> packDirectory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/scene_ambience_pack');
    await dir.create(recursive: true);
    return dir;
  }

  /// 场景音效包：全部场景循环 + 一次性拟声 wav 本机生成落盘
  /// （离线可用），返回总字节数。已生成的不重做。
  static Future<int> ensurePack({
    void Function(double progress)? onProgress,
  }) async {
    final dir = await packDirectory();
    final jobs = <(String, Uint8List Function())>[
      for (final kind in SceneAmbienceKind.values)
        ('${kind.id}.wav', () => synthesizeSceneWav(kind)),
      for (final shot in SceneOneShot.values)
        ('shot_${shot.id}.wav', () => synthesizeOneShotWav(shot)),
    ];
    var total = 0;
    for (var i = 0; i < jobs.length; i++) {
      final file = File('${dir.path}/${jobs[i].$1}');
      if (!await file.exists() || await file.length() == 0) {
        await file.writeAsBytes(jobs[i].$2(), flush: true);
      }
      total += await file.length();
      onProgress?.call((i + 1) / jobs.length);
    }
    return total;
  }

  static Future<int> packBytes() async {
    final dir = await packDirectory();
    var total = 0;
    if (!await dir.exists()) return 0;
    await for (final entry in dir.list()) {
      if (entry is File) total += await entry.length();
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

  Future<File> _oneShotFile(SceneOneShot shot) async {
    final dir = await packDirectory();
    final file = File('${dir.path}/shot_${shot.id}.wav');
    if (!await file.exists() || await file.length() == 0) {
      await file.writeAsBytes(synthesizeOneShotWav(shot), flush: true);
    }
    return file;
  }

  /// 登记一章的时间线（取流/预合成时调）。不立即激活——
  /// 预合成下一章不能把正在播的这章场景顶掉；控制器位置
  /// 推进报到该章 itemId 时才切过去。
  void registerTimeline(String itemId, SceneTimeline timeline) {
    _timelines[itemId] = timeline;
    // 只留最近几章，防长书内存涨。
    while (_timelines.length > 4) {
      final oldest = _timelines.keys.firstWhere(
        (key) => key != _activeItemId && key != itemId,
        orElse: () => _timelines.keys.first,
      );
      _timelines.remove(oldest);
    }
  }

  /// 旧口径兼容：整章一个场景（无时间线时）。
  Future<void> setScene(SceneAmbienceKind? kind) async {
    _cue = kind == null
        ? null
        : SceneTimelineCue(
            index: 0,
            text: '',
            startChar: 0,
            endChar: 0,
            kind: kind,
            intensity: 0.8,
            oneShots: const [],
            carried: false,
          );
    _cueIndex = -1;
    await _apply();
  }

  /// 播放位置推进：切到当前句的场景，拟声句叠一次性音效。
  /// [cueIndex] 是字幕句号（与时间线同切句），-1 时按
  /// [fraction] 折算。跳播（句号大跳）不补拟声，只切环境。
  void syncScenePosition(
    String itemId, {
    required int cueIndex,
    required double fraction,
  }) {
    final timeline = _timelines[itemId];
    if (timeline == null || timeline.isEmpty) return;
    final chapterChanged = _activeItemId != itemId;
    if (chapterChanged) {
      _activeItemId = itemId;
      _cueIndex = -1;
      _cue = null;
    }
    final cue =
        timeline.cueAtIndex(cueIndex) ?? timeline.cueAtFraction(fraction);
    if (cue == null || cue.index == _cueIndex) return;
    final naturalAdvance = _cueIndex < 0 || cue.index == _cueIndex + 1;
    _cueIndex = cue.index;
    _cue = cue;
    unawaited(_apply());
    if (naturalAdvance && _wantPlaying) {
      for (final shot in cue.oneShots) {
        unawaited(_playOneShot(shot));
      }
    }
  }

  /// 听书播放状态同步：播则场景声起、停则场景声停。
  Future<void> syncPlaying(bool playing) async {
    _wantPlaying = playing;
    if (!playing) {
      _fadeTimer?.cancel();
      try {
        await _loopPlayer?.pause();
      } catch (_) {}
      for (final player in [..._oneShotPlayers]) {
        try {
          await player.pause();
        } catch (_) {}
      }
      return;
    }
    await _apply();
  }

  Future<void> stop() async {
    _wantPlaying = false;
    _cue = null;
    _cueIndex = -1;
    _activeItemId = null;
    _timelines.clear();
    currentLabel.value = '安静';
    _fadeTimer?.cancel();
    await _completedSub?.cancel();
    _completedSub = null;
    final player = _loopPlayer;
    _loopPlayer = null;
    _loopKind = null;
    _loopVolume = 0;
    try {
      await player?.dispose();
    } catch (_) {}
    for (final shot in [..._oneShotPlayers]) {
      try {
        await shot.dispose();
      } catch (_) {}
    }
    _oneShotPlayers.clear();
  }

  /// 开关/强度/手动场景改动后即时生效。
  Future<void> refresh() => _apply();

  /// 场景循环音量：35% 强度也要听得见现场感（旧公式 0.04+0.35*0.28
  /// ≈0.14 再乘句强度只剩 0.07，用户报没有环境声），抬到
  /// 0.10+强度*0.45，55% 默认约 0.35 乘句强度，不盖人声。
  static double loopVolumeFor(double intensity, double cueIntensity) =>
      (0.10 + intensity.clamp(0.0, 1.0) * 0.45) * cueIntensity;

  double _baseVolume(NovelTtsPreferences prefs) =>
      loopVolumeFor(prefs.sceneIntensity, 1);

  Future<void> _playOneShot(SceneOneShot shot) async {
    final prefs = NovelTtsPreferences.current;
    // 手动锁定场景时不叠拟声（用户要的就是锁定那一类）。
    if (!prefs.sceneEnabled || prefs.sceneManualId != null) return;
    try {
      final file = await _oneShotFile(shot);
      final player = NativePlayer(audioOnly: true, ambience: true);
      _oneShotPlayers.add(player);
      await player.create('file://${file.path}', '');
      await player.setVolume((_baseVolume(prefs) * 1.7).clamp(0.0, 0.5));
      if (!_wantPlaying) {
        _oneShotPlayers.remove(player);
        await player.dispose();
        return;
      }
      await player.play();
      // 播完自清理；completed 没来也有定时兜底不漏播放器。
      Timer(const Duration(seconds: 5), () async {
        _oneShotPlayers.remove(player);
        try {
          await player.dispose();
        } catch (_) {}
      });
    } catch (_) {
      // 拟声起不来不挡听书正文。
    }
  }

  Future<void> _apply() async {
    final prefs = NovelTtsPreferences.current;
    final manual = SceneAmbienceKind.fromId(prefs.sceneManualId);
    final kind = manual ?? _cue?.kind;
    final factor = manual != null ? 1.0 : (_cue?.intensity ?? 0);
    currentLabel.value = !prefs.sceneEnabled
        ? '已关'
        : manual != null
        ? '${manual.label}（手动锁定）'
        : (_cue?.label ?? '安静');
    final targetVolume = _baseVolume(prefs) * factor;
    final generation = ++_applyGeneration;
    _fadeTimer?.cancel();
    if (!_wantPlaying ||
        !prefs.sceneEnabled ||
        kind == null ||
        targetVolume <= 0.005) {
      // 渐弱到安静：淡出后暂停，不硬切。
      await _fadeLoopTo(0, generation, pauseAtEnd: true);
      return;
    }
    if (_loopPlayer != null && _loopKind == kind) {
      try {
        await _loopPlayer!.play();
      } catch (_) {}
      await _fadeLoopTo(targetVolume, generation);
      return;
    }
    // 换场景类：新循环淡入、旧循环淡出交叉，不硬切不断声。
    try {
      final file = await _sceneFile(kind);
      if (generation != _applyGeneration || !_wantPlaying) return;
      final old = _loopPlayer;
      final oldVolume = _loopVolume;
      final player = NativePlayer(audioOnly: true, ambience: true);
      _loopPlayer = player;
      _loopKind = kind;
      _loopVolume = 0;
      await _completedSub?.cancel();
      _completedSub = player.completedStream.listen((completed) async {
        if (!completed || !identical(_loopPlayer, player)) return;
        try {
          await player.seek(Duration.zero);
          if (_wantPlaying) await player.play();
        } catch (_) {}
      });
      await player.create('file://${file.path}', '');
      await player.setVolume(0);
      if (_wantPlaying) await player.play();
      const steps = 10;
      var step = 0;
      _fadeTimer = Timer.periodic(const Duration(milliseconds: 90), (
        timer,
      ) async {
        if (generation != _applyGeneration) {
          timer.cancel();
          return;
        }
        step++;
        final t = step / steps;
        _loopVolume = targetVolume * t;
        try {
          await player.setVolume(_loopVolume);
          await old?.setVolume(oldVolume * (1 - t));
        } catch (_) {}
        if (step >= steps) {
          timer.cancel();
          try {
            await old?.dispose();
          } catch (_) {}
        }
      });
    } catch (_) {
      // 场景声起不来不挡听书正文。
    }
  }

  Future<void> _fadeLoopTo(
    double target,
    int generation, {
    bool pauseAtEnd = false,
  }) async {
    final player = _loopPlayer;
    if (player == null) return;
    final from = _loopVolume;
    if ((from - target).abs() < 0.005) {
      if (pauseAtEnd) {
        try {
          await player.pause();
        } catch (_) {}
      }
      return;
    }
    const steps = 8;
    var step = 0;
    final completer = Completer<void>();
    _fadeTimer = Timer.periodic(const Duration(milliseconds: 90), (
      timer,
    ) async {
      if (generation != _applyGeneration) {
        timer.cancel();
        if (!completer.isCompleted) completer.complete();
        return;
      }
      step++;
      _loopVolume = from + (target - from) * (step / steps);
      try {
        await player.setVolume(_loopVolume.clamp(0.0, 1.0));
      } catch (_) {}
      if (step >= steps) {
        timer.cancel();
        if (pauseAtEnd) {
          try {
            await player.pause();
          } catch (_) {}
        }
        if (!completer.isCompleted) completer.complete();
      }
    });
    await completer.future;
  }
}
