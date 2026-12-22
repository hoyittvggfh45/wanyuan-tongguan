/// 阅读颜色取色盘：HSV 色板点选 + 色相/透明度滑杆 + 手动色号输入。
/// (Upstream ab08feeb8f, sync30 adapted: local has no highlight-rule
/// editor, so the generic picker sheet is wired to the narration
/// highlight color instead; upstream ReaderTextColorRow omitted.)
library;
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:flutter/material.dart';

import '../../system_insets_scope.dart';

/// `#RRGGBB` (alpha shown only when translucent).
String formatReaderHexColor(Color color) {
  final argb = color.toARGB32();
  final rgb = (argb & 0x00ffffff).toRadixString(16).padLeft(6, '0');
  final alpha = (argb >> 24) & 0xff;
  return alpha == 0xff
      ? '#${rgb.toUpperCase()}'
      : '#${alpha.toRadixString(16).padLeft(2, '0').toUpperCase()}${rgb.toUpperCase()}';
}

/// Parses `#RGB` / `#RRGGBB` / `#AARRGGBB`; null when invalid.
Color? parseReaderHexColor(String raw) {
  var text = raw.trim();
  if (text.startsWith('#')) text = text.substring(1);
  if (text.length == 3) {
    text = text.split('').map((c) => '$c$c').join();
  }
  if (text.length == 6) text = 'FF$text';
  if (text.length != 8) return null;
  final value = int.tryParse(text, radix: 16);
  return value == null ? null : Color(value);
}

const double kReaderLowContrastThreshold = 3.0;

/// WCAG contrast ratio between two colors.
double readerColorContrast(Color a, Color b) {
  double luminance(Color c) {
    double channel(double v) => v <= 0.03928
        ? v / 12.92
        : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    return 0.2126 * channel(c.r) +
        0.7152 * channel(c.g) +
        0.0722 * channel(c.b);
  }

  final la = luminance(a);
  final lb = luminance(b);
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

/// Result returned by [showReaderColorPickerSheet].
@immutable
class ReaderColorPickerResult {
  const ReaderColorPickerResult.color(Color this.color)
    : resetToDefault = false;

  const ReaderColorPickerResult.reset() : color = null, resetToDefault = true;

  final Color? color;
  final bool resetToDefault;
}

const List<Color> _kQuickCustomPalette = [
  Color(0xFF000000),
  Color(0xFF292724),
  Color(0xFF493D2B),
  Color(0xFF1E3A2F),
  Color(0xFF1F3552),
  Color(0xFF5A2A27),
  Color(0xFF4A355A),
  Color(0xFF6B4F2A),
  Color(0xFF555555),
  Color(0xFF9A9A9A),
  Color(0xFFD2D2D2),
  Color(0xFFF2F2F2),
  Color(0xFFD8CCB8),
  Color(0xFFB7D3BE),
  Color(0xFFB8CCE0),
  Color(0xFFE2C290),
];

/// Swatch preview box with a subtle checkerboard backdrop so translucent colors
/// remain legible on both light and dark surfaces.
class ReaderColorSwatch extends StatelessWidget {
  const ReaderColorSwatch({
    super.key,
    required this.color,
    this.size = 28,
    this.circle = false,
    this.borderRadius = 8,
    this.borderColor,
    this.borderWidth = 1,
    this.unset = false,
  });

  final Color color;
  final double size;
  final bool circle;
  final double borderRadius;
  final Color? borderColor;
  final double borderWidth;
  final bool unset;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final resolvedBorder = borderColor ?? scheme.outlineVariant;
    final radius = circle
        ? BorderRadius.circular(size)
        : BorderRadius.circular(borderRadius);
    final innerRadius = circle
        ? BorderRadius.circular(size)
        : BorderRadius.circular((borderRadius - borderWidth).clamp(0, 999));
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: resolvedBorder, width: borderWidth),
      ),
      child: ClipRRect(
        borderRadius: innerRadius,
        child: unset
            ? ColoredBox(
                color: scheme.surfaceContainerHighest,
                child: CustomPaint(
                  painter: _UnsetSlashPainter(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ),
              )
            : CustomPaint(
                painter: color.a < 1
                    ? _CheckerboardPainter.forBrightness(isDark: isDark)
                    : null,
                child: ColoredBox(color: color),
              ),
      ),
    );
  }
}

