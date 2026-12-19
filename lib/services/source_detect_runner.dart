// 源检测后台任务（2026-12-19 用户令「检测要支持返回后台检测」）：
//
// 检测任务不再挂在源检测页 State 上，改由本单例持有：页面返回
// （pop）只摘 UI 订阅，worker 继续在后台跑；重新进源检测页接回
// 同一份进度与已出结果，停止按钮照样能停。跑完留完成摘要，
// 页面不在时靠最小化悬浮条 + 站点列表检测钮进度当通知/角标。
// 结果逐站写 SiteDetectResults（落盘、站卡失效角标与排序），
// 与页面在不在无关。

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../auth/tg_group_auth.dart';
import 'database_detect.dart';
import 'app_update.dart';
import 'detect_log_report.dart';
import 'local_source_scan.dart';
import 'site_detect_batch.dart';
import 'source_detect.dart';
import 'source_purge.dart';
import 'source_registry.dart';

/// 一轮检测的参数快照（开跑时定格，页面改参数不影响在跑这轮）。
class SourceDetectParams {
  const SourceDetectParams({
    this.fullMode = true,
    this.verifyPlay = true,
    this.httpProbe = true,
    this.keyword = '影',
    this.concurrency = 16,
    this.stepTimeoutSec = 10,
    this.riskMode = false,
  });

  final bool fullMode;
  final bool verifyPlay;
  final bool httpProbe;
  final String keyword;
  final int concurrency;
  final int stepTimeoutSec;
  final bool riskMode;
}

typedef SourceEntryDetector =
    Future<DetectOutcome> Function(SourceEntry entry, SourceDetectParams p);
typedef LocalFileDetector =
    Future<DetectOutcome> Function(
      LocalSourceFile file,
      List<SourceEntry> registered,
      SourceDetectParams p,
    );

class SourceDetectRunner extends ChangeNotifier {
  SourceDetectRunner._();

  static final SourceDetectRunner instance = SourceDetectRunner._();

  /// 测试用新实例（生产只用 [instance] 单例）。
  @visibleForTesting
  factory SourceDetectRunner.testInstance() => SourceDetectRunner._();

  bool _running = false;
  bool _cancel = false;
  int _done = 0;
  int _total = 0;
  String _current = '';
  DateTime? _startedAt;
  DateTime? _finishedAt;
  String? _lastSummary;

  /// 本轮失败删除提示是否已弹过（每轮一次，页面不在时回页补弹）。
  bool deadPromptShown = false;

  /// 本轮自动删除失效市场插件清单（页面回页弹一次）。
  String? autoPurgeSummary;
  bool autoPurgeShown = false;

  /// 统一日志发机器人状态（2026-12-19 用户令）：跑完自动发，
  /// 页面工具页可手动重发；状态文案回页可见，不静默。
  String? detectLogStatus;
  bool _sendingLog = false;
  bool get sendingLog => _sendingLog;

  /// 本轮（或上一轮）逐站结果，页面回来直接接着看；新一轮开跑清空。
  final Map<String, DetectOutcome> results = {};

  /// 本轮目标 id 集（登记源 + 本地文件），回页对账用。
  final Set<String> targetIds = {};

  final List<String> logs = [];

  bool get running => _running;
  bool get cancelling => _running && _cancel;
  int get done => _done;
  int get total => _total;
  String get current => _current;
  DateTime? get startedAt => _startedAt;
  DateTime? get finishedAt => _finishedAt;

  /// 上一轮完成摘要（可用/部分/失效），页面不在时悬浮条显它。
  String? get lastSummary => _lastSummary;

  int countOf(DetectState s) =>
      results.values.where((r) => r.state == s).length;

  void log(String line) {
    logs.insert(0, '${DateTime.now().toString().substring(11, 19)} $line');
    if (logs.length > 200) logs.removeLast();
  }

  /// 开一轮后台检测。已有轮次在跑（本 runner 或站点列表批量）
  /// 直接拒绝返回 false，不排队不叠跑。
  bool start({
    required List<SourceEntry> entries,
    required List<LocalSourceFile> locals,
    required List<SourceEntry> registered,
    SourceDetectParams params = const SourceDetectParams(),
    SourceEntryDetector? detectEntry,
    LocalFileDetector? detectLocal,
  }) {
    final total = entries.length + locals.length;
    if (_running || total == 0) return false;
    if (SiteDetectResults.instance.running.value) return false;
    _running = true;
    _cancel = false;
    _done = 0;
    _total = total;
    _current = '';
    _startedAt = DateTime.now();
    _finishedAt = null;
    _lastSummary = null;
    deadPromptShown = false;
    autoPurgeSummary = null;
    autoPurgeShown = false;
    detectLogStatus = null;
    results.clear();
    targetIds
      ..clear()
      ..addAll(entries.map((e) => e.id))
      ..addAll(locals.map((f) => f.id));
    SiteDetectResults.instance.running.value = true;
    SiteDetectResults.instance.progress.value = (
      done: 0,
      total: total,
      name: '',
    );
    notifyListeners();
    unawaited(
      _run(
        entries: entries,
        locals: locals,
        registered: registered,
        params: params,
        detectEntry: detectEntry ?? _detectEntry,
        detectLocal: detectLocal ?? _detectLocal,
      ),
    );
    return true;
  }

