import 'dart:async';

import 'api_client.dart';
import 'site_id_utils.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'local_db_site_content.dart';
import 'm3u_export_db.dart';
import 'midnight_gate.dart';
import 'source_registry.dart';

/// 一个站的一组搜索结果（站源搜索与全局搜索共用）。
class DramaSiteSearchResult {
  const DramaSiteSearchResult({
    required this.siteId,
    required this.siteName,
    required this.items,
    this.contentType = ContentType.mixed,
    this.readingCore = false,
  });

  final String siteId;
  final String siteName;
  final List<DramaSiteItem> items;

  /// 该站的内容类型：全局搜索按它分组标「视频/小说/漫画/听书」；
  /// 站源搜索不区分类型，默认综合。
  final ContentType contentType;

  /// 是否核心阅读站：这类站打开时必须走阅读客户端（见
  /// [GlobalSearchTarget.readingCore] 的撞名说明）。
  final bool readingCore;
}

/// 单站结果一出来就回调（渐进上屏）：不等全部站搜完，
/// 快站结果先显示，慢站/死站不拖住整页（搜索卡顿修复）。
typedef SearchResultCallback = void Function(DramaSiteSearchResult result);

/// 全局/站源搜索并发上限：此前几百站同时扇出，请求在网关后
/// 排队、py/js 引擎与解析挤主线程，输入与滚动一起卡。
/// 12 路池子滚动取站，快站先回、慢站占位不扩散。
const int kSearchConcurrency = 12;

/// 搜索结果内存缓存（同词重搜/切页签回来看秒出）：5 分钟、
/// 最多 20 条，过期重搜。只缓存生产路（注入假客户端不缓存）。
final Map<String, ({DateTime at, List<DramaSiteSearchResult> results})>
_searchCache = {};

List<DramaSiteSearchResult>? _cachedSearch(String key) {
  final hit = _searchCache[key];
  if (hit == null) return null;
  if (DateTime.now().difference(hit.at) > const Duration(minutes: 5)) {
    _searchCache.remove(key);
    return null;
  }
  return hit.results;
}

void _storeSearchCache(String key, List<DramaSiteSearchResult> results) {
  _searchCache.remove(key);
  _searchCache[key] = (at: DateTime.now(), results: results);
  while (_searchCache.length > 20) {
    _searchCache.remove(_searchCache.keys.first);
  }
}

/// 测试用：清搜索缓存。
void clearSearchResultCacheForTest() => _searchCache.clear();

/// 并发池：[concurrency] 个 worker 滚动取任务，结果按完成
/// 顺序回调 [onDone]，最终列表保持任务原序（站表序）。
Future<List<R?>> _runSearchPool<T, R>(
  List<T> tasks,
  int concurrency,
  Future<R?> Function(T task) run, {
  void Function(R result)? onDone,
}) async {
  final results = List<R?>.filled(tasks.length, null);
  var next = 0;
  Future<void> worker() async {
    while (next < tasks.length) {
      final index = next++;
      final result = await run(tasks[index]);
      results[index] = result;
      if (result != null) onDone?.call(result);
    }
  }

  final workers = concurrency.clamp(1, tasks.isEmpty ? 1 : tasks.length);
  await Future.wait([for (var i = 0; i < workers; i++) worker()]);
  return results;
}

/// 本地库进全局搜索：按库里各站分别成组，站名后挂“·本地库”作
/// 来源标识，与线上站同列展示，不替换任何线上站的结果。
Future<List<DramaSiteSearchResult>> searchLocalDbSites(
  String query, {
  required M3uExportDbSink dbSink,
  required bool gateOpen,
}) async {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const [];
  final categories = await dbSink.listCategories(gateOpen: gateOpen);
  final siteNames = <String, String>{};
  for (final category in categories) {
    siteNames.putIfAbsent(category.siteId, () => category.siteName);
  }
  final groups = <DramaSiteSearchResult>[];
  for (final entry in siteNames.entries) {
    final client = LocalDbContentClient(dbSiteId: entry.key, dbSink: dbSink);
    final items = await client.search(trimmed);
    if (items.isNotEmpty) {
      groups.add(
        DramaSiteSearchResult(
          siteId: 'localdb:${entry.key}',
          siteName: '${entry.value}·本地库',
          items: items,
        ),
      );
    }
  }
  return groups;
}

/// 标签名转站源搜索词：资产里部分站的标签名自带站方计数后缀
/// （如 okxxx 的 `1080p (896)`、`18 (3122)`，见
/// `unified_category_work/tags_notes.md`），原样当关键词搜不到；
/// 只去尾部 ` (数字)`，名字其余部分一字不动。
String tagSearchQuery(String tagName) =>
    tagName.trim().replaceFirst(RegExp(r' \(\d+\)$'), '');

