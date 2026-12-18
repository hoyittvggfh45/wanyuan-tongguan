import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import 'colorful_nav_icon.dart';
import 'editable_bottom_nav_bar.dart';

/// 返回选择页签入口（鸿蒙影视实验版，2026-12-14 用户令
/// 「要有返回选择页签」）：各区锁区后顶部只显本区分类，用户
/// 容易觉得被锁在单个区里出不来。各区顶部/页内常驻一条
/// 「‹ 返回选择页签」入口，点开页签选择面板，选哪个切哪个；
/// 底栏照常可切，两条路并存。正式版不挂此件，零变化。
class TabPickerReturnBar extends StatelessWidget {
  const TabPickerReturnBar({
    super.key,
    required this.currentId,
    required this.tabIds,
    required this.onSelect,
    this.compact = false,
  });

  /// 当前所在页签 id（面板里高亮，条右端显当前区名）。
  final String currentId;

  /// 可选页签 id 序列（与底栏可见序列同口径）。
  final List<String> tabIds;

  /// 选中页签回调（壳层切底栏页签）。
  final ValueChanged<String> onSelect;

  /// 紧凑悬浮形态（短剧全屏流压在视频上，只占一颗药丸宽）。
  final bool compact;

  /// 条高（吸顶 sliver 对位用）。
  static const double height = 40;

  Future<void> _openPicker(BuildContext context) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '选择页签',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 4,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.15,
                children: [
                  for (final id in tabIds)
                    _TabPickCell(
                      def: bottomNavTabDef(id),
                      selected: id == currentId,
                      onTap: () => Navigator.pop(sheetContext, id),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (picked != null && picked != currentId) onSelect(picked);
  }

  @override
  Widget build(BuildContext context) {
    final currentLabel = bottomNavTabDef(currentId).label;
    final pill = Material(
      color: Colors.black.withValues(alpha: 0.42),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        key: const Key('tab_picker_return'),
        borderRadius: BorderRadius.circular(999),
        onTap: () => _openPicker(context),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 12 : 14,
            vertical: 8,
          ),
          child: Row(
            mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
            children: [
              const Icon(
                LucideIcons.chevron_left,
                size: 18,
                color: Colors.white,
              ),
              const SizedBox(width: 2),
              const Text(
                '返回选择页签',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (!compact) ...[
                const Spacer(),
                Text(
                  '当前：$currentLabel',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.72),
                    fontSize: 13,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (compact) return pill;
    return SizedBox(
      height: height,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        child: pill,
      ),
    );
  }
}

class _TabPickCell extends StatelessWidget {
  const _TabPickCell({
    required this.def,
    required this.selected,
    required this.onTap,
  });

  final BottomNavTabDef def;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Material(
      color: selected
          ? accent.withValues(alpha: 0.16)
          : Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        key: Key('tab_picker_cell_${def.id}'),
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? accent : Colors.transparent,
              width: 1.5,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              ColorfulNavIcon(id: def.id, size: 30, selected: selected),
              const SizedBox(height: 6),
              Text(
                def.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? accent : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
