import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import 'actress_db_kind.dart';
import 'actress_generic_db.dart';
import 'actress_models.dart';
import 'actress_profile_info.dart';
import 'actress_working_db.dart';
import 'video_db_normalize.dart';

/// 还没有导入数据库：女优库只读 .sql 导入落成的内部工作库
/// （2026-11-25 用户令：删本地 .db 读取），文件不存在/为空时开库抛这个错；
/// 调用方（列表页/详情页）接住它显示空态提示
/// 不悄悄造数据。
/// （请导入 .sql 数据库），不回落任何内置库、不建新库、
class ActressNoExternalDbException implements Exception {
  const ActressNoExternalDbException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 重读失败文案：没找到外置库时直说，没有“仍用旧库”（没有旧库可留）；
/// 其它失败（新库打不开）才说留旧库继续用。
String actressReloadErrorText(String error) =>
    error.startsWith('还没有导入数据库') ? error : '数据库重读失败：$error（仍用旧库）';

/// 读库 PRAGMA 组（凡人 2026-11-26 只读化后定版，整搬时按原语义
/// 补回——凡人旧文件 actress_library_db / actress_db_import /
/// actress_db_source / actress_library_version 仍以 onOpen 引用）：
/// query_only 本连接只读兜底、cache_size 16MB 页缓存、mmap 256MB
/// 内存映射、temp_store 进内存（GROUP BY / ORDER BY 的临时排序
/// 不再落盘）。四项只影响本连接，不动 journal_mode、不改同步
/// 级别；设不上也不挡读（个别 PRAGMA 在只读连接上可能被拒绝），
/// 调用方开库处统一调一次即可。
Future<void> applyActressDbReadPragmas(Database db) async {
  try {
    await db.execute('PRAGMA query_only = ON');
    await db.execute('PRAGMA cache_size = -16000');
    await db.execute('PRAGMA mmap_size = 268435456');
    await db.execute('PRAGMA temp_store = MEMORY');
  } catch (_) {
    // 设不上也不挡读。
  }
}

/// 同步断点：每源每阶段一条，记录下次接着跑的位置。
class ActressSyncCheckpoint {
  const ActressSyncCheckpoint({
    required this.source,
    required this.phase,
    this.cursor = '',
    this.total = 0,
    this.finished = false,
    this.error = '',
    this.updatedAt = 0,
  });

  /// 'roster' | 'films' | 'ranking'。
  final String source;
  final String phase;

  /// roster/ranking：下一页页码；films：最后完成的人物 localId。
  final String cursor;
  final int total;
  final bool finished;
  final String error;
  final int updatedAt;
}

/// 全站叠加断点在 sync_state 里的键：source 与 phase 均为 'stacking'，
/// 与三家名册源的检查点分键，互不干扰。
const actressStackingCheckpointSource = 'stacking';
const actressStackingCheckpointPhase = 'stacking';

/// 同步总览：列表页横幅与手动刷新判断用。
class ActressSyncOverview {
  const ActressSyncOverview({
    required this.persons,
    required this.works,
    required this.sources,
    required this.lastUpdatedAt,
    this.personsWithWorks = 0,
  });

  final int persons;
  final int works;

  /// 有入库作品的人数（SELECT COUNT(DISTINCT person_id) FROM
  /// works）：头顶人数只算这个（2026-11-20 用户令：要入库才算），
  /// 只有名册、还没入库作品的人不算；[persons] 仍是名册总人数，
  /// 供同步进度与叠加总量用，不改语义。
  final int personsWithWorks;

  /// 每源：是否三阶段都完成。
  final Map<ActressRosterSourceId, bool> sources;
  final int lastUpdatedAt;

  bool get hasAnything => persons > 0;
  bool get allDone => sources.values.every((done) => done);
}

/// 女优本地库接口：名册 + 作品一次性全量存本地，打开只读本地。
/// sqflite 实现跑真机，内存实现跑测试与预览；两者语义必须一致。
/// [ActressDatabase.updateWorkPlayLinks] 的一条更新：与
/// [ActressDatabase.updateWorkPlayLink] 同字段（人由调用方一次传，
/// 不在每条里重复）。
class WorkPlayLinkUpdate {
  const WorkPlayLinkUpdate({
    required this.site,
    required this.codeKey,
    required this.titleKey,
    this.title = '',
    this.date = '',
    required this.coverSource,
    required this.coverDramaId,
    required this.coverUrl,
  });
  final String site;
  final String codeKey;
  final String titleKey;
  final String title;
  final String date;
  final String coverSource;
  final String coverDramaId;
  final String coverUrl;
}

bool _isRotatingCoverUrl(String url) =>
    isLoadableAvatarUrl(url) ||
    url.startsWith('data:image/') ||
    url.startsWith('proxy://');

/// 素人轮换封面排序（2026-12-21 用户令「素人怎么还没头像」）：
/// who's 图床（v.hersav.me）是壳内实证能出图的封面源，排在
/// 池子前面先轮换；其余图床（sbzy/fpabc 等）手机上常打不开，
/// 排后面、打不开时界面自动跳下一张。池子仍是随机抽的
/// 最多 5000 张，只调轮换顺序、不删任何一张。
List<String> _preferLoadableCoverHosts(List<String> covers) {
  final preferred = <String>[];
  final rest = <String>[];
  for (final url in covers) {
    if (url.contains('://v.hersav.me/')) {
      preferred.add(url);
    } else {
      rest.add(url);
    }
  }
  return [...preferred, ...rest];
}

/// 动态分类筛人条件（按名字集合先行）：挂了该分类的人名集合，
/// 一人多分类/同名多行都只进集合一次，名单按名字归并一张卡。
(String, List<Object?>) actressClassNameCondition(
  String nameExpr,
  String className,
) => (
  '$nameExpr IN (SELECT a9.name FROM actress_class ac9 '
      'JOIN actresses a9 ON a9.cate_id = ac9.cate_id '
      'WHERE ac9.class_name = ? AND a9.name IS NOT NULL)',
  [className],
);

/// 素人桶显隐条件（2027-01-02 用户令素人放素人女友）：
/// 当前筛选不许素人出卡时回排除条件，许时回 null。名单/
/// 计数每个分支都拼这一条，口径见
/// [actressAmateurBucketVisible]。
String? actressAmateurBucketExclusion(
  String nameExpr, {
  String className = '',
  String query = '',
  String maker = '',
}) => actressAmateurBucketVisible(
  className: className,
  query: query,
  maker: maker,
)
    ? null
    : "$nameExpr <> '$actressAmateurBucketName'";

/// 动态分类直查名单 SQL（汇总表缺行兜底，2027-01-02
/// 素人女友「暂无人物」定根）：汇总表是旧库留下的/重建
/// 没成功时，分类里的人不在汇总里、名单整页空，而
/// actress_class 明明挂着人。直查只算该分类的人（素人
/// 女友 327+素人桶，真库实测 0.4 秒级），不走全库现算
/// 回退（81 万行聚合真机超 20 秒超时）。作品数与汇总
/// 同口径：只数有播放链接的可见作品。参数顺序：
/// [actressWorkExclusionArgs]、className、limit、offset。
String actressClassDirectPersonsSql({
  required bool slim,
  required bool hasSex,
  required bool hasPlayUrlsTable,
  required ActressSort sort,

  /// 只留有可播作品的人（素人女友口径，2027-01-02 截图
  /// 全约 0 部定根）：该分类 327 人里 316 人作品全是
  /// avnight 元数据行、库里无任何播放链接，摆出来就是
  /// 一排 0 部点进去没作品。素人女友只留素人桶 + 有可播
  /// 作品的真人，作品数与详情同一有链口径。
  bool onlyPlayablePersons = false,
}) {
  final order = switch (sort) {
    ActressSort.worksDesc => 'works_count DESC, a.name ASC',
    ActressSort.nameAsc => 'a.name ASC',
    ActressSort.recentDesc => slim
        ? 'a.name ASC'
        : 'last_date DESC, a.name ASC',
  };
  return 'SELECT ${slim ? '0' : 'MIN(a.rowid)'} AS id, '
      'a.name AS display_name, a.name AS cate_id, '
      "COALESCE(MAX(CASE WHEN a.avatar LIKE '%://%/%' "
      "AND a.avatar NOT LIKE '%/' THEN a.avatar END), '') "
      'AS avatar_url, '
      'COUNT(DISTINCT v.vod_id) AS works_count, '
      "${hasSex ? "CASE WHEN SUM(CASE WHEN a.sex = 'male' "
                "THEN 1 ELSE 0 END) > 0 THEN 'male' ELSE '' END" : "''"} "
      'AS sex, '
      "${slim ? "''" : "COALESCE(MAX(v.vod_pubdate), '')"} AS last_date "
      'FROM actress_class ac '
      'JOIN actresses a ON a.cate_id = ac.cate_id '
      'LEFT JOIN video_actress va ON va.cate_id = a.cate_id '
      'LEFT JOIN videos v ON v.vod_id = va.vod_id '
      'AND ${actressWorkExclusionSql(slim: slim)} '
      'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: hasPlayUrlsTable)} '
      'WHERE ac.class_name = ? AND a.name IS NOT NULL '
      "AND a.name <> '' "
      // 素人桶只在素人女友分类出卡，与汇总名单同一口径。
      "AND (ac.class_name = '$actressAmateurClassName' "
      "OR a.name <> '$actressAmateurBucketName') "
      // gossip 频道/系列脏名不当演员（云端蜜战/孕馨阁等）。
      'AND NOT ${actressGossipDirtyRowSql('a')} '
      'GROUP BY a.name '
      '${onlyPlayablePersons ? 'HAVING COUNT(DISTINCT v.vod_id) > 0 ' : ''}'
      'ORDER BY $order LIMIT ? OFFSET ?';
}

abstract class ActressDatabase {
  /// 名册人物合并入库：按任一名字变体键命中即合并，否则新建。
  /// 名字含硬线词时返回 null（整人剔除）。
  Future<ActressPerson?> upsertRosterPerson(RosterPerson roster);

  /// 爬虫落库：按归一化名字合并人物（只补空字段、并标签与别名，
  /// 不认领任何名册源身份、不碰来源 id 列）；名字含硬线词返回 null。
  /// 爬到的女优名来自详情“演员：”行；mjv 站的演员记 sex 'female'，
  /// 其他站 sex 未知记空（不臆断）。
  Future<ActressPerson?> upsertCrawledPerson({
    required String name,
    String sex = '',
    List<String> tags = const [],
    String avatarUrl = '',
  });

  Future<ActressPerson?> personById(int localId);

  /// 人物列表：[tag] 是人物自身的标签（名册 tags 列，有码/无码/
  /// 欧美那行）；[videoTag] 是作品标签（video_tag.tag_name）——
  /// 只留有该标签作品的人（2026-11-24 标签筛选）。[category]
  /// 是视频主分类（video_category.main_category）。
  /// [categoryNames]/[categoryBrands] 是 MissAV 框架映射口径
  /// （2026-11-29）：映射到的库主分类名集合 + 厂牌键集合，
  /// 任一非空时按集合条件筛人（见 actressCategorySetCondition），
  /// 与 [tag]/[category] 二选一（调用方不许同时传）。
  Future<List<ActressPerson>> listPersons({
    required ActressSexFilter sex,
    required ActressSort sort,
    required String query,
    required int offset,
    required int limit,
    String tag = '',
    String category = '',
    String videoTag = '',
    List<String> categoryNames = const [],
    List<String> categoryBrands = const [],

    /// 厂商筛选键（见 ActressMaker：已知厂商键 / brand:<前缀> /
    /// cat:<分类名> / numeric 数字番号），空 = 不筛。与性别/
    /// 分类筛选 AND 关系（素人桶名下有一本道作品时，厂商筛
    /// 一本道名单里就有素人）。
    String maker = '',

    /// 动态女优分类名（actress_class.class_name，爱威奶类型
    /// 等）：只留挂了该分类的人，一人多分类也只出一张卡
    /// （按名字归并去重）。空 = 不筛；库里没有 actress_class
    /// 表时选了分类回空，不暗地里回未过滤名单。
    String className = '',
  });

  /// 人物总数（与 [listPersons] 同一过滤口径，含 [videoTag]）。
  Future<int> countPersons({
    required ActressSexFilter sex,
    required String query,
    String tag = '',
    String videoTag = '',
    String maker = '',
    String className = '',
  });

  /// 库里动态女优分类清单（actress_class 现读：分类名+去重
  /// 人数，人数倒序）。没有该表的库回空，筛选条就不摆动态
  /// 芯片（旧库不报错）。默认空集，测试替身不用实现。
  Future<List<ActressClassInfo>> actressClasses() async => const [];

  /// 排行榜全量取数（榜内 Dart 侧按综合分排，读本地不联网）。
  Future<List<ActressPerson>> allPersonsForRanking({
    required ActressSexFilter sex,
  });

  /// 记录 MissAV 排行名次：只保留最好（最小）名次。
  Future<void> setMissavRank(int personId, int rank);

  /// 记录 whos 日榜名次：只保留最好（最小）名次；与 MissAV 列
  /// 互不覆盖（名气分主链 MissAV、后备 whos）。
  Future<void> setWhosRank(int personId, int rank);

  /// 写入 whos 人物页简介：与已有键值合并，已有键优先；含硬线词
  /// 的键或值整条丢弃（不写该键），不影响其它键。
  Future<void> setPersonAbout(int personId, Map<String, String> about);

  Future<List<ActressWork>> worksForPerson(
    int personId, {
    required int offset,
    required int limit,

    /// 只取该分类的作品：null/空 = 全部（头顶总数与旧调用同一口径）。
    String? category,

    /// 只取带该作品标签的作品：null/空 = 全部（2026-11-24 标签筛选）。
    /// 与 [category] 是 AND 关系。
    String? videoTag,

    /// 只取分类名含该关键词的作品（2026-12-22 用户令有码/
    /// 无码作品拆分）：「有码」命中日本有码/有码中文字幕等
    /// 复合分类，「无码」同理；null/空 = 全部。与 [category]
    /// 精确分类是 AND 关系，详情页两档互斥使用。
    String? categoryKeyword,
  });

  Future<int> countWorks(
    int personId, {
    String? category,
    String? videoTag,
    String? categoryKeyword,
  });

  /// 随机抽该人物作品封面（素人头像轮换用，2026-12-21 用户令
  /// 「素人头像随机从素人作品里随机5000个视频列表封面轮换
  /// 显示」）：只取有播放链接、未被排除且封面地址可加载的
  /// 作品，同址去重，最多 [limit] 张。默认空集，测试替身与
  /// 不支持的库不用实现；真实库与内存库各自实现同一口径。
  Future<List<String>> randomWorkCoverUrlsForPerson(
    int personId, {
    int limit = 5000,
  }) async => const [];

  /// 多库合并去重用：该人名下全部作品的（番号，播放链接）键集合
  ///（键形如 `番号键|有效播放地址`，番号键是归一化后的番号
  ///（normalizeAvCode，跨库同作品才能对上：严格库的 vod_id
  ///是小写 slug、通用库的 code 列可能是大写带连字符），有效地址
  ///口径与播放链一致：m3u8_url 优先、否则 vod_play_url，再过
  ///extractPlayUrl）。
  /// 2026-11-20 合并规则：只有番号与播放链接完全一样才过滤，
  /// 同番号不同地址各留一条。视频库模式才有数据；其它模式回空集
  ///（合并时退回相加口径）。默认实现回空集——测试替身与内存库
  /// 不用实现。
  Future<Set<String>> distinctWorkKeysForName(String name) async =>
      const <String>{};

  /// 全库一级分类（去重计数）：读 video_category.main_category
  /// （导入建的标准库）。默认实现回空集——测试替身
  /// 与内存库不用实现。
  Future<List<(String, int)>> dbCategories() async => const [];

  /// 全库作品标签（去重计数，按作品数倒序）：读
  /// video_tag.tag_name（2026-11-24 标签筛选，底部弹窗的数据
  /// 来源）。
  /// 没有 video_tag 表的库直接抛错，调用方跳过（与 dbCategories
  /// 同一口径）。默认实现回空集——测试替身与内存库不用实现。
  Future<List<(String, int)>> dbTags() async => const [];

  /// 该人物作品里实际存在的分类（只含 category 非空的行），按作品
  /// 数从多到少、同数按名字排；没有分类的作品不产生标签、不丢数据
  /// （它们只在“全部”里显示）。详情页分类筛选的标签来源。
  Future<List<({String name, int count})>> workCategories(int personId);

  /// 作品清单合并入库：按（站，番号键）去重、无番号按（站，标题键）
  /// 去重——同番号两站各留一条，各算一条可播线路；命中硬线词的
  /// 条目跳过；写完刷新人物的 works_count。
  /// [site] 是这批作品的站（名册源名或蜘蛛站 id，如 'chaoliu'/
  /// 'whos'/'missav'）：去重键的一部分；不传时为空（旧调用与旧库
  /// 行同一口径）。[coverSource] 是这批作品封面的来源站（见
  /// [actressRosterCoverSource]）：有封面的新建行按它写
  /// cover_source；不传时默认 'whos'（与旧行为一致）；传空表示
  /// 该源不带可用封面，有封面地址的条目也不认站源、不写封面。
  Future<void> upsertWorks(
    int personId,
    List<RosterFilm> films, {
    String coverSource = 'whos',
    String site = '',
  });

  /// 全站搜索补封面：按（站，番号键）命中则更新封面与标题（同站
  /// 行优先；同站没有时退到该番号任意站的行只补封面，不挪行；
  /// 找到的行没记站（旧库 site 为空）时认领到本次命中站名下，不
  /// 新增第二行），命中不到则按 [insertIfMissing] 决定是否新增
  /// 一条跨站发现的作品行（名字搜索带番号的命中可新增，番号搜索
  /// 只补已有行；新增行的站记 [site]，同番号两站各留一条）。
  /// [site] 是命中来源站 id；不传时为空（旧调用同一口径）。
  Future<void> attachCover({
    required int personId,
    required String codeKey,
    required String titleKey,
    String codeDisplay = '',
    String title = '',
    String date = '',
    required String coverSource,
    required String coverDramaId,
    required String coverUrl,
    bool insertIfMissing = true,
    String site = '',
  });

  /// [updateWorkPlayLinks] 的一条更新：与 [updateWorkPlayLink] 同字
  /// 段（人由调用方一次传，不在每条里重复）。
  /// 数据库镜像“任一不同就更新替换”（2026-11-20 用户令）：按
  /// （人，站，番号键/标题键）找到已有的作品行，把播放链接
  /// （cover_drama_id）与封面（cover_source/cover_url）换成
  /// 新值；标题/日期只在调用方给了非空值时才换；分类不动（与
  /// upsertWorks 的“只补空分类”同一口径）。找到并更新了返回
  /// true，没找到返回 false（调用方随后再按新建行处理）。
  Future<bool> updateWorkPlayLink({
    required int personId,
    required String site,
    required String codeKey,
    required String titleKey,
    String title = '',
    String date = '',
    required String coverSource,
    required String coverDramaId,
    required String coverUrl,
  });

  /// 批量版 [updateWorkPlayLink]：多条更新只开一个事务，按顺序
  /// 返回每条是否改了行。镜像每批几百条逐条调时每条一个事务、
  /// 每次提交都要落盘（约 95ms/条，323798 行要几小时）；批量后
  /// 约 0.9ms/条（2026-11-21 计时复现实测）。
  Future<List<bool>> updateWorkPlayLinks({
    required int personId,
    required List<WorkPlayLinkUpdate> updates,
  });

  /// 某源作品清单待同步的人物（有该源身份、且该源 films 未完成）。
  Future<List<ActressPerson>> personsPendingFilms(ActressRosterSourceId source);

  /// 一次性修复候选人：该源 films 已记完成、但作品行数为 0 的人
  /// （旧版空结果记 ok 的中毒状态），供修复检查点重取一次。
  Future<List<ActressPerson>> personsNeedingFilmsRepair(
    ActressRosterSourceId source,
  );

  /// films 进度：done = 已完成人数，total = 该源身份总人数。
  Future<({int done, int total})> filmsProgress(ActressRosterSourceId source);

  Future<void> markFilmsState(
    int personId,
    ActressRosterSourceId source, {
    required bool ok,
  });

  Future<void> markEnriched(int personId);

  /// 按 localId 升序取人（全站叠加逐人轮询用）：只要 id 大于
  /// [afterId] 的前 [limit] 人，与列表排序无关，断点 cursor 即最后
  /// 一人的 localId。
  Future<List<ActressPerson>> personsAfterId({
    required int afterId,
    required int limit,
  });

  /// 全站叠加断点（独立键，与三家名册源的检查点分开，各记各的）。
  Future<ActressSyncCheckpoint?> stackingCheckpoint();

  Future<void> saveStackingCheckpoint(ActressSyncCheckpoint checkpoint);

  Future<ActressSyncCheckpoint?> checkpoint(
    ActressRosterSourceId source,
    String phase,
  );

  Future<void> saveCheckpoint(ActressSyncCheckpoint checkpoint);

  /// 内置 json 版本戳（sync_state 里 source='actress_json'、
  /// phase='version'，cursor 存合并后的 last_update）：列表页用它
  /// 判断新版 json 到没到——只在新版到达时触发一次同步，
  /// 不自动爬取网站。
  Future<String?> jsonVersionStamp();

  Future<void> saveJsonVersionStamp(String version);

  Future<ActressSyncOverview> overview();

  /// 热换库（2026-11-20 用户令）：比对当前绑定路径下数据库文件的
  /// 大小与修改时间，变了先验新库（能打开、结构对）再关旧连接重开；
  /// 验不过留旧库并回原因，不崩、不丢数据。没变回
  /// (reloaded: false, error: null)。[force] 为 true 时不管指纹
  /// 都重读一次（手动“重新加载数据库”用）。实现落在共用的打开
  /// 路径上（SqfliteActressDatabase），同步/现爬/叠加读库都走
  /// 同一个实例，换库后它们读到的都是新库。
  Future<({bool reloaded, String? error})> reloadIfChanged({
    bool force = false,
  });

  /// 是不是用户视频库（MYTV/db/女优库.db：actresses + videos +
  /// video_actress + video_category）：是时读走视频库 SQL（人用
  /// actresses.rowid），写只走 videos / video_category 合并，
  /// 不碰 persons/works（那两张表这个库里没有）。
  bool get isVideoLibrary;

  /// 视频库模式：把条目按合并规则写进 videos / video_category
  ///（同 vod_id 且播放地址相同跳过；同 vod_id 但地址不同只换
  /// 播放地址；新 vod_id 插 videos + video_category 两行；
  /// 有女优名时按名字精确匹配 actresses.cate_id，找到了才插
  /// video_actress 链接，找不到不插、不新建女优行）。
  /// 普通模式（非视频库）下是空操作——普通库没有 videos 表，
  /// 走 upsertCrawledPerson + upsertWorks 那套。
  /// 安全底线：只 INSERT 新视频行与 UPDATE 播放地址，绝不
  /// DELETE 任何行、不改已有行的标题/日期/分类（播放地址更新
  /// 时标题/封面只在新值非空时才换）。
  Future<void> upsertVideoEntries(List<VideoLibraryEntry> entries);

  /// （2026-11-29 晚用户定版：女优库只认导入版的数据库——
  /// 没导入就是没导入，不再把 MYTV/db 里的外置 .db 绑成女优
  /// 库直读。此前在此处的 openFallbackNote / localFallbackDbPath /
  /// usingLocalFallback / openFallbackBlockedNote 四件兜底接口
  /// 随兜底链一并摘除；外置 .db 改走数据库管理页的「挂载库」
  /// 简易模式（见 mounted_library.dart），与女优库严格分开。）

  /// 当前库的主分类清单（名字 + 作品数，作品数倒序）：分
  /// 类行动态生成用（2026-11-29 用户令：分类按当前实际加
  /// 载的数据库内容显示，换库分类跟着变，不写死分类表）。
  /// 没有库/没有分类表时回空。
  Future<List<({String name, int count})>> mainCategoryFacets() async =>
      const [];

  /// 当前库的厂牌清单（番号前缀小写 + 作品数，作品数倒
  /// 序）：MissAV 框架映射的厂牌输入（与主分类清单并列，
  /// 见 [mainCategoryFacets]）。没有库/没有番号维度时回空。
  Future<List<({String brand, int count})>> brandFacets() async => const [];

  /// 厂商清单（厂商弹窗数据源）：已知厂商（kActressMakers，
  /// 含数字番号档）在前、分类厂商与未知厂牌按作品数倒序在
  /// 后，只出作品数 >0 的；count 是作品数。默认回空——测试
  /// 替身不用实现。
  Future<List<({String key, String label, int count})>> makerFacets() async =>
      const [];

