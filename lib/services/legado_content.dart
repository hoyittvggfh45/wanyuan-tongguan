import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import 'drama_playback.dart';
import 'drama_site_content.dart';
import 'gbk_codec.dart';
import 'drama_sites.dart';
import 'js_bridge.dart';
import 'xbpq_content.dart';

Map<String, String> _stringRuleMap(dynamic raw) {
  final result = <String, String>{};
  if (raw is Map) {
    for (final entry in raw.entries) {
      if (entry.value is String) {
        result['${entry.key}'] = entry.value as String;
      }
    }
  }
  return result;
}

/// bookSourceUrl 尾巴的 `##备注` 是 Legado 的注释写法，不是网址
/// 的一部分；原样当基址拼相对地址会拼出带 ## 的坏链整站打不开。
String legadoStripUrlComment(String raw) {
  final text = raw.trim();
  final cut = text.indexOf('##');
  return cut > 0 ? text.substring(0, cut).trim() : text;
}

class LegadoSource {
  LegadoSource(Map<String, dynamic> json)
    : name = '${json['bookSourceName'] ?? ''}',
      url = legadoStripUrlComment('${json['bookSourceUrl'] ?? ''}'),
      sourceType = int.tryParse('${json['bookSourceType'] ?? 0}') ?? 0,
      group = '${json['bookSourceGroup'] ?? ''}',
      searchUrl = '${json['searchUrl'] ?? ''}',
      exploreUrl = '${json['exploreUrl'] ?? ''}',
      header = '${json['header'] ?? ''}',
      jsLib = '${json['jsLib'] ?? ''}',
      enabled = json['enabled'] != false,
      enabledExplore = json['enabledExplore'] != false,
      ruleSearch = _stringRuleMap(json['ruleSearch']),
      ruleBookInfo = _stringRuleMap(json['ruleBookInfo']),
      ruleToc = _stringRuleMap(json['ruleToc']),
      ruleContent = _stringRuleMap(json['ruleContent']),
      ruleExplore = _stringRuleMap(json['ruleExplore']);

  final String name;
  final String url;
  final int sourceType;
  final String group;
  final String searchUrl;
  final String exploreUrl;
  final String header;
  final String jsLib;

  /// 源开关：enabled=false 的源在阅读里是停用态，导入时跳过。
  final bool enabled;

  /// 发现开关：enabledExplore=false 时 exploreUrl 只是留档，
  /// 阅读里不进发现页；照旧画分类点进去必失败，须按纯搜索源走。
  final bool enabledExplore;
  final Map<String, String> ruleSearch;
  final Map<String, String> ruleBookInfo;
  final Map<String, String> ruleToc;
  final Map<String, String> ruleContent;
  final Map<String, String> ruleExplore;

  List<({String id, String title, String url})> get exploreEntries =>
      parseLegadoExploreEntries(exploreUrl);
}

/// 解析 Legado 发现页地址（exploreUrl）的全格式：
/// - JSON 数组 `[{"title":"玄幻","url":"/xh"}]`
/// - `分类名::地址` 多条以 `&&` 或换行分隔（黄果短剧等站的
///   静态写法，如 `AI成人短剧::https://…/ai-duanju/{{page}}/&&…`；
///   旧实现只认 JSON 数组与单地址，整串被当网址 Uri.parse，
///   报 Illegal scheme character，分类也只剩「全部」）
/// - JS 规则：原样留一条，catalog 里求值后再解析返回值
/// - 单个纯地址：一条「全部」
List<({String id, String title, String url})> parseLegadoExploreEntries(
  String rawInput,
) {
  final raw = rawInput.trim();
  if (raw.isEmpty) return const [];
  if (_isJsRule(raw)) return [(id: 'all', title: '全部', url: raw)];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return _dedupeExploreIds([
        for (final entry in decoded)
          if (entry is Map && '${entry['url'] ?? ''}'.trim().isNotEmpty)
            (
              id: '${entry['title'] ?? entry['url'] ?? ''}',
              title: '${entry['title'] ?? ''}',
              url: '${entry['url'] ?? ''}'.trim(),
            ),
      ]);
    }
  } catch (_) {}
  final segments = raw
      .split(RegExp(r'&&|\r?\n'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();
  final titled = <({String id, String title, String url})>[];
  for (final segment in segments) {
    final cut = segment.indexOf('::');
    if (cut <= 0) continue;
    final title = segment.substring(0, cut).trim();
    final url = segment.substring(cut + 2).trim();
    if (title.isEmpty || url.isEmpty) continue;
    // 地址段须像地址（绝对/相对路径/模板），否则不是分类写法，
    // 别把正文里的 :: 误拆。
    if (url.contains(RegExp(r'\s')) ||
        (!url.startsWith('http') &&
            !url.startsWith('/') &&
            !url.startsWith('{{') &&
            !url.contains('/'))) {
      continue;
    }
    titled.add((id: title, title: title, url: url));
  }
  // 有分类行就用分类行：无 `::` 的段是分组标题（如「分 类」），
  // 跳过不整串回退成坏网址。
  if (titled.isNotEmpty) {
    return _dedupeExploreIds(titled);
  }
  return [(id: 'all', title: '全部', url: raw)];
}

/// 同名分类 id 撞车时加序号后缀，catalog 按 id 还能选对条；
/// 标题保持原样显示。
List<({String id, String title, String url})> _dedupeExploreIds(
  List<({String id, String title, String url})> entries,
) {
  final seen = <String, int>{};
  return [
    for (final entry in entries)
      if ((seen[entry.id] = (seen[entry.id] ?? 0) + 1) == 1)
        entry
      else
        (
          id: '${entry.id}#${seen[entry.id]}',
          title: entry.title,
          url: entry.url,
        ),
  ];
}

/// URL 模板填充（Legado AnalyzeUrl 口径）：
/// - `{{key}}` 关键词（charset=gbk 时按 GBK 编码，老站搜索必备）
/// - `{{page}}` / `{{page-1}}` / `{{(page-1)*20}}` 页码算术
///   （不少源分页是偏移量写法，只认字面 {{page}} 会把模板原样
///   发给站点，整站打不开）
/// - `<第一页,第二页,…>` 页码备选：按页号取段，超界取末段
String legadoFillUrl(
  String template, {
  String key = '',
  int page = 1,
  String charset = '',
}) {
  var text = template.replaceAllMapped(RegExp(r'<([^<>]*,[^<>]*)>'), (match) {
    final parts = match.group(1)!.split(',');
    final index = page - 1 < parts.length ? page - 1 : parts.length - 1;
    return parts[index < 0 ? 0 : index];
  });
  final encodedKey = charset.toLowerCase().contains('gb')
      ? gbkEncodeQueryComponent(key)
      : Uri.encodeQueryComponent(key);
  text = text.replaceAllMapped(RegExp(r'\{\{([^{}]+)\}\}'), (match) {
    final expr = match.group(1)!.trim();
    if (expr == 'key') return encodedKey;
    final value = _evalPageArithmetic(expr, page);
    if (value != null) return '$value';
    return match.group(0)!;
  });
  return text;
}

/// 页码算术求值：只认 page 变量与 + - * / % 括号整数运算，
/// 认不出回 null（模板原样保留，不编造）。
int? _evalPageArithmetic(String expr, int page) {
  final tokens = <Object>[];
  var i = 0;
  while (i < expr.length) {
    final ch = expr[i];
    if (ch.trim().isEmpty) {
      i++;
      continue;
    }
    if ('+-*/%()'.contains(ch)) {
      tokens.add(ch);
      i++;
      continue;
    }
    final rest = expr.substring(i);
    final number = RegExp(r'^\d+').firstMatch(rest);
    if (number != null) {
      tokens.add(int.parse(number.group(0)!));
      i += number.group(0)!.length;
      continue;
    }
    if (rest.startsWith('page')) {
      tokens.add(page);
      i += 4;
      continue;
    }
    return null;
  }
  var pos = 0;
  late int? Function() parseExpr;
  late int? Function() parseTerm;
  late int? Function() parseFactor;
  parseExpr = () {
    var value = parseTerm();
    if (value == null) return null;
    while (pos < tokens.length && (tokens[pos] == '+' || tokens[pos] == '-')) {
      final op = tokens[pos++];
      final rhs = parseTerm();
      if (rhs == null) return null;
      value = op == '+' ? value! + rhs : value! - rhs;
    }
    return value;
  };

  parseTerm = () {
    var value = parseFactor();
    if (value == null) return null;
    while (pos < tokens.length &&
        (tokens[pos] == '*' || tokens[pos] == '/' || tokens[pos] == '%')) {
      final op = tokens[pos++];
      final rhs = parseFactor();
      if (rhs == null || rhs == 0) return null;
      value = switch (op) {
        '*' => value! * rhs,
        '/' => value! ~/ rhs,
        _ => value! % rhs,
      };
    }
    return value;
  };

  parseFactor = () {
    if (pos >= tokens.length) return null;
    final token = tokens[pos++];
    if (token is int) return token;
    if (token == '-') {
      final inner = parseFactor();
      return inner == null ? null : -inner;
    }
    if (token == '(') {
      final inner = parseExpr();
      if (inner == null || pos >= tokens.length || tokens[pos++] != ')') {
        return null;
      }
      return inner;
    }
    return null;
  };

  final result = parseExpr();
  if (result == null || pos != tokens.length) return null;
  return result;
}

/// URL 选项后缀（Legado AnalyzeUrl 的 `,{"method":"POST",…}`）：
/// 搜索/发现/详情/目录/正文地址都可能带，旧实现只在搜索里拆，
/// 其余地址整串当网址必失败。charset 决定关键词编码，headers
/// 并入请求头，webView 源引擎跑不了须明示。
({
  String url,
  String method,
  String body,
  Map<String, String> headers,
  String charset,
  bool webView,
})
legadoParseUrlOptions(String raw) {
  final text = raw.trim();
  final cut = text.indexOf(',{');
  if (cut <= 0) {
    return (
      url: text,
      method: 'GET',
      body: '',
      headers: const {},
      charset: '',
      webView: false,
    );
  }
  try {
    final suffix = jsonDecode(text.substring(cut + 1));
    if (suffix is Map) {
      final headers = <String, String>{};
      if (suffix['headers'] is Map) {
        for (final entry in (suffix['headers'] as Map).entries) {
          headers['${entry.key}'] = '${entry.value}';
        }
      }
      return (
        url: text.substring(0, cut).trim(),
        method: '${suffix['method'] ?? 'GET'}'.toUpperCase(),
        body: '${suffix['body'] ?? ''}',
        headers: headers,
        charset: '${suffix['charset'] ?? ''}',
        webView: suffix['webView'] == true,
      );
    }
  } catch (_) {}
  return (
    url: text,
    method: 'GET',
    body: '',
    headers: const {},
    charset: '',
    webView: false,
  );
}

String _jsString(dynamic value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is num || value is bool) return '$value';
  return jsonEncode(value);
}

