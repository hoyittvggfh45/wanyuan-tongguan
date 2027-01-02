import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'actress_adapter_models.dart';
import 'actress_models.dart';

/// 女优库模块进库会话缓存（2026-11-24 进库不重载）。
///
/// 根因：底部导航切走演员库时宿主（通用分支 `_tabBody`、红果首页
/// `switch (_tab)`）直接把 [ActressNvkuPage] 换掉，页实例被释放，
/// 再进就是全新实例、`_boot()` 把收藏/开库/标签/文件夹/封面/分类/
/// 作品第一页全量重查一遍——文件夹计数冷缓存 13–76 秒、封面 26 条
/// 查询 11–14 秒、分类还要走一趟网络，用户进去就要等。
/// 宿主换页是壳的行为，不在本模块改；这里把“已查出来的数据”留在
/// 进程里，第二次进库直接用缓存、不再碰数据库与网络。
///
/// 缓存只覆盖“进库重查”的那几份数据，不碰写路径：
/// - 文件夹/封面/标签：key 含库文件指纹（路径 + mtime + 大小），
///   库文件一变（同步/现爬/镜像写库、用户在外面换了文件）就自然
///   失效、重查；标签切换时 key 里标签变了，旧 key 不影响新查。
/// - 分类：站点分类按站 id 缓存（会话内不变）；本地/主分类按库
///   文件指纹缓存。
/// - 作品第一页：key = 分类 + 搜索词，5 分钟内再进直接用、不取；
///   过期了先上旧页、后台悄悄刷一遍再换新页（不转圈、不清列表）。
/// - 人物名单第一页（2026-11-26 加载优化）：key = 库指纹 + 换库/
///   数据代次 + 筛选全维度（与列表页内第一页缓存同口径）。名单
///   原来只活在列表页 State 里，宿主切区把页换掉就全量重查；进
///   进程级缓存后，切区回来名单先上屏、不转圈。代次/指纹一变
///   key 就不同，旧名单不会串到新库上。
/// - 总数（2026-11-25 读库提速第二阶段）：countFilms /
///   countLibraryFilms 按“库指纹 + 过滤条件”缓存 5 分钟——带类型
///   筛选的总数真库实测约 0.9 秒（无索引）/ 0.06 秒（有新索引），
///   带标签筛选约 0.4–1.1 秒；文件夹每次打开、切分类都重跑，缓存
///   后第二次直接回。5 分钟内播片自动存库会让总数差几条，与作品
///   第一页缓存同一取舍；手动刷新/同步完成调 [clear] 全清。
///
/// 失效（只在“数据真变了”时清，不在每次进库时清）：
/// - 用户主动刷新（下拉刷新、顶栏刷新钮）→ [clear] 全清再查；
/// - 列表页同步/现爬/叠加/镜像完成、手动重读 → 列表页
///   `_clearListCaches` 里调 [clear]，一处清就全覆盖。
/// 文件指纹是 mtime + 大小（schema 指纹不认内容变化，不能用它）。
class NvkuEntryCache {
  NvkuEntryCache._();

  /// 作品第一页缓存有效期：5 分钟内再进直接用、不取网络；
  /// 过期了先上旧页、后台悄悄刷。
  static const worksTtl = Duration(minutes: 5);

  /// 作品第一页最多留 32 个 key（分类 + 搜索词组合），超了
  /// 淘汰最久没用的一个；一页只有 30 条 Drama，内存可忽略。
  /// 8 个不够（2026-12-15 加载慢）：分类行 40 来个胶囊来回
  /// 点，8 页缓存转眼淘汰光，每次切分类都重查转圈。
  static const _maxWorksKeys = 32;

  static final _folders =
      <String, ({List<(String, int)> folders, Map<String, String> covers})>{};
  static final _tags = <String, ({String key, List<(String, int)> values})>{};
  static final _siteCategories =
      <String, ({List<CatalogCategory> items, bool offline})>{};
  static final _localCategories = <String, List<CatalogCategory>>{};
  static final _mainCategories = <String, List<CatalogCategory>>{};
  static final _works = <String, NvkuWorksEntry>{};

