import 'dart:io';

import 'package:sqflite/sqflite.dart';

/// 给内部工作库补的索引（大库上按 vod_id / 人物名查得动）。
/// 只 CREATE INDEX，不改任何一行数据。
const _videoDbIndexSql = <String>[
  'CREATE INDEX IF NOT EXISTS idx_va_vod ON video_actress(vod_id)',
  'CREATE INDEX IF NOT EXISTS idx_va_cate ON video_actress(cate_id)',
  'CREATE INDEX IF NOT EXISTS idx_vc_category ON video_category(main_category)',
  'CREATE INDEX IF NOT EXISTS idx_vt_tag ON video_tag(tag_name)',
  'CREATE INDEX IF NOT EXISTS idx_actresses_name ON actresses(name)',
  'CREATE INDEX IF NOT EXISTS idx_moyi_v_pubdate ON videos(vod_pubdate)',
  'CREATE INDEX IF NOT EXISTS idx_moyi_vc_vod ON video_category(vod_id)',
  'CREATE INDEX IF NOT EXISTS idx_moyi_v_play_from ON videos(vod_play_from)',
];

/// 给内部工作库补索引（2026-11-23 v58 验机：全球丽影库读
/// videos 太慢——合并库的 videos 表除主键外一个索引都没有，34 万行
/// 全表扫；补索引必须对工作库生效，不能只修主库）。
///
/// 只 CREATE INDEX，不改任何一行数据；表/列不存在、库只读、磁盘满时
/// 单条跳过，整体永不抛错。调用方在只读打开前顺手调一次即可
/// （unawaited，不堵首屏；建过一次后 IF NOT EXISTS 直接跳过）。
/// 返回建成的条数（0 也正常：已经建过、或这个库不是视频库结构）。
Future<int> ensureVideoDbIndexes(String filePath) async {
  Database? db;
  try {
    final file = File(filePath);
    if (!await file.exists()) return 0;
    db = await openDatabase(filePath, singleInstance: false);
    var built = 0;
    for (final sql in _videoDbIndexSql) {
      try {
        await db.execute(sql);
        built++;
      } catch (_) {
        // 表/列不存在（不是视频库结构）或库只读：跳过这条。
      }
    }
    return built;
  } catch (_) {
    return 0;
  } finally {
    try {
      await db?.close();
    } catch (_) {}
  }
}

/// 名单汇总表签名版本：v4 起作品数只数有播放链接且未被
/// 硬线排除的作品，与详情 countWorks 同一口径（2026-12-21
/// 用户报列表约 4743 部、进详情共 3045 部：列表旧口径把
/// 无链接作品也数了）。v3 按同名去重数全部关联作品，v2
/// 按 cate_id 求和。签名另带 videos/video_play_urls 行数，
/// 只补播放链接时也重建，不留旧数。v5 汇总排除麻豆上传
/// 者与素人等通用名；v6 素人桶归回汇总（2027-01-02 用户
/// 令素人放素人女友分类，名单侧按分类显隐，汇总必须有
/// 这行才筛得出），签名 bump 强制旧汇总整表重建——旧
/// 汇总缺行时选素人女友整页「暂无人物」就是这么来的。
/// v7 汇总再排 gossip 频道/系列脏名（2027-01-02 截图：
/// 素人女友/素人胶囊有人但全约 0 部，云端蜜战/云雨娇啼/
/// 孕馨阁等系列名当演员）：这批人作品全是 avnight 元数据
/// 行、库里没有任何播放链接（yyk-v6 实测 322 个脏名、
/// 2346 部关联作品仅 25 部有链且多为同名撞入），作品数
/// 按有链口径自然全 0、点进去也播不了。签名 bump 强制
/// 旧汇总重建把脏名整批踢出名单。
const actressRollupSignatureVersion = 'v7';

/// gossip 频道/系列脏名判据（actresses 行级）：爱威奶
/// gossip 源把频道/系列名当演员入库，头像统一是
/// …/actor/gossip/… 占位图、cate_id 就是系列名本身
/// （云端蜜战/孕馨阁…）；同源真人 cate_id 是 mdq_ 前缀
/// （婉儿/倾城/白露），不在此列。yyk-v6 实测命中 322
/// 行、无同名真人碰撞。数据层新版同步清理这批行，App
/// 侧先过滤，老库也不再把系列名摆成演员。
String actressGossipDirtyRowSql(String alias) =>
    "($alias.avatar LIKE '%/actor/gossip/%' "
    "AND substr($alias.cate_id, 1, 4) <> 'mdq_')";

