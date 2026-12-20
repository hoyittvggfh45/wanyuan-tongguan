import 'dart:async';

import 'package:flutter/material.dart';

import '../models/media_item.dart';
import '../services/drama_site_content.dart';
import '../services/drama_site_play.dart';
import '../services/section_refresh_gate.dart';
import '../services/source_registry.dart';
import '../widgets/home/home_cell_blocks.dart';
import '../widgets/home/home_design.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/home/home_media_card.dart';
import '../widgets/home/home_shelf.dart';
import 'home_provider.dart';

/// 成人分类聚合页（独立分类，不再是三个子 tab 的合集页）：
///
/// 一类一页（成人小说 / 成人漫画 / 成人听书各一页），把该类的全部成人源
/// 首分类第一页混排在一起，不用逐站切换。成人源分两路合并取数：
/// 核心站（火蚁TV 内置 27 个阅读源里该类的成人站，走核心阅读客户端）
/// 与登记源（名字带 🔞、已启用、内容是该类型的导入源）。点卡走站内
/// 详情链路。
///
/// 无门禁：成人书不再设门禁、不再隐藏，本页与入口常显，不取 MidnightGate。
class AdultNovelsPage extends StatelessWidget {
  const AdultNovelsPage({
    super.key,
    this.type = ContentType.novel,
    this.loader,
  });

  final ContentType type;

  /// 预览/页测注入假数据用（同 CoreNovelCategoryPage 的 loader 规矩）：
  /// 不为空时 _load() 直接用它的结果，不走核心与登记源的真实网络；
  /// 为空时生产逻辑原样不动。
  final Future<List<MediaItem>> Function()? loader;

  String get _title => switch (type) {
    ContentType.comic => '成人漫画',
    ContentType.audio => '成人听书',
    _ => '成人小说',
  };

  @override
  Widget build(BuildContext context) {
    return MoyiPageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          foregroundColor: Colors.white,
          title: Text(_title),
        ),
        body: _AdultTypeGrid(type, loader: loader),
      ),
    );
  }
}

String _adultKindKey(ContentType type) => switch (type) {
  ContentType.comic => 'comic',
  ContentType.audio => 'audio',
  _ => 'novel',
};

/// 成人三类聚合取数（核心站 + 登记源，首分类第一页混排，最多 60 条）。
///
/// 成人聚合页（_AdultTypeGrid）与首页三 tab 下的卡片轨道
/// （AdultCardRailSliver）共用同一份取数，不各写一套；站表、分类、
/// 内容源、门禁逻辑都不在这里动，只取数。
///
/// 加载慢修法（2026-11-08）：结果按类进内存缓存（TTL 5 分钟），
/// 轨道与聚合页共用同一份缓存，进页不再各抓一轮；聚合页走
/// [loadAdultReadingItemsStream] 逐站先回先画，不再等最慢的站。
final _adultReadingCache =
    <ContentType, ({DateTime at, List<MediaItem> items})>{};

bool _adultCacheFresh(ContentType type) {
  final entry = _adultReadingCache[type];
  return entry != null &&
      DateTime.now().difference(entry.at) < const Duration(minutes: 5);
}

