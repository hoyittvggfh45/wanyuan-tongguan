import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show ByteData, rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'app_log.dart';
import 'gzip_sniff.dart';
import 'import_debug_log.dart';
import 'import_failure_record.dart';
import 'import_memory_pragmas.dart';
import 'live_sources.dart';
import 'public_folder.dart';
import 'site_library_bundle.dart';
import 'site_library_hot_files.dart';
import 'sql_text_stream.dart';

/// 站点库服务层（2026-11-27 站点库批）：独立第三库，物理文件落在
/// 应用支持目录 `site_library/site_library.db`，与女优库双槽完全
/// 隔离（不占槽、没有切换语义，只有导入/重导/删除三动作）。
/// 绝不使用 `MYTV/db/站点库.db`——那个名字已被播放记录库占用。
///
/// 导入链照女优库 .sql 导入的「流式执行＋先验后换」骨架，但校验器
/// 独立且更严：站点库是代码分发（一份 .sql ＝一份任意代码执行
/// 授权），必须验整库内容哈希（payload_sha256）与 HMAC 签名，
/// 还要逐行验 code_sha256 与 code_text 实算一致；任一项不过整库
/// 拒、旧库一字不动。
///
/// 本文件自带拆分器/执行器抽象（不跨域 import 女优库的类），
/// 测试可注入假执行器。

/// 站点库签名密钥（与生成器钉死）：HMAC-SHA256 的 key。
const siteLibrarySignKey = 'xiuxian-site-library-v1';

/// 历史常量：站点库格式版本门已于 2026-11-28 拆除（用户令
/// 「数据库版本彻底取消」），本常量不再参与任何比对，仅作旧
/// 注入通道的兼容默认值留痕。版本三字段仍是签名 payload 的
/// 组成部分，验签照旧覆盖、只是不与期望值比对。
const siteLibrarySupportedFormatVersion = '1';

/// 本软件的核心版本。2026-11-28 取消核心门后只作留痕（生成
/// 清单时写下、验签 payload 覆盖），不再与库里的值比对。
const siteLibraryDefaultCoreVersion = '2026.11.27';

/// ext 直带上限：超过这个长度的 ext 落盘成文件，条目里只留路径。
const siteLibraryExtInlineLimit = 4096;

/// 计算整库内容哈希（与生成器口径钉死）：
/// parts ＝ 每站 `S|{site_id}|{kind}|{name}` ＋ 每代码行
/// `C|{site_id}|{code_sha256}` ＋ 每资产 `A|{asset_id}|{md5}`
/// ＋ 清单行 `M|{format_version}|{core_version}|{library_version}`；
/// 全 parts 按 UTF-8 字节序排序、'\n' 连接、UTF-8 取 sha256 hex。
/// 版本三字段在签名范围内：篡改任一版本字段，payload 都对不上。
String computeSiteLibraryPayloadSha256({
  required Iterable<({String siteId, String kind, String name})> stations,
  required Iterable<({String siteId, String codeSha256})> codes,
  required Iterable<({String assetId, String md5})> assets,
  required ({String formatVersion, String coreVersion, String libraryVersion})
  manifest,
}) {
  final parts = <String>[
    for (final s in stations) 'S|${s.siteId}|${s.kind}|${s.name}',
    for (final c in codes) 'C|${c.siteId}|${c.codeSha256}',
    for (final a in assets) 'A|${a.assetId}|${a.md5}',
    'M|${manifest.formatVersion}|${manifest.coreVersion}'
        '|${manifest.libraryVersion}',
  ];
  parts.sort(_compareUtf8Bytes);
  return sha256.convert(utf8.encode(parts.join('\n'))).toString();
}

/// 对 payload_sha256 的 HMAC-SHA256 签名（hex）。
String computeSiteLibrarySignature(String payloadSha256) {
  return Hmac(
    sha256,
    utf8.encode(siteLibrarySignKey),
  ).convert(utf8.encode(payloadSha256)).toString();
}

/// UTF-8 字节序比较（不能用 Dart 默认的字符串序：默认按 UTF-16
/// 码元排，与生成器的字节序在非 ASCII 站名上会分叉）。
int _compareUtf8Bytes(String a, String b) {
  final x = utf8.encode(a);
  final y = utf8.encode(b);
  final n = x.length < y.length ? x.length : y.length;
  for (var i = 0; i < n; i++) {
    if (x[i] != y[i]) return x[i] - y[i];
  }
  return x.length - y.length;
}

/// 导入进度：阶段 + 已执行语句数 + 已读字节 + 文件总字节。
/// 与女优库同款形态。
class SiteLibraryProgress {
  const SiteLibraryProgress({
    required this.phase,
    required this.statements,
    required this.bytesRead,
    required this.totalBytes,
  });

  final String phase;
  final int statements;
  final int bytesRead;
  final int totalBytes;

  double get fraction =>
      totalBytes <= 0 ? 0 : (bytesRead / totalBytes).clamp(0, 1);
}

/// 合并文件里一段的落位结果（分段导入器产出）：[segment] 是
/// site/actress/magnet，[ok] 为该段是否落位成功，失败时 [error]
/// 是中文拒因（只拒该段、别段照常）；[detail] 是成功时的人话
/// 计数（如「639 个站」「作品 449,339」），供管理页逐段回报。
class SiteLibrarySegmentResult {
  const SiteLibrarySegmentResult({
    required this.segment,
    required this.ok,
    this.error,
    this.detail,
  });

  final String segment;
  final bool ok;
  final String? error;
  final String? detail;

  /// 段的人话名（界面用）。
  String get segmentLabel => switch (segment) {
    'site' => '站点库',
    'actress' => '演员库',
    'magnet' => '磁力库',
    _ => segment,
  };
}

/// 导入结果：失败时 [error] 为中文原因、旧库不动。
/// 合并文件导入时 [segmentResults] 逐段带结果（整文件签名不过
/// 时为空、只有一条全拒原因）；单段文件导入时为空。
class SiteLibraryImportOutcome {
  const SiteLibraryImportOutcome({
    required this.ok,
    this.error,
    this.stationCount = 0,
    this.libraryVersion,
    this.segmentResults = const [],
  });

  final bool ok;
  final String? error;
  final int stationCount;
  final String? libraryVersion;
  final List<SiteLibrarySegmentResult> segmentResults;
}

/// 站点库里的一站（stations 主表＋station_code 分表合并后的视图）。
class SiteLibraryStation {
  const SiteLibraryStation({
    required this.siteId,
    required this.canonId,
    required this.name,
    required this.kind,
    required this.zone,
    required this.contentType,
    required this.isAdult,
    required this.sortOrder,
    this.verifyNote,
    this.fileName,
    this.codeSha256,
    this.className,
    this.jarAssetId,
    this.ext,
    this.codeFilePath,
    this.extFilePath,
  });

  /// 库内稳定 id（stations.site_id）。
  final String siteId;

  /// 归一后的裸 id（canon_id 列；缺列/为空时回落 siteId）。
  final String canonId;

  final String name;

  /// pyImport/legadoImport/jarImport/nativeGate/liveM3u/livePlatform。
  final String kind;

  /// 分区：video/drama/novel/comic/audio/live。
  final String zone;

  final String? contentType;
  final bool isAdult;
  final int sortOrder;
  final String? verifyNote;

  /// station_code 侧字段（jar 站可只有 className/jarAssetId）。
  final String? fileName;
  final String? codeSha256;
  final String? className;
  final String? jarAssetId;

  /// 小 ext 直带；大 ext 落盘后为 null，看 [extFilePath]。
  final String? ext;

  /// code_text 按哈希落盘后的本地路径（无代码行为 null）。
  final String? codeFilePath;

  /// 大 ext 落盘路径（ext 直带时为 null）。
  final String? extFilePath;
}

/// 随包名单（roster.json）一行：只有名/分区/成人/排序/kind，
/// 不含任何代码。
class SiteLibraryRosterEntry {
  const SiteLibraryRosterEntry({
    required this.id,
    required this.name,
    required this.zone,
    required this.adult,
    required this.sort,
    required this.kind,
  });

  /// 归一后的裸 id（canon）。
  final String id;
  final String name;
  final String zone;
  final bool adult;
  final int sort;
  final String kind;
}

/// 解析名单文本：顶层可以是数组，也可以是带 stations/roster
/// 数组的对象。坏行跳过，不整份失败。
List<SiteLibraryRosterEntry> parseSiteLibraryRoster(String text) {
  final decoded = jsonDecode(text);
  final List<dynamic> rows;
  if (decoded is List) {
    rows = decoded;
  } else if (decoded is Map) {
    final inner = decoded['stations'] ?? decoded['roster'];
    rows = inner is List ? inner : const [];
  } else {
    rows = const [];
  }
  final out = <SiteLibraryRosterEntry>[];
  for (final raw in rows) {
    if (raw is! Map) continue;
    final id = '${raw['id'] ?? raw['canon_id'] ?? raw['canonId'] ?? ''}'.trim();
    if (id.isEmpty) continue;
    final adultRaw = raw['adult'] ?? raw['is_adult'] ?? raw['isAdult'];
    out.add(
      SiteLibraryRosterEntry(
        id: id,
        name: '${raw['name'] ?? id}',
        zone: '${raw['zone'] ?? 'video'}',
        adult: adultRaw == true || adultRaw == 1 || adultRaw == '1',
        sort:
            (raw['sort'] as num?)?.toInt() ??
            (raw['sort_order'] as num?)?.toInt() ??
            (raw['sortOrder'] as num?)?.toInt() ??
            0,
        kind: '${raw['kind'] ?? ''}',
      ),
    );
  }
  return out;
}

/// 名单原始行 → [SiteLibraryStation]（资产直读组表用）：与
/// [parseSiteLibraryRoster] 同源同容错（坏行跳过），但保留
/// siteId 并把名单级字段补齐成站点行。roster.json 的行只有
/// id/siteId/name/zone/adult/sort/kind 七键（打包名单实测），
/// 代码侧字段（文件路径/ext）一律留空；jar 行的资产 id 与
/// 类名从 siteId 形态 jar:<资产>:<类名> 推导，与装库产出的
/// 登记行对齐。
List<SiteLibraryStation> parseBundledRosterStations(String text) {
  final decoded = jsonDecode(text);
  final List<dynamic> rows;
  if (decoded is List) {
    rows = decoded;
  } else if (decoded is Map) {
    final inner = decoded['stations'] ?? decoded['roster'];
    rows = inner is List ? inner : const [];
  } else {
    rows = const [];
  }
  final out = <SiteLibraryStation>[];
  for (final raw in rows) {
    if (raw is! Map) continue;
    final canonId = '${raw['id'] ?? raw['canon_id'] ?? raw['canonId'] ?? ''}'
        .trim();
    final siteId = '${raw['siteId'] ?? raw['site_id'] ?? canonId}'.trim();
    if (siteId.isEmpty) continue;
    final kind = '${raw['kind'] ?? ''}';
    final adultRaw = raw['adult'] ?? raw['is_adult'] ?? raw['isAdult'];
    String? jarAssetId;
    String? className;
    if (kind == 'jarImport' && siteId.startsWith('jar:')) {
      final segments = siteId.split(':');
      if (segments.length >= 3) {
        jarAssetId = segments[1];
        className = segments.sublist(2).join(':');
      }
    }
    out.add(
      SiteLibraryStation(
        siteId: siteId,
        canonId: canonId.isEmpty ? siteId : canonId,
        name: '${raw['name'] ?? siteId}',
        kind: kind,
        zone: '${raw['zone'] ?? 'video'}',
        contentType: '${raw['zone'] ?? 'video'}',
        isAdult: adultRaw == true || adultRaw == 1 || adultRaw == '1',
        sortOrder:
            (raw['sort'] as num?)?.toInt() ??
            (raw['sort_order'] as num?)?.toInt() ??
            (raw['sortOrder'] as num?)?.toInt() ??
            0,
        jarAssetId: jarAssetId,
        className: className,
      ),
    );
  }
  return out;
}

/// SQL 语句切分器（本站点库自带一份，逻辑与女优库导入同款：
/// 只认单引号字符串里的分号、`''` 是转义、跨行字符串认、
/// `--` 只在字符串外才是行注释）。
class SiteLibrarySqlSplitter {
  final _buffer = StringBuffer();
  var _inString = false;

  List<String> addLine(String line) {
    final out = <String>[];
    var i = 0;
    // 分段写（2026-12-05 加载优化）：旧实现逐字 write 进
    // StringBuffer，45MB 转储一遍要几秒。新实现只在状态切换
    // 点（引号/分号/注释）落段，段内整段 substring 拷贝；状
    // 态机判据与逐字版逐条对齐：串内 '' 是转义、串外 -- 到
    // 行尾是注释、串外 ; 切句、行尾仍在串内补 '\n'。
    var segStart = 0;

    void flushSeg(int end) {
      if (end > segStart) {
        _buffer.write(line.substring(segStart, end));
      }
    }

    while (i < line.length) {
      if (_inString) {
        final q = line.indexOf("'", i);
        if (q < 0) {
          i = line.length;
          break;
        }
        if (q + 1 < line.length && line[q + 1] == "'") {
          i = q + 2; // 转义引号：仍在串内，段继续
          continue;
        }
        _inString = false;
        i = q + 1;
        continue;
      }
      // 串外：取 '、;、- 三者最近的一个命中点。
      var hit = -1;
      var hitKind = 0; // 1=引号 2=分号 3=横杠
      final q = line.indexOf("'", i);
      if (q >= 0) {
        hit = q;
        hitKind = 1;
      }
      final s = line.indexOf(';', i);
      if (s >= 0 && (hit < 0 || s < hit)) {
        hit = s;
        hitKind = 2;
      }
      final d = line.indexOf('-', i);
      if (d >= 0 && (hit < 0 || d < hit)) {
        hit = d;
        hitKind = 3;
      }
      if (hit < 0) {
        i = line.length;
        break;
      }
      if (hitKind == 3) {
        if (hit + 1 < line.length && line[hit + 1] == '-') {
          // 注释：段只写到 hit，本行余下整段丢弃（与逐字版
          // 在此 break 同义）。
          flushSeg(hit);
          segStart = line.length;
          i = line.length;
          break;
        }
        i = hit + 1; // 普通横杠：段继续
        continue;
      }
      if (hitKind == 1) {
        _inString = true;
        i = hit + 1;
        continue;
      }
      // 分号：段（含分号本身）入缓冲，整句出列。
      flushSeg(hit + 1);
      segStart = hit + 1;
      i = hit + 1;
      final statement = _buffer.toString().trim();
      _buffer.clear();
      if (statement.isNotEmpty) out.add(statement);
    }
    flushSeg(line.length);
    if (_inString) _buffer.write('\n');
    return out;
  }