/// 按名字排 gossip 脏名（名单/计数/胶囊共用）：名字集合
/// 一次物化，与分类筛人同一套集合先行口径。调用方须先
/// 确认 actresses 有 avatar 列（无列的库不拼）。
String actressGossipDirtyNameExclusion(String nameExpr) =>
    '$nameExpr NOT IN (SELECT name FROM actresses '
    "WHERE avatar LIKE '%/actor/gossip/%' "
    "AND substr(cate_id, 1, 4) <> 'mdq_' AND name IS NOT NULL)";

/// 汇总不收的通用脏名（上传者/频道/系列名冒充演员）：
/// 开库自愈与导入重建共用同一份。素人不在此列（见上）。
const actressRollupDirtyNames = <String>[
  '分享者',
  '未知',
  '佚名',
  '无名',
  '其他',
  '国产',
  '日本',
  '台湾',
  '韩国',
  '香港',
];

/// 有播放链接才显示的可见作品谓词（汇总表/导入重建共用，
/// 与 actress_database 的 actressHasPlayLinkSql +
/// actressWorkExclusionSql 同口径）：video_play_urls 任一行
/// 非空（磁力行也算），完整库另认 m3u8_url/vod_play_url
/// 列；type_name 硬线排除与详情一致。按实际表/列拼，缺表
/// 缺列不引用。
String actressVisibleWorkSql({
  String alias = 'v',
  required bool hasPlayUrlsTable,
  required Set<String> videoColumns,
}) {
  final parts = <String>[
    if (hasPlayUrlsTable)
      'EXISTS (SELECT 1 FROM video_play_urls pu '
          'WHERE pu.vod_id = $alias.vod_id '
          "AND TRIM(COALESCE(pu.play_url, '')) <> '')",
    if (videoColumns.contains('m3u8_url'))
      "TRIM(COALESCE($alias.m3u8_url, '')) <> ''",
    if (videoColumns.contains('vod_play_url'))
      "TRIM(COALESCE($alias.vod_play_url, '')) <> ''",
  ];
  final playable = parts.isEmpty ? '1=0' : '(${parts.join(' OR ')})';
  if (!videoColumns.contains('type_name')) return playable;
  return "($playable AND ($alias.type_name IS NULL "
      "OR $alias.type_name NOT IN ('少女萝莉')))";
}

/// 已自愈过的文件戳（路径 → 大小|修改毫秒）：同一文件没变
/// 就不再开写连接探一遍。进程内缓存，换库文件戳必变。
final _fastPathStampByPath = <String, String>{};

/// 正在自愈的单飞表（同路径并发开库只跑一份）。
final _fastPathInFlight = <String, Future<bool>>{};

String _fileStamp(File file) {
  try {
    final stat = file.statSync();
    return '${stat.size}|${stat.modified.millisecondsSinceEpoch}';
  } catch (_) {
    return '';
  }
}

/// 女优名单快路自愈（2026-12-15 女优库加载超时定根）：
/// 在线包/导入包本身不带 actress_rollup 汇总表，壳此前也
/// 从没在激活或开库时建过（ensureVideoDbIndexes 与
/// rebuildRollup 都没有生产调用方），名单每次都走回退现算
/// ——对 81 万行 video_actress 做 COUNT(DISTINCT) 全量聚合，
/// 还与总览/轮播/分类等重查询并发抢同一份库，真机冷盘超
/// 过名单 20 秒超时整页报「加载超时」。数据库内容本身没坏
/// （真库实测计数完整），是壳没建快路。
///
/// 本函数在激活后与开库前调用：补齐索引 + 建/刷新汇总表
/// （签名对得上就跳过重建），之后名单查询走汇总表
/// （真库实测 900ms → 4ms）。永不抛错：建不上（只读/磁盘
/// 满/结构不符）回 false，读侧照旧走回退现算，不挡看库。
/// 同路径单飞 + 文件戳缓存，重复开库不重复探。
Future<bool> ensureActressDbFastPaths(String filePath) {
  final file = File(filePath);
  if (!file.existsSync() || file.lengthSync() == 0) {
    return Future.value(false);
  }
  final stamp = _fileStamp(file);
  if (stamp.isNotEmpty && _fastPathStampByPath[filePath] == stamp) {
    return Future.value(true);
  }
  final running = _fastPathInFlight[filePath];
  if (running != null) return running;
  final future = () async {
    Database? db;
    try {
      db = await openDatabase(filePath, singleInstance: false);
      final ok = await ensureActressDbFastPathsOnDb(db);
      if (ok) {
        // 建表改了文件戳：记建完后的戳，下次开库直接跳过。
        _fastPathStampByPath[filePath] = _fileStamp(file);
      }
      return ok;
    } catch (_) {
      return false;
    } finally {
      try {
        await db?.close();
      } catch (_) {}
      _fastPathInFlight.remove(filePath);
    }
  }();
  _fastPathInFlight[filePath] = future;
  return future;
}

