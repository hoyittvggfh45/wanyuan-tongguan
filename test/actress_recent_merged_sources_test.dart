// 最近更新体现每次合库新增（2026-12-22 用户令「每次合并
// 的数据库新增的都要在演员库首页最近更新这个分类里面体
// 现出来」）：瑟瑟合入 yk98 后不在最近合并名单里、整批
// 2298 条在最近更新看不见。口径改非静态来源自动认最近
// 合并（新来源不用改壳）+ 按来源轮转交错（任一来源几
// 千部不整段压住其他新批）。本机跑不了真 sqflite 服务
// 层，按瘦身库两档法验：等价 SQL 模型（照生产构造、常
// 量直引）在真瘦身夹具上执行 + 源码不变量。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/actress/actress_film_library.dart';

import 'actress_magnet_library_test.dart' show FfiDatabase;

void main() {
  test('最近合并名单顺序即新旧、与静态来源不重叠', () {
    expect(kRecentMergePlayFroms.first, '瑟瑟');
    expect(kRecentMergePlayFroms, contains('8k影库'));
    for (final s in kStaticPlayFroms) {
      expect(kRecentMergePlayFroms, isNot(contains(s)));
    }
    expect(kStaticPlayFroms, containsAll(['whos.tv', 'hsck', 'magnet']));
  });

  test('等价SQL:新来源自动进最近更新且各来源轮转交错', () async {
    final dir = await Directory.systemTemp.createTemp('recent_merged');
    addTearDown(() => dir.delete(recursive: true));
    final db = await FfiDatabase.open('${dir.path}/slim.db');
    addTearDown(db.close);
    await db.execute(
      'CREATE TABLE videos (vod_id TEXT, title TEXT, pic_url TEXT, '
      'category TEXT, tags TEXT, stills TEXT, PRIMARY KEY (vod_id)) '
      'WITHOUT ROWID',
    );
    await db.execute(
      'CREATE TABLE video_play_urls (vod_id TEXT, play_url TEXT, '
      'play_from TEXT, PRIMARY KEY (vod_id, play_url)) WITHOUT ROWID',
    );
    Future<void> work(String id, String from) async {
      await db.insert('videos', {
        'vod_id': id,
        'title': id,
        'pic_url': '',
        'category': '',
        'tags': '',
        'stills': '',
      });
      await db.insert('video_play_urls', {
        'vod_id': id,
        'play_url': 'https://x.test/$id.m3u8',
        'play_from': from,
      });
    }

    // 瑟瑟/8k/瑟影视各 3 部、名单外新来源 2 部、静态与
    // m3u 导入源各 1 部（不该进最近合并段）。
    for (var i = 1; i <= 3; i++) {
      await work('sese_$i', '瑟瑟');
      await work('zz8k-$i', '8k影库');
      await work('seyingshi_$i', '瑟影视');
    }
    await work('newsrc_1', '下次合库新来源');
    await work('newsrc_2', '下次合库新来源');
    await work('static_1', 'hsck');
    await work('m3u_1', 'm3u:user_m3u');

    final staticMarks = List.filled(kStaticPlayFroms.length, '?').join(', ');
    final recentPred =
        'play_from NOT IN ($staticMarks) '
        "AND play_from NOT LIKE 'm3u:%'";
    final prioCase = [
      for (var i = 0; i < kRecentMergePlayFroms.length; i++)
        'WHEN ? THEN ${i + 1}',
    ].join(' ');
    final rows = await db.rawQuery(
      'SELECT vod_id FROM ('
      'SELECT *, ROW_NUMBER() OVER '
      '(PARTITION BY prio ORDER BY vod_id DESC) AS rn FROM ('
      'SELECT v.vod_id AS vod_id, t.prio AS prio FROM videos v '
      'JOIN (SELECT vod_id, '
      'MIN(CASE play_from $prioCase ELSE 0 END) AS prio '
      'FROM video_play_urls WHERE $recentPred GROUP BY vod_id) t '
      'ON t.vod_id = v.vod_id'
      ')) ORDER BY rn ASC, prio ASC, vod_id DESC LIMIT ? OFFSET ?',
      [...kRecentMergePlayFroms, ...kStaticPlayFroms, 30, 0],
    );
    final ids = [for (final r in rows) r['vod_id'] as String];
    // 静态/m3u 不进段；名单外新来源自动进来且排最前。
    expect(ids, isNot(contains('static_1')));
    expect(ids, isNot(contains('m3u_1')));
    expect(ids.first, 'newsrc_2');
    // 首轮每家各出一部：瑟瑟在首屏、不被整段压住。
    expect(ids.take(4), containsAll(['sese_3', 'zz8k-3', 'seyingshi_3']));
    expect(ids.length, 11);
  });

  test('源码不变量:非静态自动认+轮转+缓存失效', () {
    final lib = File(
      'lib/actress/actress_film_library.dart',
    ).readAsStringSync();
    expect(lib, contains("play_from NOT LIKE 'm3u:%'"));
    expect(lib, contains('ROW_NUMBER() OVER'));
    expect(lib, contains('kStaticPlayFroms'));
    final page = File('lib/actress/actress_nvku_page.dart').readAsStringSync();
    expect(page, contains("'v8|"));
  });
}
