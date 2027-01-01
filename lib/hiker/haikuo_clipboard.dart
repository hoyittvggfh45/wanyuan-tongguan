import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/site_share_code.dart';
import 'haikuo_codec.dart';
import 'haikuo_program.dart';
import 'haikuo_store.dart';

/// 剪贴板里扫出来的一个可导入候选。
///
/// [text] 是交给现有导入链（`HaikuoStore.importText`）的原始口令文本；
/// [label] 是弹窗里显示的名字：能离线解析出规则名就用规则名，
/// 解析不出就用口令前半截。
class HaikuoClipboardCandidate {
  const HaikuoClipboardCandidate({required this.text, required this.label});

  final String text;
  final String label;
}

/// 已处理过的剪贴板摘要存取：同一内容只弹一次，重启后也不重弹。
abstract class HaikuoClipboardSeenStore {
  Future<String?> readDigest();
  Future<void> writeDigest(String digest);
}

/// 默认实现：SharedPreferences。读写失败一律吞掉（退回仅内存去重），
/// 绝不拖垮页面。
class SharedPrefsHaikuoClipboardSeenStore implements HaikuoClipboardSeenStore {
  static const key = 'haikuo_clipboard_seen_digest';

  @override
  Future<String?> readDigest() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(key);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeDigest(String digest) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, digest);
    } catch (_) {}
  }
}

/// 内存版：测试用。
class InMemoryHaikuoClipboardSeenStore implements HaikuoClipboardSeenStore {
  String? _digest;

  @override
  Future<String?> readDigest() async => _digest;

  @override
  Future<void> writeDigest(String digest) async {
    _digest = digest;
  }
}

/// 纯函数：从剪贴板文本里提取可导入口令候选（去重、按出现顺序）。
///
/// 只认现有导入链已支持的形态（见 `HaikuoCodec` / `HaikuoStore.importText`）：
/// 官方 ￥ 口令、`rule://`、`base64://@`、海阔深链、云口令短码、JSON。
/// 其中云口令只有云 6 能联网取回（其他云编号导入时由现有链路报明原因）；
/// 检测本身不联网、不导入，只做形态识别与名字提取。
/// 裸 http(s) 链接故意不认：剪贴板里任何链接都弹窗太骚扰，
/// 链接导入仍走手动“从链接导入”。
abstract final class HaikuoClipboardScan {
  static final _yenCodePattern = RegExp(r'[^\s]*￥[^\s]*￥[^\s]*');
  static final _ruleLinkPattern = RegExp(
    r'rule://[^\s，。、]+',
    caseSensitive: false,
  );
  static final _base64LinkPattern = RegExp(
    r'base64://[^\s，。、]+',
    caseSensitive: false,
  );
  static final _deepLinkPattern = RegExp(
    r'''(?:hiker|haikuo|haik|海阔)://[^\s，。、"',<>（）]+''',
    caseSensitive: false,
  );

  static const _trailingJunk = '，。、；：！？,.!?:;」』】)）';

  // 批量导入不设条数上限（用户 2026-12-05 定版）：一段文本里
  // 有多少条口令就认多少条；呈现侧（批量窗列表）自己滚动，
  // 不靠砍条数解决。

