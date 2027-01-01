import 'dart:async';

import '../services/fixad_m3u8.dart' show FixAdService;
import '../services/local_media_proxy.dart'
    show
        LocalMediaProxy,
        isMissavShieldCdnUrl,
        missavShieldHeaders,
        isGetAvCdnUrl,
        getAvCdnHeaders;
import '../services/play_route_save.dart' show isDirectPlayUrl;
import '../services/page_line_playback.dart';
import 'actress_crosssite_probe.dart' show extractAvId;
import 'actress_library_db.dart' show ActressLibraryDbFallback;
import 'actress_models.dart' show actressCanonicalCode, avCodesMatch;
import 'actress_online_sources.dart'
    show
        ActressOnlineClient,
        ActressOnlineFetch,
        ActressOnlineSource,
        actressOnlineCardMatches,
        kActressLineSources;

/// 点播与演员库互通换链（2026-12-20 用户令）：点播区在线
/// 链接不能播、相同番号演员库数据库有，按番号查库内线路
/// 续播；演员库本地数据库线路失效，在线搜索同番号线路续
/// 播。两边共用本服务取线，带原 Referer/Cookie/UA 头经
/// 本地代理加工，与点播同口径不裸链触发机器人拦截。

/// 一条互通备选线路（原始地址 + 原头，起播前走
/// [prepCrossPlayUrl] 加工）。
class CrossPlayLine {
  const CrossPlayLine({
    required this.label,
    required this.url,
    this.headers = const {},
  });

  final String label;
  final String url;
  final Map<String, String> headers;
}

/// 标题/集 id 里提番号；提不出回 null（无番号不互通，
/// 不拿别的片充数）。
String? crossPlayCode({required String title, String id = ''}) =>
    extractAvId(title: title, id: id);

typedef CrossDbHandle =
    Future<Map<String, dynamic>> Function(Map<String, dynamic> request);

String _rowUrl(Object? row) {
  if (row is Map) {
    return (row['url'] ?? row['play_url'] ?? row['playUrl'] ?? '')
        .toString()
        .trim();
  }
  return (row ?? '').toString().trim();
}

String _rowLabel(Object? row, int index) {
  if (row is Map) {
    final from = (row['play_from'] ?? row['playFrom'] ?? row['from'] ?? '')
        .toString()
        .trim();
    if (from.isNotEmpty) return '本地数据库 · $from';
  }
  return '本地数据库 · 线路${index + 1}';
}

/// 按番号查演员库数据库全部直链线路（搜索命中同番号作品
/// 后取详情 playUrls，逐条成线、同址去重）。库里没有 /
/// 查询失败回空表，不抛。
Future<List<CrossPlayLine>> actressDbCrossLines(
  String code, {
  CrossDbHandle? handle,
}) async {
  final run = handle ?? ActressLibraryDbFallback.shared.handle;
  try {
    final search = await run({
      'op': 'search',
      'q': code,
      'page': 1,
    }).timeout(const Duration(seconds: 20));
    if (search['ok'] != true) return const [];
    String? vodId;
    for (final row in (search['items'] as List? ?? const [])) {
      if (row is! Map) continue;
      final id = (row['vodId'] ?? row['vod_id'] ?? '').toString();
      final title = (row['title'] ?? row['vod_name'] ?? '').toString();
      if (avCodesMatch(id, code) ||
          avCodesMatch(extractAvId(title: title) ?? '', code)) {
        vodId = id;
        break;
      }
    }
    if (vodId == null || vodId.isEmpty) return const [];
    final detail = await run({
      'op': 'detail',
      'vodId': vodId,
    }).timeout(const Duration(seconds: 20));
    if (detail['ok'] != true || detail['item'] is! Map) return const [];
    final item = Map<String, dynamic>.from(detail['item'] as Map);
    final lines = <CrossPlayLine>[];
    final seen = <String>{};
    final rows = item['playUrls'] as List? ?? const [];
    for (var i = 0; i < rows.length; i++) {
      final url = _rowUrl(rows[i]);
      if ((!isDirectPlayUrl(url) && !isPageLineUrl(url)) ||
          !seen.add(url)) {
        continue;
      }
      lines.add(CrossPlayLine(label: _rowLabel(rows[i], i), url: url));
    }
    return lines;
  } catch (_) {
    return const [];
  }
}

