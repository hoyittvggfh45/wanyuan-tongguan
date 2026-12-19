import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/source_detect.dart';
import 'package:fqapp/services/source_purge.dart';
import 'package:fqapp/services/source_registry.dart';

DetectOutcome outcome(DetectState state, String detail) => DetectOutcome(
  siteId: 'x',
  name: '站',
  kindLabel: 'py',
  state: state,
  passed: state == DetectState.dead ? 0 : 2,
  total: 4,
  detail: detail,
  ms: 1,
  steps: const [],
);

SourceEntry entry(String id, {Map<String, dynamic> extra = const {}}) =>
    SourceEntry(id: id, name: id, kind: SourceKind.pyImport, extra: extra);

void main() {
  group('purgeVerdictOf', () {
    test('三轮全失效判死', () {
      expect(
        purgeVerdictOf([
          outcome(DetectState.dead, '分类没出数据'),
          outcome(DetectState.dead, '列表空'),
          outcome(DetectState.dead, '详情没有选集'),
        ]),
        PurgeVerdict.dead,
      );
    });

    test('任一轮取流成功即活，部分不算活也不判死', () {
      expect(
        purgeVerdictOf([
          outcome(DetectState.dead, 'x'),
          outcome(DetectState.ok, '取流成功'),
        ]),
        PurgeVerdict.alive,
      );
      expect(
        purgeVerdictOf([
          outcome(DetectState.dead, 'x'),
          outcome(DetectState.part, '未验播放'),
          outcome(DetectState.dead, 'x'),
        ]),
        PurgeVerdict.unknown,
      );
    });

    test('盾挡不判死', () {
      expect(
        purgeVerdictOf([
          outcome(DetectState.dead, 'HTTP 403 cloudflare'),
          outcome(DetectState.dead, 'HTTP 403'),
          outcome(DetectState.dead, 'Just a moment'),
        ]),
        PurgeVerdict.unknown,
      );
    });

    test('无法判定不判死', () {
      expect(
        purgeVerdictOf([
          outcome(DetectState.none, '检测超时'),
          outcome(DetectState.dead, 'x'),
          outcome(DetectState.dead, 'x'),
        ]),
        PurgeVerdict.unknown,
      );
    });
  });

  group('SourcePurgeService.run', () {
    test('导入站与内置站判死同口径自动卸载', () async {
      final deleted = <String>[];
      final report = await SourcePurgeService.run(
        [
          entry('imported'),
          entry(
            'builtin',
            extra: {'sqlManaged': true, 'siteZone': 'builtin', 'bundled': true},
          ),
          entry('alive'),
        ],
        detectOne: (e) async => e.id == 'alive'
            ? outcome(DetectState.ok, '可用')
            : outcome(DetectState.dead, '分类与搜索都没出数据'),
        deleteBatch: (ids) async {
          deleted.addAll(ids);
          return ids.length;
        },
      );
      expect(deleted, containsAll(['imported', 'builtin']));
      expect(report.deleted.length, 2);
      expect(report.summaryText, contains('已卸载：builtin'));
    });

    test('断网整批不删', () async {
      final deleted = <String>[];
      final report = await SourcePurgeService.run(
        [for (var i = 0; i < 6; i++) entry('s$i')],
        detectOne: (e) async =>
            outcome(DetectState.dead, 'SocketException: Connection failed'),
        deleteBatch: (ids) async {
          deleted.addAll(ids);
          return ids.length;
        },
      );
      expect(report.networkAbort, isTrue);
      expect(deleted, isEmpty);
    });

    test('中途取消已删如实列', () async {
      var calls = 0;
      final report = await SourcePurgeService.run(
        [entry('a'), entry('b')],
        isCancelled: () => calls > 3,
        detectOne: (e) async {
          calls++;
          return outcome(DetectState.dead, '分类没出数据');
        },
        deleteBatch: (ids) async => ids.length,
      );
      expect(report.sites, isNotEmpty);
    });
  });

  group('cleanupConfirmedDeadOutcomes（确认失败自动卸载/删除）', () {
    DetectOutcome outcomeOf(String id, DetectState state, String detail) =>
        DetectOutcome(
          siteId: id,
          name: id,
          kindLabel: 'py',
          state: state,
          passed: state == DetectState.dead ? 0 : 2,
          total: 4,
          detail: detail,
          ms: 1,
          steps: const [],
          failReason: state == DetectState.dead ? detail : '',
        );

    test('确认失败真卸载、盾挡与成功站不动、清单列明', () async {
      final uninstalled = <String>[];
      final result = await cleanupConfirmedDeadOutcomes(
        [
          outcomeOf('imported', DetectState.dead, '取流空'),
          outcomeOf('builtin', DetectState.dead, '列表空'),
          outcomeOf('hope', DetectState.dead, '详情空'),
          outcomeOf('shielded', DetectState.dead, 'HTTP 403 cloudflare'),
          outcomeOf('slow', DetectState.none, '超时未判'),
          outcomeOf('alive', DetectState.ok, '取流成功'),
        ],
        lookup: (id) => switch (id) {
          'builtin' => entry(
            id,
            extra: {'sqlManaged': true, 'siteZone': 'builtin', 'bundled': true},
          ),
          'hope' => SourceEntry(id: id, name: id, kind: SourceKind.hopePlugin),
          _ => entry(id),
        },
        detectOne: (e) async => outcomeOf(e.id, DetectState.dead, '取流空'),
        uninstallOne: (e) async {
          uninstalled.add(e.id);
          return (action: '卸载', detail: '已摘登记');
        },
      );
      expect(result.removed.length, 3);
      expect(uninstalled, containsAll(['imported', 'builtin', 'hope']));
      expect(result.shieldedSkipped, 1);
      expect(result.networkAbort, isFalse);
      expect(result.removed.first.detail, contains('取流空'));
    });

    test('多数连接失败按断网整批不动', () async {
      var uninstalls = 0;
      final result = await cleanupConfirmedDeadOutcomes(
        [
          for (var i = 0; i < 6; i++)
            outcomeOf('s$i', DetectState.dead, 'SocketException: timeout'),
        ],
        lookup: entry,
        uninstallOne: (e) async {
          uninstalls++;
          return (action: '卸载', detail: '');
        },
      );
      expect(result.networkAbort, isTrue);
      expect(result.removed, isEmpty);
      expect(uninstalls, 0);
    });

    test('首轮失败但复测活了不卸载', () async {
      var rounds = 0;
      var uninstalls = 0;
      final result = await cleanupConfirmedDeadOutcomes(
        [outcomeOf('flaky', DetectState.dead, '取流空')],
        lookup: entry,
        detectOne: (e) async {
          rounds++;
          return outcomeOf(
            e.id,
            rounds < 2 ? DetectState.dead : DetectState.ok,
            '复测',
          );
        },
        uninstallOne: (e) async {
          uninstalls++;
          return (action: '卸载', detail: '');
        },
      );
      expect(result.removed, isEmpty);
      expect(result.retestKept, 1);
      expect(uninstalls, 0);
    });

    test('壳侧失败（客户端建不出来）不判死不卸载', () async {
      final result = await cleanupConfirmedDeadOutcomes(
        [
          outcomeOf('a', DetectState.dead, '站源当前不可用（客户端建不出来）'),
          outcomeOf('b', DetectState.dead, 'py 文件不存在'),
        ],
        lookup: entry,
        detectOne: (e) async => outcomeOf(e.id, DetectState.dead, 'x'),
        uninstallOne: (e) async => (action: '卸载', detail: ''),
      );
      expect(result.removed, isEmpty);
      expect(
        purgeVerdictOf([
          outcomeOf('a', DetectState.dead, 'jar MD5 校验不符'),
          outcomeOf('a', DetectState.dead, 'jar MD5 校验不符'),
          outcomeOf('a', DetectState.dead, 'jar MD5 校验不符'),
        ]),
        PurgeVerdict.unknown,
      );
    });

    test('导入 py 路径校验：只删允许根内登记 py 本身', () {
      const roots = ['/storage/emulated/0', '/data/app/support'];
      expect(
        isDeletableImportedPyPath('/storage/emulated/0/MYTV/py/a.py', roots),
        isTrue,
      );
      expect(
        isDeletableImportedPyPath('/storage/emulated/0/a.py', roots),
        isTrue,
      );
      expect(
        isDeletableImportedPyPath('/data/app/support/imported_py/a.py', roots),
        isTrue,
      );
      // 目录、非 py、根外、穿越一律不删。
      expect(
        isDeletableImportedPyPath('/storage/emulated/0/MYTV/py', roots),
        isFalse,
      );
      expect(
        isDeletableImportedPyPath('/storage/emulated/0/MYTV/py/a.txt', roots),
        isFalse,
      );
      expect(isDeletableImportedPyPath('/etc/a.py', roots), isFalse);
      expect(
        isDeletableImportedPyPath(
          '/storage/emulated/0/MYTV/../../etc/a.py',
          roots,
        ),
        isFalse,
      );
      expect(isDeletableImportedPyPath('relative/a.py', roots), isFalse);
    });

    test('市场插件自动删除只动市场插件，内置/导入/盾挡不删', () async {
      final uninstalled = <String>[];
      SourceEntry market(String id) => entry(
        id,
        extra: {
          'pluginId': 'com.fanren.plugin.py.$id',
          'siteZone': 'plugin',
        },
      );
      final result = await autoPurgeDeadMarketPlugins(
        [
          outcomeOf('mdead', DetectState.dead, '域名通但取流空'),
          outcomeOf('mshield', DetectState.dead, 'HTTP 403 cloudflare'),
          outcomeOf('mnone', DetectState.none, '超时未判'),
          outcomeOf('builtin', DetectState.dead, '取流空'),
          outcomeOf('imported', DetectState.dead, '取流空'),
        ],
        lookup: (id) => switch (id) {
          'builtin' => entry(
            id,
            extra: {'sqlManaged': true, 'siteZone': 'builtin'},
          ),
          'imported' => entry(id),
          _ => market(id),
        },
        detectOne: (e) async => outcomeOf(e.id, DetectState.dead, '取流空'),
        uninstallOne: (e) async {
          uninstalled.add(e.id);
          return (action: '市场插件自动删除', detail: '包文件与已装记录已删');
        },
      );
      expect(uninstalled, ['mdead']);
      expect(result.removed.single.name, 'mdead');
      expect(result.shieldedSkipped, 1);
    });

    test('市场插件删除方式：全站判死整包、还有活站只摘行、合集不整包', () {
      final single = entry(
        'a',
        extra: {'pluginId': 'com.fanren.plugin.py.a', 'siteZone': 'plugin'},
      );
      expect(
        marketAutoDeleteModeOf(
          single,
          siblingIds: {'a'},
          confirmedIds: {'a'},
        ),
        MarketAutoDeleteMode.wholePlugin,
      );
      expect(
        marketAutoDeleteModeOf(
          single,
          siblingIds: {'a', 'b'},
          confirmedIds: {'a'},
        ),
        MarketAutoDeleteMode.rowOnly,
      );
      final sitemod = entry(
        'c',
        extra: {
          'pluginId': 'com.fanren.plugin.sitemod.all',
          'siteZone': 'plugin',
        },
      );
      expect(
        marketAutoDeleteModeOf(
          sitemod,
          siblingIds: {'c'},
          confirmedIds: {'c'},
        ),
        MarketAutoDeleteMode.rowOnly,
      );
      expect(isMarketPluginEntry(entry('plain')), isFalse);
      expect(
        isMarketPluginEntry(
          entry('sql', extra: {'sqlManaged': true, 'siteZone': 'plugin'}),
        ),
        isFalse,
      );
    });

    test('已装账匹配：完整 id 精确、Hope 尾段、别的包尾段不误配', () {
      const keys = [
        'com.fanren.plugin.py.foo',
        'com.fanren.plugin.hope.bar',
      ];
      expect(
        marketInstalledKeyFor(keys, 'com.fanren.plugin.py.foo'),
        'com.fanren.plugin.py.foo',
      );
      expect(marketInstalledKeyFor(keys, 'bar'), 'com.fanren.plugin.hope.bar');
      expect(marketInstalledKeyFor(keys, 'foo'), isNull);
      expect(marketInstalledKeyFor(keys, ''), isNull);
      expect(marketAutoPurgeWholeRefused('com.fanren.plugin.tool.git'), isTrue);
      expect(marketAutoPurgeWholeRefused('com.fanren.plugin.py.foo'), isFalse);
    });

    test('删除记录编码新在前且上限 200', () {
      final encoded = encodeMarketAutoPurgeLog(
        [
          for (var i = 0; i < 250; i++) {'name': 'old$i'},
        ],
        [
          {'name': 'new'},
        ],
      );
      expect(encoded.startsWith('[{"name":"new"}'), isTrue);
      expect('old'.allMatches(encoded).length, 199);
    });

    test('插件区 sqlManaged 行 zone 归 plugin 不连累内置', () {
      expect(
        purgeRecycleZoneOf(
          entry(
            'plugin:seed_x',
            extra: {'sqlManaged': true, 'siteZone': 'plugin'},
          ),
        ),
        'plugin',
      );
      expect(
        purgeRecycleZoneOf(
          entry(
            'seed_x',
            extra: {'sqlManaged': true, 'siteZone': 'builtin', 'bundled': true},
          ),
        ),
        'builtin',
      );
    });
  });
}
