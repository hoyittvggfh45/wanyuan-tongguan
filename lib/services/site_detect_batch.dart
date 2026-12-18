// 站点库「一键检测」（2026-12-08 用户令，2026-12-18 改取流口径）：
//
// 用户口径：「把检测放到站点列表弹窗左上角做一键检测按钮，启动不用
// 弹窗、后台静默检测、检测完弹报告，失败站点自动标记失效，有效站点
// 自动置顶」；2026-12-18 定版：「这个检查功能，要取流成功才算检测
// 成功，能播放就是成功」「检测失败内置的站点就卸载，导入的 py
// 站点根据路径连同手机根目录路径的文件一起删除」。
//
// 本文件只干三件事，UI 一律留给调用方：
// 1. [SiteDetectRecord] / [SiteDetectResults]：按 siteId 记最后一次
//    检测结果（状态 / 失败原因 / 通过步数 / 说明 / 时间），落
//    SharedPreferences，重启后站卡角标与置顶顺序还在。缓存键升
//    v2：旧口径「连通算可用」的记录不许冒充取流成功。
// 2. [SiteDetectBatch.run]：后台静默批量扫取流全链（分类 → 列表 →
//    详情选集 → 取流 → 流验证），取流成功才算成功；确认失败
//    （复测共三轮全失败、非超时未判/临时网络错误）自动卸载：
//    内置站摘登记记墓碑、导入 py 连同手机根目录源文件一起删、
//    扩展区海阔/市场插件同理卸载，清单记 [SiteDetectResults
//    .lastCleanup] 给报告列明。慢网超时标未判，不卸载不删除。
//    结果落盘与 UI 通知防抖合并，检测中不卡列表滑动。
// 3. [detectTargetsFor]：把站点库弹窗的站点 id 映射回登记表里的可检
//    行（内置 + 导入/自定义 + 网盘 + 海阔合成行），映射不到的
//    直接跳过（纯展示行没有可测的东西）。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'source_detect.dart';
import 'source_purge.dart';
import 'source_registry.dart';

/// 一个站最后一次「一键检测」的结果。
class SiteDetectRecord {
  const SiteDetectRecord({
    required this.siteId,
    required this.name,
    required this.state,
    required this.passed,
    required this.total,
    required this.detail,
    required this.atMs,
    this.failReason = '',
  });

  factory SiteDetectRecord.fromOutcome(DetectOutcome outcome) =>
      SiteDetectRecord(
        siteId: outcome.siteId,
        name: outcome.name,
        state: outcome.state,
        passed: outcome.passed,
        total: outcome.total,
        detail: outcome.detail,
        atMs: DateTime.now().millisecondsSinceEpoch,
        failReason: outcome.failReason,
      );

  static SiteDetectRecord? fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString() ?? '';
    if (id.isEmpty) return null;
    final rawState = json['state']?.toString() ?? '';
    return SiteDetectRecord(
      siteId: id,
      name: json['name']?.toString() ?? id,
      state: DetectState.values.firstWhere(
        (state) => state.name == rawState,
        orElse: () => DetectState.none,
      ),
      passed: (json['passed'] as num?)?.toInt() ?? 0,
      total: (json['total'] as num?)?.toInt() ?? 0,
      detail: json['detail']?.toString() ?? '',
      atMs: (json['at'] as num?)?.toInt() ?? 0,
      failReason: json['failReason']?.toString() ?? '',
    );
  }

  final String siteId;
  final String name;
  final DetectState state;
  final int passed;
  final int total;
  final String detail;
  final int atMs;

  /// 失败原因（分类空/列表空/详情空/取流空/流不可播/超时未判等）。
  final String failReason;

  /// 检测失败：取流链确定性失败（复测确认后自动卸载）。
  bool get dead => state == DetectState.dead;

  /// 检测成功：只有取流成功能播放才算（部分/未判都不算）。
  bool get usable => state == DetectState.ok;

  Map<String, dynamic> toJson() => {
    'id': siteId,
    'name': name,
    'state': state.name,
    'passed': passed,
    'total': total,
    'detail': detail,
    'failReason': failReason,
    'at': atMs,
  };
}

/// 一键检测结果表（按 siteId 记最后一次结果，落盘留存）。
class SiteDetectResults {
  SiteDetectResults._();

  static final SiteDetectResults instance = SiteDetectResults._();

  /// 测试用新实例（生产只用 [instance] 单例）。
  @visibleForTesting
  factory SiteDetectResults.testInstance() => SiteDetectResults._();

  static const String storageKey = 'site_detect_results_v2';

  /// 结果表变动（新增 / 清空）时 +1，UI 监听它重画角标与排序。
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 是否有一轮一键检测正在跑（按钮转圈、防重入）。
  final ValueNotifier<bool> running = ValueNotifier<bool>(false);

  /// 进度：已完成 / 总数 / 当前站名。
  final ValueNotifier<({int done, int total, String name})> progress =
      ValueNotifier<({int done, int total, String name})>((
        done: 0,
        total: 0,
        name: '',
      ));

