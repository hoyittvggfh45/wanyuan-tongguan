// MissAV 分类框架（2026-11-29 自火蚁合并批搬入）纯逻辑测试：
// - 分类集与包内 missav 蜘蛛 CATS 逐项全等（34 项原序）；
// - 库分类名 → 框架的模糊匹配（精确/包含/数字后缀/汉字
//   相似度 + 马赛克护栏 + 素人别名），未命中不硬塞；
// - 映射组装：母库实测 facets 进、命中 92,317 部出
//   （与火蚁侧同一份母库、同一口径，覆盖数必须同数）；
// - 名单页四种筛人语义划分。
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/missav_categories.dart';

void main() {
  group('分类集（与蜘蛛 CATS 全等）', () {
    test('34 项、tid 原序与名称', () {
      expect(kMissavCategories.length, 34);
      expect(kMissavCategories.map((c) => c.tid).toList(), [
        'chinese-subtitle',
        'new',
        'release',
        'uncensored-leak',
        'actresses',
        'actresses/ranking',
        'genres',
        'makers',
        'genres/VR',
        'today-hot',
        'weekly-hot',
        'monthly-hot',
        'siro',
        'luxu',
        'gana',
        'maan',
        'scute',
        'ara',
        'fc2',
        'heyzo',
        'tokyohot',
        '1pondo',
        'caribbeancom',
        'caribbeancompr',
        '10musume',
        'pacopacomama',
        'gachinco',
        'xxxav',
        'marriedslash',
        'naughty4610',
        'naughty0930',
        'madou',
        'twav',
        'furuke',
      ]);
      expect(kMissavCategories.first.name, '中文字幕');
      expect(kMissavCategories[3].name, '无码流出');
    });

    test('分类行：框架原序、id 带 missav: 前缀、名字不带计数', () {
      // 2026-11-30 10:56 用户澄清口径：分类行只删「女优一
      // 览」「女优排行」两个（女优名单已三家合并、单列一
      // 排是重复入口），其余分类（类型/发行商/VR/热门等）
      // 恢复显示；分类定义全集 kMissavCategories 不动。
      final row = missavCategoryRow();
      final expected = [
        for (final c in kMissavCategories)
          if (!kMissavRowExcludedTids.contains(c.tid)) c,
      ];
      expect(row.length, expected.length);
      expect(row.length, kMissavCategories.length - 2);
      for (var i = 0; i < row.length; i++) {
        expect(row[i].id, 'missav:${expected[i].tid}');
        expect(row[i].name, expected[i].name);
        expect(row[i].name, isNot(contains('·')), reason: row[i].name);
      }
      final names = row.map((c) => c.name).toSet();
      expect(names, isNot(contains('女优一览')));
      expect(names, isNot(contains('女优排行')));
      expect(names, containsAll(['类型', '发行商', 'VR', '今日热门']));
      expect(names, isNot(contains('国产原创')));
      expect(names, isNot(contains('有码')));
    });
  });

  group('名称模糊匹配（missavTidForDbName）', () {
    test('精确命中：显示名与 slug', () {
      expect(missavTidForDbName('中文字幕'), 'chinese-subtitle');
      expect(missavTidForDbName('FC2'), 'fc2');
      expect(missavTidForDbName('gana'), 'gana');
      expect(missavTidForDbName('东京热'), 'tokyohot');
    });

    test('包含命中：无码→无码流出、VR视频区→VR、fc2ppv→fc2', () {
      expect(missavTidForDbName('无码'), 'uncensored-leak');
      expect(missavTidForDbName('VR视频区'), 'genres/VR');
      expect(missavTidForDbName('fc2ppv'), 'fc2');
    });

    test('素人别名：素人有码系列→SIRO', () {
      expect(missavTidForDbName('素人有码系列'), 'siro');
      expect(missavTidForDbName('素人'), 'siro');
    });

    test('数字后缀命中：h4610/h0930/c0930', () {
      expect(missavTidForDbName('h4610'), 'naughty4610');
      expect(missavTidForDbName('h0930'), 'naughty0930');
      expect(missavTidForDbName('c0930'), 'naughty0930');
    });

    test('汉字相似度命中：高清中字字幕→中文字幕、熟女人妻→人妻斩', () {
      expect(missavTidForDbName('高清中字字幕'), 'chinese-subtitle');
      expect(missavTidForDbName('熟女人妻'), 'marriedslash');
    });

    test('马赛克护栏：带码的绝不配到无码流出', () {
      expect(missavTidForDbName('有码'), isNull);
      expect(missavTidForDbName('日本有码'), isNull);
      expect(missavTidForDbName('中文有码'), isNull);
      expect(missavTidForDbName('亚洲有码原创'), isNull);
    });

    test('拉丁名不走相似度：ssis/lsp/magnet 不乱配', () {
      expect(missavTidForDbName('ssis'), isNull);
      expect(missavTidForDbName('lsp'), isNull);
      expect(missavTidForDbName('magnet'), isNull);
      expect(missavTidForDbName('mium'), isNull);
    });

    test('未命中不硬塞：国产/4K/动漫/欧美无码/中文无码', () {
      for (final name in [
        '国产原创',
        '国产',
        '4K',
        '动漫',
        '三级',
        '欧美',
        '其他',
        '欧美无码',
        '亚洲无码原创',
        '中文无码',
      ]) {
        expect(missavTidForDbName(name), isNull, reason: name);
      }
    });
  });

  group('映射组装（buildMissavMapping）', () {
    test('主分类与厂牌分开归位、未命中清单分开记', () {
      final mapping = buildMissavMapping(
        mains: const [
          (name: '无码', count: 86936),
          (name: '国产原创', count: 57180),
          (name: '', count: 18676),
          (name: '高清中字字幕', count: 4539),
        ],
        brands: const [
          (brand: 'gana', count: 2125),
          (brand: 'ssis', count: 1920),
          (brand: 'h4610', count: 1837),
        ],
      );
      expect(mapping.mainsFor('uncensored-leak'), ['无码']);
      expect(mapping.mainsFor('chinese-subtitle'), ['高清中字字幕']);
      expect(mapping.brandsFor('gana'), ['gana']);
      expect(mapping.brandsFor('naughty4610'), ['h4610']);
      expect(mapping.unmatchedMains.map((r) => r.name), ['国产原创']);
      expect(mapping.unmatchedBrands.map((r) => r.brand), ['ssis']);
      expect(mapping.hasLocal('gana'), isTrue);
      expect(mapping.hasLocal('today-hot'), isFalse);
    });

    test('母库实测口径：五项主分类命中合计 92,317 部（18.0%）', () {
      // 母库（双边共用合并库）主分类 facets 实测值，与火蚁
      // 侧同一份数据同一口径：命中数必须同数。
      final mapping = buildMissavMapping(
        mains: const [
          (name: '无码', count: 86936),
          (name: '高清中字字幕', count: 4539),
          (name: 'VR视频区', count: 438),
          (name: '素人有码系列', count: 395),
          (name: '熟女人妻', count: 9),
          (name: '有码', count: 251867),
          (name: '国产原创', count: 57180),
        ],
        brands: const [
          (brand: 'fc2', count: 25129),
          (brand: 'gana', count: 2125),
        ],
      );
      var hit = 0;
      for (final entry in mapping.mainsByTid.entries) {
        for (final name in entry.value) {
          hit += switch (name) {
            '无码' => 86936,
            '高清中字字幕' => 4539,
            'VR视频区' => 438,
            '素人有码系列' => 395,
            '熟女人妻' => 9,
            _ => 0,
          };
        }
      }
      expect(hit, 92317);
      expect(mapping.mainsFor('uncensored-leak'), ['无码']);
      expect(mapping.mainsFor('genres/VR'), ['VR视频区']);
      expect(mapping.mainsFor('siro'), ['素人有码系列']);
      expect(mapping.mainsFor('marriedslash'), ['熟女人妻']);
      expect(mapping.brandsFor('fc2'), ['fc2']);
      expect(mapping.brandsFor('gana'), ['gana']);
      // 有码（带码护栏）与国产原创不硬塞。
      expect(
        mapping.unmatchedMains.map((r) => r.name),
        containsAll(['有码', '国产原创']),
      );
    });
  });

  group('厂商证据（missavMakerEvidence）', () {
    test('日期码厂商：一本道/Caribbeancom/东京热标题证据齐', () {
      // 2026-12-21 用户截图：一本道/Caribbeancom 分类整页
      // 空。yk90 实查库里有（标题/番号命中 1173/1711 部，
      // 素人桶关联 539/1029 部），只是主分类与厂牌 facets
      // 映射不上——证据必须带标题关键词本地才取得出来。
      expect(
        missavMakerEvidence('1pondo').titleKeywords,
        containsAll(['一本道', '1pondo']),
      );
      expect(
        missavMakerEvidence('1pondo').brands,
        containsAll(['1pondo', 'pondo']),
      );
      expect(
        missavMakerEvidence('caribbeancom').titleKeywords,
        contains('caribbeancom'),
      );
      expect(
        missavMakerEvidence('tokyohot').titleKeywords,
        containsAll(['东京热', 'tokyohot']),
      );
      // Caribbeancompr 独立成类，只认自己的证据。
      expect(missavMakerEvidence('caribbeancompr').titleKeywords, [
        'caribbeancompr',
      ]);
      // 非厂商类无证据，不硬塞。
      expect(missavMakerEvidence('chinese-subtitle').titleKeywords, isEmpty);
      expect(missavMakerEvidence('today-hot').brands, isEmpty);
    });
  });

  group('名单页筛人语义（missavPersonsSemanticsOf）', () {
    test('四种语义划分', () {
      expect(
        missavPersonsSemanticsOf('actresses'),
        MissavPersonsSemantics.roster,
      );
      expect(
        missavPersonsSemanticsOf('actresses/ranking'),
        MissavPersonsSemantics.ranking,
      );
      expect(
        missavPersonsSemanticsOf('today-hot'),
        MissavPersonsSemantics.ranking,
      );
      expect(
        missavPersonsSemanticsOf('weekly-hot'),
        MissavPersonsSemantics.ranking,
      );
      expect(
        missavPersonsSemanticsOf('monthly-hot'),
        MissavPersonsSemantics.ranking,
      );
      expect(missavPersonsSemanticsOf('new'), MissavPersonsSemantics.recent);
      expect(
        missavPersonsSemanticsOf('release'),
        MissavPersonsSemantics.recent,
      );
      expect(
        missavPersonsSemanticsOf('uncensored-leak'),
        MissavPersonsSemantics.content,
      );
      expect(missavPersonsSemanticsOf('fc2'), MissavPersonsSemantics.content);
      expect(
        missavPersonsSemanticsOf('genres'),
        MissavPersonsSemantics.content,
      );
    });
  });

  group('黄色仓库合库分类行（hsckDbCategoryRow）', () {
    test('库里实有 8 类带条数全出、id 为 main:<名>', () {
      final row = hsckDbCategoryRow([
        (name: '有码', count: 248750),
        (name: '日本有码', count: 97345),
        (name: '国产视频', count: 48180),
        (name: '欧美高清', count: 46331),
        (name: '骑兵破解', count: 45122),
        (name: '有码中文字幕', count: 36181),
        (name: '日本无码', count: 21761),
        (name: '无码中文字幕', count: 5112),
        (name: '动漫剧情', count: 260),
      ]);
      expect(row.map((c) => c.id).toList(), [
        for (final name in kHsckDbCategories) 'main:$name',
      ]);
      expect(row.first.name, '日本有码 · 97345');
      expect(row.last.name, '动漫剧情 · 260');
    });

    test('库分类挂载对账：国产不混日本有码、高清不冒充欧美', () {
      // 2026-12-21 用户截图：国产视频里混进东岛影集日本
      // 有码作品（挂载分类「高清」）。
      expect(hsckDbCategoryMatches('国产视频', '国产视频'), isTrue);
      expect(hsckDbCategoryMatches('国产视频', '国产'), isTrue);
      expect(hsckDbCategoryMatches('国产视频', '国产原创'), isTrue);
      expect(hsckDbCategoryMatches('国产视频', '高清'), isFalse);
      expect(hsckDbCategoryMatches('国产视频', '有码'), isFalse);
      expect(hsckDbCategoryMatches('国产视频', '日本有码'), isFalse);
      expect(hsckDbCategoryMatches('国产视频', ''), isFalse);
      // 通用词不做包含式归属：高清≠欧美高清。
      expect(hsckDbCategoryMatches('欧美高清', '高清'), isFalse);
      expect(hsckDbCategoryMatches('欧美高清', '欧美'), isTrue);
      expect(hsckDbCategoryMatches('日本有码', '有码'), isTrue);
      expect(hsckDbCategoryMatches('日本有码', '日本有码 · 高清'), isTrue);
      expect(hsckDbCategoryMatches('日本无码', '有码'), isFalse);
      expect(hsckDbCategoryMatches('有码中文字幕', '中文字幕'), isFalse);
    });

    test('老库没有不摆空类、条数 0 不出', () {
      expect(
        hsckDbCategoryRow([(name: '有码', count: 10), (name: '无码', count: 5)]),
        isEmpty,
      );
      expect(hsckDbCategoryRow([(name: '日本有码', count: 0)]), isEmpty);
    });
  });
}
