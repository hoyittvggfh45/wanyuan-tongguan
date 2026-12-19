import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/film_strip_preview_preferences.dart';
import 'package:fqapp/services/preview_player_budget.dart';
import 'package:fqapp/widgets/film_strip/film_strip_preview.dart';
import 'package:fqapp/widgets/home/home_moyi_carousel.dart';

MediaItem item(String id, {String kind = 'video', String cover = 'x'}) =>
    MediaItem(
      id: id,
      title: '片$id',
      cover: cover,
      author: '',
      badge: '',
      ep: '',
      kind: kind,
      source: 'engine:s1',
    );

class FakePlayer implements HeroPreviewPlayer {
  bool disposed = false;
  bool playing = false;
  double? volume;
  @override
  int? get textureId => 7;
  @override
  double get displayAspectRatio => 16 / 9;
  @override
  Future<void> create(String url, String keyHex) async {}
  @override
  Future<void> setVolume(double v) async => volume = v;
  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> dispose() async => disposed = true;
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FilmStripPreviewPreferences.instance.resetForTest();
    PreviewPlayerBudget.instance.resetForTest();
    await FilmStripPreviewPreferences.instance.load();
  });

  group('数据源口径', () {
    test('小说漫画听书不进轮播，无视频返回空', () {
      final picked = moyiCarouselItems([
        item('b', kind: 'book'),
        item('m', kind: 'manga'),
        item('a', kind: 'audio'),
      ]);
      expect(picked, isEmpty);
    });

    test('短剧影视混合洗牌、去重、只视频', () {
      final mixed = moyiHeroMixedItems(
        drama: [
          item('d1'),
          item('d2'),
          item('b', kind: 'book'),
        ],
        film: [item('f1'), item('d1')],
        now: DateTime(2026, 12, 9, 1, 30),
      );
      expect(mixed.map((e) => e.id).toSet(), {'d1', 'd2', 'f1'});
      expect(mixed.every((e) => isVideoKind(e.kind)), isTrue);
    });

    test('播满推进下一页并回卷', () {
      expect(heroPreviewNextPage(0, 3), 1);
      expect(heroPreviewNextPage(2, 3), 0);
      expect(heroPreviewNextPage(0, 1), 0);
    });
  });

  group('hero 预览状态机', () {
    Future<FakePlayer> pumpCarousel(
      WidgetTester tester, {
      required HeroPreviewResolver resolve,
      void Function(MediaItem)? onOpen,
    }) async {
      final fake = FakePlayer();
      await tester.binding.setSurfaceSize(const Size(400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MoyiHeroCarousel(
              items: [item('a'), item('b')],
              onOpen: onOpen ?? (_) {},
              resolvePreview: resolve,
              playerFactory: () => fake,
            ),
          ),
        ),
      );
      await tester.pump();
      return fake;
    }

    testWidgets('停稳后静音播放，10 秒播满推进并释放', (tester) async {
      final fake = await pumpCarousel(
        tester,
        resolve: (_) async => const FilmStripSource('https://x/v.m3u8'),
      );
      await tester.pump(kHeroPreviewSettle + const Duration(milliseconds: 50));
      await tester.pump();
      expect(fake.playing, isTrue);
      expect(fake.volume, 0);
      expect(PreviewPlayerBudget.instance.heroActive.value, 1);
      // hero 占 1 + 封面预留 6，胶片带上限收紧到 1，总封顶 8。
      expect(PreviewPlayerBudget.instance.filmStripCap, 1);
      await tester.pump(kHeroPreviewPlay);
      await tester.pump(const Duration(milliseconds: 600));
      expect(fake.disposed, isTrue);
      expect(PreviewPlayerBudget.instance.heroActive.value, 0);
      // 已推进到第二张。
      expect(find.text('片b'), findsWidgets);
    });

    testWidgets('取流失败保持海报并恢复自动翻页', (tester) async {
      final fake = await pumpCarousel(tester, resolve: (_) async => null);
      await tester.pump(kHeroPreviewSettle + const Duration(milliseconds: 50));
      await tester.pump();
      expect(fake.playing, isFalse);
      expect(PreviewPlayerBudget.instance.heroActive.value, 0);
      await tester.pump(kHeroAutoAdvance + const Duration(milliseconds: 600));
      expect(find.text('片b'), findsWidgets);
    });

    testWidgets('点卡先停播再进详情，不双播', (tester) async {
      MediaItem? opened;
      final fake = await pumpCarousel(
        tester,
        resolve: (_) async => const FilmStripSource('https://x/v.m3u8'),
        onOpen: (item) => opened = item,
      );
      await tester.pump(kHeroPreviewSettle + const Duration(milliseconds: 50));
      await tester.pump();
      expect(fake.playing, isTrue);
      await tester.tap(find.byKey(const ValueKey('moyi-hero-a')));
      await tester.pump();
      expect(fake.disposed, isTrue);
      expect(opened?.id, 'a');
    });

    testWidgets('首张取流失败快速跳下一张并播放', (tester) async {
      final fake = await pumpCarousel(
        tester,
        resolve: (item) async =>
            item.id == 'a' ? null : const FilmStripSource('https://x/v.m3u8'),
      );
      await tester.pump(kHeroPreviewSettle + const Duration(milliseconds: 50));
      await tester.pump();
      expect(fake.playing, isFalse);
      // 失败 800ms 跳张 + 滑页动画 + 停稳取流，远早于 5 秒海报翻页。
      await tester.pump(kHeroPreviewFailAdvance);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(kHeroPreviewSettle + const Duration(milliseconds: 50));
      await tester.pump();
      expect(find.text('片b'), findsWidgets);
      expect(fake.playing, isTrue);
      expect(fake.volume, 0);
    });

    testWidgets('无马上看按钮，整卡点击进播放', (tester) async {
      MediaItem? opened;
      await pumpCarousel(
        tester,
        resolve: (_) async => const FilmStripSource('https://x/v.m3u8'),
        onOpen: (item) => opened = item,
      );
      await tester.pump();
      expect(find.text('马上看'), findsNothing);
      expect(find.byKey(const ValueKey('moyi-hero-watch-a')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('moyi-hero-a')));
      await tester.pump();
      expect(opened?.id, 'a');
    });

    testWidgets('后台预解析全部条目且同条只取一程', (tester) async {
      final calls = <String, int>{};
      final fake = await pumpCarousel(
        tester,
        resolve: (item) async {
          calls[item.id] = (calls[item.id] ?? 0) + 1;
          return const FilmStripSource('https://x/v.m3u8');
        },
      );
      await tester.pump(kHeroPreviewSettle + const Duration(milliseconds: 50));
      await tester.pump();
      await tester.pump();
      expect(fake.playing, isTrue);
      // 预解析把 b 也取了，a 起播与预解析共享一程不重复取。
      expect(calls, {'a': 1, 'b': 1});
    });

    testWidgets('开关关不预览', (tester) async {
      await FilmStripPreviewPreferences.instance.set(false);
      var resolved = false;
      await pumpCarousel(
        tester,
        resolve: (_) async {
          resolved = true;
          return const FilmStripSource('https://x/v.m3u8');
        },
      );
      await tester.pump(const Duration(seconds: 2));
      expect(resolved, isFalse);
    });
  });
}
