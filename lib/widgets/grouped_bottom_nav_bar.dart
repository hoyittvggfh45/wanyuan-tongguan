import 'dart:io' show File;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/bottom_nav_prefs.dart';
import 'colorful_nav_icon.dart';
import 'editable_bottom_nav_bar.dart';
import 'module_builtin_icons.dart';

/// 鸿蒙影视实验版分组底栏（2026-12-14 用户定版）：
/// 主底栏 首页 | 多媒体 | 短剧（中间） | 阅读 | 我的。
/// 进入哪个分组，底部导航栏跟着变成那个组的页签（用户
/// 2026-12-14 15:55 定版「进入那个页签底部导航栏要跟着变」）：
/// 进多媒体底栏显 短剧/点播/演员库/网盘（直播随组尾），
/// 进阅读显 小说/漫画/听书（书架随组尾）；组内点页签切页
/// 底栏保持组内形态，点首槽返回按钮回主底栏（页面不动）。
/// 页内返回选择页签面板选了组内页签，底栏同样跟随进组；
/// 选首页/我的回主底栏。中间圆钮是全屏视频流直达，停主底栏；
/// 组内第一个「短剧」进短剧区列表，不是全屏流（用户
/// 2026-12-14 18:23 定版：全屏流只走中间圆钮）。
/// 导航栏显示位置不变（用户补令）：恒在底部同一槽位同高度，
/// 只是栏内页签内容跟着变。
/// 正式版不用此栏，零变化。

/// 实验版底栏透明玻璃外壳（用户 2026-12-14 18:28 令
/// 「底部导航栏全部使用透明玻璃」）：主底栏、组内底栏、
/// 短剧全屏流上、OLED/墨水屏下全走同一套——BackdropFilter
/// 毛玻璃模糊 + 高透渐变填充 + 高光描边，栏下内容透出来，
/// 不再有实色/静态半透明底的例外。正式版不用，零变化。
class GroupedGlassNavShell extends StatelessWidget {
  const GroupedGlassNavShell({
    super.key,
    required this.borderRadius,
    required this.child,
    this.bottomInset = 0,
  });

  final BorderRadius borderRadius;
  final Widget child;

  /// 贴底形态时让开手势区的内边距，玻璃底一并覆盖。
  final double bottomInset;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          key: const Key('grouped_glass_nav_shell'),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.white.withValues(alpha: 0.18),
                Colors.white.withValues(alpha: 0.06),
              ],
            ),
            borderRadius: borderRadius,
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.30),
              width: 0.8,
            ),
          ),
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: child,
          ),
        ),
      ),
    );
  }
}

class GroupedBottomNavBar extends StatefulWidget {
  const GroupedBottomNavBar({
    super.key,
    required this.selectedId,
    required this.selectedColor,
    required this.unselectedColor,
    required this.indicatorColor,
    required this.onSelect,
    this.onSelectDrama,
    this.navState = BottomNavState.defaults,
    this.moduleTabs = const {},
    this.onSelectModule,
    this.onLongPressModule,
  });

  /// 底栏偏好（隐藏集）：首页/阅读等按钮隐藏必须生效
  /// （2026-12-20 反馈隐藏无效，旧实现写死五槽不读它）。
  final BottomNavState navState;

  final String selectedId;
  final Color selectedColor;
  final Color unselectedColor;
  final Color indicatorColor;
  final ValueChanged<String> onSelect;

  /// 短剧双入口：true=中间圆钮全屏流，false=组内短剧区列表。
  /// 缺省退回普通 onSelect('drama')。
  final ValueChanged<bool>? onSelectDrama;

  /// 已装 DS/vpm 模块钮（组 id → 钮序，2026-12-23 用户令模块
  /// 装了在导航栏新增、短剧进短剧区/多媒体组、阅听进阅读
  /// 组；2026-12-24 续令安装也要和页签一起显示、卸载连
  /// 页签一起卸载）：组内底栏一排均分全显，装好当场
  /// 首屏可见，不再排尾部被横滑挤出屏外找不着；点按
  /// 回调模块 id 开模块，vpm 内嵌核心
  /// 模块区、DS 推页，不切底栏页签。没装/已卸的模块不在
  /// 表里、不占位，装卸靠 installedRevision 即时增减。
  final Map<String, List<BottomNavModuleTab>> moduleTabs;
  final ValueChanged<String>? onSelectModule;

