import 'package:material_ui/material_ui.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../services/reader_preferences.dart';
import 'reader_theme.dart';

/// Reading menu. Listening starts from the separate round entry above this bar.
class ReaderControls extends StatelessWidget {
  final ReaderPreferences preferences;
  final int chapterIndex;
  final int chapterCount;
  final String chapterTitle;
  final double seekValue;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final ValueChanged<double> onSeek;
  final ValueChanged<double> onSeekEnd;
  final VoidCallback onDirectory;
  final VoidCallback onNight;
  final VoidCallback onAppearance;

  /// 本章页进度（上游 a0fb4a5）：菜单进度条两侧是上下章按钮（上方选章行
  /// 已有），本章行拖动时正文实时跟随。pageCount<=1 时不显示本章行。
  final int pageIndex;
  final int pageCount;
  final bool pageEnabled;
  final int pageGeneration;
  final ValueChanged<int>? onPageSeekStart;
  final ValueChanged<int>? onPageSeek;
  final ValueChanged<int>? onPageSeekEnd;
  final VoidCallback? onPageSeekCancel;

  const ReaderControls({
    super.key,
    required this.preferences,
    required this.chapterIndex,
    required this.chapterCount,
    required this.chapterTitle,
    required this.seekValue,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    required this.onSeekEnd,
    required this.onDirectory,
    required this.onNight,
    required this.onAppearance,
    this.pageIndex = 0,
    this.pageCount = 1,
    this.pageEnabled = false,
    this.pageGeneration = 0,
    this.onPageSeekStart,
    this.onPageSeek,
    this.onPageSeekEnd,
    this.onPageSeekCancel,
  });

