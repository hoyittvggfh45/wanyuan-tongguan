import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../actress/whos_crawl_service.dart';
import '../../actress/whos_crawl_settings.dart';
import '../../actress/whos_parse.dart' show WhosActressEntry;
import '../../pages/video_page.dart' show visibleVideoZoneSites;
import '../../services/crawler_tool_runtime.dart';
import '../../services/engine_site_content.dart'
    show parseTvboxCategories, parseTvboxItems;
import '../../services/file_text_picker.dart';
import '../../services/fxp/plugin_market_store.dart';
import '../../services/generic_script_plan.dart';
import '../../services/py_bridge.dart';
import '../../services/source_registry.dart';
import 'xp_import_progress_dialog.dart';
import 'xp_window_kit.dart';

/// 站点登记类型 → 爬取引擎口径（2026-12-04 补令）：py
/// 登记走 Python 蜘蛛、jar 登记走 Java 蜘蛛、其余有统一
/// 客户端可调用面的登记走蜘蛛层；没有可调用面的登记
/// （drpy JS 站运行时未接入、本地 HTML 站等）如实标
/// unsupported，爬取时中文拦下，不许裸抓冒充。
String whosCrawlEngineOfKind(SourceKind? kind) => switch (kind) {
  SourceKind.pyImport => WhosCrawlEngine.python,
  SourceKind.jarImport => WhosCrawlEngine.java,
  SourceKind.customMaccms ||
  SourceKind.jsImport ||
  SourceKind.xbpqImport ||
  SourceKind.legadoImport ||
  SourceKind.idjPlugin ||
  SourceKind.wasmPlugin ||
  SourceKind.hopePlugin ||
  SourceKind.cloudDrive ||
  SourceKind.remoteJson => WhosCrawlEngine.spider,
  _ => WhosCrawlEngine.unsupported,
};

/// 爬取目标站清单的缺省装配（生产）：影视站点列表里现在
/// 有几个站、筛选框里就列几个——whos 本站打头，其余按
/// [visibleVideoZoneSites] 的现行可见表组装，站根取该站
/// 登记地址里的第一个 http(s) 地址（镜像站多地址时取
/// 首个）；登记里拿不到地址的站 baseUrl 为空，引擎回落
/// whos 本站根。每项按登记类型带引擎口径（见
/// [whosCrawlEngineOfKind]）。读登记失败时只剩 whos
/// 本站一项，不挡窗。
Future<List<WhosCrawlTargetSite>> loadDefaultWhosCrawlTargetSites() async {
  final sites = <WhosCrawlTargetSite>[
    WhosCrawlTargetSite.whosDefault,
    WhosCrawlTargetSite.yk8Default,
  ];
  try {
    final registry = SourceRegistry.instance;
    await registry.load();
    final byId = {for (final e in registry.custom) e.id: e};
    for (final site in visibleVideoZoneSites(registry.custom)) {
      if (site.id == WhosCrawlTargetSite.whosDefault.id ||
          site.id == WhosCrawlTargetSite.yk8Default.id) {
        continue;
      }
      var base = '';
      // 平行登记行归位（2026-12-18 用户截图 17RIP 被判无
      // 引擎）：可见表是裸 id、真登记在 seed_/jar: 平行行，
      // 只按裸 id 查登记查不到就误判 unsupported。先认
      // backing 行（与取客户端同一口径），再退裸行。
      final entry = registry.backingEntryForDramaSite(site.id) ?? byId[site.id];
      final address = entry?.address ?? '';
      for (final part in address.split(RegExp(r'[;；,\s]+'))) {
        final candidate = part.trim();
        if (candidate.startsWith('http://') ||
            candidate.startsWith('https://')) {
          base = candidate;
          break;
        }
      }
      sites.add(
        WhosCrawlTargetSite(
          id: site.id,
          name: site.name,
          baseUrl: base,
          engine: whosCrawlEngineOfKind(entry?.kind),
        ),
      );
    }
  } catch (_) {
    // 登记读不出来就只给 whos 本站，窗口照常能开能爬。
  }
  return sites;
}

/// 一键爬取窗口的显隐/最小化状态（进程级单例）：窗口只是
/// 服务的脸——关窗、最小化都不碰任务本体（任务在
/// [WhosCrawlService] 里跑，与弹窗生命周期脱钩，照导入流
/// 2026-12-02 定版口径）。
class WhosCrawlWindowController {
  WhosCrawlWindowController._();

  static final WhosCrawlWindowController instance =
      WhosCrawlWindowController._();

  final ValueNotifier<bool> visible = ValueNotifier(false);
  final ValueNotifier<bool> minimized = ValueNotifier(false);

  void show() {
    minimized.value = false;
    visible.value = true;
  }

  void hide() {
    visible.value = false;
    minimized.value = false;
  }

  void minimize() {
    if (visible.value) minimized.value = true;
  }

  void restore() {
    minimized.value = false;
  }
}

/// 窗口宿主：挂在女优库页 body 的 Stack 顶层。不可见时零占位；
/// 最小化时只剩右下角悬浮小条（点开还原）；展开时是居中
/// XP 窗口（上方设置区＋下方日志框，同一窗口上下两区——
/// 2026-12-03 布局定版，先前「选择面/进度面互切」口径作废）。
class WhosCrawlWindowHost extends StatelessWidget {
  const WhosCrawlWindowHost({super.key, this.service, this.targetSitesLoader});

  /// 测试注入用；缺省走进程级单例服务。
  final WhosCrawlService? service;

  /// 目标站点清单装配（测试注入用）；缺省走
  /// [loadDefaultWhosCrawlTargetSites]（影视站点列表现行表）。
  final Future<List<WhosCrawlTargetSite>> Function()? targetSitesLoader;

  WhosCrawlService get _service => service ?? WhosCrawlService.instance;

