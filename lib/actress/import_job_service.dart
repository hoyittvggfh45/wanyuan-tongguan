import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../services/app_log.dart';
import '../services/db_write_gate.dart';
import '../services/import_debug_log.dart';
import '../services/import_failure_record.dart';
import '../services/import_memory_pragmas.dart';
import '../services/sql_text_stream.dart';
import '../services/site_library.dart';
import '../services/source_registry.dart';
import '../services/unified_import.dart';
import 'actress_database.dart';
import 'actress_db_import.dart';
import 'actress_db_source.dart';
import 'actress_magnet_library.dart';

/// 导入任务状态机（2026-11-28 后台导入批）：导入不再绑在管理
/// 页的 State 上——页面只是发起者与订阅者，任务本体由本服务
/// （进程级单例）持有：页面 dispose、切后台、锁屏都不取消任
/// 务；进度经 [ImportJobService.state] 暴露，回到页面即可看到
/// 实时进度与最终结果。
enum ImportJobPhase { idle, running, succeeded, failed, interrupted }

/// 统一进度（口径与原管理页进度文案一致）：阶段名 + 已处理
/// 条数 + 0..1 分数。[kind] 区分三路尾段（actress/site/
/// magnet/sniff），页面据此沿用原有进度条与取消钮的 key。
class ImportJobProgress {
  const ImportJobProgress({
    required this.kind,
    required this.phaseLabel,
    required this.statements,
    required this.fraction,
  });

  final String kind;
  final String phaseLabel;
  final int statements;
  final double fraction;
}

class ImportJobState {
  const ImportJobState({
    this.phase = ImportJobPhase.idle,
    this.progress,
    this.message,
    this.error,
    this.detailMessage,
    this.detailError,
    this.sourceName,
    this.kindLabel,
  });

  final ImportJobPhase phase;
  final ImportJobProgress? progress;

  /// 统一口汇总行（带库名，页面 unified-import-result/error）。
  final String? message;
  final String? error;

  /// 各库尾段自己的结果行（页面 dual-message/dual-error）。
  final String? detailMessage;
  final String? detailError;
  final String? sourceName;
  final String? kindLabel;

  bool get running => phase == ImportJobPhase.running;
}

/// 一次导入任务的结果（runner 产出，服务据此落状态）。
class ImportJobOutcome {
  const ImportJobOutcome({
    required this.ok,
    this.message,
    this.error,
    this.detailMessage,
    this.detailError,
    this.needsRefresh = false,
  });

  final bool ok;

  /// 统一口汇总行。
  final String? message;
  final String? error;

  /// 尾段自己的结果行。
  final String? detailMessage;
  final String? detailError;

  /// 成功且库已换动：页面收到后应刷新状态并通知读库层重读。
  final bool needsRefresh;
}

/// 任务执行体：进度回调与取消口径（服务持有取消标志，页面
/// 销毁不影响；只有用户在页面上点「取消」才置真）。
typedef ImportJobRunner =
    Future<ImportJobOutcome> Function(
      void Function(ImportJobProgress) onProgress,
      bool Function() isCancelled,
    );

/// 前台服务桥（安卓侧 ImportForegroundService）：全部调用
/// fail-soft——通道缺失/抛错只吞掉，绝不影响导入本身。
abstract class ImportForegroundBridge {
  /// [title] 是通知标题：缺省走原生侧的导入文案，爬取等其它
  /// 承载方传自己的标题，别让用户看着「正在导入数据库」猜。
  Future<void> start(String text, {String? title});
  Future<void> update(String text, double fraction);

  /// [resultOk]/[resultFail] 是结束通知的标题，缺省同上。
  Future<void> stop({
    required bool success,
    required String text,
    String? resultOk,
    String? resultFail,
  });

  /// 确认原生前台服务确实在跑（2026-11-29 后台导入修复批）：
  /// 缺省实现给没有原生承载的平台/假件用——无从确认、也无
  /// 需确认，回 true。MethodChannel 实现查原生侧服务自报的
  /// 在跑标记：start 调用「没抛错」只证明命令投递出去了，
  /// 服务到底起没起来要靠这个回执区分，否则容器把启动拒了
  /// 也无人知道、保活只剩名义。
  Future<bool> confirmRunning() async => true;
}

/// MethodChannel 实现＋进度节流：进度通知更新至少间隔 2 秒
/// 或进度推进 ≥5% 才发一次；start/stop 各只发一次（由服务
/// 的调用时机保证）。[invoke] 与 [now] 可注入供测试。
class MethodChannelImportForegroundBridge implements ImportForegroundBridge {
  MethodChannelImportForegroundBridge({
    Future<dynamic> Function(String method, Map<String, dynamic> args)?
    invoke,
    DateTime Function()? now,
  }) : _invoke = invoke ?? _channelInvoke,
       _now = now ?? DateTime.now;

  static const channelName = 'fqapp/import_foreground';
  static const _channel = MethodChannel(channelName);

  static Future<dynamic> _channelInvoke(
    String method,
    Map<String, dynamic> args,
  ) => _channel.invokeMethod<dynamic>(method, args);

