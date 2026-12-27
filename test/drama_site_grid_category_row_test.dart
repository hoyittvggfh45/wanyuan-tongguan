// 一级分类不重复（2026-12-27 用户截图补丁90点播疯狂的鸡巴：
// 顶部已有一级分类行，筛选区又摆分类行）+ 筛选区 8 号紧凑。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/widgets/home/drama_site_grid.dart';

class _CatClient extends DramaSiteContentClient {
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async =>
      DramaSiteCatalogPage(
        items: const [DramaSiteItem(id: 'v1', title: '片一', cover: '')],
        hasMore: false,
      );

  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('home', '首页最新'),
    DramaSiteCategory('gc', '国产自拍'),
    DramaSiteCategory('sub1', '子一', parentId: 'home'),
  ];

  @override
  Future<DramaSiteDetail> detail(String seriesId) async =>
      DramaSiteDetail(id: seriesId, title: seriesId, cover: '', episodes: const []);

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: '');
}

Future<void> _pump(WidgetTester tester, DramaSiteGrid grid) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: Brightness.dark),
      home: Scaffold(body: CustomScrollView(slivers: [grid])),
    ),
  );
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('顶部已有分类行：筛选区不摆一级、只留二级排序字母且8号', (tester) async {
    await _pump(
      tester,
      DramaSiteGrid(
        siteId: 'test:cat',
        categoryId: 'home',
        gridWidth: 1080,
        showCategoryRow: false,
        client: _CatClient(),
      ),
    );
    expect(find.text('分类'), findsNothing);
    expect(find.text('国产自拍'), findsNothing);
    expect(find.text('二级分类'), findsOneWidget);
    expect(find.text('排序'), findsOneWidget);
    expect(find.text('标题/番号'), findsOneWidget);
    // 二级行在排序行上方（一级之下紧跟二级/标签再排序）。
    expect(
      tester.getTopLeft(find.text('二级分类')).dy,
      lessThan(tester.getTopLeft(find.text('排序')).dy),
    );
    final label = tester.widget<Text>(find.text('二级分类'));
    expect(label.style?.fontSize, 8);
    final chipText = tester.widget<Text>(find.text('子一'));
    expect(chipText.style?.fontSize, 8);
  });

  testWidgets('没顶行的区：筛选区照摆一级分类行', (tester) async {
    await _pump(
      tester,
      DramaSiteGrid(
        siteId: 'test:cat',
        categoryId: 'home',
        gridWidth: 1080,
        client: _CatClient(),
      ),
    );
    expect(find.text('分类'), findsOneWidget);
    expect(find.text('国产自拍'), findsOneWidget);
  });
}
