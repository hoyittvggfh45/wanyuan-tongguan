import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';

/// 弧形导航核心（2026-12-16 用户令：测试版的导航做一个
/// 核心来替换；同日用户令鉴权版也要支持切换）。
///
/// 此前弧形导航的开合、旋转量、顶心页签、长按基准、
/// 吸附与几何计算散在底栏组件和转盘组件两处状态里，外部
/// 切页时转盘还拿着打开那一刻的旧选中页签。现在全部收进
/// 本核心：核心是唯一状态源（[ChangeNotifier]），底栏与
/// 转盘只渲染核心状态、把手势转发给核心，核心算出顶心
/// 页签变化再回报切页。双版共用：测试版默认弧形导航、
/// 鉴权版默认分组导航，用户可自由切换。
///
/// 既定口径不变：底栏三页签 首页|短剧流|我的；长按中间
/// 圆钮弹出弧形导航，松手不消失，手动滑动转动选页签，
/// 360 度来回循环，点页签/点空白收起；弧两端与导航栏
/// 两边齐、不靠屏幕边缘；名称按弧度排内圈、外圈不显。
class TestNavCore extends ChangeNotifier {
  TestNavCore({required String selectedId})
    : _rotation = _indexOf(selectedId).toDouble(),
      _longPressBase = _indexOf(selectedId).toDouble(),
      _apexIndex = apexIndexFor(_indexOf(selectedId).toDouble());

  /// 弧上页签：底栏三页签之外的全部页签。短剧是短剧区
  /// 列表，中间圆钮是短剧全屏流，两入口不混。
  static const List<String> tabIds = <String>[
    'drama',
    'film',
    'actress',
    'cloud',
    'live',
    'novel',
    'comic',
    'listen',
    'library',
  ];

  /// 弧上显示名覆盖（影视在导航里叫「点播」）。
  static const Map<String, String> labelOverrides = <String, String>{
    'film': '点播',
  };

  /// 每页签专属图标色：弧上与底栏三签同色认签。
  static const Map<String, Color> tabColors = <String, Color>{
    'home': Color(0xFFFFB020),
    'drama': Color(0xFFFF4D6D),
    'film': Color(0xFF4DA3FF),
    'actress': Color(0xFFFF7AC6),
    'cloud': Color(0xFF38C8D8),
    'live': Color(0xFFFF7043),
    'novel': Color(0xFF9B7BFF),
    'comic': Color(0xFF4CD07D),
    'listen': Color(0xFF26C6A2),
    'library': Color(0xFFD9A45B),
    'mine': Color(0xFF9FB4CC),
  };

  /// 弧的纵向压扁比：浅弧、两侧稍圆，顶心不顶屏幕中部。
  static const double verticalScale = 0.74;

  /// 弧两端与底导航栏左右两边的对齐内缩（浮动栏留白 16）。
  static const double sideInset = 16;

  /// 相邻页签在弧上的角度间隔（弧度，约 24°）。
  static const double step = 0.42;

  /// 页签名称内圈偏移：名称中心沿圆心方向比图标中心内收。
  static const double labelInnerOffset = 38;

  static int _indexOf(String id) {
    final idx = tabIds.indexOf(id);
    return idx < 0 ? 0 : idx;
  }

  static Color colorOf(String id) => tabColors[id] ?? const Color(0xFFFFFFFF);

  /// 弧的横向半径：(屏宽 - 两侧内缩) 一半，两端与导航栏
  /// 左右两边齐，不贴手机屏幕边缘。
  static double radiusForWidth(double width, {double inset = sideInset}) =>
      math.max(0, (width - inset * 2) / 2);

  /// 360 度循环：页签下标与旋转量的环形差，折到半圈内。
  static double wrappedDelta(double index, double rotation) {
    final n = tabIds.length.toDouble();
    var d = (index - rotation) % n;
    if (d > n / 2) d -= n;
    return d;
  }

  /// 旋转量对应的顶心页签下标（取模，负向转也绕回）。
  static int apexIndexFor(double rotation) => rotation.round() % tabIds.length;

  /// 名称中心：图标中心朝圆心内收，恒在内圈。
  static Offset innerLabelCenter(Offset center, Offset iconPos) {
    final delta = iconPos - center;
    final dist = delta.distance;
    if (dist == 0) return iconPos;
    return iconPos - delta / dist * labelInnerOffset;
  }

  /// 名称转角：沿椭圆弧切线排，归一到 [-90°, 90°] 不倒置。
  static double labelRotation(double angle, double radius, double vRadius) {
    var rotation = math.atan2(
      vRadius * math.cos(angle),
      -radius * math.sin(angle),
    );
    while (rotation > math.pi / 2) {
      rotation -= math.pi;
    }
    while (rotation <= -math.pi / 2) {
      rotation += math.pi;
    }
    return rotation;
  }