/// [ensureActressDbFastPaths] 的核心（连接由调用方给，测试
/// 可注入 FFI 连接）：结构不符（缺 actresses/videos/
/// video_actress 任一）回 false 不写；汇总表签名对得上只
/// 补索引；对不上整表重建（临时表建好再换名，读侧要么见
/// 旧表要么见新表）。重建一条 INSERT…SELECT 完成，不逐行
/// 搬运进 Dart。
Future<bool> ensureActressDbFastPathsOnDb(Database db) async {
  try {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    final names = {for (final row in tables) row['name'].toString()};
    if (!names.contains('actresses') ||
        !names.contains('videos') ||
        !names.contains('video_actress')) {
      return false;
    }
    // 索引先补（2026-12-15 加载慢定根）：此前每进程首次开库
    // 都把十条 CREATE INDEX 盲发一遍——瘦身库缺表/缺列的几条
    // 必失败重演，idx_va_vod 还要在 81 万行上真建一份与主键
    // 前缀完全重复的索引，建索引的写锁把并发的分类列表查询
    // 一起拖住。改成先探现有索引/表列/主键：已有的不发、
    // 表列不存在的不发、主键前缀已覆盖的不建，只补真缺的。
    await _ensureFastPathIndexes(db, names);
    final hasPlayUrls = names.contains('video_play_urls');
    final counts = await db.rawQuery(
      'SELECT (SELECT COUNT(*) FROM actresses) AS a, '
      '(SELECT COUNT(*) FROM video_actress) AS v, '
      '(SELECT COUNT(*) FROM videos) AS w, '
      '${hasPlayUrls ? '(SELECT COUNT(*) FROM video_play_urls)' : '0'} AS p',
    );
    final aCount = (counts.first['a'] as num?)?.toInt() ?? 0;
    final vCount = (counts.first['v'] as num?)?.toInt() ?? 0;
    final wCount = (counts.first['w'] as num?)?.toInt() ?? 0;
    final pCount = (counts.first['p'] as num?)?.toInt() ?? 0;
    final signature =
        '$actressRollupSignatureVersion:$aCount/$vCount/$wCount/$pCount';
    // 汇总表已在就不发建表语句：签名命中路全程零写入，
    // 不与并发读查询抢写锁（加载慢定根同上）。
    if (!names.contains('actress_rollup')) {
      await db.execute(
        'CREATE TABLE IF NOT EXISTS actress_rollup ('
        'name TEXT PRIMARY KEY, '
        'first_rowid INTEGER NOT NULL, '
        "avatar TEXT NOT NULL DEFAULT '', "
        'works INTEGER NOT NULL DEFAULT 0, '
        "sex TEXT NOT NULL DEFAULT '', "
        "last_date TEXT NOT NULL DEFAULT '')",
      );
    }
    if (!names.contains('actress_rollup_meta')) {
      await db.execute(
        'CREATE TABLE IF NOT EXISTS actress_rollup_meta ('
        'key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
    }
    final meta = await db.rawQuery(
      "SELECT value FROM actress_rollup_meta WHERE key = 'signature' "
      'LIMIT 1',
    );
    final current = meta.isEmpty ? '' : (meta.first['value']?.toString() ?? '');
    final rollupRows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM actress_rollup',
    );
    final rollupCount = (rollupRows.first['c'] as num?)?.toInt() ?? 0;
    if (current == signature && rollupCount > 0) {
      await _ensureRollupWorksIndex(db);
      return true;
    }
    // 形态探针：sex 列 / vod_pubdate 列 / actresses 是否
    // WITHOUT ROWID（瘦身库没有 rowid，first_rowid 占位 0，
    // 读侧按名字映射回填人物 id）。
    final actressCols = await db.rawQuery('PRAGMA table_info(actresses)');
    final hasSex = actressCols.any(
      (r) => (r['name']?.toString() ?? '') == 'sex',
    );
    final videoCols = await db.rawQuery('PRAGMA table_info(videos)');
    final videoColNames = {
      for (final r in videoCols) r['name']?.toString() ?? '',
    };
    final hasPubdate = videoColNames.contains('vod_pubdate');
    var withoutRowid = false;
    try {
      final ddlRows = await db.rawQuery(
        "SELECT sql FROM sqlite_master "
        "WHERE type = 'table' AND name = 'actresses'",
      );
      final ddl = ddlRows.isEmpty
          ? ''
          : (ddlRows.first['sql']?.toString() ?? '');
      withoutRowid = ddl.toUpperCase().contains('WITHOUT ROWID');
    } catch (_) {}
    final firstRowid = withoutRowid ? '0' : 'MIN(a.rowid)';
    final sexExpr = hasSex
        ? "CASE WHEN SUM(CASE WHEN a.sex = 'male' THEN 1 ELSE 0 END) > 0 "
              "THEN 'male' ELSE '' END"
        : "''";
    final dateExpr = hasPubdate ? "COALESCE(MAX(v.vod_pubdate), '')" : "''";
    // 作品数与详情同一口径：只连有播放链接的可见作品，
    // COUNT(DISTINCT v.vod_id) 无链接/被排除/关联指向缺失
    // 作品都不数（旧口径 COUNT(DISTINCT va.vod_id) 全数，
    // 列表比详情多出一截无链接作品）。
    final visibleSql = actressVisibleWorkSql(
      hasPlayUrlsTable: hasPlayUrls,
      videoColumns: videoColNames,
    );
    final dateJoin =
        'LEFT JOIN videos v ON v.vod_id = va.vod_id AND $visibleSql ';
    // 重建提速：连接级 PRAGMA（不写成品库属性），汇总表
    // 是可重建缓存，崩了下次自愈重建。
    try {
      await db.execute('PRAGMA synchronous=OFF');
      await db.execute('PRAGMA journal_mode=MEMORY');
      await db.execute('PRAGMA temp_store=MEMORY');
      await db.execute('PRAGMA cache_size=-131072');
    } catch (_) {}
    await db.transaction((txn) async {
      await txn.execute('DROP TABLE IF EXISTS actress_rollup_new');
      await txn.execute(
        'CREATE TABLE actress_rollup_new ('
        'name TEXT PRIMARY KEY, '
        'first_rowid INTEGER NOT NULL, '
        "avatar TEXT NOT NULL DEFAULT '', "
        'works INTEGER NOT NULL DEFAULT 0, '
        "sex TEXT NOT NULL DEFAULT '', "
        "last_date TEXT NOT NULL DEFAULT '')",
      );
      await txn.execute(
        'INSERT INTO actress_rollup_new '
        '(name, first_rowid, avatar, works, sex, last_date) '
        'SELECT a.name, $firstRowid, '
        "COALESCE(MAX(CASE WHEN a.avatar LIKE '%://%/%' "
        "AND a.avatar NOT LIKE '%/' THEN a.avatar END), ''), "
        'COUNT(DISTINCT v.vod_id), '
        '$sexExpr, '
        '$dateExpr '
        'FROM actresses a '
        'LEFT JOIN video_actress va ON va.cate_id = a.cate_id '
        '$dateJoin'
        "WHERE a.name IS NOT NULL AND a.name <> '' "
        // 脏演员过滤（2027-01-02 用户报首页演员列表混入
        // 分类/系列/上传者）：麻豆站「演员」全是上传者/
        // 频道/系列名（1424 个、无性别无头像），通用名
        // 也不是真人——名单汇总不收，作品/分类/标签不
        // 受影响。素人例外收回（同日用户令素人放素人
        // 女友）：汇总里有行，名单侧只在素人女友分类/
        // 搜索/厂商筛时出卡，普通名单不显示。
        "AND a.cate_id NOT LIKE 'madou:%' "
        "AND a.name NOT IN ('${actressRollupDirtyNames.join("','")}') "
        // gossip 频道/系列脏名不进汇总（v7，见签名注释）：
        // 云端蜜战/孕馨阁等不是演员，作品无播放链接全 0 部。
        'AND NOT ${actressGossipDirtyRowSql('a')} '
        'GROUP BY a.name',
      );
      await txn.execute('DROP TABLE IF EXISTS actress_rollup');
      await txn.execute(
        'ALTER TABLE actress_rollup_new RENAME TO actress_rollup',
      );
      await txn.execute(
        'INSERT OR REPLACE INTO actress_rollup_meta (key, value) '
        'VALUES (?, ?)',
        ['signature', signature],
      );
    });
    await _ensureRollupWorksIndex(db);
    return true;
  } catch (_) {
    return false;
  }
}

