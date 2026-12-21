/// 播放线路按来源保存（2026-12-13 用户令：「在播放器那边播放
/// 线路是那个保存书架那边一样保留那个线路」「本地就本地 网盘
/// 就网盘 在线就在线线路这样保存」）。
///
/// 口径：正在播的那条线路（来源类别 + 线路 id + 展示名）随
/// 历史与书架条目一起落盘；收藏 / 历史打开时按原来源原线路
/// 续播，不漂移到别的来源、不串到别的线路。演员库详情另有
/// 一条优先序（同批 AV01 定根）：库内 play_url 直链（本地线
/// 路）恒为首选，在线线路只作备选——保存的是在线线路时也
/// 不抢本地直链，本地直链播不了再经既有自动换线落到备选。
library;

import '../models/media_item.dart' show Chapter;

/// 线路来源类别：本地（导入库 / 本地库直链）、网盘、在线。
enum PlayRouteOrigin { local, cloud, online }

extension PlayRouteOriginWire on PlayRouteOrigin {
  String get wire => switch (this) {
    PlayRouteOrigin.local => 'local',
    PlayRouteOrigin.cloud => 'cloud',
    PlayRouteOrigin.online => 'online',
  };

  String get label => switch (this) {
    PlayRouteOrigin.local => '本地',
    PlayRouteOrigin.cloud => '网盘',
    PlayRouteOrigin.online => '在线',
  };
}

PlayRouteOrigin? playRouteOriginFromWire(Object? value) =>
    switch (value?.toString().trim()) {
      'local' => PlayRouteOrigin.local,
      'cloud' => PlayRouteOrigin.cloud,
      'online' => PlayRouteOrigin.online,
      _ => null,
    };

/// 网盘来源 id 前缀集（与书架分区判据同一批网盘）。
const playRouteCloudProviders = <String>{
  'pan115',
  'quark',
  'baidu',
  'aliyun',
  'yun139',
  'pikpak',
  'guangya',
  'telegram',
};

/// 线路 id 归一：缓存线 `cache:<原线路 id>` 与原线路是同一条
/// 线，保存与比对都剥掉缓存前缀，不因这次走缓存就记成另一条。
String normalizePlayRouteId(String routeId) {
  var id = routeId.trim();
  if (id.startsWith('cache:')) id = id.substring('cache:'.length).trim();
  return id;
}

/// 网盘 id → 详情页线路显示名（与网盘区显示名同口径）。
const playRouteCloudDisplayNames = <String, String>{
  'pan115': '115网盘',
  'quark': '夸克网盘',
  'aliyun': '阿里云盘',
  'baidu': '百度网盘',
  'yun139': '移动云盘',
  'guangya': '光鸭云盘',
  'pikpak': 'PikPak网盘',
  'telegram': 'TG网盘',
};

/// 从线路 id / 来源串 / 地址里认出是哪家网盘，认不出回空串。
/// 形态：cloud-pan115、cloud://pikpak/…、engine:cloud:guangya、
/// pan115-magnet、telegram:…。
String cloudProviderOfPlayLine({
  String routeId = '',
  String source = '',
  String url = '',
}) {
  for (final raw in [routeId, source, url]) {
    final value = normalizePlayRouteId(raw).trim().toLowerCase();
    if (value.isEmpty) continue;
    for (final provider in playRouteCloudProviders) {
      if (value == provider ||
          value.startsWith('$provider:') ||
          value.startsWith('$provider-') ||
          value.startsWith('$provider/') ||
          value.startsWith('cloud-$provider') ||
          value.startsWith('cloud://$provider/') ||
          value.startsWith('cloud:$provider') ||
          value.startsWith('engine:cloud:$provider') ||
          value.startsWith('engine:$provider:')) {
        return provider;
      }
    }
    if (value.contains('pan115')) return 'pan115';
  }
  return '';
}

