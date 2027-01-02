import 'dart:async';

import 'package:hive_ce_flutter/hive_flutter.dart';

import '../models/media_item.dart';
import 'core_novel_categories.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'encrypted_hive.dart';

/// 站点目录网格的一份落盘缓存（第一页条目 + 是否还有下一页）。
class SectionGridSnapshot {
  final List<DramaSiteItem> items;
  final bool hasMore;
  final DateTime savedAt;

  const SectionGridSnapshot({
    required this.items,
    required this.hasMore,
    required this.savedAt,
  });
}

/// 六板块 24 小时刷新节流闸（2026-12-14 用户令）。
///
/// 口径：短剧 / 影视 / 漫画 / 漫剧 / 小说 / 听书六个板块，第一次
/// 打开真加载，之后 24 小时内再打开 / 切回直接出缓存不刷新，满
/// 24 小时才刷新一次并重新计时。缓存按站点分别记：影视区 / 短剧区
/// 每个站第一次切过去真加载，24 小时内再切回来出该站缓存，各站
/// 计时互不影响。计时与缓存都落盘，重启不清零；手动刷新后重新
/// 计时（调用方真加载成功后调 [saveGrid] / [saveMedia] /
/// [markRefreshed] 即重置该键计时）；缓存为空 / 损坏 / 过期一律
/// 当没有，调用方真加载兜底，不白屏。
///
/// 本闸只管「要不要真拉」与网格 / 轨道 / 分类条的落盘缓存；首页
/// 书城流的卡片快照仍在 HomeFeedCache，这里只记它的刷新时刻。
class SectionRefreshGate {
  SectionRefreshGate({HiveInterface? hive, DateTime Function()? now})
    : _hive = hive ?? Hive,
      _now = now ?? DateTime.now;

  static final SectionRefreshGate instance = SectionRefreshGate();

  /// 刷新间隔：第一次真加载后 24 小时内不刷，满 24 小时刷一次。
  static const refreshInterval = Duration(hours: 24);

  static const _boxName = 'section_refresh_24h_v1';

  /// 单份缓存条目上限：只存第一页量级，防某站一页回几千条把盒撑爆。
  static const maxItems = 200;

  /// Hive 目录就绪后置 true（app bootstrap）。测试没 init 时保持
  /// false，本闸一律当无缓存、真加载，不碰打不开的盒。
  static bool hiveReady = false;

  final HiveInterface _hive;
  final DateTime Function() _now;
  Box<dynamic>? _box;
  Future<Box<dynamic>?>? _opening;

  /// 24 小时窗口判定（纯函数，测试直接验边界）。
  /// 没有记录 / 记录在未来（时钟回拨）都不算新鲜，真加载兜底。
  static bool withinInterval(DateTime? refreshedAt, DateTime now) {
    if (refreshedAt == null) return false;
    final age = now.difference(refreshedAt);
    return !age.isNegative && age < refreshInterval;
  }

  /// 站点网格缓存键：区 + 站 + 分类（+ 筛选）四段，换站 / 换分类 /
  /// 换筛选各记各的，互不串台、互不影响计时。
  static String gridKey({
    required String scope,
    required String siteId,
    required String categoryId,
    String extra = '',
  }) => extra.isEmpty
      ? 'grid:$scope:$siteId:$categoryId'
      : 'grid:$scope:$siteId:$categoryId:$extra';

  /// 站点分类条缓存键：区 + 站，各站分类各记各的。
  static String categoriesKey({
    required String scope,
    required String siteId,
  }) => 'cate:$scope:$siteId';

  Future<Box<dynamic>?> _ensureBox() async {
    final box = _box;
    if (box != null && box.isOpen) return box;
    if (!hiveReady) return null;
    try {
      return _box = await (_opening ??= EncryptedHive.openBox(_hive, _boxName));
    } on Object {
      _opening = null;
      return null;
    }
  }

