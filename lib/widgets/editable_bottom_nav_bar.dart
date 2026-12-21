import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/bottom_nav_prefs.dart';
import 'colorful_nav_icon.dart';

/// 一个底栏页签的展示定义（图标 + 标签）。演员库头像图标由外部
/// 传入，本控件不读任何业务服务（门禁已删，演员库常开）。
@immutable
class BottomNavTabDef {
  const BottomNavTabDef({
    required this.id,
    required this.icon,
    required this.label,
    this.iconBuilder,
  });

  final String id;
  final IconData icon;
  final String label;

  /// 自定义图标（演员库女优头像轮换）；入参为原图标回落件。
  final Widget Function(Widget fallback)? iconBuilder;
}

/// 页签 id → 展示定义（门禁已删：演员库常开，图标恒为 users；
/// 内置版去游戏，2026-12-11：游戏已摘）。
BottomNavTabDef bottomNavTabDef(
  String id, {
  Widget Function(Widget fallback)? actressIconBuilder,
}) {
  return switch (id) {
    'home' => const BottomNavTabDef(
      id: 'home',
      icon: LucideIcons.house,
      label: '首页',
    ),
    'novel' => const BottomNavTabDef(
      id: 'novel',
      icon: LucideIcons.book_open,
      label: '小说',
    ),
    'film' => const BottomNavTabDef(
      id: 'film',
      icon: LucideIcons.film,
      label: '点播',
    ),
    'comic' => const BottomNavTabDef(
      id: 'comic',
      icon: LucideIcons.images,
      label: '漫画',
    ),
    'listen' => const BottomNavTabDef(
      id: 'listen',
      icon: LucideIcons.headphones,
      label: '听书',
    ),
    'drama' => const BottomNavTabDef(
      id: 'drama',
      icon: LucideIcons.clapperboard,
      label: '短剧',
    ),
    'actress' => BottomNavTabDef(
      id: 'actress',
      icon: LucideIcons.users,
      label: '演员库',
      iconBuilder: actressIconBuilder,
    ),
    'live' => const BottomNavTabDef(
      id: 'live',
      icon: LucideIcons.tv,
      label: '直播',
    ),
    'library' => const BottomNavTabDef(
      id: 'library',
      icon: LucideIcons.library_big,
      label: '书架',
    ),
    'cloud' => const BottomNavTabDef(
      id: 'cloud',
      icon: LucideIcons.cloud,
      label: '网盘',
    ),
    'mine' => const BottomNavTabDef(
      id: 'mine',
      icon: LucideIcons.circle_user_round,
      label: '我的',
    ),
    _ => BottomNavTabDef(id: id, icon: LucideIcons.circle, label: id),
  };
}

/// 全部页签的展示定义（按给定 id 序列）。
List<BottomNavTabDef> bottomNavTabDefs(
  Iterable<String> ids, {
  Widget Function(Widget fallback)? actressIconBuilder,
}) => <BottomNavTabDef>[
  for (final id in ids)
    bottomNavTabDef(id, actressIconBuilder: actressIconBuilder),
];

/// 可编辑底栏内容：替代原 NavigationBar 本体，外观对齐原
/// NavigationBarTheme 口径（高 64、图标 22、标签 11sp 选中 w700 /
/// 未选 w500、选中图标下圆角 16 指示药丸）。
///
/// 普通态：点按回调 onSelect(id)，长按任意页签回调 onEnterEdit()。
/// 编辑态：点按不切换页；每页签右上角红色减号角标（点它回调
/// onHide(id)）；页签可长按拖动，悬停到别的页签时即时回调
/// onMove(draggedId, targetVisibleIndex) 做活交换。
/// 页签一律 Expanded 等分整行，增减自动均匀补位。
class EditableBottomNavBar extends StatelessWidget {
  const EditableBottomNavBar({
    super.key,
    required this.tabs,
    required this.selectedId,
    required this.editing,
    required this.selectedColor,
    required this.unselectedColor,
    required this.indicatorColor,
    required this.onSelect,
    required this.onEnterEdit,
    required this.onHide,
    required this.onMove,
    this.selectedIconColor,
    this.selectedLabelColor,
    this.unselectedLabelColor,
    this.showLabels = true,
  });

  final List<BottomNavTabDef> tabs;

  /// 当前页对应的页签 id；不在 [tabs] 里时无选中态（不崩）。
  final String? selectedId;

  final bool editing;
  final Color selectedColor;
  final Color unselectedColor;
  final Color indicatorColor;