String _stripJsPrefix(String rule) {
  var code = rule.trim();
  if (code.startsWith('@js:')) return code.substring(4);
  if (code.startsWith('<js>')) {
    code = code.substring(4);
    if (code.endsWith('</js>')) {
      code = code.substring(0, code.length - 5);
    }
  }
  return code;
}

bool _isJsRule(String rule) {
  final trimmed = rule.trim();
  return trimmed.startsWith('@js:') || trimmed.startsWith('<js>');
}

Future<String> legadoEvalJs(
  String rule, {
  required String result,
  required String baseUrl,
  String key = '',
  int page = 1,
  String jsLib = '',
}) async {
  final code = _stripJsPrefix(rule);
  final script = StringBuffer()
    ..writeln('var result = ${jsonEncode(result)};')
    ..writeln('var baseUrl = ${jsonEncode(baseUrl)};')
    ..writeln('var key = ${jsonEncode(key)};')
    ..writeln('var page = $page;')
    ..writeln(
      'var __vars = {};'
      'var java = {'
      'ajax: function(u){ try { return fetch(u); } catch(e) { return ""; } },'
      'put: function(k, v){ __vars[k] = v; return v; },'
      'get: function(k){ return __vars[k] === undefined ? "" : __vars[k]; },'
      'base64Encode: function(s){ try { return btoa(unescape(encodeURIComponent(s))); } catch(e) { return ""; } },'
      'base64Decode: function(s){ try { return decodeURIComponent(escape(atob(s))); } catch(e) { return ""; } },'
      'md5Encode: function(s){ return s; },'
      'timeFormat: function(t){ return new Date(t).toISOString(); }'
      '};',
    )
    ..writeln(
      'var source = {bookSourceUrl: ${jsonEncode(baseUrl)}, '
      'getVariable: function(){ return __vars.__sourceVariable || ""; }, '
      'setVariable: function(v){ __vars.__sourceVariable = v; }};'
      'var book = {}; var chapter = {};',
    )
    ..writeln(
      'var __cookies = {};'
      'var cookie = {'
      'setCookie: function(u, c){ __cookies[u] = c; },'
      'getCookie: function(u){ return __cookies[u] || ""; },'
      'getKey: function(u, k){ var c = __cookies[u] || ""; '
      'var m = c.match(new RegExp(k + "=([^;]*)")); return m ? m[1] : ""; },'
      'deleteCookie: function(u){ delete __cookies[u]; }};',
    );
  if (jsLib.trim().isNotEmpty) script.writeln(jsLib);
  script.writeln(code);
  final value = await JsBridge.evalRaw(script.toString());
  return _jsString(value);
}

List<String> _splitAlternatives(String rule) {
  if (_isJsRule(rule)) return [rule];
  return rule.split('||');
}

String _applyRegexParts(String value, List<String> parts) {
  var result = value;
  for (var i = 1; i + 1 < parts.length; i += 2) {
    try {
      final pattern = RegExp(parts[i]);
      final match = pattern.firstMatch(result);
      if (match == null) continue;
      var replaced = parts[i + 1];
      for (var g = 1; g <= match.groupCount; g++) {
        replaced = replaced.replaceAll('\$$g', match.group(g) ?? '');
      }
      result = replaced;
    } catch (_) {}
  }
  return result;
}

List<String> _splitRegexParts(String rule) {
  return rule.split('##');
}

bool _isExtractionToken(String token) {
  const keywords = {
    'text',
    'ownText',
    'textNodes',
    'html',
    'outerHtml',
    'href',
    'src',
    'content',
    'title',
    'alt',
    'value',
  };
  return keywords.contains(token) || token.startsWith('data-');
}

dom.Element? _asElement(dom.Node node) => node is dom.Element ? node : null;

