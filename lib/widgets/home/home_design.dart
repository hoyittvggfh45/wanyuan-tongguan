import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../../services/app_skin.dart';
import '../../services/app_theme.dart';
import '../series_detail/moyi_detail_theme.dart';

/// 凡人修仙传主题：仙侠配色，三张参考图全融进来——①游戏主界面（深蓝底+
/// 金字金光）；②韩立官方图（蓝天+绿色灵气+金字）；③剑修职业页（浅蓝白
/// 雾气底+蓝色图标）。主色是金（金光 / 金丹 / 仙气）与深蓝紫（神秘夜空 /
/// 仙山，取自启动图标背景 #323464），辅色是青绿（灵气）与天蓝（蓝天 /
/// 图标）。深色下画布与卡片染成深蓝紫，浅色走浅蓝白雾气底，金与青绿只做
/// 点缀。
class HomePalette {
  /// 金：主品牌色，浅色按钮 / 选中态 / 进度条 / 高亮用它。
  ///
  /// 皮肤切换后这里跟着变：仙侠仍是原来的金 #9C7C1C（与历史逐值相同），
  /// 霓虹换成玫红。写成 getter 而不是 const，是为了让 49 处直接引用
  /// （`HomePalette.accent`）不必逐个改就能跟着皮肤走。
  static Color get accent =>
      activeBackgroundPalette()?.accent ??
      AppSkinPalette(skinNotifier.value, dark: isDarkAppearance()).accent;

  /// 深金：浅色下需要比主金更深一档的文字 / 描边用它。
  static Color get accentStrong =>
      AppSkinPalette(skinNotifier.value, dark: false).accentStrong;

  /// 亮金：深色下金字 / 金线用它，在深蓝紫底上比主金更亮、读得清。
  static Color get accentDark =>
      AppSkinPalette(skinNotifier.value, dark: true).accentDark;

  final bool dark;

  /// #15/#9：墨水屏时所有纸面 / 文字 / 线条退化为纯黑白。accent 静态常量
  /// 仍为品牌金（93 处直接引用），本轮不全量替换，见收尾未验项。
  final bool eink;

  /// OLED 纯黑：画布用纯黑省电，卡片 / 弹层保持近黑，靠描边维持层次。
  /// 只在深色外观下生效（见 [oledActive]），这里的 `&& dark` 是二重保险。
  final bool oled;

  const HomePalette(this.dark, {this.eink = false, this.oled = false});

  factory HomePalette.of(BuildContext context) => HomePalette(
    Theme.of(context).brightness == Brightness.dark,
    eink: einkModeNotifier.value,
    oled: oledActive(),
  );

  /// 当前皮肤在这一档亮度下的调色板（仙侠档与历史取值逐项相同）。
  AppSkinPalette get _skin => AppSkinPalette(skinNotifier.value, dark: dark);

  /// 当前皮肤的形状 / 排版参数。
  AppSkinTokens get skinTokens => AppSkinTokens(skinNotifier.value);

  /// 官方书城底色 `skin_color_F6F6F6_light`（#F6F6F6），见 res/layout/alx.xml
  /// 根 FrameLayout。此前是暖纸色 #FCFAF7，与官方不一致。
  ///
  /// OLED 纯黑只在深色下多出一档：画布给纯黑省电，卡片 / 弹层退回近黑。
  /// 写成逐层判断而非嵌套三元，三个候选一眼能数清。
  Color get canvas {
    if (eink) return Colors.white;
    final bg = backgroundNotifier.value;
    if (bg.isImage) return Colors.transparent;
    final preset = bg.presetColor;
    if (preset != null) return preset;
    if (oled && dark) return Colors.black;
    // 深色画布染成深蓝紫（图标背景 #323464 一系，游戏主界面深蓝底），
    // 浅色走浅蓝白雾气底（剑修页雾气，#EAF2F8），不再是纯白 / 中性灰。
    return _skin.canvas;
  }

  BackgroundThemePalette? get _bgPalette =>
      eink ? null : activeBackgroundPalette();

  Color get surface {
    if (eink) return Colors.white;
    if (_bgPalette != null) return _bgPalette!.surface;
    if (oled && dark) return const Color(0xFF0C0C0E);
    return _skin.surface;
  }

