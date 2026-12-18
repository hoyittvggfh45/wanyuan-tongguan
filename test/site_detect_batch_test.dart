import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/site_detect_batch.dart';
import 'package:fqapp/services/source_detect.dart';
import 'package:shared_preferences/shared_preferences.dart';

DetectOutcome _outcome(String id, DetectState state, {String name = ''}) =>
    DetectOutcome(
      siteId: id,
      name: name.isEmpty ? id : name,
      kindLabel: 'Python 导入',
      state: state,
      passed: state == DetectState.ok ? 3 : (state == DetectState.part ? 2 : 0),
      total: 3,
      detail: state.label,
      ms: 1,
      steps: const [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('一键检测结果：失效/有效判定与排序档位', () async {
    final results = SiteDetectResults.testInstance();
    await results.load();
    await results.record(_outcome('a', DetectState.ok));
    await results.record(_outcome('b', DetectState.part));
    await results.record(_outcome('c', DetectState.dead));
    await results.record(_outcome('d', DetectState.none));

    expect(results.isUsable('a'), isTrue);
    // 部分（未算成功）不算检测成功，只有取流成功置顶。
    expect(results.isUsable('b'), isFalse);
    expect(results.isDead('c'), isTrue);
    // 无法判定既不算有效也不算失效，不打「失效」角标。
    expect(results.isDead('d'), isFalse);
    expect(results.isUsable('d'), isFalse);
    expect(results.rankOf('a'), 0);
    expect(results.rankOf('b'), 1);
    expect(results.rankOf('c'), 2);
    expect(results.rankOf('d'), 1);
    expect(results.rankOf('never'), 1);
    expect(results.deadCount, 1);
    expect(results.usableCount, 1);
  });

  test('结果落盘再读回来（重启后角标与置顶还在）', () async {
    final first = SiteDetectResults.testInstance();
    await first.load();
    await first.record(_outcome('a', DetectState.dead, name: 'A站'));

    final second = SiteDetectResults.testInstance();
    await second.load();
    expect(second.isDead('a'), isTrue);
    expect(second.recordOf('a')!.name, 'A站');
    expect(second.recordOf('a')!.detail, DetectState.dead.label);
  });

  test('清失效标记只撤失效那条，别的结果留着', () async {
    final results = SiteDetectResults.testInstance();
    await results.load();
    await results.record(_outcome('ok', DetectState.ok));
    await results.record(_outcome('bad', DetectState.dead));
    await results.clearDead();
    expect(results.isDead('bad'), isFalse);
    expect(results.isUsable('ok'), isTrue);
  });

  test('稳定分档排序：有效置顶、失效沉底、同档保原序', () {
    final items = ['x', 'a', 'y', 'b', 'z'];
    final ranks = {'a': 0, 'b': 0, 'x': 2, 'y': 1, 'z': 2};
    final sorted = stableDetectSort(items, (item) => ranks[item] ?? 1);
    expect(sorted, ['a', 'b', 'y', 'x', 'z']);
  });

  test('空表跑批量直接返回空，不动 running 状态', () async {
    final outcomes = await SiteDetectBatch.run(const []);
    expect(outcomes, isEmpty);
    expect(SiteDetectResults.instance.running.value, isFalse);
  });
}
