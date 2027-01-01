/// 网盘媒体库海报墙（呈现层）：把刮削缓存里的成果本身组
/// 成媒体库式界面——hero 大图轮播＋按归档分类分组的海报
/// 横滑＋「最近更新」＋未识别兜底组。数据只读刮削缓存
/// （[PanScrapeCache.allRecords]），不触发任何刮削/移动，
/// 队列、缓存写逻辑、广告处置、网盘接口一律不在本文件。
///
/// 分组口径与页面文件夹视图同一套：分类判定复用
/// [panClassify]（12 类定稿），识别结果由记录的稳定钥
/// 匙（identityKey）＋meta 重建（film 型把年份/季号从钥
/// 匙拆回，电视剧判定不丢）；记录另存原始文件名
/// （fileName），只供点卡直达种条目，不参与分类判定。
library;

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../models/media_item.dart';
import '../widgets/cover_preview.dart';
import '../widgets/home/home_media_card.dart';
import '../widgets/home/home_shelf.dart';
import 'cloud_drive_types.dart';
import 'cloud_filename.dart';
import 'pan_scrape_ad_disposal.dart' show panAdCollectionLabel;
import 'pan_scrape_archive.dart';
import 'pan_scrape_cache.dart';
import 'pan_scrape_identify.dart';
import 'pan_scrape_models.dart';

/// 正记录但分类判不出的组 id（与负记录的「未识别」分开：
/// 这组是刮到了、只是归不进 12 类）。
/// 刮削进行中海报墙节流重组判定（纯函数）：已刮数较上
/// 次组墙多 ≥10 条，或距上次组墙 ≥10 秒且有新成果，就
/// 该重组——整轮刮一小时只等转闲才组墙，推荐段会整轮
/// 只有旧成果。转闲重组由页面另行保证，不走这里。
bool panWallRefreshDue({
  required int scrapeDone,
  required int lastWallScrapeDone,
  required DateTime? lastWallAt,
  required DateTime now,
}) {
  if (scrapeDone - lastWallScrapeDone >= 10) return true;
  if (scrapeDone == lastWallScrapeDone) return false;
  if (lastWallAt == null) return true;
  return now.difference(lastWallAt) >= const Duration(seconds: 10);
}

const panMediaWallOtherGroupId = '__other';
const panMediaWallOtherGroupLabel = '其他';

/// 海报墙一条（刮削成果的呈现模型）。
class PanMediaWallEntry {
  const PanMediaWallEntry({
    required this.itemKey,
    required this.providerId,
    required this.itemId,
    required this.identityKey,
    required this.categoryId,
    required this.title,
    required this.cover,
    required this.backdrop,
    required this.rating,
    required this.year,
    required this.atMs,
    required this.scraped,
    required this.isFolder,
    this.meta,
    this.fileName = '',
    this.folderPath = '',
  });

  /// 缓存条目键（网盘id|条目id），强刮与处置匹配认它。
  final String itemKey;
  final String providerId;

  /// 条目 id（与文件夹视图 DramaSiteItem.id 同形）。
  final String itemId;
  final String identityKey;

  /// 归档分类 id（panClassify 口径）；负记录为 unidentified。
  final String categoryId;

  /// 卡面标题：刮到的真标题优先，没刮到/没标题回落识别
  /// 钥匙里的番号/cid/片名键（原文件名不在缓存里，这是
  /// 兜底组能给出的最真标签，绝不编造）。
  final String title;

  /// 卡面图（竖海报优先，与页面展示副本同一口径）。
  final String cover;

  /// hero 背图（横封面优先）。
  final String backdrop;

  /// 评分原文（meta 真值）；空＝无评分，hero 不显角标。
  final String rating;

  /// 年份（发行日/年份字段前 4 位数字）；无则空、行内不显。
  final String year;

  /// 落缓存时间（排序键：最近更新/hero 都按它倒序）。
  final int atMs;

  /// 是否有刮削成果（负缓存为 false，进未识别兜底组）。
  final bool scraped;

  final bool isFolder;
  final PanScrapedMeta? meta;

  /// 原始文件名（刮削记录带出）：点卡直达时给引擎种条目
  /// 用；老记录为空串，点卡时如实提示、不硬跳。
  final String fileName;

  /// 条目所在文件夹全路径（刮削记录带出，段以 / 连）：
  /// 女优作品关联靠它认「按女优分文件夹」的存量——meta
  /// 没填女优的番号条目，父夹名是她就挂到她名下
  /// （2026-12-14，见 pan_actress_works）。老记录为空串。
  final String folderPath;
}

/// 一组横滑（分类组）。
class PanMediaWallGroup {
  const PanMediaWallGroup({
    required this.id,
    required this.label,
    required this.entries,
  });

  final String id;
  final String label;
  final List<PanMediaWallEntry> entries;
}

/// 继续观看一条（来自既有播放历史：看过、没看完的网盘
/// 条目，点开走既有打开链、播放器按历史自动续播）。
class PanContinueWatchingEntry {
  const PanContinueWatchingEntry({
    required this.itemKey,
    required this.providerId,
    required this.itemId,
    required this.title,
    required this.cover,
    required this.episodeIndex,
    required this.positionSec,
    required this.durationSec,
    required this.timeMs,
    this.fileName = '',
  });

  final String itemKey;
  final String providerId;

  /// 条目 id（与播放历史里的 id 同形：cloud:<网盘>:<文件>）。
  final String itemId;
  final String title;
  final String cover;

  /// 集下标（历史里的 episode）；单片/未知为 null。
  final int? episodeIndex;
  final double positionSec;
  final double durationSec;
  final int timeMs;

