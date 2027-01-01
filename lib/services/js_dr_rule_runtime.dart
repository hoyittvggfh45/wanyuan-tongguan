import 'dart:convert';

import 'js_bridge.dart';
import 'js_catvod_runtime.dart';

/// dr2 / ds 规则源运行层（2026-12-30 用户导入 GetAV-ds.js 报
/// 「JS spider does not provide categoryContent」令适配这种源）。
///
/// 这类源（drpy2 / drpyS 生态）不导出 TVBox 方法，只给一个
/// `var rule = { title, host, homeUrl, url, searchUrl, detailUrl,
/// class_name, class_url, headers, 推荐, 一级, 二级, 搜索, lazy }`
/// 规则对象，`@header` 里声明 `lang:'ds'|'dr2'`。旧链路静态
/// 认出形态却没有引擎，落到经典 JS 驱动找 categoryContent
/// 必抛错。本层只做协议适配、不改源文件：
///
/// - home：class_name/class_url（& 分隔）或 class_parse 抽分类；
/// - homeVod/category/search：规则字段可以是 async 函数
///   （`this.input` 是拼好的地址、全局 `request(url,opts)`
///   回正文）、`js:` 代码串（设 VODS/VOD）、选择器 DSL 串
///   （`列表;标题;封面;备注;链接`）、`*` 复用一级；
/// - detail：二级函数回 vod 对象、DSL 串按字段抽、缺失时
///   抓详情页抽直链兜底；
/// - play：lazy 函数回 {parse,url,header}，缺失按 play_parse
///   与 rule.headers 直给。
///
/// 宿主全局按 drpy 契约补：$js.toString(fn)（dr2 版在
/// rule 定义期就调用、把函数体转成 js: 代码串，须在源脚本
/// 之前定义）、request/fetch/get/post（走原生 request
/// 同步通道同步回正文——dr2 版同步用、ds 版 await 同步值
/// 同样成立）、setResult/VOD/VODS/input 改写回结果、
/// pdfa/pdfh/pd（原生
/// Jsoup 桥）、log/print、urljoin、base64Encode/Decode、
/// md5/sha1/sha256（垫片 CryptoJS 有才有）、getVar/putVar
/// （单次 eval 内仓，不跨调用持久——与 dr3 同边界）、
/// MOBILE_UA/PC_UA、ENV。预处理/hostJs 若是函数或 js: 串
/// 在每次调用前先跑（host 动态域名靠它）。
///
/// 已知边界（如实标注）：每次调用新 QuickJS eval，规则内
/// 缓存/变量不跨调用保留；筛选 filter 只透传结构不做
/// fyfilter 拼装（壳分类页不带筛选，见用户定版）；DSL
/// 二级只认常见字段序，复杂线路 DSL 抽不到时如实回空
/// 线路由详情页报无线路，不编造。

/// 源码是不是 dr2/ds 规则形态（与 js_spider_package 的
/// analyzeJsSpider 同口径，此处独立实现避免运行层依赖
/// 静态层成环）：lang 声明 ds/dr2，或 var rule 对象带
/// 推荐/一级/二级/class_name 任一规则字段。
bool isDrRuleScript(String script) {
  final code = script;
  if (RegExp(r'''lang\s*:\s*['"](?:ds|dr2)['"]''').hasMatch(code)) {
    return true;
  }
  if (!RegExp(r'\bvar\s+rule\s*=\s*\{').hasMatch(code)) return false;
  return code.contains('class_name') ||
      code.contains('一级') ||
      code.contains('二级') ||
      code.contains('推荐');
}

