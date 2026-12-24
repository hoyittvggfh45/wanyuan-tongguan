import 'dart:convert';

import 'js_bridge.dart';
import 'js_catvod_runtime.dart';

/// dr3 / drpy3 单站 JS 源运行层（2026-12-19 用户发「三站合一短剧」
/// 问能播放这种源吗）。
///
/// 这类源的契约与经典 JS 蜘蛛完全不同，旧驱动原样送进 QuickJS
/// 必死在第一行：
/// - 入口是 ESM `export default { meta, init, home, homeVod,
///   category, detail, play, search, proxy }`，QuickJS 脚本模式
///   不认 `export` 语法；
/// - 每个方法首参是宿主注入的 `ctx`（`ctx.req` 取页、
///   `ctx.getProxyUrl` 拿本地代理基址、`ctx.log` 打日志、
///   可选 `ctx.batchFetch` / `ctx.aesX`），旧驱动调
///   `home()` / `category(tid, pg)` 不传 ctx，源里一碰
///   `ctx.req` 就抛错；
/// - `proxy` 回的是元组 `[status, mime, body, headers, isBase64]`，
///   与壳内 localProxy 的 `{status, mime, bodyBase64, headers}`
///   不是一个形状。
///
/// 本层只做协议适配，不改源文件：`export default` 改写为赋值、
/// 复用 Node 兼容垫片补 URL/TextEncoder/atob 等 Web API、
/// 用原生 request 的 envelope 通道（`__hopeEnvelope`，回
/// status/headers/bodyBase64）实现 `ctx.req`（含 `buffer`
/// 二进制取图，封面 AES 解密靠它）、`ctx.getProxyUrl` 回
/// `proxy://do=js&siteKey=<登记 id>` 让封面/播放列表经
/// 本站 localProxy 会话回源、proxy 元组归一成壳内回包。
///
/// 已知边界（如实标注）：每次调用都是新 QuickJS eval，源内
/// 进程缓存（全量表/封面缓存）不跨调用保留，分类/搜索每次
/// 重新取数；`ctx.aesX` 不提供（源自带纯 JS AES 时走它，
/// 只靠宿主 aesX 的源会如实失败）；`ctx.batchFetch` 是顺序
/// 实现（原生 request 同步阻塞，没有真并行）。

/// 源码是不是 dr3 / drpy3 形态（与 js_spider_package 的
/// analyzeJsSpider 同口径，此处独立实现避免运行层依赖静态层
/// 反向引用成环——静态层不引运行层）。
bool isDr3SpiderScript(String script) {
  final code = script;
  if (RegExp(r"""lang\s*:\s*['"]dr3['"]""").hasMatch(code)) return true;
  final hasExportDefault = RegExp(r'\bexport\s+default\b').hasMatch(code);
  if (!hasExportDefault) return false;
  if (code.contains('ctx.req') && code.contains('ctx.getProxyUrl')) {
    return true;
  }
  // export default + 方法首参 ctx + meta.title：dr3 契约三件套。
  final hasCtxMethod = RegExp(
    r'\b(?:home|homeVod|category|detail|play|search|proxy)\s*\(\s*ctx\b',
  ).hasMatch(code);
  final hasMetaTitle = RegExp(
    r'''meta\s*:\s*\{[^}]*?title\s*:\s*['"]''',
    dotAll: true,
  ).hasMatch(code);
  return hasCtxMethod && hasMetaTitle;
}

/// 组装一次 dr3 调用的完整脚本：捕获原生 request/print +
/// Node 兼容垫片 + 源脚本（export default 改写）+ 驱动。
/// Node 全链验证台从本文件按标记抽取驱动原文复用同一份文本。
String buildDr3DriverScript({
  required String script,
  required String operation,
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String flag = '',
  String playId = '',
  Map<String, String> params = const {},
  String proxyBase = '',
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
    throw ArgumentError('未知 dr3 动作：$operation');
  }
  final transformed = script.replaceFirst(
    RegExp(r'\bexport\s+default\b'),
    'var __dr3_spider =',
  );
  // ext 可能是 JSON 串（TVBox 配置里蜘蛛 ext 常写对象）：能解
  // 开就按对象给 init，解不开原样字符串给，源自己判。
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
    'proxyBase': proxyBase,
    'ext': extValue,
  };
  return [
    // 原生全局先捕获：垫片可能改写 fetch/request，ctx.req 必须
    // 走原生 envelope 通道拿二进制与状态码。
    'var __dr3NativeRequest = (typeof request === "function") ? request : null;',
    'var __dr3NativePrint = (typeof print === "function") ? print '
        ': ((typeof log === "function") ? log : null);',
    nodeCompatPrelude,
    transformed,
    dr3DriverTemplate
        .replaceAll('__DR3_OP__', operation)
        .replaceAll('__DR3_ARGS__', jsonEncode(args)),
  ].join('\n');
}

