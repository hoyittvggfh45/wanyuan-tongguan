import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/services/inline_video_playback.dart';
import 'package:fqapp/services/quality_memory.dart';

import 'support/controlled_player.dart';
import 'support/fakes.dart';

MediaItem _series(String id) => MediaItem(
  id: id,
  title: '$id 作品',
  cover: '',
  author: '演员',
  badge: '',
  ep: '全12集',
  kind: 'video',
  seriesId: id,
);

void main() {
  setUp(() {
    // 冷启动静音/倍速偏好经 SharedPreferences 读；会话内第一次建播放器
    // 时各读一次，测试里给空初始值即可。
    SharedPreferences.setMockInitialValues({});
    QualityMemory.clearForTesting();
  });
  tearDown(QualityMemory.clearForTesting);

  test('迟到 create 被丢弃：超前激活的播放器不被接管', () async {
    final gateA = Completer<void>();
    final players = <ControlledNativePlayer>[];
    var first = true;
    final session = InlineVideoPlayback(
      directoryLoader: (id, tab) async => [
        [Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集')],
      ],
      contentLoader: (itemId, tab) async => {
        'video_url': 'https://example.invalid/$itemId.mp4',
      },
      playerFactory: () {
        // 第一台播放器在 create 处被门挡住；之后建的都不挡。
        final player = ControlledNativePlayer(createGate: first ? gateA : null);
        first = false;
        players.add(player);
        return player;
      },
      historyStore: MemoryReaderStore(),
    );
    addTearDown(session.dispose);

    // A 开始建播放器，卡在 create 门前（解码器还没建出来）。
    final futureA = session.activate(_series('a'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(players, hasLength(1));
    expect(players[0].calls, contains(startsWith('create:')));

    // B 在 A 仍被门挡住时接管：A 被入池（不销毁），B 正常播。
    await session.activate(_series('b'));
    expect(session.activeId.value, 'b');
    expect(session.playing.value, isTrue);
    expect(players, hasLength(2));
    expect(players[1].calls, contains('play'));

    // A 的 create 终于落下：超前的激活必须销毁自己的播放器而不是接管
    // 会话；B 不受影响，仍在播。
    gateA.complete();
    await futureA;
    expect(players[0].disposed, isTrue);
    expect(players[0].calls, contains('dispose'));
    expect(session.activeId.value, 'b');
    expect(session.playing.value, isTrue);
    expect(session.hasPlayer, isTrue);
    expect(players[1].disposed, isFalse);
  });

  test('quality choice carries to the next episode by name (#60)', () async {
    final players = <ControlledNativePlayer>[];
    Map<String, dynamic> payload(String itemId) => {
      'video_url': 'https://example.invalid/$itemId-720.mp4',
      'variants': [
        {
          'name': '1080P',
          'url': 'https://example.invalid/$itemId-1080.mp4',
          'key_hex': '',
          'height': 1080,
        },
        {
          'name': '720P',
          'url': 'https://example.invalid/$itemId-720.mp4',
          'key_hex': '',
          'height': 720,
        },
      ],
    };
    final session = InlineVideoPlayback(
      directoryLoader: (id, tab) async => [
        [
          Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集'),
          Chapter(itemId: '$id-2', title: '第 2 集', volumeName: '剧集'),
        ],
      ],
      contentLoader: (itemId, tab) async => payload(itemId),
      playerFactory: () {
        final player = ControlledNativePlayer();
        players.add(player);
        return player;
      },
      historyStore: MemoryReaderStore(),
    );
    addTearDown(session.dispose);

    // 批7 最高清晰度自动选：没选过档时完整阶梯自动上 1080P，
    // 不再停在主地址的 720P。
    await session.activate(_series('a'));
    expect(
      players.single.calls,
      contains('create:https://example.invalid/a-1-1080.mp4'),
    );

    await session.switchVariant(
      const EpisodeVariant(
        name: '720P',
        url: 'https://example.invalid/a-1-720.mp4',
        keyHex: '',
        height: 720,
      ),
    );
    expect(
      players.last.calls,
      contains('create:https://example.invalid/a-1-720.mp4'),
    );
    // The choice is shared with the full-page player via QualityMemory.
    expect(QualityMemory.nameFor('a'), '720P');

    // Next episode keeps the chosen 720P by NAME — its own URL,
    // not episode 1's, and the remembered choice beats auto-highest.
    await session.activate(_series('a'), startEpisodeIndex: 1);
    expect(
      players.last.calls,
      contains('create:https://example.invalid/a-2-720.mp4'),
    );
    expect(session.activeEpisode?.itemId, 'a-2');
  });

  test('a choice remembered elsewhere is honored on activate', () async {
    // Simulates the full-page player (or another entry point) remembering
    // a quality for this series before the feed activates it.
    QualityMemory.remember('a', '1080P');
    final players = <ControlledNativePlayer>[];
    final session = InlineVideoPlayback(
      directoryLoader: (id, tab) async => [
        [
          Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集'),
        ],
      ],
      contentLoader: (itemId, tab) async => {
        'video_url': 'https://example.invalid/$itemId-720.mp4',
        'variants': [
          {
            'name': '1080P',
            'url': 'https://example.invalid/$itemId-1080.mp4',
            'key_hex': '',
            'height': 1080,
          },
          {
            'name': '720P',
            'url': 'https://example.invalid/$itemId-720.mp4',
            'key_hex': '',
            'height': 720,
          },
        ],
      },
      playerFactory: () {
        final player = ControlledNativePlayer();
        players.add(player);
        return player;
      },
      historyStore: MemoryReaderStore(),
    );
    addTearDown(session.dispose);

    await session.activate(_series('a'));
    expect(
      players.single.calls,
      contains('create:https://example.invalid/a-1-1080.mp4'),
    );
  });

  test('播下一集：旧解码器释放完成前不建新解码器', () async {
    // 同一部剧换集时旧解码器作废重建，新的必须等旧的释放结束。否则两台原生
    // 播放器同时存活：Android 撞 MediaCodec 名额、桌面端撞媒体会话未关闭，
    // 表现为「播下一集时提示播放失败」。
    final releaseGate = Completer<void>();
    final players = <ControlledNativePlayer>[];
    final session = InlineVideoPlayback(
      directoryLoader: (id, tab) async => [
        [
          Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集'),
          Chapter(itemId: '$id-2', title: '第 2 集', volumeName: '剧集'),
        ],
      ],
      contentLoader: (itemId, tab) async => {
        'video_url': 'https://example.invalid/$itemId.mp4',
      },
      playerFactory: () {
        final player = ControlledNativePlayer(
          // 只有第一台卡在释放门上，第二台正常建。
          releaseGate: players.isEmpty ? releaseGate : null,
        );
        players.add(player);
        return player;
      },
      historyStore: MemoryReaderStore(),
    );
    addTearDown(session.dispose);

    await session.activate(_series('a'));
    expect(session.activeEpisodeIndex, 0);
    expect(players, hasLength(1));
    expect(players.single.calls, contains('play'));

    final next = session.activate(_series('a'), startEpisodeIndex: 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      players,
      hasLength(1),
      reason: '旧解码器还在释放中，新解码器不能开始创建',
    );
    expect(players.single.calls, contains('dispose'));
    expect(
      players.single.calls,
      isNot(contains('released')),
      reason: '释放仍被门挡住，说明断言确实卡在中间态',
    );

    releaseGate.complete();
    await next;
    expect(players, hasLength(2));
    expect(players[0].calls, contains('released'));
    expect(players[1].calls, contains('create:https://example.invalid/a-2.mp4'));
    expect(players[1].calls, contains('play'));
    expect(session.activeEpisodeIndex, 1);
    expect(session.activeVid.value, 'a-2');
  });

  group('activateDirect（混入成人卡直接地址起播）', () {
    MediaItem mix(String id) => MediaItem(
      id: 'adultmix:test:$id',
      title: '混入$id',
      cover: '',
      author: '',
      badge: '',
      ep: '',
      kind: 'film',
    );

    InlineVideoPlayback directSession(
      List<ControlledNativePlayer> players, {
      ControlledReaderStore? store,
    }) => InlineVideoPlayback(
      directoryLoader: (id, tab) async =>
          throw StateError('混入卡不应走番茄目录'),
      contentLoader: (itemId, tab) async =>
          throw StateError('混入卡不应走番茄取流'),
      playerFactory: () {
        final player = ControlledNativePlayer();
        players.add(player);
        return player;
      },
      historyStore: store ?? MemoryReaderStore(),
    );

    test('直接用验活地址建播放器，不碰番茄目录与取流', () async {
      final players = <ControlledNativePlayer>[];
      final store = ControlledReaderStore();
      final session = directSession(players, store: store);
      addTearDown(session.dispose);

      await session.activateDirect(
        mix('m'),
        'https://example.invalid/mix.mp4',
      );
      expect(session.activeId.value, 'adultmix:test:m');
      expect(session.playing.value, isTrue);
      expect(players.single.calls, contains('create:https://example.invalid/mix.mp4'));
      expect(players.single.calls, contains('play'));
      // 没有目录与集号：不写弹幕 vid，不记进度。
      expect(session.episodes, isEmpty);
      expect(session.activeVid.value, isNull);
      expect(session.activeEpisodeIndex, isNull);
      await session.release();
      expect(store.writes, isEmpty);
    });

    test('非法地址按失败处理：报错、不建播放器、不抛错', () async {
      final players = <ControlledNativePlayer>[];
      final session = directSession(players);
      addTearDown(session.dispose);

      await session.activateDirect(mix('m'), 'novel://{"title":"x"}');
      expect(players, isEmpty);
      expect(session.hasPlayer, isFalse);
      expect(session.playing.value, isFalse);
      expect(session.error.value, isNotNull);
    });

    test('短剧切到混入卡再切回：两边解码器都入池复用，不重建', () async {
      final players = <ControlledNativePlayer>[];
      final session = InlineVideoPlayback(
        directoryLoader: (id, tab) async => [
          [Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集')],
        ],
        contentLoader: (itemId, tab) async => {
          'video_url': 'https://example.invalid/$itemId.mp4',
        },
        playerFactory: () {
          final player = ControlledNativePlayer();
          players.add(player);
          return player;
        },
        historyStore: MemoryReaderStore(),
      );
      addTearDown(session.dispose);

      await session.activate(_series('a'));
      expect(players.single.calls, contains('play'));

      await session.activateDirect(
        mix('m'),
        'https://example.invalid/mix.mp4',
      );
      expect(players, hasLength(2));
      expect(
        players[1].calls,
        contains('create:https://example.invalid/mix.mp4'),
      );
      expect(players[1].calls, contains('play'));
      expect(players[0].disposed, isFalse, reason: '短剧解码器只入池不销毁');

      await session.activate(_series('a'));
      expect(players, hasLength(2), reason: '短剧从池里接回，不新建解码器');
      expect(
        players[0].calls.where((call) => call == 'play').length,
        2,
      );
      expect(players[1].disposed, isFalse, reason: '混入解码器只入池不销毁');
    });

    test('混入卡滑走入池、滑回接回，不新建解码器', () async {
      final players = <ControlledNativePlayer>[];
      final session = InlineVideoPlayback(
        directoryLoader: (id, tab) async => [
          [Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集')],
        ],
        contentLoader: (itemId, tab) async => {
          'video_url': 'https://example.invalid/$itemId.mp4',
        },
        playerFactory: () {
          final player = ControlledNativePlayer();
          players.add(player);
          return player;
        },
        historyStore: MemoryReaderStore(),
      );
      addTearDown(session.dispose);

      await session.activateDirect(
        mix('m'),
        'https://example.invalid/mix.mp4',
      );
      await session.activate(_series('b'));
      expect(players, hasLength(2));
      expect(players[0].disposed, isFalse, reason: '混入解码器只入池不销毁');

      await session.activateDirect(
        mix('m'),
        'https://example.invalid/mix.mp4',
      );
      expect(players, hasLength(2), reason: '混入卡从池里接回，不新建解码器');
      expect(
        players[0].calls.where((call) => call == 'play').length,
        2,
      );
      expect(session.activeId.value, 'adultmix:test:m');
      expect(session.playing.value, isTrue);
    });
  });

  test('首帧看门狗：卡 buffering 不出帧自动重取、再败换备选档', () async {
    // 上游整页有解码恢复/静默阶梯，内嵌面此前无首帧看门狗：
    // 流卡住不报错就永远转圈。现到期走 _fail 阶梯：先重取
    // 新链（同址），仍不出帧换备选档，备选出帧即恢复。
    final players = <ControlledNativePlayer>[];
    var contentCalls = 0;
    final session = InlineVideoPlayback(
      directoryLoader: (id, tab) async => [
        [Chapter(itemId: '$id-1', title: '第 1 集', volumeName: '剧集')],
      ],
      contentLoader: (itemId, tab) async {
        contentCalls++;
        return {
          'video_url': 'https://example.invalid/$itemId-720.mp4',
          'variants': [
            {
              'name': '720P',
              'url': 'https://example.invalid/$itemId-720.mp4',
              'key_hex': '',
              'height': 720,
            },
            {
              'name': '360P',
              'url': 'https://example.invalid/$itemId-360.mp4',
              'key_hex': '',
              'height': 360,
            },
          ],
        };
      },
      playerFactory: () {
        // 前两台（720 主档两次）永不出首帧；第三台（换到的
        // 360 备选）正常出帧。注意自动选档会先上最高档 720。
        final player = ControlledNativePlayer(
          hasFirstFrame: players.length >= 2,
        );
        players.add(player);
        return player;
      },
      historyStore: MemoryReaderStore(),
      firstFrameTimeout: const Duration(milliseconds: 60),
    );
    addTearDown(session.dispose);

    await session.activate(_series('a'));
    // 等看门狗两轮：重取（第2台）→ 换档（第3台 360）。
    for (var i = 0; i < 50 && players.length < 3; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    expect(players, hasLength(3));
    expect(
      players[0].calls,
      contains('create:https://example.invalid/a-1-720.mp4'),
    );
    expect(
      players[1].calls,
      contains('create:https://example.invalid/a-1-720.mp4'),
      reason: '第一阶梯重取新链',
    );
    expect(
      players[2].calls,
      contains('create:https://example.invalid/a-1-360.mp4'),
      reason: '第二阶梯换备选档',
    );
    expect(session.error.value, isNull);
    expect(session.firstFrame.value, isTrue);
    expect(contentCalls, greaterThanOrEqualTo(2));
  });
}