  /// 停当前轮：已在检的站跑完这一站落结果，未开检的不再开。
  void cancel() {
    if (!_running || _cancel) return;
    _cancel = true;
    notifyListeners();
  }

  /// 清空上一轮结果（工具页「开始下一批」）；在跑时不许清。
  void clearResults() {
    if (_running) return;
    results.clear();
    targetIds.clear();
    _done = 0;
    _total = 0;
    _lastSummary = null;
    deadPromptShown = false;
    autoPurgeSummary = null;
    autoPurgeShown = false;
    notifyListeners();
  }

  Future<void> _run({
    required List<SourceEntry> entries,
    required List<LocalSourceFile> locals,
    required List<SourceEntry> registered,
    required SourceDetectParams params,
    required SourceEntryDetector detectEntry,
    required LocalFileDetector detectLocal,
  }) async {
    var index = 0;
    var completed = 0;
    final total = entries.length + locals.length;
    Future<void> worker() async {
      while (!_cancel) {
        final i = index++;
        if (i >= total) return;
        DetectOutcome outcome;
        String name;
        if (i < entries.length) {
          final entry = entries[i];
          name = entry.name;
          try {
            outcome = await detectEntry(entry, params);
          } catch (error) {
            outcome = _outcome(
              entry.id,
              entry.name,
              entry.kind.label,
              DetectState.none,
              '检测异常：$error',
            );
          }
          await SiteDetectResults.instance.record(outcome);
        } else {
          final file = locals[i - entries.length];
          name = file.name;
          try {
            outcome = await detectLocal(file, registered, params);
          } catch (error) {
            outcome = _outcome(
              file.id,
              file.name,
              '本地${file.ext}',
              DetectState.none,
              '检测异常：$error',
            );
          }
        }
        results[outcome.siteId] = outcome;
        completed++;
        _done = completed;
        _current = name;
        SiteDetectResults.instance.progress.value = (
          done: completed,
          total: total,
          name: name,
        );
        notifyListeners();
      }
    }

    final lanes = math.min(params.concurrency, math.max(1, total));
    await Future.wait([for (var i = 0; i < lanes; i++) worker()]);
    // 市场已装插件失效自动删除（2026-12-19 用户令「要自动
    // 删除」）：全量取流跑完自动复测判死删除，后台跑完同样
    // 执行；快速/风险模式不验播放不自动删，盾挡/未判/网络
    // 异常不删。清单留 autoPurgeSummary 回页弹一次。
    if (!_cancel && params.fullMode && params.verifyPlay && !params.riskMode) {
      _current = '自动删除失效市场插件复测中';
      notifyListeners();
      try {
        final cleanup = await autoPurgeDeadMarketPlugins(
          results.values.toList(),
          lookup: (id) => entries.where((e) => e.id == id).firstOrNull,
        );
        if (cleanup.removed.isNotEmpty) {
          for (final r in cleanup.removed) {
            results.remove(r.id);
            log('自动删除市场插件 ${r.name}：${r.detail}');
          }
          await SiteDetectResults.instance.removeRecords(cleanup.removedIds);
          autoPurgeSummary =
              '已自动删除失效市场插件 ${cleanup.removed.length} 个：\n'
              '${cleanup.removed.map((r) => '· ${r.name}（${r.detail}）').join('\n')}';
        } else if (cleanup.networkAbort) {
          log('多数站点连接失败疑似断网，本轮不自动删除市场插件');
        }
      } catch (error) {
        log('自动删除市场插件失败：$error');
      }
    }
    await SiteDetectResults.instance.flush();
    _running = false;
    _current = '';
    _finishedAt = DateTime.now();
    SiteDetectResults.instance.running.value = false;
    SiteDetectResults.instance.progress.value = (done: 0, total: 0, name: '');
    _lastSummary =
        '${_cancel ? '已停止' : '检测完成'}：可用 ${countOf(DetectState.ok)} '
        '部分 ${countOf(DetectState.part)} 失效 ${countOf(DetectState.dead)}'
        '（$_done/$_total）';
    log(_lastSummary!);
    notifyListeners();
    // 统一日志发机器人：跑完自动发一份（取消的也发已检部分，
    // 分析口径一致）；发送失败留状态，工具页可手动重发。
    if (results.isNotEmpty) {
      unawaited(sendDetectLog(params: params));
    }
  }

