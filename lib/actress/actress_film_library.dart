import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';

import 'actress_database.dart';
import 'actress_db_meta.dart';
import 'actress_generic_db.dart';
import 'actress_json_fallback.dart';
import 'actress_magnet_library.dart';
import 'actress_magnet_play.dart';
import 'actress_models.dart';
import 'actress_online_detail.dart';
import 'actress_search_match.dart';
import 'actress_working_db.dart';
import 'actress_neon.dart';
import 'actress_nvku_cache.dart';
import 'actress_adapter_repository.dart';
import 'actress_crosssite_probe.dart';
import 'actress_adapter_store.dart';
import 'actress_adapter_models.dart';
import 'actress_adapter_player.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';

/// 影视库分类（2026-11-20 用户令）：内部工作库（.sql 导入落成）
/// 的影视库分类，另加爬虫写库、域名批量替换、失效
/// 链接自动修复。
///
/// 只读标准视频库结构（videos/actresses/video_actress/
/// video_category），本文件直接 SQL 读（女优名、分类、站点全取到）；
/// 播放地址取值（正片$、JSON、$$$/# 分隔）与换库重读以通用层为准，
/// 本文件只用 [extractPlayUrl]，不自写解析。
/// 播放走现有链：条目转兜底条目（单集“正片”，集 id 即直链），
/// 潮流蜘蛛 playerContent 原始分支原样回 parse=0 直链 + dict 头。
///
/// 域名与修复状态存在库文件夹旁的 `影视库状态.json`
/// （按库结构指纹分键），不往库里加表；
/// 域名批量替换本身是 UPDATE 目标库的地址列（用户要的功能），
/// 只换域名、路径与 hash 不动。

/// 合并番号键（与离线合并脚本 merge.py 的 norm_code 同一口径，
/// 两边改了要同步）：小写、从第一个非 [a-z0-9-] 处截断、去掉
/// -uncensored-leak/-uncensored/-leak 后缀。
/// 注意它与 [normalizeAvCode] 不同：后者去全部非字母数字并去前导零
/// （SSIS-00123 → SSIS123），是库内 works 去重口径；这里是
/// videos 表 slug 口径（mvsd-546、jul-893），不要混用。
String filmSlugCode(String raw) {
  final lower = raw.trim().toLowerCase();
  final match = RegExp(r'[a-z0-9]+(?:-[a-z0-9]+)*').firstMatch(lower);
  var code = match?.group(0) ?? '';
  for (final suffix in ['-uncensored-leak', '-uncensored', '-leak']) {
    while (code.endsWith(suffix)) {
      code = code.substring(0, code.length - suffix.length);
    }
  }
  return code.trim().replaceAll(RegExp(r'-+$'), '');
}

/// 标题参照比对键（网盘刮削标题路）：小写、只留字母数字与
/// CJK/假名——文件名与库内标题只差空格符号时认同名，差字
/// 不认（不拿近似标题冒充参照）。
String filmReferenceTitleKey(String title) => title
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9\u4E00-\u9FFF\u3400-\u4DBF\u3040-\u30FF]'), '');

/// 播放来源名 → 站 id：whos.tv/mjv011 归一到 whos/mjv，其余原样
/// （小写去空白）。找不到对应站时修链接流程按“无对应站点”跳过，
/// 不瞎猜。
String filmSiteId(String playFrom) {
  final s = playFrom.trim().toLowerCase();
  if (s == 'whos.tv' || s == 'whos' || s == 'www.whos.tv') return 'whos';
  if (s == 'mjv011' || s == 'mjv' || s == 'mjv011.com') return 'mjv';
  return s;
}

/// 播放地址的域名（host）：取不到、不是 http(s) 时返回 ''。
String filmPlayHost(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasAuthority) return '';
  if (uri.scheme != 'http' && uri.scheme != 'https') return '';
  return uri.host.toLowerCase();
}

/// 探出来的结构是不是女优库 videos 严格结构：作品表是 videos，
/// 且有 video_actress（女优关联）与 video_category（主分类）。
/// 瘦身结构判定（凡人基点 graft，整搬批测试处置）：作品
/// 表是 videos + video_actress 关联表在，videos 带
/// category/tags 行内列，且没有 video_category 表。移
/// 植版影视库的瘦身识别走 detectSlimLibraryDb（读真库
/// 标记位），本函数是基点按 schema 形状判的同义口径，
/// 保留给基点测试与形状判定调用方。
bool filmIsSlimVideosSchema(GenericDbSchema schema) {
  GenericDbTableMapping? videos;
  for (final t in schema.tables) {
    if (t.table == 'videos') {
      videos = t;
      break;
    }
  }
  if (videos == null) return false;
  final tables = {for (final t in schema.tables) t.table};
  if (!tables.contains('video_actress')) return false;
  if (tables.contains('video_category')) return false;
  return videos.allColumns.contains('category') &&
      videos.allColumns.contains('tags');
}

bool filmIsStrictVideosSchema(GenericDbSchema schema) {
  final works = schema.worksTable;
  if (works == null || works.table != 'videos') return false;
  final tables = {for (final t in schema.tables) t.table};
  return tables.contains('video_actress') && tables.contains('video_category');
}

/// 最近合并来源（播放线路 play_from 标记，2026-12-21
/// 用户令「最近更新显示本地数据库最近合并过来的」、
/// 2026-12-22 用户令「每次合并的数据库新增的都要在演
/// 员库首页最近更新这个分类里面体现出来」）：名单顺序
/// 即合并新旧（越靠前越新，瑟瑟 2026-12-22 合入排最
/// 前、8k 每 4 小时增量次之），「最近更新」本地段按
/// 来源轮转交错摆，各来源新批都在首屏露面，不被某一
/// 来源几千部整段压住。名单外的新合并来源不用改壳：
/// 只要不是 [kStaticPlayFroms] 的大批量静态来源、也不是
/// m3u: 导入源，自动认作最近合并来源并排到最前——以
/// 后每次合库标了新来源名，新增作品/线路自动进最近
/// 更新。瑟瑟此前不在名单里、整批 2298 条在最近更新
/// 看不见，就是漏了这一口径。
const kRecentMergePlayFroms = <String>['瑟瑟', '8k影库', '瑟影视', '爱威奶'];

/// 大批量静态来源（建库时整批灌入、不是增量合并）：带
/// 它们线路不算最近合并。m3u: 前缀的导入源同口径排除
/// （见最近合并查询的 NOT LIKE）。
const kStaticPlayFroms = <String>[
  'whos.tv',
  'hsck',
  'lsp',
  'magnet',
  'mdq',
  'lyt',
  '',
];

/// 行内标签解析：瘦身库 videos.tags 是 `|` 分隔、完整库
/// video_tag 批量 GROUP_CONCAT 是 `,` 分隔，两口径同拆；
/// 去空白去重保序，脏标签不在这里杀（显示层同口径清洗）。
List<String> filmEntryTags(Object? raw) {
  final parts = switch (raw) {
    final List list => [for (final v in list) v.toString()],
    _ => (raw?.toString() ?? '').split(RegExp(r'[|,]')),
  };
  final seen = <String>{};
  return [
    for (final part in parts)
      if (part.trim().isNotEmpty && seen.add(part.trim())) part.trim(),
  ];
}

/// 影视库统一条目：严格路径 SQL 行与通用路径 [GenericDbWork] 都
/// 转成它，列表/详情/修复共用。
class FilmLibraryEntry {
  const FilmLibraryEntry({
    required this.vodId,
    required this.title,
    this.coverUrl = '',
    this.playUrl = '',
    this.actress = '',
    this.code = '',
    this.category = '',
    this.site = '',
    this.sites = const [],
    this.date = '',
    this.remarks = '',
    this.typeName = '',
    this.content = '',
    this.tags = const [],
  });

  /// 行主键：videos 表是 vod_id slug；通用表是行 id（或标题）。
  final String vodId;
  final String title;
  final String coverUrl;
  final String playUrl;
  final String actress;
  final String code;
  final String category;
  final String site;

  /// 全部播放线路的站点来源标记（play_from 去重全集，列表
  /// 卡标题标来源用）；[site] 仍是第一条，旧口径不变。
  final List<String> sites;
  final String date;
  final String remarks;
  final String typeName;

  /// 剧情简介原文（videos.vod_content，含 HTML 标签，显示时去标签）。
  final String content;

  /// 关联标签（瘦身库 videos.tags 行内列 / 完整库
  /// video_tag 表批量补齐）：与番号 [code]、女优 [actress]
  /// 同一条关联链（2026-12-21 用户令三者都要关联），此前
  /// 取行不带标签、转卡又丢女优，标签列表只剩标题番号。
  final List<String> tags;

  bool get playable =>
      playUrl.startsWith('http://') || playUrl.startsWith('https://');

  /// 显示名：真标题 → 真番号 →「未命名作品」，磁力哈希串
  /// 永远不许当标题（见 [magnetSafeDisplayTitle]）。
  String get displayTitle => magnetSafeDisplayTitle(title, code);

  String get displaySubtitle {
    final parts = <String>[];
    if (actress.isNotEmpty) parts.add(actress);
    if (code.isNotEmpty && code != title) parts.add(code);
    if (category.isNotEmpty) parts.add(category);
    if (date.isNotEmpty) parts.add(date);
    return parts.join(' · ');
  }

  /// 转成兜底条目走现有播放链：单集“正片”，集 id 即直链地址；
  /// mjv/whos 走潮流蜘蛛原始分支 parse=0 直通，其余站走本站蜘蛛。
  ActressJsonEntry toJsonEntry() => ActressJsonEntry(
    site: filmSiteId(site).isEmpty ? 'chaoliu' : filmSiteId(site),
    vodId: vodId,
    vodName: title,
    vodPic: coverUrl,
    // 镜像按 [,，、] 拆女优名：库里多人以 ' / ' 连着，写进镜像前
    // 转成 '、'，否则多人会被当成一个女优名（2026-11-20 19:01 追加）。
    vodActor: actress.replaceAll(RegExp(r'\s*/\s*'), '、'),
    vodDirector: '',
    vodRemarks: remarks.isNotEmpty ? remarks : '高清',
    vodPubdate: date,
    vodArea: '',
    vodYear: '',
    vodContent: content,
    vodPlayFrom: site,
    vodPlayUrl: '正片\$$playUrl',
    typeName: typeName.isNotEmpty ? typeName : category,
    vodCode: code,
    vodActressPic: '',
    // 库里存的就是 m3u8 直链：标记 direct，播放时内核直接用它开播，
    // 不再绕站源解析（站源挂了/没这个番号也照播）。
    directPlay: playable,
  );

  DramaDetail toDramaDetail() => toJsonEntry().toDramaDetail();
}

/// 影视库状态（sidecar 文件 `影视库状态.json`，按库结构指纹分键）：
/// 当前播放域名、最近一次爬虫见到的域名、上次修复汇总、已标记失效条目。
class FilmLibraryStateStore {
  FilmLibraryStateStore({required this.file});

  final File file;

  Map<String, dynamic> _readDoc() {
    try {
      if (!file.existsSync()) return {};
      final doc = jsonDecode(file.readAsStringSync());
      return doc is Map<String, dynamic> ? doc : {};
    } catch (_) {
      return {};
    }
  }

  void _writeDoc(Map<String, dynamic> doc) {
    try {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(doc));
    } catch (_) {
      // 状态存不下来不崩：本次仍用内存里的值。
    }
  }

  Map<String, dynamic> _entry(String fingerprint) {
    final doc = _readDoc();
    final entry = doc[fingerprint];
    return entry is Map<String, dynamic> ? entry : {};
  }

  void _saveEntry(String fingerprint, Map<String, dynamic> entry) {
    final doc = _readDoc();
    doc[fingerprint] = entry;
    _writeDoc(doc);
  }

  /// 当前播放域名（批量替换后写这里；空表示还没定过）。
  String currentDomain(String fingerprint) =>
      _entry(fingerprint)['domain']?.toString() ?? '';

  /// 最近一次爬虫/同步见到的播放域名（只记，不自动替换；
  /// 打开影视库时与 currentDomain 比对，不一样才批量替换）。
  String observedDomain(String fingerprint) =>
      _entry(fingerprint)['observedDomain']?.toString() ?? '';

  void noteObservedDomain(String fingerprint, String host) {
    if (host.isEmpty) return;
    final entry = _entry(fingerprint);
    if (entry['observedDomain'] == host) return;
    entry['observedDomain'] = host;
    entry['observedAt'] = DateTime.now().toIso8601String();
    _saveEntry(fingerprint, entry);
  }

  void saveCurrentDomain(String fingerprint, String host) {
    final entry = _entry(fingerprint);
    entry['domain'] = host;
    entry['domainUpdatedAt'] = DateTime.now().toIso8601String();
    _saveEntry(fingerprint, entry);
  }

  /// 已标记失效条目（site|code 去重，最多留 500 条）。
  List<({String site, String code, String reason, String at})> deadMarks(
    String fingerprint,
  ) {
    final raw = _entry(fingerprint)['deadMarks'];
    if (raw is! List) return [];
    final out = <({String site, String code, String reason, String at})>[];
    for (final item in raw) {
      if (item is! Map) continue;
      out.add((
        site: item['site']?.toString() ?? '',
        code: item['code']?.toString() ?? '',
        reason: item['reason']?.toString() ?? '',
        at: item['at']?.toString() ?? '',
      ));
    }
    return out;
  }

  void markDead(
    String fingerprint, {
    required String site,
    required String code,
    required String reason,
  }) {
    if (site.isEmpty && code.isEmpty) return;
    final entry = _entry(fingerprint);
    final raw = entry['deadMarks'];
    final marks = <Map<String, dynamic>>[
      if (raw is List)
        for (final item in raw)
          if (item is Map<String, dynamic>) item,
    ];
    marks.removeWhere((m) => m['site'] == site && m['code'] == code);
    marks.insert(0, {
      'site': site,
      'code': code,
      'reason': reason,
      'at': DateTime.now().toIso8601String(),
    });
    entry['deadMarks'] = marks.take(500).toList();
    _saveEntry(fingerprint, entry);
  }

  void clearDeadMark(String fingerprint, String site, String code) {
    final entry = _entry(fingerprint);
    final raw = entry['deadMarks'];
    if (raw is! List) return;
    final marks = <Map<String, dynamic>>[
      for (final item in raw)
        if (item is Map<String, dynamic>) item,
    ];
    final before = marks.length;
    marks.removeWhere((m) => m['site'] == site && m['code'] == code);
    if (marks.length == before) return;
    entry['deadMarks'] = marks;
    _saveEntry(fingerprint, entry);
  }

  Map<String, dynamic>? lastRepair(String fingerprint) {
    final raw = _entry(fingerprint)['lastRepair'];
    return raw is Map<String, dynamic> ? raw : null;
  }

  void saveLastRepair(String fingerprint, Map<String, dynamic> summary) {
    final entry = _entry(fingerprint);
    entry['lastRepair'] = {...summary, 'at': DateTime.now().toIso8601String()};
    _saveEntry(fingerprint, entry);
  }

  /// 递增追加断点（2026-11-20 19:01）：{dbPath, fileSize, offset,
  /// done, at}。库文件换了（路径/大小变了）断点作废，从头扫；
  /// 镜像按合并规则去重，重扫不重复加。
  Map<String, dynamic>? appendCheckpoint(String fingerprint) {
    final raw = _entry(fingerprint)['append'];
    return raw is Map<String, dynamic> ? raw : null;
  }

  void saveAppendCheckpoint(
    String fingerprint,
    Map<String, dynamic> checkpoint,
  ) {
    final entry = _entry(fingerprint);
    entry['append'] = {...checkpoint, 'at': DateTime.now().toIso8601String()};
    _saveEntry(fingerprint, entry);
  }
}

/// 爬虫/修复共用的写库器：往绑定的影视库文件里追加新作品、
/// 更新播放地址。写库与读库分连接（写连接 singleInstance:false，
/// 用完即关）；调用方（现爬镜像队列）保证串行，不并行写库。
/// 合并口径与离线脚本一致：（站，slug 番号）去重；已存在只补空字段，
/// 不覆盖已有非空值；播放地址只由域名替换/修复流程写，不由追加改。
class FilmLibraryWriter {
  FilmLibraryWriter({required this.dbPath});

  final String dbPath;

  static String _quote(String identifier) =>
      '"${identifier.replaceAll('"', '""')}"';

  Future<Database> _openWrite() async {
    return openDatabase(dbPath, singleInstance: false);
  }

  /// 修复写回：新地址验活后才调。严格结构同时写 m3u8_url 与
  /// vod_play_url（两列在库里恒等）；通用结构按映射只写播放地址列。
  Future<bool> updateFilmPlayUrl({
    required String vodId,
    required String newPlayUrl,
  }) async {
    if (newPlayUrl.isEmpty) return false;
    final db = await _openWrite();
    try {
      final schema = await probeGenericDbSchema(db);
      final works = schema.worksTable;
      if (works == null) return false;
      if (await detectSlimLibraryDb(db)) {
        // 瘦身库修复写回：播放地址在 video_play_urls——把
        // 该作品的 http 行换成验活过的新地址（保留原第一
        // 条的来源名），磁力行不动。
        return await db.transaction((txn) async {
          final existing = await txn.rawQuery(
            'SELECT play_from FROM video_play_urls '
            "WHERE vod_id = ? AND play_url LIKE 'http%' "
            'ORDER BY play_from ASC, play_url ASC LIMIT 1',
            [vodId],
          );
          final from = existing.isEmpty
              ? ''
              : existing.first['play_from']?.toString() ?? '';
          await txn.delete(
            'video_play_urls',
            where: "vod_id = ? AND play_url LIKE 'http%'",
            whereArgs: [vodId],
          );
          await txn.insert('video_play_urls', {
            'vod_id': vodId,
            'play_url': newPlayUrl,
            'play_from': from,
          });
          return true;
        });
      }
      if (filmIsStrictVideosSchema(schema)) {
        final changed = await db.update(
          'videos',
          {'m3u8_url': newPlayUrl, 'vod_play_url': newPlayUrl},
          where: 'vod_id = ?',
          whereArgs: [vodId],
        );
        return changed > 0;
      }
      final playCol = works.columnFor(GenericDbRole.playUrl);
      final idCol = works.idColumn;
      if (playCol == null || idCol == null) return false;
      final changed = await db.update(
        works.table,
        {playCol: newPlayUrl},
        where: '${_quote(idCol)} = ?',
        whereArgs: [vodId],
      );
      return changed > 0;
    } finally {
      await db.close();
    }
  }
}

/// 影视库打开结果。
class FilmLibraryOpenResult {
  const FilmLibraryOpenResult({
    required this.dbPath,
    required this.displayPath,
    required this.strict,
    required this.total,
    required this.schema,
    required this.domain,
    this.domainReplaced,
    this.error,
  });

  /// 实际打开的库文件路径。
  final String dbPath;

  /// 界面显示的落点（MYTV/db/女优库.db，或未找到外置数据库）。
  final String displayPath;

  /// true = 女优库 videos 严格结构（分类/站点/女优筛选全有）；
  /// false = 通用结构（只按通用映射读作品）。
  final bool strict;

  /// 作品总数（打不开/无作品表时为 0）。
  final int total;

  final GenericDbSchema schema;

  /// 当前播放域名（打开时比对后的值）。
  final String domain;

  /// 本次打开因域名变化批量替换的条数（没变时为 null）。
  final Map<String, int>? domainReplaced;

  /// 打不开的原因（能打开时为 null）。
  final String? error;
}

