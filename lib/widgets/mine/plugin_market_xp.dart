import '../../services/shell_only.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import 'package:flutter/foundation.dart';

import '../../services/app_update.dart';
import '../../services/app_variant.dart';
import '../../services/midnight_gate.dart';
import '../../services/system_engine_plugin.dart';
import '../../services/bottom_nav_prefs.dart';
import '../../services/core_library_binary.dart';
import '../../services/core_library_manager.dart';
import '../../services/core_market.dart';
import '../../pages/ds_plugin_page.dart';
import '../../services/music_mini_player.dart';
import '../../services/file_text_picker.dart';
import '../../services/fxp/plugin_market_store.dart';
import '../../services/local_file_import.dart' show kLocalImportMimeTypes;
import '../../services/actress_plugin_host.dart';
import '../../services/vpm_module.dart';
import '../bottom_nav_style_selector.dart';
import '../series_detail/moyi_detail_theme.dart';
import '../xp/xp_window_kit.dart';

/// XP 风格的下载/安装进度窗（分段绿条 + 虚拟文件图标）。
///
/// 只画进度，不做业务：调用方把 [progress] 与 [label] 喂进来，完成
/// 后由调用方关闭。形态对齐 XP 的自解压向导，不用 Material 弹窗底盘。
class XpInstallProgressDialog extends StatelessWidget {
  const XpInstallProgressDialog({
    super.key,
    required this.title,
    required this.progress,
    required this.label,
  });

  final String title;
  final ValueListenable<double> progress;
  final ValueListenable<String> label;

