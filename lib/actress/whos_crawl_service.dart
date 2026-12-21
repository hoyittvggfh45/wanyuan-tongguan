import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../services/builtin_site_modules.dart';
import '../services/crawler_tool_runtime.dart';
import '../services/drama_site_content.dart';
import '../services/drama_sites.dart';
import '../services/engine_site_content.dart' show PySiteContentClient;
import '../services/py_bridge.dart';
import '../services/source_registry.dart';
import 'actress_db_source.dart';
import 'import_job_service.dart'
    show
        ImportForegroundBridge,
        ImportKeepAlive,
        MethodChannelImportForegroundBridge,
        NoopImportForegroundBridge;
import 'whos_crawl_settings.dart';
import 'whos_crawl_store.dart';
import 'whos_fetch.dart';
import 'whos_library_builder.dart';
import 'whos_parse.dart';
import 'whos_spider_crawl.dart';
import 'whos_webview_fetch.dart';
import 'yk8_crawl.dart';

/// 爬取阶段（弹窗阶段序与本枚举一致）。
enum WhosCrawlPhase {
  videos('视频列表'),
  detail('详情补全'),
  actressIndex('演员索引'),
  actressPages('演员页'),
  ranking('排行榜'),
  frames('帧探索'),
  topics('专题'),
  ykStudios('片商'),
  ykCategories('分类标签'),
  build('落库');

  const WhosCrawlPhase(this.label);
  final String label;
}

enum WhosCrawlRunState { idle, running, failed, cancelled, completed }

class WhosPhaseProgress {
  const WhosPhaseProgress({
    required this.phase,
    required this.done,
    required this.total,
  });

  final WhosCrawlPhase phase;
  final int done;

  /// 0 = 总量未知（发现中）。
  final int total;

  double? get fraction =>
      total <= 0 ? null : (done / total).clamp(0.0, 1.0).toDouble();
}

class WhosCrawlState {
  const WhosCrawlState({
    this.runState = WhosCrawlRunState.idle,
    this.phases = const [],
    this.currentPhase,
    this.runDone = 0,
    this.runTotal = 0,
    this.message,
    this.error,
    this.mergeResult,
    this.saveDir = '',
    this.hasResumableWork = false,
    this.storeSummary = '',
    this.paused = false,
  });

  final WhosCrawlRunState runState;
  final List<WhosPhaseProgress> phases;
  final WhosCrawlPhase? currentPhase;
  final int runDone;
  final int runTotal;
  final String? message;
  final String? error;
  final WhosMergeResult? mergeResult;
  final String saveDir;
  final bool hasResumableWork;
  final String storeSummary;

  /// 暂停中（任务还活着、只是停在闸口不再取下一页）：
  /// 与 cancelled/completed 等终局状态分开记，恢复靠
  /// 服务原地放行，不走断点续爬那条路。
  final bool paused;

  bool get running => runState == WhosCrawlRunState.running;

  double? get runFraction =>
      runTotal <= 0 ? null : (runDone / runTotal).clamp(0.0, 1.0).toDouble();

  WhosCrawlState copyWith({
    WhosCrawlRunState? runState,
    List<WhosPhaseProgress>? phases,
    WhosCrawlPhase? currentPhase,
    int? runDone,
    int? runTotal,
    String? message,
    String? error,
    WhosMergeResult? mergeResult,
    String? saveDir,
    bool? hasResumableWork,
    String? storeSummary,
    bool? paused,
    bool clearError = false,
    bool clearMergeResult = false,
    bool clearMessage = false,
  }) {
    return WhosCrawlState(
      runState: runState ?? this.runState,
      phases: phases ?? this.phases,
      currentPhase: currentPhase ?? this.currentPhase,
      runDone: runDone ?? this.runDone,
      runTotal: runTotal ?? this.runTotal,
      message: clearMessage ? null : (message ?? this.message),
      error: clearError ? null : (error ?? this.error),
      mergeResult: clearMergeResult ? null : (mergeResult ?? this.mergeResult),
      saveDir: saveDir ?? this.saveDir,
      hasResumableWork: hasResumableWork ?? this.hasResumableWork,
      storeSummary: storeSummary ?? this.storeSummary,
      paused: paused ?? this.paused,
    );
  }
}

/// 一键爬取服务：进程级单例（与 ImportJobService 同款解绑）——
/// 任务本体在本服务里，XP 窗口/设置区只是发起者与订阅者：
/// 窗口最小化、关窗、切页都不取消任务；只有用户点「取消」
/// 才停。进度落盘在工作区 JSONL，App 重启后 open 即续跑。
/// 8k影库取页口：回状态码+正文（404 要与取页失败分开，
/// 404 记死页跳过、失败不写标记）。测试可注入桩。
typedef Yk8Fetch = Future<({int? status, String body})?> Function(String url);

class WhosCrawlService {
  WhosCrawlService({
    WhosSourceFetcher? fetcher,
    WhosDbExecutorFactory? executorFactory,
    WhosExportStoreFactory? exportStoreFactory,
    Future<Directory> Function()? supportDirProvider,
    ImportForegroundBridge? foreground,
    WhosSpiderClientResolver? spiderClientResolver,
    Yk8Fetch? yk8Fetch,
    Future<String?> Function()? ykImportedDbPath,
    this.workerCount = 3,
  }) : _fetcher =
           fetcher ??
           MultiChannelWhosFetcher(
             webViewFetch: whosWebViewFetch,
             // Termux 爬虫工具并入取页链（2026-12-18 用户令）：
             // 市场装了 curl 工具就真 curl 优先取页，没装回
             // null 降级原多通道。
             toolFetch: (url, {required minLength}) =>
                 CrawlerToolRuntime().fetchUrlWithCurl(
                   url,
                   userAgent: MultiChannelWhosFetcher.userAgent,
                 ),
           ),
       _executorFactory = executorFactory ?? sqfliteWhosDbExecutorFactory,
       _exportStoreFactory =
           exportStoreFactory ?? sqfliteWhosExportStoreFactory,
       _supportDirProvider =
           supportDirProvider ?? getApplicationSupportDirectory,
       _spiderClientResolver =
           spiderClientResolver ??
           ((siteId) => SourceRegistry.instance.clientFor(siteId)),
       _yk8FetchOverride = yk8Fetch,
       _ykImportedDbPathOverride = ykImportedDbPath,
       _keepAlive = foreground == null
           ? ImportKeepAlive.shared
           : ImportKeepAlive(foreground),
       _activeWorkerCount = workerCount {
    // 重试过程如实进日志框（取不到不许静默重试）。
    final f = _fetcher;
    if (f is MultiChannelWhosFetcher) {
      f.onAttemptLog = _log;
    }
  }

  static final WhosCrawlService instance = WhosCrawlService();

  final WhosSourceFetcher _fetcher;
  final WhosDbExecutorFactory _executorFactory;
  final WhosExportStoreFactory _exportStoreFactory;
  final Future<Directory> Function() _supportDirProvider;

  /// 蜘蛛站取数口（引擎补令）：目标站是蜘蛛登记时经它拿
  /// 蜘蛛层客户端，绝不回退裸抓。测试可注入桩客户端。
  final WhosSpiderClientResolver _spiderClientResolver;
  final ImportKeepAlive _keepAlive;
  final Yk8Fetch? _yk8FetchOverride;

  /// 8k 合并目标导入区库路径（测试注入；生产走
  /// ActressDbSource 已激活导入库）。
  final Future<String?> Function()? _ykImportedDbPathOverride;
  Yk8CrawlStore? _yk8Store;

  /// 取页并发的构造默认值（单例服务的兜底）；每轮实际路
  /// 数以设置里的并发线程数为准（用户令「要设置线程爬
  /// 取」），start 时落到 [_activeWorkerCount]。
  final int workerCount;

  /// 本轮实际工人数：start 时 = 设置的 effectiveThreadCount。
  int _activeWorkerCount;

  final ValueNotifier<WhosCrawlState> state = ValueNotifier(
    const WhosCrawlState(),
  );

  /// 实时日志（窗口下半部日志框订阅；保留最近 400 行）。
  final ValueNotifier<List<String>> logLines = ValueNotifier(const []);

  WhosCrawlStore? _store;
  bool _cancelRequested = false;
  bool _initialized = false;
  int _consecutiveFailures = 0;

  /// 本轮没取到的任务数（失败不落标记、留下轮）：>0 时本轮
  /// 不许报「完成」，落库照常并入已拿到的部分。
  int _failedTasks = 0;

  /// 本轮是否已经打过「首部：分类 X 第一部《Y》」——只打一次。
  bool _loggedFirstVideo = false;

  /// 本轮被判死链丢掉的作品数（按站累计，收尾打一行汇总）。
  int _deadPlayUrls = 0;

  /// 连续取页失败到这个数，判定为网络/出口断了：停下并给
  /// 中文提示（断点都在，不丢页），不许无声地一直撞。
  static const networkAbortThreshold = 8;

  /// 本轮目标站根（start 时按设置定下；默认 whos 本站，
  /// 窗口站点筛选框选了镜像站就换成该站根拼路径）。
  String _baseUrl = whosDefaultBaseUrl;

  /// 目标站相对路径 → 完整 URL。
  String _u(String path) => '$_baseUrl$path';

  String _noNetworkMessage() {
    final host = Uri.tryParse(_baseUrl)?.host ?? _baseUrl;
    return '取不到页面：$host 的页面要经代取通道转取，几条通道当前连续多次失败'
        '（多半是网络不通、没有梯子，或代取通道暂时不可用）。已爬的都存好了，'
        '网络恢复后点「继续爬取」会从断点接着爬。';
  }

  /// 窗口终端（Termux 工具区）往爬取日志框写行：工具命令
  /// 与输出和爬取日志同一个框，不另开一处看不见的输出。
  void appendLog(String line) => _log(line);

  void _log(String line) {
    final now = DateTime.now();
    final stamp =
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    final next = [...logLines.value, '$stamp $line'];
    logLines.value = next.length > 400 ? next.sublist(next.length - 400) : next;
  }

  void _setState(WhosCrawlState next) => state.value = next;

  /// 首次打开窗口/设置区时调：解析保存目录、打开工作区、
  /// 汇总断点存量。
  Future<void> ensureInitialized() async {
    if (_initialized) return;
    _initialized = true;
    final saveDir = await WhosSavePath.resolveDir();
    final store = await _openStore();
    final ykStore = await _openYk8Store();
    _setState(
      state.value.copyWith(
        saveDir: saveDir,
        hasResumableWork: await store.hasWork() || await ykStore.hasWork(),
        storeSummary: [
          _summaryOf(store),
          ykStore.summary,
        ].where((e) => e.isNotEmpty).join('；'),
      ),
    );
  }

  Future<WhosCrawlStore> _openStore() async {
    if (_store != null) return _store!;
    final support = await _supportDirProvider();
    final store = WhosCrawlStore(
      Directory(path.join(support.path, 'whos_crawl_work')),
    );
    await store.open();
    _store = store;
    return store;
  }