  String? flush() {
    final rest = _buffer.toString().trim();
    _buffer.clear();
    _inString = false;
    return rest.isEmpty ? null : rest;
  }
}

/// 已解析的站点库 SQL 转储（纯 Dart 直读用）：五张表的行，
/// 行形态与执行器 query 的返回一致（列名 → 值），供校验与
/// 服务层组装直接消费。
class SiteLibraryDumpRows {
  SiteLibraryDumpRows({
    required this.meta,
    required this.manifest,
    required this.stationRows,
    required this.codeRows,
    required this.assetRows,
  });

  /// schema_meta 的 key → value。
  final Map<String, String> meta;

  /// manifest 首行（无清单行为 null）。
  final Map<String, Object?>? manifest;

  /// stations 行（转储原序）。
  final List<Map<String, Object?>> stationRows;

  /// station_code 行。
  final List<Map<String, Object?>> codeRows;

  /// station_assets 行。
  final List<Map<String, Object?>> assetRows;
}

/// 各表在转储里的列序（与生成器的 CREATE TABLE 钉死；INSERT
/// 自带列名表时以自带为准）。
const _dumpTableColumns = <String, List<String>>{
  'stations': [
    'site_id',
    'canon_id',
    'name',
    'kind',
    'zone',
    'content_type',
    'is_adult',
    'sort_order',
    'home_url',
    'verify_note',
    'enabled_default',
  ],
  'station_code': [
    'site_id',
    'file_name',
    'code_text',
    'code_sha256',
    'ext',
    'class_name',
    'jar_asset_id',
    'code_size',
  ],
  'station_assets': [
    'asset_id',
    'kind',
    'file_name',
    'md5',
    'sha256',
    'size_bytes',
    'fs_ref',
  ],
  'manifest': [
    'id',
    'library_version',
    'station_count',
    'payload_sha256',
    'signature',
    'format_version',
    'core_version',
  ],
  'schema_meta': ['key', 'value'],
};

final _insertHeadPattern = RegExp(
  r'''^\s*INSERT\s+INTO\s+["`\[]?([A-Za-z_][A-Za-z0-9_]*)["`\]]?\s*(?:\(([^)]*)\))?\s*VALUES\s*''',
  caseSensitive: false,
);

/// 解析一条 INSERT ... VALUES 语句尾部的元组列：从 [start]
/// （第一个 '(' 处）起逐个读 (...)，字面量只认字符串（'' 转
/// 义）/NULL/数字——站点库转储由自家生成器产出，形态封闭；
/// 认不出的字面量抛 FormatException，由调用方按「文件可能
/// 被改过」拒掉整份。
List<List<Object?>> _parseSqlValueTuples(String text, int start) {
  final tuples = <List<Object?>>[];
  var i = start;
  while (i < text.length) {
    final c = text[i];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ',') {
      i++;
      continue;
    }
    if (c == ';') break;
    if (c != '(') {
      throw FormatException('VALUES 元组形态不对（偏移 $i）');
    }
    i++;
    final row = <Object?>[];
    while (true) {
      // 跳过元组内空白。
      while (i < text.length &&
          (text[i] == ' ' ||
              text[i] == '\t' ||
              text[i] == '\n' ||
              text[i] == '\r')) {
        i++;
      }
      if (i >= text.length) {
        throw const FormatException('VALUES 元组未闭合');
      }
      final ch = text[i];
      if (ch == "'") {
        i++;
        // 快路（2026-12-05 加载优化）：字符串字面量是大头
        // （code_text 动辄几十 KB），逐字写 StringBuffer 在
        // 45MB 转储上要几秒。改用 indexOf 找下一个引号、整段
        // substring 拷贝；只有 '' 转义处才分段拼接，语义与逐
        // 字版逐字一致（无引号/以 '' 结尾等边界同判）。
        final buffer = StringBuffer();
        var closed = false;
        while (true) {
          final q = text.indexOf("'", i);
          if (q < 0) break; // 没有闭合引号：closed 保持 false，下方抛错
          if (q + 1 < text.length && text[q + 1] == "'") {
            buffer.write(text.substring(i, q));
            buffer.write("'");
            i = q + 2;
            continue;
          }
          buffer.write(text.substring(i, q));
          i = q + 1;
          closed = true;
          break;
        }
        if (!closed) {
          throw const FormatException('VALUES 字符串未闭合');
        }
        row.add(buffer.toString());
      } else if (ch == ')') {
        i++;
        break;
      } else if (ch == ',') {
        i++;
        continue;
      } else {
        // 数字 / NULL / 其他裸字面量：读到分隔符为止。
        final begin = i;
        while (i < text.length && text[i] != ',' && text[i] != ')') {
          i++;
        }
        final token = text.substring(begin, i).trim();
        if (token.isEmpty) {
          throw FormatException('VALUES 出现空字面量（偏移 $begin）');
        }
        if (token.toUpperCase() == 'NULL') {
          row.add(null);
        } else {
          final asInt = int.tryParse(token);
          if (asInt != null) {
            row.add(asInt);
          } else {
            final asDouble = double.tryParse(token);
            if (asDouble == null) {
              throw FormatException('VALUES 字面量认不出：$token');
            }
            row.add(asDouble);
          }
        }
        continue;
      }
      // 字符串读完后跳过空白，吃掉逗号或闭合括号。
      while (i < text.length &&
          (text[i] == ' ' ||
              text[i] == '\t' ||
              text[i] == '\n' ||
              text[i] == '\r')) {
        i++;
      }
      if (i < text.length && text[i] == ',') {
        i++;
        continue;
      }
      if (i < text.length && text[i] == ')') {
        i++;
        break;
      }
      throw FormatException('VALUES 元组分隔符不对（偏移 $i）');
    }
    tuples.add(row);
  }
  return tuples;
}

/// 纯 Dart 解析站点库 .sql.gz 转储（直读装载用，不经任何
/// SQL 引擎）：解压与否由调用方按内容魔数判定后经 [gzipped]
/// 传入（打包会把 .gz 资产摊平成明文，见
/// [SiteLibraryService._loadBundledAssetBytes]）→ 字节切行
/// （[sqlTextLines]，与导入链同款，避开运行时分块解码在真
/// 机切坏汉字的前科）→ 语句切分（[SiteLibrarySqlSplitter]）
/// → 只收五张表的 INSERT 行并按列序组装成行。校验不在这里
/// 做（见 [validateSiteLibraryDumpRows]，与导入校验同口径）。
Future<SiteLibraryDumpRows> parseSiteLibrarySqlDump(
  Stream<List<int>> gzippedBytes, {
  bool gzipped = true,
}) async {
  final meta = <String, String>{};
  Map<String, Object?>? manifest;
  final stationRows = <Map<String, Object?>>[];
  final codeRows = <Map<String, Object?>>[];
  final assetRows = <Map<String, Object?>>[];

  void handleStatement(String statement) {
    final match = _insertHeadPattern.firstMatch(statement);
    if (match == null) return;
    final table = match.group(1)!.toLowerCase();
    final schema = _dumpTableColumns[table];
    if (schema == null) return;
    var columns = schema;
    final declared = match.group(2);
    if (declared != null && declared.trim().isNotEmpty) {
      columns = [
        for (final part in declared.split(','))
          part.trim().replaceAll(RegExp(r'''^["`\[]|["`\]]$'''), ''),
      ];
    }
    final tuples = _parseSqlValueTuples(statement, match.end);
    for (final tuple in tuples) {
      if (tuple.length != columns.length) {
        throw FormatException(
          'VALUES 列数对不上：$table 写 ${tuple.length} 列、应为 ${columns.length} 列',
        );
      }
      final row = <String, Object?>{
        for (var i = 0; i < columns.length; i++) columns[i]: tuple[i],
      };
      switch (table) {
        case 'schema_meta':
          meta['${row['key']}'] = '${row['value']}';
        case 'manifest':
          manifest ??= row;
        case 'stations':
          stationRows.add(row);
        case 'station_code':
          codeRows.add(row);
        case 'station_assets':
          assetRows.add(row);
      }
    }
  }

  final splitter = SiteLibrarySqlSplitter();
  // 打包链可能把 .sql.gz 就地解成 .sql（AGP 资源压缩会这么干），
  // 所以两种形态都收：gzipped=false 时直接按行切。
  final lines = sqlTextLines(
    gzipped ? gzippedBytes.transform(gzip.decoder) : gzippedBytes,
  );
  await for (final line in lines) {
    for (final statement in splitter.addLine(line)) {
      handleStatement(statement);
    }
  }
  final tail = splitter.flush();
  if (tail != null) handleStatement(tail);
  return SiteLibraryDumpRows(
    meta: meta,
    manifest: manifest,
    stationRows: stationRows,
    codeRows: codeRows,
    assetRows: assetRows,
  );
}

/// 直读转储的全量校验：与 [SiteLibraryImporter] 的临时库校验
/// 同口径同判据（format → 站数对平 → 每行代码哈希实算 →
/// payload 重算 → HMAC 验签），不合格抛带中文原因的
/// StateError。版本字段不设门（2026-11-28 令），只是签名
/// payload 的材料。
({String version, int count}) validateSiteLibraryDumpRows(
  SiteLibraryDumpRows dump,
) {
  if (dump.meta['format'] != 'site_library') {
    throw StateError('不是站点库（format 不对）');
  }
  final manifest = dump.manifest;
  if (manifest == null) {
    throw StateError('站点库缺清单行（manifest），已拒绝');
  }
  final version = '${manifest['library_version'] ?? ''}';
  final declaredCount = (manifest['station_count'] as num?)?.toInt() ?? -1;
  if (declaredCount != dump.stationRows.length) {
    throw StateError(
      '站数对不上：清单写 $declaredCount、实际 ${dump.stationRows.length}，已拒绝',
    );
  }
  final metaCount = int.tryParse(dump.meta['station_count'] ?? '');
  if (metaCount != null && metaCount != dump.stationRows.length) {
    throw StateError('站数对不上：库信息与实际不一致，已拒绝');
  }
  for (final row in dump.codeRows) {
    final codeText = row['code_text'];
    if (codeText == null) continue;
    final actual = sha256.convert(utf8.encode('$codeText')).toString();
    if (actual != '${row['code_sha256']}') {
      throw StateError('代码哈希对不上：${row['site_id']}，已拒绝整库');
    }
  }
  final payload = computeSiteLibraryPayloadSha256(
    stations: [
      for (final row in dump.stationRows)
        (
          siteId: '${row['site_id']}',
          kind: '${row['kind']}',
          name: '${row['name']}',
        ),
    ],
    codes: [
      for (final row in dump.codeRows)
        (siteId: '${row['site_id']}', codeSha256: '${row['code_sha256']}'),
    ],
    assets: [
      for (final row in dump.assetRows)
        (assetId: '${row['asset_id']}', md5: '${row['md5']}'),
    ],
    manifest: (
      formatVersion: '${manifest['format_version'] ?? ''}',
      coreVersion: '${manifest['core_version'] ?? ''}',
      libraryVersion: version,
    ),
  );
  if (payload != '${manifest['payload_sha256']}') {
    throw StateError('整库内容哈希对不上，已拒绝（文件可能被改过）');
  }
  final signature = manifest['signature'];
  if (signature == null || '$signature'.isEmpty) {
    throw StateError('站点库没有签名，已拒绝');
  }
  if ('$signature' != computeSiteLibrarySignature(payload)) {
    throw StateError('站点库签名不对，已拒绝');
  }
  return (version: version, count: dump.stationRows.length);
}

/// 站点库 SQL 执行器抽象：生产用 sqflite，测试用假实现。
abstract class SiteLibrarySqlExecutor {
  Future<void> execute(String sql);
  Future<void> executeBatch(List<String> statements);
  Future<List<Map<String, Object?>>> query(String sql);
  Future<void> close();
}

/// sqflite 实现：批处理走 Batch，一次通道调用交一整批。
class SqfliteSiteLibraryExecutor implements SiteLibrarySqlExecutor {
  SqfliteSiteLibraryExecutor(this._db);

  final Database _db;

  @override
  Future<void> execute(String sql) => _db.execute(sql);

  @override
  Future<void> executeBatch(List<String> statements) async {
    final batch = _db.batch();
    for (final statement in statements) {
      batch.execute(statement);
    }
    await batch.commit(noResult: true);
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql) => _db.rawQuery(sql);

  @override
  Future<void> close() => _db.close();
}

/// 取消导入时抛这个，调用方按“已取消，数据库未改动”收尾。
class SiteLibraryImportCancelled implements Exception {}

/// 站点库 .sql 导入器：流式执行到临时库（分批事务）→ 打开临时库
/// 全量校验 → 旧库改 .bak → 临时库就位。失败/取消：临时文件删、
/// 旧库一字不动。
class SiteLibraryImporter {
  SiteLibraryImporter({
    this.batchSize = 1000,
    this.currentCoreVersion = siteLibraryDefaultCoreVersion,
    Future<SiteLibrarySqlExecutor> Function(String tempPath)? executorFactory,
  }) : _executorFactory =
           executorFactory ??
           ((tempPath) async {
             final db = await openDatabase(tempPath, singleInstance: false);
             return SqfliteSiteLibraryExecutor(db);
           });

  final int batchSize;

  /// 兼容保留字段：取消核心门后不再参与比对（见文件头常量）。
  final String currentCoreVersion;

  final Future<SiteLibrarySqlExecutor> Function(String tempPath)
  _executorFactory;

