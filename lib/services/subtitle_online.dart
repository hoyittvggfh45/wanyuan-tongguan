// 在线字幕（字幕批）：字幕库 zimuku.org / 射手网 assrt.net /
// Subhd subhd.tv 三站按片名（或番号）搜字幕、下载解压
// srt/ass/vtt，挂到播放器外挂字幕层（Dart 侧按播放位置渲染，
// 全内核通用，不依赖宿主运行时加轨）。本地字幕文件导入兜底。
//
// 三站链路（2026-12-09 沙箱实探）：
// - 射手网：GET /sub/?searchword={kw} 搜索页直接带下载链
//   /download/{id}/{name}.zip，实测 200 zip 全链通。
// - Subhd：GET /search/{kw} 结果 /a/{sid}；下载 POST
//   /api/sub/prepare-download {sid} → {success,url:/down/{sid}}
//   （实测接口通；/down 本体沙箱 IP 被 CF 挑战挡，手机侧待验）。
// - 字幕库：/search?q={kw} 沙箱被 WAF 验证码挡，按公开页面
//   结构写（/detail/{id}.html → /dld/{id}.html），未验。
//
// 下载包可能是 zip/rar/7z 或裸字幕文件：zip 用 archive 包解，
// rar/7z 解不了给明确提示（换一条或本地导入解压后的文件）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart'
    show ConflictAlgorithm, Database, openDatabase;

import '../actress/actress_models.dart'
    show avCodeMatchKeys, avCodesMatch, canonicalAvCodeKey;
import 'gbk_codec.dart' show gbkDecode;

enum SubtitleSite { assrt, subhd, zimuku, avsub, javsub, xunlei, cat }

extension SubtitleSiteLabel on SubtitleSite {
  String get label => switch (this) {
    SubtitleSite.assrt => '射手网',
    SubtitleSite.subhd => 'Subhd',
    SubtitleSite.zimuku => '字幕库',
    SubtitleSite.avsub => 'AVSub',
    SubtitleSite.javsub => 'JavSub',
    SubtitleSite.xunlei => '迅雷',
    SubtitleSite.cat => '字幕猫',
  };
}

/// 一条在线字幕搜索结果。
class OnlineSubtitle {
  const OnlineSubtitle({
    required this.site,
    required this.id,
    required this.title,
    this.release = '',
    this.lang = '',
    this.format = '',
    this.downloadUrl = '',
  });

  final SubtitleSite site;

  /// 站内 id（assrt 数字 id / subhd sid / zimuku detail id）。
  final String id;
  final String title;

  /// 适配版本名（如 The.Wandering.Earth.2.2023.1080p...）。
  final String release;
  final String lang;
  final String format;

  /// 已知直链（射手网搜索页自带）；空则下载时再解析。
  final String downloadUrl;

  String get label {
    final parts = <String>[
      title,
      if (lang.isNotEmpty) lang,
      if (format.isNotEmpty) format.toUpperCase(),
    ];
    return parts.join(' · ');
  }
}

const String _ua =
    'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

String _stripTags(String html) => html
    .replaceAll(RegExp(r'<[^>]+>'), '')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// 射手网搜索页解析（纯函数）：每条 subitem 带标题/版本/格式/
/// 语言与 /download/{id}/{name}.zip 直链。
List<OnlineSubtitle> parseAssrtSearch(String html) {
  final out = <OnlineSubtitle>[];
  final itemRe = RegExp(
    r'class="introtitle"[^>]*title="([^"]*)"[^>]*href="/xml/sub/\d+/(\d+)\.xml"',
  );
  final downRe = RegExp(r"location\.href='(/download/(\d+)/[^']+)'");
  final downs = <String, String>{
    for (final m in downRe.allMatches(html)) m.group(2)!: m.group(1)!,
  };
  for (final m in itemRe.allMatches(html)) {
    final id = m.group(2)!;
    final title = _stripTags(m.group(1)!);
    // 条目片段：标题后 1200 字内找格式/语言。
    final seg = html.substring(m.start, (m.start + 1600).clamp(0, html.length));
    final format =
        RegExp(r'格式：\s*([A-Za-z0-9()]+)').firstMatch(seg)?.group(1) ?? '';
    final lang = RegExp(r'语言：([^<]+)').firstMatch(seg)?.group(1)?.trim() ?? '';
    final release = RegExp(
      r'版本：<b>(.*?)</b>',
      dotAll: true,
    ).firstMatch(seg)?.group(1);
    out.add(
      OnlineSubtitle(
        site: SubtitleSite.assrt,
        id: id,
        title: title,
        release: release == null ? '' : _stripTags(release),
        lang: _stripTags(lang),
        format: format,
        downloadUrl: downs[id] == null ? '' : 'https://assrt.net${downs[id]}',
      ),
    );
  }
  return out;
}

/// Subhd 搜索页解析（纯函数）：卡片 /a/{sid} 标题 + 版本名 +
/// 语言/格式徽标。
List<OnlineSubtitle> parseSubhdSearch(String html) {
  final out = <OnlineSubtitle>[];
  final seen = <String>{};
  final cardRe = RegExp(
    r"""href=['"]/a/([A-Za-z0-9]+)['"][^>]*>(.*?)</a>""",
    dotAll: true,
  );
  for (final m in cardRe.allMatches(html)) {
    final sid = m.group(1)!;
    final text = _stripTags(m.group(2)!);
    if (text.isEmpty) continue;
    if (!seen.add(sid)) {
      // 同卡第二条链接是版本名，补进 release。
      final idx = out.indexWhere((e) => e.id == sid);
      if (idx >= 0 && out[idx].release.isEmpty) {
        final e = out[idx];
        out[idx] = OnlineSubtitle(
          site: e.site,
          id: e.id,
          title: e.title,
          release: text,
          lang: e.lang,
          format: e.format,
        );
      }
      continue;
    }
    final seg = html.substring(m.start, (m.start + 1600).clamp(0, html.length));
    final lang =
        RegExp(r'fw-bold">(简体|繁体|英文|双语|简英|繁英)<').firstMatch(seg)?.group(1) ??
        '';
    final format =
        RegExp(
          r'text-secondary">(ASS|SRT|SSA|VTT|SUP)<',
          caseSensitive: false,
        ).firstMatch(seg)?.group(1) ??
        '';
    out.add(
      OnlineSubtitle(
        site: SubtitleSite.subhd,
        id: sid,
        title: text,
        lang: lang,
        format: format,
      ),
    );
  }
  return out;
}

/// 字幕库搜索页解析（纯函数，未验：沙箱被 WAF 挡）：结果行
/// /detail/{id}.html 标题，下载走 /dld/{id}.html。
List<OnlineSubtitle> parseZimukuSearch(String html) {
  final out = <OnlineSubtitle>[];
  final seen = <String>{};
  final re = RegExp(r'href="/detail/(\d+)\.html"[^>]*>(.*?)</a>', dotAll: true);
  for (final m in re.allMatches(html)) {
    final id = m.group(1)!;
    final title = _stripTags(m.group(2)!);
    if (title.isEmpty || !seen.add(id)) continue;
    out.add(
      OnlineSubtitle(
        site: SubtitleSite.zimuku,
        id: id,
        title: title,
        downloadUrl: 'https://zimuku.org/dld/$id.html',
      ),
    );
  }
  return out;
}

/// 是否番号关键词（ABC-123 形态）：番号走番号源、片名走影视站。
bool isJavCodeKeyword(String kw) =>
    RegExp(r'^[A-Za-z]{2,6}-\d{2,5}$').hasMatch(kw.trim());

String _normCode(String v) => v.toLowerCase().replaceAll(RegExp(r'[-_ .]'), '');

/// 迅雷字幕 API 解析（纯函数，2026-12-09 实探 200 JSON）：
/// data[].url 直链 srt/ass；接口模糊匹配会回无关片，按番号
/// 归一化过滤（name/simple_name 须含番号）。
List<OnlineSubtitle> parseXunleiSearch(String jsonText, String code) {
  final out = <OnlineSubtitle>[];
  try {
    final data = jsonDecode(jsonText);
    final list = data is Map ? data['data'] : null;
    if (list is! List) return out;
    final want = _normCode(code);
    for (final item in list) {
      if (item is! Map) continue;
      final url = '${item['url'] ?? ''}';
      final name = '${item['name'] ?? ''}';
      final simple = '${item['simple_name'] ?? ''}';
      if (!RegExp(
        r'\.(srt|ass|ssa|vtt)$',
        caseSensitive: false,
      ).hasMatch(url)) {
        continue;
      }
      if (!_normCode('$name $simple').contains(want)) continue;
      final langs = item['languages'];
      out.add(
        OnlineSubtitle(
          site: SubtitleSite.xunlei,
          id: '${item['cid'] ?? url.hashCode}',
          title: name.isEmpty ? code : name,
          lang: langs is List ? langs.join('/') : '',
          format: '${item['ext'] ?? ''}',
          downloadUrl: url,
        ),
      );
    }
  } catch (_) {}
  return out;
}

/// 字幕猫搜索页解析（纯函数，实探通）：详情页 subs/{id}/{name}.html。
List<String> parseCatSearchPages(String html) {
  final seen = <String>{};
  return [
    for (final m in RegExp(r'href="([^"]*subs/[^"]+\.html)"').allMatches(html))
      if (seen.add(m.group(1)!)) m.group(1)!,
  ];
}

/// 文本里是否真出现该番号（归一化包含：去分隔符大写后比
/// 等价键集合任一键）。字幕核对的番号证据只认这种真出现，
/// 不认我们自己拼进标题的番号。
bool subtitleTextContainsCode(String text, String code) {
  if (text.isEmpty || code.trim().isEmpty) return false;
  // 先逐 token 按等价键互认（SSIS-001 与 SSIS001、001SSIS-001
  // 都认同一部）；规范键去前导零（SSIS1）不能拿去子串匹配
  // SSIS001，必漏。
  for (final m in RegExp(r'[A-Za-z0-9]+(?:[-_ ][A-Za-z0-9]+)*')
      .allMatches(text)) {
    if (avCodesMatch(m.group(0)!, code)) return true;
  }
  final hay = text.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  final cleaned = code.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  if (cleaned.isNotEmpty && hay.contains(cleaned)) return true;
  return avCodeMatchKeys(code).any((key) => key.isNotEmpty && hay.contains(key));
}