  /// 启动预开盒（bootstrap await）：开好后各读点同步可查；
  /// 失败只是退化为每次真加载，不拖启动。
  Future<void> warmUp() async {
    _box = null;
    _opening = null;
    await _ensureBox();
  }

  Map<dynamic, dynamic>? _record(Box<dynamic>? box, String key) {
    if (box == null || !box.isOpen) return null;
    try {
      final raw = box.get(key);
      return raw is Map ? raw : null;
    } catch (_) {
      return null;
    }
  }

  DateTime? _savedAtOf(Map<dynamic, dynamic>? record) {
    final savedAt = record?['savedAt'];
    return savedAt is int ? DateTime.fromMillisecondsSinceEpoch(savedAt) : null;
  }

  /// [key] 上次真刷新的时刻；没记录 / 损坏返回 null。
  Future<DateTime?> refreshedAt(String key) async =>
      _savedAtOf(_record(await _ensureBox(), key));

  /// [key] 是否还在 24 小时窗口内（有记录且没满 24 小时）。
  Future<bool> isFresh(String key) async =>
      withinInterval(await refreshedAt(key), _now());

  /// 只记刷新时刻（书城流快照在 HomeFeedCache，这里只管计时）。
  /// 真加载成功后调；手动刷新成功后调即重新计时。
  Future<void> markRefreshed(String key) async {
    final box = await _ensureBox();
    if (box == null) return;
    try {
      final existing = _record(box, key);
      await box.put(key, {
        ...?existing,
        'savedAt': _now().millisecondsSinceEpoch,
      });
    } catch (_) {
      // 写失败下次打开多刷一次，不上抛。
    }
  }

  /// 24 小时内的站点网格缓存；过期 / 空 / 损坏返回 null（真加载）。
  Future<SectionGridSnapshot?> freshGrid(String key) async {
    final snapshot = await staleGrid(key);
    if (snapshot == null || !withinInterval(snapshot.savedAt, _now())) {
      return null;
    }
    return snapshot;
  }

  /// 任意年龄的站点网格缓存（stale-while-revalidate，2026-12-18
  /// 点播每次打开重新加载定根）：过期缓存不再整份丢掉——先出
  /// 旧内容，后台静默刷新，刷新失败保留旧内容。空 / 损坏仍
  /// 返回 null。是否新鲜由调用方拿 savedAt 与 [withinInterval] 判。
  Future<SectionGridSnapshot?> staleGrid(String key) async {
    final record = _record(await _ensureBox(), key);
    final savedAt = _savedAtOf(record);
    if (savedAt == null) return null;
    final itemsRaw = record?['items'];
    if (itemsRaw is! List) return null;
    final items = <DramaSiteItem>[];
    for (final entry in itemsRaw) {
      if (entry is Map) {
        final item = siteItemFromMap(entry);
        if (item != null) items.add(item);
      }
    }
    if (items.isEmpty) return null;
    return SectionGridSnapshot(
      items: items,
      hasMore: record?['hasMore'] == true,
      savedAt: savedAt,
    );
  }

  /// 存站点网格第一页并重新计时。空列表不存：空结果下次打开
  /// 仍真加载重试，不把一次空回包冻 24 小时。
  Future<void> saveGrid(
    String key,
    List<DramaSiteItem> items, {
    required bool hasMore,
  }) async {
    if (items.isEmpty) return;
    final box = await _ensureBox();
    if (box == null) return;
    try {
      await box.put(key, {
        'savedAt': _now().millisecondsSinceEpoch,
        'hasMore': hasMore,
        'items': items.take(maxItems).map(siteItemToMap).toList(),
      });
    } catch (_) {}
  }

  /// 24 小时内的 MediaItem 列表缓存（成人轨道等）；过期 / 空 /
  /// 损坏返回 null。
  Future<List<MediaItem>?> freshMedia(String key) async {
    final record = _record(await _ensureBox(), key);
    if (!withinInterval(_savedAtOf(record), _now())) return null;
    final itemsRaw = record?['items'];
    if (itemsRaw is! List) return null;
    final items = <MediaItem>[];
    for (final entry in itemsRaw) {
      if (entry is Map) {
        try {
          final item = MediaItemJson.fromJson(Map<String, dynamic>.from(entry));
          if (item != null) items.add(item);
        } catch (_) {}
      }
    }
    return items.isEmpty ? null : items;
  }

