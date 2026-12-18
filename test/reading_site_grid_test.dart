import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/zone_source_gate.dart';
import 'package:fqapp/widgets/home/reading_site_grid.dart';

/// 阅读区单源目录网格测试（2026-12-02，漫画区同日续补）：钉住
/// 「切换后消费端用新源」——选了哪个源，目录就从哪个源的客户端
/// 按当前分类取，翻页接着同源同分类往下取；换源 / 换分类
/// （siteId / categoryId 变）重新从第一页取。不点卡（点卡走站内
/// 详情链路，归详情页测试管），本文件只验取数与渲染。
class _FakeReadingClient implements DramaSiteContentClient {
  _FakeReadingClient(this.pages);

  /// (分类, 页) → 该页条目（标题即 id，方便断言）。
  final Map<(String, int), List<String>> pages;
  final List<(String, int)> catalogCalls = [];

  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('all', '全部'),
    DramaSiteCategory('xuanhuan', '玄幻'),
  ];

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    catalogCalls.add((categoryId, page));
    final titles = pages[(categoryId, page)] ?? const <String>[];
    return DramaSiteCatalogPage(
      items: [
        for (final title in titles)
          DramaSiteItem(id: title, title: title, cover: ''),
      ],
      hasMore: pages.containsKey((categoryId, page + 1)),
    );
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) =>
      throw UnimplementedError('本测试不点卡');

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) =>
      throw UnimplementedError('本测试不点卡');

  @override
  Future<List<DramaSiteItem>> search(String query) async => const [];
}

class _FakeSearchOnlyClient extends _FakeReadingClient
    implements SearchOnlyContentClient {
  _FakeSearchOnlyClient() : super({});

  final List<String> searchCalls = [];

  @override
  bool get searchOnly => true;

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    searchCalls.add(query);
    return const [DramaSiteItem(id: 'b1', title: '搜到的听读书', cover: '')];
  }
}

/// 第 2 页恒抛错、第 3 页有书：翻页应同页重试后跳页续取。
class _FakeFlakyPageClient extends _FakeReadingClient {
  _FakeFlakyPageClient()
    : super({
        ('all', 1): ['第一页书'],
        ('all', 3): ['第三页书'],
      });

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    if (page == 2) {
      catalogCalls.add((categoryId, page));
      throw StateError('该页暂时不可用');
    }
    final result = await super.catalog(categoryId, page);
    // 第 1 页 hasMore 须为真才有翻页入口（父类按下一页键算，
    // 这里第 2 页是坏页没有键）。
    return DramaSiteCatalogPage(
      items: result.items,
      hasMore: page == 1 ? true : result.hasMore,
    );
  }
}

Widget _host(ReadingSiteGrid grid) {
  return MaterialApp(
    home: Scaffold(body: CustomScrollView(slivers: [grid])),
  );
}

