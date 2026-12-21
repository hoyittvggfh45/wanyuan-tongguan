// 素人头像轮换（2026-12-21 用户令「素人头像随机从素人
// 作品里随机5000个视频列表封面轮换显示」）：
// ①随机封面池只取本人作品封面、同址去重、空/裸域名过滤、
//   limit 封顶（生产传 5000）；
// ②名单卡素人头像区显示作品封面并每 3 秒轮换下一张，
//   不再只显示「素」占位字。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_list_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/actress_widgets.dart';
import 'package:fqapp/widgets/home/home_media_card.dart' show StoryCover;

import 'actress_fixtures.dart';

Future<({MemoryActressDatabase db, int amateurId})> _seedDb() async {
  final db = MemoryActressDatabase();
  final amateur = await db.upsertRosterPerson(
    const RosterPerson(
      source: ActressRosterSourceId.chaoliu,
      sourceId: 'amateur',
      name: '素人',
      sex: 'female',
    ),
  );
  final other = await db.upsertRosterPerson(
    const RosterPerson(
      source: ActressRosterSourceId.chaoliu,
      sourceId: 'other',
      name: '别人',
      sex: 'female',
    ),
  );
  await db.upsertWorks(amateur!.localId, const [
    RosterFilm(
      code: 'AMT-001',
      title: '素人作品一',
      coverUrl: 'https://img.example.com/amateur-1.jpg',
    ),
    RosterFilm(
      code: 'AMT-002',
      title: '素人作品二',
      coverUrl: 'https://v.hersav.me/images/av/amateur-2.jpg',
    ),
    // 同址重复：池里只留一张。
    RosterFilm(
      code: 'AMT-003',
      title: '素人作品三',
      coverUrl: 'https://img.example.com/amateur-1.jpg',
    ),
    // 裸域名/空封面：不进池。
    RosterFilm(
      code: 'AMT-004',
      title: '素人作品四',
      coverUrl: 'https://img.example.com/',
    ),
    RosterFilm(code: 'AMT-005', title: '素人作品五'),
  ]);
  await db.upsertWorks(other!.localId, const [
    RosterFilm(
      code: 'OTH-001',
      title: '别人作品',
      coverUrl: 'https://img.example.com/other.jpg',
    ),
  ]);
  return (db: db, amateurId: amateur.localId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AmateurRotatingCover.clearPoolCacheForTest();
  });

  test('随机封面池：本人封面去重过滤、limit 封顶', () async {
    final seed = await _seedDb();
    final covers = await seed.db.randomWorkCoverUrlsForPerson(
      seed.amateurId,
      limit: 5000,
    );
    // who's 图床封面排池首先出图（其余图床手机常打不开）。
    expect(covers.first, 'https://v.hersav.me/images/av/amateur-2.jpg');
    expect(covers.toSet(), {
      'https://img.example.com/amateur-1.jpg',
      'https://v.hersav.me/images/av/amateur-2.jpg',
    });
    final capped = await seed.db.randomWorkCoverUrlsForPerson(
      seed.amateurId,
      limit: 1,
    );
    expect(capped, hasLength(1));
    expect(
      await seed.db.randomWorkCoverUrlsForPerson(seed.amateurId, limit: 0),
      isEmpty,
    );
  });

  testWidgets('素人名单卡头像轮换显示作品封面', (tester) async {
    final seed = await _seedDb();
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: ActressListPage(
          repository: FixtureRepository(),
          store: LocalStore(),
          database: seed.db,
        ),
      ),
    );
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('素人'), findsWidgets);
    final coverFinder = find.byKey(
      const ValueKey('actress-amateur-rotating-cover'),
    );
    expect(coverFinder, findsOneWidget);
    final first = tester.widget<StoryCover>(coverFinder).item.cover;
    // 测试假网络全 400：打不开的封面自动跳下一张，当前显示
    // 必是池内某一张、不定格「素」占位。
    expect(first, contains('amateur-'));
    await tester.pump(const Duration(seconds: 3));
    final second = tester.widget<StoryCover>(coverFinder).item.cover;
    expect(second, contains('amateur-'));
    // 卸掉页面清轮换定时器，避免测试尾巴挂着 pending timer。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 7));
  });
}