/// 字幕猫详情页解析（纯函数，实探 srt 直链 200 中文）：/subs/{id}/*.srt，
/// zh-CN 标简体、zh-TW 标繁体。核对（2026-12-24 用户令拿番号
/// 核对字幕）：文件名不含番号的条目整条丢——搜索页前几条详情
/// 可能是别的片，旧口径照单全收会把别片字幕挂上来。
List<OnlineSubtitle> parseCatDetail(String html, String code) {
  final out = <OnlineSubtitle>[];
  final seen = <String>{};
  for (final m in RegExp(r'href="(/subs/\d+/([^"]+)\.srt)"').allMatches(html)) {
    final path = m.group(1)!;
    if (!seen.add(path)) continue;
    final name = Uri.decodeComponent(m.group(2)!);
    if (!subtitleTextContainsCode(name, code)) continue;
    out.add(
      OnlineSubtitle(
        site: SubtitleSite.cat,
        id: path,
        title: '$code $name',
        lang: name.contains('zh-CN')
            ? '简体'
            : name.contains('zh-TW')
            ? '繁体'
            : '',
        format: 'SRT',
        downloadUrl: 'https://www.subtitlecat.com$path',
      ),
    );
  }
  return out;
}

/// AVSub 搜索页解析（纯函数，实探通）：/movie{id}/{slug} 详情链，
/// slug 须含番号归一化（防模糊命中）。
List<String> parseAvsubSearchMovies(String html, String code) {
  final want = _normCode(code);
  final seen = <String>{};
  return [
    for (final m in RegExp(r'href="(/movie\d+/[^"#]+)"').allMatches(html))
      if (_normCode(m.group(1)!).contains(want) && seen.add(m.group(1)!))
        m.group(1)!,
  ];
}

/// AVSub 详情页解析（纯函数）：/movie{id}/{slug}/subtitles/{lang}/{subid}。
List<OnlineSubtitle> parseAvsubDetail(String html, String code) {
  const langNames = {
    'zh': '简体',
    'cn': '简体',
    'tw': '繁体',
    'en': '英文',
    'ja': '日文',
    'ko': '韩文',
    'th': '泰文',
  };
  final out = <OnlineSubtitle>[];
  final seen = <String>{};
  for (final m in RegExp(
    r'href="(/movie\d+/[^/"]+/subtitles/([a-z]{2})/(\d+))"',
  ).allMatches(html)) {
    if (!seen.add(m.group(3)!)) continue;
    out.add(
      OnlineSubtitle(
        site: SubtitleSite.avsub,
        id: m.group(3)!,
        title: '$code [${m.group(2)!.toUpperCase()}]',
        lang: langNames[m.group(2)] ?? m.group(2)!.toUpperCase(),
        format: 'SRT',
        downloadUrl: 'https://www.avsubtitles.com${m.group(1)}',
      ),
    );
  }
  return out;
}

/// JavSub 搜索页解析（纯函数；沙箱被 CF 403 挡，手机侧待验）：
/// /subtitle(s)/{id} 详情链，下载时再解析直链。核对
/// （2026-12-24 用户令）：链接本身或链接周边文本须真出现
/// 番号才收——旧口径搜到什么收什么，模糊命中别片也挂。
List<OnlineSubtitle> parseJavsubSearch(String html, String code) {
  final out = <OnlineSubtitle>[];
  final seen = <String>{};
  for (final m in RegExp(
    r'href="(/subtitles?/[A-Za-z0-9_-]+)"',
  ).allMatches(html)) {
    if (!seen.add(m.group(1)!)) continue;
    // 只看链接本身与紧随其后的文本：往前看会把上一条的
    // 番号算到这一条头上，别片条目蒙混过关。
    final segEnd = (m.end + 400).clamp(0, html.length);
    if (!subtitleTextContainsCode(
      '${m.group(1)} ${html.substring(m.end, segEnd)}',
      code,
    )) {
      continue;
    }
    out.add(
      OnlineSubtitle(
        site: SubtitleSite.javsub,
        id: m.group(1)!,
        title: '$code · JavSub',
        format: 'SRT',
        downloadUrl: 'https://javsub.ai${m.group(1)}',
      ),
    );
    if (out.length >= 12) break;
  }
  return out;
}

/// 一条字幕 cue。
class SubtitleCue {
  const SubtitleCue(this.start, this.end, this.text);
  final Duration start;
  final Duration end;
  final String text;
}

Duration _parseTime(String raw) {
  final m = RegExp(r'(\d+):(\d{2}):(\d{2})[,.](\d{1,3})')
      .firstMatch(raw.trim());
  if (m == null) return Duration.zero;
  final ms = m.group(4)!.padRight(3, '0');
  return Duration(
    hours: int.parse(m.group(1)!),
    minutes: int.parse(m.group(2)!),
    seconds: int.parse(m.group(3)!),
    milliseconds: int.parse(ms),
  );
}

String _cleanCueText(String raw) => raw
    .replaceAll(RegExp(r'\{[^}]*\}'), '')
    .replaceAll(RegExp(r'<[^>]+>'), '')
    .replaceAll(r'\N', '\n')
    .replaceAll(r'\n', '\n')
    .trim();

/// SRT/VTT 解析（纯函数）。
List<SubtitleCue> parseSrtCues(String content) {
  final cues = <SubtitleCue>[];
  final blocks = content.replaceAll('\r\n', '\n').split(RegExp(r'\n\s*\n'));
  for (final block in blocks) {
    final lines = block.trim().split('\n');
    final timeIdx = lines.indexWhere((l) => l.contains('-->'));
    if (timeIdx < 0) continue;
    final parts = lines[timeIdx].split('-->');
    if (parts.length != 2) continue;
    final text = _cleanCueText(lines.sublist(timeIdx + 1).join('\n'));
    if (text.isEmpty) continue;
    cues.add(SubtitleCue(_parseTime(parts[0]), _parseTime(parts[1]), text));
  }
  cues.sort((a, b) => a.start.compareTo(b.start));
  return cues;
}

/// ASS/SSA 解析（纯函数）：Dialogue 行，字段序按 Format 行认，
/// 缺省 Start,End,Text 在 1,2,9 位（常见序）。
List<SubtitleCue> parseAssCues(String content) {
  final cues = <SubtitleCue>[];
  var startIdx = 1, endIdx = 2, textIdx = 9;
  for (final rawLine in content.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.toLowerCase().startsWith('format:')) {
      final fields = line
          .substring(7)
          .split(',')
          .map((e) => e.trim().toLowerCase())
          .toList();
      final s = fields.indexOf('start');
      final e = fields.indexOf('end');
      final t = fields.indexOf('text');
      if (s >= 0) startIdx = s;
      if (e >= 0) endIdx = e;
      if (t >= 0) textIdx = t;
      continue;
    }
    if (!line.toLowerCase().startsWith('dialogue:')) continue;
    final body = line.substring(9);
    // Text 字段可含逗号：按 textIdx 切，前段逐字段、余下整段。
    final parts = <String>[];
    var rest = body;
    for (var i = 0; i < textIdx; i++) {
      final comma = rest.indexOf(',');
      if (comma < 0) break;
      parts.add(rest.substring(0, comma));
      rest = rest.substring(comma + 1);
    }
    parts.add(rest);
    if (parts.length <= textIdx ||
        parts.length <= startIdx ||
        parts.length <= endIdx) {
      continue;
    }
    final text = _cleanCueText(parts[textIdx]);
    if (text.isEmpty) continue;
    cues.add(
      SubtitleCue(_parseTime(parts[startIdx]), _parseTime(parts[endIdx]), text),
    );
  }
  cues.sort((a, b) => a.start.compareTo(b.start));
  return cues;
}

/// 按扩展名分流解析字幕文本；认不出返回空。
List<SubtitleCue> parseSubtitleCues(String fileName, String content) {
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.ass') || lower.endsWith('.ssa')) {
    return parseAssCues(content);
  }
  return parseSrtCues(content);
}

/// UTF-16 解码（手写，含代理对直通）：[littleEndian] 定字节序，
/// 奇数尾字节丢弃，BOM 字符剥掉。
String _decodeUtf16(List<int> bytes, {required bool littleEndian}) {
  final units = <int>[];
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    units.add(
      littleEndian
          ? bytes[i] | (bytes[i + 1] << 8)
          : (bytes[i] << 8) | bytes[i + 1],
    );
  }
  var text = String.fromCharCodes(units);
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  return text;
}

/// 无 BOM 的 UTF-16 嗅探：文本字节里本不该有 0x00（UTF-8/GBK/
/// latin1 字幕都不会），ASCII 字符在 UTF-16 里一半字节为 0，
/// 奇偶位零字节分布一边倒即判定字节序。返回 true=LE、false=BE、
/// null=不像 UTF-16。
bool? _sniffUtf16(List<int> bytes) {
  if (bytes.length < 8) return null;
  final sample = bytes.length < 4096 ? bytes.length : 4096;
  var evenZero = 0, oddZero = 0;
  for (var i = 0; i < sample; i++) {
    if (bytes[i] != 0) continue;
    if (i.isEven) {
      evenZero++;
    } else {
      oddZero++;
    }
  }
  // LE：ASCII 的高字节在奇数位；BE 反之。要求零字节够多且一边倒，
  // 防二进制垃圾误判。
  if (oddZero >= 8 && oddZero > evenZero * 3) return true;
  if (evenZero >= 8 && evenZero > oddZero * 3) return false;
  return null;
}

/// GB18030 双字节段判定+解码：走树内 GBK 解码表（gbk_codec，
/// GB18030 双字节区与 GBK 同表）；四字节生僻字序列（81-FE,
/// 30-39, 81-FE, 30-39）无现成表，降级为单个替换符整段吞掉，
/// 不让尾字节漏成 ASCII 数字垃圾（不为此引大依赖，报告标注）。
/// 返回 null 表示不像 GBK/GB18030（高字节不成对或成对太少，
/// 多半是 latin1 西文，交回兜底，防 café 类文本被误吞成汉字）。
String? _tryDecodeGb18030(List<int> bytes) {
  var pairs = 0, invalid = 0, i = 0;
  while (i < bytes.length) {
    final b = bytes[i];
    if (b < 0x80) {
      i++;
      continue;
    }
    if (b == 0x80) {
      i++; // GBK 的 € 单字节。
      continue;
    }
    // GB18030 四字节序列。
    if (b >= 0x81 &&
        b <= 0xFE &&
        i + 3 < bytes.length &&
        bytes[i + 1] >= 0x30 &&
        bytes[i + 1] <= 0x39 &&
        bytes[i + 2] >= 0x81 &&
        bytes[i + 2] <= 0xFE &&
        bytes[i + 3] >= 0x30 &&
        bytes[i + 3] <= 0x39) {
      pairs++;
      i += 4;
      continue;
    }
    final trail = i + 1 < bytes.length ? bytes[i + 1] : -1;
    final validTrail =
        (trail >= 0x40 && trail <= 0x7E) || (trail >= 0x80 && trail <= 0xFE);
    if (b >= 0x81 && b <= 0xFE && validTrail) {
      pairs++;
      i += 2;
    } else {
      invalid++;
      i++;
    }
  }
  if (invalid > 0 || pairs < 2) return null;
  // 解码：四字节段换替换符，其余整段交 GBK 表。
  final out = StringBuffer();
  var runStart = 0;
  i = 0;
  while (i < bytes.length) {
    final b = bytes[i];
    final isFourByte =
        b >= 0x81 &&
        b <= 0xFE &&
        i + 3 < bytes.length &&
        bytes[i + 1] >= 0x30 &&
        bytes[i + 1] <= 0x39 &&
        bytes[i + 2] >= 0x81 &&
        bytes[i + 2] <= 0xFE &&
        bytes[i + 3] >= 0x30 &&
        bytes[i + 3] <= 0x39;
    if (!isFourByte) {
      i++;
      continue;
    }
    if (i > runStart) out.write(gbkDecode(bytes.sublist(runStart, i)));
    out.writeCharCode(0xFFFD);
    i += 4;
    runStart = i;
  }
  if (bytes.length > runStart) {
    out.write(gbkDecode(bytes.sublist(runStart)));
  }
  return out.toString();
}