/// 影视库服务：打开绑定库、列表/筛选/计数、域名比对替换、现爬追加。
/// 同时是兜底提供方（implements FilmDbFallbackProvider）：详情页/
/// 播放兜底先查本库。
///
/// 工作库文件指纹（与 [SqfliteActressDatabase] 的 `_signatureOf`
/// 同口径：文件字节数＋修改时间＋同名 -wal 字节数）：导入换库是
/// 同路径改名顶替（.sql／.db 导入都把现库改名成 .bak、临时库改
/// 名成工作库），路径不变、内容变了——只比路径的守卫认不出换
/// 库，见 [filmDbNeedsReopen]。
typedef FilmDbSignature = ({int length, int modifiedMs, int walLength});

/// 取工作库文件指纹：文件不在／读不出回 null（调用方按“须重开”
/// 处理，[open] 会如实报没导入／打不开）。
FilmDbSignature? filmDbFileSignature(File file) {
  try {
    final stat = file.statSync();
    // statSync 对不存在的文件不抛错，回 type == notFound、
    // size == -1 的 FileStat——须显式判 notFound（与
    // SqfliteActressDatabase.reloadIfChanged 同口径）。
    if (stat.type == FileSystemEntityType.notFound) return null;
    var walLength = 0;
    try {
      walLength = File('${file.path}-wal').lengthSync();
    } catch (_) {
      // 没有 -wal 文件就是 0（与 SqfliteActressDatabase 同口径）。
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

/// 换库判定（纯函数，单测钉死）：已开且路径与指纹都对得上才免重
/// 开；任一对不上就重开——
/// - 没开过 → 重开；
/// - 路径变了 → 重开；
/// - 同路径但指纹变了（导入换库同路径改名顶替）→ 重开；
/// - 当前文件不在（指纹 null）→ 重开（open 会报没导入）。
bool filmDbNeedsReopen({
  required bool isOpen,
  required String? openedPath,
  required FilmDbSignature? openedSignature,
  required String effectivePath,
  required FilmDbSignature? currentSignature,
}) {
  if (!isOpen) return true;
  if (openedPath != effectivePath) return true;
  if (openedSignature == null || currentSignature == null) return true;
  return openedSignature != currentSignature;
}

class FilmLibraryService implements FilmDbFallbackProvider {
  FilmLibraryService({required this.database, this.autoReplaceDomain = false});

  final ActressDatabase database;

  /// 开库时域名变了要不要自动批量替换用户库里的播放地址。
  /// 2026-11-23 用户令：不要全自动同步检查——默认关，只记不自动换；
  /// 手动调 replaceDomain() 仍可换。一次误记观测域名能把 34 万条
  /// 地址全改写到错域名上，自动跑的风险太大。
  final bool autoReplaceDomain;

  Database? _readDb;
  GenericDbSchema? _schema;
  String? _dbPath;
  String? _displayPath;
  FilmLibraryStateStore? _state;

  /// 本次打开时工作库文件的指纹（[open] 成功收尾时记，
  /// [close] 时清）：[_ensureFilmOpen] 拿它比对当前文件，
  /// 指纹变了说明导入换了库（同路径改名顶替），须关掉手里
  /// 那条旧连接重开——旧连接指着已改名成 .bak 的旧文件，
  /// 继续用它只会读到换库前的数据。
  FilmDbSignature? _openedSignature;

  /// 当前打开的是不是瘦身库（2026-11-29 新增并行格式）：
  /// open 时按 schema_meta 标记/结构探定（见
  /// [detectSlimLibraryDb]）。瘦身库在本服务里按严格结构同
  /// 级接待（[isStrict] 含它），各查询走瘦身分支改指现存字
  /// 段（分类=videos.category、标签=videos.tags 行内文本、
  /// 播放地址=video_play_urls），缺的字段（简介/发行日期/
  /// 类型名）回空、不编造。
  bool _isSlim = false;

  bool get isSlim => _isSlim;

  bool get isOpen => _readDb != null;

  /// 严格结构（女优库 videos 表）时为 true；瘦身库同级（其
  /// 查询分支在本文件内按 [_isSlim] 分流）。
  bool get isStrict =>
      _schema != null && (filmIsStrictVideosSchema(_schema!) || _isSlim);

  GenericDbSchema? get schema => _schema;

  String get dbPath => _dbPath ?? '';

  String get displayPath => _displayPath ?? '';

  String get fingerprint => _schema?.fingerprint ?? '';

  /// 打开内部工作库文件（只读连接；.sql 导入换库后重读）。
  /// 打开时比对域名：sidecar 里记的当前域名与库里实际主域名不一
  /// 样时，默认只记不自动换（见 [autoReplaceDomain]）；开关开着
  /// 才批量替换库里全部播放地址的域名并记数（只在打开时做一次，
  /// 不在列表滚动时反复做）。
  /// open() 实际会打开的路径（挑选口径的唯一出处，open()
  /// 与 _ensureFilmOpen 的守卫比对共用，不许两处分叉）：
  /// 只认内部工作库（导入落成的库）。2026-11-29 晚用户定版
  /// 「女优库只认导入版」：此前没导入时落 MYTV/db 外置 .db
  /// 兜底直读的路已摘除——工作库不在就是不在，open() 会在
  /// 工作库路径上如实报错、页面回未导入空态；外置 .db 改
  /// 走「挂载库」简易模式（mounted_library.dart）。
  Future<String> _effectiveDbPath() async {
    return actressWorkingDbPath();
  }

  Future<FilmLibraryOpenResult> open() async {
    await close();
    // 实际打开的路径见 _effectiveDbPath（只认内部工作库）；
    // 下面 openDatabase 本就是 readOnly。
    final effectivePath = await _effectiveDbPath();
    final probeFile = File(effectivePath);
    final dbPath = effectivePath;
    _dbPath = dbPath;
    _displayPath = path.basename(dbPath);
    if (dbPath.isEmpty) {
      return FilmLibraryOpenResult(
        dbPath: dbPath,
        displayPath: actressWorkingDbFileName,
        strict: false,
        total: 0,
        schema: const GenericDbSchema(tables: [], fingerprint: ''),
        domain: '',
        error: '还没有导入数据库：请在设置里导入 .sql 数据库',
      );
    }
    final file = probeFile;
    if (!file.existsSync() || file.lengthSync() == 0) {
      return FilmLibraryOpenResult(
        dbPath: dbPath,
        displayPath: path.basename(dbPath),
        strict: false,
        total: 0,
        schema: const GenericDbSchema(tables: [], fingerprint: ''),
        domain: '',
        error: '库文件不存在或为空：$dbPath',
      );
    }
    final db = await openDatabase(
      dbPath,
      readOnly: true,
      singleInstance: false,
    );
    // 2026-11-25 读库提速第二阶段：只读连接也设三条安全 PRAGMA
    // （与 SqfliteActressDatabase._openDbAt 同款，不改持久化；
    // 红线两条不在其中）。下面 open() 里的 countFilms() 与之后
    // 全部列表/聚合查询都走这条连接，直接受益。
    await SqfliteActressDatabase.applyReadSpeedPragmas(db);
    _readDb = db;
    final schema = await probeGenericDbSchema(db);
    _schema = schema;
    // 瘦身库探针（2026-11-29 并行格式）：没有 video_category
    // 表、严格结构判定不认，靠标记/结构探针单独识别，按严
    // 格级接待、各查询走瘦身分支。
    _isSlim = await detectSlimLibraryDb(db);
    final stateFile = File(path.join(path.dirname(dbPath), '影视库状态.json'));
    final state = FilmLibraryStateStore(file: stateFile);
    _state = state;
    final strict = filmIsStrictVideosSchema(schema) || _isSlim;
    if (!strict) {
      await db.close();
      _readDb = null;
      _schema = null;
      _state = null;
      return FilmLibraryOpenResult(
        dbPath: dbPath,
        displayPath: path.basename(dbPath),
        strict: false,
        total: 0,
        schema: schema,
        domain: '',
        error: '不是女优库数据库：请导入 .sql 数据库',
      );
    }
    final total = await countFilms();
    final domain = await _currentDomainFromDb();
    Map<String, int>? replaced;
    final stored = state.currentDomain(schema.fingerprint);
    final observed = state.observedDomain(schema.fingerprint);
    final effective = observed.isNotEmpty ? observed : domain;
    if (autoReplaceDomain &&
        stored.isNotEmpty &&
        effective.isNotEmpty &&
        stored != effective) {
      // 域名变了：批量替换后把新域名记为当前域名。
      replaced = await replaceDomain(stored, effective);
      state.saveCurrentDomain(schema.fingerprint, effective);
    } else if (stored.isEmpty && effective.isNotEmpty) {
      state.saveCurrentDomain(schema.fingerprint, effective);
    }
    // 存量库补登记（合并库在整库导入当时没登记上、或旧版导
    // 入的库）：按文件戳每进程每版本只试一次，后台跑、不挡
    // 开库；登记完分类栏就能按磁力口径出分类。来源名从最近
    // 一次导入记录取（兜底片命名用），取不到就留空走缺省名。
    // 瘦身库跳过补登记：分类直接读 videos.category 行内列，
    // 不靠磁力登记；且不在瘦身库文件里另建登记表。
    if (!_isSlim) {
      unawaited(() async {
        final meta = await loadActressDbImportMeta();
        await backfillMagnetAutoRegistration(
          dbPath,
          sourceName: meta?.sourceName ?? '',
        );
      }());
    }
    // 成功收尾才记指纹（域名替换若改了文件，记的是替换后的
    // 终态；下面任何一条早退 error 路都不记，_openedSignature
    // 保持 null，下次 _ensureFilmOpen 必重开）。
    _openedSignature = filmDbFileSignature(File(dbPath));
    return FilmLibraryOpenResult(
      dbPath: dbPath,
      displayPath: actressWorkingDbFileName,
      strict: strict,
      total: total,
      schema: schema,
      domain: effective,
      domainReplaced: replaced,
    );
  }

  Future<void> close() async {
    final db = _readDb;
    _readDb = null;
    _schema = null;
    _state = null;
    _isSlim = false;
    _openedSignature = null;
    _filmActressNames = null;
    await db?.close();
  }

  /// 库里实际主域名：严格结构取 m3u8_url 前 200 条非空地址的众数。
  Future<String> _currentDomainFromDb() async {
    final hosts = <String, int>{};
    void add(String url) {
      final host = filmPlayHost(url);
      if (host.isEmpty) return;
      hosts[host] = (hosts[host] ?? 0) + 1;
    }

    if (isStrict) {
      final db = _readDb;
      if (db != null) {
        if (_isSlim) {
          // 瘦身库没有 m3u8_url 列：域名采样改从播放地址表
          // 取前 200 条 http 地址。
          final rows = await db.rawQuery(
            'SELECT play_url FROM video_play_urls '
            "WHERE play_url LIKE 'http%' LIMIT 200",
          );
          for (final row in rows) {
            add(row['play_url']?.toString() ?? '');
          }
        } else {
          final rows = await db.rawQuery(
            'SELECT m3u8_url FROM videos WHERE m3u8_url IS NOT NULL '
            'AND m3u8_url <> \'\' LIMIT 200',
          );
          for (final row in rows) {
            add(row['m3u8_url']?.toString() ?? '');
          }
        }
      }
    }
    if (hosts.isEmpty) return '';
    return hosts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  }

  /// 批量替换播放地址域名：只换域名部分，路径与 hash 不动。
  /// 严格结构换 videos 三列 + actresses 头像 + index_categories 封面；
  /// 通用结构换映射里的播放地址列与封面列。返回每列改的行数。
  Future<Map<String, int>> replaceDomain(String oldHost, String newHost) async {
    if (oldHost.isEmpty ||
        newHost.isEmpty ||
        oldHost == newHost ||
        _dbPath == null) {
      return {};
    }
    final writer = await openDatabase(_dbPath!, singleInstance: false);
    try {
      final out = <String, int>{};
      if (isStrict) {
        // 瘦身库换域名落点：播放地址全在 video_play_urls、
        // 封面 videos.pic_url、头像 actresses.avatar（没有
        // 双胞胎列、没有 index_categories 表）。
        final columns = _isSlim
            ? [
                ('video_play_urls', 'play_url'),
                ('videos', 'pic_url'),
                ('actresses', 'avatar'),
              ]
            : [
                ('videos', 'm3u8_url'),
                ('videos', 'vod_play_url'),
                ('videos', 'pic_url'),
                ('actresses', 'avatar'),
                ('index_categories', 'cover_image'),
              ];
        for (final (table, column) in columns) {
          final changed = await writer.rawUpdate(
            'UPDATE "$table" SET "$column" = REPLACE("$column", ?, ?) '
            'WHERE "$column" LIKE ?',
            [oldHost, newHost, '%$oldHost%'],
          );
          out['$table.$column'] = changed;
        }
        return out;
      }
      final works = _schema?.worksTable;
      if (works == null) return {};
      final playCol = works.columnFor(GenericDbRole.playUrl);
      if (playCol != null) {
        out['${works.table}.$playCol'] = await writer.rawUpdate(
          'UPDATE "${works.table}" SET "$playCol" = '
          'REPLACE("$playCol", ?, ?) WHERE "$playCol" LIKE ?',
          [oldHost, newHost, '%$oldHost%'],
        );
      }
      final coverCol = works.columnFor(GenericDbRole.cover);
      if (coverCol != null && coverCol != playCol) {
        out['${works.table}.$coverCol'] = await writer.rawUpdate(
          'UPDATE "${works.table}" SET "$coverCol" = '
          'REPLACE("$coverCol", ?, ?) WHERE "$coverCol" LIKE ?',
          [oldHost, newHost, '%$oldHost%'],
        );
      }
      return out;
    } finally {
      await writer.close();
      // 替换改了文件：让绑定层下次打开重读（清掉通用读缓存）。
      await database.reloadIfChanged();
    }
  }

  /// 爬虫刚取到的播放地址记一笔域名（只记，不在这里替换；
  /// 替换在下次打开影视库时比对后做）。
  void noteObservedPlayUrl(String playUrl) {
    final state = _state;
    final fingerprint = this.fingerprint;
    if (state == null || fingerprint.isEmpty) return;
    state.noteObservedDomain(fingerprint, filmPlayHost(playUrl));
  }

  /// 分类列表：严格结构读 video_category 的主分类（按数量倒序）；
  /// 通用结构从映射的分类列取前 1000 条作品的去重分类。
  Future<List<(String, int)>> categories() async {
    final db = _readDb;
    if (db == null) return [];
    if (_isSlim) {
      // 瘦身库：分类就是 videos.category 行内列（没有
      // video_category 表，也没有磁力登记表可并集）。
      final rows = await db.rawQuery(
        'SELECT category AS main_category, COUNT(*) AS c FROM videos '
        'WHERE category IS NOT NULL AND category <> \'\' '
        'GROUP BY category ORDER BY c DESC',
      );
      return [
        for (final row in rows)
          (row['main_category'].toString(), (row['c'] as num).toInt()),
      ];
    }
    if (isStrict) {
      final rows = await db.rawQuery(
        'SELECT main_category, COUNT(*) AS c FROM video_category '
        'WHERE main_category IS NOT NULL AND main_category <> \'\' '
        'GROUP BY main_category ORDER BY c DESC',
      );
      final result = <(String, int)>[
        for (final row in rows)
          (row['main_category'].toString(), (row['c'] as num).toInt()),
      ];
      // 磁力分类库的分类跟着来源登记走（2026-11-27 动态
      // 分类）：导入了才出现、删库就消失；与主分类同名时
      // 按并集计数，不直接相加（同番号两边都有）。
      if (await _hasMagnetTables(db)) {
        try {
          final magnetRows = await db.rawQuery(
            'SELECT ml.category AS name, '
            'COUNT(DISTINCT mlw.vod_id) AS c '
            'FROM magnet_libraries ml '
            'JOIN magnet_library_works mlw '
            'ON mlw.library_id = ml.id '
            "WHERE TRIM(ml.category) <> '' "
            'GROUP BY ml.category',
          );
          for (final row in magnetRows) {
            final name = row['name'].toString();
            final index = result.indexWhere((e) => e.$1 == name);
            if (index < 0) {
              result.add((name, (row['c'] as num).toInt()));
            } else {
              final unionRows = await db.rawQuery(
                'SELECT COUNT(DISTINCT vod_id) AS c FROM ('
                'SELECT vod_id FROM video_category '
                'WHERE main_category = ? '
                'UNION SELECT mlw.vod_id '
                'FROM magnet_library_works mlw '
                'JOIN magnet_libraries ml ON ml.id = mlw.library_id '
                'WHERE ml.category = ?)',
                [name, name],
              );
              result[index] = (name, (unionRows.first['c'] as num).toInt());
            }
          }
        } catch (_) {
          // 登记读不到不拖垮原分类列表。
        }
      }
      return result;
    }
    return [];
  }

  /// 站点列表：严格结构读 videos.vod_play_from 去重；通用结构没有
  /// 站点列，返回空（界面不显示站点筛选）。
  Future<List<String>> sites() async {
    final db = _readDb;
    if (db == null || !isStrict) return [];
    if (_isSlim) {
      // 瘦身库：站点名在播放地址表的 play_from 里（只算
      // http 播放行，磁力行不算站点）。
      final rows = await db.rawQuery(
        'SELECT DISTINCT play_from FROM video_play_urls '
        "WHERE play_from IS NOT NULL AND play_from <> '' "
        "AND play_url LIKE 'http%' "
        'ORDER BY play_from',
      );
      return [for (final row in rows) row['play_from'].toString()];
    }
    final rows = await db.rawQuery(
      'SELECT DISTINCT vod_play_from FROM videos '
      'WHERE vod_play_from IS NOT NULL AND vod_play_from <> \'\' '
      'ORDER BY vod_play_from',
    );
    return [for (final row in rows) row['vod_play_from'].toString()];
  }

  /// 类型文件夹（2026-11-24 文件夹视图）：按 videos.type_name
  /// 分组计数（成人影片/国产精品/无码专区…，女优库 v3 实查 26 个
  /// 类型，总和 449,068），从多到少。注意它与 video_category
  /// 主分类（有码/无码/国产…）是两套不同的维度，别混。
  /// 选了标签时 [videoTag] 只算带该标签的作品（video_tag 表
  /// EXISTS 半连接；库里没有 video_tag 表时带标签的作品一条都
  /// 筛不出来，回空、不抛错、不暗地里回未过滤的数）；[category]
  /// 是 video_category 主分类（与标签 AND）。
  /// 作品表没有 type_name 列时回空，页里如实显示“暂无文件夹”。
  /// 一次全表聚合，调用方缓存着用，别每页都调。
  Future<List<(String, int)>> typeFolders({
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
  }) async {
    final db = _readDb;
    if (db == null) return [];
    // 瘦身库没有 type_name 维度：文件夹视图如实回空（页面
    // 显示“暂无文件夹”），不拿分类冒充类型。
    if (_isSlim) return [];
    if (isStrict) {
      if (videoTag.isNotEmpty && !await _hasVideoTagTable(db)) return [];
      final where = <String>[
        "v.type_name IS NOT NULL AND TRIM(v.type_name) <> ''",
      ];
      final args = <Object?>[];
      if (videoTag.isNotEmpty) {
        where.add(
          'EXISTS (SELECT 1 FROM video_tag vt '
          'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?)',
        );
        args.add(videoTag);
      }
      if (category.isNotEmpty) {
        where.add(await _categoryPredicate(db, category));
        await _addCategoryArgs(db, args, category);
      }
      final rows = await db.rawQuery(
        'SELECT v.type_name AS name, COUNT(*) AS c FROM videos v '
        'WHERE ${where.join(' AND ')} '
        'GROUP BY v.type_name ORDER BY c DESC',
        args,
      );
      return [
        for (final row in rows)
          (row['name'].toString(), (row['c'] as num).toInt()),
      ];
    }
    return [];
  }

  /// 类型文件夹封面（2026-11-24 文件夹卡片用封面）：每个类型取
  /// 该类型视频列表里第一条视频的 pic_url——与 [listFilms]
  /// （typeName + videoTag + category）同一过滤、同一排序
  /// （严格结构 ORDER BY vod_id，通用结构 ORDER BY rowid），即
  /// 点开文件夹后列表里第一条视频的封面。第一条视频没封面
  /// （pic_url 为空）或该类型一条视频都没有时回 ''，调用方
  /// 回落到原来的文件夹图标。
  /// 严格结构取法（2026-11-25 读库提速第二阶段改形）：原来每个
  /// 类型逐个调 [listFilms]（limit 1），26 次
  /// `WHERE type_name = ? ORDER BY vod_id` 无索引全表扫串行，
  /// 真库实测 5.2 秒（手机冷查 11–14 秒）。改成两条查询：先一次
  /// GROUP BY 取每类型最小 vod_id（与 listFilms 同过滤、同
  /// vod_id 升序，即列表第一条），再一次主键 IN 批量取 pic_url；
  /// 两条查询的结果在真库上与旧取法逐条比对一致（26/26，含
  /// resolveCoverUrl 同口径）。新索引 idx_moyi_v_type_vod 落下
  /// 后 GROUP BY 走覆盖索引（约 80ms）；没索引时约 400ms，仍比
  /// 旧取法快 10 倍。通用结构仍走逐条 listFilms（通用读出自带
  /// 分页，小库不慢）。
  /// 封面是装饰：调用方取不到也不该挡文件夹网格（页里包了
  /// try/catch，失败时整份回空、卡片全回落图标）。
  Future<Map<String, String>> typeFolderCovers({
    required List<String> typeNames,
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
  }) async {
    final covers = <String, String>{};
    if (typeNames.isEmpty) return covers;
    // 瘦身库无类型文件夹（见 typeFolders），封面全回空走
    // 图标回落。
    if (_isSlim) return {for (final name in typeNames) name: ''};
    if (isStrict) {
      final db = _readDb;
      if (db == null) return covers;
      if (videoTag.isNotEmpty && !await _hasVideoTagTable(db)) {
        return {for (final name in typeNames) name: ''};
      }
      final where = <String>[
        "v.type_name IS NOT NULL AND TRIM(v.type_name) <> ''",
      ];
      final args = <Object?>[];
      where.add(
        'v.type_name IN (${List.filled(typeNames.length, '?').join(',')})',
      );
      args.addAll(typeNames);
      if (videoTag.isNotEmpty) {
        where.add(
          'EXISTS (SELECT 1 FROM video_tag vt '
          'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?)',
        );
        args.add(videoTag);
      }
      if (category.isNotEmpty) {
        where.add(await _categoryPredicate(db, category));
        await _addCategoryArgs(db, args, category);
      }
      final mins = await db.rawQuery(
        'SELECT v.type_name AS name, MIN(v.vod_id) AS first_id '
        'FROM videos v '
        'WHERE ${where.join(' AND ')} GROUP BY v.type_name',
        args,
      );
      final firstByType = <String, String>{};
      final ids = <String>[];
      for (final row in mins) {
        final name = row['name']?.toString() ?? '';
        final firstId = row['first_id']?.toString() ?? '';
        if (name.isEmpty || firstId.isEmpty) continue;
        firstByType[name] = firstId;
        ids.add(firstId);
      }
      final picById = <String, String>{};
      if (ids.isNotEmpty) {
        final inList = List.filled(ids.length, '?').join(',');
        final picRows = await db.rawQuery(
          'SELECT vod_id, pic_url FROM videos WHERE vod_id IN ($inList)',
          ids,
        );
        for (final row in picRows) {
          picById[row['vod_id']?.toString() ?? ''] =
              row['pic_url']?.toString() ?? '';
        }
      }
      for (final name in typeNames) {
        final firstId = firstByType[name];
        covers[name] = firstId == null
            ? ''
            : resolveCoverUrl(picById[firstId] ?? '');
      }
      return covers;
    }
    for (final name in typeNames) {
      final first = await listFilms(
        typeName: name,
        videoTag: videoTag,
        category: category,
        genericTagKey: genericTagKey,
        offset: 0,
        limit: 1,
      );
      covers[name] = first.isEmpty ? '' : first.first.coverUrl;
    }
    return covers;
  }

  /// 标签列表（2026-11-24 标签筛选）：严格结构读主库的
  /// video_tag 表（与 SqfliteActressDatabase.dbTags 同口径）；
  /// 通用结构走读库的 tagFacet。回的 key 就是筛选时传给
  /// [typeFolders]/[listFilms] 的 genericTagKey（严格结构不用它，
  /// key 固定是 `video_tag.tag_name`）。须在 [open] 之后调，
  /// 没打开时回空。
  Future<({String key, List<(String, int)> values})> tags() async {
    if (_readDb == null) {
      return (key: '', values: const <(String, int)>[]);
    }
    if (isStrict) {
      final values = await database.dbTags();
      return (key: 'video_tag.tag_name', values: values);
    }
    return (key: '', values: const <(String, int)>[]);
  }

  /// 标签代表作品封面（2026-12-21 用户令「标签改成女优库
  /// 那种 卡片列表带作品 点击标签进入视频列表」）：每个标
  /// 签取一部带封面作品的封面+标题摆标签卡（照女优卡：
  /// 图在上、名字居中、作品数在下），点卡进该标签视频
  /// 列表。取法一条查询批量：有 video_tag 关联表（yk92
  /// 起瘦身库也有）走标签表 JOIN 取每标签最小 vod_id 的
  /// 有封面有播放链接作品，再主键 IN 批量取封面标题；瘦
  /// 身库无关联表时一次扫行内标签、在 Dart 侧拆分认领
  /// （与 dbTags 同一趟全量口径，找到齐就停）；非严格结
  /// 构逐标签 listFilms 取第一条。封面是装饰，取不到回空
  /// 占位、不挡标签卡列表。
  Future<Map<String, ({String cover, String title})>> tagWorkCovers(
    List<String> tagNames,
  ) async {
    final wanted = {
      for (final name in tagNames)
        if (name.trim().isNotEmpty) name.trim(),
    };
    final out = <String, ({String cover, String title})>{};
    if (wanted.isEmpty) return out;
    try {
      final db = _readDb;
      if (isStrict && db != null) {
        if (await _hasVideoTagTable(db)) {
          final names = wanted.toList();
          final inList = List.filled(names.length, '?').join(',');
          final mins = await db.rawQuery(
            'SELECT vt.tag_name AS name, MIN(v.vod_id) AS first_id '
            'FROM video_tag vt '
            'JOIN videos v ON v.vod_id = vt.vod_id '
            'WHERE vt.tag_name IN ($inList) '
            "AND TRIM(COALESCE(v.pic_url, '')) <> '' "
            'AND ${await _hasPlayLinkPredicate(db)} '
            'GROUP BY vt.tag_name',
            names,
          );
          final firstByTag = <String, String>{};
          final ids = <String>[];
          for (final row in mins) {
            final name = row['name']?.toString() ?? '';
            final firstId = row['first_id']?.toString() ?? '';
            if (name.isEmpty || firstId.isEmpty) continue;
            firstByTag[name] = firstId;
            ids.add(firstId);
          }
          if (ids.isNotEmpty) {
            final idList = List.filled(ids.length, '?').join(',');
            final rows = await db.rawQuery(
              'SELECT vod_id, title, pic_url FROM videos '
              'WHERE vod_id IN ($idList)',
              ids,
            );
            final byId = {
              for (final row in rows) row['vod_id']?.toString() ?? '': row,
            };
            for (final entry in firstByTag.entries) {
              final row = byId[entry.value];
              if (row == null) continue;
              out[entry.key] = (
                cover: resolveCoverUrl(row['pic_url']?.toString() ?? ''),
                title: row['title']?.toString() ?? '',
              );
            }
          }
          return out;
        }
        if (_isSlim) {
          final rows = await db.rawQuery(
            'SELECT title, pic_url, tags FROM videos '
            "WHERE TRIM(COALESCE(pic_url, '')) <> '' "
            "AND tags IS NOT NULL AND tags <> '' "
            'ORDER BY vod_id',
          );
          for (final row in rows) {
            if (out.length >= wanted.length) break;
            final text = row['tags']?.toString() ?? '';
            for (final part in text.split('|')) {
              final tag = part.trim();
              if (!wanted.contains(tag) || out.containsKey(tag)) continue;
              out[tag] = (
                cover: resolveCoverUrl(row['pic_url']?.toString() ?? ''),
                title: row['title']?.toString() ?? '',
              );
            }
          }
          return out;
        }
        return out;
      }
      for (final name in wanted) {
        final first = await listFilms(videoTag: name, offset: 0, limit: 1);
        if (first.isEmpty) continue;
        out[name] = (cover: first.first.coverUrl, title: first.first.title);
      }
    } catch (_) {
      // 封面取不到不挡标签卡，缺的走占位。
    }
    return out;
  }

  Future<bool> _hasVideoTagTable(Database db) async {
    final rows = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM sqlite_master "
      "WHERE type = 'table' AND name = 'video_tag'",
    );
    return ((rows.first['c'] as num?)?.toInt() ?? 0) > 0;
  }

  /// 磁力分类库来源登记表在不在（2026-11-27）：在，分类口径
  /// 就要把来源登记并进主分类（见 [_categoryPredicate]）；
  /// 不在（从没并存导入过磁力库）一切走原口径。探针按连接
  /// 记缓存，连接换了重探（与 actress_database 同款）。
  Database? _magnetProbeDb;
  bool? _magnetProbeValue;

  Future<bool> _hasMagnetTables(Database db) async {
    if (identical(_magnetProbeDb, db) && _magnetProbeValue != null) {
      return _magnetProbeValue!;
    }
    var result = false;
    try {
      final rows = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM sqlite_master "
        "WHERE type = 'table' AND name IN "
        "('magnet_libraries', 'magnet_library_works')",
      );
      result = ((rows.first['c'] as num?)?.toInt() ?? 0) >= 2;
    } catch (_) {
      result = false;
    }
    _magnetProbeDb = db;
    _magnetProbeValue = result;
    return result;
  }

  /// 有播放链接才显示（2026-12-20 用户令「没有播放链接先不
  /// 要显示有播放链接才显示出来」）：8k 新合并进库的作品播放
  /// 链接还没爬下来时整批挂在女优作品列表里，点开全是暂无
  /// 可播线路。作品列表/计数/片库/榜单一律只回带非空播放
  /// 链接的行（video_play_urls 任一行非空，磁力行也算有链
  /// 接、详情能走网盘；完整库另认 m3u8_url/vod_play_url
  /// 列），链接爬到合并进库后自动出现，不删库数据。与查询
  /// 层 ActressLibraryDbFallback._hasPlayLinkSql 同口径。
  /// 探针按连接记缓存（完整库不保证有播放地址表）。
  Database? _playUrlsProbeDb;
  bool? _playUrlsProbeValue;

  Future<String> _hasPlayLinkPredicate(Database db) async {
    if (!identical(_playUrlsProbeDb, db) || _playUrlsProbeValue == null) {
      var result = false;
      try {
        final rows = await db.rawQuery(
          "SELECT COUNT(*) AS c FROM sqlite_master "
          "WHERE type = 'table' AND name = 'video_play_urls'",
        );
        result = ((rows.first['c'] as num?)?.toInt() ?? 0) > 0;
      } catch (_) {
        result = false;
      }
      _playUrlsProbeDb = db;
      _playUrlsProbeValue = result;
    }
    final parts = <String>[
      if (_playUrlsProbeValue!)
        'EXISTS (SELECT 1 FROM video_play_urls pu '
            'WHERE pu.vod_id = v.vod_id '
            "AND TRIM(COALESCE(pu.play_url, '')) <> '')",
      if (!_isSlim) ...[
        "TRIM(COALESCE(v.m3u8_url, '')) <> ''",
        "TRIM(COALESCE(v.vod_play_url, '')) <> ''",
      ],
    ];
    return parts.isEmpty ? '1=0' : '(${parts.join(' OR ')})';
  }

  /// 标签关键词支（2026-12-21 用户令首页按数据库标签和分
  /// 类新增分类）：瘦身库标签在 videos.tags 行内文本、含关
  /// 键词即归属；完整库认 video_tag 标签名含关键词、或
  /// type_name 本身含关键词（截图分类本就是完整库的
  /// type_name 维度）。参数随支追加进 [args]。
  Future<String> _tagKeywordBranch(
    Database db,
    List<String> keywords,
    List<Object?> args,
  ) async {
    if (_isSlim) {
      args.addAll([for (final key in keywords) '%$key%']);
      return '(${List.filled(keywords.length, 'v.tags LIKE ?').join(' OR ')})';
    }
    final parts = <String>[
      '(${List.filled(keywords.length, 'v.type_name LIKE ?').join(' OR ')})',
    ];
    args.addAll([for (final key in keywords) '%$key%']);
    if (await _hasVideoTagTable(db)) {
      parts.add(
        'EXISTS (SELECT 1 FROM video_tag vt WHERE vt.vod_id = v.vod_id '
        'AND (${List.filled(keywords.length, 'vt.tag_name LIKE ?').join(' OR ')}))',
      );
      args.addAll([for (final key in keywords) '%$key%']);
    }
    return '(${parts.join(' OR ')})';
  }

  /// 分类谓词（2026-11-27 磁力分类库动态分类）：作品属于某
  /// 分类的口径＝video_category 主分类 ∪ 磁力库来源登记里
  /// 该分类带来的作品。同番号作品在主库已有别的分类时，
  /// 磁力分类页照样能看到它；没导入的分类不出现，删库后
  /// 登记没了、分类随之消失。没有登记表的库走原谓词。
  ///
  /// 有码/无码两类是例外（2026-11-29 用户令：按 123AV 的
  /// 有码/无码分类关联显示）：123AV 把有码/无码当全库的主
  /// 轴——一部作品算有码，看的是它本身的马赛克归属，不是
  /// 它恰好被堆在哪一格单标签里。本地库的主分类是单标签
  /// （有码与国产/4K 互斥），精确匹配会把「日本有码」「素
  /// 人有码系列」这类复合主分类、以及主分类挂在别格但类
  /// 型名是「无码专区」的作品漏在桶外。改按关联判：作品
  /// 的分类字段（主分类或类型名）带「有码」标记就算有码、
  /// 带「无码」标记就算无码（母库实测两标记零冲突、零重
  /// 叠）；两个字段都没标记的作品不硬塞，仍只在最新/全部
  /// 与它自己的分类里出现。磁力库来源登记那一支口径不变
  /// （按登记的分类名精确命中）。
  Future<String> _categoryPredicate(Database db, String category) async {
    if (_isSlim) {
      // 瘦身库：分类只有 videos.category 一个字段——有码/
      // 无码按分类名带标记判（与名单侧瘦身口径一致；类型
      // 名那一支字段不存在、不参与），普通分类精确匹配。
      // 没有磁力登记表，不拼并集支。
      return (category == '有码' || category == '无码')
          ? 'v.category LIKE ?'
          : 'v.category = ?';
    }
    final mosaic = category == '有码' || category == '无码';
    final libraryBranch = mosaic
        ? 'v.vod_id IN (SELECT vc2.vod_id FROM video_category vc2 '
              'JOIN videos v2 ON v2.vod_id = vc2.vod_id '
              'WHERE vc2.main_category LIKE ? OR v2.type_name LIKE ?)'
        : 'v.vod_id IN (SELECT vod_id FROM video_category '
              'WHERE main_category = ?)';
    if (!await _hasMagnetTables(db)) return libraryBranch;
    if (mosaic) {
      return '($libraryBranch OR v.vod_id IN '
          '(SELECT mlw.vod_id FROM magnet_library_works mlw '
          'JOIN magnet_libraries ml ON ml.id = mlw.library_id '
          'WHERE ml.category = ?))';
    }
    return 'v.vod_id IN (SELECT vod_id FROM video_category '
        'WHERE main_category = ? '
        'UNION SELECT mlw.vod_id FROM magnet_library_works mlw '
        'JOIN magnet_libraries ml ON ml.id = mlw.library_id '
        'WHERE ml.category = ?)';
  }

  /// 与 [_categoryPredicate] 配对的参数追加：普通分类并集谓
  /// 词有两个占位符、分类名加两遍；有码/无码关联谓词是主
  /// 分类、类型名两个 LIKE 占位符（磁力支再加一个分类名）。
  Future<void> _addCategoryArgs(
    Database db,
    List<Object?> args,
    String category,
  ) async {
    if (_isSlim) {
      // 与瘦身谓词配对：两种形态都只有一个占位符。
      args.add(
        (category == '有码' || category == '无码') ? '%$category%' : category,
      );
      return;
    }
    if (category == '有码' || category == '无码') {
      args.add('%$category%');
      args.add('%$category%');
    } else {
      args.add(category);
    }
    if (await _hasMagnetTables(db)) args.add(category);
  }

  /// 一部作品的全部播放线路（video_play_urls 原始行）：详情
  /// 页判磁力线、取磁力地址用。没开库/非严格结构回空。
  Future<List<ActressPlayLine>> playUrlsFor(String vodId) async {
    final db = _readDb;
    if (db == null || !isStrict) return const [];
    try {
      final rows = await db.rawQuery(
        'SELECT play_url, play_from FROM video_play_urls '
        'WHERE vod_id = ?',
        [vodId],
      );
      return [
        for (final row in rows)
          ActressPlayLine(
            url: row['play_url']?.toString() ?? '',
            from: row['play_from']?.toString() ?? '',
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 一批作品里带磁力线路的：vod_id → 磁力地址列表（列表页
  /// 给卡片算网盘三态用）。分批查，避开 SQLite 变量上限。
  Future<Map<String, List<String>>> magnetUrlsForWorks(
    List<String> vodIds,
  ) async {
    final db = _readDb;
    if (db == null || !isStrict || vodIds.isEmpty) return const {};
    final out = <String, List<String>>{};
    for (var start = 0; start < vodIds.length; start += 400) {
      final end = start + 400 > vodIds.length ? vodIds.length : start + 400;
      final chunk = vodIds.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      try {
        final rows = await db.rawQuery(
          'SELECT vod_id, play_url, play_from FROM video_play_urls '
          'WHERE vod_id IN ($placeholders)',
          chunk,
        );
        for (final row in rows) {
          final line = ActressPlayLine(
            url: row['play_url']?.toString() ?? '',
            from: row['play_from']?.toString() ?? '',
          );
          if (!line.isMagnet) continue;
          final vodId = row['vod_id']?.toString() ?? '';
          if (vodId.isEmpty) continue;
          out.putIfAbsent(vodId, () => []).add(line.url);
        }
      } catch (_) {
        return out;
      }
    }
    return out;
  }

  /// 列表：严格结构 SQL 直查（分类/站点/女优/关键词四筛，再加
  /// 类型名 [typeName] 与标签 [videoTag] 两筛）；通用结构走
  /// 通用读出 + 内存里按分类筛（通用读出只有标题/番号搜）。
  /// [genericTagKey] 是通用结构下标签筛选的 filters 键（[tags]
  /// 回的 key）；通用结构下标签非空但 key 为空时回空（筛不出，
  /// 不暗地里回未过滤的列表）；类型名非空但作品表没有 type_name
  /// 列时同样回空。
  Future<List<FilmLibraryEntry>> listFilms({
    String category = '',
    String site = '',
    String actress = '',
    String query = '',
    String typeName = '',
    String videoTag = '',
    String genericTagKey = '',
    String letter = '',
    String sort = '',
    required int offset,
    required int limit,
  }) async {
    final db = _readDb;
    if (db == null) return [];
    if (isStrict) {
      // 瘦身库没有类型维度：按类型筛直接回空，不硬凑。
      if (_isSlim && typeName.isNotEmpty) return [];
      final where = <String>[await _hasPlayLinkPredicate(db)];
      final args = <Object?>[];
      if (category.isNotEmpty) {
        where.add(await _categoryPredicate(db, category));
        await _addCategoryArgs(db, args, category);
      }
      if (site.isNotEmpty) {
        if (_isSlim) {
          // 瘦身库站点筛走播放地址表的来源名（http 行）。
          where.add(
            'EXISTS (SELECT 1 FROM video_play_urls pu '
            'WHERE pu.vod_id = v.vod_id AND pu.play_from = ? '
            "AND pu.play_url LIKE 'http%')",
          );
        } else {
          where.add('v.vod_play_from = ?');
        }
        args.add(site);
      }
      if (actress.isNotEmpty) {
        where.add(
          'v.vod_id IN (SELECT vod_id FROM video_actress '
          'WHERE cate_id = ?)',
        );
        args.add(actress);
      }
      if (typeName.isNotEmpty) {
        where.add('v.type_name = ?');
        args.add(typeName);
      }
      if (videoTag.isNotEmpty) {
        if (_isSlim) {
          // 瘦身库标签走行内列整段匹配。
          where.add(slimTagMatchSql('v.tags'));
          args.addAll(slimTagMatchArgs(videoTag));
        } else {
          if (!await _hasVideoTagTable(db)) return [];
          where.add(
            'EXISTS (SELECT 1 FROM video_tag vt '
            'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?)',
          );
          args.add(videoTag);
        }
      }
      if (letter.isNotEmpty) {
        if (letter == '0-9') {
          where.add(
            "(substr(v.vod_id, 1, 1) BETWEEN '0' AND '9' "
            "OR substr(v.title, 1, 1) BETWEEN '0' AND '9')",
          );
        } else {
          where.add('(v.vod_id LIKE ? OR v.vod_id LIKE ? OR v.title LIKE ?)');
          args.addAll([
            '${letter.toLowerCase()}%',
            '${letter.toUpperCase()}%',
            '$letter%',
          ]);
        }
      }
      final q = query.trim();
      if (q.isNotEmpty) {
        // 多词 + 分隔符归一（2026-12-05 模糊搜索令：
        // `ssis 001` 要能搜到 `SSIS-001`，`三上 悠亚` 要能搜到
        // `三上悠亚`）。序号前缀兼容（2026-11-29）保留：带序号
        // 前缀的词另补一记正番号 bare 形的 vod_id 匹配。
        final clause = buildSearchMatch(
          columns: const ['v.title', 'v.vod_id'],
          query: q,
        );
        final bare = avCodeBareForm(q);
        if (bare != null) {
          where.add('((${clause.sql}) OR v.vod_id LIKE ?)');
          args.addAll([...clause.args, '%${bare.toLowerCase()}%']);
        } else {
          where.add('(${clause.sql})');
          args.addAll(clause.args);
        }
      }
      // 2026-11-22 加载优化：原来一页 60 行也要先对 34 万行做
      // LEFT JOIN video_actress + GROUP BY v.vod_id 再 LIMIT，
      // 首页实测 0.09~0.35 秒、翻到 100 页（OFFSET 6000）要
      // 1.6~3.5 秒；改成两步——先只查 videos + video_category
      // 取本页 60 行（主键序，无 JOIN 无 GROUP，实测约 0.01 秒），
      // 再一次 GROUP_CONCAT 批量取这 60 行的女优名。结果与改前
      // 完全一致（vod_id 是主键，本来就没有重复行可去重）。
      if (_isSlim) {
        // 瘦身库取行：缺列（播放地址/日期/类型/简介）回空占
        // 位，分类读行内列；播放地址随后由
        // _strictRowsWithActresses 从 video_play_urls 批量补。
        final slimRows = await db.rawQuery(
          'SELECT v.vod_id, v.title, v.pic_url, '
          "'' AS m3u8_url, '' AS vod_play_url, '' AS vod_play_from, "
          "'' AS vod_pubdate, '' AS vod_remarks, '' AS type_name, "
          "'' AS vod_content, v.category AS main_category, v.tags AS tags "
          'FROM videos v '
          '${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'} '
          '${sort == 'latest'
              ? 'ORDER BY v.vod_id DESC'
              : sort == 'title'
              ? 'ORDER BY v.title ASC, v.vod_id ASC'
              : 'ORDER BY v.vod_id'} LIMIT ? OFFSET ?',
          [...args, limit, offset],
        );
        return _strictRowsWithActresses(slimRows);
      }
      final rows = await db.rawQuery(
        'SELECT v.vod_id, v.title, v.pic_url, v.m3u8_url, v.vod_play_url, '
        'v.vod_play_from, v.vod_pubdate, v.vod_remarks, v.type_name, '
        'v.vod_content, vc.main_category '
        'FROM videos v '
        'LEFT JOIN video_category vc ON vc.vod_id = v.vod_id '
        '${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'} '
        '${sort == 'latest'
            ? 'ORDER BY v.vod_pubdate DESC, v.vod_id ASC'
            : sort == 'title'
            ? 'ORDER BY v.title ASC, v.vod_id ASC'
            : 'ORDER BY v.vod_id'} LIMIT ? OFFSET ?',
        [...args, limit, offset],
      );
      return _strictRowsWithActresses(rows);
    }
    return [];
  }

  Future<int> countFilms({
    String category = '',
    String site = '',
    String actress = '',
    String query = '',
    String typeName = '',
    String videoTag = '',
    String genericTagKey = '',
  }) async {
    final db = _readDb;
    if (db == null) return 0;
    if (isStrict) {
      // 与 listFilms 同一过滤口径（瘦身分支同理）。
      if (_isSlim && typeName.isNotEmpty) return 0;
      final where = <String>[await _hasPlayLinkPredicate(db)];
      final args = <Object?>[];
      if (category.isNotEmpty) {
        where.add(await _categoryPredicate(db, category));
        await _addCategoryArgs(db, args, category);
      }
      if (site.isNotEmpty) {
        if (_isSlim) {
          where.add(
            'EXISTS (SELECT 1 FROM video_play_urls pu '
            'WHERE pu.vod_id = v.vod_id AND pu.play_from = ? '
            "AND pu.play_url LIKE 'http%')",
          );
        } else {
          where.add('v.vod_play_from = ?');
        }
        args.add(site);
      }
      if (actress.isNotEmpty) {
        where.add(
          'v.vod_id IN (SELECT vod_id FROM video_actress '
          'WHERE cate_id = ?)',
        );
        args.add(actress);
      }
      if (typeName.isNotEmpty) {
        where.add('v.type_name = ?');
        args.add(typeName);
      }
      if (videoTag.isNotEmpty) {
        if (_isSlim) {
          where.add(slimTagMatchSql('v.tags'));
          args.addAll(slimTagMatchArgs(videoTag));
        } else {
          if (!await _hasVideoTagTable(db)) return 0;
          where.add(
            'EXISTS (SELECT 1 FROM video_tag vt '
            'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?)',
          );
          args.add(videoTag);
        }
      }
      final q = query.trim();
      if (q.isNotEmpty) {
        // 多词 + 分隔符归一（2026-12-05 模糊搜索令：
        // `ssis 001` 要能搜到 `SSIS-001`，`三上 悠亚` 要能搜到
        // `三上悠亚`）。序号前缀兼容（2026-11-29）保留：带序号
        // 前缀的词另补一记正番号 bare 形的 vod_id 匹配。
        final clause = buildSearchMatch(
          columns: const ['v.title', 'v.vod_id'],
          query: q,
        );
        final bare = avCodeBareForm(q);
        if (bare != null) {
          where.add('((${clause.sql}) OR v.vod_id LIKE ?)');
          args.addAll([...clause.args, '%${bare.toLowerCase()}%']);
        } else {
          where.add('(${clause.sql})');
          args.addAll(clause.args);
        }
      }
      // 2026-11-25 读库提速第二阶段：总数按“库指纹 + 过滤条件”
      // 缓存 5 分钟（NvkuEntryCache，与作品第一页同口径）——带
      // 类型筛选的总数真库实测约 0.9 秒、带标签约 1.1 秒，文件夹
      // 每次打开、切分类都重跑；缓存后第二次直接回。手动刷新/
      // 同步完成调 NvkuEntryCache.clear() 全清。
      final stamp = NvkuEntryCache.dbStamp(dbPath);
      final filterKey = [
        category,
        site,
        actress,
        q,
        typeName,
        videoTag,
        genericTagKey,
      ].join('|');
      final cachedCount = NvkuEntryCache.count(stamp, 'countFilms', filterKey);
      if (cachedCount != null) return cachedCount;
      // vod_id 是主键、谓词全是 IN/EXISTS 无 JOIN 放大，
      // COUNT(DISTINCT) 是纯浪费：真库 81 万行实测 48ms→
      // 12ms，开库每次都要付（2026-12-15 加载慢定根）。
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM videos v '
        '${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}',
        args,
      );
      final total = (rows.first['c'] as num?)?.toInt() ?? 0;
      NvkuEntryCache.putCount(stamp, 'countFilms', filterKey, total);
      return total;
    }
    return 0;
  }

  /// 厂商标题证据分支（2026-12-21 分类数据库批）：一本道/
  /// Caribbeancom/东京热这类日期码厂商，标题或番号里带厂
  /// 商名即归属（证据表见 missavMakerEvidence），与主分类/
  /// 厂牌分支 OR。关键词小写比对、LIKE 元字符转义。
  static String _titleKeywordBranch(List<String> keywords, List<Object?> args) {
    final parts = <String>[];
    for (final keyword in keywords) {
      final clean = keyword.trim().toLowerCase();
      if (clean.isEmpty) continue;
      final escaped = clean
          .replaceAll(r'\', r'\\')
          .replaceAll('%', r'\%')
          .replaceAll('_', r'\_');
      parts.add(
        "(LOWER(v.title) LIKE ? ESCAPE '\\' "
        "OR LOWER(v.vod_id) LIKE ? ESCAPE '\\')",
      );
      args.addAll(['%$escaped%', '%$escaped%']);
    }
    return parts.join(' OR ');
  }

  /// 直播内置片库（whos_lib）读库分页（2026-11-23 v58 验机）：
  /// 内置片库原来只读 documents/actress_json/ 里的 whos.json /
  /// mjv011.json，v58 删了包内 whos.json、用户又定 App 里不内置
  /// 任何 JSON，没那两个文件就确定性播不了；改成优先读本地数据库
  /// （.sql 导入落成的内部工作库，地址封面都有），没库才读 JSON。
  /// 只读严格结构库；打不开/非严格结构回空，不抛错。
  /// 排序是最新在前（vod_pubdate 倒序，不是 listFilms 的 vod_id
  /// 字典序）；brand 按番号前缀筛（`rki-%`，走 vod_id 主键前缀）；
  /// query 搜标题/番号（前导 % LIKE，大库上本来就慢，只在用户
  /// 主动搜时跑）；videoCategory 按 video_category 主分类筛
  /// （有码/无码/国产…，空着不过滤；空分类的只在“全部”里出现）。
  /// rankedOnly 只取 video_ranking 表里的榜单视频，按表内顺序排
  /// （2026-11-25 排行榜接真榜：榜单就 50 条，别再拿最新冒充）。
  /// [videoCategories]/[brands] 是 MissAV 框架映射口径
  /// （2026-11-29）：一组库主分类名 + 一组厂牌键，作品的
  /// 主分类命中任一名（各名仍走 [_categoryPredicate] 的
  /// 关联口径）或番号厂牌命中任一键即归属，两组之间是 OR；
  /// 任一组非空时启用这套口径，单值 [brand]/[videoCategory]
  /// 被忽略（旧调用方不传新参，行为不变）。
  /// [recentMergedFirst]（2026-12-21 用户令「最近更新显示
  /// 本地数据库最近合并过来的」）：瘦身库没有发行日期也
  /// 没有合并时间（WITHOUT ROWID、无时间列），最近合并的
  /// 唯一库内信号是播放线路来源——带最近合并来源线路
  /// （非 [kStaticPlayFroms] 静态来源，名单外新合并来源
  /// 自动认，见 [kRecentMergePlayFroms]）的作品排前面并
  /// 按来源轮转交错，其余按番号倒序接后；完整库本就按
  /// 发行日期倒序、新合并的新作
  /// 日期新自然靠前，不另改序。
  Future<List<FilmLibraryEntry>> listLibraryFilms({
    String brand = '',
    String query = '',
    String videoCategory = '',
    List<String> videoCategories = const [],
    List<String> brands = const [],
    List<String> titleKeywords = const [],
    List<String> tagKeywords = const [],
    bool rankedOnly = false,
    bool recentMergedFirst = false,
    String videoTag = '',
    String letter = '',
    String sort = '',
    required int offset,
    required int limit,
  }) async {
    try {
      if (!await _ensureFilmOpen() || !isStrict) return const [];
      final db = _readDb;
      if (db == null) return const [];
      // 瘦身库没有 video_ranking 表：榜单如实回空，不拿最
      // 新列表冒充榜单（与原口径同一精神）。
      if (_isSlim && rankedOnly) return const [];
      final where = <String>[await _hasPlayLinkPredicate(db)];
      final args = <Object?>[];
      final cleanBrand = brand.trim().toLowerCase();
      final cleanCategories = [
        for (final name in videoCategories)
          if (name.trim().isNotEmpty) name.trim(),
      ];
      final cleanBrands = [
        for (final key in brands)
          if (key.trim().isNotEmpty) key.trim().toLowerCase(),
      ];
      final cleanKeywords = [
        for (final key in titleKeywords)
          if (key.trim().isNotEmpty) key.trim().toLowerCase(),
      ];
      final cleanTagKeywords = [
        for (final key in tagKeywords)
          if (key.trim().isNotEmpty) key.trim(),
      ];
      if (cleanCategories.isNotEmpty ||
          cleanBrands.isNotEmpty ||
          cleanKeywords.isNotEmpty ||
          cleanTagKeywords.isNotEmpty) {
        final branches = <String>[];
        for (final name in cleanCategories) {
          branches.add('(${await _categoryPredicate(db, name)})');
          await _addCategoryArgs(db, args, name);
        }
        if (cleanBrands.isNotEmpty) {
          branches.add(
            '(${List.filled(cleanBrands.length, 'v.vod_id LIKE ?').join(' OR ')})',
          );
          args.addAll([for (final key in cleanBrands) '$key-%']);
        }
        if (cleanKeywords.isNotEmpty) {
          branches.add('(${_titleKeywordBranch(cleanKeywords, args)})');
        }
        if (cleanTagKeywords.isNotEmpty) {
          branches.add(await _tagKeywordBranch(db, cleanTagKeywords, args));
        }
        where.add('(${branches.join(' OR ')})');
      } else {
        if (cleanBrand.isNotEmpty) {
          where.add('v.vod_id LIKE ?');
          args.add('$cleanBrand-%');
        }
        final cleanVideoCategory = videoCategory.trim();
        if (cleanVideoCategory.isNotEmpty) {
          where.add(await _categoryPredicate(db, cleanVideoCategory));
          await _addCategoryArgs(db, args, cleanVideoCategory);
        }
      }
      final q = query.trim();
      if (q.isNotEmpty) {
        // 多词 + 分隔符归一（2026-12-05 模糊搜索令：
        // `ssis 001` 要能搜到 `SSIS-001`，`三上 悠亚` 要能搜到
        // `三上悠亚`）。序号前缀兼容（2026-11-29）保留：带序号
        // 前缀的词另补一记正番号 bare 形的 vod_id 匹配。
        final clause = buildSearchMatch(
          columns: const ['v.title', 'v.vod_id'],
          query: q,
        );
        final bare = avCodeBareForm(q);
        if (bare != null) {
          where.add('((${clause.sql}) OR v.vod_id LIKE ?)');
          args.addAll([...clause.args, '%${bare.toLowerCase()}%']);
        } else {
          where.add('(${clause.sql})');
          args.addAll(clause.args);
        }
      }
      // 二级筛选统一条（2026-12-27 用户截图令）：标签与分类
      // AND 组合（原先标签只在「类型」类别里、与分类互斥）；
      // 字母按番号/标题首字；排序见下方 ORDER BY。
      if (videoTag.trim().isNotEmpty) {
        if (_isSlim) {
          where.add(slimTagMatchSql('v.tags'));
          args.addAll(slimTagMatchArgs(videoTag.trim()));
        } else {
          if (!await _hasVideoTagTable(db)) return const [];
          where.add(
            'EXISTS (SELECT 1 FROM video_tag vt '
            'WHERE vt.vod_id = v.vod_id AND vt.tag_name = ?)',
          );
          args.add(videoTag.trim());
        }
      }
      if (letter.isNotEmpty) {
        if (letter == '0-9') {
          where.add(
            "(substr(v.vod_id, 1, 1) BETWEEN '0' AND '9' "
            "OR substr(v.title, 1, 1) BETWEEN '0' AND '9')",
          );
        } else {
          where.add('(v.vod_id LIKE ? OR v.vod_id LIKE ? OR v.title LIKE ?)');
          args.addAll([
            '${letter.toLowerCase()}%',
            '${letter.toUpperCase()}%',
            '$letter%',
          ]);
        }
      }
      // 排行榜走 JOIN：沿 video_ranking 的 rowid 顺序扫（就 50 行），
      // 每行主键查 videos，比 IN + 相关子查询排序快（热缓存 0.001 秒）。
      if (_isSlim) {
        // 瘦身库形态：无 video_category JOIN、无发行日期列
        // ——排序没有日期依据，按番号序（裁决：不冒充时间
        // 序）；缺列回空占位，播放地址随后批量补。
        const slimSelect =
            'SELECT v.vod_id, v.title, v.pic_url, '
            "'' AS m3u8_url, '' AS vod_play_url, '' AS vod_play_from, "
            "'' AS vod_pubdate, '' AS vod_remarks, '' AS type_name, "
            "'' AS vod_content, v.category AS main_category, v.tags AS tags "
            'FROM videos v ';
        final whereSql = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
        if (!recentMergedFirst || sort.isNotEmpty) {
          final slimOrder = sort == 'latest'
              ? 'ORDER BY v.vod_id DESC'
              : sort == 'title'
              ? 'ORDER BY v.title ASC, v.vod_id ASC'
              : 'ORDER BY v.vod_id ASC';
          final slimRows = await db.rawQuery(
            '$slimSelect$whereSql '
            '$slimOrder LIMIT ? OFFSET ?',
            [...args, limit, offset],
          );
          return await _strictRowsWithActresses(slimRows);
        }
        // 最近合并优先（见函数头）：带最近合并来源线路的作
        // 品整段排前、其余番号倒序接后。最近合并来源 =
        // 非静态来源（[kStaticPlayFroms] 与 m3u: 导入源除
        // 外全部），新合库标了新来源名自动进来，不用改壳
        // 加名单（2026-12-22 用户令每次合并新增都要在最
        // 近更新体现；瑟瑟漏名单整批看不见即此定根）。段
        // 内按来源轮转交错：每部作品认它最新那个合并来源
        // （名单外新来源最前、名单内按 [kRecentMergePlayFroms]
        // 顺序），各来源组内番号倒序、组间逐张轮转——任
        // 一来源几千部不再整段压住其他来源的新批，首屏
        // 每家新合并都露面。库里无合并时间，这是能拿到
        // 的最近信号，不编造时间。两段分开查再拼页，线
        // 路表每段扫一遍（yk98 真库模拟首屏约 2 秒级，
        // 首屏有落盘缓存兜底）。
        final staticMarks = List.filled(
          kStaticPlayFroms.length,
          '?',
        ).join(', ');
        final recentPred =
            'play_from NOT IN ($staticMarks) '
            "AND play_from NOT LIKE 'm3u:%'";
        final prioCase = [
          for (var i = 0; i < kRecentMergePlayFroms.length; i++)
            'WHEN ? THEN ${i + 1}',
        ].join(' ');
        final tierJoin =
            'JOIN (SELECT vod_id, '
            'MIN(CASE play_from $prioCase ELSE 0 END) AS prio '
            'FROM video_play_urls WHERE $recentPred '
            'GROUP BY vod_id) t ON t.vod_id = v.vod_id ';
        final tierCountRows = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM videos v '
          'JOIN (SELECT vod_id FROM video_play_urls '
          'WHERE $recentPred GROUP BY vod_id) t '
          'ON t.vod_id = v.vod_id $whereSql',
          [...kStaticPlayFroms, ...args],
        );
        final tierTotal = (tierCountRows.first['c'] as num?)?.toInt() ?? 0;
        final slimRows = <Map<String, Object?>>[];
        if (offset < tierTotal) {
          slimRows.addAll(
            await db.rawQuery(
              'SELECT vod_id, title, pic_url, '
              "'' AS m3u8_url, '' AS vod_play_url, "
              "'' AS vod_play_from, '' AS vod_pubdate, "
              "'' AS vod_remarks, '' AS type_name, "
              "'' AS vod_content, main_category, tags FROM ("
              'SELECT *, ROW_NUMBER() OVER '
              '(PARTITION BY prio ORDER BY vod_id DESC) AS rn FROM ('
              'SELECT v.vod_id AS vod_id, v.title AS title, '
              'v.pic_url AS pic_url, '
              'v.category AS main_category, v.tags AS tags, '
              't.prio AS prio FROM videos v $tierJoin$whereSql'
              ')) ORDER BY rn ASC, prio ASC, vod_id DESC '
              'LIMIT ? OFFSET ?',
              [
                ...kRecentMergePlayFroms,
                ...kStaticPlayFroms,
                ...args,
                limit,
                offset,
              ],
            ),
          );
        }
        if (slimRows.length < limit) {
          final restOffset = offset > tierTotal ? offset - tierTotal : 0;
          final restPred =
              'NOT EXISTS (SELECT 1 FROM video_play_urls p '
              'WHERE p.vod_id = v.vod_id AND '
              'p.play_from NOT IN ($staticMarks) '
              "AND p.play_from NOT LIKE 'm3u:%')";
          final restWhere = where.isEmpty
              ? 'WHERE $restPred'
              : '$whereSql AND $restPred';
          slimRows.addAll(
            await db.rawQuery(
              '$slimSelect$restWhere '
              'ORDER BY v.vod_id DESC LIMIT ? OFFSET ?',
              [
                ...args,
                ...kStaticPlayFroms,
                limit - slimRows.length,
                restOffset,
              ],
            ),
          );
        }
        return await _strictRowsWithActresses(slimRows);
      }
      final from = rankedOnly
          ? 'FROM videos v '
                'JOIN video_ranking vr ON vr.vod_id = v.vod_id '
                'LEFT JOIN video_category vc ON vc.vod_id = v.vod_id '
          : 'FROM videos v LEFT JOIN video_category vc ON vc.vod_id = v.vod_id ';
      final orderBy = rankedOnly && sort.isEmpty
          ? 'ORDER BY vr.rowid ASC'
          : sort == 'title'
          ? 'ORDER BY v.title ASC, v.vod_id ASC'
          : 'ORDER BY v.vod_pubdate DESC, v.vod_id ASC';
      final rows = await db.rawQuery(
        'SELECT v.vod_id, v.title, v.pic_url, v.m3u8_url, v.vod_play_url, '
        'v.vod_play_from, v.vod_pubdate, v.vod_remarks, v.type_name, '
        'v.vod_content, vc.main_category '
        '$from'
        '${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'} '
        '$orderBy LIMIT ? OFFSET ?',
        [...args, limit, offset],
      );
      return await _strictRowsWithActresses(rows);
    } catch (_) {
      return const [];
    }
  }

  /// 直播内置片库计数（与 [listLibraryFilms] 同一过滤条件）。
  Future<int> countLibraryFilms({
    String brand = '',
    String query = '',
    String videoCategory = '',
    List<String> videoCategories = const [],
    List<String> brands = const [],
    List<String> titleKeywords = const [],
    List<String> tagKeywords = const [],
    bool rankedOnly = false,
  }) async {
    try {
      if (!await _ensureFilmOpen() || !isStrict) return 0;
      final db = _readDb;
      if (db == null) return 0;
      // 瘦身库无排行榜表：与 listLibraryFilms 同口径回 0。
      if (_isSlim && rankedOnly) return 0;
      final where = <String>[await _hasPlayLinkPredicate(db)];
      final args = <Object?>[];
      final cleanBrand = brand.trim().toLowerCase();
      final cleanCategories = [
        for (final name in videoCategories)
          if (name.trim().isNotEmpty) name.trim(),
      ];
      final cleanBrands = [
        for (final key in brands)
          if (key.trim().isNotEmpty) key.trim().toLowerCase(),
      ];
      final cleanKeywords = [
        for (final key in titleKeywords)
          if (key.trim().isNotEmpty) key.trim().toLowerCase(),
      ];
      final cleanTagKeywords = [
        for (final key in tagKeywords)
          if (key.trim().isNotEmpty) key.trim(),
      ];
      var cleanVideoCategory = videoCategory.trim();
      if (cleanCategories.isNotEmpty ||
          cleanBrands.isNotEmpty ||
          cleanKeywords.isNotEmpty ||
          cleanTagKeywords.isNotEmpty) {
        cleanVideoCategory = '';
        final branches = <String>[];
        for (final name in cleanCategories) {
          branches.add('(${await _categoryPredicate(db, name)})');
          await _addCategoryArgs(db, args, name);
        }
        if (cleanBrands.isNotEmpty) {
          branches.add(
            '(${List.filled(cleanBrands.length, 'v.vod_id LIKE ?').join(' OR ')})',
          );
          args.addAll([for (final key in cleanBrands) '$key-%']);
        }
        if (cleanKeywords.isNotEmpty) {
          branches.add('(${_titleKeywordBranch(cleanKeywords, args)})');
        }
        if (cleanTagKeywords.isNotEmpty) {
          branches.add(await _tagKeywordBranch(db, cleanTagKeywords, args));
        }
        where.add('(${branches.join(' OR ')})');
      } else {
        if (cleanBrand.isNotEmpty) {
          where.add('v.vod_id LIKE ?');
          args.add('$cleanBrand-%');
        }
        if (cleanVideoCategory.isNotEmpty) {
          where.add(await _categoryPredicate(db, cleanVideoCategory));
          await _addCategoryArgs(db, args, cleanVideoCategory);
        }
      }
      final q = query.trim();
      if (q.isNotEmpty) {
        // 多词 + 分隔符归一（2026-12-05 模糊搜索令：
        // `ssis 001` 要能搜到 `SSIS-001`，`三上 悠亚` 要能搜到
        // `三上悠亚`）。序号前缀兼容（2026-11-29）保留：带序号
        // 前缀的词另补一记正番号 bare 形的 vod_id 匹配。
        final clause = buildSearchMatch(
          columns: const ['v.title', 'v.vod_id'],
          query: q,
        );
        final bare = avCodeBareForm(q);
        if (bare != null) {
          where.add('((${clause.sql}) OR v.vod_id LIKE ?)');
          args.addAll([...clause.args, '%${bare.toLowerCase()}%']);
        } else {
          where.add('(${clause.sql})');
          args.addAll(clause.args);
        }
      }
      if (rankedOnly) {
        where.add('v.vod_id IN (SELECT vod_id FROM video_ranking)');
      }
      // 2026-11-25 读库提速第二阶段：与 countFilms 同一份总数缓存
      // （库指纹 + 过滤条件，5 分钟）——分类页切分类、排行榜计数
      // 每次都重跑，缓存后第二次直接回。
      final stamp = NvkuEntryCache.dbStamp(dbPath);
      final filterKey = [
        cleanBrand,
        q,
        cleanVideoCategory,
        cleanCategories.join(','),
        cleanBrands.join(','),
        cleanKeywords.join(','),
        rankedOnly ? 'rank' : '',
      ].join('|');
      final cachedCount = NvkuEntryCache.count(
        stamp,
        'countLibraryFilms',
        filterKey,
      );
      if (cachedCount != null) return cachedCount;
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM videos v '
        '${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}',
        args,
      );
      final total = (rows.first['c'] as num?)?.toInt() ?? 0;
      NvkuEntryCache.putCount(stamp, 'countLibraryFilms', filterKey, total);
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 直播内置片库厂牌维度：番号前缀（`rki-6042` → `rki`）分组计数，
  /// 从多到少。一次全表聚合，调用方缓存着用，别每页都调。
  Future<List<({String brand, int count})>> libraryBrandFacets({
    int limit = 30,
  }) async {
    try {
      if (!await _ensureFilmOpen() || !isStrict) return const [];
      final db = _readDb;
      if (db == null) return const [];
      final rows = await db.rawQuery(
        "SELECT SUBSTR(vod_id, 1, INSTR(vod_id, '-') - 1) AS brand, "
        'COUNT(*) AS c FROM videos '
        "WHERE INSTR(vod_id, '-') > 1 "
        'GROUP BY brand ORDER BY c DESC, brand ASC LIMIT ?',
        [limit],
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

  /// 直播内置片库按 id 取一条（主键查；大小写两种写法都试）。
  Future<FilmLibraryEntry?> libraryFilmById(String vodId) async {
    try {
      if (!await _ensureFilmOpen() || !isStrict) return null;
      final key = vodId.trim();
      if (key.isEmpty) return null;
      final films = await _strictFilmsByIds([
        key,
        key.toLowerCase(),
        key.toUpperCase(),
      ]);
      if (films.isEmpty) return null;
      return films.first;
    } catch (_) {
      return null;
    }
  }

  /// 兜底提供方实现（2026-11-20 18:57 全部使用数据库兜底）：
  /// 详情页/播放兜底先查本库，读不到再回退 json/m3u。永不抛错。
  /// 按女优名取作品：严格结构按归一化名匹配 video_actress 的
  /// cate_id（同名不同写法各算一个女优，不跨名合并）；通用结构
  /// 按通用读出的女优字段归一化匹配。
  @override
  Future<List<ActressJsonEntry>> entriesForActress(
    String name, {
    String? site,
  }) async {
    try {
      if (!await _ensureFilmOpen()) return const [];
      final key = normalizeActressJsonName(name);
      if (key.isEmpty) return const [];
      if (isStrict) {
        final matched = await _actressNamesMatching(key);
        if (matched.isEmpty) return const [];
        final out = <ActressJsonEntry>[];
        for (final n in matched) {
          final films = await listFilms(actress: n, offset: 0, limit: 500);
          out.addAll([for (final f in films) f.toJsonEntry()]);
        }
        return _filterFallbackSite(out, site);
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// 归一化名字命中 actresses.cate_id 的全部写法（[entriesForActress]
  /// 与 [avatarForActress] 共用：两边须是同一批人，口径不许分叉）。
  /// 归一口径就是 [normalizeActressJsonName]（去空白＋小写）：全半
  /// 角/假名形态的互通靠调用方传的候选名（刮削匹配器先展开折叠形与
  /// 罗马音形再逐个问），这里只按库里原样比对、不现编别名。
  Future<List<String>> _actressNamesMatching(String key) async {
    final db = _readDb;
    if (db == null) return const [];
    // 2026-11-22 加载优化：原来从 video_actress（47 万行）取
    // DISTINCT cate_id，每次 0.25~0.28 秒；actresses 表只有
    // 2.9 万行、cate_id 同值（实测 video_actress 里没有
    // actresses 之外的 cate_id，0 个孤儿键），改查它只要
    // 0.003~0.02 秒。缓存仍只建一次。
    _filmActressNames ??= [
      for (final row in await db.rawQuery(
        'SELECT DISTINCT cate_id FROM actresses',
      ))
        row['cate_id'].toString(),
    ];
    return [
      for (final n in _filmActressNames!)
        if (normalizeActressJsonName(n) == key) n,
    ];
  }

  /// 女优头像（actresses.avatar）：与 [entriesForActress] 同一
  /// 归一比对口径——刮削女优名匹配的封面来源（2026-12-11 女优
  /// 文件夹进未识别批：作品行经 toJsonEntry 固定回
  /// vodActressPic ''，头像只能从这张表取）。查不到/没头像/
  /// 库没开/头像不是可加载地址回 ''，不编造。
  Future<String> avatarForActress(String name) async {
    try {
      if (!await _ensureFilmOpen()) return '';
      final key = normalizeActressJsonName(name);
      if (key.isEmpty || !isStrict) return '';
      final matched = await _actressNamesMatching(key);
      if (matched.isEmpty) return '';
      final db = _readDb;
      if (db == null) return '';
      final rows = await db.rawQuery(
        'SELECT avatar FROM actresses WHERE cate_id = ? LIMIT 1',
        [matched.first],
      );
      if (rows.isEmpty) return '';
      final avatar = rows.first['avatar']?.toString().trim() ?? '';
      return isLoadableAvatarUrl(avatar) ? avatar : '';
    } catch (_) {
      return '';
    }
  }

  /// 网盘刮削数据库参照（2027-01-02 用户令：刮削读演员库，
  /// 库里有参照就从库里刮）：按番号取作品行全字段（封面/
  /// 标题/女优/分类/标签/简介/日期），与 [entriesForCodes]
  /// 同一主键精确取口径，但不经 toJsonEntry 丢分类标签。
  /// 查不到/库没开回空，调用方再走外部刮削。
  Future<List<FilmLibraryEntry>> referenceEntriesForCode(String code) async {
    try {
      if (!await _ensureFilmOpen() || !isStrict) return const [];
      final slug = filmSlugCode(code);
      if (slug.isEmpty) return const [];
      final wanted = <String>{
        slug,
        code.trim(),
        code.trim().toLowerCase(),
        code.trim().toUpperCase(),
      };
      final bare = avCodeBareForm(code);
      if (bare != null) {
        wanted.add(bare.toLowerCase());
        wanted.add(filmSlugCode(bare));
      }
      final films = await _strictFilmsByIds(wanted.toList());
      return [
        for (final f in films)
          if (wanted.contains(filmSlugCode(f.vodId)) ||
              avCodeKeysOverlap(f.vodId, code))
            f,
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 网盘刮削数据库参照（标题路，国产/影视型无番号时）：
  /// 只认标题归一后全等（去空格符号小写），不拿搜索首位
  /// 冒充——库里没有同名作品回 null，调用方走外部刮削。
  Future<FilmLibraryEntry?> referenceEntryForTitle(String title) async {
    try {
      final key = filmReferenceTitleKey(title);
      if (key.length < 2) return null;
      if (!await _ensureFilmOpen() || !isStrict) return null;
      final films = await listFilms(query: title.trim(), offset: 0, limit: 50);
      for (final f in films) {
        if (filmReferenceTitleKey(f.title) == key) return f;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 女优资料参照（头像+简介）：actresses 行的 avatar 与
  /// 资料列（出道/三围/身高/生日，库里有哪列读哪列）拼成
  /// 简介文本；查不到回空，不编造。
  Future<({String avatar, String about})> actressReference(String name) async {
    try {
      if (!await _ensureFilmOpen() || !isStrict) {
        return (avatar: '', about: '');
      }
      final key = normalizeActressJsonName(name);
      if (key.isEmpty) return (avatar: '', about: '');
      final matched = await _actressNamesMatching(key);
      if (matched.isEmpty) return (avatar: '', about: '');
      final db = _readDb;
      if (db == null) return (avatar: '', about: '');
      final rows = await db.rawQuery(
        'SELECT * FROM actresses WHERE cate_id = ? LIMIT 1',
        [matched.first],
      );
      if (rows.isEmpty) return (avatar: '', about: '');
      final row = rows.first;
      String text(String k) => row[k]?.toString().trim() ?? '';
      final avatar = text('avatar');
      final parts = <String>[
        if (text('debut_year').isNotEmpty) '出道 ${text('debut_year')}',
        if (text('birth').isNotEmpty) '生日 ${text('birth')}',
        if (text('height').isNotEmpty) '身高 ${text('height')}',
        if (text('measurements').isNotEmpty) '三围 ${text('measurements')}',
      ];
      return (
        avatar: isLoadableAvatarUrl(avatar) ? avatar : '',
        about: parts.join(' · '),
      );
    } catch (_) {
      return (avatar: '', about: '');
    }
  }

  /// 按番号取作品：严格结构按 slug 精确匹配（jul-893 与
  /// jul-893-uncensored-leak 是同一 slug 的两行，都回）；
  /// 通用结构按通用读出的番号归一化匹配。
  @override
  Future<List<ActressJsonEntry>> entriesForCode(
    String codeKey, {
    String? site,
  }) async {
    try {
      if (!await _ensureFilmOpen()) return const [];
      final slug = filmSlugCode(codeKey);
      if (slug.isEmpty) return const [];
      if (isStrict) {
        // 2026-11-22 加载优化：先走主键精确取（约 0.003 秒）。
        // 只有库里写法与所给番号对不上（大小写/分隔符差异）时，
        // 才回落到原来的 LIKE 扫表 + slug 过滤（全表扫，慢）。
        final fast = await entriesForCodes([codeKey], site: site);
        if (fast.isNotEmpty) return fast;
        final films = await listFilms(query: slug, offset: 0, limit: 100);
        final out = <ActressJsonEntry>[
          for (final f in films)
            // slug 全等之外，序号前缀等价形也认（规范键集合有交
            // 集）：库存 001hmnf-071、按 hmnf-071 反查要能回同一行。
            if (filmSlugCode(f.vodId) == slug ||
                avCodeKeysOverlap(f.vodId, codeKey))
              f.toJsonEntry(),
        ];
        return _filterFallbackSite(out, site);
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// 批量按番号取作品（2026-11-22 女优库加载优化）：
  /// 严格结构一次主键 IN 取回全部番号的行（60 个番号约 0.003 秒），
  /// 不再逐番号 LIKE 扫表（一次 LIKE + GROUP BY 在 34 万行库上
  /// 实测可达数秒以上，60 次就是几分钟——详情页地址池建不起来、
  /// 点卡报“库里暂无播放地址”的直接原因）。
  /// IN 键 = 原样番号 + slug + 大小写两种写法（库里 vod_id 大小写
  /// 不统一，如 003T28-262）；返回时仍按 slug 精确过滤，与
  /// [entriesForCode] 语义一致（jul-893 与
  /// jul-893-uncensored-leak 是同一 slug 的两行，都回）。
  /// 通用结构沿用逐条（外来小库，便宜）。本方法不在
  /// [FilmDbFallbackProvider] 接口上（见 actress_json_fallback.dart
  /// 顶部说明），只挂真实实现。
  Future<List<ActressJsonEntry>> entriesForCodes(
    List<String> codeKeys, {
    String? site,
  }) async {
    try {
      if (!await _ensureFilmOpen()) return const [];
      final wanted = <String>{};
      for (final codeKey in codeKeys) {
        final slug = filmSlugCode(codeKey);
        if (slug.isEmpty) continue;
        wanted.add(slug);
        final trimmed = codeKey.trim();
        wanted.add(trimmed);
        wanted.add(trimmed.toLowerCase());
        wanted.add(trimmed.toUpperCase());
        // 序号前缀补形（2026-11-29）：带前缀查正番号行时，正番号
        // 的小写原形/slug 一并进精确取候选集。
        final bare = avCodeBareForm(codeKey);
        if (bare != null) {
          wanted.add(bare.toLowerCase());
          wanted.add(filmSlugCode(bare));
        }
      }
      if (wanted.isEmpty) return const [];
      if (isStrict) {
        final films = await _strictFilmsByIds(wanted.toList());
        final out = <ActressJsonEntry>[
          for (final f in films)
            if (wanted.contains(filmSlugCode(f.vodId)) ||
                codeKeys.any((k) => avCodeKeysOverlap(f.vodId, k)))
              f.toJsonEntry(),
        ];
        return _filterFallbackSite(out, site);
      }
      final out = <ActressJsonEntry>[];
      for (final codeKey in codeKeys) {
        out.addAll(await entriesForCode(codeKey, site: site));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 递增追加进女优库（2026-11-20 19:01 用户令“读取数据库要把作品
  /// 数量递增追加上去”）：读影视库文件，把作品按合并规则追加进
  /// app 库（现有镜像：同人同站同番号跳过、跨站同番号各留、同名女优
  /// 归一化合并、没有的新增、不覆盖已有非空字段）；播放地址不进
  /// app 库作品行，播的时候走数据库兜底（18:57 令）。
  /// 分批跑（每批 200 行），批间让出 UI 线程，列表能看到数在涨；
  /// 进度回调 (scanned, total)；shouldStop 为真时停在当前批后；
  /// 断点记在 sidecar（库路径+指纹+文件大小+offset），下次接着跑，
  /// 重读不重复加；连续 3 批镜像失败就停下，不空转。
  Future<FilmAppendReport> appendToLibrary({
    required ActressDatabase db,
    void Function(int scanned, int total)? onProgress,
    bool Function()? shouldStop,
  }) async {
    const pageSize = 200;
    if (!await _ensureFilmOpen()) {
      return const FilmAppendReport(
        scanned: 0,
        mirrored: 0,
        failedBatches: 0,
        cancelled: false,
        done: false,
      );
    }
    final total = await countFilms();
    final state = _state;
    final fingerprint = this.fingerprint;
    var fileSize = 0;
    try {
      if (_dbPath != null) fileSize = File(_dbPath!).lengthSync();
    } catch (_) {
      fileSize = 0;
    }
    var offset = 0;
    if (state != null && fingerprint.isNotEmpty) {
      final checkpoint = state.appendCheckpoint(fingerprint);
      if (checkpoint != null &&
          checkpoint['dbPath'] == _dbPath &&
          checkpoint['fileSize'] == fileSize &&
          checkpoint['done'] != true) {
        offset = (checkpoint['offset'] as num?)?.toInt() ?? 0;
        if (offset < 0 || offset > total) offset = 0;
      }
    }
    var scanned = offset;
    var mirrored = 0;
    var failedBatches = 0;
    var consecutiveFailures = 0;
    var cancelled = false;
    onProgress?.call(scanned, total);
    while (offset < total) {
      if (shouldStop?.call() == true) {
        cancelled = true;
        break;
      }
      List<FilmLibraryEntry> page;
      try {
        page = await listFilms(offset: offset, limit: pageSize);
      } catch (_) {
        break;
      }
      if (page.isEmpty) break;
      offset += page.length;
      scanned = offset;
      final batch = filmEntriesForMirror(page);
      try {
        if (batch.isNotEmpty) {
          await mirrorActressJsonEntriesToDb(db, batch);
          mirrored += batch.length;
        }
        consecutiveFailures = 0;
      } catch (_) {
        failedBatches++;
        consecutiveFailures++;
        if (consecutiveFailures >= 3) break;
      }
      if (state != null && fingerprint.isNotEmpty) {
        state.saveAppendCheckpoint(fingerprint, {
          'dbPath': _dbPath,
          'fileSize': fileSize,
          'offset': offset,
          'done': offset >= total,
        });
      }
      onProgress?.call(scanned, total);
      await Future<void>.delayed(Duration.zero);
    }
    final done = offset >= total && !cancelled;
    if (done && state != null && fingerprint.isNotEmpty) {
      state.saveAppendCheckpoint(fingerprint, {
        'dbPath': _dbPath,
        'fileSize': fileSize,
        'offset': offset,
        'done': true,
      });
    }
    return FilmAppendReport(
      scanned: scanned,
      mirrored: mirrored,
      failedBatches: failedBatches,
      cancelled: cancelled,
      done: done,
    );
  }

  /// 追加用的镜像条目转换（纯逻辑，可单测）：转兜底条目后，按镜像的
  /// 跳过口径过滤——无女优名、无番号无标题的行不进库。
  static List<ActressJsonEntry> filmEntriesForMirror(
    List<FilmLibraryEntry> films,
  ) {
    final out = <ActressJsonEntry>[];
    for (final film in films) {
      final entry = film.toJsonEntry();
      if (entry.vodActor.trim().isEmpty) continue;
      if (entry.vodCode.isEmpty && entry.vodName.isEmpty) continue;
      out.add(entry);
    }
    return out;
  }

  /// 打开守卫：没打开过就打开；实际应打开的路径变了
  /// （导入换库/文件被删）就关旧连接重开。失败回 false，
  /// 调用方回空、不拖垮上层。
  /// 比对必须用 _effectiveDbPath（open() 真会选的那条）：
  /// 此前只比工作库路径、而 open() 会落到别的路径时，_dbPath
  /// 永远比不上，于是每次调用都关库重开一遍（开库含计数与
  /// 探针，很重），并发调用还会互相关掉对方正在用的连接
  /// ——查询抛 database_closed 被上层吞成空列表（2026-
  /// 11-29 真机分类/列表时空时有的同源嫌疑）。
  /// 只比路径还漏了另一半：.sql／.db 导入换库是同路径改名顶替
  /// （现库→.bak、临时库→工作库），路径不变、内容变了——旧
  /// 连接指着已改名成 .bak 的旧文件，SQLite 照旧从旧 inode
  /// 读数，刮削于是永远读换库前的库、新导入的作品与女优全看
  /// 不见（2026-12-11 用户令「演员库 db 和导入的 sql 也要接
  /// 刮削」定根）。所以路径之外再比文件指纹（字节数＋修改时
  /// 间＋-wal 大小，与 SqfliteActressDatabase._signatureOf
  /// 同口径）：指纹变了就关旧连接重开；没变才免重开——正常
  /// 刮削仍是一次 stat、不重开。
  Future<bool> _ensureFilmOpen() async {
    try {
      final effectivePath = await _effectiveDbPath();
      final currentSignature = filmDbFileSignature(File(effectivePath));
      if (!filmDbNeedsReopen(
        isOpen: isOpen,
        openedPath: _dbPath,
        openedSignature: _openedSignature,
        effectivePath: effectivePath,
        currentSignature: currentSignature,
      )) {
        return true;
      }
      await close();
      final result = await open();
      return result.error == null;
    } catch (_) {
      return false;
    }
  }

  List<ActressJsonEntry> _filterFallbackSite(
    List<ActressJsonEntry> entries,
    String? site,
  ) {
    if (site == null || site == 'all') return entries;
    return [
      for (final e in entries)
        if (filmSiteId(e.site) == site) e,
    ];
  }

  /// 本次打开后缓存的 video_actress 去重女优名（归一化匹配用；
  /// 换库重开时清空）。
  List<String>? _filmActressNames;

  /// 严格结构行 + 女优名批量补齐（见 listFilms 两步查）：
  /// 只对已取到的行做一次 GROUP_CONCAT，不扫全表。
  Future<List<FilmLibraryEntry>> _strictRowsWithActresses(
    List<Map<String, Object?>> rows,
  ) async {
    if (rows.isEmpty) return const [];
    final db = _readDb;
    if (db == null) return [for (final row in rows) _strictRowToEntry(row)];
    final ids = [for (final row in rows) row['vod_id']?.toString() ?? ''];
    final inList = List.filled(ids.length, '?').join(',');
    final actressRows = await db.rawQuery(
      'SELECT vod_id, GROUP_CONCAT(DISTINCT cate_id) AS actresses '
      'FROM video_actress WHERE vod_id IN ($inList) GROUP BY vod_id',
      ids,
    );
    final actressById = <String, String>{
      for (final row in actressRows)
        row['vod_id'].toString(): row['actresses']?.toString() ?? '',
    };
    // 完整库标签在 video_tag 表：与女优名同批 IN 查回，
    // 标签/番号/女优一条关联链（瘦身库标签已随行内列
    // tags 带出，不重复查）。表不在就空标签，不编造。
    var tagsById = const <String, String>{};
    if (!_isSlim && await _hasVideoTagTable(db)) {
      final tagRows = await db.rawQuery(
        'SELECT vod_id, GROUP_CONCAT(DISTINCT tag_name) AS tags '
        'FROM video_tag WHERE vod_id IN ($inList) GROUP BY vod_id',
        ids,
      );
      tagsById = {
        for (final row in tagRows)
          row['vod_id'].toString(): row['tags']?.toString() ?? '',
      };
    }
    var merged = <Map<String, Object?>>[
      for (final row in rows)
        {
          ...row,
          'actresses': actressById[row['vod_id']?.toString() ?? ''] ?? '',
          if (tagsById.isNotEmpty)
            'tags': tagsById[row['vod_id']?.toString() ?? ''] ?? '',
        },
    ];
    // 瘦身库行在 SELECT 时播放地址回的是空占位，这里统一补
    // 上 video_play_urls 的第一条 http 地址。
    if (_isSlim) merged = await _withSlimPlayUrls(merged);
    return [for (final row in merged) _strictRowToEntry(row)];
  }

  /// 瘦身库行补播放地址：本页 vod_id 一次批量查
  /// video_play_urls，每部取第一条 http 地址（来源名、地址
  /// 升序，确定性）填进 m3u8_url / vod_play_from 键位，
  /// [_strictRowToEntry] 照旧消费。没有 http 地址的部保持空。
  Future<List<Map<String, Object?>>> _withSlimPlayUrls(
    List<Map<String, Object?>> rows,
  ) async {
    final db = _readDb;
    if (db == null || rows.isEmpty) return rows;
    final ids = [for (final row in rows) row['vod_id']?.toString() ?? ''];
    final inList = List.filled(ids.length, '?').join(',');
    final urlRows = await db.rawQuery(
      'SELECT vod_id, play_url, play_from FROM video_play_urls '
      "WHERE vod_id IN ($inList) AND play_url LIKE 'http%' "
      'ORDER BY play_from ASC, play_url ASC',
      ids,
    );
    final firstById = <String, Map<String, Object?>>{};
    final fromsById = <String, List<String>>{};
    for (final row in urlRows) {
      firstById.putIfAbsent(row['vod_id'].toString(), () => row);
      final from = row['play_from']?.toString().trim() ?? '';
      if (from.isNotEmpty) {
        final list = fromsById.putIfAbsent(row['vod_id'].toString(), () => []);
        if (!list.contains(from)) list.add(from);
      }
    }
    return [
      for (final row in rows)
        {
          ...row,
          'm3u8_url':
              firstById[row['vod_id']?.toString() ?? '']?['play_url']
                  ?.toString() ??
              '',
          'vod_play_from':
              firstById[row['vod_id']?.toString() ?? '']?['play_from']
                  ?.toString() ??
              '',
          'vod_play_froms':
              fromsById[row['vod_id']?.toString() ?? ''] ?? const <String>[],
        },
    ];
  }

  /// 严格结构按主键批量取行（供 [entriesForCodes] 用）：
  /// vod_id 是主键，IN 一次取回，不走 LIKE 扫表。
  Future<List<FilmLibraryEntry>> _strictFilmsByIds(List<String> vodIds) async {
    final db = _readDb;
    if (db == null || vodIds.isEmpty) return const [];
    final inList = List.filled(vodIds.length, '?').join(',');
    if (_isSlim) {
      // 瘦身库形态：同 listFilms 瘦身取行口径。
      final slimRows = await db.rawQuery(
        'SELECT v.vod_id, v.title, v.pic_url, '
        "'' AS m3u8_url, '' AS vod_play_url, '' AS vod_play_from, "
        "'' AS vod_pubdate, '' AS vod_remarks, '' AS type_name, "
        "'' AS vod_content, v.category AS main_category, v.tags AS tags "
        'FROM videos v '
        'WHERE v.vod_id IN ($inList)',
        vodIds,
      );
      return _strictRowsWithActresses(slimRows);
    }
    final rows = await db.rawQuery(
      'SELECT v.vod_id, v.title, v.pic_url, v.m3u8_url, v.vod_play_url, '
      'v.vod_play_from, v.vod_pubdate, v.vod_remarks, v.type_name, '
      'v.vod_content, vc.main_category '
      'FROM videos v LEFT JOIN video_category vc ON vc.vod_id = v.vod_id '
      'WHERE v.vod_id IN ($inList)',
      vodIds,
    );
    return _strictRowsWithActresses(rows);
  }

  FilmLibraryEntry _strictRowToEntry(Map<String, Object?> row) {
    String text(String key) => row[key]?.toString() ?? '';
    final play = extractPlayUrl(
      text('m3u8_url').isNotEmpty ? text('m3u8_url') : text('vod_play_url'),
    );
    final actresses = text('actresses');
    return FilmLibraryEntry(
      vodId: text('vod_id'),
      title: text('title'),
      coverUrl: resolveCoverUrl(text('pic_url')),
      playUrl: play,
      actress: actresses.replaceAll(',', ' / '),
      code: filmSlugCode(text('vod_id')),
      category: _categoryOf(row),
      site: text('vod_play_from'),
      sites: switch (row['vod_play_froms']) {
        final List list => [for (final v in list) v.toString()],
        _ => [if (text('vod_play_from').isNotEmpty) text('vod_play_from')],
      },
      date: text('vod_pubdate'),
      remarks: text('vod_remarks'),
      typeName: text('type_name'),
      content: text('vod_content'),
      tags: filmEntryTags(row['tags']),
    );
  }

  String _categoryOf(Map<String, Object?> row) {
    final main = row['main_category']?.toString() ?? '';
    if (main.isNotEmpty) return main;
    return row['type_name']?.toString() ?? '';
  }

  FilmLibraryStateStore? get stateStoreForRepair => _state;

  /// 当前库的 sidecar 状态（域名/失效标记/修复汇总）。
  FilmLibraryStateStore? get stateStore => _state;
}

/// 递增追加结果（2026-11-20 19:01）。
class FilmAppendReport {
  const FilmAppendReport({
    required this.scanned,
    required this.mirrored,
    required this.failedBatches,
    required this.cancelled,
    required this.done,
  });

  /// 扫过的影视库行数（含断点续跑前已扫过的）。
  final int scanned;

  /// 送进镜像的条目数（有女优名且有番号/标题的行）。
  final int mirrored;

  /// 镜像失败的批次数（一批失败不堵整轮，记数继续）。
  final int failedBatches;

  /// 是否中途取消。
  final bool cancelled;

  /// true = 扫完全库；false = 取消、失败停下或库打不开。
  final bool done;
}

/// 探活结果：alive 能播；dead 死了（404/410/403/超时都算死，原因
/// 写进 reason）；unknown 探不出来（没网这类本地网络错，不当死处理）。
enum FilmLinkStatus { alive, dead, unknown }

class FilmLinkProbe {
  const FilmLinkProbe({
    required this.status,
    this.httpCode = 0,
    this.reason = '',
  });

  final FilmLinkStatus status;
  final int httpCode;
  final String reason;
}

/// 预播探活是否拦下播放（2026-11-25）：只有明确死的才拦——
/// 超时不算死：活链实测首字节 8–18 秒（00gana-2163 要 12–17 秒），
/// 超时放行进播放器，播放器自己拉流，真死了播放器会报错。
/// 批量扫库的 probePlayUrl 本身不动（“超时即失效”只留在扫库语境）。
bool filmProbeBlocksPlayback(FilmLinkProbe probe) =>
    probe.status != FilmLinkStatus.alive && probe.reason != '超时';

/// 单条修复结果（写进修复汇总与界面日志）。
class FilmRepairResult {
  const FilmRepairResult({
    required this.entry,
    required this.outcome,
    this.reason = '',
    this.newUrl = '',
  });

  final FilmLibraryEntry entry;

  /// fixed 修好 / healthy 本来就能播（不重爬）/ noSite 无对应站点 /
  /// failed 修失败（原因见 reason）/ noUrl 无地址且搜不到。
  final String outcome;
  final String reason;
  final String newUrl;
}

class FilmRepairReport {
  const FilmRepairReport({
    required this.checked,
    required this.healthy,
    required this.fixed,
    required this.noSite,
    required this.failed,
    required this.unknown,
    required this.results,
  });

  final int checked;
  final int healthy;
  final int fixed;
  final int noSite;
  final int failed;
  final int unknown;
  final List<FilmRepairResult> results;

  Map<String, dynamic> toSummary() => {
    'checked': checked,
    'healthy': healthy,
    'fixed': fixed,
    'noSite': noSite,
    'failed': failed,
    'unknown': unknown,
  };
}

/// 失效链接自动修复（2026-11-20 用户令：库里播放链接失效了，
/// 站列表里有对应站就爬取新链接修好）。
///
/// - 发现失效：播放失败记失效（见 [markDead]），或批量跑本服务
///   逐条轻量探活（Range 请求，只取 0-1 字节，不下载整片）；
/// - 找站点：按条目的站点名、域名、失效链接里的域名去站点列表
///   （py 蜘蛛、Go 核、jar 站都算）找对应站，找不到标“无对应站点，
///   修不了”跳过，不瞎猜；
/// - 修复：用对应站蜘蛛先按番号搜、搜不到按标题搜，取新详情/播放
///   地址，验活（Range 探一下）才写库；写库走爬虫写库同一条路
///   （[FilmLibraryWriter.updateFilmPlayUrl]）；
/// - 正常的链接不重爬；一条失败不堵整批；进度可取消。
class FilmLinkRepairService {
  FilmLinkRepairService({
    required this.service,
    required this.repository,
    required this.store,
    this._httpClient,
    this.probeTimeout = const Duration(seconds: 8),
  });

  final FilmLibraryService service;
  final AppRepository repository;
  final LocalStore store;
  final HttpClient? _httpClient;
  final Duration probeTimeout;

  /// 轻量探活：Range 0-0 取首字节。200/206 为活；404/410/403 为死；
  /// 超时为死（用户口径：超时即失效）；没网这类本地错为 unknown。
  Future<FilmLinkProbe> probePlayUrl(String url) async {
    if (url.isEmpty) {
      return const FilmLinkProbe(status: FilmLinkStatus.dead, reason: '无播放地址');
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) {
      return const FilmLinkProbe(
        status: FilmLinkStatus.dead,
        reason: '地址不是合法链接',
      );
    }
    final client = _httpClient ?? HttpClient();
    final owned = _httpClient == null;
    try {
      final request = await client.getUrl(uri).timeout(probeTimeout);
      request.headers.set('Range', 'bytes=0-0');
      request.headers.set(
        'User-Agent',
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36',
      );
      final response = await request.close().timeout(probeTimeout);
      // 只读状态行：不读 body，Range 响应只有 1 字节。
      await response.drain<void>().timeout(const Duration(seconds: 3));
      final code = response.statusCode;
      if (code == 200 || code == 206) {
        return FilmLinkProbe(status: FilmLinkStatus.alive, httpCode: code);
      }
      if (code == 404 || code == 410 || code == 403) {
        return FilmLinkProbe(
          status: FilmLinkStatus.dead,
          httpCode: code,
          reason: 'HTTP $code',
        );
      }
      return FilmLinkProbe(
        status: FilmLinkStatus.unknown,
        httpCode: code,
        reason: 'HTTP $code',
      );
    } on TimeoutException {
      return const FilmLinkProbe(status: FilmLinkStatus.dead, reason: '超时');
    } on SocketException catch (e) {
      return FilmLinkProbe(
        status: FilmLinkStatus.unknown,
        reason: '网络错：${e.message}',
      );
    } catch (e) {
      return FilmLinkProbe(
        status: FilmLinkStatus.unknown,
        reason: e.toString(),
      );
    } finally {
      if (owned) client.close(force: true);
    }
  }

  /// 站点匹配（纯逻辑，可单测）：先按归一化站 id 找，再按失效链接
  /// 的域名找（已知媒体域名 → 站），再按站名找；都找不到返回 null。
  static String? filmMatchSiteId(
    FilmLibraryEntry entry,
    List<SourceSite> visibleSources,
  ) {
    final byId = {for (final s in visibleSources) s.id: s};
    final siteId = filmSiteId(entry.site);
    if (siteId.isNotEmpty && byId.containsKey(siteId)) return siteId;
    final host = filmPlayHost(entry.playUrl);
    const hostToSite = <String, String>{
      'whos.tv': 'whos',
      'www.whos.tv': 'whos',
      'v.hersav.me': 'whos',
      'f.hersav.me': 'whos',
      'v-proxy.imgcaches.cc': 'whos',
      'mjv011.com': 'mjv',
      'www.mjv011.com': 'mjv',
    };
    final fromHost = hostToSite[host];
    if (fromHost != null && byId.containsKey(fromHost)) return fromHost;
    if (host.endsWith('.streamfastpro.com') && byId.containsKey('mjv')) {
      return 'mjv';
    }
    final wantName = entry.site.trim().toLowerCase().replaceAll(' ', '');
    if (wantName.isNotEmpty) {
      for (final source in visibleSources) {
        if (source.name.trim().toLowerCase().replaceAll(' ', '') == wantName) {
          return source.id;
        }
      }
    }
    return null;
  }

  /// 播放失败记失效（详情页点播失败、修复批量探活失败都走这里）：
  /// 写进 sidecar 失效标记，下次批量修复优先跑这些条目。
  void markDead({
    required String site,
    required String code,
    required String reason,
  }) {
    final state = service.stateStore;
    final fingerprint = service.fingerprint;
    if (state == null || fingerprint.isEmpty) return;
    state.markDead(fingerprint, site: site, code: code, reason: reason);
  }

  /// 批量修复一批条目（调用方分页给，内存不一次全载）。
  /// 进度回调 (done, total)；shouldStop 为真时停在当前条目后。
  Future<FilmRepairReport> repairEntries({
    required List<FilmLibraryEntry> entries,
    void Function(int done, int total)? onProgress,
    bool Function()? shouldStop,
  }) async {
    var checked = 0;
    var healthy = 0;
    var fixed = 0;
    var noSite = 0;
    var failed = 0;
    var unknown = 0;
    final results = <FilmRepairResult>[];
    for (final entry in entries) {
      if (shouldStop?.call() == true) break;
      checked++;
      onProgress?.call(checked, entries.length);
      final result = await _repairOne(entry);
      results.add(result);
      switch (result.outcome) {
        case 'healthy':
          healthy++;
        case 'fixed':
          fixed++;
        case 'noSite':
          noSite++;
        case 'failed':
          failed++;
        default:
          unknown++;
      }
    }
    final report = FilmRepairReport(
      checked: checked,
      healthy: healthy,
      fixed: fixed,
      noSite: noSite,
      failed: failed,
      unknown: unknown,
      results: results,
    );
    final state = service.stateStore;
    final fingerprint = service.fingerprint;
    if (state != null && fingerprint.isNotEmpty) {
      state.saveLastRepair(fingerprint, report.toSummary());
    }
    return report;
  }

  /// 全库批量修复：按 200 条一页翻页跑（不一次全读进内存）。
  Future<FilmRepairReport> repairAll({
    void Function(int done, int total)? onProgress,
    bool Function()? shouldStop,
  }) async {
    final total = await service.countFilms();
    var checked = 0;
    var healthy = 0;
    var fixed = 0;
    var noSite = 0;
    var failed = 0;
    var unknown = 0;
    final results = <FilmRepairResult>[];
    var offset = 0;
    const pageSize = 200;
    while (offset < total) {
      if (shouldStop?.call() == true) break;
      final page = await service.listFilms(offset: offset, limit: pageSize);
      if (page.isEmpty) break;
      offset += page.length;
      for (final entry in page) {
        if (shouldStop?.call() == true) break;
        checked++;
        onProgress?.call(checked, total);
        final result = await _repairOne(entry);
        results.add(result);
        switch (result.outcome) {
          case 'healthy':
            healthy++;
          case 'fixed':
            fixed++;
          case 'noSite':
            noSite++;
          case 'failed':
            failed++;
          default:
            unknown++;
        }
      }
    }
    final report = FilmRepairReport(
      checked: checked,
      healthy: healthy,
      fixed: fixed,
      noSite: noSite,
      failed: failed,
      unknown: unknown,
      results: results,
    );
    final state = service.stateStore;
    final fingerprint = service.fingerprint;
    if (state != null && fingerprint.isNotEmpty) {
      state.saveLastRepair(fingerprint, report.toSummary());
    }
    return report;
  }

  Future<FilmRepairResult> _repairOne(FilmLibraryEntry entry) async {
    // 1）先探活：活的直接跳过，不重爬。
    if (entry.playUrl.isNotEmpty) {
      final probe = await probePlayUrl(entry.playUrl);
      if (probe.status == FilmLinkStatus.alive) {
        return FilmRepairResult(entry: entry, outcome: 'healthy');
      }
      if (probe.status == FilmLinkStatus.unknown) {
        return FilmRepairResult(
          entry: entry,
          outcome: 'failed',
          reason: '探不出来：${probe.reason}',
        );
      }
      // dead：往下修；失败原因记下来。
      final deadReason = probe.reason;
      final fixed = await _repairWithSite(entry);
      if (fixed != null) return fixed;
      return FilmRepairResult(
        entry: entry,
        outcome: 'failed',
        reason: deadReason.isEmpty ? '修失败' : '原链失效（$deadReason），修失败',
      );
    }
    // 没有地址：直接按番号/标题找新链。
    final fixed = await _repairWithSite(entry);
    if (fixed != null) return fixed;
    return FilmRepairResult(
      entry: entry,
      outcome: 'failed',
      reason: '无播放地址且站内搜不到',
    );
  }

  Future<FilmRepairResult?> _repairWithSite(FilmLibraryEntry entry) async {
    final siteId = filmMatchSiteId(entry, store.visibleSources);
    if (siteId == null) {
      return FilmRepairResult(
        entry: entry,
        outcome: 'noSite',
        reason: '无对应站点，修不了',
      );
    }
    String? freshUrl;
    String? failReason;
    // 先按番号搜，搜不到再按标题搜。
    for (final query in [
      if (entry.code.isNotEmpty) entry.code,
      if (entry.title.isNotEmpty) entry.title,
    ]) {
      freshUrl = await _findFreshPlayUrl(
        siteId: siteId,
        query: query,
        codeQuery: query == entry.code && entry.code.isNotEmpty,
        code: entry.code,
      );
      if (freshUrl != null) break;
      failReason = '站内搜不到';
    }
    if (freshUrl == null) {
      return FilmRepairResult(
        entry: entry,
        outcome: 'failed',
        reason: failReason ?? '站内搜不到',
      );
    }
    // 新地址验活才写库。
    final probe = await probePlayUrl(freshUrl);
    if (probe.status != FilmLinkStatus.alive) {
      return FilmRepairResult(
        entry: entry,
        outcome: 'failed',
        reason: '新地址验活失败：${probe.reason}',
      );
    }
    final writer = FilmLibraryWriter(dbPath: service.dbPath);
    final ok = await writer.updateFilmPlayUrl(
      vodId: entry.vodId,
      newPlayUrl: freshUrl,
    );
    if (!ok) {
      return FilmRepairResult(entry: entry, outcome: 'failed', reason: '写库失败');
    }
    service.noteObservedPlayUrl(freshUrl);
    final state = service.stateStore;
    final fingerprint = service.fingerprint;
    if (state != null && fingerprint.isNotEmpty) {
      state.clearDeadMark(fingerprint, filmSiteId(entry.site), entry.code);
    }
    return FilmRepairResult(entry: entry, outcome: 'fixed', newUrl: freshUrl);
  }

  /// 站内搜新链：先番号后标题（调用方已排好顺序，这里只跑一次查询）。
  /// 番号查询只认标题含番号的命中；标题查询取首个命中。
  Future<String?> _findFreshPlayUrl({
    required String siteId,
    required String query,
    required bool codeQuery,
    required String code,
  }) async {
    CatalogPage page;
    try {
      page = await repository.searchAcross([siteId], query);
    } catch (_) {
      return null;
    }
    final codeKey = codeQuery ? normalizeAvCode(code) : '';
    for (final hit in page.items) {
      if (codeQuery && codeKey.isNotEmpty) {
        final hitKey = normalizeAvCode(hit.title);
        // 序号前缀兼容（2026-11-29）：包含判定之外，命中标题/id
        // 提出来的番号与目标等价键集合有交集也认。
        final hitCode = extractAvId(title: hit.title, id: hit.id);
        if (!hitKey.contains(codeKey) &&
            !normalizeAvCode(hit.id).contains(codeKey) &&
            !(hitCode != null && avCodeKeysOverlap(hitCode, code))) {
          continue;
        }
      }
      try {
        final detail = await repository.detail(hit);
        if (detail.episodes.isEmpty) continue;
        final plan = await repository.resolve(
          detail.drama,
          detail.episodes.first,
        );
        if (plan.url.isEmpty) continue;
        return extractPlayUrl(plan.url);
      } catch (_) {
        continue;
      }
    }
    return null;
  }
}

/// 去 HTML 标签（vod_content 是站方简介 + 标签列表的 HTML）。
String filmPlainText(String html) => html
    .replaceAll(RegExp(r'<[^>]*>'), ' ')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// 影视库页：按影片浏览绑定库里的全部作品（卡片：封面/标题/女优/
/// 番号），分类/站点/女优/关键词筛选，点卡进详情页（不直播放）。
class FilmLibraryPage extends StatefulWidget {
  const FilmLibraryPage({
    super.key,
    required this.database,
    required this.repository,
    required this.store,
  });

  final ActressDatabase database;
  final AppRepository repository;
  final LocalStore store;

  @override
  State<FilmLibraryPage> createState() => _FilmLibraryPageState();
}

class _FilmLibraryPageState extends State<FilmLibraryPage> {
  static const _pageSize = 60;

  late final FilmLibraryService _service = FilmLibraryService(
    database: widget.database,
  );
  final _scrollController = ScrollController();
  final _searchController = TextEditingController();

  FilmLibraryOpenResult? _open;
  List<(String, int)> _categories = [];
  List<String> _sites = [];
  List<FilmLibraryEntry> _films = [];
  var _total = 0;
  var _loading = true;
  var _loadingMore = false;
  var _hasMore = true;
  String _category = '';
  String _site = '';
  String _actress = '';
  String _query = '';

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _openLibrary();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _searchController.dispose();
    _service.close();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients || _loadingMore || !_hasMore) return;
    final position = _scrollController.position;
    if (position.pixels < position.maxScrollExtent - 600) return;
    _loadMore();
  }

  Future<void> _openLibrary() async {
    final open = await _service.open();
    if (!mounted) return;
    setState(() {
      _open = open;
      _total = open.total;
    });
    if (open.error == null) {
      // 2026-11-22 加载优化：分类/站点不再堵首屏——原来串行等
      // categories() + sites()（站点去重全表扫 1.8~8.3 秒）完了
      // 才取列表，页上一直转圈；现在列表先出，分类/站点后台取、
      // 到了再补 chips。
      unawaited(_loadFilters());
      await _reload();
    } else {
      setState(() => _loading = false);
    }
  }

  Future<void> _loadFilters() async {
    try {
      final categories = await _service.categories();
      final sites = await _service.sites();
      if (!mounted) return;
      setState(() {
        _categories = categories;
        _sites = sites;
      });
    } catch (_) {
      // 页面已关/库已关：chips 不补，不崩。
    }
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _films = [];
      _hasMore = true;
    });
    // 2026-11-22 加载优化：列表与总数并行取，不再串行等两遍。
    final filmsFuture = _service.listFilms(
      category: _category,
      site: _site,
      actress: _actress,
      query: _query,
      offset: 0,
      limit: _pageSize,
    );
    final totalFuture = _service.countFilms(
      category: _category,
      site: _site,
      actress: _actress,
      query: _query,
    );
    final films = await filmsFuture;
    final total = await totalFuture;
    if (!mounted) return;
    setState(() {
      _films = films;
      _total = total;
      _loading = false;
      _hasMore = films.length >= _pageSize;
    });
    unawaited(_resolveMagnetStates(films));
  }

  /// 磁力作品卡片的三态徽标（2026-11-27）：只对带磁力线路的
  /// 作品算——快照合成（离线任务 + 已提交记录），不逐卡查
  /// 网盘（详情页才按番号确认）。网关取不到（非生产仓库）
  /// 就不显示徽标。
  final _magnetStates = <String, MagnetDriveState>{};

  Future<void> _resolveMagnetStates(List<FilmLibraryEntry> films) async {
    final targets = [
      for (final film in films)
        if (!_magnetStates.containsKey(film.vodId)) film,
    ];
    if (targets.isEmpty) return;
    final gateway = actressPan115GatewayOf(widget.repository);
    if (gateway == null) return;
    final urls = await _service.magnetUrlsForWorks([
      for (final film in targets) film.vodId,
    ]);
    final magnets = <String, List<String>>{...urls};
    for (final film in targets) {
      if (actressIsMagnetPlayUrl(film.playUrl)) {
        magnets.putIfAbsent(film.vodId, () => []).add(film.playUrl);
      }
    }
    if (magnets.isEmpty) return;
    final resolver = MagnetDriveStateResolver(gateway);
    final snap = await resolver.snapshot();
    if (!mounted) return;
    setState(() {
      for (final film in targets) {
        final list = magnets[film.vodId];
        if (list == null || list.isEmpty) continue;
        _magnetStates[film.vodId] = resolver.stateFromSnapshot(
          code: film.code.isNotEmpty ? film.code : film.vodId,
          magnetUrls: list,
          submitted: snap.submitted,
          tasks: snap.tasks,
        );
      }
    });
  }

  Future<void> _loadMore() async {
    setState(() => _loadingMore = true);
    final films = await _service.listFilms(
      category: _category,
      site: _site,
      actress: _actress,
      query: _query,
      offset: _films.length,
      limit: _pageSize,
    );
    if (!mounted) return;
    setState(() {
      _films = [..._films, ...films];
      _loadingMore = false;
      _hasMore = films.length >= _pageSize;
    });
    unawaited(_resolveMagnetStates(films));
  }

  /// 手动“更新域名”：当前域名与爬虫最近见到的域名不一样时，
  /// 批量替换库里全部播放地址的域名并记数。
  Future<void> _updateDomain() async {
    final state = _service.stateStore;
    final fingerprint = _service.fingerprint;
    if (state == null || fingerprint.isEmpty || !mounted) return;
    final stored = state.currentDomain(fingerprint);
    final observed = state.observedDomain(fingerprint);
    if (observed.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('还没见过新域名：爬虫取到新播放地址后才会记下')));
      return;
    }
    if (stored == observed) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('域名一致，无需更新（当前：$stored）')));
      return;
    }
    final counts = await _service.replaceDomain(stored, observed);
    state.saveCurrentDomain(fingerprint, observed);
    if (!mounted) return;
    final changed = counts.values.fold(0, (a, b) => a + b);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('域名已更新 $stored → $observed，共改 $changed 处')),
    );
    await _reload();
  }

  Future<void> _openFilm(FilmLibraryEntry entry) async {
    final actress = await Navigator.of(context).push<String?>(
      MaterialPageRoute(
        builder: (_) => FilmDetailPage(
          entry: entry,
          database: widget.database,
          repository: widget.repository,
          store: widget.store,
          service: _service,
        ),
      ),
    );
    if (actress != null && actress.isNotEmpty && mounted) {
      setState(() => _actress = actress);
      await _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final open = _open;
    return Scaffold(
      appBar: actressNeonAppBar(
        title: const Text('影视库'),
        actions: [
          IconButton(
            icon: const Icon(Icons.sync_alt),
            tooltip: '更新域名',
            onPressed: _updateDomain,
          ),
          IconButton(
            icon: const Icon(Icons.healing_outlined),
            tooltip: '检测并修复失效链接',
            onPressed: () => showFilmLinkRepairDialog(
              context,
              service: _service,
              repository: widget.repository,
              store: widget.store,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.library_add_outlined),
            tooltip: '追加进女优库',
            onPressed: () => showFilmAppendDialog(
              context,
              service: _service,
              database: widget.database,
            ),
          ),
        ],
      ),
      body: _loading && open == null
          ? const Center(child: CircularProgressIndicator())
          : open?.error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  '影视库打不开：${open!.error}',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${open!.displayPath} · 共 $_total 部'
                          '${open.strict ? '' : ' · 通用结构'}',
                          style: Theme.of(context).textTheme.bodySmall,
                          maxLines: 2,
                        ),
                      ),
                      if (_actress.isNotEmpty)
                        ActionChip(
                          label: Text('女优：$_actress'),
                          onPressed: () async {
                            setState(() => _actress = '');
                            await _reload();
                          },
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: TextField(
                    controller: _searchController,
                    decoration: InputDecoration(
                      hintText: '搜标题 / 番号',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () async {
                                _searchController.clear();
                                setState(() => _query = '');
                                await _reload();
                              },
                            ),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (value) async {
                      setState(() => _query = value.trim());
                      await _reload();
                    },
                  ),
                ),
                if (_categories.isNotEmpty)
                  SizedBox(
                    height: 44,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      children: [
                        _CategoryChip(
                          label: '全部',
                          selected: _category.isEmpty,
                          onTap: () async {
                            setState(() => _category = '');
                            await _reload();
                          },
                        ),
                        for (final (name, count) in _categories)
                          _CategoryChip(
                            label: '$name（$count）',
                            selected: _category == name,
                            onTap: () async {
                              setState(() => _category = name);
                              await _reload();
                            },
                          ),
                      ],
                    ),
                  ),
                if (_sites.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                    child: DropdownButtonFormField<String>(
                      initialValue: _site.isEmpty ? null : _site,
                      decoration: const InputDecoration(
                        labelText: '站点',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: [
                        const DropdownMenuItem(value: '', child: Text('全部站点')),
                        for (final site in _sites)
                          DropdownMenuItem(value: site, child: Text(site)),
                      ],
                      onChanged: (value) async {
                        setState(() => _site = value ?? '');
                        await _reload();
                      },
                    ),
                  ),
                Expanded(
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _films.isEmpty
                      ? const Center(child: Text('没有符合条件的作品'))
                      : ListView.builder(
                          controller: _scrollController,
                          itemCount: _films.length + (_hasMore ? 1 : 0),
                          itemBuilder: (context, index) {
                            if (index >= _films.length) {
                              return const Padding(
                                padding: EdgeInsets.all(16),
                                child: Center(
                                  child: CircularProgressIndicator(),
                                ),
                              );
                            }
                            final film = _films[index];
                            return _FilmCard(
                              film: film,
                              magnetState: _magnetStates[film.vodId],
                              onTap: () => _openFilm(film),
                            );
                          },
                        ),
                ),
              ],
            ),
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      child: ActressNeonPill(label: label, selected: selected, onTap: onTap),
    );
  }
}

/// 磁力三态徽标配色：可播绿、离线中橙、未下载灰。
Color _magnetStateColor(MagnetDriveState state) => switch (state) {
  MagnetDriveState.readyInDrive => const Color(0xFF55B16C),
  MagnetDriveState.downloading => const Color(0xFFE8A33D),
  MagnetDriveState.notDownloaded => const Color(0xFF9E9E9E),
};

class _FilmCard extends StatelessWidget {
  const _FilmCard({required this.film, required this.onTap, this.magnetState});

  final FilmLibraryEntry film;
  final VoidCallback onTap;

  /// 磁力作品的网盘三态（非磁力作品为 null，不显示徽标）。
  final MagnetDriveState? magnetState;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Container(
        decoration: actressNeonCardDecoration(),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 96,
                    height: 128,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: film.coverUrl.isEmpty
                          ? Container(
                              color: Neon.surfaceHigh,
                              child: Icon(
                                Icons.movie_outlined,
                                color: Neon.textDim,
                              ),
                            )
                          : Image.network(
                              film.coverUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Container(
                                color: Neon.surfaceHigh,
                                child: Icon(
                                  Icons.movie_outlined,
                                  color: Neon.textDim,
                                ),
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            film.displayTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(
                              context,
                            ).textTheme.titleMedium?.copyWith(color: Neon.text),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            film.displaySubtitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: Neon.textDim),
                          ),
                          if (!film.playable && magnetState == null)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                '暂无可播地址',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: colors.error),
                              ),
                            ),
                          if (magnetState != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.cloud_outlined,
                                    size: 14,
                                    color: _magnetStateColor(magnetState!),
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '115 · ${magnetState!.label}',
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(
                                          color: _magnetStateColor(
                                            magnetState!,
                                          ),
                                        ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 影视库详情页：FongMiTV 式（海报 + 头项 + 简介 + 播放线路行），
/// 点卡只进详情不直播放；播放从海报或“正片”行点，播放器自带暂停。
/// 海报中央有透明播放键（2026-11-25，与详情页 _hero 同款 72/44；
/// 点海报或点键都走 _play，与“正片”行同一条播放链）。
class FilmDetailPage extends StatefulWidget {
  const FilmDetailPage({
    super.key,
    required this.entry,
    required this.database,
    required this.repository,
    required this.store,
    required this.service,
  });

  final FilmLibraryEntry entry;
  final ActressDatabase database;
  final AppRepository repository;
  final LocalStore store;
  final FilmLibraryService service;

  @override
  State<FilmDetailPage> createState() => _FilmDetailPageState();
}

class _FilmDetailPageState extends State<FilmDetailPage> {
  var _checking = false;

  FilmLibraryEntry get _entry => widget.entry;

  // ---------------------------------------------------------------------
  // 磁力线路（2026-11-27）：带磁力线路的作品多一条「磁力 ·
  // 115 网盘」线路行，点播走网盘离线链（见 actress_magnet_play）。
  // ---------------------------------------------------------------------
  var _magnetUrls = const <String>[];
  MagnetDriveState? _magnetState;
  var _magnetBusy = false;
  var _magnetLoaded = false;

  // 磁力播放口径（2026-11-30 整搬裁决 #8）：凡人已取消 P2P
  // 磁力引擎，磁力只走上面一条 115 网盘线路（网关经
  // AppRepository.actressPan115Gateway() 取，见
  // actress_online_detail.dart 的 actressPan115GatewayOf）；
  // 没有网关时 _playMagnet 给中文不可用提示，不再有第二条路。

  String get _magnetCode => _entry.code.isNotEmpty ? _entry.code : _entry.vodId;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMagnetState());
  }

  Future<List<String>> _collectMagnetUrls() async {
    final lines = await widget.service.playUrlsFor(_entry.vodId);
    final urls = <String>{};
    for (final line in lines) {
      if (line.isMagnet && line.url.isNotEmpty) urls.add(line.url);
    }
    if (actressIsMagnetPlayUrl(_entry.playUrl)) urls.add(_entry.playUrl);
    return urls.toList();
  }

  Future<void> _loadMagnetState() async {
    final urls = await _collectMagnetUrls();
    if (!mounted) return;
    setState(() {
      _magnetUrls = urls;
      _magnetLoaded = true;
    });
    if (urls.isEmpty) return;
    final gateway = actressPan115GatewayOf(widget.repository);
    if (gateway == null) return;
    final state = await MagnetDriveStateResolver(
      gateway,
    ).resolve(code: _magnetCode, magnetUrls: urls);
    if (!mounted) return;
    setState(() => _magnetState = state);
  }

  /// 磁力点播：网盘有片直接播；没有自动提交离线；没登入先
  /// 引导去网盘页登入。状态与原因都用中文实显。
  Future<void> _playMagnet() async {
    if (_magnetBusy) return;
    final gateway = actressPan115GatewayOf(widget.repository);
    if (gateway == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这台设备上 115 网盘不可用，磁力作品暂时播不了')),
      );
      return;
    }
    var urls = _magnetUrls;
    if (urls.isEmpty) urls = await _collectMagnetUrls();
    if (!mounted) return;
    if (urls.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这部作品没有磁力链接')));
      return;
    }
    setState(() => _magnetBusy = true);
    try {
      final outcome = await MagnetOfflinePlayFlow(
        gateway,
      ).play(code: _magnetCode, magnetUrls: urls);
      if (!mounted) return;
      await _handleMagnetOutcome(outcome);
    } finally {
      if (mounted) setState(() => _magnetBusy = false);
    }
  }

  /// 115 点播结论的统一处理（磁力点播唯一出口）。
  Future<void> _handleMagnetOutcome(MagnetPlayOutcome outcome) async {
    switch (outcome.kind) {
      case MagnetPlayOutcomeKind.playable:
        setState(() => _magnetState = MagnetDriveState.readyInDrive);
        await pushPlayer<void>(
          context,
          detail: DramaDetail(
            Drama(
              id: 'pan115:magnet:${_entry.vodId}',
              source: 'pan115',
              title: _entry.displayTitle,
              tags: [_magnetCode],
            ),
            [
              Episode({
                'id': outcome.url,
                'title': '正片',
                'direct': true,
                'headers': outcome.headers,
              }, 1),
            ],
          ),
          initialIndex: 0,
          repository: widget.repository,
          store: widget.store,
        );
      case MagnetPlayOutcomeKind.needsLogin:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('115 还没登入：先去底部「网盘」页登入 115，再回来点播'),
            duration: Duration(seconds: 5),
          ),
        );
      case MagnetPlayOutcomeKind.submitted:
        setState(() => _magnetState = MagnetDriveState.downloading);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(outcome.message)));
      case MagnetPlayOutcomeKind.downloading:
        setState(() => _magnetState = MagnetDriveState.downloading);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(outcome.message)));
      case MagnetPlayOutcomeKind.failed:
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(outcome.message)));
    }
  }

  String get _magnetSubtitle => switch (_magnetState) {
    MagnetDriveState.readyInDrive => '网盘里已有这部片，点按直接播',
    MagnetDriveState.downloading => '离线下载中，下好后回来点播',
    MagnetDriveState.notDownloaded => '还没下载，点按自动提交 115 离线下载',
    null => '点按走 115 网盘离线播放',
  };

  /// 点播：地址是库里刚取的。域名与库当前域名不一样时先轻量探活；
  /// 死了就记失效并提示修复，不硬播。没有直链但有磁力线路的
  /// 作品转走磁力点播链。
  Future<void> _play() async {
    if (!_entry.playable) {
      if (!_magnetLoaded) await _loadMagnetState();
      if (!mounted) return;
      if (_magnetUrls.isNotEmpty || actressIsMagnetPlayUrl(_entry.playUrl)) {
        await _playMagnet();
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这条没有可播地址，可点右上角修复试试')));
      return;
    }
    final state = widget.service.stateStore;
    final fingerprint = widget.service.fingerprint;
    final host = filmPlayHost(_entry.playUrl);
    final current = state == null || fingerprint.isEmpty
        ? ''
        : state.currentDomain(fingerprint);
    if (mounted) setState(() => _checking = true);
    try {
      if (host.isNotEmpty && current.isNotEmpty && host != current) {
        // 2026-11-25 预播探活只做快筛：3 秒预算，超时不算死——
        // 活链实测首字节 8–18 秒（00gana-2163 要 12–17 秒），
        // 超时直接放行进播放器（播放器自己拉流，真死了会报错）；
        // 只有明确死的（HTTP 404/410/403、无地址、非法链接）
        // 才记失效并拦下。批量扫库的 probePlayUrl 本身不动。
        final repair = FilmLinkRepairService(
          service: widget.service,
          repository: widget.repository,
          store: widget.store,
          probeTimeout: const Duration(seconds: 3),
        );
        final probe = await repair.probePlayUrl(_entry.playUrl);
        if (filmProbeBlocksPlayback(probe)) {
          repair.markDead(
            site: _entry.site,
            code: _entry.code,
            reason: probe.reason,
          );
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('这条播不了（${probe.reason}），已记失效'),
              action: SnackBarAction(
                label: '去修复',
                onPressed: () => showFilmLinkRepairDialog(
                  context,
                  service: widget.service,
                  repository: widget.repository,
                  store: widget.store,
                ),
              ),
            ),
          );
          return;
        }
      }
      if (!mounted) return;
      await pushPlayer<void>(
        context,
        detail: _entry.toDramaDetail(),
        initialIndex: 0,
        repository: widget.repository,
        store: widget.store,
      );
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _repairThis() async {
    final report = await showFilmLinkRepairDialog(
      context,
      service: widget.service,
      repository: widget.repository,
      store: widget.store,
      entries: [_entry],
    );
    if (report != null && report.fixed > 0 && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已修好，返回列表重进即可播放')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final synopsis = filmPlainText(_entry.content);
    final actresses = _entry.actress
        .split(RegExp(r'[/,，、]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return Scaffold(
      appBar: AppBar(
        title: Text(_entry.displayTitle),
        actions: [
          IconButton(
            icon: const Icon(Icons.healing_outlined),
            tooltip: '修复这条链接',
            onPressed: _repairThis,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          GestureDetector(
            onTap: _checking ? null : _play,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                // 海报中央透明播放键（2026-11-25）：与详情页 _hero 同款
                // 72/44；纯装饰不接手势，点按仍由外层 GestureDetector
                // 接管，走 _play（与“正片”行同一条播放链）。
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _entry.coverUrl.isEmpty
                        ? Container(
                            color: colors.surfaceContainerHighest,
                            child: const Icon(Icons.movie_outlined, size: 48),
                          )
                        : Image.network(
                            _entry.coverUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => Container(
                              color: colors.surfaceContainerHighest,
                              child: const Icon(Icons.movie_outlined, size: 48),
                            ),
                          ),
                    const Center(
                      child: IgnorePointer(
                        child: ActressPosterPlayKey(diameter: 72, iconSize: 44),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            _entry.displayTitle,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (_entry.code.isNotEmpty) Chip(label: Text(_entry.code)),
              if (_entry.category.isNotEmpty)
                Chip(label: Text(_entry.category)),
              if (_entry.site.isNotEmpty) Chip(label: Text(_entry.site)),
              if (_entry.date.isNotEmpty) Chip(label: Text(_entry.date)),
              if (_entry.remarks.isNotEmpty) Chip(label: Text(_entry.remarks)),
            ],
          ),
          if (actresses.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final name in actresses)
                  ActionChip(
                    label: Text(name),
                    avatar: const Icon(Icons.person_outline, size: 16),
                    // 点女优名：回列表只筛这个女优的作品。
                    onPressed: () => Navigator.of(context).pop(name),
                  ),
              ],
            ),
          ],
          if (synopsis.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('简介', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(synopsis),
          ],
          const SizedBox(height: 16),
          Text('播放线路', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          ListTile(
            leading: const Icon(Icons.play_circle_fill),
            title: const Text('正片'),
            subtitle: Text(
              _entry.playable
                  ? '直链播放（parse=0）'
                  : _magnetUrls.isNotEmpty
                  ? '磁力作品 · 走 115 网盘离线播放'
                  : '暂无可播地址',
            ),
            trailing: _checking
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.chevron_right),
            onTap: _checking ? null : _play,
          ),
          if (_magnetUrls.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.cloud_download_outlined),
              title: const Text('磁力 · 115 网盘'),
              subtitle: Text(_magnetSubtitle),
              trailing: _magnetBusy
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : _magnetState != null
                  ? Chip(
                      label: Text(_magnetState!.label),
                      labelStyle: TextStyle(
                        color: _magnetStateColor(_magnetState!),
                        fontSize: 12,
                      ),
                      side: BorderSide(color: _magnetStateColor(_magnetState!)),
                      visualDensity: VisualDensity.compact,
                    )
                  : const Icon(Icons.chevron_right),
              onTap: _magnetBusy ? null : _playMagnet,
            ),
        ],
      ),
    );
  }
}

/// “检测并修复失效链接”对话框：全库批量跑（或只跑给定的条目），
/// 显示进度、可取消、一条失败不堵整批，跑完列汇总（修好/失败/无站）。
/// 返回修复汇总（取消时为 null）。
Future<FilmRepairReport?> showFilmLinkRepairDialog(
  BuildContext context, {
  required FilmLibraryService service,
  required AppRepository repository,
  required LocalStore store,
  List<FilmLibraryEntry>? entries,
}) {
  return showDialog<FilmRepairReport>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _FilmRepairDialog(
      service: service,
      repository: repository,
      store: store,
      entries: entries,
    ),
  );
}

