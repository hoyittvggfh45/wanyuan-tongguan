import 'dart:convert';

import 'package:http/http.dart' as http;

import 'sanji91_playback.dart';

/// 页面线路起播换链（有时效站点统一口径，2027-01-01 用户
/// 拍板「有时效的让壳自动拉取」）：数据库长期线路只存详情
/// 页/选集页地址，签名直链不落库，起播前现换；播放中签名
/// 过期报错时同线重新换链续播（详情页内嵌面/全屏面接）。
/// - 91三级 91sanji.com：见 sanji91_playback.dart
/// - 黄果短剧 hgduanju2.com（与 91三级同一套后端）：详情页
///   /video/<id>/ → POST /api/videos/<id>/playback（JSON 空
///   体）→ data.streams.main；选集页 /video/<id>/ep-<n>/ →
///   POST /api/videos/<id>/episodes/<n>/playback（路由表实
///   测，body 带 ep 字段会被判「播放参数无效」）。
/// - 591AV 591av.ws：详情页 /v/<码>/ → GET 页面提取
///   var stream='...m3u8'，播放带 Referer 本站。
/// - 麻豆 rou07.com/api/hls/<id>：起播前验活，活链 302 轮换
///   CDN（index.png 实为 mpegurl 清单），死链 404 快速判死走
///   兜底；无需 UA/Referer。分片 Range 陷阱在本地代理处理。
/// - Jable66 jable66.net/videos/<番号>/：详情页提取
///   pumpres m3u8（签名约 2 小时过期），口径同 591AV。
/// - 撸撸番剧 quzuanba.com/play/<id>-<n>.html：play 页
///   var player=unescape(...) 解出 artplayer iframe，url 参数
///   hex 解码即带 sign/t 的 m3u8；撞验证门判死走兜底，不绕过。
/// 请求一律浏览器 UA + Referer 本站。GetAV 长时效直链不在
/// 此列，不动。

const String kPageLineUserAgent = kSanji91UserAgent;

final RegExp _huangguoEpisodeRe = RegExp(r'^/video/(\d+)/ep-(\d+)/?$');
final RegExp _huangguoDetailRe = RegExp(r'^/video/(\d+)/?$');
final RegExp _av591DetailRe = RegExp(r'^/v/([A-Za-z0-9_-]+)/?$');
final RegExp _madouLineRe = RegExp(r'^/api/hls/([A-Za-z0-9_-]+)/?$');
final RegExp _quzuanbaPlayRe = RegExp(r'^/play/(\d+)-(\d+)\.html$');
final RegExp _jable66DetailRe = RegExp(r'^/videos/([A-Za-z0-9_-]+)/?$');

bool _hostIs(Uri uri, String domain) =>
    uri.host.isEmpty || uri.host == domain || uri.host.endsWith('.$domain');

/// 是不是黄果短剧详情页/选集页地址（绝对或相对都认；相对
/// 路径与 91三级同形，靠域名区分，相对形归 91三级口径）。
bool isHuangguoPageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  if (!_hostIs(uri, 'hgduanju2.com')) return false;
  return _huangguoEpisodeRe.hasMatch(uri.path) ||
      _huangguoDetailRe.hasMatch(uri.path);
}

/// 是不是 591AV 详情页地址。
bool is591AvPageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  if (!_hostIs(uri, '591av.ws')) return false;
  return _av591DetailRe.hasMatch(uri.path);
}

/// 是不是麻豆线路地址（rou07.com/api/hls/<id>）。
bool isMadouLineUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  if (!_hostIs(uri, 'rou07.com')) return false;
  return _madouLineRe.hasMatch(uri.path);
}

/// 麻豆签名 CDN 地址（302 轮换落点：*.sbs/hls/<id>/...，
/// 清单 index.png、分片 C-*.png 带 auth）。本地代理对这类
/// 地址不转发 Range（上游回真 PNG/错位），全量拉取本地切片。
bool isMadouCdnUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  return uri.host.endsWith('.sbs') && uri.path.startsWith('/hls/');
}

/// 是不是撸撸番剧播放页地址（主域名 quzuanba.com，备用
/// 镜像 dage.one 同库同路径）。
bool isQuzuanbaPageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  if (!_hostIs(uri, 'quzuanba.com') && !_hostIs(uri, 'dage.one')) {
    return false;
  }
  return _quzuanbaPlayRe.hasMatch(uri.path);
}

/// 是不是 Jable66 详情页地址。
bool isJable66PageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  if (!_hostIs(uri, 'jable66.net')) return false;
  return _jable66DetailRe.hasMatch(uri.path);
}

