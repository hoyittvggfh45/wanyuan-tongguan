// 数据库检测（2026-12-19 用户令「要检测支持 db 和数据库 sql
// 包括导入的」）：源检测认 db/sql 数据库文件与导入库——
// - SQLite 本体（.db / .db.gz / FXPK .exe 数据库包载荷）：
//   只读开库、PRAGMA quick_check 完整性、表清单与行数、
//   播放链接列抽样真探活（取流口径，能播才算可用）；
// - SQL 文本（.sql / .sql.gz）：流式扫建表/插入/播放链接，
//   认站点库/女优库/磁力库标记，不整文件进内存；
// - 坏库/空库/认不出判失效，磁力库只有磁力链接标部分
//   （需离线不算能直接播放），链接探活被盾挡标无法判定。
// 全程只读，绝不写被检库；解包只落临时文件用完删。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import 'local_source_scan.dart';
import 'source_detect.dart';

bool isDatabaseFileName(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.db') ||
      lower.endsWith('.sql') ||
      lower.endsWith('.db.gz') ||
      lower.endsWith('.sql.gz') ||
      lower.endsWith('.exe');
}

bool isDatabaseLocalFile(LocalSourceFile file) =>
    isDatabaseFileName(file.path);

typedef DatabaseQuery =
    Future<List<Map<String, Object?>>> Function(String sql);
typedef DatabaseOpener =
    Future<({DatabaseQuery query, Future<void> Function() close})> Function(
      String path,
    );

class DatabaseDetectService {
  DatabaseDetectService._();

  static const _sqliteMagic = 'SQLite format 3\u0000';

  /// 检测一个数据库文件，产出与源检测同口径的 DetectOutcome。
  static Future<DetectOutcome> detect(
    LocalSourceFile file, {
    bool verifyPlay = true,
    DatabaseOpener? opener,
    Future<({bool ok, bool transient, bool partial, String detail})>
    Function(String url)?
    probeLink,
  }) async {
    final watch = Stopwatch()..start();
    final steps = <DetectStep>[];
    DetectOutcome finish(
      DetectState state,
      String failReason,
      String detail,
    ) {
      watch.stop();
      return DetectOutcome(
        siteId: file.id,
        name: file.name,
        kindLabel: '数据库${file.ext}',
        state: state,
        passed: steps.where((s) => s.passed).length,
        total: steps.length,
        detail: detail,
        ms: watch.elapsedMilliseconds,
        steps: steps,
        failReason: failReason,
      );
    }

    void step(String label, bool passed, String detail) => steps.add(
      DetectStep(
        label: label,
        passed: passed,
        detail: detail,
        ms: watch.elapsedMilliseconds,
      ),
    );

    final source = File(file.path);
    if (!await source.exists() || await source.length() == 0) {
      step('结构', false, '数据库文件不存在或为空');
      return finish(DetectState.dead, '结构坏', '检测失败：数据库文件不存在或为空');
    }

    // 解包到可检形态：exe 抽 data 载荷、gz 解压，临时文件用完删。
    File? temp;
    var work = source;
    try {
      final head = await _readHead(source, 16);
      final isFxp =
          head.length >= 4 &&
          head[0] == 0x46 &&
          head[1] == 0x58 &&
          head[2] == 0x50 &&
          head[3] == 0x4B;
      if (isFxp) {
        temp = await _extractFxpDataPayload(source);
        if (temp == null) {
          step('结构', false, '数据库包里没有 data 载荷');
          return finish(DetectState.dead, '结构坏', '检测失败：数据库包里没有数据库文件');
        }
        work = temp;
        step('解包', true, 'FXPK 数据库包载荷已抽出');
      }
      final workHead = await _readHead(work, 16);
      final isGzip =
          workHead.length >= 2 && workHead[0] == 0x1f && workHead[1] == 0x8b;
      if (isGzip) {
        final plain = await _gunzipToTemp(work);
        if (temp != null && plain.path != temp.path) {
          try {
            await temp.delete();
          } catch (_) {}
        }
        temp = plain;
        work = plain;
        step('解包', true, 'gzip 已解压');
      }
      final magic = await _readHead(work, 16);
      final isSqlite =
          magic.length >= 16 &&
          String.fromCharCodes(magic.take(16)) == _sqliteMagic;
      if (isSqlite) {
        return await _detectSqlite(
          work,
          finish: finish,
          step: step,
          verifyPlay: verifyPlay,
          opener: opener ?? _openReadOnly,
          probeLink: probeLink,
        );
      }
      // 不是 SQLite 本体就按 SQL 文本扫（.sql 明文或解压后文本）。
      return await _detectSqlText(
        work,
        finish: finish,
        step: step,
        verifyPlay: verifyPlay,
        probeLink: probeLink,
      );
    } catch (error) {
      step('结构', false, '数据库打不开：$error');
      return finish(DetectState.dead, '结构坏', '检测失败：数据库损坏或打不开');
    } finally {
      if (temp != null) {
        try {
          await temp.delete();
        } catch (_) {}
      }
    }
  }

