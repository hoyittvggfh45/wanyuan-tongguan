import 'dart:async';

import 'package:flutter/material.dart';

import '../../actress/actress_adapter_repository.dart';
import '../../actress/actress_adapter_store.dart';
import '../../actress/actress_database.dart';
import '../../actress/actress_list_page.dart' show ActressListPage;
import '../../actress/javdb_view.dart' show openActressWorkDrama;
import '../../actress/whos_fallback.dart' show whosLocalToDrama;
import '../../actress/whos_local_library.dart';
import '../../models/media_item.dart';
import '../../services/midnight_gate.dart';
import '../film_strip/film_strip_preview.dart' show FilmStripSource;
import 'home_cell_blocks.dart' show HomeBlockMore;
import 'home_media_card.dart';
import 'home_shelf.dart';

/// 首页导入库作品段（2026-12-09 用户令）：演员库导入数据库的
/// 作品显示在首页视频卡片流，与站点作品同卡样式、封面卡内
/// 预览、点进标准详情页内播；段排在影视区之前（导入库优先
/// 混排口径）。18 开关关时整段隐藏；未导入数据库/库空整段
/// 不显示，不留空态。只读导入库，不写库。
class HomeImportedWorksZone extends StatefulWidget {
  const HomeImportedWorksZone({
    super.key,
    required this.gridWidth,
    this.library,
    this.loader,
    this.onMore,
  });

  final double gridWidth;

  /// 注入本地库（页测用）：为空时用全局单例。
  final WhosLocalLibrary? library;

  /// 注入取数（页测用）：为空时读导入库总流第一页。
  final Future<List<WhosLocalWork>> Function()? loader;

  /// 「更多」入口（标题行右边）：不传时进演员库全量页。
  final VoidCallback? onMore;

  @override
  State<HomeImportedWorksZone> createState() => _HomeImportedWorksZoneState();
}

/// 首页导入库段最多摆的卡数：一屏 18 张，与影视区同口径。
const int homeImportedWorksLimit = 18;

/// 导入库作品去重（纯函数，供测试）：同番号只留第一条，
/// 无番号按标题去重；保持库内原序（总流发行日期倒序）。
List<WhosLocalWork> dedupeImportedWorks(List<WhosLocalWork> works) {
  final seen = <String>{};
  final out = <WhosLocalWork>[];
  for (final work in works) {
    final code = work.code.trim().toLowerCase();
    final key = code.isNotEmpty ? 'code:$code' : 'title:${work.title.trim()}';
    if (seen.add(key)) out.add(work);
  }
  return out;
}

/// 封面预览直链判定（纯函数，供测试）：http(s) 直链才卡内
/// 预览，磁力/空址不预览留封面。
bool importedWorkPreviewable(String playUrl) =>
    playUrl.startsWith('http://') || playUrl.startsWith('https://');

/// 首页导入库共用取数：导入库段与首页轮播兜底读同一批作品。
/// 18 未开、未导入或库不可用时回空，不让轮播绕过成人门禁。
Future<List<WhosLocalWork>> loadHomeImportedWorks({
  int limit = homeImportedWorksLimit,
  WhosLocalLibrary? library,
  Future<List<WhosLocalWork>> Function()? loader,
}) async {
  await MidnightGate.ensureLoaded();
  if (!MidnightGate.activated.value) return const [];
  final List<WhosLocalWork> rows;
  if (loader != null) {
    rows = await loader();
  } else {
    final localLibrary = library ?? WhosLocalLibrary.shared;
    if (!await localLibrary.ensureLoaded()) return const [];
    rows = await localLibrary.pageAsync(
      category: whosLocalNewCategory,
      page: 1,
      pageSize: limit,
    );
  }
  return dedupeImportedWorks(rows).take(limit).toList();
}

/// 导入库作品转首页轮播条目。`imported:` 前缀让首页点开时
/// 回到演员库标准详情，不误进番茄详情。
MediaItem homeImportedWorkItem(WhosLocalWork work) => MediaItem(
  id: work.id,
  title: work.displayTitle,
  cover: work.cover,
  author: '',
  badge: '',
  ep: work.code,
  kind: 'film',
  seriesId: work.id,
  source: 'imported:${work.id}',
);

/// 打开导入库作品的标准详情（导入库段与首页轮播共用）。
Future<void> openHomeImportedWork(
  BuildContext context,
  WhosLocalWork work,
) async {
  await openActressWorkDrama(
    context,
    drama: whosLocalToDrama(work, source: 'nvku'),
    database: SqfliteActressDatabase.instance,
    repository: XiuxianAppRepository.shared,
    store: LocalStore.instance,
  );
}

class _HomeImportedWorksZoneState extends State<HomeImportedWorksZone> {
  List<WhosLocalWork> _works = const [];

  @override
  void initState() {
    super.initState();
    MidnightGate.activated.addListener(_onGateChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    MidnightGate.activated.removeListener(_onGateChanged);
    super.dispose();
  }

  void _onGateChanged() {
    if (!mounted) return;
    setState(() {});
    if (MidnightGate.activated.value && _works.isEmpty) unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final rows = await loadHomeImportedWorks(
        library: widget.library,
        loader: widget.loader,
      );
      if (!mounted) return;
      setState(() => _works = rows);
    } catch (_) {
      // 库坏/未导入静默不显示，不拖累首页其余区。
    }
  }

  Future<void> _open(WhosLocalWork work) => openHomeImportedWork(context, work);

  void _openMore(BuildContext context) {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => ActressListPage(
          repository: XiuxianAppRepository.shared,
          store: LocalStore.instance,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!MidnightGate.activated.value || _works.isEmpty) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    const columns = 3;
    final cardWidth =
        (widget.gridWidth - (columns - 1) * homeGridGap) / columns;
    final scaler = MediaQuery.textScalerOf(context);
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: HomeSectionHeader(
            key: const Key('home-imported-works-header'),
            title: '演员库',
            action: HomeBlockMore(
              key: const ValueKey('home-actress-more'),
              onTap: widget.onMore ?? () => _openMore(context),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: homeGutter),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              crossAxisSpacing: homeGridGap,
              mainAxisSpacing: 20,
              mainAxisExtent: homeCardExtent(context, cardWidth, scaler),
            ),
            delegate: SliverChildBuilderDelegate((context, index) {
              final work = _works[index];
              return HomeMediaCard(
                item: MediaItem(
                  id: work.id,
                  title: work.displayTitle,
                  cover: work.cover,
                  author: '',
                  badge: '',
                  ep: work.code,
                  kind: 'film',
                ),
                coverWidth: cardWidth,
                previewId: 'imported:${work.id}',
                previewResolver: importedWorkPreviewable(work.playUrl)
                    ? () async => FilmStripSource(work.playUrl)
                    : null,
                onTap: () => unawaited(_open(work)),
              );
            }, childCount: _works.length),
          ),
        ),
      ],
    );
  }
}
