import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

import 'drama_playback.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'rss_preset_data.dart';

/// RSS 站点订阅（2026-12-30 用户令「新增 rss 站点列表订阅而且还要
/// 在站点列表里面显示出来能播放 扩展区」+「我发你的 rss zip 包直接
/// 内置进去」+「rss 订阅输入在哪里」）：
/// - zip 里 46 个分类快照内置预置，开箱进扩展区站点列表；
/// - 用户自加订阅在扩展区顶部「RSS 订阅」入口粘贴地址/导入文件；
/// - 每个订阅就是一个站：分类「全部」、条目网格、详情页内播，
///   与普通站同一条浏览链（DramaSiteContentClient）。
const String rssSiteIdPrefix = 'rss:';

bool isRssSiteId(String? id) => id != null && id.startsWith(rssSiteIdPrefix);

final Map<String, String> _rssSiteNameCache = {};

/// 当前站名同步取值：内置预置直接查快照，用户订阅靠 list() 填缓存。
String? rssSiteNameSync(String? siteId) {
  if (!isRssSiteId(siteId)) return null;
  final cached = _rssSiteNameCache[siteId];
  if (cached != null) return cached;
  for (final sub in rssPresetSubscriptions()) {
    if (sub.siteId == siteId) return sub.name;
  }
  return null;
}

class RssItem {
  const RssItem({
    required this.title,
    required this.link,
    this.cover = '',
    this.remark = '',
    this.mediaUrl = '',
    this.description = '',
  });

  final String title;
  final String link;
  final String cover;
  final String remark;

  /// enclosure / media:content / 正文直链抽到的可播地址，空则点开
  /// 时抓条目页解析。
  final String mediaUrl;
  final String description;

  Map<String, dynamic> toJson() => {
    't': title,
    'l': link,
    'c': cover,
    'r': remark,
    'm': mediaUrl,
    'd': description,
  };

  factory RssItem.fromJson(Map<String, dynamic> json) => RssItem(
    title: '${json['t'] ?? ''}',
    link: '${json['l'] ?? ''}',
    cover: '${json['c'] ?? ''}',
    remark: '${json['r'] ?? ''}',
    mediaUrl: '${json['m'] ?? ''}',
    description: '${json['d'] ?? ''}',
  );
}

class RssSubscription {
  const RssSubscription({
    required this.id,
    required this.name,
    this.url = '',
    this.home = '',
    this.items = const [],
    this.preset = false,
    this.updatedAt = 0,
  });

  final String id;
  final String name;

  /// 订阅地址（用户自加）；内置预置为空、条目走快照。
  final String url;
  final String home;
  final List<RssItem> items;
  final bool preset;
  final int updatedAt;

  String get siteId => '$rssSiteIdPrefix$id';

  RssSubscription copyWith({List<RssItem>? items, int? updatedAt}) =>
      RssSubscription(
        id: id,
        name: name,
        url: url,
        home: home,
        items: items ?? this.items,
        preset: preset,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'home': home,
    'items': [for (final item in items) item.toJson()],
    'updatedAt': updatedAt,
  };

  factory RssSubscription.fromJson(Map<String, dynamic> json) =>
      RssSubscription(
        id: '${json['id'] ?? ''}',
        name: '${json['name'] ?? ''}',
        url: '${json['url'] ?? ''}',
        home: '${json['home'] ?? ''}',
        items: [
          for (final raw in (json['items'] as List? ?? const []))
            if (raw is Map)
              RssItem.fromJson(raw.map((k, v) => MapEntry('$k', v))),
        ],
        updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      );
}

List<RssSubscription>? _presetCache;

