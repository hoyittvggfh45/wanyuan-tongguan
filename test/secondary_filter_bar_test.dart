import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/widgets/home/secondary_filter_bar.dart';

void main() {
  group('二级筛选统一条纯逻辑', () {
    test('字母按番号或标题首字命中，0-9 认数字', () {
      expect(
        secondaryLetterMatches(title: '某标题', code: 'SSIS-001', letter: 'S'),
        isTrue,
      );
      expect(
        secondaryLetterMatches(title: 'abc', code: '', letter: 'A'),
        isTrue,
      );
      expect(
        secondaryLetterMatches(title: '中文标题', code: '', letter: 'A'),
        isFalse,
      );
      expect(
        secondaryLetterMatches(title: '中文', code: '123ABC', letter: '0-9'),
        isTrue,
      );
      expect(
        secondaryLetterMatches(title: '中文', code: 'ABC', letter: ''),
        isTrue,
      );
    });

    test('排序最新按备注日期倒序、无日期接后，标题升序稳定', () {
      final items = [
        (title: 'b片', remark: '2026-01-02'),
        (title: 'a片', remark: ''),
        (title: 'c片', remark: '2026-12-01 更新'),
      ];
      final latest = secondarySorted(
        items,
        'latest',
        titleOf: (e) => e.title,
        remarkOf: (e) => e.remark,
      );
      expect([for (final e in latest) e.title], ['c片', 'b片', 'a片']);
      final byTitle = secondarySorted(items, 'title', titleOf: (e) => e.title);
      expect([for (final e in byTitle) e.title], ['a片', 'b片', 'c片']);
      expect(secondarySorted(items, '', titleOf: (e) => e.title), items);
    });

    testWidgets('四行版式：维度名在左、胶囊可点选', (tester) async {
      var picked = '';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SecondaryFilterBar(
              groups: [
                SecondaryFilterGroup(
                  label: '标签',
                  options: const [
                    (value: '', name: '全部'),
                    (value: 'x', name: '站立后入'),
                  ],
                  selected: '',
                  onPick: (v) => picked = v,
                ),
                SecondaryFilterGroup(
                  label: '排序',
                  options: secondarySortOptions,
                  selected: '',
                  onPick: (_) {},
                ),
                SecondaryFilterGroup(
                  label: '标题/番号',
                  options: secondaryLetterOptions,
                  selected: '',
                  onPick: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.text('标签'), findsOneWidget);
      expect(find.text('排序'), findsOneWidget);
      expect(find.text('标题/番号'), findsOneWidget);
      expect(find.text('最新'), findsOneWidget);
      expect(find.text('0-9'), findsOneWidget);
      await tester.tap(find.text('站立后入'));
      expect(picked, 'x');
    });

    testWidgets('中间收起/展开：收起藏行摆已选摘要，展开已选不丢', (tester) async {
      var tag = 'x';
      var sort = 'latest';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => SecondaryFilterBar(
                groups: [
                  SecondaryFilterGroup(
                    label: '标签',
                    options: const [
                      (value: '', name: '全部'),
                      (value: 'x', name: '站立后入'),
                    ],
                    selected: tag,
                    onPick: (v) => setState(() => tag = v),
                  ),
                  SecondaryFilterGroup(
                    label: '排序',
                    options: secondarySortOptions,
                    selected: sort,
                    onPick: (v) => setState(() => sort = v),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      // 收起钮在筛选区中间（水平居中）。
      final toggle = find.byKey(
        const ValueKey('secondary-filter-collapse-toggle'),
      );
      expect(toggle, findsOneWidget);
      expect(find.text('收起筛选'), findsOneWidget);
      final center = tester.getCenter(toggle);
      expect(center.dx, closeTo(400, 1));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      // 行藏起来、已选摘要摆出来、已选值本身没被清。
      expect(find.text('站立后入'), findsNothing);
      expect(find.textContaining('已选：标签 站立后入 · 排序 最新'), findsOneWidget);
      expect(find.text('展开筛选'), findsOneWidget);
      expect(tag, 'x');
      expect(sort, 'latest');
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('收起筛选'), findsOneWidget);
      final chip = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey('secondary-标签-x')),
      );
      expect(chip.selected, isTrue);
    });
  });
}
