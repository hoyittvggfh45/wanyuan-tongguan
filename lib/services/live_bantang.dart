import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'builtin_bantang_live.dart';
import 'live_platform.dart';
import 'live_sources.dart';
import 'py_bridge.dart';

/// 半糖直播内置源（2026-12-20 用户令「想办法内置到直播区
/// 里面要能播放」）：py 源本体 base64 内嵌（见
/// builtin_bantang_live.dart），直播区常驻原生行
/// （LiveSources._nativeBuiltin，adult 认 18 门控），打开时
/// 落盘 imported_py/ 经 PyBridge 走 categoryContent（公开房/
/// 收费房）与 playerContent（房间号取 FLV 直链）。分类静态
/// 两档不联网（源 homeContent 会顺带拉房间列表，慢且与频道
/// 拉取重复）。频道 url 留空、token 存房间号，播放时现取流，
/// 与 bilibili api 源同口径。

/// 分类两档：id 与源 CATEGORIES 的 type_id 一致。
const bantangLivePlatforms = <LivePlatform>[
  LivePlatform(id: 'public', name: '公开房'),
  LivePlatform(id: 'paid', name: '收费房'),
];

bool isBantangLiveSource(LiveSource source) =>
    source.id == builtinBantangLiveId;

Future<String>? _pyPathFlight;

/// 内嵌源码落盘（内容对账重写，热补丁换源自动更新），返回
/// py 文件路径。单飞防并发打开写同一文件。
Future<String> bantangLivePyPath() {
  return _pyPathFlight ??= () async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/imported_py');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/$builtinBantangLiveId.py');
    final source = builtinBantangLiveSource();
    var changed = true;
    try {
      changed = !await file.exists() || await file.readAsString() != source;
    } catch (_) {}
    if (changed) await file.writeAsString(source);
    return file.path;
  }();
}

/// 取一页房间（每页 30 条，与源 PAGE_SIZE 一致）。源回 msg
/// 且无房间时把 msg 抛成错误明示，不静默空列表。
Future<List<LiveChannel>> fetchBantangChannels(
  LivePlatform platform, {
  int page = 1,
}) async {
  final path = await bantangLivePyPath();
  final json = await PyBridge.call(path, {
    'action': 'catalog',
    'category': platform.id,
    'page': page,
    'extend': '',
    'siteKey': builtinBantangLiveId,
  });
  return parseBantangChannels(json, platform);
}

/// categoryContent 回包 → 直播频道表（单测入口）。
List<LiveChannel> parseBantangChannels(
  Map<String, dynamic> json,
  LivePlatform platform,
) {
  final rows = json['list'];
  final channels = <LiveChannel>[];
  if (rows is List) {
    for (final row in rows.whereType<Map>()) {
      final roomId = '${row['vod_id'] ?? ''}'.trim();
      if (roomId.isEmpty) continue;
      channels.add(
        LiveChannel(
          title: '${row['vod_name'] ?? ''}'.trim().isEmpty
              ? '半糖直播间 $roomId'
              : '${row['vod_name']}'.trim(),
          url: '',
          group: platform.name,
          sourceId: builtinBantangLiveId,
          token: roomId,
          subtitle: '${row['vod_remarks'] ?? ''}'.trim(),
          cover: '${row['vod_pic'] ?? ''}'.trim(),
          number: '${channels.length + 1}'.padLeft(3, '0'),
        ),
      );
    }
  }
  if (channels.isEmpty) {
    final msg = '${json['msg'] ?? ''}'.trim();
    if (msg.isNotEmpty) throw StateError(msg);
  }
  return channels;
}

/// 播放取流：playerContent 按房间号解析 FLV/m3u8 直链。
/// 源回 msg（房间下播/无流）抛明示错误，不回空串装失败。
Future<String> resolveBantangPlayUrl(LiveChannel channel) async {
  if (channel.url.isNotEmpty && channel.url.contains('://')) {
    return channel.url;
  }
  final path = await bantangLivePyPath();
  final json = await PyBridge.call(path, {
    'action': 'resolve',
    'flag': '直播',
    'playId': channel.token,
    'extend': '',
    'siteKey': builtinBantangLiveId,
  });
  return parseBantangPlayUrl(json);
}

/// playerContent 回包 → 直链（单测入口）。
String parseBantangPlayUrl(Map<String, dynamic> json) {
  final url = '${json['url'] ?? ''}'.trim();
  if (url.contains('://')) return url;
  final msg = '${json['msg'] ?? ''}'.trim();
  throw StateError(msg.isEmpty ? '该房间暂无可用直播流' : msg);
}