  /// 人物名单第一页最多留 8 个 key（筛选组合），超了淘汰最久没用
  /// 的一个；一页 60 人、内存可忽略。
  static const _maxPersonsKeys = 8;
  static final _persons = <String, NvkuPersonsEntry>{};

  /// 总数缓存（2026-11-25 读库提速第二阶段）：key = 库指纹 +
  /// 计数种类 + 过滤条件拼串，值 + 存入时间；5 分钟内算新鲜。
  /// 最多留 32 个 key，超了淘汰最久没用的一个。
  static const _maxCountKeys = 32;
  static final _counts = <String, ({int value, DateTime savedAt})>{};

  /// 库文件指纹（mtime + 大小 + 同名 -wal 文件大小）：文件打不开/
  /// 不存在时回 ''，调用方仍按路径分 key，只是不再靠指纹防内容
  /// 变化。-wal 分量 2026-11-26 补上：当前工作库是回滚日志模式、
  /// 稳态没有 -wal 文件（大小恒 0），防的是将来导入形态改 WAL 时
  /// 只变 -wal、主文件戳不变的漏判。
  static String dbStamp(String dbPath) {
    if (dbPath.isEmpty) return '';
    try {
      final stat = File(dbPath).statSync();
      var walSize = 0;
      try {
        walSize = File('$dbPath-wal').lengthSync();
      } catch (_) {
        // 没有 -wal 文件就是 0。
      }
      return '${stat.modified.millisecondsSinceEpoch}|${stat.size}|$walSize';
    } catch (_) {
      return '';
    }
  }

  static String _foldersKey(
    String stamp, {
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
  }) => '$stamp|$videoTag|$category|$genericTagKey';

  static ({List<(String, int)> folders, Map<String, String> covers})? folders(
    String stamp, {
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
  }) =>
      _folders[_foldersKey(
        stamp,
        videoTag: videoTag,
        category: category,
        genericTagKey: genericTagKey,
      )];

  static void putFolders(
    String stamp, {
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
    required List<(String, int)> folders,
    required Map<String, String> covers,
  }) {
    _folders[_foldersKey(
      stamp,
      videoTag: videoTag,
      category: category,
      genericTagKey: genericTagKey,
    )] = (
      folders: folders,
      covers: covers,
    );
  }

  static String _tagsKey(String stamp, {required bool strict}) =>
      '$stamp|${strict ? 'strict' : 'generic'}';

  static ({String key, List<(String, int)> values})? tags(
    String stamp, {
    required bool strict,
  }) => _tags[_tagsKey(stamp, strict: strict)];

  static void putTags(
    String stamp, {
    required bool strict,
    required ({String key, List<(String, int)> values}) value,
  }) {
    _tags[_tagsKey(stamp, strict: strict)] = value;
  }

  static ({List<CatalogCategory> items, bool offline})? siteCategories(
    String sourceId,
  ) => _siteCategories[sourceId];

  static void putSiteCategories(
    String sourceId,
    List<CatalogCategory> items, {
    required bool offline,
  }) {
    _siteCategories[sourceId] = (items: items, offline: offline);
  }

  static List<CatalogCategory>? localCategories(String stamp) =>
      _localCategories[stamp];

  static void putLocalCategories(String stamp, List<CatalogCategory> items) {
    _localCategories[stamp] = items;
    // 分类清单落盘（2026-12-15 加载慢定根）：本地清单里含
    // 厂牌聚合——对 81 万行 videos 全表 GROUP BY 番号前缀，
    // 真库桌面实测 270–445ms、真机冷盘数秒，每次冷启进库
    // 都重跑且挡着分类胶囊与映射。按库指纹落盘后，冷启
    // 直接命中，换库指纹变自然失效。
    if (stamp.isNotEmpty) _scheduleDiskSave();
  }

