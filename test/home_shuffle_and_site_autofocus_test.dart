import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/home_shuffle_rail.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

/// 2026-12-08 用户令的两条：
/// ① 首页「随机推荐」轨道（成人站 + 随机站混排，点卡回 MediaItem）；
/// ② 站点列表每次打开自动定位到当前选中的站（不传 focusSiteId 也生效）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  MediaItem item(String id, String title) => MediaItem(
    id: id,
    title: title,
    cover: '',
    author: '',
    badge: '',
    ep: '',
    kind: 'video',
    seriesId: id,
    source: 'engine:site-$id',
  );

  group('首页随机推荐轨道', () {
    setUp(HomeShuffleFilmRail.clearCacheForTest);

    test('轮播候选认内置站、平行行去重、残行与未开18成人站不进', () {
      SourceEntry entry(
        String id,
        String name, {
        Map<String, dynamic> extra = const {},
      }) => SourceEntry(
        id: id,
        name: name,
        kind: SourceKind.pyImport,
        extra: {'contentType': 'video', 'path': '/tmp/$id.py', ...extra},
      );

      final entries = [
        entry('seed_film', '内置影视', extra: {'builtin': true, 'seedId': 'film'}),
        entry('film', '内置影视平行行', extra: {'sqlCanon': 'film'}),
        entry(
          'plugin:film',
          '市场影视',
          extra: {'siteZone': 'plugin', 'sqlCanon': 'film'},
        ),
        entry('residual', '残行', extra: {'path': ''}),
        entry('adult', '🔞成人站'),
        entry('novel', '小说站', extra: {'contentType': 'novel'}),
      ];

      expect(
        homeShuffleCandidateEntries(
          entries,
          adultEnabled: false,
        ).map((e) => e.id),
        ['seed_film', 'plugin:film'],
      );
      expect(
        homeShuffleCandidateEntries(
          entries,
          adultEnabled: true,
        ).map((e) => e.id),
        ['seed_film', 'plugin:film', 'adult'],
      );
    });
    testWidgets('有数据时按条出卡，点卡回调同一条', (tester) async {
      final opened = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeShuffleFilmRail(
                  loader: () async => [item('1', '甲片'), item('2', '乙片')],
                  onOpen: (media) => opened.add(media.id),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('推荐'), findsOneWidget);
      expect(find.text('随机推荐'), findsNothing);
      expect(find.byKey(const ValueKey('home-shuffle-1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home-shuffle-2')));
      await tester.pump();
      expect(opened, ['2']);
    });

    testWidgets('没有内容时整块不占位（不出现空标题）', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [HomeShuffleFilmRail(loader: () async => const [])],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('推荐'), findsNothing);
    });

    testWidgets('加载超时不出无限转圈，出重试且重试能出内容', (tester) async {
      HomeShuffleFilmRail.clearCacheForTest();
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeShuffleFilmRail(
                  loadTimeout: const Duration(seconds: 5),
                  loader: () {
                    calls++;
                    // 第一次永不返回（挂站），重试后正常返回。
                    return calls == 1
                        ? Completer<List<MediaItem>>().future
                        : Future.value([item('9', '重试片')]);
                  },
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const ValueKey('home-shuffle-retry')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home-shuffle-retry')));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('home-shuffle-9')), findsOneWidget);
      HomeShuffleFilmRail.clearCacheForTest();
    });

    testWidgets('有缓存时先出缓存不转圈，刷新失败也保留缓存', (tester) async {
      HomeShuffleFilmRail.clearCacheForTest();
      // 先成功一次灌缓存。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeShuffleFilmRail(loader: () async => [item('7', '缓存片')]),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('home-shuffle-7')), findsOneWidget);
      // 重进：loader 挂死也应立即显示缓存、无转圈。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeShuffleFilmRail(
                  key: const ValueKey('second'),
                  loadTimeout: const Duration(seconds: 5),
                  loader: () => Completer<List<MediaItem>>().future,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('home-shuffle-7')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      expect(find.byKey(const ValueKey('home-shuffle-7')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-shuffle-retry')), findsNothing);
      HomeShuffleFilmRail.clearCacheForTest();
    });
  });

  group('站点列表自动定位', () {
    const entries = <SiteGridEntry>[
      (
        id: 'b-drama',
        name: '内置短剧',
        zone: SiteGridZone.builtin,
        group: SiteGridGroup.shortDrama,
      ),
      (
        id: 'i-video',
        name: '导入影视站',
        zone: SiteGridZone.import,
        group: SiteGridGroup.video,
      ),
    ];

    testWidgets('只给 selectedId 时也切到该站所在区并定位', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SiteGridDialog(
              sites: entries,
              selectedId: 'i-video',
              initialZone: SiteGridZone.builtin,
            ),
          ),
        ),
      );
      await tester.pump();
      // 选中站在导入区：打开时应该已经在导入区，而不是停在内置区。
      expect(
        find.byKey(const ValueKey('site-grid-row-i-video')),
        findsOneWidget,
      );
      // 滚动定位的那一次 ensureVisible 不能把弹窗搞崩（pump 两帧后仍在）。
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byKey(const ValueKey('site-grid-row-i-video')),
        findsOneWidget,
      );
    });

    testWidgets('显式 focusSiteId 优先于 selectedId', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SiteGridDialog(
              sites: entries,
              selectedId: 'b-drama',
              focusSiteId: 'i-video',
              initialZone: SiteGridZone.builtin,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('site-grid-row-i-video')),
        findsOneWidget,
      );
    });
  });

  group('首页推荐改名更多与每日轮换两次', () {
    test('一天两轮：上午下午种子不同、半日内稳定、次日换', () {
      final am = homeRecommendRotationSeed(DateTime(2026, 12, 20, 9));
      final am2 = homeRecommendRotationSeed(DateTime(2026, 12, 20, 11, 59));
      final pm = homeRecommendRotationSeed(DateTime(2026, 12, 20, 12));
      final nextAm = homeRecommendRotationSeed(DateTime(2026, 12, 21, 9));
      expect(am, am2);
      expect(pm, isNot(am));
      expect(nextAm, isNot(am));
      expect(nextAm, isNot(pm));
    });

    testWidgets('推荐标题行右边更多可点', (tester) async {
      HomeShuffleFilmRail.clearCacheForTest();
      var more = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeShuffleFilmRail(
                  onMore: () => more++,
                  loader: () async => [item('1', '片一')],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('更多'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home-recommend-more')));
      expect(more, 1);
    });
  });
}