  Future<void> close();
}

String _sourceName(ActressRosterSourceId source) => source.name;

/// 视频库结构判定（纯函数，供测试与 _isVideoLibraryDb 共用）：
/// 表名集合里同时有 actresses、videos、video_actress 三张表即
/// 用户视频库（video_category 是分类表，有没有不影响判定）。
bool isVideoLibrarySchema(Set<String> tableNames) =>
    tableNames.contains('actresses') &&
    tableNames.contains('videos') &&
    tableNames.contains('video_actress');

/// 没有 actresses 表的视频库（2026-11-24 用户报“切换其他数据库
/// 没有显示数据”）：只有 videos + video_actress + video_category
/// 三张表，人物按 video_actress.cate_id（人名）分组现算（见
/// listPersons / countPersons / worksForPerson 的回退），同样认
/// 作视频库，不走通用读法、也不当成空库。
bool isVideoLibrarySchemaWithoutActresses(Set<String> tableNames) =>
    tableNames.contains('videos') &&
    tableNames.contains('video_actress') &&
    tableNames.contains('video_category');

/// 第三行分类里去掉数据库名称分类（2026-11-24 用户令）：外来库把
/// 库名写成了 video_category 的主分类，合并后行 3 会冒出“东瀛丽库
/// 1 / 综合合集”这种库名项。类别名等于任一已知 .db 文件名（去后
/// 缀），或以“<库名>/”开头的，一律不进第三行；真分类（有码/无码/
/// 国产……不在库名集合里）原样保留。库名集合为空时原样返回。
List<(String, int)> filterLibraryNameCategories(
  List<(String, int)> categories,
  Set<String> libraryNames,
) {
  if (libraryNames.isEmpty) return categories;
  return [
    for (final c in categories)
      if (!libraryNames.any(
        (name) => c.$1 == name || c.$1.startsWith('$name/'),
      ))
        c,
  ];
}

String _sourceIdColumn(ActressRosterSourceId source) => switch (source) {
  ActressRosterSourceId.chaoliu => 'chaoliu_id',
  ActressRosterSourceId.whos => 'whos_slug',
  ActressRosterSourceId.missav => 'missav_path',
};

Map<String, Object?> _personToRow(ActressPerson person, int now) => {
  if (person.localId > 0) 'id': person.localId,
  'display_name': person.displayName,
  'aliases': jsonEncode(person.aliases),
  'sex': person.sex,
  'avatar_url': person.avatarUrl,
  'tags': jsonEncode(person.tags),
  'works_count': person.worksCount,
  'roster_works': person.rosterWorks,
  'from_chaoliu': person.fromChaoliu ? 1 : 0,
  'from_whos': person.fromWhos ? 1 : 0,
  'from_missav': person.fromMissav ? 1 : 0,
  'chaoliu_id': person.chaoliuId,
  'whos_slug': person.whosSlug,
  'missav_path': person.missavPath,
  'missav_rank': person.missavRank,
  'recommended': person.recommended ? 1 : 0,
  'films_synced_at': person.filmsSyncedAt,
  'enriched_at': person.enrichedAt,
  'whos_rank': person.whosRank,
  'rating': person.rating,
  'exact_works': person.exactWorks,
  'about': jsonEncode(person.about),
  'updated_at': now,
};

Map<String, String> _decodeAbout(Object? value) {
  if (value is! String || value.isEmpty) return const {};
  try {
    final decoded = jsonDecode(value);
    if (decoded is! Map) return const {};
    final out = <String, String>{};
    decoded.forEach((key, item) {
      if (item != null) out[key.toString()] = item.toString();
    });
    return out;
  } catch (_) {
    return const {};
  }
}

ActressPerson _personFromRow(Map<String, Object?> row) {
  List<String> decodeList(Object? value) {
    if (value is! String || value.isEmpty) return const [];
    final decoded = jsonDecode(value);
    if (decoded is! List) return const [];
    return [for (final item in decoded) item.toString()];
  }

  return ActressPerson(
    localId: (row['id'] as num?)?.toInt() ?? 0,
    displayName: (row['display_name'] as String?) ?? '',
    aliases: decodeList(row['aliases']),
    sex: (row['sex'] as String?) ?? '',
    avatarUrl: (row['avatar_url'] as String?) ?? '',
    tags: decodeList(row['tags']),
    worksCount: (row['works_count'] as num?)?.toInt() ?? 0,
    rosterWorks: (row['roster_works'] as num?)?.toInt() ?? 0,
    fromChaoliu: (row['from_chaoliu'] as num?)?.toInt() == 1,
    fromWhos: (row['from_whos'] as num?)?.toInt() == 1,
    fromMissav: (row['from_missav'] as num?)?.toInt() == 1,
    chaoliuId: (row['chaoliu_id'] as String?) ?? '',
    whosSlug: (row['whos_slug'] as String?) ?? '',
    missavPath: (row['missav_path'] as String?) ?? '',
    missavRank: (row['missav_rank'] as num?)?.toInt(),
    recommended: (row['recommended'] as num?)?.toInt() == 1,
    filmsSyncedAt: (row['films_synced_at'] as num?)?.toInt(),
    enrichedAt: (row['enriched_at'] as num?)?.toInt(),
    whosRank: (row['whos_rank'] as num?)?.toInt(),
    rating: (row['rating'] as num?)?.toDouble(),
    exactWorks: (row['exact_works'] as num?)?.toInt() ?? 0,
    about: _decodeAbout(row['about']),
  );
}

ActressWork _workFromRow(Map<String, Object?> row) => ActressWork(
  id: (row['id'] as num?)?.toInt() ?? 0,
  personId: (row['person_id'] as num?)?.toInt() ?? 0,
  codeKey: (row['code_key'] as String?) ?? '',
  titleKey: (row['title_key'] as String?) ?? '',
  site: (row['site'] as String?) ?? '',
  codeDisplay: (row['code_display'] as String?) ?? '',
  title: (row['title'] as String?) ?? '',
  date: (row['date'] as String?) ?? '',
  coverSource: (row['cover_source'] as String?) ?? '',
  coverDramaId: (row['cover_drama_id'] as String?) ?? '',
  coverUrl: (row['cover_url'] as String?) ?? '',
  fromCrossSite: (row['from_cross_site'] as num?)?.toInt() == 1,
  category: (row['category'] as String?) ?? '',
);

/// 视频库（女优库.db）行 → 人：localId 用 actresses.rowid，人一律
/// sex 'female'；worksCount/rosterWorks/exactWorks 都是 LEFT JOIN
/// video_actress 计出的作品数（要入库才算）。
ActressPerson videoLibraryPersonFromRow(Map<String, Object?> row) {
  final count = (row['works_count'] as num?)?.toInt() ?? 0;
  // cate_id 决定来源身份（作品阶段取流靠 sourceIdFor）：新补的行是
  // 'whos:'/'mjv:'/'missav:' 前缀 + 来源 id；原库 29237 行的
  // cate_id 就是名字本身（无前缀），来源身份为空（她们大多已有
  // 作品，作品阶段不需再取）。
  final cateId = (row['cate_id'] as String?) ?? '';
  var fromChaoliu = false;
  var fromWhos = false;
  var fromMissav = false;
  var chaoliuId = '';
  var whosSlug = '';
  var missavPath = '';
  if (cateId.startsWith('whos:')) {
    fromWhos = true;
    whosSlug = cateId.substring('whos:'.length);
  } else if (cateId.startsWith('mjv:')) {
    fromChaoliu = true;
    chaoliuId = cateId.substring('mjv:'.length);
  } else if (cateId.startsWith('missav:')) {
    fromMissav = true;
    missavPath = cateId.substring('missav:'.length);
  }
  // 2026-11-23 修复（v58 验机：貞松大輔是男优却显示“女”）：
  // 库里 actresses 有 sex 列时按列取值（名册同步写，见
  // upsertRosterPerson）；老库没有该列、或列值为空时性别是未知，
  // 不许再默认成“女”——未知就是未知，界面不显示性别
  // （actressSexLabel 对未知返回空）。
  final sexValue = (row['sex'] as String?)?.trim() ?? '';
  return ActressPerson(
    localId: (row['id'] as num?)?.toInt() ?? 0,
    displayName: (row['display_name'] as String?) ?? '',
    sex: sexValue,
    avatarUrl: (row['avatar_url'] as String?) ?? '',
    worksCount: count,
    rosterWorks: count,
    exactWorks: count,
    fromChaoliu: fromChaoliu,
    fromWhos: fromWhos,
    fromMissav: fromMissav,
    chaoliuId: chaoliuId,
    whosSlug: whosSlug,
    missavPath: missavPath,
    // 资料列（debut_year 等，missav5 合并带入）归一进 about，
    // 头像旁信息行只认真实资料、缺的隐藏。
    about: {...actressProfileAboutFromRow(row), ..._decodeAbout(row['about'])},
  );
}

/// 视频库（女优库.db）行 → 作品：id 用 videos.rowid；vod_id 作
/// codeKey/titleKey/codeDisplay/coverDramaId（播放链路按番号经
/// filmDb 兜底查女优库.db 取直链，不直接用这里的地址）；
/// vod_play_from 作 site 与 coverSource；pic_url 作 coverUrl；
/// category 是 COALESCE(main_category, type_name, '')。
ActressWork videoLibraryWorkFromRow(Map<String, Object?> row, int personId) {
  final code = (row['code_key'] as String?) ?? '';
  return ActressWork(
    id: (row['id'] as num?)?.toInt() ?? 0,
    personId: personId,
    codeKey: code,
    titleKey: code,
    site: (row['site'] as String?) ?? '',
    codeDisplay: code,
    title: (row['title'] as String?) ?? '',
    date: (row['date'] as String?) ?? '',
    coverSource: (row['cover_source'] as String?) ?? '',
    coverDramaId: code,
    coverUrl: (row['cover_url'] as String?) ?? '',
    category: (row['category'] as String?) ?? '',
  );
}

/// sqflite 实现：独立 actress.db，不动 app.db 的版本与表结构。
/// 按视频主分类筛人的名字集合条件（2026-11-27 问题 5）：旧
/// 写法是逐人相关 EXISTS（子查询里按 name 关联 actresses，
/// name 无索引、规划器逐行全表扫 actresses，3 万人 × 3 万行
/// 量级，定版库实测分钟级——手机上首屏超时、页面保留旧名单，
/// 观感就是“点分类没反应、名单不变”）。改成集合先行：从
/// video_category 的 main_category 索引出发一趟算出“名下有
/// 该分类作品的人名集合”，外层 IN 由 SQLite 一次物化，语
/// 义与旧 EXISTS 完全一致（同名多行合并口径不变；旧子查询
/// 里 JOIN videos 不带任何使用列，一并去掉）。
String actressNameInCategorySql(String outerName) =>
    '$outerName IN (SELECT a9.name FROM video_category vc9 '
    'JOIN video_actress va9 ON va9.vod_id = vc9.vod_id '
    'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
    "WHERE COALESCE(vc9.main_category, '') = ?)";

/// 按作品标签筛人的名字集合条件（问题 5，同上口径）。
String actressNameInTagSql(String outerName) =>
    '$outerName IN (SELECT a9.name FROM video_tag vt9 '
    'JOIN video_actress va9 ON va9.vod_id = vt9.vod_id '
    'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
    'WHERE vt9.tag_name = ?)';

/// 分类筛人的条件与参数（与 [actressNameInCategorySql] 配对）：
/// 普通分类照旧——主分类名精确匹配一个占位符；有码/无码两
/// 类按 123AV 的分类关联（2026-11-29 用户令，与影视库
/// _categoryPredicate 同一口径）：作品的分类字段（主分类
/// 或类型名）带「有码」/「无码」标记就算归属，复合主分类
/// （日本有码、素人有码系列…）与类型名是「无码专区」的
/// 作品不再被精确匹配漏掉；两个字段都没标记的不硬塞。
(String, List<Object?>) actressCategoryCondition(
  String outerName,
  String category,
) {
  if (category == '有码' || category == '无码') {
    return (
      '$outerName IN (SELECT a9.name FROM video_category vc9 '
          'JOIN videos v9 ON v9.vod_id = vc9.vod_id '
          'JOIN video_actress va9 ON va9.vod_id = vc9.vod_id '
          'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
          'WHERE vc9.main_category LIKE ? OR v9.type_name LIKE ?)',
      ['%$category%', '%$category%'],
    );
  }
  return (actressNameInCategorySql(outerName), [category]);
}

/// 国产女优筛人条件（2026-12-16 用户令）：名下有分类含「国产」
/// 的作品即归属——库里国产类不止精确「国产」一类，还有国产原创/
/// 国产视频/国产剧情/国产自拍等（lyt12 实查），精确匹配会漏大半，
/// 故与有码/无码同口径按包含关联（主分类或类型名带「国产」）。
(String, List<Object?>) actressDomesticCategoryCondition(String outerName) => (
  '$outerName IN (SELECT a9.name FROM video_category vc9 '
      'JOIN videos v9 ON v9.vod_id = vc9.vod_id '
      'JOIN video_actress va9 ON va9.vod_id = vc9.vod_id '
      'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
      'WHERE vc9.main_category LIKE ? OR v9.type_name LIKE ?)',
  ['%国产%', '%国产%'],
);

/// 按作品分类关键词筛人条件（国产/有码/无码同口径，见
/// [actressDomesticCategoryCondition]）。
(String, List<Object?>) actressKeywordCategoryCondition(
  String outerName,
  String keyword,
) => (
  '$outerName IN (SELECT a9.name FROM video_category vc9 '
      'JOIN videos v9 ON v9.vod_id = vc9.vod_id '
      'JOIN video_actress va9 ON va9.vod_id = vc9.vod_id '
      'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
      'WHERE vc9.main_category LIKE ? OR v9.type_name LIKE ?)',
  ['%$keyword%', '%$keyword%'],
);

/// 伪演员名（不是真人、只是作品归属桶的名字）：「素人」是
/// 库里按题材归出来的合集名；「女子大生」同理是标签/题材桶
/// （2026-12-21 用户截图问「女子大生是名字吗」：yk93 实查
/// 挂 1233 部、avatar 只是裸域名 https://v.hersav.me/，不是
/// 某位女优的名字），「モデル」（模特）同为泛称桶。这类名字
/// 照常出现在分类与名录里（2026-11-29 用户定版：分类里要有
/// 素人、名录不动），只是不许进女优框头像轮播/榜单（没有真
/// 头像），名单卡与详情头像改从名下作品封面轮换显示。
const actressPseudoNames = <String>{'素人', '女子大生', 'モデル'};

/// 硬线排除名单（凡人定版，整搬 graft）：该类型名明确指向未成年
/// 题材，查询层整体不返回（魔蚁侧同口径：1 个类型名、3,115 部；
/// 与凡人 actress_library_db 的 excludedTypeNames 同一份名单，
/// 名单内容不许改）。
const actressExcludedTypeNames = <String>['少女萝莉'];

/// 硬线排除谓词（凡人口径 graft）。完整库按 type_name 排；瘦身
/// 库没有 type_name 列（被排除的那批作品在母库里的主分类是
/// 「有码」这种大类，按分类排会误伤整类）——瘦身格式本身没有
/// 可用的排除尺，谓词置空（此事已在批次报告里单列为数据格式
/// 代价，待主会话裁决，不在本层假装排了）。
String actressWorkExclusionSql({required bool slim, String alias = 'v'}) => slim
    ? '1=1'
    : '($alias.type_name IS NULL OR $alias.type_name NOT IN '
          '(${List.filled(actressExcludedTypeNames.length, '?').join(',')}))';

/// [actressWorkExclusionSql] 的参数（与谓词同进同出）。
List<Object?> actressWorkExclusionArgs({required bool slim}) =>
    slim ? const [] : [...actressExcludedTypeNames];

/// 有播放链接才显示（2026-12-20 用户令「没有播放链接先不要
/// 显示有播放链接才显示出来」）：8k 新合并进库的作品播放链接
/// 还没爬下来时整批挂在女优作品列表里，点开全是暂无可播
/// 线路。作品列表/计数只回带非空播放链接的行
/// （video_play_urls 任一行非空，磁力行也算有链接、详情能
/// 走网盘；完整库另认 m3u8_url/vod_play_url 列），链接爬到
/// 合并进库后自动出现，不删库数据。与查询层
/// ActressLibraryDbFallback._hasPlayLinkSql、片库
/// _hasPlayLinkPredicate 同口径。完整库不保证有播放地址表，
/// 调用方先探表再传 [hasPlayUrlsTable]。
String actressHasPlayLinkSql({
  required bool slim,
  bool hasPlayUrlsTable = true,
  String alias = 'v',
}) {
  final parts = <String>[
    if (hasPlayUrlsTable)
      'EXISTS (SELECT 1 FROM video_play_urls pu '
          'WHERE pu.vod_id = $alias.vod_id '
          "AND TRIM(COALESCE(pu.play_url, '')) <> '')",
    if (!slim) ...[
      "TRIM(COALESCE($alias.m3u8_url, '')) <> ''",
      "TRIM(COALESCE($alias.vod_play_url, '')) <> ''",
    ],
  ];
  return parts.isEmpty ? '1=0' : '(${parts.join(' OR ')})';
}

/// MissAV 框架筛人的集合条件（2026-11-29）：一个 MissAV
/// 分类映射到的库主分类名集合 + 厂牌键集合，名下有任一主
/// 分类作品、或任一厂牌作品（番号 vod_id 以「厂牌-」打头，
/// 与影视库厂牌谓词同一口径）的人即归属，两组之间 OR。
/// 任一组为空就只剩另一组；两组都空回 null（调用方按无
/// 条件处理，不许拼出恒假条件把名单清空）。
(String, List<Object?>)? actressCategorySetCondition(
  String outerName, {
  required List<String> mains,
  required List<String> brands,
}) {
  final branches = <String>[];
  final args = <Object?>[];
  for (final name in mains) {
    final (sql, nameArgs) = actressCategoryCondition(outerName, name);
    branches.add('($sql)');
    args.addAll(nameArgs);
  }
  final cleanBrands = [
    for (final brand in brands)
      if (brand.trim().isNotEmpty) brand.trim().toLowerCase(),
  ];
  if (cleanBrands.isNotEmpty) {
    branches.add(
      '$outerName IN (SELECT a9.name FROM videos v9 '
      'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
      'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
      'WHERE ${List.filled(cleanBrands.length, 'v9.vod_id LIKE ?').join(' OR ')})',
    );
    args.addAll([for (final brand in cleanBrands) '$brand-%']);
  }
  if (branches.isEmpty) return null;
  // 整体加括号：调用方把这条与其它条件 AND 拼接，OR 不括
  // 起来会被 AND 的优先级拆散。
  return ('(${branches.join(' OR ')})', args);
}

/// 同上的 cate_id 口径版（没有 actresses 表的外来库：人物
/// 就是 video_actress.cate_id 本人）：主分类名走
/// video_category 关联（有码/无码同样按关联口径），厂牌走
/// vod_id 前缀。两组都空回 null。
(String, List<Object?>)? actressCateIdSetCondition(
  String cateIdExpr, {
  required List<String> mains,
  required List<String> brands,
}) {
  final branches = <String>[];
  final args = <Object?>[];
  for (final name in mains) {
    if (name == '有码' || name == '无码') {
      branches.add(
        'EXISTS (SELECT 1 FROM video_actress va2 '
        'JOIN videos v2 ON v2.vod_id = va2.vod_id '
        'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
        'WHERE va2.cate_id = $cateIdExpr '
        'AND (vc2.main_category LIKE ? OR v2.type_name LIKE ?))',
      );
      args.addAll(['%$name%', '%$name%']);
    } else {
      branches.add(
        'EXISTS (SELECT 1 FROM video_actress va2 '
        'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
        'WHERE va2.cate_id = $cateIdExpr '
        "AND COALESCE(vc2.main_category, '') = ?)",
      );
      args.add(name);
    }
  }
  for (final brand in brands) {
    final key = brand.trim().toLowerCase();
    if (key.isEmpty) continue;
    branches.add(
      'EXISTS (SELECT 1 FROM video_actress va2 '
      'JOIN videos v2 ON v2.vod_id = va2.vod_id '
      'WHERE va2.cate_id = $cateIdExpr AND v2.vod_id LIKE ?)',
    );
    args.add('$key-%');
  }
  if (branches.isEmpty) return null;
  return ('(${branches.join(' OR ')})', args);
}

/// 瘦身库判定（2026-11-29 新增并行格式）：schema_meta 的
/// format 标记是 'actress_library_slim' 即是；标记表在但没
/// 有 format 行、或根本没有这张表时按结构兜底——videos 有
/// category 列、没有 vod_pubdate 列、且没有 video_category
/// 表，三件同时成立才算（防把别的瘦身形状外来库误判）。
/// 原合并库的 format 是 'actress_library'，判定回 false，
/// 读路一字不变。整搬复核（2026-11-30）：结构兜底再对齐凡人
/// isSlimLibraryDb 口径补一件——videos 还须有 tags 行内列
/// （瘦身格式的标签就存在这一列，缺它不是瘦身库）。
Future<bool> detectSlimLibraryDb(Database db) async {
  try {
    final rows = await db.rawQuery(
      "SELECT value FROM schema_meta WHERE key = 'format' LIMIT 1",
    );
    if (rows.isNotEmpty) {
      return rows.first['value']?.toString() == actressDbSlimLibraryMarker;
    }
  } catch (_) {
    // 没有 schema_meta 表：走结构兜底。
  }
  try {
    final cols = await db.rawQuery('PRAGMA table_info(videos)');
    final names = {for (final r in cols) r['name']?.toString() ?? ''};
    if (!names.contains('category') ||
        !names.contains('tags') ||
        names.contains('vod_pubdate')) {
      return false;
    }
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'video_category'",
    );
    return tables.isEmpty;
  } catch (_) {
    return false;
  }
}

/// 文本稳定哈希（FNV-1a 32 位）：给没有 rowid 的库行造一个
/// 确定性标识（瘦身库作品行 id 用）。只作列表标识/键值，不
/// 作数据正确性依据；与详情页「id==0 表示无稳定 id」的口径
/// 相比，哈希至少保证同一作品恒同一值、同页内互不相同。
int stableTextHash(String text) {
  var hash = 0x811c9dc5;
  for (final unit in text.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
}

/// 瘦身库的行内标签匹配（videos.tags 是 '|' 分隔的标签文本）：
/// 标签名作为完整一段出现才算命中（整串相等、开头段、结尾
/// 段、中间段四种形态），不许子串误中（「巨乳」不许命中
/// 「超巨乳」）。占位符四个，参数用 [slimTagMatchArgs] 配。
String slimTagMatchSql(String tagsColumn) =>
    "($tagsColumn = ? OR $tagsColumn LIKE ? ESCAPE '\\' "
    "OR $tagsColumn LIKE ? ESCAPE '\\' "
    "OR $tagsColumn LIKE ? ESCAPE '\\')";

/// [slimTagMatchSql] 的参数：标签名本身 + 三种带分隔符的形态
/// （LIKE 通配符先转义，标签名里真有 %/_ 也不当通配用）。
List<Object?> slimTagMatchArgs(String tag) {
  final escaped = tag
      .replaceAll('\\', '\\\\')
      .replaceAll('%', '\\%')
      .replaceAll('_', '\\_');
  return [tag, '$escaped|%', '%|$escaped', '%|$escaped|%'];
}

/// 瘦身库版「按主分类筛人」（与 [actressNameInCategorySql]
/// 同形，分类改读 videos.category 行内列，没有 video_category
/// 表可 JOIN）。
String actressSlimNameInCategorySql(String outerName) =>
    '$outerName IN (SELECT a9.name FROM videos v9 '
    'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
    'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
    'WHERE COALESCE(v9.category, \'\') = ?)';

/// 瘦身库版「按作品标签筛人」（与 [actressNameInTagSql] 同
/// 形，标签改读 videos.tags 行内文本）。
String actressSlimNameInTagSql(String outerName) =>
    '$outerName IN (SELECT a9.name FROM videos v9 '
    'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
    'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
    'WHERE ${slimTagMatchSql('v9.tags')})';

/// 瘦身库版分类筛人条件（与 [actressCategoryCondition] 配
/// 对）：有码/无码按分类名带标记关联（瘦身库只有 category
/// 一个分类字段，LIKE 它即可）；普通分类精确匹配 category。
(String, List<Object?>) actressSlimCategoryCondition(
  String outerName,
  String category,
) {
  if (category == '有码' || category == '无码') {
    return (
      '$outerName IN (SELECT a9.name FROM videos v9 '
          'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
          'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
          'WHERE v9.category IN (SELECT DISTINCT category '
          'FROM videos WHERE category LIKE ?))',
      ['%$category%'],
    );
  }
  return (actressSlimNameInCategorySql(outerName), [category]);
}

/// 瘦身库版国产女优筛人条件：瘦身库只有 category 一个分类字段，
/// 含「国产」即归属（国产原创/国产视频/国产剧情等一并算）。
(String, List<Object?>) actressSlimDomesticCategoryCondition(
  String outerName,
) => (
  '$outerName IN (SELECT a9.name FROM videos v9 '
      'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
      'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
      'WHERE v9.category IN (SELECT DISTINCT category '
          'FROM videos WHERE category LIKE ?))',
  ['%国产%'],
);

/// 瘦身库版按作品分类关键词筛人条件（国产/有码/无码同口径）。
(String, List<Object?>) actressSlimKeywordCategoryCondition(
  String outerName,
  String keyword,
) => (
  '$outerName IN (SELECT a9.name FROM videos v9 '
      'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
      'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
      'WHERE v9.category IN (SELECT DISTINCT category '
          'FROM videos WHERE category LIKE ?))',
  ['%$keyword%'],
);

/// 有码/无码作品拆分的分类命中谓词（2026-12-22 用户令）：
/// 对作品行别名 [alias] 判断分类名含关键词——瘦身库读
/// category 行内列，完整库读主分类或类型名（须另 JOIN
/// video_category 别名 vc）。占位符个数与
/// [actressWorkSplitKeywordArgs] 对齐。
String actressWorkSplitKeywordSql({required bool slim, String alias = 'v'}) =>
    slim
    ? "$alias.category IN (SELECT DISTINCT category "
          "FROM videos WHERE category LIKE ?)"
    : "(COALESCE(vc.main_category, '') LIKE ? "
          "OR COALESCE($alias.type_name, '') LIKE ?)";

List<Object?> actressWorkSplitKeywordArgs({
  required bool slim,
  required String keyword,
}) => ['%$keyword%', if (!slim) '%$keyword%'];

/// 厂商归属谓词（2026-12-18 用户令厂商筛选，见 ActressMaker）：
/// 对作品行别名 [alias] 拼三路证据 OR——番号厂牌前缀 GLOB
/// （下划线在 LIKE 里是通配符，必须走 GLOB 的 [-_] 字符集，
/// 否则 pondo_% 会误中 pondoX）、标题带厂商名、分类带厂商
/// 名。数字番号档只认 vod_id 数字开头（6 位日期码与数字+
/// 字母厂牌都在内，日期码分不清厂家不硬塞）。[oldWorks] 是
/// 旧 persons/works 结构（番号在 code_display、分类在
/// category）；完整库分类走 type_name（主分类在
/// video_category 表里、这里不 JOIN，分类厂商在完整库按
/// type_name 包含近似，瘦身库 category 精确）。
(String, List<Object?>) actressMakerWorkPredicate(
  String alias,
  String makerKey, {
  required bool slim,
  bool oldWorks = false,
}) {
  final code = oldWorks ? '$alias.code_display' : '$alias.vod_id';
  final category = (oldWorks || slim) ? '$alias.category' : '$alias.type_name';
  if (makerKey == ActressMaker.numericKey) {
    return ("$code GLOB '[0-9]*'", const []);
  }
  if (makerKey.startsWith('brand:')) {
    final brand = makerKey
        .substring(6)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9-]'), '');
    if (brand.isEmpty) return ('1 = 0', const []);
    return ('LOWER($code) GLOB ?', ['$brand[-_]*']);
  }
  if (makerKey.startsWith('cat:')) {
    final name = makerKey.substring(4);
    if (oldWorks || slim) return ('$category = ?', [name]);
    return ('$category LIKE ?', ['%$name%']);
  }
  final maker = actressMakerOf(makerKey);
  if (maker == null) return ('1 = 0', const []);
  final branches = <String>[];
  final args = <Object?>[];
  for (final prefix in maker.brandPrefixes) {
    branches.add('LOWER($code) GLOB ?');
    args.add('$prefix[-_]*');
  }
  for (final keyword in maker.titleKeywords) {
    branches.add('LOWER($alias.title) LIKE ?');
    args.add('%$keyword%');
  }
  branches.add('$category LIKE ?');
  args.add('%${maker.label}%');
  return ('(${branches.join(' OR ')})', args);
}

/// 按厂商筛人的名字集合条件（与国产/有码同形：集合先行，
/// 外层 IN 一次物化，不逐人相关扫）。
(String, List<Object?>) actressMakerNameCondition(
  String outerName,
  String makerKey, {
  required bool slim,
}) {
  final (pred, predArgs) = actressMakerWorkPredicate(
    'v9',
    makerKey,
    slim: slim,
  );
  return (
    '$outerName IN (SELECT a9.name FROM videos v9 '
        'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
        'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
        'WHERE $pred)',
    predArgs,
  );
}

/// 按厂商筛人的 cate_id 条件（没有 actresses 表的外来库）。
(String, List<Object?>) actressMakerCateIdCondition(
  String cateIdExpr,
  String makerKey, {
  required bool slim,
}) {
  final (pred, predArgs) = actressMakerWorkPredicate(
    'v2',
    makerKey,
    slim: slim,
  );
  return (
    'EXISTS (SELECT 1 FROM video_actress va2 '
        'JOIN videos v2 ON v2.vod_id = va2.vod_id '
        'WHERE va2.cate_id = $cateIdExpr AND $pred)',
    predArgs,
  );
}

/// 瘦身库版 MissAV 框架筛人集合条件（与
/// [actressCategorySetCondition] 同形：主分类名集合走瘦身分
/// 类条件、厂牌键走 vod_id 前缀，两组 OR、整体加括号）。
(String, List<Object?>)? actressSlimCategorySetCondition(
  String outerName, {
  required List<String> mains,
  required List<String> brands,
}) {
  final branches = <String>[];
  final args = <Object?>[];
  for (final name in mains) {
    final (sql, nameArgs) = actressSlimCategoryCondition(outerName, name);
    branches.add('($sql)');
    args.addAll(nameArgs);
  }
  final cleanBrands = [
    for (final brand in brands)
      if (brand.trim().isNotEmpty) brand.trim().toLowerCase(),
  ];
  if (cleanBrands.isNotEmpty) {
    branches.add(
      '$outerName IN (SELECT a9.name FROM videos v9 '
      'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
      'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
      'WHERE ${List.filled(cleanBrands.length, 'v9.vod_id LIKE ?').join(' OR ')})',
    );
    args.addAll([for (final brand in cleanBrands) '$brand-%']);
  }
  if (branches.isEmpty) return null;
  return ('(${branches.join(' OR ')})', args);
}

/// 查询撞上句柄已被关闭的错误（真机字面
/// `DatabaseException(database_closed 10)`）：导入收尾关库、
/// 换库换连接与页面查询并发时，在途查询提交会撞这个错。
/// （凡人基点 graft，整搬批测试处置：移植版数据库丢了这层
/// 关后自愈，基点审计用例盯着它，现补回并接回页面读法。）
bool isActressDbClosedError(Object error) {
  final text = error.toString().toLowerCase();
  return text.contains('database_closed') || text.contains('database closed');
}

/// 关后自愈重试：整段查询撞 database_closed 时原样重跑一
/// 次——重跑时 _open() 自愈（关了重开、换了拿新句柄）；非
/// 关库错误不重试，第二次仍撞关也原样抛，不无限重试。
Future<T> retryOnceOnClosedDb<T>(Future<T> Function() body) async {
  try {
    return await body();
  } catch (e) {
    if (!isActressDbClosedError(e)) rethrow;
    return await body();
  }
}

/// sqflite 实现（火蚁版）：独立 actress.db。
class SqfliteActressDatabase implements ActressDatabase {
  SqfliteActressDatabase._();

  static final SqfliteActressDatabase instance = SqfliteActressDatabase._();

  Database? _db;

  /// 视频库模式（2026-11-25 用户令：只留 .sql 导入）：
  /// 当前打开的是内部工作库（标准视频库结构）时为 true，读走
  /// videos / video_category 合并。由 _openDbAt 按实际打开的
  /// 文件定，close() 时清掉。
  bool _videoLibraryMode = false;

  @override
  bool get isVideoLibrary => _videoLibraryMode;

  /// 正在进行的开库 Future：并发调用共用同一份结果，不轮询自旋
  /// （旧的 10ms 自旋在开库挂起时越转越久，还会留 pending Timer）。
  Future<Database>? _openFuture;

  Future<Database> _open() async {
    final existing = _db;
    if (existing != null && existing.isOpen) return existing;
    // 2026-11-24 掉线修复（自愈）：_db 已被从外面关掉（探库 close
    // 误关共享连接）时，_openFuture 仍是旧的已完成 future，直接
    // await 它会拿回已关闭的连接、此后全掉线还卡死。先把旧连接
    // 与旧 future 都清掉，重新开库。
    if (existing != null && !existing.isOpen) {
      _db = null;
      _openFuture = null;
    }
    var pending = _openFuture;
    if (pending == null) {
      pending = _openNow();
      _openFuture = pending;
    }
    try {
      final db = await pending;
      _db = db;
      return db;
    } catch (_) {
      if (identical(_openFuture, pending)) _openFuture = null;
      rethrow;
    }
  }

  Future<Database> _openNow() async {
    // 开库只认应用私有目录的内部工作库（导入落成的库）。
    // 2026-11-29 晚用户定版：女优库只认导入版的数据库——
    // 没导入就是没导入。此前「没导入才落 MYTV/db 外置 .db
    // 兜底直读」的整条路就此摘除：工作库文件不存在（或空
    // 文件）直接抛“还没有导入数据库”，界面显示空态＋导入
    // 引导，不建新库、不悄悄造数据、更不拿外置另一份库冒
    // 充女优库。外置 .db 改走数据库管理页的「挂载库」简易
    // 模式（mounted_library.dart），与女优库严格分开。
    // 工作库文件在但打不开/结构不对/损坏时如实抛错（提示
    // 重导），口径不变。
    final filePath = await actressWorkingDbPath();
    final workingFile = File(filePath);
    var hasWorkingFile = false;
    try {
      hasWorkingFile = workingFile.existsSync() && workingFile.lengthSync() > 0;
    } catch (_) {
      hasWorkingFile = false;
    }
    if (hasWorkingFile) {
      // 文件在：开得开就用它，开不开如实抛错。
      final db = await _openDbAt(filePath);
      _openedPath = filePath;
      _openedSignature = _signatureOf(workingFile);
      return db;
    }
    throw const ActressNoExternalDbException('还没有导入数据库：请在设置里导入 .sql 数据库');
  }

  /// 读加速安全 PRAGMA（2026-11-25 读库提速第二阶段）：只改本连接
  /// 的缓存/映射行为，不改持久化、不碰同步与日志模式——读写库照
  /// 样安全（红线：同步关断与日志模式改写那两条绝不加，女优库是
  /// 读写库，断电丢数据、坏库的风险扛不起；参考文件敢这么写是
  /// 因为它们的库是只读媒体包）。
  /// - `cache_size = -16384`：约 16MB 页缓存（2026-11-26 加载优化
  ///   由 8MB 提到 16MB：大库聚合/排序的页缓存翻倍，冷查略快）；
  /// - `mmap_size = 268435456`：256MB 内存映射；
  /// - `temp_store = MEMORY`：临时表/排序进内存。
  /// 真库实测（449,068 部）：文件夹聚合 2952→604ms、标签聚合
  /// 697→442ms、最新列表 1451→1004ms。开库处统一设，读连接与
  /// 写连接都可设；单条设不上只影响加速，不影响读。
  static Future<void> applyReadSpeedPragmas(Database db) async {
    for (final pragma in const [
      'PRAGMA cache_size = -16384',
      'PRAGMA mmap_size = 268435456',
      'PRAGMA temp_store = MEMORY',
    ]) {
      try {
        await db.execute(pragma);
      } catch (_) {
        // 单条设不上不影响读，只是不加速。
      }
    }
  }

