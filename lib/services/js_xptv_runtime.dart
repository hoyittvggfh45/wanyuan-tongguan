import 'dart:convert';

import 'js_bridge.dart';

/// XPTV App 单站蜘蛛运行层（fangkuia/XPTV js/*.js、Yswag/xptv-extensions 格式）。
///
/// 与猫源路由型（js_catvod_runtime.dart）并列的第二种 JS 接口格式：
/// 蜘蛛定义 appConfig + getConfig/getCards/getTracks/getPlayinfo/search，
/// 用 createCheerio()/createCryptoJS()/$fetch/$cache/$utils 等宿主 API。
/// 本文件由 xptv_spider_runtime_20261208/src/xptv_runtime.js +
/// xptv_cryptojs.js 生成内嵌，改运行时请改 JS 源文件后重新生成，勿手改内嵌段。
///
/// 落点：lib/services/js_xptv_runtime.dart（与 js_catvod_runtime.dart 同级）。
/// 前置：libregexp 类内 \\- 补丁（FIX_CATSOURCE_QUICKJS_REGEX_1267.md 第一层）。
const String _xptvPrelude = r'''
// XPTV App 单站蜘蛛运行时垫片（鸿蒙视界 QuickJS 内运行）
// 注入顺序：本文件 -> 蜘蛛脚本 -> 驱动脚本（同一 eval，与猫源运行时同模式）。
// 覆盖面以 fangkuia/XPTV js/ 48 个样本实测 API 为准；未覆盖项显式抛中文错误，不静默返回空。
(function () {
  'use strict';
  var G = globalThis;

  // ---------- 基础宿主函数 ----------
  if (typeof G.argsify !== 'function') {
    G.argsify = function (x) {
      if (x == null) return {};
      if (typeof x === 'object') return x;
      if (typeof x === 'string') {
        var t = x.trim();
        if (!t) return {};
        try { var v = JSON.parse(t); return (v && typeof v === 'object') ? v : {}; }
        catch (e) { return {}; }
      }
      return {};
    };
  }
  if (typeof G.jsonify !== 'function') {
    G.jsonify = function (x) { return JSON.stringify(x); };
  }
  if (typeof G.$config_str === 'undefined') G.$config_str = '{}';
  if (typeof G.$print !== 'function') {
    G.$print = function () {
      if (typeof console !== 'undefined' && console.log) console.log.apply(console, arguments);
    };
  }

  // $cache：内存实现；宿主可预置 globalThis.__xptvCacheStore（普通对象）做持久化桥。
  if (!G.$cache) {
    var store = G.__xptvCacheStore || (G.__xptvCacheStore = {});
    G.$cache = {
      get: function (k) { return Object.prototype.hasOwnProperty.call(store, k) ? store[k] : undefined; },
      set: function (k, v) { store[k] = v; },
      remove: function (k) { delete store[k]; },
      clear: function () { for (var k in store) delete store[k]; }
    };
  }

  // $utils：toast 只记录；openSafari 无宿主实现时显式报错（站点人机验证），不静默。
  if (!G.$utils) {
    G.$utils = {
      toastInfo: function (m) { G.$print('[toast] ' + m); },
      toastError: function (m) { G.$print('[toastError] ' + m); },
      openSafari: function (url) {
        if (typeof G.__xptvOpenSafari === 'function') return G.__xptvOpenSafari(url);
        throw new Error('站点触发人机验证，当前引擎无法自动过验证：' + url);
      }
    };
  }

  // $fetch：映射到壳原生宿主 request({url,method,headers,body}) -> body 字符串（同步）。
  // 返回 {data, respHeaders, headers, status}。当前原生桥不回响应头，respHeaders 为空对象
  // （依赖 Set-Cookie 的蜘蛛如 leijing/bdys 会降级，见集成说明）。
  function doFetch(method, url, opts) {
    opts = opts || {};
    /* 剥压缩/连接类头：手动 Accept-Encoding 会让宿主 OkHttp 关透明
       解压回压缩乱码，解析恒空（同 js_catvod_runtime 口径）。 */
    var headers = {};
    var rawHeaders = opts.headers || {};
    Object.keys(rawHeaders).forEach(function (k) {
      var lk = String(k).toLowerCase();
      if (lk === 'accept-encoding' || lk === 'connection' ||
          lk === 'host' || lk === 'content-length') return;
      headers[k] = rawHeaders[k];
    });
    var body = '';
    if (opts.body != null) body = typeof opts.body === 'string' ? opts.body : JSON.stringify(opts.body);
    else if (opts.data != null) body = typeof opts.data === 'string' ? opts.data : JSON.stringify(opts.data);
    var data;
    if (typeof G.__xptvHostFetch === 'function') {
      var r = G.__xptvHostFetch(method, url, headers, body);
      if (r && typeof r === 'object') {
        return { data: r.data != null ? String(r.data) : '', respHeaders: r.respHeaders || r.headers || {}, headers: r.headers || r.respHeaders || {}, status: r.status || 200 };
      }
      data = r;
    } else if (typeof G.request === 'function') {
      data = G.request({ url: url, method: method, headers: headers, body: body });
    } else if (method === 'GET' && typeof G.fetch === 'function') {
      data = G.fetch(url);
    } else {
      throw new Error('当前引擎没有网络宿主函数，无法请求：' + url);
    }
    if (data == null || String(data) === '') {
      throw new Error('请求失败（宿主返回空）：' + url);
    }
    var text = String(data);
    if (text.length > 2 && text.charCodeAt(0) === 1 &&
        text.slice(1, 3) === 'CF') {
      throw new Error('站点被 Cloudflare 盾挡住，取不到页面：' + url);
    }
    return { data: text, respHeaders: {}, headers: {}, status: 200 };
  }
  if (!G.$fetch) {
    G.$fetch = {
      get: function (url, opts) { return Promise.resolve(doFetch('GET', url, opts)); },
      post: function (url, opts) { return Promise.resolve(doFetch('POST', url, opts)); }
    };
  }

  // ---------- HTML 解析 ----------
  var VOID = { area:1, base:1, br:1, col:1, embed:1, hr:1, img:1, input:1, link:1, meta:1, param:1, source:1, track:1, wbr:1 };
  var RAW = { script:1, style:1, textarea:1, title:1 };
  var AUTOCLOSE = { li:['li'], p:['p'], tr:['tr'], td:['td','th'], th:['td','th'], option:['option'], dt:['dt','dd'], dd:['dt','dd'] };

  function decodeEntities(s) {
    if (s.indexOf('&') < 0) return s;
    return s.replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z]+);/g, function (m, e) {
      if (e[0] === '#') {
        var code = (e[1] === 'x' || e[1] === 'X') ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
        return isNaN(code) ? m : String.fromCodePoint(code);
      }
      var map = { amp:'&', lt:'<', gt:'>', quot:'"', apos:"'", nbsp:' ', copy:'©', reg:'®', hellip:'…', mdash:'—', ndash:'–', laquo:'«', raquo:'»' };
      return Object.prototype.hasOwnProperty.call(map, e) ? map[e] : m;
    });
  }

  function parseHTML(html) {
    var root = { type:'root', tag:'#root', attrs:{}, children:[], parent:null };
    var stack = [root];
    var i = 0, n = html.length;
    function top() { return stack[stack.length - 1]; }
    function addText(t) {
      if (!t) return;
      top().children.push({ type:'text', text: decodeEntities(t), parent: top(), children: [] });
    }
    while (i < n) {
      var lt = html.indexOf('<', i);
      if (lt < 0) { addText(html.slice(i)); break; }
      if (lt > i) addText(html.slice(i, lt));
      if (html.startsWith('<!--', lt)) {
        var ce = html.indexOf('-->', lt + 4);
        i = ce < 0 ? n : ce + 3; continue;
      }
      if (html.startsWith('<!', lt) || html.startsWith('<?', lt)) {
        var de = html.indexOf('>', lt);
        i = de < 0 ? n : de + 1; continue;
      }
      var gt = lt + 1, quote = null;
      while (gt < n) {
        var ch = html[gt];
        if (quote) { if (ch === quote) quote = null; }
        else if (ch === '"' || ch === "'") quote = ch;
        else if (ch === '>') break;
        gt++;
      }
      if (gt >= n) { addText(html.slice(lt)); break; }
      var inner = html.slice(lt + 1, gt);
      i = gt + 1;
      if (inner[0] === '/') {
        var cname = inner.slice(1).trim().split(/\s/)[0].toLowerCase();
        for (var k = stack.length - 1; k > 0; k--) {
          if (stack[k].tag === cname) { stack.length = k; break; }
        }
        continue;
      }
      var selfClose = /\/\s*$/.test(inner);
      if (selfClose) inner = inner.replace(/\/\s*$/, '');
      var m = inner.match(/^([a-zA-Z][\w:-]*)/);
      if (!m) { addText('<' + inner + '>'); continue; }
      var tag = m[1].toLowerCase();
      var attrStr = inner.slice(m[0].length);
      var attrs = {};
      var am, are = /([^\s"'<>\/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>`]+)))?/g;
      while ((am = are.exec(attrStr)) !== null) {
        var av = am[2] != null ? am[2] : (am[3] != null ? am[3] : (am[4] != null ? am[4] : ''));
        attrs[am[1].toLowerCase()] = decodeEntities(av);
      }
      var ac = AUTOCLOSE[tag];
      if (ac && ac.indexOf(top().tag) >= 0) stack.pop();
      var el = { type:'element', tag: tag, attrs: attrs, children: [], parent: top() };
      top().children.push(el);
      if (VOID[tag] || selfClose) continue;
      if (RAW[tag]) {
        var close = '</' + tag;
        var idx = html.toLowerCase().indexOf(close, i);
        var raw = idx < 0 ? html.slice(i) : html.slice(i, idx);
        if (raw) el.children.push({ type:'text', text: (tag === 'script' || tag === 'style') ? raw : decodeEntities(raw), parent: el, children: [] });
        if (idx < 0) { i = n; }
        else { var cgt = html.indexOf('>', idx); i = cgt < 0 ? n : cgt + 1; }
        continue;
      }
      stack.push(el);
    }
    return root;
  }

  function textOf(node) {
    if (node.type === 'text') return node.text;
    var out = '';
    for (var i = 0; i < node.children.length; i++) out += textOf(node.children[i]);
    return out;
  }
  function serialize(node) {
    if (node.type === 'text') return node.text.replace(/&/g,'&amp;').replace(/</g,'&lt;');
    var s = '<' + node.tag;
    for (var k in node.attrs) s += ' ' + k + '="' + String(node.attrs[k]).replace(/"/g,'&quot;') + '"';
    s += '>';
    if (VOID[node.tag]) return s;
    for (var i = 0; i < node.children.length; i++) s += serialize(node.children[i]);
    return s + '</' + node.tag + '>';
  }
  function descendants(node, out) {
    for (var i = 0; i < node.children.length; i++) {
      var c = node.children[i];
      if (c.type === 'element') { out.push(c); descendants(c, out); }
    }
    return out;
  }

  // ---------- 选择器 ----------
  // 支持样本实际语法：tag/*/#id/.class(多)/[attr][attr=v][attr*=][attr^=][attr$=][attr~=][attr|=]
  // 后代、子代 >、逗号组、:first :last :eq(n) :contains(t) :nth-child(n) :first-child :last-child :not(简单) :has(选择器)
  function splitGroups(sel) {
    var groups = [], cur = '', depth = 0, quote = null;
    for (var i = 0; i < sel.length; i++) {
      var c = sel[i];
      if (quote) { cur += c; if (c === quote) quote = null; continue; }
      if (c === '"' || c === "'") { quote = c; cur += c; continue; }
      if (c === '[' || c === '(') depth++;
      if (c === ']' || c === ')') depth--;
      if (c === ',' && depth === 0) { groups.push(cur.trim()); cur = ''; continue; }
      cur += c;
    }
    if (cur.trim()) groups.push(cur.trim());
    return groups;
  }
  function parseSelector(sel) {
    // 返回 [{combinator:' '|'>', compound:{...}}, ...] 从左到右
    var parts = [], i = 0, n = sel.length, comb = ' ';
    while (i < n) {
      while (i < n && /\s/.test(sel[i])) i++;
      if (i >= n) break;
      if (sel[i] === '>') { comb = '>'; i++; continue; }
      if (sel[i] === '+' || sel[i] === '~') throw new Error('选择器暂不支持兄弟组合符：' + sel);
      var start = i, depth = 0, quote = null;
      while (i < n) {
        var c = sel[i];
        if (quote) { if (c === quote) quote = null; i++; continue; }
        if (c === '"' || c === "'") { quote = c; i++; continue; }
        if (c === '[' || c === '(') depth++;
        if (c === ']' || c === ')') depth--;
        if (depth === 0 && (/\s/.test(c) || c === '>')) break;
        i++;
      }
      parts.push({ combinator: comb, compound: parseCompound(sel.slice(start, i), sel) });
      comb = ' ';
    }
    if (!parts.length) throw new Error('空选择器');
    return parts;
  }
  function parseCompound(s, fullSel) {
    var comp = { tag: null, id: null, classes: [], attrs: [], pseudos: [] };
    var i = 0;
    var tm = s.match(/^(\*|[a-zA-Z][\w-]*)/);
    if (tm) { comp.tag = tm[1] === '*' ? null : tm[1].toLowerCase(); i = tm[0].length; }
    while (i < s.length) {
      var c = s[i];
      if (c === '#' || c === '.') {
        var mm = s.slice(i + 1).match(/^[\w-]+/);
        if (!mm) throw new Error('选择器解析失败：' + fullSel);
        if (c === '#') comp.id = mm[0]; else comp.classes.push(mm[0]);
        i += 1 + mm[0].length;
      } else if (c === '[') {
        var end = s.indexOf(']', i);
        if (end < 0) throw new Error('选择器解析失败：' + fullSel);
        var body = s.slice(i + 1, end).trim();
        var am = body.match(/^([\w:-]+)\s*(?:([*^$~|]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?$/);
        if (!am) throw new Error('属性选择器暂不支持：[' + body + ']');
        comp.attrs.push({ name: am[1].toLowerCase(), op: am[2] || null,
          value: am[3] != null ? am[3] : (am[4] != null ? am[4] : (am[5] != null ? am[5].trim() : null)) });
        i = end + 1;
      } else if (c === ':') {
        var pm = s.slice(i + 1).match(/^([a-z-]+)(?:\(([^)]*)\))?/);
        if (!pm) throw new Error('选择器解析失败：' + fullSel);
        comp.pseudos.push({ name: pm[1], arg: pm[2] != null ? pm[2].trim() : null });
        i += 1 + pm[0].length;
      } else {
        throw new Error('选择器暂不支持：' + fullSel);
      }
    }
    return comp;
  }
  function matchCompound(el, comp) {
    if (el.type !== 'element') return false;
    if (comp.tag && el.tag !== comp.tag) return false;
    if (comp.id != null && el.attrs.id !== comp.id) return false;
    if (comp.classes.length) {
      var cls = (el.attrs['class'] || '').split(/\s+/);
      for (var i = 0; i < comp.classes.length; i++) if (cls.indexOf(comp.classes[i]) < 0) return false;
    }
    for (var j = 0; j < comp.attrs.length; j++) {
      var a = comp.attrs[j], v = el.attrs[a.name];
      if (v == null) return false;
      if (!a.op) continue;
      if (a.op === '=' && v !== a.value) return false;
      if (a.op === '*=' && v.indexOf(a.value) < 0) return false;
      if (a.op === '^=' && v.indexOf(a.value) !== 0) return false;
      if (a.op === '$=' && v.slice(-a.value.length) !== a.value) return false;
      if (a.op === '~=' && v.split(/\s+/).indexOf(a.value) < 0) return false;
      if (a.op === '|=' && !(v === a.value || v.indexOf(a.value + '-') === 0)) return false;
    }
    for (var k = 0; k < comp.pseudos.length; k++) {
      var p = comp.pseudos[k];
      if (p.name === 'first' || p.name === 'last' || p.name === 'eq') continue; // 集合级，查询后处理
      if (p.name === 'contains') {
        var needle = p.arg.replace(/^['"]|['"]$/g, '');
        if (textOf(el).indexOf(needle) < 0) return false;
      } else if (p.name === 'first-child' || p.name === 'last-child' || p.name === 'nth-child') {
        var sibs = el.parent ? el.parent.children.filter(function (x) { return x.type === 'element'; }) : [el];
        var idx = sibs.indexOf(el);
        if (p.name === 'first-child' && idx !== 0) return false;
        if (p.name === 'last-child' && idx !== sibs.length - 1) return false;
        if (p.name === 'nth-child' && idx + 1 !== parseInt(p.arg, 10)) return false;
      } else if (p.name === 'not') {
        if (matchCompound(el, parseCompound(p.arg, p.arg))) return false;
      } else if (p.name === 'has') {
        if (!queryAll([el], p.arg).length) return false;
      } else if (p.name === 'empty') {
        if (el.children.length) return false;
      } else {
        throw new Error('伪类暂不支持：:' + p.name);
      }
    }
    return true;
  }
  function queryAll(contexts, sel) {
    var result = [], seen = new Set();
    var groups = splitGroups(sel);
    for (var g = 0; g < groups.length; g++) {
      var parts = parseSelector(groups[g]);
      var current = contexts;
      for (var pi = 0; pi < parts.length; pi++) {
        var part = parts[pi], next = [], nseen = new Set();
        for (var ci = 0; ci < current.length; ci++) {
          var pool = part.combinator === '>'
            ? current[ci].children.filter(function (x) { return x.type === 'element'; })
            : descendants(current[ci], []);
          // 首段后代查询也应能命中 context 自身的后代即可（cheerio find 语义）；顶层 root 无自身问题
          for (var j = 0; j < pool.length; j++) {
            if (matchCompound(pool[j], part.compound) && !nseen.has(pool[j])) {
              nseen.add(pool[j]); next.push(pool[j]);
            }
          }
        }
        // 集合级伪类
        var pseudos = part.compound.pseudos;
        for (var q = 0; q < pseudos.length; q++) {
          var ps = pseudos[q];
          if (ps.name === 'first') next = next.slice(0, 1);
          else if (ps.name === 'last') next = next.slice(-1);
          else if (ps.name === 'eq') { var ix = parseInt(ps.arg, 10); next = ix < 0 ? next.slice(ix, ix + 1 || undefined) : next.slice(ix, ix + 1); }
        }
        current = next;
      }
      for (var r = 0; r < current.length; r++) {
        if (!seen.has(current[r])) { seen.add(current[r]); result.push(current[r]); }
      }
    }
    return result;
  }

  // ---------- cheerio 包装 ----------
  function wrap(root, els) {
    var w = { length: els.length };
    els.forEach(function (e, i) { w[i] = e; });
    w._els = els; w._root = root;
    w.find = function (sel) { return wrap(root, queryAll(els, sel)); };
    w.attr = function (name, val) {
      if (val === undefined) return els.length ? els[0].attrs[String(name).toLowerCase()] : undefined;
      els.forEach(function (e) { e.attrs[String(name).toLowerCase()] = String(val); });
      return w;
    };
    w.text = function (val) {
      if (val === undefined) return els.map(textOf).join('');
      els.forEach(function (e) { e.children = [{ type:'text', text: String(val), parent: e, children: [] }]; });
      return w;
    };
    w.html = function () {
      if (!els.length) return null;
      return els[0].children.map(serialize).join('');
    };
    w.each = function (cb) {
      for (var i = 0; i < els.length; i++) { if (cb.call(els[i], i, els[i]) === false) break; }
      return w;
    };
    w.map = function (cb) {
      var out = [];
      for (var i = 0; i < els.length; i++) { var v = cb.call(els[i], i, els[i]); if (v != null) out.push(v); }
      out.get = function () { return out.slice(); };
      return out;
    };
    w.first = function () { return wrap(root, els.slice(0, 1)); };
    w.last = function () { return wrap(root, els.slice(-1)); };
    w.eq = function (i) { return wrap(root, i < 0 ? els.slice(i, i + 1 || undefined) : els.slice(i, i + 1)); };
    w.get = function (i) { return i === undefined ? els.slice() : els[i < 0 ? els.length + i : i]; };
    w.slice = function (a, b) { return wrap(root, els.slice(a, b)); };
    w.filter = function (f) {
      if (typeof f === 'function') return wrap(root, els.filter(function (e, i) { return f.call(e, i, e); }));
      var keep = new Set(queryAll([root], f));
      return wrap(root, els.filter(function (e) { return keep.has(e); }));
    };
    w.not = function (sel) {
      var drop = new Set(queryAll([root], sel));
      return wrap(root, els.filter(function (e) { return !drop.has(e); }));
    };
    w.has = function (sel) { return wrap(root, els.filter(function (e) { return queryAll([e], sel).length > 0; })); };
    w.hasClass = function (c) { return els.length ? (els[0].attrs['class'] || '').split(/\s+/).indexOf(c) >= 0 : false; };
    w.parent = function () {
      var out = [], seen = new Set();
      els.forEach(function (e) { if (e.parent && e.parent.type === 'element' && !seen.has(e.parent)) { seen.add(e.parent); out.push(e.parent); } });
      return wrap(root, out);
    };
    w.children = function (sel) {
      var out = [];
      els.forEach(function (e) { e.children.forEach(function (c) { if (c.type === 'element') out.push(c); }); });
      if (sel) { var keep = new Set(queryAll([root], sel)); out = out.filter(function (e) { return keep.has(e); }); }
      return wrap(root, out);
    };
    w.next = function () { return sibling(els, root, 1); };
    w.prev = function () { return sibling(els, root, -1); };
    w.closest = function (sel) {
      var out = [], seen = new Set();
      els.forEach(function (e) {
        var cur = e;
        while (cur && cur.type === 'element') {
          if (queryAll([root], sel).indexOf(cur) >= 0) { if (!seen.has(cur)) { seen.add(cur); out.push(cur); } break; }
          cur = cur.parent;
        }
      });
      return wrap(root, out);
    };
    w.remove = function () {
      els.forEach(function (e) {
        if (e.parent) { var ix = e.parent.children.indexOf(e); if (ix >= 0) e.parent.children.splice(ix, 1); }
      });
      return w;
    };
    w.val = function () { return els.length ? (els[0].attrs.value != null ? els[0].attrs.value : '') : undefined; };
    w.data = function (name) { return els.length ? els[0].attrs['data-' + name] : undefined; };
    w.prop = function (name) { return els.length ? els[0].attrs[String(name).toLowerCase()] : undefined; };
    w.is = function (sel) { return els.length ? queryAll([root], sel).indexOf(els[0]) >= 0 : false; };
    w.index = function () {
      if (!els.length || !els[0].parent) return -1;
      return els[0].parent.children.filter(function (x) { return x.type === 'element'; }).indexOf(els[0]);
    };
    return w;
  }
  function sibling(els, root, dir) {
    var out = [];
    els.forEach(function (e) {
      if (!e.parent) return;
      var sibs = e.parent.children.filter(function (x) { return x.type === 'element'; });
      var ix = sibs.indexOf(e) + dir;
      if (sibs[ix]) out.push(sibs[ix]);
    });
    return wrap(root, out);
  }

  function createCheerio() {
    return {
      load: function (html) {
        if (typeof html !== 'string') throw new Error('cheerio.load 需要 HTML 字符串，收到 ' + typeof html);
        var root = parseHTML(html);
        var $ = function (arg) {
          if (arg == null) return wrap(root, []);
          if (typeof arg === 'string') {
            var t = arg.trim();
            if (t[0] === '<') {
              var frag = parseHTML(arg);
              return wrap(root, frag.children.filter(function (x) { return x.type === 'element'; }));
            }
            return wrap(root, queryAll([root], arg));
          }
          if (Array.isArray(arg)) return wrap(root, arg.filter(function (x) { return x && x.type === 'element'; }));
          if (arg.type === 'element' || arg.type === 'root') return wrap(root, [arg]);
          if (arg._els) return arg;
          throw new Error('cheerio $() 参数暂不支持：' + typeof arg);
        };
        $.html = function (el) {
          if (!el) return root.children.map(serialize).join('');
          var node = el._els ? el._els[0] : el;
          return node ? serialize(node) : null;
        };
        $.text = function (el) { var node = el && el._els ? el._els[0] : el; return node ? textOf(node) : ''; };
        $.root = function () { return wrap(root, [root]); };
        return $;
      }
    };
  }
  if (typeof G.createCheerio !== 'function') G.createCheerio = createCheerio;
  G.__xptvRuntime = { version: 1, createCheerio: createCheerio };
})();

// createCryptoJS 子集：样本实际用到的 enc.Utf8/Base64/Hex/Latin1、MD5、SHA256、
// AES encrypt/decrypt（CBC/ECB + Pkcs7/NoPadding/ZeroPadding）。其余算法显式抛错。
(function () {
  'use strict';
  var G = globalThis;

  function WA(bytes) { this.bytes = bytes; }
  WA.prototype.toString = function (enc) { return (enc || HEX).stringify(this); };

  function utf8Encode(str) {
    var out = [];
    for (var i = 0; i < str.length; i++) {
      var c = str.codePointAt(i);
      if (c > 0xffff) i++;
      if (c < 0x80) out.push(c);
      else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
      else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
      else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    }
    return out;
  }
  function utf8Decode(bytes) {
    var out = '', i = 0;
    while (i < bytes.length) {
      var b = bytes[i], c;
      if (b < 0x80) { c = b; i += 1; }
      else if ((b & 0xe0) === 0xc0) { c = ((b & 31) << 6) | (bytes[i+1] & 63); i += 2; }
      else if ((b & 0xf0) === 0xe0) { c = ((b & 15) << 12) | ((bytes[i+1] & 63) << 6) | (bytes[i+2] & 63); i += 3; }
      else { c = ((b & 7) << 18) | ((bytes[i+1] & 63) << 12) | ((bytes[i+2] & 63) << 6) | (bytes[i+3] & 63); i += 4; }
      out += String.fromCodePoint(c);
    }
    return out;
  }
  var B64C = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var UTF8 = {
    parse: function (s) { return new WA(utf8Encode(String(s))); },
    stringify: function (wa) { return utf8Decode(wa.bytes); }
  };
  var LATIN1 = {
    parse: function (s) { var o = []; for (var i = 0; i < s.length; i++) o.push(s.charCodeAt(i) & 255); return new WA(o); },
    stringify: function (wa) { return wa.bytes.map(function (b) { return String.fromCharCode(b); }).join(''); }
  };
  var HEX = {
    parse: function (s) {
      s = String(s).replace(/\s/g, '');
      var o = [];
      for (var i = 0; i + 1 < s.length; i += 2) o.push(parseInt(s.substr(i, 2), 16));
      return new WA(o);
    },
    stringify: function (wa) { return wa.bytes.map(function (b) { return ('0' + b.toString(16)).slice(-2); }).join(''); }
  };
  var BASE64 = {
    parse: function (s) {
      s = String(s).replace(/[^A-Za-z0-9+\/=]/g, '');
      var o = [], buf = 0, bits = 0;
      for (var i = 0; i < s.length; i++) {
        if (s[i] === '=') break;
        buf = (buf << 6) | B64C.indexOf(s[i]); bits += 6;
        if (bits >= 8) { bits -= 8; o.push((buf >> bits) & 255); }
      }
      return new WA(o);
    },
    stringify: function (wa) {
      var b = wa.bytes, out = '';
      for (var i = 0; i < b.length; i += 3) {
        var n = (b[i] << 16) | ((b[i+1] || 0) << 8) | (b[i+2] || 0);
        out += B64C[(n >> 18) & 63] + B64C[(n >> 12) & 63]
             + (i + 1 < b.length ? B64C[(n >> 6) & 63] : '=')
             + (i + 2 < b.length ? B64C[n & 63] : '=');
      }
      return out;
    }
  };

  function toBytes(x) {
    if (x instanceof WA) return x.bytes.slice();
    if (typeof x === 'string') return utf8Encode(x);
    throw new Error('CryptoJS 参数暂不支持：' + typeof x);
  }

  // ---- MD5 ----
  function md5(bytes) {
    var S = [7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
             4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21];
    var K = [];
    for (var i = 0; i < 64; i++) K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296);
    var msg = bytes.slice();
    var bitLen = bytes.length * 8;
    msg.push(0x80);
    while (msg.length % 64 !== 56) msg.push(0);
    for (var j = 0; j < 8; j++) msg.push(Math.floor(bitLen / Math.pow(2, 8 * j)) & 255);
    var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
    function rol(x, c) { return (x << c) | (x >>> (32 - c)); }
    for (var off = 0; off < msg.length; off += 64) {
      var M = [];
      for (var w = 0; w < 16; w++) M[w] = msg[off+w*4] | (msg[off+w*4+1] << 8) | (msg[off+w*4+2] << 16) | (msg[off+w*4+3] << 24);
      var A = a0, B = b0, C = c0, D = d0;
      for (var t = 0; t < 64; t++) {
        var F, g;
        if (t < 16) { F = (B & C) | (~B & D); g = t; }
        else if (t < 32) { F = (D & B) | (~D & C); g = (5 * t + 1) % 16; }
        else if (t < 48) { F = B ^ C ^ D; g = (3 * t + 5) % 16; }
        else { F = C ^ (B | ~D); g = (7 * t) % 16; }
        F = (F + A + K[t] + M[g]) | 0;
        A = D; D = C; C = B;
        B = (B + rol(F, S[t])) | 0;
      }
      a0 = (a0 + A) | 0; b0 = (b0 + B) | 0; c0 = (c0 + C) | 0; d0 = (d0 + D) | 0;
    }
    var out = [];
    [a0, b0, c0, d0].forEach(function (v) { for (var j = 0; j < 4; j++) out.push((v >> (8 * j)) & 255); });
    return out;
  }

  // ---- SHA256 ----
  function sha256(bytes) {
    var K = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
      0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
      0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
      0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
      0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
      0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
      0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
      0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2];
    var H = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];
    var msg = bytes.slice(), bitLen = bytes.length * 8;
    msg.push(0x80);
    while (msg.length % 64 !== 56) msg.push(0);
    for (var j = 7; j >= 0; j--) msg.push(Math.floor(bitLen / Math.pow(2, 8 * j)) & 255);
    function rotr(x, n) { return (x >>> n) | (x << (32 - n)); }
    for (var off = 0; off < msg.length; off += 64) {
      var w = [];
      for (var t = 0; t < 16; t++) w[t] = (msg[off+t*4] << 24) | (msg[off+t*4+1] << 16) | (msg[off+t*4+2] << 8) | msg[off+t*4+3];
      for (t = 16; t < 64; t++) {
        var s0 = rotr(w[t-15], 7) ^ rotr(w[t-15], 18) ^ (w[t-15] >>> 3);
        var s1 = rotr(w[t-2], 17) ^ rotr(w[t-2], 19) ^ (w[t-2] >>> 10);
        w[t] = (w[t-16] + s0 + w[t-7] + s1) | 0;
      }
      var a=H[0],b=H[1],c=H[2],d=H[3],e=H[4],f=H[5],g=H[6],h=H[7];
      for (t = 0; t < 64; t++) {
        var S1 = rotr(e,6) ^ rotr(e,11) ^ rotr(e,25);
        var ch = (e & f) ^ (~e & g);
        var t1 = (h + S1 + ch + K[t] + w[t]) | 0;
        var S0 = rotr(a,2) ^ rotr(a,13) ^ rotr(a,22);
        var maj = (a & b) ^ (a & c) ^ (b & c);
        var t2 = (S0 + maj) | 0;
        h=g; g=f; f=e; e=(d+t1)|0; d=c; c=b; b=a; a=(t1+t2)|0;
      }
      H = [(H[0]+a)|0,(H[1]+b)|0,(H[2]+c)|0,(H[3]+d)|0,(H[4]+e)|0,(H[5]+f)|0,(H[6]+g)|0,(H[7]+h)|0];
    }
    var out = [];
    H.forEach(function (v) { for (var j = 3; j >= 0; j--) out.push((v >> (8 * j)) & 255); });
    return out;
  }

  // ---- AES ----
  var SBOX = [], INV_SBOX = [];
  (function () {
    var p = 1, q = 1;
    do {
      p = p ^ ((p << 1) & 255) ^ (p & 0x80 ? 0x1b : 0);
      q ^= (q << 1) & 255; q ^= (q << 2) & 255; q ^= (q << 4) & 255;
      q &= 255;
      if (q & 0x80) q ^= 0x09;
      q &= 255;
      var x = q, s = q;
      for (var i = 0; i < 4; i++) { x = ((x << 1) | (x >> 7)) & 255; s ^= x; }
      s ^= 0x63;
      SBOX[p] = s; INV_SBOX[s] = p;
    } while (p !== 1);
    SBOX[0] = 0x63; INV_SBOX[0x63] = 0;
  })();
  function xtime(a) { return ((a << 1) ^ (a & 0x80 ? 0x1b : 0)) & 255; }
  function gmul(a, b) { var r = 0; while (b) { if (b & 1) r ^= a; a = xtime(a); b >>= 1; } return r; }
  function expandKey(key) {
    var Nk = key.length / 4, Nr = Nk + 6, w = key.slice(), rcon = 1;
    for (var i = Nk; i < 4 * (Nr + 1); i++) {
      var t = w.slice((i - 1) * 4, i * 4);
      if (i % Nk === 0) {
        t = [SBOX[t[1]] ^ rcon, SBOX[t[2]], SBOX[t[3]], SBOX[t[0]]];
        rcon = xtime(rcon);
      } else if (Nk > 6 && i % Nk === 4) {
        t = t.map(function (x) { return SBOX[x]; });
      }
      for (var j = 0; j < 4; j++) w.push(w[(i - Nk) * 4 + j] ^ t[j]);
    }
    return { w: w, Nr: Nr };
  }
  function aesBlock(block, ek, decrypt) {
    var s = block.slice(), Nr = ek.Nr, w = ek.w;
    function addRound(r) { for (var i = 0; i < 16; i++) s[i] ^= w[r * 16 + i]; }
    function sub(inv) { for (var i = 0; i < 16; i++) s[i] = inv ? INV_SBOX[s[i]] : SBOX[s[i]]; }
    function shift(inv) {
      var t = s.slice();
      for (var r = 0; r < 4; r++) for (var c = 0; c < 4; c++) {
        var src = inv ? (c - r + 4) % 4 : (c + r) % 4;
        s[c * 4 + r] = t[src * 4 + r];
      }
    }
    function mix(inv) {
      for (var c = 0; c < 4; c++) {
        var a = s.slice(c * 4, c * 4 + 4);
        if (!inv) {
          s[c*4]   = gmul(a[0],2) ^ gmul(a[1],3) ^ a[2] ^ a[3];
          s[c*4+1] = a[0] ^ gmul(a[1],2) ^ gmul(a[2],3) ^ a[3];
          s[c*4+2] = a[0] ^ a[1] ^ gmul(a[2],2) ^ gmul(a[3],3);
          s[c*4+3] = gmul(a[0],3) ^ a[1] ^ a[2] ^ gmul(a[3],2);
        } else {
          s[c*4]   = gmul(a[0],14) ^ gmul(a[1],11) ^ gmul(a[2],13) ^ gmul(a[3],9);
          s[c*4+1] = gmul(a[0],9) ^ gmul(a[1],14) ^ gmul(a[2],11) ^ gmul(a[3],13);
          s[c*4+2] = gmul(a[0],13) ^ gmul(a[1],9) ^ gmul(a[2],14) ^ gmul(a[3],11);
          s[c*4+3] = gmul(a[0],11) ^ gmul(a[1],13) ^ gmul(a[2],9) ^ gmul(a[3],14);
        }
      }
    }
    if (!decrypt) {
      addRound(0);
      for (var r = 1; r < Nr; r++) { sub(false); shift(false); mix(false); addRound(r); }
      sub(false); shift(false); addRound(Nr);
    } else {
      addRound(Nr);
      for (var r2 = Nr - 1; r2 >= 1; r2--) { shift(true); sub(true); addRound(r2); mix(true); }
      shift(true); sub(true); addRound(0);
    }
    return s;
  }
  function aesCrypt(data, key, iv, mode, padding, decrypt) {
    if ([16, 24, 32].indexOf(key.length) < 0) throw new Error('AES 密钥长度不支持：' + key.length);
    var ek = expandKey(key);
    var bytes = data.slice();
    if (!decrypt) {
      if (padding === 'Pkcs7') {
        var pad = 16 - (bytes.length % 16);
        for (var i = 0; i < pad; i++) bytes.push(pad);
      } else if (padding === 'ZeroPadding') {
        while (bytes.length % 16) bytes.push(0);
      } else if (bytes.length % 16) throw new Error('AES NoPadding 数据非 16 倍数');
    }
    if (bytes.length % 16) throw new Error('AES 数据长度非 16 倍数：' + bytes.length);
    var out = [], prev = iv ? iv.slice(0, 16) : new Array(16).fill(0);
    for (var off = 0; off < bytes.length; off += 16) {
      var block = bytes.slice(off, off + 16), res;
      if (!decrypt) {
        if (mode === 'CBC') block = block.map(function (b, i) { return b ^ prev[i]; });
        res = aesBlock(block, ek, false);
        prev = res;
      } else {
        res = aesBlock(block, ek, true);
        if (mode === 'CBC') res = res.map(function (b, i) { return b ^ prev[i]; });
        prev = block;
      }
      out = out.concat(res);
    }
    if (decrypt && padding === 'Pkcs7' && out.length) {
      var p = out[out.length - 1];
      if (p >= 1 && p <= 16) out = out.slice(0, out.length - p);
    }
    if (decrypt && padding === 'ZeroPadding') {
      while (out.length && out[out.length - 1] === 0) out.pop();
    }
    return out;
  }

  function createCryptoJS() {
    var C = {
      enc: { Utf8: UTF8, Base64: BASE64, Hex: HEX, Latin1: LATIN1 },
      mode: { CBC: 'CBC', ECB: 'ECB' },
      pad: { Pkcs7: 'Pkcs7', NoPadding: 'NoPadding', ZeroPadding: 'ZeroPadding' },
      MD5: function (x) { return new WA(md5(toBytes(x))); },
      SHA256: function (x) { return new WA(sha256(toBytes(x))); },
      SHA1: function () { throw new Error('CryptoJS.SHA1 暂不支持'); },
      DES: { encrypt: function () { throw new Error('CryptoJS.DES 暂不支持'); },
             decrypt: function () { throw new Error('CryptoJS.DES 暂不支持'); } },
      AES: {
        encrypt: function (data, key, opts) {
          opts = opts || {};
          var ct = aesCrypt(toBytes(data), toBytes(key), opts.iv ? toBytes(opts.iv) : null,
                            opts.mode || 'CBC', opts.padding || 'Pkcs7', false);
          var wa = new WA(ct);
          return { ciphertext: wa, toString: function () { return BASE64.stringify(wa); } };
        },
        decrypt: function (data, key, opts) {
          opts = opts || {};
          var ct;
          if (typeof data === 'string') ct = BASE64.parse(data).bytes;
          else if (data && data.ciphertext) ct = data.ciphertext.bytes;
          else ct = toBytes(data);
          var pt = aesCrypt(ct, toBytes(key), opts.iv ? toBytes(opts.iv) : null,
                            opts.mode || 'CBC', opts.padding || 'Pkcs7', true);
          return new WA(pt);
        }
      }
    };
    return C;
  }
  if (typeof G.createCryptoJS !== 'function') G.createCryptoJS = createCryptoJS;
})();

''';

