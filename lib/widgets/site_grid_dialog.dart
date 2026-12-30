import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../hiker/haikuo_clipboard.dart';
import '../hiker/hiker_sites.dart';
import '../services/site_id_utils.dart';
import '../services/idj_plugin_store.dart';
import '../services/playlet_share.dart';
import '../services/site_category.dart';
import '../services/site_detect_batch.dart';
import '../services/site_recycle_bin.dart';
import '../services/midnight_gate.dart';
import '../services/site_health.dart';
import '../services/site_thumb_cache.dart';
import '../services/site_library.dart';
import '../services/rss_subscription.dart';
import '../services/source_registry.dart';
import 'plugin_zone_view.dart';
import 'rss_manage_sheet.dart';
import 'series_detail/moyi_detail_theme.dart';
import '../pages/source_detect_page.dart';
import 'site_thumb_image.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import 'xp/minimized_windows.dart';
import 'xp/xp_window_kit.dart';
import 'package:fqapp/widgets/xp/xp_dialog_shell.dart';

/// 站点在哪个区：builtin 内置区 / import 导入区 / plugin 插件区。
///
/// 插件区是用户 2026-11-26 新令（推翻 2026-11-24「不要插件系统」
/// 的旧令）：安卓与 iOS 同一界面结构，选站由两区变三区。
/// 2026-11-27 新布局令：插件市场与安装管理全套在「我的」页
/// 内嵌插件管理区段，弹窗里不再有市场区段与添加按钮；已装
/// 插件站能看、能点、能播，长按卸载与内置/导入区同口径
/// （2026-12-16 用户报短剧区站点不能长按卸载后放开，短剧
/// 站多落扩展区）。旧调用点不传
/// `enablePluginZone` 时仍是两区，行为不变。
enum SiteGridZone { builtin, import, plugin }

extension SiteGridZoneLabel on SiteGridZone {
  String get label => switch (this) {
    SiteGridZone.builtin => '内置区',
    SiteGridZone.import => '导入区',
    SiteGridZone.plugin => '扩展区',
  };
}

/// 区内分组：短剧 / 视频 / 午夜是老分组（短剧选择器与导入区仍用）；
/// film 起的五组是内置站自动分类（2026-11-28 用户令「639 站点
/// 列表分类」）：影视区的内置区按内容形态分类——非成人视频归
/// 「影视」，成人影视按来源形态二级拆 Python / Jar / 书源 / 其他
/// （分类规则在 services/site_category.dart，调用方组表时算好，
/// 弹窗内不猜）。novel / adultNovel / audio / adultAudio 四组是
/// 小说 / 听书区切换面用的阅读分组（2026-12-02 补，与 site_category
/// 的小说 / 成人小说 / 听书 / 成人听书四类同名同义，组表在
/// services/reading_zone_sites.dart）。新组只在调用方给了条目时
/// 才出现，不影响老调用点。
enum SiteGridGroup {
  shortDrama,
  video,
  midnight,
  film,
  adultFilmPy,
  adultFilmJar,
  adultFilmBook,
  adultFilmOther,
  novel,
  adultNovel,
  audio,
  adultAudio,
  comic,
  adultComic,
}

extension SiteGridGroupLabel on SiteGridGroup {
  String get label => switch (this) {
    SiteGridGroup.shortDrama => '短剧',
    SiteGridGroup.video => '视频',
    SiteGridGroup.midnight => '午夜',
    SiteGridGroup.film => '影视',
    SiteGridGroup.adultFilmPy => '成人影视 · Python 站',
    SiteGridGroup.adultFilmJar => '成人影视 · Jar 站',
    SiteGridGroup.adultFilmBook => '成人影视 · 书源站',
    SiteGridGroup.adultFilmOther => '成人影视 · 其他',
    SiteGridGroup.novel => '小说',
    SiteGridGroup.adultNovel => '成人小说',
    SiteGridGroup.audio => '听书',
    SiteGridGroup.adultAudio => '成人听书',
    SiteGridGroup.comic => '漫画',
    SiteGridGroup.adultComic => '成人漫画',
  };
}

/// 切换站点弹窗的一行：站 id、显示名、所在区、区内分组。
typedef SiteGridEntry = ({
  String id,
  String name,
  SiteGridZone zone,
  SiteGridGroup group,
});

/// 站点列表可见条目：全区内置站照常显示（2026-12-17 用户卸载
/// 重装开 18 报直播/听书/其他区内置都没有，定根为弹窗把内置区
/// 整表过滤）；没开 18 只不显示成人站点。弹窗与单测共用。
bool siteGridGroupIsAdult(SiteGridGroup group) =>
    group == SiteGridGroup.midnight ||
    group == SiteGridGroup.adultFilmPy ||
    group == SiteGridGroup.adultFilmJar ||
    group == SiteGridGroup.adultFilmBook ||
    group == SiteGridGroup.adultFilmOther ||
    group == SiteGridGroup.adultNovel ||
    group == SiteGridGroup.adultAudio ||
    group == SiteGridGroup.adultComic;

List<SiteGridEntry> visibleSiteGridEntries(
  List<SiteGridEntry> entries, {
  required bool adultEnabled,

  /// 登记行成人标记判定（B7）：条目本身不带成人字段，此前
  /// 只靠站名关键词/分组判，isAdult 标记站名不带关键词的
  /// 成人站（市场单站/短剧站）没开 18 也漏。弹窗传登记表
  /// 查询，单测可注入。
  bool Function(SiteGridEntry entry)? isAdultEntry,
}) => [
  for (final entry in entries)
    if (adultEnabled ||
        !(isAdultEntry?.call(entry) ?? false) &&
            !siteGridAutoAdult(
              name: entry.name,
              groupIsAdult: siteGridGroupIsAdult(entry.group),
            ))
      entry,
];

/// 当前站回落（纯函数，可单测）：当前站还在可见表里就留着；不在了
/// （弹窗里删/藏了当前站）就回落到可见表首站；表空了回 null，调用方
/// 保留旧站、不留野 id。
String? resolveCurrentSiteId(String? currentId, List<String> visibleIds) {
  if (currentId != null && visibleIds.contains(currentId)) return currentId;
  return visibleIds.isEmpty ? null : visibleIds.first;
}

/// 长按删/藏的执行入口（三个调用点共用）：导入站走修仙版自己的
/// [SourceRegistry.removeCustom] 真删除（删登记；Python 导入站同时
/// 删除本地文件副本；jar 站只释放、不删文件）；内置站走
/// [SourceRegistry.uninstallBuiltinSite] **真删模块文件**（站表消失、
/// 不可播、重启不复活），要装回来去「站源管理 → 内置站点模块」按随包
/// 快照装回，或从外部 json/zip 导入。行 id 先归一化成核心站 id：种子行
/// `seed_x` / jar 行 `jar:zakatv:ZakaXxx` 与裸站行 `x` 是同一站，
/// 站源管理里的开关管的也是裸 id，归一化后两边才对得上。
///
/// 2026-12-08 起内置站是「可装卸模块」：这里走
/// [SourceRegistry.uninstallBuiltinSite] 真删文件，「内置站点模块」页里
/// 可一键装回或从外部安装、更新、替换。
/// 返回 true 表示删/卸载成了，弹窗把该行摘掉；false 则行留着。
Future<bool> deleteSiteGridEntry(SiteGridEntry entry) async {
  if (entry.zone != SiteGridZone.builtin) {
    // 导入区与扩展区同口径真卸载（2026-12-16 用户报短剧区
    // 站点不能长按卸载：短剧站多落扩展区，旧口径扩展区长按
    // 只提示去插件管理）。指针型插件站卸本体防对账复活，
    // 其余摘登记/文件/墓碑，见 uninstallSiteEntry。
    await SourceRegistry.instance.uninstallSiteEntry(entry.id);
    return true;
  }
  await SourceRegistry.instance.uninstallBuiltinSite(
    adultSiteIdForUnifiedId(entry.id),
  );
  return true;
}

