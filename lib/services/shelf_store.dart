import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';

import '../models/media_item.dart';
import 'play_route_save.dart' show playRouteHeadersOf;
import 'app_log.dart';
import 'cover_url_expiry.dart';
import 'encrypted_hive.dart';

/// One 加入书架 record.
class ShelfRecord {
  final MediaItem item;
  final DateTime addedAt;

  /// 历史自动入架条目（非手动收藏）：删除记墓碑防同步复活。
  final bool auto;

  const ShelfRecord({
    required this.item,
    required this.addedAt,
    this.auto = false,
  });
}

/// The device-local 加入书架 collection.
///
/// The official client keeps this on the account: the shelf's 书架 tab lists
/// the favourites that sync across devices, and short dramas reach it through
/// 追剧. The backend has no favourites endpoint and this app has no login, so the
/// shelf is a Hive box next to the reading history instead. Records carry the
/// same fields the history does, so one set of cards renders both.
///
/// Note: 官方把「加入书架 / 追剧」存在账号上，这里退化为本地集合；理由与被否掉的
/// 方案见 .agents/notes/implemented/feature/2026-09-20-official-bookshelf.md
class ShelfStore {
  ShelfStore._();

  static final ShelfStore instance = ShelfStore._();

  static const boxName = 'shelf';
  static const _keyPrefix = 'shelf_v1:';
  static const _autoHiddenKey = 'shelf_auto_hidden_v1';

  Box<dynamic>? _box;
  final ValueNotifier<int> _revision = ValueNotifier<int>(0);

  /// Bumps on every write; the shelf page rebuilds from it.
  ValueListenable<int> get listenable => _revision;

  bool get isReady => _openBox != null;

  /// The box, but only while it is usable. A closed box (Hive.close() between
  /// test cases, a failed reopen) reads as "no local shelf" instead of throwing
  /// out of every card on the page.
  Box<dynamic>? get _openBox {
    final box = _box;
    return box != null && box.isOpen ? box : null;
  }

  /// The stable key of one shelf entry. The series id wins over the item id for
  /// the same reason the detail page prefers it: a short drama can be opened
  /// from a single episode and must still land on the series.
  static String keyFor(String kind, String id) => '$_keyPrefix$kind:$id';

  /// 演员库条目身份归一：历史自动入架的老记录 id 是历史键
  /// `actress:work:<vodId/番号>`（或在坏页上追剧存的
  /// `code:work:<…>`），与手动追剧的 `local:<vodId>` 不是
  /// 一把键，打开时还会被解析成番号 `WORK:<…>`，本地库对
  /// 不上、只能重新搜在线站被盾拦（2026-12-16 用户实报
  /// JUY-854/AARM-002）。归一到 `local:<原 id>`：本地库
  /// detail 按 vodId 小写直查拿数据库播放链接；库里没有
  /// 时详情页回落按番号在线搜，不卡死。
  static String normalizeActressShelfId(String value) {
    final id = unscopedEngineId(value);
    final lower = id.toLowerCase();
    for (final prefix in const ['actress:work:', 'code:work:']) {
      if (lower.startsWith(prefix) && id.length > prefix.length) {
        return 'local:${id.substring(prefix.length).trim()}';
      }
    }
    return id;
  }

  static String keyOf(MediaItem item) =>
      keyFor(item.kind, normalizeActressShelfId(item.seriesId ?? item.id));

  /// 老坏记录的落键：id 带历史作用域前缀时键是
  /// `shelf_v1:audio:audio:engine:…`，与归一后的键不同。
  /// 查在架/删除/自动入架都要连这把旧键一起认，不然存量条目
  /// 删不掉、还会与新记录双卡（2026-12-16 飞卢听书实报）。
  static String? _legacyScopedKey(MediaItem item) {
    final idPart = unscopedEngineId(item.seriesId ?? item.id);
    if (!idPart.startsWith('engine:')) return null;
    return keyFor(item.kind, '${item.kind}:$idPart');
  }

  /// 本会话是否处于降级态：真加密箱打不开时以临时空箱兜底
  /// （见 [init]），口径与 LibraryStore 一致。
  bool _initDegraded = false;
  bool get initDegraded => _initDegraded;

