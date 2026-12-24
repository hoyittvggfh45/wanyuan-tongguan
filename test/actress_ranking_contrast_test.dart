import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_av_style.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/widgets/series_detail/moyi_detail_theme.dart';

import 'actress_fixtures.dart';

/// 2026-12-25 群反馈「女优榜单里面栏是白底白字的，看不清」：
/// 浅色外观下主题 cardTheme 是白卡、深紫页正文是白字，
/// MoyiPageBackground 的 copyWith 没盖 cardTheme/chipTheme，
/// 画像卡实测白底白字。榜单搜索栏/页签栏/画像卡/名次徽标
/// 全部改前景背景成对，本测在浅色外观与樱花粉下钉对比度。
double _contrast(Color fg, Color bg) {
  final flat = Color.alphaBlend(fg, bg);
  double lum(Color c) {
    double f(double v) =>
        v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
  }

  final x = lum(flat), y = lum(bg);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

void _readable(Color fg, Color bg, String what) {
  expect(_contrast(fg, bg), greaterThanOrEqualTo(4.5), reason: what);
}

void main() {
  tearDown(() {
    backgroundNotifier.value = const AppBackground(id: 'default');
  });

  Future<void> pumpRanking(
    WidgetTester tester, {
    required ThemeData theme,
  }) async {
    final store = LocalStore();
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          backgroundColor: Colors.transparent,
          body: MoyiPageBackground(
            child: JavRankingPage(
              repository: FixtureRepository(),
              store: store,
              database: MemoryActressDatabase(),
              embedded: true,
              personsLoader: () async => [
                const ActressPerson(
                  localId: 1,
                  displayName: '甲',
                  worksCount: 10,
                ),
              ],
              watchRankLoader: () async => throw StateError('offline'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void checkBars(WidgetTester tester, String scene) {
    // 页签栏：选中/未选底与字成对。
    for (var i = 0; i < 2; i++) {
      final chip = tester.widget<ChoiceChip>(
        find.byKey(ValueKey('jav-ranking-tab-$i')),
      );
      final label = chip.label as Text;
      final bg = chip.selected ? chip.selectedColor! : chip.backgroundColor!;
      _readable(label.style!.color!, bg, '$scene tab$i');
    }
    // 搜索栏：填充与正文/提示成对（填充半透明时按压在
    // 页面渐变最亮一档上合成后算）。
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('jav-ranking-search')),
    );
    expect(field.decoration!.filled, isTrue, reason: '$scene search filled');
    final fill = Color.alphaBlend(
      field.decoration!.fillColor!,
      moyiPageGradient.colors.first,
    );
    _readable(field.style!.color!, fill, '$scene search text');
    // 名次徽标：前三金底深字。
    final badge = tester.widget<Text>(find.text('1').first);
    _readable(
      badge.style!.color!,
      const Color(0xFFD4A017),
      '$scene rank badge',
    );
  }

  Future<void> checkProfile(WidgetTester tester, String scene) async {
    await tester.tap(find.byKey(const ValueKey('jav-ranking-tab-7')));
    await tester.pumpAndSettle();
    final card = tester.widget<Card>(find.byType(Card).first);
    expect(card.color, isNotNull, reason: '$scene profile card color');
    final flat = Color.alphaBlend(card.color!, moyiPageGradient.colors.first);
    _readable(AvStyle.text, flat, '$scene profile value');
    _readable(AvStyle.warm, flat, '$scene profile label');
    // 主题层也不许再漏白卡（同类面根源）。
    final theme = Theme.of(tester.element(find.byType(Card).first));
    _readable(
      theme.colorScheme.onSurface,
      theme.cardTheme.color!,
      '$scene theme card',
    );
  }

  testWidgets('浅色外观榜单栏面不再白底白字', (tester) async {
    await pumpRanking(tester, theme: AppTheme.createTheme(Brightness.light));
    checkBars(tester, 'light');
    await checkProfile(tester, 'light');
  });

  testWidgets('樱花粉榜单栏面深梅字配浅粉底', (tester) async {
    final bg = AppBackground.decode('sakura', null);
    backgroundNotifier.value = bg;
    await pumpRanking(
      tester,
      theme: AppTheme.createTheme(Brightness.light, background: bg),
    );
    checkBars(tester, 'sakura');
    await checkProfile(tester, 'sakura');
  });
}