  /// 把 .sql / .sql.gz 流式执行进临时库并校验，成功才顶替
  /// [dbPath]。本方法不关任何已有连接：调用方（服务层）的读连接
  /// 是短开短关的，换名时没有连接占着目标文件。
  Future<SiteLibraryImportOutcome> importFile({
    required String sqlPath,
    required String dbPath,
    required void Function(SiteLibraryProgress) onProgress,
    bool Function()? isCancelled,
  }) async {
    final sqlFile = File(sqlPath);
    if (dbPath.isEmpty) {
      return const SiteLibraryImportOutcome(ok: false, error: '没有可替换的数据库路径');
    }
    if (!await sqlFile.exists() || await sqlFile.length() == 0) {
      return const SiteLibraryImportOutcome(ok: false, error: '选中的文件不存在或为空');
    }
    final lower = sqlPath.toLowerCase();
    final isGz = lower.endsWith('.gz');
    if (!lower.endsWith('.sql') && !isGz) {
      return const SiteLibraryImportOutcome(
        ok: false,
        error: '只认 .sql 或 .sql.gz 文件',
      );
    }
    final totalBytes = await sqlFile.length();
    await ImportDebugLog.reset('站点数据文件（单段） $sqlPath');
    final tempPath = '$dbPath.importing';
    final tempFile = File(tempPath);
    try {
      if (await tempFile.exists()) await tempFile.delete();
    } catch (_) {
      return const SiteLibraryImportOutcome(
        ok: false,
        error: '临时库文件删不掉，请先确认没有别的导入在跑',
      );
    }

    SiteLibrarySqlExecutor? executor;
    try {
      executor = await _executorFactory(tempPath);
      await executor.execute('PRAGMA foreign_keys=OFF');
      await executor.execute('PRAGMA synchronous=OFF');
      // 导入临时连接内存纪律（缓存 32MB＋关映射，见
      // import_memory_pragmas.dart 的账本）。
      await applyImportMemoryPragmas(executor.execute);
      var statements = 0;
      var bytesRead = 0;
      var lastReportedBytes = 0;
      final splitter = SiteLibrarySqlSplitter();
      final pendingInserts = <String>[];

      Future<void> flushInserts() async {
        if (pendingInserts.isEmpty) return;
        final batch = List<String>.of(pendingInserts);
        pendingInserts.clear();
        await executor!.executeBatch(batch);
        statements += batch.length;
        onProgress(
          SiteLibraryProgress(
            phase: '正在导入',
            statements: statements,
            bytesRead: bytesRead,
            totalBytes: totalBytes,
          ),
        );
      }

      void checkCancelled() {
        if (isCancelled != null && isCancelled()) {
          throw SiteLibraryImportCancelled();
        }
      }

      // 解压按内容嗅探不按扩展名：包内资产被打包摊平时临时
      // 文件名仍是 .sql.gz、字节却已是明文（见 gzip_sniff.dart）。
      final byteStream = maybeGunzipStream(sqlFile.openRead());
      final lines = sqlTextLines(
        byteStream.map((chunk) {
          bytesRead += chunk.length;
          return chunk;
        }),
      );
      await for (final line in lines) {
        checkCancelled();
        for (final statement in splitter.addLine(line)) {
          final head = _statementHead(statement);
          if (head == 'BEGIN' || head == 'COMMIT') continue;
          if (_isStatisticsStatement(statement, head)) continue;
          if (head == 'INSERT') {
            pendingInserts.add(statement);
            if (pendingInserts.length >= batchSize) {
              await flushInserts();
              checkCancelled();
            }
          } else {
            await flushInserts();
            await executor.execute(statement);
            statements++;
          }
        }
        if (bytesRead - lastReportedBytes >= 1024 * 1024) {
          lastReportedBytes = bytesRead;
          onProgress(
            SiteLibraryProgress(
              phase: '正在导入',
              statements: statements,
              bytesRead: bytesRead,
              totalBytes: totalBytes,
            ),
          );
        }
      }
      final tail = splitter.flush();
      if (tail != null) {
        final head = _statementHead(tail);
        if (head != 'BEGIN' &&
            head != 'COMMIT' &&
            !_isStatisticsStatement(tail, head)) {
          if (head == 'INSERT') {
            pendingInserts.add(tail);
          } else {
            await executor.execute(tail);
            statements++;
          }
        }
      }
      await flushInserts();
      checkCancelled();

      onProgress(
        SiteLibraryProgress(
          phase: '正在校验',
          statements: statements,
          bytesRead: bytesRead,
          totalBytes: totalBytes,
        ),
      );
      final validated = await _validate(executor);
      checkCancelled();
      await executor.close();
      executor = null;

      // 换库（原子化，2026-11-29 批）：现库先改名成 .bak、临
      // 时库再改名就位——全程改名不拷贝（旧实现整份拷贝现库：
      // 慢、占盘，拷贝途中被杀还会留下半份 .bak）。进程若恰
      // 好在两步之间被杀，现库缺失但 .bak 完好，服务层
      // load() 开头会先把 .bak 改名恢复。
      final liveFile = File(dbPath);
      final bakFile = File('$dbPath.bak');
      final liveExists = await liveFile.exists();
      try {
        if (liveExists) {
          if (await bakFile.exists()) await bakFile.delete();
          await liveFile.rename(bakFile.path);
        }
        await tempFile.rename(dbPath);
      } catch (e) {
        if (!await liveFile.exists() && liveExists) {
          try {
            await bakFile.rename(dbPath);
          } catch (_) {}
        }
        return SiteLibraryImportOutcome(
          ok: false,
          error: '换库失败：${sanitizeImportFailureReason('$e')}（已恢复原库）',
        );
      }
      return SiteLibraryImportOutcome(
        ok: true,
        stationCount: validated.count,
        libraryVersion: validated.version,
      );
    } on SiteLibraryImportCancelled {
      return const SiteLibraryImportOutcome(ok: false, error: '已取消，数据库未改动');
    } catch (e, stack) {
      await ImportDebugLog.record(
        stage: '站点数据导入（单段文件路）',
        error: e,
        stack: stack,
      );
      return SiteLibraryImportOutcome(
        ok: false,
        error: '导入失败（站点数据导入）：${importFailureZh(e)}',
      );
    } finally {
      try {
        await executor?.close();
      } catch (_) {}
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }
  }

  /// 全量校验（还在临时库上，不合格抛中文错、旧库不动）：
  /// format 对 → station_count 与 manifest 一致 → 每行
  /// code_sha256 与 code_text 实算一致 → payload 重算一致 →
  /// HMAC 验签（缺失/不符整库拒）。版本字段不设门（2026-11-28
  /// 令拆净）：它们只是签名 payload 的材料，验签覆盖即可。
  Future<({String version, int count})> _validate(
    SiteLibrarySqlExecutor executor,
  ) async {
    Map<String, String> meta;
    try {
      final metaRows = await executor.query(
        'SELECT key, value FROM schema_meta',
      );
      meta = {for (final row in metaRows) '${row['key']}': '${row['value']}'};
    } catch (_) {
      throw StateError('站点库结构不完整：读不到 schema_meta，不是站点库');
    }
    if (meta['format'] != 'site_library') {
      throw StateError('不是站点库（format 不对）');
    }
    List<Map<String, Object?>> manifestRows;
    List<Map<String, Object?>> stationRows;
    List<Map<String, Object?>> codeRows;
    List<Map<String, Object?>> assetRows;
    try {
      manifestRows = await executor.query(
        'SELECT library_version, station_count, payload_sha256, '
        'signature, format_version, core_version '
        'FROM manifest WHERE id=1',
      );
      stationRows = await executor.query(
        'SELECT site_id, kind, name FROM stations',
      );
      codeRows = await executor.query(
        'SELECT site_id, code_sha256, code_text FROM station_code',
      );
      assetRows = await executor.query(
        'SELECT asset_id, md5 FROM station_assets',
      );
    } catch (_) {
      throw StateError('站点库结构不完整：缺表或缺列，不是完整的站点库');
    }
    if (manifestRows.isEmpty) {
      throw StateError('站点库缺清单行（manifest），已拒绝');
    }
    final manifest = manifestRows.first;
    final version = '${manifest['library_version'] ?? ''}';
    final declaredCount = (manifest['station_count'] as num?)?.toInt() ?? -1;
    if (declaredCount != stationRows.length) {
      throw StateError('站数对不上：清单写 $declaredCount、实际 ${stationRows.length}，已拒绝');
    }
    final metaCount = int.tryParse(meta['station_count'] ?? '');
    if (metaCount != null && metaCount != stationRows.length) {
      throw StateError('站数对不上：库信息与实际不一致，已拒绝');
    }
    for (final row in codeRows) {
      final codeText = row['code_text'];
      if (codeText == null) continue;
      final actual = sha256.convert(utf8.encode('$codeText')).toString();
      if (actual != '${row['code_sha256']}') {
        throw StateError('代码哈希对不上：${row['site_id']}，已拒绝整库');
      }
    }
    final formatVersion = manifest['format_version'];
    final coreVersion = manifest['core_version'];
    final payload = computeSiteLibraryPayloadSha256(
      stations: [
        for (final row in stationRows)
          (
            siteId: '${row['site_id']}',
            kind: '${row['kind']}',
            name: '${row['name']}',
          ),
      ],
      codes: [
        for (final row in codeRows)
          (siteId: '${row['site_id']}', codeSha256: '${row['code_sha256']}'),
      ],
      assets: [
        for (final row in assetRows)
          (assetId: '${row['asset_id']}', md5: '${row['md5']}'),
      ],
      manifest: (
        formatVersion: '${formatVersion ?? ''}',
        coreVersion: '${coreVersion ?? ''}',
        libraryVersion: version,
      ),
    );
    if (payload != '${manifest['payload_sha256']}') {
      throw StateError('整库内容哈希对不上，已拒绝（文件可能被改过）');
    }
    final signature = manifest['signature'];
    if (signature == null || '$signature'.isEmpty) {
      throw StateError('站点库没有签名，已拒绝');
    }
    if ('$signature' != computeSiteLibrarySignature(payload)) {
      throw StateError('站点库签名不对，已拒绝');
    }
    // 版本门已全拆（2026-11-28 用户令「数据库版本彻底取消」）：
    // format_version / core_version / schema_version 带什么值都
    // 不拒；三者仍是签名 payload 的组成部分（上面 M 行），篡改
    // 任一都会先死在 payload 对不上那一步——那是验签、不是门。
    return (version: version, count: stationRows.length);
  }

  /// 查询优化器统计语句整类过滤（与女优库同口径）：ANALYZE 与
  /// 往 sqlite_stat1 的 INSERT 不执行、不计数。
  static bool _isStatisticsStatement(String statement, String head) {
    if (head == 'ANALYZE') return true;
    if (head != 'INSERT') return false;
    return RegExp(
      r'''^\s*INSERT\s+INTO\s+["'\[\`]?\s*sqlite_stat1\b''',
      caseSensitive: false,
    ).hasMatch(statement);
  }

  /// 语句头一个词（先去尾部分号，理由同女优库导入器注释）。
  static String _statementHead(String statement) {
    final text = statement.trimLeft().replaceFirst(RegExp(r';\s*$'), '');
    final end = text.indexOf(RegExp(r'\s|\('));
    return (end < 0 ? text : text.substring(0, end)).toUpperCase();
  }
}

/// 站点库服务：读盘加载、名单、导入、删除的状态机。
/// 注册链（SourceRegistry.syncSqlSites）按本类 API 取数。
class SiteLibraryService {
  SiteLibraryService({
    Future<Directory> Function()? supportDirectoryProvider,
    Future<String> Function()? publicRootProvider,
    SiteLibraryImporter? importer,
    this._bundleImporter,
    Future<SiteLibrarySqlExecutor> Function(String path)? readExecutorFactory,
    Future<String> Function(String assetPath)? assetLoader,
    Future<ByteData> Function(String assetPath)? assetBytesLoader,
    Future<SharedPreferences> Function()? prefsProvider,
    this.currentCoreVersion = siteLibraryDefaultCoreVersion,
  }) : _supportDirectoryProvider =
           supportDirectoryProvider ?? getApplicationSupportDirectory,
       _publicRootProvider = publicRootProvider ?? PublicFolder.publicRoot,
       _importer =
           importer ??
           SiteLibraryImporter(currentCoreVersion: currentCoreVersion),
       _readExecutorFactory =
           readExecutorFactory ??
           ((path) async {
             final db = await openDatabase(
               path,
               readOnly: true,
               singleInstance: false,
             );
             return SqfliteSiteLibraryExecutor(db);
           }),
       _assetLoader = assetLoader ?? rootBundle.loadString,
       _assetBytesLoader =
           assetBytesLoader ?? ((path) => rootBundle.load(path)),
       _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  static SiteLibraryService get instance => _shared;
  static final SiteLibraryService _shared = SiteLibraryService();

  /// 兼容保留字段：取消核心门后不再参与比对（见文件头常量）。
  final String currentCoreVersion;

  final Future<Directory> Function() _supportDirectoryProvider;

  /// 手机根目录提供者（MYTV/db 直读入口用；测试可注入）。
  final Future<String> Function() _publicRootProvider;
  final SiteLibraryImporter _importer;

  /// 合并文件分段导入器（可注入；缺省按需现建）。
  final SiteLibraryBundleImporter? _bundleImporter;
  final Future<SiteLibrarySqlExecutor> Function(String path)
  _readExecutorFactory;
  final Future<String> Function(String assetPath) _assetLoader;
  final Future<ByteData> Function(String assetPath) _assetBytesLoader;
  final Future<SharedPreferences> Function() _prefsProvider;

  var _imported = false;
  var _bundledLoad = false;

  /// 主槽站点库来源：bundled=随包内置库，plugin=插件市场装的库
  /// （含手动导入的库）。内置区与插件安装区隔开（2026-12-15
  /// 用户令）：两份库各装各的、各注册各的，同站互不覆盖。
  var _libraryOrigin = 'bundled';
  String get libraryOrigin => _libraryOrigin;

  /// 副槽站表：主槽是插件库时这里装随包库的站，主槽是随包库
  /// 时这里装插件库的站。两份库同时存在才有副槽；注册对账按
  /// 来源分区分开登记（插件行 id 带 plugin: 前缀）。
  var _secondaryStations = <SiteLibraryStation>[];
  var _secondaryOrigin = '';
  List<SiteLibraryStation> get secondaryStations =>
      List.unmodifiable(_secondaryStations);
  String get secondaryOrigin => _secondaryOrigin;

  /// 直读态标记：本会话的站点是靠包内资产纯 Dart 直读装出
  /// 的（盘上 .db 缺失或 sqflite 装库链在该设备走不通时）。
  /// 为真且已有站时，非强制 load() 不许把直读成果冲回名单
  /// 态（syncSqlSites、registry.load 都会顺手调 load()）；
  /// 盘上库真能读时（导入成功后的强制刷新）以盘上库为准、
  /// 清此标记。
  var _directBundledMode = false;
  String? _libraryVersion;
  var _stations = <SiteLibraryStation>[];
  var _libraryFileSizeBytes = 0;
  String? _loadRejectionReason;

  /// 文件戳缓存：mtime+size 未变且已加载过，load() 跳过全量读。
  String? _stamp;

