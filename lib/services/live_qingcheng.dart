import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';

import 'live_platform.dart';
import 'live_sources.dart';

/// 青橙直播内置源（2026-12-27 用户令逆向聚合资源 1.0.27，
/// 直播进直播区）：接口与协议行为取自该 app 远程插件包
/// cn.qingcheng.live 的公开行为（分类/房间列表接口、
/// nplayFlv 的 Base64+AES-128-ECB 解密、广告房过滤口径），
/// 代码自写，不搬原包代码与二进制。播放地址约 1 小时过期，
/// 必须动态拉取，不做静态清单。adult 标注认成人门控口径。

const qingchengLiveId = 'qingcheng_live';
const qingchengLiveName = '青橙直播';

const _upstream = 'https://qc.meiaingfive.com/live-ns/';
const _mobileUa =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';
const _referer = 'https://qc.meiaingfive.com/';

const qingchengApiHeaders = <String, String>{
  'Content-Type': 'application/json;charset=UTF-8',
  'Accept': 'application/json, text/plain, */*',
  'agent': '7.7.12.1',
  'version': '7.7.12.1',
  'User-Agent': _mobileUa,
  'Referer': _referer,
};

const qingchengStreamHeaders = <String, String>{
  'Referer': _referer,
  'User-Agent': _mobileUa,
  'Accept': '*/*',
};

bool isQingchengLiveSource(LiveSource source) => source.id == qingchengLiveId;

/// 广告/彩票房过滤（原包 README 口径复刻）：彩票整类不拉，
/// 房名/主播名带彩票引流词的房间整行丢。
const qingchengAdCateKeywords = <String>['彩票'];
const qingchengAdRoomKeywords = <String>[
  '快三',
  '百家乐',
  '回血',
  '加微信',
  '彩票',
  '时时彩',
  '北京赛车',
  'pk10',
  'PK10',
];

bool qingchengIsAdCate(String name) =>
    qingchengAdCateKeywords.any((word) => name.contains(word));

bool qingchengIsAdRoom(String title, String hostName) {
  final text = '$title $hostName';
  return qingchengAdRoomKeywords.any((word) => text.contains(word));
}

/// nplayFlv 解密：Base64 → AES-128-ECB → PKCS7 去 pad → UTF-8。
/// 密钥为原包协议常量。解不出回空串，不抛错装失败。
String decryptQingchengPlay(String encoded) {
  final text = encoded.trim();
  if (text.isEmpty) return '';
  try {
    final cipher = base64Decode(text);
    if (cipher.isEmpty || cipher.length % 16 != 0) return '';
    final engine = ECBBlockCipher(AESEngine())
      ..init(
        false,
        KeyParameter(Uint8List.fromList(utf8.encode('qwertyui12345678'))),
      );
    final plain = Uint8List(cipher.length);
    for (var offset = 0; offset < cipher.length; offset += 16) {
      engine.processBlock(cipher, offset, plain, offset);
    }
    var end = plain.length;
    final pad = plain[end - 1];
    if (pad >= 1 && pad <= 16 && pad <= end) {
      var ok = true;
      for (var i = end - pad; i < end; i++) {
        if (plain[i] != pad) ok = false;
      }
      if (ok) end -= pad;
    }
    return utf8.decode(plain.sublist(0, end)).trim();
  } catch (_) {
    return '';
  }
}

Future<Map<String, dynamic>> _post(
  String path,
  Map<String, dynamic> body,
) async {
  final response = await http
      .post(
        Uri.parse('$_upstream$path'),
        headers: qingchengApiHeaders,
        body: jsonEncode(body),
      )
      .timeout(const Duration(seconds: 20));
  if (response.statusCode != 200) {
    throw StateError('青橙直播请求失败：HTTP ${response.statusCode}');
  }
  final decoded = jsonDecode(utf8.decode(response.bodyBytes));
  if (decoded is! Map) throw StateError('青橙直播回包异常');
  final map = decoded.cast<String, dynamic>();
  final code = map['code'];
  if (code != null && code != 0 && '$code' != '0') {
    final msg = '${map['msg'] ?? map['message'] ?? ''}'.trim();
    throw StateError(msg.isEmpty ? '青橙直播接口回错 code=$code' : msg);
  }
  return map;
}

/// 分类表解析（单测入口）：data[] 每项 {classfy:id, title:name}，
/// 彩票广告类整类过滤，前面加「全部」档。
List<LivePlatform> parseQingchengPlatforms(Map<String, dynamic> json) {
  final rows = json['data'];
  final result = <LivePlatform>[const LivePlatform(id: 'all', name: '全部')];
  final seen = <String>{'all'};
  if (rows is List) {
    for (final row in rows.whereType<Map>()) {
      final id = '${row['classfy'] ?? row['id'] ?? ''}'.trim();
      final name = '${row['title'] ?? row['name'] ?? ''}'.trim();
      if (id.isEmpty || name.isEmpty) continue;
      if (qingchengIsAdCate(name)) continue;
      if (!seen.add(id)) continue;
      result.add(LivePlatform(id: id, name: name));
    }
  }
  return result;
}