/// XPTV 垫片原文（cheerio/CryptoJS）：听书插件包运行时复用同一份
/// HTML 解析与加解密垫片，不另写第二套。
const String xptvJsPrelude = _xptvPrelude;

/// 识别 XPTV 蜘蛛脚本（安装/导入时分流用）：含 createCheerio 或五函数约定。
bool looksLikeXptvSpider(String script) {
  return script.contains('createCheerio') ||
      (script.contains('getCards') &&
          script.contains('getTracks') &&
          script.contains('getPlayinfo') &&
          script.contains('appConfig'));
}

/// 建 XPTV 调用驱动脚本。[action] 为 getConfig/getCards/getTracks/getPlayinfo/search，
/// [ext] 原样 JSON 传入（蜘蛛内 argsify 解析）；[config] 为 $config_str 内容
/// （蜘蛛的注释块配置或用户配置，如 tgs 的 channels、missav 的 enload）。
String buildXptvDriverScript({
  required String script,
  required String action,
  Map<String, dynamic> ext = const {},
  Map<String, dynamic> config = const {},
}) {
  const actions = {'getConfig', 'getCards', 'getTracks', 'getPlayinfo', 'search'};
  if (!actions.contains(action)) {
    throw ArgumentError('未知 XPTV 动作：$action');
  }
  final extJson = jsonEncode(jsonEncode(ext));
  final configJson = jsonEncode(jsonEncode(config));
  final call = action == 'getConfig' ? 'getConfig()' : '$action($extJson)';
  return '''
globalThis.\$config_str = $configJson;
$_xptvPrelude
$script
;(async function(){
  if (typeof $action !== 'function') {
    throw new Error('XPTV 蜘蛛没有定义 $action 函数');
  }
  var raw = await $call;
  // 原生桥只认 setResult：async IIFE 的 return 是 Promise，
  // JSON 序列化只会得到 {}。
  if (typeof raw === 'string') {
    var t = raw.trim();
    setResult(t ? JSON.parse(t) : {});
    return;
  }
  setResult(raw || {});
})().catch(function(e){
  setResult({ __jsError: String((e && e.message) || e) });
});
''';
}

