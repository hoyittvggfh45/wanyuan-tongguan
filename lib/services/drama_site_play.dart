import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../actress/actress_library_db.dart' show ActressLibraryDbFallback;
import '../actress/actress_work_detail_page.dart' show ActressWorkDetailPage;
import '../cloud_drive/cloud_drive_client.dart';
import '../cloud_drive/cloud_drive_factory.dart';
import '../actress/actress_adapter_repository.dart' show XiuxianAppRepository;
import 'detail_related_items.dart' show detailRelatedActressPrefix;
import '../models/chapter_media.dart';
import '../models/media_item.dart';
import '../models/playlet_comment.dart';
import '../models/series_detail.dart';
import '../pages/engine_audio_page.dart';
import '../pages/engine_reading_detail_page.dart';
import '../pages/comic_reader_page.dart';
import '../pages/kernel_player_page.dart';
import '../pages/reader_page.dart';
import '../pages/search_page.dart';
import '../pages/series_detail_page.dart';
import '../pages/site_browse_page.dart';
import '../pages/site_verify_page.dart';
import 'site_id_utils.dart';
import 'bluray_iso.dart';
import 'drama_playback.dart';
import 'thunder_engine.dart';
import 'drama_site_content.dart';
import 'drama_site_search.dart';
import 'drama_sites.dart';
import 'engine_reading_store.dart';
import 'hgtv_content.dart';
import 'hongguo_danmaku.dart';
import 'hope_plugin.dart';
import 'site_cookie_store.dart';
import 'hongguo_seasons.dart';
import 'library_store.dart';
import 'listening_session.dart';
import 'midnight_gate.dart';
import 'play_route_save.dart';
import 'player_history.dart';
import 'player_kernel.dart';
import 'player_preferences.dart';
import 'playback_resume.dart';
import 'audio_history.dart';
import 'reader_history.dart';
import 'episode_source_cache.dart';
import 'drama_detail_cache.dart';
import 'local_media_proxy.dart';
import 'media_history_store.dart';
import 'nonvideo_play.dart';
import 'shelf_store.dart';
import 'shell_proxy_url.dart';
import 'source_registry.dart';

import 'package:fqapp/widgets/xp/xp_dialog.dart';

import 'token_signer.dart';
import 'web_sniff.dart';
import 'web_page_fetch.dart';

/// 外站剧集的详情与播放入口：只用原始站点的详情页与播放页。
/// 详情页拿目录与标题封面，播放页拿选集与取流；评论与底部信息
/// 外站没有，不去原站接口取，返回空页，避免把外站 id 送去原站查。
/// 外站取流预加载：当前集解析完后，后台预取后面两集的播放地址，
///
/// 切到下一集时先命中缓存，不再等一次接口；预取失败直接丢弃，
///
/// 不影响当前播放。解析结果进进程内全局缓存
/// （DramaPlaySourceCache，键是站 + 视频 + 集，成功才缓存，10 分钟
/// 过期）：切到别的站、再切回来也不重新解析；退出进程即清空，不落盘。
/// 外来壳代理地址判定（可单测）：回环 host + 路径含 proxy，且不是
/// 本代理自己的会话地址（本代理地址也回环，但 owns 判定在前）。
bool isForeignProxyUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  if (uri.host != '127.0.0.1' && uri.host != 'localhost') return false;
  if (!uri.path.contains('proxy')) return false;
  return !LocalMediaProxy.instance.owns(url);
}

/// 外来壳代理地址解包（可单测）：从 127.0.0.1:9978/proxy 这类外壳代理
/// 地址里取出真正的上游地址；取不出（查询是不透明令牌、只能由蜘蛛
/// 自己的 localProxy 解析）时回空，调用方改走蜘蛛 localProxy 会话。
/// 常见形态：?url=、?u=、?target=、?src=、?link=、?playUrl=（值已解码
/// 一次，双重编码的再解一次），以及整个查询串本身就是一条 urlencoded
/// 上游地址；查询里带的 header/headers（JSON 对象）一并取出。
/// 注意：本函数只看查询形态，不判定是不是外来代理地址；生产调用方
/// 先过 isForeignProxyUrl 再调它，避免把正常带 url 参数的接口误解包。
({String target, Map<String, String> headers})? unwrapForeignProxyUrl(
  String url,
) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.query.isEmpty) return null;
  String? candidate;
  for (final key in const [
    'url',
    'u',
    'target',
    'src',
    'link',
    'playUrl',
    'playurl',
  ]) {
    final value = uri.queryParameters[key];
    if (value != null && value.isNotEmpty) {
      candidate = value;
      break;
    }
  }
  candidate ??= uri.query;
  var decoded = candidate;
  for (var i = 0; i < 2; i++) {
    if (decoded.contains('%3A') ||
        decoded.contains('%2F') ||
        decoded.contains('%3a') ||
        decoded.contains('%2f')) {
      try {
        decoded = Uri.decodeFull(decoded);
      } catch (_) {
        break;
      }
    } else {
      break;
    }
  }
  if (!decoded.startsWith('http://') && !decoded.startsWith('https://')) {
    return null;
  }
  final headers = <String, String>{};
  for (final key in const ['header', 'headers']) {
    final raw = uri.queryParameters[key];
    if (raw == null || raw.isEmpty) continue;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is Map) {
        for (final entry in parsed.entries) {
          if (entry.value is String) {
            headers[entry.key.toString()] = entry.value as String;
          }
        }
      }
    } catch (_) {}
  }
  return (target: decoded, headers: headers);
}

/// 取流结果 → 播放器可播地址：逐条地址独立决策——外来壳代理地址先解包，
/// 解得出上游就走 /r/ 转发（带播放头与查询里的头，不再要求蜘蛛实现
/// localProxy）；解不出（不透明令牌）才走蜘蛛 localProxy 会话，蜘蛛没
/// 实现就报诚实错误；dict 头非空的直链经 /r/ 带上；其余直链原样。
/// 主地址与每个 variant 一起换，keyHex 与高度原样保留。
///
/// 混入验活的公开入口：推荐 feed 的混入取数在进卡前就要把已解析地址
/// 映射成播放器可直接用的地址（与详情页/播放页同一套映射，不另起逻辑）。
Future<DramaPlaySource> mapSitePlaySource(
  DramaSiteContentClient client,
  DramaPlaySource source,
) => _proxyIfNeeded(client, source);

/// Hope 站取流撞登录/CF 错时的浏览器登录重试（2026-12-27
/// 用户报 91Porn 无法播放定根：近 14 天影片站方游客锁死，
/// 模块抛登录错指去不存在的「我的›模組›浏览器验证」，壳里
/// 没接 account 登录，点哪部近期片都播不了）。打开 manifest
/// authUrl 登录页，收获 cookie+UA 经 account setCookies 回流
/// 模块后重试一次；非 Hope 站/非登录错/无 authUrl 原样抛。
bool _hopeLoginInFlight = false;

Future<DramaPlaySource> playSourceWithHopeLoginRetry(
  BuildContext context,
  DramaSiteContentClient client,
  DramaSiteEpisode episode,
) async {
  try {
    return await client.playSource(episode);
  } catch (error) {
    if (client is! HopeContentClient ||
        !HopeContentClient.isLoginOrChallengeError(error) ||
        _hopeLoginInFlight ||
        !context.mounted) {
      rethrow;
    }
    final authUrl = await client.authUrl();
    if (authUrl.isEmpty || !context.mounted) rethrow;
    _hopeLoginInFlight = true;
    try {
      final done = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => SiteVerifyPage(
            title: '本站登录',
            url: authUrl,
            hint: '本站近期影片需登录观看。在下面登录本站账号，'
                '完成后点右上角「完成验证」，回来自动重试播放。',
          ),
        ),
      );
      if (done != true) rethrow;
      final host = Uri.parse(authUrl).host;
      final cookie = await SiteCookieStore.cookieHeaderFor(host);
      final ua = await SiteCookieStore.userAgentFor(host);
      await client.applyBrowserLogin(cookie, ua);
    } finally {
      _hopeLoginInFlight = false;
    }
    return client.playSource(episode);
  }
}

/// 胶片带预览取流：详情 → 第一集 → playerContent，与详情页同一条链
/// （含 DramaPlaySourceCache 与头信息代理），不另起取流。folder 卡
/// （女优/分类目录）与无集条目回 null，胶片带保持海报。失败抛错由
/// 调用方降级，不在这里吞——胶片带要区分「试过失败」不再重试。
Future<DramaPlaySource?> resolveSitePreviewSource(
  String siteId,
  DramaSiteItem item,
) async {
  if (isGenericFolderDrillDown(item)) return null;
  final client = await SourceRegistry.instance.clientFor(siteId);
  if (client == null) return null;
  final detail = await client.detail(item.id);
  if (detail.episodes.isEmpty) return null;
  final episode = detail.episodes.first;
  final raw = await DramaPlaySourceCache.instance.resolve(
    siteId: siteId,
    seriesId: item.id,
    videoId: episode.videoId,
    loader: () => client.playSource(episode),
  );
  final source = await _proxyIfNeeded(client, raw);
  return source.url.isEmpty ? null : source;
}

/// id 同时是核心阅读站与内置短剧站（红果 hongguo：短剧站与
/// 红果听书撞名）。无明确阅读入口信号时按短剧视频走，阅读区
/// 入口靠 readingCore/preferReadingKind 明确信号认听书——
/// 2026-12-21 用户报红果怎么变成听书定根：分流只认 id，
/// 短剧区点红果卡被判 audio 进听书详情。
bool isVideoReadingIdCollision(String siteId) =>
    coreReadingSiteIds.contains(siteId) && shortDramaSiteIds.contains(siteId);

/// 内置源品类：`novel` / `comic` / `audio`，非阅读站回 null。
///
/// 自建源按 contentType 判；核心阅读站按 coreReadingKinds 判。影视站、
/// 网盘站、短剧站都回 null，走原来的视频详情与播放器。撞名 id
/// （红果）无阅读信号时回 null 走短剧，听书入口另有明确信号。
String? engineReadingKindOf(String siteId) {
  final entry = SourceRegistry.instance.customById(siteId);
  if (entry != null) {
    return switch (entry.contentType) {
      ContentType.novel => 'novel',
      ContentType.comic => 'comic',
      ContentType.audio => 'audio',
      // 音乐全删（2026-12-18）：music 源不再按听书进详情/播放器，
      // 打开入口另有硬拦（openDramaSiteItem/openDramaSitePlayback）。
      ContentType.music => null,
      _ => null,
    };
  }
  if (isVideoReadingIdCollision(siteId)) return null;
  return switch (coreReadingKinds[normalizeReadingSiteId(siteId)]) {
    'novel' => 'novel',
    'comic' => 'comic',
    'audio' => 'audio',
    _ => null,
  };
}

/// 内置听书源的一集 → 可播地址：走站自己的 playSource，再过头信息代理
/// （直链需要 Referer/UA 的站靠这层），取流结果仍由 DramaPlaySourceCache
/// 统一缓存 10 分钟。
Future<DramaPlaySource> engineAudioSourceOf(
  DramaSiteContentClient client,
  String siteId,
  String seriesId,
  Chapter chapter,
) async {
  final raw = await DramaPlaySourceCache.instance.resolve(
    siteId: siteId,
    seriesId: seriesId,
    videoId: chapter.itemId,
    loader: () => client.playSource(
      DramaSiteEpisode(
        videoId: chapter.itemId,
        title: chapter.title,
        seriesId: seriesId,
      ),
    ),
  );
  return _proxyIfNeeded(client, raw);
}

