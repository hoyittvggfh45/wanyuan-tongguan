import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_annual2026_page.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';
import 'package:fqapp/actress/code_meta_section.dart';

void main() {
  test('2026年度榜入口与现有榜单并列在最前', () {
    expect(javRankingTabs.first, '2026年');
    expect(javRankingTabs.length, 9);
  });
  test('子榜条数照JavDB2026真数据', () {
    expect(annual2026WorkSections[0].codes.length, 20);
    expect(annual2026WorkSections[0].codes.first, 'SNOS-334');
    expect(annual2026WorkSections[1].codes.length, 10);
    expect(annual2026WorkSections[2].codes.length, 10);
    expect(annual2026ActressSections[0].names.length, 20);
    expect(annual2026ActressSections[0].names.first, '彩月七緒');
    expect(annual2026ActressSections[1].names.length, 10);
    expect(annual2026ActressSections[2].names.length, 10);
    expect(annual2026Makers.length, 10);
    expect(annual2026Makers.first, 'マドンナ');
    expect(annual2026MonthlyChampions.length, 12);
    expect(annual2026Overview.newFilms, 42776);
  });
  test('榜单封面解析:番号大小写不敏感加厂牌前缀齐全', () {
    const covers = {'SNOS-334': 'https://img.example/snos334.jpg'};
    expect(annualCoverFor(covers, 'snos-334'), covers['SNOS-334']);
    expect(annualCoverFor(covers, 'JUR-615'), '');
    expect(annual2026MakerPrefixes.length, annual2026Makers.length);
    for (final maker in annual2026Makers) {
      expect(annual2026MakerPrefixes[maker], isNotEmpty);
    }
  });
  test('库内封面批量查候选形:小写原形与补形', () {
    expect(dbCodeCandidates('SNOS-334'), contains('snos-334'));
    expect(dbCodeCandidates(''), isEmpty);
  });
  test('双线路组装:播放链接与磁力都要有互不冒充', () {
    final dual = assembleDualLines(
      [
        'https://a.example/1.m3u8',
        'magnet:?xt=urn:btih:AAA',
        'https://a.example/1.m3u8',
        'https://b.example/2.m3u8',
      ],
      [
        'magnet:?xt=urn:btih:AAA',
        'magnet:?xt=urn:btih:BBB',
        'https://c.example/3.m3u8',
      ],
    );
    expect(dual.playUrls.length, 2);
    expect(dual.magnetUrls.length, 2);
    expect(
      dualLineSummary(playCount: 2, magnetCount: 0, settled: true),
      contains('暂未补到磁力'),
    );
    expect(
      dualLineSummary(playCount: 0, magnetCount: 1, settled: true),
      contains('暂未补到播放链接'),
    );
  });
}
