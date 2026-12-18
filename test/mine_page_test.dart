import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/hongguo_login_page.dart';
import 'package:fqapp/pages/mine_page.dart';
import 'package:fqapp/pages/settings_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/widgets/home/home_shelf.dart';
import 'package:fqapp/widgets/home/home_sheet.dart';
import 'package:fqapp/widgets/mine/mine_entries.dart';
import 'package:fqapp/widgets/mine/plugin_market_xp.dart';
import 'package:fqapp/widgets/mine/mine_summary.dart';

/// 我的页现在有两个可滚动区（外层纵向列表 + 插件市场横向分类条），
/// scrollUntilVisible 不指定 scrollable 会报「Too many elements」；
/// 统一指定外层那一个（深度优先遍历里排第一的就是外层列表）。
Future<void> _scrollPageTo(
  WidgetTester tester,
  Finder finder, [
  double delta = 200,
]) => tester.scrollUntilVisible(
  finder,
  delta,
  scrollable: find.byType(Scrollable).first,
);

void main() {
  late Directory directory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('fqapp-mine-page-');
    Hive.init(directory.path);
    await LibraryStore.instance.init();
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  Future<void> readFor(
    WidgetTester tester,
    String id,
    String kind, {
    double seconds = 60,
  }) => tester.runAsync(
    () => LibraryStore.instance.accumulateReadTime(id, kind, seconds),
  );

  for (final scale in [1.0, 1.8]) {
    testWidgets('我的 fits a narrow phone at text scale $scale', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const MinePage(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      // 插件区段在两地标上方，先等它加载落定（高度不再变），
      // 再按页内顺序逐段滚到断言（大字号下地标不在首屏内）。
      await _settlePluginSection(tester);
      await _scrollPageTo(tester, find.text('阅读热力图'), 200);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('阅读热力图'), findsOneWidget);
      for (final weekday in {0: '周一', 2: '周三', 4: '周五'}.entries) {
        final label = find.text(weekday.value);
        final cell = find.byKey(
          ValueKey('reading-heatmap-cell-${weekday.key}'),
        );
        expect(label, findsOneWidget);
        expect(cell, findsOneWidget);
        expect(
          tester.getCenter(label).dy,
          closeTo(tester.getCenter(cell).dy, 0.01),
          reason: '${weekday.value} must align with its calendar row',
        );
      }
      await _scrollPageTo(tester, find.text('今日阅读'), 200);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('今日阅读'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('plugin section takes the summary slot; summary above entries', (
    tester,
  ) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(const MaterialApp(home: MinePage()));
    await tester.pump(const Duration(milliseconds: 100));
    // 直接查列表子组件顺序（不依赖滚动位置）：插件管理区段占了
    // 今日阅读原来的位置（档案卡正下方），今日阅读没删、挪到
    // 入口列表正上方（用户 2026-11-27 20:16 令）。
    final list = tester.widget<ListView>(find.byType(ListView).first);
    final children =
        (list.childrenDelegate as SliverChildListDelegate).children;
    final pluginAt = children.indexWhere((w) => w is PluginMarketSection);
    // 机器人面板行在红果账号下面、插件市场上面（2026-12-18 用户
    // 截图澄清位置）。
    final hongguoAt = children.indexWhere((w) => w is HongguoAccountTile);
    final panelAt = children.indexWhere((w) => w is BotPanelRow);
    expect(hongguoAt, isNonNegative);
    expect(panelAt, greaterThan(hongguoAt), reason: '面板行在红果账号下面');
    expect(pluginAt, greaterThan(panelAt), reason: '面板行在插件市场上面');
    expect(find.byKey(const Key('mine-bot-panel-row')), findsOneWidget);
    expect(find.text('机器人面板'), findsOneWidget);
    final summaryAt = children.indexWhere((w) => w is MineSummary);
    final entriesAt = children.indexWhere((w) => w is MineEntries);
    expect(pluginAt, isNonNegative);
    expect(summaryAt, greaterThan(pluginAt), reason: '今日阅读已让位');
    expect(entriesAt, summaryAt + 1, reason: '今日阅读在入口列表正上方');
    expect(
      find.byKey(const ValueKey('mine-plugin-section')),
      findsOneWidget,
    );
  });

  testWidgets('the profile card and colored shortcut tiles are gone', (
    tester,
  ) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(const MaterialApp(home: MinePage()));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('书友'), findsNothing);
    expect(find.text('沉浸阅读，记录每一个好故事'), findsNothing);
    expect(find.text('每日记录'), findsNothing);
    expect(find.text('最近封面'), findsNothing);
    await _scrollPageTo(tester, find.text('备份与导入'), 200);
    for (final label in ['离线缓存', '备份与导入']) {
      expect(find.text(label), findsOneWidget);
    }
  });

  testWidgets('the title-bar gear opens app settings', (tester) async {
    final observer = _RouteObserver();
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(navigatorObservers: [observer], home: const MinePage()),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byTooltip('应用设置'));
    final context = tester.element(find.byType(MinePage));
    final route = observer.lastRoute! as MaterialPageRoute;
    expect(route.builder(context), isA<SettingsPage>());
  });

  testWidgets('offline cache offers the novel and drama caches', (
    tester,
  ) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(const MaterialApp(home: MinePage()));
    await tester.pump(const Duration(milliseconds: 100));
    await _settlePluginSection(tester);
    await _scrollPageTo(tester, find.text('离线缓存'), 200);
    await _dragIntoView(tester, find.text('离线缓存'));
    await tester.tap(find.text('离线缓存'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('小说离线缓存'), findsOneWidget);
    expect(find.text('短剧离线缓存'), findsOneWidget);
  });

  testWidgets('mine list leaves room for the floating navigation bar', (
    tester,
  ) async {
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(const MaterialApp(home: MinePage()));
    await tester.pump(const Duration(milliseconds: 100));
    final context = tester.element(find.byType(MinePage));
    final list = tester.widget<ListView>(find.byType(ListView).first);
    expect(
      list.padding,
      EdgeInsets.only(bottom: homeBottomClearance(context)),
      reason: '底部留白跟随悬浮导航栏高度与系统手势条，而不是写死 88',
    );
  });

  testWidgets('tapping a heatmap day shows its minutes', (tester) async {
    await readFor(tester, 'today-book', 'book');
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(const MaterialApp(home: MinePage()));
    await tester.pump(const Duration(milliseconds: 100));
    final readout = find.byKey(const ValueKey('reading-heatmap-day'));
    expect(tester.widget<Text>(readout).data, '今天 · 1分钟');
    // Column 0 is fifteen weeks back, so its Monday is never today.
    final cell = find.byKey(const ValueKey('reading-heatmap-cell-0'));
    await _scrollPageTo(tester, cell, 200);
    await _dragIntoView(tester, cell);
    await tester.tap(cell);
    await tester.pump();
    expect(tester.widget<Text>(readout).data, endsWith(' · 未阅读'));
    expect(find.text('今天 · 1分钟'), findsNothing);
  });

  testWidgets('e-ink empty days stay lighter than days with reading', (
    tester,
  ) async {
    final original = einkModeNotifier.value;
    einkModeNotifier.value = true;
    addTearDown(() => einkModeNotifier.value = original);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(const MaterialApp(home: MinePage()));
    await tester.pump(const Duration(milliseconds: 100));
    final empty = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byKey(const ValueKey('reading-heatmap-cell-0')),
        matching: find.byType(DecoratedBox),
      ),
    );
    final decoration = empty.decoration as BoxDecoration;
    expect(decoration.color, Colors.transparent);
    expect(decoration.border, isNotNull, reason: 'empty days are outlined');
  });

  for (final media in const {'audio': '听书', 'manga': '漫画'}.entries) {
    testWidgets('retained ${media.key} time reopens the original content ID', (
      tester,
    ) async {
      await readFor(tester, '${media.key}:shared', media.key);
      final page = await _openRankedTitle(tester, '${media.value} shared');
      expect(page.item.id, 'shared');
      expect(page.item.kind, media.key);
    });
  }

  testWidgets('read-time-only entries reopen with the recorded kind', (
    tester,
  ) async {
    await readFor(tester, 'orphan-video', 'video');
    final page = await _openRankedTitle(tester, 'orphan-video');
    expect(page.item.id, 'orphan-video');
    expect(page.item.kind, 'video');
  });

  testWidgets('全部 lists every ranked book and opens the tapped one', (
    tester,
  ) async {
    // Distinct durations keep the order deterministic: book6 ranks last.
    for (var i = 0; i < 7; i++) {
      await readFor(tester, 'audio:book$i', 'audio', seconds: (7 - i) * 60.0);
    }
    final observer = _RouteObserver();
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(navigatorObservers: [observer], home: const MinePage()),
    );
    await tester.pump(const Duration(milliseconds: 100));
    final showAll = find.text('全部');
    await _scrollPageTo(tester, showAll, 200);
    await _dragIntoView(tester, showAll);
    expect(find.text('听书 book6'), findsNothing, reason: 'preview stops at 5');
    await tester.tap(showAll);
    // 底部表入场动画约 300ms：一次 pump 100ms 不够，表还在往上滑，
    // 后面滚到「听书 book6」再点会打偏；等 500ms 让表完全停稳。
    // （页里有常驻循环动画，不能用 pumpAndSettle。）
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('全部 7 本'), findsOneWidget);
    expect(find.byType(HomeSheetFrame), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);
    final sheet = find.byType(BottomSheet);
    final last = find.descendant(of: sheet, matching: find.text('听书 book6'));
    await tester.scrollUntilVisible(
      last,
      200,
      scrollable: find
          .descendant(of: sheet, matching: find.byType(Scrollable))
          .first,
    );
    // 同站源管理那案：scrollUntilVisible 结尾的 ensureVisible 是 100ms
    // 动画，返回时还没跑完，目标行还在屏外；等 200ms 让它滚进视口再点。
    await tester.pump(const Duration(milliseconds: 200));
    final context = tester.element(find.byType(MinePage));
    await tester.tap(last);
    await tester.pump();
    final page =
        (observer.lastRoute! as MaterialPageRoute).builder(context)
            as DetailPage;
    expect(page.item.id, 'book6');
    expect(page.item.kind, 'audio');
  });
}