  Future<void> init() async {
    if (_openBox != null && !_initDegraded) return;
    if (_initDegraded) {
      // 先关降级箱再重试真箱（同名不同路，不关永远开不到真箱）。
      try {
        await _box?.close();
      } catch (_) {}
      _box = null;
      _initDegraded = false;
    }
    try {
      _box = await EncryptedHive.openBox<dynamic>(Hive, boxName);
    } catch (error, stack) {
      // 与 LibraryStore 同口径：书架打不开不许把整个 App 挡死
      // 在启动门外，临时空箱兜底本会话，真箱文件一字不动。
      AppLog.e(
        'startup',
        '书架初始化失败，本会话降级为空书架（真数据未动，下次启动重试）',
        error: error,
        stack: stack,
      );
      _initDegraded = true;
      final dir = await EncryptedHive.degradedFallbackDir(segment: 'shelf');
      _box = await Hive.openBox<dynamic>(boxName, path: dir.path);
    }
    _revision.value++;
  }

  bool contains(String kind, String id) {
    final value = _openBox?.get(keyFor(kind, id));
    return value is Map;
  }

  /// 视频类 kind 的异名键：同一部作品当年可能以 video 入架、现在以
  /// film 入架（影视站收藏 kind 修正前后），键不同会变成两张卡。
  /// 入架 / 切换 / 查在架时把 video / film / manju 三把键看成同一部，
  /// 只对带 seriesId 或 engine: / 网盘形状 id 的条目生效，普通书不碰。
  static const _videoKinds = {'video', 'film', 'manju'};

  static List<String> _alternateVideoKeys(MediaItem item) {
    if (!_videoKinds.contains(item.kind)) return const [];
    final idPart = item.seriesId ?? item.id;
    return [
      for (final kind in _videoKinds)
        if (kind != item.kind) keyFor(kind, idPart),
      // 详情页收藏 id 是 engine:<站>:<书目>、键却按 seriesId 落，
      // 老记录也可能按整 id 落键，两把都认。
      if (item.seriesId != null && item.seriesId != item.id)
        for (final kind in _videoKinds) keyFor(kind, item.id),
    ];
  }

  bool containsItem(MediaItem item) {
    final box = _openBox;
    if (box == null) return false;
    if (box.containsKey(keyOf(item))) return true;
    final legacy = _legacyScopedKey(item);
    if (legacy != null && box.containsKey(legacy)) return true;
    return _alternateVideoKeys(item).any(box.containsKey);
  }

  /// 详情页查「已追剧」：kind + 条目 id + seriesId 三种落键形状都认
  /// （含 video / film 异名），与 [toggle] 的落键口径对齐。
  bool containsShelfItem({
    required String kind,
    required String id,
    String? seriesId,
  }) {
    final box = _openBox;
    if (box == null) return false;
    final kinds = _videoKinds.contains(kind) ? _videoKinds : {kind};
    for (final k in kinds) {
      if (box.containsKey(keyFor(k, id))) return true;
      if (seriesId != null &&
          seriesId.isNotEmpty &&
          box.containsKey(keyFor(k, seriesId))) {
        return true;
      }
    }
    return false;
  }

  /// Newest first. Callers that need the official ordering (置顶 → 最近阅读)
  /// sort further; this is only the storage order.
  List<ShelfRecord> records() {
    final box = _openBox;
    if (box == null) return const [];
    final records = <ShelfRecord>[];
    for (final key in box.keys) {
      final raw = box.get(key);
      if (raw is! Map) continue;
      final item = _itemFrom(raw);
      if (item == null) continue;
      records.add(
        ShelfRecord(
          item: item,
          addedAt: _addedAt(raw) ?? DateTime(1970),
          auto: raw['auto'] == true,
        ),
      );
    }
    records.sort((a, b) => b.addedAt.compareTo(a.addedAt));
    // 同一部新旧两份（老坏记录作用域 id + 归一后新记录）只出一张卡：
    // 手动收藏优先，其次新近的。
    final seen = <String, ShelfRecord>{};
    for (final record in records) {
      final key = keyOf(record.item);
      final old = seen[key];
      if (old == null || (old.auto && !record.auto)) seen[key] = record;
    }
    return seen.values.toList()..sort((a, b) => b.addedAt.compareTo(a.addedAt));
  }

