import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/nonvideo_play.dart';

void main() {
  group('readingKindForCategoryItem', () {
    test('漫画分类条目进漫画', () {
      expect(
        readingKindForCategoryItem(categoryName: '漫画', title: '某作品'),
        'comic',
      );
      expect(
        readingKindForCategoryItem(categoryName: '成人漫画', title: 'x'),
        'comic',
      );
    });

    test('标题页数标记是图集（用户实证例）', () {
      expect(
        readingKindForCategoryItem(title: '[LINDA] 舞ing(125p)'),
        'comic',
      );
      expect(readingKindForCategoryItem(title: '写真集', remark: '共88张'), 'comic');
    });

    test('小说/听书分类', () {
      expect(readingKindForCategoryItem(categoryName: '小说'), 'novel');
      expect(readingKindForCategoryItem(categoryName: '有声小说'), 'novel');
      expect(readingKindForCategoryItem(categoryName: '听书'), 'audio');
    });

    test('视频分类不误判', () {
      expect(
        readingKindForCategoryItem(categoryName: '国产三级片', title: '艳战'),
        isNull,
      );
      expect(
        readingKindForCategoryItem(categoryName: 'AI漫剧', title: '漫剧第1集'),
        isNull,
      );
      expect(
        readingKindForCategoryItem(categoryName: '动漫', title: '某番剧'),
        isNull,
      );
    });
  });

  group('readingKindForOpen', () {
    test('小说区混合源条目进小说阅读不进播放器', () {
      // 2026-12-20 录屏：小说区 8k 小说分类点军校生活进影视
      // 详情播放器。区形态最强，整站混合判不出也不落视频。
      expect(
        readingKindForOpen(
          preferReadingKind: 'novel',
          engineReadingKind: null,
          categoryName: '小说',
          title: '军校生活',
        ),
        'novel',
      );
      expect(
        readingKindForOpen(preferReadingKind: 'comic', title: '某漫画'),
        'comic',
      );
    });

    test('无区信号时整站与分类判定不变', () {
      expect(readingKindForOpen(engineReadingKind: 'audio'), 'audio');
      expect(
        readingKindForOpen(categoryName: '小说·不偷恋情', title: 'x'),
        'novel',
      );
      expect(
        readingKindForOpen(categoryName: '视频·最近更新', title: 'x'),
        isNull,
      );
      expect(readingKindForOpen(preferReadingKind: 'video'), isNull);
    });
  });
}
