import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 导航页签彩色立体图标（2026-12-18 用户截图令「导航页签
/// 图标与他这种一样」）：只借彩色立体风格，图形全部自绘
/// 矢量（CustomPainter），不搬任何人家素材文件；页签名称与
/// 内容用咱们自己的（首页/短剧/点播/演员库/网盘/直播/小说/
/// 漫画/听书/书架/我的 + 分组多媒体/阅读 + 返回），咱们
/// 没有「更多」页签就不加（用户补令）。分组底栏、弧形导航、
/// 可编辑底栏、页签选择面板、底栏管理页共用同一套图标，
/// 双版同步。选中态全饱和 + 高光底药丸（各栏指示器）+
/// 轻微放大，未选中同彩色略降饱和仍清晰可认。
///
/// 立体感做法：每签一块圆角渐变底形（左上亮、右下深），
/// 底形下压一层同形深色投影做出厚度，白色图形符号压在
/// 上面再加左上高光点，尺寸统一不挤压文字。
class ColorfulNavIcon extends StatelessWidget {
  const ColorfulNavIcon({
    super.key,
    required this.id,
    this.size = 26,
    this.selected = false,
  });

  /// 页签 id（home/drama/film/actress/cloud/live/novel/comic/
  /// listen/library/mine）或分组 id（media/reading）/return。
  final String id;
  final double size;
  final bool selected;

  /// 每签主色（与弧形导航专属色同口径，认签一致）。
  static const Map<String, Color> palette = <String, Color>{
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
    'mine': Color(0xFF7E9BFF),
    'media': Color(0xFF5B8CFF),
    'reading': Color(0xFF9B7BFF),
    'return': Color(0xFF8FA3BF),
    // 已装模块钮（多聚短剧/聚多星/MusicBox/MusicK/多聚阅听）：
    // 与页签同套彩色立体图标同尺寸，不再细线图标混排。
    'module_media': Color(0xFFFF8A3D),
    'module_music': Color(0xFFB45CFF),
    'module_reading': Color(0xFF3DBE8B),
  };

  static Color colorOf(String id) => palette[id] ?? const Color(0xFF8FA3BF);

  @override
  Widget build(BuildContext context) {
    return AnimatedScale(
      scale: selected ? 1.12 : 1.0,
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      child: CustomPaint(
        key: Key('colorful_nav_icon_$id'),
        size: Size.square(size),
        painter: _ColorfulNavIconPainter(id: id, selected: selected),
      ),
    );
  }
}

class _ColorfulNavIconPainter extends CustomPainter {
  const _ColorfulNavIconPainter({required this.id, required this.selected});

  final String id;
  final bool selected;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 48.0;
    canvas.scale(s, s);
    final base = ColorfulNavIcon.colorOf(id);
    // 未选中略降饱和但保持彩色清晰；选中全饱和。
    final main = selected
        ? base
        : Color.lerp(base, const Color(0xFF9AA7B8), 0.22)!;
    final light = Color.lerp(main, Colors.white, 0.45)!;
    final dark = Color.lerp(main, Colors.black, 0.28)!;

