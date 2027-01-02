import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/film_strip/film_strip_preview.dart';
import '../widgets/film_strip/hourly_rotation.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/xp/xp_whos_crawl_window.dart';
import 'actress_av_style.dart';
import 'actress_avatar.dart';
import 'actress_database.dart';
import 'actress_detail_page.dart';
import 'actress_inline_works.dart';
import 'javdb_api.dart';
import 'javdb_actress_merge.dart';
import 'javdb_view.dart';
import 'actress_film_library.dart';
import 'actress_generic_db.dart';
import 'actress_json_fallback.dart';
import 'actress_models.dart';
import 'actress_mytv_bind.dart';
import 'actress_storage_access.dart';
import 'all_files_access_prompt.dart';
import 'actress_working_db.dart';
import 'actress_neon.dart';
import 'actress_nvku_cache.dart';
import 'actress_sql_import.dart';
import 'actress_sql_import_controller.dart';
import 'actress_sql_import_section.dart';
import 'actress_db_import.dart';
import 'actress_db_kind.dart';
import 'actress_db_manage_page.dart';
import 'actress_db_source.dart';
import 'import_job_service.dart' show ImportKeepAlive;
import 'actress_adapter_models.dart';
import 'whos_crawl_section.dart';
import 'whos_fallback.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_store.dart';
import 'actress_adapter_player.dart';
import 'actress_adapter_http.dart';
import 'actress_roster_sources.dart';
import 'actress_widgets.dart' show AmateurRotatingCover, coverFallbackForPerson;
import 'video_db_normalize.dart' show actressRollupSignatureVersion;

/// 女优库浏览页：人物列表 + 搜索/性别筛选/排序 + 同步横幅。
///
/// 打开只读导入进来的内部工作库（应用私有目录下的 女优库.db，
/// 只由 .sql 导入建/换，见 actress_sql_import.dart）+ 本地
/// json/m3u 兜底，不自动爬取网站、不后台自动续爬、不自动生成
/// （2026-11-20 用户令：不自动爬取；2026-11-22 用户令最终口径：
/// 没有导入的库就是空库，不灌内置 json 种子、不走互联网同步；
/// 2026-11-25 用户令：读本地 .db 的老路全删，只留 .sql 导入）；
/// 同步只在用户点了刷新/重试时跑一次，跑完不自动再续。排行榜入口
/// 在顶栏奖杯钮。全站叠加入口在同步横幅下方：手动开始/继续，按番号
/// 把各站作品叠加进库，断点续跑，不自动跑、不与名册同步抢着跑。
/// 同步/现爬进行中、列表还空时，每 8 秒节流刷新一次列表（有人
/// 出现即停），爬到的条目写盘后进库，列表陆续出人。
/// 站点筛选下拉选项（纯函数，供测试直接验）：全部 + mjv + whos +
/// 片库全部可见视频站（与叠加搜索 actressSearchSiteIds 同一口径：
/// store.visibleSources 里 isVideoSection、非 cloud:、siteVisible
/// 的站；跳过 mjv/whos/chaoliu——chaoliu 即 mjv，已有 mjv 项代表
/// 它；跳过 ZakaJavrate（鉴黄师，用户 2026-11-21 令：女优库里
/// 播不了，站点列表里不留它）；yikm 这类游戏站不在视频区登记里，
/// 进不了选项）。
List<ActressSiteFilter> actressSiteFilterOptions(LocalStore store) {
  final options = <ActressSiteFilter>[
    ActressSiteFilter.all,
    ActressSiteFilter.mjv,
    ActressSiteFilter.whos,
  ];
  final seen = <String>{'all', 'mjv', 'whos', 'chaoliu', 'ZakaJavrate'};
  for (final site in store.visibleSources) {
    if (!site.isVideoSection) continue;
    if (site.id.startsWith('cloud:')) continue;
    if (!store.siteVisible(site.id)) continue;
    if (!seen.add(site.id)) continue;
    options.add(ActressSiteFilter(site.id, site.name));
  }
  return options;
}

/// 左上角统计文案（2026-12-21 用户令）：演员、作品、总视频
/// 三行。总视频取 overview.works——视频库模式是 videos 全表
/// COUNT(*) 的真实作品总数，不受无播放链接作品不显示的列表
/// 过滤影响；普通库同理是 works 全表总数。
String actressLeadingCountLabel(ActressSyncOverview overview) =>
    '演员 ${overview.persons}（有作品 ${overview.personsWithWorks}）\n'
    '作品 ${overview.works}\n'
    '总视频 ${overview.works}';

/// 名单页左上角信息（2026-11-29 版式令）：「演员库/人数 +
/// 地球站点筛选」从名单上方的工具栏行挪进宿主搜索框那一行
/// 的左侧平铺，宿主只负责摆位与样式，数据与动作仍归名单页
/// 本体（经 [ActressListPage.onLeadingChanged] 报上去）。
class ActressLeadingInfo {
  const ActressLeadingInfo({
    required this.countLabel,
    required this.current,
    required this.options,
    required this.onPick,
  });

  /// 「演员库」或「29457 位演员」。
  final String countLabel;

  /// 当前站点筛选（地球菜单的选中项）。
  final ActressSiteFilter current;

  /// 站点筛选可选项。
  final List<ActressSiteFilter> options;

  /// 选中站点筛选（名单页的 _setSiteFilter）。
  final ValueChanged<ActressSiteFilter> onPick;
}

class ActressListPage extends StatefulWidget {
  const ActressListPage({
    super.key,
    required this.repository,
    required this.store,
    this.database,
    this.fallback,
    this.javdbClient,
    this.showTitle = true,
    this.externalSearch,
    this.onLeadingChanged,
    this.onSettingsOpener,
  });

  final AppRepository repository;
  final LocalStore store;

  /// 内嵌进区域/窗口/内层页签时宿主已有“女优库”标题，页内顶栏不再
  /// 重复标题字（只留人数），与 MiniAppHomePage 的做法同口径。
  final bool showTitle;

  /// 宿主已经有一条置顶搜索框时传进来（2026-11-21 用户令：搜索框
  /// 不许叠两个、顶栏不许叠两条）。传了就用宿主的输入框做搜索源，
  /// 本页不再画自己的搜索框，只留人数与右侧动作按钮。
  final TextEditingController? externalSearch;

  /// 左上角信息上报（2026-11-29 版式令）：内嵌时把「演员库/
  /// 人数 + 地球站点筛选」报给宿主、摆进宿主搜索框那一行的
  /// 左侧（见 [ActressLeadingInfo]）；不传时照旧留在本页的
  /// 内嵌工具栏里（独立嵌入且无宿主搜索行的场景）。
  final ValueChanged<ActressLeadingInfo?>? onLeadingChanged;

  /// 设置入口上报（2026-11-29 去重令）：内嵌宿主（女优库
  /// 主页）搜索行已有设置齿轮时，本页把自己的设置弹窗打
  /// 开函数报给宿主、并进宿主那个入口里，本页性别行不再
  /// 另摆齿轮（同屏两个齿轮重复，用户令删）。不传时本页
  /// 照旧自带齿轮（独立模式）。
  final ValueChanged<VoidCallback>? onSettingsOpener;

  /// 测试/预览注入：不传时用 sqflite 真库。
  @visibleForTesting
  final ActressDatabase? database;

  /// 测试/预览注入：JSON 兜底；不传时现建。
  @visibleForTesting
  final ActressJsonFallback? fallback;

  /// 测试注入：JavDB 名单合并客户端；不传时现建真客户端。
  /// 生产里 JavDB 只经这个客户端进名单合并段，不再有独立
  /// 源入口（2026-11-28 用户令）。
  @visibleForTesting
  final JavdbApiClient? javdbClient;

  /// 测试注入：把名单加载超时压短（生产恒为 null，用页面内
  /// 常量首屏 20 秒 / 翻页 15 秒）。凡人基点同名注入口，
  /// 整搬时随页面换代丢失、现补回（loadfix 用例要用）。
  @visibleForTesting
  static Duration? listTimeoutOverride;

  @override
  State<ActressListPage> createState() => _ActressListPageState();
}

/// 列表第一页缓存项（2026-11-24 切换不重载）：第一页人物 + hasMore
/// + 查库时的原始偏移（翻页用）+ 滚动偏移（切换回来恢复位置用）。
class _CachedListPage {
  _CachedListPage(this.persons, this.hasMore, this.rawOffset);

  final List<ActressPerson> persons;
  final bool hasMore;
  final int rawOffset;

  /// 切换前存的滚动偏移；恢复时等网格布局完再跳，越界时钳制。
  double scrollOffset = 0;
}

class _ActressListPageState extends State<ActressListPage> {
  static const _pageSize = 60;

  late final ActressDatabase _db;
  late final ActressJsonFallback _fallback;

  /// JavDB 名单合并客户端：注入优先，没注入现建真客户端。
  late final JavdbApiClient _javdbClient =
      widget.javdbClient ?? JavdbApiClient();

  final _scrollController = ScrollController();
  final _searchController = TextEditingController();
  Timer? _searchDebounce;

  var _persons = <ActressPerson>[];

  /// 女优界面轮播头像卡（2026-12-09 用户令）：头像+女优名+
  /// 作品数，不再摆作品封面（演员库首页作品胶卷不变、照旧
  /// 自动预览）。每小时轮换一批女优（同小时稳定、跨小时换
  /// 批），点卡进女优作品网格（演员详情页）。头像卡无视频
  /// 预览，静态 marquee 滚动。未导入数据库整条隐藏。
  var _stripPersons = <ActressPerson>[];
  String? _stripKey;

  /// 当前页看作品（2026-12-16 用户令：点女优头像不跳转、
  /// 当前页看作品）：点头像/卡不推新路由，把她的作品摆进
  /// 本页与名单 IndexedStack 同页切换（名单保活），返回行/
  /// 系统返回关作品即回原名单、滚动位置不丢。
  /// 三路互斥：本地人物 / JavDB 演员 / MissAV 按名。
  ActressPerson? _inlinePerson;
  JavdbActor? _inlineJavdbActor;
  String? _inlineMissavName;

  bool get _inlineOpen =>
      _inlinePerson != null ||
      _inlineJavdbActor != null ||
      _inlineMissavName != null;

  void _closeInlineWorks() {
    if (!_inlineOpen) return;
    setState(() {
      _inlinePerson = null;
      _inlineJavdbActor = null;
      _inlineMissavName = null;
    });
  }

  var _loading = true;
  var _loadingMore = false;
  var _hasMore = true;

  /// 名单加载失败态（2026-11-26 加载优化）：非空且名单为空时
  /// _buildList 显示「加载失败 + 原因 + 重试钮」。此前 _loadPage
  /// 全程无 try/catch、无超时：名单查询只要抛一次错（最现成的
  /// 触发源是开库后台重建汇总表的写锁），清标志的 setState 永远
  /// 执行不到，名单永久转圈且无声。现在两分支统一包守卫 +
  /// 超时，标志在失败路径必清。
  String? _loadError;

  /// 名单查询超时（照 nvku 文件夹路口径）：首屏 20 秒、翻页 15 秒。
  static const _firstPageTimeout = Duration(seconds: 20);

  Duration get _firstTimeout =>
      ActressListPage.listTimeoutOverride ?? _firstPageTimeout;
  static const _loadMoreTimeout = Duration(seconds: 15);

  Duration get _nextTimeout =>
      ActressListPage.listTimeoutOverride ?? _loadMoreTimeout;

  /// 刷新中（筛选切换时）：旧列表留着当底，只在列表顶露一条细进度条，
  /// 不清列表、不转大圈，滚动位置天然保住。首屏第一次加载仍走
  /// _loading 大转圈（2026-11-24 切换不重载）。
  var _refreshing = false;

  /// 第一页缓存（2026-11-24 切换不重载）：key = 筛选条件全维度，
  /// 值 = 第一页人物 + hasMore + 查库时的原始偏移 + 滚动偏移。
  /// 只缓存第一页（60 条），上限 8 个 key（LRU）。失效：热换库、
  /// 同步/现爬/叠加完成、手动刷新时全清（见 _clearListCaches）。
  final _pageCache = <String, _CachedListPage>{};
  static const _pageCacheMaxKeys = 8;

  var _sex = ActressSexFilter.all;

  /// 厂商筛选键（2026-12-18 用户令厂商筛选，见 ActressMaker）：
  /// 空 = 不筛；与性别筛选 AND（选一本道时素人桶名下有一本
  /// 道作品、名单里就有素人）。
  var _makerKey = '';

  /// 动态女优分类（2026-12-22 爱威奶女优分类动态展示）：
  /// 分类清单从库 actress_class 现读（_dynamicClasses），壳
  /// 不写死；选中的分类名空 = 不筛，一人多分类名单去重
  /// 一张卡（库侧按名字归并）。
  var _className = '';
  var _dynamicClasses = const <ActressClassInfo>[];

  // 名单页分类片行已于 2026-12-02 按用户令整栏摘除：名单
  // 恒为全量、不再有分类筛选维度（分类作品页仍由演员库首
  // 页/详情页直达，不经本页）。

  var _sort = ActressSort.worksDesc;

  var _query = '';
  var _generation = 0;

  /// 顶栏站点筛选：默认全部；选站后列表只留该站有 JSON 兜底条目的
  /// 人（按女优名或本地作品番号对），详情页兜底与现爬也只走该站。
  var _source = ActressSiteFilter.all;

  /// 站点筛选选项快照（只记 id 集合，进页时按活的站源注册表读
  /// 一次；选项本身不缓存，每次打开菜单时现算——
  /// actressSiteFilterOptions 读的就是活的 visibleSources）。
  /// 站源注册表再变时与它比对：有变才动（顶栏只重建、不在每次
  /// store 通知时都白刷一遍）。
  var _siteOptionIds = <String>{};

  /// 站点过滤时的原始偏移（过滤后页内人数会少于 60，翻页必须按
  /// 原始偏移走，不能按过滤后的人数走）。
  var _rawOffset = 0;

  /// 每人本地作品番号集合缓存（站点过滤用，按需取一次）。
  final _siteCodeKeys = <int, Set<String>>{};

