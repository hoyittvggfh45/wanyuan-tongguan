import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/library_page.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/services/shelf_organize_store.dart';
import 'package:fqapp/widgets/shelf/shelf_pagination.dart';

void main() {
  group('ShelfPager', () {
    test('一页内不翻页，放完 grow 返回 false', () {
      final pager = ShelfPager()..syncTotal(40);
      expect(pager.visibleCount, 40);
      expect(pager.hasMore, isFalse);
      expect(pager.grow(), isFalse);
      expect(pager.shouldGrowForIndex(39), isFalse);
      expect(pager.shouldGrowForScroll(0, 0), isFalse);
    });

    test('逐页放行：60→120→全部，尾部阈值与近底阈值触发', () {
      final pager = ShelfPager()..syncTotal(130);
      expect(pager.visibleCount, 60);
      expect(pager.hasMore, isTrue);
      // 窗口尾部 12 条内才预取，前面不触发。
      expect(pager.shouldGrowForIndex(47), isFalse);
      expect(pager.shouldGrowForIndex(48), isTrue);
      // 距底 600px 内触发，更远不触发；不满屏（max=0）也续载。
      expect(pager.shouldGrowForScroll(0, 2000), isFalse);
      expect(pager.shouldGrowForScroll(1400, 2000), isTrue);
      expect(pager.shouldGrowForScroll(0, 0), isTrue);

      expect(pager.grow(), isTrue);
      expect(pager.visibleCount, 120);
      expect(pager.grow(), isTrue);
      expect(pager.visibleCount, 130);
      expect(pager.hasMore, isFalse);
      expect(pager.grow(), isFalse);
    });

    test('数据重载不重置窗口，总量缩减只钳制，切 tab 才回第一页', () {
      final pager = ShelfPager()..syncTotal(500);
      pager.grow();
      pager.grow();
      expect(pager.visibleCount, 180);
      // 后台刷新（进度/更新检测）重载同量：窗口保留。
      pager.syncTotal(500);
      expect(pager.visibleCount, 180);
      // 删到只剩 100：钳到 100；再涨回 500 仍从 180 窗口续。
      pager.syncTotal(100);
      expect(pager.visibleCount, 100);
      expect(pager.hasMore, isFalse);
      pager.syncTotal(500);
      expect(pager.visibleCount, 180);
      pager.reset();
      expect(pager.visibleCount, 60);
    });

    test('空书架：可见 0、无更多、不触发', () {
      final pager = ShelfPager()..syncTotal(0);
      expect(pager.visibleCount, 0);
      expect(pager.hasMore, isFalse);
      expect(pager.grow(), isFalse);
    });
  });

  group('dedupeShelfEntries', () {
    test('同键留首条保序，不同键全留', () {
      final entries = ['a:1', 'b:2', 'a:1', 'c:3', 'b:2'];
      expect(dedupeShelfEntries(entries, (e) => e), ['a:1', 'b:2', 'c:3']);
      expect(dedupeShelfEntries(<String>[], (e) => e), isEmpty);
    });
  });

  group('ShelfOrganizeStore', () {
    test('分组名校验：空/哨兵/重名/超长无效', () {
      expect(isShelfGroupNameValid('玄幻', []), isTrue);
      expect(isShelfGroupNameValid('  ', []), isFalse);
      expect(isShelfGroupNameValid(shelfUnfiledGroup, []), isFalse);
      expect(isShelfGroupNameValid('玄幻', ['玄幻']), isFalse);
      expect(isShelfGroupNameValid('x' * 21, []), isFalse);
    });

    test('整理态落盘读回：排序/筛选/分组/置顶', () async {
      SharedPreferences.setMockInitialValues({});
      final state = ShelfOrganizeState()
        ..sort = ShelfSortMode.title
        ..reading = ShelfReadingFilter.unread
        ..groups = ['玄幻']
        ..groupOf = {'book:a': '玄幻'}
        ..pinned = {'book:b'};
      await ShelfOrganizeStore.save(state);
      final loaded = await ShelfOrganizeStore.load();
      expect(loaded.sort, ShelfSortMode.title);
      expect(loaded.reading, ShelfReadingFilter.unread);
      expect(loaded.groups, ['玄幻']);
      expect(loaded.groupOf, {'book:a': '玄幻'});
      expect(loaded.pinned, {'book:b'});
      expect(loaded.hasActiveFilter, isTrue);
      loaded.clearFilters();
      expect(loaded.hasActiveFilter, isFalse);
    });
  });

  group('书架页增量翻页', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late Directory directory;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('fqapp-shelf-page-');
      Hive.init(directory.path);
      await LibraryStore.instance.init();
      await ShelfStore.instance.init();
    });

    tearDown(() async {
      await Hive.close().timeout(
        const Duration(seconds: 10),
        onTimeout: () => const <void>[],
      );
      try {
        await directory.delete(recursive: true);
      } catch (_) {}
    });

    testWidgets('130 本先露 60，页脚手动加载逐页放行到全部', (tester) async {
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      await tester.runAsync(() async {
        for (var i = 0; i < 130; i++) {
          await ShelfStore.instance.add(
            MediaItem(
              id: 'book-$i',
              title: '第$i本书',
              cover: '',
              author: '测试作者',
              badge: '',
              ep: '10',
              kind: 'book',
            ),
          );
        }
      });
      await tester.pumpWidget(const MaterialApp(home: LibraryPage()));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('shelf-load-more-footer')), findsOneWidget);
      expect(find.text('已显示 60 / 共 130 本'), findsOneWidget);

      await tester.tap(find.byKey(const Key('shelf-load-more-button')));
      await tester.pumpAndSettle();
      expect(find.text('已显示 120 / 共 130 本'), findsOneWidget);

      await tester.tap(find.byKey(const Key('shelf-load-more-button')));
      await tester.pumpAndSettle();
      expect(find.text('已显示全部 130 本'), findsOneWidget);
      expect(find.byKey(const Key('shelf-load-more-button')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('菜单排序按书名、筛选未读筛空可清除、清空须确认', (tester) async {
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      SharedPreferences.setMockInitialValues({});
      await tester.runAsync(() async {
        await ShelfStore.instance.add(
          MediaItem(
            id: 'b',
            title: 'B书',
            cover: '',
            author: '作者乙',
            badge: '',
            ep: '10',
            kind: 'book',
          ),
        );
        await ShelfStore.instance.add(
          MediaItem(
            id: 'a',
            title: 'A书',
            cover: '',
            author: '作者甲',
            badge: '',
            ep: '10',
            kind: 'book',
          ),
        );
      });
      await tester.pumpWidget(const MaterialApp(home: LibraryPage()));
      await tester.pumpAndSettle();

      // 菜单 -> 排序 -> 书名：A书排到B书前面。
      await tester.tap(find.byKey(const Key('library-more-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('library-menu-sortShelf')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('shelf-sort-title')));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('A书')).dx,
        lessThan(tester.getTopLeft(find.text('B书')).dx),
      );

      // 菜单 -> 筛选 -> 已读完：筛空明示并可清除。
      await tester.tap(find.byKey(const Key('library-more-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('library-menu-filterShelf')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('shelf-filter-reading-finished')));
      await tester.pumpAndSettle();
      expect(find.text('当前筛选下暂无内容'), findsOneWidget);
      await tester.tap(find.byKey(const Key('shelf-clear-filters-empty')));
      await tester.pumpAndSettle();
      expect(find.text('A书'), findsWidgets);

      // 清空须确认：取消不删，确认才删。
      await tester.tap(find.byKey(const Key('library-more-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('library-menu-clearSection')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('library-menu-clearSection')));
      await tester.pumpAndSettle();
      expect(find.textContaining('将移出当前列表的 2 本'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(ShelfStore.instance.records(), hasLength(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('一页内无页脚，空态照常', (tester) async {
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      await tester.pumpWidget(const MaterialApp(home: LibraryPage()));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('shelf-load-more-footer')), findsNothing);
      expect(find.text('书架暂无书籍'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