  bool _open = false;
  double _rotation;
  double _longPressBase;
  int _apexIndex;
  double? _panLastAngle;

  /// 弧形导航是否打开（松手不消失，点页签/点空白才关）。
  bool get isOpen => _open;

  /// 旋转量（页签下标单位，连续值，无界累积）。
  double get rotation => _rotation;

  int get apexIndex => _apexIndex;

  /// 顶心页签 id。
  String get apexId => tabIds[_apexIndex];

  /// 打开弧形导航：以当前选中页签为顶心起转。
  void open(String selectedId) {
    if (_open) return;
    final idx = tabIds.indexOf(selectedId);
    if (idx >= 0) {
      _rotation = idx.toDouble();
      _apexIndex = idx;
    }
    _longPressBase = _rotation;
    _panLastAngle = null;
    _open = true;
    notifyListeners();
  }

  void close() {
    if (!_open) return;
    _open = false;
    _panLastAngle = null;
    notifyListeners();
  }

  /// 外部切页同步：选中页签就是当前顶心时不动旋转量
  /// （滑动切页的回声，不能把连续旋转吸附掉）；外部切到
  /// 别的弧上页签时转到离当前旋转量最近的等价位置，
  /// 不跳圈。底栏页签（首页/我的）不进弧，不动核心。
  void syncSelected(String selectedId) {
    final idx = tabIds.indexOf(selectedId);
    if (idx < 0 || idx == _apexIndex) return;
    final n = tabIds.length.toDouble();
    final turns = ((_rotation - idx) / n).roundToDouble();
    _rotation = idx + turns * n;
    _longPressBase = _rotation;
    _apexIndex = idx;
    notifyListeners();
  }

  String? _setRotation(double value) {
    if (value == _rotation) return null;
    _rotation = value;
    final apex = apexIndexFor(value);
    String? changed;
    if (apex != _apexIndex) {
      _apexIndex = apex;
      changed = tabIds[apex];
    }
    notifyListeners();
    return changed;
  }

  /// 长按圆钮横移：像素换算旋转量（整屏宽约 12 个页签位，
  /// 下限 28 像素一位防小屏过灵）。返回新顶心页签 id，
  /// 没换顶心回 null。
  String? rotateByLongPressPixels(double dxFromOrigin, double screenWidth) {
    final pixelsPerTab = math.max(28.0, screenWidth / 12);
    return _setRotation(_longPressBase - dxFromOrigin / pixelsPerTab);
  }

  // 椭圆弧参数角：纵向先除压扁比再算角，手指沿浅弧拖的
  // 转动量与页签在弧上的位置对得上。
  double _angleOf(Offset global, Offset center) => math.atan2(
    (global.dy - center.dy) / verticalScale,
    global.dx - center.dx,
  );

  /// 手动拖弧开始：记下起始角。
  void panStart(Offset global, Offset center) {
    _panLastAngle = _angleOf(global, center);
  }

  /// 手动拖弧转动：顺时针拖页签跟着顺时针走、顶心换前
  /// 一个。返回新顶心页签 id，没换回 null。
  String? panUpdate(Offset global, Offset center) {
    final angle = _angleOf(global, center);
    final last = _panLastAngle;
    _panLastAngle = angle;
    if (last == null) return null;
    var delta = angle - last;
    if (delta > math.pi) delta -= 2 * math.pi;
    if (delta < -math.pi) delta += 2 * math.pi;
    return _setRotation(_rotation - delta / step);
  }

  /// 松手吸附到最近顶心页签，弧不消失。返回吸附后顶心
  /// 页签 id（与吸附前不同才非 null）。
  String? snapToApex() {
    _panLastAngle = null;
    final changed = _setRotation(_rotation.roundToDouble());
    _longPressBase = _rotation;
    return changed;
  }

  /// 页签在弧上的位置：顶心为 -90°，环形下标差乘间隔沿弧
  /// 展开。超出半圆可见范围（约 ±80°）回 null 不画。
  ({Offset pos, double angle, double dist})? itemGeometry(
    int index,
    Offset center,
    double radius,
    double vRadius,
  ) {
    final delta = wrappedDelta(index.toDouble(), _rotation);
    if (delta.abs() * step > 1.42) return null;
    final angle = -math.pi / 2 + delta * step;
    return (
      pos: Offset(
        center.dx + radius * math.cos(angle),
        center.dy + vRadius * math.sin(angle),
      ),
      angle: angle,
      dist: delta.abs(),
    );
  }
}
