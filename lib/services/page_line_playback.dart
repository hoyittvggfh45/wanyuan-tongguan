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
/// 请求一律浏览器 UA + Referer 本站。GetAV 长时效直链不在
/// 此列，不动。

const String kPageLineUserAgent = kSanji91UserAgent;

final RegExp _huangguoEpisodeRe = RegExp(r'^/video/(\d+)/ep-(\d+)/?$');
final RegExp _huangguoDetailRe = RegExp(r'^/video/(\d+)/?$');
final RegExp _av591DetailRe = RegExp(r'^/v/([A-Za-z0-9_-]+)/?$');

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

/// 有时效页面线路统一判定（91三级/黄果/591AV）。
bool isPageLineUrl(String url) =>
    isSanji91PageUrl(url) || isHuangguoPageUrl(url) || is591AvPageUrl(url);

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
