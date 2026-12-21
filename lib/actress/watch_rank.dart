import '../auth/tg_group_auth.dart';
import 'actress_models.dart';

/// app 排行榜按用户播放浏览量排（2026-12-21 用户令「app 里面的
/// 排行榜能不能根据用户播放浏览量来排」）：真出画计播放、进详情
/// 计浏览，壳带绑定凭证上报服务端聚合（与机器人面板观看排行
/// 同一份数据），榜单页拉聚合次数按播放+浏览合计倒序排，
/// 不显示任何用户。服务端没数据/拉不到时榜单回退每日随机，
/// 不编造热度。

/// 一位女优的聚合播放浏览量。
class WatchActressRank {
  const WatchActressRank({
    required this.name,
    this.avatar = '',
    this.playCount = 0,
    this.browseCount = 0,
  });

  final String name;
  final String avatar;
  final int playCount;
  final int browseCount;

  int get total => playCount + browseCount;
}

/// 一部作品的聚合播放浏览量。
class WatchWorkRank {
  const WatchWorkRank({
    required this.code,
    this.title = '',
    this.cover = '',
    this.actresses = const [],
    this.playCount = 0,
    this.browseCount = 0,
  });

  final String code;
  final String title;
  final String cover;
  final List<String> actresses;
  final int playCount;
  final int browseCount;

  int get total => playCount + browseCount;
}

/// 番号归一键（与影片榜去重同口径：去空格/横杠/下划线小写）。
String watchCodeKey(String code) =>
    code.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]'), '');

/// 服务端聚合榜（女优/作品各按合计倒序，服务端已排好）。
class WatchRankData {
  WatchRankData({this.actresses = const [], this.works = const []})
    : actressTotalByNameKey = {
        for (final row in actresses)
          if (row.total > 0) actressNameKey(row.name): row.total,
      },
      workTotalByCodeKey = {
        for (final row in works)
          if (row.total > 0 && watchCodeKey(row.code).isNotEmpty)
            watchCodeKey(row.code): row.total,
      };

  final List<WatchActressRank> actresses;
  final List<WatchWorkRank> works;

  /// 女优名归一键 → 播放浏览合计（简繁同名对得上）。
  final Map<String, int> actressTotalByNameKey;

  /// 番号归一键 → 播放浏览合计。
  final Map<String, int> workTotalByCodeKey;

  bool get isEmpty => actresses.isEmpty && works.isEmpty;

  int actressTotal(String name) =>
      actressTotalByNameKey[actressNameKey(name)] ?? 0;

  int workTotal(String code) => workTotalByCodeKey[watchCodeKey(code)] ?? 0;
}

/// 解析 /api/watch-rank 回包（纯函数）：字段缺失/类型不对一律
/// 跳过该行，不编造；合计以服务端 total 为准，缺失时播放+浏览。
WatchRankData parseWatchRank(Map<String, dynamic>? json) {
  if (json == null || json['ok'] != true) return WatchRankData();
  int countOf(Map row, String key) => (row[key] as num?)?.toInt() ?? 0;
  (int, int) countsOf(Map row) {
    var play = countOf(row, 'play_count');
    final browse = countOf(row, 'browse_count');
    final total = countOf(row, 'total');
    if (play + browse == 0 && total > 0) play = total;
    return (play, browse);
  }

  final actresses = <WatchActressRank>[];
  final rawActresses = json['actresses'];
  if (rawActresses is List) {
    for (final raw in rawActresses) {
      if (raw is! Map) continue;
      final name = '${raw['name'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final (play, browse) = countsOf(raw);
      if (play + browse <= 0) continue;
      actresses.add(
        WatchActressRank(
          name: name,
          avatar: '${raw['avatar'] ?? ''}',
          playCount: play,
          browseCount: browse,
        ),
      );
    }
  }
  final works = <WatchWorkRank>[];
  final rawWorks = json['works'];
  if (rawWorks is List) {
    for (final raw in rawWorks) {
      if (raw is! Map) continue;
      final code = '${raw['code'] ?? ''}'.trim();
      if (code.isEmpty) continue;
      final (play, browse) = countsOf(raw);
      if (play + browse <= 0) continue;
      works.add(
        WatchWorkRank(
          code: code,
          title: '${raw['title'] ?? ''}',
          cover: '${raw['cover'] ?? ''}',
          actresses: [
            if (raw['actresses'] is List)
              for (final name in raw['actresses'] as List)
                if ('$name'.trim().isNotEmpty) '$name'.trim(),
          ],
          playCount: play,
          browseCount: browse,
        ),
      );
    }
  }
  return WatchRankData(actresses: actresses, works: works);
}

/// 拉服务端聚合榜：未绑定/拉不到回空榜，榜单页回退每日随机。
Future<WatchRankData> fetchWatchRankData({int limit = 1000}) async {
  try {
    return parseWatchRank(
      await TgGroupAuth.instance.fetchWatchRank(limit: limit),
    );
  } catch (_) {
    return WatchRankData();
  }
}

/// 女优榜按播放浏览量排（纯函数）：有量者在前按合计倒序，
/// 同量与无量者保持入参原序（入参是每日随机序，同日稳定）；
/// 无量数据时原样返回，等于每日随机榜。
List<ActressPerson> sortActressesByWatchRank(
  List<ActressPerson> persons,
  WatchRankData rank,
) {
  if (rank.actressTotalByNameKey.isEmpty) return persons;
  final indexed = persons.indexed.toList();
  indexed.sort((a, b) {
    final byTotal = rank
        .actressTotal(b.$2.displayName)
        .compareTo(rank.actressTotal(a.$2.displayName));
    if (byTotal != 0) return byTotal;
    return a.$1.compareTo(b.$1);
  });
  return [for (final entry in indexed) entry.$2];
}