  static List<CatalogCategory>? mainCategories(String stamp) =>
      _mainCategories[stamp];

  static void putMainCategories(String stamp, List<CatalogCategory> items) {
    _mainCategories[stamp] = items;
    if (stamp.isNotEmpty) _scheduleDiskSave();
  }

  static String _worksKey(String category, String query, String scope) =>
      '$scope|$category|$query';

  /// 作品第一页缓存（2026-11-30 列表缓存令改版）：落盘持
  /// 久化、打开先出缓存不自动重拉——命中即回（不再有 5
  /// 分钟过期后台刷新），失效只靠 key 里的 scope（库指纹
  /// ＋挂载集合戳：导入新库/挂载增删自然换 key）与用户手
  /// 动刷新（[invalidateWorks]）。未命中回 null。
  static NvkuWorksEntry? worksFirstPage(
    String category,
    String query, {
    String scope = '',
  }) => _works[_worksKey(category, query, scope)];

  static void putWorksFirstPage(
    String category,
    String query, {
    required List<Drama> rows,
    required bool hasMore,
    String scope = '',
    int tailStage = 0,
    int tailPage = 1,
    bool tailDone = false,
    bool primaryDone = false,
    List<String> shownCodes = const [],
  }) {
    final key = _worksKey(category, query, scope);
    _works.remove(key);
    while (_works.length >= _maxWorksKeys) {
      _works.remove(_works.keys.first);
    }
    _works[key] = NvkuWorksEntry(
      rows: rows,
      hasMore: hasMore,
      savedAt: DateTime.now(),
      tailStage: tailStage,
      tailPage: tailPage,
      tailDone: tailDone,
      primaryDone: primaryDone,
      shownCodes: shownCodes,
    );
    _scheduleDiskSave();
  }

  /// 手动刷新：清掉某个作品列表的缓存（内存＋落盘）。
  static void invalidateWorks(
    String category,
    String query, {
    String scope = '',
  }) {
    _works.remove(_worksKey(category, query, scope));
    _scheduleDiskSave();
  }

  /// 人物名单第一页缓存：key 由调用方拼（库指纹 + 换库/数据代次
  /// + 筛选全维度）。未命中回 null。名单没有 TTL：key 里的指纹与
  /// 代次就是失效口径，库没变就一直有效（与作品第一页的 5 分钟
  /// 口径不同——名单页有代次链盯着，见列表页 _onTaskControllerChanged）。
  static NvkuPersonsEntry? personsFirstPage(String key) => _persons[key];

  static void putPersonsFirstPage(
    String key, {
    required List<ActressPerson> persons,
    required bool hasMore,
    required int rawOffset,
  }) {
    // 空第一页不存（2027-01-02 素人女友「暂无人物」定
    // 根）：名单缓存无 TTL 还落盘，瞬时空结果存下来就
    // 长存成空名单。空页不存、下次切回来重查。
    if (persons.isEmpty) return;
    _persons.remove(key);
    while (_persons.length >= _maxPersonsKeys) {
      _persons.remove(_persons.keys.first);
    }
    _persons[key] = NvkuPersonsEntry(
      persons: persons,
      hasMore: hasMore,
      rawOffset: rawOffset,
      savedAt: DateTime.now(),
    );
    _scheduleDiskSave();
  }

