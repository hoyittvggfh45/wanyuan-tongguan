import 'dart:math' show pow;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';

import 'app_skin.dart';

/// Persisted theme-mode preference key: 'theme_mode' = 'light'|'dark'|'system'.
/// 墨水屏是第四种外观，单独存 [einkModeKey]。
const themeModeKey = 'theme_mode';

/// Brand seed color for the whole app (also used by the player slider and
/// the detail page's accent text). 凡人修仙传主题：金 0xFF9C7C1C。
const appSeedColor = Color(0xFF9C7C1C);

/// Global theme-mode notifier; the settings page writes it, MaterialApp
/// rebuilds with the new mode.
final ValueNotifier<ThemeMode> themeModeNotifier = ValueNotifier(
  ThemeMode.system,
);

/// Persisted e-ink mode key: 'eink_mode' = bool.
/// #15/#9：墨水屏模式（设置 → 外观 → 主题模式的第四项）。开启时全应用
/// 纯黑白、无毛玻璃、无过渡动画，避免墨水屏量化灰阶 / 残影。切回其它
/// 主题即恢复。
const einkModeKey = 'eink_mode';

/// Global e-ink mode notifier; the settings page writes it, MaterialApp
/// rebuilds with the e-ink theme.
final ValueNotifier<bool> einkModeNotifier = ValueNotifier(false);

/// Persisted OLED pure-black key: 'oled_mode' = bool.
/// OLED 模式：大面积底色用纯黑省电；卡片 / 弹层等交互表面保持近黑 + 描边，
/// 避免纯黑把文字、图标和纯黑海报一起吞掉。只在深色外观下生效（跟随系统
/// 时看系统亮度），与墨水屏互斥。
const oledModeKey = 'oled_mode';

/// Global OLED mode notifier; the settings page writes it, MaterialApp
/// rebuilds with the pure-black palette.
final ValueNotifier<bool> oledModeNotifier = ValueNotifier(false);

/// Persisted background theme key: 'app_background' = preset id or 'custom'.
/// 'default' means follow the theme canvas (current behavior, no override).
const backgroundKey = 'app_background';

/// Persisted custom background image path key: 'app_background_image'.
/// Only used when [backgroundKey] is 'custom'; the picked image is copied
/// into the app documents dir so it survives gallery deletion.
const backgroundImageKey = 'app_background_image';

/// A background theme: a preset color, a custom image, or default.
/// Eink mode ignores it (pure black/white is a hardware constraint).
class AppBackground {
  const AppBackground({required this.id, this.imagePath});

  final String id;
  final String? imagePath;

  bool get isDefault => id == 'default';

  bool get isImage =>
      id == 'custom' && imagePath != null && imagePath!.isNotEmpty;

  Color? get presetColor {
    for (final preset in backgroundPresets) {
      if (preset.id == id) return preset.color;
    }
    return null;
  }

  /// 整套色板（紫红 / 中国红两档才有）：不只换画布，卡片、弹窗、
  /// 底栏、文字、选中态一起换，免得红底上压旧紫卡 / 米色弹窗。
  BackgroundThemePalette? get palette {
    for (final preset in backgroundPresets) {
      if (preset.id == id) return preset.palette;
    }
    return null;
  }

  static AppBackground decode(String? id, String? imagePath) {
    if (id == 'custom' && imagePath != null && imagePath.isNotEmpty) {
      return AppBackground(id: 'custom', imagePath: imagePath);
    }
    if (id != null && backgroundPresets.any((preset) => preset.id == id)) {
      return AppBackground(id: id);
    }
    return const AppBackground(id: 'default');
  }
}

/// A preset background color. [dark] marks presets meant for dark
/// appearance; the settings sheet only offers presets matching the current
/// brightness so a light color never lands under light-mode text.
class BackgroundPreset {
  const BackgroundPreset({
    required this.id,
    required this.name,
    required this.color,
    required this.dark,
    this.palette,
  });

  final String id;
  final String name;
  final Color color;
  final bool dark;

