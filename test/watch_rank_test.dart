import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_film_ranking_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/watch_rank.dart';

void main() {
  test('播放浏览聚合解析：合计口径坏行跳过', () {
    final rank = parseWatchRank({
      'ok': true,
      'actresses': [
        {'name': '波多野結衣', 'play_count': 3, 'browse_count': 2, 'total': 5},
        {'name': '', 'total': 9},
        {'name': '三上悠亜', 'total': 4},
        '坏行',
      ],
      'works': [
        {
          'code': 'IPX-001',
          'title': '作品一',
          'actresses': ['波多野結衣'],
          'play_count': 2,
          'browse_count': 1,
          'total': 3,
        },
        {'code': '', 'total': 8},
      ],
    });
    expect(rank.actressTotal('波多野结衣'), 5, reason: '简繁同名对键');
    expect(rank.actressTotal('三上悠亜'), 4, reason: '只有 total 也认');
    expect(rank.workTotal('ipx001'), 3, reason: '番号归一对键');
    expect(parseWatchRank(null).isEmpty, isTrue);
    expect(parseWatchRank({'ok': false}).isEmpty, isTrue);
  });

  test('女优榜按播放浏览量排无量保持原序', () {
    final persons = [
      const ActressPerson(displayName: '甲', worksCount: 900),
      const ActressPerson(displayName: '乙', worksCount: 100),
      const ActressPerson(displayName: '丙', worksCount: 800),
      const ActressPerson(displayName: '丁', worksCount: 700),
    ];
    final rank = WatchRankData(
      actresses: const [
        WatchActressRank(name: '丙', playCount: 2, browseCount: 3),
        WatchActressRank(name: '甲', playCount: 5),
      ],
    );
    final sorted = sortActressesByWatchRank(persons, rank);
    // 丙甲同量 5 保持原序甲在前，其后无量乙丁原序。
    expect(sorted.map((p) => p.displayName), ['甲', '丙', '乙', '丁']);
    expect(
      sortActressesByWatchRank(persons, WatchRankData()),
      persons,
      reason: '没聚合数据回退每日随机原序',
    );
  });

  test('作品榜有量在前池外进榜无量补位', () {
    FilmRankEntry entry(String code) => FilmRankEntry(
      vodId: 'v-$code',
      code: code,
      title: '池内$code',
      heatLabel: '库内榜单',
      fromLibraryRanking: true,
    );
    final pool = [entry('AAA-001'), entry('BBB-002'), entry('CCC-003')];
    final rank = WatchRankData(
      works: const [
        WatchWorkRank(
          code: 'ZZZ-999',
          title: '池外热门',
          actresses: ['甲'],
          playCount: 4,
          browseCount: 4,
        ),
        WatchWorkRank(code: 'bbb-002', playCount: 3),
      ],
    );
    final top = buildFilmWatchTop(pool, rank, limit: 3);
    expect(top.map((e) => e.code), ['ZZZ-999', 'BBB-002', 'AAA-001']);
    expect(top.first.heatLabel, '播放浏览 8 次');
    expect(top.first.title, '池外热门');
    expect(top[1].vodId, 'v-BBB-002', reason: '池内条目复用库内信息');
    expect(top[1].heatLabel, '播放浏览 3 次');
    expect(
      buildFilmWatchTop(pool, WatchRankData(), limit: 2).map((e) => e.code),
      ['AAA-001', 'BBB-002'],
      reason: '没聚合数据回退每日随机原序',
    );
  });
}