/// 内置预置订阅（zip 快照解包，46 站）。
List<RssSubscription> rssPresetSubscriptions() {
  final cached = _presetCache;
  if (cached != null) return cached;
  final raw = gzip.decode(base64Decode(rssPresetDataGzipBase64));
  final decoded = jsonDecode(utf8.decode(raw)) as List;
  final subs = [
    for (final entry in decoded)
      if (entry is Map)
        RssSubscription(
          id: '${entry['id']}',
          name: '${entry['name']}',
          home: '${entry['home'] ?? ''}',
          preset: true,
          items: [
            for (final rawItem in (entry['items'] as List? ?? const []))
              if (rawItem is Map)
                RssItem.fromJson(rawItem.map((k, v) => MapEntry('$k', v))),
          ],
        ),
  ];
  _presetCache = subs;
  return subs;
}

class RssSubscriptionStore {
  RssSubscriptionStore._();
  static final RssSubscriptionStore instance = RssSubscriptionStore._();

  static const _userKey = 'rss_user_subscriptions_v1';
  static const _removedPresetKey = 'rss_removed_preset_ids_v1';

  Future<List<RssSubscription>> _userSubs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_userKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final entry in decoded)
          if (entry is Map)
            RssSubscription.fromJson(entry.map((k, v) => MapEntry('$k', v))),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<Set<String>> _removedPresetIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getStringList(_removedPresetKey) ?? const []).toSet();
    } catch (_) {
      return const {};
    }
  }

  /// 全部订阅：内置预置（未被用户删的）在前，用户自加在后。
  Future<List<RssSubscription>> list() async {
    final removed = await _removedPresetIds();
    final subs = [
      for (final sub in rssPresetSubscriptions())
        if (!removed.contains(sub.id)) sub,
      ...await _userSubs(),
    ];
    for (final sub in subs) {
      _rssSiteNameCache[sub.siteId] = sub.name;
    }
    return subs;
  }

  Future<RssSubscription?> bySiteId(String siteId) async {
    if (!isRssSiteId(siteId)) return null;
    final id = siteId.substring(rssSiteIdPrefix.length);
    for (final sub in await list()) {
      if (sub.id == id) return sub;
    }
    return null;
  }

  Future<void> _saveUser(List<RssSubscription> subs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _userKey,
      jsonEncode([for (final sub in subs) sub.toJson()]),
    );
  }

  /// 新增/替换用户订阅（同地址替换不重复）。
  Future<RssSubscription> addUser(RssSubscription sub) async {
    final subs = [...await _userSubs()];
    final index = subs.indexWhere(
      (s) => s.id == sub.id || (sub.url.isNotEmpty && s.url == sub.url),
    );
    if (index >= 0) {
      subs[index] = sub;
    } else {
      subs.add(sub);
    }
    await _saveUser(subs);
    return sub;
  }

  /// 删除订阅：用户自加真删；内置预置记墓碑不再显示。
  Future<void> remove(RssSubscription sub) async {
    if (sub.preset) {
      final prefs = await SharedPreferences.getInstance();
      final removed = await _removedPresetIds();
      await prefs.setStringList(_removedPresetKey, [...removed, sub.id]);
      return;
    }
    final subs = [...await _userSubs()]..removeWhere((s) => s.id == sub.id);
    await _saveUser(subs);
  }

  /// 刷新一个用户订阅：重拉订阅地址换条目并落盘。
  Future<RssSubscription> refresh(RssSubscription sub) async {
    if (sub.url.isEmpty) return sub;
    final fresh = await fetchRssSubscription(sub.url);
    final merged = RssSubscription(
      id: sub.id,
      name: fresh.name.isNotEmpty ? fresh.name : sub.name,
      url: sub.url,
      home: fresh.home,
      items: fresh.items,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await addUser(merged);
    return merged;
  }
}

const _rssHeaders = {
  'User-Agent':
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
  'Accept':
      'application/rss+xml, application/atom+xml, application/xml, text/xml, */*',
};

final _mediaUrlPattern = RegExp(
  r'https?://[^\s"'
  "'"
  r'<>\\]+?\.(?:m3u8|mp4|mp3|m4a|aac|flac|ogg|opus|wav|mkv|mov|webm)(?:\?[^\s"'
  "'"
  r'<>\\]*)?',
  caseSensitive: false,
);