/// 按 Legado 下标口径切元素集：`.0`/`[-1]` 取单个（负数倒数），
/// `!0,2`/`[!0,2]` 排除，`[0,2]` 取多个，`[0:3]` 取区间。
List<dom.Element> _applyLegadoIndex(
  List<dom.Element> found,
  String spec,
  bool exclude,
) {
  int resolve(int index) => index < 0 ? found.length + index : index;
  if (spec.contains(':')) {
    final parts = spec.split(':');
    final start = resolve(int.tryParse(parts.first.trim()) ?? 0);
    final end = parts.length > 1 && parts[1].trim().isNotEmpty
        ? resolve(int.tryParse(parts[1].trim()) ?? found.length)
        : found.length;
    return [
      for (var i = start; i < end && i < found.length; i++)
        if (i >= 0) found[i],
    ];
  }
  final indexes = <int>{
    for (final part in spec.split(','))
      if (int.tryParse(part.trim()) != null) resolve(int.parse(part.trim())),
  };
  if (exclude) {
    return [
      for (var i = 0; i < found.length; i++)
        if (!indexes.contains(i)) found[i],
    ];
  }
  return [
    for (final index in indexes)
      if (index >= 0 && index < found.length) found[index],
  ];
}

/// 老式 JSoup 选择器（阅读书源最常见写法，旧引擎只认 CSS，
/// 这类源整站取不到列表）：`class.名`/`tag.名`/`id.名`/
/// `text.文案`/`children`，可带 `.下标`/`!排除`/`[下标]`。
/// 认出回元素集，认不出回 null 走 CSS。
List<dom.Element>? _selectLegacy(dom.Node root, String selector) {
  var base = selector.trim();
  String? indexSpec;
  var exclude = false;
  final bracket = RegExp(r'^(.*?)\[(!?)([-\d,:]+)\]$').firstMatch(base);
  if (bracket != null) {
    base = bracket.group(1)!;
    exclude = bracket.group(2) == '!';
    indexSpec = bracket.group(3);
  }
  List<dom.Element> all(String css) {
    try {
      if (root is dom.Document) return root.querySelectorAll(css);
      if (root is dom.Element) return root.querySelectorAll(css);
    } catch (_) {}
    return const [];
  }

  List<dom.Element>? found;
  if (base == 'children') {
    found = root is dom.Element
        ? root.children
        : (root is dom.Document && root.body != null
              ? root.body!.children
              : const []);
  } else {
    final legacy = RegExp(r'^(class|tag|id|text)\.(.+)$').firstMatch(base);
    if (legacy == null) return null;
    final kind = legacy.group(1)!;
    var name = legacy.group(2)!;
    // class.bookbox.0 / tag.li.-1 / class.item!0 形下标。
    if (indexSpec == null && kind != 'text') {
      final indexed = RegExp(
        r'^(.+?)([.!])(-?\d+(?:,-?\d+)*)$',
      ).firstMatch(name);
      if (indexed != null) {
        name = indexed.group(1)!;
        exclude = indexed.group(2) == '!';
        indexSpec = indexed.group(3);
      }
    }
    found = switch (kind) {
      'class' => all('.${name.replaceAll(' ', '.')}'),
      'tag' => all(name),
      'id' => all('#$name'),
      _ => [
        for (final element in all('*'))
          if (element.children.isEmpty && element.text.contains(name)) element,
      ],
    };
  }
  if (indexSpec != null) {
    return _applyLegadoIndex(found, indexSpec, exclude);
  }
  return found;
}

List<dom.Element> _selectAll(dom.Node root, String selector) {
  var base = selector.trim();
  // 下标后缀先拆：:eq(n)/:lt(n)/:gt(n) 与 [下标]（CSS 属性
  // 选择器 [href] 不是数字下标，不误拆）。
  String? pseudo;
  var pseudoIndex = -1;
  final pseudoMatch = RegExp(r'^(.*):(eq|lt|gt)\((-?\d+)\)$').firstMatch(base);
  if (pseudoMatch != null) {
    base = pseudoMatch.group(1)!;
    pseudo = pseudoMatch.group(2);
    pseudoIndex = int.tryParse(pseudoMatch.group(3)!) ?? -1;
  }
  String? indexSpec;
  var exclude = false;
  final bracket = RegExp(r'^(.*?)\[(!?)([-\d,:]+)\]$').firstMatch(base);
  if (bracket != null && !base.startsWith('[')) {
    // 老式选择器自带下标处理，别在这里先拆掉。
    final legacyHead = RegExp(r'^(class|tag|id|text)\.').hasMatch(base);
    if (!legacyHead) {
      base = bracket.group(1)!;
      exclude = bracket.group(2) == '!';
      indexSpec = bracket.group(3);
    }
  }
  var found = _selectLegacy(root, base);
  if (found == null) {
    try {
      if (root is dom.Document) {
        found = root.querySelectorAll(base);
      } else if (root is dom.Element) {
        found = root.querySelectorAll(base);
      } else {
        found = const [];
      }
    } catch (_) {
      found = const [];
    }
  }
  if (indexSpec != null) {
    found = _applyLegadoIndex(found, indexSpec, exclude);
  }
  if (pseudo != null) {
    final index = pseudoIndex < 0 ? found.length + pseudoIndex : pseudoIndex;
    found = switch (pseudo) {
      'eq' => index >= 0 && index < found.length ? [found[index]] : const [],
      'lt' => found.take(index < 0 ? 0 : index).toList(),
      _ => found.skip(index + 1).toList(),
    };
  }
  return found;
}

String _extractFromNodes(List<dom.Element> nodes, String token) {
  if (nodes.isEmpty) return '';
  if (token == 'text') {
    return nodes
        .map((e) => e.text.trim())
        .where((t) => t.isNotEmpty)
        .join('\n');
  }
  if (token == 'ownText') {
    return nodes
        .map(
          (e) => e.nodes
              .where((node) => node.nodeType == dom.Node.TEXT_NODE)
              .map((node) => node.text?.trim() ?? '')
              .where((t) => t.isNotEmpty)
              .join(' '),
        )
        .where((t) => t.isNotEmpty)
        .join('\n');
  }
  if (token == 'textNodes') {
    return nodes
        .expand(
          (e) => e.nodes
              .where((node) => node.nodeType == dom.Node.TEXT_NODE)
              .map((node) => node.text?.trim() ?? ''),
        )
        .where((t) => t.isNotEmpty)
        .join('\n');
  }
  if (token == 'html') {
    return nodes.map((e) => e.innerHtml.trim()).join('\n');
  }
  if (token == 'outerHtml') {
    return nodes.map((e) => e.outerHtml.trim()).join('\n');
  }
  return nodes
      .map((e) => (e.attributes[token] ?? '').trim())
      .where((t) => t.isNotEmpty)
      .join('\n');
}

List<String> _chainTokens(String chain) {
  // 链步只用 @ 分隔；&&/%% 是「多段结果拼接」不是链步
  // （旧实现把 && 当链步，class.a@text&&class.b@text 这类
  // 常见规则整条取空）。
  return [
    for (final part in chain.split('@'))
      if (part.trim().isNotEmpty) part.trim(),
  ];
}