  static List<HaikuoClipboardCandidate> extract(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return const [];

    // 整段就是一份 JSON：只当一个候选，不再拆行找口令。
    if (HaikuoCodec.looksLikeJson(text)) {
      final programs = _tryParseJson(text);
      if (programs != null) {
        return [
          HaikuoClipboardCandidate(text: text, label: _namesLabel(programs)),
        ];
      }
    }

    final spans = <_Span>[];
    void addSpan(
      int start,
      int end,
      String value, {
      List<HaikuoProgram>? programs,
    }) {
      final cleaned = _cleanSpan(value);
      if (cleaned.isEmpty) return;
      spans.add(_Span(start, end, cleaned, programs));
    }

    for (final match in _yenCodePattern.allMatches(text)) {
      addSpan(match.start, match.end, match.group(0) ?? '');
    }
    for (final match in _ruleLinkPattern.allMatches(text)) {
      addSpan(match.start, match.end, match.group(0) ?? '');
    }
    for (final match in _base64LinkPattern.allMatches(text)) {
      addSpan(match.start, match.end, match.group(0) ?? '');
    }
    for (final match in _deepLinkPattern.allMatches(text)) {
      addSpan(match.start, match.end, match.group(0) ?? '');
    }
    for (final match in HaikuoCodec.cloudCodeMatches(text)) {
      addSpan(match.start, match.end, match.group(0) ?? '');
    }
    for (final jsonSpan in _findJsonSpans(text)) {
      spans.add(jsonSpan);
    }

    // 落在已解析 JSON 段内部的口令形态不重复算（规则 JSON 里
    // 出现 ￥/链接只是正文，不是另一条口令）；更短的 JSON 行
    // 被更长的 JSON 切片盖住时也只留切片。
    final jsonSpans = spans.where((span) => span.programs != null).toList();
    for (final json in jsonSpans) {
      spans.removeWhere(
        (span) =>
            !identical(span, json) &&
            span.start >= json.start &&
            span.end <= json.end &&
            (json.end - json.start) > (span.end - span.start),
      );
    }
    spans.sort((a, b) => a.start.compareTo(b.start));
    final headers = _segmentHeaders(text);

    final seen = <String>{};
    final out = <HaikuoClipboardCandidate>[];
    for (final span in spans) {
      final value = span.text;
      if (!_looksImportable(value)) continue;
      if (!seen.add(value)) continue;
      out.add(
        HaikuoClipboardCandidate(
          text: value,
          label: span.programs != null
              ? _namesLabel(span.programs!)
              : (_headerNameFor(headers, text, span.start, span.end) ??
                    _labelFor(value)),
        ),
      );
    }
    return out;
  }

  /// 成段口令的段头：「小程序：名称」一行给紧随其后的口令起名
  /// （批量导入窗与汇总里按这个名字列条目）。返回 (段头结束位置, 名字)。
  static final _segmentHeaderPattern = RegExp(
    r'(?:小程序|站点)\s*[:：]\s*([^\r\n]+)',
  );

  static List<({int start, int end, String name})> _segmentHeaders(
    String text,
  ) {
    final headers = <({int start, int end, String name})>[];
    for (final match in _segmentHeaderPattern.allMatches(text)) {
      var name = (match.group(1) ?? '').trim();
      // 同行尾巴上还跟着口令本体时，名字在口令开始处截断。
      final cloud = HaikuoCodec.cloudCodeMatches(name).firstOrNull;
      if (cloud != null) name = name.substring(0, cloud.start).trim();
      for (final marker in const ['￥', 'rule://', 'base64://', 'http']) {
        final at = name.toLowerCase().indexOf(marker);
        if (at > 0) name = name.substring(0, at).trim();
      }
      while (name.isNotEmpty && _trailingJunk.contains(name[name.length - 1])) {
        name = name.substring(0, name.length - 1).trim();
      }
      if (name.isEmpty) continue;
      if (name.runes.length > 30) {
        name = String.fromCharCodes(name.runes.take(30));
      }
      headers.add((start: match.start, end: match.end, name: name));
    }
    return headers;
  }

  /// 离口令最近的上一个段头名字（段头与口令之间隔着别的段头时不算）。
  /// 云 6 分享文本段头在短码**下一行**（`云6…\n站点：名`），紧跟
  /// 口令后面、中间只有空白的段头同样认。
  static String? _headerNameFor(
    List<({int start, int end, String name})> headers,
    String text,
    int spanStart,
    int spanEnd,
  ) {
    String? name;
    for (final header in headers) {
      if (header.end <= spanStart) name = header.name;
    }
    if (name != null) return name;
    for (final header in headers) {
      if (header.start < spanEnd ||
          text.substring(spanEnd, header.start).trim().isNotEmpty) {
        continue;
      }
      // 段头后面还跟着另一条口令时，段头是下一条的名字（成段
      // 批量格式），不抢给本条；分享文本段头在末尾才认。
      final after = text.substring(header.end);
      if (HaikuoCodec.cloudCodeMatches(after).isNotEmpty ||
          after.contains('￥')) {
        continue;
      }
      return header.name;
    }
    return null;
  }

  /// 剪贴板内容的摘要（去首尾空白后算 sha1，与 `HaikuoProgram.makeId`
  /// 同一算法）：同一内容只弹一次的比对依据。
  static String digestOf(String? raw) {
    final text = raw?.trim() ?? '';
    return sha1.convert(utf8.encode(text)).toString();
  }