  /// 非空 = 整套主题色板（紫红 / 中国红）：画布、渐变、卡片、弹窗、
  /// 底栏、文字与选中态全走色板，且不按当前亮度过滤（浅色外观下选了
  /// 也整套切深色字面，保证字体不被底色吞掉）。
  final BackgroundThemePalette? palette;
}

/// 整套背景主题色板。取值纪律：正文白字、次级字浅粉/浅杏、金色强调，
/// 在画布最亮一档（渐变顶）上对比度仍 ≥4.5:1（WCAG AA），单测钉住。
class BackgroundThemePalette {
  const BackgroundThemePalette({
    required this.canvas,
    required this.gradientTop,
    required this.gradientMid,
    required this.gradientBottom,
    required this.dialog,
    required this.surface,
    required this.surfaceHigh,
    required this.cardBorder,
    required this.ink,
    required this.muted,
    required this.accent,
    required this.onAccent,
    required this.selected,
    this.dark = true,
    this.gradientColors,
    this.animated = false,
  });

  final Color canvas;
  final Color gradientTop;
  final Color gradientMid;
  final Color gradientBottom;

  /// 弹窗 / 底部弹层 / 菜单底：比画布亮一档，与页面分得开。
  final Color dialog;
  final Color surface;
  final Color surfaceHigh;
  final Color cardBorder;
  final Color ink;
  final Color muted;

  /// 强调 / 选中：金，在红底上与白字、红底都分得开。
  final Color accent;
  final Color onAccent;
  final Color selected;

  /// 深色字面（白字）还是浅色字面（深字，樱花粉）。
  final bool dark;

  /// 七彩等多色渐变档的整条色带；null 走三段渐变。
  final List<Color>? gradientColors;

  /// 七彩琉璃：虹彩流光缓慢流动动画（低功耗、后台停、设置可关）。
  final bool animated;

  LinearGradient get pageGradient => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: gradientColors ?? [gradientTop, gradientMid, gradientBottom],
    stops: gradientColors == null ? const [0.0, 0.55, 1.0] : null,
  );
}

/// 当前生效的整套色板（没选整套主题时为 null）。墨水屏调用方自理。
BackgroundThemePalette? activeBackgroundPalette() =>
    backgroundNotifier.value.palette;

/// 背景动效开关（七彩琉璃流光）：默认开，设置里可关，关了退静态渐变。
const backgroundAnimationKey = 'app_background_animation';
final ValueNotifier<bool> backgroundAnimationNotifier = ValueNotifier(true);