Future<DramaPlaySource> _proxyIfNeeded(
  DramaSiteContentClient client,
  DramaPlaySource source,
) async {
  final proxy = LocalMediaProxy.instance;
  // /h/ 会话懒注册：只有遇到解不出上游的外来代理地址时才建。
  String? sessionUrl;
  Future<String> handlerSessionUrl() async {
    if (sessionUrl != null) return sessionUrl!;
    if (client is! LocalProxyCapable) {
      throw StateError('该站未实现本地代理，无法转接壳代理地址');
    }
    final capable = client as LocalProxyCapable;
    sessionUrl = await proxy.registerHandler(
      handler: (requestUri) async {
        final result = await capable.localProxy(requestUri);
        if (result == null) {
          throw StateError('该站未实现本地代理');
        }
        return result;
      },
    );
    return sessionUrl!;
  }

  Future<String> mapOne(
    String rawUrl, {
    Map<String, String> extraHeaders = const {},
  }) async {
    var url = rawUrl.trim();
    // 变体自带头优先于主头表（多线路各带 Referer/Cookie）。
    var headers = {...source.headers, ...extraHeaders};
    // 导入 py/jar 蜘蛛 playerContent 回的非直链形态（2026-12-15
    // 用户刚导入的 py 详情有集、播放报「获取播放地址失败」）：
    // - `proxy://do=py&siteKey=…&u=…`：蜘蛛 proxyUrl() 生成的本地
    //   代理地址，封面路早已转接、播放路漏了——原样进内联播放器
    //   形态检查（只认 http/https）直接判死。走本站 localProxy
    //   /h/ 会话转接（不靠 siteKey 回查，本站上下文就在手边，
    //   没带 siteKey 的 proxy:// 也能接），查询串原样透传。
    final proxyQuery = proxySchemeQuery(url);
    if (proxyQuery != null) {
      final session = await handlerSessionUrl();
      return proxyQuery.isEmpty ? session : '$session?$proxyQuery';
    }
    // - 地址尾巴拼请求头（`;{Referer@…}` / `@Referer=` / `@headers=`）
    //   与协议相对地址 `//cdn/…`、裸域名：剥头进头表（经本地代理
    //   带上，playerContent 的 dict 头优先）、补 scheme。只认这几
    //   种形态才动，novel://、pics:// 单图以外的异形态原样放行。
    final lower = url.toLowerCase();
    final bareDomain = RegExp(
      r'^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}(:\d+)?/',
    ).hasMatch(url);
    if (url.startsWith('//') ||
        lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        bareDomain) {
      final split = splitPlayUrlHeaders(bareDomain ? 'https://$url' : url);
      url = split.url;
      if (split.headers.isNotEmpty) {
        headers = {...split.headers, ...headers};
      }
    }
    // 磁力/种子/ED2K/FTP/thunder/蓝光 ISO：点播进咱们播放器，
    // 转本地 Range 代理（不进直播区、不跳外部）。
    if (isThunderPlayableUrl(url)) {
      if (url.toLowerCase().endsWith('.iso')) {
        final path = url.startsWith('file://')
            ? Uri.parse(url).toFilePath()
            : url;
        return BlurayIso.mainFeaturePlayUrl(path);
      }
      return ThunderEngine.playUrl(url);
    }
    if (isForeignProxyUrl(url)) {
      final unwrapped = unwrapForeignProxyUrl(url);
      if (unwrapped != null) {
        final merged = {...unwrapped.headers, ...headers};
        return proxy.register(targetUrl: unwrapped.target, headers: merged);
      }
      final session = await handlerSessionUrl();
      final query = Uri.parse(url).query;
      return query.isEmpty ? session : '$session?$query';
    }
    if (url.startsWith('http') &&
        (headers.isNotEmpty ||
            isMissavShieldCdnUrl(url) ||
            TokenSigner.hasDescriptor(url))) {
      return proxy.register(targetUrl: url, headers: headers);
    }
    return url;
  }

  // 漫画 pics://：把每张图也过一遍 mapOne——站方给的 Referer/UA
  // （如 kuaikan）本来只存在 source.headers 里，之前 parsePicsUrls
  // 只取 url 把头丢光，PicsViewerPage 拿裸 URL 直连 CDN，遇防盗链
  // 就 403/限速。有头时 mapOne 把图包进本地代理 9978（头随会话存），
  // 无头时原样返回，行为不变。
  if (source.url.startsWith('pics://')) {
    final picUrls = parsePicsUrls(source.url);
    final mapped = <String>[];
    for (final picUrl in picUrls) {
      mapped.add(await mapOne(picUrl));
    }
    return DramaPlaySource(
      url: 'pics://${mapped.join('&&')}',
      keyHex: source.keyHex,
      headers: source.headers,
      forceMpv: source.forceMpv,
      originalUrl: source.originalUrl.isNotEmpty
          ? source.originalUrl
          : source.url,
    );
  }

  final mappedUrl = await mapOne(source.url);
  final variants = <DramaPlayVariant>[];
  for (final variant in source.variants) {
    variants.add(
      DramaPlayVariant(
        name: variant.name,
        url: await mapOne(variant.url, extraHeaders: variant.headers),
        keyHex: variant.keyHex,
        height: variant.height,
        headers: variant.headers,
      ),
    );
  }
  return DramaPlaySource(
    url: mappedUrl,
    keyHex: source.keyHex,
    headers: source.headers,
    variants: variants,
    forceMpv: source.forceMpv,
    originalUrl: source.originalUrl.isNotEmpty
        ? source.originalUrl
        : source.url,
  );
}

List<SourceEntry> engineSwitchCandidates(
  List<SourceEntry> entries, {
  Set<ContentType>? types,
}) {
  return [
    for (final entry in entries)
      if (entry.enabled &&
          (types == null || types.contains(entry.contentType)) &&
          (entry.kind == SourceKind.pyImport ||
              entry.kind == SourceKind.jarImport ||
              entry.kind == SourceKind.jsImport ||
              entry.kind == SourceKind.xbpqImport ||
              entry.kind == SourceKind.legadoImport ||
              entry.kind == SourceKind.wasmPlugin ||
              entry.kind == SourceKind.hopePlugin ||
              entry.kind == SourceKind.idjPlugin ||
              entry.extra['remoteConfigId'] != null))
        entry,
  ];
}

/// 换源目标形态：换源面已按品类筛候选（小说/漫画/听书），打开时把
/// 形态信号一并传下去。旧口径不传，混合源首章是 http 章节页时判成
/// video 进视频内核，阅读器与听书入口一起消失（2026-12-30 用户报
/// 换了其他书源就不能听书朗读）。
PlayUrlKind? engineSwitchPreferKind(Set<ContentType> types) {
  if (types.contains(ContentType.novel)) return PlayUrlKind.novel;
  if (types.contains(ContentType.comic)) return PlayUrlKind.pics;
  if (types.contains(ContentType.audio)) return PlayUrlKind.audio;
  return null;
}

class _SwitchHit {
  const _SwitchHit({
    required this.siteId,
    required this.siteName,
    required this.item,
  });

  final String siteId;
  final String siteName;
  final DramaSiteItem item;
}