  static bool _looksImportable(String value) {
    if (value.contains('￥')) {
      final segments = value.split('￥');
      return segments.length >= 3 && segments[2].trim().length >= 8;
    }
    final lower = value.toLowerCase();
    if (lower.startsWith('rule://')) {
      return value.length > 'rule://'.length + 8;
    }
    if (lower.contains('base64://')) return value.length >= 24;
    if (_deepLinkPattern.hasMatch(value)) return value.length >= 12;
    if (HaikuoCodec.cloudCodeMatches(value).isNotEmpty) return true;
    // JSON 段在收集时已验证过解析，这里再认一次保持口径一致。
    if (HaikuoCodec.looksLikeJson(value)) return _tryParseJson(value) != null;
    return false;
  }

  /// 名字提取：离线试解析（不联网），取规则名；解析不出就显示口令前半截。
  static String _labelFor(String span) {
    final site = parseSiteShareLongCode(span);
    if (site != null && site.name.isNotEmpty) return site.name;
    for (final candidate in HaikuoCodec.extractCandidates(span)) {
      final value = candidate.trim();
      if (value.isEmpty) continue;
      final lower = value.toLowerCase();
      if (lower.startsWith('http://') || lower.startsWith('https://')) {
        continue;
      }
      try {
        final programs = _tryParseOffline(value);
        if (programs.isNotEmpty) return _namesLabel(programs);
      } catch (_) {
        continue;
      }
    }
    return _preview(span);
  }

  /// 与 `HaikuoStore._importCandidate` 相同的离线分支（去掉联网取链接），
  /// 只为提取名字；真正导入仍走现有链路。
  static List<HaikuoProgram> _tryParseOffline(String value) {
    if (HaikuoCodec.looksLikeJson(value)) {
      return HaikuoCodec.parseText(value);
    }
    final decoded = HaikuoCodec.tryBase64(value);
    if (decoded != null && decoded.isNotEmpty) {
      return HaikuoCodec.parseBytes(decoded);
    }
    return HaikuoCodec.parseText(value);
  }

  static String _namesLabel(List<HaikuoProgram> programs) {
    final names = programs
        .map((program) => program.name.trim())
        .where((name) => name.isNotEmpty)
        .toList();
    if (names.isEmpty) return '小程序规则';
    if (names.length <= 3) return names.join('、');
    return '${names.take(3).join('、')}等 ${names.length} 个';
  }

  static String _preview(String span) {
    const maxLength = 24;
    final runes = span.runes.toList();
    if (runes.length <= maxLength) return span;
    return '${String.fromCharCodes(runes.take(maxLength))}…';
  }

  static String _cleanSpan(String value) {
    var cleaned = value.trim();
    while (cleaned.isNotEmpty &&
        _trailingJunk.contains(cleaned[cleaned.length - 1])) {
      cleaned = cleaned.substring(0, cleaned.length - 1);
    }
    // 口令后的中文正文（如“，快导入”）不是口令的一部分：最后一个 ￥
    // 之后还带中文标点的，把尾巴截掉；口令本身以 ￥ 结尾也能正常导入。
    final lastYen = cleaned.lastIndexOf('￥');
    if (lastYen >= 0 && lastYen < cleaned.length - 1) {
      final tail = cleaned.substring(lastYen + 1);
      if (tail.contains(RegExp(r'[，。、；：！？]'))) {
        cleaned = cleaned.substring(0, lastYen + 1);
      }
    }
    return cleaned.trim();
  }

  static List<HaikuoProgram>? _tryParseJson(String text) {
    try {
      final programs = HaikuoCodec.parseJsonText(text);
      return programs.isEmpty ? null : programs;
    } catch (_) {
      return null;
    }
  }

  /// 嵌在正文里的 JSON：先试“第一个 { 或 [ 到最后一个 } 或 ]”的切片，
  /// 再逐行试单行 JSON（多条 JSON 各占一行时）。
  static List<_Span> _findJsonSpans(String text) {
    final spans = <_Span>[];
    final slice = _jsonSlice(text);
    if (slice != null) {
      final programs = _tryParseJson(slice.$3);
      if (programs != null) {
        spans.add(_Span(slice.$1, slice.$2, slice.$3, programs));
      }
    }
    var offset = 0;
    for (final line in text.split('\n')) {
      final start = text.indexOf(line, offset);
      offset = start + line.length;
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (!HaikuoCodec.looksLikeJson(trimmed)) continue;
      final programs = _tryParseJson(trimmed);
      if (programs != null) {
        spans.add(_Span(start, start + line.length, trimmed, programs));
      }
    }
    return spans;
  }

