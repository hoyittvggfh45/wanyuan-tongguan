import 'dart:math' as math;

import 'package:flutter/painting.dart';

/// How the picture is fitted into [PlayerVideoLayout.viewport].
///
/// The official client has one helper for both surfaces, `cq3/o`
/// (VideoViewHelper), and picks a display mode per source:
///
/// * mode 4 (`cq3/o.java:181`) fills the frame and lets the overflow be
///   cropped — the feed card's default;
/// * mode 1 (`:73-77`) pins the picture to the frame's width instead, which a
///   landscape-wide source gets (`:201-226`), and which `o.a.a` also forces for
///   a non-vertical source (`:275-346`).
enum VideoFit {
  /// Official feed-card fitting: fill the frame unless the source is
  /// landscape-wide. Needs an ancestor that clips the overflow (the card's 12dp
  /// `ClipRRect` plus the hard-edged `Stack` inside the layer).
  fillFrame,

  /// Keep the whole picture inside the frame. The full page player uses this:
  /// its panel shrinks the viewport, so filling would crop the picture under
  /// the sheet.
  contain,

  /// 拉伸铺满（用户 2026-12-19 令所有区域可拉伸播放）：不按比例，
  /// 画面矩形恒等于视口，横竖都拉满。
  fill,
}

/// All rectangles use the player's root Stack coordinates. Vertical insets are
/// applied here once, rather than combining a SafeArea with another inset
/// subtraction; the picture deliberately keeps the full window width (see
/// [calculate]).
class PlayerVideoLayout {
  final Rect viewport;
  final Rect video;
  final double availableHeight;

  const PlayerVideoLayout._(this.viewport, this.video, this.availableHeight);

  /// Official `ShortVideoCropConfig.landscapeRatio` default
  /// (`ShortVideoCropConfig.java:105-109`). At or above this width/height ratio
  /// the client stops filling the frame and pins the picture to the frame's
  /// width instead (`cq3/o.java:201-226`, logged as 「DisplayMode@横版片源」).
  static const double landscapeRatio = 1.666;

  /// 横版片源的视频盒一律按 16:9 排，不跟 20:9 / 4:3 的真实比例走：否则每条
  /// 剧的盒子高矮不一，分屏上下两块还跟着跳。尺寸未知时也按它占位。
  /// 这只管**分屏盒子**的形状；整屏画面在尺寸未知时铺满视口（见 [calculate]），
  /// 两者口径不同，不是同一层兜底。
  static const double landscapeBoxRatio = 16 / 9;

  static const double splitDividerExtent = 18;
  static const double _sidePanelWidth = 390;
  static const double _minimumSidePanelWidth = 320;
  static const double _minimumSideVideoWidth = 360;

  /// Both panes need usable space; a short landscape phone is not a tablet.
  static bool canAutoSplitSideways({
    required Size window,
    required EdgeInsets insets,
  }) =>
      window.width > window.height &&
      window.width - insets.horizontal >=
          _minimumSideVideoWidth +
              splitDividerExtent +
              _minimumSidePanelWidth &&
      window.height - insets.vertical >= 480;

  static double clampSideSplitRatio(double ratio, double availableWidth) {
    if (availableWidth <= splitDividerExtent) return .5;
    final space = availableWidth - splitDividerExtent;
    final videoMinimum = math.min(_minimumSideVideoWidth, space * .45);
    final panelMinimum = math.min(_minimumSidePanelWidth, space * .4);
    return ratio.clamp(
      (videoMinimum + splitDividerExtent) / availableWidth,
      (availableWidth - panelMinimum) / availableWidth,
    );
  }

  /// The size to lay out with: the decoder's own once it is known, otherwise
  /// the 9:16 fallback the feed card shows its cover at. Only [fillsFrame]
  /// still asks for it; the boxes no longer do (see [splitTopHeight]).
  static Size sourceSize(Size videoSize) =>
      videoSize.width > 0 && videoSize.height > 0
      ? videoSize
      : const Size(9, 16);

  /// Whether [VideoFit.fillFrame] actually fills (and crops) for this source.
  ///
  /// A wide source is demoted to fit-width, so the whole picture — including
  /// its burnt in captions — stays visible. An unknown size resolves to 9:16
  /// through [sourceSize]: until the decoder reports its own geometry the source
  /// is assumed portrait, which only decides *this* predicate (the stage box in
  /// [calculate] still fills the viewport). [calculate]'s `forceFill` skips
  /// this demotion for surfaces that must fill no matter the source shape.
  static bool fillsFrame(Size videoSize) {
    final source = sourceSize(videoSize);
    return source.width / source.height < landscapeRatio;
  }

  /// The fit the surface should actually use.
  ///
  /// **偏离官方（用户令，2026-11-30 镜像批补令一）**：官方
  /// `cq3/o.d()` 在 wide screen 时强制 `DISPLAY_MODE_ASPECT_FIT`
  /// (mode 3)，横屏全屏永远居中完整显示；用户令「播放画面默认
  /// 铺满画框、扩展到上下灰白区」后改为**只看 [fillScreen]**：
  /// 撑满开（含默认）就全屏也铺满裁切，撑满关才完整显示。
  /// [fullScreen] 参数保留只为既有调用方签名不变，不再参与判定；
  /// 官方 #59 的糊化顾虑由用户令覆盖，用户可随时在播放器里切回
  /// 完整画面（存值优先）。
  static VideoFit fitFor({
    required bool fillScreen,
    required bool fullScreen,
  }) => fillScreen ? VideoFit.fillFrame : VideoFit.contain;

  /// 面板展开时占整窗的比例。未知尺寸按 16:9 占位，所以跟横版一样给 .64。
  static double panelFractionFor(Size videoSize) =>
      videoSize.width <= 0 ||
          videoSize.height <= 0 ||
          videoSize.height <= videoSize.width
      ? .64
      : .55;