  /// 总数缓存：命中且 5 分钟内回值；未命中或过期回 null（过期
  /// 的顺手清掉）。[kind] 是计数种类（`countFilms` /
  /// `countLibraryFilms`），[filters] 是调用方拼好的过滤条件串。
  static int? count(String stamp, String kind, String filters) {
    final key = '$stamp|$kind|$filters';
    final entry = _counts[key];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.savedAt) < worksTtl) {
      return entry.value;
    }
    _counts.remove(key);
    return null;
  }

  static void putCount(String stamp, String kind, String filters, int value) {
    final key = '$stamp|$kind|$filters';
    _counts.remove(key);
    while (_counts.length >= _maxCountKeys) {
      _counts.remove(_counts.keys.first);
    }
    _counts[key] = (value: value, savedAt: DateTime.now());
  }

  /// 只清作品第一页：MissAV 映射实质变化时调——旧映射下
  /// 缓的第一页（可能只有在线尾段、甚至是空页）不许再被
  /// 端出来冒充新映射的结果。名单与分类缓存不动。
  static void clearWorks() {
    _works.clear();
    _scheduleDiskSave();
  }

  /// 只清名单第一页：同 [clearWorks] 的理由，名单页映射
  /// 实质变化时调（映射没就绪时缓存的空名单不许长存）。
  static void clearPersons() {
    _persons.clear();
    _scheduleDiskSave();
  }

  /// 手动刷新 / 库内容变了时全清，下次进库重查。
  /// 只清缓存，不碰数据库连接与页面状态。落盘份一并清
  /// （2026-11-30 列表缓存令：落盘后 clear 必须连盘清，
  /// 否则下次冷启又把旧名单端回来）。
  static void clear() {
    _scheduleDiskSave();
    _folders.clear();
    _tags.clear();
    _siteCategories.clear();
    _localCategories.clear();
    _mainCategories.clear();
    _works.clear();
    _persons.clear();
    _counts.clear();
  }

  /// 测试用：清掉会话缓存，免得一个测试的缓存漏到下一个。
  @visibleForTesting
  static void clearForTest() => clear();

  // —— 落盘层（2026-11-30 列表缓存令）——
  // 作品第一页与名单第一页落盘到应用支持目录的单个 JSON
  // 文件：进程重启/宿主换页都不丢。目录解析可注入（测试
  // 注临时目录）；真机走 path_provider 的支持目录——注
  // 意：widget 测试假时钟区里 path_provider 通道会挂起，
  // 页面侧只在真实运行路径上调 [ensureDiskLoaded]，测试
  // 走内存层不受影响。

  /// 落盘目录解析（测试注入点）。
  static Future<Directory> Function()? directoryResolver;

  static bool _diskLoaded = false;
  static Future<void>? _diskLoading;
  static bool _diskSaveQueued = false;

  static Future<Directory> _diskDirectory() {
    final resolver = directoryResolver;
    if (resolver != null) return resolver();
    return getApplicationSupportDirectory();
  }

  static Future<File> _diskFile() async {
    final dir = await _diskDirectory();
    return File(p.join(dir.path, 'nvku_entry_cache.json'));
  }

  /// 冷启后第一次读缓存前调：把落盘份读进内存（已有内存
  /// 项不覆盖）。读不到/坏了当没缓存，不抛。
  static Future<void> ensureDiskLoaded() {
    if (_diskLoaded) return Future<void>.value();
    return _diskLoading ??= () async {
      try {
        final file = await _diskFile();
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          // 覆盖装自愈：旧版落盘缓存整份作废。
          if (decoded is Map<String, dynamic> &&
              (decoded['v'] as num? ?? 0) >= 2) {
            final works = decoded['works'];
            if (works is Map<String, dynamic>) {
              for (final entry in works.entries) {
                _works.putIfAbsent(
                  entry.key,
                  () => NvkuWorksEntry.fromJson(
                    (entry.value as Map).cast<String, dynamic>(),
                  ),
                );
              }
            }
            // v3 前名单 worksCount 数全部关联作品（含无播放
            // 链接），与详情不一致，整份作废重查有链接口径。
            final persons = (decoded['v'] as num? ?? 0) >= 3
                ? decoded['persons']
                : null;
            if (persons is Map<String, dynamic>) {
              for (final entry in persons.entries) {
                _persons.putIfAbsent(
                  entry.key,
                  () => NvkuPersonsEntry.fromJson(
                    (entry.value as Map).cast<String, dynamic>(),
                  ),
                );
              }
            }
            // 分类清单落盘份（见 putLocalCategories）：只认
            // 带库指纹的那一份，指纹对不上当前库时调用方按
            // stamp 查不到、自然重查，不会串库。
            void restoreCategories(
              Object? raw,
              Map<String, List<CatalogCategory>> target,
            ) {
              if (raw is! Map) return;
              final stamp = raw['stamp']?.toString() ?? '';
              final items = raw['items'];
              if (stamp.isEmpty || items is! List) return;
              target.putIfAbsent(
                stamp,
                () => [
                  for (final item in items)
                    if (item is List && item.length >= 2)
                      CatalogCategory(item[0].toString(), item[1].toString()),
                ],
              );
            }

            restoreCategories(decoded['localCategories'], _localCategories);
            restoreCategories(decoded['mainCategories'], _mainCategories);
          }
        }
      } catch (_) {
        // 落盘份读不出来就当没缓存：功能不受影响。
      }
      _diskLoaded = true;
      _diskLoading = null;
    }();
  }

  static void _scheduleDiskSave() {
    if (_diskSaveQueued) return;
    _diskSaveQueued = true;
    unawaited(
      Future<void>.microtask(() async {
        _diskSaveQueued = false;
        try {
          final file = await _diskFile();
          Map<String, Object?>? categoriesJson(
            Map<String, List<CatalogCategory>> source,
          ) {
            // 只落最近一份（当前库的），旧指纹的清单不带进盘。
            for (final entry in source.entries.toList().reversed) {
              if (entry.key.isEmpty) continue;
              return {
                'stamp': entry.key,
                'items': [
                  for (final item in entry.value) [item.id, item.name],
                ],
              };
            }
            return null;
          }

          await file.writeAsString(
            jsonEncode({
              'v': 3,
              'works': {
                for (final entry in _works.entries)
                  entry.key: entry.value.toJson(),
              },
              'persons': {
                for (final entry in _persons.entries)
                  entry.key: entry.value.toJson(),
              },
              'localCategories': categoriesJson(_localCategories),
              'mainCategories': categoriesJson(_mainCategories),
            }),
          );
        } catch (_) {
          // 落不下不挡功能：内存份仍有效。
        }
      }),
    );
  }

  /// 测试用：只清内存层、不动落盘份（模拟进程冷启时
  /// 的内存状态，验落盘恢复用）。
  @visibleForTesting
  static void clearForTestMemoryOnly() {
    _folders.clear();
    _tags.clear();
    _siteCategories.clear();
    _localCategories.clear();
    _mainCategories.clear();
    _works.clear();
    _persons.clear();
    _counts.clear();
  }

  /// 测试用：落盘状态复位（换注入目录后重读）。
  @visibleForTesting
  static void resetDiskForTest() {
    _diskLoaded = false;
    _diskLoading = null;
  }
}

