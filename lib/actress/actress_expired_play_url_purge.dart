import 'dart:async';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../services/import_debug_log.dart';
import 'actress_db_source.dart';
import 'play_url_expiry.dart';

/// 删除过期播放链接（2027-01-01 用户令：播放链接提醒新增
/// 删除过期播放链接，走热更新）。
///
/// 口径（安全底线，判定唯一出处在 play_url_expiry.dart）：
/// - 只删到期日严格早于今天的线路；今天到期、30 天内将
///   到期只提醒不删；「无时效」与无标记线路永不删；
/// - 三路判定与详情页到期显示一致：附属表
///   `<站>_play_url_meta.expires_at` 优先，其次 URL `e=`
///   参数，再次 play_from「YYYY-MM-DD到期」文案；
/// - 删除范围：`video_play_urls` 过期行 + 各附属表对应行
///   + `videos.m3u8_url`/`vod_play_url` 里与过期链接相同
///   的兜底列（清成空串，免得详情页删完又从兜底列冒
///   出来）；作品行本身、磁力行一律不动；
/// - 只写生效库（导入槽，[ActressDbSource.effectiveDbPath]）：
///   外置库只读不写、挂载库只读挂载不碰、远程读取模式下
///   本地没库就回不可用，与补链写回同一口径；
/// - 删除在单事务里先复核再删（扫描计数与真正删除之间
///   数据变了也不会误删），进程级串行，不与补链等写库
///   动作并行抢锁。

/// 全库/单部扫描结果（确认框文案用）。
class ExpiredPlayUrlScan {
  const ExpiredPlayUrlScan({required this.lines, required this.works});

  /// 已过期线路条数。
  final int lines;

  /// 涉及作品数。
  final int works;
}

/// 详情页注入缝：删本部过期线路，回实际删除条数。
typedef ActressExpiredPlayUrlPurgeFn =
    Future<int> Function({required String vodId});

/// 库管理页注入缝：全库扫描计数 / 全库删除。
typedef ActressExpiredPlayUrlScanFn =
    Future<ExpiredPlayUrlScan> Function({
      void Function(int scanned, int total)? onProgress,
    });
typedef ActressExpiredPlayUrlPurgeAllFn =
    Future<int> Function({
      void Function(int scanned, int total)? onProgress,
    });

class ActressExpiredPlayUrlPurger {
  ActressExpiredPlayUrlPurger({Future<String> Function()? pathResolver})
    : _pathResolver =
          pathResolver ?? (() => ActressDbSource.instance.effectiveDbPath());

  final Future<String> Function() _pathResolver;

  /// 进程级串行队列：扫描/删除逐个跑，不并行开连接抢库锁。
  static Future<void> _tail = Future.value();

  Future<T> _serial<T>(Future<T> Function() run) {
    final future = _tail.then((_) => run());
    _tail = future.then<void>((_) {}, onError: (_) {});
    return future;
  }

  Future<String> _requirePath() async {
    final path = (await _pathResolver()).trim();
    if (path.isEmpty || !File(path).existsSync()) {
      throw StateError('本地没有已激活的演员库，远程/只读库不能删链接');
    }
    return path;
  }

  /// 扫描过期线路数（只读连接，分批读不卡 UI）。
  /// [vodId] 给了只扫这一部（详情页），不给扫全库。
  Future<ExpiredPlayUrlScan> scan({
    String? vodId,
    void Function(int scanned, int total)? onProgress,
  }) {
    return _serial(() async {
      final path = await _requirePath();
      Database? db;
      try {
        db = await openDatabase(path, readOnly: true, singleInstance: false);
        final found = await collectExpiredPlayUrlsWithExecutor(
          db,
          vodId: vodId,
          onProgress: onProgress,
        );
        return ExpiredPlayUrlScan(
          lines: found.length,
          works: {for (final row in found) row.vodId}.length,
        );
      } finally {
        try {
          await db?.close();
        } catch (_) {}
      }
    });
  }

  /// 删除过期线路（单事务复核后删），回实际删除条数。
  /// [vodId] 给了只删这一部，不给删全库。
  Future<int> deleteExpired({
    String? vodId,
    void Function(int scanned, int total)? onProgress,
  }) {
    return _serial(() async {
      final path = await _requirePath();
      Database? db;
      try {
        db = await openDatabase(path, singleInstance: false);
        return await db.transaction(
          (txn) => deleteExpiredPlayUrlsWithExecutor(
            txn,
            vodId: vodId,
            onProgress: onProgress,
          ),
        );
      } catch (error) {
        unawaited(
          ImportDebugLog.record(
            stage: '删除过期播放链接 ActressExpiredPlayUrlPurger',
            error: error,
          ).catchError((_) {}),
        );
        rethrow;
      } finally {
        try {
          await db?.close();
        } catch (_) {}
      }
    });
  }
}

