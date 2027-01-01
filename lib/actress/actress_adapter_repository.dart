// 适配层：女优库模块在魔蚁侧依赖的 AppRepository（原 lib/core_bridge.dart
// 的抽象仓储，背后是魔蚁 Go 核 + py/jar 引擎）。
//
// 修仙版没有 Go 核，等价物是 SourceRegistry + DramaSiteContentClient
//（py / jar / 核心三路客户端，见 services/drama_site_content.dart）。
// 本文件只实现女优库实际调的方法（整搬后补 searchProgress 与
// actressPan115Gateway 两口，见各处注释），其余魔蚁仓储方法
// （红果账号、榜单、下载、解析接口等）女优库没用到，未搬。
//
// 关键语义（与魔蚁 v42 一致）：
// - catalog / categories / detail / searchAcross：委托给注册表现取的
//   站客户端；站未注册、被用户关掉、取数失败时按站失败（searchAcross
//   跳过该站，catalog/detail/resolve 抛 AppFailure），不伪造空结果；
// - resolve：库里直链（episode raw['direct']==true，或 id / playId
//   本身就是 http(s) 地址）直接回 plan，不碰站客户端——2026-11-22
//   用户令“女优库全部播放只走数据库里的数据”，详情页点播就是这条；
//   站内集先调 client.playSource，dict 头非空时经 LocalMediaProxy
//   注册成本地代理地址（头随会话存，播放器拿裸地址播，与
//   drama_site_play._proxyIfNeeded 同一分支；外来壳代理地址先解包
//   再注册，解不出且站未实现 localProxy 时报诚实错误）；
// - cover：只回 drama.cover（懒取封面是魔蚁播放器内部用的，女优库
//   卡片直接用 drama.cover，不再二次取）；
// - searchAcrossProgressive：沿用魔蚁基类的默认实现（先整批搜完再
//   按站拆回调），修仙版 searchAllSites 另有 XP 门禁分流，这里不用。
//
// 注意：魔蚁的跨站探活计划里有 jar: / Go 槽 id（如
// jar:missav30:ZakaMissav、v_mjv011），修仙版注册表里没有这些 id，
// clientFor 回空、探活按站失败；站源合并（站点工人范围）完成后，
// 注册表里有了对应站，这些计划自动生效，不用改本文件。

import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../cloud_drive/cloud_115_offline.dart'
    show Pan115OfflineTask, pan115FileForCode;
import '../cloud_drive/cloud_drive_factory.dart' show CloudDriveFactory;
import '../cloud_drive/cloud_drive_types.dart' show CloudDriveFile;
import '../cloud_drive/cloud_providers.dart' show CloudDirectLink;
import '../services/drama_playback.dart' show DramaPlaySource;
import '../services/drama_site_content.dart'
    show
        DramaSiteContentClient,
        DramaSiteDetail,
        DramaSiteEpisode,
        DramaSiteItem;
import '../services/local_media_proxy.dart' show LocalMediaProxy, isMissavShieldCdnUrl, isGetAvCdnUrl;
import '../services/source_registry.dart' show SourceRegistry;
import 'actress_adapter_models.dart'
    show
        AppFailure,
        CatalogCategory,
        CatalogPage,
        Drama,
        DramaDetail,
        Episode,
        PlaybackPlan;
import 'whos_fallback.dart'
    show isWhosLocalDrama, whosLocalDetail, whosLocalWorkIdOf;
import 'whos_local_library.dart' show WhosLocalLibrary;

/// 火蚁 core_bridge 与 models 同文件，搬运文件里有一批只 import
/// 本文件却用 [AppFailure] 的（如 actress_online_sources /
/// actress_online_view）；凡人适配层把 AppFailure 放在
/// actress_adapter_models.dart，这里转出口一份，免得逐个改
/// 它们的 import（与 models 直接 import 的是同一声明，不冲突）。
export 'actress_adapter_models.dart' show AppFailure;