  /// Adds the item, or removes it when it is already on the shelf.
  /// Returns true when the item is on the shelf afterwards.
  Future<bool> toggle(MediaItem item) async {
    final box = _openBox;
    if (box == null) return false;
    final key = keyOf(item);
    final alternates = _alternateVideoKeys(item).where(box.containsKey);
    if (box.containsKey(key) || alternates.isNotEmpty) {
      await box.deleteAll([key, ...alternates].where(box.containsKey));
      _revision.value++;
      return false;
    }
    await box.put(key, _recordOf(item, DateTime.now()));
    _revision.value++;
    return true;
  }

  Future<void> add(MediaItem item) async {
    final box = _openBox;
    if (box == null) return;
    // 同一部旧的异 kind 记录清掉，只留当前这一份，不出双卡。
    final alternates = _alternateVideoKeys(item).where(box.containsKey);
    if (alternates.isNotEmpty) await box.deleteAll(alternates);
    await box.put(keyOf(item), _recordOf(item, DateTime.now()));
    _revision.value++;
  }

  Future<void> removeKeys(Iterable<String> keys) async {
    final box = _openBox;
    if (box == null) return;
    final known = keys.toSet();
    // 连老坏记录的作用域旧键一起删（见 _legacyScopedKey）。
    for (final key in keys) {
      final rest = key.startsWith(_keyPrefix)
          ? key.substring(_keyPrefix.length)
          : '';
      final sep = rest.indexOf(':');
      if (sep <= 0) continue;
      final kind = rest.substring(0, sep);
      final idPart = rest.substring(sep + 1);
      if (idPart.startsWith('engine:')) {
        known.add(keyFor(kind, '$kind:$idPart'));
      }
      // 演员库老坏记录的几种落键连带删，不留双卡删不掉。
      if (idPart.startsWith('local:')) {
        final rest = idPart.substring('local:'.length);
        known.add(keyFor(kind, 'actress:work:$rest'));
        known.add(keyFor(kind, 'code:work:$rest'));
        known.add(keyFor(kind, 'code:$rest'));
      }
    }
    if (known.isEmpty) return;
    // 自动入架条目删除记墓碑（键→删除时的 addedAt）：历史同步不复活，
    // 再次观看时间变新才重新入架。
    final hidden = _autoHidden(box);
    var hiddenChanged = false;
    for (final key in known) {
      final raw = box.get(key);
      if (raw is Map && raw['auto'] == true) {
        hidden[key] = (raw['addedAt'] as num?)?.toInt() ?? 0;
        hiddenChanged = true;
      }
    }
    if (hiddenChanged) await box.put(_autoHiddenKey, hidden);
    await box.deleteAll(known.where(box.containsKey));
    _revision.value++;
  }

  Map<String, int> _autoHidden(Box<dynamic> box) {
    final raw = box.get(_autoHiddenKey);
    if (raw is! Map) return {};
    return {
      for (final e in raw.entries)
        e.key.toString(): (e.value as num?)?.toInt() ?? 0,
    };
  }

