// folder 页内下钻（2026-12-20 用户实测）：8k影库演员大全点头像
// folder 下钻跳转新页面，用户问「视频列表怎么会跳转页面」；改
// 筛选器页内切换后问「演员的头像呢」。口径：分类页女优头像格，
// 点头像本页内切换成她的作品列表不跳新页面，带返回上一级/
// 面包屑；条目没声明 type_name 时靠分类名认女优补头像。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/widgets/home/drama_site_grid.dart';

class _ActressClient extends DramaSiteContentClient {
  final List<String> catalogCalls = [];

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    catalogCalls.add(categoryId);
    if (categoryId == 'actresses') {
      return const DramaSiteCatalogPage(
        items: [
          // 条目 category 为空（8k 形态）：靠分类名「演员大全」认女优。
          DramaSiteItem(
            id: 'a1',
            title: '波多野结衣',
            cover: '',
            kind: 'folder',
            folderId: 'actress:a1',
          ),
          DramaSiteItem(
            id: 'a2',
            title: '三上悠亚',
            cover: '',
            kind: 'folder',
            folderId: 'actress:a2',
          ),
        ],
        hasMore: false,
      );
    }
    if (categoryId == 'actress:a1') {
      return const DramaSiteCatalogPage(
        items: [
          DramaSiteItem(id: 'w1', title: '作品一号', cover: ''),
          DramaSiteItem(id: 'w2', title: '作品二号', cover: ''),
        ],
        hasMore: false,
      );
    }
    return const DramaSiteCatalogPage(items: [], hasMore: false);
  }

  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('actresses', '演员大全'),
  ];

  @override
  Future<DramaSiteDetail> detail(String seriesId) async =>
      DramaSiteDetail(id: seriesId, title: seriesId, cover: '', episodes: const []);

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: '');
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('女优 folder 判定认分类名：条目 category 为空也认', () {
    const item = DramaSiteItem(
      id: 'a1',
      title: '波多野结衣',
      cover: '',
      kind: 'folder',
      folderId: 'actress:a1',
    );
    expect(item.isActressFolder, isFalse);
    expect(item.isActressFolderIn('演员大全'), isTrue);
    expect(item.isActressFolderIn('女优'), isTrue);
    expect(item.isActressFolderIn('最新更新'), isFalse);
    expect(isActressCategoryName('actress'), isTrue);
  });

  testWidgets('点头像页内下钻出作品列表，面包屑返回上一级还原头像格', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final client = _ActressClient();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.dark),
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              DramaSiteGrid(
                siteId: 'py:8k',
                categoryId: 'actresses',
                gridWidth: 1080,
                columns: 3,
                client: client,
                browseCategory: const DramaSiteCategory('actresses', '演员大全'),
              ),
            ],
          ),
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('波多野结衣'), findsOneWidget);
    expect(find.byKey(const ValueKey('drill-breadcrumb')), findsNothing);

    // 点头像卡：本页内切换，不 push 新页面（仍在同一 Scaffold）。
    await tester.tap(find.byKey(const ValueKey('site-card-a1')));
    await _settle(tester);
    expect(client.catalogCalls, contains('actress:a1'));
    expect(find.text('作品一号'), findsOneWidget);
    expect(find.text('作品二号'), findsOneWidget);
    expect(find.byKey(const ValueKey('drill-breadcrumb')), findsOneWidget);
    expect(find.byKey(const ValueKey('drill-back')), findsOneWidget);
    // 面包屑：演员大全 › 波多野结衣。
    expect(find.text('演员大全'), findsOneWidget);
    expect(find.text('波多野结衣'), findsOneWidget);

    // 返回上一级：还原头像格快照，不重新拉分类。
    final callsBefore = client.catalogCalls.length;
    await tester.tap(find.byKey(const ValueKey('drill-back')));
    await _settle(tester);
    expect(find.text('三上悠亚'), findsOneWidget);
    expect(find.byKey(const ValueKey('drill-breadcrumb')), findsNothing);
    expect(client.catalogCalls.length, callsBefore);
    // 头像候选链/封面重试定时器收尾，不留 pending timer。
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 30));
    }
  });
}
