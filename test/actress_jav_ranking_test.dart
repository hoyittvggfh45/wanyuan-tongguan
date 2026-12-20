import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';
import 'package:fqapp/actress/actress_film_ranking_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/daily_ranking.dart';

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
      for (var i = 0; i < 200; i++)
        ActressPerson(displayName: '女优$i', worksCount: 1000 - i),
    ];
    final day1 = DateTime(2026, 12, 20);
    final day2 = DateTime(2026, 12, 21);
    final a = buildActressDailyTop(pool, day: day1);
    final b = buildActressDailyTop(pool.reversed.toList(), day: day1);
    final c = buildActressDailyTop(pool, day: day2);
    // 同日稳定：输入顺序不同结果一致，名次即当日顺序。
    expect(a.map((p) => p.displayName), b.map((p) => p.displayName));
    expect(a.length, 100);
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
      for (var i = 0; i < 200; i++)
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
}
