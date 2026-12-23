import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../services/app_theme.dart';

import '../tab_swipe_area.dart';
import 'home_design.dart';
import '../series_detail/moyi_detail_theme.dart';

class HomeCategory {
  final String label;
  final IconData icon;

  const HomeCategory(this.label, this.icon);

  /// 显示名：内部标签「影视」对外叫「点播」（2026-12-21 用户令
  /// 现在的影视叫点播了）；内部对位仍认原标签，不动各区判定。
  String get displayLabel => label == '影视' ? '点播' : label;
}

/// 首页「网盘」档的标签（home_provider 的网盘特判按这个标签对位，
/// 不写死下标）。
const panHomeCategoryLabel = '网盘';

/// 首页核心模块区的标签（用户 2026-12-23 21:20 令
/// 「vpm 当做核心模块区域」）：所有 vpm 模块进顶部分类
/// 导航的「模块」档，选中后直接在首页内容区内嵌展开，
/// 不再推新页面；不按音乐/其它类别分流，装了哪个 vpm
/// 都进这一区。home_provider 按标签对位特判不拉书城流。
const coreModuleHomeCategoryLabel = '模块';

const homeCategories = [
  HomeCategory('推荐', Icons.circle),
  HomeCategory('小说', Icons.circle),
  HomeCategory('短剧', Icons.circle),
  HomeCategory('影视', Icons.circle),
  HomeCategory('漫剧', Icons.circle),
  HomeCategory('漫画', Icons.circle),
  HomeCategory('听书', Icons.circle),
  // vpm 核心模块区（2026-12-23 21:20 用户令）：排听书
  // 之后，进模块不跳转页面、内容区内嵌展开。是否显示
  // 由 visibleHomeCategories 按已装 vpm 决定（见下）。
  HomeCategory(coreModuleHomeCategoryLabel, Icons.circle),
  // 网盘已于 2026-12-14 用户令移到底部导航栏独立页签，首页
  // 顶部只显首页自己的分类，不再挂网盘档。
];

/// 首页顶部实际显示的分类：核心模块区「模块」页签只在
/// 有已装 vpm 模块时显示。最后一个 vpm 卸载后页签连同
/// 一起消失（用户 2026-12-24 00:32 令「卸载就要连页签
/// 一起卸载」），不留空页签；再装任一 vpm 页签回来。
/// 「模块」恒在表尾，摘掉不移位其余分类下标。
List<HomeCategory> visibleHomeCategories({required bool hasVpmModules}) =>
    hasVpmModules
    ? homeCategories
    : [
        for (final category in homeCategories)
          if (category.label != coreModuleHomeCategoryLabel) category,
      ];

