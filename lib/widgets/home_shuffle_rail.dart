import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../actress/actress_search_match.dart' show matchesSearchTokens;
import '../cloud_drive/cloud_drive_factory.dart' show CloudDriveFactory;
import '../cloud_drive/cloud_providers.dart' show cloudDriveDisplayNames;
import '../cloud_drive/pan_media_wall.dart'
    show PanMediaWallEntry, buildPanMediaWall;
import '../cloud_drive/pan_scrape_auto_queue.dart' show PanScrapeAutoQueue;
import '../cloud_drive/pan_scrape_settings.dart' show PanScrapeSettingsStore;
import '../models/media_item.dart';
import '../services/drama_site_content.dart';
import '../services/midnight_gate.dart';
import '../services/site_id_utils.dart';
import '../services/source_registry.dart';
import 'home/home_cell_blocks.dart' show HomeBlockMore;
import 'home/home_shelf.dart' show HomeSectionHeader;
import 'series_detail/moyi_detail_theme.dart';

/// 首页「随机推荐」轨道：从成人站 + 随机影视站各抽几条影片混在一起。
///
/// 2026-12-08 用户令：首页推荐要把成人站与随机站的影片**混进来**（混淆，
/// 不按来源分段、不露站名），点卡片直接进壳里的站点详情 → 播放器，
/// **不跳转到该站点**（条目 source 打 `engine:<siteId>`，主页按此前缀
/// 走 `openDramaSiteItem`，全程在本 App 内）。
///
/// 取数口径：
/// - 候选 = 已启用且 `contentType` 在 {video, mixed} 的登记站 + 核心影视站；
/// - 成人站（🔞 前缀或 extra.isAdult）先随机挑 1 个，其余普通站再随机挑几个；
/// - 每站取「首个非 author 分类」的第一页（最多 20 条），拿不到就跳过；
/// - 汇总后整批打乱，取前 [limit] 条——顺序每次进页都不一样，这就是"混淆"。
class HomeShuffleFilmRail extends StatefulWidget {
  const HomeShuffleFilmRail({
    super.key,
    this.onOpen,
    this.onMore,
    this.loader,
    this.limit = 12,
    this.loadTimeout = const Duration(seconds: 12),
  });

  final void Function(MediaItem item)? onOpen;

  /// 「更多」入口（标题行右边）：不传时进推荐全量网格页。
  final VoidCallback? onMore;

  /// 预览/测试注入假数据：不为空时不走网络。
  final Future<List<MediaItem>> Function()? loader;

  final int limit;

  /// 整轨加载上限：超时不再转圈，走缓存/重试兜底（2026-12-09 真机
  /// 随机推荐无限转圈定根：各站取数无超时、Future.wait 等最慢一站，
  /// 冷启 clientFor 还能等站点库装载 120 秒，JS 站单次 eval 上限 40 秒
  /// 且分类+列表串行，12.70 猫源整包加载后更慢）。
  final Duration loadTimeout;

  /// 上次成功取到的条目（进程内缓存）：重进首页先出缓存再后台刷新。
  static var cache = const <MediaItem>[];

  /// 缓存所属轮换（半日种子）：跨轮缓存不复用，换新一批。
  static int? cacheRotation;

  @visibleForTesting
  static void clearCacheForTest() {
    cache = const [];
    cacheRotation = null;
  }

  @override
  State<HomeShuffleFilmRail> createState() => _HomeShuffleFilmRailState();
}

class _HomeShuffleFilmRailState extends State<HomeShuffleFilmRail> {
  var _loading = true;
  var _failed = false;
  var _items = const <MediaItem>[];