Future<void> _ensureRollupWorksIndex(Database db) async {
  try {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index' "
      "AND name = 'idx_actress_rollup_works'",
    );
    if (rows.isNotEmpty) return;
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_actress_rollup_works '
      'ON actress_rollup(works DESC, name ASC)',
    );
  } catch (_) {}
}

/// 快路索引规格：索引名、表、依赖列。补之前先探（见
/// [ensureActressDbFastPathsOnDb] 加载慢定根注释）。
const _fastPathIndexSpecs =
    <({String name, String table, List<String> columns})>[
      (name: 'idx_va_vod', table: 'video_actress', columns: ['vod_id']),
      (name: 'idx_va_cate', table: 'video_actress', columns: ['cate_id']),
      (
        name: 'idx_vc_category',
        table: 'video_category',
        columns: ['main_category'],
      ),
      (name: 'idx_vt_tag', table: 'video_tag', columns: ['tag_name']),
      (name: 'idx_actresses_name', table: 'actresses', columns: ['name']),
      (name: 'idx_moyi_v_pubdate', table: 'videos', columns: ['vod_pubdate']),
      (name: 'idx_moyi_vc_vod', table: 'video_category', columns: ['vod_id']),
      (
        name: 'idx_moyi_v_play_from',
        table: 'videos',
        columns: ['vod_play_from'],
      ),
      (name: 'idx_videos_category', table: 'videos', columns: ['category']),
      (
        name: 'idx_actresses_name_cate',
        table: 'actresses',
        columns: ['name', 'cate_id'],
      ),
      // 动态分类胶囊（其他/日本女优/素人女友…）筛人走
      // actress_class.class_name 集合，包内无此索引时每次
      // 点分类全表扫 5 万行再逐行回表（2027-01-02 用户报
      // 其他分类打开很慢）。补 (class_name, cate_id) 复合
      // 索引，分类集合走索引直达。
      (
        name: 'idx_actress_class_name_cate',
        table: 'actress_class',
        columns: ['class_name', 'cate_id'],
      ),
    ];