Future<void> showEngineSourceSwitch(
  BuildContext context, {
  required String title,
  required int currentIndex,
  required String currentSiteId,
  Set<ContentType> types = const {ContentType.mixed},
  bool autoListen = false,
}) async {
  await MidnightGate.ensureLoaded();
  if (!context.mounted) return;
  final gateOpen = MidnightGate.activated.value;
  final candidates =
      engineSwitchCandidates(SourceRegistry.instance.custom, types: types)
          .where((entry) => entry.id != currentSiteId)
          .where((entry) => gateOpen || !MidnightGate.isAdultName(entry.name))
          .toList();
  final hits = await showDialog<List<_SwitchHit>>(
    context: context,
    builder: (dialogContext) => XpAlertDialog(
      title: const Text('换源'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.search),
              title: Text('原始版搜索：$title'),
              subtitle: const Text('去原始版（番茄）搜同名书'),
              onTap: () {
                Navigator.pop(dialogContext);
                Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => SearchPage(initialQuery: title),
                  ),
                );
              },
            ),
            const Divider(height: 1),
            Flexible(
              child: candidates.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: Text('没有其他可换源的导入站'),
                    )
                  : FutureBuilder<List<_SwitchHit>>(
                      future: Future.wait(
                        candidates.map((entry) async {
                          try {
                            final client = await SourceRegistry.instance
                                .clientFor(entry.id);
                            if (client == null) return null;
                            final results = await client
                                .search(title)
                                .timeout(const Duration(seconds: 15));
                            if (results.isEmpty) return null;
                            return _SwitchHit(
                              siteId: entry.id,
                              siteName: entry.name,
                              item: results.first,
                            );
                          } catch (_) {
                            return null;
                          }
                        }),
                      ).then((rows) => rows.whereType<_SwitchHit>().toList()),
                      builder: (context, snapshot) {
                        if (!snapshot.hasData) {
                          return const SizedBox(
                            height: 120,
                            child: Center(child: CircularProgressIndicator()),
                          );
                        }
                        final rows = snapshot.data!;
                        if (rows.isEmpty) {
                          return const Text('其他站没有搜到同名内容');
                        }
                        return ListView.builder(
                          shrinkWrap: true,
                          itemCount: rows.length,
                          itemBuilder: (_, i) {
                            final hit = rows[i];
                            return ListTile(
                              title: Text(hit.item.title),
                              subtitle: Text(hit.siteName),
                              onTap: () => Navigator.pop(dialogContext, [hit]),
                            );
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    ),
  );
  if (hits == null || hits.isEmpty) return;
  final picked = hits.first;
  if (!context.mounted) return;
  await openDramaSitePlayback(
    context,
    siteId: picked.siteId,
    seriesId: picked.item.id,
    title: picked.item.title,
    cover: picked.item.cover,
    startIndex: currentIndex,
    preferKind: engineSwitchPreferKind(types),
    autoListen: autoListen,
  );
}

/// 站内条目（书架 / 历史里存下来的）解析结果：站 id + 书目 id。
class EngineItemRef {
  const EngineItemRef({required this.siteId, required this.seriesId});

  final String siteId;
  final String seriesId;

  /// 品类：听书站出音频，漫画站出图，小说站出文字。缺省按站点登记表判，
  /// 判不出来就当小说（阅读器本身对纯文本能兜）。
  String get bookId => 'engine:$siteId:$seriesId';
}

/// 把书架 / 历史里的站内条目解析成「站 id + 书目 id」。
///
/// 老版本存下来的条目字段不全，几种坏形态都要兜住：
/// - `source` 是 `engine:<站>`、`id` 是 `engine:<站>:<书>`（正常形态）；
/// - `seriesId` 丢了，只能从 `id` 里拆；
/// - `source` 整个丢了，只剩 `id` 里带 `engine:`；
/// - `source` 被写成 `engine:<站>:<书>`（站里带冒号的老写法）。
///
/// 返回 null 表示这条不是站内条目，或者拆不出书目——交给原来的番茄详情页
/// 逻辑处理，不在这里乱开。
EngineItemRef? engineItemRef(MediaItem item) {
  var source = unscopedEngineId(item.source);
  // 书架老坏记录 id 带历史作用域前缀（audio:engine:…）：剥掉再认站，
  // 存量条目不用删了重加也能点开（2026-12-16 飞卢听书实报）。
  final id = unscopedEngineId(item.id);
  if (!source.startsWith('engine:')) {
    if (!id.startsWith('engine:')) return null;
    source = id;
  }
  final rest = source.substring('engine:'.length);
  if (rest.isEmpty) return null;
  // source 是纯站形（engine:<站>）且 id 以它为前缀时，站 id 整段
  // 就是 rest——jar:<资产>:<类名>、plugin:jar:… 这类多段站 id
  // 不许按冒号截断（2026-12-15 全区检查：飞卢听书收藏/续听
  // 解析成 siteId='jar' 重开必坏，插件区行同坏）。
  if (id.startsWith('$source:')) {
    final seriesId = unscopedEngineId(item.seriesId ?? '').isNotEmpty
        ? item.seriesId!.trim()
        : id.substring(source.length + 1).trim();
    if (seriesId.isEmpty || seriesId.startsWith('engine:')) return null;
    return EngineItemRef(siteId: rest.trim(), seriesId: seriesId);
  }
  final parts = rest.split(':');
  // 只剩整串时按已知站 id 形态数段：cloud/localdb 两段、
  // jar 三段、plugin: 后接 seed_ 两段 / jar 四段，其余一段。
  // 此前只认 cloud/localdb 两段，网盘收藏解析成 siteId='cloud'
  // （12.92 定根），jar/plugin 形同理截断（本批补齐）。
  int siteSegments() {
    if (parts.length < 2 || parts[1].trim().isEmpty) return 1;
    switch (parts.first) {
      case 'cloud':
      case 'localdb':
        return 2;
      case 'jar':
        return parts.length > 2 && parts[2].trim().isNotEmpty ? 3 : 1;
      case 'plugin':
        if (parts[1] == 'jar') {
          return parts.length > 3 && parts[3].trim().isNotEmpty ? 4 : 1;
        }
        return 2;
      default:
        return 1;
    }
  }

  final segments = siteSegments();
  final siteId = parts.take(segments).map((part) => part.trim()).join(':');
  if (siteId.isEmpty) return null;
  var seriesId = unscopedEngineId(item.seriesId ?? '');
  final restParts = parts.sublist(segments);
  if (seriesId.isEmpty && restParts.isNotEmpty) {
    seriesId = restParts.join(':').trim();
  }
  if (seriesId.isEmpty) {
    final prefix = 'engine:$siteId:';
    if (id.startsWith(prefix) && id.length > prefix.length) {
      seriesId = id.substring(prefix.length).trim();
    }
  }
  // 网盘历史自动入架形：id 就是 dramaId 本形 `<网盘>:<文件id>`，
  // seriesId 丢了时 id 本身就是书目 id。
  if (seriesId.isEmpty &&
      siteId.startsWith('cloud:') &&
      id.startsWith('${siteId.substring(6)}:')) {
    seriesId = id;
  }
  // 拆出来的还是带前缀的整串，说明这门就没书目，别拿它去请求上游。
  if (seriesId.isEmpty || seriesId.startsWith('engine:')) return null;
  return EngineItemRef(siteId: siteId, seriesId: seriesId);
}

/// 添加源（小说/漫画/听书）记忆播放的章节定位（纯函数，可单测）：
/// 历史 chapterId 先认（目录变过下标会漂），认不到再认 episode 下标；
/// 都对不上回 -1。听书历史另有 resumeAudioChapterIndex 同口径。
int engineHistoryChapterIndex(
  Map<String, dynamic>? saved,
  List<Chapter> chapters,
) {
  if (saved == null || chapters.isEmpty) return -1;
  final chapterId = saved['chapterId']?.toString();
  if (chapterId != null && chapterId.isNotEmpty) {
    final byId = chapters.indexWhere((c) => c.itemId == chapterId);
    if (byId >= 0) return byId;
  }
  final episode = num.tryParse(saved['episode']?.toString() ?? '');
  if (episode != null && episode.isFinite) {
    return episode.toInt().clamp(0, chapters.length - 1).toInt();
  }
  return -1;
}

/// 书架 / 历史点站内条目：带着上次看到第几集（章）直接进对应品类的播放页
/// （听书→番茄听书播放器、漫画→看图、小说→阅读器）。
///
/// 以前这里没兜住 `seriesId` 丢字段的老条目，会把 `engine:站:书` 整串当
/// 书目 id 送去上游，结果要么报「目录加载失败」，要么掉进番茄详情页报
/// 「小说不存在」。
Future<void> openEngineShelfItem(
  BuildContext context,
  MediaItem item, {
  EngineItemRef? ref,
  PlayUrlKind? preferKind,
}) async {
  final resolved = ref ?? engineItemRef(item);
  if (resolved == null) return;
  final startIndex = await EngineReadingStore.instance.lastIndex(
    resolved.siteId,
    resolved.seriesId,
  );
  if (!context.mounted) return;
  await openDramaSitePlayback(
    context,
    siteId: resolved.siteId,
    seriesId: resolved.seriesId,
    title: item.title,
    cover: item.cover,
    startIndex: startIndex,
    preferKind: preferKind,
    resumeFromHistory: true,
    // 书架保存的播放线路带进详情：按原来源原线路续播。
    savedRoute: item.playRouteId.isEmpty && item.playRouteUrl.isEmpty
        ? null
        : PlayRouteRecord(
            origin:
                playRouteOriginFromWire(item.playRouteOrigin) ??
                classifyPlayRouteOrigin(
                  routeId: item.playRouteId,
                  source: item.source,
                ),
            routeId: normalizePlayRouteId(item.playRouteId),
            label: item.playRouteLabel,
            // 保存的站点实际链接带进播放：直接播这条，不重新
            // 取流（站点列表能播、书架打开被盾拦的定根修复）。
            url: item.playRouteUrl,
            headers: item.playRouteHeaders,
            episodeId: item.episodeId ?? '',
          ),
  );
}

/// 打开阅读/播放页的统一入口。
///
/// 书架、收听历史里存下来的站 id 可能是旧拼写（见
/// [normalizeReadingSiteId]），进这里先归一一次；归一后的 id 查不到
/// 任何站点时，说明这条记录来自早于核心站表的老版本，无法再对上游取
/// 目录——直接明说，不落到番茄详情页报一句「目录加载失败」。
Future<void> openDramaSitePlayback(
  BuildContext context, {
  required String siteId,
  required String seriesId,
  required String title,
  required String cover,
  Map<String, String> coverHeaders = const {},
  List<Chapter>? episodes,
  int startIndex = 0,
  SeriesDetail? initialDetail,
  PlayUrlKind? preferKind,
  bool resumeFromHistory = false,
  bool autoListen = false,
  bool openFullScreen = false,
  bool popOnFullscreenExit = false,
  PlayRouteRecord? savedRoute,
}) {
  // 自建源按登记表里的 id 原样用（用户自己起的 id 可能跟内置站只差
  // 一个字母，不能被归一改写成内置站）；只有登记表里已经没有的 id 才
  // 按核心站表归一。
  final resolvedSiteId = SourceRegistry.instance.customById(siteId) != null
      ? siteId
      : normalizeReadingSiteId(siteId);
  // 音乐全删硬拦（2026-12-18 用户报删了又添加回来）：存量书架/
  // 历史/搜索残留点到 music 站也不再打开，不落视频详情冒充。
  if (SourceRegistry.instance.customById(resolvedSiteId)?.contentType ==
      ContentType.music) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('音乐已删除，该站不再打开')));
    return Future<void>.value();
  }
  return _openDramaSitePlayback(
    context,
    siteId: resolvedSiteId,
    seriesId: seriesId,
    title: title,
    cover: cover,
    coverHeaders: coverHeaders,
    episodes: episodes,
    startIndex: startIndex,
    initialDetail: initialDetail,
    preferKind: preferKind,
    resumeFromHistory: resumeFromHistory,
    autoListen: autoListen,
    openFullScreen: openFullScreen,
    popOnFullscreenExit: popOnFullscreenExit,
    savedRoute: savedRoute,
  );
}

