import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/whos_local_library.dart';
import 'package:fqapp/services/midnight_gate.dart';
import 'package:fqapp/widgets/home/home_imported_works_zone.dart';

WhosLocalWork work(
  String id,
  String title, {
  String code = '',
  String playUrl = '',
}) => WhosLocalWork(id: id, title: title, code: code, playUrl: playUrl);

void main() {
  test('dedupeImportedWorks 同番号只留第一条、无番号按标题去重', () {
    final rows = dedupeImportedWorks([
      work('1', '甲', code: 'SSIS-001'),
      work('2', '乙', code: 'ssis-001'),
      work('3', '丙'),
      work('4', '丙'),
      work('5', '丁', code: 'IPX-002'),
    ]);
    expect(rows.map((w) => w.id), ['1', '3', '5']);
  });

  test('homeImportedWorkItem 可进首页轮播且保留导入库路由标记', () {
    final item = homeImportedWorkItem(work('42', '轮播作品', code: 'SSIS-042'));
    expect(item.kind, 'film');
    expect(item.source, 'imported:42');
    expect(item.seriesId, '42');
    expect(item.ep, 'SSIS-042');
  });

  test('importedWorkPreviewable 只认 http(s) 直链', () {
    expect(importedWorkPreviewable('https://a/b.m3u8'), isTrue);
    expect(importedWorkPreviewable('http://a/b.mp4'), isTrue);
    expect(importedWorkPreviewable('magnet:?xt=urn:btih:x'), isFalse);
    expect(importedWorkPreviewable(''), isFalse);
  });

  testWidgets('18 关时整段隐藏，开时出导入库卡片', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    MidnightGate.activated.value = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              HomeImportedWorksZone(
                gridWidth: 400,
                loader: () async => [work('1', '作品甲', code: 'SSIS-001')],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('演员库'), findsNothing);

    MidnightGate.activated.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('演员库'), findsOneWidget);
    expect(find.text('导入库'), findsNothing);
    expect(find.text('作品甲'), findsOneWidget);
    MidnightGate.activated.value = false;
  });

  testWidgets('演员库标题行右边更多可点', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    MidnightGate.activated.value = true;
    var more = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              HomeImportedWorksZone(
                gridWidth: 400,
                onMore: () => more++,
                loader: () async => [
                  WhosLocalWork(
                    id: 'w1',
                    code: 'ABC-001',
                    title: '作品甲',
                    cover: '',
                    playUrl: '',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('更多'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-actress-more')));
    expect(more, 1);
    MidnightGate.activated.value = false;
  });
}
