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

void main() {
  test('packChunks packs sentences under the cap and keeps order', () {
    final text = List.generate(40, (i) => '第$i句话说得很清楚。').join();
    final chunks = NovelTtsAudio.packChunks(text, maxChars: 60);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 60), isTrue);
    expect(chunks.join(), text);
  });

  test('chapter synthesizes segments into one cached file source', () async {
    final dir = await Directory.systemTemp.createTemp('novel_tts_test');
    addTearDown(() => dir.delete(recursive: true));
    var calls = 0;
    final styles = <NovelNarrationStyle>[];
    final audio = NovelTtsAudio(
      _book(text: List.generate(30, (i) => '这是第$i句正文内容。').join()),
      synthesizer: (text, style) async {
        calls++;
        styles.add(style);
        return Uint8List.fromList([calls, 1, 2, 3]);
      },
      directoryProvider: () async => dir,
    );
    final source = await audio.sourceFor('c1', toneId: 'lifelike');
    expect(source.url, startsWith('file://'));
    expect(source.toneId, 'lifelike');
    expect(styles.every((s) => s == NovelNarrationStyle.lifelike), isTrue);
    final file = File(Uri.parse(source.url).toFilePath());
    expect(await file.length(), calls * 4);
    final again = await audio.sourceFor('c1', toneId: 'lifelike');
    expect(again.url, source.url);
    expect(calls, lessThan(30), reason: 'second open hits the file cache');
    final track = await audio.subtitleFor('c1', 'lifelike');
    expect(track.cues, isNotEmpty);
  });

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
      await audio.sourceFor('c1', toneId: 'standard');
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
}