Future<List<LivePlatform>> fetchQingchengPlatforms() async {
  final json = await _post('index/classfy-list', const {});
  final platforms = parseQingchengPlatforms(json);
  if (platforms.length <= 1) throw StateError('青橙直播没有可用分类');
  return platforms;
}

int _watchCount(Object? raw) {
  if (raw is num) return raw.toInt();
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return 0;
  if (text.contains('万')) {
    final value = double.tryParse(text.replaceAll('万', '').trim()) ?? 0;
    return (value * 10000).round();
  }
  return int.tryParse(text.replaceAll(',', '')) ?? 0;
}

/// 房间列表解析（单测入口）：data.data[] 或 data.list[]，
/// nplayFlv 解密成 FLV 直链，付费房标题/备注标注，
/// 广告房过滤，按观看数降序。
List<LiveChannel> parseQingchengChannels(
  Map<String, dynamic> json,
  LivePlatform platform,
) {
  final data = json['data'];
  List<dynamic> rows = const [];
  if (data is Map) {
    if (data['data'] is List) rows = data['data'] as List;
    if (rows.isEmpty && data['list'] is List) rows = data['list'] as List;
  } else if (data is List) {
    rows = data;
  }
  final scored = <(int, LiveChannel)>[];
  final seen = <String>{};
  for (final row in rows.whereType<Map>()) {
    final roomId = '${row['id'] ?? row['userId'] ?? ''}'.trim();
    final host = '${row['hostName'] ?? ''}'.trim();
    var title = '${row['title'] ?? ''}'.trim();
    if (title.isEmpty) title = host;
    if (title.isEmpty && roomId.isEmpty) continue;
    if (qingchengIsAdRoom(title, host)) continue;
    final dedupeKey = roomId.isNotEmpty ? roomId : '$title|$host';
    if (!seen.add(dedupeKey)) continue;
    final play = decryptQingchengPlay('${row['nplayFlv'] ?? ''}');
    if (!play.contains('://')) continue;
    final watch = _watchCount(row['watchNumber']);
    final paid =
        row['isLivePay'] == true ||
        '${row['isLivePay'] ?? ''}' == '1' ||
        (row['liveFee'] is num && (row['liveFee'] as num) > 0);
    final subtitleParts = <String>[
      if (host.isNotEmpty && host != title) host,
      if (watch > 0) '$watch人观看',
      if (paid) '收费房',
    ];
    scored.add((
      watch,
      LiveChannel(
        title: paid ? '[收费] $title' : title,
        url: play,
        group: platform.name,
        sourceId: qingchengLiveId,
        token: roomId,
        subtitle: subtitleParts.join(' · '),
        cover: '${row['liveImage'] ?? ''}'.trim(),
        headers: qingchengStreamHeaders,
      ),
    ));
  }
  scored.sort((a, b) => b.$1.compareTo(a.$1));
  return [
    for (var i = 0; i < scored.length; i++)
      scored[i].$2.copyWith(number: '${i + 1}'.padLeft(3, '0')),
  ];
}

/// 取某分类房间。「全部」档逐分类并发拉取后按房间去重合并；
/// 单分类直接拉该类。每类一页 200 条（原包口径）。
Future<List<LiveChannel>> fetchQingchengChannels(
  LivePlatform platform, {
  int page = 1,
}) async {
  if (platform.id != 'all') {
    final json = await _post('index/getVideoList', {
      'page_size': 200,
      'page_num': page,
      'cate': platform.id,
      'condition': '',
    });
    return parseQingchengChannels(json, platform);
  }
  final platforms = await fetchQingchengPlatforms();
  final cates = platforms.where((p) => p.id != 'all').toList();
  final merged = <LiveChannel>[];
  final seen = <String>{};
  // 并发 4 worker（原包口径），单类失败不拖垮整表。
  var cursor = 0;
  Future<void> worker() async {
    while (cursor < cates.length) {
      final cate = cates[cursor++];
      try {
        final channels = await fetchQingchengChannels(cate, page: page);
        for (final channel in channels) {
          final key = channel.token.isNotEmpty
              ? channel.token
              : '${channel.title}|${channel.url}';
          if (seen.add(key)) merged.add(channel);
        }
      } catch (_) {}
    }
  }

  await Future.wait([for (var i = 0; i < 4; i++) worker()]);
  if (merged.isEmpty) throw StateError('青橙直播当前没有可播房间');
  return [
    for (var i = 0; i < merged.length; i++)
      merged[i].copyWith(
        group: platform.name,
        number: '${i + 1}'.padLeft(3, '0'),
      ),
  ];
}
