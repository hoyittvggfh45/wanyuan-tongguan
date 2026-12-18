// 六板块 24 小时刷新节流（2026-12-14 用户令）：第一次打开真加载，
// 24 小时内再打开 / 切回出缓存不刷新，满 24 小时才刷新重新计时；
// 影视区 / 短剧区按站点分别记，各站计时互不影响；手动刷新重新
// 计时；计时落盘，重启不清零。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/home_provider.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/home_feed_cache.dart';
import 'package:fqapp/services/section_refresh_gate.dart';
import 'package:fqapp/widgets/home/drama_site_grid.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

MediaItem _item(String id, {String kind = 'manga'}) => MediaItem(
  id: id,
  title: id,
  cover: '',
  author: '',
  badge: '',
  ep: '',
  kind: kind,
);

Future<void> _flush() async {
  // 落盘写是 fire-and-forget，等 Hive 真写完再断言。
  await Future<void>.delayed(const Duration(milliseconds: 150));
}

class _CountingClient extends DramaSiteContentClient {
  _CountingClient(this.siteId, this.calls);

  final String siteId;
  final Map<String, int> calls;

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    calls[siteId] = (calls[siteId] ?? 0) + 1;
    return DramaSiteCatalogPage(
      items: [DramaSiteItem(id: '$siteId-1', title: '$siteId 片一', cover: '')],
      hasMore: false,
    );
  }

  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('all', '全部'),
  ];

  @override
  Future<DramaSiteDetail> detail(String seriesId) async =>
      DramaSiteDetail(id: seriesId, title: seriesId, cover: '', episodes: []);

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: '');
}

