import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/film_strip_preview_preferences.dart';
import 'package:fqapp/services/preview_player_budget.dart';
import 'package:fqapp/widgets/cover_preview.dart';
import 'package:fqapp/widgets/film_strip/film_strip_preview.dart'
    show FilmStripSource;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('coverPreviewPickedIds', () {
    test('只挑可见够多且停留够久的，按比例降序限并发', () {
      final picked = coverPreviewPickedIds(
        candidates: {
          'a': (ratio: 1.0, dwell: const Duration(seconds: 2)),
          'b': (ratio: 0.9, dwell: const Duration(seconds: 1)),
          'c': (ratio: 0.8, dwell: const Duration(seconds: 3)),
          'd': (ratio: 0.7, dwell: const Duration(seconds: 1)),
          // 半露头不播。
          'e': (ratio: 0.4, dwell: const Duration(seconds: 5)),
          // 快速滑过不停留不播（防请求风暴）。
          'f': (ratio: 1.0, dwell: const Duration(milliseconds: 100)),
        },
        cap: 3,
      );
      expect(picked, ['a', 'b', 'c']);
    });

    test('cap 为 0 全不播（hero+胶片占满时封面让名额）', () {
      expect(
        coverPreviewPickedIds(
          candidates: {'a': (ratio: 1.0, dwell: const Duration(seconds: 2))},
          cap: 0,
        ),
        isEmpty,
      );
    });

    test('一次播 6 部，往上滑前面滚出停、名额转给下面几部', () {
      Map<String, ({double ratio, Duration dwell})> frame(
        List<String> visible,
      ) => {
        for (var i = 0; i < 9; i++)
          'v$i': (
            ratio: visible.contains('v$i') ? 1.0 : 0.0,
            // 上面的卡停留更久，先占名额。
            dwell: Duration(seconds: 9 - i),
          ),
      };
      final first = coverPreviewPickedIds(
        candidates: frame([
          'v0',
          'v1',
          'v2',
          'v3',
          'v4',
          'v5',
          'v6',
          'v7',
          'v8',
        ]),
        cap: PreviewPlayerBudget.coverMax,
      );
      expect(first, ['v0', 'v1', 'v2', 'v3', 'v4', 'v5']);
      // 上滑三行：v0-v2 滚出视口（比例 0），下面 v6-v8 补上，
      // 仍只播 6 部，滚出的不再被挑中（协调器据此停播释放）。
      final scrolled = coverPreviewPickedIds(
        candidates: frame(['v3', 'v4', 'v5', 'v6', 'v7', 'v8']),
        cap: PreviewPlayerBudget.coverMax,
      );
      expect(scrolled, ['v3', 'v4', 'v5', 'v6', 'v7', 'v8']);
    });

    test('同比例停留久的先', () {
      final picked = coverPreviewPickedIds(
        candidates: {
          'new': (ratio: 1.0, dwell: const Duration(seconds: 1)),
          'old': (ratio: 1.0, dwell: const Duration(seconds: 4)),
        },
        cap: 1,
      );
      expect(picked, ['old']);
    });
  });

  group('PreviewPlayerBudget coverCap', () {
    setUp(() => PreviewPlayerBudget.instance.resetForTest());
    tearDown(() => PreviewPlayerBudget.instance.resetForTest());

    test('胶片带占满上限时封面仍有预留名额（录屏定根回归）', () {
      final budget = PreviewPlayerBudget.instance;
      expect(PreviewPlayerBudget.maxTotal, 8);
      expect(PreviewPlayerBudget.coverMax, 6);
      expect(budget.filmStripCap, 2);
      // hero/胶片不在播时封面也只播 6 部，不占满总封顶。
      expect(budget.coverCap, 6);
      // 胶片带 pinned 常驻占满自己的上限，网格封面仍有 6 个。
      budget.setFilmStripActive(budget.filmStripCap);
      expect(budget.coverCap, PreviewPlayerBudget.coverReserve);
      // hero 在播时胶片上限同步收紧，预留不被挤。
      budget.setHeroActive(true);
      expect(budget.filmStripCap, 1);
      budget.setFilmStripActive(budget.filmStripCap);
      expect(budget.coverCap, PreviewPlayerBudget.coverReserve);
      budget.setFilmStripActive(9);
      expect(budget.coverCap, 0, reason: '超报不为负');
    });

    test('多条胶片带聚合记账、共享上限不各占一份', () {
      final budget = PreviewPlayerBudget.instance;
      final stripA = Object();
      final stripB = Object();
      budget.setFilmStripActiveFor(stripA, 2);
      expect(budget.filmStripActive.value, 2);
      expect(budget.filmStripCapFor(stripB), 0, reason: 'A 占满 B 无名额');
      expect(budget.filmStripCapFor(stripA), 2, reason: '自己不扣自己');
      budget.setFilmStripActiveFor(stripA, 1);
      expect(budget.filmStripCapFor(stripB), 1);
      budget.setFilmStripActiveFor(stripB, 1);
      expect(budget.filmStripActive.value, 2);
      expect(budget.coverCap, PreviewPlayerBudget.coverReserve);
      budget.setFilmStripActiveFor(stripA, 0);
      budget.setFilmStripActiveFor(stripB, 0);
      expect(budget.filmStripActive.value, 0);
    });
  });

  group('PreviewPlayerBudget 闪退防护', () {
    setUp(() => PreviewPlayerBudget.instance.resetForTest());
    tearDown(() => PreviewPlayerBudget.instance.resetForTest());

    test('正式播放器在场预览名额全收回，注销后恢复', () {
      final budget = PreviewPlayerBudget.instance;
      final player = Object();
      expect(budget.coverCap, 6);
      expect(budget.filmStripCap, 2);
      budget.formalStarted(player);
      budget.formalStarted(player);
      expect(budget.formalActive.value, 1, reason: '按实例记账不重复');
      expect(budget.coverCap, 0);
      expect(budget.filmStripCap, 0);
      expect(budget.filmStripCapFor(Object()), 0);
      budget.formalStopped(player);
      expect(budget.coverCap, 6);
      expect(budget.filmStripCap, 2);
    });

    test('内存预警后本会话降档封面3总4', () {
      final budget = PreviewPlayerBudget.instance;
      budget.noteMemoryPressure();
      expect(budget.pressureReduced.value, isTrue);
      expect(budget.effectiveMaxTotal, PreviewPlayerBudget.reducedMaxTotal);
      expect(budget.coverCap, PreviewPlayerBudget.reducedCoverMax);
      expect(budget.filmStripCap, 1);
      budget.setHeroActive(true);
      expect(budget.coverCap, PreviewPlayerBudget.reducedCoverMax);
      expect(budget.filmStripCap, 0);
    });

    test('预览建播错峰发放间隔', () async {
      final budget = PreviewPlayerBudget.instance;
      final sw = Stopwatch()..start();
      await Future.wait([
        budget.waitPreviewStartSlot(),
        budget.waitPreviewStartSlot(),
        budget.waitPreviewStartSlot(),
      ]);
      expect(
        sw.elapsed,
        greaterThanOrEqualTo(PreviewPlayerBudget.previewStartStagger * 2),
      );
    });
  });

  group('CoverPreviewLayer 触发路径', () {
    setUp(() {
      PreviewPlayerBudget.instance.resetForTest();
      FilmStripPreviewPreferences.instance.resetForTest();
      SharedPreferences.setMockInitialValues({});
    });
    tearDown(() {
      PreviewPlayerBudget.instance.resetForTest();
      FilmStripPreviewPreferences.instance.resetForTest();
    });

    Future<void> pumpCards(
      WidgetTester tester,
      List<({String id, CoverPreviewResolver resolve})> cards,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                for (final card in cards)
                  SizedBox(
                    width: 100,
                    height: 140,
                    child: CoverPreviewLayer(
                      previewId: card.id,
                      resolve: card.resolve,
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
      // dwell 按真实时钟计（DateTime.now），假时钟 pump 不够：
      // 先 pump 一帧登记可见，再真实等过停留门槛后 pump 轮询。
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 750)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }

    testWidgets('胶片占满时网格封面仍触发取流，失败卡不占位轮到下一张', (tester) async {
      final budget = PreviewPlayerBudget.instance;
      budget.setFilmStripActive(budget.filmStripCap);
      final calls = <String>[];
      CoverPreviewResolver resolver(String id) => () async {
        calls.add(id);
        return null;
      };
      await pumpCards(tester, [
        (id: 'a', resolve: resolver('a')),
        (id: 'b', resolve: resolver('b')),
        (id: 'c', resolve: resolver('c')),
      ]);
      // a/b/c 都在 6 名额内触发；失败进冷却不占位堵死后续卡
      // （旧实现失败卡占位时后面的卡永不触发）。
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(calls, containsAll(['a', 'b', 'c']));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('列表一次播 6 部，上滑后前面停、下面几部接上', (tester) async {
      final calls = <String>[];
      final pending = <Completer<FilmStripSource?>>[];
      CoverPreviewResolver resolver(String id) => () {
        calls.add(id);
        final c = Completer<FilmStripSource?>();
        pending.add(c);
        return c.future;
      };
      final controller = ScrollController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView.builder(
              controller: controller,
              itemExtent: 100,
              itemCount: 9,
              itemBuilder: (_, i) =>
                  CoverPreviewLayer(previewId: 'v$i', resolve: resolver('v$i')),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 750)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      // 视口 600 高正好 6 张全可见：只起播这 6 部。
      expect(calls.toSet(), {'v0', 'v1', 'v2', 'v3', 'v4', 'v5'});
      // 上滑三行，v0-v2 滚出、v6-v8 进入。
      controller.jumpTo(300);
      await tester.pump();
      // 先 pump 一轮轮询让新进卡登记可见时刻，再真实等停留门槛。
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 750)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(calls.toSet(), {
        'v0',
        'v1',
        'v2',
        'v3',
        'v4',
        'v5',
        'v6',
        'v7',
        'v8',
      });
      expect(calls.where((id) => id == 'v6').length, 1);
      // 收尾：放行挂起取流并卸载，免 pending timer。
      for (final c in pending) {
        if (!c.isCompleted) c.complete(null);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 13));
    });

    testWidgets('列表还在动时不新起播，停稳后才触发取流（滑动卡顿门）', (tester) async {
      final calls = <String>[];
      CoverPreviewResolver resolver(String id) => () async {
        calls.add(id);
        return null;
      };
      final controller = ScrollController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView.builder(
              controller: controller,
              itemExtent: 100,
              itemCount: 9,
              itemBuilder: (_, i) =>
                  CoverPreviewLayer(previewId: 'm$i', resolve: resolver('m$i')),
            ),
          ),
        ),
      );
      await tester.pump();
      // 停留门槛已过，但列表随即动起来：这一轮同步不许起播。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 750)),
      );
      controller.jumpTo(50);
      await tester.pump();
      expect(calls, isEmpty, reason: '滚动中起播取流+建解码器抢滑动帧');
      // 停稳一轮轮询后正常触发。
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(calls, isNotEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('同 previewId 两张卡都触发（双挂载不互相覆盖）', (tester) async {
      final calls = <int>[];
      CoverPreviewResolver resolver(int n) => () async {
        calls.add(n);
        return null;
      };
      await pumpCards(tester, [
        (id: 'site:x:1', resolve: resolver(1)),
        (id: 'site:x:1', resolve: resolver(2)),
      ]);
      expect(calls, containsAll([1, 2]));
      await tester.pumpWidget(const SizedBox());
    });
  });
}
