import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';

import 'js_bridge.dart';
import 'js_xptv_runtime.dart';

/// 听书插件包（ShunSources / ebook 同协议）运行层。
///
/// 2026-12-20 用户发 gitee whykan/ssxz 两直链问「这种听书可以
/// 支持吗」：包是 manifest.json + 若干 .js，脚本调全局
/// `registerSource({id,name,url,group,categoryMenus,categoryPage,
/// search,bookDetail,audio})` 注册听书源，源内用 `this.host.*`
/// 宿主 API（getJson/getString/parseHtml/getPref/render/sniff/
/// speak 等）取数，章节 episodes + audio(url) 回音频直链，
/// 电子书包 audio 回 host.speak(正文) 走朗读。
///
/// 壳 QuickJS 桥原生只有 request 信封 + setResult：这里垫
/// host.* 全套（网络走原生 request、parseHtml 复用 XPTV
/// cheerio 垫片、md5/AES 复用 CryptoJS 垫片、prefs/cache
/// 落盘回传），驱动把源的分类/列表/详情/取流映射成 TVBox
/// 形状，听书区既有链（详情目录、番茄听书播放器、记忆
/// 播放）直接吃。登录 Cookie 桥没有：host.cookies 回空，
/// 需登录的源按游客降级，源自己会报登录提示。
class ShunBundle {
  const ShunBundle({
    required this.name,
    required this.version,
    required this.script,
  });

  final String name;
  final String version;

  /// manifest scripts 顺序拼接的整包源码（每源登记行存同一份，
  /// 运行时按 siteKey 挑源）。
  final String script;
}

class ShunSourceInfo {
  const ShunSourceInfo({
    required this.id,
    required this.name,
    this.group = '',
    this.description = '',
  });

  final String id;
  final String name;
  final String group;
  final String description;
}

/// zip 字节是不是听书插件包：有 manifest.json（scripts 数组）
/// 且脚本里有 registerSource。
bool looksLikeShunBundle(List<int> bytes) {
  try {
    return parseShunBundle(bytes) != null;
  } catch (_) {
    return false;
  }
}

ShunBundle? parseShunBundle(List<int> bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) return null;
  final archive = ZipDecoder().decodeBytes(bytes);
  ArchiveFile? manifestFile;
  final scriptsByName = <String, String>{};
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final base = file.name.split('/').last;
    if (base == 'manifest.json') manifestFile = file;
    if (base.toLowerCase().endsWith('.js')) {
      scriptsByName[base] = utf8.decode(
        file.content as List<int>,
        allowMalformed: true,
      );
    }
  }
  if (manifestFile == null) return null;
  final manifest = jsonDecode(
    utf8.decode(manifestFile.content as List<int>, allowMalformed: true),
  );
  if (manifest is! Map) return null;
  final scripts = manifest['scripts'];
  if (scripts is! List || scripts.isEmpty) return null;
  final parts = <String>[];
  for (final name in scripts) {
    final code = scriptsByName['$name'.split('/').last];
    if (code != null && code.trim().isNotEmpty) parts.add(code);
  }
  if (parts.isEmpty) return null;
  final script = parts.join('\n;\n');
  if (!script.contains('registerSource')) return null;
  return ShunBundle(
    name: '${manifest['name'] ?? '听书插件包'}',
    version: '${manifest['version'] ?? ''}',
    script: script,
  );
}

/// 静态抽源清单（JS 桥不可用时导入兜底）：registerSource({id,name,group})
/// 字面量形态。循环注册的源（cms/sites 配置表）静态抽不全，
/// 桥可用时以运行时枚举为准。
List<ShunSourceInfo> extractShunSourcesStatic(String script) {
  final out = <ShunSourceInfo>[];
  final seen = <String>{};
  final pattern = RegExp(
    r"""registerSource\(\{\s*id:\s*'([^']+)'\s*,\s*name:\s*'([^']+)'""",
  );
  for (final match in pattern.allMatches(script)) {
    final id = match.group(1)!;
    if (!seen.add(id)) continue;
    final tail = script.substring(
      match.end,
      (match.end + 300).clamp(0, script.length),
    );
    final group =
        RegExp(r"""group:\s*'([^']*)'""").firstMatch(tail)?.group(1) ?? '';
    out.add(ShunSourceInfo(id: id, name: match.group(2)!, group: group));
  }
  return out;
}