/// 书城顶部 tab 条。官方对照（`res/layout/alx.xml` 的 `SlidingTabLayout
/// aj0`）留在这里，当前实现已经按首页重做时的方向改过：
///
/// 官方尺寸如下，只有左右内边距按用户要求收口：
/// * 高度 38dp，paddingBottom 10dp；
/// * 选中字号 `av5` = 24sp，未选中字号 `avq` = 16sp（现为 17/15）；
/// * 选中色 `aui` 与未选中色 `avn` 都是 `skin_color_black_light`(#000000)
///   —— 官方不靠颜色区分，只靠字号、字重（两态都粗体）和未选中 0.4 透明度；
///   现版改用墨色 / 次级灰两级；
/// * tab 间距 `avb` = 20dp（`SlidingTabLayout.O()` 里
///   `setMargins(0, 0, this.K, 0)`，`this.K` 就是 `avb`），tab 高 `avc` = 34dp；
/// * 指示器：`aup` = 0dp（高度 0）。`onDraw` 里 `if (this.s > 0.0f)` 才绘制，
///   所以官方书城顶栏**没有下划线**。`auw` = 16dp 是宽度，高度为 0 时无效；
///   现版取其 16dp 宽，补一条 2.5dp 的墨色短线。
///
/// 左右内边距官方是 `paddingStart` 20dp / `paddingEnd` 13dp——**本来就不对称**，
/// 贴上去后「推荐」左侧的空隙明显大于末位 tab 右侧（用户 2026-10-25 指出）。
/// 首页的栏距是搜索框那对 16dp（`HomeHero` 的 `fua`），短剧频道条也用同一对
/// 16dp，所以这里跟着收口成对称 16dp，让条带与它正上方的搜索框对齐。
///
/// 只收口 padding 还不够：七个分类在 361dp 的手机上只有 308dp 宽，右边多出来
/// 的空间是**剩余空间**而不是 padding，所以末位 tab 右缘照样离屏 40dp。条带放
/// 得下时会把富余按间隔平摊（见 [_gapWidth]），两端才同时落在 [sidePadding] 那
/// 条竖线上。
///
/// 上一版是圆角胶囊 + 图标 + 橙色选中底，和官方完全不是一种东西。
///
/// 2026-10-26 首页重做：字号从官方的 24/16 收到 17/15，未选中不再是同一
/// 墨色的 40% 透明，而是次级灰；选中项下方补一条 16×2.5dp 的墨色短线。
/// 字号跳变太大时条带会「一顿一顿」地变宽，这是新版的另一处改动。
class HomeTabBarDelegate extends SliverPersistentHeaderDelegate {
  static const double barHeight = 40;
  // `alx.xml` 为 10dp；2026-10-24 用户拍板不对齐官方——顶栏与排行榜条
  // 的距离按视觉收紧（与区块头 margin 联动，见 _rankStripTopMargin）。
  static const double bottomPadding = 6;
  static const double selectedSize = 17;
  static const double unselectedSize = 15;
  static const double tabSpacing = 20;

  /// 条带的左右栏距：与 [HomeHero] 搜索框一致（官方 20/13 的不对称见类注释）。
  static const double sidePadding = 16;

  /// 放得下时每个间隔最多再撑这么多：桌面宽窗里若按富余等比摊开，七个分类会被
  /// 摊到整屏两端，比留白更难看。
  static const double maxExtraSpacing = 12;

  final int selectedIndex;
  final ValueChanged<int> onSelect;

  /// 顶栏分类。服务端下发 `tab_item` 时用服务端的，否则用 [homeCategories]。
  final List<HomeCategory> categories;
  final double extent;
  final bool dark;

  /// 墨水屏与 OLED 两档会换掉画布、线条和柔色，但都不改变 [dark]：OLED
  /// 只在深色下生效（深色仍是深色），墨水屏本身也是浅色外观。所以它们
  /// 必须各自单列进 [shouldRebuild]，否则切换后吸顶条会保留旧色板。
  final bool eink;
  final bool oled;

  HomeTabBarDelegate({
    required this.selectedIndex,
    required this.onSelect,
    this.categories = homeCategories,
    this.extent = barHeight + bottomPadding,
    this.dark = false,
    this.eink = false,
    this.oled = false,
  });

  /// 分类条在不同字号下的高度。页面构建 sliver 和预渲染邻页时都要用同一个
  /// 口径，否则预览里的内容第一行会和切换后的位置差一截。
  static double extentFor(double textScale) =>
      barHeight + bottomPadding + (textScale - 1).clamp(0, 2) * 16;

  @override
  double get minExtent => extent;

  @override
  double get maxExtent => extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final palette = HomePalette.of(context);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    // pinned header 的 layoutExtent 必须等于 extent，否则 Flutter 报
    // "layoutExtent exceeds paintExtent"。字号随 textScale 长大时 extent
    // 同步变大，所以这里的高度必须从 extent 反推，不能用写死的 38。
    final rowHeight = (extent - bottomPadding).clamp(barHeight, 200.0);