// __DR3_DRIVER_BEGIN__
/// 驱动模板：占位符 __DR3_OP__ / __DR3_ARGS__ 由组装方替换。
/// 结果经原生桥 setResult 回传，async 抛错经 __jsError 带诊断。
const String dr3DriverTemplate = r'''
;(async function () {
  var __args = __DR3_ARGS__;
  function __b64ToBytes(text) {
    var clean = String(text || '').replace(/[^A-Za-z0-9+/=]/g, '');
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var out = [];
    for (var i = 0; i < clean.length; i += 4) {
      var a = chars.indexOf(clean[i]);
      var b = chars.indexOf(clean[i + 1]);
      var c = clean[i + 2] === '=' ? -1 : chars.indexOf(clean[i + 2]);
      var d = clean[i + 3] === '=' ? -1 : chars.indexOf(clean[i + 3]);
      if (a < 0 || b < 0) break;
      out.push(((a << 2) | (b >> 4)) & 255);
      if (c >= 0) out.push((((b & 15) << 4) | (c >> 2)) & 255);
      if (d >= 0 && c >= 0) out.push((((c & 3) << 6) | d) & 255);
    }
    return new Uint8Array(out);
  }
  function __bytesToB64(bytes) {
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var out = '';
    for (var i = 0; i < bytes.length; i += 3) {
      var b0 = bytes[i];
      var b1 = i + 1 < bytes.length ? bytes[i + 1] : 0;
      var b2 = i + 2 < bytes.length ? bytes[i + 2] : 0;
      out += chars.charAt(b0 >> 2);
      out += chars.charAt(((b0 & 3) << 4) | (b1 >> 4));
      out += i + 1 < bytes.length ? chars.charAt(((b1 & 15) << 2) | (b2 >> 6)) : '=';
      out += i + 2 < bytes.length ? chars.charAt(b2 & 63) : '=';
    }
    return out;
  }
  function __toBytes(value) {
    if (value === null || value === undefined) return new Uint8Array(0);
    if (value instanceof Uint8Array) return value;
    if (value instanceof ArrayBuffer) return new Uint8Array(value);
    if (Array.isArray(value)) return new Uint8Array(value);
    if (typeof value === 'string') {
      return new TextEncoder().encode(value);
    }
    if (value && typeof value.length === 'number') {
      var out = new Uint8Array(value.length);
      for (var i = 0; i < value.length; i++) out[i] = value[i] & 255;
      return out;
    }
    return new TextEncoder().encode(String(value));
  }
  function __reqOnce(url, opts) {
    opts = opts || {};
    if (typeof __dr3NativeRequest !== 'function') {
      throw new Error('当前引擎没有网络宿主函数，无法请求：' + url);
    }
    var headers = {};
    var rawHeaders = opts.headers || {};
    Object.keys(rawHeaders).forEach(function (k) {
      headers[k] = String(rawHeaders[k]);
    });
    var body = opts.body;
    var bodyText;
    if (body !== undefined && body !== null) {
      if (typeof body === 'string') {
        bodyText = body;
      } else if (typeof URLSearchParams !== 'undefined' &&
          body instanceof URLSearchParams) {
        bodyText = body.toString();
      } else if (typeof body === 'object') {
        var contentType = '';
        Object.keys(headers).forEach(function (k) {
          if (k.toLowerCase() === 'content-type') contentType = headers[k];
        });
        if (contentType.indexOf('json') >= 0) {
          bodyText = JSON.stringify(body);
        } else {
          bodyText = Object.keys(body).map(function (k) {
            return encodeURIComponent(k) + '=' +
              encodeURIComponent(String(body[k]));
          }).join('&');
        }
      } else {
        bodyText = String(body);
      }
    }
    var binary = !!(opts.buffer || opts.binary);
    var request = {
      url: String(url),
      method: String(opts.method || (bodyText !== undefined ? 'POST' : 'GET')),
      headers: headers,
      __hopeEnvelope: 1,
      timeoutMs: opts.timeout || opts.timeoutMs || 0,
      limit: opts.limit || 0,
      binary: binary,
      followRedirects: opts.followRedirects !== false
    };
    if (bodyText !== undefined) request.body = bodyText;
    var raw = __dr3NativeRequest(request);
    var envelope = null;
    try { envelope = JSON.parse(raw); } catch (e) { envelope = null; }
    if (!envelope || envelope.ok !== true) {
      throw new Error((envelope && envelope.error) ||
        ('网络请求失败：' + url));
    }
    return {
      content: binary
        ? __b64ToBytes(envelope.bodyBase64 || '')
        : (envelope.body || ''),
      status: envelope.status || 0,
      headers: envelope.headers || {},
      url: envelope.url || String(url)
    };
  }
  var ctx = {
    req: async function (url, opts) { return __reqOnce(url, opts); },
    // 原生 request 同步阻塞，没有真并行：顺序取回，失败位回 null，
    // 与 dr3 batchFetch 的「整页封面一次拿回」语义一致、只是慢些。
    batchFetch: async function (tasks) {
      var out = [];
      var list = tasks || [];
      for (var i = 0; i < list.length; i++) {
        var task = list[i] || {};
        try {
          var res = __reqOnce(task.url, task.options || task);
          out.push(res.content);
        } catch (e) {
          out.push(null);
        }
      }
      return out;
    },
    getProxyUrl: async function () { return __args.proxyBase || ''; },
    // _lib/worker 依赖托管（央视频 wasm 胶水同路）：源包
    // _lib 文件随源落盘并注入模块注册表，ctx.lib.wasm.load
    // /ctx.lib.load 按文件名取模块，ctx.lib.read 回源码。
    lib: {
      load: async function (path) {
        if (typeof __hmLibRequire !== 'function') {
          throw new Error('源依赖库未随源落盘：' + path);
        }
        return __hmLibRequire(path);
      },
      wasm: {
        load: async function (path) {
          if (typeof __hmLibRequire !== 'function') {
            throw new Error('源依赖库未随源落盘：' + path);
          }
          return __hmLibRequire(path);
        }
      }
    },
    log: function () {
      var text = Array.prototype.map.call(arguments, function (v) {
        return String(v);
      }).join(' ');
      if (typeof __dr3NativePrint === 'function') {
        try { __dr3NativePrint('[dr3] ' + text); } catch (e) {}
      } else if (typeof console !== 'undefined' && console.log) {
        console.log('[dr3] ' + text);
      }
    }
  };
  try {
    if (typeof __dr3_spider === 'undefined' || !__dr3_spider) {
      throw new Error('dr3 源没有 export default 入口');
    }
    var spider = __dr3_spider;
    if (typeof spider.init === 'function') {
      await spider.init.call(spider, ctx, __args.ext);
    }
    var op = '__DR3_OP__';
    var fn = spider[op];
    if (typeof fn !== 'function') {
      throw new Error('dr3 源没有实现 ' + op + ' 方法');
    }
    var result;
    if (op === 'home') {
      result = await fn.call(spider, ctx, false);
    } else if (op === 'homeVod') {
      result = await fn.call(spider, ctx);
    } else if (op === 'category') {
      result = await fn.call(spider, ctx, __args.tid, __args.page, false, {});
    } else if (op === 'detail') {
      result = await fn.call(spider, ctx, __args.vodId, __args.vodId);
    } else if (op === 'play') {
      result = await fn.call(spider, ctx, __args.flag, __args.playId, []);
    } else if (op === 'search') {
      result = await fn.call(spider, ctx, __args.query, false, __args.page);
    } else if (op === 'proxy') {
      result = await fn.call(spider, ctx, __args.params);
      // dr3 proxy 元组 [status, mime, body, headers, isBase64]
      // 归一成壳内 localProxy 回包 {status, mime, bodyBase64, headers}。
      if (Array.isArray(result)) {
        var body = result[2];
        var isB64 = result[4] === 1 || result[4] === true;
        var bodyBase64;
        if (body === null || body === undefined) {
          bodyBase64 = '';
        } else if (isB64 && typeof body === 'string') {
          bodyBase64 = body.replace(/\s/g, '');
        } else {
          bodyBase64 = __bytesToB64(__toBytes(body));
        }
        result = {
          status: result[0] || 200,
          mime: result[1] || '',
          bodyBase64: bodyBase64,
          headers: result[3] || {}
        };
      } else if (!result || typeof result !== 'object') {
        result = { status: 404, mime: '', bodyBase64: '', headers: {} };
      }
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
// __DR3_DRIVER_END__

/// 调一次 dr3 源动作，返回解析后的 JSON Map。
/// [proxyBase] 是 `ctx.getProxyUrl()` 的回值，形如
/// `proxy://do=js&siteKey=<登记 id>`：源拼出的封面/播放
/// 列表地址带这个前缀，壳内封面解析与播放会话据此把请求
/// 分发回本站 proxy 钩子。
Future<Map<String, dynamic>> callDr3Spider({
  required String script,
  required String operation,
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String flag = '',
  String playId = '',
  Map<String, String> params = const {},
  String proxyBase = '',
  String ext = '',
  int timeoutMs = 60000,
}) async {
  final driver = buildDr3DriverScript(
    script: script,
    operation: operation,
    tid: tid,
    page: page,
    query: query,
    vodId: vodId,
    flag: flag,
    playId: playId,
    params: params,
    proxyBase: proxyBase,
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