  /// 模块钮长按（2026-12-31 用户令「底部导航vpm插件支持
  /// 长按卸载」）：回调模块 id，壳层只对 vpm 插件弹卸载
  /// 确认；内置原生页签不挂长按、长按不卸载。
  final ValueChanged<String>? onLongPressModule;

  @override
  State<GroupedBottomNavBar> createState() => _GroupedBottomNavBarState();
}

class _GroupedBottomNavBarState extends State<GroupedBottomNavBar> {
  /// 当前底栏形态：null = 主底栏，否则为分组 id（media/reading）。
  String? _groupId;

  /// 中间短剧直达时不跟随进多媒体组（短剧同属多媒体组，
  /// 但中间入口停在主底栏）。
  bool _suppressFollow = false;

  BottomNavGroup? get _group {
    for (final group in kBottomNavGroups) {
      if (group.id == _groupId) return group;
    }
    return null;
  }

  @override
  void didUpdateWidget(GroupedBottomNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedId == widget.selectedId) return;
    if (_suppressFollow) {
      _suppressFollow = false;
      return;
    }
    // 外部切页（页内返回选择页签面板等）：底栏跟随进组，
    // 首页/我的不在组内即回主底栏。
    _groupId = bottomNavGroupFor(widget.selectedId)?.id;
  }

  void _selectDramaEntry(bool fullscreenFeed) {
    final handler = widget.onSelectDrama;
    if (handler != null) {
      handler(fullscreenFeed);
    } else {
      widget.onSelect('drama');
    }
  }

  void _enterGroup(BottomNavGroup group) {
    setState(() => _groupId = group.id);
    final shown = bottomNavGroupShownTabIds(widget.navState, group);
    if (!shown.contains(widget.selectedId)) {
      // 进组落首个显示页签（小说藏了就落漫画）；多媒体首个
      // 是短剧区列表，不是全屏流。
      final first = shown.isEmpty ? group.tabIds.first : shown.first;
      if (first == 'drama') {
        _selectDramaEntry(false);
      } else {
        widget.onSelect(first);
      }
    } else if (group.id == 'media' && widget.selectedId == 'drama') {
      // 正停在全屏流时点多媒体：第一个是短剧区，切回列表。
      _selectDramaEntry(false);
    }
    // 已在组内其他页签就停在当前页，只换底栏。
  }

  void _backToMain() => setState(() => _groupId = null);

  void _selectMain(String id) {
    setState(() => _groupId = null);
    widget.onSelect(id);
  }

  void _selectCenterDrama() {
    setState(() => _groupId = null);
    if (widget.selectedId != 'drama') _suppressFollow = true;
    _selectDramaEntry(true);
  }

  @override
  Widget build(BuildContext context) {
    var group = _group;
    // 当前组被隐藏（管理页藏了阅读/多媒体）即回主底栏。
    if (group != null && !bottomNavGroupVisible(widget.navState, group.id)) {
      group = null;
    }
    final slots = groupedMainSlotIds(widget.navState);
    return SizedBox(
      height: 64,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        child: group == null
            ? Row(
                key: const ValueKey('grouped_nav_main'),
                children: [
                  for (final slot in slots)
                    Expanded(
                      child: switch (slot) {
                        'media' => _groupSlot(kBottomNavGroups[0]),
                        'reading' => _groupSlot(kBottomNavGroups[1]),
                        'drama' => _centerSlot(),
                        _ => _slot(slot),
                      },
                    ),
                ],
              )
            : _groupBar(group),
      ),
    );
  }

  /// 组内底栏：模块钮加进来后多媒体组一排 9 槽（返回+五
  /// 页签+多聚短剧/唱KTV/MusicK）。此前每槽至少 66 宽、
  /// 装不下横向滑动，MusicK 排在最右被滑出屏幕外，用户
  /// 装了也看不见、以为导航里没有（2026-12-24 00:30
  /// 视频）。改一排均分全显：槽宽随数量收（图标恒 26
  /// 大小一致，只收选中容器宽与标签字号），实在太窄
  /// （每槽不足 36）才横滑兜底。
  Widget _groupBar(BottomNavGroup group) {
    final tabs = bottomNavGroupShownTabIds(widget.navState, group);
    final modules = widget.moduleTabs[group.id] ?? const <BottomNavModuleTab>[];
    final count = 1 + tabs.length + modules.length;
    return LayoutBuilder(
      key: ValueKey('grouped_nav_group_bar_${group.id}'),
      builder: (context, constraints) {
        final fitWidth = constraints.maxWidth / count;
        final slotWidth = fitWidth >= 36 ? fitWidth : 66.0;
        final children = <Widget>[
          _returnSlot(slotWidth: slotWidth),
          for (final id in tabs)
            _slot(
              id,
              label: group.labelOverrides[id] ?? bottomNavTabDef(id).label,
              inGroup: true,
              slotWidth: slotWidth,
            ),
          for (final module in modules)
            _moduleSlot(group, module, slotWidth: slotWidth),
        ];
        if (fitWidth >= 36) {
          return Row(
            children: [for (final child in children) Expanded(child: child)],
          );
        }
        return SingleChildScrollView(
          key: const Key('grouped_nav_group_scroll'),
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final child in children)
                SizedBox(width: slotWidth, child: child),
            ],
          ),
        );
      },
    );
  }

  Widget _slot(
    String id, {
    String? label,
    bool inGroup = false,
    double slotWidth = 66,
  }) {
    final def = bottomNavTabDef(id);
    final selected = id == widget.selectedId;
    final color = selected ? widget.selectedColor : widget.unselectedColor;
    return InkWell(
      key: Key('grouped_nav_$id'),
      onTap: () => inGroup
          ? (id == 'drama' ? _selectDramaEntry(false) : widget.onSelect(id))
          : _selectMain(id),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: slotWidth >= 56 ? 54 : slotWidth - 2,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? widget.indicatorColor : Colors.transparent,
              borderRadius: BorderRadius.circular(16),
            ),
            // 彩色立体图标全页签（短剧/点播/演员库/网盘/直播/
            // 小说/漫画/听书/书架/首页/我的），选中高亮药丸。
            child: ColorfulNavIcon(id: id, size: 26, selected: selected),
          ),
          const SizedBox(height: 2),
          Text(
            label ?? def.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: slotWidth < 46 ? 9 : 11,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  /// 组内模块钮：已装 DS 模块（多聚短剧/聚多星/多聚阅听）
  /// 在所属分组底栏尾部新增，点开模块页，底栏形态不变。
  Widget _moduleSlot(
    BottomNavGroup group,
    BottomNavModuleTab module, {
    double slotWidth = 66,
  }) {
    return InkWell(
      key: Key('grouped_nav_module_${module.id}'),
      onTap: () => widget.onSelectModule?.call(module.id),
      onLongPress: widget.onLongPressModule == null
          ? null
          : () => widget.onLongPressModule!.call(module.id),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: slotWidth >= 56 ? 54 : slotWidth - 2,
            height: 32,
            alignment: Alignment.center,
            // 模块图标美化：优先模块自带图标（26 圆角裁切 +
            // 投影，与页签图标同尺寸同占位），没有/坏图回落
            // 同套彩色立体通用图标，不再细线图标混排。
            child: _moduleIcon(group, module),
          ),
          const SizedBox(height: 2),
          Text(
            module.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: slotWidth < 46 ? 9 : 11,
              fontWeight: FontWeight.w500,
              color: widget.unselectedColor,
            ),
          ),
        ],
      ),
    );
  }

  /// 模块钮图标：落盘真图标优先；已装存量没落盘图标的
  /// （多聚包清单没写 icon 字段）用内嵌真图标；再没有回落
  /// 同套彩色立体通用图标。用户 2026-12-30 令「模块安装
  /// 后图标要与原生导航栏里面的图标大小一样」：原生图标
  /// 26 框内底形只占 40/48（视觉约 21.7），模块图此前
  /// 铺满 26 看着大一圈；现容器仍 26 占位、图按同一
  /// 40/48 占比内缩居中，视觉宽高与原生一致不大不小。
  Widget _moduleIcon(BottomNavGroup group, BottomNavModuleTab module) {
    final builtin = kBuiltinModuleIcons[module.id];
    if (module.iconPath.isEmpty && builtin == null) {
      return ColorfulNavIcon(id: _moduleIconId(group, module), size: 26);
    }
    const visual = 26 * 40 / 48;
    return SizedBox(
      key: Key('grouped_nav_module_icon_${module.id}'),
      width: 26,
      height: 26,
      child: Center(
        child: Container(
          width: visual,
          height: visual,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(7 * 40 / 48),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.28),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7 * 40 / 48),
            child: module.iconPath.isNotEmpty
                ? Image.file(
                    File(module.iconPath),
                    width: visual,
                    height: visual,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => builtin != null
                        ? Image.memory(
                            builtin,
                            width: visual,
                            height: visual,
                            fit: BoxFit.cover,
                          )
                        : ColorfulNavIcon(
                            id: _moduleIconId(group, module),
                            size: 26,
                          ),
                  )
                : Image.memory(
                    builtin!,
                    width: visual,
                    height: visual,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => ColorfulNavIcon(
                      id: _moduleIconId(group, module),
                      size: 26,
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  String _moduleIconId(BottomNavGroup group, BottomNavModuleTab module) {
    final text = '${module.id} ${module.label}'.toLowerCase();
    if (text.contains('music') ||
        text.contains('ktv') ||
        module.label.contains('音乐') ||
        module.label.contains('唱K')) {
      return 'module_music';
    }
    return group.id == 'reading' ? 'module_reading' : 'module_media';
  }

  /// 组内底栏首槽：返回按钮图标（用户 2026-12-14 18:22 令
  /// 「底部导航栏第一个返回选择页签改返回按钮图标」），
  /// 点按回主底栏（当前页面不动），小字只留「返回」。
  Widget _returnSlot({double slotWidth = 66}) {
    return InkWell(
      key: const Key('grouped_nav_return'),
      onTap: _backToMain,
      child: Semantics(
        button: true,
        label: '返回选择页签',
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: slotWidth < 46 ? 2 : 14,
                vertical: 3,
              ),
              child: const ColorfulNavIcon(id: 'return', size: 26),
            ),
            const SizedBox(height: 2),
            Text(
              '返回',
              style: TextStyle(
                fontSize: slotWidth < 46 ? 9 : 11,
                fontWeight: FontWeight.w500,
                color: widget.unselectedColor,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _groupSlot(BottomNavGroup group) {
    final selected = group.contains(widget.selectedId);
    final color = selected ? widget.selectedColor : widget.unselectedColor;
    return InkWell(
      key: Key('grouped_nav_group_${group.id}'),
      onTap: () => _enterGroup(group),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 54,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? widget.indicatorColor : Colors.transparent,
              borderRadius: BorderRadius.circular(16),
            ),
            child: ColorfulNavIcon(id: group.id, size: 26, selected: selected),
          ),
          const SizedBox(height: 2),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                group.label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: color,
                ),
              ),
              Icon(LucideIcons.chevron_up, size: 11, color: color),
            ],
          ),
        ],
      ),
    );
  }

  /// 中间全屏视频流：圆圆的播放按钮（同全屏流中央大播放钮），
  /// 不带「短剧」文字，直达 DramaPage。
  Widget _centerSlot() {
    return InkWell(
      key: const Key('grouped_nav_drama_center'),
      onTap: _selectCenterDrama,
      // 栏高 64、圆钮 52：真居中上下各留 6，不上移。
      child: Center(
        child: Container(
          key: const Key('grouped_nav_drama_center_circle'),
          width: 52,
          height: 52,
          // 全部透明玻璃：中间圆钮也不用实色，选中色半透
          // 玻璃 + 高光描边，栏下内容透出来。
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.selectedColor.withValues(alpha: 0.35),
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
          child: const Icon(LucideIcons.play, size: 26, color: Colors.white),
        ),
      ),
    );
  }
}
