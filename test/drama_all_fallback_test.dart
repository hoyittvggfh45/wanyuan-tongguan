// 短剧复查（2026-12-18）：登记分类只有「全部」的站首屏喂
// 伪分类 'all'，一批站回空/抛错看着打不开。网格须换首个
// 真实分类重试一次。
import 'dart:async';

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
  Future<DramaSiteDetail> detail(String seriesId) async => DramaSiteDetail(
    id: seriesId,
    title: seriesId,
    cover: '',
    episodes: const [],
  );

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

  testWidgets('父分类空换子分类出列表', (tester) async {
    final client = _ParentEmptyClient();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              DramaSiteGrid(
                siteId: 'jar:fake',
                categoryId: 'parent',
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
    expect(client.seen, containsAllInOrder(['parent', 'child']));
    expect(find.text('子分类作品'), findsWidgets);
    expect(find.text('暂无内容'), findsNothing);
  });

  // 2026-12-27 卡刷新同类扫：目录挂住不许无限「正在刷新内容」，
  // 总预算到点摆超时错误可重试，阶梯候选不串行叠加等待。
  testWidgets('目录挂住总预算到点摆超时不卡转圈', (tester) async {
    final client = _HangClient();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              DramaSiteGrid(
                siteId: 'jar:hang',
                categoryId: 'parent',
                gridWidth: 800,
                client: client,
                loadTimeout: const Duration(milliseconds: 300),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('正在刷新内容'), findsNothing);
    expect(find.text('加载超时，请重试。'), findsWidgets);
    // 首试吃光预算后不再串行试阶梯候选。
    expect(client.seen, ['parent']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('真实分类空且无子分类换 all 首页', (tester) async {
    final client = _RealEmptyAllClient();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              DramaSiteGrid(
                siteId: 'jar:fake2',
                categoryId: 'parent',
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
    expect(client.seen, containsAllInOrder(['parent', 'all']));
    expect(find.text('首页作品'), findsWidgets);
  });
}

// 2026-12-23 点播截图：黄色仓库 jar 站首分类是父分类，
// catalog 回空、胶卷带 all 有货，网格整页暂无内容。
class _ParentEmptyClient extends DramaSiteContentClient {
  final seen = <String>[];
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    seen.add(categoryId);
    if (categoryId == 'child') {
      return const DramaSiteCatalogPage(
        items: [DramaSiteItem(id: 'v2', title: '子分类作品', cover: '')],
        hasMore: false,
      );
    }
    return const DramaSiteCatalogPage(items: [], hasMore: false);
  }

  @override
  Future<List<DramaSiteCategory>> categories() async => [
    const DramaSiteCategory('parent', '日韩AV'),
    const DramaSiteCategory('child', '日本有码', parentId: 'parent'),
  ];

  @override
  Future<DramaSiteDetail> detail(String seriesId) async => DramaSiteDetail(
    id: seriesId,
    title: seriesId,
    cover: '',
    episodes: const [],
  );

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: '');
}

class _RealEmptyAllClient extends _ParentEmptyClient {
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    seen.add(categoryId);
    if (categoryId == 'all') {
      return const DramaSiteCatalogPage(
        items: [DramaSiteItem(id: 'v3', title: '首页作品', cover: '')],
        hasMore: false,
      );
    }
    return const DramaSiteCatalogPage(items: [], hasMore: false);
  }

  @override
  Future<List<DramaSiteCategory>> categories() async => [
    const DramaSiteCategory('parent', '日韩AV'),
  ];
}

class _HangClient extends _ParentEmptyClient {
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) {
    seen.add(categoryId);
    return Completer<DramaSiteCatalogPage>().future;
  }
}