  /// 读路径共飞的装载程（见 [ensureLoadedForRead]）：非 null
  /// 表示一程 ensure 正在跑，多处读点共用这一程，不重复装。
  Future<void>? _readReadyFlight;

  /// 打包/插件站点库装载单飞：安装链、首页弹窗、自愈三路
  /// 并发调用共用同一程。无单飞时多路同写 tmp、同开 sqflite
  /// 库互相等锁，装载弹窗卡住不消失（2026-12-13 合集反馈）。
  Future<void>? _bundledFlight;

  List<SiteLibraryRosterEntry>? _rosterCache;
  List<SiteLibraryStation>? _rosterStationsCache;

  /// 最近一程 load() 的失败是不是「盘上库文件还在、但读不成」
  /// （格式不对/缺清单行/打开或查询抛错）。与「文件根本不在」
  /// （未导入/已被删）严格区分：syncSqlSites 的撤行护栏据此
  /// 决定保留存量行还是照旧撤行（2026-11-29 考古定案：一程
  /// 装载失败不许被放大成永久全空）。load() 每个出口都显式
  /// 赋值，不靠推断。
  var _loadFailedWithLibraryOnDisk = false;
  bool get loadFailedWithLibraryOnDisk => _loadFailedWithLibraryOnDisk;

  bool get imported => _imported;

  /// 站点库装载是否正在飞（首启静默装载/读路径补装/市场装
  /// 完重装）：装载中途盘上库可能正处换名窗口、内存站表还
  /// 没装出，对账与读盘都不许把这一瞬当「未导入」撤行清表。
  bool get loadInFlight => _bundledFlight != null || _readReadyFlight != null;

  /// 直播源是否组齐（市场装站点合集后判断要不要强制重装用）。
  bool get liveSourcesComplete => _liveSourcesComplete;

  /// 站表里有没有直播行。覆盖装残留旧站表可能整表无直播
  /// 行，此时完整性空真、自愈不触发（2026-12-13 定根）。
  bool get hasLiveStations => _liveStationIds.isNotEmpty;

  var _noLiveHealDone = false;

  String? get libraryVersion => _libraryVersion;

  /// 已落盘库未被激活的原因（中文）：只剩结构问题（如缺清单
  /// 行）时 load() 写这里，文件保留不删、仅供内部排查；版本门
  /// 已拆、版本值不再写进这里。正常/未导入时为 null。
  String? get loadRejectionReason => _loadRejectionReason;

  /// 当前装载的站点库是不是包内打包库（首启静默装载的那份）。
  /// 注册链据此给打包站打 bundled 标记、进影视内置区。
  bool get isBundledLoad => _bundledLoad;

  List<SiteLibraryStation> get stations => List.unmodifiable(_stations);

  /// 当前库文件大小（字节；未导入为 0），load() 时刷新。
  int get libraryFileSizeBytes => _libraryFileSizeBytes;

  Future<Directory> _libraryDir() async {
    final support = await _supportDirectoryProvider();
    return Directory('${support.path}/site_library');
  }

  /// 管理页收件文件：选中的文件先拷到这里再导（选择器给的路径
  /// 是临时作用域路径，导入是长任务，先落地，与女优库同款）。
  Future<File> inboxFileFor(String pickedName) async {
    final dir = await _libraryDir();
    await dir.create(recursive: true);
    final safe = pickedName.replaceAll(RegExp(r'[^\w.\-]'), '_');
    return File('${dir.path}/inbox_$safe');
  }

  /// MYTV/db 目录（手机根目录下，与女优库同一个 MYTV/db）。
  ///
  /// 大文件导入的正路（2026-11-28 闪退修复）：系统文件选择器
  /// （file_selector 安卓插件）在选文件时就把整个文件读进内存
  /// 字节数组再过通道——0.90GB 的合并文件在点选那一步就把
  /// 进程撑爆、闪退回桌面，进度界面根本没机会出现（真机录屏
  /// 实证）。MYTV/db 里的文件有真实稳定路径，按路径直接流式
  /// 导入：不经选择器、不拷收件文件、一字节不先进内存。
  Future<Directory> mytvDbDirectory() async {
    final root = await _publicRootProvider();
    return Directory('$root/MYTV/db');
  }

  /// MYTV/db 里可导入的站点库文件（.sql/.sql.gz，按名排序）：
  /// 只列目录取名字与大小，不读内容。目录不存在回空表。
  Future<List<({String name, String path, int sizeBytes})>>
  listMytvDbImportFiles() async {
    final dir = await mytvDbDirectory();
    if (!await dir.exists()) return const [];
    final out = <({String name, String path, int sizeBytes})>[];
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      final lower = name.toLowerCase();
      if (!lower.endsWith('.sql') && !lower.endsWith('.sql.gz')) continue;
      out.add((
        name: name,
        path: entity.path,
        sizeBytes: await entity.length(),
      ));
    }
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  /// 读盘加载：库文件在 `<appSupport>/site_library/site_library.db`。
  /// 存在则打开验 schema_meta/manifest（带文件戳缓存）、读
  /// stations、把 code_text 按哈希落盘、组装 LiveSources.sqlSources；
  /// 不存在则 imported=false、sqlSources 清空（名单态）。
  Future<void> load({bool force = false}) async {
    // 直读态守卫（2026-11-30 内置站可打开治本）：本会话已靠
    // 包内资产直读装出站点时，非强制 load 直接保留现状——
    // 否则 syncSqlSites/登记表 load 顺手的一程 load() 会因
    // 盘上 .db 缺失/读不出把直读成果整表冲回名单态，弹窗显
    // 示回来了、登记行又没了，站还是打不开。force（导入成
    // 功后的刷新）不走守卫，盘上库读成即清直读态。
    if (!force && _directBundledMode && _imported && _stations.isNotEmpty) {
      return;
    }
    final dir = await _libraryDir();
    final dbFile = File('${dir.path}/site_library.db');
    if (!await dbFile.exists()) {
      // 换库两步改名之间进程被杀的恢复（2026-11-29 批）：正
      // 式库缺失但 .bak 完好 → 改名恢复旧库，别让一次闪退
      // 把站点库永久弄丢。
      final bakFile = File('${dir.path}/site_library.db.bak');
      if (await bakFile.exists()) {
        try {
          await bakFile.rename(dbFile.path);
          AppLog.w('site-library', '站点库正式文件缺失，已从 .bak 恢复');
        } catch (_) {}
      }
    }
    if (!await dbFile.exists()) {
      if (loadInFlight) {
        // 装载正在飞且盘上库正处换名窗口（旧库改 .bak、新库
        // 未就位）：这一瞬文件不在不等于未导入，清表会把站表
        // 与直播 sql 源一起冲掉、对账再把登记行全撤落盘，装
        // 完市场插件内置不见正是这条竞态。保持现状，等装载
        // 那程收尾自己赋值。
        return;
      }
      // 文件不在 = 未导入/已被删，不是装载失败（撤行护栏据此
      // 区分，见 loadFailedWithLibraryOnDisk）。
      _loadFailedWithLibraryOnDisk = false;
      _resetState();
      LiveSources.sqlSources = [];
      return;
    }
    // 主槽来源：盘上有插件库文件即插件区主槽，否则随包内置。
    // ensure 链装完会再按实际装的那份校正。
    _libraryOrigin =
        await File('${dir.path}/plugin_site_library.sql.gz').exists() ||
            await File('${dir.path}/plugin_site_library.sql').exists()
        ? 'plugin'
        : 'bundled';
    final stat = await dbFile.stat();
    final stamp = '${stat.modified.millisecondsSinceEpoch}:${stat.size}';
    if (!force && _imported && _stamp == stamp) return;
    // 冷启复用（2026-12-02 站点重载修复）：上面的文件戳捷径只
    // 在进程内成立（_imported/_stamp 都是内存态），冷启恒不命
    // 中——此前每次打开 App 都无条件全量读库（光 station_code
    // 的 code_text 就 31MB 级，经 sqflite 整表过通道再丢弃，
    // 代码文件明明都在盘上）。全量读成功后已把站表索引连同
    // 库文件内容指纹（sha256）落盘，这里先验指纹：内容没变
    // 且索引里的代码/ext 文件都在盘上，就免开库直接复用站
    // 表；任一不符穿落下面的全量读（读成后刷新索引）。
    if (!force && await _tryRestoreDbIndex(dir, dbFile, stat)) {
      try {
        await roster();
      } catch (_) {}
      return;
    }
    SiteLibrarySqlExecutor? executor;
    try {
      executor = await _readExecutorFactory(dbFile.path);
      final metaRows = await executor.query(
        'SELECT key, value FROM schema_meta',
      );
      final meta = {
        for (final row in metaRows) '${row['key']}': '${row['value']}',
      };
      if (meta['format'] != 'site_library') {
        // 文件在、但不是站点库格式：这是失败不是「未导入」，
        // 必须可见（2026-11-29 复查补）：此前此处静默回名单态，
        // 与真未导入无从区分，真机三区全 0 时无痕可查。
        _resetState();
        _loadFailedWithLibraryOnDisk = true;
        _loadRejectionReason = '站点库格式不对（不是站点库文件）';
        LiveSources.sqlSources = [];
        unawaited(
          ImportFailureStore.record(
            scopeZh: ImportFailureStore.scopeBundledLoad,
            reasonZh: '站点库格式不对（不是站点库文件），已回名单态',
          ),
        );
        return;
      }
      final manifestRows = await executor.query(
        'SELECT library_version, format_version, core_version '
        'FROM manifest WHERE id=1',
      );
      final version = manifestRows.isEmpty
          ? null
          : '${manifestRows.first['library_version']}';
      // 版本门已拆（2026-11-28 令）：落盘库只查结构——清单行
      // 缺失仍不激活（文件保留不删，原因写 loadRejectionReason
      // 仅供内部排查）；版本字段带什么值都不拦。
      if (manifestRows.isEmpty) {
        _resetState();
        _loadFailedWithLibraryOnDisk = true;
        _loadRejectionReason = '站点库缺清单行（manifest）';
        LiveSources.sqlSources = [];
        // 同上：文件在却读不成库是失败，落盘记录让管理页失败
        // 卡能展示（此前只有内部字段、界面不可见）。
        unawaited(
          ImportFailureStore.record(
            scopeZh: ImportFailureStore.scopeBundledLoad,
            reasonZh: '站点库缺清单行（manifest），已回名单态',
          ),
        );
        return;
      }
      final stationRows = await executor.query(
        'SELECT site_id, canon_id, name, kind, zone, content_type, '
        'is_adult, sort_order, verify_note FROM stations '
        'ORDER BY sort_order, name',
      );
      final codeRows = await executor.query(
        'SELECT site_id, file_name, code_text, code_sha256, ext, '
        'class_name, jar_asset_id FROM station_code',
      );
      final codeBySite = {for (final row in codeRows) '${row['site_id']}': row};
      final stations = await _materializeAll(dir, stationRows, codeBySite);
      _stations = stations;
      _imported = true;
      _directBundledMode = false;
      _loadFailedWithLibraryOnDisk = false;
      _loadRejectionReason = null;
      _libraryVersion = version;
      _libraryFileSizeBytes = stat.size;
      _stamp = stamp;
      await _assembleLiveSources();
      if (!await _liveReadyAfterBuiltin()) {
        // 直播行在、直播源没组齐（代码文件落盘失败等）：这次
        // 装载不算完整成功——不落文件戳、不写站表索引，下次
        // load/ensure 照常重试全量读重新落盘。此前残缺装载
        // 照常落戳写索引，之后每程都命中缓存跳过，直播源
        // 永久消失且无自愈（2026-12-12 群友报障：导入演员
        // 库＋装全部插件后直播源没了，大文件导入与批量装
        // 插件期间落盘撞失败即中招）。
        _stamp = null;
        AppLog.w(
          'site-library',
          '直播源未组齐（应有 ${_liveStationIds.length}、实有 '
              '${LiveSources.sqlSources.length}），不落戳不写索引，下次重试',
        );
      } else {
        // 全量读成才落索引（失败路径在 catch 里，绝不写——加载
        // 失败不得落「已加载」标记，下次打开照常重试全量读）。
        unawaited(_writeDbIndexCache(dir, dbFile, stations, version));
      }
    } catch (error, stack) {
      // 库打不开/结构不对：回名单态，不让坏库拖死启动。但绝
      // 不再无声（2026-11-29 +3 真机全 0 复盘）：此前这处全吞
      // 是整条链最大的盲区——load 在真机抛任何错（缺列、文件
      // 损坏、读库失败）都只剩「三区全 0」一个表象，无日志、
      // 无失败记录可查。自此留痕：应用日志＋定点日志＋失败
      // 记录（管理页可见）各一份，中文原因。
      AppLog.w('site-library', '站点库读盘加载失败，已回名单态', error: error, stack: stack);
      unawaited(
        ImportDebugLog.record(stage: '站点库读盘加载', error: error, stack: stack),
      );
      unawaited(
        ImportFailureStore.record(
          scopeZh: ImportFailureStore.scopeBundledLoad,
          reasonZh: '站点库读盘失败：${importFailureZh(error)}',
        ),
      );
      _resetState();
      _loadFailedWithLibraryOnDisk = true;
      LiveSources.sqlSources = [];
    } finally {
      try {
        await executor?.close();
      } catch (_) {}
    }
    // 名单缓存顺带预热（管理页名单行依赖它），失败不挡加载。
    try {
      await roster();
    } catch (_) {}
  }

  /// 全站落盘组装（2026-12-05 加载优化）：逐站串行 await 时
  /// 每站两次文件系统往返（exists＋可能的 write），638 站串
  /// 成一条长链。改成分块并行（每块 32 站），站间无依赖、
  /// 结果顺序与串行版一致；单站失败的隔离在
  /// [_materializeStation] 内部，与旧口径不变。
  Future<List<SiteLibraryStation>> _materializeAll(
    Directory dir,
    List<Map<String, Object?>> rows,
    Map<String, Map<String, Object?>?> codeBySite,
  ) async {
    final out = <SiteLibraryStation>[];
    const chunkSize = 32;
    for (var start = 0; start < rows.length; start += chunkSize) {
      final end = (start + chunkSize > rows.length)
          ? rows.length
          : start + chunkSize;
      out.addAll(
        await Future.wait([
          for (var i = start; i < end; i++)
            _materializeStation(
              dir,
              rows[i],
              codeBySite['${rows[i]['site_id']}'],
            ),
        ]),
      );
    }
    return out;
  }