  /// 存 MediaItem 列表并重新计时；空列表不存（同 [saveGrid]）。
  Future<void> saveMedia(String key, List<MediaItem> items) async {
    if (items.isEmpty) return;
    final box = await _ensureBox();
    if (box == null) return;
    try {
      await box.put(key, {
        'savedAt': _now().millisecondsSinceEpoch,
        'items': items.take(maxItems).map((item) => item.toJson()).toList(),
      });
    } catch (_) {}
  }

  /// 24 小时内的站点分类条缓存；过期 / 空 / 损坏返回 null。
  Future<List<DramaSiteCategory>?> freshCategories(String key) async {
    final record = _record(await _ensureBox(), key);
    if (!withinInterval(_savedAtOf(record), _now())) return null;
    return _categoriesOf(record);
  }

  /// 任意年龄的站点分类条缓存：冷启先拿旧分类定首分类，
  /// 网格第一帧就按真实分类建（不再 'all' 建一次、分类到
  /// 再换 key 重建一次整页转圈），后台再真拉更新。
  Future<List<DramaSiteCategory>?> staleCategories(String key) async {
    return _categoriesOf(_record(await _ensureBox(), key));
  }

  List<DramaSiteCategory>? _categoriesOf(Map<dynamic, dynamic>? record) {
    final raw = record?['categories'];
    if (raw is! List) return null;
    final categories = <DramaSiteCategory>[];
    for (final entry in raw) {
      if (entry is Map) {
        final id = entry['id'];
        if (id is! String || id.isEmpty) continue;
        final extraRaw = entry['extra'];
        categories.add(
          DramaSiteCategory(
            id,
            entry['name']?.toString() ?? '',
            parentId: entry['parentId']?.toString() ?? '',
            path: entry['path']?.toString() ?? '',
            extra: extraRaw is Map
                ? {
                    for (final e in extraRaw.entries)
                      e.key.toString(): e.value.toString(),
                  }
                : const {},
          ),
        );
      }
    }
    // 只剩「全部」占位的缓存是瞬时空回包毒化的，不算命中——
    // 否则分类条冻 24 小时只剩「全部」（2026-12-15 全区检查）。
    final hasReal = categories.any(
      (c) => c.id != 'all' || c.name.trim() != '全部',
    );
    return hasReal ? categories : null;
  }

  /// 存站点分类条并重新计时；空列表不存。
  Future<void> saveCategories(
    String key,
    List<DramaSiteCategory> categories,
  ) async {
    if (categories.isEmpty) return;
    // 只回一颗「全部」占位不落缓存（同 freshCategories 口径）。
    final hasReal = categories.any(
      (c) => c.id != 'all' || c.displayName.trim() != '全部',
    );
    if (!hasReal) return;
    final box = await _ensureBox();
    if (box == null) return;
    try {
      await box.put(key, {
        'savedAt': _now().millisecondsSinceEpoch,
        'categories': [
          for (final c in categories)
            {
              'id': c.id,
              'name': c.name,
              if (c.parentId.isNotEmpty) 'parentId': c.parentId,
              if (c.path.isNotEmpty) 'path': c.path,
              if (c.extra.isNotEmpty) 'extra': c.extra,
            },
        ],
      });
    } catch (_) {}
  }

