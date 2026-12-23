import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path_provider/path_provider.dart';

import 'drama_playback.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'js_bridge.dart';
import 'js_xptv_runtime.dart';

/// native 书源（sourceFormat=native，用户 2026-12-23 上传两包
/// 59 源）：search/explore/detail/toc/content 五段，段内或
/// script 函数（stageSearch 等，ctx 入参）或声明式
/// url/list/fields 规则，js 段用 http/cache/ui 宿主 API。
/// 此前壳只认 Legado 字段，这批源导入后名/址全空整批不可用。
bool isNativeBookSource(Map<String, dynamic> raw) =>
    raw['sourceFormat'] == 'native' &&
    '${raw['name'] ?? ''}'.trim().isNotEmpty &&
    '${raw['url'] ?? ''}'.trim().isNotEmpty;

/// native type → 内容类型键，自动分流：text 小说 / comic 漫画 /
/// audio 听书。判不出按小说。
String nativeBookContentTypeKey(Map<String, dynamic> raw) =>
    switch ('${raw['type'] ?? ''}'.trim()) {
      'comic' => 'comic',
      'audio' => 'audio',
      _ => 'novel',
    };

bool nativeBookIsAdult(Map<String, dynamic> raw) =>
    '${raw['group'] ?? ''}'.contains('18+');

class NativeBookSourceClient extends DramaSiteContentClient {
  NativeBookSourceClient(this.siteId, this.raw);

  final String siteId;
  final Map<String, dynamic> raw;

  String get _name => '${raw['name'] ?? ''}';
  String get _type => nativeBookContentTypeKey(raw);

  Map<String, String> get _mediaHeaders {
    final content = raw['content'];
    final headers = <String, String>{};
    if (content is Map && content['mediaHeaders'] is Map) {
      for (final e in (content['mediaHeaders'] as Map).entries) {
        headers['${e.key}'] = '${e.value}';
      }
    }
    if (raw['headers'] is Map) {
      for (final e in (raw['headers'] as Map).entries) {
        headers.putIfAbsent('${e.key}', () => '${e.value}');
      }
    }
    return headers;
  }

  Future<File> _cacheFile() async {
    final dir = await getApplicationSupportDirectory();
    final key = sha256.convert(utf8.encode(siteId)).toString();
    return File('${dir.path}/native_book_cache_$key.json');
  }

  Future<dynamic> _eval(String op, Map<String, dynamic> args) async {
    Map<String, dynamic> cache = {};
    try {
      final file = await _cacheFile();
      if (await file.exists()) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) cache = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    final driver = buildNativeBookDriverScript(
      raw: raw,
      op: op,
      args: args,
      cache: cache,
    );
    final value = await JsBridge.evalRaw(driver, timeoutMs: 90000);
    if (value is Map && value['__jsError'] != null) {
      throw StateError('$_name 执行失败：${value['__jsError']}');
    }
    if (value is Map && value['cache'] is Map) {
      try {
        await (await _cacheFile()).writeAsString(jsonEncode(value['cache']));
      } catch (_) {}
      return value['result'];
    }
    return value;
  }

  String _encodeId(String prefix, Map<String, dynamic> payload) =>
      '$prefix${base64Url.encode(utf8.encode(jsonEncode(payload)))}';

