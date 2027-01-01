// 演员库首页数据库标签/分类分类（2026-12-21 用户截图令
// 「演员库首页根据数据库标签和分类新增这些分类」）：截图
// 分类按现库分类名+标签关键词证据重建摆进首页，证据实
// 有才摆、挂载段同口径对账不混类。
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/missav_categories.dart';

void main() {
  group('数据库首页分类集', () {
    test('截图分类原序，中文字幕框架已有不重复', () {
      expect(kDbHomeCategories.map((c) => c.name).toList(), [
        '成人AI短剧',
        '成人影片',
        '国产精品',
        '无码专区',
        '卡通动漫',
        '伦理三级',
        '巨乳美乳',
        '群交淫乱',
        '欧美性爱',
        '亚洲有码',
        '制服丝袜',
        '国产传媒',
        '角色扮演',
      ]);
      expect(
        missavCategoryRow().map((c) => c.name),
        contains('中文字幕'),
      );
      for (final category in kDbHomeCategories) {
        expect(category.categoryNames, isNotEmpty, reason: category.name);
        expect(dbHomeCategoryOf(category.rowId), same(category));
      }
    });

    test('证据分类实有才摆，空库不摆空类', () {
      expect(dbHomeCategoryRow(const []), isEmpty);
      final row = dbHomeCategoryRow(const [
        (name: '国产视频', count: 47666),
        (name: '动漫', count: 11114),
        (name: '丝袜', count: 4883),
        (name: '国产精品', count: 0),
      ]);
      expect(row.map((c) => c.id).toList(), [
        'dbcat:国产精品',
        'dbcat:卡通动漫',
        'dbcat:制服丝袜',
      ]);
      // 只带名字不带计数（并集条数不拿聚合相加冒充）。
      for (final cat in row) {
        expect(cat.name, isNot(contains('·')), reason: cat.name);
      }
    });

    test('标签证据随分类带出供本地取数', () {
      expect(dbHomeCategoryOf('dbcat:巨乳美乳')!.tagKeywords,
          containsAll(['巨乳', '美乳']));
      expect(dbHomeCategoryOf('dbcat:角色扮演')!.tagKeywords,
          contains('角色扮演'));
      expect(dbHomeCategoryOf('dbcat:不存在'), isNull);
    });

    test('成人AI短剧：库里有AI成人短剧主分类才摆，严格按主分类筛', () {
      // 旧库无该主分类：入口隐藏，不摆空类。
      expect(
        dbHomeCategoryRow(const [(name: '日本有码', count: 100)])
            .map((c) => c.id),
        isNot(contains('dbcat:成人AI短剧')),
      );
      // 91三级合并后的库：入口置首摆出。
      final row = dbHomeCategoryRow(const [
        (name: '日本有码', count: 100),
        (name: 'AI成人短剧', count: 2621),
        (name: 'AI漫剧', count: 146),
      ]);
      expect(row.first.id, 'dbcat:成人AI短剧');
      expect(row.first.name, '成人AI短剧');
      // 筛选口径：只认主分类 AI成人短剧，不带标签扩围，
      // AI漫剧不混进来。
      final cat = dbHomeCategoryOf('dbcat:成人AI短剧')!;
      expect(cat.categoryNames, ['AI成人短剧']);
      expect(cat.tagKeywords, isEmpty);
      expect(hsckDbCategoryMatches('成人AI短剧', 'AI成人短剧'), isTrue);
      expect(hsckDbCategoryMatches('成人AI短剧', 'AI漫剧'), isFalse);
    });

    test('挂载段对账认数据库分类证据名，不混类', () {
      expect(hsckDbCategoryMatches('国产精品', '国产视频'), isTrue);
      expect(hsckDbCategoryMatches('国产精品', '日本有码'), isFalse);
      expect(hsckDbCategoryMatches('卡通动漫', '动漫'), isTrue);
      expect(hsckDbCategoryMatches('制服丝袜', '高清'), isFalse);
      // 黄色仓库原口径不变。
      expect(hsckDbCategoryMatches('国产视频', '国产'), isTrue);
      expect(hsckDbCategoryMatches('国产视频', '高清'), isFalse);
    });
  });
}