  /// 只开内部工作库（.sql 导入落成的标准视频库结构）：不存在/
  /// 空文件直接抛“还没有导入数据库”；不是视频库结构（actresses
  /// + videos + video_actress）直接抛错，不开外来库、不跑通用
  /// 映射。只读打开（2026-11-26 加载优化）：同步/现爬/播片自动
  /// 记录都已删除，读链没有任何写库需求，旧的「读写打开好补新
  /// 视频」理由随之失效。索引与汇总表改在 .sql 导入时落库（见
  /// ActressSqlImporter 的收尾落库），开库不再自写——首开零写入、
  /// 不与名单首查抢锁、开库前后文件戳不变。老库（本改动前导入、
  /// 没落索引/汇总表）读侧走现算回退，功能不丢、只是慢；重新
  /// 导入一次即落齐。actresses 没有 sex 列时按无列读（性别未知），
  /// 不再开库补列。
  Future<Database> _openDbAt(String filePath) async {
    final file = File(filePath);
    if (!file.existsSync() || file.lengthSync() == 0) {
      _videoLibraryMode = false;
      throw const ActressNoExternalDbException('还没有导入数据库：请在设置里导入 .sql 数据库');
    }
    if (!await _looksLikeVideoLibraryDb(filePath)) {
      _videoLibraryMode = false;
      throw StateError('不是女优库数据库：请导入 .sql 数据库');
    }
    // 名单快路自愈（汇总表+索引，2026-12-15 加载超时定根）：
    // 在只读主连接打开前用独立写连接建好，首查直接走汇总
    // 表，不再对 81 万行现算回退。已建过的文件戳命中直接
    // 跳过；建不上不挡开库，读侧回退照旧。
    // 但汇总重建（换库/签名升级后）对大库要几十秒，await
    // 死等会把名单首查拖过 20 秒超时（2027-01-02 VR女友
    // 分类名单刷新失败加载超时、列表不切换）：最多等 2 秒，
    // 没建完放后台继续（单飞不重复），先开库用旧汇总/回退
    // 出名单，建完后下次查询自动走新汇总。
    try {
      await ensureActressDbFastPaths(
        filePath,
      ).timeout(const Duration(seconds: 2));
    } catch (_) {
      // 超时/失败都不挡开库，后台自愈照常跑。
    }
    // 主连接 singleInstance: false，不进 sqflite 全局注册表：
    // 这样任何按默认方式同路径开库的代码都拿不到这条共享句柄、
    // 更关不掉它（2026-11-28 database_closed 实证后定的口径：
    // 共享库只许所有者自己关）。连接所有权全程归本单例，进出
    // 只走 _open()/close()。
    final db = await openDatabase(
      filePath,
      readOnly: true,
      singleInstance: false,
    );
    await applyReadSpeedPragmas(db);
    _videoLibraryMode = true;
    try {
      await db.rawQuery('SELECT COUNT(*) FROM sqlite_master');
    } catch (_) {
      _videoLibraryMode = false;
      await db.close();
      rethrow;
    }
    return db;
  }

  /// 视频库里一个人的全部关联键（2026-11-21 注意字段）：这个库的
  /// `actresses.cate_id` 存的是**名字**（如「今村由美」），
  /// `video_actress` 用它关联，不是数字 ID；rowid 才是列表里用的 id。
  ///
  /// 而且同一个人常有两行：`木下ひまり（花沢ひまり）` 与 `木下ひまり`，
  /// 作品劈成两半。所以按 rowid 找到这个人 → 取同名 → 返回**所有**
  /// 同名 cate_id，作品按这批 cate_id 一起取，才不漏。
  Future<List<String>> _videoCateIdsOf(Database db, int personRowId) async {
    final List<Map<String, Object?>> rows;
    if (await _isSlimLibrary(db)) {
      // 瘦身库没有 rowid：personId 是身份映射的编号，先反查
      // 人名再取同名 cate_id（与原口径同义：同名多行一起取）。
      final name = await _slimPersonName(db, personRowId);
      if (name == null) return const [];
      rows = await db.rawQuery('SELECT cate_id FROM actresses WHERE name = ?', [
        name,
      ]);
    } else {
      rows = await db.rawQuery(
        'SELECT cate_id FROM actresses WHERE name = '
        '(SELECT name FROM actresses WHERE rowid = ?)',
        [personRowId],
      );
    }
    return [
      for (final row in rows)
        if ((row['cate_id']?.toString() ?? '').isNotEmpty)
          row['cate_id'].toString(),
    ];
  }

  /// 结构探针缓存（2026-11-26 加载优化）：四个 _has* 探针原来在
  /// 每次 listPersons / countPersons / worksForPerson 里都重查一遍
  /// sqlite_master / PRAGMA，翻页每页重付。改为按连接缓存：某条
  /// 连接第一次探时算出存下，之后同连接直接回；换库换的是新连接
  /// 对象，identical 对不上自动重探；close() 时整表清掉。会话内
  /// 结构不会变（建索引/汇总表已挪到导入时、开库只读），缓存值
  /// 不会过期。
  Database? _probeDb;
  bool? _probeHasRollup;
  bool? _probeHasVideoTag;
  bool? _probeHasPlayUrls;
  bool? _probeHasSex;
  bool? _probeHasAvatar;
  bool? _probeHasActresses;
  bool? _probeSlim;

  void _resetProbes() {
    _probeDb = null;
    _probeHasRollup = null;
    _probeHasVideoTag = null;
    _probeHasPlayUrls = null;
    _probeHasSex = null;
    _probeHasAvatar = null;
    _probeHasActresses = null;
    _probeSlim = null;
    _slimMapDb = null;
    _slimIdByName = null;
    _slimNameById = null;
  }

  /// 当前连接的库是不是瘦身库（探针按连接缓存，口径见
  /// [detectSlimLibraryDb]）。瘦身分支只在它为真时走，原库
  /// 读路一字不变。
  Future<bool> _isSlimLibrary(Database db) async {
    final cached = _probeHit(db, _probeSlim);
    if (cached != null) return cached;
    final result = await detectSlimLibraryDb(db);
    if (identical(_probeDb, db)) _probeSlim = result;
    return result;
  }

  /// 瘦身库人物身份映射：瘦身库的 actresses/videos 都是
  /// WITHOUT ROWID 表，没有 rowid 可作人物 id。改按名字定
  /// id：全库人名去重后按名字排序编号（1 起），同一库内容
  /// 不变时编号稳定；换库换连接时整表重建（_resetProbes 清）。
  /// 只在瘦身分支里用，原库仍走 rowid 口径。
  Database? _slimMapDb;
  Map<String, int>? _slimIdByName;
  Map<int, String>? _slimNameById;

  Future<Map<String, int>> _slimPersonIds(Database db) async {
    if (identical(_slimMapDb, db) && _slimIdByName != null) {
      return _slimIdByName!;
    }
    final rows = await db.rawQuery(
      'SELECT name FROM actresses GROUP BY name ORDER BY name ASC',
    );
    final byName = <String, int>{};
    final byId = <int, String>{};
    var next = 0;
    for (final row in rows) {
      final name = row['name']?.toString() ?? '';
      if (name.isEmpty) continue;
      next++;
      byName[name] = next;
      byId[next] = name;
    }
    _slimMapDb = db;
    _slimIdByName = byName;
    _slimNameById = byId;
    return byName;
  }

  /// 瘦身库人物 id → 人名（身份映射的反查）；查不到回 null。
  Future<String?> _slimPersonName(Database db, int personId) async {
    await _slimPersonIds(db);
    if (!identical(_slimMapDb, db)) return null;
    return _slimNameById?[personId];
  }

  /// 瘦身库人物列表的 id 回填：SQL 行里没有 rowid 可用，查
  /// 询先按名字出行、再按身份映射把 localId 换成编号。名字
  /// 不在映射里（理论上不该发生）时保留原值。
  Future<List<ActressPerson>> _slimRemapPersonIds(
    Database db,
    List<ActressPerson> persons,
  ) async {
    if (persons.isEmpty) return persons;
    final ids = await _slimPersonIds(db);
    return [
      for (final person in persons)
        ids[person.displayName] == null
            ? person
            : person.copyWith(localId: ids[person.displayName]),
    ];
  }

  /// 取探针缓存：连接对得上且该项已算过回缓存值，否则回 null
  /// （调用方去真查）。连接换了先把整组旧值作废再说。
  bool? _probeHit(Database db, bool? value) {
    if (!identical(_probeDb, db)) {
      _resetProbes();
      _probeDb = db;
      return null;
    }
    return value;
  }