/// Drama 落盘编解码（缓存展示用全标量字段；peers 只存一
/// 层，缓存恢复的卡点播走详情页同一条路、不依赖 peers）。
Map<String, Object?> dramaToCacheJson(Drama drama, {bool shallow = false}) {
  return {
    'id': drama.id,
    'source': drama.source,
    'sourceId': drama.sourceId,
    'title': drama.title,
    'description': drama.description,
    'cover': drama.cover,
    'episodes': drama.episodes,
    'category': drama.category,
    'vip': drama.vipStatus,
    'heat': drama.heat,
    'views': drama.views,
    'onlineDate': drama.onlineDate,
    'tags': drama.tags,
    'releaseStatus': drama.releaseStatus,
    'kind': drama.kind,
    'folderId': drama.folderId,
    'sourceLabel': drama.sourceLabel,
    'peers': shallow
        ? const []
        : [
            for (final peer in drama.peers)
              dramaToCacheJson(peer, shallow: true),
          ],
  };
}

Drama dramaFromCacheJson(Map<String, dynamic> json) {
  return Drama(
    id: json['id']?.toString() ?? '',
    source: json['source']?.toString() ?? '',
    sourceId: json['sourceId']?.toString() ?? '',
    title: json['title']?.toString() ?? '',
    description: json['description']?.toString() ?? '',
    cover: json['cover']?.toString() ?? '',
    episodes: (json['episodes'] as num?)?.toInt() ?? 0,
    category: json['category']?.toString() ?? '',
    vip: json['vip'] as bool?,
    heat: json['heat']?.toString() ?? '',
    views: json['views']?.toString() ?? '',
    onlineDate: json['onlineDate']?.toString() ?? '',
    tags: [
      for (final tag in (json['tags'] as List?) ?? const []) tag.toString(),
    ],
    releaseStatus: json['releaseStatus']?.toString() ?? '',
    kind: json['kind']?.toString() ?? 'video',
    folderId: json['folderId']?.toString() ?? '',
    sourceLabel: json['sourceLabel']?.toString() ?? '',
    peers: [
      for (final peer in (json['peers'] as List?) ?? const [])
        if (peer is Map) dramaFromCacheJson(peer.cast<String, dynamic>()),
    ],
  );
}