const backgroundPresets = <BackgroundPreset>[
  BackgroundPreset(
    id: 'warm',
    name: '暖纸',
    color: Color(0xFFFCFAF7),
    dark: false,
  ),
  BackgroundPreset(
    id: 'cream',
    name: '米白',
    color: Color(0xFFF6F6F6),
    dark: false,
  ),
  BackgroundPreset(
    id: 'green',
    name: '浅绿',
    color: Color(0xFFEAF3EC),
    dark: false,
  ),
  BackgroundPreset(
    id: 'blue',
    name: '浅蓝',
    color: Color(0xFFEAF1F8),
    dark: false,
  ),
  BackgroundPreset(
    id: 'pink',
    name: '浅粉',
    color: Color(0xFFF9ECEC),
    dark: false,
  ),
  BackgroundPreset(
    id: 'charcoal',
    name: '炭黑',
    color: Color(0xFF1A1A1C),
    dark: true,
  ),
  BackgroundPreset(
    id: 'navy',
    name: '深蓝',
    color: Color(0xFF1B2233),
    dark: true,
  ),
  BackgroundPreset(
    id: 'plum',
    name: '深紫',
    color: Color(0xFF2A1E2E),
    dark: true,
  ),
  // 紫红：深紫红画布 + 亮一档紫红弹窗 + 白字/浅粉次级字 + 金强调。
  BackgroundPreset(
    id: 'magenta',
    name: '紫红',
    color: Color(0xFF3A0A2C),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF3A0A2C),
      gradientTop: Color(0xFF5C103F),
      gradientMid: Color(0xFF3A0A2C),
      gradientBottom: Color(0xFF22061C),
      dialog: Color(0xFF4A1236),
      surface: Color(0xFF471233),
      surfaceHigh: Color(0xFF5A1A42),
      cardBorder: Color(0xFFFF8FBE),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFF6D9E8),
      accent: Color(0xFFFFD166),
      onAccent: Color(0xFF3A0A2C),
      selected: Color(0xFFFF8FBE),
    ),
  ),
  // 中国红：深红画布（渐变顶带中国红 #B01A08 一系）+ 亮一档红弹窗 +
  // 白字/浅杏次级字 + 金黄强调（国旗黄）。纯 #DE2910 作大底白字只有
  // 约 4.7:1 且刺眼，整套压深一档保可读，红味不丢。
  BackgroundPreset(
    id: 'china_red',
    name: '中国红',
    color: Color(0xFF7A0E04),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF7A0E04),
      gradientTop: Color(0xFFB01A08),
      gradientMid: Color(0xFF7A0E04),
      gradientBottom: Color(0xFF4A0802),
      dialog: Color(0xFF8A1206),
      surface: Color(0xFF861206),
      surfaceHigh: Color(0xFF9E1C0A),
      cardBorder: Color(0xFFFFC53D),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFFFE7D9),
      accent: Color(0xFFFFD166),
      onAccent: Color(0xFF4A0802),
      selected: Color(0xFFFFC53D),
    ),
  ),
  // 全红：比中国红更亮更满的红，白字/浅杏字 + 浅金强调。
  BackgroundPreset(
    id: 'full_red',
    name: '全红',
    color: Color(0xFFA81206),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFFA81206),
      gradientTop: Color(0xFFC41E0B),
      gradientMid: Color(0xFFA81206),
      gradientBottom: Color(0xFF6E0B03),
      dialog: Color(0xFFB81608),
      surface: Color(0xFFB21607),
      surfaceHigh: Color(0xFFC92512),
      cardBorder: Color(0xFFFFE08A),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFFFE7D9),
      accent: Color(0xFFFFE08A),
      onAccent: Color(0xFF6E0B03),
      selected: Color(0xFFFFE08A),
    ),
  ),
  // 深海蓝：深海蓝画布 + 青蓝强调。
  BackgroundPreset(
    id: 'deep_sea',
    name: '深海蓝',
    color: Color(0xFF06283D),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF06283D),
      gradientTop: Color(0xFF0B3D5C),
      gradientMid: Color(0xFF06283D),
      gradientBottom: Color(0xFF031826),
      dialog: Color(0xFF0A3550),
      surface: Color(0xFF09304A),
      surfaceHigh: Color(0xFF0E4568),
      cardBorder: Color(0xFF7FE3F2),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFD6EEF8),
      accent: Color(0xFF7FE3F2),
      onAccent: Color(0xFF031826),
      selected: Color(0xFF7FE3F2),
    ),
  ),
  // 翡翠绿：翡翠深绿画布 + 金强调。
  BackgroundPreset(
    id: 'jade',
    name: '翡翠绿',
    color: Color(0xFF06382B),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF06382B),
      gradientTop: Color(0xFF0B5440),
      gradientMid: Color(0xFF06382B),
      gradientBottom: Color(0xFF03231A),
      dialog: Color(0xFF084636),
      surface: Color(0xFF074032),
      surfaceHigh: Color(0xFF0D5C47),
      cardBorder: Color(0xFF5EEAD4),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFD8F3E6),
      accent: Color(0xFFFFD166),
      onAccent: Color(0xFF03231A),
      selected: Color(0xFF5EEAD4),
    ),
  ),
  // 鎏金黑：近黑画布 + 鎏金描边/强调 + 暖白字。
  BackgroundPreset(
    id: 'gilt_black',
    name: '鎏金黑',
    color: Color(0xFF0A0A0A),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF0A0A0A),
      gradientTop: Color(0xFF1C1A14),
      gradientMid: Color(0xFF0A0A0A),
      gradientBottom: Color(0xFF000000),
      dialog: Color(0xFF171510),
      surface: Color(0xFF14120E),
      surfaceHigh: Color(0xFF221E16),
      cardBorder: Color(0xFFD4AF37),
      ink: Color(0xFFFFF8E6),
      muted: Color(0xFFE8DCC0),
      accent: Color(0xFFD4AF37),
      onAccent: Color(0xFF0A0A0A),
      selected: Color(0xFFD4AF37),
    ),
  ),
  // 樱花粉：浅粉画布 + 深梅字（浅色字面，字体不被粉底吞）。
  BackgroundPreset(
    id: 'sakura',
    name: '樱花粉',
    color: Color(0xFFFDE7EF),
    dark: false,
    palette: BackgroundThemePalette(
      canvas: Color(0xFFFDE7EF),
      gradientTop: Color(0xFFFBD3E2),
      gradientMid: Color(0xFFFDE7EF),
      gradientBottom: Color(0xFFFCEFF4),
      dialog: Color(0xFFFFF0F5),
      surface: Color(0xFFFFFFFF),
      surfaceHigh: Color(0xFFFBE3ED),
      cardBorder: Color(0xFFD81B60),
      ink: Color(0xFF4A1226),
      muted: Color(0xFF7A334D),
      accent: Color(0xFFA4134E),
      onAccent: Color(0xFFFFFFFF),
      selected: Color(0xFFA4134E),
      dark: false,
    ),
  ),
  // 七彩：压深的多色色带渐变 + 白字（每段白字对比 ≥6.2:1）+ 金强调，
  // 弹窗用深靛底承字，不让文字直接压在亮色带上。
  BackgroundPreset(
    id: 'rainbow',
    name: '七彩',
    color: Color(0xFF1B1035),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF1B1035),
      gradientTop: Color(0xFF8E1B4D),
      gradientMid: Color(0xFF14663F),
      gradientBottom: Color(0xFF4B2382),
      dialog: Color(0xFF241547),
      surface: Color(0xFF20123F),
      surfaceHigh: Color(0xFF2E1B57),
      cardBorder: Color(0xFFFFE08A),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFEDE7FF),
      accent: Color(0xFFFFE08A),
      onAccent: Color(0xFF1B1035),
      selected: Color(0xFFFFE08A),
      gradientColors: [
        Color(0xFF8E1B4D),
        Color(0xFF9C3D07),
        Color(0xFF7A5C00),
        Color(0xFF14663F),
        Color(0xFF144E7A),
        Color(0xFF4B2382),
      ],
    ),
  ),

  // 七彩琉璃：深底虹彩流光，渐变缓慢流动闪烁（动画在页面背景层，
  // 低功耗/后台停/设置可关）；白字压深色虹彩段，对比 ≥6:1。
  BackgroundPreset(
    id: 'iridescent',
    name: '七彩琉璃',
    color: Color(0xFF120826),
    dark: true,
    palette: BackgroundThemePalette(
      canvas: Color(0xFF120826),
      gradientTop: Color(0xFF7B1E5E),
      gradientMid: Color(0xFF0E5A6E),
      gradientBottom: Color(0xFF3B2A8E),
      dialog: Color(0xFF1D1038),
      surface: Color(0xFF1A0E33),
      surfaceHigh: Color(0xFF28184D),
      cardBorder: Color(0xFF7FE3F2),
      ink: Color(0xFFFFFFFF),
      muted: Color(0xFFEDE7FF),
      accent: Color(0xFFFFE08A),
      onAccent: Color(0xFF120826),
      selected: Color(0xFF7FE3F2),
      animated: true,
      gradientColors: [
        Color(0xFF7B1E5E),
        Color(0xFF0E5A6E),
        Color(0xFF7A5C00),
        Color(0xFF14663F),
        Color(0xFF3B2A8E),
        Color(0xFF7B1E5E),
      ],
    ),
  ),

];