/// 组装一次 dr 规则调用的完整脚本：捕获原生宿主函数 +
/// Node 兼容垫片 + 源脚本 + 驱动。Node 全链验证台从本
/// 文件按标记抽取驱动原文复用同一份文本。
String buildDrRuleDriverScript({
  required String script,
  required String operation,
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String flag = '',
  String playId = '',
  Map<String, String> params = const {},
  String ext = '',
}) {
  const operations = {
    'home',
    'homeVod',
    'category',
    'detail',
    'play',
    'search',
    'proxy',
  };
  if (!operations.contains(operation)) {
    throw ArgumentError('未知 dr 规则动作：$operation');
  }
  Object? extValue = ext;
  final extTrimmed = ext.trim();
  if (extTrimmed.startsWith('{') || extTrimmed.startsWith('[')) {
    try {
      extValue = jsonDecode(extTrimmed);
    } catch (_) {
      extValue = ext;
    }
  }
  final args = <String, dynamic>{
    'tid': tid,
    'page': page,
    'query': query,
    'vodId': vodId,
    'flag': flag,
    'playId': playId,
    'params': params,
    'ext': extValue,
  };
  return [
    // 原生全局先捕获：垫片可能改写 fetch/request，规则的
    // request 必须走原生同步通道拿正文与过盾升级链。
    'var __drNativeRequest = (typeof request === "function") ? request : null;',
    'var __drNativeFetch = (typeof fetch === "function") ? fetch : null;',
    'var __drNativePdfa = (typeof pdfa === "function") ? pdfa : null;',
    'var __drNativePdfh = (typeof pdfh === "function") ? pdfh : null;',
    'var __drNativePd = (typeof pd === "function") ? pd : null;',
    'var __drNativePrint = (typeof print === "function") ? print '
        ': ((typeof log === "function") ? log : null);',
    nodeCompatPrelude,
    drRuleHostPrelude,
    script,
    drRuleDriverTemplate
        .replaceAll('__DR_OP__', operation)
        .replaceAll('__DR_ARGS__', jsonEncode(args)),
  ].join('\n');
}

/// 源脚本之前的宿主前置：dr2 规则在 rule 定义期就调用
/// `$js.toString(() => {...})` 把函数体转成 js: 代码串
/// （2026-12-31 GetAV-dr2 真机报 '$js' is not defined
/// 定根：驱动全局在源脚本之后才定义、定义期引用不到）。
/// 同时把定义期可能引用的 UA/ENV 常量前置。源脚本自己
/// 定义了同名全局时不覆盖（typeof 守卫）。
const String drRuleHostPrelude = r'''
var $js = (typeof $js !== 'undefined' && $js) ? $js : {
  toString: function (fn) {
    if (typeof fn !== 'function') return String(fn);
    var src = fn.toString().trim();
    var arrow = src.indexOf('=>');
    if (arrow >= 0) {
      var rest = src.slice(arrow + 2).trim();
      if (rest.charAt(0) !== '{') return 'js:return (' + rest + ');';
    }
    var open = src.indexOf('{');
    var close = src.lastIndexOf('}');
    if (open < 0 || close <= open) return 'js:' + src;
    return 'js:' + src.slice(open + 1, close);
  }
};
if (typeof MOBILE_UA === 'undefined') {
  var MOBILE_UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) ' +
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
}
if (typeof PC_UA === 'undefined') {
  var PC_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
}
if (typeof ENV === 'undefined') { var ENV = {}; }
''';

