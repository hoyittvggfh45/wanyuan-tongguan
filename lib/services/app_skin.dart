import 'package:flutter/material.dart';

/// 皮肤（整套界面风格）——不是「换一个种子色」，而是整套界面跟着换：
/// 配色、卡片圆角与描边、顶栏排版、底栏形态、弹层形状都各走一套参数。
///
/// 两套：
/// - [AppSkin.xianxia] 仙侠·金蓝（默认，历史主题：金 + 深蓝紫 + 浅蓝雾气，
///   细边卡片、居中标题、浮动胶囊底栏）；
/// - [AppSkin.neon] 霓虹·玫青（玫红 + 冰青 + 近黑紫，无描边大圆角卡片、
///   左对齐粗标题、贴底通栏底栏）；
/// - [AppSkin.koreplay] 钻蓝·磨砂（Koreplay 1.6.0 那套观感：钻蓝主色、
///   白/近黑画布、20 圆角无描边卡片、左对齐大字标题、经典磨砂浮动底栏）。
///
/// 所有取值都按 [dark] 分浅色 / 深色两档；墨水屏（纯黑白）不参与皮肤，
/// 皮肤只影响常规外观。
enum AppSkin { xianxia, neon, koreplay }

/// 偏好键：'app_skin' = 'xianxia' | 'neon'。读不到或非法值退化为仙侠。
const appSkinKey = 'app_skin';

/// 全局皮肤 notifier：设置页写入，MaterialApp / 首页 / 底栏重建。
final ValueNotifier<AppSkin> skinNotifier = ValueNotifier(AppSkin.xianxia);

AppSkin appSkinFromName(String? name) {
  switch (name) {
    case 'neon':
      return AppSkin.neon;
    case 'koreplay':
      return AppSkin.koreplay;
    default:
      return AppSkin.xianxia;
  }
}

String appSkinName(AppSkin skin) => switch (skin) {
  AppSkin.neon => 'neon',
  AppSkin.koreplay => 'koreplay',
  AppSkin.xianxia => 'xianxia',
};

String appSkinLabel(AppSkin skin) => switch (skin) {
  AppSkin.neon => '霓虹 · 玫青',
  AppSkin.koreplay => '钻蓝 · 磨砂',
  AppSkin.xianxia => '仙侠 · 金蓝',
};

String appSkinDescription(AppSkin skin) => switch (skin) {
  AppSkin.neon => '玫红与冰青、近黑紫画布，无描边大圆角卡片、左对齐粗标题、贴底通栏底栏',
  AppSkin.koreplay =>
    '钻蓝主色、白与近黑画布，20 圆角无描边卡片、左对齐大字标题、经典磨砂浮动底栏',
  AppSkin.xianxia => '金与深蓝紫、浅蓝雾气画布，细描边卡片、居中标题、浮动胶囊底栏',
};

/// 皮肤的形状 / 排版参数。配色在 [AppSkinPalette]，这里只管「长什么样」。
class AppSkinTokens {
  const AppSkinTokens(this.skin);

  final AppSkin skin;

  bool get isNeon => skin == AppSkin.neon;

  bool get isKoreplay => skin == AppSkin.koreplay;

  /// 卡片圆角：霓虹最圆、Koreplay 次之、仙侠中等。
  double get cardRadius =>
      isKoreplay ? 20 : (isNeon ? 22 : 16);

  /// 卡片描边宽度：霓虹靠色阶分层，不要描边。
  double get cardBorderWidth => isNeon || isKoreplay ? 0 : 0.6;

  /// 顶栏标题居中：霓虹左对齐（配粗体大字），仙侠居中。
  bool get appBarCentered => !isNeon && !isKoreplay;

  double get appBarTitleSize => isNeon || isKoreplay ? 19 : 17;
  FontWeight get appBarTitleWeight =>
      isNeon || isKoreplay ? FontWeight.w700 : FontWeight.w600;
  double get appBarTitleSpacing => isNeon ? -0.4 : -0.2;

  /// 对话框 / 底部弹层圆角。
  double get dialogRadius => isNeon ? 28 : (isKoreplay ? 24 : 22);
  double get sheetRadius => isNeon ? 28 : (isKoreplay ? 24 : 22);

  /// 列表行内边距：霓虹行更松。
  EdgeInsets get listTilePadding => isNeon || isKoreplay
      ? const EdgeInsets.symmetric(horizontal: 18, vertical: 6)
      : const EdgeInsets.symmetric(horizontal: 16, vertical: 2);

  /// 底栏形态：仙侠是左右留白、四角全圆的浮动胶囊；霓虹是贴底通栏、
  /// 只圆上面两个角，顶上一条细线分隔。
  bool get navFloating => !isNeon;
  double get navRadius => isNeon ? 22 : (isKoreplay ? 24 : 28);
  EdgeInsets get navPadding => isNeon
      ? EdgeInsets.zero
      : const EdgeInsets.fromLTRB(16, 0, 16, 8);