  String _summaryOf(WhosCrawlStore store) {
    final parts = <String>[
      if (store.videoPagesDone.isNotEmpty)
        '视频 ${store.videoPagesDone.length} 页',
      if (store.detailCodesDone.isNotEmpty)
        '详情 ${store.detailCodesDone.length} 条',
      if (store.actressIndexPagesDone.isNotEmpty)
        '索引 ${store.actressIndexPagesDone.length} 页',
      if (store.actressPagesDone.isNotEmpty)
        '演员页 ${store.actressPagesDone.length} 页',
      if (store.rankingDone.isNotEmpty) '排行 ${store.rankingDone.length} 榜',
      if (store.framesDone.isNotEmpty) '帧 ${store.framesDone.length} 页',
      if (store.topicsDone.isNotEmpty) '专题 ${store.topicsDone.length} 页',
    ];
    return parts.isEmpty ? '' : '已有断点：${parts.join(' · ')}';
  }

  /// 已爬到的演员名册（窗口「从索引选」用；没爬过回空）。
  Future<Yk8CrawlStore> _openYk8Store() async {
    if (_yk8Store != null) return _yk8Store!;
    final support = await _supportDirProvider();
    final store = Yk8CrawlStore(
      Directory(path.join(support.path, 'yk8_crawl_work')),
    );
    await store.open();
    _yk8Store = store;
    return store;
  }

  Future<List<WhosActressEntry>> loadRoster() async {
    await ensureInitialized();
    final store = await _openStore();
    return store.loadActressRoster();
  }

  /// 清空断点重新开始（窗口里明确确认后才调）。
  Future<void> clearWork() async {
    if (state.value.running) return;
    final store = await _openStore();
    await store.clearAll();
    await (await _openYk8Store()).clearAll();
    logLines.value = const [];
    _setState(state.value.copyWith(hasResumableWork: false, storeSummary: ''));
    _log('已清空断点，下次从头爬。');
  }

  void cancel() {
    if (!state.value.running) return;
    _cancelRequested = true;
    // 暂停闸一并放行：停在闸口的工人先醒过来，看见取消
    // 标志才退得出，不然暂停中取消会挂死在闸上。
    final gate = _pauseGate;
    _pauseGate = null;
    gate?.complete();
    _log('收到取消，正在停…');
  }

  bool _pauseRequested = false;
  Completer<void>? _pauseGate;

  /// 暂停：手头这一页/条处理完就停住、不再取下一页；任
  /// 务本体与进度都在，点「继续」原地接着爬。与「取消」
  /// 的区别：暂停不收工、不落终局，断点续爬是另一条路
  /// （取消/关窗/重启后靠落盘断点续）。
  void pause() {
    if (!state.value.running || _pauseRequested) return;
    _pauseRequested = true;
    _pauseGate = Completer<void>();
    _setState(state.value.copyWith(paused: true));
    _log('已暂停（手头这一页处理完就停住，点「继续」接着爬）。');
  }

  /// 继续（暂停的原地恢复）：放行闸口，工人们接着取页。
  void resume() {
    if (!_pauseRequested) return;
    _pauseRequested = false;
    _setState(state.value.copyWith(paused: false));
    _log('继续爬取。');
    final gate = _pauseGate;
    _pauseGate = null;
    gate?.complete();
  }

  /// 闸口：暂停期间所有取页路径在此等放行（无定时器，
  /// 靠 resume/cancel 完成闸门——窗口假时钟单测不怕悬挂）。
  Future<void> _waitWhilePaused() async {
    while (_pauseRequested && !_cancelled) {
      final gate = _pauseGate;
      if (gate == null) break;
      await gate.future;
    }
  }

  /// 后台保活确认（用户令「要支持小化后台运行」）：前台服务
  /// 起没起来不能只看命令投递——等它自报，没起来就往窗口
  /// 日志里明说，别让保活只剩名义、用户切后台回来发现任务
  /// 被系统停了还不知道为什么。确认动作借进度回调捎带做
  /// （见 _setProgress），不另起定时器——窗口单测的假时钟对
  /// 悬挂定时器是硬失败，这里不能埋雷。
  Future<void> _confirmForegroundAlive() async {
    try {
      if (!state.value.running) return;
      final alive = await _keepAlive.confirmRunning();
      if (!alive && state.value.running) {
        _log(
          '后台保活没能启动：最小化或切换到别的 App 时，系统可能'
          '暂停爬取，请尽量让本应用留在前台',
        );
      }
    } catch (_) {
      // 确认失败不反噬爬取本身。
    }
  }

  DateTime? _runStartedAt;
  bool _foregroundConfirmDone = false;

  bool get _cancelled => _cancelRequested;