/// 成人聚合取数的站任务表（核心站 + 登记源，各站独立 Future）。
///
/// [loadAdultReadingItems] 与 [loadAdultReadingItemsStream] 共用，
/// 两处不再各写一套扇出逻辑。
Future<List<Future<List<MediaItem>>>> _adultReadingJobs(
  ContentType type,
) async {
  await SourceRegistry.instance.load();
  final sources = adultRecommendSources(
    SourceRegistry.instance.custom,
    types: {type},
  );

  /// 首分类第一页：只取首分类时，首分类恰好为空（站方改版、该分类
  /// 下线）整站就被判空。按序试前两个非 author 分类，拿到非空第一页
  /// 即停；'author' 是 hsvoice31 的主播索引，里面是 folder 项不是
  /// 作品，跳过且不占两次试取的名额（之前 take(2) 先截再跳过，
  /// 分类表以 author 开头时实际只试了一个分类）。
  /// 只试 2 个不试 4 个：单站最多 2 次串行抓取，空分类不再拖墙钟。
  Future<List<DramaSiteItem>> firstPageItems(
    DramaSiteContentClient client,
  ) async {
    final categories = await client.categories();
    var tried = 0;
    for (final category in categories) {
      if (category.id == 'author') continue;
      if (tried >= 2) break;
      tried++;
      final page = await client.catalog(category.id, 1);
      if (page.items.isNotEmpty) return page.items.take(20).toList();
    }
    return const [];
  }

  Future<List<MediaItem>> fetch(SourceEntry entry) async {
    try {
      final client = await SourceRegistry.instance.clientFor(entry.id);
      if (client == null) return const [];
      final items = await firstPageItems(client);
      return [for (final item in items) adultRecommendItem(item, entry)];
    } catch (_) {
      return const [];
    }
  }

  // 核心成人站（与登记源合并取数，核心在前）。
  final coreSiteIds = [
    for (final id in coreAdultReadingSiteIds)
      if (coreReadingKinds[id] == _adultKindKey(type)) id,
  ];
  Future<List<MediaItem>> fetchCore(String siteId) async {
    try {
      final client = readingSiteContentClient(siteId);
      if (client == null) return const [];
      final items = await firstPageItems(client);
      return [
        for (final item in items) coreAdultRecommendItem(item, siteId, type),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 单站 60 秒封顶：hsvoice31 取目录要连走两趟上游（混淆壳首页 +
  /// 解码 JS），hysxs 首跑要逐个探活候选域名；漫画站同样是分类 +
  /// 目录两趟（modu18 还要先取图床）。单趟预算已是 45 秒
  /// （ApiClient 的 reading*Timeout），30 秒帽会把第二趟没回来
  /// 的站静默判空。60 秒盖两趟实测耗时（分类约 5 秒 + 目录约
  /// 11 秒）的三倍有余，仍有总墙钟上限，不无限等。
  Future<List<MediaItem>> timed(Future<List<MediaItem>> f) => f.timeout(
    const Duration(seconds: 60),
    onTimeout: () => const <MediaItem>[],
  );

  return [
    ...coreSiteIds.map((id) => timed(fetchCore(id))),
    ...sources.map((entry) => timed(fetch(entry))),
  ];
}

Future<List<MediaItem>> loadAdultReadingItems(ContentType type) async {
  final cached = _adultReadingCache[type];
  if (cached != null && _adultCacheFresh(type)) return cached.items;
  final jobs = await _adultReadingJobs(type);
  final results = await Future.wait(jobs);
  final items = [for (final list in results) ...list].take(60).toList();
  _adultReadingCache[type] = (at: DateTime.now(), items: items);
  return items;
}

/// 逐站先回先画的流式版：每站回来立刻吐一波，调用方边收边画，
/// 首屏不再等最慢的站；缓存命中时只吐一次全量。聚合页用它，
/// 轨道仍用 [loadAdultReadingItems]（同一份缓存，不重复抓）。
Stream<List<MediaItem>> loadAdultReadingItemsStream(ContentType type) async* {
  final cached = _adultReadingCache[type];
  if (cached != null && _adultCacheFresh(type)) {
    yield cached.items;
    return;
  }
  final jobs = await _adultReadingJobs(type);
  final pending = jobs.toList();
  final all = <MediaItem>[];
  while (pending.isNotEmpty) {
    final first = await Future.any(
      pending.map((job) => job.then((items) => (job: job, items: items))),
    );
    pending.remove(first.job);
    all.addAll(first.items);
    yield first.items;
  }
  _adultReadingCache[type] = (at: DateTime.now(), items: all.take(60).toList());
}

/// 点成人卡走站内详情链路（source 带 `engine:` 前缀才进，不进番茄详情页）。
Future<void> openAdultReadingItem(BuildContext context, MediaItem item) async {
  // 全部是 engine: 卡：走站内详情链路，不进番茄详情页。
  if (!item.source.startsWith('engine:')) return;
  final siteId = item.source.substring('engine:'.length);
  unawaited(
    openDramaSiteItem(
      context,
      siteId,
      DramaSiteItem(
        id: item.seriesId ?? item.id,
        title: item.title,
        cover: item.cover,
        remark: item.ep,
      ),
      preferReadingKind: switch (item.kind) {
        'book' => 'novel',
        'manga' => 'comic',
        'audio' => 'audio',
        _ => 'novel',
      },
    ),
  );
}

/// 阅读区各 tab 顶部的成人分类入口（一类一个，常显，无门禁）。
class AdultNovelsEntrySliver extends StatelessWidget {
  const AdultNovelsEntrySliver({super.key, this.type = ContentType.novel});

  final ContentType type;

  String get _title => switch (type) {
    ContentType.comic => '成人漫画',
    ContentType.audio => '成人听书',
    _ => '成人小说',
  };

  String get _subtitle => switch (type) {
    ContentType.comic => '全部成人漫画，不用切换站点',
    ContentType.audio => '全部成人听书，不用切换站点',
    _ => '全部成人小说，不用切换站点',
  };

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Card(
          key: Key(
            type == ContentType.novel
                ? 'adult-novels-entry'
                : 'adult-entry-${type.name}',
          ),
          color: moyiDarkCardFill,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: moyiDarkCardBorder),
          ),
          child: ListTile(
            leading: Icon(Icons.nightlight_round, color: moyiGold),
            title: Text(_title, style: const TextStyle(color: Colors.white)),
            subtitle: Text(_subtitle, style: TextStyle(color: moyiMutedOnDark)),
            trailing: Icon(Icons.chevron_right, color: moyiMutedOnDark),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => AdultNovelsPage(type: type),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 首页三 tab（小说 / 漫画 / 听书）顶部的成人卡片轨道（第 20 轮改版）。
///
/// 顶替原来那张「成人小说」大卡片（AdultNovelsEntrySliver）：不再经过
/// 大卡片中转，tab 下直接出卡片列表，版式照首页排行榜（HomeRankCell /
/// _RankCard）：横向轨道，封面 + TOP 角标（只前三名）+ 标题 + 热度行，
/// 一律用 _AdultRankCard（小说路也不再用 HomeMediaCard 套壳）。
/// 标题行右端「更多」进聚合页（AdultNovelsPage），聚合页本身保留，
/// 三类成人内容仍能从卡片列表点卡直达、或从「更多」进聚合页。
///
/// 取数与聚合页同一份（loadAdultReadingItems），轨道只取前 12 张；
/// 加载中只占轨道高度、不画空骨架，取空时留一行提示、入口（更多）仍在。
/// 漫画区成人漫画推荐两排显示（2026-12-15 用户令）：漫画轨道横滑
/// 两行、卡宽不变，一屏多露一倍卡；小说 / 听书轨道仍一排。
class AdultCardRailSliver extends StatefulWidget {
  const AdultCardRailSliver({
    super.key,
    this.type = ContentType.novel,
    this.loader,
  });

  final ContentType type;

  /// 预览/页测注入假数据用：不为空时直接用它的结果，不走真实网络；
  /// 为空时生产逻辑原样不动。
  final Future<List<MediaItem>> Function()? loader;

  @override
  State<AdultCardRailSliver> createState() => _AdultCardRailSliverState();
}

class _AdultCardRailSliverState extends State<AdultCardRailSliver> {
  var _loading = true;
  var _items = const <MediaItem>[];

  String get _title => switch (widget.type) {
    ContentType.comic => '成人漫画',
    ContentType.audio => '成人听书',
    _ => '成人小说',
  };

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (widget.loader != null) {
      try {
        final items = await widget.loader!();
        if (!mounted) return;
        setState(() {
          _items = items.take(12).toList();
          _loading = false;
        });
      } catch (_) {
        if (!mounted) return;
        setState(() {
          _loading = false;
        });
      }
      return;
    }
    // 六板块 24 小时节流（2026-12-14 用户令）：轨道是小说 / 漫画 /
    // 听书板块的一部分，24 小时内直接出落盘缓存不扇出取数，满
    // 24 小时才真拉并重新计时。原内存 5 分钟缓存只管聚合页，
    // 轨道以本闸为准（覆盖关系见报告）。
    final railKey = 'rail:${widget.type.name}';
    final cachedRail = await SectionRefreshGate.instance.freshMedia(railKey);
    if (!mounted) return;
    if (cachedRail != null) {
      setState(() {
        _items = cachedRail.take(12).toList();
        _loading = false;
      });
      return;
    }
    // 流式取数：每站回来立刻画一波，不等最慢的站；之前这里走
    // loadAdultReadingItems 的 Future.wait，冷启动要等 60 秒帽下
    // 最慢的那站才出第一张卡，缓存共用修好了、轨道仍在等。
    // 缓存命中时流只吐一次全量，与原来一次到位的外观一致。
    try {
      await for (final batch in loadAdultReadingItemsStream(widget.type)) {
        if (!mounted) return;
        setState(() {
          _items = [..._items, ...batch].take(12).toList();
          _loading = false;
        });
      }
      if (!mounted) return;
      setState(() {
        _loading = false;
      });
      // 真拉完成落盘并（重新）计时，空结果内部不存。
      unawaited(SectionRefreshGate.instance.saveMedia(railKey, _items));
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
      });
    }
  }

  void _openMore() {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => AdultNovelsPage(type: widget.type),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 轨道高照排行榜（封面 140 + 8 + 两行标题 + 4 + 一行热度，
    // 见 home_cell_blocks.dart 的 _rankRailHeight）。
    final scaler = MediaQuery.textScalerOf(context);
    final railHeight =
        140 + 8 + scaler.scale(13) * 1.35 * 2 + 4 + scaler.scale(11) * 1.3;
    // 漫画两排（2026-12-15 用户令）：总高 = 两排卡高 + 排间距，
    // 加载占位同高，出卡时不跳版；小说 / 听书仍一排。
    final rows = widget.type == ContentType.comic ? 2 : 1;
    final totalHeight = railHeight * rows + (rows - 1) * 12;
    return SliverToBoxAdapter(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          HomeSectionHeader(
            title: _title,
            action: HomeBlockMore(onTap: _openMore),
          ),
          if (_loading)
            SizedBox(
              height: totalHeight,
              child: const Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (_items.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text('暂无内容，点右上角“更多”进聚合页重试'),
            )
          else
            SizedBox(
              height: totalHeight,
              // 两排走横滑网格（漫画）：crossAxisCount=2 即上下两排，
              // mainAxisExtent 锁卡宽 100 与一排时一致，每格高正好
              // 一排卡高；一排（小说 / 听书）照旧横滑列表。
              child: rows == 2
                  ? GridView.builder(
                      key: Key('adult-rail-${widget.type.name}'),
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 2,
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 12,
                            mainAxisExtent: 100,
                          ),
                      itemCount: _items.length,
                      itemBuilder: (context, index) {
                        final item = _items[index];
                        return _AdultRankCard(
                          item: item,
                          rank: index + 1,
                          onTap: () => openAdultReadingItem(context, item),
                        );
                      },
                    )
                  : ListView.separated(
                      key: Key('adult-rail-${widget.type.name}'),
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: _items.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 12),
                      itemBuilder: (context, index) {
                        final item = _items[index];
                        return SizedBox(
                          width: 100,
                          child: _AdultRankCard(
                            item: item,
                            rank: index + 1,
                            onTap: () => openAdultReadingItem(context, item),
                          ),
                        );
                      },
                    ),
            ),
        ],
      ),
    );
  }
}