void main() {
  testWidgets('按所选源 + 当前分类取目录并渲染', (tester) async {
    final client = _FakeReadingClient({
      ('xuanhuan', 1): ['斗破苍穹', '凡人修仙传'],
    });
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'yinse',
          zone: ReadingZone.novel,
          categoryId: 'xuanhuan',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(client.catalogCalls, [('xuanhuan', 1)]);
    expect(find.text('斗破苍穹'), findsOneWidget);
    expect(find.text('凡人修仙传'), findsOneWidget);
  });

  testWidgets('加载更多接着同源同分类取下一页并追加', (tester) async {
    final client = _FakeReadingClient({
      ('all', 1): ['第一页书'],
      ('all', 2): ['第二页书'],
    });
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'hsvoice31',
          zone: ReadingZone.audio,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第一页书'), findsOneWidget);
    expect(find.text('第二页书'), findsNothing);

    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();

    expect(client.catalogCalls, [('all', 1), ('all', 2)]);
    expect(find.text('第一页书'), findsOneWidget);
    expect(find.text('第二页书'), findsOneWidget);
  });

  testWidgets('换分类后从第一页重新取（旧分类结果不残留）', (tester) async {
    final client = _FakeReadingClient({
      ('all', 1): ['全部里的书'],
      ('xuanhuan', 1): ['玄幻里的书'],
    });
    ReadingSiteGrid grid(String categoryId) => ReadingSiteGrid(
      key: ValueKey('grid-$categoryId'),
      siteId: 'aabook',
      zone: ReadingZone.novel,
      categoryId: categoryId,
      gridWidth: 360,
      client: client,
    );
    await tester.pumpWidget(_host(grid('all')));
    await tester.pumpAndSettle();
    expect(find.text('全部里的书'), findsOneWidget);

    await tester.pumpWidget(_host(grid('xuanhuan')));
    await tester.pumpAndSettle();
    expect(client.catalogCalls.last, ('xuanhuan', 1));
    expect(find.text('玄幻里的书'), findsOneWidget);
    expect(find.text('全部里的书'), findsNothing);
  });

  testWidgets('漫画区单源态：按所选漫画源 + 当前分类取目录并渲染', (tester) async {
    final client = _FakeReadingClient({
      ('all', 1): ['一拳超人', '咒术回战'],
      ('all', 2): ['第二页漫画'],
    });
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'kuaikan',
          zone: ReadingZone.comic,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(client.catalogCalls, [('all', 1)]);
    expect(find.text('一拳超人'), findsOneWidget);
    expect(find.text('咒术回战'), findsOneWidget);

    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(client.catalogCalls, [('all', 1), ('all', 2)]);
    expect(find.text('第二页漫画'), findsOneWidget);
  });

  testWidgets('只有搜索的书源：不拉目录，站内搜书出结果', (tester) async {
    final client = _FakeSearchOnlyClient();
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'wasm_plugin:org.demo.books',
          zone: ReadingZone.novel,
          categoryId: 'search',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.catalogCalls, isEmpty);
    expect(find.text('搜书开始阅读'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('reading-site-search-field')),
      '听读书',
    );
    await tester.tap(find.byKey(const ValueKey('reading-site-search-button')));
    await tester.pumpAndSettle();
    expect(client.searchCalls, ['听读书']);
    expect(find.text('搜到的听读书'), findsOneWidget);
    expect(find.text('点开书籍即可阅读、听读'), findsOneWidget);
  });

  testWidgets('听书伪分类 all 空回包：换首个真实分类出书，翻页接着真分类', (tester) async {
    // 2026-12-18 用户报听书不能翻页选书：选源落地先喂 'all'，
    // 听书源对 'all' 回空、分类条等分类接口，整格没书可选。
    final client = _FakeReadingClient({
      ('xuanhuan', 1): ['听书第一页'],
      ('xuanhuan', 2): ['听书第二页'],
    });
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'tingyou',
          zone: ReadingZone.audio,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('听书第一页'), findsOneWidget);

    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(find.text('听书第二页'), findsOneWidget);
    expect(client.catalogCalls, [
      ('all', 1),
      ('xuanhuan', 1),
      ('xuanhuan', 2),
    ]);
  });

  testWidgets('翻页整页重复时自动续取下一页不停在原地', (tester) async {
    final client = _FakeReadingClient({
      ('all', 1): ['同一本书'],
      ('all', 2): ['同一本书'],
      ('all', 3): ['新的一本书'],
    });
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'tingyou',
          zone: ReadingZone.audio,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(find.text('新的一本书'), findsOneWidget);
    expect(client.catalogCalls, [('all', 1), ('all', 2), ('all', 3)]);
  });

  testWidgets('滑到底自动翻页，不用点加载更多', (tester) async {
    final client = _FakeReadingClient({
      ('all', 1): [for (var i = 0; i < 30; i++) '第一页书$i'],
      ('all', 2): ['第二页的书'],
    });
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'tingyou',
          zone: ReadingZone.audio,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.catalogCalls, [('all', 1)]);

    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, -4000),
      4000,
    );
    await tester.pumpAndSettle();
    expect(client.catalogCalls, contains(('all', 2)));
  });

  testWidgets('翻页坏页同页重试后跳下一页续取不停摆', (tester) async {
    // 2026-12-18 用户截图听书翻页加载失败：单页坏死时手点
    // 重试还是同一坏页。现自动重试同页一次、仍失败跳页。
    final client = _FakeFlakyPageClient();
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'tingyou',
          zone: ReadingZone.audio,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第一页书'), findsOneWidget);

    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(find.text('第三页书'), findsOneWidget);
    expect(find.text('加载失败，点我重试'), findsNothing);
    expect(client.catalogCalls, [
      ('all', 1),
      ('all', 2),
      ('all', 2),
      ('all', 3),
    ]);
  });

  testWidgets('目录为空时给空态，不冒充有内容', (tester) async {
    final client = _FakeReadingClient({});
    await tester.pumpWidget(
      _host(
        ReadingSiteGrid(
          siteId: 'aabook',
          zone: ReadingZone.novel,
          categoryId: 'all',
          gridWidth: 360,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('暂无内容'), findsOneWidget);
  });
}