// __DR_RULE_DRIVER_BEGIN__
/// 驱动模板：占位符 __DR_OP__ / __DR_ARGS__ 由组装方替换。
/// 结果经原生桥 setResult 回传，async 抛错经 __jsError 带诊断。
const String drRuleDriverTemplate = r'''
;(async function () {
  var __args = __DR_ARGS__;
  var G = globalThis;
  function __str(v) { return v === undefined || v === null ? '' : String(v); }
  function __log() {
    var text = Array.prototype.map.call(arguments, function (v) {
      return typeof v === 'string' ? v : JSON.stringify(v);
    }).join(' ');
    if (typeof __drNativePrint === 'function') {
      try { __drNativePrint('[dr] ' + text); } catch (e) {}
    } else if (typeof console !== 'undefined' && console.log) {
      console.log('[dr] ' + text);
    }
  }
  // ---- 宿主全局（drpy 契约）----
  function __bodyOf(opts, headers) {
    var body = opts.body !== undefined ? opts.body : opts.data;
    if (body === undefined || body === null) return '';
    if (typeof body === 'string') return body;
    if (typeof body === 'object') {
      var ct = '';
      Object.keys(headers).forEach(function (k) {
        if (k.toLowerCase() === 'content-type') ct = headers[k];
      });
      if (ct.indexOf('json') >= 0) return JSON.stringify(body);
      if (!ct) headers['Content-Type'] = 'application/x-www-form-urlencoded';
      return Object.keys(body).map(function (k) {
        return encodeURIComponent(k) + '=' + encodeURIComponent(String(body[k]));
      }).join('&');
    }
    return String(body);
  }
  function __reqSync(url, opts) {
    opts = opts || {};
    if (typeof url === 'object' && url !== null) {
      opts = Object.assign({}, url, opts);
      url = opts.url;
    }
    url = __abs(__str(url));
    if (typeof __drNativeRequest !== 'function') {
      throw new Error('当前引擎没有网络宿主函数，无法请求：' + url);
    }
    var headers = {};
    var base = (__rule && __rule.headers) || {};
    Object.keys(base).forEach(function (k) { headers[k] = String(base[k]); });
    var rawHeaders = opts.headers || {};
    Object.keys(rawHeaders).forEach(function (k) {
      headers[k] = String(rawHeaders[k]);
    });
    var body = __bodyOf(opts, headers);
    var method = String(opts.method ||
      (body ? 'POST' : 'GET')).toUpperCase();
    var text = __drNativeRequest({
      url: url,
      method: method,
      headers: headers,
      body: body,
      timeoutMs: Number(opts.timeout || opts.timeoutMs ||
        (__rule && __rule.timeout) || 0) || 0
    });
    text = typeof text === 'string' ? text : __str(text);
    if (text.length > 2 && text.charCodeAt(0) === 1 &&
        text.slice(1, 3) === 'CF') {
      throw new Error('这个站被 Cloudflare 盾挡住了（不是规则本身的问题），需要过盾中转才能取到内容');
    }
    if (opts.withHeaders) {
      // 原生请求层不回响应头：如实给空头表（与海阔路同口径）。
      return JSON.stringify({ body: text, headers: {} });
    }
    return text;
  }
  // drpy 契约 request 同步回正文：dr2 版同步用（html.length
  // 直接判），ds 版 await 同步值同样成立，不包 Promise。
  G.request = function (url, opts) { return __reqSync(url, opts); };
  G.fetch = function (url, opts) { return __reqSync(url, opts); };
  G.get = function (url, headers) {
    return __reqSync(url, { method: 'GET', headers: headers || {} });
  };
  G.post = function (url, body, opts) {
    opts = opts || {};
    return __reqSync(url, {
      method: 'POST',
      headers: opts.headers || {},
      body: body
    });
  };
  G.log = __log;
  G.print = __log;
  if (typeof G.pdfa !== 'function' && typeof __drNativePdfa === 'function') {
    G.pdfa = __drNativePdfa;
  }
  if (typeof G.pdfh !== 'function' && typeof __drNativePdfh === 'function') {
    G.pdfh = __drNativePdfh;
  }
  if (typeof G.pd !== 'function' && typeof __drNativePd === 'function') {
    G.pd = __drNativePd;
  }
  function __joinUrl(base, rel) {
    var b = __str(base), r = __str(rel);
    if (!r) return b;
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(r)) return r;
    if (r.indexOf('//') === 0) {
      var m = b.match(/^([a-zA-Z][a-zA-Z0-9+.-]*:)/);
      return (m ? m[1] : 'https:') + r;
    }
    if (r.charAt(0) === '/') {
      var o = b.match(/^([a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\/]+)/);
      return (o ? o[1] : '') + r;
    }
    var cut = b.indexOf('?');
    var head = cut >= 0 ? b.substring(0, cut) : b;
    var slash = head.lastIndexOf('/');
    if (slash < 0) return b + '/' + r;
    return head.substring(0, slash + 1) + r;
  }
  G.urljoin = __joinUrl;
  G.joinUrl = __joinUrl;
  var __vars = {};
  G.getVar = function (k, fb) {
    k = String(k);
    return Object.prototype.hasOwnProperty.call(__vars, k)
      ? __vars[k] : (fb === undefined ? '' : fb);
  };
  G.putVar = function (k, v) { __vars[String(k)] = v; };
  G.MOBILE_UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) ' +
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
  G.PC_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  if (!G.ENV) G.ENV = {};
  if (typeof G.base64Encode !== 'function') {
    G.base64Encode = function (s) {
      try { return btoa(unescape(encodeURIComponent(String(s)))); }
      catch (e) { return ''; }
    };
    G.base64Decode = function (s) {
      try { return decodeURIComponent(escape(atob(String(s)))); }
      catch (e) { return ''; }
    };
  }
  // ---- 规则对象 ----
  var __rule = null;
  try { __rule = (typeof rule !== 'undefined') ? rule : null; } catch (e) {}
  if (!__rule && G.rule) __rule = G.rule;
  function __host() {
    var h = __str(__rule && __rule.host).replace(/\/+$/, '');
    return h;
  }
  function __abs(path) {
    var p = __str(path);
    if (!p) return p;
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(p)) return p;
    var host = __host();
    if (!host) return p;
    return __joinUrl(host + '/', p.replace(/^\/+/, ''));
  }
  function __fill(tpl, extra) {
    var out = __str(tpl);
    var page = Number(__args.page || 1) || 1;
    var fp = /\[firstPage=([^\]]*)\]/.exec(out);
    if (fp) {
      out = page === 1 ? fp[1] : out.replace(/\[firstPage=[^\]]*\]/, '');
    }
    out = out.replace(/fypage@(-?\d+)@\*(-?\d+)@/g, function (m, s, st) {
      return String(Number(s) + (page - 1) * Number(st));
    });
    out = out.replace(/fypage@(-?\d+)(?!@)/g, function (m, off) {
      return String(page + Number(off));
    });
    out = out.replace(/\bfypage\b/g, String(page));
    out = out.replace(/\bfyclass\b/g, __str(__args.tid));
    out = out.replace(/\bfyfilter\b/g, '');
    if (extra) {
      Object.keys(extra).forEach(function (k) {
        out = out.split(k).join(__str(extra[k]));
      });
    }
    return out;
  }
  function __ctx(input) {
    return {
      input: input,
      MY_CATE: __str(__args.tid),
      MY_PAGE: Number(__args.page || 1) || 1,
      MY_FL: {},
      KEY: __str(__args.query),
      TYPE: '__DR_OP__',
      rule: __rule,
      host: __host(),
      ext: __args.ext
    };
  }
  function __setGlobals(ctx) {
    G.input = ctx.input;
    G.MY_CATE = ctx.MY_CATE;
    G.MY_PAGE = ctx.MY_PAGE;
    G.MY_FL = ctx.MY_FL;
    G.KEY = ctx.KEY;
    G.TYPE = ctx.TYPE;
    G.HOST = __host();
  }
  // dr2 函数体回结果四路：setResult(值)、VODS/VOD 全局、
  // lazy 改写 input 成 {parse,url,header}、直接 return。
  // setResult 在运行期换成捕获器、跑完还原原生桥，驱动
  // 末尾的 setResult(result) 不受影响。
  async function __withCapture(run) {
    var captured;
    var hasCaptured = false;
    var origSetResult = G.setResult;
    G.setResult = function (v) { captured = v; hasCaptured = true; };
    var out;
    try {
      out = await run();
    } finally {
      G.setResult = origSetResult;
    }
    if (hasCaptured) return captured;
    if (Array.isArray(G.VODS) && G.VODS.length) return G.VODS;
    if (G.VOD && typeof G.VOD === 'object' &&
        Object.keys(G.VOD).length) return G.VOD;
    return out;
  }
  async function __runJsCode(code, ctx) {
    __setGlobals(ctx);
    G.VODS = [];
    G.VOD = {};
    var fn = new Function('ctx', 'input', 'MY_CATE', 'MY_PAGE', 'MY_FL',
      'KEY', 'TYPE', 'HOST',
      'return (async function(){ ' + code + '\n;return input;\n })()');
    return __withCapture(function () {
      return fn.call(ctx, ctx, ctx.input, ctx.MY_CATE,
        ctx.MY_PAGE, ctx.MY_FL, ctx.KEY, ctx.TYPE, __host());
    });
  }
  // DSL 一级/搜索/推荐：列表;标题;封面;备注;链接（字段可带
  // [替换:a>>b] 后缀，链接字段缺省取 a&&href）。
  function __stripReplace(field) {
    var rep = null;
    var text = __str(field).replace(/\[替换:([^\]]*)\]/g, function (m, body) {
      var parts = body.split('>>');
      rep = [parts[0] || '', parts[1] || ''];
      return '';
    }).trim();
    return { sel: text, rep: rep };
  }
  function __applyReplace(value, rep) {
    var out = __str(value);
    if (rep && rep[0]) out = out.split(rep[0]).join(rep[1]);
    return out;
  }
  function __pdfh(html, sel) {
    if (!sel) return '';
    if (typeof __drNativePdfh !== 'function') return '';
    try { return __str(__drNativePdfh(html, sel)); } catch (e) { return ''; }
  }
  function __pdfa(html, sel) {
    if (!sel || typeof __drNativePdfa !== 'function') return [];
    try {
      var raw = __drNativePdfa(html, sel);
      var list = typeof raw === 'string' ? JSON.parse(raw) : raw;
      return Array.isArray(list) ? list : [];
    } catch (e) { return []; }
  }
  async function __runListDsl(dsl, ctx) {
    var fields = __str(dsl).split(';').map(function (s) { return s.trim(); });
    var html = await __reqSync(ctx.input, {});
    var items = __pdfa(html, fields[0]);
    var out = [];
    items.forEach(function (item) {
      var titleF = __stripReplace(fields[1] || 'a&&title');
      var picF = __stripReplace(fields[2] || 'img&&src');
      var remF = __stripReplace(fields[3] || '');
      var linkF = __stripReplace(fields[4] || 'a&&href');
      var name = __applyReplace(__pdfh(item, titleF.sel), titleF.rep);
      var link = __applyReplace(__pdfh(item, linkF.sel), linkF.rep);
      if (!name && !link) return;
      out.push({
        vod_id: __abs(link),
        vod_name: name,
        vod_pic: __abs(__applyReplace(__pdfh(item, picF.sel), picF.rep)),
        vod_remarks: __applyReplace(__pdfh(item, remF.sel), remF.rep)
      });
    });
    return out;
  }
  async function __invoke(field, ctx, kind) {
    if (field === undefined || field === null || field === '') return null;
    if (typeof field === 'function') {
      __setGlobals(ctx);
      G.VODS = [];
      G.VOD = {};
      var out = await __withCapture(function () {
        return field.call(ctx);
      });
      // lazy 函数改写 this.input 成播放对象且不 return 时认它。
      if ((out === undefined || out === null) &&
          ctx.input && typeof ctx.input === 'object') {
        return ctx.input;
      }
      return out;
    }
    var text = __str(field).trim();
    if (text === '*') return '*';
    if (text.indexOf('js:') === 0) {
      return await __runJsCode(text.slice(3), ctx);
    }
    if (kind === 'list') return await __runListDsl(text, ctx);
    return text;
  }
  function __normList(result) {
    if (Array.isArray(result)) return result;
    if (result && Array.isArray(result.list)) return result.list;
    return [];
  }
  function __normItems(list) {
    return (list || []).map(function (row) {
      if (!row || typeof row !== 'object') return row;
      var out = Object.assign({}, row);
      if (out.vod_pic) out.vod_pic = __abs(__str(out.vod_pic));
      return out;
    });
  }
  async function __listOp(fieldName, input) {
    var ctx = __ctx(input);
    var field = __rule[fieldName];
    var result = await __invoke(field, ctx, 'list');
    if (result === '*' || result === null) {
      // * 或缺失：复用一级（搜索/推荐的 drpy 约定）。
      if (fieldName !== '一级') {
        result = await __invoke(__rule['一级'], ctx, 'list');
      }
    }
    if (result === '*' || result === null) return [];
    return __normItems(__normList(result));
  }
  function __categories() {
    var cats = [];
    var names = __str(__rule.class_name).split('&');
    var urls = __str(__rule.class_url).split('&');
    for (var i = 0; i < names.length; i++) {
      var name = names[i].trim();
      if (!name) continue;
      cats.push({
        type_id: (urls[i] || name).trim(),
        type_name: name
      });
    }
    return cats;
  }
  async function __home() {
    var cats = __categories();
    if (!cats.length && __rule.class_parse) {
      var input = __abs(__fill(__rule.homeUrl || '/'));
      var ctx = __ctx(input);
      var parsed = null;
      if (typeof __rule.class_parse === 'function' ||
          __str(__rule.class_parse).indexOf('js:') === 0) {
        parsed = await __invoke(__rule.class_parse, ctx, 'raw');
      } else {
        // DSL：列表;标题;链接;正则（正则从链接抽分类 id）
        var fields = __str(__rule.class_parse).split(';')
          .map(function (s) { return s.trim(); });
        var html = await __reqSync(input, {});
        var items = __pdfa(html, fields[0]);
        parsed = [];
        items.forEach(function (item) {
          var name = __pdfh(item, fields[1] || 'a&&Text');
          var link = __pdfh(item, fields[2] || 'a&&href');
          var id = link;
          if (fields[3]) {
            try {
              var m = new RegExp(fields[3]).exec(link);
              if (m && m[1]) id = m[1];
            } catch (e) {}
          }
          if (name && id) parsed.push({ type_id: id, type_name: name });
        });
      }
      if (Array.isArray(parsed)) {
        cats = parsed.map(function (row) {
          if (row && typeof row === 'object') {
            return {
              type_id: __str(row.type_id || row.id || row.url),
              type_name: __str(row.type_name || row.name || row.title)
            };
          }
          return { type_id: __str(row), type_name: __str(row) };
        }).filter(function (c) { return c.type_id && c.type_name; });
      }
    }
    var out = { class: cats };
    if (__rule.filter && typeof __rule.filter === 'object') {
      out.filters = __rule.filter;
    }
    return out;
  }
  async function __detail() {
    var vodId = __str(__args.vodId);
    var input = /^https?:\/\//i.test(vodId)
      ? vodId
      : __abs(__fill(__rule.detailUrl || '/fyid', { fyid: vodId }));
    var ctx = __ctx(input);
    var field = __rule['二级'];
    var result = null;
    if (typeof field === 'function' ||
        __str(field).indexOf('js:') === 0) {
      result = await __invoke(field, ctx, 'raw');
    } else if (field && __str(field).trim() !== '*') {
      // DSL 二级常见字段序：标题;类型;封面;简介;演员;导演;备注
      var fields = __str(field).split(';').map(function (s) { return s.trim(); });
      var html = await __reqSync(input, {});
      result = {
        vod_id: vodId,
        vod_name: __pdfh(html, fields[0]),
        vod_type: __pdfh(html, fields[1]),
        vod_pic: __abs(__pdfh(html, fields[2])),
        vod_content: __pdfh(html, fields[3]),
        vod_actor: __pdfh(html, fields[4]),
        vod_director: __pdfh(html, fields[5]),
        vod_remarks: __pdfh(html, fields[6]),
        vod_play_from: '',
        vod_play_url: ''
      };
      var links = __pdfa(html, 'a[href*=".m3u8"],a[href*=".mp4"]');
      var urls = [];
      links.forEach(function (item) {
        var href = __pdfh(item, 'a&&href') || __pdfh(item, '&&href');
        if (href) urls.push('正片$' + __abs(href));
      });
      if (urls.length) {
        result.vod_play_from = __str(__rule.title || '播放');
        result.vod_play_url = urls.join('#');
      }
    }
    if (!result || typeof result !== 'object') {
      // 缺二级：抓详情页抽直链兜底，抽不到如实回空线路。
      var page = '';
      try { page = await __reqSync(input, {}); } catch (e) { page = ''; }
      var found = [];
      var re = /https?:[^"'\s<>\\]+?\.(?:m3u8|mp4)(?:\?[^"'\s<>\\]*)?/gi;
      var m;
      var seen = {};
      while ((m = re.exec(page)) !== null) {
        var u = m[0].replace(/\\\//g, '/');
        if (!seen[u]) { seen[u] = 1; found.push(u); }
      }
      result = {
        vod_id: vodId,
        vod_name: vodId,
        vod_pic: '',
        vod_play_from: found.length ? __str(__rule.title || '播放') : '',
        vod_play_url: found.map(function (u) { return '正片$' + u; }).join('#')
      };
    }
    var vod = Array.isArray(result)
      ? (result[0] || {})
      : (Array.isArray(result.list) ? (result.list[0] || {}) : result);
    vod = Object.assign({}, vod);
    if (!vod.vod_id) vod.vod_id = vodId;
    if (vod.vod_pic) vod.vod_pic = __abs(__str(vod.vod_pic));
    return { list: [vod] };
  }
  async function __play() {
    var playId = __str(__args.playId);
    var ctx = __ctx(playId);
    var field = __rule.lazy;
    var result = null;
    if (typeof field === 'function' ||
        __str(field).indexOf('js:') === 0) {
      result = await __invoke(field, ctx, 'raw');
      if (typeof result === 'string') result = { parse: 0, url: result };
    }
    if (!result || typeof result !== 'object' || !result.url) {
      result = {
        parse: __rule.play_parse ? 1 : 0,
        url: playId,
        header: __rule.headers || {}
      };
    }
    var header = result.header || result.headers || {};
    if (typeof header === 'string') {
      try { header = JSON.parse(header); } catch (e) { header = {}; }
    }
    return {
      parse: result.parse === undefined ? 0 : result.parse,
      url: __str(result.url),
      header: header || {}
    };
  }
  try {
    if (!__rule || typeof __rule !== 'object') {
      throw new Error('dr2/ds 规则源没有 var rule 规则对象');
    }
    // 预处理/hostJs：动态 host 与登录态靠它，每次调用先跑。
    var pre = __rule['预处理'] || __rule.hostJs;
    if (pre) {
      try { await __invoke(pre, __ctx(__abs(__rule.homeUrl || '/')), 'raw'); }
      catch (e) { __log('预处理失败：' + __str(e && e.message || e)); }
    }
    var op = '__DR_OP__';
    var result;
    if (op === 'home') {
      result = await __home();
    } else if (op === 'homeVod') {
      var homeInput = __abs(__fill(__rule.homeUrl || '/'));
      result = { list: await __listOp('推荐', homeInput) };
    } else if (op === 'category') {
      var catInput = __abs(__fill(__rule.url || '/fyclass/fypage'));
      var list = await __listOp('一级', catInput);
      result = {
        list: list,
        page: Number(__args.page || 1) || 1,
        pagecount: list.length ? (Number(__args.page || 1) || 1) + 1 : 1,
        limit: Number(__rule.limit || list.length || 0),
        total: list.length
      };
    } else if (op === 'search') {
      var searchTpl = __str(__rule.searchUrl || '');
      var searchInput = searchTpl
        ? __abs(__fill(searchTpl, {
            '**': encodeURIComponent(__str(__args.query))
          }))
        : __abs(__fill(__rule.url || '/fyclass/fypage'));
      result = { list: await __listOp('搜索', searchInput) };
    } else if (op === 'detail') {
      result = await __detail();
    } else if (op === 'play') {
      result = await __play();
    } else if (op === 'proxy') {
      result = { status: 404, mime: '', bodyBase64: '', headers: {} };
    }
    if (typeof result === 'string') {
      var trimmed = result.trim();
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        try { result = JSON.parse(trimmed); } catch (e) {}
      }
    }
    setResult(result === undefined || result === null ? {} : result);
  } catch (e) {
    setResult({ __jsError: String((e && e.message) || e) });
  }
})();
''';
// __DR_RULE_DRIVER_END__

/// 调一次 dr 规则源动作，返回解析后的 JSON Map。
Future<Map<String, dynamic>> callDrRuleSpider({
  required String script,
  required String operation,
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String flag = '',
  String playId = '',
  Map<String, String> params = const {},
  String ext = '',
  int timeoutMs = 60000,
}) async {
  final driver = buildDrRuleDriverScript(
    script: script,
    operation: operation,
    tid: tid,
    page: page,
    query: query,
    vodId: vodId,
    flag: flag,
    playId: playId,
    params: params,
    ext: ext,
  );
  final raw = await JsBridge.evalRaw(driver, timeoutMs: timeoutMs);
  if (raw is Map && raw['__jsError'] != null) {
    throw StateError('JS 执行失败：${raw['__jsError']}');
  }
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return Map<String, dynamic>.from(raw);
  if (raw is List) return {'list': raw};
  if (raw is String && raw.trim().isNotEmpty) {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is List) return {'list': decoded};
  }
  return <String, dynamic>{};
}
