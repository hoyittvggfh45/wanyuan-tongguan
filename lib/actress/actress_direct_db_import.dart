// 女优库 .db / .db.gz 直导器（2026-11-29 安卓版本适配批新增）。
//
// 背景：官方发布同时给 .db.gz 与 .sql.gz 两份，用户选了
// .db.gz 时旧链只有 SQL 回放一条路——识别扫不到文本标记判
// 不出、导入器把二进制当 SQL 文本回放，长时间扫描后失败，
// 报错还难懂。本路与 SQL 路平行：解压（或直拷）到临时文件 →
// SQLite 魔数复核 → 只读打开校验四表与计数 → 照 SQL 路同一
// 套换库纪律换库（关连接 → 现库备份 .bak → 改名顶替 → 失败
// 从 .bak 恢复）。校验口径与 ActressSqlImporter._validate
// 一致（必备四表、作品数与播放地址数必须大于 0），错误文案
// 全中文；控制器层的话术映射对本路结果同样生效。

import 'dart:async';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../services/gzip_sniff.dart';
import 'actress_db_kind.dart';
import 'actress_sql_import.dart';

/// 直导校验计数（与 SQL 路 _validate 的返回同形）。
typedef ActressDirectDbCounts = ({
  int videos,
  int actresses,
  int playUrls,
  int covers,
  int avatars,
});

/// 只读校验一个 SQLite 库文件：必备四表齐、作品与播放地址
/// 计数大于 0。不合格抛 StateError（中文原因，与 SQL 路同
/// 口径）；封面/头像列不存在时计数回 0、不拦导入（警告由
/// 结果带出）。顶层函数便于测试替换。
Future<ActressDirectDbCounts> validateDirectDbFile(String path) async {
  final db = await openDatabase(path, readOnly: true, singleInstance: false);
  try {
    final tableRows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final tables = {for (final row in tableRows) '${row['name']}'};
    const required = {'videos', 'actresses', 'video_actress', 'video_play_urls'};
    final missing = required.difference(tables);
    if (missing.isNotEmpty) {
      throw StateError('缺表：${missing.join('、')}，不是女优库');
    }
    Future<int> count(String sql) async {
      final rows = await db.rawQuery(sql);
      if (rows.isEmpty) return 0;
      return (rows.first.values.first as num?)?.toInt() ?? 0;
    }

    Future<Set<String>> columnsOf(String table) async {
      final rows = await db.rawQuery('PRAGMA table_info("$table")');
      return {for (final row in rows) '${row['name']}'.toLowerCase()};
    }

    final videos = await count('SELECT COUNT(*) FROM videos');
    final actresses = await count('SELECT COUNT(*) FROM actresses');
    final playUrls = await count('SELECT COUNT(*) FROM video_play_urls');
    final videoColumns = await columnsOf('videos');
    final actressColumns = await columnsOf('actresses');
    final covers = videoColumns.contains('pic_url')
        ? await count(
            "SELECT COUNT(*) FROM videos WHERE pic_url IS NOT NULL AND pic_url <> ''",
          )
        : 0;
    final avatars = actressColumns.contains('avatar')
        ? await count(
            "SELECT COUNT(*) FROM actresses WHERE avatar IS NOT NULL AND avatar <> ''",
          )
        : 0;
    if (videos == 0) throw StateError('导入的库里没有作品');
    if (playUrls == 0) throw StateError('导入的库里没有播放地址');
    return (
      videos: videos,
      actresses: actresses,
      playUrls: playUrls,
      covers: covers,
      avatars: avatars,
    );
  } finally {
    await db.close();
  }
}

/// .db / .db.gz 直导器：与 [ActressSqlImporter] 平行、结果与
/// 进度类型共用，控制器可同一套状态字段驱动。
class ActressDirectDbImporter {
  ActressDirectDbImporter({
    Future<ActressDirectDbCounts> Function(String path)? validator,
  }) : _validator = validator ?? validateDirectDbFile;

  final Future<ActressDirectDbCounts> Function(String path) _validator;