/// 切换站点弹窗：居中弹窗（非底部弹层），站点按四列网格排列，
/// 点一项即选中并关闭，返回该站 id；点空白或返回则返回 null。
/// 站多时网格在弹窗内滚动（最高占屏高六成），站少时弹窗按内容收缩。
///
/// 区签栏（内置区 / 导入区，启用插件区时加插件区，带站数）在顶栏
/// 下方，点签或左右滑切区；区内再按短剧 / 视频 / 午夜分组（组标题
/// 「名 + 空格 + 数」）。搜索框只过滤活动区内的站。长按哪个站点
/// 就卸载哪个（见 [deleteSiteGridEntry]，确认框由弹窗内弹，导入站
/// 删、内置/扩展区站卸载进回收站，短剧区站点同口径）。编辑态
/// 从顶栏「编辑」进（拖动排序/点卡菜单）。
Future<String?> showSiteGridDialog({
  required BuildContext context,
  required List<SiteGridEntry> sites,
  String? selectedId,
  SiteGridZone initialZone = SiteGridZone.builtin,
  Future<bool> Function(SiteGridEntry entry)? onDeleteSite,

  /// 非空时弹窗标题行右上角显示导入图标钮（2026-11-29 用户
  /// 令，照魔蚁站点列表同位钮）：点钮先关弹窗、再调此回调
  /// （调用方走导入分流框——本地多选 / 远程配置，见
  /// site_import_flow.dart——导完重开弹窗并落到新站所在区）。
  /// 不跳任何管理页。不传则无钮（行为不变）。
  Future<void> Function()? onImport,

  /// 重开弹窗时要滚动定位到的站 id（导入成功后调用方传新站
  /// id，配合 initialZone 落到新站所在区）：弹窗首帧后把该站
  /// 卡滚进可视区。不传则不定位（行为不变）。
  String? focusSiteId,

  /// 导入区空时的提示：默认指去「站源管理」导入。影视/午夜切换器
  /// 的统一表自 2026-11-24 起含用户导入站（见 `videoZoneSiteEntries`），
  /// 导入一个视频站就会出现在这里，两个调用点不再覆盖短提示。
  String emptyImportHint = '导入区还没有站，去「站源管理」导入一个',

  /// 内置区为空且非搜索态时显示的整句（调用方在站点库装载
  /// 失败时传中文原因，见 SiteLibraryService.
  /// bundledLoadFailureHintZh）：失败直接上屏，用户截图即可
  /// 定案，不再只剩「没有匹配的站点」一句空话。不传则用
  /// 默认空态文案（行为不变）。
  String? builtinEmptyHint,

  /// 站点透视（魔蚁同步批 C1）的注入缝：不传用真实单例
  /// （SiteThumbCache.instance + 首页取封面）；测试 / 预览传假的。
  SiteThumbCache? thumbCache,
  SiteThumbFetcher? thumbFetcher,
  Widget Function(String url)? thumbImageBuilder,

  /// 插件区开关：三个生产调用点（片库影视 / 短剧 / 午夜）传 true，
  /// 弹窗变三区，插件区只显示已装插件站（市场与管理在「我的 →
  /// 插件管理」页）；其余调用点默认两区。
  bool enablePluginZone = false,

  /// 本区允许并入的 idj 插件类型（B5）：影视 {'video'}、
  /// 短剧 {'shortdrama'}、阅读三区空集。null=旧口径全收，
  /// 只留无区概念调用点；生产调用点必须传，防 idj 串区。
  Set<String>? idjTypes,

  /// 插件仓库注入缝：不传用登记表的共用实例；测试 / 预览传假的。
  IdjPluginStore? pluginStore,

  /// 海阔站并入插件区（2026-12-05 海阔移植一期）：开时插件区
  /// 对账把海阔站条目一并合并进来（与 idj 插件站共用一个区），
  /// 海阔条目长按出卸载/分享菜单（走下面两个回调）。只有影视区
  /// 两个调用点传 true，其余调用点行为不变。
  bool enableHikerInPluginZone = false,
  Future<bool> Function(SiteGridEntry entry)? onUninstallHiker,
  Future<String?> Function(SiteGridEntry entry)? onShareHiker,

  /// 导出单条海阔规则文件（`.json`）并调系统分享，返回给用户看的提示语；
  /// null = 导出失败。不传则菜单里不出现这一项。
  Future<String?> Function(SiteGridEntry entry)? onExportHiker,

  /// 批量导出选中的海阔规则（打成 zip），返回提示语；null = 失败。
  /// 不传则批量条里不出现「导出」钮。
  Future<String?> Function(List<SiteGridEntry> entries)? onExportHikerBatch,

  /// 长按单个站「爬取数据」（2026-12-08 用户令：选择站点也要能
  /// 直接把这个站的数据爬进本地库）。只在非内置区条目上挂——
  /// 内置站是 App 自带源，不涉及爬取。不传则菜单不出现该项
  /// （行为不变）。
  Future<void> Function(SiteGridEntry entry)? onCrawlSite,

  /// 冷启秒开时内存站表可能还没装载（市场装的站全不在快照里）：
  /// 弹窗打开后后台等登记表装载完，用此回调重算整表并入弹窗，
  /// 不挡秒开、装完自动显。不传则只用打开时的快照。
  List<SiteGridEntry> Function()? entriesRefresher,
}) async {
  if (sites.isEmpty && !enablePluginZone) return null;
  final screenHeight = MediaQuery.of(context).size.height;
  return showDialog<String>(
    context: context,
    builder: (dialogContext) {
      return SiteGridDialog(
        sites: sites,
        selectedId: selectedId,
        initialZone: initialZone,
        onDeleteSite: onDeleteSite,
        onImport: onImport,
        focusSiteId: focusSiteId,
        emptyImportHint: emptyImportHint,
        builtinEmptyHint: builtinEmptyHint,
        maxHeight: screenHeight * 0.6,
        thumbCache: thumbCache,
        thumbFetcher: thumbFetcher,
        thumbImageBuilder: thumbImageBuilder,
        enablePluginZone: enablePluginZone,
        idjTypes: idjTypes,
        pluginStore: pluginStore,
        enableHikerInPluginZone: enableHikerInPluginZone,
        onUninstallHiker: onUninstallHiker,
        onShareHiker: onShareHiker,
        onExportHiker: onExportHiker,
        onExportHikerBatch: onExportHikerBatch,
        onCrawlSite: onCrawlSite,
        entriesRefresher: entriesRefresher,
      );
    },
  );
}

class SiteGridDialog extends StatefulWidget {
  const SiteGridDialog({
    super.key,
    required this.sites,
    this.selectedId,
    this.initialZone = SiteGridZone.builtin,
    this.onDeleteSite,
    this.onImport,
    this.focusSiteId,
    this.emptyImportHint = '导入区还没有站，去「站源管理」导入一个',
    this.builtinEmptyHint,
    this.maxHeight = 500,
    this.thumbCache,
    this.thumbFetcher,
    this.thumbImageBuilder,
    this.enablePluginZone = false,
    this.idjTypes,
    this.pluginStore,
    this.enableHikerInPluginZone = false,
    this.onUninstallHiker,
    this.onShareHiker,
    this.onExportHiker,
    this.onExportHikerBatch,
    this.onCrawlSite,
    this.entriesRefresher,
  });

  final List<SiteGridEntry> sites;
  final String? selectedId;
  final SiteGridZone initialZone;
  final Future<bool> Function(SiteGridEntry entry)? onDeleteSite;

  /// 标题行右上角导入钮回调（见 [showSiteGridDialog] 同名参数）。
  final Future<void> Function()? onImport;

  /// 滚动定位目标站 id（见 [showSiteGridDialog] 同名参数）。
  final String? focusSiteId;
  final String emptyImportHint;

  /// 内置区为空且非搜索态时显示的整句（见 [showSiteGridDialog]
  /// 同名参数）；null 时用默认空态文案。
  final String? builtinEmptyHint;
  final double maxHeight;

  /// 站点透视注入缝（见 [showSiteGridDialog] 同名参数）。
  final SiteThumbCache? thumbCache;
  final SiteThumbFetcher? thumbFetcher;
  final Widget Function(String url)? thumbImageBuilder;

  /// 插件区开关与仓库注入缝（见 [showSiteGridDialog] 同名参数）。
  final bool enablePluginZone;
  final Set<String>? idjTypes;
  final IdjPluginStore? pluginStore;

  /// 海阔并区开关与长按回调（见 [showSiteGridDialog] 同名参数）。
  final bool enableHikerInPluginZone;
  final Future<bool> Function(SiteGridEntry entry)? onUninstallHiker;
  final Future<String?> Function(SiteGridEntry entry)? onShareHiker;

  /// 导出单条海阔规则文件（见 [showSiteGridDialog] 同名参数）。
  final Future<String?> Function(SiteGridEntry entry)? onExportHiker;

  /// 批量导出海阔规则（见 [showSiteGridDialog] 同名参数）。
  final Future<String?> Function(List<SiteGridEntry> entries)?
  onExportHikerBatch;

  /// 长按站「爬取数据」（见 [showSiteGridDialog] 同名参数）。
  final Future<void> Function(SiteGridEntry entry)? onCrawlSite;
  final List<SiteGridEntry> Function()? entriesRefresher;

  @override
  State<SiteGridDialog> createState() => _SiteGridDialogState();
}

class _SiteGridDialogState extends State<SiteGridDialog> {
  final _searchController = TextEditingController();
  final _listScrollController = ScrollController();
  List<SiteGridEntry> _lastFiltered = const [];
  List<SiteGridGroup> _lastGroups = const [];
  bool _lastSearching = false;
  late List<SiteGridEntry> _entries;
  late int _zoneIndex;
  int _flipDirection = 1;
  String _query = '';

  /// 定位目标站卡的键（focusSiteId 命中时套在站卡外层）。
  final _focusTileKey = GlobalKey();

  /// 定位补滚的定时器：dispose 时统一取消。
  final _focusTimers = <Timer>[];

  /// 批量管理（2026-12-06 用户令）：批量模式下点站卡是勾选，不关弹窗；
  /// 底部一键删除／卸载。海阔站（插件区）与导入站走同一套。
  bool _batchMode = false;
  bool _batchBusy = false;
  final Set<String> _batchSelected = {};

  /// 批量选中态的强调色（深底上够亮，与底部删除钮同色系）。
  static const _batchAccent = Color(0xFFE5484D);

  // --- 成人区/普通影视区 + 编辑态 + 回收站（2026-12-12 用户令）---
  SiteGridLayout _layout = SiteGridLayout();
  bool _adultZone = false;
  bool _editMode = false;

  bool _groupIsAdult(SiteGridGroup group) => siteGridGroupIsAdult(group);

  /// 登记行成人标记（B7）：站点库行/市场行/Hope/idj 行的
  /// isAdult/adult 是第一手口径，站名关键词只是兜底。
  bool _registryAdultEntry(SiteGridEntry entry) {
    final row = SourceRegistry.instance.customById(entry.id);
    return row?.extra['isAdult'] == true || row?.extra['adult'] == true;
  }

  /// 成人判定缓存（2026-12-18 滑动卡顿定根）：旧实现每次 build
  /// 逐站线性扫登记表+68 个关键词子串匹配，一次 build 跑约 7 遍
  /// 全表。弹窗生命周期内判定不变（改区/整理时清缓存）。
  final Map<String, bool> _adultCache = {};

  bool _isAdultEntry(SiteGridEntry entry) => _adultCache.putIfAbsent(
    entry.id,
    () =>
        _registryAdultEntry(entry) ||
        _layout.isAdult(
          id: entry.id,
          name: entry.name,
          groupIsAdult: _groupIsAdult(entry.group),
        ),
  );

  /// 可见条目：回收站里的不显示，一键整理隐藏的重复站不显示。
  List<SiteGridEntry> get _visibleEntries {
    final recycled = SiteRecycleBin.instance.ids;
    return [
      for (final entry in visibleSiteGridEntries(
        _entries,
        adultEnabled: MidnightGate.activated.value,
        isAdultEntry: _registryAdultEntry,
      ))
        if (!recycled.contains(entry.id) &&
            !_layout.hiddenDuplicates.contains(entry.id))
          entry,
    ];
  }

  int _adultCount(bool adult) =>
      _visibleEntries.where((entry) => _isAdultEntry(entry) == adult).length;