  /// 库总览（人数/作品数）：进页与重读后从库里现读，顶栏人数与
  /// 设置弹窗的库信息行都用它。只读展示，不带任何同步状态。
  ActressSyncOverview? _overview;

  /// 没有导入的数据库：内部工作库还没建。2026-11-28 用户
  /// 令改口径：不再整页空挡给导入引导——名单直接出 JavDB
  /// 合并段（本地侧为空、只出 JavDB 侧并标清来源），导入
  /// 引导降为名单上方一条细条（见 _buildNoDbStrip）。
  var _noLibraryDb = false;

  /// JavDB 合并段（2026-11-28 用户令：JavDB 与女优库合并、
  /// 不再单独显示成一个站点）：接在本地名单之后出卡，只收
  /// 本地库没有同名女优的 JavDB 演员（同名合并口径：本地行
  /// 代表她，她的详情页里再做作品层合并）；本地库未导入时
  /// 名单只剩这一段。翻页与本地名单分开记（本地翻完触底改
  /// 走 JavDB 下一页）。
  var _javdbActors = <JavdbActor>[];
  var _javdbPage = 1;
  var _javdbHasMore = true;
  var _javdbLoading = false;
  String? _javdbError;

  /// JavDB 合并加载代次：重置（筛选变/名单重拉）时 +1，在途
  /// 的旧请求回来发现代次对不上就丢弃，不许旧段串进新名单。
  var _javdbToken = 0;

  /// MissAV 合并段（2026-11-30 10:56 用户口径补齐：女优
  /// 名单＝本地库＋JavDB＋MissAV 三家按名合并——此前只有
  /// 本地＋JavDB 两家，MissAV 女优不在名单里）：接在 JavDB
  /// 段之后出卡，只收前面两家都没有同名的人（归一名字去
  /// 重）；点卡落演员库主页按名搜她的作品（MissAV 人物页
  /// 本身即作品列表，按名搜是模块内现成的作品落点）。
  var _missavActors = <RosterPerson>[];
  var _missavPage = 1;
  var _missavHasMore = true;
  var _missavLoading = false;
  String? _missavError;
  var _missavToken = 0;

  /// MissAV 段与 JavDB 段同够格口径（默认浏览态才合并）。
  bool get _missavMergeEligible => _javdbMergeEligible;

  /// JavDB 段只在默认浏览态合并：JavDB 演员接口没有本地这
  /// 些筛选维度（性别只给了女优名单一路、没有演员搜索、
  /// 站点筛选是本地库口径），用户一旦按本地维度筛选，名单
  /// 回到纯本地口径，不拿 JavDB 段冒充筛选结果。男优筛选
  /// 同理不合并（接口名单是女优名单）。
  bool get _javdbMergeEligible =>
      !_siteWorksMode &&
      _source == ActressSiteFilter.all &&
      _query.isEmpty &&
      _sex != ActressSexFilter.male &&
      !_sex.isFemaleCategory &&
      _makerKey.isEmpty &&
      _className.isEmpty;

  /// 兜底加载器是不是本页自己建的：是才按绑定结果改它的本地
  /// 目录；测试注入的实例不动（注入的假目录优先）。
  var _ownsFallback = true;

  /// 手动“重新加载数据库”进行中（防重复点）。
  var _reloadingDb = false;

  /// 2026-11-25 .sql 导入：设置里选 .sql / .sql.gz 文件导回主库。
  /// 进度由设置弹窗的 600ms 轮询取走重画，这里只写字段、不逐批
  /// setState；开始/结束/失败时才 setState。取消只改标志位，
  /// 导入器在批与批之间检查，停在换库之前、原库不动。
  // .sql 导入状态在应用级控制器里（2026-11-25 用户令：离开页面
  // 也能在后台继续导）：本页只转发读，设置弹窗与顶栏横幅都读它；
  // 导完由控制器监听统一清缓存重读 + 弹一次提示。
  final ActressDbTaskController _taskController =
      ActressDbTaskController.instance;
  bool get _sqlImportRunning => _taskController.sqlImportRunning;
  ActressSqlImportProgress? get _sqlImportProgress =>
      _taskController.sqlImportProgress;
  String? get _sqlImportError {
    final result = _taskController.sqlImportResult;
    return (result != null && !result.ok) ? result.error : null;
  }

  ActressSqlImportResult? get _sqlImportResult {
    final result = _taskController.sqlImportResult;
    return (result != null && result.ok) ? result : null;
  }

  /// 已处理过的换库代次：控制器代次涨了 = 有新库顶替成功。
  var _seenSwapGeneration = 0;

  /// 已处理过的数据代次：控制器代次涨了 = 库被改过（表格更新/
  /// 恢复/删除），同样清缓存重读。
  var _seenDataGeneration = 0;

  /// 影视库 db 兜底（内部工作库），本页自己建的时候持有，
  /// 退出时关掉连接。
  FilmLibraryService? _filmDbService;

  /// 只出作品的站源（nvku）：站上只有作品没有人物名册，选了它就切
  /// 到作品网格按站点分类翻页，不再按人物过滤（否则永远是「该站
  /// 暂无匹配人物」）。
  var _siteWorks = <Drama>[];
  var _siteWorksPage = 1;
  var _siteWorksCategory = '';
  var _siteCategories = <CatalogCategory>[];

  bool get _siteWorksMode => _source.siteId == nvkuSourceId;