/// 魔蚁 AppRepository 在女优库里的实际用量（抽象口径）。
abstract class AppRepository {
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  });

  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
    Map<String, String> filters = const {},
  });

  /// 跨源聚合搜索：并发打所有给定站源，返回归一去重后的结果。
  Future<CatalogPage> searchAcross(List<String> sources, String query);

  /// 流式跨源搜索：每站回结果立即调 [onSite]，不等全部站回完。
  /// 默认实现走批回 [searchAcross] 再按站拆开回调。
  Future<void> searchAcrossProgressive(
    List<String> sources,
    String query, {
    required void Function(String source, List<Drama> items) onSite,
    bool Function()? shouldStop,
  }) async {
    if (shouldStop != null && shouldStop()) return;
    final page = await searchAcross(sources, query);
    final bySource = <String, List<Drama>>{};
    for (final item in page.items) {
      (bySource[item.source] ??= []).add(item);
    }
    for (final entry in bySource.entries) {
      if (shouldStop != null && shouldStop()) return;
      onSite(entry.key, entry.value);
    }
  }

  /// 单站搜索增量口（火蚁 AppRepository 同名同签名）：默认回
  /// 空页兜底（无单站搜索通道的实现用），真实现见
  /// [XiuxianAppRepository.searchProgress]。女优库 py 线路探活
  /// （actress_py_lines）按番号一站一词调用它走蜘蛛
  /// searchContent。
  Future<CatalogPage> searchProgress(String source, String query) async =>
      CatalogPage(const []);

  /// 演员库 115 网关：只有生产仓库有（凡人实现见
  /// [XiuxianAppRepository.actressPan115Gateway]）；测试假仓库
  /// 回 null，115 区/竞速 115 路不出现，其余行为不变（火蚁
  /// actressPan115GatewayOf 同口径）。消费点在
  /// actress_online_detail.dart 的 actressPan115GatewayOf——
  /// 它现仍按火蚁 NativeRepository 具体类判定，切片 3 改走
  /// 本抽象口后即生效。
  Pan115Gateway? actressPan115Gateway() => null;

  Future<String> cover(Drama drama, {bool force = false});

  Future<DramaDetail> detail(Drama drama);

  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
    int route = 0,
    bool adBlock = true,
  });
}

/// 修仙版实现：站客户端委托 + 库直链直通。
class XiuxianAppRepository extends AppRepository {
  XiuxianAppRepository({this._localLibrary});

  /// 本地兜底库（测试注入用；生产走单例，见 [detail]）。
  final WhosLocalLibrary? _localLibrary;

  /// 测试/入口注入用：直接拿现成实例当仓储。
  static final XiuxianAppRepository shared = XiuxianAppRepository();

  Future<DramaSiteContentClient?> _clientFor(String siteId) =>
      SourceRegistry.instance.clientFor(siteId);

