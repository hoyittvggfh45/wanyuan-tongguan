import 'dart:async';

import 'episode_source_cache.dart';
import 'drama_playback.dart';
import 'drama_site_content.dart';

/// 红果线路兜底（备用线，主线永远是番茄官方取流）。
///
/// 定位：某一集在番茄取流链上确实拿不到可播地址（`/api/v1/videos/{id}`
/// 报错、超时、回来的地址是空的），才来问红果网页端这条线：
///
///   1. `GET /api/search/result?query=<剧名>` —— 同题找剧（匿名、无签名）
///   2. 详情页内嵌数据取 `vid_list` —— 拿这一集的 vid
///   3. `POST /api/video/protected/fallback-play-info?aid=8662` —— 取正片
///      `main_url`（明文 http(s)，不带密钥）
///
/// 复用本树已有的 [HongguoContentClient]（搜索/详情/取流三个接口它都有），
/// 不再写第二套红果请求。
///
/// 边界如实登记，不编造：
/// - 红果网页端对连载/付费剧通常只放出前若干集，超出范围**没有**地址，
///   这里返回 null 由播放页报「这一集兜不到」，不拿预告片或别集冒充。
/// - 剧名匹配只在归一后完全一致或相似度过线时才认（宁可兜不上，也不能
///   把另一部剧当成这一部播）。
/// 红果兜不到的原因，只用于把播放失败的提示说得具体些。
enum HongguoMiss {
  /// 兜到了，或者还没问过红果。
  none,

  /// 红果搜不到同一部剧（剧名对不上，不拿别的剧顶）。
  noSeries,

  /// 红果有这部剧，但只放出前几集，这一集超出它的范围。
  beyondEpisodeRange,
}

class HongguoFallback {
  HongguoFallback({
    DramaSiteContentClient? client,
    this.totalBudget = const Duration(seconds: 25),
  }) : _client = client ?? HongguoContentClient.webOnly();

  final DramaSiteContentClient _client;

  /// 一次兜底的总时长上限（D12：旧口径搜索12+详情15+取流20
  /// 三段串行各等满、总时长无上限，proven 路径还会整链问两
  /// 遍，用户在播放页干等近一分钟）。三段共享这一份预算，
  /// 每段超时取「本段上限与剩余预算」小者，预算耗尽立即收。
  final Duration totalBudget;

  /// 上一次 [resolve] 没兜到的原因。只是把话说清用，不改变「兜不到就是
  /// 没覆盖」这个结论，也不拿别集冒充这一集。
  HongguoMiss miss = HongguoMiss.none;

  /// 红果那部剧放出多少集（[resolve] 时更新；没匹配上为 0）。
  int coveredEpisodes = 0;

  /// 剧名相似度门槛（鸿蒙同口径）：低于此值视为「不是同一部剧」。
  static const double titleThreshold = 0.62;

  /// 同一部剧的匹配结果沿用多久。短剧一集两分钟，连看几十集时只在第一集
  /// 做一次「搜索 + 详情」，后面每集直接取流；30 分钟后重匹配一次（红果
  /// 那边会追加集数）。
  static const Duration seriesTtl = Duration(minutes: 30);

  /// 进程内缓存：归一剧名 → 已匹配上的红果剧目。只存匹配结果，不存地址
  /// （地址一集一个、会过期）。
  static final Map<String, _CachedSeries> _series = <String, _CachedSeries>{};

  /// 测试用：清掉跨用例的匹配缓存。
  static void clearSeriesCacheForTests() => _series.clear();

  /// 清掉剧目匹配缓存（设备身份重置时连带清预取/匹配缓存用，
  /// 与测试清理同一动作）。
  static void clearSeriesCache() => _series.clear();

  /// 兜一集。兜不到返回 null，调用方按「没覆盖」如实提示。
  Future<EpisodeSource?> resolve({
    required String seriesTitle,
    required int episodeIndex,
  }) async {
    miss = HongguoMiss.none;
    coveredEpisodes = 0;
    final title = seriesTitle.trim();
    if (title.isEmpty || episodeIndex < 0) {
      miss = HongguoMiss.noSeries;
      return null;
    }

    final watch = Stopwatch()..start();
    Duration? remaining() {
      final left = totalBudget - watch.elapsed;
      return left <= Duration.zero ? null : left;
    }

    final detail = await _detailFor(title, remaining);
    if (detail == null || detail.episodes.isEmpty) {
      miss = HongguoMiss.noSeries;
      return null;
    }
    coveredEpisodes = detail.episodes.length;
    if (episodeIndex >= detail.episodes.length) {
      // 红果网页端只放前若干集：这一集确实没地址，如实登记，不拿别集顶。
      miss = HongguoMiss.beyondEpisodeRange;
      return null;
    }

    final playSource = await _safePlaySource(
      detail.episodes[episodeIndex],
      remaining,
    );
    if (playSource == null) {
      miss = HongguoMiss.beyondEpisodeRange;
      return null;
    }
    final url = playSource.url.trim();
    if (url.isEmpty) {
      miss = HongguoMiss.beyondEpisodeRange;
      return null;
    }

    return EpisodeSource(
      url,
      playSource.keyHex,
      <EpisodeVariant>[
        for (final variant in playSource.variants)
          if (variant.url.trim().isNotEmpty)
            EpisodeVariant(
              name: variant.name.isEmpty ? '默认' : variant.name,
              url: variant.url,
              keyHex: variant.keyHex,
              height: variant.height,
            ),
      ],
      null,
      playSource.subs,
      playSource.headers,
      playSource.originalUrl,
      playSource.forceMpv,
    );
  }