/// 有时效页面线路统一判定（91三级/黄果/591AV/麻豆/撸撸番剧/Jable66）。
bool isPageLineUrl(String url) =>
    isSanji91PageUrl(url) ||
    isHuangguoPageUrl(url) ||
    is591AvPageUrl(url) ||
    isMadouLineUrl(url) ||
    isQuzuanbaPageUrl(url) ||
    isJable66PageUrl(url);

/// 页面线路播放请求头（换链后直链经本地代理带上）。
Map<String, String> pageLineHeaders(String url) {
  final uri = Uri.tryParse(url.trim());
  final host = uri?.host ?? '';
  if (host == 'hgduanju2.com' || host.endsWith('.hgduanju2.com')) {
    return const {
      'User-Agent': kPageLineUserAgent,
      'Referer': 'https://hgduanju2.com/',
    };
  }
  if (host == '591av.ws' || host.endsWith('.591av.ws')) {
    return const {
      'User-Agent': kPageLineUserAgent,
      'Referer': 'https://591av.ws/',
    };
  }
  if (host == 'rou07.com' || host.endsWith('.rou07.com')) {
    return const {}; // 麻豆无需 UA/Referer
  }
  if (host == 'jable66.net' || host.endsWith('.jable66.net')) {
    return const {
      'User-Agent': kPageLineUserAgent,
      'Referer': 'https://jable66.net/',
    };
  }
  if (host == 'quzuanba.com' || host.endsWith('.quzuanba.com')) {
    return const {
      'User-Agent': kPageLineUserAgent,
      'Referer': 'https://quzuanba.com/',
    };
  }
  return sanji91Headers();
}