/// 只补真缺的快路索引：已有同名索引跳过；表/列不存在跳过；
/// 单列索引的列已是该表主键首列时主键本身就是这份索引
/// （瘦身库 video_actress 主键 (vod_id, cate_id)，再建
/// idx_va_vod 是 81 万行纯重复），跳过不建。单条失败跳过，
/// 永不抛错。
Future<void> _ensureFastPathIndexes(Database db, Set<String> tableNames) async {
  try {
    final indexRows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    );
    final existing = {for (final row in indexRows) row['name'].toString()};
    final columnsByTable = <String, Set<String>>{};
    final pkFirstByTable = <String, String>{};
    Future<Set<String>> columnsOf(String table) async {
      final cached = columnsByTable[table];
      if (cached != null) return cached;
      final rows = await db.rawQuery('PRAGMA table_info($table)');
      final columns = <String>{};
      for (final row in rows) {
        final name = row['name']?.toString() ?? '';
        if (name.isEmpty) continue;
        columns.add(name);
        if ((row['pk'] as num?)?.toInt() == 1) {
          pkFirstByTable[table] = name;
        }
      }
      columnsByTable[table] = columns;
      return columns;
    }

    for (final spec in _fastPathIndexSpecs) {
      if (existing.contains(spec.name)) continue;
      if (!tableNames.contains(spec.table)) continue;
      final columns = await columnsOf(spec.table);
      if (!spec.columns.every(columns.contains)) continue;
      if (spec.columns.length == 1 &&
          pkFirstByTable[spec.table] == spec.columns.first) {
        continue;
      }
      try {
        await db.execute(
          'CREATE INDEX IF NOT EXISTS ${spec.name} '
          'ON ${spec.table}(${spec.columns.join(', ')})',
        );
      } catch (_) {}
    }
  } catch (_) {}
}