/// ActressPerson 落盘编解码（全字段）。
Map<String, Object?> personToCacheJson(ActressPerson person) {
  return {
    'localId': person.localId,
    'displayName': person.displayName,
    'aliases': person.aliases,
    'sex': person.sex,
    'avatarUrl': person.avatarUrl,
    'tags': person.tags,
    'worksCount': person.worksCount,
    'rosterWorks': person.rosterWorks,
    'fromChaoliu': person.fromChaoliu,
    'fromWhos': person.fromWhos,
    'fromMissav': person.fromMissav,
    'chaoliuId': person.chaoliuId,
    'whosSlug': person.whosSlug,
    'missavPath': person.missavPath,
    'missavRank': person.missavRank,
    'recommended': person.recommended,
    'filmsSyncedAt': person.filmsSyncedAt,
    'enrichedAt': person.enrichedAt,
    'rating': person.rating,
    'exactWorks': person.exactWorks,
    'about': person.about,
    'whosRank': person.whosRank,
  };
}

ActressPerson personFromCacheJson(Map<String, dynamic> json) {
  return ActressPerson(
    localId: (json['localId'] as num?)?.toInt() ?? 0,
    displayName: json['displayName']?.toString() ?? '',
    aliases: [
      for (final a in (json['aliases'] as List?) ?? const []) a.toString(),
    ],
    sex: json['sex']?.toString() ?? '',
    avatarUrl: json['avatarUrl']?.toString() ?? '',
    tags: [for (final t in (json['tags'] as List?) ?? const []) t.toString()],
    worksCount: (json['worksCount'] as num?)?.toInt() ?? 0,
    rosterWorks: (json['rosterWorks'] as num?)?.toInt() ?? 0,
    fromChaoliu: json['fromChaoliu'] == true,
    fromWhos: json['fromWhos'] == true,
    fromMissav: json['fromMissav'] == true,
    chaoliuId: json['chaoliuId']?.toString() ?? '',
    whosSlug: json['whosSlug']?.toString() ?? '',
    missavPath: json['missavPath']?.toString() ?? '',
    missavRank: (json['missavRank'] as num?)?.toInt(),
    recommended: json['recommended'] == true,
    filmsSyncedAt: (json['filmsSyncedAt'] as num?)?.toInt(),
    enrichedAt: (json['enrichedAt'] as num?)?.toInt(),
    rating: (json['rating'] as num?)?.toDouble(),
    exactWorks: (json['exactWorks'] as num?)?.toInt() ?? 0,
    about: {
      for (final entry in ((json['about'] as Map?) ?? const {}).entries)
        entry.key.toString(): entry.value.toString(),
    },
    whosRank: (json['whosRank'] as num?)?.toInt(),
  );
}