    // 底形厚度层：同形下压 2.4 深色，做出立体边。
    canvas.save();
    canvas.translate(0, 2.4);
    _baseShape(canvas, Paint()..color = dark.withValues(alpha: 0.85));
    canvas.restore();
    // 渐变主体：左上亮右下深。
    final bodyPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [light, main, dark],
        stops: const [0, 0.55, 1],
      ).createShader(const Rect.fromLTWH(4, 4, 40, 40));
    _baseShape(canvas, bodyPaint);
    // 左上高光。
    canvas.drawOval(
      const Rect.fromLTWH(10, 7, 16, 7),
      Paint()..color = Colors.white.withValues(alpha: selected ? 0.5 : 0.35),
    );
    _glyph(canvas, main, dark);
  }

  /// 每签底形：多数圆角方块，云/听书/演员等用贴合轮廓，
  /// 一眼分得开又整齐对齐（统一 40x40 占位）。
  void _baseShape(Canvas canvas, Paint paint) {
    switch (id) {
      case 'cloud':
        final path = Path()
          ..addOval(const Rect.fromLTWH(6, 20, 22, 18))
          ..addOval(const Rect.fromLTWH(18, 12, 20, 22))
          ..addRRect(
            RRect.fromRectAndRadius(
              const Rect.fromLTWH(8, 24, 32, 14),
              const Radius.circular(7),
            ),
          );
        canvas.drawPath(path, paint);
      case 'mine':
      case 'actress':
        canvas.drawCircle(const Offset(24, 24), 19, paint);
      case 'drama':
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(5, 8, 38, 32),
            const Radius.circular(7),
          ),
          paint,
        );
      default:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(5, 5, 38, 38),
            const Radius.circular(11),
          ),
          paint,
        );
    }
  }

  void _glyph(Canvas canvas, Color main, Color dark) {
    final white = Paint()..color = Colors.white;
    final whiteStroke = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    switch (id) {
      case 'home':
        final roof = Path()
          ..moveTo(24, 12)
          ..lineTo(37, 24)
          ..lineTo(33, 24)
          ..lineTo(33, 36)
          ..lineTo(15, 36)
          ..lineTo(15, 24)
          ..lineTo(11, 24)
          ..close();
        canvas.drawPath(roof, white);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(21, 27, 6, 9),
            const Radius.circular(2),
          ),
          Paint()..color = dark,
        );
      case 'drama':
        // 场记板顶条斜纹 + 播放三角。
        canvas.save();
        canvas.clipRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(5, 8, 38, 32),
            const Radius.circular(7),
          ),
        );
        canvas.drawRect(const Rect.fromLTWH(5, 8, 38, 9), white);
        final stripe = Paint()
          ..color = dark
          ..strokeWidth = 3.2;
        for (var x = 8.0; x < 44; x += 8) {
          canvas.drawLine(Offset(x, 17), Offset(x + 4, 8), stripe);
        }
        canvas.restore();
        final play = Path()
          ..moveTo(20, 22)
          ..lineTo(20, 35)
          ..lineTo(32, 28.5)
          ..close();
        canvas.drawPath(play, white);
      case 'film':
      case 'media':
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(10, 13, 28, 20),
            const Radius.circular(4),
          ),
          whiteStroke,
        );
        final play = Path()
          ..moveTo(21, 18)
          ..lineTo(21, 28)
          ..lineTo(29.5, 23)
          ..close();
        canvas.drawPath(play, white);
        canvas.drawLine(
          const Offset(17, 37),
          const Offset(31, 37),
          whiteStroke,
        );
      case 'actress':
        canvas.drawCircle(const Offset(16.5, 18), 5.2, white);
        canvas.drawCircle(
          const Offset(32, 19),
          4.4,
          Paint()..color = Colors.white.withValues(alpha: 0.75),
        );
        final shoulders = Path()
          ..moveTo(7, 37)
          ..quadraticBezierTo(16.5, 25, 26, 37)
          ..close();
        canvas.drawPath(shoulders, white);
        final shoulders2 = Path()
          ..moveTo(25, 37)
          ..quadraticBezierTo(32, 27, 39, 37)
          ..close();
        canvas.drawPath(
          shoulders2,
          Paint()..color = Colors.white.withValues(alpha: 0.75),
        );
      case 'cloud':
        canvas.drawLine(
          const Offset(24, 34),
          const Offset(24, 22),
          whiteStroke,
        );
        final arrow = Path()
          ..moveTo(17.5, 26)
          ..lineTo(24, 19)
          ..lineTo(30.5, 26);
        canvas.drawPath(arrow, whiteStroke);
      case 'live':
        canvas.drawLine(const Offset(15, 8), const Offset(24, 16), whiteStroke);
        canvas.drawLine(const Offset(33, 8), const Offset(24, 16), whiteStroke);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(9, 16, 30, 21),
            const Radius.circular(4),
          ),
          white,
        );
        final play = Path()
          ..moveTo(21, 21)
          ..lineTo(21, 32)
          ..lineTo(30, 26.5)
          ..close();
        canvas.drawPath(play, Paint()..color = dark);
      case 'novel':
      case 'reading':
        final book = Path()
          ..moveTo(24, 15)
          ..quadraticBezierTo(17, 11.5, 11, 13)
          ..lineTo(11, 35)
          ..quadraticBezierTo(17, 33.5, 24, 37)
          ..quadraticBezierTo(31, 33.5, 37, 35)
          ..lineTo(37, 13)
          ..quadraticBezierTo(31, 11.5, 24, 15)
          ..close();
        canvas.drawPath(book, white);
        canvas.drawLine(
          const Offset(24, 15),
          const Offset(24, 37),
          Paint()
            ..color = dark
            ..strokeWidth = 2.2,
        );
      case 'comic':
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(11, 11, 26, 26),
            const Radius.circular(4),
          ),
          white,
        );
        canvas.drawCircle(
          const Offset(19, 19),
          3.2,
          Paint()..color = const Color(0xFFFFB020),
        );
        final hills = Path()
          ..moveTo(11, 37)
          ..lineTo(21, 25)
          ..lineTo(27, 31)
          ..lineTo(31, 27)
          ..lineTo(37, 37)
          ..close();
        canvas.drawPath(hills, Paint()..color = dark);
      case 'listen':
        final arc = Path()
          ..moveTo(13, 33)
          ..lineTo(13, 25)
          ..arcTo(const Rect.fromLTWH(13, 11, 22, 22), math.pi, math.pi, false)
          ..lineTo(35, 33);
        canvas.drawPath(arc, whiteStroke);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(9, 27, 8, 12),
            const Radius.circular(4),
          ),
          white,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(31, 27, 8, 12),
            const Radius.circular(4),
          ),
          white,
        );
      case 'library':
        const spineColors = <Color>[
          Color(0xFFFF4D6D),
          Color(0xFF4DA3FF),
          Color(0xFF4CD07D),
        ];
        for (var i = 0; i < 3; i++) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(12 + i * 8.5, 12 + (i == 1 ? 2 : 0), 7, 25),
              const Radius.circular(2),
            ),
            Paint()..color = spineColors[i],
          );
          canvas.drawLine(
            Offset(13.5 + i * 8.5, 17 + (i == 1 ? 2 : 0)),
            Offset(17.5 + i * 8.5, 17 + (i == 1 ? 2 : 0)),
            Paint()
              ..color = Colors.white
              ..strokeWidth = 2,
          );
        }
      case 'mine':
        canvas.drawCircle(const Offset(24, 18), 6, white);
        final body = Path()
          ..moveTo(12, 38)
          ..quadraticBezierTo(24, 26, 36, 38)
          ..close();
        canvas.drawPath(body, white);
      case 'module_media':
        // 场记板：顶条 + 板身三角。
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(10, 15, 28, 20),
            const Radius.circular(3),
          ),
          white,
        );
        canvas.drawRect(
          const Rect.fromLTWH(10, 15, 28, 6),
          Paint()..color = dark,
        );
        final play2 = Path()
          ..moveTo(21, 24)
          ..lineTo(21, 32)
          ..lineTo(29, 28)
          ..close();
        canvas.drawPath(play2, Paint()..color = dark);
      case 'module_music':
        // 音符：符头双圆 + 符干横梁。
        canvas.drawCircle(const Offset(18, 35), 5, white);
        canvas.drawCircle(const Offset(33, 32), 5, white);
        canvas.drawRect(const Rect.fromLTWH(22, 13, 3, 22), white);
        canvas.drawRect(const Rect.fromLTWH(37, 10, 3, 22), white);
        final beam = Path()
          ..moveTo(22, 13)
          ..lineTo(40, 10)
          ..lineTo(40, 16)
          ..lineTo(22, 19)
          ..close();
        canvas.drawPath(beam, white);
      case 'module_reading':
        final book2 = Path()
          ..moveTo(24, 15)
          ..quadraticBezierTo(17, 11.5, 11, 13)
          ..lineTo(11, 35)
          ..quadraticBezierTo(17, 33.5, 24, 37)
          ..quadraticBezierTo(31, 33.5, 37, 35)
          ..lineTo(37, 13)
          ..quadraticBezierTo(31, 11.5, 24, 15)
          ..close();
        canvas.drawPath(book2, white);
        canvas.drawLine(
          const Offset(24, 15),
          const Offset(24, 37),
          Paint()
            ..color = dark
            ..strokeWidth = 2.2,
        );
      case 'return':
        final arrow = Path()
          ..moveTo(31, 13)
          ..lineTo(18, 24)
          ..lineTo(31, 35);
        canvas.drawPath(arrow, whiteStroke);
      default:
        canvas.drawCircle(const Offset(24, 24), 6, white);
    }
  }

  @override
  bool shouldRepaint(_ColorfulNavIconPainter old) =>
      old.id != id || old.selected != selected;
}