  Map<String, dynamic> _decodeId(String id, String prefix) {
    if (!id.startsWith(prefix)) return {'bookUrl': id, 'url': id};
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(id.substring(prefix.length))),
      );
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return {'bookUrl': id, 'url': id};
  }

  DramaSiteItem _item(dynamic rawItem) {
    final item = rawItem is Map
        ? Map<String, dynamic>.from(rawItem)
        : <String, dynamic>{};
    final author = '${item['author'] ?? ''}';
    final kind = '${item['kind'] ?? ''}';
    return DramaSiteItem(
      id: _encodeId('nativebook://', item),
      title: '${item['name'] ?? item['title'] ?? ''}',
      cover: '${item['coverUrl'] ?? item['cover'] ?? ''}',
      picHeaders: _mediaHeaders,
      remark: [author, kind].where((s) => s.trim().isNotEmpty).join(' · '),
      category: kind,
    );
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    final value = await _eval('menus', {});
    final menus = value is List ? value : const [];
    final out = <DramaSiteCategory>[];
    final seen = <String>{};
    for (final menu in menus) {
      if (menu is! Map) continue;
      final title = '${menu['title'] ?? ''}'.trim();
      final url = '${menu['url'] ?? ''}'.trim();
      if (title.isEmpty || url.isEmpty || !seen.add(url)) continue;
      out.add(DramaSiteCategory(url, title));
    }
    return out.isEmpty ? [const DramaSiteCategory('all', '全部')] : out;
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    final value = await _eval('explore', {
      'url': categoryId == 'all' ? '' : categoryId,
      'page': page,
    });
    final items = [
      for (final item in (value is List ? value : const [])) _item(item),
    ].where((item) => item.title.isNotEmpty).toList();
    return DramaSiteCatalogPage(items: items, hasMore: items.isNotEmpty);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    final value = await _eval('search', {'key': query, 'page': 1});
    return [
      for (final item in (value is List ? value : const [])) _item(item),
    ].where((item) => item.title.isNotEmpty).toList();
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final book = _decodeId(seriesId, 'nativebook://');
    final detailValue = await _eval('detail', {'book': book});
    final merged = <String, dynamic>{...book};
    if (detailValue is Map) {
      for (final e in detailValue.entries) {
        if (e.value != null && '${e.value}'.isNotEmpty) {
          merged['${e.key}'] = e.value;
        }
      }
    }
    final tocValue = await _eval('toc', {'book': merged});
    final chapters = tocValue is List ? tocValue : const [];
    final episodes = <DramaSiteEpisode>[];
    for (final chapter in chapters) {
      if (chapter is! Map) continue;
      final chapterMap = Map<String, dynamic>.from(chapter);
      if ('${chapterMap['url'] ?? ''}'.isEmpty) continue;
      episodes.add(
        DramaSiteEpisode(
          videoId: _encodeId('nativechap://', {
            'book': merged,
            'chapter': chapterMap,
          }),
          title: '${chapterMap['title'] ?? '正文'}',
          seriesId: seriesId,
        ),
      );
    }
    if (episodes.isEmpty) throw StateError('$_name 目录为空');
    return DramaSiteDetail(
      id: seriesId,
      title: '${merged['name'] ?? merged['title'] ?? _name}',
      cover: '${merged['coverUrl'] ?? merged['cover'] ?? ''}',
      picHeaders: _mediaHeaders,
      synopsis: '${merged['intro'] ?? ''}',
      episodes: episodes,
    );
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final payload = _decodeId(episode.videoId, 'nativechap://');
    final book = payload['book'] is Map
        ? Map<String, dynamic>.from(payload['book'] as Map)
        : <String, dynamic>{};
    final chapter = payload['chapter'] is Map
        ? Map<String, dynamic>.from(payload['chapter'] as Map)
        : payload;
    final value = await _eval('content', {'book': book, 'chapter': chapter});
    final data = value is Map ? Map<String, dynamic>.from(value) : {};
    final headers = {..._mediaHeaders};
    if (data['mediaHeaders'] is Map) {
      for (final e in (data['mediaHeaders'] as Map).entries) {
        headers['${e.key}'] = '${e.value}';
      }
    }
    switch (_type) {
      case 'audio':
        final audio = '${data['audio'] ?? ''}'.trim();
        if (!audio.startsWith('http')) {
          throw StateError('${data['mediaError'] ?? '该章节音频地址为空'}');
        }
        return DramaPlaySource(url: audio, headers: headers);
      case 'comic':
        final images = [
          for (final image in (data['images'] is List ? data['images'] : []))
            if ('$image'.startsWith('http')) '$image',
        ];
        if (images.isEmpty) throw StateError('该章节图片地址为空');
        return DramaPlaySource(
          url: 'pics://${images.join('&&')}',
          headers: headers,
        );
      default:
        final text = '${data['text'] ?? ''}'.trim();
        if (text.isEmpty) throw StateError('该章节正文为空');
        return DramaPlaySource(
          url:
              'novel://${jsonEncode({'title': '${data['title'] ?? episode.title}', 'content': text})}',
        );
    }
  }
}

