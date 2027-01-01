import 'dart:convert';
import 'dart:typed_data';

/// Edge 在线朗读握手 token（Sec-MS-GEC v2）。
///
/// 2026-10 起微软服务端拒收 v1 token（64 位 hex、版本串 `1-…`），
/// 握手一律 403——壳内自带在线朗读整条路断掉，其他书源听书整章
/// 合成每段都 403 重试，最后报「加载超时」（2026-12-30 用户截图
/// 定根，本机真网实测 v1 握手 403）。v2 token 是
/// `<16 位 CS64 hex>-<64 位 hex>`、版本串 `2-143.0.3650.75`，
/// 哈希输入仍是 5 分钟取整的 Windows FILETIME 串拼客户端 token，
/// 但摘要换成服务端现行的一套变形 SHA-256 + CS64 校验和。
/// 本文件按协议行为自写实现，测试向量与现行客户端一致。
const edgeTrustedClientToken = '6A5AA1D4EAFF4E9FB37E23D68491D6F4';
const edgeSecMsGecVersion = '2-143.0.3650.75';

const _mask = 0xFFFFFFFF;

String edgeSecMsGecV2(DateTime utcNow) {
  var seconds = utcNow.millisecondsSinceEpoch ~/ 1000 + 11644473600;
  seconds -= seconds % 300;
  final ticks = seconds * 10000000;
  final data = ascii.encode('$ticks$edgeTrustedClientToken');
  final digest = _digest(data);
  final cs64 = _cs64(data, digest);
  String hex(List<int> bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();
  final csBytes = ByteData(8)
    ..setUint32(0, cs64.$1, Endian.little)
    ..setUint32(4, cs64.$2, Endian.little);
  return '${hex(csBytes.buffer.asUint8List())}-${hex(digest)}';
}

int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & _mask;
int _rol16(int x) {
  x &= _mask;
  return ((x << 16) | (x >> 16)) & _mask;
}

const _k = [
  0x428A2F98,
  0x71374491,
  0xB5C0FBCF,
  0xE9B5DBA5,
  0x3956C25B,
  0x59F111F1,
  0x923F82A4,
  0xAB1C5ED5,
  0xD807AA98,
  0x12835B01,
  0x243185BE,
  0x550C7DC3,
  0x72BE5D74,
  0x80DEB1FE,
  0x9BDC06A7,
  0xC19BF174,
  0xE49B69C1,
  0xEFBE4786,
  0x0FC19DC6,
  0x240CA1CC,
  0x2DE92C6F,
  0x4A7484AA,
  0x5CB0A9DC,
  0x76F988DA,
  0x983E5152,
  0xA831C66D,
  0xB00327C8,
  0xBF597FC7,
  0xC6E00BF3,
  0xD5A79147,
  0x06CA6351,
  0x14292967,
  0x27B70A85,
  0x2E1B2138,
  0x4D2C6DFC,
  0x53380D13,
  0x650A7354,
  0x766A0ABB,
  0x81C2C92E,
  0x92722C85,
  0xA2BFE8A1,
  0xA81A664B,
  0xC24B8B70,
  0xC76C51A3,
  0xD192E819,
  0xD6990624,
  0xF40E3585,
  0x106AA070,
  0x19A4C116,
  0x1E376C08,
  0x2748774C,
  0x34B0BCB5,
  0x391C0CB3,
  0x4ED8AA4A,
  0x5B9CCA4F,
  0x682E6FF3,
  0x748F82EE,
  0x78A5636F,
  0x84C87814,
  0x8CC70208,
  0x90BEFFFA,
  0xA4506CEB,
  0xBEF9A3F7,
  0xC67178F2,
];
const _initial = [
  0x6A09E667,
  0xBB67AE85,
  0x3C6EF372,
  0xA54FF53A,
  0x510E527F,
  0x9B05688C,
  0x1F83D9AB,
  0x5BE0CD19,
];
// 服务端变形摘要的预置状态与消息调度（协议常量，照现行客户端行为）。
const _state = [
  0xFD9FBEA2,
  0x91243CE7,
  0xBE499094,
  0xCD2E1E0A,
  0x6C006F49,
  0x04BD35AB,
  0xFEB0A7E4,
  0x03EFFBD2,
];
const _schedule = [
  0xEB24BF9E,
  0x1558691F,
  0xA0C09EE2,
  0x0CFA32BA,
  0xA622EE8C,
  0xD1DD9491,
  0xC0DD25A0,
  0xF9E70AB6,
  0xF0C31573,
  0x7058CE4E,
  0x7188E606,
  0x00E5AB33,
  0xD258B060,
  0x72766564,
];
const _adjustment = 0xC9DC06A7;
const _sigma0Adjustment = 0x059C0B80;
const _sigma1Adjustment = 0x000B92C0;

int _sigma0(int x) => (_rotr(x, 7) ^ _rotr(x, 18) ^ (x >> 3)) & _mask;
int _sigma1(int x) => (_rotr(x, 17) ^ _rotr(x, 19) ^ (x >> 10)) & _mask;

List<int> _rounds(List<int> state, List<int> words, {int firstRound = 0}) {
  var a = state[0], b = state[1], c = state[2], d = state[3];
  var e = state[4], f = state[5], g = state[6], h = state[7];
  final constants = firstRound == 14
      ? [..._k.sublist(0, 14), _adjustment, ..._k.sublist(15)]
      : _k;
  for (var i = firstRound; i < 64; i++) {
    final bigSigma1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
    final ch = (e & f) ^ (~e & g);
    final t1 = (h + bigSigma1 + ch + constants[i] + words[i]) & _mask;
    final bigSigma0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
    final maj = (a & b) ^ (a & c) ^ (b & c);
    final t2 = (bigSigma0 + maj) & _mask;
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _mask;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _mask;
  }
  return [a, b, c, d, e, f, g, h];
}

void _expand(List<int> words, int firstWord) {
  for (var i = firstWord; i < 64; i++) {
    words.add(
      (_sigma1(words[i - 2]) +
              words[i - 7] +
              _sigma0(words[i - 15]) +
              words[i - 16]) &
          _mask,
    );
  }
}

int _be32(List<int> data, int offset, int length) {
  var value = 0;
  for (var i = 0; i < length; i++) {
    value = (value << 8) | data[offset + i];
  }
  return value;
}

List<int> _initState(List<int> head) {
  final words = List<int>.filled(14, 0, growable: true)
    ..add(_be32(head, 0, 3))
    ..add(_be32(head, 3, 4));
  for (var i = 16; i < 30; i++) {
    var value = _schedule[i - 16];
    if (i - 2 >= 14) {
      value += i == 16
          ? _sigma1(words[i - 2]) ^ _sigma1Adjustment
          : _sigma1(words[i - 2]);
    }
    if (i - 7 >= 14) value += words[i - 7];
    if (i - 15 >= 14) {
      value += i == 29
          ? _sigma0(words[i - 15]) ^ _sigma0Adjustment
          : _sigma0(words[i - 15]);
    }
    words.add(value & _mask);
  }
  words.add(
    (_sigma1(words[28]) +
            words[23] +
            _sigma0(words[15]) +
            words[14] +
            _adjustment -
            _k[14]) &
        _mask,
  );
  _expand(words, 31);
  final working = _rounds(_state, words, firstRound: 14);
  return [for (var i = 0; i < 8; i++) (_initial[i] + working[i]) & _mask];
}

Uint8List _digest(List<int> data) {
  final length = 57 + data.length;
  final padded = BytesBuilder()
    ..add(data.sublist(7))
    ..addByte(0x80);
  final zeros = (55 - length) % 64;
  padded.add(List<int>.filled(zeros, 0));
  final lengthBytes = ByteData(8)..setUint64(0, length * 8, Endian.big);
  padded.add(lengthBytes.buffer.asUint8List());
  final bytes = padded.takeBytes();
  var state = _initState(data.sublist(0, 7));
  for (var offset = 0; offset < bytes.length; offset += 64) {
    final words = [
      for (var i = 0; i < 16; i++) _be32(bytes, offset + i * 4, 4),
    ];
    _expand(words, 16);
    final working = _rounds(state, words);
    state = [for (var i = 0; i < 8; i++) (state[i] + working[i]) & _mask];
  }
  final out = ByteData(32);
  for (var i = 0; i < 8; i++) {
    out.setUint32(i * 4, state[i], Endian.big);
  }
  return out.buffer.asUint8List();
}

const _csCoefficients = [
  (0xE82E91B1, 0xB32700D0),
  (0x44DE24C6, 0x88DFF51D),
  (0x3BEB65BC, 0x29514038),
  (0xC89C5933, 0xB328CBDF),
  (0x8D1EC211, 0xD405B4D5),
  (0x314EF5D5, 0x26E55F3C),
  (0xE92491B1, 0x607801C6),
  (0xF0A5B9D5, 0x82B2C1FB),
  (0x06064CF3, 0xFA51A3DA),
  (0xDA79FA60, 0x207CC464),
  (0xBED20560, 0x3C3C74F3),
  (0x89F9C9F8, 0xD2D14B61),
  (0x35FA38C6, 0xBB04A2C1),
  (0xCB49E3C6, 0xC5626167),
];

(int, int) _cs64(List<int> data, Uint8List digest) {
  final view = ByteData.sublistView(digest);
  final keyA = view.getUint32(0, Endian.little) | 1;
  final keyB = view.getUint32(4, Endian.little) | 1;
  final factors = [(keyA * 0x82893933) & _mask, (keyB * 0x82893933) & _mask];
  final terms = <int>[
    for (var i = 0; i < _csCoefficients.length; i++)
      (_csCoefficients[i].$1 * factors[i % 2]) & _mask,
  ];
  final offsets = <int>[for (final c in _csCoefficients) c.$2];
  final words = _wordsLeEven([0, ...data]);
  for (var i = 0; i < words.length; i++) {
    final word = words[i];
    var term = word * (i % 2 == 0 ? keyA : keyB);
    var offset = _rol16(word) * (i % 2 == 0 ? 0xEF0569FB : 0xC31713DB);
    if (i == 0) {
      term += 0xF2F90B1A * factors[0];
      offset += 0x0B1A0000;
    }
    terms.add(term & _mask);
    offsets.add(offset & _mask);
  }
  var swapAcc = 0, swapLast = 0, state = 0, acc = 0;
  for (var i = 0; i < terms.length; i += 2) {
    final x = terms[i], y = terms[i + 1];
    var t = _rol16((offsets[i] + x) & _mask);
    var q = (t * 0x76F50F34) & _mask;
    swapAcc = (swapAcc + ((_rol16(q) * 0xC3EFEA97 + q) & _mask)) & _mask;
    t = _rol16((offsets[i + 1] + y) & _mask);
    q = (t * 0x1881CE3C) & _mask;
    swapLast = (_rol16(q) * 0x35BD1EC9 + q) & _mask;
    swapAcc = (swapAcc + swapLast) & _mask;

    state = (state * keyA + x) & _mask;
    state = (_rol16(state) * 0xCF98B111) & _mask;
    state = (_rol16(state) * 0x87085B9F) & _mask;
    state = (_rol16(state) * 0x12CEB96D) & _mask;
    state = (_rol16(state) * 0x257E1D83) & _mask;
    acc = (acc + state) & _mask;
    t = (state * keyB + y) & _mask;
    t = (_rol16(t) * 0xA27416F5) & _mask;
    t = (_rol16(t) * 0xD38396FF) & _mask;
    state = (_rol16((_rol16(t) * 0x7C932B89) & _mask) * 0xBFA49F69) & _mask;
    acc = (acc + state) & _mask;
  }
  return ((swapLast ^ state) & _mask, (swapAcc ^ acc) & _mask);
}

List<int> _wordsLeEven(List<int> data) {
  final padded = [...data];
  while (padded.length % 4 != 0) {
    padded.add(0);
  }
  if (padded.isEmpty) return [];
  final words = <int>[];
  for (var i = 0; i < padded.length; i += 4) {
    words.add(
      padded[i] |
          (padded[i + 1] << 8) |
          (padded[i + 2] << 16) |
          (padded[i + 3] << 24),
    );
  }
  if (words.length % 2 == 1) words.add(0);
  return words;
}
