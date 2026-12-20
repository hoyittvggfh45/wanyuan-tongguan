import 'dart:convert';

import 'package:http/http.dart' as http;

import 'source_registry.dart';

/// 书源仓库（YCK 源仓库）第一页一键导入（用户 2026-12-15 令：
/// 「去书源仓库导入第一页所有书源导入进来」）。
///
/// 仓库的阅读书源列表第一页（/yuedu/shuyuan/index.html，每页约
/// 100 条）逐条对应一个单源 JSON（/yuedu/shuyuan/json/id/编号.json）。
/// 本服务拉第一页、按页内顺序取全部条目 id、逐条拉 JSON，校验后
/// 一次性走注册表 [SourceRegistry.addLegadoImport] 导入；已导入的
/// （同名同址）与批内重复自动跳过，重复点不会越导越多。单条拉取
/// 失败只跳过该条并计数，不拖死整批。
///
/// 域名常换（发布页 yckceo.vip），候选按现行域名 → 旧域名顺序试，
/// 列表页哪家先给出像样的第一页（条目数足够）就用哪家拉 JSON，
/// 单条失败再换其余候选补拉。

const List<String> kYckBookSourceBases = <String>[
  'https://www.yck2026.fun',
  'https://www.yckceo.com',
  'http://www.yckceo.com',
];

const String _kUserAgent =
    'Mozilla/5.0 (Linux; Android 12; Pixel 6) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

class YckFirstPageImportResult {
  const YckFirstPageImportResult({
    required this.baseUrl,
    required this.listed,
    required this.imported,
    required this.skippedExisting,
    required this.skippedInvalid,
    required this.failed,
    this.skippedDead = 0,
    this.importedByType = const {},
  });

  /// 实际命中的仓库基址。
  final String baseUrl;

  /// 第一页列出的条目数。
  final int listed;

  /// 本次新导入的书源数。
  final int imported;

  /// 已导入过（同名同址）跳过的条数。
  final int skippedExisting;

  /// JSON 无效/缺名缺址/明确未成年指向跳过的条数。
  final int skippedInvalid;

  /// 拉取失败（网络/HTTP）的条数。
  final int failed;

  /// 站点域名已失效（DNS 解析不了）跳过的条数：导进来也打不开，
  /// 第一页里这类死源不少（用户截图爱看书吧即此），不占站表。
  final int skippedDead;

  /// 本次新导入按页签分流的计数（小说/漫画/听书/影视），
  /// 用户 2026-12-20 令导入自动匹配页签，导完明示各区几个。
  final Map<String, int> importedByType;

  String get summary =>
      '书源仓库第一页 $listed 条：新导入 $imported 个'
      '${importedByType.isEmpty ? '' : '（${importedByType.entries.map((e) => '${e.key}${e.value}').join('、')}）'}'
      '${skippedExisting > 0 ? '，已导入跳过 $skippedExisting 个' : ''}'
      '${skippedInvalid > 0 ? '，无效跳过 $skippedInvalid 个' : ''}'
      '${skippedDead > 0 ? '，域名失效跳过 $skippedDead 个' : ''}'
      '${failed > 0 ? '，拉取失败 $failed 个（可再点一次补）' : ''}';
}

class YckBookSourceImporter {
  YckBookSourceImporter({http.Client? client, List<String>? bases})
    : _client = client ?? http.Client(),
      _bases = bases ?? kYckBookSourceBases;

  final http.Client _client;
  final List<String> _bases;

  /// 从第一页 HTML 里按出现顺序提取条目 id（去重保序）。
  /// 列表页条目链接形如 /yuedu/shuyuan/content/id/8138.html，
  /// 个别版式直接给 /yuedu/shuyuan/json/id/8138.json，两形都认。
  static List<String> parseFirstPageIds(String html) {
    final ids = <String>[];
    final seen = <String>{};
    final pattern = RegExp(
      r'shuyuan/(?:content|json)/id/(\d+)(?:\.html|\.json)?',
    );
    for (final match in pattern.allMatches(html)) {
      final id = match.group(1)!;
      if (seen.add(id)) ids.add(id);
    }
    // 第一页约 100 条；封顶防版式异常时把整站链接都吞进来。
    return ids.length > 200 ? ids.sublist(0, 200) : ids;
  }