/// 字幕文本解码探测（顺序定版）：BOM（UTF-8/UTF-16LE/BE）→
/// UTF-8 严格 → UTF-16LE/BE 嗅探 → GB18030（GBK 表+四字节
/// 降级）→ latin1 兜底。无 BOM 的 UTF-16 里 ASCII 段字节对
/// UTF-8 严格解码「合法」但满是 NUL，含 NUL 即判不是 UTF-8
/// 文本、落到 UTF-16 嗅探，否则探测序会把 UTF-16 吞掉。
String decodeSubtitleBytes(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return utf8.decode(bytes.sublist(3), allowMalformed: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _decodeUtf16(bytes.sublist(2), littleEndian: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _decodeUtf16(bytes.sublist(2), littleEndian: false);
  }
  try {
    final text = utf8.decode(bytes);
    if (!text.contains('\x00')) return text;
  } catch (_) {}
  final utf16Le = _sniffUtf16(bytes);
  if (utf16Le != null) {
    final text = _decodeUtf16(bytes, littleEndian: utf16Le);
    if (!text.contains('\x00')) return text;
  }
  final gb = _tryDecodeGb18030(bytes);
  if (gb != null) return gb;
  return latin1.decode(bytes);
}

/// 从下载包字节里挑字幕文件（纯函数）：zip 解包挑
/// srt/ass/ssa/vtt（简体优先），裸字幕文件直认；rar/7z 抛
/// [SubtitlePackException] 明说。
class SubtitlePackException implements Exception {
  SubtitlePackException(this.message);
  final String message;
  @override
  String toString() => message;
}

({String name, List<int> bytes}) pickSubtitleFromPack(
  List<int> bytes,
  String fileName,
) {
  final lower = fileName.toLowerCase();
  bool isSub(String n) =>
      n.endsWith('.srt') ||
      n.endsWith('.ass') ||
      n.endsWith('.ssa') ||
      n.endsWith('.vtt');
  if (isSub(lower)) return (name: fileName, bytes: bytes);
  final isZip = bytes.length > 4 && bytes[0] == 0x50 && bytes[1] == 0x4B;
  if (isZip || lower.endsWith('.zip')) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final subs = archive.files
        .where((f) => f.isFile && isSub(f.name.toLowerCase()))
        .toList();
    if (subs.isEmpty) {
      throw SubtitlePackException('压缩包里没有 srt/ass 字幕文件');
    }
    subs.sort((a, b) {
      int score(String n) =>
          (n.contains('简') || n.toLowerCase().contains('chs')) ? 0 : 1;
      return score(a.name).compareTo(score(b.name));
    });
    final picked = subs.first;
    return (name: picked.name, bytes: picked.content as List<int>);
  }
  if (lower.endsWith('.rar') ||
      lower.endsWith('.7z') ||
      (bytes.length > 4 && bytes[0] == 0x52 && bytes[1] == 0x61)) {
    throw SubtitlePackException('rar/7z 包暂不能直解，换一条 zip 的或本地导入');
  }
  throw SubtitlePackException('不是可识别的字幕包');
}

/// 当前挂载的外挂字幕（在线下载/本地导入共用）：播放器字幕层
/// 监听它按位置渲染。开关/延迟/字号随挂载一起走。
class MountedSubtitle {
  const MountedSubtitle({
    required this.name,
    required this.cues,
    this.enabled = true,
    this.delayMs = 0,
    this.fontScale = 1.0,
    this.sourceId = '',
    this.cacheFile = '',
    this.localPath = '',
    this.contentText = '',
    this.fileName = '',
  });

  final String name;
  final List<SubtitleCue> cues;
  final bool enabled;

  /// 延迟微调（毫秒，正=字幕延后）。
  final int delayMs;
  final double fontScale;

  /// 选中字幕源标识（快照恢复用）：在线 `online:{站}:{id}`、
  /// 本地 `local:{文件名}`、缓存直挂沿用落缓存时的标识。
  final String sourceId;

  /// 在线字幕缓存文件名（online_subtitles 目录下），换集/重进
  /// 按快照重挂时读它，MPV 页按它拼 file:// 外挂轨；本地导入为空。
  final String cacheFile;

  /// 本地导入文件路径，换集/重进按快照重挂时读它，MPV 页
  /// 按它拼 file:// 外挂轨；在线为空。
  final String localPath;

  /// 字幕原文（解码后文本）与原文件名：核对通过后整份写入
  /// 本机字幕库（见 [SubtitleLibrary]），下次同番号直接从库
  /// 挂、不再联网搜。旧路径构造时可空，空则不入库。
  final String contentText;
  final String fileName;

  MountedSubtitle copyWith({bool? enabled, int? delayMs, double? fontScale}) {
    return MountedSubtitle(
      name: name,
      cues: cues,
      enabled: enabled ?? this.enabled,
      delayMs: delayMs ?? this.delayMs,
      fontScale: fontScale ?? this.fontScale,
      sourceId: sourceId,
      cacheFile: cacheFile,
      localPath: localPath,
      contentText: contentText,
      fileName: fileName,
    );
  }