  /// 历史自动入架批量 upsert：新条目入架，已有自动条目更新时间/卡面，
  /// 手动收藏条目不降级不动 addedAt；墓碑内且历史时间不更新的跳过。
  /// 返回实际变更数。
  Future<int> upsertAutoHistory(List<(MediaItem, int)> items) async {
    final box = _openBox;
    if (box == null || items.isEmpty) return 0;
    final hidden = _autoHidden(box);
    var changed = 0;
    for (final (item, timeMs) in items) {
      final key = keyOf(item);
      // 老坏自动记录（作用域 id 落键）清掉，只留归一后的这一份。
      final legacyKey = _legacyScopedKey(item);
      if (legacyKey != null && legacyKey != key) {
        final legacy = box.get(legacyKey);
        if (legacy is Map && legacy['auto'] == true) {
          await box.delete(legacyKey);
          changed++;
        }
      }
      final old = box.get(key);
      if (old is Map && old['auto'] != true) continue; // 手动收藏不碰
      // 同一部已以异 kind 手动收藏（video↔film 修正前后）：自动条目
      // 不再另起一份，避免影视 / 短剧两区各一张卡；异 kind 的自动
      // 旧记录清掉，让新 kind 的这一份归位。
      var manualAlternate = false;
      for (final altKey in _alternateVideoKeys(item)) {
        final alt = box.get(altKey);
        if (alt is! Map) continue;
        if (alt['auto'] == true) {
          await box.delete(altKey);
          changed++;
        } else {
          manualAlternate = true;
        }
      }
      if (manualAlternate) continue;
      final tomb = hidden[key];
      if (old is! Map && tomb != null && timeMs <= tomb) continue;
      final at = timeMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(timeMs)
          : DateTime.now();
      if (old is Map &&
          ((old['addedAt'] as num?)?.toInt() ?? 0) >=
              at.millisecondsSinceEpoch &&
          (old['title']?.toString() ?? '') == item.title &&
          (old['cover']?.toString() ?? '') == item.cover &&
          (old['source']?.toString() ?? '') == item.source &&
          (old['badge']?.toString() ?? '') == item.badge &&
          // 线路变了（这次在网盘播、上次在线播）也要更新：
          // 书架保留的线路必须跟播放器当前线路一致。
          (item.playRouteId.isEmpty ||
              (old['playRouteId']?.toString() ?? '') == item.playRouteId) &&
          (item.playRouteUrl.isEmpty ||
              (old['playRouteUrl']?.toString() ?? '') == item.playRouteUrl)) {
        continue;
      }
      final record = _recordOf(item, at)..['auto'] = true;
      if (old is Map) {
        for (final f in ['title', 'cover', 'author', 'badge', 'ep']) {
          if (record[f] == '' && old[f] is String) record[f] = old[f];
        }
        // 新历史没带线路（老记录）不冲掉已保存的线路。
        if (record['playRouteId'] == '' && old['playRouteId'] is String) {
          record['playRouteOrigin'] = old['playRouteOrigin'];
          record['playRouteId'] = old['playRouteId'];
          record['playRouteLabel'] = old['playRouteLabel'];
        }
        // 新历史没带实际链接不冲掉已保存的链接（打开直接播
        // 保存链接、不重新搜索，靠的就是这份）。
        if (record['playRouteUrl'] == '' && old['playRouteUrl'] is String) {
          record['playRouteUrl'] = old['playRouteUrl'];
          record['playRouteHeaders'] = old['playRouteHeaders'];
        }
      }
      await box.put(key, record);
      changed++;
    }
    if (changed > 0) _revision.value++;
    return changed;
  }

  /// 回填已有书架记录缺失的书名/封面/作者（如导入时无详情元数据的书），
  /// 不覆盖已有真实值（上游 9e2da301；本地无 edited-fields 体系）。
  ///
  /// 封面例外（上游 14be739fb7）：带 `x-expires` 的签名 CDN 封面过期/
  /// 临期时自动换新；[refreshCover] 为 true（详情/更新探测拿到的新鲜
  /// 元数据）时，上游资产 URL 变化也更新。本地封面文件永不被远程覆盖。
  Future<bool> backfillMetadata(
    MediaItem item, {
    String? title,
    String? cover,
    String? author,
    bool refreshCover = false,
    DateTime? now,
  }) async {
    final box = _openBox;
    if (box == null) return false;
    // 活树存量记录可能落在 legacy/alternate 键上（containsItem 同口径认），
    // 回填要写回实际命中的那把键，不然封面刷新对老记录静默失效。
    String? key;
    for (final candidate in [
      keyOf(item),
      ?_legacyScopedKey(item),
      ..._alternateVideoKeys(item),
    ]) {
      if (box.get(candidate) is Map) {
        key = candidate;
        break;
      }
    }
    if (key == null) return false;
    final old = box.get(key) as Map;
    final next = Map<String, dynamic>.from(old);
    var changed = false;
    void maybeFill(String field, String? incoming) {
      final value = incoming?.trim() ?? '';
      if (value.isEmpty || (field == 'title' && value == '未知作品')) return;
      final current = next[field]?.toString().trim() ?? '';
      final missing =
          current.isEmpty || (field == 'title' && current == '未知作品');
      if (!missing) return;
      next[field] = value;
      changed = true;
    }

    maybeFill('title', title);
    final incomingCover = cover?.trim() ?? '';
    final currentCover = next['cover']?.toString().trim() ?? '';
    if (shouldReplaceShelfCover(
      currentCover,
      incomingCover,
      allowReplaceValid: refreshCover,
      now: now,
    )) {
      next['cover'] = incomingCover;
      changed = true;
    }
    maybeFill('author', author);
    if (!changed) return false;
    await box.put(key, next);
    _revision.value++;
    return true;
  }

