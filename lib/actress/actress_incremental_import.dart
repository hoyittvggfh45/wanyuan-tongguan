import 'dart:async';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../services/gzip_sniff.dart';
import '../services/sql_text_stream.dart';
import 'actress_sql_import.dart';

/// 增量 SQL 包导入（2027-01-02 用户思路落地）：各站爬取
/// 字段与发布版一致，增量只带新增/变更行，App 直接合并
/// 进现库，秒级完成；整包（438MB）只作首装/大版本。
///
/// 包格式：.sql / .sql.gz，首行标记
/// `-- hongmeng-incremental v1 base=v8 target=v9`
/// 正文为 INSERT OR IGNORE（新行）与补空 UPDATE（已有行
/// 只补空字段不覆盖），番号已在打包侧归一、关联行随包
/// 带入，App 不再做跨站关联计算。生成器
/// tools/make_incremental_sql.py（两版库 diff 出包）。
///
/// 合并纪律：现库单事务整包执行——崩/取消整包回滚，
/// 现库不留半截；不拷 .bak（整库复制正是要省掉的
/// 1.2GB 写盘），原子性靠 SQLite 事务日志。执行完回读
/// 计数、更新 schema_meta 版号、失效名单汇总签名，
/// 调用方落激活记录通知刷新。幂等：同一增量包重复导
/// INSERT OR IGNORE 全跳过、补空无变化。
class IncrementalSqlHeader {
  const IncrementalSqlHeader({this.base = '', this.target = ''});
  final String base;
  final String target;
}

final _headerPattern = RegExp(
  r'hongmeng-incremental\s+v1(?:\s+base=(\S+))?(?:\s+target=(\S+))?',
);

/// 嗅探文件头（解压后前 4KB）是否为增量包；不是回 null。
Future<IncrementalSqlHeader?> sniffIncrementalSql(String path) async {
  try {
    final buffer = <int>[];
    await for (final chunk in maybeGunzipStream(File(path).openRead())) {
      buffer.addAll(chunk);
      if (buffer.length >= 4096) break;
    }
    final text = String.fromCharCodes(buffer.take(4096));
    final match = _headerPattern.firstMatch(text);
    if (match == null) return null;
    return IncrementalSqlHeader(
      base: match.group(1) ?? '',
      target: match.group(2) ?? '',
    );
  } catch (_) {
    return null;
  }
}

class IncrementalImportResult {
  const IncrementalImportResult({
    required this.ok,
    this.error,
    this.statements = 0,
    this.skipped = 0,
    this.videos = 0,
    this.actresses = 0,
    this.playUrls = 0,
    this.addedVideos = 0,
    this.addedActresses = 0,
    this.addedPlayUrls = 0,
  });
  final bool ok;
  final String? error;
  final int statements;
  final int skipped;
  final int videos;
  final int actresses;
  final int playUrls;
  final int addedVideos;
  final int addedActresses;
  final int addedPlayUrls;
}