/// 调一次 XPTV 蜘蛛动作，返回解析后的 JSON Map。
Future<Map<String, dynamic>> callXptvSpider({
  required String script,
  required String action,
  Map<String, dynamic> ext = const {},
  Map<String, dynamic> config = const {},
  int timeoutMs = 30000,
}) async {
  final driver = buildXptvDriverScript(
    script: script,
    action: action,
    ext: ext,
    config: config,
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
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    if (decoded is List) return {'list': decoded};
  }
  throw StateError('XPTV 蜘蛛 $action 返回无法解析：$raw');
}

// ---- 到壳模型的映射（分类/列表/详情/播放）----
// getConfig -> {title, site, tabs:[{name, ui, ext}]}：tabs 即分类，ext 原样回传 getCards。
// getCards/search -> {list:[{vod_id,vod_name,vod_pic,vod_remarks,vod_duration,ext}], filter?}
// getTracks -> {list:[{title, tracks:[{name, pan, ext}]}]}：分组=线路，tracks=选集；
//   pan 非空为网盘分享（走网盘/115 链），ext 回传 getPlayinfo。
// getPlayinfo -> {urls:[...], headers:[{...}]}：urls[0] 为播放地址，headers[0] 为播放头。

/// 分类列表：[{name, ext}]，ext 直接作为 getCards 的 ext 基础（再叠 page/filters）。
List<Map<String, dynamic>> xptvCategories(Map<String, dynamic> config) {
  final tabs = config['tabs'];
  if (tabs is! List) return const [];
  return tabs
      .whereType<Map>()
      .map((t) => {
            'name': '${t['name'] ?? ''}',
            'ext': t['ext'] is Map
                ? Map<String, dynamic>.from(t['ext'] as Map)
                : <String, dynamic>{},
          })
      .toList();
}