  @override
  Widget build(BuildContext context) {
    final preset = preferences.themePreset;
    return Theme(
      data: preset.theme(Theme.of(context)),
      child: Material(
        color: preset.panelColor,
        elevation: 16,
        shadowColor: Colors.black38,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        clipBehavior: Clip.antiAlias,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: preset.isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : Colors.black.withValues(alpha: 0.06),
                width: 0.8,
              ),
            ),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.62,
            ),
            child: SingleChildScrollView(
              child: SafeArea(
                top: false,
                minimum: const EdgeInsets.fromLTRB(10, 10, 10, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _chapterSeek(preset),
                    if (pageCount > 1) _pageSeek(preset),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        _Action(
                          icon: LucideIcons.book_open,
                          label: '目录',
                          onTap: onDirectory,
                        ),
                        _Action(
                          icon: preset.isDark
                              ? LucideIcons.sun
                              : LucideIcons.moon,
                          label: preset.isDark ? '日间' : '夜间',
                          onTap: onNight,
                        ),
                        _Action(
                          key: const ValueKey('reader-settings'),
                          icon: LucideIcons.sliders_horizontal,
                          label: '设置',
                          onTap: onAppearance,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _chapterSeek(ReaderThemePreset preset) {
    final max = (chapterCount - 1).toDouble();
    final upper = max < 0 ? 0.0 : max;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  chapterTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: preset.textColor, fontSize: 13),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${chapterIndex + 1} / $chapterCount',
                style: TextStyle(color: preset.mutedTextColor, fontSize: 12),
              ),
            ],
          ),
          Row(
            children: [
              IconButton(
                tooltip: '上一章',
                onPressed: onPrevious,
                icon: const Icon(LucideIcons.skip_back, size: 20),
              ),
              Expanded(
                child: Slider(
                  key: const ValueKey('reader-chapter-seek'),
                  min: 0,
                  max: upper,
                  value: seekValue.clamp(0, upper),
                  onChanged: chapterCount > 1 ? onSeek : null,
                  onChangeEnd: chapterCount > 1 ? onSeekEnd : null,
                  semanticFormatterCallback: (value) =>
                      '第 ${value.round() + 1} 章',
                ),
              ),
              IconButton(
                tooltip: '下一章',
                onPressed: onNext,
                icon: const Icon(LucideIcons.skip_forward, size: 20),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

extension on ReaderControls {
  Widget _pageSeek(ReaderThemePreset preset) {
    final count = pageCount;
    final current = pageIndex.clamp(0, count - 1);
    final labelStyle = TextStyle(
      color: preset.mutedTextColor,
      fontSize: 12,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 0),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showPrefix = constraints.maxWidth >= 190;
          final labelScaler = MediaQuery.textScalerOf(
            context,
          ).clamp(maxScaleFactor: 1.35);
          return Row(
            children: [
              if (showPrefix)
                Text(
                  '本章',
                  maxLines: 1,
                  softWrap: false,
                  textScaler: labelScaler,
                  style: labelStyle,
                ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: _ReaderPageSlider(
                    value: current.toDouble(),
                    max: (count - 1).toDouble(),
                    divisions: count - 1,
                    enabled: pageEnabled,
                    generation: pageGeneration,
                    onChangeStart: (value) =>
                        onPageSeekStart?.call(value.round()),
                    onChanged: (value) => onPageSeek?.call(value.round()),
                    onChangeEnd: (value) => onPageSeekEnd?.call(value.round()),
                    onCancel: () => onPageSeekCancel?.call(),
                  ),
                ),
              ),
              Text(
                '${current + 1}/$count',
                maxLines: 1,
                softWrap: false,
                textScaler: labelScaler,
                style: labelStyle,
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 本章进度条（上游 a0fb4a5 的 _ReaderPageSlider）：拖动中被禁用或切章
/// （generation 变化）时取消预览，抬手后的残余回调一律忽略，避免旧章
/// 页码落到新章正文上。
class _ReaderPageSlider extends StatefulWidget {
  const _ReaderPageSlider({
    required this.value,
    required this.max,
    required this.divisions,
    required this.enabled,
    required this.generation,
    required this.onChangeStart,
    required this.onChanged,
    required this.onChangeEnd,
    required this.onCancel,
  });

  final double value;
  final double max;
  final int divisions;
  final bool enabled;
  final int generation;
  final ValueChanged<double> onChangeStart;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;
  final VoidCallback onCancel;

  @override
  State<_ReaderPageSlider> createState() => _ReaderPageSliderState();
}

class _ReaderPageSliderState extends State<_ReaderPageSlider> {
  bool _dragging = false;
  bool _ignoreUntilUp = false;

  @override
  void didUpdateWidget(_ReaderPageSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((!widget.enabled || widget.generation != oldWidget.generation) &&
        _dragging) {
      _dragging = false;
      _ignoreUntilUp = true;
      widget.onCancel();
    }
  }

  @override
  void dispose() {
    if (_dragging) {
      _dragging = false;
      widget.onCancel();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Slider(
    key: const ValueKey('reader-page-progress-slider'),
    value: widget.value,
    min: 0,
    max: widget.max,
    divisions: widget.divisions,
    onChangeStart: widget.enabled
        ? (value) {
            _dragging = true;
            _ignoreUntilUp = false;
            widget.onChangeStart(value);
          }
        : null,
    onChanged: widget.enabled
        ? (value) {
            if (_ignoreUntilUp) return;
            widget.onChanged(value);
          }
        : null,
    onChangeEnd: widget.enabled
        ? (value) {
            final ignore = _ignoreUntilUp || !_dragging;
            _dragging = false;
            _ignoreUntilUp = false;
            if (!ignore) widget.onChangeEnd(value);
          }
        : null,
  );
}

/// 阅读页顶栏的缓存入口：分成阅读菜单后，缓存不再占底部一行。
class ReaderCacheButton extends StatelessWidget {
  const ReaderCacheButton({
    super.key,
    required this.preset,
    required this.onTap,
  });

  final ReaderThemePreset preset;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => IconButton(
    key: const ValueKey('reader-cache'),
    tooltip: '缓存',
    onPressed: onTap,
    icon: Icon(LucideIcons.download, color: preset.textColor),
  );
}

class _Action extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _Action({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: TextButton(
        style: TextButton.styleFrom(
          foregroundColor: Theme.of(context).colorScheme.onSurface,
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        onPressed: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 22),
            const SizedBox(height: 4),
            Text(label, style: const TextStyle(fontSize: 11)),
          ],
        ),
      ),
    );
  }
}
