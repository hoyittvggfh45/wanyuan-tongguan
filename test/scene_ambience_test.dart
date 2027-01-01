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

  test('抗战章首段逐句时间线：拟声枪炮飞机、无线索渐弱、室内切换', () {
    final timeline = buildSceneTimeline(
      '“哒哒哒……轰轰轰……”'
      '不远处的战场上，枪声，炮弹爆炸声陆陆续续传过来。'
      '飞机轰鸣着俯冲下来投弹。'
      '他打开系统面板查看属性。'
      '他又看了一眼经验值。'
      '他关掉面板站起身。'
      '他走到窗前望向远方。'
      '屋里很安静，她坐在桌边喝茶。'
      '门外传来脚步声，接着有人敲门。'
      '雨夜里雨声敲打屋檐，雷声滚滚。',
    );
    expect(timeline.cues.length, greaterThanOrEqualTo(9));
    SceneTimelineCue cueWith(String mark) =>
        timeline.cues.firstWhere((c) => c.text.contains(mark));
    // 首段拟声：哒哒哒枪声、轰轰轰炮声（切句拆开也各带一记）。
    expect(cueWith('哒哒哒').kind, SceneAmbienceKind.battlefield);
    expect(cueWith('哒哒哒').oneShots, contains(SceneOneShot.gunfire));
    expect(cueWith('哒哒哒').intensity, 1);
    expect(cueWith('轰轰轰').oneShots, contains(SceneOneShot.cannon));
    expect(cueWith('战场上').kind, SceneAmbienceKind.battlefield);
    expect(cueWith('战场上').oneShots, contains(SceneOneShot.gunfire));
    expect(cueWith('飞机').oneShots, contains(SceneOneShot.aircraft));
    expect(cueWith('飞机').kind, SceneAmbienceKind.battlefield);
    // 无线索句余韵渐弱，连着无线索散到安静不硬凑。
    expect(cueWith('系统面板').carried, isTrue);
    expect(cueWith('系统面板').intensity, lessThan(1));
    expect(cueWith('望向远方').kind, isNull);
    expect(cueWith('望向远方').intensity, 0);
    // 场景随文字切换：室内、脚步敲门、雨夜雷声。
    expect(cueWith('桌边').kind, SceneAmbienceKind.indoor);
    expect(cueWith('脚步声').oneShots, contains(SceneOneShot.footsteps));
    expect(cueWith('脚步声').oneShots, contains(SceneOneShot.knock));
    expect(cueWith('雨夜').kind, SceneAmbienceKind.rainNight);
    expect(cueWith('雨夜').oneShots, contains(SceneOneShot.thunder));
    // 比例折算与句号对齐。
    expect(timeline.cueAtFraction(0)?.index, 0);
  });

  test('一次性拟声 wav 合法且有声', () {
    for (final shot in SceneOneShot.values) {
      final wav = synthesizeOneShotWav(shot);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF', reason: shot.id);
      var peak = 0;
      final data = ByteData.sublistView(wav);
      for (var i = 44; i + 1 < wav.length; i += 2) {
        final v = data.getInt16(i, Endian.little).abs();
        if (v > peak) peak = v;
      }
      expect(peak, greaterThan(500), reason: shot.id);
    }
  });

  test('离线包断点续传判定', () {
    expect(
      OfflineVoicePack.resumeDecision(
        statusCode: 206,
        existingBytes: 100,
        expectedBytes: 1000,
      ),
      ResumeDecision.append,
    );
    expect(
      OfflineVoicePack.resumeDecision(
        statusCode: 200,
        existingBytes: 100,
        expectedBytes: 1000,
      ),
      ResumeDecision.restart,
    );
    expect(
      OfflineVoicePack.resumeDecision(
        statusCode: 416,
        existingBytes: 1000,
        expectedBytes: 1000,
      ),
      ResumeDecision.done,
    );
    expect(
      OfflineVoicePack.resumeDecision(
        statusCode: 416,
        existingBytes: 100,
        expectedBytes: 1000,
      ),
      ResumeDecision.clearAndRetry,
    );
    expect(
      OfflineVoicePack.resumeDecision(
        statusCode: 500,
        existingBytes: 0,
        expectedBytes: 1000,
      ),
      ResumeDecision.fail,
    );
  });

  test('场景音量35%强度也听得见，默认55%不盖人声', () {
    // 旧公式 35% 时约0.14乘句强度0.66只剩0.09，用户报没环境声。
    expect(
      SceneAmbienceMixer.loopVolumeFor(0.35, 0.66),
      greaterThan(0.15),
    );
    expect(
      SceneAmbienceMixer.loopVolumeFor(0.55, 1),
      inInclusiveRange(0.3, 0.45),
    );
    expect(SceneAmbienceMixer.loopVolumeFor(0, 0), 0);
  });
}
