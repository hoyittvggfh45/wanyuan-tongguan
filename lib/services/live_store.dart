import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'live_sources.dart';

/// 上次打开的直播选择（2026-12-27 用户令「直播源要记忆播放，
/// 上一次打开那个直播源下次自动记忆那个直播源」）：记源 id +
/// 分组 id + 频道身份 + 线路，下次进直播区自动恢复选中并起播。
///
/// 频道身份多路并存、恢复时按可靠度逐路对：频道键（源/分组/
/// 名）最稳，平台/接口源的房间 token 次之（主播改名也对得上），
/// 播放地址再次（清单源地址不变时准，带签名轮换时对不上），
/// 最后按频道名（同名多条时优先同分组）。全对不上（房间已
/// 下播/频道已下架）回落该源/该分组第一条，不报错不空屏。
/// 只记身份不记播放进度：直播没有进度，恢复即从直播点起播。
class LiveLastSelection {
  const LiveLastSelection({
    required this.sourceId,
    this.groupId = '',
    this.channelKey = '',
    this.channelTitle = '',
    this.channelGroup = '',
    this.channelToken = '',
    this.channelUrl = '',
    this.route = 0,
  });

  /// 直播源 id：内置源 id 或订阅源的 `m3u:<订阅id>`。
  final String sourceId;

  /// 分组 id：平台/接口源是分类 id；清单源没有分类层为空；
  /// 从收藏列表起播时记频道自己的分组名（恢复时按分类 id 或
  /// 分类名任一对上即可，见直播页 _loadPlatforms）。
  final String groupId;

  final String channelKey;
  final String channelTitle;
  final String channelGroup;
  final String channelToken;
  final String channelUrl;

  /// 线路下标（频道 urls 的下标）；恢复时夹到现表线路数内。
  final int route;

  bool get hasChannel =>
      channelKey.isNotEmpty ||
      channelToken.isNotEmpty ||
      channelTitle.isNotEmpty ||
      channelUrl.isNotEmpty;

  /// 用户真选了源/分组/频道/线路时组装要落盘的选择。
  /// [fromFavourites] 时频道可能来自别的源：记频道自己的源
  /// 与分组，下次直接恢复到那个源的那个频道，不记收藏视图
  /// 背后挂着的源。频道没带源 id（老收藏）时退回当前源。
  factory LiveLastSelection.forPlayback({
    required String sourceId,
    required String groupId,
    LiveChannel? channel,
    int route = 0,
    bool fromFavourites = false,
  }) {
    if (channel == null) {
      return LiveLastSelection(sourceId: sourceId, groupId: groupId);
    }
    final ownSource = fromFavourites && channel.sourceId.isNotEmpty;
    return LiveLastSelection(
      sourceId: ownSource ? channel.sourceId : sourceId,
      groupId: ownSource ? channel.group : groupId,
      channelKey: channel.key,
      channelTitle: channel.title,
      channelGroup: channel.group,
      channelToken: channel.token,
      channelUrl: channel.url,
      route: route < 0 ? 0 : route,
    );
  }

  /// 在现拉到的频道表里找上次那个频道；找不到回 -1。
  int matchIndex(List<LiveChannel> channels) {
    if (channels.isEmpty || !hasChannel) return -1;
    if (channelKey.isNotEmpty) {
      final at = channels.indexWhere((entry) => entry.key == channelKey);
      if (at >= 0) return at;
    }
    if (channelToken.isNotEmpty) {
      final at = channels.indexWhere((entry) => entry.token == channelToken);
      if (at >= 0) return at;
    }
    if (channelUrl.isNotEmpty) {
      final at = channels.indexWhere(
        (entry) => entry.url == channelUrl || entry.urls.contains(channelUrl),
      );
      if (at >= 0) return at;
    }
    if (channelTitle.isNotEmpty) {
      var firstTitle = -1;
      for (var i = 0; i < channels.length; i++) {
        if (channels[i].title != channelTitle) continue;
        if (channels[i].group == channelGroup) return i;
        if (firstTitle < 0) firstTitle = i;
      }
      return firstTitle;
    }
    return -1;
  }

