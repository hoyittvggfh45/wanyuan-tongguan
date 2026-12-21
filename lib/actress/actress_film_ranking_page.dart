import 'package:flutter/material.dart';

import '../services/play_route_save.dart' show dbPlaySourceLabels;
import 'actress_av_style.dart';
import 'actress_database.dart';
import 'daily_ranking.dart';
import 'actress_film_library.dart';
import 'actress_library_db.dart';
import 'actress_models.dart';
import 'actress_work_detail_page.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_store.dart';
import 'watch_rank.dart';

/// 影片榜一条：名次由列表顺序定，本类只带卡片要显的字段。
class FilmRankEntry {
  const FilmRankEntry({
    required this.vodId,
    required this.code,
    required this.title,
    this.coverUrl = '',
    this.actressLabel = '',
    this.sourceLabel = '',
    required this.heatLabel,
    required this.fromLibraryRanking,
  });

  /// 库内 vod_id（库内榜单条目有值，点开走本地详情入口）；
  /// 人气补齐条目为空，点开走番号入口。
  final String vodId;

  /// 番号显示形（大写带横杠优先）。
  final String code;
  final String title;
  final String coverUrl;
  final String actressLabel;

  /// 站点来源展示名（本地库 play_from），标题下副行带上。
  final String sourceLabel;

  /// 热度标注：库内榜单条目显「库内榜单」，人气补齐条目显
  /// 「热度 N」（女优人气分，见 [buildFilmRanking]）。
  final String heatLabel;

  /// 是否来自库内 video_ranking 榜单表。
  final bool fromLibraryRanking;
}

/// 组装影片榜前 [limit] 部（纯函数，供测试与页面共用）。
///
/// 排序依据（2026-12-12 用户令「按照影片火热度或者评分来排
/// 前1000部」；核库结论：导入库 videos 表没有影片评分/播放量/
/// 收藏数字段，不编造）：
/// 1. 库内榜单优先：导入库自带 video_ranking 表（vod_id +
///    rank_no，库方给的热度序，约 50 条）按表内顺序在前；
///    瘦身库没有这张表，这段为空。
/// 2. 不足 [limit] 按女优人气补齐：候选女优按人气分
///    （[actressRankScore]：MissAV/whos 名次换算名气分 +
///    潮流推荐 + 作品分；视频库模式没有名次/评分，人气分
///    只剩作品分）从高到低，每位女优最多占 [perActressCap]
///    部（防一位女优刷满整榜），同女优作品按日期新→旧；
///    与库内榜单同番号去重（库内那份留）。
List<FilmRankEntry> buildFilmRanking({
  required List<FilmLibraryEntry> ranked,
  required List<({ActressPerson person, List<ActressWork> works})> candidates,
  int limit = 1000,
  int perActressCap = 3,
}) {
  final entries = <FilmRankEntry>[];
  final seenCodes = <String>{};
  String codeKeyOf(String code) =>
      code.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]'), '');

  for (final film in ranked) {
    if (entries.length >= limit) break;
    final code = film.code.isNotEmpty ? film.code : film.vodId;
    final key = codeKeyOf(code);
    if (key.isNotEmpty && !seenCodes.add(key)) continue;
    entries.add(
      FilmRankEntry(
        vodId: film.vodId,
        code: code.toUpperCase(),
        title: film.displayTitle,
        coverUrl: film.coverUrl,
        actressLabel: film.actress,
        sourceLabel: dbPlaySourceLabels(
          film.sites.isNotEmpty ? film.sites : [film.site],
        ),
        heatLabel: '库内榜单',
        fromLibraryRanking: true,
      ),
    );
  }

  final sorted = [...candidates]
    ..sort((a, b) => compareActressRank(a.person, b.person));
  for (final candidate in sorted) {
    if (entries.length >= limit) break;
    final person = candidate.person;
    if (actressPseudoNames.contains(person.displayName.trim())) continue;
    final works = [...candidate.works]
      ..sort((a, b) {
        final byDate = b.date.compareTo(a.date);
        if (byDate != 0) return byDate;
        return a.codeKey.compareTo(b.codeKey);
      });
    var taken = 0;
    for (final work in works) {
      if (entries.length >= limit || taken >= perActressCap) break;
      final code = work.codeDisplay.isNotEmpty
          ? work.codeDisplay
          : work.codeKey;
      final key = codeKeyOf(code);
      if (key.isEmpty || !seenCodes.add(key)) continue;
      taken++;
      entries.add(
        FilmRankEntry(
          vodId: '',
          code: code.toUpperCase(),
          title: work.displayTitle,
          coverUrl: work.coverUrl,
          actressLabel: person.displayName,
          sourceLabel: dbPlaySourceLabels(
            work.sites.isNotEmpty ? work.sites : [work.site],
          ),
          heatLabel: '热度 ${actressRankScore(person)}',
          fromLibraryRanking: false,
        ),
      );
    }
  }
  return entries;
}

