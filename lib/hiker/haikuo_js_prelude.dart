import 'dart:convert';

import 'haikuo_runtime_html.dart';

/// 海阔二期（壳内一体化）的 QuickJS 垫片与驱动组装。
///
/// 一期运行时在 WebView 里跑规则；二期把声明式规则搬到安卓
/// QuickJS 桥（`JsBridge.evalRaw`）里直跑：原生全局已有海阔形状
/// 的同步 `fetch/request/get/post/pdfa/pdfh/pd/setResult`，本文件
/// 补上 WebView 运行时才有的那层 API（fetch 的 options 形态、
/// `$().lazyRule`、`getCryptoJS`、变量存储等），并把每次调用组装
/// 成一支完整脚本：存原生引用 → CryptoJS 工厂 → 垫片 → 本次
/// 全局（MY_URL 等）→ preRule → 规则脚本 → 结果信封回传。
///
/// 信封：垫片的 setResult 只记账，脚本尾统一经原生 setResult
/// 回传 `{__hkEnvelope:1, items, vars, lazy}`，Dart 侧拆封。

/// 从一期运行时 HTML 里抽出 CryptoJS 工厂原文（标记之间，含
/// `var CryptoJS = __cryptoJSFactory();` 与 `getCryptoJS()` 定义），
/// 保证二期与一期用同一份 CryptoJS 实现，不另抄一份。
String haikuoCryptoFactorySource() {
  const startFn = 'function __cryptoJSFactory()';
  const endMarker = '// __CRYPTOJS_FACTORY_END__';
  final start = haikuoRuntimeHtml.indexOf(startFn);
  final end = haikuoRuntimeHtml.indexOf(endMarker);
  if (start < 0 || end < 0 || end <= start) return '';
  return haikuoRuntimeHtml.substring(start, end).trim();
}

