import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_variant.dart';
import 'module_role.dart';

/// 底部导航页签偏好（顺序 + 隐藏集）：只管移动壳底栏 6 个页签的排列与显隐。
/// 页索引语义在 main.dart 里由「页签 id ↔ 页索引」映射承担，本服务只认 id。

/// 页签 id 全集与默认顺序，下标与 LazyIndexedStack 子页一一对应：
/// 0 首页、1 短剧、2 演员库、3 直播、4 书架、5 网盘、6 我的。
/// 网盘 2026-12-14 用户令从首页顶部分类移到底部导航栏。
/// 「游戏」页签已于 12.87 随游戏/修仙/升级门禁一起去掉；
/// 存量顺序里的「游戏」由规整逻辑按未知 id 丢弃。
const List<String> kBottomNavFormalOrder = <String>[
  'home',
  'drama',
  'actress',
  'live',
  'library',
  'cloud',
  'mine',
];

/// 测试版底栏序（用户 2026-12-14 定版，2026-12-15 整树覆盖
/// 正式版同序）：小说/短剧/影视/漫画/听书进底部导航，打开哪个
/// 顶部只显哪个区的站点分类；演员库/直播/书架默认隐藏（分组
/// 底栏组内仍可达），网盘/我的保留。空壳版仍用正式序。
const List<String> kBottomNavHmysOrder = <String>[
  'home',
  'novel',
  'drama',
  'film',
  'comic',
  'listen',
  'actress',
  'live',
  'library',
  'cloud',
  'mine',
];

const List<String> kBottomNavDefaultOrder = kHmysUi
    ? kBottomNavHmysOrder
    : kBottomNavFormalOrder;

/// 默认隐藏集（测试版界面口径，正式版同；空壳版为空）。
const Set<String> kBottomNavDefaultHidden = kHmysUi
    ? <String>{'actress', 'live', 'library'}
    : <String>{};

/// 分组底栏组钮 id（多媒体/阅读）：不是页签，只进隐藏集，
/// 管理页可单独隐藏整组按钮（2026-12-20 反馈：首页按钮及
/// 阅读按钮隐藏无效——分组底栏此前写死五槽、根本不读隐藏集）。
const Set<String> kBottomNavGroupIds = <String>{'media', 'reading'};

const String kBottomNavOrderKey = 'bottom_nav_order_v1';
const String kBottomNavHiddenKey = 'bottom_nav_hidden_v1';
const String kBottomNavStyleKey = 'bottom_nav_style_v1';

/// 底栏模块钮隐藏集（2026-12-31 鸿蒙群反馈「这三个按钮能
/// 隐藏关闭吗」指底栏尾部唱KTV/EPG/iPTV 等已装模块钮）：
/// 按模块 id 隐藏，只藏底栏入口不卸载不影响模块区打开，
/// 默认空集即现样全显，设置底部导航管理里逐个开关。
const String kBottomNavHiddenModulesKey = 'bottom_nav_hidden_modules_v1';

/// 底部导航样式（2026-12-16 用户令：鉴权版也要支持切换）。
/// 双版共用同一套切换：鉴权版默认分组导航、测试版默认弧形
/// 导航，用户切了就按用户选的走，落盘后重启还在，切换当场
/// 生效不用重启。空壳版不走这两种样式（仍可编辑底栏）。
enum BottomNavStyle {
  grouped('grouped', '分组导航', '首页｜多媒体｜短剧流｜阅读｜我的'),
  arc('arc', '弧形导航', '首页｜短剧流｜我的，长按中间圆钮滑动选页签');

  const BottomNavStyle(this.storageValue, this.label, this.description);

  final String storageValue;
  final String label;
  final String description;
}

/// 本版默认导航样式：测试版弧形、鉴权版分组。
const BottomNavStyle kBottomNavDefaultStyle = kHmysTest
    ? BottomNavStyle.arc
    : BottomNavStyle.grouped;

/// 存量样式值规整：认不出的值回落本版默认，不让坏存量把
/// 底栏切没。
BottomNavStyle resolveBottomNavStyle(
  String? stored, {
  BottomNavStyle fallback = kBottomNavDefaultStyle,
}) {
  for (final style in BottomNavStyle.values) {
    if (style.storageValue == stored) return style;
  }
  return fallback;
}