  @override
  Widget build(BuildContext context) {
    final controller = WhosCrawlWindowController.instance;
    return ValueListenableBuilder<bool>(
      valueListenable: controller.visible,
      builder: (context, visible, _) {
        if (!visible) return const SizedBox.shrink();
        return ValueListenableBuilder<bool>(
          valueListenable: controller.minimized,
          builder: (context, minimized, _) {
            if (minimized) return _buildMiniBar(context);
            return Positioned.fill(
              child: Container(
                color: const Color(0x55000000),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 20,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height * 0.92,
                    ),
                    child: XpSurfaceScope(
                      darkSurface: false,
                      child: _WhosCrawlWindow(
                        service: _service,
                        targetSitesLoader: targetSitesLoader,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildMiniBar(BuildContext context) {
    final controller = WhosCrawlWindowController.instance;
    return Positioned(
      right: 12,
      bottom: 12,
      child: ValueListenableBuilder<WhosCrawlState>(
        valueListenable: _service.state,
        builder: (context, state, _) {
          final pct = state.runFraction == null
              ? ''
              : ' ${(state.runFraction! * 100).toStringAsFixed(0)}%';
          final label = state.running
              ? '爬取中$pct'
              : state.runState == WhosCrawlRunState.completed
              ? '爬取完成'
              : '爬取已停';
          return GestureDetector(
            key: const ValueKey('whos-mini-bar'),
            onTap: controller.restore,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                gradient: XpPalette.titleGradient,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: XpPalette.frameBlue, width: 1.5),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x55000000),
                    blurRadius: 10,
                    offset: Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.cloud_download_outlined,
                    size: 16,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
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

class _WhosCrawlWindow extends StatefulWidget {
  const _WhosCrawlWindow({required this.service, this.targetSitesLoader});

  final WhosCrawlService service;
  final Future<List<WhosCrawlTargetSite>> Function()? targetSitesLoader;

  @override
  State<_WhosCrawlWindow> createState() => _WhosCrawlWindowState();
}

class _WhosCrawlWindowState extends State<_WhosCrawlWindow> {
  WhosCrawlService get _service => widget.service;

  WhosCrawlSettings _settings = WhosCrawlSettings();
  bool _loaded = false;
  String _saveDir = '';
  List<WhosActressEntry> _roster = const [];
  List<WhosCrawlTargetSite> _targetSites = const [
    WhosCrawlTargetSite.whosDefault,
  ];
  String? _notice;

  final _actressCtrl = TextEditingController();
  final _videoStartCtrl = TextEditingController();
  final _videoCountCtrl = TextEditingController();
  final _framesStartCtrl = TextEditingController();
  final _framesCountCtrl = TextEditingController();
  final _topicsStartCtrl = TextEditingController();
  final _topicsCountCtrl = TextEditingController();
  final _actressLimitCtrl = TextEditingController();
  final _fullActressLimitCtrl = TextEditingController();
  final _threadsCtrl = TextEditingController();
  final _toolCmdCtrl = TextEditingController();
  Set<String> _installedTools = const {};
  bool _toolRunning = false;
  bool _importRunning = false;
  String _lastScriptName = '';
  String _lastScriptSource = '';
  GenericScriptPlan? _lastScriptPlan;
  int _scriptPages = 1;
  bool _scriptStopRequested = false;
  final _logScroll = ScrollController();
  final _watch = Stopwatch();
  Timer? _ticker;
  int _lastLogCount = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _service.logLines.addListener(_onLogChanged);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _watch.isRunning) setState(() {});
    });
  }

  @override
  void dispose() {
    _service.logLines.removeListener(_onLogChanged);
    _ticker?.cancel();
    for (final c in [
      _actressCtrl,
      _videoStartCtrl,
      _videoCountCtrl,
      _framesStartCtrl,
      _framesCountCtrl,
      _topicsStartCtrl,
      _topicsCountCtrl,
      _actressLimitCtrl,
      _fullActressLimitCtrl,
      _threadsCtrl,
      _toolCmdCtrl,
    ]) {
      c.dispose();
    }
    _logScroll.dispose();
    super.dispose();
  }

  void _onLogChanged() {
    final count = _service.logLines.value.length;
    if (count == _lastLogCount) return;
    _lastLogCount = count;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logScroll.hasClients) {
        _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _load() async {
    await _service.ensureInitialized();
    final settings = await WhosCrawlSettings.load();
    final dir = await WhosSavePath.resolveDir();
    final roster = await _service.loadRoster();
    var targetSites = const <WhosCrawlTargetSite>[
      WhosCrawlTargetSite.whosDefault,
    ];
    try {
      final loaded =
          await (widget.targetSitesLoader ?? loadDefaultWhosCrawlTargetSites)();
      if (loaded.isNotEmpty) targetSites = loaded;
    } catch (_) {
      // 站点清单读不出来就只剩 whos 本站一项。
    }
    var installedTools = const <String>{};
    try {
      installedTools = await CrawlerToolRuntime().installedTools();
    } catch (_) {
      // 工具目录读不出来按没装显示，不挡窗。
    }
    if (!mounted) return;
    _installedTools = installedTools;
    setState(() {
      _settings = settings;
      _saveDir = dir;
      _roster = roster;
      _targetSites = targetSites;
      _loaded = true;
      _actressCtrl.text = settings.actressName;
      _videoStartCtrl.text = '${settings.videoStartPage}';
      _videoCountCtrl.text = settings.videoPageLimit == null
          ? ''
          : '${settings.videoPageLimit}';
      _framesStartCtrl.text = '${settings.framesStartPage}';
      _framesCountCtrl.text = settings.framesPageLimit == null
          ? ''
          : '${settings.framesPageLimit}';
      _topicsStartCtrl.text = '${settings.topicsStartPage}';
      _topicsCountCtrl.text = settings.topicsPageLimit == null
          ? ''
          : '${settings.topicsPageLimit}';
      _actressLimitCtrl.text = settings.actressPageLimit == null
          ? ''
          : '${settings.actressPageLimit}';
      _fullActressLimitCtrl.text = settings.fullActressPageLimit == null
          ? ''
          : '${settings.fullActressPageLimit}';
      _threadsCtrl.text = '${settings.threadCount}';
    });
  }

  int? _intOf(TextEditingController c) {
    final v = int.tryParse(c.text.trim());
    return (v == null || v <= 0) ? null : v;
  }

  int _startOf(TextEditingController c) => _intOf(c) ?? 1;

  /// 当前选中的目标站（设置里存的 id 已不在清单里——站被
  /// 删了——就回落清单第一项，不许下拉框对不上值崩掉）。
  WhosCrawlTargetSite get _selectedTarget {
    for (final site in _targetSites) {
      if (site.id == _settings.targetSiteId) return site;
    }
    return _targetSites.first;
  }

  WhosCrawlSettings _collect() {
    final s = _settings;
    final target = _selectedTarget;
    s.targetSiteId = target.id;
    s.targetSiteName = target.name;
    s.targetEngine = target.engine;
    // 站没登记网址：落字成 whos 本站根，设置里记的就是
    // 实际要爬的根，别留空让引擎猜。
    s.targetBaseUrl = target.baseUrl.isEmpty
        ? whosDefaultBaseUrl
        : target.baseUrl;
    s.actressName = _actressCtrl.text.trim();
    s.videoStartPage = _startOf(_videoStartCtrl);
    s.videoPageLimit = _intOf(_videoCountCtrl);
    s.framesStartPage = _startOf(_framesStartCtrl);
    s.framesPageLimit = _intOf(_framesCountCtrl);
    s.topicsStartPage = _startOf(_topicsStartCtrl);
    s.topicsPageLimit = _intOf(_topicsCountCtrl);
    s.actressPageLimit = _intOf(_actressLimitCtrl);
    s.fullActressPageLimit = _intOf(_fullActressLimitCtrl);
    s.threadCount = (_intOf(_threadsCtrl) ?? 3).clamp(1, 10);
    return s;
  }

  Future<void> _pickSaveDir() async {
    try {
      final picked = await getDirectoryPath(
        initialDirectory: _saveDir.isEmpty ? null : _saveDir,
        confirmButtonText: '就存这里',
      );
      if (picked == null || picked.isEmpty) return;
      await WhosSavePath.storeDir(picked);
      if (!mounted) return;
      setState(() {
        _saveDir = picked;
        _notice = '保存路径已改：$picked';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _notice = '选文件夹失败：${e.toString().split('\n').first}');
    }
  }

  Future<void> _start() async {
    final settings = _collect();
    _watch
      ..reset()
      ..start();
    await _service.start(settings);
    _watch.stop();
    if (mounted) setState(() {});
  }

  Future<void> _confirmClearWork() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清空断点？'),
        content: const Text('已爬到的页和条目记录会清掉，下次从头爬。已经并进库里的数据不动。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('不清空'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok == true) await _service.clearWork();
  }

  @override
  Widget build(BuildContext context) {
    final controller = WhosCrawlWindowController.instance;
    return XpWindowFrame(
      maxWidth: 560,
      child: ValueListenableBuilder<WhosCrawlState>(
        valueListenable: _service.state,
        builder: (context, state, _) {
          final running = state.running;
          if (running && !_watch.isRunning) _watch.start();
          if (!running && _watch.isRunning) _watch.stop();
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              XpTitleBar(
                title: '一键爬取（whos / 8k影库）',
                onMinimize: controller.minimize,
                onClose: controller.hide,
                minimizeButtonKey: const ValueKey('whos-minimize'),
                closeButtonKey: const ValueKey('whos-close'),
              ),
              // 按钮行固定在标题栏正下方（窗口顶部）、不进滚动区：
              // 设置再长、窗再矮，「开始爬取」也常驻可见可点。
              // （真机四报件一先修成固定底栏，2026-12-04 用户
              // 亲口纠正：启动要固定到上面——以此为准。）
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                child: _buildButtons(state),
              ),
              // 进度区同样固定在按钮行下方、不进滚动区（用户
              // 2026-12-05 实报：旧布局把进度与日志排在长长的
              // 设置表单下面，爬起来全被挤出可视区看不见）。
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                child: _buildProgressZone(state),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 爬取中设置本来就锁定不可改：整块表单收起
                      // 成一行摘要，把可视区让给日志；停下后表单
                      // 原样回来（输入框控制器都在状态里、值不丢）。
                      if (running)
                        _buildRunningSummary()
                      else
                        _buildSettingsZone(running),
                      _buildScriptActions(),
                      const SizedBox(height: 10),
                      _buildToolTerminal(),
                      const SizedBox(height: 10),
                      _buildLogBox(height: running ? 250 : 170),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  // ---------------------------------------------------------------------
  // 上半部：设置区（爬取进行中置灰锁住，停下/取消后解锁）
  // ---------------------------------------------------------------------

  Widget _buildSettingsZone(bool running) {
    return Opacity(
      opacity: running ? 0.55 : 1,
      child: AbsorbPointer(
        absorbing: running,
        child: XpInsetPanel(
          child: !_loaded
              ? const Text('正在读上次的设置…')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildTargetSiteRow(),
                    const SizedBox(height: 10),
                    if (_selectedTarget.engine == WhosCrawlEngine.yk8)
                      _buildYk8ScopeChecks()
                    else ...[
                      const Text(
                        '爬取模式',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          _modeChip(WhosCrawlMode.full, '整站全量'),
                          _modeChip(WhosCrawlMode.category, '按分类'),
                          _modeChip(WhosCrawlMode.actress, '按女优'),
                        ],
                      ),
                      if (_settings.mode == WhosCrawlMode.category)
                        _buildCategoryChecks(),
                      if (_settings.mode == WhosCrawlMode.actress)
                        _buildActressPicker(),
                      const SizedBox(height: 10),
                      _buildPageFields(),
                    ],
                    const SizedBox(height: 10),
                    _buildSavePathRow(),
                  ],
                ),
        ),
      ),
    );
  }

  /// 站点筛选框（用户令：在「爬取模式」前面）：对接影视
  /// 站点列表——列表里有几个站就列几个，选中哪个站就以
  /// 该站为爬取目标（引擎目标站参数在开始时随设置带下）。
  Widget _buildTargetSiteRow() {
    final selected = _selectedTarget;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text(
          '目标站点',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
        ),
        const SizedBox(height: 6),
        DropdownButton<String>(
          key: const ValueKey('whos-target-site'),
          value: selected.id,
          isExpanded: true,
          items: [
            for (final site in _targetSites)
              DropdownMenuItem(
                value: site.id,
                child: Text(site.name, style: const TextStyle(fontSize: 13)),
              ),
          ],
          onChanged: (id) {
            if (id == null) return;
            setState(() {
              for (final site in _targetSites) {
                if (site.id == id) {
                  _settings.targetSiteId = site.id;
                  _settings.targetSiteName = site.name;
                  _settings.targetBaseUrl = site.baseUrl;
                  _settings.targetEngine = site.engine;
                }
              }
            });
          },
        ),
        // 引擎口径如实标在站名下面：这个站爬取时走哪台
        // 引擎，用户点开始前就看得见（补令口径）。
        Text(
          selected.engine == WhosCrawlEngine.unsupported
              ? '这个站的登记类型在本机还没有可调用的爬虫引擎，点开始会被拦下并说明原因。'
              : '这个站走${WhosCrawlEngine.labelOf(selected.engine)}取数。',
          style: const TextStyle(fontSize: 12, color: Color(0xFF666666)),
        ),
        if (selected.engine == WhosCrawlEngine.dedicated &&
            selected.baseUrl.isEmpty)
          const Text(
            '这个站没登记网址，爬取时按 whos.tv 的地址走。',
            style: TextStyle(fontSize: 12, color: Color(0xFF666666)),
          ),
      ],
    );
  }

  Widget _modeChip(WhosCrawlMode mode, String label) {
    final selected = _settings.mode == mode;
    return GestureDetector(
      key: ValueKey('whos-mode-${mode.name}'),
      onTap: () => setState(() {
        _settings.mode = mode;
      }),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF2F6DB3) : Colors.white,
          borderRadius: BorderRadius.circular(3),
          border: Border.all(color: XpPalette.buttonBorder),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            color: selected ? Colors.white : Colors.black,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  Widget _checkRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged, {
    Key? key,
  }) {
    return GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onTap: () => onChanged(!value),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Checkbox(
            value: value,
            onChanged: (v) => onChanged(v ?? false),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          Text(label, style: const TextStyle(fontSize: 13)),
        ],
      ),
    );
  }

  /// 8k影库范围勾选：整站四面。不能爬的分类入口壳里
  /// 剔除、这里根本不列，用户勾不到。
  Widget _buildYk8ScopeChecks() {
    final s = _settings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text(
          '爬取范围（8k影库整站）',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 4,
          runSpacing: 2,
          children: [
            _checkRow('女优（索引＋作品列表）', s.ykActresses, (v) {
              setState(() => _settings.ykActresses = v);
            }, key: const ValueKey('yk8-scope-actresses')),
            _checkRow('片商（索引＋作品列表）', s.ykStudios, (v) {
              setState(() => _settings.ykStudios = v);
            }, key: const ValueKey('yk8-scope-studios')),
            _checkRow('分类（清单＋列表打标签）', s.ykCategories, (v) {
              setState(() => _settings.ykCategories = v);
            }, key: const ValueKey('yk8-scope-categories')),
            _checkRow('详情＋播放链接', s.ykDetailPlay, (v) {
              setState(() => _settings.ykDetailPlay = v);
            }, key: const ValueKey('yk8-scope-detail')),
          ],
        ),
        const Text(
          '不能爬的分类入口已剔除，不会出现在可勾范围里。'
          '这个站走翻墙线，没开梯子会中文提示并保留断点。'
          '爬到的数据并入导入区数据库合并关联、新增播放链接线路'
          '（每 20 部检查点落库）；没导入库时先存 8k影库女优库.db。',
          style: TextStyle(fontSize: 12, color: Color(0xFF666666)),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Text('并发线程', style: TextStyle(fontSize: 13)),
            const SizedBox(width: 8),
            SizedBox(
              width: 76,
              child: _textField(
                _threadsCtrl,
                '3',
                numeric: true,
                key: const ValueKey('whos-threads'),
              ),
            ),
            const SizedBox(width: 8),
            const Text(
              '（1–10，同时取页的路数）',
              style: TextStyle(fontSize: 12, color: Color(0xFF666666)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildCategoryChecks() {
    final s = _settings;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _checkRow('影片库（视频列表＋详情补全）', s.catVideoLibrary, (v) {
            setState(() {
              _settings.catVideoLibrary = v;
            });
          }, key: const ValueKey('whos-cat-videos')),
          const SizedBox(height: 4),
          const Text('专题分类', style: TextStyle(fontSize: 12)),
          Wrap(
            spacing: 4,
            children: [
              for (final cat in whosTopicCats)
                _checkRow(cat.label, s.catTopicCats.contains(cat.slug), (v) {
                  setState(() {
                    v
                        ? s.catTopicCats.add(cat.slug)
                        : s.catTopicCats.remove(cat.slug);
                  });
                }),
            ],
          ),
          const Text('帧探索维度', style: TextStyle(fontSize: 12)),
          Wrap(
            spacing: 4,
            children: [
              for (final dim in whosFrameDims)
                _checkRow(dim.label, s.catFrameDims.contains(dim.slug), (v) {
                  setState(() {
                    v
                        ? s.catFrameDims.add(dim.slug)
                        : s.catFrameDims.remove(dim.slug);
                  });
                }),
            ],
          ),
          const Text('排行榜', style: TextStyle(fontSize: 12)),
          Wrap(
            spacing: 4,
            children: [
              for (final sub in whosRankingSubs)
                _checkRow(sub.label, s.catRankingSubs.contains(sub.slug), (v) {
                  setState(() {
                    v
                        ? s.catRankingSubs.add(sub.slug)
                        : s.catRankingSubs.remove(sub.slug);
                  });
                }),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildActressPicker() {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: _textField(
                  _actressCtrl,
                  '女优名（手输或右边从索引选）',
                  key: const ValueKey('whos-actress-name'),
                ),
              ),
              const SizedBox(width: 8),
              if (_roster.isNotEmpty)
                DropdownButton<String>(
                  hint: const Text('从索引选', style: TextStyle(fontSize: 13)),
                  items: [
                    for (final e in _roster.take(500))
                      DropdownMenuItem(
                        value: e.name,
                        child: Text(
                          '${e.name}（${e.count}）',
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                  ],
                  onChanged: (name) {
                    if (name == null) return;
                    setState(() => _actressCtrl.text = name);
                  },
                )
              else
                const Text(
                  '（索引还没爬，先手输名字）',
                  style: TextStyle(fontSize: 12, color: Color(0xFF666666)),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              const Text('她的页数上限', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 76,
                child: _textField(
                  _actressLimitCtrl,
                  '全部',
                  numeric: true,
                  key: const ValueKey('whos-actress-limit'),
                ),
              ),
              const SizedBox(width: 6),
              const Text('页（空＝全部）', style: TextStyle(fontSize: 12)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPageFields() {
    final mode = _settings.mode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            const Text('并发线程', style: TextStyle(fontSize: 13)),
            const SizedBox(width: 8),
            SizedBox(
              width: 76,
              child: _textField(
                _threadsCtrl,
                '3',
                numeric: true,
                key: const ValueKey('whos-threads'),
              ),
            ),
            const SizedBox(width: 8),
            const Text(
              '（1–10，同时取页的路数）',
              style: TextStyle(fontSize: 12, color: Color(0xFF666666)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (mode != WhosCrawlMode.actress) ...[
          Row(
            children: [
              const Text('影片起始页', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 76,
                child: _textField(
                  _videoStartCtrl,
                  '1',
                  numeric: true,
                  key: const ValueKey('whos-video-start'),
                ),
              ),
              const SizedBox(width: 12),
              const Text('爬', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 76,
                child: _textField(
                  _videoCountCtrl,
                  '全部',
                  numeric: true,
                  key: const ValueKey('whos-video-count'),
                ),
              ),
              const SizedBox(width: 6),
              const Text('页（空＝全部）', style: TextStyle(fontSize: 12)),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              const Text('帧起始页', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 64,
                child: _textField(_framesStartCtrl, '1', numeric: true),
              ),
              const SizedBox(width: 12),
              const Text('爬', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 64,
                child: _textField(_framesCountCtrl, '全部', numeric: true),
              ),
              const SizedBox(width: 6),
              const Text('页', style: TextStyle(fontSize: 12)),
              const SizedBox(width: 16),
              const Text('专题起始页', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 64,
                child: _textField(_topicsStartCtrl, '1', numeric: true),
              ),
              const SizedBox(width: 12),
              const Text('爬', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 64,
                child: _textField(_topicsCountCtrl, '全部', numeric: true),
              ),
              const SizedBox(width: 6),
              const Text('页', style: TextStyle(fontSize: 12)),
            ],
          ),
        ],
        if (mode == WhosCrawlMode.full) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              const Text('每位女优页数上限', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              SizedBox(
                width: 76,
                child: _textField(_fullActressLimitCtrl, '全部', numeric: true),
              ),
              const SizedBox(width: 6),
              const Text('页（空＝全部）', style: TextStyle(fontSize: 12)),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildSavePathRow() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            const Text(
              '保存路径',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
            ),
            const SizedBox(width: 8),
            XpSilverButton(
              label: '选择文件夹',
              width: 96,
              height: 26,
              fontSize: 12,
              onTap: () => unawaited(_pickSaveDir()),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _saveDir.isEmpty ? '正在解析…' : _saveDir,
          style: const TextStyle(fontSize: 12, color: Color(0xFF333333)),
        ),
        Text(
          _selectedTarget.engine == WhosCrawlEngine.yk8
              ? '8k影库爬到的数据并入导入区数据库（合并关联、新增播放链接线路），'
                    '合并走临时库原子切换不锁读取、原库留 .bak 可回退；'
                    '没导入库时先存这里的 8k影库女优库.db。'
              : '库文件就一个：whos女优库.db（＋同名 .sql），越爬越全、再爬只并入不覆盖。'
                    '原爬虫、Termux 工具与导入脚本保存的文件都统一存这个路径。',
          style: const TextStyle(fontSize: 12, color: Color(0xFF666666)),
        ),
        if (_notice != null) ...[
          const SizedBox(height: 2),
          Text(
            _notice!,
            style: const TextStyle(fontSize: 12, color: Color(0xFF2F6DB3)),
          ),
        ],
      ],
    );
  }

  Widget _textField(
    TextEditingController controller,
    String hint, {
    bool numeric = false,
    Key? key,
  }) {
    return TextField(
      key: key,
      controller: controller,
      keyboardType: numeric ? TextInputType.number : TextInputType.text,
      style: const TextStyle(fontSize: 13, color: Colors.black),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: const TextStyle(fontSize: 12, color: Color(0xFF888888)),
        isDense: true,
        filled: true,
        fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        border: const OutlineInputBorder(
          borderSide: BorderSide(color: Color(0xFF9A968A)),
          borderRadius: BorderRadius.zero,
        ),
        enabledBorder: const OutlineInputBorder(
          borderSide: BorderSide(color: Color(0xFF9A968A)),
          borderRadius: BorderRadius.zero,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------
  // 进度区：页数百分比＋绿色分段条＋分阶段
  // ---------------------------------------------------------------------

  Widget _buildProgressZone(WhosCrawlState state) {
    final fraction = state.runFraction;
    final pct = fraction == null
        ? ''
        : '（${(fraction * 100).toStringAsFixed(1)}%）';
    final eta = estimateImportRemaining(
      elapsed: _watch.elapsed,
      fraction: fraction,
    );
    return XpInsetPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  // 8k 总页数是边爬边发现的（女优/片商/分类
                  // 每面总页数爬到第 1 页才知道、详情总数随
                  // 入队增长），416→816→848 是发现量在涨，
                  // 不是总量算错——文案如实写已发现。
                  state.paused
                      ? '已暂停 · 已爬 ${state.runDone} / 已发现 ${state.runTotal} 页$pct'
                      : state.runTotal > 0
                      ? '已爬 ${state.runDone} / 已发现 ${state.runTotal} 页'
                            '${_selectedTarget.engine == WhosCrawlEngine.yk8 ? '（总数随发现增长）' : ''}$pct'
                      : '还没开始',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (state.running)
                Text(
                  '剩余约 ${formatImportEta(eta)}',
                  style: const TextStyle(fontSize: 12),
                ),
            ],
          ),
          const SizedBox(height: 6),
          XpSegmentedProgress(fraction: fraction),
          if (state.phases.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final p in state.phases)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Row(
                  children: [
                    SizedBox(
                      width: 64,
                      child: Text(
                        p.phase.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight:
                              state.currentPhase == p.phase && state.running
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    Expanded(
                      child: XpSegmentedProgress(
                        fraction: p.fraction,
                        height: 11,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      p.total > 0 ? '${p.done}/${p.total}' : '${p.done}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
          ],
          if (state.storeSummary.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              state.storeSummary,
              style: const TextStyle(fontSize: 12, color: Color(0xFF555555)),
            ),
          ],
          if (state.error != null) ...[
            const SizedBox(height: 6),
            Text(
              state.error!,
              style: const TextStyle(fontSize: 12, color: Color(0xFFB00020)),
            ),
          ] else if (state.message != null) ...[
            const SizedBox(height: 6),
            Text(
              state.message!,
              style: const TextStyle(fontSize: 12, color: Color(0xFF1B5E20)),
            ),
          ],
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------
  // 下半部：日志框（内嵌白底、黑字、一行一条、自动滚到底）
  // ---------------------------------------------------------------------

  /// 爬取中设置表单收起后的一行摘要：目标站＋模式＋并发数，
  /// 让用户知道这轮在按什么爬，设置本体停下后回来再改。
  Widget _buildRunningSummary() {
    final modeLabel = _selectedTarget.engine == WhosCrawlEngine.yk8
        ? '8k影库整站'
        : switch (_settings.mode) {
            WhosCrawlMode.full => '整站全量',
            WhosCrawlMode.category => '按分类',
            WhosCrawlMode.actress => '按女优',
          };
    return XpInsetPanel(
      child: Text(
        '正在爬取：${_selectedTarget.name} · $modeLabel · '
        '并发 ${_settings.effectiveThreadCount} 线程'
        '（设置已锁定，停下后可改）',
        style: const TextStyle(fontSize: 12.5),
      ),
    );
  }

  /// Termux 爬虫工具区（2026-12-18 用户令：Termux 爬虫工具
  /// 合并到 app 爬虫工具里）：市场装的工具（curl/sqlite3/
  /// git/openssl 等）在这里直接跑，输出进下方爬取日志框；
  /// curl 同时已并入爬取取页链（装了优先真 curl 取页）。
  /// 没装的工具明示去插件市场「爬虫工具」专区装，不假装能跑。
  Widget _buildToolTerminal() {
    final installed = _installedTools;
    final names = kCrawlerToolCatalog.keys
        .map((n) => installed.contains(n) ? '$n✓' : '$n未装')
        .join('  ');
    return XpInsetPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Termux 爬虫工具',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
          ),
          const SizedBox(height: 4),
          Text(
            names,
            style: const TextStyle(fontSize: 12, color: Color(0xFF666666)),
          ),
          Text(
            '不用输命令：导入 py/js 直接自动运行，缺工具/依赖自动安装续跑。'
            '保存文件统一：原爬虫与 Termux 工具/脚本'
            '都存同一个保存路径${_saveDir.isEmpty ? '' : '（$_saveDir）'}，'
            '相对路径写的文件也落那里，不进内部目录。',
            style: const TextStyle(fontSize: 12, color: Color(0xFF666666)),
          ),
          for (final line in kCrawlerCommonEnv)
            Text(
              line,
              style: const TextStyle(fontSize: 11.5, color: Color(0xFF888888)),
            ),
          const Text(
            'TVBox 蜘蛛点顶栏「导入py一键爬」注册自检后开爬；'
            'Termux 命令行 py 导入即自动爬最近更新，分类/搜索按钮切换；'
            '通用 .js 导入即自动跑，依赖官方优先自动装。',
            style: TextStyle(fontSize: 11.5, color: Color(0xFF888888)),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const ValueKey('whos-tool-cmd'),
            controller: _toolCmdCtrl,
            style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              isDense: true,
              hintText: '如 curl --version / sqlite3 --version（点顶栏 Termux运行）',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => unawaited(_runToolCommand()),
          ),
        ],
      ),
    );
  }

  Future<void> _runToolCommand() async {
    final input = _toolCmdCtrl.text.trim();
    if (input.isEmpty || _toolRunning) return;
    ({String tool, List<String> args}) parsed;
    try {
      parsed = parseCrawlerToolCommand(input);
    } on FormatException catch (e) {
      _service.appendLog('工具命令没跑：${e.message}');
      return;
    }
    setState(() => _toolRunning = true);
    if (!await _ensureToolAuto(parsed.tool)) {
      if (mounted) setState(() => _toolRunning = false);
      return;
    }
    _service.appendLog('\$ $input');
    try {
      final saveDir = _saveDir.isEmpty
          ? await WhosSavePath.resolveDir()
          : _saveDir;
      final result = await CrawlerToolRuntime().run(
        parsed.tool,
        parsed.args,
        timeout: const Duration(seconds: 60),
        workDir: saveDir,
      );
      if (result.savedFiles.isNotEmpty) {
        _service.appendLog('保存文件已统一落到 $saveDir：${result.savedFiles.join('、')}');
      }
      final out = result.output.trim();
      for (final line in out.split('\n').take(60)) {
        if (line.trim().isNotEmpty) _service.appendLog(line);
      }
      _service.appendLog(
        result.ok
            ? '工具 ${parsed.tool} 跑完'
            : '工具 ${parsed.tool} 退出码 ${result.exitCode}',
      );
      final refreshed = await CrawlerToolRuntime().installedTools();
      if (mounted) setState(() => _installedTools = refreshed);
    } catch (e) {
      _service.appendLog(
        '工具 ${parsed.tool} 运行失败：${e.toString().split('\n').first}',
      );
    } finally {
      if (mounted) setState(() => _toolRunning = false);
    }
  }

  /// 导入 py 一键爬（2026-12-18 用户令：支持 Termux/TVBox
  /// py 导入一键运行免输命令）：选 .py → 校验 Spider →
  /// 依赖计划明示 → 注册 → 选中目标站 → 自检分类/列表 →
  /// 自动开爬。任一步失败停在日志说明，不注册坏站不开爬。
  Future<void> _importPyOneClick() async {
    if (_importRunning) return;
    setState(() => _importRunning = true);
    try {
      final picked = await pickTextFile(label: 'Python 蜘蛛', extensions: ['py']);
      if (picked == null) return;
      final name = picked.name.replaceAll(
        RegExp(r'\.py$', caseSensitive: false),
        '',
      );
      if (picked.content.length > 8 * 1024 * 1024) {
        _service.appendLog('导入py：文件超过 8MB，疑似选错文件，已拦下。');
        return;
      }
      _service.appendLog('导入py：${picked.name}，先校验…');
      final validation = await PyBridge.validate(picked.content);
      if (validation == null) {
        _service.appendLog('导入py：当前包无 Python 桥，跑不了蜘蛛。');
        return;
      }
      if (!validation.hasSpider) {
        // 通用 Termux 脚本（无 Spider 类）：识别类型后直接
        // 自动运行爬虫，随包 Python 优先、缺依赖自动装续跑。
        _service.appendLog('导入py：没有 class Spider，是 Termux/通用脚本，直接自动运行…');
        await _runGenericScript(picked.name, picked.content);
        return;
      }
      if (!validation.ok) {
        _service.appendLog('导入py：校验没过：${validation.error}');
        return;
      }
      if (validation.mode == 'playOnly') {
        _service.appendLog('导入py：只有播放方法（playOnly），爬不了分类列表，已拦下。');
        return;
      }
      final plan = pyDependencyPlanOf(picked.content);
      if (plan.autoInstall.isNotEmpty) {
        _service.appendLog(
          '导入py：缺纯Python依赖 ${plan.autoInstall.join('、')}（随整包集成口径，运行时缺了会降级）',
        );
      }
      if (plan.nativeOnly.isNotEmpty) {
        _service.appendLog('导入py：原生依赖 ${plan.nativeOnly.join('；')}');
      }
      if (plan.unknown.isNotEmpty) {
        _service.appendLog('导入py：不认识的模块 ${plan.unknown.join('、')}，运行时可能缺依赖');
      }
      final outcomes = await SourceRegistry.instance.addPyImportBatch([
        PyImportBatchItem(
          name: name,
          source: picked.content,
          fileBaseName: name,
        ),
      ]);
      final entry = outcomes.firstOrNull?.entry;
      if (entry == null) {
        _service.appendLog('导入py：注册失败：${outcomes.firstOrNull?.error ?? '未知'}');
        return;
      }
      _service.appendLog('导入py：已注册站「${entry.name}」，自检分类/列表…');
      final path = entry.extra['path']?.toString() ?? '';
      final home = await PyBridge.call(path, {
        'action': 'categories',
        'extend': '',
        'siteKey': entry.id,
      }, stepTimeout: const Duration(seconds: 45));
      final cats = parseTvboxCategories(home);
      var items = parseTvboxItems(home);
      _service.appendLog('导入py：自检分类 ${cats.length} 个、首页条目 ${items.length} 条');
      if (items.isEmpty && cats.isNotEmpty) {
        final page = await PyBridge.call(path, {
          'action': 'catalog',
          'category': cats.first.id,
          'page': 1,
          'extend': '',
          'siteKey': entry.id,
        }, stepTimeout: const Duration(seconds: 45));
        items = parseTvboxItems(page);
        _service.appendLog('导入py：首分类「${cats.first.name}」列表 ${items.length} 条');
      }
      if (cats.isEmpty && items.isEmpty) {
        _service.appendLog('导入py：自检没拿到分类和列表，不开爬（站已注册，可在站点列表里查）。');
        return;
      }
      // 刷新目标清单并选中新站；清单里找不到（门禁/类型判读）
      // 就手工插入，保证选得中能爬。
      var sites = await loadDefaultWhosCrawlTargetSites();
      if (!sites.any((e) => e.id == entry.id)) {
        sites = [
          ...sites,
          WhosCrawlTargetSite(
            id: entry.id,
            name: entry.name,
            engine: WhosCrawlEngine.python,
          ),
        ];
      }
      if (!mounted) return;
      setState(() {
        _targetSites = sites;
        _settings.targetSiteId = entry.id;
        _settings.targetSiteName = entry.name;
        _settings.targetEngine = WhosCrawlEngine.python;
      });
      _service.appendLog('导入py：自检通过，自动开爬「${entry.name}」…');
      await _start();
    } catch (e) {
      _service.appendLog('导入py失败：${_humanError(e)}');
    } finally {
      if (mounted) setState(() => _importRunning = false);
    }
  }

  /// 导入通用脚本一键跑：.js 走 node、.py 通用脚本走 python
  /// 工具包，免输命令，输出进日志框。
  Future<void> _importScriptOneClick() async {
    if (_importRunning) return;
    setState(() => _importRunning = true);
    try {
      final picked = await pickTextFile(
        label: '爬虫脚本',
        extensions: ['js', 'py'],
      );
      if (picked == null) return;
      await _runGenericScript(picked.name, picked.content);
    } catch (e) {
      _service.appendLog('导入脚本失败：${_humanError(e)}');
    } finally {
      if (mounted) setState(() => _importRunning = false);
    }
  }

  /// 缺工具自动装（官方优先、市场镜像兜底），装完自动续跑，
  /// 用户不去市场手动装、不输命令。
  Future<bool> _ensureToolAuto(String tool) async {
    if (_installedTools.contains(tool)) return true;
    _service.appendLog('缺工具 $tool，正在自动下载安装（不用去市场、不用输命令）…');
    _service.appendLog(kCrawlerDepSources);
    final outcome = await PluginMarketStore.instance.ensureCrawlerTool(
      tool,
      onLog: _service.appendLog,
    );
    final refreshed = await CrawlerToolRuntime().installedTools();
    if (mounted) setState(() => _installedTools = refreshed);
    if (!outcome.ok) {
      _service.appendLog(outcome.message);
      return false;
    }
    _service.appendLog('${outcome.message}，自动继续运行');
    return true;
  }

  String _humanError(Object e) {
    var text = e.toString().split('\n').first;
    text = text.replaceFirst('Bad state: ', '');
    text = text.replaceFirst('StateError: ', '');
    return text;
  }

  /// 导入通用脚本直接自动运行爬虫（2026-12-18 用户定版：
  /// 导入这类 Termux py 直接自动运行，不停在校验/缺工具/
  /// 打印帮助，全程零命令）：
  /// - Termux argparse 类：自动选默认爬取动作（update 最近
  ///   更新带详情+播放）立即开爬，子命令按钮供切换；
  /// - 纯标准库/随包依赖 py：随包 Chaquopy 直接跑，不下载
  ///   任何依赖（reny_crawler.py 即此类）；
  /// - 缺纯 Python 包：PyPI 官方自动装续跑；缺工具：Termux
  ///   官方优先自动装续跑；js 缺 node/模块同理自动装。
  Future<void> _runGenericScript(
    String name,
    String source, {
    String? command,
    String keyword = '',
  }) async {
    final saveDir = _saveDir.isEmpty
        ? await WhosSavePath.resolveDir()
        : _saveDir;
    final isPy = name.toLowerCase().endsWith('.py');
    final plan = isPy ? genericScriptPlanOf(source) : null;
    if (mounted) {
      setState(() {
        _lastScriptName = name;
        _lastScriptSource = source;
        _lastScriptPlan = plan;
        _scriptStopRequested = false;
      });
    }
    final cmd = command ?? plan?.defaultCommand ?? '';
    final args =
        plan?.argsFor(cmd, saveDir, pages: _scriptPages, keyword: keyword) ??
        const <String>[];
    if (plan != null && plan.isArgparseCli) {
      _service.appendLog(
        '识别为 Termux 命令行爬虫（子命令 ${plan.subcommands.keys.join('/')}），'
        '自动运行「${plan.labelOf(cmd)}」$_scriptPages 页，'
        '保存统一落到 $saveDir${plan.hasDbOption ? '/${plan.dbFile}' : ''}',
      );
    } else {
      _service.appendLog('一键运行脚本：$name，保存统一落到 $saveDir');
    }
    if (isPy) {
      await _runGenericPy(name, source, saveDir, args);
    } else {
      await _runGenericJs(name, source, saveDir);
    }
    final refreshed = await CrawlerToolRuntime().installedTools();
    if (mounted) setState(() => _installedTools = refreshed);
  }

  Future<void> _runGenericPy(
    String name,
    String source,
    String saveDir,
    List<String> args,
  ) async {
    // 依赖检测：随包/标准库零下载；缺纯 Python 包 PyPI 自动装。
    final depPlan = pyDependencyPlanOf(source);
    final extraPaths = <String>[];
    if (depPlan.autoInstall.isEmpty &&
        depPlan.nativeOnly.isEmpty &&
        depPlan.unknown.isEmpty) {
      _service.appendLog('依赖检测：纯标准库/随包库齐全，零依赖下载，直接运行');
    } else {
      _service.appendLog(kCrawlerDepSources);
      if (depPlan.autoInstall.isNotEmpty) {
        final path = await CrawlerToolRuntime().ensurePyPackages(
          depPlan.autoInstall,
          onLog: _service.appendLog,
        );
        if (path != null) extraPaths.add(path);
      }
      for (final native in depPlan.nativeOnly) {
        _service.appendLog('原生依赖 $native');
      }
      if (depPlan.unknown.isNotEmpty) {
        _service.appendLog(
          '不认识的模块 ${depPlan.unknown.join('、')}，先直接跑，'
          '报错缺哪个就自动装哪个',
        );
      }
    }
    // 随包 Chaquopy 优先直跑（实时日志轮询）。
    final logFile =
        '$saveDir/.crawler_script_${DateTime.now().millisecondsSinceEpoch}.log';
    var streamed = 0;
    var streaming = true;
    () async {
      while (streaming) {
        await Future<void>.delayed(const Duration(seconds: 2));
        try {
          final file = File(logFile);
          if (await file.exists()) {
            final text = await file.readAsString();
            if (text.length > streamed) {
              for (final line in text.substring(streamed).split('\n')) {
                if (line.trim().isNotEmpty) _service.appendLog(line);
              }
              streamed = text.length;
            }
          }
        } catch (_) {}
      }
    }();
    final bundled = await PyBridge.runGenericScript(
      name,
      source,
      workDir: saveDir,
      args: args,
      extraPaths: extraPaths,
      logFile: logFile,
    );
    streaming = false;
    if (bundled != null) {
      if (streamed == 0) {
        for (final line in bundled.output.trim().split('\n').take(80)) {
          if (line.trim().isNotEmpty) _service.appendLog(line);
        }
      }
      final missing = missingModuleOf(bundled.output);
      if (!bundled.ok && missing != null && !_scriptStopRequested) {
        _service.appendLog('随包环境缺模块 $missing，自动安装依赖后继续运行…');
        final pkg = kPyModulePackages[missing] ?? missing;
        final path = await CrawlerToolRuntime().ensurePyPackages([
          pkg,
        ], onLog: _service.appendLog);
        if (path != null) {
          final retry = await PyBridge.runGenericScript(
            name,
            source,
            workDir: saveDir,
            args: args,
            extraPaths: [...extraPaths, path],
          );
          if (retry != null) {
            for (final line in retry.output.trim().split('\n').take(80)) {
              if (line.trim().isNotEmpty) _service.appendLog(line);
            }
            _service.appendLog(
              retry.ok
                  ? '脚本 $name 跑完，数据已落 $saveDir'
                  : '脚本 $name 退出码 ${retry.exitCode}',
            );
            return;
          }
        }
        _service.appendLog('模块 $missing 自动装不上，改走 python 工具包继续运行…');
      } else {
        _service.appendLog(
          bundled.ok
              ? '脚本 $name 跑完，数据已落 $saveDir'
              : '脚本 $name 退出码 ${bundled.exitCode}（进度已落库，可点继续断点续爬）',
        );
        return;
      }
    } else {
      _service.appendLog('当前包随包 Python 直跑通道未就绪，自动装 python 工具包继续运行…');
    }
    // 工具包路：自动装 python 后续跑同一动作。
    if (!await _ensureToolAuto('python')) return;
    final result = await CrawlerToolRuntime().runScriptFile(
      name,
      source,
      workDir: saveDir,
      args: args,
      extraPyPaths: extraPaths,
      onOutput: _service.appendLog,
    );
    if (result.savedFiles.isNotEmpty) {
      _service.appendLog('保存文件已统一落到 $saveDir：${result.savedFiles.join('、')}');
    }
    _service.appendLog(
      result.ok
          ? '脚本 $name 跑完，数据已落 $saveDir'
          : '脚本 $name 退出码 ${result.exitCode}（进度已落库，可点继续断点续爬）',
    );
  }

  Future<void> _runGenericJs(String name, String source, String saveDir) async {
    final modules = jsRequireModules(source);
    if (modules.isNotEmpty) {
      _service.appendLog(kCrawlerDepSources);
      await CrawlerToolRuntime().ensureNodeModules(
        modules,
        saveDir,
        onLog: _service.appendLog,
      );
    }
    if (!await _ensureToolAuto('node')) return;
    var result = await CrawlerToolRuntime().runScriptFile(
      name,
      source,
      workDir: saveDir,
      onOutput: _service.appendLog,
    );
    final missing = missingModuleOf(result.output);
    if (!result.ok && missing != null && !_scriptStopRequested) {
      _service.appendLog('缺 JS 模块 $missing，自动安装后继续运行…');
      await CrawlerToolRuntime().ensureNodeModules(
        [missing],
        saveDir,
        onLog: _service.appendLog,
      );
      result = await CrawlerToolRuntime().runScriptFile(
        name,
        source,
        workDir: saveDir,
        onOutput: _service.appendLog,
      );
    }
    if (result.savedFiles.isNotEmpty) {
      _service.appendLog('保存文件已统一落到 $saveDir：${result.savedFiles.join('、')}');
    }
    _service.appendLog(
      result.ok
          ? '脚本 $name 跑完，数据已落 $saveDir'
          : '脚本 $name 退出码 ${result.exitCode}',
    );
  }

  /// 子命令按钮行：导入 Termux 脚本后常驻，点按钮切换动作
  /// （分类/最近更新/分类爬/搜索），页数简单选择，停止/继续
  /// 断点续爬（数据落统一保存目录的库里，续跑不重爬旧页）。
  Widget _buildScriptActions() {
    final plan = _lastScriptPlan;
    if (_lastScriptName.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        XpInsetPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '已导入脚本：$_lastScriptName（点按钮切换动作，不用输命令）',
                style: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (plan != null)
                    for (final cmd in plan.subcommands.keys)
                      XpSilverButton(
                        label: plan.labelOf(cmd),
                        width: 116,
                        enabled: !_importRunning,
                        onTap: () => unawaited(_runScriptCommand(cmd)),
                        buttonKey: ValueKey('whos-script-$cmd'),
                      ),
                  for (final pages in const [1, 3, 5])
                    XpSilverButton(
                      label: _scriptPages == pages ? '$pages页✓' : '$pages页',
                      width: 72,
                      onTap: () => setState(() => _scriptPages = pages),
                    ),
                  if (_importRunning)
                    XpSilverButton(
                      label: '停止',
                      width: 96,
                      onTap: () => unawaited(_stopScript()),
                      buttonKey: const ValueKey('whos-script-stop'),
                    )
                  else
                    XpSilverButton(
                      label: '继续爬取',
                      width: 116,
                      onTap: () => unawaited(
                        _runScriptCommand(plan?.defaultCommand ?? ''),
                      ),
                      buttonKey: const ValueKey('whos-script-continue'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _runScriptCommand(String cmd) async {
    if (_importRunning || _lastScriptSource.isEmpty) return;
    var keyword = '';
    if (cmd == 'cat' || cmd == 'search' || cmd == 'info' || cmd == 'play') {
      final hint = switch (cmd) {
        'cat' => '输入分类 id（先点看分类查 id）',
        'search' => '输入搜索关键词',
        _ => '输入条目 id',
      };
      final input = await _promptText(hint);
      if (input == null || input.trim().isEmpty) return;
      keyword = input.trim();
    }
    setState(() => _importRunning = true);
    try {
      await _runGenericScript(
        _lastScriptName,
        _lastScriptSource,
        command: cmd,
        keyword: keyword,
      );
    } catch (e) {
      _service.appendLog('脚本运行失败：${_humanError(e)}');
    } finally {
      if (mounted) setState(() => _importRunning = false);
    }
  }

  Future<void> _stopScript() async {
    setState(() => _scriptStopRequested = true);
    await CrawlerToolRuntime().cancelRunning();
    _service.appendLog('已请求停止：工具进程立即停，随包脚本本轮结束后停，进度已落库可继续');
  }

  Future<String?> _promptText(String hint) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(hint, style: const TextStyle(fontSize: 15)),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('开始'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Widget _buildLogBox({double height = 170}) {
    return Container(
      key: const ValueKey('whos-log-box'),
      height: height,
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: const Color(0xFF7A766A)),
        boxShadow: const [
          BoxShadow(color: Color(0x33000000), offset: Offset(1, 1)),
        ],
      ),
      child: ValueListenableBuilder<List<String>>(
        valueListenable: _service.logLines,
        builder: (context, lines, _) {
          if (lines.isEmpty) {
            return const Padding(
              padding: EdgeInsets.all(8),
              child: Text(
                '日志会打在这里：正在爬的女优、番号、页码，每条成功/失败都如实记。',
                style: TextStyle(fontSize: 12, color: Color(0xFF888888)),
              ),
            );
          }
          return ListView.builder(
            key: const ValueKey('whos-log-list'),
            controller: _logScroll,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            itemCount: lines.length,
            itemBuilder: (context, index) => Text(
              lines[index],
              style: const TextStyle(
                fontSize: 12,
                height: 1.35,
                color: Colors.black,
                fontFamily: 'monospace',
              ),
            ),
          );
        },
      ),
    );
  }

  /// 顶栏统一按钮行（2026-12-18 用户令：原爬虫工具和
  /// Termux 按钮合并）：开始/暂停/取消、导入 py/js 一键、
  /// Termux 运行全在标题栏下方同一排，不再上下两处各一份。
  Widget _buildButtons(WhosCrawlState state) {
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        if (state.running) ...[
          XpSilverButton(
            label: state.paused ? '继续' : '暂停',
            width: 96,
            onTap: state.paused ? _service.resume : _service.pause,
            buttonKey: const ValueKey('whos-pause'),
          ),
          XpSilverButton(
            label: '取消爬取',
            width: 116,
            onTap: _service.cancel,
            buttonKey: const ValueKey('whos-cancel'),
          ),
        ] else ...[
          XpSilverButton(
            label: state.hasResumableWork ? '继续爬取' : '开始爬取',
            width: 116,
            onTap: () => unawaited(_start()),
            buttonKey: const ValueKey('whos-start'),
          ),
          if (state.hasResumableWork)
            XpSilverButton(
              label: '清空断点',
              width: 96,
              onTap: () => unawaited(_confirmClearWork()),
            ),
        ],
        XpSilverButton(
          label: _importRunning ? '导入运行中…' : '导入py一键爬',
          width: 128,
          enabled: !_importRunning,
          onTap: () => unawaited(_importPyOneClick()),
          buttonKey: const ValueKey('whos-import-py'),
        ),
        XpSilverButton(
          label: '导入js一键跑',
          width: 128,
          enabled: !_importRunning,
          onTap: () => unawaited(_importScriptOneClick()),
          buttonKey: const ValueKey('whos-import-js'),
        ),
        XpSilverButton(
          label: _toolRunning ? '运行中…' : 'Termux运行',
          width: 116,
          enabled: !_toolRunning,
          onTap: () => unawaited(_runToolCommand()),
          buttonKey: const ValueKey('whos-tool-run'),
        ),
        // 最小化/关闭不在按钮行再放文字钮：标题栏自带
        // — / ✕（whos-minimize / whos-close），用户 2026-12-05
        // 点名重复设计，只留标题栏那套。
      ],
    );
  }
}