  /// 底栏选中态的胶囊底色透明度。
  double get navIndicatorAlpha => isNeon ? 0.26 : 0.20;

  /// 主按钮形状：霓虹用胶囊，仙侠用圆角矩形。
  OutlinedBorder get buttonShape => isNeon
      ? const StadiumBorder()
      : RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(isKoreplay ? 14 : 12),
        );
}

/// 皮肤调色板。浅色 / 深色两档，取值与对应的 [AppSkinTokens] 配套。
class AppSkinPalette {
  const AppSkinPalette(this.skin, {required this.dark});

  final AppSkin skin;
  final bool dark;

  bool get isNeon => skin == AppSkin.neon;

  bool get isKoreplay => skin == AppSkin.koreplay;

  _KoreplayPalette get _kr => _KoreplayPalette(dark);

  /// 主色：浅色下一档、深色下更亮一档。
  Color get accent {
    if (isKoreplay) return _kr.accent;
    if (isNeon) {
      return dark ? const Color(0xFFFF3D71) : const Color(0xFFD6316B);
    }
    return dark ? const Color(0xFFD4AF37) : const Color(0xFF9C7C1C);
  }

  /// 浅色下更深一档的主色（文字 / 描边）。
  Color get accentStrong {
    if (isKoreplay) return _kr.accentStrong;
    if (isNeon) {
      return dark ? const Color(0xFFFF6B93) : const Color(0xFFA81E52);
    }
    return const Color(0xFF7A5F14);
  }

  /// 深色下的亮主色（霓虹在近黑紫底上用同一支玫红，不再提亮一档，
  /// 否则主色会偏粉、与「玫红 + 冰青」的定位对不上）。
  Color get accentDark {
    if (isKoreplay) return _kr.accentDark;
    if (isNeon) return const Color(0xFFFF3D71);
    return const Color(0xFFD4AF37);
  }

  /// 画布底色（页面大底）。
  Color get canvas {
    if (isKoreplay) return _kr.canvas;
    if (isNeon) {
      return dark ? const Color(0xFF0D0A16) : const Color(0xFFF4F3F7);
    }
    return dark ? const Color(0xFF1E1D38) : const Color(0xFFEAF2F8);
  }

  /// 卡片 / 弹层表面。
  Color get surface {
    if (isKoreplay) return _kr.surface;
    if (isNeon) return dark ? const Color(0xFF171227) : Colors.white;
    return dark ? const Color(0xFF262543) : Colors.white;
  }

  Color get surfaceLowest {
    if (isKoreplay) return _kr.surfaceLowest;
    if (isNeon) return dark ? const Color(0xFF08060F) : Colors.white;
    return dark ? const Color(0xFF14132B) : Colors.white;
  }

  Color get surfaceLow {
    if (isKoreplay) return _kr.surfaceLow;
    if (isNeon) {
      return dark ? const Color(0xFF120E1F) : const Color(0xFFF7F6FA);
    }
    return dark ? const Color(0xFF1F1E3A) : const Color(0xFFF2F7FB);
  }

  Color get surfaceContainer {
    if (isKoreplay) return _kr.surfaceContainer;
    if (isNeon) {
      return dark ? const Color(0xFF1C1533) : const Color(0xFFEFEDF5);
    }
    return dark ? const Color(0xFF282744) : const Color(0xFFEAF2F8);
  }

  Color get surfaceHigh {
    if (isKoreplay) return _kr.surfaceHigh;
    if (isNeon) {
      return dark ? const Color(0xFF241A3E) : const Color(0xFFE4E1EE);
    }
    return dark ? const Color(0xFF2F2E4E) : const Color(0xFFDCE9F2);
  }

  Color get surfaceHighest {
    if (isKoreplay) return _kr.surfaceHighest;
    if (isNeon) {
      return dark ? const Color(0xFF2C2148) : const Color(0xFFD9D5E6);
    }
    return dark ? const Color(0xFF383759) : const Color(0xFFD2DEEB);
  }

  Color get ink {
    if (isKoreplay) return _kr.ink;
    if (isNeon) return dark ? const Color(0xFFF2EEF8) : const Color(0xFF1A1720);
    return dark ? const Color(0xFFF5F1EB) : const Color(0xFF262522);
  }

  Color get muted {
    if (isKoreplay) return _kr.muted;
    if (isNeon) return dark ? const Color(0xFFA9A2BC) : const Color(0xFF6A6478);
    return dark ? const Color(0xFFA7A39E) : const Color(0xFF706C66);
  }

  /// 描边 / 分隔线。
  Color get line {
    if (isKoreplay) return _kr.line;
    if (isNeon) return dark ? const Color(0xFF352A52) : const Color(0xFFDDD9E8);
    return dark ? const Color(0xFF3A3860) : const Color(0xFFD8E2EC);
  }