  /// 按剧名找红果那边的同一部剧，命中后连同集列表一起缓存。
  ///
  /// 匹配规则没变：归一后相似度过线才认，宁可兜不上也不把别的剧当这部播。
  Future<DramaSiteDetail?> _detailFor(
    String title,
    Duration? Function() remaining,
  ) async {
    final key = normalizeDramaTitle(title);
    final cached = _series[key];
    final now = DateTime.now();
    if (cached != null && now.difference(cached.at) < seriesTtl) {
      return cached.detail;
    }
    final hits = await _safeSearch(title, remaining);
    if (hits.isEmpty) return null;
    DramaSiteItem? best;
    var bestScore = 0.0;
    for (final hit in hits) {
      final score = titleSimilarity(title, hit.title);
      if (score > bestScore) {
        bestScore = score;
        best = hit;
      }
    }
    if (best == null || bestScore < titleThreshold) return null;
    final detail = await _safeDetail(best.id, remaining);
    if (detail == null || detail.episodes.isEmpty) return null;
    if (_series.length >= 12) _series.remove(_series.keys.first);
    _series[key] = _CachedSeries(now, detail);
    return detail;
  }

  /// 本段可用超时：段上限与总预算剩余取小；预算耗尽回 null
  /// （调用方立即收，不再发请求）。
  Duration? _slice(Duration cap, Duration? Function() remaining) {
    final left = remaining();
    if (left == null) return null;
    return left < cap ? left : cap;
  }

  Future<List<DramaSiteItem>> _safeSearch(
    String title,
    Duration? Function() remaining,
  ) async {
    final slice = _slice(const Duration(seconds: 12), remaining);
    if (slice == null) return const [];
    try {
      return await _client.search(title).timeout(slice);
    } catch (_) {
      return const [];
    }
  }

  Future<DramaSiteDetail?> _safeDetail(
    String seriesId,
    Duration? Function() remaining,
  ) async {
    final slice = _slice(const Duration(seconds: 15), remaining);
    if (slice == null) return null;
    try {
      return await _client.detail(seriesId).timeout(slice);
    } catch (_) {
      return null;
    }
  }

  Future<DramaPlaySource?> _safePlaySource(
    DramaSiteEpisode episode,
    Duration? Function() remaining,
  ) async {
    final slice = _slice(const Duration(seconds: 20), remaining);
    if (slice == null) return null;
    try {
      return await _client.playSource(episode).timeout(slice);
    } catch (_) {
      return null;
    }
  }
}

/// 剧名归一：去空白/标点/括号注释与常见后缀，只留可比对的干名。
String normalizeDramaTitle(String raw) {
  var text = raw.trim().toLowerCase();
  // 全角括号注释（演员/年份/别名）整段去掉。
  text = text.replaceAll(RegExp(r'[\(（\[【].*?[\)）\]】]'), '');
  // 常见营销后缀。
  for (final suffix in const [
    '短剧版',
    '短剧',
    '完整版',
    '未删减版',
    '国语版',
    '高清版',
    '抢先版',
    '大结局',
  ]) {
    text = text.replaceAll(suffix, '');
  }
  // 只留文字与数字。
  text = text.replaceAll(RegExp(r'[^\u4e00-\u9fa5a-z0-9]'), '');
  // 季/部号是判别信息不许剥（D13：旧口径把「第2季」剥成干名，
  // 与第1季/无季号同名剧归一相同、缓存同键，兜底串台播错季）。
  // 中文数字季号先归一成阿拉伯数字，两边写法不同也认同一季。
  text = text.replaceAllMapped(
    RegExp(r'第([一二三四五六七八九十]+)(季|部)'),
    (m) => '第${_chineseNumeral(m.group(1)!)}${m.group(2)}',
  );
  // 集号后缀：播放页标题常是「某某剧 第12集 / EP12 / 12话」，带着它去和
  // 红果的剧名比，相似度会被尾数拉低到门限以下，白白兜不上。
  // 只剥集/话/期，季/部保留（见上）。
  text = text.replaceAll(RegExp(r'(第\d+[集话期]|ep\d+|d\d+集?)$'), '');
  return text;
}

/// 中文数字（一~九十九）→ 阿拉伯数字，认不出回原文。
String _chineseNumeral(String raw) {
  const digits = {
    '一': 1, '二': 2, '三': 3, '四': 4, '五': 5,
    '六': 6, '七': 7, '八': 8, '九': 9,
  };
  if (raw == '十') return '10';
  final ten = raw.indexOf('十');
  if (ten >= 0) {
    final tens = ten == 0 ? 1 : digits[raw[ten - 1]];
    final ones = ten == raw.length - 1 ? 0 : digits[raw[ten + 1]];
    if (tens == null || ones == null) return raw;
    return '${tens * 10 + ones}';
  }
  final value = digits[raw];
  return value == null ? raw : '$value';
}

