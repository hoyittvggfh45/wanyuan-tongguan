import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/music_page.dart';
import 'package:fqapp/pages/music_player_page.dart';
import 'package:fqapp/services/builtin_music.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/music_library_store.dart';
import 'package:fqapp/services/music_player.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/editable_bottom_nav_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeEngine implements MusicPlayerEngine {
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _completed = StreamController<bool>.broadcast();
  final _error = StreamController<Object>.broadcast();
  final List<String> loaded = [];
  bool playing = false;
  Duration? sought;

  @override
  Stream<Duration> get positionStream => _position.stream;
  @override
  Stream<Duration> get durationStream => _duration.stream;
  @override
  Stream<bool> get intentStream => _playing.stream;
  @override
  Stream<bool> get completedStream => _completed.stream;
  @override
  Stream<Object> get errorStream => _error.stream;

  @override
  Future<void> load(String url) async {
    loaded.add(url);
    _duration.add(const Duration(minutes: 3));
    _position.add(Duration.zero);
  }

  @override
  Future<void> play() async {
    playing = true;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    playing = false;
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    sought = position;
    _position.add(position);
  }

  void complete() => _completed.add(true);
  int pauseCalls = 0;
  void buffering() {} // isPlaying 掉 false 不进意图流,控制器不受影响
  void tick(Duration position) => _position.add(position);

  @override
  Future<void> dispose() async {}
}

const _a = MusicTrack(title: '甲歌', subtitle: '歌手甲', localPath: '/tmp/a.mp3');
const _b = MusicTrack(title: '乙歌', subtitle: '歌手乙', localPath: '/tmp/b.mp3');
const _c = MusicTrack(title: '丙歌', localPath: '/tmp/c.mp3');