Future<void> _openDramaSitePlayback(
  BuildContext context, {
  required String siteId,
  required String seriesId,
  required String title,
  required String cover,
  Map<String, String> coverHeaders = const {},
  List<Chapter>? episodes,
  int startIndex = 0,
  SeriesDetail? initialDetail,
  PlayUrlKind? preferKind,
  bool resumeFromHistory = false,
  bool autoListen = false,
  bool openFullScreen = false,
  bool popOnFullscreenExit = false,
  PlayRouteRecord? savedRoute,
}) async {
  // 影视区看片扣费：只对影视区成人站收（短剧站一律不扣，判据与影视区共用
  // 同一份短剧判据）。扣费点在进详情页，每部 20 元宝、不分档；
  // 这里是补扣口：详情页扣过的片子再点播不重复扣（同一把已扣判断），
  // 绕过详情页直接开播的（比如跨站搜到同名内容直接切过来），在开播
  // 时补扣同一笔 20 元宝。余额不足播不了，提示差多少、去哪赚元宝。
  final playSiteEntry = SourceRegistry.instance.customById(siteId);
  final playSiteName = playSiteEntry?.name.isNotEmpty == true
      ? playSiteEntry!.name
      : (allDramaSites.any((site) => site.id == siteId)
            ? dramaSiteById(siteId).name
            : siteId);
  final isFilmSite = !isShortDramaSite(
    adultSiteIdForUnifiedId(siteId),
    playSiteName,
  );
  // 先确认来源站还在（客户端能不能建）。
  // 2026-12-06 用户实报「书架收藏了也不能播放 / 该站源当前不可用」：
  // 收藏里存的站被下架、规则被删、或者旧版本存下来的站 id 已经不认了，
  // 这条链以前只弹一句「该站源当前不可用」就结束——收藏还在，点开什么都
  // 播不了。现在按标题去还能用的影视站里找同名，找到就在那边播。
  // 放在扣费之前：换站播是另一个 siteId/seriesId，先扣一次会重复收元宝。
  final client = await SourceRegistry.instance.clientFor(siteId);
  if (!context.mounted) return;
  if (client == null && savedRoute != null && savedRoute.hasSavedUrl) {
    // 来源站已不可用但书架保存了当时站点链接：直接播保存
    // 链接，不按标题去别的站重新搜索。
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => KernelPlayerPage(
          bookId: seriesId,
          sourceScopeId: siteId,
          kind: isFilmSite ? 'film' : 'video',
          title: title,
          cover: cover,
          eps: [
            Chapter(
              itemId: savedRoute.episodeId.isEmpty
                  ? 'saved'
                  : savedRoute.episodeId,
              title: title,
              volumeName: '',
            ),
          ],
          startIndex: 0,
          shortSeries: true,
          contentLoader: (_) async => DramaPlaySource(
            url: savedRoute.url,
            headers: savedRoute.headers,
          ).toResponse(),
        ),
      ),
    );
    return;
  }
  if (client == null) {
    // 来源站整个从登记表里消失了（旧版本收藏、规则被删、站被下架）也算
    // 播不了：这种站连客户端都建不出来，按标题去找还能用的影视站是唯一
    // 出路，不能因为站名判不出是不是影视就干弹一句「不可用」。
    final goneFromRegistry = playSiteEntry == null;
    if ((isFilmSite || goneFromRegistry) &&
        await _playSameTitleOnOtherSite(context, title)) {
      return;
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('这条收藏的来源站已经不可用了，按标题也没在别的站找到同名片子')),
    );
    return;
  }
  final entry = SourceRegistry.instance.customById(siteId);
  // 播放页收藏与详情页收藏同规则：按站点登记的内容类型定架子，
  // 未登记的站按当前内容定（视频 video、音频 audio）。
  String shelfKind(String fallback) => entry == null
      ? fallback
      : engineShelfKindFor(
          entry.contentType,
          siteId: siteId,
          siteName: entry.name,
        );
  DramaSiteDetail? cachedDetail;
  Future<DramaSiteDetail> loadSiteDetail() async {
    final ready = cachedDetail;
    if (ready != null) return ready;
    // 目录短缓存：同一本书几分钟内被反复点开（退出再进、切源回来）时
    // 直接复用，不再每次都打一次上游 detail —— 这是「点开反应慢」
    // 里最常撞上的那一步（小说站一本整章节表就要几秒）。
    final loaded = await DramaSiteDetailCache.instance.resolve(
      siteId: siteId,
      seriesId: seriesId,
      loader: () => client.detail(seriesId),
    );
    cachedDetail = loaded;
    return loaded;
  }

  var resolvedEpisodes = episodes;
  // 落盘目录优先（2026-12-05 用户再报「书架保存的打开还是慢」）：上次取
  // 到的章节表已经存在本地时，点开立刻开页，不再站在原地点着转圈等整本
  // 章节表。上游刷新改到开页之后在后台跑（[DramaSiteDetailCache.revalidate]），
  // 拿回新章节表就直接覆盖缓存，下次点开就是最新的。
  if (resolvedEpisodes == null) {
    final snapshot = DramaSiteDetailCache.instance.peek(
      siteId: siteId,
      seriesId: seriesId,
    );
    if (snapshot != null) {
      cachedDetail = snapshot;
      resolvedEpisodes = [
        for (final episode in snapshot.episodes)
          Chapter(
            itemId: episode.videoId,
            title: episode.title,
            volumeName: '',
          ),
      ];
      DramaSiteDetailCache.instance.revalidate(
        siteId: siteId,
        seriesId: seriesId,
        loader: () => client.detail(seriesId),
      );
    }
  }
  if (resolvedEpisodes == null) {
    try {
      final loaded = await loadSiteDetail();
      resolvedEpisodes = [
        for (final episode in loaded.episodes)
          Chapter(
            itemId: episode.videoId,
            title: episode.title,
            volumeName: '',
          ),
      ];
    } catch (error) {
      // 目录拉不到（站点被盾拦等）但书架保存了实际链接：
      // 用保存链接单集兜底直接播，不重新搜索。
      if (savedRoute != null && savedRoute.hasSavedUrl) {
        resolvedEpisodes = [
          Chapter(
            itemId: savedRoute.episodeId.isEmpty
                ? 'saved'
                : savedRoute.episodeId,
            title: title,
            volumeName: '',
          ),
        ];
      } else {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '目录加载失败：${error is StateError ? error.message : error}',
              ),
            ),
          );
        }
        return;
      }
    }
  }
  if (resolvedEpisodes.isEmpty &&
      savedRoute != null &&
      savedRoute.hasSavedUrl) {
    resolvedEpisodes = [
      Chapter(
        itemId: savedRoute.episodeId.isEmpty ? 'saved' : savedRoute.episodeId,
        title: title,
        volumeName: '',
      ),
    ];
  }
  if (resolvedEpisodes.isEmpty) {
    // 静默返回 = 用户点了没反应，看着像「书架打不开」。明说一句。
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这本从站点拉回来是空目录，换一个源再试')));
    }
    return;
  }
  final safeIndex = startIndex.clamp(0, resolvedEpisodes.length - 1);
  final chapters = resolvedEpisodes;

  // 封面回填：进来时没封面（搜索/书架老条目）而详情已经为目录
  // 拉过时，用详情封面+头，不再整页占位；没拉过详情不为封面
  // 单独等一次上游（详情页进来那条路已回填）。
  var effectiveCover = cover;
  var effectiveCoverHeaders = coverHeaders;
  final detailForCover = cachedDetail;
  if (detailForCover != null) {
    if (effectiveCover.isEmpty) effectiveCover = detailForCover.cover;
    if (effectiveCoverHeaders.isEmpty) {
      effectiveCoverHeaders = detailForCover.picHeaders;
    }
  }

  Future<DramaPlaySource> resolveSource(Chapter chapter) async {
    // 保存的站点链接直接播（只对保存的那一集）：不走站点
    // 取流、不重新搜索，站点此刻被盾拦也不影响这一集；
    // 切到别的集照常取流。
    final saved = savedRoute;
    if (saved != null &&
        saved.hasSavedUrl &&
        (saved.episodeId.isEmpty || saved.episodeId == chapter.itemId)) {
      return DramaPlaySource(url: saved.url, headers: saved.headers);
    }
    final episode = DramaSiteEpisode(
      videoId: chapter.itemId,
      title: chapter.title,
      seriesId: seriesId,
    );
    // 解析结果跨页缓存（站 + 视频 + 集）：切到别的站、再切回来时，
    // openDramaSitePlayback 会重建、但缓存是进程内全局的，命中就不
    // 再跑 client.playSource；只缓存解析成功的原始地址，代理映射与
    // 头信息每次都重走 _proxyIfNeeded，不会丢。
    final raw = await DramaPlaySourceCache.instance.resolve(
      siteId: siteId,
      seriesId: seriesId,
      videoId: episode.videoId,
      // Hope 站登录锁（91Porn 近期片）弹站方登录页回流重试。
      loader: () => playSourceWithHopeLoginRetry(context, client, episode),
    );
    if (raw.url.isEmpty) throw StateError('取流回空址');
    final source = await _proxyIfNeeded(client, raw);
    // 下 2 集预取的下标直接用已拿到的目录（chapters）：之前这里
    // 又调了一次 loadSiteDetail()，详情页进来时目录明明已经传进
    // 来了（episodes 参数），等于每打开一本书就把目录（小说站是整
    // 本书的章节表）白抓一遍。loadSiteDetail 只在没传目录时才走。
    final found = chapters.indexWhere((c) => c.itemId == episode.videoId);
    if (found >= 0) {
      for (var i = 1; i <= 2; i++) {
        final next = found + i;
        if (next >= chapters.length) break;
        final nextChapter = chapters[next];
        final nextEpisode = DramaSiteEpisode(
          videoId: nextChapter.itemId,
          title: nextChapter.title,
          seriesId: seriesId,
        );
        DramaPlaySourceCache.instance.prefetch(
          siteId: siteId,
          seriesId: seriesId,
          videoId: nextEpisode.videoId,
          loader: () => client.playSource(nextEpisode),
        );
      }
    }
    return source;
  }

  void saveIndex(int index) {
    unawaited(EngineReadingStore.instance.saveIndex(siteId, seriesId, index));
  }

  void addToShelf({String kind = 'book'}) {
    final item = MediaItem(
      id: 'engine:$siteId:$seriesId',
      title: title,
      cover: effectiveCover,
      coverHeaders: effectiveCoverHeaders,
      author: '',
      badge: siteId.startsWith('localdb:') ? '本地库' : '',
      ep: '',
      kind: kind,
      source: 'engine:$siteId',
      seriesId: seriesId,
      episodeId: savedRoute?.episodeId.isEmpty ?? true
          ? null
          : savedRoute!.episodeId,
      playRouteOrigin: savedRoute?.origin.wire ?? '',
      playRouteId: savedRoute?.routeId ?? '',
      playRouteLabel: savedRoute?.label ?? '',
      playRouteUrl: savedRoute?.url ?? '',
      playRouteHeaders: savedRoute?.headers ?? const {},
    );
    unawaited(
      ShelfStore.instance.add(item).then((_) {
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('已加入书架')));
        }
      }),
    );
  }

  // F3 兜底分流接线（回贴游戏版 12.7 ce5ce89）：形态判成 video 时
  // 按登记类型改判（纯函数 adaptPlayKindForEntry 在
  // nonvideo_play.dart）。只在出口做——DramaPlaySourceCache 里仍存
  // 原始地址，逐章重走同口径；核心站/未登记站 entry 为空、
  // registeredType 为 null，行为与改前一致。新底适配一处：重组
  // DramaPlaySource 时多带 subs（外挂字幕，新底新增字段，不丢）。
  final registeredType = registeredPlayTypeFor(entry?.contentType);
  Future<({PlayUrlKind kind, DramaPlaySource source})> resolveAdapted(
    Chapter chapter,
  ) async {
    // 阅读形态明确（入口偏好或登记类型）时，playerContent 回
    // parse=1 章节页/报错壳解析也不判死：抓章节页抽正文/图集
    // （2026-12-20 小说区 py 直接不支持小说阅读定根）。章节页
    // 地址从集 id 的 playId 段取，取不到再用取流回的 http 地址。
    final wantKind =
        preferKind ??
        switch (registeredType) {
          RegisteredPlayType.novel => PlayUrlKind.novel,
          RegisteredPlayType.comic => PlayUrlKind.pics,
          _ => switch (engineReadingKindOf(siteId)) {
            'novel' => PlayUrlKind.novel,
            'comic' => PlayUrlKind.pics,
            _ => null,
          },
        };
    Future<({PlayUrlKind kind, DramaPlaySource source})?> fromPage(
      String pageUrl,
      Map<String, String> headers,
    ) async {
      if (wantKind != PlayUrlKind.novel && wantKind != PlayUrlKind.pics) {
        return null;
      }
      final pageAddress = stripWebPlayPrefix(pageUrl);
      if (!pageAddress.startsWith('http')) return null;
      // 抓页没头容易被站拦：playerContent 的头优先，空了补移动 UA。
      final fetchHeaders = headers.isEmpty
          ? const {
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 13; Mobile) '
                  'AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/131.0.0.0 Mobile Safari/537.36',
            }
          : headers;
      var html = await sniffPageHtml(pageAddress, headers: fetchHeaders);
      // 正文 JS 混淆渲染的站（春色小说 #chapterContent）http 原文
      // 抽不到像样正文：离屏 WebView 渲染后再抽。
      bool usable(String page) =>
          page.isNotEmpty &&
          (wantKind == PlayUrlKind.pics
              ? extractComicImageUrlsFromHtml(page, pageAddress).isNotEmpty
              : looksLikeNovelText(extractNovelTextFromHtml(page)));
      if (!usable(html)) {
        try {
          final rendered = await WebViewPageFetcher.fetch(pageAddress);
          if (usable(rendered)) html = rendered;
        } catch (_) {
          // 网页引擎不可用保持 http 结果。
        }
      }
      if (html.isEmpty) return null;
      if (wantKind == PlayUrlKind.novel) {
        final text = extractNovelTextFromHtml(html);
        if (!looksLikeNovelText(text)) return null;
        return (
          kind: PlayUrlKind.novel,
          source: DramaPlaySource(
            url:
                'novel://${jsonEncode({'title': chapter.title, 'content': text})}',
            headers: headers,
          ),
        );
      }
      final images = extractComicImageUrlsFromHtml(html, pageAddress);
      if (images.isEmpty) return null;
      return (
        kind: PlayUrlKind.pics,
        source: DramaPlaySource(
          url: 'pics://${images.join('&&')}',
          headers: headers,
        ),
      );
    }

    DramaPlaySource source;
    try {
      source = await resolveSource(chapter);
    } catch (error) {
      // 取流抛壳解析时章节页地址与头在错误里（playerContent 回的
      // url 带 host）：先认它抽正文/WebView 渲染；没有再拿集 id
      // 剥 web: 试（8k web:https://…）。旧口径只拿集 id 猜，
      // web: 前缀与相对路径都判死，阅读器恒报需要壳解析。
      if (error is ShellParseNeededError) {
        final rescued = await fromPage(error.pageUrl, error.headers);
        if (rescued != null) return rescued;
      }
      final playId = chapter.itemId.contains('\u0001')
          ? chapter.itemId.split('\u0001').sublist(1).join('\u0001')
          : chapter.itemId;
      final rescued = await fromPage(playId, const {});
      if (rescued != null) return rescued;
      rethrow;
    }
    if ((wantKind == PlayUrlKind.novel || wantKind == PlayUrlKind.pics) &&
        source.url.startsWith('http') &&
        !looksLikeVideoStreamUrl(source.url)) {
      final rescued = await fromPage(source.url, source.headers);
      if (rescued != null) return rescued;
    }
    final adapted = adaptPlayKindForEntry(
      source.url,
      registeredType: registeredType,
      chapterTitle: chapter.title,
    );
    if (adapted.url == source.url) return (kind: adapted.kind, source: source);
    return (
      kind: adapted.kind,
      source: DramaPlaySource(
        url: adapted.url,
        keyHex: source.keyHex,
        headers: source.headers,
        variants: source.variants,
        forceMpv: source.forceMpv,
        originalUrl: source.originalUrl,
        subs: source.subs,
      ),
    );
  }

  // 打开形态：优先用**已经知道的信息**判，判得出来就不为「判形态」白取一次流。
  // 来源优先级：书架分区声明（preferKind）→ 站点登记的内容类型 → 站内分型。
  // 以前这里无条件先取一次第一集流，只为看它长什么样；对小说/漫画/听书站
  // 这一步纯属白等（正文和图集本来就在页面里，取出来的「地址」还得再解析），
  // 真机上就是点一下转好几秒。全判不出来（老条目、未登记站）才真取一次。
  final registeredTypeForOpen = registeredPlayTypeFor(entry?.contentType);
  final predictedKind =
      (savedRoute != null && savedRoute.hasSavedUrl
          ? PlayUrlKind.video
          : null) ??
      preferKind ??
      switch (registeredTypeForOpen) {
        RegisteredPlayType.novel => PlayUrlKind.novel,
        RegisteredPlayType.comic => PlayUrlKind.pics,
        RegisteredPlayType.audio => PlayUrlKind.audio,
        null => null,
      } ??
      switch (engineReadingKindOf(siteId)) {
        'novel' => PlayUrlKind.novel,
        'comic' => PlayUrlKind.pics,
        'audio' => PlayUrlKind.audio,
        _ => null,
      };

  // 书架入口的续播点（2026-12-08 用户报「书架保存的视频打开不能马上定位播放」）。
  //
  // 以前这里只把「上次打开的集号」带进来，秒数得等播放页取完流、prepare
  // 完再 seek 一次——点开先从头放一下才跳回原处，看着就是「没定位」。
  // 现在开页之前就把本地播放历史（集 + 秒）算成起播点，视频分支把它当
  // startPosition 交给播放器：原生在 prepare() 之前应用，入页第一帧就在
  // 上次看到的地方，一次开流就够。
  //
  // 只对书架 / 续播入口生效（[resumeFromHistory]）：详情页里手点第几集、
  // 换源另开一页时不能拿历史把用户选的那一集顶掉。
  var resumeIndex = safeIndex;
  Duration? resumePosition;
  final wantResume =
      resumeFromHistory &&
      (predictedKind == null || predictedKind == PlayUrlKind.video);
  if (wantResume) {
    try {
      final savedHistory = await PlayerHistory(
        LibraryStore.instance,
      ).load(seriesId);
      final entry = PlaybackResume.shelfEntry(
        saved: savedHistory,
        episodes: chapters,
        fallbackIndex: resumeIndex,
      );
      resumeIndex = entry.index;
      resumePosition = entry.position;
      // 历史集 id 对不上当前集表（线路改名/集 id 换形）时，
      // 按保存的播放线路在原线路内找同一集（书架带入优先、
      // 其次历史字段），不漂移到别的线路；位置只在集对上
      // 时才套（shelfEntry 已保证，线路兜底换集则清位置）。
      if (resumeEpisodeIndex(savedHistory, chapters) == null) {
        final routeIndex = resumeEpisodeIndexForSavedRoute(
          episodes: chapters,
          saved: savedRoute ?? PlayRouteRecord.fromFields(savedHistory),
          savedEpisodeTitle: savedHistory?['episodeTitle']?.toString() ?? '',
          savedEpisodeIndex: (savedHistory?['episode'] as num?)?.toInt(),
        );
        if (routeIndex != null) {
          resumeIndex = routeIndex;
          resumePosition = null;
        }
      }
    } catch (_) {
      // 历史读不出来就按调用方给的集号起播，绝不因此打不开。
    }
    if (!context.mounted) return;
  }

  DramaPlaySource? first;
  PlayUrlKind? firstKind;
  if (predictedKind == null) {
    try {
      final resolvedFirst = await resolveAdapted(chapters[resumeIndex]);
      first = resolvedFirst.source;
      firstKind = resolvedFirst.kind;
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '取流失败：${error is StateError ? error.message : error}',
            ),
          ),
        );
      }
      return;
    }
  }
  if (!context.mounted) return;
  // 听书站的「集」就是音频流：站方给的常是 m3u8 或没有扩展名的直链，
  // 按扩展名判会被误判成视频送进视频内核（黑屏）。品类是听书的站直接
  // 定性成音频，其余走 F3 适配后的形态（firstKind：形态判成 video
  // 时按登记类型改判，见上方 resolveAdapted）。
  // 打开形态：书架分区声明的品类优先（小说 tab → 阅读器、漫画 tab → 看图、
  // 听书 tab → 听书播放器），站方明确回的是视频流时才让视频说了算。
  // 以前只按第一条集数的地址形态猜，站点把正文/图集藏在 HTML 页后面时
  // 就被判成 video，拿视频内核去播网页 —— 书架里点开黑屏就是这么来的。
  final openKind =
      predictedKind ??
      resolveShelfOpenKind(
        preferred: null,
        detected: firstKind!,
        firstUrl: first?.url ?? '',
      );
  switch (openKind) {
    case PlayUrlKind.novel:
      final engineBookId = 'engine:$siteId:$seriesId';
      var readerStart = safeIndex;
      // 记忆播放（2026-12-18 用户报添加的小说没有记忆播放）：
      // 书架/继续入口（resumeFromHistory）或没指定章节（safeIndex 0，
      // 详情继续按钮的 lastIndex 可能还是旧账 0）时，以阅读历史
      // 为准定位章节，章内位置由阅读器自己恢复；目录里明确点
      // 第 N>1 章不被历史顶掉。
      if (resumeFromHistory || safeIndex == 0) {
        try {
          final saved = await ReaderHistory(
            LibraryStore.instance,
          ).load(engineBookId);
          final historyIndex = engineHistoryChapterIndex(saved, chapters);
          if (historyIndex >= 0) readerStart = historyIndex;
        } catch (_) {}
      }
      if (!context.mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => ReaderPage(
            bookId: engineBookId,
            title: title,
            cover: effectiveCover,
            chapters: chapters,
            startIndex: readerStart,
            localOnly: true,
            autoListen: autoListen,
            // 正文解包走容错版：novel:// 直接解，裸文本剥标签，裸章节页
            // 地址回空串（阅读器提示本章没有正文），不再抛异常把整本书
            // 打不开。
            chapterLoader: (chapter) async =>
                novelTextOfPlayUrl((await resolveAdapted(chapter)).source.url),
            shelfItem: MediaItem(
              id: engineBookId,
              title: title,
              cover: effectiveCover,
              coverHeaders: effectiveCoverHeaders,
              author: '',
              badge: '',
              ep: '',
              kind: 'book',
              source: 'engine:$siteId',
              seriesId: seriesId,
            ),
            onSwitchSource: (index) => showEngineSourceSwitch(
              context,
              title: title,
              currentIndex: index,
              currentSiteId: siteId,
              types: {ContentType.novel, ContentType.mixed},
              // 正在听这本书时换源，换过去继续朗读，不让听书断在换源上。
              autoListen: ListeningSession.instance.matchesBook(engineBookId),
            ),
          ),
        ),
      );
      try {
        final saved = await ReaderHistory(
          LibraryStore.instance,
        ).load(engineBookId);
        final historyIndex = engineHistoryChapterIndex(saved, chapters);
        if (historyIndex >= 0) saveIndex(historyIndex);
      } catch (_) {}
    case PlayUrlKind.pics:
      // F2（治 C1，回贴游戏版 12.7 e1d1c52）：第三方漫画改开番茄原生
      // ComicReaderPage，不再用简易 PicsViewerPage——条漫/翻页双模式、
      // 目录侧栏、章内位置记忆（manga 作用域历史）就此对第三方内容
      // 生效。数据只走其既有 chapterLoader 注入点：pics 图址逐张组
      // ComicImage，站方请求头（防盗链 Referer/UA）经 headers 字段
      // 承接，不再像简易面那样把头丢光。shelfItem 与原
      // addToShelf(kind: 'manga') 构造的条目逐字段一致。
      // 补项（主聊 2026-12-03 13:50 裁决「补」，回贴 5e054d5）：
      // ComicReaderPage 已加 onSwitchSource 注入点（与小说分支
      // ReaderPage 同款），页内换源钮挂回——点开同一套引擎换源面
      // （漫画取 {comic, mixed}，与详情页 manga 口径一致），选站后
      // openDramaSitePlayback 另开一页（与小说分支同行为）；区级
      // 当前源（comic_zone_site_id）仍由首页头像站点网格管，不另立键。
      final comicBookId = 'engine:$siteId:$seriesId';
      // 记忆播放（2026-12-18 用户报添加的漫画没有记忆播放）：
      // 此前只靠 EngineReadingStore 的 lastIndex（退出时才回写，
      // 被杀/历史章 id 对不上就回第一话），且从不预读 manga
      // 历史。书架/继续入口或没指定章节时先认 manga 历史定位
      // 章节，话内页位置由漫画阅读器自己恢复。
      var comicStart = safeIndex;
      if (resumeFromHistory || safeIndex == 0) {
        try {
          final saved = await ReaderHistory(
            scopedHistoryStore(LibraryStore.instance, 'manga'),
          ).load(comicBookId);
          final historyIndex = engineHistoryChapterIndex(saved, chapters);
          if (historyIndex >= 0) comicStart = historyIndex;
        } catch (_) {}
      }
      if (!context.mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => ComicReaderPage(
            bookId: comicBookId,
            title: title,
            cover: effectiveCover,
            chapters: chapters,
            startIndex: comicStart,
            onSwitchSource: (index) => showEngineSourceSwitch(
              context,
              title: title,
              currentIndex: index,
              currentSiteId: siteId,
              types: {ContentType.comic, ContentType.mixed},
            ),
            chapterLoader: (chapter) async {
              final resolved = await resolveAdapted(chapter);
              return [
                for (final picUrl in comicImageUrlsOfPlayUrl(
                  resolved.source.url,
                ))
                  ComicImage(url: picUrl, headers: resolved.source.headers),
              ];
            },
            shelfItem: MediaItem(
              id: comicBookId,
              title: title,
              cover: effectiveCover,
              coverHeaders: effectiveCoverHeaders,
              author: '',
              badge: siteId.startsWith('localdb:') ? '本地库' : '',
              ep: '',
              kind: 'manga',
              source: 'engine:$siteId',
              seriesId: seriesId,
            ),
          ),
        ),
      );
      // 与小说分支同款：退出后把原生面历史（manga 作用域）里的
      // 章节位置回写 EngineReadingStore，书架「继续阅读」入口算
      // startIndex 的账不断（旧简易面靠 onIndexChanged 写同一本账）。
      try {
        final saved = await ReaderHistory(
          scopedHistoryStore(LibraryStore.instance, 'manga'),
        ).load(comicBookId);
        final historyIndex = engineHistoryChapterIndex(saved, chapters);
        if (historyIndex >= 0) saveIndex(historyIndex);
      } catch (_) {}
    case PlayUrlKind.audio:
      // 内置听书源走番茄听书播放器：大封面 + 智能朗读/真人讲书 + 倍速 +
      // 定时 + 目录 + 边听边读。以前落到 ListenModePage（听视频那套），
      // m3u8 音频还会被判成视频送进视频内核变黑屏。
      // 记忆播放（2026-12-18 用户报添加的听书没有记忆播放）：
      // 此前 startIndex 只认 EngineReadingStore，而听书分支从不
      // 回写该账，书架点开恒第 1 集，集内秒数恢复也因章节对不
      // 上失效。书架/继续入口或没指定集时先认 AudioHistory 定位
      // 集，集内位置由听书控制器同章恢复；退出后回写 lastIndex
      // 与详情「继续收听」同账。
      var audioStart = safeIndex;
      if (resumeFromHistory || safeIndex == 0) {
        try {
          final saved = await AudioHistory(
            LibraryStore.instance,
          ).load(engineAudioBookId(siteId, seriesId));
          final historyIndex = resumeAudioChapterIndex(saved, chapters);
          if (historyIndex != null) audioStart = historyIndex;
        } catch (_) {}
      }
      if (!context.mounted) return;
      await openEngineAudioPlayback(
        context,
        siteId: siteId,
        seriesId: seriesId,
        title: title,
        cover: effectiveCover,
        coverHeaders: effectiveCoverHeaders,
        chapters: chapters,
        resolveSource: (chapter) =>
            engineAudioSourceOf(client, siteId, seriesId, chapter),
        startIndex: audioStart,
      );
      try {
        final saved = await AudioHistory(
          LibraryStore.instance,
        ).load(engineAudioBookId(siteId, seriesId));
        final historyIndex = resumeAudioChapterIndex(saved, chapters);
        if (historyIndex != null) saveIndex(historyIndex);
      } catch (_) {}
    case PlayUrlKind.video:
      // 镜像批件③：首集源带 forceMpv（网盘光盘镜像/ISO/VOB）时
      // 强制 MPV 起播；只有真改道（用户所选核不是 MPV）才出声
      // 提示，不许无声换核。普通源恒按用户所选核起播、无回退。
      final forcedKernel = (first?.forceMpv ?? false)
          ? PlaybackKernel.mpv
          : null;
      if (forcedKernel != null &&
          effectivePlaybackKernel(PlayerPreferences.kernel.value) !=
              PlaybackKernel.mpv) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('该文件需用 MPV 内核播放，已自动切换')));
      }
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => KernelPlayerPage(
            bookId: seriesId,
            sourceScopeId: siteId,
            // 历史 kind 与收藏同口径：影视站 film、短剧站 video，
            // 历史自动入架才不会把影视作品扫进短剧区。
            kind: shelfKind('video'),
            title: title,
            cover: effectiveCover,
            eps: chapters,
            startIndex: resumeIndex,
            // 起播点直接进内核（prepare 前应用）：不先播一下再 seek。
            startPosition: resumePosition,
            // 内嵌全屏交接（详情页全屏钮/转横屏）：进页即横屏全屏、
            // 退出全屏退页回内嵌续播。此前这条链不带标记，整页以
            // 竖屏浏览态打开，用户点了「全屏」却进不了横屏全屏，
            // 内嵌播放器又已销毁，观感就是切横屏暂停+无法全屏。
            openFullScreen: openFullScreen,
            popOnFullscreenExit: popOnFullscreenExit,
            shortSeries: true,
            forceKernel: forcedKernel,
            onAddToShelf: () => addToShelf(kind: shelfKind('video')),
            initialSeriesDetail: initialDetail,
            seriesLoader: initialDetail == null
                ? null
                : (_) async => initialDetail,
            contentLoader: (chapter) async {
              final source = await resolveSource(chapter);
              return source.toResponse();
            },
            // 播放失败逐出解析缓存：页内 EpisodeSourceCache 失效只挡
            // 一层，DramaPlaySourceCache 不逐出的话，重试（静默阶梯
            // 与手动）都会命中同一条死地址秒回（取址阶段 0ms）。
            onSourceFailed: (chapter) =>
                DramaPlaySourceCache.instance.invalidate(
                  siteId: siteId,
                  seriesId: seriesId,
                  videoId: chapter.itemId,
                ),
            // 红果弹幕（运维三件批件二）：只对红果客户端注入取数
            // 闭包——官方时间轴评论接口、匿名只读；其他站为 null，
            // 播放器不画弹幕入口。时长接缝不带真值，用上限常量，
            // 窗口推进由服务端 next_query 驱动。
            danmakuFetcher: client is HgtvContentClient
                ? (request) => client.danmakuPage(
                    seriesId: seriesId,
                    episodeId: request.vid,
                    startOffsetMs: request.startOffsetMs,
                    durationMs: hongguoDanmakuDurationCapMs,
                    cursor: request.cursor,
                  )
                : null,
          ),
        ),
      );
  }
}

