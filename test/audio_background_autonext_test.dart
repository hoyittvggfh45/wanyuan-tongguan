import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/chapter_media.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/audio_page.dart';
import 'package:fqapp/services/listening_session.dart';

import 'support/controlled_player.dart';

/// 后台连播回归（用户 2026-12-23 截图令：切换其他软件界面，后台播放
/// 一集就停止，要后台自动无缝加载播放下一集）。
///
/// 定根：章末先清播放意图、向前台服务报暂停，原生释放唤醒锁后容器
/// 冻结进程，3 秒连播倒计时走不完。修复后后台章末立即开下一章，
/// 连播空窗保活恒报播放中。
void main() {
  final calls = <MethodCall>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fqapp/native_player'), (
          call,
        ) async {
          calls.add(call);
          return null;
        });
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    ListeningSession.instance.clear();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('fqapp/native_player'),
          null,
        );
  });

  Future<List<ControlledNativePlayer>> mount(WidgetTester tester) async {
    final players = <ControlledNativePlayer>[];
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: AudioPage(
          bookId: 'bg-autonext-book',
          title: '后台连播',
          chapters: [
            Chapter(itemId: '1', title: '第一章', volumeName: ''),
            Chapter(itemId: '2', title: '第二章', volumeName: ''),
            Chapter(itemId: '3', title: '第三章', volumeName: ''),
          ],
          historyStore: ControlledReaderStore(
            entry: {
              'id': 'bg-autonext-book',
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
          voicesLoader: () async => const [AudioVoice(id: '0', label: '默认音色')],
          sourceLoader: (itemId, {toneId}) => Future.value(
            AudioSource(
              itemId: itemId,
              url: 'https://cdn.example/$itemId.m4a',
              duration: const Duration(minutes: 5),
            ),
          ),
        ),
      ),
    );
    await _flush(tester);
    expect(players.single.isPlaying, isTrue);
    return players;
  }

  testWidgets('chapter ending in background advances immediately, '
      'keepalive never reports paused', (tester) async {
    final players = await mount(tester);
    // 切到其他软件：进后台。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _flush(tester);
    calls.clear();

    players.single.emitCompleted();
    await _flush(tester);
    // 不等 3 秒倒计时：下一章已打开并起播。
    expect(players, hasLength(2));
    expect(players.last.isPlaying, isTrue);
    expect(ListeningSession.instance.matches('bg-autonext-book', '2'), isTrue);
    // 章末到下一章起播之间，保活不许报暂停/停服务（原生据此释放
    // 唤醒锁，容器随即冻结进程，连播就断在章末）。
    final foreground = calls
        .where((c) => c.method == 'startListenForeground')
        .toList();
    expect(foreground, isNotEmpty);
    for (final call in foreground) {
      expect((call.arguments as Map)['playing'], isTrue);
    }
    expect(calls.where((c) => c.method == 'stopListenForeground'), isEmpty);

    // 再播完一集，后台继续无缝连播，不停在第二集。
    players.last.emitCompleted();
    await _flush(tester);
    expect(players, hasLength(3));
    expect(players.last.isPlaying, isTrue);
    expect(ListeningSession.instance.matches('bg-autonext-book', '3'), isTrue);
  });

  testWidgets('switching to background during the countdown '
      'advances immediately', (tester) async {
    final players = await mount(tester);
    players.single.emitCompleted();
    await _flush(tester);
    // 前台仍是官方 3 秒可取消窗口。
    expect(find.byKey(const Key('audio_advance_banner')), findsOneWidget);
    expect(players, hasLength(1));
    // 空窗里保活报播放中，不给容器冻结窗口。
    final foreground = calls
        .where((c) => c.method == 'startListenForeground')
        .toList();
    expect((foreground.last.arguments as Map)['playing'], isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _flush(tester);
    expect(players, hasLength(2));
    expect(players.last.isPlaying, isTrue);
  });

  testWidgets('cancelling the countdown clears intent so play replays', (
    tester,
  ) async {
    final players = await mount(tester);
    players.single.emitCompleted();
    await _flush(tester);
    await tester.tap(find.byKey(const Key('audio_advance_cancel')));
    await _flush(tester);
    await tester.pump(const Duration(seconds: 5));
    await _flush(tester);
    expect(players, hasLength(1));
    // 取消后点播放是重播本章，不是被保留的连播意图吞掉第一下。
    await tester.tap(find.byTooltip('播放'));
    await _flush(tester);
    expect(players.single.position, Duration.zero);
    expect(players.single.isPlaying, isTrue);
  });
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}
