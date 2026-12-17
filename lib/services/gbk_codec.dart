import 'dart:convert';

import 'gbk_table.dart';

String gbkDecode(List<int> bytes) {
  final out = StringBuffer();
  var i = 0;
  while (i < bytes.length) {
    final b = bytes[i];
    if (b < 0x80) {
      out.writeCharCode(b);
      i += 1;
      continue;
    }
    if (b == 0x80) {
      out.writeCharCode(0x20AC);
      i += 1;
      continue;
    }
    if (i + 1 >= bytes.length) {
      out.writeCharCode(0xFFFD);
      i += 1;
      continue;
    }
    final trail = bytes[i + 1];
    final validTrail =
        (trail >= 0x40 && trail <= 0x7E) || (trail >= 0x80 && trail <= 0xFE);
    if (b < 0x81 || b > 0xFE || !validTrail) {
      out.writeCharCode(0xFFFD);
      i += 1;
      continue;
    }
    final index =
        (b - 0x81) * 190 + (trail < 0x7F ? trail - 0x40 : trail - 0x41);
    out.writeCharCode(gbkTwoByteTable.codeUnitAt(index));
    i += 2;
  }
  return out.toString();
}

Map<int, List<int>>? _gbkEncodeTable;

/// GBK 编码（解码表反查）：老书源搜索常声明 charset=gbk，
/// 关键词须按 GBK 百分号编码发，UTF-8 编码站点解出乱码查不到书。
/// 表里没有的字回 '?'（与系统 gbk codec 的 replace 口径一致）。
List<int> gbkEncode(String text) {
  var table = _gbkEncodeTable;
  if (table == null) {
    table = <int, List<int>>{};
    for (var i = 0; i < gbkTwoByteTable.length; i++) {
      final code = gbkTwoByteTable.codeUnitAt(i);
      if (code == 0xFFFD) continue;
      final lead = 0x81 + i ~/ 190;
      final rem = i % 190;
      final trail = rem < 0x3F ? rem + 0x40 : rem + 0x41;
      table.putIfAbsent(code, () => [lead, trail]);
    }
    _gbkEncodeTable = table;
  }
  final out = <int>[];
  for (final code in text.codeUnits) {
    if (code < 0x80) {
      out.add(code);
    } else if (code == 0x20AC) {
      out.add(0x80);
    } else {
      out.addAll(table[code] ?? const [0x3F]);
    }
  }
  return out;
}

/// 按 GBK 百分号编码查询词（空格转 +，与表单口径一致）。
String gbkEncodeQueryComponent(String text) {
  final out = StringBuffer();
  for (final byte in gbkEncode(text)) {
    final unreserved =
        (byte >= 0x41 && byte <= 0x5A) ||
        (byte >= 0x61 && byte <= 0x7A) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2D ||
        byte == 0x5F ||
        byte == 0x2E ||
        byte == 0x7E;
    if (unreserved) {
      out.writeCharCode(byte);
    } else if (byte == 0x20) {
      out.write('+');
    } else {
      out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

bool _declaresGbk(String asciiHead) {
  final head = asciiHead.toLowerCase();
  return head.contains('charset=gbk') ||
      head.contains('charset=gb2312') ||
      head.contains('charset="gbk"') ||
      head.contains("charset='gbk'");
}

String decodeHttpBody(List<int> bytes, {String? contentType}) {
  if (contentType != null && _declaresGbk(contentType)) {
    return gbkDecode(bytes);
  }
  final headLen = bytes.length < 2048 ? bytes.length : 2048;
  final head = String.fromCharCodes(bytes.sublist(0, headLen));
  if (_declaresGbk(head)) return gbkDecode(bytes);
  try {
    return utf8.decode(bytes);
  } catch (_) {
    return utf8.decode(bytes, allowMalformed: true);
  }
}