  /// 明确未成年指向的源不导入（与短剧区整站摘除同口径）。
  static bool isBlockedSource(Map<String, dynamic> raw) {
    final text =
        '${raw['bookSourceName'] ?? ''} ${raw['bookSourceGroup'] ?? ''} '
                '${raw['bookSourceUrl'] ?? ''}'
            .toLowerCase();
    const blocked = <String>[
      '未成年',
      '幼女',
      '幼童',
      '萝莉',
      'loli',
      'childporn',
      'child porn',
    ];
    return blocked.any(text.contains);
  }

  static String _dedupeKey(String name, String url) =>
      '${name.trim()}|${url.trim().replaceFirst(RegExp(r'/+$'), '')}';

  Future<YckFirstPageImportResult> importFirstPage({
    required SourceRegistry registry,
    void Function(int done, int total)? onProgress,
  }) async {
    final (base, ids) = await _fetchFirstPageIds();
    if (ids.isEmpty) {
      throw StateError('书源仓库第一页没解析到书源条目，稍后再试');
    }

    await registry.load();
    final existing = <String>{
      for (final entry in registry.custom)
        if (entry.kind == SourceKind.legadoImport)
          _dedupeKey(entry.name, entry.address),
    };

    final raws = <Map<String, dynamic>>[];
    var skippedExisting = 0;
    var skippedInvalid = 0;
    var failed = 0;
    var done = 0;

    // 限并发拉 JSON（6 路），结果按第一页顺序收，进度逐条报。
    const concurrency = 6;
    for (var start = 0; start < ids.length; start += concurrency) {
      final chunk = ids.sublist(
        start,
        start + concurrency > ids.length ? ids.length : start + concurrency,
      );
      final results = await Future.wait([
        for (final id in chunk) _fetchSourceJson(base, id),
      ]);
      for (final result in results) {
        done++;
        onProgress?.call(done, ids.length);
        if (result == null) {
          failed++;
          continue;
        }
        for (final raw in result) {
          final name = '${raw['bookSourceName'] ?? ''}'.trim();
          final url = '${raw['bookSourceUrl'] ?? ''}'.trim();
          final hasEntry =
              '${raw['exploreUrl'] ?? ''}'.trim().isNotEmpty ||
              '${raw['searchUrl'] ?? ''}'.trim().isNotEmpty;
          if (name.isEmpty ||
              url.isEmpty ||
              !hasEntry ||
              raw['enabled'] == false ||
              isBlockedSource(raw)) {
            skippedInvalid++;
            continue;
          }
          if (!existing.add(_dedupeKey(name, url))) {
            skippedExisting++;
            continue;
          }
          raws.add(raw);
        }
      }
    }

    // 域名探活：只判 DNS 解析不了的死源（换 www/裸域都解析不了
    // 才算死），HTTP 403/404/超时都算活（站点在、只是拦或慢），
    // 不误杀。死源导进来点开就是「域名无法解析」，不占站表。
    var skippedDead = 0;
    final aliveRaws = <Map<String, dynamic>>[];
    const probeConcurrency = 10;
    for (var start = 0; start < raws.length; start += probeConcurrency) {
      final chunk = raws.sublist(
        start,
        start + probeConcurrency > raws.length
            ? raws.length
            : start + probeConcurrency,
      );
      final verdicts = await Future.wait([
        for (final raw in chunk) _isDomainDead('${raw['bookSourceUrl']}'),
      ]);
      for (var i = 0; i < chunk.length; i++) {
        if (verdicts[i]) {
          skippedDead++;
        } else {
          aliveRaws.add(chunk[i]);
        }
      }
    }
    raws
      ..clear()
      ..addAll(aliveRaws);

    var imported = 0;
    final importedByType = <String, int>{};
    if (raws.isNotEmpty) {
      // 批量导入不逐条触发分类提取（100 路齐发会拖死导入），
      // 分类在打开该源时现场提取，与现有懒提取口径一致。
      // 分流在 addLegadoImport 内按类型判据归页签，这里只计数。
      final entries = await registry.addLegadoImport(
        jsonEncode(raws),
        extractCategories: false,
      );
      imported = entries.length;
      for (final entry in entries) {
        final label = entry.contentType.label;
        importedByType[label] = (importedByType[label] ?? 0) + 1;
      }
    }

    return YckFirstPageImportResult(
      baseUrl: base,
      listed: ids.length,
      imported: imported,
      skippedExisting: skippedExisting,
      skippedInvalid: skippedInvalid,
      failed: failed,
      skippedDead: skippedDead,
      importedByType: importedByType,
    );
  }