/// Global background notifier; the settings page writes it, MaterialApp
/// rebuilds with the new background.
final ValueNotifier<AppBackground> backgroundNotifier = ValueNotifier(
  const AppBackground(id: 'default'),
);

/// 当前外观实际是不是深色：墨水屏恒为浅色（纯黑白），跟随系统时取系统亮度。
/// [systemBrightness] 供设置页传入 `MediaQuery.platformBrightnessOf(context)`，
/// 这样系统切换深浅色时页面会跟着重建；其余调用方省略即可。
bool isDarkAppearance({Brightness? systemBrightness}) {
  if (einkModeNotifier.value) return false;
  switch (themeModeNotifier.value) {
    case ThemeMode.light:
      return false;
    case ThemeMode.dark:
      return true;
    case ThemeMode.system:
      return (systemBrightness ??
              PlatformDispatcher.instance.platformBrightness) ==
          Brightness.dark;
  }
}

/// OLED 纯黑当前是否生效：开关打开并且外观确实处于深色。深色以外的外观
/// 忽略该开关，阅读页 / 首页色板都按它取纯黑白板。
bool oledActive({Brightness? systemBrightness}) =>
    oledModeNotifier.value &&
    isDarkAppearance(systemBrightness: systemBrightness);

/// No page transition: e-ink screens ghost on every animated frame, so
/// route changes must swap instantly instead of sliding / fading.
class _NoPageTransitionBuilder extends PageTransitionsBuilder {
  const _NoPageTransitionBuilder();

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

ThemeMode themeModeFromName(String? name) {
  switch (name) {
    case 'light':
      return ThemeMode.light;
    case 'dark':
      return ThemeMode.dark;
    default:
      return ThemeMode.system;
  }
}

/// Unified design system and theme factory for fqapp.
///
/// 凡人修仙传主题，三张参考图全融进来：①游戏主界面（深蓝底+金字金光）；
/// ②韩立官方图（蓝天+绿色灵气+金字）；③剑修职业页（浅蓝白雾气底+蓝色
/// 图标）。主色金（金光 / 金丹）与深蓝紫（夜空 / 仙山，取自启动图标背景
/// #323464），辅色青绿（灵气）与天蓝（蓝天 / 图标）。浅色走浅蓝白雾气底，
/// 深色用深蓝紫底 + 亮金字线。墨水屏纯黑白逻辑不动。
/// 压在强调色上的字色：按相对亮度在纯白 / 近黑里选对比更高的一档。
/// 此前 onPrimary/onSecondary/onTertiary 写死白字，亮金/冰青/钻蓝等
/// 亮强调色上白字对比只有约 2:1（群反馈「前景色与背景色搭配有问题」）。
Color onColorFor(Color bg) {
  double lum(Color c) {
    double f(double v) =>
        v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4).toDouble();
    // Color.r/g/b are 0..1 doubles in current Flutter.
    return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
  }

