// DS 二进制插件宿主桥载荷（用户 2026-12-23 截图令：三个模块
// 安装了应该在导航栏下面新增模块、小说在阅读那边显示、多聚
// 阅听打开不能阅读；短剧模块显示在短剧区）。
//
// 定根：多聚短剧/多聚阅听/聚多星前端点集/点章走 DS 宿主桥
// window.ds.openVod(payload) 把整部作品推给宿主原生播放/阅读，
// 本壳此前只把本地页塞进 WebView、没给桥，前端推送落空只剩
// 页内预览兜底（正文埋在千章目录尾巴下、橙色「阅读」只是
// 模式页签点了没反应），用户看就是「打开不能阅读」。本文件
// 解析 openVod 载荷并把 dlv:// 哨兵集解析回后端章节接口，
// 壳侧据此开番茄阅读器/漫画阅读器/听书/播放页。
import 'dart:convert';
import 'dart:io';

enum DsVodKind { novel, comic, audio, video }

class DsVodEpisode {
  const DsVodEpisode({required this.name, required this.url});

  final String name;
  final String url;
}

class DsVodPayload {
  const DsVodPayload({
    required this.vodId,
    required this.title,
    required this.cover,
    required this.remarks,
    required this.content,
    required this.playFrom,
    required this.episodes,
    required this.startIndex,
    required this.kind,
  });

  final String vodId;
  final String title;
  final String cover;
  final String remarks;
  final String content;
  final String playFrom;
  final List<DsVodEpisode> episodes;
  final int startIndex;
  final DsVodKind kind;
}

bool _isAudioUrl(String url) {
  final path = url.split('?').first.toLowerCase();
  return const [
    '.mp3',
    '.m4a',
    '.aac',
    '.flac',
    '.ogg',
    '.opus',
    '.wav',
  ].any(path.endsWith);
}

/// 解析 window.ds.openVod 的 JSON 载荷；形态不对回 null，
/// 不把坏载荷硬开成播放页。
DsVodPayload? parseDsVodPayload(String raw) {
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final map = Map<String, dynamic>.from(decoded);
  final rawEpisodes = map['episodes'];
  if (rawEpisodes is! List || rawEpisodes.isEmpty) return null;
  final episodes = <DsVodEpisode>[];
  for (final entry in rawEpisodes) {
    if (entry is! Map) continue;
    final name = '${entry['name'] ?? ''}'.trim();
    final url = '${entry['url'] ?? ''}'.trim();
    if (url.isEmpty) continue;
    episodes.add(
      DsVodEpisode(
        name: name.isEmpty ? '第${episodes.length + 1}集' : name,
        url: url,
      ),
    );
  }
  if (episodes.isEmpty) return null;
  var startIndex = (map['startIndex'] as num?)?.toInt() ?? -1;
  if (startIndex < 0 || startIndex >= episodes.length) {
    final mark = '${map['mark'] ?? map['initialEpisode'] ?? ''}'.trim();
    startIndex = episodes.indexWhere((e) => e.name == mark);
    if (startIndex < 0) startIndex = 0;
  }
  final format = '${map['format'] ?? ''}'.trim().toLowerCase();
  final vodId = '${map['vod_id'] ?? ''}'.trim();
  final firstUrl = episodes[startIndex].url;
  final kind = switch (format) {
    'novel' => DsVodKind.novel,
    'comic' => DsVodKind.comic,
    'audio' => DsVodKind.audio,
    _ =>
      firstUrl.startsWith('dlv://fq/') || firstUrl.startsWith('dlv://novel/')
          ? DsVodKind.novel
          : (vodId.startsWith('ting_') ||
                vodId.endsWith('_audio') ||
                _isAudioUrl(firstUrl) ||
                firstUrl.contains('/api/audio/stream') ||
                firstUrl.contains('/api/ting/stream'))
          ? DsVodKind.audio
          : DsVodKind.video,
  };
  return DsVodPayload(
    vodId: vodId,
    title: '${map['vod_name'] ?? ''}'.trim(),
    cover: '${map['vod_pic'] ?? ''}'.trim(),
    remarks: '${map['vod_remarks'] ?? ''}'.trim(),
    content: '${map['vod_content'] ?? ''}'.trim(),
    playFrom: '${map['vod_play_from'] ?? ''}'.trim(),
    episodes: episodes,
    startIndex: startIndex,
    kind: kind,
  );
}

