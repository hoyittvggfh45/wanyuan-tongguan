import 'dart:convert';

import 'haikuo_js_prelude.dart' show haikuoCryptoFactorySource;

/// HGhubX / hgsrc 宿主垫片与驱动组装。
///
/// 两种记录形态同一宿主契约：
/// - HGhubX 规则（顶层 `{manifest, code}`）；
/// - hgsrc 源记录（`{id, name, base, channels, raw}`，codec 合成
///   manifest 后落同一条链，2026-12-26 用户上传整包更新）。
/// code/raw 都是 `module.exports = {…}` 方法集（init/home/tags/
/// category/search/detail/playback…），方法收 `(input, host)`、
/// 同步或 async 返回结构化对象，网络/存储/解析/加密全走 `host.*`：
/// - `host.info`：{baseUrl, origins, name, id, limits, …}，源靠
///   它拼站址与选线（整包 155 源里 137 处读 origins、96 处读
///   baseUrl），缺了整批源在拼地址一步就崩；
/// - `host.fetch(opts)` 同步、回 `{ok, status, text, body,
///   headers, url, json()}`；`host.fetchAsync/browserFetch` 同
///   形状的 Promise（118/155 源走异步面）。底层走原生 request
///   的 hope 信封通道（真状态码/响应头/过盾升级链），不再把
///   非空正文一律合成 200；
/// - `host.htmlQuery(html, selector)`：793 处调用，源拿它解析
///   列表/详情页 HTML，回 `[{attrs, text, html}]`。垫片自带
///   极简 HTML 解析 + CSS 选择器子集（tag/.cls/#id/[attr 运算]/
///   后代/子代/逗号组/:first-child/:last-child/:nth-child）；
/// - `host.storage.get/set/remove/getItem/setItem` 同步字符串 KV；
/// - `host.auth.token` + get/set/clear；
/// - `host.crypto.*`：base64/hex/utf8 编解码、md5/sha1/sha256/
///   sha512/hmac、AES-CBC/ECB/CTR 加解密、gzip 压缩/解压、
///   randomBytes。摘要与 AES 复用海阔垫片同一份 CryptoJS 工厂
///   （haikuoCryptoFactorySource），摘要钩子在本文件给真实现
///   （海阔垫片的 md5 钩子回空串、靠端点，这里不能空）。
///
/// 账号加密通道（ECDH P-256＋AES-256-GCM）壳内没有实现：
/// ecdh/gcm 如实抛 E_UNSUPPORTED，驱动翻成
/// errorCode=UNSUPPORTED，客户端给中文说明——只影响 login/
/// register 等账号面，浏览五面不经加密件。

