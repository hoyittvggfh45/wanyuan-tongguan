import 'dart:async';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../services/import_debug_log.dart';
import '../services/play_route_save.dart' show isDirectPlayUrl;
import 'actress_db_source.dart';

/// 无播放链接作品详情自动补链写回（2026-12-21 用户令：
/// 新增女优番号无播放链接，详情自动补播放链接写入保存、
/// 下次能看）。
///
/// 背景：详情页开页已按番号自动搜在线线路并自动起播，
/// 搜到的线此前只在真出画后进线路缓存（SharedPreferences
/// 小存储、上限 200 部）——作品在女优库里仍是「无播放
/// 链接」，列表/计数继续按无链接隐藏（补丁 23 口径），
/// 缓存被淘汰或换入口进来还要重搜。本件把补到的直链
/// 写回女优库本体 `video_play_urls`（play_from 标真实
/// 来源，如 123AV / MissAV），下次打开就是库内本地线
/// 直接播，作品也随之在列表与女优作品数里正常显示。
///
/// 写回纪律（只补空、绝不覆盖）：
/// - 只写 http(s) 直链；磁力、网盘会话链不进库；
/// - 作品必须已在库里（videos 有行），不凭空建作品；
/// - 库里已有任一 http 播放行、或 videos 播放列已有
///   http 地址时一律不写（已有链接的作品不追加搜线，
///   死链修复走既有修复流程，不在本件范围）；
/// - 只剩磁力行的作品照补 http 行，磁力行不动；
/// - 远程读取模式/本地没库时写不进，回 false 静默跳过，
///   详情页的线路缓存照常保存，下次仍能播；
/// - 全部吞错：写回失败只落诊断日志，绝不挡详情与播放。
///
/// 在线库整包更新会顶替库文件，本件写回的行随旧库一起
/// 被顶掉——所以详情页同时把这条线记进线路缓存备选
/// （带请求头），整包更新后下次打开仍先播缓存线、再
/// 由本件重新写回，两路互保。

/// 详情页注入缝：生产走 [ActressPlayUrlBackfiller.backfill]，
/// 测试注入记录型假件断言调用口径。
typedef ActressPlayUrlBackfillFn =
    Future<bool> Function({
      required String vodId,
      required String code,
      required String url,
      required String sourceLabel,
    });

class ActressPlayUrlBackfiller {
  ActressPlayUrlBackfiller({Future<String> Function()? pathResolver})
    : _pathResolver =
          pathResolver ?? (() => ActressDbSource.instance.effectiveDbPath());

  final Future<String> Function() _pathResolver;

  /// 进程级串行队列：多条线先后验活/真播时逐个写回，
  /// 不并行开写连接抢库锁（与既有写库器串行口径一致）。
  static Future<void> _tail = Future.value();

  /// 把一条补到的直链写回库里。回 true = 本次新写入；
  /// 回 false = 没写（已有链接/作品不在库/没本地库/失败），
  /// 调用方不据此报错。
  Future<bool> backfill({
    required String vodId,
    required String code,
    required String url,
    required String sourceLabel,
  }) {
    final run = _tail.then(
      (_) => _backfillNow(
        vodId: vodId,
        code: code,
        url: url,
        sourceLabel: sourceLabel,
      ),
    );
    _tail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<bool> _backfillNow({
    required String vodId,
    required String code,
    required String url,
    required String sourceLabel,
  }) async {
    final target = url.trim();
    if (!isDirectPlayUrl(target)) return false;
    final candidates = <String>{
      vodId.trim(),
      code.trim(),
      vodId.trim().toLowerCase(),
      code.trim().toLowerCase(),
    }..removeWhere((row) => row.isEmpty);
    if (candidates.isEmpty) return false;
    Database? db;
    try {
      final path = (await _pathResolver()).trim();
      if (path.isEmpty || !File(path).existsSync()) return false;
      db = await openDatabase(path, singleInstance: false);
      return await db.transaction(
        (txn) => backfillPlayUrlWithExecutor(
          txn,
          candidates: candidates.toList(),
          url: target,
          sourceLabel: sourceLabel.trim(),
        ),
      );
    } catch (error) {
      unawaited(
        ImportDebugLog.record(
          stage: '无链接补链写回 ActressPlayUrlBackfiller',
          error: error,
        ).catchError((_) {}),
      );
      return false;
    } finally {
      try {
        await db?.close();
      } catch (_) {
        // 关连接失败不挡播放。
      }
    }
  }
}

/// 写回本体（执行器注入缝，单测用内存假件钉口径；生产
/// 在事务里跑）。[candidates] 是作品 id/番号的候选形态，
/// 库里 vod_id 大小写不一（瘦身库小写 slug、详情页番号
/// 大写），按大小写不敏感命中后用库内原形 vod_id 落行。
Future<bool> backfillPlayUrlWithExecutor(
  DatabaseExecutor db, {
  required List<String> candidates,
  required String url,
  required String sourceLabel,
}) async {
  final tableRows = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type IN ('table','view')",
  );
  final tables = {for (final row in tableRows) row['name']?.toString() ?? ''};
  if (!tables.contains('videos')) return false;