  static (int, int, String)? _jsonSlice(String text) {
    final openCurly = text.indexOf('{');
    final openSquare = text.indexOf('[');
    if (openCurly == -1 && openSquare == -1) return null;
    final int start;
    final String close;
    if (openCurly == -1 || (openSquare != -1 && openSquare < openCurly)) {
      start = openSquare;
      close = ']';
    } else {
      start = openCurly;
      close = '}';
    }
    final end = text.lastIndexOf(close);
    if (end <= start) return null;
    return (start, end + 1, text.substring(start, end + 1));
  }
}

class _Span {
  const _Span(this.start, this.end, this.text, this.programs);

  final int start;
  final int end;
  final String text;

  /// 已验证能解析出的规则（仅 JSON 段有）；名字直接取规则名，不再二次解析。
  final List<HaikuoProgram>? programs;
}

/// 本地解码一个剪贴板候选（不联网）：JSON、base64 载荷、￥ 口令
/// 的载荷段都试一遍；云口令/链接这类要联网取回的形态解不出，
/// 返回空表——调用方据此把「已导入」判定收窄到能离线证明的范围，
/// 证明不了就照常弹窗，不冒充。
List<HaikuoProgram> haikuoDecodeCandidateLocally(String text, {int depth = 0}) {
  final value = text.trim();
  if (value.isEmpty || depth > 2) return const [];
  try {
    if (HaikuoCodec.looksLikeJson(value)) {
      return HaikuoCodec.parseText(value);
    }
    final decoded = HaikuoCodec.tryBase64(value);
    if (decoded != null && decoded.isNotEmpty) {
      return HaikuoCodec.parseBytes(decoded);
    }
    if (value.contains('￥')) {
      final out = <HaikuoProgram>[];
      for (final part in HaikuoCodec.extractCandidates(value)) {
        out.addAll(haikuoDecodeCandidateLocally(part, depth: depth + 1));
      }
      if (out.isNotEmpty) return out;
    }
    return HaikuoCodec.parseText(value);
  } catch (_) {
    return const [];
  }
}

/// 护栏三（已导入不重复弹）：候选能离线解出规则、且解出的规则
/// 全部已在仓库里 → 视为已导入。[listPrograms] 由调用方给
/// （仓库 list），本函数不直接依赖仓库类。
Future<bool> haikuoCandidateAlreadyImported(
  String candidateText,
  Future<List<HaikuoProgram>> Function() listPrograms,
) async {
  final decoded = haikuoDecodeCandidateLocally(candidateText);
  if (decoded.isEmpty) return false;
  final existing = await listPrograms();
  final existingIds = {for (final p in existing) p.id};
  return decoded.every((p) => existingIds.contains(p.id));
}

/// 护栏二落点：App 自己把海阔口令复制进剪切板时（长按分享、
/// 运行页复制桥等），把这段文本的摘要落进已处理存取——之后
/// 全局监听读到的就是同一份内容，按「同一内容只弹一次」
/// 直接跳过，不会把自己刚复制的口令又弹回来问要不要导入。
/// 文本里没有口令候选时什么都不做（普通复制不碰存取）。
Future<void> markHaikuoSelfCopiedText(
  String text, {
  HaikuoClipboardSeenStore? seenStore,
}) async {
  if (HaikuoClipboardScan.extract(text).isEmpty) return;
  final seen = seenStore ?? SharedPrefsHaikuoClipboardSeenStore();
  await seen.writeDigest(HaikuoClipboardScan.digestOf(text));
}

/// 批量导入里一条口令的结果。
class HaikuoBatchItemOutcome {
  const HaikuoBatchItemOutcome({
    required this.label,
    this.importedNames = const [],
    this.replacedNames = const [],
    this.failure,
  });

  /// 条目名：段头名 / 规则名 / 口令预览（识别时定的标签）。
  final String label;

  /// 实际导入的规则名（一条口令可含多条规则）。
  final List<String> importedNames;

  /// 本条触发的同名替换规则名。
  final List<String> replacedNames;

  /// 失败原因（中文）；为 null 表示成功。
  final String? failure;

  bool get ok => failure == null;
}

/// 一次批量导入的汇总：成功逐条列名、失败列名＋原因、替换单列。
class HaikuoBatchImportReport {
  const HaikuoBatchImportReport({
    required this.items,
    required this.importedPrograms,
    this.importedSiteIds = const [],
  });