/// 拼接段拆分：&& 与 %%（交错拼接）同口径按段求值再拼；
/// ## 正则段里的 && 不拆。
List<String> _splitJoinSegments(String rule) {
  final regexCut = rule.indexOf('##');
  final head = regexCut >= 0 ? rule.substring(0, regexCut) : rule;
  final tail = regexCut >= 0 ? rule.substring(regexCut) : '';
  final segments = head
      .split(RegExp(r'&&|%%'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();
  if (segments.length <= 1) return [rule];
  return [
    for (var i = 0; i < segments.length; i++)
      i == segments.length - 1 ? '${segments[i]}$tail' : segments[i],
  ];
}

List<dom.Element> legadoSelectElements(dom.Node root, String chain) {
  var current = <dom.Node>[root];
  final tokens = _chainTokens(chain);
  for (var i = 0; i < tokens.length; i++) {
    final token = tokens[i];
    if (i == tokens.length - 1 && _isExtractionToken(token)) break;
    final next = <dom.Node>[];
    for (final node in current) {
      next.addAll(_selectAll(node, token));
    }
    current = next;
    if (current.isEmpty) break;
  }
  return [
    for (final node in current)
      if (_asElement(node) != null) node as dom.Element,
  ];
}

List<String> _splitCssAlternatives(String rule) {
  final alternatives = <String>[];
  var depth = 0;
  var start = 0;
  for (var i = 0; i + 1 < rule.length; i++) {
    final ch = rule[i];
    if (ch == '(') depth++;
    if (ch == ')' && depth > 0) depth--;
    if (depth == 0 && ch == '|' && rule[i + 1] == '|') {
      alternatives.add(rule.substring(start, i));
      start = i + 2;
      i++;
    }
  }
  alternatives.add(rule.substring(start));
  return alternatives;
}

String _legadoEvalCssTextOne(dom.Node root, String rule) {
  final parts = _splitRegexParts(rule);
  final chain = parts.first;
  final tokens = _chainTokens(chain);
  final last = tokens.isEmpty ? '' : tokens.last;
  final nodes = legadoSelectElements(root, chain);
  String value;
  if (tokens.isNotEmpty && _isExtractionToken(last)) {
    value = _extractFromNodes(nodes, last);
  } else {
    value = _extractFromNodes(nodes, 'text');
  }
  return _applyRegexParts(value, parts);
}

String _stripCssPrefix(String rule) {
  final text = rule.trim();
  return text.toLowerCase().startsWith('@css:')
      ? text.substring(5).trim()
      : text;
}

String legadoEvalCssText(dom.Node root, String rule) {
  for (final alternative in _splitCssAlternatives(_stripCssPrefix(rule))) {
    final values = [
      for (final segment in _splitJoinSegments(alternative))
        _legadoEvalCssTextOne(root, segment),
    ].where((value) => value.isNotEmpty).toList();
    if (values.isNotEmpty) return values.join('\n');
  }
  return '';
}

List<dom.Element> legadoEvalCssList(dom.Node root, String rule) {
  for (final alternative in _splitCssAlternatives(_stripCssPrefix(rule))) {
    final nodes = <dom.Element>[];
    for (final segment in _splitJoinSegments(alternative)) {
      final parts = _splitRegexParts(segment);
      nodes.addAll(legadoSelectElements(root, parts.first));
    }
    if (nodes.isNotEmpty) return nodes;
  }
  return const [];
}

/// XPath 子集（@XPath: 前缀或 // 开头）：//tag、//tag[@a='v']、
/// //tag[contains(@class,'x')]、//tag[1]、/html/body/div/a、
/// 尾段 /text() 与 /@attr。阅读书源里 XPath 规则不少，旧引擎
/// 整类不认，点进去目录正文全空。
bool _isXPathRule(String rule) {
  final text = rule.trim();
  return text.toLowerCase().startsWith('@xpath:') ||
      text.startsWith('//') ||
      text.startsWith('/html');
}

String _stripXPathPrefix(String rule) {
  final text = rule.trim();
  return text.toLowerCase().startsWith('@xpath:')
      ? text.substring(7).trim()
      : text;
}

List<dom.Element> legadoEvalXPathList(dom.Node root, String rule) {
  var path = _stripXPathPrefix(rule);
  // 尾段取文本/属性时列表仍回元素，文本另走 legadoEvalXPathText。
  path = path.replaceFirst(RegExp(r'/(text\(\)|@[\w-]+)$'), '');
  final steps = <({bool descendant, String step})>[];
  var rest = path;
  while (rest.isNotEmpty) {
    final descendant = rest.startsWith('//');
    rest = rest.substring(descendant ? 2 : 1);
    if (rest.isEmpty) break;
    var depth = 0;
    var cut = rest.length;
    for (var i = 0; i < rest.length; i++) {
      if (rest[i] == '[') depth++;
      if (rest[i] == ']') depth--;
      if (rest[i] == '/' && depth == 0) {
        cut = i;
        break;
      }
    }
    steps.add((descendant: descendant, step: rest.substring(0, cut)));
    rest = rest.substring(cut);
  }
  var current = <dom.Element>[
    if (root is dom.Element)
      root
    else if (root is dom.Document && root.documentElement != null)
      root.documentElement!,
  ];
  for (final (:descendant, :step) in steps) {
    final match = RegExp(
      r'^([\w*-]+)((?:\[[^\]]*\])*)$',
    ).firstMatch(step.trim());
    if (match == null) return const [];
    final tag = match.group(1)!.toLowerCase();
    final predicates = [
      for (final m in RegExp(r'\[([^\]]*)\]').allMatches(match.group(2)!))
        m.group(1)!.trim(),
    ];
    final next = <dom.Element>[];
    for (final node in current) {
      final pool = descendant
          ? node.querySelectorAll(tag == '*' ? '*' : tag)
          : node.children.where(
              (child) => tag == '*' || child.localName == tag,
            );
      next.addAll(pool);
    }
    current = next;
    for (final predicate in predicates) {
      current = _applyXPathPredicate(current, predicate);
    }
    if (current.isEmpty) break;
  }
  return current;
}

List<dom.Element> _applyXPathPredicate(
  List<dom.Element> nodes,
  String predicate,
) {
  if (predicate.isEmpty) return nodes;
  final index = int.tryParse(predicate);
  if (index != null) {
    return index >= 1 && index <= nodes.length ? [nodes[index - 1]] : const [];
  }
  if (predicate == 'last()') {
    return nodes.isEmpty ? const [] : [nodes.last];
  }
  final attrEq = RegExp(
    r'''^@([\w-]+)\s*=\s*['"](.*)['"]$''',
  ).firstMatch(predicate);
  if (attrEq != null) {
    return [
      for (final node in nodes)
        if ((node.attributes[attrEq.group(1)] ?? '') == attrEq.group(2)) node,
    ];
  }
  final contains = RegExp(
    r'''^contains\(\s*@([\w-]+)\s*,\s*['"](.*)['"]\s*\)$''',
  ).firstMatch(predicate);
  if (contains != null) {
    return [
      for (final node in nodes)
        if ((node.attributes[contains.group(1)] ?? '').contains(
          contains.group(2)!,
        ))
          node,
    ];
  }
  final textContains = RegExp(
    r'''^contains\(\s*(?:text\(\)|\.)\s*,\s*['"](.*)['"]\s*\)$''',
  ).firstMatch(predicate);
  if (textContains != null) {
    return [
      for (final node in nodes)
        if (node.text.contains(textContains.group(1)!)) node,
    ];
  }
  return nodes;
}

String legadoEvalXPathText(dom.Node root, String rule) {
  final text = _stripXPathPrefix(rule);
  final attr = RegExp(r'/@([\w-]+)$').firstMatch(text);
  final nodes = legadoEvalXPathList(root, text);
  if (nodes.isEmpty) return '';
  if (attr != null) {
    return nodes
        .map((node) => (node.attributes[attr.group(1)] ?? '').trim())
        .where((value) => value.isNotEmpty)
        .join('\n');
  }
  return nodes
      .map((node) => node.text.trim())
      .where((value) => value.isNotEmpty)
      .join('\n');
}

dynamic _jsonPathWalk(dynamic data, List<String> segments) {
  var current = <dynamic>[data];
  for (final segment in segments) {
    final next = <dynamic>[];
    final bracket = RegExp(r'^([^\[]*)\[(\d+|\*)\]$').firstMatch(segment);
    String key = segment;
    String? indexPart;
    if (bracket != null) {
      key = bracket.group(1)!;
      indexPart = bracket.group(2);
    }
    for (final item in current) {
      dynamic value = item;
      if (key.isNotEmpty) {
        if (value is Map && value.containsKey(key)) {
          value = value[key];
        } else {
          continue;
        }
      }
      if (indexPart != null) {
        if (value is List) {
          if (indexPart == '*') {
            next.addAll(value);
          } else {
            final index = int.tryParse(indexPart) ?? -1;
            if (index >= 0 && index < value.length) next.add(value[index]);
          }
        }
      } else {
        next.add(value);
      }
    }
    current = next;
    if (current.isEmpty) break;
  }
  return current;
}

dynamic legadoEvalJson(dynamic data, String rule) {
  final parts = _splitRegexParts(rule);
  var path = parts.first.trim();
  if (path.startsWith('@json:')) path = path.substring(6).trim();
  if (!path.startsWith(r'$')) return null;
  // $..key 递归下降与 $['a']['b'] 括号键形都是常见 JSONPath 写法。
  if (path.startsWith(r'$..')) {
    final key = path.substring(3).split('.').first;
    final found = <dynamic>[];
    void walk(dynamic node) {
      if (node is Map) {
        if (node.containsKey(key)) found.add(node[key]);
        node.values.forEach(walk);
      } else if (node is List) {
        node.forEach(walk);
      }
    }

    walk(data);
    if (found.isEmpty) return null;
    return found.length == 1 ? found.first : found;
  }
  final normalized = path
      .replaceAllMapped(
        RegExp(r"""\['([^']+)'\]|\["([^"]+)"\]"""),
        (match) => '.${match.group(1) ?? match.group(2)}',
      )
      .replaceAll(r'$.', '')
      .replaceFirst(r'$', '');
  if (normalized.isEmpty) return data;
  final segments = normalized.split('.').where((s) => s.isNotEmpty).toList();
  final values = _jsonPathWalk(data, segments) as List<dynamic>;
  if (values.isEmpty) return null;
  if (values.length == 1) return values.first;
  return values;
}

String _jsonValueToString(dynamic value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is num || value is bool) return '$value';
  if (value is List) {
    return value.map(_jsonValueToString).where((t) => t.isNotEmpty).join('\n');
  }
  return jsonEncode(value);
}

dynamic legadoJsonSubValue(dynamic item, String rule) {
  var path = rule.trim();
  if (path.startsWith(r'$.')) path = path.substring(2);
  if (path.isEmpty) return item;
  dynamic current = item;
  for (final segment in path.split('.')) {
    if (current is Map && current.containsKey(segment)) {
      current = current[segment];
    } else if (current is List) {
      final index = int.tryParse(segment) ?? -1;
      if (index >= 0 && index < current.length) {
        current = current[index];
      } else {
        return null;
      }
    } else {
      return null;
    }
  }
  return current;
}

class _LegadoDoc {
  _LegadoDoc.html(String body)
    : document = html_parser.parse(body),
      json = null,
      raw = body;

  _LegadoDoc.json(this.json) : document = null, raw = jsonEncode(json);

  final dom.Document? document;
  final dynamic json;
  final String raw;

  bool get isJson => json != null;
}

/// 挑战页判定：只认强标记，不区分大小写。小说正文里常见的裸“验证”
/// 二字不在内，避免误杀。
bool isChallengePage(String body) {
  final lower = body.toLowerCase();
  const markers = [
    'challenges.cloudflare.com',
    'cf-challenge',
    'jschl',
    'turnstile',
    'attention required',
    'just a moment',
    '请完成安全验证',
    '人机验证',
    '验证您是人类',
    'cf_clearance',
    'ddos-guard',
  ];
  return markers.any(lower.contains);
}

class LegadoContentClient
    implements DramaSiteContentClient, SearchOnlyContentClient {
  LegadoContentClient(this.siteId, this.source, {http.Client? client})
    : _client = client ?? http.Client();

  final String siteId;
  final LegadoSource source;
  final http.Client _client;

  /// 发现条目：enabledExplore=false 的源发现页只是留档，
  /// 按没给发现规则走（纯搜索源），不画点进去必失败的分类。
  List<({String id, String title, String url})> get _entries =>
      source.enabledExplore ? source.exploreEntries : const [];

  /// 没给发现规则、只给搜索地址的书源：单源页直接站内搜索，
  /// 不画一个永远空的「全部」目录。
  @override
  bool get searchOnly => _entries.isEmpty && source.searchUrl.trim().isNotEmpty;

  Map<String, String> get _headers {
    final raw = source.header.trim();
    if (raw.startsWith('{')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return {
            for (final entry in decoded.entries)
              '${entry.key}': '${entry.value}',
          };
        }
      } catch (_) {}
    }
    return const {};
  }

  /// header 也可以是 @js: 规则（返回 JSON 头表），不少源靠它
  /// 现算签名头；只认静态 JSON 时这类源整站 403。求值一次缓存。
  Future<Map<String, String>>? _jsHeadersFuture;
  Future<Map<String, String>> _resolvedHeaders() {
    final raw = source.header.trim();
    if (!_isJsRule(raw)) return Future.value(_headers);
    return _jsHeadersFuture ??= () async {
      try {
        final value = await legadoEvalJs(
          raw,
          result: '',
          baseUrl: source.url,
          jsLib: source.jsLib,
        );
        final decoded = jsonDecode(value);
        if (decoded is Map) {
          return {
            for (final entry in decoded.entries)
              '${entry.key}': '${entry.value}',
          };
        }
      } catch (_) {}
      return const <String, String>{};
    }();
  }

  Map<String, String> get _defaultHeaders => {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
        'Chrome/120.0 Mobile Safari/537.36',
    ..._headers,
  };

  /// 会话 cookie 罐：很多小说站首响下发 cookie、后续不带就跳
  /// 验证/回空。http 包不自动存，客户端内按 host 存取。
  final Map<String, String> _cookieJar = {};

  void _storeCookies(Uri uri, Map<String, String> headers) {
    final raw = headers['set-cookie'];
    if (raw == null || raw.isEmpty) return;
    final pairs = <String>[];
    for (final part in raw.split(RegExp(r',(?=[^;,]+=)'))) {
      final pair = part.split(';').first.trim();
      if (pair.contains('=')) pairs.add(pair);
    }
    if (pairs.isEmpty) return;
    final existing = _cookieJar[uri.host];
    final merged = <String, String>{};
    for (final pair in [
      if (existing != null) ...existing.split('; '),
      ...pairs,
    ]) {
      final cut = pair.indexOf('=');
      if (cut > 0) merged[pair.substring(0, cut)] = pair.substring(cut + 1);
    }
    _cookieJar[uri.host] = merged.entries
        .map((e) => '${e.key}=${e.value}')
        .join('; ');
  }

  /// 封面请求头：抓页/取流都带书源头，封面旧口径裸取，防盗链
  /// 图床（听书源尤其多）直接 403 整卡没封面。与取流同口径：
  /// 书源头 + Referer 指回站点。
  Map<String, String> get _coverHeaders => {
    ..._defaultHeaders,
    if (source.url.trim().isNotEmpty) 'Referer': source.url.trim(),
  };

  /// 封面地址归一：Legado 规则结果常带 `,{"headers":{…}}` 尾巴
  /// （地址后拼请求头 JSON），裸当 URL 请求必失败——拆进头表；
  /// 相对地址按页面补全。回 (地址, 头表)。
  ({String url, Map<String, String> headers}) _coverOf(
    String pageUrl,
    String raw,
  ) {
    var text = raw.trim();
    final headers = {..._coverHeaders};
    final cut = text.indexOf(',{');
    if (cut > 0) {
      try {
        final suffix = jsonDecode(text.substring(cut + 1));
        if (suffix is Map && suffix['headers'] is Map) {
          for (final entry in (suffix['headers'] as Map).entries) {
            headers['${entry.key}'] = '${entry.value}';
          }
          text = text.substring(0, cut).trim();
        }
      } catch (_) {}
    }
    if (text.startsWith('//')) text = 'https:$text';
    return (url: _resolve(pageUrl, text), headers: headers);
  }

  static bool _isDnsFailure(Object error) {
    final text = '$error';
    return text.contains('Failed host lookup') ||
        text.contains('No address associated') ||
        text.contains('域名无法解析');
  }

  /// 抓页：拆 URL 选项后缀（method/body/headers/charset/webView）、
  /// 带书源头（含 JS 现算头）与会话 cookie；域名解析失败时换
  /// www/裸域与 http/https 各试一次（书源域名常只活一个形），
  /// 仍失败明示「域名已失效」而不是把原始异常整段上屏。
  Future<String> _fetch(
    String rawUrl, {
    String? postBody,
    Map<String, String> extraHeaders = const {},
  }) async {
    final options = legadoParseUrlOptions(rawUrl);
    if (options.webView) {
      throw StateError('该源需要网页引擎（webView）加载，当前引擎不支持，建议换源');
    }
    final body = postBody ?? (options.method == 'POST' ? options.body : null);
    final headers = {
      ..._defaultHeaders,
      ...await _resolvedHeaders(),
      ...options.headers,
      ...extraHeaders,
    };
    final first = Uri.parse(options.url);
    final candidates = <Uri>[first];
    if (first.host.isNotEmpty) {
      final altHost = first.host.startsWith('www.')
          ? first.host.substring(4)
          : 'www.${first.host}';
      candidates.add(first.replace(host: altHost));
      candidates.add(
        first.replace(scheme: first.scheme == 'https' ? 'http' : 'https'),
      );
    }
    Object? lastError;
    for (var i = 0; i < candidates.length; i++) {
      final uri = candidates[i];
      try {
        final requestHeaders = {
          ...headers,
          if (_cookieJar[uri.host] != null) 'Cookie': _cookieJar[uri.host]!,
        };
        final response = body == null
            ? await _client
                  .get(uri, headers: requestHeaders)
                  .timeout(const Duration(seconds: 20))
            : await _client
                  .post(
                    uri,
                    headers: {
                      ...requestHeaders,
                      'Content-Type': 'application/x-www-form-urlencoded',
                    },
                    body: body,
                  )
                  .timeout(const Duration(seconds: 20));
        _storeCookies(uri, response.headers);
        if (response.statusCode != 200) {
          throw StateError('HTTP ${response.statusCode}');
        }
        final text = decodeHttpBody(
          response.bodyBytes,
          contentType: response.headers['content-type'],
        );
        if (isChallengePage(text)) {
          throw StateError('该源返回了验证页（浏览器挑战），引擎无法通过；建议换源或稍后重试');
        }
        return text;
      } catch (e) {
        lastError = e;
        // 只对域名解析失败换形重试；HTTP/验证页错误换形也没用。
        if (!_isDnsFailure(e)) rethrow;
      }
    }
    throw StateError(
      '该源站点域名已失效（${first.host} 无法解析），源可能已换域名或停站，建议换源；'
      '原始错误：$lastError',
    );
  }

  String _resolve(String pageUrl, String ref) {
    if (ref.isEmpty) return '';
    return xbpqResolve(pageUrl, ref);
  }

  /// 正则模式规则（以 `:` 开头）：整页正则匹配，捕获组按
  /// $1/$2… 供字段规则引用（老书源列表常用此形）。
  static bool _isRegexRule(String candidate) =>
      candidate.length > 1 && candidate.startsWith(':');

  List<Map<String, String>> _regexNodes(String raw, String candidate) {
    try {
      final pattern = RegExp(candidate.substring(1), dotAll: true);
      return [
        for (final match in pattern.allMatches(raw))
          {
            '0': match.group(0) ?? '',
            for (var g = 1; g <= match.groupCount; g++)
              '$g': match.group(g) ?? '',
          },
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 字段规则里的 {{js}} 模板：整条或嵌在文本里都按 JS 表达式
  /// 求值（result/key/page/baseUrl 在作用域内）。
  Future<String> _evalTemplate(
    String candidate,
    String result,
    String pageUrl, {
    String key = '',
    int page = 1,
  }) async {
    var text = candidate;
    for (final match in RegExp(r'\{\{([^{}]+)\}\}').allMatches(candidate)) {
      final expr = match.group(1)!.trim();
      if (expr == 'key' || expr == 'page' || expr == 'page-1') continue;
      final value = await legadoEvalJs(
        '@js:$expr',
        result: result,
        baseUrl: pageUrl,
        key: key,
        page: page,
        jsLib: source.jsLib,
      );
      text = text.replaceFirst(match.group(0)!, value);
    }
    return text
        .replaceAll('{{key}}', key)
        .replaceAll('{{page}}', '$page')
        .replaceAll('{{page-1}}', '${page - 1}');
  }

  Future<String> _evalField(
    String rule,
    _LegadoDoc doc,
    String pageUrl, {
    String key = '',
    int page = 1,
  }) async {
    if (rule.trim().isEmpty) return '';
    for (final alternative in _splitAlternatives(rule)) {
      final candidate = alternative.trim();
      if (candidate.isEmpty) continue;
      String value = '';
      if (_isJsRule(candidate)) {
        value = await legadoEvalJs(
          candidate,
          result: doc.raw,
          baseUrl: pageUrl,
          key: key,
          page: page,
          jsLib: source.jsLib,
        );
        if (value.isNotEmpty) return value;
        continue;
      }
      if (_isRegexRule(candidate)) {
        final nodes = _regexNodes(doc.raw, candidate);
        if (nodes.isNotEmpty) {
          value = nodes.first['1'] ?? nodes.first['0'] ?? '';
        }
      } else if (_isXPathRule(candidate) && !doc.isJson) {
        value = legadoEvalXPathText(doc.document!, candidate);
        value = _applyRegexParts(value, _splitRegexParts(candidate));
      } else if (doc.isJson) {
        final values = [
          for (final segment in _splitJoinSegments(candidate))
            _applyRegexParts(
              _jsonValueToString(legadoEvalJson(doc.json, segment)),
              _splitRegexParts(segment),
            ),
        ].where((v) => v.isNotEmpty).toList();
        value = values.join('\n');
      } else {
        value = legadoEvalCssText(doc.document!, candidate);
      }
      if (value.isEmpty && candidate.contains('{{')) {
        value = await _evalTemplate(
          candidate,
          doc.raw,
          pageUrl,
          key: key,
          page: page,
        );
        if (value == candidate) value = '';
      }
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  Future<List<dynamic>> _evalListField(
    String rule,
    _LegadoDoc doc,
    String pageUrl, {
    String key = '',
    int page = 1,
  }) async {
    if (rule.trim().isEmpty) return const [];
    for (final alternative in _splitAlternatives(rule)) {
      final candidate = alternative.trim();
      if (candidate.isEmpty) continue;
      if (_isJsRule(candidate)) {
        final value = await legadoEvalJs(
          candidate,
          result: doc.raw,
          baseUrl: pageUrl,
          key: key,
          page: page,
          jsLib: source.jsLib,
        );
        if (value.isEmpty) continue;
        try {
          final decoded = jsonDecode(value);
          if (decoded is List) return decoded;
          if (decoded is Map) return [decoded];
        } catch (_) {}
        return [value];
      }
      if (_isRegexRule(candidate)) {
        final nodes = _regexNodes(doc.raw, candidate);
        if (nodes.isNotEmpty) return nodes;
        continue;
      }
      if (_isXPathRule(candidate) && !doc.isJson) {
        final nodes = legadoEvalXPathList(doc.document!, candidate);
        if (nodes.isNotEmpty) return nodes;
        continue;
      }
      if (doc.isJson) {
        final found = legadoEvalJson(doc.json, candidate);
        if (found is List && found.isNotEmpty) return found;
        if (found != null) return [found];
        continue;
      }
      final nodes = legadoEvalCssList(doc.document!, candidate);
      if (nodes.isNotEmpty) return nodes;
    }
    return const [];
  }

  _LegadoDoc _docOf(String body) {
    final trimmed = body.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        return _LegadoDoc.json(jsonDecode(body));
      } catch (_) {}
    }
    return _LegadoDoc.html(body);
  }

  Future<String> _fieldOnNode(String rule, dynamic node, String pageUrl) async {
    if (rule.trim().isEmpty) return '';
    for (final alternative in _splitAlternatives(rule)) {
      final candidate = alternative.trim();
      if (candidate.isEmpty) continue;
      if (_isJsRule(candidate)) {
        final result = node is dom.Element
            ? node.outerHtml
            : (node is Map ? jsonEncode(node) : '$node');
        final value = await legadoEvalJs(
          candidate,
          result: result,
          baseUrl: pageUrl,
          jsLib: source.jsLib,
        );
        if (value.isNotEmpty) return value;
        continue;
      }
      String value = '';
      if (node is dom.Element) {
        value = _isXPathRule(candidate)
            ? legadoEvalXPathText(node, candidate)
            : legadoEvalCssText(node, candidate);
      } else if (node is Map) {
        // 正则模式列表节点的字段规则是 $1/$2 引用形。
        if (candidate.contains(RegExp(r'\$\d'))) {
          value = candidate.replaceAllMapped(
            RegExp(r'\$(\d+)'),
            (match) => '${node[match.group(1)] ?? ''}',
          );
          value = _applyRegexParts(value, _splitRegexParts(candidate));
        } else {
          value = _jsonValueToString(legadoJsonSubValue(node, candidate));
          value = _applyRegexParts(value, _splitRegexParts(candidate));
        }
      } else {
        value = '$node';
      }
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    final entries = _entries;
    if (entries.isEmpty) {
      return [
        searchOnly
            ? const DramaSiteCategory('search', '搜索')
            : const DramaSiteCategory('all', '全部'),
      ];
    }
    return [
      for (final entry in entries) DramaSiteCategory(entry.id, entry.title),
    ];
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    final entries = _entries;
    if (entries.isEmpty) {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    final entry = entries.firstWhere(
      (e) => e.id == categoryId,
      orElse: () => entries.first,
    );
    // 发现规则缺 bookList 是常见形态（只给分类地址、列表规则
    // 只写在 ruleSearch 里，LissAV 类视频书源即此）：回退搜索
    // 列表规则取发现页，不再整站报「未给发现列表规则」打不开。
    final exploreRule = source.ruleExplore;
    final searchRule = source.ruleSearch;
    String ruleOf(String key) {
      final own = exploreRule[key] ?? '';
      return own.trim().isNotEmpty ? own : (searchRule[key] ?? '');
    }

    final listRule = ruleOf('bookList');
    if (listRule.trim().isEmpty) {
      // 两套列表规则都没给：拿分类名走站内搜索出列表，
      // 搜索也没有才明示失败，不编造内容。
      if (source.searchUrl.trim().isNotEmpty && page == 1) {
        final found = await search(entry.title);
        return DramaSiteCatalogPage(items: found, hasMore: false);
      }
      throw StateError('该书源未给发现列表规则');
    }
    var exploreUrl = entry.url;
    if (_isJsRule(exploreUrl)) {
      final evaluated = await legadoEvalJs(
        exploreUrl,
        result: '',
        baseUrl: source.url,
        page: page,
        jsLib: source.jsLib,
      );
      // JS 发现规则常返回分类表（JSON 数组或「名::地址&&…」），
      // 不是单个网址：同口径解析后按当前分类选条，再填页码；
      // 直接拿整串当网址会 Uri.parse 报错（与静态格式同根）。
      final parsed = parseLegadoExploreEntries(evaluated);
      final picked = parsed.firstWhere(
        (e) => e.id == categoryId || e.title == categoryId,
        orElse: () => parsed.isEmpty
            ? (id: 'all', title: '全部', url: evaluated)
            : parsed.first,
      );
      exploreUrl = legadoFillUrl(picked.url, page: page);
    } else {
      final options = legadoParseUrlOptions(exploreUrl);
      exploreUrl = legadoFillUrl(
        options.url,
        page: page,
        charset: options.charset,
      );
      if (options.body.isNotEmpty || options.headers.isNotEmpty) {
        exploreUrl =
            '$exploreUrl,${jsonEncode({'method': options.method, 'body': legadoFillUrl(options.body, page: page, charset: options.charset), 'headers': options.headers, 'charset': options.charset})}';
      }
    }
    final url = _resolve(source.url, exploreUrl);
    final body = await _fetch(url);
    final doc = _docOf(body);
    final nodes = await _evalListField(listRule, doc, url);
    final items = <DramaSiteItem>[];
    for (final node in nodes) {
      final name = await _fieldOnNode(ruleOf('name'), node, url);
      final bookUrl = await _fieldOnNode(ruleOf('bookUrl'), node, url);
      if (bookUrl.isEmpty) continue;
      final author = await _fieldOnNode(ruleOf('author'), node, url);
      final cover = await _fieldOnNode(ruleOf('coverUrl'), node, url);
      final pic = _coverOf(url, cover);
      items.add(
        DramaSiteItem(
          id: _resolve(url, bookUrl),
          title: name,
          cover: pic.url,
          picHeaders: pic.headers,
          remark: author,
        ),
      );
    }
    return DramaSiteCatalogPage(items: items, hasMore: items.isNotEmpty);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    var searchUrl = source.searchUrl.trim();
    if (searchUrl.isEmpty) {
      throw StateError('该书源未给搜索地址');
    }
    String? postBody;
    var extraHeaders = const <String, String>{};
    if (_isJsRule(searchUrl)) {
      searchUrl = await legadoEvalJs(
        searchUrl,
        result: '',
        baseUrl: source.url,
        key: query,
        page: 1,
        jsLib: source.jsLib,
      );
    }
    // URL 选项：method/body/headers/charset 全认（旧实现只拆
    // POST，charset=gbk 的老站关键词 UTF-8 编码查不到书）。
    final options = legadoParseUrlOptions(searchUrl);
    if (options.webView) {
      throw StateError('该源搜索需要网页引擎（webView）加载，当前引擎不支持，建议换源');
    }
    extraHeaders = options.headers;
    searchUrl = legadoFillUrl(
      options.url,
      key: query,
      page: 1,
      charset: options.charset,
    );
    if (options.method == 'POST') {
      postBody = legadoFillUrl(
        options.body,
        key: query,
        page: 1,
        charset: options.charset,
      );
    }
    final url = _resolve(source.url, searchUrl);
    final body = await _fetch(
      url,
      postBody: postBody,
      extraHeaders: extraHeaders,
    );
    final doc = _docOf(body);
    final listRule = source.ruleSearch['bookList'] ?? '';
    if (listRule.isEmpty) {
      throw StateError('该书源未给搜索列表规则');
    }
    final nodes = await _evalListField(listRule, doc, url, key: query);
    final items = <DramaSiteItem>[];
    for (final node in nodes) {
      final name = await _fieldOnNode(
        source.ruleSearch['name'] ?? '',
        node,
        url,
      );
      final bookUrl = await _fieldOnNode(
        source.ruleSearch['bookUrl'] ?? '',
        node,
        url,
      );
      if (bookUrl.isEmpty) continue;
      final author = await _fieldOnNode(
        source.ruleSearch['author'] ?? '',
        node,
        url,
      );
      final cover = await _fieldOnNode(
        source.ruleSearch['coverUrl'] ?? '',
        node,
        url,
      );
      final pic = _coverOf(url, cover);
      items.add(
        DramaSiteItem(
          id: _resolve(url, bookUrl),
          title: name,
          cover: pic.url,
          picHeaders: pic.headers,
          remark: author,
        ),
      );
    }
    return items;
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final bookBody = await _fetch(seriesId);
    final bookDoc = _docOf(bookBody);
    var title = await _evalField(
      source.ruleBookInfo['name'] ?? '',
      bookDoc,
      seriesId,
    );
    var cover = await _evalField(
      source.ruleBookInfo['coverUrl'] ?? '',
      bookDoc,
      seriesId,
    );
    if (title.isEmpty) {
      final titleMatch = RegExp(
        r'<title[^>]*>(.*?)</title>',
        caseSensitive: false,
        dotAll: true,
      ).firstMatch(bookBody);
      if (titleMatch != null) title = xbpqStripTags(titleMatch.group(1) ?? '');
    }
    if (cover.isEmpty) {
      final coverMatch = RegExp(
        r'''<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']''',
        caseSensitive: false,
      ).firstMatch(bookBody);
      if (coverMatch != null) cover = coverMatch.group(1)!;
    }
    // 不在这里先 _resolve：规则结果可能带 ,{"headers":…} 尾巴，
    // Uri.resolve 会把花括号编码掉，尾巴就拆不出来了；归一统一
    // 在 return 前的 _coverOf 做。
    var tocUrl = await _evalField(
      source.ruleBookInfo['tocUrl'] ?? '',
      bookDoc,
      seriesId,
    );
    if (tocUrl.isEmpty) tocUrl = seriesId;
    tocUrl = _resolve(seriesId, tocUrl);
    final episodes = <DramaSiteEpisode>[];
    final seenToc = <String>{};
    var tocPage = tocUrl;
    for (var round = 0; round < 5; round++) {
      if (tocPage.isEmpty || seenToc.contains(tocPage)) break;
      seenToc.add(tocPage);
      final tocBody = await _fetch(tocPage);
      final tocDoc = _docOf(tocBody);
      final listRule = source.ruleToc['chapterList'] ?? '';
      if (listRule.isEmpty) break;
      final nodes = await _evalListField(listRule, tocDoc, tocPage);
      for (final node in nodes) {
        final chapterName = await _fieldOnNode(
          source.ruleToc['chapterName'] ?? '',
          node,
          tocPage,
        );
        final chapterUrl = await _fieldOnNode(
          source.ruleToc['chapterUrl'] ?? '',
          node,
          tocPage,
        );
        if (chapterUrl.isEmpty) continue;
        episodes.add(
          DramaSiteEpisode(
            videoId: _resolve(tocPage, chapterUrl),
            title: chapterName.isEmpty ? '正文' : chapterName,
          ),
        );
      }
      final next = await _evalField(
        source.ruleToc['nextTocUrl'] ?? '',
        tocDoc,
        tocPage,
      );
      if (next.isEmpty) break;
      final resolved = _resolve(tocPage, next);
      if (resolved == tocPage) break;
      tocPage = resolved;
    }
    if (episodes.isEmpty) {
      throw StateError('该书目录为空或目录规则不匹配');
    }
    final pic = _coverOf(seriesId, cover);
    return DramaSiteDetail(
      id: seriesId,
      title: title,
      cover: pic.url,
      picHeaders: pic.headers,
      episodes: episodes,
    );
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final contentRule = source.ruleContent['content'] ?? '';
    if (contentRule.isEmpty) {
      throw StateError('该书源未给正文规则');
    }
    final parts = <String>[];
    final seen = <String>{};
    var pageUrl = episode.videoId;
    for (var round = 0; round < 5; round++) {
      if (pageUrl.isEmpty || seen.contains(pageUrl)) break;
      seen.add(pageUrl);
      final body = await _fetch(pageUrl);
      final doc = _docOf(body);
      final content = await _evalField(contentRule, doc, pageUrl);
      if (content.isNotEmpty) parts.add(content);
      final next = await _evalField(
        source.ruleContent['nextContentUrl'] ?? '',
        doc,
        pageUrl,
      );
      if (next.isEmpty) break;
      final resolved = _resolve(pageUrl, next);
      if (resolved == pageUrl || !resolved.contains('/')) break;
      pageUrl = resolved;
    }
    var text = parts.join('\n').trim();
    // ruleContent.replaceRegex：正文净化规则（去广告行/水印），
    // 旧实现整条忽略，广告文案原样进阅读器。
    final replaceRegex = source.ruleContent['replaceRegex'] ?? '';
    if (replaceRegex.trim().isNotEmpty) {
      final parts = _splitRegexParts(replaceRegex);
      for (var i = 0; i + 1 < parts.length; i += 2) {
        try {
          text = text.replaceAllMapped(RegExp(parts[i]), (match) {
            var replaced = parts[i + 1];
            for (var g = 1; g <= match.groupCount; g++) {
              replaced = replaced.replaceAll('\$$g', match.group(g) ?? '');
            }
            return replaced;
          });
        } catch (_) {}
      }
      text = text.trim();
    }
    if (text.isEmpty) {
      throw StateError('该章节正文为空或正文规则不匹配');
    }
    final httpLines = text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.startsWith('http'))
        .toList();
    // 取图/取流带上书源头+Referer：抓页用了 _defaultHeaders、
    // 取图时丢了，防盗链 CDN 直接 403 图全挂（2026-12-15
    // 全区检查，核心站/py 站都有头唯独 legado 没有）。
    final playHeaders = {..._defaultHeaders, 'Referer': source.url};
    switch (source.sourceType) {
      case 3:
        throw StateError('该源只提供下载，不支持在线阅读');
      case 1:
        if (httpLines.isEmpty) throw StateError('该章节音频地址为空');
        return DramaPlaySource(url: httpLines.first, headers: playHeaders);
      case 2:
        if (httpLines.isEmpty) throw StateError('该章节图片地址为空');
        return DramaPlaySource(
          url: 'pics://${httpLines.join('&&')}',
          headers: playHeaders,
        );
      case 4:
        if (httpLines.isEmpty) throw StateError('该章节视频地址为空');
        return DramaPlaySource(url: httpLines.first, headers: playHeaders);
      default:
        return DramaPlaySource(
          url:
              'novel://${jsonEncode({'title': episode.title, 'content': text})}',
        );
    }
  }
}