class _AdultTypeGrid extends StatefulWidget {
  const _AdultTypeGrid(this.type, {this.loader});

  final ContentType type;

  final Future<List<MediaItem>> Function()? loader;

  @override
  State<_AdultTypeGrid> createState() => _AdultTypeGridState();
}

class _AdultTypeGridState extends State<_AdultTypeGrid> {
  var _loading = true;
  var _items = const <MediaItem>[];

  String get _typeName => switch (widget.type) {
    ContentType.novel => '小说',
    ContentType.comic => '漫画',
    ContentType.audio => '听书',
    _ => '内容',
  };

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
    });
    if (widget.loader != null) {
      try {
        final items = await widget.loader!();
        if (!mounted) return;
        setState(() {
          _items = items.take(60).toList();
          _loading = false;
        });
      } catch (_) {
        if (!mounted) return;
        setState(() {
          _loading = false;
        });
      }
      return;
    }
    // 流式取数：每站回来立刻画一波，不等最慢的站；缓存命中时
    // 流只吐一次全量，与原来一次到位的外观一致。
    try {
      _items = const [];
      await for (final batch in loadAdultReadingItemsStream(widget.type)) {
        if (!mounted) return;
        setState(() {
          _items = [..._items, ...batch].take(60).toList();
          _loading = false;
        });
      }
      if (!mounted) return;
      setState(() {
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
      });
    }
  }

  void _openItem(MediaItem item) {
    unawaited(openAdultReadingItem(context, item));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('暂无成人$_typeName'),
            const SizedBox(height: 4),
            const Text('核心站与已导入的成人源暂无内容'),
            const SizedBox(height: 16),
            FilledButton(onPressed: _load, child: const Text('重新加载')),
          ],
        ),
      );
    }
    return GridView.builder(
      key: Key('adult-grid-${widget.type.name}'),
      padding: const EdgeInsets.all(16),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        // 小说路与原始小说界面同一套格子：核心小说分类页
        // （CoreNovelCategoryPage）就是 2 列 / 16 边距 / 12 间距 /
        // 0.55。HomeMediaCard 在 390 宽手机上要 309px 高，0.55 的格子
        // 314.5px 刚好装下（0.62 只有 279px，会裁掉约 30px 作者行，
        // 见 test/preview_capture_test.dart 文件头的已知现状）。
        // 漫画 / 听书路沿用 D 路排行榜卡的 0.52，不动。
        childAspectRatio: widget.type == ContentType.novel ? 0.55 : 0.52,
      ),
      itemCount: _items.length,
      itemBuilder: (context, index) {
        final item = _items[index];
        // 小说路：原始小说界面，与小说 tab / 核心小说分类页同一套——
        // HomeMediaCard（5/7 封面 + 两行 15sp 标题 + 作者 / 推荐 /
        // 评分副标题行），外面再叠名次角标与热度行（见 _AdultNovelCard），
        // 不用排行榜样式卡。漫画 / 听书路不动，仍用下面的 _AdultRankCard。
        if (widget.type == ContentType.novel) {
          return _AdultNovelCard(
            item: item,
            rank: index + 1,
            onTap: () => _openItem(item),
          );
        }
        return _AdultRankCard(
          item: item,
          rank: index + 1,
          onTap: () => _openItem(item),
        );
      },
    );
  }
}

