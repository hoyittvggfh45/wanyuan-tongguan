import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_list_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/widgets/film_strip/film_strip_preview.dart';

ActressPerson person(
  int id, {
  String name = '',
  String avatar = 'a.jpg',
  int works = 10,
}) => ActressPerson(
  localId: id,
  displayName: name.isEmpty ? '女优$id' : name,
  avatarUrl: avatar,
  worksCount: works,
);

void main() {
  group('女优界面轮播头像取样', () {
    test('只取有入库作品真人，伪演员/无作品/localId0 不入池', () {
      final picked = actressAvatarStripSample([
        person(1, name: '素人', works: 201182),
        person(21, name: '女子大生', works: 1233),
        person(2, works: 0),
        person(0),
        for (var i = 3; i < 20; i++) person(i),
      ], now: DateTime(2026, 12, 9, 12));
      expect(picked.length, 8);
      expect(picked.any((p) => p.displayName == '素人'), isFalse);
      // 女子大生是标签/题材桶不是女优名，同样不进头像轮播。
      expect(picked.any((p) => p.displayName == '女子大生'), isFalse);
      expect(picked.every((p) => p.displayWorks > 0 && p.localId > 0), isTrue);
    });

    test('同小时稳定、跨小时换批', () {
      final pool = [for (var i = 1; i <= 60; i++) person(i)];
      final a = actressAvatarStripSample(
        pool,
        now: DateTime(2026, 12, 9, 12, 5),
      );
      final b = actressAvatarStripSample(
        pool,
        now: DateTime(2026, 12, 9, 12, 55),
      );
      final c = actressAvatarStripSample(
        pool,
        now: DateTime(2026, 12, 9, 13, 5),
      );
      expect(a.map((p) => p.localId), b.map((p) => p.localId));
      expect(a.map((p) => p.localId), isNot(c.map((p) => p.localId)));
    });

    test('有头像优先，无头像补位', () {
      final picked = actressAvatarStripSample([
        for (var i = 1; i <= 5; i++) person(i),
        for (var i = 6; i <= 20; i++) person(i, avatar: ''),
      ], now: DateTime(2026, 12, 9, 12));
      expect(picked.length, 8);
      expect(picked.take(5).every((p) => p.avatarUrl.isNotEmpty), isTrue);
    });
  });

  testWidgets('头像卡静态滚动：不取流、副行作品数、点卡回调', (tester) async {
    var resolveCalls = 0;
    FilmStripItem? tapped;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilmStripPreview(
            previewAllowed: false,
            scrollWithoutPreview: true,
            items: const [
              FilmStripItem(
                id: '1',
                title: '波多野結衣',
                cover: '',
                subtitle: '约 2636 部',
              ),
              FilmStripItem(
                id: '2',
                title: '森沢かな',
                cover: '',
                subtitle: '约 1926 部',
              ),
              FilmStripItem(
                id: '3',
                title: '川上ゆう',
                cover: '',
                subtitle: '约 1481 部',
              ),
              FilmStripItem(
                id: '4',
                title: '大槻ひびき',
                cover: '',
                subtitle: '约 1425 部',
              ),
            ],
            coverBuilder: (item) => ColoredBox(
              color: Colors.red,
              child: Center(child: Text('头像${item.id}')),
            ),
            resolve: (_) async {
              resolveCalls++;
              return null;
            },
            onTap: (item) => tapped = item,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(resolveCalls, 0);
    expect(find.text('波多野結衣'), findsWidgets);
    expect(find.text('约 2636 部'), findsWidgets);
    expect(find.text('头像1'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('波多野結衣').first);
    expect(tapped?.id, '1');
  });
}