  /// 撤销「移出书架」：把记录按**原 addedAt** 写回（`_recordOf` 含 addedAt
  /// 字段，schema 不变）。页面在移出前把选中的 [ShelfRecord] 暂存在内存
  /// 闭包里，SnackBar 撤销时调这里恢复。
  ///
  /// 仅内存级：进程死亡即失效，诚实不做伪恢复。
  Future<void> restoreAll(Iterable<ShelfRecord> records) async {
    final box = _openBox;
    if (box == null) return;
    var wrote = false;
    final hidden = _autoHidden(box);
    for (final record in records) {
      hidden.remove(keyOf(record.item));
      await box.put(
        keyOf(record.item),
        _recordOf(record.item, record.addedAt)..['auto'] = record.auto,
      );
      wrote = true;
    }
    if (wrote) {
      await box.put(_autoHiddenKey, hidden);
      _revision.value++;
    }
  }

  /// 收藏补全回填（2026-12-09 新学批3）：只填空位——封面/
  /// 作者为空、标题为空或「未知作品」或纯番号时才写，addedAt
  /// 与 auto 标记原样保留（排序与墓碑口径不动）。条目已被
  /// 移出书架则不复活。返回是否真的写了。
  Future<bool> fillMissingFields(
    String key, {
    String title = '',
    String cover = '',
    String author = '',
  }) async {
    final box = _openBox;
    if (box == null) return false;
    final raw = box.get(key);
    if (raw is! Map) return false;
    final record = Map<String, dynamic>.from(raw);
    var changed = false;
    final oldTitle = (record['title']?.toString() ?? '').trim();
    final titleIsPlaceholder =
        oldTitle.isEmpty ||
        oldTitle == '未知作品' ||
        RegExp(r'^[A-Za-z]{2,10}[-_ ]?\d{2,8}$').hasMatch(oldTitle) ||
        RegExp(r'^\d{6}[-_]\d{2,3}$').hasMatch(oldTitle);
    if (titleIsPlaceholder && title.trim().isNotEmpty) {
      record['title'] = title.trim();
      changed = true;
    }
    if ((record['cover']?.toString() ?? '').trim().isEmpty &&
        cover.trim().isNotEmpty) {
      record['cover'] = cover.trim();
      changed = true;
    }
    if ((record['author']?.toString() ?? '').trim().isEmpty &&
        author.trim().isNotEmpty) {
      record['author'] = author.trim();
      changed = true;
    }
    if (!changed) return false;
    await box.put(key, record);
    _revision.value++;
    return true;
  }

  Future<void> clear() async {
    final box = _openBox;
    if (box == null) return;
    await box.clear();
    _revision.value++;
  }

  /// The check and putAll are synchronous up to the first await, so another
  /// shelf action cannot slip between the check and Hive's in-memory update.
  Future<int> mergeBackup(Iterable<ShelfRecord> records) async {
    final box = _openBox;
    if (box == null) throw StateError('书架尚未初始化');
    final missing = {
      for (final record in records)
        if (!box.containsKey(keyOf(record.item)))
          keyOf(record.item): _recordOf(record.item, record.addedAt),
    };
    if (missing.isEmpty) {
      // A retry after a failed flush must still retry durable persistence.
      await box.flush();
      return 0;
    }
    try {
      await box.putAll(missing);
      await box.flush();
    } finally {
      // A failed disk write can still have changed part of the visible box.
      _revision.value++;
    }
    return missing.length;
  }

