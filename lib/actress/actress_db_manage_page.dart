import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:flutter/material.dart';
import 'package:sqflite/sqflite.dart';

import '../services/import_debug_log.dart';
import '../services/import_failure_record.dart';
import '../services/site_library.dart';
import '../services/sql_text_stream.dart';
import 'actress_database.dart';
import 'actress_db_export.dart';
import 'actress_db_import.dart';
import 'actress_db_link_rewrite.dart';
import 'actress_db_market.dart';
import 'actress_db_remote.dart';
import 'actress_deadlink_purge.dart';
import 'actress_expired_play_url_purge.dart';
import 'link_swap_memory.dart';
import 'actress_db_source.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_store.dart';
import 'actress_magnet_library.dart';
import 'import_job_service.dart';
import 'import_progress_window.dart';
import 'mounted_library.dart';
import 'mounted_library_page.dart';
import 'actress_mytv_bind.dart';
import 'whos_crawl_section.dart';
import 'actress_neon.dart';
import 'all_files_access_prompt.dart';
import 'actress_storage_access.dart';
import 'unified_import_page.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import 'package:share_plus/share_plus.dart' as share_plus;
import 'package:fqapp/widgets/xp/xp_import_progress_dialog.dart';
import 'package:fqapp/widgets/xp/xp_whos_crawl_window.dart';

/// 「开启所有文件访问权限」点击后的反馈文案（决策级，单测覆盖）：
/// [ActressMytvBind.requestPermission] 回 true 只代表系统设置页
/// 打开了，给引导文案；回 false（容器无承接方等）给手动路径
/// 文案——两种情况都必须有中文反馈，不许点了没反应。
String allFilesAccessFeedback({required bool opened}) => opened
    ? '已打开系统设置页：在那里打开本应用的「所有文件访问权限」，'
          '返回后会重新读取目录'
    : '系统设置页打不开，请手动前往：系统设置 → 应用 → '
          '鸿蒙视界 → 权限，开启「所有文件访问权限」后返回本页';

/// 统一数据库管理页（2026-11-27 双库批，全树唯一一份）：两个
/// 入口共用——「我的」页的「数据库导入」行、演员库顶栏数据库
/// 管理弹层里的「数据库管理页（导入/激活）」项。
///
/// 激活制（2026-11-27 演员库激活批）：演员库必须经导入激活
/// 才出数据。页内：导入按钮（.db / .sql / .sql.gz，导入成功
/// 即激活，流程见 [ActressDbImportService]）+ 两张库卡：
/// - 外置库卡 = **导入来源**：MYTV/db/女优库.db 放着不生效，
///   卡上能看状态、能授权，点「导入激活」才走结构校验
///   拷进导入库；外置库永不给删、本页不写它一字。
/// - 导入库卡 = 已激活的库：显激活状态、作品数、
///   大小、修改时间；可删除（删完演员库回到未激活）。
/// 没激活时页顶有引导文案；导入失败原因在本页红字区原样
/// 呈现（服务层给的中文原因）。
///
/// 站点已随包内置直显（2026-11-28 取消激活令）：本页不再有
/// 站点卡，导入数据库只管演员库＋磁力，与站点脱钩；用户单独
/// 拿一份站点文件来导，只给「站点已经内置」的中文提示。
///
/// 红线：本页不写外置库；导入失败不毁任何现有可用库（服务层
/// 保证）；读库层靠路径+文件戳机制失效旧连接（见
/// actress_db_source.dart 类注释）。
class ActressDbManagePage extends StatefulWidget {
  const ActressDbManagePage({
    super.key,
    this.source,
    this.importService,
    this.siteLibraryService,
    this.importJobService,
    this.onLibraryChanged,
    this.magnetLibrariesLoader,
    this.repository,
    this.store,
    this.mountStore,
    this.mountFilePicker,
    this.linkRewriteScanner,
    this.linkRewriteFormatProbe,
    this.linkRewriteRunner,
    this.onlineEntryLoader,
    this.onlineImportStarter,
    this.exportDirectoryProvider,
    this.dbExporter,
    this.deadlinkCenter,
    this.expiredPlayUrlScanner,
    this.expiredPlayUrlPurger,
  });

  /// 来源层（测试注入假件；默认单例）。
  final ActressDbSource? source;

  /// 导入服务（测试注入假件；默认真服务，校验走真探测）。
  final ActressDbImportService? importService;

  /// 磁力分类库列表加载（测试/预览注入假件；默认只读开导入
  /// 库走数据层 listLibraries——flutter test 里 sqflite 跑不
  /// 起来，列表类断言靠这个缝注入）。
  final Future<List<MagnetLibraryRecord>> Function()? magnetLibrariesLoader;

  /// 站点库服务（测试注入假件；默认单例）。与女优库完全独立：
  /// 本页只是共用一个入口，校验器、落点、删除动作都不相干。
  final SiteLibraryService? siteLibraryService;

  /// 导入任务服务（测试/预览注入假件；默认进程级单例——任务
  /// 与页面解绑，离开页面照常跑）。
  final ImportJobService? importJobService;

  /// 库发生变化（导入成功/切换/删除）后调：默认关主库连接并
  /// 强制重读一次，让演员库各读库入口立刻换到新库。测试可注入
  /// 空实现。
  final Future<void> Function()? onLibraryChanged;

  // —— 挂载库区接缝（整搬批切片 4 graft）——
  /// 挂载库浏览/详情打开时透传（播放与磁力离线要用）；为空
  /// 时挂载条目只做登记管理、点开给中文提示。
  final AppRepository? repository;
  final LocalStore? store;

  /// 挂载登记存储（测试注入假件；默认真存储）。
  final MountedLibraryStore? mountStore;

  /// 挂载选文件（测试注入；默认 SAF 原生选文件＋流式拷贝，
  /// 回本地路径）。
  final Future<String?> Function()? mountFilePicker;

  // —— 更换播放源码链接（一键换域名）接缝 ——
  /// 域名盘点（测试注入假件；默认真引擎只读扫库）。
  final Future<List<LinkDomainStat>> Function(String path)? linkRewriteScanner;

  /// 库格式名探测（测试注入假件；默认真探测）。
  final Future<String> Function(String path)? linkRewriteFormatProbe;

  /// 换域名执行（测试注入假件；默认真引擎：先备份、单事务
  /// 只换 who's 老域名）。
  final Future<LinkHostSwapOutcome> Function({
    required String dbPath,
    required String newHostInput,
  })?
  linkRewriteRunner;

  // —— 在线数据库（插件仓库）接缝（2026-12-05 在线导入对齐批） ——
  /// 在线条目装载（测试注入假件；默认拉插件仓库索引找官方
  /// 数据库包条目）。
  final Future<ActressDbOnlineEntry?> Function()? onlineEntryLoader;

  /// 在线导入发起（测试注入假件；默认走 [ActressDbMarketImport]
  /// ——同一台导入任务机＋本页装配的统一分发器）。
  final Future<bool> Function(ActressDbOnlineEntry entry)? onlineImportStarter;

  /// 导出落点目录（测试注入假件；默认 MYTV/db——用户看得见、
  /// 导回时同一目录直接挂载/导入）。
  final Future<Directory> Function()? exportDirectoryProvider;

  /// 整库导出器（测试注入假件；默认真导出器流式拷贝）。

  final ActressImportedDbExporter? dbExporter;

  /// 死链接检测中心（测试注入假件；默认进程级单例——挂
  /// 载自动检测与本页手动检测共用同一份会话与结果）。
  final DeadlinkCheckCenter? deadlinkCenter;

  /// 清理过期播放链接扫描/删除（测试注入假件；默认真服务
  /// 只写生效库，见 actress_expired_play_url_purge.dart）。
  final ActressExpiredPlayUrlScanFn? expiredPlayUrlScanner;
  final ActressExpiredPlayUrlPurgeAllFn? expiredPlayUrlPurger;

  @override
  State<ActressDbManagePage> createState() => _ActressDbManagePageState();
}

class _ActressDbManagePageState extends State<ActressDbManagePage> {
  ActressDbSource get _source => widget.source ?? ActressDbSource.instance;

  late final ActressDbImportService _importService =
      widget.importService ?? ActressDbImportService(source: _source);

  SiteLibraryService get _siteLibrary =>
      widget.siteLibraryService ?? SiteLibraryService.instance;

  ActressDbSourceStatus? _status;
  final _works = <ActressDbSlot, int?>{};
  var _loading = true;

  /// 最近一次导入/装库失败的落盘记录（2026-11-29 失败可见
  /// 化批）：进页/刷新时读，进页就展示，重启后仍在——用户
  /// 截图即可报障，不再依赖翻日志文件。
  ImportFailureRecord? _lastFailure;

  // 本页自有动作（外置导入激活/删除/授权）的结果行；统一口
  // 的结果行由导入服务持有（见 _message/_error 合并读法）。
  String? _localMessage;
  String? _localError;

  /// 「更换播放源码链接」窗是否还开着（2027-01）：开着时结果由
  /// 窗自己报，宿主不重复报同一句；窗被小化/关掉后由宿主报。
  var _hostSwapDialogVisible = false;
  String? _localUnifiedError;
  var _externalImporting = false;
  var _exportingDb = false;

  // 一键处理（2026-12-13 用户令，12-15 改格式分流）：点一次扫
  // /storage/emulated/0/MYTV/db，.sql 逐份认库导入，.db 只挂载
  // 直读。这两行只放当前第几份、处理完的汇总。
  String? _oneTapLabel;
  String? _oneTapResult;

  // 在线数据库（插件仓库）：进页装载一次条目；装载失败只禁
  // 在线路（给中文原因＋重试），本地导入照常。
  ActressDbOnlineEntry? _onlineEntry;
  String? _onlineEntryError;
  var _onlineEntryLoading = true;

  // 双路模式（2026-12-15 用户令：加载和读取远程都加上）：
  // 自动双路 / 加载到本地 / 远程读取，进页读存档、点选即存。
  var _accessMode = ActressDbAccessMode.auto;
  String? _remoteStatus;

  /// 外置导入按钮已经按 externalLibrary 场景弹过权限提醒时，
  /// 紧随其后的状态刷新不要再按 mytvBind 场景补弹第二张。
  var _suppressNextBindPermissionPrompt = false;

  /// 挂载库登记（整搬批切片 4 graft）：与女优库严格分开
  /// （裁决：挂载独立）——只取分类/标题/封面/播放链接四样，
  /// 不进演员库名单/分类/搜索。
  // 默认必须用单例（2026-12-12 定根）：此前每次访问新建
  // 实例写登记文件，本地数据库页用的单例缓存永不失效、
  // 又收不到通知，从「我的」添加挂载后演员库仍显空态。
  MountedLibraryStore get _mountStore =>
      widget.mountStore ?? MountedLibraryStore.instance;

  DeadlinkCheckCenter get _deadlinkCenter =>
      widget.deadlinkCenter ?? DeadlinkCheckCenter.instance;

  /// 挂载成功后自动在后台跑一次死链接检测（用户令）：
  /// 会话归检测中心管，跑完结果自己落盘，页面关了也不
  /// 丢；起跑失败不挡挂载本身。
  void _autoStartDeadlink(String dbPath) {
    try {
      _deadlinkCenter.start(dbPath, repository: widget.repository);
    } catch (_) {
      // 自动检测起不来不挡挂载：条目上还能手动点检测。
    }
  }

  var _mountEntries = const <MountedLibraryEntry>[];
  var _mountBusy = false;

  /// 清理过期播放链接在飞状态与进度文案（扫描/删除共用）。
  var _expiryPurgeBusy = false;
  String? _expiryPurgeProgress;

  late final ActressExpiredPlayUrlPurger _defaultExpiredPurger =
      ActressExpiredPlayUrlPurger();

  /// 已并存导入的磁力分类库登记（在导入库里）：只供状态行
  /// 跟随数据库带出计数（见 _magnetMergedStatus），不再有
  /// 独立区块与逐库删除（2026-11-28 令：磁力绑定数据库）。
  var _magnetLibraries = const <MagnetLibraryRecord>[];