/// 底栏状态：[order] 是全量顺序（恒含全部已知 id），[hidden] 是
/// 被隐藏的 id 集合。可见页签 = order 中不在 hidden 里的子序列。
@immutable
class BottomNavState {
  const BottomNavState({required this.order, required this.hidden});

  final List<String> order;
  final Set<String> hidden;

  static const BottomNavState defaults = BottomNavState(
    order: kBottomNavDefaultOrder,
    hidden: kBottomNavDefaultHidden,
  );

  @override
  bool operator ==(Object other) =>
      other is BottomNavState &&
      listEquals(other.order, order) &&
      setEquals(other.hidden, hidden);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(order), Object.hashAllUnordered(hidden));
}

/// 把存量（可能缺项、含未知 id）规整成合法状态：未知 id 丢弃，
/// 缺失的默认 id 按默认相对顺序补到末尾。无存量即默认态。
BottomNavState resolveBottomNavState(
  List<String>? storedOrder,
  List<String>? storedHidden,
) {
  if (storedOrder == null && storedHidden == null) {
    return BottomNavState.defaults;
  }
  final known = kBottomNavDefaultOrder.toSet();
  final order = <String>[];
  for (final id in storedOrder ?? const <String>[]) {
    if (known.contains(id) && !order.contains(id)) order.add(id);
  }
  // 缺失 id 按默认相对位置插入（新页签如网盘进存量顺序时落到
  // 默认槽位，不被甩到末尾）；用户已排的相对顺序不动。
  for (var i = 0; i < kBottomNavDefaultOrder.length; i++) {
    final id = kBottomNavDefaultOrder[i];
    if (!order.contains(id)) {
      order.insert(i.clamp(0, order.length), id);
    }
  }
  final hidden = <String>{
    for (final id in storedHidden ?? const <String>[])
      if (known.contains(id) || kBottomNavGroupIds.contains(id)) id,
  };
  return BottomNavState(order: order, hidden: hidden);
}

/// 可见页签 id 序列（order 中不在 hidden 里的子序列）。
List<String> visibleBottomNavIds(BottomNavState state) => <String>[
  for (final id in state.order)
    if (!state.hidden.contains(id)) id,
];

/// 组内「核心页签」：隐藏判定只看它们。演员库/直播/书架是
/// 默认隐藏集成员、分组内仍可达（既定口径），不参与组钮
/// 显隐、组内也恒显示，否则默认态直播/书架就没了。
const Map<String, List<String>> kBottomNavGroupCoreTabIds =
    <String, List<String>>{
      'media': <String>['drama', 'film', 'cloud'],
      'reading': <String>['novel', 'comic', 'listen'],
    };

/// 分组组钮是否显示：组钮被单独隐藏、或组内核心页签全被
/// 隐藏（不看小说把小说/漫画/听书都藏了），阅读/多媒体
/// 按钮整颗消失。
bool bottomNavGroupVisible(BottomNavState state, String groupId) {
  if (state.hidden.contains(groupId)) return false;
  final core = kBottomNavGroupCoreTabIds[groupId] ?? const <String>[];
  return core.any((id) => !state.hidden.contains(id));
}

/// 组内实际显示的页签：核心页签按隐藏集过滤，演员库/直播/
/// 书架恒显示（默认隐藏口径，见上）。
List<String> bottomNavGroupShownTabIds(
  BottomNavState state,
  BottomNavGroup group,
) => <String>[
  for (final id in group.tabIds)
    if (!state.hidden.contains(id) ||
        id == 'actress' ||
        id == 'live' ||
        id == 'library')
      id,
];

/// 分组主底栏实际槽位（首页|多媒体|短剧圆钮|阅读|我的按
/// 隐藏集过滤）。全藏时兜底留「我的」，底栏不许空。
List<String> groupedMainSlotIds(BottomNavState state) {
  final slots = <String>[
    if (!state.hidden.contains('home')) 'home',
    if (bottomNavGroupVisible(state, 'media')) 'media',
    if (!state.hidden.contains('drama')) 'drama',
    if (bottomNavGroupVisible(state, 'reading')) 'reading',
    if (!state.hidden.contains('mine')) 'mine',
  ];
  return slots.isEmpty ? const <String>['mine'] : slots;
}