  Color get primaryContainer {
    if (isKoreplay) return _kr.primaryContainer;
    if (isNeon) {
      return dark ? const Color(0xFF44112A) : const Color(0xFFFFE1EC);
    }
    return dark ? const Color(0xFF3D2F0A) : const Color(0xFFF5E9C8);
  }

  Color get onPrimaryContainer {
    if (isKoreplay) return _kr.onPrimaryContainer;
    if (isNeon) {
      return dark ? const Color(0xFFFFD9E5) : const Color(0xFF3D0018);
    }
    return dark ? const Color(0xFFFFE9A8) : const Color(0xFF3D2F00);
  }

  /// 辅色：仙侠青绿（灵气），霓虹冰青。
  Color get secondary {
    if (isKoreplay) return _kr.secondary;
    if (isNeon) {
      return dark ? const Color(0xFF37D9E8) : const Color(0xFF0E8F9E);
    }
    return dark ? const Color(0xFF5BD6A0) : const Color(0xFF1E9E6A);
  }

  Color get secondaryContainer {
    if (isKoreplay) return _kr.secondaryContainer;
    if (isNeon) {
      return dark ? const Color(0xFF06333A) : const Color(0xFFD6F6FA);
    }
    return dark ? const Color(0xFF14382C) : const Color(0xFFDDF3E8);
  }

  Color get onSecondaryContainer {
    if (isKoreplay) return _kr.onSecondaryContainer;
    if (isNeon) {
      return dark ? const Color(0xFFBDF3FA) : const Color(0xFF00343A);
    }
    return dark ? const Color(0xFFC2F0D8) : const Color(0xFF0A3D28);
  }

  /// 第三色：仙侠天蓝，霓虹紫。
  Color get tertiary {
    if (isKoreplay) return _kr.tertiary;
    if (isNeon) {
      return dark ? const Color(0xFFB18CFF) : const Color(0xFF7A4BD9);
    }
    return dark ? const Color(0xFF7DB3EC) : const Color(0xFF4A90D9);
  }
}

/// Koreplay 皮肤调色板（浅 / 深两档）。
///
/// 取值按 Koreplay 1.6.0 的公开截图还原：钻蓝强调色、白 / 近黑画布、
/// 灰阶分层卡片、中性灰文字。深浅两档各一套，不做自动取色。
class _KoreplayPalette {
  const _KoreplayPalette(this.dark);

  final bool dark;

  Color get accent =>
      dark ? const Color(0xFF6EA8FF) : const Color(0xFF2F6BFF);
  Color get accentStrong =>
      dark ? const Color(0xFF9CC4FF) : const Color(0xFF1B4FD8);
  Color get accentDark => const Color(0xFF6EA8FF);

  Color get canvas => dark ? const Color(0xFF0F1013) : const Color(0xFFF2F3F7);
  Color get surface => dark ? const Color(0xFF1A1B20) : Colors.white;
  Color get surfaceLowest => dark ? const Color(0xFF0A0B0D) : Colors.white;
  Color get surfaceLow => dark ? const Color(0xFF141519) : const Color(0xFFF7F8FA);
  Color get surfaceContainer =>
      dark ? const Color(0xFF202127) : const Color(0xFFEEF0F4);
  Color get surfaceHigh => dark ? const Color(0xFF282A31) : const Color(0xFFE6E9EF);
  Color get surfaceHighest =>
      dark ? const Color(0xFF33353D) : const Color(0xFFDCE0E8);

  Color get ink => dark ? const Color(0xFFECEDF2) : const Color(0xFF14161C);
  // 浅色次级字原 #6B7280 在画布 #F2F3F7 上只有 4.36:1，压深一档
  // 到 5.2:1（2026-12-24 全主题字体检查）。
  Color get muted => dark ? const Color(0xFF9CA3AF) : const Color(0xFF5F6673);
  Color get line => dark ? const Color(0xFF2A2C34) : const Color(0xFFE5E7EB);

  Color get primaryContainer =>
      dark ? const Color(0xFF14243F) : const Color(0xFFE3ECFF);
  Color get onPrimaryContainer =>
      dark ? const Color(0xFFCFE0FF) : const Color(0xFF0B2A66);

  Color get secondary =>
      dark ? const Color(0xFF3FD0C9) : const Color(0xFF0E8F9E);
  Color get secondaryContainer =>
      dark ? const Color(0xFF0C3335) : const Color(0xFFD6F6FA);
  Color get onSecondaryContainer =>
      dark ? const Color(0xFFBDF3FA) : const Color(0xFF00343A);

  Color get tertiary =>
      dark ? const Color(0xFFB18CFF) : const Color(0xFF7A4BD9);
}
