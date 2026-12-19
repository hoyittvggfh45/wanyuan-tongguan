import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'cf_fetch_bridge.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import '../security/hardening.dart';
import 'nonvideo_play.dart';
import 'source_registry.dart';

/// 源检测：把「源检测」那套 101 条风险规则与四步有效性链搬进壳里，
/// 对着**本站已登记的源**跑，而不是扫全盘 py 文件。
///
/// 口径：
/// - 风险分（对齐原工具 v0.1.35）：每条规则只记第一次命中，分数
///   累加，封顶 100；>=80 高危、>=30 中危、其余低危。
/// - 有效性（2026-12-18 用户定版）：「要取流成功才算检测成功，
///   能播放就是成功」。只连通、只出分类/列表都不算成功；检测链
///   分类 → 列表首条 → 详情选集 → 取流（playerContent 拿到可播放
///   直链/播放列表）→ 流验证（直链 Range 探活、m3u8 再探首分片
///   206），全通才算可用。取不到流算失败并明示原因（分类空 /
///   列表空 / 详情空 / 取流空 / 流不可播分开记）；慢网超时、盾挡、
///   壳侧客户端建不出标「无法判定」不判死、不删站。未验播放的
///   快检最高只到「部分」，不算检测成功。
/// - 书源分流（2026-12-19 用户问「书源怎么检测，要不要分流」）：
///   要分流。登记为小说/漫画/听书的源不走影视取流口径，改走
///   阅读链 分类/搜索 → 书单 → 详情目录 → 章节内容验证：小说
///   正文非空能读、漫画首图能打开、听书音频流能播才算可用；
///   书源常只有搜索没有分类，书单加搜索兜底。形态对不上
///   （登记书源却回视频流等）标部分不判死，防误杀误登记站。
class DetectLevel {
  const DetectLevel._();

  static const String high = 'high';
  static const String mid = 'mid';
  static const String low = 'low';

  static String label(String level) => switch (level) {
    high => '高危',
    mid => '中危',
    _ => '低危',
  };
}

/// 有效性状态，与源检测的 ok / part / dead / none 一一对应。
enum DetectState {
  ok('可用'),
  part('部分'),
  dead('失效'),
  none('无法判定');

  const DetectState(this.label);

  final String label;
}

class DetectRule {
  const DetectRule({
    required this.id,
    required this.name,
    required this.level,
    required this.score,
    required this.cat,
    required this.pattern,
  });

  final String id;
  final String name;
  final String level;
  final int score;
  final String cat;
  final RegExp pattern;
}

class DetectFinding {
  const DetectFinding({
    required this.id,
    required this.name,
    required this.level,
    required this.score,
    required this.line,
    required this.snippet,
  });

  final String id;
  final String name;
  final String level;
  final int score;
  final int line;
  final String snippet;
}

class DetectRisk {
  const DetectRisk({required this.score, required this.findings});

  final int score;
  final List<DetectFinding> findings;

  String get band => score >= 80
      ? DetectLevel.high
      : (score >= 30 ? DetectLevel.mid : DetectLevel.low);

  String get bandLabel => DetectLevel.label(band);

  String get topLabel {
    if (findings.isEmpty) return '无风险命中';
    final first = findings.first;
    return '[${DetectLevel.label(first.level)}] ${first.id}';
  }
}

class DetectStep {
  const DetectStep({
    required this.label,
    required this.passed,
    required this.detail,
    required this.ms,
    this.counted = true,
  });

  final String label;
  final bool passed;
  final String detail;
  final int ms;

  /// 该格式没有这一步（例如纯接口站没有源码可扫）时不计入通过步数。
  final bool counted;
}

class DetectOutcome {
  const DetectOutcome({
    required this.siteId,
    required this.name,
    required this.kindLabel,
    required this.state,
    required this.passed,
    required this.total,
    required this.detail,
    required this.ms,
    required this.steps,
    this.risk,
    this.failReason = '',
    this.domain = '',
  });

  final String siteId;
  final String name;
  final String kindLabel;
  final DetectState state;
  final int passed;
  final int total;
  final String detail;
  final int ms;
  final List<DetectStep> steps;
  final DetectRisk? risk;

  /// 失败原因（2026-12-18 取流口径）：分类空 / 列表空 / 详情空 /
  /// 取流空 / 流不可播 / 超时未判 / 盾挡未判 / 客户端建不出等，
  /// 成功（取流验播通过）时为空串。
  final String failReason;

  /// 站点域名（统一日志分析用，2026-12-19 用户令）：地址型取
  /// address 主机，py/js 取源码首个网址主机，取不到为空。
  final String domain;

  bool get counted => total > 0;

  /// 检测成功 = 取流成功且流验证能播（只有 ok 档算）。
  bool get playVerified => state == DetectState.ok;

  Map<String, dynamic> toJson() => {
    'id': siteId,
    'name': name,
    'kind': kindLabel,
    'state': state.name,
    'stateLabel': state.label,
    'passed': passed,
    'total': total,
    'detail': detail,
    'failReason': failReason,
    'ms': ms,
    if (risk != null) ...{
      'risk': risk!.score,
      'band': risk!.band,
      'bandLabel': risk!.bandLabel,
      'findings': [
        for (final f in risk!.findings)
          {
            'id': f.id,
            'name': f.name,
            'level': f.level,
            'score': f.score,
            'line': f.line,
            'snippet': f.snippet,
          },
      ],
    },
    'steps': [
      for (final s in steps)
        {'label': s.label, 'passed': s.passed, 'detail': s.detail, 'ms': s.ms},
    ],
  };
}

/// 风险规则库：assets/detect/rules.json（与原工具同版本 v2026-10-15.1）。
class DetectRules {
  DetectRules._();

  static List<DetectRule>? _cache;
  static String _version = '';

  static String get version => _version;