  static Future<({DatabaseQuery query, Future<void> Function() close})>
  _openReadOnly(String path) async {
    final db = await openDatabase(path, readOnly: true, singleInstance: false);
    return (
      query: (sql) async =>
          (await db.rawQuery(sql)).cast<Map<String, Object?>>(),
      close: db.close,
    );
  }

  static Future<DetectOutcome> _detectSqlite(
    File work, {
    required DetectOutcome Function(DetectState, String, String) finish,
    required void Function(String, bool, String) step,
    required bool verifyPlay,
    required DatabaseOpener opener,
    required Future<({bool ok, bool transient, bool partial, String detail})>
    Function(String url)?
    probeLink,
  }) async {
    final opened = await opener(work.path);
    try {
      // ① 完整性。
      var integrity = '';
      try {
        final rows = await opened.query('PRAGMA quick_check(1)');
        integrity = rows.isEmpty
            ? ''
            : '${rows.first.values.first ?? ''}'.trim();
      } catch (error) {
        step('完整性', false, 'quick_check 报错：$error');
        return finish(DetectState.dead, '数据库损坏', '检测失败：数据库损坏（完整性检查报错）');
      }
      final integrityOk = integrity.toLowerCase() == 'ok';
      step('完整性', integrityOk, integrityOk ? 'quick_check ok' : integrity);
      if (!integrityOk) {
        return finish(DetectState.dead, '数据库损坏', '检测失败：数据库损坏（$integrity）');
      }

      // ② 表与行数。
      final tableRows = await opened.query(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name NOT LIKE 'sqlite_%' ORDER BY name",
      );
      final tables = [
        for (final r in tableRows) '${r['name'] ?? ''}',
      ].where((n) => n.isNotEmpty).toList();
      if (tables.isEmpty) {
        step('表', false, '库里没有表');
        return finish(DetectState.dead, '空库', '检测失败：空库（没有表）');
      }
      final counts = <String, int>{};
      for (final table in tables.take(60)) {
        try {
          final rows = await opened.query(
            'SELECT COUNT(*) AS c FROM "${table.replaceAll('"', '""')}"',
          );
          counts[table] = (rows.first['c'] as num?)?.toInt() ?? 0;
        } catch (_) {
          counts[table] = -1;
        }
      }
      final totalRows = counts.values.where((c) => c > 0).fold(0, (a, b) => a + b);
      final known = [
        for (final t in const ['videos', 'actresses', 'video_play_urls'])
          if (counts.containsKey(t)) '$t ${counts[t]}',
      ];
      step(
        '表',
        totalRows > 0,
        '表 ${tables.length} 张 · 共 $totalRows 行'
            '${known.isEmpty ? '' : '（${known.join(' · ')}）'}',
      );
      if (totalRows == 0) {
        return finish(DetectState.dead, '空库', '检测失败：空库（表里没有数据）');
      }

      // ③ 播放链接：找链接列抽样，http 真探活、磁力只计数。
      final links = await _sampleLinks(opened.query, tables);
      return await _judgeLinks(
        links,
        finish: finish,
        step: step,
        verifyPlay: verifyPlay,
        probeLink: probeLink,
        summary: '表 ${tables.length} 张 $totalRows 行',
      );
    } finally {
      await opened.close();
    }
  }

