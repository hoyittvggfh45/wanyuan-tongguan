// 源检测后台检测（2026-12-19 用户令「检测要支持返回后台检测」）：
// 任务归 SourceDetectRunner 单例持有，页面返回不中断、回页接进度
// 与结果；页面不在时最小化悬浮条显进度、跑完变完成摘要。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/source_detect_page.dart';
import 'package:fqapp/services/site_detect_batch.dart';
import 'package:fqapp/services/source_detect.dart';
import 'package:fqapp/services/source_detect_runner.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/xp/minimized_windows.dart';

SourceEntry _entry(String id) =>
    SourceEntry(id: id, name: '站$id', kind: SourceKind.pyImport);

DetectOutcome _ok(SourceEntry e) => DetectOutcome(
  siteId: e.id,
  name: e.name,
  kindLabel: e.kind.label,
  state: DetectState.ok,
  passed: 4,
  total: 4,
  detail: '取流成功',
  ms: 10,
  steps: const [],
);

Future<void> _until(bool Function() cond) async {
  for (var i = 0; i < 200 && !cond(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(cond(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SiteDetectResults.instance.running.value = false;
    SiteDetectResults.instance.progress.value = (done: 0, total: 0, name: '');
  });

  test('无页面订阅也后台跑完：结果/摘要/角标进度齐', () async {
    final runner = SourceDetectRunner.testInstance();
    final gate = Completer<void>();
    final started = runner.start(
      entries: [_entry('a'), _entry('b')],
      locals: const [],
      registered: const [],
      params: const SourceDetectParams(concurrency: 1),
      detectEntry: (e, p) async {
        await gate.future;
        return _ok(e);
      },
    );
    expect(started, isTrue);
    expect(runner.running, isTrue);
    expect(SiteDetectResults.instance.running.value, isTrue);
    // 在跑时第二轮拒绝，不叠跑。
    expect(
      runner.start(
        entries: [_entry('c')],
        locals: const [],
        registered: const [],
        detectEntry: (e, p) async => _ok(e),
      ),
      isFalse,
    );
    gate.complete();
    await _until(() => !runner.running);
    expect(runner.done, 2);
    expect(runner.results.keys, containsAll(['a', 'b']));
    expect(runner.lastSummary, contains('可用 2'));
    expect(SiteDetectResults.instance.running.value, isFalse);
    expect(SiteDetectResults.instance.recordOf('a')?.usable, isTrue);
  });

  test('取消后未开检的不再开，已出结果保留', () async {
    final runner = SourceDetectRunner.testInstance();
    final gate = Completer<void>();
    runner.start(
      entries: [_entry('a'), _entry('b'), _entry('c')],
      locals: const [],
      registered: const [],
      params: const SourceDetectParams(concurrency: 1),
      detectEntry: (e, p) async {
        await gate.future;
        return _ok(e);
      },
    );
    runner.cancel();
    gate.complete();
    await _until(() => !runner.running);
    expect(runner.results.length, 1);
    expect(runner.lastSummary, contains('已停止'));
  });

  testWidgets('页面返回后台继续：挂悬浮条进度，跑完变摘要，点条回页看结果', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final runner = SourceDetectRunner.instance;
    final gate = Completer<void>();
    addTearDown(() async {
      runner.cancel();
      if (!gate.isCompleted) gate.complete();
      minimizedWindows.remove('source-detect');
    });
    final entries = [_entry('bg-1'), _entry('bg-2')];
    expect(
      runner.start(
        entries: entries,
        locals: const [],
        registered: entries,
        params: const SourceDetectParams(concurrency: 1),
        detectEntry: (e, p) async {
          await gate.future;
          return _ok(e);
        },
      ),
      isTrue,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: MinimizedWindowsHost(
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SourceDetectPage(initialTargets: entries),
                  ),
                ),
                child: const Text('打开源检测'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开源检测'));
    await tester.pump();
    // 页面初始化走真异步（prefs/登记表），runAsync 放行后回帧。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('正在检测 0/2'), findsWidgets);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      if (find.textContaining('返回可后台继续').evaluate().isNotEmpty) break;
      if (find.byType(ListView).evaluate().isNotEmpty) {
        await tester.drag(find.byType(ListView).first, const Offset(0, -300));
        await tester.pump();
      }
    }
    expect(find.textContaining('返回可后台继续'), findsOneWidget);

    // 返回：任务不中断，悬浮条出现显进度。
    await tester.tap(find.byIcon(Icons.arrow_back));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(SourceDetectPage).evaluate().isEmpty) break;
    }
    expect(find.byType(SourceDetectPage), findsNothing);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(runner.running, isTrue);
    expect(
      find.byKey(const ValueKey('minimized-window-bar-source-detect')),
      findsOneWidget,
    );
    expect(find.textContaining('源检测中 0/2'), findsOneWidget);

    // 后台跑完：条变完成摘要。
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(runner.running, isFalse);
    expect(find.textContaining('检测完成：可用 2'), findsOneWidget);

    // 点条回页：结果还在。
    await tester.tap(
      find.byKey(const ValueKey('minimized-window-bar-source-detect')),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(SourceDetectPage), findsOneWidget);
    expect(find.textContaining('检测完成：可用 2'), findsWidgets);
    expect(
      find.byKey(const ValueKey('minimized-window-bar-source-detect')),
      findsNothing,
    );
    // 清掉落盘/通知防抖定时器。
    await tester.pump(const Duration(seconds: 3));
    runner.clearResults();
  });

  testWidgets('检测失败不标记直接提示删除卸载', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final runner = SourceDetectRunner.instance;
    runner.clearResults();
    final entries = [_entry('dead-1')];
    expect(
      runner.start(
        entries: entries,
        locals: const [],
        registered: entries,
        detectEntry: (e, p) async => DetectOutcome(
          siteId: e.id,
          name: e.name,
          kindLabel: e.kind.label,
          state: DetectState.dead,
          passed: 0,
          total: 4,
          detail: '检测失败：取流空',
          ms: 1,
          steps: const [],
          failReason: '取流空',
        ),
      ),
      isTrue,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: MinimizedWindowsHost(
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        SourceDetectPage(initialTargets: entries),
                  ),
                ),
                child: const Text('打开源检测'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开源检测'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      if (find.text('删除卸载').evaluate().isNotEmpty) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
    }
    expect(find.text('检测失败'), findsWidgets);
    expect(find.text('删除卸载'), findsOneWidget);
    await tester.tap(find.text('保留'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('删除卸载'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    runner.clearResults();
  });
}