/// 按站分组搜全部可见站源（[SearchPage] 的「站源」页签）。
///
/// [siteIds] 有值时只搜这些站：标签页点标签只搜该标签名下的站
/// （`UnifiedVideoCategories.tagSitesFor` 给出的站），不向 200 多站
/// 全量扇出——全量扇出时请求在 [RequestGate]（16 并发）后排队，
/// 排在后面的站（wohs/jable/okxxx 都在站表尾部）45 秒预算耗在排队
/// 上、一个都没跑到就超时回空，页上只剩「站源里没有搜到相关内容」。
/// 只搜标签的站时并行数 <= 门限，并发一次跑完。
/// 限定站时不同时并本地库：本地库没有标签映射，按站搜不到它。
Future<List<DramaSiteSearchResult>> searchAllDramaSites(
  String query, {
  M3uExportDbSink? dbSink,
  Set<String>? siteIds,
  SearchResultCallback? onResult,
}) async {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const [];
  final cacheKey = dbSink == null
      ? 'drama|$trimmed|${(siteIds?.toList()?..sort())?.join(',') ?? ''}'
      : null;
  if (cacheKey != null) {
    final cached = _cachedSearch(cacheKey);
    if (cached != null) {
      for (final result in cached) {
        onResult?.call(result);
      }
      return cached;
    }
  }
  await SourceRegistry.instance.load();
  await MidnightGate.ensureLoaded();
  final gateOpen = MidnightGate.activated.value;
  final sites = [
    for (final site in SourceRegistry.instance.visibleDramaSites())
      if (site.id != 'original' &&
          (siteIds == null || siteIds.contains(site.id)) &&
          (gateOpen || !MidnightGate.isAdultName(site.name)))
        site,
  ];
  // 本地库与线上站并行、谁先回谁先上屏（缓存优先），
  // 不再等全部线上站搜完才并本地库。
  final localFuture = siteIds != null
      ? Future<List<DramaSiteSearchResult>>.value(const [])
      : searchLocalDbSites(
              trimmed,
              dbSink: dbSink ?? HiveM3uExportDb.instance,
              gateOpen: gateOpen,
            )
            .then((groups) {
              for (final group in groups) {
                onResult?.call(group);
              }
              return groups;
            })
            .catchError((_) => const <DramaSiteSearchResult>[]);
  // 并发池滚动搜：客户端解析也在池内，不再串行 await 几百站
  // 建客户端（旧口径光建客户端就卡半天才开始搜）。
  final pooled = await _runSearchPool(sites, kSearchConcurrency, (site) async {
    try {
      final client = await SourceRegistry.instance.clientFor(site.id);
      if (client == null) return null;
      final items = await client
          .search(trimmed)
          .timeout(ApiClient.dramaSearchTimeout + const Duration(seconds: 5));
      if (items.isEmpty) return null;
      return DramaSiteSearchResult(
        siteId: site.id,
        siteName: site.name,
        items: items,
      );
    } catch (_) {
      return null;
    }
  }, onDone: onResult);
  final merged = [for (final result in pooled) ?result];
  merged.addAll(await localFuture);
  if (cacheKey != null) _storeSearchCache(cacheKey, merged);
  return merged;
}

/// 全局搜索里一条结果的类型标签：视频 / 小说 / 漫画 / 听书 / 综合。
/// 与 [ContentTypeLabel.label] 不同：视频站在这里标「视频」不标「影视」，
/// 与四种内容的叫法一致。
String globalSearchTypeLabel(ContentType type) => switch (type) {
  ContentType.video => '视频',
  ContentType.novel => '小说',
  ContentType.comic => '漫画',
  ContentType.audio => '听书',
  ContentType.mixed => '综合',
  ContentType.music => '音乐',
};

/// 全局搜索的目标站：一个可搜的站。
///
/// 三块来源拼在一起：短剧区站表行（[dramaSites]）、登记条目（py 种子 /
/// jar 内置 / 用户导入）、核心阅读站（[coreReadingSiteIds]）。午夜 jar
/// 内置站也收（与 [SourceRegistry.visibleDramaSites] 不同，那张表不收
/// 它们，站源搜索因此搜不到它们）；已排除的死站根本不在登记表里，自然
/// 不会进来。TG 频道 103 个是 jar 站里的一个条目（ZakaTg），搜它就是
/// 调该条目的客户端，不按频道扇出。
class GlobalSearchTarget {
  const GlobalSearchTarget({
    required this.id,
    required this.name,
    required this.contentType,
    this.readingCore = false,
  });

  /// 站 id：站表裸 id、登记条目 id（`seed_<id>` / `jar:<jarId>:<key>` /
  /// 导入 id），阅读站是核心站 id。
  final String id;
  final String name;
  final ContentType contentType;