  /// 位置 [position] 处应显示的文本（已含延迟）；无则空串。
  String textAt(Duration position) {
    if (!enabled || cues.isEmpty) return '';
    final t = position - Duration(milliseconds: delayMs);
    // 二分找最后一条 start<=t。
    var lo = 0, hi = cues.length - 1, idx = -1;
    while (lo <= hi) {
      final mid = (lo + hi) ~/ 2;
      if (cues[mid].start <= t) {
        idx = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    if (idx < 0) return '';
    final cue = cues[idx];
    return t <= cue.end ? cue.text : '';
  }
}

/// 全局挂载点：字幕菜单写入，播放器字幕层监听。
final ValueNotifier<MountedSubtitle?> mountedSubtitle =
    ValueNotifier<MountedSubtitle?>(null);

/// 在线字幕缓存文件名（落缓存与快照重挂共用同一拼法）。
String cacheFileNameFor(OnlineSubtitle sub, String fileName) =>
    '${sub.site.name}_${sub.id}_$fileName'.replaceAll(RegExp(r'[^\w.\-]'), '_');

/// 一个视频站点的字幕快照：偏移/开关/字号 + 选中字幕源标识
/// （在线站+id 或本地文件名）+ 重挂凭据（缓存文件名/本地路径）
/// + 当时片名关键词。换集/重进同站时恢复：同片按凭据重挂文件，
/// 异片只把偏移等设置套到新挂字幕上（旧片文件不串到新片）。
class SubtitleSiteSnapshot {
  const SubtitleSiteSnapshot({
    this.delayMs = 0,
    this.fontScale = 1.0,
    this.enabled = true,
    this.sourceId = '',
    this.sourceName = '',
    this.cacheFile = '',
    this.localPath = '',
    this.keyword = '',
    this.updatedAtMs = 0,
  });

  final int delayMs;
  final double fontScale;
  final bool enabled;
  final String sourceId;
  final String sourceName;
  final String cacheFile;
  final String localPath;
  final String keyword;
  final int updatedAtMs;

  bool get hasSource => sourceId.isNotEmpty;

  /// 把快照的偏移/开关/字号套到一份已挂字幕上（源标识不动）。
  MountedSubtitle applyTo(MountedSubtitle mounted) => mounted.copyWith(
    delayMs: delayMs,
    fontScale: fontScale,
    enabled: enabled,
  );

  SubtitleSiteSnapshot copyWith({
    int? delayMs,
    double? fontScale,
    bool? enabled,
    String? sourceId,
    String? sourceName,
    String? cacheFile,
    String? localPath,
    String? keyword,
    int? updatedAtMs,
  }) => SubtitleSiteSnapshot(
    delayMs: delayMs ?? this.delayMs,
    fontScale: fontScale ?? this.fontScale,
    enabled: enabled ?? this.enabled,
    sourceId: sourceId ?? this.sourceId,
    sourceName: sourceName ?? this.sourceName,
    cacheFile: cacheFile ?? this.cacheFile,
    localPath: localPath ?? this.localPath,
    keyword: keyword ?? this.keyword,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toJson() => {
    'delayMs': delayMs,
    'fontScale': fontScale,
    'enabled': enabled,
    'sourceId': sourceId,
    'sourceName': sourceName,
    'cacheFile': cacheFile,
    'localPath': localPath,
    'keyword': keyword,
    'updatedAtMs': updatedAtMs,
  };

  static SubtitleSiteSnapshot fromJson(Map<dynamic, dynamic> json) =>
      SubtitleSiteSnapshot(
        delayMs: (json['delayMs'] as num?)?.toInt() ?? 0,
        fontScale: (json['fontScale'] as num?)?.toDouble() ?? 1.0,
        enabled: json['enabled'] as bool? ?? true,
        sourceId: '${json['sourceId'] ?? ''}',
        sourceName: '${json['sourceName'] ?? ''}',
        cacheFile: '${json['cacheFile'] ?? ''}',
        localPath: '${json['localPath'] ?? ''}',
        keyword: '${json['keyword'] ?? ''}',
        updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// 字幕偏移按站记忆（Momomo79 行为落壳，自写）：每个视频站点
/// （引擎站 id / 海阔 programId / 平台剧 'platform'）一份快照，
/// SharedPreferences 持久化。进集/换集调 [restoreForSite]，
/// 用户改偏移/换字幕/卸载时调 [recordMounted]/[clearSource]。
class SubtitleSiteMemory {
  SubtitleSiteMemory._();

  static const _prefsKey = 'subtitle_site_memory_v1';

  /// 快照封顶站数，超了按 updatedAtMs 淘汰最旧。
  static const maxSites = 64;

  /// 当前播放所在站点 key（播放页进集/换集时写入）；字幕菜单
  /// 改偏移时按它落盘。详情预取不知站点，不写。
  static String currentSiteKey = '';

  static Map<String, SubtitleSiteSnapshot>? _cache;

  @visibleForTesting
  static void resetForTest() {
    _cache = null;
    currentSiteKey = '';
  }

  static Map<String, SubtitleSiteSnapshot> decodeMap(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final data = jsonDecode(raw);
      if (data is Map) {
        return {
          for (final e in data.entries)
            if (e.value is Map)
              '${e.key}': SubtitleSiteSnapshot.fromJson(e.value as Map),
        };
      }
    } catch (_) {}
    return {};
  }

  static String encodeMap(Map<String, SubtitleSiteSnapshot> map) =>
      jsonEncode({for (final e in map.entries) e.key: e.value.toJson()});

  /// 淘汰到封顶以内（纯函数）：留 updatedAtMs 最新的 [maxSites] 站。
  static Map<String, SubtitleSiteSnapshot> prune(
    Map<String, SubtitleSiteSnapshot> map,
  ) {
    if (map.length <= maxSites) return map;
    final entries = map.entries.toList()
      ..sort((a, b) => b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
    return {for (final e in entries.take(maxSites)) e.key: e.value};
  }

  static Future<Map<String, SubtitleSiteSnapshot>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    var map = <String, SubtitleSiteSnapshot>{};
    try {
      final sp = await SharedPreferences.getInstance();
      map = decodeMap(sp.getString(_prefsKey));
    } catch (_) {}
    return _cache = map;
  }

  static Future<void> _save() async {
    final map = _cache;
    if (map == null) return;
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_prefsKey, encodeMap(map));
    } catch (_) {}
  }

  static Future<SubtitleSiteSnapshot?> snapshotFor(String siteKey) async {
    if (siteKey.isEmpty) return null;
    return (await _load())[siteKey];
  }

  /// 记录一份挂载状态到站点快照：偏移/开关/字号/源标识/重挂
  /// 凭据全量取自 [mounted]，[keyword] 空时保留旧快照的。
  /// siteKey 空取 [currentSiteKey]，仍空则不记（详情预取）。
  static Future<void> recordMounted(
    MountedSubtitle mounted, {
    String siteKey = '',
    String keyword = '',
  }) async {
    final key = siteKey.isNotEmpty ? siteKey : currentSiteKey;
    if (key.isEmpty) return;
    final map = await _load();
    final old = map[key];
    map[key] = SubtitleSiteSnapshot(
      delayMs: mounted.delayMs,
      fontScale: mounted.fontScale,
      enabled: mounted.enabled,
      sourceId: mounted.sourceId,
      sourceName: mounted.name,
      cacheFile: mounted.cacheFile,
      localPath: mounted.localPath,
      keyword: keyword.isNotEmpty ? keyword : (old?.keyword ?? ''),
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _cache = prune(map);
    await _save();
  }

  /// 用户卸载字幕：清源标识与重挂凭据（换集不再自动重挂回来），
  /// 偏移/字号保留——按站偏移记忆不随卸载丢。
  static Future<void> clearSource({String siteKey = ''}) async {
    final key = siteKey.isNotEmpty ? siteKey : currentSiteKey;
    if (key.isEmpty) return;
    final map = await _load();
    final old = map[key];
    if (old == null) return;
    map[key] = old.copyWith(
      sourceId: '',
      sourceName: '',
      cacheFile: '',
      localPath: '',
      enabled: true,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await _save();
  }

  /// 进集/换集恢复：记当前站点；已有挂载只套偏移/开关/字号；
  /// 无挂载且快照关键词与当前片一致时，按缓存文件/本地路径
  /// 重挂选中字幕。异片不重挂旧文件。失败静默返回 false。
  /// [cacheDirPath] 仅测试注入，生产走应用支持目录。
  static Future<bool> restoreForSite(
    String siteKey, {
    String keyword = '',
    String? cacheDirPath,
  }) async {
    if (siteKey.isEmpty) return false;
    currentSiteKey = siteKey;
    final snap = await snapshotFor(siteKey);
    if (snap == null) return false;
    var mounted = mountedSubtitle.value;
    if (mounted != null &&
        keyword.isNotEmpty &&
        AutoSubtitle._mountedKeyword.isNotEmpty &&
        AutoSubtitle._mountedKeyword != keyword) {
      // 换片进播放页：上一部的字幕不许串到这一部（启动播放就
      // 显示上一部字幕定根），先清掉再走同片快照重挂判定。
      mountedSubtitle.value = null;
      AutoSubtitle._mountedKeyword = '';
      mounted = null;
    }
    if (mounted != null) {
      mountedSubtitle.value = snap.applyTo(mounted);
      if (keyword.isNotEmpty && keyword == snap.keyword) {
        AutoSubtitle._mountedKeyword = keyword;
      }
      return true;
    }
    if (!snap.hasSource || keyword.isEmpty || keyword != snap.keyword) {
      return false;
    }
    try {
      final String path;
      final String fileName;
      if (snap.cacheFile.isNotEmpty) {
        final dirPath =
            cacheDirPath ??
            '${(await getApplicationSupportDirectory()).path}/online_subtitles';
        path = '$dirPath/${snap.cacheFile}';
        fileName = snap.cacheFile;
      } else if (snap.localPath.isNotEmpty) {
        path = snap.localPath;
        fileName = path.split(Platform.pathSeparator).last;
      } else {
        return false;
      }
      final file = File(path);
      if (!await file.exists()) return false;
      final picked = pickSubtitleFromPack(await file.readAsBytes(), fileName);
      final contentText = decodeSubtitleBytes(picked.bytes);
      final cues = parseSubtitleCues(picked.name, contentText);
      if (cues.isEmpty) return false;
      mountedSubtitle.value = MountedSubtitle(
        name: snap.sourceName.isNotEmpty ? snap.sourceName : keyword,
        cues: cues,
        enabled: snap.enabled,
        delayMs: snap.delayMs,
        fontScale: snap.fontScale,
        sourceId: snap.sourceId,
        cacheFile: snap.cacheFile,
        localPath: snap.localPath,
        contentText: contentText,
        fileName: picked.name,
      );
      AutoSubtitle._mountedKeyword = keyword;
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// 三站搜索+下载服务。网络失败逐站吞掉、汇总其余站结果；
/// 全失败抛错给 UI 明说。
class OnlineSubtitleService {
  OnlineSubtitleService({http.Client? client})
    : _client = client ?? http.Client();

  final http.Client _client;

  Future<String> _get(String url, {String referer = ''}) async {
    final resp = await _client
        .get(
          Uri.parse(url),
          headers: {
            'User-Agent': _ua,
            if (referer.isNotEmpty) 'Referer': referer,
          },
        )
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw SubtitlePackException('HTTP ${resp.statusCode}');
    }
    return decodeSubtitleBytes(resp.bodyBytes);
  }

  /// 并发搜索，任一站失败不拖累其余。番号走番号源
  /// （字幕猫/AVSub/JavSub/迅雷），片名走三影视站。
  Future<List<OnlineSubtitle>> searchAll(String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final futures = isJavCodeKeyword(kw)
        ? [
            _searchCat(kw).catchError((_) => const <OnlineSubtitle>[]),
            _searchAvsub(kw).catchError((_) => const <OnlineSubtitle>[]),
            _searchJavsub(kw).catchError((_) => const <OnlineSubtitle>[]),
            _searchXunlei(kw).catchError((_) => const <OnlineSubtitle>[]),
          ]
        : [
            _searchAssrt(kw).catchError((_) => const <OnlineSubtitle>[]),
            _searchSubhd(kw).catchError((_) => const <OnlineSubtitle>[]),
            _searchZimuku(kw).catchError((_) => const <OnlineSubtitle>[]),
          ];
    final results = await Future.wait(futures);
    return [for (final r in results) ...r];
  }

  Future<List<OnlineSubtitle>> _searchXunlei(String code) async {
    final text = await _get(
      'https://api-shoulei-ssl.xunlei.com/oracle/subtitle'
      '?name=${Uri.encodeQueryComponent(code)}',
    );
    return parseXunleiSearch(text, code);
  }

  Future<List<OnlineSubtitle>> _searchCat(String code) async {
    final html = await _get(
      'https://www.subtitlecat.com/index.php'
      '?search=${Uri.encodeQueryComponent(code)}',
    );
    final pages = parseCatSearchPages(html).take(3);
    final out = <OnlineSubtitle>[];
    for (final page in pages) {
      try {
        final url = page.startsWith('http')
            ? page
            : 'https://www.subtitlecat.com/$page';
        final detailHtml = await _get(url);
        // 详情页整页须真出现番号才收它的字幕（搜索模糊命中
        // 别片时整页丢，不把别片字幕挂到本片）。
        if (!subtitleTextContainsCode(detailHtml, code)) continue;
        out.addAll(parseCatDetail(detailHtml, code));
      } catch (_) {}
    }
    // 只留番号相关（详情页含多语言同片，标题带番号即可）。
    return out;
  }

  Future<List<OnlineSubtitle>> _searchAvsub(String code) async {
    final html = await _get(
      'https://www.avsubtitles.com/search_results.php'
      '?search=${Uri.encodeQueryComponent(code)}',
    );
    final movies = parseAvsubSearchMovies(html, code);
    if (movies.isEmpty) return const [];
    final detail = await _get('https://www.avsubtitles.com${movies.first}');
    return parseAvsubDetail(detail, code);
  }

  Future<List<OnlineSubtitle>> _searchJavsub(String code) async {
    final html = await _get(
      'https://javsub.ai/search?q=${Uri.encodeQueryComponent(code)}',
    );
    if (html.contains('Attention Required')) {
      throw SubtitlePackException('JavSub 被 Cloudflare 挡');
    }
    return parseJavsubSearch(html, code);
  }

  Future<List<OnlineSubtitle>> _searchAssrt(String kw) async {
    final html = await _get(
      'https://assrt.net/sub/?searchword=${Uri.encodeQueryComponent(kw)}',
    );
    return parseAssrtSearch(html);
  }

  Future<List<OnlineSubtitle>> _searchSubhd(String kw) async {
    final html = await _get(
      'https://subhd.tv/search/${Uri.encodeComponent(kw)}',
    );
    return parseSubhdSearch(html);
  }

  Future<List<OnlineSubtitle>> _searchZimuku(String kw) async {
    final html = await _get(
      'https://zimuku.org/search?q=${Uri.encodeQueryComponent(kw)}',
    );
    if (html.contains('验证码')) {
      throw SubtitlePackException('字幕库要过验证码');
    }
    return parseZimukuSearch(html);
  }

  /// 下载一条结果并解析成 cues；同时落缓存文件供下次同片直挂。
  Future<MountedSubtitle> download(
    OnlineSubtitle sub, {
    String keyword = '',
  }) async {
    if (sub.site == SubtitleSite.avsub) {
      return _downloadAvsub(sub, keyword: keyword);
    }
    if (sub.site == SubtitleSite.javsub) {
      return _downloadJavsub(sub, keyword: keyword);
    }
    final url = await _resolveDownloadUrl(sub);
    final resp = await _client
        .get(
          Uri.parse(url),
          headers: {
            'User-Agent': _ua,
            'Referer': switch (sub.site) {
              SubtitleSite.assrt => 'https://assrt.net/',
              SubtitleSite.subhd => 'https://subhd.tv/a/${sub.id}',
              SubtitleSite.zimuku => 'https://zimuku.org/',
              SubtitleSite.avsub => 'https://www.avsubtitles.com/',
              SubtitleSite.javsub => 'https://javsub.ai/',
              SubtitleSite.xunlei => 'https://www.xunlei.com/',
              SubtitleSite.cat => 'https://www.subtitlecat.com/',
            },
          },
        )
        .timeout(const Duration(seconds: 60));
    if (resp.statusCode != 200) {
      throw SubtitlePackException('下载失败 HTTP ${resp.statusCode}');
    }
    final fileName = Uri.parse(url).pathSegments.isEmpty
        ? 'subtitle.zip'
        : Uri.parse(url).pathSegments.last;
    final picked = pickSubtitleFromPack(resp.bodyBytes, fileName);
    final contentText = decodeSubtitleBytes(picked.bytes);
    final cues = parseSubtitleCues(picked.name, contentText);
    if (cues.isEmpty) {
      throw SubtitlePackException('字幕文件解析不出内容');
    }
    unawaited(_cacheSubtitle(sub, picked.name, picked.bytes, keyword: keyword));
    return MountedSubtitle(
      name: sub.label,
      cues: cues,
      sourceId: 'online:${sub.site.name}:${sub.id}',
      cacheFile: cacheFileNameFor(sub, picked.name),
      contentText: contentText,
      fileName: picked.name,
    );
  }

  /// AVSub 下载（实探通）：字幕页取 revid → download_page →
  /// 等倒计时 → download_sub 回 zip；须带 cookie 会话。
  Future<MountedSubtitle> _downloadAvsub(
    OnlineSubtitle sub, {
    String keyword = '',
  }) async {
    final cookies = <String, String>{};
    Future<http.Response> req(String url, {String referer = ''}) async {
      final resp = await _client
          .get(
            Uri.parse(url),
            headers: {
              'User-Agent': _ua,
              if (referer.isNotEmpty) 'Referer': referer,
              if (cookies.isNotEmpty)
                'Cookie': cookies.entries
                    .map((e) => '${e.key}=${e.value}')
                    .join('; '),
            },
          )
          .timeout(const Duration(seconds: 30));
      final setCookie = resp.headers['set-cookie'];
      if (setCookie != null) {
        for (final part in setCookie.split(RegExp(r',(?=[^;]+?=)'))) {
          final kv = part.split(';').first.split('=');
          if (kv.length >= 2) cookies[kv[0].trim()] = kv.sublist(1).join('=');
        }
      }
      return resp;
    }

    final page = await req(sub.downloadUrl);
    final html = decodeSubtitleBytes(page.bodyBytes);
    final revid = RegExp(r'name="revid" value="(\d+)"')
        .firstMatch(html)
        ?.group(1);
    if (revid == null) throw SubtitlePackException('AVSub 取不到下载参数');
    final dlPage =
        'https://www.avsubtitles.com/download_page.php?subid=${sub.id}&revid=$revid';
    await req(dlPage, referer: sub.downloadUrl);
    await Future<void>.delayed(const Duration(seconds: 6));
    final resp = await req(
      'https://www.avsubtitles.com/download_sub.php?subid=${sub.id}&revid=$revid',
      referer: dlPage,
    );
    if (resp.statusCode != 200) {
      throw SubtitlePackException('AVSub 下载失败 HTTP ${resp.statusCode}');
    }
    final picked = pickSubtitleFromPack(resp.bodyBytes, 'avsub.zip');
    final contentText = decodeSubtitleBytes(picked.bytes);
    final cues = parseSubtitleCues(picked.name, contentText);
    if (cues.isEmpty) throw SubtitlePackException('字幕文件解析不出内容');
    unawaited(_cacheSubtitle(sub, picked.name, picked.bytes, keyword: keyword));
    return MountedSubtitle(
      name: sub.label,
      cues: cues,
      sourceId: 'online:${sub.site.name}:${sub.id}',
      cacheFile: cacheFileNameFor(sub, picked.name),
      contentText: contentText,
      fileName: picked.name,
    );
  }

  /// JavSub 下载（未验：沙箱 CF 挡）：详情页找 srt/zip 直链。
  Future<MountedSubtitle> _downloadJavsub(
    OnlineSubtitle sub, {
    String keyword = '',
  }) async {
    final html = await _get(sub.downloadUrl);
    final m = RegExp(r'href="([^"]+\.(?:srt|ass|vtt|zip)(?:\?[^"]*)?)"')
        .firstMatch(html);
    if (m == null) throw SubtitlePackException('JavSub 详情页没有下载链');
    final url = m.group(1)!.startsWith('http')
        ? m.group(1)!
        : 'https://javsub.ai${m.group(1)}';
    final resp = await _client
        .get(
          Uri.parse(url),
          headers: {'User-Agent': _ua, 'Referer': sub.downloadUrl},
        )
        .timeout(const Duration(seconds: 60));
    if (resp.statusCode != 200) {
      throw SubtitlePackException('JavSub 下载失败 HTTP ${resp.statusCode}');
    }
    final picked = pickSubtitleFromPack(
      resp.bodyBytes,
      Uri.parse(url).pathSegments.last,
    );
    final contentText = decodeSubtitleBytes(picked.bytes);
    final cues = parseSubtitleCues(picked.name, contentText);
    if (cues.isEmpty) throw SubtitlePackException('字幕文件解析不出内容');
    unawaited(_cacheSubtitle(sub, picked.name, picked.bytes, keyword: keyword));
    return MountedSubtitle(
      name: sub.label,
      cues: cues,
      sourceId: 'online:${sub.site.name}:${sub.id}',
      cacheFile: cacheFileNameFor(sub, picked.name),
      contentText: contentText,
      fileName: picked.name,
    );
  }

  Future<String> _resolveDownloadUrl(OnlineSubtitle sub) async {
    if (sub.downloadUrl.isNotEmpty) return sub.downloadUrl;
    if (sub.site == SubtitleSite.subhd) {
      final resp = await _client
          .post(
            Uri.parse('https://subhd.tv/api/sub/prepare-download'),
            headers: {
              'User-Agent': _ua,
              'Content-Type': 'application/json; charset=utf-8',
              'Referer': 'https://subhd.tv/a/${sub.id}',
            },
            body: jsonEncode({'sid': sub.id}),
          )
          .timeout(const Duration(seconds: 20));
      final data = jsonDecode(decodeSubtitleBytes(resp.bodyBytes));
      if (data is Map && data['success'] == true && data['url'] is String) {
        return 'https://subhd.tv${data['url']}';
      }
      throw SubtitlePackException('Subhd 准备下载失败');
    }
    throw SubtitlePackException('没有下载地址');
  }

  Future<void> _cacheSubtitle(
    OnlineSubtitle sub,
    String fileName,
    List<int> bytes, {
    String keyword = '',
  }) async {
    try {
      final dir = await getApplicationSupportDirectory();
      final cacheDir = Directory('${dir.path}/online_subtitles');
      await cacheDir.create(recursive: true);
      final safe = cacheFileNameFor(sub, fileName);
      await File('${cacheDir.path}/$safe').writeAsBytes(bytes);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('online_subtitle_last', safe);
      if (keyword.isNotEmpty) {
        final index = AutoSubtitle.cacheIndexDecode(
          prefs.getString(AutoSubtitle._cacheIndexKey),
        );
        index[keyword] = safe;
        await prefs.setString(
          AutoSubtitle._cacheIndexKey,
          AutoSubtitle.cacheIndexEncode(index),
        );
      }
    } catch (_) {}
  }

  /// 本地字幕文件导入（兜底）：读文件解析挂载。
  Future<MountedSubtitle> importLocalFile(String path) async {
    final file = File(path);
    final bytes = await file.readAsBytes();
    final name = path.split(Platform.pathSeparator).last;
    final picked = pickSubtitleFromPack(bytes, name);
    final contentText = decodeSubtitleBytes(picked.bytes);
    final cues = parseSubtitleCues(picked.name, contentText);
    if (cues.isEmpty) {
      throw SubtitlePackException('字幕文件解析不出内容');
    }
    return MountedSubtitle(
      name: name,
      cues: cues,
      sourceId: 'local:$name',
      localPath: path,
      contentText: contentText,
      fileName: picked.name,
    );
  }
}

/// 自动字幕（自动挂载批，用户定：不用按钮，进详情/起播自动搜
/// 挂，失败静默）：按片名/番号三站搜、挑最佳简体包下载挂载，
/// 同片缓存直挂；设置可关；手动菜单保留换字幕。
class AutoSubtitle {
  AutoSubtitle._();

  static const _enabledKey = 'auto_subtitle_enabled';
  static const _cacheIndexKey = 'auto_subtitle_cache_index';

  /// 设置开关（默认开），设置页监听。
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);
  static bool _loaded = false;

  /// 本会话已试过的关键词（成功/失败都记，防重复搜打扰网络）。
  static final Set<String> _tried = <String>{};
  static String _mountedKeyword = '';

  /// 当前想看的那部片的关键词（进详情/起播同步写入）：慢搜慢
  /// 下载回来时拿它核对，期间已换片的旧结果不许挂到新片上。
  static String _wantedKeyword = '';

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final sp = await SharedPreferences.getInstance();
      enabled.value = sp.getBool(_enabledKey) ?? true;
    } catch (_) {}
  }

  static Future<void> setEnabled(bool v) async {
    enabled.value = v;
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_enabledKey, v);
    } catch (_) {}
  }

  @visibleForTesting
  static void resetForTest() {
    _loaded = false;
    enabled.value = true;
    _tried.clear();
    _mountedKeyword = '';
    _wantedKeyword = '';
  }

  /// 手动选/导入字幕后记下它属于哪部片：同片再进详情/起播
  /// 不被当成上一部的残留清掉。
  static void noteMountedForTitle(String title) {
    _mountedKeyword = keywordForTitle(title);
    _wantedKeyword = _mountedKeyword;
  }

  /// 手动卸载字幕：挂载与归属一起清。
  static void clearMounted() {
    mountedSubtitle.value = null;
    _mountedKeyword = '';
  }

  /// 标题 → 搜索关键词（纯函数）：优先番号（ABC-123 形态），
  /// 否则清洗标题（去集数/清晰度/括号尾巴）。
  static String keywordForTitle(String title) {
    final t = title.trim();
    if (t.isEmpty) return '';
    final code = RegExp(r'\b([A-Za-z]{2,6})[-_ ]?(\d{2,5})\b').firstMatch(t);
    if (code != null) {
      return '${code.group(1)!.toUpperCase()}-${code.group(2)}';
    }
    var cleaned = t
        .replaceAll(RegExp(r'第\s*\d+\s*[集话期]'), '')
        .replaceAll(
          RegExp(r'\b(4K|1080P|720P|HD|BD|WEB[- ]?DL)\b', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'[【\[\(（].*?[】\]\)）]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.length > 40) cleaned = cleaned.substring(0, 40).trim();
    return cleaned;
  }

  /// 挑最佳一条（纯函数）：简体/简英/双语优先，srt/ass 优先，
  /// 标题含关键词加分，繁体/纯英文/rar 降分，站序射手>Subhd>字幕库。
  static OnlineSubtitle? pickBest(
    List<OnlineSubtitle> results,
    String keyword,
  ) {
    if (results.isEmpty) return null;
    final kw = keyword.toLowerCase().replaceAll('-', '');
    int score(OnlineSubtitle s) {
      var v = 0;
      final lang = s.lang;
      if (lang.contains('简体') || lang.contains('简英')) v += 40;
      if (lang.contains('双语')) v += 30;
      if (lang.contains('繁')) v -= 20;
      if (lang == '英文') v -= 30;
      final fmt = s.format.toLowerCase();
      if (fmt.contains('srt') || fmt.contains('ass')) v += 15;
      if (fmt.contains('rar') || fmt.contains('7z')) v -= 25;
      final hay = '${s.title} ${s.release}'.toLowerCase().replaceAll(
        RegExp(r'[-_ .]'),
        '',
      );
      if (kw.isNotEmpty && hay.contains(kw.replaceAll(' ', ''))) v += 25;
      v += switch (s.site) {
        SubtitleSite.cat => 12,
        SubtitleSite.avsub => 10,
        SubtitleSite.javsub => 8,
        SubtitleSite.xunlei => 6,
        SubtitleSite.assrt => 6,
        SubtitleSite.subhd => 4,
        SubtitleSite.zimuku => 2,
      };
      return v;
    }

    final sorted = [...results]..sort((a, b) => score(b).compareTo(score(a)));
    return sorted.first;
  }

  /// 候选序（纯函数）：最佳在前，自动下载失败依次试下一条（封顶 3）。
  static List<OnlineSubtitle> rankedCandidates(
    List<OnlineSubtitle> results,
    String keyword, {
    int cap = 3,
  }) {
    final out = <OnlineSubtitle>[];
    final pool = [...results];
    while (pool.isNotEmpty && out.length < cap) {
      final best = pickBest(pool, keyword)!;
      out.add(best);
      pool.remove(best);
    }
    return out;
  }

  /// 缓存索引读写（关键词 → 缓存文件名），纯逻辑可测部分抽
  /// [cacheIndexDecode]/[cacheIndexEncode]。
  static Map<String, String> cacheIndexDecode(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final data = jsonDecode(raw);
      if (data is Map) {
        return {
          for (final e in data.entries)
            if (e.value is String) '${e.key}': e.value as String,
        };
      }
    } catch (_) {}
    return {};
  }

  static String cacheIndexEncode(Map<String, String> index) =>
      jsonEncode(index);

  /// 进详情/起播调用：自动搜挂，失败静默。同一关键词本会话只试
  /// 一次；已挂同片不重复；手动换过的字幕不被同片自动顶掉。
  /// [siteKey] 为当前视频站点（播放页传，详情预取不传）：挂上后
  /// 套该站快照偏移并把选中源记回快照；不传不套不记（不用残留
  /// 的当前站，防详情预取污染上一站快照），进播放页时补套。
  static Future<void> autoMountForTitle(
    String title, {
    OnlineSubtitleService? service,
    String siteKey = '',
    SubtitleWorkInfo? workInfo,
  }) async {
    final keyword = keywordForTitle(title);
    _wantedKeyword = keyword;
    if (mountedSubtitle.value != null && _mountedKeyword != keyword) {
      // 换片同步清上一部的字幕（不等 load/搜索回来）：新片启动
      // 播放时字幕层渲染的是全局挂载，不清就会先显示上一部
      // 的字幕（2026-12-21 用户截图：8K 新片转圈时显示上一部
      // MIMK 的字幕行）。自动字幕关着也清，残留与开关无关。
      mountedSubtitle.value = null;
      _mountedKeyword = '';
    }
    await load();
    if (!enabled.value) return;
    if (keyword.isEmpty) return;
    final key = siteKey;
    if (siteKey.isNotEmpty) SubtitleSiteMemory.currentSiteKey = siteKey;
    if (_mountedKeyword == keyword && mountedSubtitle.value != null) {
      // 已挂同片（详情预取/快照重挂）：补套该站偏移即可。
      await _applySiteSnapshot(key, keyword);
      return;
    }
    // 字幕库优先（2026-12-24 用户令提前写入数据库）：详情
    // 预取已入库的同番号字幕起播秒挂，不联网、不等搜索。
    final info = workInfo ??
        (isJavCodeKeyword(keyword)
            ? SubtitleWorkInfo(code: keyword, title: title)
            : null);
    if (info != null && info.hasCode) {
      final fromDb = await SubtitleLibrary.mountFromDb(info);
      if (fromDb != null) {
        if (_wantedKeyword != keyword) return;
        mountedSubtitle.value = fromDb;
        _mountedKeyword = keyword;
        _tried.add(keyword);
        await _applySiteSnapshot(key, keyword);
        return;
      }
    }
    if (!_tried.add(keyword)) {
      // 本会话试过：只走缓存直挂（详情预取后点播即挂）。
      if (await _mountFromCache(keyword)) {
        await _applySiteSnapshot(key, keyword);
      }
      return;
    }
    try {
      if (await _mountFromCache(keyword)) {
        // 旧文件缓存命中的也核对后补写入字幕库，下次走库。
        final cached = mountedSubtitle.value;
        if (info != null && cached != null) {
          unawaited(SubtitleLibrary.storeMounted(info, cached));
        }
        await _applySiteSnapshot(key, keyword);
        return;
      }
      if (info != null && info.hasCode) {
        // 番号片走字幕库预取路：搜四站→核对→入库→挂载，
        // miss 未过期不重复打网络。
        final mounted = await SubtitleLibrary.prefetch(
          info,
          service: service,
        );
        if (mounted != null && _wantedKeyword == keyword) {
          mountedSubtitle.value = mounted;
          _mountedKeyword = keyword;
          await _applySiteSnapshot(key, keyword);
        }
        return;
      }
      final svc = service ?? OnlineSubtitleService();
      final results = await svc.searchAll(keyword);
      for (final candidate in rankedCandidates(results, keyword)) {
        try {
          final mounted = await svc.download(candidate, keyword: keyword);
          // 搜/下期间已换片：旧片字幕只进缓存，不挂到新片上。
          if (_wantedKeyword != keyword) return;
          mountedSubtitle.value = mounted;
          _mountedKeyword = keyword;
          await _applySiteSnapshot(key, keyword);
          return;
        } catch (_) {
          continue; // 换下一候选，全失败静默。
        }
      }
    } catch (_) {
      // 静默：自动字幕失败不打扰播放。
    }
  }

  /// 自动挂上后套站点快照（偏移/开关/字号）并把当前选中源
  /// 记回快照；无站点 key（详情预取且未进播放页）不记不套，
  /// 进播放页时 restoreForSite 补套。
  static Future<void> _applySiteSnapshot(String siteKey, String keyword) async {
    if (siteKey.isEmpty) return;
    if (_mountedKeyword != keyword) return;
    final mounted = mountedSubtitle.value;
    if (mounted == null) return;
    final snap = await SubtitleSiteMemory.snapshotFor(siteKey);
    final applied = snap == null ? mounted : snap.applyTo(mounted);
    mountedSubtitle.value = applied;
    await SubtitleSiteMemory.recordMounted(
      applied,
      siteKey: siteKey,
      keyword: keyword,
    );
  }

  static Future<bool> _mountFromCache(String keyword) async {
    try {
      final sp = await SharedPreferences.getInstance();
      final index = cacheIndexDecode(sp.getString(_cacheIndexKey));
      final fileName = index[keyword];
      if (fileName == null) return false;
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}/online_subtitles/$fileName');
      if (!await file.exists()) return false;
      final bytes = await file.readAsBytes();
      final contentText = decodeSubtitleBytes(bytes);
      final cues = parseSubtitleCues(fileName, contentText);
      if (cues.isEmpty) return false;
      if (_wantedKeyword != keyword) return false;
      mountedSubtitle.value = MountedSubtitle(
        name: keyword,
        cues: cues,
        sourceId: 'cache:$fileName',
        cacheFile: fileName,
        contentText: contentText,
        fileName: fileName,
      );
      _mountedKeyword = keyword;
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// 数据库里一部作品的相关信息（字幕核对的依据，2026-12-24
/// 用户令：「拿数据库里面的番号和其他相关信息去核对字幕，
/// 提前把字幕写入数据库」）：番号是主键，标题/女优/发行
/// 日期/时长/厂商用来给候选字幕打分与内容核对，缺哪项
/// 就少哪项证据，不编造。
class SubtitleWorkInfo {
  const SubtitleWorkInfo({
    required this.code,
    this.title = '',
    this.actresses = const [],
    this.releaseDate = '',
    this.durationMinutes = 0,
    this.maker = '',
  });

  final String code;
  final String title;
  final List<String> actresses;

  /// 发行日期文本（库内原样，如 2023-05-02 或仅年份）。
  final String releaseDate;

  /// 库内时长（分钟，0 = 不知道，不拿它核对）。
  final int durationMinutes;
  final String maker;

  /// 字幕库主键：正番号规范键（与女优库 code_key 同口径，
  /// 前缀形与正番号同键，不会存两份）。
  String get codeKey => canonicalAvCodeKey(code);

  int get releaseYear {
    final m = RegExp(r'(19|20)\d{2}').firstMatch(releaseDate);
    return m == null ? 0 : int.parse(m.group(0)!);
  }

  bool get hasCode => code.trim().isNotEmpty && codeKey.isNotEmpty;
}

/// 时长文本 → 分钟（纯函数）：认「120 分钟」「120分」
/// 「2:05:00」「125 min」；认不出回 0（不核对时长）。
int parseSubtitleDurationMinutes(String text) {
  final t = text.trim();
  if (t.isEmpty) return 0;
  final hms = RegExp(r'^(\d+):(\d{2})(?::(\d{2}))?$').firstMatch(t);
  if (hms != null) {
    final a = int.parse(hms.group(1)!);
    final b = int.parse(hms.group(2)!);
    return hms.group(3) != null ? a * 60 + b : a;
  }
  final m = RegExp(r'(\d{2,3})\s*(?:分钟|分|min)', caseSensitive: false)
      .firstMatch(t);
  if (m != null) return int.parse(m.group(1)!);
  final bare = int.tryParse(t);
  return (bare != null && bare >= 20 && bare <= 600) ? bare : 0;
}

/// 一次核对的结论：[ok] 是否放行、[score] 证据分、
/// [reasons] 人话依据（入库时一并存，方便日后查为什么
/// 这条字幕被认作本片的）。
class SubtitleVerifyResult {
  const SubtitleVerifyResult({
    required this.ok,
    required this.score,
    required this.reasons,
  });

  final bool ok;
  final int score;
  final List<String> reasons;
}

/// 候选字幕核对（纯函数，下载前）：拿库内番号+相关信息
/// 对候选的标题/版本名/下载链。
/// - 硬拒：候选文本里出现别的番号形态且不含本番号
///   （模糊命中别片）；候选年份与库内发行年差 2 年以上
///   且无番号证据。
/// - 加分：番号真出现、女优名出现、厂商出现、年份对上、
///   简体中文。
/// 我们自己拼进标题的番号（猫/AVSub/JavSub 的合成标题）
/// 不算证据——这三站的番号证据在搜索/详情页核对里已验
/// （文件名/详情页/slug 含番号才进候选），这里只认
/// release 与下载链里的真出现。
SubtitleVerifyResult verifySubtitleCandidate(
  SubtitleWorkInfo info,
  OnlineSubtitle sub,
) {
  final reasons = <String>[];
  var score = 0;
  final syntheticTitle =
      sub.site == SubtitleSite.cat ||
      sub.site == SubtitleSite.avsub ||
      sub.site == SubtitleSite.javsub;
  final evidenceText = syntheticTitle
      ? '${sub.release} ${sub.downloadUrl}'
      : '${sub.title} ${sub.release} ${sub.downloadUrl}';
  final codeHit = info.hasCode &&
      subtitleTextContainsCode(evidenceText, info.code);
  if (codeHit) {
    score += 50;
    reasons.add('番号对上');
  } else if (syntheticTitle) {
    // 搜索/详情页已按番号核过才进候选，给基础证据分。
    score += 30;
    reasons.add('站内按番号命中');
  }
  // 别的番号形态：文本里有 ABC-123 式 token 且与本番号
  // 不互认，又没有本番号证据 → 是别片，硬拒。
  if (!codeHit && info.hasCode) {
    for (final m in RegExp(r'[A-Za-z]{2,6}[-_ ]?\d{2,5}')
        .allMatches(evidenceText)) {
      final token = m.group(0)!;
      if (!subtitleTextContainsCode(token, info.code) &&
          canonicalAvCodeKey(token).length >= 5) {
        return SubtitleVerifyResult(
          ok: false,
          score: score,
          reasons: ['候选是别的番号 $token'],
        );
      }
    }
  }
  for (final name in info.actresses) {
    final n = name.trim();
    if (n.length >= 2 && evidenceText.contains(n)) {
      score += 15;
      reasons.add('女优对上');
      break;
    }
  }
  if (info.maker.trim().length >= 2 &&
      evidenceText.toLowerCase().contains(info.maker.trim().toLowerCase())) {
    score += 8;
    reasons.add('厂商对上');
  }
  final year = info.releaseYear;
  if (year > 0) {
    final years = RegExp(r'(?:19|20)\d{2}')
        .allMatches(evidenceText)
        .map((m) => int.parse(m.group(0)!))
        .toList();
    if (years.contains(year)) {
      score += 10;
      reasons.add('年份对上');
    } else if (years.isNotEmpty &&
        years.every((y) => (y - year).abs() >= 2) &&
        !codeHit) {
      return SubtitleVerifyResult(
        ok: false,
        score: score,
        reasons: ['年份对不上（库内 $year，候选 ${years.join('/')}）'],
      );
    }
  }
  if (sub.lang.contains('简')) {
    score += 10;
    reasons.add('简体中文');
  } else if (sub.lang.contains('繁') || sub.lang.contains('双语')) {
    score += 5;
  }
  return SubtitleVerifyResult(ok: true, score: score, reasons: reasons);
}

/// 字幕内容核对（纯函数，下载后、入库前）：cue 太少是
/// 残片/广告；库内时长已知时末条时间须落在片长量级内
/// （太短是别的短片、太长是合集/别片）；标简体/繁体的
/// 中文占比须过半，防英文轨冒充中文轨入库。
SubtitleVerifyResult verifySubtitleCues(
  SubtitleWorkInfo info,
  List<SubtitleCue> cues, {
  String lang = '',
}) {
  final reasons = <String>[];
  var score = 0;
  if (cues.length < 30) {
    return SubtitleVerifyResult(
      ok: false,
      score: 0,
      reasons: ['字幕只有 ${cues.length} 条，像残片不入库'],
    );
  }
  score += 10;
  reasons.add('${cues.length} 条');
  final lastMs = cues.last.end.inMilliseconds;
  if (info.durationMinutes > 0) {
    final durMs = info.durationMinutes * 60 * 1000;
    if (lastMs < durMs * 0.45 || lastMs > durMs * 1.2) {
      return SubtitleVerifyResult(
        ok: false,
        score: score,
        reasons: [
          '末条 ${(lastMs / 60000).toStringAsFixed(0)} 分钟与库内时长 '
              '${info.durationMinutes} 分钟对不上',
        ],
      );
    }
    score += 20;
    reasons.add('时长对上');
  }
  if (lang.contains('简') || lang.contains('繁') || lang.contains('双语')) {
    var han = 0, letters = 0;
    for (final cue in cues) {
      for (final rune in cue.text.runes) {
        if (rune >= 0x4E00 && rune <= 0x9FFF) {
          han++;
          letters++;
        } else if ((rune >= 0x41 && rune <= 0x5A) ||
            (rune >= 0x61 && rune <= 0x7A)) {
          letters++;
        }
      }
    }
    if (letters > 0 && han / letters < 0.3) {
      return SubtitleVerifyResult(
        ok: false,
        score: score,
        reasons: ['标中文但中文占比太低'],
      );
    }
    score += 10;
    reasons.add('中文内容');
  }
  return SubtitleVerifyResult(ok: true, score: score, reasons: reasons);
}

/// 字幕库里存好的一条（按番号键）：原文整份在库，挂载
/// 时解析 cue 并落一份缓存文件给 MPV 内核面。
class StoredSubtitle {
  const StoredSubtitle({
    required this.codeKey,
    required this.codeDisplay,
    required this.title,
    required this.actresses,
    required this.releaseDate,
    required this.durationMinutes,
    required this.site,
    required this.sourceId,
    required this.lang,
    required this.format,
    required this.fileName,
    required this.contentText,
    required this.cueCount,
    required this.lastCueMs,
    required this.verifyScore,
    required this.verifyNotes,
    required this.updatedAtMs,
  });

  final String codeKey;
  final String codeDisplay;
  final String title;
  final String actresses;
  final String releaseDate;
  final int durationMinutes;
  final String site;
  final String sourceId;
  final String lang;
  final String format;
  final String fileName;
  final String contentText;
  final int cueCount;
  final int lastCueMs;
  final int verifyScore;
  final String verifyNotes;
  final int updatedAtMs;

  Map<String, Object?> toRow() => {
    'code_key': codeKey,
    'code_display': codeDisplay,
    'title': title,
    'actresses': actresses,
    'release_date': releaseDate,
    'duration_min': durationMinutes,
    'site': site,
    'source_id': sourceId,
    'lang': lang,
    'format': format,
    'file_name': fileName,
    'content': contentText,
    'cue_count': cueCount,
    'last_cue_ms': lastCueMs,
    'verify_score': verifyScore,
    'verify_notes': verifyNotes,
    'updated_at': updatedAtMs,
  };

  static StoredSubtitle fromRow(Map<String, Object?> row) => StoredSubtitle(
    codeKey: '${row['code_key'] ?? ''}',
    codeDisplay: '${row['code_display'] ?? ''}',
    title: '${row['title'] ?? ''}',
    actresses: '${row['actresses'] ?? ''}',
    releaseDate: '${row['release_date'] ?? ''}',
    durationMinutes: (row['duration_min'] as num?)?.toInt() ?? 0,
    site: '${row['site'] ?? ''}',
    sourceId: '${row['source_id'] ?? ''}',
    lang: '${row['lang'] ?? ''}',
    format: '${row['format'] ?? ''}',
    fileName: '${row['file_name'] ?? ''}',
    contentText: '${row['content'] ?? ''}',
    cueCount: (row['cue_count'] as num?)?.toInt() ?? 0,
    lastCueMs: (row['last_cue_ms'] as num?)?.toInt() ?? 0,
    verifyScore: (row['verify_score'] as num?)?.toInt() ?? 0,
    verifyNotes: '${row['verify_notes'] ?? ''}',
    updatedAtMs: (row['updated_at'] as num?)?.toInt() ?? 0,
  );
}

/// 字幕库存储口：生产走 sqflite 本机库，测试注入内存假件
/// （本机无 sqflite_common_ffi，与树内既有口径一致）。
abstract class SubtitleDbBackend {
  Future<StoredSubtitle?> get(String codeKey);
  Future<void> put(StoredSubtitle stored);
  Future<int?> missAtMs(String codeKey);
  Future<void> putMiss(String codeKey, int atMs);
  Future<void> clearMiss(String codeKey);
  Future<int> count();
}

/// 内存实现（测试用；生产不用）。
class MemorySubtitleDbBackend implements SubtitleDbBackend {
  final _rows = <String, StoredSubtitle>{};
  final _misses = <String, int>{};

  @override
  Future<StoredSubtitle?> get(String codeKey) async => _rows[codeKey];

  @override
  Future<void> put(StoredSubtitle stored) async {
    _rows[stored.codeKey] = stored;
    _misses.remove(stored.codeKey);
  }

  @override
  Future<int?> missAtMs(String codeKey) async => _misses[codeKey];

  @override
  Future<void> putMiss(String codeKey, int atMs) async {
    _misses[codeKey] = atMs;
  }

  @override
  Future<void> clearMiss(String codeKey) async {
    _misses.remove(codeKey);
  }

  @override
  Future<int> count() async => _rows.length;
}

/// sqflite 实现：独立字幕库文件 `subtitle_library.db`
/// （应用支持目录）。不写进女优库本体——女优库整包更新
/// 会换文件，写进去的字幕会被冲掉；独立库按番号键存，
/// 女优库怎么更新字幕都在，下次打开同番号直接挂。
class SqfliteSubtitleDbBackend implements SubtitleDbBackend {
  SqfliteSubtitleDbBackend({this.dbPath = ''});

  /// 测试/特殊路径注入；空走应用支持目录默认名。
  final String dbPath;
  Future<Database>? _opening;

  Future<Database> _db() {
    return _opening ??= () async {
      final path = dbPath.isNotEmpty
          ? dbPath
          : '${(await getApplicationSupportDirectory()).path}'
                '/subtitle_library.db';
      return openDatabase(
        path,
        version: 1,
        singleInstance: false,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE IF NOT EXISTS work_subtitles ('
            'code_key TEXT PRIMARY KEY, code_display TEXT, title TEXT, '
            'actresses TEXT, release_date TEXT, duration_min INTEGER, '
            'site TEXT, source_id TEXT, lang TEXT, format TEXT, '
            'file_name TEXT, content TEXT, cue_count INTEGER, '
            'last_cue_ms INTEGER, verify_score INTEGER, '
            'verify_notes TEXT, updated_at INTEGER)',
          );
          await db.execute(
            'CREATE TABLE IF NOT EXISTS subtitle_misses ('
            'code_key TEXT PRIMARY KEY, tried_at INTEGER)',
          );
        },
      );
    }();
  }

  @override
  Future<StoredSubtitle?> get(String codeKey) async {
    final db = await _db();
    final rows = await db.query(
      'work_subtitles',
      where: 'code_key = ?',
      whereArgs: [codeKey],
      limit: 1,
    );
    return rows.isEmpty ? null : StoredSubtitle.fromRow(rows.first);
  }

  @override
  Future<void> put(StoredSubtitle stored) async {
    final db = await _db();
    await db.insert(
      'work_subtitles',
      stored.toRow(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await clearMiss(stored.codeKey);
  }

  @override
  Future<int?> missAtMs(String codeKey) async {
    final db = await _db();
    final rows = await db.query(
      'subtitle_misses',
      where: 'code_key = ?',
      whereArgs: [codeKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (rows.first['tried_at'] as num?)?.toInt();
  }

  @override
  Future<void> putMiss(String codeKey, int atMs) async {
    final db = await _db();
    await db.delete(
      'subtitle_misses',
      where: 'code_key = ?',
      whereArgs: [codeKey],
    );
    await db.insert('subtitle_misses', {
      'code_key': codeKey,
      'tried_at': atMs,
    });
  }

  @override
  Future<void> clearMiss(String codeKey) async {
    final db = await _db();
    await db.delete(
      'subtitle_misses',
      where: 'code_key = ?',
      whereArgs: [codeKey],
    );
  }

  @override
  Future<int> count() async {
    final db = await _db();
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM work_subtitles',
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }
}

/// 本机字幕库（2026-12-24 用户令）：详情页一打开就按
/// 库内番号+相关信息提前搜、核对、把字幕原文写入库；
/// 起播先查库秒挂，库里没有才走在线搜（搜到核对通过
/// 同样入库）。查无字幕记 miss（7 天内不重复全网搜，
/// 手动搜索不受限），防每开一次详情打一轮四站。
class SubtitleLibrary {
  SubtitleLibrary._();

  static SubtitleDbBackend _backend = SqfliteSubtitleDbBackend();

  /// 查无记录有效期：过期才允许自动重搜（新字幕可能后上）。
  static const missTtl = Duration(days: 7);

  static final _inFlight = <String, Future<MountedSubtitle?>>{};

  @visibleForTesting
  static void resetForTest(SubtitleDbBackend backend) {
    _backend = backend;
    _inFlight.clear();
  }

  /// 库里有没有这部的字幕（不挂载，只查）。
  static Future<StoredSubtitle?> lookup(SubtitleWorkInfo info) async {
    if (!info.hasCode) return null;
    try {
      return await _backend.get(info.codeKey);
    } catch (_) {
      return null;
    }
  }

  /// 从库挂载：解析 cue + 落缓存文件（MPV 内核面要文件
  /// 路径）。库里没有/解析不出回 null。
  static Future<MountedSubtitle?> mountFromDb(SubtitleWorkInfo info) async {
    final stored = await lookup(info);
    if (stored == null || stored.contentText.isEmpty) return null;
    final fileName = stored.fileName.isEmpty
        ? '${stored.codeKey}.srt'
        : stored.fileName;
    final cues = parseSubtitleCues(fileName, stored.contentText);
    if (cues.isEmpty) return null;
    final cacheFile = 'db_${stored.codeKey}_$fileName'.replaceAll(
      RegExp(r'[^\w.\-]'),
      '_',
    );
    try {
      final dir = await getApplicationSupportDirectory();
      final cacheDir = Directory('${dir.path}/online_subtitles');
      await cacheDir.create(recursive: true);
      await File(
        '${cacheDir.path}/$cacheFile',
      ).writeAsString(stored.contentText);
    } catch (_) {}
    return MountedSubtitle(
      name: '${stored.codeDisplay} · 字幕库',
      cues: cues,
      sourceId: stored.sourceId.isEmpty
          ? 'db:${stored.codeKey}'
          : stored.sourceId,
      cacheFile: cacheFile,
      contentText: stored.contentText,
      fileName: fileName,
    );
  }

  /// 把一份已下载/已导入字幕核对后写入库（手动选字幕也
  /// 走这里：用户亲手选的也要过内容核对，残片不入库；
  /// 候选核对只在有 [candidate] 时做）。回是否入库。
  static Future<bool> storeMounted(
    SubtitleWorkInfo info,
    MountedSubtitle mounted, {
    OnlineSubtitle? candidate,
    String site = '',
    String lang = '',
  }) async {
    if (!info.hasCode || mounted.contentText.isEmpty) return false;
    final cueCheck = verifySubtitleCues(info, mounted.cues, lang: lang);
    if (!cueCheck.ok) return false;
    var score = cueCheck.score;
    final notes = [...cueCheck.reasons];
    if (candidate != null) {
      final candCheck = verifySubtitleCandidate(info, candidate);
      if (!candCheck.ok) return false;
      score += candCheck.score;
      notes.addAll(candCheck.reasons);
    }
    try {
      await _backend.put(
        StoredSubtitle(
          codeKey: info.codeKey,
          codeDisplay: info.code,
          title: info.title,
          actresses: info.actresses.join('/'),
          releaseDate: info.releaseDate,
          durationMinutes: info.durationMinutes,
          site: site.isNotEmpty
              ? site
              : (candidate?.site.name ?? ''),
          sourceId: mounted.sourceId,
          lang: lang.isNotEmpty ? lang : (candidate?.lang ?? ''),
          format: candidate?.format ?? '',
          fileName: mounted.fileName,
          contentText: mounted.contentText,
          cueCount: mounted.cues.length,
          lastCueMs: mounted.cues.last.end.inMilliseconds,
          verifyScore: score,
          verifyNotes: notes.join('；'),
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 提前预取（详情页打开即调，不等起播）：库里已有回
  /// 库挂载件；miss 未过期且不强制回 null 不打网络；
  /// 否则按番号搜四站、候选核对排序、逐条下载内容核对，
  /// 第一份全过写入库并回挂载件。全失败记 miss 回 null。
  /// 同番号并发共飞，不重复搜。
  static Future<MountedSubtitle?> prefetch(
    SubtitleWorkInfo info, {
    OnlineSubtitleService? service,
    bool ignoreMiss = false,
  }) {
    if (!info.hasCode) return Future.value(null);
    final flying = _inFlight[info.codeKey];
    if (flying != null) return flying;
    final future = _prefetch(info, service: service, ignoreMiss: ignoreMiss);
    _inFlight[info.codeKey] = future;
    return future.whenComplete(() => _inFlight.remove(info.codeKey));
  }

  static Future<MountedSubtitle?> _prefetch(
    SubtitleWorkInfo info, {
    OnlineSubtitleService? service,
    bool ignoreMiss = false,
  }) async {
    final inDb = await mountFromDb(info);
    if (inDb != null) return inDb;
    if (!ignoreMiss) {
      try {
        final missAt = await _backend.missAtMs(info.codeKey);
        if (missAt != null &&
            DateTime.now().millisecondsSinceEpoch - missAt <
                missTtl.inMilliseconds) {
          return null;
        }
      } catch (_) {}
    }
    final svc = service ?? OnlineSubtitleService();
    try {
      final results = await svc.searchAll(info.code);
      // 候选先核对：硬拒的剔掉，其余按核对分+原挑最佳分排序。
      final ranked = <(OnlineSubtitle, SubtitleVerifyResult)>[];
      for (final sub in results) {
        final check = verifySubtitleCandidate(info, sub);
        if (check.ok) ranked.add((sub, check));
      }
      ranked.sort((a, b) {
        final byVerify = b.$2.score.compareTo(a.$2.score);
        if (byVerify != 0) return byVerify;
        final best = AutoSubtitle.pickBest([a.$1, b.$1], info.code);
        return best == a.$1 ? -1 : 1;
      });
      for (final (sub, _) in ranked.take(4)) {
        try {
          final mounted = await svc.download(sub, keyword: info.code);
          final stored = await storeMounted(
            info,
            mounted,
            candidate: sub,
          );
          if (stored) return mounted;
          // 内容核对不过（残片/时长对不上/假中文）：换下一条。
        } catch (_) {
          continue;
        }
      }
    } catch (_) {}
    try {
      await _backend.putMiss(
        info.codeKey,
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {}
    return null;
  }
}