/// 数据库播放线路站点来源展示名（video_play_urls.play_from
/// 原始标记 → 用户认得的名字）：hsck/69ck 是黄色仓库，8k 合并
/// 线路标 8k影库，whos.tv 标 who's，其余原样、空回空。
String dbPlaySourceDisplayName(String playFrom) {
  final raw = playFrom.trim();
  final lower = raw.toLowerCase();
  if (lower.isEmpty) return '';
  if (lower == 'hsck' || lower == '69ck' || lower.contains('黄色仓库')) {
    return '黄色仓库';
  }
  if (lower == '8k' || lower.startsWith('8k影库') || lower.startsWith('8kyingku')) {
    return '8k影库';
  }
  if (lower.startsWith('whos')) return "who's";
  if (lower == 'magnet') return '磁力';
  if (lower.startsWith('m3u:')) return raw.substring(4);
  return raw;
}

/// 数据库多条播放线路的站点来源展示串（列表卡标题处用，
/// 2026-12-21 用户令「视频列表标题这里也添加站点来源，本地
/// 数据库就标那个站点的」）：逐个 play_from 映射展示名、去重
/// 保序、多来源以「 · 」连，空回空不编造。
String dbPlaySourceLabels(Iterable<String> playFroms) {
  final seen = <String>{};
  final labels = <String>[];
  for (final from in playFroms) {
    final label = dbPlaySourceDisplayName(from);
    if (label.isNotEmpty && seen.add(label)) labels.add(label);
  }
  return labels.join(' · ');
}

/// 详情页线路真实来源标注（2026-12-14 用户令：「来自网盘就
/// 显示网盘来自本地就是本地来自在线就是在线」）：网盘显具体
/// 网盘名、本地显「本地」、在线显站点名（没站点名才退线路
/// 原名/「在线」）。不许串标：网盘线不标在线、在线线不标网盘、
/// 本地线不标女优库之类库名冒充来源。
String playLineSourceLabel({
  String routeId = '',
  String source = '',
  String url = '',
  String rawLabel = '',
  String siteName = '',
}) {
  final origin = classifyPlayRouteOrigin(routeId: routeId, source: source);
  switch (origin) {
    case PlayRouteOrigin.cloud:
      final provider = cloudProviderOfPlayLine(
        routeId: routeId,
        source: source,
        url: url,
      );
      return playRouteCloudDisplayNames[provider] ?? '网盘';
    case PlayRouteOrigin.local:
      final raw = rawLabel.trim();
      // 数据库线路带站点来源标记（黄色仓库/8k影库等）原样显，
      // 不被「本地」吃掉（2026-12-21 用户令数据库要标记站点来源）。
      if (raw.isNotEmpty && raw != '本地') return raw;
      final suffix = RegExp(r'线路\s*\d+').firstMatch(rawLabel)?.group(0);
      return suffix == null ? '本地' : '本地 · $suffix';
    case PlayRouteOrigin.online:
      final site = siteName.trim();
      if (site.isNotEmpty) return site;
      final raw = rawLabel.trim();
      if (raw.isNotEmpty && raw != '在线播放') return raw;
      final id = normalizePlayRouteId(routeId).trim();
      if (id.isNotEmpty &&
          !id.startsWith('dart-') &&
          !id.startsWith('py-') &&
          !id.startsWith('xsite-') &&
          !id.startsWith('cache:')) {
        return id;
      }
      return '在线';
  }
}

/// 详情页线路是否可显示（2026-12-14 用户补令：「网盘要登入
/// 才能显示线路」）：网盘线路只在对应网盘已登录时显示，未
/// 登录/认不出哪家网盘一律不显示；本地与在线线路照常显示。
bool playLineVisible({
  String routeId = '',
  String source = '',
  String url = '',
  required Set<String> loggedInProviders,
}) {
  if (classifyPlayRouteOrigin(routeId: routeId, source: source) !=
      PlayRouteOrigin.cloud) {
    return true;
  }
  final provider = cloudProviderOfPlayLine(
    routeId: routeId,
    source: source,
    url: url,
  );
  return provider.isNotEmpty && loggedInProviders.contains(provider);
}