  /// 原始文件名（从刮削记录借；借不到为空串，点卡口径
  /// 与墙条目一致：没文件名不直达、留在墙面给原因）。
  final String fileName;

  double get progress =>
      durationSec > 0 ? (positionSec / durationSec).clamp(0, 1) : 0;
}

/// 组墙结果。
class PanMediaWallData {
  const PanMediaWallData({
    required this.hero,
    required this.recent,
    required this.groups,
    required this.unidentified,
    required this.ads,
    required this.scrapedCount,
    this.continueWatching = const [],
  });

  final List<PanMediaWallEntry> hero;

  /// 继续观看（hero 之后、最近加入之前，Yumilo 三段式）。
  final List<PanContinueWatchingEntry> continueWatching;
  final List<PanMediaWallEntry> recent;
  final List<PanMediaWallGroup> groups;

  /// 负缓存兜底组（刮过没刮到的文件名卡）。
  final List<PanMediaWallEntry> unidentified;

  /// 广告处置虚拟集中在缓存里的对应记录（单独成组，其
  /// 余组不露，与文件夹视图的虚拟集中同一份数据）。
  final List<PanMediaWallEntry> ads;

  /// 去重后的刮削成果条数。
  final int scrapedCount;

  bool get isEmpty =>
      hero.isEmpty &&
      continueWatching.isEmpty &&
      recent.isEmpty &&
      groups.isEmpty &&
      unidentified.isEmpty &&
      ads.isEmpty;

  /// 换上继续观看段（组墙纯函数只管缓存，历史段由页面
  /// 读完历史后补入，保持两边数据源分开）。
  PanMediaWallData withContinueWatching(
    List<PanContinueWatchingEntry> entries,
  ) => PanMediaWallData(
    hero: hero,
    continueWatching: entries,
    recent: recent,
    groups: groups,
    unidentified: unidentified,
    ads: ads,
    scrapedCount: scrapedCount,
  );
}

/// 继续观看组装（纯函数）：播放历史快照 → 网盘条目段。
///
/// - 只认网盘条目 id 形的记录：现行形 `<网盘id>:<文件id>`
///   （网盘引擎 dramaId，播放历史落的就是条目 id 本形），
///   兼容旧形 `cloud:<网盘id>:<文件id>`；网盘须在
///   [providerScope] 内。此前只认旧形，真实历史一条都对
///   不上，继续观看段永远是空的（12.92 记忆核查定根）；
/// - 没看完才进：位置 ≥5 秒（开头不算看过）、剩余 >5 秒
///   （与全仓「看完」现行口径一致：剩 ≤5 秒判看完）、总
///   长未知（duration ≤0）不进（进度条无从画）；
/// - 按历史时间倒序，[limit] 截断；同 id 只留一条（快照
///   本按 id 唯一，此为防御）；
/// - 历史自带标题/封面缺时，从刮削成果按条目键借（同一
///   条目刮到过就用刮到的真标题/封面）。
List<PanContinueWatchingEntry> buildPanContinueWatching({
  required List<Map<String, dynamic>> history,
  required Set<String> providerScope,
  Map<String, PanMediaWallEntry> scrapedByItemKey = const {},
  int limit = 10,
}) {
  final seen = <String>{};
  final entries = <PanContinueWatchingEntry>[];
  for (final record in history) {
    final rawId = record['id'];
    if (rawId is! String) continue;
    // 归一到 dramaId 形 `<网盘id>:<文件id>`，与墙条目 itemId、
    // 刮削条目键同形，借标题/封面/文件名才对得上。
    final id = rawId.startsWith('cloud:') ? rawId.substring(6) : rawId;
    final split = id.indexOf(':');
    if (split <= 0 || split == id.length - 1) continue;
    final providerId = id.substring(0, split);
    if (!providerScope.contains(providerId)) continue;
    final position = (record['position'] as num?)?.toDouble() ?? 0;
    final duration = (record['duration'] as num?)?.toDouble() ?? 0;
    if (duration <= 0 || position < 5 || duration - position <= 5) continue;
    if (!seen.add(id)) continue;
    final itemKey = '$providerId|$id';
    final scraped = scrapedByItemKey[itemKey];
    final title = (record['title'] as String?) ?? '';
    final cover = (record['cover'] as String?) ?? '';
    final episode = record['episode'];
    entries.add(
      PanContinueWatchingEntry(
        itemKey: itemKey,
        providerId: providerId,
        itemId: id,
        title: title.isNotEmpty ? title : (scraped?.title ?? id),
        cover: cover.isNotEmpty ? cover : (scraped?.cover ?? ''),
        episodeIndex: episode is num ? episode.toInt() : null,
        positionSec: position,
        durationSec: duration,
        timeMs: (record['time'] as num?)?.toInt() ?? 0,
        fileName: scraped?.fileName ?? '',
      ),
    );
  }
  entries.sort((a, b) {
    final byTime = b.timeMs.compareTo(a.timeMs);
    return byTime != 0 ? byTime : a.itemKey.compareTo(b.itemKey);
  });
  return entries.take(limit).toList();
}