  final l = lum(bg);
  final whiteContrast = 1.05 / (l + 0.05);
  final blackContrast = (l + 0.05) / 0.05;
  return whiteContrast >= blackContrast ? Colors.white : Colors.black;
}

class AppTheme {
  /// 金：浅色主色（按钮 / 选中态 / 进度条 / 高亮）。
  static const Color accent = Color(0xFF9C7C1C);

  /// 深金：浅色下更深一档的主色。
  static const Color accentStrong = Color(0xFF7A5F14);

  /// 亮金：深色主色，在深蓝紫底上更亮。
  static const Color accentDark = Color(0xFFD4AF37);

  /// Pure black-on-white theme for e-ink (#15/#9). No tonal / seed palette,
  /// no grey scale except black-on-white, no ripple, no page transition.
  /// Dark mode is intentionally not honoured here: inverted e-ink pages
  /// ghost badly and the issue asks for #FFFFFF surface / #000000 text.
  static ThemeData _createEinkTheme() {
    const scheme = ColorScheme(
      brightness: Brightness.light,
      primary: Colors.black,
      onPrimary: Colors.white,
      primaryContainer: Colors.white,
      onPrimaryContainer: Colors.black,
      secondary: Colors.black,
      onSecondary: Colors.white,
      secondaryContainer: Colors.white,
      onSecondaryContainer: Colors.black,
      tertiary: Colors.black,
      onTertiary: Colors.white,
      surface: Colors.white,
      onSurface: Colors.black,
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: Colors.white,
      surfaceContainer: Colors.white,
      surfaceContainerHigh: Colors.white,
      surfaceContainerHighest: Colors.white,
      onSurfaceVariant: Colors.black,
      outline: Colors.black,
      outlineVariant: Colors.black,
      error: Colors.black,
      onError: Colors.white,
      errorContainer: Colors.white,
      onErrorContainer: Colors.black,
    );
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: Colors.white,
      canvasColor: Colors.white,
      splashFactory: NoSplash.splashFactory,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      focusColor: Colors.transparent,
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _NoPageTransitionBuilder(),
          TargetPlatform.iOS: _NoPageTransitionBuilder(),
          TargetPlatform.macOS: _NoPageTransitionBuilder(),
          TargetPlatform.windows: _NoPageTransitionBuilder(),
          TargetPlatform.linux: _NoPageTransitionBuilder(),
          TargetPlatform.fuchsia: _NoPageTransitionBuilder(),
        },
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
        centerTitle: true,
        titleTextStyle: TextStyle(
          fontSize: 17,
          fontWeight: FontWeight.w600,
          color: Colors.black,
          letterSpacing: -0.2,
        ),
        iconTheme: IconThemeData(size: 22, color: Colors.black),
      ),
      cardTheme: CardThemeData(
        color: Colors.white,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Colors.black, width: 0.6),
        ),
        clipBehavior: Clip.antiAlias,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: const BorderSide(color: Colors.black, width: 0.6),
        ),
        titleTextStyle: const TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w600,
          color: Colors.black,
        ),
        contentTextStyle: const TextStyle(
          fontSize: 14,
          color: Colors.black,
          height: 1.4,
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Colors.white,
        modalBackgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
        ),
        dragHandleColor: Colors.black,
        dragHandleSize: Size(36, 4),
      ),
      dividerTheme: const DividerThemeData(
        color: Colors.black,
        thickness: 0.6,
        space: 1,
      ),
      listTileTheme: const ListTileThemeData(
        contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        dense: false,
        titleTextStyle: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          color: Colors.black,
        ),
        subtitleTextStyle: TextStyle(fontSize: 12.5, color: Colors.black),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        backgroundColor: Colors.black,
        contentTextStyle: const TextStyle(fontSize: 13, color: Colors.white),
      ),
    );
  }

  static ThemeData createTheme(
    Brightness brightness, {
    bool einkMode = false,
    bool oledMode = false,
    AppBackground? background,
    AppSkin skin = AppSkin.xianxia,
  }) {
    if (einkMode) return _createEinkTheme();
    // 整套色板（紫红 / 中国红）恒按深色字面走：浅色外观下选了也一样，
    // 否则浅色主题的深字压红底会被底色吞掉（用户令「字体要看得见」）。
    final bgPalette = background?.palette;
    // 普通背景预设（暖纸/炭黑等无整套色板）也要按预设自身亮度定字面：
    // 此前只换画布不换字色，先选深色预设再切浅色外观（或反之）就会
    // 深字压深底 / 白字压浅底，主题与字体配色不协调。
    BackgroundPreset? plainPreset;
    for (final preset in backgroundPresets) {
      if (preset.id == background?.id) plainPreset = preset;
    }
    final isDark =
        bgPalette?.dark ?? plainPreset?.dark ?? brightness == Brightness.dark;
    // 皮肤：配色 + 形状 / 排版各一套参数（见 app_skin.dart）。默认仙侠，
    // 与历史主题逐值相同；霓虹那套配色、圆角、顶栏对齐、底栏形态都不同。
    final skinPalette = AppSkinPalette(skin, dark: isDark);
    final tokens = AppSkinTokens(skin);
    // OLED 纯黑只在深色下成立；浅色模式忽略该开关。
    final oled = oledMode && isDark;
    final primary =
        bgPalette?.accent ??
        (isDark ? skinPalette.accentDark : skinPalette.accent);
    // 浅色画布走浅蓝白雾气底（剑修页雾气 #EAF2F8），不再是中性灰 #F6F6F6；
    // 深色 / OLED / 墨水屏本来就与 HomePalette.canvas 一致。
    final normalCanvas = oled ? Colors.black : skinPalette.canvas;
    // 背景主题：预设色替换整套画布（与之前三处同取 canvas 一致）；图片
    // 时 body 透明（露出身后的图片层），对话框 / 顶栏保持不透明画布，
    // 否则标题与弹层文字会压在图片上读不清。默认跟以前一样。
    final bg = background ?? const AppBackground(id: 'default');
    final presetColor = bg.presetColor;
    final scaffoldBg = bg.isImage
        ? Colors.transparent
        : (presetColor ?? normalCanvas);
    final chromeBg = presetColor ?? normalCanvas;
    final surface =
        bgPalette?.surface ??
        (oled ? const Color(0xFF0C0C0E) : skinPalette.surface);
    final surfaceContainerLow =
        bgPalette?.canvas ??
        (oled ? const Color(0xFF121215) : skinPalette.surfaceLow);
    final surfaceContainer =
        bgPalette?.surface ??
        (oled ? const Color(0xFF17171A) : skinPalette.surfaceContainer);
    final surfaceContainerHigh =
        bgPalette?.surfaceHigh ??
        (oled ? const Color(0xFF1F1F23) : skinPalette.surfaceHigh);
    final ink = bgPalette?.ink ?? skinPalette.ink;
    final muted = bgPalette?.muted ?? skinPalette.muted;
    final line =
        bgPalette?.cardBorder.withValues(alpha: 0.55) ??
        (oled ? const Color(0xFF2E2E34) : skinPalette.line);

    final scheme = ColorScheme(
      brightness: isDark ? Brightness.dark : Brightness.light,
      primary: primary,
      onPrimary: bgPalette?.onAccent ?? onColorFor(primary),
      // 整套色板时容器/辅色也走色板，不再混皮肤的金/青绿容器色。
      primaryContainer: bgPalette?.surfaceHigh ?? skinPalette.primaryContainer,
      onPrimaryContainer: bgPalette?.ink ?? skinPalette.onPrimaryContainer,
      secondary: bgPalette?.selected ?? skinPalette.secondary,
      onSecondary: onColorFor(bgPalette?.selected ?? skinPalette.secondary),
      secondaryContainer:
          bgPalette?.surface ?? skinPalette.secondaryContainer,
      onSecondaryContainer: bgPalette?.ink ?? skinPalette.onSecondaryContainer,
      tertiary: bgPalette?.accent ?? skinPalette.tertiary,
      onTertiary: onColorFor(bgPalette?.accent ?? skinPalette.tertiary),
      surface: surface,
      onSurface: ink,
      surfaceContainerLowest:
          bgPalette?.gradientBottom ??
          (oled ? Colors.black : skinPalette.surfaceLowest),
      surfaceContainerLow: surfaceContainerLow,
      surfaceContainer: surfaceContainer,
      surfaceContainerHigh: surfaceContainerHigh,
      surfaceContainerHighest:
          bgPalette?.surfaceHigh ??
          (oled ? const Color(0xFF27272C) : skinPalette.surfaceHighest),
      onSurfaceVariant: muted,
      outline:
          bgPalette?.cardBorder ??
          (oled
              ? const Color(0xFF8A867F)
              : (isDark ? const Color(0xFF7A7670) : const Color(0xFF9E9A92))),
      // 描边比卡片底色亮一档：纯黑画布上仍能看出卡片 / 弹层边界。
      outlineVariant: oled ? const Color(0xFF3F3F47) : line,
      error: isDark ? const Color(0xFFFFB4AB) : const Color(0xFFBA1A1A),
      onError: isDark ? const Color(0xFF690005) : Colors.white,
      errorContainer:
          isDark ? const Color(0xFF93000A) : const Color(0xFFFFDAD6),
      onErrorContainer:
          isDark ? const Color(0xFFFFDAD6) : const Color(0xFF410002),
    );

    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      scaffoldBackgroundColor: scaffoldBg,
      canvasColor: chromeBg,
      appBarTheme: AppBarTheme(
        backgroundColor: chromeBg,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
        centerTitle: tokens.appBarCentered,
        titleTextStyle: TextStyle(
          fontSize: tokens.appBarTitleSize,
          fontWeight: tokens.appBarTitleWeight,
          color: ink,
          letterSpacing: tokens.appBarTitleSpacing,
        ),
        iconTheme: IconThemeData(size: 22, color: ink),
      ),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(tokens.cardRadius),
          side: BorderSide(
            color: tokens.cardBorderWidth > 0 ? line : Colors.transparent,
            width: tokens.cardBorderWidth,
          ),
        ),
        clipBehavior: Clip.antiAlias,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: bgPalette?.dialog ?? surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(tokens.dialogRadius),
          side: BorderSide(
            color: tokens.cardBorderWidth > 0 ? line : Colors.transparent,
            width: tokens.cardBorderWidth,
          ),
        ),
        titleTextStyle: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w600,
          color: ink,
        ),
        contentTextStyle: TextStyle(
          fontSize: 14,
          color: muted,
          height: 1.4,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: bgPalette?.dialog ?? surface,
        modalBackgroundColor: bgPalette?.dialog ?? surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(tokens.sheetRadius),
          ),
        ),
        dragHandleColor: bgPalette?.muted ?? line,
        dragHandleSize: const Size(36, 4),
      ),
      // 按钮 / 芯片形状只给霓虹档：仙侠（默认）必须保持历史观感——这里是
      // 全局主题，一旦给仙侠也塞一套 shape，老用户升级后所有按钮与分类条
      // 的圆角都会跟着变（预览图逐像素比对已复现）。null = 沿用框架默认。
      filledButtonTheme: tokens.isNeon
          ? FilledButtonThemeData(
              style: FilledButton.styleFrom(shape: tokens.buttonShape),
            )
          : null,
      outlinedButtonTheme: tokens.isNeon
          ? OutlinedButtonThemeData(
              style: OutlinedButton.styleFrom(shape: tokens.buttonShape),
            )
          : null,
      textButtonTheme: tokens.isNeon
          ? TextButtonThemeData(
              style: TextButton.styleFrom(shape: const StadiumBorder()),
            )
          : null,
      chipTheme: tokens.isNeon
          ? ChipThemeData(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999),
                side: BorderSide(
                  color: tokens.cardBorderWidth > 0 ? line : Colors.transparent,
                  width: tokens.cardBorderWidth,
                ),
              ),
            )
          : null,
      dividerTheme: DividerThemeData(
        color: line,
        thickness: 0.6,
        space: 1,
      ),
      listTileTheme: ListTileThemeData(
        contentPadding: tokens.listTilePadding,
        dense: false,
        titleTextStyle: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          color: ink,
        ),
        subtitleTextStyle: TextStyle(
          fontSize: 12.5,
          color: muted,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        backgroundColor:
            bgPalette?.dialog ??
            (isDark ? const Color(0xFF2C2C30) : const Color(0xFF2C2825)),
        contentTextStyle: TextStyle(
          fontSize: 13,
          color: bgPalette?.ink ?? Colors.white,
        ),
      ),
      // 菜单 / 弹出层跟着主题走，不留旧色。
      popupMenuTheme: PopupMenuThemeData(
        color: bgPalette?.dialog ?? surface,
        surfaceTintColor: Colors.transparent,
        textStyle: TextStyle(fontSize: 14, color: ink),
        labelTextStyle: WidgetStatePropertyAll(
          TextStyle(fontSize: 14, color: ink),
        ),
      ),
      // 默认字色/图标色恒钉成当前 ink：未写颜色的控件跟随主题字面，
      // 不漏框架默认黑/白与背景打架。
      textTheme:
          (isDark
                  ? Typography.material2021().white
                  : Typography.material2021().black)
              .apply(bodyColor: ink, displayColor: ink),
      iconTheme: IconThemeData(color: ink),
    );
  }
}