  final Map<String, SiteDetectRecord> _records = {};

  /// 最近一轮确认失败自动卸载/删除清单（报告列明用）。
  DetectCleanupResult? lastCleanup;

  Timer? _persistTimer;
  Timer? _revisionTimer;
  bool _loaded = false;
  Future<void>? _loading;

  /// 同步读：不阻塞 UI，没加载过就按「没结果」处理（加载完会
  /// revision+1 触发重画）。
  SiteDetectRecord? recordOf(String siteId) => _records[siteId];

  DetectState? stateOf(String siteId) => _records[siteId]?.state;

  bool isDead(String siteId) => _records[siteId]?.dead ?? false;

  bool isUsable(String siteId) => _records[siteId]?.usable ?? false;

  /// 排序档位：取流成功 0、没检测过/未判/未算成功 1、检测失败 2。
  int rankOf(String siteId) {
    final record = _records[siteId];
    if (record == null) return 1;
    if (record.usable) return 0;
    if (record.dead) return 2;
    return 1;
  }

  List<SiteDetectRecord> get records => List.unmodifiable(_records.values);

  int get deadCount => _records.values.where((r) => r.dead).length;

  int get usableCount => _records.values.where((r) => r.usable).length;

  Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final value in decoded.values) {
            if (value is! Map) continue;
            final record = SiteDetectRecord.fromJson(
              value.map((k, v) => MapEntry(k.toString(), v)),
            );
            if (record != null) _records[record.siteId] = record;
          }
        }
      }
    } catch (_) {
      // 结果表读不出来就按空的来，不影响站点库与检测。
    }
    _loaded = true;
    revision.value++;
  }

  /// 记一条结果。落盘与 UI 通知防抖合并（976 站逐站全表写盘 +
  /// 整页重画会卡列表滑动）：内存先记，500ms 内合并一次通知、
  /// 2 秒合并一次落盘，整轮结束 [flush] 兜底。
  Future<void> record(DetectOutcome outcome) async {
    _records[outcome.siteId] = SiteDetectRecord.fromOutcome(outcome);
    _revisionTimer ??= Timer(const Duration(milliseconds: 500), () {
      _revisionTimer = null;
      revision.value++;
    });
    _persistTimer ??= Timer(const Duration(seconds: 2), () {
      _persistTimer = null;
      unawaited(_persist());
    });
  }

  /// 立即落盘 + 通知（整轮检测结束、清理后调用）。
  Future<void> flush() async {
    _revisionTimer?.cancel();
    _revisionTimer = null;
    _persistTimer?.cancel();
    _persistTimer = null;
    revision.value++;
    await _persist();
  }

  /// 摘掉已卸载站的结果记录（站都没了，角标不留）。
  Future<void> removeRecords(Iterable<String> ids) async {
    var changed = false;
    for (final id in ids) {
      changed = _records.remove(id) != null || changed;
    }
    if (changed) await flush();
  }

  Future<void> clear() async {
    if (_records.isEmpty) return;
    _records.clear();
    revision.value++;
    await _persist();
  }

  /// 只清失效记录（站卡上的「失效」角标随之撤掉）。
  Future<void> clearDead() async {
    final dead = [
      for (final entry in _records.entries)
        if (entry.value.dead) entry.key,
    ];
    if (dead.isEmpty) return;
    for (final id in dead) {
      _records.remove(id);
    }
    revision.value++;
    await _persist();
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        storageKey,
        jsonEncode({
          for (final entry in _records.entries) entry.key: entry.value.toJson(),
        }),
      );
    } catch (_) {
      // 落盘失败不影响本次运行时的结果展示。
    }
  }
}

/// 后台静默批量检测。
class SiteDetectBatch {
  SiteDetectBatch._();

  /// 单站超时：取流全链（分类→列表→详情→取流→验流）给足时间，
  /// 超了按「无法判定」记（不打失败标记、不卸载，避免慢网误杀）。
  static const Duration defaultPerSiteTimeout = Duration(seconds: 75);

  /// 并发：源码类站要起运行时且取流探活占网络，压着跑 3 路，
  /// 不卡列表滑动、不把机器顶死。
  static const int defaultConcurrency = 3;