/// 由稳定钥匙重建识别结果（喂 [panClassify] 与强刮用）：
/// 番号/cid 钥匙把钥匙本体喂回 [panIdentify]（同一套识
/// 别规则，不另写第二份）；film 钥匙拆出归一键/年份/季
/// 号重建 [ParsedCloudFileName]，保住电视剧判定。
PanScrapeIdentity panIdentityFromStableKey(
  String identityKey, {
  PanScrapedMeta? meta,
}) {
  if (identityKey.startsWith('code:')) {
    final body = identityKey.substring(5);
    final at = body.lastIndexOf('@');
    if (at > 0) {
      // 日期番号厂商钥匙（12.92）：code:092926-001@carib
      return PanScrapeIdentity(
        kind: PanScrapeKind.uncensored,
        rawName: meta?.title ?? body.substring(0, at),
        code: body.substring(0, at),
        studio: body.substring(at + 1),
      );
    }
    return panIdentify(body);
  }
  if (identityKey.startsWith('cid:')) {
    // cid 钥匙本身已把分型钉死：直接构造，不再喂回识别
    // 器——裸 cid 串（如 ssni00321）会被番号提取器抢先认
    // 成番号，分型就串了。
    final cid = identityKey.substring(4);
    return PanScrapeIdentity(
      kind: PanScrapeKind.cid,
      rawName: meta?.title ?? '',
      cid: cid,
    );
  }
  if (identityKey.startsWith('film:')) {
    final parts = identityKey.substring(5).split('|');
    final name = parts.first;
    final year = parts.length > 1 && parts[1].isNotEmpty ? parts[1] : null;
    final season = parts.length > 2 ? int.tryParse(parts[2]) : null;
    final episode = parts.length > 3 ? int.tryParse(parts[3]) : null;
    final title = meta?.title ?? '';
    return PanScrapeIdentity(
      kind: PanScrapeKind.film,
      rawName: title.isNotEmpty ? title : name,
      parsed: ParsedCloudFileName(
        seriesTitle: name,
        normalizedKey: name,
        searchTitle: name,
        year: year,
        season: season,
        episode: episode,
      ),
    );
  }
  return panIdentify(meta?.title ?? '');
}

/// 兜底标签：识别钥匙里能给出的最真名字（番号/cid 原样、
/// film 取片名键）；都没有回「未识别条目」。
String panWallFallbackTitle(String identityKey) {
  if (identityKey.startsWith('code:')) {
    final value = identityKey.substring(5);
    if (value.isNotEmpty) return value;
  }
  if (identityKey.startsWith('cid:')) {
    final value = identityKey.substring(4);
    if (value.isNotEmpty) return value;
  }
  if (identityKey.startsWith('film:')) {
    final name = identityKey.substring(5).split('|').first;
    if (name.isNotEmpty) return name;
  }
  return '未识别条目';
}

String _yearOf(PanScrapedMeta meta) {
  final date = meta.releaseDate;
  if (date.length < 4) return '';
  final head = date.substring(0, 4);
  return int.tryParse(head) != null ? head : '';
}

/// 同一识别钥匙撞上时后一条是否顶掉前一条（去重档）。
///
/// 默认按时间新者胜；但视频文件优先于已知非视频文件
/// （字幕/音频/图片/广告类扩展名——有扩展名且按扩展名
/// 不是视频）：否则新刮到的字幕会把正片记录顶掉，墙里
/// 只剩其他组、正片反而消失。文件夹与裸名文件（无扩展名）
/// 不参与这一档，仍按时间新者胜。
bool _wallRecordOutranks(PanScrapeCacheRecord next, PanScrapeCacheRecord prev) {
  final nextVideo = kindFromExtension(next.fileName) == CloudFileKind.video;
  final prevVideo = kindFromExtension(prev.fileName) == CloudFileKind.video;
  final nextNonVideoFile =
      fileExtension(next.fileName).isNotEmpty && !nextVideo;
  final prevNonVideoFile =
      fileExtension(prev.fileName).isNotEmpty && !prevVideo;
  // 确定性广告记录（关键词/品牌域名/小 mp4/短 mp4）同钥匙撞上正片
  // 记录时不顶掉正片：广告只是同名/同码的另一份文件，正片优先
  // （2026-12-11 vip1129 报障补；小 mp4 带真番号时同理）。
  final nextAd = _isDeterministicAdRecord(next);
  final prevAd = _isDeterministicAdRecord(prev);
  if (nextAd && !prevAd) return false;
  if (prevAd && !nextAd) return true;
  if (nextVideo && prevNonVideoFile) return true;
  if (nextNonVideoFile && prevVideo) return false;
  return next.atMs >= prev.atMs;
}

/// 墙上确定性广告判定（与下面第一道门同一口径）：关键词、品牌
/// 域名、mp4 小于 80MB、mp4 时长 ≤30 秒，任一命中即广告。
bool _isDeterministicAdRecord(PanScrapeCacheRecord record) =>
    panNameHasAdKeyword(record.fileName) ||
    panNameHasAdBrandDomain(record.fileName) ||
    panNameIsAdDomainFile(record.fileName) ||
    panMp4IsSmallOrShortAd(
      name: record.fileName,
      sizeBytes: record.sizeBytes,
      durationSeconds: record.durationSeconds,
    );