/// 把增量包合并进 [dbPath] 现库。调用前须关主库读连接
/// （写锁独占），导完由调用方激活通知重读。
Future<IncrementalImportResult> applyIncrementalSql({
  required String sqlPath,
  required String dbPath,
  required IncrementalSqlHeader header,
  void Function(ActressSqlImportProgress)? onProgress,
  bool Function()? isCancelled,
}) async {
  final totalBytes = await File(sqlPath).length();
  Database? db;
  try {
    db = await openDatabase(dbPath, singleInstance: false);
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final names = {for (final r in tables) r['name'].toString()};
    if (!names.contains('videos')) {
      return const IncrementalImportResult(
        ok: false,
        error: '还没有本地数据库，增量包没法合并，请先导入整包',
      );
    }
    Future<int> countOf(String table) async {
      if (!names.contains(table)) return 0;
      final rows = await db!.rawQuery('SELECT COUNT(*) AS c FROM "$table"');
      return (rows.first['c'] as num?)?.toInt() ?? 0;
    }

    final beforeVideos = await countOf('videos');
    final beforeActresses = await countOf('actresses');
    final beforePlayUrls = await countOf('video_play_urls');

    await db.execute('PRAGMA foreign_keys=OFF');
    await db.execute('PRAGMA synchronous=NORMAL');
    await db.execute('PRAGMA temp_store=MEMORY');
    // 页缓存临时放大 128MB（连接级、不写库属性，导完
    // 关连接即释放）：增量合并要在 147 万行大表索引上
    // 随机落点，32MB 缓存实测 10.7s、128MB 约 5.8s。
    await db.execute('PRAGMA cache_size=-131072');

    var statements = 0;
    var skipped = 0;
    var bytesRead = 0;
    final splitter = SqlStatementSplitter();
    final pending = <String>[];
    var pendingBytes = 0;

    await db.transaction((txn) async {
      Future<void> flush() async {
        if (pending.isEmpty) return;
        final batch = txn.batch();
        for (final statement in pending) {
          batch.execute(statement);
        }
        try {
          await batch.commit(noResult: true);
        } catch (_) {
          // 批内坏语句逐条兜底：好行留住、坏的计数跳过，
          // 不因一条坏行整包回滚（事务内逐条仍原子收尾）。
          for (final statement in pending) {
            try {
              await txn.execute(statement);
            } catch (_) {
              skipped++;
            }
          }
        }
        statements += pending.length;
        pending.clear();
        pendingBytes = 0;
        onProgress?.call(
          ActressSqlImportProgress(
            phase: '正在合并增量',
            statements: statements,
            bytesRead: bytesRead,
            totalBytes: totalBytes,
          ),
        );
      }

      final lines = sqlTextLines(
        maybeGunzipStream(File(sqlPath).openRead()).map((chunk) {
          bytesRead += chunk.length;
          return chunk;
        }),
      );
      await for (final line in lines) {
        if (isCancelled?.call() ?? false) {
          throw const _IncrementalCancelled();
        }
        for (final statement in splitter.addLine(line)) {
          final trimmed = statement.trimLeft();
          if (trimmed.startsWith('--')) continue;
          final head = trimmed
              .split(RegExp(r'\s|\('))
              .first
              .replaceAll(';', '')
              .toUpperCase();
          if (head == 'BEGIN' ||
              head == 'COMMIT' ||
              head == 'ANALYZE' ||
              isSystemTableStatement(statement)) {
            continue;
          }
          pending.add(
            head == 'CREATE' ? idempotentDdlStatement(statement) : statement,
          );
          pendingBytes += statement.length;
          if (pending.length >= 20000 || pendingBytes >= 8 * 1024 * 1024) {
            await flush();
          }
        }
      }
      final tail = splitter.flush();
      if (tail != null && !tail.trimLeft().startsWith('--')) {
        pending.add(tail);
      }
      await flush();
      // 版号推进 + 名单汇总签名失效（计数变了签名本就
      // 对不上，纯补空时靠删签名强制重建）。
      if (header.target.isNotEmpty && names.contains('schema_meta')) {
        try {
          await txn.execute(
            "INSERT OR REPLACE INTO schema_meta(key, value) "
            "VALUES('library_version', ?)",
            [header.target],
          );
        } catch (_) {}
      }
      if (names.contains('actress_rollup_meta')) {
        try {
          await txn.execute(
            "DELETE FROM actress_rollup_meta WHERE key='signature'",
          );
        } catch (_) {}
      }
    });

    final videos = await countOf('videos');
    final actresses = await countOf('actresses');
    final playUrls = await countOf('video_play_urls');
    return IncrementalImportResult(
      ok: true,
      statements: statements,
      skipped: skipped,
      videos: videos,
      actresses: actresses,
      playUrls: playUrls,
      addedVideos: videos - beforeVideos,
      addedActresses: actresses - beforeActresses,
      addedPlayUrls: playUrls - beforePlayUrls,
    );
  } on _IncrementalCancelled {
    return const IncrementalImportResult(ok: false, error: '导入已取消');
  } catch (e) {
    return IncrementalImportResult(
      ok: false,
      error: '增量合并失败：${importFailureZh(e)}',
    );
  } finally {
    try {
      await db?.close();
    } catch (_) {}
  }
}

class _IncrementalCancelled implements Exception {
  const _IncrementalCancelled();
}