/// 小说路卡：原始小说界面 HomeMediaCard + 名次角标 + 热度行。
///
/// HomeMediaCard 本身不改（核心小说分类页共用同一套，见
/// CoreNovelCategoryPage），角标与热度行只叠在成人小说页这一路：
/// 角标用 Stack 叠在封面左上角，热度行接在卡片下方。
///
/// 名次是混排后的真实列表位置（第 1 张卡 TOP 1、第 2 张 TOP 2，以此
/// 类推，每张卡都有，不是只前三名——与首页排行榜 _RankCover 只前三名
/// 戴角标不同）；样式照 _RankCover 的 TOP 角标（黑底白字、左上 6/6、
/// 10sp 加粗），不另发明样式。成人取数不带 tag（见 home_provider.dart
/// 的 adultRecommendItem / coreAdultRecommendItem），封面左上不会与
/// HomeMediaCard 的 tag 角标撞上。
///
/// 热度行只在站方给了数据时出现（_heatLine：rankTags.first 优先，
/// 没有时看备注 ep——`^[\d.]+万$` 的播放量补「热度」二字，其他备注
/// 原样显示，都没有就不渲染该行，不编假数字）。副标题行仍由
/// HomeMediaCard 内部按作者 · 首条推荐 · 评分渲染，全空不渲染。
///
/// 高度账（390 宽手机，格子 314.5px）：封面 242.2 + 8 + 标题 40.5 =
/// 290.5，副标题行与热度行各 18.3。生产数据下作者 / 评分 / 推荐 /
/// rankTags 全空、只有备注 ep 会触发热度行，卡片 308.8px 仍装得下，
/// 与原来带副标题行的卡片同高；只有两者同时出现（取数层补回作者 /
/// 评分后才可能）才会超格子约 13px，届时须同步调格子，不在本项范围。
class _AdultNovelCard extends StatelessWidget {
  const _AdultNovelCard({
    required this.item,
    required this.rank,
    required this.onTap,
  });

