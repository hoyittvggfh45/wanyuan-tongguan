import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 书架排序（上游 ShelfSort/ShelfContentSort 的本地等价）。
enum ShelfSortMode {
  recentRead('最近阅读'),
  recentAdded('最近加入'),
  title('书名'),
  author('作者');

  const ShelfSortMode(this.label);
  final String label;
}

/// 阅读状态筛选（上游 ShelfReadingFilter）。
enum ShelfReadingFilter {
  all('全部'),
  unread('未读'),
  reading('在读'),
  finished('已读完');

  const ShelfReadingFilter(this.label);
  final String label;
}

/// 来源筛选（上游 ShelfSourceFilter）：本地导入 / 在线来源。
enum ShelfSourceFilter {
  all('全部来源'),
  local('本地导入'),
  online('在线来源');

  const ShelfSourceFilter(this.label);
  final String label;
}

/// 未分组哨兵（上游 shelf-group-tab-_unfiled）。
const shelfUnfiledGroup = '_unfiled';

/// 书架整理状态：排序/筛选偏好 + 自定义分组（上游
/// ShelfGroupStore/shelf_groups_v1）+ 置顶（shelf-pin-action）。
/// 全存 SharedPreferences 本地，不动 ShelfStore 记录本身，
/// 分组/置顶按条目 selectionKey 挂，条目移出后残留键无害。
class ShelfOrganizeState {
  ShelfSortMode sort = ShelfSortMode.recentRead;
  ShelfReadingFilter reading = ShelfReadingFilter.all;
  ShelfSourceFilter source = ShelfSourceFilter.all;

  /// 当前分组筛选：'' 全部 / [shelfUnfiledGroup] 未分组 / 组名。
  String group = '';
  List<String> groups = [];
  Map<String, String> groupOf = {};
  Set<String> pinned = {};

  bool get hasActiveFilter =>
      reading != ShelfReadingFilter.all ||
      source != ShelfSourceFilter.all ||
      group.isNotEmpty;

  void clearFilters() {
    reading = ShelfReadingFilter.all;
    source = ShelfSourceFilter.all;
    group = '';
  }
}

class ShelfOrganizeStore {
  static const _sortKey = 'shelf_sort_v1';
  static const _readingKey = 'shelf_reading_filter_v1';
  static const _sourceKey = 'shelf_source_filter_v1';
  static const _groupsKey = 'shelf_groups_v1';
  static const _groupOfKey = 'shelf_group_of_v1';
  static const _pinnedKey = 'shelf_pinned_v1';

  static Future<ShelfOrganizeState> load() async {
    final state = ShelfOrganizeState();
    try {
      final prefs = await SharedPreferences.getInstance();
      state.sort = ShelfSortMode.values.firstWhere(
        (mode) => mode.name == prefs.getString(_sortKey),
        orElse: () => ShelfSortMode.recentRead,
      );
      state.reading = ShelfReadingFilter.values.firstWhere(
        (filter) => filter.name == prefs.getString(_readingKey),
        orElse: () => ShelfReadingFilter.all,
      );
      state.source = ShelfSourceFilter.values.firstWhere(
        (filter) => filter.name == prefs.getString(_sourceKey),
        orElse: () => ShelfSourceFilter.all,
      );
      state.groups = _decodeStringList(prefs.getString(_groupsKey));
      state.groupOf = _decodeStringMap(prefs.getString(_groupOfKey));
      state.pinned = _decodeStringList(prefs.getString(_pinnedKey)).toSet();
    } catch (_) {
      // 偏好读不到就用默认整理态，书架数据本身不受影响。
    }
    return state;
  }

  static Future<void> save(ShelfOrganizeState state) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_sortKey, state.sort.name);
      await prefs.setString(_readingKey, state.reading.name);
      await prefs.setString(_sourceKey, state.source.name);
      await prefs.setString(_groupsKey, jsonEncode(state.groups));
      await prefs.setString(_groupOfKey, jsonEncode(state.groupOf));
      await prefs.setString(_pinnedKey, jsonEncode(state.pinned.toList()));
    } catch (_) {
      // 保存失败只丢偏好，不挡书架使用。
    }
  }

  static List<String> _decodeStringList(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return [
          for (final value in decoded)
            if (value is String && value.trim().isNotEmpty) value.trim(),
        ];
      }
    } catch (_) {}
    return [];
  }

  static Map<String, String> _decodeStringMap(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return {
          for (final entry in decoded.entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
        };
      }
    } catch (_) {}
    return {};
  }
}

/// 分组名校验（上游 isShelfCategoryWellFormed 的本地口径）：
/// 非空、不与哨兵/已有组重名、长度适中。
bool isShelfGroupNameValid(String name, List<String> existing) {
  final trimmed = name.trim();
  if (trimmed.isEmpty || trimmed.length > 20) return false;
  if (trimmed == shelfUnfiledGroup) return false;
  return !existing.contains(trimmed);
}
