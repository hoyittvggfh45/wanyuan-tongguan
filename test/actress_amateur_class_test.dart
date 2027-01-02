// 素人桶归入素人女友（2027-01-02 用户令「原来的演员
// 里面的素人，要放素人女友里」+ 截图选素人女友「暂无
// 人物」）：
// - 素人只在素人女友分类/搜索素人/厂商筛时出卡，普通
//   名单（全部/女优/榜单）不显示；
// - 汇总表缺行时分类直查兜底，actress_class 挂着的
//   327 人 + 素人桶筛得出来；
// - 空第一页不进名单缓存（无 TTL 落盘缓存把瞬时空
//   结果长存成空名单）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/video_db_normalize.dart';

import 'actress_magnet_library_test.dart' show FfiDatabase;

void main() {
  group('素人桶显隐口径', () {
    test('只在素人女友/搜索/厂商筛时可见', () {
      expect(actressAmateurBucketVisible(), isFalse);
      expect(
        actressAmateurBucketVisible(className: '素人女友'),
        isTrue,
      );
      expect(actressAmateurBucketVisible(className: '日本女优'), isFalse);
      expect(actressAmateurBucketVisible(query: '素人'), isTrue);
      expect(actressAmateurBucketVisible(query: '素'), isTrue);
      expect(actressAmateurBucketVisible(query: '波多野'), isFalse);
      expect(actressAmateurBucketVisible(maker: '1pondo'), isTrue);
    });

    test('排除条件与可见口径同进同出', () {
      expect(
        actressAmateurBucketExclusion('r.name'),
        "r.name <> '素人'",
      );
      expect(
        actressAmateurBucketExclusion('r.name', className: '素人女友'),
        isNull,
      );
      expect(
        actressAmateurBucketExclusion('a.name', query: '素人'),
        isNull,
      );
    });

    test('汇总签名 v7 且脏名表不含素人', () {
      expect(actressRollupSignatureVersion, 'v7');
      expect(actressRollupDirtyNames, isNot(contains('素人')));
      expect(actressRollupDirtyNames, contains('分享者'));
    });
  });

  group('内存库名单素人显隐', () {
    Future<MemoryActressDatabase> seed() async {
      final db = MemoryActressDatabase();
      for (final name in ['素人', '普通甲']) {
        final person = (await db.upsertRosterPerson(
          RosterPerson(
            source: ActressRosterSourceId.chaoliu,
            sourceId: 'am-$name',
            name: name,
            sex: 'female',
          ),
        ))!;
        await db.upsertWorks(person.localId, const [
          RosterFilm(code: 'SSIS-001', category: '有码'),
        ]);
      }
      return db;
    }

    test('全部/女优名单不显示素人，搜索素人出卡，计数对齐', () async {
      final db = await seed();
      Future<List<String>> names({
        ActressSexFilter sex = ActressSexFilter.all,
        String query = '',
      }) async => (await db.listPersons(
        sex: sex,
        sort: ActressSort.nameAsc,
        query: query,
        offset: 0,
        limit: 20,
      )).map((p) => p.displayName).toList();
      expect(await names(), ['普通甲']);
      expect(await names(sex: ActressSexFilter.female), ['普通甲']);
      expect(await names(query: '素人'), ['素人']);
      expect(
        await db.countPersons(sex: ActressSexFilter.all, query: ''),
        1,
      );
      expect(
        await db.countPersons(sex: ActressSexFilter.all, query: '素人'),
        1,
      );
      final ranking = await db.allPersonsForRanking(
        sex: ActressSexFilter.all,
      );
      expect(ranking.map((p) => p.displayName), ['普通甲']);
    });
  });

  group('素人女友分类直查（汇总缺行兜底）', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('amateur_class_');
    });
    tearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    test('actress_class 的人 + 素人桶直查全出，作品数同口径', () async {
      final db = await FfiDatabase.open(path.join(dir.path, 'slim.db'));
      addTearDown(db.close);
      for (final ddl in const [
        'CREATE TABLE actresses (cate_id TEXT, name TEXT, avatar TEXT, '
            'sex TEXT, PRIMARY KEY (cate_id)) WITHOUT ROWID',
        'CREATE TABLE actress_class (cate_id TEXT, class_name TEXT, '
            'PRIMARY KEY (cate_id, class_name)) WITHOUT ROWID',
        'CREATE TABLE videos (vod_id TEXT, title TEXT, pic_url TEXT, '
            'category TEXT, tags TEXT, stills TEXT, '
            'PRIMARY KEY (vod_id)) WITHOUT ROWID',
        'CREATE TABLE video_actress (vod_id TEXT, cate_id TEXT, '
            'PRIMARY KEY (vod_id, cate_id)) WITHOUT ROWID',
        'CREATE TABLE video_play_urls (vod_id TEXT, play_url TEXT, '
            'play_from TEXT, PRIMARY KEY (vod_id, play_url)) '
            'WITHOUT ROWID',
      ]) {
        await db.execute(ddl);
      }
      // 素人女友两位真人 + 素人桶；日本女优一位不该混进来。
      // 云端蜜战是 gossip 系列脏名（头像占位图、cate_id
      // 即系列名），孕馨阁同理；无作品真人小芳作品数 0。
      // 素人女友只留素人桶 + 有可播作品的真人（2027-01-02
      // 截图全约 0 部：脏名与无链 0 部人一律剔除）。
      for (final (cate, name, cls) in [
        ('mdq_1', '婉儿', '素人女友'),
        ('mdq_2', '倾城', '素人女友'),
        ('mdq_3', '小芳', '素人女友'),
        ('suren', '素人', '素人女友'),
        ('云端蜜战', '云端蜜战', '素人女友'),
        ('孕馨阁', '孕馨阁', '素人女友'),
        ('jp_1', '波多野结衣', '日本女优'),
      ]) {
        await db.insert('actresses', {
          'cate_id': cate,
          'name': name,
          'avatar': cate == '云端蜜战' || cate == '孕馨阁'
              ? 'https://shlcl-7.bcwni.com/actor/gossip/w'
              : '',
          'sex': 'female',
        });
        await db.insert('actress_class', {
          'cate_id': cate,
          'class_name': cls,
        });
      }
      for (final id in [
        'suren-001',
        'suren-002',
        'mdq-001',
        'mdq-002',
        'avnight_x-1',
      ]) {
        await db.insert('videos', {
          'vod_id': id,
          'title': id,
          'pic_url': '',
          'category': '素人',
          'tags': '',
          'stills': '',
        });
        if (!id.startsWith('avnight')) {
          await db.insert('video_play_urls', {
            'vod_id': id,
            'play_url': 'https://cdn.test/$id.m3u8',
            'play_from': '8k影库',
          });
        }
      }
      for (final (vod, cate) in [
        ('suren-001', 'suren'),
        ('suren-002', 'suren'),
        ('mdq-001', 'mdq_1'),
        ('mdq-002', 'mdq_2'),
        // 脏名关联 avnight 无链作品：作品数恒 0，不出卡。
        ('avnight_x-1', '云端蜜战'),
        ('avnight_x-1', '孕馨阁'),
      ]) {
        await db.insert('video_actress', {'vod_id': vod, 'cate_id': cate});
      }
      final rows = await db.rawQuery(
        actressClassDirectPersonsSql(
          slim: true,
          hasSex: true,
          hasPlayUrlsTable: true,
          sort: ActressSort.worksDesc,
          onlyPlayablePersons: true,
        ),
        ['素人女友', 60, 0],
      );
      expect(
        [for (final r in rows) r['display_name']],
        ['素人', '婉儿', '倾城'],
      );
      expect(rows.first['works_count'], 2);
      // 汇总自愈后素人行在汇总里，分类条件筛得出整组。
      expect(await ensureActressDbFastPathsOnDb(db), isTrue);
      // 脏名不进汇总；素人女友名单再按 works>0 剔无链人。
      final dirtyInRollup = await db.rawQuery(
        "SELECT name FROM actress_rollup WHERE name IN ('云端蜜战','孕馨阁')",
      );
      expect(dirtyInRollup, isEmpty);
      final rollupRows = await db.rawQuery(
        'SELECT r.name AS name FROM actress_rollup r '
        'WHERE ${actressClassNameCondition('r.name', '素人女友').$1} '
        'AND r.works > 0 '
        'ORDER BY r.works DESC, r.name ASC',
        ['素人女友'],
      );
      expect(
        [for (final r in rollupRows) r['name']],
        ['素人', '婉儿', '倾城'],
      );
    });
  });

  test('名单各分支与空页缓存接线在源码里', () {
    final db = File('lib/actress/actress_database.dart').readAsStringSync();
    // listPersons 三分支 + countPersons 三分支都拼排除条件。
    expect(
      'actressAmateurBucketExclusion('.allMatches(db).length,
      greaterThanOrEqualTo(7),
    );
    expect(db, contains('actressClassDirectPersonsSql('));
    // 胶囊人数按名单可筛口径（JOIN actresses 按名字去
    // 重），空分类数 0 自动隐藏；分类短页核对可筛人数
    // 后直查（国籍模特 318 只出 1 人的残名单也修）。
    expect(db, contains('COUNT(DISTINCT a.name) AS c'));
    expect(db, contains('persons.length < limit'));
    expect(db, contains('expected > persons.length'));
    final page = File(
      'lib/actress/actress_list_page.dart',
    ).readAsStringSync();
    expect(page, contains('if (persons.isEmpty) return;'));
    expect(page, contains('entry.persons.isEmpty'));
    // 名单缓存 key 带汇总签名版，旧毒缓存整批失效。
    expect(page, contains('actressRollupSignatureVersion,'));
    final cache = File(
      'lib/actress/actress_nvku_cache.dart',
    ).readAsStringSync();
    expect(cache, contains('if (persons.isEmpty) return;'));
    final normalize = File(
      'lib/actress/video_db_normalize.dart',
    ).readAsStringSync();
    expect(normalize, isNot(contains("'素人','分享者'")));
    final importer = File(
      'lib/actress/actress_sql_import.dart',
    ).readAsStringSync();
    expect(importer, contains('actressRollupDirtyNames'));
  });
}
