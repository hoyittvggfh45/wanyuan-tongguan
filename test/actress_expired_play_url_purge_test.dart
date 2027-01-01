// 删除过期播放链接（2027-01-01 用户令）：内存假执行器钉
// 收集/删除口径——只删已过期（附属表/e 参数/文案三路），
// 无时效/未过期/无标记保留，附属表对应行同步删，videos
// 兜底列清掉，单部过滤与分批扫描不漏行。
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'package:fqapp/actress/actress_expired_play_url_purge.dart';

class _FakeExecutor implements DatabaseExecutor {
  _FakeExecutor({
    required this.playRows,
    required this.metaRows,
    required this.videos,
    this.hasMetaTable = true,
  });

  final List<Map<String, String>> playRows;
  final List<Map<String, String>> metaRows;

  /// vod_id -> {m3u8_url, vod_play_url}
  final Map<String, Map<String, String>> videos;
  final bool hasMetaTable;

  List<Map<String, Object?>> _page(
    List<Map<String, String>> rows,
    String sql,
    List<Object?>? arguments,
  ) {
    var filtered = rows;
    if (sql.contains('LOWER(vod_id)')) {
      final vodId = arguments!.first.toString().toLowerCase();
      filtered = [
        for (final row in rows)
          if (row['vod_id']!.toLowerCase() == vodId) row,
      ];
    }
    if (!sql.contains('LIMIT ? OFFSET ?')) {
      return [for (final row in filtered) Map<String, Object?>.from(row)];
    }
    final limit = arguments![arguments.length - 2] as int;
    final offset = arguments.last as int;
    if (offset >= filtered.length) return const [];
    final end = offset + limit > filtered.length
        ? filtered.length
        : offset + limit;
    return [
      for (final row in filtered.sublist(offset, end))
        Map<String, Object?>.from(row),
    ];
  }

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    if (sql.contains('sqlite_master')) {
      return [
        {'name': 'videos'},
        {'name': 'video_play_urls'},
        if (hasMetaTable) {'name': 'getav_play_url_meta'},
      ];
    }
    if (sql.contains('PRAGMA table_info')) {
      if (sql.contains('getav_play_url_meta')) {
        return [
          {'name': 'vod_id'},
          {'name': 'play_url'},
          {'name': 'source_type'},
          {'name': 'expires_at'},
        ];
      }
      if (sql.contains('"videos"')) {
        return [
          {'name': 'vod_id'},
          {'name': 'm3u8_url'},
          {'name': 'vod_play_url'},
        ];
      }
      return [
        {'name': 'vod_id'},
        {'name': 'play_url'},
        {'name': 'play_from'},
      ];
    }
    if (sql.contains('COUNT(*)')) {
      var rows = playRows;
      if (sql.contains('LOWER(vod_id)')) {
        final vodId = arguments!.first.toString().toLowerCase();
        rows = [
          for (final row in rows)
            if (row['vod_id']!.toLowerCase() == vodId) row,
        ];
      }
      return [
        {'c': rows.length},
      ];
    }
    if (sql.contains('getav_play_url_meta')) {
      return _page(metaRows, sql, arguments);
    }
    if (sql.contains('FROM video_play_urls')) {
      return _page(playRows, sql, arguments);
    }
    if (sql.contains('FROM videos')) {
      final rows = [
        for (final entry in videos.entries)
          {
            'vod_id': entry.key,
            'm3u8_url': entry.value['m3u8_url'] ?? '',
            'vod_play_url': entry.value['vod_play_url'] ?? '',
          },
      ];
      return _page(rows, sql, arguments);
    }
    return const [];
  }

  Set<String> _pairs(List<Object?> arguments, int start) {
    final keys = <String>{};
    for (var i = start; i + 1 < arguments.length; i += 2) {
      keys.add('${arguments[i]}|${arguments[i + 1]}');
    }
    return keys;
  }

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) async {
    final keys = _pairs(arguments!, 0);
    final target = sql.contains('getav_play_url_meta') ? metaRows : playRows;
    final before = target.length;
    target.removeWhere(
      (row) => keys.contains('${row['vod_id']}|${row['play_url']}'),
    );
    return before - target.length;
  }

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) async {
    final column = sql.contains('"m3u8_url"') ? 'm3u8_url' : 'vod_play_url';
    final keys = _pairs(arguments!, 1);
    var changed = 0;
    for (final entry in videos.entries) {
      if (keys.contains('${entry.key}|${entry.value[column]}')) {
        entry.value[column] = '';
        changed++;
      }
    }
    return changed;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  final now = DateTime(2027, 1, 1);
  final pastE = DateTime(2026, 6, 1).millisecondsSinceEpoch ~/ 1000;

  _FakeExecutor build({bool hasMetaTable = true}) => _FakeExecutor(
    hasMetaTable: hasMetaTable,
    playRows: [
      {
        'vod_id': 'abc-001',
        'play_url': 'https://x/old.m3u8',
        'play_from': 'GetAV 1080P·2026-12-17到期',
      },
      {
        'vod_id': 'abc-001',
        'play_url': 'https://x/keep.m3u8',
        'play_from': 'GetAV 1080P·无时效',
      },
      {
        'vod_id': 'abc-001',
        'play_url': 'https://x/meta.m3u8',
        'play_from': 'GetAV 1080P',
      },
      {
        'vod_id': 'def-002',
        'play_url': 'https://x/e.m3u8?e=$pastE',
        'play_from': '某站',
      },
      {
        'vod_id': 'def-002',
        'play_url': 'https://x/future.m3u8',
        'play_from': '某站·2028-01-01到期',
      },
      {
        'vod_id': 'def-002',
        'play_url': 'https://x/plain.m3u8',
        'play_from': '8k影库',
      },
    ],
    metaRows: [
      {
        'vod_id': 'abc-001',
        'play_url': 'https://x/meta.m3u8',
        'expires_at': '2026-01-01',
      },
      {
        'vod_id': 'abc-001',
        'play_url': 'https://x/keep.m3u8',
        'expires_at': '',
      },
    ],
    videos: {
      'abc-001': {'m3u8_url': 'https://x/old.m3u8', 'vod_play_url': ''},
      'ghi-003': {
        'm3u8_url': 'https://x/only.m3u8?e=$pastE',
        'vod_play_url': '',
      },
    },
  );

  test('全库收集：三路过期 + 兜底列独行，无时效/未过期不收', () async {
    final db = build();
    final found = await collectExpiredPlayUrlsWithExecutor(db, now: now);
    expect(
      {for (final row in found) '${row.vodId}|${row.url}'},
      {
        'abc-001|https://x/old.m3u8',
        'abc-001|https://x/meta.m3u8',
        'def-002|https://x/e.m3u8?e=$pastE',
        'ghi-003|https://x/only.m3u8?e=$pastE',
      },
    );
  });

  test('单部过滤大小写不敏感', () async {
    final db = build();
    final found = await collectExpiredPlayUrlsWithExecutor(
      db,
      vodId: 'ABC-001',
      now: now,
    );
    expect(found.length, 2);
  });

  test('分批扫描不漏行（batchSize=2）', () async {
    final db = build();
    final progress = <int>[];
    final found = await collectExpiredPlayUrlsWithExecutor(
      db,
      now: now,
      batchSize: 2,
      onProgress: (scanned, total) => progress.add(scanned),
    );
    expect(found.length, 4);
    expect(progress.last, 6);
  });

  test('删除：播放行+附属表行+兜底列一起清，保留行不动', () async {
    final db = build();
    final deleted = await deleteExpiredPlayUrlsWithExecutor(db, now: now);
    expect(deleted, 4);
    expect(
      {for (final row in db.playRows) row['play_url']},
      {
        'https://x/keep.m3u8',
        'https://x/future.m3u8',
        'https://x/plain.m3u8',
      },
    );
    expect(db.metaRows.length, 1);
    expect(db.metaRows.single['play_url'], 'https://x/keep.m3u8');
    expect(db.videos['abc-001']!['m3u8_url'], '');
    expect(db.videos['ghi-003']!['m3u8_url'], '');
    // 再删一次无事发生。
    expect(await deleteExpiredPlayUrlsWithExecutor(db, now: now), 0);
  });

  test('无附属表容错：文案/e 参数两路照常', () async {
    final db = build(hasMetaTable: false);
    final found = await collectExpiredPlayUrlsWithExecutor(db, now: now);
    expect(found.length, 3);
  });
}