  // ── 后台导入（2026-11-28 批）：任务本体在 [ImportJobService]
  // 单例里，页面只是订阅者＋发起者。dispose 只退订，绝不取消
  // 任务；进度/结果都从服务状态读，回到页面即见实时状态。
  ImportJobService get _jobService =>
      widget.importJobService ?? ImportJobService.instance;
  ImportJobState get _job => _jobService.state.value;
  ImportJobPhase _lastJobPhase = ImportJobPhase.idle;

  /// 自动弹出的进度窗是否已经开着（防重入）。任务 running 期间
  /// 一直开着，任务进终局由窗自己退场。
  bool _importDialogOpen = false;

  String? get _message => _localMessage ?? _job.detailMessage;
  String? get _error => _localError ?? _job.detailError;
  String? get _unifiedMessage => _cancelNotice ?? _job.message;
  String? get _unifiedError =>
      _cancelNotice != null ? null : (_localUnifiedError ?? _job.error);

  /// 用户自己按了取消：不当报错显示（原来走红字「失败」，看着像
  /// 导入坏了），改一行普通提示，说清原库没动。
  String? get _cancelNotice {
    final text = '${_job.error ?? ''}${_job.detailError ?? ''}';
    if (!text.contains('已取消') && !text.contains('已中断')) return null;
    return text.contains('已中断') ? '上次导入被中断，原数据库没有改动' : '已取消，原数据库没有改动';
  }

  bool get _anyImporting => _job.running || _externalImporting;