/// 登记内容类型 → F3 兜底分流的登记形态：只有阅读三区参与兜底，
/// video/mixed/music/未登记一律 null（音乐全删，不按听书打开）。
RegisteredPlayType? registeredPlayTypeFor(ContentType? type) {
  switch (type) {
    case ContentType.novel:
      return RegisteredPlayType.novel;
    case ContentType.comic:
      return RegisteredPlayType.comic;
    case ContentType.audio:
      return RegisteredPlayType.audio;
    // 音乐全删：music 不再按听书形态打开（2026-12-18 用户报
    // 删了又添加回来，根源之一就是 music 站被当听书收进来）。
    case ContentType.music:
      return null;
    default:
      return null;
  }
}

/// 站内条目入书架 / 进历史的 kind：视频站按短剧站判据分——短剧站
/// 'video'、影视站 'film'（与卡片 kind [videoCardKindForSite] 同口径）。
/// 旧版视频站一律记 'video'，影视作品全被扫进书架短剧区
/// （2026-12-12 用户实报）。
String engineShelfKindFor(
  ContentType type, {
  String siteId = '',
  String siteName = '',
}) {
  switch (type) {
    case ContentType.video:
    case ContentType.mixed:
      return videoCardKindForSite(adultSiteIdForUnifiedId(siteId), siteName);
    case ContentType.comic:
      return 'manga';
    case ContentType.audio:
      return 'audio';
    case ContentType.music:
      // 音乐全删：kind 记 music 落书架隐藏桶，不冒充听书上架。
      return 'music';
    default:
      return 'book';
  }
}

