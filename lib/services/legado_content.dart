import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import 'drama_playback.dart';
import 'drama_site_content.dart';
import 'gbk_codec.dart';
import 'drama_sites.dart';
import 'js_bridge.dart';
import 'site_cookie_store.dart';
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
      hasSourceType = json['bookSourceType'] != null,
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

  /// bookSourceType 字段在不在：仓库源常整字段缺失（默认 0 文本），
  /// 分流判据要靠站名/分组/规则强信号补判，不能全落小说区。
  final bool hasSourceType;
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
/// 并入请求头，webView 源引擎跑不了须明示。bodyJs 是响应体
/// 后处理 JS（番茄小说发现靠它解字体映射 fqDecL(result)），
/// 旧实现整字段丢弃，列表标题全是字体加密字。
({
  String url,
  String method,
  String body,
  Map<String, String> headers,
  String charset,
  bool webView,
  String bodyJs,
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
      bodyJs: '',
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
        bodyJs: '${suffix['bodyJs'] ?? ''}',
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
    bodyJs: '',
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

/// JS 规则求值垫片（阅读 JsExtensions 口径）：java/source/cookie/
/// cache/src/result/baseUrl/key/page/book/chapter 全给齐。
/// 旧垫片只有 ajax/put/get/base64/假 md5，source.get/put、
/// java.toast/log/sleep/t2s/getString/ajaxAll、cache.* 全缺，
/// 这类源 JS 一碰就抛错整站打不开（书旗 APP 接口即 source.get
/// + java.ajax(url+","+选项JSON)）。变量仓按源持久化跨求值
/// 保留（source.put 后下一次求值 source.get 要拿得到），经
/// 结果信封回传 Dart 存仓，不落盘。
const String _legadoJsPrelude = r'''
var __store = __STORE_JSON__;
function __sget(k) { var v = __store[k]; return v === undefined ? '' : v; }
function __sput(k, v) {
  __store[k] = (v === null || v === undefined) ? '' :
    (typeof v === 'string' ? v : JSON.stringify(v));
  return v;
}
function __b64enc(s) {
  try { return btoa(unescape(encodeURIComponent(String(s)))); }
  catch (e) { return ''; }
}
function __b64dec(s) {
  try { return decodeURIComponent(escape(atob(String(s)))); }
  catch (e) {
    try { return atob(String(s)); } catch (e2) { return ''; }
  }
}
function __md5(input) {
  var str = unescape(encodeURIComponent(String(input)));
  function rl(n, c) { return (n << c) | (n >>> (32 - c)); }
  function add(x, y) {
    var l = (x & 0xffff) + (y & 0xffff);
    var m = (x >> 16) + (y >> 16) + (l >> 16);
    return (m << 16) | (l & 0xffff);
  }
  var K = [], S = [7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
    5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
    4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
    6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21];
  for (var i = 0; i < 64; i++) {
    K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296);
  }
  var bytes = [];
  for (i = 0; i < str.length; i++) bytes.push(str.charCodeAt(i) & 255);
  var bitLen = bytes.length * 8;
  bytes.push(128);
  while (bytes.length % 64 !== 56) bytes.push(0);
  for (i = 0; i < 8; i++) {
    bytes.push(i < 4 ? (bitLen >>> (8 * i)) & 255 : 0);
  }
  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  for (var off = 0; off < bytes.length; off += 64) {
    var M = [];
    for (i = 0; i < 16; i++) {
      M[i] = bytes[off + i * 4] | (bytes[off + i * 4 + 1] << 8) |
        (bytes[off + i * 4 + 2] << 16) | (bytes[off + i * 4 + 3] << 24);
    }
    var A = a0, B = b0, C = c0, D = d0;
    for (i = 0; i < 64; i++) {
      var F, g;
      if (i < 16) { F = (B & C) | (~B & D); g = i; }
      else if (i < 32) { F = (D & B) | (~D & C); g = (5 * i + 1) % 16; }
      else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16; }
      else { F = C ^ (B | ~D); g = (7 * i) % 16; }
      F = add(add(add(F, A), K[i]), M[g]);
      A = D; D = C; C = B;
      B = add(B, rl(F, S[i]));
    }
    a0 = add(a0, A); b0 = add(b0, B); c0 = add(c0, C); d0 = add(d0, D);
  }
  function hex(n) {
    var out = '';
    for (var i = 0; i < 4; i++) {
      var b = (n >>> (8 * i)) & 255;
      out += (b < 16 ? '0' : '') + b.toString(16);
    }
    return out;
  }
  return hex(a0) + hex(b0) + hex(c0) + hex(d0);
}
function __request(url, method, headers, body) {
  try {
    if (typeof request === 'function') {
      var out = request({
        url: String(url), method: method || 'GET',
        headers: headers || {}, body: body || ''
      });
      return out === null || out === undefined ? '' : String(out);
    }
  } catch (e) {}
  try {
    var r = fetch(String(url));
    return r === null || r === undefined ? '' : String(r);
  } catch (e) { return ''; }
}
function __ajax(arg) {
  var u = String(arg === null || arg === undefined ? '' : arg);
  var cut = u.indexOf(',{');
  if (cut > 0) {
    try {
      var opt = JSON.parse(u.substring(cut + 1));
      return __request(u.substring(0, cut),
        String(opt.method || 'GET').toUpperCase(),
        opt.headers || {}, opt.body || '');
    } catch (e) {}
  }
  return __request(u, 'GET', {}, '');
}
function __resp(text) {
  return {
    bodyText: text,
    body: function () { return text; },
    code: function () { return 200; },
    headers: function () { return {}; },
    header: function () { return ''; },
    url: function () { return baseUrl; },
    toString: function () { return text; }
  };
}
function __jsonPath(content, path) {
  if (String(path).indexOf('||') >= 0) {
    var alts = String(path).split('||');
    for (var ai = 0; ai < alts.length; ai++) {
      var av = __jsonPath(content, alts[ai].trim());
      if (av !== null && av !== undefined && String(av) !== '') return av;
    }
    return '';
  }
  var data = content;
  if (typeof data === 'string') {
    try { data = JSON.parse(data); } catch (e) { return ''; }
  }
  if (path === '$') return data;
  if (path.indexOf('$..') === 0) {
    var want = path.substring(3).split('.')[0];
    var found = [];
    (function walk(node) {
      if (node && typeof node === 'object') {
        if (!Array.isArray(node) &&
            Object.prototype.hasOwnProperty.call(node, want)) {
          found.push(node[want]);
        }
        for (var k in node) walk(node[k]);
      }
    })(data);
    return found.length === 1 ? found[0] : found;
  }
  var norm = path.replace(/\['([^']+)'\]|\["([^"]+)"\]/g, '.$1$2')
    .replace(/^\$\.?/, '');
  if (!norm) return data;
  var cur = [data];
  var segs = norm.split('.');
  for (var i = 0; i < segs.length; i++) {
    var seg = segs[i];
    if (!seg) continue;
    var m = seg.match(/^([^\[]*)((?:\[[^\]]*\])*)$/);
    var key = m ? m[1] : seg;
    var brackets = m && m[2] ? m[2].match(/\[[^\]]*\]/g) : [];
    var next = [];
    for (var j = 0; j < cur.length; j++) {
      var v = cur[j];
      if (key) {
        if (v && typeof v === 'object' &&
            Object.prototype.hasOwnProperty.call(v, key)) v = v[key];
        else continue;
      }
      var vals = [v];
      for (var b = 0; b < brackets.length; b++) {
        var inner = brackets[b].substring(1, brackets[b].length - 1);
        var nv = [];
        for (var t = 0; t < vals.length; t++) {
          var item = vals[t];
          if (inner === '*') {
            if (Array.isArray(item)) nv = nv.concat(item);
            else if (item && typeof item === 'object') {
              for (var kk in item) nv.push(item[kk]);
            }
          } else {
            var idx = parseInt(inner, 10);
            if (Array.isArray(item)) {
              if (idx < 0) idx += item.length;
              if (idx >= 0 && idx < item.length) nv.push(item[idx]);
            }
          }
        }
        vals = nv;
      }
      next = next.concat(vals);
    }
    cur = next;
    if (!cur.length) break;
  }
  return cur.length === 1 ? cur[0] : cur;
}
function __legacyToCss(seg) {
  var m = seg.match(/^(class|tag|id)\.(.+)$/);
  if (!m) return seg;
  var name = m[2], index = '';
  var im = name.match(/^(.+?)[.\[](-?\d+)\]?$/);
  if (im && m[1] !== 'id') { name = im[1]; index = '=' + im[2]; }
  if (m[1] === 'class') return '.' + name.replace(/\s+/g, '.') + index;
  if (m[1] === 'id') return '#' + name;
  return name + index;
}
function __cssText(html, rule) {
  if (typeof pdfh !== 'function') return '';
  var segs = rule.split('@').map(function (s) { return s.trim(); })
    .filter(function (s) { return s; });
  if (!segs.length) return '';
  var attr = 'text';
  var last = segs[segs.length - 1];
  if (/^(text|ownText|textNodes|html|outerHtml|href|src|content|title|alt|value|data-[\w-]+)$/.test(last)) {
    attr = last === 'ownText' || last === 'textNodes' ? 'text' : last;
    segs.pop();
  }
  if (!segs.length) return '';
  try {
    var out = pdfh(String(html),
      segs.map(__legacyToCss).join('&&') + '&&' + attr);
    return out === null || out === undefined ? '' : String(out);
  } catch (e) { return ''; }
}
function __getString(rule, content) {
  var c = (content === undefined || content === null) ? result : content;
  var parts = String(rule || '').split('##');
  var r = parts[0].trim();
  var v = '';
  if (r.indexOf('$.') === 0 || r.indexOf('$[') === 0 || r === '$' ||
      r.indexOf('$..') === 0) {
    v = __jsonPath(c, r);
  } else if (r.toLowerCase().indexOf('@json:') === 0) {
    v = __jsonPath(c, r.substring(6).trim());
  } else if (r.indexOf('@css:') === 0) {
    v = __cssText(c, r.substring(5).trim());
  } else {
    v = __cssText(c, r);
  }
  if (Array.isArray(v)) {
    v = v.map(function (x) {
      return x === null || x === undefined ? '' :
        (typeof x === 'object' ? JSON.stringify(x) : String(x));
    }).filter(function (x) { return x; }).join('\n');
  } else if (v && typeof v === 'object') {
    v = JSON.stringify(v);
  } else {
    v = v === null || v === undefined ? '' : String(v);
  }
  for (var i = 1; i + 1 < parts.length; i += 2) {
    try {
      var re = new RegExp(parts[i]);
      var mm = v.match(re);
      if (mm) {
        var rep = parts[i + 1];
        for (var g = 1; g < mm.length; g++) {
          rep = rep.split('$' + g).join(mm[g] || '');
        }
        v = rep;
      }
    } catch (e) {}
  }
  return v;
}
var cookie = {
  setCookie: function (u, c) { __sput('cookie:' + u, c); },
  getCookie: function (u) { return __sget('cookie:' + u); },
  getKey: function (u, k) {
    var c = __sget('cookie:' + u);
    var m = c.match(new RegExp(k + '=([^;]*)'));
    return m ? m[1] : '';
  },
  deleteCookie: function (u) { delete __store['cookie:' + u]; },
  removeCookie: function (u) { delete __store['cookie:' + u]; }
};
var cache = {
  put: function (k, v) { __sput('cache:' + k, v); return v; },
  get: function (k) { return __sget('cache:' + k); },
  delete: function (k) { delete __store['cache:' + k]; },
  putMemory: function (k, v) { __sput('cache:' + k, v); return v; },
  getMemory: function (k) { return __sget('cache:' + k); },
  deleteMemory: function (k) { delete __store['cache:' + k]; }
};
var java = {
  ajax: __ajax,
  ajaxAll: function (urls) {
    var list = Array.isArray(urls) ? urls : [urls];
    return list.map(function (u) { return __resp(__ajax(u)); });
  },
  post: function (url, body, headers) {
    var h = {};
    if (headers && typeof headers === 'object') h = headers;
    else if (typeof headers === 'string') {
      try { h = JSON.parse(headers); } catch (e) {}
    }
    return __request(url, 'POST', h, body || '');
  },
  connect: function (url, headers) {
    var h = {};
    if (headers && typeof headers === 'object') h = headers;
    else if (typeof headers === 'string') {
      try { h = JSON.parse(headers); } catch (e) {}
    }
    return __resp(__request(url, 'GET', h, ''));
  },
  getString: __getString,
  getStringList: function (rule, content) {
    var c = (content === undefined || content === null) ? result : content;
    var r = String(rule || '').trim();
    if (r.indexOf('$.') === 0 || r.indexOf('$[') === 0) {
      var v = __jsonPath(c, r);
      if (Array.isArray(v)) {
        return v.map(function (x) {
          return typeof x === 'object' ? JSON.stringify(x) : String(x);
        });
      }
      return v === '' || v === null || v === undefined ? [] : [String(v)];
    }
    var one = __getString(rule, content);
    return one ? one.split('\n') : [];
  },
  getElements: function (rule, content) {
    var c = (content === undefined || content === null) ? result : content;
    var r = String(rule || '').trim();
    if (r.indexOf('$.') === 0 || r.indexOf('$[') === 0) {
      var v = __jsonPath(c, r);
      if (Array.isArray(v)) {
        return v.map(function (x) {
          return typeof x === 'object' ? JSON.stringify(x) : String(x);
        });
      }
      return v === '' || v === null || v === undefined ? [] : [v];
    }
    if (typeof pdfa !== 'function') return [];
    var segs = r.split('@').map(function (s) { return s.trim(); })
      .filter(function (s) { return s; });
    try {
      var out = pdfa(String(c), segs.map(__legacyToCss).join('&&'));
      var parsed = typeof out === 'string' ? JSON.parse(out) : out;
      return Array.isArray(parsed) ? parsed : [];
    } catch (e) { return []; }
  },
  getElement: function (rule, content) {
    var list = java.getElements(rule, content);
    return list.length ? list[0] : '';
  },
  setContent: function (content, url) {
    result = content === null || content === undefined ? '' : content;
    src = result;
    if (url) baseUrl = String(url);
    return java;
  },
  put: function (k, v) { __sput('java:' + k, v); return v; },
  get: function (k) { return __sget('java:' + k); },
  base64Encode: __b64enc,
  base64EncodeToString: __b64enc,
  base64Decode: __b64dec,
  base64DecodeToString: __b64dec,
  base64DecodeToByteArray: function (s) {
    var bin = '';
    try { bin = atob(String(s)); } catch (e) { return []; }
    var out = [];
    for (var i = 0; i < bin.length; i++) out.push(bin.charCodeAt(i));
    return out;
  },
  md5Encode: __md5,
  md5Encode16: function (s) { return __md5(s).substring(8, 24); },
  hexEncodeToString: function (s) {
    var str = unescape(encodeURIComponent(String(s)));
    var out = '';
    for (var i = 0; i < str.length; i++) {
      var b = str.charCodeAt(i) & 255;
      out += (b < 16 ? '0' : '') + b.toString(16);
    }
    return out;
  },
  hexDecodeToString: function (s) {
    var hex = String(s).replace(/[^0-9a-fA-F]/g, '');
    var bytes = '';
    for (var i = 0; i + 1 < hex.length; i += 2) {
      bytes += String.fromCharCode(parseInt(hex.substring(i, i + 2), 16));
    }
    try { return decodeURIComponent(escape(bytes)); }
    catch (e) { return bytes; }
  },
  encodeURI: function (s) {
    try { return encodeURIComponent(String(s)); } catch (e) { return String(s); }
  },
  decodeURI: function (s) {
    try { return decodeURIComponent(String(s)); } catch (e) { return String(s); }
  },
  timeFormat: function (t, fmt) {
    var d = new Date(Number(t) || t);
    if (isNaN(d.getTime())) return '';
    if (!fmt) return d.toISOString();
    function p(n) { return (n < 10 ? '0' : '') + n; }
    return String(fmt)
      .replace(/yyyy/g, d.getFullYear())
      .replace(/MM/g, p(d.getMonth() + 1))
      .replace(/dd/g, p(d.getDate()))
      .replace(/HH/g, p(d.getHours()))
      .replace(/mm/g, p(d.getMinutes()))
      .replace(/ss/g, p(d.getSeconds()));
  },
  timeFormatUTC: function (t, fmt) { return java.timeFormat(t, fmt); },
  randomUUID: function () {
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g,
      function (c) {
        var r = Math.random() * 16 | 0;
        return (c === 'x' ? r : (r & 3 | 8)).toString(16);
      });
  },
  toast: function () { return ''; },
  longToast: function () { return ''; },
  log: function () { return ''; },
  sleep: function () { return ''; },
  t2s: function (s) { return s; },
  s2t: function (s) { return s; },
  getWebViewUA: function () {
    return 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 ' +
      'Chrome/120.0 Mobile Safari/537.36';
  },
  androidId: function () { return 'hongmengshijie0001'; },
  deviceID: function () { return 'hongmengshijie0001'; },
  getCookie: function (tag) { return cookie.getCookie(tag); },
  startBrowser: function () { return ''; },
  startBrowserAwait: function () { return ''; },
  showBrowser: function () { return ''; },
  showReadingBrowser: function () { return ''; },
  getVerificationCode: function () { return ''; },
  refreshExplore: function () { return ''; },
  upLoginData: function () { return ''; },
  reLoginView: function () { return ''; },
  reUiView: function () { return ''; }
};
var source = {
  bookSourceUrl: __SOURCE_URL__,
  bookSourceName: __SOURCE_NAME__,
  key: __SOURCE_URL__,
  get: function (k) { return __sget('source:' + k); },
  put: function (k, v) { __sput('source:' + k, v); return v; },
  getVariable: function () { return __sget('__sourceVariable'); },
  setVariable: function (v) { __sput('__sourceVariable', v); },
  getKey: function () { return __SOURCE_URL__; },
  getBookSourceUrl: function () { return __SOURCE_URL__; },
  getLoginInfo: function () { return __sget('loginInfo'); },
  putLoginInfo: function (v) { __sput('loginInfo', v); },
  getLoginInfoMap: function () {
    try { return JSON.parse(__sget('loginInfo') || '{}'); }
    catch (e) { return {}; }
  },
  putLoginHeader: function (v) { __sput('loginHeader', v); },
  getLoginHeader: function () { return __sget('loginHeader'); },
  getLoginHeaderMap: function () {
    try { return JSON.parse(__sget('loginHeader') || '{}'); }
    catch (e) { return {}; }
  },
  removeLoginHeader: function () { delete __store['loginHeader']; },
  removeLoginInfo: function () { delete __store['loginInfo']; }
};
var book = {
  name: '', author: '', bookUrl: baseUrl,
  getVariable: function (k) { return __sget('book:' + k); },
  putVariable: function (k, v) { __sput('book:' + k, v); }
};
var chapter = {
  title: '', url: baseUrl,
  getVariable: function (k) { return __sget('chapter:' + k); },
  putVariable: function (k, v) { __sput('chapter:' + k, v); }
};
var src = result;
var title = '';
''';

/// 按源隔离的 JS 变量仓（source.put/java.put/cache.put 跨求值
/// 保留，会话级不落盘）。
final Map<String, Map<String, String>> _legadoJsStores = {};

Future<String> legadoEvalJs(
  String rule, {
  required String result,
  required String baseUrl,
  String key = '',
  int page = 1,
  String jsLib = '',
  String sourceKey = '',
  String sourceName = '',
}) async {
  final code = _stripJsPrefix(rule);
  final storeKey = sourceKey.isEmpty ? baseUrl : sourceKey;
  final store = _legadoJsStores.putIfAbsent(storeKey, () => {});
  final prelude = _legadoJsPrelude
      .replaceAll('__STORE_JSON__', jsonEncode(store))
      .replaceAll('__SOURCE_URL__', jsonEncode(baseUrl))
      .replaceAll('__SOURCE_NAME__', jsonEncode(sourceName));
  final script = StringBuffer()
    ..writeln('var result = ${jsonEncode(result)};')
    ..writeln('var baseUrl = ${jsonEncode(baseUrl)};')
    ..writeln('var key = ${jsonEncode(key)};')
    ..writeln('var page = $page;')
    ..writeln(prelude);
  if (jsLib.trim().isNotEmpty) script.writeln(jsLib);
  script.writeln(
    'var __r = null; var __err = null;'
    'try { __r = eval(${jsonEncode(code)}); }'
    ' catch (e) { __err = String((e && e.message) || e); }'
    'var __out;'
    'try { __out = JSON.stringify({'
    'r: __r === undefined ? null : __r, s: __store, e: __err}); }'
    ' catch (e2) { __out = JSON.stringify({'
    'r: String(__r), s: __store, e: __err}); }'
    '__out;',
  );
  final value = await JsBridge.evalRaw(script.toString());
  if (value is String) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map && decoded.containsKey('s')) {
        final saved = decoded['s'];
        if (saved is Map) {
          store
            ..clear()
            ..addAll({
              for (final entry in saved.entries)
                '${entry.key}': '${entry.value}',
            });
        }
        final error = decoded['e'];
        if (error != null && '$error'.isNotEmpty) {
          throw StateError('JS 执行失败：$error');
        }
        return _jsString(decoded['r']);
      }
    } on StateError {
      rethrow;
    } catch (_) {}
  }
  return _jsString(value);
}