/// HGhubX 宿主垫片（JS）：在原生全局之上装 `host` 与 `module`。
///
/// 全部用赋值不用函数声明：原生全局（request/setResult）必须
/// 先被驱动存进 `__HG_NATIVE`，函数声明会提升、抢在存档之前
/// 覆盖原生引用（与二期垫片同一纪律）。垫片内部帮手用函数
/// 声明没关系（名字带 __hg 前缀、不与原生全局撞）。
const String hghubxJsPrelude = r'''
// ---------- 字节编解码（base64 / hex / utf8） ----------
var __hgB64Chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
function __hgBytesOf(value) {
  var s = String(value == null ? '' : value);
  var out = [];
  for (var i = 0; i < s.length; i++) {
    var c = s.charCodeAt(i);
    if (c < 0x80) out.push(c);
    else if (c < 0x800) out.push(0xC0 | (c >> 6), 0x80 | (c & 63));
    else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
      var c2 = s.charCodeAt(++i);
      var cp = 0x10000 + ((c - 0xD800) << 10) + (c2 - 0xDC00);
      out.push(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
    } else out.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
  }
  return out;
}
function __hgUtf8OfBytes(bytes) {
  var out = '';
  for (var j = 0; j < bytes.length; j++) {
    var b = bytes[j] & 255;
    if (b < 0x80) out += String.fromCharCode(b);
    else if (b >= 0xC0 && b < 0xE0 && j + 1 < bytes.length) { out += String.fromCharCode(((b & 31) << 6) | (bytes[j + 1] & 63)); j++; }
    else if (b >= 0xE0 && b < 0xF0 && j + 2 < bytes.length) { out += String.fromCharCode(((b & 15) << 12) | ((bytes[j + 1] & 63) << 6) | (bytes[j + 2] & 63)); j += 2; }
    else if (b >= 0xF0 && j + 3 < bytes.length) {
      var cp = ((b & 7) << 18) | ((bytes[j + 1] & 63) << 12) | ((bytes[j + 2] & 63) << 6) | (bytes[j + 3] & 63);
      cp -= 0x10000;
      out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF));
      j += 3;
    }
  }
  return out;
}
function __hgB64EncodeBytes(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i += 3) {
    var b0 = bytes[i] & 255, b1 = i + 1 < bytes.length ? bytes[i + 1] & 255 : 0, b2 = i + 2 < bytes.length ? bytes[i + 2] & 255 : 0;
    out += __hgB64Chars.charAt(b0 >> 2);
    out += __hgB64Chars.charAt(((b0 & 3) << 4) | (b1 >> 4));
    out += i + 1 < bytes.length ? __hgB64Chars.charAt(((b1 & 15) << 2) | (b2 >> 6)) : '=';
    out += i + 2 < bytes.length ? __hgB64Chars.charAt(b2 & 63) : '=';
  }
  return out;
}
function __hgB64DecodeToBytes(text) {
  var clean = String(text == null ? '' : text).replace(/-/g, '+').replace(/_/g, '/').replace(/[^A-Za-z0-9+/=]/g, '');
  while (clean.length % 4) clean += '=';
  var bytes = [];
  for (var i = 0; i + 3 < clean.length + 1 && i < clean.length; i += 4) {
    var e0 = __hgB64Chars.indexOf(clean.charAt(i)), e1 = __hgB64Chars.indexOf(clean.charAt(i + 1));
    var e2 = clean.charAt(i + 2) === '=' ? 0 : __hgB64Chars.indexOf(clean.charAt(i + 2));
    var e3 = clean.charAt(i + 3) === '=' ? 0 : __hgB64Chars.indexOf(clean.charAt(i + 3));
    if (e0 < 0 || e1 < 0) break;
    bytes.push((e0 << 2) | (e1 >> 4));
    if (clean.charAt(i + 2) !== '=') bytes.push(((e1 & 15) << 4) | (e2 >> 2));
    if (clean.charAt(i + 3) !== '=') bytes.push(((e2 & 3) << 6) | e3);
  }
  return bytes;
}
function __hgHexOfBytes(bytes) {
  var s = '';
  for (var i = 0; i < bytes.length; i++) s += ('0' + (bytes[i] & 255).toString(16)).slice(-2);
  return s;
}
function __hgBytesOfHex(hex) {
  var clean = String(hex == null ? '' : hex).replace(/[^0-9a-fA-F]/g, '');
  if (clean.length % 2) clean = '0' + clean;
  var out = [];
  for (var i = 0; i < clean.length; i += 2) out.push(parseInt(clean.substr(i, 2), 16));
  return out;
}
function __hgToBytes(value) {
  if (value == null) return [];
  if (Array.isArray(value)) return value.map(function (b) { return b & 255; });
  if (typeof value === 'object' && typeof value.b64 === 'string') return __hgB64DecodeToBytes(value.b64);
  return __hgBytesOf(value);
}
// btoa/atob：CryptoJS 工厂的 Base64 编解码走它们，QuickJS 没有。
if (typeof globalThis.btoa !== 'function') {
  globalThis.btoa = function (input) {
    var s = String(input == null ? '' : input), bytes = [];
    for (var i = 0; i < s.length; i++) bytes.push(s.charCodeAt(i) & 255);
    return __hgB64EncodeBytes(bytes);
  };
}
if (typeof globalThis.atob !== 'function') {
  globalThis.atob = function (input) {
    var bytes = __hgB64DecodeToBytes(input), out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  };
}

// ---------- 摘要（CryptoJS 工厂的外部钩子 + host.crypto 共用） ----------
function __hgMd5Bytes(bytes) {
  var S = [7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
           4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21];
  var K = [];
  for (var i = 0; i < 64; i++) K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296);
  var msg = bytes.slice(), bitLen = bytes.length * 8;
  msg.push(0x80);
  while (msg.length % 64 !== 56) msg.push(0);
  for (var j = 0; j < 8; j++) msg.push(Math.floor(bitLen / Math.pow(2, 8 * j)) & 255);
  var a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  function rol(x, c) { return (x << c) | (x >>> (32 - c)); }
  for (var off = 0; off < msg.length; off += 64) {
    var M = [];
    for (var w = 0; w < 16; w++) M[w] = msg[off + w * 4] | (msg[off + w * 4 + 1] << 8) | (msg[off + w * 4 + 2] << 16) | (msg[off + w * 4 + 3] << 24);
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
  [a0, b0, c0, d0].forEach(function (v) { for (var k = 0; k < 4; k++) out.push((v >> (8 * k)) & 255); });
  return out;
}
function __hgSha1Bytes(bytes) {
  function rol(x, n) { return (x << n) | (x >>> (32 - n)); }
  var msg = bytes.slice(), bitLen = bytes.length * 8;
  msg.push(0x80);
  while (msg.length % 64 !== 56) msg.push(0);
  for (var j = 7; j >= 0; j--) msg.push(Math.floor(bitLen / Math.pow(2, 8 * j)) & 255);
  var H = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
  for (var off = 0; off < msg.length; off += 64) {
    var w = [];
    for (var t = 0; t < 16; t++) w[t] = (msg[off + t * 4] << 24) | (msg[off + t * 4 + 1] << 16) | (msg[off + t * 4 + 2] << 8) | msg[off + t * 4 + 3];
    for (t = 16; t < 80; t++) w[t] = rol(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1);
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4];
    for (t = 0; t < 80; t++) {
      var f, k;
      if (t < 20) { f = (b & c) | (~b & d); k = 0x5A827999; }
      else if (t < 40) { f = b ^ c ^ d; k = 0x6ED9EBA1; }
      else if (t < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
      else { f = b ^ c ^ d; k = 0xCA62C1D6; }
      var tmp = (rol(a, 5) + f + e + k + w[t]) | 0;
      e = d; d = c; c = rol(b, 30); b = a; a = tmp;
    }
    H = [(H[0] + a) | 0, (H[1] + b) | 0, (H[2] + c) | 0, (H[3] + d) | 0, (H[4] + e) | 0];
  }
  var out = [];
  H.forEach(function (v) { for (var q = 3; q >= 0; q--) out.push((v >> (8 * q)) & 255); });
  return out;
}
function __hgSha256Bytes(bytes) {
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
    for (var t = 0; t < 16; t++) w[t] = (msg[off + t * 4] << 24) | (msg[off + t * 4 + 1] << 16) | (msg[off + t * 4 + 2] << 8) | msg[off + t * 4 + 3];
    for (t = 16; t < 64; t++) {
      var s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >>> 3);
      var s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >>> 10);
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) | 0;
    }
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
    for (t = 0; t < 64; t++) {
      var S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      var ch = (e & f) ^ (~e & g);
      var t1 = (h + S1 + ch + K[t] + w[t]) | 0;
      var S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      var maj = (a & b) ^ (a & c) ^ (b & c);
      var t2 = (S0 + maj) | 0;
      h = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2) | 0;
    }
    H = [(H[0] + a) | 0, (H[1] + b) | 0, (H[2] + c) | 0, (H[3] + d) | 0,
         (H[4] + e) | 0, (H[5] + f) | 0, (H[6] + g) | 0, (H[7] + h) | 0];
  }
  var out = [];
  H.forEach(function (v) { for (var q = 3; q >= 0; q--) out.push((v >> (8 * q)) & 255); });
  return out;
}
function __hgSha512Bytes(bytes) {
  var K = ['428a2f98d728ae22','7137449123ef65cd','b5c0fbcfec4d3b2f','e9b5dba58189dbbc','3956c25bf348b538','59f111f1b605d019','923f82a4af194f9b','ab1c5ed5da6d8118','d807aa98a3030242','12835b0145706fbe','243185be4ee4b28c','550c7dc3d5ffb4e2','72be5d74f27b896f','80deb1fe3b1696b1','9bdc06a725c71235','c19bf174cf692694','e49b69c19ef14ad2','efbe4786384f25e3','0fc19dc68b8cd5b5','240ca1cc77ac9c65','2de92c6f592b0275','4a7484aa6ea6e483','5cb0a9dcbd41fbd4','76f988da831153b5','983e5152ee66dfab','a831c66d2db43210','b00327c898fb213f','bf597fc7beef0ee4','c6e00bf33da88fc2','d5a79147930aa725','06ca6351e003826f','142929670a0e6e70','27b70a8546d22ffc','2e1b21385c26c926','4d2c6dfc5ac42aed','53380d139d95b3df','650a73548baf63de','766a0abb3c77b2a8','81c2c92e47edaee6','92722c851482353b','a2bfe8a14cf10364','a81a664bbc423001','c24b8b70d0f89791','c76c51a30654be30','d192e819d6ef5218','d69906245565a910','f40e35855771202a','106aa07032bbd1b8','19a4c116b8d2d0c8','1e376c085141ab53','2748774cdf8eeb99','34b0bcb5e19b48a8','391c0cb3c5c95a63','4ed8aa4ae3418acb','5b9cca4f7763e373','682e6ff3d6b2b8a3','748f82ee5defb2fc','78a5636f43172f60','84c87814a1f0ab72','8cc702081a6439ec','90befffa23631e28','a4506cebde82bde9','bef9a3f7b2c67915','c67178f2e372532b','ca273eceea26619c','d186b8c721c0c207','eada7dd6cde0eb1e','f57d4f7fee6ed178','06f067aa72176fba','0a637dc5a2c898a6','113f9804bef90dae','1b710b35131c471b','28db77f523047d84','32caab7b40c72493','3c9ebe0a15c9bebc','431d67c49c100d4c','4cc5d4becb3e42b6','597f299cfc657e2a','5fcb6fab3ad6faec','6c44198c4a475817'].map(function (x) { return BigInt('0x' + x); });
  var H = ['6a09e667f3bcc908','bb67ae8584caa73b','3c6ef372fe94f82b','a54ff53a5f1d36f1','510e527fade682d1','9b05688c2b3e6c1f','1f83d9abfb41bd6b','5be0cd19137e2179'].map(function (x) { return BigInt('0x' + x); });
  var M = (BigInt(1) << BigInt(64)) - BigInt(1);
  function rr(x, n) { n = BigInt(n); return ((x >> n) | (x << (BigInt(64) - n))) & M; }
  var msg = bytes.slice(), bitLen = bytes.length * 8;
  msg.push(0x80);
  while (msg.length % 128 !== 112) msg.push(0);
  for (var j = 15; j >= 0; j--) msg.push(Math.floor(bitLen / Math.pow(2, 8 * j)) & 255);
  for (var off = 0; off < msg.length; off += 128) {
    var w = [];
    for (var t = 0; t < 16; t++) {
      var v = BigInt(0);
      for (var q = 0; q < 8; q++) v = (v << BigInt(8)) | BigInt(msg[off + t * 8 + q]);
      w[t] = v;
    }
    for (t = 16; t < 80; t++) {
      var s0 = rr(w[t - 15], 1) ^ rr(w[t - 15], 8) ^ (w[t - 15] >> BigInt(7));
      var s1 = rr(w[t - 2], 19) ^ rr(w[t - 2], 61) ^ (w[t - 2] >> BigInt(6));
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & M;
    }
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
    for (t = 0; t < 80; t++) {
      var S1 = rr(e, 14) ^ rr(e, 18) ^ rr(e, 41);
      var ch = (e & f) ^ ((~e & M) & g);
      var t1 = (h + S1 + ch + K[t] + w[t]) & M;
      var S0 = rr(a, 28) ^ rr(a, 34) ^ rr(a, 39);
      var maj = (a & b) ^ (a & c) ^ (b & c);
      var t2 = (S0 + maj) & M;
      h = g; g = f; f = e; e = (d + t1) & M; d = c; c = b; b = a; a = (t1 + t2) & M;
    }
    H = [(H[0] + a) & M, (H[1] + b) & M, (H[2] + c) & M, (H[3] + d) & M,
         (H[4] + e) & M, (H[5] + f) & M, (H[6] + g) & M, (H[7] + h) & M];
  }
  var out = [];
  H.forEach(function (v) { for (var q = 7; q >= 0; q--) out.push(Number((v >> BigInt(q * 8)) & BigInt(255))); });
  return out;
}
function __hgHashBytes(alg, bytes) {
  var a = String(alg || 'md5').toLowerCase().replace(/[-_]/g, '');
  if (a === 'sha1') return __hgSha1Bytes(bytes);
  if (a === 'sha256') return __hgSha256Bytes(bytes);
  if (a === 'sha512') return __hgSha512Bytes(bytes);
  return __hgMd5Bytes(bytes);
}
function __hgHmacBytes(alg, keyBytes, dataBytes) {
  var blockSize = String(alg).toLowerCase().indexOf('512') >= 0 ? 128 : 64;
  var key = keyBytes.slice();
  if (key.length > blockSize) key = __hgHashBytes(alg, key);
  while (key.length < blockSize) key.push(0);
  var ipad = [], opad = [];
  for (var i = 0; i < blockSize; i++) { ipad.push(key[i] ^ 0x36); opad.push(key[i] ^ 0x5c); }
  return __hgHashBytes(alg, opad.concat(__hgHashBytes(alg, ipad.concat(dataBytes))));
}
// CryptoJS 工厂的摘要钩子：入参是 hex 文本（isHex）或二进制串。
globalThis.__haikuoHash = function (op, hexText, isHex) {
  var bytes = isHex ? __hgBytesOfHex(hexText)
    : String(hexText || '').split('').map(function (c) { return c.charCodeAt(0) & 255; });
  return __hgHexOfBytes(__hgHashBytes(op, bytes));
};
globalThis.__haikuoHmac = function (op, keyHex, msgHex) {
  return __hgHexOfBytes(__hgHmacBytes(op, __hgBytesOfHex(keyHex), __hgBytesOfHex(msgHex)));
};
globalThis.__haikuoPbkdf2 = function (pwHex, saltHex, iterations, keyBytes, hash) {
  var op = hash || 'sha1';
  var pw = __hgBytesOfHex(pwHex), salt = __hgBytesOfHex(saltHex), out = [], block = 1;
  while (out.length < keyBytes) {
    var msg = salt.concat([(block >>> 24) & 255, (block >>> 16) & 255, (block >>> 8) & 255, block & 255]);
    var u = __hgHmacBytes(op, pw, msg), t = u.slice();
    for (var i = 1; i < iterations; i++) {
      u = __hgHmacBytes(op, pw, u);
      for (var j = 0; j < t.length; j++) t[j] ^= u[j];
    }
    out = out.concat(t);
    block++;
  }
  return __hgHexOfBytes(out.slice(0, keyBytes));
};

// ---------- gzip（解压真 inflate；压缩用 stored 块，合法 gzip） ----------
function __hgInflate(bytes, start) {
  var pos = start || 0, bitBuf = 0, bitCnt = 0, out = [];
  function bits(n) {
    while (bitCnt < n) { bitBuf |= (bytes[pos++] || 0) << bitCnt; bitCnt += 8; }
    var v = bitBuf & ((1 << n) - 1);
    bitBuf >>= n; bitCnt -= n;
    return v;
  }
  function buildHuff(lengths) {
    var maxLen = 0, i;
    for (i = 0; i < lengths.length; i++) if (lengths[i] > maxLen) maxLen = lengths[i];
    var blCount = [], nextCode = [], code = 0;
    for (i = 0; i <= maxLen; i++) { blCount[i] = 0; nextCode[i] = 0; }
    for (i = 0; i < lengths.length; i++) if (lengths[i]) blCount[lengths[i]]++;
    for (i = 1; i <= maxLen; i++) { code = (code + blCount[i - 1]) << 1; nextCode[i] = code; }
    var table = {};
    for (i = 0; i < lengths.length; i++) {
      if (!lengths[i]) continue;
      var c = nextCode[lengths[i]]++;
      // 位反转：deflate Huffman 码按高位先读，bits() 是低位先取
      var rev = 0, tmp = c;
      for (var k = 0; k < lengths[i]; k++) { rev = (rev << 1) | (tmp & 1); tmp >>= 1; }
      table[lengths[i] + ':' + rev] = i;
    }
    return { table: table, maxLen: maxLen };
  }
  function decodeSym(huff) {
    var code = 0;
    for (var len = 1; len <= huff.maxLen; len++) {
      code |= bits(1) << (len - 1);
      var sym = huff.table[len + ':' + code];
      if (sym !== undefined) return sym;
    }
    throw new Error('gzip 数据损坏');
  }
  var LEN_BASE = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
  var LEN_EXTRA = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
  var DIST_BASE = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
  var DIST_EXTRA = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
  while (true) {
    var bfinal = bits(1), btype = bits(2);
    if (btype === 0) {
      bitBuf = 0; bitCnt = 0;
      var len = (bytes[pos] || 0) | ((bytes[pos + 1] || 0) << 8);
      pos += 4;
      for (var i = 0; i < len; i++) out.push(bytes[pos++] || 0);
    } else {
      var litHuff, distHuff;
      if (btype === 1) {
        var litLens = [], distLens = [], q;
        for (q = 0; q < 288; q++) litLens.push(q < 144 ? 8 : q < 256 ? 9 : q < 280 ? 7 : 8);
        for (q = 0; q < 32; q++) distLens.push(5);
        litHuff = buildHuff(litLens); distHuff = buildHuff(distLens);
      } else if (btype === 2) {
        var hlit = bits(5) + 257, hdist = bits(5) + 1, hclen = bits(4) + 4;
        var order = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
        var codeLens = [];
        for (var z = 0; z < 19; z++) codeLens.push(0);
        for (z = 0; z < hclen; z++) codeLens[order[z]] = bits(3);
        var codeHuff = buildHuff(codeLens);
        var allLens = [];
        while (allLens.length < hlit + hdist) {
          var sym = decodeSym(codeHuff);
          if (sym < 16) allLens.push(sym);
          else if (sym === 16) {
            var prev = allLens[allLens.length - 1], rep = 3 + bits(2);
            for (var r = 0; r < rep; r++) allLens.push(prev);
          } else if (sym === 17) {
            var rep17 = 3 + bits(3);
            for (var r2 = 0; r2 < rep17; r2++) allLens.push(0);
          } else {
            var rep18 = 11 + bits(7);
            for (var r3 = 0; r3 < rep18; r3++) allLens.push(0);
          }
        }
        litHuff = buildHuff(allLens.slice(0, hlit));
        distHuff = buildHuff(allLens.slice(hlit, hlit + hdist));
      } else {
        throw new Error('gzip 数据损坏');
      }
      while (true) {
        var lit = decodeSym(litHuff);
        if (lit < 256) out.push(lit);
        else if (lit === 256) break;
        else {
          var li = lit - 257;
          var length = LEN_BASE[li] + bits(LEN_EXTRA[li]);
          var distSym = decodeSym(distHuff);
          var dist = DIST_BASE[distSym] + bits(DIST_EXTRA[distSym]);
          var from = out.length - dist;
          if (from < 0) throw new Error('gzip 数据损坏');
          for (var m = 0; m < length; m++) out.push(out[from + m]);
        }
      }
    }
    if (bfinal) break;
  }
  return out;
}
function __hgGunzipBytes(bytes) {
  if (bytes.length < 18 || bytes[0] !== 0x1f || bytes[1] !== 0x8b) {
    // 不是 gzip 头就按裸 deflate/zlib 试：zlib 头 2 字节跳过
    if (bytes.length > 2 && (bytes[0] & 15) === 8) return __hgInflate(bytes, 2);
    return __hgInflate(bytes, 0);
  }
  var flg = bytes[3], pos = 10;
  if (flg & 4) { var xlen = (bytes[pos] || 0) | ((bytes[pos + 1] || 0) << 8); pos += 2 + xlen; }
  if (flg & 8) { while (pos < bytes.length && bytes[pos]) pos++; pos++; }
  if (flg & 16) { while (pos < bytes.length && bytes[pos]) pos++; pos++; }
  if (flg & 2) pos += 2;
  return __hgInflate(bytes, pos);
}
function __hgGzipBytes(bytes) {
  var out = [0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255];
  var pos = 0;
  if (!bytes.length) out.push(1, 0, 0, 255, 255);
  while (pos < bytes.length) {
    var chunk = Math.min(65535, bytes.length - pos);
    var last = pos + chunk >= bytes.length ? 1 : 0;
    out.push(last, chunk & 255, (chunk >> 8) & 255, (~chunk) & 255, ((~chunk) >> 8) & 255);
    for (var i = 0; i < chunk; i++) out.push(bytes[pos + i]);
    pos += chunk;
  }
  var crcTable = __hgGzipBytes._crc;
  if (!crcTable) {
    crcTable = [];
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      crcTable[n] = c;
    }
    __hgGzipBytes._crc = crcTable;
  }
  var crc = 0xFFFFFFFF;
  for (var m = 0; m < bytes.length; m++) crc = crcTable[(crc ^ bytes[m]) & 255] ^ (crc >>> 8);
  crc = (crc ^ 0xFFFFFFFF) >>> 0;
  out.push(crc & 255, (crc >> 8) & 255, (crc >> 16) & 255, (crc >> 24) & 255);
  var size = bytes.length >>> 0;
  out.push(size & 255, (size >> 8) & 255, (size >> 16) & 255, (size >> 24) & 255);
  return out;
}

// ---------- HTML 解析 + 选择器（host.htmlQuery） ----------
function __hgEntities(s) {
  return String(s == null ? '' : s)
    .replace(/&nbsp;/g, ' ').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#0?39;/g, "'").replace(/&apos;/g, "'")
    .replace(/&#x([0-9a-fA-F]+);/g, function (_, h) { return String.fromCharCode(parseInt(h, 16)); })
    .replace(/&#(\d+);/g, function (_, d) { return String.fromCharCode(parseInt(d, 10)); })
    .replace(/&amp;/g, '&');
}
var __hgVoidTags = { br:1, img:1, hr:1, input:1, meta:1, link:1, source:1, track:1, area:1, base:1, col:1, embed:1, param:1, wbr:1 };
function __hgParseHtml(html) {
  var src = String(html == null ? '' : html);
  var root = { tag: '#root', attrs: {}, children: [], parent: null };
  var cur = root, last = 0, m;
  var re = /<!--[\s\S]*?-->|<!\[CDATA\[[\s\S]*?\]\]>|<(\/?)([a-zA-Z][a-zA-Z0-9:-]*)((?:\"[^\"]*\"|'[^']*'|[^>\"'])*)\s*(\/?)>/g;
  function pushText(t) {
    if (t) cur.children.push({ tag: '#text', text: __hgEntities(t), attrs: {}, children: [], parent: cur });
  }
  while ((m = re.exec(src))) {
    if (m.index > last) pushText(src.slice(last, m.index));
    last = re.lastIndex;
    if (!m[2]) continue;
    var closing = m[1] === '/', name = m[2].toLowerCase(), self = m[4] === '/';
    if (closing) {
      var p = cur;
      while (p && p.tag !== name) p = p.parent;
      if (p && p.parent) cur = p.parent;
      continue;
    }
    var attrs = {}, attrSrc = m[3] || '', am;
    var attrRe = /([a-zA-Z_:][-a-zA-Z0-9_:.]*)(?:\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s\"'>]+)))?/g;
    while ((am = attrRe.exec(attrSrc))) {
      var an = am[1].toLowerCase();
      if (!(an in attrs)) attrs[an] = __hgEntities(am[2] != null ? am[2] : (am[3] != null ? am[3] : (am[4] != null ? am[4] : '')));
    }
    var el = { tag: name, attrs: attrs, children: [], parent: cur };
    cur.children.push(el);
    if (name === 'script' || name === 'style' || name === 'textarea' || name === 'title') {
      var closeAt = src.toLowerCase().indexOf('</' + name, re.lastIndex);
      if (closeAt >= 0) {
        var rawText = src.slice(re.lastIndex, closeAt);
        if (rawText) el.children.push({ tag: '#text', text: rawText, attrs: {}, children: [], parent: el });
        var gt = src.indexOf('>', closeAt);
        re.lastIndex = gt >= 0 ? gt + 1 : src.length;
        last = re.lastIndex;
        continue;
      }
    }
    if (!self && !__hgVoidTags[name]) cur = el;
  }
  if (last < src.length) pushText(src.slice(last));
  return root;
}
function __hgNodeText(el) {
  if (!el) return '';
  if (el.tag === '#text') return el.text;
  var out = '', stack = [el];
  while (stack.length) {
    var c = stack.pop();
    if (c.tag === '#text') { out += c.text + ' '; continue; }
    if (c.tag === 'script' || c.tag === 'style') continue;
    for (var i = c.children.length - 1; i >= 0; i--) stack.push(c.children[i]);
  }
  return out.replace(/\s+/g, ' ').trim();
}
function __hgNodeHtml(el) {
  if (!el || el.tag === '#text') return el ? el.text : '';
  var out = '';
  for (var i = 0; i < el.children.length; i++) {
    var c = el.children[i];
    if (c.tag === '#text') out += c.text;
    else {
      var a = '';
      for (var k in c.attrs) a += ' ' + k + '="' + String(c.attrs[k]).replace(/"/g, '&quot;') + '"';
      out += '<' + c.tag + a + '>' + __hgNodeHtml(c) + '</' + c.tag + '>';
    }
  }
  return out;
}
function __hgParseSelectorGroup(sel) {
  // 逗号组（引号/方括号内的逗号不拆）
  var groups = [], depth = 0, quote = '', cur = '';
  for (var i = 0; i < sel.length; i++) {
    var ch = sel.charAt(i);
    if (quote) { cur += ch; if (ch === quote) quote = ''; continue; }
    if (ch === '"' || ch === "'") { quote = ch; cur += ch; continue; }
    if (ch === '[') depth++;
    if (ch === ']') depth--;
    if (ch === ',' && depth === 0) { groups.push(cur); cur = ''; continue; }
    cur += ch;
  }
  if (cur.trim()) groups.push(cur);
  return groups.map(function (group) {
    // 后代（空格）与子代（>）组合，方括号内不拆
    var parts = [], combinator = ' ', buf = '', d = 0, q = '';
    function flush() {
      var t = buf.trim();
      if (t) parts.push({ combinator: combinator, simple: __hgParseSimple(t) });
      buf = '';
    }
    for (var i = 0; i < group.length; i++) {
      var ch = group.charAt(i);
      if (q) { buf += ch; if (ch === q) q = ''; continue; }
      if (ch === '"' || ch === "'") { q = ch; buf += ch; continue; }
      if (ch === '[') d++;
      if (ch === ']') d--;
      if (d === 0 && ch === '>') { flush(); combinator = '>'; continue; }
      if (d === 0 && /\s/.test(ch)) {
        if (buf.trim()) { flush(); combinator = ' '; }
        continue;
      }
      buf += ch;
    }
    flush();
    if (parts.length) parts[0].combinator = ' ';
    return parts;
  }).filter(function (g) { return g.length; });
}
function __hgParseSimple(part) {
  var m = { tag: '', cls: [], id: '', attrs: [], pseudo: [] };
  var re = /(\*|[a-zA-Z][a-zA-Z0-9:-]*)|\.([-_a-zA-Z0-9]+)|#([-_a-zA-Z0-9]+)|\[\s*([-_a-zA-Z0-9:.]+)\s*(?:([*^$~|]?=)\s*(?:\"([^\"]*)\"|'([^']*)'|([^\]\s]*)))?\s*\]|:([a-zA-Z-]+)(?:\(([^)]*)\))?/g;
  var x;
  while ((x = re.exec(part))) {
    if (x[1]) m.tag = x[1].toLowerCase();
    else if (x[2]) m.cls.push(x[2]);
    else if (x[3]) m.id = x[3];
    else if (x[4]) m.attrs.push({ name: x[4].toLowerCase(), op: x[5] || '', val: (x[6] != null ? x[6] : (x[7] != null ? x[7] : (x[8] || ''))) });
    else if (x[9]) m.pseudo.push({ name: x[9].toLowerCase(), arg: x[10] || '' });
  }
  return m;
}
function __hgMatchSimple(el, m) {
  if (!el || el.tag === '#root' || el.tag === '#text') return false;
  if (m.tag && m.tag !== '*' && el.tag !== m.tag) return false;
  if (m.id && el.attrs.id !== m.id) return false;
  if (m.cls.length) {
    var cs = String(el.attrs['class'] || '').split(/\s+/);
    for (var i = 0; i < m.cls.length; i++) if (cs.indexOf(m.cls[i]) < 0) return false;
  }
  for (var j = 0; j < m.attrs.length; j++) {
    var a = m.attrs[j], v = el.attrs[a.name];
    if (v == null) return false;
    if (!a.op) continue;
    v = String(v);
    if (a.op === '=' && v !== a.val) return false;
    if (a.op === '*=' && v.indexOf(a.val) < 0) return false;
    if (a.op === '^=' && v.indexOf(a.val) !== 0) return false;
    if (a.op === '$=' && !(a.val.length && v.slice(-a.val.length) === a.val)) return false;
    if (a.op === '~=' && (' ' + v + ' ').indexOf(' ' + a.val + ' ') < 0) return false;
    if (a.op === '|=' && v !== a.val && v.indexOf(a.val + '-') !== 0) return false;
  }
  for (var p = 0; p < m.pseudo.length; p++) {
    var ps = m.pseudo[p];
    if (ps.name === 'first-child' || ps.name === 'last-child' || ps.name === 'nth-child') {
      var siblings = el.parent ? el.parent.children.filter(function (c) { return c.tag !== '#text'; }) : [el];
      var idx = siblings.indexOf(el);
      if (ps.name === 'first-child' && idx !== 0) return false;
      if (ps.name === 'last-child' && idx !== siblings.length - 1) return false;
      if (ps.name === 'nth-child') {
        var n = parseInt(ps.arg, 10);
        if (!isNaN(n) && idx !== n - 1) return false;
        if (ps.arg === 'odd' && idx % 2 !== 0) return false;
        if (ps.arg === 'even' && idx % 2 !== 1) return false;
      }
    }
    // :first/:last/:eq 等 jQuery 伪类在整组结果层处理，这里放行
  }
  return true;
}
function __hgMatchParts(el, parts, pi) {
  if (!__hgMatchSimple(el, parts[pi].simple)) return false;
  if (pi === 0) return true;
  if (parts[pi].combinator === '>') {
    return !!el.parent && __hgMatchParts(el.parent, parts, pi - 1);
  }
  var p = el.parent;
  while (p) {
    if (__hgMatchParts(p, parts, pi - 1)) return true;
    p = p.parent;
  }
  return false;
}
function __hgHtmlQuery(html, sel) {
  var root = (html && typeof html === 'object' && html.__hgNode) ? html.__hgNode : __hgParseHtml(html);
  var groups = __hgParseSelectorGroup(String(sel || ''));
  var matched = [], seen = [];
  var stack = [root];
  var ordered = [];
  while (stack.length) {
    var el = stack.pop();
    if (!el || el.tag === '#text') continue;
    if (el !== root) ordered.push(el);
    var kids = el.children || [];
    for (var i = kids.length - 1; i >= 0; i--) stack.push(kids[i]);
  }
  // 子节点逆序入栈、出栈记录，ordered 即文档序
  for (var gi = 0; gi < groups.length; gi++) {
    var parts = groups[gi];
    for (var oi = 0; oi < ordered.length; oi++) {
      var node = ordered[oi];
      if (seen.indexOf(node) >= 0) continue;
      if (__hgMatchParts(node, parts, parts.length - 1)) {
        seen.push(node);
        matched.push(node);
      }
    }
  }
  // 文档序回排（逗号组分别扫会打乱顺序）
  matched.sort(function (a, b) { return ordered.indexOf(a) - ordered.indexOf(b); });
  return matched.map(function (el) {
    var attrs = {};
    for (var k in el.attrs) attrs[k] = el.attrs[k];
    if (attrs.href == null) attrs.href = '';
    if (attrs.src == null) attrs.src = '';
    return { attrs: attrs, text: __hgNodeText(el), html: __hgNodeHtml(el), tag: el.tag, __hgNode: el };
  });
}

// ---------- host 宿主 ----------
function __hgFetchSync(opts) {
  var o = typeof opts === 'string' ? { url: opts } : (opts || {});
  var url = String(o.url || '');
  var method = String(o.method || 'GET').toUpperCase();
  var headers = {};
  if (o.headers && typeof o.headers === 'object') {
    for (var k in o.headers) {
      if (Object.prototype.hasOwnProperty.call(o.headers, k)) headers[k] = String(o.headers[k]);
    }
  }
  var body;
  var rawBody = o.body !== undefined && o.body !== null ? o.body : o.data;
  if (rawBody !== undefined && rawBody !== null) {
    if (typeof rawBody === 'string') body = rawBody;
    else if (Array.isArray(rawBody)) body = __hgUtf8OfBytes(rawBody);
    else {
      body = JSON.stringify(rawBody);
      var hasCt = false;
      for (var hk in headers) if (hk.toLowerCase() === 'content-type') hasCt = true;
      if (!hasCt) headers['Content-Type'] = 'application/json';
    }
  }
  var request = {
    url: url, method: method, headers: headers,
    __hopeEnvelope: 1,
    timeoutMs: o.timeoutMs || o.timeout || 25000,
    binary: !!(o.binary || o.buffer),
    followRedirects: o.redirect !== false && o.followRedirects !== false
  };
  if (body !== undefined) request.body = body;
  var raw = __HG_NATIVE.request(request);
  var envelope = null;
  try { envelope = JSON.parse(raw); } catch (e) { envelope = null; }
  if (!envelope || typeof envelope !== 'object') {
    // 老桥回纯正文：按旧口径合成（非空 200、空抛错）
    if (raw === null || raw === undefined || raw === '') throw new Error('网络请求失败');
    return __hgFetchResult(200, String(raw), {}, url, '');
  }
  if (envelope.ok !== true) {
    throw new Error(envelope.error || '网络请求失败');
  }
  return __hgFetchResult(
    envelope.status || 200, envelope.body || '', envelope.headers || {},
    envelope.url || url, envelope.bodyBase64 || '');
}
function __hgFetchResult(status, text, headers, url, bodyBase64) {
  return {
    ok: status >= 200 && status < 400,
    status: status,
    text: text,
    body: text,
    bodyBase64: bodyBase64 || '',
    headers: headers || {},
    url: url,
    json: function () { return JSON.parse(text); }
  };
}
function __hgCryptoArgBytes(o, keys) {
  for (var i = 0; i < keys.length; i++) {
    var v = o[keys[i]];
    if (v === undefined || v === null) continue;
    if (keys[i].indexOf('Hex') >= 0) return __hgBytesOfHex(v);
    if (keys[i].indexOf('B64') >= 0) return __hgB64DecodeToBytes(v);
    if (Array.isArray(v)) return v.map(function (b) { return b & 255; });
    return __hgBytesOf(v);
  }
  return [];
}
function __hgAesCrypt(o, decrypt, mode) {
  o = o || {};
  if (typeof CryptoJS === 'undefined' || !CryptoJS.AES) {
    throw new Error('E_UNSUPPORTED: aes');
  }
  var key = __hgCryptoArgBytes(o, ['keyHex', 'keyB64', 'keyUtf8', 'key']);
  var iv = __hgCryptoArgBytes(o, ['ivHex', 'ivB64', 'ivUtf8', 'iv']);
  var data = decrypt
    ? __hgCryptoArgBytes(o, ['ciphertextHex', 'ciphertextB64', 'dataHex', 'dataB64', 'ciphertext', 'data'])
    : __hgCryptoArgBytes(o, ['plaintextHex', 'plaintextB64', 'plaintextUtf8', 'dataHex', 'dataB64', 'dataUtf8', 'plaintext', 'data']);
  function wa(bytes) {
    var words = [];
    for (var i = 0; i < bytes.length; i++) words[i >>> 2] |= (bytes[i] & 255) << (24 - (i % 4) * 8);
    return CryptoJS.lib.WordArray.create(words, bytes.length);
  }
  function unwa(wordArray) {
    var bytes = [];
    for (var i = 0; i < wordArray.sigBytes; i++) {
      bytes.push((wordArray.words[i >>> 2] >>> (24 - (i % 4) * 8)) & 255);
    }
    return bytes;
  }
  var cfg = { mode: CryptoJS.mode[mode] || CryptoJS.mode.CBC };
  var padding = String(o.padding || 'pkcs7').toLowerCase();
  if (padding === 'none' || padding === 'nopadding') cfg.padding = CryptoJS.pad.NoPadding;
  else if (padding === 'zero' || padding === 'zeropadding') cfg.padding = CryptoJS.pad.ZeroPadding;
  else cfg.padding = CryptoJS.pad.Pkcs7;
  if (iv.length) cfg.iv = wa(iv);
  var out;
  if (decrypt) {
    out = unwa(CryptoJS.AES.decrypt(
      CryptoJS.lib.CipherParams.create({ ciphertext: wa(data) }), wa(key), cfg));
    return {
      plaintextUtf8: __hgUtf8OfBytes(out),
      plaintextHex: __hgHexOfBytes(out),
      plaintextB64: __hgB64EncodeBytes(out),
      text: __hgUtf8OfBytes(out)
    };
  }
  out = unwa(CryptoJS.AES.encrypt(wa(data), wa(key), cfg).ciphertext);
  return {
    ciphertextHex: __hgHexOfBytes(out),
    ciphertextB64: __hgB64EncodeBytes(out),
    b64: __hgB64EncodeBytes(out),
    hex: __hgHexOfBytes(out)
  };
}
var host = {
  info: (typeof __HG_INFO === 'object' && __HG_INFO) ? __HG_INFO : { baseUrl: '', origins: [], name: '', id: '' },
  fetch: function (opts) { return __hgFetchSync(opts); },
  fetchAsync: function (opts) {
    return Promise.resolve().then(function () { return __hgFetchSync(opts); });
  },
  browserFetch: function (opts) {
    return Promise.resolve().then(function () { return __hgFetchSync(opts); });
  },
  htmlQuery: function (html, sel) { return __hgHtmlQuery(html, sel); },
  storage: {
    get: function (key) {
      var k = String(key);
      return Object.prototype.hasOwnProperty.call(__HG_STORAGE, k) ? __HG_STORAGE[k] : null;
    },
    set: function (key, value) {
      __HG_STORAGE[String(key)] = value == null ? '' : String(value);
      return true;
    },
    remove: function (key) { delete __HG_STORAGE[String(key)]; return true; },
    getItem: function (key) { return host.storage.get(key); },
    setItem: function (key, value) { return host.storage.set(key, value); },
    removeItem: function (key) { return host.storage.remove(key); }
  },
  auth: {
    token: (typeof __HG_AUTH_TOKEN === 'string' ? __HG_AUTH_TOKEN : ''),
    get: function () {
      var raw = host.storage.get('__auth');
      if (!raw) return null;
      try { return JSON.parse(raw); } catch (e) { return null; }
    },
    set: function (value) { host.storage.set('__auth', JSON.stringify(value || {})); },
    clear: function () { host.storage.set('__auth', ''); }
  },
  log: function () {},
  crypto: {
    base64Encode: function (value) {
      var bytes = (value && typeof value === 'object' && typeof value.b64 === 'string')
        ? __hgB64DecodeToBytes(value.b64) : __hgToBytes(value);
      var b64 = __hgB64EncodeBytes(bytes);
      return {
        b64: b64,
        b64url: b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''),
        text: b64,
        toString: function () { return b64; }
      };
    },
    base64EncodeBytes: function (bytes) {
      var b64 = __hgB64EncodeBytes(__hgToBytes(bytes));
      return { b64: b64, b64url: b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '') };
    },
    base64Decode: function (value) {
      var b64 = '';
      if (typeof value === 'string') b64 = value;
      else if (value && typeof value === 'object' && typeof value.b64 === 'string') b64 = value.b64;
      var text = __hgUtf8OfBytes(__hgB64DecodeToBytes(b64));
      // 双形态：源里既有 String(host.crypto.base64Decode(x)) 也有
      // .text 取值，String 对象两边都对得上。
      var dual = new String(text);
      dual.text = text;
      dual.b64 = b64;
      return dual;
    },
    base64DecodeBytes: function (value) {
      var b64 = typeof value === 'string' ? value
        : (value && typeof value.b64 === 'string' ? value.b64 : '');
      return __hgB64DecodeToBytes(b64);
    },
    utf8ToBytes: function (value) { return __hgBytesOf(value); },
    bytesToUtf8: function (bytes) { return __hgUtf8OfBytes(__hgToBytes(bytes)); },
    hexEncodeBytes: function (bytes) { return __hgHexOfBytes(__hgToBytes(bytes)); },
    hexDecodeBytes: function (hex) { return __hgBytesOfHex(hex); },
    md5Hex: function (value) { return __hgHexOfBytes(__hgMd5Bytes(__hgToBytes(value))); },
    sha1Hex: function (value) { return __hgHexOfBytes(__hgSha1Bytes(__hgToBytes(value))); },
    sha256Hex: function (value) { return __hgHexOfBytes(__hgSha256Bytes(__hgToBytes(value))); },
    sha512Hex: function (value) { return __hgHexOfBytes(__hgSha512Bytes(__hgToBytes(value))); },
    hash: function (o) {
      o = o || {};
      var bytes = __hgCryptoArgBytes(o, ['dataHex', 'dataB64', 'dataUtf8', 'data']);
      var digest = __hgHashBytes(o.alg || 'md5', bytes);
      return { hex: __hgHexOfBytes(digest), b64: __hgB64EncodeBytes(digest) };
    },
    hashHex: function (alg, o) {
      var opts = o || {};
      if (typeof alg === 'object') { opts = alg; alg = opts.alg; }
      return host.crypto.hash(Object.assign({}, opts, { alg: alg })).hex;
    },
    hmac: function (o) {
      o = o || {};
      var key = __hgCryptoArgBytes(o, ['keyHex', 'keyB64', 'keyUtf8', 'key']);
      var data = __hgCryptoArgBytes(o, ['dataHex', 'dataB64', 'dataUtf8', 'data']);
      var digest = __hgHmacBytes(o.alg || 'sha1', key, data);
      return { hex: __hgHexOfBytes(digest), b64: __hgB64EncodeBytes(digest) };
    },
    hmacSha256: function (o) {
      return host.crypto.hmac(Object.assign({}, o || {}, { alg: 'sha256' }));
    },
    hkdf: function (o) {
      o = o || {};
      var alg = o.alg || o.hash || 'sha256';
      var ikm = __hgCryptoArgBytes(o, ['ikmHex', 'ikmB64', 'ikmUtf8', 'ikm', 'keyHex', 'keyB64', 'keyUtf8', 'key']);
      var salt = __hgCryptoArgBytes(o, ['saltHex', 'saltB64', 'saltUtf8', 'salt']);
      var info = __hgCryptoArgBytes(o, ['infoHex', 'infoB64', 'infoUtf8', 'info']);
      var length = Number(o.length || o.keyLength || 32) || 32;
      var hashLen = __hgHashBytes(alg, []).length;
      if (!salt.length) salt = new Array(hashLen).fill(0);
      var prk = __hgHmacBytes(alg, salt, ikm);
      var out = [], prev = [], counter = 1;
      while (out.length < length) {
        prev = __hgHmacBytes(alg, prk, prev.concat(info).concat([counter++]));
        out = out.concat(prev);
      }
      out = out.slice(0, length);
      return { hex: __hgHexOfBytes(out), b64: __hgB64EncodeBytes(out) };
    },
    randomBytes: function (n) {
      var count = Number(n) || 16, arr = [];
      for (var i = 0; i < count; i++) arr.push(Math.floor(Math.random() * 256));
      return { hex: __hgHexOfBytes(arr), b64: __hgB64EncodeBytes(arr), bytes: arr };
    },
    aesCbcEncrypt: function (o) { return __hgAesCrypt(o, false, 'CBC'); },
    aesCbcDecrypt: function (o) { return __hgAesCrypt(o, true, 'CBC'); },
    aesEcbEncrypt: function (o) { return __hgAesCrypt(o, false, 'ECB'); },
    aesEcbDecrypt: function (o) { return __hgAesCrypt(o, true, 'ECB'); },
    aesCtrEncrypt: function (o) { return __hgAesCrypt(o, false, 'CTR'); },
    aesCtrDecrypt: function (o) { return __hgAesCrypt(o, true, 'CTR'); },
    gzipCompress: function (o) {
      var bytes = (o && typeof o === 'object')
        ? __hgCryptoArgBytes(o, ['dataHex', 'dataB64', 'dataUtf8', 'data', 'text'])
        : __hgToBytes(o);
      var packed = __hgGzipBytes(bytes);
      return { b64: __hgB64EncodeBytes(packed), dataB64: __hgB64EncodeBytes(packed), hex: __hgHexOfBytes(packed) };
    },
    gzipDecompress: function (o) {
      var bytes = (o && typeof o === 'object')
        ? __hgCryptoArgBytes(o, ['dataB64', 'dataHex', 'data'])
        : __hgB64DecodeToBytes(o);
      var plain = __hgGunzipBytes(bytes);
      var text = __hgUtf8OfBytes(plain);
      var dual = new String(text);
      dual.text = text;
      dual.b64 = __hgB64EncodeBytes(plain);
      dual.bytes = plain;
      return dual;
    },
    ecdhP256Create: function () { throw new Error('E_UNSUPPORTED: ecdhP256Create'); },
    ecdhP256Derive: function () { throw new Error('E_UNSUPPORTED: ecdhP256Derive'); },
    aes256GcmEncrypt: function () { throw new Error('E_UNSUPPORTED: aes256GcmEncrypt'); },
    aes256GcmDecrypt: function () { throw new Error('E_UNSUPPORTED: aes256GcmDecrypt'); },
    aesGcmEncrypt: function () { throw new Error('E_UNSUPPORTED: aesGcmEncrypt'); },
    aesGcmDecrypt: function () { throw new Error('E_UNSUPPORTED: aesGcmDecrypt'); }
  }
};

// ---------- CommonJS 入口（规则 code 给 module.exports 赋值） ----------
var module = { exports: {} };
var exports = module.exports;
''';

