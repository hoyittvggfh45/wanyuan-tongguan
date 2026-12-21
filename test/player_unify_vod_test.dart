// 播放器统一批（2026-12-19 用户令）：演员库/挂载库播放器
// 统一按照点播 FilmInlinePlayer 来——顶栏返回/MPV/方向/全
// 屏、底栏倍速/画质/字幕/选集/剧场/画中画/全屏+进度行；
// 画面按视频真实比例完整显示不拉伸（此前 Texture 撑满
// 16/10 舞台变形，用户报「都没有比例」）。短剧详情统一钉
// 顶内嵌播放器，网盘多媒体已走点播详情链。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_inline_player.dart';
import 'dart:io';

import 'package:hive_ce/hive.dart';

import 'package:fqapp/models/playlet_comment.dart';
import 'package:fqapp/pages/series_detail_page.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/series_detail/film_inline_player.dart';

import 'support/controlled_player.dart';
import 'support/fakes.dart';
import 'support/series_detail_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('player-unify-test-');
    Hive.init(directory.path);
    await ShelfStore.instance.init();
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  testWidgets('演员库播放器控件与点播同款、画面按真实比例', (tester) async {
    final players = <ControlledNativePlayer>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AspectRatio(
            aspectRatio: 16 / 9,
            child: ActressInlinePlayer(
              url: 'https://example.invalid/a.mp4',
              title: 'TEST-001',
              playerFactory: () {
                final player = ControlledNativePlayer();
                players.add(player);
                return player;
              },
              onFullscreen: (_) {},
              onOpenEpisodes: () {},
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    players.single.emitVideoSize(720, 1280);
    players.single.emitFirstFrame();
    await tester.pump();

    // 点播同款顶栏/底栏。
    expect(find.byKey(const ValueKey('inline-player-back')), findsOneWidget);
    expect(find.text('MPV'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('inline-player-orientation')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inline-player-quality')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('inline-player-subtitle')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('inline-player-episodes')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inline-player-theater')), findsOneWidget);
    expect(find.byKey(const ValueKey('inline-player-seek')), findsOneWidget);

    // 竖屏视频在 16/9 舞台里按 9/16 完整显示，不撑满拉伸。
    final texture = find.byKey(const ValueKey('inline-player-texture'));
    expect(texture, findsOneWidget);
    final size = tester.getSize(texture);
    expect(size.width / size.height, closeTo(720 / 1280, 0.01));
    final stage = tester.getSize(find.byType(ActressInlinePlayer));
    expect(size.width, lessThan(stage.width));
  });

  // 2026-12-20 用户实报详情页页顶与播放器两个返回：页顶已有
  // 常显返回时播放器关掉自己的，顶栏其余控件照常。
  testWidgets('showBackButton 关时播放器不画第二个返回', (tester) async {
    final players = <ControlledNativePlayer>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AspectRatio(
            aspectRatio: 16 / 9,
            child: ActressInlinePlayer(
              url: 'https://example.invalid/a.mp4',
              title: 'TEST-001',
              showBackButton: false,
              playerFactory: () {
                final player = ControlledNativePlayer();
                players.add(player);
                return player;
              },
              onFullscreen: (_) {},
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    players.single.emitFirstFrame();
    await tester.pump();
    expect(find.byKey(const ValueKey('inline-player-back')), findsNothing);
    expect(find.text('MPV'), findsOneWidget);
    // 全屏只留底栏一个，顶栏那个删除（2026-12-21 用户令）。
    expect(
      find.byKey(const ValueKey('inline-player-fullscreen-top')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('inline-player-fullscreen')),
      findsOneWidget,
    );
  });

  testWidgets('短剧详情统一钉顶内嵌播放器、无底部大播放钮', (tester) async {
    await pumpSeriesDetail(
      tester,
      detail: seriesDetailFixture(),
      episodes: [for (var i = 0; i < 3; i++) chapterAt(i)],
    );
    expect(find.byType(FilmInlinePlayer), findsOneWidget);
    expect(
      find.byKey(const ValueKey('series-detail-bottom-play-button')),
      findsNothing,
    );
  });

  // 真实入口形状回归（2026-12-19 用户实报短剧区点播区详情页
  // 播放器海报墙不见）：openDramaSiteItem 恒传 onPlaySelection
  // 与 onFullscreenSelection，此前拿 onPlaySelection 关门把
  // 播放器和海报墙一起关掉、只剩黑底加底部大钮。测试必须按
  // 真实入口传参，不许只测无回调的构造。
  testWidgets('真实入口传选集回调时播放器与海报墙都在', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SeriesDetailPage(
          seriesId: 'film-1',
          historyStore: MemoryReaderStore(),
          title: '抽象三国第一季',
          cover: 'https://example.invalid/poster.jpg',
          episodes: [for (var i = 0; i < 3; i++) chapterAt(i)],
          seriesLoader: (_) async => seriesDetailFixture(),
          siteDetailLoader: (_) async => const FilmSiteDetail(
            synopsis: '简介',
            extra: {'play_from': '在线播放'},
            stills: ['https://example.invalid/still.jpg'],
          ),
          commentLoader: (_) async => const PlayletCommentPage(),
          contentLoader: (_, _) async => throw Exception('test-no-stream'),
          shortReviewsLoader: (_) async => const [],
          onPlaySelection: (_, _, _) {},
          onFullscreenSelection: (_, _, _) {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(FilmInlinePlayer), findsOneWidget);
    expect(
      find.byKey(const ValueKey('moyi-detail-background-image')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('series-detail-bottom-play-button')),
      findsNothing,
    );
    // 番号补全的 4 秒超时定时器冲掉，不留 pending timer。
    await tester.pump(const Duration(seconds: 5));
  });
}
