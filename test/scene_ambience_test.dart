import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_tts.dart';
import 'package:fqapp/services/offline_voice_pack.dart';
import 'package:fqapp/services/scene_ambience.dart';

void main() {
  test('抗战正文判战场枪炮', () {
    expect(
      detectSceneAmbience('抗日之铁血战将 第1章 不远处的战场上，枪声，炮弹爆炸声陆陆续续传过来'),
      SceneAmbienceKind.battlefield,
    );
  });

  test('雨夜/山林/海边判定与无场景回 null', () {
    expect(detectSceneAmbience('雨夜里雨声敲打屋檐，雷声滚滚'), SceneAmbienceKind.rainNight);
    expect(detectSceneAmbience('山林间鸟鸣，溪流潺潺，竹林深处'), SceneAmbienceKind.forest);
    expect(detectSceneAmbience('海边海浪拍打沙滩，海风吹过码头'), SceneAmbienceKind.seaside);
    expect(detectSceneAmbience('他打开系统面板查看属性'), isNull);
  });

  test('场景 wav 自合成是合法 RIFF 且有声', () {
    final wav = synthesizeSceneWav(SceneAmbienceKind.battlefield, seconds: 3);
    expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
    expect(wav.length, 44 + 3 * 22050 * 2);
    var peak = 0;
    final data = ByteData.sublistView(wav);
    for (var i = 44; i + 1 < wav.length; i += 2) {
      final v = data.getInt16(i, Endian.little).abs();
      if (v > peak) peak = v;
    }
    expect(peak, greaterThan(1000));
  });

  test('音色回退只在同性别内换', () {
    for (final style in NovelNarrationStyle.values) {
      expect(
        style.fallbackOrder.every((s) => s.isMale == style.isMale),
        isTrue,
        reason: style.id,
      );
      expect(style.fallbackOrder.first, style);
    }
  });

  test('离线说话人男女映射不串', () {
    expect(
      offlineSpeakerIdFor(NovelNarrationStyle.lifelike),
      offlineSpeakerIds['lifelike'],
    );
    expect(
      offlineSpeakerIdFor(NovelNarrationStyle.standard),
      offlineSpeakerIds['standard'],
    );
    expect(
      offlineSpeakerIdFor(NovelNarrationStyle.lifelike) ==
          offlineSpeakerIdFor(NovelNarrationStyle.standard),
      isFalse,
    );
    // 目录外音色按性别落默认男女声。
    expect(
      offlineSpeakerIdFor(NovelNarrationStyle.wanlungHk),
      offlineSpeakerIds['lifelike'],
    );
    expect(
      offlineSpeakerIdFor(NovelNarrationStyle.hiugaaiHk),
      offlineSpeakerIds['standard'],
    );
  });
}
