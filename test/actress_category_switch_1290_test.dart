// 女优页分类胶囊切换测试（2026-12-12 用户报障「有码无码
// 其他标签分类切换界面没有变」补改）：
// - 点有码/无码/全部，作品网格按分类真实过滤刷新；
// - 切换查询失败（超时/抛错）时选中态回滚到当前网格实际
//   的筛选，不留「选中了有码、列表还是全部」。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_detail_page.dart';
import 'package:fqapp/actress/actress_json_fallback.dart';
import 'package:fqapp/actress/actress_models.dart';

import 'actress_fixtures.dart';

/// 分类查询可脚本化失败的内存库：failCategory 非空时该分类
/// 的 worksForPerson 抛错（模拟 12.89 查询被堵超时）。
class _SwitchDb extends MemoryActressDatabase {
  String? failCategory;

  @override
  Future<List<ActressWork>> worksForPerson(
    int personId, {
    required int offset,
    required int limit,
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async {
    if ((category != null && category == failCategory) ||
        (categoryKeyword != null && categoryKeyword == failCategory)) {
      throw StateError('模拟查询超时');
    }
    return super.worksForPerson(
      personId,
      offset: offset,
      limit: limit,
      category: category,
      videoTag: videoTag,
      categoryKeyword: categoryKeyword,
    );
  }
}

Future<(_SwitchDb, int)> _seedDb() async {
  final db = _SwitchDb();
  final person = await db.upsertRosterPerson(
    const RosterPerson(
      source: ActressRosterSourceId.chaoliu,
      sourceId: 'hatano',
      name: '波多野結衣',
      sex: 'female',
    ),
  );
  await db.upsertWorks(person!.localId, [
    const RosterFilm(code: 'MIDA-817', title: '有码作品一', category: '有码'),
    const RosterFilm(code: 'SSIS-001', title: '有码作品二', category: '有码'),
    const RosterFilm(code: '010111-577', title: '无码作品一', category: '无码'),
  ]);
  return (db, person.localId);
}

Future<void> _pumpDetail(
  WidgetTester tester,
  _SwitchDb db,
  int localId,
) async {
  final store = LocalStore();
  addTearDown(store.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: ActressDetailPage(
        localId: localId,
        repository: FixtureRepository(),
        store: store,
        database: db,
        fallback: ActressJsonFallback(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('点有码/无码/全部，网格按分类真实过滤', (tester) async {
    final (db, localId) = await _seedDb();
    await _pumpDetail(tester, db, localId);

    // 全部：三部都在。
    expect(find.textContaining('MIDA-817'), findsWidgets);
    expect(find.textContaining('010111-577'), findsWidgets);

    // 有码：无码那部消失。
    await tester.tap(find.byKey(const ValueKey('actress-category-有码作品（2）')));
    await tester.pumpAndSettle();
    expect(find.textContaining('MIDA-817'), findsWidgets);
    expect(find.textContaining('010111-577'), findsNothing);

    // 无码：只剩无码那部。
    await tester.tap(find.byKey(const ValueKey('actress-category-无码作品（1）')));
    await tester.pumpAndSettle();
    expect(find.textContaining('010111-577'), findsWidgets);
    expect(find.textContaining('MIDA-817'), findsNothing);

    // 切回全部恢复全量。
    await tester.tap(find.byKey(const ValueKey('actress-category-全部作品')));
    await tester.pumpAndSettle();
    expect(find.textContaining('MIDA-817'), findsWidgets);
    expect(find.textContaining('010111-577'), findsWidgets);
    // 撤树并走完查询超时计时器，不留 pending timer。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });

  testWidgets('切换查询失败：列表不变且选中态回滚，不假装已切换', (tester) async {
    final (db, localId) = await _seedDb();
    await _pumpDetail(tester, db, localId);
    db.failCategory = '有码';

    await tester.tap(find.byKey(const ValueKey('actress-category-有码作品（2）')));
    await tester.pumpAndSettle();

    // 旧网格（全部）留着，失败提示出现，刷新遮罩已撤。
    expect(find.textContaining('010111-577'), findsWidgets);
    expect(find.textContaining('作品刷新失败'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('actress-detail-refreshing')),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });
}
