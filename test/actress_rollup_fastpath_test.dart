// 女优名单快路自愈（2026-12-15 加载超时定根）：在线包/
// 导入包不带 actress_rollup，壳此前从没建过，名单每次对
// video_actress 全量现算聚合，真机冷盘超 20 秒整页超时。
// 本测钉住：自愈建汇总表（同名去重计数）、签名落账、
// works 索引建成、二次调用签名命中不重建、结构不符不写。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import 'package:fqapp/actress/video_db_normalize.dart';

import 'actress_magnet_library_test.dart' show FfiDatabase;

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rollup_fastpath_');
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<FfiDatabase> seedSlim() async {
    final db = await FfiDatabase.open(path.join(dir.path, 'slim.db'));
    for (final ddl in const [
      'CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT)',
      'CREATE TABLE actresses (cate_id TEXT, name TEXT, avatar TEXT, '
          'sex TEXT, PRIMARY KEY (cate_id)) WITHOUT ROWID',
      'CREATE TABLE videos (vod_id TEXT, title TEXT, pic_url TEXT, '
          'category TEXT, tags TEXT, stills TEXT, '
          'PRIMARY KEY (vod_id)) WITHOUT ROWID',
      'CREATE TABLE video_actress (vod_id TEXT, cate_id TEXT, '
          'PRIMARY KEY (vod_id, cate_id)) WITHOUT ROWID',
      'CREATE TABLE video_play_urls (vod_id TEXT, play_url TEXT, '
          'play_from TEXT, PRIMARY KEY (vod_id, play_url)) WITHOUT ROWID',
      'CREATE INDEX idx_va_cate ON video_actress(cate_id)',
    ]) {
      await db.execute(ddl);
    }
    await db.insert('schema_meta', {
      'key': 'format',
      'value': 'actress_library_slim',
    });
    // 演员甲同名两行，abc-001 在两行下都挂着且有链接；
    // abc-002 无播放链接。列表与详情统一只数有链接作品：
    // 甲 1 部（旧口径去重数全部关联是 2 部、按 cate 求和 3 部）。
    await db.insert('actresses', {
      'cate_id': '001',
      'name': '演员甲',
      'avatar': 'https://img.test/a.jpg',
      'sex': 'female',
    });
    await db.insert('actresses', {
      'cate_id': '004',
      'name': '演员甲',
      'avatar': '',
      'sex': 'female',
    });
    await db.insert('actresses', {
      'cate_id': '002',
      'name': '演员乙',
      'avatar': '',
      'sex': '',
    });
    await db.insert('actresses', {
      'cate_id': '003',
      'name': '男演员丙',
      'avatar': 'https://img.test/c.jpg',
      'sex': 'male',
    });
    // 素人桶（2027-01-02 归素人女友）：汇总必须有行，
    // 名单侧按分类显隐；麻豆上传者与通用脏名不进汇总。
    await db.insert('actresses', {
      'cate_id': 'suren',
      'name': '素人',
      'avatar': '',
      'sex': '',
    });
    await db.insert('actresses', {
      'cate_id': 'madou:uploader1',
      'name': '上传者甲',
      'avatar': '',
      'sex': '',
    });
    await db.insert('actresses', {
      'cate_id': 'fxz',
      'name': '分享者',
      'avatar': '',
      'sex': '',
    });
    for (final id in ['abc-001', 'abc-002', 'def-001', 'suren-001']) {
      await db.insert('videos', {
        'vod_id': id,
        'title': id,
        'pic_url': '',
        'category': '有码',
        'tags': '',
        'stills': '',
      });
    }
    for (final (vod, cate) in [
      ('abc-001', '001'),
      ('abc-001', '004'),
      ('abc-002', '001'),
      ('def-001', '002'),
      ('suren-001', 'suren'),
    ]) {
      await db.insert('video_actress', {'vod_id': vod, 'cate_id': cate});
    }
    for (final vod in ['abc-001', 'def-001', 'suren-001']) {
      await db.insert('video_play_urls', {
        'vod_id': vod,
        'play_url': 'https://cdn.test/$vod.m3u8',
        'play_from': '8k影库',
      });
    }
    // 空链接行不算有链接。
    await db.insert('video_play_urls', {
      'vod_id': 'abc-002',
      'play_url': ' ',
      'play_from': '8k影库',
    });
    return db;
  }

  test('自愈建汇总表：同名去重、签名、works 索引', () async {
    final db = await seedSlim();
    addTearDown(db.close);
    expect(await ensureActressDbFastPathsOnDb(db), isTrue);
    final rows = await db.rawQuery(
      'SELECT name, works, sex, avatar FROM actress_rollup '
      'ORDER BY works DESC, name ASC',
    );
    expect(rows.length, 4);
    final jia = rows.firstWhere((r) => r['name'] == '演员甲');
    expect(jia['works'], 1, reason: '同名去重且无链接作品不数，与详情一致');
    expect(jia['avatar'], 'https://img.test/a.jpg');
    final male = rows.firstWhere((r) => r['name'] == '男演员丙');
    expect(male['works'], 0);
    expect(male['sex'], 'male');
    // 素人桶进汇总（素人女友分类筛得出），脏名不进。
    final suren = rows.firstWhere((r) => r['name'] == '素人');
    expect(suren['works'], 1);
    expect(rows.any((r) => r['name'] == '上传者甲'), isFalse);
    expect(rows.any((r) => r['name'] == '分享者'), isFalse);
    final meta = await db.rawQuery(
      "SELECT value FROM actress_rollup_meta WHERE key = 'signature'",
    );
    expect(meta.first['value'], 'v6:7/5/4/4');
    final indexes = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    );
    final names = {for (final r in indexes) r['name'].toString()};
    expect(names, contains('idx_actress_rollup_works'));
    expect(names, contains('idx_actresses_name'));
    // 2026-12-15 加载慢：video_actress 主键首列就是 vod_id，
    // 不许再建一份纯重复的 idx_va_vod 拖住首开；瘦身库没有
    // video_category/video_tag 表，相关索引不许盲建。
    expect(names, isNot(contains('idx_va_vod')));
    expect(names, isNot(contains('idx_vc_category')));
    expect(names, isNot(contains('idx_vt_tag')));
    expect(names, contains('idx_videos_category'));
  });

  test('签名命中二次调用不重建', () async {
    final db = await seedSlim();
    addTearDown(db.close);
    expect(await ensureActressDbFastPathsOnDb(db), isTrue);
    // 手改一行汇总值：签名没变时二次自愈不许把它刷回去，
    // 证明走的是跳过路而不是每开必重建。
    await db.execute(
      "UPDATE actress_rollup SET works = 99 WHERE name = '演员乙'",
    );
    expect(await ensureActressDbFastPathsOnDb(db), isTrue);
    final rows = await db.rawQuery(
      "SELECT works FROM actress_rollup WHERE name = '演员乙'",
    );
    expect(rows.first['works'], 99);
  });

  test('旧 v3 汇总签名强制重建为有链接口径', () async {
    final db = await seedSlim();
    addTearDown(db.close);
    expect(await ensureActressDbFastPathsOnDb(db), isTrue);
    await db.execute(
      "UPDATE actress_rollup SET works = 4743 WHERE name = '演员甲'",
    );
    await db.execute(
      "UPDATE actress_rollup_meta SET value = 'v3:4/4' "
      "WHERE key = 'signature'",
    );
    expect(await ensureActressDbFastPathsOnDb(db), isTrue);
    final rows = await db.rawQuery(
      "SELECT works FROM actress_rollup WHERE name = '演员甲'",
    );
    expect(rows.first['works'], 1);
  });

  test('结构不符不写不抛', () async {
    final db = await FfiDatabase.open(path.join(dir.path, 'other.db'));
    addTearDown(db.close);
    await db.execute('CREATE TABLE foo (id INTEGER)');
    expect(await ensureActressDbFastPathsOnDb(db), isFalse);
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    expect(
      {for (final r in tables) r['name'].toString()},
      isNot(contains('actress_rollup')),
    );
  });
}
