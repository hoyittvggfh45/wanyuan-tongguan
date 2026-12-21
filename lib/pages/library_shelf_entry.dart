part of 'library_page.dart';

/// 书架的真实内容分区。分区由「条目本身是什么」决定，不看它当年是以
/// 什么身份被收藏进来的——旧版本存下来的条目经常只留下半截字段
/// （`source` 丢了、`kind` 记成 book），照 kind 分就会出现「视频躺在小说
/// 里，点开去请求书城接口，报该说不存在」。
/// music 只作存量音乐收藏的隐藏桶（2026-12-17 音乐全删，无 tab 展示）。
enum ShelfSection { novel, comic, audio, music, drama, film }

/// 站内条目（`engine:<站>:<书>`）里的站 id；不是站内条目返回 null。
String? _shelfEngineSiteId(MediaItem item) {
  // 站 id 带冒号（jar:zakatv:go_tingshu）不许按首个冒号截断成 'jar'，
  // 老坏记录 id 还带 audio: 作用域前缀——统一走 engineItemRef 解析，
  // 分区与点开用同一份判据（2026-12-16 飞卢听书实报）。
  return engineItemRef(item)?.siteId;
}

/// 是否演员库收藏：新条目带 `actress:` 前缀；旧条目只剩 `code:<番号>` /
/// `local:<vodId>` 这种 id。
///
/// 这里不复用 `kind`：更早的版本写收藏时 kind 记过 book/audio，一靠 kind
/// 判断，那些条目就会被当成书打开（用户实报「点开去请求书城、说书不存在」）。
/// `code:` / `local:` 这两个前缀全工程只有演员库作品页在写，认前缀是安全的；
/// 本地导入书的 `local:book…` 单独排除。
bool isActressShelfItem(MediaItem item) {
  final source = item.source.trim();
  final id = item.id.trim();
  if (source.startsWith('actress:') || id.startsWith('actress:')) return true;
  if (id.startsWith('code:')) return true;
  if (id.startsWith('local:')) return !id.startsWith('local:book');
  return false;
}

/// 网盘条目：来源是 `cloud:<网盘>`，或 id 是 `<网盘>:<文件id>`
/// （网盘引擎 dramaId 的形状，老收藏 source 被旧版丢掉时靠 id 认）。
/// 网盘视频归影视区，不进短剧区。
bool _isCloudShelfItem(MediaItem item) {
  if (item.source.trim().startsWith('cloud:')) return true;
  final id = item.id.trim();
  for (final provider in const [
    'pan115',
    'quark',
    'baidu',
    'aliyun',
    'yun139',
    'pikpak',
    'guangya',
    'telegram',
  ]) {
    if (id.startsWith('$provider:')) return true;
  }
  return false;
}

/// 书架分区判定（书架分 tab、点开走哪条详情链都用它）。
///
/// 判据优先级（2026-12-12 修：kind 不能抢在来源身份前面——影视站 /
/// 网盘收藏与观看历史当年都记 kind=video，kind 先行会把影视作品全
/// 扫进短剧区，用户实报短剧 tab 混着小说与 AV 作品）：
/// 1. 演员库收藏 / 网盘条目 / film kind → 影视；
/// 2. 站内条目 → 以来源站登记的内容分型为准（老版本 kind 可能记错）；
///    视频站再按短剧站判据分短剧 / 影视，站已注销时按站 id 集判；
/// 3. badge 明说「短剧 / 漫剧」→ 短剧；旧演员库条目 → 影视；
/// 4. 其余按 kind（番茄原生短剧 / 漫剧是 video / manju），音频再靠
///    来源站分型分一刀听书 / 音乐。
///
/// 分区是读时现算的：老收藏不用迁移，打开书架即按真实类型归位。
ShelfSection shelfSectionOf(MediaItem item) {
  final kind = item.kind.trim();
  final id = item.id.trim();
  if (isActressShelfItem(item)) return ShelfSection.film;
  if (_isCloudShelfItem(item)) return ShelfSection.film;
  if (kind == 'film') return ShelfSection.film;
  final siteId = _shelfEngineSiteId(item);
  if (siteId != null && siteId != 'cloud') {
    final entry = SourceRegistry.instance.customById(siteId);
    switch (entry?.contentType) {
      case ContentType.video:
        return isShortDramaSite(adultSiteIdForUnifiedId(siteId), entry!.name)
            ? ShelfSection.drama
            : ShelfSection.film;
      case ContentType.mixed:
        // 综合站什么都有：视频条目按短剧站判据分，书 / 漫画 / 音频
        // 条目落回 kind 判，不整站扫进影视。
        if (kind == 'video' || kind == 'manju') {
          return isShortDramaSite(adultSiteIdForUnifiedId(siteId), entry!.name)
              ? ShelfSection.drama
              : ShelfSection.film;
        }
      case ContentType.comic:
        return ShelfSection.comic;
      case ContentType.audio:
        return ShelfSection.audio;
      case ContentType.music:
        return ShelfSection.music;
      case ContentType.novel:
        return ShelfSection.novel;
      case null:
        // 来源站已注销 / 未登记：视频 kind 的站内条目默认影视，
        // 短剧站 id 集里的才归短剧；书 / 漫画 / 音频 kind 落回 kind 判。
        if (kind == 'video' || kind == 'manju') {
          return isShortDramaSite(adultSiteIdForUnifiedId(siteId), '')
              ? ShelfSection.drama
              : ShelfSection.film;
        }
    }
  }
  final badge = item.badge.trim();
  if (badge == '短剧' || badge == '漫剧') return ShelfSection.drama;
  if (badge == '演员库' && (id.startsWith('code:') || id.startsWith('local:'))) {
    return ShelfSection.film;
  }
  if (kind == 'video' || kind == 'manju') return ShelfSection.drama;
  if (kind == 'manga') return ShelfSection.comic;
  if (kind == 'audio') {
    return _isMusicItem(item) ? ShelfSection.music : ShelfSection.audio;
  }
  return ShelfSection.novel;
}