  Drama _itemToDrama(String source, DramaSiteItem item) => Drama(
    id: item.id,
    source: source,
    title: item.title,
    cover: item.cover,
    description: item.remark,
  );

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async {
    final client = await _clientFor(source);
    if (client == null) throw AppFailure('该站源当前不可用');
    final rows = await client.categories();
    return [
      for (final row in rows) CatalogCategory(row.id, row.name),
    ];
  }

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
    Map<String, String> filters = const {},
  }) async {
    final client = await _clientFor(source);
    if (client == null) throw AppFailure('该站源当前不可用');
    if (query.trim().isNotEmpty) {
      final hits = await client.search(query.trim());
      return CatalogPage(
        [for (final hit in hits) _itemToDrama(source, hit)],
        page: 1,
      );
    }
    final result = await client.catalog(category, page);
    return CatalogPage(
      [for (final item in result.items) _itemToDrama(source, item)],
      hasMore: result.hasMore,
      page: page,
    );
  }

  @override
  Future<CatalogPage> searchAcross(
    List<String> sources,
    String query,
  ) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return CatalogPage(const []);
    final out = <Drama>[];
    final seen = <String>{};
    Future<void> worker(String source) async {
      DramaSiteContentClient? client;
      try {
        client = await _clientFor(source);
      } catch (_) {
        return;
      }
      if (client == null) return;
      List<DramaSiteItem> hits;
      try {
        hits = await client.search(trimmed);
      } catch (_) {
        return;
      }
      for (final hit in hits) {
        final drama = _itemToDrama(source, hit);
        if (seen.add('${drama.source}|${drama.id}')) out.add(drama);
      }
    }

    // 逐站串行：站数多、单站慢/挂是常态，并行 burst 会把出口打满。
    for (final source in sources) {
      await worker(source);
    }
    return CatalogPage(out);
  }

  /// searchProgress 真实现（照火蚁 NativeRepository 同批口径）：
  /// 凡人的单站搜索通道就是 [catalog] 带 query（内部走站客户
  /// 端 search / 蜘蛛 searchContent），按站搜一页即真实现。
  /// 同 (站, 词) 在途合并成一发、完成后 5 秒内复用结果——
  /// py 探活是一站一词一次，短缓存只挡重复重打，失败不进
  /// 缓存、下一轮照常重试。
  final _searchProgressInflight = <String, Future<CatalogPage>>{};
  final _searchProgressCache = <String, (DateTime, CatalogPage)>{};
  static const _searchProgressCacheTtl = Duration(seconds: 5);

  @override
  Future<CatalogPage> searchProgress(String source, String query) {
    final key = '$source\u0000$query';
    final cached = _searchProgressCache[key];
    if (cached != null &&
        DateTime.now().difference(cached.$1) < _searchProgressCacheTtl) {
      return Future.value(cached.$2);
    }
    final inflight = _searchProgressInflight[key];
    if (inflight != null) return inflight;
    final future = _searchProgressRun(key, source, query);
    _searchProgressInflight[key] = future;
    return future;
  }

  Future<CatalogPage> _searchProgressRun(
    String key,
    String source,
    String query,
  ) async {
    try {
      final page = await catalog(source, query: query);
      _searchProgressCache[key] = (DateTime.now(), page);
      return page;
    } finally {
      _searchProgressInflight.remove(key);
    }
  }

  Pan115Gateway? _actressPan115Gateway;

  @override
  Pan115Gateway actressPan115Gateway() =>
      _actressPan115Gateway ??= XiuxianPan115Gateway();

  @override
  Future<String> cover(Drama drama, {bool force = false}) async =>
      drama.cover;

  @override
  Future<DramaDetail> detail(Drama drama) async {
    // 本地兜底条目（whoslocal: 前缀）：详情就是库里那条直
    // 链，不许拿合成 id 去问站蜘蛛——蜘蛛不认这个 id 必抛
    // 错，点卡/封面预览就报「暂时取不到播放地址」，可卡上
    // 明明标着有资源和站点来源（2026-12-21 用户截图：日本
    // 无码 Pacopacomama 纯数字日期番号，库里有 8k 线路却
    // 取不到地址）。库里查不到这条才诚实抛错；查到但没
    // http 地址回空集，调用方报没有可播地址。
    if (isWhosLocalDrama(drama)) {
      final library = _localLibrary ?? WhosLocalLibrary.shared;
      await library.ensureLoaded();
      final work = await library.byIdAsync(whosLocalWorkIdOf(drama));
      if (work == null) throw AppFailure('这个视频暂时取不到播放地址');
      return whosLocalDetail(drama, work);
    }
    final client = await _clientFor(drama.source);
    if (client == null) throw AppFailure('该站源当前不可用');
    final loaded = await client.detail(drama.id);
    return _siteDetailToDramaDetail(drama, loaded);
  }

  DramaDetail _siteDetailToDramaDetail(
    Drama drama,
    DramaSiteDetail loaded,
  ) {
    final detailDrama = Drama(
      id: loaded.id,
      source: drama.source,
      sourceId: drama.sourceId,
      title: loaded.title,
      description: loaded.synopsis,
      cover: loaded.cover.isNotEmpty ? loaded.cover : drama.cover,
      episodes: loaded.episodes.length,
      category: loaded.extra['type_name'] ?? drama.category,
    );
    return DramaDetail(detailDrama, [
      for (var i = 0; i < loaded.episodes.length; i++)
        Episode({
          'id': loaded.episodes[i].videoId,
          'title': loaded.episodes[i].title,
          'flag': '正片',
          'currentEpisode': i + 1,
        }, i + 1),
    ]);
  }

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
    int route = 0,
    bool adBlock = true,
  }) async {
    // 库里直链：id / playId 本身就是地址，或 raw 标了 direct——
    // 直接回 plan，不碰站客户端（只走数据库令）。
    final direct = _directUrlOf(episode);
    if (direct != null) {
      final headers = _headersOf(episode.raw);
      // 带请求头的直链（115 f=3 直链：取链 UA 为空 + 下载会话
      // Cookie）必须经本地代理带头播：播放器核（EXO 的 create
      // 通道）根本没有 headers 参数，直链原样进播放器就是播放器
      // 自己的默认 UA、无 Cookie，115 CDN 按 f=3 校验直接回
      // 403（SSIS-419 实报：等待首帧 403、错误码 2004，三次重
      // 试同一条链）。站内集同款口径见下面的 _proxyIfNeeded，
      // 直链分支此前漏了这一跳。代理关着/起不来时 register 原
      // 样回原地址，不拦播放。
      final url =
          headers.isEmpty &&
              !isMissavShieldCdnUrl(direct) &&
              !isGetAvCdnUrl(direct)
          ? direct
          : await LocalMediaProxy.instance.register(
              targetUrl: direct,
              headers: headers,
            );
      return PlaybackPlan(
        url: url,
        headers: headers,
        needsParse: false,
      );
    }
    final client = await _clientFor(drama.source);
    if (client == null) throw AppFailure('该站源当前不可用');
    final episodeRef = DramaSiteEpisode(
      videoId: episode.id,
      title: episode.title,
      seriesId: drama.id,
    );
    final source = await client.playSource(episodeRef);
    final url = await _proxyIfNeeded(source);
    return PlaybackPlan(url: url, headers: const {}, needsParse: false);
  }

  /// 集里自带的直链地址：direct 标记优先，其次 id / playId / url。
  String? _directUrlOf(Episode episode) {
    final raw = episode.raw;
    for (final key in const ['id', 'playId', 'url']) {
      final value = raw[key];
      if (value is! String) continue;
      final text = value.trim();
      if (text.startsWith('http://') || text.startsWith('https://')) {
        if (key != 'id' || raw['direct'] == true || _looksLikeStream(text)) {
          return text;
        }
      }
    }
    return null;
  }

  /// id 是 http(s) 地址时，只在 direct 标记或流媒体形态下认作直链：
  /// 站内集的 id 常是视频 vid（如 '12345'），不是地址；但 whos 本地
  /// 详情的集 id 就是 hersav 直链（以 .m3u8 结尾），必须认。
  bool _looksLikeStream(String text) {
    final lower = text.toLowerCase();
    return lower.endsWith('.m3u8') ||
        lower.endsWith('.mp4') ||
        lower.contains('.m3u8?') ||
        lower.contains('.mp4?');
  }

  Map<String, String> _headersOf(Map<String, dynamic> raw) {
    final headers = raw['headers'];
    if (headers is! Map) return const {};
    return {
      for (final entry in headers.entries)
        if (entry.value is String) entry.key.toString(): entry.value as String,
    };
  }

  /// 取流结果 → 播放器可播地址（drama_site_play._proxyIfNeeded 同款
  /// 分支，减去蜘蛛 localProxy 会话那条——女优库直链不需要它）：
  /// 外来壳代理地址先解包，解得出上游就走本地代理转发（带播放头）；
  /// dict 头非空的直链经本地代理带上；其余直链原样。
  Future<String> _proxyIfNeeded(DramaPlaySource source) async {
    final url = source.url;
    if (_isForeignProxyUrl(url)) {
      final unwrapped = _unwrapForeignProxyUrl(url);
      if (unwrapped != null) {
        final headers = {...unwrapped.headers, ...source.headers};
        return LocalMediaProxy.instance.register(
          targetUrl: unwrapped.target,
          headers: headers,
        );
      }
      // 解不出（不透明令牌）：只能由蜘蛛自己的 localProxy 解析，
      // 适配层没有该会话，原样返回、播放器按原地址播，播不了时
      // 播放器自身报错，不在这里伪造地址。
      return url;
    }
    if ((source.headers.isNotEmpty ||
            isMissavShieldCdnUrl(url) ||
            isGetAvCdnUrl(url)) &&
        url.startsWith('http')) {
      return LocalMediaProxy.instance.register(
        targetUrl: url,
        headers: source.headers,
      );
    }
    return url;
  }

  /// 外来壳代理地址判定：回环 host + 路径含 proxy，且不是本代理
  /// 自己的会话地址。
  bool _isForeignProxyUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') return false;
    if (!uri.path.contains('proxy')) return false;
    return !LocalMediaProxy.instance.owns(url);
  }

  /// 外来壳代理地址解包：从 127.0.0.1:9978/proxy 这类地址里取出真正
  /// 的上游地址与查询里的头；取不出回空。
  ({String target, Map<String, String> headers})? _unwrapForeignProxyUrl(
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
}

