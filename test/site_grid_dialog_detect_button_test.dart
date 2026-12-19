// 站点库弹窗标题栏（2026-12-08 用户令第二版）：
// 用户反馈三件事——①标题写「切换站点」看不懂，②一键检测按钮太大/像刷新，
// ③跑起来只显示「18/396」，认不出这是检测。
//
// 这里把三件事钉住：标题 = 选择站点 + 共 N 站；检测钮是 30×30 小图标
// （18px 诊断图标）；检测中标题位显示「检测中 3/12」而不是光秃秃的数字。
// 2026-12-19 用户令：点检测钮打开与站源管理同款源检测界面，只检本站点列表。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/source_detect_page.dart';
import 'package:fqapp/services/site_detect_batch.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

const _entries = <SiteGridEntry>[
  (
    id: 'b-video-1',
    name: '壹号影视',
    zone: SiteGridZone.builtin,
    group: SiteGridGroup.video,
  ),
  (
    id: 'b-video-2',
    name: '贰号影视',
    zone: SiteGridZone.builtin,
    group: SiteGridGroup.video,
  ),
  (
    id: 'b-drama-1',
    name: '壹号短剧',
    zone: SiteGridZone.builtin,
    group: SiteGridGroup.shortDrama,
  ),
  (
    id: 'i-video-1',
    name: '导入影视',
    zone: SiteGridZone.import,
    group: SiteGridGroup.video,
  ),
  (
    id: 'i-drama-1',
    name: '导入短剧',
    zone: SiteGridZone.import,
    group: SiteGridGroup.shortDrama,
  ),
];

Future<void> _openDialog(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: Brightness.dark),
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (buttonContext) => TextButton(
              // 宿主按钮刻意不叫「切换站点」，免得和标题断言撞词。
              onPressed: () => showSiteGridDialog(
                context: buttonContext,
                sites: _entries,
              ),
              child: const Text('打开站点库'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开站点库'));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('site-grid-dialog')), findsOneWidget);
}

void main() {
  final results = SiteDetectResults.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    results.running.value = false;
    results.progress.value = (done: 0, total: 0, name: '');
  });

  tearDown(() {
    results.running.value = false;
    results.progress.value = (done: 0, total: 0, name: '');
  });

  testWidgets('标题写「选择站点」并带站数，不再写「切换站点」', (tester) async {
    await _openDialog(tester);

    expect(
      find.byKey(const ValueKey('site-grid-title')),
      findsOneWidget,
    );
    expect(find.text('选择站点'), findsOneWidget);
    expect(find.text('切换站点'), findsNothing);
    expect(find.text('共 5 站'), findsOneWidget);
  });

  testWidgets('一键检测是小图标（30×30 / 18px 诊断图标）', (tester) async {
    await _openDialog(tester);

    final finder = find.byKey(const ValueKey('site-grid-detect-all'));
    expect(finder, findsOneWidget);

    final size = tester.getSize(finder);
    expect(size.width, 30);
    expect(size.height, 30);

    final button = tester.widget<IconButton>(finder);
    expect(button.iconSize, 18);
    expect((button.icon as Icon).icon, Icons.troubleshoot);
    expect(button.tooltip, contains('源检测'));
  });

  testWidgets('检测中显示「检测中 3/12」，按钮位换成进度', (tester) async {
    await _openDialog(tester);

    results.progress.value = (done: 3, total: 12, name: '叁号站');
    results.running.value = true;
    await tester.pump();

    expect(find.text('检测中 3/12'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('site-grid-detect-progress')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('site-grid-detect-all')),
      findsNothing,
    );
    // 标题不会被进度挤掉，检测期间照样认得出这是站点库。
    expect(find.text('选择站点'), findsOneWidget);

    results.running.value = false;
    await tester.pump();
    expect(
      find.byKey(const ValueKey('site-grid-detect-all')),
      findsOneWidget,
    );
  });
  testWidgets('站点列表源检测点开同款源检测界面', (tester) async {
    SourceRegistry.instance.debugSetCustomForTest(const [
      SourceEntry(
        id: 'b-video-1',
        name: '壹号影视',
        kind: SourceKind.pyImport,
        extra: {'contentType': 'video'},
      ),
    ]);
    addTearDown(() => SourceRegistry.instance.debugResetForTest());
    await _openDialog(tester);

    await tester.tap(find.byKey(const ValueKey('site-grid-detect-all')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final page = tester.widget<SourceDetectPage>(
      find.byType(SourceDetectPage),
    );
    expect(page.autoStart, isTrue);
    expect(page.initialTargets?.map((e) => e.id), ['b-video-1']);
    expect(find.text('源检测'), findsWidgets);
    expect(find.text('工具'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
  });
}
