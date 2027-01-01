import 'dart:convert';

import 'package:http/http.dart' as http;

import 'live_platform.dart';
import 'live_sources.dart';
import 'local_media_proxy.dart';

/// 夜色聚合内置源（2027-01-01 用户令内置到直播并置顶）：
/// 接口口径取自用户给的 TVBox spider（yese_16_2197.py，
/// 夜色聚合 App 的 live bridge 后端）：32 平台分类、房间
/// 列表封面+在线人数、点播现拉地址。代码自写 Dart 原生
/// api 源，不搬 py 本体。adult 标注认成人门控口径。
///
/// 播放口径（照 spider _resolve）：多彩/达人91 直连
/// HTTP-FLV；其它平台从 cdn_hls_url 的 u 参数还原源站
/// 原始 HLS；rtmp 兜底；自家 hls 仅 hls_ready 才用。
/// 地址一律经 LocalMediaProxy 带 UA/Referer 头中继：
/// 播放器 create 不带头，明文 http 流又被 network_security
/// _config 拦（只放行回环），中继后播放器只连 127.0.0.1，
/// FLV/HLS 分片与密钥都走代理会话头。接口本身是明文
/// http，Dart HttpClient 不受明文策略限制，可直连。

const yeseLiveId = 'yese_live';
const yeseLiveName = '夜色聚合';

const _host = 'http://154.17.18.180:8000';
const _uaPc =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';

/// 平台表：platform_id -> 显示名（spider PLATFORMS 原样，
/// 顺序即分类顺序，多彩第一）。
const yeseLivePlatforms = <LivePlatform>[
  LivePlatform(id: '273', name: '多彩'),
  LivePlatform(id: '2', name: '小大几'),
  LivePlatform(id: '5', name: '星人'),
  LivePlatform(id: '6', name: '贝纳'),
  LivePlatform(id: '7', name: 'Baby'),
  LivePlatform(id: '9', name: '蜜语'),
  LivePlatform(id: '10', name: '万物'),
  LivePlatform(id: '11', name: 'Stripchat·中文'),
  LivePlatform(id: '12', name: 'Stripchat·乌克兰'),
  LivePlatform(id: '13', name: 'Stripchat·日本'),
  LivePlatform(id: '15', name: 'Stripchat·越南'),
  LivePlatform(id: '16', name: '乐趣'),
  LivePlatform(id: '18', name: '青橙'),
  LivePlatform(id: '19', name: '草莓'),
  LivePlatform(id: '20', name: 'SWAG'),
  LivePlatform(id: '21', name: 'Bonga'),
  LivePlatform(id: '22', name: 'Cam4'),
  LivePlatform(id: '26', name: 'Chaturbate'),
  LivePlatform(id: '27', name: 'QQ直播'),
  LivePlatform(id: '31', name: 'Camsoda'),
  LivePlatform(id: '32', name: 'Bigo'),
  LivePlatform(id: '33', name: 'Stripchat·欧美'),
  LivePlatform(id: '35', name: '美方块'),
  LivePlatform(id: '36', name: '圈圈'),
  LivePlatform(id: '37', name: '达人91'),
  LivePlatform(id: '38', name: 'Flirt4Free'),
  LivePlatform(id: '40', name: '按摩'),
  LivePlatform(id: '41', name: '白鹿'),
  LivePlatform(id: '43', name: 'Stripchat·男'),
  LivePlatform(id: '44', name: 'MFC'),
  LivePlatform(id: '45', name: 'LiveJasmin'),
];

/// 需要 Referer 才能拉的源（spider REFERER_MAP 原样）。
const _refererMap = <String, String>{
  'chaturbate': 'https://chaturbate.com/',
  'cam4': 'https://www.cam4.com/',
  'camsoda': 'https://www.camsoda.com/',
  'bonga': 'https://bongacams.com/',
  'stripchat': 'https://stripchat.com/',
  'mfc': 'https://www.myfreecams.com/',
  'livejasmin': 'https://www.livejasmin.com/',
  'flirt4free': 'https://www.flirt4free.com/',
};