  /// Reuses the same shelf keys and card model. Enrich existing cards while
  /// preserving the user's local shelf ordering and collection membership.
  Future<int> mergeFanqie(Iterable<ShelfRecord> records) async {
    final box = _openBox;
    if (box == null) throw StateError('书架尚未初始化');
    var changed = 0;
    try {
      for (final record in records) {
        final key = keyOf(record.item);
        final old = box.get(key);
        final next = _recordOf(record.item, record.addedAt);
        if (old is Map) {
          next['addedAt'] = old['addedAt'];
          for (final field in ['title', 'cover', 'author', 'badge', 'ep']) {
            if (next[field] == '' && old[field] is String) {
              next[field] = old[field];
            }
          }
          if (next['playRouteId'] == '' && old['playRouteId'] is String) {
            next['playRouteOrigin'] = old['playRouteOrigin'];
            next['playRouteId'] = old['playRouteId'];
            next['playRouteLabel'] = old['playRouteLabel'];
          }
          if (next['playRouteUrl'] == '' && old['playRouteUrl'] is String) {
            next['playRouteUrl'] = old['playRouteUrl'];
            next['playRouteHeaders'] = old['playRouteHeaders'];
          }
        }
        await box.put(key, next);
        changed++;
      }
      await box.flush();
    } finally {
      _revision.value++;
    }
    return changed;
  }

  static Map<String, dynamic> _recordOf(MediaItem item, DateTime addedAt) => {
    'id': item.id,
    'kind': item.kind,
    'title': item.title,
    'cover': item.cover,
    'author': item.author,
    'badge': item.badge,
    'ep': item.ep,
    // 来源身份必须落盘：旧版不存 source，读回时影视站 / 网盘条目
    // 只剩 kind=video，分区判定只能把它们扫进短剧区（2026-12-12
    // 用户实报）。存下来后分区与点开都认得出真实类型。
    'source': item.source,
    // 播放线路随书架保存（本地/网盘/在线各存各的）：打开时
    // 按原来源原线路续播，不漂移不串。
    'playRouteOrigin': item.playRouteOrigin,
    'playRouteId': item.playRouteId,
    'playRouteLabel': item.playRouteLabel,
    // 实际播放链接随书架保存：打开直接播这条，不重新搜索。
    'playRouteUrl': item.playRouteUrl,
    'playRouteHeaders': item.playRouteHeaders,
    'seriesId': item.seriesId,
    'episodeId': item.episodeId,
    'addedAt': addedAt.millisecondsSinceEpoch,
  };

  static DateTime? _addedAt(Map<dynamic, dynamic> raw) {
    final value = raw['addedAt'];
    return value is num && value > 0
        ? DateTime.fromMillisecondsSinceEpoch(value.toInt())
        : null;
  }

  /// A broken record must not take the whole shelf down with it: unknown shapes
  /// are skipped, which is the same rule the history list follows.
  static MediaItem? _itemFrom(Map<dynamic, dynamic> raw) {
    // 老坏记录 id/seriesId 带历史作用域前缀（audio:engine:…）：
    // 读时归一，存量条目点开直接回站内听书，不掉番茄详情页。
    final id = normalizeActressShelfId(raw['id']?.toString() ?? '');
    final title = raw['title']?.toString() ?? '';
    if (id.isEmpty && title.isEmpty) return null;
    return MediaItem(
      id: id,
      title: title.isEmpty ? '未知作品' : title,
      cover: raw['cover']?.toString() ?? '',
      author: raw['author']?.toString() ?? '',
      badge: raw['badge']?.toString() ?? '',
      ep: raw['ep']?.toString() ?? '',
      kind: raw['kind']?.toString() ?? 'book',
      // 老记录没存 source：给空串而不是默认 'fanqie'，分区判定靠
      // id 前缀兜底，不把站内条目误认成番茄原生。
      // 老坏记录 source 是 fanqie/空、id 已归一 local:<vodId>：
      // 来源同步归一，打开回演员库本地详情拿数据库链接。
      source:
          id.startsWith('local:') &&
              !id.startsWith('local:book') &&
              !(raw['source']?.toString() ?? '').startsWith('actress:')
          ? 'actress:$id'
          : raw['source']?.toString() ?? '',
      playRouteOrigin: raw['playRouteOrigin']?.toString() ?? '',
      playRouteId: raw['playRouteId']?.toString() ?? '',
      playRouteLabel: raw['playRouteLabel']?.toString() ?? '',
      playRouteUrl: raw['playRouteUrl']?.toString() ?? '',
      playRouteHeaders: playRouteHeadersOf(raw['playRouteHeaders']),
      seriesId: raw['seriesId'] == null
          ? null
          : normalizeActressShelfId(raw['seriesId'].toString()),
      episodeId: raw['episodeId']?.toString(),
    );
  }
}