  /// 导入 [sourcePath]（.db 或 .db.gz）顶替 [dbPath] 主库。
  /// 失败一律回 ok:false＋中文原因、原库不动；走到换库步后
  /// needsReload 为 true（与 SQL 路同口径）。
  Future<ActressSqlImportResult> importFile({
    required String sourcePath,
    required String dbPath,
    required Future<void> Function() closeDatabase,
    required void Function(ActressSqlImportProgress) onProgress,
    bool Function()? isCancelled,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists() || await source.length() == 0) {
      return const ActressSqlImportResult(
        ok: false,
        error: '读取所选文件失败（文件可能被移动、删除或缓存被清理）。重新选一次文件再导入',
      );
    }
    final totalBytes = await source.length();
    final tempPath = '$dbPath.importing';
    final tempFile = File(tempPath);
    var closedDb = false;
    try {
      // gzip 只认魔数不认后缀（与识别层同口径，
      // gzip_sniff.dart）：名为 .gz 实为明文、名为 .db 实为
      // gzip 都按内容走；gz 只留作进度文案（解压/复制）。
      final raf = await source.open();
      final head = await raf.read(2);
      await raf.close();
      final gz = hasGzipMagic(head);
      var readBytes = 0;
      Stream<List<int>> stream = source.openRead().map((chunk) {
        readBytes += chunk.length;
        return chunk;
      });
      stream = maybeGunzipStream(stream);
      final sink = tempFile.openWrite();
      try {
        await for (final chunk in stream) {
          if (isCancelled?.call() ?? false) {
            throw ActressSqlImportCancelled();
          }
          sink.add(chunk);
          onProgress(
            ActressSqlImportProgress(
              phase: gz ? '正在解压' : '正在复制',
              statements: readBytes,
              bytesRead: readBytes,
              totalBytes: totalBytes,
            ),
          );
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      // 解压出来必须真是 SQLite 本体：选错文件（比如把别的
      // 压缩包改名 .db.gz）在这里拦下，不许进校验与换库。
      final tempRaf = await tempFile.open();
      final tempHead = await tempRaf.read(16);
      await tempRaf.close();
      if (!startsWithSqliteMagic(tempHead)) {
        return const ActressSqlImportResult(
          ok: false,
          error: actressSqlFileDamagedMessage,
        );
      }
      onProgress(
        ActressSqlImportProgress(
          phase: '正在校验',
          statements: totalBytes,
          bytesRead: totalBytes,
          totalBytes: totalBytes,
        ),
      );
      final ActressDirectDbCounts counts;
      try {
        counts = await _validator(tempPath);
      } on StateError catch (e) {
        // 校验的中文拒收原因（缺表/没作品/没播放地址）原样带出。
        return ActressSqlImportResult(
          ok: false,
          error: e.toString(),
          needsReload: closedDb,
        );
      } catch (_) {
        // 校验读不动库（截断的 .db 解压后头是好的、身子是缺的，
        // sqflite 读到坏页抛的多半是英文 DatabaseException）：
        // 按文件不完整/损坏口径收，不露英文原文。
        return ActressSqlImportResult(
          ok: false,
          error: actressSqlFileDamagedMessage,
          needsReload: closedDb,
        );
      }
      final warnings = <String>[
        if (counts.covers == 0) '导入的库里没有封面',
        if (counts.avatars == 0) '导入的库里没有头像',
        if (counts.actresses == 0) '导入的库里没有演员信息',
      ];
      // 换库：与 SQL 路同一套纪律（关连接 → 备份 → 改名顶替
      // → 改名失败从备份恢复）。
      try {
        await closeDatabase();
      } catch (_) {
        // 关连接失败不拦换库（文件改名才是关键一步）。
      }
      closedDb = true;
      final liveFile = File(dbPath);
      final bakPath = '$dbPath.bak';
      final liveExists = await liveFile.exists();
      if (liveExists) {
        await liveFile.copy(bakPath);
      }
      try {
        await tempFile.rename(dbPath);
      } catch (e) {
        if (!await liveFile.exists() && liveExists) {
          try {
            await File(bakPath).copy(dbPath);
          } catch (_) {}
        }
        return ActressSqlImportResult(
          ok: false,
          error: '换库失败：$e（已恢复原库）',
          needsReload: true,
        );
      }
      return ActressSqlImportResult(
        ok: true,
        videos: counts.videos,
        actresses: counts.actresses,
        playUrls: counts.playUrls,
        covers: counts.covers,
        avatars: counts.avatars,
        warnings: warnings,
        needsReload: true,
      );
    } on ActressSqlImportCancelled {
      return ActressSqlImportResult(
        ok: false,
        error: '已取消，数据库未改动',
        needsReload: closedDb,
      );
    } catch (e) {
      // 解压/解码炸了（损坏的 .gz，本 SDK 里 gzip 解码失败抛
      // 的就是 FormatException）统一翻成损坏口径，不把英文原
      // 文留给界面（控制器话术层还会再兜一遍权限/文件系统类）。
      if (e is FormatException) {
        return ActressSqlImportResult(
          ok: false,
          error: actressSqlFileDamagedMessage,
          needsReload: closedDb,
        );
      }
      return ActressSqlImportResult(
        ok: false,
        error: e.toString().split('\n').first,
        needsReload: closedDb,
      );
    } finally {
      // 失败/取消后临时文件必须清掉，不留半成品库。
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }
  }
}