/// 剧名里的季/部号（归一后认），没有回 null。
int? dramaSeasonOf(String raw) {
  final match = RegExp(r'第(\d+)[季部]').firstMatch(normalizeDramaTitle(raw));
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// 两剧名季号是否冲突：两边都有季号且不同必冲突；一边是
/// 第2季起、另一边没季号也冲突（无季号默认第一季，拿它兜
/// 第二季就是串台）。第一季与无季号不冲突。
bool dramaSeasonConflicts(String a, String b) {
  final left = dramaSeasonOf(a);
  final right = dramaSeasonOf(b);
  if (left != null && right != null) return left != right;
  final only = left ?? right;
  return only != null && only > 1;
}

/// 剧名相似度（二元组 Dice 系数，0..1）。纯函数，可单测。
double titleSimilarity(String a, String b) {
  // 季号冲突直接判不是同一部（D13）：干名再像也不许串季。
  if (dramaSeasonConflicts(a, b)) return 0;
  final left = normalizeDramaTitle(a);
  final right = normalizeDramaTitle(b);
  if (left.isEmpty || right.isEmpty) return 0;
  if (left == right) return 1;
  if (left.length == 1 || right.length == 1) {
    return left == right ? 1 : 0;
  }
  final leftGrams = _bigrams(left);
  final rightGrams = _bigrams(right);
  var overlap = 0;
  for (final gram in leftGrams) {
    if (rightGrams.contains(gram)) overlap++;
  }
  return (2 * overlap) / (leftGrams.length + rightGrams.length);
}

Set<String> _bigrams(String text) {
  final grams = <String>{};
  for (var i = 0; i + 1 < text.length; i++) {
    grams.add(text.substring(i, i + 2));
  }
  return grams;
}

/// 一部已匹配上的红果剧：记录匹配时间与集列表。
class _CachedSeries {
  const _CachedSeries(this.at, this.detail);

  final DateTime at;
  final DramaSiteDetail detail;
}

/// 番茄主线失败、红果兜上过的剧（按归一剧名）。同一部剧再次打开时直接先走
/// 红果，省掉番茄那条注定失败的重试与超时；红果自己兜不到还会回番茄主线。
/// 只为省一次等待，进程退出即清空。
final Map<String, DateTime> _provenHongguo = <String, DateTime>{};

/// 这部剧最近有没有靠红果兜上过（6 小时内有效）。
bool hongguoProvenFor(String rawTitle) {
  final key = normalizeDramaTitle(rawTitle);
  if (key.isEmpty) return false;
  final at = _provenHongguo[key];
  if (at == null) return false;
  if (DateTime.now().difference(at) > const Duration(hours: 6)) {
    _provenHongguo.remove(key);
    return false;
  }
  return true;
}

/// 记下这部剧是红果兜上的。
void markHongguoProven(String rawTitle) {
  final key = normalizeDramaTitle(rawTitle);
  if (key.isEmpty) return;
  if (_provenHongguo.length >= 40) {
    _provenHongguo.remove(_provenHongguo.keys.first);
  }
  _provenHongguo[key] = DateTime.now();
}

/// 自带核心短剧统一取流：番茄主线优先，失败（报错/超时/空地址）走红果
/// 兜底；已证明靠红果的剧先问红果、兜不到再回番茄。EXO 整页、详情
/// 内嵌会话、MPV/MDK 页共用这一条，免得只有 EXO 能播、其余取流失败
/// （2026-12-17 用户截图详情内嵌 MPV 徽标面取流失败定根）。
/// 只许自带核心（contentLoader 为空）调用：第三方站剧名与红果重名会串台。
Future<EpisodeSource> episodeSourceWithHongguoFallback({
  required Future<EpisodeSource> Function() primary,
  required String seriesTitle,
  required int episodeIndex,
  HongguoFallback? fallback,
}) async {
  final title = seriesTitle.trim();
  Future<EpisodeSource?> viaHongguo() async {
    if (title.isEmpty || episodeIndex < 0) return null;
    try {
      final source = await (fallback ?? HongguoFallback()).resolve(
        seriesTitle: title,
        episodeIndex: episodeIndex,
      );
      if (source != null) markHongguoProven(title);
      return source;
    } catch (_) {
      return null;
    }
  }

  var hongguoTried = false;
  if (hongguoProvenFor(title)) {
    hongguoTried = true;
    final early = await viaHongguo();
    if (early != null) return early;
  }
  try {
    return await primary();
  } catch (_) {
    // proven 路径刚问过红果且没兜上，主线失败后不再整链重问
    // 一遍（D12：旧口径同一 resolve 跑两次、总时长翻倍）。
    if (!hongguoTried) {
      final source = await viaHongguo();
      if (source != null) return source;
    }
    rethrow;
  }
}
