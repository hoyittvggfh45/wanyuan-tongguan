import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/bottom_nav_manage_page.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<BottomNavPrefs> seededPrefs(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues(values);
    final prefs = BottomNavPrefs();
    await prefs.load();
    return prefs;
  }

  Widget harness(BottomNavPrefs prefs) {
    return MaterialApp(
      home: BottomNavManagePage(prefs: prefs),
    );
  }

  testWidgets('两区列表正确，演员库行无未解锁标注', (tester) async {
    // 6 页签时已隐藏区落在默认 800x600 视口外，放大视口（同下一测试的口径）。
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final prefs = await seededPrefs(<String, Object>{
      kBottomNavHiddenKey: ['live'],
    });
    await tester.pumpWidget(harness(prefs));
    await tester.pump();

    expect(find.text('当前显示'), findsOneWidget);
    expect(find.text('已隐藏'), findsOneWidget);
    expect(find.text('未解锁 · 到元婴期开放'), findsNothing);
    // 直播只在已隐藏区出现一次，其余页签在当前显示区。
    expect(find.text('直播'), findsOneWidget);
    expect(find.text('演员库'), findsOneWidget);
    expect(find.text('恢复'), findsOneWidget);
    expect(find.text('隐藏'), findsNWidgets(5));
  });

  testWidgets('导航样式可切换：鉴权版默认分组，点弧形当场切', (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final prefs = await seededPrefs(<String, Object>{});
    await tester.pumpWidget(harness(prefs));
    await tester.pump();

    expect(find.text('导航样式'), findsOneWidget);
    expect(find.text('分组导航'), findsOneWidget);
    expect(find.text('弧形导航'), findsOneWidget);
    expect(prefs.style, BottomNavStyle.grouped);

    await tester.tap(find.text('弧形导航'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(prefs.style, BottomNavStyle.arc);
    expect(find.textContaining('当前：弧形导航'), findsOneWidget);

    await tester.tap(find.text('分组导航'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(prefs.style, BottomNavStyle.grouped);
  });

  testWidgets('点恢复后页签回可见区', (tester) async {
    // 放大视口让已隐藏区整行落在屏内（默认 800x600 时恢复钮在视口外 1px）。
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final prefs = await seededPrefs(<String, Object>{
      kBottomNavHiddenKey: ['live'],
    });
    await tester.pumpWidget(harness(prefs));
    await tester.pump();

    await tester.tap(find.text('恢复'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(prefs.visibleIds, contains('live'));
    expect(prefs.state.hidden, isEmpty);
    expect(find.text('恢复'), findsNothing);
    expect(find.text('暂无隐藏的页签'), findsOneWidget);
  });

  testWidgets('只剩 1 个可见时点隐藏弹提示且状态不变', (tester) async {
    final prefs = await seededPrefs(<String, Object>{
      kBottomNavHiddenKey: [
        'drama',
        'actress',
        'live',
        'library',
        'mine',
      ],
    });
    await tester.pumpWidget(harness(prefs));
    await tester.pump();
    expect(prefs.visibleIds, ['home']);

    await tester.tap(find.text('隐藏'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('至少保留一个页签'), findsOneWidget);
    expect(prefs.visibleIds, ['home']);
    expect(prefs.state.hidden, hasLength(5));
  });

  testWidgets('恢复默认布局后回默认顺序且隐藏清空', (tester) async {
    // 「恢复默认布局」按钮落在默认 800x600 视口外，放大视口（同上一测试的口径）。
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final prefs = await seededPrefs(<String, Object>{
      kBottomNavOrderKey: ['mine', 'home', 'drama', 'actress', 'live', 'library'],
      kBottomNavHiddenKey: ['live'],
    });
    await tester.pumpWidget(harness(prefs));
    await tester.pump();
    expect(prefs.visibleIds.first, 'mine');

    await tester.scrollUntilVisible(find.text('恢复默认布局'), 200);
    await tester.tap(find.text('恢复默认布局'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('恢复默认'), findsOneWidget);

    await tester.tap(find.text('恢复默认'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(prefs.state.order, kBottomNavDefaultOrder);
    expect(prefs.state.hidden, isEmpty);
    expect(prefs.visibleIds, kBottomNavDefaultOrder);
  });

  testWidgets('底栏模块按钮开关：关掉落盘隐藏、再开恢复', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final prefs = await seededPrefs(<String, Object>{});
    await tester.pumpWidget(
      MaterialApp(
        home: BottomNavManagePage(
          prefs: prefs,
          installedModules: const [
            (id: 'org.local.ktv', title: '唱KTV'),
            (id: 'epg', title: 'EPG'),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('底栏模块按钮'), findsOneWidget);
    expect(find.text('唱KTV'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));
    // 列表按标题序：EPG 在前、唱KTV 在后，关第二个。
    await tester.tap(find.byType(Switch).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(prefs.isModuleHidden('org.local.ktv'), isTrue);
    expect(find.text('已隐藏，只藏底栏入口'), findsOneWidget);
    await tester.tap(find.byType(Switch).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(prefs.isModuleHidden('org.local.ktv'), isFalse);
  });
}