class _FilmRepairDialog extends StatefulWidget {
  const _FilmRepairDialog({
    required this.service,
    required this.repository,
    required this.store,
    this.entries,
  });

  final FilmLibraryService service;
  final AppRepository repository;
  final LocalStore store;
  final List<FilmLibraryEntry>? entries;

  @override
  State<_FilmRepairDialog> createState() => _FilmRepairDialogState();
}

class _FilmRepairDialogState extends State<_FilmRepairDialog> {
  var _done = 0;
  var _total = 0;
  var _running = true;
  var _cancelled = false;
  FilmRepairReport? _report;
  final _log = <String>[];

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    final repair = FilmLinkRepairService(
      service: widget.service,
      repository: widget.repository,
      store: widget.store,
    );
    FilmRepairReport report;
    if (widget.entries != null) {
      final entries = widget.entries!;
      setState(() => _total = entries.length);
      report = await repair.repairEntries(
        entries: entries,
        shouldStop: () => _cancelled,
        onProgress: (done, total) {
          if (mounted) setState(() => _done = done);
        },
      );
    } else {
      report = await repair.repairAll(
        shouldStop: () => _cancelled,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _done = done;
              _total = total;
            });
          }
        },
      );
    }
    if (!mounted) return;
    final failed = [
      for (final r in report.results)
        if (r.outcome == 'failed' || r.outcome == 'noSite')
          '${r.entry.displayTitle}：${r.reason}',
    ];
    setState(() {
      _report = report;
      _running = false;
      _log
        ..clear()
        ..addAll(failed.take(20));
    });
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    return XpAlertDialog(
      title: const Text('检测并修复失效链接'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_running) ...[
              LinearProgressIndicator(
                value: _total == 0 ? null : _done / _total,
              ),
              const SizedBox(height: 12),
              Text('已检测 $_done / $_total 条（轻量探活，不下载整片）'),
            ] else if (report != null) ...[
              Text(
                '已检测 ${report.checked} 条：'
                '本来能播 ${report.healthy} 条，'
                '修好 ${report.fixed} 条，'
                '无对应站点 ${report.noSite} 条，'
                '失败 ${report.failed} 条，'
                '探不出来 ${report.unknown} 条'
                '${_cancelled ? '（已取消）' : ''}。',
              ),
              if (_log.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text('失败明细（前 20 条）：'),
                const SizedBox(height: 4),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [for (final line in _log) Text(line)],
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        if (_running)
          TextButton(
            onPressed: () {
              setState(() => _cancelled = true);
            },
            child: const Text('取消'),
          )
        else
          TextButton(
            onPressed: () => Navigator.of(context).pop(_report),
            child: const Text('完成'),
          ),
      ],
    );
  }
}

