/// 播放链接时效判定（2027-01-01 用户令：有时效的播放链接
/// 在详情页标记到期时间）。
///
/// 通用口径，不认具体站：一条本地线路的到期日三路任一命中——
/// ① 附属表 `<站>_play_url_meta.expires_at`（结构化，优先）；
/// ② play_url 带 `e=` 时间戳参数（秒/毫秒 Unix 时间戳）；
/// ③ play_from 文案含「YYYY-MM-DD到期」。
/// play_from 含「无时效」= 明确无时效线路；三路都不命中且
/// 无「无时效」标记 = 无时效信息（不显示、不猜）。

/// 一条线路的时效判定结果。
class PlayUrlExpiry {
  const PlayUrlExpiry({this.expiresAt, this.noExpiry = false});

  /// 到期日（本地日期，时分秒归零）；null = 无到期日。
  final DateTime? expiresAt;

  /// play_from 明确标了「无时效」。
  final bool noExpiry;

  bool get hasExpiry => expiresAt != null;
}

final RegExp _sourceExpiryPattern = RegExp(
  r'(\d{4})-(\d{1,2})-(\d{1,2})\s*到期',
);
final RegExp _datePattern = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})');

DateTime? _validDate(int year, int month, int day) {
  if (year < 2000 || year > 2100 || month < 1 || month > 12) return null;
  if (day < 1 || day > 31) return null;
  final date = DateTime(year, month, day);
  // DateTime 会把 2 月 30 日滚到 3 月，滚了就是假日期。
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }
  return date;
}

/// 附属表 expires_at 原文 → 日期。认 `YYYY-MM-DD` 开头文本
/// （可带时分秒尾巴）与纯数字时间戳（秒/毫秒）。
DateTime? parseExpiryMetaValue(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final match = _datePattern.firstMatch(text);
  if (match != null) {
    return _validDate(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
    );
  }
  return _timestampToDate(text);
}

/// 纯数字时间戳 → 日期：≥1e12 按毫秒、≥1e9 按秒；范围外
/// （太小像序号、太大像乱码）不认，免得把普通参数误判到期。
DateTime? _timestampToDate(String raw) {
  final value = int.tryParse(raw.trim());
  if (value == null) return null;
  final int millis;
  if (value >= 1000000000000 && value < 4102444800000) {
    millis = value; // 毫秒：2001-09 ~ 2100-01
  } else if (value >= 1000000000 && value < 4102444800) {
    millis = value * 1000; // 秒：2001-09 ~ 2100-01
  } else {
    return null;
  }
  final dt = DateTime.fromMillisecondsSinceEpoch(millis);
  return DateTime(dt.year, dt.month, dt.day);
}

/// play_url 的 `e=` 查询参数 → 到期日。只认查询串里的 e，
/// 路径段不算；解析失败回 null。
DateTime? parseExpiryFromUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  final e = uri.queryParameters['e'];
  if (e == null || e.isEmpty) return null;
  return _timestampToDate(e);
}

/// play_from 文案 → 到期日：「…2028-12-17到期」。
DateTime? parseExpiryFromSource(String source) {
  final match = _sourceExpiryPattern.firstMatch(source);
  if (match == null) return null;
  return _validDate(
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  );
}

/// 单条线路判定：meta 优先，其次 URL e 参数，再次文案。
/// play_from 标「无时效」且三路无到期日 → noExpiry。
PlayUrlExpiry playUrlExpiryOf({
  required String url,
  required String source,
  String metaExpiresAt = '',
}) {
  final expiresAt =
      parseExpiryMetaValue(metaExpiresAt) ??
      parseExpiryFromUrl(url) ??
      parseExpiryFromSource(source);
  return PlayUrlExpiry(
    expiresAt: expiresAt,
    noExpiry: expiresAt == null && source.contains('无时效'),
  );
}

/// 详情页一行提示的汇总结果；null = 不显示这一行。
class PlayExpirySummary {
  const PlayExpirySummary({
    required this.nearestExpiry,
    required this.hasNoExpiryLine,
    required this.expired,
    required this.expiringSoon,
    required this.expiredCount,
    required this.text,
  });

  /// 有时效线路里最近的到期日。
  final DateTime nearestExpiry;

  /// 另有明确无时效的线路共存。
  final bool hasNoExpiryLine;

  /// 最近到期日已过（按日期比，今天到期不算过期）。
  final bool expired;

  /// 30 天内到期（含今天），显示变色提醒。
  final bool expiringSoon;

  /// 已过期线路条数（详情页删除过期入口显隐/确认文案用）。
  final int expiredCount;

  /// 上屏文案，如「本地链接 2028-12-17 到期 · 另有无时效线路」。
  final String text;
}

String _fmtDate(DateTime date) =>
    '${date.year}-${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

/// 多线路汇总：没有任何有时效线路回 null（不占位）；
/// 有则取最近到期日，无时效线路共存时文案带尾巴。
PlayExpirySummary? summarizePlayExpiry(
  List<PlayUrlExpiry> lines, {
  DateTime? now,
}) {
  DateTime? nearest;
  var hasNoExpiry = false;
  for (final line in lines) {
    final at = line.expiresAt;
    if (at != null && (nearest == null || at.isBefore(nearest))) {
      nearest = at;
    }
    if (line.noExpiry) hasNoExpiry = true;
  }
  if (nearest == null) return null;
  final today = now ?? DateTime.now();
  final todayDate = DateTime(today.year, today.month, today.day);
  final expiredCount = lines
      .where(
        (line) =>
            line.expiresAt != null && line.expiresAt!.isBefore(todayDate),
      )
      .length;
  final daysLeft = nearest.difference(todayDate).inDays;
  final expired = daysLeft < 0;
  final soon = !expired && daysLeft <= 30;
  final tail = hasNoExpiry ? ' · 另有无时效线路' : '';
  final text = expired
      ? '本地链接 ${_fmtDate(nearest)} 已过期$tail'
      : '本地链接 ${_fmtDate(nearest)} 到期$tail';
  return PlayExpirySummary(
    nearestExpiry: nearest,
    hasNoExpiryLine: hasNoExpiry,
    expired: expired,
    expiringSoon: soon,
    expiredCount: expiredCount,
    text: text,
  );
}

/// 一条待判定线路的原始三元组（删除过期链接的纯判定输入）。
class PlayLineExpiryInput {
  const PlayLineExpiryInput({
    required this.url,
    this.source = '',
    this.metaExpiresAt = '',
  });

  final String url;
  final String source;
  final String metaExpiresAt;
}

/// 是否已过期：到期日严格早于今天才算（今天到期不删，
/// 30 天内将到期只提醒不删；无时效/无标记永不算过期）。
bool isPlayUrlExpired(PlayUrlExpiry expiry, {DateTime? now}) {
  final at = expiry.expiresAt;
  if (at == null) return false;
  final today = now ?? DateTime.now();
  return at.isBefore(DateTime(today.year, today.month, today.day));
}

/// 挑出已过期线路的下标（删除口径唯一出处：详情页单部
/// 删除与库管理页全库清理共用，不许各写一份判定）。
List<int> expiredPlayLineIndexes(
  List<PlayLineExpiryInput> lines, {
  DateTime? now,
}) {
  final indexes = <int>[];
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final expiry = playUrlExpiryOf(
      url: line.url,
      source: line.source,
      metaExpiresAt: line.metaExpiresAt,
    );
    if (isPlayUrlExpired(expiry, now: now)) indexes.add(i);
  }
  return indexes;
}