  /// 是否核心阅读站：这类站的客户端走 [readingSiteContentClient]，
  /// 不走登记表解析——`hongguo` 这个 id 视频站与听书站撞名，登记表
  /// 解析会抢先拿到视频客户端，打开时必须按这个标记走阅读客户端。
  final bool readingCore;
}

/// 全局搜索的站表（纯函数，可单测）：以登记表为准，全量收录，一个不落。
///
/// - 站表行：[dramaSites] 全部（被用户关掉的除外），一律按视频站算；
/// - 登记条目：`custom` 里已启用、可搜的六种（MacCMS / py / jar / JS /
///   XBPQ / 阅读），已有裸站行代表的（种子 id、jar key 归一化后与裸行
///   相同）不重复列，与 [SourceRegistry.visibleDramaSites] 同款去重，
///   但午夜 jar 内置站也收；
/// - 核心阅读站：[coreReadingSiteIds] 全收，类型走 [coreReadingKinds]，
///   不与裸行去重（视频红果与红果听书是两个源）。
///
/// 过滤：[types] 有值时只留这些类型；[siteIds] 有值时只留这些站；
/// [shortDramaOnly] 只留短剧站（站表 id 或站名判据，与短剧区
/// 共用 [isShortDramaSite]）。`original`（番茄原始短剧站）不进：后端
/// 搜索已覆盖它，站源搜索不重复查（与 [searchAllDramaSites] 同款）。
/// 门禁已删（空壳版去游戏，2026-12-10）：全部站都可搜。
List<GlobalSearchTarget> globalSearchTargets({
  required List<DramaSite> dramaSiteRows,
  required List<SourceEntry> customEntries,
  required bool Function(String siteId) isBuiltinEnabled,
  Set<ContentType>? types,
  Set<String>? siteIds,
  bool shortDramaOnly = false,
  bool includeReadingCore = true,
}) {
  bool passesType(ContentType type) => types == null || types.contains(type);
  bool passesScope(String id) => siteIds == null || siteIds.contains(id);
  bool passesShortDrama(String id, String name) =>
      !shortDramaOnly || isShortDramaSite(adultSiteIdForUnifiedId(id), name);

  // 裸站行集合：与 visibleDramaSites 同款，取全部已启用裸行（过滤前），
  // 登记条目归一化后撞上它就不再重复列；裸行被关掉时条目不跟着藏。
  final bareKeys = <String>{
    for (final site in dramaSiteRows)
      if (isBuiltinEnabled(site.id)) adultSiteIdForUnifiedId(site.id),
  };
  final targets = <GlobalSearchTarget>[];
  for (final site in dramaSiteRows) {
    if (site.id == 'original') continue;
    if (!isBuiltinEnabled(site.id)) continue;
    if (!passesType(ContentType.video) ||
        !passesScope(site.id) ||
        !passesShortDrama(site.id, site.name)) {
      continue;
    }
    targets.add(
      GlobalSearchTarget(
        id: site.id,
        name: site.name,
        contentType: ContentType.video,
      ),
    );
  }
  for (final entry in customEntries) {
    if (!entry.enabled) continue;
    if (entry.kind != SourceKind.customMaccms &&
        entry.kind != SourceKind.pyImport &&
        entry.kind != SourceKind.jarImport &&
        entry.kind != SourceKind.jsImport &&
        entry.kind != SourceKind.xbpqImport &&
        entry.kind != SourceKind.legadoImport &&
        entry.kind != SourceKind.wasmPlugin &&
        entry.kind != SourceKind.hopePlugin &&
        entry.kind != SourceKind.idjPlugin) {
      continue;
    }
    if (bareKeys.contains(adultSiteIdForUnifiedId(entry.id))) continue;
    // 音乐全删（2026-12-18 用户报又添加回来）：综合/站源搜索
    // 不再收 music 站，搜不到也打不开。
    if (entry.contentType == ContentType.music) continue;
    final type = entry.contentType;
    if (!passesType(type) ||
        !passesScope(entry.id) ||
        !passesShortDrama(entry.id, entry.name)) {
      continue;
    }
    targets.add(
      GlobalSearchTarget(id: entry.id, name: entry.name, contentType: type),
    );
  }
  if (includeReadingCore) {
    for (final id in coreReadingSiteIds) {
      final kind = coreReadingKinds[id] ?? 'novel';
      final type = ContentTypeLabel.fromKey(kind);
      final name = coreReadingSiteNames[id] ?? id;
      if (!passesType(type) ||
          !passesScope(id) ||
          !passesShortDrama(id, name)) {
        continue;
      }
      targets.add(
        GlobalSearchTarget(
          id: id,
          name: name,
          contentType: type,
          readingCore: true,
        ),
      );
    }
  }
  return targets;
}