/// 黄果 playback 响应抽直链（单测入口）：data.streams.main，
/// 无则 preview；data 非表（参数无效回 []）回 null。
String? huangguoStreamFromBody(String body) {
  try {
    final json = jsonDecode(body);
    if (json is! Map) return null;
    final data = json['data'];
    if (data is! Map) return null;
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

final RegExp _av591StreamRe = RegExp(
  r'''var\s+stream\s*=\s*['"]([^'"]+\.m3u8[^'"]*)['"]''',
);

/// 591AV 详情页 HTML 抽直链（单测入口）。
String? av591StreamFromHtml(String html) {
  final match = _av591StreamRe.firstMatch(html);
  final url = match?.group(1)?.trim() ?? '';
  return url.startsWith('http') ? url : null;
}


final RegExp _jable66StreamRe = RegExp(
  r'''https?://[^'"\s<>]*pumpres[^'"\s<>]*\.m3u8[^'"\s<>]*''',
);

/// Jable66 详情页 HTML 抽 pumpres m3u8（单测入口）。
String? jable66StreamFromHtml(String html) {
  final match = _jable66StreamRe.firstMatch(html.replaceAll(r'\/', '/'));
  final url = match?.group(0)?.trim() ?? '';
  return url.startsWith('http') ? url : null;
}

final RegExp _quzuanbaPlayerRe = RegExp(
  r"var\s+player\s*=\s*unescape\(\s*['\x22]([^'\x22]+)['\x22]\s*\)",
);

String _hexDecode(String hex) {
  final clean = hex.trim();
  if (clean.length.isOdd || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(clean)) {
    return '';
  }
  final bytes = <int>[];
  for (var i = 0; i < clean.length; i += 2) {
    bytes.add(int.parse(clean.substring(i, i + 2), radix: 16));
  }
  return utf8.decode(bytes, allowMalformed: true);
}

/// 撸撸番剧 play 页 HTML 抽直链（单测入口）：var player=
/// unescape(...) 解出 artplayer iframe，url 参数 hex 解码即
/// m3u8。验证门页面没有 player 变量，回 null 判死走兜底。
String? quzuanbaStreamFromHtml(String html) {
  final match = _quzuanbaPlayerRe.firstMatch(html);
  if (match == null) return null;
  String decoded;
  try {
    decoded = Uri.decodeComponent(match.group(1)!);
  } catch (_) {
    return null;
  }
  final src =
      RegExp(r"src\s*=\s*['\x22]([^'\x22]+)['\x22]").firstMatch(decoded);
  final iframe = src?.group(1) ?? decoded;
  final uri = Uri.tryParse(iframe.replaceAll('&amp;', '&'));
  final urlParam = uri?.queryParameters['url'] ?? '';
  if (urlParam.isEmpty) return null;
  final stream = _hexDecode(urlParam).trim();
  return stream.startsWith('http') && stream.contains('.m3u8') ? stream : null;
}

/// 起播前把页面线路地址换成签名直链；不是页面线路或换链
/// 失败回 null，调用方回原路/试下一条。
Future<String?> resolvePageLinePlayUrl(
  String url, {
  http.Client? client,
  Duration timeout = const Duration(seconds: 15),
}) async {
  if (isSanji91PageUrl(url)) {
    return resolveSanji91PlayUrl(url, client: client, timeout: timeout);
  }
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  final ownClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    if (isHuangguoPageUrl(url)) {
      final episode = _huangguoEpisodeRe.firstMatch(uri.path);
      final detail = _huangguoDetailRe.firstMatch(uri.path);
      final String endpoint;
      if (episode != null) {
        endpoint =
            'https://hgduanju2.com/api/videos/${episode.group(1)}'
            '/episodes/${episode.group(2)}/playback';
      } else if (detail != null) {
        endpoint =
            'https://hgduanju2.com/api/videos/${detail.group(1)}/playback';
      } else {
        return null;
      }
      final response = await httpClient
          .post(
            Uri.parse(endpoint),
            headers: {
              ...pageLineHeaders(url),
              'Content-Type': 'application/json',
            },
            body: '{}',
          )
          .timeout(timeout);
      if (response.statusCode != 200) return null;
      return huangguoStreamFromBody(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    }
    if (is591AvPageUrl(url)) {
      final response = await httpClient
          .get(Uri.parse(url.trim()), headers: pageLineHeaders(url))
          .timeout(timeout);
      if (response.statusCode != 200) return null;
      return av591StreamFromHtml(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    }
    if (isMadouLineUrl(url)) {
      // 验活：不跟随重定向，活链 302 给轮换 CDN 清单地址，
      // 死链 404 快速判死（约六成旧线已死，别让播放器干等）。
      final request = http.Request('GET', Uri.parse(url.trim()))
        ..followRedirects = false;
      final streamed = await httpClient
          .send(request)
          .timeout(const Duration(seconds: 8));
      await streamed.stream.drain<void>().catchError((_) {});
      if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
        final location = streamed.headers['location']?.trim() ?? '';
        return location.startsWith('http') ? location : null;
      }
      return streamed.statusCode == 200 ? url.trim() : null;
    }
    if (isJable66PageUrl(url)) {
      final response = await httpClient
          .get(Uri.parse(url.trim()), headers: pageLineHeaders(url))
          .timeout(timeout);
      if (response.statusCode != 200) return null;
      return jable66StreamFromHtml(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    }
    if (isQuzuanbaPageUrl(url)) {
      // 主域名失败/撞验证门切备用镜像 dage.one 同路径现换。
      final hosts = uri.host.endsWith('dage.one')
          ? const ['dage.one', 'quzuanba.com']
          : const ['quzuanba.com', 'dage.one'];
      for (final host in hosts) {
        try {
          final target = uri.replace(scheme: 'https', host: host);
          final response = await httpClient
              .get(target, headers: pageLineHeaders(url))
              .timeout(timeout);
          if (response.statusCode != 200) continue;
          final stream = quzuanbaStreamFromHtml(
            utf8.decode(response.bodyBytes, allowMalformed: true),
          );
          if (stream != null) return stream;
        } catch (_) {
          continue;
        }
      }
      return null;
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    if (ownClient) httpClient.close();
  }
}

/// 播放中过期自动换链的预算判定（内嵌面/全屏面共用口径）：
/// 同一条页面线每次报错先同线换链续播，但防死循环——上次
/// 换链后进度没再前进（换来的链立刻又死）且已换过
/// [maxStalledRefreshes] 次，就判死落回自动换线。进度前进
/// 过说明换链真续上了，预算重置，签名再过期还能再换。
class PageLineRefreshBudget {
  PageLineRefreshBudget({this.maxStalledRefreshes = 2});

  final int maxStalledRefreshes;
  String? _lineKey;
  Duration _lastRefreshPosition = Duration.zero;
  int _stalledRefreshes = 0;

  /// 这次报错能不能同线换链续播；能则记账回 true。
  bool tryRefresh(String lineKey, Duration position) {
    if (_lineKey != lineKey) {
      _lineKey = lineKey;
      _stalledRefreshes = 0;
      _lastRefreshPosition = Duration.zero;
    }
    if (position > _lastRefreshPosition + const Duration(seconds: 5)) {
      _stalledRefreshes = 0;
    }
    if (_stalledRefreshes >= maxStalledRefreshes) return false;
    _stalledRefreshes++;
    _lastRefreshPosition = position;
    return true;
  }

  void reset() {
    _lineKey = null;
    _stalledRefreshes = 0;
    _lastRefreshPosition = Duration.zero;
  }
}