  /// 选中图标色（缺省同 [selectedColor]；墨水屏下图标压在黑色
  /// 药丸上要反白，与标签色不同，单独传入）。
  final Color? selectedIconColor;

  /// 选中标签色（缺省同 [selectedColor]）。
  final Color? selectedLabelColor;

  /// 未选标签色（缺省同 [unselectedColor]）。
  final Color? unselectedLabelColor;

  /// 是否显示页签文字（底栏始终带文字，保留参数给桌面/紧凑场景）。
  final bool showLabels;

  final void Function(String id) onSelect;
  final VoidCallback onEnterEdit;
  final void Function(String id) onHide;
  final void Function(String draggedId, int targetVisibleIndex) onMove;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: showLabels ? 64 : 56,
      child: Row(
        children: [
          for (var i = 0; i < tabs.length; i++)
            Expanded(child: _buildTab(context, tabs[i], i)),
        ],
      ),
    );
  }

  Widget _buildTab(BuildContext context, BottomNavTabDef def, int index) {
    final content = _TabContent(
      key: Key('bottom-nav-tab-${def.id}'),
      def: def,
      selected: def.id == selectedId,
      editing: editing,
      selectedIconColor: selectedIconColor ?? selectedColor,
      selectedLabelColor: selectedLabelColor ?? selectedColor,
      unselectedColor: unselectedColor,
      unselectedLabelColor: unselectedLabelColor ?? unselectedColor,
      indicatorColor: indicatorColor,
      showLabel: showLabels,
      onHide: editing ? () => onHide(def.id) : null,
    );
    if (!editing) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onSelect(def.id),
        onLongPress: onEnterEdit,
        child: content,
      );
    }
    return DragTarget<String>(
      onMove: (details) {
        if (details.data != def.id) onMove(details.data, index);
      },
      builder: (context, candidate, rejected) {
        return LongPressDraggable<String>(
          data: def.id,
          feedback: Material(
            color: Colors.transparent,
            child: _DragFeedback(def: def, color: selectedColor),
          ),
          childWhenDragging: Opacity(opacity: 0.35, child: content),
          child: content,
        );
      },
    );
  }
}

class _TabContent extends StatelessWidget {
  const _TabContent({
    super.key,
    required this.def,
    required this.selected,
    required this.editing,
    required this.selectedIconColor,
    required this.selectedLabelColor,
    required this.unselectedColor,
    required this.unselectedLabelColor,
    required this.indicatorColor,
    required this.onHide,
    this.showLabel = true,
  });

  final BottomNavTabDef def;
  final bool selected;
  final bool editing;
  final Color selectedIconColor;
  final Color selectedLabelColor;
  final Color unselectedColor;
  final Color unselectedLabelColor;
  final Color indicatorColor;
  final VoidCallback? onHide;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final labelColor = selected ? selectedLabelColor : unselectedLabelColor;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: selected ? indicatorColor : Colors.transparent,
                  borderRadius: BorderRadius.circular(16),
                ),
                // 彩色立体图标（用户2026-12-18截图令）：自绘
                // 矢量全页签覆盖，选中全饱和放大、未选中同
                // 彩色略降饱和；演员库头像轮换仍走 iconBuilder，
                // 回落件即彩色图标。
                child:
                    def.iconBuilder?.call(
                      ColorfulNavIcon(
                        id: def.id,
                        size: showLabel ? 26 : 28,
                        selected: selected,
                      ),
                    ) ??
                    ColorfulNavIcon(
                      id: def.id,
                      size: showLabel ? 26 : 28,
                      selected: selected,
                    ),
              ),
              if (showLabel) ...[
                const SizedBox(height: 2),
                Text(
                  def.label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: labelColor,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (editing && onHide != null)
          Positioned(
            top: 2,
            right: 6,
            child: GestureDetector(
              key: Key('bottom-nav-hide-${def.id}'),
              behavior: HitTestBehavior.opaque,
              onTap: onHide,
              child: Container(
                width: 20,
                height: 20,
                decoration: const BoxDecoration(
                  color: Colors.red,
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.remove, size: 14, color: Colors.white),
              ),
            ),
          ),
      ],
    );
  }
}

/// 拖动中的反馈小片：图标 + 标签。
class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.def, required this.color});

  final BottomNavTabDef def;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withValues(alpha: 0.5), width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ColorfulNavIcon(id: def.id, size: 24, selected: true),
          const SizedBox(width: 6),
          Text(
            def.label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// 供 main.dart 的页索引映射引用（与 kBottomNavDefaultOrder 同序）。
const List<String> kBottomNavPageTabIds = kBottomNavDefaultOrder;