/// 全局搜索的客户端解析：默认走登记表 / 阅读工厂；测试注入假客户端用。
typedef GlobalSearchClientResolver =
    Future<DramaSiteContentClient?> Function(GlobalSearchTarget target);

Future<DramaSiteContentClient?> _defaultGlobalSearchClient(
  GlobalSearchTarget target,
) {
  if (target.readingCore) {
    return Future.value(readingSiteContentClient(target.id));
  }
  return SourceRegistry.instance.clientFor(target.id);
}

/// 对一批目标站并行搜索（执行层，可单测）：单站超时 / 报错 / 无客户端
/// 只回空组，不拖垮整次搜索；只有出结果的站才进返回列表。
Future<List<DramaSiteSearchResult>> searchGlobalTargets(
  String query,
  List<GlobalSearchTarget> targets, {
  GlobalSearchClientResolver? clientResolver,
  Duration? perSiteTimeout,
  SearchResultCallback? onResult,
  int concurrency = kSearchConcurrency,
}) async {
  final trimmed = query.trim();
  if (trimmed.isEmpty || targets.isEmpty) return const [];
  final resolve = clientResolver ?? _defaultGlobalSearchClient;
  final timeout =
      perSiteTimeout ??
      ApiClient.dramaSearchTimeout + const Duration(seconds: 5);
  // 并发池 + 渐进回调：旧口径 Future.wait 几百站全扇出、等最慢
  // 一站（50 秒超时）才整批上屏，看着就是搜索卡死。
  final pooled = await _runSearchPool(targets, concurrency, (target) async {
    try {
      final client = await resolve(target);
      if (client == null) return null;
      final items = await client.search(trimmed).timeout(timeout);
      if (items.isEmpty) return null;
      return DramaSiteSearchResult(
        siteId: target.id,
        siteName: target.name,
        items: items,
        contentType: target.contentType,
        readingCore: target.readingCore,
      );
    } catch (_) {
      return null;
    }
  }, onDone: onResult);
  return [for (final result in pooled) ?result];
}

/// 全局搜索：查全部内置站 + 用户导入站 + 核心阅读站（登记表为准）。
///
/// [types] / [shortDramaOnly] 按页签过滤（综合不过滤；小说 / 漫画 /
/// 听书按类型；短剧 / 漫剧按视频 + 短剧）；[siteIds] 有值时只搜这些站
/// （标签页限定范围）。单站失败不拖垮整次搜索（见 [searchGlobalTargets]）。
/// 本地库与 [searchAllDramaSites] 同款并入（限定站时不并）。
Future<List<DramaSiteSearchResult>> searchAllSites(
  String query, {
  Set<ContentType>? types,
  bool shortDramaOnly = false,
  Set<String>? siteIds,
  M3uExportDbSink? dbSink,
  GlobalSearchClientResolver? clientResolver,
  Duration? perSiteTimeout,
  SearchResultCallback? onResult,
}) async {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const [];
  final cacheKey = clientResolver == null && dbSink == null
      ? 'all|$trimmed|${(types?.map((t) => t.name).toList()?..sort())?.join(',') ?? ''}'
            '|$shortDramaOnly|${(siteIds?.toList()?..sort())?.join(',') ?? ''}'
      : null;
  if (cacheKey != null) {
    final cached = _cachedSearch(cacheKey);
    if (cached != null) {
      for (final result in cached) {
        onResult?.call(result);
      }
      return cached;
    }
  }
  await SourceRegistry.instance.load();
  final targets = globalSearchTargets(
    dramaSiteRows: dramaSites,
    customEntries: SourceRegistry.instance.custom,
    isBuiltinEnabled: SourceRegistry.instance.isBuiltinEnabled,
    types: types,
    siteIds: siteIds,
    shortDramaOnly: shortDramaOnly,
  );
  // 本地库并行先行（缓存优先上屏），不等线上几百站搜完。
  final localFuture = siteIds != null
      ? Future<List<DramaSiteSearchResult>>.value(const [])
      : searchLocalDbSites(
              trimmed,
              dbSink: dbSink ?? HiveM3uExportDb.instance,
              gateOpen: true,
            )
            .then((groups) {
              for (final group in groups) {
                onResult?.call(group);
              }
              return groups;
            })
            .catchError((_) => const <DramaSiteSearchResult>[]);
  final merged = [...await searchGlobalTargets(
    trimmed,
    targets,
    clientResolver: clientResolver,
    perSiteTimeout: perSiteTimeout,
    onResult: onResult,
  )];
  merged.addAll(await localFuture);
  if (cacheKey != null) _storeSearchCache(cacheKey, merged);
  return merged;
}
