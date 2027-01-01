// 详情页智能匹配区（2026-11-23 用户令）：按番号查三站元数据、查不到
// 按标题兜底，只显示演员与导演（番号只作匹配键、不显示；厂商、
// 年份不显示）。只加显示，不改播放链路（不碰 _playWork、不碰取流、
// 不写库、不联网、不加关注按钮）。查不到元数据、或元数据里既无
// 导演又无演员时什么都不画（不显示空字段）。
//
// 演员来源（2026-11-27 用户令修订）：原内置 who's 索引已撤，演员
// 改走已导入的女优库数据库（按番号查 video_actress → actresses）；
// 没导入数据库、或库里查不到这个番号，就没有数据库演员这一路，
// 只剩三站元数据（420 码）本身，两边都没有时整区不显示（沿
// 2026-11-23「查不到不显示」口径，不编造）。
//
// 演员行样式按红果详情页截图：小头像 + 只显示名字（2026-11-24
// 用户令：去掉主演/配角，只留名字）。
// 头像地址来自女优库 actresses.avatar，有地址显示真照片，没有
// 地址时 ActressAvatar 回落到名字首字圆圈。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:sqflite/sqflite.dart';

import 'actress_adapter_models.dart';
import 'actress_models.dart';
import 'actress_widgets.dart';
import 'actress_working_db.dart';
import 'jav_code_meta.dart';

/// 数据库按番号查到的演员（女优/男优分开，带头像）。
typedef DbCodeCast = ({
  List<({String name, String avatarUrl})> female,
  List<({String name, String avatarUrl})> male,
});

const DbCodeCast emptyDbCodeCast = (female: [], male: []);

/// 按番号去已导入的内部工作库查演员（只读）：工作库文件不存在
/// （没导入过）直接回空；表不齐/查不到回空；任何失败回空、不抛
/// 错挡详情页。vod_id 候选：番号小写原形与下划线转横杠形。
/// 库里没有 actresses 表时（外来库只有 video_actress）cate_id
/// 本身就是人名，头像留空。
Future<DbCodeCast> dbCastForCode(String code) async {
  final upper = code.trim().toUpperCase();
  if (upper.isEmpty) return emptyDbCodeCast;
  try {
    final dbPath = await actressWorkingDbPath();
    if (!await File(dbPath).exists()) return emptyDbCodeCast;
    // singleInstance: false 单独开一条：默认同路径拿到的是女优库
    // 单例共享连接，finally 的 close() 会把共享主连接关掉，页面
    // 查询随即 database_closed（2026-11-28 真机实证）。
    final db = await openDatabase(
      dbPath,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final tables = {
        for (final row in await db.query(
          'sqlite_master',
          columns: ['name'],
          where: 'type = ?',
          whereArgs: ['table'],
        ))
          (row['name'] as String?) ?? '',
      };
      if (!tables.contains('video_actress') || !tables.contains('videos')) {
        return emptyDbCodeCast;
      }
      final candidates = (<String>{
        upper.toLowerCase(),
        upper.toLowerCase().replaceAll('_', '-'),
        // 序号前缀补形（2026-11-29）：正番号小写形一并入候选——
        // 按 001hmnf-071 查 hmnf-071 行、或反向，都能命中。
        avCodeBareForm(upper)?.toLowerCase() ?? '',
      }..remove('')).toList();
      final marks = List.filled(candidates.length, '?').join(',');
      final List<Map<String, Object?>> rows;
      if (tables.contains('actresses')) {
        rows = await db.rawQuery(
          'SELECT a.name AS name, a.avatar AS avatar, a.sex AS sex '
          'FROM video_actress va '
          'JOIN actresses a ON a.cate_id = va.cate_id '
          'WHERE va.vod_id IN ($marks)',
          candidates,
        );
      } else {
        rows = await db.rawQuery(
          'SELECT va.cate_id AS name, \'\' AS avatar, \'\' AS sex '
          'FROM video_actress va WHERE va.vod_id IN ($marks)',
          candidates,
        );
      }
      final female = <({String name, String avatarUrl})>[];
      final male = <({String name, String avatarUrl})>[];
      final seen = <String>{};
      for (final row in rows) {
        final name = ((row['name'] as String?) ?? '').trim();
        if (name.isEmpty || name == '素人' || !seen.add(name)) continue;
        final entry = (
          name: name,
          avatarUrl: ((row['avatar'] as String?) ?? '').trim(),
        );
        if (((row['sex'] as String?) ?? '').trim() == 'male') {
          male.add(entry);
        } else {
          female.add(entry);
        }
      }
      return (female: female, male: male);
    } finally {
      await db.close();
    }
  } catch (_) {
    return emptyDbCodeCast;
  }
}