  @override
  void initState() {
    super.initState();
    _db = widget.database ?? SqfliteActressDatabase.instance;
    // 设置入口去重（2026-11-29）：宿主接管时把本页设置弹
    // 窗的打开函数报上去（宿主齿轮里并作一行），本页性别
    // 行不再另摆齿轮。从宿主打开时弹窗不再重复摆「数据
    // 库管理」行（宿主弹层里已有）。
    widget.onSettingsOpener?.call(
      () => unawaited(_openSettingsSheet(fromHost: true)),
    );
    _ownsFallback = widget.fallback == null;
    _fallback = widget.fallback ?? ActressJsonFallback();
    if (_ownsFallback) {
      // 2026-11-20 18:57 全部使用数据库兜底：兜底先查影视库 db
      // （内部工作库），读不到回退 json/m3u。测试注入的
      // fallback 不接提供方，保持老行为。
      _fallback.filmDb = _filmDbService = FilmLibraryService(database: _db);
    }
    _scrollController.addListener(_onScroll);
    // 上次选的列数（2026-12-03）：宫格 2/3/4 列轮换，记住选择。
    unawaited(_loadGridColumns());
    _searchController.addListener(_onSearchChanged);
    // 后台导入控制器：本页活着时导完立刻清缓存重读 + 弹提示；
    // 本页不在时结果留着，下次进来补弹（见 _consumeImportNotice）。
    _seenSwapGeneration = _taskController.swapGeneration;
    _seenDataGeneration = _taskController.dataGeneration;
    _taskController.addListener(_onTaskControllerChanged);
    // 在线/管理页导入的就绪通知（2026-12-15 立即更新定
    // 根）：这类导入走 ImportJobService、不经上面的任务
    // 控制器抬代次，本页此前只靠宿主页换 key 重建，通知
    // 赶在主连接重读前或宿主不在时就停在超时/空态。直接
    // 订阅来源 revision，库一就绪就静默重读名单。
    ActressDbSource.instance.revision.addListener(_onLibrarySourceChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumeImportNotice();
    });
    // 宿主搜索框（内嵌进女优库区域时）：同一个输入框驱动本页搜索，
    // 本页不再画第二个搜索框。
    widget.externalSearch?.addListener(_onSearchChanged);
    final initialSearch = widget.externalSearch?.text.trim() ?? '';
    if (initialSearch.isNotEmpty) _query = initialSearch;
    // 站点筛选选项进页时按活的站源注册表读一次（不是启动快照）；
    // 之后站源注册表再变（新站导入/站点摘掉/隐藏）走监听重建。
    _siteOptionIds = _siteFilterOptions().map((o) => o.siteId).toSet();
    widget.store.addListener(_onStoreChanged);
    _bootstrap();
  }

  @override
  void dispose() {
    // 左上角信息随页面销毁撤下（宿主侧有 mounted 守卫）。
    widget.onLeadingChanged?.call(null);
    unawaited(_filmDbService?.close());
    _taskController.removeListener(_onTaskControllerChanged);
    ActressDbSource.instance.revision.removeListener(_onLibrarySourceChanged);
    widget.store.removeListener(_onStoreChanged);
    _scrollController.dispose();
    widget.externalSearch?.removeListener(_onSearchChanged);
    _searchController.dispose();
    _searchDebounce?.cancel();
    super.dispose();
  }

  /// 上次报给宿主的左上角信息签名（人数/当前筛选/选项数），
  /// 没变就不重报，免得宿主跟着每帧重建。
  var _leadingSignature = '';

  /// 把「演员库/人数 + 地球站点筛选」报给宿主摆进搜索行
  /// （2026-11-29 版式令）：build 里调，签名变了才真报，
  /// 上报动作推到帧后执行（不在 build 里直接动宿主状态）。
  void _reportLeading() {
    final callback = widget.onLeadingChanged;
    if (callback == null) return;
    final options = _siteFilterOptions();
    final signature =
        '${_overview?.persons}|${_overview?.personsWithWorks}|${_overview?.works}|${_source.siteId}|${options.length}';
    if (signature == _leadingSignature) return;
    _leadingSignature = signature;
    final info = ActressLeadingInfo(
      // 导入后明示（2026-12-13 用户令）：演员总数 + 作品
      // 总数，不只报有作品人数（合库后 34019 演员/810299
      // 作品，有作品人数会显得像没换库）。
      countLabel: _overview == null
          ? '演员库'
          : actressLeadingCountLabel(_overview!),
      current: _source,
      options: options,
      onPick: _setSiteFilter,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) callback(info);
    });
  }

  Future<void> _bootstrap() async {
    final generation = ++_generation;
    // 2026-11-20 MYTV 绑定：先解析绑定，再读库。绑定里建
    // MYTV/db 与 MYTV/m3u、迁移老数据（开库前做）；没权限/外部存储
    // 不可用时降级回 documents，下面流程不变，女优库照常能用。
    // 测试环境没有平台通道，解析内部全包 try/catch，拿不到就降级，
    // 不抛错。绑定只定 json/m3u 目录（2026-11-25：内部工作库落点
    // 不再由绑定定，见 actress_working_db.dart）。
    final bind = await ActressMytvBind.instance.ensureBound();
    if (!mounted || generation != _generation) return;
    if (bind.needsPermission) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || generation != _generation) return;
        unawaited(
          AllFilesAccessPromptCoordinator.instance.maybeShow(
            context,
            scene: AllFilesAccessPromptScene.mytvBind,
          ),
        );
      });
    }
    if (_ownsFallback) {
      _fallback.bindLocalDirs(
        jsonDir: bind.jsonDir,
        userM3uDir: bind.bound ? bind.m3uDir : null,
      );
    }
    // 2026-11-25 只留 .sql 导入：内部工作库还没建时开库报
    // “还没有导入数据库”。2026-11-28 用户令改口径：接住后
    // 不再停在整页空态——名单直接拉 JavDB 合并段（本地侧为
    // 空），导入引导降为名单上方细条；其它开库错误弹一次
    // 提示，同样不崩。
    final reload = await _db.reloadIfChanged();
    if (!mounted || generation != _generation) return;
    if (reload.error != null) {
      final noDb = reload.error!.startsWith('还没有导入数据库');
      setState(() {
        _noLibraryDb = noDb;
        // 未导入时名单要等 JavDB 第一段回来，继续转圈（拉回
        // 来/拉失败由 _loadJavdbActors 收尾清掉）。
        _loading = noDb;
      });
      if (!noDb) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(actressReloadErrorText(reload.error!))),
        );
        return;
      }
      _syncJavdbMerge();
      return;
    }
    // 兜底后台读、不堵首屏：列表站点过滤要用它，但不能在首屏等它。
    unawaited(_fallback.load());
    // 2026-11-26 加载优化：总览与名单并行——原来串行等三条 COUNT
    // （含 COUNT(DISTINCT cate_id) 扫 60.9 万行）跑完才查名单，
    // 首屏白等一轮。总览只管头顶人数，带守卫自己读（见
    // _loadOverviewGuarded），读不到不堵名单。
    unawaited(_loadOverviewGuarded());
    // 名单进程级缓存（2026-11-26 加载优化）：State 被宿主切区
    // 销毁后重建时，先查缓存 key（库实例 + 换库/数据代次 +
    // 筛选，见 _personsCacheStamp），命中直接上屏、免查库。此前名单第一页只活
    // 在 State 里，切区回来全量重查、还要再等一轮总览。
    if (!mounted || generation != _generation) return;
    // 落盘名单缓存先读进内存（2026-11-30 列表缓存令）：
    // 冷启后第一次进名单页，进程级缓存是空的，落盘份在
    // 这里接上——命中就不查库、不重拉合并。
    // 落盘缓存读带超时（12.90）：磁盘/通道慢时不堵名单首
    // 屏，超时直接查库（缓存晚到只惠及下次进页）。
    try {
      await NvkuEntryCache.ensureDiskLoaded().timeout(
        const Duration(milliseconds: 600),
      );
    } catch (_) {
      // 超时/读失败都继续查库，不整页转圈干等。
    }
    if (!mounted || generation != _generation) return;
    if (_restorePersonsFromEntryCache()) return;
    // 2026-11-22 用户令最终口径：库缺失/空库不再自动生成（不灌
    // 内置 json 种子、不走互联网同步），空态如实提示导入 .sql
    // 数据库。
    // _loadPage(reset) 会推进代次，这里只判 mounted，不再比代次。
    await _loadPage(reset: true);
    if (!mounted) return;
    // 不自动爬取（2026-11-20 用户令）：打开只读本地，不自动起爬、
    // 不后台自动续爬、不自动生成；只等用户手动点刷新/重试/同步。
  }

  /// 总览（头顶人数）带守卫地读（2026-11-26 加载优化）：包
  /// try/catch + 首屏超时。原来 _bootstrap 里裸 await：总览抛错
  /// 会把整个 bootstrap 打断（名单跟着不加载），慢查会把名单
  /// 串行堵在后面。现在总览只管头顶计数，读不到就留空，名单
  /// 照常；名单自己失败有自己的失败态（_loadError）。
  Future<void> _loadOverviewGuarded() async {
    try {
      final overview = await _db.overview().timeout(_firstTimeout);
      if (!mounted) return;
      setState(() => _overview = overview);
    } catch (_) {
      // 总览读不到：头顶人数留空，不堵名单、不弹错。
    }
    // 动态分类芯片与总览同节律现读：库里有什么分类摆什么，
    // 读不到/旧库没表就不摆动态芯片，不堵名单。
    try {
      final classes = await _db.actressClasses().timeout(_firstTimeout);
      if (!mounted) return;
      setState(() {
        _dynamicClasses = actressDynamicClassChips(classes);
        // 男优/国产女优置顶芯片在分类清单读到前点下时走的
        // 是性别筛选（瘦身库无 sex 列、男优回空）；清单到
        // 了且库里有该分类，迁到分类筛选，名单自动重拉。
        final pinned = switch (_sex) {
          ActressSexFilter.male => '男优',
          ActressSexFilter.domesticFemale => '国产女优',
          _ => '',
        };
        if (pinned.isNotEmpty &&
            _dynamicClasses.any((cls) => cls.name == pinned)) {
          _sex = ActressSexFilter.all;
          _className = pinned;
          _reloadAfterFilterChange();
        }
      });
    } catch (_) {}
  }

  /// 名单进程级缓存的 key 前缀：库实例身份 + 换库/数据代次
  /// + 来源 revision。代次任一变了 key 就不同，旧名单串不
  /// 到新库——.sql 导入/表格更新经任务控制器抬代次，在线
  /// 自动加载/管理页统一导入/合并文件经 ImportJobService
  /// 换库、不抬控制器代次，靠来源 revision 区分（2026-12-15
  /// 立即更新定根：此前 stamp 不含 revision，宿主页换 key
  /// 重建名单页也会命中旧名单缓存，加载完不更新）；实例
  /// 身份让测试注入的内存库彼此隔离（生产是单例，身份恒定）。
  /// 不把库文件指纹放进 key：解析文件路径要走平台通道，不许它
  /// 堵名单首屏；带 -wal 分量的文件指纹在连接侧
  /// （SqfliteActressDatabase.reloadIfChanged）守着，管的是连接
  /// 新旧，与这里的名单缓存是两回事。
  String get _personsCacheStamp =>
      '${identityHashCode(_db)}'
      '|${_taskController.swapGeneration}'
      '|${_taskController.dataGeneration}'
      '|${ActressDbSource.instance.revision.value}';

  String _entryPersonsKey() => '$_personsCacheStamp|${_pageCacheKey()}';

  /// 切区回来/State 重建时先查进程级名单缓存：命中直接上屏
  /// （人物 + hasMore + 翻页偏移 + 滚动偏移），返回 true 表示已
  /// 恢复、不用再查库。只用于主模式（站源模式不走名单缓存）。
  bool _restorePersonsFromEntryCache() {
    if (_siteWorksMode) return false;
    final entry = NvkuEntryCache.personsFirstPage(_entryPersonsKey());
    // 落盘的空第一页不恢复（旧版存下的空名单毒缓存，见
    // _storePageCache）：当未命中走查库，查到人自然覆盖。
    if (entry == null || entry.persons.isEmpty) return false;
    final generation = ++_generation;
    setState(() {
      _persons = entry.persons;
      _hasMore = entry.hasMore;
      _rawOffset = entry.rawOffset;
      _loading = false;
      _refreshing = false;
      _loadingMore = false;
      _loadError = null;
    });
    // 实例级第一页缓存也补一份：页内切筛选再切回来走快路。
    _pageCache[_pageCacheKey()] = _CachedListPage(
      entry.persons,
      entry.hasMore,
      entry.rawOffset,
    )..scrollOffset = entry.scrollOffset;
    // 恢复滚动偏移：等网格布局完再跳（post-frame），偏移越界时钳制。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation) return;
      if (!_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      final target = entry.scrollOffset.clamp(0.0, max).toDouble();
      if (target > 0) _scrollController.jumpTo(target);
    });
    // 本地名单走缓存恢复也要同步 JavDB 合并段（不查库不等于
    // 不合并，JavDB 段是独立一路）。
    _syncJavdbMerge();
    return true;
  }

  /// 加载失败原因的短文案（失败态与 SnackBar 用）：超时说清是
  /// 超时，其余取错误第一行截断，不把整段堆栈糊到界面上。
  static String _shortLoadError(Object error) {
    if (error is TimeoutException) return '加载超时，请重试';
    var first = error.toString().split('\n').first.trim();
    // StateError 原文带英文类名前缀（Bad state: …），上屏
    // 只留中文结论（2027-01-02 用户截图直出 Bad state）。
    if (first.startsWith('Bad state: ')) {
      first = first.substring('Bad state: '.length).trim();
    }
    return first.length > 80 ? '${first.substring(0, 80)}…' : first;
  }

  /// 手动重读内部工作库（2026-11-25 只留 .sql 导入）：只给
  /// _startSqlImport 内部调用，导完刷新列表；不再对外提供“热换库”
  /// 入口（设置里的重新加载按钮与绑定行已删）。重读失败留旧库并
  /// 报原因，不崩、不丢数据；还没导入过库时报“还没有导入数据库”。
  Future<void> _manualReloadDb({bool quiet = false}) async {
    if (_reloadingDb) return;
    _reloadingDb = true;
    try {
      final result = await _db.reloadIfChanged(force: true);
      if (!mounted) return;
      if (result.error != null) {
        final noDb = result.error!.startsWith('还没有导入数据库');
        setState(() {
          _noLibraryDb = noDb;
        });
        if (!quiet) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(actressReloadErrorText(result.error!))),
          );
        }
        // 库被删掉/回到未导入：名单切回 JavDB 合并段（本地侧
        // 为空），与进页未导入同一口径。
        if (noDb) _syncJavdbMerge();
        return;
      }
      // 重读成功：之前没库、现在导进来了，空态也清掉。库文件可能
      // 换了，旧缓存作废（下面 _refreshAfterSync 也会清）。
      _clearListCaches();
      setState(() {
        _noLibraryDb = false;
      });
      await _refreshAfterSync();
      if (!mounted || quiet) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result.reloaded ? '已重新加载数据库' : '数据库没有变化')),
      );
    } finally {
      _reloadingDb = false;
    }
  }

  /// .sql 导入（2026-11-25 用户令）：设置里选 .sql / .sql.gz 文件，
  /// 导进临时库、校验四项（作品/人数/播放地址/封面/头像）通过后才
  /// 换掉内部工作库（先备份 .bak）。导完清缓存、重读列表。
  /// 失败/取消：原库不动，只报原因；换过库连接才重读恢复连接。
  /// 不再要求先绑定 MYTV：导入直接落到内部工作库。
  Future<void> _startSqlImport() async {
    if (_sqlImportRunning) return;
    // 【导入加固批 2026-12-01】选文件改走 SAF 原生流：原
    // file_selector 的 openFile 在安卓上选文件时就把整份文
    // 件读进内存再过通道，GB 级 .sql/.db 点选即爆（同仓管
    // 理页同批已改）。改走 ActressStoragePlugin 的 pickFile
    // 拿授权 → copyDocument 原生分块拷进收件文件 → 临时授
    // 权当场释放。不按扩展名先筛（安卓上会变成 MIME 过
    // 滤、.sql 没有公认 MIME 会被藏掉），放行全部文件，选
    // 完在下面按扩展名验、选错有明确提示。后续识别/导入
    // 流程不动。
    final access = ActressStorageAccess.instance;
    final pickedMap = await access.pickFile();
    final pickedUri = pickedMap?['uri']?.toString() ?? '';
    if (pickedUri.isEmpty) return; // 用户取消/选择器打不开。
    final pickedName = pickedMap?['name']?.toString() ?? '';
    // 拷贝→认库→导入全程保活（2026-12-21 用户令：导入时
    // 切后台/切界面会失败）：拷贝段此前无原生承载，认库与
    // 导入段已由任务控制器持有计数，本页再持一份把三段连
    // 成不归零的整体，段间服务不停、后台不被系统拒绝重启。
    final keepAlive = ImportKeepAlive.shared;
    unawaited(keepAlive.acquire('正在读取所选数据库文件：$pickedName'));
    var keepAliveOk = false;
    try {
      keepAliveOk = await _runPickedSqlImport(access, pickedUri, pickedName);
    } finally {
      unawaited(
        keepAlive.release(
          success: keepAliveOk,
          text: keepAliveOk ? '数据库导入完成' : '数据库导入失败',
        ),
      );
    }
  }

  /// 选文件后的拷贝→认库→导入本体：与页面生命周期解绑，
  /// 切走页面照跑；提示类 SnackBar 仍只在页面活着时弹。
  /// 回 true＝导入成功。
  Future<bool> _runPickedSqlImport(
    ActressStorageAccess access,
    String pickedUri,
    String pickedName,
  ) async {
    final String pickedPath;
    try {
      final inbox = await ActressDbImportService().inboxFileFor(
        pickedName.isEmpty ? 'picked_file' : pickedName,
      );
      await access.copyDocument(pickedUri, inbox.path);
      pickedPath = inbox.path;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('没能读取所选文件：请确认文件就在本机、手机空间够用，再选一次')),
        );
        if (isAllFilesAccessDeniedError(e)) {
          await AllFilesAccessPromptCoordinator.instance.maybeShow(
            context,
            scene: AllFilesAccessPromptScene.databaseImport,
          );
        }
      }
      return false;
    } finally {
      await ActressMytvBind.instance.releaseTemporaryGrants();
    }
    final lower = pickedPath.toLowerCase();
    if (!lower.endsWith('.sql') &&
        !lower.endsWith('.sql.gz') &&
        !lower.endsWith('.db') &&
        !lower.endsWith('.db.gz')) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('只认 .sql、.sql.gz、.db 或 .db.gz 文件')),
        );
      }
      return false;
    }
    // 按内容识别分路（与数据库管理页统一入口同口径，2026-11-29
    // 安卓版本适配批）：女优库 .sql 走回放路、.db/.db.gz 二进制
    // 本体走直导路；磁力/站点库要走各自的合并/验签流程，本页
    // 不代办，指去管理页统一入口；识别本身炸了（文件损坏）翻
    // 成中文报出来，不露英文原文。
    final ActressDbFileKind kind;
    try {
      kind = await _taskController.detectDbFileKind(pickedPath);
    } catch (e) {
      if (mounted) {
        final friendly = ActressDbTaskController.friendlySqlImportError('$e');
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(friendly)));
        if (isAllFilesAccessDeniedText(friendly)) {
          await AllFilesAccessPromptCoordinator.instance.maybeShow(
            context,
            scene: AllFilesAccessPromptScene.databaseImport,
          );
        }
      }
      return false;
    }
    final dbPath = await actressWorkingDbPath();
    switch (kind) {
      case ActressDbFileKind.actress:
        // 交给应用级控制器跑：离开本页、关掉设置弹窗，导入都在
        // 后台继续；导完由 _onTaskControllerChanged 统一清缓存
        // 重读并弹一次提示，这里只管选文件。
        final result = await _taskController.startSqlImport(
          sqlPath: pickedPath,
          dbPath: dbPath,
          closeDatabase: _db.close,
        );
        return result?.ok ?? false;
      case ActressDbFileKind.actressDb:
        final result = await _taskController.startDirectDbImport(
          sourcePath: pickedPath,
          dbPath: dbPath,
          closeDatabase: _db.close,
        );
        return result?.ok ?? false;
      case ActressDbFileKind.magnet:
      case ActressDbFileKind.station:
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('这份是磁力分类库或站点库，请到「数据库管理」页用统一导入口导入')),
          );
        }
        return false;
      case ActressDbFileKind.unknown:
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('认不出这份文件：不是女优库的 .sql / .db 文件，没有导入')),
          );
        }
        return false;
    }
  }

  void _cancelSqlImport() => _taskController.cancelSqlImport();

  /// 打开数据库管理页（设置区与空态共用入口）。
  Future<void> _openDbManagePage() async {
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ActressDbManagePage(
          onLibraryChanged: _manualReloadDb,
          repository: widget.repository,
          store: widget.store,
        ),
      ),
    );
  }

  /// 后台任务状态变了（进度/导完）：重画本页；换库代次或数据代次
  /// 涨了说明库被换掉/改过（导入、表格更新、管理页恢复/删除），
  /// 清缓存重读——导完不重启、不手动重进就看到新数据（自动刷新）。
  void _onTaskControllerChanged() {
    if (!mounted) return;
    setState(() {});
    final swapped = _taskController.swapGeneration != _seenSwapGeneration;
    final mutated = _taskController.dataGeneration != _seenDataGeneration;
    if (swapped || mutated) {
      _seenSwapGeneration = _taskController.swapGeneration;
      _seenDataGeneration = _taskController.dataGeneration;
      _clearListCaches();
      NvkuEntryCache.clear();
      unawaited(_manualReloadDb());
    }
    _consumeImportNotice();
  }

  /// 来源库就绪通知（在线自动加载/管理页导入/合并文件导
  /// 完，ImportJobService 最终通知）：清缓存静默重读名单，
  /// 加载完立即显示，不停在首查超时/空态等小退重进
  /// （2026-12-15 用户报）。重读进行中又来通知时
  /// _manualReloadDb 自带单飞守卫，那一轮读的已是新库。
  void _onLibrarySourceChanged() {
    if (!mounted) return;
    _clearListCaches();
    NvkuEntryCache.clear();
    unawaited(_manualReloadDb(quiet: true));
  }

  /// 导入完成提示只弹一次：活着的页面导完立刻弹；导入期间页面
  /// 不在的，下次进来补弹。失败且动过库连接的先重读恢复连接。
  void _consumeImportNotice() {
    if (!mounted) return;
    final notice = _taskController.consumeImportNotice();
    if (notice == null) return;
    if (!notice.ok && notice.needsReload) {
      unawaited(_manualReloadDb());
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          notice.ok
              ? '已导入：${notice.videos} 部作品 · ${notice.actresses} 人'
                    ' · 封面 ${notice.covers} · 头像 ${notice.avatars}'
              : '导入失败：${notice.error ?? '未知原因'}',
        ),
      ),
    );
    if (!notice.ok && isAllFilesAccessDeniedText(notice.error)) {
      unawaited(
        AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.databaseImport,
        ),
      );
    }
  }

  /// 库内容被外部变更后（导入换库、表格更新、管理页删/恢复）
  /// 的统一重读：旧缓存作废，先清再重读总览与列表。
  Future<void> _refreshAfterSync() async {
    _clearListCaches();
    // 名单缓存 key 前缀含换库/数据代次（见 _personsCacheStamp），
    // 代次刚被任务控制器抬过，新名单自然挂新 key，不用重算。
    // 总览走带守卫的读法（抛错/超时不打断重读）。
    await _loadOverviewGuarded();
    await _loadPage(reset: true);
    if (!mounted) return;
  }

  void _onScroll() {
    // 2026-11-24：刷新中也不触底加载（_refreshing 时 _loading 为假，
    // 不加这道会在切换时误起翻页，代次守卫把它丢掉后 _loadingMore
    // 还可能卡住）。
    // 2026-11-28：本地名单翻完后，触底改走 JavDB 合并段的下
    // 一页（合并段够格且还有下一页时）。
    if (_loadingMore || _loading || _refreshing || _javdbLoading) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 400) {
      if (_hasMore) {
        unawaited(_loadPage());
      } else if (_javdbMergeEligible && _javdbHasMore) {
        unawaited(_loadJavdbActors(reset: false));
      } else if (_missavMergeEligible && _missavHasMore) {
        unawaited(_loadMissavActors(reset: false));
      }
    }
  }

  /// 当前生效的搜索输入框：宿主给了就用宿主的（只有一条搜索框，
  /// 不会出现两个输入框各搜各的）。
  TextEditingController get _activeSearchController =>
      widget.externalSearch ?? _searchController;

  void _onSearchChanged() {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      final query = _activeSearchController.text.trim();
      if (query == _query) return;
      _saveScrollOffsetForCache();
      setState(() => _query = query);
      _reloadAfterFilterChange();
    });
  }

  /// 站源注册表变了（新站导入/站点摘掉/隐藏/显隐切换）：
  /// 选项集合没变就不动（store 的其他通知不触发重建）；选项
  /// 变了才重建顶栏——当前选中的站已不在选项里时回“全部”并
  /// 重读列表（否则列表会一直按一个已不存在的站过滤，只显示
  /// “该站暂无匹配人物”）；新站进来时菜单下次打开即有它
  /// （itemBuilder 每次打开都现算，不用等重建）。
  void _onStoreChanged() {
    if (!mounted) return;
    final options = _siteFilterOptions();
    final ids = options.map((o) => o.siteId).toSet();
    if (ids.length == _siteOptionIds.length &&
        ids.containsAll(_siteOptionIds)) {
      return;
    }
    _siteOptionIds = ids;
    if (_source != ActressSiteFilter.all && !ids.contains(_source.siteId)) {
      setState(() => _source = ActressSiteFilter.all);
      unawaited(_loadPage(reset: true));
      return;
    }
    setState(() {});
  }

  /// 站点筛选下拉选项：全部 + mjv + whos + 片库全部可见视频站
  /// （与叠加搜索 actressSearchSiteIds 同一口径：store.visibleSources
  /// 里 isVideoSection、非 cloud:、siteVisible 的站；跳过 mjv/whos/
  /// chaoliu——chaoliu 即 mjv，已有 mjv 项代表它；yikm 这类游戏站
  /// 不在视频区登记里，进不了选项）。
  List<ActressSiteFilter> _siteFilterOptions() =>
      actressSiteFilterOptions(widget.store);

  /// 切换站点筛选：只重读列表与分类。2026-11-23 用户令：女优库不要
  /// 全自动同步检查——切站不再自动现爬，想爬去设置页“任意站点爬取”
  /// 粘地址手动爬（2026-11-24 选站现爬已删）。
  void _setSiteFilter(ActressSiteFilter source) {
    if (source == _source) return;
    _saveScrollOffsetForCache();
    setState(() {
      _source = source;
      _siteWorks = [];
      _siteWorksPage = 1;
      _siteWorksCategory = '';
    });
    if (source.siteId == nvkuSourceId) {
      unawaited(_loadSiteCategories(source.siteId));
    }
    _reloadAfterFilterChange();
  }

  /// 站点自己的分类（nvku：最新/有码/无码/4K/其它，条数在名字里）。
  Future<void> _loadSiteCategories(String sourceId) async {
    try {
      final rows = await widget.repository.categories(sourceId);
      if (!mounted || _source.siteId != sourceId) return;
      setState(() {
        _siteCategories = rows;
        if (_siteWorksCategory.isEmpty && rows.isNotEmpty) {
          _siteWorksCategory = rows.first.id;
        }
      });
      if (_siteWorks.isEmpty) unawaited(_loadPage(reset: true));
    } catch (_) {
      // 站点暂时连不上：不阻塞页面，作品列表自己会走兜底/提示。
    }
  }

  /// 只出作品的站点分页：走站点蜘蛛的分类目录（封面/番号/播放地址
  /// 都是站点给的），失败时退到本地库兜底，不留白屏。
  Future<void> _loadSiteWorks({bool reset = false}) async {
    if (reset) {
      final generation = ++_generation;
      // 2026-11-24 切换不重载：同主列表，旧作品留着当底、只置细进度条。
      final keepOld = _siteWorks.isNotEmpty;
      setState(() {
        if (keepOld) {
          _refreshing = true;
        } else {
          _loading = true;
        }
        _loadingMore = false;
        _hasMore = true;
        _loadError = null;
      });
      // 2026-11-26 加载优化：与主名单同一套守卫（try/catch + 超时
      // + 失败必清标志），不再裸 await 站点目录——站点抛错时原来
      // 同样会把 _loading 卡死成永久转圈。
      try {
        final page = await widget.repository
            .catalog(
              nvkuSourceId,
              page: 1,
              query: _query,
              category: _siteWorksCategory,
            )
            .timeout(_firstTimeout);
        if (!mounted || generation != _generation) return;
        setState(() {
          _siteWorks = page.items;
          _siteWorksPage = 2;
          _hasMore = page.hasMore;
          _loading = false;
          _refreshing = false;
        });
      } catch (e) {
        if (!mounted || generation != _generation) return;
        setState(() {
          _loading = false;
          _refreshing = false;
          if (_siteWorks.isEmpty) _loadError = _shortLoadError(e);
        });
        if (_siteWorks.isNotEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('作品刷新失败：${_shortLoadError(e)}')),
          );
        }
      }
      return;
    }
    if (_loadingMore || !_hasMore) return;
    final generation = _generation;
    setState(() => _loadingMore = true);
    try {
      final page = await widget.repository
          .catalog(
            nvkuSourceId,
            page: _siteWorksPage,
            query: _query,
            category: _siteWorksCategory,
          )
          .timeout(_nextTimeout);
      if (!mounted || generation != _generation) return;
      setState(() {
        _siteWorks = [..._siteWorks, ...page.items];
        _siteWorksPage += 1;
        _hasMore = page.hasMore;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() => _loadingMore = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载更多失败：${_shortLoadError(e)}')));
    }
  }

  void _setSiteWorksCategory(String id) {
    if (_siteWorksCategory == id) return;
    setState(() => _siteWorksCategory = id);
    unawaited(_loadPage(reset: true));
  }

  /// 站点作品点卡（2026-11-29 统一详情页令）：与演员库首
  /// 页网格同一口径——能提出番号的改走作品形态详情
  /// （[openActressWorkDrama]），不再取站源详情直进播放
  /// 器（旧版站点形态）；提不出番号的照旧走站源形态。
  Future<void> _playSiteWork(Drama drama) async {
    final opened = await openActressWorkDrama(
      context,
      drama: drama,
      database: _db,
      repository: widget.repository,
      store: widget.store,
    );
    if (opened || !mounted) return;
    try {
      final detail = await widget.repository.detail(drama);
      if (!mounted) return;
      if (detail.episodes.isEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('这条没有可播地址')));
        return;
      }
      await pushPlayer<void>(
        context,
        detail: detail,
        initialIndex: 0,
        repository: widget.repository,
        store: widget.store,
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这条暂时取不到播放地址')));
    }
    if (mounted) setState(() {});
  }

  GenericDbWork _siteWorkCard(Drama drama) => GenericDbWork(
    id: drama.id,
    title: drama.title,
    coverUrl: drama.cover,
    playUrl: 'nvku://${drama.id}',
    code: drama.tags.isNotEmpty ? drama.tags.first : '',
    actress: '',
    date: drama.onlineDate,
  );

  Future<Set<String>> _codeKeysFor(ActressPerson person) async {
    final cached = _siteCodeKeys[person.localId];
    if (cached != null) return cached;
    final works = await _db.worksForPerson(
      person.localId,
      offset: 0,
      limit: 500,
    );
    final keys = {
      for (final work in works)
        if (work.codeKey.isNotEmpty) work.codeKey,
    };
    _siteCodeKeys[person.localId] = keys;
    return keys;
  }

  /// 站点过滤：只留该站有 JSON 兜底条目的人（按女优名或本地作品番号对）。
  /// 全部时不过滤。过滤后页内人数可能少于 60，翻页偏移另用 _rawOffset。
  Future<List<ActressPerson>> _applySiteFilter(
    List<ActressPerson> persons,
  ) async {
    if (_source == ActressSiteFilter.all) return persons;
    if (!_fallback.loaded) await _fallback.load();
    final kept = <ActressPerson>[];
    for (final person in persons) {
      final codeKeys = await _codeKeysFor(person);
      if (await _fallback.hasSiteEntriesForPersonAsync(
        names: [person.displayName, ...person.aliases],
        codeKeys: codeKeys,
        site: _source.siteId,
      )) {
        kept.add(person);
      }
    }
    return kept;
  }

  Future<void> _loadPage({bool reset = false}) async {
    // 只有作品的站源（nvku）：作品网格 + 站点分类翻页。
    if (_siteWorksMode) {
      await _loadSiteWorks(reset: reset);
      return;
    }
    // 本地库未导入：没有本地名单可查，名单整段走 JavDB 合
    // 并段（reset 重拉第一段、翻页续下一段）。
    if (_noLibraryDb) {
      if (reset) {
        _syncJavdbMerge();
        _syncMissavMerge();
      } else {
        await _loadJavdbActors(reset: false);
      }
      return;
    }
    if (reset) {
      final generation = ++_generation;
      // 2026-11-24 切换不重载：列表非空时是筛选切换，旧列表留着当底，
      // 只置细进度条（_refreshing），不清列表、不转大圈，滚动位置
      // 天然保住；首屏第一次加载（列表空）才走大转圈。_hasMore 在
      // 结果回来后再按新结果置；_loadingMore 一并清掉（重置使在途
      // 的翻页失效，不清会卡住触底加载）。
      final keepOld = _persons.isNotEmpty;
      setState(() {
        if (keepOld) {
          _refreshing = true;
        } else {
          _loading = true;
        }
        _loadingMore = false;
        _hasMore = true;
        _loadError = null;
      });
      _rawOffset = 0;
      // 2026-11-26 加载优化：名单查询包 try/catch + 首屏超时。
      // 此前裸 await：抛一次错，清标志的 setState 永远执行不到，
      // 名单永久转圈且无声（修仙版已实报同构故障）。现在失败必
      // 清标志：名单为空进整页失败态（原因 + 重试钮），有旧名单
      // 时旧数据留着、只弹一句。
      try {
        // 名单恒全量：不传分类集合（listPersons 默认空集合
        // 即不按分类筛，2026-12-02 分类片行摘除后口径）。
        final raw = await _db
            .listPersons(
              sex: _sex,
              sort: _sort,
              query: _query,
              offset: 0,
              limit: _pageSize,
              maker: _makerKey,
              className: _className,
            )
            .timeout(_firstTimeout);
        _rawOffset = raw.length;
        final persons = mergeActressPersonsByName(await _applySiteFilter(raw));
        if (!mounted || generation != _generation) return;
        setState(() {
          _persons = persons;
          _hasMore = raw.length >= _pageSize;
          _loading = false;
          _refreshing = false;
        });
        _storePageCache(persons, raw.length >= _pageSize, _rawOffset);
        // 本地名单到位后同步 JavDB 合并段（够格重拉第一段、
        // 不够格清段），两段在同一张名单里接续出卡。
        _syncJavdbMerge();
        _syncMissavMerge();
      } catch (e) {
        if (!mounted || generation != _generation) return;
        setState(() {
          _loading = false;
          _refreshing = false;
          if (_persons.isEmpty) _loadError = _shortLoadError(e);
        });
        if (_persons.isNotEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('名单刷新失败：${_shortLoadError(e)}')),
          );
        }
      }
      return;
    }
    if (_loadingMore || !_hasMore) return;
    final generation = _generation;
    setState(() => _loadingMore = true);
    try {
      final raw = await _db
          .listPersons(
            sex: _sex,
            sort: _sort,
            query: _query,
            offset: _rawOffset,
            limit: _pageSize,
            maker: _makerKey,
            className: _className,
          )
          .timeout(_nextTimeout);
      _rawOffset += raw.length;
      final persons = await _applySiteFilter(raw);
      if (!mounted || generation != _generation) return;
      setState(() {
        _persons = mergeActressPersonsByName([..._persons, ...persons]);
        _hasMore = raw.length >= _pageSize;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() => _loadingMore = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载更多失败：${_shortLoadError(e)}')));
    }
  }

  /// 名单重置后同步 MissAV 合并段（与 JavDB 段同节律）。
  void _syncMissavMerge() {
    if (_missavMergeEligible) {
      unawaited(_loadMissavActors(reset: true));
    } else {
      _missavToken++;
      _missavActors = const [];
      _missavPage = 1;
      _missavHasMore = true;
      _missavLoading = false;
      _missavError = null;
      if (_noLibraryDb) _loading = false;
    }
  }

  /// MissAV 合并段加载：走 MissAV 名册源（站内女优一览分
  /// 页）。去重三道：本地已出卡名单、JavDB 段、本段已出卡
  /// ——都按归一名字比（10:56 口径：三家按名合并）。失败
  /// 只记 _missavError 停翻页，本地/JavDB 名单照常。
  Future<void> _loadMissavActors({required bool reset}) async {
    if (reset) {
      _missavToken++;
      _missavPage = 1;
      _missavHasMore = true;
      _missavError = null;
    } else if (_missavLoading || !_missavHasMore) {
      return;
    }
    final token = _missavToken;
    final page = _missavPage;
    _missavLoading = true;
    try {
      final result = await MissavRosterSource().fetchRosterPage(
        page,
        fetch: actressDefaultFetch(ContentHttp()),
      );
      if (!mounted || token != _missavToken) return;
      final seen = <String>{
        for (final person in _persons)
          normalizeActressJsonName(person.displayName),
        for (final actor in _javdbActors) normalizeActressJsonName(actor.name),
        for (final actor in _missavActors) normalizeActressJsonName(actor.name),
      };
      final fresh = <RosterPerson>[];
      for (final person in result.persons) {
        if (person.name.trim().isEmpty) continue;
        if (!seen.add(normalizeActressJsonName(person.name))) continue;
        fresh.add(person);
      }
      setState(() {
        _missavActors = reset ? fresh : [..._missavActors, ...fresh];
        _missavHasMore = result.hasMore;
        _missavPage = page + 1;
        _missavLoading = false;
        if (_noLibraryDb) _loading = false;
      });
    } catch (_) {
      if (!mounted || token != _missavToken) return;
      setState(() {
        _missavLoading = false;
        _missavHasMore = false;
        _missavError = 'MissAV 暂时连不上，请检查网络后重试';
        if (_noLibraryDb) _loading = false;
      });
    }
  }

  /// 点 MissAV 合并段的卡：当前页按名看她的作品（本地有
  /// 人内嵌详情、没人内嵌演员库按名搜作品），不跳转页面。
  void _openMissavActor(RosterPerson person) {
    setState(() {
      _inlinePerson = null;
      _inlineJavdbActor = null;
      _inlineMissavName = person.name;
    });
  }

  /// 名单重置后同步 JavDB 合并段：够格（默认浏览态）就重拉
  /// 第一段，不够格就整段清掉——旧段不许在新筛选下残留冒充
  /// 筛选结果。本地名单重拉、缓存恢复、未导入切入都走这里。
  void _syncJavdbMerge() {
    if (_javdbMergeEligible) {
      unawaited(_loadJavdbActors(reset: true));
    } else {
      _javdbToken++;
      _javdbActors = const [];
      _javdbPage = 1;
      _javdbHasMore = true;
      _javdbLoading = false;
      _javdbError = null;
      if (_noLibraryDb) _loading = false;
    }
  }

  /// JavDB 合并段加载：reset 从第一页重拉，翻页续下一页。
  /// 同名去重两道：先查库（javdbActorIdsPresentLocally——命
  /// 中的人不进 JavDB 段，本地行代表她，点开她的详情页里
  /// 再做作品层合并）；再按归一名字在已出卡名单内去重（跨
  /// 页重复出卡防线）。失败只记 _javdbError 并停翻页：已导
  /// 入时本地名单照常、不弹错；未导入时由 _buildJavdbOnlyBody
  /// 呈现原因与重试。代次守卫：重置后旧请求回来直接丢弃。
  Future<void> _loadJavdbActors({required bool reset}) async {
    if (reset) {
      _javdbToken++;
      _javdbPage = 1;
      _javdbHasMore = true;
      _javdbError = null;
    } else if (_javdbLoading || !_javdbHasMore) {
      return;
    }
    final token = _javdbToken;
    final page = _javdbPage;
    _javdbLoading = true;
    try {
      final rows = await _javdbClient.actors(page: page);
      if (!mounted || token != _javdbToken) return;
      var localIds = const <String>{};
      if (!_noLibraryDb && rows.isNotEmpty) {
        try {
          localIds = await javdbActorIdsPresentLocally(_db, rows);
        } catch (_) {
          // 查不到本地就不剔除：宁可同名两张卡，不丢 JavDB 数据。
        }
      }
      if (!mounted || token != _javdbToken) return;
      final seen = <String>{
        for (final actor in _javdbActors) normalizeActressJsonName(actor.name),
      };
      final fresh = <JavdbActor>[];
      for (final actor in rows) {
        if (actor.name.trim().isEmpty) continue;
        if (localIds.contains(actor.id)) continue;
        if (!seen.add(normalizeActressJsonName(actor.name))) continue;
        fresh.add(actor);
      }
      setState(() {
        _javdbActors = reset ? fresh : [..._javdbActors, ...fresh];
        _javdbHasMore = rows.isNotEmpty;
        _javdbPage = page + 1;
        _javdbLoading = false;
        if (_noLibraryDb) _loading = false;
      });
    } catch (_) {
      if (!mounted || token != _javdbToken) return;
      setState(() {
        _javdbLoading = false;
        _javdbHasMore = false;
        _javdbError = 'JavDB 暂时连不上，请检查网络后重试';
        if (_noLibraryDb) _loading = false;
      });
    }
  }

  /// 第一页缓存的 key：筛选条件的全部维度。任一维度变了就是另一个
  /// key。只用于主模式（站源模式有自己的列表，不走这份缓存）。
  String _pageCacheKey() {
    return [
      // 汇总签名版进 key（2027-01-02 多分类胶囊没数据定
      // 根）：名单缓存无 TTL 还落盘，旧汇总下缓存的空/残
      // 第一页（国籍模特只剩 1 人）key 不变就永远恢复旧
      // 页、再也不查库。签名 bump（名单口径变）整批失效。
      actressRollupSignatureVersion,
      _sex.name,
      _sort.name,
      _query,
      _source.siteId,
      _makerKey,
      _className,
    ].join('|');
  }

  /// 把刚查回的第一页写进缓存（key 是当前筛选条件）。超过上限时
  /// 淘汰最久没用的 key（LinkedHashMap 按插入顺序，keys.first 是
  /// 最旧的）。只在 reset 分支的结果回来后调；代次守卫已保证
  /// 结果与当前筛选一致，key 不会写错。rawOffset 是缓存这页对
  /// 应的原始偏移（翻页用）：只存第一页时就是第一页的人数，
  /// 不能拿已加载的总页数来存，否则恢复后翻页会跳页。
  void _storePageCache(
    List<ActressPerson> persons,
    bool hasMore,
    int rawOffset,
  ) {
    // 空第一页不进缓存（2027-01-02 素人女友「暂无人物」
    // 定根）：空结果可能是汇总表旧/库刚换的瞬时态，缓存
    // 没有 TTL 还落盘，一存就把空名单长存、之后每次切
    // 回来都直接恢复空页再也不查库。空页重查便宜，不存。
    if (persons.isEmpty) return;
    final key = _pageCacheKey();
    _pageCache.remove(key);
    _pageCache[key] = _CachedListPage(persons, hasMore, rawOffset);
    while (_pageCache.length > _pageCacheMaxKeys) {
      _pageCache.remove(_pageCache.keys.first);
    }
    // 进程级缓存同步写一份（2026-11-26 加载优化）：State 被宿主
    // 切区销毁后，新 State 靠它免查库（key 含库实例/指纹/代次，
    // 见 _entryPersonsKey）。滚动偏移由 _saveScrollOffsetForCache
    // 切走前回写进这份缓存项。
    NvkuEntryCache.putPersonsFirstPage(
      _entryPersonsKey(),
      persons: persons,
      hasMore: hasMore,
      rawOffset: rawOffset,
    );
  }

  /// 切换前把当前滚动偏移存进当前 key 的缓存项（有缓存项才存）。
  /// 只用于主模式（站源模式不走这份缓存）。
  void _saveScrollOffsetForCache() {
    if (_siteWorksMode) return;
    if (!_scrollController.hasClients) return;
    final cached = _pageCache[_pageCacheKey()];
    if (cached != null) {
      cached.scrollOffset = _scrollController.offset;
    }
    // 进程级缓存项同步回写：切区回来恢复的是这份（见
    // _restorePersonsFromEntryCache）。
    final entry = NvkuEntryCache.personsFirstPage(_entryPersonsKey());
    if (entry != null) {
      entry.scrollOffset = _scrollController.offset;
    }
  }

  /// 筛选值已变后的统一收尾（主模式）：先查缓存，命中直接恢复，
  /// 未命中走 _loadPage(reset: true) 查库。站源模式不走缓存，
  /// 直接查库。
  void _reloadAfterFilterChange() {
    if (!_siteWorksMode && _restorePageFromCache()) return;
    unawaited(_loadPage(reset: true));
  }

  /// 筛选切换时先查缓存：命中就直接恢复列表 + 滚动偏移，不碰数据库；
  /// 返回 true 表示已恢复、调用方不用再调 _loadPage。只用于主模式。
  bool _restorePageFromCache() {
    final key = _pageCacheKey();
    final cached = _pageCache[key];
    // 空第一页不恢复（见 _storePageCache 空页不存）。
    if (cached == null || cached.persons.isEmpty) return false;
    final generation = ++_generation;
    setState(() {
      _persons = cached.persons;
      _hasMore = cached.hasMore;
      _rawOffset = cached.rawOffset;
      _loading = false;
      _refreshing = false;
      _loadingMore = false;
      _loadError = null;
    });
    // 恢复滚动偏移：等网格布局完再跳（post-frame），偏移越界时钳制。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation) return;
      if (!_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      final target = cached.scrollOffset.clamp(0.0, max).toDouble();
      if (target > 0) _scrollController.jumpTo(target);
    });
    _syncJavdbMerge();
    _syncMissavMerge();
    return true;
  }

  /// 清掉全部易变缓存（列表第一页 + 分类 + 标签）：库内容变了就调——热换库、
  /// 同步/现爬/叠加完成、手动刷新。漏清会显示旧数据。只清缓存，不清
  /// 已选的标签（同库内容更新，标签筛选本身还有效）。
  void _clearListCaches() {
    _pageCache.clear();
    // 库内容变了（同步/现爬/叠加完成、手动重读）：女优库首页
    // 的进库会话缓存（文件夹/标签/分类/作品第一页）也作废，下次
    // 进库重查，不显示旧数据（2026-11-24 进库不重载）。
    NvkuEntryCache.clear();
  }

  /// 女优头像轮播（取样纯函数见文件尾
  /// [actressAvatarStripSample]）：性别筛选行正上方，头像卡
  /// 静态滚动不取流，点卡进女优作品网格。
  Widget _buildFilmStrip() {
    final bucket = hourlyBucket(DateTime.now());
    final key = '$bucket:${_persons.length}:${_persons.firstOrNull?.localId}';
    if (_stripKey != key) {
      _stripKey = key;
      _stripPersons = actressAvatarStripSample(_persons);
    }
    if (_stripPersons.length < 4) return const SizedBox.shrink();
    final byId = {
      for (final person in _stripPersons) '${person.localId}': person,
    };
    return FilmStripPreview(
      // 头像卡静态滚动：不取流、不播视频（预览只在演员库
      // 首页作品胶卷/影视区作品卡上卡内嵌播）。
      previewAllowed: false,
      scrollWithoutPreview: true,
      items: [
        for (final person in _stripPersons)
          FilmStripItem(
            id: '${person.localId}',
            title: person.displayName,
            cover: person.avatarUrl,
            subtitle: '约 ${person.displayWorks} 部',
          ),
      ],
      coverBuilder: (item) {
        final person = byId[item.id];
        return ColoredBox(
          color: AvStyle.softBg,
          child: ActressAvatarImage(
            name: person?.displayName ?? item.title,
            candidates: [item.cover],
            coverFallback: person == null
                ? null
                : coverFallbackForPerson(_db, person.localId),
            placeholder: Center(
              child: Text(
                item.title.isEmpty ? '?' : item.title.characters.first,
                style: TextStyle(
                  color: AvStyle.dim,
                  fontSize: 26,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        );
      },
      resolve: (_) async => null,
      onTap: (stripItem) {
        final person = byId[stripItem.id];
        if (person != null) _openPerson(person);
      },
    );
  }

  void _openPerson(ActressPerson person) {
    // 当前页看作品：内嵌详情覆盖名单，不推新路由。列表页
    // 的标签维度已于 2026-11-29 整维撤除，不再往详情页传
    // initialTag；详情页自身的标签片与标签筛选照旧。
    setState(() {
      _inlinePerson = person;
      _inlineJavdbActor = null;
      _inlineMissavName = null;
    });
  }

  /// 当前页作品覆盖层（三路互斥，见 [_inlineOpen]）。
  Widget? _inlineWorks() {
    final person = _inlinePerson;
    if (person != null) {
      return ActressDetailPage(
        key: ValueKey(
          'actress-inline-person-${person.localId}'
          '-${_sex.workSplitKeyword ?? ''}',
        ),
        localId: person.localId,
        repository: widget.repository,
        store: widget.store,
        database: _db,
        siteFilter: _source,
        // 有码女优/无码女优进来只看该类作品（2026-12-22
        // 用户令作品分成有码作品和无码作品）。
        initialWorkKeyword: _sex.workSplitKeyword ?? '',
        fallback: _fallback,
        javdbClient: _javdbClient,
        embedded: true,
        onClose: _closeInlineWorks,
      );
    }
    final actor = _inlineJavdbActor;
    if (actor != null) {
      return JavdbActorPage(
        key: ValueKey('actress-inline-javdb-${actor.id}'),
        actor: actor,
        client: _javdbClient,
        repository: widget.repository,
        store: widget.store,
        database: _db,
        embedded: true,
        onClose: _closeInlineWorks,
      );
    }
    final missavName = _inlineMissavName;
    if (missavName != null) {
      return ActressInlineWorks(
        key: ValueKey('actress-inline-missav-$missavName'),
        name: missavName,
        repository: widget.repository,
        store: widget.store,
        database: _db,
        fallback: _fallback,
        javdbClient: _javdbClient,
        onClose: _closeInlineWorks,
      );
    }
    return null;
  }

  /// 点 JavDB 合并段的演员卡：进 JavDB 演员页（页内按归一
  /// 名字匹配本地库女优做作品层合并——本地有她时作品两边
  /// 合一、来源分开标清，与合并名单同一套口径）。
  void _openJavdbActor(JavdbActor actor) {
    // 当前页看作品：内嵌 JavDB 演员页覆盖名单，不推新路由。
    setState(() {
      _inlinePerson = null;
      _inlineJavdbActor = actor;
      _inlineMissavName = null;
    });
  }
  // 排行榜入口已随小奖杯删去（2026-11-29 用户令）：排行榜
  // 从女优库入口行的「排行榜」进（nvku 页），本页不再自带
  // 入口，原 _openRanking 一并撤下。

  /// 有数据库任务在跑（后台导入/表格更新/导出）：
  /// 齿轮图标换成小转圈，顶栏不占位也能看出在动。
  bool get _anyRunning => _taskController.busy;

  /// 设置弹窗（2026-11-21 用户令）：把原来排在顶栏的同步横幅、全站
  /// 叠加横幅、现爬横幅全收进这一个 ⚙️ 弹窗；
  /// 弹窗里的“同步爬取”小窗点标题即可收起（收回），只留一行摘要。
  /// [fromHost]：从宿主（女优库主页）齿轮并进来的那一行打开
  /// 时为真——宿主弹层里已有「数据库管理」，弹窗里那行就
  /// 不再重复摆（2026-11-29 去重令）。
  Future<void> _openSettingsSheet({bool fromHost = false}) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      builder: (_) =>
          _ActressSettingsSheet(host: this, showManageEntry: !fromHost),
    );
  }

  /// 演员筛选条（全部 / 女优 / 男优 / 国产女优 / 有码女优 /
  /// 无码女优 + 排序，有码/无码按库内作品分类现算，见
  /// ActressSexFilter.censoredFemale）。
  /// 2026-11-22 用户令：这一排放页面最顶部，紧跟工具栏，演员列表
  /// 直接接在它下面。三枚 chips 照活树改版换成霓虹药丸钮。
  Widget _buildSexFilterRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  AvPill(
                    key: const ValueKey('actress-sex-all'),
                    label: '全部',
                    selected: _sex == ActressSexFilter.all,
                    onTap: () => _setSex(ActressSexFilter.all),
                  ),
                  const SizedBox(width: 8),
                  AvPill(
                    key: const ValueKey('actress-sex-female'),
                    label: '女优',
                    selected: _sex == ActressSexFilter.female,
                    onTap: () => _setSex(ActressSexFilter.female),
                  ),
                  // 男优/国产女优恒置顶摆在女优后面（2026-12-22
                  // 用户截图「男优又不见了」：动态分类按人数排，
                  // 男优 258 人被挤到横滚行最末尾、要滑到底才
                  // 看得见）。库里有该分类时走分类筛选（瘦身库
                  // 无 sex 列，性别筛选男优回空、分类表才是真
                  // 数据），旧库没有分类表回退性别筛选，入口
                  // 永不消失。
                  const SizedBox(width: 8),
                  AvPill(
                    key: const ValueKey('actress-sex-male'),
                    label: '男优',
                    selected:
                        _className == '男优' || _sex == ActressSexFilter.male,
                    onTap: () => _setPinnedClass('男优', ActressSexFilter.male),
                  ),
                  const SizedBox(width: 8),
                  AvPill(
                    key: const ValueKey('actress-sex-domestic-female'),
                    label: '国产女优',
                    selected:
                        _className == '国产女优' ||
                        _sex == ActressSexFilter.domesticFemale,
                    onTap: () => _setPinnedClass(
                      '国产女优',
                      ActressSexFilter.domesticFemale,
                    ),
                  ),
                  const SizedBox(width: 8),
                  AvPill(
                    key: const ValueKey('actress-sex-censored-female'),
                    label: '有码女优',
                    selected: _sex == ActressSexFilter.censoredFemale,
                    onTap: () => _setSex(ActressSexFilter.censoredFemale),
                  ),
                  const SizedBox(width: 8),
                  AvPill(
                    key: const ValueKey('actress-sex-uncensored-female'),
                    label: '无码女优',
                    selected: _sex == ActressSexFilter.uncensoredFemale,
                    onTap: () => _setSex(ActressSexFilter.uncensoredFemale),
                  ),
                  // 置顶两枚已在前面摆过，动态行不重复摆。
                  for (final cls in _dynamicClasses.where(
                    (cls) => cls.name != '男优' && cls.name != '国产女优',
                  )) ...[
                    const SizedBox(width: 8),
                    AvPill(
                      key: ValueKey('actress-class-${cls.name}'),
                      label: cls.name,
                      selected: _className == cls.name,
                      onTap: () => _setClass(cls.name),
                    ),
                  ],
                  const SizedBox(width: 8),
                  AvPill(
                    key: const ValueKey('actress-maker-filter'),
                    label: _makerKey.isEmpty
                        ? '厂商'
                        : '厂商·${actressMakerLabel(_makerKey)}',
                    selected: _makerKey.isNotEmpty,
                    onTap: _openMakerSheet,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<ActressSort>(
            key: const ValueKey('actress-sort-menu'),
            tooltip: '排序',
            initialValue: _sort,
            onSelected: (sort) {
              if (sort == _sort) return;
              _saveScrollOffsetForCache();
              setState(() => _sort = sort);
              _reloadAfterFilterChange();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: ActressSort.worksDesc, child: Text('按作品数')),
              PopupMenuItem(value: ActressSort.nameAsc, child: Text('按名字')),
              PopupMenuItem(value: ActressSort.recentDesc, child: Text('最近更新')),
            ],
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.sort_rounded, size: 18, color: AvStyle.dim),
                const SizedBox(width: 4),
                Text(
                  _sort.label,
                  style: TextStyle(color: AvStyle.warm, fontSize: 13),
                ),
              ],
            ),
          ),
          // 性别行的设置齿轮已删（2026-11-29 去重令）：内嵌
          // 时设置入口并进宿主搜索行的齿轮（见
          // onSettingsOpener），同屏只留一个齿轮；独立模式
          // 齿轮在 AppBar 里。
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final overview = _overview;
    // 左上角信息上报给宿主（摆进宿主搜索行左侧，2026-11-29
    // 版式令）；独立模式（showTitle）不需要。
    if (!widget.showTitle) _reportLeading();
    final inlineWorks = _inlineWorks();
    // 当前页看作品时系统返回先关覆盖层回名单，不离开本页。
    return PopScope(
      canPop: inlineWorks == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeInlineWorks();
      },
      child: Scaffold(
        // 2026-12-02 真机实报修复：本页 Scaffold 原先没设底色、
        // 默认吃主题 scaffoldBackgroundColor——浅色主题下是浅蓝
        // 白 #EAF2F8，整片盖住宿主（女优库页）的 MoyiPageBack-
        // ground 渐变，而本页文字全是 AvStyle 深底白字，结果
        // 「白底白字看不见字」。改法：Scaffold 透明，内嵌时透
        // 出宿主渐变（与页顶同底）；独立打开时 body 外层自铺
        // 同款渐变（见 _withPageBackground）。
        backgroundColor: Colors.transparent,
        // 2026-11-21 用户令：内嵌进女优库区域时宿主已有自己的顶栏，
        // 这里再渲染一个 AppBar 就是两条栏叠在一起（搜索框看着像压住了顶栏）。
        // 内嵌时改由 _buildEmbeddedToolbar 提供一条置顶工具栏。
        // 顶栏照活树改版走霓虹 AppBar（actressNeonAppBar）。
        appBar: !widget.showTitle
            ? null
            : actressNeonAppBar(
                toolbarHeight: 40,
                title: widget.showTitle
                    ? Text(
                        overview == null
                            ? '演员库'
                            // 头顶人数只算有入库作品的人（2026-11-20 用户令：
                            // 要入库才算），只有名册、还没入库作品的人不算。
                            : '演员 ${overview.persons}（有作品 ${overview.personsWithWorks}）'
                                  ' · 作品 ${overview.works}',
                      )
                    : overview == null
                    ? null
                    : Text(
                        '演员 ${overview.persons}（有作品 '
                        '${overview.personsWithWorks}）',
                      ),
                actions: _toolbarActions(),
              ),
        body: Stack(
          children: [
            // 点头像不跳页、顶部分类不变（2026-12-20 用户令）：
            // 工具栏/胶卷带/性别分类行常驻，只换下方名单↔作品
            // （IndexedStack 保活名单，关作品回原名单滚动不丢）。
            _withPageBackground(
              Column(
                children: [
                  if (!widget.showTitle) _buildEmbeddedToolbar(colors),
                  // 胶片轮播带（2026-12-08 用户令）：分类/导航行
                  // （_buildSexFilterRow）正上方，与影视区同一组件；
                  // 未导入数据库整条隐藏只给空态引导（下面细条）。
                  if (!_noLibraryDb) _buildFilmStrip(),
                  // 2026-11-22 用户令「把演员那一栏所有全部放最顶部」：全部/
                  // 女优/男优 + 排序这一排提到最顶，紧跟工具栏；原先它压在
                  // 绑定行、库瓦片、搜索框下面，要往下翻才够得着。
                  _buildSexFilterRow(),
                  // 2026-11-21 用户令：同步/叠加/现爬不再在顶栏排一排横幅，
                  // 全部收进右上角 ⚙️ 设置弹窗（弹窗里的“同步爬取”小窗可
                  // 随手收回，见 _openSettingsSheet）。
                  if (widget.showTitle)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
                      child: _buildSearchField(),
                    ),
                  // 名单页分类片行（「三册全部/中文字幕/…」整排）
                  // 已于 2026-12-02 按用户令整栏摘除：名单恒全量。
                  // 分类作品页改由演员库首页/详情页直达；站源作品
                  // 模式自己的分类行（下面那排）是作品翻页、不在此列。
                  // 「标签」维度已于 2026-11-29 整维撤除（详情页自
                  // 身的标签片不动）。
                  if (_siteWorksMode && _siteCategories.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final category in _siteCategories) ...[
                              AvPill(
                                key: ValueKey('site-category-${category.id}'),
                                label: category.name,
                                selected: _siteWorksCategory == category.id,
                                onTap: () => _setSiteWorksCategory(category.id),
                              ),
                              const SizedBox(width: 8),
                            ],
                          ],
                        ),
                      ),
                    ),
                  // 本地库未导入（2026-11-28 用户令）：导入引导降成名
                  // 单上方一条细条，不再整页只剩导入按钮——名单直接出
                  // JavDB 合并段（见 _buildList 的未导入分支）。
                  if (_noLibraryDb) _buildNoDbStrip(colors),
                  // 后台导入中（2026-11-25）：离开设置弹窗也看得见进度，
                  // 旧库照常能看能播；点取消就停（旧库不动）。
                  if (_sqlImportRunning)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      child: Row(
                        children: [
                          const SizedBox.square(
                            dimension: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _sqlImportProgress == null
                                  ? '正在后台导入数据库…（旧库照常能看能播）'
                                  : '正在后台导入数据库…已导入 '
                                        '${_sqlImportProgress!.statements} 条'
                                        '（${(_sqlImportProgress!.fraction * 100).toStringAsFixed(0)}%）',
                              style: TextStyle(
                                color: AvStyle.warm,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: AvStyle.accent,
                            ),
                            onPressed: _cancelSqlImport,
                            child: const Text('取消'),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: IndexedStack(
                      index: inlineWorks == null ? 0 : 1,
                      children: [
                        TickerMode(
                          enabled: (inlineWorks == null ? 0 : 1) == 0,
                          child: Stack(
                            children: [
                              _buildList(colors),
                              // 2026-11-24 切换不重载：筛选切换时旧列表留着当底，
                              // 只在列表顶露一条细进度条（_refreshing）。
                              if (_refreshing)
                                const Positioned(
                                  top: 0,
                                  left: 0,
                                  right: 0,
                                  child: LinearProgressIndicator(minHeight: 2),
                                ),
                            ],
                          ),
                        ),
                        TickerMode(
                          enabled: (inlineWorks == null ? 0 : 1) == 1,
                          child: inlineWorks ?? const SizedBox.shrink(),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            // 一键爬取 XP 窗口宿主（窗口/最小化小条挂这里，任务
            // 本体在 WhosCrawlService 里、与窗口显隐脱钩）。
            const WhosCrawlWindowHost(),
          ],
        ),
      ),
    );
  }

  /// 独立打开（showTitle）时给 body 铺 App 同款渐变底；内嵌
  /// 时宿主女优库页已铺同一渐变，原样返回、透出宿主底（见
  /// build 的 2026-12-02 注记）。
  Widget _withPageBackground(Widget body) {
    return widget.showTitle ? MoyiPageBackground(child: body) : body;
  }

  /// 刷新钮（2026-11-30 列表缓存令）：清名单缓存（含落
  /// 盘份）后重查第一页，合并段（JavDB/MissAV 名册）随
  /// _loadPage 的既有同步点重新合并。
  Widget _refreshButton() {
    return IconButton(
      key: const ValueKey('actress-list-refresh'),
      tooltip: '刷新',
      visualDensity: VisualDensity.compact,
      icon: Icon(Icons.refresh_rounded, color: AvStyle.text),
      onPressed: () {
        NvkuEntryCache.clearPersons();
        unawaited(_loadPage(reset: true));
      },
    );
  }

  /// 设置齿轮（独立模式顶栏用）：数据库导入/管理全部收
  /// 进这个弹窗，顶栏不再排一列横幅。有任务在跑时齿轮
  /// 换成小转圈。内嵌模式不用它——设置入口并进宿主搜索
  /// 行的齿轮（2026-11-29 去重令）。
  Widget _settingsButton() {
    return IconButton(
      key: const ValueKey('open-actress-settings'),
      tooltip: '设置',
      visualDensity: VisualDensity.compact,
      icon: _anyRunning
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(Icons.settings_outlined, color: AvStyle.text),
      onPressed: _openSettingsSheet,
    );
  }

  /// 顶栏动作：站点筛选 / 设置（独立模式 AppBar 用）。
  /// 排行榜小奖杯已删（2026-11-29 用户令：与女优库入口行
  /// 的「排行榜」重复，名单行里不要了；排行榜本体从入口行
  /// 进）。内嵌模式下站点筛选挪进宿主搜索行（见
  /// [ActressLeadingInfo]）、设置并进宿主齿轮，顶栏动作
  /// 只服务独立模式。
  List<Widget> _toolbarActions() {
    return [
      // 2027-01 用户令：左上角地球图标＋站点列表弹层删掉，
      // 站点筛选不再有入口（_setSiteFilter/_siteFilterOptions
      // 保留给别处调，不再摆按钮）。
      // 列数切换（2026-12-03）：2/3/4 列轮换。
      _gridToggleButton(),
      // 手动刷新（2026-11-30 列表缓存令）：名单平常
      // 先出缓存不自动重拉，要新数据点这里强刷。
      _refreshButton(),
      // 2026-11-21 用户令：右上角“影视库”按钮没用，删掉。
      _settingsButton(),
    ];
  }

  /// 搜索框本体（外层顶栏下方和内嵌工具栏里共用同一份）。
  Widget _buildSearchField() {
    return TextField(
      key: const ValueKey('actress-search'),
      controller: _searchController,
      // 输入字与提示字走 AvStyle 深底口径（2026-12-02）：页面
      // 底已统一深色渐变，不再吃主题墨色。
      style: TextStyle(color: AvStyle.text),
      decoration: InputDecoration(
        hintText: '搜名字或番号：中文 / 日文 / SSIS-123 都行',
        hintStyle: TextStyle(color: AvStyle.dim),
        prefixIcon: Icon(Icons.search_rounded, color: AvStyle.dim),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                tooltip: '清除搜索',
                icon: Icon(Icons.clear_rounded, color: AvStyle.dim),
                onPressed: () => _searchController.clear(),
              ),
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    );
  }

  /// 内嵌进女优库区域时的置顶行（2026-11-29 版式令后）：
  /// 宿主接了左上角信息通道（onLeadingChanged）且给了外部
  /// 搜索框时，「演员库/人数 + 地球站点筛选」在宿主搜索行
  /// 里、本行整行撤下，不留空行；没有宿主通道时（独立嵌入
  /// 的老场景），人数与动作仍留在本行里（奖杯已删，其余不
  /// 变），不能把元素吞掉。
  Widget _buildEmbeddedToolbar(ColorScheme colors) {
    final external = widget.externalSearch != null;
    final leadingLifted = widget.onLeadingChanged != null;
    if (external && leadingLifted) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('actress-embedded-toolbar'),
      // 不再自涂主题 scaffold 底色（2026-12-02）：那层浅色正
      // 是「白底」来源之一，本行直接透出页面渐变底。
      padding: EdgeInsets.fromLTRB(external ? 12 : 10, 6, 2, 0),
      child: Row(
        children: [
          if (!external) Expanded(child: _buildSearchField()),
          if (!leadingLifted) ...[
            Text(
              _overview == null
                  ? '演员库'
                  : '演员 ${_overview!.persons}（有作品 '
                        '${_overview!.personsWithWorks}）',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AvStyle.dim,
              ),
            ),
            ..._toolbarActions(),
          ],
        ],
      ),
    );
  }

  /// 筛选行单选（2026-12-22 用户截图「搜索索引这样了」：
  /// 有码女优与日本女优两枚同时粉着，看不出名单到底按哪
  /// 个筛）：性别档与动态分类同属一行索引，选一枚清另一
  /// 枚，行里恒只有一枚选中。厂商是独立维度、照旧 AND。
  void _setSex(ActressSexFilter sex) {
    if (sex == _sex && _className.isEmpty) return;
    _saveScrollOffsetForCache();
    setState(() {
      _sex = sex;
      _className = '';
    });
    _reloadAfterFilterChange();
  }

  void _setClass(String className) {
    _saveScrollOffsetForCache();
    // 再点同一枚取消分类筛选回全量。
    setState(() {
      _className = _className == className ? '' : className;
      _sex = ActressSexFilter.all;
    });
    _reloadAfterFilterChange();
  }

  /// 置顶分类芯片（男优/国产女优）：库分类清单里有就走
  /// 分类筛选，没有（旧库无 actress_class）回退性别筛选。
  void _setPinnedClass(String className, ActressSexFilter fallback) {
    if (_dynamicClasses.any((cls) => cls.name == className)) {
      _setClass(className);
    } else {
      _setSex(fallback);
    }
  }

  void _setMaker(String makerKey) {
    if (makerKey == _makerKey) return;
    _saveScrollOffsetForCache();
    setState(() => _makerKey = makerKey);
    _reloadAfterFilterChange();
  }

  /// 厂商弹窗（2026-12-18 用户令）：厂商列表 + 作品计数，
  /// 已知厂商（一本道/数字番号/东京热…）在前、分类厂商与
  /// 厂牌按作品数倒序在后，带搜索；点一家按厂商筛名单，
  /// 「全部厂商」清筛选。计数现算可能慢，弹窗先出转圈。
  Future<void> _openMakerSheet() async {
    // 清单 Future 只建一次（2026-12-22 用户截图搜厂商一直
    // 转圈）：此前 future 写在 FutureBuilder 里，搜索框每
    // 敲一个字 setSheetState 重建就重跑一趟 72 万行聚合，
    // 永远等不到结果。库侧另有会话缓存兜底。
    final makersFuture = _db.makerFacets();
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      builder: (sheetContext) {
        var query = '';
        return StatefulBuilder(
          builder: (context, setSheetState) => SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.7,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: TextField(
                      key: const ValueKey('actress-maker-search'),
                      decoration: const InputDecoration(
                        hintText: '搜厂商（一本道 / 数字番号 / 厂牌）',
                        prefixIcon: Icon(Icons.search_rounded),
                        isDense: true,
                      ),
                      onChanged: (value) =>
                          setSheetState(() => query = value.trim()),
                    ),
                  ),
                  Expanded(
                    child:
                        FutureBuilder<
                          List<({String key, String label, int count})>
                        >(
                          future: makersFuture,
                          builder: (context, snapshot) {
                            if (snapshot.hasError) {
                              return const Center(child: Text('厂商清单读取失败，关掉重试'));
                            }
                            if (!snapshot.hasData) {
                              return const Center(
                                child: CircularProgressIndicator(),
                              );
                            }
                            final makers = [
                              for (final maker in snapshot.data!)
                                if (query.isEmpty ||
                                    maker.label.contains(query) ||
                                    maker.key.contains(query.toLowerCase()))
                                  maker,
                            ];
                            return ListView(
                              children: [
                                ListTile(
                                  key: const ValueKey('actress-maker-all'),
                                  title: const Text('全部厂商'),
                                  trailing: _makerKey.isEmpty
                                      ? const Icon(Icons.check_rounded)
                                      : null,
                                  onTap: () => Navigator.pop(sheetContext, ''),
                                ),
                                for (final maker in makers)
                                  ListTile(
                                    key: ValueKey('actress-maker-${maker.key}'),
                                    title: Text(maker.label),
                                    subtitle: Text('${maker.count} 部作品'),
                                    trailing: _makerKey == maker.key
                                        ? const Icon(Icons.check_rounded)
                                        : null,
                                    onTap: () =>
                                        Navigator.pop(sheetContext, maker.key),
                                  ),
                                if (makers.isEmpty)
                                  const ListTile(title: Text('没有匹配的厂商')),
                              ],
                            );
                          },
                        ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
    if (picked != null) _setMaker(picked);
  }

  /// 宫格列数（2/3/4 轮换，默认 3 列）；存本地，下次进来沿用。
  static const _gridColumnsPrefKey = 'actress.grid.columns';
  int _gridColumns = 3;

  Future<void> _loadGridColumns() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final n = prefs.getInt(_gridColumnsPrefKey);
      if (!mounted || n == null || n == _gridColumns) return;
      if (n < 2 || n > 4) return;
      setState(() => _gridColumns = n);
    } catch (_) {}
  }

  Future<void> _saveGridColumns(int columns) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_gridColumnsPrefKey, columns);
    } catch (_) {}
  }

  /// 列数切换钮：2→3→4→2 轮着来。卡片高度按列数重新配比例，
  /// 四列时格子窄、名字仍能放一行两行。
  Widget _gridToggleButton() {
    final icon = switch (_gridColumns) {
      2 => Icons.grid_view_rounded,
      4 => Icons.view_comfy_rounded,
      _ => Icons.grid_on_rounded,
    };
    return IconButton(
      key: const ValueKey('actress-grid-toggle'),
      tooltip: '切换列数（当前 $_gridColumns 列）',
      icon: Icon(icon, color: AvStyle.dim),
      onPressed: () {
        final next = _gridColumns >= 4 ? 2 : _gridColumns + 1;
        setState(() => _gridColumns = next);
        unawaited(_saveGridColumns(next));
      },
    );
  }

  /// 人物宫格布局：普通列表与姓名分组共用同一套格子尺寸。
  /// 2026-11-26 照 AvPlay 演员页改方形照片卡后格高重算：
  /// 照片（宽 × 0.85）+ 名字一行 + 部数一行 ≈ 宽 × 0.85 + 44，
  /// 0.80 时格高约 145（宽 116）刚好装下。间距照规格表
  /// （UI_SPEC.md：演员网格 3 列、间距 10dp）。
  SliverGridDelegateWithFixedCrossAxisCount get _gridDelegate =>
      SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: _gridColumns,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: _gridColumns >= 4 ? 0.70 : 0.80,
      );

  /// 加载失败态（2026-11-26 加载优化）：原因 + 重试钮，替代原来
  /// 抛错后无声的永久转圈。主名单与站源作品网格共用。
  Widget _buildLoadError(ColorScheme colors) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '加载失败：$_loadError',
            key: const ValueKey('actress-list-load-error'),
            style: TextStyle(color: AvStyle.warm),
          ),
          const SizedBox(height: 12),
          FilledButton(
            key: const ValueKey('actress-list-retry'),
            onPressed: () => unawaited(_loadPage(reset: true)),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }

  /// 未导入时的导入提示条（2026-11-28 曾做成名单上方的
  /// 引导条；2026-11-29 用户嫌宽/大，再收紧成单行细条）：
  /// 一行主句＋导入/数据库管理两个入口，都在一行里点得到，
  /// 不挡名单。导入成功后 _noLibraryDb 转假，本条自动消失、
  /// 名单切回本地＋JavDB 合并。
  Widget _buildNoDbStrip(ColorScheme colors) {
    return Container(
      key: const ValueKey('actress-list-no-db-strip'),
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
      decoration: BoxDecoration(
        // 深底上的字段填充（2026-12-02 配色对齐）：不再用主题
        // 浅色容器面，条内文字一并走 AvStyle。
        color: AvStyle.fieldFill,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.storage_rounded, size: 15, color: AvStyle.dim),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '在线数据库自动加载中，先显示 JavDB 名单',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AvStyle.text,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('actress-list-no-db-import'),
            style: TextButton.styleFrom(
              foregroundColor: AvStyle.accent,
              minimumSize: const Size(0, 28),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => unawaited(_startSqlImport()),
            child: const Text('导入 .sql', style: TextStyle(fontSize: 12)),
          ),
          TextButton(
            key: const ValueKey('actress-list-no-db-manage'),
            style: TextButton.styleFrom(
              foregroundColor: AvStyle.accent,
              minimumSize: const Size(0, 28),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => unawaited(_openDbManagePage()),
            child: const Text('数据库管理', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _buildList(ColorScheme colors) {
    // 只出作品的站源（nvku）：作品网格，点卡直发播放器。
    if (_siteWorksMode) return _buildSiteWorkList(colors);
    // 本地库未导入：名单整段是 JavDB 合并段（本地侧为空、
    // 只出 JavDB 侧），导入提示在名单上方的细条里。
    if (_noLibraryDb) return _buildJavdbOnlyBody(colors);
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadError != null && _persons.isEmpty) {
      return _buildLoadError(colors);
    }
    if (_persons.isEmpty && _javdbActors.isEmpty && _missavActors.isEmpty) {
      // 空态分流：搜不到就是搜不到；选了站、该站没匹配上的
      // 人就说该站没有；确实一个人没有才是“暂无人物”——不
      // 混着说（未导入已在上面分流，不在这里）。
      final emptyText = _query.isNotEmpty
          ? '没有找到“$_query”'
          : _source != ActressSiteFilter.all
          ? '该站暂无匹配人物'
          : '暂无人物';
      return Center(
        child: Text(emptyText, style: TextStyle(color: AvStyle.dim)),
      );
    }
    // 按名字排序时按姓名首字母分组显示（通讯录式）；JavDB
    // 合并段在场时改走合并平铺网格——分组是本地名单的呈现，
    // JavDB 段整段接在本地名单之后平铺。
    if (_sort == ActressSort.nameAsc &&
        _javdbActors.isEmpty &&
        _missavActors.isEmpty) {
      return _buildGroupedList(colors);
    }
    return _buildPersonGrid(colors);
  }

  /// 未导入时的名单主体：只有 JavDB 合并段。加载中转圈；
  /// 拉不到给原因 + 重试（导入提示细条在名单上方常驻、不
  /// 受这里状态影响）；拿到就出演员网格。
  Widget _buildJavdbOnlyBody(ColorScheme colors) {
    if (_javdbActors.isEmpty && _missavActors.isEmpty) {
      if (_javdbLoading || _missavLoading) {
        return const Center(child: CircularProgressIndicator());
      }
      if (_javdbError != null || _missavError != null) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined, size: 36, color: AvStyle.dim),
              const SizedBox(height: 10),
              Text(
                _javdbError ?? _missavError!,
                style: TextStyle(color: AvStyle.dim),
              ),
              const SizedBox(height: 12),
              OutlinedButton(
                key: const ValueKey('actress-list-javdb-retry'),
                onPressed: () {
                  unawaited(_loadJavdbActors(reset: true));
                  unawaited(_loadMissavActors(reset: true));
                },
                child: const Text('重试'),
              ),
            ],
          ),
        );
      }
      return Center(
        child: Text('没有拿到演员数据', style: TextStyle(color: AvStyle.dim)),
      );
    }
    return _buildPersonGrid(colors);
  }

  /// 人物平铺网格：本地人物在前，JavDB 独有演员接在后面；
  /// 本地还没翻完、或 JavDB 还有下一页时尾部带转圈格。
  /// 合并后一张脸（2026-11-29 用户令）：卡片不带来源角标
  /// 与来源字样，名单就是一个库的名册，不再分家展示。
  Widget _buildPersonGrid(ColorScheme colors) {
    final hasMore =
        (!_noLibraryDb && _hasMore) ||
        (_javdbMergeEligible && _javdbHasMore) ||
        (_missavMergeEligible && _missavHasMore);
    return GridView.builder(
      key: const ValueKey('actress-person-list'),
      controller: _scrollController,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      gridDelegate: _gridDelegate,
      itemCount:
          _persons.length +
          _javdbActors.length +
          _missavActors.length +
          (hasMore ? 1 : 0),
      itemBuilder: (context, index) {
        if (index < _persons.length) {
          final person = _persons[index];
          return _ActressGridCard(
            key: ValueKey('actress-person-${person.localId}'),
            person: person,
            database: _db,
            onTap: () => _openPerson(person),
          );
        }
        final javdbIndex = index - _persons.length;
        if (javdbIndex < _javdbActors.length) {
          final actor = _javdbActors[javdbIndex];
          return _JavdbActorGridCard(
            key: ValueKey('actress-javdb-actor-${actor.id}'),
            actor: actor,
            onTap: () => _openJavdbActor(actor),
          );
        }
        final missavIndex = javdbIndex - _javdbActors.length;
        if (missavIndex < _missavActors.length) {
          final person = _missavActors[missavIndex];
          return _MissavActorGridCard(
            key: ValueKey('actress-missav-actor-${person.sourceId}'),
            person: person,
            onTap: () => _openMissavActor(person),
          );
        }
        // 尾格不用转圈动画：合并段是后台静默加载，常驻动画会
        // 让等静止的测试与低端机白耗帧；静态小字提示即可。
        return Center(
          child: Text(
            '加载中…',
            style: TextStyle(color: AvStyle.dim, fontSize: 12),
          ),
        );
      },
    );
  }

  /// 站点作品网格（nvku）：封面 + 标题 + 番号/年份，点卡直接播。
  Widget _buildSiteWorkList(ColorScheme colors) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadError != null && _siteWorks.isEmpty) {
      return _buildLoadError(colors);
    }
    if (_siteWorks.isEmpty) {
      final emptyText = _query.isNotEmpty ? '没有找到“$_query”' : '这个站暂时取不到作品';
      return Center(
        child: Text(emptyText, style: TextStyle(color: AvStyle.dim)),
      );
    }
    return GridView.builder(
      key: const ValueKey('actress-site-work-grid'),
      controller: _scrollController,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 160,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 0.58,
      ),
      itemCount: _siteWorks.length + (_hasMore ? 1 : 0),
      itemBuilder: (context, index) {
        if (index >= _siteWorks.length) {
          return const Center(child: CircularProgressIndicator());
        }
        final drama = _siteWorks[index];
        return _GenericWorkCard(
          key: ValueKey('site-work-${drama.id}'),
          work: _siteWorkCard(drama),
          onTap: () => _playSiteWork(drama),
        );
      },
    );
  }

  /// 姓名分组列表：已加载的人按分组键顺序成段，每段一个字母头 +
  /// 一张宫格；翻页追加的人并入末段重算，不会把同一组拆成两段。
  Widget _buildGroupedList(ColorScheme colors) {
    final groups = <String, List<ActressPerson>>{};
    for (final person in _persons) {
      final key = actressGroupKey(person.displayName, person.aliases);
      (groups[key] ??= []).add(person);
    }
    return CustomScrollView(
      key: const ValueKey('actress-person-list'),
      controller: _scrollController,
      slivers: [
        for (final entry in groups.entries) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
              child: Text(
                entry.key,
                key: ValueKey('actress-group-${entry.key}'),
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: AvStyle.dim,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            sliver: SliverGrid.builder(
              gridDelegate: _gridDelegate,
              itemCount: entry.value.length,
              itemBuilder: (context, index) {
                final person = entry.value[index];
                return _ActressGridCard(
                  key: ValueKey('actress-person-${person.localId}'),
                  person: person,
                  database: _db,
                  onTap: () => _openPerson(person),
                );
              },
            ),
          ),
        ],
        if (_hasMore)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            ),
          ),
      ],
    );
  }
}

