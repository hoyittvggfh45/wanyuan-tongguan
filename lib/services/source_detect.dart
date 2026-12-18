import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;


import 'drama_site_content.dart';
import '../security/hardening.dart';
import 'source_registry.dart';

/// 源检测：把「源检测」那套 101 条风险规则与四步有效性链搬进壳里，
/// 对着**本站已登记的源**跑，而不是扫全盘 py 文件。
///
/// 口径对齐原工具（v0.1.35）：
/// - 风险分：每条规则只记第一次命中，分数累加，封顶 100；
///   >=80 高危、>=30 中危、其余低危。
/// - 有效性：结构 → 可达 → 取样 → 播放，四步里能测的步数全过 = 可用；
///   通过步数 >=2 = 部分；<2 = 失效；一步都测不了 = 无法判定。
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

  String get band =>
      score >= 80 ? DetectLevel.high : (score >= 30 ? DetectLevel.mid : DetectLevel.low);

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

  bool get counted => total > 0;

  Map<String, dynamic> toJson() => {
    'id': siteId,
    'name': name,
    'kind': kindLabel,
    'state': state.name,
    'stateLabel': state.label,
    'passed': passed,
    'total': total,
    'detail': detail,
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

  /// 对一条已登记源做检测。
  ///
  /// [deep] 打开发布时的取样与取流两步（更准也更慢）；
  /// [withRisk] 读源码跑 101 条规则；[keyword] 深度模式下的搜索关键词。
  static Future<DetectOutcome> detect(
    SourceEntry entry, {
    bool deep = true,
    bool withRisk = true,
    bool verifyPlay = false,
    String keyword = '爱',
  }) async {
    final watch = Stopwatch()..start();
    final steps = <DetectStep>[];

    // ① 结构：文件在不在、地址像不像地址、JSON 能不能解开。
    final structure = await _probeStructure(entry);
    steps.add(structure);
    if (!structure.passed) {
      watch.stop();
      return DetectOutcome(
        siteId: entry.id,
        name: entry.name,
        kindLabel: entry.kind.label,
        state: DetectState.dead,
        passed: 0,
        total: 1,
        detail: structure.detail,
        ms: watch.elapsedMilliseconds,
        steps: steps,
        risk: withRisk ? await _riskOf(entry) : null,
      );
    }

    // ② 可达：接口站先看地址回不回话（源码类的可达由后面的真跑覆盖）。
    final reachable = await _probeReachable(entry);
    steps.add(reachable);

    // ③ 取样：真跑一次内容接口，能拿到分类或条目才算通。
    var sampleItems = 0;
    var clientUsable = false;
    final sampleWatch = Stopwatch()..start();
    DramaSiteContentClient? client;
    try {
      client = await SourceRegistry.instance
          .clientFor(entry.id)
          .timeout(const Duration(seconds: 90));
      if (client == null) {
        steps.add(
          DetectStep(
            label: '取样',
            passed: false,
            detail: '站源当前不可用（客户端建不出来）',
            ms: sampleWatch.elapsedMilliseconds,
          ),
        );
      } else {
        clientUsable = true;
        var categories = 0;
        String categoryError = '';
        try {
          final list = await client.categories().timeout(
            const Duration(seconds: 60),
          );
          categories = list.length;
        } catch (error) {
          categoryError = _shortError(error);
        }
        var searched = 0;
        if (deep) {
          try {
            searched = (await client
                    .search(keyword)
                    .timeout(const Duration(seconds: 60)))
                .length;
          } catch (_) {}
        }
        sampleItems = categories > 0 ? categories : searched;
        final passed = categories > 0 || (!deep && clientUsable);
        final bits = <String>[
          if (categories > 0) '分类 $categories',
          if (searched > 0) '搜索 $searched',
          if (categories == 0 && categoryError.isNotEmpty) categoryError,
          if (categories == 0 && searched == 0 && categoryError.isEmpty)
            deep ? '分类与搜索都没出数据' : '分类没出数据',
        ];
        steps.add(
          DetectStep(
            label: '取样',
            passed: passed,
            detail: bits.join(' · '),
            ms: sampleWatch.elapsedMilliseconds,
          ),
        );
      }
    } catch (error) {
      steps.add(
        DetectStep(
          label: '取样',
          passed: false,
          detail: _shortError(error),
          ms: sampleWatch.elapsedMilliseconds,
        ),
      );
    }

    // ④ 播放（可选）：真取一条播放地址，能出地址才算这一步过。
    if (verifyPlay && client != null) {
      final playWatch = Stopwatch()..start();
      try {
        final page = await client
            .catalog('all', 1)
            .timeout(const Duration(seconds: 60));
        if (page.items.isEmpty) {
          steps.add(
            DetectStep(
              label: '播放',
              passed: false,
              detail: '列表空，没有可试的片子',
              ms: playWatch.elapsedMilliseconds,
            ),
          );
        } else {
          final detail = await client
              .detail(page.items.first.id)
              .timeout(const Duration(seconds: 60));
          if (detail.episodes.isEmpty) {
            steps.add(
              DetectStep(
                label: '播放',
                passed: false,
                detail: '详情没有选集',
                ms: playWatch.elapsedMilliseconds,
              ),
            );
          } else {
            final source = await client
                .playSource(detail.episodes.first)
                .timeout(const Duration(seconds: 60));
            steps.add(
              DetectStep(
                label: '播放',
                passed: source.url.isNotEmpty,
                detail: source.url.isEmpty
                    ? '取到空地址'
                    : '已取到播放地址（${source.url.length} 字符）',
                ms: playWatch.elapsedMilliseconds,
              ),
            );
          }
        }
      } catch (error) {
        steps.add(
          DetectStep(
            label: '播放',
            passed: false,
            detail: _shortError(error),
            ms: playWatch.elapsedMilliseconds,
          ),
        );
      }
    }

    final counted = steps.where((s) => s.counted).toList();
    final passed = counted.where((s) => s.passed).length;
    final total = counted.length;
    final DetectState state;
    if (total == 0) {
      state = DetectState.none;
    } else if (passed == total) {
      state = DetectState.ok;
    } else if (passed >= 2) {
      state = DetectState.part;
    } else {
      state = DetectState.dead;
    }

    watch.stop();
    final risk = withRisk ? await _riskOf(entry) : null;

    return DetectOutcome(
      siteId: entry.id,
      name: entry.name,
      kindLabel: entry.kind.label,
      state: state,
      passed: passed,
      total: total,
      detail: _summary(steps, passed, total, sampleItems),
      ms: watch.elapsedMilliseconds,
      steps: steps,
      risk: risk,
    );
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
        passed = address.startsWith('http://') || address.startsWith('https://');
        detail = passed ? '结构已验 · 地址 ${_hostOf(address)}' : '没有 http(s) 地址';
      case SourceKind.jarImport:
        passed = (entry.extra['spec'] ?? entry.extra['jarAssetId']) != null ||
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
    final httpLike = address.startsWith('http://') || address.startsWith('https://');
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
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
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

  static String _summary(
    List<DetectStep> steps,
    int passed,
    int total,
    int sampleItems,
  ) {
    if (total == 0) return '该格式无从验证';
    final bits = <String>['$passed/$total 通过'];
    for (final step in steps) {
      if (!step.counted || !step.passed) continue;
      bits.add(switch (step.label) {
        '结构' => '结构已验',
        '可达' => '接口已验',
        '取样' => sampleItems > 0 ? '出 $sampleItems 项' : '接口已验',
        '播放' => '已取到地址',
        _ => '${step.label}已验',
      });
    }
    return bits.join(' · ');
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