/// 数据库按番号查到的一条作品真值（封面/简介/日期）：片库详情
/// 页本地库反查补全用（2026-11-28）。字段全是库里原样，查不到
/// 的字段为空，调用方只填详情里还空着的位置、不覆盖站方数据。
typedef DbCodeEntry = ({
  String cover,
  String content,
  String pubdate,
  String typeName,
});

const DbCodeEntry emptyDbCodeEntry = (
  cover: '',
  content: '',
  pubdate: '',
  typeName: '',
);

/// 按番号去已导入的内部工作库查一条作品（只读）：工作库文件
/// 不存在（没导入过）直接回 null；表不齐/查不到回 null；任何
/// 失败回 null、不抛错挡详情页。与 [dbCastForCode] 同一候选
/// 口径（番号小写原形与下划线转横杠形）。
Future<DbCodeEntry?> dbEntryForCode(String code) async {
  final upper = code.trim().toUpperCase();
  if (upper.isEmpty) return null;
  try {
    final dbPath = await actressWorkingDbPath();
    if (!await File(dbPath).exists()) return null;
    // 同 dbCastForCode：单独开一条连接，不许碰共享主连接。
    final db = await openDatabase(
      dbPath,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final tables = {
        for (final row in await db.query(
          'sqlite_master',
          columns: ['name'],
          where: 'type = ?',
          whereArgs: ['table'],
        ))
          (row['name'] as String?) ?? '',
      };
      if (!tables.contains('videos')) return null;
      // 列感知（2026-11-29 瘦身库）：瘦身格式的 videos 没有
      // vod_content/vod_pubdate/type_name——原先整段 SQL 点
      // 名缺列、被外层 catch 吞成 null，瘦身工作库上本地反
      // 查（含封面）整段失效。改成按现存列拼：封面必取，
      // 其余列在才取；类型名缺列时用行内分类 category 顶
      // typeName 键位（那是库里真有的分类值，不是编造）；
      // 排序只用存在的列。原格式四列全在时 SQL 与原来等价。
      final videoCols = {
        for (final row in await db.rawQuery('PRAGMA table_info(videos)'))
          (row['name'] as String?) ?? '',
      };
      bool has(String col) => videoCols.contains(col);
      final select = <String>[
        'pic_url',
        if (has('vod_content')) 'vod_content' else "'' AS vod_content",
        if (has('vod_pubdate')) 'vod_pubdate' else "'' AS vod_pubdate",
        if (has('type_name'))
          'type_name'
        else if (has('category'))
          'category AS type_name'
        else
          "'' AS type_name",
      ];
      final order = <String>[
        'length(pic_url) DESC',
        if (has('vod_content')) 'length(vod_content) DESC',
      ];
      final candidates = (<String>{
        upper.toLowerCase(),
        upper.toLowerCase().replaceAll('_', '-'),
        // 序号前缀补形（2026-11-29）：同 dbCastForCode。
        avCodeBareForm(upper)?.toLowerCase() ?? '',
      }..remove('')).toList();
      final marks = List.filled(candidates.length, '?').join(',');
      final rows = await db.rawQuery(
        'SELECT ${select.join(', ')} '
        'FROM videos WHERE vod_id IN ($marks) '
        'ORDER BY ${order.join(', ')} LIMIT 1',
        candidates,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      String text(String key) => ((row[key] as String?) ?? '').trim();
      final entry = (
        cover: text('pic_url'),
        content: text('vod_content'),
        pubdate: text('vod_pubdate'),
        typeName: text('type_name'),
      );
      if (entry.cover.isEmpty && entry.content.isEmpty) return null;
      return entry;
    } finally {
      await db.close();
    }
  } catch (_) {
    return null;
  }
}

/// 双线路组装（2026-12-30 用户令：播放链接和磁力都要有）：
/// 播放链接去重保序在前（优先播），磁力只收 magnet: 去重
/// 保序保留（边下边播/115），两类互不冒充。
({List<String> playUrls, List<String> magnetUrls}) assembleDualLines(
  Iterable<String> playUrls,
  Iterable<String> magnetUrls,
) {
  final play = <String>[];
  final seenPlay = <String>{};
  for (final url in playUrls) {
    final u = url.trim();
    if (u.isNotEmpty &&
        !u.toLowerCase().startsWith('magnet:') &&
        seenPlay.add(u)) {
      play.add(u);
    }
  }
  final magnets = <String>[];
  final seenMagnet = <String>{};
  for (final url in magnetUrls) {
    final u = url.trim();
    if (u.toLowerCase().startsWith('magnet:') && seenMagnet.add(u)) {
      magnets.add(u);
    }
  }
  return (playUrls: play, magnetUrls: magnets);
}

/// 双线路状态文案：缺哪类明说缺哪类，不编造。
String dualLineSummary({
  required int playCount,
  required int magnetCount,
  required bool settled,
}) {
  final play = playCount > 0
      ? '播放链接 $playCount 条（优先播放）'
      : (settled ? '暂未补到播放链接' : '播放链接补全中');
  final magnet = magnetCount > 0
      ? '磁力 $magnetCount 条（边下边播/115）'
      : (settled ? '暂未补到磁力' : '磁力补全中');
  return '$play · $magnet';
}

/// 番号在库内 vod_id 的候选形（小写原形/下划线转横杠/
/// 序号前缀补形），单查与批量查共用同一口径。
List<String> dbCodeCandidates(String code) {
  final upper = code.trim().toUpperCase();
  if (upper.isEmpty) return const [];
  return (<String>{
    upper.toLowerCase(),
    upper.toLowerCase().replaceAll('_', '-'),
    avCodeBareForm(upper)?.toLowerCase() ?? '',
  }..remove('')).toList();
}

/// 批量按番号查库内封面（2026年度榜卡片用）：一次开库查
/// 全部番号，键回大写番号、值库内 pic_url 原样，查不到/
/// 无封面的番号不入表，调用方走补全源兜底。失败回空表。
Future<Map<String, String>> dbCoversForCodes(Iterable<String> codes) async {
  final wanted = <String, List<String>>{};
  for (final code in codes) {
    final upper = code.trim().toUpperCase();
    if (upper.isNotEmpty) wanted[upper] = dbCodeCandidates(upper);
  }
  if (wanted.isEmpty) return const {};
  try {
    final dbPath = await actressWorkingDbPath();
    if (!await File(dbPath).exists()) return const {};
    final db = await openDatabase(
      dbPath,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final tables = {
        for (final row in await db.query(
          'sqlite_master',
          columns: ['name'],
          where: 'type = ?',
          whereArgs: ['table'],
        ))
          (row['name'] as String?) ?? '',
      };
      if (!tables.contains('videos')) return const {};
      final byCandidate = <String, String>{};
      for (final e in wanted.entries) {
        for (final c in e.value) {
          byCandidate[c] = e.key;
        }
      }
      final candidates = byCandidate.keys.toList();
      final marks = List.filled(candidates.length, '?').join(',');
      final rows = await db.rawQuery(
        'SELECT vod_id, pic_url FROM videos '
        'WHERE vod_id IN ($marks) '
        "AND pic_url IS NOT NULL AND TRIM(pic_url) <> '' "
        'ORDER BY length(pic_url) DESC',
        candidates,
      );
      final out = <String, String>{};
      for (final row in rows) {
        final code = byCandidate[((row['vod_id'] as String?) ?? '').trim()];
        final cover = ((row['pic_url'] as String?) ?? '').trim();
        if (code != null && cover.isNotEmpty) {
          out.putIfAbsent(code, () => cover);
        }
      }
      return out;
    } finally {
      await db.close();
    }
  } catch (_) {
    return const {};
  }
}

/// 按番号前缀各取一张库内代表作封面（厂牌/前缀榜标识图
/// 用）：键回大写前缀，取不到不入表。
Future<Map<String, String>> dbCoversForPrefixes(
  Iterable<String> prefixes,
) async {
  final wanted = {
    for (final p in prefixes)
      if (p.trim().isNotEmpty) p.trim().toUpperCase(),
  };
  if (wanted.isEmpty) return const {};
  try {
    final dbPath = await actressWorkingDbPath();
    if (!await File(dbPath).exists()) return const {};
    final db = await openDatabase(
      dbPath,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final out = <String, String>{};
      for (final prefix in wanted) {
        final rows = await db.rawQuery(
          'SELECT pic_url FROM videos '
          'WHERE vod_id LIKE ? '
          "AND pic_url IS NOT NULL AND TRIM(pic_url) <> '' "
          'ORDER BY length(pic_url) DESC LIMIT 1',
          ['${prefix.toLowerCase()}-%'],
        );
        if (rows.isNotEmpty) {
          final cover = ((rows.first['pic_url'] as String?) ?? '').trim();
          if (cover.isNotEmpty) out[prefix] = cover;
        }
      }
      return out;
    } finally {
      await db.close();
    }
  } catch (_) {
    return const {};
  }
}

/// 详情页智能匹配区：自包含，详情页只插一行即可。
/// 找不到元数据（或资源缺失）时不占位置。
/// 详情页演员匹配入口（详情页头区演员行与 [CodeMetaSection] 共用）：
/// 三站元数据（420 码，管导演）与已导入数据库演员并行取，任一
/// 失败走空、不挡详情页。[dbCastLoader] 仅测试注入，生产走
/// [dbCastForCode]。匹配先按番号、再按标题兜底（见
/// [JavCodeMeta.match]）；查不到时返回 null，调用方不画演员区。
Future<CodeMeta?> loadCodeMetaForDrama({
  required String dramaId,
  required String title,
  required String sourceId,
  String remark = '',
  Future<DbCodeCast> Function(String code)? dbCastLoader,
}) async {
  try {
    var code = JavCodeMeta.resolveCode(
      id: dramaId,
      title: title,
      sourceId: sourceId,
    );
    if (code.isEmpty && remark.trim().isNotEmpty) {
      code = JavCodeMeta.resolveCode(id: '', title: remark, sourceId: sourceId);
    }
    // 元数据是增强项：资产/库读取卡住时不许无限挡住调用方后续链
    // （影视补全、挂载详情标题链都等在本口后面）。4 秒拿不到就按
    // 没匹配收尾，详情页照常出其余内容。
    final results = await Future.wait([
      JavCodeMeta.instance,
      if (code.isNotEmpty)
        (dbCastLoader ?? dbCastForCode)(code)
      else
        Future<DbCodeCast>.value(emptyDbCodeCast),
    ]).timeout(const Duration(seconds: 4), onTimeout: () => const []);
    if (results.isEmpty) return null;
    final map = results[0] as JavCodeMeta;
    final dbCast = results[1] as DbCodeCast;
    return map.match(
      id: dramaId,
      title: title,
      sourceId: sourceId,
      remark: remark,
      dbFemale: dbCast.female,
      dbMale: dbCast.male,
    );
  } catch (_) {
    // 资源缺失/损坏时不挡详情页：调用方直接不显示演员区。
    return null;
  }
}

class CodeMetaSection extends StatefulWidget {
  const CodeMetaSection({
    super.key,
    required this.dramaId,
    required this.title,
    this.sourceId = '',
    this.dbCastLoader,
  });

  /// 从 Drama 建（详情页用这个）。
  factory CodeMetaSection.forDrama(Drama drama) => CodeMetaSection(
    dramaId: drama.id,
    title: drama.title,
    sourceId: drama.sourceId,
  );

  /// 详情页 drama.id（如 `json:chaoliu:rki-6042`、`code_RKI-6042`）。
  final String dramaId;

  /// 详情页标题（番号查不到时作兜底键）。
  final String title;

  /// 详情页 drama.sourceId（extractAvId 兜底用）。
  final String sourceId;

  /// 测试注入：数据库演员查询；不传走 [dbCastForCode] 真库。
  final Future<DbCodeCast> Function(String code)? dbCastLoader;

  @override
  State<CodeMetaSection> createState() => _CodeMetaSectionState();
}

class _CodeMetaSectionState extends State<CodeMetaSection> {
  CodeMeta? _meta;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(CodeMetaSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dramaId != widget.dramaId ||
        oldWidget.title != widget.title) {
      _resolve();
    }
  }

  Future<void> _resolve() async {
    final generation = ++_generation;
    // 先清掉旧的，防详情页切到另一部时短暂串台。
    setState(() => _meta = null);
    final meta = await _loadMeta();
    if (!mounted || generation != _generation) return;
    setState(() => _meta = meta);
  }

  Future<CodeMeta?> _loadMeta() => loadCodeMetaForDrama(
    dramaId: widget.dramaId,
    title: widget.title,
    sourceId: widget.sourceId,
    dbCastLoader: widget.dbCastLoader,
  );

  @override
  Widget build(BuildContext context) {
    final meta = _meta;
    if (meta == null) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final cast = meta.castWithAvatars;
    // 只加演员和导演：既无导演又无演员时什么都不画（番号只作匹配键、
    // 不显示；厂商、年份不显示）。
    if (meta.director.isEmpty && cast.isEmpty) {
      return const SizedBox.shrink();
    }
    final facts = <({String label, String value})>[
      if (meta.director.isNotEmpty) (label: '导演', value: meta.director),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('演员与导演', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(width: 8),
              Text(
                // 演员来自已导入数据库、导演没有时，来源标女优库；
                // 否则标三站元数据（导演只来自 420 码）。
                meta.fromDb && meta.director.isEmpty ? '女优库' : '三站元数据',
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (facts.isNotEmpty)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final fact in facts)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${fact.label}：${fact.value}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
          if (cast.isNotEmpty) ...[
            const SizedBox(height: 4),
            for (final actor in cast)
              _ActorRow(
                key: ValueKey('code-meta-actor-${actor.name}'),
                name: actor.name,
                avatarUrl: actor.avatarUrl,
              ),
          ],
        ],
      ),
    );
  }
}

/// 演员行：小头像（真照片，没有时回落名字首字圆圈）+ 只显示名字
///（2026-11-24 用户令：主演/配角去掉）。
class _ActorRow extends StatelessWidget {
  const _ActorRow({super.key, required this.name, required this.avatarUrl});

  final String name;
  final String avatarUrl;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          ActressAvatar(avatarUrl: avatarUrl, name: name, radius: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }
}