/// 按线路 id / 来源串判来源类别。判不出的归在线（站内线路本
/// 就是在线取流；本地与网盘都有明确前缀，不会误判过去）。
PlayRouteOrigin classifyPlayRouteOrigin({
  String routeId = '',
  String source = '',
}) {
  final id = normalizePlayRouteId(routeId).toLowerCase();
  final src = source.trim().toLowerCase();
  bool cloudHit(String value) {
    if (value.startsWith('cloud-') ||
        value.startsWith('cloud:') ||
        value == 'cloud') {
      return true;
    }
    for (final provider in playRouteCloudProviders) {
      if (value == provider ||
          value.startsWith('$provider:') ||
          value.startsWith('$provider-') ||
          value.startsWith('engine:cloud:$provider') ||
          value.startsWith('engine:$provider:')) {
        return true;
      }
    }
    // 磁力本身不是网盘线路（国产原创多只有磁力线，误判网盘
    // 后认不出哪家会被「未登录不显示」吃掉整条线）；只有带
    // 具体网盘名的（pan115-magnet 等）才算网盘。
    return value.contains('pan115');
  }

  bool localHit(String value) =>
      value.startsWith('local-') ||
      value.startsWith('local:') ||
      value.startsWith('localdb') ||
      value.startsWith('engine:localdb') ||
      value.startsWith('actress:local') ||
      value.startsWith('file://') ||
      value == 'local';

  if (cloudHit(id) || cloudHit(src)) return PlayRouteOrigin.cloud;
  if (localHit(id) || localHit(src)) return PlayRouteOrigin.local;
  return PlayRouteOrigin.online;
}

/// 可落盘保存的播放链接：代理映射前的原始地址优先；本地
/// 代理（127.0.0.1/localhost）与 proxy:// 地址重启即失效，
/// 存了也播不了，一律不存（回空串，打开走既有取流）。
String persistablePlayUrl({String url = '', String originalUrl = ''}) {
  for (final candidate in [originalUrl, url]) {
    final value = candidate.trim();
    if (value.isEmpty) continue;
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) continue;
    if (uri.scheme != 'http' && uri.scheme != 'https') continue;
    final host = uri.host.toLowerCase();
    if (host == '127.0.0.1' || host == 'localhost' || host == '::1') {
      continue;
    }
    return value;
  }
  return '';
}

/// 请求头落盘形态归一：只留字符串键值，空键空值丢弃。
Map<String, String> playRouteHeadersOf(Object? raw) {
  if (raw is! Map) return const {};
  return {
    for (final entry in raw.entries)
      if (entry.key.toString().trim().isNotEmpty &&
          entry.value.toString().trim().isNotEmpty)
        entry.key.toString().trim(): entry.value.toString().trim(),
  };
}

/// 一条保存下来的播放线路。
class PlayRouteRecord {
  const PlayRouteRecord({
    required this.origin,
    required this.routeId,
    this.label = '',
    this.url = '',
    this.headers = const {},
    this.episodeId = '',
  });

  final PlayRouteOrigin origin;

  /// 线路 id：演员库详情是线路池 id（local-0 / cloud-pan115 /
  /// dart-av01 / xsite-…），影视站详情是集 id 里的线路名
  /// （vod_play_from 的 flag）。
  final String routeId;

  /// 展示名（存时按当时的线路名记，读时直接展示/比对兜底）。
  final String label;

  /// 当时正在播的实际链接（2026-12-16 用户令：自动保存保
  /// 存当时播放线路，演员库存本地数据库播放链接、站点存
  /// 那个站点链接，书架打开直接播保存链接，不重新搜索）。
  /// 存代理映射前的原始地址；空 = 老记录只有线路名。
  final String url;

  /// 实际链接要带的请求头（防盗链 Referer/UA 等）。
  final Map<String, String> headers;

  /// 保存链接对应的集 id：站点多集时只对这一集用保存链
  /// 接，其余集照常取流，不拿一集的链接播另一集。
  final String episodeId;

  bool get isEmpty => routeId.trim().isEmpty && url.trim().isEmpty;

  /// 保存链接可直接播（非空且非本地代理失效地址）。
  bool get hasSavedUrl => persistablePlayUrl(url: url).isNotEmpty;