/// 底栏实际可见序列（2026-12-13 覆盖装反馈定根）：18 开
/// 时演员库必显——覆盖装残留的隐藏集不许把演员库吞掉；
/// 18 关时演员库入口隐藏。直播同理常驻必显（2026-12-14
/// 群友覆盖装最新版「没有直播」）：存量隐藏集里有 live
/// 时入口整颗消失，看起来就是新版没直播，隐藏集不许吞
/// 直播入口（顺序仍按用户排的 order）。
List<String> bottomNavVisibleIdsFor(
  BottomNavState state, {
  required bool adultEnabled,
  bool hmysTest = kHmysUi,
}) {
  // 测试版界面口径（正式版同）：隐藏集照单全收（演员库/直播
  // 默认隐藏靠它，分组底栏组内入口不受此影响）；空壳版守卫
  // 不变：直播常驻、18 开演员库必显。
  if (hmysTest) {
    return [
      for (final id in state.order)
        if (!state.hidden.contains(id) && (id != 'actress' || adultEnabled)) id,
    ];
  }
  return [
    for (final id in state.order)
      if (id == 'live' ||
          (id == 'actress' ? adultEnabled : !state.hidden.contains(id)))
        id,
  ];
}

/// 底部导航偏好单例：每次变更先落盘再通知监听者。
class BottomNavPrefs extends ChangeNotifier {
  BottomNavPrefs({Future<SharedPreferences> Function()? prefsFactory})
    : _prefsFactory = prefsFactory ?? SharedPreferences.getInstance;

  final Future<SharedPreferences> Function() _prefsFactory;

  static final BottomNavPrefs instance = BottomNavPrefs();

  BottomNavState _state = BottomNavState.defaults;
  BottomNavStyle _style = kBottomNavDefaultStyle;
  Set<String> _hiddenModuleIds = const {};
  bool _loaded = false;

  BottomNavState get state => _state;

  /// 当前导航样式（分组/弧形），双版可切换。
  BottomNavStyle get style => _style;

  /// 底栏隐藏的已装模块 id 集（默认空，全显）。
  Set<String> get hiddenModuleIds => _hiddenModuleIds;

  bool isModuleHidden(String id) => _hiddenModuleIds.contains(id);
  bool get loaded => _loaded;

  List<String> get visibleIds => visibleBottomNavIds(_state);

  /// 读盘规整状态；重复调用安全（已加载直接返回当前状态）。
  Future<BottomNavState> load() async {
    if (_loaded) return _state;
    final prefs = await _prefsFactory();
    _state = resolveBottomNavState(
      prefs.getStringList(kBottomNavOrderKey),
      prefs.getStringList(kBottomNavHiddenKey),
    );
    _style = resolveBottomNavStyle(prefs.getString(kBottomNavStyleKey));
    _hiddenModuleIds = {
      for (final id in prefs.getStringList(kBottomNavHiddenModulesKey) ??
          const <String>[])
        if (id.trim().isNotEmpty) id,
    };
    _loaded = true;
    notifyListeners();
    return _state;
  }

  Future<void> _persist() async {
    final prefs = await _prefsFactory();
    await prefs.setStringList(kBottomNavOrderKey, _state.order);
    // 隐藏集按全量 order 的相对顺序落盘，读回稳定。
    await prefs.setStringList(kBottomNavHiddenKey, <String>[
      for (final id in _state.order)
        if (_state.hidden.contains(id)) id,
      // 组钮 id 不在 order 里，单独落盘，重启还在。
      for (final id in kBottomNavGroupIds)
        if (_state.hidden.contains(id)) id,
    ]);
  }

  /// 切换导航样式：先落盘再通知，壳层监听到当场换底栏，
  /// 不用重启。切到当前样式是空操作。
  Future<void> setStyle(BottomNavStyle style) async {
    if (style == _style && _loaded) return;
    final prefs = await _prefsFactory();
    await prefs.setString(kBottomNavStyleKey, style.storageValue);
    _style = style;
    notifyListeners();
  }