String buildNativeBookDriverScript({
  required Map<String, dynamic> raw,
  required String op,
  Map<String, dynamic> args = const {},
  Map<String, dynamic> cache = const {},
}) {
  return [
    xptvJsPrelude,
    _nativePrelude,
    'var __SRC = ${jsonEncode(raw)};',
    'var __ARGS = ${jsonEncode(args)};',
    'var __CACHE = ${jsonEncode(cache)};',
    '__nativeInit(__SRC, __CACHE);',
    // lib 是表达式 DSL(fn/let/if 无括号)非 JS,由垫片等价实现
    '${raw['js'] ?? ''}',
    _nativeDriver.replaceAll('__OP__', jsonEncode(op)),
  ].join('\n');
}

const String _nativePrelude = r'''
var __nativeRequest = (typeof request === 'function') ? request : null;
var __nativeCacheStore = {};
var vars = {};
var cache = {
  get: function (k) { return __nativeCacheStore[k]; },
  set: function (k, v) { __nativeCacheStore[k] = v; return v; },
  put: function (k, v) { __nativeCacheStore[k] = v; return v; },
  delete: function (k) { delete __nativeCacheStore[k]; }
};
var ui = { toast: function () {}, refreshExplore: function () {},
  emitSearch: function () {} };
var cookie = { get: function () { return ''; },
  getCookie: function () { return ''; } };
function now() { return Date.now(); }
function sleep() {}
function log() {}
function toast() {}
function __nativeInit(src, cacheData) {
  __nativeCacheStore = cacheData || {};
  vars = {};
  (src.vars || []).forEach(function (v) {
    if (v && v.key) vars[v.key] = v.default == null ? '' : v.default;
  });
  if (__nativeCacheStore.__vars) {
    Object.keys(__nativeCacheStore.__vars).forEach(function (k) {
      vars[k] = __nativeCacheStore.__vars[k];
    });
  }
  vars.get = function (k) { return vars[k]; };
  vars.set = function (k, v) { vars[k] = v; return v; };
}
function __absUrl(url, base) {
  var u = String(url == null ? '' : url).trim();
  if (!u || /^[a-z][a-z0-9+.-]*:/i.test(u)) return u;
  var b = String(base || (__SRC && __SRC.url) || '');
  var m = /^(https?:\/\/[^\/]+)(\/.*)?$/i.exec(b);
  if (!m) return u;
  if (u.indexOf('//') === 0) return m[1].split(':')[0] + ':' + u;
  if (u[0] === '/') return m[1] + u;
  var path = (m[2] || '/').replace(/[^\/]*$/, '');
  return m[1] + path + u;
}
function __httpCall(method, url, opt) {
  opt = opt || {};
  var headers = {};
  Object.keys((__SRC && __SRC.headers) || {}).forEach(function (k) {
    headers[k] = __SRC.headers[k];
  });
  Object.keys(opt.headers || {}).forEach(function (k) {
    headers[k] = opt.headers[k];
  });
  var body = opt.body == null ? '' : opt.body;
  if (body && typeof body === 'object') {
    var ct = '';
    Object.keys(headers).forEach(function (k) {
      if (k.toLowerCase() === 'content-type') ct = String(headers[k]);
    });
    body = ct.indexOf('json') >= 0 ? JSON.stringify(body) :
      Object.keys(body).map(function (k) {
        return encodeURIComponent(k) + '=' + encodeURIComponent(body[k]);
      }).join('&');
  }
  var text = '';
  try {
    if (__nativeRequest) {
      text = __nativeRequest({ url: __absUrl(url), method: method,
        headers: headers, body: String(body || '') });
    } else if (typeof fetch === 'function') {
      text = fetch(__absUrl(url));
    }
  } catch (e) { text = ''; }
  text = text == null ? '' : String(text);
  var blocked = text.length > 2 && text.charCodeAt(0) === 1 &&
    text.slice(1, 3) === 'CF';
  if (blocked) text = text.slice(3);
  var ok = !!text && !blocked;
  return { ok: ok, status: ok ? 200 : 0, statusCode: ok ? 200 : 0,
    body: text, headers: {}, url: __absUrl(url),
    error: ok ? '' : '请求失败或被站点拦截',
    json: function () { return JSON.parse(text); },
    text: function () { return text; } };
}
var http = {
  get: function (url, opt) { return __httpCall('GET', url, opt); },
  post: function (url, opt) { return __httpCall('POST', url, opt); },
  request: function (url, opt) {
    opt = opt || {};
    return __httpCall(String(opt.method || 'GET').toUpperCase(), url, opt);
  },
  all: function (list) {
    return (list || []).map(function (item) {
      if (typeof item === 'string') return __httpCall('GET', item, {});
      return __httpCall(String(item.method || 'GET').toUpperCase(),
        item.url, item);
    });
  }
};
// 声明式表达式助手（字段规则 = 表达式里用，源 js 不自带）
function str(v) { return v == null ? '' : String(v); }
function num(v) { var n = Number(v); return isNaN(n) ? 0 : n; }
function int(v) { return Math.trunc(num(v)); }
function len(v) { return v == null ? 0 : (v.length == null ? 0 : v.length); }
function typeOf(v) {
  if (v == null) return 'null';
  if (Array.isArray(v)) return 'list';
  return typeof v;
}
function compact(list) {
  return (list || []).filter(function (v) {
    return v != null && String(v).trim() !== '';
  });
}
function join(list, sep) { return compact(list).join(sep || ''); }
function concat() {
  var out = [];
  for (var i = 0; i < arguments.length; i++) {
    if (Array.isArray(arguments[i])) out = out.concat(arguments[i]);
    else if (arguments[i] != null) out.push(arguments[i]);
  }
  return out;
}
function substring(s, a, b) { return String(s == null ? '' : s).substring(a, b); }
function slice(v, a, b) { return v == null ? v : v.slice(a, b); }
function endsWith(s, suffix) {
  s = String(s == null ? '' : s); suffix = String(suffix || '');
  return s.slice(s.length - suffix.length) === suffix;
}
function replace(s, from, to) {
  return String(s == null ? '' : s).split(String(from)).join(String(to));
}
function replaceText(s, from, to) {
  try { return String(s == null ? '' : s).replace(new RegExp(from, 'g'), to); }
  catch (e) { return replace(s, from, to); }
}
function match(s, pattern, group) {
  try {
    var m = new RegExp(pattern).exec(String(s == null ? '' : s));
    return m ? (m[group || 0] || '') : '';
  } catch (e) { return ''; }
}
function range(n) {
  var out = [];
  for (var i = 0; i < num(n); i++) out.push(i);
  return out;
}
function map(list, fn) { return (list || []).map(fn); }
function list() { return Array.prototype.slice.call(arguments); }
function round(v) { return Math.round(num(v)); }
function urlencode(v) { return encodeURIComponent(str(v)); }
function json(v) {
  if (v && typeof v === 'object') return v;
  try { return JSON.parse(str(v)); } catch (e) { return {}; }
}
function stripHtml(v) {
  return str(v).replace(/<[^>]+>/g, ' ')
    .replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
    .replace(/\s+/g, ' ').trim();
}
function img(v) {
  var s = str(v);
  if (!s) return '';
  if (s.indexOf('//') === 0) return 'https:' + s;
  if (s.indexOf('http://') === 0) return 'https://' + s.slice(7);
  if (s.indexOf('https://') === 0) return s;
  if (__SRC && String(__SRC.url).indexOf('ximalaya') >= 0) {
    return 'https://imagev2.xmcdn.com/' + s;
  }
  return __absUrl(s);
}
function cnt(v) {
  var n = num(v);
  if (n >= 100000000) return (n / 100000000).toFixed(1) + '亿';
  if (n >= 10000) return (n / 10000).toFixed(1) + '万';
  return str(v);
}

function trim(v) { return str(v).trim(); }
function test(v, pattern, flags) {
  try { return new RegExp(pattern, flags || '').test(str(v)); }
  catch (e) { return false; }
}
function startsWith(s, prefix) { return str(s).indexOf(str(prefix)) === 0; }
function indexOf(s, sub) { return str(s).indexOf(str(sub)); }
function split(s, sep) { return str(s).split(sep); }
function lookup(map, key, fallback) {
  return map && map[key] != null ? map[key] : fallback;
}
function lineHost(s) {
  var parts = str(s).split(' ');
  return parts[1] || s;
}
function sc(name) {
  return lookup({ '最新发布': 'mr', '最多爱心': 'tf', '总排行': 'mv',
    '月排行': 'mv_m', '周排行': 'mv_w' }, name, 'mr');
}
function md5(v) {
  try { return createCryptoJS().MD5(str(v)).toString(); }
  catch (e) { return ''; }
}
function dec(b64) {
  try {
    var C = createCryptoJS();
    var keyText = md5('0' + '185Hcomic3PAPP7R');
    var key = C.enc.Utf8.parse(keyText);
    var plain = C.AES.decrypt(str(b64), key,
      { mode: C.mode.ECB, padding: C.pad.Pkcs7 });
    return json(plain.toString(C.enc.Utf8).trim());
  } catch (e) { return null; }
}
function tyCleanName(v) {
  var s = trim(v);
  return test(s, '^(佚名|侠名|无名|未知|不详|无|匿名|anonymous|unknown|null|undefined|暂无|待定)$', 'i') ? '' : s;
}
function tyTitleOrig(v) {
  var o = trim(match(str(v),
    '(?:^|[丨｜|，,、（）()])\\s*([^丨｜|，,。;；、\\s（）()【】\\[\\]0-9]{2,6}?)(?:原著|作品|新作|著)\\s*(?=$|[丨｜|，,、（）()])', 1));
  return test(o, '(团队|工作室|剧社|有声|演播|播讲|主播|制作|出品|影视|动漫|动画|漫画|同名|主演|主役|经典|热播|爆款|大神|霸榜|起点|晋江|系列|口碑|全本|多人|小说|广播|作者)') ? '' : o;
}
function tyOrigName(s) {
  var a = match(str(s), '(?:作者|原著)[:：]\\s*([^，,。;；、|｜\\s]{2,12})', 1);
  var b = match(str(s), '([^，,。;；、|｜\\s]{2,10})著', 1);
  var o = trim(a || b);
  return test(o, '^(佚名|侠名|无名|未知|不详|有声|多人|主播|演播|播讲|全集|完结|经典|精品|小说|有声书)$') ? '' : o;
}
function tyAuthor(a, t, intro, title) {
  var au = tyCleanName(a), te = tyCleanName(t);
  var og = tyTitleOrig(title) || tyOrigName(intro);
  if (au && te && au !== te) return au + '｜' + te;
  if (te) return og && og !== te ? og + '｜' + te : te;
  return au || og || '';
}
function formatDate(v, fmt) {
  var d = new Date(num(v) > 100000000000 ? num(v) :
    (num(v) > 100000000 ? num(v) * 1000 : v));
  if (isNaN(d.getTime())) return str(v);
  function p(n) { return (n < 10 ? '0' : '') + n; }
  return String(fmt || 'yyyy-MM-dd')
    .replace(/yyyy/g, d.getFullYear()).replace(/MM/g, p(d.getMonth() + 1))
    .replace(/dd/g, p(d.getDate())).replace(/HH/g, p(d.getHours()))
    .replace(/mm/g, p(d.getMinutes())).replace(/ss/g, p(d.getSeconds()));
}
''';