  final Future<dynamic> Function(String method, Map<String, dynamic> args)
  _invoke;
  final DateTime Function() _now;

  DateTime? _lastUpdateAt;
  double _lastFraction = -1;
  bool? _lastStartDelivered;

  /// 最近一次 start 的原生投递回执：true＝原生侧确认已投递
  /// 启动命令；false＝投递抛错（多半是被容器拒了）；null＝
  /// 还没 start 过。投递成功不等于服务已起来，最终以
  /// [confirmRunning] 的服务自报为准。
  bool? get lastStartDelivered => _lastStartDelivered;

  @override
  Future<void> start(String text, {String? title}) async {
    _lastUpdateAt = null;
    _lastFraction = -1;
    _lastStartDelivered = null;
    try {
      final result = await _invoke('start', {
        'text': text,
        if (title != null) 'title': title,
      });
      _lastStartDelivered = result == true;
    } catch (_) {
      // fail-soft：通道缺失（桌面/测试/容器不支持）不挡导入。
      _lastStartDelivered = false;
    }
  }

  @override
  Future<bool> confirmRunning() async {
    try {
      final result = await _invoke('status', const {});
      if (result is Map) return result['running'] == true;
      return false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> update(String text, double fraction) async {
    final now = _now();
    final last = _lastUpdateAt;
    final dueByTime =
        last == null || now.difference(last) >= const Duration(seconds: 2);
    final dueByProgress = (fraction - _lastFraction).abs() >= 0.05;
    if (!dueByTime && !dueByProgress) return;
    _lastUpdateAt = now;
    _lastFraction = fraction;
    try {
      await _invoke('update', {'text': text, 'fraction': fraction});
    } catch (_) {}
  }

  @override
  Future<void> stop({
    required bool success,
    required String text,
    String? resultOk,
    String? resultFail,
  }) async {
    try {
      await _invoke('stop', {
        'success': success,
        'text': text,
        if (resultOk != null) 'resultOk': resultOk,
        if (resultFail != null) 'resultFail': resultFail,
      });
    } catch (_) {}
  }
}

/// 无操作桥（测试/桌面缺省注入用）。extends 而非 implements：
/// 继承基类 confirmRunning 的缺省实现（无原生承载＝无需确认）。
class NoopImportForegroundBridge extends ImportForegroundBridge {
  @override
  Future<void> start(String text, {String? title}) async {}
  @override
  Future<void> update(String text, double fraction) async {}
  @override
  Future<void> stop({
    required bool success,
    required String text,
    String? resultOk,
    String? resultFail,
  }) async {}
}

/// 前台保活引用计数（2026-12-21 用户令：数据库导入时后台
/// 切换软件界面到其他界面导入会失败）。
///
/// 定根：原生前台服务只有一个、通知也只有一条，此前各承载
/// 方（统一导入、爬取）各自 start/stop——谁先收尾谁把服务
/// 停掉，另一件还在跑的任务瞬间失去保活；更糟的是「拷贝
/// 收件文件→认库→导入」这种分段流程，段与段之间若停一次
/// 服务，用户这时已切到后台，安卓 12+ 不许从后台再启动前
/// 台服务，下一段就裸奔、被容器暂停/杀掉，导入失败。
///
/// 本类把 start/stop 收成引用计数：第一个持有者才真正
/// start，最后一个释放才真正 stop（并换结果通知）。分段
/// 流程每段各 acquire/release 一次，段间计数不归零、服务
/// 不停，切后台/切界面全程有原生承载＋唤醒锁。
class ImportKeepAlive {
  ImportKeepAlive(this._bridge);

  /// 生产共用实例：统一导入、任务控制器（.sql/直导/磁力/
  /// 表格/导出/认库）、爬取、页面拷贝段全走这一个计数。
  static final ImportKeepAlive shared = ImportKeepAlive(
    MethodChannelImportForegroundBridge(),
  );

  final ImportForegroundBridge _bridge;
  var _holders = 0;

  /// 当前持有者数（测试与定性日志用）。
  int get holders => _holders;
  bool get held => _holders > 0;

  /// 持有保活：首个持有者真正启动前台服务；后续持有者只
  /// 刷新通知文本（服务已在跑，不重复 start）。
  Future<void> acquire(String text, {String? title}) async {
    _holders++;
    if (_holders == 1) {
      await _bridge.start(text, title: title);
    } else {
      await _bridge.update(text, -1);
    }
  }

  /// 进度刷新（桥内自带节流）。
  Future<void> update(String text, double fraction) =>
      _bridge.update(text, fraction);

  /// 释放保活：最后一个持有者释放时才停服务并换结果通知；
  /// 还有别人在跑时只减计数，绝不停服务。
  Future<void> release({
    required bool success,
    required String text,
    String? resultOk,
    String? resultFail,
  }) async {
    if (_holders > 0) _holders--;
    if (_holders == 0) {
      await _bridge.stop(
        success: success,
        text: text,
        resultOk: resultOk,
        resultFail: resultFail,
      );
    }
  }

  Future<bool> confirmRunning() => _bridge.confirmRunning();

  bool? get lastStartDelivered {
    final bridge = _bridge;
    if (bridge is MethodChannelImportForegroundBridge) {
      return bridge.lastStartDelivered;
    }
    return null;
  }
}

/// 导入服务：进程级单例，持有任务状态机、取消标志、未完成
/// 标记与前台服务桥。页面只订阅 [state] 与发起任务。
class ImportJobService {
  ImportJobService({
    Future<Directory> Function()? supportDirectoryProvider,
    ImportForegroundBridge? foreground,
    // ignore: prefer_initializing_formals
    Future<List<String>> Function()? stagingPathsProvider,
  }) : _supportDirectoryProvider =
           supportDirectoryProvider ?? getApplicationSupportDirectory,
       _keepAlive = foreground == null
           ? ImportKeepAlive.shared
           : ImportKeepAlive(foreground),
       // ignore: prefer_initializing_formals
       _stagingPathsProvider = stagingPathsProvider;

  static final ImportJobService instance = ImportJobService();

  final Future<Directory> Function() _supportDirectoryProvider;
  final ImportKeepAlive _keepAlive;

  /// 中断时要清的 staging 路径提供者（生产由分发器依赖算出；
  /// 测试可注入）。缺省按已知口径扫支持目录与导入库同目录。
  final Future<List<String>> Function()? _stagingPathsProvider;

  final ValueNotifier<ImportJobState> state = ValueNotifier(
    const ImportJobState(),
  );

  var _cancelled = false;

  /// 批量任务（一键导入多份文件）里用户按过取消：粘性标志。
  /// 单份取消只是把当前这份停掉，紧接着下一份 start() 又会把
  /// 标志清成 false 接着跑——用户看到的就是「取消没反应」。
  /// 粘性标志不随 start() 重置，页面循环靠它整批收手。
  var _cancelSticky = false;

  var _startupChecked = false;

  bool get isRunning => state.value.running;

  /// 「导入进行中」标记文件名（应用支持目录）。
  static const markerFileName = 'import_in_progress.json';

  /// 「最近一次导入终局」落盘文件名（应用支持目录）：终局
  /// 状态此前只在内存——进程被杀/被容器回收后重启，导成功
  /// 过没有、失败原因是什么全丢。本文件在任务落终局时写、
  /// 启动识别时读回，管理页进页即见上次结果（跨进程接续）。
  static const lastResultFileName = 'import_job_last_result.json';

  /// 最近一次任务的前台服务确认结果：true＝原生自报在跑；
  /// false＝轮询确认不到（容器多半没让服务起来，切后台时导
  /// 入可能被系统暂停）；null＝尚未确认过。确认细节同步写
  /// AppLog（tag import_job），真机出问题时能定性、不靠猜。
  bool? foregroundConfirmed;

  Future<void>? _foregroundConfirming;

  /// 前台服务确认的进行中句柄（测试等待用；生产只管发起）。
  Future<void>? get foregroundConfirmation => _foregroundConfirming;

  // 进度检查点节流（写进进行中标记，供中断恢复报百分比）。
  DateTime? _lastCheckpointAt;
  double _lastCheckpointFraction = -1;
  String? _markerStartedAtIso;

  /// 未完成提示文案（中断识别后管理页显示）。
  static const interruptedHintZh =
      '上次导入没完成（可能被系统中断），现有数据库没变，可以重新导入';

  Future<File> _markerFile() async {
    final dir = await _supportDirectoryProvider();
    return File('${dir.path}/$markerFileName');
  }

  /// 发起一次任务。已在跑时直接拒绝（返回 false），状态机
  /// 不动——防重复导入口径。
  Future<bool> start({
    required String sourceName,
    required ImportJobRunner runner,
  }) async {
    if (isRunning) return false;
    // 批量导入里按过取消：后续文件不再起跑（isCancelled 一开始
    // 就是 true，各导入器第一次检查即收尾）。单份导入前页面会
    // 调 clearCancel() 清掉，不会误伤。
    _cancelled = _cancelSticky;
    _lastCheckpointAt = null;
    _lastCheckpointFraction = -1;
    _markerStartedAtIso = DateTime.now().toIso8601String();
    foregroundConfirmed = null;
    // 新任务 supersede 旧终局记录：先清掉，免得本任务中途
    // 进程被杀后重启把上次结果误当这次的。
    unawaited(_clearLastResult());
    state.value = ImportJobState(
      phase: ImportJobPhase.running,
      sourceName: sourceName,
    );
    // 刮削侧批量写让路（12.90）：导入期间 strm 同步排队，
    // 不与导入/读库抢 sqflite 通道。
    DbWriteGate.importRunning = true;
    await _writeMarker(sourceName);
    // 前台服务必须在任务开跑前确认投递（2027-01-02 切后台
    // 中断修复）：原 unawaited 发起，用户立刻切后台时启动
    // 命令可能赶在进程被暂停后才投递、被安卓后台启动限制
    // 拒掉，导入裸奔被杀。await 到投递回执再开跑。
    await _keepAlive.acquire('正在导入数据库：$sourceName');
    // 前台服务起没起来异步确认（回执＋轮询服务自报）：结果
    // 存 foregroundConfirmed 并写 AppLog，全程 fail-soft、
    // 不挡导入（见 _confirmForeground）。
    final confirming = _confirmForeground();
    _foregroundConfirming = confirming;
    unawaited(confirming);
    // 进度节流（2026-12-03 卡顿修复）：回放 SQL 时进度回调可能一秒
    // 上千次，每次都整页重建＋过一次原生通道，列表就卡。这里按
    // 「≥120ms 或进度跨过一个百分点」才发一次，观感不变、开销砍掉
    // 一个数量级。检查点仍逐次判（它自己有阈值）。
    var lastEmitAt = DateTime.fromMillisecondsSinceEpoch(0);
    var lastFraction = -1.0;
    try {
      final outcome = await runner(
        (progress) {
          if (!isRunning) return;
          _maybeCheckpoint(progress, sourceName);
          final now = DateTime.now();
          final due =
              now.difference(lastEmitAt).inMilliseconds >= 120 ||
              (progress.fraction - lastFraction).abs() >= 0.01;
          if (!due) return;
          lastEmitAt = now;
          lastFraction = progress.fraction;
          state.value = ImportJobState(
            phase: ImportJobPhase.running,
            progress: progress,
            sourceName: sourceName,
          );
          unawaited(
            _keepAlive.update(
              '${progress.phaseLabel}…已处理 ${progress.statements} 条',
              progress.fraction,
            ),
          );
        },
        () => _cancelled,
      );
      await _clearMarker();
      final terminal = ImportJobState(
        phase: outcome.ok
            ? ImportJobPhase.succeeded
            : ImportJobPhase.failed,
        message: outcome.message,
        error: outcome.error,
        detailMessage: outcome.detailMessage,
        detailError: outcome.detailError,
        sourceName: sourceName,
      );
      state.value = terminal;
      await _persistLastResult(terminal);
      unawaited(
        _keepAlive.release(
          success: outcome.ok,
          text: outcome.ok ? '数据库导入完成' : '数据库导入失败',
        ),
      );
    } catch (e, stack) {
      await ImportDebugLog.record(
        stage: '导入服务任务执行',
        error: e,
        stack: stack,
      );
      await _clearMarker();
      final terminal = ImportJobState(
        phase: ImportJobPhase.failed,
        error: '导入失败：${importFailureZh(e)}',
        sourceName: sourceName,
      );
      state.value = terminal;
      await _persistLastResult(terminal);
      unawaited(_keepAlive.release(success: false, text: '数据库导入失败'));
    } finally {
      DbWriteGate.importRunning = false;
    }
    return true;
  }

  /// 确认原生前台服务真的在跑：start 投递后轮询服务自报
  /// （最多 6 次、每次间隔 250ms，服务冷启动留出时间）。
  /// 确认到记 AppLog.i；确认不到记 AppLog.w——这条警告是真
  /// 机定性的关键痕迹：它出现就说明保活没生效、切后台导入
  /// 会被系统暂停，与导入逻辑本身无关。全程吞错不抛。
  Future<void> _confirmForeground() async {
    try {
      for (var attempt = 0; attempt < 6; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        if (await _keepAlive.confirmRunning()) {
          foregroundConfirmed = true;
          AppLog.i('import_job', '前台服务已确认在跑（第 ${attempt + 1} 次轮询）');
          return;
        }
      }
      foregroundConfirmed = false;
      AppLog.w(
        'import_job',
        '前台服务未确认启动：导入切到后台时可能被系统暂停'
        '（投递回执=${_deliveredText()}）',
      );
    } catch (_) {
      // 确认失败不反噬导入：最坏情况是少一条定性痕迹。
    }
  }

  String _deliveredText() => '${_keepAlive.lastStartDelivered ?? 'n/a'}';

  /// 用户取消：只置服务持有的取消标志，各导入器在执行间隙
  /// 检查后自行收尾（半成品不生效的先验后换口径不变）。
  ///
  /// 同时置粘性标志：批量导入（一键导入多份）里下一次 start()
  /// 不会把取消抹掉，页面循环查 [cancelRequested] 后整批停。
  void cancel() {
    _cancelSticky = true;
    if (isRunning) _cancelled = true;
  }

  /// 用户是否按过取消（含批量的粘性状态）：一键导入的循环每
  /// 跑完一份就查一次，为真立刻收手，不再起下一份。
  bool get cancelRequested => _cancelled || _cancelSticky;

  /// 开新一轮导入之前清掉取消痕迹（单份导入、一键导入整批开头
  /// 各调一次）。不清的话上一轮按过的取消会误伤这一次。
  void clearCancel() {
    _cancelled = false;
    _cancelSticky = false;
  }

  /// 关掉结果提示（成功/失败/中断提示保留到下一次发起或
  /// 用户关掉为止）。落盘的终局记录一并清掉，免得下次启动
  /// 又把用户已关掉的结果恢复出来。
  void dismissResult() {
    final current = state.value;
    if (current.phase == ImportJobPhase.running) return;
    state.value = const ImportJobState();
    unawaited(_clearLastResult());
  }

  /// 启动识别：标记残留且无任务在跑 → 上次导入未完成。清
  /// 残留 staging（只清临时文件口径，正式库一字不动），状态
  /// 置 interrupted（标记里有进度检查点时一并带回，页面能
  /// 报「上次停在约百分之几」）。无标记时改为读终局记录：
  /// 上次导入的成功/失败结果跨进程恢复显示。重复调用只查
  /// 一次。
  Future<void> ensureStartupChecked() async {
    if (_startupChecked) return;
    _startupChecked = true;
    if (isRunning) return;
    try {
      final marker = await _markerFile();
      if (await marker.exists()) {
        final checkpoint = await _readMarkerCheckpoint(marker);
        await _cleanupStaging();
        try {
          await marker.delete();
        } catch (_) {}
        // 中断态优先于任何旧终局记录（那是更早一次的结果）。
        await _clearLastResult();
        state.value = ImportJobState(
          phase: ImportJobPhase.interrupted,
          error: interruptedHintZh,
          progress: checkpoint?.progress,
          sourceName: checkpoint?.sourceName,
        );
        return;
      }
      final restored = await _readLastResult();
      if (restored != null) state.value = restored;
    } catch (_) {
      // 识别失败不挡启动：最坏情况是少一条提示。
    }
  }

  /// 读进行中标记里的进度检查点（字段缺失/文件损坏回 null，
  /// 中断识别本身不依赖它）。
  Future<({ImportJobProgress? progress, String? sourceName})?>
  _readMarkerCheckpoint(File marker) async {
    try {
      final decoded = jsonDecode(await marker.readAsString());
      if (decoded is! Map) return null;
      final sourceName = decoded['sourceName']?.toString();
      final fraction = decoded['fraction'];
      if (fraction is! num) {
        return (progress: null, sourceName: sourceName);
      }
      return (
        progress: ImportJobProgress(
          kind: decoded['kind']?.toString() ?? '',
          phaseLabel: decoded['phaseLabel']?.toString() ?? '正在导入',
          statements: (decoded['statements'] as num?)?.toInt() ?? 0,
          fraction: fraction.toDouble().clamp(0, 1),
        ),
        sourceName: sourceName,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeMarker(
    String sourceName, {
    ImportJobProgress? progress,
  }) async {
    try {
      final marker = await _markerFile();
      await marker.parent.create(recursive: true);
      await marker.writeAsString(
        jsonEncode({
          'sourceName': sourceName,
          'startedAt': _markerStartedAtIso ?? DateTime.now().toIso8601String(),
          if (progress != null) ...{
            'kind': progress.kind,
            'phaseLabel': progress.phaseLabel,
            'statements': progress.statements,
            'fraction': progress.fraction,
            'updatedAt': DateTime.now().toIso8601String(),
          },
        }),
      );
    } catch (_) {}
  }

  /// 进度检查点节流：首报必写，其后进度推进 ≥5% 或间隔
  /// ≥10 秒才写一次——标记文件是小 JSON，写频封顶后对导入
  /// 主循环无感；进程被杀后重启，中断提示能报出停在哪。
  void _maybeCheckpoint(ImportJobProgress progress, String sourceName) {
    final now = DateTime.now();
    final lastAt = _lastCheckpointAt;
    final dueByFraction =
        (progress.fraction - _lastCheckpointFraction).abs() >= 0.05;
    final dueByTime =
        lastAt == null || now.difference(lastAt) >= const Duration(seconds: 10);
    if (!dueByFraction && !dueByTime) return;
    _lastCheckpointAt = now;
    _lastCheckpointFraction = progress.fraction;
    unawaited(_writeMarker(sourceName, progress: progress));
  }

  Future<File> _lastResultFile() async {
    final dir = await _supportDirectoryProvider();
    return File('${dir.path}/$lastResultFileName');
  }

  /// 终局落盘：只落已中文化的结论字段（与 import_failure_
  /// record 同口径——英文异常原文不落本文件，原文在定点日
  /// 志里）。写失败静默吞掉，不反噬导入收尾。
  Future<void> _persistLastResult(ImportJobState terminal) async {
    try {
      final file = await _lastResultFile();
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'phase': terminal.phase.name,
          'message': terminal.message,
          'error': terminal.error == null
              ? null
              : sanitizeImportFailureReason(terminal.error!),
          'detailMessage': terminal.detailMessage,
          'detailError': terminal.detailError == null
              ? null
              : sanitizeImportFailureReason(terminal.detailError!),
          'sourceName': terminal.sourceName,
          'kindLabel': terminal.kindLabel,
          'atMs': DateTime.now().millisecondsSinceEpoch,
        }),
      );
    } catch (_) {}
  }

  /// 读回终局记录：只认 succeeded/failed 两种终局，其余
  /// （文件缺失/损坏/阶段不对）回 null。
  Future<ImportJobState?> _readLastResult() async {
    try {
      final file = await _lastResultFile();
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final phase = switch (decoded['phase']) {
        'succeeded' => ImportJobPhase.succeeded,
        'failed' => ImportJobPhase.failed,
        _ => null,
      };
      if (phase == null) return null;
      String? text(String key) => decoded[key]?.toString();

      return ImportJobState(
        phase: phase,
        message: text('message'),
        error: text('error'),
        detailMessage: text('detailMessage'),
        detailError: text('detailError'),
        sourceName: text('sourceName'),
        kindLabel: text('kindLabel'),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _clearLastResult() async {
    try {
      final file = await _lastResultFile();
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _clearMarker() async {
    try {
      final marker = await _markerFile();
      if (await marker.exists()) await marker.delete();
    } catch (_) {}
  }

  /// 清残留 staging：只删既有临时文件命名口径的残件
  /// （*.importing / *.importing-db / .magnet-staging.db 及
  /// 其 -wal/-journal/.bak 兄弟），正式库文件不在名单里。
  Future<void> _cleanupStaging() async {
    var paths = <String>[];
    final provider = _stagingPathsProvider;
    if (provider != null) {
      try {
        paths = await provider();
      } catch (_) {}
    } else {
      try {
        paths = await _defaultStagingPaths();
      } catch (_) {}
    }
    for (final base in paths) {
      for (final suffix in ['', '-wal', '-journal', '.bak']) {
        try {
          final file = File('$base$suffix');
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  Future<List<String>> _defaultStagingPaths() async {
    final out = <String>[];
    try {
      final importedPath = await ActressDbSource.instance.importedDbPath();
      if (importedPath.isNotEmpty) {
        out.add('$importedPath.importing');
        out.add('$importedPath.importing-db');
        // .db.gz 解压中转残件（导入加固批补）：中断在解压途
        // 中时它留几个 GB 在私有目录，原清理清单漏了它。
        out.add('$importedPath.dbgunzip');
        out.add(magnetStagingPathFor(importedPath));
      }
    } catch (_) {}
    try {
      final dir = await _supportDirectoryProvider();
      out.add('${dir.path}/site_library/site_library.db.importing');
    } catch (_) {}
    return out;
  }
}

/// 统一导入分发（原管理页 _runUnifiedImport 与三路尾段整体
/// 搬入）：认库 → 按 kind 调原尾段。各路导入的落位原子性、
/// 先验后换、分类登记、兜底行为一字不改，只是换驱动者——
/// 进度与取消都走服务给的回调，不引用任何页面 State。
class UnifiedImportDispatch {
  UnifiedImportDispatch({
    required this.source,
    required this.importService,
    required this.siteLibrary,
    this.onLibraryChanged,
  });

  final ActressDbSource source;
  final ActressDbImportService importService;
  final SiteLibraryService siteLibrary;

  /// 库换动后通知读库层重读（缺省关主库连接强制重读）。
  final Future<void> Function()? onLibraryChanged;

  Future<void> _notifyLibraryChanged() async {
    final hook = onLibraryChanged;
    if (hook != null) {
      await hook();
    } else {
      try {
        await SqfliteActressDatabase.instance.reloadIfChanged(force: true);
      } catch (_) {}
    }
    // 最终就绪通知（2026-12-15 立即更新定根）：激活通知在
    // 导入收尾时已发过一轮，但主连接强制重读排在它后面，
    // 页面若赶在重读完成前重查，撞上的仍是已关/旧连接，
    // 首查超时/空态后就再没人叫它刷新（用户小退重进才
    // 好）。重读落定后再 bump 一次 revision，演员库各页
    // 监听到必然按新库重查，加载完立即显示。
    source.notifyChanged();
  }

  /// 认库＋分发，产出统一口汇总结果。
  Future<ImportJobOutcome> run({
    required String path,
    required String sourceName,
    required bool deleteAfter,
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
    String origin = 'import',
  }) async {
    onProgress(
      const ImportJobProgress(
        kind: 'sniff',
        phaseLabel: '正在认这份文件是什么库',
        statements: 0,
        fraction: 0,
      ),
    );
    // 认库逐块查取消（导入加固批）：GB 级文件全程扫时取消
    // 立刻停，不再扫完才假装取消过。收件文件照常删。
    final UnifiedImportKind kind;
    try {
      kind = await UnifiedImportSniffer.sniff(
        path,
        isCancelled: isCancelled,
      );
    } on UnifiedImportSniffCancelled {
      if (deleteAfter) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
      return const ImportJobOutcome(ok: false, error: '导入已取消');
    }
    try {
      switch (kind) {
        case UnifiedImportKind.siteLibrary:
          return const ImportJobOutcome(
            ok: true,
            message: '站点已经内置在软件里，不用单独导入',
          );
        case UnifiedImportKind.bundle:
          final tail = await _runSiteImport(
            File(path),
            onProgress: onProgress,
            isCancelled: isCancelled,
          );
          return ImportJobOutcome(
            ok: tail.ok,
            message: tail.ok
                ? '数据库导入成功，已激活：${tail.text ?? ''}'
                : null,
            error: tail.ok ? null : '数据库没有导入：${tail.text ?? '未知原因'}',
            needsRefresh: tail.ok,
          );
        case UnifiedImportKind.actressDb:
        case UnifiedImportKind.actressSql:
          final tail = await _runActressImport(
            path,
            onProgress: onProgress,
            isCancelled: isCancelled,
            origin: origin,
          );
          return _mirror(kind, tail);
        case UnifiedImportKind.magnetSql:
          final tail = await _runMagnetImport(
            path,
            sourceName: sourceName,
            onProgress: onProgress,
            isCancelled: isCancelled,
          );
          return _mirror(kind, tail);
        case UnifiedImportKind.unknown:
          return const ImportJobOutcome(
            ok: false,
            error:
                '未知文件：这份文件认不出是什么库（不是站点库、女优库、'
                '磁力库，也不是三库合并文件），没有导入。'
                '请确认文件没下错、没下坏。',
          );
      }
    } finally {
      if (deleteAfter) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  ImportJobOutcome _mirror(
    UnifiedImportKind kind,
    ({String? message, String? error, bool needsRefresh}) tail,
  ) {
    return ImportJobOutcome(
      ok: tail.error == null,
      message: tail.message == null
          ? null
          : '${kind.labelZh}：${tail.message}',
      error: tail.error == null ? null : '${kind.labelZh}：${tail.error}',
      detailMessage: tail.message,
      detailError: tail.error,
      needsRefresh: tail.needsRefresh,
    );
  }

  /// 女优库导入尾段（原管理页同名方法）：进度、结果、重读。
  Future<({String? message, String? error, bool needsRefresh})>
  _runActressImport(
    String localPath, {
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
    String origin = 'import',
  }) async {
    try {
      final outcome = await importService.importLocalFile(
        localPath: localPath,
        closeDatabase: () => SqfliteActressDatabase.instance.close(),
        onProgress: (progress) {
          onProgress(
            ImportJobProgress(
              kind: 'actress',
              phaseLabel: progress.phase,
              statements: progress.statements,
              fraction: progress.fraction,
            ),
          );
        },
        isCancelled: isCancelled,
        origin: origin,
      );
      if (outcome.needsReload) await _notifyLibraryChanged();
      if (outcome.ok) {
        return (
          message: outcome.videos > 0
              ? '导入成功，已激活：${outcome.videos} 部作品'
                    '${outcome.warnings.isEmpty ? '' : '\n${outcome.warnings.join('\n')}'}'
              : '导入成功，已激活',
          error: null,
          needsRefresh: true,
        );
      }
      return (
        message: null,
        error: outcome.error ?? '导入失败',
        needsRefresh: false,
      );
    } catch (e, stack) {
      await ImportDebugLog.record(
        stage: '女优库导入尾段（导入服务）',
        error: e,
        stack: stack,
      );
      return (
        message: null,
        error: '导入失败（女优库导入尾段）：${importFailureZh(e)}',
        needsRefresh: false,
      );
    }
  }

  /// 空目标库的标准表 DDL（与 actress_sql_import.dart 的
  /// _standardTableDdl 逐字一致，原管理页同名常量搬入）。
  static const _emptyTargetDdl = <String>[
    'CREATE TABLE videos (vod_id TEXT PRIMARY KEY, title TEXT, pic_url TEXT, m3u8_url TEXT, vod_remarks TEXT, vod_pubdate TEXT, vod_area TEXT, vod_year TEXT, vod_content TEXT, vod_play_from TEXT, vod_play_url TEXT, type_name TEXT, created_at TEXT)',
    'CREATE TABLE actresses (cate_id TEXT PRIMARY KEY, name TEXT, avatar TEXT, created_at TEXT, sex TEXT, roster_id TEXT, claimed INTEGER)',
    'CREATE TABLE video_actress (vod_id TEXT, cate_id TEXT, PRIMARY KEY (vod_id, cate_id))',
    'CREATE TABLE video_play_urls (vod_id TEXT, play_url TEXT, play_from TEXT, PRIMARY KEY (vod_id, play_url))',
    'CREATE TABLE video_category (vod_id TEXT PRIMARY KEY, main_category TEXT)',
    'CREATE TABLE video_tag (vod_id TEXT, tag_name TEXT, PRIMARY KEY (vod_id, tag_name))',
  ];

  /// 磁力合并前确保目标库文件就位：不存在时先按标准空表建
  /// 好主表（SqfliteMagnetLibraryStore.mergeFromStaging 只建
  /// 登记表、不建主表）。建表连接只为这次建表而开（用完即
  /// 关）：按导入临时连接的内存纪律走（缓存 32MB＋关映射）。
  /// 【整搬批切片 3 改接】原 _openMagnetTarget 开连接后调旧
  /// ActressMagnetLibraryStore.ensureSchema 建登记表；新存储
  /// 的 mergeFromStaging 内部自建登记表（ensureMagnetLibrary
  /// Tables），这里只管主表空壳。
  Future<void> _ensureMagnetTargetFile() async {
    final importedPath = await source.importedDbPath();
    final file = File(importedPath);
    final existed = file.existsSync() && file.lengthSync() > 0;
    if (!existed) {
      await file.parent.create(recursive: true);
    }
    try {
      await SqfliteActressDatabase.instance.close();
    } catch (_) {}
    if (existed) return;
    final db = await openDatabase(importedPath, singleInstance: false);
    try {
      await applyImportMemoryPragmas(db.execute);
      for (final ddl in _emptyTargetDdl) {
        await db.execute(ddl);
      }
    } finally {
      await db.close();
    }
  }

  /// 磁力导入尾段（原管理页同名方法）。
  Future<({String? message, String? error, bool needsRefresh})>
  _runMagnetImport(
    String localPath, {
    required String sourceName,
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
  }) async {
    String? stagingPath;
    try {
      final importedPath = await source.importedDbPath();
      if (importedPath.isEmpty) {
        throw StateError('导入库路径不可用，没法导入磁力分类库');
      }
      await File(importedPath).parent.create(recursive: true);
      stagingPath = magnetStagingPathFor(importedPath);
      final staging = await buildMagnetStagingDb(
        localPath,
        stagingPath: stagingPath,
        isCancelled: isCancelled,
        onProgress: (progress) {
          onProgress(
            ImportJobProgress(
              kind: 'magnet',
              phaseLabel: '正在导入磁力库',
              statements: progress.statements,
              fraction: progress.fraction,
            ),
          );
        },
      );
      if (!staging.ok) {
        throw StateError(staging.error ?? '文件校验没通过');
      }
      // 「是不是磁力库」的先验已并进 mergeFromStaging 自身
      // （无磁力回 ok:false＋与原先验同文案的中文原因），原
      // ActressMagnetLibraryStore.stagingIsMagnetLibrary 显式
      // 检查随旧存储退役（整搬批切片 3 改接）。
      await _ensureMagnetTargetFile();
      final store = await SqfliteMagnetLibraryStore.openPath(importedPath);
      MagnetMergeResult outcome;
      try {
        outcome = await store.mergeFromStaging(
          stagingPath: stagingPath,
          name: magnetLibraryNameOfFile(localPath),
          sourceName: sourceName,
        );
      } finally {
        await store.close();
      }
      if (!outcome.ok) {
        throw StateError(outcome.error ?? '导入失败');
      }
      source.notifyChanged();
      await _notifyLibraryChanged();
      return (
        message: _magnetImportResultText(outcome),
        error: null,
        needsRefresh: true,
      );
    } catch (e, stack) {
      await ImportDebugLog.record(
        stage: '磁力库导入尾段（导入服务）',
        error: e,
        stack: stack,
      );
      return (
        message: null,
        error: '磁力分类库导入失败：${importFailureZh(e)}',
        needsRefresh: false,
      );
    } finally {
      if (stagingPath != null) {
        for (final suffix in ['', '.bak', '-wal', '-journal']) {
          try {
            final staging = File('$stagingPath$suffix');
            if (await staging.exists()) await staging.delete();
          } catch (_) {}
        }
      }
    }
  }

  String _magnetImportResultText(MagnetMergeResult outcome) {
    final String text;
    if (outcome.categories.length > 1) {
      text =
          '已导入 ${outcome.categories.length} 个分类'
          '（${outcome.categories.join('、')}）：'
          '新增 ${outcome.addedWorks} 部作品'
          '（共收录 ${outcome.totalWorks} 部）';
    } else if (outcome.category.isNotEmpty) {
      text =
          '已导入分类「${outcome.category}」：'
          '新增 ${outcome.addedWorks} 部作品'
          '（这个分类共 ${outcome.totalWorks} 部）';
    } else {
      text = '已导入磁力分类库：新增 ${outcome.addedWorks} 部作品';
    }
    return outcome.replaced ? '$text；同名分类已更新为这一版' : text;
  }

  Future<void> _syncSqlSites() async {
    try {
      await (SourceRegistry.instance as dynamic).syncSqlSites();
    } catch (_) {}
  }

  /// 合并文件（整份数据库）导入尾段（原管理页 _runSiteImport）。
  Future<({bool ok, String? text})> _runSiteImport(
    File file, {
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
  }) async {
    try {
      final outcome = await siteLibrary.importLocalFile(
        localPath: file.path,
        onProgress: (progress) {
          onProgress(
            ImportJobProgress(
              kind: 'site',
              phaseLabel: progress.phase,
              statements: progress.statements,
              fraction: progress.fraction,
            ),
          );
        },
        isCancelled: isCancelled,
      );
      if (outcome.ok) {
        await _syncSqlSites();
        // 合并文件各段落位时各自发过通知，但段与段之间还
        // 在写库、主连接也没重读：整份导完再走一遍最终
        // 就绪通知（重读+revision），页面按成品库立即刷新，
        // 不停在半成品首查的超时/空态（2026-12-15 定根）。
        await _notifyLibraryChanged();
      }
      return (
        ok: outcome.ok,
        text: outcome.ok
            ? (outcome.segmentResults.isNotEmpty
                  ? [
                      for (final r in outcome.segmentResults)
                        if (r.ok) '${r.segmentLabel} ${r.detail ?? '已导入'}',
                    ].join('；')
                  : '已导入')
            : (outcome.error ?? '未知原因'),
      );
    } catch (e, stack) {
      await ImportDebugLog.record(
        stage: '合并文件导入尾段（导入服务）',
        error: e,
        stack: stack,
      );
      return (ok: false, text: '导入失败：${importFailureZh(e)}');
    }
  }
}