  static Future<List<DetectRule>> load() async {
    final cached = _cache;
    if (cached != null) return cached;
    final raw = await HardeningAssets.loadString('assets/detect/rules.json');
    final decoded = jsonDecode(raw);
    final rules = <DetectRule>[];
    if (decoded is Map) {
      _version = decoded['version']?.toString() ?? '';
      final rows = decoded['rules'];
      if (rows is List) {
        for (final row in rows) {
          if (row is! Map) continue;
          final id = row['id']?.toString() ?? '';
          final regex = row['regex']?.toString() ?? '';
          if (id.isEmpty || regex.isEmpty) continue;
          RegExp pattern;
          try {
            pattern = RegExp(regex);
          } catch (_) {
            // 规则里写成 Java 专有语法时跳过这一条，不让整库加载失败。
            continue;
          }
          rules.add(
            DetectRule(
              id: id,
              name: row['name']?.toString() ?? id,
              level: row['level']?.toString() ?? DetectLevel.low,
              score: (row['score'] as num?)?.toInt() ?? 5,
              cat: row['cat']?.toString() ?? '',
              pattern: pattern,
            ),
          );
        }
      }
    }
    _cache = rules;
    return rules;
  }
}

class SourceDetectService {
  SourceDetectService._();

  static const String _ua =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

  /// 风险扫描：文本 → 命中清单 + 分数（封顶 100）。
  static Future<DetectRisk> scanText(String text) async {
    final rules = await DetectRules.load();
    return scanWithRules(text, rules);
  }

  static DetectRisk scanWithRules(String text, List<DetectRule> rules) {
    final findings = <DetectFinding>[];
    var score = 0;
    for (final rule in rules) {
      Match? hit;
      try {
        hit = rule.pattern.firstMatch(text);
      } catch (_) {
        continue;
      }
      if (hit == null) continue;
      score += rule.score;
      findings.add(
        DetectFinding(
          id: rule.id,
          name: rule.name,
          level: rule.level,
          score: rule.score,
          line: _lineOf(text, hit.start),
          snippet: _snippetAt(text, hit.start),
        ),
      );
    }
    // 高危项排前面，同分按分数降序，读起来先看要紧的。
    findings.sort((a, b) {
      final byLevel = _levelRank(b.level).compareTo(_levelRank(a.level));
      return byLevel != 0 ? byLevel : b.score.compareTo(a.score);
    });
    return DetectRisk(score: math.min(100, score), findings: findings);
  }

  /// 单步超时：分类/列表/详情/取流各一步，慢站不拖死整轮检测；
  /// 超时标「无法判定」不判死（慢网不误杀）。
  static const Duration defaultStepTimeout = Duration(seconds: 20);

