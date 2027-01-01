import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_sql_import.dart';

/// 模拟 sqflite 打开 staging 库的假执行器：库里预置
/// android_metadata，对系统表的任何语句、以及重复
/// CREATE TABLE/INDEX（无 IF NOT EXISTS）都抛
/// already exists——2027-01-01 whos女优库.sql 真机故障形态。
class _SqfliteLikeExecutor implements SqlImportExecutor {
  final singles = <String>[];
  final tables = <String>{'android_metadata'};
  final indexes = <String>{};
  final counts = <String, int>{};

  static bool _isSystem(String sql) =>
      RegExp(
        r'\b(android_metadata|sqlite_sequence|sqlite_stat1)\b',
        caseSensitive: false,
      ).hasMatch(sql);

  @override
  Future<void> execute(String sql) async {
    if (_isSystem(sql)) {
      throw StateError('table android_metadata already exists');
    }
    singles.add(sql);
    final table = RegExp(
      r'CREATE TABLE\s+(IF NOT EXISTS\s+)?"?(\w+)',
      caseSensitive: false,
    ).firstMatch(sql);
    if (table != null) {
      final name = table.group(2)!.toLowerCase();
      if (tables.contains(name) && table.group(1) == null) {
        throw StateError('table $name already exists');
      }
      tables.add(name);
    }
    final index = RegExp(
      r'CREATE (?:UNIQUE )?INDEX\s+(IF NOT EXISTS\s+)?"?(\w+)',
      caseSensitive: false,
    ).firstMatch(sql);
    if (index != null) {
      final name = index.group(2)!.toLowerCase();
      if (indexes.contains(name) && index.group(1) == null) {
        throw StateError('index $name already exists');
      }
      indexes.add(name);
    }
  }

  @override
  Future<void> executeBatch(List<String> statements) async {
    for (final statement in statements) {
      if (_isSystem(statement)) {
        throw StateError('table android_metadata already exists');
      }
      final table = RegExp(
        r'INSERT INTO\s+"?(\w+)',
        caseSensitive: false,
      ).firstMatch(statement)?.group(1)?.toLowerCase();
      if (table == null) continue;
      counts[table] = (counts[table] ?? 0) + 1;
    }
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql) async {
    if (sql.contains('sqlite_master')) {
      return [
        for (final t in tables) {'name': t},
      ];
    }
    final table =
        RegExp(
              r'FROM\s+(\w+)',
              caseSensitive: false,
            ).firstMatch(sql)?.group(1)?.toLowerCase() ??
        '';
    return [
      {'COUNT(*)': counts[table] ?? 0},
    ];
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('系统表过滤与 DDL 幂等（android_metadata 冲突修复）', () {
    test('isSystemTableStatement 判定', () {
      expect(
        isSystemTableStatement(
          'CREATE TABLE android_metadata (locale TEXT);',
        ),
        isTrue,
      );
      expect(
        isSystemTableStatement(
          "INSERT INTO android_metadata VALUES('zh_CN');",
        ),
        isTrue,
      );
      expect(
        isSystemTableStatement(
          "INSERT INTO sqlite_sequence VALUES('videos',3);",
        ),
        isTrue,
      );
      expect(
        isSystemTableStatement(
          'CREATE INDEX idx ON sqlite_sequence(name);',
        ),
        isTrue,
      );
      expect(
        isSystemTableStatement('CREATE TABLE videos (vod_id TEXT);'),
        isFalse,
      );
      expect(
        isSystemTableStatement("INSERT INTO videos VALUES('v1');"),
        isFalse,
      );
    });

    test('idempotentDdlStatement 补 IF NOT EXISTS / IF EXISTS', () {
      expect(
        idempotentDdlStatement('CREATE TABLE videos (vod_id TEXT);'),
        'CREATE TABLE IF NOT EXISTS videos (vod_id TEXT);',
      );
      expect(
        idempotentDdlStatement('CREATE UNIQUE INDEX idx ON videos(title);'),
        'CREATE UNIQUE INDEX IF NOT EXISTS idx ON videos(title);',
      );
      expect(
        idempotentDdlStatement(
          'CREATE TABLE IF NOT EXISTS videos (vod_id TEXT);',
        ),
        'CREATE TABLE IF NOT EXISTS videos (vod_id TEXT);',
      );
      expect(
        idempotentDdlStatement('DROP TABLE videos;'),
        'DROP TABLE IF EXISTS videos;',
      );
      expect(
        idempotentDdlStatement("INSERT INTO videos VALUES('v1');"),
        "INSERT INTO videos VALUES('v1');",
      );
    });

    test('带 android_metadata 与重复 DDL 的样本导入成功', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'sql_import_system_',
      );
      addTearDown(() => tempDir.deleteSync(recursive: true));
      const sample = '''
CREATE TABLE android_metadata (locale TEXT);
INSERT INTO android_metadata VALUES('zh_CN');
CREATE TABLE videos (vod_id TEXT PRIMARY KEY, title TEXT, pic_url TEXT, m3u8_url TEXT, vod_remarks TEXT, vod_pubdate TEXT, vod_area TEXT, vod_year TEXT, vod_content TEXT, vod_play_from TEXT, vod_play_url TEXT, type_name TEXT, created_at TEXT);
CREATE TABLE videos (vod_id TEXT PRIMARY KEY, title TEXT, pic_url TEXT, m3u8_url TEXT, vod_remarks TEXT, vod_pubdate TEXT, vod_area TEXT, vod_year TEXT, vod_content TEXT, vod_play_from TEXT, vod_play_url TEXT, type_name TEXT, created_at TEXT);
CREATE TABLE actresses (cate_id TEXT PRIMARY KEY, name TEXT, avatar TEXT, created_at TEXT, sex TEXT, roster_id TEXT, claimed INTEGER);
CREATE TABLE video_actress (vod_id TEXT, cate_id TEXT, PRIMARY KEY (vod_id, cate_id));
CREATE TABLE video_play_urls (vod_id TEXT, play_url TEXT, play_from TEXT, PRIMARY KEY (vod_id, play_url));
CREATE INDEX idx_videos_title ON videos(title);
CREATE INDEX idx_videos_title ON videos(title);
INSERT INTO videos VALUES('v1','标题一','http://x/c1.jpg','http://x/1.m3u8','','','','','','','http://x/1.m3u8','有码','');
INSERT INTO actresses VALUES('a1','甲','http://x/a1.jpg','','女','',0);
INSERT INTO video_actress VALUES('v1','a1');
INSERT INTO video_play_urls VALUES('v1','http://x/1.m3u8','');
INSERT INTO sqlite_sequence VALUES('videos',1);
''';
      final sqlFile = File('${tempDir.path}/whos.sql');
      await sqlFile.writeAsString(sample);
      final livePath = '${tempDir.path}/女优库.db';
      await File(livePath).writeAsString('OLDDB');

      final executor = _SqfliteLikeExecutor();
      final importer = ActressSqlImporter(
        batchSize: 100,
        executorFactory: (tempPath) async {
          await File(tempPath).writeAsString('NEWDB');
          return executor;
        },
      );
      final result = await importer.importFile(
        sqlPath: sqlFile.path,
        dbPath: livePath,
        closeDatabase: () async {},
        onProgress: (_) {},
      );
      expect(result.ok, isTrue, reason: result.error);
      expect(result.videos, 1);
      expect(result.actresses, 1);
      expect(result.playUrls, 1);
      expect(
        executor.singles.any(
          (s) => s.toLowerCase().contains('android_metadata'),
        ),
        isFalse,
      );
    });
  });
}