/// 演员库详情页用的 115 网关（火蚁 Pan115Gateway 同签名同
/// 语义）：登录态/搜文件/取直链/离线提交与任务/本地已提交
/// 记录。所有方法失败都兜底成安全值（未登录同款处理），
/// 页面据此决定显隐，绝不抛错挡页。
///
/// 凡人侧类型原在火蚁 cloud_115_offline.dart 里随网关一同定
/// 义；凡人该文件只有 Pan115OfflineClient、没有网关抽象，
/// 故抽象落本适配层（切片 3 接 actress_magnet_play /
/// actress_magnet_enrich 的 import 时可从本文件取，或在
/// cloud_115_offline 侧转出口）。
abstract class Pan115Gateway {
  Future<bool> isLoggedIn();
  Future<CloudDriveFile?> findFileByCode(String code);
  Future<CloudDirectLink?> directLink(CloudDriveFile file);
  Future<List<Pan115OfflineTask>> listOfflineTasks();
  Future<bool> submitOffline(String url);
  Future<Set<String>> submittedHashes();
  Future<void> recordSubmitted(String hash);
}

/// 生产网关：走凡人网盘引擎单例（[CloudDriveFactory]），
/// 登录态与取链全部复用既有 115 链（引擎 pan115LoggedIn /
/// searchPan115Files / pan115DirectLink / pan115OfflineClient），
/// 不另起登录——与火蚁 EnginePan115Gateway 同口径。
class XiuxianPan115Gateway implements Pan115Gateway {
  /// 本地已提交记录键（infohash 集合）：与火蚁同键，自动离
  /// 线去重第一道。
  static const submittedPrefsKey = 'actress_pan115_submitted_hashes';

