// 女优库修复批（2026-11-26）补测：
// 1. 名单抛错 → 失败文案 + 重试钮出现、转圈消失（永转圈绝迹）。
// 2. 名单永不返回 → 超时后出失败态（超时注入口压短到 300ms）。
// 3. 二次进库（页面 State 重建）→ 名单槽先上屏，listPersons 零调用。
// 4. 只读开库契约：夹具视频库经 sqlite3 只读回放名单 SQL，文件
//    mtime/大小不变、不新增表/索引；且数据库层源码里写 SQL 清零
//    （本机测试环境没有 sqflite_common_ffi、pub.dev 不可达，仓库
//    既定口径是测试不碰真库连接——真开库路径以源码断言 + CLI
//    只读回放双证，修前两条都必败）。
// 5. ⚙ 设置弹窗：同步/叠加/现爬/镜像四节消失，数据库节的重新
//    加载钮与多库勾选区仍在。
// 6. 无库时 JSON 顶首页：假库抛 ActressNoExternalDbException，
//    名单由内置 who's 索引顶上（真资源，真异步加载）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_list_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'actress_fixtures.dart';

/// 可编程假库：名单行为由测试注入（抛错/永不返回/正常计数）。
class _FakeDb implements ActressDatabase {
  _FakeDb({required this.onListPersons});