String _unescapeHtml(String text) => text
    .replaceAll('&amp;', '&')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll(r'\/', '/');

/// 从一段 HTML/文本里抽第一个可播直链。
String rssMediaUrlInText(String text) {
  final match = _mediaUrlPattern.firstMatch(_unescapeHtml(text));
  return match?.group(0) ?? '';
}

String _childText(XmlElement parent, String localName) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) return child.innerText.trim();
  }
  return '';
}

String _attrOf(XmlElement parent, String localName, String attr) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) {
      final value = child.getAttribute(attr);
      if (value != null && value.isNotEmpty) return value;
    }
  }
  return '';
}

/// 解析 RSS 2.0 / Atom 文本成订阅（纯函数，可单测）。
RssSubscription parseRssFeed(String xmlText, {String url = ''}) {
  final doc = XmlDocument.parse(xmlText);
  final root = doc.rootElement;
  final channel = root.name.local == 'feed'
      ? root
      : root.childElements.where((e) => e.name.local == 'channel').firstOrNull;
  if (channel == null) {
    throw const FormatException('不是 RSS/Atom 订阅内容');
  }
  final name = _childText(channel, 'title');
  var home = _childText(channel, 'link');
  if (home.isEmpty) home = _attrOf(channel, 'link', 'href');
  final itemElements = channel.childElements.where(
    (e) => e.name.local == 'item' || e.name.local == 'entry',
  );
  final items = <RssItem>[];
  for (final element in itemElements) {
    final title = _childText(element, 'title');
    var link = _childText(element, 'link');
    if (link.isEmpty) link = _attrOf(element, 'link', 'href');
    if (link.isEmpty) link = _childText(element, 'guid');
    final description =
        _childText(element, 'description') +
        _childText(element, 'summary') +
        _childText(element, 'content');
    var media = _attrOf(element, 'enclosure', 'url');
    if (media.isEmpty) media = _attrOf(element, 'content', 'url');
    if (media.isEmpty) media = rssMediaUrlInText(description);
    var cover = _attrOf(element, 'thumbnail', 'url');
    if (cover.isEmpty) {
      final img = RegExp(
        r'<img[^>]+src="([^"]+)"',
      ).firstMatch(_unescapeHtml(description));
      cover = img?.group(1) ?? '';
    }
    final duration = RegExp(r'时长\s*([0-9:]+)').firstMatch(description);
    items.add(
      RssItem(
        title: title.isEmpty ? link : title,
        link: link,
        cover: cover,
        remark: duration?.group(1) ?? _childText(element, 'pubDate'),
        mediaUrl: media,
        description: description.replaceAll(RegExp(r'<[^>]+>'), ' ').trim(),
      ),
    );
  }
  final idSource = url.isNotEmpty ? url : (home.isNotEmpty ? home : name);
  return RssSubscription(
    id: 'u${idSource.hashCode.abs()}',
    name: name.isEmpty ? 'RSS订阅' : name,
    url: url,
    home: home,
    items: items,
    updatedAt: DateTime.now().millisecondsSinceEpoch,
  );
}

/// 拉订阅地址并解析。
Future<RssSubscription> fetchRssSubscription(String url) async {
  final response = await http
      .get(Uri.parse(url), headers: _rssHeaders)
      .timeout(const Duration(seconds: 30));
  if (response.statusCode != 200) {
    throw HttpException('订阅地址回 ${response.statusCode}');
  }
  return parseRssFeed(
    utf8.decode(response.bodyBytes, allowMalformed: true),
    url: url,
  );
}

