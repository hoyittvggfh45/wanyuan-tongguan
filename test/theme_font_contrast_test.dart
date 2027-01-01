import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/app_skin.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/widgets/home/home_design.dart';
import 'package:fqapp/widgets/home/home_sheet.dart';
import 'package:fqapp/widgets/reader/reader_theme.dart';

/// 2026-12-24 用户截图：听书目录弹层深紫底上章节名是深字、整行看不见，
/// 令「检查所有主题字体 这样的背景怎么看」。本测把全部主题（皮肤×深浅、
/// 背景预设、整套色板、阅读预设、弹层配对）字体对比度钉在 WCAG AA
/// 4.5:1 以上，前景与背景必须成对，不许再出现字被底色吞掉。
double _contrast(Color fg, Color bg) {
  final flat = Color.alphaBlend(fg, bg);
  double lum(Color c) {
    double f(double v) => v <= 0.03928
        ? v / 12.92
        : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
  }

  final x = lum(flat), y = lum(bg);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

void _expectReadable(Color fg, Color bg, String what) {
  expect(_contrast(fg, bg), greaterThanOrEqualTo(4.5), reason: what);
}

void main() {
  tearDown(() {
    backgroundNotifier.value = const AppBackground(id: 'default');
    skinNotifier.value = AppSkin.xianxia;
    einkModeNotifier.value = false;
    oledModeNotifier.value = false;
  });

  test('皮肤×深浅：正文/次级/强调字在画布与卡面上都可读', () {
    for (final skin in AppSkin.values) {
      skinNotifier.value = skin;
      for (final dark in [false, true]) {
        final palette = HomePalette(dark);
        for (final bg in [palette.canvas, palette.surface]) {
          _expectReadable(palette.ink, bg, '$skin dark=$dark ink on $bg');
          _expectReadable(palette.muted, bg, '$skin dark=$dark muted on $bg');
          _expectReadable(
            palette.accentText,
            bg,
            '$skin dark=$dark accentText on $bg',
          );
        }
        _expectReadable(
          palette.searchBarText,
          palette.searchBar,
          '$skin dark=$dark searchBarText',
        );
        _expectReadable(palette.body, palette.canvas, '$skin dark=$dark body');
      }
    }
  });

  test('背景预设×外观：主题字色与画布/弹窗底成对', () {
    for (final preset in backgroundPresets) {
      final bg = AppBackground.decode(preset.id, null);
      for (final brightness in Brightness.values) {
        final theme = AppTheme.createTheme(brightness, background: bg);
        final scaffold = theme.scaffoldBackgroundColor;
        _expectReadable(
          theme.colorScheme.onSurface,
          scaffold,
          '${preset.name} $brightness ink',
        );
        _expectReadable(
          theme.colorScheme.onSurfaceVariant,
          scaffold,
          '${preset.name} $brightness muted',
        );
        _expectReadable(
          theme.listTileTheme.titleTextStyle!.color!,
          theme.bottomSheetTheme.backgroundColor!,
          '${preset.name} $brightness sheet title',
        );
        _expectReadable(
          theme.listTileTheme.subtitleTextStyle!.color!,
          theme.bottomSheetTheme.backgroundColor!,
          '${preset.name} $brightness sheet subtitle',
        );
      }
    }
  });

  test('弹层配对：所有背景下弹层正文/次级/强调字与弹层底成对', () {
    final cases = <(String, AppBackground, HomePalette)>[
      ('默认浅色', const AppBackground(id: 'default'), const HomePalette(false)),
      ('默认深色', const AppBackground(id: 'default'), const HomePalette(true)),
      (
        '墨水屏',
        const AppBackground(id: 'default'),
        const HomePalette(false, eink: true),
      ),
      (
        'OLED',
        const AppBackground(id: 'default'),
        const HomePalette(true, oled: true),
      ),
      for (final preset in backgroundPresets)
        (
          preset.name,
          AppBackground.decode(preset.id, null),
          HomePalette(preset.dark),
        ),
    ];
    for (final (name, bg, palette) in cases) {
      backgroundNotifier.value = bg;
      final sheet = homeSheetColor(palette);
      _expectReadable(homeSheetInk(palette), sheet, '$name sheet ink');
      _expectReadable(homeSheetMuted(palette), sheet, '$name sheet muted');
      _expectReadable(homeSheetAccent(palette), sheet, '$name sheet accent');
    }
  });

  test('阅读预设：正文/次级/强调字在阅读底与面板上都可读', () {
    for (final preset in ReaderThemePreset.values) {
      for (final bg in [preset.backgroundColor, preset.sheetColor]) {
        _expectReadable(preset.textColor, bg, '${preset.label} text on $bg');
        _expectReadable(
          preset.mutedTextColor,
          bg,
          '${preset.label} muted on $bg',
        );
        _expectReadable(preset.accentColor, bg, '${preset.label} accent');
      }
    }
  });

  testWidgets('浅色外观弹层：内容字面切深色，列表行不再深字压深紫底', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.createTheme(Brightness.light),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showHomeSheet<void>(
                  context: context,
                  title: '目录 · 205 章',
                  children: const [
                    ListTile(
                      title: Text('第21章 孤军诱敌'),
                      subtitle: Text('第一卷：默认'),
                    ),
                  ],
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    final titleContext = tester.element(find.text('第21章 孤军诱敌'));
    final theme = Theme.of(titleContext);
    expect(theme.brightness, Brightness.dark);
    final sheet = homeSheetColor(const HomePalette(false));
    _expectReadable(
      theme.listTileTheme.titleTextStyle!.color!,
      sheet,
      'sheet list title',
    );
    _expectReadable(
      theme.listTileTheme.subtitleTextStyle!.color!,
      sheet,
      'sheet list subtitle',
    );
    _expectReadable(
      DefaultTextStyle.of(titleContext).style.color!,
      sheet,
      'sheet default text',
    );
    final header = tester.widget<Text>(find.text('目录 · 205 章'));
    _expectReadable(header.style!.color!, sheet, 'sheet header');
  });

  testWidgets('樱花粉弹层：浅粉底用深梅字，不再白字压浅底', (tester) async {
    final bg = AppBackground.decode('sakura', null);
    backgroundNotifier.value = bg;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.createTheme(Brightness.light, background: bg),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showHomeSheet<void>(
                  context: context,
                  title: '目录 · 205 章',
                  children: const [Text('第21章 孤军诱敌')],
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    final header = tester.widget<Text>(find.text('目录 · 205 章'));
    expect(header.style!.color, bg.palette!.ink);
    final contentContext = tester.element(find.text('第21章 孤军诱敌'));
    expect(Theme.of(contentContext).brightness, Brightness.light);
    _expectReadable(
      DefaultTextStyle.of(contentContext).style.color!,
      bg.palette!.dialog,
      'sakura sheet content',
    );
  });
}
