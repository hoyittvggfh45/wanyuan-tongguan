// 短剧复查（2026-12-18）：登记分类只有「全部」的站首屏喂
// 伪分类 'all'，一批站回空/抛错看着打不开。网格须换首个
// 真实分类重试一次。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/widgets/home/drama_site_grid.dart';

class _AllEmptyClient extends DramaSiteContentClient {
  final seen = <String>[];
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    seen.add(categoryId);
    if (categoryId == 'all') {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    return const DramaSiteCatalogPage(
      items: [DramaSiteItem(id: 'v1', title: '真分类短剧', cover: '')],
      hasMore: false,
    );
  }

  @override
  Future<List<DramaSiteCategory>> categories() async => [
    const DramaSiteCategory('all', '全部'),
    const DramaSiteCategory('duanju', '短剧'),
  ];

  @override
  Future<DramaSiteDetail> detail(String seriesId) async =>
      DramaSiteDetail(id: seriesId, title: seriesId, cover: '', episodes: const []);

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: '');
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('all 空回包换首个真实分类重试出列表', (tester) async {
    final client = _AllEmptyClient();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              DramaSiteGrid(
                siteId: 'hope_plugin:fake',
                categoryId: 'all',
                gridWidth: 800,
                client: client,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(client.seen, containsAllInOrder(['all', 'duanju']));
    expect(find.text('真分类短剧'), findsWidgets);
  });
}