/// 一条已判定过期的线路（库内原形 vod_id + 原始 URL）。
class ExpiredPlayUrlRow {
  const ExpiredPlayUrlRow({required this.vodId, required this.url});

  final String vodId;
  final String url;
}

String _quoteIdent(String name) => '"${name.replaceAll('"', '""')}"';

Future<Set<String>> _tableSet(DatabaseExecutor db) async {
  final rows = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type IN ('table','view')",
  );
  return {for (final row in rows) row['name']?.toString() ?? ''};
}

Future<Set<String>> _columnSet(DatabaseExecutor db, String table) async {
  final rows = await db.rawQuery('PRAGMA table_info(${_quoteIdent(table)})');
  return {for (final row in rows) row['name']?.toString() ?? ''};
}

/// 结构合格的时效附属表（有 vod_id/play_url/expires_at
/// 三列的 `<站>_play_url_meta`）；结构对不上的跳过不猜。
Future<List<String>> _metaTables(
  DatabaseExecutor db,
  Set<String> tables,
) async {
  final result = <String>[];
  for (final table in tables) {
    if (!table.endsWith('_play_url_meta')) continue;
    try {
      final cols = await _columnSet(db, table);
      if (cols.contains('vod_id') &&
          cols.contains('play_url') &&
          cols.contains('expires_at')) {
        result.add(table);
      }
    } catch (_) {
      // 附属表读不了就当没有，绝不挡清理本体。
    }
  }
  return result;
}

/// 分批收集已过期线路（执行器注入缝，单测用假件钉口径）。
///
/// 读法：先把附属表 expires_at 分批读进 `vod_id|url` 映射，
/// 再分批扫 video_play_urls 逐行三路判定，最后扫 videos
/// 兜底播放列（只认 URL e 参数一路）补上不在播放表里的
/// 过期兜底行。每批之间让出事件循环，大库不卡 UI。
Future<List<ExpiredPlayUrlRow>> collectExpiredPlayUrlsWithExecutor(
  DatabaseExecutor db, {
  String? vodId,
  DateTime? now,
  int batchSize = 2000,
  void Function(int scanned, int total)? onProgress,
}) async {
  final tables = await _tableSet(db);
  final targetVodId = vodId?.trim() ?? '';
  final whereVod = targetVodId.isEmpty
      ? ''
      : 'WHERE LOWER(vod_id) = LOWER(?)';
  final whereArgs = targetVodId.isEmpty ? <Object?>[] : [targetVodId];

  // 附属表到期日映射（vod_id 原形|url → expires_at 原文）。
  final metaByKey = <String, String>{};
  for (final table in await _metaTables(db, tables)) {
    var offset = 0;
    while (true) {
      final rows = await db.rawQuery(
        'SELECT vod_id, play_url, expires_at FROM ${_quoteIdent(table)} '
        '$whereVod ORDER BY vod_id, play_url LIMIT ? OFFSET ?',
        [...whereArgs, batchSize, offset],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        final id = row['vod_id']?.toString().trim() ?? '';
        final url = row['play_url']?.toString().trim() ?? '';
        final expiresAt = row['expires_at']?.toString().trim() ?? '';
        if (id.isNotEmpty && url.isNotEmpty && expiresAt.isNotEmpty) {
          metaByKey['$id|$url'] = expiresAt;
        }
      }
      offset += rows.length;
      if (rows.length < batchSize) break;
      await Future<void>.delayed(Duration.zero);
    }
  }

  final found = <ExpiredPlayUrlRow>[];
  final foundKeys = <String>{};
  void addFound(String id, String url) {
    if (foundKeys.add('$id|$url')) {
      found.add(ExpiredPlayUrlRow(vodId: id, url: url));
    }
  }

  // 播放表逐行判定。
  var scanned = 0;
  var total = 0;
  if (tables.contains('video_play_urls')) {
    final playCols = await _columnSet(db, 'video_play_urls');
    final fromCol = playCols.contains('play_from')
        ? 'play_from'
        : "'' AS play_from";
    // 瘦身库到期日列优先于 meta 附属表（2027-01-02）。
    final expiryCol = playCols.contains('expires_at')
        ? 'expires_at'
        : "'' AS expires_at";
    final countRows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM video_play_urls $whereVod',
      whereArgs,
    );
    total = (countRows.first['c'] as num?)?.toInt() ?? 0;
    var offset = 0;
    while (true) {
      final rows = await db.rawQuery(
        'SELECT vod_id, play_url, $fromCol, $expiryCol '
        'FROM video_play_urls '
        '$whereVod ORDER BY vod_id, play_url LIMIT ? OFFSET ?',
        [...whereArgs, batchSize, offset],
      );
      if (rows.isEmpty) break;
      final inputs = <PlayLineExpiryInput>[];
      final keys = <({String vodId, String url})>[];
      for (final row in rows) {
        final id = row['vod_id']?.toString().trim() ?? '';
        final url = row['play_url']?.toString().trim() ?? '';
        if (id.isEmpty || url.isEmpty) continue;
        keys.add((vodId: id, url: url));
        inputs.add(
          PlayLineExpiryInput(
            url: url,
            source: row['play_from']?.toString() ?? '',
            metaExpiresAt:
                (row['expires_at']?.toString().trim().isNotEmpty ?? false)
                ? row['expires_at'].toString().trim()
                : metaByKey['$id|$url'] ?? '',
          ),
        );
      }
      for (final index in expiredPlayLineIndexes(inputs, now: now)) {
        addFound(keys[index].vodId, keys[index].url);
      }
      scanned += rows.length;
      onProgress?.call(scanned, total);
      offset += rows.length;
      if (rows.length < batchSize) break;
      await Future<void>.delayed(Duration.zero);
    }
  }

  // videos 兜底播放列：不在播放表里的过期兜底行也算一条
  // （详情页会从兜底列冒出来显示过期，删时一并清列）。
  if (tables.contains('videos')) {
    final videoCols = await _columnSet(db, 'videos');
    final playColumns = [
      for (final column in ['m3u8_url', 'vod_play_url'])
        if (videoCols.contains(column)) column,
    ];
    if (playColumns.isNotEmpty) {
      final selectCols = [
        'vod_id',
        for (final column in playColumns) _quoteIdent(column),
      ].join(', ');
      var offset = 0;
      while (true) {
        final rows = await db.rawQuery(
          'SELECT $selectCols FROM videos $whereVod '
          'ORDER BY vod_id LIMIT ? OFFSET ?',
          [...whereArgs, batchSize, offset],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          final id = row['vod_id']?.toString().trim() ?? '';
          if (id.isEmpty) continue;
          for (final column in playColumns) {
            final url = row[column]?.toString().trim() ?? '';
            if (url.isEmpty || foundKeys.contains('$id|$url')) continue;
            final expiry = playUrlExpiryOf(
              url: url,
              source: '',
              metaExpiresAt: metaByKey['$id|$url'] ?? '',
            );
            if (isPlayUrlExpired(expiry, now: now)) addFound(id, url);
          }
        }
        offset += rows.length;
        if (rows.length < batchSize) break;
        await Future<void>.delayed(Duration.zero);
      }
    }
  }
  return found;
}

