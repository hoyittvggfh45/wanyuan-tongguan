import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_tts.dart';
import 'package:fqapp/services/novel_multi_voice.dart';
import 'package:fqapp/services/novel_tts_audio.dart';
import 'package:fqapp/services/novel_tts_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('对话按称谓线索分男女，旁白独立', () {
    final segments = splitMultiVoiceSegments(
      '夜色渐深。她推开门，轻声说道：“你回来了。”'
      '他点点头：“嗯，路上耽搁了。”她笑了笑：“饭还热着。”',
    );
    final dialogue = segments
        .where((s) => s.role != NovelVoiceRole.narration)
        .toList();
    expect(dialogue.map((s) => s.role), [
      NovelVoiceRole.female,
      NovelVoiceRole.male,
      NovelVoiceRole.female,
    ]);
    expect(segments.first.role, NovelVoiceRole.narration);
  });

  test('后置归属判男女', () {
    final segments = splitMultiVoiceSegments('“走吧。”她说道。“好。”他应道。');
    expect(segments.map((s) => s.role), [
      NovelVoiceRole.female,
      NovelVoiceRole.narration,
      NovelVoiceRole.male,
      NovelVoiceRole.narration,
    ]);
  });

  test('未知对话男女交替不全同声', () {
    final segments = splitMultiVoiceSegments('“在吗？”“在的。”“出来一下。”“好。”');
    expect(segments.map((s) => s.role), [
      NovelVoiceRole.male,
      NovelVoiceRole.female,
      NovelVoiceRole.male,
      NovelVoiceRole.female,
    ]);
  });

  test('同一说话人全章同声，名字带性别字直接判', () {
    final segments = splitMultiVoiceSegments(
      '李四娘笑道：“客官里面请。”王大哥喊道：“来壶酒。”'
      '李四娘又说道：“好嘞。”王大哥说道：“快点。”',
    );
    final dialogue = segments
        .where((s) => s.role != NovelVoiceRole.narration)
        .map((s) => s.role)
        .toList();
    expect(dialogue, [
      NovelVoiceRole.female,
      NovelVoiceRole.male,
      NovelVoiceRole.female,
      NovelVoiceRole.male,
    ]);
  });

  test('音色目录14个中文音色男女齐全，默认真人', () {
    expect(NovelNarrationStyle.values.length, 14);
    expect(
      NovelNarrationStyle.values.where((s) => s.isMale).length,
      greaterThanOrEqualTo(5),
    );
    expect(NovelNarrationStyle.values.map((s) => s.voice).toSet().length, 14);
    expect(NovelNarrationStyle.values.first, NovelNarrationStyle.lifelike);
    // 回退顺序同性别优先且不逐个空等14路。
    final order = NovelNarrationStyle.xiaoyi.fallbackOrder;
    expect(order.first, NovelNarrationStyle.xiaoyi);
    expect(order.length, lessThanOrEqualTo(4));
  });

  test('多人切段旁白男声女声各用各音色，撞音色自动换', () {
    final chunks = NovelTtsAudio.buildChunks(
      '她说道：“你回来了。”他说道：“嗯。”夜色渐深。',
      narration: NovelNarrationStyle.lifelike,
      prefs: const NovelTtsPreferences(),
    );
    final styles = chunks.map((c) => c.style).toSet();
    // 旁白云希、女声晓晓、男声本是云希与旁白撞，换云健。
    expect(styles, contains(NovelNarrationStyle.lifelike));
    expect(styles, contains(NovelNarrationStyle.standard));
    expect(styles, contains(NovelNarrationStyle.yunjian));
    final single = NovelTtsAudio.buildChunks(
      '她说道：“你回来了。”',
      narration: NovelNarrationStyle.xiaoyi,
      prefs: const NovelTtsPreferences(multiVoice: false),
    );
    expect(single.every((c) => c.style == NovelNarrationStyle.xiaoyi), isTrue);
  });

  test('语速音调传进SSML，百度备用按男女映射', () {
    final ssml = edgeSsmlMessage(
      '你好。',
      rate: 1,
      style: NovelNarrationStyle.lifelike,
      userPitchPercent: 10,
      userRateFactor: 1.2,
      now: DateTime.utc(2026, 12, 30),
    );
    // 云希音调-2叠加+10=+8；语速1×0.98×1.2≈+18%。
    expect(ssml, contains("pitch='+8%'"));
    expect(ssml, contains("rate='+18%'"));
    final male = baiduTtsUri('你好', style: NovelNarrationStyle.lifelike);
    final female = baiduTtsUri('你好', style: NovelNarrationStyle.standard);
    expect(male.queryParameters['per'], '3');
    expect(female.queryParameters['per'], '0');
    expect(
      int.parse(male.queryParameters['spd']!),
      lessThan(int.parse(female.queryParameters['spd']!)),
    );
  });

  test('音色偏好落盘往返，默认多人开', () async {
    SharedPreferences.setMockInitialValues({});
    final defaults = await NovelTtsPreferences.load();
    expect(defaults.multiVoice, isTrue);
    expect(defaults.maleStyle, NovelNarrationStyle.lifelike);
    expect(defaults.femaleStyle, NovelNarrationStyle.standard);
    await const NovelTtsPreferences(
      multiVoice: false,
      maleStyle: NovelNarrationStyle.yunjian,
      femaleStyle: NovelNarrationStyle.xiaoyi,
      rateFactor: 1.2,
      pitchPercent: -10,
    ).save();
    final loaded = await NovelTtsPreferences.load();
    expect(loaded.multiVoice, isFalse);
    expect(loaded.maleStyle, NovelNarrationStyle.yunjian);
    expect(loaded.femaleStyle, NovelNarrationStyle.xiaoyi);
    expect(loaded.rateFactor, 1.2);
    expect(loaded.pitchPercent, -10);
  });
}
