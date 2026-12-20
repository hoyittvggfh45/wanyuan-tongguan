import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/bottom_nav_prefs.dart';
import 'colorful_nav_icon.dart';
import 'editable_bottom_nav_bar.dart';
import 'test_nav_core.dart';

export 'test_nav_core.dart' show TestNavCore;

/// 弧形导航（2026-12-15 用户令，照相机变焦半圆弧形；2026-12-16
/// 用户令鉴权版也要支持切换，双版可切换、测试版默认此栏）：
/// 底栏只留三个页签 首页 | 短剧流（中间播放圆钮）| 我的；
/// 长按中间播放圆钮弹出半圆弧形导航，其余全部页签沿弧排布，
/// 弧两端与底导航栏左右两边齐（不靠手机屏幕边缘）；取消
/// 松手消失：松手弧形导航留着，手动滑动弧/页签转动选页签，
/// 滑到哪个页签页面就实时显示哪个页签，松手吸附顶心、弧
/// 不消失，点页签直达收起、点空白收起（2026-12-15 用户令）。支持
/// 360 度来回滑动旋转：转过头尾自动绕回、一直转一直换页签，
/// 反向滑即反向转回（2026-12-15 用户令）。图标上方不显
/// 页签大字（2026-12-15 用户令）；页签名称按弧度排在
/// 内圈（图标内侧朝圆心方向、沿弧切线转角），外圈不
/// 显示名称（2026-12-15 用户令）。双版都可切换到此栏
/// （鉴权版默认分组导航、测试版默认弧形导航），切换入口在
/// 底部导航管理与插件市场内核区，当场生效不用重启。
///
/// 弧上页签（底栏三页签之外的全部）：短剧是短剧区列表，
/// 中间圆钮是短剧全屏流，两入口不混（既定口径）。
/// 弧上页签/颜色/几何口径全部由导航核心持有
/// （test_nav_core.dart），这里只留兼容别名供既有引用。
const List<String> kArcNavTabIds = TestNavCore.tabIds;

const Map<String, String> kArcNavLabelOverrides = TestNavCore.labelOverrides;

String arcNavLabel(String id) =>
    kArcNavLabelOverrides[id] ?? bottomNavTabDef(id).label;

const Map<String, Color> kArcNavTabColors = TestNavCore.tabColors;

Color arcNavTabColor(String id) => TestNavCore.colorOf(id);

const double kArcNavVerticalScale = TestNavCore.verticalScale;

const double kArcNavSideInset = TestNavCore.sideInset;

double arcNavRadiusForWidth(
  double width, {
  double sideInset = kArcNavSideInset,
}) => TestNavCore.radiusForWidth(width, inset: sideInset);

double arcNavWrappedDelta(double index, double rotation) =>
    TestNavCore.wrappedDelta(index, rotation);

int arcNavApexIndex(double rotation) => TestNavCore.apexIndexFor(rotation);

const double kArcNavLabelInnerOffset = TestNavCore.labelInnerOffset;

Offset arcNavInnerLabelCenter(Offset center, Offset iconPos) =>
    TestNavCore.innerLabelCenter(center, iconPos);

double arcNavLabelRotation(double angle, double radius, double vRadius) =>
    TestNavCore.labelRotation(angle, radius, vRadius);

class ArcBottomNavBar extends StatefulWidget {
  const ArcBottomNavBar({
    super.key,
    required this.selectedId,
    required this.selectedColor,
    required this.unselectedColor,
    required this.indicatorColor,
    required this.onSelect,
    this.onSelectDrama,
    this.arcSideInset = kArcNavSideInset,
    this.navState = BottomNavState.defaults,
  });

  /// 底栏偏好（隐藏集）：首页/我的隐藏在弧形栏同样生效。
  final BottomNavState navState;

  final String selectedId;
  final Color selectedColor;
  final Color unselectedColor;
  final Color indicatorColor;
  final ValueChanged<String> onSelect;

  /// 短剧双入口：true=中间圆钮全屏流，false=弧上短剧区列表。
  final ValueChanged<bool>? onSelectDrama;

  /// 弧两端内缩：与底导航栏左右两边齐（浮动栏 16、通栏 0）。
  final double arcSideInset;

  @override
  State<ArcBottomNavBar> createState() => _ArcBottomNavBarState();
}

class _ArcBottomNavBarState extends State<ArcBottomNavBar> {
  /// 导航核心：开合/旋转/顶心/吸附唯一状态源，本组件只
  /// 渲染底栏、把手势转发给核心（核心替换散状态）。
  late final TestNavCore _core = TestNavCore(selectedId: widget.selectedId);
  OverlayEntry? _arcEntry;