  @override
  Widget build(BuildContext context) {
    return XpDialogHost(
      child: XpWindowFrame(
        maxWidth: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            XpTitleBar(title: title),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(
                        width: 46,
                        height: 46,
                        child: CustomPaint(painter: XpFileIconPainter()),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ValueListenableBuilder<String>(
                          valueListenable: label,
                          builder: (_, text, _) => Text(
                            text,
                            style: TextStyle(
                              fontSize: 13,
                              color: XpPalette.ink,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  ValueListenableBuilder<double>(
                    valueListenable: progress,
                    builder: (_, value, _) =>
                        XpSegmentedProgress(fraction: value.clamp(0.0, 1.0)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 「我的」页里的插件市场（鸿蒙市场的观感与操作口径，落地走本树
/// 自己的站点表）：
///
/// 顶部搜索 + 分类条，下面是市场卡片网格（图标/名称/版本/装或卸），
/// 底部是已装列表（可卸载）。安装进度走 [XpInstallProgressDialog]。
/// 装完不是假活：py 站点包直接进站点列表，能选源能播放。
class PluginMarketSection extends StatefulWidget {
  const PluginMarketSection({super.key});

  @override
  State<PluginMarketSection> createState() => _PluginMarketSectionState();
}

class _PluginMarketSectionState extends State<PluginMarketSection> {
  final PluginMarketStore _store = PluginMarketStore.instance;
  final TextEditingController _search = TextEditingController();

  List<MarketPluginEntry> _entries = const [];
  Map<String, String> _installed = const {};
  bool _loading = true;
  String _category = '全部插件';
  String _keyword = '';
  bool _expandedInstalled = false;
  String _busyId = '';
  // 内核分区：引擎本体也从这个市场换。
  final CoreLibraryManager _core = CoreLibraryManager.instance;
  final CoreMarket _coreMarket = CoreMarket.instance;
  CoreMarketIndex? _coreIndex;
  bool _coreLoading = false;
  String _coreError = '';
  String _coreBusyVersion = '';
  String _coreBusyLabel = '';
  double? _coreProgress;

  /// 首屏只铺这么多张卡，剩下的点「显示更多」再铺：一百多张卡一次
  /// 全建出来，进页那一下就会明显卡（2026-12-15 卡顿优化）。
  int _pageSize = 24;
  static const int _pageStep = 24;

  // ===== 一键安装（2026-12-08 用户令：后台自动装、装完再弹窗）=====
  /// 后台批量安装正在跑。
  bool _bulkBusy = false;

  /// 本轮要装的个数 / 已处理个数。
  int _bulkTotal = 0;
  int _bulkDone = 0;

  /// 当前正在装的插件名（页头按钮旁的小字用）。
  String _bulkLabel = '';

  /// 本轮装失败的条目：结果窗里「重试没装上的」还用得上。
  List<MarketPluginEntry> _bulkFailedEntries = const <MarketPluginEntry>[];

  /// 上一次一键安装的结果。页面被关掉也不丢，下次进市场先弹一次。
  static MarketBulkInstallSummary? _pendingBulkSummary;

  /// 自动更新正在后台装（2026-12-16 用户令有更新全部自动
  /// 安装）：只防本页重复触发与重复提示，store 侧另有单飞。
  bool _autoUpdating = false;

  @override
  void initState() {
    super.initState();
    // 成人门切换即时过滤市场三面（演员库插件显隐）。
    MidnightGate.activated.addListener(_onAdultGateChanged);
    unawaited(MidnightGate.ensureLoaded());
    unawaited(_load());
    unawaited(_core.refreshState());
    unawaited(BottomNavPrefs.instance.load());
    // 后台装完时人已经离开这一页：结果留到下次进来再弹，不吞掉。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final pending = _pendingBulkSummary;
      if (pending == null || !mounted) return;
      _pendingBulkSummary = null;
      unawaited(_showBulkSummary(pending));
    });
  }

  void _onAdultGateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    MidnightGate.activated.removeListener(_onAdultGateChanged);
    _search.dispose();
    super.dispose();
  }

  Future<void> _load({bool refresh = false}) async {
    if (mounted) setState(() => _loading = true);
    try {
      final entries = await _store.load(refresh: refresh);
      final installed = await _store.installedVersions();
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _installed = installed;
        _loading = false;
      });
      // 本地缓存先出结果、页面立刻可用；再用空闲时间静默刷一次索引，
      // 有新插件才重建界面（网络慢的时候不再干等转圈）。
      if (!refresh) {
        unawaited(_silentRefresh());
      } else {
        // 手动刷新拉到新索引：有更新的已装插件全部自动安装。
        unawaited(_autoInstallUpdates(entries));
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _silentRefresh() async {
    if (_store.loading) return;
    try {
      final entries = await _store.load(refresh: true);
      final installed = await _store.installedVersions();
      if (!mounted) return;
      // 条目数没变但某个插件升了版也要认：按 id+版本比对，
      // 旧口径只比个数，插件更新会被当没变化吞掉。
      String signature(List<MarketPluginEntry> list) =>
          list.map((e) => '${e.pluginId}@${e.version}').join('|');
      final changed =
          signature(entries) != signature(_entries) ||
          installed.length != _installed.length ||
          installed.entries.any((e) => _installed[e.key] != e.value);
      if (changed) {
        setState(() {
          _entries = entries;
          _installed = installed;
        });
      }
      // 有更新插件全部自动安装（2026-12-16 用户令）：进市场
      // 静默刷新到新索引后后台串行装完，不逐个等用户点更新。
      unawaited(_autoInstallUpdates(entries));
    } catch (_) {
      // 静默刷新失败继续用缓存，轻提示一句不打扰。
    }
    if (mounted && _store.lastRefreshFailed) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('市场索引刷新失败，显示的是缓存，下次打开自动重试'),
          duration: Duration(seconds: 3),
        ),
      );
    }
  }

  /// 后台自动安装全部插件更新：装完刷新已装版本并提示一句；
  /// 没更新/全在失败退避期就静默，不打扰。离开页面也照装
  /// （store 单飞跑完），回来时已装版本已是新版。
  Future<void> _autoInstallUpdates(List<MarketPluginEntry> entries) async {
    if (_autoUpdating) return;
    _autoUpdating = true;
    try {
      final summary = await _store.autoInstallUpdates(entries: entries);
      if (!mounted) return;
      if (summary.updated == 0 && summary.failed == 0) return;
      final installed = await _store.installedVersions();
      if (!mounted) return;
      setState(() => _installed = installed);
      final parts = <String>[
        if (summary.updated > 0) '已自动更新 ${summary.updated} 个插件',
        if (summary.failed > 0) '${summary.failed} 个更新失败，稍后自动重试',
      ];
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(parts.join('，')),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (_) {
      // 自动更新失败不打扰，下次进市场/刷新再试。
    } finally {
      _autoUpdating = false;
    }
  }

  List<String> get _categories {
    // 「内核」是固定分类：换引擎本体也走这个市场。
    // 固定区：内核(空壳隐藏)/idj/enc（2026-12-09 用户令删 app/env、
    // 新增 idj 与 enc 插件区，条目按类型归位见 entry.zone）。
    final names = <String>{'全部插件', if (!kShellOnly) '内核', 'idj', 'enc'};
    for (final entry in _entries.where((e) => e.installable)) {
      // 成人门关：成人条目连分类都不露（模块区不因演员
      // 库插件单独出现，批1三面过滤）。
      if (entry.isAdultEntry && !MidnightGate.activated.value) continue;
      if (entry.zone.isEmpty) continue;
      names.add(entry.zone);
      // Hope 新插件单开专区（2026-12-15 用户令「新的插件要
      // 分类」）：与内容分类双归属，专区集中找新插件，
      // 影视/短剧/小说/漫画/直播里也照常出现。
      // MuseTV 只作来源双归属专区，条目本体按角色进
      // 系统引擎/工具/听书/短剧等对应分类，不全堆一类。
      if (entry.isMuseTv) names.add(kMuseTvMarketCategory);
      if (entry.isHope) names.add(kMarketHopeCategory);
      if (entry.isCrawlerTool) names.add(kMarketCrawlerToolCategory);
    }
    const order = [
      '全部插件',
      kMarketHopeCategory,
      kMarketCrawlerToolCategory,
      '内核',
      '模块',
      '影视',
      '短剧',
      '直播',
      '听书',
      '小说',
      '漫画',
      '阅读',
      '网盘',
      '音乐',
      '成人',
      '系统引擎',
      '系统运行时',
      '工具',
      kMuseTvMarketCategory,
      'idj',
      'enc',
    ];
    final list = <String>[];
    for (final name in order) {
      if (names.contains(name)) list.add(name);
    }
    for (final name in names) {
      if (!list.contains(name)) list.add(name);
    }
    return list;
  }

  List<MarketPluginEntry> get _visible {
    final keyword = _keyword.trim().toLowerCase();
    // 更新置顶（2026-12-09 用户令）：可更新的在最前，其余按
    // updatedAt 最近更新在前；分类筛选/搜索后同口径排。
    return sortMarketEntries(
      _entries.where((entry) {
        // 市场只列能真正装进本版的站点插件，别的分类不混进来。
        if (!entry.installable) return false;
        // 成人条目（hentai-node）未开成人门控不显示。
        if (entry.isAdultEntry && !MidnightGate.activated.value) return false;
        if (!entry.matchesMarketCategory(_category)) return false;
        if (keyword.isEmpty) return true;
        return entry.name.toLowerCase().contains(keyword) ||
            entry.pluginId.toLowerCase().contains(keyword);
      }),
      installed: _installed,
    );
  }

  bool _isInstalled(MarketPluginEntry entry) =>
      _installed.containsKey(entry.pluginId);

  Future<void> _install(MarketPluginEntry entry) async {
    if (_busyId.isNotEmpty || _bulkBusy) return;
    setState(() => _busyId = entry.pluginId);
    final progress = ValueNotifier<double>(0);
    final label = ValueNotifier<String>('准备安装…');
    var dialogOpen = true;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => XpInstallProgressDialog(
          title: '正在安装 ${entry.name}',
          progress: progress,
          label: label,
        ),
      ).then((_) => dialogOpen = false),
    );

    MarketInstallOutcome outcome;
    try {
      outcome = await _store.install(
        entry,
        onProgress: (value, text) {
          progress.value = value;
          label.value = text;
        },
      );
    } catch (error) {
      outcome = MarketInstallOutcome(ok: false, message: '装不上：$error');
    }
    progress.value = 1;
    label.value = outcome.ok ? '安装完成' : outcome.message;

    // 让进度条走完再收窗，避免一闪而过看不清。
    await Future<void>.delayed(const Duration(milliseconds: 650));
    if (dialogOpen && mounted) Navigator.of(context, rootNavigator: true).pop();
    progress.dispose();
    label.dispose();
    if (!mounted) return;
    setState(() => _busyId = '');
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(outcome.message),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _uninstall(MarketPluginEntry entry) async {
    if (_busyId.isNotEmpty || _bulkBusy) return;
    // 演员库插件卸载默认保留数据（批1）：选项弹窗写明
    // 保留约148MB库，另给删缓存/删全部（自导入二次确认）。
    if (entry.isActressPluginEntry) {
      final option = await showActressUninstallDialog(
        context,
        name: entry.name,
        version: entry.version,
        selfImportedDb: await actressDbIsSelfImported(),
      );
      if (option == null || !mounted) return;
      setState(() => _busyId = entry.pluginId);
      final outcome = await _store.uninstall(entry);
      if (outcome.ok) await applyActressUninstallDataOption(option);
      if (!mounted) return;
      setState(() => _busyId = '');
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(outcome.message),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _XpConfirmDialog(
        title: '卸载插件',
        message: entry.isDsBinary || entry.isDsServer || entry.isVpm
            ? '确定卸载「${entry.name}」？模块文件会删除，导航栏里的模块入口一起移除。'
            : '确定卸载「${entry.name}」？它带进来的站点会一起移除。',
        confirmText: '卸载',
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busyId = entry.pluginId);
    final outcome = await _store.uninstall(entry);
    if (!mounted) return;
    setState(() => _busyId = '');
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(outcome.message),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// 一键安装：把当前筛选下所有「可装且未装或有更新」的
  /// 插件串行装完（有更新的也算要装，不留着等逐个点）。
  ///
  /// 串行是刻意的——每个包都要解压落盘、再把里面的站点注册进站点列表，
  /// 并发装会抢同一个解压目录；一次一个，进度也说得清是第几个。
  ///
  /// 2026-12-08 用户令「后台运行自动安装，安装完再弹窗」：点一下就不再管，
  /// 不弹确认框、不弹进度窗，页头那颗图标按钮原地显示 `已装/总数`；
  /// 装完才弹一张结果窗（成功数 / 新增站点 / 没装上的清单，可一键重试）。
  /// 离开这一页也照样装完——结果存到 [_pendingBulkSummary]，下次进来补弹。
  Future<void> _installAll() async {
    if (_busyId.isNotEmpty || _bulkBusy) return;
    final targets = _visible
        .where(
          (entry) =>
              entry.installable &&
              // apk 应用要逐个过系统安装器，不进一键批量。
              !entry.isApk &&
              // 系统引擎要逐个确认装，不进一键批量。
              !entry.isDsEngine &&
              (!_isInstalled(entry) ||
                  marketHasUpdate(entry, _installed[entry.pluginId])),
        )
        .toList(growable: false);
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('这里没有要装或要更新的插件，都已经是最新了'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    await _runBulkInstall(targets, reset: true);
  }

  /// 批量安装本体：界面只更新页头进度，不占屏、不拦操作。
  ///
  /// [reset] 为 true 时清空上一轮计数（新的一键安装）；
  /// 为 false 时是结果窗里的「重试没装上的」，只在这几个条目上再跑一遍。
  Future<void> _runBulkInstall(
    List<MarketPluginEntry> targets, {
    required bool reset,
  }) async {
    if (_bulkBusy || targets.isEmpty) return;
    if (mounted) {
      setState(() {
        _bulkBusy = true;
        _bulkTotal = targets.length;
        _bulkDone = 0;
        if (reset) {
          _bulkFailedEntries = const <MarketPluginEntry>[];
        }
        _bulkLabel = '准备安装…';
      });
    }
    var ok = 0;
    var addedSiteCount = 0;
    final failed = <MarketPluginEntry>[];
    final failedReasons = <String>[];
    for (var i = 0; i < targets.length; i++) {
      final entry = targets[i];
      if (mounted) {
        setState(() => _bulkLabel = entry.name);
      }
      MarketInstallOutcome outcome;
      try {
        // 不接 onProgress：后台装，界面只显示「第几个 / 共几个」。
        outcome = await _store.install(entry);
      } catch (error) {
        outcome = MarketInstallOutcome(ok: false, message: '$error');
      }
      if (outcome.ok) {
        ok++;
        addedSiteCount += outcome.addedSites;
      } else {
        failed.add(entry);
        failedReasons.add(outcome.message);
      }
      if (mounted) setState(() => _bulkDone = i + 1);
    }
    final summary = MarketBulkInstallSummary(
      ok: ok,
      failed: [for (final entry in failed) entry.name],
      failedReasons: failedReasons,
      addedSites: addedSiteCount,
    );
    if (!mounted) {
      _pendingBulkSummary = summary;
      _bulkBusy = false;
      _bulkFailedEntries = failed;
      _bulkDone = targets.length;
      return;
    }
    setState(() {
      _bulkBusy = false;
      _bulkFailedEntries = failed;
      _bulkLabel = '';
    });
    await _load();
    if (!mounted) return;
    await _showBulkSummary(summary);
  }

  /// 结果窗：装完才出，关掉就结束；有失败时可原地再跑一遍。
  Future<void> _showBulkSummary(MarketBulkInstallSummary summary) async {
    if (!mounted) return;
    final retry = await showDialog<bool>(
      context: context,
      builder: (_) => MarketBulkInstallResultDialog(summary: summary),
    );
    if (retry != true || !mounted) return;
    final targets = _bulkFailedEntries;
    if (targets.isEmpty) return;
    await _runBulkInstall(targets, reset: false);
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visible;
    final installedEntries = sortMarketEntries(
      // 音乐全删：存量已装的音乐站源不在已装列表露脸、不
      // 计数。市场清理（2026-12-24 17:57 用户令只留站点
      // 与 MusicK）：已装的非站点模块也不在市场已装块
      // 露脸，其打开/卸载走底栏与模块区。
      _entries.where(
        (entry) =>
            _isInstalled(entry) &&
            !entry.isMusicEntry &&
            !entry.isMarketPurged &&
            // 成人门关：已装成人条目也不在市场露脸。
            !(entry.isAdultEntry && !MidnightGate.activated.value),
      ),
      installed: _installed,
    );
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.045),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(installedEntries.length),
          if (_keyword.isNotEmpty) _keywordRow(),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 26),
              child: Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else ...[
            _categoryBar(),
            if (_category == '内核')
              _coreSection()
            else if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 22),
                child: Column(
                  children: [
                    Text(
                      _store.blockedMessage.isNotEmpty
                          ? _store.blockedMessage
                          : _entries.isEmpty
                          ? '插件市场没拉到，检查网络后重试'
                          : '这个分类下没有插件',
                      style: TextStyle(color: moyiMutedNow, fontSize: 12),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TextButton(
                          onPressed: () => unawaited(_load(refresh: true)),
                          child: const Text('重试'),
                        ),
                        TextButton(
                          onPressed: _installFromLink,
                          child: const Text('导入插件'),
                        ),
                      ],
                    ),
                  ],
                ),
              )
            else
              _grid(visible),
            if (installedEntries.isNotEmpty && _category != '内核')
              _installedBlock(installedEntries),
          ],
        ],
      ),
    );
  }

