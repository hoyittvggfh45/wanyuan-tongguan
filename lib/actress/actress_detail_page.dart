import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'actress_av_style.dart';
import 'actress_database.dart';
import 'missav_categories.dart';
import 'actress_category_works_page.dart';
import 'actress_film_library.dart';
import 'actress_json_fallback.dart';
import 'actress_models.dart';
import 'actress_profile_info.dart';
import 'javdb_actress_merge.dart';
import 'javdb_api.dart';
import 'actress_tag_sheet.dart';
import 'actress_widgets.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_http.dart';
import 'actress_library_db.dart';
import 'actress_work_detail_page.dart';
import 'actress_adapter_store.dart';
import '../services/actress_fav_store.dart';
import '../services/play_route_save.dart' show dbPlaySourceLabels;
import '../cloud_drive/mp_auto_offline.dart';
import '../services/fav_dashboard.dart' show ActressFav;

/// 人物详情页：头像、名、标签、作品数 + 作品卡片网格。
///
/// - 作品一律视频卡片（2026-11-26 起照 AvPlay 详情页摆法走
///   本模块的 AvWorkCard：封面 + 标题/番号/日期）：有封面显示
///   封面 + 标题/番号，无封面用占位卡片 + 番号，点卡片才播；
/// - 作品与首选地址以数据库里为准（2026-11-22 用户令：女优库
///   全部播放只走数据库里的数据）：只读库，不走跨站现取、不走
///   json/m3u 兜底做展示——m3u hash 图贴封面与跨站搜索补封面
///   （双键合流）都已停掉，库里没有封面就如实显示占位卡片，不编
///   地址；点卡先试库里存的地址（按番号匹配、同番号多条逐条
///   resolve + 验活，最多 3 条）与 MissAV 按番号现查并行竞速
///   （2026-11-23 18:00 改令：潮流 jpcode 兜底换成 MissAV+数据库
///   竞速，哪边先出可播地址就先播哪边）；两边都查不到才报
///   “库里暂无播放地址”，不落回内置兜底、不弹去搜索；
/// - 分类 chips 与顶栏走霓虹样式（见 actress_neon.dart）。
class ActressDetailPage extends StatefulWidget {
  const ActressDetailPage({
    super.key,
    required this.localId,
    required this.repository,
    required this.store,
    required this.database,
    this.siteFilter = ActressSiteFilter.all,
    this.initialTag = '',
    this.initialWorkKeyword = '',
    this.fallback,
    this.filmDb,
    this.verifyFetch,
    this.javdbClient,
    this.embedded = false,
    this.onClose,
    this.worksOnly = false,
  });

  /// 当前页内嵌形态（2026-12-16 用户令：所有视频列表点女优
  /// 头像不要跳转页面、在当前页面看作品）：不套 Scaffold/
  /// AppBar，宿主列表页把本页摆进自己的 body，顶部只留一条
  /// 返回名单行（[onClose] 关内嵌、回原列表，滚动位置不丢）。
  final bool embedded;
  final VoidCallback? onClose;

  /// 榜单页内下钻形态（2026-12-21 用户再令「点击榜单显示
  /// 女优头像不跳转页面」）：宿主顶部搜索与页签不变，下方
  /// 显示女优头像、名字与作品网格；不塞整页女优详情的
  /// 返回行与分类行，避免虽未推路由、看起来仍像跳新页面。
  /// 仅与 [embedded] 同用。
  final bool worksOnly;

  final int localId;
  final AppRepository repository;
  final LocalStore store;
  final ActressDatabase database;

  /// 列表页传来的站点筛选：兜底区只显示该站的条目（默认全部）。
  final ActressSiteFilter siteFilter;

  /// 列表页传来的作品标签筛选（2026-11-24 标签筛选）：进页时作品
  /// 列表只留带该标签的作品；页内可点“标签”换标签、点“清除”取消。
  /// 只活在本页实例里，返回列表页后列表页自己的筛选不受影响。
  final String initialTag;

  /// 列表页传来的有码/无码作品拆分（2026-12-22 用户令
  /// 「有码女优要把女优作品分成有码作品和无码作品」）：
  /// '有码'/'无码' 时进页只出该类作品，分类行三档
  /// 全部作品/有码作品/无码作品可切换；空 = 全部。
  final String initialWorkKeyword;

  /// 测试注入：DB 行加载器；不传时现建。
  @visibleForTesting
  final ActressJsonFallback? fallback;

  /// 测试注入：影视库 db 兜底提供方（唯一一档）；不传时按列表页同一
  /// 接法现建 FilmLibraryService（测试注入的 fallback 不接提供方，
  /// 保持老行为）。
  @visibleForTesting
  final FilmDbFallbackProvider? filmDb;

  /// 测试注入：存的地址验活探针；不传时用 [probeStreamHead]。
  @visibleForTesting
  final FeedProbeFetch? verifyFetch;

  /// JavDB 合并客户端（2026-11-27 问题 2）：传了才在本地作品
  /// 之后补 JavDB 作品（按归一番号去重、同番号只留本地库）；
  /// 不传时本页保持纯本地行为（测试与无 JavDB 的入口）。生产
  /// 入口（列表页/排行榜/JavDB 演员页）显式传真客户端。
  final JavdbApiClient? javdbClient;

  @override
  State<ActressDetailPage> createState() => _ActressDetailPageState();
}

class _ActressDetailPageState extends State<ActressDetailPage> {
  static const _pageSize = 60;

  final _scrollController = ScrollController();
  ActressPerson? _person;
  var _works = <ActressWork>[];
  var _loading = true;
  var _loadingMore = false;

  /// 作品加载失败态（2026-11-26 加载优化）：非空且作品为空时，
  /// build 显示「加载失败 + 原因 + 重试」。此前 _loadPage 裸
  /// await，抛一次错 _loading 永远清不掉，详情页作品区永久转圈。
  String? _worksError;

  /// 作品查询超时（与列表页同一口径）：首屏 20 秒、翻页 15 秒。
  static const _firstPageTimeout = Duration(seconds: 20);
  static const _loadMoreTimeout = Duration(seconds: 15);
  var _hasMore = true;
  var _generation = 0;

  /// 作品列表刷新中（2026-12-12 分类切换修复）：切换分类/标签时
  /// 旧网格留着但盖一层转圈遮罩——此前无任何指示，查询被堵
  /// （12.89 sqflite 单线程被 strm 同步写堵，20 秒超时）时界面
  /// 纹丝不动，用户看就是「切换没变」。
  var _refreshing = false;