  /// 对一条已登记源做检测。
  ///
  /// 2026-12-18 用户定版口径：取流成功才算检测成功、能播放就是
  /// 成功。[verifyPlay] 开时走全链 分类 → 列表首条 → 详情选集 →
  /// 取流 → 流验证（直链 Range 探活、m3u8 探首分片），全通才
  /// [DetectState.ok]；只连通/只出分类列表不算成功。取不到流
  /// [DetectState.dead] 并在 [DetectOutcome.failReason] 明示原因
  /// （分类空/列表空/详情空/取流空/流不可播）；超时、盾挡、壳侧
  /// 客户端建不出标 [DetectState.none] 未判，不卸载不删除。
  /// [verifyPlay] 关时只做分类取样，最高 [DetectState.part]
  /// （未验播放，不算检测成功）。[withRisk] 读源码跑 101 条规则。
  static Future<DetectOutcome> detect(
    SourceEntry entry, {
    bool deep = true,
    bool withRisk = true,
    bool verifyPlay = true,
    String keyword = '爱',
    Duration stepTimeout = defaultStepTimeout,
    @visibleForTesting DramaSiteContentClient? clientOverride,
  }) async {
    final watch = Stopwatch()..start();
    final steps = <DetectStep>[];
    final bookType = registeredBookTypeOf(entry);
    var domain = _hostOf(entry.address.trim());
    if (domain == entry.address.trim() &&
        !entry.address.trim().startsWith('http')) {
      domain = '';
    }
    if (domain.isEmpty) {
      final path = entry.extra['path']?.toString() ?? '';
      if (path.isNotEmpty && await File(path).exists()) {
        final m = RegExp(r'https?://[A-Za-z0-9.\-]+')
            .firstMatch(await _readSmallText(File(path)));
        if (m != null) domain = _hostOf(m.group(0)!);
      }
    }

    Future<DetectOutcome> finish(
      DetectState state,
      String failReason,
      String detail,
    ) async {
      watch.stop();
      final counted = steps.where((s) => s.counted).toList();
      return DetectOutcome(
        siteId: entry.id,
        name: entry.name,
        kindLabel: bookType == null
            ? entry.kind.label
            : '${entry.kind.label}·${entry.contentType.label}',
        state: state,
        passed: counted.where((s) => s.passed).length,
        total: counted.length,
        detail: detail,
        ms: watch.elapsedMilliseconds,
        steps: steps,
        risk: withRisk ? await _riskOf(entry) : null,
        failReason: failReason,
        domain: domain,
      );
    }

    // ① 结构：文件在不在、地址像不像地址、JSON 能不能解开。
    // 结构坏是登记本身坏，确定性失败。
    final structure = await _probeStructure(entry);
    steps.add(
      DetectStep(
        label: structure.label,
        passed: structure.passed,
        detail: structure.detail,
        ms: structure.ms,
        counted: false,
      ),
    );
    if (!structure.passed) {
      return finish(DetectState.dead, '结构坏', '检测失败：结构坏 · ${structure.detail}');
    }

    // ② 可达：只作参考信息，连通不算检测成功（取流口径）。
    final reachable = await _probeReachable(entry);
    steps.add(
      DetectStep(
        label: reachable.label,
        passed: reachable.passed,
        detail: reachable.detail,
        ms: reachable.ms,
        counted: false,
      ),
    );

    // ③ 取客户端：建不出来是壳侧/装载问题，未判不判死。
    DramaSiteContentClient? client = clientOverride;
    if (client == null) {
      try {
        client = await SourceRegistry.instance
            .clientFor(entry.id)
            .timeout(const Duration(seconds: 30));
      } catch (error) {
        steps.add(
          DetectStep(
            label: '取流',
            passed: false,
            detail: '站源当前不可用（客户端建不出来）：${_shortError(error)}',
            ms: watch.elapsedMilliseconds,
          ),
        );
        return finish(DetectState.none, '客户端建不出', '无法判定：客户端建不出（壳侧未判，不卸载）');
      }
    }
    if (client == null) {
      steps.add(
        DetectStep(
          label: '取流',
          passed: false,
          detail: '站源当前不可用（客户端建不出来）',
          ms: watch.elapsedMilliseconds,
        ),
      );
      return finish(DetectState.none, '客户端建不出', '无法判定：客户端建不出（壳侧未判，不卸载）');
    }

    // ④ 分类：真跑分类接口。分类空/报错先试 catalog('all') 兜底
    // （有的站没分类表但列表能出）；都空才算分类空。
    var categories = const <DramaSiteCategory>[];
    Object? categoryError;
    try {
      categories = await client.categories().timeout(stepTimeout);
    } catch (error) {
      categoryError = error;
    }

    if (!verifyPlay) {
      // 未验播放的快检：只看分类取样，最高「部分」，不算成功。
      var searched = 0;
      if (deep && categories.isEmpty) {
        try {
          searched = (await client.search(keyword).timeout(stepTimeout)).length;
        } catch (_) {}
      }
      final sampleOk = categories.isNotEmpty || searched > 0;
      steps.add(
        DetectStep(
          label: '分类',
          passed: sampleOk,
          detail: categories.isNotEmpty
              ? '分类 ${categories.length}（未验播放）'
              : (searched > 0 ? '搜索 $searched（未验播放）' : '分类没出数据'),
          ms: watch.elapsedMilliseconds,
        ),
      );
      if (sampleOk) {
        return finish(DetectState.part, '未验播放', '未算成功：只出分类/列表，未验取流播放');
      }
      final transient = categoryError != null && _isTransient(categoryError);
      return finish(
        transient ? DetectState.none : DetectState.dead,
        transient ? '超时未判' : '分类空',
        transient ? '无法判定：分类超时/网络未判' : '检测失败：分类空',
      );
    }

    // py 自带过盾：明示检测走其过盾链，空结果不直接判死。
    var selfShield = false;
    if (entry.kind == SourceKind.pyImport) {
      final pyPath = entry.extra['path']?.toString() ?? '';
      if (pyPath.isNotEmpty) {
        selfShield = pyHasShieldLogic(await _readSmallText(File(pyPath)));
      }
      if (selfShield) {
        steps.add(
          const DetectStep(
            label: '过盾',
            passed: true,
            detail: 'py 自带过盾逻辑，检测走其过盾链（不绕过不替换 UA/Cookie/代理）',
            ms: 0,
            counted: false,
          ),
        );
      }
    }

    // ⑤ 取流全链：分类 → 列表 → 详情选集 → 取流 → 流验证。
    final chain = await _verifyPlayChain(
      client,
      categories,
      categoryError,
      stepTimeout,
      steps,
      bookType: bookType,
      keyword: keyword,
    );
    if (chain.ok) {
      return finish(
        DetectState.ok,
        '',
        bookType == null
            ? '取流成功 · 能播放 · ${chain.detail}'
            : '${bookFinalLabel(bookType)}验证成功 · 能打开 · ${chain.detail}',
      );
    }
    if (chain.transient) {
      return finish(
        DetectState.none,
        chain.reason,
        '无法判定：${chain.reason}（未判，不卸载不删除）',
      );
    }
    if (chain.partial) {
      return finish(DetectState.part, chain.reason, '未算成功：${chain.reason}');
    }
    // 自带过盾的 py 跑完仍空（分类/列表/详情零条）：挑战页
    // 被解析成空与站点真死分不开，标盾挡未判，不判死不删除；
    // 取流空/流不可播是确定性失败，照常判死。
    if (selfShield &&
        (chain.reason == '分类空' ||
            chain.reason == '列表空' ||
            chain.reason == '详情空')) {
      return finish(
        DetectState.none,
        '盾挡未判',
        '无法判定：py 自带过盾跑完仍${chain.reason}，疑盾挡（未判，不卸载不删除）',
      );
    }
    return finish(DetectState.dead, chain.reason, '检测失败：${chain.reason}');
  }