  /// 域名是否已死：原形与 www/裸域互换形都 DNS 解析失败才算死；
  /// 拿到任何 HTTP 响应、超时、其它网络错误都算活，不误杀慢站。
  Future<bool> _isDomainDead(String rawUrl) async {
    final cleaned = rawUrl.trim().split('##').first.trim();
    final uri = Uri.tryParse(
      cleaned.startsWith('http') ? cleaned : 'https://$cleaned',
    );
    if (uri == null || uri.host.isEmpty) return true;
    final hosts = <String>{
      uri.host,
      uri.host.startsWith('www.') ? uri.host.substring(4) : 'www.${uri.host}',
    };
    for (final host in hosts) {
      try {
        await _client
            .get(
              uri.replace(host: host, path: '/'),
              headers: const {'User-Agent': _kUserAgent},
            )
            .timeout(const Duration(seconds: 6));
        return false;
      } catch (e) {
        final text = '$e';
        final dnsDead =
            text.contains('Failed host lookup') ||
            text.contains('No address associated');
        if (!dnsDead) return false;
      }
    }
    return true;
  }

  /// 逐个候选域名拉第一页：条目数够（>=20）即命中；都不够时
  /// 取条目最多的一家（可能仓库改版每页变少），全失败才抛错。
  Future<(String, List<String>)> _fetchFirstPageIds() async {
    Object? lastError;
    (String, List<String>)? best;
    for (final base in _bases) {
      try {
        final resp = await _client
            .get(
              Uri.parse('$base/yuedu/shuyuan/index.html'),
              headers: const {'User-Agent': _kUserAgent},
            )
            .timeout(const Duration(seconds: 15));
        if (resp.statusCode != 200) {
          lastError = StateError('HTTP ${resp.statusCode}');
          continue;
        }
        final ids = parseFirstPageIds(
          utf8.decode(resp.bodyBytes, allowMalformed: true),
        );
        if (ids.length >= 20) return (base, ids);
        if (ids.isNotEmpty && (best == null || ids.length > best.$2.length)) {
          best = (base, ids);
        }
      } catch (e) {
        lastError = e;
      }
    }
    if (best != null) return best;
    throw StateError('拉取书源仓库第一页失败：${lastError ?? '无可用域名'}');
  }

  /// 拉单条书源 JSON：先命中域名，失败换其余候选；.json 后缀
  /// 404 时再试无后缀形。返回 null 表示这条拉不到（计数跳过）。
  Future<List<Map<String, dynamic>>?> _fetchSourceJson(
    String primaryBase,
    String id,
  ) async {
    final bases = <String>[
      primaryBase,
      for (final base in _bases)
        if (base != primaryBase) base,
    ];
    for (final base in bases) {
      for (final suffix in const ['.json', '']) {
        try {
          final resp = await _client
              .get(
                Uri.parse('$base/yuedu/shuyuan/json/id/$id$suffix'),
                headers: const {'User-Agent': _kUserAgent},
              )
              .timeout(const Duration(seconds: 15));
          if (resp.statusCode != 200) continue;
          final decoded = jsonDecode(
            utf8.decode(resp.bodyBytes, allowMalformed: true),
          );
          if (decoded is Map<String, dynamic>) return [decoded];
          if (decoded is List) {
            return [
              for (final item in decoded)
                if (item is Map<String, dynamic>) item,
            ];
          }
          return const [];
        } catch (_) {
          // 换后缀/换域名继续试，全失败回 null。
        }
      }
    }
    return null;
  }
}