  bool get _arcOpen => _core.isOpen;

  @override
  void didUpdateWidget(ArcBottomNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedId != widget.selectedId) {
      // 外部切页同步进核心；滑动切页的回声（选中=顶心）
      // 核心内部忽略，不吸附连续旋转。
      _core.syncSelected(widget.selectedId);
    }
  }

  @override
  void dispose() {
    _arcEntry?.remove();
    _arcEntry = null;
    _core.dispose();
    super.dispose();
  }

  void _selectTab(String id) {
    if (id == 'drama') {
      final handler = widget.onSelectDrama;
      if (handler != null) {
        handler(false);
      } else {
        widget.onSelect('drama');
      }
    } else {
      widget.onSelect(id);
    }
  }

  /// 核心顶心变化才切页（滑到哪个页签显示哪个）。
  void _onCoreApex(String? id) {
    if (id != null) _selectTab(id);
  }

  void _openArc() {
    if (_arcOpen) return;
    _core.open(widget.selectedId);
    final overlay = Overlay.of(context);
    _arcEntry = OverlayEntry(
      builder: (context) => _ArcDial(
        core: _core,
        accent: widget.selectedColor,
        sideInset: widget.arcSideInset,
        onRotateSelect: _selectTab,
        onPick: (id) {
          _selectTab(id);
          _closeArc();
        },
        onClose: _closeArc,
      ),
    );
    overlay.insert(_arcEntry!);
    if (mounted) setState(() {});
  }

  void _closeArc() {
    _core.close();
    _arcEntry?.remove();
    _arcEntry = null;
    if (mounted) setState(() {});
  }

  void _selectCenterDrama() {
    final handler = widget.onSelectDrama;
    if (handler != null) {
      handler(true);
    } else {
      widget.onSelect('drama');
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 64,
      child: Row(
        children: [
          if (!widget.navState.hidden.contains('home'))
            Expanded(child: _slot('home')),
          Expanded(child: _centerSlot()),
          if (!widget.navState.hidden.contains('mine'))
            Expanded(child: _slot('mine')),
        ],
      ),
    );
  }

  Widget _slot(String id) {
    final def = bottomNavTabDef(id);
    final selected = id == widget.selectedId;
    final color = selected ? widget.selectedColor : widget.unselectedColor;
    return InkWell(
      key: Key('arc_nav_$id'),
      onTap: () {
        _closeArc();
        widget.onSelect(id);
      },
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
            decoration: BoxDecoration(
              color: selected ? widget.indicatorColor : Colors.transparent,
              borderRadius: BorderRadius.circular(16),
            ),
            child: ColorfulNavIcon(id: id, size: 26, selected: selected),
          ),
          const SizedBox(height: 2),
          Text(
            def.label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  /// 中间播放圆钮：点按短剧全屏流，长按弹出弧形导航；
  /// 长按滑动可转动，松手弧形导航不消失（取消松手消失），
  /// 之后手动滑动弧/页签选页签，点页签或点空白才收起。
  Widget _centerSlot() {
    final selected = widget.selectedId == 'drama';
    return GestureDetector(
      key: const Key('arc_nav_drama_center'),
      behavior: HitTestBehavior.opaque,
      onTap: () {
        _closeArc();
        _selectCenterDrama();
      },
      onLongPressStart: (_) => _openArc(),
      onLongPressMoveUpdate: (details) => _onCoreApex(
        _core.rotateByLongPressPixels(
          details.offsetFromOrigin.dx,
          MediaQuery.sizeOf(context).width,
        ),
      ),
      // 取消松手消失（用户令）：松手弧留着、吸附到顶心页签，
      // 改手动滑动弧/页签继续选，点页签/点空白才收起。
      onLongPressEnd: (_) => _onCoreApex(_core.snapToApex()),
      onLongPressCancel: () => _onCoreApex(_core.snapToApex()),
      child: Semantics(
        button: true,
        label: '短剧流，长按打开弧形导航',
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              key: const Key('arc_nav_drama_center_circle'),
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    arcNavTabColor(
                      'drama',
                    ).withValues(alpha: selected || _arcOpen ? 0.85 : 0.6),
                    const Color(
                      0xFFFF8A3D,
                    ).withValues(alpha: selected || _arcOpen ? 0.85 : 0.6),
                  ],
                ),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.45),
                  width: 0.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: widget.selectedColor.withValues(alpha: 0.25),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: const Icon(
                LucideIcons.play,
                size: 24,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '短剧流',
              style: TextStyle(
                fontSize: 11,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? widget.selectedColor : widget.unselectedColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 半圆弧形转盘：只渲染导航核心状态、手势转发核心。
/// 圆心在底栏中间圆钮处，弧两端与底导航栏左右两边齐
/// （不靠手机屏幕边缘）；浅弧两侧稍圆，页签沿上半弧
/// 排布，顶心为当前页签。360 度来回手动滑动旋转，页面
/// 实时跟着顶心变；松手不消失、吸附顶心，点页签直达
/// 收起、点空白收起。图标上方不显大字，名称按弧度排
/// 内圈，外圈无名称。全部透明不模糊。
class _ArcDial extends StatelessWidget {
  const _ArcDial({
    required this.core,
    required this.accent,
    required this.sideInset,
    required this.onRotateSelect,
    required this.onPick,
    required this.onClose,
  });

  /// 导航核心（唯一状态源）。
  final TestNavCore core;
  final Color accent;

  /// 弧两端内缩，与底导航栏左右两边齐。
  final double sideInset;

  /// 转动中顶心页签变化即回调切页（滑到哪个显示哪个）。
  final ValueChanged<String> onRotateSelect;

  /// 点弧上页签：切页并收起。
  final ValueChanged<String> onPick;

  /// 点空白：收起转盘，停在已滑到的页签（松手不收起）。
  final VoidCallback onClose;

  void _onApex(String? id) {
    if (id != null) onRotateSelect(id);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: core,
      builder: (context, _) {
        final size = MediaQuery.sizeOf(context);
        final bottomInset = MediaQuery.paddingOf(context).bottom;
        // 圆心对准底栏中间圆钮：约距屏底 64。
        final center = Offset(size.width / 2, size.height - bottomInset - 64);
        // 弧两端与导航栏两边齐：半径=(屏宽-两侧内缩)/2。
        final radius = TestNavCore.radiusForWidth(size.width, inset: sideInset);
        final vRadius = radius * TestNavCore.verticalScale;
        return Material(
          type: MaterialType.transparency,
          child: Stack(
            children: [
              // 弧外空白：点按收起；手动拖动转动，松手不消失。
              Positioned.fill(
                child: GestureDetector(
                  key: const Key('arc_dial_backdrop'),
                  behavior: HitTestBehavior.opaque,
                  onTap: onClose,
                  onPanStart: (d) => core.panStart(d.globalPosition, center),
                  onPanUpdate: (d) =>
                      _onApex(core.panUpdate(d.globalPosition, center)),
                  onPanEnd: (_) => _onApex(core.snapToApex()),
                  onPanCancel: () => _onApex(core.snapToApex()),
                  // 全部透明：不要模糊、不要罩层，底下页面
                  // 原样清晰透出，只浮弧线/刻度/页签本身。
                  child: const SizedBox.expand(),
                ),
              ),
              // 弧线 + 刻度（照相机变焦弧）。
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _ArcTicksPainter(
                      center: center,
                      radius: radius,
                      vRadius: vRadius,
                      rotation: core.rotation,
                      step: TestNavCore.step,
                      accent: accent,
                    ),
                  ),
                ),
              ),
              // 图标上方不显大字；名称内圈，外圈无名称。
              for (var i = 0; i < TestNavCore.tabIds.length; i++)
                ..._arcItem(i, center, radius, vRadius),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _arcItem(int i, Offset center, double radius, double vRadius) {
    final id = TestNavCore.tabIds[i];
    // 位置/角度/环形距离全由核心算，超出可见范围不画。
    final geo = core.itemGeometry(i, center, radius, vRadius);
    if (geo == null) return const [];
    final pos = geo.pos;
    final angle = geo.angle;
    final dist = geo.dist;
    final apex = i == core.apexIndex;
    final scale = (1.25 - dist * 0.16).clamp(0.72, 1.25);
    final opacity = (1.0 - dist * 0.22).clamp(0.35, 1.0);
    const itemSize = 64.0;
    final labelPos = arcNavInnerLabelCenter(center, pos);
    const labelWidth = 72.0;
    const labelHeight = 20.0;
    return [
      Positioned(
        left: pos.dx - itemSize / 2,
        top: pos.dy - itemSize / 2,
        width: itemSize,
        height: itemSize,
        child: Opacity(
          opacity: opacity,
          child: Transform.scale(
            scale: scale,
            child: GestureDetector(
              key: Key('arc_dial_$id'),
              behavior: HitTestBehavior.opaque,
              onTap: () => onPick(id),
              onPanStart: (d) => core.panStart(d.globalPosition, center),
              onPanUpdate: (d) =>
                  _onApex(core.panUpdate(d.globalPosition, center)),
              onPanEnd: (_) => _onApex(core.snapToApex()),
              onPanCancel: () => _onApex(core.snapToApex()),
              child: Center(
                child: Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    // 全部透明：圆底只染该签专属色的极淡一层
                    // （顶心稍浓+光晕），底下页面仍清晰透出，
                    // 靠彩色图标+同色描边认页签。
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        arcNavTabColor(id).withValues(alpha: apex ? 0.5 : 0.2),
                        arcNavTabColor(
                          id,
                        ).withValues(alpha: apex ? 0.22 : 0.06),
                      ],
                    ),
                    border: Border.all(
                      color: arcNavTabColor(
                        id,
                      ).withValues(alpha: apex ? 1 : 0.65),
                      width: apex ? 1.6 : 1,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: arcNavTabColor(
                          id,
                        ).withValues(alpha: apex ? 0.6 : 0.28),
                        blurRadius: apex ? 16 : 8,
                      ),
                    ],
                  ),
                  child: ColorfulNavIcon(id: id, size: 30, selected: apex),
                ),
              ),
            ),
          ),
        ),
      ),
      // 名称内圈（用户令）：中心朝圆心内收、沿弧切线转角，
      // 外圈不出现名称；不挡手势（点选/拖转走图标与背景）。
      Positioned(
        left: labelPos.dx - labelWidth / 2,
        top: labelPos.dy - labelHeight / 2,
        width: labelWidth,
        height: labelHeight,
        child: IgnorePointer(
          child: Opacity(
            opacity: opacity,
            child: Transform.rotate(
              angle: arcNavLabelRotation(angle, radius, vRadius),
              child: Transform.scale(
                scale: scale,
                child: Text(
                  arcNavLabel(id),
                  key: Key('arc_dial_label_$id'),
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: apex ? FontWeight.w700 : FontWeight.w500,
                    color: apex
                        ? Colors.white
                        : Colors.white.withValues(alpha: 0.85),
                    shadows: const [Shadow(blurRadius: 8, color: Colors.black)],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ];
  }
}

/// 弧线 + 刻度绘制：主弧线、细刻度随旋转量走、顶心红点标记
/// （照相机变焦弧顶心白点 + 当前刻度高亮）。
class _ArcTicksPainter extends CustomPainter {
  const _ArcTicksPainter({
    required this.center,
    required this.radius,
    required this.vRadius,
    required this.rotation,
    required this.step,
    required this.accent,
  });

  final Offset center;
  final double radius;
  final double vRadius;
  final double rotation;
  final double step;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCenter(
      center: center,
      width: radius * 2,
      height: vRadius * 2,
    );
    // 主弧线（上半弧，纵向压扁的浅弧）。
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = Colors.white.withValues(alpha: 0.85);
    canvas.drawArc(rect, math.pi, math.pi, false, arcPaint);

    // 细刻度：每 1/4 页签间隔一刻，随旋转量平移，营造转盘感；
    // 整页签位刻度更长。
    final tickPaint = Paint()
      ..strokeWidth = 1.2
      ..color = Colors.white.withValues(alpha: 0.55);
    // 刻度同 360 度循环：一整圈页签位刻度，环形差定位，
    // 转多少圈刻度都跟着绕。
    final totalTicks = kArcNavTabIds.length * 4;
    for (var t = 0; t < totalTicks; t++) {
      final angle = -math.pi / 2 + arcNavWrappedDelta(t / 4, rotation) * step;
      if ((angle + math.pi / 2).abs() > 1.5) continue;
      final major = t % 4 == 0;
      final tickLen = major ? 12.0 : 7.0;
      canvas.drawLine(
        Offset(
          center.dx + (radius - tickLen) * math.cos(angle),
          center.dy +
              (vRadius - tickLen * kArcNavVerticalScale) * math.sin(angle),
        ),
        Offset(
          center.dx + radius * math.cos(angle),
          center.dy + vRadius * math.sin(angle),
        ),
        tickPaint,
      );
    }

    // 顶心标记点。
    canvas.drawCircle(
      Offset(center.dx, center.dy - vRadius),
      4.5,
      Paint()..color = Colors.white,
    );
    canvas.drawCircle(
      Offset(center.dx, center.dy - vRadius),
      2.2,
      Paint()..color = accent,
    );
  }

  @override
  bool shouldRepaint(_ArcTicksPainter old) =>
      old.center != center ||
      old.radius != radius ||
      old.vRadius != vRadius ||
      old.rotation != rotation ||
      old.accent != accent;
}