  /// 取流全链验证。最多试 3 个分类、每类列表前 3 条、每条前 2 集，
  /// 任一集取流并验流通过即成功；全部确定性失败才判失败，任一
  /// 尝试超时/盾挡/网络抖动且无成功则整体未判（不误杀慢站）。
  static Future<
    ({bool ok, bool transient, bool partial, String reason, String detail})
  >
  _verifyPlayChain(
    DramaSiteContentClient client,
    List<DramaSiteCategory> categories,
    Object? categoryError,
    Duration stepTimeout,
    List<DetectStep> steps, {
    RegisteredPlayType? bookType,
    String keyword = '影',
  }) async {
    final watch = Stopwatch()..start();
    // 书源分流标签/失败原因（影视保持原口径）。
    final listLabel = bookType == null ? '列表' : '书单';
    final detailLabel = bookType == null ? '详情' : '目录';
    final finalLabel = bookType == null ? '取流' : bookFinalLabel(bookType);
    final listEmpty = '$listLabel空';
    final detailEmpty = '$detailLabel空';
    final finalEmpty = bookType == null ? '取流空' : '$finalLabel空';
    final finalDead = bookType == null ? '流不可播' : '$finalLabel打不开';
    var sawTransient = false;
    var sawPartial = false;
    var deepestStage = -1;
    var deepestReason = '分类空';
    var categoryCount = categories.length;
    var itemCount = 0;
    var episodeCount = 0;

    void noteFailure(
      int stage,
      String reason, {
      bool transient = false,
      bool partial = false,
    }) {
      if (transient) sawTransient = true;
      if (partial) sawPartial = true;
      if (stage > deepestStage) {
        deepestStage = stage;
        deepestReason = reason;
      }
    }

    // 分类候选：真实分类优先，伪分类 all 只在没有真实分类时用。
    final realCategories = [
      for (final c in categories)
        if (c.id.trim().isNotEmpty && c.id.trim() != 'all') c.id.trim(),
    ];
    final candidates = <String>[
      if (realCategories.isNotEmpty) ...realCategories.take(3) else 'all',
    ];

    var triedCatalog = false;

    // 一次书单/列表尝试：categoryId 非空走分类列表，空走搜索
    // （书源常只有搜索没有分类，2026-12-19 书源分流兜底）。
    Future<
      ({bool ok, bool transient, bool partial, String reason, String detail})?
    >
    attempt(String? categoryId) async {
      List<DramaSiteItem> items;
      try {
        triedCatalog = true;
        items = categoryId == null
            ? await client.search(keyword).timeout(stepTimeout)
            : (await client.catalog(categoryId, 1).timeout(stepTimeout)).items;
      } catch (error) {
        noteFailure(
          0,
          _isTransient(error) ? '超时未判' : '分类空',
          transient: _isTransient(error),
        );
        return null;
      }
      if (items.isEmpty) {
        // 没分类表时 'all' 兜底也空 = 分类空，与有分类列表空分开记。
        if (categoryId == 'all' && categories.isEmpty) {
          noteFailure(0, '分类空');
        } else {
          noteFailure(1, listEmpty);
        }
        return null;
      }
      // 目录卡（女优/标签）下钻一层取作品，非目录卡直接试。
      final playableItems = <DramaSiteItem>[];
      for (final item in items) {
        if (playableItems.length >= 3) break;
        if (!item.isFolder) {
          playableItems.add(item);
          continue;
        }
        try {
          final drilled = await client
              .catalog(item.drillId, 1)
              .timeout(stepTimeout);
          playableItems.addAll(
            drilled.items
                .where((e) => !e.isFolder)
                .take(3 - playableItems.length),
          );
        } catch (error) {
          noteFailure(
            1,
            _isTransient(error) ? '超时未判' : listEmpty,
            transient: _isTransient(error),
          );
        }
      }
      if (playableItems.isEmpty) {
        noteFailure(1, listEmpty);
        return null;
      }
      itemCount = items.length;
      // 统一日志样本（2026-12-19 用户令）：标题/封面哪步取不到
      // 单独记步，首条样本标题+封面有无/封面域名，不计入四步。
      if (!steps.any((s) => s.label == '标题')) {
        final sample = playableItems.first;
        steps.addAll([
          DetectStep(
            label: '标题',
            passed: sample.title.trim().isNotEmpty,
            detail: sample.title.trim().isEmpty
                ? '列表首条标题空'
                : '样本《${sample.title.trim()}》',
            ms: watch.elapsedMilliseconds,
            counted: false,
          ),
          DetectStep(
            label: '封面',
            passed: sample.cover.trim().isNotEmpty,
            detail: sample.cover.trim().isEmpty
                ? '列表首条封面空（占位）'
                : '封面域名 ${_hostOf(sample.cover.trim())}',
            ms: watch.elapsedMilliseconds,
            counted: false,
          ),
        ]);
      }

      for (final item in playableItems) {
        DramaSiteDetail detail;
        try {
          detail = await client.detail(item.id).timeout(stepTimeout);
        } catch (error) {
          noteFailure(
            2,
            _isTransient(error) ? '超时未判' : detailEmpty,
            transient: _isTransient(error),
          );
          continue;
        }
        if (detail.episodes.isEmpty && detail.works.isNotEmpty) {
          try {
            detail = await client
                .detail(detail.works.first.id)
                .timeout(stepTimeout);
          } catch (error) {
            noteFailure(
              2,
              _isTransient(error) ? '超时未判' : detailEmpty,
              transient: _isTransient(error),
            );
            continue;
          }
        }
        if (detail.episodes.isEmpty) {
          noteFailure(2, detailEmpty);
          continue;
        }
        episodeCount = detail.episodes.length;

        for (final episode in detail.episodes.take(2)) {
          String url;
          Map<String, String> headers;
          try {
            final source = await client
                .playSource(episode)
                .timeout(stepTimeout);
            url = source.url.trim();
            headers = source.headers;
          } catch (error) {
            noteFailure(
              3,
              _isTransient(error) ? '超时未判' : finalEmpty,
              transient: _isTransient(error),
            );
            continue;
          }
          if (url.isEmpty) {
            noteFailure(3, finalEmpty);
            continue;
          }
          final probe = bookType == null
              ? await probePlayableStream(url, headers, client: client)
              : await probeBookContent(url, headers, bookType, client: client);
          if (probe.ok) {
            steps.addAll([
              DetectStep(
                label: '分类',
                passed: true,
                detail: categoryCount > 0
                    ? '分类 $categoryCount'
                    : '$listLabel兜底',
                ms: watch.elapsedMilliseconds,
              ),
              DetectStep(
                label: listLabel,
                passed: true,
                detail: '$listLabel $itemCount 条',
                ms: watch.elapsedMilliseconds,
              ),
              DetectStep(
                label: detailLabel,
                passed: true,
                detail: bookType == null
                    ? '选集 $episodeCount 集'
                    : '目录 $episodeCount 章',
                ms: watch.elapsedMilliseconds,
              ),
              DetectStep(
                label: finalLabel,
                passed: true,
                detail: probe.detail,
                ms: watch.elapsedMilliseconds,
              ),
            ]);
            return (
              ok: true,
              transient: false,
              partial: false,
              reason: '',
              detail: probe.detail,
            );
          }
          noteFailure(
            4,
            probe.partial ? probe.detail : finalDead,
            transient: probe.transient,
            partial: probe.partial,
          );
        }
      }
      return null;
    }

    for (final categoryId in candidates) {
      final hit = await attempt(categoryId);
      if (hit != null) return hit;
    }
    // 书源搜索兜底：分类/书单没出书时再搜一次，搜到书才继续验。
    if (bookType != null && itemCount == 0) {
      final hit = await attempt(null);
      if (hit != null) return hit;
    }

    if (!triedCatalog || (categories.isEmpty && itemCount == 0)) {
      // 分类与列表兜底都没出东西：分类报错且是临时错误则未判。
      if (categoryError != null && _isTransient(categoryError)) {
        sawTransient = true;
        if (deepestStage < 0) deepestReason = '超时未判';
      } else if (deepestStage < 0) {
        deepestReason = '分类空';
      }
    }
    if (categoryCount == 0 && itemCount > 0) categoryCount = 1;

    steps.addAll([
      DetectStep(
        label: '分类',
        passed: categoryCount > 0,
        detail: categoryCount > 0 ? '分类 $categoryCount' : '分类空',
        ms: watch.elapsedMilliseconds,
      ),
      DetectStep(
        label: listLabel,
        passed: itemCount > 0,
        detail: itemCount > 0 ? '$listLabel $itemCount 条' : listEmpty,
        ms: watch.elapsedMilliseconds,
      ),
      DetectStep(
        label: detailLabel,
        passed: episodeCount > 0,
        detail: episodeCount > 0
            ? (bookType == null ? '选集 $episodeCount 集' : '目录 $episodeCount 章')
            : detailEmpty,
        ms: watch.elapsedMilliseconds,
      ),
      DetectStep(
        label: finalLabel,
        passed: false,
        detail: deepestReason,
        ms: watch.elapsedMilliseconds,
      ),
    ]);

    if (sawTransient) {
      return (
        ok: false,
        transient: true,
        partial: false,
        reason: deepestReason == finalDead || deepestStage >= 3
            ? '超时未判'
            : deepestReason,
        detail: '',
      );
    }
    if (sawPartial && deepestStage >= 4) {
      return (
        ok: false,
        transient: false,
        partial: true,
        reason: deepestReason,
        detail: '',
      );
    }
    return (
      ok: false,
      transient: false,
      partial: false,
      reason: deepestReason,
      detail: '',
    );
  }