/// 海阔垫片（JS）：在原生全局之上补齐声明式规则常用 API。
///
/// 全部用赋值不用函数声明：原生全局（fetch/request/setResult…）
/// 必须先被驱动存进 `__HK_NATIVE`，函数声明会提升、抢在存档
/// 之前覆盖原生引用。垫片里出现的 `__HK_*` 都由驱动注入。
const String haikuoJsPrelude = r'''
// ---------- 基础别名与摘要钩子（CryptoJS 工厂的外部依赖） ----------
var window = globalThis;
function __hkHexToBytes(hex) {
  var clean = String(hex || '').replace(/[^0-9a-fA-F]/g, '');
  var out = [];
  for (var i = 0; i + 1 < clean.length; i += 2) out.push(parseInt(clean.substr(i, 2), 16));
  return out;
}
function __hkBytesToHex(bytes) {
  var s = '';
  for (var i = 0; i < bytes.length; i++) {
    var h = (bytes[i] & 255).toString(16);
    s += h.length < 2 ? '0' + h : h;
  }
  return s;
}
function __hkSha1(bytes) {
  var H = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
  var ml = bytes.length;
  var bitLenHi = Math.floor(ml / 0x20000000), bitLenLo = (ml << 3) >>> 0;
  var data = bytes.slice();
  data.push(0x80);
  while (data.length % 64 !== 56) data.push(0);
  data.push((bitLenHi >>> 24) & 255, (bitLenHi >>> 16) & 255, (bitLenHi >>> 8) & 255, bitLenHi & 255,
            (bitLenLo >>> 24) & 255, (bitLenLo >>> 16) & 255, (bitLenLo >>> 8) & 255, bitLenLo & 255);
  var W = new Array(80);
  function rol(x, n) { return ((x << n) | (x >>> (32 - n))) | 0; }
  for (var off = 0; off < data.length; off += 64) {
    for (var t = 0; t < 16; t++) {
      W[t] = ((data[off + t * 4] << 24) | (data[off + t * 4 + 1] << 16) |
              (data[off + t * 4 + 2] << 8) | data[off + t * 4 + 3]) | 0;
    }
    for (var t2 = 16; t2 < 80; t2++) W[t2] = rol(W[t2 - 3] ^ W[t2 - 8] ^ W[t2 - 14] ^ W[t2 - 16], 1);
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4];
    for (var i = 0; i < 80; i++) {
      var f, k;
      if (i < 20) { f = (b & c) | (~b & d); k = 0x5A827999; }
      else if (i < 40) { f = b ^ c ^ d; k = 0x6ED9EBA1; }
      else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
      else { f = b ^ c ^ d; k = 0xCA62C1D6; }
      var tmp = (rol(a, 5) + f + e + k + W[i]) | 0;
      e = d; d = c; c = rol(b, 30); b = a; a = tmp;
    }
    H[0] = (H[0] + a) | 0; H[1] = (H[1] + b) | 0; H[2] = (H[2] + c) | 0;
    H[3] = (H[3] + d) | 0; H[4] = (H[4] + e) | 0;
  }
  var out = [];
  for (var j = 0; j < 5; j++) {
    out.push((H[j] >>> 24) & 255, (H[j] >>> 16) & 255, (H[j] >>> 8) & 255, H[j] & 255);
  }
  return out;
}
var __hkSha256K = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
];
function __hkSha256(bytes) {
  var H = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
  var ml = bytes.length;
  var bitLenHi = Math.floor(ml / 0x20000000), bitLenLo = (ml << 3) >>> 0;
  var data = bytes.slice();
  data.push(0x80);
  while (data.length % 64 !== 56) data.push(0);
  data.push((bitLenHi >>> 24) & 255, (bitLenHi >>> 16) & 255, (bitLenHi >>> 8) & 255, bitLenHi & 255,
            (bitLenLo >>> 24) & 255, (bitLenLo >>> 16) & 255, (bitLenLo >>> 8) & 255, bitLenLo & 255);
  var W = new Array(64);
  function rr(x, n) { return ((x >>> n) | (x << (32 - n))) | 0; }
  for (var off = 0; off < data.length; off += 64) {
    for (var t = 0; t < 16; t++) {
      W[t] = ((data[off + t * 4] << 24) | (data[off + t * 4 + 1] << 16) |
              (data[off + t * 4 + 2] << 8) | data[off + t * 4 + 3]) | 0;
    }
    for (var t2 = 16; t2 < 64; t2++) {
      var s0 = rr(W[t2 - 15], 7) ^ rr(W[t2 - 15], 18) ^ (W[t2 - 15] >>> 3);
      var s1 = rr(W[t2 - 2], 17) ^ rr(W[t2 - 2], 19) ^ (W[t2 - 2] >>> 10);
      W[t2] = (W[t2 - 16] + s0 + W[t2 - 7] + s1) | 0;
    }
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
    for (var i = 0; i < 64; i++) {
      var S1 = rr(e, 6) ^ rr(e, 11) ^ rr(e, 25);
      var ch = (e & f) ^ (~e & g);
      var t1 = (h + S1 + ch + __hkSha256K[i] + W[i]) | 0;
      var S0 = rr(a, 2) ^ rr(a, 13) ^ rr(a, 22);
      var mj = (a & b) ^ (a & c) ^ (b & c);
      var t2 = (S0 + mj) | 0;
      h = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2) | 0;
    }
    H[0] = (H[0] + a) | 0; H[1] = (H[1] + b) | 0; H[2] = (H[2] + c) | 0; H[3] = (H[3] + d) | 0;
    H[4] = (H[4] + e) | 0; H[5] = (H[5] + f) | 0; H[6] = (H[6] + g) | 0; H[7] = (H[7] + h) | 0;
  }
  var out = [];
  for (var j = 0; j < 8; j++) {
    out.push((H[j] >>> 24) & 255, (H[j] >>> 16) & 255, (H[j] >>> 8) & 255, H[j] & 255);
  }
  return out;
}
var __hkSha512K = [
  '428a2f98d728ae22', '7137449123ef65cd', 'b5c0fbcfec4d3b2f', 'e9b5dba58189dbbc',
  '3956c25bf348b538', '59f111f1b605d019', '923f82a4af194f9b', 'ab1c5ed5da6d8118',
  'd807aa98a3030242', '12835b0145706fbe', '243185be4ee4b28c', '550c7dc3d5ffb4e2',
  '72be5d74f27b896f', '80deb1fe3b1696b1', '9bdc06a725c71235', 'c19bf174cf692694',
  'e49b69c16ef14ad2', 'efbe4786384f25e3', '0fc19dc68b8cd5b5', '240ca1cc77ac9c65',
  '2de92c6f592b0275', '4a7484aa6ea6e483', '5cb0a9dcbd41fbd4', '76f988da831153b5',
  '983e5152ee66dfab', 'a831c66d2db43210', 'b00327c898fb213f', 'bf597fc7beef0ee4',
  'c6e00bf33da88fc2', 'd5a79147930aa725', '06ca6351e003826f', '142929670a0e6e70',
  '27b70a8546d22ffc', '2e1b21385c26c926', '4d2c6dfc5ac42aed', '53380d139d95b3df',
  '650a73548baf63de', '766a0abb3c77b2a8', '81c2c92e47edaee6', '92722c851482353b',
  'a2bfe8a14cf10364', 'a81a664bbc423001', 'c24b8b70d0f89791', 'c76c51a30654be30',
  'd192e819d6ef5218', 'd69906245565a910', 'f40e35855771202a', '106aa07032bbd1b8',
  '19a4c116b8d2d0c8', '1e376c085141ab53', '2748774cdf8eeb99', '34b0bcb5e19b48a8',
  '391c0cb3c5c95a63', '4ed8aa4ae3418acb', '5b9cca4f7763e373', '682e6ff3d6b2b8a3',
  '748f82ee5defb2fc', '78a5636f43172f60', '84c87814a1f0ab72', '8cc702081a6439ec',
  '90befffa23631e28', 'a4506cebde82bde9', 'bef9a3f7b2c67915', 'c67178f2e372532b',
  'ca273eceea26619c', 'd186b8c721c0c207', 'eada7dd6cde0eb1e', 'f57d4f7fee6ed178',
  '06f067aa72176fba', '0a637dc5a2c898a6', '113f9804bef90dae', '1b710b35131c471b',
  '28db77f523047d84', '32caab7b40c72493', '3c9ebe0a15c9bebc', '431d67c49c100d4c',
  '4cc5d4becb3e42b6', '597f299cfc657e2a', '5fcb6fab3ad6faec', '6c44198c4a475817'
].map(function (h) { return BigInt('0x' + h); });
function __hkSha512(bytes) {
  if (typeof BigInt === 'undefined') return [];
  var M = (BigInt(1) << BigInt(64)) - BigInt(1);
  function rr(x, n) { n = BigInt(n); return ((x >> n) | (x << (BigInt(64) - n))) & M; }
  var H = [
    '6a09e667f3bcc908', 'bb67ae8584caa73b', '3c6ef372fe94f82b', 'a54ff53a5f1d36f1',
    '510e527fade682d1', '9b05688c2b3e6c1f', '1f83d9abfb41bd6b', '5be0cd19137e2179'
  ].map(function (h) { return BigInt('0x' + h); });
  var ml = bytes.length;
  var data = bytes.slice();
  data.push(0x80);
  while (data.length % 128 !== 112) data.push(0);
  var bitLen = BigInt(ml) * BigInt(8);
  for (var i = 15; i >= 0; i--) { data.push(Number((bitLen >> BigInt(i * 8)) & BigInt(255))); }
  var W = new Array(80);
  for (var off = 0; off < data.length; off += 128) {
    for (var t = 0; t < 16; t++) {
      var v = BigInt(0);
      for (var b = 0; b < 8; b++) v = (v << BigInt(8)) | BigInt(data[off + t * 8 + b]);
      W[t] = v;
    }
    for (var t2 = 16; t2 < 80; t2++) {
      var s0 = rr(W[t2 - 15], 1) ^ rr(W[t2 - 15], 8) ^ (W[t2 - 15] >> BigInt(7));
      var s1 = rr(W[t2 - 2], 19) ^ rr(W[t2 - 2], 61) ^ (W[t2 - 2] >> BigInt(6));
      W[t2] = (W[t2 - 16] + s0 + W[t2 - 7] + s1) & M;
    }
    var a = H[0], b2 = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
    for (var i2 = 0; i2 < 80; i2++) {
      var S1 = rr(e, 28) ^ rr(e, 34) ^ rr(e, 39);
      var ch = (e & f) ^ ((~e & M) & g);
      var t1 = (h + S1 + ch + __hkSha512K[i2] + W[i2]) & M;
      var S0 = rr(a, 28) ^ rr(a, 34) ^ rr(a, 39);
      var mj = (a & b2) ^ (a & c) ^ (b2 & c);
      var t2b = (S0 + mj) & M;
      h = g; g = f; f = e; e = (d + t1) & M; d = c; c = b2; b2 = a; a = (t1 + t2b) & M;
    }
    H[0] = (H[0] + a) & M; H[1] = (H[1] + b2) & M; H[2] = (H[2] + c) & M; H[3] = (H[3] + d) & M;
    H[4] = (H[4] + e) & M; H[5] = (H[5] + f) & M; H[6] = (H[6] + g) & M; H[7] = (H[7] + h) & M;
  }
  var out = [];
  for (var j = 0; j < 8; j++) {
    for (var b3 = 7; b3 >= 0; b3--) out.push(Number((H[j] >> BigInt(b3 * 8)) & BigInt(255)));
  }
  return out;
}
function __hkHashBytes(op, bytes) {
  if (op === 'sha1') return __hkSha1(bytes);
  if (op === 'sha256') return __hkSha256(bytes);
  if (op === 'sha512') return __hkSha512(bytes);
  return [];
}
function __hkHmacBytes(op, keyBytes, msgBytes) {
  var blockSize = op === 'sha512' ? 128 : 64;
  var key = keyBytes.slice();
  if (key.length > blockSize) key = __hkHashBytes(op, key);
  while (key.length < blockSize) key.push(0);
  var ipad = [], opad = [];
  for (var i = 0; i < blockSize; i++) { ipad.push(key[i] ^ 0x36); opad.push(key[i] ^ 0x5c); }
  var inner = __hkHashBytes(op, ipad.concat(msgBytes));
  return __hkHashBytes(op, opad.concat(inner));
}
globalThis.__haikuoHash = function (op, hexText, isHex) {
  var bytes = isHex ? __hkHexToBytes(hexText) : __hkHexToBytes(__hkBytesToHex(String(hexText || '').split('').map(function (c) { return c.charCodeAt(0) & 255; })));
  if (op === 'md5') return '';
  return __hkBytesToHex(__hkHashBytes(op, bytes));
};
globalThis.__haikuoHmac = function (op, keyHex, msgHex) {
  if (op === 'md5') return '';
  return __hkBytesToHex(__hkHmacBytes(op, __hkHexToBytes(keyHex), __hkHexToBytes(msgHex)));
};
globalThis.__haikuoPbkdf2 = function (pwHex, saltHex, iterations, keyBytes, hash) {
  var op = hash || 'sha1';
  if (op === 'md5') return '';
  var pw = __hkHexToBytes(pwHex), salt = __hkHexToBytes(saltHex);
  var out = [];
  var block = 1;
  while (out.length < keyBytes) {
    var msg = salt.concat([(block >>> 24) & 255, (block >>> 16) & 255, (block >>> 8) & 255, block & 255]);
    var u = __hkHmacBytes(op, pw, msg);
    var t = u.slice();
    for (var i = 1; i < iterations; i++) {
      u = __hkHmacBytes(op, pw, u);
      for (var j = 0; j < t.length; j++) t[j] ^= u[j];
    }
    out = out.concat(t);
    block++;
  }
  return __hkBytesToHex(out.slice(0, keyBytes));
};

// ---------- 结果记账（原生 setResult 由驱动在尾部统一回传信封） ----------
var __HK_RESULT = undefined;
var __HK_RESULT_SET = false;
function __hkUnpackItems(items) {
  if (items && !Array.isArray(items) && Array.isArray(items.data)) return items.data;
  return items;
}
setResult = function (items) { __HK_RESULT_SET = true; __HK_RESULT = __hkUnpackItems(items); };
setHomeResult = setResult;
setSearchResult = setResult;
addResult = function (items) {
  var list = __hkUnpackItems(items);
  if (!Array.isArray(list)) list = list ? [list] : [];
  if (!__HK_RESULT_SET || !Array.isArray(__HK_RESULT)) { __HK_RESULT = list; __HK_RESULT_SET = true; }
  else __HK_RESULT = __HK_RESULT.concat(list);
};
setPreResult = function (items) { __HK_PRE_RESULT = __hkUnpackItems(items); };
setPage = function () {};
refreshPage = function () {};

// ---------- 网络：fetch/request 补齐海阔形态（原生只回正文） ----------
function __hkMergeHeaders(headers) {
  var out = {};
  if (headers && typeof headers === 'object') {
    for (var k in headers) { if (Object.prototype.hasOwnProperty.call(headers, k)) out[k] = headers[k]; }
  }
  if (typeof __HK_UA !== 'undefined' && __HK_UA) {
    var hasUa = false;
    for (var k2 in out) { if (k2.toLowerCase() === 'user-agent') { hasUa = true; break; } }
    if (!hasUa) out['User-Agent'] = __HK_UA;
  }
  return out;
}
function __hkSubstituteFetchUrl(url) {
  // 与一期 substituteTemplates 同口径的常用部分：模板占位在
  // fetch 时按当前分类/页码代入（分段形态的 MY_URL 不走这里）。
  var out = String(url || '');
  if (/^(hiker|js|data|file|blob):/i.test(out)) return out;
  var ctx = (typeof __HK_CTX !== 'undefined' && __HK_CTX) || {};
  var page = Number(ctx.page || 1) || 1;
  var fp = /\[firstPage=([^\]]*)\]/.exec(out);
  if (fp) {
    if (page === 1) out = fp[1];
    else out = out.replace(/\[firstPage=[^\]]*\]/, '');
  }
  out = out.replace(/fypage@(-?\d+)@\*(-?\d+)@/g, function (m, s, st) { return String(Number(s) + (page - 1) * Number(st)); });
  out = out.replace(/fypage@(-?\d+)(?!@)/g, function (m, off) { return String(page + Number(off)); });
  out = out.replace(/\bfypage\b/g, String(page));
  out = out.replace(/\bfyclass\b/g, String(ctx.cls || ''));
  out = out.replace(/\bfyarea\b/g, String(ctx.area || ''));
  out = out.replace(/\bfyyear\b/g, String(ctx.year || ''));
  out = out.replace(/\bfysort\b/g, String(ctx.sort || ''));
  out = out.replace(/fyAll/g, String(ctx.area || ctx.year || ctx.sort || ctx.cls || ''));
  out = out.replace(/%%/g, '**');
  if (out.indexOf('**') >= 0) out = out.split('**').join(String(ctx.keyword || ''));
  // ##分类##页 是壳内分段标记，永远不许发给服务器：声明链
  // fetch(MY_URL) 或规则 fetch(带分段尾巴的地址) 时剥掉尾巴，
  // 否则站方对 ## 地址一律回首页，每个分类列表都一样。
  if (/^https?:\/\//i.test(out)) {
    var segAt = out.indexOf('##');
    if (segAt > 0) out = out.substring(0, segAt);
  }
  return out;
}
// 请求体归一（2026-12-06 修「每一集播出来都是同一个内容」）：
// 海阔里 `fetch(url, {method:'POST', body:{deviceId:'h5:…'}})`、
// `post(url, {page:1})` 这种「对象体」写法极常见，原生只收字符串，
// 老实现 `String(body)` 得到的是 "[object Object]"——接口一律 4xx，
// 规则 catch 里退回默认/兜底地址，于是不管点哪一集都播同一条。
// 这里按海阔口径序列化：对象体走 JSON，并补 Content-Type。
function __hkBodyOf(options, headers) {
  var body = options.body;
  if (body === undefined || body === null) return '';
  if (typeof body === 'string') return body;
  if (typeof body === 'object') {
    var hasCt = false;
    for (var k in headers) {
      if (Object.prototype.hasOwnProperty.call(headers, k) &&
          k.toLowerCase() === 'content-type') { hasCt = true; break; }
    }
    if (!hasCt && headers && typeof headers === 'object') {
      headers['Content-Type'] = 'application/json';
    }
    try { return JSON.stringify(body); } catch (e) { return String(body); }
  }
  return String(body);
}
function __hkRequest(url, options) {
  options = options || {};
  var target = typeof url === 'object' && url !== null ? String(url.url || '') : String(url || '');
  if (typeof url === 'object' && url !== null) {
    options = Object.assign({}, url, options);
    if (options.url) target = String(options.url);
  }
  target = __hkSubstituteFetchUrl(target);
  var __hkHeaders = __hkMergeHeaders(options.headers || {});
  var body = __HK_NATIVE.request({
    url: target,
    method: String(options.method || 'GET').toUpperCase(),
    headers: __hkHeaders,
    body: __hkBodyOf(options, __hkHeaders),
    // 规则给的 timeout（毫秒）原样转发，原生认了就按它限时，
    // 不认也无害——以前直接丢掉，慢请求一律吃原生默认上限。
    timeoutMs: Number(options.timeout || options.timeoutMs || 0) || 0
  });
  if (options.withHeaders) {
    // 原生请求层不回响应头：如实给空头表，只带正文（与 idj 运行时
    // 同一已知差异，规则按 body 取数不受影响）。
    return JSON.stringify({ body: body, headers: {} });
  }
  return body;
}
// 云盾标记守卫：原生 fetch 确认被 Cloudflare 挡住时，正文前加 \u0001CF
// 前缀回传（2026-12-06）。这里翻成中文错误抛出去，用户在站点页看到的是
// 「被盾挡住」而不是「暂无内容」——两者壳里能做的事完全不同。
function __hkGuardBlocked(out) {
  var text = typeof out === 'string' ? out : String(out == null ? '' : out);
  if (text.length > 2 && text.charCodeAt(0) === 1 && text.slice(1, 3) === 'CF') {
    throw new Error('这个站被 Cloudflare 盾挡住了（不是规则本身的问题），需要过盾中转才能取到内容');
  }
  return out;
}
fetch = function (url, options) {
  if (options && typeof options === 'object') return __hkGuardBlocked(__hkRequest(url, options));
  // 2026-12-06 修「鉴黄师这类站首页零条 / 播放页取不到」：无头
  // fetch(url) 原来直接走 __HK_NATIVE.fetch(url)，一个请求头都不带
  // —— 规则里写的 UA（__HK_UA）在这条路上丢了，站点按空 UA 或非浏览器
  // UA 直接回挑战页/403；而且原生那条 fetch 的过盾兜底只认无头请求，
  // 伪装通道在 Android 上又装不起来。统一改走 __hkRequest：合上规则 UA，
  // 走原生 requestJson 的「直连 → 过盾通道」完整升级链。
  return __hkGuardBlocked(__hkRequest(url, { headers: {} }));
};
fetchPC = fetch;
request = function (url, options) { return __hkGuardBlocked(__hkRequest(url, options || {})); };
get = function (url, headers) {
  return __hkGuardBlocked(__hkRequest(url, { method: 'GET', headers: headers || {} }));
};
post = function (url, body, options) {
  var headers = {};
  if (options && typeof options === 'object') {
    headers = options.headers || options;
  }
  return __hkGuardBlocked(__hkRequest(url, { method: 'POST', headers: headers, body: body }));
};

// ---------- 变量存储（会话级，信封回传 Dart 持久化） ----------
if (typeof __HK_VARS !== 'object' || __HK_VARS === null) var __HK_VARS = {};
getVar = function (key, fallback) {
  var k = String(key);
  if (Object.prototype.hasOwnProperty.call(__HK_VARS, k)) return __HK_VARS[k];
  return fallback === undefined ? '' : fallback;
};
putVar = function (key, value) {
  if (key !== null && typeof key === 'object') {
    if (typeof key.key === 'string') putVar(key.key, key.value);
    return;
  }
  __HK_VARS[String(key)] = value == null ? '' : String(value);
};
clearVar = function (key) {
  if (key === undefined || key === null || key === '') __HK_VARS = {};
  else delete __HK_VARS[String(key)];
};
getMyVar = getVar;
putMyVar = putVar;
// 官方 8.83 的 myVar 族（指南 3.17）：清 / 列键。原生路的 __HK_VARS 本来就
// 按 program 隔离，myVar 与 var 共用同一仓（与 putMyVar 同口径），所以
// clearMyVar 等价于清本规则的仓；列键时把内部旁路键（`__hk_` 前缀）滤掉，
// 免得规则把壳自己的记账当成自己的变量。
clearMyVar = function (key) {
  if (key === undefined || key === null || key === '') {
    __HK_VARS = {};
    storage0 = {};
    return;
  }
  delete __HK_VARS[String(key)];
};
listMyVarKeys = function () {
  var out = [];
  for (var k in __HK_VARS) {
    if (!Object.prototype.hasOwnProperty.call(__HK_VARS, k)) continue;
    if (k.indexOf('__hk_') === 0) continue;
    out.push(k);
  }
  return out;
};
var storage0 = {};
try {
  var __hkStored0 = __HK_VARS['__hk_storage0__'];
  if (typeof __hkStored0 === 'string' && __hkStored0) storage0 = JSON.parse(__hkStored0) || {};
} catch (e) { storage0 = {}; }

// ---------- 杂项 ----------
// 纯函数补齐（指南 3.17/3.18，运行页已有、原生路缺）：
//   joinUrl        拼相对地址（10 条规则）
//   hexToBytes     16 进制串→字节数组（配 toHex 管线）
//   hexToBase64    16 进制串→base64（17 条）
//   toCorrectJSONString  纠正 JSON 串（4 条）
joinUrl = function (base, rel) {
  var b = String(base == null ? '' : base);
  var r = String(rel == null ? '' : rel);
  if (!r) return b;
  if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(r)) return r;
  if (r.indexOf('//') === 0) {
    var m = b.match(/^([a-zA-Z][a-zA-Z0-9+.-]*:)/);
    return (m ? m[1] : 'http:') + r;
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
};
hexToBytes = function (hex) {
  var s = String(hex == null ? '' : hex).replace(/[^0-9a-fA-F]/g, '');
  var out = [];
  for (var i = 0; i + 1 < s.length; i += 2) out.push(parseInt(s.substr(i, 2), 16));
  return out;
};
hexToBase64 = function (hex) {
  var bytes = hexToBytes(hex);
  var bin = '';
  for (var i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  try { return btoa(bin); } catch (e) { return ''; }
};
toCorrectJSONString = function (text) {
  var s = String(text == null ? '' : text);
  try { JSON.parse(s); return s; } catch (e) {}
  // 常见病：单引号、裸键、尾逗号。按顺序修一轮再回（仍不合法就回原文）。
  var t = s
    .replace(/^\uFEFF/, '')
    .replace(/,\s*([}\]])/g, '$1')
    .replace(/([{\[])\s*'/g, '$1"')
    .replace(/'\s*([}\]])/g, '"$1')
    .replace(/'\s*:/g, '":')
    .replace(/:\s*'/g, ':"')
    .replace(/,\s*'/g, ',"')
    .replace(/'\s*,/g, '",')
    .replace(/([{,]\s*)([A-Za-z_$][A-Za-z0-9_$]*)\s*:/g, '$1"$2":');
  try { JSON.parse(t); return t; } catch (e) { return s; }
};
var __HK_TOASTS = [];
toast = function (text) { __HK_TOASTS.push(String(text == null ? '' : text)); };
copy = function () {};

// 批量取页（与一期运行时同语义）：tasks=[{url, options}]，
// 逐个同步取、失败给空串，结果按序回数组。壳内桥是同步请求，
// 顺序执行语义等价，只是没有并发加速——降级不报错。
batchFetch = function (tasks) {
  var out = [];
  var list = Array.isArray(tasks) ? tasks : [];
  for (var i = 0; i < list.length; i++) {
    var task = list[i] || {};
    try { out.push(fetch(task.url, task.options || task)); }
    catch (e) { out.push(''); }
  }
  return out;
};
bf = batchFetch;

// 全局哈希（海阔常见写法）：走 CryptoJS 工厂的纯 JS 实现。
md5 = function (text) {
  try { return CryptoJS.MD5(String(text == null ? '' : text)).toString(); }
  catch (e) { return ''; }
};
sha1 = function (text) {
  try { return CryptoJS.SHA1(String(text == null ? '' : text)).toString(); }
  catch (e) { return ''; }
};
sha256 = function (text) {
  try { return CryptoJS.SHA256(String(text == null ? '' : text)).toString(); }
  catch (e) { return ''; }
};
function __hkSerializeArg(arg) {
  if (typeof arg === 'function') return String(arg);
  if (arg === undefined) return 'undefined';
  try {
    var s = JSON.stringify(arg);
    return s === undefined ? JSON.stringify(String(arg)) : s;
  } catch (e) { return JSON.stringify(String(arg)); }
}
function __hkRegisterLazy(fn, args, base) {
  if (typeof fn !== 'function') return 'hiker://empty';
  var list = (args || []).slice();
  if (!list.length) list.push(base);
  else if (list[0] === undefined) list[0] = base;
  return String(base || '') + '@lazyRule=.js:(' + String(fn) + ')(' +
    list.map(__hkSerializeArg).join(',') + ')';
}
function __hkB64Encode(text) {
  var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var bytes = [];
  var s = String(text == null ? '' : text);
  for (var i = 0; i < s.length; i++) {
    var c = s.charCodeAt(i);
    if (c < 0x80) bytes.push(c);
    else if (c < 0x800) bytes.push(0xC0 | (c >> 6), 0x80 | (c & 63));
    else bytes.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
  }
  var out = '';
  for (var j = 0; j < bytes.length; j += 3) {
    var b0 = bytes[j], b1 = j + 1 < bytes.length ? bytes[j + 1] : 0, b2 = j + 2 < bytes.length ? bytes[j + 2] : 0;
    out += chars.charAt(b0 >> 2);
    out += chars.charAt(((b0 & 3) << 4) | (b1 >> 4));
    out += j + 1 < bytes.length ? chars.charAt(((b1 & 15) << 2) | (b2 >> 6)) : '=';
    out += j + 2 < bytes.length ? chars.charAt(b2 & 63) : '=';
  }
  return out;
}
function __hkB64Decode(text) {
  var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var clean = String(text == null ? '' : text).replace(/[^A-Za-z0-9+/=]/g, '');
  var bytes = [];
  for (var i = 0; i + 3 < clean.length + 1 && i < clean.length; i += 4) {
    var e0 = chars.indexOf(clean.charAt(i)), e1 = chars.indexOf(clean.charAt(i + 1));
    var e2 = clean.charAt(i + 2) === '=' ? 0 : chars.indexOf(clean.charAt(i + 2));
    var e3 = clean.charAt(i + 3) === '=' ? 0 : chars.indexOf(clean.charAt(i + 3));
    if (e0 < 0 || e1 < 0) break;
    bytes.push((e0 << 2) | (e1 >> 4));
    if (clean.charAt(i + 2) !== '=') bytes.push(((e1 & 15) << 4) | (e2 >> 2));
    if (clean.charAt(i + 3) !== '=') bytes.push(((e2 & 3) << 6) | e3);
  }
  var out = '';
  for (var j = 0; j < bytes.length; j++) {
    var b = bytes[j];
    if (b < 0x80) out += String.fromCharCode(b);
    else if (b >= 0xC0 && j + 1 < bytes.length) { out += String.fromCharCode(((b & 31) << 6) | (bytes[j + 1] & 63)); j++; }
    else if (b >= 0xE0 && j + 2 < bytes.length) { out += String.fromCharCode(((b & 15) << 12) | ((bytes[j + 1] & 63) << 6) | (bytes[j + 2] & 63)); j += 2; }
  }
  return out;
}

// ---------- btoa / atob（WebView 自带，QuickJS 壳里没有） ----------
// CryptoJS 工厂的 Base64.stringify 走 btoa、Base64.parse 走 atob。
// 这两个的语义是「二进制字符串 ⇄ base64」：每个字符码就是一个字节，
// 超过 0xFF 的截断，跟上面按 UTF-8 编的 $.base64Encode 不是一回事，
// 所以不能复用那对帮手，只能按字节单独实现。缺了它们，规则里所有
// 走 CryptoJS.enc.Base64 的签名/令牌一步都算不出来（壳里表现成
// 「规则执行失败」），而 WebView 时代这是浏览器白送的全局。
if (typeof window.btoa !== 'function') {
  window.btoa = function (input) {
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var s = String(input == null ? '' : input);
    var bytes = [];
    for (var i = 0; i < s.length; i++) bytes.push(s.charCodeAt(i) & 0xFF);
    var out = '';
    for (var j = 0; j < bytes.length; j += 3) {
      var b0 = bytes[j];
      var b1 = j + 1 < bytes.length ? bytes[j + 1] : 0;
      var b2 = j + 2 < bytes.length ? bytes[j + 2] : 0;
      out += chars.charAt(b0 >> 2);
      out += chars.charAt(((b0 & 3) << 4) | (b1 >> 4));
      out += j + 1 < bytes.length ? chars.charAt(((b1 & 15) << 2) | (b2 >> 6)) : '=';
      out += j + 2 < bytes.length ? chars.charAt(b2 & 63) : '=';
    }
    return out;
  };
}
if (typeof window.atob !== 'function') {
  window.atob = function (input) {
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var clean = String(input == null ? '' : input).replace(/[^A-Za-z0-9+/=]/g, '');
    var out = '';
    for (var i = 0; i < clean.length; i += 4) {
      var e0 = chars.indexOf(clean.charAt(i));
      var e1 = chars.indexOf(clean.charAt(i + 1));
      var e2 = clean.charAt(i + 2) === '=' ? 0 : chars.indexOf(clean.charAt(i + 2));
      var e3 = clean.charAt(i + 3) === '=' ? 0 : chars.indexOf(clean.charAt(i + 3));
      if (e0 < 0 || e1 < 0) break;
      out += String.fromCharCode((e0 << 2) | (e1 >> 4));
      if (clean.charAt(i + 2) !== '=') out += String.fromCharCode(((e1 & 15) << 4) | (e2 >> 2));
      if (clean.charAt(i + 3) !== '=') out += String.fromCharCode(((e2 & 3) << 6) | e3);
    }
    return out;
  };
}

// ---------- $ 工具箱（常用子集） ----------
var $ = function (selector, headers) {
  var base = typeof selector === 'string' ? selector : '';
  var chain = Object.create($);
  chain.rule = function (fn) { return base + '@rule=.js:(' + String(fn) + ')()'; };
  chain.lazyRule = function (fn) {
    return __hkRegisterLazy(fn, Array.prototype.slice.call(arguments, 1), base);
  };
  chain.image = function (fn) {
    var args = [];
    for (var i = 1; i < arguments.length; i++) args.push(__hkSerializeArg(arguments[i]));
    if (!args.length) args.push('input');
    return base + '@headers=' + JSON.stringify(headers || {}) + '@js=(' + String(fn) + ')(' + args.join(',') + ')';
  };
  chain.x5Rule = function (fn) { return 'javascript:(' + String(fn) + ')()'; };
  return chain;
};
$.lazyRule = function (fn) {
  return __hkRegisterLazy(fn, Array.prototype.slice.call(arguments, 1), '');
};
$.toString = function (fn) {
  if (typeof fn !== 'function') return String(fn);
  var args = [];
  for (var i = 1; i < arguments.length; i++) args.push(__hkSerializeArg(arguments[i]));
  return '(' + String(fn) + ')(' + args.join(',') + ')';
};
$.parse = function (text) { return JSON.parse(text); };
$.stringify = function (value) { return JSON.stringify(value); };
$.base64Encode = __hkB64Encode;
$.base64Decode = __hkB64Decode;
$.random = function (n) { return Math.floor(Math.random() * (n || 1000)); };
$.log = function () { try { log.apply(null, arguments); } catch (e) {} return arguments[0]; };
$.type = function (value) {
  if (value === null) return 'null';
  if (value === undefined) return 'undefined';
  var tag = Object.prototype.toString.call(value);
  var m = /^\[object (\w+)\]$/.exec(tag);
  return m ? m[1].toLowerCase() : typeof value;
};
$.exports = {};
$.importParam = '';
// require：先查规则自带的 pages 子页（三期零回落：子页框架型的引擎/
// UI 库都在 pages 里，如瓜子影视的 gz/uir；二期把 path 当 URL 拉必然
// 失败、整站被挡）。本地没有才退回远程拉取（老规则的远程子页）。
$.require = function (path) {
  var p = String(path || '');
  var local = null;
  if (typeof __HK_PAGES === 'object' && __HK_PAGES) {
    if (__HK_PAGES[p] !== undefined) local = __HK_PAGES[p];
    else {
      var short = p.replace(/^hiker:\/\/page\//, '').replace(/^\//, '');
      if (__HK_PAGES[short] !== undefined) local = __HK_PAGES[short];
    }
  }
  var prev = $.exports;
  $.exports = {};
  try {
    if (local !== null) {
      var code = String(local);
      if (code.indexOf('js:') === 0) code = code.substring(3);
      (0, eval)(code);
    } else {
      var remote = fetch(p);
      (0, eval)(String(remote || ''));
    }
  } finally { var out = $.exports; $.exports = prev; }
  return out;
};

// ---------- 宿主杂项（三期补面） ----------
// getParam：从 MY_URL 的查询串取参数（pages 小程序与详情代码常用）。
function getParam(key, fallback) {
  try {
    var url = String(typeof MY_URL !== 'undefined' ? MY_URL : '');
    var q = url.indexOf('?');
    if (q >= 0) {
      var pairs = url.substring(q + 1).split('&');
      for (var i = 0; i < pairs.length; i++) {
        var eq = pairs[i].indexOf('=');
        var k = eq >= 0 ? pairs[i].substring(0, eq) : pairs[i];
        if (decodeURIComponent(k) === String(key)) {
          return eq >= 0
              ? decodeURIComponent(pairs[i].substring(eq + 1))
              : '';
        }
      }
    }
  } catch (e) {}
  return fallback === undefined ? '' : fallback;
}
// setItem/getItem：规则级持久键值，走 vars 仓落盘（'__hk_item__' 前缀
// 与规则 putVar 的键空间隔开，避免互相踩）。
function setItem(key, value) {
  __HK_VARS['__hk_item__' + String(key)] = value == null ? '' : String(value);
}
function getItem(key, fallback) {
  var k = '__hk_item__' + String(key);
  if (Object.prototype.hasOwnProperty.call(__HK_VARS, k)) {
    return __HK_VARS[k];
  }
  return fallback === undefined ? '' : fallback;
}
function getIP() { return ''; }
// setPageTitle/getPageTitle：原生面没有独立标题栏（壳页标题由站点名
// 决定），记下不抛错——规则多半 try 包着，但没包的也不能整页挂掉。
var __HK_PAGE_TITLE = '';
setPageTitle = function (title) { __HK_PAGE_TITLE = String(title || ''); };
getPageTitle = function () { return __HK_PAGE_TITLE; };
// 本地文件族（writeFile/saveFile/readFile/deleteFile/fileExist/getPath）：
// 官方语义是写进 hiker://files/ 再拿 getPath 的绝对路径当 x5 网页/
// 封面/本地 m3u8 地址。原生面没有真文件系统给规则，内容记进 vars 仓
// （'__hk_file__' 前缀，随信封落盘、跨求值可读回），getPath 对已写
// 内容回 data: 地址（html/m3u8 可直接被消费方打开），没写过的原样
// 回路径（规则的 java.io.File 存在性检查走它自己的 try 回落）。
// 2026-12-30 定根：V1百色/多啪视频首页轮播卡 localCard 无 try 调
// writeFile，垫片缺这个函数整页抛错只剩「加载失败」。
var __HK_FILES = {};
function __hkFileKey(name) {
  return String(name || '').split('/').pop() || '';
}
function __hkFileContent(key) {
  if (Object.prototype.hasOwnProperty.call(__HK_FILES, key)) {
    return __HK_FILES[key];
  }
  var stored = __HK_VARS['__hk_file__' + key];
  return stored === undefined ? undefined : String(stored);
}
writeFile = function (name, content) {
  try {
    var key = __hkFileKey(name);
    if (!key) return false;
    var text = content == null ? '' : String(content);
    __HK_FILES[key] = text;
    // 超大内容只留本次求值内存，不进 vars 落盘（封面 base64 这类
    // 写进来会把变量文件撑爆，每次求值都全量回传）。
    if (text.length <= 512 * 1024) {
      __HK_VARS['__hk_file__' + key] = text;
    } else {
      delete __HK_VARS['__hk_file__' + key];
    }
    return true;
  } catch (e) { return false; }
};
saveFile = writeFile;
readFile = function (name) {
  try {
    var content = __hkFileContent(__hkFileKey(name));
    return content === undefined ? '' : content;
  } catch (e) { return ''; }
};
deleteFile = function (name) {
  try {
    var key = __hkFileKey(name);
    var had = __hkFileContent(key) !== undefined;
    delete __HK_FILES[key];
    delete __HK_VARS['__hk_file__' + key];
    return had;
  } catch (e) { return false; }
};
fileExist = function (path) {
  try { return __hkFileContent(__hkFileKey(path)) !== undefined; }
  catch (e) { return false; }
};
getPath = function (path) {
  try {
    var p = String(path || '');
    var key = __hkFileKey(p);
    if (!key) return '';
    var content = __hkFileContent(key);
    if (content === undefined) return p;
    if (/\.html?$/i.test(key)) {
      return 'data:text/html;charset=utf-8,' + encodeURIComponent(content);
    }
    if (/\.m3u8$/i.test(key)) {
      return 'data:application/vnd.apple.mpegurl;charset=utf-8,' +
        encodeURIComponent(content);
    }
    if (content.indexOf('data:') === 0) return content;
    return p;
  } catch (e) { return String(path || ''); }
};

// ---------- 选择器链声明式求值（三期） ----------
// 语义对位一期运行时的 evalDeclarative：`list;name&&chain...` 分段、
// 字段命名/位置映射、`.js:` 后处理；取值走原生 pdfa/pd 桥（CatVod
// 约定：pdfa 回元素外层 HTML 的 JSON 数组串，pd 按链尾取文本/属性）。
var __HK_HTML_TAGS = {
  a: 1, div: 1, span: 1, li: 1, ul: 1, ol: 1, img: 1, p: 1, h1: 1, h2: 1,
  h3: 1, h4: 1, h5: 1, h6: 1, body: 1, html: 1, section: 1, article: 1,
  dl: 1, dt: 1, dd: 1, table: 1, tr: 1, td: 1, th: 1, form: 1, input: 1,
  button: 1, i: 1, b: 1, em: 1, strong: 1, small: 1, figure: 1,
  figcaption: 1, header: 1, footer: 1, nav: 1, main: 1, video: 1,
  source: 1, script: 1, style: 1, title: 1, meta: 1, link: 1
};
function __hkChainTail(chain) {
  var parts = String(chain || '').split('&&')
      .map(function (x) { return x.trim(); })
      .filter(function (x) { return x !== ''; });
  if (parts.length > 1) {
    var last = parts[parts.length - 1];
    if (last === 'Text' || last === 'Html' || last === 'OuterHtml') {
      return last;
    }
    if (/^[A-Za-z_][\w:.-]*$/.test(last) && !__HK_HTML_TAGS[last.toLowerCase()]) {
      return last;
    }
  }
  return '';
}
function __hkNativePdfa(html, chain) {
  try {
    var raw = pdfa(html, chain);
    if (typeof raw === 'string') {
      var parsed = JSON.parse(raw || '[]');
      return parsed instanceof Array ? parsed : [];
    }
    return raw instanceof Array ? raw : [];
  } catch (e) { return []; }
}
function __hkNativePd(html, chain) {
  try {
    var v = pd(html, chain);
    return v == null ? '' : String(v);
  } catch (e) { return ''; }
}
function __hkResolveUrl(base, ref) {
  ref = String(ref || '').trim();
  if (!ref) return ref;
  if (/^[a-z][a-z0-9+.-]*:/i.test(ref) || ref.indexOf('//') === 0) return ref;
  var m = /^([a-z][a-z0-9+.-]*:\/\/[^/?#]+)([^?#]*)/i.exec(String(base || ''));
  if (!m) return ref;
  var origin = m[1];
  var path = m[2] || '/';
  if (ref.charAt(0) === '/') return origin + ref;
  if (ref.charAt(0) === '?' || ref.charAt(0) === '#') return origin + path + ref;
  var dir = path.substring(0, path.lastIndexOf('/') + 1);
  var segs = (dir + ref).split('/');
  var out = [];
  for (var i = 0; i < segs.length; i++) {
    if (segs[i] === '.') continue;
    if (segs[i] === '..') { out.pop(); continue; }
    out.push(segs[i]);
  }
  return origin + out.join('/');
}
// 返回字段对象数组；detailMode 时带 url 的条目补 text_2 集型，
// 让壳详情映射把它们认作选集（声明式详情链的标准形态就是集列表）。
// 字段名白名单与位置表与一期运行时 evalDeclarative 逐字对位
// （DECL_FIELD_NAMES / DECL_POSITIONAL）：段首在白名单里才算
// 命名字段并从链里摘掉，否则整段是选择器链、名按段序取。
var __HK_DECL_FIELDS = {
  title: 'title', pic: 'pic', pic_url: 'pic', img: 'pic',
  cover: 'pic', desc: 'desc', remarks: 'desc', note: 'desc',
  url: 'url', link: 'url', content: 'content',
  col_type: 'col_type', coltype: 'col_type'
};
var __HK_DECL_POSITIONAL = ['', 'title', 'pic', 'desc', 'url', 'content', 'col_type'];
function __hkEvalDeclarative(html, ruleText, detailMode) {
  var text = String(ruleText || '').trim();
  if (!text || text === '*') return [];
  var segments = text.split(';');
  var listChain = segments[0].trim();
  var nodes = (listChain === '' || listChain === '*')
    ? [html]
    : (__hkNativePdfa(html, listChain) || []);
  if (segments.length === 1) {
    // 只有一条链：整页取值算一个条目（一期运行时同语义）。
    var single = nodes.length ? __hkNativePd(html, listChain) : '';
    return single
      ? [{ title: single, url: MY_URL, col_type: 'text_1' }]
      : [];
  }
  var fields = [];
  for (var s = 1; s < segments.length; s++) {
    var seg = segments[s].trim();
    if (!seg) continue;
    var jsAt = seg.indexOf('.js:');
    var transform = '';
    var chainPart = seg;
    if (jsAt >= 0) {
      transform = seg.substring(jsAt + 4);
      chainPart = seg.substring(0, jsAt);
    }
    var segParts = chainPart.split('&&')
        .map(function (x) { return x.trim(); })
        .filter(function (x) { return x !== ''; });
    if (!segParts.length) continue;
    var name = '';
    if (segParts.length > 1) {
      var mapped = __HK_DECL_FIELDS[segParts[0].toLowerCase()];
      if (mapped) {
        name = mapped;
        segParts = segParts.slice(1);
      }
    }
    if (!name) name = __HK_DECL_POSITIONAL[s] || '';
    if (!name) continue;
    fields.push({ name: name, chain: segParts.join('&&'), js: transform, raw: seg });
  }
  var items = [];
  for (var n = 0; n < nodes.length; n++) {
    var node = String(nodes[n]);
    var item = {};
    var anyValue = false;
    for (var f = 0; f < fields.length; f++) {
      var field = fields[f];
      var value = __hkNativePd(node, field.chain);
      value = value == null ? '' : String(value);
      if (field.js) {
        try {
          value = String((0, eval)(
              '(function(input){ ' + field.js + ' })')(value) || '');
        } catch (e) { value = ''; }
      }
      if (value) anyValue = true;
      if (field.name === 'pic') {
        item.pic_url = __hkResolveUrl(MY_URL, value);
        item.pic = item.pic_url;
      } else if (field.name === 'url') {
        item.url = field.raw === '*' ? MY_URL : __hkResolveUrl(MY_URL, value);
      } else {
        item[field.name] = value;
      }
    }
    if (detailMode && item.url && !item.col_type) item.col_type = 'text_2';
    if (anyValue || item.title || item.url) items.push(item);
  }
  return items;
}
function __hkRunDeclarative(ruleText, mode) {
  var html = '';
  try { html = String(fetch(MY_URL) || ''); } catch (e) { html = ''; }
  setResult(__hkEvalDeclarative(html, ruleText, mode === 'detail'));
}

// ---------- link 型通用提取（三期） ----------
// link 型规则只有一个网址：m3u 播放列表按频道出卡，普通网页按带图
// 锚点出卡；详情在页内找媒体直链，找不到由壳客户端出中文降级说明。
function __hkRunLinkPage(url) {
  var text = '';
  try { text = String(fetch(url) || ''); } catch (e) { text = ''; }
  var items = [];
  if (/^\s*#EXTM3U/.test(text)) {
    var lines = text.split(/\r?\n/);
    var pending = '';
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      if (line.indexOf('#EXTINF:') === 0) {
        var comma = line.lastIndexOf(',');
        pending = comma >= 0 ? line.substring(comma + 1).trim() : '';
      } else if (/^https?:\/\//i.test(line)) {
        items.push({
          title: pending || '频道', url: line, col_type: 'movie_1'
        });
        pending = '';
      }
    }
    setResult(items);
    return;
  }
  var anchors = __hkNativePdfa(text, 'a');
  var seen = {};
  for (var a = 0; a < anchors.length; a++) {
    var frag = String(anchors[a]);
    var hm = /href\s*=\s*"([^"]+)"/i.exec(frag) ||
        /href\s*=\s*'([^']+)'/i.exec(frag);
    if (!hm) continue;
    var href = hm[1].trim();
    if (!href || href.charAt(0) === '#' ||
        /^javascript:/i.test(href)) continue;
    var abs = __hkResolveUrl(url, href);
    if (seen[abs]) continue;
    seen[abs] = 1;
    var im = /<img[^>]*\ssrc\s*=\s*"([^"]+)"/i.exec(frag) ||
        /<img[^>]*\ssrc\s*=\s*'([^']+)'/i.exec(frag);
    var pic = im ? __hkResolveUrl(url, im[1]) : '';
    var title = frag.replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim();
    if (!pic && !title) continue;
    items.push({
      title: title || '条目', pic: pic, url: abs, col_type: 'movie_3'
    });
  }
  setResult(items);
}
function __hkRunLinkDetail(url) {
  var text = '';
  try { text = String(fetch(url) || ''); } catch (e) { text = ''; }
  var found = [];
  var seen = {};
  var re = /https?:\/\/[^\s"'<>]+\.(?:m3u8|mp4)(?:\?[^\s"'<>]*)?/gi;
  var m;
  while ((m = re.exec(text)) !== null) {
    if (seen[m[0]]) continue;
    seen[m[0]] = 1;
    found.push({
      title: found.length ? '线路' + (found.length + 1) : '正片',
      url: m[0],
      col_type: 'text_2'
    });
  }
  setResult(found);
}
// 播放页取真地址（2026-12-06 增强，原口径只认 player_aaaa 与裸直链，
// 一批站因此「有分类有列表但点开播不了」）：
//   1. MacCMS 的 player_aaaa（encrypt 0 明文 / 1 地址编码 / 2 base64），
//      相对地址按播放页 URL 补全；
//   2. 内联播放器变量：url / file / source / video / videoUrl / m3u8 等
//      字段，值像媒体地址才收；
//   3. 页内媒体直链扫描（含 https:\/\/ 转义形态）；
//   4. 以上都没有时，进一层 iframe（播放页套播放页），在 iframe 页里
//      按 1—3 再找一次。
// 找到的地址回 setResult 一条，壳客户端再走一轮取址判定（直链/lazy/
// JSON 都认）。
function __hkPlayUrlFromHtml(html, base) {
  var text = String(html || '');
  if (!text) return '';
  var found = '';
  var at = text.indexOf('player_aaaa');
  if (at >= 0) {
    var open = text.indexOf('{', at);
    if (open >= 0) {
      var depth = 0;
      var end = -1;
      for (var i = open; i < text.length; i++) {
        var ch = text.charAt(i);
        if (ch === '{') depth++;
        else if (ch === '}') {
          depth--;
          if (depth === 0) { end = i; break; }
        }
      }
      if (end > open) {
        try {
          var cfg = JSON.parse(text.substring(open, end + 1));
          var u = String(cfg.url || '');
          if (u) {
            if (cfg.encrypt === 1 || cfg.encrypt === '1') {
              try { u = decodeURIComponent(u); } catch (e) {}
            } else if (cfg.encrypt === 2 || cfg.encrypt === '2') {
              u = __hkB64Decode(u);
            }
            found = __hkResolveUrl(base, u);
          }
        } catch (e) {}
      }
    }
  }
  if (!found) {
    var re = /["']?(?:url|file|src|source|video|videoUrl|video_url|m3u8|mp4|playUrl|play_url)["']?\s*[:=]\s*["']([^"']{8,})["']/gi;
    var mm;
    while ((mm = re.exec(text)) !== null) {
      var cand = String(mm[1] || '').trim();
      if (!cand) continue;
      if (/\.(?:m3u8|mp4|mkv|flv|ts)(?:\?|#|$)/i.test(cand) ||
          /\/(?:index\.m3u8|playlist\.m3u8|hls\/)/i.test(cand)) {
        found = __hkResolveUrl(base, cand);
        break;
      }
    }
  }
  if (!found) {
    var m = /https?:\/\/[^\s"'<>\\]+\.(?:m3u8|mp4)(?:\?[^\s"'<>\\]*)?/i.exec(text);
    if (m) found = m[0];
  }
  if (!found) {
    var esc = /https?:\\\/\\\/[^\s"'<>]+?\.(?:m3u8|mp4)[^\s"'<>]*/i.exec(text);
    if (esc) found = esc[0].split('\\/').join('/');
  }
  return found || '';
}
function __hkResolvePlayPage(url, headers) {
  var target = String(url || '');
  var opts;
  if (headers && typeof headers === 'object') opts = { headers: headers };
  var html = '';
  try {
    var raw = opts ? fetch(target, opts) : fetch(target);
    html = String(raw == null ? '' : raw);
  } catch (e) { html = ''; }
  var found = __hkPlayUrlFromHtml(html, target);
  if (!found) {
    var fm = /<iframe[^>]+src\s*=\s*["']([^"']+)["']/i.exec(html || '');
    if (fm) {
      var inner = __hkResolveUrl(target, fm[1]);
      if (inner && inner !== target) {
        var html2 = '';
        try {
          var raw2 = opts ? fetch(inner, opts) : fetch(inner);
          html2 = String(raw2 == null ? '' : raw2);
        } catch (e) { html2 = ''; }
        found = __hkPlayUrlFromHtml(html2, inner);
      }
    }
  }
  setResult(found ? [{ title: '正片', url: found, col_type: 'text_2' }] : []);
}

// ---------- Java 桥子集（三期） ----------
// 市面规则（含瓜子影视签名链）在 QuickJS 里调 java/javax 做
// AES/RSA/摘要：一期运行时有、二期垫片缺，三期按运行时同口径补：
// 字节数组用普通 JS 数组（有符号字节，与规则的 _jbytes/_pbytes
// 互转约定一致）；AES 走垫片已注入的 CryptoJS，RSA 用 BigInt
// DER 解析 + PKCS#1 v1.5（与一期运行时垫片同实现口径）。
function __hkJavaBytes(x) {
  if (x == null) return [];
  if (typeof x === 'string') return __hkUtf8Encode(x);
  var out = [];
  for (var i = 0; i < x.length; i++) out.push(x[i] & 255);
  return out;
}
function __hkJavaSigned(bytes) {
  var out = [];
  for (var i = 0; i < bytes.length; i++) {
    var b = bytes[i] & 255;
    out.push(b >= 128 ? b - 256 : b);
  }
  return out;
}
function __hkUtf8Encode(s) {
  var out = [];
  s = String(s);
  for (var i = 0; i < s.length; i++) {
    var c = s.charCodeAt(i);
    if (c < 128) out.push(c);
    else if (c < 2048) out.push(192 | (c >> 6), 128 | (c & 63));
    else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
      var cp = 0x10000 + ((c - 0xD800) << 10) + (s.charCodeAt(++i) - 0xDC00);
      out.push(240 | (cp >> 18), 128 | ((cp >> 12) & 63),
          128 | ((cp >> 6) & 63), 128 | (cp & 63));
    } else {
      out.push(224 | (c >> 12), 128 | ((c >> 6) & 63), 128 | (c & 63));
    }
  }
  return out;
}
function __hkWaFromBytes(bytes) {
  return CryptoJS.enc.Hex.parse(__hkBytesToHex(bytes));
}
function __hkBytesFromWa(wa) {
  var out = [];
  var words = wa.words || [];
  var sig = wa.sigBytes || 0;
  for (var i = 0; i < sig; i++) {
    out.push((words[i >>> 2] >>> (24 - (i % 4) * 8)) & 255);
  }
  return out;
}
function JavaSecretKeySpec(bytes, algo) {
  this.keyBytes = __hkJavaBytes(bytes);
  this.algorithm = String(algo || 'AES');
}
function JavaIvParameterSpec(bytes) { this.ivBytes = __hkJavaBytes(bytes); }
function JavaMessageDigest(algo) {
  this.algo = String(algo || '').toUpperCase().replace(/-/g, '');
  this.buf = [];
}
JavaMessageDigest.getInstance = function (algo) {
  return new JavaMessageDigest(algo);
};
JavaMessageDigest.prototype.update = function (data) {
  var b = __hkJavaBytes(data);
  for (var i = 0; i < b.length; i++) this.buf.push(b[i]);
};
JavaMessageDigest.prototype.digest = function (data) {
  if (data !== undefined) this.update(data);
  var bytes;
  if (this.algo === 'MD5') bytes = __hkBytesFromWa(CryptoJS.MD5(__hkWaFromBytes(this.buf)));
  else if (this.algo === 'SHA1' || this.algo === 'SHA') bytes = __hkBytesFromWa(CryptoJS.SHA1(__hkWaFromBytes(this.buf)));
  else if (this.algo === 'SHA256') bytes = __hkBytesFromWa(CryptoJS.SHA256(__hkWaFromBytes(this.buf)));
  else if (this.algo === 'SHA512') bytes = __hkBytesFromWa(CryptoJS.SHA512(__hkWaFromBytes(this.buf)));
  else throw new Error('MessageDigest 不支持：' + this.algo);
  this.buf = [];
  return __hkJavaSigned(bytes);
};
JavaMessageDigest.prototype.reset = function () { this.buf = []; };
function __hkDerTlv(bytes, off) {
  var lenByte = bytes[off + 1];
  var len = 0;
  var head = 2;
  if (lenByte < 0x80) { len = lenByte; }
  else {
    var n = lenByte & 0x7f;
    head = 2 + n;
    for (var i = 0; i < n; i++) len = len * 256 + bytes[off + 2 + i];
  }
  return {
    tag: bytes[off], start: off + head, len: len,
    end: off + head + len, next: off + head + len
  };
}
function __hkDerKids(bytes, tlv) {
  var out = [];
  var pos = tlv.start;
  while (pos < tlv.end) { var c = __hkDerTlv(bytes, pos); out.push(c); pos = c.next; }
  return out;
}
function __hkDerInt(bytes, tlv) {
  var v = 0n;
  for (var i = tlv.start; i < tlv.end; i++) v = v * 256n + BigInt(bytes[i] & 255);
  return v;
}
function __hkBytesToBig(bytes) {
  var v = 0n;
  for (var i = 0; i < bytes.length; i++) v = v * 256n + BigInt(bytes[i] & 255);
  return v;
}
function __hkBigToBytes(v, k) {
  var out = new Array(k);
  for (var i = k - 1; i >= 0; i--) { out[i] = Number(v & 0xffn); v = v >> 8n; }
  return out;
}
function __hkModExp(base, exp, mod) {
  var result = 1n;
  var b = base % mod;
  var e = exp;
  while (e > 0n) {
    if (e & 1n) result = (result * b) % mod;
    e = e >> 1n;
    b = (b * b) % mod;
  }
  return result;
}
function __hkRsaKeyBytes(n) {
  var k = 0;
  var v = n;
  while (v > 0n) { k++; v = v >> 8n; }
  return k;
}
function JavaX509EncodedKeySpec(bytes) {
  this.encoded = __hkJavaBytes(bytes);
}
JavaX509EncodedKeySpec.prototype.getEncoded = function () {
  return __hkJavaSigned(this.encoded);
};
function JavaPKCS8EncodedKeySpec(bytes) {
  this.encoded = __hkJavaBytes(bytes);
}
JavaPKCS8EncodedKeySpec.prototype.getEncoded = function () {
  return __hkJavaSigned(this.encoded);
};
function JavaKeyFactory(algo) {
  if (String(algo || '').toUpperCase() !== 'RSA') {
    throw new Error('KeyFactory 不支持：' + algo);
  }
  this.algo = 'RSA';
}
JavaKeyFactory.getInstance = function (algo) { return new JavaKeyFactory(algo); };
JavaKeyFactory.prototype.generatePublic = function (spec) {
  var bytes = spec && spec.encoded ? spec.encoded : __hkJavaBytes(spec);
  var outer = __hkDerKids(bytes, __hkDerTlv(bytes, 0));
  var bitStr = outer[1];
  var seq = __hkDerKids(bytes, __hkDerTlv(bytes, bitStr.start + 1));
  var n = __hkDerInt(bytes, seq[0]);
  var e = __hkDerInt(bytes, seq[1]);
  return { __rsaKey: true, n: n, e: e, d: null, k: __hkRsaKeyBytes(n) };
};
JavaKeyFactory.prototype.generatePrivate = function (spec) {
  var bytes = spec && spec.encoded ? spec.encoded : __hkJavaBytes(spec);
  var outer = __hkDerKids(bytes, __hkDerTlv(bytes, 0));
  var oct = outer[2];
  var inner = bytes.slice(oct.start, oct.end);
  var seq = __hkDerKids(inner, __hkDerTlv(inner, 0));
  var n = __hkDerInt(inner, seq[1]);
  return {
    __rsaKey: true,
    n: n,
    e: __hkDerInt(inner, seq[2]),
    d: __hkDerInt(inner, seq[3]),
    k: __hkRsaKeyBytes(n)
  };
};
function __hkRsaDoFinal(cipher, data) {
  var key = cipher.keySpec;
  if (!key || !key.__rsaKey) throw new Error('RSA 密钥不对');
  var bytes = __hkJavaBytes(data);
  var k = key.k;
  if (cipher.mode === JavaCipher.ENCRYPT_MODE) {
    if (!key.e) throw new Error('RSA 公钥缺失');
    var psLen = k - bytes.length - 3;
    if (psLen < 8) throw new Error('RSA 数据太长');
    var em = [0, 2];
    for (var i = 0; i < psLen; i++) {
      var r = 0;
      while (r === 0) r = Math.floor(Math.random() * 256);
      em.push(r);
    }
    em.push(0);
    for (var j = 0; j < bytes.length; j++) em.push(bytes[j]);
    return __hkJavaSigned(__hkBigToBytes(__hkModExp(__hkBytesToBig(em), key.e, key.n), k));
  }
  var exp = key.d || key.e;
  if (!exp) throw new Error('RSA 私钥缺失');
  var m = __hkModExp(__hkBytesToBig(bytes), exp, key.n);
  var emBytes = __hkBigToBytes(m, k);
  var sep = -1;
  for (var s2 = 2; s2 < emBytes.length; s2++) {
    if (emBytes[s2] === 0) { sep = s2; break; }
  }
  if (emBytes[0] !== 0 || sep < 0) throw new Error('RSA 解密填充不对');
  return __hkJavaSigned(emBytes.slice(sep + 1));
}
function JavaCipher(transformation) {
  this.transformation = String(transformation || '');
  this.mode = 0;
  this.keySpec = null;
  this.ivSpec = null;
}
JavaCipher.getInstance = function (transformation) {
  return new JavaCipher(transformation);
};
JavaCipher.ENCRYPT_MODE = 1;
JavaCipher.DECRYPT_MODE = 2;
JavaCipher.prototype.init = function (mode, keySpec, ivSpec) {
  this.mode = mode;
  this.keySpec = keySpec;
  this.ivSpec = ivSpec || null;
};
JavaCipher.prototype.doFinal = function (data) {
  if (this.transformation.indexOf('RSA') === 0) {
    return __hkRsaDoFinal(this, data);
  }
  var t = this.transformation;
  var mode = CryptoJS.mode.CBC;
  if (/ECB/i.test(t)) mode = CryptoJS.mode.ECB;
  else if (/CTR/i.test(t)) mode = CryptoJS.mode.CTR;
  var padding = CryptoJS.pad.Pkcs7;
  if (/NoPadding/i.test(t)) padding = CryptoJS.pad.NoPadding;
  else if (/ZeroPadding/i.test(t)) padding = CryptoJS.pad.ZeroPadding;
  var cfg = { mode: mode, padding: padding };
  if (this.ivSpec) cfg.iv = __hkWaFromBytes(this.ivSpec.ivBytes);
  var keyWA = __hkWaFromBytes(this.keySpec ? this.keySpec.keyBytes : []);
  var bytes = __hkJavaBytes(data);
  var out;
  if (this.mode === JavaCipher.ENCRYPT_MODE) {
    out = CryptoJS.AES.encrypt(__hkWaFromBytes(bytes), keyWA, cfg).ciphertext;
  } else {
    out = CryptoJS.AES.decrypt(
        CryptoJS.lib.CipherParams.create({ ciphertext: __hkWaFromBytes(bytes) }),
        keyWA, cfg);
  }
  return __hkJavaSigned(__hkBytesFromWa(out));
};
var java = {
  security: {
    KeyFactory: JavaKeyFactory,
    MessageDigest: JavaMessageDigest,
    spec: {
      X509EncodedKeySpec: JavaX509EncodedKeySpec,
      PKCS8EncodedKeySpec: JavaPKCS8EncodedKeySpec
    }
  },
  lang: {
    Byte: { TYPE: 'byte' },
    reflect: {
      Array: {
        newInstance: function (type, n) {
          var a = new Array(n);
          for (var i = 0; i < n; i++) a[i] = 0;
          return a;
        }
      }
    }
  }
};
var javax = {
  crypto: {
    Cipher: JavaCipher,
    spec: {
      SecretKeySpec: JavaSecretKeySpec,
      IvParameterSpec: JavaIvParameterSpec
    }
  }
};
var Packages = { java: java, javax: javax };
''';