  /// 在疑似链接表/列里抽样播放链接（最多 5 条 http + 磁力计数）。
  static Future<({List<String> http, int magnet, int linkRows})> _sampleLinks(
    DatabaseQuery query,
    List<String> tables,
  ) async {
    final http = <String>[];
    var magnet = 0;
    var linkRows = 0;
    final linkTables = tables.where((t) {
      final lower = t.toLowerCase();
      return lower.contains('play') ||
          lower.contains('url') ||
          lower.contains('link') ||
          lower.contains('video') ||
          lower.contains('work') ||
          lower.contains('movie');
    }).toList();
    for (final table in linkTables.take(8)) {
      List<Map<String, Object?>> cols;
      try {
        cols = await query(
          'PRAGMA table_info("${table.replaceAll('"', '""')}")',
        );
      } catch (_) {
        continue;
      }
      final linkCols = [
        for (final c in cols)
          if (RegExp(
            r'url|link|play|magnet|address',
            caseSensitive: false,
          ).hasMatch('${c['name'] ?? ''}'))
            '${c['name']}',
      ];
      for (final col in linkCols.take(3)) {
        final safeTable = table.replaceAll('"', '""');
        final safeCol = col.replaceAll('"', '""');
        try {
          final countRows = await query(
            'SELECT COUNT(*) AS c FROM "$safeTable" '
            'WHERE "$safeCol" LIKE \'http%\' OR "$safeCol" LIKE \'magnet:%\'',
          );
          linkRows += (countRows.first['c'] as num?)?.toInt() ?? 0;
          final magnetRows = await query(
            'SELECT COUNT(*) AS c FROM "$safeTable" '
            'WHERE "$safeCol" LIKE \'magnet:%\'',
          );
          magnet += (magnetRows.first['c'] as num?)?.toInt() ?? 0;
          if (http.length < 5) {
            final sample = await query(
              'SELECT "$safeCol" AS u FROM "$safeTable" '
              'WHERE "$safeCol" LIKE \'http%\' LIMIT 5',
            );
            for (final r in sample) {
              final u = '${r['u'] ?? ''}'.trim();
              if (u.startsWith('http') && http.length < 5) http.add(u);
            }
          }
        } catch (_) {}
      }
    }
    return (http: http, magnet: magnet, linkRows: linkRows);
  }

  static Future<DetectOutcome> _detectSqlText(
    File work, {
    required DetectOutcome Function(DetectState, String, String) finish,
    required void Function(String, bool, String) step,
    required bool verifyPlay,
    required Future<({bool ok, bool transient, bool partial, String detail})>
    Function(String url)?
    probeLink,
  }) async {
    final tables = <String>{};
    final inserts = <String, int>{};
    final http = <String>[];
    var magnet = 0;
    var sawSql = false;
    var kind = '';
    final createRe = RegExp(
      r'CREATE TABLE(?: IF NOT EXISTS)?\s+["`\[]?([A-Za-z0-9_]+)',
      caseSensitive: false,
    );
    final insertRe = RegExp(
      r'INSERT(?: OR \w+)? INTO\s+["`\[]?([A-Za-z0-9_]+)',
      caseSensitive: false,
    );
    final urlRe = RegExp(r'''https?://[^\s'",;)]+''');
    try {
      await for (final line
          in work
              .openRead()
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        if (line.contains('moyi-station-library')) kind = '站点库';
        if (line.contains('actress_library')) kind = '女优库';
        final create = createRe.firstMatch(line);
        if (create != null) {
          sawSql = true;
          tables.add(create.group(1)!);
        }
        final insert = insertRe.firstMatch(line);
        if (insert != null) {
          sawSql = true;
          final t = insert.group(1)!;
          inserts[t] = (inserts[t] ?? 0) + 1;
        }
        if (line.contains('magnet:?xt=urn:btih:')) magnet++;
        if (http.length < 5) {
          for (final m in urlRe.allMatches(line)) {
            final u = m.group(0)!;
            if ((u.contains('.m3u8') || u.contains('.mp4')) &&
                http.length < 5) {
              http.add(u);
            }
          }
        }
      }
    } catch (_) {
      step('结构', false, 'SQL 文本读不出来');
      return finish(DetectState.dead, '结构坏', '检测失败：不是数据库文件（SQL 读不出来）');
    }
    if (!sawSql) {
      step('结构', false, '没有建表/插入语句');
      return finish(DetectState.dead, '结构坏', '检测失败：不是数据库文件（无 SQL 语句）');
    }
    final insertTotal = inserts.values.fold(0, (a, b) => a + b);
    step(
      '表',
      insertTotal > 0,
      '${kind.isEmpty ? 'SQL 库' : kind} · 表 ${tables.length} 张 · '
          '插入 $insertTotal 行',
    );
    if (insertTotal == 0) {
      return finish(DetectState.dead, '空库', '检测失败：空库（只有建表没有数据）');
    }
    return _judgeLinks(
      (http: http, magnet: magnet, linkRows: http.length + magnet),
      finish: finish,
      step: step,
      verifyPlay: verifyPlay,
      probeLink: probeLink,
      summary: '${kind.isEmpty ? 'SQL 库' : kind} 表 ${tables.length} 张',
    );
  }

  static Future<DetectOutcome> _judgeLinks(
    ({List<String> http, int magnet, int linkRows}) links, {
    required DetectOutcome Function(DetectState, String, String) finish,
    required void Function(String, bool, String) step,
    required bool verifyPlay,
    required Future<({bool ok, bool transient, bool partial, String detail})>
    Function(String url)?
    probeLink,
    required String summary,
  }) async {
    if (links.linkRows == 0 && links.http.isEmpty && links.magnet == 0) {
      step('播放链接', false, '没找到播放链接');
      return finish(
        DetectState.part,
        '无播放链接',
        '未算成功：$summary，但没找到播放链接',
      );
    }
    step(
      '播放链接',
      true,
      '链接 ${links.linkRows} 条'
          '${links.magnet > 0 ? '（磁力 ${links.magnet}）' : ''}',
    );
    if (!verifyPlay) {
      return finish(DetectState.part, '未验播放', '未算成功：$summary，未验链接播放');
    }
    if (links.http.isEmpty) {
      return finish(
        DetectState.part,
        '只有磁力链接',
        '未算成功：$summary，只有磁力链接需离线',
      );
    }
    var sawTransient = false;
    String lastDetail = '';
    for (final url in links.http.take(3)) {
      final probe = probeLink != null
          ? await probeLink(url)
          : await SourceDetectService.probePlayableStream(url, const {});
      if (probe.ok) {
        step('链接探活', true, probe.detail);
        return finish(
          DetectState.ok,
          '',
          '数据库可用 · $summary · 播放链接能播',
        );
      }
      if (probe.transient) sawTransient = true;
      lastDetail = probe.detail;
    }
    step('链接探活', false, lastDetail);
    if (sawTransient) {
      return finish(
        DetectState.none,
        '超时未判',
        '无法判定：$summary，链接探活被挡/超时未判',
      );
    }
    return finish(
      DetectState.part,
      '链接打不开',
      '未算成功：$summary，抽样播放链接打不开（$lastDetail）',
    );
  }

  static Future<List<int>> _readHead(File file, int count) async {
    final raf = await file.open();
    try {
      return await raf.read(count);
    } finally {
      await raf.close();
    }
  }

  static Future<File> _gunzipToTemp(File source) async {
    final temp = File(
      '${Directory.systemTemp.path}/srcdetect_db_'
      '${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    final sink = temp.openWrite();
    try {
      await sink.addStream(source.openRead().transform(gzip.decoder));
    } finally {
      await sink.close();
    }
    return temp;
  }

  /// FXPK 数据库包：读头 JSON 定位 data 载荷流式抽到临时文件。
  static Future<File?> _extractFxpDataPayload(File packageFile) async {
    final fileLength = await packageFile.length();
    if (fileLength < 10) return null;
    final raf = await packageFile.open();
    try {
      final head = await raf.read(10);
      final headerLength =
          head[6] | (head[7] << 8) | (head[8] << 16) | (head[9] << 24);
      if (headerLength <= 0 || 10 + headerLength > fileLength) return null;
      final headerBytes = <int>[];
      while (headerBytes.length < headerLength) {
        final chunk = await raf.read(headerLength - headerBytes.length);
        if (chunk.isEmpty) return null;
        headerBytes.addAll(chunk);
      }
      final header = jsonDecode(utf8.decode(headerBytes));
      if (header is! Map) return null;
      final payloads = header['payloads'];
      if (payloads is! List) return null;
      for (final raw in payloads) {
        if (raw is! Map || '${raw['type'] ?? ''}' != 'data') continue;
        final offset = (raw['offset'] as num?)?.toInt() ?? -1;
        final length = (raw['length'] as num?)?.toInt() ?? -1;
        if (offset < 0 || length <= 0 || offset + length > fileLength) {
          return null;
        }
        final temp = File(
          '${Directory.systemTemp.path}/srcdetect_db_'
          '${DateTime.now().microsecondsSinceEpoch}.tmp',
        );
        await raf.setPosition(offset);
        final sink = temp.openWrite();
        var remaining = length;
        try {
          while (remaining > 0) {
            final chunk = await raf.read(
              remaining > 1048576 ? 1048576 : remaining,
            );
            if (chunk.isEmpty) break;
            sink.add(chunk);
            remaining -= chunk.length;
          }
        } finally {
          await sink.close();
        }
        return temp;
      }
      return null;
    } finally {
      await raf.close();
    }
  }

  @visibleForTesting
  static bool debugIsSqliteMagic(List<int> bytes) =>
      bytes.length >= 16 &&
      String.fromCharCodes(bytes.take(16)) == _sqliteMagic;
}