const _pageSize = 30;

bool isYeseLiveSource(LiveSource source) => source.id == yeseLiveId;

Future<Map<String, dynamic>> _getJson(String path) async {
  final response = await http
      .get(
        Uri.parse('$_host$path'),
        headers: const {'User-Agent': _uaPc, 'Accept': '*/*'},
      )
      .timeout(const Duration(seconds: 15));
  if (response.statusCode != 200) {
    throw StateError('夜色聚合请求失败：HTTP ${response.statusCode}');
  }
  final decoded = jsonDecode(utf8.decode(response.bodyBytes));
  if (decoded is! Map) throw StateError('夜色聚合回包异常');
  return decoded.cast<String, dynamic>();
}

/// cdn_hls_url 代理壳里还原源站原始 HLS：
/// 形如 /api.php?r=live/hls&u=<urlencode 原始地址>。
String extractYeseRawHls(String proxied) {
  if (proxied.isEmpty) return '';
  try {
    final u = Uri.parse(proxied).queryParameters['u'] ?? '';
    if (u.startsWith('http')) return u;
  } catch (_) {}
  return '';
}

/// 真正能拉到流的才算在线（spider _playable 同口径）。
bool yeseRoomPlayable(Map row) {
  if ('${row['flv_url'] ?? ''}'.startsWith('http')) return true;
  if (extractYeseRawHls('${row['cdn_hls_url'] ?? ''}').isNotEmpty) {
    return true;
  }
  if ('${row['rtmp_url'] ?? ''}'.startsWith('rtmp')) return true;
  if (row['hls_ready'] == true &&
      '${row['hls_url'] ?? ''}'.startsWith('http')) {
    return true;
  }
  return false;
}

String _hotLabel(int hot) =>
    hot >= 10000 ? '${(hot / 10000).toStringAsFixed(1)}万' : '$hot';

/// 房间列表解析（单测入口）：能播的排前面，再按在线人数
/// 降序（最热），分页每页 30 条。频道 url 留空、token 存
/// list_id，播放时现拉地址（token 会过期，与半糖同口径）。
List<LiveChannel> parseYeseChannels(
  Map<String, dynamic> json,
  LivePlatform platform, {
  int page = 1,
}) {
  final rows = json['rooms'];
  final rooms = <Map>[
    if (rows is List) ...rows.whereType<Map>(),
  ];
  int watched(Map r) => r['watched'] is num
      ? (r['watched'] as num).toInt()
      : int.tryParse('${r['watched'] ?? ''}') ?? 0;
  rooms.sort((a, b) {
    final pa = yeseRoomPlayable(a) ? 1 : 0;
    final pb = yeseRoomPlayable(b) ? 1 : 0;
    if (pa != pb) return pb.compareTo(pa);
    return watched(b).compareTo(watched(a));
  });
  final start = (page - 1) * _pageSize;
  if (start >= rooms.length) return const [];
  final slice = rooms.sublist(
    start,
    start + _pageSize > rooms.length ? rooms.length : start + _pageSize,
  );
  final channels = <LiveChannel>[];
  for (final row in slice) {
    final listId = '${row['list_id'] ?? ''}'.trim();
    if (listId.isEmpty) continue;
    final name = '${row['name'] ?? ''}'.trim();
    final hot = watched(row);
    final live = yeseRoomPlayable(row);
    channels.add(
      LiveChannel(
        title: name.isEmpty ? '夜色直播间 $listId' : name,
        url: '',
        group: platform.name,
        sourceId: yeseLiveId,
        token: listId,
        subtitle: live ? '🔥${_hotLabel(hot)}' : '离线',
        cover: '${row['image'] ?? ''}'.trim(),
        number: '${start + channels.length + 1}'.padLeft(3, '0'),
      ),
    );
  }
  return channels;
}

