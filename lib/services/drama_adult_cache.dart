import '../models/media_item.dart';
import 'drama_adult_channel.dart';
import 'drama_feed_adult_mix.dart';
import 'section_refresh_gate.dart';

/// 短剧/成人视频流落盘缓存（2027-01-02 用户令：第一次打开
/// 加载出来要保存，下次打开不要重新加载）。
///
/// 成人档格（跨站混合推荐）与混入条目（短剧流里插的成人卡）
/// 此前只活在内存，冷启动/重进每次随机现挑站取数，慢且转圈。
/// 现落 SectionRefreshGate 同盒：首帧先出缓存（封面走
/// CachedNetworkImage 磁盘缓存），TTL 内不拉网络；过期先出
/// 旧内容、后台静默刷新替换，刷新失败保留旧内容。手动下拉
/// 刷新仍强制重挑并覆盖缓存。
class DramaAdultCache {
  DramaAdultCache._();

  static const adultDramaKey = 'drama:adult-grid';
  static const adultMixKey = 'drama:adult-mix';

  /// 成人档格条目不带签名播放地址（点开走原站详情现解析），
  /// 与六板块同口径 24 小时。
  static const adultDramaTtl = Duration(hours: 24);

  /// 混入条目带验活过的播放地址，签名链会过期，TTL 收紧到
  /// 6 小时；过期种子上屏后后台刷新换新地址。
  static const adultMixTtl = Duration(hours: 6);

  static bool isFresh(DateTime savedAt, Duration ttl, {DateTime? now}) {
    final age = (now ?? DateTime.now()).difference(savedAt);
    return !age.isNegative && age < ttl;
  }

  static Future<({DateTime savedAt, List<AdultDramaEntry> entries})?>
  loadAdultDrama() async {
    final record = await SectionRefreshGate.instance.staleEntries(
      adultDramaKey,
    );
    if (record == null) return null;
    final entries = <AdultDramaEntry>[];
    for (final map in record.entries) {
      final entry = _adultDramaFromMap(map);
      if (entry != null) entries.add(entry);
    }
    return entries.isEmpty
        ? null
        : (savedAt: record.savedAt, entries: entries);
  }

  static Future<void> saveAdultDrama(List<AdultDramaEntry> entries) =>
      SectionRefreshGate.instance.saveEntries(adultDramaKey, [
        for (final e in entries)
          {
            'item': e.item.toJson(),
            'siteId': e.siteId,
            'siteItem': SectionRefreshGate.siteItemToMap(e.siteItem),
          },
      ]);

  static Future<({DateTime savedAt, List<AdultMixEntry> entries})?>
  loadAdultMix() async {
    final record = await SectionRefreshGate.instance.staleEntries(adultMixKey);
    if (record == null) return null;
    final entries = <AdultMixEntry>[];
    for (final map in record.entries) {
      final entry = _adultMixFromMap(map);
      if (entry != null) entries.add(entry);
    }
    return entries.isEmpty
        ? null
        : (savedAt: record.savedAt, entries: entries);
  }

  static Future<void> saveAdultMix(List<AdultMixEntry> entries) =>
      SectionRefreshGate.instance.saveEntries(adultMixKey, [
        for (final e in entries)
          {
            'item': e.item.toJson(),
            'siteId': e.siteId,
            'siteItem': SectionRefreshGate.siteItemToMap(e.siteItem),
            'playUrl': e.playUrl,
            if (e.keyHex.isNotEmpty) 'keyHex': e.keyHex,
          },
      ]);

  static MediaItem? _itemOf(Map<dynamic, dynamic> map) {
    final raw = map['item'];
    if (raw is! Map) return null;
    try {
      return MediaItemJson.fromJson(Map<String, dynamic>.from(raw));
    } catch (_) {
      return null;
    }
  }

  static AdultDramaEntry? _adultDramaFromMap(Map<dynamic, dynamic> map) {
    final item = _itemOf(map);
    final siteId = map['siteId'];
    final siteItemRaw = map['siteItem'];
    if (item == null || siteId is! String || siteId.isEmpty) return null;
    if (siteItemRaw is! Map) return null;
    final siteItem = SectionRefreshGate.siteItemFromMap(siteItemRaw);
    if (siteItem == null) return null;
    return AdultDramaEntry(item: item, siteId: siteId, siteItem: siteItem);
  }

  static AdultMixEntry? _adultMixFromMap(Map<dynamic, dynamic> map) {
    final base = _adultDramaFromMap(map);
    final playUrl = map['playUrl'];
    if (base == null || playUrl is! String || playUrl.isEmpty) return null;
    return AdultMixEntry(
      item: base.item,
      siteId: base.siteId,
      siteItem: base.siteItem,
      playUrl: playUrl,
      keyHex: map['keyHex']?.toString() ?? '',
    );
  }
}