  Map<String, dynamic> toJson() => {
    'sourceId': sourceId,
    'groupId': groupId,
    'channelKey': channelKey,
    'channelTitle': channelTitle,
    'channelGroup': channelGroup,
    'channelToken': channelToken,
    'channelUrl': channelUrl,
    'route': route,
  };

  static LiveLastSelection? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final sourceId = '${raw['sourceId'] ?? ''}'.trim();
    if (sourceId.isEmpty) return null;
    final routeRaw = raw['route'];
    return LiveLastSelection(
      sourceId: sourceId,
      groupId: '${raw['groupId'] ?? ''}',
      channelKey: '${raw['channelKey'] ?? ''}',
      channelTitle: '${raw['channelTitle'] ?? ''}',
      channelGroup: '${raw['channelGroup'] ?? ''}',
      channelToken: '${raw['channelToken'] ?? ''}',
      channelUrl: '${raw['channelUrl'] ?? ''}',
      route: routeRaw is num && routeRaw > 0 ? routeRaw.toInt() : 0,
    );
  }
}

/// 直播收藏本地存储：对齐火蚁TV 的 LiveStore。
///
/// 火蚁TV 的 LiveStore 只是 SharedPreferences 本地存取，不依赖账号：
/// key 是 live.favourites（另有 recent 列表，但直播界面不用它）。
/// 修仙版没有多 profile，按本树既有约定用 juhe_ 前缀的 key，
/// 同样只做本地存取、不新造账号逻辑。内嵌页与全屏页共用同一个单例。
/// 上次直播选择（记忆播放）也存这里，与收藏同为本地状态。
class LiveStore extends ChangeNotifier {
  LiveStore._();

  static final LiveStore instance = LiveStore._();

  static const _key = 'juhe_live_favourites';
  static const _lastSelectionKey = 'juhe_live_last_selection';

  /// 测试与排障读键名用；生产读写走下面三个方法。
  @visibleForTesting
  static const lastSelectionPrefsKey = _lastSelectionKey;

  final List<LiveChannel> _favourites = [];
  bool _ready = false;

  bool get ready => _ready;
  List<LiveChannel> get favourites => List.unmodifiable(_favourites);
  bool isFavourite(String key) => _favourites.any((entry) => entry.key == key);

  /// 读上次直播选择；没记过/落盘损坏回 null（进页走默认源，
  /// 与加记忆前行为一致）。不抛错，不挡直播页首屏。
  Future<LiveLastSelection?> loadLastSelection() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_lastSelectionKey);
      if (raw == null || raw.isEmpty) return null;
      return LiveLastSelection.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// 落盘上次直播选择。写失败静默（下次进页回落默认源，
  /// 不打扰正在看的直播）。
  Future<void> saveLastSelection(LiveLastSelection selection) async {
    if (selection.sourceId.isEmpty) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(
        _lastSelectionKey,
        jsonEncode(selection.toJson()),
      );
    } catch (_) {}
  }

  /// 记着的源被删（导入源删除）时清掉记忆，免得下次进页
  /// 还去恢复一个不存在的源；记的不是这个源时不动。
  Future<void> clearLastSelectionIfSource(String sourceId) async {
    final current = await loadLastSelection();
    if (current == null || current.sourceId != sourceId) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.remove(_lastSelectionKey);
    } catch (_) {}
  }

  Future<void> load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_key);
      _favourites
        ..clear()
        ..addAll(_read(raw));
    } catch (_) {
      _favourites.clear();
    }
    _ready = true;
    notifyListeners();
  }

  Future<void> toggleFavourite(LiveChannel channel) async {
    if (isFavourite(channel.key)) {
      _favourites.removeWhere((entry) => entry.key == channel.key);
    } else {
      _favourites.insert(0, channel);
    }
    notifyListeners();
    await _write();
  }

  List<LiveChannel> _read(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((row) => LiveChannel.fromJson(Map<String, dynamic>.from(row)))
          .whereType<LiveChannel>()
          .where((entry) => entry.key.isNotEmpty && entry.title.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _write() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(
        _key,
        jsonEncode([for (final entry in _favourites) entry.toJson()]),
      );
    } catch (_) {}
  }
}