  /// 一站落盘：code_text 写到 `code/<code_sha256>/<file_name>`
  /// （已存在跳过）；ext 超长写 `code/<code_sha256>.ext` 文件。
  Future<SiteLibraryStation> _materializeStation(
    Directory dir,
    Map<String, Object?> row,
    Map<String, Object?>? codeRow,
  ) async {
    final siteId = '${row['site_id']}';
    final canonRaw = row['canon_id'];
    final canonId = canonRaw == null || '$canonRaw'.isEmpty
        ? siteId
        : '$canonRaw';
    String? fileName;
    String? codeSha256;
    String? className;
    String? jarAssetId;
    String? ext;
    String? codeFilePath;
    String? extFilePath;
    if (codeRow != null) {
      fileName = _nullableText(codeRow['file_name']);
      codeSha256 = _nullableText(codeRow['code_sha256']);
      className = _nullableText(codeRow['class_name']);
      jarAssetId = _nullableText(codeRow['jar_asset_id']);
      ext = _nullableText(codeRow['ext']);
      final codeText = _nullableText(codeRow['code_text']);
      final hashKey = (codeSha256 != null && codeSha256.isNotEmpty)
          ? codeSha256
          : siteId;
      if (codeText != null) {
        final codeDir = Directory('${dir.path}/code/$hashKey');
        final target = File('${codeDir.path}/${fileName ?? 'code.txt'}');
        // 单站落盘失败只丢这一站的代码（计数与名单不受影响）：
        // 此前任一站写文件抛错会冒泡进 load() 的全吞 catch，
        // 整库 639 站一起归零（2026-11-29 +3 真机复盘的脆弱
        // 点之一）。失败留一条日志，站本身照常进表。
        // 落盘重试一次＋空文件重写：大文件导入/批量装插件
        // 期间一次写失败或进程被杀留下的空文件，此前都让这
        // 站代码永久缺席（exists 跳过、装载照常算成功）。
        for (var attempt = 0; attempt < 2; attempt++) {
          try {
            // 已存在不等于完好：旧写法 exists 且非空就跳过，
            // 进程在 writeAsString 中途被杀留下的半截文件会
            // 永久毒化这一站（每次装载都认半截代码、py 语法
            // 错整站打不开）。路径里带 code_sha256，现存文件
            // 必须实算哈希对上才复用；写新文件走临时文件+
            // 改名原子就位，中途被杀只留临时文件不留半截正本
            // （2026-12-16 分片D定根）。
            var reusable = false;
            if (await target.exists() && await target.length() > 0) {
              reusable =
                  codeSha256 == null ||
                  codeSha256.isEmpty ||
                  await _streamedSha256(target) == codeSha256;
            }
            if (!reusable) {
              await codeDir.create(recursive: true);
              final temp = File('${target.path}.tmp');
              await temp.writeAsString(codeText, flush: true);
              await temp.rename(target.path);
            }
            codeFilePath = target.path;
            break;
          } catch (error) {
            if (attempt == 1) {
              AppLog.w('site-library', '站点代码落盘失败，该站暂不可播：$siteId', error: error);
            }
          }
        }
      }
      if (ext != null && ext.length > siteLibraryExtInlineLimit) {
        final extTarget = File('${dir.path}/code/$hashKey.ext');
        try {
          // 同代码文件口径：现存 ext 与库里原文逐字对上才
          // 复用（半截 ext 同样永久毒化），写走临时+改名。
          var reusable = false;
          if (await extTarget.exists()) {
            reusable = await extTarget.readAsString() == ext;
          }
          if (!reusable) {
            await Directory('${dir.path}/code').create(recursive: true);
            final temp = File('${extTarget.path}.tmp');
            await temp.writeAsString(ext, flush: true);
            await temp.rename(extTarget.path);
          }
          extFilePath = extTarget.path;
          ext = null;
        } catch (error) {
          AppLog.w('site-library', '站点 ext 落盘失败：$siteId', error: error);
        }
      }
    }
    return SiteLibraryStation(
      siteId: siteId,
      canonId: canonId,
      name: '${row['name'] ?? siteId}',
      kind: '${row['kind'] ?? ''}',
      zone: '${row['zone'] ?? 'video'}',
      contentType: _nullableText(row['content_type']),
      isAdult: row['is_adult'] == 1 || row['is_adult'] == true,
      sortOrder: (row['sort_order'] as num?)?.toInt() ?? 0,
      verifyNote: _nullableText(row['verify_note']),
      fileName: fileName,
      codeSha256: codeSha256,
      className: className,
      jarAssetId: jarAssetId,
      ext: ext,
      codeFilePath: codeFilePath,
      extFilePath: extFilePath,
    );
  }

  /// 站表里直播行的 id 集（liveM3u＋livePlatform）。
  Set<String> get _liveStationIds => {
    for (final station in _stations)
      if (station.kind == 'liveM3u' || station.kind == 'livePlatform')
        station.siteId,
  };

  /// 直播源是否组齐：站表有直播行时，组装结果必须逐个对上。
  /// 缺任何一个都算装载残缺，调用方据此不落戳/不写缓存/
  /// 触发自愈重装（2026-12-12 直播源消失定根批）。
  bool get _liveSourcesComplete {
    final expected = _liveStationIds;
    if (expected.isEmpty) return true;
    final actual = {for (final s in LiveSources.sqlSources) s.id};
    return expected.every(actual.contains);
  }

  /// 直播真就绪：站表里有直播行且组齐，或随包内置 27 源已
  /// 抽齐（2026-12-14 导入合集后直播没了定根：合集插件库
  /// 无直播行/直播行组不齐时，此前一律判未就绪——自愈删
  /// 缓存重装插件库、ensure 不落戳不写索引，每次冷启整库
  /// 重导入，直播内置抽取被拖住，直播页只剩原生两源，看
  /// 起来就是被合集插件屏蔽。内置常驻口径下直播就绪不押
  /// 在插件库身上：内置抽齐即就绪，插件库只补额外行）。
  bool get _liveReady =>
      (hasLiveStations && _liveSourcesComplete) ||
      LiveSources.assetBuiltinComplete;

