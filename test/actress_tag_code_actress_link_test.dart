// 标签/番号/女优关联验收（2026-12-21 用户令「标签 番号
// 女优都要关联」）：此前本地作品转卡把女优名整段丢掉、
// 取行不带标签，首页类型标签列表与本地流卡片只剩标题+
// 番号。修后一条链带齐：库行标签解析（瘦身 `|` / 完整
// 库 GROUP_CONCAT `,`）→ 本地作品 → 列表卡（番号打头、
// 标签随行、女优名番号行下显示）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_av_style.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/whos_fallback.dart';
import 'package:fqapp/actress/whos_local_library.dart';

void main() {
  test('库行标签解析：两种分隔同拆、去空白去重保序', () {
    expect(filmEntryTags('巨乳|中文字幕|巨乳| '), ['巨乳', '中文字幕']);
    expect(filmEntryTags('巨乳,中文字幕'), ['巨乳', '中文字幕']);
    expect(filmEntryTags(['巨乳', ' 巨乳 ', '']), ['巨乳']);
    expect(filmEntryTags(null), isEmpty);
    expect(filmEntryTags(''), isEmpty);
  });

  test('本地作品转卡：番号打头、标签随行、女优名带上', () {
    final drama = whosLocalToDrama(
      const WhosLocalWork(
        id: 'abcd-001',
        title: '标签作品',
        code: 'ABCD-001',
        actress: '波多野結衣 / 三上悠亚',
        tags: ['巨乳', 'ABCD-001', '中文字幕'],
        playFroms: ['黄色仓库'],
      ),
      source: nvkuSourceId,
    );
    expect(drama.tags.first, 'ABCD-001', reason: '卡片番号提取认 tags.first');
    expect(drama.tags, containsAll(['巨乳', '中文字幕']));
    expect(drama.tags.where((t) => t == 'ABCD-001'), hasLength(1));
    expect(drama.actress, '波多野結衣 / 三上悠亚');
    expect(drama.sourceLabel, isNotEmpty);
  });

  testWidgets('作品卡：番号行下显示关联女优与日期', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 140,
            child: AvWorkCard(
              cover: '',
              title: '标签作品',
              code: 'ABCD-001',
              date: '2026',
              actress: '波多野結衣',
              sourceLabel: '黄色仓库',
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('ABCD-001'), findsWidgets);
    expect(find.text('波多野結衣 · 2026'), findsOneWidget);
    expect(find.text('黄色仓库'), findsOneWidget);
  });

  testWidgets('作品卡：无女优关联不编造、只显日期', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 140,
            child: AvWorkCard(
              cover: '',
              title: '无关联作品',
              code: 'EFGH-002',
              date: '2025',
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('2025'), findsOneWidget);
    expect(find.textContaining('·'), findsNothing);
  });
}