/// 影视条目的来源分组名：演员库 / 来源站名 / 「其他站点」。
String shelfFilmSourceOf(MediaItem item) {
  if (isActressShelfItem(item)) return '演员库';
  final siteId = _shelfEngineSiteId(item);
  if (siteId != null) {
    final name = SourceRegistry.instance.customById(siteId)?.name ?? '';
    if (name.trim().isNotEmpty) return name.trim();
  }
  if (item.badge.trim().isNotEmpty) return item.badge.trim();
  return '其他站点';
}

/// 书架三 tab（小说 / 漫画 / 听书）行共用的展示模型与历史字段读取。
/// 原来写在 `library_page.dart` 里；属于页面的数据整理职责，拆出来给
/// 状态类与各版式共用。
class _ShelfEntry {
  final MediaItem item;

  /// Stable identity of the row: `kind:contentId`, i.e. the same key the shelf
  /// box and the history dedupe use.
  final String selectionKey;

  /// Last read time in milliseconds; null when the work has no history yet.
  final int? readTime;

  /// 加入书架时间，仅书架条目有值。
  final int addedAt;
  final double? progress;
  final int? episode;
  final int? percent;
  final bool finished;
  final bool isPdf;

  /// 目录总章数。旧历史没有这个字段（null），书架回退到百分比显示。
  final int? chapterCount;
  final int? latestChapterCount;
  final int? fallbackEpCount;
  final bool importedResume;

  const _ShelfEntry({
    required this.item,
    required this.selectionKey,
    required this.addedAt,
    this.readTime,
    this.progress,
    this.episode,
    this.percent,
    this.finished = false,
    this.isPdf = false,
    this.chapterCount,
    this.latestChapterCount,
    this.fallbackEpCount,
    this.importedResume = false,
  });

  factory _ShelfEntry.fromRecord(
    ShelfRecord record,
    Map<String, dynamic>? history, {
    int? latestChapterCount,
  }) {
    final chapterCount = _chapterCountOf(history);
    final knownTotal = _preferredTotal(chapterCount, latestChapterCount);
    // 五频道统一口径（上游 a259a56）：video/manju/audio 的 history
    // progress 是单集内比例，不能直接当全剧百分比。
    final snapshot = computeReadingProgress(
      kind: record.item.kind,
      history: history,
      totalUnits: knownTotal,
      fallbackEpTotal: parseTotalUnitCount(record.item.ep),
    );
    return _ShelfEntry(
      item: record.item,
      selectionKey:
          '${record.item.kind}:${record.item.seriesId ?? record.item.id}',
      addedAt: record.addedAt.millisecondsSinceEpoch,
      readTime: _timeOf(history),
      progress: snapshot.wholeFraction != null && snapshot.wholeFraction! > 0
          ? snapshot.wholeFraction
          : null,
      episode: snapshot.episode,
      percent: snapshot.percent,
      finished: snapshot.finished,
      isPdf: snapshot.isPdf,
      chapterCount: chapterCount,
      latestChapterCount: latestChapterCount,
      fallbackEpCount: knownTotal == null ? snapshot.total : null,
      importedResume:
          record.item.kind == 'book' &&
          history?['fanqieImported'] == true &&
          history?['chapterId'] != null,
    );
  }