  /// 把本轮结果生成统一日志发机器人。返回是否发送成功。
  Future<bool> sendDetectLog({SourceDetectParams? params}) async {
    if (_sendingLog || results.isEmpty) return false;
    _sendingLog = true;
    detectLogStatus = '统一日志发送机器人中…';
    notifyListeners();
    try {
      final p = params ?? const SourceDetectParams();
      final text = DetectLogReport.build(
        results.values.toList(),
        version: '${await AppUpdateChecker.instance.currentVersion()}',
        params:
            '全量=${p.fullMode} 验播放=${p.verifyPlay} 并发=${p.concurrency} '
            '步超时=${p.stepTimeoutSec}s 搜索词=${p.keyword}',
      );
      final ok = await TgGroupAuth.instance.sendDetectLog(
        text,
        _lastSummary ?? '源检测 ${results.length} 站',
      );
      detectLogStatus = ok
          ? '统一日志已发机器人（${results.length} 站）'
          : '统一日志未发成：未绑定或网络不通，工具页可重发';
      log(detectLogStatus!);
      return ok;
    } catch (error) {
      detectLogStatus = '统一日志发送失败：$error，工具页可重发';
      log(detectLogStatus!);
      return false;
    } finally {
      _sendingLog = false;
      notifyListeners();
    }
  }

  static Future<DetectOutcome> _detectEntry(
    SourceEntry entry,
    SourceDetectParams p,
  ) => SourceDetectService.detect(
    entry,
    deep: p.fullMode,
    withRisk: true,
    verifyPlay: p.fullMode && p.verifyPlay,
    keyword: p.keyword.trim().isEmpty ? '影' : p.keyword.trim(),
    stepTimeout: Duration(seconds: p.stepTimeoutSec),
  );

  /// 本地源文件检测：已登记同路径的走登记源全链；未登记的做
  /// 结构+域名探测（域名不通判失效可删，通了标部分待导入验播放）。
  static Future<DetectOutcome> _detectLocal(
    LocalSourceFile file,
    List<SourceEntry> registered,
    SourceDetectParams p,
  ) async {
    // 数据库文件走数据库检测（完整性/表/播放链接），不走源文件探测。
    if (isDatabaseLocalFile(file)) {
      return DatabaseDetectService.detect(
        file,
        verifyPlay: p.fullMode && p.verifyPlay,
      );
    }
    final entry = registered
        .where((e) => e.extra['path'] == file.path)
        .firstOrNull;
    if (entry != null) {
      try {
        final r = await _detectEntry(entry, p);
        return DetectOutcome(
          siteId: file.id,
          name: file.name,
          kindLabel: '本地${file.ext}',
          state: r.state,
          passed: r.passed,
          total: r.total,
          detail: r.detail,
          ms: r.ms,
          steps: r.steps,
          risk: r.risk,
          failReason: r.failReason,
        );
      } catch (_) {}
    }
    final watch = Stopwatch()..start();
    try {
      final text = await File(file.path).readAsString();
      if (text.trim().isEmpty) {
        return _outcome(
          file.id,
          file.name,
          '本地${file.ext}',
          DetectState.dead,
          '检测失败：文件为空',
        );
      }
      final url = RegExp(
        r'https?://[A-Za-z0-9.\-]+',
      ).firstMatch(text)?.group(0);
      if (url == null || !p.httpProbe || !p.fullMode) {
        return _outcome(
          file.id,
          file.name,
          '本地${file.ext}',
          DetectState.part,
          '部分：结构已验，未导入验播放',
        );
      }
      final client = HttpClient()
        ..connectionTimeout = Duration(seconds: p.stepTimeoutSec);
      try {
        final req = await client
            .getUrl(Uri.parse(url))
            .timeout(Duration(seconds: p.stepTimeoutSec));
        req.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0');
        final resp = await req.close().timeout(
          Duration(seconds: p.stepTimeoutSec),
        );
        await resp.drain<void>();
        watch.stop();
        final ok = resp.statusCode < 500;
        return DetectOutcome(
          siteId: file.id,
          name: file.name,
          kindLabel: '本地${file.ext}',
          state: ok ? DetectState.part : DetectState.dead,
          passed: ok ? 3 : 1,
          total: 4,
          detail: ok
              ? '部分：域名通 HTTP ${resp.statusCode}，未导入验播放'
              : '检测失败：域名 HTTP ${resp.statusCode}',
          ms: watch.elapsedMilliseconds,
          steps: const [],
        );
      } finally {
        client.close(force: true);
      }
    } catch (error) {
      return _outcome(
        file.id,
        file.name,
        '本地${file.ext}',
        DetectState.dead,
        '检测失败：域名不通 $error',
      );
    }
  }

  static DetectOutcome _outcome(
    String id,
    String name,
    String kind,
    DetectState state,
    String detail,
  ) => DetectOutcome(
    siteId: id,
    name: name,
    kindLabel: kind,
    state: state,
    passed: 0,
    total: 4,
    detail: detail,
    ms: 0,
    steps: const [],
  );
}
