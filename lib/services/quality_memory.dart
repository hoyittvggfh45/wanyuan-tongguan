import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一档清晰度的可比分数：名字里能认出的档位优先（`1080P`/`4K`/
/// `2K`），认不出再用取流给的像素高。名字优先是因为竖屏流的
/// height 是长边（720P 竖屏 height=1280），直接比 height 会把
/// 竖屏 720P 排到横屏 1080P 前面；同为竖屏时名字分也单调。
/// 线路名（`线路1`/`HEVC`/`原画` 无高度）分数为 0 = 不是清晰度档。
int qualityScoreOf(String name, int height) {
  final upper = name.trim().toUpperCase();
  if (upper.contains('4K') || upper.contains('2160')) return 2160;
  if (upper.contains('2K') || upper.contains('1440')) return 1440;
  final match = RegExp(r'(\d{3,4})\s*P').firstMatch(upper);
  if (match != null) return int.parse(match.group(1)!);
  return height > 0 ? height : 0;
}

/// 用户选过的画质，按剧记，Feed 内嵌与整页播放器共用。
///
/// 上游 1.0.207 行为（strings 实证 `__quality_height_v1` /
/// `legacyDramaQualityHeight` / `_migrateQualityHeights` /
/// `_qualityHeightFromRecord`）：画质选择按**高度**持久化，
/// 重启不丢；旧版只记名字（`720P`）的记录迁移成高度。
/// 活树此前只在会话内记名字：重启回自动最高档，且同一档在
/// 不同集/站名字写法不同（`高清` vs `720P`）就认不回来。
/// 现按上游口径自研：名字与高度分都记、落盘，选档时名字
/// 精确命中优先，名字认不出再按高度分认领（见
/// `resolveAutoVariant`）。只记名与分数、不搬 variant 对象——
/// variant 的 URL 属于它自己的集。
class QualityMemory {
  static const _storageKey = 'quality_height_v1';

  /// 落盘上限：只留最近选过画质的剧，防无限长。
  static const capacity = 200;

  static final Map<String, String> _names = {};
  static final Map<String, int> _heights = {};
  static Future<void>? _loading;
  static bool _loaded = false;

  static String? nameFor(String seriesKey) => _names[seriesKey];

  /// 记住的高度分（[qualityScoreOf] 口径）；没记过或记的是
  /// 线路名（分数 0）回 null。
  static int? heightFor(String seriesKey) {
    final height = _heights[seriesKey];
    return height != null && height > 0 ? height : null;
  }

  /// 读盘（幂等）：盘上记录并入内存，会话内已选的优先不被
  /// 旧盘值盖掉。旧格式（值是纯名字字符串）迁移成高度分。
  static Future<void> load() {
    if (_loaded) return Future.value();
    return _loading ??= () async {
      try {
        final sp = await SharedPreferences.getInstance();
        final raw = sp.getString(_storageKey);
        if (raw != null && raw.isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            decoded.forEach((key, value) {
              final seriesKey = key.toString();
              if (_names.containsKey(seriesKey)) return;
              final record = _recordOf(value);
              if (record == null) return;
              _names[seriesKey] = record.$1;
              if (record.$2 > 0) _heights[seriesKey] = record.$2;
            });
          }
        }
      } catch (_) {
        // 读不出来就当没记过：画质记忆错过只是回自动档，不挡播放。
      }
      _loaded = true;
      _loading = null;
    }();
  }

  /// 一条盘上记录归一成（名字， 高度分）：新格式
  /// `{"name":"720P","height":720}`；旧格式纯名字字符串
  /// （legacyDramaQualityHeight 迁移口径）按名字算分。
  static (String, int)? _recordOf(dynamic value) {
    if (value is String) {
      final name = value.trim();
      if (name.isEmpty) return null;
      return (name, qualityScoreOf(name, 0));
    }
    if (value is Map) {
      final name = '${value['name'] ?? ''}'.trim();
      final height = int.tryParse('${value['height'] ?? ''}') ?? 0;
      if (name.isEmpty && height <= 0) return null;
      return (name, height > 0 ? height : qualityScoreOf(name, 0));
    }
    if (value is num && value > 0) return ('', value.toInt());
    return null;
  }

  static void remember(String seriesKey, String name, {int height = 0}) {
    if (seriesKey.isEmpty || name.trim().isEmpty) return;
    // 重新插入保 LRU 序：最近选的排最后，超上限从头丢。
    _names.remove(seriesKey);
    _heights.remove(seriesKey);
    _names[seriesKey] = name;
    final score = height > 0 ? height : qualityScoreOf(name, 0);
    if (score > 0) _heights[seriesKey] = score;
    while (_names.length > capacity) {
      final evicted = _names.keys.first;
      _names.remove(evicted);
      _heights.remove(evicted);
    }
    unawaited(_persist());
  }

  static Future<void> _persist() async {
    // 先读盘再写：没 load 就 remember 时直接写会把盘上别的剧
    // 的记录整表盖掉。
    await load();
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(
        _storageKey,
        jsonEncode({
          for (final entry in _names.entries)
            entry.key: {
              'name': entry.value,
              if ((_heights[entry.key] ?? 0) > 0) 'height': _heights[entry.key],
            },
        }),
      );
    } catch (_) {
      // 存不下去只影响重启后回自动档，会话内记忆照常。
    }
  }

  @visibleForTesting
  static void clearForTesting() {
    _names.clear();
    _heights.clear();
    _loaded = false;
    _loading = null;
  }
}