  @override
  void initState() {
    super.initState();
    if (HomeShuffleFilmRail.cache.isNotEmpty &&
        HomeShuffleFilmRail.cacheRotation ==
            homeRecommendRotationSeed(DateTime.now())) {
      // 退出网盘登录后重进首页：缓存里该盘刮削卡先摘掉，
      // 不等刷新回来才消失（登录了才推荐、没登录不推荐）。
      final loggedIn = {
        for (final entry in SourceRegistry.instance.cloudDriveEntries)
          if (entry.id.startsWith('cloud:')) entry.id.substring(6),
      };
      _items = filterRecommendByLoggedInDrives(
        HomeShuffleFilmRail.cache,
        loggedIn,
      );
      HomeShuffleFilmRail.cache = _items;
      _loading = _items.isEmpty;
    }
    _load();
  }

  Future<void> _load() async {
    if (_items.isEmpty) {
      setState(() {
        _loading = true;
        _failed = false;
      });
    }
    try {
      final items =
          await (widget.loader != null
                  ? widget.loader!()
                  : loadShuffleFilmItems(limit: widget.limit))
              .timeout(widget.loadTimeout);
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (items.isNotEmpty) {
          _items = items;
          HomeShuffleFilmRail.cache = items;
          HomeShuffleFilmRail.cacheRotation = homeRecommendRotationSeed(
            DateTime.now(),
          );
          _failed = false;
        } else if (_items.isEmpty) {
          // 真空（无候选站/全站无内容）：整块隐藏，不留空标题。
          _failed = false;
        }
      });
    } catch (_) {
      // 超时/异常：有缓存继续显示缓存；没缓存出重试行，不无限转圈。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = _items.isEmpty;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // 没有内容就整块不占位：没有成人站 / 没解锁的用户不该看到一条空标题。
    if (!_loading && _items.isEmpty && !_failed) {
      // slivers 里只能放 sliver：空态用 SliverToBoxAdapter 包一层。
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    final scaler = MediaQuery.textScalerOf(context);
    // 轨道高 = 封面高 + 间距 8 + 两行标题；卡片宽由封面高按 3:4 反推，
    // 这样文字放大时卡片跟着变宽，不会把标题挤出格。
    const coverHeight = 132.0;
    final textHeight = scaler.scale(13) * 1.35 * 2;
    final railHeight = coverHeight + 8 + textHeight;
    return SliverToBoxAdapter(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          HomeSectionHeader(
            title: '推荐',
            action: HomeBlockMore(
              key: const ValueKey('home-recommend-more'),
              onTap: widget.onMore ?? () => _openMore(context),
            ),
          ),
          if (_failed && _items.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '暂时没取到推荐',
                      style: TextStyle(fontSize: 13, color: Colors.white70),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('home-shuffle-retry'),
                    onPressed: _load,
                    child: const Text('重试'),
                  ),
                ],
              ),
            )
          else if (_loading)
            SizedBox(
              height: railHeight,
              child: const Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            SizedBox(
              height: railHeight,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                itemCount: _items.length,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (context, index) =>
                    _tile(context, _items[index], railHeight),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tile(BuildContext context, MediaItem item, double height) {
    final scaler = MediaQuery.textScalerOf(context);
    final textHeight = scaler.scale(13) * 1.35 * 2;
    final coverHeight = height - 8 - textHeight;
    final width = coverHeight * 3 / 4;
    return SizedBox(
      width: width,
      child: InkWell(
        key: ValueKey('home-shuffle-${item.id}'),
        borderRadius: BorderRadius.circular(10),
        onTap: widget.onOpen == null ? null : () => widget.onOpen!(item),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: AspectRatio(
                aspectRatio: 3 / 4,
                child: item.cover.isEmpty
                    ? Container(color: moyiDarkCardFill)
                    : Image.network(
                        item.cover,
                        fit: BoxFit.cover,
                        cacheWidth:
                            (width * MediaQuery.devicePixelRatioOf(context))
                                .ceil(),
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) =>
                            Container(color: moyiDarkCardFill),
                      ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              // 标题原样显示：不拼站名、不加来源标签，混在推荐里不分家。
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 13,
                height: 1.35,
                color: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openMore(BuildContext context) {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => _HomeRecommendMorePage(
          onOpen: widget.onOpen,
          loader: widget.loader,
        ),
      ),
    );
  }
}

/// 推荐全量页（2026-12-20 用户令标题行右边「更多」）：同取数口径
/// 扩到 60 条网格，点卡走站内详情与轨道同路。
class _HomeRecommendMorePage extends StatefulWidget {
  const _HomeRecommendMorePage({this.onOpen, this.loader});

  final void Function(MediaItem item)? onOpen;
  final Future<List<MediaItem>> Function()? loader;

  @override
  State<_HomeRecommendMorePage> createState() => _HomeRecommendMorePageState();
}

class _HomeRecommendMorePageState extends State<_HomeRecommendMorePage> {
  var _loading = true;
  var _items = const <MediaItem>[];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final items =
          await (widget.loader != null
                  ? widget.loader!()
                  : loadShuffleFilmItems(limit: 60))
              .timeout(const Duration(seconds: 20));
      if (!mounted) return;
      setState(() {
        _loading = false;
        _items = items;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('推荐')),
      body: _loading
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : _items.isEmpty
          ? const Center(child: Text('暂时没取到推荐'))
          : GridView.builder(
              padding: const EdgeInsets.all(16),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 16,
                crossAxisSpacing: 10,
                childAspectRatio: 0.52,
              ),
              itemCount: _items.length,
              itemBuilder: (context, index) {
                final item = _items[index];
                return InkWell(
                  key: ValueKey('home-recommend-more-${item.id}'),
                  onTap: widget.onOpen == null
                      ? null
                      : () => widget.onOpen!(item),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: item.cover.isEmpty
                              ? Container(color: moyiDarkCardFill)
                              : Image.network(
                                  item.cover,
                                  fit: BoxFit.cover,
                                  width: double.infinity,
                                  errorBuilder: (_, _, _) =>
                                      Container(color: moyiDarkCardFill),
                                ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        item.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13, height: 1.35),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

/// 首页随机影视候选站（纯函数，供测试）：内置、市场与自导
/// 视频站都可进轮播/随机推荐，不能再把随包内置整批排除——
/// 全新装还没装市场站时旧口径候选恒空，首页轮播整段消失。
/// 只收能真建客户端的行；同站平行行按区+归一 id 去重，插件
/// 行与内置行仍各算一份。没开 18 时成人站不进候选，也不许
/// 在候选为空时被兜底捞回。
List<SourceEntry> homeShuffleCandidateEntries(
  Iterable<SourceEntry> entries, {
  required bool adultEnabled,
}) {
  final seen = <String>{};
  final out = <SourceEntry>[];
  for (final entry in entries) {
    if (!entry.enabled ||
        (entry.contentType != ContentType.video &&
            entry.contentType != ContentType.mixed) ||
        isMidnightJarBuiltin(entry) ||
        !SourceRegistry.entryCanBuildClient(entry)) {
      continue;
    }
    final isAdult =
        entry.extra['isAdult'] == true || MidnightGate.isAdultName(entry.name);
    if (isAdult && !adultEnabled) continue;
    final canon =
        (entry.extra['sqlCanon'] as String?)?.trim().isNotEmpty == true
        ? entry.extra['sqlCanon'] as String
        : (entry.extra['seedId'] as String?)?.trim().isNotEmpty == true
        ? entry.extra['seedId'] as String
        : adultSiteIdForUnifiedId(entry.id);
    // 内置裸行/seed/sql 平行行推导区可能不同，候选去重只把
    // 市场插件行单独算一份，其余同归一 id 只留第一条能播的行。
    final zone = siteZoneOfEntry(entry) == 'plugin' ? 'plugin' : 'local';
    final key = '$zone:$canon';
    if (seen.add(key)) out.add(entry);
  }
  return out;
}

/// 首页推荐轮换种子（纯函数，供测试）：一天两轮，上午（0-11 时）
/// 与下午（12-23 时）各一种子，半日内稳定、次轮换新。
int homeRecommendRotationSeed(DateTime now) =>
    (now.year * 10000 + now.month * 100 + now.day) * 2 +
    (now.hour >= 12 ? 1 : 0);

/// 取「推荐」的影片：成人站 + 随机影视站，混排打散。
///
/// 站与条目都随机会让每次进首页不一样，靠的是 [random]（测试可注入固定种子）。
Future<List<MediaItem>> loadShuffleFilmItems({
  Random? random,
  int limit = 12,
  int extraStations = 3,
  Duration stationTimeout = const Duration(seconds: 8),
  Duration overallTimeout = const Duration(seconds: 10),
}) async {
  // 每日轮换两次（2026-12-20 用户令）：上午/下午各一轮，半日内
  // 种子稳定、选站与混排顺序不变，跨午/跨日自动换一批。
  final rng = random ?? Random(homeRecommendRotationSeed(DateTime.now()));
  // 整批总预算从进门算：旧口径登记表装载 8 秒+站点批 10 秒+
  // 刮削 3 秒串行叠加可达 21 秒，超过轨道自己的 12 秒上限，
  // 数据还没回来轨道先判超时摆重试（2026-12-27 卡刷新同类扫）。
  final watch = Stopwatch()..start();
  Duration remaining() {
    final left = overallTimeout - watch.elapsed;
    return left > Duration.zero ? left : Duration.zero;
  }

  try {
    await MidnightGate.ensureLoaded().timeout(const Duration(seconds: 3));
  } catch (_) {}
  try {
    await SourceRegistry.instance.load().timeout(
      remaining() < const Duration(seconds: 4)
          ? remaining()
          : const Duration(seconds: 4),
    );
  } catch (_) {
    // 登记表装载慢就用已装载部分继续，不把整轨拖死。
  }
  final registry = SourceRegistry.instance;
  final candidates = homeShuffleCandidateEntries(
    registry.custom,
    adultEnabled: MidnightGate.activated.value,
  );
  // 网盘刮削视频混入推荐（12.89 用户令）：与站点推荐同轨
  // 混排打散、不单独开区；只推刮到的视频（文件夹/未识别/
  // 广告组不进），点开种条目直达详情播放不进网盘。刮削库
  // 空/没登录时为空批，推荐保持原样。
  final scrapedFuture = loadScrapedRecommendItems(rng: rng);

  bool isAdult(SourceEntry entry) =>
      entry.extra['isAdult'] == true || MidnightGate.isAdultName(entry.name);

  final adult = MidnightGate.activated.value
      ? (candidates.where(isAdult).toList()..shuffle(rng))
      : <SourceEntry>[];
  final normal = candidates.where((entry) => !isAdult(entry)).toList()
    ..shuffle(rng);

  final picked = <SourceEntry>[];
  // 成人站最多混 2 个（用户要的是"混进来"，不是整屏成人）。
  picked.addAll(adult.take(2));
  picked.addAll(normal.take(extraStations));

  Future<List<MediaItem>> fetchOne(SourceEntry entry) async {
    try {
      final client = await registry.clientFor(entry.id);
      if (client == null) return const [];
      final categories = await client.categories();
      var tried = 0;
      for (final category in categories) {
        if (category.id == 'author') continue;
        if (tried >= 2) break;
        tried++;
        final page = await client.catalog(category.id, 1);
        if (page.items.isEmpty) continue;
        // 首页推荐必须视频（2026-12-12 用户令）：目录卡（女优/
        // 分类/标签 folder）不进推荐，先滤再取数，不占名额；
        // 不够就少推，不拿文件夹凑。
        return [
          for (final item
              in page.items
                  .where(
                    (item) =>
                        !item.isFolder &&
                        item.id.isNotEmpty &&
                        item.title.isNotEmpty,
                  )
                  .take(8))
            _shuffleItem(item, entry),
        ];
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  // 每站 8 秒封顶、整批剩余预算封顶：慢站/挂站直接弃，先到的
  // 先用，不再等最慢一站把整轨拖成无限转圈。
  final batches = <List<MediaItem>>[];
  try {
    await Future.wait([
      for (final entry in picked)
        fetchOne(entry)
            .timeout(
              remaining() < stationTimeout ? remaining() : stationTimeout,
              onTimeout: () => const <MediaItem>[],
            )
            .then(batches.add),
    ]).timeout(remaining());
  } on TimeoutException {
    // 用已到批次继续混排。
  }
  final items = [for (final batch in batches) ...batch];
  try {
    items.addAll(
      await scrapedFuture.timeout(
        remaining() < const Duration(seconds: 3)
            ? remaining()
            : const Duration(seconds: 3),
      ),
    );
  } catch (_) {
    // 刮削库读不到不拖累站点推荐。
  }
  if (items.isEmpty) return const [];
  items.shuffle(rng);
  // 同一部片可能被几个站都收录：按标题去重，只留先到的那条。
  final seen = <String>{};
  final out = <MediaItem>[];
  for (final item in items) {
    if (!seen.add(item.title.trim())) continue;
    out.add(item);
    if (out.length >= limit) break;
  }
  return out;
}

MediaItem _shuffleItem(DramaSiteItem item, SourceEntry entry) => MediaItem(
  id: item.id,
  title: item.title,
  cover: item.cover,
  author: '',
  badge: '',
  ep: item.remark,
  kind: 'video',
  seriesId: item.id,
  coverHeaders: item.picHeaders,
  // 打 engine 前缀：主页据此走站内详情链路，全程不跳外部站点。
  source: 'engine:${entry.id}',
);

/// 首页推荐混入的网盘刮削视频（12.89）：读刮削缓存组墙，
/// 只取刮到成果的视频条目（非文件夹、带原文件名可直达），
/// 成人分类在 18 开关关时不进。source 打 engine:cloud:<盘>，
/// ep 带原文件名供主页种条目直达详情。
/// 刮削候选池进程级缓存（12.90 提速）：组墙是全量
/// O(n) 主 isolate 计算，首页每次刷新都重组会堵住切页与
/// 演员库首屏。缓存键 = 记录数 + 最新记录时刻 + 18 开关，
/// 没变就复用候选池、只重新打散取样。全剧搜索的网盘段
/// （2026-12-12 用户令）共用同一池子，不另组墙。
List<PanMediaWallEntry>? _scrapedPoolCache;
String _scrapedPoolKey = '';

/// 推荐条目按网盘登录态过滤（2026-12-14 用户令：登录了才
/// 推荐网盘刮削、没登录不推荐）：`engine:cloud:<盘>` 条目只在
/// 该盘已登录时保留，各盘分别判；站点条目不受影响。
@visibleForTesting
List<MediaItem> filterRecommendByLoggedInDrives(
  List<MediaItem> items,
  Set<String> loggedInProviderIds,
) => [
  for (final item in items)
    if (!item.source.startsWith('engine:cloud:') ||
        loggedInProviderIds.contains(
          item.source.substring('engine:cloud:'.length),
        ))
      item,
];

/// 当前已登录网盘 id 集合（读凭证存储，与网盘站表同口径）；
/// 读不到按未登录处理——宁可不推荐，不推没登录的盘。
Future<Set<String>> _loggedInProviderIds() async {
  try {
    final store = await CloudDriveFactory.credentialStore();
    return store.loggedInProviderIds(cloudDriveDisplayNames.keys).toSet();
  } catch (_) {
    return const {};
  }
}

Future<List<PanMediaWallEntry>> _loadScrapedPool() async {
  final loggedIn = await _loggedInProviderIds();
  if (loggedIn.isEmpty) return const [];
  final settings = await PanScrapeSettingsStore().load();
  final records = await PanScrapeAutoQueue.sharedCacheFor(
    settings,
  ).allRecords();
  if (records.isEmpty) return const [];
  var latestAt = 0;
  for (final record in records.values) {
    if (record.atMs > latestAt) latestAt = record.atMs;
  }
  final poolKey =
      '${records.length}|$latestAt|${MidnightGate.activated.value}'
      '|${(loggedIn.toList()..sort()).join(',')}';
  final cachedPool = _scrapedPoolCache;
  if (cachedPool != null && _scrapedPoolKey == poolKey) {
    return cachedPool;
  }
  // 范围只认已登录盘：未登录盘的刮削记录不进推荐池
  // （首页推荐与全剧搜索网盘段共用此池，同口径）。
  final scope = loggedIn;
  final wall = buildPanMediaWall(records: records, providerScope: scope);
  const adultCategories = {
    'coded',
    'uncensored',
    'fc2',
    'domestic_adult',
    'western',
    'amateur',
    'actress',
  };
  final seen = <String>{};
  final entries = [
    for (final entry in [
      ...wall.recent,
      for (final group in wall.groups) ...group.entries,
    ])
      if (entry.scraped &&
          !entry.isFolder &&
          entry.fileName.isNotEmpty &&
          (MidnightGate.activated.value ||
              !adultCategories.contains(entry.categoryId)) &&
          seen.add(entry.identityKey))
        entry,
  ];
  _scrapedPoolCache = entries;
  _scrapedPoolKey = poolKey;
  return entries;
}

MediaItem _scrapedMediaItem(PanMediaWallEntry entry) => MediaItem(
  id: entry.itemId,
  title: entry.title,
  cover: entry.cover,
  author: '',
  badge: '',
  ep: entry.fileName,
  kind: 'video',
  seriesId: entry.itemId,
  source: 'engine:cloud:${entry.providerId}',
);

Future<List<MediaItem>> loadScrapedRecommendItems({
  Random? rng,
  int limit = 6,
}) async {
  try {
    final pool = await _loadScrapedPool();
    if (pool.isEmpty) return const [];
    final sample = [...pool]..shuffle(rng ?? Random());
    return [for (final entry in sample.take(limit)) _scrapedMediaItem(entry)];
  } catch (_) {
    return const [];
  }
}

/// 全剧搜索的网盘段（2026-12-12 用户令「包括网盘在内」）：
/// 在刮削全量池里按番号/标题/原文件名/女优/片商/导演/系列
/// 多词归一匹配（与库内搜索同一套 matchesSearchTokens），
/// 返回本页条目 + 命中总数。池子进程级缓存，搜一次不重组
/// 墙、不查库；未识别/广告/文件夹不在池里，不进搜索。
/// 点开走 engine:cloud 种条目直达详情播放，不进网盘。
Future<({List<MediaItem> items, int total})> searchScrapedWorks(
  String query, {
  int limit = 12,
  int offset = 0,
}) async {
  final q = query.trim();
  if (q.isEmpty) return (items: const <MediaItem>[], total: 0);
  try {
    final pool = await _loadScrapedPool();
    final hits = [
      for (final entry in pool)
        if (matchesSearchTokens(_scrapedSearchText(entry), q)) entry,
    ];
    return (
      items: [
        for (final entry in hits.skip(offset).take(limit))
          _scrapedMediaItem(entry),
      ],
      total: hits.length,
    );
  } catch (_) {
    return (items: const <MediaItem>[], total: 0);
  }
}

String _scrapedSearchText(PanMediaWallEntry entry) {
  final meta = entry.meta;
  return [
    entry.title,
    entry.fileName,
    entry.identityKey,
    if (meta != null) ...[
      meta.code,
      meta.originalTitle,
      meta.maker,
      meta.director,
      meta.series,
      ...meta.actresses,
    ],
  ].join(' ');
}
