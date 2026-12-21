// 女优×分类关联作品页（2026-11-30 追加令一③）：名单页
// 分类行点非「全部」的分类，不再按人物属性筛人（选「中
// 文字幕」出「暂无人物」是错的）——改按关联出作品：本
// 地库该分类作品先行（带女优时只取该女优名下的），挂载
// 库同分类作品其次，在线同分类列表补齐（映射类先 MJV、
// 回落 MissAV，2026-11-30 站点更新批），按番号
// 归一去重混成一个视频列表、顶栏标总数。用户示例口径：
// 「波多野结衣 中文字幕 有多少这样的作品，在线和本地
// 数据库混淆出视频列表」，其他分类以此类推。
import 'dart:async';

import 'package:flutter/material.dart';

import 'actress_adapter_models.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_store.dart';
import 'actress_av_style.dart';
import 'actress_database.dart';
import 'actress_mjv_mapping.dart';
import 'actress_models.dart';
import 'actress_py_bridge.dart' show ActressPyBridge;
import 'javdb_view.dart';
import 'missav_categories.dart';
import 'mounted_library.dart';
import 'mounted_library_detail_page.dart';
import 'whos_fallback.dart';
import 'whos_local_library.dart';

/// 一条关联作品（来源标注：local/mounted/online）。
class CategoryWorkItem {
  const CategoryWorkItem({
    required this.title,
    required this.cover,
    required this.code,
    required this.sourceLabel,
    this.drama,
    this.mountedItem,
    this.mountPath = '',
    this.mountName = '',
    this.actressLabel = '',
  });

  final String title;
  final String cover;

  /// 番号原串（去重走归一键）；提不出为空。
  final String code;

  /// 来源标注（本地库/挂载库名/MissAV）。
  final String sourceLabel;

  /// 本地/在线作品的 Drama 形（点卡走统一作品详情）。
  final Drama? drama;

  /// 挂载作品（点卡走挂载详情、播放走它自己的链接）。
  final MountedLibraryItem? mountedItem;
  final String mountPath;
  final String mountName;

  /// 女优名标注（本地作品带得出时标）。
  final String actressLabel;
}

typedef CategoryLocalLoader =
    Future<List<CategoryWorkItem>> Function(
      MissavCategory category,
      String actressName,
    );
typedef CategoryMountedLoader =
    Future<List<CategoryWorkItem>> Function(
      MissavCategory category,
      String actressName,
    );
typedef CategoryOnlineLoader =
    Future<List<CategoryWorkItem>> Function(MissavCategory category, int page);

class ActressCategoryWorksPage extends StatefulWidget {
  const ActressCategoryWorksPage({
    super.key,
    required this.category,
    required this.repository,
    required this.store,
    required this.database,
    this.actressName = '',
    this.localLoader,
    this.mountedLoader,
    this.onlineLoader,
  });

  final MissavCategory category;

  /// 空 = 全库该分类作品；非空 = 只看该女优的关联作品。
  final String actressName;

  final AppRepository repository;
  final LocalStore store;
  final ActressDatabase database;

  // —— 测试注入口 ——
  final CategoryLocalLoader? localLoader;
  final CategoryMountedLoader? mountedLoader;
  final CategoryOnlineLoader? onlineLoader;

  @override
  State<ActressCategoryWorksPage> createState() =>
      _ActressCategoryWorksPageState();
}

class _ActressCategoryWorksPageState extends State<ActressCategoryWorksPage> {
  var _items = <CategoryWorkItem>[];
  final _seenCodes = <String>{};
  var _loading = true;
  String? _error;
  var _onlineFailed = false;