/// 等内嵌插件区段的两路加载落定（「正在加载…」占位消失）。
///
/// 区段在入口列表上方，落定前高度会变、把下方行顶出屏幕；
/// 后续滚动/点按必须等它稳定（真机同理，只是人眼跟得上）。
/// 加载链要真事件循环推进，假时钟区里靠 runAsync 轮询。
Future<void> _settlePluginSection(WidgetTester tester) async {
  for (var i = 0; i < 80; i++) {
    final loading =
        find.text('正在加载插件市场…').evaluate().isNotEmpty ||
        find.text('正在加载已装插件…').evaluate().isNotEmpty;
    if (!loading) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Drags until [finder] is fully inside the MinePage ListView viewport.
///
/// scrollUntilVisible stops as soon as the target is built, but the list
/// underestimates its max scroll extent while trailing items are still
/// unbuilt, so the target can end up one row below the fold; a further
/// drag rebuilds the trailing items and reveals it. Direction follows
/// which edge the target is past, so an overshoot is corrected too.
Future<void> _dragIntoView(WidgetTester tester, Finder finder) async {
  final listView = find.byType(ListView).first;
  for (var i = 0; i < 6; i++) {
    if (finder.evaluate().isEmpty) return;
    final box = tester.renderObject<RenderBox>(finder);
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final listTop = tester.getTopLeft(listView).dy;
    final viewport = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .viewportDimension;
    final bottom = listTop + viewport;
    if (rect.top >= listTop && rect.bottom <= bottom) return;
    final dy = rect.bottom > bottom ? -200.0 : 200.0;
    await tester.drag(listView, Offset(0, dy));
    await tester.pump();
  }
}

/// Taps a 读得最多 row and returns the detail page it pushed.
Future<DetailPage> _openRankedTitle(WidgetTester tester, String title) async {
  final observer = _RouteObserver();
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  await tester.pumpWidget(
    MaterialApp(navigatorObservers: [observer], home: const MinePage()),
  );
  await tester.pump(const Duration(milliseconds: 100));
  final row = find.text(title);
  await _scrollPageTo(tester, row, 200);
  await _dragIntoView(tester, row);
  final context = tester.element(find.byType(MinePage));
  await tester.tap(row);
  await tester.pump();
  return (observer.lastRoute! as MaterialPageRoute).builder(context)
      as DetailPage;
}

class _RouteObserver extends NavigatorObserver {
  Route<dynamic>? lastRoute;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      lastRoute = route;
}