const String _nativeDriver = r'''
;(function () {
  var op = __OP__;
  var args = __ARGS || {};
  var book = args.book || {};
  var chapter = args.chapter || {};
  var key = args.key || '';
  var page = args.page || 1;
  var __body = '';
  var __data = null;
  var __item = null;
  var body = '';
  var data = null;
  var item = null;
  var $ = null;
  // default() 是保留字不能作函数声明名，用 globalThis 赋值；
  // 表达式里 default(...) 按全局函数解析。
  var __default = function () {
    for (var i = 0; i < arguments.length; i++) {
      var v = arguments[i];
      if (v != null && String(v).trim() !== '') return v;
    }
    return '';
  };
  function sel(rule) { return __field(rule, null); }
  function __normMenus(menus) {
    if (typeof menus === 'string') {
      return menus.split(/\r?\n/).map(function (line) {
        var cut = line.indexOf('::');
        return cut > 0 ? { title: line.slice(0, cut).trim(),
          url: line.slice(cut + 2).trim() } : null;
      }).filter(function (m) { return m && m.title && m.url; });
    }
    return Array.isArray(menus) ? menus : [];
  }
  function __fn(name) {
    if (typeof globalThis[name] === 'function') return globalThis[name];
    try { var f = eval(name); return typeof f === 'function' ? f : null; }
    catch (e) { return null; }
  }
  function evalExpr(expr, env) {
    env = env || {};
    var $ = env.$ !== undefined ? env.$ : item;
    var data = env.data !== undefined ? env.data : __data;
    var body = env.body !== undefined ? env.body : __body;
    var item = env.item !== undefined ? env.item : __item;
    var locals = env.locals || {};
    // 声明式环境变量：api/mw/dn 由 vars 线路派生（听友/喜马拉雅）
    var api = vars.apiBase || (vars.line ? lineHost(vars.line) : '') ||
      String(__SRC.url || '').replace(/\?.*$/, '');
    var mw = vars.mobileBase || api;
    var dn = vars.audio ? lineHost(vars.audio) : '';
    expr = String(expr).replace(/\bdefault\s*\(/g, '__default(');
    with (locals) { return eval(expr); }
  }
  function evalRule(rule, env) {
    if (rule == null) return '';
    if (typeof rule !== 'string') return rule;
    var text = rule.trim();
    if (text.indexOf('=') === 0) return evalExpr(text.slice(1).trim(), env);
    if (text.indexOf('{{') >= 0) {
      return text.replace(/\{\{([\s\S]*?)\}\}/g, function (m, expr) {
        var v = evalExpr(expr.trim(), env);
        return v == null ? '' : String(v);
      });
    }
    if (text.indexOf('$.') === 0 || text === '$') {
      return evalExpr(text, env);
    }
    return rule;
  }
  function __field(rule, node) {
    if (typeof rule !== 'string') return rule;
    var text = rule.trim();
    if (text.indexOf('=') === 0 || text.indexOf('{{') >= 0 ||
        text.indexOf('$.') === 0 || text === '$') {
      return evalRule(text, { $: node == null ? item : node,
        item: node == null ? item : node });
    }
    // CSS 字段：selector@attr / @text / @href，node 为元素 HTML
    var at = text.lastIndexOf('@');
    if (at >= 0) {
      var selector = text.slice(0, at).trim();
      var attr = text.slice(at + 1).trim();
      var html = node && node.__html ? node.__html : body;
      var $doc = createCheerio().load(html);
      var els = selector ? $doc(selector) : $doc('body').children();
      if (!selector && node && node.__html) els = $doc('body').children();
      if (!els.length) return '';
      if (attr === 'text') return els.first().text().trim();
      if (attr === 'html') return els.first().html() || '';
      var v = els.first().attr(attr) || '';
      if (attr === 'href' || attr === 'src') v = __absUrl(v, book.bookUrl);
      return v;
    }
    return rule;
  }
  function mapFields(fields, node, locals) {
    var out = {};
    Object.keys(fields || {}).forEach(function (k) {
      try {
        var rule = fields[k];
        var v;
        if (typeof rule === 'string' && rule.trim().indexOf('=') === 0) {
          v = evalExpr(rule.trim().slice(1).trim(),
            { $: node, item: node, locals: locals || {} });
        } else {
          v = __field(rule, node);
        }
        out[k] = v == null ? '' : v;
      } catch (e) { out[k] = ''; }
    });
    return out;
  }
  function fetchSection(section, urlOverride) {
    var locals = {};
    var url = urlOverride != null ? urlOverride :
      evalRule(section.url || '', {});
    url = __absUrl(str(url), book.bookUrl);
    if (!url) return locals;
    var headers = {};
    Object.keys(section.headers || {}).forEach(function (k) {
      headers[k] = evalRule(section.headers[k], {});
    });
    var reqBody = section.body;
    if (reqBody && typeof reqBody === 'object') {
      var mapped = {};
      Object.keys(reqBody).forEach(function (k) {
        mapped[k] = evalRule(reqBody[k], {});
      });
      reqBody = mapped;
    } else if (typeof reqBody === 'string') {
      reqBody = evalRule(reqBody, {});
    }
    var r = __httpCall(String(section.method || 'GET').toUpperCase(), url,
      { headers: headers, body: reqBody });
    body = r.body; __body = body;
    try { data = JSON.parse(body); } catch (e) { data = body; } __data = data;
    Object.keys(section['let'] || {}).forEach(function (k) {
      try {
        locals[k] = evalExpr(str(section['let'][k]).replace(/^=/, '').trim(),
          { locals: locals });
      } catch (e) { locals[k] = ''; }
    });
    if (section.fail) {
      var fail = evalRule(section.fail, { locals: locals });
      if (fail) throw new Error(str(fail));
    }
    return locals;
  }
  function listNodes(section, locals) {
    var rule = section.list;
    if (!rule) return [];
    if (typeof rule === 'string' && rule.trim().indexOf('=') === 0) {
      var v = evalExpr(rule.trim().slice(1).trim(), { locals: locals });
      return Array.isArray(v) ? v : (v == null ? [] : [v]);
    }
    if (typeof rule === 'string' && rule.indexOf('$.') === 0) {
      var expr = rule.replace(/\[\*\]/g, '');
      var parts = expr.split('||').map(function (s) { return s.trim(); });
      for (var i = 0; i < parts.length; i++) {
        try {
          var value = evalExpr(parts[i].replace(/\[\*\]/g, ''), {});
          if (Array.isArray(value) && value.length) return value;
          if (value != null && !Array.isArray(value)) return [value];
        } catch (e) {}
      }
      return [];
    }
    var $doc = createCheerio().load(body);
    var els = $doc(rule);
    var out = [];
    els.each(function (i, el) {
      out.push({ __html: $doc.html(el) || '' });
    });
    return out;
  }
  function runSection(name, urlOverride) {
    var section = __SRC[name] || {};
    var menu = args.menu || null;
    if (name === 'explore' && menu) {
      section = Object.assign({}, section, menu);
      if (menu.url) urlOverride = evalRule(menu.url, {});
    }
    var scriptResult;
    var hasScript = section.script &&
      __fn(section.script);
    var declarative = section.url || section.list ||
      (name === 'explore' && urlOverride);
    if (hasScript) {
      scriptResult = __fn(section.script)({
        url: urlOverride || args.url || '', key: key, keyword: key,
        page: page, book: book, chapter: chapter, menu: menu,
        vars: vars, title: menu ? menu.title : ''
      });
    } else if (declarative) {
      var locals = fetchSection(section, urlOverride);
      if (name === 'detail') {
        var detail = section.fields ?
          mapFields(section.fields, data, locals) : {};
        if (section.keep) {
          var keep = mapFields(section.keep, data, locals);
          detail.vars = Object.assign({}, book.vars || {}, keep);
        }
        return detail;
      }
      if (name === 'toc') {
        var chapters = listNodes(section, locals).map(function (node) {
          return section.fields ? mapFields(section.fields, node, locals) :
            node;
        });
        var seen = {};
        chapters.forEach(function (c) { seen[c.url] = true; });
        var nextRule = section.nextUrl;
        for (var round = 0; round < 40 && nextRule; round++) {
          var next = evalRule(nextRule, { locals: locals });
          var urls = Array.isArray(next) ? next : (next ? [next] : []);
          if (!urls.length) break;
          var added = 0;
          for (var u = 0; u < urls.length; u++) {
            var nextUrl = __absUrl(str(urls[u]), book.bookUrl);
            if (!nextUrl || seen['__page__' + nextUrl]) continue;
            seen['__page__' + nextUrl] = true;
            page++;
            var nextLocals = fetchSection(section, nextUrl);
            var more = listNodes(section, nextLocals).map(function (node) {
              return section.fields ?
                mapFields(section.fields, node, nextLocals) : node;
            });
            more.forEach(function (c) {
              if (c.url && !seen[c.url]) { seen[c.url] = true;
                chapters.push(c); added++; }
            });
            locals = nextLocals;
          }
          if (!added && !Array.isArray(next)) break;
          if (Array.isArray(next)) break;
        }
        if (section.reverse) chapters.reverse();
        return chapters;
      }
      var nodes = listNodes(section, locals);
      return nodes.map(function (node) {
        return section.fields ? mapFields(section.fields, node, locals) :
          node;
      });
    } else if (hasScript) {
      scriptResult = __fn(section.script)({
        url: urlOverride || args.url || '', key: key, keyword: key,
        page: page, book: book, chapter: chapter, menu: menu,
        vars: vars, title: menu ? menu.title : ''
      });
    }
    // script + fields：脚本回原始条目，字段规则再映射
    if (section.fields && scriptResult != null) {
      data = scriptResult; __data = data;
      if (Array.isArray(scriptResult)) {
        return scriptResult.map(function (node) {
          item = node; __item = item;
          return mapFields(section.fields, node, {});
        });
      }
      item = scriptResult; __item = item;
      var mapped = mapFields(section.fields, scriptResult, {});
      if (section.keep) {
        mapped.vars = Object.assign({}, book.vars || {},
          mapFields(section.keep, scriptResult, {}));
      }
      return Object.assign({}, scriptResult, mapped);
    }
    return scriptResult;
  }
  try {
    var result;
    if (op === 'menus') {
      var explore = __SRC.explore || {};
      var menus = explore.menus || [];
      if (explore.dynamicMenus && explore.dynamicMenus.script &&
          __fn(explore.dynamicMenus.script)) {
        try {
          menus = __fn(explore.dynamicMenus.script)({
            url: '', key: '', page: 1, book: {}, chapter: {}, vars: vars
          }) || menus;
        } catch (e) {}
      }
result = __normMenus(menus);
    } else if (op === 'explore') {
      var menus2 = [];
      var explore2 = __SRC.explore || {};
      menus2 = explore2.menus || [];
      if (explore2.dynamicMenus && explore2.dynamicMenus.script &&
          __fn(explore2.dynamicMenus.script)) {
        try {
          menus2 = __fn(explore2.dynamicMenus.script)({
            url: '', key: '', page: 1, book: {}, chapter: {}, vars: vars
          }) || menus2;
        } catch (e) {}
      }
      var picked = null;
      menus2 = __normMenus(menus2);
      menus2.forEach(function (menu) {
        if (!picked && menu.url && menu.url === args.url) {
          picked = Object.assign({}, menu);
        }
      });
      if (picked && typeof picked.url === 'string') {
        try { picked.url = str(evalRule(picked.url, {})); } catch (e) {}
      }
      if (!picked && menus2 && menus2.length && !args.url) {
        var first = menus2.filter(function (m) { return m.url; })[0];
        if (first) {
          var firstUrl = first.url;
          try { firstUrl = str(evalRule(firstUrl, {})); } catch (e) {}
          picked = Object.assign({}, first, { url: firstUrl });
        }
      }
      args.menu = picked;
      result = runSection('explore', picked ? picked.url : args.url);
    } else if (op === 'content') {
      var section = __SRC.content || {};
      var locals = {};
      if (section.fetch) {
        Object.keys(section.fetch).forEach(function (name) {
          var spec = section.fetch[name] || {};
          var fetchUrl = __absUrl(str(evalRule(spec.url || '',
            { locals: locals })), book.bookUrl);
          var fetchBody = spec.body;
          if (fetchBody && typeof fetchBody === 'object') {
            var mappedBody = {};
            Object.keys(fetchBody).forEach(function (k) {
              mappedBody[k] = evalRule(fetchBody[k], { locals: locals });
            });
            fetchBody = mappedBody;
          }
          var resp = __httpCall(
            String(spec.method || 'GET').toUpperCase(), fetchUrl,
            { headers: spec.headers || {}, body: fetchBody });
          try { locals[name] = JSON.parse(resp.body); }
          catch (e) { locals[name] = resp.body; }
        });
      }
      Object.keys(section['let'] || {}).forEach(function (k) {
        try {
          locals[k] = evalExpr(str(section['let'][k]).replace(/^=/, '').trim(),
            { locals: locals });
        } catch (e) { locals[k] = ''; }
      });
      var contentData = null;
      if (section.script &&
          __fn(section.script)) {
        contentData = __fn(section.script)({
          url: chapter.url || '', key: key, page: page, book: book,
          chapter: chapter, vars: vars
        });
      } else if (section.url) {
        fetchSection(section);
        contentData = data;
      }
      data = contentData; __data = data;
      item = contentData; __item = item;
      var out = (contentData && typeof contentData === 'object') ?
        Object.assign({}, contentData) : {};
      ['text', 'images', 'audio', 'mediaError'].forEach(function (k) {
        if (section[k]) {
          try {
            out[k] = evalExpr(str(section[k]).replace(/^=/, '').trim(),
              { $: contentData, item: contentData, locals: locals });
          } catch (e) {}
        }
      });
      if (section.mediaHeaders) out.mediaHeaders = section.mediaHeaders;
      result = out;
    } else {
      result = runSection(op);
    }
    __nativeCacheStore.__vars = vars;
    setResult({ result: result == null ? null : result,
      cache: __nativeCacheStore });
  } catch (e) {
    setResult({ __jsError: String((e && e.message) || e) });
  }
})();
''';