  final List<HaikuoBatchItemOutcome> items;

  /// 全部成功条目导入的规则实体（呈现层登记站点 id 用）。
  final List<HaikuoProgram> importedPrograms;

  /// 站点分享（云 6 短码/长口令）导入的站 id（落导入区，
  /// 呈现层靠它定位新站）；海阔规则不在这里。
  final List<String> importedSiteIds;

  /// 本批一共导进几个站（海阔规则 + 站点分享）。
  int get importedTotal => importedPrograms.length + importedSiteIds.length;

  List<HaikuoBatchItemOutcome> get failures => [
    for (final item in items)
      if (!item.ok) item,
  ];

  List<String> get successNames => [
    for (final item in items)
      if (item.ok) ...item.importedNames,
  ];

  List<String> get replacedNames => [
    for (final item in items) ...item.replacedNames,
  ];

  int get successCount => items.where((item) => item.ok).length;

  /// 中文汇总：成功逐条列名、失败列名＋原因、替换名单列一行。
  String get summaryText {
    final lines = <String>[];
    if (successCount > 0) {
      lines.add('成功导入 $successCount 条：${successNames.join('、')}');
    }
    if (failures.isNotEmpty) {
      lines.add(
        '失败 ${failures.length} 条：'
        '${failures.map((item) => '${item.label}（${item.failure}）').join('；')}',
      );
    }
    if (replacedNames.isNotEmpty) {
      lines.add('已替换同名规则 ${replacedNames.join('、')}');
    }
    if (lines.isEmpty) lines.add('没有可导入的口令');
    return lines.join('\n');
  }
}

/// 逐条导入候选：一条失败不挡其余条目；逐条走仓库的同名替换，
/// 批量内同名时后导入的胜出（后者把前者原位替换掉）。
Future<HaikuoBatchImportReport> importHaikuoCandidates(
  HaikuoStore store,
  List<HaikuoClipboardCandidate> candidates, {
  required String origin,
}) async {
  final items = <HaikuoBatchItemOutcome>[];
  final programs = <HaikuoProgram>[];
  final siteIds = <String>[];
  for (final candidate in candidates) {
    try {
      // 站点分享（2026-12-15 用户令）：导入/安装的站照云 6 短码
      // 分享，取回的原文先判站点载荷，是就落导入区；不是（海阔
      // 口令）拿取回原文走原链，云短码只取一次不重复烧读数。
      var text = candidate.text;
      var payload = parseSiteShareLongCode(text);
      if (payload == null && !looksLikeSiteShareCode(text)) {
        final resolved = await fetchCloudShareText(
          text,
          client: store.httpClient,
        );
        if (resolved != null) {
          payload = parseSiteShareLongCode(resolved);
          if (payload == null) text = resolved;
        }
      }
      if (payload != null) {
        final entries = await importSiteSharePayload(payload);
        siteIds.addAll([for (final entry in entries) entry.id]);
        items.add(
          HaikuoBatchItemOutcome(
            label: candidate.label,
            importedNames: [for (final entry in entries) entry.name],
          ),
        );
        continue;
      }
      final result = await store.importText(text, origin: origin);
      if (result.total == 0) {
        items.add(
          HaikuoBatchItemOutcome(
            label: candidate.label,
            replacedNames: result.replacedNames,
            failure: result.summary,
          ),
        );
        continue;
      }
      final imported = [...result.added, ...result.updated];
      programs.addAll(imported);
      items.add(
        HaikuoBatchItemOutcome(
          label: candidate.label,
          importedNames: [for (final program in imported) program.name],
          replacedNames: result.replacedNames,
        ),
      );
    } on HaikuoFormatException catch (error) {
      items.add(
        HaikuoBatchItemOutcome(label: candidate.label, failure: error.message),
      );
    } on StateError catch (error) {
      // 站点分享导入的中文原因（校验/落盘）别吞成一句「导入失败」，
      // 用户截图回来没法定位（2026-12-15 短码不能导入）。
      items.add(
        HaikuoBatchItemOutcome(label: candidate.label, failure: error.message),
      );
    } catch (_) {
      items.add(
        HaikuoBatchItemOutcome(label: candidate.label, failure: '导入失败'),
      );
    }
  }
  return HaikuoBatchImportReport(
    items: items,
    importedPrograms: programs,
    importedSiteIds: siteIds,
  );
}
