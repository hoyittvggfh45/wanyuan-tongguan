// 刷剧共享会话测（2026-12-30 用户令：正常播放与刷剧来回切换
// 接着播不重新加载）：详情页会话已在播第 1 集 31 秒处暂停，
// 进刷剧不建新播放器、不重新取流、进度与暂停态原样；退出不
// 销毁会话；再进刷剧仍同一台。切集才建新播放器重载。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/shuaju_page.dart';
import 'package:fqapp/services/inline_video_playback.dart';
import 'package:fqapp/services/player_menu_preferences.dart';
import 'package:fqapp/services/quality_memory.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/controlled_player.dart';
import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    QualityMemory.clearForTesting();
    PlayerMenuPreferences.resetForTest();
  });

  tearDown(() {
    QualityMemory.clearForTesting();
    PlayerMenuPreferences.resetForTest();
  });

  testWidgets('共享会话进出刷剧不重载保进度保状态，切集才重载', (tester) async {
    final players = <ControlledNativePlayer>[];
    var contentCalls = 0;
    final episodes = [
      Chapter(itemId: 'shared-1', title: '第1集', volumeName: '剧集'),
      Chapter(itemId: 'shared-2', title: '第2集', volumeName: '剧集'),
    ];
    final session = InlineVideoPlayback(
      directoryLoader: (id, tab) async => [episodes],
      contentLoader: (itemId, tab) async {
        contentCalls++;
        return {'video_url': 'https://example.invalid/$itemId.mp4'};
      },
      playerFactory: () {
        final player = ControlledNativePlayer();
        players.add(player);
        return player;
      },
      historyStore: MemoryReaderStore(),
    );
    addTearDown(() => unawaited(session.dispose()));

    // 详情页正常播放：第 1 集起播，播到 31 秒暂停。
    await session.activate(
      MediaItem(
        id: 'shared',
        seriesId: 'shared',
        title: '测试片',
        cover: '',
        author: '',
        badge: '',
        ep: '',
        kind: 'film',
      ),
      startEpisodeIndex: 0,
    );
    expect(players, hasLength(1));
    players.single.emitFirstFrame();
    players.single.emitDuration(const Duration(seconds: 144));
    players.single.emitPosition(const Duration(seconds: 31));
    await session.pause();
    expect(session.playing.value, isFalse);
    expect(session.position.value, const Duration(seconds: 31));
    final callsBefore = contentCalls;

    Future<void> openShuaju() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  key: const ValueKey('open-shared-shuaju'),
                  onPressed: () => Navigator.of(context).push<int>(
                    MaterialPageRoute<int>(
                      builder: (_) => ShuajuPage(
                        seriesId: 'shared',
                        title: '测试片',
                        coverUrl: '',
                        episodes: episodes,
                        startIndex: 0,
                        sharedSession: session,
                        seriesKind: 'film',
                      ),
                    ),
                  ),
                  child: const Text('刷剧'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byKey(const ValueKey('open-shared-shuaju')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 进刷剧：同一台播放器、没重新取流、进度 31 秒、仍暂停。
    await openShuaju();
    expect(players, hasLength(1));
    expect(contentCalls, callsBefore);
    expect(session.position.value, const Duration(seconds: 31));
    expect(session.playing.value, isFalse);
    expect(find.byKey(const ValueKey('shuaju-texture')), findsOneWidget);
    expect(find.text('正在准备播放 · 第1集'), findsNothing);

    // 退出刷剧：会话与播放器都不销毁，进度还在。
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 500));
    expect(session.hasPlayer, isTrue);
    expect(players.single.disposed, isFalse);
    expect(session.position.value, const Duration(seconds: 31));

    // 再进刷剧：仍同一台，不重载。
    await openShuaju();
    expect(players, hasLength(1));
    expect(contentCalls, callsBefore);

    // 刷剧里切集（会话 activate 下一集）：这才重载建新播放器。
    unawaited(
      session.activate(
        MediaItem(
          id: 'shared',
          seriesId: 'shared',
          title: '测试片',
          cover: '',
          author: '',
          badge: '',
          ep: '',
          kind: 'film',
        ),
        startEpisodeIndex: 1,
      ),
    );
    for (var i = 0; i < 50 && players.length < 2; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(players, hasLength(2));
    expect(session.activeEpisodeIndex, 1);

    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 500));
    expect(session.hasPlayer, isTrue);
    expect(players[1].disposed, isFalse);
  });
}