/// 删除本体（生产在事务里跑）：先按同一口径收集过期行，
/// 再分块删播放表与附属表对应行、清 videos 兜底列。
/// 回实际删除的过期线路条数。
Future<int> deleteExpiredPlayUrlsWithExecutor(
  DatabaseExecutor db, {
  String? vodId,
  DateTime? now,
  int batchSize = 2000,
  void Function(int scanned, int total)? onProgress,
}) async {
  final found = await collectExpiredPlayUrlsWithExecutor(
    db,
    vodId: vodId,
    now: now,
    batchSize: batchSize,
    onProgress: onProgress,
  );
  if (found.isEmpty) return 0;
  final tables = await _tableSet(db);
  final metaTables = await _metaTables(db, tables);
  final videoCols = tables.contains('videos')
      ? await _columnSet(db, 'videos')
      : const <String>{};
  final playColumns = [
    for (final column in ['m3u8_url', 'vod_play_url'])
      if (videoCols.contains(column)) column,
  ];

  const chunk = 200;
  for (var start = 0; start < found.length; start += chunk) {
    final part = found.sublist(
      start,
      start + chunk > found.length ? found.length : start + chunk,
    );
    final placeholders = List.filled(part.length, '(?, ?)').join(', ');
    final args = <Object?>[
      for (final row in part) ...[row.vodId, row.url],
    ];
    if (tables.contains('video_play_urls')) {
      await db.rawDelete(
        'DELETE FROM video_play_urls '
        'WHERE (vod_id, play_url) IN ($placeholders)',
        args,
      );
    }
    for (final table in metaTables) {
      try {
        await db.rawDelete(
          'DELETE FROM ${_quoteIdent(table)} '
          'WHERE (vod_id, play_url) IN ($placeholders)',
          args,
        );
      } catch (_) {
        // 附属表删不掉不回滚本体：过期行已删，残留 meta
        // 行对不上播放行自然失效。
      }
    }
    for (final column in playColumns) {
      await db.rawUpdate(
        'UPDATE videos SET ${_quoteIdent(column)} = ? '
        'WHERE (vod_id, ${_quoteIdent(column)}) IN ($placeholders)',
        ['', ...args],
      );
    }
  }
  return found.length;
}