/// 组墙（纯函数）：缓存记录 → 海报墙数据。
///
/// - [providerScope]：在范围内的网盘 id 集合（选中单盘＝
///   只它，全部网盘＝全部已登录盘）；范围外记录不进墙；
/// - [virtualDisposedKeys]：广告处置虚拟集中条目键——命
///   中的记录只进广告组，不进任何其他组；
/// - 其余记录按 identityKey 去重（同作品多文件只留落缓
///   存最新的一条，播放/强刮走那条；视频文件优先于同钥匙
///   的已知非视频文件），钥匙为空按条目键
///   各自成条；
/// - 正记录按 panClassify 分组（组序照 12 类定稿序），
///   判未识别的正记录落「其他」组；负记录进未识别组；
/// - 确定性广告（关键词/品牌域名/裸域名文件/mp4 小于 80MB/
///   mp4 时长 ≤30 秒）进广告组；同钥匙去重时广告记录不顶正片；
/// - 影视分组只收视频类：广告类扩展名（txt/html/apk/exe）
///   进广告组，音频/图片进其他组，字幕/压缩包等不可播的
///   已知非视频记录不挂卡；
/// - hero／最近更新按 atMs 倒序；组内同一口径倒序。
PanMediaWallData buildPanMediaWall({
  required Map<String, PanScrapeCacheRecord> records,
  required Set<String> providerScope,
  Set<String> virtualDisposedKeys = const {},
  bool preferVerticalPoster = true,
  int heroLimit = 8,
  int recentLimit = 12,
}) {
  PanMediaWallEntry toEntry(
    String itemKey,
    String providerId,
    String itemId,
    PanScrapeCacheRecord record,
    String categoryId,
  ) {
    final meta = record.meta;
    return PanMediaWallEntry(
      itemKey: itemKey,
      providerId: providerId,
      itemId: itemId,
      identityKey: record.identityKey,
      categoryId: categoryId,
      title: meta != null && meta.title.isNotEmpty
          ? meta.title
          : (record.fileName.isNotEmpty
                // 负记录的卡面标题取原始文件名——钥匙是折叠形
                // （actress:とに大木），直接当标题会把文件夹
                // 原名「トニー大木」写成折叠形（2026-12-11
                // 女优文件夹批）；老记录没文件名才落钥匙。
                ? record.fileName
                : panWallFallbackTitle(record.identityKey)),
      cover: meta?.displayCover(preferVertical: preferVerticalPoster) ?? '',
      backdrop: meta == null
          ? ''
          : (meta.cover.isNotEmpty ? meta.cover : meta.poster),
      rating: meta?.rating ?? '',
      year: meta == null ? '' : _yearOf(meta),
      atMs: record.atMs,
      scraped: meta != null,
      // 文件夹判定：新记录认 isFolder；老记录没存——文件名
      // 不是视频扩展名且无大小/时长的是刮削文件夹（夹内
      // mp4 才是正片），此前只认 folder: 前缀、刮削键永不
      // 带它，文件夹全被当文件种、详情无集不能播。
      isFolder:
          record.isFolder ||
          itemId.startsWith('folder:') ||
          (record.fileName.isNotEmpty &&
              kindFromExtension(record.fileName) != CloudFileKind.video &&
              record.sizeBytes == 0 &&
              record.durationSeconds == null),
      meta: meta,
      fileName: record.fileName,
      folderPath: record.folderPath,
    );
  }

  final ads = <PanMediaWallEntry>[];
  final deduped = <String, (String, PanScrapeCacheRecord)>{};
  // 键排序后处理：去重同分时结果稳定，不随 Map 迭代序漂。
  final itemKeys = records.keys.toList()..sort();
  for (final itemKey in itemKeys) {
    final record = records[itemKey]!;
    final split = itemKey.indexOf('|');
    if (split <= 0) continue;
    final providerId = itemKey.substring(0, split);
    if (!providerScope.contains(providerId)) continue;
    final itemId = itemKey.substring(split + 1);
    if (virtualDisposedKeys.contains(itemKey)) {
      ads.add(
        toEntry(
          itemKey,
          providerId,
          itemId,
          record,
          record.meta == null
              ? 'unidentified'
              : panClassify(
                  panIdentityFromStableKey(
                    record.identityKey,
                    meta: record.meta,
                  ),
                  record.meta,
                ),
        ),
      );
      continue;
    }
    final dedupeKey = record.identityKey.isNotEmpty
        ? 'id:${record.identityKey}'
        : 'item:$itemKey';
    final previous = deduped[dedupeKey];
    if (previous == null || _wallRecordOutranks(record, previous.$2)) {
      deduped[dedupeKey] = (itemKey, record);
    }
  }

  final positives = <PanMediaWallEntry>[];
  final negatives = <PanMediaWallEntry>[];
  for (final (itemKey, record) in deduped.values) {
    final split = itemKey.indexOf('|');
    final providerId = itemKey.substring(0, split);
    final itemId = itemKey.substring(split + 1);
    if (panNameHasAdKeyword(record.fileName) ||
        panNameHasAdBrandDomain(record.fileName) ||
        panNameIsAdDomainFile(record.fileName) ||
        panMp4IsSmallOrShortAd(
          name: record.fileName,
          sizeBytes: record.sizeBytes,
          durationSeconds: record.durationSeconds,
        )) {
      // 明确广告关键词（2026-12-11）或品牌域名（2026-12-11
      // vip1129 报障）或文件名本身就是广告域名（2026-12-11
      // xuu62.com.mp4 报障）或 mp4 小于 80MB / 时长 ≤30 秒
      // （2026-12-11 用户令，硬口径）：不进影视分组与未识别，
      // 进广告组（与虚拟处置同一落点，文件本身不动）。大小/
      // 时长未知（老记录、手动重刮没带）时不按大小/时长拦，
      // 只按文件名口径走。
      ads.add(
        toEntry(
          itemKey,
          providerId,
          itemId,
          record,
          record.meta == null
              ? 'unidentified'
              : panClassify(
                  panIdentityFromStableKey(
                    record.identityKey,
                    meta: record.meta,
                  ),
                  record.meta,
                ),
        ),
      );
      continue;
    }
    final ext = fileExtension(record.fileName);
    if (panAutoAdExtensions.contains(ext)) {
      // 广告类扩展名（2026-12-11：txt/html/apk/exe 刮出来基本是
      // 游戏推广广告）：不进影视分组与未识别，进广告组；不论有
      // 没有 meta——扩展名本身就是判定依据。文件本身不动。
      ads.add(
        toEntry(
          itemKey,
          providerId,
          itemId,
          record,
          record.meta == null
              ? 'unidentified'
              : panClassify(
                  panIdentityFromStableKey(
                    record.identityKey,
                    meta: record.meta,
                  ),
                  record.meta,
                ),
        ),
      );
      continue;
    }
    if (panIsKnownNonVideoFile(record.fileName)) {
      // 影视分组只收视频类（2026-12-11）：已知非视频类不是广
      // 告、也不是影片。音频/图片点开能播/能看，进其他组；
      // 字幕/压缩包/文档等点开没有 mp4 不能播（2026-12-16
      // 用户报网盘刮了没有 mp4 不能播放），存量记录不再挂卡
      // （文件本身不动，字幕照常按文件名配对挂播）。无扩展名
      // （文件夹、裸名文件）走原口径，不动。
      final kind = kindFromExtension(record.fileName);
      if (kind == CloudFileKind.audio || kind == CloudFileKind.image) {
        positives.add(
          toEntry(
            itemKey,
            providerId,
            itemId,
            record,
            panMediaWallOtherGroupId,
          ),
        );
      }
      continue;
    }
    if (record.meta == null) {
      negatives.add(
        toEntry(itemKey, providerId, itemId, record, 'unidentified'),
      );
      continue;
    }
    var categoryId = panClassify(
      panIdentityFromStableKey(record.identityKey, meta: record.meta),
      record.meta,
    );
    if (categoryId == 'unidentified') categoryId = panMediaWallOtherGroupId;
    positives.add(toEntry(itemKey, providerId, itemId, record, categoryId));
  }

  int byRecent(PanMediaWallEntry a, PanMediaWallEntry b) {
    final byTime = b.atMs.compareTo(a.atMs);
    return byTime != 0 ? byTime : a.itemKey.compareTo(b.itemKey);
  }

  positives.sort(byRecent);
  negatives.sort(byRecent);
  ads.sort(byRecent);

  bool isVideoEntry(PanMediaWallEntry e) =>
      e.fileName.isEmpty ||
      fileExtension(e.fileName).isEmpty ||
      kindFromExtension(e.fileName) == CloudFileKind.video;
  final hero = [
    for (final entry in positives)
      if (isVideoEntry(entry) &&
          (entry.backdrop.isNotEmpty || entry.cover.isNotEmpty))
        entry,
  ].take(heroLimit).toList();
  final recent = positives.where(isVideoEntry).take(recentLimit).toList();

  final groups = <PanMediaWallGroup>[];
  for (final category in panScrapeCategories) {
    if (category.id == 'unidentified') continue;
    final entries = [
      for (final entry in positives)
        if (entry.categoryId == category.id) entry,
    ];
    if (entries.isNotEmpty) {
      groups.add(
        PanMediaWallGroup(
          id: category.id,
          label: category.label,
          entries: entries,
        ),
      );
    }
  }
  final others = [
    for (final entry in positives)
      if (entry.categoryId == panMediaWallOtherGroupId) entry,
  ];
  if (others.isNotEmpty) {
    groups.add(
      PanMediaWallGroup(
        id: panMediaWallOtherGroupId,
        label: panMediaWallOtherGroupLabel,
        entries: others,
      ),
    );
  }

  return PanMediaWallData(
    hero: hero,
    recent: recent,
    groups: groups,
    unidentified: negatives,
    ads: ads,
    scrapedCount: positives.length,
  );
}