/// dlv:// 哨兵集 → 后端章节接口地址（与前端 resolveSentinel/
/// resolveNovel 同口径）。不是哨兵回 null。
Uri? dsChapterApiUri(String backendOrigin, String episodeUrl) {
  final origin = backendOrigin.replaceAll(RegExp(r'/+$'), '');
  final fq = RegExp(r'^dlv://fq/(\d+)/(\d+)').firstMatch(episodeUrl.trim());
  if (fq != null) {
    return Uri.parse(
      '$origin/api/chapter?book_id=${fq.group(1)}&item_id=${fq.group(2)}',
    );
  }
  final novel = RegExp(
    r'^dlv://novel/([^/]+)/([^/]+)/([^/?#]+)',
  ).firstMatch(episodeUrl.trim());
  if (novel != null) {
    return Uri.parse(
      '$origin/api/novel/chapter?platform=${novel.group(1)}'
      '&book=${novel.group(2)}&id=${novel.group(3)}',
    );
  }
  return null;
}

class DsChapterContent {
  const DsChapterContent({
    required this.title,
    required this.text,
    required this.images,
  });

  final String title;
  final String text;
  final List<String> images;
}

/// 章节接口回包 → 正文/图集（fq 形态包在 chapter 里，novel
/// 形态平铺；锁定章把试读与锁定说明一起给，不装没锁）。
DsChapterContent parseDsChapterContent(Map<String, dynamic> json) {
  final raw = json['chapter'] is Map
      ? Map<String, dynamic>.from(json['chapter'] as Map)
      : json;
  final paragraphs = <String>[
    for (final p in (raw['paragraphs'] as List? ?? const []))
      if ('$p'.trim().isNotEmpty) '$p',
  ];
  var text = paragraphs.map((p) => '　　$p').join('\n');
  if (raw['locked'] == true) {
    final reason = '${raw['lock_reason'] ?? '锁定章节'}';
    text = '$text\n\n🔒 $reason：本插件只提供免费内容，付费章节请在官方渠道阅读。'.trim();
  }
  return DsChapterContent(
    title: '${raw['title'] ?? ''}',
    text: text,
    images: <String>[
      for (final u in (raw['images'] as List? ?? const []))
        if ('$u'.trim().isNotEmpty) '$u'.trim(),
    ],
  );
}

/// 拉一章正文/图集：哨兵走后端章节接口，novel:// 载荷直接解，
/// 其余形态抛中文错给阅读器提示，不把地址当正文铺出来。
Future<DsChapterContent> fetchDsChapter(
  String backendOrigin,
  String episodeUrl,
) async {
  final uri = dsChapterApiUri(backendOrigin, episodeUrl);
  if (uri == null) {
    throw StateError('这一章不是 DS 插件章节地址，无法取正文');
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(uri);
    final response = await request.close().timeout(const Duration(seconds: 30));
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode != 200) {
      throw StateError('章节接口 HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map) throw StateError('章节接口回包不对');
    final map = Map<String, dynamic>.from(decoded);
    if (map['ok'] == false) {
      throw StateError('${map['error'] ?? '章节取流失败'}');
    }
    final content = parseDsChapterContent(map);
    if (content.text.trim().isEmpty && content.images.isEmpty) {
      throw StateError('本章没有正文（上游可能暂时不可达）');
    }
    return content;
  } finally {
    client.close(force: true);
  }
}