/// 作品榜当日榜（纯函数）：候选池按日期种子每日随机抽换，
/// 取前 [limit] 部，名次即当日顺序（同日稳定、次日更换）。
List<FilmRankEntry> buildFilmDailyTop(
  List<FilmRankEntry> pool, {
  int limit = 1000,
  DateTime? day,
}) {
  return dailyShuffled(
    pool,
    keyOf: (e) => e.code.isNotEmpty ? e.code : e.vodId,
    salt: 'film',
    day: day,
  ).take(limit).toList();
}

/// 作品榜按用户播放浏览量排（2026-12-21 用户令，纯函数）：
/// 服务端聚合里有量的作品在前按播放+浏览合计倒序（池里同
/// 番号条目复用其库内信息只换热度标注，池外作品用聚合带回
/// 的标题/封面/女优组卡、点开走番号入口）；无量条目保持入参
/// 每日随机序补满。没聚合数据原样截取，等于每日随机榜。
List<FilmRankEntry> buildFilmWatchTop(
  List<FilmRankEntry> pool,
  WatchRankData rank, {
  int limit = 1000,
}) {
  if (rank.works.isEmpty) return pool.take(limit).toList();
  final poolByCode = <String, FilmRankEntry>{
    for (final entry in pool)
      if (watchCodeKey(entry.code).isNotEmpty) watchCodeKey(entry.code): entry,
  };
  final counted = [...rank.works]..sort((a, b) => b.total.compareTo(a.total));
  final entries = <FilmRankEntry>[];
  final seen = <String>{};
  for (final work in counted) {
    if (entries.length >= limit) break;
    final key = watchCodeKey(work.code);
    if (key.isEmpty || !seen.add(key)) continue;
    final heat = '播放浏览 ${work.total} 次';
    final pooled = poolByCode[key];
    entries.add(
      pooled == null
          ? FilmRankEntry(
              vodId: '',
              code: work.code.toUpperCase(),
              title: work.title.isNotEmpty ? work.title : work.code,
              coverUrl: work.cover,
              actressLabel: work.actresses.join(' / '),
              heatLabel: heat,
              fromLibraryRanking: false,
            )
          : FilmRankEntry(
              vodId: pooled.vodId,
              code: pooled.code,
              title: pooled.title,
              coverUrl: pooled.coverUrl.isNotEmpty
                  ? pooled.coverUrl
                  : work.cover,
              actressLabel: pooled.actressLabel.isNotEmpty
                  ? pooled.actressLabel
                  : work.actresses.join(' / '),
              sourceLabel: pooled.sourceLabel,
              heatLabel: heat,
              fromLibraryRanking: pooled.fromLibraryRanking,
            ),
    );
  }
  for (final entry in pool) {
    if (entries.length >= limit) break;
    final key = watchCodeKey(entry.code);
    if (key.isNotEmpty && !seen.add(key)) continue;
    entries.add(entry);
  }
  return entries;
}

/// 影片榜（2026-12-12 用户令：原「排行榜」改影片榜，按影片
/// 火热度排前 1000 部，不再排女优）。取数与排序依据见
/// [buildFilmRanking]；点卡进标准作品详情页（库内榜单条目
/// 走本地入口、人气补齐条目走番号入口）。
class FilmRankingPage extends StatefulWidget {
  const FilmRankingPage({
    super.key,
    required this.repository,
    required this.store,
    required this.database,
    this.rankedLoader,
    this.embedded = false,
    this.today,
    this.watchRankLoader,
  });