bool looksLikeShunScript(String script) =>
    script.contains('registerSource') &&
    (script.contains('categoryMenus') || script.contains('bookDetail'));

/// 组装驱动：XPTV 垫片（cheerio/CryptoJS）+ host 垫片 +
/// 整包脚本 + 驱动。operation: list/home/category/search/detail/play。
String buildShunDriverScript({
  required String script,
  required String operation,
  String sourceId = '',
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String playId = '',
  Map<String, dynamic> state = const {},
}) {
  final args = <String, dynamic>{
    'op': operation,
    'sourceId': sourceId,
    'tid': tid,
    'page': page,
    'query': query,
    'vodId': vodId,
    'playId': playId,
    'state': state,
  };
  return [
    xptvJsPrelude,
    _shunHostPrelude,
    script,
    _shunDriver.replaceAll('__SHUN_ARGS__', jsonEncode(args)),
  ].join('\n');
}

const String _shunHostPrelude = r'''
// 听书插件包 host.* 垫片：网络走壳原生 request 信封（同步），
// parseHtml 复用 XPTV cheerio，prefs/cache 由驱动 state 进出落盘。
(function () {
  var G = globalThis;
  if (typeof G.global === 'undefined') G.global = G;
  var nativeRequest = (typeof G.request === 'function') ? G.request : null;
  var sources = [];
  G.registerSource = function (src) {
    if (src && src.id) sources.push(src);
  };
  G.__shunSources = sources;
  var state = { prefs: {}, cache: {}, cookies: {} };
  G.__shunSetState = function (s) {
    if (s && typeof s === 'object') {
      state.prefs = s.prefs || {};
      state.cache = s.cache || {};
      state.cookies = s.cookies || {};
    }
  };
  G.__shunGetState = function () { return state; };

  // 原宿主注入的全局取数函数（包内 493 处 str/126 处 int/
  // 108 处 items/15 处 at/13 处 parseJson/23 处 regexInt，
  // 没垫就是央视直播「str is not defined」整源死）：按点路径
  // 取值，数字段认数组下标，取不到回空/0/空数组不抛。
  function atPath(obj, path) {
    if (obj == null) return null;
    if (path == null || path === '') return obj;
    var parts = String(path).split('.'), cur = obj;
    for (var i = 0; i < parts.length; i++) {
      if (cur == null) return null;
      cur = cur[parts[i]];
    }
    return cur == null ? null : cur;
  }
  if (typeof G.at !== 'function') G.at = atPath;
  if (typeof G.str !== 'function') {
    G.str = function (obj, path) {
      var v = atPath(obj, path);
      return v == null ? '' : String(v);
    };
  }
  if (typeof G.int !== 'function') {
    G.int = function (obj, path, def) {
      var v = atPath(obj, path);
      var n = typeof v === 'number' ? Math.trunc(v) : parseInt(String(v), 10);
      return isNaN(n) ? (def === undefined ? 0 : def) : n;
    };
  }
  if (typeof G.items !== 'function') {
    G.items = function (obj, path) {
      var v = atPath(obj, path);
      if (Array.isArray(v)) return v;
      return v == null ? [] : [v];
    };
  }
  if (typeof G.parseJson !== 'function') {
    G.parseJson = function (text) {
      if (text && typeof text === 'object') return text;
      try { return JSON.parse(String(text || '')); } catch (e) { return null; }
    };
  }
  if (typeof G.regexInt !== 'function') {
    G.regexInt = function (text, regex, def) {
      var m = regex.exec(String(text == null ? '' : text));
      if (!m) return def === undefined ? 0 : def;
      var n = parseInt(m[1] !== undefined ? m[1] : m[0], 10);
      return isNaN(n) ? (def === undefined ? 0 : def) : n;
    };
  }

  var DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36';
  var MOBILE_UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

  // Cookie 罐：原生信封通道的 OkHttp 没挂 CookieJar，站点
  // 先回 403 种 Cookie 再刷新（ptcms retry403）/会话 Cookie
  // 全丢，13听书网分类恒 403。罐随 state 落盘跨次调用保留，
  // 响应 Set-Cookie 入罐、后续同域请求自动带、host.cookies
  // 回罐内串（登录判定认它）。
  function hostOf(url) {
    var m = /^[a-zA-Z]+:\/\/([^\/:?#]+)/.exec(String(url || ''));
    return m ? m[1].toLowerCase() : '';
  }
  function jarFor(url) {
    var host = hostOf(url), out = {};
    Object.keys(state.cookies || {}).forEach(function (domain) {
      if (host === domain || host.slice(-domain.length - 1) === '.' + domain) {
        var row = state.cookies[domain] || {};
        Object.keys(row).forEach(function (k) { out[k] = row[k]; });
      }
    });
    return out;
  }
  function cookieHeader(url) {
    var jar = jarFor(url);
    return Object.keys(jar).map(function (k) { return k + '=' + jar[k]; }).join('; ');
  }
  function storeCookies(url, headers) {
    var raw = headers && (headers['set-cookie'] || headers['Set-Cookie']);
    if (!raw) return;
    var host = hostOf(url);
    if (!host) return;
    // 信封把多条 Set-Cookie 以 ", " 连接，Expires 里的逗号
    // 后面不是 cookie 名=，按「, 名=」边界切分。
    String(raw).split(/,\s*(?=[^;,=\s]+=[^;,]*?(?:;|$))/)
      .forEach(function (piece) {
        var seg = piece.split(';'), kv = seg[0], eq = kv.indexOf('=');
        if (eq <= 0) return;
        var name = kv.slice(0, eq).trim(), value = kv.slice(eq + 1).trim();
        var domain = host;
        for (var i = 1; i < seg.length; i++) {
          var dm = /^\s*domain=\.?([^;\s]+)/i.exec(seg[i]);
          if (dm) domain = dm[1].toLowerCase();
        }
        if (!state.cookies[domain]) state.cookies[domain] = {};
        if (value) state.cookies[domain][name] = value;
        else delete state.cookies[domain][name];
      });
  }

  function reqOnce(url, opts) {
    opts = opts || {};
    if (!nativeRequest) throw new Error('当前引擎没有网络宿主函数，无法请求：' + url);
    var headers = {};
    var raw = opts.headers || {};
    Object.keys(raw).forEach(function (k) { headers[k] = String(raw[k]); });
    function hasHeader(name) {
      return Object.keys(headers).some(function (k) {
        return k.toLowerCase() === name;
      });
    }
    if (!hasHeader('user-agent')) {
      headers['User-Agent'] = opts.desktop ? DESKTOP_UA : MOBILE_UA;
    }
    if (!hasHeader('accept-language')) {
      headers['Accept-Language'] = 'zh-CN,zh;q=0.9,en;q=0.8';
    }
    if (!hasHeader('accept')) {
      headers['Accept'] = 'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8';
    }
    var originMatch = /^([a-zA-Z]+:\/\/[^\/]+)/.exec(String(url || ''));
    if (originMatch && !hasHeader('referer')) {
      headers['Referer'] = originMatch[1] + '/';
    }
    if (opts.contentType && !hasHeader('content-type')) {
      headers['Content-Type'] = opts.contentType;
    }
    var jarCookie = cookieHeader(url);
    if (jarCookie) {
      var given = '';
      Object.keys(headers).forEach(function (k) {
        if (k.toLowerCase() === 'cookie') given = headers[k];
      });
      var merged = {};
      (jarCookie + (given ? '; ' + given : '')).split(';').forEach(function (p) {
        var eq = p.indexOf('=');
        if (eq > 0) merged[p.slice(0, eq).trim()] = p.slice(eq + 1).trim();
      });
      headers['Cookie'] = Object.keys(merged)
        .map(function (k) { return k + '=' + merged[k]; }).join('; ');
    }
    var body = opts.body;
    if (body !== undefined && body !== null && typeof body !== 'string') {
      body = JSON.stringify(body);
    }
    var request = {
      url: String(url),
      method: String(opts.method || (body !== undefined && body !== null ? 'POST' : 'GET')),
      headers: headers,
      __hopeEnvelope: 1,
      timeoutMs: opts.timeout || opts.timeoutMs || 0,
      followRedirects: opts.followRedirects !== false
    };
    if (body !== undefined && body !== null) request.body = body;
    var rawResp = nativeRequest(request);
    var env = null;
    try { env = JSON.parse(rawResp); } catch (e) { env = null; }
    if (!env || env.ok !== true) {
      var err = new Error((env && env.error) || ('网络请求失败：' + url));
      // 原生被盾拦截时信封不带状态码，按 403 回，源内
      // retry403/cfPage 才能走带 Cookie/过盾重试。
      err.status = (env && env.status) ||
        (/拦截|验证|blocked/i.test(err.message) ? 403 : 0);
      throw err;
    }
    storeCookies(env.url || String(url), env.headers || {});
    return {
      body: env.body || '',
      status: env.status || 0,
      headers: env.headers || {},
      url: env.url || String(url)
    };
  }

  function getString(url, opts) {
    var r = reqOnce(url, opts);
    if (r.status === 403 || r.status === 503) {
      // 先带刚种下的 Cookie 原样重试一次（ptcms 口径），
      // 还 403 再换另一端 UA 重试（桌面/手机互换）。
      r = reqOnce(url, opts);
      if (r.status === 403 || r.status === 503) {
        var flipped = {};
        Object.keys(opts || {}).forEach(function (k) { flipped[k] = opts[k]; });
        flipped.desktop = !(opts && opts.desktop);
        var retry = reqOnce(url, flipped);
        if (retry.status < 400) r = retry;
      }
    }
    if (r.status >= 400) {
      var err = new Error('HTTP ' + r.status + '：' + url);
      err.status = r.status;
      throw err;
    }
    return r.body;
  }

  function abs(base, href) {
    href = String(href == null ? '' : href).trim();
    if (!href) return '';
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(href)) return href;
    if (href.indexOf('//') === 0) {
      var proto = /^([a-zA-Z]+):/.exec(String(base || ''));
      return (proto ? proto[1] : 'https') + ':' + href;
    }
    var m = /^([a-zA-Z]+:\/\/[^\/]+)(\/[^?#]*)?/.exec(String(base || ''));
    if (!m) return href;
    if (href.charAt(0) === '/') return m[1] + href;
    var path = m[2] || '/';
    var dir = path.slice(0, path.lastIndexOf('/') + 1);
    var joined = dir + href;
    var parts = joined.split('/'), out = [];
    parts.forEach(function (p) {
      if (p === '..') out.pop();
      else if (p !== '.') out.push(p);
    });
    return m[1] + out.join('/');
  }

  function nodeWrap($, wrap, base) {
    function self() { return wrap; }
    return {
      exists: function () { return wrap.length > 0; },
      text: function () { return wrap.text().replace(/\s+/g, ' ').trim(); },
      ownText: function () {
        var el = wrap._els && wrap._els[0];
        if (!el) return '';
        return (el.children || [])
          .filter(function (c) { return c.type === 'text'; })
          .map(function (c) { return c.text || ''; })
          .join(' ').replace(/\s+/g, ' ').trim();
      },
      html: function () { return wrap.html() || ''; },
      outerHtml: function () {
        var el = wrap._els && wrap._els[0];
        if (!el || el.type !== 'element') return wrap.html() || '';
        var attrs = Object.keys(el.attrs || {}).map(function (k) {
          return ' ' + k + '="' + String(el.attrs[k]).replace(/"/g, '&quot;') + '"';
        }).join('');
        return '<' + el.tag + attrs + '>' + (wrap.html() || '') + '</' + el.tag + '>';
      },
      tag: function () {
        var el = wrap._els && wrap._els[0];
        return el && el.tag ? String(el.tag).toLowerCase() : '';
      },
      byId: function (id) {
        return nodeWrap($, wrap.find('#' + String(id)), base);
      },
      attr: function (name) {
        var v = wrap.attr(name);
        return v == null ? '' : String(v);
      },
      absUrl: function (name) {
        var v = wrap.attr(name);
        return v == null || v === '' ? '' : abs(base, v);
      },
      first: function (sel) {
        if (!sel) return nodeWrap($, wrap.first(), base);
        return nodeWrap($, wrap.find(sel).first(), base);
      },
      select: function (sel) {
        var found = wrap.find(sel);
        var out = [];
        for (var i = 0; i < found.length; i++) {
          out.push(nodeWrap($, found.eq(i), base));
        }
        return out;
      },
      parent: function () { return nodeWrap($, wrap.parent(), base); },
      children: function (sel) {
        var kids = wrap.children(sel);
        var out = [];
        for (var i = 0; i < kids.length; i++) out.push(nodeWrap($, kids.eq(i), base));
        return out;
      },
      _wrap: self
    };
  }

  function parseHtml(html, base) {
    var $ = G.createCheerio().load(String(html || ''));
    var root = $.root();
    var doc = nodeWrap($, root, base || '');
    return doc;
  }

  function htmlDecode(text) {
    return String(text == null ? '' : text)
      .replace(/<br\s*\/?>/gi, '\n')
      .replace(/<\/p>/gi, '\n')
      .replace(/<[^>]+>/g, '')
      .replace(/&nbsp;/gi, ' ')
      .replace(/&amp;/gi, '&')
      .replace(/&lt;/gi, '<')
      .replace(/&gt;/gi, '>')
      .replace(/&quot;/gi, '"')
      .replace(/&#39;|&apos;/gi, "'")
      .replace(/&#(\d+);/g, function (m, n) { return String.fromCodePoint(Number(n)); })
      .replace(/&#x([0-9a-fA-F]+);/g, function (m, n) { return String.fromCodePoint(parseInt(n, 16)); });
  }

  var crypto = null;
  function cryptoJs() {
    if (!crypto) crypto = G.createCryptoJS();
    return crypto;
  }

  G.__shunHost = {
    getString: getString,
    // 原宿主 getHtml 回解析后的文档节点（Shun.getDoc 直接
    // doc.select/doc.first），回字符串整批源 not a function。
    getHtml: function (url, opts) {
      return parseHtml(getString(url, opts), url);
    },
    getJson: function (url, opts) {
      var text = getString(url, opts);
      try { return JSON.parse(text); }
      catch (e) { throw new Error('接口返回不是 JSON：' + url); }
    },
    getStrings: function (urls, opts) {
      // opts 可以是逐 URL 的选项数组（云听签名请求），
      // 第三参并发数同步引擎串行执行忽略。
      return (urls || []).map(function (url, i) {
        try {
          return getString(url, Array.isArray(opts) ? opts[i] : opts);
        } catch (e) { return null; }
      });
    },
    fetch: function (url, opts) { return reqOnce(url, opts); },
    status: function (url, opts) {
      try { return reqOnce(url, opts).status; }
      catch (e) { return e.status || 0; }
    },
    finalUrl: function (url, opts) {
      try { return reqOnce(url, opts).url; } catch (e) { return String(url); }
    },
    parseHtml: parseHtml,
    htmlDecode: htmlDecode,
    // 无 WebView 渲染桥：普通请求拿页再 parse，CF 验证页 parse
    // 不出就如实抛错，源自己报验证未通过。
    render: function (url, opts) {
      opts = opts || {};
      var html = getString(url, opts);
      if (typeof opts.parse === 'function') {
        var parsed = opts.parse(html);
        if (parsed === '' || parsed == null) {
          throw new Error('页面需要浏览器验证，当前引擎过不了：' + url);
        }
        return parsed;
      }
      return html;
    },
    sniff: function (url, opts) {
      var html = getString(url, opts);
      var m = /https?:\/\/[^\s"'<>]+\.(?:m3u8|mp3|m4a|mp4|aac|ogg|flac)(?:\?[^\s"'<>]*)?/i.exec(html);
      if (!m) throw new Error('页面里没嗅探到音频地址：' + url);
      return m[0].replace(/\\\//g, '/');
    },
    // Cookie 罐回读：站点种下的会话/校验 Cookie 在罐里，
    // 登录判定认它；真登录 Cookie 桥仍未接，游客降级。
    cookies: function (url) { return cookieHeader(url || ''); },
    getPref: function (key, def) {
      return Object.prototype.hasOwnProperty.call(state.prefs, key)
        ? state.prefs[key] : (def === undefined ? '' : def);
    },
    setPref: function (key, value) { state.prefs[key] = value; },
    readCache: function (key) {
      var row = state.cache[key];
      return row ? String(row.v || '') : '';
    },
    writeCache: function (key, value) {
      state.cache[key] = { v: String(value), t: Date.now() };
    },
    cacheAge: function (key) {
      var row = state.cache[key];
      return row ? (Date.now() - (row.t || 0)) : -1;
    },
    progress: function () {},
    log: function () {
      if (typeof console !== 'undefined' && console.log) {
        console.log('[shun] ' + Array.prototype.map.call(arguments, String).join(' '));
      }
    },
    toast: function () {},
    sleep: function () {},
    uuid: function () {
      return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function (c) {
        var r = Math.random() * 16 | 0;
        return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16);
      });
    },
    userAgent: function () { return MOBILE_UA; },
    webViewUA: function () { return MOBILE_UA; },
    md5: function (text) {
      var C = cryptoJs();
      return C.MD5(String(text)).toString(C.enc.Hex);
    },
    base64Decode: function (text) {
      var C = cryptoJs();
      return C.enc.Base64.parse(String(text)).toString(C.enc.Utf8);
    },
    base64Encode: function (text) {
      var C = cryptoJs();
      return C.enc.Utf8.parse(String(text)).toString(C.enc.Base64);
    },
    aesEcbDecrypt: function (cipher, key) {
      var C = cryptoJs();
      var decrypted = C.AES.decrypt(
        String(cipher),
        C.enc.Utf8.parse(String(key)),
        { mode: C.mode.ECB, padding: C.pad.Pkcs7 }
      );
      return decrypted.toString(C.enc.Utf8);
    },
    speak: function (text) { return { __shunSpeak: String(text || '') }; },
    playsAnyDownload: true
  };
})();
''';