MusicPlayerController _controller(_FakeEngine engine) => MusicPlayerController(
  resolver: (track) async => 'file://${track.localPath}',
  engine: engine,
  random: Random(1),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('自带播放器：队列播放、暂停、上下首、进度', () async {
    final engine = _FakeEngine();
    final player = _controller(engine);
    addTearDown(player.dispose);

    await player.playQueue(const [_a, _b, _c], 0);
    expect(player.current?.title, '甲歌');
    expect(player.playing, isTrue);
    expect(engine.loaded, ['file:///tmp/a.mp3']);

    await player.toggle();
    expect(player.playing, isFalse);
    await player.toggle();
    expect(player.playing, isTrue);

    await player.next();
    expect(player.current?.title, '乙歌');

    engine.tick(const Duration(seconds: 30));
    await Future<void>.delayed(Duration.zero);
    await player.previous(); // >3s 回本首开头
    expect(player.current?.title, '乙歌');
    expect(engine.sought, Duration.zero);

    await player.previous();
    expect(player.current?.title, '甲歌');

    await player.seek(const Duration(seconds: 90));
    expect(player.position, const Duration(seconds: 90));
    await player.seek(const Duration(minutes: 9)); // 钳到时长
    expect(player.position, const Duration(minutes: 3));
  });

  test('缓冲中暂停键真暂停、加载中也能暂停', () async {
    final engine = _FakeEngine();
    final player = _controller(engine);
    addTearDown(player.dispose);
    await player.playQueue(const [_a], 0);
    engine.buffering();
    await Future<void>.delayed(Duration.zero);
    expect(player.playing, isTrue);
    await player.toggle();
    expect(engine.pauseCalls, 1);
    expect(player.playing, isFalse);
  });

  test('播放模式：顺序队尾停、单曲循环重播、随机切歌', () async {
    final engine = _FakeEngine();
    final player = _controller(engine);
    addTearDown(player.dispose);

    await player.playQueue(const [_a, _b], 1);
    engine.complete();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(player.current?.title, '乙歌');
    expect(player.playing, isFalse);

    player.cycleMode();
    expect(player.mode, MusicPlaybackMode.repeatOne);
    await player.playQueue(const [_a, _b], 0);
    engine.complete();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(player.current?.title, '甲歌');
    expect(engine.loaded.where((u) => u.endsWith('a.mp3')).length, 2);

    player.cycleMode();
    expect(player.mode, MusicPlaybackMode.shuffle);
    await player.next();
    expect(player.current?.title, '乙歌');

    player.cycleMode();
    expect(player.mode, MusicPlaybackMode.sequence);
  });

  test('取流失败如实报错不假装播放', () async {
    final engine = _FakeEngine();
    final player = MusicPlayerController(
      resolver: (_) async => throw StateError('酷我这首歌取不到播放地址'),
      engine: engine,
    );
    addTearDown(player.dispose);
    await player.playQueue(const [_a], 0);
    expect(player.playing, isFalse);
    expect(player.error, contains('取不到播放地址'));
    expect(engine.loaded, isEmpty);
  });

  test('LRC 解析与当前行、内置源歌词取数', () async {
    final lines = parseLrc(
      '[00:01.00]第一句\n[00:05.50][00:10.00]副歌\n[ti:歌名]\n无时间戳',
    );
    expect(lines.map((l) => l.text), ['第一句', '副歌', '副歌']);
    expect(lyricIndexAt(lines, const Duration(seconds: 6)), 1);
    expect(lyricIndexAt(lines, Duration.zero), -1);

    final netease = await fetchBuiltinMusicLyrics(
      builtinMusicNeteaseId,
      '123',
      fetcher: (uri, _) async {
        expect(uri.path, '/api/song/lyric');
        return '{"lrc":{"lyric":"[00:01.00]网易歌词"}}';
      },
    );
    expect(netease, contains('网易歌词'));

    final kuwo = await fetchBuiltinMusicLyrics(
      'lx_music',
      'kw:456',
      fetcher: (uri, _) async {
        expect(uri.queryParameters['musicId'], '456');
        return '{"data":{"lrclist":[{"time":"1.5","lineLyric":"酷我歌词"}]}}';
      },
    );
    expect(kuwo, contains('[00:01.500]酷我歌词'));

    final missing = await fetchBuiltinMusicLyrics(
      builtinMusicKuwoId,
      '789',
      fetcher: (_, _) async => throw StateError('down'),
    );
    expect(missing, isEmpty);
  });

  test('音乐导航图标已换唱片', () {
    expect(bottomNavTabDef('music').label, '音乐');
    // 图标本体在 editable_bottom_nav_bar 定义为 disc_3，
    // 与听书 headphones、旧 audio_lines 区分。
    expect(
      bottomNavTabDef('music').icon,
      isNot(bottomNavTabDef('listen').icon),
    );
  });

  testWidgets('点歌进自带播放器底部条与全屏页，不进听书界面', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final engine = _FakeEngine();
    final player = MusicPlayerController(
      resolver: (track) async => 'https://example.invalid/${track.itemId}.mp3',
      engine: engine,
    );
    addTearDown(player.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: MusicPage(
          entriesLoader: () async => const [
            SourceEntry(
              id: 'm1',
              name: '测试音乐源',
              kind: SourceKind.pyImport,
              extra: {'contentType': 'music'},
            ),
          ],
          clientResolver: (_) async => _FakeClient(),
          store: MusicLibraryStore(),
          playerController: player,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('music_playback_bar')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('music_play_site:m1:s1')));
    await tester.pumpAndSettle();

    // 底部播放条出现，仍在音乐页，没有推听书 AudioPage。
    expect(find.byKey(const ValueKey('music_playback_bar')), findsOneWidget);
    expect(find.text('音乐'), findsOneWidget);
    expect(player.current?.title, '第一首');
    expect(player.playing, isTrue);
    expect(find.text('播放中'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('music_bar_toggle')));
    await tester.pumpAndSettle();
    expect(player.playing, isFalse);

    await tester.tap(find.byKey(const ValueKey('music_bar_next')));
    await tester.pumpAndSettle();
    expect(player.current?.title, '第二首');

    await tester.ensureVisible(
      find.byKey(const ValueKey('music_playback_bar')),
    );
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('music_playback_bar')),
        matching: find.text('第二首'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.byType(MusicPlayerPage), findsOneWidget);
    expect(find.text('音乐播放器'), findsOneWidget);
    expect(find.text('第二首'), findsWidgets);
    expect(find.byKey(const ValueKey('music_player_progress')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('music_player_mode')));
    await tester.pump(const Duration(milliseconds: 450));
    expect(player.mode, MusicPlaybackMode.repeatOne);

    await tester.tap(find.byKey(const ValueKey('music_player_previous')));
    await tester.pump(const Duration(milliseconds: 450));
    expect(player.current?.title, '第一首');

    await tester.tap(find.byKey(const ValueKey('music_player_close')));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.byType(MusicPlayerPage), findsNothing);
    expect(find.byKey(const ValueKey('music_playback_bar')), findsOneWidget);
  });
}

class _FakeClient extends DramaSiteContentClient {
  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('hot', '热门'),
  ];

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async =>
      const DramaSiteCatalogPage(
        items: [
          DramaSiteItem(id: 's1', title: '第一首', cover: '', remark: '歌手甲'),
          DramaSiteItem(id: 's2', title: '第二首', cover: '', remark: '歌手乙'),
        ],
        hasMore: false,
      );

  @override
  Future<List<DramaSiteItem>> search(String query) async => const [];

  @override
  Future<DramaSiteDetail> detail(String seriesId) async => DramaSiteDetail(
    id: seriesId,
    title: '详情',
    cover: '',
    synopsis: '',
    episodes: const [],
  );

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      const DramaPlaySource(url: 'https://example.invalid/song.mp3');
}
