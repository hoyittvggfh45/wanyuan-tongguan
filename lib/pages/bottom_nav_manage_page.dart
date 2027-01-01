import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_variant.dart';
import '../services/bottom_nav_prefs.dart';
import '../services/ds_binary_plugin.dart';
import '../services/ds_server_plugin.dart';
import '../services/midnight_gate.dart';
import '../services/module_role.dart';
import '../services/vpm_module.dart';
import '../widgets/bottom_nav_style_selector.dart';
import '../widgets/colorful_nav_icon.dart';
import '../widgets/editable_bottom_nav_bar.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/settings/settings_widgets.dart';

import 'package:fqapp/widgets/xp/xp_dialog.dart';

/// 底部导航管理页：调底栏页签的顺序之外的显隐（排序在底栏长按
/// 编辑态里拖），隐藏的页签在这里恢复，另有恢复默认布局。
/// （门禁已删，空壳版去游戏，2026-12-10：演员库常开，无未解锁标注。）
class BottomNavManagePage extends StatefulWidget {
  const BottomNavManagePage({super.key, this.prefs, this.installedModules});

  /// 可注入（测试用）；缺省用全局单例。
  final BottomNavPrefs? prefs;

  /// 可注入已装模块清单（测试用）；缺省读三家模块 store。
  final List<({String id, String title})>? installedModules;

  @override
  State<BottomNavManagePage> createState() => _BottomNavManagePageState();
}

class _BottomNavManagePageState extends State<BottomNavManagePage> {
  BottomNavPrefs get _prefs => widget.prefs ?? BottomNavPrefs.instance;

  /// 底栏会摆钮的已装模块（唱KTV/EPG/iPTV 等），逐个可隐藏。
  List<({String id, String title})> _modules = const [];

  @override
  void initState() {
    super.initState();
    _prefs.addListener(_onPrefsChanged);
    unawaited(_prefs.load());
    unawaited(_loadModules());
  }

  Future<void> _loadModules() async {
    try {
      final items = widget.installedModules ?? await _readInstalledModules();
      // 只列底栏真会摆钮的：演员库插件不摆、系统引擎不占栏。
      final shown = <({String id, String title})>[
        for (final item in items)
          if (!isActressPluginModuleId(item.id) &&
              bottomNavModuleGroupFor(item.id, item.title).isNotEmpty)
            item,
      ]..sort((a, b) => a.title.compareTo(b.title));
      if (mounted) setState(() => _modules = shown);
    } catch (_) {
      // 模块清单读不出只不摆这一节，不挡页签管理。
    }
  }

  Future<List<({String id, String title})>> _readInstalledModules() async {
    final ds = await DsBinaryPluginStore.instance.installed();
    final server = await DsServerPluginStore.instance.installed();
    final vpm = await VpmModuleStore.instance.installed();
    return [
      for (final info in ds.values) (id: info.id, title: info.title),
      for (final info in server.values)
        if (!info.adult || MidnightGate.activated.value)
          (id: info.id, title: info.name),
      for (final info in vpm.values)
        if (!info.isAdultModule || MidnightGate.activated.value)
          (id: info.id, title: info.name),
    ];
  }

  Widget _moduleRow(({String id, String title}) module) {
    final hidden = _prefs.isModuleHidden(module.id);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  module.title.trim().isEmpty ? module.id : module.title,
                  style: const TextStyle(fontSize: 15, color: Colors.white),
                ),
                Text(
                  hidden ? '已隐藏，只藏底栏入口' : '显示在底部导航栏',
                  style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                ),
              ],
            ),
          ),
          Switch(
            value: !hidden,
            onChanged: (show) =>
                unawaited(_prefs.setModuleHidden(module.id, !show)),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _prefs.removeListener(_onPrefsChanged);
    super.dispose();
  }

  void _onPrefsChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _hide(String id) async {
    final ok = await _prefs.hide(id);
    if (!ok && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('至少保留一个页签')));
    }
  }

  Future<void> _confirmReset() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('恢复默认布局'),
        content: const Text('底栏页签将回到默认顺序，隐藏的页签全部恢复显示，导航样式回到本版默认。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('恢复默认'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _prefs.reset();
  }

  Widget _tabRow(BottomNavTabDef def, {required bool hidden}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          ColorfulNavIcon(id: def.id, size: 28, selected: !hidden),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  def.label,
                  style: const TextStyle(fontSize: 15, color: Colors.white),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => hidden ? _prefs.restore(def.id) : _hide(def.id),
            child: Text(hidden ? '恢复' : '隐藏'),
          ),
        ],
      ),
    );
  }

  /// 分组组钮行（多媒体/阅读）：整组按钮单独隐藏/恢复，
  /// 与页签隐藏同集落盘（2026-12-20 反馈阅读按钮隐藏无效）。
  Widget _groupRow(BottomNavGroup group) {
    final hidden = !bottomNavGroupVisible(_prefs.state, group.id);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          ColorfulNavIcon(id: group.id, size: 28, selected: !hidden),
          const SizedBox(width: 14),
          Expanded(
            child: Text(
              '${group.label}按钮',
              style: const TextStyle(fontSize: 15, color: Colors.white),
            ),
          ),
          TextButton(
            onPressed: () async {
              if (!hidden) {
                await _hide(group.id);
                return;
              }
              // 组钮可能因核心页签全藏而消失：恢复时一并
              // 恢复核心页签，不然点恢复按钮还是不出来。
              await _prefs.restore(group.id);
              for (final id
                  in kBottomNavGroupCoreTabIds[group.id] ?? const <String>[]) {
                await _prefs.restore(id);
              }
            },
            child: Text(hidden ? '恢复' : '隐藏'),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: moyiMutedOnDark,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _prefs.state;
    final visible = visibleBottomNavIds(state);
    final hiddenIds = <String>[
      for (final id in state.order)
        if (state.hidden.contains(id)) id,
    ];
    return SettingsScaffold(
      title: '底部导航管理',
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          // 导航样式双版可切换（2026-12-16 用户令鉴权版也要
          // 支持切换）：鉴权版默认分组、测试版默认弧形，点选
          // 当场换底栏。空壳版不走这两种样式，不摆这一节。
          if (kHmysUi) ...[
            _sectionTitle('导航样式'),
            SettingsGroupCard(
              showDividers: false,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: BottomNavStyleSelector(prefs: _prefs),
                ),
              ],
            ),
          ],
          _sectionTitle('当前显示'),
          SettingsGroupCard(
            children: [
              for (final id in visible)
                _tabRow(bottomNavTabDef(id), hidden: false),
            ],
          ),
          _sectionTitle('已隐藏'),
          SettingsGroupCard(
            children: [
              if (hiddenIds.isEmpty)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: Text(
                    '暂无隐藏的页签',
                    style: TextStyle(fontSize: 13, color: moyiMutedOnDark),
                  ),
                )
              else
                for (final id in hiddenIds)
                  _tabRow(bottomNavTabDef(id), hidden: true),
            ],
          ),
          if (_modules.isNotEmpty) ...[
            _sectionTitle('底栏模块按钮'),
            SettingsGroupCard(
              children: [for (final module in _modules) _moduleRow(module)],
            ),
          ],
          if (kHmysUi) ...[
            _sectionTitle('主底栏按钮'),
            SettingsGroupCard(
              children: [for (final group in kBottomNavGroups) _groupRow(group)],
            ),
          ],
          const SizedBox(height: 24),
          OutlinedButton(onPressed: _confirmReset, child: const Text('恢复默认布局')),
        ],
      ),
    );
  }
}