/// 条目页解析可播地址：直链优先；条目页带 data-video_id 的走站方
/// 播放接口（POST /videos/id/playback 回 streams.main）；再退
/// 页面里抽 m3u8/mp4/音频直链。
Future<({String url, Map<String, String> headers})> resolveRssItemPlay(
  RssItem item, {
  http.Client? client,
}) async {
  final httpClient = client ?? http.Client();
  final closeClient = client == null;
  try {
    if (item.mediaUrl.isNotEmpty) {
      return (
        url: item.mediaUrl,
        headers: {
          'Referer': item.link,
          'User-Agent': _rssHeaders['User-Agent']!,
        },
      );
    }
    final pageUri = Uri.parse(item.link);
    final page = await httpClient
        .get(pageUri, headers: _rssHeaders)
        .timeout(const Duration(seconds: 30));
    final html = utf8.decode(page.bodyBytes, allowMalformed: true);
    final videoId = RegExp(
      r'data-video_id="([0-9]+)"',
    ).firstMatch(html)?.group(1);
    if (videoId != null) {
      final origin = '${pageUri.scheme}://${pageUri.host}';
      final response = await httpClient
          .post(
            Uri.parse('$origin/videos/$videoId/playback'),
            headers: {
              ..._rssHeaders,
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              'Referer': item.link,
            },
            body: '{}',
          )
          .timeout(const Duration(seconds: 30));
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      final streams = (decoded as Map?)?['data']?['streams'];
      final main = streams is Map ? '${streams['main'] ?? ''}' : '';
      if (main.isNotEmpty) {
        return (
          url: main,
          headers: {
            'Referer': '$origin/',
            'User-Agent': _rssHeaders['User-Agent']!,
          },
        );
      }
    }
    final direct = rssMediaUrlInText(html);
    if (direct.isNotEmpty) {
      return (
        url: direct,
        headers: {
          'Referer': item.link,
          'User-Agent': _rssHeaders['User-Agent']!,
        },
      );
    }
    throw StateError('这一条没解析到可播放地址');
  } finally {
    if (closeClient) httpClient.close();
  }
}

/// RSS 订阅站客户端：与普通站同一条分类/列表/详情/播放链。
class RssSiteContentClient extends DramaSiteContentClient {
  RssSiteContentClient(this.subscription);

  final RssSubscription subscription;

  static const _pageSize = 30;

  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('all', '全部'),
  ];

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    var sub = subscription;
    // 用户订阅条目过期（6 小时）打开时自动刷新，失败用旧条目。
    if (sub.url.isNotEmpty &&
        DateTime.now().millisecondsSinceEpoch - sub.updatedAt >
            const Duration(hours: 6).inMilliseconds) {
      try {
        sub = await RssSubscriptionStore.instance.refresh(sub);
      } catch (_) {}
    }
    final start = (page - 1) * _pageSize;
    if (start >= sub.items.length) {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    final slice = sub.items.skip(start).take(_pageSize);
    return DramaSiteCatalogPage(
      items: [
        for (final item in slice)
          DramaSiteItem(
            id: item.link,
            title: item.title,
            cover: item.cover,
            remark: item.remark,
            category: sub.name,
          ),
      ],
      hasMore: start + _pageSize < sub.items.length,
    );
  }

  RssItem _itemOf(String link) => subscription.items.firstWhere(
    (item) => item.link == link,
    orElse: () => RssItem(title: link, link: link),
  );

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final item = _itemOf(seriesId);
    return DramaSiteDetail(
      id: item.link,
      title: item.title,
      cover: item.cover,
      synopsis: item.description,
      episodes: [
        DramaSiteEpisode(videoId: item.link, title: '播放', seriesId: item.link),
      ],
    );
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final resolved = await resolveRssItemPlay(_itemOf(episode.videoId));
    return DramaPlaySource(url: resolved.url, headers: resolved.headers);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return [
      for (final item in subscription.items)
        if (item.title.toLowerCase().contains(q))
          DramaSiteItem(
            id: item.link,
            title: item.title,
            cover: item.cover,
            remark: item.remark,
            category: subscription.name,
          ),
    ];
  }
}