/// 平台房间全表缓存：接口一次回 2000 条，分页在本地切，
/// 5 分钟内翻页不重拉（房间上下线快，过期重拉保新鲜）。
final _roomsCache = <String, (DateTime, Map<String, dynamic>)>{};

Future<List<LiveChannel>> fetchYeseChannels(
  LivePlatform platform, {
  int page = 1,
}) async {
  final cached = _roomsCache[platform.id];
  Map<String, dynamic> json;
  if (cached != null &&
      DateTime.now().difference(cached.$1) < const Duration(minutes: 5)) {
    json = cached.$2;
  } else {
    json = await _getJson(
      '/api/rooms?platform_id=${platform.id}&limit=2000&_internal=true',
    );
    _roomsCache[platform.id] = (DateTime.now(), json);
  }
  final channels = parseYeseChannels(json, platform, page: page);
  if (channels.isEmpty && page == 1) {
    throw StateError('夜色聚合「${platform.name}」当前没有房间');
  }
  return channels;
}

Map<String, String> _hdr(String referer) => {
  'User-Agent': _uaPc,
  'Referer': referer,
  'Origin': referer.replaceAll(RegExp(r'/$'), ''),
};

String _refFor(String code, String raw) {
  final base = _refererMap[code];
  if (base != null) return base;
  final uri = Uri.tryParse(raw);
  final host = uri?.host.toLowerCase() ?? '';
  for (final entry in _refererMap.entries) {
    if (host.contains(entry.key)) return entry.value;
  }
  if (uri == null || uri.host.isEmpty) return '';
  return '${uri.scheme.isEmpty ? 'https' : uri.scheme}://${uri.host}/';
}

/// 房间数据 → (播放地址, 请求头)（spider _resolve 同口径，
/// 单测入口）：FLV 直连 → 还原原始 HLS → rtmp 兜底 →
/// hls_ready 自家 hls。解不出回空地址。
(String, Map<String, String>) resolveYeseRoom(Map row) {
  final code = '${row['platform_code'] ?? ''}'.toLowerCase();
  final flv = '${row['flv_url'] ?? ''}'.trim();
  if (flv.startsWith('http')) {
    final uri = Uri.tryParse(flv);
    final referer = uri == null || uri.host.isEmpty
        ? ''
        : '${uri.scheme}://${uri.host}/';
    return (flv, _hdr(referer));
  }
  final raw = extractYeseRawHls('${row['cdn_hls_url'] ?? ''}');
  if (raw.isNotEmpty) return (raw, _hdr(_refFor(code, raw)));
  final rtmp = '${row['rtmp_url'] ?? ''}'.trim();
  if (rtmp.startsWith('rtmp')) return (rtmp, const {});
  if (row['hls_ready'] == true) {
    final hls = '${row['hls_url'] ?? ''}'.trim();
    if (hls.startsWith('http')) {
      return (
        hls,
        _hdr('https://cbg.saaaafcsdafvsdgredhdfbxcvxzcvsds.xyz/'),
      );
    }
  }
  return ('', const {});
}

/// 播放取流：现拉房间地址，http/https 一律经本地代理带头
/// 中继（明文策略 + Referer 都靠它）；rtmp 原样回（播放器
/// 不接时如实报错，不伪造地址）。
Future<String> resolveYesePlayUrl(LiveChannel channel) async {
  if (channel.url.isNotEmpty && channel.url.contains('://')) {
    return channel.url;
  }
  final json = await _getJson(
    '/api/room/${Uri.encodeComponent(channel.token)}?_internal=true',
  );
  final (url, headers) = resolveYeseRoom(json);
  if (url.isEmpty) throw StateError('该房间暂无可用直播流');
  if (url.startsWith('rtmp')) return url;
  return LocalMediaProxy.instance.register(targetUrl: url, headers: headers);
}
