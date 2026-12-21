import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_av_style.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_json_fallback.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';
import 'package:fqapp/actress/actress_film_ranking_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/daily_ranking.dart';

import 'actress_fixtures.dart';

void main() {
  test('女优榜简繁同名只出一张剔占位与男优', () {
    final ranked = buildActressTop100([
      const ActressPerson(displayName: '波多野结衣', worksCount: 10),
      const ActressPerson(displayName: '波多野結衣', worksCount: 2950),
      const ActressPerson(displayName: '素人', worksCount: 99999),
      const ActressPerson(displayName: '某男优', sex: '男', worksCount: 500),
      const ActressPerson(displayName: '三上悠亚', worksCount: 800),
    ]);
    expect(ranked.map((p) => p.displayName), ['波多野結衣', '三上悠亚']);
  });

  test('推荐排除收藏关注且recommended优先', () {
    final ranked = buildActressTop100([
      const ActressPerson(displayName: '甲', worksCount: 900),
      const ActressPerson(displayName: '乙', worksCount: 100, recommended: true),
      const ActressPerson(displayName: '丙', worksCount: 800),
    ]);
    final rec = buildActressRecommend(
      ranked,
      excludeNameKeys: {actressNameKey('甲')},
    );
    expect(rec.map((p) => p.displayName), ['乙', '丙']);
  });

  test('数据画像只数真实历史最爱看', () {
    final stats = javProfileStats(
      favs: 2,
      follows: 3,
      shelf: 4,
      history: [
        {'author': '波多野結衣'},
        {'author': '波多野結衣 / 三上悠亚'},
        {'author': ''},
      ],
    );
    expect(stats.history, 3);
    expect(stats.topAuthor, '波多野結衣');
    expect(stats.topAuthorCount, 2);
    expect(javRankingTabs.length, 8);
  });

  test('每日随机同日稳定次日换序换人', () {
    final pool = [
      for (var i = 0; i < 2000; i++)
        ActressPerson(displayName: '女优$i', worksCount: 1000 - i),
    ];
    final day1 = DateTime(2026, 12, 20);
    final day2 = DateTime(2026, 12, 21);
    final a = buildActressDailyTop(pool, day: day1);
    final b = buildActressDailyTop(pool.reversed.toList(), day: day1);
    final c = buildActressDailyTop(pool, day: day2);
    // 同日稳定：输入顺序不同结果一致，名次即当日顺序。
    expect(a.map((p) => p.displayName), b.map((p) => p.displayName));
    expect(a.length, 1000);
    // 次日更换：顺序不同且入榜成员有换。
    expect(c.map((p) => p.displayName), isNot(a.map((p) => p.displayName)));
    expect(
      c.map((p) => p.displayName).toSet(),
      isNot(a.map((p) => p.displayName).toSet()),
    );
    // 种子只认日期不认时分。
    expect(
      dailyRankingSeed(DateTime(2026, 12, 20, 23, 59)),
      dailyRankingSeed(DateTime(2026, 12, 20, 0, 1)),
    );
  });

  test('作品榜与推荐每日随机同日稳定次日换', () {
    final films = [
      for (var i = 0; i < 2000; i++)
        FilmRankEntry(
          vodId: '$i',
          code: 'ABC-${100 + i}',
          title: '作品$i',
          heatLabel: '热度 1',
          fromLibraryRanking: false,
        ),
    ];
    final day1 = DateTime(2026, 12, 20);
    final day2 = DateTime(2026, 12, 21);
    final f1 = buildFilmDailyTop(films, day: day1);
    expect(f1.length, 1000);
    expect(
      buildFilmDailyTop(films, day: day1).map((e) => e.code),
      f1.map((e) => e.code),
    );
    expect(
      buildFilmDailyTop(films, day: day2).map((e) => e.code),
      isNot(f1.map((e) => e.code)),
    );

    final persons = [
      for (var i = 0; i < 100; i++)
        ActressPerson(
          displayName: '推荐$i',
          worksCount: 500 - i,
          recommended: i < 5,
        ),
    ];
    final r1 = buildActressRecommend(
      persons,
      excludeNameKeys: const {},
      day: day1,
    );
    expect(
      buildActressRecommend(
        persons,
        excludeNameKeys: const {},
        day: day1,
      ).map((p) => p.displayName),
      r1.map((p) => p.displayName),
    );
    expect(
      buildActressRecommend(
        persons,
        excludeNameKeys: const {},
        day: day2,
      ).map((p) => p.displayName),
      isNot(r1.map((p) => p.displayName)),
    );
    // recommended 组仍在前。
    expect(r1.take(5).every((p) => p.recommended), isTrue);
  });

  testWidgets('点女优卡页内下钻不跳页面包屑返回页签不变', (tester) async {
    final db = MemoryActressDatabase();
    final person = await db.upsertRosterPerson(
      const RosterPerson(
        source: ActressRosterSourceId.chaoliu,
        sourceId: 'hatano',
        name: '波多野結衣',
        sex: 'female',
      ),
    );
    await db.upsertWorks(person!.localId, [
      const RosterFilm(code: 'MIDA-817', title: '下钻作品一', category: '有码'),
    ]);
    final store = LocalStore();
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: JavRankingPage(
          repository: FixtureRepository(),
          store: store,
          database: db,
          detailFallback: ActressJsonFallback(),
          personsLoader: () async => [
            ActressPerson(
              localId: person.localId,
              displayName: '波多野結衣',
              worksCount: 2950,
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('jav-rank-person-0')), findsOneWidget);
    // 深紫底上女优名字走正文字色，不用默认深色字
    // （2026-12-21 用户截图名字字体看不见）。
    final nameText = tester.widget<Text>(find.text('波多野結衣').first);
    expect(nameText.style?.color, AvStyle.text);

    await tester.tap(find.byKey(const ValueKey('jav-rank-person-0')));
    await tester.pumpAndSettle();
    // 页内下钻：面包屑与作品出现，顶部页签仍在、没推新路由。
    expect(
      find.byKey(const ValueKey('jav-ranking-breadcrumb')),
      findsOneWidget,
    );
    expect(find.textContaining('女优榜 > 波多野結衣'), findsOneWidget);
    expect(find.byKey(const ValueKey('jav-ranking-tab-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('jav-ranking-tab-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('jav-ranking-search')), findsOneWidget);
    expect(find.textContaining('MIDA-817'), findsWidgets);
    expect(find.byType(BackButton), findsNothing);
    // 点击榜单在原页面显示女优头像与作品，不跳页面；
    // 只留面包屑一个返回，不带详情页返回行。
    expect(
      find.byKey(const ValueKey('jav-ranking-drill-back')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('actress-detail-inline-back')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('actress-ranking-inline-header')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('actress-ranking-inline-avatar')),
      findsOneWidget,
    );
    // 头像也不跳转：点头像仍停在当前榜单页内显示。
    await tester.tap(
      find.byKey(const ValueKey('actress-ranking-inline-avatar')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('jav-ranking-search')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('actress-ranking-inline-avatar')),
      findsOneWidget,
    );
    expect(find.byType(BackButton), findsNothing);
    // 原榜单网格保活（Offstage），返回不丢状态与滚动位置。
    expect(
      find.byKey(const ValueKey('jav-rank-person-0'), skipOffstage: false),
      findsOneWidget,
    );

    // 作品也不跳转：点作品在当前榜单页下方显示作品详情，
    // 顶部搜索与页签不变；作品返回只回女优头像与作品。
    await tester.tap(find.textContaining('MIDA-817').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const ValueKey('jav-ranking-search')), findsOneWidget);
    expect(find.byKey(const ValueKey('jav-ranking-tab-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-detail-back')), findsOneWidget);
    expect(find.byType(BackButton), findsNothing);
    await tester.tap(find.byKey(const ValueKey('work-detail-back')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('actress-ranking-inline-avatar')),
      findsOneWidget,
    );
    expect(find.textContaining('MIDA-817'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('jav-ranking-drill-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('jav-ranking-breadcrumb')), findsNothing);
    expect(find.byKey(const ValueKey('jav-rank-person-0')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });

  testWidgets('内嵌演员库当前页不套Scaffold点榜单不跳页', (tester) async {
    final store = LocalStore();
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              const Text('演员库顶部常驻'),
              Expanded(
                child: JavRankingPage(
                  embedded: true,
                  repository: FixtureRepository(),
                  store: store,
                  database: MemoryActressDatabase(),
                  personsLoader: () async => [
                    const ActressPerson(
                      localId: 7,
                      displayName: '波多野結衣',
                      worksCount: 2950,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 当前页下方显示榜单头像网格，顶部常驻、无榜单自带
    // AppBar 返回行，不推新页面。
    expect(find.text('演员库顶部常驻'), findsOneWidget);
    expect(find.byKey(const ValueKey('jav-rank-person-0')), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);
    expect(find.byType(BackButton), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });
}