  String? actualVodId;
  for (final candidate in candidates) {
    final rows = await db.rawQuery(
      'SELECT vod_id FROM videos '
      'WHERE vod_id = ? OR LOWER(vod_id) = LOWER(?) LIMIT 1',
      [candidate, candidate],
    );
    if (rows.isNotEmpty) {
      actualVodId = rows.first['vod_id']?.toString() ?? '';
      if (actualVodId.isNotEmpty) break;
    }
  }
  if (actualVodId == null || actualVodId.isEmpty) return false;

  final videoCols = await _columnSet(db, 'videos');
  final playCols = tables.contains('video_play_urls')
      ? await _columnSet(db, 'video_play_urls')
      : const <String>{};
  if (!tables.contains('video_play_urls') &&
      !videoCols.contains('m3u8_url') &&
      !videoCols.contains('vod_play_url')) {
    return false;
  }

  // 已有 http 播放行就不追加：本件只补「无播放链接」的
  // 作品，已有链接（含死链）不归这里管。
  if (tables.contains('video_play_urls')) {
    final existing = await db.rawQuery(
      'SELECT play_url FROM video_play_urls '
      "WHERE vod_id = ? AND LOWER(TRIM(play_url)) LIKE 'http%' LIMIT 1",
      [actualVodId],
    );
    if (existing.isNotEmpty) return false;
  }
  // videos 播放列已有 http 地址同样算有链接（完整库口径）。
  final columnValues = <String, String>{};
  for (final column in ['m3u8_url', 'vod_play_url']) {
    if (!videoCols.contains(column)) continue;
    final rows = await db.rawQuery(
      'SELECT "$column" AS value FROM videos WHERE vod_id = ? LIMIT 1',
      [actualVodId],
    );
    final value = rows.isEmpty
        ? ''
        : (rows.first['value']?.toString() ?? '').trim();
    columnValues[column] = value;
    if (isDirectPlayUrl(value)) return false;
  }

  var wrote = false;
  if (tables.contains('video_play_urls')) {
    if (playCols.contains('play_from')) {
      await db.rawInsert(
        'INSERT OR IGNORE INTO video_play_urls '
        '(vod_id, play_url, play_from) VALUES (?, ?, ?)',
        [actualVodId, url, sourceLabel],
      );
    } else {
      await db.rawInsert(
        'INSERT OR IGNORE INTO video_play_urls '
        '(vod_id, play_url) VALUES (?, ?)',
        [actualVodId, url],
      );
    }
    wrote = true;
  }
  // 完整库播放列为空时一并填上：只读 m3u8_url 的旧入口
  // 下次也能直接播，不必等播放表口径。
  final fill = <String, Object?>{
    for (final entry in columnValues.entries)
      if (entry.value.isEmpty) entry.key: url,
  };
  if (fill.isNotEmpty) {
    final assignments = fill.keys.map((column) => '"$column" = ?').join(', ');
    final changed = await db.rawUpdate(
      'UPDATE videos SET $assignments WHERE vod_id = ?',
      [...fill.values, actualVodId],
    );
    if (changed > 0) wrote = true;
  }
  return wrote;
}

Future<Set<String>> _columnSet(DatabaseExecutor db, String table) async {
  final rows = await db.rawQuery('PRAGMA table_info("$table")');
  return {for (final row in rows) row['name']?.toString() ?? ''};
}