/// 组装一次 HGhubX/hgsrc 方法调用的完整脚本：存原生引用 →
/// 存储/info 注入 → CryptoJS 工厂（AES 用）→ 宿主垫片 →
/// 规则 code → 驱动（按方法名＋input＋host 调用
/// module.exports 的方法，async 方法 await 后经信封回传）。
///
/// 信封：`{__hgEnvelope:1, ok, errorCode, error, result, storage}`；
/// errorCode ∈ NO_METHOD（规则没这个方法）/ UNSUPPORTED（账号
/// 加密通道未提供）/ RULE_ERROR（其余，error 只进日志）。
String buildHghubxEvalScript({
  required String code,
  required Map<String, String> storage,
  required String op,
  required Map<String, dynamic> input,
  String authToken = '',
  Map<String, dynamic> info = const {},
  String? cryptoFactorySource,
}) {
  final factory = cryptoFactorySource ?? haikuoCryptoFactorySource();
  final buffer = StringBuffer()
    ..writeln('var __HG_NATIVE = { request: request, setResult: setResult };')
    ..writeln('var __HG_STORAGE = ${jsonEncode(storage)};')
    ..writeln('var __HG_AUTH_TOKEN = ${jsonEncode(authToken)};')
    ..writeln('var __HG_INFO = ${jsonEncode(info)};')
    ..writeln('var window = globalThis;');
  if (factory.isNotEmpty) buffer.writeln(factory);
  buffer
    ..writeln(hghubxJsPrelude)
    ..writeln(code)
    ..writeln('''
;(async function () {
  var env = { __hgEnvelope: 1, ok: false, errorCode: '', error: '', result: null };
  try {
    var ex = (typeof module !== 'undefined' && module && module.exports) || {};
    var fn = ex[${jsonEncode(op)}];
    if (typeof fn !== 'function') {
      env.errorCode = 'NO_METHOD';
      env.error = '规则没有实现该方法';
    } else {
      var r = fn(${jsonEncode(input)}, host);
      if (r && typeof r.then === 'function') r = await r;
      env.ok = true;
      env.result = r === undefined ? null : r;
    }
  } catch (e) {
    var msg = String((e && e.message) || e);
    env.errorCode = msg.indexOf('E_UNSUPPORTED') >= 0 ? 'UNSUPPORTED' : 'RULE_ERROR';
    env.error = msg;
  }
  env.storage = __HG_STORAGE;
  __HG_NATIVE.setResult(env);
})();''');
  return buffer.toString();
}