void main() {
  setUpAll(() async {
    final directory = await Directory.systemTemp.createTemp(
      'fqapp-section-refresh-24h-test-',
    );
    Hive.init(directory.path);
  });

  tearDown(() async {
    // widget 测试里 fire-and-forget 的落盘写可能还挂在 fake-async
    // 区，Hive.close() 会等它等到天荒地老；限时关，关不掉就放着
    // （临时目录随进程走，不影响断言）。
    try {
      await Hive.close().timeout(const Duration(seconds: 3));
    } catch (_) {}
    HomeFeedCache.hiveReady = false;
    SectionRefreshGate.hiveReady = false;
  });

  test('24 小时窗口边界：内不刷、满刷、无记录与时钟回拨真加载', () {
    final t0 = DateTime(2026, 12, 14, 7);
    expect(SectionRefreshGate.withinInterval(null, t0), isFalse);
    expect(
      SectionRefreshGate.withinInterval(
        t0,
        t0.add(const Duration(hours: 23, minutes: 59)),
      ),
      isTrue,
    );
    expect(
      SectionRefreshGate.withinInterval(t0, t0.add(const Duration(hours: 24))),
      isFalse,
    );
    expect(
      SectionRefreshGate.withinInterval(
        t0,
        t0.subtract(const Duration(hours: 1)),
      ),
      isFalse,
    );
  });

  test('按站记缓存：各站计时互不影响，满 24 小时过期，重启读落盘', () async {
    SectionRefreshGate.hiveReady = true;
    var now = DateTime(2026, 12, 14, 7);
    final gate = SectionRefreshGate(now: () => now);
    final keyA = SectionRefreshGate.gridKey(
      scope: 'film',
      siteId: 'site-a',
      categoryId: 'all',
    );
    final keyB = SectionRefreshGate.gridKey(
      scope: 'film',
      siteId: 'site-b',
      categoryId: 'all',
    );
    await gate.saveGrid(keyA, const [
      DramaSiteItem(id: 'a1', title: '甲片', cover: ''),
    ], hasMore: true);
    // 乙站没加载过：无缓存，切过去真加载。
    expect(await gate.freshGrid(keyB), isNull);
    // 23 小时后甲站仍出缓存。
    now = now.add(const Duration(hours: 23));
    final hitA = await gate.freshGrid(keyA);
    expect(hitA?.items.map((i) => i.id), ['a1']);
    expect(hitA?.hasMore, isTrue);
    // 乙站此时才第一次加载，计时从现在起，不受甲站影响。
    await gate.saveGrid(keyB, const [
      DramaSiteItem(id: 'b1', title: '乙片', cover: ''),
    ], hasMore: false);
    // 再过 2 小时：甲站满 24 小时过期真刷新，乙站还在窗口内。
    now = now.add(const Duration(hours: 2));
    expect(await gate.freshGrid(keyA), isNull);
    expect((await gate.freshGrid(keyB))?.items.single.id, 'b1');
    // 手动刷新甲站重新计时：再过 23 小时仍命中。
    await gate.saveGrid(keyA, const [
      DramaSiteItem(id: 'a2', title: '甲片二', cover: ''),
    ], hasMore: false);
    now = now.add(const Duration(hours: 23));
    expect((await gate.freshGrid(keyA))?.items.single.id, 'a2');
    // 重启（关盒重开、新实例）计时不清零。
    await gate.close();
    final reopened = SectionRefreshGate(now: () => now);
    expect((await reopened.freshGrid(keyA))?.items.single.id, 'a2');
    expect(await reopened.isFresh(keyA), isTrue);
    await reopened.close();
  });

  test('过期缓存 stale 仍可读：先出旧内容后台刷新，不整页转圈', () async {
    SectionRefreshGate.hiveReady = true;
    var now = DateTime(2026, 12, 14, 7);
    final gate = SectionRefreshGate(now: () => now);
    final key = SectionRefreshGate.gridKey(
      scope: 'film',
      siteId: 'stale-site',
      categoryId: 'movie',
    );
    await gate.saveGrid(key, const [
      DramaSiteItem(id: 's1', title: '旧片', cover: ''),
    ], hasMore: true);
    await gate.saveCategories(
      SectionRefreshGate.categoriesKey(scope: 'film', siteId: 'stale-site'),
      const [DramaSiteCategory('movie', '电影')],
    );
    now = now.add(const Duration(days: 3));
    // fresh 口径过期回 null（要真拉），stale 口径旧内容还在。
    expect(await gate.freshGrid(key), isNull);
    final stale = await gate.staleGrid(key);
    expect(stale?.items.single.id, 's1');
    expect(
      SectionRefreshGate.withinInterval(stale!.savedAt, now),
      isFalse,
    );
    final cateKey = SectionRefreshGate.categoriesKey(
      scope: 'film',
      siteId: 'stale-site',
    );
    expect(await gate.freshCategories(cateKey), isNull);
    expect((await gate.staleCategories(cateKey))?.single.id, 'movie');
    await gate.close();
  });

  test('空结果不落盘：下次打开仍真加载重试', () async {
    SectionRefreshGate.hiveReady = true;
    final gate = SectionRefreshGate();
    final key = SectionRefreshGate.gridKey(
      scope: 'drama',
      siteId: 'empty-site',
      categoryId: 'all',
    );
    await gate.saveGrid(key, const [], hasMore: false);
    expect(await gate.freshGrid(key), isNull);
    expect(await gate.isFresh(key), isFalse);
    await gate.close();
  });

  test('首页六板块：24 小时内不刷、满 24 小时刷、手动刷重新计时', () async {
    HomeFeedCache.hiveReady = true;
    SectionRefreshGate.hiveReady = true;
    var now = DateTime(2026, 12, 14, 7);
    final cache = HomeFeedCache();
    var calls = 0;

    Future<ProviderContainer> open() async {
      final provider = NotifierProvider<HomeNotifier, HomeState>(
        () => HomeNotifier(
          usesLocalTabs: true,
          sectionRefresh24h: true,
          initialTabIndex: HomeNotifier.tabs.indexOf('漫画'),
          feedCache: cache,
          sectionGate: SectionRefreshGate(now: () => now),
          mangaSearchLoader: ({int offset = 0}) async {
            calls++;
            return [
              SearchTab(title: '漫画', items: [_item('m$calls')]),
            ];
          },
          searchLoader: (query, {int page = 1}) async => [],
        ),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(provider.notifier).load();
      await _flush();
      expect(container.read(provider).items, isNotEmpty);
      return container;
    }

    // 第一次打开真加载。
    await open();
    expect(calls, 1);
    // 1 小时后重开：出缓存不刷新。
    now = now.add(const Duration(hours: 1));
    await open();
    expect(calls, 1);
    // 满 24 小时（距首次 25 小时）重开：真刷新一次。
    now = now.add(const Duration(hours: 24));
    await open();
    expect(calls, 2);
    // 手动刷新：窗口内也真拉，并重新计时。
    now = now.add(const Duration(hours: 1));
    final provider = NotifierProvider<HomeNotifier, HomeState>(
      () => HomeNotifier(
        usesLocalTabs: true,
        sectionRefresh24h: true,
        initialTabIndex: HomeNotifier.tabs.indexOf('漫画'),
        feedCache: cache,
        sectionGate: SectionRefreshGate(now: () => now),
        mangaSearchLoader: ({int offset = 0}) async {
          calls++;
          return [
            SearchTab(title: '漫画', items: [_item('m$calls')]),
          ];
        },
        searchLoader: (query, {int page = 1}) async => [],
      ),
    );
    final manual = ProviderContainer();
    addTearDown(manual.dispose);
    await manual.read(provider.notifier).load(manualRefresh: true);
    await _flush();
    expect(calls, 3);
    // 手动刷后 23 小时重开不刷；再过 2 小时满 24 小时才刷。
    now = now.add(const Duration(hours: 23));
    await open();
    expect(calls, 3);
    now = now.add(const Duration(hours: 2));
    await open();
    expect(calls, 4);
    await cache.close();
  });

  testWidgets('影视区切站：每站首切真加载，24 小时内切回出该站缓存', (tester) async {
    SharedPreferences.setMockInitialValues({});
    // Hive 真 IO 在 fake-async 区不完成，开盒与落盘等待都走 runAsync。
    await tester.runAsync(() async {
      SectionRefreshGate.hiveReady = true;
      await SectionRefreshGate.instance.warmUp();
    });
    final calls = <String, int>{};

    Widget host(String siteId) => MaterialApp(
      theme: ThemeData(brightness: Brightness.dark),
      home: Scaffold(
        body: CustomScrollView(
          slivers: [
            DramaSiteGrid(
              key: ValueKey('film-$siteId'),
              siteId: siteId,
              categoryId: 'all',
              gridWidth: 800,
              showFilterBar: false,
              sectionCacheScope: 'film',
              client: _CountingClient(siteId, calls),
            ),
          ],
        ),
      ),
    );

    Future<void> settle() async {
      // 先放真 IO 把落盘写完，再 pump 让缓存命中路径落地。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }

    // 首切甲站真加载。
    await tester.pumpWidget(host('gate-site-a'));
    await settle();
    expect(calls['gate-site-a'], 1);
    expect(find.text('gate-site-a 片一'), findsWidgets);
    // 切乙站：乙站第一次，真加载。
    await tester.pumpWidget(host('gate-site-b'));
    await settle();
    expect(calls['gate-site-b'], 1);
    // 切回甲站：24 小时内出甲站缓存，不重新拉。
    await tester.pumpWidget(host('gate-site-a'));
    await settle();
    expect(calls['gate-site-a'], 1);
    expect(find.text('gate-site-a 片一'), findsWidgets);
    // 切回乙站同理。
    await tester.pumpWidget(host('gate-site-b'));
    await settle();
    expect(calls['gate-site-b'], 1);
  });
}
