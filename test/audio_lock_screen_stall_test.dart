import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/chapter_media.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/audio_page.dart';
import 'package:fqapp/services/listening_session.dart';

import 'support/controlled_player.dart';

/// 锁屏黑屏听着听着就停止回归（用户 2026-12-24 18:30 报）。
///
/// 定根两处：①息屏网络休眠/连接半开时 ExoPlayer 停在 buffering
/// 不报错、位置不动，非自愿暂停看门狗把 buffering 排除在外，
/// 无声停住永不恢复；②后台断流重试上限 5 次，锁屏断网几分钟
/// 耗尽后停前台服务清播放意图。修复：位置连续 30 秒不动判定
/// 卡死清缓存重开本章；后台重试不设次数上限、退避封顶 60 秒。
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

  Future<List<ControlledNativePlayer>> mount(
    WidgetTester tester, {
    Future<AudioSource> Function(String itemId, {String? toneId})?
    sourceLoader,
  }) async {
    final players = <ControlledNativePlayer>[];
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: AudioPage(
          bookId: 'lock-stall-book',
          title: '锁屏卡死',
          chapters: [
            Chapter(itemId: '1', title: '第一章', volumeName: ''),
            Chapter(itemId: '2', title: '第二章', volumeName: ''),
          ],
          historyStore: ControlledReaderStore(
            entry: {
              'id': 'lock-stall-book',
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
          sourceLoader:
              sourceLoader ??
              (itemId, {toneId}) => Future.value(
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

  testWidgets('buffering stall on lock screen reopens chapter and resumes', (
    tester,
  ) async {
    final players = await mount(tester);
    players.single.emitPosition(const Duration(seconds: 44));
    // 锁屏黑屏：进后台，随后连接半开停在 buffering 不报错。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _flush(tester);
    calls.clear();
    players.single.emitBuffering(true);
    await _flush(tester);

    // 位置连续 30 秒不动判定卡死，再加首轮 5 秒退避后重开本章。
    await tester.pump(const Duration(seconds: 45));
    await _flush(tester);
    expect(players, hasLength(2));
    expect(players.last.isPlaying, isTrue);
    expect(players.last.position, const Duration(seconds: 44));
    // 全程保活不许停服务（停了唤醒锁就没了，进程被冻结）。
    expect(calls.where((c) => c.method == 'stopListenForeground'), isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flush(tester);
  });

  testWidgets('background stream errors retry past five failures', (
    tester,
  ) async {
    var loads = 0;
    final players = await mount(
      tester,
      sourceLoader: (itemId, {toneId}) {
        loads++;
        // 首开成功；锁屏断网期间连败 6 次（旧口径 5 次就判死），
        // 第 7 次网络回来。
        if (loads > 1 && loads <= 7) {
          return Future<AudioSource>.error(StateError('network down'));
        }
        return Future.value(
          AudioSource(
            itemId: itemId,
            url: 'https://cdn.example/$itemId.m4a',
            duration: const Duration(minutes: 5),
          ),
        );
      },
    );
    players.single.emitPosition(const Duration(seconds: 44));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _flush(tester);
    calls.clear();

    players.single.errors.add(StateError('network sleep'));
    await _flush(tester);
    // 退避 5+10+15+20+25+30+35 秒逐轮重开，全部失败也不判死。
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(seconds: 5));
      await _flush(tester);
      if (players.length > 1 && players.last.isPlaying) break;
    }
    expect(loads, greaterThan(7));
    expect(players, hasLength(2));
    expect(players.last.isPlaying, isTrue);
    expect(players.last.position, const Duration(seconds: 44));
    expect(calls.where((c) => c.method == 'stopListenForeground'), isEmpty);
    expect(find.text('播放出错，请稍后重试'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flush(tester);
  });
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}