/// “追加进女优库”对话框（2026-11-20 19:01）：把影视库文件里的作品
/// 分批追加进女优库，显示进度、可取消、断点续跑；跑完列汇总。
/// 返回追加汇总（取消时为 null）。
Future<FilmAppendReport?> showFilmAppendDialog(
  BuildContext context, {
  required FilmLibraryService service,
  required ActressDatabase database,
}) {
  return showDialog<FilmAppendReport>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _FilmAppendDialog(service: service, database: database),
  );
}

class _FilmAppendDialog extends StatefulWidget {
  const _FilmAppendDialog({required this.service, required this.database});

  final FilmLibraryService service;
  final ActressDatabase database;

  @override
  State<_FilmAppendDialog> createState() => _FilmAppendDialogState();
}

class _FilmAppendDialogState extends State<_FilmAppendDialog> {
  var _scanned = 0;
  var _total = 0;
  var _running = true;
  var _cancelled = false;
  FilmAppendReport? _report;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    FilmAppendReport report;
    try {
      report = await widget.service.appendToLibrary(
        db: widget.database,
        shouldStop: () => _cancelled,
        onProgress: (scanned, total) {
          if (mounted) {
            setState(() {
              _scanned = scanned;
              _total = total;
            });
          }
        },
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _running = false;
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _report = report;
      _scanned = report.scanned;
      _running = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    return XpAlertDialog(
      title: const Text('追加进女优库'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_error != null) ...[
              Text('追加失败：$_error'),
            ] else if (_running) ...[
              LinearProgressIndicator(
                value: _total == 0 ? null : _scanned / _total,
              ),
              const SizedBox(height: 12),
              Text('已扫 $_scanned / $_total 行（每批 200 行，批间不卡界面）'),
              const SizedBox(height: 4),
              const Text('追加时女优库列表的数会跟着涨；取消后下次打开接着跑，不重复加。'),
            ] else if (report != null) ...[
              Text(
                report.done
                    ? '追加完成：扫了 ${report.scanned} 行，'
                          '送进女优库 ${report.mirrored} 条，'
                          '失败 ${report.failedBatches} 批。'
                    : '追加停下：扫了 ${report.scanned} 行，'
                          '送进女优库 ${report.mirrored} 条，'
                          '失败 ${report.failedBatches} 批，'
                          '下次打开接着跑。',
              ),
              const SizedBox(height: 8),
              const Text('回女优库列表刷新，就能看到数涨上去了；播放地址仍走数据库兜底。'),
            ],
          ],
        ),
      ),
      actions: [
        if (_running)
          TextButton(
            onPressed: () {
              setState(() => _cancelled = true);
            },
            child: const Text('取消'),
          )
        else
          TextButton(
            onPressed: () => Navigator.of(context).pop(_report),
            child: const Text('完成'),
          ),
      ],
    );
  }
}