  /// 在可见序列里把 [id] 移到 [newVisibleIndex]：合并回全量
  /// order 时隐藏 id 占住原来的槽位、相对位置不变，可见槽位按
  /// 移动后的可见序列依次填回。
  Future<void> move(String id, int newVisibleIndex) async {
    final visible = visibleIds;
    final from = visible.indexOf(id);
    if (from < 0) return;
    final target = newVisibleIndex.clamp(0, visible.length - 1);
    if (target == from) return;
    final newVisible = [...visible]
      ..removeAt(from)
      ..insert(target, id);
    final visibleSet = visible.toSet();
    var cursor = 0;
    final newOrder = <String>[
      for (final slot in _state.order)
        visibleSet.contains(slot) ? newVisible[cursor++] : slot,
    ];
    _state = BottomNavState(order: newOrder, hidden: _state.hidden);
    await _persist();
    notifyListeners();
  }

  /// 隐藏页签。[id] 是最后一个可见页签时守卫拦下：返回 false
  /// 且不落盘、不改状态。
  Future<bool> hide(String id) async {
    final isGroup = kBottomNavGroupIds.contains(id);
    final visible = visibleIds;
    if (!isGroup && !visible.contains(id)) return false;
    if (!isGroup && visible.length <= 1) return false;
    if (_state.hidden.contains(id)) return false;
    final next = BottomNavState(
      order: _state.order,
      hidden: {..._state.hidden, id},
    );
    // 主底栏至少留一个槽位：藏到只剩兜底「我的」也拦下，
    // 不让用户把底栏藏空找不回设置。
    final slots = groupedMainSlotIds(next);
    if (slots.length == 1 &&
        slots.single == 'mine' &&
        next.hidden.contains('mine')) {
      return false;
    }
    _state = next;
    await _persist();
    notifyListeners();
    return true;
  }

  /// 恢复页签：从隐藏集移除，回到它在 order 里的原位置。
  Future<void> restore(String id) async {
    if (!_state.hidden.contains(id)) return;
    _state = BottomNavState(
      order: _state.order,
      hidden: {..._state.hidden}..remove(id),
    );
    await _persist();
    notifyListeners();
  }

  /// 隐藏/恢复单个底栏模块钮：先落盘再通知，底栏当场
  /// 增减，不卸载模块、模块区入口不受影响。
  Future<void> setModuleHidden(String id, bool hidden) async {
    if (id.trim().isEmpty || isModuleHidden(id) == hidden) return;
    final next = {..._hiddenModuleIds};
    hidden ? next.add(id) : next.remove(id);
    final prefs = await _prefsFactory();
    await prefs.setStringList(
      kBottomNavHiddenModulesKey,
      next.toList()..sort(),
    );
    _hiddenModuleIds = next;
    notifyListeners();
  }

  /// 恢复默认布局：清掉三个键，状态与导航样式回本版默认
  /// （鉴权版分组、测试版弧形）。
  Future<void> reset() async {
    final prefs = await _prefsFactory();
    await prefs.remove(kBottomNavOrderKey);
    await prefs.remove(kBottomNavHiddenKey);
    await prefs.remove(kBottomNavStyleKey);
    await prefs.remove(kBottomNavHiddenModulesKey);
    _state = BottomNavState.defaults;
    _style = kBottomNavDefaultStyle;
    _hiddenModuleIds = const {};
    notifyListeners();
  }
}

/// 底栏分组（2026-12-14 用户定版，2026-12-15 正式版同分组）：
/// 多媒体包括短剧/点播/演员库/网盘/直播，阅读包括小说/漫画/
/// 听书，中间是短剧全屏视频流直达。直播随多媒体、书架随阅读
/// （不丢入口，排在组尾）。音乐 2026-12-17 用户令全删。
class BottomNavGroup {
  const BottomNavGroup({
    required this.id,
    required this.label,
    required this.tabIds,
    this.labelOverrides = const {},
  });

  final String id;
  final String label;
  final List<String> tabIds;

  /// 组内显示名覆盖（影视在多媒体组里叫「点播」）。
  final Map<String, String> labelOverrides;

  bool contains(String tabId) => tabIds.contains(tabId);
}

const List<BottomNavGroup> kBottomNavGroups = <BottomNavGroup>[
  BottomNavGroup(
    id: 'media',
    label: '多媒体',
    tabIds: ['drama', 'film', 'actress', 'cloud', 'live'],
    labelOverrides: {'film': '点播'},
  ),
  BottomNavGroup(
    id: 'reading',
    label: '阅读',
    tabIds: ['novel', 'comic', 'listen', 'library'],
  ),
];