  /// 上下分屏时上半区（视频盒）的高度。
  ///
  /// 横版片源（含尺寸未知）一律按 [landscapeBoxRatio] 排：盒高只取决于
  /// 宽度，20:9 与 4:3 的片子也落在同一个盒里（画面自己留黑边），不会
  /// 因为真实比例不同而高矮不一。竖屏片源最多 4:3，给下半区留出足够
  /// 空间。最终再夹到可用高度的 22%–50%，保证画面和面板都可用。
  static double splitTopHeight({
    required Size window,
    required EdgeInsets insets,
    required Size videoSize,
  }) {
    final availableWidth = math.max(0.0, window.width - insets.horizontal);
    final availableHeight = math.max(
      0.0,
      window.height - insets.top - insets.bottom,
    );
    if (availableWidth <= 0 || availableHeight <= 0) return 0;
    final known = videoSize.width > 0 && videoSize.height > 0;
    final aspect = known
        ? videoSize.width / videoSize.height
        : landscapeBoxRatio;
    final desired = aspect >= 1
        ? availableWidth / landscapeBoxRatio
        : math.min(availableWidth * 4 / 3, availableHeight * .42);
    final minimum = math.min(
      availableHeight * .5,
      math.max(96.0, availableHeight * .22),
    );
    return desired.clamp(minimum, availableHeight * .5);
  }

  /// 左右分栏时左侧视频区的宽度。
  ///
  /// Prefer the official detail pane's 390dp, while keeping both panes usable.
  static double splitLeftWidth({
    required Size window,
    required EdgeInsets insets,
  }) {
    final availableWidth = math.max(0.0, window.width - insets.horizontal);
    if (availableWidth <= 0) return 0;
    // Explicit split on a short phone keeps its compact pane proportions.
    if (!canAutoSplitSideways(window: window, insets: insets)) {
      final panelFraction = availableWidth < 720 ? .44 : .38;
      final panelWidth = math.min(360.0, availableWidth * panelFraction);
      return (availableWidth - panelWidth).clamp(
        availableWidth * .45,
        availableWidth * .68,
      );
    }
    final ratio = clampSideSplitRatio(
      (availableWidth - _sidePanelWidth) / availableWidth,
      availableWidth,
    );
    return math.max(0.0, availableWidth * ratio - splitDividerExtent);
  }

  static PlayerVideoLayout calculate({
    required Size window,
    required EdgeInsets insets,
    required Size videoSize,
    required VideoFit fit,
    double panelFraction = 0,
    double? restingPanelFraction,
    bool fullScreen = false,
    bool compact = false,
    // fillFrame 时跳过 fillsFrame 的横版降级、恒按 max scale 铺满裁切：
    // 首页 feed 卡的手机形态要求横屏片源也铺满（与魔蚁全屏流一致），
    // 卡片自带 ClipRRect，裁掉的部分不出画面。默认 false，其余调用方
    // 行为不变；桌面 wide 形态走 contain，不传它。
    bool forceFill = false,
  }) {
    final availableHeight = math.max(0.0, window.height - insets.top);
    final fraction = panelFraction.clamp(0.0, 1.0);
    final rest = (restingPanelFraction ?? panelFractionFor(videoSize)).clamp(
      .1,
      1.0,
    );
    final transition = (fraction / rest).clamp(0.0, 1.0);
    // compact = 分屏里的独立视频盒：盒内没有底部信息层，44/163 的边距
    // 必须跳过，否则画面会被压到盒子上半部。
    final top =
        insets.top + (fullScreen || compact ? 0 : 44) * (1 - transition);
    // Leave the episode information and transport below the picture so burnt
    // in subtitles remain visible. These margins don't jump when chrome hides.
    final bottom =
        (insets.bottom + (fullScreen || compact ? 0 : 163)) * (1 - transition) +
        availableHeight * fraction;
    // 画面按**整窗宽度**居中：横握时挖孔/摄像头那一侧只占掉控件的安全区，
    // 不能从画面里挖掉一条——否则画面会被推到另一侧、黑边一宽一窄（B站
    // 的横屏画面同样铺满整屏，只有控件让开安全区）。竖屏 left/right 恒为
    // 0，这条只在横屏带挖孔的设备上有差别。
    final viewport = Rect.fromLTWH(
      0,
      top,
      window.width,
      math.max(0.0, window.height - top - bottom),
    );
    // 拉伸铺满：画面矩形恒等于视口，不看源比例。
    if (fit == VideoFit.fill) {
      return PlayerVideoLayout._(viewport, viewport, availableHeight);
    }
    // 尺寸未知时画面直接铺满视口：盒子的形状改由屏幕决定，封面按 cover
    // 铺进去就是整块，而不是一条 9:16 的竖图。首帧到达后再按解码尺寸。
    if (videoSize.width <= 0 || videoSize.height <= 0) {
      return PlayerVideoLayout._(viewport, viewport, availableHeight);
    }
    final source = videoSize;
    // Filling scales until both axes cover the frame, so the caller has to clip
    // the overflow; fitting keeps the whole picture inside instead. forceFill
    // keeps the max scale even for a landscape-wide source.
    final scale = fit == VideoFit.fillFrame && (forceFill || fillsFrame(source))
        ? math.max(
            viewport.width / source.width,
            viewport.height / source.height,
          )
        : math.min(
            viewport.width / source.width,
            viewport.height / source.height,
          );
    final size = Size(source.width * scale, source.height * scale);
    return PlayerVideoLayout._(
      viewport,
      Rect.fromCenter(
        center: viewport.center,
        width: size.width,
        height: size.height,
      ),
      availableHeight,
    );
  }
}