  Color get ink => eink ? Colors.black : (_bgPalette?.ink ?? _skin.ink);
  Color get muted => eink ? Colors.black : (_bgPalette?.muted ?? _skin.muted);
  Color get accentText => eink
      ? Colors.black
      : (_bgPalette?.accent ?? (dark ? _skin.accentDark : _skin.accentStrong));

  Color get soft {
    if (eink) return Colors.white;
    if (_bgPalette != null) return _bgPalette!.surfaceHigh;
    if (oled && dark) return const Color(0xFF141417);
    if (skinNotifier.value != AppSkin.xianxia) return _skin.surfaceContainer;
    return dark ? const Color(0xFF232240) : const Color(0xFFEAF2F8);
  }

  Color get line {
    if (eink) return Colors.black;
    if (_bgPalette != null) {
      return _bgPalette!.cardBorder.withValues(alpha: 0.55);
    }
    if (oled && dark) return const Color(0xFF2E2E34);
    return _skin.line;
  }

  /// 官方搜索框底色 `skin_color_search_bar_bg_v2_light` = #FFFFFF
  /// （res/values/colors.xml），暗色下用 surface。
  Color get searchBar {
    if (eink) return Colors.white;
    if (_bgPalette != null) return _bgPalette!.surfaceHigh;
    if (skinNotifier.value != AppSkin.xianxia) return _skin.surface;
    return dark ? const Color(0xFF2A2950) : const Color(0xFFFFFFFF);
  }

  /// 官方搜索框提示字色 `skin_color_search_bar_text_v3_light` = #66000000。
  Color get searchBarText => eink
      ? Colors.black
      : (_bgPalette?.muted ??
            // 深色搜索框底 #2A2950 上原 #8E8A85 只有 4.0:1、浅色官方
            // 40% 黑在白底只有 2.85:1，提示字都读不清；深色提亮一档、
            // 浅色走皮肤次级字（2026-12-24 全主题字体检查）。
            (dark ? const Color(0xFFA8A49E) : _skin.muted));

  /// 官方正文次级色 `skin_color_gray_40_light` = **#66000000**（60% 黑）。
  ///
  /// 官方信息层级是「纯黑标题 + 60% 黑正文」两档；此前实现用的是
  /// `#262522` + `#706C66` 两档实色灰，整体偏灰，与官方观感不同。
  /// 暗色下按同一「次级」语义给 60% 白。
  Color get body => eink
      ? Colors.black
      : (_bgPalette?.muted ??
            // 浅色原 0x66000000 是 40% 黑不是注释写的 60%，在画布上
            // 只有约 2.7:1；改回真 60% 黑 0x99000000。
            (dark ? const Color(0x99FFFFFF) : const Color(0x99000000)));
}

/// 底部弹层（bottom sheet）的底色。
///
/// 深色 / OLED 下换成比画布高一档的 surface：barrier 的黑色叠在纯黑画布
/// 上不会让页面变暗，弹层若仍取 canvas 就和页面连成一片，看不出上缘；
/// 浅色仍用原来的画布色，弹层靠 barrier 变暗区分。
Color homeSheetColor(HomePalette palette) =>
    // 魔蚁深紫只在常规外观下用：墨水屏要纯白、OLED 深色要近黑 surface，
    // 这两档画成深紫会丢掉省电/纯黑白的本意（见 audio_page_test 弹层断言）。
    // 紫红 / 中国红色板时弹层跟色板 dialog 走。
    palette.eink || (palette.oled && palette.dark)
    ? palette.surface
    : moyiSheetFillNow;

/// 弹层里成组的卡片：深色下比 [homeSheetColor] 再错一档（字段色），
/// 浅色仍是白卡。
Color homeSheetCardColor(HomePalette palette) =>
    palette.eink || (palette.oled && palette.dark)
    ? palette.soft
    : moyiSheetCardFill;

/// 弹层底色对应的字面亮度：弹层底不跟随外观——常规外观恒深紫、整套
/// 色板跟 dialog（樱花粉是浅粉）、墨水屏纯白、OLED 近黑。弹层内控件
/// 的 Theme / 默认字色必须按这个亮度走，不能按页面外观走，否则浅色
/// 外观下深字压深紫底（2026-12-24 用户截图听书目录章节名看不见）、
/// 樱花粉下白字压浅粉底，两种都读不清。
Brightness homeSheetBrightness(HomePalette palette) {
  if (palette.eink) return Brightness.light;
  final bg = activeBackgroundPalette();
  if (bg != null) return bg.dark ? Brightness.dark : Brightness.light;
  return Brightness.dark;
}

