import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_models.dart';

void main() {
  group('爱威奶女优分类动态展示', () {
    test('动态芯片：库里有什么摆什么，同名去重一张', () {
      // 日本AV/国产麻豆已在库里归日本女优/国产女优，其余照原名。
      final chips = actressDynamicClassChips(const [
        ActressClassInfo('日本女优', 36346),
        ActressClassInfo('VR女友', 1392),
        ActressClassInfo('国产女优', 1549),
        ActressClassInfo('男优', 258),
        ActressClassInfo('VR女友', 10),
        ActressClassInfo('', 99),
        ActressClassInfo('AI明星', 0),
      ]);
      expect(chips.map((c) => c.name).toList(),
          ['日本女优', '国产女优', 'VR女友', '男优']);
      expect(chips[2].count, 1392);
    });

    test('分类筛人条件按名字集合先行：一人多分类只进集合一次', () {
      final (sql, args) = actressClassNameCondition('r.name', 'VR女友');
      expect(sql, contains('r.name IN (SELECT a9.name FROM actress_class'));
      expect(sql, contains('ac9.class_name = ?'));
      expect(args, ['VR女友']);
    });

    test('名单页动态芯片接线与分类筛选在源码里', () {
      final page =
          File('lib/actress/actress_list_page.dart').readAsStringSync();
      expect(page, contains('actressDynamicClassChips(classes)'));
      expect(page, contains("ValueKey('actress-class-\${cls.name}')"));
      expect(page, contains('className: _className'));
      expect(page, contains('_setPinnedClass'));
      final db = File('lib/actress/actress_database.dart').readAsStringSync();
      expect(db, contains('COUNT(DISTINCT cate_id)'));
      expect(db, contains('actressClassNameCondition'));
    });

    test('男优置顶单选与有码无码作品拆分接线在源码里', () {
      // 2026-12-22 用户截图：搜索索引行男优被动态分类挤到
      // 横滚末尾不见、有码与日本女优两枚同粉、搜厂商转圈、
      // 有码/无码/日本女优作品都一样。
      final page =
          File('lib/actress/actress_list_page.dart').readAsStringSync();
      // 男优/国产女优恒置顶、动态行不重复摆。
      expect(page, contains("_setPinnedClass('男优', ActressSexFilter.male)"));
      expect(page, contains("cls.name != '男优' && cls.name != '国产女优'"));
      // 筛选行单选：选性别清分类、选分类清性别。
      expect(page, contains('_className = \'\';'));
      expect(page, contains('_sex = ActressSexFilter.all;'));
      // 厂商清单 Future 只建一次，不在 builder 里重跑聚合。
      expect(page, contains('final makersFuture = _db.makerFacets();'));
      expect(page, contains('future: makersFuture'));
      expect(page, isNot(contains('future: _db.makerFacets()')));
      // 有码/无码进详情带拆分关键词。
      expect(page, contains('initialWorkKeyword: _sex.workSplitKeyword'));
      final detail =
          File('lib/actress/actress_detail_page.dart').readAsStringSync();
      expect(detail, contains("'有码作品"));
      expect(detail, contains("'无码作品"));
      expect(detail, contains('categoryKeyword:'));
      final db = File('lib/actress/actress_database.dart').readAsStringSync();
      // 厂商清单会话缓存单飞。
      expect(db, contains('_makerFacetsCache'));
      expect(db, contains('_makerFacetsFuture'));
    });
  });
}