/// 页签所属分组（首页/我的不在组内返回 null）：进入哪个页签
/// 底栏跟着变成那个组的页签，靠它判定跟随形态。
BottomNavGroup? bottomNavGroupFor(String tabId) {
  for (final group in kBottomNavGroups) {
    if (group.contains(tabId)) return group;
  }
  return null;
}

/// 已装模块的底栏入口（用户 2026-12-23 截图令：三个 DS
/// 模块安装了应该在导航栏下面新增模块、小说在阅读那边显示、
/// 短剧模块显示在短剧区；同日令适配 MusicBox 音乐模块）：
/// 装了才在对应分组底栏尾部多一颗模块钮，点开进模块页；
/// 没装不占位。归属按模块 id/名判：多聚阅听等阅读类进
/// 阅读组，多聚短剧/聚多星等影视类与 MusicBox 音乐模块
/// 进多媒体组（短剧区同组）。
@immutable
class BottomNavModuleTab {
  const BottomNavModuleTab({
    required this.id,
    required this.label,
    this.iconPath = '',
  });

  /// 模块 id（DS 插件 id 或 vpm 模块 id，如
  /// duojudrama / com.blanktimeline.musicbox）。
  final String id;
  final String label;

  /// 模块自带图标落盘路径（vpm assets/module-icon.png /
  /// DS icon.png），空则底栏用彩色立体通用图标。
  final String iconPath;
}

String bottomNavModuleGroupFor(String pluginId, String title) {
  // 按角色对应分组（2026-12-24 用户令不能全部都是音乐
  // 模块、系统是系统的工具是工具）：听书/阅读进阅读组，
  // 短剧/网盘/直播/影视/工具/音乐进多媒体组，系统引擎
  // 与系统运行时不占内容底栏（空串，调用方跳过）。
  return moduleRoleFor(id: pluginId, name: title).navGroup;
}

/// 已装模块（DS + vpm）→ 分组底栏模块钮（组 id → 钮序）。
/// 已知件固定序：多媒体组多聚短剧、唱KTV，阅读组
/// 多聚阅听；其余模块按归属排在已知件之后、标题序。
Map<String, List<BottomNavModuleTab>> bottomNavModuleTabs(
  Iterable<({String id, String title})> installed, {
  Map<String, String> iconPaths = const {},
  Set<String> hiddenModuleIds = const {},
}) {
  // 聚多星/MusicBox 已删除（2026-12-23 用户令），已知序
  // 不再留两者，存量已装由各 store 墓碑扫除；MusicK 同日
  // 21:19 令恢复上架，已知序排唱KTV 之后。
  const knownOrder = [
    'duojudrama',
    'org.local.ktv',
    'org.jmwpower.musick',
    'duojuyuetting',
  ];
  final items = installed.toList()
    ..sort((a, b) {
      final ai = knownOrder.indexOf(a.id);
      final bi = knownOrder.indexOf(b.id);
      if (ai >= 0 || bi >= 0) {
        return (ai < 0 ? 99 : ai).compareTo(bi < 0 ? 99 : bi);
      }
      return a.title.compareTo(b.title);
    });
  final out = <String, List<BottomNavModuleTab>>{};
  for (final item in items) {
    // 演员库插件给 Koreplay 用，鸿蒙视界底栏不摆入口
    // （已装存量也隐藏，原生演员库页签不动）。
    if (isActressPluginModuleId(item.id)) continue;
    // 用户在底部导航管理里关掉的模块钮不摆底栏（只藏入口）。
    if (hiddenModuleIds.contains(item.id)) continue;
    final group = bottomNavModuleGroupFor(item.id, item.title);
    if (group.isEmpty) continue;
    out
        .putIfAbsent(group, () => <BottomNavModuleTab>[])
        .add(
          BottomNavModuleTab(
            id: item.id,
            label: item.title.trim().isEmpty ? item.id : item.title.trim(),
            iconPath: iconPaths[item.id] ?? '',
          ),
        );
  }
  return out;
}

/// 实验版返回选择页签可选序列：首页/我的 + 两组子页签全集
/// （演员库/直播/书架默认隐藏也够得着，页内门禁照常）。
const List<String> kHmysTabPickerIds = <String>[
  'home',
  'drama',
  'film',
  'actress',
  'cloud',
  'live',
  'novel',
  'comic',
  'listen',
  'library',
  'mine',
];