/// 弹层正文字色，与 [homeSheetColor] 成对（对比度单测钉住 ≥4.5:1）。
Color homeSheetInk(HomePalette palette) =>
    palette.eink ? Colors.black : moyiInkNow;

/// 弹层次级字色，与 [homeSheetColor] 成对。
Color homeSheetMuted(HomePalette palette) =>
    palette.eink ? Colors.black : moyiMutedNow;

/// 弹层强调字色（选中态 / 当前项），与 [homeSheetColor] 成对。
Color homeSheetAccent(HomePalette palette) =>
    palette.eink ? Colors.black : moyiGold;

/// 弹层上缘的一圈发丝线：OLED 下画布与浮层都是近黑，没有它边界仍不明显。
///
/// 只给深色 / OLED：浅色弹层与奶白画布本来就靠 barrier 区分，多一圈线反而
/// 突兀；墨水屏 `line` 是纯黑，下发了就会在弹层四周描出一圈黑边。
RoundedRectangleBorder homeSheetShape(HomePalette palette, {double top = 24}) =>
    RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(top)),
      // 描边只给深色：浅色弹层与奶白画布本来就靠 barrier 区分，多一圈线
      // 反而突兀；墨水屏 `line` 是纯黑，下发了就会在弹层四周描出一圈黑边。
      // （扫尾曾改成常量深紫描边，OLED 下透明度 0.35 对不上断言的 0.8。）
      side: palette.dark
          ? BorderSide(color: palette.line.withValues(alpha: 0.8), width: 0.8)
          : BorderSide.none,
    );

/// Pointer, keyboard and accessibility activation share the same action.
/// The spring settles after interaction; no idle animation is scheduled.
class HomePressable extends StatefulWidget {
  final Widget child;
  final VoidCallback onTap;

  /// 长按动作（可空）。听书页用它在倍速项上做「锁定倍速」。
  final VoidCallback? onLongPress;
  final BorderRadius borderRadius;
  final String? semanticLabel;

  const HomePressable({
    super.key,
    required this.child,
    required this.onTap,
    this.onLongPress,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.semanticLabel,
  });

  @override
  State<HomePressable> createState() => _HomePressableState();
}

class _HomePressableState extends State<HomePressable>
    with SingleTickerProviderStateMixin {
  late final _scale = AnimationController.unbounded(vsync: this, value: 1);

  void _press(bool pressed) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _scale.stop();
      _scale.value = 1;
      return;
    }
    _scale.animateWith(
      SpringSimulation(
        const SpringDescription(mass: 1, stiffness: 420, damping: 30),
        _scale.value,
        pressed ? 0.972 : 1,
        0,
      ),
    );
  }

  @override
  void dispose() {
    _scale.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _scale,
    builder: (context, child) =>
        Transform.scale(scale: _scale.value, child: child),
    child: Semantics(
      label: widget.semanticLabel,
      button: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          onTapDown: (_) => _press(true),
          onTapUp: (_) => _press(false),
          onTapCancel: () => _press(false),
          borderRadius: widget.borderRadius,
          splashColor: HomePalette.accent.withValues(alpha: 0.08),
          highlightColor: Colors.transparent,
          child: widget.child,
        ),
      ),
    ),
  );
}

/// Fades and lifts a newly arrived child into place.
///
/// The fade costs an [Opacity] layer for as long as it runs, and a sliver
/// disposes the children that leave its cache extent, so a child that is
/// re-mounted by scrolling back up the feed must opt out ([animate] false) or
/// every scroll past the first screenful replays a layer per card.
class HomeEntrance extends StatelessWidget {
  final int index;
  final bool animate;
  final Widget child;

  const HomeEntrance({
    super.key,
    this.index = 0,
    this.animate = true,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (!animate || MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 380 + index.clamp(0, 5) * 45),
      curve: Curves.easeOutCubic,
      child: child,
      builder: (context, value, child) => Opacity(
        opacity: 0.5 + value * 0.5,
        child: Transform.translate(
          offset: Offset(0, 18 * (1 - value)),
          child: child,
        ),
      ),
    );
  }
}
