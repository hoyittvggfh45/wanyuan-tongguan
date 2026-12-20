// whos 一键爬取 XP 窗口单测：只有一个窗口、上下两区（上
// 设置、下日志框）；模式切换带出对应设置项；最小化缩成悬浮
// 小条、点开还原；爬取进行中设置区置灰锁住、停下后解锁；
// 任务本体在服务里，与窗口显隐脱钩（关窗后服务仍在跑）。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/actress/whos_crawl_service.dart';
import 'package:fqapp/actress/whos_crawl_settings.dart';
import 'package:fqapp/actress/whos_fetch.dart';
import 'package:fqapp/actress/whos_library_builder.dart';
import 'package:fqapp/widgets/xp/xp_whos_crawl_window.dart';

/// 取页永远挂起的假取页器（验「进行中锁设置区」）：测试收尾
/// 时放行成失败，让服务自己收工。
class HangingFetcher implements WhosSourceFetcher {
  final List<Completer<String?>> pending = [];

  /// 收到过的取页 URL（验引擎目标站参数接没接上）。
  final List<String> urls = [];

  @override
  Future<String?> fetch(String targetUrl, {required int minLength}) {
    urls.add(targetUrl);
    final c = Completer<String?>();
    pending.add(c);
    return c.future;
  }

  void releaseAll() {
    for (final c in pending) {
      if (!c.isCompleted) c.complete(null);
    }
    pending.clear();
  }
}