  /// 作品查询序号（2026-12-12 分类切换修复）：每次 reset 自增，
  /// 旧查询晚到直接丢弃——快速连点胶囊时先点的慢查询不许覆盖
  /// 后点的选择（列表页 _generation 同一口径，详情页此前缺）。
  var _loadSeq = 0;

  /// 当前网格实际对应的筛选（上次 reset 成功时的分类/标签）：
  /// 切换失败（超时/抛错）时选中态回滚到它，胶囊高亮与列表
  /// 永远对得上，不留「选中了有码、列表还是全部」的假象。
  String? _appliedCategory;
  var _appliedTag = '';
  var _appliedKeyword = '';

  /// 详情页正在打开（点卡已推作品详情页、还没弹回）：防双击
  /// 连点推两个详情页。_playWork 推页前置 true，弹回后置 false。
  var _openingDetail = false;

  /// 已加载的数据库作品数（翻页 offset 用它，不用 _works.length——
  /// _works 里还混着 JavDB 补的作品，用它当 offset 会跳过数据库作品）。
  var _dbWorksCount = 0;

  /// JavDB 补的作品数（只在无分类筛选时补，见
  /// _supplementJavdbWorks；计入头顶总数）。
  var _javdbWorksCount = 0;

  /// 头顶“作品 N 部”显示的总数：数据库入库数 + JavDB 补的数（无筛选时）。
  /// 选了分类也不变（只算入库总数，不受筛选影响）；JavDB 没补上之前
  /// 先显示数据库数，补上后再加。0 表示还没算出来，用人物行的数兜底。
  var _headerTotal = 0;

  /// 作品网格列数切换（2026-11-26 照 AvPlay 详情页右上宫格
  /// 图标）：false = 三列（默认），true = 两列大卡。
  var _worksWide = false;

  /// 分类筛选：null = 全部；其余为该女优作品里实际存在的分类名。
  /// 头顶“作品 N 部”总数不受筛选影响；进出详情页即重置（状态只
  /// 活在本页实例里）。与头顶“无码”“推荐”人物标签无关，另起一行。
  String? _selectedCategory;
  var _categories = <({String name, int count})>[];

  /// 有码/无码作品拆分档：'' = 全部作品，'有码'/'无码' =
  /// 只出分类名含该词的作品。与精确分类互斥（选一档清
  /// 另一档），初始值来自列表页 initialWorkKeyword。
  var _workKeyword = '';

  /// 有码/无码各多少部（分类行三档带数，读不到留空不编）。
  int? _censoredCount;
  int? _uncensoredCount;

  /// 作品标签筛选（2026-11-24 标签筛选）：'' = 全部；其余只留带该
  /// 标签的作品，与分类是 AND 关系。初始值来自列表页传来的
  /// initialTag；页内点“标签”可换、点“清除”取消。选了标签时不补
  /// json 作品（json 作品没有标签，补进来就不是“只留带标签的作品”了）。
  var _selectedTag = '';

  /// 传给 worksForPerson/countWorks 的标签参数：'' 转 null（= 全部）。
  String? get _worksVideoTag => _selectedTag.isEmpty ? null : _selectedTag;

  /// 当前筛选下的作品数（翻页用）；头顶总数由人物行的 displayWorks
  /// 显示（只算入库总数，不受筛选影响），不在这里另记。
  var _filteredTotal = 0;

  /// 库里存的播放地址（2026-11-22 用户令：女优库全部播放只走数据
  /// 库里的数据）：只含本地 db 行（多 .db 合并，按女优名 / 番号从
  /// 影视库 db 取回），不含内置 json/m3u 行；点播只试这些
  /// （见 _playWork）。兜底区不渲染，只供点播用。
  var _fallbackEntries = <ActressJsonEntry>[];

  /// 地址池正在建的 Future（_bootstrap 末尾起，不堵首屏）：
  /// 点卡时池子没建好最多等 2 秒（2026-11-24 秒进改法；原来等
  /// 15 秒），等不到按当前池子走，不在点播里卡住。
  Future<void>? _fallbackLoad;

  /// 没有外置数据库：详情页显示空态提示，不显示“人物不存在”。
  var _noDatabase = false;

  /// DB 服务：只建一次，复用同一条 DB 连接（进详情页多次不重开）。
  /// 内部工作库的影视库服务：本页自己建的时候持有，退出时关掉。
  FilmLibraryService? _filmDbService;

  @override
  void initState() {
    super.initState();
    _selectedTag = widget.initialTag;
    _appliedTag = widget.initialTag;
    _workKeyword = widget.initialWorkKeyword;
    _appliedKeyword = widget.initialWorkKeyword;
    _scrollController.addListener(_onScroll);
    _bootstrap();
  }