  final AppRepository repository;
  final LocalStore store;
  final ActressDatabase database;

  /// 测试注入：库内榜单取数；不传时现建 FilmLibraryService
  /// 读导入库 video_ranking 表。
  final Future<List<FilmLibraryEntry>> Function()? rankedLoader;

  /// 内嵌进日本女优榜单页作品榜页签时不套 Scaffold/AppBar。
  final bool embedded;

  /// 测试注入：当日日期（每日随机种子）；不传用本地今天。
  final DateTime? today;

  /// 测试注入：播放浏览聚合榜取数；不传拉服务端聚合。
  final Future<WatchRankData> Function()? watchRankLoader;

  @override
  State<FilmRankingPage> createState() => _FilmRankingPageState();
}

class _FilmRankingPageState extends State<FilmRankingPage> {
  var _entries = <FilmRankEntry>[];
  var _watchRanked = false;
  var _loading = true;
  var _generation = 0;

  /// 作品榜点卡当前页详情（2026-12-21 用户令作品也不
  /// 跳转）：内嵌时不推路由，详情盖在榜单网格上方，
  /// 返回只回作品榜。
  Widget? _inlineDetail;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<List<FilmLibraryEntry>> _loadRanked() async {
    final loader = widget.rankedLoader;
    if (loader != null) return loader();
    final service = FilmLibraryService(database: widget.database);
    return service.listLibraryFilms(rankedOnly: true, offset: 0, limit: 1000);
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() => _loading = true);
    var ranked = const <FilmLibraryEntry>[];
    try {
      ranked = await _loadRanked();
    } catch (_) {
      // 库内榜单取不到（没导入/瘦身库无表）不整榜空白：
      // 下面人气补齐照常组榜。
      ranked = const [];
    }
    var candidates =
        const <({ActressPerson person, List<ActressWork> works})>[];
    if (ranked.length < 1000) {
      try {
        final persons = await widget.database.allPersonsForRanking(
          sex: ActressSexFilter.all,
        );
        final top =
            persons
                .where(
                  (person) =>
                      !actressPseudoNames.contains(person.displayName.trim()),
                )
                .toList()
              ..sort(compareActressRank);
        // 每日随机：人气前 2000 池按日期种子抽 400 位组候选
        // （榜单前 1000 部，候选池同步扩），同日稳定、次日
        // 换人，作品榜成员随之更换。取作品分批并行防串行慢。
        final picked = dailyShuffled(
          top.take(2000).toList(),
          keyOf: (person) => actressNameKey(person.displayName),
          salt: 'film-candidates',
          day: widget.today,
        ).take(400).toList();
        final loaded = <({ActressPerson person, List<ActressWork> works})>[];
        for (var start = 0; start < picked.length; start += 20) {
          final batch = picked.skip(start).take(20);
          loaded.addAll(
            await Future.wait([
              for (final person in batch)
                widget.database
                    .worksForPerson(person.localId, offset: 0, limit: 12)
                    .then((works) => (person: person, works: works)),
            ]),
          );
        }
        candidates = loaded;
      } catch (_) {
        candidates = const [];
      }
    }
    var watchRank = WatchRankData();
    try {
      watchRank =
          await (widget.watchRankLoader?.call() ?? fetchWatchRankData());
    } catch (_) {
      watchRank = WatchRankData();
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      // 候选池组 3000 部：有播放浏览聚合按量排（池外有量作品
      // 也进榜），没数据当日榜从池里每日随机抽前 1000。
      final pool = buildFilmDailyTop(
        buildFilmRanking(ranked: ranked, candidates: candidates, limit: 3000),
        limit: 3000,
        day: widget.today,
      );
      _entries = buildFilmWatchTop(pool, watchRank);
      _watchRanked = watchRank.works.isNotEmpty;
      _loading = false;
    });
  }

  void _openEntry(FilmRankEntry entry) {
    Widget detail({required bool embedded}) =>
        entry.fromLibraryRanking && entry.vodId.isNotEmpty
        ? ActressWorkDetailPage.local(
            key: ValueKey('film-ranking-inline-${entry.vodId}'),
            vodId: entry.vodId,
            fallback: ActressLibraryDbFallback.shared,
            repository: widget.repository,
            embedded: embedded,
            onClose: embedded
                ? () => setState(() => _inlineDetail = null)
                : null,
          )
        : ActressWorkDetailPage.byCode(
            key: ValueKey('film-ranking-inline-${entry.code}'),
            code: entry.code,
            title: entry.title,
            poster: entry.coverUrl,
            fallback: ActressLibraryDbFallback.shared,
            repository: widget.repository,
            embedded: embedded,
            onClose: embedded
                ? () => setState(() => _inlineDetail = null)
                : null,
          );
    if (widget.embedded) {
      setState(() => _inlineDetail = detail(embedded: true));
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: const RouteSettings(name: 'detail'),
        builder: (_) => detail(embedded: false),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final body = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Row(
            children: [
              Text(
                _watchRanked ? '按用户播放浏览量排' : '每日随机前 1000 部',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const Spacer(),
              Flexible(
                child: Text(
                  _watchRanked
                      ? '播放+浏览合计 · 无量作品每日随机补位'
                      : '每日随机更换 · 库内榜单与女优人气池抽选',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(child: _buildBody(colors)),
      ],
    );
    if (widget.embedded) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Offstage(offstage: _inlineDetail != null, child: body),
          if (_inlineDetail != null) _inlineDetail!,
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.emoji_events_outlined),
            SizedBox(width: 8),
            Text('影片榜'),
          ],
        ),
      ),
      body: body,
    );
  }

  Widget _buildBody(ColorScheme colors) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_entries.isEmpty) {
      return Center(
        child: Text(
          '暂无影片榜数据（先导入数据库）',
          style: TextStyle(color: colors.onSurfaceVariant),
        ),
      );
    }
    // 12.93 用户令「影片榜要卡片列表」：横行列表改作品网格卡
    // （大封面卡＋标题＋番号·女优·热度），名次徽标保留压在
    // 封面左上角，点卡进详情不变。
    return GridView.builder(
      key: const ValueKey('film-ranking-list'),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 10,
        mainAxisSpacing: 14,
        childAspectRatio: 0.58,
      ),
      itemCount: _entries.length,
      itemBuilder: (context, index) {
        final entry = _entries[index];
        final rank = index + 1;
        return InkWell(
          key: ValueKey('film-rank-$rank'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => _openEntry(entry),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: entry.coverUrl.isEmpty
                          ? ColoredBox(color: AvStyle.fieldFill)
                          : Image.network(
                              entry.coverUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  ColoredBox(color: AvStyle.fieldFill),
                            ),
                    ),
                    Positioned(
                      left: 6,
                      top: 6,
                      child: _RankBadge(rank: rank, onCover: true),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                entry.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                [
                  if (entry.code.isNotEmpty) entry.code,
                  if (entry.actressLabel.isNotEmpty) entry.actressLabel,
                  if (entry.sourceLabel.isNotEmpty) entry.sourceLabel,
                  entry.heatLabel,
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 名次徽标：前三名金/银/铜底色区分，其余只显示名次数字。
class _RankBadge extends StatelessWidget {
  const _RankBadge({required this.rank, this.onCover = false});

  final int rank;

  /// 压在封面上时非前三名也给深色底，保证名次看得清。
  final bool onCover;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final Color? background;
    final Color? foreground;
    switch (rank) {
      case 1:
        background = const Color(0xFFD4A017);
        foreground = Colors.white;
      case 2:
        background = const Color(0xFF9AA0A6);
        foreground = Colors.white;
      case 3:
        background = const Color(0xFFB07A4F);
        foreground = Colors.white;
      default:
        background = onCover ? const Color(0x99000000) : null;
        foreground = onCover ? Colors.white : null;
    }
    if (background == null) {
      return SizedBox(
        width: 28,
        child: Center(
          child: Text(
            '$rank',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return Container(
      constraints: const BoxConstraints(minWidth: 26),
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(13),
      ),
      alignment: Alignment.center,
      child: Text(
        '$rank',
        style: TextStyle(fontWeight: FontWeight.w700, color: foreground),
      ),
    );
  }
}