  /// 直播未就绪时先抽随包内置再判：抽齐即就绪，不再走
  /// 删缓存/重装插件库的自愈重路。
  Future<bool> _liveReadyAfterBuiltin() async {
    if (_liveReady) return true;
    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: _assetLoader,
      assetBytesLoader: (asset) async {
        final data = await _assetBytesLoader(asset);
        return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      },
      supportDirProvider: _supportDirectoryProvider,
    );
    return _liveReady;
  }

  /// 组装直播 SQL 源：liveM3u 的端点＝落盘文件路径；livePlatform
  /// 按 ext JSON 还原 LiveSource（ext 落盘时先读文件）。
  /// 站行没带路径（旧缓存残站）时按落盘规则推导
  /// `code/<code_sha256>/<file_name>`，文件真在就找回——
  /// 缓存里路径丢了不等于文件丢了。
  Future<void> _assembleLiveSources() async {
    final sources = <LiveSource>[];
    Directory? dir;
    for (final station in _stations) {
      if (station.kind == 'liveM3u') {
        var path = station.codeFilePath;
        if (path == null || !await File(path).exists()) {
          dir ??= await _libraryDir();
          final hashKey =
              (station.codeSha256 != null && station.codeSha256!.isNotEmpty)
              ? station.codeSha256!
              : station.siteId;
          final candidate =
              '${dir.path}/code/$hashKey/${station.fileName ?? 'code.txt'}';
          path = await File(candidate).exists() ? candidate : null;
        }
        if (path == null) continue;
        sources.add(
          LiveSource(
            id: station.siteId,
            name: station.name,
            description: station.verifyNote ?? '站点库直播清单 · 点开即播',
            protocol: LiveProtocol.list,
            endpoints: [path],
            group: station.name,
            adult: station.isAdult,
          ),
        );
      } else if (station.kind == 'livePlatform') {
        var extText = station.ext;
        if (extText == null && station.extFilePath != null) {
          try {
            extText = await File(station.extFilePath!).readAsString();
          } catch (_) {
            extText = null;
          }
        }
        if (extText == null) {
          // 同 liveM3u：旧缓存残站没带 ext 路径时按落盘规则
          // 推导 `code/<code_sha256>.ext`，文件真在就找回。
          dir ??= await _libraryDir();
          final hashKey =
              (station.codeSha256 != null && station.codeSha256!.isNotEmpty)
              ? station.codeSha256!
              : station.siteId;
          try {
            extText = await File(
              '${dir.path}/code/$hashKey.ext',
            ).readAsString();
          } catch (_) {
            extText = null;
          }
        }
        if (extText == null) continue;
        final restored = liveSourceFromExtJson(
          siteId: station.siteId,
          fallbackName: station.name,
          fallbackAdult: station.isAdult,
          extJson: extText,
        );
        if (restored != null) sources.add(restored);
      }
    }
    LiveSources.sqlSources = sources;
  }

  /// 名单文本：热更新名单优先（验过 SHA 才认），没有/坏了回
  /// 落随包 assets/site_library/roster.json（2026-12-16 内置
  /// 站点热更新：名单与站点库成套更新，显示与打开同版）。
  Future<String> _loadRosterText() async {
    try {
      final support = await _supportDirectoryProvider();
      final hot = await readVerifiedBuiltinSiteHotRoster(support);
      if (hot != null) return hot;
    } catch (_) {}
    return _assetLoader('assets/site_library/roster.json');
  }

  /// 热更新装完后清名单/副槽缓存，下一程装载读新套文件。
  void invalidateBuiltinHotUpdateCaches() {
    _rosterCache = null;
    _rosterStationsCache = null;
    if (_secondaryOrigin == 'bundled') {
      _secondaryStations = [];
      _secondaryOrigin = '';
    }
    _noLiveHealDone = false;
  }

  /// 已装热更新内置站点库元信息（没装/坏了回 null）。
  Future<BuiltinSiteHotMeta?> builtinHotMeta() async {
    try {
      return await readBuiltinSiteHotMeta(await _supportDirectoryProvider());
    } catch (_) {
      return null;
    }
  }

  /// 热更新落盘后当场重装内置站点（不用重启）：等在飞的旧
  /// 装载程收尾，再按新套文件跑一程 ensure——主槽是随包库
  /// 时新 sha 戳对不上自动重装，插件库主槽时副槽换新内置
  /// 站。登记对账由调用方随后 syncSqlSites。
  Future<void> reloadAfterBuiltinHotUpdate() async {
    final inFlight = _bundledFlight;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    invalidateBuiltinHotUpdateCaches();
    await ensureBundledSiteLibraryLoaded();
  }

  /// 读内置名单（热更新优先、随包兜底，解析后缓存）。
  Future<List<SiteLibraryRosterEntry>> roster() async {
    final cached = _rosterCache;
    if (cached != null) return cached;
    List<SiteLibraryRosterEntry> parsed;
    try {
      final text = await _loadRosterText();
      parsed = parseSiteLibraryRoster(text);
    } catch (_) {
      parsed = const [];
    }
    _rosterCache = parsed;
    return parsed;
  }

  /// 包内资产直读的站点清单：直接解随包 roster.json 的原始行
  /// 成 [SiteLibraryStation]（不经盘上站点库，解析后缓存）。
  /// 影视弹窗在站点库行缺席时用它兜底组表——内置站显示不再
  /// 押在首启静默装库成败上（2026-11-29 考古定案＋用户「内
  /// 置站零数据库依赖」令）。只有名单级字段：jar 行的资产 id
  /// 与类名靠 siteId 形态（jar:<资产>:<类名>）推导，代码路径
  /// 与 ext 为空——这一层兜底行只供显示组表；站点「打开」由
  /// 直读装载（[_loadBundledDirect]，解 .sql.gz 全量校验后
  /// 落盘代码文件、建真登记行）保证（2026-11-30 治本），本
  /// 兜底只在直读也失败时作最后的显示保底。
  Future<List<SiteLibraryStation>> bundledRosterStations() async {
    final cached = _rosterStationsCache;
    if (cached != null) return cached;
    List<SiteLibraryStation> parsed;
    try {
      final text = await _loadRosterText();
      parsed = parseBundledRosterStations(text);
    } catch (_) {
      parsed = const [];
    }
    _rosterStationsCache = parsed;
    return parsed;
  }

  /// 影视弹窗内置区空态用的装载失败原因（整句中文）：已装上
  /// → null（空态另有原因，不赖装载）；未装上且失败记录正是
  /// 本站点库装载范围 → 拼好的整句，弹窗直接上屏，用户截图
  /// 即可定案设备侧触发步（2026-11-29 考古修法 3）。
  Future<String?> bundledLoadFailureHintZh() async {
    if (_imported) return null;
    // 2026-12-08：影视区站点剥离出版本里，随包没有站点库、影视站模块也
    // 不随包。空态直接指路插件市场，别让用户以为是加载失败。
    if (await _loadBundledAssetBytes() == null) {
      return '影视站点已移到插件市场：我的 → 插件市场，装「影视站点合集」就回来了';
    }
    final record = await ImportFailureStore.read();
    if (record == null ||
        record.scopeZh != ImportFailureStore.scopeBundledLoad) {
      return null;
    }
    return '内置站点装载失败：${record.reasonZh}';
  }

  /// 读路径共用的装载就绪口（2026-11-29 +3 真机全 0 复盘）：
  /// 计数类读点（影视/短剧切站弹窗、直播源列表、站源管理页）
  /// 在算数前先 await 本口——已装好（imported 且有站）直接
  /// 返回；没装好则与冷启同一条 ensure 链共飞一程（多处读
  /// 点同时调只跑一程）。此前读点只读内存现状：冷启那程
  /// ensure 若失败或没跑完，整场会话三区全 0、直播只剩原生
  /// 两源、无任何重试点。失败不缓存：本程跑完仍没装上，下
  /// 次读点调用照样再试一程。
  /// 当前正在飞的读路径装载程；没有装载在跑时为 null。
  ///
  /// 给「只等现成那一程、不自己另起一程」的读点用（登记表
  /// clientFor 冷启兜底）：启动链与各读点入口已经负责发起
  /// ensure，点站 / 搜索扇出时若没有装载在飞，说明那一程
  /// 已经跑完（成或败），再等也等不出新结果，不该为每个
  /// 查不到的站各起一程完整装载 + 一个超时定时器。
  Future<void>? get inFlightReadLoad => _readReadyFlight;

  Future<void> ensureLoadedForRead() {
    if (_imported &&
        _stations.isNotEmpty &&
        _liveSourcesComplete &&
        (hasLiveStations ||
            _noLiveHealDone ||
            LiveSources.assetBuiltinComplete)) {
      return Future.value();
    }
    final inFlight = _readReadyFlight;
    if (inFlight != null) return inFlight;
    // 站表在、直播源缺：残缺装载自愈一程（先按路径推导
    // 找回，找不回就强制重读盘上库重新落盘；盘上无库走
    // 直读重装）。此前这里见站表非空就直接返回，残缺态
    // 被当成装载成功，直播源再也回不来。
    final flight =
        (_imported && _stations.isNotEmpty
                ? _healMissingLiveSources().whenComplete(() {
                    _noLiveHealDone = true;
                  })
                : ensureBundledSiteLibraryLoaded())
            .whenComplete(() {
              _readReadyFlight = null;
            });
    _readReadyFlight = flight;
    return flight;
  }

  /// 直播源缺失自愈：组装推导 → 强制重读盘上库 → 直读重装，
  /// 任一步组齐即停。整体 fail-soft，失败留待下次 ensure 再试。
  Future<void> _healMissingLiveSources() async {
    try {
      // 内置抽齐即就绪：导入的合集插件库无直播行时不许
      // 删缓存重装整库——那正是直播被合集屏蔽的表象。
      if (await _liveReadyAfterBuiltin()) return;
      await _assembleLiveSources();
      if (await _liveReadyAfterBuiltin()) return;
      final dir = await _libraryDir();
      final dbFile = File('${dir.path}/site_library.db');
      if (await dbFile.exists()) {
        await load(force: true);
        if (await _liveReadyAfterBuiltin()) return;
      }
      // 盘上无库或重读仍缺（含站表整表无直播行：此前完整性
      // 空真、自愈第一步就返回，直播永远回不来）：删两份站
      // 表索引缓存后走完整 ensure 链重装资产/插件库，残站
      // 缓存不许再把缺直播的站表喂回来。
      for (final name in [_stationCacheFileName, _dbIndexFileName]) {
        try {
          final cache = File('${dir.path}/$name');
          if (await cache.exists()) await cache.delete();
        } catch (_) {}
      }
      await ensureBundledSiteLibraryLoaded();
    } catch (error) {
      AppLog.w('site-library', '直播源自愈失败，下次再试', error: error);
    }
  }

  /// 包内打包站点库资产（站点段单段化后 gzip 随包，639 站）。
  static const bundledSiteLibraryAssetPath =
      'assets/site_library/site_library.sql.gz';

  /// 打包资产内容戳的 prefs 键：存资产字节的 sha256（内容戳，
  /// 不是版本号——版本概念已按 2026-11-28 令取消）。
  static const _bundledAssetStampKey = 'site_library_bundled_asset_sha256_v1';

  /// 直读戳的 prefs 键：本机已靠纯 Dart 直读装成过打包库时
  /// 存资产 sha256。此后冷启 ensure 先走直读快路，不再每程
  /// 先撞一遍已证实走不通的 sqflite 装库链（慢且必败）；直
  /// 读失败即清戳、回落全链重试。
  static const _bundledDirectStampKey = 'site_library_bundled_direct_sha256_v1';

  /// 站表索引缓存文件名（与包内资产内容戳绑定）。
  static const _stationCacheFileName = 'stations_index.json';

  /// 索引缓存格式版本：字段有增删就加一，旧缓存自动作废。
  static const _stationCacheFormat = 3;

  /// 盘上库站表索引文件名（与库文件内容指纹绑定）：load() 全量
  /// 读库成功后落盘，下次冷启先验指纹、命中就免开库复用站表。
  static const _dbIndexFileName = 'stations_index_db.json';

  /// 盘上库索引格式版本：字段有增删就加一，旧索引自动作废。
  static const _dbIndexFormat = 2;

  /// 缓存站行能不能组出直播源：liveM3u 必须带代码路径，
  /// livePlatform 必须带 ext 或 ext 路径；非直播行恒真。
  bool _cachedLiveStationUsable(SiteLibraryStation station) {
    if (station.kind == 'liveM3u') {
      return station.codeFilePath != null && station.codeFilePath!.isNotEmpty;
    }
    if (station.kind == 'livePlatform') {
      return (station.ext != null && station.ext!.isNotEmpty) ||
          (station.extFilePath != null && station.extFilePath!.isNotEmpty);
    }
    return true;
  }

  /// 读站表索引缓存（2026-12-01 快路）：资产内容戳对得上、且每站
  /// 的代码文件都真在盘上，才认这份缓存；任一不满足就返回 false
  /// 走完整解析重装（缓存坏/代码被清都自愈）。
  Future<bool> _tryLoadStationCache(
    Directory dir, {
    required String assetSha,
    required int sizeBytes,
  }) async {
    try {
      final file = File('${dir.path}/$_stationCacheFileName');
      if (!await file.exists()) return false;
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return false;
      if (raw['format'] != _stationCacheFormat) return false;
      if ('${raw['asset_sha256'] ?? ''}' != assetSha) return false;
      final list = raw['stations'];
      if (list is! List) return false;
      final stations = <SiteLibraryStation>[];
      for (final entry in list) {
        if (entry is! Map) return false;
        final station = _stationFromCache(entry);
        final codePath = station.codeFilePath;
        if (codePath != null && !await File(codePath).exists()) {
          return false;
        }
        // 直播残站（路径/ext 缺失）不认这份缓存：此前只查
        // 「路径非空且文件在」，路径为空的直播行直接放行，
        // 组装时被跳过，缓存命中后直播源永久缺席。
        if (!_cachedLiveStationUsable(station)) return false;
        stations.add(station);
      }
      if (stations.isEmpty) return false;
      // 整表无直播行的缓存不认：各份站点库都带 27 行直播，
      // 无直播必是旧版残留，认了切换列表只剩原生两源。
      if (!stations.any(
        (s) => s.kind == 'liveM3u' || s.kind == 'livePlatform',
      )) {
        return false;
      }
      _stations = stations;
      _imported = true;
      _bundledLoad = true;
      _directBundledMode = true;
      _libraryVersion = '${raw['version'] ?? ''}';
      _libraryFileSizeBytes = sizeBytes;
      _loadFailedWithLibraryOnDisk = false;
      _loadRejectionReason = null;
      _stamp = null;
      await _assembleLiveSources();
      unawaited(
        ImportFailureStore.clearIfScope(ImportFailureStore.scopeBundledLoad),
      );
      AppLog.i('site-library', '站表索引缓存装载完成（${stations.length} 站）');
      return true;
    } catch (error) {
      AppLog.w('site-library', '站表索引缓存读失败，回落全量解析', error: error);
      return false;
    }
  }

  /// 写站表索引缓存：失败只影响下次启动速度，不影响本次装载。
  Future<void> _writeStationCache(
    Directory dir,
    String assetSha,
    String version,
    List<SiteLibraryStation> stations,
  ) async {
    try {
      final payload = <String, Object?>{
        'format': _stationCacheFormat,
        'asset_sha256': assetSha,
        'version': version,
        'stations': [for (final station in stations) _stationToCache(station)],
      };
      await File(
        '${dir.path}/$_stationCacheFileName',
      ).writeAsString(jsonEncode(payload), flush: true);
    } catch (error) {
      AppLog.w('site-library', '站表索引缓存写失败（不影响本次装载）', error: error);
    }
  }

  /// 文件内容指纹（流式 sha256，不整读进内存；与 app_update
  /// 的包指纹同款算法）。
  Future<String> _streamedSha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  /// 写盘上库站表索引：与库文件当下的内容指纹绑死。只在
  /// load() 全量读成功后调（见 load 内注）。先写临时文件再改
  /// 名就位，进程中途被杀也不会留下半份索引把下次复用判死。
  /// 失败只影响下次启动速度，不影响本次装载。
  Future<void> _writeDbIndexCache(
    Directory dir,
    File dbFile,
    List<SiteLibraryStation> stations,
    String? version,
  ) async {
    try {
      // 指纹缓存（2026-12-05 加载优化）：stat 先于 sha 取——
      // 索引里连同记下库文件的 mtime+size，下次冷启 stat 没
      // 变就免整文件流式 sha（45MB 库本机约 1 秒、是冷启
      // load 的最大一笔）。stat 与 sha 绑定同一份索引落盘，
      // 任一对不上都穿落全量校验，不丢验签口径。
      final stat = await dbFile.stat();
      final sha = await _streamedSha256(dbFile);
      // 写盘期间若已有更新一程 load 换掉了站表，本程索引作废
      // 不写：不许拿旧站表配新指纹落盘（换库只经导入单飞链，
      // 导入收尾的强制 load 会自己写一份对平的索引）。
      if (!identical(stations, _stations)) return;
      final payload = <String, Object?>{
        'format': _dbIndexFormat,
        'db_sha256': sha,
        'db_mtime_ms': stat.modified.millisecondsSinceEpoch,
        'db_size': stat.size,
        'version': version ?? '',
        'stations': [for (final station in stations) _stationToCache(station)],
      };
      final target = File('${dir.path}/$_dbIndexFileName');
      final temp = File('${target.path}.tmp');
      await temp.writeAsString(jsonEncode(payload), flush: true);
      await temp.rename(target.path);
    } catch (error) {
      AppLog.w('site-library', '站表索引（DB 指纹）写失败（不影响本次装载）', error: error);
    }
  }

  /// 冷启复用盘上库站表索引：索引在、库文件内容指纹与索引
  /// 落盘时一致、且每站的代码/ext 文件都真在盘上，才认这份
  /// 索引，状态按 load() 全量读成功同口径赋值（imported/站
  /// 表/版本/文件戳齐全），免开库。任一不满足返回 false 走
  /// 全量读（索引坏/库被换/代码被清都自愈）。
  Future<bool> _tryRestoreDbIndex(
    Directory dir,
    File dbFile,
    FileStat stat,
  ) async {
    try {
      final file = File('${dir.path}/$_dbIndexFileName');
      if (!await file.exists()) return false;
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return false;
      if (raw['format'] != _dbIndexFormat) return false;
      final expectedSha = '${raw['db_sha256'] ?? ''}';
      if (expectedSha.isEmpty) return false;
      // 指纹缓存（2026-12-05 加载优化）：索引落盘时记了库文
      // 件的 mtime+size；两者与当前 stat 一字不差就认索引里
      // 的 sha（该 sha 是在全量读成功后实算落盘的），免掉整
      // 文件流式 sha。stat 对不上（换库/文件被动过）才实算
      // sha 比对——实算对上说明内容没变，顺手把 stat 刷进索
      // 引让下次走快路；实算对不上照旧穿落全量读。旧索引没
      // 有 stat 字段时自动走实算路并补写，不需要升格式版。
      final cachedMtime = (raw['db_mtime_ms'] as num?)?.toInt();
      final cachedSize = (raw['db_size'] as num?)?.toInt();
      final statMatches =
          cachedMtime != null &&
          cachedSize != null &&
          cachedMtime == stat.modified.millisecondsSinceEpoch &&
          cachedSize == stat.size;
      if (!statMatches) {
        if (await _streamedSha256(dbFile) != expectedSha) return false;
        unawaited(_refreshDbIndexStat(dir, dbFile, raw, stat));
      }
      final list = raw['stations'];
      if (list is! List) return false;
      final stations = <SiteLibraryStation>[];
      for (final entry in list) {
        if (entry is! Map) return false;
        final station = _stationFromCache(entry);
        final codePath = station.codeFilePath;
        if (codePath != null && !await File(codePath).exists()) {
          return false;
        }
        final extPath = station.extFilePath;
        if (extPath != null && !await File(extPath).exists()) {
          return false;
        }
        // 直播残站不认这份索引（同站表缓存口径）。
        if (!_cachedLiveStationUsable(station)) return false;
        stations.add(station);
      }
      if (stations.isEmpty) return false;
      if (!stations.any(
        (s) => s.kind == 'liveM3u' || s.kind == 'livePlatform',
      )) {
        return false;
      }
      _stations = stations;
      _imported = true;
      _directBundledMode = false;
      _libraryVersion = '${raw['version'] ?? ''}';
      _libraryFileSizeBytes = stat.size;
      _loadFailedWithLibraryOnDisk = false;
      _loadRejectionReason = null;
      _stamp = '${stat.modified.millisecondsSinceEpoch}:${stat.size}';
      await _assembleLiveSources();
      AppLog.i('site-library', '站表索引（DB 指纹）装载完成（${stations.length} 站）');
      return true;
    } catch (error) {
      AppLog.w('site-library', '站表索引（DB 指纹）读失败，回落全量读库', error: error);
      return false;
    }
  }

  /// 索引 stat 刷新（2026-12-05 加载优化）：实算 sha 对上但
  /// stat 与索引里记的对不上时，把当前 stat 补写回索引（内
  /// 容一字不动），下次冷启即可走 stat 快路。先写临时文件再
  /// 改名，与索引写入口径一致；失败只影响下次启动速度。
  Future<void> _refreshDbIndexStat(
    Directory dir,
    File dbFile,
    Map<dynamic, dynamic> raw,
    FileStat stat,
  ) async {
    try {
      // 刷新期间盘上索引已被更新一程换掉就不覆写：重读现盘
      // 索引，sha 与本程认的不是同一份就收手。
      final file = File('${dir.path}/$_dbIndexFileName');
      if (!await file.exists()) return;
      final current = jsonDecode(await file.readAsString());
      if (current is! Map) return;
      if ('${current['db_sha256'] ?? ''}' != '${raw['db_sha256'] ?? ''}') {
        return;
      }
      final payload = <String, Object?>{
        for (final entry in current.entries) '${entry.key}': entry.value,
        'db_mtime_ms': stat.modified.millisecondsSinceEpoch,
        'db_size': stat.size,
      };
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode(payload), flush: true);
      await temp.rename(file.path);
    } catch (error) {
      AppLog.w('site-library', '站表索引 stat 刷新失败（不影响本次装载）', error: error);
    }
  }

  Map<String, Object?> _stationToCache(SiteLibraryStation station) => {
    'sid': station.siteId,
    'cid': station.canonId,
    'n': station.name,
    'k': station.kind,
    'z': station.zone,
    'ct': station.contentType,
    'ad': station.isAdult ? 1 : 0,
    'so': station.sortOrder,
    'vn': station.verifyNote,
    'fn': station.fileName,
    'cs': station.codeSha256,
    'cn': station.className,
    'ja': station.jarAssetId,
    'ex': station.ext,
    'cp': station.codeFilePath,
    'ep': station.extFilePath,
  };

  SiteLibraryStation _stationFromCache(Map<Object?, Object?> entry) {
    String? textValue(Object? value) => value == null ? null : '$value';
    return SiteLibraryStation(
      siteId: '${entry['sid'] ?? ''}',
      canonId: '${entry['cid'] ?? entry['sid'] ?? ''}',
      name: '${entry['n'] ?? entry['sid'] ?? ''}',
      kind: '${entry['k'] ?? ''}',
      zone: '${entry['z'] ?? 'video'}',
      contentType: textValue(entry['ct']),
      isAdult: entry['ad'] == 1 || entry['ad'] == true,
      sortOrder: (entry['so'] as num?)?.toInt() ?? 0,
      verifyNote: textValue(entry['vn']),
      fileName: textValue(entry['fn']),
      codeSha256: textValue(entry['cs']),
      className: textValue(entry['cn']),
      jarAssetId: textValue(entry['ja']),
      ext: textValue(entry['ex']),
      codeFilePath: textValue(entry['cp']),
      extFilePath: textValue(entry['ep']),
    );
  }

  /// 包内站点库转储的另一种形态：打包时被解压成 .sql 时用这个兜底。
  static const bundledSiteLibraryPlainAssetPath =
      'assets/site_library/site_library.sql';

  /// 读站点库转储：插件库优先，其次热更新内置库，最后随包
  /// 资产（.sql.gz 优先、打包摊平成 .sql 时回落明文，gzip
  /// 按魔数判定不信文件名）。读不到返回 null。
  Future<({Uint8List bytes, bool gzipped})?> _loadBundledAssetBytes() async {
    // 插件市场装回来的库优先级高于内置库（有就用插件那份，
    // 内置区走副槽隔开登记，见 ensure 链）。
    final installed = await _loadPluginSiteLibraryBytes();
    if (installed != null) return installed;
    return _loadBundledAssetOnlyBytes();
  }

  /// 「本版没有站点库来源」时清一次老库（marker 记 prefs，只做一次）。
  ///
  /// 只删派生产物（库文件与两份站表索引），不删落盘的站代码文件：站点库
  /// 由插件重新装回来时，同一批代码路径还能直接用，省一次重解析。
  Future<void> _purgeStaleLibraryOnce() async {
    const marker = 'site_library_stripped_purge_v1';
    try {
      final prefs = await _prefsProvider();
      if (prefs.getBool(marker) == true) return;
      final dir = await _libraryDir();
      if (await dir.exists()) {
        for (final name in <String>[
          'site_library.db',
          'site_library.db-wal',
          'site_library.db-shm',
          'stations_index.json',
          'stations_index_db.json',
        ]) {
          final file = File('${dir.path}/$name');
          if (await file.exists()) await file.delete();
        }
      }
      await prefs.remove(_bundledAssetStampKey);
      await prefs.remove(_bundledDirectStampKey);
      await prefs.setBool(marker, true);
      AppLog.w('site-library', '本版不带站点库：已清掉老机器上导入过的库文件');
    } catch (error) {
      AppLog.w('site-library', '清老库文件失败', error: error);
    }
  }

  /// 插件市场装来的站点库（`sitemod` 包里的 `site_library.sql.gz`）。
  ///
  /// 影视区站点剥离出版本里随包没有站点库资产，站点库改由插件装进
  /// `<应用支持目录>/site_library/plugin_site_library.sql.gz`，装完下次
  /// 启动走同一条解析/校验/落盘链（库本身仍带原来的签名与哈希）。
  Future<({Uint8List bytes, bool gzipped})?>
  _loadPluginSiteLibraryBytes() async {
    try {
      final dir = await _libraryDir();
      for (final name in <String>[
        'plugin_site_library.sql.gz',
        'plugin_site_library.sql',
      ]) {
        final file = File('${dir.path}/$name');
        if (!await file.exists()) continue;
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty) continue;
        final gzipped =
            bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
        return (bytes: bytes, gzipped: gzipped);
      }
    } catch (error) {
      AppLog.w('site-library', '插件站点库读取失败', error: error);
    }
    return null;
  }

  /// 包内资产直读装载（2026-11-30 内置站可打开治本）：不经
  /// sqflite、不依赖盘上 site_library.db——直接解包内
  /// .sql.gz（[parseSiteLibrarySqlDump]，纯 Dart），按导入
  /// 同口径全量校验（站数/代码哈希/payload/验签，
  /// [validateSiteLibraryDumpRows]），再走与 load() 同一条
  /// [_materializeStation] 把代码文件落盘、组装直播源。
  /// 装成后服务状态与盘上库装载无区别（imported/站表/直播
  /// 源/ bundled 标记齐全），登记对账照常建真行——内置站自
  /// 此「显示＋打开」都不再押在那程静默装库上。
  ///
  /// 失败不吞：留痕（应用日志＋定点日志＋失败记录，中文原
  /// 因）后返回 false，调用方（ensure 链）按未装上收尾，管
  /// 理页失败卡与弹窗空态能直接展示原因。
  Future<bool> _loadBundledDirect({
    ({Uint8List bytes, bool gzipped})? preloadedAsset,
    String? preloadedAssetSha,
  }) async {
    try {
      // 调用方（ensure）手里已有资产字节与 sha 时直接传进来
      // （2026-12-05 加载优化）：旧实现在这里把 11MB 资产再
      // 读一遍、sha 再算一遍，冷启直读路径近一半时间耗在这
      // 份重复上。
      final asset = preloadedAsset ?? await _loadBundledAssetBytes();
      if (asset == null) return false;
      final bytes = asset.bytes;
      final assetSha = preloadedAssetSha ?? sha256.convert(bytes).toString();
      final dir = await _libraryDir();
      await dir.create(recursive: true);
      // 缓存快路（2026-12-01）：包内 45MB 转储解析一次在真机要十几秒，
      // 每次冷启都重来会让弹窗只好退化到「只有名字的名单」，点站打不开。
      // 装载成功一次后把站表索引写盘（轻量 JSON，代码文件本来就在盘上），
      // 之后冷启只读索引即可，几百毫秒装完。
      if (await _tryLoadStationCache(
        dir,
        assetSha: assetSha,
        sizeBytes: bytes.length,
      )) {
        return true;
      }
      final dump = await parseSiteLibrarySqlDump(
        Stream.value(bytes),
        gzipped: asset.gzipped,
      );
      final validated = validateSiteLibraryDumpRows(dump);
      final codeBySite = {
        for (final row in dump.codeRows) '${row['site_id']}': row,
      };
      // 与 load() 的 SELECT 排序同口径（sort_order, name）。
      final sortedRows = [...dump.stationRows]
        ..sort((a, b) {
          final bySort = ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo(
            (b['sort_order'] as num?)?.toInt() ?? 0,
          );
          if (bySort != 0) return bySort;
          return '${a['name'] ?? ''}'.compareTo('${b['name'] ?? ''}');
        });
      final stations = await _materializeAll(dir, sortedRows, codeBySite);
      _stations = stations;
      _imported = true;
      _bundledLoad = true;
      _directBundledMode = true;
      _libraryVersion = validated.version;
      _libraryFileSizeBytes = bytes.length;
      _loadFailedWithLibraryOnDisk = false;
      _loadRejectionReason = null;
      _stamp = null;
      await _assembleLiveSources();
      // 直播未组齐不写站表缓存：残站缓存会让后续冷启恒命中
      // 快路、直播源永久缺席（同 load() 不落戳口径）。内置
      // 抽齐即就绪，无直播行插件库照常写缓存不重装循环。
      if (await _liveReadyAfterBuiltin()) {
        unawaited(
          _writeStationCache(dir, assetSha, validated.version, stations),
        );
      } else {
        AppLog.w('site-library', '直读装载直播源未组齐，不写站表缓存，下次重试');
      }
      unawaited(
        ImportFailureStore.clearIfScope(ImportFailureStore.scopeBundledLoad),
      );
      AppLog.i('site-library', '打包站点库直读装载完成（${stations.length} 站）');
      return true;
    } catch (error, stack) {
      AppLog.w('site-library', '打包站点库直读装载失败', error: error, stack: stack);
      unawaited(
        ImportDebugLog.record(stage: '打包站点库直读装载', error: error, stack: stack),
      );
      unawaited(
        ImportFailureStore.record(
          scopeZh: ImportFailureStore.scopeBundledLoad,
          reasonZh: '内置站点直读装载失败：${importFailureZh(error)}',
        ),
      );
      return false;
    }
  }

  /// 首启静默装载打包站点库（2026-11-28 取消激活令）：读包内
  /// 资产，以资产内容 sha256 为戳——戳与当前资产一致且正式库
  /// 文件在，只 load() 读回（其内部另有文件戳缓存）；否则把
  /// 资产落临时 .sql.gz、走单段导入路（全套结构/哈希/验签校
  /// 验）落盘成正式库并记戳。本版起站点以打包为准：老用户已
  /// 有自己导入的站点库、但还没有打包戳时，也装载一次覆盖
  /// （内容同源 639 站，无损）。全程 fail-soft：任何失败只当
  /// 没装上，绝不抛、不挡启动。
  ///
  /// 自愈口径（2026-11-29 站点全失修复批，用户真机报切站三
  /// 区全 0 定案后加）：
  /// - 戳命中的快路必须验 load() 后真读出站点（imported 且
  ///   站数 >0）才算装成；读不出（库损坏/半成品/被旧坏版本
  ///   写坏）一律穿落重装——旧实现「戳对＋文件在就 return」，
  ///   坏库配好戳是永久全 0 陷阱。
  /// - 戳只在「导入 ok 且导入自报站数与 load 后实读站数对平
  ///   且 >0」后才落；验数不过与导入失败同样不写戳、下次启
  ///   动重试，并把中文原因存进失败记录供管理页展示。
  Future<void> ensureBundledSiteLibraryLoaded() {
    final inFlight = _bundledFlight;
    if (inFlight != null) return inFlight;
    final flight = _ensureBundledSiteLibraryLoadedInner().whenComplete(() {
      _bundledFlight = null;
    });
    _bundledFlight = flight;
    return flight;
  }

  Future<void> _ensureBundledSiteLibraryLoadedInner() async {
    // 内置区与插件安装区隔开（2026-12-15 用户令）：随包库与
    // 插件库各装各的。主槽走原装载链（插件库优先，直播/站表
    // 口径不变），另一份进副槽只解析站表供注册对账分开登记，
    // 同站两份都在、互不覆盖。此前单槽插件库顶掉随包库，
    // 内置站整批被插件行覆盖/挤出内置区。
    final plugin = await _loadPluginSiteLibraryBytes();
    // 内置站点热更新（2026-12-16 用户令）：热库整套验过才
    // 顶替随包资产当「内置库」，随包资产留作热库装载失败
    // 时的兜底；插件库与内置区隔开的口径不变。
    final hot = await _loadHotBuiltinBytes();
    final bundledAsset = await _loadBundledAssetFileBytes();
    final bundled = hot ?? bundledAsset;
    final asset = plugin ?? bundled;
    if (asset == null) {
      // 2026-12-08：影视区站点剥离后随包不再有站点库，插件的库也还没装。
      // 这时把老机器上导入过的库文件清掉一次（只删库与索引，代码文件
      // 不动，装了插件重装库时照样能用），影视区才不会继续冒出老站点。
      await _purgeStaleLibraryOnce();
      return;
    }
    final primaryOrigin = plugin != null ? 'plugin' : 'bundled';
    final primarySha = sha256.convert(asset.bytes).toString();
    final other = plugin != null ? bundled : null;
    final otherOrigin = plugin != null ? 'bundled' : '';
    Future<void> loadSecondary() async {
      if (other == null) {
        _secondaryStations = [];
        _secondaryOrigin = '';
        return;
      }
      if (sha256.convert(other.bytes).toString() == primarySha) {
        // 两份是同一份库（市场装的就是随包同版）：只登记一份，
        // 但归内置区——此前按插件主槽登记，内置区整表 0、131 个
        // 成人站全堆扩展区（2026-12-17 用户截图分区乱套定根）。
        _libraryOrigin = 'bundled';
        _secondaryStations = [];
        _secondaryOrigin = '';
        return;
      }
      await _loadSecondaryStations(other, otherOrigin);
    }

    if (await _ensureWithAsset(asset)) {
      _libraryOrigin = primaryOrigin;
      await loadSecondary();
      // 插件主槽时副槽是热库且装不出（校验/落盘失败）：换
      // 随包资产进副槽，内置区不因热库坏掉整批消失。
      if (plugin != null &&
          hot != null &&
          bundledAsset != null &&
          _secondaryStations.isEmpty &&
          sha256.convert(bundledAsset.bytes).toString() != primarySha) {
        await _loadSecondaryStations(bundledAsset, 'bundled');
      }
      return;
    }
    // 主槽装载失败逐级回落：插件库坏→内置库（热库优先）→
    // 随包资产（2026-12-15 短剧区 95% 打不开定根之一是插件
    // 旧库顶掉随包库；热库坏同理不许顶掉能用的随包库）。
    final fallbacks = <({Uint8List bytes, bool gzipped})>[
      if (plugin != null && bundled != null) bundled,
      if (hot != null && bundledAsset != null) bundledAsset,
    ];
    final seenShas = <String>{primarySha};
    for (final candidate in fallbacks) {
      final candidateSha = sha256.convert(candidate.bytes).toString();
      if (!seenShas.add(candidateSha)) continue;
      AppLog.w('site-library', '站点库主槽装载失败，回落下一份重装');
      if (await _ensureWithAsset(candidate)) {
        _libraryOrigin = 'bundled';
        if (plugin != null) {
          await _loadSecondaryStations(plugin, 'plugin');
        }
        return;
      }
    }
    _libraryOrigin = primaryOrigin;
    await loadSecondary();
  }

  /// 副槽装载：只解析转储+落盘代码文件拿站表，不动主槽状态
  /// （imported/直播/戳全归主槽）。站表索引缓存按内容 sha 落
  /// 独立文件，冷启不重解析几十 MB 转储。失败只清副槽、留痕，
  /// 不挡主槽。
  Future<void> _loadSecondaryStations(
    ({Uint8List bytes, bool gzipped}) asset,
    String origin,
  ) async {
    try {
      final assetSha = sha256.convert(asset.bytes).toString();
      if (_secondaryOrigin == origin && _secondaryStations.isNotEmpty) {
        return;
      }
      final dir = await _libraryDir();
      await dir.create(recursive: true);
      final cacheFile = File('${dir.path}/stations_index_secondary.json');
      try {
        if (await cacheFile.exists()) {
          final raw = jsonDecode(await cacheFile.readAsString());
          if (raw is Map &&
              raw['format'] == _stationCacheFormat &&
              '${raw['asset_sha256'] ?? ''}' == assetSha &&
              raw['stations'] is List) {
            final stations = <SiteLibraryStation>[];
            var usable = true;
            for (final entry in raw['stations'] as List) {
              if (entry is! Map) {
                usable = false;
                break;
              }
              final station = _stationFromCache(entry);
              final codePath = station.codeFilePath;
              if (codePath != null && !await File(codePath).exists()) {
                usable = false;
                break;
              }
              stations.add(station);
            }
            if (usable && stations.isNotEmpty) {
              _secondaryStations = stations;
              _secondaryOrigin = origin;
              return;
            }
          }
        }
      } catch (_) {}
      final dump = await parseSiteLibrarySqlDump(
        Stream.value(asset.bytes),
        gzipped: asset.gzipped,
      );
      validateSiteLibraryDumpRows(dump);
      final codeBySite = {
        for (final row in dump.codeRows) '${row['site_id']}': row,
      };
      final sortedRows = [...dump.stationRows]
        ..sort((a, b) {
          final bySort = ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo(
            (b['sort_order'] as num?)?.toInt() ?? 0,
          );
          if (bySort != 0) return bySort;
          return '${a['name'] ?? ''}'.compareTo('${b['name'] ?? ''}');
        });
      final stations = await _materializeAll(dir, sortedRows, codeBySite);
      _secondaryStations = stations;
      _secondaryOrigin = origin;
      try {
        await cacheFile.writeAsString(
          jsonEncode({
            'format': _stationCacheFormat,
            'asset_sha256': assetSha,
            'stations': [
              for (final station in stations) _stationToCache(station),
            ],
          }),
          flush: true,
        );
      } catch (_) {}
      AppLog.i('site-library', '副槽站点库装载完成（$origin，${stations.length} 站）');
    } catch (error) {
      AppLog.w('site-library', '副槽站点库装载失败，只留主槽', error: error);
      _secondaryStations = [];
      _secondaryOrigin = '';
    }
  }

  /// 读热更新内置站点库（整套验过才认，见
  /// site_library_hot_files）；没装/残套回 null。
  Future<({Uint8List bytes, bool gzipped})?> _loadHotBuiltinBytes() async {
    try {
      final support = await _supportDirectoryProvider();
      final hot = await readVerifiedBuiltinSiteHotFiles(support);
      if (hot == null) return null;
      final bytes = hot.sqlBytes;
      final gzipped = bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
      return (bytes: bytes, gzipped: gzipped);
    } catch (_) {
      return null;
    }
  }

  /// 只读内置库（热更新优先、随包资产兜底，不读插件库）。
  Future<({Uint8List bytes, bool gzipped})?>
  _loadBundledAssetOnlyBytes() async {
    return await _loadHotBuiltinBytes() ?? await _loadBundledAssetFileBytes();
  }

  /// 只读随包资产文件（不读插件库/热库），给回落链用。
  Future<({Uint8List bytes, bool gzipped})?>
  _loadBundledAssetFileBytes() async {
    for (final path in <String>[
      bundledSiteLibraryAssetPath,
      bundledSiteLibraryPlainAssetPath,
    ]) {
      try {
        final data = await _assetBytesLoader(path);
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        if (bytes.isEmpty) continue;
        final gzipped =
            bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
        return (bytes: bytes, gzipped: gzipped);
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 用一份资产字节跑完整装载程（直读快路→戳快路→导入→直读
  /// 兜底），装成（imported 且有站且直播组齐）回 true。
  Future<bool> _ensureWithAsset(({Uint8List bytes, bool gzipped}) asset) async {
    try {
      final bytes = asset.bytes;
      final assetSha = sha256.convert(bytes).toString();
      final prefs = await _prefsProvider();
      // 直读快路：本机此前已靠直读装成（装库链在该设备走不
      // 通），后续冷启直接直读，不再每程先把必败的 sqflite
      // 装库链撞一遍；直读这次失败就清戳、回落下面全链重试。
      if (prefs.getString(_bundledDirectStampKey) == assetSha) {
        if (await _loadBundledDirect(
              preloadedAsset: asset,
              preloadedAssetSha: assetSha,
            ) &&
            await _liveReadyAfterBuiltin()) {
          return true;
        }
        // 直读装出站但直播没组齐：清直读戳穿落全链重装，
        // 不许残缺态靠直读戳跨重启存活。
        await prefs.remove(_bundledDirectStampKey);
      }
      final stamp = prefs.getString(_bundledAssetStampKey);
      final dir = await _libraryDir();
      final dbFile = File('${dir.path}/site_library.db');
      if (stamp == assetSha && await dbFile.exists()) {
        await load();
        if (_imported &&
            _stations.isNotEmpty &&
            await _liveReadyAfterBuiltin()) {
          _bundledLoad = true;
          return true;
        }
        // 站在、直播缺（残缺装载/合并文件旧站点段替换）：
        // 同样不信任戳，穿落下面重装资产库把直播找回来。
        // 戳在、文件在、却读不出站点：不信任戳，穿落重装。
        AppLog.w(
          'site-library',
          '打包站点库戳在但读不出站点（imported=$_imported，'
              '站数=${_stations.length}），自愈重装',
        );
        unawaited(
          ImportDebugLog.record(
            stage: '打包站点库首启装载',
            error: '戳命中但 load 后无站点，自愈重装',
          ),
        );
      }
      await dir.create(recursive: true);
      final tmp = File(
        '${dir.path}/bundled_site_library'
        '${asset.gzipped ? '.sql.gz' : '.sql'}',
      );
      await tmp.writeAsBytes(bytes, flush: true);
      String? importFailureReason;
      try {
        final outcome = await importLocalFile(localPath: tmp.path);
        final declared = outcome.stationCount;
        final verified =
            outcome.ok &&
            declared > 0 &&
            _imported &&
            _stations.length == declared &&
            await _liveReadyAfterBuiltin();
        if (verified) {
          _bundledLoad = true;
          await prefs.setString(_bundledAssetStampKey, assetSha);
          unawaited(
            ImportFailureStore.clearIfScope(
              ImportFailureStore.scopeBundledLoad,
            ),
          );
        } else {
          // 装载没成不写戳：下次启动照常重试（幂等）。失败原因
          // 必须留痕（20261129 加固：此前全程无声，真机出问题
          // 只能靠猜）——应用日志一条 + 定点日志一条 + 失败记
          // 录一条（管理页可见，用户截图即可报障）。
          final reason = outcome.ok
              ? '装载验数不过：导入报 $declared 站、实读 ${_stations.length} 站'
              : (outcome.error ?? '未知原因');
          importFailureReason = reason;
          AppLog.w('site-library', '打包站点库导入未成功，下次启动重试：$reason');
          unawaited(ImportDebugLog.record(stage: '打包站点库首启装载', error: reason));
          unawaited(
            ImportFailureStore.record(
              scopeZh: ImportFailureStore.scopeBundledLoad,
              reasonZh: reason,
            ),
          );
        }
      } finally {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      // 装库链没装成（sqflite 回放/读盘在该设备走不通）→ 纯
      // Dart 直读兜底（2026-11-30 治本）：同一份包内资产、
      // 同口径校验，只是绕开 SQL 引擎与盘上 .db。装成即落
      // 直读戳，后续冷启走上面的直读快路。
      if (!_imported || _stations.isEmpty || !await _liveReadyAfterBuiltin()) {
        if (await _loadBundledDirect(
          preloadedAsset: asset,
          preloadedAssetSha: assetSha,
        )) {
          if (await _liveReadyAfterBuiltin()) {
            await prefs.setString(_bundledDirectStampKey, assetSha);
            return true;
          }
          return false;
        }
        // 直读兜底也失败：失败记录恢复成导入链那条更具体的
        // 原因，不被直读的泛化错误盖掉。
        if (importFailureReason != null) {
          unawaited(
            ImportFailureStore.record(
              scopeZh: ImportFailureStore.scopeBundledLoad,
              reasonZh: importFailureReason,
            ),
          );
        }
      }
    } catch (error, stack) {
      // fail-soft：打包站点装不上不挡启动，名单态照常可用。
      // 但失败不能再无声（同上）：留痕供下次定点。
      AppLog.w(
        'site-library',
        '打包站点库首启装载失败，已跳过（不挡启动）',
        error: error,
        stack: stack,
      );
      unawaited(
        ImportDebugLog.record(stage: '打包站点库首启装载', error: error, stack: stack),
      );
      unawaited(
        ImportFailureStore.record(
          scopeZh: ImportFailureStore.scopeBundledLoad,
          // 原始异常先过中文化再落盘（2026-11-29 考古指出此
          // 处与 load() 口径不一致：曾直记英文原文，失败卡与
          // 弹窗空态要直接给用户看，不许露英文异常原文）。
          reasonZh: importFailureZh(error),
        ),
      );
    }
    return _imported && _stations.isNotEmpty && await _liveReadyAfterBuiltin();
  }

  /// 导入本地 .sql/.sql.gz：流式执行到临时库→全量校验（含验签）
  /// →先验后换→load() 刷新。失败/取消旧库一字不动。
  /// 文件是合并文件（三段）时先粗扫分流到分段导入器：站点段
  /// 落本站点库、演员段喂女优库导入槽、磁力段并存合并；粗扫
  /// 误报（查无 bundle_manifest 表）时分段导入器回 null，照旧
  /// 走单段路，单段文件行为一字不变。
  Future<SiteLibraryImportOutcome> importLocalFile({
    required String localPath,
    void Function(SiteLibraryProgress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final dir = await _libraryDir();
    await dir.create(recursive: true);
    var maybeBundle = false;
    try {
      maybeBundle = await SiteLibraryBundleImporter.mightBeBundle(localPath);
    } catch (_) {
      maybeBundle = false;
    }
    if (maybeBundle) {
      final bundleImporter = _bundleImporter ?? SiteLibraryBundleImporter();
      final bundleOutcome = await bundleImporter.importBundle(
        sqlPath: localPath,
        siteDbPath: '${dir.path}/site_library.db',
        workDir: dir.path,
        onProgress: onProgress ?? (_) {},
        isCancelled: isCancelled,
      );
      if (bundleOutcome != null) {
        final siteLanded = bundleOutcome.segmentResults.any(
          (r) => r.segment == 'site' && r.ok,
        );
        if (siteLanded) {
          _stamp = null;
          await load(force: true);
        }
        _recordImportOutcome(bundleOutcome);
        return bundleOutcome;
      }
      // 粗扫误报：不是合并文件，落回单段路。
    }
    final outcome = await _importer.importFile(
      sqlPath: localPath,
      dbPath: '${dir.path}/site_library.db',
      onProgress: onProgress ?? (_) {},
      isCancelled: isCancelled,
    );
    if (outcome.ok) {
      _stamp = null;
      await load(force: true);
    }
    _recordImportOutcome(outcome);
    return outcome;
  }

  /// 导入结果落「最近一次失败」记录（2026-11-29 失败可见化
  /// 批）：成功清掉导入范围的旧失败；失败（用户主动取消除
  /// 外）把中文原因存住，管理页进页直接展示——用户截图即
  /// 可报障，不再依赖翻日志文件。打包首启装载走本方法时先
  /// 记导入范围，ensure 随后会以「内置站点装载」范围覆盖，
  /// 界面最终显示的是更具体的那条。
  void _recordImportOutcome(SiteLibraryImportOutcome outcome) {
    if (outcome.ok) {
      unawaited(
        ImportFailureStore.clearIfScope(ImportFailureStore.scopeImport),
      );
      return;
    }
    final error = outcome.error;
    if (error == null || error.contains('已取消')) return;
    unawaited(
      ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeImport,
        reasonZh: error,
      ),
    );
  }

  /// 删除站点库：删库文件与落盘代码目录，回名单态。
  /// 只动 site_library 目录，女优库任何文件不碰。
  Future<void> deleteLibrary() async {
    final dir = await _libraryDir();
    for (final name in [
      'site_library.db',
      'site_library.db.bak',
      'site_library.db.importing',
      _dbIndexFileName,
    ]) {
      try {
        final file = File('${dir.path}/$name');
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    try {
      final codeDir = Directory('${dir.path}/code');
      if (await codeDir.exists()) {
        await codeDir.delete(recursive: true);
      }
    } catch (_) {}
    _resetState();
    _bundledLoad = false;
    _directBundledMode = false;
    LiveSources.sqlSources = [];
  }

  void _resetState() {
    _imported = false;
    _libraryVersion = null;
    _stations = [];
    _libraryFileSizeBytes = 0;
    _stamp = null;
    _loadRejectionReason = null;
  }

  static String? _nullableText(Object? value) {
    if (value == null) return null;
    final text = '$value';
    return text.isEmpty ? null : text;
  }
}

/// 按 ext JSON 还原平台型直播源。JSON 字段与 LiveSource 对位：
/// name/description/protocol(pingtai|list|api)/endpoints/script/
/// headers/epg/proxies/group/adult。解析不出端点时返回 null。
LiveSource? liveSourceFromExtJson({
  required String siteId,
  required String fallbackName,
  required bool fallbackAdult,
  required String extJson,
}) {
  Object? decoded;
  try {
    decoded = jsonDecode(extJson);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final endpoints = (decoded['endpoints'] as List?)
      ?.whereType<String>()
      .where((e) => e.isNotEmpty)
      .toList();
  if (endpoints == null || endpoints.isEmpty) return null;
  final protocolName = '${decoded['protocol'] ?? 'pingtai'}';
  final protocol = LiveProtocol.values.firstWhere(
    (p) => p.name == protocolName,
    orElse: () => LiveProtocol.pingtai,
  );
  final headersRaw = decoded['headers'];
  return LiveSource(
    id: siteId,
    name: '${decoded['name'] ?? fallbackName}',
    description: '${decoded['description'] ?? ''}',
    protocol: protocol,
    endpoints: endpoints,
    script: '${decoded['script'] ?? ''}',
    headers: headersRaw is Map
        ? headersRaw.map((k, v) => MapEntry(k.toString(), v.toString()))
        : const {},
    epg: '${decoded['epg'] ?? ''}',
    proxies:
        (decoded['proxies'] as List?)?.whereType<String>().toList() ?? const [],
    group: '${decoded['group'] ?? ''}',
    adult: decoded['adult'] == true || fallbackAdult,
  );
}