List<String> _splitAlternatives(String rule) {
  // 含 @js:/<js> 链段的规则里 || 是 JS 逻辑或，不是备选分隔，
  // 拆了 JS 代码就碎了（class.x@text\n@js:a||b 形整类）。
  if (_isJsRule(rule) ||
      rule.toLowerCase().contains('@js:') ||
      rule.contains('<js>')) {
    return [rule];
  }
  return rule.split('||');
}

/// 规则链段（阅读 SourceRule 口径）：一条字段规则可由普通段与
/// JS 段串联，`class.x@text\n@js:java.t2s(result)`、
/// `.content@text<js>...</js>` 前段结果喂后段 result。
/// 旧引擎整条当 CSS 链，链尾 JS 段成垃圾选择器整字段取空。
List<({bool isJs, String text})> legadoSplitRuleSegments(String rule) {
  final segments = <({bool isJs, String text})>[];
  var rest = rule;
  while (rest.isNotEmpty) {
    final lower = rest.toLowerCase();
    final jsAt = lower.indexOf('@js:');
    final tagAt = lower.indexOf('<js>');
    int cut;
    bool isTag;
    if (jsAt < 0 && tagAt < 0) {
      final text = rest.trim();
      if (text.isNotEmpty) segments.add((isJs: false, text: text));
      break;
    } else if (tagAt >= 0 && (jsAt < 0 || tagAt < jsAt)) {
      cut = tagAt;
      isTag = true;
    } else {
      cut = jsAt;
      isTag = false;
    }
    final before = rest.substring(0, cut).trim();
    if (before.isNotEmpty) segments.add((isJs: false, text: before));
    if (isTag) {
      final end = lower.indexOf('</js>', cut);
      if (end < 0) {
        segments.add((isJs: true, text: rest.substring(cut + 4).trim()));
        break;
      }
      segments.add((isJs: true, text: rest.substring(cut + 4, end).trim()));
      rest = rest.substring(end + 5);
    } else {
      // @js: 段吃到下一个 <js> 或结尾（段内再出现 @js: 是下一段）。
      final after = rest.substring(cut + 4);
      final nextTag = after.toLowerCase().indexOf('<js>');
      final nextJs = after.toLowerCase().indexOf('@js:');
      var end = after.length;
      if (nextTag >= 0 && nextTag < end) end = nextTag;
      if (nextJs >= 0 && nextJs < end) end = nextJs;
      segments.add((isJs: true, text: after.substring(0, end).trim()));
      rest = after.substring(end);
    }
  }
  return segments.where((s) => s.text.isNotEmpty).toList();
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
    final bracket = RegExp(r'^([^\[]*)\[(-?\d+|\*)\]$').firstMatch(segment);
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
            var index = int.tryParse(indexPart) ?? -1;
            if (index < 0) index += value.length;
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
  // JSONPath 备选 `$..content||$.message`（得奇小说正文即此形，
  // 接在 <js> 段后）：逐个备选试，第一个取到非空的胜出。旧实现
  // 整串当一条路径，递归键变成 `content||$` 永远取空，正文
  // 报「规则不匹配」。
  if (rule.contains('||')) {
    for (final alternative in rule.split('||')) {
      final value = legadoEvalJson(data, alternative.trim());
      if (value != null && '$value'.isNotEmpty) return value;
    }
    return null;
  }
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
  if (rule.contains('||')) {
    for (final alternative in rule.split('||')) {
      final value = legadoJsonSubValue(item, alternative.trim());
      if (value != null && '$value'.isNotEmpty) return value;
    }
    return null;
  }
  var path = rule.trim();
  if (path.toLowerCase().startsWith('@json:')) {
    path = path.substring(6).trim();
  }
  if (path == r'$') return item;
  if (path.startsWith(r'$..') || path.contains('[')) {
    return legadoEvalJson(item, path.startsWith(r'$') ? path : '\$.$path');
  }
  if (path.startsWith(r'$.')) path = path.substring(2);
  if (path.isEmpty) return item;
  dynamic current = item;
  for (final segment in path.split('.')) {
    if (current is Map && current.containsKey(segment)) {
      current = current[segment];
    } else if (current is List) {
      var index = int.tryParse(segment) ?? -1;
      if (index < 0) index += current.length;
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
          sourceKey: _sourceKey,
          sourceName: source.name,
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
    // URL/请求体里残留的 {{JS表达式}} 模板必须求值（阅读
    // AnalyzeUrl 口径）：番茄小说发现地址带
    // {{fqFilter(source.getLoginInfo())}} 现算筛选参数，旧实现
    // 只填 {{page}}/{{key}}、JS 模板原样发给站点，服务端回
    // HTTP 400 整站打不开。求值失败按空串处理，不把花括号
    // 发出去。
    final fetchUrl = await _substituteUrlTemplates(options.url);
    final optionsBody = await _substituteUrlTemplates(options.body);
    final body = postBody ?? (options.method == 'POST' ? optionsBody : null);
    final headers = {
      ..._defaultHeaders,
      ...await _resolvedHeaders(),
      ...options.headers,
      ...extraHeaders,
    };
    final first = Uri.parse(fetchUrl);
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
        // 站内浏览器验证收获的 cookie（cf_clearance）并入，
        // 与会话 cookie 合并，验证后重试能带票过盾。
        final verifyCookie = await SiteCookieStore.cookieHeaderFor(uri.host);
        final cookieParts = <String>[
          if (verifyCookie.isNotEmpty) verifyCookie,
          if (_cookieJar[uri.host] != null) _cookieJar[uri.host]!,
        ];
        final requestHeaders = {
          ...headers,
          if (cookieParts.isNotEmpty) 'Cookie': cookieParts.join('; '),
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
        var text = decodeHttpBody(
          response.bodyBytes,
          contentType: response.headers['content-type'],
        );
        if (isChallengePage(text)) {
          throw StateError('CF_CHALLENGE：该源触发浏览器验证，点「浏览器验证」在本页完成验证后自动重试');
        }
        // bodyJs：响应体后处理（番茄字体解码 fqDecL(result)）。
        // 求值失败保留原文，不拖死整页。
        if (options.bodyJs.trim().isNotEmpty) {
          try {
            final processed = await _evalJsRule(
              options.bodyJs,
              text,
              uri.toString(),
            );
            if (processed.isNotEmpty) text = processed;
          } catch (_) {}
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
    // URL 选项后缀 ,{...} 不能进 Uri.resolve：花括号引号会被
    // 百分号编码进查询串，_fetch 再也拆不出选项、整串发给
    // 站点回 HTTP 400（番茄小说发现即此形）。先拆后缀、只
    // 解析地址部分、再原样拼回。
    final cut = ref.indexOf(',{');
    var address = ref;
    var suffix = '';
    if (cut > 0) {
      try {
        if (jsonDecode(ref.substring(cut + 1)) is Map) {
          address = ref.substring(0, cut);
          suffix = ref.substring(cut);
        }
      } catch (_) {}
    }
    // {{JS模板}} 同理不能进 Uri.resolve（花括号被编码成
    // %7B%7B，_fetch 的模板求值再也认不出、字面发出回 400）：
    // 占位保护、解析后还原。
    final templates = <String>[];
    final protected = address.replaceAllMapped(RegExp(r'\{\{[^{}]+\}\}'), (
      match,
    ) {
      templates.add(match.group(0)!);
      return '__HM_TEMPLATE_${templates.length - 1}__';
    });
    var resolved = xbpqResolve(pageUrl, protected);
    for (var i = 0; i < templates.length; i++) {
      resolved = resolved.replaceAll('__HM_TEMPLATE_${i}__', templates[i]);
    }
    return '$resolved$suffix';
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

  String get _sourceKey => '$siteId|${source.url}';

  Future<String> _evalJsRule(
    String code,
    String result,
    String pageUrl, {
    String key = '',
    int page = 1,
  }) {
    return legadoEvalJs(
      '@js:$code',
      result: result,
      baseUrl: pageUrl,
      key: key,
      page: page,
      jsLib: source.jsLib,
      sourceKey: _sourceKey,
      sourceName: source.name,
    );
  }

  /// 模板替换（阅读口径）：`{{@@规则}}` 按规则取当前内容、
  /// `{{$.字段}}` 按 JSONPath 取、`{{key}}`/`{{page}}` 填参、
  /// 其余按 JS 表达式求值。JS 段代码里只替换 @@ 与 $. 形
  /// （`var s="{{$.status}}"` 常见），{{page}} 留给地址填充，
  /// 不能在发现 JS 里烘焙成第一页。
  Future<String> _substituteTemplates(
    String text,
    _LegadoDoc doc,
    String pageUrl, {
    String key = '',
    int page = 1,
    bool jsCode = false,
  }) async {
    var out = text;
    for (final match in RegExp(r'\{\{([^{}]+)\}\}').allMatches(text)) {
      final expr = match.group(1)!.trim();
      String? value;
      if (expr.startsWith('@@')) {
        value = await _evalFieldSegment(
          expr.substring(2).trim(),
          doc,
          pageUrl,
          key: key,
          page: page,
        );
      } else if (expr.startsWith(r'$.') ||
          expr.startsWith(r'$[') ||
          expr.startsWith(r'$..')) {
        value = doc.isJson
            ? _jsonValueToString(legadoEvalJson(doc.json, expr))
            : '';
      } else if (!jsCode && expr == 'key') {
        value = key;
      } else if (!jsCode && expr == 'page') {
        value = '$page';
      } else if (!jsCode && expr == 'page-1') {
        value = '${page - 1}';
      } else if (!jsCode) {
        value = await _evalJsRule(expr, doc.raw, pageUrl, key: key, page: page);
      }
      if (value != null) out = out.replaceFirst(match.group(0)!, value);
    }
    return out;
  }

  /// 地址/请求体里的 {{JS表达式}} 模板求值：{{key}}/{{page}}
  /// 已由 legadoFillUrl 先填，这里只处理残留的 JS 模板（与
  /// {{@@规则}}/{{$.字段}} 无当前内容按空）。JS 求值失败回空串
  /// ——把字面花括号发给站点必 400，空串至少请求能成立。
  Future<String> _substituteUrlTemplates(String text) async {
    if (!text.contains('{{')) return text;
    try {
      return await _substituteTemplates(text, _docOf(''), source.url);
    } catch (_) {
      return text.replaceAll(RegExp(r'\{\{[^{}]+\}\}'), '');
    }
  }

  /// 发现/搜索地址准备：拆选项、填 {{key}}/{{page}} 算术、
  /// 选项原样拼回（含 bodyJs/webView/charset，旧实现重组时
  /// 只带 method/body/headers，bodyJs 被丢、番茄列表字体
  /// 解码永远跑不到）。
  String _prepareUrl(String raw, {String key = '', int page = 1}) {
    final options = legadoParseUrlOptions(raw);
    final url = legadoFillUrl(
      options.url,
      key: key,
      page: page,
      charset: options.charset,
    );
    final hasOptions =
        options.method != 'GET' ||
        options.body.isNotEmpty ||
        options.headers.isNotEmpty ||
        options.charset.isNotEmpty ||
        options.webView ||
        options.bodyJs.isNotEmpty;
    if (!hasOptions) return url;
    return '$url,${jsonEncode({'method': options.method, 'body': legadoFillUrl(options.body, key: key, page: page, charset: options.charset), 'headers': options.headers, 'charset': options.charset, 'webView': options.webView, 'bodyJs': options.bodyJs})}';
  }

  /// 单段普通规则求值（CSS/XPath/JSONPath/正则/模板文本）。
  Future<String> _evalFieldSegment(
    String candidate,
    _LegadoDoc doc,
    String pageUrl, {
    String key = '',
    int page = 1,
  }) async {
    final rule = candidate.trim();
    if (rule.isEmpty) return '';
    if (_isRegexRule(rule)) {
      final nodes = _regexNodes(doc.raw, rule);
      if (nodes.isNotEmpty) return nodes.first['1'] ?? nodes.first['0'] ?? '';
      return '';
    }
    // 模板文本段：{{@@..}}/{{$. ..}}/嵌在地址里的 {{..}}，
    // 整段不是选择器，先替换模板（旧实现只在 CSS 取空后兜底，
    // {{@@class.x@text}} 这类段被当选择器链取空）。
    if (rule.contains('{{') && !rule.startsWith(r'$.') && !_isXPathRule(rule)) {
      final value = await _substituteTemplates(
        rule,
        doc,
        pageUrl,
        key: key,
        page: page,
      );
      return value == rule ? '' : value;
    }
    if (_isXPathRule(rule) && !doc.isJson) {
      final value = legadoEvalXPathText(doc.document!, rule);
      return _applyRegexParts(value, _splitRegexParts(rule));
    }
    if (doc.isJson) {
      final values = [
        for (final segment in _splitJoinSegments(rule))
          _applyRegexParts(
            _jsonValueToString(
              segment.trim().startsWith(r'$') ||
                      segment.trim().toLowerCase().startsWith('@json:')
                  ? legadoEvalJson(doc.json, segment)
                  : legadoJsonSubValue(doc.json, segment),
            ),
            _splitRegexParts(segment),
          ),
      ].where((v) => v.isNotEmpty).toList();
      return values.join('\n');
    }
    return legadoEvalCssText(doc.document!, rule);
  }

  /// 规则链流水线：普通段与 JS 段串联，前段结果作后段内容
  /// （阅读 SourceRule 列表口径）。
  Future<String> _evalRulePipeline(
    String candidate,
    _LegadoDoc doc,
    String pageUrl, {
    String key = '',
    int page = 1,
  }) async {
    final segments = legadoSplitRuleSegments(candidate);
    if (segments.isEmpty) return '';
    var currentDoc = doc;
    var currentText = doc.raw;
    for (final segment in segments) {
      if (segment.isJs) {
        final code = await _substituteTemplates(
          segment.text,
          currentDoc,
          pageUrl,
          key: key,
          page: page,
          jsCode: true,
        );
        currentText = await _evalJsRule(
          code,
          currentText,
          pageUrl,
          key: key,
          page: page,
        );
      } else {
        currentText = await _evalFieldSegment(
          segment.text,
          currentDoc,
          pageUrl,
          key: key,
          page: page,
        );
      }
      currentDoc = _docOf(currentText);
    }
    return currentText;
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
      final value = await _evalRulePipeline(
        candidate,
        doc,
        pageUrl,
        key: key,
        page: page,
      );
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
      final segments = legadoSplitRuleSegments(candidate);
      // 多段链：前段先流水线成文本，末段在文本上取列表
      // （如 class.x@html<js>解析出数组</js>）。
      var currentDoc = doc;
      if (segments.length > 1) {
        final head = segments.sublist(0, segments.length - 1);
        var text = doc.raw;
        for (final segment in head) {
          text = segment.isJs
              ? await _evalJsRule(
                  await _substituteTemplates(
                    segment.text,
                    currentDoc,
                    pageUrl,
                    key: key,
                    page: page,
                    jsCode: true,
                  ),
                  text,
                  pageUrl,
                  key: key,
                  page: page,
                )
              : await _evalFieldSegment(
                  segment.text,
                  currentDoc,
                  pageUrl,
                  key: key,
                  page: page,
                );
          currentDoc = _docOf(text);
        }
      }
      final last = segments.isEmpty
          ? (isJs: false, text: candidate)
          : segments.last;
      if (last.isJs) {
        final value = await _evalJsRule(
          await _substituteTemplates(
            last.text,
            currentDoc,
            pageUrl,
            key: key,
            page: page,
            jsCode: true,
          ),
          currentDoc.raw,
          pageUrl,
          key: key,
          page: page,
        );
        if (value.isEmpty) continue;
        try {
          final decoded = jsonDecode(value);
          if (decoded is List) return decoded;
          if (decoded is Map) return [decoded];
        } catch (_) {}
        return [value];
      }
      final ruleText = last.text;
      if (_isRegexRule(ruleText)) {
        final nodes = _regexNodes(currentDoc.raw, ruleText);
        if (nodes.isNotEmpty) return nodes;
        continue;
      }
      if (_isXPathRule(ruleText) && !currentDoc.isJson) {
        final nodes = legadoEvalXPathList(currentDoc.document!, ruleText);
        if (nodes.isNotEmpty) return nodes;
        continue;
      }
      if (currentDoc.isJson) {
        final found =
            ruleText.trim().startsWith(r'$') ||
                ruleText.trim().toLowerCase().startsWith('@json:')
            ? legadoEvalJson(currentDoc.json, ruleText)
            : legadoJsonSubValue(currentDoc.json, ruleText);
        if (found is List && found.isNotEmpty) return found;
        if (found != null) return [found];
        continue;
      }
      final nodes = legadoEvalCssList(currentDoc.document!, ruleText);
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

  /// 列表节点上的字段规则。节点形态照阅读 AnalyzeRule：
  /// 内容是 JSON 字符串时 isJSON 为真，`$.name` 先解析再取
  /// （书旗等 APP 接口源 bookList JS 返回 JSON.stringify
  /// 字符串数组，旧实现把整串 JSON 当标题/封面，截图即此）。
  Future<String> _fieldOnNode(String rule, dynamic node, String pageUrl) async {
    if (rule.trim().isEmpty) return '';
    // JSON 字符串节点先解析成对象节点。
    var effective = node;
    if (effective is String) {
      final trimmed = effective.trimLeft();
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        try {
          effective = jsonDecode(effective);
        } catch (_) {}
      }
    }
    for (final alternative in _splitAlternatives(rule)) {
      final candidate = alternative.trim();
      if (candidate.isEmpty) continue;
      final segments = legadoSplitRuleSegments(candidate);
      if (segments.isEmpty) continue;
      // 首段在节点上求值，其余段流水线。
      String value;
      final first = segments.first;
      if (first.isJs) {
        final result = effective is dom.Element
            ? effective.outerHtml
            : (effective is Map || effective is List
                  ? jsonEncode(effective)
                  : '$effective');
        value = await _evalJsRule(first.text, result, pageUrl);
      } else if (effective is dom.Element) {
        value = await _evalFieldSegment(
          first.text,
          _LegadoDoc.html(effective.outerHtml),
          pageUrl,
        );
        // 元素节点上 CSS 链以元素本身为根（旧口径），整页解析
        // 会把同名兄弟也选进来；上面整页口径只作模板段兜底，
        // 普通段改回元素根求值。
        if (!first.text.contains('{{')) {
          value = _isXPathRule(first.text)
              ? _applyRegexParts(
                  legadoEvalXPathText(effective, first.text),
                  _splitRegexParts(first.text),
                )
              : legadoEvalCssText(effective, first.text);
        }
      } else if (effective is Map || effective is List) {
        final segment = first.text;
        if (segment.contains('{{')) {
          value = await _substituteTemplates(
            segment,
            _LegadoDoc.json(effective),
            pageUrl,
          );
        } else if (effective is Map &&
            segment.contains(RegExp(r'\$\d')) &&
            !segment.trim().startsWith(r'$.')) {
          // 正则模式列表节点的字段规则是 $1/$2 引用形。
          value = segment.replaceAllMapped(
            RegExp(r'\$(\d+)'),
            (match) => '${effective[match.group(1)] ?? ''}',
          );
          value = _applyRegexParts(value, _splitRegexParts(segment));
        } else {
          value = _jsonValueToString(legadoJsonSubValue(effective, segment));
          value = _applyRegexParts(value, _splitRegexParts(segment));
        }
      } else if (effective is String && effective.contains('<')) {
        // HTML 片段字符串节点：按元素根求值。
        final fragment = html_parser.parseFragment(effective);
        value = first.text.contains('{{')
            ? await _substituteTemplates(
                first.text,
                _LegadoDoc.html(effective),
                pageUrl,
              )
            : legadoEvalCssText(fragment, first.text);
      } else {
        // 纯文本/数字节点：只有 $（整节点）与模板能取，
        // 其余规则取空，不再把整串当字段值上屏。
        final segment = first.text.trim();
        if (segment == r'$' || segment.toLowerCase() == r'@json:$') {
          value = '$effective';
        } else if (segment.contains('{{')) {
          value = await _substituteTemplates(
            segment,
            _docOf('$effective'),
            pageUrl,
          );
        } else {
          value = '';
        }
      }
      for (final segment in segments.skip(1)) {
        final doc = _docOf(value);
        value = segment.isJs
            ? await _evalJsRule(
                await _substituteTemplates(
                  segment.text,
                  doc,
                  pageUrl,
                  jsCode: true,
                ),
                value,
                pageUrl,
              )
            : await _evalFieldSegment(segment.text, doc, pageUrl);
      }
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  /// 发现条目解析：exploreUrl 是 @js: 时先求值拿分类表
  /// （阅读发现页同口径，42/102 内置源是此形；旧实现只画
  /// 一个「全部」，点进去恒第一分类，其余分类永远选不到）。
  /// 求值结果缓存，失败回退静态条目不整站打不开。
  Future<List<({String id, String title, String url})>>? _resolvedEntriesFuture;

  Future<List<({String id, String title, String url})>> _resolvedEntries() {
    final entries = _entries;
    if (entries.length != 1 || !_isJsRule(entries.first.url)) {
      return Future.value(entries);
    }
    return _resolvedEntriesFuture ??= () async {
      try {
        final evaluated = await _evalJsRule(
          _stripJsPrefix(entries.first.url),
          '',
          source.url,
        );
        final parsed = parseLegadoExploreEntries(
          evaluated,
        ).where((e) => !_isJsRule(e.url)).toList();
        if (parsed.isNotEmpty) return parsed;
      } catch (_) {}
      return entries;
    }();
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    final entries = await _resolvedEntries();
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
    final entries = await _resolvedEntries();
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
        sourceKey: _sourceKey,
        sourceName: source.name,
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
      exploreUrl = _prepareUrl(exploreUrl, page: page);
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
    if (_isJsRule(searchUrl)) {
      searchUrl = await legadoEvalJs(
        searchUrl,
        result: '',
        baseUrl: source.url,
        key: query,
        page: 1,
        jsLib: source.jsLib,
        sourceKey: _sourceKey,
        sourceName: source.name,
      );
    }
    // URL 选项：method/body/headers/charset/bodyJs 全认并原样
    // 带进 _fetch（旧实现只拆 POST，charset=gbk 的老站关键词
    // UTF-8 编码查不到书，bodyJs 还被整字段丢弃）。
    if (legadoParseUrlOptions(searchUrl).webView) {
      throw StateError('该源搜索需要网页引擎（webView）加载，当前引擎不支持，建议换源');
    }
    searchUrl = _prepareUrl(searchUrl, key: query, page: 1);
    final url = _resolve(source.url, searchUrl);
    final body = await _fetch(url);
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
    var bookDoc = _docOf(bookBody);
    // ruleBookInfo.init（24/102 内置源）：先跑 init 拿详情数据
    // （APP 接口源靠它现算签名请求回 JSON），字段规则再在
    // init 结果上取；旧实现整条忽略，标题/封面/目录地址全错。
    final initRule = source.ruleBookInfo['init'] ?? '';
    if (initRule.trim().isNotEmpty) {
      try {
        final initValue = await _evalField(initRule, bookDoc, seriesId);
        if (initValue.trim().isNotEmpty) bookDoc = _docOf(initValue);
      } catch (_) {}
    }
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
    if (_isJsRule(replaceRegex)) {
      // replaceRegex 也可以是 @js: 净化脚本（得奇小说即此形，
      // result 是正文、返回净化后正文）；旧实现按 ## 正则段
      // 拆它，整条不执行、广告文案原样进阅读器。
      try {
        final cleaned = await _evalJsRule(
          _stripJsPrefix(replaceRegex),
          text,
          episode.videoId,
        );
        if (cleaned.trim().isNotEmpty) text = cleaned.trim();
      } catch (_) {}
    } else if (replaceRegex.trim().isNotEmpty) {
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