/// 人物卡片：圆形大头像 + 名字 + “约 N 部”，照潮流女优库的样子。
class _ActressGridCard extends StatelessWidget {
  const _ActressGridCard({
    super.key,
    required this.person,
    required this.onTap,
    required this.database,
  });

  final ActressPerson person;
  final VoidCallback onTap;

  /// 伪演员头像轮换取数（共享组件 AmateurRotatingCover）：
  /// 素人/女子大生等归属桶卡头像区轮换显示作品封面，不走
  /// 女优头像成功账（不把作品封面记成固定头像）。
  final ActressDatabase database;

  @override
  Widget build(BuildContext context) {
    // 2026-11-26 照 AvPlay 演员页卡片：方形圆角照片在上，
    // 名字居中加粗在图下；「约 N 部」是先前用户令的入库数
    // 显示，保留为名字下的一行灰字。合并后一张脸
    // （2026-11-29 用户令）：卡片不带来源角标，原 badge
    // 挂点已撤。
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: AspectRatio(
              aspectRatio: 1 / 0.85,
              child: Container(
                color: AvStyle.softBg,
                // 头像走共用多地址入口（2026-11-29）：库里
                // 地址打不开时按名换 JavDB/潮流同人头像，
                // jdbstatic 加密图也解得出；全失败回落名字
                // 首字（旧版 Image.network 失败只剩空白）。
                child: actressPseudoNames.contains(person.displayName.trim())
                    ? AmateurRotatingCover(
                        database: database,
                        personId: person.localId,
                        placeholder: Center(
                          child: Text(
                            person.displayName.characters.first,
                            style: TextStyle(
                              color: AvStyle.dim,
                              fontSize: 22,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      )
                    : ActressAvatarImage(
                        name: person.displayName,
                        candidates: [person.avatarUrl],
                        coverFallback: coverFallbackForPerson(
                          database,
                          person.localId,
                        ),
                        placeholder: Center(
                          child: Text(
                            person.displayName.isEmpty
                                ? '?'
                                : person.displayName.characters.first,
                            style: TextStyle(
                              color: AvStyle.dim,
                              fontSize: 22,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            person.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AvStyle.text,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '约 ${person.displayWorks} 部',
            maxLines: 1,
            style: TextStyle(color: AvStyle.dim, fontSize: 11),
          ),
        ],
      ),
    );
  }
}

/// JavDB 合并段的演员卡：方形头像（走共用多地址入口，
/// 字节通道带 JavDB 解密；本家地址死了还能按名换潮流同人
/// 头像）+ 名字 + 蓝「JavDB」角标，与本地人物卡同一套格
/// 子尺寸。JavDB 演员没有本地口径的作品数，不编数字，名
/// 字下只留来源一行小字。
class _JavdbActorGridCard extends StatelessWidget {
  const _JavdbActorGridCard({
    super.key,
    required this.actor,
    required this.onTap,
  });

  final JavdbActor actor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          Stack(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: AspectRatio(
                  aspectRatio: 1 / 0.85,
                  child: ColoredBox(
                    color: AvStyle.softBg,
                    child: ActressAvatarImage(
                      name: actor.name,
                      candidates: [actor.avatarUrl],
                      placeholder: Container(
                        color: AvStyle.softBg,
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.image_outlined,
                          color: AvStyle.dim,
                          size: 22,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            actor.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AvStyle.text,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 2),
          // 合并后一张脸（2026-11-29 用户令）：卡片不带来源
          // 字样，这里只留与本地卡同高的空位对齐版式。
          const SizedBox(height: 15),
        ],
      ),
    );
  }
}

/// MissAV 合并段的人物卡：与 JavDB 段卡同版式（合并后一
/// 张脸、不带来源字样），头像走 MissAV 名册自带地址。
class _MissavActorGridCard extends StatelessWidget {
  const _MissavActorGridCard({
    super.key,
    required this.person,
    required this.onTap,
  });

  final RosterPerson person;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: AspectRatio(
              aspectRatio: 1 / 0.85,
              child: ColoredBox(
                color: AvStyle.softBg,
                child: ActressAvatarImage(
                  name: person.name,
                  candidates: [person.avatarUrl],
                  placeholder: Container(
                    color: AvStyle.softBg,
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.image_outlined,
                      color: AvStyle.dim,
                      size: 22,
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            person.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AvStyle.text,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 2),
          const SizedBox(height: 15),
        ],
      ),
    );
  }
}

/// 通用模式作品行：封面缩略图 + 标题 + 副标题（日期/番号/分类），
/// 点按直接播；没有可播地址的行不显示播放钮。
/// 外来库作品卡（2026-11-21 用户令：作品一律网格卡片）：封面 + 标题
/// + 副标题（番号/日期 · 女优），点卡直播。
class _GenericWorkCard extends StatelessWidget {
  const _GenericWorkCard({super.key, required this.work, required this.onTap});

  final GenericDbWork work;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      if (work.displaySubtitle.isNotEmpty) work.displaySubtitle,
      if (work.actress.isNotEmpty) work.actress,
    ].join(' · ');
    return Container(
      decoration: actressNeonCardDecoration(radius: 10),
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: ColoredBox(
                    color: Neon.surfaceHigh,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (work.coverUrl.isEmpty)
                          Center(
                            child: Icon(
                              Icons.movie_outlined,
                              color: Neon.textDim,
                            ),
                          )
                        else
                          Image.network(
                            work.coverUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => Center(
                              child: Icon(
                                Icons.movie_outlined,
                                color: Neon.textDim,
                              ),
                            ),
                          ),
                        if (work.playable)
                          Positioned(
                            right: 4,
                            bottom: 4,
                            child: Icon(
                              Icons.play_circle_fill,
                              size: 18,
                              color: Neon.cyan,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                work.displayTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, height: 1.25, color: Neon.text),
              ),
              if (subtitle.isNotEmpty)
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: Neon.textDim),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 女优库设置弹窗（2026-11-21 用户令）：原来排在顶栏的同步、全站叠加、
/// 现爬三块状态与操作全收进这里；弹窗内的“同步爬取”
/// 小窗点标题即可收起（收回），只留一行摘要，随时再展开。
class _ActressSettingsSheet extends StatefulWidget {
  const _ActressSettingsSheet({
    required this.host,
    this.showManageEntry = true,
  });

  final _ActressListPageState host;

  /// 「数据库管理」入口行是否摆出：从宿主齿轮打开时宿主
  /// 弹层已有同一入口，不重复摆（2026-11-29 去重令）。
  final bool showManageEntry;

  @override
  State<_ActressSettingsSheet> createState() => _ActressSettingsSheetState();
}

class _ActressSettingsSheetState extends State<_ActressSettingsSheet> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // 进度都在页面 State 里：弹窗每 600ms 取一次最新值，跑起来时
    // 数字会走；不额外订阅进度流，关掉弹窗就停，不留监听。
    _ticker = Timer.periodic(const Duration(milliseconds: 600), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  _ActressListPageState get _host => widget.host;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final host = _host;
    final busy = host._anyRunning;
    final textStyle = Theme.of(context).textTheme;

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(0, 0, 0, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 标题行（2026-11-25 同步功能删除后，弹窗只剩数据库
            // 相关操作：导入 + 管理入口）。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
              child: Row(
                children: [
                  const Icon(Icons.storage_rounded, size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text('数据库', style: textStyle.titleMedium)),
                ],
              ),
            ),
            // 2026-11-25 .sql 导入：选 .sql / .sql.gz 文件导回主库
            //（临时库校验通过才换，失败原库不动）。不再要求先绑定
            // MYTV：导入直接落到内部工作库。
            ActressSqlImportSection(
              bound: true,
              running: host._sqlImportRunning,
              progress: host._sqlImportProgress,
              error: host._sqlImportError,
              lastResult: host._sqlImportResult,
              onImport: host._sqlImportRunning ? null : host._startSqlImport,
              onCancel: host._sqlImportRunning ? host._cancelSqlImport : null,
            ),
            // 一键爬取 whos（2026-12-05 移植）：入口只放状态与
            // 开窗钮，点开直接弹 XP 爬取窗口。
            const WhosCrawlSection(),
            // 2026-11-25 数据库管理入口（与导入同区）：库信息、
            // 表格导入更新、导出、备份恢复、删除数据库都在里面。
            // 从宿主齿轮打开时宿主弹层已有同一入口，不重复摆。
            if (widget.showManageEntry)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 2),
                      child: Icon(Icons.circle, size: 8),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('数据库管理', style: textStyle.titleSmall),
                          const SizedBox(height: 2),
                          Text(
                            '看库信息、用表格更新、导出、恢复备份、删除数据库。',
                            style: textStyle.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        minimumSize: const Size(0, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: host._openDbManagePage,
                      child: const Text('打开'),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                busy ? '有任务在跑，关掉这个窗也会继续跑；随时点齿轮看进度。' : '全部任务都没在跑。',
                style: textStyle.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 女优界面轮播取样（纯函数，可单测）：名单前 240 位里
/// localId>0、非伪演员（素人等归属桶）、有入库作品的，
/// 每小时确定性取 8 位（同小时稳定、跨小时换批）。
List<ActressPerson> actressAvatarStripSample(
  List<ActressPerson> persons, {
  DateTime? now,
}) {
  final pool = [
    for (final person in persons.take(240))
      if (person.localId > 0 &&
          person.displayWorks > 0 &&
          !actressPseudoNames.contains(person.displayName))
        person,
  ];
  // 有头像的优先入池；不足 8 位再用无头像的补（头像入口
  // 按名还有 JavDB/潮流兜底，补位不至于整卡空白）。
  final withAvatar = [
    for (final p in pool)
      if (p.avatarUrl.isNotEmpty) p,
  ];
  final picked = hourlySample(
    withAvatar,
    8,
    now: now,
    salt: 'actress-avatar-strip',
  );
  if (picked.length >= 8) return picked;
  final rest = [
    for (final p in pool)
      if (p.avatarUrl.isEmpty) p,
  ];
  return [
    ...picked,
    ...hourlySample(
      rest,
      8 - picked.length,
      now: now,
      salt: 'actress-avatar-strip-rest',
    ),
  ];
}