const String _shunDriver = r'''
;(function () {
  var args = __SHUN_ARGS__;
  function clean(s) { return String(s == null ? '' : s).replace(/[$#]/g, ' ').trim(); }
  function bookItem(book) {
    if (!book) return null;
    var id = String(book.bookUrl || book.url || book.id || '');
    var name = String(book.title || book.name || '');
    if (!id || !name) return null;
    return {
      vod_id: id,
      vod_name: name,
      vod_pic: String(book.coverUrl || book.cover || book.pic || ''),
      vod_remarks: String(book.artist || book.author || book.status || ''),
      vod_year: '',
      type_name: '听书·' + String(book.group || '')
    };
  }
  function bookList(result) {
    var books = (result && result.books) || result || [];
    var list = [];
    (Array.isArray(books) ? books : []).forEach(function (b) {
      var item = bookItem(b);
      if (item) list.push(item);
    });
    return list;
  }
  try {
    globalThis.__shunSetState(args.state || {});
    var sources = globalThis.__shunSources || [];
    var host = globalThis.__shunHost;
    sources.forEach(function (s) { s.host = host; });
    var result;
    if (args.op === 'list') {
      result = {
        list: sources.map(function (s) {
          return {
            id: String(s.id || ''),
            name: String(s.name || ''),
            group: String(s.group || ''),
            description: String(s.description || '')
          };
        })
      };
    } else {
      var src = null;
      for (var i = 0; i < sources.length; i++) {
        if (String(sources[i].id) === String(args.sourceId)) { src = sources[i]; break; }
      }
      if (!src) throw new Error('听书插件包里没有这个源：' + args.sourceId);
      if (args.op === 'home') {
        var menus = [];
        if (typeof src.categoryMenus === 'function') {
          try { menus = src.categoryMenus() || []; } catch (e) {
            // 菜单要现抓首页的源（悦听吧等）抓不到时回落
            // 站点首页一个分类，列表还能进，不整源判死。
            if (src.url) {
              menus = [{ title: '分类', tabs: [{ title: '全部', url: String(src.url) }] }];
            } else throw e;
          }
        }
        var classes = [], firstTab = '';
        (menus || []).forEach(function (menu) {
          (menu.tabs || []).forEach(function (tab) {
            var title = String(tab.title || '');
            var url = String(tab.url == null ? '' : tab.url);
            if (!title) return;
            if (!firstTab && url) firstTab = url;
            classes.push({
              type_id: url || title,
              type_name: (menu.title && menus.length > 1)
                ? (String(menu.title) + '·' + title) : title
            });
          });
        });
        var homeList = [];
        if (firstTab && typeof src.categoryPage === 'function') {
          try { homeList = bookList(src.categoryPage(firstTab)); } catch (e) {}
        }
        result = { 'class': classes, list: homeList };
      } else if (args.op === 'category') {
        if (typeof src.categoryPage !== 'function') {
          throw new Error('这个听书源不支持分类浏览');
        }
        var url = String(args.tid || '');
        var pageResult = src.categoryPage(url);
        var page = Number(args.page || 1);
        var guard = 0;
        while (page > 1 && pageResult && pageResult.nextUrl && guard < 50) {
          pageResult = src.categoryPage(String(pageResult.nextUrl));
          page--; guard++;
        }
        result = {
          list: bookList(pageResult),
          page: Number(args.page || 1),
          pagecount: (pageResult && pageResult.totalPage) || Number(args.page || 1)
        };
      } else if (args.op === 'search') {
        if (typeof src.search !== 'function') {
          throw new Error('这个听书源不支持搜索');
        }
        result = { list: bookList(src.search(String(args.query || ''), Number(args.page || 1))) };
      } else if (args.op === 'detail') {
        if (typeof src.bookDetail !== 'function') {
          throw new Error('这个听书源不支持详情目录');
        }
        var detail = src.bookDetail(String(args.vodId || ''), true, true) || {};
        var episodes = detail.episodes || [];
        var playUrls = episodes.map(function (ep, idx) {
          var title = clean(ep.title || ('第' + (idx + 1) + '集')) || ('第' + (idx + 1) + '集');
          // 集地址常带 #ting= 等片段，TVBox 选集串以 # 分集、
          // $ 分标题，裸拼会被切碎（悦听吧章节地址格式不正确），
          // 编码后 play 动作再解码，自闭环。
          return title + '$' + encodeURIComponent(String(ep.url || ''));
        }).filter(function (row) { return row.split('$')[1]; });
        if (!playUrls.length) throw new Error('这个源没有给出章节目录');
        result = {
          list: [{
            vod_id: String(args.vodId || ''),
            vod_name: String(detail.title || detail.name || src.name || ''),
            vod_pic: String(detail.coverUrl || detail.cover || ''),
            vod_remarks: String(detail.status || ''),
            vod_actor: String(detail.artist || ''),
            vod_director: String(detail.author || ''),
            vod_content: String(detail.intro || detail.description || ''),
            vod_play_from: '听书',
            vod_play_url: playUrls.join('#')
          }]
        };
      } else if (args.op === 'play') {
        if (typeof src.audio !== 'function') {
          throw new Error('这个听书源不支持取流播放');
        }
        var playId = String(args.playId || '');
        try { playId = decodeURIComponent(playId); } catch (e) {}
        var audio = src.audio(playId);
        if (audio && typeof audio === 'object' && audio.__shunSpeak) {
          result = {
            url: 'novel://' + JSON.stringify({
              title: '',
              content: String(audio.__shunSpeak || '')
            }),
            header: {}
          };
        } else if (typeof audio === 'string') {
          result = { url: audio, header: {} };
        } else if (audio && typeof audio === 'object') {
          result = {
            url: String(audio.url || ''),
            header: audio.headers || audio.header || {}
          };
        } else {
          throw new Error('这个源没有给出音频地址');
        }
        if (!result.url) throw new Error('这个源没有给出音频地址');
      } else {
        throw new Error('未知听书插件动作：' + args.op);
      }
    }
    result.__state = globalThis.__shunGetState();
    setResult(result);
  } catch (e) {
    setResult({
      __jsError: String((e && e.message) || e),
      __state: globalThis.__shunGetState ? globalThis.__shunGetState() : {}
    });
  }
})();
''';