  /// 汇总表是否可用（建过且行数正常）。
  Future<bool> _hasVideoRollup(Database db) async {
    final cached = _probeHit(db, _probeHasRollup);
    if (cached != null) return cached;
    var result = false;
    try {
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM actress_rollup',
      );
      result = ((rows.first['c'] as num?)?.toInt() ?? 0) > 0;
      if (result) {
        // v4 前汇总的 works 数全部关联作品（含无播放链接），
        // 与详情 countWorks 不一致；重建没成功（只读等）时
        // 不认旧汇总，名单走回退现算有链接口径。
        final meta = await db.rawQuery(
          "SELECT value FROM actress_rollup_meta WHERE key = 'signature' "
          'LIMIT 1',
        );
        final signature = meta.isEmpty
            ? ''
            : (meta.first['value']?.toString() ?? '');
        result = signature.startsWith('$actressRollupSignatureVersion:');
      }
    } catch (_) {
      result = false;
    }
    if (identical(_probeDb, db)) _probeHasRollup = result;
    return result;
  }

  /// 库里有没有 video_tag 表（2026-11-24 标签筛选）：没有的库
  /// 选了标签筛不出人，调用方直接回空，不抛错。
  Future<bool> _hasVideoTagTable(Database db) async {
    final cached = _probeHit(db, _probeHasVideoTag);
    if (cached != null) return cached;
    var result = false;
    try {
      final rows = await db.rawQuery(
        "SELECT 1 AS x FROM sqlite_master "
        "WHERE type = 'table' AND name = 'video_tag' LIMIT 1",
      );
      result = rows.isNotEmpty;
    } catch (_) {
      result = false;
    }
    if (identical(_probeDb, db)) _probeHasVideoTag = result;
    return result;
  }

  /// 库里有没有 video_play_urls 表（完整库不保证有；有播放
  /// 链接才显示的谓词拼 EXISTS 前先探，见
  /// [actressHasPlayLinkSql]）。
  Future<bool> _hasPlayUrlsTable(Database db) async {
    final cached = _probeHit(db, _probeHasPlayUrls);
    if (cached != null) return cached;
    var result = false;
    try {
      final rows = await db.rawQuery(
        "SELECT 1 AS x FROM sqlite_master "
        "WHERE type = 'table' AND name = 'video_play_urls' LIMIT 1",
      );
      result = rows.isNotEmpty;
    } catch (_) {
      result = false;
    }
    if (identical(_probeDb, db)) _probeHasPlayUrls = result;
    return result;
  }

  /// 库里 actresses 是否有 sex 列（2026-11-22 合并版库才有；老库没有）。
  Future<bool> _hasActressSexColumn(Database db) async {
    final cached = _probeHit(db, _probeHasSex);
    if (cached != null) return cached;
    var result = false;
    try {
      final rows = await db.rawQuery('PRAGMA table_info(actresses)');
      result = rows.any((r) => (r['name']?.toString() ?? '') == 'sex');
    } catch (_) {
      result = false;
    }
    if (identical(_probeDb, db)) _probeHasSex = result;
    return result;
  }

  /// 库里 actresses 是否有 avatar 列（gossip 脏名判据要
  /// 读头像占位图；无列的库不拼脏名条件，不抛错）。
  Future<bool> _hasActressAvatarColumn(Database db) async {
    final cached = _probeHit(db, _probeHasAvatar);
    if (cached != null) return cached;
    var result = false;
    try {
      final rows = await db.rawQuery('PRAGMA table_info(actresses)');
      result = rows.any((r) => (r['name']?.toString() ?? '') == 'avatar');
    } catch (_) {
      result = false;
    }
    if (identical(_probeDb, db)) _probeHasAvatar = result;
    return result;
  }

  /// 库里有没有 actresses 表（2026-11-24 用户报“切换其他数据库
  /// 没有显示数据”）：外来库可能只有 videos + video_actress +
  /// video_category，没有这张表；没它时人物查询走 video_actress
  /// 分组回退（见 listPersons / countPersons），不抛错。
  /// actresses 可选资料列（missav5 起合并带入 debut_year/
  /// measurements/height/birth；老库没有就回空集不查）。
  Future<Set<String>> _actressProfileColumns(Database db) async {
    try {
      final rows = await db.rawQuery('PRAGMA table_info(actresses)');
      final names = {for (final r in rows) r['name']?.toString() ?? ''};
      return names.intersection(const {
        'debut_year',
        'measurements',
        'height',
        'birth',
      });
    } catch (_) {
      return const {};
    }
  }

  Future<bool> _hasActressesTable(Database db) async {
    final cached = _probeHit(db, _probeHasActresses);
    if (cached != null) return cached;
    var result = false;
    try {
      final rows = await db.rawQuery('PRAGMA table_info(actresses)');
      result = rows.isNotEmpty;
    } catch (_) {
      result = false;
    }
    if (identical(_probeDb, db)) _probeHasActresses = result;
    return result;
  }

  Future<bool> _hasActressClassTable(Database db) async {
    try {
      final rows = await db.rawQuery('PRAGMA table_info(actress_class)');
      return rows.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// 动态女优分类清单：actress_class 现读分组，去重人数倒序。
  /// 人数按名单可筛口径数（2027-01-02 多胶囊没数据定根）：
  /// JOIN actresses 按名字去重——胶囊人数必须与点进去的
  /// 名单人数对得上；actress_class 挂了 cate_id 但
  /// actresses 里没这人的分类数出来是 0，芯片层自动隐藏，
  /// 不摆点进去暂无人物的空胶囊。素人桶只算进素人女友。
  @override
  Future<List<ActressClassInfo>> actressClasses() async {
    if (!_videoLibraryMode) return const [];
    try {
      final db = await _open();
      if (!await _hasActressClassTable(db)) return const [];
      // 无 actresses 表的外来库名单按 cate_id 分组，胶囊
      // 照旧按 cate_id 数（那条名单路筛得出）。
      final hasActresses = await _hasActressesTable(db);
      final hasAvatar =
          hasActresses && await _hasActressAvatarColumn(db);
      final rows = await db.rawQuery(
        hasActresses
            ? 'SELECT ac.class_name AS name, '
                  'COUNT(DISTINCT a.name) AS c '
                  'FROM actress_class ac '
                  'JOIN actresses a ON a.cate_id = ac.cate_id '
                  "WHERE a.name IS NOT NULL AND a.name <> '' "
                  "AND (ac.class_name = '$actressAmateurClassName' "
                  "OR a.name <> '$actressAmateurBucketName') "
                  // gossip 系列脏名不算进胶囊人数，与名单同一
                  // 口径（名单已排，胶囊还报 328 就是对不上）。
                  '${hasAvatar ? 'AND NOT ${actressGossipDirtyRowSql('a')} ' : ''}'
                  'GROUP BY ac.class_name ORDER BY c DESC, name ASC'
            : 'SELECT class_name AS name, '
                  'COUNT(DISTINCT cate_id) AS c '
                  'FROM actress_class '
                  'GROUP BY class_name ORDER BY c DESC, name ASC',
      );
      final infos = [
        for (final r in rows)
          if ((r['name']?.toString().trim() ?? '').isNotEmpty)
            ActressClassInfo(
              r['name'].toString().trim(),
              (r['c'] as num?)?.toInt() ?? 0,
            ),
      ];
      // 素人女友胶囊人数按名单口径重数（只留素人桶 + 有
      // 可播作品的真人）：327 人里 316 人作品无播放链接
      // 全 0 部，名单已剔，胶囊还报 328 点进去就对不上。
      // 定向数这一个分类（328 人，EXISTS 首中即停），不
      // 给全部胶囊加可播条件拖慢分类条。
      if (hasActresses &&
          infos.any((i) => i.name == actressAmateurClassName)) {
        final slim = await _isSlimLibrary(db);
        final playable = await db.rawQuery(
          'SELECT COUNT(DISTINCT a.name) AS c '
          'FROM actress_class ac '
          'JOIN actresses a ON a.cate_id = ac.cate_id '
          'WHERE ac.class_name = ? '
          "AND a.name IS NOT NULL AND a.name <> '' "
          '${hasAvatar ? 'AND NOT ${actressGossipDirtyRowSql('a')} ' : ''}'
          'AND EXISTS (SELECT 1 FROM video_actress va9 '
          'JOIN videos v9 ON v9.vod_id = va9.vod_id '
          'AND ${actressWorkExclusionSql(slim: slim, alias: 'v9')} '
          'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db), alias: 'v9')} '
          'WHERE va9.cate_id = a.cate_id)',
          [
            actressAmateurClassName,
            ...actressWorkExclusionArgs(slim: slim),
          ],
        );
        final c = (playable.first['c'] as num?)?.toInt() ?? 0;
        return [
          for (final i in infos)
            if (i.name == actressAmateurClassName)
              ActressClassInfo(i.name, c)
            else
              i,
        ]..sort((a, b) {
            final byCount = b.count.compareTo(a.count);
            return byCount != 0 ? byCount : a.name.compareTo(b.name);
          });
      }
      return infos;
    } catch (_) {
      return const [];
    }
  }

  /// 没有 actresses 表时按 video_actress 的 rowid 反查 cate_id
  ///（人名）：回退人物的 localId 就是该人 video_actress 行里最小
  /// 的 rowid。
  Future<String?> _cateIdOfVideoActressRow(Database db, int rowId) async {
    try {
      final rows = await db.rawQuery(
        'SELECT cate_id FROM video_actress WHERE rowid = ? LIMIT 1',
        [rowId],
      );
      if (rows.isEmpty) return null;
      final name = rows.first['cate_id']?.toString().trim() ?? '';
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// 视频库里一个人名的 cate_id 集合：先按 actresses.rowid 取同名
  /// cate_id；没有 actresses 表的外来库按 rowid 反查 cate_id 再取
  /// 作品（worksForPerson / countWorks / workCategories 共用）。
  Future<List<String>> _videoCateIdsForPerson(Database db, int personId) async {
    final cateIds = await _videoCateIdsOf(db, personId);
    if (cateIds.isNotEmpty) return cateIds;
    final name = await _cateIdOfVideoActressRow(db, personId);
    if (name == null) return const [];
    return [name];
  }

  static String _placeholders(int n) => List.filled(n, '?').join(', ');

  /// 名册性别归一化（潮流实拉名册 s 字段就是 male/female；其它源
  /// 可能给 m/f/男/女）：只认男/女两种确认值，其余一律未知（''），
  /// 绝不猜。
  static String _normalizeRosterSex(String value) {
    final s = value.trim().toLowerCase();
    if (s == 'male' || s == 'm' || s == '男') return 'male';
    if (s == 'female' || s == 'f' || s == '女') return 'female';
    return '';
  }

  /// 排行榜会话缓存（2026-11-25 读库提速第二阶段）：视频库模式
  /// 回退现算 500 人要扫 video_actress 全表 GROUP BY，冷查约
  /// 2.9 秒；切性别、重进页都重跑。按性别缓存 5 分钟（与
  /// NvkuEntryCache.worksTtl 同口径）；库关闭/换库时清掉，写库
  /// 同步后最多 5 分钟旧榜，与作品第一页缓存同一取舍。只盖视频
  /// 库模式，小库 persons 表那路本来就快，不缓存。
  final _rankingCache =
      <ActressSexFilter, ({List<ActressPerson> persons, DateTime savedAt})>{};

  /// 厂商清单会话缓存（2026-12-22 用户截图「搜索索引这样
  /// 了」：搜厂商弹窗一直转圈）：makerFacets 要对 72 万行
  /// 作品表做一趟多厂商聚合，弹窗每开一次、搜索框每敲一
  /// 个字（FutureBuilder 重建）都重跑一遍，永远等不到。
  /// 结果与在途 Future 都缓存（单飞），换库 close() 清掉。
  List<({String key, String label, int count})>? _makerFacetsCache;
  Future<List<({String key, String label, int count})>>? _makerFacetsFuture;

  /// 女优库建库/迁移路径：version 4 + onCreate 建五张表 +
  /// onUpgrade v1→v2、v2→v3、v3→v4。只对女优库结构的文件跑。

  /// 当前打开库的文件指纹（大小 + 修改时间毫秒 + -wal 大小）：
  /// 开库时记一次，热换库比对它，变了才重开。
  String? _openedPath;
  ({int length, int modifiedMs, int walLength})? _openedSignature;

  @override
  Future<List<({String name, int count})>> mainCategoryFacets() async {
    try {
      final db = await _open();
      if (await _isSlimLibrary(db)) {
        // 瘦身库：分类就是 videos.category 行内列，现算分组
        //（没有 video_category 表）。
        final slimRows = await db.rawQuery(
          "SELECT COALESCE(category, '') AS name, COUNT(*) AS c "
          'FROM videos GROUP BY 1 ORDER BY c DESC',
        );
        return [
          for (final row in slimRows)
            (
              name: row['name']?.toString() ?? '',
              count: (row['c'] as num?)?.toInt() ?? 0,
            ),
        ];
      }
      final rows = await db.rawQuery(
        "SELECT COALESCE(main_category, '') AS name, COUNT(*) AS c "
        'FROM video_category GROUP BY 1 ORDER BY c DESC',
      );
      return [
        for (final row in rows)
          (
            name: row['name']?.toString() ?? '',
            count: (row['c'] as num?)?.toInt() ?? 0,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 厂牌清单（与影视库服务的 libraryBrandFacets 同一口
  /// 径：番号前缀分组计数）：名单页 MissAV 映射的厂牌输
  /// 入——只给主分类清单时，厂牌类分类（GANA/FC2…）在名
  /// 单页永远映射不到、筛人必空。瘦身库同样有 vod_id，
  /// 同一口径适用；没有 videos 表的库回空。
  @override
  Future<List<({String brand, int count})>> brandFacets() async {
    try {
      final db = await _open();
      final rows = await db.rawQuery(
        "SELECT SUBSTR(vod_id, 1, INSTR(vod_id, '-') - 1) AS brand, "
        'COUNT(*) AS c FROM videos '
        "WHERE INSTR(vod_id, '-') > 1 "
        'GROUP BY brand ORDER BY c DESC, brand ASC LIMIT 60',
      );
      return [
        for (final row in rows)
          if ((row['brand']?.toString() ?? '').length >= 2)
            (
              brand: row['brand'].toString().toLowerCase(),
              count: (row['c'] as num?)?.toInt() ?? 0,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 厂商清单：已知厂商一趟聚合扫作品表计数（每家一个
  /// SUM(CASE...)，65 万行只扫一遍，不逐家全表扫），分类
  /// 厂商（分类名带传媒/VLOG）与未知厂牌（brandFacets 减
  /// 已知前缀与来源桶前缀 hsck/lsp/magnet/lyt/mdq——那是
  /// 合库来源标记不是厂商）按作品数倒序接在后面。
  @override
  Future<List<({String key, String label, int count})>> makerFacets() {
    final cached = _makerFacetsCache;
    if (cached != null) return Future.value(cached);
    return _makerFacetsFuture ??= _makerFacetsImpl().then((rows) {
      // 空结果不缓存：库还没开好/一时读不到时下次开弹窗重试。
      if (rows.isNotEmpty) _makerFacetsCache = rows;
      _makerFacetsFuture = null;
      return rows;
    });
  }

  Future<List<({String key, String label, int count})>>
  _makerFacetsImpl() async {
    try {
      final db = await _open();
      if (_videoLibraryMode) {
        // 快路（2027-01-02 用户报厂商页一直转圈）：旧法对
        // 113 万行作品逐家 SUM(CASE WHEN 标题 LIKE...)，
        // 19 家十几关键词全表扫，手机上几分钟出不来。改单
        // 趟厂牌前缀分组 + 分类分组（各约 1 秒级），已知厂
        // 商计数在内存按前缀汇总（数字番号=数字开头厂牌+
        // 无横线数字码近似），分类带厂商名取较大者防重复
        // 计。点选筛选仍走完整三路谓词，列表口径不变。
        final brandRows = await db.rawQuery(
          "SELECT LOWER(SUBSTR(vod_id, 1, INSTR(vod_id, '-') - 1)) AS b, "
          'COUNT(*) AS c FROM videos '
          "WHERE INSTR(vod_id, '-') > 1 GROUP BY b",
        );
        final brandCounts = <String, int>{
          for (final row in brandRows)
            (row['b']?.toString() ?? ''): (row['c'] as num?)?.toInt() ?? 0,
        };
        final categoryFacets = await mainCategoryFacets();
        final out = <({String key, String label, int count})>[];
        for (final maker in kActressMakers) {
          int count;
          if (maker.key == ActressMaker.numericKey) {
            count = brandCounts.entries
                .where(
                  (e) =>
                      e.key.isNotEmpty &&
                      e.key.codeUnitAt(0) >= 0x30 &&
                      e.key.codeUnitAt(0) <= 0x39,
                )
                .fold(0, (sum, e) => sum + e.value);
          } else {
            var prefixSum = 0;
            for (final prefix in maker.brandPrefixes) {
              prefixSum += brandCounts[prefix] ?? 0;
            }
            var categorySum = 0;
            for (final facet in categoryFacets) {
              if (facet.name.contains(maker.label)) {
                categorySum += facet.count;
              }
            }
            count = prefixSum > categorySum ? prefixSum : categorySum;
          }
          if (count > 0) {
            out.add((key: maker.key, label: maker.label, count: count));
          }
        }
        final rest = <({String key, String label, int count})>[];
        for (final facet in categoryFacets) {
          final name = facet.name.trim();
          if (facet.count <= 0) continue;
          if (name.contains('传媒') || name.contains('VLOG')) {
            rest.add((key: 'cat:$name', label: name, count: facet.count));
          }
        }
        const sourceBuckets = {'hsck', 'lsp', 'magnet', 'lyt', 'mdq'};
        final knownPrefixes = {
          for (final maker in kActressMakers) ...maker.brandPrefixes,
        };
        final brands = brandCounts.entries
            .where(
              (e) =>
                  e.key.length >= 2 &&
                  e.value > 0 &&
                  !sourceBuckets.contains(e.key) &&
                  !knownPrefixes.contains(e.key),
            )
            .toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        for (final e in brands.take(60)) {
          rest.add((
            key: 'brand:${e.key}',
            label: e.key.toUpperCase(),
            count: e.value,
          ));
        }
        rest.sort((a, b) => b.count.compareTo(a.count));
        return [...out, ...rest];
      }
      final slim = false;
      const table = 'works v';
      final selects = <String>[];
      final args = <Object?>[];
      for (final (i, maker) in kActressMakers.indexed) {
        final (pred, predArgs) = actressMakerWorkPredicate(
          'v',
          maker.key,
          slim: slim,
          oldWorks: true,
        );
        selects.add('SUM(CASE WHEN $pred THEN 1 ELSE 0 END) AS m$i');
        args.addAll(predArgs);
      }
      final rows = await db.rawQuery(
        'SELECT ${selects.join(', ')} FROM $table',
        args,
      );
      final out = <({String key, String label, int count})>[];
      if (rows.isNotEmpty) {
        for (final (i, maker) in kActressMakers.indexed) {
          final count = (rows.first['m$i'] as num?)?.toInt() ?? 0;
          if (count > 0) {
            out.add((key: maker.key, label: maker.label, count: count));
          }
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static ({int length, int modifiedMs, int walLength})? _signatureOf(
    File file,
  ) {
    try {
      final stat = file.statSync();
      // 2026-11-26 加载优化（清单第 11 条）：指纹带上同名 -wal 文件
      // 大小。当前工作库稳态无 -wal（恒 0），防将来导入形态改 WAL
      // 时只变 -wal、主文件戳不变的漏判。
      var walLength = 0;
      try {
        walLength = File('${file.path}-wal').lengthSync();
      } catch (_) {
        // 没有 -wal 文件就是 0。
      }
      return (
        length: stat.size,
        modifiedMs: stat.modified.millisecondsSinceEpoch,
        walLength: walLength,
      );
    } catch (_) {
      return null;
    }
  }

  /// 只读探一下：是不是用户视频库（actresses + videos +
  /// video_actress 三张表同时在）。文件损坏/不是 sqlite 时返回
  /// false（调用方再按外来库直接打开，同样打不开就报错，不静默
  /// 当空库）。只探表，不写文件。
  Future<bool> _looksLikeVideoLibraryDb(String filePath) async {
    // 在线加载换库/快路重建写锁期间探针会撞 locked 或读到
    // 半截文件，一次失败就误报「不是女优库数据库」（2027-01-02
    // 用户截图：正在加载在线数据库同时报加载失败）。重试
    // 3 次间隔 400ms，瞬时冲突自愈；真不是视频库三次都
    // false，照旧抛错不放行。
    for (var attempt = 0; attempt < 3; attempt++) {
      Database? probe;
      try {
        // 探针必须 singleInstance: false 单独开一条：默认同路径在主
        // 连接已开着时（强制重载走候选路就会撞上）拿到的是共享主
        // 连接本身，finally 的 close() 会把在用连接提前关掉，在途
        // 查询随即 database_closed（2026-11-28 真机实证）。
        probe = await openDatabase(
          filePath,
          readOnly: true,
          singleInstance: false,
        );
        if (await _isVideoLibraryDb(probe)) return true;
      } catch (_) {
        // 瞬时锁冲突走重试，不直接判死。
      } finally {
        await probe?.close();
      }
      if (attempt < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
    return false;
  }

  /// 已打开的库是不是用户视频库：sqlite_master 里同时有
  /// actresses、videos、video_actress 三张表即 true（video_category
  /// 是分类表，有没有不影响判定，读分类时 LEFT JOIN 即可）。
  /// 没有 actresses 表、只有 videos + video_actress +
  /// video_category 的外来库同样认（人物按 video_actress.cate_id
  /// 分组现算，见 listPersons 等方法的回退）。
  Future<bool> _isVideoLibraryDb(Database db) async {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final names = {for (final row in tables) row['name'].toString()};
    return isVideoLibrarySchema(names) ||
        isVideoLibrarySchemaWithoutActresses(names);
  }

  static String _shortDbError(Object error) {
    final first = error.toString().split('\n').first.trim();
    return first.length > 120 ? '${first.substring(0, 120)}…' : first;
  }

  @override
  Future<({bool reloaded, String? error})> reloadIfChanged({
    bool force = false,
  }) async {
    // 内部工作库路径固定（应用私有目录，不再重解析 MYTV 绑定）：
    // 导入换了文件、或文件被删，只有看文件指纹才知道。
    final currentPath = await actressWorkingDbPath();
    final file = File(currentPath);
    FileStat? stat;
    try {
      stat = await file.stat();
    } catch (_) {
      stat = null;
    }
    if (stat == null || stat.type == FileSystemEntityType.notFound) {
      // 工作库文件不在（没导入/被删）：连接还开着就不算没
      // 库；没开时试开一次——开库层只认工作库、没文件必然
      // 抛没导入错，落到下面的没导入报错口径。
      final openedNow = _db;
      if (openedNow != null && openedNow.isOpen) {
        return (reloaded: false, error: null);
      }
      try {
        await _open();
        return (reloaded: true, error: null);
      } catch (_) {
        return (reloaded: false, error: '还没有导入数据库：请在设置里导入 .sql 数据库');
      }
    }
    var walLength = 0;
    try {
      walLength = await File('$currentPath-wal').length();
    } catch (_) {
      // 没有 -wal 文件就是 0（与 _signatureOf 同口径）。
    }
    final signature = (
      length: stat.size,
      modifiedMs: stat.modified.millisecondsSinceEpoch,
      walLength: walLength,
    );
    // 在途的开库先等它落定（不然它完成后会把 _db 指回旧文件，
    // 盖掉这次换库）。
    final pending = _openFuture;
    if (pending != null) {
      try {
        await pending.timeout(const Duration(seconds: 15));
      } catch (_) {
        // 开库失败/超时：下面按没开过库走，不死等。
      }
    }
    final opened = _db;
    if (!force &&
        opened != null &&
        opened.isOpen &&
        _openedPath == currentPath &&
        _openedSignature == signature) {
      return (reloaded: false, error: null);
    }
    // 同一文件、只是内容变了（指纹变了）：不重开。（旧注释说
    // 「同步通过当前连接写」——同步已删、主连接已只读，那个理由
    // 不再成立；保留不重开是因为 App 内改库的路径都自带收尾：
    // .sql 导入换库前先关主连接、表格更新与管理页恢复/删除都走
    // force 重读，轮不到这条分支兜底。工作库在应用私有目录，
    // 外部程序换不了这个文件。）只有换了路径或 force 时才重开。
    if (!force &&
        opened != null &&
        opened.isOpen &&
        _openedPath == currentPath) {
      _openedSignature = signature;
      return (reloaded: false, error: null);
    }
    if (opened == null) {
      // 还没开过库：下次 _open 会按当前文件开；手动重载时在这里
      // 开一次就算重载（_openNow 自己记 _openedPath，这里不许
      // 再按工作库路径覆写）。
      if (!force) return (reloaded: false, error: null);
      try {
        await _open();
        return (reloaded: true, error: null);
      } catch (e) {
        return (reloaded: false, error: '数据库打不开：${_shortDbError(e)}');
      }
    }
    // 先在新连接上打开并验结构（旧库还开着）：验不过留旧库。
    Database? candidate;
    try {
      candidate = await _openDbAt(currentPath);
    } catch (e) {
      await candidate?.close();
      return (reloaded: false, error: '新数据库打不开：${_shortDbError(e)}');
    }
    // 验过：换连接（旧连接关掉；_openFuture 指向新库）。
    final old = _db;
    _db = candidate;
    _openFuture = Future.value(candidate);
    _openedPath = currentPath;
    _openedSignature = signature;
    try {
      await old?.close().timeout(const Duration(seconds: 10));
    } catch (_) {}
    return (reloaded: true, error: null);
  }

  @override
  @override
  Future<ActressPerson?> upsertRosterPerson(RosterPerson roster) async {
    final variants = actressNameVariants(roster.name);
    if (variants.isEmpty) return null;
    if (variants.any(actressTextBlocked) ||
        roster.tags.any(actressTextBlocked) ||
        roster.aliases.any(actressTextBlocked) ||
        roster.about.entries.any(
          (entry) =>
              actressTextBlocked(entry.key) || actressTextBlocked(entry.value),
        )) {
      return null;
    }
    final db = await _open();
    if (_videoLibraryMode) {
      // 视频库模式：主名册就是 actresses 表（本地库是主库，不是
      // 兜底）。名册里有、本地没有的人补进本地库；已有的人（按
      // 名字精确匹配）不重复建。2026-11-23 修复：名册是性别的权威
      // （潮流实拉名册 roster_live.json：s 字段 male/female，
      // 貞松大輔 male）——已有的人也按名册补性别（只在名册给了确认
      // 性别、且库里还是空时写，名册没给的不动），新人建行时一起
      // 写性别；sex 列在 .sql 里自带（导入原样落库、开库不再补列），
      // 没有列就跳过不写。作品由作品阶段
      // （personsPendingFilms → upsertWorks）或现爬补。
      final name = variants.first;
      final rosterSex = _normalizeRosterSex(roster.sex);
      final hasSex = await _hasActressSexColumn(db);
      final existing = await db.query(
        'actresses',
        columns: ['rowid'],
        where: 'name = ?',
        whereArgs: [name],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final id = (existing.first['rowid'] as num).toInt();
        if (hasSex && rosterSex.isNotEmpty) {
          try {
            await db.update(
              'actresses',
              {'sex': rosterSex},
              where: 'rowid = ? AND (sex IS NULL OR sex = \'\')',
              whereArgs: [id],
            );
          } catch (_) {
            // 性别写不进去不堵同步（人照样在）。
          }
        }
        return personById(id);
      }
      // 新人：INSERT 一条 actresses 行。cate_id 用来源 id 拼
      //（whos:'whos:'+slug、mjv:'mjv:'+chaoliuId、
      // MissAV:'missav:'+路径）；来源 id 为空时退回 'roster:' +
      // 名字，仍唯一。
      final sourceId = roster.sourceId.trim();
      final cateId = sourceId.isEmpty
          ? 'roster:$name'
          : rosterVideoLibraryCateId(roster.source, sourceId);
      await db.insert('actresses', {
        'cate_id': cateId,
        'name': name,
        'avatar': roster.avatarUrl,
        if (hasSex && rosterSex.isNotEmpty) 'sex': rosterSex,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      final inserted = await db.query(
        'actresses',
        columns: ['rowid'],
        where: 'cate_id = ?',
        whereArgs: [cateId],
        limit: 1,
      );
      if (inserted.isEmpty) return null;
      final id = (inserted.first['rowid'] as num).toInt();
      return personById(id);
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      ActressPerson? existing;
      for (final variant in variants) {
        final rows = await txn.query(
          'person_names',
          columns: ['person_id'],
          where: 'name_key = ?',
          whereArgs: [actressNameKey(variant)],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        final id = (rows.first['person_id'] as num).toInt();
        final personRows = await txn.query(
          'persons',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (personRows.isNotEmpty) {
          existing = _personFromRow(personRows.first);
          break;
        }
      }
      final merged = mergeRosterIntoPerson(existing, roster);
      int personId;
      if (existing == null) {
        personId = await txn.insert('persons', _personToRow(merged, now));
      } else {
        personId = existing.localId;
        await txn.update(
          'persons',
          _personToRow(merged.copyWith(localId: personId), now),
          where: 'id = ?',
          whereArgs: [personId],
        );
      }
      final keys = <String>{
        actressNameKey(merged.displayName),
        for (final alias in merged.aliases) actressNameKey(alias),
        for (final variant in variants) actressNameKey(variant),
      };
      for (final key in keys) {
        if (key.isEmpty) continue;
        await txn.insert('person_names', {
          'name_key': key,
          'person_id': personId,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      final rows = await txn.query(
        'persons',
        where: 'id = ?',
        whereArgs: [personId],
        limit: 1,
      );
      return _personFromRow(rows.first);
    });
  }

  @override
  Future<ActressPerson?> upsertCrawledPerson({
    required String name,
    String sex = '',
    List<String> tags = const [],
    String avatarUrl = '',
  }) async {
    final variants = actressNameVariants(name);
    if (variants.isEmpty) return null;
    if (variants.any(actressTextBlocked) || tags.any(actressTextBlocked)) {
      return null;
    }
    final db = await _open();
    // 视频库没有 persons/person_names 表：不往 actresses 里造人。
    if (_videoLibraryMode) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      ActressPerson? existing;
      for (final variant in variants) {
        final rows = await txn.query(
          'person_names',
          columns: ['person_id'],
          where: 'name_key = ?',
          whereArgs: [actressNameKey(variant)],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        final id = (rows.first['person_id'] as num).toInt();
        final personRows = await txn.query(
          'persons',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (personRows.isNotEmpty) {
          existing = _personFromRow(personRows.first);
          break;
        }
      }
      // 只补空字段、并标签与别名：不认领任何名册源身份（fromX 与
      // 来源 id 列一律不动），名册跑过之后再合也不会被爬虫覆盖。
      ActressPerson merged;
      if (existing == null) {
        merged = ActressPerson(
          displayName: variants.first,
          aliases: variants.skip(1).toList(),
          sex: sex,
          avatarUrl: avatarUrl,
          tags: tags,
        );
      } else {
        final aliasKeys = <String>{
          actressNameKey(existing.displayName),
          for (final alias in existing.aliases) actressNameKey(alias),
        };
        final extra = <String>[];
        for (final variant in variants) {
          if (aliasKeys.add(actressNameKey(variant))) extra.add(variant);
        }
        merged = existing.copyWith(
          aliases: [...existing.aliases, ...extra],
          sex: existing.sex.isNotEmpty ? existing.sex : sex,
          avatarUrl: preferLoadableAvatar(existing.avatarUrl, avatarUrl),
          tags: <String>{...existing.tags, ...tags}.toList(),
        );
      }
      int personId;
      if (existing == null) {
        personId = await txn.insert('persons', _personToRow(merged, now));
      } else {
        personId = existing.localId;
        await txn.update(
          'persons',
          _personToRow(merged.copyWith(localId: personId), now),
          where: 'id = ?',
          whereArgs: [personId],
        );
      }
      final keys = <String>{
        actressNameKey(merged.displayName),
        for (final alias in merged.aliases) actressNameKey(alias),
        for (final variant in variants) actressNameKey(variant),
      };
      for (final key in keys) {
        if (key.isEmpty) continue;
        await txn.insert('person_names', {
          'name_key': key,
          'person_id': personId,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      final rows = await txn.query(
        'persons',
        where: 'id = ?',
        whereArgs: [personId],
        limit: 1,
      );
      return _personFromRow(rows.first);
    });
  }

  @override
  Future<ActressPerson?> personById(int localId) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 没有 actresses 表的外来库：人物 id 是 video_actress 的
      // rowid，按它反查人名再现算作品数。
      if (!await _hasActressesTable(db)) {
        final name = await _cateIdOfVideoActressRow(db, localId);
        if (name == null) return null;
        final slim = await _isSlimLibrary(db);
        final rows = await db.rawQuery(
          'SELECT COUNT(DISTINCT v.vod_id) AS c FROM video_actress va '
          'JOIN videos v ON v.vod_id = va.vod_id '
          'WHERE va.cate_id = ? '
          'AND ${actressWorkExclusionSql(slim: slim)} '
          'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db))}',
          [name, ...actressWorkExclusionArgs(slim: slim)],
        );
        return videoLibraryPersonFromRow({
          'id': localId,
          'display_name': name,
          'cate_id': name,
          'avatar_url': '',
          'works_count': (rows.first['c'] as num?)?.toInt() ?? 0,
        });
      }
      if (await _isSlimLibrary(db)) {
        // 瘦身库没有 rowid：localId 是身份映射编号，先反查人
        // 名再按名取（同名多行归一人，与名单口径一致；性别
        // 列不在瘦身格式里，sex 回未知）。
        final name = await _slimPersonName(db, localId);
        if (name == null) return null;
        final profileCols = await _actressProfileColumns(db);
        final profileSelect = [
          for (final c in profileCols) 'MAX(a.$c) AS $c, ',
        ].join();
        final slimRows = await db.rawQuery(
          'SELECT ? AS id, a.name AS display_name, '
          'MIN(a.cate_id) AS cate_id, '
          '$profileSelect'
          "COALESCE(MAX(CASE WHEN a.avatar LIKE '%://%/%' "
          "AND a.avatar NOT LIKE '%/' THEN a.avatar END),'') "
          'AS avatar_url, '
          'COUNT(DISTINCT v.vod_id) AS works_count '
          'FROM actresses a '
          'LEFT JOIN video_actress va ON va.cate_id = a.cate_id '
          'LEFT JOIN videos v ON v.vod_id = va.vod_id '
          'AND ${actressHasPlayLinkSql(slim: true)} '
          'WHERE a.name = ? '
          'GROUP BY a.name',
          [localId, name],
        );
        if (slimRows.isEmpty) return null;
        return videoLibraryPersonFromRow(slimRows.first);
      }
      // 2026-11-23：sex 列存在时一起取出来（详情页头显性别靠它；
      // 没这列时 videoLibraryPersonFromRow 按未知处理，不默认女）。
      final hasSex = await _hasActressSexColumn(db);
      final profileCols = await _actressProfileColumns(db);
      final profileSelect = [
        for (final c in profileCols) 'a.$c AS $c, ',
      ].join();
      final rows = await db.rawQuery(
        'SELECT a.rowid AS id, a.name AS display_name, '
        'a.cate_id AS cate_id, a.avatar AS avatar_url, '
        '$profileSelect'
        "${hasSex ? 'a.sex AS sex, ' : ''}"
        '(SELECT COUNT(DISTINCT v.vod_id) FROM actresses a2 '
        'JOIN video_actress va ON va.cate_id = a2.cate_id '
        'JOIN videos v ON v.vod_id = va.vod_id '
        'WHERE a2.name = a.name '
        'AND ${actressWorkExclusionSql(slim: false)} '
        'AND ${actressHasPlayLinkSql(slim: false, hasPlayUrlsTable: await _hasPlayUrlsTable(db))}) '
        'AS works_count '
        'FROM actresses a '
        'WHERE a.rowid = ?',
        [...actressWorkExclusionArgs(slim: false), localId],
      );
      if (rows.isEmpty) return null;
      return videoLibraryPersonFromRow(rows.first);
    }
    final rows = await db.query(
      'persons',
      where: 'id = ?',
      whereArgs: [localId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (await _withLiveWorksCounts([_personFromRow(rows.first)])).first;
  }

  String _sexWhere(ActressSexFilter sex, List<Object?> args) {
    switch (sex) {
      case ActressSexFilter.all:
        return '1 = 1';
      case ActressSexFilter.female:
        args.add('female');
        return 'sex = ?';
      case ActressSexFilter.male:
        args.add('male');
        return 'sex = ?';
      case ActressSexFilter.domesticFemale:
      case ActressSexFilter.censoredFemale:
      case ActressSexFilter.uncensoredFemale:
        // 国产/有码/无码女优（旧 persons/works 结构）：女 + 名下
        // 有分类含对应关键词的作品。
        args.add('female');
        return "sex = ? AND EXISTS (SELECT 1 FROM works w "
            "WHERE w.person_id = persons.id AND w.category LIKE "
            "'%${sex.workCategoryKeyword}%')";
    }
  }

  String _queryWhere(String query, List<Object?> args) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return '1 = 1';
    final like = '%$trimmed%';
    final keyLike = '%${actressNameKey(trimmed)}%';
    args.addAll([like, like, keyLike]);
    var where =
        '(display_name LIKE ? OR aliases LIKE ? OR id IN '
        '(SELECT person_id FROM person_names WHERE name_key LIKE ?)';
    // 番号搜索：输入像番号时，另按作品番号键模糊匹配（SSIS-12 能命中
    // SSIS123）；键只含大写字母与数字，拼进 LIKE 无通配符风险。
    // 序号前缀兼容（2026-11-29）：等价键集合逐键 OR——全形键中
    // 已导入旧库的存量键、规范键中新导入的键；另加 code_display
    // 原始形匹配（原词与剥前缀后的正番号形），把存量库里带前缀
    // 写法存下的行一并兜住。
    final codeKey = actressCodeQueryKey(trimmed);
    if (codeKey != null) {
      final branches = <String>[];
      for (final key in avCodeMatchKeys(trimmed)) {
        args.add('%$key%');
        branches.add('code_key LIKE ?');
      }
      final displayForms = <String>{
        trimmed.toLowerCase(),
        avCodeBareForm(trimmed)?.toLowerCase() ?? '',
      }..remove('');
      for (final form in displayForms) {
        args.add('%$form%');
        branches.add('code_display LIKE ?');
      }
      where +=
          ' OR id IN (SELECT person_id FROM works WHERE '
          '${branches.join(' OR ')})';
    }
    return '$where)';
  }

  // 标签存为 JSON 数组文本，带引号匹配避免子串误中（'"有码"' 只中整标签）。
  String _tagWhere(String tag, List<Object?> args) {
    if (tag.isEmpty) return '1 = 1';
    args.add('%${jsonEncode(tag)}%');
    return 'tags LIKE ?';
  }

  // 数据库分类：只留该分类里有作品的人（video_category 主分类
  // 经同步写进 works.category；见 upsertWorks）。
  String _categoryWhere(String category, List<Object?> args) {
    if (category.isEmpty) return '1 = 1';
    args.add(category);
    return 'EXISTS (SELECT 1 FROM works w '
        'WHERE w.person_id = persons.id AND w.category = ?)';
  }

  String _sortOrder(ActressSort sort) => switch (sort) {
    // 作品数只算入库数（2026-11-20 用户令：要入库才算），
    // 不再拿 MAX(works_count, roster_works) 充数。
    ActressSort.worksDesc => 'works_count DESC, display_name ASC',
    ActressSort.nameAsc => 'display_name ASC',
    // 最近更新：每人入库作品里最新作品日期倒序；COALESCE 把
    // 无入库作品的人的空值当 ''，倒序时沉底；同日按名字。
    // 只算 works 表里实际有的日期，不用站方宣称的更新时间。
    ActressSort.recentDesc =>
      "COALESCE((SELECT MAX(date) FROM works WHERE works.person_id = persons.id), '') DESC, display_name ASC",
  };

  @override
  Future<List<ActressPerson>> listPersons({
    required ActressSexFilter sex,
    required ActressSort sort,
    required String query,
    required int offset,
    required int limit,
    String tag = '',
    String category = '',
    String videoTag = '',
    List<String> categoryNames = const [],
    List<String> categoryBrands = const [],
    String maker = '',
    String className = '',
  }) => retryOnceOnClosedDb(
    () => _listPersonsImpl(
      sex: sex,
      sort: sort,
      query: query,
      offset: offset,
      limit: limit,
      tag: tag,
      category: category,
      videoTag: videoTag,
      categoryNames: categoryNames,
      categoryBrands: categoryBrands,
      maker: maker,
      className: className,
    ),
  );

  Future<List<ActressPerson>> _listPersonsImpl({
    required ActressSexFilter sex,
    required ActressSort sort,
    required String query,
    required int offset,
    required int limit,
    String tag = '',
    String category = '',
    String videoTag = '',
    List<String> categoryNames = const [],
    List<String> categoryBrands = const [],
    String maker = '',
    String className = '',
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      final slim = await _isSlimLibrary(db);
      // 动态分类：没有 actress_class 表的库筛不出，选了回空。
      if (className.isNotEmpty && !await _hasActressClassTable(db)) {
        return const [];
      }
      // 2026-11-24 标签筛选：没有 video_tag 表的库筛不出带标签的
      // 作品，选了标签直接回空（不抛错、不暗地里回未过滤的列表）。
      // 瘦身库例外：它没有 video_tag 表是格式使然，标签在
      // videos.tags 行内列里，下面的分支有专门的匹配口径。
      final useVideoTag = videoTag.isNotEmpty;
      if (useVideoTag && !slim && !await _hasVideoTagTable(db)) {
        return const [];
      }
      // 2026-11-22 用户令（男优与女优分开）：合并版库 actresses 带
      // sex 列（男优 257 位，按 who's 番号绑定作品），男优筛选按列
      // 过滤；老库没有 sex 列时保持改前行为（male 无结果）。
      // 瘦身库也没有 sex 列（定版格式已删，数据源要不要回填等
      // 用户裁决）：男优筛的是「确认男优」，无列无从确认、照旧
      // 回空；女优筛在本树的口径是「不是确认男优」（汇总表支
      // 与回退支都是 COALESCE 未知归女/非男集合），瘦身库按此
      // 口径放行——不加性别条件、人物 sex 仍回未知（''），不
      // 把未知冒充成女、也不把整页人筛没。
      final hasSex = await _hasActressSexColumn(db);
      if (!hasSex) {
        if (sex == ActressSexFilter.male) return const [];
        if ((sex == ActressSexFilter.female || sex.isFemaleCategory) && !slim) {
          return const [];
        }
      }
      // 没有 actresses 表的外来库（只有 videos + video_actress +
      // video_category）：直接按 video_actress.cate_id（人名）分组
      // 现算人物——头像与性别未知（空），作品数按组计数，localId 取
      // 该人 video_actress 行里最小的 rowid（worksForPerson 按它
      // 反查人名，与通用库同一口径）。没有这条回退时旧的两条路都
      // 会抛错、被调用方静默跳过，人物列表永远是主库数据。
      if (!await _hasActressesTable(db)) {
        final trimmedQuery = query.trim();
        final args = <Object?>[];
        final conditions = <String>[];
        if (trimmedQuery.isNotEmpty) {
          args.add('%$trimmedQuery%');
          conditions.add('pc.cate_id LIKE ?');
        }
        // 素人桶只在素人女友分类/搜索/厂商筛时出卡。
        final amateurExcl = actressAmateurBucketExclusion(
          'pc.cate_id',
          className: className,
          query: query,
          maker: maker,
        );
        if (amateurExcl != null) conditions.add(amateurExcl);
        if (sex.isFemaleCategory) {
          // 国产/有码/无码女优（无 actresses 表：性别未知，只按
          // 对应分类作品归属）。
          final keyword = sex.workCategoryKeyword!;
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN videos v2 ON v2.vod_id = va2.vod_id '
            'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = pc.cate_id '
            "AND (COALESCE(vc2.main_category, '') LIKE '%$keyword%' "
            "OR COALESCE(v2.type_name, '') LIKE '%$keyword%'))",
          );
        }
        if (maker.isNotEmpty) {
          final (makerSql, makerArgs) = actressMakerCateIdCondition(
            'pc.cate_id',
            maker,
            slim: slim,
          );
          args.addAll(makerArgs);
          conditions.add(makerSql);
        }
        if (className.isNotEmpty) {
          args.add(className);
          conditions.add(
            'pc.cate_id IN (SELECT cate_id FROM actress_class '
            'WHERE class_name = ?)',
          );
          // 素人女友只留有可播作品的人（全 0 部剔除）。
          if (className == actressAmateurClassName) {
            conditions.add('pc.n > 0');
          }
        }
        if (category.isNotEmpty) {
          args.add(category);
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN videos v2 ON v2.vod_id = va2.vod_id '
            'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = pc.cate_id '
            "AND COALESCE(vc2.main_category, '') = ?)",
          );
        }
        final cateSet = actressCateIdSetCondition(
          'pc.cate_id',
          mains: categoryNames,
          brands: categoryBrands,
        );
        if (cateSet != null) {
          args.addAll(cateSet.$2);
          conditions.add(cateSet.$1);
        }
        if (tag.isNotEmpty) {
          // 2026-11-24 册别筛按视频主分类筛人（guochang 口径）：
          // 视频库没有名册标签列，tag 值本身就是主分类名（有码/
          // 无码/国产/4K/动漫/三级/欧美/其他）；为空（全部）时不加
          // 条件，默认列表性能不变。
          args.add(tag);
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN videos v2 ON v2.vod_id = va2.vod_id '
            'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = pc.cate_id '
            "AND COALESCE(vc2.main_category, '') = ?)",
          );
        }
        if (useVideoTag) {
          args.add(videoTag);
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN video_tag vt2 ON vt2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = pc.cate_id '
            'AND vt2.tag_name = ?)',
          );
        }
        final where = conditions.isEmpty
            ? ''
            : 'WHERE ${conditions.join(' AND ')}';
        final order = switch (sort) {
          ActressSort.worksDesc => 'pc.n DESC, pc.cate_id ASC',
          ActressSort.nameAsc => 'pc.cate_id ASC',
          ActressSort.recentDesc => 'pc.d DESC, pc.cate_id ASC',
        };
        // 作品数与详情同一口径：只数有播放链接的可见作品
        // （无链接不显示，列表数不许比详情多）；有码/无码
        // 拆分时只数该类作品（2026-12-22 用户令）。
        final splitKeyword = sex.workSplitKeyword;
        final perCateSql =
            'SELECT va.cate_id AS cate_id, '
            '${splitKeyword == null ? 'COUNT(DISTINCT v.vod_id)' : 'COUNT(DISTINCT CASE WHEN '
                      '${actressWorkSplitKeywordSql(slim: slim)} '
                      'THEN v.vod_id END)'} AS n, '
            "${slim ? "''" : 'MAX(v.vod_pubdate)'} AS d, "
            'MIN(va.rowid) AS first_rowid '
            'FROM video_actress va '
            'LEFT JOIN videos v ON v.vod_id = va.vod_id '
            'AND ${actressWorkExclusionSql(slim: slim)} '
            'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db))} '
            '${splitKeyword != null && !slim ? 'LEFT JOIN video_category vc '
                      'ON vc.vod_id = v.vod_id ' : ''}'
            'GROUP BY va.cate_id';
        final rows = await db.rawQuery(
          'WITH per_cate AS ($perCateSql) '
          'SELECT pc.first_rowid AS id, pc.cate_id AS display_name, '
          "pc.cate_id AS cate_id, '' AS avatar_url, "
          "pc.n AS works_count, '' AS sex "
          'FROM per_cate pc $where ORDER BY $order LIMIT ? OFFSET ?',
          [
            if (splitKeyword != null)
              ...actressWorkSplitKeywordArgs(slim: slim, keyword: splitKeyword),
            ...actressWorkExclusionArgs(slim: slim),
            ...args,
            limit,
            offset,
          ],
        );
        return rows.map(videoLibraryPersonFromRow).toList();
      }
      final trimmedQuery = query.trim();
      final args = <Object?>[];
      final conditions = <String>[];

      // 首选汇总表（按名字归并，2026-11-21）：同一个人被拆成
      // 「木下ひまり（花沢ひまり）」+「木下ひまり」两行时，在这里
      // 合回一个人，作品数相加（217+739 → 755）。
      if (await _hasVideoRollup(db)) {
        if (trimmedQuery.isNotEmpty) {
          args.add('%$trimmedQuery%');
          conditions.add('r.name LIKE ?');
        }
        // 素人桶只在素人女友分类/搜索/厂商筛时出卡，普通
        // 名单（全部/女优/榜单）不显示。
        final amateurExcl = actressAmateurBucketExclusion(
          'r.name',
          className: className,
          query: query,
          maker: maker,
        );
        if (amateurExcl != null) conditions.add(amateurExcl);
        // gossip 系列脏名不当演员：汇总 v7 重建已排，这里
        // 再挡一层（旧汇总/导入汇总残留时名单也不摆脏名）。
        if (await _hasActressAvatarColumn(db)) {
          conditions.add(actressGossipDirtyNameExclusion('r.name'));
        }
        // 素人女友只留素人桶 + 有可播作品的真人：无链作品
        // 的人作品数恒 0、点进去没作品，名单剔除（胶囊/
        // 计数同口径）。有码/无码拆分时按拆分数判。
        if (className == actressAmateurClassName) {
          conditions.add(
            sex.workSplitKeyword == null ? 'r.works > 0' : 'kw.n > 0',
          );
        }
        // 性别条件要 sex 列在才拼：瘦身库没这列、女优筛已在
        // 方法头按「非确认男优」口径放行，这里再拼会引用缺列。
        if (hasSex && sex == ActressSexFilter.male) {
          // 集合先行（问题 5）：男优名集合一次物化，不逐人
          // 相关扫 actresses。
          conditions.add(
            "r.name IN (SELECT name FROM actresses WHERE sex = 'male')",
          );
        } else if (hasSex &&
            (sex == ActressSexFilter.female || sex.isFemaleCategory)) {
          conditions.add(
            'r.name NOT IN (SELECT name FROM actresses '
            "WHERE sex = 'male' AND name IS NOT NULL)",
          );
        }
        // 有码/无码拆分（2026-12-22 用户令）：选有码女优/
        // 无码女优时卡片作品数只数该类作品并按该数排序，
        // 不再两边都显全量（截图两边波多野都是 3146 部）。
        // 聚合子查询一趟算出每人该类有链接作品数，INNER
        // JOIN 同时完成筛人，替代下面的关键词集合条件；
        // 国产女优不拆、照旧集合条件。
        final splitKeyword = sex.workSplitKeyword;
        if (sex.isFemaleCategory && splitKeyword == null) {
          final keyword = sex.workCategoryKeyword!;
          final (domSql, domArgs) = slim
              ? actressSlimKeywordCategoryCondition('r.name', keyword)
              : actressKeywordCategoryCondition('r.name', keyword);
          args.addAll(domArgs);
          conditions.add(domSql);
        }
        if (maker.isNotEmpty) {
          final (makerSql, makerArgs) = actressMakerNameCondition(
            'r.name',
            maker,
            slim: slim,
          );
          args.addAll(makerArgs);
          conditions.add(makerSql);
        }
        if (className.isNotEmpty) {
          final (classSql, classArgs) = actressClassNameCondition(
            'r.name',
            className,
          );
          args.addAll(classArgs);
          conditions.add(classSql);
        }
        if (category.isNotEmpty) {
          final (categorySql, categoryArgs) = slim
              ? actressSlimCategoryCondition('r.name', category)
              : actressCategoryCondition('r.name', category);
          args.addAll(categoryArgs);
          conditions.add(categorySql);
        }
        final rollupSet = slim
            ? actressSlimCategorySetCondition(
                'r.name',
                mains: categoryNames,
                brands: categoryBrands,
              )
            : actressCategorySetCondition(
                'r.name',
                mains: categoryNames,
                brands: categoryBrands,
              );
        if (rollupSet != null) {
          args.addAll(rollupSet.$2);
          conditions.add(rollupSet.$1);
        }
        if (tag.isNotEmpty) {
          // 2026-11-24 册别筛按视频主分类筛人（guochang 口径，
          // 见无 actresses 表分支的注释）；tag 值就是主分类名。
          final (tagSql, tagArgs) = slim
              ? actressSlimCategoryCondition('r.name', tag)
              : actressCategoryCondition('r.name', tag);
          args.addAll(tagArgs);
          conditions.add(tagSql);
        }
        if (useVideoTag) {
          if (slim) {
            args.addAll(slimTagMatchArgs(videoTag));
            conditions.add(actressSlimNameInTagSql('r.name'));
          } else {
            args.add(videoTag);
            conditions.add(actressNameInTagSql('r.name'));
          }
        }
        final where = conditions.isEmpty
            ? ''
            : 'WHERE ${conditions.join(' AND ')}';
        final order = switch (sort) {
          ActressSort.worksDesc =>
            splitKeyword == null
                ? 'r.works DESC, r.name ASC'
                : 'kw.n DESC, r.name ASC',
          ActressSort.nameAsc => 'r.name ASC',
          ActressSort.recentDesc => 'r.last_date DESC, r.name ASC',
        };
        // 有码/无码聚合（占位符在 FROM 里、排在 WHERE 参数
        // 之前，args 拼装顺序与之对齐）。
        var splitJoin = '';
        final splitArgs = <Object?>[];
        if (splitKeyword != null) {
          final hasPlayUrls = slim ? true : await _hasPlayUrlsTable(db);
          splitJoin =
              'JOIN (SELECT a9.name AS name, '
              'COUNT(DISTINCT v9.vod_id) AS n FROM videos v9 '
              '${slim ? '' : 'LEFT JOIN video_category vc9 '
                        'ON vc9.vod_id = v9.vod_id '}'
              'JOIN video_actress va9 ON va9.vod_id = v9.vod_id '
              'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
              'WHERE ${actressWorkSplitKeywordSql(slim: slim, alias: 'v9').replaceAll('vc.', 'vc9.')} '
              'AND ${actressWorkExclusionSql(slim: slim, alias: 'v9')} '
              'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: hasPlayUrls, alias: 'v9')} '
              'GROUP BY a9.name) kw ON kw.name = r.name ';
          splitArgs.addAll([
            '%$splitKeyword%',
            if (!slim) '%$splitKeyword%',
            ...actressWorkExclusionArgs(slim: slim),
          ]);
        }
        // 2026-11-23：性别未知不再冒充“女”——没有男优行只说明没确认
        // 过，不等于女；女筛（见上）仍按“非男”留人，显示只认确认值。
        final sexExpr = hasSex
            ? "(CASE WHEN r.name IN (SELECT name FROM actresses "
                  "WHERE sex = 'male') THEN 'male' ELSE '' END) AS sex"
            : "'' AS sex";
        final rows = await db.rawQuery(
          'SELECT r.first_rowid AS id, r.name AS display_name, '
          'r.name AS cate_id, r.avatar AS avatar_url, '
          "${splitKeyword == null ? 'r.works' : 'kw.n'} AS works_count, "
          '$sexExpr '
          'FROM actress_rollup r $splitJoin$where '
          'ORDER BY $order LIMIT ? OFFSET ?',
          [...splitArgs, ...args, limit, offset],
        );
        final persons = rows.map(videoLibraryPersonFromRow).toList();
        // 分类名单短页但 actress_class 挂着更多人（汇总表
        // 是旧库留下的/重建没成功，分类的人大半不在汇总
        // 里：2027-01-02 实报素人女友/SWAG/of博主/AI明星/
        // 素人整页暂无人物、国籍模特 318 人只出波多野結衣
        // 1 人）：直查该分类的人，不让用户对着空/残名单。
        // 只认纯分类浏览（无搜索/厂商/标签/分类叠加、性
        // 别全部），叠加筛选查空是真空、照旧回空不白跑
        // 直查。满页不查（汇总至少这一页是全的，签名重建
        // 负责长尾）；短页时拿分类可筛人数核对，人数对得
        // 上是真末页、照旧回汇总结果。
        if (persons.length < limit &&
            className.isNotEmpty &&
            sex == ActressSexFilter.all &&
            trimmedQuery.isEmpty &&
            maker.isEmpty &&
            tag.isEmpty &&
            category.isEmpty &&
            !useVideoTag &&
            categoryNames.isEmpty &&
            categoryBrands.isEmpty) {
          final countRows = await db.rawQuery(
            'SELECT COUNT(DISTINCT a.name) AS c '
            'FROM actress_class ac '
            'JOIN actresses a ON a.cate_id = ac.cate_id '
            'WHERE ac.class_name = ? '
            "AND a.name IS NOT NULL AND a.name <> '' "
            "AND (ac.class_name = '$actressAmateurClassName' "
            "OR a.name <> '$actressAmateurBucketName') "
            // 与名单同口径：脏名不算、素人女友只算有可播
            // 作品的人，不然短页核对永远对不上、直查把
            // 0 部脏名整批放回来。
            '${await _hasActressAvatarColumn(db) ? 'AND NOT ${actressGossipDirtyRowSql('a')} ' : ''}'
            '${className == actressAmateurClassName ? 'AND EXISTS (SELECT 1 FROM video_actress va9 JOIN videos v9 ON v9.vod_id = va9.vod_id AND ${actressWorkExclusionSql(slim: slim, alias: 'v9')} AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db), alias: 'v9')} WHERE va9.cate_id = a.cate_id)' : ''}',
            [
              className,
              if (className == actressAmateurClassName)
                ...actressWorkExclusionArgs(slim: slim),
            ],
          );
          final classCount =
              (countRows.first['c'] as num?)?.toInt() ?? 0;
          final expected = classCount - offset;
          if (expected > persons.length) {
            final directRows = await db.rawQuery(
              actressClassDirectPersonsSql(
                slim: slim,
                hasSex: hasSex,
                hasPlayUrlsTable: await _hasPlayUrlsTable(db),
                sort: sort,
                onlyPlayablePersons:
                    className == actressAmateurClassName,
              ),
              [
                ...actressWorkExclusionArgs(slim: slim),
                className,
                limit,
                offset,
              ],
            );
            final direct = directRows
                .map(videoLibraryPersonFromRow)
                .toList();
            if (direct.length > persons.length) {
              return slim ? _slimRemapPersonIds(db, direct) : direct;
            }
          }
        }
        // 瘦身库：汇总表的 first_rowid 只是导入时编号的占位，
        // 人物 id 以身份映射为准（见 _slimPersonIds）。
        return slim ? _slimRemapPersonIds(db, persons) : persons;
      }

      // 回退（库只读、汇总表没落下）：现算同一套归并。
      if (trimmedQuery.isNotEmpty) {
        args.add('%$trimmedQuery%');
        conditions.add('a.name LIKE ?');
      }
      final amateurExcl = actressAmateurBucketExclusion(
        'a.name',
        className: className,
        query: query,
        maker: maker,
      );
      if (amateurExcl != null) conditions.add(amateurExcl);
      // gossip 系列脏名不当演员（回退现算同口径）。
      if (await _hasActressAvatarColumn(db)) {
        conditions.add('NOT ${actressGossipDirtyRowSql('a')}');
      }
      // 素人女友只留有可播作品的人（pc.n 是有链作品数，
      // 与卡片数/详情同一口径）。
      if (className == actressAmateurClassName) {
        conditions.add('COALESCE(pc.n, 0) > 0');
      }
      if (hasSex && sex == ActressSexFilter.male) {
        conditions.add("a.sex = 'male'");
      } else if (hasSex &&
          (sex == ActressSexFilter.female || sex.isFemaleCategory)) {
        conditions.add("COALESCE(NULLIF(a.sex,''),'female') = 'female'");
      }
      if (sex.isFemaleCategory) {
        final keyword = sex.workCategoryKeyword!;
        final (domSql, domArgs) = slim
            ? actressSlimKeywordCategoryCondition('a.name', keyword)
            : actressKeywordCategoryCondition('a.name', keyword);
        args.addAll(domArgs);
        conditions.add(domSql);
      }
      if (maker.isNotEmpty) {
        final (makerSql, makerArgs) = actressMakerNameCondition(
          'a.name',
          maker,
          slim: slim,
        );
        args.addAll(makerArgs);
        conditions.add(makerSql);
      }
      if (className.isNotEmpty) {
        final (classSql, classArgs) = actressClassNameCondition(
          'a.name',
          className,
        );
        args.addAll(classArgs);
        conditions.add(classSql);
      }
      if (category.isNotEmpty) {
        // 该人有该分类的作品才留：分类口径与 workCategories 同
        // 一份（COALESCE(main_category, type_name, '')），点分类
        // 标签筛出来的人与标签数一致。
        final (categorySql, categoryArgs) = slim
            ? actressSlimCategoryCondition('a.name', category)
            : actressCategoryCondition('a.name', category);
        args.addAll(categoryArgs);
        conditions.add(categorySql);
      }
      final fallbackSet = slim
          ? actressSlimCategorySetCondition(
              'a.name',
              mains: categoryNames,
              brands: categoryBrands,
            )
          : actressCategorySetCondition(
              'a.name',
              mains: categoryNames,
              brands: categoryBrands,
            );
      if (fallbackSet != null) {
        args.addAll(fallbackSet.$2);
        conditions.add(fallbackSet.$1);
      }
      if (tag.isNotEmpty) {
        // 2026-11-24 册别筛按视频主分类筛人（guochang 口径，
        // 见无 actresses 表分支的注释）；tag 值就是主分类名。
        final (tagSql, tagArgs) = slim
            ? actressSlimCategoryCondition('a.name', tag)
            : actressCategoryCondition('a.name', tag);
        args.addAll(tagArgs);
        conditions.add(tagSql);
      }
      if (useVideoTag) {
        // 该人有该标签的作品才留（与分类同一口径：名字集合
        // 先行，见 actressNameInTagSql）。
        if (slim) {
          args.addAll(slimTagMatchArgs(videoTag));
          conditions.add(actressSlimNameInTagSql('a.name'));
        } else {
          args.add(videoTag);
          conditions.add(actressNameInTagSql('a.name'));
        }
      }
      final where = conditions.isEmpty
          ? ''
          : 'WHERE ${conditions.join(' AND ')}';
      final order = switch (sort) {
        ActressSort.worksDesc => 'works_count DESC, a.name ASC',
        ActressSort.nameAsc => 'a.name ASC',
        ActressSort.recentDesc => 'last_date DESC, a.name ASC',
      };
      // 2026-11-23 转圈根因之二：回退 CTE 里 LEFT JOIN videos 只为
      // 取 MAX(vod_pubdate)（最近更新排序用），47 万行逐行回表查
      // videos 主键，冷盘实测 36 秒；按作品数/名字排时 last_date
      // 根本不用。只在 recentDesc 时才 join，平时纯走
      // video_actress(cate_id) 索引扫，实测 0.6 秒（冷盘）/ 0.1 秒（热）。
      // 瘦身库没有 vod_pubdate：日期恒空、recentDesc 退化成
      // 名字序（last_date 全相等），不许引用缺列。
      final needLatestDate = sort == ActressSort.recentDesc && !slim;
      // 同名多行计数按不同作品去重，且只数有播放链接的可见
      // 作品，与详情 countWorks 同一口径（2026-12-21 列表
      // 4743 对详情 3045 定根：旧口径把无链接作品也数了）。
      // 有码/无码拆分：计数只数该类作品（2026-12-22 用户令，
      // 与汇总表分支同口径）。
      final splitKeyword = sex.workSplitKeyword;
      final perCateSql =
          'SELECT a2.name AS name, '
          '${splitKeyword == null ? 'COUNT(DISTINCT v.vod_id)' : 'COUNT(DISTINCT CASE WHEN '
                    '${actressWorkSplitKeywordSql(slim: slim)} '
                    'THEN v.vod_id END)'} AS n, '
          "${needLatestDate ? 'MAX(v.vod_pubdate)' : "''"} AS d "
          'FROM video_actress va '
          'JOIN actresses a2 ON a2.cate_id = va.cate_id '
          'LEFT JOIN videos v ON v.vod_id = va.vod_id '
          'AND ${actressWorkExclusionSql(slim: slim)} '
          'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db))} '
          '${splitKeyword != null && !slim ? 'LEFT JOIN video_category vc '
                    'ON vc.vod_id = v.vod_id ' : ''}'
          'GROUP BY a2.name';
      final rows = await db.rawQuery(
        'WITH per_cate AS ($perCateSql) '
        // 瘦身库 actresses 没有 rowid：id 先回 0，下面按身份
        // 映射回填（见 _slimRemapPersonIds）。
        'SELECT ${slim ? '0' : 'MIN(a.rowid)'} AS id, a.name AS display_name, '
        'a.name AS cate_id, '
        '${hasSex ? "CASE WHEN SUM(CASE WHEN a.sex='male' THEN 1 ELSE 0 END)>0 "
                  "THEN 'male' ELSE '' END" : "''"} AS sex, '
        // 回退也只认能加载的头像：裸域名（以 / 结尾、无路径）不进
        // MAX 的候选，跨站时 MAX 也不会把裸域名挑出来。
        "COALESCE(MAX(CASE WHEN a.avatar LIKE '%://%/%' "
        "AND a.avatar NOT LIKE '%/' THEN a.avatar END),'') AS avatar_url, "
        'COALESCE(MAX(pc.n),0) AS works_count, '
        "COALESCE(MAX(COALESCE(pc.d,'')),'') AS last_date "
        'FROM actresses a LEFT JOIN per_cate pc ON pc.name = a.name '
        '$where GROUP BY a.name ORDER BY $order LIMIT ? OFFSET ?',
        [
          if (splitKeyword != null)
            ...actressWorkSplitKeywordArgs(slim: slim, keyword: splitKeyword),
          ...actressWorkExclusionArgs(slim: slim),
          ...args,
          limit,
          offset,
        ],
      );
      final persons = rows.map(videoLibraryPersonFromRow).toList();
      return slim ? _slimRemapPersonIds(db, persons) : persons;
    }
    // 旧 persons/works 结构没有 video_tag 表：选了作品标签筛不出，
    // 回空，不暗地里回未过滤的列表。动态分类同理没有
    // actress_class 表，选了回空。
    if (videoTag.isNotEmpty || className.isNotEmpty) return const [];
    final args = <Object?>[];
    // 子句按 sex → query → tag → category 的顺序逐个拼，args
    // 的追加顺序必须与最终 SQL 里占位符的出现顺序一致。
    final sexClause = _sexWhere(sex, args);
    final queryClause = _queryWhere(query, args);
    final tagClause = _tagWhere(tag, args);
    final String categoryClause;
    if (categoryNames.isNotEmpty) {
      // MissAV 框架集合口径（旧结构尽力版）：works.category
      // 命中任一名即留（有码/无码按包含关联，与新结构同口
      // 径）；厂牌键旧结构没有番号维度，不参与。与单值
      // category 二选一（调用方不许同时传，见接口注释）。
      final branches = <String>[];
      for (final name in categoryNames) {
        if (name == '有码' || name == '无码') {
          branches.add('w.category LIKE ?');
          args.add('%$name%');
        } else {
          branches.add('w.category = ?');
          args.add(name);
        }
      }
      categoryClause =
          'EXISTS (SELECT 1 FROM works w WHERE w.person_id = persons.id '
          'AND (${branches.join(' OR ')}))';
    } else {
      categoryClause = _categoryWhere(category, args);
    }
    var makerClause = '1 = 1';
    if (maker.isNotEmpty) {
      final (pred, predArgs) = actressMakerWorkPredicate(
        'w',
        maker,
        slim: false,
        oldWorks: true,
      );
      args.addAll(predArgs);
      makerClause =
          'EXISTS (SELECT 1 FROM works w '
          'WHERE w.person_id = persons.id AND $pred)';
    }
    // 素人桶旧结构没有分类表，只在搜索/厂商筛时出卡。
    final amateurClause =
        actressAmateurBucketExclusion(
          'display_name',
          query: query,
          maker: maker,
        ) ??
        '1 = 1';
    final where =
        '$sexClause AND $queryClause AND $tagClause AND $categoryClause '
        'AND $makerClause AND $amateurClause';
    // 有码/无码拆分（2026-12-22 用户令）：旧结构同样只数
    // 该类作品、按该数排序，卡片数与详情拆分一致。
    final splitKeyword = sex.workSplitKeyword;
    if (splitKeyword != null) {
      final order = switch (sort) {
        ActressSort.worksDesc => 'split_works DESC, display_name ASC',
        ActressSort.nameAsc => 'display_name ASC',
        ActressSort.recentDesc =>
          "COALESCE((SELECT MAX(date) FROM works "
              'WHERE works.person_id = persons.id), '
              "'') DESC, display_name ASC",
      };
      final rows = await db.rawQuery(
        'SELECT persons.*, '
        '(SELECT COUNT(*) FROM works w WHERE w.person_id = persons.id '
        'AND w.category LIKE ?) AS split_works '
        'FROM persons WHERE $where ORDER BY $order LIMIT ? OFFSET ?',
        ['%$splitKeyword%', ...args, limit, offset],
      );
      return [
        for (final row in rows)
          _personFromRow(
            row,
          ).copyWith(worksCount: (row['split_works'] as num?)?.toInt() ?? 0),
      ];
    }
    final rows = await db.query(
      'persons',
      where: where,
      whereArgs: args,
      orderBy: _sortOrder(sort),
      limit: limit,
      offset: offset,
    );
    return _withLiveWorksCounts(rows.map(_personFromRow).toList());
  }

  @override
  Future<int> countPersons({
    required ActressSexFilter sex,
    required String query,
    String tag = '',
    String videoTag = '',
    String maker = '',
    String className = '',
  }) => retryOnceOnClosedDb(
    () => _countPersonsImpl(
      sex: sex,
      query: query,
      tag: tag,
      videoTag: videoTag,
      maker: maker,
      className: className,
    ),
  );

  Future<int> _countPersonsImpl({
    required ActressSexFilter sex,
    required String query,
    String tag = '',
    String videoTag = '',
    String maker = '',
    String className = '',
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      final slim = await _isSlimLibrary(db);
      if (className.isNotEmpty && !await _hasActressClassTable(db)) {
        return 0;
      }
      final hasSex = await _hasActressSexColumn(db);
      // 性别口径与 listPersons 一字不差（见那边的注释）：无
      // sex 列时男优回 0；女优只有瘦身库按「非确认男优」放行。
      if (!hasSex) {
        if (sex == ActressSexFilter.male) return 0;
        if ((sex == ActressSexFilter.female || sex.isFemaleCategory) && !slim) {
          return 0;
        }
      }
      // 2026-11-24 标签筛选：没有 video_tag 表的库选了标签回 0
      //（瘦身库例外，标签走行内列口径，见下方条件）。
      final useVideoTag = videoTag.isNotEmpty;
      if (useVideoTag && !slim && !await _hasVideoTagTable(db)) return 0;
      // 没有 actresses 表的外来库：按 video_actress.cate_id 分组计数
      //（与 listPersons 的回退同一口径）。
      if (!await _hasActressesTable(db)) {
        final trimmedQuery = query.trim();
        final args = <Object?>[];
        final conditions = <String>[];
        if (trimmedQuery.isNotEmpty) {
          args.add('%$trimmedQuery%');
          conditions.add('cate_id LIKE ?');
        }
        final amateurExcl = actressAmateurBucketExclusion(
          'cate_id',
          className: className,
          query: query,
          maker: maker,
        );
        if (amateurExcl != null) conditions.add(amateurExcl);
        if (sex.isFemaleCategory) {
          final keyword = sex.workCategoryKeyword!;
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN videos v2 ON v2.vod_id = va2.vod_id '
            'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = video_actress.cate_id '
            "AND (COALESCE(vc2.main_category, '') LIKE '%$keyword%' "
            "OR COALESCE(v2.type_name, '') LIKE '%$keyword%'))",
          );
        }
        if (maker.isNotEmpty) {
          final (makerSql, makerArgs) = actressMakerCateIdCondition(
            'video_actress.cate_id',
            maker,
            slim: slim,
          );
          args.addAll(makerArgs);
          conditions.add(makerSql);
        }
        if (className.isNotEmpty) {
          args.add(className);
          conditions.add(
            'video_actress.cate_id IN (SELECT cate_id FROM '
            'actress_class WHERE class_name = ?)',
          );
          if (className == actressAmateurClassName) {
            conditions.add(
              'EXISTS (SELECT 1 FROM video_actress va9 '
              'JOIN videos v9 ON v9.vod_id = va9.vod_id '
              'AND ${actressWorkExclusionSql(slim: slim, alias: 'v9')} '
              'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db), alias: 'v9')} '
              'WHERE va9.cate_id = video_actress.cate_id)',
            );
            args.addAll(actressWorkExclusionArgs(slim: slim));
          }
        }
        if (tag.isNotEmpty) {
          // 2026-11-24 册别筛按视频主分类计数（guochang 口径，
          // 见 listPersons 无 actresses 表分支的注释）。
          args.add(tag);
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN videos v2 ON v2.vod_id = va2.vod_id '
            'LEFT JOIN video_category vc2 ON vc2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = video_actress.cate_id '
            "AND COALESCE(vc2.main_category, '') = ?)",
          );
        }
        if (useVideoTag) {
          args.add(videoTag);
          conditions.add(
            'EXISTS (SELECT 1 FROM video_actress va2 '
            'JOIN video_tag vt2 ON vt2.vod_id = va2.vod_id '
            'WHERE va2.cate_id = video_actress.cate_id '
            'AND vt2.tag_name = ?)',
          );
        }
        final where = conditions.isEmpty
            ? ''
            : 'WHERE ${conditions.join(' AND ')}';
        final rows = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM '
          '(SELECT cate_id FROM video_actress $where GROUP BY cate_id)',
          args,
        );
        return (rows.first['c'] as num?)?.toInt() ?? 0;
      }
      final args = <Object?>[];
      final conditions = <String>[];
      final trimmedQuery = query.trim();
      if (trimmedQuery.isNotEmpty) {
        args.add('%$trimmedQuery%');
        conditions.add('name LIKE ?');
      }
      // 素人桶计数与名单同一显隐口径。
      final amateurExcl = actressAmateurBucketExclusion(
        'name',
        className: className,
        query: query,
        maker: maker,
      );
      if (amateurExcl != null) conditions.add(amateurExcl);
      // 计数与名单同口径：gossip 系列脏名不算人，素人
      // 女友只算有可播作品的人（不然胶囊/总数与名单
      // 人数对不上，用户点进去一排 0 部）。
      if (await _hasActressAvatarColumn(db)) {
        conditions.add(actressGossipDirtyNameExclusion('name'));
      }
      if (className == actressAmateurClassName) {
        conditions.add(
          'EXISTS (SELECT 1 FROM video_actress va9 '
          'JOIN actresses a9 ON a9.cate_id = va9.cate_id '
          'JOIN videos v9 ON v9.vod_id = va9.vod_id '
          'AND ${actressWorkExclusionSql(slim: slim, alias: 'v9')} '
          'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db), alias: 'v9')} '
          'WHERE a9.name = actresses.name)',
        );
        args.addAll(actressWorkExclusionArgs(slim: slim));
      }
      if (hasSex && sex == ActressSexFilter.male) {
        conditions.add("sex = 'male'");
      } else if (hasSex &&
          (sex == ActressSexFilter.female || sex.isFemaleCategory)) {
        conditions.add("COALESCE(NULLIF(sex,''),'female') = 'female'");
      }
      if (sex.isFemaleCategory) {
        final keyword = sex.workCategoryKeyword!;
        final (domSql, domArgs) = slim
            ? actressSlimKeywordCategoryCondition('actresses.name', keyword)
            : actressKeywordCategoryCondition('actresses.name', keyword);
        args.addAll(domArgs);
        conditions.add(domSql);
      }
      if (maker.isNotEmpty) {
        final (makerSql, makerArgs) = actressMakerNameCondition(
          'actresses.name',
          maker,
          slim: slim,
        );
        args.addAll(makerArgs);
        conditions.add(makerSql);
      }
      if (className.isNotEmpty) {
        final (classSql, classArgs) = actressClassNameCondition(
          'actresses.name',
          className,
        );
        args.addAll(classArgs);
        conditions.add(classSql);
      }
      if (tag.isNotEmpty) {
        // 2026-11-24 册别筛按视频主分类计数（guochang 口径，
        // 见 listPersons 无 actresses 表分支的注释）。
        final (tagSql, tagArgs) = slim
            ? actressSlimCategoryCondition('actresses.name', tag)
            : actressCategoryCondition('actresses.name', tag);
        args.addAll(tagArgs);
        conditions.add(tagSql);
      }
      if (useVideoTag) {
        if (slim) {
          args.addAll(slimTagMatchArgs(videoTag));
          conditions.add(actressSlimNameInTagSql('actresses.name'));
        } else {
          args.add(videoTag);
          conditions.add(actressNameInTagSql('actresses.name'));
        }
      }
      final where = conditions.isEmpty
          ? ''
          : 'WHERE ${conditions.join(' AND ')}';
      // 按名字去重计数（同一个人被拆成两行时只算一个）。
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM '
        '(SELECT name FROM actresses $where GROUP BY name)',
        args,
      );
      return (rows.first['c'] as num?)?.toInt() ?? 0;
    }
    if (className.isNotEmpty) return 0;
    final args = <Object?>[];
    final baseWhere =
        '${_sexWhere(sex, args)} AND ${_queryWhere(query, args)} '
        'AND ${_tagWhere(tag, args)}';
    var makerClause = '1 = 1';
    if (maker.isNotEmpty) {
      final (pred, predArgs) = actressMakerWorkPredicate(
        'w',
        maker,
        slim: false,
        oldWorks: true,
      );
      args.addAll(predArgs);
      makerClause =
          'EXISTS (SELECT 1 FROM works w '
          'WHERE w.person_id = persons.id AND $pred)';
    }
    final amateurClause =
        actressAmateurBucketExclusion(
          'display_name',
          query: query,
          maker: maker,
        ) ??
        '1 = 1';
    final where = '$baseWhere AND $makerClause AND $amateurClause';
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM persons WHERE $where',
      args,
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<List<ActressPerson>> allPersonsForRanking({
    required ActressSexFilter sex,
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 视频库没有排行名次/评分：按作品数倒序取前 500 人，走
      // listPersons 的视频库逻辑（同一份 SQL 与映射）。
      final cached = _rankingCache[sex];
      if (cached != null &&
          DateTime.now().difference(cached.savedAt) <
              const Duration(minutes: 5)) {
        return cached.persons;
      }
      final persons = await listPersons(
        sex: sex,
        sort: ActressSort.worksDesc,
        query: '',
        offset: 0,
        limit: 500,
      );
      _rankingCache[sex] = (persons: persons, savedAt: DateTime.now());
      return persons;
    }
    final args = <Object?>[];
    final rows = await db.query(
      'persons',
      // 榜单不收素人桶（归素人女友分类才出卡）。
      where:
          "${_sexWhere(sex, args)} AND display_name <> "
          "'$actressAmateurBucketName'",
      whereArgs: args,
    );
    final persons =
        await _withLiveWorksCounts(rows.map(_personFromRow).toList())
          ..sort(compareActressRank);
    return persons;
  }

  @override
  Future<void> setMissavRank(int personId, int rank) async {
    final db = await _open();
    // 视频库没有 persons 表（没有 missav_rank 列）：空操作。
    if (_videoLibraryMode) return;
    await db.rawUpdate(
      'UPDATE persons SET missav_rank = '
      'CASE WHEN missav_rank IS NULL OR ? < missav_rank THEN ? '
      'ELSE missav_rank END, updated_at = ? WHERE id = ?',
      [rank, rank, DateTime.now().millisecondsSinceEpoch, personId],
    );
  }

  @override
  Future<void> setWhosRank(int personId, int rank) async {
    final db = await _open();
    // 视频库没有 persons 表（没有 whos_rank 列）：空操作。
    if (_videoLibraryMode) return;
    await db.rawUpdate(
      'UPDATE persons SET whos_rank = '
      'CASE WHEN whos_rank IS NULL OR ? < whos_rank THEN ? '
      'ELSE whos_rank END, updated_at = ? WHERE id = ?',
      [rank, rank, DateTime.now().millisecondsSinceEpoch, personId],
    );
  }

  @override
  Future<void> setPersonAbout(int personId, Map<String, String> about) async {
    final clean = <String, String>{};
    for (final entry in about.entries) {
      if (actressTextBlocked(entry.key) || actressTextBlocked(entry.value)) {
        continue;
      }
      clean[entry.key] = entry.value;
    }
    if (clean.isEmpty) return;
    final db = await _open();
    // 视频库没有 persons 表（没有 about 列）：空操作。
    if (_videoLibraryMode) return;
    final rows = await db.query(
      'persons',
      columns: ['about'],
      where: 'id = ?',
      whereArgs: [personId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final merged = {...clean, ..._decodeAbout(rows.first['about'])};
    await db.update(
      'persons',
      {
        'about': jsonEncode(merged),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [personId],
    );
  }

  @override
  Future<List<ActressWork>> worksForPerson(
    int personId, {
    required int offset,
    required int limit,
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) => retryOnceOnClosedDb(
    () => _worksForPersonImpl(
      personId,
      offset: offset,
      limit: limit,
      category: category,
      videoTag: videoTag,
      categoryKeyword: categoryKeyword,
    ),
  );

  Future<List<ActressWork>> _worksForPersonImpl(
    int personId, {
    required int offset,
    required int limit,
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      final slim = await _isSlimLibrary(db);
      final useCategory = category != null && category.isNotEmpty;
      final useVideoTag = videoTag != null && videoTag.isNotEmpty;
      final useKeyword = categoryKeyword != null && categoryKeyword.isNotEmpty;
      if (useVideoTag && !slim && !await _hasVideoTagTable(db)) {
        return const [];
      }
      // 2026-11-21：先按 rowid 取这个人（主键，瞬时），再用 cate_id
      // 反查作品。原来一条大 JOIN（videos × video_actress × actresses）
      // 再 ORDER BY 排序，32 万视频的库在手机上点一下要转半天，
      // 看着就是「点了头像没作品」。
      final cateIds = await _videoCateIdsForPerson(db, personId);
      if (cateIds.isEmpty) return const [];
      final inList = _placeholders(cateIds.length);
      if (slim) {
        // 瘦身库形态：分类读 videos.category、标签读行内列、
        // 日期与站点列不存在（回空，详情页联网补）、没有
        // rowid（id 用番号哈希回填）；排序没有日期依据，按
        // 番号序（不冒充时间序）。
        final slimArgs = <Object?>[
          ...cateIds,
          ...actressWorkExclusionArgs(slim: true),
          if (useCategory) category,
          if (useKeyword) '%$categoryKeyword%',
          if (useVideoTag) ...slimTagMatchArgs(videoTag),
          limit,
          offset,
        ];
        final slimRows = await db.rawQuery(
          'SELECT 0 AS id, v.vod_id AS code_key, '
          'v.title AS title, '
          "'' AS date, '' AS site, '' AS cover_source, "
          'v.pic_url AS cover_url, '
          "COALESCE(v.category, '') AS category "
          'FROM videos v '
          'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
          'WHERE cate_id IN ($inList)) '
          'AND ${actressWorkExclusionSql(slim: true)} '
          'AND ${actressHasPlayLinkSql(slim: true)} '
          "${useCategory ? "AND COALESCE(v.category, '') = ? " : ''}"
          "${useKeyword ? "AND v.category IN (SELECT DISTINCT category "
                  "FROM videos WHERE category LIKE ?) " : ''}"
          '${useVideoTag ? 'AND ${slimTagMatchSql('v.tags')} ' : ''}'
          'ORDER BY v.vod_id ASC '
          'LIMIT ? OFFSET ?',
          slimArgs,
        );
        // 瘦身库站点列不存在：本页作品的站点来源从播放地址表
        // play_from 批量补（列表卡标题标那个站点，多来源全带）。
        final fromsById = <String, List<String>>{};
        if (slimRows.isNotEmpty) {
          final ids = [
            for (final row in slimRows) row['code_key']?.toString() ?? '',
          ];
          try {
            final urlRows = await db.rawQuery(
              'SELECT vod_id, play_from FROM video_play_urls '
              'WHERE vod_id IN (${_placeholders(ids.length)}) '
              "AND play_url LIKE 'http%' "
              'ORDER BY play_from ASC, play_url ASC',
              ids,
            );
            for (final row in urlRows) {
              final from = row['play_from']?.toString().trim() ?? '';
              if (from.isEmpty) continue;
              final list = fromsById.putIfAbsent(
                row['vod_id']?.toString() ?? '',
                () => [],
              );
              if (!list.contains(from)) list.add(from);
            }
          } catch (_) {
            // 来源补不到不挡作品列表，卡片不显来源。
          }
        }
        return [
          for (final row in slimRows)
            videoLibraryWorkFromRow(row, personId).copyWith(
              id: stableTextHash(row['code_key']?.toString() ?? ''),
              site:
                  (fromsById[row['code_key']?.toString() ?? ''] ??
                          const <String>[])
                      .firstOrNull ??
                  '',
              sites: fromsById[row['code_key']?.toString() ?? ''] ?? const [],
            ),
        ];
      }
      final args = <Object?>[
        ...cateIds,
        ...actressWorkExclusionArgs(slim: false),
        if (useCategory) category,
        if (useKeyword) ...['%$categoryKeyword%', '%$categoryKeyword%'],
        if (useVideoTag) videoTag,
        limit,
        offset,
      ];
      final rows = await db.rawQuery(
        'SELECT v.rowid AS id, v.vod_id AS code_key, '
        'v.title AS title, v.vod_pubdate AS date, '
        'v.vod_play_from AS site, v.vod_play_from AS cover_source, '
        'v.pic_url AS cover_url, '
        "COALESCE(vc.main_category, '') AS category "
        'FROM videos v '
        'LEFT JOIN video_category vc ON vc.vod_id = v.vod_id '
        'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
        'WHERE cate_id IN ($inList)) '
        'AND ${actressWorkExclusionSql(slim: false)} '
        'AND ${actressHasPlayLinkSql(slim: false, hasPlayUrlsTable: await _hasPlayUrlsTable(db))} '
        "${useCategory ? "AND COALESCE(vc.main_category, '') = ? " : ''}"
        "${useKeyword ? "AND (COALESCE(vc.main_category, '') LIKE ? "
                  "OR COALESCE(v.type_name, '') LIKE ?) " : ''}"
        "${useVideoTag ? 'AND EXISTS (SELECT 1 FROM video_tag vt '
                  'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?) ' : ''}"
        'ORDER BY v.vod_pubdate DESC, v.vod_id ASC '
        'LIMIT ? OFFSET ?',
        args,
      );
      return [for (final row in rows) videoLibraryWorkFromRow(row, personId)];
    }
    if (videoTag != null && videoTag.isNotEmpty) return const [];
    final useCategory = category != null && category.isNotEmpty;
    final useKeyword = categoryKeyword != null && categoryKeyword.isNotEmpty;
    final rows = await db.query(
      'works',
      where: [
        'person_id = ?',
        if (useCategory) 'category = ?',
        if (useKeyword) 'category LIKE ?',
      ].join(' AND '),
      whereArgs: [
        personId,
        if (useCategory) category,
        if (useKeyword) '%$categoryKeyword%',
      ],
      orderBy: 'id ASC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_workFromRow).toList();
  }

  @override
  Future<int> countWorks(
    int personId, {
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      final slim = await _isSlimLibrary(db);
      final useCategory = category != null && category.isNotEmpty;
      final useVideoTag = videoTag != null && videoTag.isNotEmpty;
      final useKeyword = categoryKeyword != null && categoryKeyword.isNotEmpty;
      if (useVideoTag && !slim && !await _hasVideoTagTable(db)) return 0;
      final cateIds = await _videoCateIdsForPerson(db, personId);
      if (cateIds.isEmpty) return 0;
      final inList = _placeholders(cateIds.length);
      if (slim) {
        // 与 worksForPerson 瘦身分支同一过滤口径。
        final slimArgs = <Object?>[
          ...cateIds,
          ...actressWorkExclusionArgs(slim: true),
          if (useCategory) category,
          if (useKeyword) '%$categoryKeyword%',
          if (useVideoTag) ...slimTagMatchArgs(videoTag),
        ];
        final slimRows = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM videos v '
          'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
          'WHERE cate_id IN ($inList)) '
          'AND ${actressWorkExclusionSql(slim: true)} '
          'AND ${actressHasPlayLinkSql(slim: true)} '
          "${useCategory ? "AND COALESCE(v.category, '') = ?" : ''}"
          "${useKeyword ? "AND v.category IN (SELECT DISTINCT category "
                  "FROM videos WHERE category LIKE ?)" : ''}"
          '${useVideoTag ? 'AND ${slimTagMatchSql('v.tags')}' : ''}',
          slimArgs,
        );
        return (slimRows.first['c'] as num?)?.toInt() ?? 0;
      }
      final args = <Object?>[
        ...cateIds,
        ...actressWorkExclusionArgs(slim: false),
        if (useCategory) category,
        if (useKeyword) ...['%$categoryKeyword%', '%$categoryKeyword%'],
        if (useVideoTag) videoTag,
      ];
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM videos v '
        'LEFT JOIN video_category vc ON vc.vod_id = v.vod_id '
        'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
        'WHERE cate_id IN ($inList)) '
        'AND ${actressWorkExclusionSql(slim: false)} '
        'AND ${actressHasPlayLinkSql(slim: false, hasPlayUrlsTable: await _hasPlayUrlsTable(db))} '
        "${useCategory ? "AND COALESCE(vc.main_category, '') = ?" : ''}"
        "${useKeyword ? "AND (COALESCE(vc.main_category, '') LIKE ? "
                  "OR COALESCE(v.type_name, '') LIKE ?)" : ''}"
        "${useVideoTag ? 'AND EXISTS (SELECT 1 FROM video_tag vt '
                  'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?)' : ''}",
        args,
      );
      return (rows.first['c'] as num?)?.toInt() ?? 0;
    }
    if (videoTag != null && videoTag.isNotEmpty) return 0;
    final useCategory = category != null && category.isNotEmpty;
    final useKeyword = categoryKeyword != null && categoryKeyword.isNotEmpty;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM works WHERE person_id = ?'
      '${useCategory ? ' AND category = ?' : ''}'
      '${useKeyword ? ' AND category LIKE ?' : ''}',
      [
        personId,
        if (useCategory) category,
        if (useKeyword) '%$categoryKeyword%',
      ],
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<List<String>> randomWorkCoverUrlsForPerson(
    int personId, {
    int limit = 5000,
  }) => retryOnceOnClosedDb(
    () => _randomWorkCoverUrlsForPersonImpl(personId, limit: limit),
  );

  Future<List<String>> _randomWorkCoverUrlsForPersonImpl(
    int personId, {
    required int limit,
  }) async {
    if (limit <= 0) return const [];
    final db = await _open();
    final seen = <String>{};
    final covers = <String>[];
    void collect(Iterable<Map<String, Object?>> rows) {
      for (final row in rows) {
        if (covers.length >= limit) return;
        final url = (row['cover_url'] ?? '').toString().trim();
        if (_isRotatingCoverUrl(url) && seen.add(url)) covers.add(url);
      }
    }

    if (_videoLibraryMode) {
      final slim = await _isSlimLibrary(db);
      final cateIds = await _videoCateIdsForPerson(db, personId);
      if (cateIds.isEmpty) return const [];
      final inList = _placeholders(cateIds.length);
      final hasPlayUrls = slim ? true : await _hasPlayUrlsTable(db);
      // 快速抽样（2026-12-21 用户令「素人怎么还没头像」定根）：
      // 素人关联 179440 部，旧写法对全集 DISTINCT + ORDER BY
      // RANDOM() + 逐行 EXISTS 播放链接，本机实测 11 秒、手机
      // 更慢，头像一直等不到查询回来。改两步：先只在
      // video_actress 的 cate_id 索引上随机抽 vod_id（实测
      // 0.08 秒），再按主键分批取这批作品的封面（播放链接
      // EXISTS 只查抽中行）；多抽三成抵封面空/无链接/同址
      // 重复，凑满 limit 即停。
      final sampleLimit = limit + (limit ~/ 3) + 30;
      final idRows = await db.rawQuery(
        'SELECT vod_id FROM video_actress '
        'WHERE cate_id IN ($inList) ORDER BY RANDOM() LIMIT ?',
        [...cateIds, sampleLimit],
      );
      final vodIds = [
        for (final row in idRows)
          if ((row['vod_id']?.toString() ?? '').isNotEmpty)
            row['vod_id'].toString(),
      ];
      const chunkSize = 400;
      for (
        var start = 0;
        start < vodIds.length && covers.length < limit;
        start += chunkSize
      ) {
        final chunk = vodIds.skip(start).take(chunkSize).toList();
        collect(
          await db.rawQuery(
            'SELECT v.pic_url AS cover_url FROM videos v '
            'WHERE v.vod_id IN (${_placeholders(chunk.length)}) '
            'AND ${actressWorkExclusionSql(slim: slim)} '
            'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: hasPlayUrls)} '
            "AND v.pic_url IS NOT NULL AND TRIM(v.pic_url) <> '' "
            "AND (v.pic_url LIKE 'http://%' OR v.pic_url LIKE 'https://%' "
            "OR v.pic_url LIKE 'data:image/%' OR v.pic_url LIKE 'proxy://%')",
            [...chunk, ...actressWorkExclusionArgs(slim: slim)],
          ),
        );
      }
    } else {
      collect(
        await db.rawQuery(
          'SELECT DISTINCT cover_url FROM works '
          'WHERE person_id = ? '
          "AND cover_url IS NOT NULL AND TRIM(cover_url) <> '' "
          "AND (cover_url LIKE 'http://%' OR cover_url LIKE 'https://%' "
          "OR cover_url LIKE 'data:image/%' OR cover_url LIKE 'proxy://%') "
          'ORDER BY RANDOM() LIMIT ?',
          [personId, limit],
        ),
      );
    }
    return _preferLoadableCoverHosts(covers);
  }

  @override
  Future<Set<String>> distinctWorkKeysForName(String name) async {
    final db = await _open();
    if (!_videoLibraryMode) return const {};
    final trimmed = name.trim();
    if (trimmed.isEmpty) return const {};
    try {
      if (await _isSlimLibrary(db)) {
        // 瘦身库没有双胞胎播放列：地址全在 video_play_urls，
        // 每部取第一条 http 地址（按来源名序，确定性）作去重
        // 键，与原口径「一部一个代表地址」同义。
        final slimRows = await db.rawQuery(
          'SELECT v.vod_id AS vod_id, '
          '(SELECT pu.play_url FROM video_play_urls pu '
          'WHERE pu.vod_id = v.vod_id '
          "AND pu.play_url LIKE 'http%' "
          'ORDER BY pu.play_from ASC, pu.play_url ASC LIMIT 1) '
          'AS play_url FROM videos v '
          'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
          'WHERE cate_id IN (SELECT cate_id FROM actresses '
          'WHERE name = ?)) '
          'AND ${actressWorkExclusionSql(slim: true)}',
          [trimmed, ...actressWorkExclusionArgs(slim: true)],
        );
        return {
          for (final row in slimRows)
            '${normalizeAvCode((row['vod_id'] ?? '').toString())}|'
                '${extractPlayUrl(row['play_url'])}',
        };
      }
      final rows = await db.rawQuery(
        'SELECT v.vod_id AS vod_id, v.m3u8_url AS m3u8_url, '
        'v.vod_play_url AS vod_play_url FROM videos v '
        'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
        'WHERE cate_id IN (SELECT cate_id FROM actresses '
        'WHERE name = ?)) '
        'AND ${actressWorkExclusionSql(slim: false)}',
        [trimmed, ...actressWorkExclusionArgs(slim: false)],
      );
      return {
        for (final row in rows)
          '${normalizeAvCode((row['vod_id'] ?? '').toString())}|'
              '${extractPlayUrl((row['m3u8_url']?.toString() ?? '').isNotEmpty ? row['m3u8_url'] : row['vod_play_url'])}',
      };
    } catch (_) {
      return const {};
    }
  }

  /// 全库一级分类（video_category.main_category，去重计数）：
  /// 多库勾选时列表页分类行取各库并集。只读查询，不写盘；
  /// 没有 video_category 表的库直接抛错，调用方跳过。
  @override
  Future<List<(String, int)>> dbCategories() async {
    final db = await _open();
    if (await _isSlimLibrary(db)) {
      // 瘦身库：分类就是 videos.category 行内列。
      final slimRows = await db.rawQuery(
        'SELECT category AS main_category, COUNT(*) AS c FROM videos '
        "WHERE category IS NOT NULL AND category <> '' "
        'GROUP BY category ORDER BY c DESC',
      );
      return [
        for (final row in slimRows)
          (row['main_category'].toString(), (row['c'] as num).toInt()),
      ];
    }
    final rows = await db.rawQuery(
      'SELECT main_category, COUNT(*) AS c FROM video_category '
      "WHERE main_category IS NOT NULL AND main_category <> '' "
      'GROUP BY main_category ORDER BY c DESC',
    );
    return [
      for (final row in rows)
        (row['main_category'].toString(), (row['c'] as num).toInt()),
    ];
  }

  /// 全库作品标签（video_tag.tag_name，去重计数，按作品数倒序）：
  /// 标签筛选底部弹窗的数据来源。只读查询，不写盘；没有 video_tag
  /// 表的库直接抛错，调用方跳过（与 dbCategories 同一口径）。
  /// 瘦身库没有 video_tag 表：标签在 videos.tags 行内文本里，
  /// 一次全量读出后在 Dart 侧拆分计数（标签总量约十万字节级，
  /// 一次聚合可接受；调用方本来就缓存这份清单）。
  @override
  Future<List<(String, int)>> dbTags() async {
    final db = await _open();
    // yk92 起瘦身库也有 video_tag 关联表：优先 GROUP BY 聚合，
    // 不把 72 万行 tags 拉回 Dart 拆分计数（2026-12-22 闪退
    // 反馈：进女优库即全量聚合与预览/更新叠峰值）。无表旧库
    // 分块扫行内 tags 并让出事件循环，不整表物化。
    if (await _isSlimLibrary(db) && !await _hasVideoTagTable(db)) {
      final counts = <String, int>{};
      var offset = 0;
      while (true) {
        final slimRows = await db.rawQuery(
          'SELECT tags FROM videos '
          "WHERE tags IS NOT NULL AND tags <> '' "
          'ORDER BY rowid LIMIT 5000 OFFSET ?',
          [offset],
        );
        if (slimRows.isEmpty) break;
        offset += slimRows.length;
        for (final row in slimRows) {
          final text = row['tags']?.toString() ?? '';
          for (final part in text.split('|')) {
            final tag = part.trim();
            if (tag.isEmpty) continue;
            counts[tag] = (counts[tag] ?? 0) + 1;
          }
        }
        if (slimRows.length < 5000) break;
        await Future<void>.delayed(Duration.zero);
      }
      final entries = counts.entries.toList()
        ..sort((a, b) {
          final byCount = b.value.compareTo(a.value);
          return byCount != 0 ? byCount : a.key.compareTo(b.key);
        });
      return [for (final e in entries) (e.key, e.value)];
    }
    final rows = await db.rawQuery(
      'SELECT tag_name, COUNT(*) AS c FROM video_tag '
      "WHERE tag_name IS NOT NULL AND tag_name <> '' "
      'GROUP BY tag_name ORDER BY c DESC',
    );
    return [
      for (final row in rows)
        (row['tag_name'].toString(), (row['c'] as num).toInt()),
    ];
  }

  @override
  Future<List<({String name, int count})>> workCategories(int personId) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 2026-11-22 加载优化：先按 rowid 取同名 cate_id（已索引，
      // 见 _videoCateIdsOf），再与 worksForPerson 同形走
      // IN (SELECT vod_id FROM video_actress …) 取分类。
      // 原来的 videos × video_actress × actresses 三表 JOIN 再
      // GROUP BY，34 万行库上实测 0.9~6.3 秒、抖动大，详情页首屏
      // 被它堵住一直转圈；改后同量级实测 0.02 秒（热缓存）。
      final cateIds = await _videoCateIdsForPerson(db, personId);
      if (cateIds.isEmpty) return const [];
      final inList = _placeholders(cateIds.length);
      if (await _isSlimLibrary(db)) {
        // 瘦身库：分类读 videos.category 行内列。
        final slimRows = await db.rawQuery(
          "SELECT COALESCE(v.category, '') AS name, "
          'COUNT(*) AS c FROM videos v '
          'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
          'WHERE cate_id IN ($inList)) '
          'AND ${actressWorkExclusionSql(slim: true)} '
          'AND ${actressHasPlayLinkSql(slim: true)} '
          "AND COALESCE(v.category, '') <> '' "
          "GROUP BY COALESCE(v.category, '') "
          'ORDER BY c DESC, name ASC',
          [...cateIds, ...actressWorkExclusionArgs(slim: true)],
        );
        return [
          for (final row in slimRows)
            (
              name: (row['name'] as String?) ?? '',
              count: (row['c'] as num?)?.toInt() ?? 0,
            ),
        ];
      }
      final rows = await db.rawQuery(
        "SELECT COALESCE(vc.main_category, '') AS name, "
        'COUNT(*) AS c FROM videos v '
        'LEFT JOIN video_category vc ON vc.vod_id = v.vod_id '
        'WHERE v.vod_id IN (SELECT vod_id FROM video_actress '
        'WHERE cate_id IN ($inList)) '
        'AND ${actressWorkExclusionSql(slim: false)} '
        'AND ${actressHasPlayLinkSql(slim: false, hasPlayUrlsTable: await _hasPlayUrlsTable(db))} '
        "AND COALESCE(vc.main_category, '') <> '' "
        // GROUP BY 必须写完整表达式：写别名 name 有歧义（actresses
        // 表也有 name 列），SQLite 会按人名分组、全并成一组。
        "GROUP BY COALESCE(vc.main_category, '') "
        'ORDER BY c DESC, name ASC',
        [...cateIds, ...actressWorkExclusionArgs(slim: false)],
      );
      return [
        for (final row in rows)
          (
            name: (row['name'] as String?) ?? '',
            count: (row['c'] as num?)?.toInt() ?? 0,
          ),
      ];
    }
    final rows = await db.rawQuery(
      'SELECT category AS name, COUNT(*) AS c FROM works '
      'WHERE person_id = ? AND category <> \'\' '
      'GROUP BY category ORDER BY c DESC, category ASC',
      [personId],
    );
    return [
      for (final row in rows)
        (
          name: (row['name'] as String?) ?? '',
          count: (row['c'] as num?)?.toInt() ?? 0,
        ),
    ];
  }

  Future<void> _refreshWorksCount(
    DatabaseExecutor executor,
    int personId,
  ) async {
    await executor.rawUpdate(
      'UPDATE persons SET works_count = '
      '(SELECT COUNT(*) FROM works WHERE person_id = ?) WHERE id = ?',
      [personId, personId],
    );
  }

  /// 读数口径（2026-11-20 计数修复）：列表卡片与详情头顶的
  /// worksCount 一律以 works 表实时行数为准——单次聚合查询覆盖
  /// 本批全部人，覆盖掉 persons.works_count 缓存列的值。
  /// 缓存列仍由各写路径维护、只供 SQL 排序用；显示数与
  /// countWorks() 从此永远是同一份数，不存在“列表一个数、
  /// 详情另一个数”。
  Future<List<ActressPerson>> _withLiveWorksCounts(
    List<ActressPerson> persons,
  ) async {
    if (persons.isEmpty) return persons;
    final db = await _open();
    final ids = persons.map((person) => person.localId).toList();
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows = await db.rawQuery(
      'SELECT person_id, COUNT(*) AS c FROM works '
      'WHERE person_id IN ($placeholders) GROUP BY person_id',
      ids,
    );
    final counts = <int, int>{
      for (final row in rows)
        (row['person_id'] as num).toInt(): (row['c'] as num).toInt(),
    };
    return [
      for (final person in persons)
        person.copyWith(worksCount: counts[person.localId] ?? 0),
    ];
  }

  /// 视频库模式：按 actresses.rowid 取女优名（upsertWorks /
  /// attachCover / updateWorkPlayLink 链 video_actress 用）。
  /// 找不到返回 ''（不链、不新建人）。
  Future<String> _videoLibraryActressName(
    DatabaseExecutor exec,
    int personId,
  ) async {
    final rows = await exec.query(
      'actresses',
      columns: ['name'],
      where: 'rowid = ?',
      whereArgs: [personId],
      limit: 1,
    );
    if (rows.isEmpty) return '';
    return (rows.first['name'] as String?) ?? '';
  }

  /// 视频库单条合并（在调用方开的事务/执行器上跑）：按 vod_id 认行。
  /// 安全底线：只 INSERT 新视频行与 UPDATE 播放地址，绝不 DELETE
  /// 任何行；已有行的标题/日期/分类不动（播放地址更新时标题/封面
  /// 只在新值非空时才换；新地址为空时不换地址、不拿空值盖已有地址，
  /// 只补空标题/封面）。
  /// 返回 true = 写了行（新建或更新），false = 跳过。
  Future<bool> _mergeVideoEntry(
    DatabaseExecutor exec,
    VideoLibraryEntry entry,
  ) async {
    final vodId = entry.vodId.trim();
    if (vodId.isEmpty) return false;
    final rows = await exec.query(
      'videos',
      columns: ['vod_play_url', 'title', 'pic_url'],
      where: 'vod_id = ?',
      whereArgs: [vodId],
      limit: 1,
    );
    final playUrl = entry.playUrl.trim();
    if (rows.isEmpty) {
      // 新行：INSERT videos + video_category。分类空就写 NULL
      //（真库里空分类就是 NULL；写空串 '' 的话 COALESCE 认不出
      // 空、回落不到 type_name）。
      await exec.insert('videos', {
        'vod_id': vodId,
        'title': entry.title,
        'pic_url': entry.picUrl,
        'm3u8_url': playUrl,
        'vod_remarks': entry.remarks,
        'vod_pubdate': entry.pubdate,
        'vod_area': entry.area,
        'vod_year': entry.year,
        'vod_content': entry.content,
        'vod_play_from': entry.playFrom,
        'vod_play_url': playUrl,
        'type_name': entry.typeName,
      });
      await exec.insert('video_category', {
        'vod_id': vodId,
        'main_category': entry.category.trim().isEmpty ? null : entry.category,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await _linkVideoActress(exec, vodId, entry.actressName);
      return true;
    }
    final existing = rows.first;
    final existingPlayUrl = (existing['vod_play_url'] as String?) ?? '';
    final action = videoLibraryMergeAction(existingPlayUrl, playUrl);
    if (action == VideoLibraryMergeAction.update) {
      // 地址不同：只换播放地址（m3u8_url 与 vod_play_url 两列同值，
      // 一起换）；标题/封面只在新值非空时才换；分类不动。
      final updates = <String, Object?>{
        'm3u8_url': playUrl,
        'vod_play_url': playUrl,
      };
      final newTitle = entry.title.trim();
      if (newTitle.isNotEmpty) updates['title'] = newTitle;
      final newPic = entry.picUrl.trim();
      if (newPic.isNotEmpty) updates['pic_url'] = newPic;
      await exec.update(
        'videos',
        updates,
        where: 'vod_id = ?',
        whereArgs: [vodId],
      );
      await _linkVideoActress(exec, vodId, entry.actressName);
      return true;
    }
    // skip：地址相同，或新地址为空。只补空标题/封面（已有值不动，
    // 地址不动、分类不动）。
    final fillUpdates = <String, Object?>{};
    final existingTitle = (existing['title'] as String?) ?? '';
    final newTitle = entry.title.trim();
    if (existingTitle.isEmpty && newTitle.isNotEmpty) {
      fillUpdates['title'] = newTitle;
    }
    final existingPic = (existing['pic_url'] as String?) ?? '';
    final newPic = entry.picUrl.trim();
    if (existingPic.isEmpty && newPic.isNotEmpty) {
      fillUpdates['pic_url'] = newPic;
    }
    if (fillUpdates.isNotEmpty) {
      await exec.update(
        'videos',
        fillUpdates,
        where: 'vod_id = ?',
        whereArgs: [vodId],
      );
      return true;
    }
    return false;
  }

  /// video_actress 链接：按女优名精确匹配 actresses.name 取
  /// cate_id，找到了才插链接（INSERT OR IGNORE，(vod_id, cate_id)
  /// 复合主键去重）；找不到不插、不新建女优行（不往 actresses
  /// 里造人，免得脏数据）。whos 条目没女优名，不进这里。
  Future<void> _linkVideoActress(
    DatabaseExecutor exec,
    String vodId,
    String actressName,
  ) async {
    final name = actressName.trim();
    if (name.isEmpty) return;
    final rows = await exec.query(
      'actresses',
      columns: ['cate_id'],
      where: 'name = ?',
      whereArgs: [name],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final cateId = (rows.first['cate_id'] as String?) ?? '';
    if (cateId.isEmpty) return;
    await exec.insert('video_actress', {
      'vod_id': vodId,
      'cate_id': cateId,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// 视频库模式：把条目按合并规则写进 videos / video_category
  ///（主入口，供现爬/同步的镜像调）。一批一个事务，原子写；
  /// 失败时整批回滚、调用方重试（json 影子文件已落盘，数据不丢）。
  /// 普通模式下是空操作。
  @override
  Future<void> upsertVideoEntries(List<VideoLibraryEntry> entries) async {
    if (entries.isEmpty) return;
    final db = await _open();
    if (!_videoLibraryMode) return;
    // 瘦身库守卫：合并写路按全列写 videos（m3u8_url 等列瘦身
    // 格式根本没有），且瘦身工作库在本树按只读用——写路在瘦
    // 身库上整批跳过，不许撞缺列炸掉调用方（现爬/同步镜像的
    // json 影子文件已落盘，数据不丢）。
    if (await _isSlimLibrary(db)) return;
    await db.transaction((txn) async {
      for (final entry in entries) {
        await _mergeVideoEntry(txn, entry);
      }
    });
  }

  @override
  Future<void> upsertWorks(
    int personId,
    List<RosterFilm> films, {
    String coverSource = 'whos',
    String site = '',
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 瘦身库守卫：同 upsertVideoEntries（全列写路在瘦身格
      // 式上不成立，整批跳过）。
      if (await _isSlimLibrary(db)) return;
      // 视频库模式：RosterFilm 没有播放地址，只合元数据进 videos
      //（按 vod_id 认行，新行插 videos + video_category，旧行只补
      // 空标题/封面）；播放地址不动（空地址不盖已有地址），留给
      // updateWorkPlayLink / attachCover 补。女优名按 personId
      //（actresses.rowid）取到后才链 video_actress。
      final actressName = await _videoLibraryActressName(db, personId);
      await db.transaction((txn) async {
        for (final film in films) {
          if (actressTextBlocked(film.code) || actressTextBlocked(film.title)) {
            continue;
          }
          final vodId = videoLibraryVodId(film.code);
          if (vodId.isEmpty) continue;
          await _mergeVideoEntry(txn, (
            vodId: vodId,
            title: film.title,
            picUrl: film.coverUrl,
            playUrl: '',
            remarks: '',
            pubdate: film.date,
            area: '',
            year: '',
            content: '',
            playFrom: site,
            typeName: film.category,
            category: film.category,
            actressName: actressName,
          ));
        }
      });
      return;
    }
    await db.transaction((txn) async {
      for (final film in films) {
        if (actressTextBlocked(film.code) || actressTextBlocked(film.title)) {
          continue;
        }
        final codeKey = film.codeKey;
        final titleKey = film.titleKey;
        if (codeKey.isEmpty && titleKey.isEmpty) continue;
        final codeDisplay = film.code.trim();
        final title = film.title.trim();
        // 同步时已取到的封面（whos XOR 开关打开时、MissAV 人物页
        // 直取）：只在新建行时写入；开关关闭/无图时三字段恒为空。
        // 封面来源站按调用方传入的 [coverSource] 写，不再写死。
        final coverFields = film.coverUrl.isEmpty || coverSource.isEmpty
            ? const <String, Object?>{}
            : <String, Object?>{
                'cover_source': coverSource,
                'cover_drama_id': film.detailUrl,
                'cover_url': film.coverUrl,
              };
        // 去重键是（人，站，番号/标题）：同站同番号冲突即丢弃，
        // 换站同番号不冲突，各留一条。
        if (codeKey.isNotEmpty) {
          await txn.insert('works', {
            'person_id': personId,
            'code_key': codeKey,
            'title_key': titleKey,
            'site': site,
            'code_display': codeDisplay,
            'title': title == codeDisplay ? '' : title,
            'date': film.date.trim(),
            'category': film.category,
            ...coverFields,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        } else {
          await txn.insert('works', {
            'person_id': personId,
            'code_key': '',
            'title_key': titleKey,
            'site': site,
            'code_display': '',
            'title': title,
            'date': film.date.trim(),
            'category': film.category,
            ...coverFields,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        // 分类回填：这部已在库里（同步先写了空分类的行、或旧库行）、
        // 本次带真实分类时，只把空分类补上；已有分类的行不动，
        // 不覆盖。老用户库里的旧行下次镜像经过时自动补上分类。
        if (film.category.isNotEmpty) {
          if (codeKey.isNotEmpty) {
            await txn.rawUpdate(
              'UPDATE works SET category = ? WHERE person_id = ? '
              'AND site = ? AND code_key = ? AND category = \'\'',
              [film.category, personId, site, codeKey],
            );
          } else {
            await txn.rawUpdate(
              'UPDATE works SET category = ? WHERE person_id = ? '
              'AND site = ? AND code_key = \'\' AND title_key = ? '
              'AND category = \'\'',
              [film.category, personId, site, titleKey],
            );
          }
        }
      }
      await _refreshWorksCount(txn, personId);
    });
  }

  @override
  Future<bool> updateWorkPlayLink({
    required int personId,
    required String site,
    required String codeKey,
    required String titleKey,
    String title = '',
    String date = '',
    required String coverSource,
    required String coverDramaId,
    required String coverUrl,
  }) async {
    if (codeKey.isEmpty && titleKey.isEmpty) return false;
    final db = await _open();
    if (_videoLibraryMode) {
      // 瘦身库守卫：同 upsertVideoEntries（写不进瘦身格式，
      // 如实回 false 表示没写成，不许炸）。
      if (await _isSlimLibrary(db)) return false;
      // 视频库模式：按 vod_id 认行，把播放地址写进 videos。
      // coverDramaId 在镜像里装的就是播放直链（http 开头才认
      // 作地址，否则不换地址）；番号从 codeKey 还原横杠。
      final vodId = videoLibraryVodId(codeKey);
      if (vodId.isEmpty) return false;
      final playUrl = coverDramaId.startsWith('http') ? coverDramaId : '';
      final actressName = await _videoLibraryActressName(db, personId);
      var wrote = false;
      await db.transaction((txn) async {
        wrote = await _mergeVideoEntry(txn, (
          vodId: vodId,
          title: title,
          picUrl: coverUrl,
          playUrl: playUrl,
          remarks: '',
          pubdate: date,
          area: '',
          year: '',
          content: '',
          playFrom: site,
          typeName: '',
          category: '',
          actressName: actressName,
        ));
      });
      return wrote;
    }
    final values = <String, Object?>{
      'cover_source': coverSource,
      'cover_drama_id': coverDramaId,
      'cover_url': coverUrl,
    };
    // 标题/日期只在调用方给了非空值时才换（不拿空值盖掉已有标题）。
    if (title.isNotEmpty) values['title'] = title;
    if (date.isNotEmpty) values['date'] = date;
    final changed = codeKey.isNotEmpty
        ? await db.update(
            'works',
            values,
            where: 'person_id = ? AND site = ? AND code_key = ?',
            whereArgs: [personId, site, codeKey],
          )
        : await db.update(
            'works',
            values,
            where:
                'person_id = ? AND site = ? AND code_key = \'\' '
                'AND title_key = ?',
            whereArgs: [personId, site, titleKey],
          );
    return changed > 0;
  }

  @override
  Future<List<bool>> updateWorkPlayLinks({
    required int personId,
    required List<WorkPlayLinkUpdate> updates,
  }) async {
    if (updates.isEmpty) return const [];
    final db = await _open();
    if (_videoLibraryMode) {
      // 瘦身库守卫：同 upsertVideoEntries（逐条回 false）。
      if (await _isSlimLibrary(db)) {
        return [for (final _ in updates) false];
      }
      // 视频库模式：批量按 vod_id 认行写 videos（一个事务）。
      final actressName = await _videoLibraryActressName(db, personId);
      final results = <bool>[];
      await db.transaction((txn) async {
        for (final u in updates) {
          if (u.codeKey.isEmpty && u.titleKey.isEmpty) {
            results.add(false);
            continue;
          }
          final vodId = videoLibraryVodId(u.codeKey);
          if (vodId.isEmpty) {
            results.add(false);
            continue;
          }
          final playUrl = u.coverDramaId.startsWith('http')
              ? u.coverDramaId
              : '';
          results.add(
            await _mergeVideoEntry(txn, (
              vodId: vodId,
              title: u.title,
              picUrl: u.coverUrl,
              playUrl: playUrl,
              remarks: '',
              pubdate: u.date,
              area: '',
              year: '',
              content: '',
              playFrom: u.site,
              typeName: '',
              category: '',
              actressName: actressName,
            )),
          );
        }
      });
      return results;
    }
    final results = <bool>[];
    // 多条更新只开一个事务：逐条调时每条一个事务、每次提交都要
    // 落盘（约 95ms/条）；批量后约 0.9ms/条。
    await db.transaction((txn) async {
      for (final u in updates) {
        if (u.codeKey.isEmpty && u.titleKey.isEmpty) {
          results.add(false);
          continue;
        }
        final values = <String, Object?>{
          'cover_source': u.coverSource,
          'cover_drama_id': u.coverDramaId,
          'cover_url': u.coverUrl,
        };
        if (u.title.isNotEmpty) values['title'] = u.title;
        if (u.date.isNotEmpty) values['date'] = u.date;
        final changed = u.codeKey.isNotEmpty
            ? await txn.update(
                'works',
                values,
                where: 'person_id = ? AND site = ? AND code_key = ?',
                whereArgs: [personId, u.site, u.codeKey],
              )
            : await txn.update(
                'works',
                values,
                where:
                    'person_id = ? AND site = ? AND code_key = \'\' '
                    'AND title_key = ?',
                whereArgs: [personId, u.site, u.titleKey],
              );
        results.add(changed > 0);
      }
    });
    return results;
  }

  @override
  Future<void> attachCover({
    required int personId,
    required String codeKey,
    required String titleKey,
    String codeDisplay = '',
    String title = '',
    String date = '',
    required String coverSource,
    required String coverDramaId,
    required String coverUrl,
    bool insertIfMissing = true,
    String site = '',
  }) async {
    if (actressTextBlocked(title) || actressTextBlocked(codeDisplay)) return;
    if (codeKey.isEmpty && titleKey.isEmpty) return;
    final db = await _open();
    if (_videoLibraryMode) {
      // 瘦身库守卫：同 upsertVideoEntries（补封面也走全列合
      // 并写路，瘦身格式上不成立，跳过不炸）。
      if (await _isSlimLibrary(db)) return;
      // 视频库模式：只补封面（pic_url）与元数据，不碰播放地址
      //（attachCover 没有播放地址；coverDramaId 是剧集 id，
      // 不是直链）。番号优先用 codeDisplay（带横杠原番号），
      // 没有时用 codeKey 还原。行不存在且不允许新增时只补已有行；
      // 允许新增时插一行（空地址，地址留给现爬/取流补）。
      final vodId = videoLibraryVodId(
        codeDisplay.isNotEmpty ? codeDisplay : codeKey,
      );
      if (vodId.isEmpty) return;
      if (!insertIfMissing) {
        final existing = await db.query(
          'videos',
          columns: ['vod_id'],
          where: 'vod_id = ?',
          whereArgs: [vodId],
          limit: 1,
        );
        if (existing.isEmpty) return;
      }
      final actressName = await _videoLibraryActressName(db, personId);
      await db.transaction((txn) async {
        await _mergeVideoEntry(txn, (
          vodId: vodId,
          title: title,
          picUrl: coverUrl,
          playUrl: '',
          remarks: '',
          pubdate: date,
          area: '',
          year: '',
          content: '',
          playFrom: site,
          typeName: '',
          category: '',
          actressName: actressName,
        ));
      });
      return;
    }
    await db.transaction((txn) async {
      // 1）同站行优先：按（人，站，番号/标题）查。
      // 序号前缀兼容（2026-11-29）：番号按等价键集合匹配——存量
      // 行键与传入键写法不同（带/不带序号前缀）也认同一行，
      // 不再另起一行。
      final matchKeys = avCodeMatchKeys(codeKey).toList();
      final keyMarks = List.filled(matchKeys.length, '?').join(',');
      final where = codeKey.isNotEmpty
          ? 'person_id = ? AND site = ? AND code_key IN ($keyMarks)'
          : 'person_id = ? AND site = ? AND code_key = \'\' AND title_key = ?';
      final whereArgs = <Object?>[
        personId,
        site,
        if (codeKey.isNotEmpty) ...matchKeys else titleKey,
      ];
      final sameSite = await txn.query(
        'works',
        where: where,
        whereArgs: whereArgs,
        limit: 1,
      );
      if (sameSite.isNotEmpty) {
        final row = _workFromRow(sameSite.first);
        final updates = <String, Object?>{
          if (row.coverUrl.isEmpty) 'cover_source': coverSource,
          if (row.coverUrl.isEmpty) 'cover_drama_id': coverDramaId,
          if (row.coverUrl.isEmpty) 'cover_url': coverUrl,
          if (row.title.isEmpty && title.isNotEmpty) 'title': title,
          if (row.date.isEmpty && date.isNotEmpty) 'date': date,
        };
        // 行已完整时不发空 UPDATE（空 SET 是 SQL 语法错）。
        if (updates.isNotEmpty) {
          await txn.update(
            'works',
            updates,
            where: 'id = ?',
            whereArgs: [row.id],
          );
        }
        await _refreshWorksCount(txn, personId);
        return;
      }
      // 2）同站没有：退到该番号任意站的行，只补封面，不挪行、
      // 不改标题与日期（那是别站行的字段）。
      final anyWhere = codeKey.isNotEmpty
          ? 'person_id = ? AND code_key IN ($keyMarks)'
          : 'person_id = ? AND code_key = \'\' AND title_key = ?';
      final anyArgs = <Object?>[
        personId,
        if (codeKey.isNotEmpty) ...matchKeys else titleKey,
      ];
      final anySite = await txn.query(
        'works',
        where: anyWhere,
        whereArgs: anyArgs,
        limit: 1,
      );
      if (anySite.isNotEmpty) {
        final row = _workFromRow(anySite.first);
        if (row.site.isEmpty) {
          // 旧库行没记站（站未知）：认领到本次命中站名下，封面/
          // 标题/日期只补空位，不新增第二行（名字路只附已有行）。
          final updates = <String, Object?>{
            'site': site,
            if (row.coverUrl.isEmpty) 'cover_source': coverSource,
            if (row.coverUrl.isEmpty) 'cover_drama_id': coverDramaId,
            if (row.coverUrl.isEmpty) 'cover_url': coverUrl,
            if (row.title.isEmpty && title.isNotEmpty) 'title': title,
            if (row.date.isEmpty && date.isNotEmpty) 'date': date,
          };
          await txn.update(
            'works',
            updates,
            where: 'id = ?',
            whereArgs: [row.id],
          );
        } else {
          if (row.coverUrl.isEmpty) {
            await txn.update(
              'works',
              {
                'cover_source': coverSource,
                'cover_drama_id': coverDramaId,
                'cover_url': coverUrl,
              },
              where: 'id = ?',
              whereArgs: [row.id],
            );
          }
          // 找到的行站 ≠ 传入站且允许新增时，按传入站新增一行：
          // 同番号两站各留一条，各算一条可播线路。
          if (insertIfMissing && site.isNotEmpty && row.site != site) {
            await txn.insert('works', {
              'person_id': personId,
              'code_key': codeKey,
              'title_key': titleKey,
              'site': site,
              'code_display': codeDisplay,
              'title': title,
              'date': date,
              'cover_source': coverSource,
              'cover_drama_id': coverDramaId,
              'cover_url': coverUrl,
              'from_cross_site': 1,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
        }
        await _refreshWorksCount(txn, personId);
        return;
      }
      // 3）无行：按 insertIfMissing 决定是否按传入站新增一行。
      if (!insertIfMissing) return;
      await txn.insert('works', {
        'person_id': personId,
        'code_key': codeKey,
        'title_key': titleKey,
        'site': site,
        'code_display': codeDisplay,
        'title': title,
        'date': date,
        'cover_source': coverSource,
        'cover_drama_id': coverDramaId,
        'cover_url': coverUrl,
        'from_cross_site': 1,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await _refreshWorksCount(txn, personId);
    });
  }

  /// 视频库模式下某名册源对应的 cate_id 前缀（名册补新人才有；
  /// 原库 29237 行的 cate_id 是名字本身，无前缀）。
  String _videoLibraryCatePrefix(ActressRosterSourceId source) =>
      switch (source) {
        ActressRosterSourceId.whos => 'whos:',
        ActressRosterSourceId.chaoliu => 'mjv:',
        ActressRosterSourceId.missav => 'missav:',
      };

  @override
  Future<List<ActressPerson>> personsPendingFilms(
    ActressRosterSourceId source,
  ) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 瘦身库：作品阶段的落点 upsertWorks 在瘦身库上是守卫
      // 跳过的，这份待取名单回空——不然同步链会对着只读瘦身
      // 库空转，且本查询按 rowid 取人、瘦身库根本没有 rowid。
      if (await _isSlimLibrary(db)) return const [];
      // 视频库模式：待取作品 = 该源新补的人（cate_id 有来源前缀）
      // 且 video_actress 里一条作品链接都没有。作品阶段取到后
      // 经 upsertWorks 写进 videos 并链上（再跑时就不再待取）。
      // 原库无前缀的人不归任何一源的作品阶段管（走现爬补作品）。
      final prefix = _videoLibraryCatePrefix(source);
      final rows = await db.rawQuery(
        'SELECT a.rowid AS id, a.name AS display_name, '
        'a.cate_id AS cate_id, a.avatar AS avatar_url, '
        '0 AS works_count FROM actresses a '
        'WHERE a.cate_id LIKE ? '
        'AND NOT EXISTS (SELECT 1 FROM video_actress va '
        'WHERE va.cate_id = a.cate_id) '
        'ORDER BY a.rowid ASC',
        ['$prefix%'],
      );
      return rows.map(videoLibraryPersonFromRow).toList();
    }
    final column = _sourceIdColumn(source);
    final rows = await db.query(
      'persons',
      where:
          "$column <> '' AND NOT EXISTS (SELECT 1 FROM source_films f "
          'WHERE f.person_id = persons.id AND f.source = ? '
          'AND f.synced_at IS NOT NULL)',
      whereArgs: [_sourceName(source)],
      orderBy: 'id ASC',
    );
    return rows.map(_personFromRow).toList();
  }

  @override
  Future<List<ActressPerson>> personsNeedingFilmsRepair(
    ActressRosterSourceId source,
  ) async {
    final db = await _open();
    // 视频库没有 source_films 记账：没作品的人已在待取清单里，
    // 修复集恒为空（不重复取）。
    if (_videoLibraryMode) return const [];
    final column = _sourceIdColumn(source);
    final rows = await db.query(
      'persons',
      where:
          "$column <> '' AND EXISTS (SELECT 1 FROM source_films f "
          'WHERE f.person_id = persons.id AND f.source = ? '
          'AND f.synced_at IS NOT NULL) '
          'AND NOT EXISTS (SELECT 1 FROM works w '
          'WHERE w.person_id = persons.id)',
      whereArgs: [_sourceName(source)],
      orderBy: 'id ASC',
    );
    return rows.map(_personFromRow).toList();
  }

  @override
  Future<({int done, int total})> filmsProgress(
    ActressRosterSourceId source,
  ) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 视频库模式：total = 该源的人数（cate_id 前缀计），
      // done = 其中已有作品链接的人数（进度条不显示 0/0）。
      final prefix = _videoLibraryCatePrefix(source);
      final totalRows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM actresses WHERE cate_id LIKE ?',
        ['$prefix%'],
      );
      final doneRows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM actresses a '
        'WHERE a.cate_id LIKE ? '
        'AND EXISTS (SELECT 1 FROM video_actress va '
        'WHERE va.cate_id = a.cate_id)',
        ['$prefix%'],
      );
      return (
        done: (doneRows.first['c'] as num?)?.toInt() ?? 0,
        total: (totalRows.first['c'] as num?)?.toInt() ?? 0,
      );
    }
    final column = _sourceIdColumn(source);
    final totalRows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM persons WHERE $column <> \'\'',
    );
    final doneRows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM source_films '
      'WHERE source = ? AND synced_at IS NOT NULL',
      [_sourceName(source)],
    );
    return (
      done: (doneRows.first['c'] as num?)?.toInt() ?? 0,
      total: (totalRows.first['c'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<void> markFilmsState(
    int personId,
    ActressRosterSourceId source, {
    required bool ok,
  }) async {
    final db = await _open();
    // 视频库没有 source_films/persons 表：空操作。
    if (_videoLibraryMode) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      await txn.insert('source_films', {
        'person_id': personId,
        'source': _sourceName(source),
        'synced_at': ok ? now : null,
        'failed': ok ? 0 : 1,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (ok) {
        await txn.rawUpdate(
          'UPDATE persons SET films_synced_at = ? WHERE id = ? '
          'AND films_synced_at IS NULL',
          [now, personId],
        );
      }
    });
  }

  @override
  Future<void> markEnriched(int personId) async {
    final db = await _open();
    // 视频库没有 persons 表（没有 enriched_at 列）：空操作。
    if (_videoLibraryMode) return;
    await db.update(
      'persons',
      {'enriched_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [personId],
    );
  }

  @override
  Future<List<ActressPerson>> personsAfterId({
    required int afterId,
    required int limit,
  }) async {
    final db = await _open();
    if (_videoLibraryMode) {
      // 全站叠加逐人轮询：rowid 大于 afterId 的前 limit 人，
      // 按 rowid 升序（与列表排序无关，断点即最后一人 rowid）。
      final slim = await _isSlimLibrary(db);
      final rows = await db.rawQuery(
        'SELECT a.rowid AS id, a.name AS display_name, '
        'a.cate_id AS cate_id, a.avatar AS avatar_url, '
        '(SELECT COUNT(DISTINCT v.vod_id) FROM actresses a2 '
        'JOIN video_actress va ON va.cate_id = a2.cate_id '
        'JOIN videos v ON v.vod_id = va.vod_id '
        'WHERE a2.name = a.name '
        'AND ${actressWorkExclusionSql(slim: slim)} '
        'AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db))}) '
        'AS works_count '
        'FROM actresses a '
        'WHERE a.rowid > ? '
        'ORDER BY a.rowid ASC LIMIT ?',
        [...actressWorkExclusionArgs(slim: slim), afterId, limit],
      );
      return rows.map(videoLibraryPersonFromRow).toList();
    }
    final rows = await db.query(
      'persons',
      where: 'id > ?',
      whereArgs: [afterId],
      orderBy: 'id ASC',
      limit: limit,
    );
    return rows.map(_personFromRow).toList();
  }

  @override
  Future<ActressSyncCheckpoint?> stackingCheckpoint() async {
    final db = await _open();
    // 视频库没有 sync_state 表：叠加断点恒为空。
    if (_videoLibraryMode) return null;
    final rows = await db.query(
      'sync_state',
      where: 'source = ? AND phase = ?',
      whereArgs: [
        actressStackingCheckpointSource,
        actressStackingCheckpointPhase,
      ],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return ActressSyncCheckpoint(
      source: row['source'] as String,
      phase: row['phase'] as String,
      cursor: (row['cursor'] as String?) ?? '',
      total: (row['total'] as num?)?.toInt() ?? 0,
      finished: (row['finished'] as num?)?.toInt() == 1,
      error: (row['error'] as String?) ?? '',
      updatedAt: (row['updated_at'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<void> saveStackingCheckpoint(ActressSyncCheckpoint checkpoint) async {
    final db = await _open();
    // 视频库没有 sync_state 表：空操作（叠加在视频库模式下禁掉）。
    if (_videoLibraryMode) return;
    await db.insert('sync_state', {
      'source': actressStackingCheckpointSource,
      'phase': actressStackingCheckpointPhase,
      'cursor': checkpoint.cursor,
      'total': checkpoint.total,
      'finished': checkpoint.finished ? 1 : 0,
      'error': checkpoint.error,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<ActressSyncCheckpoint?> checkpoint(
    ActressRosterSourceId source,
    String phase,
  ) async {
    final db = await _open();
    // 视频库没有 sync_state 表：检查点恒为空。
    if (_videoLibraryMode) return null;
    final rows = await db.query(
      'sync_state',
      where: 'source = ? AND phase = ?',
      whereArgs: [_sourceName(source), phase],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return ActressSyncCheckpoint(
      source: row['source'] as String,
      phase: row['phase'] as String,
      cursor: (row['cursor'] as String?) ?? '',
      total: (row['total'] as num?)?.toInt() ?? 0,
      finished: (row['finished'] as num?)?.toInt() == 1,
      error: (row['error'] as String?) ?? '',
      updatedAt: (row['updated_at'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<void> saveCheckpoint(ActressSyncCheckpoint checkpoint) async {
    final db = await _open();
    // 视频库没有 sync_state 表：空操作。
    if (_videoLibraryMode) return;
    await db.insert('sync_state', {
      'source': checkpoint.source,
      'phase': checkpoint.phase,
      'cursor': checkpoint.cursor,
      'total': checkpoint.total,
      'finished': checkpoint.finished ? 1 : 0,
      'error': checkpoint.error,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<String?> jsonVersionStamp() async {
    final db = await _open();
    // 视频库没有 sync_state 表：版本戳恒为空（不触发 json 同步）。
    if (_videoLibraryMode) return null;
    final rows = await db.query(
      'sync_state',
      columns: ['cursor'],
      where: 'source = ? AND phase = ?',
      whereArgs: ['actress_json', 'version'],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['cursor'] as String?;
  }

  @override
  Future<void> saveJsonVersionStamp(String version) async {
    final db = await _open();
    // 视频库没有 sync_state 表：空操作。
    if (_videoLibraryMode) return;
    await db.insert('sync_state', {
      'source': 'actress_json',
      'phase': 'version',
      'cursor': version,
      'total': 0,
      'finished': 1,
      'error': '',
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<ActressSyncOverview> overview() async {
    final db = await _open();
    // 视频库没有同步，但头顶人数取 overview.personsWithWorks，
    // 必须回实数——否则头顶显示“0 位演员”，而列表本身正常出人。
    // 实数口径与“要入库才算”一致：persons=actresses 总数，
    // works=videos 总数，personsWithWorks=video_actress 里有
    // 链接的不同女优数。
    if (_videoLibraryMode) {
      // 三口径一次查回（对账定版）：persons=actresses 行数
      // （34019，含同名多行/无作品 2853）、personsWithWorks
      // =有作品的不同 cate_id（31166）、works=videos 行数
      // （810299）。头顶明示三数，不再只报有作品人数。
      final slim = await _isSlimLibrary(db);
      final hasRollup = await _hasVideoRollup(db);
      final rows = await db.rawQuery(
        'SELECT (SELECT COUNT(*) FROM actresses) AS persons, '
        '(SELECT COUNT(*) FROM videos) AS works, '
        // 素人桶不算头顶人数（普通名单不显示，计数对齐）。
        '${hasRollup ? "(SELECT COUNT(*) FROM actress_rollup WHERE works > 0 AND name <> '$actressAmateurBucketName')" : '(SELECT COUNT(DISTINCT a.name) FROM actresses a JOIN video_actress va ON va.cate_id = a.cate_id JOIN videos v ON v.vod_id = va.vod_id WHERE a.name <> \'$actressAmateurBucketName\' AND ${actressWorkExclusionSql(slim: slim)} AND ${actressHasPlayLinkSql(slim: slim, hasPlayUrlsTable: await _hasPlayUrlsTable(db))})'} '
        'AS with_works',
        hasRollup ? const [] : actressWorkExclusionArgs(slim: slim),
      );
      return ActressSyncOverview(
        persons: (rows.first['persons'] as num?)?.toInt() ?? 0,
        works: (rows.first['works'] as num?)?.toInt() ?? 0,
        personsWithWorks: (rows.first['with_works'] as num?)?.toInt() ?? 0,
        sources: const {},
        lastUpdatedAt: 0,
      );
    }
    final personRows = await db.rawQuery('SELECT COUNT(*) AS c FROM persons');
    final workRows = await db.rawQuery('SELECT COUNT(*) AS c FROM works');
    final withWorksRows = await db.rawQuery(
      'SELECT COUNT(DISTINCT person_id) AS c FROM works',
    );
    final updatedRows = await db.rawQuery(
      'SELECT MAX(updated_at) AS m FROM persons',
    );
    final sources = <ActressRosterSourceId, bool>{};
    for (final source in ActressRosterSourceId.values) {
      var done = true;
      for (final phase in ['roster', 'films']) {
        final cp = await checkpoint(source, phase);
        if (cp == null || !cp.finished) {
          done = false;
          break;
        }
      }
      sources[source] = done;
    }
    return ActressSyncOverview(
      persons: (personRows.first['c'] as num?)?.toInt() ?? 0,
      works: (workRows.first['c'] as num?)?.toInt() ?? 0,
      personsWithWorks: (withWorksRows.first['c'] as num?)?.toInt() ?? 0,
      sources: sources,
      lastUpdatedAt: (updatedRows.first['m'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<void> close() async {
    final db = _db;
    _db = null;
    // 2026-11-20 MYTV 绑定：close 后再开必须重新走 _openNow
    // 拿新路径（授权后重新绑定换库用）。原来只清 _db 不清
    // _openFuture，close 后再开会拿到已关闭的旧库。
    _openFuture = null;
    // 2026-11-20 热换库：指纹也清掉，下次开库重探。
    _openedPath = null;
    _openedSignature = null;
    // 2026-11-25 读库提速第二阶段：排行榜缓存也清掉，不让旧库
    // 的榜挂在新库上。
    _rankingCache.clear();
    _makerFacetsCache = null;
    _makerFacetsFuture = null;
    // 2026-11-21 视频库：标志也清掉，下次开库由 _openDbAt 重算，
    // 不让旧标志挂在新库上。
    _videoLibraryMode = false;
    // 结构探针缓存也清掉：下次开库是新连接，重探。
    _resetProbes();
    try {
      // 在途重查询占连接时 close 会无限等（换库卡收尾
      // 定根）：最多等 10 秒，超时放弃旧连接照样换库。
      await db?.close().timeout(const Duration(seconds: 10));
    } catch (_) {}
  }
}

/// 内存实现：测试与预览用，与 sqflite 实现同一语义（合并、去重、
/// 断点、进度口径一致；SQL 层本身只在真机上跑）。
class MemoryActressDatabase implements ActressDatabase {
  final _persons = <int, ActressPerson>{};
  final _nameIndex = <String, int>{};
  final _works = <int, ActressWork>{};
  final _filmsState = <String, bool>{};
  final _checkpoints = <String, ActressSyncCheckpoint>{};

  /// 作品标签（测试用，镜像 video_tag 表）：番号键 → 标签集合。
  /// RosterFilm 没有标签字段，测试用 [setWorkTagsForCode] 另行登记。
  final _workTags = <String, Set<String>>{};

  /// 测试用：给某番号登记作品标签（与 video_tag 表同一口径，
  /// 番号键用归一化后的 codeKey）。
  void setWorkTagsForCode(String codeKey, List<String> tags) {
    final key = normalizeAvCode(codeKey);
    if (key.isEmpty) return;
    _workTags[key] = {...tags.where((t) => t.isNotEmpty)};
  }

  bool _workHasVideoTag(ActressWork work, String videoTag) {
    if (videoTag.isEmpty) return true;
    final tags = _workTags[normalizeAvCode(work.codeKey)];
    return tags != null && tags.contains(videoTag);
  }

  /// 内存库永远不是视频库（视频库只走 SqfliteActressDatabase）。
  @override
  bool get isVideoLibrary => false;

  /// 内存库没有 videos 表：空操作。
  @override
  Future<void> upsertVideoEntries(List<VideoLibraryEntry> entries) async {}

  /// 全站叠加断点在检查点表里的键（与三家名册源的键分开）。
  static const _stackingCheckpointKey =
      '$actressStackingCheckpointSource:$actressStackingCheckpointPhase';
  int _nextPersonId = 1;
  int _nextWorkId = 1;

  @override
  Future<ActressPerson?> upsertRosterPerson(RosterPerson roster) async {
    final variants = actressNameVariants(roster.name);
    if (variants.isEmpty) return null;
    if (variants.any(actressTextBlocked) ||
        roster.tags.any(actressTextBlocked) ||
        roster.aliases.any(actressTextBlocked) ||
        roster.about.entries.any(
          (entry) =>
              actressTextBlocked(entry.key) || actressTextBlocked(entry.value),
        )) {
      return null;
    }
    ActressPerson? existing;
    for (final variant in variants) {
      final id = _nameIndex[actressNameKey(variant)];
      if (id != null && _persons.containsKey(id)) {
        existing = _persons[id];
        break;
      }
    }
    final merged = mergeRosterIntoPerson(existing, roster);
    final stored = existing == null
        ? merged.copyWith(localId: _nextPersonId++)
        : merged.copyWith(localId: existing.localId);
    _persons[stored.localId] = stored;
    final keys = <String>{
      actressNameKey(stored.displayName),
      for (final alias in stored.aliases) actressNameKey(alias),
      for (final variant in variants) actressNameKey(variant),
    };
    for (final key in keys) {
      if (key.isNotEmpty) _nameIndex[key] = stored.localId;
    }
    return stored;
  }

  @override
  Future<ActressPerson?> upsertCrawledPerson({
    required String name,
    String sex = '',
    List<String> tags = const [],
    String avatarUrl = '',
  }) async {
    final variants = actressNameVariants(name);
    if (variants.isEmpty) return null;
    if (variants.any(actressTextBlocked) || tags.any(actressTextBlocked)) {
      return null;
    }
    ActressPerson? existing;
    for (final variant in variants) {
      final id = _nameIndex[actressNameKey(variant)];
      if (id != null && _persons.containsKey(id)) {
        existing = _persons[id];
        break;
      }
    }
    final ActressPerson merged;
    if (existing == null) {
      merged = ActressPerson(
        displayName: variants.first,
        aliases: variants.skip(1).toList(),
        sex: sex,
        avatarUrl: avatarUrl,
        tags: tags,
      );
    } else {
      final aliasKeys = <String>{
        actressNameKey(existing.displayName),
        for (final alias in existing.aliases) actressNameKey(alias),
      };
      final extra = <String>[];
      for (final variant in variants) {
        if (aliasKeys.add(actressNameKey(variant))) extra.add(variant);
      }
      merged = existing.copyWith(
        aliases: [...existing.aliases, ...extra],
        sex: existing.sex.isNotEmpty ? existing.sex : sex,
        avatarUrl: preferLoadableAvatar(existing.avatarUrl, avatarUrl),
        tags: <String>{...existing.tags, ...tags}.toList(),
      );
    }
    final stored = existing == null
        ? merged.copyWith(localId: _nextPersonId++)
        : merged.copyWith(localId: existing.localId);
    _persons[stored.localId] = stored;
    final keys = <String>{
      actressNameKey(stored.displayName),
      for (final alias in stored.aliases) actressNameKey(alias),
      for (final variant in variants) actressNameKey(variant),
    };
    for (final key in keys) {
      if (key.isNotEmpty) _nameIndex[key] = stored.localId;
    }
    return stored;
  }

  @override
  Future<ActressPerson?> personById(int localId) async {
    final person = _persons[localId];
    return person == null ? null : _withLiveWorksCount(person);
  }

  bool _sexMatches(ActressPerson person, ActressSexFilter sex) => switch (sex) {
    ActressSexFilter.all => true,
    ActressSexFilter.female => person.sex == 'female',
    ActressSexFilter.male => person.sex == 'male',
    // 国产/有码/无码女优（内存版）：女 + 名下有分类含对应
    // 关键词的作品。
    ActressSexFilter.domesticFemale ||
    ActressSexFilter.censoredFemale ||
    ActressSexFilter.uncensoredFemale =>
      person.sex == 'female' &&
          _works.values.any(
            (work) =>
                work.personId == person.localId &&
                work.category.contains(sex.workCategoryKeyword!),
          ),
  };

  bool _queryMatches(ActressPerson person, String query) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return true;
    if (person.displayName.contains(trimmed)) return true;
    if (person.aliases.any((alias) => alias.contains(trimmed))) return true;
    final key = actressNameKey(trimmed);
    if (key.isNotEmpty) {
      final keys = <String>{
        actressNameKey(person.displayName),
        for (final alias in person.aliases) actressNameKey(alias),
      };
      if (keys.any((candidate) => candidate.contains(key))) return true;
    }
    // 番号搜索：与 SQL 版同一口径——作品番号等价键集合有交集，
    // 或显示番号原始形（原词/正番号形）子串命中。
    final codeKey = actressCodeQueryKey(trimmed);
    if (codeKey != null) {
      final queryKeys = avCodeMatchKeys(trimmed);
      final displayForms = <String>{
        trimmed.toLowerCase(),
        avCodeBareForm(trimmed)?.toLowerCase() ?? '',
      }..remove('');
      return _works.values.any((work) {
        if (work.personId != person.localId) return false;
        // 键集合双向包含：全等/规范键相等之外，保留原「查询键是
        // 存键子串」的模糊口径（SSIS-12 命中 SSIS123），反向包含
        // 兜住存键已收敛为规范键、查询带全形前缀的情形。
        final storedKeys = avCodeMatchKeys(work.codeKey);
        final keyHit = storedKeys.any(
          (stored) => queryKeys.any(
            (query) => stored.contains(query) || query.contains(stored),
          ),
        );
        if (keyHit) return true;
        final display = work.codeDisplay.toLowerCase();
        return displayForms.any(
          (form) => form.isNotEmpty && display.contains(form),
        );
      });
    }
    return false;
  }

  List<ActressPerson> _filtered({
    required ActressSexFilter sex,
    required String query,
    String tag = '',
    String category = '',
  }) => _persons.values
      .where(
        (person) =>
            _sexMatches(person, sex) &&
            _queryMatches(person, query) &&
            (tag.isEmpty || person.tags.contains(tag)) &&
            (category.isEmpty ||
                _works.values.any(
                  (work) =>
                      work.personId == person.localId &&
                      work.category == category,
                )),
      )
      .toList();

  @override
  Future<List<ActressPerson>> listPersons({
    required ActressSexFilter sex,
    required ActressSort sort,
    required String query,
    required int offset,
    required int limit,
    String tag = '',
    String category = '',
    String videoTag = '',
    List<String> categoryNames = const [],
    List<String> categoryBrands = const [],
    String maker = '',
    String className = '',
  }) async {
    if (className.isNotEmpty) return const [];
    var filtered = _filtered(
      sex: sex,
      query: query,
      tag: tag,
      category: category,
    );
    if (categoryNames.isNotEmpty || categoryBrands.isNotEmpty) {
      // MissAV 框架集合口径（内存版）：名下作品的主分类命
      // 中任一名（有码/无码按包含关联）或番号厂牌命中任一
      // 键即留，与 SQL 版同一语义。
      final brandKeys = {
        for (final brand in categoryBrands)
          if (brand.trim().isNotEmpty) brand.trim().toLowerCase(),
      };
      bool nameHit(String workCategory) {
        for (final name in categoryNames) {
          if (name == '有码' || name == '无码') {
            if (workCategory.contains(name)) return true;
          } else if (workCategory == name) {
            return true;
          }
        }
        return false;
      }

      filtered = filtered
          .where(
            (person) => _works.values.any((work) {
              if (work.personId != person.localId) return false;
              if (nameHit(work.category)) return true;
              if (brandKeys.isEmpty) return false;
              final code = work.codeDisplay.trim().toLowerCase();
              final dash = code.indexOf('-');
              final brand = dash > 0 ? code.substring(0, dash) : code;
              return brandKeys.contains(brand);
            }),
          )
          .toList();
    }
    if (maker.isNotEmpty) {
      // 厂商筛选（内存版）：名下有归属该厂商的作品即留，
      // 口径见 actressWorkMatchesMaker。
      filtered = filtered
          .where(
            (person) => _works.values.any(
              (work) =>
                  work.personId == person.localId &&
                  actressWorkMatchesMaker(
                    maker,
                    code: work.codeDisplay,
                    title: work.title,
                    category: work.category,
                  ),
            ),
          )
          .toList();
    }
    // 素人桶只在搜索/厂商筛时出卡（内存库没有分类表，
    // 素人女友分类走视频库；与 SQL 版同一显隐口径）。
    if (!actressAmateurBucketVisible(query: query, maker: maker)) {
      filtered = filtered
          .where((person) => person.displayName != actressAmateurBucketName)
          .toList();
    }
    filtered = filtered
        .where(
          // 作品标签：只留有该标签作品的人（与严格库 video_tag
          // EXISTS 同一口径）。
          (person) =>
              videoTag.isEmpty ||
              _works.values.any(
                (work) =>
                    work.personId == person.localId &&
                    _workHasVideoTag(work, videoTag),
              ),
        )
        .toList();
    // 有码/无码拆分（2026-12-22 用户令）：计数与排序只认
    // 该类作品，与 SQL 版同口径。
    final splitKeyword = sex.workSplitKeyword;
    int splitCount(ActressPerson person) => splitKeyword == null
        ? person.displayWorks
        : _works.values
              .where(
                (work) =>
                    work.personId == person.localId &&
                    work.category.contains(splitKeyword),
              )
              .length;
    switch (sort) {
      case ActressSort.worksDesc:
        filtered.sort((a, b) {
          final works = splitCount(b).compareTo(splitCount(a));
          if (works != 0) return works;
          return a.displayName.compareTo(b.displayName);
        });
      case ActressSort.nameAsc:
        filtered.sort((a, b) => a.displayName.compareTo(b.displayName));
      case ActressSort.recentDesc:
        // 最近更新：每人入库作品里最新作品日期倒序，无入库作品的
        // 人日期为空串、倒序沉底；同日按名字。只算库里实际有的。
        final latest = <int, String>{};
        for (final work in _works.values) {
          final current = latest[work.personId] ?? '';
          if (work.date.compareTo(current) > 0) {
            latest[work.personId] = work.date;
          }
        }
        filtered.sort((a, b) {
          final cmp = (latest[b.localId] ?? '').compareTo(
            latest[a.localId] ?? '',
          );
          if (cmp != 0) return cmp;
          return a.displayName.compareTo(b.displayName);
        });
    }
    if (offset >= filtered.length) return const [];
    return filtered
        .skip(offset)
        .take(limit)
        .map(
          (person) => splitKeyword == null
              ? _withLiveWorksCount(person)
              : person.copyWith(worksCount: splitCount(person)),
        )
        .toList();
  }

  @override
  Future<int> countPersons({
    required ActressSexFilter sex,
    required String query,
    String tag = '',
    String videoTag = '',
    String maker = '',
    String className = '',
  }) async {
    if (className.isNotEmpty) return 0;
    var persons = _filtered(sex: sex, query: query, tag: tag);
    if (!actressAmateurBucketVisible(query: query, maker: maker)) {
      persons = persons
          .where((person) => person.displayName != actressAmateurBucketName)
          .toList();
    }
    if (maker.isNotEmpty) {
      persons = persons
          .where(
            (person) => _works.values.any(
              (work) =>
                  work.personId == person.localId &&
                  actressWorkMatchesMaker(
                    maker,
                    code: work.codeDisplay,
                    title: work.title,
                    category: work.category,
                  ),
            ),
          )
          .toList();
    }
    if (videoTag.isEmpty) return persons.length;
    return persons
        .where(
          (person) => _works.values.any(
            (work) =>
                work.personId == person.localId &&
                _workHasVideoTag(work, videoTag),
          ),
        )
        .length;
  }

  @override
  Future<List<ActressClassInfo>> actressClasses() async => const [];

  /// 内存库厂商清单：已知厂商按作品现算计数，分类厂商与
  /// 未知厂牌接在后面（与 SQL 版同一口径）。
  @override
  Future<List<({String key, String label, int count})>> makerFacets() async {
    final out = <({String key, String label, int count})>[];
    for (final maker in kActressMakers) {
      final count = _works.values
          .where(
            (work) => actressWorkMatchesMaker(
              maker.key,
              code: work.codeDisplay,
              title: work.title,
              category: work.category,
            ),
          )
          .length;
      if (count > 0) {
        out.add((key: maker.key, label: maker.label, count: count));
      }
    }
    final rest = <({String key, String label, int count})>[];
    for (final facet in await mainCategoryFacets()) {
      if (facet.name.contains('传媒') || facet.name.contains('VLOG')) {
        rest.add((
          key: 'cat:${facet.name}',
          label: facet.name,
          count: facet.count,
        ));
      }
    }
    const sourceBuckets = {'hsck', 'lsp', 'magnet', 'lyt', 'mdq'};
    final knownPrefixes = {
      for (final maker in kActressMakers) ...maker.brandPrefixes,
    };
    for (final facet in await brandFacets()) {
      if (sourceBuckets.contains(facet.brand)) continue;
      if (knownPrefixes.contains(facet.brand)) continue;
      rest.add((
        key: 'brand:${facet.brand}',
        label: facet.brand.toUpperCase(),
        count: facet.count,
      ));
    }
    rest.sort((a, b) => b.count.compareTo(a.count));
    return [...out, ...rest];
  }

  @override
  Future<List<ActressPerson>> allPersonsForRanking({
    required ActressSexFilter sex,
  }) async {
    final filtered =
        _persons.values
            .where(
              (person) =>
                  _sexMatches(person, sex) &&
                  person.displayName != actressAmateurBucketName,
            )
            .map(_withLiveWorksCount)
            .toList()
          ..sort(compareActressRank);
    return filtered;
  }

  /// 内存库的分类清单：按作品分类聚合计数（与 SQL 版同
  /// 一口径——video_category/videos.category 按作品数；
  /// 名单页 categoryNames 筛人也是按作品分类筛，facets 与
  /// 筛选必须同一维，行里摆的都筛得出来）；数量按作品数
  /// 倒序。（整搬批定性修正：移植版曾按人标签聚合，与筛
  /// 选维度脱节、分类映射输入缺项，现改回作品分类口径。）
  @override
  Future<List<({String name, int count})>> mainCategoryFacets() async {
    final counts = <String, int>{};
    for (final work in _works.values) {
      final name = work.category.trim();
      if (name.isEmpty) continue;
      counts[name] = (counts[name] ?? 0) + 1;
    }
    final out = [
      for (final entry in counts.entries) (name: entry.key, count: entry.value),
    ]..sort((a, b) => b.count.compareTo(a.count));
    return out;
  }

  /// 内存库的厂牌清单：名下作品番号前缀分组计数（与 SQL
  /// 版同一口径）。
  @override
  Future<List<({String brand, int count})>> brandFacets() async {
    final counts = <String, int>{};
    for (final work in _works.values) {
      final code = work.codeDisplay.trim().toLowerCase();
      final dash = code.indexOf('-');
      if (dash < 2) continue;
      final brand = code.substring(0, dash);
      counts[brand] = (counts[brand] ?? 0) + 1;
    }
    final out = [
      for (final entry in counts.entries)
        (brand: entry.key, count: entry.value),
    ]..sort((a, b) => b.count.compareTo(a.count));
    return out;
  }

  @override
  Future<void> setMissavRank(int personId, int rank) async {
    final person = _persons[personId];
    if (person == null) return;
    final current = person.missavRank;
    if (current == null || rank < current) {
      _persons[personId] = person.copyWith(missavRank: rank);
    }
  }

  @override
  Future<void> setWhosRank(int personId, int rank) async {
    final person = _persons[personId];
    if (person == null) return;
    final current = person.whosRank;
    if (current == null || rank < current) {
      _persons[personId] = person.copyWith(whosRank: rank);
    }
  }

  @override
  Future<void> setPersonAbout(int personId, Map<String, String> about) async {
    final person = _persons[personId];
    if (person == null) return;
    final clean = <String, String>{};
    for (final entry in about.entries) {
      if (actressTextBlocked(entry.key) || actressTextBlocked(entry.value)) {
        continue;
      }
      clean[entry.key] = entry.value;
    }
    if (clean.isEmpty) return;
    _persons[personId] = person.copyWith(about: {...clean, ...person.about});
  }

  @override
  Future<List<ActressWork>> worksForPerson(
    int personId, {
    required int offset,
    required int limit,
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async {
    final useCategory = category != null && category.isNotEmpty;
    final useVideoTag = videoTag != null && videoTag.isNotEmpty;
    final useKeyword = categoryKeyword != null && categoryKeyword.isNotEmpty;
    final wantedTag = videoTag ?? '';
    final works =
        _works.values
            .where((work) => work.personId == personId)
            .where((work) => !useCategory || work.category == category)
            .where(
              (work) => !useKeyword || work.category.contains(categoryKeyword),
            )
            .where((work) => !useVideoTag || _workHasVideoTag(work, wantedTag))
            .toList()
          ..sort((a, b) => a.id.compareTo(b.id));
    if (offset >= works.length) return const [];
    return works.skip(offset).take(limit).toList();
  }

  @override
  Future<int> countWorks(
    int personId, {
    String? category,
    String? videoTag,
    String? categoryKeyword,
  }) async {
    final useCategory = category != null && category.isNotEmpty;
    final useVideoTag = videoTag != null && videoTag.isNotEmpty;
    final useKeyword = categoryKeyword != null && categoryKeyword.isNotEmpty;
    final wantedTag = videoTag ?? '';
    return _works.values
        .where((work) => work.personId == personId)
        .where((work) => !useCategory || work.category == category)
        .where((work) => !useKeyword || work.category.contains(categoryKeyword))
        .where((work) => !useVideoTag || _workHasVideoTag(work, wantedTag))
        .length;
  }

  @override
  Future<List<String>> randomWorkCoverUrlsForPerson(
    int personId, {
    int limit = 5000,
  }) async {
    if (limit <= 0) return const [];
    final seen = <String>{};
    final covers = <String>[
      for (final work in _works.values)
        if (work.personId == personId &&
            _isRotatingCoverUrl(work.coverUrl.trim()) &&
            seen.add(work.coverUrl.trim()))
          work.coverUrl.trim(),
    ]..shuffle(math.Random());
    return _preferLoadableCoverHosts(covers.take(limit).toList());
  }

  @override
  Future<Set<String>> distinctWorkKeysForName(String name) async {
    // 内存库没有 videos 表（没有播放链接）：只按番号键去重。
    int? personId;
    for (final person in _persons.values) {
      if (person.displayName == name) {
        personId = person.localId;
        break;
      }
    }
    if (personId == null) return const {};
    return {
      for (final work in _works.values)
        if (work.personId == personId) '${work.codeKey}|',
    };
  }

  @override
  Future<List<({String name, int count})>> workCategories(int personId) async {
    final counts = <String, int>{};
    for (final work in _works.values) {
      if (work.personId != personId) continue;
      if (work.category.isEmpty) continue;
      counts[work.category] = (counts[work.category] ?? 0) + 1;
    }
    final out = [
      for (final entry in counts.entries) (name: entry.key, count: entry.value),
    ];
    out.sort((a, b) {
      final byCount = b.count.compareTo(a.count);
      if (byCount != 0) return byCount;
      return a.name.compareTo(b.name);
    });
    return out;
  }

  /// 内存库没有全库分类表：回空集（多库合并时跳过）。
  @override
  Future<List<(String, int)>> dbCategories() async => const [];

  /// 内存库作品标签计数（按登记的 _workTags × 入库作品现算，
  /// 作品数倒序、同数按名字排；没有登记的标签不出现）。
  @override
  Future<List<(String, int)>> dbTags() async {
    final counts = <String, int>{};
    for (final work in _works.values) {
      final tags = _workTags[normalizeAvCode(work.codeKey)];
      if (tags == null) continue;
      for (final tag in tags) {
        counts[tag] = (counts[tag] ?? 0) + 1;
      }
    }
    final entries = counts.entries.toList()
      ..sort((a, b) {
        final byCount = b.value.compareTo(a.value);
        if (byCount != 0) return byCount;
        return a.key.compareTo(b.key);
      });
    return [for (final e in entries) (e.key, e.value)];
  }

  void _refreshWorksCount(int personId) {
    final person = _persons[personId];
    if (person == null) return;
    final count = _works.values
        .where((work) => work.personId == personId)
        .length;
    _persons[personId] = person.copyWith(worksCount: count);
  }

  /// 读数口径（2026-11-20 计数修复，与 sqflite 实现同一口径）：
  /// 列表卡片与详情头顶的 worksCount 一律以 works 表实时行数为准，
  /// 读时现算，不拿存着的 worksCount 字段充数；显示数与
  /// countWorks() 永远是同一份数。
  ActressPerson _withLiveWorksCount(ActressPerson person) => person.copyWith(
    worksCount: _works.values
        .where((work) => work.personId == person.localId)
        .length,
  );

  @override
  Future<void> upsertWorks(
    int personId,
    List<RosterFilm> films, {
    String coverSource = 'whos',
    String site = '',
  }) async {
    for (final film in films) {
      if (actressTextBlocked(film.code) || actressTextBlocked(film.title)) {
        continue;
      }
      final codeKey = film.codeKey;
      final titleKey = film.titleKey;
      if (codeKey.isEmpty && titleKey.isEmpty) continue;
      // 去重键是（人，站，番号/标题）：同站同番号冲突即丢弃，
      // 换站同番号不冲突，各留一条；冲突行只做分类回填（旧行没记
      // 分类、新数据带真实分类时补上，已有分类的不覆盖）。
      ActressWork? existing;
      for (final work in _works.values) {
        if (work.personId != personId) continue;
        if (work.site != site) continue;
        if (codeKey.isNotEmpty) {
          if (work.codeKey == codeKey) existing = work;
        } else if (work.codeKey.isEmpty && work.titleKey == titleKey) {
          existing = work;
        }
        if (existing != null) break;
      }
      if (existing != null) {
        if (existing.category.isEmpty && film.category.isNotEmpty) {
          _works[existing.id] = existing.copyWith(category: film.category);
        }
        continue;
      }
      final codeDisplay = film.code.trim();
      final title = film.title.trim();
      _works[_nextWorkId] = ActressWork(
        id: _nextWorkId++,
        personId: personId,
        codeKey: codeKey,
        titleKey: titleKey,
        site: site,
        codeDisplay: codeDisplay,
        title: title == codeDisplay ? '' : title,
        date: film.date.trim(),
        category: film.category,
        // 同步时已取到的封面：开关关闭/无图/来源站为空时三字段恒为空；
        // 封面来源站按调用方传入的 [coverSource] 写，不再写死。
        coverSource: film.coverUrl.isEmpty || coverSource.isEmpty
            ? ''
            : coverSource,
        coverDramaId: film.coverUrl.isEmpty || coverSource.isEmpty
            ? ''
            : film.detailUrl,
        coverUrl: film.coverUrl.isEmpty || coverSource.isEmpty
            ? ''
            : film.coverUrl,
      );
    }
    _refreshWorksCount(personId);
  }

  @override
  Future<bool> updateWorkPlayLink({
    required int personId,
    required String site,
    required String codeKey,
    required String titleKey,
    String title = '',
    String date = '',
    required String coverSource,
    required String coverDramaId,
    required String coverUrl,
  }) async {
    if (codeKey.isEmpty && titleKey.isEmpty) return false;
    for (final work in _works.values) {
      if (work.personId != personId) continue;
      if (work.site != site) continue;
      final matches = codeKey.isNotEmpty
          ? work.codeKey == codeKey
          : work.codeKey.isEmpty && work.titleKey == titleKey;
      if (!matches) continue;
      _works[work.id] = work.copyWith(
        title: title.isNotEmpty ? title : work.title,
        date: date.isNotEmpty ? date : work.date,
        coverSource: coverSource,
        coverDramaId: coverDramaId,
        coverUrl: coverUrl,
      );
      return true;
    }
    return false;
  }

  @override
  Future<List<bool>> updateWorkPlayLinks({
    required int personId,
    required List<WorkPlayLinkUpdate> updates,
  }) async {
    final results = <bool>[];
    for (final u in updates) {
      results.add(
        await updateWorkPlayLink(
          personId: personId,
          site: u.site,
          codeKey: u.codeKey,
          titleKey: u.titleKey,
          title: u.title,
          date: u.date,
          coverSource: u.coverSource,
          coverDramaId: u.coverDramaId,
          coverUrl: u.coverUrl,
        ),
      );
    }
    return results;
  }

  @override
  Future<void> attachCover({
    required int personId,
    required String codeKey,
    required String titleKey,
    String codeDisplay = '',
    String title = '',
    String date = '',
    required String coverSource,
    required String coverDramaId,
    required String coverUrl,
    bool insertIfMissing = true,
    String site = '',
  }) async {
    if (actressTextBlocked(title) || actressTextBlocked(codeDisplay)) return;
    if (codeKey.isEmpty && titleKey.isEmpty) return;
    bool matches(ActressWork work) {
      if (work.personId != personId) return false;
      // 序号前缀兼容（2026-11-29）：等价键集合有交集即同一行。
      if (codeKey.isNotEmpty) return avCodeKeysOverlap(work.codeKey, codeKey);
      return work.codeKey.isEmpty && work.titleKey == titleKey;
    }

    ActressWork? sameSite;
    ActressWork? anySite;
    for (final work in _works.values) {
      if (!matches(work)) continue;
      anySite ??= work;
      if (work.site == site) {
        sameSite = work;
        break;
      }
    }
    // 1）同站行优先：封面/标题/日期只补空位。
    if (sameSite != null) {
      _works[sameSite.id] = sameSite.copyWith(
        coverSource: sameSite.coverUrl.isEmpty
            ? coverSource
            : sameSite.coverSource,
        coverDramaId: sameSite.coverUrl.isEmpty
            ? coverDramaId
            : sameSite.coverDramaId,
        coverUrl: sameSite.coverUrl.isEmpty ? coverUrl : sameSite.coverUrl,
        title: sameSite.title.isEmpty && title.isNotEmpty
            ? title
            : sameSite.title,
        date: sameSite.date.isEmpty && date.isNotEmpty ? date : sameSite.date,
      );
      _refreshWorksCount(personId);
      return;
    }
    // 2）同站没有：退到该番号任意站的行，只补封面，不挪行。
    if (anySite != null) {
      if (anySite.site.isEmpty) {
        // 旧库行没记站（站未知）：认领到本次命中站名下，封面/
        // 标题/日期只补空位，不新增第二行（名字路只附已有行）。
        _works[anySite.id] = anySite.copyWith(
          site: site,
          coverSource: anySite.coverUrl.isEmpty
              ? coverSource
              : anySite.coverSource,
          coverDramaId: anySite.coverUrl.isEmpty
              ? coverDramaId
              : anySite.coverDramaId,
          coverUrl: anySite.coverUrl.isEmpty ? coverUrl : anySite.coverUrl,
          title: anySite.title.isEmpty && title.isNotEmpty
              ? title
              : anySite.title,
          date: anySite.date.isEmpty && date.isNotEmpty ? date : anySite.date,
        );
      } else {
        if (anySite.coverUrl.isEmpty) {
          _works[anySite.id] = anySite.copyWith(
            coverSource: coverSource,
            coverDramaId: coverDramaId,
            coverUrl: coverUrl,
          );
        }
        // 找到的行站 ≠ 传入站且允许新增时，按传入站新增一行：
        // 同番号两站各留一条，各算一条可播线路。
        if (insertIfMissing && site.isNotEmpty && anySite.site != site) {
          _works[_nextWorkId] = ActressWork(
            id: _nextWorkId++,
            personId: personId,
            codeKey: codeKey,
            titleKey: titleKey,
            site: site,
            codeDisplay: codeDisplay,
            title: title,
            date: date,
            coverSource: coverSource,
            coverDramaId: coverDramaId,
            coverUrl: coverUrl,
            fromCrossSite: true,
          );
        }
      }
      _refreshWorksCount(personId);
      return;
    }
    // 3）无行：按 insertIfMissing 决定是否按传入站新增一行。
    if (!insertIfMissing) return;
    _works[_nextWorkId] = ActressWork(
      id: _nextWorkId++,
      personId: personId,
      codeKey: codeKey,
      titleKey: titleKey,
      site: site,
      codeDisplay: codeDisplay,
      title: title,
      date: date,
      coverSource: coverSource,
      coverDramaId: coverDramaId,
      coverUrl: coverUrl,
      fromCrossSite: true,
    );
    _refreshWorksCount(personId);
  }

  @override
  Future<List<ActressPerson>> personsPendingFilms(
    ActressRosterSourceId source,
  ) async {
    final pending =
        _persons.values
            .where(
              (person) =>
                  person.hasSource(source) &&
                  _filmsState['${person.localId}:${source.name}'] != true,
            )
            .toList()
          ..sort((a, b) => a.localId.compareTo(b.localId));
    return pending;
  }

  @override
  Future<List<ActressPerson>> personsNeedingFilmsRepair(
    ActressRosterSourceId source,
  ) async {
    final repair =
        _persons.values
            .where(
              (person) =>
                  person.hasSource(source) &&
                  _filmsState['${person.localId}:${source.name}'] == true &&
                  !_works.values.any((work) => work.personId == person.localId),
            )
            .toList()
          ..sort((a, b) => a.localId.compareTo(b.localId));
    return repair;
  }

  @override
  Future<({int done, int total})> filmsProgress(
    ActressRosterSourceId source,
  ) async {
    final total = _persons.values.where((p) => p.hasSource(source)).length;
    final done = _persons.values
        .where(
          (p) =>
              p.hasSource(source) &&
              _filmsState['${p.localId}:${source.name}'] == true,
        )
        .length;
    return (done: done, total: total);
  }

  @override
  Future<void> markFilmsState(
    int personId,
    ActressRosterSourceId source, {
    required bool ok,
  }) async {
    _filmsState['$personId:${source.name}'] = ok;
    if (ok) {
      final person = _persons[personId];
      if (person != null && person.filmsSyncedAt == null) {
        _persons[personId] = person.copyWith(
          filmsSyncedAt: DateTime.now().millisecondsSinceEpoch,
        );
      }
    }
  }

  @override
  Future<void> markEnriched(int personId) async {
    final person = _persons[personId];
    if (person != null) {
      _persons[personId] = person.copyWith(
        enrichedAt: DateTime.now().millisecondsSinceEpoch,
      );
    }
  }

  @override
  Future<List<ActressPerson>> personsAfterId({
    required int afterId,
    required int limit,
  }) async {
    final persons =
        _persons.values.where((person) => person.localId > afterId).toList()
          ..sort((a, b) => a.localId.compareTo(b.localId));
    return persons.take(limit).toList();
  }

  @override
  Future<ActressSyncCheckpoint?> stackingCheckpoint() async =>
      _checkpoints[_stackingCheckpointKey];

  @override
  Future<void> saveStackingCheckpoint(ActressSyncCheckpoint checkpoint) async {
    _checkpoints[_stackingCheckpointKey] = ActressSyncCheckpoint(
      source: actressStackingCheckpointSource,
      phase: actressStackingCheckpointPhase,
      cursor: checkpoint.cursor,
      total: checkpoint.total,
      finished: checkpoint.finished,
      error: checkpoint.error,
      updatedAt: checkpoint.updatedAt,
    );
  }

  @override
  Future<ActressSyncCheckpoint?> checkpoint(
    ActressRosterSourceId source,
    String phase,
  ) async => _checkpoints['${source.name}:$phase'];

  @override
  Future<void> saveCheckpoint(ActressSyncCheckpoint checkpoint) async {
    _checkpoints['${checkpoint.source}:${checkpoint.phase}'] = checkpoint;
  }

  @override
  Future<String?> jsonVersionStamp() async =>
      _checkpoints['actress_json:version']?.cursor;

  @override
  Future<void> saveJsonVersionStamp(String version) async {
    _checkpoints['actress_json:version'] = ActressSyncCheckpoint(
      source: 'actress_json',
      phase: 'version',
      cursor: version,
      finished: true,
    );
  }

  @override
  Future<ActressSyncOverview> overview() async {
    final sources = <ActressRosterSourceId, bool>{};
    for (final source in ActressRosterSourceId.values) {
      var done = true;
      for (final phase in ['roster', 'films']) {
        final cp = _checkpoints['${source.name}:$phase'];
        if (cp == null || !cp.finished) {
          done = false;
          break;
        }
      }
      sources[source] = done;
    }
    return ActressSyncOverview(
      persons: _persons.length,
      works: _works.length,
      personsWithWorks: {
        for (final work in _works.values) work.personId,
      }.length,
      sources: sources,
      lastUpdatedAt: 0,
    );
  }

  @override
  Future<({bool reloaded, String? error})> reloadIfChanged({
    bool force = false,
  }) async => (reloaded: false, error: null);

  @override
  Future<void> close() async {}
}
