import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/chapter_media.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/audio_page.dart';
import 'package:fqapp/services/listening_session.dart';

import 'support/controlled_player.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    ListeningSession.instance.clear();
  });

  testWidgets('auto-next source failure retries instead of stopping', (
    tester,
  ) async {
    final players = <ControlledNativePlayer>[];
    var nextAttempts = 0;
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(
        home: AudioPage(
          bookId: 'autonext-book',
          title: '连播重试',
          chapters: [
            Chapter(itemId: '1', title: '第一章', volumeName: ''),
            Chapter(itemId: '2', title: '第二章', volumeName: ''),
          ],
          historyStore: ControlledReaderStore(
            entry: {
              'id': 'autonext-book',
              'kind': 'audio',
              'chapterId': '1',
              'autoAdvance': true,
            },
          ),
          playerFactory: () {
            final player = ControlledNativePlayer();
            players.add(player);
            return player;
          },
          voicesLoader: () async =>
              const [AudioVoice(id: '0', label: '默认音色')],
          sourceLoader: (itemId, {toneId}) {
            if (itemId == '2' && ++nextAttempts == 1) {
              return Future.error(StateError('expired prefetched url'));
            }
            return Future.value(
              AudioSource(
                itemId: itemId,
                url: 'https://cdn.example/$itemId.m4a',
                duration: const Duration(minutes: 5),
              ),
            );
          },
        ),
      ),
    );
    await _flush(tester);
    expect(players.single.isPlaying, isTrue);

    players.single.emitCompleted();
    await _flush(tester);
    // 连播倒计时 3 秒后打开下一章，取流失败不判死。
    await tester.pump(const Duration(seconds: 3));
    await _flush(tester);
    expect(nextAttempts, 1);
    expect(find.text('播放出错，请稍后重试'), findsNothing);
    // 退避 1 秒后重开下一章并起播。
    await tester.pump(const Duration(seconds: 1));
    await _flush(tester);
    expect(nextAttempts, 2);
    expect(ListeningSession.instance.matches('autonext-book', '2'), isTrue);
    expect(players.last.isPlaying, isTrue);
  });
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}