  final MediaItem item;
  final int rank;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final heat = _heatLine(item);
    return Stack(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            HomeMediaCard(item: item, onTap: onTap),
            if (heat.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                heat,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  height: 1.3,
                  color: moyiMutedOnDark,
                ),
              ),
            ],
          ],
        ),
        Positioned(
          left: 6,
          top: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: const Color(0xB3000000),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              'TOP $rank',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                height: 1.1,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.2,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 排行榜同款卡：封面 + TOP 角标 + 标题 + 热度行。
///
/// 照首页排行榜的样子画：封面左上角 TOP 1/2/3 黑底白字角标（只前三名
/// 有，见 home_cell_blocks.dart 的 _RankCover）、标题两行、下方一行
/// 热度数字。名次就是混排后的顺序（核心站在前，登记源在后）。
///
/// 只给漫画 / 听书路用。小说路不用它：小说路用上面的 _AdultNovelCard
///（同一套 HomeMediaCard，外面叠名次角标与热度行），与小说 tab /
/// 核心小说分类页一模一样。
class _AdultRankCard extends StatelessWidget {
  const _AdultRankCard({
    required this.item,
    required this.rank,
    required this.onTap,
  });

  final MediaItem item;
  final int rank;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final meta = _heatLine(item);
    return HomePressable(
      key: ValueKey('adult-rank-$rank'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      semanticLabel: '第$rank名 ${item.title}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 5 / 7,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  StoryCover(item: item, cacheWidth: 200),
                  if (rank <= 3)
                    Positioned(
                      left: 6,
                      top: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xB3000000),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'TOP $rank',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            height: 1.1,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: scaler.scale(13) * 1.35 * 2,
            child: Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              meta,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                height: 1.3,
                color: moyiMutedOnDark,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 热度行：排行标签优先（服务端给的「9179万热度」这类原文）；没有时看
/// 备注：站方给的播放量（hsvoice31 的「17万」）补「热度」二字；其他
/// 备注（时长「10:48」、集数）原样显示，不硬凑热度；都没有就不渲染该行。
String _heatLine(MediaItem item) {
  if (item.rankTags.isNotEmpty) return item.rankTags.first;
  final ep = item.ep;
  if (ep.isEmpty) return '';
  if (RegExp(r'^[\d.]+万$').hasMatch(ep)) return '$ep热度';
  return ep;
}