/// 组装一次规则求值的完整脚本。
///
/// [op] 只用于失败归因，不进脚本。普通形态跑 [mainScript]
/// （已剥 `js:` 前缀的规则脚本）；[lazyCode] 非空时进 lazy 形态：
/// 以 [lazyInput] 为全局 `input` 求值该段代码、结果走信封 `lazy` 字段。
String buildHaikuoEvalScript({
  required String cryptoFactorySource,
  required Map<String, dynamic> vars,
  required String myUrl,
  required int page,
  required String cls,
  String keyword = '',
  required Map<String, dynamic> rule,
  String ua = '',
  String preRule = '',
  String mainScript = '',
  String lazyCode = '',
  String lazyInput = '',
  // 三期：规则自带 pages 子页（path → 代码），$.require 先查本地；
  // 筛选三件（地区/年份/排序）随分类请求回灌（全局 + 模板代入）。
  Map<String, String> pages = const {},
  String area = '',
  String year = '',
  String sort = '',
  // 逆向 LeeHikeView 那套运行时里的 DOM 层（DOM.js + HTMLParser.js）：
  // 只有规则自己 new DOMParser() 时才由调用方传进来，没用到就是空串。
  String runtimeSource = '',
}) {
  final buffer = StringBuffer()
    ..writeln('var __HK_NATIVE = { setResult: setResult, fetch: fetch, '
        'request: request, pdfa: pdfa, pdfh: pdfh, pd: pd };')
    ..writeln('var __HK_VARS = ${jsonEncode(vars)};')
    ..writeln('var __HK_UA = ${jsonEncode(ua)};')
    ..writeln('var __HK_CTX = { cls: ${jsonEncode(cls)}, '
        'page: $page, keyword: ${jsonEncode(keyword)}, '
        'area: ${jsonEncode(area)}, year: ${jsonEncode(year)}, '
        'sort: ${jsonEncode(sort)} };')
    ..writeln('var __HK_PAGES = ${jsonEncode(pages)};');
  if (cryptoFactorySource.isNotEmpty) {
    buffer.writeln(cryptoFactorySource);
  }
  if (runtimeSource.isNotEmpty) {
    buffer.writeln(runtimeSource);
  }
  buffer
    ..writeln(haikuoJsPrelude)
    ..writeln('var MY_URL = ${jsonEncode(myUrl)};')
    ..writeln('var MY_PAGE = $page;')
    ..writeln('var MY_KEYWORD = ${jsonEncode(keyword)};')
    ..writeln('var MY_RULE = ${jsonEncode(rule)};')
    ..writeln('var fyclass = ${jsonEncode(cls)};')
    ..writeln('var fyarea = ${jsonEncode(area)};')
    ..writeln('var fyyear = ${jsonEncode(year)};')
    ..writeln('var fysort = ${jsonEncode(sort)};');
  final pre = stripHaikuoJsPrefix(preRule);
  if (pre.isNotEmpty) buffer.writeln(pre);
  if (lazyCode.isNotEmpty) {
    buffer
      ..writeln('var input = ${jsonEncode(lazyInput)};')
      ..writeln('var __HK_LAZY_SET = false;')
      ..writeln('var __HK_LAZY_VALUE = undefined;')
      ..writeln('try { __HK_LAZY_VALUE = (0, eval)(${jsonEncode(lazyCode)}); '
          '__HK_LAZY_SET = true; } catch (e) { '
          'throw new Error("lazy 解析失败：" + e); }');
  } else {
    buffer.writeln(stripHaikuoJsPrefix(mainScript));
  }
  buffer.writeln(r'''
;(function () {
  try { __HK_VARS['__hk_storage0__'] = JSON.stringify(storage0); } catch (e) {}
  var env = { __hkEnvelope: 1, vars: __HK_VARS };
  if (typeof __HK_RESULT_SET !== 'undefined' && __HK_RESULT_SET) env.items = __HK_RESULT;
  if (typeof __HK_LAZY_SET !== 'undefined' && __HK_LAZY_SET) env.lazy = __HK_LAZY_VALUE;
  __HK_NATIVE.setResult(env);
})();''');
  return buffer.toString();
}

/// 剥规则脚本的 `js:` 前缀（脚本字段以 `js:` 开头是海阔的
/// JS 形态标记）；不是 JS 形态（选择器链等）原样返回，由
/// 能力探针/调用方判定。
String stripHaikuoJsPrefix(String script) {
  var text = script.trim();
  if (text.startsWith('js:')) text = text.substring(3).trimLeft();
  return text;
}

/// 是不是 JS 形态脚本：以 `js:` 开头，或明显是 JS 代码
/// （含 setResult/fetch/var 等关键字）。空串回 false。
bool haikuoIsJsScript(String script) {
  final text = script.trim();
  if (text.isEmpty) return false;
  if (text.startsWith('js:')) return true;
  return RegExp(
    r'\b(setResult|setHomeResult|fetch|var |let |const |function|eval|require)\b',
  ).hasMatch(text);
}