/// 影视区详情页分类标签点按（照原始版 fqapp：点标签 → 进标签分类
/// 列表 → 只出带这个标签的电影）：
/// * 先按标签名在本站分类里找分类 id（[findSiteCategoryIdForName]），
///   找到进本站浏览页并选中该分类，走站 `catalog` 接口拉目录；
/// * 找不到（标签不是站分类、或取分类失败、或站客户端取不到）退到
///   站源搜索，以标签为关键词只搜本站，不出空白页。
/// [client] 为空时走登记表现取；站名只作浏览页标题。
Future<void> openFilmCategoryTag(
  BuildContext context, {
  required String siteId,
  required String siteName,
  required DramaSiteContentClient? client,
  required String tag,
}) async {
  final resolvedClient =
      client ?? await SourceRegistry.instance.clientFor(siteId);
  if (!context.mounted) return;
  String? categoryId;
  if (resolvedClient != null) {
    try {
      categoryId = await findSiteCategoryIdForName(resolvedClient, tag);
    } catch (_) {
      categoryId = null;
    }
  }
  if (!context.mounted) return;
  if (categoryId != null && categoryId.isNotEmpty) {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SiteBrowsePage(
          siteId: siteId,
          siteName: siteName,
          client: resolvedClient,
          initialCategoryId: categoryId,
        ),
      ),
    );
    return;
  }
  await Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => SearchPage(
        initialQuery: tagSearchQuery(tag),
        initialCategory: SearchCategory.sites,
        initialSiteIds: {siteId},
      ),
    ),
  );
}

/// 片库网格点按是否走「网盘文件夹下钻」分支（纯判定，可单测）：
/// 网盘站（siteId 以 `cloud:` 开头）的条目里，文件夹条目 id 带
/// `folder:` 前缀——这类条目没有详情/播放，点按应进钉死在该
/// 文件夹上的浏览页下钻，而不是走 detail（现状会报错）。
bool isCloudFolderDrillDown(String siteId, DramaSiteItem item) =>
    siteId.startsWith('cloud:') &&
    CloudDriveContentClient.isFolderItemId(item.id);

/// 通用 folder 条目（py/Java `vod_tag=folder`、海阔 `extra.kind=folder`）
/// 点按是否走作品网格下钻（纯判定，可单测）：不走 detail、不扣看片费。
bool isGenericFolderDrillDown(DramaSiteItem item) => item.isFolder;

Future<void> openDramaSiteItem(
  BuildContext context,
  String siteId,
  DramaSiteItem item, {
  bool readingCore = false,

  /// 条目所在分类名（混合站分流信号）：分类是漫画/小说/听书时
  /// 该条目按阅读形态走，同站视频分类照常视频详情。
  String categoryName = '',

  /// 调用方所在区形态（novel/comic/audio）：小说区/漫画区/
  /// 听书区点卡一律进对应阅读详情，混合源不例外。
  String preferReadingKind = '',
}) {
  final resolvedSiteId = SourceRegistry.instance.customById(siteId) != null
      ? siteId
      : normalizeReadingSiteId(siteId);
  if (SourceRegistry.instance.customById(resolvedSiteId)?.contentType ==
      ContentType.music) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('音乐已删除，该站不再打开')));
    return Future<void>.value();
  }
  return _openDramaSiteItem(
    context,
    resolvedSiteId,
    item,
    readingCore: readingCore,
    categoryName: categoryName,
    preferReadingKind: preferReadingKind,
  );
}