    // 顶部分类玻璃拟态（2026-12-09 用户令「顶部分类也要玻璃」）：与底部
    // 导航同一套毛玻璃半透明 + 高光描边，随主题同色（紫红/中国红走色板，
    // 常规深色走深紫，浅色走画布色）；墨水屏实色白不跑模糊。
    final bgPalette = eink ? null : activeBackgroundPalette();
    final glassFill =
        bgPalette?.dialog ?? (dark ? moyiSheetFill : palette.canvas);
    final glassBar = DecoratedBox(
      decoration: BoxDecoration(
        gradient: eink
            ? null
            : LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  glassFill.withValues(alpha: dark ? 0.62 : 0.72),
                  glassFill.withValues(alpha: dark ? 0.45 : 0.58),
                ],
              ),
        color: eink ? Colors.white : null,
        border: Border(
          bottom: BorderSide(
            color: eink
                ? Colors.black
                : (bgPalette?.ink ?? Colors.white).withValues(
                    alpha: dark ? 0.22 : 0.5,
                  ),
            width: 0.8,
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.only(bottom: bottomPadding),
        child: SizedBox(
          height: rowHeight,
          child: LayoutBuilder(
            builder: (context, constraints) {
              // 网盘档不进横滑区：钉在分类行右端固定显示（用户
              // 2026-11-28 令「把网盘添加到右上角分类旁边」——此前
              // 它是第八档，手机上被挤出右缘只露半个字）。下标与
              // 选中语义仍按全表走（home_provider 按标签对位），
              // 滚动区只是不再画它，行里不会出现两个网盘入口。
              final panIndex = categories.indexWhere(
                (c) => c.label == panHomeCategoryLabel,
              );
              final scrollIndices = [
                for (var i = 0; i < categories.length; i++)
                  // 影视区固定显示（2026-12-13 用户令）：不依赖站点/
                  // 合集安装才出现，没装站点也显影视区入口。
                  if (i != panIndex) i,
              ];
              // 固定钮占的宽度：网盘两字在未选中字号下的宽 + 左右
              // 留白与分隔线，让滚动区的间隔平摊只算剩下的空间。
              var panReserve = 0.0;
              if (panIndex >= 0) {
                final painter = TextPainter(
                  text: TextSpan(
                    text: categories[panIndex].displayLabel,
                    style: _labelStyle(false, palette),
                  ),
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                  maxLines: 1,
                )..layout();
                panReserve = painter.width + 10 + 1 + 8;
                painter.dispose();
              }
              final gap = _gapWidth(
                context,
                constraints.maxWidth - panReserve,
                palette,
                [for (final i in scrollIndices) categories[i]],
              );
              return Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.only(
                        left: sidePadding,
                        right: panIndex >= 0 ? 4 : sidePadding,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (
                            var pos = 0;
                            pos < scrollIndices.length;
                            pos++
                          ) ...[
                            if (pos > 0) SizedBox(width: gap),
                            _tab(
                              scrollIndices[pos],
                              rowHeight,
                              duration,
                              palette,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (panIndex >= 0) ...[
                    Container(
                      width: 1,
                      height: 22,
                      color: dark
                          ? Colors.white24
                          : palette.muted.withValues(alpha: 0.35),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(
                        left: 10,
                        right: sidePadding,
                      ),
                      child: _tab(panIndex, rowHeight, duration, palette),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
    return SwipeStationary(
      // 分类条也钉在屏幕上：横滑时应该只有内容在走（短剧页的顶栏就在滑动区
      // 外面）。否则它会连内容一起移出 68% 屏宽再滑回，看起来像整页换掉。
      child: eink
          ? glassBar
          : ClipRect(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: glassBar,
              ),
            ),
    );
  }

  /// tab 之间的间隔。
  ///
  /// 官方 `avb` = 20dp 是「条带一定放不下」的前提下的值。本地七个分类在手机宽
  /// 上放得下，此时右边露出来的空白是剩余空间，跟 padding 无关——所以要把它按
  /// 间隔平摊，首个 tab 的左缘与末位 tab 的右缘才同时落在 [sidePadding] 竖线上。
  /// 摊得太多（桌面宽窗）就封顶到 [maxExtraSpacing]，宁可留一边空白也不要把分类
  /// 扯散。
  double _gapWidth(
    BuildContext context,
    double availableWidth,
    HomePalette palette,
    List<HomeCategory> scrollCategories,
  ) {
    final gaps = scrollCategories.length - 1;
    if (gaps <= 0 || !availableWidth.isFinite) return tabSpacing;

    // 每个 tab 的宽度就是它那行字的宽度（Center 在 Row 里收缩包裹），用同一个
    // TextStyle + textScaler 量出来才算得准。
    final scaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);
    var contentWidth = 0.0;
    for (final category in scrollCategories) {
      final painter = TextPainter(
        text: TextSpan(
          text: category.label,
          style: _labelStyle(
            categories.indexOf(category) == selectedIndex,
            palette,
          ),
        ),
        textDirection: textDirection,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      contentWidth += painter.width;
      painter.dispose();
    }

    final spare =
        availableWidth - 2 * sidePadding - contentWidth - gaps * tabSpacing;
    if (spare <= 0) return tabSpacing;
    return tabSpacing + (spare / gaps).clamp(0.0, maxExtraSpacing);
  }

  TextStyle _labelStyle(bool selected, HomePalette palette) => TextStyle(
    fontSize: selected ? selectedSize : unselectedSize,
    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
    color: activeBackgroundPalette() != null
        ? (selected
              ? activeBackgroundPalette()!.ink
              : activeBackgroundPalette()!.muted)
        : (selected
              ? (dark ? Colors.white : palette.ink)
              : (dark ? Colors.white.withValues(alpha: 0.72) : palette.muted)),
    height: 1,
  );

  Widget _tab(
    int index,
    double rowHeight,
    Duration duration,
    HomePalette palette,
  ) {
    final selected = index == selectedIndex;
    final category = categories[index];
    return Semantics(
      selected: selected,
      button: true,
      label: category.displayLabel,
      excludeSemantics: true,
      onTap: () => onSelect(index),
      child: GestureDetector(
        key: ValueKey('home_category_$index'),
        behavior: HitTestBehavior.opaque,
        onTap: () => onSelect(index),
        // 官方书城顶栏不画指示器：`alx.xml` 把 `aup`(指示器高度) 设成 0，
        // `SlidingTabLayout.onDraw` 只在 `s > 0` 时绘制。
        //
        // 选中态只差「字号 + 透明度」：`s0()` 对每一项都调 `setTypeface(a(1))`
        // （`R5 = getInt(53, 2)` 让 `z` 恒为真），所以两态都是粗体；未选中项再叠加
        // `alpha = a6` = 0.4（`avr`，`L2048 getFloat(55, 0.4f)`）。
        child: SizedBox(
          height: rowHeight,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedDefaultTextStyle(
                duration: duration,
                curve: Curves.easeOutCubic,
                style: _labelStyle(selected, palette),
                child: Text(category.displayLabel),
              ),
              const SizedBox(height: 5),
              AnimatedContainer(
                duration: duration,
                curve: Curves.easeOutCubic,
                width: 16,
                height: 2.5,
                decoration: BoxDecoration(
                  color: selected
                      ? (activeBackgroundPalette()?.accent ??
                            (dark ? moyiGold : palette.ink))
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Note: pinned header 必须把主题算进 shouldRebuild — 见
  // .agents/notes/implemented/bug-fix/2026-09-18-home-geometry-and-backup.md
  @override
  bool shouldRebuild(HomeTabBarDelegate oldDelegate) =>
      selectedIndex != oldDelegate.selectedIndex ||
      extent != oldDelegate.extent ||
      onSelect != oldDelegate.onSelect ||
      categories != oldDelegate.categories ||
      dark != oldDelegate.dark ||
      eink != oldDelegate.eink ||
      oled != oldDelegate.oled;
}