/// 作品第一页缓存项：行 + 有没有下一页 + 存入时间 + 尾段
/// 链状态（2026-11-30 列表缓存令：落盘恢复时连分页状态
/// 一起恢复，打开不重拉已展示部分、往下翻从断点续）。
class NvkuWorksEntry {
  const NvkuWorksEntry({
    required this.rows,
    required this.hasMore,
    required this.savedAt,
    this.tailStage = 0,
    this.tailPage = 1,
    this.tailDone = false,
    this.primaryDone = false,
    this.shownCodes = const [],
  });

  final List<Drama> rows;
  final bool hasMore;
  final DateTime savedAt;
  final int tailStage;
  final int tailPage;
  final bool tailDone;
  final bool primaryDone;
  final List<String> shownCodes;

  /// 旧口径新鲜判定（保留供既有调用/测试）：落盘改版后作
  /// 品缓存不再按 TTL 失效，本判定只剩参考意义。
  bool get isFresh =>
      DateTime.now().difference(savedAt) < NvkuEntryCache.worksTtl;

  Map<String, Object?> toJson() => {
    'rows': [for (final row in rows) dramaToCacheJson(row)],
    'hasMore': hasMore,
    'savedAt': savedAt.toIso8601String(),
    'tailStage': tailStage,
    'tailPage': tailPage,
    'tailDone': tailDone,
    'primaryDone': primaryDone,
    'shownCodes': shownCodes,
  };

  factory NvkuWorksEntry.fromJson(Map<String, dynamic> json) {
    return NvkuWorksEntry(
      rows: [
        for (final row in (json['rows'] as List?) ?? const [])
          if (row is Map) dramaFromCacheJson(row.cast<String, dynamic>()),
      ],
      hasMore: json['hasMore'] == true,
      savedAt:
          DateTime.tryParse(json['savedAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      tailStage: (json['tailStage'] as num?)?.toInt() ?? 0,
      tailPage: (json['tailPage'] as num?)?.toInt() ?? 1,
      tailDone: json['tailDone'] == true,
      primaryDone: json['primaryDone'] == true,
      shownCodes: [
        for (final code in (json['shownCodes'] as List?) ?? const [])
          code.toString(),
      ],
    );
  }
}

/// 人物名单第一页缓存项：第一页人物 + 有没有下一页 + 翻页原始
/// 偏移 + 滚动偏移（页面切走前回写、切回时恢复，与列表页内第一
/// 页缓存同一套字段）。
class NvkuPersonsEntry {
  NvkuPersonsEntry({
    required this.persons,
    required this.hasMore,
    required this.rawOffset,
    required this.savedAt,
  });

  final List<ActressPerson> persons;
  final bool hasMore;
  final int rawOffset;
  final DateTime savedAt;

  /// 滚动偏移：存入时为 0，列表页切走/切筛选前回写。
  double scrollOffset = 0;

  Map<String, Object?> toJson() => {
    'persons': [for (final person in persons) personToCacheJson(person)],
    'hasMore': hasMore,
    'rawOffset': rawOffset,
    'savedAt': savedAt.toIso8601String(),
    'scrollOffset': scrollOffset,
  };

  factory NvkuPersonsEntry.fromJson(Map<String, dynamic> json) {
    final entry = NvkuPersonsEntry(
      persons: [
        for (final row in (json['persons'] as List?) ?? const [])
          if (row is Map) personFromCacheJson(row.cast<String, dynamic>()),
      ],
      hasMore: json['hasMore'] == true,
      rawOffset: (json['rawOffset'] as num?)?.toInt() ?? 0,
      savedAt:
          DateTime.tryParse(json['savedAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
    entry.scrollOffset = (json['scrollOffset'] as num?)?.toDouble() ?? 0;
    return entry;
  }
}
