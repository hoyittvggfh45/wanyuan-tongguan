import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_annual2026_page.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';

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
}