  /// 跑一轮一键检测。返回本轮结果（按完成顺序）；已有轮次在跑时
  /// 直接返回空表（按钮侧本来也会先看 [SiteDetectResults.running]）。
  static Future<List<DetectOutcome>> run(
    List<SourceEntry> targets, {
    Duration perSiteTimeout = defaultPerSiteTimeout,
    int concurrency = defaultConcurrency,
    bool Function()? isCancelled,
  }) async {
    final results = SiteDetectResults.instance;
    if (results.running.value || targets.isEmpty) return const [];
    await results.load();
    results.running.value = true;
    results.progress.value = (done: 0, total: targets.length, name: '');
    final done = <DetectOutcome>[];
    var cursor = 0;
    Future<void> worker() async {
      while (true) {
        final index = cursor++;
        if (index >= targets.length) return;
        if (isCancelled?.call() ?? false) return;
        final entry = targets[index];
        results.progress.value = (
          done: done.length,
          total: targets.length,
          name: entry.name,
        );
        DetectOutcome outcome;
        try {
          outcome =
              await SourceDetectService.detect(
                    entry,
                    // 取流口径（2026-12-18 用户定版）：分类 → 列表首条 →
                    // 详情选集 → 取流 → 流验证，取流成功能播放才算成功；
                    // 不扫风险规则（那是源检测页的事）。
                    deep: false,
                    withRisk: false,
                    verifyPlay: true,
                  )
                  .catchError((Object error) => _failed(entry, error))
                  .timeout(
                    perSiteTimeout,
                    onTimeout: () =>
                        _unknown(entry, '检测超时（>${perSiteTimeout.inSeconds} 秒）'),
                  );
        } catch (error) {
          outcome = _failed(entry, error);
        }
        done.add(outcome);
        results.progress.value = (
          done: done.length,
          total: targets.length,
          name: entry.name,
        );
        await results.record(outcome);
      }
    }

    try {
      final lanes = concurrency < 1
          ? 1
          : (concurrency > targets.length ? targets.length : concurrency);
      await Future.wait([for (var i = 0; i < lanes; i++) worker()]);
      await results.flush();
      // 确认失败自动卸载/删除（2026-12-18 用户令）：失败站复测
      // 共三轮全失败才动，内置卸载记墓碑、导入 py 连同手机根
      // 目录源文件一起删、扩展区海阔/市场插件同理；超时未判、
      // 临时网络错误、盾挡、壳侧失败一律不动。清单留给报告。
      final deadCount = done.where((o) => o.state == DetectState.dead).length;
      if (deadCount > 0) {
        results.progress.value = (done: 0, total: deadCount, name: '复测确认失败站');
        try {
          final cleanup = await cleanupConfirmedDeadOutcomes(done);
          results.lastCleanup = cleanup;
          await results.removeRecords(cleanup.removedIds);
        } catch (_) {
          // 清理失败不吞检测结果，报告照常出，失败站留标记。
          results.lastCleanup = null;
        }
        await results.flush();
      } else {
        results.lastCleanup = null;
      }
    } finally {
      results.running.value = false;
      results.progress.value = (done: 0, total: 0, name: '');
    }
    return done;
  }

  static DetectOutcome _unknown(SourceEntry entry, String detail) =>
      DetectOutcome(
        siteId: entry.id,
        name: entry.name,
        kindLabel: entry.kind.label,
        state: DetectState.none,
        passed: 0,
        total: 0,
        detail: detail,
        ms: 0,
        steps: const [],
      );

  /// 检测本身出错是未判不是失败（不误杀、不卸载）。
  static DetectOutcome _failed(SourceEntry entry, Object error) =>
      DetectOutcome(
        siteId: entry.id,
        name: entry.name,
        kindLabel: entry.kind.label,
        state: DetectState.none,
        passed: 0,
        total: 0,
        detail: '检测出错：$error',
        ms: 0,
        steps: const [],
        failReason: '检测出错未判',
      );
}

/// 站点库弹窗里的站点 id → 登记表里的可检行（内置 + 自定义/导入 +
/// 网盘 + 扩展区海阔合成行）。映射不到的（纯展示行、插件市场
/// 占位）返回空，调用方跳过。[names] 给海阔等无登记行站点补名。
List<SourceEntry> detectTargetsFor(
  Iterable<String> siteIds, {
  Map<String, String> names = const {},
}) {
  final registry = SourceRegistry.instance;
  final byId = <String, SourceEntry>{
    for (final entry in registry.custom) entry.id: entry,
    for (final entry in registry.builtinEntries()) entry.id: entry,
  };
  final seen = <String>{};
  final targets = <SourceEntry>[];
  for (final id in siteIds) {
    if (!seen.add(id)) continue;
    final entry = byId[id];
    if (entry != null) {
      targets.add(entry);
      continue;
    }
    if (id.startsWith('hiker:')) {
      // 海阔规则不在登记表，合成可检行：客户端按 hiker: 前缀建，
      // 确认失败走海阔仓库卸载（见 cleanupConfirmedDeadOutcomes）。
      targets.add(
        SourceEntry(
          id: id,
          name: names[id] ?? id.substring('hiker:'.length),
          kind: SourceKind.builtinDrama,
          extra: const {'hiker': true},
        ),
      );
    }
  }
  return targets;
}

/// 稳定分档排序：按 [rank] 升序、同档保原序（检测结果置顶用）。
List<T> stableDetectSort<T>(List<T> items, int Function(T item) rank) {
  final buckets = <int, List<T>>{};
  for (final item in items) {
    buckets.putIfAbsent(rank(item), () => <T>[]).add(item);
  }
  final keys = buckets.keys.toList()..sort();
  return [for (final key in keys) ...buckets[key]!];
}
