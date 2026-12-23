import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/app_skin.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/widgets/series_detail/moyi_detail_theme.dart';

double _contrast(Color a, Color b) {
  double lum(Color c) {
    double f(double v) => v <= 0.03928
        ? v / 12.92
        : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
  }

  final x = lum(a), y = lum(b);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

void main() {
  tearDown(() => backgroundNotifier.value = const AppBackground(id: 'default'));

  test('三皮肤深浅两档：前景/背景成对对比达 AA', () {
    for (final skin in AppSkin.values) {
      for (final brightness in Brightness.values) {
        final theme = AppTheme.createTheme(brightness, skin: skin);
        final cs = theme.colorScheme;
        final pairs = <(Color, Color, String)>[
          (cs.onSurface, cs.surface, 'onSurface/surface'),
          (cs.onSurface, theme.scaffoldBackgroundColor, 'ink/canvas'),
          (cs.onSurfaceVariant, cs.surface, 'muted/surface'),
          (cs.onPrimary, cs.primary, 'onPrimary/primary'),
          (cs.onSecondary, cs.secondary, 'onSecondary/secondary'),
          (cs.onTertiary, cs.tertiary, 'onTertiary/tertiary'),
          (cs.onPrimaryContainer, cs.primaryContainer, 'primaryContainer'),
          (
            cs.onSecondaryContainer,
            cs.secondaryContainer,
            'secondaryContainer',
          ),
        ];
        for (final (fg, bg, name) in pairs) {
          expect(
            _contrast(fg, bg),
            greaterThanOrEqualTo(4.5),
            reason: '$skin $brightness $name $fg on $bg',
          );
        }
        // 默认字色/图标色恒跟 ink，不漏框架默认黑白。
        expect(theme.textTheme.bodyMedium?.color, cs.onSurface);
        expect(theme.iconTheme.color, cs.onSurface);
      }
    }
  });

  test('普通背景预设按自身亮度定字面，切外观不深字压深底', () {
    // 深色预设 + 浅色外观：整套切深色字面。
    final charcoal = AppTheme.createTheme(
      Brightness.light,
      background: AppBackground.decode('charcoal', null),
    );
    expect(charcoal.colorScheme.brightness, Brightness.dark);
    expect(
      _contrast(
        charcoal.colorScheme.onSurface,
        charcoal.scaffoldBackgroundColor,
      ),
      greaterThanOrEqualTo(4.5),
    );
    // 浅色预设 + 深色外观：整套切浅色字面。
    final warm = AppTheme.createTheme(
      Brightness.dark,
      background: AppBackground.decode('warm', null),
    );
    expect(warm.colorScheme.brightness, Brightness.light);
    expect(
      _contrast(warm.colorScheme.onSurface, warm.scaffoldBackgroundColor),
      greaterThanOrEqualTo(4.5),
    );
  });

  test('整套色板容器/辅色不混皮肤色', () {
    for (final preset in backgroundPresets.where((p) => p.palette != null)) {
      final pal = preset.palette!;
      final theme = AppTheme.createTheme(
        Brightness.light,
        background: AppBackground(id: preset.id),
      );
      final cs = theme.colorScheme;
      expect(cs.secondary, pal.selected, reason: preset.name);
      expect(cs.tertiary, pal.accent, reason: preset.name);
      expect(cs.primaryContainer, pal.surfaceHigh, reason: preset.name);
      expect(cs.onPrimaryContainer, pal.ink, reason: preset.name);
      expect(
        _contrast(cs.onSecondary, cs.secondary),
        greaterThanOrEqualTo(4.5),
        reason: preset.name,
      );
    }
  });

  testWidgets('深紫渐变页容器内统一深色字面（浅色外观也不深字压深底）', (
    tester,
  ) async {
    late ThemeData inner;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.createTheme(Brightness.light),
        home: MoyiPageBackground(
          child: Builder(
            builder: (context) {
              inner = Theme.of(context);
              return const Text('正文');
            },
          ),
        ),
      ),
    );
    expect(inner.brightness, Brightness.dark);
    expect(inner.colorScheme.onSurface, Colors.white);
    expect(
      _contrast(inner.colorScheme.onSurface, inner.colorScheme.surface),
      greaterThanOrEqualTo(4.5),
    );
    final style = DefaultTextStyle.of(
      tester.element(find.text('正文')),
    ).style;
    expect(style.color, Colors.white);
  });
}