  @override
  void initState() {
    super.initState();
    _source.revision.addListener(_onRevision);
    _jobService.state.addListener(_onJobState);
    _lastJobPhase = _job.phase;
    // 启动识别：上次导入被中断（标记残留）时给中文提示。
    _jobService.ensureStartupChecked();
    _refresh();
    unawaited(_loadOnlineEntry());
    unawaited(_loadAccessMode());
    // 进页面时任务已在跑（比如上次被最小化着、或刚在别的入口起的）：
    // 没被最小化就把窗弹回来。放 post frame 里，等 Navigator 就绪。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (importProgressWindow.shouldAutoOpen(_job)) _showImportDialog();
    });
  }

  @override
  void dispose() {
    _source.revision.removeListener(_onRevision);
    // 只退订导入服务：任务在服务里继续跑，页面销毁不取消。
    _jobService.state.removeListener(_onJobState);
    super.dispose();
  }

  void _onJobState() {
    if (!mounted) return;
    final wasRunning = _lastJobPhase == ImportJobPhase.running;
    setState(() {});
    // 导入一开跑就把进度窗弹出来（XP 皮，按用户给的设计图）：用户
    // 不用再往下翻页找那根进度条，进度/已处理条数/剩余时间全在窗上。
    // 被最小化过就别再自动弹回来（用户自己收起来的，只有他点迷你条
    // 才回到窗上）；任务终局由 controller 归零，下一轮照常自动弹。
    if (_job.running &&
        !_importDialogOpen &&
        !importProgressWindow.minimized &&
        !importProgressWindow.dialogOpen) {
      _showImportDialog();
    }
    // 任务刚成功收尾：刷新本页库状态（作品数/激活态）。
    if (_job.phase == ImportJobPhase.succeeded && wasRunning) {
      _refresh();
    }
    // 统一导入明确以读文件权限被拒收尾时，错误红字之外再主动
    // 提醒一次；普通损坏/空间不足等失败不弹，避免乱打扰。
    if (_job.phase == ImportJobPhase.failed &&
        wasRunning &&
        (isAllFilesAccessDeniedText(_job.error) ||
            isAllFilesAccessDeniedText(_job.detailError))) {
      unawaited(
        AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.databaseImport,
        ),
      );
    }
    _lastJobPhase = _job.phase;
  }

  void _showImportDialog() {
    if (!mounted || _importDialogOpen) return;
    _importDialogOpen = true;
    final controller = importProgressWindow;
    controller.markDialogOpened();
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => XpImportProgressDialog(
          job: _jobService.state,
          onCancel: _jobService.cancel,
          fileName: _job.sourceName,
          // 点「—」：窗自己 pop（见弹窗 _minimize），这里只记最小化——
          // 任务在进程级服务里接着跑，全局迷你条负责点回来。
          onMinimize: () => controller.minimize(_jobService.state.value),
        ),
      ).whenComplete(() {
        _importDialogOpen = false;
        controller.markDialogClosed();
      }),
    );
  }

  void _onRevision() {
    if (mounted) _refresh();
  }

  Future<void> _refresh() async {
    final failure = await ImportFailureStore.read();
    if (!mounted) return;
    setState(() => _lastFailure = failure);
    final status = await _source.status();
    if (!mounted) return;
    setState(() {
      _status = status;
      _loading = false;
    });
    if (status.externalNeedsPermission) {
      if (_suppressNextBindPermissionPrompt) {
        _suppressNextBindPermissionPrompt = false;
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(
            AllFilesAccessPromptCoordinator.instance.maybeShow(
              context,
              scene: AllFilesAccessPromptScene.mytvBind,
            ),
          );
        });
      }
    }
    for (final slot in ActressDbSlot.values) {
      final count = await _source.countWorks(status.infoOf(slot));
      if (!mounted) return;
      setState(() => _works[slot] = count);
    }
    final libraries = await _loadMagnetLibraries();
    if (!mounted) return;
    setState(() => _magnetLibraries = libraries);
    await _refreshMounts();
  }

  Future<void> _refreshMounts() async {
    try {
      final entries = await _mountStore.load();
      if (!mounted) return;
      setState(() => _mountEntries = entries);
    } catch (_) {
      // 挂载登记读不到按没有处理，不挡管理页。
    }
  }

  Future<void> _pickAndMount() async {
    if (_mountBusy) return;
    String? picked;
    final picker = widget.mountFilePicker;
    if (picker != null) {
      picked = await picker();
    } else {
      // SAF 原生选文件＋流式拷贝（导入加固批）：file_selector
      // 的 openFile 在安卓上选文件时就把整份文件读进内存再过
      // 通道，GB 级 .db 点选即爆。改走 ActressStoragePlugin
      // 的 pickFile 拿授权、copyDocument 原生分块拷进挂载区
      // （选择器路径在容器里不一定耐久，拷进私有目录登记路
      // 径长期有效），临时授权拷完即释放。
      final access = ActressStorageAccess.instance;
      final pickedMap = await access.pickFile();
      final uri = pickedMap?['uri']?.toString() ?? '';
      if (uri.isEmpty) return; // 没选/选择器打不开：按没选处理。
      final name = pickedMap?['name']?.toString() ?? '';
      if (!name.toLowerCase().endsWith('.db')) {
        await ActressMytvBind.instance.releaseTemporaryGrants();
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('挂载只认 .db 数据库文件，请重新选')));
        return;
      }
      try {
        final support = await getApplicationSupportDirectory();
        final dir = Directory(path.join(support.path, 'mounted_dbs'));
        await dir.create(recursive: true);
        final dest = File(path.join(dir.path, name));
        // 已挂载的同名副本不许再拷覆盖（2026-12-12 定根）：
        // 换域名写的是这份副本，重新选同一份原文件再拷一遍
        // 就把换好的覆盖回老域名＝「总是不成功没保存」。
        if (await dest.exists() && await _mountStore.isMounted(dest.path)) {
          picked = dest.path;
        } else {
          await access.copyDocument(uri, dest.path);
          picked = dest.path;
        }
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('没能读取所选文件：${importFailureZh(e)}')),
        );
        return;
      } finally {
        await ActressMytvBind.instance.releaseTemporaryGrants();
      }
    }
    if (picked == null || !mounted) return;
    if (!picked.toLowerCase().endsWith('.db')) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('挂载只认 .db 数据库文件，请重新选')));
      return;
    }
    setState(() => _mountBusy = true);
    try {
      await _mountStore.mount(picked);
    } finally {
      if (mounted) setState(() => _mountBusy = false);
    }
    await _refreshMounts();
    _autoStartDeadlink(picked);
    // 挂进来的这份库如果还是老域名（比如从 MYTV/db 重新拷了一份），
    // 就照上次用过的域名自动补换，别让用户再手点一遍。
    unawaited(_autoReapplyLinks(picked));
  }

  /// 更换播放源码链接（一键换域名，2026-12-05 用户令）：
  /// 弹窗里盘点这份库的全部链接域名，只给 who's 老域名
  /// v-proxy.imgcaches.cc 一个替换入口（其他域名只展示、
  /// 一字不动），执行走引擎（先备份、单事务、按列报数）。
  /// 挂载库与导入库共用；外置库是导入来源、本页不写它，
  /// 不给入口。
  Future<void> _showLinkRewrite({
    required String name,
    required String dbPath,
    required bool isImported,
  }) async {
    if (!File(dbPath).existsSync()) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('文件找不到了，没法换域名：$name')));
      return;
    }
    // 上一轮的结果先清掉（正在跑就不清，免得把进度抹了）。
    LinkHostSwapHub.instance.clearResult();
    // 窗开着的时候结果由窗自己报，宿主这边不重复再报一遍（同
    // 一句「共改 N 行」在弹窗和列表页各出一次很吵）。
    _hostSwapDialogVisible = true;
    await showDialog<void>(
      context: context,
      builder: (_) => _HostSwapDialog(
        libraryName: name,
        dbPath: dbPath,
        scanner:
            widget.linkRewriteScanner ??
            const ActressDbLinkRewriter().scanByPath,
        formatProbe: widget.linkRewriteFormatProbe ?? probeLinkDbFormatName,
        onRun:
            widget.linkRewriteRunner ??
            ({required String dbPath, required String newHostInput}) =>
                const ActressDbLinkRewriter().swapWhosLegacyHost(
                  dbPath: dbPath,
                  newHostInput: newHostInput,
                  onProgress: LinkHostSwapHub.instance.updateProgress,
                ),
        // 收尾回调落在宿主这边、不绑在窗上：窗小化/关掉了，
        // 后台跑完照样回来刷新列表并落提示（2027-01 用户令）。
        onSwapped: (outcome) => unawaited(
          _afterLinkSwap(name: name, outcome: outcome, isImported: isImported),
        ),
      ),
    );
    _hostSwapDialogVisible = false;
    if (!mounted) return;
    if (LinkHostSwapHub.instance.isRunningFor(dbPath)) {
      // 带着任务把窗收走的：告诉用户还在跑，不用守着窗。
      setState(() {
        _localMessage = '「$name」的链接更换在后台继续跑，跑完这里出结果';
        _localError = null;
      });
    }
  }

  /// 自动补换老域名（2026-12-07 用户令「重新挂载又要换」）：
  /// 挂载完 / 打开挂载库前调一次。用户上次手动换过哪个新域名，
  /// 这里就照它自动再换一次——覆盖安装、卸载重装、从 MYTV/db
  /// 重新挂一份老库，都不用再进弹窗点一遍。
  ///
  /// 跑在后台：库大时这一趟要走满整个文件，不挡挂载/进页面。
  /// 用户还没手动换过（记忆里没新域名）就什么都不做，绝不猜域名。
  Future<LinkHostSwapOutcome?> _autoReapplyLinks(String dbPath) async {
    try {
      final outcome = await const ActressDbLinkRewriter().autoReapplyIfNeeded(
        dbPath: dbPath,
      );
      if (outcome != null && mounted) {
        setState(() {
          _localMessage =
              '「${path.basename(dbPath)}」已自动把 ${outcome.oldHost} '
              '换成 ${outcome.newHost}：共改 ${outcome.totalChanged} 行，'
              '复核残留 ${outcome.residualRows} 条';
          _localError = null;
        });
        await _refreshMounts();
      }
      return outcome;
    } catch (_) {
      // 自动补换失败不打扰：手动入口还在，库里什么也没被改坏。
      return null;
    }
  }

  /// 换完域名的收尾（宿主侧）：落结果提示，再按库类型刷新。
  /// 小化/关窗后由后台任务回调进来，所以每条都先看 mounted。
  Future<void> _afterLinkSwap({
    required String name,
    required LinkHostSwapOutcome outcome,
    required bool isImported,
  }) async {
    if (!mounted) return;
    if (!_hostSwapDialogVisible) {
      setState(() {
        if (outcome.succeeded) {
          _localMessage =
              '「$name」已更换播放源码链接：'
              '把 ${outcome.oldHost} 换成 ${outcome.newHost}，'
              '共改 ${outcome.totalChanged} 行，复核老域名残留 0 条；'
              '原库备份在 ${outcome.backupPath}';
          _localError = null;
        } else {
          // 复核没归零不许报成功（2026-12-12 用户令）。
          _localMessage = null;
          _localError =
              '「$name」换域名没换完：已改 ${outcome.totalChanged} 行并保存，'
              '复核还残留 ${outcome.residualRows} 行老域名'
              '（文件可能只读或被占用）。再点一次更换会接着换剩下的。';
        }
      });
    }
    if (isImported) {
      // 导入库文件已变：让读库层按新文件重读（文件戳变了，
      // 强制重读一次最稳）。
      await _notifyLibraryChanged();
      await _refresh();
    } else {
      await _refreshMounts();
    }
  }

  Future<void> _unmountEntry(MountedLibraryEntry entry) async {
    if (_mountBusy) return;
    setState(() => _mountBusy = true);
    try {
      await _mountStore.unmount(entry.path);
    } finally {
      if (mounted) setState(() => _mountBusy = false);
    }
    await _refreshMounts();
  }

  void _openMounted(MountedLibraryEntry entry) {
    final repository = widget.repository;
    final store = widget.store;
    if (repository == null || store == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这个入口暂时打不开挂载库，请从演员库设置里的数据库管理进入')),
      );
      return;
    }
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => MountedLibraryPage(
            entry: entry,
            repository: repository,
            store: store,
          ),
        ),
      ),
    );
  }

  /// 挂载库区（整搬批切片 4 graft，口径见 2026-11-29 挂载
  /// 库定版）：另挂的 .db 走简易模式——只取分类/标题/封面/
  /// 播放链接，点开能播；与女优库严格分开呈现。
  Widget _mountSection() {
    String sizeText(int bytes) {
      if (bytes <= 0) return '';
      final mb = bytes / (1024 * 1024);
      return '（${mb.toStringAsFixed(mb >= 100 ? 0 : 1)} MB）';
    }

    return Container(
      key: const ValueKey('mount-section'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Neon.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '挂载库',
            style: TextStyle(
              color: Neon.text,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '另外挂一个 .db 数据库：只按分类看标题、封面，点开能播；'
            '和女优库分开，不进女优名单与搜索。',
            style: TextStyle(color: Neon.textDim, fontSize: 12),
          ),
          for (final entry in _mountEntries) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: InkWell(
                    onTap: () => _openMounted(entry),
                    child: Text(
                      '${entry.name}${sizeText(entry.sizeBytes)}',
                      style: TextStyle(color: Neon.cyan, fontSize: 13),
                    ),
                  ),
                ),
                TextButton(
                  key: ValueKey('mount-rewrite-host-${entry.path}'),
                  onPressed: _mountBusy
                      ? null
                      : () => unawaited(
                          _showLinkRewrite(
                            name: entry.name,
                            dbPath: entry.path,
                            isImported: false,
                          ),
                        ),
                  child: const Text('更换播放源码链接', style: TextStyle(fontSize: 12)),
                ),
                TextButton(
                  onPressed: _mountBusy
                      ? null
                      : () => unawaited(_unmountEntry(entry)),
                  child: const Text('取消挂载', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            _DeadlinkEntryStatus(
              key: ValueKey('mount-deadlink-status-${entry.path}'),
              center: _deadlinkCenter,
              dbPath: entry.path,
              libraryName: entry.name,
              outlined: false,
              repository: widget.repository,
              onRunFinished: _refreshMounts,
            ),
          ],
          const SizedBox(height: 8),
          OutlinedButton(
            key: const ValueKey('mount-add'),
            onPressed: _mountBusy ? null : () => unawaited(_pickAndMount()),
            child: const Text('添加挂载库（选 .db 文件）'),
          ),
        ],
      ),
    );
  }

  /// 磁力登记列表：只读开导入库取登记；导入库文件不存在就不
  /// 开（开库会把空文件建出来）、读失败按没有处理，不挡管理页。
  Future<List<MagnetLibraryRecord>> _loadMagnetLibraries() async {
    final loader = widget.magnetLibrariesLoader;
    if (loader != null) {
      try {
        return await loader();
      } catch (_) {
        return const [];
      }
    }
    try {
      final importedPath = await _source.importedDbPath();
      if (importedPath.isEmpty) return const [];
      final file = File(importedPath);
      if (!file.existsSync() || file.lengthSync() == 0) return const [];
      final db = await openDatabase(
        importedPath,
        readOnly: true,
        singleInstance: false,
      );
      try {
        return await SqfliteMagnetLibraryStore(db).listLibraries();
      } finally {
        await db.close();
      }
    } catch (_) {
      return const [];
    }
  }

  Future<void> _notifyLibraryChanged() async {
    final hook = widget.onLibraryChanged;
    if (hook != null) {
      await hook();
      return;
    }
    try {
      await SqfliteActressDatabase.instance.reloadIfChanged(force: true);
    } catch (_) {
      // 重读失败不挡管理页：读库层下次打开会按生效路径再试。
    }
  }

  /// 外置文件导入激活：走导入服务的 .db 同一条链（结构校验
  /// ＋拷入导入库＋落激活记录），外置文件只读不写。
  Future<void> _importExternal() async {
    if (_externalImporting) return;
    setState(() {
      _externalImporting = true;
      _localMessage = null;
      _localError = null;
    });
    try {
      final outcome = await _importService.importExternalFile(
        closeDatabase: () => SqfliteActressDatabase.instance.close(),
      );
      if (!mounted) return;
      setState(() {
        _externalImporting = false;
        if (outcome.ok) {
          _localMessage = outcome.videos > 0
              ? '外置库导入成功，已激活：${outcome.videos} 部作品'
              : '外置库导入成功，已激活';
          _localError = null;
        } else {
          _localError = outcome.error ?? '导入失败';
        }
      });
      if (outcome.needsReload) await _notifyLibraryChanged();
      if (!outcome.ok &&
          (_status?.externalNeedsPermission == true ||
              ActressMytvBind.instance.current?.needsPermission == true)) {
        _suppressNextBindPermissionPrompt = true;
        await AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.externalLibrary,
        );
        if (!mounted) return;
      }
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _externalImporting = false;
        _localError = '导入失败：${importFailureZh(e)}';
      });
      if (isAllFilesAccessDeniedError(e)) {
        await AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.externalLibrary,
        );
      }
    }
  }

  /// 清理过期播放链接（2027-01-01 用户令）：先分批扫描
  /// 全库过期线路数，确认后批量删除。只动生效库（导入
  /// 槽），外置/挂载只读库不碰；只删已过期，无时效与
  /// 未过期线路保留，口径见 actress_expired_play_url_purge。
  Future<void> _purgeExpiredPlayUrls() async {
    if (_expiryPurgeBusy) return;
    final scanner =
        widget.expiredPlayUrlScanner ??
        (({void Function(int, int)? onProgress}) =>
            _defaultExpiredPurger.scan(onProgress: onProgress));
    final purger =
        widget.expiredPlayUrlPurger ??
        (({void Function(int, int)? onProgress}) =>
            _defaultExpiredPurger.deleteExpired(onProgress: onProgress));
    void progress(int scanned, int total) {
      if (!mounted) return;
      setState(() {
        _expiryPurgeProgress = total > 0
            ? '正在扫描播放链接 $scanned/$total…'
            : '正在扫描播放链接…';
      });
    }

    setState(() {
      _expiryPurgeBusy = true;
      _expiryPurgeProgress = '正在扫描播放链接…';
      _localMessage = null;
      _localError = null;
    });
    try {
      final scan = await scanner(onProgress: progress);
      if (!mounted) return;
      if (scan.lines <= 0) {
        setState(() {
          _localMessage = '没有已过期的播放链接，不用清理';
          _localError = null;
        });
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => XpAlertDialog(
          backgroundColor: Neon.surface,
          title: Text('清理过期播放链接', style: TextStyle(color: Neon.text)),
          content: Text(
            '全库共 ${scan.lines} 条已过期的播放链接（涉及 ${scan.works} 部作品），'
            '将全部删除。无时效和未过期的线路保留，删掉的链接不能恢复。',
            style: TextStyle(color: Neon.textDim),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              key: const ValueKey('dual-expiry-purge-confirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('删除', style: TextStyle(color: Neon.pink)),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      final deleted = await purger(onProgress: progress);
      if (!mounted) return;
      setState(() {
        _localMessage = '已删除 $deleted 条过期播放链接';
        _localError = null;
      });
      await _notifyLibraryChanged();
      await _refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _localError =
            '清理过期链接失败：${error is StateError ? error.message : '库读写失败'}';
      });
    } finally {
      if (mounted) {
        setState(() {
          _expiryPurgeBusy = false;
          _expiryPurgeProgress = null;
        });
      }
    }
  }

  /// 清理过期播放链接入口块：与爬取区同款容器，按钮＋
  /// 说明＋扫描进度行。
  Widget _expiryPurgeSection() {
    return Container(
      key: const ValueKey('expiry-purge-section'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Neon.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Neon.violet.withValues(alpha: .45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '清理过期播放链接',
                  style: TextStyle(
                    color: Neon.text,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              OutlinedButton(
                key: const ValueKey('dual-expiry-purge'),
                onPressed: _expiryPurgeBusy
                    ? null
                    : () => unawaited(_purgeExpiredPlayUrls()),
                child: Text(_expiryPurgeBusy ? '处理中…' : '扫描清理'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '只删已过期的本地播放链接，无时效和未过期的保留；'
            '只动已激活的导入库，外置和挂载库不碰。',
            style: TextStyle(color: Neon.textDim, fontSize: 12),
          ),
          if (_expiryPurgeProgress != null) ...[
            const SizedBox(height: 6),
            Text(
              _expiryPurgeProgress!,
              style: TextStyle(color: Neon.textDim, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _deleteImported() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        backgroundColor: Neon.surface,
        title: Text('删除导入库', style: TextStyle(color: Neon.text)),
        content: Text(
          '删除后演员库回到未激活状态，要重新导入才能用。外置库不受影响（它只是导入来源）。',
          style: TextStyle(color: Neon.textDim),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('dual-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('删除', style: TextStyle(color: Neon.pink)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _source.deleteImported();
    await _notifyLibraryChanged();
    if (!mounted) return;
    setState(() {
      _localMessage = '导入库已删除，演员库已回到未激活状态';
      _localError = null;
    });
    await _refresh();
  }

  /// 在线条目装载：进页一次（失败可重试）。只读仓库索引，
  /// 失败只落本行错误态，不挡本页其他任何功能。
  Future<void> _loadOnlineEntry() async {
    setState(() {
      _onlineEntryLoading = true;
      _onlineEntryError = null;
    });
    try {
      final entry =
          await (widget.onlineEntryLoader ??
              ActressDbMarketImport.loadOnlineEntry)();
      if (!mounted) return;
      setState(() {
        _onlineEntry = entry;
        _onlineEntryLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _onlineEntryLoading = false;
        _onlineEntryError = '仓库信息没读到（${importFailureZh(e)}），在线导入暂时不可用，本地导入不受影响';
      });
    }
  }

  Future<void> _loadAccessMode() async {
    final mode = await ActressDbAccessModeStore.load();
    if (!mounted) return;
    setState(() => _accessMode = mode);
    unawaited(_loadRemoteStatus());
  }

  /// 远程分片状态：只读清单报版号/计数，读不到明说（分片
  /// 未发布或网络问题），不挡加载路。测试装配不打网络。
  Future<void> _loadRemoteStatus() async {
    if (widget.onlineEntryLoader != null) return;
    try {
      final manifest = await ActressDbRemoteClient.instance.manifest();
      if (!mounted) return;
      setState(
        () => _remoteStatus =
            '远程分片 ${manifest.version} · 作品 ${manifest.works} · '
            '女优 ${manifest.actresses}，查询只拉命中的分片',
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _remoteStatus = '远程分片暂时读不到（未发布或网络问题），加载路不受影响');
    }
  }

  Future<void> _setAccessMode(ActressDbAccessMode mode) async {
    setState(() => _accessMode = mode);
    await ActressDbAccessModeStore.save(mode);
    if (mode.allowsRemote) unawaited(_loadRemoteStatus());
  }

  /// 在线导入发起：与本地导入同一台任务机、同一装配的统一
  /// 分发器——进度窗、结果行、成功后刷新都走本页既有订阅，
  /// 这里只管发起与互斥提示。任务机已在跑时 start 回
  /// false，不重复发起、给中文提示。
  Future<void> _startOnlineDbImport() async {
    final entry = _onlineEntry;
    if (entry == null || _job.running) return;
    final starter = widget.onlineImportStarter;
    final bool started;
    if (starter != null) {
      started = await starter(entry);
    } else {
      final dispatch = UnifiedImportDispatch(
        source: _source,
        importService: _importService,
        siteLibrary: _siteLibrary,
        onLibraryChanged: _notifyLibraryChanged,
      );
      // 与本地导入同口径：上一轮按过的取消不带进这一次。
      _jobService.clearCancel();
      try {
        started = await ActressDbMarketImport.start(
          entry: entry,
          jobService: _jobService,
          dispatch: dispatch,
        );
      } on StateError catch (e) {
        // 版本/鉴权两道门挡住：明说原因，不假装已发起。
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(e.message)));
        }
        return;
      }
    }
    if (!mounted) return;
    if (!started) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已有导入正在进行，在本页就能看进度，不用重复点')));
    }
  }

  /// 统一导入口（2026-11-28 统一导入口批）：全页唯一的本地

  /// 导出当前导入库（2026-12-12 用户令：「在线导入也要支
  /// 持导出」）：在线导入与本地导入落同一个导入库槽，导出
  /// 整份拷成 .db 到 MYTV/db（文件名带版本/条数＋说明
  /// txt），成功弹结果窗可分享；没导入库时中文提示。导出
  /// 只读原库，失败原库不动。
  Future<void> _exportImportedDb() async {
    if (_exportingDb || _job.running) return;
    final info = _status?.infoOf(ActressDbSlot.imported);
    if (info == null || !info.exists || info.dbPath.isEmpty) {
      setState(() {
        _localError = '还没有导入的数据库，先在线导入或本地导入再导出';
        _localMessage = null;
      });
      return;
    }
    setState(() {
      _exportingDb = true;
      _localMessage = null;
      _localError = null;
    });
    try {
      final outDir =
          await (widget.exportDirectoryProvider ??
              _importService.mytvDbDirectory)();
      final result =
          await (widget.dbExporter ?? const ActressImportedDbExporter())
              .exportCopy(
                dbPath: info.dbPath,
                outDir: outDir,
                version: _status?.activation?.libraryVersion ?? '',
                works: _works[ActressDbSlot.imported] ?? 0,
              );
      if (!mounted) return;
      setState(() {
        _exportingDb = false;
        if (result.ok) {
          _localMessage =
              '已导出 ${result.rows} 部作品（${_formatSize(result.bytes)}）：${result.path}';
          _localError = null;
        } else {
          _localError = result.error ?? '导出失败，原数据库没动';
        }
      });
      if (result.ok && result.path != null) {
        await _showExportDone(result);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _exportingDb = false;
        _localError = '导出失败：${importFailureZh(e)}，原数据库没动';
      });
    }
  }

  Future<void> _showExportDone(ActressExportResult result) async {
    final share = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('导出完成'),
        content: Text(
          '已导出 ${result.rows} 部作品（${_formatSize(result.bytes)}）\n'
          '${result.path}\n'
          '旁边有同名 .txt 说明（版本/条数）。导回时把 .db 放进 '
          'MYTV/db 挂载/导入即可。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('知道了'),
          ),
          TextButton(
            key: const ValueKey('db-export-share'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('分享文件'),
          ),
        ],
      ),
    );
    if (share != true || result.path == null) return;
    try {
      await share_plus.Share.shareXFiles([
        share_plus.XFile(result.path!),
      ], subject: '女优库导出');
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _localError = '分享面板打不开，文件已在上面路径里';
      });
    }
  }

  /// 文件导入入口（在线导入是另一条入口、同一台分发，见
  /// [_startOnlineDbImport]）。点开选文件页（MYTV/db 全部可导文件＋页尾「选择其他
  /// 文件」），选定后由 [UnifiedImportSniffer] 按内容认库，再
  /// 分发到各自原有的导入尾段（女优/磁力走原导入链；合并文件
  /// 走整库导入；单独的站点文件不再导入——站点已内置，只给
  /// 提示）。原先散在三个区的六个导入按钮已全撤。
  Future<void> _startUnifiedImport() async {
    if (_anyImporting) return;
    final List<({String name, String path, int sizeBytes})> files;
    try {
      files = await _importService.listMytvDbImportFiles();
    } catch (e) {
      if (!mounted) return;
      if (isAllFilesAccessDeniedError(e)) {
        await AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.mytvBind,
        );
        return;
      }
      setState(() {
        _localUnifiedError = '导入失败：${importFailureZh(e)}';
      });
      return;
    }
    if (!mounted) return;
    // 目录能打开但列表为空、且绑定已明确说是权限问题时，不再
    // 只把用户送进空列表猜原因：先主动提醒，授权后重新点导入。
    if (files.isEmpty && _status?.externalNeedsPermission == true) {
      await AllFilesAccessPromptCoordinator.instance.maybeShow(
        context,
        scene: AllFilesAccessPromptScene.mytvBind,
      );
      return;
    }
    final result = await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => UnifiedImportListPage(files: files),
      ),
    );
    if (!mounted || result == null) return;
    if (result == UnifiedImportListPage.pickOtherFile) {
      await _pickOtherFileForUnifiedImport();
      return;
    }
    final file = result as ({String name, String path, int sizeBytes});
    await _runUnifiedImport(
      path: file.path,
      sourceName: file.name,
      deleteAfter: false,
    );
  }

  /// 统一口里的次要方式：系统选择器选其他位置的文件。选中先
  /// 拷进收件文件再认库分发，导完删收件副本。
  ///
  /// 导入加固批（2026-12-01）：原先走 file_selector 的
  /// openFile——安卓实现选文件时整本读进内存，只适合小文件、
  /// GB 级点选即爆；改走 SAF 原生 pickFile＋copyDocument 流
  /// 式拷贝，大文件与 MYTV/db 直读同级，临时授权拷完即放。
  /// 选择器不再按扩展名预筛（.sql 没有公认 MIME、按类型筛
  /// 会把文件藏掉），认库本来就按内容嗅探，选错当场给中文
  /// 结果。
  Future<void> _pickOtherFileForUnifiedImport() async {
    if (_anyImporting) return;
    final access = ActressStorageAccess.instance;
    final pickedMap = await access.pickFile();
    final uri = pickedMap?['uri']?.toString() ?? '';
    if (uri.isEmpty) return; // 没选/选择器打不开：按没选处理。
    final name = pickedMap?['name']?.toString() ?? '';
    // 拷贝收件文件段保活（2026-12-21 用户令：导入时切后台/
    // 切界面会失败）：GB 级拷贝要几分钟，此前这段没有任何
    // 原生承载、且拷完见页面已销毁就直接 return、导入根本
    // 没开始。现拷贝前持有前台保活计数，拷贝→认库→导入
    // 全程计数不归零、服务不停；页面销毁也不中止，任务由
    // ImportJobService 持有跑完，结果走通知与状态机。
    final keepAlive = ImportKeepAlive.shared;
    unawaited(keepAlive.acquire('正在读取所选数据库文件：$name'));
    var keepAliveOk = false;
    try {
      File inbox;
      try {
        inbox = await _importService.inboxFileFor(
          name.isEmpty ? 'picked_file' : name,
        );
        await access.copyDocument(uri, inbox.path);
      } catch (e) {
        await ActressMytvBind.instance.releaseTemporaryGrants();
        if (!mounted) return;
        setState(() {
          _localUnifiedError = '导入失败：${importFailureZh(e)}';
        });
        return;
      }
      await ActressMytvBind.instance.releaseTemporaryGrants();
      await _runUnifiedImport(
        path: inbox.path,
        sourceName: name,
        deleteAfter: true,
      );
      keepAliveOk = _jobService.state.value.phase == ImportJobPhase.succeeded;
    } finally {
      unawaited(
        keepAlive.release(
          success: keepAliveOk,
          text: keepAliveOk ? '数据库导入完成' : '数据库导入失败',
        ),
      );
    }
  }

  /// 发起统一导入：认库＋分发整体在 [UnifiedImportDispatch]
  /// 里、由 [ImportJobService] 驱动（与页面解绑）。页面只把
  /// 本页注入的服务依赖交给分发器，进度与结果订阅服务状态。
  Future<void> _runUnifiedImport({
    required String path,
    required String sourceName,
    required bool deleteAfter,
  }) async {
    if (_job.running) return;
    if (mounted) {
      setState(() {
        _localUnifiedError = null;
        _localMessage = null;
        _localError = null;
      });
    }
    final dispatch = UnifiedImportDispatch(
      source: _source,
      importService: _importService,
      siteLibrary: _siteLibrary,
      onLibraryChanged: _notifyLibraryChanged,
    );
    // 新一轮导入：上一轮按过的取消不许带到这一次来。
    _jobService.clearCancel();
    await _jobService.start(
      sourceName: sourceName,
      runner: (onProgress, isCancelled) => dispatch.run(
        path: path,
        sourceName: sourceName,
        deleteAfter: deleteAfter,
        onProgress: onProgress,
        isCancelled: isCancelled,
      ),
    );
  }

  /// 一键批量进度文案：页面已切走/销毁时只记值不 setState，
  /// 批量本身照跑（2026-12-21 后台导入批）。
  void _setOneTapLabel(String? label) {
    _oneTapLabel = label;
    if (mounted) setState(() {});
  }

  /// 一键处理 MYTV/db（2026-12-13 用户令，2026-12-15 改格式分流）：
  /// 自动挂载目录、自动扫文件，然后按后缀分两路走——
  /// `.sql` / `.sql.gz` 才是导入件，逐份认库导入；
  /// `.db` / `.db.gz` 是现成库，只登记路径挂载直读，不搬数据。
  /// 成功失败都逐份记账，一份失败不挡后面。文件路径固定走手机根的
  /// MYTV/db，不经系统选择器，GB 级文件一字节不先进内存。
  Future<void> _startOneTapImportAll() async {
    if (_anyImporting) return;
    setState(() {
      _localUnifiedError = null;
      _localMessage = null;
      _localError = null;
      _oneTapResult = null;
      _oneTapLabel = '正在挂载 MYTV/db…';
    });
    // ① 自动挂载：建目录＋拿目录读授权（没授权会弹一次系统提示，
    //    授权回来再点一次即可）。
    var needsPermission = false;
    try {
      final bind = await ActressMytvBind.instance.ensureBound(refresh: true);
      needsPermission = bind.needsPermission;
    } catch (_) {
      // 绑定失败也继续试一次列目录：有权限的话照样能导。
    }
    if (!mounted) return;
    // ② 自动扫目录：按后缀分成两组——.sql 是「导入件」，.db 是
    //    「现成库」，只挂载直读，不再当导入件搬一遍数据
    //    （2026-12-15 用户令：格式按 sql / db 分开，db 别当导入）。
    List<({String name, String path, int sizeBytes})> sqlFiles;
    List<({String name, String path, int sizeBytes})> dbFiles;
    try {
      sqlFiles = await _importService.listMytvDbImportFiles();
      dbFiles = await _importService.listMytvDbMountFiles();
    } catch (e) {
      if (!mounted) return;
      setState(() => _oneTapLabel = null);
      if (isAllFilesAccessDeniedError(e)) {
        await AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.mytvBind,
        );
        return;
      }
      setState(() => _localUnifiedError = '导入失败：${importFailureZh(e)}');
      return;
    }
    if (!mounted) return;
    if (sqlFiles.isEmpty && dbFiles.isEmpty) {
      setState(() => _oneTapLabel = null);
      if (needsPermission) {
        await AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.mytvBind,
        );
        return;
      }
      setState(
        () => _oneTapResult =
            'MYTV/db 里没有可处理的文件：'
            '放 .sql(或 .sql.gz)会导入，放 .db 会挂载直读',
      );
      return;
    }
    // 整批开头清一次取消痕迹：上一轮按过的取消不许带到这一轮。
    _jobService.clearCancel();
    // 整批保活（2026-12-21 后台导入批）：挂载/换域名/逐份
    // 导入全程持有前台保活计数，份与份之间服务不停；切到
    // 别的应用或别的界面批量照跑，不再因页面销毁整批中止
    // （此前循环里每份都查 mounted，用户一切走剩下的全不导）。
    final keepAlive = ImportKeepAlive.shared;
    unawaited(keepAlive.acquire('正在一键处理 MYTV/db 数据库…'));
    var batchOk = false;
    try {
      batchOk = await _runOneTapBatch(dbFiles, sqlFiles);
    } finally {
      unawaited(
        keepAlive.release(
          success: batchOk,
          text: batchOk ? '数据库一键处理完成' : '数据库一键处理未完成',
        ),
      );
    }
  }

  /// 一键批量本体（挂载 .db＋逐份导 .sql）：与页面生命周期
  /// 解绑，页面销毁只停文案刷新、不停批量。回 true＝整批
  /// 跑完（个别失败已记账进汇总文案）。
  Future<bool> _runOneTapBatch(
    List<({String name, String path, int sizeBytes})> dbFiles,
    List<({String name, String path, int sizeBytes})> sqlFiles,
  ) async {

    // ③ 先挂载 .db：只登记路径、直读原库，一字节不拷、一秒不搬。
    var mountedCount = 0;
    var alreadyMounted = 0;
    final mountFailed = <String>[];
    for (var i = 0; i < dbFiles.length; i++) {
      final f = dbFiles[i];
      _setOneTapLabel('正在挂载 ${i + 1}/${dbFiles.length}：${f.name}');
      try {
        final before = _mountEntries.length;
        final next = await _mountStore.mount(f.path);
        if (next.length > before) {
          mountedCount++;
        } else {
          alreadyMounted++;
        }
      } catch (e) {
        mountFailed.add('${f.name}（${importFailureZh(e)}）');
      }
    }
    await _refreshMounts();
    // ③' 挂上来的 .db 如果还是老域名，照上次用过的域名自动补换
    //    （2026-12-07 用户令：重新挂载不该再让用户手换一遍）。
    var autoHealed = 0;
    var autoHealedRows = 0;
    for (final f in dbFiles) {
      final outcome = await _autoReapplyLinks(f.path);
      if (outcome != null) {
        autoHealed++;
        autoHealedRows += outcome.totalChanged;
      }
    }
    // ④ 再导 .sql：逐份认库导入，合并库 / 女优库 / 磁力库按内容
    //    自动分路，站点库按原口径跳过（已内置）。
    var ok = 0;
    var skipped = 0;
    var cancelled = false;
    final failed = <String>[];
    for (var i = 0; i < sqlFiles.length; i++) {
      final f = sqlFiles[i];
      if (_jobService.cancelRequested) {
        cancelled = true;
        break;
      }
      _setOneTapLabel('正在导入 ${i + 1}/${sqlFiles.length}：${f.name}');
      final dispatch = UnifiedImportDispatch(
        source: _source,
        importService: _importService,
        siteLibrary: _siteLibrary,
        onLibraryChanged: _notifyLibraryChanged,
      );
      await _jobService.start(
        sourceName: f.name,
        runner: (onProgress, isCancelled) => dispatch.run(
          path: f.path,
          sourceName: f.name,
          deleteAfter: false,
          onProgress: onProgress,
          isCancelled: isCancelled,
        ),
      );
      if (_jobService.cancelRequested) {
        cancelled = true;
        break;
      }
      final st = _jobService.state.value;
      if (st.phase == ImportJobPhase.succeeded) {
        if ((st.message ?? '').contains('不用单独导入')) {
          skipped++;
        } else {
          ok++;
        }
      } else {
        failed.add('${f.name}（${st.error ?? '未知原因'}）');
      }
      await _refresh();
    }
    // 汇总：挂载与导入分开报，用户一眼看得出 db 没被当导入件搬。
    final head = StringBuffer('一键处理完成：');
    head.write(sqlFiles.isEmpty ? '' : '导入 SQL $ok 个');
    if (dbFiles.isNotEmpty) {
      if (sqlFiles.isNotEmpty) head.write('，');
      head.write('挂载库 $mountedCount 个（直读原库，没搬数据）');
    }
    if (alreadyMounted > 0) head.write('，$alreadyMounted 个库本来就在挂载里');
    if (autoHealed > 0) {
      head.write('，$autoHealed 个库自动换了老域名（共 $autoHealedRows 行）');
    }
    if (skipped > 0) head.write('，跳过 $skipped 个（站点库已内置）');
    final problems = <String>[...failed, ...mountFailed];
    if (cancelled) {
      final remaining = sqlFiles.length - ok - skipped - failed.length;
      _oneTapLabel = null;
      _oneTapResult =
          '已取消：$head'
          '${remaining > 0 ? '，剩 $remaining 份 SQL 没导' : ''}'
          '（没导的原数据库没有改动，随时可以再点一次）';
      if (mounted) setState(() {});
      return false;
    }
    if (problems.isNotEmpty) {
      head.write('，失败 ${problems.length} 个：${problems.join('；')}');
    }
    _oneTapLabel = null;
    _oneTapResult = head.toString();
    if (mounted) setState(() {});
    return problems.isEmpty;
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    return Scaffold(
      backgroundColor: Neon.bg,
      appBar: AppBar(
        backgroundColor: Neon.bg,
        foregroundColor: Neon.text,
        title: const Text('数据库管理', style: TextStyle(fontSize: 17)),
      ),
      body: SafeArea(
        child: Stack(
          children: [
            ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                _importSection(),
                const SizedBox(height: 12),
                _crawlSection(),
                const SizedBox(height: 12),
                _expiryPurgeSection(),
                if (_lastFailure != null) ...[
                  const SizedBox(height: 10),
                  _failureCard(_lastFailure!),
                ],
                if (_message != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _message!,
                    key: const ValueKey('dual-message'),
                    style: TextStyle(color: Neon.cyan, fontSize: 13),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _error!,
                    key: const ValueKey('dual-error'),
                    style: TextStyle(color: Neon.pink, fontSize: 13),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '详细原因已存到 ${ImportDebugLog.pathHintZh}。',
                    style: TextStyle(color: Neon.textDim, fontSize: 12),
                  ),
                ],
                const SizedBox(height: 16),
                if (_loading || status == null)
                  Padding(
                    padding: EdgeInsets.only(top: 24),
                    child: Center(
                      child: Text(
                        '正在读取数据库状态…',
                        style: TextStyle(color: Neon.textDim),
                      ),
                    ),
                  )
                else ...[
                  if (!status.activated) ...[
                    Container(
                      key: const ValueKey('activation-guide'),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Neon.surface,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: Neon.pink.withValues(alpha: .55),
                        ),
                      ),
                      child: Text(
                        status.fallbackActive
                            ? '导入未成功，当前使用外置库兜底（只读）：'
                                  '演员库数据来自 MYTV/db/女优库.db，列表、'
                                  '详情、播放照常可用；导入成功后导入库会'
                                  '自动接管，兜底退场。'
                            : '演员库还没激活：导入一个女优库'
                                  '（.db / .sql）完成激活后才能用；也可以在'
                                  '下面外置库卡上点「导入激活」。',
                        style: TextStyle(color: Neon.textDim, fontSize: 12),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  _slotCard(
                    slot: ActressDbSlot.external,
                    title: '外置库（导入来源）',
                    subtitle:
                        'MYTV/db/女优库.db（导入来源；未激活时结构过关会自动兜底出数据，点导入激活可正式收编；只读，不会被改动）',
                    status: status,
                  ),
                  const SizedBox(height: 12),
                  _slotCard(
                    slot: ActressDbSlot.imported,
                    title: '导入库（已激活）',
                    subtitle: '通过本页导入激活的 .db / .sql 落成的库',
                    status: status,
                  ),
                ],
                _magnetMergedStatus(),
                const SizedBox(height: 12),
                _mountSection(),
              ],
            ),
            const WhosCrawlWindowHost(),
          ],
        ),
      ),
    );
  }

  /// 数据库管理页内的一键爬取入口：状态与开窗钮复用设置
  /// 弹窗同一块，窗口宿主挂在本页 Stack 顶层；不在渲染本页
  /// 时主动初始化爬取工作区。
  Widget _crawlSection() {
    return Container(
      key: const ValueKey('whos-crawl-manage-section'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: Neon.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Neon.violet.withValues(alpha: .45)),
      ),
      child: const WhosCrawlSection(
        popBeforeShow: false,
        initializeOnMount: false,
      ),
    );
  }

  /// 最近一次失败卡（2026-11-29 失败可见化批）：范围 + 时间
  /// + 中文原因，重启后仍显示；用户确认无碍后可手动清除。
  /// 原因在写入时已清洗，绝不含英文异常原文。
  Widget _failureCard(ImportFailureRecord failure) {
    final at = failure.at;
    String two(int v) => v.toString().padLeft(2, '0');
    final when =
        '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
    return Container(
      key: const ValueKey('last-import-failure'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Neon.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Neon.pink.withValues(alpha: .55)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '上次${failure.scopeZh}失败（$when）',
                  style: TextStyle(
                    color: Neon.text,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('last-import-failure-clear'),
                onPressed: () async {
                  await ImportFailureStore.clear();
                  if (mounted) setState(() => _lastFailure = null);
                },
                child: const Text('清除', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          Text(
            failure.reasonZh,
            style: TextStyle(color: Neon.textDim, fontSize: 12),
          ),
        ],
      ),
    );
  }

  /// 磁力状态行（2026-11-28 用户令：磁力不单独显示、绑定
  /// 数据库激活）：不再有独立的「磁力分类库」区块——磁力是
  /// 作品的属性，随这本数据库一起生效，状态只在这里跟随导
  /// 入库一行带出（分类数 + 登记作品数）；磁力链接本体在演
  /// 员库作品详情里看。没有磁力登记时整行不出。
  Widget _magnetMergedStatus() {
    if (_magnetLibraries.isEmpty) return const SizedBox.shrink();
    final works = _magnetLibraries.fold<int>(
      0,
      (sum, record) => sum + record.works,
    );
    return Padding(
      key: const ValueKey('magnet-merged-status'),
      padding: const EdgeInsets.only(top: 10, left: 4, right: 4),
      child: Text(
        '磁力已随数据库生效：${_magnetLibraries.length} 个分类 · '
        '登记作品 $works 部（磁力链接在演员库作品详情里看）',
        style: TextStyle(color: Neon.textDim, fontSize: 12),
      ),
    );
  }

  /// 统一导入区（2026-11-28 统一导入口批）：全页唯一的导入
  /// 入口区块。一个按钮点开选文件页，认库分发在软件里完成；
  /// 三个库的导入进度与汇总结果都显示在这一个口里。
  Widget _importSection() {
    return Container(
      key: const ValueKey('unified-import-section'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Neon.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Neon.violet.withValues(alpha: .45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '导入数据库',
            style: TextStyle(
              color: Neon.text,
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '所有数据都从这一个口导入：把文件放进 MYTV/db，点下面按钮选文件，'
            '软件会按文件内容自动认库。三库合并文件就是一整份数据库，'
            '一次导入、一次激活，演员库、磁力一起生效'
            '（会先做结构校验，导入失败时现有库原样不动）。'
            '站点已经内置在软件里，不用单独导入。'
            '文件不在 MYTV/db 里的小文件，在选文件页里点「选择其他文件」。',
            style: TextStyle(color: Neon.textDim, fontSize: 12),
          ),
          const SizedBox(height: 10),
          _onlineDbBlock(),
          if (_unifiedMessage != null) ...[
            const SizedBox(height: 8),
            Text(
              _unifiedMessage!,
              key: const ValueKey('unified-import-result'),
              style: TextStyle(color: Neon.cyan, fontSize: 13),
            ),
          ],
          if (_unifiedError != null &&
              _job.phase != ImportJobPhase.interrupted) ...[
            const SizedBox(height: 8),
            Text(
              _unifiedError!,
              key: const ValueKey('unified-import-error'),
              style: TextStyle(color: Neon.pink, fontSize: 13),
            ),
            const SizedBox(height: 4),
            Text(
              '详细原因已存到 ${ImportDebugLog.pathHintZh}，把这个文件发给开发者就能定点。',
              key: ValueKey('unified-import-debug-hint'),
              style: TextStyle(color: Neon.textDim, fontSize: 12),
            ),
          ],
          if (_job.phase == ImportJobPhase.interrupted) ...[
            const SizedBox(height: 8),
            Text(
              // 中断时若有进度检查点（2026-11-29 后台导入修
              // 复批：检查点随进行中标记落盘），把停在哪报出
              // 来，用户不用猜上次导到哪了。
              _job.progress == null
                  ? ImportJobService.interruptedHintZh
                  : '${ImportJobService.interruptedHintZh}'
                        '（上次停在约 '
                        '${(_job.progress!.fraction * 100).round()}%，'
                        '已处理 ${_job.progress!.statements} 条）',
              key: const ValueKey('unified-import-interrupted'),
              style: TextStyle(color: Neon.pink, fontSize: 13),
            ),
          ],
          if (_job.running) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: _job.progress == null || _job.progress!.kind == 'sniff'
                  ? null
                  : (_job.progress!.fraction).clamp(0, 1),
              color: Neon.cyan,
              backgroundColor: Neon.surfaceHigh,
            ),
            const SizedBox(height: 6),
            if (_job.progress == null || _job.progress!.kind == 'sniff') ...[
              Text(
                '正在认这份文件是什么库…',
                key: ValueKey('unified-import-sniffing'),
                style: TextStyle(color: Neon.textDim, fontSize: 12),
              ),
            ] else if (_job.progress!.kind == 'magnet') ...[
              Text(
                '正在导入磁力库…已处理 '
                '${_job.progress!.statements} 条'
                '（${(_job.progress!.fraction * 100).toStringAsFixed(0)}%）',
                key: const ValueKey('magnet-import-progress'),
                style: TextStyle(color: Neon.textDim, fontSize: 12),
              ),
            ] else ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _job.progress!.kind == 'site' &&
                              _job.progress!.statements == 0
                          ? '正在导入数据库…'
                          : '${_job.progress!.phaseLabel}…已处理 ${_job.progress!.statements} 条',
                      style: TextStyle(color: Neon.textDim, fontSize: 12),
                    ),
                  ),
                  TextButton(
                    key: ValueKey(
                      _job.progress!.kind == 'site'
                          ? 'site-import-cancel'
                          : 'dual-import-cancel',
                    ),
                    onPressed: () => _jobService.cancel(),
                    child: const Text('取消'),
                  ),
                ],
              ),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: const ValueKey('dual-import-button'),
                onPressed: null,
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: const Text('导入进行中…'),
              ),
            ),
          ] else ...[
            if (_job.phase == ImportJobPhase.succeeded ||
                _job.phase == ImportJobPhase.failed ||
                _job.phase == ImportJobPhase.interrupted)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const ValueKey('unified-import-dismiss'),
                  onPressed: () => _jobService.dismissResult(),
                  child: const Text('关闭提示'),
                ),
              ),
            if (_oneTapLabel != null) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Neon.cyan,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _oneTapLabel!,
                      key: const ValueKey('one-tap-import-label'),
                      style: TextStyle(color: Neon.cyan, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ],
            if (_oneTapResult != null) ...[
              const SizedBox(height: 6),
              Text(
                _oneTapResult!,
                key: const ValueKey('one-tap-import-result'),
                style: TextStyle(color: Neon.cyan, fontSize: 13),
              ),
            ],
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('one-tap-import-button'),
                onPressed: _anyImporting ? null : _startOneTapImportAll,
                icon: const Icon(Icons.flash_on_rounded, size: 18),
                label: const Text('一键导入 SQL（.db 自动挂载直读）'),
                style: FilledButton.styleFrom(
                  backgroundColor: Neon.cyan.withValues(alpha: .22),
                  foregroundColor: Neon.cyan,
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: const ValueKey('dual-import-button'),
                onPressed: _startUnifiedImport,
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: const Text('从 MYTV/db 导入'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 在线数据库（插件仓库）块（2026-12-05 在线导入对齐批，
  /// 与凡人口径一致）：进页装载条目，行内显示官方数据库包
  /// 的版号值与大小；已激活的正是这一版时明示不用重复导
  /// 入；装载失败只禁这一路（中文原因＋重试），本地导入照
  /// 常。点「在线导入」后进度走本页既有任务订阅（进度条＋
  /// 自动进度窗），不在本块另造一套。
  Widget _onlineDbBlock() {
    final entry = _onlineEntry;
    final currentVersion = _status?.activation?.libraryVersion ?? '';
    final isCurrent =
        entry != null &&
        entry.version.isNotEmpty &&
        currentVersion == entry.version;
    return Container(
      key: const ValueKey('db-online-section'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Neon.surfaceHigh,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '在线数据库（插件仓库）',
            style: TextStyle(
              color: Neon.text,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          // 双路选择：加载（整包下到本地）与远程读取（只拉
          // 分片）意思不同、都保留，自动档两路都用。
          Wrap(
            key: const ValueKey('db-access-mode'),
            spacing: 6,
            children: [
              for (final mode in ActressDbAccessMode.values)
                ChoiceChip(
                  key: ValueKey('db-access-mode-${mode.id}'),
                  label: Text(mode.label),
                  selected: _accessMode == mode,
                  onSelected: (_) => unawaited(_setAccessMode(mode)),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            _accessMode.description,
            style: TextStyle(color: Neon.textDim, fontSize: 12),
          ),
          if (_accessMode.allowsRemote && _remoteStatus != null) ...[
            const SizedBox(height: 2),
            Text(
              _remoteStatus!,
              key: const ValueKey('db-remote-status'),
              style: TextStyle(color: Neon.textDim, fontSize: 12),
            ),
          ],
          const SizedBox(height: 4),
          if (_onlineEntryLoading)
            Text(
              '正在读取仓库信息…',
              key: ValueKey('db-online-entry-info'),
              style: TextStyle(color: Neon.textDim, fontSize: 12),
            )
          else if (_onlineEntryError != null) ...[
            Text(
              _onlineEntryError!,
              key: const ValueKey('db-online-entry-info'),
              style: TextStyle(color: Neon.pink, fontSize: 12),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('db-online-retry'),
                onPressed: () => unawaited(_loadOnlineEntry()),
                child: const Text('重试'),
              ),
            ),
          ] else if (entry == null)
            Text(
              '仓库里暂时没有数据库包，在线导入不可用（本地导入不受影响）',
              key: ValueKey('db-online-entry-info'),
              style: TextStyle(color: Neon.textDim, fontSize: 12),
            )
          else ...[
            Text(
              '官方数据库包 ${entry.version} · 大小 ${_onlineSizeText(entry.size)}',
              key: const ValueKey('db-online-entry-info'),
              style: TextStyle(color: Neon.text, fontSize: 12),
            ),
            if (isCurrent) ...[
              const SizedBox(height: 2),
              Text(
                '当前导入的就是这一版，不用重复导入',
                style: TextStyle(color: Neon.cyan, fontSize: 12),
              ),
            ],
            const SizedBox(height: 2),
            Text(
              '进演员库会自动加载在线数据库、不用导入；这里可手动立即更新。自己导入的库不会被自动覆盖。',
              style: TextStyle(color: Neon.textDim, fontSize: 12),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  key: const ValueKey('db-online-export-button'),
                  onPressed: (_job.running || _exportingDb)
                      ? null
                      : () => unawaited(_exportImportedDb()),
                  icon: const Icon(Icons.upload_rounded, size: 18),
                  label: Text(_exportingDb ? '导出中…' : '导出当前库'),
                ),
                TextButton.icon(
                  key: const ValueKey('db-online-import-button'),
                  onPressed: _job.running
                      ? null
                      : () => unawaited(_startOnlineDbImport()),
                  icon: const Icon(Icons.cloud_download_rounded, size: 18),
                  label: const Text('在线导入'),
                ),
              ],
            ),
          ],
          // 在线条目没读到/仓库没包时导出照样可用：导的是已
          // 导入的库，与在线路通不通无关。
          if (entry == null || _onlineEntryError != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: const ValueKey('db-online-export-button'),
                onPressed: (_job.running || _exportingDb)
                    ? null
                    : () => unawaited(_exportImportedDb()),
                icon: const Icon(Icons.upload_rounded, size: 18),
                label: Text(_exportingDb ? '导出中…' : '导出当前库'),
              ),
            ),
        ],
      ),
    );
  }

  /// 索引登记大小的人话形态（与凡人行同口径：MB 一位小数）。
  String _onlineSizeText(int bytes) {
    if (bytes <= 0) return '未知';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Widget _slotCard({
    required ActressDbSlot slot,
    required String title,
    required String subtitle,
    required ActressDbSourceStatus status,
  }) {
    final info = status.infoOf(slot);
    final isCurrent = status.isEffective(slot);
    final works = _works[slot];
    return Container(
      key: ValueKey('dual-card-${slot.wire}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Neon.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isCurrent
              ? Neon.cyan.withValues(alpha: .7)
              : Neon.violet.withValues(alpha: .45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.storage_rounded, color: Neon.textDim, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: Neon.text,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (isCurrent)
                Container(
                  key: ValueKey('dual-current-${slot.wire}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Neon.cyan.withValues(alpha: .18),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '当前使用中',
                    style: TextStyle(color: Neon.cyan, fontSize: 11),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(subtitle, style: TextStyle(color: Neon.textFaint, fontSize: 11)),
          const SizedBox(height: 8),
          Text(
            '状态：${info.statusText}'
            ' · 作品数：${works ?? '—'}'
            ' · 大小：${info.exists ? _formatSize(info.sizeBytes) : '—'}'
            ' · 修改时间：${info.modified == null ? '—' : _formatTime(info.modified!)}',
            style: TextStyle(color: Neon.textDim, fontSize: 12),
          ),
          if (slot == ActressDbSlot.imported) ...[
            const SizedBox(height: 4),
            Text(
              status.activated
                  ? '激活：已激活 · ${status.activation!.describe}'
                  : status.fallbackActive
                  ? '激活：未激活（当前由外置库兜底出数据，导入成功后自动接管）'
                  : '激活：未激活（导入成功后自动激活）',
              key: const ValueKey('dual-activation-line'),
              style: TextStyle(
                color: status.activated ? Neon.cyan : Neon.textDim,
                fontSize: 12,
              ),
            ),
          ],
          if (slot == ActressDbSlot.external && info.exists) ...[
            const SizedBox(height: 4),
            Text(
              '这个文件是导入来源：点下面「导入激活」会校验结构并拷进导入库正式生效；'
              '未激活时只要它结构过关，演员库会自动拿它只读兜底出数据。'
              '它显示的作品数和修改时间是这份文件本身的；'
              '老库也能直接导入，不用换文件。',
              style: TextStyle(color: Neon.textFaint, fontSize: 11),
            ),
          ],
          if (info.dbPath.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              info.dbPath,
              style: TextStyle(color: Neon.textFaint, fontSize: 11),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              if (slot == ActressDbSlot.external && info.exists)
                OutlinedButton(
                  key: const ValueKey('dual-import-external'),
                  onPressed: _anyImporting ? null : _importExternal,
                  child: const Text('导入激活'),
                ),
              if (slot == ActressDbSlot.imported && info.exists)
                OutlinedButton(
                  key: const ValueKey('dual-delete-imported'),
                  onPressed: _deleteImported,
                  child: Text('删除导入库', style: TextStyle(color: Neon.pink)),
                ),
              if (slot == ActressDbSlot.imported && info.exists)
                OutlinedButton(
                  key: const ValueKey('dual-export-imported'),
                  onPressed: (_job.running || _exportingDb)
                      ? null
                      : () => unawaited(_exportImportedDb()),
                  child: Text(_exportingDb ? '导出中…' : '导出数据库'),
                ),
              if (slot == ActressDbSlot.imported &&
                  info.exists &&
                  info.dbPath.isNotEmpty)
                OutlinedButton(
                  key: const ValueKey('dual-rewrite-host-imported'),
                  onPressed: () => unawaited(
                    _showLinkRewrite(
                      name: title,
                      dbPath: info.dbPath,
                      isImported: true,
                    ),
                  ),
                  child: const Text('更换播放源码链接'),
                ),
              if (slot == ActressDbSlot.external && Platform.isAndroid) ...[
                OutlinedButton(
                  key: const ValueKey('dual-grant-folder'),
                  onPressed: () async {
                    final granted = await ActressMytvBind.instance
                        .grantFolderAccess();
                    if (!mounted) return;
                    setState(() {
                      _localMessage = granted
                          ? '已取得文件夹授权，正在重新读取'
                          : '没有选择文件夹，或系统选择器打不开';
                      _localError = null;
                    });
                    if (granted) {
                      await ActressMytvBind.instance.ensureBound(refresh: true);
                      await _notifyLibraryChanged();
                    }
                    await _refresh();
                  },
                  child: const Text('授权文件夹读取'),
                ),
                OutlinedButton(
                  key: const ValueKey('dual-grant-file'),
                  onPressed: () async {
                    final granted = await ActressMytvBind.instance
                        .grantFileAccess();
                    if (!mounted) return;
                    setState(() {
                      _localMessage = granted
                          ? '已取得文件授权，正在重新读取'
                          : '没有选择文件，或系统选择器打不开';
                      _localError = null;
                    });
                    if (granted) {
                      await ActressMytvBind.instance.ensureBound(refresh: true);
                      await _notifyLibraryChanged();
                    }
                    await _refresh();
                  },
                  child: const Text('授权单个数据库文件'),
                ),
                OutlinedButton(
                  key: const ValueKey('dual-grant-all-files'),
                  onPressed: () async {
                    final opened = await ActressMytvBind.instance
                        .requestPermission();
                    if (!mounted) return;
                    setState(() {
                      _localMessage = allFilesAccessFeedback(opened: opened);
                      _localError = null;
                    });
                    if (opened) {
                      await ActressMytvBind.instance.ensureBound(refresh: true);
                      await _notifyLibraryChanged();
                    }
                    await _refresh();
                  },
                  child: const Text('开启所有文件访问权限'),
                ),
              ],
            ],
          ),
          if (slot == ActressDbSlot.imported &&
              info.exists &&
              info.dbPath.isNotEmpty) ...[
            const SizedBox(height: 8),
            _DeadlinkEntryStatus(
              key: const ValueKey('dual-deadlink-status-imported'),
              center: _deadlinkCenter,
              dbPath: info.dbPath,
              libraryName: title,
              outlined: true,
              repository: widget.repository,
              onRunFinished: () async {
                await _notifyLibraryChanged();
                await _refresh();
              },
            ),
          ],
        ],
      ),
    );
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String _formatTime(DateTime time) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }
}

/// 「更换播放源码链接」的后台任务中心（2027-01 用户令：弹窗
/// 右上角小化/关闭要真能用，小化之后转换得在后台接着跑）。
///
/// 病根是任务长在弹窗 State 里：窗一关 State 就没了，`await`
/// 之后的收尾（报结果、刷新列表）全断，用户看到的就是「换个
/// 域名还得盯着窗不许动」。这里把任务提到弹窗生命周期之外，
/// 弹窗只是它的一个观察者——窗小化、关掉，写库照跑，跑完照
/// 回调宿主收尾；再点进来还能看到上一次的结果。
class LinkHostSwapHub extends ChangeNotifier {
  LinkHostSwapHub._();

  static final LinkHostSwapHub instance = LinkHostSwapHub._();

  /// 正在跑的那份库（null = 空闲）。
  String? runningDbPath;

  /// 最近一次跑的是哪份库（跑完也留着，供弹窗回看结果）。
  String? lastDbPath;

  LinkHostSwapOutcome? outcome;
  String? error;

  /// 换域名进度（已改行数/总行数，大库分批提交实时报）。
  var progressDone = 0;
  var progressTotal = 0;

  void updateProgress(int done, int total) {
    progressDone = done;
    progressTotal = total;
    notifyListeners();
  }

  bool get running => runningDbPath != null;

  bool isRunningFor(String dbPath) => runningDbPath == dbPath;

  /// 新一轮开跑前清掉上一轮结果（正在跑的时候不清）。
  void clearResult() {
    if (running) return;
    lastDbPath = null;
    outcome = null;
    error = null;
    progressDone = 0;
    progressTotal = 0;
    notifyListeners();
  }

  /// 起一次换域名。同一时刻只跑一个（写库是单事务的活，
  /// 并发跑会互相踩备份）。
  Future<void> start({
    required String dbPath,
    required Future<LinkHostSwapOutcome> Function() run,
    required void Function(LinkHostSwapOutcome outcome) onDone,
  }) async {
    if (running) return;
    runningDbPath = dbPath;
    lastDbPath = dbPath;
    outcome = null;
    error = null;
    progressDone = 0;
    progressTotal = 0;
    notifyListeners();
    try {
      final result = await run();
      outcome = result;
      // 先回宿主（刷新列表/落提示），关不关窗都照做。
      onDone(result);
    } catch (e) {
      error = importFailureZh(e);
    } finally {
      runningDbPath = null;
      notifyListeners();
    }
  }
}

/// 「更换播放源码链接」弹窗（2026-12-05 用户定版口径）：
///
/// - 打开先盘点这份库的全部链接域名，逐个域名列「共 N 条
///   ＋分布在哪些字段、各字段多少条」，全部只展示；
/// - 只有 who's 老域名 [kWhosLegacyLinkHost] 给替换入口
///   （从根上杜绝误伤别家 CDN）；没有它就明示「这个库不用
///   换」，没有输入框也没有执行钮；
/// - 新域名默认填在线库现用 [kWhosCurrentLinkHost]，可改；
/// - 换完**不关窗**：结果只报这次换的域名与各字段条数，
///   域名清单就地重新盘点刷新（老域名消失、新域名出现）。
class _HostSwapDialog extends StatefulWidget {
  const _HostSwapDialog({
    required this.libraryName,
    required this.dbPath,
    required this.scanner,
    required this.formatProbe,
    required this.onRun,
    required this.onSwapped,
  });

  final String libraryName;
  final String dbPath;
  final Future<List<LinkDomainStat>> Function(String path) scanner;
  final Future<String> Function(String path) formatProbe;
  final Future<LinkHostSwapOutcome> Function({
    required String dbPath,
    required String newHostInput,
  })
  onRun;
  final void Function(LinkHostSwapOutcome outcome) onSwapped;

  @override
  State<_HostSwapDialog> createState() => _HostSwapDialogState();
}

class _HostSwapDialogState extends State<_HostSwapDialog> {
  final _controller = TextEditingController(text: kWhosCurrentLinkHost);
  List<LinkDomainStat>? _inventory;
  String? _formatName;
  String? _scanError;
  String? _runError;
  LinkHostSwapOutcome? _lastOutcome;
  var _scanning = true;

  /// 跑完要不要就地重新盘点一次（一次跑只盘一次）。
  var _rescanQueued = false;

  LinkHostSwapHub get _hub => LinkHostSwapHub.instance;

  /// 转换本体在 [LinkHostSwapHub] 里跑，窗只是观察者：小化/
  /// 关窗不会把它掐断（2027-01 用户令）。
  bool get _running => _hub.isRunningFor(widget.dbPath);

  @override
  void initState() {
    super.initState();
    _hub.addListener(_onHub);
    // 上次跑过同一个库：进来先把结果摆上（后台跑完再点回来
    // 也看得到）。
    final hub = _hub;
    if (hub.lastDbPath == widget.dbPath) {
      _lastOutcome = hub.outcome;
      _runError = hub.error;
    }
    // 默认新域名取「上次换成功那一个」（2026-12-07 用户令：
    // 别每次手打），没有记忆才用在线库现用域名。
    unawaited(_loadRememberedHost());
    unawaited(_rescan());
  }

  Future<void> _loadRememberedHost() async {
    try {
      final remembered = await LinkSwapMemory.instance.defaultNewHost();
      if (!mounted || remembered == null || remembered.isEmpty) return;
      // 用户已经在框里打过字就不覆盖。
      if (_controller.text.trim() != kWhosCurrentLinkHost) return;
      setState(() => _controller.text = remembered);
    } catch (_) {
      // 读不到记忆就用默认值，不打扰。
    }
  }

  void _onHub() {
    if (!mounted) return;
    final hub = _hub;
    final mine =
        hub.runningDbPath == widget.dbPath || hub.lastDbPath == widget.dbPath;
    if (!mine) return;
    setState(() {
      _lastOutcome = hub.outcome;
      _runError = hub.error == null
          ? null
          : '更换失败：${hub.error}（已换的行已分批保存，再点更换接着换剩下的）';
    });
    if (!hub.running && hub.outcome != null && !_rescanQueued) {
      _rescanQueued = true;
      // 换完不关窗：清单就地重新盘点（老域名应已消失）。
      unawaited(_rescan());
    }
  }

  @override
  void dispose() {
    _hub.removeListener(_onHub);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _rescan() async {
    setState(() {
      _scanning = true;
      _scanError = null;
    });
    try {
      final results = await Future.wait([
        widget.scanner(widget.dbPath),
        widget.formatProbe(widget.dbPath),
      ]);
      if (!mounted) return;
      setState(() {
        _inventory = results[0] as List<LinkDomainStat>;
        _formatName = results[1] as String;
        _scanning = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _scanError = '盘点失败：${importFailureZh(e)}';
      });
    }
  }

  LinkDomainStat? get _legacyStat {
    for (final stat in _inventory ?? const <LinkDomainStat>[]) {
      if (stat.host == kWhosLegacyLinkHost) return stat;
    }
    return null;
  }

  Future<void> _run() async {
    final parsed = parseNewHostInput(_controller.text);
    if (parsed == null) {
      setState(() {
        _runError =
            '新域名不对：填域名本身就行（如 $kWhosCurrentLinkHost），'
            '也可以粘完整地址、只取域名部分';
      });
      return;
    }
    if (parsed == kWhosLegacyLinkHost) {
      setState(() {
        _runError = '新域名和旧域名一样，不用换';
      });
      return;
    }
    final hub = _hub;
    if (hub.running) return;
    setState(() {
      _runError = null;
      _lastOutcome = null;
      _rescanQueued = false;
    });
    // 起跑就撒手：任务挂在 hub 上跑，本窗小化/关掉都不影响。
    unawaited(
      hub.start(
        dbPath: widget.dbPath,
        run: () =>
            widget.onRun(dbPath: widget.dbPath, newHostInput: _controller.text),
        onDone: widget.onSwapped,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final legacy = _legacyStat;
    return XpAlertDialog(
      backgroundColor: Neon.surface,
      // 小化 = 把窗收起、转换留在后台继续（2027-01 用户令）；
      // 关闭同理：写库已经开始就让它跑完，宿主那边会报结果。
      showMinimize: true,
      minimizeButtonKey: const ValueKey('link-rewrite-minimize'),
      closeButtonKey: const ValueKey('link-rewrite-close'),
      onMinimize: () => Navigator.of(context).pop(),
      onClose: () => Navigator.of(context).pop(),
      title: Text('更换播放源码链接', style: TextStyle(color: Neon.text)),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 460),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '库：${widget.libraryName}'
                '${_formatName == null ? '' : '（$_formatName）'}',
                style: TextStyle(color: Neon.textDim, fontSize: 12),
              ),
              const SizedBox(height: 8),
              if (_scanning)
                Text(
                  '正在盘点这个库里的链接域名…',
                  key: ValueKey('link-rewrite-scanning'),
                  style: TextStyle(color: Neon.textDim, fontSize: 13),
                )
              else if (_scanError != null)
                Text(
                  _scanError!,
                  key: const ValueKey('link-rewrite-scan-error'),
                  style: TextStyle(color: Neon.pink, fontSize: 13),
                )
              else ...[
                if ((_inventory ?? const []).isEmpty)
                  Text(
                    '这个库里没有找到 http(s) 链接，不用换。',
                    key: ValueKey('link-rewrite-no-links'),
                    style: TextStyle(color: Neon.textDim, fontSize: 13),
                  )
                else ...[
                  Text(
                    '库里的链接域名（只展示，不会动它们）：',
                    style: TextStyle(color: Neon.textDim, fontSize: 12),
                  ),
                  const SizedBox(height: 4),
                  for (final stat in _inventory!)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  stat.host,
                                  style: TextStyle(
                                    color: stat.host == kWhosLegacyLinkHost
                                        ? Neon.cyan
                                        : Neon.text,
                                    fontSize: 13,
                                    fontWeight: stat.host == kWhosLegacyLinkHost
                                        ? FontWeight.w700
                                        : FontWeight.normal,
                                  ),
                                ),
                              ),
                              if (stat.host == kWhosLegacyLinkHost)
                                Text(
                                  "who's 老域名，可换",
                                  style: TextStyle(
                                    color: Neon.cyan,
                                    fontSize: 11,
                                  ),
                                )
                              else
                                Text(
                                  '别家来源，不换',
                                  style: TextStyle(
                                    color: Neon.textDim,
                                    fontSize: 11,
                                  ),
                                ),
                              const SizedBox(width: 6),
                              Text(
                                '共 ${stat.totalRows} 条',
                                style: TextStyle(
                                  color: Neon.textDim,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                          Text(
                            stat.rowsByColumn.entries
                                .map((e) => '${e.key} ${e.value} 条')
                                .join(' · '),
                            style: TextStyle(
                              color: Neon.textFaint,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
                if (legacy == null && (_inventory ?? const []).isNotEmpty)
                  Text(
                    '这个库不用换：没有 who\'s 老域名 '
                    '$kWhosLegacyLinkHost 的链接。',
                    key: ValueKey('link-rewrite-not-needed'),
                    style: TextStyle(color: Neon.textDim, fontSize: 13),
                  ),
                if (legacy != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    '只换 who\'s 老域名 $kWhosLegacyLinkHost'
                    '（共 ${legacy.totalRows} 条，分布在 '
                    '${legacy.rowsByColumn.length} 个字段），'
                    '其他域名一字不动。执行前会先把原库备份成'
                    '同目录的 .bak 文件，改坏了能还原。',
                    style: TextStyle(color: Neon.textDim, fontSize: 13),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    key: const ValueKey('link-rewrite-input'),
                    controller: _controller,
                    enabled: !_running,
                    style: TextStyle(color: Neon.text),
                    decoration: const InputDecoration(
                      labelText: '新域名',
                      hintText: '如 $kWhosCurrentLinkHost',
                    ),
                  ),
                ],
                if (_lastOutcome != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _lastOutcome!.succeeded
                        ? '已把 ${_lastOutcome!.oldHost} 换成 '
                              '${_lastOutcome!.newHost}：共改 '
                              '${_lastOutcome!.totalChanged} 行'
                              '（${_lastOutcome!.changedByColumn.entries.map((e) => '${e.key} ${e.value} 行').join('、')}）。'
                              '原库备份在 ${_lastOutcome!.backupPath}'
                        : '换域名没换完：已改 ${_lastOutcome!.totalChanged} 行'
                              '并保存，复核还残留 '
                              '${_lastOutcome!.residualRows} 行老域名。'
                              '原库备份在 ${_lastOutcome!.backupPath}',
                    key: const ValueKey('link-rewrite-result'),
                    style: TextStyle(
                      color: _lastOutcome!.succeeded ? Neon.cyan : Neon.pink,
                      fontSize: 13,
                    ),
                  ),
                  // 复核结果（2026-12-07 用户令「界面说换好了、文件里
                  // 还是老域名」）：只有关库重数过才敢说写进文件了。
                  if (_lastOutcome!.residualRows > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '⚠ 复核没通过：库里还有 '
                        '${_lastOutcome!.residualRows} 行老域名没换掉，'
                        '这份文件可能被占用或只读。换个时间再点一次更换，'
                        '或把库复制到手机存储再挂载。',
                        key: const ValueKey('link-rewrite-residual'),
                        style: TextStyle(color: Neon.pink, fontSize: 12),
                      ),
                    )
                  else if (_lastOutcome!.residualRows == 0)
                    Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Text(
                        '已复核：关掉库重新打开数过，老域名残留 0 条，'
                        '新域名写进文件了。',
                        key: ValueKey('link-rewrite-saved'),
                        style: TextStyle(color: Neon.textDim, fontSize: 12),
                      ),
                    ),
                ],
                if (_running) ...[
                  const SizedBox(height: 8),
                  if (_hub.progressTotal > 0) ...[
                    LinearProgressIndicator(
                      key: const ValueKey('link-rewrite-progress'),
                      value: (_hub.progressDone / _hub.progressTotal).clamp(
                        0.0,
                        1.0,
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                  Text(
                    _hub.progressTotal > 0
                        ? '正在换：已改 ${_hub.progressDone} / '
                              '${_hub.progressTotal} 行，每批实时保存。'
                              '小化或关掉这个窗都不影响，跑完这里会出结果。'
                        : '正在换，这一步在后台跑：小化或关掉这个窗都不影响，'
                              '跑完这里会出结果。',
                    key: ValueKey('link-rewrite-running-hint'),
                    style: TextStyle(color: Neon.textDim, fontSize: 12),
                  ),
                ],
                if (_runError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _runError!,
                    key: const ValueKey('link-rewrite-error'),
                    style: TextStyle(color: Neon.pink, fontSize: 12),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _running ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        if (!_scanning && _scanError == null && legacy != null)
          TextButton(
            key: const ValueKey('link-rewrite-confirm'),
            onPressed: _running ? null : _run,
            child: Text(_running ? '更换中…' : '更换'),
          ),
      ],
    );
  }
}

/// 「检测死链接」条目块（2026-12-05）：按钮＋实时进度＋
/// 上次结果，挂载库条目与导入库卡共用。检测会话归
/// [DeadlinkCheckCenter]（挂载后自动跑的会话不是本块起
/// 的，靠 sessionsVersion 重新挂监听跟上）；手动点检的
/// 跑完弹完整报告，自动跑的只更新状态行不打扰。
class _DeadlinkEntryStatus extends StatefulWidget {
  const _DeadlinkEntryStatus({
    super.key,
    required this.center,
    required this.dbPath,
    required this.libraryName,
    required this.outlined,
    required this.repository,
    required this.onRunFinished,
  });

  final DeadlinkCheckCenter center;
  final String dbPath;
  final String libraryName;
  final bool outlined;
  final AppRepository? repository;

  /// 一次检测真动了库（有备份产生）后回调：导入库要让
  /// 读库层重读、挂载库刷新条目大小。
  final Future<void> Function() onRunFinished;

  @override
  State<_DeadlinkEntryStatus> createState() => _DeadlinkEntryStatusState();
}

class _DeadlinkEntryStatusState extends State<_DeadlinkEntryStatus> {
  DeadlinkReport? _last;
  DeadlinkCheckSession? _session;
  var _manualRun = false;
  var _finishHandled = false;

  @override
  void initState() {
    super.initState();
    widget.center.sessionsVersion.addListener(_attachSession);
    _attachSession();
    unawaited(_loadLast());
  }

  @override
  void dispose() {
    widget.center.sessionsVersion.removeListener(_attachSession);
    _detachSession();
    super.dispose();
  }

  void _attachSession() {
    final session = widget.center.sessionFor(widget.dbPath);
    if (identical(session, _session)) return;
    _detachSession();
    _session = session;
    _finishHandled = false;
    session?.running.addListener(_onRunningChanged);
    session?.progress.addListener(_onProgressChanged);
    if (mounted) setState(() {});
  }

  void _detachSession() {
    _session?.running.removeListener(_onRunningChanged);
    _session?.progress.removeListener(_onProgressChanged);
    _session = null;
  }

  void _onProgressChanged() {
    if (mounted) setState(() {});
  }

  void _onRunningChanged() {
    if (!mounted) return;
    setState(() {});
    final session = _session;
    if (session != null && !session.running.value && !_finishHandled) {
      _finishHandled = true;
      unawaited(_handleFinished(session));
    }
  }

  Future<void> _handleFinished(DeadlinkCheckSession session) async {
    DeadlinkReport? report;
    try {
      report = await session.future;
    } catch (_) {
      report = null;
    }
    await _loadLast();
    if (!mounted) return;
    final done = report;
    if (done == null) return;
    if (done.backupPath != null) {
      await widget.onRunFinished();
    }
    if (_manualRun) {
      _manualRun = false;
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => XpAlertDialog(
          title: const Text('死链接检测结果'),
          content: SingleChildScrollView(child: Text(done.fullReportZh)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('知道了'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _loadLast() async {
    try {
      final report = await widget.center.store.read(widget.dbPath);
      if (!mounted) return;
      setState(() => _last = report);
    } catch (_) {
      // 读不到上次结果按没有处理，不挡条目。
    }
  }

  void _start() {
    if (!File(widget.dbPath).existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('文件找不到了，没法检测：${widget.libraryName}')),
      );
      return;
    }
    _manualRun = true;
    _finishHandled = false;
    widget.center.start(widget.dbPath, repository: widget.repository);
    _attachSession();
  }

  String _progressText(DeadlinkProgress progress) {
    if (progress.total <= 0) return '${progress.phase}…';
    return '${progress.phase}：已测 ${progress.tested}/${progress.total}'
        ' · 活 ${progress.alive} · 死 ${progress.dead}'
        ' · 待复检 ${progress.recheck}'
        '${progress.legacy > 0 ? ' · 老域名可续命 ${progress.legacy}' : ''}';
  }

  String _timeText(int atMs) {
    if (atMs <= 0) return '';
    final time = DateTime.fromMillisecondsSinceEpoch(atMs);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final running = session?.running.value ?? false;
    final progress = session?.progress.value;
    final last = _last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (widget.outlined)
              OutlinedButton(
                key: const ValueKey('dual-deadlink-imported'),
                onPressed: running ? null : _start,
                child: const Text('检测死链接'),
              )
            else
              TextButton(
                key: ValueKey('mount-deadlink-${widget.dbPath}'),
                onPressed: running ? null : _start,
                child: const Text('检测死链接', style: TextStyle(fontSize: 12)),
              ),
            if (running)
              TextButton(
                onPressed: () => session?.cancel(),
                child: Text(
                  '取消检测',
                  style: TextStyle(fontSize: 12, color: Neon.pink),
                ),
              ),
          ],
        ),
        if (running && progress != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              _progressText(progress),
              style: TextStyle(color: Neon.textDim, fontSize: 11),
            ),
          )
        else if (!running && last != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              '上次检测 ${_timeText(last.atMs)}：${last.summaryZh}',
              style: TextStyle(color: Neon.textDim, fontSize: 11),
            ),
          ),
      ],
    );
  }
}