  Future<void> _loadLayoutAndRecycle() async {
    final layout = await SiteGridLayoutStore.load();
    await SiteRecycleBin.instance.load();
    if (!mounted) return;
    _adultCache.clear();
    setState(() {
      _layout = layout;
      _landOnNonEmptyZone();
    });
    // 打开自动定位当前站：跨成人/普通区先切到所在区再滚动高亮。
    final focusId = _focusTarget;
    if (focusId != null) {
      for (final entry in _visibleEntries) {
        if (entry.id != focusId) continue;
        final adult = _isAdultEntry(entry);
        if (adult != _adultZone) {
          setState(() => _adultZone = adult);
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToFocus();
        });
        break;
      }
    }
  }

  Future<void> _saveLayout() => SiteGridLayoutStore.save(_layout);

  /// 手动改区（长按菜单/拖到页签）：记住，一键整理不覆盖。
  Future<void> _moveEntryToAdultZone(SiteGridEntry entry, bool adult) async {
    _adultCache.remove(entry.id);
    setState(() {
      _layout.adultOverrides[entry.id] = adult;
      _layout.manualIds.add(entry.id);
    });
    await _saveLayout();
    _snackHere('「${entry.name}」已移到${adult ? '成人区' : '普通影视区'}');
  }

  /// 一键整理分类：自动归区、去重同名、失效标记，出清单。
  Future<void> _organize() async {
    final result = siteGridOrganize(
      layout: _layout,
      entries: [
        for (final entry in _visibleEntries)
          (
            id: entry.id,
            name: entry.name,
            groupIsAdult: _groupIsAdult(entry.group),
          ),
      ],
      isDead: (id) => SiteDetectResults.instance.isDead(id),
    );
    await _saveLayout();
    if (!mounted) return;
    setState(() {});
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        key: const ValueKey('site-grid-organize-result'),
        title: const Text(
          '一键整理完成',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Text(result.summaryText, style: const TextStyle(fontSize: 14)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 卸载进回收站（软删）：列表消失，可恢复；清空回收站才真删。
  Future<void> _recycleEntries(
    List<SiteGridEntry> targets,
    String origin,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await SiteRecycleBin.instance.addAll([
      for (final entry in targets)
        SiteRecycleEntry(
          id: entry.id,
          name: entry.name,
          zone: entry.zone.name,
          group: entry.group.name,
          origin: origin,
          deletedAtMs: now,
        ),
    ]);
    if (!mounted) return;
    setState(() {});
    _snackHere(
      targets.length == 1
          ? '「${targets.first.name}」已移入回收站，可恢复'
          : '${targets.length} 个站已移入回收站，可恢复',
    );
  }

  /// 点回收站弹窗口：列表逐个恢复/全部恢复/清空（确认后真删）。
  Future<void> _showRecycleBin() async {
    await SiteRecycleBin.instance.load();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final recycled = SiteRecycleBin.instance.entries.value;
          return XpDialogShell(
            key: const ValueKey('site-recycle-bin-dialog'),
            title: '回收站（${recycled.length}）',
            maxWidth: 520,
            contentColor: moyiSheetFillNow,
            onMinimize: () => minimizeCurrentDialog(
              dialogContext,
              id: 'site-recycle-bin',
              title: '回收站',
              labelBuilder: () => '回收站（${SiteRecycleBin.instance.count}）',
              restoreBuilder: (_) =>
                  _RecycleBinRestoreHost(onRestore: _showRecycleBin),
            ),
            onClose: () => Navigator.of(dialogContext).maybePop(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 520),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '恢复后回原区原顺序；清空回收站确认后真删，不可恢复。',
                      style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                    ),
                    const SizedBox(height: 10),
                    if (recycled.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Text(
                          '回收站是空的',
                          style: TextStyle(color: moyiMutedOnDark),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: recycled.length,
                          itemBuilder: (context, index) {
                            final entry = recycled[index];
                            return ListTile(
                              key: ValueKey('site-recycle-row-${entry.id}'),
                              dense: true,
                              title: Text(
                                entry.name,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                ),
                              ),
                              subtitle: Text(
                                entry.origin,
                                style: TextStyle(
                                  color: moyiMutedOnDark,
                                  fontSize: 11,
                                ),
                              ),
                              trailing: TextButton(
                                key: ValueKey(
                                  'site-recycle-restore-${entry.id}',
                                ),
                                onPressed: () async {
                                  await SiteRecycleBin.instance.restore([
                                    entry.id,
                                  ]);
                                  setDialogState(() {});
                                  if (mounted) setState(() {});
                                },
                                child: const Text('恢复'),
                              ),
                            );
                          },
                        ),
                      ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        TextButton(
                          key: const ValueKey('site-recycle-restore-all'),
                          onPressed: recycled.isEmpty
                              ? null
                              : () async {
                                  await SiteRecycleBin.instance.restore([
                                    for (final entry in recycled) entry.id,
                                  ]);
                                  setDialogState(() {});
                                  if (mounted) setState(() {});
                                },
                          child: const Text('全部恢复'),
                        ),
                        const Spacer(),
                        TextButton(
                          key: const ValueKey('site-recycle-clear'),
                          onPressed: recycled.isEmpty
                              ? null
                              : () async {
                                  final cleared = await _clearRecycleBin(
                                    dialogContext,
                                  );
                                  if (cleared) {
                                    setDialogState(() {});
                                    if (mounted) setState(() {});
                                  }
                                },
                          child: Text(
                            '清空回收站',
                            style: TextStyle(color: XpPalette.destructiveInk),
                          ),
                        ),
                        TextButton(
                          onPressed: () => Navigator.of(dialogContext).pop(),
                          child: const Text('关闭'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    if (mounted) setState(() {});
  }

  /// 清空回收站：确认后逐个真删，失败的留在回收站如实报。
  Future<bool> _clearRecycleBin(BuildContext dialogContext) async {
    final recycled = SiteRecycleBin.instance.entries.value;
    final confirmed = await showDialog<bool>(
      context: dialogContext,
      builder: (confirmContext) => XpAlertDialog(
        key: const ValueKey('site-recycle-clear-confirm'),
        title: const Text(
          '清空回收站',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Text(
          '将真删回收站里 ${recycled.length} 个站（导入站删登记与文件、'
          '内置站删模块、海阔站删规则），不可恢复。确定清空吗？',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(confirmContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('site-recycle-clear-ok'),
            onPressed: () => Navigator.pop(confirmContext, true),
            child: Text(
              '真删清空',
              style: TextStyle(color: XpPalette.destructiveInk),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;
    final doneIds = <String>[];
    var failed = 0;
    for (final recycledEntry in recycled) {
      final entry = (
        id: recycledEntry.id,
        name: recycledEntry.name,
        zone: SiteGridZone.values.firstWhere(
          (zone) => zone.name == recycledEntry.zone,
          orElse: () => SiteGridZone.import,
        ),
        group: SiteGridGroup.values.firstWhere(
          (group) => group.name == recycledEntry.group,
          orElse: () => SiteGridGroup.video,
        ),
      );
      try {
        bool done;
        if (isHikerSiteId(entry.id) && widget.onUninstallHiker != null) {
          done = await widget.onUninstallHiker!(entry);
        } else if (widget.onDeleteSite != null) {
          done = await widget.onDeleteSite!(entry);
        } else {
          done = await deleteSiteGridEntry(entry);
        }
        if (done) {
          doneIds.add(entry.id);
        } else {
          failed++;
        }
      } catch (_) {
        failed++;
      }
    }
    await SiteRecycleBin.instance.clearRecords(doneIds);
    if (mounted) {
      setState(() {
        _entries.removeWhere((entry) => doneIds.contains(entry.id));
      });
      _snackHere(
        failed == 0
            ? '回收站已清空，真删 ${doneIds.length} 个站'
            : '真删 ${doneIds.length} 个，$failed 个没删成留在回收站',
      );
    }
    return true;
  }

  /// 编辑态拖动换位（自动补位）：当前显示顺序里把拖动站挪到
  /// 目标站位置，松手落位保存全局顺序。
  void _reorderVisible(
    List<SiteGridEntry> visible,
    String draggedId,
    String targetId,
  ) {
    if (draggedId == targetId) return;
    final ids = [for (final entry in visible) entry.id];
    final from = ids.indexOf(draggedId);
    final to = ids.indexOf(targetId);
    if (from < 0 || to < 0) return;
    ids.removeAt(from);
    ids.insert(to, draggedId);
    setState(() => _layout.applyZoneOrder(ids));
  }

  Future<void> _persistOrder() => _saveLayout();

  /// 定位目标：显式 focusSiteId 优先，否则用「当前选中的站」。
  ///
  /// 2026-12-08 用户令：站点列表**每次打开**都要自动跳到选中站的位置，
  /// 不能每次都从第一个站开始翻。调用方没传 focusSiteId 时按 selectedId
  /// 定位，等于给所有调用点统一了行为。
  String? get _focusTarget => widget.focusSiteId ?? widget.selectedId;

  /// 首帧后把定位目标站卡滚进可视区；区体有 280ms 翻页动画，
  /// 动画后位置才稳定，再补滚一次。
  void _scrollToFocus() {
    final targetContext = _focusTileKey.currentContext;
    if (targetContext != null && targetContext.mounted) {
      Scrollable.ensureVisible(
        targetContext,
        alignment: 0.25,
        duration: const Duration(milliseconds: 300),
      );
      return;
    }
    // 懒加载后目标卡可能未建（2026-12-18 卡顿修复联动点）：
    // 按组标题高+行高估算偏移先跳滚，下一帧卡建出来再微调。
    final focusId = _focusTarget;
    if (focusId == null || !_listScrollController.hasClients) return;
    final width = (MediaQuery.sizeOf(context).width.clamp(0, 560) - 32)
        .toDouble();
    final columns = width >= 500 ? 4 : 3;
    const spacing = 8.0;
    final tileWidth = (width - spacing * (columns - 1)) / columns;
    final stride = tileWidth * 9 / 16 + 42 + 10;
    var offset = 0.0;
    var found = false;
    for (final group in _lastGroups) {
      final entries = [
        for (final e in _lastFiltered)
          if (e.group == group) e,
      ];
      final index = entries.indexWhere((e) => e.id == focusId);
      if (!_lastSearching) offset += 34;
      if (index >= 0) {
        offset += (index ~/ columns) * stride;
        found = true;
        break;
      }
      offset += ((entries.length + columns - 1) ~/ columns) * stride;
    }
    if (!found) return;
    final position = _listScrollController.position;
    _listScrollController.jumpTo(
      offset.clamp(0, position.maxScrollExtent).toDouble(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _focusTileKey.currentContext;
      if (ctx != null && ctx.mounted) {
        Scrollable.ensureVisible(ctx, alignment: 0.25);
      }
    });
  }

  /// 区号 → 区：0 内置区，1 导入区；启用插件区时 2 是插件区。
  List<SiteGridZone> get _zones => widget.enablePluginZone
      ? const [SiteGridZone.builtin, SiteGridZone.import, SiteGridZone.plugin]
      : const [SiteGridZone.builtin, SiteGridZone.import];

  /// 插件仓库：注入缝优先，否则用登记表的共用实例。
  IdjPluginStore get _pluginStore =>
      widget.pluginStore ?? SourceRegistry.instance.idjStore;

  SiteGridZone get _currentZone => _zones[_zoneIndex];

  List<SiteGridEntry> _zoneEntries(int zone) => [
    for (final entry in _visibleEntries)
      if (entry.zone == _zones[zone] &&
          _isAdultEntry(entry) == (MidnightGate.activated.value && _adultZone))
        entry,
  ];

  /// 区签计数只认当前档（成人/普通）本区站，与下方列表同口径：
  /// 2026-12-15 用户截图普通档扩展区列表 44 个、区签却显 415，
  /// 是旧口径把成人档的站也算进了区签。另一档有站时靠空态
  /// 明说去哪找（见 _listBody），不再靠区签总数暗示。
  int _zoneCount(int zone) => _zoneEntries(zone).length;

  /// 本区在另一档（成人/普通）的站数，空态指路用。
  int _zoneOtherCount(int zone) => _visibleEntries
      .where(
        (entry) =>
            entry.zone == _zones[zone] && _isAdultEntry(entry) != _adultZone,
      )
      .length;

  /// 打开落在有站的区/档：初始区（导入区）空、市场站全在扩展区
  /// 或成人档时，旧写法打开就是空列表，用户以为装了看不见。
  /// 当前区当前档有站就不动；没有就先切成人档、再切有站的区。
  void _landOnNonEmptyZone() {
    if (_zoneEntries(_zoneIndex).isNotEmpty) return;
    if (MidnightGate.activated.value && !_adultZone) {
      final adult = _adultZone;
      _adultZone = true;
      if (_zoneEntries(_zoneIndex).isNotEmpty) return;
      _adultZone = adult;
    }
    for (var i = 0; i < _zones.length; i++) {
      if (_zoneEntries(i).isNotEmpty) {
        _zoneIndex = i;
        return;
      }
    }
    if (MidnightGate.activated.value && !_adultZone) {
      _adultZone = true;
      for (var i = 0; i < _zones.length; i++) {
        if (_zoneEntries(i).isNotEmpty) {
          _zoneIndex = i;
          return;
        }
      }
      _adultZone = false;
    }
  }

  @override
  void initState() {
    super.initState();
    _entries = List.of(widget.sites);
    _zoneIndex = _zones.indexOf(widget.initialZone);
    if (_zoneIndex < 0) _zoneIndex = 0;
    _landOnNonEmptyZone();
    if (widget.enablePluginZone) {
      // 插件区条目以插件仓库为事实来源：进弹窗按已装清单对账一次，
      // 装/卸在别处发生过时这里也是最新的。
      unawaited(_reloadPluginEntries());
    }
    // 健康学习（A3）：进弹窗先把偏好与记录表加载进来，到了之后
    // 靠 revision / pickerSort 监听重画状态点与排序。
    unawaited(SiteHealthPrefs.instance.load());
    unawaited(SiteHealthStore.instance.load());
    // 一键检测结果（2026-12-08 用户令）：进弹窗把上次结果取回来，
    // 站卡「有效置顶/失效沉底」排序立刻生效（不打失效标记）；检测过程中
    // 每站落一条就 revision+1，这里跟着重画。
    unawaited(SiteDetectResults.instance.load());
    unawaited(_loadLayoutAndRecycle());
    SiteHealthStore.instance.revision.addListener(_onHealthChanged);
    SiteHealthPrefs.instance.pickerSort.addListener(_onHealthChanged);
    SiteDetectResults.instance.revision.addListener(_onHealthChanged);
    final focusId = _focusTarget;
    if (focusId != null) {
      // 选中站在别的区时先切过去，否则定位键在另一个区体里根本挂不上。
      for (final entry in _entries) {
        if (entry.id != focusId) continue;
        final zoneIndex = _zones.indexOf(entry.zone);
        if (zoneIndex >= 0) _zoneIndex = zoneIndex;
        break;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToFocus();
      });
      // 用可取消的 Timer（不是裸 Future.delayed）：弹窗关掉时残留的
      // 定时器会让页面测试报 "A Timer is still pending"。
      _focusTimers.add(
        Timer(const Duration(milliseconds: 350), () {
          if (mounted) _scrollToFocus();
        }),
      );
      // 缩图/检测结果回来会重排一次，位置会变，再补一次。
      _focusTimers.add(
        Timer(const Duration(milliseconds: 900), () {
          if (mounted) _scrollToFocus();
        }),
      );
    }
  }

  @override
  void dispose() {
    SiteHealthStore.instance.revision.removeListener(_onHealthChanged);
    SiteHealthPrefs.instance.pickerSort.removeListener(_onHealthChanged);
    SiteDetectResults.instance.revision.removeListener(_onHealthChanged);
    for (final timer in _focusTimers) {
      timer.cancel();
    }
    _focusTimers.clear();
    _searchController.dispose();
    _listScrollController.dispose();
    super.dispose();
  }

  void _onHealthChanged() {
    if (mounted) setState(() {});
  }

  /// 源检测（2026-12-19 用户令「站点列表那个源检测也要这种界面」）：
  /// 点左上角检测钮直接打开与站源管理同款的源检测界面，只检本站点
  /// 列表这批站并自动开跑；结果同步回站点卡排序，失败提示删除卸载。
  /// 最小化（2026-12-12 用户令）：收起成右下角悬浮条，点条恢复
  /// 站点库（同参数重开）。
  void _minimizeSelf() {
    final sites = List<SiteGridEntry>.of(_entries);
    minimizeCurrentDialog(
      context,
      id: 'site-grid',
      title: '站点库',
      labelListenable: Listenable.merge([
        SiteDetectResults.instance.running,
        SiteDetectResults.instance.progress,
      ]),
      labelBuilder: () {
        final results = SiteDetectResults.instance;
        if (!results.running.value) return '站点库';
        final progress = results.progress.value;
        return '站点库检测中 ${progress.done}/${progress.total}';
      },
      restoreBuilder: (_) => SiteGridDialog(
        sites: sites,
        selectedId: widget.selectedId,
        initialZone: _currentZone,
        onDeleteSite: widget.onDeleteSite,
        onImport: widget.onImport,
        focusSiteId: widget.focusSiteId,
        emptyImportHint: widget.emptyImportHint,
        builtinEmptyHint: widget.builtinEmptyHint,
        maxHeight: widget.maxHeight,
        thumbCache: widget.thumbCache,
        thumbFetcher: widget.thumbFetcher,
        thumbImageBuilder: widget.thumbImageBuilder,
        enablePluginZone: widget.enablePluginZone,
        idjTypes: widget.idjTypes,
        pluginStore: widget.pluginStore,
        enableHikerInPluginZone: widget.enableHikerInPluginZone,
        onUninstallHiker: widget.onUninstallHiker,
        onShareHiker: widget.onShareHiker,
        onExportHiker: widget.onExportHiker,
        onExportHikerBatch: widget.onExportHikerBatch,
        onCrawlSite: widget.onCrawlSite,
      ),
    );
  }

  Future<void> _runDetectAll() async {
    // 后台已有轮次在跑（2026-12-19 用户令返回后台检测）：点钮回
    // 源检测页接进度结果，不重开一轮。
    final attachOnly = SiteDetectResults.instance.running.value;
    final targets = detectTargetsFor(
      _entries.map((entry) => entry.id),
      names: {for (final entry in _entries) entry.id: entry.name},
    );
    if (targets.isEmpty) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('这里没有可检测的站')));
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            SourceDetectPage(initialTargets: targets, autoStart: !attachOnly),
      ),
    );
    if (mounted) setState(() {});
  }

  /// 左上角「源检测」钮（2026-12-19 用户令统一界面）：
  /// 用户反馈原来那个钮看着像刷新、跑起来只剩个「3/12」猜不出在干嘛。
  /// 现在缩小成 30×30 的小图标（18px，诊断图标），跑起来写成
  /// 「检测中 3/12」，一眼能认这是检测进度，不是加载转圈。
  Widget _detectAllButton() {
    final results = SiteDetectResults.instance;
    return ValueListenableBuilder<bool>(
      valueListenable: results.running,
      builder: (context, running, _) {
        if (!running) {
          return SizedBox(
            width: 30,
            height: 30,
            child: IconButton(
              key: const ValueKey('site-grid-detect-all'),
              tooltip: '源检测：打开源检测界面检测本站点列表',
              iconSize: 18,
              padding: EdgeInsets.zero,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints.tightFor(width: 30, height: 30),
              icon: Icon(Icons.troubleshoot, color: moyiCyan),
              onPressed: _runDetectAll,
            ),
          );
        }
        return ValueListenableBuilder<({int done, int total, String name})>(
          valueListenable: results.progress,
          builder: (context, progress, _) => InkWell(
            key: const ValueKey('site-grid-detect-attach'),
            onTap: _runDetectAll,
            child: SizedBox(
              height: 30,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: moyiCyan,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '检测中 ${progress.done}/${progress.total}',
                    key: const ValueKey('site-grid-detect-progress'),
                    style: TextStyle(fontSize: 12, color: moyiCyan),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// 切区：点区签或左右滑触发；记下翻页方向给滑动动画用。
  void _setZone(int index) {
    if (index == _zoneIndex || index < 0 || index >= _zones.length) return;
    _flipDirection = index > _zoneIndex ? 1 : -1;
    setState(() => _zoneIndex = index);
  }

  /// 按插件仓库的已装清单重算插件区条目（保留调用方给的分组，
  /// 如短剧选择器里插件站的短剧组）。
  Future<void> _reloadPluginEntries() async {
    try {
      await SourceRegistry.instance.load();
      // 全新安装冷启：随包站点库还没同步进登记表时快照只有核心
      // 站，内置/市场站全缺。弹窗已秒开，这里后台等站点库装载+
      // 同步完再重算整表并入（不挡打开、装完自动显）。
      try {
        await SiteLibraryService.instance.ensureLoadedForRead();
        await SourceRegistry.instance.syncSqlSites();
      } catch (_) {}
      await SourceRegistry.instance.syncIdjPluginSites();
      final installed = await _pluginStore.listInstalled();
      if (!mounted) return;
      final oldGroups = <String, SiteGridGroup>{
        for (final entry in _entries) entry.id: entry.group,
      };
      final fresh = [
        for (final entry in pluginZoneEntriesFromInstalled(
          installed,
          types: widget.idjTypes,
        ))
          (
            id: entry.id,
            name: entry.name,
            zone: entry.zone,
            group: oldGroups[entry.id] ?? entry.group,
          ),
      ];
      if (widget.enableHikerInPluginZone) {
        // 海阔站与插件站共用一个区：对账时按海阔仓库的现行清单
        // 一并合并（装/卸在别处发生过时这里也是最新的）。
        try {
          final hiker = await hikerPluginZoneEntries();
          fresh.addAll([
            for (final entry in hiker)
              (
                id: entry.id,
                name: entry.name,
                zone: entry.zone,
                group: oldGroups[entry.id] ?? entry.group,
              ),
          ]);
        } catch (_) {
          // 海阔对账失败不打断选站：保留调用方给的海阔条目。
          fresh.addAll([
            for (final entry in _entries)
              if (isHikerSiteId(entry.id)) entry,
          ]);
        }
      }
      // RSS 订阅站并入扩展区（2026-12-30 用户令）：内置预置 +
      // 用户自加订阅都是扩展区站点，点开同普通站浏览播放。
      try {
        final rssSubs = await RssSubscriptionStore.instance.list();
        fresh.addAll([
          for (final sub in rssSubs)
            (
              id: sub.siteId,
              name: sub.name,
              zone: SiteGridZone.plugin,
              group: SiteGridGroup.midnight,
            ),
        ]);
      } catch (_) {}
      // 插件区不止 idj/海阔两路：市场 py/jar 与插件站点库行也
      // 在插件区（siteZone=plugin），对账只重算现算两路、其余
      // 原样保留——整批换掉会把市场装的站全抹掉（已安装找不到）。
      // 冷启快照可能缺市场站：登记表装载完重算整表作合并基底。
      final refreshed = widget.entriesRefresher?.call();
      final baseEntries = refreshed ?? _entries;
      final merged = mergePluginZoneEntries(
        current: baseEntries,
        fresh: fresh,
        // 海阔路没启用的调用点，调用方带进来的海阔行也原样保留。
        isHikerId: (id) =>
            isRssSiteId(id) ||
            (widget.enableHikerInPluginZone && isHikerSiteId(id)),
      );
      setState(() {
        _entries = merged;
        _landOnNonEmptyZone();
      });
    } catch (_) {
      // 对账失败不打断选站：插件区保持调用方给的条目。
    }
  }

  /// 长按删/藏：先弹确认框（导入站删、内置/扩展区站卸载），
  /// 确认后进回收站，清空回收站才真删（见 _clearRecycleBin）。
  Future<void> _confirmDelete(SiteGridEntry entry) async {
    if (widget.onDeleteSite == null) return;
    final isImport = entry.zone == SiteGridZone.import;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (confirmContext) => XpAlertDialog(
        key: const ValueKey('site-grid-delete-confirm'),
        title: Text(
          isImport
              ? '删除导入站'
              : entry.zone == SiteGridZone.plugin
              ? '卸载插件站点'
              : '卸载内置站点',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Text(
          '「${entry.name}」会移入回收站，从站点列表消失；'
          '在回收站可恢复回原位置，清空回收站才真删。',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            key: const ValueKey('site-grid-delete-confirm-cancel'),
            onPressed: () => Navigator.pop(confirmContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('site-grid-delete-confirm-ok'),
            onPressed: () => Navigator.pop(confirmContext, true),
            child: Text(
              isImport ? '删除' : '卸载',
              style: TextStyle(
                color: isImport ? XpPalette.destructiveInk : XpPalette.ink,
              ),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // 长按卸载进回收站（软删可恢复），清空回收站才真删；
    // handler 保留给清空时真删用。
    await _recycleEntries([entry], '长按卸载');
  }

  /// 三区同口径：有删/藏执行入口就能长按卸载。扩展区旧口径
  /// 只提示去插件管理，短剧站多落扩展区等于短剧区卸不了
  /// （2026-12-16 用户报），现放开与内置/导入区一致。
  bool _canDelete(SiteGridEntry entry) => widget.onDeleteSite != null;

  /// 长按卸载（2026-12-15 用户令恢复以前那个：按住哪个站点就卸载
  /// 哪个）。普通态长按直接弹该站的卸载确认，不再先长按进编辑态
  /// 再点角标；编辑态仍从顶栏「编辑」进，拖动排序与点卡菜单
  /// （爬取/分享/导出/改区）都在编辑态。批量态长按不挂（点卡勾选）。
  /// 扩展区站同口径直接卸载。
  VoidCallback? _longPressHandler(SiteGridEntry entry) {
    if (_batchMode || _editMode) return null;
    if (_canHikerMenu(entry)) {
      if (widget.onUninstallHiker == null) return null;
      return () => unawaited(_confirmUninstallHiker(entry));
    }
    if (_canDelete(entry)) {
      return () => unawaited(_confirmDelete(entry));
    }
    return null;
  }

  /// 海阔条目判定：只在调用方开了并区并给了回调时。海阔条目同在
  /// 插件区，长按直接卸该海阔站，分享/导出在编辑态点卡菜单里。
  bool _canHikerMenu(SiteGridEntry entry) =>
      widget.enableHikerInPluginZone &&
      isHikerSiteId(entry.id) &&
      (widget.onUninstallHiker != null || widget.onShareHiker != null);

  /// 单个站菜单（编辑态点卡出）：爬取数据 / 分享 / 导出规则 /
  /// 改区 / 卸载 / 删除。普通态长按不走菜单，直接卸载该站。
  Future<void> _showSiteMenu(SiteGridEntry entry) async {
    final canCrawl =
        widget.onCrawlSite != null && entry.zone != SiteGridZone.builtin;
    final hikerMenu = _canHikerMenu(entry);
    final action = await showDialog<String>(
      context: context,
      builder: (menuContext) => XpAlertDialog(
        key: const ValueKey('site-grid-hiker-menu'),
        title: Text(
          entry.name,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canCrawl)
              ListTile(
                key: const ValueKey('site-grid-site-crawl'),
                leading: Icon(
                  Icons.download_for_offline_outlined,
                  color: XpPalette.iconAccent,
                ),
                title: const Text('爬取数据', style: TextStyle(fontSize: 15)),
                subtitle: const Text(
                  '把这个站的内容爬进本地库，断了能续跑',
                  style: TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(menuContext, 'crawl'),
              ),
            // 分享只挂导入区/扩展区（导入的站、市场安装的 py、海阔
            // 规则）；内置站本体随包，不走短码分享。
            if (widget.onShareHiker != null &&
                entry.zone != SiteGridZone.builtin)
              ListTile(
                key: const ValueKey('site-grid-hiker-share'),
                leading: Icon(
                  Icons.share_outlined,
                  color: XpPalette.iconAccent,
                ),
                // py 站点分享与海阔小程序分享区分开（2026-12-15
                // 用户令）：入口文案按条目形态分开说，海阔叫小程序、
                // 站点叫站点（分享文本段头也分别是「小程序：/站点：」）。
                title: Text(
                  isHikerSiteId(entry.id) ? '分享海阔小程序' : '分享站点',
                  style: const TextStyle(fontSize: 15),
                ),
                subtitle: Text(
                  isHikerSiteId(entry.id)
                      ? '上传换云6短码复制到剪切板，朋友复制短码就能导入这个小程序'
                      : '上传换云6短码复制到剪切板，朋友复制短码就能导入这个站（只有鸿蒙视界能导）',
                  style: const TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(menuContext, 'share'),
              ),
            if (widget.onExportHiker != null)
              ListTile(
                key: const ValueKey('site-grid-hiker-export'),
                leading: Icon(
                  Icons.file_download_outlined,
                  color: XpPalette.iconAccent,
                ),
                title: const Text('导出规则文件', style: TextStyle(fontSize: 15)),
                subtitle: const Text(
                  '存成 .json 并调起系统分享，换机、备份、发给别人都能用',
                  style: TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(menuContext, 'export'),
              ),
            ListTile(
              key: const ValueKey('site-grid-site-move-zone'),
              leading: Icon(Icons.swap_horiz, color: XpPalette.iconAccent),
              title: Text(
                _isAdultEntry(entry) ? '移到普通影视区' : '移到成人区',
                style: const TextStyle(fontSize: 15),
              ),
              subtitle: const Text(
                '手动改区记住，一键整理不覆盖',
                style: TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(menuContext, 'move-zone'),
            ),
            if (!hikerMenu && _canDelete(entry))
              ListTile(
                key: const ValueKey('site-grid-site-delete'),
                leading: Icon(
                  entry.zone == SiteGridZone.import
                      ? Icons.delete_outline
                      : Icons.visibility_off_outlined,
                  color: XpPalette.destructiveInk,
                ),
                title: Text('卸载到回收站', style: const TextStyle(fontSize: 15)),
                subtitle: Text(
                  '移入回收站，可恢复；清空回收站才真删',
                  style: const TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(menuContext, 'delete'),
              ),
            if (hikerMenu && widget.onUninstallHiker != null)
              ListTile(
                key: const ValueKey('site-grid-hiker-uninstall'),
                leading: Icon(
                  Icons.delete_outline,
                  color: XpPalette.destructiveInk,
                ),
                title: const Text('卸载', style: TextStyle(fontSize: 15)),
                subtitle: const Text(
                  '移入回收站，可恢复；清空才真删',
                  style: TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(menuContext, 'uninstall'),
              ),
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('site-grid-hiker-menu-cancel'),
            onPressed: () => Navigator.pop(menuContext),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'crawl') {
      final handler = widget.onCrawlSite;
      if (handler == null) return;
      // 先关掉选择站点弹窗，爬取窗口在干净的上层开。
      Navigator.of(context).pop();
      await handler(entry);
    } else if (action == 'move-zone') {
      await _moveEntryToAdultZone(entry, !_isAdultEntry(entry));
    } else if (action == 'delete') {
      await _confirmDelete(entry);
    } else if (action == 'share') {
      await _shareHiker(entry);
    } else if (action == 'export') {
      await _exportHiker(entry);
    } else if (action == 'uninstall') {
      await _confirmUninstallHiker(entry);
    }
  }

  Future<void> _shareHiker(SiteGridEntry entry) async {
    final handler = widget.onShareHiker;
    if (handler == null) return;
    final code = await handler(entry);
    if (!mounted) return;
    if (code == null || code.isEmpty) {
      _snackHere('分享失败，这个站没有可分享的本体文件');
      return;
    }
    // 先复制口令（保底路，任务口径）；系统分享面板走现行
    // SharePlusLite 现成路一并调起，调不起来就只留复制结果。
    await Clipboard.setData(ClipboardData(text: code));
    // 护栏二：这是 App 自己复制的口令，落摘要防全局剪贴板
    // 监听回前台时把自己的口令又弹回来问导入。
    await markHaikuoSelfCopiedText(code);
    final outcome = await SharePlusLite.share(
      title: isHikerSiteId(entry.id) ? '海阔小程序分享' : '站点分享',
      text: code,
    );
    if (!mounted) return;
    // 12.63：云端短码传不上去时会回落成几百字的 ￥ 长口令（还能导，只是长）。
    // 这时候要如实告诉用户是网络没传上去，别让他以为短码功能又没了。
    final shortForm = code.startsWith('云6oooole/');
    if (!shortForm) {
      _snackHere('云端短码这次没传上去（网络），已复制长口令，粘贴照样能导入');
      return;
    }
    _snackHere(
      outcome == ShareLaunchOutcome.launched
          ? '短码已复制，也已打开系统分享'
          : '短码已复制，粘贴给朋友就能导入',
    );
  }

  /// 导出单条规则文件（2026-12-07 用户令：要官方那种导出）。
  /// 调用方负责写文件 + 调系统分享，这里只负责把结果如实说出来。
  Future<void> _exportHiker(SiteGridEntry entry) async {
    final handler = widget.onExportHiker;
    if (handler == null) return;
    final message = await handler(entry);
    if (!mounted) return;
    _snackHere(message ?? '导出失败，这条规则读不出来了');
  }

  /// 批量导出：只导海阔站（导入站的规则文件在站源管理里各自有导出），
  /// 一个都没选海阔站时直接说清楚，不做空转。
  Future<void> _runBatchExport() async {
    if (_batchBusy) return;
    final handler = widget.onExportHikerBatch;
    if (handler == null) return;
    final targets = [
      for (final entry in _entries)
        if (_batchSelected.contains(entry.id) && _canHikerMenu(entry)) entry,
    ];
    if (targets.isEmpty) {
      _snackHere('选中的里没有海阔小程序规则，勾几个再导');
      return;
    }
    setState(() => _batchBusy = true);
    final message = await handler(targets);
    if (!mounted) return;
    setState(() => _batchBusy = false);
    _snackHere(message ?? '导出失败，再试一次');
  }

  /// 卸载确认（口径对齐 [_confirmDelete] 的导入站删除）：确认后
  /// 调调用方执行入口真删，成了把该行从列表摘掉。若该站正被选
  /// 为当前站，弹窗关闭后由调用方的现行回落逻辑处理（与删导入
  /// 站同路：picked 为空时回落校正）。
  Future<void> _confirmUninstallHiker(SiteGridEntry entry) async {
    if (widget.onUninstallHiker == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (confirmContext) => XpAlertDialog(
        key: const ValueKey('site-grid-hiker-uninstall-confirm'),
        title: const Text(
          '卸载海阔站',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Text(
          '「${entry.name}」会移入回收站，从站点列表消失；可恢复，清空回收站才真删规则。',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            key: const ValueKey('site-grid-hiker-uninstall-cancel'),
            onPressed: () => Navigator.pop(confirmContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('site-grid-hiker-uninstall-ok'),
            onPressed: () => Navigator.pop(confirmContext, true),
            child: Text(
              '卸载',
              style: TextStyle(color: XpPalette.destructiveInk),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _recycleEntries([entry], '长按卸载');
  }

  /// 批量模式下能勾的条目：三区同口径（与长按一致），海阔站
  /// 走海阔真卸载，其余进回收站、清空才真删。
  bool _batchSelectable(SiteGridEntry entry) {
    if (_canHikerMenu(entry)) return true;
    return widget.onDeleteSite != null;
  }

  /// 当前区、当前搜索条件下可选的全部条目（全选用）。
  List<SiteGridEntry> _batchVisibleEntries() {
    final zoneEntries = _zoneEntries(_zoneIndex);
    final filtered = _query.isEmpty
        ? zoneEntries
        : [
            for (final entry in zoneEntries)
              if (entry.name.toLowerCase().contains(_query)) entry,
          ];
    return [
      for (final entry in filtered)
        if (_batchSelectable(entry)) entry,
    ];
  }

  bool get _batchAllVisibleSelected {
    final visible = _batchVisibleEntries();
    return visible.isNotEmpty &&
        visible.every((entry) => _batchSelected.contains(entry.id));
  }

  void _enterBatchMode() {
    setState(() {
      _batchMode = true;
      _batchSelected.clear();
    });
  }

  void _exitBatchMode() {
    setState(() {
      _batchMode = false;
      _batchSelected.clear();
      _batchBusy = false;
    });
  }

  void _toggleBatchEntry(SiteGridEntry entry) {
    setState(() {
      if (!_batchSelected.remove(entry.id)) {
        _batchSelected.add(entry.id);
      }
    });
  }

  void _toggleSelectAllVisible() {
    final visible = _batchVisibleEntries();
    setState(() {
      if (_batchAllVisibleSelected) {
        for (final entry in visible) {
          _batchSelected.remove(entry.id);
        }
      } else {
        _batchSelected.addAll(visible.map((entry) => entry.id));
      }
    });
  }

  /// 一键删除／卸载：海阔站走规则库真删，导入站走登记表批量删（含
  /// 站点库行墓碑，重启不复活），内置站只隐藏。执行完退出批量模式并
  /// 把行从当前列表摘掉。
  Future<void> _runBatchDelete() async {
    if (_batchSelected.isEmpty || _batchBusy) return;
    final targets = [
      for (final entry in _entries)
        if (_batchSelected.contains(entry.id)) entry,
    ];
    if (targets.isEmpty) {
      _exitBatchMode();
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (confirmContext) => XpAlertDialog(
        key: const ValueKey('site-grid-batch-confirm'),
        title: const Text(
          '批量卸载到回收站',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Text(
          '将 ${targets.length} 个站移入回收站，从站点列表消失；'
          '在回收站可逐个/全部恢复，清空回收站才真删。',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            key: const ValueKey('site-grid-batch-confirm-cancel'),
            onPressed: () => Navigator.pop(confirmContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('site-grid-batch-confirm-ok'),
            onPressed: () => Navigator.pop(confirmContext, true),
            child: Text(
              '移入回收站',
              style: TextStyle(color: XpPalette.destructiveInk),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _batchBusy = true);
    await _recycleEntries(targets, '批量卸载');
    if (!mounted) return;
    setState(() {
      _batchSelected.clear();
      _batchMode = false;
      _batchBusy = false;
    });
  }

  void _snackHere(String text) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text), duration: Duration(seconds: 2)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final selectedColor = moyiCyan;
    final searching = _query.isNotEmpty;
    // 搜索跨成人/普通两区与来源区（2026-12-12 用户令）。
    final zoneEntries = _zoneEntries(_zoneIndex);
    final filtered = searching
        ? _visibleEntries
              .where((entry) => entry.name.toLowerCase().contains(_query))
              .toList()
        : zoneEntries;
    // 区内分组：短剧 → 视频 → 午夜固定顺序；搜索时不显示组标题。
    final visibleGroups = <SiteGridGroup>[];
    for (final group in SiteGridGroup.values) {
      if (filtered.any((entry) => entry.group == group)) {
        visibleGroups.add(group);
      }
    }
    _lastFiltered = filtered;
    _lastGroups = visibleGroups;
    _lastSearching = searching;
    return XpDialogShell(
      key: const ValueKey('site-grid-dialog'),
      title: '站点库',
      maxWidth: 560,
      maxHeight: widget.maxHeight,
      contentColor: moyiSheetFillNow,
      onMinimize: _minimizeSelf,
      // 检测跑着时点 ✕ 也收成浮条（后台继续、进度可见），
      // 没跑检测才真关。
      onClose: () {
        if (SiteDetectResults.instance.running.value) {
          _minimizeSelf();
        } else {
          Navigator.of(context).maybePop();
        }
      },
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  // 左上角一键检测（2026-12-08 用户令）：批量模式下
                  // 不显示，避免和勾选语义打架。
                  if (!_batchMode) _detectAllButton(),
                  const SizedBox(width: 4),
                  Text(
                    // 2026-12-08 用户令：这里的标题原来写「切换站点」，
                    // 会被读成「已进入切换模式」，改成直白的「选择站点」；
                    // 批量模式下仍是「批量管理」。
                    _batchMode ? '批量管理' : '选择站点',
                    key: const ValueKey('site-grid-title'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  if (!_batchMode) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        '共 ${_visibleEntries.length} 站',
                        key: const ValueKey('site-grid-count'),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                      ),
                    ),
                  ],
                  const Spacer(),
                  if (_batchMode)
                    TextButton(
                      key: const ValueKey('site-grid-batch-select-all'),
                      onPressed: _batchBusy ? null : _toggleSelectAllVisible,
                      style: TextButton.styleFrom(foregroundColor: moyiCyan),
                      child: Text(_batchAllVisibleSelected ? '取消全选' : '全选'),
                    ),
                  if (!_batchMode)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 34,
                      ),
                      key: const ValueKey('site-grid-organize'),
                      tooltip: '一键整理分类',
                      icon: Icon(Icons.auto_fix_high, color: moyiCyan),
                      onPressed: _organize,
                    ),
                  if (!_batchMode)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 34,
                      ),
                      key: const ValueKey('site-grid-recycle-bin'),
                      tooltip: '回收站（${SiteRecycleBin.instance.count}）',
                      icon: Badge(
                        isLabelVisible: SiteRecycleBin.instance.count > 0,
                        label: Text('${SiteRecycleBin.instance.count}'),
                        child: Icon(Icons.delete_outline, color: moyiCyan),
                      ),
                      onPressed: _showRecycleBin,
                    ),
                  if (!_batchMode)
                    TextButton(
                      key: const ValueKey('site-grid-edit-toggle'),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(40, 34),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => setState(() => _editMode = !_editMode),
                      child: Text(
                        _editMode ? '完成' : '编辑',
                        style: TextStyle(color: moyiCyan),
                      ),
                    ),
                  if (!_batchMode && widget.onDeleteSite != null)
                    IconButton(
                      key: const ValueKey('site-grid-batch'),
                      tooltip: '批量管理',
                      icon: Icon(Icons.checklist, color: moyiCyan),
                      onPressed: _enterBatchMode,
                    ),
                  // 右上角导入入口（2026-11-29 用户令，照魔蚁
                  // 站点列表同位钮）：先关弹窗再走调用方的导入
                  // 回调（导入分流框：本地多选 / 远程配置），
                  // 导完由调用方重开弹窗、落到新站所在区并定位。
                  // 不跳任何管理页。
                  if (!_batchMode && widget.onImport != null)
                    IconButton(
                      key: const ValueKey('site-grid-import'),
                      tooltip: '导入站点',
                      icon: Icon(Icons.library_add_outlined, color: moyiCyan),
                      onPressed: () {
                        final handler = widget.onImport!;
                        Navigator.of(context).pop();
                        unawaited(handler());
                      },
                    ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('site-grid-search'),
                controller: _searchController,
                onChanged: (value) =>
                    setState(() => _query = value.trim().toLowerCase()),
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: '搜索站点名称',
                  hintStyle: TextStyle(color: moyiMutedOnDark),
                  prefixIcon: Icon(Icons.search, color: moyiMutedOnDark),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: Icon(Icons.clear, color: moyiMutedOnDark),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                  filled: true,
                  fillColor: moyiDarkCardFill,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
              ),
              if (_batchMode) ...[
                const SizedBox(height: 8),
                Text(
                  '点站点勾选，底部可一键删除／卸载；内置站卸载后可在「站源管理」装回',
                  style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                ),
              ] else if (widget.onDeleteSite != null) ...[
                const SizedBox(height: 8),
                Text(
                  _editMode
                      ? '上下滑动选站，点左上角角标卸载到回收站；长按住拖动排序自动补位，拖到成人/普通页签改区，点「完成」退出'
                      : '长按哪个站点就卸载哪个，点「编辑」可拖动排序，右上角可批量管理',
                  style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                ),
              ],
              const SizedBox(height: 8),
              if (MidnightGate.activated.value) _adultZoneTabs(),
              const SizedBox(height: 8),
              _zoneTabs(),
              if (_currentZone == SiteGridZone.plugin) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('site-grid-rss-subscribe'),
                    onPressed: () => showRssManageSheet(
                      context,
                      onChanged: () => unawaited(_reloadPluginEntries()),
                    ),
                    icon: Icon(Icons.rss_feed, color: moyiCyan),
                    label: Text(
                      'RSS 订阅（添加订阅 / 导入文件 / 管理）',
                      style: TextStyle(color: moyiCyan),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Flexible(
                child: GestureDetector(
                  // 左右滑切区：左滑进下一区（内置→导入），右滑回上一区；
                  // 到头再滑不翻。
                  onHorizontalDragEnd: (details) {
                    final velocity = details.primaryVelocity ?? 0;
                    if (velocity < -80) {
                      _setZone(_zoneIndex + 1);
                    } else if (velocity > 80) {
                      _setZone(_zoneIndex - 1);
                    }
                  },
                  child: AnimatedSwitcher(
                    duration: Duration(milliseconds: 280),
                    // 翻页滑动：新区从行进方向那侧滑进来、旧区向反方向
                    // 滑出去（AnimatedSwitcher 对出场子项反向跑同一
                    // builder）。前翻（_flipDirection=1）新区从右侧滑入，
                    // 后翻从左侧滑入；时长 280ms 不变。不要 3D 旋转。
                    transitionBuilder: (child, animation) => SlideTransition(
                      position: Tween<Offset>(
                        begin: Offset(_flipDirection.toDouble(), 0),
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                    child: KeyedSubtree(
                      key: ValueKey('site-grid-zone-$_zoneIndex'),
                      child: _editMode && !searching && !_batchMode
                          ? _editGrid(filtered, selectedColor)
                          : _currentZone == SiteGridZone.plugin
                          ? _pluginZoneBody(
                              filtered,
                              visibleGroups,
                              searching,
                              selectedColor,
                            )
                          : _listBody(
                              filtered,
                              visibleGroups,
                              searching,
                              selectedColor,
                            ),
                    ),
                  ),
                ),
              ),
              if (_batchMode) _batchActionBar(),
            ],
          ),
        ),
      ),
    );
  }

  /// 批量模式底部操作条：已选计数 + 取消 + 一键删除／卸载。
  Widget _batchActionBar() {
    final count = _batchSelected.length;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        children: [
          Text(
            '已选 $count 个',
            key: const ValueKey('site-grid-batch-count'),
            style: TextStyle(fontSize: 13, color: moyiBodyOnDark),
          ),
          const Spacer(),
          TextButton(
            key: const ValueKey('site-grid-batch-cancel'),
            onPressed: _batchBusy ? null : _exitBatchMode,
            child: Text('取消', style: TextStyle(color: moyiMutedOnDark)),
          ),
          if (widget.onExportHikerBatch != null) ...[
            const SizedBox(width: 6),
            OutlinedButton.icon(
              key: const ValueKey('site-grid-batch-export'),
              onPressed: count == 0 || _batchBusy ? null : _runBatchExport,
              style: OutlinedButton.styleFrom(
                foregroundColor: moyiCyan,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
              ),
              icon: const Icon(Icons.file_download_outlined, size: 18),
              label: const Text('导出'),
            ),
          ],
          const SizedBox(width: 6),
          FilledButton.icon(
            key: const ValueKey('site-grid-batch-delete'),
            onPressed: count == 0 || _batchBusy ? null : _runBatchDelete,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFB3261E),
              foregroundColor: Colors.white,
              disabledBackgroundColor: const Color(0xFF3A2A2A),
              disabledForegroundColor: Colors.white54,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            ),
            icon: _batchBusy
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.delete_forever, size: 18),
            label: Text(_batchBusy ? '处理中…' : '删除／卸载'),
          ),
        ],
      ),
    );
  }

  /// 成人区 / 普通影视区页签（带计数，拖站到页签可跨区改归属）。
  Widget _adultZoneTabs() {
    Widget tab(bool adult, String label, String key) {
      final selected = _adultZone == adult;
      final count = _adultCount(adult);
      return Expanded(
        child: DragTarget<SiteGridEntry>(
          onWillAcceptWithDetails: (details) =>
              _isAdultEntry(details.data) != adult,
          onAcceptWithDetails: (details) =>
              _moveEntryToAdultZone(details.data, adult),
          builder: (context, candidate, rejected) => InkWell(
            key: ValueKey(key),
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _adultZone = adult),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 8),
              decoration: BoxDecoration(
                color: candidate.isNotEmpty
                    ? moyiCyan.withValues(alpha: 0.45)
                    : selected
                    ? moyiCyan
                    : moyiDarkCardFill,
                borderRadius: BorderRadius.circular(10),
              ),
              alignment: Alignment.center,
              child: Text(
                '$label（$count）',
                style: TextStyle(
                  fontSize: 13,
                  color: selected ? Colors.white : moyiBodyOnDark,
                  fontWeight: selected ? FontWeight.w600 : null,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        tab(false, '普通影视区', 'site-grid-adult-normal'),
        const SizedBox(width: 8),
        tab(true, '成人区', 'site-grid-adult-adult'),
      ],
    );
  }

  /// 站卡拖动包装：编辑态（顶栏「编辑」进）内长按拖动排序，
  /// 拖过其他站自动换位补位，松手落位保存。普通态不拖，长按
  /// 直接卸载该站。
  Widget _draggableTile(
    SiteGridEntry entry,
    Color selectedColor,
    List<SiteGridEntry> siblings,
  ) {
    final tile = _tile(entry, selectedColor);
    if (_batchMode || _query.isNotEmpty) return tile;
    final target = DragTarget<SiteGridEntry>(
      onWillAcceptWithDetails: (details) => details.data.id != entry.id,
      onAcceptWithDetails: (_) {},
      onMove: (details) => _reorderVisible(siblings, details.data.id, entry.id),
      builder: (context, candidate, rejected) => tile,
    );
    final feedback = Material(
      color: Colors.transparent,
      child: Transform.scale(
        scale: 1.08,
        child: SizedBox(width: 120, child: _tile(entry, selectedColor)),
      ),
    );
    final childWhenDragging = Opacity(opacity: 0.25, child: tile);
    void started() => setState(() {
      _editMode = true;
    });
    void ended() {
      unawaited(_persistOrder());
    }

    if (!_editMode) {
      // 普通态不挂拖动：长按走站卡 onLongPress 直接卸载该站。
      return tile;
    }
    if (_editMode) {
      // 长按才拖动排序：即时 Draggable 会把上下滑动全吃掉，
      // 编辑态列表滚不动、选不到下面的站卸载（2026-12-13 用户报）。
      // 普通上下滑滚列表，长按住卡再拖才排序补位。
      return LongPressDraggable<SiteGridEntry>(
        data: entry,
        delay: const Duration(milliseconds: 250),
        feedback: feedback,
        childWhenDragging: childWhenDragging,
        onDragStarted: started,
        onDragEnd: (_) => ended(),
        child: target,
      );
    }
    return target;
  }

  /// 编辑态扁平网格：AnimatedPositioned 让位补位动画。
  Widget _editGrid(List<SiteGridEntry> filtered, Color selectedColor) {
    final entries = _layout.sorted(filtered, (entry) => entry.id);
    if (entries.isEmpty) {
      return Center(
        child: Text(
          '这一区没有站点',
          style: TextStyle(fontSize: 14, color: moyiMutedOnDark),
        ),
      );
    }
    return SingleChildScrollView(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final columns = width >= 500 ? 4 : 3;
          const spacing = 8.0;
          const runSpacing = 10.0;
          final tileWidth = (width - spacing * (columns - 1)) / columns;
          final extent = tileWidth * 9 / 16 + 42;
          final rows = (entries.length + columns - 1) ~/ columns;
          return SizedBox(
            height: rows * extent + (rows - 1) * runSpacing + 12,
            child: Stack(
              children: [
                for (var i = 0; i < entries.length; i++)
                  AnimatedPositioned(
                    key: ValueKey('site-grid-edit-pos-${entries[i].id}'),
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOut,
                    left: (i % columns) * (tileWidth + spacing),
                    top: (i ~/ columns) * (extent + runSpacing) + 6,
                    width: tileWidth,
                    height: extent,
                    child: _draggableTile(entries[i], selectedColor, entries),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 区签栏：内置区 / 导入区（启用插件区时加插件区，带站数），
  /// 在翻页区外面——翻页时区签与搜索框都不动，只有下面的列表翻。
  Widget _zoneTabs() {
    // key 按区名不按位置：内置区删除后位置变了 key 不能串。
    String keyOf(SiteGridZone zone) => 'site-grid-zone-${zone.name}';
    Widget tab(int index) {
      final zone = _zones[index];
      final selected = _zoneIndex == index;
      final count = _zoneCount(index);
      return Expanded(
        child: InkWell(
          key: ValueKey(keyOf(zone)),
          borderRadius: BorderRadius.circular(10),
          onTap: () => _setZone(index),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color: selected ? moyiCyan : moyiDarkCardFill,
              borderRadius: BorderRadius.circular(10),
            ),
            alignment: Alignment.center,
            child: Text(
              '${zone.label}（$count）',
              style: TextStyle(
                fontSize: 13,
                color: selected ? Colors.white : moyiBodyOnDark,
                fontWeight: selected ? FontWeight.w600 : null,
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        for (var i = 0; i < _zones.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          tab(i),
        ],
      ],
    );
  }

  /// 列表区本体（翻页两区共用）：空态 / 分组网格。
  Widget _listBody(
    List<SiteGridEntry> filtered,
    List<SiteGridGroup> visibleGroups,
    bool searching,
    Color selectedColor,
  ) {
    if (filtered.isEmpty) {
      // 本区有站但全在另一档（成人/普通）：明说去哪找，不报
      // 「没有匹配的站点」让用户以为装没了。
      final otherTabCount = _zoneOtherCount(_zoneIndex);
      final emptyText = searching
          ? '没有匹配的站点'
          : otherTabCount > 0
          ? '本区 $otherTabCount 个站点在${_adultZone ? '普通影视区' : '成人区'}，点上方页签切换'
          : _zones[_zoneIndex] == SiteGridZone.import
          ? widget.emptyImportHint
          : _zones[_zoneIndex] == SiteGridZone.builtin &&
                widget.builtinEmptyHint != null
          ? widget.builtinEmptyHint!
          : '没有匹配的站点';
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Text(
            emptyText,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: moyiMutedOnDark),
          ),
        ),
      );
    }
    // 懒加载 sliver（2026-12-18 滑动卡顿定根）：旧 ListView
    // shrinkWrap+内层 GridView shrinkWrap 首帧全区站卡全部
    // build+layout 且滚动无回收，成人区 77 卡常驻。
    return CustomScrollView(
      controller: _listScrollController,
      cacheExtent: 700,
      slivers: _groupSections(
        filtered,
        visibleGroups,
        searching,
        selectedColor,
      ),
    );
  }

  /// 插件区本体：已装插件的站网格，点卡即选中，长按卸载同
  /// 内置/导入区口径。市场与安装管理在「我的 → 插件管理」页，
  /// 这里不挂市场区段与添加按钮。没装插件时显示空态文案指路。
  Widget _pluginZoneBody(
    List<SiteGridEntry> filtered,
    List<SiteGridGroup> visibleGroups,
    bool searching,
    Color selectedColor,
  ) {
    if (filtered.isEmpty) {
      // 本区有站但全在另一档（成人/普通）：明说去哪找，不报
      // 「还没有插件站」让用户以为装没了（区签只数当前档后
      // 这句是唯一的指路）。
      final otherTabCount = _zoneOtherCount(_zoneIndex);
      final emptyText = searching
          ? '没有匹配的站点'
          : otherTabCount > 0
          ? '本区 $otherTabCount 个站点在${_adultZone ? '普通影视区' : '成人区'}，点上方页签切换'
          : '还没有插件站，去「我的 → 插件管理」安装';
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Text(
            emptyText,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: moyiMutedOnDark),
          ),
        ),
      );
    }
    // 懒加载 sliver（2026-12-18 滑动卡顿定根）：旧 ListView
    // shrinkWrap+内层 GridView shrinkWrap 首帧全区站卡全部
    // build+layout 且滚动无回收，成人区 77 卡常驻。
    return CustomScrollView(
      controller: _listScrollController,
      cacheExtent: 700,
      slivers: _groupSections(
        filtered,
        visibleGroups,
        searching,
        selectedColor,
      ),
    );
  }

  /// 分组网格区段（内置/导入两区与插件区共用）：组标题 + 站卡网格。
  List<Widget> _groupSections(
    List<SiteGridEntry> filtered,
    List<SiteGridGroup> visibleGroups,
    bool searching,
    Color selectedColor,
  ) {
    // 选站弹窗按健康排序（A3，设置里默认关）：组内按健康分降序、
    // 同分保原序；总开关关时分数恒中性，自然退化回原顺序。
    final healthSort =
        SiteHealthPrefs.instance.enabled.value &&
        SiteHealthPrefs.instance.pickerSort.value;
    List<SiteGridEntry> groupEntries(SiteGridGroup group) {
      final entries = [
        for (final entry in filtered)
          if (entry.group == group) entry,
      ];
      // 一键检测排序（2026-12-08 用户令）：检测出来的有效站置顶、
      // 失效站沉底，没检测过的居中；同档保健康排序/原序——所以
      // 健康排序先做，检测分档最后套。
      final healthSorted = healthSort
          ? stableHealthSort(
              entries,
              (entry) => SiteHealthStore.instance.scoreOf(entry.id),
            )
          : entries;
      final hasDetect = entries.any(
        (entry) => SiteDetectResults.instance.recordOf(entry.id) != null,
      );
      final detectSorted = !hasDetect
          ? healthSorted
          : stableDetectSort(
              healthSorted,
              (entry) => SiteDetectResults.instance.rankOf(entry.id),
            );
      // 拖动排序（用户手动顺序）优先于健康/检测排序。
      return _layout.sorted(detectSorted, (entry) => entry.id);
    }

    // 每组条目只算一次（旧实现标题与网格各算一遍全表过滤排序）。
    final grouped = <SiteGridGroup, List<SiteGridEntry>>{
      for (final group in visibleGroups) group: groupEntries(group),
    };
    return [
      for (final group in visibleGroups) ...[
        if (!searching)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 4),
              child: Text(
                '${group.label} ${grouped[group]!.length}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        SliverLayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.crossAxisExtent;
            final columns = width >= 500 ? 4 : 3;
            const spacing = 8.0;
            final tileWidth = (width - spacing * (columns - 1)) / columns;
            final extent = tileWidth * 9 / 16 + 42;
            final entries = grouped[group]!;
            return SliverGrid.builder(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                mainAxisSpacing: 10,
                crossAxisSpacing: spacing,
                mainAxisExtent: extent,
              ),
              itemCount: entries.length,
              itemBuilder: (ctx, index) => RepaintBoundary(
                child: _draggableTile(entries[index], selectedColor, entries),
              ),
            );
          },
        ),
      ],
    ];
  }

  /// 站卡（站点透视 C1 + 健康点 A3）：上 16:9 封面区（站内随机
  /// 视频封面，可见才懒加载；取不到回落首字块、卡片不塌），下站名。
  /// 健康点只在该站已有学习记录时画（没学过的站不铺灰点）。
  /// 成人站的境界门禁在调用方组表时已过滤（未解锁根本不入表），
  /// 这里不取、不露未解锁站的封面。
  Widget _tile(SiteGridEntry entry, Color selectedColor) {
    final selectable = _batchSelectable(entry);
    final batchChecked = _batchSelected.contains(entry.id);
    final selected = !_batchMode && entry.id == widget.selectedId;
    final firstChar = entry.name.isEmpty ? '?' : entry.name.characters.first;
    final tier = SiteHealthPrefs.instance.enabled.value
        ? SiteHealthStore.instance.tierOf(entry.id)
        : null;
    final borderColor = _batchMode
        ? (batchChecked ? _batchAccent : moyiDarkCardBorder)
        : (selected ? selectedColor : moyiDarkCardBorder);
    final tile = InkWell(
      key: ValueKey('site-grid-row-${entry.id}'),
      onTap: _batchMode
          ? (selectable && !_batchBusy ? () => _toggleBatchEntry(entry) : null)
          : _editMode
          ? () => _showSiteMenu(entry)
          : () => Navigator.pop(context, entry.id),
      onLongPress: _longPressHandler(entry),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: borderColor,
            width: (selected || batchChecked) ? 2 : 1,
          ),
          color: selected
              ? selectedColor.withValues(alpha: 0.12)
              : batchChecked
              ? _batchAccent.withValues(alpha: 0.14)
              : null,
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  SiteThumbImage(
                    siteId: entry.id,
                    // 没传取数缝时不拉缩图（只显示回落块）：与魔蚁
                    // 同口径——只有片库 / 影视调用方传缓存 + 取数
                    // 函数才启用透视，其余弹窗与测试零副作用。
                    cache: widget.thumbCache,
                    fetcher: widget.thumbFetcher,
                    imageBuilder: widget.thumbImageBuilder,
                    fallback: Container(
                      color: moyiDarkCardFill,
                      alignment: Alignment.center,
                      child: Text(
                        firstChar,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  if (tier != null && !_editMode)
                    Positioned(
                      top: 6,
                      left: 6,
                      child: Container(
                        key: ValueKey('site-grid-health-dot-${entry.id}'),
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: _healthTierColor(tier),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: moyiSheetFillNow,
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                  // 检测失败不打「失效」标记（2026-12-19 用户令）：
                  // 失败在源检测页直接提示删除卸载，站卡不留角标。
                  if (_editMode && !_batchMode)
                    Positioned(
                      top: 2,
                      left: 2,
                      child: GestureDetector(
                        key: ValueKey('site-grid-uninstall-${entry.id}'),
                        onTap: () {
                          if (_canHikerMenu(entry)) {
                            unawaited(_confirmUninstallHiker(entry));
                          } else if (_canDelete(entry)) {
                            unawaited(_confirmDelete(entry));
                          }
                        },
                        child: Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            color: const Color(0xFFD64541),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 1.5),
                          ),
                          child: const Icon(
                            Icons.remove,
                            size: 14,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  if (_batchMode)
                    Positioned(
                      top: 6,
                      right: 6,
                      child: Container(
                        key: ValueKey('site-grid-batch-check-${entry.id}'),
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          color: batchChecked
                              ? _batchAccent
                              : Colors.black.withValues(alpha: 0.5),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white70, width: 1),
                        ),
                        child: Icon(
                          selectable ? Icons.check : Icons.block,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                entry.name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: entry.name.length > 12
                      ? 9.5
                      : entry.name.length > 8
                      ? 10.5
                      : 12,
                  fontWeight: (selected || batchChecked)
                      ? FontWeight.w600
                      : null,
                  color: selected
                      ? selectedColor
                      : batchChecked
                      ? _batchAccent
                      : moyiBodyOnDark,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    final wrapped = _editMode && !_batchMode
        ? _SiteGridJiggle(child: tile)
        : tile;
    // 定位目标站卡套一层 GlobalKey 壳，供首帧后 ensureVisible 滚动定位。
    if (entry.id == _focusTarget) {
      return KeyedSubtree(key: _focusTileKey, child: wrapped);
    }
    return wrapped;
  }

  static Color _healthTierColor(SiteHealthTier tier) => switch (tier) {
    SiteHealthTier.good => const Color(0xFF2EAF4F),
    SiteHealthTier.fair => const Color(0xFFE3A008),
    SiteHealthTier.bad => const Color(0xFFD64541),
    SiteHealthTier.unknown => const Color(0xFF9E9E9E),
  };
}

/// 回收站最小化恢复宿主：浮条点开先关自己，再重开回收站窗口。
class _RecycleBinRestoreHost extends StatefulWidget {
  const _RecycleBinRestoreHost({required this.onRestore});
  final Future<void> Function() onRestore;
  @override
  State<_RecycleBinRestoreHost> createState() => _RecycleBinRestoreHostState();
}

class _RecycleBinRestoreHostState extends State<_RecycleBinRestoreHost> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context).pop();
      unawaited(widget.onRestore());
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// 编辑态图标抖动（苹果桌面同款小角度往复）。
class _SiteGridJiggle extends StatefulWidget {
  const _SiteGridJiggle({required this.child});
  final Widget child;
  @override
  State<_SiteGridJiggle> createState() => _SiteGridJiggleState();
}

class _SiteGridJiggleState extends State<_SiteGridJiggle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 140),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) => Transform.rotate(
        angle: (_controller.value - 0.5) * 0.035,
        child: child,
      ),
      child: widget.child,
    );
  }
}