  // ── 内核分区 ────────────────────────────────────────────────────────
  //
  // 引擎本体已经跟主仓分开发了，换核就走市场这张口子：同一套卡片，
  // 「装」的是核心引擎本身。校验、落盘、启动回滚全在 CoreLibraryManager，
  // 这里只管挑版本、给进度、问一句要不要重启。

  Future<void> _loadCores({bool force = false}) async {
    if (_coreLoading) return;
    if (!force && _coreIndex != null) return;
    setState(() {
      _coreLoading = true;
      _coreError = '';
    });
    try {
      final index = await _coreMarket.fetchIndex();
      if (!mounted) return;
      setState(() {
        _coreIndex = index;
        _coreLoading = false;
      });
    } on CoreMarketException catch (error) {
      if (!mounted) return;
      setState(() {
        _coreError = error.message;
        _coreLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _coreError = '市场暂时连不上，稍后再试';
        _coreLoading = false;
      });
    }
  }

  Widget _coreSection() {
    final state = _core.currentState;
    final target = CoreLibraryManager.supportedPlatform
        ? _core.currentTarget
        : null;
    final index = _coreIndex;
    final muted = Colors.white.withValues(alpha: 0.5);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
            decoration: BoxDecoration(
              color: moyiDarkCardFill,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: moyiDarkCardBorder),
            ),
            child: Row(
              children: [
                Icon(Icons.memory, size: 17, color: moyiMutedNow),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '当前核心',
                        style: TextStyle(
                          fontSize: 12,
                          color: moyiInkNow,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        state.version == null
                            ? '${state.activeSourceLabel}${state.pendingRestart ? ' · 待重启' : ''}'
                            : '${state.activeSourceLabel} · v${state.version}'
                                  '${state.pendingRestart ? ' · 待重启' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: muted,
                          height: 1.2,
                        ),
                      ),
                    ],
                  ),
                ),
                if (target != null)
                  Text(
                    _coreTargetLabel(target),
                    style: TextStyle(fontSize: 9.5, color: moyiMutedNow),
                  ),
              ],
            ),
          ),
          // 导航样式切换（2026-12-16 用户令鉴权版也要支持
          // 切换）：导航核心随包内置、不用等市场更新，双版
          // 都能在这里切分组/弧形，当场生效不用重启。
          if (kHmysUi) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 9, 10, 10),
              decoration: BoxDecoration(
                color: moyiDarkCardFill,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: moyiDarkCardBorder),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.navigation_outlined,
                        size: 17,
                        color: moyiMutedNow,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '导航样式',
                              style: TextStyle(
                                fontSize: 12,
                                color: moyiInkNow,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '内置导航核心，双版可切换，当场生效不用重启',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: muted,
                                height: 1.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const BottomNavStyleSelector(compact: true),
                ],
              ),
            ),
          ],
          if (_coreBusyVersion.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '$_coreBusyLabel v$_coreBusyVersion'
                    '${_coreProgress == null ? '' : ' ${(_coreProgress! * 100).toStringAsFixed(0)}%'}',
                    style: TextStyle(fontSize: 10.5, color: muted),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: _coreProgress,
                minHeight: 3,
              ),
            ),
          ],
          const SizedBox(height: 6),
          if (_coreLoading && index == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (_coreError.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _coreError,
                      style: TextStyle(fontSize: 11, color: muted),
                    ),
                  ),
                  TextButton(
                    onPressed: () => unawaited(_loadCores(force: true)),
                    child: const Text('重试', style: TextStyle(fontSize: 11.5)),
                  ),
                ],
              ),
            )
          else if (index != null && index.releases.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '暂无可换核心，当前用的是内置核心',
                style: TextStyle(fontSize: 11, color: muted),
              ),
            )
          else if (index != null)
            for (final release in index.releases)
              _coreRow(release, target, state),
          const SizedBox(height: 8),
          Row(
            children: [
              _coreAction('本地导入', _importCoreFromFile),
              const SizedBox(width: 6),
              // 2026-12-03 用户令「换了内核想换回原来内核怎么搞」：
              // 换回内置这颗**常显**——不管现在用的是内置还是导入核，
              // 都摆在明面上（已经是内置时点一下只回一句提示），
              // 不让人换了核之后找不到回头路。
              _coreAction(
                state.source == CoreLibrarySource.imported
                    ? '换回内置核心'
                    : '已是内置核心',
                _restoreBundledCore,
              ),
              const SizedBox(width: 6),
              _coreAction('市场源', _editCoreSource),
              const Spacer(),
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
                tooltip: '刷新内核市场',
                onPressed: _coreLoading
                    ? null
                    : () => unawaited(_loadCores(force: true)),
                icon: Icon(Icons.refresh, size: 16, color: moyiMutedNow),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '换核只换引擎本体，站点、书架和设置都不动。新核心要在重启之后才生效；'
            '如果它起不来，下次启动会自动退回内置核心。',
            style: TextStyle(fontSize: 10, color: moyiMutedNow, height: 1.45),
          ),
        ],
      ),
    );
  }

  Widget _coreAction(String label, Future<void> Function() onTap) {
    return GestureDetector(
      onTap: _coreBusyVersion.isNotEmpty ? null : () => unawaited(onTap()),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: moyiDarkCardBorder,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(fontSize: 10.5, color: moyiMutedNow),
        ),
      ),
    );
  }

  Widget _coreRow(
    CoreMarketRelease release,
    CoreLibraryTarget? target,
    CoreLibraryState state,
  ) {
    final artifact = target == null ? null : release.artifactFor(target);
    final isCurrent = state.version != null && state.version == release.version;
    final busy = _coreBusyVersion == release.version;
    final meta = <String>[
      if (release.released != null) release.released!,
      if (artifact != null && artifact.sizeLabel.isNotEmpty) artifact.sizeLabel,
      if (target != null && artifact == null) '没有本机架构的包',
    ].join(' · ');
    final notes = release.notes ?? '';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.035),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: moyiDarkCardFill),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'v${release.version}${isCurrent ? ' · 在用' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: moyiInkNow,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
                  if (meta.isNotEmpty)
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9.5,
                        color: moyiMutedNow,
                        height: 1.2,
                      ),
                    ),
                  if (notes.isNotEmpty)
                    Text(
                      notes,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9.5,
                        color: Colors.white.withValues(alpha: 0.45),
                        height: 1.25,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (busy)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else if (isCurrent)
              Icon(Icons.check_circle, size: 17, color: moyiMutedNow)
            else
              XpSilverButton(
                label: '换用',
                width: 50,
                height: 24,
                fontSize: 11,
                enabled: _coreBusyVersion.isEmpty && artifact != null,
                onTap: () => unawaited(_installCore(release)),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _installCore(CoreMarketRelease release) async {
    if (_coreBusyVersion.isNotEmpty) return;
    final target = CoreLibraryManager.supportedPlatform
        ? _core.currentTarget
        : null;
    final artifact = target == null ? null : release.artifactFor(target);
    if (artifact == null) {
      _toast('这个版本没有本机架构的包');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => _XpConfirmDialog(
        title: '换用 v${release.version}',
        message:
            '${_coreTargetLabel(target!)} · ${artifact.sizeLabel}\n\n'
            '${release.notes ?? '从市场下载这个版本的核心引擎。'}\n\n'
            '下完会先校验格式、架构和接口指纹，通过了才落到 App 私有目录。'
            '现在正在跑的核心不会被替换，重启之后才换。',
        confirmText: '下载并校验',
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _coreBusyVersion = release.version;
      _coreBusyLabel = '正在下载';
      _coreProgress = 0;
    });
    String? saved;
    try {
      saved = await _coreMarket.download(
        artifact,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _coreProgress = progress.fraction);
        },
      );
      if (!mounted) return;
      setState(() {
        _coreBusyLabel = '正在校验';
        _coreProgress = null;
      });
      await _core.importCorePath(saved);
      if (!mounted) return;
      await _coreMarket.clearCache(keepPath: saved);
      saved = null;
      setState(() {
        _coreBusyVersion = '';
        _coreBusyLabel = '';
        _coreProgress = null;
      });
      await _askCoreRestart(release.version);
    } on CoreLibraryImportException catch (error) {
      _finishCoreBusy();
      _toast(error.message);
    } on CoreMarketException catch (error) {
      _finishCoreBusy();
      _toast(error.message);
    } catch (_) {
      _finishCoreBusy();
      _toast('换核没成功，原来的核心没动');
    } finally {
      if (saved != null) unawaited(_coreMarket.clearCache(keepPath: saved));
    }
  }

  void _finishCoreBusy() {
    if (!mounted) return;
    setState(() {
      _coreBusyVersion = '';
      _coreBusyLabel = '';
      _coreProgress = null;
    });
  }

  Future<void> _askCoreRestart(String version) async {
    final choice = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _XpConfirmDialog(
        title: '核心已备好',
        message:
            'v$version 已经校验通过并保存。\n\n'
            '现在重启就立刻用新核心；不重启的话，下次打开 App 自动生效。',
        confirmText: '立即重启',
        cancelText: '下次打开时生效',
      ),
    );
    if (!mounted) return;
    if (choice != true) {
      _toast('已保存，下次打开 App 时生效');
      setState(() {});
      return;
    }
    final restarted = await _core.restartNow();
    if (!mounted) return;
    if (!restarted) {
      _toast('这台机器没法自动重启，下次打开时生效');
    }
  }

  Future<void> _importCoreFromFile() async {
    if (_coreBusyVersion.isNotEmpty) return;
    try {
      final result = await _core.pickAndImportCore();
      if (result == null || !mounted) return;
      await _askCoreRestart('导入的核心');
      setState(() {});
    } on CoreLibraryImportException catch (error) {
      _toast(error.message);
    } catch (_) {
      _toast('导入失败，确认选的是本机平台的核心文件');
    }
  }

  Future<void> _restoreBundledCore() async {
    if (_coreBusyVersion.isNotEmpty) return;
    if (_core.currentState.source != CoreLibrarySource.imported) {
      _toast('当前用的就是内置核心，不用换');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => _XpConfirmDialog(
        title: '恢复内置核心',
        message: '停用并删掉已导入的核心文件，下次启动用回主仓自带的那个。',
        confirmText: '恢复',
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _core.restoreBundledCore();
      if (!mounted) return;
      _toast('已恢复内置核心，下次打开时生效');
      setState(() {});
    } catch (_) {
      _toast('恢复失败，稍后再试');
    }
  }

  Future<void> _editCoreSource() async {
    final current = await _coreMarket.sourceUrl();
    if (!mounted) return;
    final controller = TextEditingController(text: current);
    final saved = await showDialog<String>(
      context: context,
      builder: (_) => _XpInputDialog(
        controller: controller,
        title: '内核市场源',
        hint: 'manifest.json 地址，留空用默认',
        confirmText: '保存',
      ),
    );
    controller.dispose();
    if (saved == null || !mounted) return;
    await _coreMarket.setSourceUrl(saved);
    if (!mounted) return;
    await _loadCores(force: true);
  }

  String _coreTargetLabel(CoreLibraryTarget target) => switch (target) {
    CoreLibraryTarget.androidArmv7 => 'Android 32 位',
    CoreLibraryTarget.androidArm64 => 'Android 64 位',
    CoreLibraryTarget.windowsX64 => 'Windows x64',
    CoreLibraryTarget.linuxX64 => 'Linux x64',
    CoreLibraryTarget.macOSArm64 => 'macOS Apple 芯片',
    CoreLibraryTarget.macOSX64 => 'macOS Intel',
  };

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
      );
  }

  /// 一键安装按钮（2026-12-14 用户令：明显一点、写上一键安装；
  /// 同日补令：太大了把「插件市场」标题挤没了，收小）。
  ///
  /// 以前只是 Header 里一颗 15px 闪电小图标，没文字、用户认不出；
  /// 第一版改 40 高大按钮又把标题挤成「插…」。现在：32 高、
  /// 18px 闪电图标 +「一键安装」粗体字、粉底描边仍一眼能认，
  /// 宽度收住不挤标题；点一下直接在后台开装，按钮原地变成
  /// 转圈 +「安装中 已装/总数」，不弹窗、不拦操作；装完才弹
  /// 结果窗（2026-12-08 口径不变）。
  Widget _installAllButton({bool compact = false}) {
    final busy = _bulkBusy;
    final disabled = _loading || _busyId.isNotEmpty || busy;
    return Tooltip(
      message: busy ? '后台安装中：$_bulkLabel' : '一键安装站点（后台自动装完再提示）',
      child: InkWell(
        key: const Key('mine-market-install-all'),
        borderRadius: BorderRadius.circular(12),
        onTap: disabled ? null : () => unawaited(_installAll()),
        child: Container(
          height: compact ? 30 : 32,
          padding: EdgeInsets.symmetric(horizontal: compact ? 5 : 8),
          decoration: BoxDecoration(
            color: busy
                ? moyiInkNow.withValues(alpha: 0.08)
                : moyiPink.withValues(alpha: 0.32),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              width: 1.4,
              color: busy
                  ? moyiInkNow.withValues(alpha: 0.16)
                  : moyiPink.withValues(alpha: 0.8),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy)
                SizedBox(
                  width: compact ? 14 : 16,
                  height: compact ? 14 : 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(moyiMutedNow),
                  ),
                )
              else
                Icon(
                  Icons.bolt,
                  size: compact ? 15 : 18,
                  color: disabled ? moyiMutedNow : moyiPink,
                ),
              SizedBox(width: compact ? 3 : 4),
              Text(
                busy ? '安装中 $_bulkDone/$_bulkTotal' : '一键安装',
                key: busy
                    ? const Key('mine-market-install-all-progress')
                    : const Key('mine-market-install-all-label'),
                style: TextStyle(
                  fontSize: compact ? 11 : 13,
                  fontWeight: FontWeight.w700,
                  color: busy || disabled ? moyiMutedNow : moyiPink,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(int installedCount) {
    // 窄屏紧凑档：卡片内宽 < 360 时收图标按钮与一键安装、
    // 藏装饰图标，标题四字与「已装 N」都完整不截断
    // （2026-12-14 用户截图：一键安装把标题挤成「插…」）。
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 360;
        final iconBtn = compact ? 24.0 : 28.0;
        return Padding(
          padding: EdgeInsets.fromLTRB(compact ? 6 : 10, 10, 0, 2),
          child: Row(
            children: [
              if (!compact) ...[
                Icon(Icons.extension_outlined, size: 16, color: moyiMutedNow),
                const SizedBox(width: 6),
              ],
              // 「插件市场」四字固定占位不收缩不截断。
              Text(
                '插件市场',
                key: const Key('mine-market-title'),
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: compact ? 14 : 15,
                  fontWeight: FontWeight.w600,
                  color: moyiInkNow,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '已装 $installedCount',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 10 : 11,
                    color: moyiMutedNow,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                style: IconButton.styleFrom(
                  minimumSize: Size(iconBtn, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                padding: EdgeInsets.zero,
                tooltip: '搜插件',
                onPressed: _openSearch,
                icon: Icon(Icons.search, size: 18, color: moyiMutedNow),
              ),
              _installAllButton(compact: compact),
              IconButton(
                visualDensity: VisualDensity.compact,
                style: IconButton.styleFrom(
                  minimumSize: Size(iconBtn, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                padding: EdgeInsets.zero,
                tooltip: '刷新市场',
                onPressed: _loading
                    ? null
                    : () => unawaited(_load(refresh: true)),
                icon: Icon(Icons.refresh, size: 18, color: moyiMutedNow),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                style: IconButton.styleFrom(
                  minimumSize: Size(iconBtn, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                padding: EdgeInsets.zero,
                tooltip: '导入插件（链接 / 本地 .vpm）',
                onPressed: _installFromLink,
                icon: Icon(Icons.add, size: 20, color: moyiMutedNow),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 当前搜索词（点 ✕ 清掉）。
  Widget _keywordRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '搜：$_keyword',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: moyiMutedNow),
            ),
          ),
          GestureDetector(
            onTap: () {
              _search.clear();
              setState(() {
                _keyword = '';
                _pageSize = _pageStep;
              });
            },
            child: Icon(Icons.close, size: 14, color: moyiMutedNow),
          ),
        ],
      ),
    );
  }

  /// 搜索入口：弹 XP 输入框，不占页内一个常驻输入框。
  Future<void> _openSearch() async {
    final controller = TextEditingController(text: _search.text);
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _XpInputDialog(
        controller: controller,
        title: '搜插件',
        hint: '输入插件名里的字',
        confirmText: '搜索',
      ),
    );
    controller.dispose();
    if (!mounted || result == null) return;
    _search.text = result;
    setState(() {
      _keyword = result.trim();
      _pageSize = _pageStep;
    });
  }

  Widget _categoryBar() {
    final categories = _categories;
    // 分类条做成**单行横向可滑**（2026-12-03 用户令）：分类有一二十个，
    // 换行排会把下面内容挤下去、还滑不到后面的分类；横向 ListView 与
    // 外层纵向列表方向不同，不会抢手势。
    return SizedBox(
      height: 32,
      child: ListView.separated(
        key: const ValueKey('plugin-market-category-bar'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        physics: const BouncingScrollPhysics(),
        itemCount: categories.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (_, index) {
          final name = categories[index];
          final selected = name == _category;
          return Center(
            child: GestureDetector(
              onTap: () {
                setState(() {
                  _category = name;
                  _pageSize = _pageStep;
                });
                if (name == '内核') unawaited(_loadCores());
              },
              child: Container(
                height: 26,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                decoration: BoxDecoration(
                  color: selected
                      ? moyiInkNow.withValues(alpha: 0.16)
                      : moyiInkNow.withValues(alpha: 0.04),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: selected
                        ? moyiCyan.withValues(alpha: 0.55)
                        : Colors.transparent,
                  ),
                ),
                child: Text(
                  name,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 12,
                    color: selected ? moyiInkNow : moyiMutedNow,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _grid(List<MarketPluginEntry> entries) {
    // 用 Wrap 而不是 GridView：「我的」本身是 ListView，嵌进去的可滚动
    // 网格会和外层抢手势（也会让整页出现第二个 Scrollable）。
    return LayoutBuilder(
      builder: (_, constraints) {
        const gap = 8.0;
        const padding = 24.0;
        final cardWidth = (constraints.maxWidth - padding - gap) / 2;
        final shown = entries.length > _pageSize
            ? entries.sublist(0, _pageSize)
            : entries;
        final rest = entries.length - shown.length;
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final entry in shown)
                    SizedBox(
                      width: cardWidth,
                      height: cardWidth / 2.3,
                      child: _card(entry),
                    ),
                ],
              ),
              if (rest > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Center(
                    child: TextButton(
                      key: const ValueKey('plugin-market-more'),
                      onPressed: () => setState(() => _pageSize += _pageStep),
                      child: Text(
                        '显示更多（还有 $rest 个）',
                        style: TextStyle(fontSize: 11.5, color: moyiMutedNow),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 游戏商城式绿色「新」标签：绿底白字小角标，近期更新/可更新
  /// 的条目才挂（判定见 marketIsNew）。
  Widget _newBadge() {
    return Container(
      key: const ValueKey('plugin-market-new-badge'),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: const Color(0xFF16A34A),
        borderRadius: BorderRadius.circular(3),
      ),
      child: const Text(
        '新',
        style: TextStyle(
          fontSize: 9,
          height: 1.1,
          color: Colors.white,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _card(MarketPluginEntry entry) {
    final installed = _isInstalled(entry);
    final hasUpdate = marketHasUpdate(entry, _installed[entry.pluginId]);
    final isNew = marketIsNew(
      entry,
      installedVersion: _installed[entry.pluginId],
    );
    final supported = entry.unsupportedReason.isEmpty;
    final busy = _busyId == entry.pluginId;
    // 卡片是窄格子：字号、按钮、行高一起收，系统大字号也做上限，
    // 免得按钮被挤到卡片外（2026-12-15 用户反馈「安装按钮溢出错位」）。
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.1,
      child: Container(
        padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
        decoration: BoxDecoration(
          color: moyiDarkCardFill,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: moyiDarkCardBorder),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: moyiInkNow,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
                    ),
                  ),
                ),
                if (isNew) ...[const SizedBox(width: 4), _newBadge()],
                if (entry.category.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Text(
                    entry.category,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 9, color: moyiMutedNow),
                  ),
                ],
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'v${entry.version}'
                    '${entry.stations > 1 ? ' · ${entry.stations} 站' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 9.5,
                      color: moyiMutedNow,
                      height: 1.1,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                if (busy)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if (supported &&
                    installed &&
                    marketOpenActionFor(entry) != MarketOpenAction.none)
                  // 新增模块（DS 二进制/vpm 音乐）已装后卡片摆双钮：
                  // 打开（有更新时先更新）+ 卸载。此前单钮只显「打开」，
                  // 卸载被顶掉、只能去已安装展开列表里找（2026-12-23
                  // 用户截图问「新增的模块不支持卸载吗」），后端卸载
                  // 本就齐全（停后端/关模块+删落盘+摘账），只缺入口。
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      XpSilverButton(
                        label: hasUpdate ? '更新' : '打开',
                        width: 46,
                        height: 24,
                        fontSize: 11,
                        enabled: !_bulkBusy,
                        onTap: hasUpdate
                            ? () => unawaited(_install(entry))
                            : () => unawaited(_openEntry(entry)),
                      ),
                      const SizedBox(width: 4),
                      XpSilverButton(
                        label: '卸载',
                        width: 46,
                        height: 24,
                        fontSize: 11,
                        enabled: !_bulkBusy,
                        onTap: () => unawaited(_uninstall(entry)),
                      ),
                    ],
                  )
                else
                  XpSilverButton(
                    label: !supported
                        ? '不支持'
                        : hasUpdate
                        ? '更新'
                        : installed
                        ? '卸载'
                        : '安装',
                    width: 52,
                    height: 24,
                    fontSize: 11,
                    // 一键安装正在后台跑：单卡的装/卸先置灰，别两个装包
                    // 抢同一个解压目录（批量装完立刻恢复）。
                    enabled: !_bulkBusy,
                    onTap: !supported
                        ? () => _showUnsupported(entry)
                        : hasUpdate
                        ? () => unawaited(_install(entry))
                        : installed
                        ? () => unawaited(_uninstall(entry))
                        : () => unawaited(_install(entry)),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 卡片/已装列表打开统一分发（2026-12-24 审计定根：
  /// ds-server 误走 vpm；apk/runtime/engine 没打开钮）。
  Future<void> _openEntry(MarketPluginEntry entry) async {
    switch (marketOpenActionFor(entry)) {
      case MarketOpenAction.vpm:
        await _openVpmModule(entry);
      case MarketOpenAction.dsPlugin:
        await _openDsPlugin(entry);
      case MarketOpenAction.apk:
        final ok = await AppUpdateBridge.instance.launchPackage(entry.pkg);
        if (!mounted) return;
        if (!ok) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                entry.pkg.isEmpty
                    ? '这个应用条目没带包名，调不起来'
                    : '「${entry.name}」还没装到系统里，点安装装完再打开',
              ),
            ),
          );
        }
      case MarketOpenAction.info:
        await _showRuntimeEngineInfo(entry);
      case MarketOpenAction.none:
        break;
    }
  }

  Future<void> _showRuntimeEngineInfo(MarketPluginEntry entry) async {
    var message = entry.desc;
    if (entry.isDsEngine) {
      final info = (await SystemEngineStore.instance
          .installed())[entry.pluginId.split('.').last];
      message = info?.honestNote ?? '引擎还没装好，重新安装后再看';
    } else if (entry.isDsRuntime) {
      final id = entry.pluginId.split('.').last;
      message = id == 'proot'
          ? 'proot 运行时已装（libtalloc.so.2 链接名、'
                'LD_LIBRARY_PATH、PROOT_LOADER 已修）；'
                '本壳暂无 Linux 沙盒界面，此运行时未适配打开，不假报能用'
          : id == 'python'
          ? 'python 运行时已装：musl 加载器 + pyRuntime.pythonBin '
                '口径，python 服务包可直接引用'
          : '运行时已装，服务包打开时自动引用；缺失时打开服务会自动补装';
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _XpConfirmDialog(
        title: entry.name,
        message: message,
        confirmText: '知道了',
        hideCancel: true,
      ),
    );
  }

  Future<void> _openVpmModule(MarketPluginEntry entry) async {
    final moduleId = await _store.vpmModuleIdFor(entry);
    if (!mounted) return;
    if (moduleId == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('模块还没装好，重新安装后再打开')));
      return;
    }
    // 所有 vpm 模块不跳转页面（用户 2026-12-23 21:15 令）：
    // 市场点打开切到首页顶部音乐页签内嵌展开，相当于页签。
    MusicMiniPlayerController.instance.requestInlineTab(moduleId, entry.name);
  }

  Future<void> _openDsPlugin(MarketPluginEntry entry) async {
    final moduleId = await _store.dsModuleIdFor(entry) ?? entry.dsId;
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DsPluginPage(
          pluginId: moduleId,
          title: entry.name,
          isServer: entry.isDsServer,
        ),
      ),
    );
  }

  void _showUnsupported(MarketPluginEntry entry) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => _XpConfirmDialog(
          title: '这个装不了',
          message: entry.unsupportedReason,
          confirmText: '知道了',
          hideCancel: true,
        ),
      ),
    );
  }

  Widget _installedBlock(List<MarketPluginEntry> installedEntries) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _expandedInstalled = !_expandedInstalled),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 12, 8),
            child: Row(
              children: [
                Text(
                  '已安装 ${installedEntries.length}',
                  style: TextStyle(fontSize: 12, color: moyiMutedNow),
                ),
                const Spacer(),
                Icon(
                  _expandedInstalled ? Icons.expand_less : Icons.expand_more,
                  size: 18,
                  color: moyiMutedNow,
                ),
              ],
            ),
          ),
        ),
        if (_expandedInstalled)
          ...installedEntries
              .take(30)
              .map(
                (entry) => Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 12, 6),
                  child: Row(
                    children: [
                      if (marketIsNew(
                        entry,
                        installedVersion: _installed[entry.pluginId],
                      )) ...[
                        _newBadge(),
                        const SizedBox(width: 5),
                      ],
                      Expanded(
                        child: Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: moyiMutedNow),
                        ),
                      ),
                      Text(
                        marketHasUpdate(entry, _installed[entry.pluginId])
                            ? 'v${_installed[entry.pluginId]} → v${entry.version}'
                            : 'v${_installed[entry.pluginId] ?? entry.version}',
                        style: TextStyle(
                          fontSize: 10,
                          color:
                              marketHasUpdate(entry, _installed[entry.pluginId])
                              ? const Color(0xFF22C55E)
                              : moyiMutedNow,
                        ),
                      ),
                      if (marketHasUpdate(
                        entry,
                        _installed[entry.pluginId],
                      )) ...[
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: _busyId.isEmpty
                              ? () => unawaited(_install(entry))
                              : null,
                          child: const Text(
                            '更新',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFF22C55E),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                      if (marketOpenActionFor(entry) !=
                          MarketOpenAction.none) ...[
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: () => unawaited(_openEntry(entry)),
                          child: const Text(
                            '打开',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFF22C55E),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 8),
                      GestureDetector(
                        onTap: _busyId.isEmpty
                            ? () => unawaited(_uninstall(entry))
                            : null,
                        child: Text(
                          '卸载',
                          style: TextStyle(fontSize: 11, color: moyiMutedNow),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
        const SizedBox(height: 4),
      ],
    );
  }

  /// 市场「+」导入：订阅链接或本地 .vpm 模块文件二选一
  /// （2026-12-23 用户令「要支持导入格式vpm文件」）。本地路
  /// 选文件按内容验包装进 VpmModuleStore，装完底栏多媒体组
  /// 出模块钮、市场已装列表可打开/卸载；.vpm 不在安卓 MIME
  /// 表里，选择器须带 octet-stream/zip 才选得中。
  Future<void> _installFromLink() async {
    final route = await showDialog<String>(
      context: context,
      builder: (dialogContext) => XpDialogHost(
        child: XpWindowFrame(
          maxWidth: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const XpTitleBar(title: '导入插件'),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    XpSilverButton(
                      label: '本地导入 .vpm 模块文件',
                      width: 280,
                      onTap: () => Navigator.of(dialogContext).pop('vpm'),
                    ),
                    const SizedBox(height: 10),
                    XpSilverButton(
                      label: '粘贴订阅 / 插件链接导入',
                      width: 280,
                      onTap: () => Navigator.of(dialogContext).pop('link'),
                    ),
                    const SizedBox(height: 10),
                    XpSilverButton(
                      label: '取消',
                      width: 280,
                      onTap: () => Navigator.of(dialogContext).pop(),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || route == null) return;
    if (route == 'vpm') {
      await _importLocalVpm();
      return;
    }
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _XpInputDialog(controller: controller),
    );
    controller.dispose();
    final text = url?.trim() ?? '';
    if (text.isEmpty || !mounted) return;
    final outcome = await _store.installFromText(text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(outcome.message),
        duration: const Duration(seconds: 3),
      ),
    );
    if (outcome.ok) await _load();
  }

  Future<void> _importLocalVpm() async {
    List<PickedTextFile> picked;
    try {
      picked = await pickTextFiles(
        label: 'vpm 模块文件',
        // .bin：电报常把 .vpm 改名成 .bin，按内容验包。
        extensions: const ['vpm', 'zip', 'bin'],
        mimeTypes: kLocalImportMimeTypes,
      );
    } catch (e) {
      if (mounted) _toast('选文件失败：$e');
      return;
    }
    if (picked.isEmpty || !mounted) return;
    var ok = 0;
    final failures = <String>[];
    for (final file in picked) {
      try {
        if (file.bytes == null) {
          throw StateError(file.error ?? '读取文件失败');
        }
        if (!looksLikeVpm(file.bytes!)) {
          throw const FormatException(
            '不是 .vpm 模块包（缺 manifest.json 或 classes.dex）',
          );
        }
        final info = await VpmModuleStore.instance.installBytes(file.bytes!);
        ok++;
        failures.add('已导入模块「${info.name}」v${info.version}');
      } catch (e) {
        failures.add('${file.name} 导入失败：$e');
      }
    }
    if (!mounted) return;
    _toast(failures.join('；'));
    if (ok > 0) await _load();
  }
}

/// XP 皮确认框（本文件内用，避免和全局弹窗样式打架）。
class _XpConfirmDialog extends StatelessWidget {
  const _XpConfirmDialog({
    required this.title,
    required this.message,
    required this.confirmText,
    this.hideCancel = false,
    this.cancelText = '取消',
  });

  final String title;
  final String message;
  final String confirmText;
  final bool hideCancel;
  final String cancelText;

  @override
  Widget build(BuildContext context) {
    return XpDialogHost(
      child: XpWindowFrame(
        maxWidth: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            XpTitleBar(title: title),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
              child: Text(
                message,
                style: TextStyle(fontSize: 13, color: XpPalette.ink),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (!hideCancel) ...[
                    XpSilverButton(
                      label: cancelText,
                      width: 118,
                      onTap: () => Navigator.of(context).pop(false),
                    ),
                    const SizedBox(width: 8),
                  ],
                  XpSilverButton(
                    label: confirmText,
                    width: 84,
                    onTap: () => Navigator.of(context).pop(true),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// XP 皮输入框（加链接用）。
class _XpInputDialog extends StatelessWidget {
  const _XpInputDialog({
    required this.controller,
    this.title = '从链接装插件',
    this.hint = '粘贴插件包或订阅链接',
    this.confirmText = '确定',
  });

  final TextEditingController controller;
  final String title;
  final String hint;
  final String confirmText;

  @override
  Widget build(BuildContext context) {
    return XpDialogHost(
      child: XpWindowFrame(
        maxWidth: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            XpTitleBar(title: title),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
              child: TextField(
                controller: controller,
                autofocus: true,
                style: TextStyle(fontSize: 13, color: XpPalette.ink),
                decoration: InputDecoration(hintText: hint, isDense: true),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  XpSilverButton(
                    label: '取消',
                    width: 84,
                    onTap: () => Navigator.of(context).pop(),
                  ),
                  const SizedBox(width: 8),
                  XpSilverButton(
                    label: confirmText,
                    width: 84,
                    onTap: () => Navigator.of(context).pop(controller.text),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一键安装的结果（2026-12-08 用户令「安装完再弹窗」）。
class MarketBulkInstallSummary {
  const MarketBulkInstallSummary({
    required this.ok,
    required this.failed,
    this.failedReasons = const <String>[],
    this.addedSites = 0,
  });

  final int ok;
  final List<String> failed;

  /// 与 [failed] 同序的失败真实原因（弹窗明示，不许只报名字）。
  final List<String> failedReasons;
  final int addedSites;
}

/// 一键安装装完之后的结果窗：不挡装的过程，只在结束时说清结果。
///
/// 有失败项时给一颗「重试没装上的」，点了原地再跑一遍那几项；
/// 全部成功就只剩「知道了」。样式与其他 XP 弹窗同一套（[XpWindowFrame]）。
class MarketBulkInstallResultDialog extends StatelessWidget {
  const MarketBulkInstallResultDialog({required this.summary});

  final MarketBulkInstallSummary summary;

  @override
  Widget build(BuildContext context) {
    final failed = summary.failed;
    final allOk = failed.isEmpty;
    final lines = <String>[
      '装好 ${summary.ok} 个插件',
      if (summary.addedSites > 0) '新增 ${summary.addedSites} 个内置站点',
      if (!allOk) '没装上 ${failed.length} 个',
    ];
    return XpDialogHost(
      child: XpWindowFrame(
        maxWidth: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            XpTitleBar(title: allOk ? '安装完成' : '安装完成（有失败）'),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(
                    width: 40,
                    height: 40,
                    child: CustomPaint(painter: XpFileIconPainter()),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final line in lines)
                          Text(
                            line,
                            style: TextStyle(
                              fontSize: 13,
                              color: XpPalette.ink,
                            ),
                          ),
                        if (allOk) ...[
                          const SizedBox(height: 6),
                          Text(
                            '站点已经在站点列表里了，去影视区看看。',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: XpPalette.inkSecondary,
                            ),
                          ),
                        ],
                        if (!allOk) ...[
                          const SizedBox(height: 6),
                          for (var i = 0; i < failed.length && i < 6; i++)
                            Text(
                              '没装上：${failed[i]}'
                              '${i < summary.failedReasons.length && summary.failedReasons[i].trim().isNotEmpty ? '（${summary.failedReasons[i]}）' : ''}',
                              key: i == 0
                                  ? const Key('mine-market-install-all-failed')
                                  : null,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: XpPalette.inkSecondary,
                              ),
                            ),
                          if (failed.length > 6)
                            Text(
                              '等 ${failed.length} 个没装上',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: XpPalette.inkSecondary,
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (!allOk) ...[
                    XpSilverButton(
                      label: '重试没装上的',
                      width: 118,
                      onTap: () => Navigator.of(context).pop(true),
                    ),
                    const SizedBox(width: 8),
                  ],
                  XpSilverButton(
                    label: '知道了',
                    width: 84,
                    onTap: () => Navigator.of(context).pop(false),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