/// 在线搜索同番号线路（123AV/PH/Jable/18AV 竞速源同表）：
/// 逐源按番号搜、命中同番号卡才取流，带源回的头。单源
/// 失败只弃该源，全部失败回空表，不抛。
Future<List<CrossPlayLine>> onlineCrossLines(
  String code, {
  List<ActressOnlineSource> sources = kActressLineSources,
  ActressOnlineFetch? fetch,
}) async {
  final get = fetch ?? ActressOnlineClient().get;
  final results = await Future.wait([
    for (final source in sources)
      () async {
        try {
          final cards = await source
              .fetchCards(
                primaryId: source.defaultPrimaryId,
                secondaryId: source.defaultSecondaryId,
                query: actressCanonicalCode(code),
                page: 1,
                fetch: get,
              )
              .timeout(const Duration(seconds: 30));
          for (final card in cards) {
            if (!actressOnlineCardMatches(
              source: source,
              card: card,
              code: code,
            )) {
              continue;
            }
            final play = await source
                .resolvePlay(card, fetch: get)
                .timeout(const Duration(seconds: 35));
            if (!isDirectPlayUrl(play.streamUrl)) return null;
            return CrossPlayLine(
              label: '在线 · ${source.label}',
              url: play.streamUrl,
              headers: play.headers,
            );
          }
        } catch (_) {
          // 单源被墙/超时只弃该源，其余源继续。
        }
        return null;
      }(),
  ]);
  final lines = <CrossPlayLine>[];
  final seen = <String>{};
  for (final line in results) {
    if (line != null && seen.add(line.url)) lines.add(line);
  }
  return lines;
}

/// 互通全集：数据库线路在前、在线搜索线路在后，同址去
/// 重。[excludeUrls] 是已试判死的地址，不再回锅。
Future<List<CrossPlayLine>> crossPlayLines(
  String code, {
  CrossDbHandle? handle,
  List<ActressOnlineSource> sources = kActressLineSources,
  ActressOnlineFetch? fetch,
  Set<String> excludeUrls = const {},
}) async {
  final db = await actressDbCrossLines(code, handle: handle);
  final online = await onlineCrossLines(code, sources: sources, fetch: fetch);
  final lines = <CrossPlayLine>[];
  final seen = {...excludeUrls};
  for (final line in [...db, ...online]) {
    if (seen.add(line.url)) lines.add(line);
  }
  return lines;
}

/// 起播地址加工（与演员库详情 _prepPlayUrl 同口径）：原
/// 线路 Referer/Cookie/UA 头经本地代理带上，surrit 盾
/// CDN 走中继头，去广告清洗同在此收口，不裸链直连。
Future<String> prepCrossPlayUrl(CrossPlayLine line) async {
  // 91三级长期线路存详情页/选集页地址，起播前现换签名链，
  // 带 UA+Referer 经本地代理播放。
  if (isPageLineUrl(line.url)) {
    final resolved = await resolvePageLinePlayUrl(line.url);
    if (resolved != null) {
      return LocalMediaProxy.instance.register(
        targetUrl: resolved,
        headers: pageLineHeaders(line.url),
      );
    }
  }
  if (isMissavShieldCdnUrl(line.url)) {
    return LocalMediaProxy.instance.register(
      targetUrl: line.url,
      headers: missavShieldHeaders(line.headers),
    );
  }
  if (isGetAvCdnUrl(line.url)) {
    return LocalMediaProxy.instance.register(
      targetUrl: line.url,
      headers: getAvCdnHeaders(),
    );
  }
  final cleaned = await FixAdService.instance.applyToUrl(
    line.url,
    line.headers,
    prewarmFirst: true,
  );
  if (cleaned != line.url) return cleaned;
  if (line.headers.isEmpty) return line.url;
  return LocalMediaProxy.instance.register(
    targetUrl: line.url,
    headers: line.headers,
  );
}
