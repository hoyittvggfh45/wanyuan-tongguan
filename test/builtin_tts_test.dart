import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_tts.dart';
import 'package:fqapp/services/edge_tts_token.dart';
import 'package:fqapp/services/native_player.dart';
import 'package:fqapp/services/system_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePlayer implements BuiltinTtsPlayer {
  _FakePlayer(this.played);
  final List<int> played;
  Completer<void>? _gate;

  @override
  Future<void> play(Uint8List mp3) {
    played.add(mp3.length);
    return (_gate = Completer<void>()).future;
  }

  void finish() {
    if (!(_gate?.isCompleted ?? true)) _gate!.complete();
  }

  @override
  Future<void> stop() async => finish();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Sec-MS-GEC v2 token 与现行客户端向量一致', () {
    // 2026-10 起服务端拒收 v1 token（握手 403），向量照现行客户端
    // 固定时间戳核对，防变形摘要/CS64 实现漂移。
    expect(
      edgeSecMsGecV2(DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)),
      '52BC7A17B50DFEC9-28C4394775C8751CD2F6859C030C06DB1489ACAB3B3A7651831FC26895177ED6',
    );
    expect(
      edgeSecMsGecV2(
        DateTime.fromMillisecondsSinceEpoch(1798500000000, isUtc: true),
      ),
      '609262D3192B2348-37A8752873904CC33B8293F8CCFD99D0FF7DB2FF7CD58557EC91CBA245C28671',
    );
    final now = DateTime.utc(2026, 12, 30, 11, 21);
    // 同一 5 分钟窗口内 token 不变。
    expect(
      edgeSecMsGecV2(now.add(const Duration(minutes: 1))),
      edgeSecMsGecV2(now),
    );
    expect(edgeSecMsGecVersion, startsWith('2-'));
  });

  test('SSML 转义正文并带中文音色与语速', () {
    final message = edgeSsmlMessage(
      '他说<好>&"行"',
      rate: 1.5,
      now: DateTime.utc(2026, 12, 15),
    );
    expect(message, contains('Path:ssml'));
    expect(message, contains('zh-CN-XiaoxiaoNeural'));
    expect(message, contains("rate='+50%'"));
    expect(message, contains('他说&lt;好&gt;&amp;&quot;行&quot;'));
  });

  test('二进制帧只取 Path:audio 的 mp3 段', () {
    List<int> frame(String header, List<int> body) {
      final head = ascii.encode(header);
      return [head.length >> 8, head.length & 0xff, ...head, ...body];
    }

    expect(
      edgeAudioChunk(frame('Path:audio\r\nContent-Type:audio/mpeg', [1, 2, 3])),
      [1, 2, 3],
    );
    expect(edgeAudioChunk(frame('Path:turn.start', [1])), isNull);
    expect(edgeAudioChunk([0]), isNull);
  });

  test('自带引擎逐句合成播放并按序发 start/done，flush 冲掉旧句', () async {
    final players = <_FakePlayer>[];
    final played = <int>[];
    final engine = BuiltinTtsEngine(
      synthesizer: (text) async => Uint8List.fromList(utf8.encode(text)),
      playerFactory: () {
        final player = _FakePlayer(played);
        players.add(player);
        return player;
      },
    );
    final events = <Map<String, Object?>>[];
    final sub = engine.events.listen(events.add);
    engine.initialize();
    await engine.speak('第一句。', 'a');
    await engine.speak('第二句。', 'b', queue: true);
    await Future<void>.delayed(Duration.zero);
    expect(events, [
      {'type': 'start', 'id': 'a'},
    ]);
    players.single.finish();
    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => '${e['type']}:${e['id']}'), [
      'start:a',
      'done:a',
      'start:b',
    ]);
    // 不带 queue 的新句冲掉正在播的旧句，旧句不再发 done。
    await engine.speak('第三句。', 'c');
    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => '${e['type']}:${e['id']}'), [
      'start:a',
      'done:a',
      'start:b',
      'start:c',
    ]);
    await engine.shutdown();
    await sub.cancel();
  });

  test('合成失败不重试空等，发 error 交回退链换音色', () async {
    var attempts = 0;
    final engine = BuiltinTtsEngine(
      synthesizer: (_) async {
        attempts++;
        throw StateError('断网');
      },
      playerFactory: () => _FakePlayer(<int>[]),
    );
    final events = <Map<String, Object?>>[];
    final sub = engine.events.listen(events.add);
    engine.initialize();
    await engine.speak('念不了。', 'x');
    await Future<void>.delayed(Duration.zero);
    expect(attempts, 1);
    expect(events, [
      {'type': 'error', 'id': 'x'},
    ]);
    await engine.shutdown();
    await sub.cancel();
  });

  test('自带朗读逐句播放器不走播放门禁，不会把朗读会话自己暂停', () async {
    var gateCalls = 0;
    final previous = NativePlayer.beforePlay;
    NativePlayer.beforePlay = (_) async => gateCalls++;
    addTearDown(() => NativePlayer.beforePlay = previous);
    final player = NativePlayer(audioOnly: true, systemTts: true);
    // 未 create 时 play 在门禁之后才因未创建抛错：门禁若被调用，
    // gateCalls 就会涨——真实链路里门禁暂停的正是朗读会话本身。
    await expectLater(player.play(), throwsStateError);
    expect(gateCalls, 0);
    await player.dispose();
  });

  test('系统引擎缺失时 initialize 自动切自带朗读，引擎列表恒含自带', () async {
    const channel = MethodChannel('fqapp/system_tts');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'engines') {
        return {'engines': <Object?>[], 'defaultEngine': null};
      }
      if (call.method == 'initialize') {
        throw PlatformException(
          code: 'no_engine',
          message: '未找到朗读引擎，请安装或重新选择系统 TTS 引擎',
        );
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final data = await SystemTts.engines();
    expect(data.engines.map((e) => e.package), [builtinTtsEnginePackage]);

    final maxLength = await SystemTts.initialize(const SystemTtsPreferences());
    expect(maxLength, 300);
    await SystemTts.shutdown();
  });

  test('真人/说书朗读 SSML 换音色调韵律，说书句读加停顿', () {
    final lifelike = edgeSsmlMessage(
      '他推开门，走了进去。',
      rate: 1,
      style: NovelNarrationStyle.lifelike,
      now: DateTime.utc(2026, 12, 16),
    );
    expect(lifelike, contains('zh-CN-YunxiNeural'));
    expect(lifelike, contains("pitch='-2%'"));
    expect(lifelike, isNot(contains('<break')));

    final story = edgeSsmlMessage(
      '话说天下大势，分久必合。',
      rate: 1,
      style: NovelNarrationStyle.storytelling,
      now: DateTime.utc(2026, 12, 16),
    );
    expect(story, contains('zh-CN-YunyangNeural'));
    expect(story, contains("pitch='-10%'"));
    // 说书默认放慢：rate 1 × 0.9 → -10%。
    expect(story, contains("rate='-10%'"));
    expect(story, contains("，<break time='140ms'/>"));
    expect(story, contains("。<break time='280ms'/>"));
    // 标准仍是晓晓、无停顿标签。
    final standard = edgeSsmlMessage(
      '照常念。',
      rate: 1,
      now: DateTime.utc(2026, 12, 16),
    );
    expect(standard, contains('zh-CN-XiaoxiaoNeural'));
    expect(standard, isNot(contains('<break')));
  });

  test('朗读风格偏好落盘往返，坏值回落标准', () async {
    SharedPreferences.setMockInitialValues({});
    await const SystemTtsPreferences(
      style: NovelNarrationStyle.storytelling,
    ).save();
    expect(
      (await SystemTtsPreferences.load()).style,
      NovelNarrationStyle.storytelling,
    );
    SharedPreferences.setMockInitialValues({'system_tts_style': '不存在'});
    expect(
      (await SystemTtsPreferences.load()).style,
      NovelNarrationStyle.standard,
    );
  });

  test('选真人/说书恒走自带引擎，不碰系统引擎通道', () async {
    const channel = MethodChannel('fqapp/system_tts');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var nativeCalls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls++;
      throw PlatformException(code: 'no_engine');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final maxLength = await SystemTts.initialize(
      const SystemTtsPreferences(
        engine: 'com.example.tts',
        style: NovelNarrationStyle.lifelike,
      ),
    );
    expect(maxLength, 300);
    expect(nativeCalls, 0);
    await SystemTts.shutdown();
  });
}