  /// 从正在播的线路组装：来源类别按线路 id + 来源串现判，
  /// 不让调用方各写一套判据。
  factory PlayRouteRecord.of({
    required String routeId,
    String label = '',
    String source = '',
    String url = '',
    String originalUrl = '',
    Map<String, String> headers = const {},
    String episodeId = '',
  }) => PlayRouteRecord(
    origin: classifyPlayRouteOrigin(routeId: routeId, source: source),
    routeId: normalizePlayRouteId(routeId),
    label: label.trim(),
    url: persistablePlayUrl(url: url, originalUrl: originalUrl),
    headers: playRouteHeadersOf(headers),
    episodeId: episodeId.trim(),
  );

  /// 历史条目 / 书架记录共用的落盘字段。
  Map<String, dynamic> toFields() => {
    'playRouteOrigin': origin.wire,
    'playRouteId': routeId,
    'playRouteLabel': label,
    'playRouteUrl': url,
    'playRouteHeaders': headers,
    'playRouteEpisodeId': episodeId,
  };

  /// 从历史条目 / 书架记录读回；没有线路字段的老记录回 null
  /// （打开时走既有竞速/续播，不编造线路）。
  static PlayRouteRecord? fromFields(Map<dynamic, dynamic>? raw) {
    if (raw == null) return null;
    final routeId = normalizePlayRouteId(raw['playRouteId']?.toString() ?? '');
    final url = persistablePlayUrl(url: raw['playRouteUrl']?.toString() ?? '');
    if (routeId.isEmpty && url.isEmpty) return null;
    final origin =
        playRouteOriginFromWire(raw['playRouteOrigin']) ??
        classifyPlayRouteOrigin(
          routeId: routeId,
          source: raw['source']?.toString() ?? '',
        );
    return PlayRouteRecord(
      origin: origin,
      routeId: routeId,
      label: raw['playRouteLabel']?.toString().trim() ?? '',
      url: url,
      headers: playRouteHeadersOf(raw['playRouteHeaders']),
      episodeId: raw['playRouteEpisodeId']?.toString().trim() ?? '',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PlayRouteRecord &&
      other.origin == origin &&
      other.routeId == routeId &&
      other.label == label &&
      other.url == url &&
      other.episodeId == episodeId &&
      other.headers.length == headers.length &&
      other.headers.entries.every((e) => headers[e.key] == e.value);

  @override
  int get hashCode => Object.hash(
    origin,
    routeId,
    label,
    url,
    episodeId,
    Object.hashAllUnordered(
      headers.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );

  @override
  String toString() => 'PlayRouteRecord(${origin.wire}, $routeId, $label)';
}

/// 集 id 里的线路名：引擎站集 id 形如 `<flag>\u0001<playId>`
/// （见 engine_site_content），flag 就是 vod_play_from 的线路
/// 名；没有分隔符的集 id 没有线路信息，回空串。
String playRouteIdOfEpisodeItemId(String itemId) {
  final sep = itemId.indexOf('\u0001');
  if (sep > 0) return itemId.substring(0, sep).trim();
  // 演员库全屏播放的集 id 就是线路池 id 本身（local-0 /
  // cloud-pan115 / dart-av01…），原样认作线路 id，内嵌与全
  // 屏共用一条历史时线路不被全屏进度冲掉。
  final id = normalizePlayRouteId(itemId);
  const linePrefixes = ['local-', 'cloud-', 'dart-', 'py-', 'xsite-'];
  for (final prefix in linePrefixes) {
    if (id.startsWith(prefix)) return id;
  }
  return '';
}

/// 集标题里的线路名前缀：多线路集名拼成 `线路-集名`，与集 id
/// 的 flag 同名；[routeId] 对不上前缀时回原标题。
String episodeNameWithoutRoute(String title, String routeId) {
  final name = title.trim();
  if (routeId.isEmpty) return name;
  final prefix = '$routeId-';
  return name.startsWith(prefix) ? name.substring(prefix.length).trim() : name;
}

/// 线路 id 里的站点身份：dart-av01 / py-xxx / xsite-xxx 的
/// 前缀后段就是站 id；认不出的形态（影视站 flag 线路名等）
/// 回空串——身份不明不许拿来判同站。
String playRouteSiteIdOf(String routeId) {
  final id = normalizePlayRouteId(routeId).trim().toLowerCase();
  for (final prefix in const ['dart-', 'py-', 'xsite-']) {
    if (id.startsWith(prefix) && id.length > prefix.length) {
      return id.substring(prefix.length);
    }
  }
  return '';
}

/// 在候选线路里挑保存的那条：先认原线路 id（缓存前缀剥掉后
/// 比、来源须一致），原线路不在了只在**同来源且同站/同网
/// 盘**里退，绝不跨来源串线、也不在同来源里串站（D31：旧
/// 口径在线存的 AV01 没了就退第一条在线 123AV，等于换了个
/// 站播；网盘存的 115 没了退 PikPak 同理）。本地线路同属
/// 本地库池，序号漂移可退第一条本地。退无可退回 -1，调用
/// 方走既有竞速/池序。
int pickSavedPlayRouteIndex(
  List<PlayRouteRecord> candidates,
  PlayRouteRecord? saved,
) {
  if (saved == null || saved.isEmpty) return -1;
  for (var i = 0; i < candidates.length; i++) {
    if (candidates[i].origin == saved.origin &&
        normalizePlayRouteId(candidates[i].routeId) == saved.routeId) {
      return i;
    }
  }
  for (var i = 0; i < candidates.length; i++) {
    final candidate = candidates[i];
    if (candidate.origin != saved.origin) continue;
    switch (saved.origin) {
      case PlayRouteOrigin.local:
        return i;
      case PlayRouteOrigin.cloud:
        final provider = cloudProviderOfPlayLine(routeId: saved.routeId);
        if (provider.isNotEmpty &&
            cloudProviderOfPlayLine(routeId: candidate.routeId) == provider) {
          return i;
        }
      case PlayRouteOrigin.online:
        final site = playRouteSiteIdOf(saved.routeId);
        if (site.isNotEmpty &&
            playRouteSiteIdOf(candidate.routeId) == site) {
          return i;
        }
        // id 形态变了但展示名还是同一站：认名字同站。
        if (saved.label.trim().isNotEmpty &&
            candidate.label.trim() == saved.label.trim()) {
          return i;
        }
    }
  }
  return -1;
}

/// 影视站详情续播的线路兜底：历史集 id 在当前集表里对不上
/// （线路改名/集 id 换形）时，按保存线路找同一集——先认
/// 「同线路 + 同集名」，再认「同线路 + 同序号位置」，只在
/// 保存线路内找，不串到别的线路同名集。找不到回 null。
int? resumeEpisodeIndexForSavedRoute({
  required List<Chapter> episodes,
  required PlayRouteRecord? saved,
  String savedEpisodeTitle = '',
  int? savedEpisodeIndex,
}) {
  if (saved == null || saved.isEmpty || episodes.isEmpty) return null;
  final routeOf = [
    for (final episode in episodes) playRouteIdOfEpisodeItemId(episode.itemId),
  ];
  final inRoute = [
    for (var i = 0; i < episodes.length; i++)
      if (routeOf[i] == saved.routeId) i,
  ];
  if (inRoute.isEmpty) return null;
  final wantName = episodeNameWithoutRoute(savedEpisodeTitle, saved.routeId);
  if (wantName.isNotEmpty) {
    for (final i in inRoute) {
      if (episodeNameWithoutRoute(episodes[i].title, saved.routeId) ==
          wantName) {
        return i;
      }
    }
  }
  // 集名对不上：按保存下标在全表的位置换算成线路内序号
  // （多线路集表按线路分组排列时，保存下标落在哪条线路的
  // 第几集，当前同线路就取第几集），越界钳到线路末集。
  if (savedEpisodeIndex != null && savedEpisodeIndex >= 0) {
    var ordinal = 0;
    for (var i = 0; i < episodes.length && i < savedEpisodeIndex; i++) {
      if (routeOf[i] == saved.routeId) ordinal++;
    }
    if (ordinal < inRoute.length) return inRoute[ordinal];
    return inRoute.last;
  }
  return inRoute.first;
}

/// 库内直链判定：http(s) 直达地址（m3u8/mp4 等）才算本地直
/// 链；磁力与站内相对地址不算（磁力走网盘离线链，不冒充本
/// 地直链抢首选）。
bool isDirectPlayUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return false;
  return uri.scheme == 'http' || uri.scheme == 'https';
}