/// prefs/cache 落盘文件（按登记行 id 分开，登录信息与书目缓存
/// 跨次调用保留）。
Future<File> _shunStateFile(String registryId) async {
  final directory = await getApplicationSupportDirectory();
  final dir = Directory('${directory.path}/imported_js');
  if (!await dir.exists()) await dir.create(recursive: true);
  final safe = registryId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  return File('${dir.path}/shun_state_$safe.json');
}

/// 调一次听书插件源动作，返回 TVBox 形状 Map。
Future<Map<String, dynamic>> callShunSource({
  required String script,
  required String sourceId,
  required String operation,
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String playId = '',
  String registryId = '',
  int timeoutMs = 60000,
}) async {
  Map<String, dynamic> state = const {};
  File? stateFile;
  if (registryId.isNotEmpty) {
    try {
      stateFile = await _shunStateFile(registryId);
      if (await stateFile.exists()) {
        final decoded = jsonDecode(await stateFile.readAsString());
        if (decoded is Map) state = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
  }
  final driver = buildShunDriverScript(
    script: script,
    operation: operation,
    sourceId: sourceId,
    tid: tid,
    page: page,
    query: query,
    vodId: vodId,
    playId: playId,
    state: state,
  );
  final raw = await JsBridge.evalRaw(driver, timeoutMs: timeoutMs);
  if (raw is! Map) throw StateError('听书插件源返回无法解析：$raw');
  final result = Map<String, dynamic>.from(raw);
  final nextState = result.remove('__state');
  if (stateFile != null && nextState is Map) {
    try {
      await stateFile.writeAsString(jsonEncode(nextState));
    } catch (_) {}
  }
  if (result['__jsError'] != null) {
    throw StateError('听书插件源执行失败：${result['__jsError']}');
  }
  return result;
}

/// 运行时枚举整包源清单（桥不可用回静态抽取）。
Future<List<ShunSourceInfo>> enumerateShunSources(String script) async {
  try {
    final result = await callShunSource(
      script: script,
      sourceId: '',
      operation: 'list',
      timeoutMs: 30000,
    );
    final rows = result['list'];
    if (rows is List && rows.isNotEmpty) {
      return [
        for (final row in rows)
          if (row is Map && '${row['id'] ?? ''}'.isNotEmpty)
            ShunSourceInfo(
              id: '${row['id']}',
              name: '${row['name'] ?? row['id']}',
              group: '${row['group'] ?? ''}',
              description: '${row['description'] ?? ''}',
            ),
      ];
    }
  } catch (_) {}
  return extractShunSourcesStatic(script);
}