Future<void> _openDramaSiteItem(
  BuildContext context,
  String siteId,
  DramaSiteItem item, {

  /// 核心阅读站的结果：客户端走阅读工厂，不走登记表解析——`hongguo`
  /// 这个 id 视频站与听书站撞名，登记表解析会抢先拿到视频客户端。
  bool readingCore = false,
  String categoryName = '',
  String preferReadingKind = '',
}) async {
  final client = readingCore
      ? (readingSiteContentClient(siteId) ??
            await SourceRegistry.instance.clientFor(siteId))
      : await SourceRegistry.instance.clientFor(siteId);
  if (!context.mounted) return;
  if (client == null) {
    // 不许点了没反应：明示站源不可用（同短剧网格报错口径）。
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('该站源当前不可用，稍后再试')));
    return;
  }
  // 网盘文件夹下钻：文件夹条目不走详情/扣费，进钉死在该文件夹
  // 上的浏览页（rooted 客户端），标题用文件夹名，分类直接选中
  // 该文件夹；文件夹里的文件条目再点按走回本函数正常详情链。
  if (isCloudFolderDrillDown(siteId, item)) {
    final providerId = siteId.substring('cloud:'.length);
    final folderId = CloudDriveContentClient.folderCategoryOf(item.id);
    final rooted = CloudDriveFactory.rootedClient(
      providerId,
      folderId,
      rootFolderName: item.title,
    );
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SiteBrowsePage(
          siteId: siteId,
          siteName: item.title,
          client: rooted,
          initialCategoryId:
              '${CloudDriveContentClient.folderItemPrefix}$folderId',
        ),
      ),
    );
    return;
  }
  // 通用 folder 下钻：女优/分类卡先进入作品网格，作品卡再走
  // 本函数进标准详情。folderId 对 py/Java 是目录 URL
  // （categoryContent 取作品），对海阔是 @rule 子页地址
  // （catalog 内求值成网格）。
  if (isGenericFolderDrillDown(item)) {
    final rooted = FolderDrillContentClient(client, item.drillId, item.title);
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SiteBrowsePage(
          siteId: siteId,
          siteName: item.title,
          client: rooted,
          initialCategoryId: item.drillId,
        ),
      ),
    );
    return;
  }
  final entry = SourceRegistry.instance.customById(siteId);
  // 撞名 id（红果短剧/听书）无阅读入口信号时是短剧站：内联
  // 视频播放照挂、收藏按 video 分区，不认听书品类。
  final videoCollision = !readingCore && isVideoReadingIdCollision(siteId);
  // 阅读站（小说/漫画/听书）详情 extra 是空的，相关推荐没有分类
  // 信号，兜底等于白抓两次上游；影视站保持老行为。
  final isReadingSite = entry == null
      ? !videoCollision &&
            (coreReadingKinds[siteId] == 'novel' ||
                coreReadingKinds[siteId] == 'comic' ||
                coreReadingKinds[siteId] == 'audio')
      : entry.contentType != ContentType.video &&
            entry.contentType != ContentType.mixed;
  final isEngineSite =
      siteId.startsWith('localdb:') ||
      (!videoCollision && coreReadingSiteIds.contains(siteId)) ||
      (entry != null &&
          entry.kind != SourceKind.customMaccms &&
          entry.kind != SourceKind.builtinDrama);
  DramaSiteDetail? cachedDetail;
  Future<DramaSiteDetail> loadSiteDetail() async {
    cachedDetail ??= await client.detail(item.id);
    return cachedDetail!;
  }

  // 阅读站（小说 / 漫画 / 听书）走品类自己的详情页：封面 + 书名 + 简介
  // + 目录 + 继续阅读。影视那套 SeriesDetailPage 的「共 N 集 / 追剧 /
  // 选集宫格」对书是错版式，点下去还落到视频内核变黑屏。
  // readingCore 是「这条结果本来就来自阅读区的发现/排行页」的明确信号：
  // 红果这类 id 视频站与听书站撞名，登记表会先拿到视频客户端，这里按
  // 调用方的信号认核心阅读品类。
  // 整站形态优先；混合站整站判不出时按分类/条目形态判（12.95：
  // 站点分类带漫画，漫画条目不能进视频详情页暂无剧集）。
  final readingKind = readingKindForOpen(
    preferReadingKind: preferReadingKind,
    engineReadingKind: readingCore
        ? (coreReadingKinds[siteId] ?? engineReadingKindOf(siteId))
        : engineReadingKindOf(siteId),
    categoryName: categoryName,
    itemCategory: item.category,
    title: item.title,
    remark: item.remark,
  );
  if (readingKind != null) {
    final siteLabel = entry?.name.isNotEmpty == true
        ? entry!.name
        : (coreReadingSiteNames[siteId] ?? siteId);
    Future<List<DramaSiteEpisode>> readEpisodes() async =>
        (await loadSiteDetail()).episodes;
    Future<String> readSynopsis() async => (await loadSiteDetail()).synopsis;
    // 封面回填与目录/简介共用同一份缓存详情，不多请求；回填到
    // 的封面记进 latestCover，开播/阅读时用它而不是列表空封面。
    var latestCover = item.cover;
    var latestCoverHeaders = item.picHeaders;
    Future<({String url, Map<String, String> headers})> readCover() async {
      final detail = await loadSiteDetail();
      if (latestCover.isEmpty) latestCover = detail.cover;
      if (latestCoverHeaders.isEmpty) {
        latestCoverHeaders = detail.picHeaders;
      }
      return (url: detail.cover, headers: detail.picHeaders);
    }

    if (readingKind == 'audio') {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => EngineAudioDetailPage(
            siteId: siteId,
            siteName: siteLabel,
            seriesId: item.id,
            title: item.title,
            cover: item.cover,
            coverHeaders: item.picHeaders,
            loadEpisodes: readEpisodes,
            loadSynopsis: readSynopsis,
            loadCover: readCover,
            resolveSource: (chapter) =>
                engineAudioSourceOf(client, siteId, item.id, chapter),
            onSwitchSource: () => showEngineSourceSwitch(
              context,
              title: item.title,
              currentIndex: 0,
              currentSiteId: siteId,
              types: const {ContentType.audio, ContentType.mixed},
            ),
          ),
        ),
      );
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => EngineReadingDetailPage(
          kind: readingKind == 'comic' ? 'manga' : 'book',
          siteId: siteId,
          siteName: siteLabel,
          seriesId: item.id,
          title: item.title,
          cover: item.cover,
          coverHeaders: item.picHeaders,
          loadEpisodes: readEpisodes,
          loadSynopsis: readSynopsis,
          loadCover: readCover,
          onPlay: (chapters, index) => openDramaSitePlayback(
            context,
            siteId: siteId,
            seriesId: item.id,
            title: item.title,
            cover: latestCover,
            coverHeaders: latestCoverHeaders,
            episodes: chapters,
            startIndex: index,
            preferKind: readingKind == 'comic'
                ? PlayUrlKind.pics
                : PlayUrlKind.novel,
          ),
          onListen: readingKind == 'comic'
              ? null
              : (chapters, index) => openDramaSitePlayback(
                  context,
                  siteId: siteId,
                  seriesId: item.id,
                  title: item.title,
                  cover: latestCover,
                  coverHeaders: latestCoverHeaders,
                  episodes: chapters,
                  startIndex: index,
                  preferKind: PlayUrlKind.novel,
                  autoListen: true,
                ),
          onSwitchSource: () => showEngineSourceSwitch(
            context,
            title: item.title,
            currentIndex: 0,
            currentSiteId: siteId,
            types: readingKind == 'comic'
                ? const {ContentType.comic, ContentType.mixed}
                : const {ContentType.novel, ContentType.mixed},
          ),
        ),
      ),
    );
    return;
  }

  // 详情内嵌取流次数（按集）：第1次命中预览缓存、第2次是
  // 失败自动重取（同链免 fixad 包裹，与预览等价）、第3次起
  // 是手动重试——逐出解析缓存重新 playSource 拿新链，防
  // 预览地址过期后手动重试还命中同一条死链。
  final inlineResolveAttempts = <String, int>{};
  final initialDetail = SeriesDetail(
    seriesId: item.id,
    title: item.title,
    cover: item.cover,
    episodeLabel: item.remark,
  );
  // 详情 kind 与收藏 kind 同一份：影视站 film、短剧站 video，
  // 播放历史与收藏入架都按真实类型分区。
  final detailShelfKind = entry == null
      ? switch (videoCollision ? null : coreReadingKinds[siteId]) {
          'comic' => 'manga',
          'audio' => 'audio',
          'novel' => 'book',
          _ => 'video',
        }
      : engineShelfKindFor(
          entry.contentType,
          siteId: siteId,
          siteName: entry.name,
        );
  await Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => SeriesDetailPage(
        seriesId: item.id,
        kind: detailShelfKind,
        title: item.title,
        cover: item.cover,
        // 阅读区（小说 / 漫画 / 听书）不挂影视区那套视频内联播放器：
        // 那些站的「集」是章节，取流回来是 novel:// / pics:// / 音频直链，
        // 视频播放器接了只会报「获取播放地址失败」。关掉后选集与播放
        // 都走 onPlaySelection → openDramaSitePlayback 的分流。
        inlineVideoPlayback: !isReadingSite,
        engineSiteId: isEngineSite ? siteId : '',
        // 收藏一律绑来源站（含内置影视站 / MacCMS 站）：旧版只对导入站
        // 绑，其它站的收藏条目点开认不出来源站，会掉进书籍详情页报
        // 「简介加载失败 / 该书不存在或已停止合作」（2026-12-06 实报）。
        shelfSiteId: siteId,
        shelfKind: detailShelfKind,
        initialDetail: initialDetail,
        directoryLoader: (id) async {
          final loaded = await loadSiteDetail();
          return [
            [
              for (final episode in loaded.episodes)
                Chapter(
                  itemId: episode.videoId,
                  title: episode.title,
                  volumeName: '',
                ),
            ],
          ];
        },
        // 影视区详情三区（简介 / 线路 / 剧照）的数据源：与目录加载器共用
        // 同一份缓存站详情，不多请求一次。
        siteDetailLoader: (id) async {
          final loaded = await loadSiteDetail();
          return FilmSiteDetail(
            synopsis: loaded.synopsis,
            extra: loaded.extra,
            stills: loaded.stills,
          );
        },
        commentLoader: (_) async => const PlayletCommentPage(),
        // 影视区非 JAV 回填：同站同名搜索（详情页提不出番号时按
        // 标题在本站搜同名条目补空缺资料）。
        siteSearchLoader: (query) => client.search(query),
        // 影视区内联播放器的取流：与整页播放器同一套站客户端取流
        // （client.playSource + 本地代理转接），内联会话的取流缓存
        // 按集去重，不重复请求。
        contentLoader: (itemId, tab) async {
          // 与列表预览/全屏播放同一条取流链（2026-12-19 用户报
          // 很多站点列表预览能播、点卡进详情无法播放）：此前详情
          // 内嵌绕过 DramaPlaySourceCache 每次重新 playSource，
          // 且集标题传空——预览刚验活的地址不用、二次取流撞
          // 一次性签名/限流/靠标题取流的站就判死。现按站+剧+集
          // 命中预览缓存，标题从同一份缓存详情里取真集名。
          var episodeTitle = '';
          try {
            final loaded = await loadSiteDetail();
            for (final candidate in loaded.episodes) {
              if (candidate.videoId == itemId) {
                episodeTitle = candidate.title;
                break;
              }
            }
          } catch (_) {
            // 详情取不到不挡取流：标题留空照旧试。
          }
          final episode = DramaSiteEpisode(
            videoId: itemId,
            title: episodeTitle,
            seriesId: item.id,
          );
          final attempt = (inlineResolveAttempts[itemId] ?? 0) + 1;
          inlineResolveAttempts[itemId] = attempt;
          if (attempt >= 3) {
            DramaPlaySourceCache.instance.invalidate(
              siteId: siteId,
              seriesId: item.id,
              videoId: itemId,
            );
          }
          final raw = await DramaPlaySourceCache.instance.resolve(
            siteId: siteId,
            seriesId: item.id,
            videoId: itemId,
            // Hope 站登录锁（91Porn 近期片）弹站方登录页回流重试。
            loader: () =>
                playSourceWithHopeLoginRetry(context, client, episode),
          );
          if (raw.url.isEmpty) throw StateError('取流回空址');
          final source = await _proxyIfNeeded(client, raw);
          return source.toResponse();
        },
        // 影视区相关推荐：与目录加载器共用同一份缓存站详情，不多请求
        // 一次；先按详情分类匹配同分类，取不到退本站首页。
        relatedLoader: (id) async {
          final loaded = await loadSiteDetail();
          return loadSiteRelatedItems(
            client,
            loaded,
            item.id,
            allowCatalogFallback: !isReadingSite,
          );
        },
        // 影视区相关推荐（第二块“相关推荐”）：本站首页目录；详情页里
        // 排除推荐视频区已展示的条目与当前这部。阅读站不传（详情 extra
        // 是空的，首页兜底对“相关”毫无意义，还多抓一次上游）。
        // 详情页「作品」区：海阔女优页的作品卡（REPORT_V4 方案 A），
        // 与详情共用同一份缓存，不多请求一次。
        worksLoader: isReadingSite
            ? null
            : (id) async {
                final loaded = await loadSiteDetail();
                return loaded.works;
              },
        homeRelatedLoader: isReadingSite
            ? null
            : (id) async {
                final page = await client.catalog('all', 1);
                return page.items;
              },
        // 红果「全部季」（运维三件批件三）：只对红果客户端注入——
        // 数据走官方相关作品接口、客户端按标题词干聚合；点已上线
        // 季递归开该季详情页。其他站零注入、零变化。
        seasonsLoader: client is HgtvContentClient
            ? (id) async {
                final rows = await client.relatedWorks(id);
                return aggregateHongguoSeasons(
                  currentId: id,
                  currentTitle: item.title,
                  currentCover: item.cover,
                  rows: rows,
                );
              }
            : null,
        onSeasonTap: client is HgtvContentClient
            ? (entry) => openDramaSiteItem(
                context,
                siteId,
                DramaSiteItem(
                  id: entry.seriesId,
                  title: entry.title,
                  cover: entry.cover,
                ),
              )
            : null,
        // 关联推荐（本地库/JavDB，id 打 actress: 前缀）点开走
        // 演员库作品详情按番号入口（页内本地反查+在线搜线+
        // 自动播）；本站推荐照旧回本站详情。
        onOpenRelatedFilm: (related) {
          if (related.id.startsWith(detailRelatedActressPrefix)) {
            final code = related.id
                .substring(detailRelatedActressPrefix.length)
                .trim();
            if (code.isEmpty) return;
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                settings: const RouteSettings(name: 'detail'),
                builder: (_) => ActressWorkDetailPage.byCode(
                  code: code,
                  title: related.title,
                  poster: related.cover,
                  fallback: ActressLibraryDbFallback.shared,
                  repository: XiuxianAppRepository.shared,
                ),
              ),
            );
            return;
          }
          openDramaSiteItem(context, siteId, related);
        },
        // 影视区分类标签点按：站名取注册名（定制站）/ 站表名（内置站），
        // 查不到的站直接用站号作标题，不编假名。
        onFilmCategoryTap: (tag) => openFilmCategoryTag(
          context,
          siteId: siteId,
          siteName: entry?.name.isNotEmpty == true
              ? entry!.name
              : (allDramaSites.any((s) => s.id == siteId)
                    ? dramaSiteById(siteId).name
                    : siteId),
          client: client,
          tag: tag,
        ),
        onPlaySelection: (index, episodes, detail) => openDramaSitePlayback(
          context,
          siteId: siteId,
          seriesId: item.id,
          title: item.title,
          cover: item.cover,
          episodes: episodes,
          startIndex: index,
          initialDetail: detail,
        ),
        // 内嵌全屏交接与选集播放分开：全屏要进页即横屏、按内嵌
        // 销毁时落盘的历史进度续播、退出全屏退页回详情内嵌面。
        onFullscreenSelection: (index, episodes, detail) =>
            openDramaSitePlayback(
              context,
              siteId: siteId,
              seriesId: item.id,
              title: item.title,
              cover: item.cover,
              episodes: episodes,
              startIndex: index,
              initialDetail: detail,
              resumeFromHistory: true,
              openFullScreen: true,
              popOnFullscreenExit: true,
            ),
      ),
    ),
  );
}