/// 墙内分类名（「其他」组走本组文案，其余走 12 类定稿名）。
String panWallCategoryLabel(String categoryId) =>
    categoryId == panMediaWallOtherGroupId
    ? panMediaWallOtherGroupLabel
    : panCategoryLabel(categoryId);

/// 卡下副题（与文件夹视图同一口径：年份 · 首位女优 · 评分）。
String? panWallSubtitle(PanMediaWallEntry entry) {
  final meta = entry.meta;
  if (meta == null) return null;
  final parts = <String>[
    if (entry.year.isNotEmpty) entry.year,
    if (meta.actresses.isNotEmpty) meta.actresses.first,
    if (meta.rating.isNotEmpty) '评分 ${meta.rating}',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

// ---------------------------------------------------------------------------
// 视图
// ---------------------------------------------------------------------------

typedef PanMediaWallTap = void Function(PanMediaWallEntry entry);
typedef PanContinueTap = void Function(PanContinueWatchingEntry entry);

/// 分类页签一条（2026-12-18 用户录屏令：115 刮削与多媒体
/// 同版式——顶部轮播、分类页签横排、下方分类标题＋双列
/// 网格）。页签只从真实刮削数据派生：推荐/中文字幕/最近
/// 入库/新作上市/各归档分类，数据里没有的页签不出现、
/// 不编造。
class PanMediaWallTab {
  const PanMediaWallTab({
    required this.id,
    required this.label,
    required this.entries,
  });

  final String id;
  final String label;
  final List<PanMediaWallEntry> entries;
}

/// 墙数据 → 分类页签（纯函数，可单测）。
///
/// - 推荐：最近入库打头、其余分类补齐去重（轮播同源）；
/// - 中文字幕：标题/文件名/标签真带中文字幕标记才进；
/// - 最近入库：刮削落缓存时间倒序（recent 原样）；
/// - 新作上市：发行日真值倒序，无发行日不进、无数据无页签；
/// - 其余照归档分类组序（有码/无码/FC2/国产成人/欧美/
///   素人/女优作品/电影…），未识别与广告组靠后。
List<PanMediaWallTab> panMediaWallTabs(PanMediaWallData data) {
  final all = <PanMediaWallEntry>[];
  final seen = <String>{};
  void addAll(Iterable<PanMediaWallEntry> entries) {
    for (final entry in entries) {
      if (seen.add(entry.itemKey)) all.add(entry);
    }
  }

  addAll(data.recent);
  for (final group in data.groups) {
    addAll(group.entries);
  }

  bool hasChineseSubtitle(PanMediaWallEntry entry) {
    final meta = entry.meta;
    final haystack = [
      entry.title,
      entry.fileName,
      if (meta != null) ...meta.tags,
      if (meta != null) meta.title,
    ].join(' ');
    return haystack.contains('中文字幕') ||
        haystack.contains('中文') ||
        haystack.toLowerCase().contains('chinese subtitle');
  }

  final chinese = all.where(hasChineseSubtitle).toList();
  final dated =
      all.where((e) => (e.meta?.releaseDate ?? '').trim().isNotEmpty).toList()
        ..sort((a, b) => b.meta!.releaseDate.compareTo(a.meta!.releaseDate));

  return [
    if (all.isNotEmpty)
      PanMediaWallTab(id: 'recommend', label: '推荐', entries: all),
    if (chinese.isNotEmpty)
      PanMediaWallTab(id: 'chinese_subtitle', label: '中文字幕', entries: chinese),
    if (data.recent.isNotEmpty)
      PanMediaWallTab(id: 'recent', label: '最近入库', entries: data.recent),
    if (dated.isNotEmpty)
      PanMediaWallTab(id: 'new_release', label: '新作上市', entries: dated),
    for (final group in data.groups)
      if (group.entries.isNotEmpty)
        PanMediaWallTab(
          id: 'group:${group.id}',
          label: group.label,
          entries: group.entries,
        ),
    if (data.unidentified.isNotEmpty)
      PanMediaWallTab(
        id: 'unidentified',
        label: '未识别',
        entries: data.unidentified,
      ),
    if (data.ads.isNotEmpty)
      PanMediaWallTab(
        id: 'ads',
        label: panAdCollectionLabel,
        entries: data.ads,
      ),
  ];
}

/// 分类版式首页（2026-12-18 用户录屏令，只借版式行为、
/// 名称内容用咱们自己的、原生实现）：顶部大图轮播自动
/// 预览播放＋标题时长 → 分类页签横排（推荐/中文字幕/
/// 最近入库/新作上市/有码/无码…只显真实数据有的）→
/// 分类标题＋双列封面卡网格。继续观看段保留在轮播下。
/// 站源选择入口在页签行右侧（页面传入回调才显）。
class PanMediaWallView extends StatefulWidget {
  const PanMediaWallView({
    super.key,
    required this.data,
    required this.onTapEntry,
    required this.onLongPressEntry,
    this.onTapContinue,
    this.providerNameOf,
    this.actressWorkCounts = const {},
    this.previewResolverFor,
    this.sourceLabel = '',
    this.onPickSource,
  });

  final PanMediaWallData data;
  final PanMediaWallTap onTapEntry;
  final PanMediaWallTap onLongPressEntry;

  /// 继续观看卡点击（缺省时该段只展示不可点，页面应传入）。
  final PanContinueTap? onTapContinue;

  /// 网盘 id → 显示名（多盘同墙时卡面标注来源盘用）。
  final String Function(String providerId)? providerNameOf;

  /// 女优本人卡 itemKey → 关联作品数（页面按
  /// panActressWorksIndex 算好传入）：头像卡副题显
  /// 「N 部作品」，不再是没数据的空卡（2026-12-14）。
  final Map<String, int> actressWorkCounts;

  /// 封面/轮播自动预览取流（页面注入：种条目后走统一
  /// 取流链；文件夹/缺文件名回 null 留封面）。全局并发
  /// 协调一次播 6 部口径不变。
  final CoverPreviewResolver? Function(PanMediaWallEntry entry)?
  previewResolverFor;

  /// 当前来源名（全部网盘/115网盘…）：站源按钮文案。
  final String sourceLabel;

  /// 点站源按钮打开来源选择弹窗（搜索＋类型筛选＋打勾）。
  final VoidCallback? onPickSource;

  @override
  State<PanMediaWallView> createState() => _PanMediaWallViewState();
}

class _PanMediaWallViewState extends State<PanMediaWallView> {
  /// 当前分类页签 id；数据变化后页签消失自动回落首个。
  String _selectedTabId = 'recommend';

  PanMediaWallData get data => widget.data;

  /// 墙里是否跨多个网盘（全部网盘聚合时卡面带来源标注）。
  bool get _multiProvider {
    final providers = <String>{
      for (final e in data.hero) e.providerId,
      for (final e in data.recent) e.providerId,
      for (final g in data.groups)
        for (final e in g.entries) e.providerId,
      for (final e in data.unidentified) e.providerId,
      for (final e in data.ads) e.providerId,
    };
    return providers.length > 1;
  }

  String? _subtitle(BuildContext context, PanMediaWallEntry entry) {
    final workCount = widget.actressWorkCounts[entry.itemKey];
    if (workCount != null) return '$workCount 部作品';
    final base = panWallSubtitle(entry);
    if (_multiProvider && widget.providerNameOf != null) {
      final name = widget.providerNameOf!(entry.providerId);
      return base == null ? name : '$name · $base';
    }
    return base;
  }

  @override
  Widget build(BuildContext context) {
    // 轮播：hero 为空时用最近刮到的正记录兜底进轮播，
    // 刮削库不因缺封面整页空白。
    final heroEntries = data.hero.isNotEmpty ? data.hero : data.recent;
    final tabs = panMediaWallTabs(data);
    final selected =
        tabs.where((t) => t.id == _selectedTabId).firstOrNull ??
        (tabs.isEmpty ? null : tabs.first);
    // 版式：轮播预览 → 继续观看 → 分类页签横排（右侧站源
    // 按钮）→ 分类标题＋双列封面卡网格。
    return SingleChildScrollView(
      key: const ValueKey('pan-media-wall'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (heroEntries.isNotEmpty)
            PanMediaHeroCarousel(
              entries: heroEntries,
              onTapEntry: widget.onTapEntry,
              previewResolverFor: widget.previewResolverFor,
            ),
          if (data.continueWatching.isNotEmpty) _continueSection(context),
          if (tabs.isNotEmpty) _categoryTabs(context, tabs, selected),
          if (selected != null) _categoryGrid(context, selected),
          const SizedBox(height: 12),
        ],
      ),
    );
  }

  /// 分类页签横排＋站源按钮：页签只显真实数据有的分类，
  /// 选中打亮；站源按钮显当前来源、点开选择弹窗。
  Widget _categoryTabs(
    BuildContext context,
    List<PanMediaWallTab> tabs,
    PanMediaWallTab? selected,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(homeGutter, 14, homeGutter, 2),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey('pan-media-wall-tabs'),
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final tab in tabs)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: ValueKey('pan-media-wall-tab-${tab.id}'),
                        label: Text(tab.label),
                        selected: tab.id == selected?.id,
                        onSelected: (_) =>
                            setState(() => _selectedTabId = tab.id),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (widget.onPickSource != null)
            TextButton.icon(
              key: const ValueKey('pan-media-wall-source'),
              onPressed: widget.onPickSource,
              icon: const Icon(Icons.swap_horiz, size: 18),
              label: Text(
                widget.sourceLabel.isEmpty ? '站源' : widget.sourceLabel,
                style: TextStyle(color: colors.primary),
              ),
            ),
        ],
      ),
    );
  }

  /// 分类标题＋数量＋双列封面卡网格（录屏版式）。
  Widget _categoryGrid(BuildContext context, PanMediaWallTab tab) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(homeGutter, 12, homeGutter, 8),
          child: Row(
            children: [
              Text(
                tab.label,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${tab.entries.length}',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        LayoutBuilder(
          builder: (context, constraints) {
            const columns = 2;
            final gridCardWidth =
                (constraints.maxWidth -
                    homeGutter * 2 -
                    (columns - 1) * homeGridGap) /
                columns;
            return Padding(
              key: ValueKey('pan-media-wall-grid-${tab.label}'),
              padding: const EdgeInsets.symmetric(horizontal: homeGutter),
              child: Wrap(
                spacing: homeGridGap,
                runSpacing: 20,
                children: [
                  for (final entry in tab.entries)
                    _entryCard(context, entry, gridCardWidth),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  /// 继续观看段：宽卡（封面＋标题＋集号＋进度条），点开
  /// 走既有打开链、播放器按历史续播。
  Widget _continueSection(BuildContext context) {
    final entries = data.continueWatching;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(homeGutter, 14, homeGutter, 6),
          child: Row(
            children: [
              const Text(
                '继续观看',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              Text(
                '${entries.length}',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 118,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: homeGutter),
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              return Padding(
                padding: EdgeInsets.only(
                  right: index == entries.length - 1 ? 0 : homeGridGap,
                ),
                child: _ContinueWatchingCard(
                  entry: entry,
                  onTap: widget.onTapContinue == null
                      ? null
                      : () => widget.onTapContinue!(entry),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _entryCard(
    BuildContext context,
    PanMediaWallEntry entry,
    double cardWidth,
  ) {
    // HomeMediaCard 的 coverWidth 只喂图缓存宽度、不约束
    // 自身宽，横滑行/网格里都必须外包定宽。
    return SizedBox(
      width: cardWidth,
      child: GestureDetector(
        key: ValueKey('pan-media-wall-wrap-${entry.itemKey}'),
        behavior: HitTestBehavior.deferToChild,
        onLongPress: () => widget.onLongPressEntry(entry),
        child: HomeMediaCard(
          key: ValueKey('pan-media-wall-card-${entry.itemKey}'),
          item: MediaItem(
            id: entry.itemId,
            title: entry.title,
            cover: entry.cover,
            author: '',
            badge: entry.isFolder ? '文件夹' : '',
            ep: _subtitle(context, entry) ?? '',
            kind: 'film',
          ),
          coverWidth: cardWidth,
          previewResolver: widget.previewResolverFor?.call(entry),
          previewId: 'pan-wall:${entry.itemKey}',
          onTap: () => widget.onTapEntry(entry),
        ),
      ),
    );
  }
}

String _clockText(double seconds) {
  final total = seconds.isFinite && seconds > 0 ? seconds.round() : 0;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

/// 继续观看宽卡：16:9 封面＋播放标、标题、集号/进度行、
/// 底部进度条。点开走页面既有打开链。
class _ContinueWatchingCard extends StatelessWidget {
  const _ContinueWatchingCard({required this.entry, required this.onTap});

  final PanContinueWatchingEntry entry;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    const width = 168.0;
    return SizedBox(
      width: width,
      child: GestureDetector(
        key: ValueKey('pan-media-continue-wrap-${entry.itemKey}'),
        behavior: HitTestBehavior.deferToChild,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: width,
                height: 76,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    StoryCover(
                      item: MediaItem(
                        id: entry.itemId,
                        title: entry.title,
                        cover: entry.cover,
                        author: '',
                        badge: '',
                        ep: '',
                        kind: 'film',
                      ),
                      cacheWidth: 336,
                    ),
                    const Center(
                      child: Icon(
                        Icons.play_circle_fill,
                        color: Colors.white70,
                        size: 30,
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: LinearProgressIndicator(
                        value: entry.progress,
                        minHeight: 3,
                        backgroundColor: Colors.black38,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 5),
            Text(
              entry.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
            ),
            Text(
              [
                if (entry.episodeIndex != null)
                  '第 ${entry.episodeIndex! + 1} 集',
                '看到 ${_clockText(entry.positionSec)} / ${_clockText(entry.durationSec)}',
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// hero 大图轮播：背图铺满＋底部渐变＋标题/评分/年份·分类
/// 行＋圆点；6 秒自动翻页，用户手滑后从当前页续计时。
/// 评分只在刮削真值非空时显角标，缺项整行可为空——不编造。
/// 缺横版背图时降级（Yumilo 参照凡人自补）：竖封面放大
/// 模糊垫底＋左下前景海报小卡，标题行右移让位。
class PanMediaHeroCarousel extends StatefulWidget {
  const PanMediaHeroCarousel({
    super.key,
    required this.entries,
    required this.onTapEntry,
    this.previewResolverFor,
  });

  final List<PanMediaWallEntry> entries;
  final PanMediaWallTap onTapEntry;

  /// 当前页自动预览播放取流（静音、全局并发协调）；
  /// 取不到留大图，不挡轮播与点击进详情。
  final CoverPreviewResolver? Function(PanMediaWallEntry entry)?
  previewResolverFor;

  @override
  State<PanMediaHeroCarousel> createState() => _PanMediaHeroCarouselState();
}

class _PanMediaHeroCarouselState extends State<PanMediaHeroCarousel> {
  final _controller = PageController();
  Timer? _timer;
  var _index = 0;

  @override
  void initState() {
    super.initState();
    _armTimer();
  }

  @override
  void didUpdateWidget(PanMediaHeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entries.length != widget.entries.length) {
      if (_index >= widget.entries.length) _index = 0;
      _armTimer();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _armTimer() {
    _timer?.cancel();
    if (widget.entries.length < 2) return;
    _timer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (!mounted || !_controller.hasClients) return;
      final next = (_index + 1) % widget.entries.length;
      _controller.animateToPage(
        next,
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeInOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    if (entries.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      key: const ValueKey('pan-media-hero'),
      height: 248,
      child: Stack(
        children: [
          PageView.builder(
            controller: _controller,
            itemCount: entries.length,
            onPageChanged: (index) {
              setState(() => _index = index);
              _armTimer();
            },
            itemBuilder: (context, index) {
              final entry = entries[index];
              final hasBackdrop = entry.backdrop.isNotEmpty;
              final blurredFallback = !hasBackdrop && entry.cover.isNotEmpty;
              Widget coverImage(String url, int cacheWidth) => StoryCover(
                item: MediaItem(
                  id: entry.itemId,
                  title: entry.title,
                  cover: url,
                  author: '',
                  badge: '',
                  ep: '',
                  kind: 'film',
                ),
                cacheWidth: cacheWidth,
              );
              return GestureDetector(
                key: ValueKey('pan-media-hero-page-${entry.itemKey}'),
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onTapEntry(entry),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (hasBackdrop)
                      coverImage(entry.backdrop, 1080)
                    else if (blurredFallback)
                      ImageFiltered(
                        imageFilter: ui.ImageFilter.blur(
                          sigmaX: 18,
                          sigmaY: 18,
                        ),
                        child: coverImage(entry.cover, 540),
                      )
                    else
                      coverImage('', 1080),
                    if (index == _index &&
                        widget.previewResolverFor?.call(entry) != null)
                      CoverPreviewLayer(
                        previewId: 'pan-hero:${entry.itemKey}',
                        resolve: widget.previewResolverFor!.call(entry)!,
                      ),
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Colors.black87],
                          stops: [0.45, 1],
                        ),
                      ),
                    ),
                    if (blurredFallback)
                      Positioned(
                        key: const ValueKey('pan-media-hero-poster'),
                        left: homeGutter,
                        bottom: 30,
                        width: 62,
                        child: AspectRatio(
                          aspectRatio: 5 / 7,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: coverImage(entry.cover, 186),
                          ),
                        ),
                      ),
                    Positioned(
                      left: blurredFallback ? homeGutter + 74 : homeGutter,
                      right: homeGutter,
                      bottom: 26,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            entry.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              if (entry.rating.isNotEmpty) ...[
                                Container(
                                  key: const ValueKey('pan-media-hero-rating'),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.amber.shade700,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '★ ${entry.rating}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              Expanded(
                                child: Text(
                                  [
                                    if (entry.year.isNotEmpty) entry.year,
                                    panWallCategoryLabel(entry.categoryId),
                                    if ((entry.meta?.durationMinutes ?? 0) > 0)
                                      '${entry.meta!.durationMinutes}分钟',
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          if (entries.length > 1)
            Positioned(
              left: 0,
              right: 0,
              bottom: 8,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < entries.length; i++)
                    Container(
                      width: i == _index ? 14 : 6,
                      height: 6,
                      margin: const EdgeInsets.symmetric(horizontal: 2.5),
                      decoration: BoxDecoration(
                        color: i == _index ? Colors.white : Colors.white38,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