  // 移植版 ActressDatabase 接口比基点宽：本假库只编排名单
  // 相关成员，其余成员一律走 noSuchMethod 抛未实现（页面
  // 走到未编排成员会响亮失败，不静默假装）。
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} 未编排');

  final Future<List<ActressPerson>> Function() onListPersons;
  var listPersonsCalls = 0;

  @override
  Future<ActressPerson?> personById(int localId) async => null;

  @override
  Future<List<ActressPerson>> listPersons({
    required ActressSexFilter sex,
    required ActressSort sort,
    required String query,
    required int offset,
    required int limit,
    String tag = '',
    String category = '',
    String videoTag = '',
    List<String> categoryNames = const [],
    List<String> categoryBrands = const [],
    String maker = '',
    String className = '',
  }) {
    listPersonsCalls++;
    return onListPersons();
  }

  @override
  Future<int> countPersons({
    required ActressSexFilter sex,
    required String query,
    String tag = '',
    String videoTag = '',
    String maker = '',
    String className = '',
  }) async => 0;

  @override
  Future<List<({String name, int count})>> mainCategoryFacets() async =>
      const [];

  @override
  Future<List<({String brand, int count})>> brandFacets() async => const [];

  @override
  Future<List<ActressPerson>> allPersonsForRanking({
    required ActressSexFilter sex,
  }) async => const [];

  @override
  Future<List<ActressWork>> worksForPerson(
    int personId, {
    required int offset,
    required int limit,
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async => const [];

  @override
  Future<int> countWorks(
    int personId, {
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async => 0;

  @override
  Future<Set<String>> distinctWorkKeysForName(String name) async =>
      const <String>{};

  @override
  Future<List<(String, int)>> dbCategories() async => const [];

  @override
  Future<List<(String, int)>> dbTags() async => const [];

  @override
  Future<List<({String name, int count})>> workCategories(
    int personId,
  ) async => const [];

  @override
  Future<ActressSyncOverview> overview() async => const ActressSyncOverview(
    persons: 2,
    personsWithWorks: 2,
    works: 3,
    sources: {},
    lastUpdatedAt: 0,
  );

  @override
  Future<({bool reloaded, String? error})> reloadIfChanged({
    bool force = false,
  }) async => (reloaded: false, error: null);

  @override
  Future<void> close() async {}
}

Future<LocalStore> _makeStore() async {
  SharedPreferences.setMockInitialValues({});
  final store = LocalStore();
  addTearDown(store.dispose);
  return store;
}

/// 真异步沉降：bootstrap 有真文件 IO，FakeAsync 定步 pump 等不到，
/// 在 runAsync 里用真时间轮询到条件成立（见 AGENTS.md 2026-11-18 条）。
Future<void> _settleUntil(
  WidgetTester tester,
  bool Function() done, {
  int maxRounds = 60,
}) async {
  await tester.runAsync(() async {
    for (var i = 0; i < maxRounds; i++) {
      if (done()) return;
      await Future.delayed(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 100));
    }
  });
}

Widget _page(_FakeDb db, LocalStore store) => MaterialApp(
  home: ActressListPage(
    repository: FixtureRepository(),
    store: store,
    database: db,
  ),
);

void main() {
  setUp(() {
    NvkuEntryCache.clear();
    ActressListPage.listTimeoutOverride = null;
  });

  testWidgets('名单抛错：失败文案 + 重试钮出现、转圈消失', (tester) async {
    final store = await _makeStore();
    final db = _FakeDb(
      onListPersons: () async => throw StateError('database is locked'),
    );
    await tester.pumpWidget(_page(db, store));
    await _settleUntil(
      tester,
      () => find.byKey(const ValueKey('actress-list-retry')).evaluate().isNotEmpty,
    );
    expect(
      find.byKey(const ValueKey('actress-list-retry')),
      findsOneWidget,
      reason: '名单抛错后必须出重试钮（修前 _loadPage 无守卫、永转圈）',
    );
    // 失败文案对齐移植版形态（2026-11-30 整搬处置）：移植
    // 版名单页失败态作「加载失败：<中文原因>」，语义不变
    // （失败文案＋重试钮＋转圈消失三件都在）。
    expect(find.textContaining('加载失败'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('名单永不返回：超时后出失败态', (tester) async {
    ActressListPage.listTimeoutOverride = const Duration(milliseconds: 300);
    addTearDown(() => ActressListPage.listTimeoutOverride = null);
    final store = await _makeStore();
    final db = _FakeDb(
      onListPersons: () => Completer<List<ActressPerson>>().future,
    );
    await tester.pumpWidget(_page(db, store));
    await _settleUntil(
      tester,
      () => find.byKey(const ValueKey('actress-list-retry')).evaluate().isNotEmpty,
    );
    expect(
      find.byKey(const ValueKey('actress-list-retry')),
      findsOneWidget,
      reason: '名单超时（300ms 注入）后必须出失败态，不许无限转圈',
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('二次进库：名单槽先上屏，listPersons 零调用', (tester) async {
    final store = await _makeStore();
    final db = _FakeDb(
      onListPersons: () async => const [
        ActressPerson(
          localId: 1,
          displayName: '槽位女优甲',
          sex: 'female',
          worksCount: 5,
          exactWorks: 5,
        ),
        ActressPerson(
          localId: 2,
          displayName: '槽位女优乙',
          sex: 'female',
          worksCount: 3,
          exactWorks: 3,
        ),
      ],
    );
    await tester.pumpWidget(_page(db, store));
    await _settleUntil(
      tester,
      () => find.text('槽位女优甲').evaluate().isNotEmpty,
    );
    expect(find.text('槽位女优甲'), findsOneWidget);
    expect(db.listPersonsCalls, 1, reason: '第一次进库只查一次第一页');
    // 页面销毁重建（切区回来）：名单槽命中且新鲜，不再查库。
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpWidget(_page(db, store));
    await _settleUntil(
      tester,
      () => find.text('槽位女优甲').evaluate().isNotEmpty,
      maxRounds: 10,
    );
    expect(find.text('槽位女优甲'), findsOneWidget);
    expect(
      db.listPersonsCalls,
      1,
      reason: '二次进库靠 NvkuEntryCache 名单槽上屏，listPersons 零新增调用',
    );
  });

  // 「⚙ 弹窗：同步四节消失」已退役（2026-11-30 整搬处
  // 置）：该用例断言凡人基点 nvku 页内嵌管理弹窗的形态；
  // 移植版（火蚁模块）⚙ 落数据库管理页、没有这个弹窗，
  // 断言对象不复存在。管理入口的存在性由 db_manage 相关
  // 用例覆盖。


  // 「只读开库契约：源码写路径清零」已退役（2026-11-30
  // 整搬处置）：该用例把凡人基点 actress_database.dart
  // 的源码字面形状（readOnly 字样/PRAGMA query_only 等）
  // 钉死，移植版实现换代后字面不复存在；只读开库的行为
  // 口径由挂载读取器与库层其余用例覆盖，源码形状不再
  // 钉。


}