/// 书架里的影视条目「认不出来源站」时的兜底（2026-12-06 用户实报
/// 「书架收藏不能播放」）。
///
/// 旧版本存收藏只给「导入站」绑 `engine:<站>`，内置影视站 / MacCMS 站
/// 进来的片子收藏后只剩一串站点地址。书架点开时认不出站，就掉进了
/// 书籍详情页——拿番号去请求书城接口，用户看到的是
/// 「简介加载失败 / 该书不存在或已停止合作 / 书评操作失败」，
/// 明明是个片子却当书打开。
///
/// 这里认三种残缺形态：
/// - `adultdrama:<站>:<书目>`：前缀里就带着来源站，直接回影视播放；
/// - `hiker://…` / `http(s)://…`：站点自带地址形态，按标题在影视站里
///   找同名（同一条片子各站的标题基本一致）；
/// - 其它形态不管，交回原来的书籍链。
///
/// 返回 true 表示已经接管（用户看到了影视播放页或明确的提示）。
/// 判两条标题是不是同一部片：番号一致，或者标题一方包含另一方（≥6 字）。
bool _looksLikeSameWork(String a, String b) {
  final na = a.toLowerCase().trim();
  final nb = b.toLowerCase().trim();
  if (na.isEmpty || nb.isEmpty) return false;
  if (na == nb) return true;
  final codeRe = RegExp(r'[a-z]{2,10}[-_ ]?\d{2,6}');
  final ca = codeRe.firstMatch(na)?.group(0)?.replaceAll(RegExp(r'[-_ ]'), '');
  final cb = codeRe.firstMatch(nb)?.group(0)?.replaceAll(RegExp(r'[-_ ]'), '');
  if (ca != null && cb != null && ca == cb) return true;
  if (na.length >= 6 &&
      nb.length >= 6 &&
      (na.contains(nb) || nb.contains(na))) {
    return true;
  }
  return false;
}

/// 来源站不可用（下架 / 规则被删 / 旧版本存的站 id 不认）时的兜底：
/// 按标题在还能用的影视站里搜同名，找到就在那个站直接播。
/// 返回 true 表示已接管（不管最后播没播起来），false 表示一个都没匹配上。
Future<bool> _playSameTitleOnOtherSite(
  BuildContext context,
  String title,
) async {
  final name = title.trim();
  if (name.isEmpty) return false;
  final candidates = SourceRegistry.instance.custom
      .where((entry) => entry.enabled && entry.contentType == ContentType.video)
      .toList();
  for (final entry in candidates) {
    if (!context.mounted) return true;
    try {
      final client = await SourceRegistry.instance.clientFor(entry.id);
      if (client == null) continue;
      final results = await client
          .search(name)
          .timeout(const Duration(seconds: 10));
      DramaSiteItem? hit;
      for (final result in results) {
        if (_looksLikeSameWork(name, result.title)) {
          hit = result;
          break;
        }
      }
      if (hit == null) continue;
      if (!context.mounted) return true;
      await openDramaSiteItem(context, entry.id, hit);
      return true;
    } catch (_) {
      continue;
    }
  }
  return false;
}

Future<bool> openOrphanedVideoShelfItem(
  BuildContext context,
  MediaItem item,
) async {
  final id = item.id.trim();
  const adultPrefix = 'adultdrama:';
  if (id.startsWith(adultPrefix)) {
    final rest = id.substring(adultPrefix.length);
    final sep = rest.indexOf(':');
    if (sep > 0) {
      final siteId = rest.substring(0, sep);
      final seriesId = rest.substring(sep + 1);
      if (siteId.isNotEmpty && seriesId.isNotEmpty) {
        await openDramaSitePlayback(
          context,
          siteId: siteId,
          seriesId: seriesId,
          title: item.title,
          cover: item.cover,
          // 书架旧收藏（adultdrama: 前缀）也算书架入口：照样按本地历史
          // 直接定位到上次那一集那一秒。
          resumeFromHistory: true,
        );
        return true;
      }
    }
  }
  final looksLikeSiteItem =
      id.startsWith('hiker://') ||
      id.contains('@rule=') ||
      id.startsWith('http://') ||
      id.startsWith('https://');
  final title = item.title.trim();
  if (!looksLikeSiteItem && title.isEmpty) {
    // 认不出来源、也没有标题可搜：明说，别静默什么都不发生。
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这条收藏缺来源站信息，回影视区重新收藏')));
    }
    return true;
  }
  // 按标题在影视站里找同名：只查登记为影视内容的站，阅读站（小说 /
  // 漫画 / 听书）的「集」是章节，拿来播只会再错一次。
  final candidates = SourceRegistry.instance.custom
      .where((entry) => entry.enabled && entry.contentType == ContentType.video)
      .toList();
  DramaSiteItem? hitItem;
  String hitSiteId = '';
  for (final entry in candidates) {
    if (!context.mounted) return true;
    try {
      final client = await SourceRegistry.instance.clientFor(entry.id);
      if (client == null) continue;
      final results = await client
          .search(title)
          .timeout(const Duration(seconds: 12));
      if (results.isEmpty) continue;
      hitItem = results.first;
      hitSiteId = entry.id;
      break;
    } catch (_) {
      continue;
    }
  }
  if (hitItem == null) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('这条收藏是旧版本存的、没记来源站，按标题也没找到同名片子，回影视区重新收藏一次就好'),
        ),
      );
    }
    return true;
  }
  if (!context.mounted) return true;
  await openDramaSiteItem(context, hitSiteId, hitItem);
  return true;
}