  @override
  void dispose() {
    _generation++;
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    final generation = ++_generation;
    // 2026-11-20 热换库：进详情页先看库文件变了没有——变了就关旧
    // 连接重开再读；重读失败留旧库并报原因，不崩。没有外置库时
    // 显示空态提示，不说“仍用旧库”（没有旧库可留）。
    final reload = await widget.database.reloadIfChanged();
    if (!mounted || generation != _generation) return;
    if (reload.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(actressReloadErrorText(reload.error!))),
      );
    }
    ActressPerson? person;
    try {
      person = await widget.database.personById(widget.localId);
    } on ActressNoExternalDbException catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _person = null;
        _loading = false;
        _noDatabase = true;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
      return;
    }
    if (!mounted || generation != _generation) return;
    if (person == null) {
      setState(() {
        _person = null;
        _loading = false;
      });
      return;
    }
    setState(() => _person = person);
    // 2026-11-22 加载优化：分类与首屏作品并行取——分类查询原来
    // 0.9~6.3 秒，串行等它完了才取作品，首屏一直转圈；并行后
    // 作品到了就撤转圈出网格，分类 chips 到了再补。
    await Future.wait([_loadCategories(), _loadPage(reset: true)]);
    if (!mounted || generation != _generation) return;
    // 地址池后台建、不堵首屏；点卡时 _playWork 会等它建好。
    _fallbackLoad = _loadFallback();
    await _fallbackLoad;
  }

  /// 该女优作品里实际存在的分类（只含非空分类，按作品数排）：
  /// 空分类的作品不产生标签；分类随同步/镜像补记而变，刷新作品
  /// 时重取。
  Future<void> _loadCategories() async {
    final person = _person;
    if (person == null) return;
    final generation = _generation;
    // 2026-11-26 加载优化：分类查询包 try/catch + 超时静默吞掉。
    // 它与 _loadPage 并发跑（Future.wait），裸 await 抛错会把
    // bootstrap 的等待一起打断；分类胶囊读不到不致命，作品照常。
    try {
      final categories = await widget.database
          .workCategories(person.localId)
          .timeout(_loadMoreTimeout);
      // 有码/无码拆分数与分类清单同节律取，失败留空。
      int? censored;
      int? uncensored;
      try {
        censored = await widget.database
            .countWorks(person.localId, categoryKeyword: '有码')
            .timeout(_loadMoreTimeout);
        uncensored = await widget.database
            .countWorks(person.localId, categoryKeyword: '无码')
            .timeout(_loadMoreTimeout);
      } catch (_) {}
      if (!mounted || generation != _generation) return;
      setState(() {
        _categories = categories;
        _censoredCount = censored;
        _uncensoredCount = uncensored;
      });
    } catch (_) {
      // 分类读不到：胶囊区留空，作品不受影响。
    }
  }

  /// 批量按番号取库里条目（2026-11-22 女优库加载优化）：
  /// 真实提供方（FilmLibraryService）一次主键 IN 取回全部番号，
  /// 不再逐条 LIKE 扫表；其它实现（含测试替身）逐条回落。批量方法
  /// 没放进 FilmDbFallbackProvider 接口（测试替身都是 implements，
  /// 接口多方法就编不过），所以这里按运行时类型分发。
  Future<List<ActressJsonEntry>> _dbEntriesForCodes(
    ActressJsonFallback fallback,
    List<String> codeKeys, {
    String? site,
  }) async {
    if (codeKeys.isEmpty) return const [];
    final provider = fallback.filmDb;
    if (provider == null) return const [];
    try {
      if (provider is FilmLibraryService) {
        return await provider.entriesForCodes(codeKeys, site: site);
      }
      final out = <ActressJsonEntry>[];
      for (final codeKey in codeKeys) {
        out.addAll(await fallback.dbEntriesForCode(codeKey, site: site));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 库里存的播放地址池（只供点播用，从不渲染）：按女优名 + 已加载
  /// 作品番号，只从内部工作库（FilmLibraryService）取行；同番号
  /// 的条目必须留在池里——
  /// _playWork 按番号匹配存的地址播（2026-11-22 用户令：女优库
  /// 全部播放只走数据库里的数据，不读内置 json/m3u、不跨站现取）。
  /// 不调 fallback.load()：那是读本地 json 文件的，DB 行不
  /// 依赖它（活树留了这行调用，这里是死负担，去掉）。
  Future<void> _loadFallback() async {
    final person = _person;
    if (person == null) return;
    final fallback = widget.fallback ?? ActressJsonFallback();
    // DB 提供方接法（与列表页同一接法）：测试注入的 filmDb 优先；
    // 测试注入的 fallback 不接提供方，保持老行为。列表页传来的
    // fallback 自带 filmDb，这里不动它。
    final injectedFilmDb = widget.filmDb;
    if (injectedFilmDb != null) {
      fallback.filmDb = injectedFilmDb;
    } else if (widget.fallback == null) {
      fallback.filmDb ??= _filmDbService ??= FilmLibraryService(
        database: widget.database,
      );
    }
    final site = widget.siteFilter == ActressSiteFilter.all
        ? null
        : widget.siteFilter.siteId;
    final localCodes = {
      for (final work in _works)
        if (work.codeKey.isNotEmpty) work.codeKey,
    };
    final seen = <String>{};
    final merged = <ActressJsonEntry>[];
    void addAll(List<ActressJsonEntry> rows) {
      for (final entry in rows) {
        final dedup = '${entry.site}|${entry.mergeKey}';
        if (seen.contains(dedup)) continue;
        seen.add(dedup);
        merged.add(entry);
      }
    }

    // 2026-11-23 v58 验机修复：地址池分两段上屏——第一段只走主库
    // （FilmLibraryService，IN 主键取，毫秒级），建好立刻 setState，
    // 点卡不再干等；第二段再走主库重查一遍（去重后基本无新增），
    // 补进来再 setState 一次。原来两段串行完才一次 setState，
    // 池子建得慢时 _playWork 的 15 秒超时一到就按空池子报
    // “库里暂无播放地址”，其实地址都在库里。
    final provider = fallback.filmDb;
    final FilmLibraryService? primary = provider is FilmLibraryService
        ? provider
        : null;
    if (primary != null) {
      try {
        for (final name in [person.displayName, ...person.aliases]) {
          addAll(await primary.entriesForActress(name, site: site));
        }
        final codes = localCodes.toList();
        if (codes.isNotEmpty) {
          addAll(await primary.entriesForCodes(codes, site: site));
        }
      } catch (_) {
        // 主库这段失败不堵第二段（第二段还会再试主库一次）。
      }
      if (mounted && merged.isNotEmpty) {
        setState(() => _fallbackEntries = merged);
      }
    }

    // 第二段：主库重查（去重后基本无新增），补进来再上屏。
    try {
      for (final name in [person.displayName, ...person.aliases]) {
        addAll(await fallback.dbEntriesForActress(name, site: site));
      }
      final codes = localCodes.toList();
      if (codes.isNotEmpty) {
        addAll(await _dbEntriesForCodes(fallback, codes, site: site));
      }
    } catch (_) {
      // 第二段失败不丢第一段的池子。
    }

    // 播放地址池到此为止：只用数据库两段（2026-11-27 用户令撤
    // 内置 who's 索引，原第三段「库里没有的番号补一条 who's 直链」
    // 随资产删除一并取消——库里没有的番号不再凭空多出线路）。
    if (!mounted) return;
    setState(() => _fallbackEntries = merged);
    // 数据库封面兜底（2026-11-21，DB 行不是 json/m3u）：无封面作品
    // 按番号去库里（主库 + 其它 .db）要一次封面——用户库里本来就
    // 存着这张剧照，没必要留灰块。只贴本页已加载的作品，来源记 'db'。
    await _attachDbCovers(fallback);
  }

  /// 数据库封面兜底（2026-11-21）：按番号去库里（主库 + 其它 .db）
  /// 要一次封面——用户库里本来就存着这张剧照，没必要留灰块。只贴
  /// 本页已加载的作品，来源记 'db'。
  Future<void> _attachDbCovers(ActressJsonFallback fallback) async {
    final person = _person;
    final provider = fallback.filmDb;
    if (person == null || provider == null) return;
    // 2026-11-22 加载优化：无封面作品的番号一次批量取封面，
    // 不再逐部调 entriesForCode 全表扫（见 _loadFallback）。
    final uncovered = <ActressWork>[
      for (final work in _works)
        if (!work.hasCover && work.codeKey.isNotEmpty) work,
    ];
    if (uncovered.isEmpty) return;
    List<ActressJsonEntry> rows;
    try {
      rows = await _dbEntriesForCodes(fallback, [
        for (final work in uncovered) work.codeKey,
      ]);
    } catch (_) {
      return;
    }
    final picByCode = <String, String>{};
    for (final entry in rows) {
      if (entry.vodPic.isEmpty) continue;
      picByCode.putIfAbsent(entry.codeKey, () => entry.vodPic);
    }
    // 2026-11-26 加载优化：补图只在内存里做（copyWith 换封面后
    // setState），不再 attachCover 写回 works 行——名单主连接已
    // 改只读，详情页不该再有任何写库动作（库只读使用、内容变更
    // 只经换库文件）。代价是每次进详情页重查一次封面，可接受。
    var changed = false;
    final updated = <ActressWork>[
      for (final work in _works)
        if (!work.hasCover &&
            (picByCode[normalizeAvCode(work.codeKey)]?.isNotEmpty ?? false))
          () {
            changed = true;
            return work.copyWith(
              coverSource: 'db',
              coverUrl: picByCode[normalizeAvCode(work.codeKey)]!,
            );
          }()
        else
          work,
    ];
    if (changed && mounted) {
      setState(() => _works = updated);
    }
  }

  void _onScroll() {
    if (_loadingMore || !_hasMore || _loading || _refreshing) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 600) {
      unawaited(_loadPage());
    }
  }

  Future<void> _loadPage({bool reset = false}) async {
    final person = _person;
    if (person == null) return;
    if (reset) {
      final generation = _generation;
      // 2026-12-12 分类切换修复：序号 + 筛选快照。连点胶囊时
      // 旧查询晚到丢弃；查询期间再切筛选，本次 works/count 仍按
      // 发起时的筛选成对取，不串味。
      final seq = ++_loadSeq;
      final category = _selectedCategory;
      final tag = _selectedTag;
      final keyword = _workKeyword;
      final videoTag = tag.isEmpty ? null : tag;
      // 首次进页显示全屏转圈；切换分类时保留旧网格，等新数据到了
      // 再换，不闪“暂无作品”；但盖刷新遮罩（见 _refreshing）。
      final firstLoad = _works.isEmpty && _loading;
      if (firstLoad) {
        setState(() {
          _loading = true;
          _works = [];
          _hasMore = true;
          _worksError = null;
        });
      } else if (_works.isNotEmpty) {
        setState(() => _refreshing = true);
      }
      // 2026-11-26 加载优化：作品查询包 try/catch + 首屏超时。
      // 此前裸 await：抛一次错 _loading 永远清不掉，作品区永久
      // 转圈且无声。现在失败必清标志：作品为空进失败态（原因 +
      // 重试钮），有旧作品时旧网格留着、只弹一句。
      try {
        final works = await widget.database
            .worksForPerson(
              person.localId,
              offset: 0,
              limit: _pageSize,
              category: category,
              videoTag: videoTag,
              categoryKeyword: keyword.isEmpty ? null : keyword,
            )
            .timeout(_firstPageTimeout);
        final filteredTotal = await widget.database
            .countWorks(
              person.localId,
              category: category,
              videoTag: videoTag,
              categoryKeyword: keyword.isEmpty ? null : keyword,
            )
            .timeout(_firstPageTimeout);
        if (!mounted || generation != _generation || seq != _loadSeq) {
          return;
        }
        setState(() {
          _works = works;
          _dbWorksCount = works.length;
          _javdbWorksCount = 0;
          _filteredTotal = filteredTotal;
          _appliedCategory = category;
          _appliedTag = tag;
          _appliedKeyword = keyword;
          // 无筛选时头顶总数就是数据库总数（JavDB 补上后在
          // _supplementJavdbWorks 里再加）；选了分类/标签不改头顶总数。
          if (category == null && tag.isEmpty && keyword.isEmpty) {
            _headerTotal = filteredTotal;
          }
          _hasMore = works.length < filteredTotal;
          _loading = false;
          _refreshing = false;
          _worksError = null;
        });
        // 首屏先出数据库作品，JavDB 补的作品后台接上（不 await、
        // 不堵首屏）；落卡前按当时的 _works 再过一遍归一番号
        // 去重，同番号只留本地库那条。
        unawaited(_supplementJavdbWorks());
      } catch (e) {
        if (!mounted || generation != _generation || seq != _loadSeq) {
          return;
        }
        setState(() {
          _loading = false;
          _refreshing = false;
          // 2026-12-12 分类切换修复：切换失败选中态回滚到当前
          // 网格实际的筛选——此前胶囊高亮停在新分类、列表还是
          // 旧的，用户看就是「切换没变」。
          _selectedCategory = _appliedCategory;
          _selectedTag = _appliedTag;
          _workKeyword = _appliedKeyword;
          if (_works.isEmpty) _worksError = _shortLoadError(e);
        });
        if (_works.isNotEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('作品刷新失败：${_shortLoadError(e)}')),
          );
        }
      }
      return;
    }
    if (_loadingMore || !_hasMore || _refreshing) return;
    final generation = _generation;
    final seq = _loadSeq;
    setState(() => _loadingMore = true);
    try {
      final works = await widget.database
          .worksForPerson(
            person.localId,
            offset: _dbWorksCount,
            limit: _pageSize,
            category: _appliedCategory,
            videoTag: _appliedTag.isEmpty ? null : _appliedTag,
            categoryKeyword: _appliedKeyword.isEmpty ? null : _appliedKeyword,
          )
          .timeout(_loadMoreTimeout);
      if (!mounted || generation != _generation || seq != _loadSeq) {
        if (mounted) setState(() => _loadingMore = false);
        return;
      }
      setState(() {
        _works = [..._works, ...works];
        _dbWorksCount += works.length;
        _hasMore = _works.length < _filteredTotal;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingMore = false);
      if (generation != _generation || seq != _loadSeq) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载更多失败：${_shortLoadError(e)}')));
    }
  }

  /// 加载失败原因的短文案（与列表页同一口径）：超时说清是超时，
  /// 其余取错误第一行截断。
  static String _shortLoadError(Object error) {
    if (error is TimeoutException) return '加载超时，请重试';
    final first = error.toString().split('\n').first.trim();
    return first.length > 80 ? '${first.substring(0, 80)}…' : first;
  }

  /// JavDB 作品补充（2026-11-27 问题 2 合并）：按女优名向
  /// JavDB 搜作品，本地库没有的番号才补进来
  /// ——归一番号去重、同番号只留本地库那条（播放优先本地库
  /// 线路）。口径：只在无分类/标签筛选时补、
  /// 不堵首屏、拉不到静默不补、不拿假数据凑数。补进来的卡
  /// 点播走本页既有番号竞速（JavDB 本身不给播放线路，播放
  /// 按番号搜线路，与 openJavdbWork 同一模型）。
  Future<void> _supplementJavdbWorks() async {
    final client = widget.javdbClient;
    final person = _person;
    if (client == null || person == null) return;
    if (_selectedCategory != null ||
        _selectedTag.isNotEmpty ||
        _workKeyword.isNotEmpty ||
        _javdbWorksCount > 0) {
      return;
    }
    final generation = _generation;
    final seq = _loadSeq;
    List<JavdbMovie> movies;
    try {
      movies = await client.searchMovies(person.displayName);
    } catch (_) {
      return;
    }
    if (!mounted || generation != _generation || seq != _loadSeq) return;
    if (_selectedCategory != null ||
        _selectedTag.isNotEmpty ||
        _workKeyword.isNotEmpty) {
      return;
    }
    final fresh = javdbMoviesNotInLocal(
      movies,
      _works.map((work) => work.codeKey),
    );
    if (fresh.isEmpty) return;
    final extra = <ActressWork>[
      for (final movie in fresh)
        ActressWork(
          id: 0,
          personId: person.localId,
          codeKey: movie.number,
          titleKey: movie.number,
          site: 'javdb',
          codeDisplay: movie.number,
          title: movie.title,
          date: movie.releaseDate,
          coverSource: 'javdb',
          coverUrl: movie.poster,
        ),
    ];
    setState(() {
      _works = [..._works, ...extra];
      _javdbWorksCount = extra.length;
      _filteredTotal += extra.length;
      _headerTotal = _filteredTotal;
      _hasMore = _works.length < _filteredTotal;
    });
  }

  /// 按 id 在当前库里重取一部作品（热换库后用）：新库里没有了返回 null。
  /// id 为 0 的作品都来自补充链（JavDB 补、或按番号查到的本地库行），
  /// 直接返回原作品，不按“新库里没有了”处理。
  Future<ActressWork?> _refetchWork(ActressWork work) async {
    // id 为 0 的作品都来自补充链（JavDB 补、或按番号查到的本地库行）：
    // 它们不在人物关联表里，按人重取查不到，留原样；
    // 播放地址由重建的地址池按番号兜底，不在这里丢掉。
    if (work.id == 0) return work;
    final person = _person;
    if (person == null) return null;
    final works = await widget.database.worksForPerson(
      person.localId,
      offset: 0,
      limit: _works.length + 60,
      category: _selectedCategory,
      videoTag: _worksVideoTag,
      categoryKeyword: _workKeyword.isEmpty ? null : _workKeyword,
    );
    for (final candidate in works) {
      if (work.id != 0 && candidate.id == work.id) return candidate;
      if (work.id == 0 &&
          candidate.codeKey == work.codeKey &&
          candidate.titleKey == work.titleKey) {
        return candidate;
      }
    }
    return null;
  }

  /// 点卡进作品详情页（2026-11-24 用户令的落点，整搬批切
  /// 片 4 改接）：热换库重读后把作品交凡人作品详情页——库
  /// 里有可播行走本地入口、没有走番号入口；竞速（库线优
  /// 先分层）、判死换线、进页自动起播（裁决 #13）都在作
  /// 品详情页内完成，本页不再自跑竞速（原火蚁版在本页跑
  /// 四路竞速推宿主 DetailScreen，凡人不搬宿主页）。
  Future<void> _playWork(ActressWork work) async {
    if (_openingDetail) return;
    // 2026-11-20 热换库：播之前先看库文件变了没有——变了就关旧连接
    // 重开，再按当前库重取这部作品与兜底条目，不播缓存的旧地址。
    // 重读失败留旧库并报原因，不崩；作品在新库里没有了就提示并
    // 刷新列表，不硬播。
    var currentWork = work;
    final reload = await widget.database.reloadIfChanged();
    if (reload.error != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(actressReloadErrorText(reload.error!))),
      );
    }
    if (reload.reloaded && mounted) {
      final fresh = await _refetchWork(work);
      if (!mounted) return;
      if (fresh == null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('这部作品在新库里没有了')));
        await _loadPage(reset: true);
        return;
      }
      currentWork = fresh;
      _fallbackLoad = _loadFallback();
      await _fallbackLoad;
      if (!mounted) return;
    }
    // 取地址：池子第一段（主库 IN 主键取，毫秒级）建好就立刻
    // setState 进 _fallbackEntries，进页后点卡时基本已在。
    // 池子还没建好（刚进页就点卡）最多等 2 秒，不再等整个池子
    // （第二段多库 LIKE 扫要几分钟；原来等 15 秒）。
    // 2026-11-26 用户令（覆盖 2026-11-22“只走数据库”）：库里
    // 地址仍是第一段与首播默认；库里没有这个番号时不再直接
    // 拒绝，改走在线竞速找线路（见下方 firstDetail 为空的
    // 分支）；库里地址全灭时换线链继续出在线验活线路。
    // 库里这个人名下、番号相同的地址行（_fallbackEntries 现在只有 DB 行）。
    // 2026-11-22 修复：作品侧 codeKey 是库里的 vod_id 原样（rki-6042），
    // 兜底条目的 codeKey 是归一化番号（RKI6042）——直接比字符串永远
    // 不相等，导致库里 32 万条直链一条都取不到、点播放只能去跨站爬。
    // 统一归一化比较，见 jsonEntriesForWorkCode。
    List<ActressJsonEntry> dbRows = jsonEntriesForWorkCode(
      _fallbackEntries,
      currentWork.codeKey,
    );
    // 通用库作品没有番号（codeKey 为空、标题里才有番号）时按标题
    // 匹配池子条目：池子里的同一条作品就是从通用库读出来的，
    // 标题相同；标题归一化后为空时不匹配（见 jsonEntriesForWorkTitle）。
    if (dbRows.isEmpty && currentWork.codeKey.trim().isEmpty) {
      dbRows = jsonEntriesForWorkTitle(
        _fallbackEntries,
        currentWork.displayTitle,
      );
    }
    if (dbRows.isEmpty) {
      final poolLoad = _fallbackLoad;
      if (poolLoad != null) {
        try {
          await poolLoad.timeout(const Duration(seconds: 2));
        } catch (_) {
          // 超时：按当前池子走，不在点播里卡住。
        }
        if (!mounted) return;
        dbRows = jsonEntriesForWorkCode(_fallbackEntries, currentWork.codeKey);
        if (dbRows.isEmpty && currentWork.codeKey.trim().isEmpty) {
          dbRows = jsonEntriesForWorkTitle(
            _fallbackEntries,
            currentWork.displayTitle,
          );
        }
      }
    }
    // 【整搬批切片 4 落点改接】原火蚁版在本页内跑四路竞速、
    // 组装 DramaDetail 推其宿主 DetailScreen 播（换线链/会话
    // 缓存都挂在那条链上）；凡人不搬宿主页（裁决 #1/#19），
    // 作品改落凡人作品详情页：它自带同一套分层竞速（库线
    // 优先）＋判死换线（含持久预约第二顺位）＋进页自动起
    // 播（裁决 #13），本页只管把作品交过去——库里有可播行
    // 走本地入口（vodId），没有走番号入口（页内反查＋在线
    // 搜线）。原竞速/换线链/会话缓存随宿主页一并退役。
    String? playableVodId;
    for (final row in dbRows) {
      if (row.playable) {
        playableVodId = row.vodId;
        break;
      }
    }
    if (!mounted) return;
    Widget buildWorkDetail() => playableVodId != null
        ? ActressWorkDetailPage.local(
            vodId: playableVodId,
            fallback: ActressLibraryDbFallback.shared,
            repository: widget.repository,
          )
        : ActressWorkDetailPage.byCode(
            code: currentWork.codeDisplay.isNotEmpty
                ? currentWork.codeDisplay
                : currentWork.codeKey,
            title: currentWork.displayTitle,
            poster: currentWork.coverUrl,
            fallback: ActressLibraryDbFallback.shared,
            repository: widget.repository,
          );
    // 榜单作品点开进详情页播放界面（2026-12-22 用户截图
    // 令，覆盖 2026-12-21 作品也不跳转）：女优头像下钻
    // 仍当前页显示作品网格，点作品推整页详情播放。
    _openingDetail = true;
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: 'detail'),
          builder: (_) => buildWorkDetail(),
        ),
      );
    } finally {
      _openingDetail = false;
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final person = _person;
    final colors = Theme.of(context).colorScheme;
    // 2026-11-26 照 AvPlay 详情页截图改浅色：白底 + 返回/
    // 名字顶栏；右上宫格切换（作品列数）+ 星标（女优收藏，
    // 批6 落地 ActressFavStore 后补的真按钮，此前无对应功能
    // 故不编假按钮）。内嵌形态（当前页看作品）共用同一套
    // 动作，只把 AppBar 换成返回名单行。
    final actions = <Widget>[
      if (person != null)
        ListenableBuilder(
          listenable: ActressFavStore.instance.listenable,
          builder: (context, _) {
            final faved = ActressFavStore.instance.containsName(
              person.displayName,
            );
            return IconButton(
              key: const ValueKey('actress-detail-fav-toggle'),
              tooltip: faved ? '取消收藏' : '收藏女优',
              icon: Icon(
                faved ? Icons.star_rounded : Icons.star_border_rounded,
                color: faved ? Colors.amber : null,
              ),
              onPressed: () => unawaited(_toggleFav(person)),
            );
          },
        ),
      if (person != null)
        ListenableBuilder(
          listenable: MpAutoOfflineStore.instance,
          builder: (context, _) {
            final subbed = MpAutoOfflineStore.instance.isSubscribed(
              'actress:${person.localId}',
            );
            return IconButton(
              key: const ValueKey('actress-detail-mp-subscribe'),
              tooltip: subbed ? '取消订阅自动化' : '订阅自动化',
              icon: Icon(
                subbed ? Icons.auto_awesome : Icons.auto_awesome_outlined,
                color: subbed ? AvStyle.accent : null,
              ),
              onPressed: () async {
                await MpAutoOfflineStore.instance.toggleActress(
                  personId: person.localId,
                  name: person.displayName,
                );
                unawaited(MpAutoOfflineService.instance.runOnce());
              },
            );
          },
        ),
      IconButton(
        key: const ValueKey('actress-detail-view-toggle'),
        tooltip: '切换作品列数',
        icon: Icon(
          _worksWide ? Icons.grid_view_rounded : Icons.view_module_rounded,
        ),
        onPressed: () => setState(() => _worksWide = !_worksWide),
      ),
    ];
    final body = Stack(
      children: [
        _loading
            ? Center(child: CircularProgressIndicator(color: AvStyle.accent))
            : person == null
            ? Center(
                child: Text(
                  _noDatabase
                      ? '未找到外置数据库：请把 女优库.db 放进 MYTV/db/，再点“重新加载数据库”'
                      : '人物不存在',
                  style: TextStyle(color: AvStyle.text),
                ),
              )
            : CustomScrollView(
                controller: _scrollController,
                slivers: [
                  SliverToBoxAdapter(
                    child: widget.worksOnly
                        ? _buildRankingInlineHeader(person)
                        : _buildHeader(person, colors),
                  ),
                  // 分类标签筛选（2026-11-20 用户令新增）：另起一行，
                  // 与头顶“无码”“推荐”人物标签无关。只显示该女优
                  // 作品里实际存在的分类；无分类的作品只在“全部”
                  // 里，不产生标签。
                  // 2026-12-12 分类切换修复：胶囊行只看分类表，
                  // 不看当前作品是否为空——分类×标签筛出 0 部时
                  // 胶囊行此前整行消失，用户切不回全部。
                  if (!widget.worksOnly &&
                      (_categories.isNotEmpty ||
                          _censoredCount != null ||
                          _uncensoredCount != null ||
                          _workKeyword.isNotEmpty))
                    SliverToBoxAdapter(child: _buildCategoryFilter()),
                  if (!widget.worksOnly && _works.isNotEmpty)
                    SliverToBoxAdapter(child: _worksTitle(person)),
                  // 播放地址池一直不显示（2026-11-20 用户定：内置
                  // 播放源不能让别人看出来），只做后台点播用（只读
                  // 女优库.db，见 _playWork）。本地零作品时只显示
                  // “暂无作品”，不再为地址池留位置。
                  if (_works.isEmpty)
                    _worksError != null
                        ? SliverFillRemaining(
                            // 2026-11-26 加载优化：作品加载失败态
                            // （原因 + 重试），替代抛错后永久转圈/
                            // 误报「暂无作品」。
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '加载失败：$_worksError',
                                    key: const ValueKey(
                                      'actress-detail-load-error',
                                    ),
                                    style: TextStyle(color: AvStyle.dim),
                                  ),
                                  const SizedBox(height: 12),
                                  FilledButton(
                                    key: const ValueKey('actress-detail-retry'),
                                    onPressed: () =>
                                        unawaited(_loadPage(reset: true)),
                                    child: const Text('重试'),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : SliverFillRemaining(
                            child: Center(
                              child: Text(
                                '暂无作品',
                                style: TextStyle(color: AvStyle.dim),
                              ),
                            ),
                          )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                      sliver: SliverGrid(
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: _worksWide ? 2 : 3,
                          mainAxisSpacing: 14,
                          crossAxisSpacing: 10,
                          childAspectRatio: _worksWide ? 0.60 : 0.53,
                        ),
                        delegate: SliverChildBuilderDelegate((context, index) {
                          if (index >= _works.length) {
                            return Center(
                              child: CircularProgressIndicator(
                                color: AvStyle.accent,
                              ),
                            );
                          }
                          final work = _works[index];
                          // 2026-11-26 照 AvPlay 详情页作品卡：与
                          // 列表屏同款 AvWorkCard（竖版封面 + 标题
                          // 一行 + 番号酒红 + 日期灰字），点卡走
                          // _playWork（行为不变）。原 DramaTile +
                          // 海报中央播放键叠层随浅色版式撤下（全站
                          // 共用的 DramaTile 本体不动）。
                          // 合并后一张脸（2026-11-29 用户令）：
                          // JavDB 补进来的作品也不再挂来源角标。
                          return AvWorkCard(
                            key: ValueKey('actress-work-${work.id}'),
                            cover: work.coverUrl,
                            title: work.displayTitle,
                            code: work.codeDisplay,
                            date: work.date,
                            actress: person.displayName,
                            sourceLabel: dbPlaySourceLabels(
                              work.sites.isNotEmpty ? work.sites : [work.site],
                            ),
                            hasHd: work.category.contains('高清'),
                            onTap: () => _playWork(work),
                          );
                        }, childCount: _works.length + (_hasMore ? 1 : 0)),
                      ),
                    ),
                ],
              ),
        // 2026-12-12 分类切换修复：切换分类/标签刷新中盖遮罩
        // 转圈（旧网格留着防闪空），查询被堵时界面有明确反馈，
        // 不再纹丝不动像没点中。遮罩不挡点击，连点胶囊靠
        // _loadSeq 序号丢弃旧结果。
        if (_refreshing)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.25),
                child: Center(
                  child: CircularProgressIndicator(
                    key: const ValueKey('actress-detail-refreshing'),
                    color: AvStyle.accent,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
    if (widget.embedded) {
      if (widget.worksOnly) {
        return ColoredBox(
          key: const ValueKey('actress-detail-inline'),
          color: AvStyle.bg,
          child: body,
        );
      }
      return ColoredBox(
        key: const ValueKey('actress-detail-inline'),
        color: AvStyle.bg,
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  key: const ValueKey('actress-detail-inline-back'),
                  tooltip: '返回列表',
                  icon: Icon(Icons.arrow_back_rounded, color: AvStyle.text),
                  onPressed: widget.onClose,
                ),
                Expanded(
                  child: Text(
                    person?.displayName ?? '女优详情',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AvStyle.text,
                      fontWeight: FontWeight.w800,
                      fontSize: 17,
                    ),
                  ),
                ),
                ...actions,
              ],
            ),
            Expanded(child: body),
          ],
        ),
      );
    }
    return Scaffold(
      backgroundColor: AvStyle.bg,
      appBar: AppBar(
        backgroundColor: AvStyle.bg,
        foregroundColor: AvStyle.text,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(
          person?.displayName ?? '女优详情',
          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 19),
        ),
        actions: actions,
      ),
      body: body,
    );
  }

  /// 星标切换女优收藏（批6）：快照带头像/作品数/最近一部，
  /// 收藏大屏女优页打开时再用库现数刷新。
  Future<void> _toggleFav(ActressPerson person) async {
    if (!ActressFavStore.instance.isReady) {
      await ActressFavStore.instance.init();
    }
    var latestTitle = '';
    var latestDate = '';
    for (final work in _works) {
      if (work.date.compareTo(latestDate) > 0) {
        latestDate = work.date;
        latestTitle = work.displayTitle;
      }
    }
    final now = DateTime.now();
    final added = await ActressFavStore.instance.toggle(
      ActressFav(
        name: person.displayName,
        avatarUrl: person.avatarUrl,
        localId: person.localId,
        worksCount: _headerTotal > 0 ? _headerTotal : person.displayWorks,
        latestWorkTitle: latestTitle,
        latestWorkDate: latestDate,
        addedAt: now,
        updatedAt: now,
      ),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(added ? '已收藏 ${person.displayName}' : '已取消收藏'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// 榜单页内下钻头像行：点击榜单后在原页面显示女优头像、
  /// 名字和作品数，下方接作品网格；顶部搜索与页签由宿主
  /// 保持不变，不推路由、不跳页面。
  Widget _buildRankingInlineHeader(ActressPerson person) {
    final total = _headerTotal > 0 ? _headerTotal : person.displayWorks;
    return Padding(
      key: const ValueKey('actress-ranking-inline-header'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Row(
        children: [
          ActressAvatar(
            key: const ValueKey('actress-ranking-inline-avatar'),
            avatarUrl: person.avatarUrl,
            name: person.displayName,
            radius: 36,
            database: widget.database,
            personId: person.localId,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  person.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AvStyle.text,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '共 $total 部',
                  style: TextStyle(color: AvStyle.dim, fontSize: 13.5),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(ActressPerson person, ColorScheme colors) {
    // 2026-11-26 照 AvPlay 女优详情页截图：大圆形头像在左，
    // 右边竖排本名 / 别名 / 「N 部影片」（部数取库里实际存数
    // _headerTotal / displayWorks，不拿站点宣称数）；人物资料
    // 里带外链时下方一条整宽描边钮（按域名显示服务名），
    // 没有外链就不放（不编）。
    final total = _headerTotal > 0 ? _headerTotal : person.displayWorks;
    final link = _personLink(person);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              ActressAvatar(
                avatarUrl: person.avatarUrl,
                name: person.displayName,
                radius: 52,
                database: widget.database,
                personId: person.localId,
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      person.displayName,
                      style: TextStyle(
                        color: AvStyle.warm,
                        fontSize: 15.5,
                        height: 1.35,
                      ),
                    ),
                    if (person.aliases.isNotEmpty)
                      Text(
                        person.aliases.join(' / '),
                        style: TextStyle(
                          color: AvStyle.warm,
                          fontSize: 15.5,
                          height: 1.35,
                        ),
                      ),
                    // 合并后一张脸（2026-11-29 用户令）：计数
                    // 只报合并总数，不再分家报（撤 2026-11-28
                    // 的来源分开计数）。
                    Text(
                      '共 $total 部',
                      style: TextStyle(
                        color: AvStyle.warm,
                        fontSize: 15.5,
                        height: 1.35,
                      ),
                    ),
                    // 头像旁女优信息行（2026-12-18 用户令）：
                    // 年龄/出道年/身高/三围，有真实资料才显、
                    // 缺的隐藏不编造，全缺整行不出。
                    if (actressProfileInfoLine(person.about).isNotEmpty)
                      Text(
                        actressProfileInfoLine(person.about),
                        style: TextStyle(
                          color: AvStyle.dim,
                          fontSize: 13.5,
                          height: 1.35,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (person.tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final tag in person.tags)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: AvStyle.border),
                    ),
                    child: Text(
                      tag,
                      style: TextStyle(color: AvStyle.dim, fontSize: 12),
                    ),
                  ),
              ],
            ),
          ],
          if (link != null) ...[
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                key: const ValueKey('actress-detail-link'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AvStyle.accent,
                  side: BorderSide(color: AvStyle.border),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                onPressed: () => unawaited(_copyPersonLink(link.$1)),
                child: Text(
                  link.$2,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 人物资料里的第一条外链（about 字段里值为 http(s) 地址的
  /// 条目）：返回 (地址, 服务名)；服务名按域名认（twitter/x →
  /// Twitter、instagram → Instagram），认不出显示「主页」。
  /// 没有外链返回 null（按钮不放）。
  (String, String)? _personLink(ActressPerson person) {
    for (final value in person.about.values) {
      final url = value.trim();
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        continue;
      }
      final host = Uri.tryParse(url)?.host ?? '';
      final label = host.contains('twitter') || host == 'x.com'
          ? 'Twitter'
          : host.contains('instagram')
          ? 'Instagram'
          : '主页';
      return (url, label);
    }
    return null;
  }

  /// 外链钮动作：复制链接（App 内没有现成的外跳浏览器通道，
  /// 复制后用户可自行粘贴打开），给个明确反馈。
  Future<void> _copyPersonLink(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('链接已复制')));
  }

  /// 作品区标题（照 AvPlay 详情页的“她的作品”）：性别男显示
  /// 「他的作品」，其余「她的作品」。
  Widget _worksTitle(ActressPerson person) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          person.sex == 'male' ? '“他的作品”' : '“她的作品”',
          style: TextStyle(
            color: AvStyle.text,
            fontSize: 17,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }

  /// 分类标签筛选行：横向滑动；第一个是“全部”，后面是该女优作品里
  /// 实际存在的分类（带部数，0 部的分类不出现）。点中只筛当前这个
  /// 女优的作品列表，头顶总数不动。
  /// 2026-11-24 标签筛选：最前面同样放“标签”入口（点开底部弹窗
  /// 换标签）；选了标签时显示“标签：<名>”+“清除”。
  Widget _buildCategoryFilter() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _categoryChip(
              label: _selectedTag.isEmpty ? '标签' : '标签：$_selectedTag',
              selected: _selectedTag.isNotEmpty,
              onTap: _openTagSheet,
            ),
            if (_selectedTag.isNotEmpty)
              _categoryChip(
                label: '清除',
                selected: false,
                onTap: () => _setTag(''),
              ),
            // 有码/无码作品三档（2026-12-22 用户令作品分成
            // 有码作品和无码作品）：恒摆在精确分类前面，带
            // 各自部数；与精确分类互斥、恒一枚选中。
            _categoryChip(
              label: '全部作品',
              selected: _selectedCategory == null && _workKeyword.isEmpty,
              onTap: () => _selectWorkKeyword(''),
            ),
            _categoryChip(
              label: _censoredCount == null ? '有码作品' : '有码作品（$_censoredCount）',
              selected: _workKeyword == '有码',
              onTap: () => _selectWorkKeyword('有码'),
            ),
            _categoryChip(
              label: _uncensoredCount == null
                  ? '无码作品'
                  : '无码作品（$_uncensoredCount）',
              selected: _workKeyword == '无码',
              onTap: () => _selectWorkKeyword('无码'),
            ),
            for (final category in _categories)
              _categoryChip(
                label: '${category.name}（${category.count}）',
                selected: _selectedCategory == category.name,
                onTap: () => _selectCategory(category.name),
              ),
            // 关联语义（2026-11-30 追加令一③）：选中分类后
            // 可跳关联作品页——本地＋挂载＋MissAV 在线的
            // 「本女优×此分类」作品混排标总数。
            if (_selectedCategory != null)
              _categoryChip(
                label: '全部渠道',
                selected: false,
                onTap: _openCategoryWorks,
              ),
          ],
        ),
      ),
    );
  }

  /// 打开标签筛选底部弹窗（与列表页同一份 ActressTagSheet）：
  /// 列出数据库里的全部标签，点标签即筛本页作品，点“全部”即清空。
  /// 没有标签也照常打开，如实显示“暂无标签”。
  Future<void> _openTagSheet() async {
    List<(String, int)> tags;
    try {
      tags = await widget.database.dbTags();
    } catch (_) {
      tags = const [];
    }
    if (!mounted) return;
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      builder: (sheetContext) => SizedBox(
        height: MediaQuery.of(context).size.height * 0.75,
        child: ActressTagSheet(
          tags: tags,
          selected: _selectedTag,
          onSelected: (tag) => Navigator.of(sheetContext).pop(tag),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    await _setTag(selected);
  }

  Future<void> _setTag(String tag) async {
    if (_selectedTag == tag) return;
    setState(() => _selectedTag = tag);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    await _loadPage(reset: true);
  }

  Widget _categoryChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: AvPill(
        key: ValueKey('actress-category-$label'),
        label: label,
        selected: selected,
        onTap: onTap,
      ),
    );
  }

  /// 跳「女优×分类」关联作品页（2026-11-30 追加令一
  /// ③）：库原生分类名先经 MissAV 框架模糊匹配成 tid，
  /// 匹配不上就用原名开页（本地/挂载段照常、在线段跳
  /// 过）。
  void _openCategoryWorks() {
    final name = _selectedCategory;
    if (name == null) return;
    final tid = missavTidForDbName(name);
    final category = tid != null
        ? missavCategoryOf(tid)!
        : MissavCategory('', name);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ActressCategoryWorksPage(
          category: category,
          actressName: _person?.displayName ?? '',
          repository: widget.repository,
          store: widget.store,
          database: widget.database,
        ),
      ),
    );
  }

  Future<void> _selectCategory(String? category) async {
    if (_selectedCategory == category && _workKeyword.isEmpty) return;
    setState(() {
      _selectedCategory = category;
      _workKeyword = '';
    });
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    await _loadPage(reset: true);
  }

  /// 有码/无码作品三档切换：选档清精确分类，全部作品两
  /// 档都清回全量。
  Future<void> _selectWorkKeyword(String keyword) async {
    if (_workKeyword == keyword && _selectedCategory == null) return;
    setState(() {
      _workKeyword = keyword;
      _selectedCategory = null;
    });
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    await _loadPage(reset: true);
  }
}