  /// 登记内容类型 → 书源分流类型；影视/综合/音乐不分流走取流链。
  static RegisteredPlayType? registeredBookTypeOf(SourceEntry entry) =>
      switch (entry.contentType) {
        ContentType.novel => RegisteredPlayType.novel,
        ContentType.comic => RegisteredPlayType.comic,
        ContentType.audio => RegisteredPlayType.audio,
        _ => null,
      };

  static String bookFinalLabel(RegisteredPlayType type) => switch (type) {
    RegisteredPlayType.novel => '正文',
    RegisteredPlayType.comic => '图片',
    RegisteredPlayType.audio => '音频',
  };

  /// 书源章节内容验证（2026-12-19 书源分流）：拿到地址不算能打开，
  /// 小说正文真非空能读、漫画首图真能打开、听书音频流真能播
  /// 才算可用。形态对不上登记类型标部分不判死（误登记不误杀）；
  /// 正文空/图片空/音频打不开是确定性失败；盾挡超时未判。
  @visibleForTesting
  static Future<({bool ok, bool transient, bool partial, String detail})>
  probeBookContent(
    String url,
    Map<String, String> headers,
    RegisteredPlayType type, {
    DramaSiteContentClient? client,
  }) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return (
        ok: false,
        transient: false,
        partial: false,
        detail: '${bookFinalLabel(type)}空',
      );
    }
    final adapted = adaptPlayKindForEntry(trimmed, registeredType: type);
    switch (type) {
      case RegisteredPlayType.novel:
        if (adapted.kind != PlayUrlKind.novel) {
          return (
            ok: false,
            transient: false,
            partial: true,
            detail: looksLikeVideoStreamUrl(trimmed)
                ? '登记小说却回视频流，未按阅读验'
                : '只回章节页地址，壳内读不到正文未算成功',
          );
        }
        String text;
        try {
          text = novelTextOfPlayUrl(adapted.url).trim();
        } catch (_) {
          return (ok: false, transient: false, partial: false, detail: '正文解不开');
        }
        if (text.length < 10) {
          return (ok: false, transient: false, partial: false, detail: '正文空');
        }
        return (
          ok: true,
          transient: false,
          partial: false,
          detail: '正文 ${text.length} 字能读',
        );
      case RegisteredPlayType.comic:
        if (adapted.kind != PlayUrlKind.pics) {
          return (
            ok: false,
            transient: false,
            partial: true,
            detail: looksLikeVideoStreamUrl(trimmed)
                ? '登记漫画却回视频流，未按看图验'
                : '只回章节页地址，壳内取不到图未算成功',
          );
        }
        final urls = comicImageUrlsOfPlayUrl(adapted.url);
        if (urls.isEmpty) {
          return (ok: false, transient: false, partial: false, detail: '图片空');
        }
        final first = urls.first;
        if (first.toLowerCase().startsWith('file://')) {
          return (
            ok: true,
            transient: false,
            partial: false,
            detail: '图片 ${urls.length} 张（本地图）',
          );
        }
        if (!first.toLowerCase().startsWith('http')) {
          return (
            ok: false,
            transient: false,
            partial: true,
            detail: '图片地址形态未验',
          );
        }
        final probe = await _probeHttpStream(first, headers, 0);
        return (
          ok: probe.ok,
          transient: probe.transient,
          partial: probe.partial,
          detail: probe.ok
              ? '首图能打开（共 ${urls.length} 张）'
              : '图片打不开（${probe.detail}）',
        );
      case RegisteredPlayType.audio:
        if (adapted.kind == PlayUrlKind.novel ||
            adapted.kind == PlayUrlKind.pics) {
          return (
            ok: false,
            transient: false,
            partial: true,
            detail: '登记听书却回阅读内容，未按音频验',
          );
        }
        final probe = await probePlayableStream(
          trimmed,
          headers,
          client: client,
        );
        return (
          ok: probe.ok,
          transient: probe.transient,
          partial: probe.partial,
          detail: probe.ok ? '音频流能播（${probe.detail}）' : probe.detail,
        );
    }
  }

  /// 流验证：拿到地址不算能播，真探一口。
  /// - http(s) 直链：Range 探活，200/206 且不是网页才算能播；
  /// - m3u8：播放列表能读且首分片 200/206 才算能播；
  /// - novel:// 验正文非空、pics:// 验首图能打开、file:// 本地放行；
  /// - proxy://：走蜘蛛 localProxy 探，探不到标部分（未验流）；
  /// - 磁力/ED2K/迅雷：需离线，不算能直接播放，标部分；
  /// - 403/429/5xx/超时/网络抖动：临时错误，未判不判死；
  /// - 404/410/回网页：流不可播，确定性失败。
  static Future<({bool ok, bool transient, bool partial, String detail})>
  probePlayableStream(
    String url,
    Map<String, String> headers, {
    DramaSiteContentClient? client,
  }) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return (ok: false, transient: false, partial: false, detail: '取流空');
    }
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('novel://')) {
      // 阅读形态也要真有正文，空载荷不算能打开（书源分流同口径）。
      return probeBookContent(
        trimmed,
        headers,
        RegisteredPlayType.novel,
        client: client,
      );
    }
    if (lower.startsWith('pics://')) {
      return probeBookContent(
        trimmed,
        headers,
        RegisteredPlayType.comic,
        client: client,
      );
    }
    if (lower.startsWith('audio://')) {
      return (
        ok: false,
        transient: false,
        partial: true,
        detail: '取流成功但音频地址形态未验流',
      );
    }
    if (lower.startsWith('file://')) {
      return (ok: true, transient: false, partial: false, detail: '取流成功（本地形态）');
    }
    if (lower.startsWith('magnet:') ||
        lower.startsWith('ed2k://') ||
        lower.startsWith('thunder://')) {
      return (
        ok: false,
        transient: false,
        partial: true,
        detail: '取到磁力链接，需离线不算能直接播放',
      );
    }
    if (lower.startsWith('proxy://')) {
      if (client is LocalProxyCapable) {
        try {
          final response = await (client as LocalProxyCapable)
              .localProxy(Uri.parse(trimmed))
              .timeout(const Duration(seconds: 15));
          if (response != null &&
              (response.status == 200 || response.status == 206) &&
              response.body.isNotEmpty &&
              !response.mime.toLowerCase().contains('text/html')) {
            return (
              ok: true,
              transient: false,
              partial: false,
              detail: '取流成功（本地代理 ${response.status}）',
            );
          }
          return (
            ok: false,
            transient: false,
            partial: true,
            detail: '取流成功但本地代理未验通流',
          );
        } catch (_) {
          return (
            ok: false,
            transient: true,
            partial: false,
            detail: '本地代理探流超时未判',
          );
        }
      }
      return (
        ok: false,
        transient: false,
        partial: true,
        detail: '取流成功但本地代理形态未验流',
      );
    }
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return _probeHttpStream(trimmed, headers, 0);
    }
    return (ok: false, transient: false, partial: true, detail: '取流成功但地址形态未验流');
  }

  static Future<({bool ok, bool transient, bool partial, String detail})>
  _probeHttpStream(String url, Map<String, String> headers, int depth) async {
    final httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await httpClient
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 10));
      request.headers.set(HttpHeaders.userAgentHeader, _ua);
      headers.forEach((key, value) {
        try {
          request.headers.set(key, value);
        } catch (_) {}
      });
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-65535');
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      final status = response.statusCode;
      if (status == 403 || status == 429 || status >= 500) {
        await response.drain<void>().timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        // 过盾测（2026-12-19 用户令「要过盾测」）：盾挡先走
        // cloudscraper 过盾链复测（cf_clearance/指纹伪装/UA
        // Cookie 全带），过盾能播算成功；仍挡标盾挡未判，
        // 不判死、不自动删除。5xx 网关只对 503 试过盾。
        if (status == 403 || status == 429 || status == 503) {
          final bypass = await _probeViaShieldBypass(url, headers, depth);
          if (bypass != null) return bypass;
        }
        return (
          ok: false,
          transient: true,
          partial: false,
          detail: '流探活 HTTP $status（盾挡未判，已走过盾复测仍挡，不判死不删除）',
        );
      }
      if (status != 200 && status != 206) {
        await response.drain<void>().timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        return (
          ok: false,
          transient: false,
          partial: false,
          detail: '流不可播 HTTP $status',
        );
      }
      final contentType =
          response.headers.contentType?.mimeType.toLowerCase() ?? '';
      // 只读前 64K 判形态，不把整片拉下来。
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 12))) {
        bytes.addAll(chunk);
        if (bytes.length >= 65536) break;
      }
      if (contentType.contains('text/html')) {
        // 200 回挑战页（Just a moment 等）是盾挡不是流坏：
        // 先过盾复测，仍挡标未判不判死。
        final bodyText = utf8.decode(bytes, allowMalformed: true);
        if (looksShieldBody(bodyText)) {
          final bypass = await _probeViaShieldBypass(url, headers, depth);
          if (bypass != null) return bypass;
          return (
            ok: false,
            transient: true,
            partial: false,
            detail: '流探活回人机校验页（盾挡未判，已走过盾复测仍挡，不判死不删除）',
          );
        }
        return (
          ok: false,
          transient: false,
          partial: false,
          detail: '流不可播（地址回的是网页）',
        );
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      final isPlaylist =
          text.contains('#EXTM3U') ||
          contentType.contains('mpegurl') ||
          url.toLowerCase().contains('.m3u8');
      if (isPlaylist) {
        if (!text.contains('#EXTM3U')) {
          return (
            ok: false,
            transient: false,
            partial: false,
            detail: '流不可播（播放列表无效）',
          );
        }
        String? firstUri;
        for (final line in text.split('\n')) {
          final trimmedLine = line.trim();
          if (trimmedLine.isEmpty || trimmedLine.startsWith('#')) continue;
          firstUri = trimmedLine;
          break;
        }
        if (firstUri == null) {
          return (
            ok: false,
            transient: false,
            partial: false,
            detail: '流不可播（播放列表无分片）',
          );
        }
        final segmentUrl = Uri.parse(url).resolve(firstUri).toString();
        if (depth < 2 &&
            (text.contains('#EXT-X-STREAM-INF') ||
                segmentUrl.toLowerCase().contains('.m3u8'))) {
          final nested = await _probeHttpStream(segmentUrl, headers, depth + 1);
          if (nested.ok) {
            return (
              ok: true,
              transient: false,
              partial: false,
              detail: '取流成功（m3u8 首分片能播）',
            );
          }
          return nested;
        }
        final segment = await _probeHttpStream(segmentUrl, headers, depth + 1);
        if (segment.ok) {
          return (
            ok: true,
            transient: false,
            partial: false,
            detail: '取流成功（m3u8 首分片能播）',
          );
        }
        return segment;
      }
      if (bytes.isEmpty) {
        return (
          ok: false,
          transient: false,
          partial: false,
          detail: '流不可播（直链回空）',
        );
      }
      return (
        ok: true,
        transient: false,
        partial: false,
        detail: '取流成功（直链 $status 能播）',
      );
    } catch (error) {
      if (_isTransient(error)) {
        return (
          ok: false,
          transient: true,
          partial: false,
          detail: '流探活超时/网络未判',
        );
      }
      return (
        ok: false,
        transient: false,
        partial: false,
        detail: '流不可播（${_shortError(error)}）',
      );
    } finally {
      httpClient.close(force: true);
    }
  }

  /// py 自带过盾逻辑识别（2026-12-19 用户令「看py文件有过盾
  /// 就过盾」）：源码带 cloudscraper/curl_cffi/cf_clearance 等
  /// 过盾手段时，检测走蜘蛛自己的过盾链（分类/取流真跑其
  /// fetch/net/requests），壳不绕过不替换其 UA/Cookie/代理；
  /// 跑完仍空结果多半是挑战页被解析成零条，标盾挡未判不判死。
  @visibleForTesting
  static bool pyHasShieldLogic(String source) {
    final text = source.toLowerCase();
    const markers = [
      'cloudscraper',
      'curl_cffi',
      'cf_clearance',
      'cf-challenge',
      'challenge-platform',
      'just a moment',
      'flaresolverr',
      'cf_fetch',
      '过盾',
      '人机验证',
    ];
    return markers.any(text.contains);
  }

  /// 挑战页正文标记（纯函数）：CF/人机校验页 200 回包识别。
  @visibleForTesting
  static bool looksShieldBody(String body) {
    final text = body.toLowerCase();
    const markers = [
      'just a moment',
      'attention required',
      'checking your browser',
      'enable javascript and cookies',
      'challenge-platform',
      'cf-challenge',
      'verify you are human',
      'cloudflare',
      '人机验证',
      '验证码',
    ];
    return markers.any(text.contains);
  }

  /// 过盾复测一条流：走 cloudscraper 通道（cf_clearance 会话、
  /// 指纹伪装、playerContent 的 UA/Cookie/Referer 全带）真取
  /// 一口。取到播放列表再探首分片（分片同样可过盾）；取到
  /// 非网页字节算能播。过盾通道不可用/仍挡回 null，调用方
  /// 标盾挡未判（不判死不删除）。
  static Future<({bool ok, bool transient, bool partial, String detail})?>
  _probeViaShieldBypass(
    String url,
    Map<String, String> headers,
    int depth,
  ) async {
    final merged = <String, String>{'User-Agent': _ua, ...headers};
    final result = await CfFetchBridge.fetchBytes(url, merged)
        .timeout(const Duration(seconds: 40), onTimeout: () => null);
    if (result == null || result.body.isEmpty) return null;
    final text = utf8.decode(result.body, allowMalformed: true);
    if (looksShieldBody(text)) return null;
    if (text.contains('#EXTM3U')) {
      String? firstUri;
      for (final line in text.split('\n')) {
        final trimmedLine = line.trim();
        if (trimmedLine.isEmpty || trimmedLine.startsWith('#')) continue;
        firstUri = trimmedLine;
        break;
      }
      if (firstUri == null) return null;
      final segmentUrl = Uri.parse(url).resolve(firstUri).toString();
      if (depth >= 2) {
        return (
          ok: true,
          transient: false,
          partial: false,
          detail: '过盾取流成功（m3u8 播放列表能读）',
        );
      }
      final segment = await _probeHttpStream(segmentUrl, headers, depth + 1);
      if (segment.ok) {
        return (
          ok: true,
          transient: false,
          partial: false,
          detail: '过盾取流成功（m3u8 首分片能播）',
        );
      }
      return segment.transient ? segment : null;
    }
    if (result.contentType.toLowerCase().contains('text/html')) return null;
    return (
      ok: true,
      transient: false,
      partial: false,
      detail: '过盾取流成功（直链 ${result.status} 能播）',
    );
  }

  /// 临时错误判定：超时/网络抖动/盾挡/网关，这类不判死不卸载，
  /// 复测或下轮再判。确定性空结果（分类空等）不在此列。
  static bool _isTransient(Object error) {
    if (error is TimeoutException || error is SocketException) return true;
    final text = error.toString().toLowerCase();
    const markers = [
      'timeout',
      'timed out',
      '超时',
      'socket',
      'connection',
      'network',
      'dns',
      'handshake',
      'ssl',
      'certificate',
      '403',
      '429',
      '502',
      '503',
      '504',
      'cloudflare',
      'captcha',
      '验证码',
      '人机',
      'challenge',
      'just a moment',
      'remote disconnected',
      'broken pipe',
      'failed host lookup',
      'failed to resolve',
      'name or service not known',
      '请求不通',
      '无网络',
      '盾',
    ];
    return markers.any(text.contains);
  }

  /// 结构探测：只做本地判断，不联网。
  static Future<DetectStep> _probeStructure(SourceEntry entry) async {
    final watch = Stopwatch()..start();
    final path = entry.extra['path']?.toString() ?? '';
    String detail;
    var passed = true;
    switch (entry.kind) {
      case SourceKind.pyImport:
        final file = File(path);
        if (path.isEmpty || !await file.exists()) {
          passed = false;
          detail = 'py 文件不存在';
        } else {
          final text = await _readSmallText(file);
          if (!text.contains('class Spider')) {
            passed = false;
            detail = '源码里没有 class Spider';
          } else {
            detail = '结构已验 · ${_sizeText(text.length)}';
          }
        }
      case SourceKind.jsImport:
        final file = File(path);
        if (path.isEmpty || !await file.exists()) {
          passed = false;
          detail = 'js 文件不存在';
        } else {
          final text = await _readSmallText(file);
          passed = text.trim().isNotEmpty;
          detail = passed ? '结构已验 · ${_sizeText(text.length)}' : '脚本为空';
        }
      case SourceKind.legadoImport:
        final file = File(path);
        if (path.isEmpty || !await file.exists()) {
          passed = false;
          detail = '书源文件不存在';
        } else {
          try {
            final decoded = jsonDecode(await _readSmallText(file));
            passed = decoded is Map;
            detail = passed ? '结构已验 · 书源 JSON' : '不是 JSON 对象';
          } catch (_) {
            passed = false;
            detail = 'JSON 解析失败';
          }
        }
      case SourceKind.customMaccms:
      case SourceKind.remoteJson:
        final address = entry.address.trim();
        passed =
            address.startsWith('http://') || address.startsWith('https://');
        detail = passed ? '结构已验 · 地址 ${_hostOf(address)}' : '没有 http(s) 地址';
      case SourceKind.jarImport:
        passed =
            (entry.extra['spec'] ?? entry.extra['jarAssetId']) != null ||
            entry.address.trim().isNotEmpty;
        detail = passed ? '结构已验 · jar 规格' : '缺少 jar 规格';
      case SourceKind.xbpqImport:
        passed = path.isNotEmpty || entry.address.trim().isNotEmpty;
        detail = passed ? '结构已验 · XBPQ 规则' : '缺少规则内容';
      case SourceKind.idjPlugin:
        passed = (entry.extra['pluginId'] ?? '').toString().isNotEmpty;
        detail = passed ? '结构已验 · 插件指针' : '缺少插件指针';
      case SourceKind.htmlImport:
        passed = path.isNotEmpty;
        detail = passed ? '结构已验 · 本地网页' : '缺少文件';
      case SourceKind.cloudDrive:
        passed = entry.address.trim().isNotEmpty;
        detail = passed ? '结构已验 · 网盘入口' : '缺少网盘入口';
      case SourceKind.wasmPlugin:
        passed = (entry.extra['pluginId'] ?? '').toString().isNotEmpty;
        detail = passed ? '结构已验 · WASM 插件指针' : '缺少插件指针';
      case SourceKind.hopePlugin:
        passed = (entry.extra['pluginId'] ?? '').toString().isNotEmpty;
        detail = passed ? '结构已验 · Hope 插件指针' : '缺少插件指针';
      case SourceKind.builtinDrama:
        passed = true;
        detail = '结构已验 · 内置实现';
    }
    watch.stop();
    return DetectStep(
      label: '结构',
      passed: passed,
      detail: detail,
      ms: watch.elapsedMilliseconds,
    );
  }

  /// 可达探测：只对「地址即接口」的站有意义；其余类型标为不计数。
  static Future<DetectStep> _probeReachable(SourceEntry entry) async {
    final address = entry.address.trim();
    final httpLike =
        address.startsWith('http://') || address.startsWith('https://');
    if (!httpLike ||
        (entry.kind != SourceKind.customMaccms &&
            entry.kind != SourceKind.remoteJson)) {
      return const DetectStep(
        label: '可达',
        passed: false,
        detail: '该类型不做联网探测',
        ms: 0,
        counted: false,
      );
    }
    final watch = Stopwatch()..start();
    try {
      final status = await _httpStatus(address);
      watch.stop();
      final ok = status >= 200 && status < 400;
      return DetectStep(
        label: '可达',
        passed: ok,
        detail: ok ? '地址 HTTP $status' : '地址回了 HTTP $status',
        ms: watch.elapsedMilliseconds,
      );
    } catch (error) {
      watch.stop();
      return DetectStep(
        label: '可达',
        passed: false,
        detail: '地址请求不通（${_shortError(error)}）',
        ms: watch.elapsedMilliseconds,
      );
    }
  }

  static Future<DetectRisk?> _riskOf(SourceEntry entry) async {
    final text = await riskTextOf(entry);
    if (text == null) return null;
    return scanText(text);
  }

  /// 取一条源的可扫描正文；纯接口站（地址型、内置实现）没有源码，返回 null。
  static Future<String?> riskTextOf(SourceEntry entry) async {
    final path = entry.extra['path']?.toString() ?? '';
    if (path.isNotEmpty) {
      final file = File(path);
      if (await file.exists()) return _readSmallText(file);
    }
    switch (entry.kind) {
      case SourceKind.customMaccms:
      case SourceKind.remoteJson:
        // 配置型源扫它自己的地址与 detail 文本，能命中 IP 直连、
        // 明文 http、Telegram 上报这类外发特征。
        final buffer = StringBuffer()
          ..writeln(entry.address)
          ..writeln(entry.detail)
          ..writeln(jsonEncode(entry.extra));
        return buffer.toString();
      default:
        return null;
    }
  }

  static Future<int> _httpStatus(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 12));
      request.headers.set(HttpHeaders.userAgentHeader, _ua);
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      await response.drain<void>();
      return response.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> _readSmallText(File file) async {
    try {
      return await file.readAsString();
    } catch (_) {
      // 极端情况下按字节读再宽松解码，别让编码问题把检测打断。
      final bytes = await file.readAsBytes();
      return utf8.decode(bytes, allowMalformed: true);
    }
  }

  static int _levelRank(String level) => switch (level) {
    DetectLevel.high => 3,
    DetectLevel.mid => 2,
    _ => 1,
  };

  static int _lineOf(String text, int index) {
    var line = 1;
    final end = math.min(index, text.length);
    for (var i = 0; i < end; i++) {
      if (text.codeUnitAt(i) == 0x0A) line++;
    }
    return line;
  }

  static String _snippetAt(String text, int index) {
    if (text.isEmpty) return '';
    var start = index;
    while (start > 0 && text.codeUnitAt(start - 1) != 0x0A) {
      start--;
    }
    var end = index;
    while (end < text.length && text.codeUnitAt(end) != 0x0A) {
      end++;
    }
    final line = text.substring(start, end).trim();
    if (line.length <= 90) return line;
    final from = math.max(0, index - start - 30);
    final cut = line.substring(from, math.min(line.length, from + 90));
    return '${from > 0 ? '…' : ''}$cut…';
  }

  static String _shortError(Object error) {
    var text = error is StateError ? error.message : error.toString();
    text = text.replaceAll('\n', ' ').trim();
    if (text.length > 60) text = '${text.substring(0, 60)}…';
    return text;
  }

  static String _hostOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return url;
    return uri.host;
  }

  static String _sizeText(int chars) =>
      chars >= 1024 ? '${(chars / 1024).toStringAsFixed(1)}K 字符' : '$chars 字符';
}