  /// 开始/继续一次爬取。启动前先验保存路径可写，不过关中文
  /// 拦下、不开爬（不许偷偷换地方存）。
  Future<void> start(WhosCrawlSettings settings) async {
    if (state.value.running) return;
    _baseUrl = settings.normalizedTargetBaseUrl;
    await ensureInitialized();
    final saveDir = await WhosSavePath.resolveDir();
    final writableError = await WhosSavePath.validateWritable(saveDir);
    if (writableError != null) {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          error: writableError,
          saveDir: saveDir,
        ),
      );
      _log('保存路径不可写，已拦下：$writableError');
      return;
    }
    if (settings.mode == WhosCrawlMode.actress &&
        settings.actressName.trim().isEmpty) {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          error: '按女优爬要先填女优名或从演员索引里选一位。',
        ),
      );
      return;
    }
    await settings.save();
    _cancelRequested = false;
    _pauseRequested = false;
    _pauseGate = null;
    _activeWorkerCount = settings.effectiveThreadCount;
    _consecutiveFailures = 0;
    _failedTasks = 0;
    _phaseProgress.clear();
    _runDone = 0;
    _runTotal = 0;
    final store = await _openStore();
    _setState(
      state.value.copyWith(
        runState: WhosCrawlRunState.running,
        phases: const [],
        runDone: 0,
        runTotal: 0,
        saveDir: saveDir,
        paused: false,
        clearError: true,
        clearMergeResult: true,
        // 上一轮的收尾文案（如「已取消…」）不许带进新一轮：
        // 否则进度区会出现旧轮「已取消」与新轮「正在爬取」并存。
        clearMessage: true,
      ),
    );
    // 地址标签按登记真实值：专用引擎才拼站根取页、才打站根；
    // 蜘蛛站的地址在蜘蛛自己手里（登记里的 address 是文件名/
    // jar 路径、不是网址），不许拿 whos 回落地址冒充它的地址。
    final targetLabel =
        settings.targetEngine == WhosCrawlEngine.dedicated ||
            settings.targetEngine == WhosCrawlEngine.yk8
        ? '${settings.targetSiteName}（$_baseUrl）'
        : '${settings.targetSiteName}'
              '（${WhosCrawlEngine.labelOf(settings.targetEngine)}）';
    _log(
      '开始爬取（${_modeLabel(settings)}，并发 $_activeWorkerCount 线程），目标站：'
      '$targetLabel，保存到 $saveDir',
    );
    final fgTitle = settings.targetEngine == WhosCrawlEngine.yk8
        ? '正在爬取 8k影库'
        : '正在爬取 whos 女优库';
    unawaited(_keepAlive.acquire(fgTitle, title: fgTitle));
    _runStartedAt = DateTime.now();
    _foregroundConfirmDone = false;
    try {
      // 引擎分发（2026-12-04 补令）：whos 本站走专用引擎；
      // 其余目标站一律走蜘蛛层（按登记引擎经蜘蛛接口取数），
      // 没有可用引擎的站在 _runSpider 里中文拦下。
      if (settings.targetEngine == WhosCrawlEngine.yk8) {
        await _runYk8(settings, saveDir);
      } else if (settings.targetEngine == WhosCrawlEngine.dedicated) {
        await _run(settings, store, saveDir);
      } else {
        await _runSpider(settings, store, saveDir);
      }
    } catch (e) {
      if (!_cancelled) {
        _setState(
          state.value.copyWith(
            runState: WhosCrawlRunState.failed,
            error: '爬取中断：${e.toString().split('\n').first}。已爬的都存好了，可以继续。',
          ),
        );
        _log('爬取中断：${e.toString().split('\n').first}');
      }
    } finally {
      final s = state.value;
      unawaited(
        _keepAlive.release(
          success: s.runState == WhosCrawlRunState.completed,
          text: s.runState == WhosCrawlRunState.completed ? '爬取完成' : '爬取已停',
          resultOk: '爬取完成',
          resultFail: '爬取已停',
        ),
      );
      _pauseRequested = false;
      final gate = _pauseGate;
      _pauseGate = null;
      gate?.complete();
      // 这轮爬完了：把兜底浏览器会话摘掉，不留一个常驻离屏页。
      unawaited(WhosWebViewFetchBridge.instance.dispose());
      final ykStore = await _openYk8Store();
      _setState(
        state.value.copyWith(
          hasResumableWork: await store.hasWork() || await ykStore.hasWork(),
          storeSummary: [
            _summaryOf(store),
            ykStore.summary,
          ].where((e) => e.isNotEmpty).join('；'),
          paused: false,
        ),
      );
    }
  }

  String _modeLabel(WhosCrawlSettings s) =>
      s.targetEngine == WhosCrawlEngine.yk8
      ? '8k影库整站爬取'
      : switch (s.mode) {
          WhosCrawlMode.full => '整站全量',
          WhosCrawlMode.category => '按分类',
          WhosCrawlMode.actress => '按女优：${s.actressName}',
        };

  String _scopeLabel(WhosCrawlSettings s) => switch (s.mode) {
    WhosCrawlMode.full => '整站全量（视频页 ${s.videoStartPage}–${s.videoEndPage}）',
    WhosCrawlMode.category => '按分类（勾选面）',
    WhosCrawlMode.actress => '按女优：${s.actressName}',
  };

  // ---------------------------------------------------------------------
  // 运行编排
  // ---------------------------------------------------------------------

  final _phaseProgress = <WhosCrawlPhase, WhosPhaseProgress>{};
  int _runDone = 0;
  int _runTotal = 0;

  /// 实时写入的累计账（用户 2026-12-05 令）：本轮各次增量
  /// 并入的合计，收尾时与最后一次并入折成全轮口径上报。
  WhosMergeResult? _liveTotal;

  /// 折一笔增量并入进累计账：新增/更新类计数逐笔相加（各笔
  /// 都是对当时库面的增量、互不重叠）；跳过数与排行/帧/专题
  /// 行数是「暂存全量对库」的口径，取最新一笔即可。
  void _foldLive(WhosMergeResult pass) {
    final live = _liveTotal;
    _liveTotal = live == null
        ? pass
        : WhosMergeResult(
            ok: true,
            dbPath: pass.dbPath,
            videosAdded: live.videosAdded + pass.videosAdded,
            videosUpdated: live.videosUpdated + pass.videosUpdated,
            videosSkipped: pass.videosSkipped,
            actressesAdded: live.actressesAdded + pass.actressesAdded,
            linksAdded: live.linksAdded + pass.linksAdded,
            rankingRows: pass.rankingRows,
            frameRows: pass.frameRows,
            topicRows: pass.topicRows,
          );
  }

  /// 收尾并入与累计账折成全轮结果：计数口径同 [_foldLive]，
  /// 路径/导出/错误以收尾这笔为准。
  WhosMergeResult _foldFinal(WhosMergeResult finalPass) {
    final live = _liveTotal;
    if (live == null) return finalPass;
    return WhosMergeResult(
      ok: finalPass.ok,
      error: finalPass.error,
      dbPath: finalPass.dbPath,
      sqlPath: finalPass.sqlPath,
      videosAdded: live.videosAdded + finalPass.videosAdded,
      videosUpdated: live.videosUpdated + finalPass.videosUpdated,
      videosSkipped: finalPass.videosSkipped,
      actressesAdded: live.actressesAdded + finalPass.actressesAdded,
      linksAdded: live.linksAdded + finalPass.linksAdded,
      rankingRows: finalPass.rankingRows,
      frameRows: finalPass.frameRows,
      topicRows: finalPass.topicRows,
      sqlExported: finalPass.sqlExported,
    );
  }

  /// 实时写入一笔（whos 路）：把暂存里已有的事实增量并进
  /// 库，只写 .db 不重导 .sql。失败只打日志不中断爬取——
  /// 暂存事实还在，收尾并入会全量补上（累积对键合并，
  /// 重复并入无副作用）。
  Future<void> _mergeLivePass(
    WhosCrawlStore store,
    String saveDir,
    WhosCrawlSettings settings,
  ) async {
    final merger = WhosLibraryMerger(
      executorFactory: _executorFactory,
      exportStoreFactory: _exportStoreFactory,
    );
    final result = await merger.merge(
      store: store,
      saveDir: saveDir,
      scopeLabel: _scopeLabel(settings),
      exportSql: false,
    );
    if (!result.ok) {
      _log('实时写入这笔没成（${result.error ?? '未知原因'}），不中断爬取，收尾时再补');
      return;
    }
    _foldLive(result);
    if (result.videosAdded > 0 ||
        result.videosUpdated > 0 ||
        result.actressesAdded > 0 ||
        result.linksAdded > 0) {
      _log(
        '已实时写入库：作品新增 ${result.videosAdded} · 更新 '
        '${result.videosUpdated} · 女优新增 ${result.actressesAdded}'
        ' · 关联新增 ${result.linksAdded}（现在去演员库就能看到）',
      );
    }
  }

  /// 实时写入一笔（蜘蛛路）：同 [_mergeLivePass]，走蜘蛛
  /// 合并器（无 .sql 导出这一步）。
  Future<void> _mergeSpiderLive(WhosCrawlStore store, String saveDir) async {
    final merger = WhosSpiderLibraryMerger(executorFactory: _executorFactory);
    final result = await merger.merge(store: store, saveDir: saveDir);
    if (!result.ok) {
      _log('实时写入这笔没成（${result.error ?? '未知原因'}），不中断爬取，收尾时再补');
      return;
    }
    _foldLive(result);
    if (result.videosAdded > 0 || result.videosUpdated > 0) {
      _log(
        '已实时写入库：作品新增 ${result.videosAdded} · 更新 '
        '${result.videosUpdated}（现在去演员库就能看到）',
      );
    }
  }

  void _phaseBegin(WhosCrawlPhase phase, int total) {
    _phaseProgress[phase] = WhosPhaseProgress(
      phase: phase,
      done: 0,
      total: total,
    );
    _runTotal += total;
    _publishProgress(phase);
    _log('—— ${phase.label}：共 $total 项');
  }

  /// 静默开相位（蜘蛛路专用）：只登记进度、不打「共 N 项」。
  /// 蜘蛛站没有 whos 那种预知总量——页数要逐分类取了才
  /// 知道，总数靠 [_phaseGrowTotal] 按实际要取的页逐页
  /// 实算；硬打一个「共 0 项」是假象（2026-12-05 真机报）。
  void _phaseBeginSilent(WhosCrawlPhase phase) {
    _phaseProgress[phase] = WhosPhaseProgress(phase: phase, done: 0, total: 0);
    _publishProgress(phase);
  }

  void _phaseTick(WhosCrawlPhase phase, [int n = 1]) {
    final current = _phaseProgress[phase];
    if (current == null) return;
    _phaseProgress[phase] = WhosPhaseProgress(
      phase: phase,
      done: current.done + n,
      total: current.total,
    );
    _runDone += n;
    _publishProgress(phase);
  }

  void _phaseGrowTotal(WhosCrawlPhase phase, int add) {
    final current = _phaseProgress[phase];
    if (current == null) return;
    _phaseProgress[phase] = WhosPhaseProgress(
      phase: phase,
      done: current.done,
      total: current.total + add,
    );
    _runTotal += add;
    _publishProgress(phase);
  }

  void _publishProgress(WhosCrawlPhase current) {
    _setState(
      state.value.copyWith(
        phases: [
          for (final p in WhosCrawlPhase.values)
            if (_phaseProgress.containsKey(p)) _phaseProgress[p]!,
        ],
        currentPhase: current,
        runDone: _runDone,
        runTotal: _runTotal,
      ),
    );
    final s = state.value;
    if (s.runTotal > 0) {
      unawaited(
        _keepAlive.update(
          'whos ${current.label} ${s.runDone}/${s.runTotal}',
          s.runFraction ?? 0,
        ),
      );
    }
    // 保活确认捎带：开爬满 800ms 后的第一次进度发布查一次
    // 前台服务回执（给原生侧留足启动时间，又不另起定时器）。
    final startedAt = _runStartedAt;
    if (!_foregroundConfirmDone &&
        startedAt != null &&
        DateTime.now().difference(startedAt) >=
            const Duration(milliseconds: 800)) {
      _foregroundConfirmDone = true;
      unawaited(_confirmForegroundAlive());
    }
  }

  /// 通用任务池：[tasks] 顺序即进度序，[runOne] 回 true =
  /// 该项完成（已落标记或本来就完成）；回 false = 取页失败
  /// （未落标记，留下轮）。取消/网络中断时提前收工。
  /// 回 true = 全部任务处理完（失败项留待下轮，不算中断）。
  Future<bool> _runPool<T>(
    WhosCrawlPhase phase,
    List<T> tasks,
    Future<bool> Function(T task) runOne, {
    int? workerCount,
  }) async {
    if (tasks.isEmpty) return true;
    var cursor = 0;
    Future<void> worker() async {
      while (true) {
        if (_cancelled) return;
        await _waitWhilePaused();
        if (_cancelled) return;
        if (_consecutiveFailures >= networkAbortThreshold) return;
        final index = cursor++;
        if (index >= tasks.length) return;
        final ok = await runOne(tasks[index]);
        if (ok) {
          _consecutiveFailures = 0;
        } else {
          _consecutiveFailures++;
          _failedTasks++;
        }
        _phaseTick(phase);
      }
    }

    await Future.wait([
      for (var i = 0; i < (workerCount ?? _activeWorkerCount); i++) worker(),
    ]);
    return !_cancelled && _consecutiveFailures < networkAbortThreshold;
  }

  bool _abortedByNetwork() => _consecutiveFailures >= networkAbortThreshold;

  void _finishCancelled() {
    _setState(
      state.value.copyWith(
        runState: WhosCrawlRunState.cancelled,
        message: '已取消。已爬的都存好了，下次点继续会从断点接着爬。',
      ),
    );
    _log('已取消（断点保留）。');
  }

  void _finishNetworkAbort() {
    _setState(
      state.value.copyWith(
        runState: WhosCrawlRunState.failed,
        error: _noNetworkMessage(),
      ),
    );
    _log('连续取页失败，判定网络/出口不通，已停下（断点保留）。');
  }

  Future<void> _run(
    WhosCrawlSettings settings,
    WhosCrawlStore store,
    String saveDir,
  ) async {
    _phaseProgress.clear();
    _runDone = 0;
    _runTotal = 0;
    _liveTotal = null;
    final mode = settings.mode;

    // 实时写入（用户 2026-12-05 令）：每个阶段一爬完就增量
    // 并入一次库，不等全部阶段跑完；早停出口也会先收尾
    // 并入再收工（见 _stopEarly）。
    if (mode == WhosCrawlMode.actress) {
      if (!await _phaseActressPages(settings, store, onlyActress: true)) {
        {
          await _stopEarly(store, saveDir, settings);
          return;
        }
      }
      await _mergeLivePass(store, saveDir, settings);
    } else {
      final wantVideos = mode == WhosCrawlMode.full || settings.catVideoLibrary;
      if (wantVideos) {
        if (!await _phaseVideos(settings, store)) {
          await _stopEarly(store, saveDir, settings);
          return;
        }
        await _mergeLivePass(store, saveDir, settings);
        if (!await _phaseDetails(store)) {
          await _stopEarly(store, saveDir, settings);
          return;
        }
        await _mergeLivePass(store, saveDir, settings);
      }
      if (mode == WhosCrawlMode.full) {
        if (!await _phaseActressIndex(store)) {
          await _stopEarly(store, saveDir, settings);
          return;
        }
        await _mergeLivePass(store, saveDir, settings);
        if (!await _phaseActressPages(settings, store)) {
          {
            await _stopEarly(store, saveDir, settings);
            return;
          }
        }
        await _mergeLivePass(store, saveDir, settings);
      }
      final wantRanking =
          mode == WhosCrawlMode.full || settings.catRankingSubs.isNotEmpty;
      if (wantRanking) {
        if (!await _phaseRanking(settings, store)) {
          await _stopEarly(store, saveDir, settings);
          return;
        }
        await _mergeLivePass(store, saveDir, settings);
      }
      final wantFrames =
          mode == WhosCrawlMode.full || settings.catFrameDims.isNotEmpty;
      if (wantFrames) {
        if (!await _phaseFrames(settings, store)) {
          await _stopEarly(store, saveDir, settings);
          return;
        }
        await _mergeLivePass(store, saveDir, settings);
      }
      final wantTopics =
          mode == WhosCrawlMode.full || settings.catTopicCats.isNotEmpty;
      if (wantTopics) {
        if (!await _phaseTopics(settings, store)) {
          await _stopEarly(store, saveDir, settings);
          return;
        }
        await _mergeLivePass(store, saveDir, settings);
      }
    }

    // 收尾落库：把工作区全部事实并进单库（累积合并）并重导
    // .sql；上报口径＝各笔实时写入累计＋这笔收尾（_foldFinal）。
    _phaseBegin(WhosCrawlPhase.build, 1);
    final merger = WhosLibraryMerger(
      executorFactory: _executorFactory,
      exportStoreFactory: _exportStoreFactory,
    );
    final result = await merger.merge(
      store: store,
      saveDir: saveDir,
      scopeLabel: _scopeLabel(settings),
      onProgress: (done, total) {
        final current = _phaseProgress[WhosCrawlPhase.build];
        if (current != null && total > 0) {
          _phaseProgress[WhosCrawlPhase.build] = WhosPhaseProgress(
            phase: WhosCrawlPhase.build,
            done: done == total ? 1 : 0,
            total: 1,
          );
          _publishProgress(WhosCrawlPhase.build);
        }
      },
      isCancelled: () => _cancelled,
    );
    _phaseTick(WhosCrawlPhase.build);
    if (_cancelled) return _finishCancelled();
    final report = _foldFinal(result);
    if (result.ok && _failedTasks > 0) {
      _log('落库完成：${report.summaryZh}');
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          mergeResult: report,
          error:
              '有 $_failedTasks 项没取到（已保留断点、没取到的下次自动重取）；'
              '已取到的部分已并进库：${report.summaryZh}。',
        ),
      );
      _log('本轮收工：$_failedTasks 项未取到，下轮重取。');
    } else if (result.ok) {
      _log('落库完成：${report.summaryZh}');
      if (result.error != null) _log(result.error!);
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.completed,
          mergeResult: report,
          message:
              '爬取完成，库已更新：${report.summaryZh}。'
              '文件在 ${report.dbPath}',
        ),
      );
      _log('全部完成。库文件：${report.dbPath}');
    } else {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          error: result.error ?? '落库失败',
          mergeResult: result,
        ),
      );
      _log('落库失败：${result.error ?? ''}');
    }
  }

  // ---------------------------------------------------------------------
  // 8k影库整站爬取（用户 2026-12-20 令）：与 whos 同窗口
  // 同口径——后台最小化继续、悬浮进度、真取消、断点续爬；
  // 不能爬的分类入口剔除勾不到；域名动态重解析；翻墙线
  // 无梯子中文提示；合并走临时库原子切换不锁读取。
  // ---------------------------------------------------------------------

  String _ykBase = yk8SeedBaseUrl;

  Future<({int? status, String body})?> _ykFetch(String url) async {
    final override = _yk8FetchOverride;
    if (override != null) return override(url);
    // 直连优先（8k 无盾）；404 如实回状态记死页；其余失败
    // 再走 whos 多通道兜底（代取/浏览器），全灭回 null
    // 不写完成标记。
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 30);
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set(
          HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
          'AppleWebKit/605.1.15',
        );
        final resp = await req.close().timeout(const Duration(seconds: 60));
        final body = await resp.transform(utf8.decoder).join();
        if (resp.statusCode == 404) return (status: 404, body: '');
        if (resp.statusCode == 200 && body.length >= 5000) {
          return (status: 200, body: body);
        }
      } finally {
        client.close(force: true);
      }
    } catch (_) {}
    final fallback = await _fetcher.fetch(url, minLength: 5000);
    if (fallback != null) return (status: 200, body: fallback);
    return null;
  }

  void _finishYkNetworkAbort() {
    const msg =
        '8k影库取不到页面：这个站走翻墙线，没开梯子/VPN 时连不上，'
        '或当前域名已失效。已爬的都存好了，开梯子后点「继续爬取」'
        '会重解析域名并从断点接着爬。';
    _setState(
      state.value.copyWith(runState: WhosCrawlRunState.failed, error: msg),
    );
    _log(msg);
  }

  /// 8k 合并串行链：检查点合并与收尾/取消合并排队跑，
  /// 不并发复制切换同一目标库。
  Future<void> _ykMergeTail = Future.value();

  /// 本轮 8k 合并累计实数（用户 2026-12-20 12:36 令统计
  /// 显示新增作品与新增女优增加）：索引合并、检查点合并、
  /// 收尾合并逐次累加，日志与完成文案报累计，不只报最后
  /// 一次合并（最后一次常是 0，看着像没增加）。
  int _ykTotalVideosAdded = 0;
  int _ykTotalVideosMerged = 0;
  int _ykTotalPlayLinesAdded = 0;
  int _ykTotalActressesAdded = 0;
  int _ykTotalLinksAdded = 0;
  int _ykTotalTagsAdded = 0;

  String get _ykTotalsZh =>
      '本轮累计新增作品 $_ykTotalVideosAdded · 同番号合并 '
      '$_ykTotalVideosMerged · 新增播放线路 $_ykTotalPlayLinesAdded · '
      '新增女优 $_ykTotalActressesAdded · 关联新增 $_ykTotalLinksAdded · '
      '标签新增 $_ykTotalTagsAdded';

  Future<Yk8MergeResult> _mergeYk8(
    Yk8CrawlStore store,
    String saveDir,
    WhosCrawlSettings settings,
  ) {
    final task = _ykMergeTail.then(
      (_) => _mergeYk8Once(store, saveDir, settings),
    );
    _ykMergeTail = task.then((_) {}, onError: (_) {});
    return task;
  }

  Future<Yk8MergeResult> _mergeYk8Once(
    Yk8CrawlStore store,
    String saveDir,
    WhosCrawlSettings settings,
  ) async {
    // 合并目标（用户 2026-12-20 12:35 定版）：爬取保存的
    // 数据进导入区数据库合并关联、新增播放链接线路，不只
    // 是单独 8k 库计数。已激活导入库在就并进它（临时库
    // 合并原子切换回原位、原库 .bak，读取不锁）；没导入
    // 库才回落单独 8k影库女优库.db 并明示。
    String? importedPath;
    try {
      importedPath =
          await (_ykImportedDbPathOverride?.call() ??
              () async {
                final status = await ActressDbSource.instance.status();
                return status.activated ? status.imported.dbPath : null;
              }());
    } catch (_) {
      importedPath = null;
    }
    final intoImported =
        importedPath != null &&
        importedPath.isNotEmpty &&
        File(importedPath).existsSync();
    // 合并本身不认爬取取消（2026-12-20 12:34 定根：旧实现
    // 把 _cancelled 传给合并器，用户点取消后合并在作品循环
    // 里自判取消删临时库，已爬的播放链接永远落不了库；
    // 且合并只在收尾跑，爬取中途库里一直没有新线路）。
    // 现在取消/中断也把已爬部分并完再停，检查点合并同理。
    final result = await Yk8LibraryMerger(executorFactory: _executorFactory)
        .merge(
          store: store,
          saveDir: saveDir,
          scopeLabel: '8k影库整站爬取',
          targetDbPath: intoImported ? importedPath : null,
        );
    if (result.ok) {
      _ykTotalVideosAdded += result.videosAdded;
      _ykTotalVideosMerged += result.videosMerged;
      _ykTotalPlayLinesAdded += result.playLinesAdded;
      _ykTotalActressesAdded += result.actressesAdded;
      _ykTotalLinksAdded += result.linksAdded;
      _ykTotalTagsAdded += result.tagsAdded;
      if (intoImported) {
        ActressDbSource.instance.notifyChanged();
        _log('已并入导入区数据库：${result.summaryZh}（${result.dbPath}）');
      } else {
        _log(
          '未检测到已激活的导入区数据库，先并入 8k影库库：'
          '${result.summaryZh}（${result.dbPath}）；导入女优库后'
          '再爬会自动合并关联进导入区。',
        );
      }
      _log(_ykTotalsZh);
    } else {
      _log('并入数据库没成（${result.error ?? '未知原因'}），断点保留');
    }
    return result;
  }

  Future<void> _runYk8(WhosCrawlSettings settings, String saveDir) async {
    _phaseProgress.clear();
    _runDone = 0;
    _runTotal = 0;
    _liveTotal = null;
    _ykTotalVideosAdded = 0;
    _ykTotalVideosMerged = 0;
    _ykTotalPlayLinesAdded = 0;
    _ykTotalActressesAdded = 0;
    _ykTotalLinksAdded = 0;
    _ykTotalTagsAdded = 0;
    final store = await _openYk8Store();
    if (!settings.ykActresses &&
        !settings.ykStudios &&
        !settings.ykCategories &&
        !settings.ykDetailPlay) {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          error: '8k影库范围一项都没勾：至少勾一项再开始。',
        ),
      );
      return;
    }

    // 域名重解析：上次落盘域名优先、种子兜底，取首页解析
    // canonical 定当前域名；两处都取不到按翻墙线提示停下。
    _phaseBeginSilent(WhosCrawlPhase.actressIndex);
    String? home;
    final candidates = <String>{
      if (store.baseUrl.isNotEmpty) store.baseUrl,
      yk8SeedBaseUrl,
    };
    for (final base in candidates) {
      final r = await _ykFetch('$base/');
      if (r != null && r.status == 200 && r.body.length >= 5000) {
        _ykBase = yk8ResolveBaseUrl(r.body) ?? base;
        home = r.body;
        break;
      }
    }
    if (home == null) {
      _finishYkNetworkAbort();
      return;
    }
    if (store.baseUrl != _ykBase) {
      _log('8k影库当前域名：$_ykBase');
      store.baseUrl = _ykBase;
      await store.saveMeta();
    }
    _baseUrl = _ykBase;

    // 分类清单：能爬/剔除分开计数，剔除的只记数不进设置面、
    // 不进爬取任务（用户勾不到）。
    final allCats = yk8ParseCategories(home);
    if (allCats.isNotEmpty) {
      store.categories = allCats;
      await store.saveMeta();
    }
    final crawlableCats = [
      for (final c in store.categories)
        if (!c.excluded) c,
    ];
    final excludedCount = store.categories.length - crawlableCats.length;
    final catNames = {for (final c in crawlableCats) c.name}.length;
    _log(
      '分类入口 ${store.categories.length} 个：能爬 ${crawlableCats.length} 个'
      '（归一 $catNames 个分类名），剔除 $excludedCount 个不能爬的入口',
    );

    Future<bool> stopEarly() async {
      await _mergeYk8(store, saveDir, settings);
      if (_cancelled) {
        _finishCancelled();
      } else {
        _finishYkNetworkAbort();
      }
      return false;
    }

    // 索引：女优/片商单页全量。
    var actresses = await store.loadActresses();
    var studios = await store.loadStudios();
    final indexTasks = <String>[
      if (settings.ykActresses) 'actor',
      if (settings.ykStudios) 'studio',
    ];
    if (indexTasks.isNotEmpty) {
      _phaseBegin(WhosCrawlPhase.actressIndex, indexTasks.length);
      final ok = await _runPool(WhosCrawlPhase.actressIndex, indexTasks, (
        kind,
      ) async {
        final r = await _ykFetch('$_ykBase/$kind.html');
        if (r == null || r.status != 200 || r.body.length < 5000) {
          return false;
        }
        if (kind == 'actor') {
          final rows = yk8ParseActressIndex(r.body);
          if (rows.isEmpty) return false;
          await store.appendActresses(rows);
          _log('女优索引 ${rows.length} 人');
        } else {
          final rows = yk8ParseStudioIndex(r.body);
          if (rows.isEmpty) return false;
          await store.appendStudios(rows);
          _log('片商索引 ${rows.length} 个');
        }
        return true;
      });
      if (!ok) {
        await stopEarly();
        return;
      }
      actresses = await store.loadActresses();
      studios = await store.loadStudios();
      await _mergeYk8(store, saveDir, settings);
      if (_cancelled) return _finishCancelled();
    }

    // 同时爬（用户 2026-12-20 追问定版）：视频列表与详情
    // 播放链接同一条流水线——列表工人爬到一页作品当场把
    // vid 入队，详情工人并行取详情+播放页，不等全部列表
    // 爬完。工人分配：总数取设置并发，列表占约三分之一
    // （一页 16 部、详情每部两取，详情是瓶颈多分），其余
    // 全给详情；并发设 1 时也各保 1 个工人流水线不断。
    // 断点口径不变：列表页/详情取页成功才写完成标记，
    // 失败不写、下轮重取，已完成不重取；取消/暂停两类
    // 工人同闸同停，后台保活走既有前台服务。
    final listWorkers = settings.ykDetailPlay
        ? (_activeWorkerCount <= 2 ? 1 : (_activeWorkerCount / 3).ceil())
        : _activeWorkerCount;
    final detailWorkers = settings.ykDetailPlay
        ? (_activeWorkerCount - listWorkers).clamp(1, 10)
        : 0;
    final detailQueue = <int>[];
    final detailEnqueued = <int>{};
    var detailProducerDone = false;
    Completer<void>? detailSignal;
    void wakeDetailWorkers() {
      final signal = detailSignal;
      detailSignal = null;
      signal?.complete();
    }

    void enqueueDetail(int vid) {
      if (!settings.ykDetailPlay || vid <= 0) return;
      if (store.detailDone.contains(vid) ||
          store.detailDead.contains(vid) ||
          !detailEnqueued.add(vid)) {
        return;
      }
      detailQueue.add(vid);
      _phaseGrowTotal(WhosCrawlPhase.detail, 1);
      wakeDetailWorkers();
    }

    // 本轮详情实数：成功部数 / 取到的播放链接条数 / 播放页
    // 无链接部数。详情进度条只数尝试（含失败），播放链接
    // 有没有必须看这组实数与合并日志，不能只看进度涨。
    var detailOkCount = 0;
    var playUrlsTaken = 0;
    var emptyPlayCount = 0;
    var sinceCheckpoint = 0;

    /// 回 -1 = 没取到（不写完成标记）；>=0 = 本部取到的
    /// 播放链接条数（404 死页回 0 算处理完）。
    Future<int> fetchDetailPlay(int vid) async {
      final r = await _ykFetch('$_ykBase/video/info/$vid.html');
      if (r != null && r.status == 404) {
        await store.markDetailDead(vid);
        return 0;
      }
      if (r == null || r.status != 200 || r.body.length < 5000) {
        return -1;
      }
      final d = yk8ParseDetail(r.body);
      final pr = await _ykFetch('$_ykBase/video/play/$vid.html');
      if (pr == null || pr.status != 200 || pr.body.length < 5000) {
        // 详情事实先落暂存，播放没取到不写完成标记下轮重取。
        await store.appendWorks([
          Yk8Work(
            vid: vid,
            code: d.code,
            actressNames: {if (d.actress.isNotEmpty) d.actress},
            studioNames: {if (d.studio.isNotEmpty) d.studio},
          ),
        ]);
        return -1;
      }
      final urls = yk8ParsePlayUrls(pr.body).toSet();
      if (urls.isEmpty) {
        // 播放页取到了却没有 m3u8：不写完成标记（旧实现照
        // 样记完成，这部永远没有播放链接还看不出来），
        // 详情事实落暂存，下轮重取播放页。
        emptyPlayCount++;
        if (emptyPlayCount <= 3 || emptyPlayCount % 20 == 0) {
          _log('播放页没有解析到播放链接（vid $vid，累计 $emptyPlayCount 部），下轮重取');
        }
        await store.appendWorks([
          Yk8Work(
            vid: vid,
            code: d.code,
            actressNames: {if (d.actress.isNotEmpty) d.actress},
            studioNames: {if (d.studio.isNotEmpty) d.studio},
          ),
        ]);
        return -1;
      }
      await store.appendWorks([
        Yk8Work(
          vid: vid,
          code: d.code,
          actressNames: {if (d.actress.isNotEmpty) d.actress},
          studioNames: {if (d.studio.isNotEmpty) d.studio},
          playUrls: urls,
          detailDone: true,
        ),
      ]);
      await store.markDetailDone(vid);
      return urls.length;
    }

    Future<void> detailWorker() async {
      while (true) {
        if (_cancelled) return;
        await _waitWhilePaused();
        if (_cancelled) return;
        if (_consecutiveFailures >= networkAbortThreshold) return;
        if (detailQueue.isEmpty) {
          if (detailProducerDone) return;
          detailSignal ??= Completer<void>();
          await detailSignal!.future;
          continue;
        }
        final vid = detailQueue.removeAt(0);
        final taken = await fetchDetailPlay(vid);
        if (taken >= 0) {
          _consecutiveFailures = 0;
          detailOkCount++;
          playUrlsTaken += taken;
          sinceCheckpoint++;
          // 检查点合并（每 20 部详情成功）：播放链接当场
          // 并进导入区数据库新增线路，不等整站爬完/取消
          // 才落库——爬取中途打开演员库就能看到新线路。
          if (sinceCheckpoint >= 20) {
            sinceCheckpoint = 0;
            _log(
              '播放链接已取 $playUrlsTaken 条（详情成功 $detailOkCount 部），'
              '检查点合并进数据库…',
            );
            await _mergeYk8(store, saveDir, settings);
          }
        } else {
          _consecutiveFailures++;
          _failedTasks++;
        }
        _phaseTick(WhosCrawlPhase.detail);
      }
    }

    var detailFutures = const <Future<void>>[];
    if (settings.ykDetailPlay) {
      _phaseBeginSilent(WhosCrawlPhase.detail);
      // 断点里已爬到但详情没取的作品开爬即入队，与本轮
      // 列表同时推进（续爬不重取已完成详情）。
      final existing = await store.loadWorks();
      final pending = [
        for (final vid in existing.keys)
          if (!store.detailDone.contains(vid) &&
              !store.detailDead.contains(vid))
            vid,
      ]..sort((a, b) => b.compareTo(a));
      for (final vid in pending) {
        enqueueDetail(vid);
      }
      _log(
        '8k影库同时爬：列表工人 $listWorkers · 详情播放链接工人 '
        '$detailWorkers，列表爬到的作品当场入队取详情+播放链接，'
        '不等列表爬完（断点待取详情 ${pending.length} 部）',
      );
      detailFutures = [for (var i = 0; i < detailWorkers; i++) detailWorker()];
    }

    // 列表：女优/片商/分类三面，页深优先扩页到爬完；
    // 失败页不写标记、404 记死页跳过。每页作品落暂存后
    // 当场入详情队列（详情工人同时在取）。
    Future<bool> listPhase(
      WhosCrawlPhase phase,
      String kind,
      List<({int id, String name})> owners,
    ) async {
      if (owners.isEmpty) return true;
      _phaseBeginSilent(phase);
      while (true) {
        final tasks = <({int page, int id, String name})>[];
        for (final owner in owners) {
          final total =
              store.ownerTotals[Yk8CrawlStore.ownerKey(kind, owner.id)] ?? 1;
          for (var page = 1; page <= total; page++) {
            if (!store.pagesDone.contains(
              Yk8CrawlStore.pageKey(kind, owner.id, page),
            )) {
              tasks.add((page: page, id: owner.id, name: owner.name));
            }
          }
        }
        tasks.sort((a, b) => a.page.compareTo(b.page));
        if (tasks.isEmpty) return true;
        _phaseGrowTotal(phase, tasks.length);
        _log('${phase.label}列表：本轮 ${tasks.length} 页');
        final ok = await _runPool(phase, tasks, (task) async {
          final url = kind == 'category'
              ? '$_ykBase/video/type/${task.id}/${task.page}.html'
              : '$_ykBase/video/type/$kind/${task.id}/${task.page}.html';
          final r = await _ykFetch(url);
          if (r != null && r.status == 404) {
            await store.markPageDone(kind, task.id, task.page);
            return true;
          }
          if (r == null || r.status != 200 || r.body.length < 5000) {
            return false;
          }
          final total = yk8ParseTotalPages(r.body);
          if (total != null) {
            store.ownerTotals[Yk8CrawlStore.ownerKey(kind, task.id)] = total;
          }
          final cards = yk8ParseListCards(r.body);
          for (final w in cards) {
            if (kind == 'actor') w.actressNames.add(task.name);
            if (kind == 'studio') w.studioNames.add(task.name);
            if (kind == 'category') w.tags.add(task.name);
          }
          await store.appendWorks(cards);
          for (final w in cards) {
            enqueueDetail(w.vid);
          }
          await store.markPageDone(kind, task.id, task.page);
          return true;
        }, workerCount: listWorkers);
        await store.saveMeta();
        if (!ok) return false;
      }
    }

    var listOk = true;
    if (settings.ykActresses) {
      listOk = await listPhase(WhosCrawlPhase.actressPages, 'actor', [
        for (final a in actresses) (id: a.id, name: a.name),
      ]);
    }
    if (listOk && settings.ykStudios) {
      listOk = await listPhase(WhosCrawlPhase.ykStudios, 'studio', [
        for (final s in studios) (id: s.id, name: s.name),
      ]);
    }
    if (listOk && settings.ykCategories) {
      listOk = await listPhase(WhosCrawlPhase.ykCategories, 'category', [
        for (final c in crawlableCats) (id: c.typeId, name: c.name),
      ]);
    }
    // 列表生产结束（或取消/网络中断）：详情工人把队列里
    // 已入队的取完或随取消/中断同停，再合并——合并时
    // 没有工人在写暂存，读到的事实完整。
    detailProducerDone = true;
    wakeDetailWorkers();
    await Future.wait(detailFutures);
    if (!listOk) {
      await stopEarly();
      return;
    }
    if (_cancelled) {
      await _mergeYk8(store, saveDir, settings);
      return _finishCancelled();
    }

    _phaseBegin(WhosCrawlPhase.build, 1);
    final result = await _mergeYk8(store, saveDir, settings);
    _phaseTick(WhosCrawlPhase.build);
    if (_cancelled) return _finishCancelled();
    // 报告统计报本轮累计（索引+检查点+收尾），新增作品/
    // 新增女优/新增播放线路都是实数增加。
    final report = WhosMergeResult(
      ok: result.ok,
      error: result.error,
      dbPath: result.dbPath,
      videosAdded: _ykTotalVideosAdded,
      videosUpdated: _ykTotalVideosMerged,
      actressesAdded: _ykTotalActressesAdded,
      linksAdded:
          _ykTotalLinksAdded + _ykTotalPlayLinesAdded + _ykTotalTagsAdded,
    );
    if (result.ok && _failedTasks > 0) {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          mergeResult: report,
          error:
              '有 $_failedTasks 项没取到（断点保留、没取到的下次自动重取）；'
              '已取到的部分已并进库：$_ykTotalsZh。',
        ),
      );
    } else if (result.ok) {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.completed,
          mergeResult: report,
          message: '8k影库爬取完成，库已更新：$_ykTotalsZh。文件在 ${result.dbPath}',
        ),
      );
      _log('全部完成。库文件：${result.dbPath}');
    } else {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          error: result.error,
          mergeResult: report,
        ),
      );
    }
  }

  /// 蜘蛛路径的失败出口：中文原因上屏＋进日志，不许静默。
  void _failSpider(String reason) {
    _setState(
      state.value.copyWith(runState: WhosCrawlRunState.failed, error: reason),
    );
    _log(reason);
  }

  /// 蜘蛛条目 → 暂存记录：播放地址经蜘蛛详情＋取流接口
  /// 现取（详情取不到不拖垮整页：先落列表事实，地址留空，
  /// 后续打开/再爬时补）。
  Future<List<WhosVideoRecord>> _spiderRecords(
    DramaSiteContentClient client,
    List<DramaSiteItem> items,
    int page, {
    String categoryName = '',
  }) async {
    final records = <WhosVideoRecord>[];
    for (final item in items) {
      if (item.id.isEmpty) continue;
      var playUrl = '';
      var detailUrl = '';
      try {
        final detail = await client.detail(item.id);
        detailUrl = _detailUrlOf(detail);
        if (detail.episodes.isNotEmpty) {
          playUrl = (await client.playSource(detail.episodes.first)).url;
        }
      } catch (_) {
        // 详情/取流失败只丢这一条的播放地址，列表事实照落。
      }
      // 活链接才入库（2026-12-08 用户令）：拿不到地址、或地址已死
      // 的作品不留进库，逐条记数、收尾汇总一行，不逐条刷屏。
      if (playUrl.isNotEmpty && !await _isLivePlayUrl(playUrl)) {
        _deadPlayUrls++;
        continue;
      }
      if (records.isEmpty &&
          !_loggedFirstVideo &&
          playUrl.isNotEmpty &&
          item.title.trim().isNotEmpty) {
        _loggedFirstVideo = true;
        _log(
          '首部：分类「${categoryName.isEmpty ? '默认' : categoryName}」'
          '第一部《${item.title.trim()}》',
        );
      }
      records.add(
        WhosVideoRecord(
          code: item.id,
          title: item.title,
          pic: item.cover,
          hash: '',
          m3u8: playUrl,
          page: page,
          detailUrl: detailUrl,
        ),
      );
    }
    return records;
  }

  /// 详情页地址：站方详情接口给了就用，没给就是空串（不硬拼）。
  String _detailUrlOf(DramaSiteDetail detail) {
    for (final key in const ['detailUrl', 'detail_url', 'url', 'link']) {
      final value = detail.extra[key]?.trim() ?? '';
      if (value.startsWith('http://') || value.startsWith('https://')) {
        return value;
      }
    }
    return '';
  }

  /// 活链接校验（轻量探活）：只取头一小段，不整片下载。
  /// m3u8 要求真拿到清单头（`#EXTM3U`），mp4 之类只看 2xx/3xx。
  Future<bool> _isLivePlayUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
    final isHls =
        uri.path.toLowerCase().endsWith('.m3u8') ||
        url.toLowerCase().contains('.m3u8');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..userAgent =
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120 Mobile Safari/537.36';
    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 8));
      request.headers.set('Range', 'bytes=0-2047');
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode < 200 || response.statusCode >= 400) {
        await response.drain<void>();
        return false;
      }
      if (!isHls) {
        await response.drain<void>();
        return true;
      }
      final head = await response
          .transform(utf8.decoder)
          .take(1)
          .join()
          .timeout(const Duration(seconds: 10));
      return head.contains('#EXTM3U') || head.contains('#EXTINF');
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 按站 id 拿蜘蛛客户端：先走登记表；拿不到再试一次
  /// 「随包站点模块按需装回」——影视区站点 2026-12-05 起搬到了
  /// 模块库，装回来之后登记表才认这个 id。两步都不行才回 null。
  Future<DramaSiteContentClient?> _resolveSpiderClient(String siteId) async {
    Future<DramaSiteContentClient?> attempt() async {
      try {
        return await _spiderClientResolver(siteId);
      } catch (_) {
        return null;
      }
    }

    final first = await attempt();
    if (first != null) return first;
    try {
      await BuiltinSiteModules.load();
      if (!BuiltinSiteModules.contains(siteId)) return null;
      final ok = await BuiltinSiteModules.install(siteId);
      if (!ok) return null;
      await SourceRegistry.instance.installBuiltinSite(siteId);
      _log('「$siteId」此前没装回，已按需装入后重试');
      return await attempt();
    } catch (_) {
      return null;
    }
  }

  /// Python 蜘蛛的依赖自检：与插件市场同一个运行时（Chaquopy），
  /// 依赖是随包编译进去的——缺什么就如实点名拦下，不装作能跑。
  Future<String?> _spiderDependencyProblem(
    DramaSiteContentClient client,
    String siteName,
  ) async {
    if (client is! PySiteContentClient) return null;
    String source;
    try {
      source = await File(client.pyPath).readAsString();
    } catch (_) {
      return '「$siteName」的 Python 引擎文件读不到（${client.pyPath}），'
          '没法自检依赖；已停下，没有改用裸抓。';
    }
    try {
      final status = await PyBridge.status();
      if (!status.available) {
        return '「$siteName」要走 Python 引擎，但这台机器的 Python 运行时'
            '没就绪：${status.detail}';
      }
      final validation = await PyBridge.validate(source);
      if (validation == null) return null;
      if (validation.missing.isNotEmpty) {
        final modules = validation.missing.join('、');
        return '「$siteName」的蜘蛛要用 Python 模块：$modules——当前安装包'
            '没有带这些依赖（依赖是打包时随包装好的，装不成插件市场的'
            '那种运行时装），这一站跳过；没有改用裸抓。';
      }
      if (!validation.ok) {
        return '「$siteName」的蜘蛛自检没通过：'
            '${validation.error.isEmpty ? '引擎没给出原因' : validation.error}；'
            '这一站跳过，没有改用裸抓。';
      }
      return null;
    } catch (error) {
      return '「$siteName」的蜘蛛依赖自检异常：'
          '${error.toString().split('\n').first}；这一站跳过。';
    }
  }

  /// 蜘蛛路径编排（2026-12-04 引擎补令）：目标站是蜘蛛
  /// 登记时，选站→按登记引擎拿蜘蛛客户端→蜘蛛分类/详情
  /// 接口分页取数→蜘蛛暂存→落库（[WhosSpiderLibraryMerger]）。
  /// 模式三档与页码/上限继续作编排参数：整站全量＝站的
  /// 全部分类逐页；按分类＝whos 的面勾选是 whos 站内结构、
  /// 映射不到蜘蛛分类，同样按站自己的全部分类爬（日志写
  /// 明）；按女优＝走蜘蛛站内搜索接口按名取数。
  Future<void> _runSpider(
    WhosCrawlSettings settings,
    WhosCrawlStore store,
    String saveDir,
  ) async {
    _phaseProgress.clear();
    _runDone = 0;
    _runTotal = 0;
    _liveTotal = null;
    _loggedFirstVideo = false;
    _deadPlayUrls = 0;
    final siteId = settings.targetSiteId;
    final siteName = settings.targetSiteName;
    final engine = settings.targetEngine;
    final engineLabel = WhosCrawlEngine.labelOf(engine);

    if (engine == WhosCrawlEngine.unsupported) {
      _failSpider(
        '「$siteName」这个站的登记类型在本机还没有可调用的爬虫引擎'
        '（例如 JS 站点运行时尚未接入），没法用引擎爬取；已停下，'
        '没有改用裸抓。',
      );
      return;
    }
    _log('目标站走蜘蛛层取数：「$siteName」（$engineLabel）');
    final client = await _resolveSpiderClient(siteId);
    if (client == null) {
      _failSpider(
        '「$siteName」在登记里找不到可用的蜘蛛客户端（站可能已被'
        '删除或停用，或它的引擎文件不在本机），没法爬；已停下，'
        '没有改用裸抓。',
      );
      return;
    }
    // Python 蜘蛛：先做一次依赖自检（与插件市场同一个 Chaquopy
    // 运行时、同一批随包依赖），缺依赖就中文拦下，不装作能跑。
    final depProblem = await _spiderDependencyProblem(client, siteName);
    if (depProblem != null) {
      _failSpider(depProblem);
      return;
    }
    if (_cancelled) return _finishCancelled();

    // 相位按蜘蛛接口来：whos 的分段流程（视频列表/详情/演员
    // 索引…）对蜘蛛站不适用，整段跳过；这一轮就一件事——
    // 按蜘蛛自己的分类逐页取数，总页数边取边实算，不预设。
    _log('蜘蛛站不用 whos 的分段流程，这一轮按它的分类逐页取数，进度按实际页数算');
    _phaseBeginSilent(WhosCrawlPhase.videos);
    var aborted = false;

    if (settings.mode == WhosCrawlMode.actress) {
      final name = settings.actressName.trim();
      _phaseGrowTotal(WhosCrawlPhase.videos, 1);
      List<DramaSiteItem> hits;
      try {
        hits = await client.search(name);
      } catch (error) {
        _failSpider(
          '「$siteName」的蜘蛛搜索接口取数失败：'
          '${error.toString().split('\n').first}。已停下，断点保留。',
        );
        return;
      }
      if (_cancelled) return _finishCancelled();
      final records = await _spiderRecords(
        client,
        hits,
        1,
        categoryName: '搜索：$name',
      );
      await store.appendSpiderVideoPage(
        siteId: siteId,
        categoryId: '__search__',
        categoryName: '搜索：$name',
        page: 1,
        records: records,
      );
      _phaseTick(WhosCrawlPhase.videos);
      _log('按女优走站内搜索「$name」：取到 ${records.length} 条，已暂存');
      await _mergeSpiderLive(store, saveDir);
    } else {
      if (settings.mode == WhosCrawlMode.category) {
        _log('按分类模式：勾选面是 whos 站内结构，蜘蛛站按它自己的全部分类爬');
      }
      List<DramaSiteCategory> categories;
      try {
        categories = await client.categories();
      } catch (error) {
        _failSpider(
          '「$siteName」的蜘蛛分类接口取数失败：'
          '${error.toString().split('\n').first}。已停下，断点保留。',
        );
        return;
      }
      if (categories.isEmpty) {
        categories = const [DramaSiteCategory('', '全部')];
      }
      _log('蜘蛛分类 ${categories.length} 个，开始逐分类分页取数');
      final startPage = settings.videoStartPage < 1
          ? 1
          : settings.videoStartPage;
      // 页上限：设置里给了就按设置；没给给一个防失控硬顶
      // （蜘蛛站分类页数有限，2000 页足够全量，撞顶会打日志）。
      final pageLimit = settings.videoPageLimit ?? 2000;
      outer:
      for (final category in categories) {
        var fetched = 0;
        var page = startPage;
        while (fetched < pageLimit) {
          if (_cancelled) break outer;
          await _waitWhilePaused();
          if (_cancelled) break outer;
          if (aborted) break outer;
          final key = WhosCrawlStore.spiderPageKey(siteId, category.id, page);
          if (store.spiderPagesDone.contains(key)) {
            // 断点已有的页也计进本轮进度（总数/已完成同步涨，
            // 不然续跑时进度会长期缩水）。
            _phaseGrowTotal(WhosCrawlPhase.videos, 1);
            _phaseTick(WhosCrawlPhase.videos);
            page++;
            continue;
          }
          // 总页数实算：每要取一页，总数先涨一页，取完再记完成。
          _phaseGrowTotal(WhosCrawlPhase.videos, 1);
          DramaSiteCatalogPage result;
          try {
            result = await client.catalog(category.id, page);
            _consecutiveFailures = 0;
          } catch (error) {
            _consecutiveFailures++;
            _failedTasks++;
            _phaseTick(WhosCrawlPhase.videos);
            _log(
              '分类「${category.name}」第 $page 页取数失败'
              '（${error.toString().split('\n').first}），不落标记、下轮重取',
            );
            if (_consecutiveFailures >= networkAbortThreshold) {
              aborted = true;
            }
            page++;
            fetched++;
            continue;
          }
          final records = await _spiderRecords(
            client,
            result.items,
            page,
            categoryName: category.name,
          );
          await store.appendSpiderVideoPage(
            siteId: siteId,
            categoryId: category.id,
            categoryName: category.name,
            page: page,
            records: records,
          );
          _phaseTick(WhosCrawlPhase.videos);
          fetched++;
          if (!result.hasMore || result.items.isEmpty) break;
          page++;
        }
        if (fetched >= pageLimit) {
          _log('分类「${category.name}」已达本轮页上限 $pageLimit 页，余下下轮续爬');
        }
        // 实时写入：一个分类爬完就并入一次库，不等全站爬完。
        await _mergeSpiderLive(store, saveDir);
      }
    }

    if (_cancelled) {
      // 取消也先把已暂存的并入再收工（蜘蛛合并器无导出
      // 步骤，实时并入即收尾口径）。
      await _mergeSpiderLive(store, saveDir);
      return _finishCancelled();
    }
    if (aborted) {
      await _mergeSpiderLive(store, saveDir);
      _failSpider(
        '「$siteName」的蜘蛛接口连续取数失败，已停下（多半是网络'
        '不通或站本身打不开）。已取到的都已写入库，恢复后点「继续'
        '爬取」会从断点接着爬。',
      );
      return;
    }

    if (_deadPlayUrls > 0) {
      _log('本轮有 $_deadPlayUrls 条取不到活链接（死链/取流为空），没有写进库');
    }

    // 收尾落库：蜘蛛暂存并进同一个库（来源如实记站 id）；
    // 上报口径＝各笔实时写入累计＋这笔收尾（_foldFinal）。
    _phaseBegin(WhosCrawlPhase.build, 1);
    final merger = WhosSpiderLibraryMerger(executorFactory: _executorFactory);
    final result = await merger.merge(store: store, saveDir: saveDir);
    _phaseTick(WhosCrawlPhase.build);
    if (_cancelled) return _finishCancelled();
    final report = _foldFinal(result);
    if (result.ok && _failedTasks > 0) {
      _log('落库完成：${report.summaryZh}');
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          mergeResult: report,
          error:
              '有 $_failedTasks 页没取到（已保留断点、没取到的下次自动重取）；'
              '已取到的部分已并进库：${report.summaryZh}。',
        ),
      );
      _log('本轮收工：$_failedTasks 页未取到，下轮重取。');
    } else if (result.ok) {
      _log('落库完成：${report.summaryZh}');
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.completed,
          mergeResult: report,
          message:
              '爬取完成（$engineLabel），库已更新：${report.summaryZh}。'
              '文件在 ${report.dbPath}',
        ),
      );
      _log('全部完成。库文件：${report.dbPath}');
    } else {
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          error: result.error ?? '落库失败',
          mergeResult: result,
        ),
      );
      _log('落库失败：${result.error ?? ''}');
    }
  }

  /// 阶段提前收工的统一出口：先把已暂存的事实收尾并入
  /// （带 .sql 重导）再分清取消/网络中断/普通失败留续——
  /// 实时写入令下，早停也不许把这轮爬到的只留在暂存里。
  /// 收尾并入不吃取消旗：用户取消的是爬取，保存要写完。
  Future<bool> _stopEarly(
    WhosCrawlStore store,
    String saveDir,
    WhosCrawlSettings settings,
  ) async {
    final merger = WhosLibraryMerger(
      executorFactory: _executorFactory,
      exportStoreFactory: _exportStoreFactory,
    );
    final result = await merger.merge(
      store: store,
      saveDir: saveDir,
      scopeLabel: _scopeLabel(settings),
      isCancelled: () => false,
    );
    if (result.ok) {
      _liveTotal = _foldFinal(result);
      _log('收尾写入完成：${_liveTotal!.summaryZh}');
      if (result.error != null) _log(result.error!);
    } else {
      _log('收尾写入没成：${result.error ?? ''}（暂存还在，下轮会补）');
    }
    if (_cancelled) {
      _finishCancelled();
    } else if (_abortedByNetwork()) {
      _finishNetworkAbort();
    } else {
      // 阶段内有失败页（没到网络中断阈值）：本轮先收，失败页
      // 没落标记，下轮自动重取——按「可继续」收尾而非报错。
      _setState(
        state.value.copyWith(
          runState: WhosCrawlRunState.failed,
          mergeResult: _liveTotal,
          error: '有些页没取到（已保留断点，没取到的页下次自动重取）。网络恢复后点继续爬取。',
        ),
      );
      _log('本轮收工：有失败页未落标记，下轮重取。');
    }
    return false;
  }

  // ---------------------------------------------------------------------
  // 各阶段
  // ---------------------------------------------------------------------

  Future<bool> _phaseVideos(
    WhosCrawlSettings settings,
    WhosCrawlStore store,
  ) async {
    final pages = [
      for (var p = settings.videoStartPage; p <= settings.videoEndPage; p++)
        if (!store.videoPagesDone.contains(p)) p,
    ];
    final totalInRange = settings.videoEndPage - settings.videoStartPage + 1;
    _phaseBegin(WhosCrawlPhase.videos, totalInRange);
    // 范围内已完成的先计进进度（断点复用）。
    final alreadyDone = totalInRange - pages.length;
    if (alreadyDone > 0) _phaseTick(WhosCrawlPhase.videos, alreadyDone);
    return _runPool(WhosCrawlPhase.videos, pages, (page) async {
      final source = await _fetcher.fetch(_videosUrl(page), minLength: 10000);
      if (source == null) {
        _log('视频列表第 $page 页取页失败（${_failureText()}），不落标记，下轮重取');
        return false;
      }
      final records = parseVideoListPage(source, page: page);
      await store.appendVideoPage(page, records);
      _log('视频列表第 $page 页完成：${records.length} 条');
      return true;
    });
  }

  Future<bool> _phaseDetails(WhosCrawlStore store) async {
    final codes = <String>{};
    await for (final record in store.streamVideos()) {
      if (!store.detailCodesDone.contains(record.code)) {
        codes.add(record.code);
      }
    }
    final total = codes.length + store.detailCodesDone.length;
    _phaseBegin(WhosCrawlPhase.detail, total);
    if (store.detailCodesDone.isNotEmpty) {
      _phaseTick(WhosCrawlPhase.detail, store.detailCodesDone.length);
    }
    final tasks = codes.toList()..sort();
    return _runPool(WhosCrawlPhase.detail, tasks, (code) async {
      final source = await _fetcher.fetch(_u('/videos/$code'), minLength: 5000);
      if (source == null) {
        _log('详情 $code 取页失败（${_failureText()}），不落标记');
        return false;
      }
      final detail = parseDetailPage(source, code: code);
      await store.appendDetail(detail);
      _log(
        '详情 $code 完成（日期 ${detail.pubdate.isEmpty ? '无' : detail.pubdate}，标签 ${detail.tags.length} 个）',
      );
      return true;
    });
  }

  Future<bool> _phaseActressIndex(WhosCrawlStore store) async {
    // 总页数未知时先取第一页探明（第一页本身也是一项任务）。
    if (store.actressIndexTotalPages == null) {
      _phaseBegin(WhosCrawlPhase.actressIndex, 1);
      final source = await _fetcher.fetch(_u('/actresses'), minLength: 5000);
      if (source == null) {
        _log('演员索引第 1 页取页失败（${_failureText()}），整阶段放弃本轮');
        return false;
      }
      store.actressIndexTotalPages = actressIndexTotalPages(source);
      await store.saveMeta();
      final entries = parseActressIndexPage(source, page: 1);
      await store.appendActressIndexPage(1, entries);
      _phaseGrowTotal(
        WhosCrawlPhase.actressIndex,
        store.actressIndexTotalPages! - 1,
      );
      _phaseTick(WhosCrawlPhase.actressIndex);
      _log(
        '演员索引共 ${store.actressIndexTotalPages} 页，第 1 页完成：${entries.length} 人',
      );
    } else {
      _phaseBegin(WhosCrawlPhase.actressIndex, store.actressIndexTotalPages!);
      final doneCount = store.actressIndexPagesDone.length;
      if (doneCount > 0) _phaseTick(WhosCrawlPhase.actressIndex, doneCount);
    }
    final total = store.actressIndexTotalPages!;
    final pages = [
      for (var p = 1; p <= total; p++)
        if (!store.actressIndexPagesDone.contains(p)) p,
    ];
    return _runPool(WhosCrawlPhase.actressIndex, pages, (page) async {
      final source = await _fetcher.fetch(
        page <= 1 ? _u('/actresses') : _u('/actresses/page-$page'),
        minLength: 5000,
      );
      if (source == null) {
        _log('演员索引第 $page 页取页失败（${_failureText()}），不落标记');
        return false;
      }
      final entries = parseActressIndexPage(source, page: page);
      await store.appendActressIndexPage(page, entries);
      _log('演员索引第 $page 页完成：${entries.length} 人');
      return true;
    });
  }

  /// 演员页阶段。[onlyActress] = 按女优模式：只爬设置里那一位
  /// （页数从名册查，名册没有就取她的第一页探分页）。
  Future<bool> _phaseActressPages(
    WhosCrawlSettings settings,
    WhosCrawlStore store, {
    bool onlyActress = false,
  }) async {
    final roster = await store.loadActressRoster();
    final byName = {for (final e in roster) e.name: e};
    final tasks = <({String name, int page, int pages})>[];
    if (onlyActress) {
      final name = settings.actressName.trim();
      final entry = byName[name];
      var pages = entry == null
          ? 1
          : (entry.count / 12).ceil().clamp(1, 1 << 30);
      if (settings.actressPageLimit != null &&
          settings.actressPageLimit! < pages) {
        pages = settings.actressPageLimit!;
      }
      for (var p = 1; p <= pages; p++) {
        if (!store.actressPagesDone.contains(
          WhosCrawlStore.actressPageKey(name, p),
        )) {
          tasks.add((name: name, page: p, pages: pages));
        }
      }
      _phaseBegin(WhosCrawlPhase.actressPages, pages);
      final doneCount = pages - tasks.length;
      if (doneCount > 0) _phaseTick(WhosCrawlPhase.actressPages, doneCount);
      if (entry == null && tasks.isNotEmpty) {
        _log('女优「$name」不在已爬索引里，先取她的第 1 页探总页数');
      }
    } else {
      // 全量：非素人在前、素人排队尾（脚本口径）。
      final ordered = [
        for (final e in roster)
          if (e.name != whosAmateurName) e,
        for (final e in roster)
          if (e.name == whosAmateurName) e,
      ];
      var total = 0;
      for (final entry in ordered) {
        var pages = (entry.count / 12).ceil().clamp(1, 1 << 30);
        if (settings.fullActressPageLimit != null &&
            settings.fullActressPageLimit! < pages) {
          pages = settings.fullActressPageLimit!;
        }
        total += pages;
        for (var p = 1; p <= pages; p++) {
          if (!store.actressPagesDone.contains(
            WhosCrawlStore.actressPageKey(entry.name, p),
          )) {
            tasks.add((name: entry.name, page: p, pages: pages));
          }
        }
      }
      _phaseBegin(WhosCrawlPhase.actressPages, total);
      final doneCount = total - tasks.length;
      if (doneCount > 0) _phaseTick(WhosCrawlPhase.actressPages, doneCount);
    }
    return _runPool(WhosCrawlPhase.actressPages, tasks, (task) async {
      final encoded = Uri.encodeComponent(task.name);
      final url = task.page <= 1
          ? _u('/actresses/$encoded')
          : _u('/actresses/$encoded/page-${task.page}');
      final source = await _fetcher.fetch(url, minLength: 5000);
      if (source == null) {
        _log(
          '演员页 ${task.name} 第 ${task.page}/${task.pages} 页取页失败（${_failureText()}），不落标记',
        );
        return false;
      }
      final codes = parseActressPageCodes(source);
      await store.appendActressPage(task.name, task.page, codes);
      _log(
        '演员页 ${task.name} 第 ${task.page}/${task.pages} 页完成：${codes.length} 个番号',
      );
      return true;
    });
  }

  Future<bool> _phaseRanking(
    WhosCrawlSettings settings,
    WhosCrawlStore store,
  ) async {
    final subs = settings.mode == WhosCrawlMode.full
        ? [for (final s in whosRankingSubs) s.slug]
        : settings.catRankingSubs.toList();
    final tasks = <({String sub, String period})>[
      for (final sub in subs)
        for (final period in whosRankingPeriods)
          if (!store.rankingDone.contains(
            WhosCrawlStore.rankingKey(sub, period.slug),
          ))
            (sub: sub, period: period.slug),
    ];
    final total = subs.length * whosRankingPeriods.length;
    _phaseBegin(WhosCrawlPhase.ranking, total);
    final doneCount = total - tasks.length;
    if (doneCount > 0) _phaseTick(WhosCrawlPhase.ranking, doneCount);
    return _runPool(WhosCrawlPhase.ranking, tasks, (task) async {
      final source = await _fetcher.fetch(
        _u('/ranking/${task.sub}?period=${task.period}'),
        minLength: 5000,
      );
      if (source == null) {
        _log('排行榜 ${task.sub}/${task.period} 取页失败（${_failureText()}），不落标记');
        return false;
      }
      final records = _parseRankingPage(task.sub, task.period, source);
      await store.appendRanking(task.sub, task.period, records);
      _log('排行榜 ${task.sub}/${task.period} 完成：${records.length} 条');
      return true;
    });
  }

  List<WhosRankingRecord> _parseRankingPage(
    String sub,
    String period,
    String source,
  ) {
    final records = <WhosRankingRecord>[];
    var rank = 0;
    if (sub == 'frame') {
      for (final frame in parseFramesPage(source, dimSlug: '', page: 0)) {
        records.add(
          WhosRankingRecord(
            sub: sub,
            period: period,
            rankNo: ++rank,
            kind: 'frame',
            code: frame.code,
            frameId: frame.frameId,
            img: frame.img,
            name: '',
            pic: '',
            title: frame.cap,
          ),
        );
      }
    } else if (sub == 'actress') {
      for (final card in parseActressCards(source)) {
        records.add(
          WhosRankingRecord(
            sub: sub,
            period: period,
            rankNo: ++rank,
            kind: 'actress',
            code: '',
            frameId: '',
            img: '',
            name: card.name,
            pic: card.pic,
            title: '',
          ),
        );
      }
    } else {
      for (final card in parseVideoCardsWindow(source)) {
        records.add(
          WhosRankingRecord(
            sub: sub,
            period: period,
            rankNo: ++rank,
            kind: 'video',
            code: card.code,
            frameId: '',
            img: '',
            name: '',
            pic: card.pic,
            title: card.title,
          ),
        );
      }
    }
    return records;
  }

  Future<bool> _phaseFrames(
    WhosCrawlSettings settings,
    WhosCrawlStore store,
  ) async {
    final dims = settings.mode == WhosCrawlMode.full
        ? whosFrameDims
        : [
            for (final d in whosFrameDims)
              if (settings.catFrameDims.contains(d.slug)) d,
          ];
    _phaseBegin(WhosCrawlPhase.frames, 0);
    for (final dim in dims) {
      if (_cancelled || _abortedByNetwork()) return false;
      // 先探第一页拿总页数＋标签清单（第一页本身计一项）。
      var maxPage = store.framesMaxPages[dim.slug];
      if (maxPage == null) {
        final first = await _fetcher.fetch(_framesUrl(dim, 1), minLength: 5000);
        if (first == null) {
          _consecutiveFailures++;
          _log('帧探索「${dim.label}」第 1 页取页失败（${_failureText()}），本维度本轮跳过');
          continue;
        }
        _consecutiveFailures = 0;
        maxPage = framesMaxPage(first);
        store.framesMaxPages[dim.slug] = maxPage;
        await store.saveMeta();
        final records = parseFramesPage(first, dimSlug: dim.slug, page: 1);
        final tags = parseFrameTags(first);
        await store.appendFramesPage(dim.slug, 1, records, tags);
        _phaseGrowTotal(WhosCrawlPhase.frames, maxPage);
        _phaseTick(WhosCrawlPhase.frames);
        _log(
          '帧探索「${dim.label}」共 $maxPage 页，第 1 页完成：${records.length} 帧，标签 ${tags.length} 个',
        );
      } else {
        _phaseGrowTotal(WhosCrawlPhase.frames, maxPage);
        final doneInDim = store.framesDone
            .where((k) => k.startsWith('${dim.slug}|'))
            .length;
        if (doneInDim > 0) _phaseTick(WhosCrawlPhase.frames, doneInDim);
      }
      final start = settings.framesStartPage;
      var end = maxPage;
      if (settings.framesPageLimit != null) {
        final limited = start + settings.framesPageLimit! - 1;
        if (limited < end) end = limited;
      }
      final pages = [
        for (var p = start; p <= end; p++)
          if (!store.framesDone.contains(WhosCrawlStore.frameKey(dim.slug, p)))
            p,
      ];
      final ok = await _runPool(WhosCrawlPhase.frames, pages, (page) async {
        final source = await _fetcher.fetch(
          _framesUrl(dim, page),
          minLength: 5000,
        );
        if (source == null) {
          _log('帧探索「${dim.label}」第 $page 页取页失败（${_failureText()}），不落标记');
          return false;
        }
        final records = parseFramesPage(source, dimSlug: dim.slug, page: page);
        await store.appendFramesPage(dim.slug, page, records, const []);
        _log('帧探索「${dim.label}」第 $page 页完成：${records.length} 帧');
        return true;
      });
      if (!ok) return false;
    }
    return !_cancelled && !_abortedByNetwork();
  }

  Future<bool> _phaseTopics(
    WhosCrawlSettings settings,
    WhosCrawlStore store,
  ) async {
    final cats = settings.mode == WhosCrawlMode.full
        ? whosTopicCats
        : [
            for (final c in whosTopicCats)
              if (settings.catTopicCats.contains(c.slug)) c,
          ];
    _phaseBegin(WhosCrawlPhase.topics, 0);
    for (final cat in cats) {
      if (_cancelled || _abortedByNetwork()) return false;
      var maxPage = store.topicsMaxPages[cat.slug];
      if (maxPage == null) {
        final first = await _fetcher.fetch(
          _topicsUrl(cat.slug, 1),
          minLength: 5000,
        );
        if (first == null) {
          _consecutiveFailures++;
          _log('专题「${cat.label}」第 1 页取页失败（${_failureText()}），本分类本轮跳过');
          continue;
        }
        _consecutiveFailures = 0;
        maxPage = topicsMaxPage(first);
        store.topicsMaxPages[cat.slug] = maxPage;
        await store.saveMeta();
        final okFirst = await _crawlTopicsPage(store, cat.slug, 1, first);
        _phaseGrowTotal(WhosCrawlPhase.topics, maxPage);
        if (okFirst) _phaseTick(WhosCrawlPhase.topics);
      } else {
        _phaseGrowTotal(WhosCrawlPhase.topics, maxPage);
        final doneInCat = store.topicsDone
            .where((k) => k.startsWith('${cat.slug}|'))
            .length;
        if (doneInCat > 0) _phaseTick(WhosCrawlPhase.topics, doneInCat);
      }
      final start = settings.topicsStartPage;
      var end = maxPage;
      if (settings.topicsPageLimit != null) {
        final limited = start + settings.topicsPageLimit! - 1;
        if (limited < end) end = limited;
      }
      final pages = [
        for (var p = start; p <= end; p++)
          if (!store.topicsDone.contains(WhosCrawlStore.topicKey(cat.slug, p)))
            p,
      ];
      final ok = await _runPool(WhosCrawlPhase.topics, pages, (page) async {
        final source = await _fetcher.fetch(
          _topicsUrl(cat.slug, page),
          minLength: 5000,
        );
        if (source == null) {
          _log('专题「${cat.label}」第 $page 页取页失败（${_failureText()}），不落标记');
          return false;
        }
        return _crawlTopicsPage(store, cat.slug, page, source);
      });
      if (!ok) return false;
    }
    return !_cancelled && !_abortedByNetwork();
  }

  /// 一个专题列表页：解析专题卡＋逐个专题详情页取番号。任一
  /// 专题详情取页失败 → 整页不落标记（下轮重取），不许把缺
  /// 番号的半页当完成（铁律）。
  Future<bool> _crawlTopicsPage(
    WhosCrawlStore store,
    String cat,
    int page,
    String source,
  ) async {
    final topics = parseTopicsPage(source, cat: cat, page: page);
    final topicVideos = <({String topicId, String code})>[];
    for (final topic in topics) {
      if (_cancelled) return false;
      final detail = await _fetcher.fetch(
        _u('/topics/details/${topic.topicId}'),
        minLength: 5000,
      );
      if (detail == null) {
        _log('专题详情 ${topic.topicId} 取页失败（${_failureText()}），整页不落标记');
        return false;
      }
      for (final code in parseTopicDetailCodes(detail)) {
        topicVideos.add((topicId: topic.topicId, code: code));
      }
    }
    await store.appendTopicsPage(cat, page, topics, topicVideos);
    _log('专题第 $page 页完成：${topics.length} 个专题，${topicVideos.length} 个番号');
    return true;
  }

  String _failureText() {
    final f = _fetcher;
    final failure = f is MultiChannelWhosFetcher ? f.lastFailure : null;
    if (failure == null) return '取页失败';
    // 日志里只许中文短句：不带服务名、不带英文原文。
    return switch (failure.kind) {
      WhosFetchFailureKind.badStatus => '取页通道暂时不可用',
      WhosFetchFailureKind.network => '网络不通',
      WhosFetchFailureKind.shielded => '页面被拦截或内容为空',
    };
  }

  String _videosUrl(int page) =>
      page <= 1 ? _u('/videos') : _u('/videos/page-$page');

  String _framesUrl(({String id, String slug, String label}) dim, int page) {
    var url = dim.slug.isEmpty ? _u('/frames') : _u('/frames/type-${dim.slug}');
    if (page > 1) url += '/page-$page';
    if (dim.id.isNotEmpty) url += '?dim=${dim.id}';
    return url;
  }

  String _topicsUrl(String cat, int page) {
    var url = _u('/topics');
    if (cat.isNotEmpty) url += '/category/$cat';
    if (page > 1) url += '/page-$page';
    return url;
  }
}

/// 测试/桌面用的无前台服务桥（缺省真实现走 MethodChannel，
/// fail-soft 不挡爬取）。
WhosCrawlService whosCrawlServiceForTest({
  required WhosSourceFetcher fetcher,
  required WhosDbExecutorFactory executorFactory,
  required WhosExportStoreFactory exportStoreFactory,
  required Future<Directory> Function() supportDirProvider,
  WhosSpiderClientResolver? spiderClientResolver,
  ImportForegroundBridge? foreground,
}) {
  return WhosCrawlService(
    fetcher: fetcher,
    executorFactory: executorFactory,
    exportStoreFactory: exportStoreFactory,
    supportDirProvider: supportDirProvider,
    foreground: foreground ?? NoopImportForegroundBridge(),
    spiderClientResolver: spiderClientResolver,
  );
}
