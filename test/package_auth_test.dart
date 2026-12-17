import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/auth/package_auth.dart';

Uint8List pair(int id, List<int> value) {
  final out = Uint8List(8 + 4 + value.length);
  final bd = ByteData.sublistView(out);
  bd.setUint64(0, 4 + value.length, Endian.little);
  bd.setUint32(8, id, Endian.little);
  out.setRange(12, out.length, value);
  return out;
}

/// 拼一个最小 APK 形状：条目区 + 签名块（假 v2 对 + 可选个人对）
/// + 中央目录占位 + EOCD。解析器只认尾部结构。
Uint8List fakeApk({Map<String, dynamic>? auth}) {
  final entries = Uint8List.fromList(List.filled(100, 7));
  final pairs = BytesBuilder()
    ..add(pair(0x7109871a, List.filled(64, 1))); // v2 签名对占位
  if (auth != null) {
    pairs.add(pair(kPackageAuthBlockId, utf8.encode(jsonEncode(auth))));
  }
  final pairsBytes = pairs.toBytes();
  final blockSize = pairsBytes.length + 24; // pairs + footer(24)，不含首 size 字段
  final block = BytesBuilder();
  final sizeField = Uint8List(8);
  ByteData.sublistView(sizeField).setUint64(0, blockSize, Endian.little);
  block
    ..add(sizeField)
    ..add(pairsBytes)
    ..add(sizeField)
    ..add(ascii.encode('APK Sig Block 42'));
  final cd = Uint8List.fromList(List.filled(46, 3));
  final cdOffset = entries.length + block.length;
  final eocd = Uint8List(22);
  final bd = ByteData.sublistView(eocd);
  bd.setUint32(0, 0x06054b50, Endian.little);
  bd.setUint16(8, 1, Endian.little);
  bd.setUint16(10, 1, Endian.little);
  bd.setUint32(12, cd.length, Endian.little);
  bd.setUint32(16, cdOffset, Endian.little);
  return (BytesBuilder()
        ..add(entries)
        ..add(block.toBytes())
        ..add(cd)
        ..add(eocd))
      .toBytes();
}

void main() {
  test('个人包签名块标识解析：有标识读出令牌', () {
    final apk = fakeApk(
      auth: {
        'v': 1,
        'token': 'abc.def',
        'tg': 42,
        'ver': 'v2026.12.140',
        'exp': 1799999999,
      },
    );
    final parsed = parsePackageAuth(apk, apk.length);
    expect(parsed?['token'], 'abc.def');
    expect(parsed?['tg'], 42);
    // 只读尾部（tail 起始偏移非 0）同样解析。
    final tail = Uint8List.sublistView(apk, 50);
    expect(parsePackageAuth(tail, apk.length)?['token'], 'abc.def');
  });

  test('v2 本人证书标识解析：cert_id/cert_fp/core 读出', () {
    final apk = fakeApk(
      auth: {
        'v': 2,
        'token': 'abc.def',
        'tg': 42,
        'ver': 'v2026.12.142',
        'exp': 1799999999,
        'cert_id': 123456,
        'cert_fp': 'c' * 64,
        'core': 'WktBMQ==',
      },
    );
    final parsed = parsePackageAuth(apk, apk.length);
    expect(parsed?['cert_id'], 123456);
    expect(parsed?['cert_fp'], 'c' * 64);
    expect(parsed?['core'], 'WktBMQ==');
    // 无 token、只有 cert_fp+core 的 v2 标识同样认（真伪由
    // 鉴权门按自身签名试解 core 把关，不在解析层判）。
    final noToken = fakeApk(
      auth: {
        'v': 2,
        'tg': 42,
        'cert_id': 123456,
        'cert_fp': 'c' * 64,
        'core': 'WktBMQ==',
      },
    );
    expect(parsePackageAuth(noToken, noToken.length)?['cert_fp'], 'c' * 64);
  });

  test('普通包无个人标识回 null 不抛错', () {
    final apk = fakeApk();
    expect(parsePackageAuth(apk, apk.length), isNull);
    expect(parsePackageAuth(Uint8List(10), 10), isNull);
    expect(
      parsePackageAuth(Uint8List.fromList(List.filled(500, 0)), 500),
      isNull,
    );
  });
}