  /// 在线段 MJV 回落旗（2026-11-30 站点更新批）：映射类在
  /// 线段先 MJV 供数，某页取空/失败置此旗、后续页整段改
  /// 走 MissAV——回落按整次浏览算，不让 MJV 第一页与
  /// MissAV 第二页混排（见 _defaultOnlineLoader）。
  var _onlineMjvFellBack = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  void _absorb(List<CategoryWorkItem> rows) {
    for (final row in rows) {
      final code = row.code.trim();
      if (code.isNotEmpty) {
        final keys = avCodeMatchKeys(code);
        if (keys.any(_seenCodes.contains)) continue;
        _seenCodes.addAll(keys);
      }
      _items.add(row);
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _onlineFailed = false;
    });
    final category = widget.category;
    final actress = widget.actressName.trim();
    try {
      // 本地先行。
      final local = await (widget.localLoader ?? _defaultLocalLoader)(
        category,
        actress,
      );
      if (!mounted) return;
      setState(() => _absorb(local));
      // 挂载其次（2026-11-30 挂载汇总令：关联也算挂载份）。
      final mountedRows = await (widget.mountedLoader ?? _defaultMountedLoader)(
        category,
        actress,
      );
      if (!mounted) return;
      setState(() => _absorb(mountedRows));
      // 在线补齐（同分类两页，第一段口径见 _defaultOnlineLoader）。
      try {
        final loader = widget.onlineLoader ?? _defaultOnlineLoader;
        for (var page = 1; page <= 2; page++) {
          final rows = await loader(category, page);
          if (!mounted) return;
          if (rows.isEmpty) break;
          setState(() {
            // 有女优时在线段只留模糊关联上的（标题含女优
            // 名、或番号与已出本地/挂载份同片）。
            _absorb([
              for (final row in rows)
                if (actress.isEmpty ||
                    row.title.contains(actress) ||
                    (row.code.isNotEmpty &&
                        avCodeMatchKeys(row.code).any(_seenCodes.contains)))
                  row,
            ]);
          });
        }
      } catch (_) {
        _onlineFailed = true;
      }
      if (!mounted) return;
      setState(() => _loading = false);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '这个分类的作品暂时取不出来，可以点重试再试一次';
      });
    }
  }

  Future<List<CategoryWorkItem>> _defaultLocalLoader(
    MissavCategory category,
    String actress,
  ) async {
    final library = WhosLocalLibrary.shared;
    if (!await library.ensureLoaded()) return const [];
    final facets = await widget.database.mainCategoryFacets();
    final brands = await widget.database.brandFacets();
    final mapping = buildMissavMapping(mains: facets, brands: brands);
    // 厂商证据并入（与 nvku 首页同口径，见 missavMakerEvidence）。
    final evidence = missavMakerEvidence(category.tid);
    final rows = await library.pageAsync(
      videoCategories: mapping.mainsFor(category.tid),
      brands: {...mapping.brandsFor(category.tid), ...evidence.brands}.toList(),
      titleKeywords: evidence.titleKeywords,
      query: actress,
      page: 1,
      pageSize: 60,
    );
    return [
      for (final work in rows)
        CategoryWorkItem(
          title: work.title,
          cover: work.cover,
          code: work.code,
          sourceLabel: '本地库',
          drama: whosLocalToDrama(work, source: 'nvku'),
          // 作品行本身不带女优名；带女优进页时这批就是
          // 她的（本地取数已按名筛过），标注即她本人。
          actressLabel: actress,
        ),
    ];
  }

  Future<List<CategoryWorkItem>> _defaultMountedLoader(
    MissavCategory category,
    String actress,
  ) async {
    // 跨库取数与归一对账走共用助手（与 nvku 汇总同一条）。
    final rows = await fetchMountedWorks(
      missavCategory: category,
      perMountLimit: 60,
    );
    return [
      for (final row in rows)
        if (actress.isEmpty ||
            row.item.title.contains(actress) ||
            row.item.category.contains(actress))
          CategoryWorkItem(
            title: row.item.displayTitle,
            cover: row.item.displayCover,
            code: row.item.code,
            sourceLabel: '挂载库 · ${row.entry.name}',
            mountedItem: row.item,
            mountPath: row.entry.path,
            mountName: row.entry.name,
          ),
    ];
  }

  Future<List<CategoryWorkItem>> _defaultOnlineLoader(
    MissavCategory category,
    int page,
  ) async {
    // 在线段第一段（2026-11-30 演员库站点更新批，照火蚁
    // 现行换法、与 nvku 页尾段同一口径）：映射得上的分类
    // 先问 MJV（潮流蜘蛛 'chaoliu' + 映射表给的分类 id），
    // 取出非空才用、标 'MJV'；空/失败回落 MissAV（回落旗
    // 见 _onlineMjvFellBack：第一页回落后整段走 MissAV；
    // MJV 已供过货的后续页取空即收尾、不混 MissAV 的页）。
    // 映射不上的分类直接走 MissAV。
    final mjvTid = mjvTailCategoryFor(category.tid);
    if (mjvTid != null && !_onlineMjvFellBack) {
      try {
        final mjv = await widget.repository.catalog(
          ActressPyBridge.chaoliuSiteId,
          page: page,
          category: mjvTid,
        );
        if (mjv.items.isNotEmpty) {
          return [
            for (final drama in mjv.items)
              CategoryWorkItem(
                title: drama.title,
                cover: drama.cover,
                code: actressCodeOfDrama(drama) ?? '',
                sourceLabel: 'MJV',
                drama: drama,
              ),
          ];
        }
      } catch (_) {
        // MJV 取不到回落 MissAV（下方既有路）。
      }
      _onlineMjvFellBack = true;
      if (page > 1) return const [];
    }
    final result = await widget.repository.catalog(
      ActressPyBridge.missavSiteId,
      page: page,
      category: category.tid,
    );
    return [
      for (final drama in result.items)
        CategoryWorkItem(
          title: drama.title,
          cover: drama.cover,
          code: actressCodeOfDrama(drama) ?? '',
          sourceLabel: 'MissAV',
          drama: drama,
        ),
    ];
  }

  Future<void> _openItem(CategoryWorkItem item) async {
    final mountedItem = item.mountedItem;
    if (mountedItem != null) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => MountedLibraryDetailPage(
            mountPath: item.mountPath,
            mountName: item.mountName,
            item: mountedItem,
            repository: widget.repository,
            store: widget.store,
          ),
        ),
      );
      return;
    }
    final drama = item.drama;
    if (drama == null) return;
    final opened = await openActressWorkDrama(
      context,
      drama: drama,
      database: widget.database,
      repository: widget.repository,
      store: widget.store,
    );
    if (opened || !mounted) return;
    // 提不出番号的条目：如实提示，不硬开。
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('这部作品暂时没有可播放的地址')));
  }

  @override
  Widget build(BuildContext context) {
    final actress = widget.actressName.trim();
    final title = actress.isEmpty
        ? widget.category.name
        : '$actress · ${widget.category.name}';
    return Scaffold(
      // 2026-12-02 配色对齐（与名单页同病同修）：本页原先没设
      // 底色、默认吃主题浅色面，而页内文字走 AvStyle 深底口
      // 径（dim 次字、卡标题），浅色主题下同样「浅底＋白字」。
      // 照详情页口径：Scaffold 与 AppBar 都用 AvStyle.bg。
      backgroundColor: AvStyle.bg,
      appBar: AppBar(
        backgroundColor: AvStyle.bg,
        foregroundColor: AvStyle.text,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(title),
        actions: [
          Center(
            child: Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Text(
                _loading && _items.isEmpty ? '' : '共 ${_items.length} 部',
                key: const ValueKey('category-works-total'),
                style: TextStyle(color: AvStyle.dim, fontSize: 13),
              ),
            ),
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading && _items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _error;
    if (error != null && _items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              error,
              textAlign: TextAlign.center,
              style: TextStyle(color: AvStyle.warm),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: AvStyle.accent,
                side: BorderSide(color: AvStyle.border),
              ),
              onPressed: () => unawaited(_load()),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '「${widget.category.name}」暂时没有取到作品',
              style: TextStyle(color: AvStyle.dim),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: AvStyle.accent,
                side: BorderSide(color: AvStyle.border),
              ),
              onPressed: () => unawaited(_load()),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_onlineFailed)
          Padding(
            padding: EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Text(
              '在线部分暂时没取到，下面是本地与挂载库的作品',
              style: TextStyle(color: AvStyle.dim, fontSize: 12),
            ),
          ),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.all(12),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 10,
              crossAxisSpacing: 10,
              childAspectRatio: 0.58,
            ),
            itemCount: _items.length,
            itemBuilder: (context, index) {
              final item = _items[index];
              return _CategoryWorkCard(
                item: item,
                onTap: () => unawaited(_openItem(item)),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _CategoryWorkCard extends StatelessWidget {
  const _CategoryWorkCard({required this.item, required this.onTap});

  final CategoryWorkItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: double.infinity,
                child: item.cover.isEmpty
                    ? ColoredBox(color: AvStyle.fieldFill)
                    : Image.network(
                        item.cover,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) =>
                            ColoredBox(color: AvStyle.fieldFill),
                      ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            item.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, height: 1.25, color: AvStyle.text),
          ),
          Text(
            [
              item.sourceLabel,
              if (item.actressLabel.isNotEmpty) item.actressLabel,
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: AvStyle.dim),
          ),
        ],
      ),
    );
  }
}