class _CheckerboardPainter extends CustomPainter {
  const _CheckerboardPainter({
    required this.lightColor,
    required this.darkColor,
    this.cellSize = 6,
  });

  factory _CheckerboardPainter.forBrightness({
    required bool isDark,
    double cellSize = 6,
  }) => _CheckerboardPainter(
    lightColor: isDark ? const Color(0xFF4A4A4F) : const Color(0xFFFFFFFF),
    darkColor: isDark ? const Color(0xFF2C2C30) : const Color(0xFFD6D6D6),
    cellSize: cellSize,
  );

  final Color lightColor;
  final Color darkColor;
  final double cellSize;

  @override
  void paint(Canvas canvas, Size size) {
    final lightPaint = Paint()..color = lightColor;
    final darkPaint = Paint()..color = darkColor;
    canvas.drawRect(Offset.zero & size, lightPaint);
    for (double y = 0; y < size.height; y += cellSize) {
      final row = (y / cellSize).floor();
      for (double x = 0; x < size.width; x += cellSize) {
        final col = (x / cellSize).floor();
        if ((row + col).isOdd) {
          canvas.drawRect(
            Rect.fromLTWH(
              x,
              y,
              (x + cellSize > size.width) ? size.width - x : cellSize,
              (y + cellSize > size.height) ? size.height - y : cellSize,
            ),
            darkPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CheckerboardPainter oldDelegate) =>
      oldDelegate.lightColor != lightColor ||
      oldDelegate.darkColor != darkColor ||
      oldDelegate.cellSize != cellSize;
}

class _UnsetSlashPainter extends CustomPainter {
  const _UnsetSlashPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(size.width * 0.22, size.height * 0.78),
      Offset(size.width * 0.78, size.height * 0.22),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _UnsetSlashPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Opens a visual custom color picker (curated swatches + 2D palette + HSV
/// sliders + optional alpha slider + HEX entry + live preview).
Future<ReaderColorPickerResult?> showReaderColorPickerSheet(
  BuildContext context, {
  required String title,
  required Color initialColor,
  Color? companionColor,
  bool editingBackground = false,
  bool allowAlpha = false,
  List<Color>? swatches,
  Widget Function(BuildContext context, Color color)? previewBuilder,
  bool allowReset = true,
  String resetLabel = '恢复默认',
}) {
  final effectiveInitial = allowAlpha
      ? initialColor
      : Color(0xff000000 | (initialColor.toARGB32() & 0x00ffffff));
  return showModalBottomSheet<ReaderColorPickerResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => RawSystemInsets(
      child: _ReaderColorPickerSheet(
        title: title,
        initialColor: effectiveInitial,
        companionColor: companionColor,
        editingBackground: editingBackground,
        allowAlpha: allowAlpha,
        swatches: swatches,
        previewBuilder: previewBuilder,
        allowReset: allowReset,
        resetLabel: resetLabel,
      ),
    ),
  );
}

class _ReaderColorPickerSheet extends StatefulWidget {
  const _ReaderColorPickerSheet({
    required this.title,
    required this.initialColor,
    required this.companionColor,
    required this.editingBackground,
    required this.allowAlpha,
    required this.swatches,
    required this.previewBuilder,
    required this.allowReset,
    required this.resetLabel,
  });

  final String title;
  final Color initialColor;
  final Color? companionColor;
  final bool editingBackground;
  final bool allowAlpha;
  final List<Color>? swatches;
  final Widget Function(BuildContext context, Color color)? previewBuilder;
  final bool allowReset;
  final String resetLabel;

  @override
  State<_ReaderColorPickerSheet> createState() =>
      _ReaderColorPickerSheetState();
}

class _ReaderColorPickerSheetState extends State<_ReaderColorPickerSheet> {
  late Color _color = widget.initialColor;
  late int _alpha = widget.allowAlpha
      ? ((widget.initialColor.toARGB32() >> 24) & 0xff)
      : 0xff;
  late HSVColor _hsv = HSVColor.fromColor(
    Color(0xff000000 | (widget.initialColor.toARGB32() & 0x00ffffff)),
  );
  late final TextEditingController _hex = TextEditingController(
    text: formatReaderHexColor(widget.initialColor),
  );
  bool _hexInvalid = false;

  Color get _current => _color;

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _syncHexField(Color color) {
    final formatted = formatReaderHexColor(color);
    _hex.value = TextEditingValue(
      text: formatted,
      selection: TextSelection.collapsed(offset: formatted.length),
    );
  }

  void _setColor(Color color, {bool syncHex = true}) {
    final nextAlpha = widget.allowAlpha
        ? ((color.toARGB32() >> 24) & 0xff)
        : 0xff;
    final nextColor = Color(
      (nextAlpha << 24) | (color.toARGB32() & 0x00ffffff),
    );
    final opaque = Color(0xff000000 | (color.toARGB32() & 0x00ffffff));
    setState(() {
      _color = nextColor;
      _alpha = nextAlpha;
      _hsv = HSVColor.fromColor(opaque);
      _hexInvalid = false;
      if (syncHex) {
        _syncHexField(nextColor);
      }
    });
  }

  void _setHsv(HSVColor next) {
    final rgb = next.toColor().toARGB32() & 0x00ffffff;
    final nextColor = Color((_alpha << 24) | rgb);
    setState(() {
      _hsv = next;
      _color = nextColor;
      _hexInvalid = false;
      _syncHexField(nextColor);
    });
  }

  void _setAlpha(int nextAlpha) {
    final clamped = nextAlpha.clamp(0, 255);
    final nextColor = Color((clamped << 24) | (_color.toARGB32() & 0x00ffffff));
    setState(() {
      _alpha = clamped;
      _color = nextColor;
      _hexInvalid = false;
      _syncHexField(nextColor);
    });
  }

  void _onHexChanged(String raw) {
    final trimmed = raw.trim();
    final pattern = widget.allowAlpha
        ? RegExp(r'^(?:#|0[xX])?([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$')
        : RegExp(r'^(?:#|0[xX])?([0-9a-fA-F]{6})$');
    final match = pattern.firstMatch(trimmed);
    if (match != null) {
      final hex = match.group(1)!;
      final parsed = int.tryParse(hex, radix: 16);
      if (parsed != null) {
        final color = hex.length == 6
            ? Color(0xff000000 | parsed)
            : Color(parsed);
        _setColor(color, syncHex: false);
        return;
      }
    }
    setState(() => _hexInvalid = true);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final palette = widget.swatches ?? _kQuickCustomPalette;
    final previewBg = widget.editingBackground
        ? _current
        : (widget.companionColor ?? const Color(0xFFFAF9F6));
    final previewFg = widget.editingBackground
        ? (widget.companionColor ?? const Color(0xFF292724))
        : _current;
    final contrast =
        widget.previewBuilder != null || widget.companionColor == null
        ? null
        : readerColorContrast(previewFg, previewBg);
    final lowContrast =
        contrast != null && contrast < kReaderLowContrastThreshold;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    widget.title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  formatReaderHexColor(_current),
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.previewBuilder != null)
                      KeyedSubtree(
                        key: const ValueKey('reader-color-picker-preview'),
                        child: widget.previewBuilder!(context, _current),
                      )
                    else ...[
                      Container(
                        key: const ValueKey('reader-color-picker-preview'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: previewBg,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '第一章 风从纸页间来',
                              style: TextStyle(
                                color: previewFg,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '　　山雨初歇，窗外的光落在书页上，字句清晰柔和。',
                              style: TextStyle(
                                color: previewFg,
                                fontSize: 14,
                                height: 1.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (contrast != null) ...[
                        const SizedBox(height: 8),
                        Container(
                          key: lowContrast
                              ? const ValueKey(
                                  'reader-color-picker-contrast-warning',
                                )
                              : const ValueKey(
                                  'reader-color-picker-contrast-ok',
                                ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: lowContrast
                                ? const Color(0xFFFFF4E5)
                                : scheme.surfaceContainerHighest.withValues(
                                    alpha: 0.5,
                                  ),
                            borderRadius: BorderRadius.circular(8),
                            border: lowContrast
                                ? Border.all(color: const Color(0xFFE0A458))
                                : null,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                lowContrast
                                    ? LucideIcons.triangle_alert
                                    : LucideIcons.check,
                                size: 14,
                                color: lowContrast
                                    ? const Color(0xFF9A5B00)
                                    : scheme.onSurfaceVariant,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  lowContrast
                                      ? '对比度较低（${contrast.toStringAsFixed(1)}:1，建议 ≥ 4.5:1），长时间阅读可能费眼；仍可直接应用'
                                      : '对比度 ${contrast.toStringAsFixed(1)}:1（阅读清晰）',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: lowContrast
                                        ? const Color(0xFF7A4500)
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (var i = 0; i < palette.length; i++)
                          GestureDetector(
                            key: ValueKey('reader-color-picker-swatch-$i'),
                            onTap: () => _setColor(palette[i]),
                            child: ReaderColorSwatch(
                              color: palette[i],
                              size: 28,
                              circle: true,
                              borderColor:
                                  _current.toARGB32() == palette[i].toARGB32()
                                  ? scheme.primary
                                  : scheme.outlineVariant,
                              borderWidth:
                                  _current.toARGB32() == palette[i].toARGB32()
                                  ? 2.5
                                  : 1,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    _HsvPaletteBoard(
                      key: const ValueKey('reader-color-picker-board'),
                      hsv: _hsv,
                      onChanged: _setHsv,
                    ),
                    const SizedBox(height: 6),
                    _HsvSliderRow(
                      sliderKey: const ValueKey('reader-color-picker-hue'),
                      label: '色相',
                      value: _hsv.hue,
                      max: 360,
                      display: '${_hsv.hue.round()}°',
                      gradientColors: const [
                        Color(0xFFFF0000),
                        Color(0xFFFFFF00),
                        Color(0xFF00FF00),
                        Color(0xFF00FFFF),
                        Color(0xFF0000FF),
                        Color(0xFFFF00FF),
                        Color(0xFFFF0000),
                      ],
                      onChanged: (h) => _setHsv(_hsv.withHue(h)),
                    ),
                    if (widget.allowAlpha)
                      _HsvSliderRow(
                        sliderKey: const ValueKey('reader-color-picker-alpha'),
                        label: '透明',
                        value: _alpha.toDouble(),
                        max: 255,
                        display: '${(_alpha * 100 / 255).round()}%',
                        checkerboard: true,
                        gradientColors: [
                          _hsv.toColor().withAlpha(0),
                          _hsv.toColor().withAlpha(255),
                        ],
                        onChanged: (a) => _setAlpha(a.round()),
                      ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        ReaderColorSwatch(
                          color: _current,
                          size: 32,
                          borderRadius: 8,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            key: const ValueKey('reader-color-picker-hex'),
                            controller: _hex,
                            textCapitalization: TextCapitalization.characters,
                            onChanged: _onHexChanged,
                            decoration: InputDecoration(
                              isDense: true,
                              labelText: widget.allowAlpha
                                  ? 'HEX 色号（6位 RGB / 8位 ARGB）'
                                  : 'HEX 颜色值',
                              hintText: widget.allowAlpha
                                  ? '#1F3552 或 #801F3552'
                                  : '#1F3552',
                              errorText: _hexInvalid
                                  ? (widget.allowAlpha
                                        ? '请输入 6 位 RGB 或 8 位 ARGB 色号'
                                        : '请输入 6 位十六进制颜色，如 #1F3552')
                                  : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                if (widget.allowReset)
                  TextButton(
                    key: const ValueKey('reader-color-picker-reset'),
                    onPressed: () => Navigator.pop(
                      context,
                      const ReaderColorPickerResult.reset(),
                    ),
                    child: Text(widget.resetLabel),
                  )
                else
                  const SizedBox.shrink(),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('reader-color-picker-apply'),
                      onPressed: _hexInvalid
                          ? null
                          : () => Navigator.pop(
                              context,
                              ReaderColorPickerResult.color(_current),
                            ),
                      child: const Text('应用'),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _PalettePanGestureRecognizer extends PanGestureRecognizer {
  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
  }
}

class _HsvPaletteBoard extends StatelessWidget {
  const _HsvPaletteBoard({
    super.key,
    required this.hsv,
    required this.onChanged,
  });

  final HSVColor hsv;
  final ValueChanged<HSVColor> onChanged;

  void _pick(Offset localPosition, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final saturation = (localPosition.dx / size.width).clamp(0.0, 1.0);
    final value = (1.0 - localPosition.dy / size.height).clamp(0.0, 1.0);
    onChanged(hsv.withSaturation(saturation).withValue(value));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pureHue = HSVColor.fromAHSV(1, hsv.hue, 1, 1).toColor();
    final thumbColor = hsv.toColor();
    return SizedBox(
      height: 120,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = Size(constraints.maxWidth, constraints.maxHeight);
          final thumbX = (hsv.saturation * size.width).clamp(0.0, size.width);
          final thumbY = ((1.0 - hsv.value) * size.height).clamp(
            0.0,
            size.height,
          );
          return RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: <Type, GestureRecognizerFactory>{
              _PalettePanGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<
                    _PalettePanGestureRecognizer
                  >(() => _PalettePanGestureRecognizer(), (instance) {
                    instance.onDown = (details) =>
                        _pick(details.localPosition, size);
                    instance.onStart = (details) =>
                        _pick(details.localPosition, size);
                    instance.onUpdate = (details) =>
                        _pick(details.localPosition, size);
                  }),
            },
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [Colors.white, pureHue],
                        ),
                      ),
                    ),
                  ),
                  const Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Colors.black],
                        ),
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: scheme.outlineVariant.withValues(alpha: 0.7),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: (thumbX - 9).clamp(
                      0.0,
                      (size.width - 18).clamp(0.0, double.infinity),
                    ),
                    top: (thumbY - 9).clamp(
                      0.0,
                      (size.height - 18).clamp(0.0, double.infinity),
                    ),
                    child: IgnorePointer(
                      child: Container(
                        width: 18,
                        height: 18,
                        decoration: BoxDecoration(
                          color: thumbColor,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2),
                          boxShadow: const [
                            BoxShadow(color: Color(0x66000000), blurRadius: 3),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _HsvSliderRow extends StatelessWidget {
  const _HsvSliderRow({
    required this.label,
    required this.value,
    required this.max,
    required this.display,
    required this.gradientColors,
    required this.onChanged,
    this.sliderKey,
    this.checkerboard = false,
  });

  final Key? sliderKey;
  final String label;
  final double value;
  final double max;
  final String display;
  final List<Color> gradientColors;
  final ValueChanged<double> onChanged;
  final bool checkerboard;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Row(
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 34),
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: double.infinity,
                height: 8,
                margin: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.6),
                    width: 0.5,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: SizedBox.expand(
                    child: CustomPaint(
                      painter: checkerboard
                          ? _CheckerboardPainter.forBrightness(
                              isDark: isDark,
                              cellSize: 4,
                            )
                          : null,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(colors: gradientColors),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 8,
                  activeTrackColor: Colors.transparent,
                  inactiveTrackColor: Colors.transparent,
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 14,
                  ),
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 8,
                  ),
                ),
                child: Slider(
                  key: sliderKey,
                  value: value.clamp(0, max),
                  min: 0,
                  max: max,
                  onChanged: onChanged,
                ),
              ),
            ],
          ),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 40),
          child: Text(
            display,
            maxLines: 1,
            softWrap: false,
            textAlign: TextAlign.end,
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

/// Inline body-text color selector with curated mode swatches, custom picker
/// trigger, reset-to-default action, and non-blocking low-contrast guidance.
