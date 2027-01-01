import 'dart:convert';

import 'package:http/http.dart' as http;

/// 91三级（91sanji.com）播放解析：站方播放链签名约 2 小时
/// 过期，数据库长期线路只存详情页/选集页地址，起播前现换
/// 签名直链（2027-01-01 实测）：
/// - 详情页 https://91sanji.com/video/<id>/ →
///   POST /api/videos/<id>/playback → data.streams.main
/// - 选集页 /video/<id>/episode/<n>/ →
///   GET /videos/<id>/episodes/<n>/playback → data.video_url
/// 请求带浏览器 UA + Referer https://91sanji.com/。
/// 现有 91三级源 playerContent 只认页面 videoSrc（已空），
/// 嗅探层同走本解析（web_sniff.dart）。

const String kSanji91UserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';

Map<String, String> sanji91Headers() => const {
  'User-Agent': kSanji91UserAgent,
  'Referer': 'https://91sanji.com/',
};

final RegExp _episodeRe = RegExp(r'^/video/(\d+)/episode/(\d+)/?$');
final RegExp _detailRe = RegExp(r'^/video/(\d+)/?$');

/// 是不是 91三级详情页/选集页地址（绝对或相对路径都认）。
bool isSanji91PageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  if (uri.host.isNotEmpty &&
      uri.host != '91sanji.com' &&
      !uri.host.endsWith('.91sanji.com')) {
    return false;
  }
  return _episodeRe.hasMatch(uri.path) || _detailRe.hasMatch(uri.path);
}

/// 从 playback 接口响应体抽直链（单测入口）。[episode] 选集
/// 口径认 data.video_url，详情口径认 data.streams.main。
String? sanji91StreamFromBody(String body, {required bool episode}) {
  try {
    final json = jsonDecode(body);
    if (json is! Map) return null;
    final data = json['data'];
    if (data is! Map) return null;
    if (episode) {
      final videoUrl = data['video_url']?.toString().trim() ?? '';
      return videoUrl.startsWith('http') ? videoUrl : null;
    }
    final streams = data['streams'];
    if (streams is! Map) return null;
    final main = streams['main']?.toString().trim() ?? '';
    if (main.startsWith('http')) return main;
    final preview = streams['preview']?.toString().trim() ?? '';
    return preview.startsWith('http') ? preview : null;
  } catch (_) {
    return null;
  }
}

/// 起播前把 91三级页面地址换成签名直链；不是该站页面或
/// 换链失败回 null，调用方回原路。
Future<String?> resolveSanji91PlayUrl(
  String url, {
  http.Client? client,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !isSanji91PageUrl(url)) return null;
  final episodeMatch = _episodeRe.firstMatch(uri.path);
  final detailMatch = _detailRe.firstMatch(uri.path);
  final ownClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    final http.Response response;
    if (episodeMatch != null) {
      response = await httpClient
          .get(
            Uri.parse(
              'https://91sanji.com/videos/${episodeMatch.group(1)}'
              '/episodes/${episodeMatch.group(2)}/playback',
            ),
            headers: sanji91Headers(),
          )
          .timeout(timeout);
    } else if (detailMatch != null) {
      response = await httpClient
          .post(
            Uri.parse(
              'https://91sanji.com/api/videos/${detailMatch.group(1)}/playback',
            ),
            headers: sanji91Headers(),
          )
          .timeout(timeout);
    } else {
      return null;
    }
    if (response.statusCode != 200) return null;
    return sanji91StreamFromBody(
      utf8.decode(response.bodyBytes, allowMalformed: true),
      episode: episodeMatch != null,
    );
  } catch (_) {
    return null;
  } finally {
    if (ownClient) httpClient.close();
  }
}