  /// 24 小时内的小说合并分类条缓存；过期 / 空 / 损坏返回 null。
  Future<List<MergedNovelCategory>?> freshMergedNovelCategories(
    String key,
  ) async {
    final record = _record(await _ensureBox(), key);
    if (!withinInterval(_savedAtOf(record), _now())) return null;
    final raw = record?['merged'];
    if (raw is! List) return null;
    final out = <MergedNovelCategory>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final name = entry['name'];
      final entriesRaw = entry['entries'];
      if (name is! String || name.isEmpty || entriesRaw is! List) continue;
      final entries = <NovelCategoryEntry>[];
      for (final e in entriesRaw) {
        if (e is Map && e['siteId'] is String && e['categoryId'] is String) {
          entries.add(
            NovelCategoryEntry(
              e['siteId'] as String,
              e['categoryId'] as String,
            ),
          );
        }
      }
      if (entries.isNotEmpty) out.add(MergedNovelCategory(name, entries));
    }
    return out.isEmpty ? null : out;
  }

  /// 存小说合并分类条并重新计时；空列表不存。
  Future<void> saveMergedNovelCategories(
    String key,
    List<MergedNovelCategory> categories,
  ) async {
    if (categories.isEmpty) return;
    final box = await _ensureBox();
    if (box == null) return;
    try {
      await box.put(key, {
        'savedAt': _now().millisecondsSinceEpoch,
        'merged': [
          for (final c in categories)
            {
              'name': c.name,
              'entries': [
                for (final e in c.entries)
                  {'siteId': e.siteId, 'categoryId': e.categoryId},
              ],
            },
        ],
      });
    } catch (_) {}
  }

  /// 通用条目记录（成人档/混入落盘缓存）：任意年龄读出
  /// （stale-while-revalidate），新鲜度由调用方按 savedAt 判。
  Future<({DateTime savedAt, List<Map<dynamic, dynamic>> entries})?>
  staleEntries(String key) async {
    final record = _record(await _ensureBox(), key);
    final savedAt = _savedAtOf(record);
    if (savedAt == null) return null;
    final raw = record?['entries'];
    if (raw is! List) return null;
    final entries = [
      for (final e in raw)
        if (e is Map) e,
    ];
    return entries.isEmpty ? null : (savedAt: savedAt, entries: entries);
  }

  /// 存通用条目记录并重新计时；空列表不存。
  Future<void> saveEntries(
    String key,
    List<Map<String, dynamic>> entries,
  ) async {
    if (entries.isEmpty) return;
    final box = await _ensureBox();
    if (box == null) return;
    try {
      await box.put(key, {
        'savedAt': _now().millisecondsSinceEpoch,
        'entries': entries.take(maxItems).toList(),
      });
    } catch (_) {}
  }

  static Map<String, dynamic> siteItemToMap(DramaSiteItem item) => {
    'id': item.id,
    'title': item.title,
    'cover': item.cover,
    if (item.remark.isNotEmpty) 'remark': item.remark,
    if (item.colType.isNotEmpty) 'colType': item.colType,
    if (item.picHeaders.isNotEmpty) 'picHeaders': item.picHeaders,
    if (item.kind.isNotEmpty) 'kind': item.kind,
    if (item.folderId.isNotEmpty) 'folderId': item.folderId,
    if (item.category.isNotEmpty) 'category': item.category,
  };

  static DramaSiteItem? siteItemFromMap(Map<dynamic, dynamic> map) {
    final id = map['id'];
    final title = map['title'];
    if (id is! String || id.isEmpty || title is! String) return null;
    final headersRaw = map['picHeaders'];
    return DramaSiteItem(
      id: id,
      title: title,
      cover: map['cover']?.toString() ?? '',
      remark: map['remark']?.toString() ?? '',
      colType: map['colType']?.toString() ?? '',
      picHeaders: headersRaw is Map
          ? {
              for (final e in headersRaw.entries)
                e.key.toString(): e.value.toString(),
            }
          : const {},
      kind: map['kind']?.toString() ?? '',
      folderId: map['folderId']?.toString() ?? '',
      category: map['category']?.toString() ?? '',
    );
  }

  /// 测试缝：关掉已开的盒，下次读重新开（模拟重启读落盘计时）。
  Future<void> close() async {
    final box = _box;
    _box = null;
    _opening = null;
    try {
      await box?.close();
    } catch (_) {}
  }
}
