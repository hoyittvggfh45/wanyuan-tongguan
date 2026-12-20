import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';
import 'package:fqapp/actress/actress_models.dart';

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
}