  @override
  Future<bool> isLoggedIn() async {
    try {
      return (await CloudDriveFactory.engine()).pan115LoggedIn;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<CloudDriveFile?> findFileByCode(String code) async {
    try {
      final files = await (await CloudDriveFactory.engine())
          .searchPan115Files(code);
      return pan115FileForCode(files, code);
    } catch (_) {
      return null;
    }
  }

  /// 直链内存缓存（照火蚁口径：按文件 pickcode 键、TTL
  /// 10 分钟，取过的链短时内复用、过期重取）。
  final _linkCache = <String, (CloudDirectLink, DateTime)>{};
  static const _linkTtl = Duration(minutes: 10);

  @override
  Future<CloudDirectLink?> directLink(CloudDriveFile file) async {
    final pickcode = file.extra['pickcode'] ?? '';
    final key = pickcode.isNotEmpty ? pickcode : file.id;
    final cached = _linkCache[key];
    if (cached != null && DateTime.now().difference(cached.$2) < _linkTtl) {
      return cached.$1;
    }
    try {
      final link = await (await CloudDriveFactory.engine())
          .pan115DirectLink(file);
      if (key.isNotEmpty) {
        _linkCache[key] = (link, DateTime.now());
      }
      return link;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<Pan115OfflineTask>> listOfflineTasks() async {
    try {
      final client = (await CloudDriveFactory.engine())
          .pan115OfflineClient();
      if (client == null) return const [];
      return await client.listTasks();
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<bool> submitOffline(String url) async {
    try {
      final client = (await CloudDriveFactory.engine())
          .pan115OfflineClient();
      if (client == null) return false;
      return (await client.submitOffline(url)).ok;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Set<String>> submittedHashes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getStringList(submittedPrefsKey) ?? const []).toSet();
    } catch (_) {
      return const {};
    }
  }

  @override
  Future<void> recordSubmitted(String hash) async {
    if (hash.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = (prefs.getStringList(submittedPrefsKey) ?? const [])
          .toSet();
      if (current.add(hash)) {
        await prefs.setStringList(submittedPrefsKey, current.toList());
      }
    } catch (_) {
      // 记录失败不挡提交流程（任务列表去重还在）。
    }
  }
}