  String get _unit => progressUnitFor(item.kind, isPdf: isPdf);

  /// 新增章节优先显示「更新」，其余情况显示真实进度。
  ///
  /// 读完时不再显示 100%，让「已读完」只由 [readingText] 表达一次。
  String? get badgeText {
    if (_hasUpdate) return '更新';
    if (finished) return null;
    final total = _totalChapterCount;
    final chapter = episode;
    // 有总章数时用章序号，读者能看出「还剩多少章」。
    if (total != null && chapter != null && chapter >= 0) {
      return '${(chapter + 1).clamp(1, total)}/$total';
    }
    final pct = percent;
    if (pct == null || pct <= 0) return null;
    return '$pct%';
  }

  /// 宫格副信息 / 列表进度行。
  ///
  /// 有总章数时对齐官方：“第12章 · 共84章”，读完则是“共84章·已读完”
  /// （strings `bm6`）。旧历史没有总章数，回退到原来的百分比。
  String? get readingText {
    final total = _totalChapterCount;
    final chapter = episode;
    final unit = _unit;
    if (total != null && chapter != null && chapter >= 0) {
      if (finished) return '共$total$unit·${finishedLabelFor(item.kind)}';
      return '${_hasUpdate ? '更新 · ' : ''}第${(chapter + 1).clamp(1, total)}$unit · 共$total$unit';
    }
    final parts = <String>[];
    if (chapter != null && chapter >= 0) parts.add('第${chapter + 1}$unit');
    final pct = percent;
    if (pct != null && pct > 0) {
      parts.add('$pct%');
    }
    return parts.isEmpty ? null : parts.join(' · ');
  }

  bool get _hasUpdate =>
      chapterCount != null &&
      latestChapterCount != null &&
      latestChapterCount! > chapterCount!;

  int? get _totalChapterCount =>
      _preferredTotal(chapterCount, latestChapterCount) ?? fallbackEpCount;

  String? get metaText {
    if (item.author.trim().isNotEmpty) return item.author.trim();
    final relative = _relativeTime(readTime);
    if (relative != null) return relative;
    return bookshelfKindLabel(item.kind);
  }

  String? get infoText =>
      readingText ?? _relativeTime(readTime) ?? bookshelfKindLabel(item.kind);

  String? get subtitleText => item.author.trim().isEmpty
      ? bookshelfKindLabel(item.kind)
      : item.author.trim();
}

int? _preferredTotal(int? chapterCount, int? latestChapterCount) =>
    chapterCount != null &&
        (latestChapterCount == null || latestChapterCount < chapterCount)
    ? chapterCount
    : latestChapterCount;

/// 目录总章数，用于区分「读到末尾」与「全书读完」（issue #110）。
int? _chapterCountOf(Map<String, dynamic>? history) {
  final value = history?['chapterCount'];
  return value is num && value > 0 ? value.toInt() : null;
}

int? _timeOf(Map<String, dynamic>? history) {
  final value = history?['time'];
  return value is num && value > 0 ? value.toInt() : null;
}

String? _relativeTime(int? time) {
  if (time == null) return null;
  final date = DateTime.fromMillisecondsSinceEpoch(time);
  final difference = DateTime.now().difference(date);
  if (difference.isNegative || difference.inMinutes < 1) return '刚刚';
  if (difference.inHours < 1) return '${difference.inMinutes}分钟前';
  if (difference.inDays < 1) return '${difference.inHours}小时前';
  if (difference.inDays < 7) return '${difference.inDays}天前';
  return '${date.month}月${date.day}日';
}

/// 书架分区 → 点开后该进哪个形态。
///
/// 这是「书架里的小说 / 漫画 / 听书点开要能看能听」的那一道判据：分区是
/// 用户在书架 tab 上亲手选的，比站点第一条集数的地址形态可靠得多。影视
/// 分区返回 null，仍按站方真实地址形态决定（视频 / 阅读 / 听书都可能）。
PlayUrlKind? shelfOpenKindOf(ShelfSection section) => switch (section) {
  ShelfSection.novel => PlayUrlKind.novel,
  ShelfSection.comic => PlayUrlKind.pics,
  ShelfSection.audio || ShelfSection.music => PlayUrlKind.audio,
  ShelfSection.drama || ShelfSection.film => null,
};