class _NeverExecutor implements WhosDbExecutor {
  @override
  Future<void> execute(String sql) async {}
  @override
  Future<void> executeBatch(List<String> statements) async {}
  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? arguments,
  ]) async => const [];
  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory supportDir;
  late Directory saveDir;
  late HangingFetcher fetcher;
  late WhosCrawlService service;
  final controller = WhosCrawlWindowController.instance;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('whos_window_test');
    supportDir = Directory(path.join(root.path, 'support'));
    saveDir = Directory(path.join(root.path, 'save'));
    SharedPreferences.setMockInitialValues({
      WhosSavePath.prefsKey: saveDir.path,
    });
    fetcher = HangingFetcher();
    service = whosCrawlServiceForTest(
      fetcher: fetcher,
      executorFactory: (_) async => _NeverExecutor(),
      exportStoreFactory: (_) async => throw UnimplementedError(),
      supportDirProvider: () async => supportDir,
    );
    controller.hide();
  });

  tearDown(() async {
    controller.hide();
    fetcher.releaseAll();
    if (await root.exists()) await root.delete(recursive: true);
  });


  /// fake-async 区里冲刷真实 IO 链（工作区打开/设置读取是多步
  /// 真实文件 IO，一轮 pump 不够）：runAsync+pump 交替直到
  /// 条件成立或超时。
  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int rounds = 60,
  }) async {
    for (var i = 0; i < rounds; i++) {
      if (condition()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    if (!condition()) {
      throw TestFailure('pumpUntil 超时：条件一直不成立');
    }
  }

  Future<void> pumpWindow(
    WidgetTester tester, {
    Future<List<WhosCrawlTargetSite>> Function()? targetSitesLoader,
  }) async {
    // 测试面按手机竖屏给（设置区内容长，矮面下要滚动才看全）。
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              WhosCrawlWindowHost(
                service: service,
                targetSitesLoader: targetSitesLoader,
              ),
            ],
          ),
        ),
      ),
    );
    controller.show();
    await tester.pump();
    // 等窗口把上次设置读进来（模式钮出现 = 加载完成）。
    await pumpUntil(tester, () => find.text('整站全量').evaluate().isNotEmpty);
  }

  testWidgets('单窗口上下两区：设置在上、日志框在下，模式切换带出对应项', (
    tester,
  ) async {
    await pumpWindow(tester);

    expect(find.text('一键爬取（whos / 8k影库）'), findsOneWidget);
    expect(find.text('整站全量'), findsOneWidget);
    expect(find.text('按分类'), findsOneWidget);
    expect(find.text('按女优'), findsOneWidget);
    expect(find.text('保存路径'), findsOneWidget);
    expect(find.byKey(const ValueKey('whos-log-list')), findsNothing);
    expect(find.textContaining('日志会打在这里'), findsOneWidget);

    // 按分类：勾选项出现。
    await tester.tap(find.byKey(const ValueKey('whos-mode-category')));
    await tester.pump();
    expect(find.byKey(const ValueKey('whos-cat-videos')), findsOneWidget);
    expect(find.text('个人精选'), findsOneWidget);
    expect(find.text('帧榜'), findsOneWidget);

    // 按女优：名字输入出现。
    await tester.tap(find.byKey(const ValueKey('whos-mode-actress')));
    await tester.pump();
    expect(find.byKey(const ValueKey('whos-actress-name')), findsOneWidget);
  });

  testWidgets('小窗面下开始按钮常驻可见可点（固定顶栏，不靠滚动）', (
    tester,
  ) async {
    // 不放大测试面：默认 800x600 就是真机小窗的情形——按钮
    // 行在标题栏正下方的固定顶栏里，不许再被滚动区挤出可视区。
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(children: [WhosCrawlWindowHost(service: service)]),
        ),
      ),
    );
    controller.show();
    await tester.pump();
    await pumpUntil(tester, () => find.text('整站全量').evaluate().isNotEmpty);

    final startFinder = find.byKey(const ValueKey('whos-start'));
    expect(startFinder, findsOneWidget);
    final rect = tester.getRect(startFinder);
    expect(rect.bottom, lessThanOrEqualTo(600));
    expect(rect.top, greaterThanOrEqualTo(0));

    // 不滚动、不用 ensureVisible，直接点中 → 引擎真启动。
    await tester.tap(startFinder);
    await pumpUntil(tester, () => service.state.value.running);
    expect(service.state.value.running, isTrue);
    expect(fetcher.urls, isNotEmpty);

    // 收尾：取消＋放行挂起取页，服务收工。
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    fetcher.releaseAll();
    await pumpUntil(tester, () => !service.state.value.running);
  });

  testWidgets('站点筛选框：条目数与站点清单一致、切换目标站后引擎按该站根取页', (
    tester,
  ) async {
    await pumpWindow(
      tester,
      targetSitesLoader: () async => const [
        WhosCrawlTargetSite.whosDefault,
        WhosCrawlTargetSite(
          id: 'site-a',
          name: '站甲镜像',
          baseUrl: 'http://mirror-a.example',
        ),
        WhosCrawlTargetSite(
          id: 'site-b',
          name: '站乙镜像',
          baseUrl: 'http://mirror-b.example/sub',
        ),
      ],
    );

    final dropdown = find.byKey(const ValueKey('whos-target-site'));
    expect(dropdown, findsOneWidget);
    // 目标站点一排在爬取模式前面。
    expect(
      tester.getTopLeft(dropdown).dy,
      lessThan(tester.getTopLeft(find.text('爬取模式')).dy),
    );

    // 打开下拉：条目集合与注入清单一致（3 条；下拉按钮
    // 内部也持有条目副本，按 value 去重后断言集合）。
    await tester.tap(dropdown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final itemValues = tester
        .widgetList<DropdownMenuItem<String>>(
          find.byType(DropdownMenuItem<String>),
        )
        .map((item) => item.value)
        .toSet();
    expect(itemValues, {'whos', 'site-a', 'site-b'});
    expect(find.text('站甲镜像'), findsWidgets);
    expect(find.text('站乙镜像'), findsWidgets);

    // 选站乙 → 开始 → 引擎收到的取页 URL 以站乙的根开头。
    await tester.tap(find.text('站乙镜像').last);
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('whos-start')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-start')));
    await pumpUntil(tester, () => fetcher.urls.isNotEmpty);
    expect(fetcher.urls.first, startsWith('http://mirror-b.example/sub/'));

    // 设置里落字成站乙（下次打开窗还记得选了哪个站）。
    final saved = await WhosCrawlSettings.load();
    expect(saved.targetSiteId, 'site-b');
    expect(saved.normalizedTargetBaseUrl, 'http://mirror-b.example/sub');

    // 收尾。
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    fetcher.releaseAll();
    await pumpUntil(tester, () => !service.state.value.running);
  });

  testWidgets('最小化缩成小条、点开还原回窗口', (tester) async {
    await pumpWindow(tester);
    await tester.tap(find.byKey(const ValueKey('whos-minimize')));
    await tester.pump();
    expect(find.text('一键爬取（whos / 8k影库）'), findsNothing);
    expect(find.byKey(const ValueKey('whos-mini-bar')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('whos-mini-bar')));
    await tester.pump();
    expect(find.text('一键爬取（whos / 8k影库）'), findsOneWidget);
  });

  testWidgets('进行中可暂停/继续：按钮切换、状态行显示已暂停', (tester) async {
    await pumpWindow(tester);

    await tester.ensureVisible(find.byKey(const ValueKey('whos-start')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-start')));
    await pumpUntil(tester, () => service.state.value.running);
    await tester.pump();

    // 进行中：暂停钮在位。
    expect(find.byKey(const ValueKey('whos-pause')), findsOneWidget);
    expect(find.text('暂停'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('whos-pause')));
    await tester.pump();
    expect(service.state.value.paused, isTrue);
    expect(find.text('继续'), findsOneWidget);
    expect(find.textContaining('已暂停 ·'), findsOneWidget);
    // 暂停不是收工：取消钮仍在、开始钮不在。
    expect(find.byKey(const ValueKey('whos-cancel')), findsOneWidget);
    expect(find.byKey(const ValueKey('whos-start')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('whos-pause')));
    await tester.pump();
    expect(service.state.value.paused, isFalse);
    expect(find.text('暂停'), findsOneWidget);

    // 收尾：取消 + 放行挂起取页，服务落取消终局。
    await tester.tap(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    fetcher.releaseAll();
    await pumpUntil(tester, () => !service.state.value.running);
    expect(service.state.value.runState, WhosCrawlRunState.cancelled);
  });

  testWidgets('并发线程设置：填 7 开爬，存档记 7', (tester) async {
    await pumpWindow(tester);

    final field = find.byKey(const ValueKey('whos-threads'));
    expect(field, findsOneWidget);
    await tester.ensureVisible(field);
    await tester.pump();
    await tester.enterText(field, '7');
    await tester.pump();

    await tester.ensureVisible(find.byKey(const ValueKey('whos-start')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-start')));
    await pumpUntil(tester, () => service.state.value.running);

    final saved = await WhosCrawlSettings.load();
    expect(saved.threadCount, 7);

    await tester.tap(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    fetcher.releaseAll();
    await pumpUntil(tester, () => !service.state.value.running);
  });

  testWidgets('爬取进行中设置区锁住；关窗任务照跑；取消后解锁', (tester) async {
    await pumpWindow(tester);

    // 开爬（取页挂起 = 正在爬）。
    await tester.ensureVisible(find.byKey(const ValueKey('whos-start')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-start')));
    await pumpUntil(tester, () => service.state.value.running);
    expect(service.state.value.running, isTrue);

    // 设置区收起成摘要（2026-12-05 改版：爬取中整块表单
    // 不在树里，比置灰锁更彻底；摘要报这轮的爬法）。
    await tester.pump();
    expect(find.text('整站全量'), findsNothing);
    expect(find.textContaining('正在爬取：'), findsOneWidget);

    // 关窗：窗口没了，服务还在跑（任务与窗口脱钩）。
    controller.hide();
    await tester.pump();
    expect(find.text('一键爬取（whos / 8k影库）'), findsNothing);
    expect(service.state.value.running, isTrue);

    // 重新打开 → 取消 → 放行挂起的取页 → 服务收工、解锁。
    controller.show();
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    fetcher.releaseAll();
    await pumpUntil(tester, () => !service.state.value.running);
    expect(service.state.value.running, isFalse);
    expect(service.state.value.runState, WhosCrawlRunState.cancelled);
    await tester.pump();
    // 表单原样回来（模式钮复现）、开始钮在位。
    expect(find.text('整站全量'), findsOneWidget);
    expect(find.byKey(const ValueKey('whos-start')), findsOneWidget);
  });

  testWidgets('小窗面爬取中：进度与日志不用滚动就可见、按钮行无重复窗钮', (
    tester,
  ) async {
    // 默认 800x600 小窗面（真机情形），不用 pumpWindow 的大面。
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(children: [WhosCrawlWindowHost(service: service)]),
        ),
      ),
    );
    controller.show();
    await tester.pump();
    await pumpUntil(tester, () => find.text('整站全量').evaluate().isNotEmpty);

    // 按钮行里没有文字版「最小化/关闭」（与标题栏 — / ✕ 重复，
    // 用户 2026-12-05 点名删）；标题栏那套还在。
    expect(find.text('最小化'), findsNothing);
    expect(find.text('关闭'), findsNothing);
    expect(find.byKey(const ValueKey('whos-minimize')), findsOneWidget);
    expect(find.byKey(const ValueKey('whos-close')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('whos-start')));
    await pumpUntil(tester, () => service.state.value.running);
    await tester.pump();

    // 进度行（固定区）与日志框都在可视区内（矩形与窗面相交）。
    final surface = tester.view.physicalSize / tester.view.devicePixelRatio;
    final progressRect = tester.getRect(find.textContaining('已爬'));
    expect(progressRect.top, lessThan(surface.height));
    expect(progressRect.bottom, lessThanOrEqualTo(surface.height));
    final logRect = tester.getRect(find.byKey(const ValueKey('whos-log-box')));
    expect(logRect.top, lessThan(surface.height));

    // 收尾：取消 + 放行挂起取页。
    await tester.tap(find.byKey(const ValueKey('whos-cancel')));
    await tester.pump();
    fetcher.releaseAll();
    await pumpUntil(tester, () => !service.state.value.running);
  });
}
