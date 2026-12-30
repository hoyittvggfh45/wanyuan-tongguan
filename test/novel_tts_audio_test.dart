import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/novel_tts_listening_page.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/builtin_tts.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_tts_audio.dart';
import 'package:fqapp/services/system_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/controlled_player.dart';

SystemTtsBook _book({String text = '第一句在这里。第二句也在这里！\n第三段继续讲故事。'}) {
  return SystemTtsBook(
    bookId: 'engine:site:book',
    title: '淞沪：永不陷落',
    coverUrl: '',
    chapters: [Chapter(itemId: 'c1', title: '第1章 四行仓库', volumeName: '')],
    startIndex: 0,
    localOnly: true,
    initialContent: ChapterContent.fromPlainText(text),
    textLoader: (_) async => text,
  );
}

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  // flutter_test 默认 mock HttpClient 回 400，本机流式供出要真连接。
  HttpOverrides.global = _RealHttpOverrides();
  test('packChunks packs sentences under the cap and keeps order', () {
    final text = List.generate(40, (i) => '第$i句话说得很清楚。').join();
    final chunks = NovelTtsAudio.packChunks(text, maxChars: 60);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 60), isTrue);
    expect(chunks.join(), text);
  });

  test(
    'first segment returns stream source before chapter completes',
    () async {
      final dir = await Directory.systemTemp.createTemp('novel_tts_test');
      addTearDown(() => dir.delete(recursive: true));
      final gate = Completer<void>();
      var calls = 0;
      final audio = NovelTtsAudio(
        _book(text: List.generate(60, (i) => '这是第$i句正文内容，继续讲下去。').join()),
        synthesizer: (text, style) async {
          calls++;
          if (calls > 1) await gate.future;
          return Uint8List.fromList([calls, 1, 2, 3]);
        },
        directoryProvider: () async => dir,
      );
      // 首段合成好立刻回流地址，不等整章（补丁97整章等合成超时定根）。
      final source = await audio
          .sourceFor('c1', toneId: 'lifelike')
          .timeout(const Duration(seconds: 5));
      expect(source.url, startsWith('http://127.0.0.1:'));
      expect(source.toneId, 'lifelike');
      // 流里先拿到首段字节，后续段放行后整章拼完落缓存。
      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.getUrl(Uri.parse(source.url));
      final response = await request.close();
      expect(response.statusCode, 200);
      final received = <int>[];
      final done = Completer<void>();
      response.listen(received.addAll, onDone: done.complete);
      for (var i = 0; i < 50 && received.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(received.length, 4, reason: '首段先供出');
      gate.complete();
      await done.future.timeout(const Duration(seconds: 5));
      expect(received.length, greaterThan(4));
      final again = await audio.sourceFor('c1', toneId: 'lifelike');
      expect(again.url, startsWith('file://'), reason: '整章落缓存后走文件');
      final track = await audio.subtitleFor('c1', 'lifelike');
      expect(track.cues, isNotEmpty);
    },
  );

  test(
    'first segment falls back to another voice and names failures',
    () async {
      final dir = await Directory.systemTemp.createTemp('novel_tts_fb');
      addTearDown(() => dir.delete(recursive: true));
      final audio = NovelTtsAudio(
        _book(),
        synthesizer: (text, style) async {
          if (style == NovelNarrationStyle.lifelike) {
            throw StateError('403');
          }
          return Uint8List.fromList([1, 2, 3]);
        },
        directoryProvider: () async => dir,
      );
      final source = await audio.sourceFor('c1', toneId: 'lifelike');
      expect(source.url, startsWith('http://127.0.0.1:'));

      final failing = NovelTtsAudio(
        _book(),
        synthesizer: (text, style) async => throw StateError('403'),
        directoryProvider: () async => dir,
      );
      await expectLater(
        failing.sourceFor('c1'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('音色都合成失败'),
          ),
        ),
      );
    },
  );

  test(
    'offline tone reports missing engine instead of faking playback',
    () async {
      final audio = NovelTtsAudio(
        _book(),
        synthesizer: (_, _) async => Uint8List.fromList([1]),
      );
      await expectLater(
        audio.sourceFor('c1', toneId: 'offline'),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('empty chapter body is reported, not synthesized as silence', () async {
    final audio = NovelTtsAudio(
      _book(text: ''),
      synthesizer: (_, _) async => Uint8List.fromList([1]),
    );
    await expectLater(
      audio.sourceFor('c1'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('没有取到可朗读的正文'),
        ),
      ),
    );
  });

  testWidgets('other-source novel opens the native listening page and plays', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    AudioPreferences.instance.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('fqapp/native_player'),
          (call) async => null,
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('fqapp/native_player'),
            null,
          ),
    );
    await tester.binding.setSurfaceSize(const Size(430, 932));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('novel_tts_page_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final players = <ControlledNativePlayer>[];
    // 合成走真文件 I/O：widget 测试 fake-async 里跑不完，用 runAsync
    // 先把整章合成进缓存目录，页面取流直接命中文件。
    final book = _book();
    await tester.runAsync(() async {
      final audio = NovelTtsAudio(
        book,
        synthesizer: (_, _) async => Uint8List.fromList([9, 8, 7, 6]),
        directoryProvider: () async => dir,
      );
      await audio.sourceFor('c1', toneId: 'storytelling');
      for (var i = 0; i < 50; i++) {
        final again = await audio.sourceFor('c1', toneId: 'storytelling');
        if (again.url.startsWith('file://')) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        home: buildNovelTtsAudioPage(
          book: book,
          synthesizer: (_, _) async => Uint8List.fromList([9, 8, 7, 6]),
          directoryProvider: () async => dir,
          playerFactory: () {
            final player = ControlledNativePlayer();
            players.add(player);
            return player;
          },
        ),
      ),
    );
    // 页面取流命中缓存文件仍有真 I/O，给真实异步几轮机会。
    for (var i = 0; i < 20 && players.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('系统朗读'), findsNothing);
    expect(find.textContaining('第1章'), findsWidgets);
    expect(players, isNotEmpty);
    expect(
      players.first.calls.where((c) => c.startsWith('create:file://')),
      isNotEmpty,
    );
    expect(players.first.isPlaying, isTrue);
  });

  test('换音色缓存失效重合成，同音色命中缓存不重合成', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('novel_tts_cachegen');
    addTearDown(() => dir.delete(recursive: true));
    var calls = 0;
    final styles = <NovelNarrationStyle>[];
    final audio = NovelTtsAudio(
      _book(),
      synthesizer: (text, style) async {
        calls++;
        styles.add(style);
        return Uint8List.fromList([1, 2, 3, 4]);
      },
      directoryProvider: () async => dir,
    );
    // 先女声整章落缓存，再换云希男声必须重合成（旧女声缓存
    // 不能冒充男声，补丁100百度女声缓存定根），缓存代次已升。
    expect(novelTtsCacheGeneration, greaterThanOrEqualTo(2));
    await audio.sourceFor('c1', toneId: 'standard');
    final afterFemale = calls;
    expect(afterFemale, greaterThan(0));
    final male = await audio.sourceFor('c1', toneId: 'lifelike');
    expect(calls, greaterThan(afterFemale), reason: '换男声重合成');
    expect(styles.last.isMale, isTrue);
    expect(male.toneId, 'lifelike');
    final afterMale = calls;
    await audio.sourceFor('c1', toneId: 'lifelike');
    expect(calls, afterMale, reason: '同音色同参数命中缓存');
    // 旁白选择落盘，重开沿用云希不回默认女声。
    final sp = await SharedPreferences.getInstance();
    expect(sp.getString('system_tts_style'), 'lifelike');
  });
}
