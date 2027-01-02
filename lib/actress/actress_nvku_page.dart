import 'dart:async';

import 'package:flutter/material.dart';

import '../widgets/film_strip/film_strip_preview.dart';
import '../widgets/film_strip/hourly_rotation.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'actress_adapter_repository.dart';
import 'actress_adapter_store.dart';
import 'actress_adapter_models.dart';
import 'actress_adapter_player.dart';
import 'actress_av_style.dart';
import 'actress_avatar.dart';
import 'actress_database.dart';
import 'actress_db_manage_page.dart';
import 'actress_db_market.dart';
import 'actress_db_source.dart';
import 'import_job_service.dart';
import 'actress_film_library.dart';
import 'actress_list_page.dart';
import 'actress_local_db_page.dart';
import 'actress_magnet_enrich.dart';
import 'actress_magnet_import.dart';
import 'actress_mjv_mapping.dart';
import 'actress_models.dart';
import 'actress_nvku_cache.dart';
import 'actress_py_bridge.dart' show ActressPyBridge;
import 'actress_jav_ranking_page.dart';
import 'actress_javbus_web.dart' show isDirtyActressTag;
import 'javdb_actress_merge.dart';
import 'actress_json_fallback.dart' show normalizeActressJsonName;
import 'missav_categories.dart';
import 'mounted_library.dart';
import 'mounted_library_detail_page.dart';
import 'javdb_api.dart';
import 'javdb_view.dart';
import 'whos_fallback.dart';
import 'whos_local_library.dart';

/// 女优库（2026-11-21 用户令：模块区域 UI 改用 nvku 那套网页的样式，
/// 在线站与本地数据库同一套分类与标签索引）。
///
/// 版式照 nvku-8m2c 的网页来：深色底 + 顶栏品牌/条数徽标 + 搜索框 +
/// 底部三个页签（首页 / 女优 / 本地数据库）。数据两条腿：
/// - 在线：nvku 内置源（32 万条、有码/无码/4K/其它），分类与条数取自
///   站点自己的 meta；
/// - 本地：用户本地 whos 库 + 用户视频库（MYTV/db），分类/厂牌标签与
///   数据库同一口径，在线取不到内容时自动降级到本地，不留白屏。
/// 「女优」页签就是原来的女优库列表页（本地库名册 + 站点筛选 +
/// 同步/现爬都在那边），这里只换外壳，不重做数据层。
///
/// 2026-11-26 用户令收口：演员库就用这套原生界面（合并网页
/// 路线作废、入口改回本页）；底部导航删掉「分类」一项（原分类
/// 页签打开的是类型文件夹视图，随该项一并撤下，见本批报告）。
/// 在线 who's 仍走 py 版 who's 源链，不走网页抓取。
///
/// 2026-11-29 合并令收口：顶部源切换条（女优库/123AV/PH）已
/// 撤——四站点合并后只有一张脸，123AV/PH 的独立在线视图随
/// 之撤下（actress_online_view.dart 本体留置、无入口）；首页
/// 作品流合并 JavDB（主流在前、JavDB 独有接后、卡片不带
/// 来源角标）；分类行按 123AV 的分类集与顺序排，有码/无码
/// 按 123AV 关联口径归属（见 _allCategories 与影视库的关联
/// 谓词）。
///
/// 2026-11-29 下午再定版（用户令，取代上一段的分类口径）：
/// 分类全部改按 MissAV 站点分类为唯一框架——分类行只出
/// MissAV 框架（见 missav_categories.dart），数据库自有分
/// 类用名称模糊匹配归类进 MissAV 分类、不单独成行；数据
/// 以数据库为本体（本地库作品是作品流主体），MissAV 作为
/// 第三家合并源补进对应分类（本地翻完接 MissAV 在线同类
/// 作品、番号去重），JavDB 对应段保留在无码流出与时间轴
/// 分类上；「标签」维度当时整维撤除（入口与筛选面都不
/// 留），2026-12-21 用户再令把数据库标签更新到首页分类
/// 里的「类型」上：点类型当前页摆标签、点标签当前页出
/// 视频列表卡片不跳转（见 _genreTagCards）；
/// 顶部「当前库：…」标识行不再显示；分类胶囊不带计数。
/// 此前分类点不动列表的根因也在这里修掉：旧框架里库分类
/// （main:/brand:）先问在线 who's 目录，蜘蛛对不认识的分
/// 类 id 静默回落最新列表、非空就直接当结果返回，本地按
/// 分类筛库的路永远轮不到——新框架分类一律本地库先行，
/// 在线段只作尾段补充。

/// 尾段链种类（首页作品流本地主流翻完后接的合并段）：
/// - [missavOnly]：只接在线同分类一段；
/// - [missavThenJavdbLatest]：时间轴分类——在线同类在
///   前、JavDB 最新作品接后；
/// - [missavThenJavdbUncensored]：无码流出——在线无码
///   流出在前、JavDB 无码分类接后（上一批 JavDB 对应类
///   的接法保留）；
/// 在线第一段的供数方自 2026-11-30 演员库站点更新批起
/// 按映射分工：映射得上的分类先 MJV、取空/失败回落
/// MissAV（见 _fetchPrimaryStagePage 与 actress_mjv_
/// mapping.dart），映射不上的与索引类照旧 MissAV。枚举
/// 名沿用 missav 前缀（链形不变、只换第一段供数方）。
/// - [none]：不挂尾段（搜索态、索引型分类）。
enum _TailKind {
  none,
  missavOnly,
  missavThenJavdbLatest,
  missavThenJavdbUncensored,

  /// 索引型分类（类型/发行商）：站内是索引页、本地映射恒
  /// 空，整段就是 MissAV 在线索引本身（文件夹条目下钻到
  /// 作品列表，见 _drillId）——2026-11-30 10:56 口径「其
  /// 他分类本地取不到就在线补、不许空态」的落点。
  missavIndex,
}

class ActressNvkuPage extends StatefulWidget {
  const ActressNvkuPage({
    super.key,
    required this.repository,
    required this.store,
    this.database,
    this.showTitle = true,
    this.filmService,
    this.javdbClient,
    this.localLibrary,
    this.initialQuery = '',
    this.mountedWorksLoader,
    this.onlineDbAutoLoader,
    this.embedded = false,
  });

  /// 当前页内嵌形态（2026-12-16 用户令：点女优头像不跳转、
  /// 当前页看作品）：宿主已摆返回行，本页藏顶栏搜索行/入口
  /// 行/在线库条，只出作品流（initialQuery 按名搜作品）。
  final bool embedded;

  final AppRepository repository;
  final LocalStore store;
  final ActressDatabase? database;

  /// 历史参数：原控制顶栏「库名标题行」显隐；标题行已按
  /// 2026-12-01 用户令整行删除，本参数保留兼容既有调用方、
  /// 不再生效（顶栏恒只出搜索行）。
  final bool showTitle;

  /// 影视库服务（标签读库用）：不传时页内自己建一个
  /// （绑 MYTV/db 的库）；测试可注入假服务，不碰真库。
  final FilmLibraryService? filmService;

  /// JavDB 接口（首页作品流的 JavDB 合并段取数用）：不传时
  /// 页内自己建一个；测试可注入假实现，不碰真网。
  final JavdbApiClient? javdbClient;

  /// 本地库（作品流的本地主体取数用）：不传时用全局单例；
  /// 测试可注入现成条目建的库，不碰真库。
  final WhosLocalLibrary? localLibrary;

  /// 进页预置搜索词（搜索页「更多作品」等外部落点用）：非空
  /// 时搜索框与作品流进页即按它搜（整搬批切片 4 接线，代
  /// 替退役原生页的 initialSearchQuery）。
  final String initialQuery;

  /// 挂载汇总取数（测试注入口）：缺省走
  /// [fetchMountedWorks]（真挂载登记表）。
  final Future<List<({MountedLibraryEntry entry, MountedLibraryItem item})>>
  Function({MissavCategory? missavCategory, String categoryName, String query})?
  mountedWorksLoader;

  /// 在线数据库自动加载（2026-12-15 用户令：不用导入）：
  /// 测试注入假件；生产不传走 [ActressDbOnlineAutoLoad.ensure]，
  /// 且只在生产形态（没注入 database/localLibrary/filmService）
  /// 时自动跑，单测注入假库时不碰真网。
  final Future<ActressDbOnlineAutoResult> Function({bool force})?
  onlineDbAutoLoader;

  @override
  State<ActressNvkuPage> createState() => _ActressNvkuPageState();
}

/// 分类名去尾数：“有码 · 251867”→“有码”；没尾数原样返回。
/// 尾数不是数字时也原样返回（名字里本来就带“ · ”的不误伤）。
String cleanNvkuCategoryName(String name) {
  final index = name.lastIndexOf(' · ');
  if (index <= 0) return name.trim();
  final tail = name.substring(index + 3).trim();
  if (tail.isEmpty || int.tryParse(tail) == null) return name.trim();
  return name.substring(0, index).trim();
}

class _ActressNvkuPageState extends State<ActressNvkuPage>
    with WidgetsBindingObserver {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  var _tab = 0;

  /// 本地数据库页签登记的顶栏动作件（分类图标＋⋮ 菜单，
  /// 2026-12-12 用户令删「全部分类」行后挪搜索框一侧）：
  /// 只在本地数据库页签摆出来，其余页签不占位。
  final _localDbTopBarActions = ValueNotifier<List<Widget>>(const []);
  // 合并视图（2026-11-29 用户令）：顶部三段源条（女优库/
  // 123AV/PH）已撤——合并后只有一张脸，不再有按来源切换的
  // 入口；123AV/PH 的独立在线视图随源条一并撤下（它们在详
  // 情页跨站搜线里的供数角色不动，见 actress_online_sources
  // 的解析器）。首页作品流 = 主流（在线 who's＋本地库）在前
  // ＋JavDB 独有作品接后（见 _loadWorks 的合并段状态）。

  /// 库代次：管理页导入/换库回来后 +1，女优列表页换 key 重
  /// 建重读（见 _actressTab 的 key 与 _openDbManagePage）。
  var _dbEpoch = 0;
  var _query = '';

  /// 在线数据库自动加载状态条：加载中/失败才摆，成功短暂
  /// 提示后收起；已是最新版/自导入库不摆（无感）。
  var _onlineDbAutoRunning = false;
  String? _onlineDbAutoMessage;
  var _onlineDbAutoFailed = false;

  /// 自导入库且在线有新版：状态条摆「更新」钮一键换在线版。
  var _onlineDbCustomUpdateAvailable = false;

  var _category = 'missav:release';

  /// 「类型」类别的数据库标签（2026-12-21 用户令「演员库
  /// 首页那些分类里有个类别把标签更新上去」「点击标签类
  /// 别是视频列表卡片不跳转页面」）：点类型当前页摆库里
  /// 标签（脏标签清洗、按作品数倒序），点标签当前页出该
  /// 标签的视频列表卡片、不推新页；库里没标签才回落原
  /// MissAV 在线类型索引。[_genreTag] 空 = 还没选标签。
  var _genreTags = const <(String, int)>[];
  var _genreTagsLoaded = false;
  Future<void>? _genreTagsLoading;
  var _genreTag = '';

  /// 标签卡代表作品封面（2026-12-21 用户令标签改女优库
  /// 那种卡片列表带作品）：标签名 → 代表作品封面+标题，
  /// 标签读到后异步补齐，补到前卡片先摆占位不挡列表。
  var _genreTagCovers = const <String, ({String cover, String title})>{};

  bool get _isGenresCategory =>
      _category == 'missav:genres' && _query.isEmpty && _drillId == null;

  /// 「最近更新」混合显示（2026-12-21 用户令「把演员库
  /// 首页那个最近更新分类显示本地数据库最近合并过来的和
  /// 站点在线混合显示出来」）：本地段取最近合并的作品
  /// （见 _fetchLocalPage 的 recentMergedFirst），与站点
  /// 在线段（MJV 每日更新→MissAV→JavDB 最新尾段链）逐
  /// 张交错摆，不再本地整段排完才接在线。只认最近更新
  /// 本类，搜索/下钻/新作上市不混（口径不变）。
  bool get _isRecentMixed =>
      _category == 'missav:new' && _query.isEmpty && _drillId == null;

  var _works = <Drama>[];
  var _page = 1;
  var _hasMore = true;
  var _loading = false;
  var _loadingMore = false;
  var _offline = false;
  var _generation = 0;

  /// 合并段（尾段链）状态（2026-11-29 合并令）：主流翻完
  /// （单页不满一页）才轮到尾段；尾段按分类分两种链（见
  /// [_tailKind]）：最新/全部/最近添加接 JavDB 最新作品；
  /// 有码/无码（123 关联融合项）先接 123AV 对应分类、再接
  /// JavDB 对应分类。[_tailStage] 是链上第几段、[_tailPage]
  /// 是段内下一页、[_tailDone] 表示整条链已取空或取数失败
  /// （失败不挡主流、按取空收尾）；[_shownCodes] 是已摆出
  /// 作品的归一番号集合，各段都按它去重（同番号只出排在
  /// 前面那份）。随每次 reset（换分类/换搜词/刷新）清零。
  JavdbApiClient? _javdbClient;
  var _tailStage = 0;
  var _tailPage = 1;
  var _tailDone = false;

  /// 尾段第一段的 MJV 回落旗（2026-11-30 演员库站点更新
  /// 批）：映射得上的分类第一段先问 MJV，第一页取空/失败
  /// 就置此旗、本次浏览整段改走 MissAV（见
  /// _fetchPrimaryStagePage）。随每次 reset 清零、不落盘
  /// （缓存恢复后续翻时 MJV 会再试一次，无害）。
  var _tailMjvFellBack = false;

  /// 正在取尾段的代际（null=没在取）：旧代际取数在飞时
  /// 新代际照常能取自己的尾段，旧回包只丢弃、不许占位
  /// 挡住新分类首屏在线段（跨代际污染定根之一）。
  int? _tailFetchingGen;
  var _primaryDone = false;
  final _shownCodes = <String>{};

  /// 当前库分类 → MissAV 框架的映射（分类取数时按当前库
  /// 的主分类/厂牌清单现算，换库重算）：点开一个 MissAV
  /// 分类时，本地主体就是映射到该类的库作品。
  /// 当前库实有的黄色仓库 8 子分类行（2026-12-13 用户令：
  /// 合库分类直接摆分类行尾带条数，老库没有不摆空类）。
  var _hsckCats = const <CatalogCategory>[];

  /// 当前库实有的数据库标签/分类首页分类行（2026-12-21
  /// 用户截图令按数据库标签和分类新增截图分类，见
  /// [dbHomeCategoryRow]）。
  var _dbCats = const <CatalogCategory>[];

  var _mapping = const MissavMapping(
    mainsByTid: {},
    brandsByTid: {},
    unmatchedMains: [],
    unmatchedBrands: [],
  );

  /// 女优入口框头像轮播（2026-11-29 用户令）：人气合并
  /// 名单（本地榜 + JavDB 榜）前十里有真
  /// 头像的女优（名字 + 头像地址）；取不到就为空，入口框
  /// 回落人像图标。「素人」这类占位名与没真头像的一律不
  /// 进轮播（见 _loadRankAvatars）。每张的实际加载走共用
  /// 多地址入口（[ActressAvatarImage]，按名还有 JavDB/潮
  /// 流兜底），单个地址死了不等于这张没头像。
  var _rankAvatars = <({String name, String url})>[];

  /// 挂载汇总（2026-11-30 追加令三）：挂载库作品转成的
  /// Drama（source='mounted'）按 sourceId 记回查表，点
  /// 卡时还原挂载条目落挂载详情（播放走它自己的链接）。
  /// Drama.description 暂存挂载条目的原始播放字段——落盘
  /// 缓存恢复时凭它重建条目（卡面不显示 description）。
  final _mountedById =
      <String, ({MountedLibraryEntry entry, MountedLibraryItem item})>{};

  /// 当前分类的尾段链种类：只在默认浏览态（无搜词）挂，
  /// 搜索态维持主流原样。索引型分类（发行商）本地恒空，
  /// 整段挂 MissAV 在线索引（missavIndex）；「类型」自
  /// 2026-12-21 起先摆数据库标签、点标签当前页出卡，库
  /// 里没标签才回落在线类型索引；下钻态（已点进某个索引
  /// 条目）不挂尾段、下钻流自成主流。
  _TailKind get _tailKind {
    if (_query.isNotEmpty) return _TailKind.none;
    if (_drillId != null) return _TailKind.none;
    final category = missavCategoryOf(_category);
    if (category == null) return _TailKind.none;
    if (category.tid == 'genres') {
      return _genreTagsLoaded && _genreTags.isEmpty && _genreTag.isEmpty
          ? _TailKind.missavIndex
          : _TailKind.none;
    }
    if (kMissavIndexTids.contains(category.tid)) {
      return _TailKind.missavIndex;
    }
    if (kMissavTimeTids.contains(category.tid)) {
      return _TailKind.missavThenJavdbLatest;
    }
    if (category.tid == 'uncensored-leak') {
      return _TailKind.missavThenJavdbUncensored;
    }
    return _TailKind.missavOnly;
  }

  /// 索引分类下钻态：点开类型/发行商索引里的一个条目后，
  /// 作品流改走该条目的在线作品列表（条目网址作目录参数，
  /// 蜘蛛再问一次即回作品）；null = 未下钻。分类切换/搜索
  /// 时清掉（见 _setCategory 与 _submitSearch）。
  String? _drillId;
  String _drillName = '';

  bool get _mergeEligible => _tailKind != _TailKind.none;

  /// 本地库（作品流本地主体）：注入优先，没注入用全局单例。
  WhosLocalLibrary get _localLibrary =>
      widget.localLibrary ?? WhosLocalLibrary.shared;

  /// 影视库服务（标签读库）：注入的直接用，没注入的页内建
  /// 一个（绑 MYTV/db 的库）；[_ownsFilmService] 为真时退出关掉。
  FilmLibraryService? _filmService;
  var _ownsFilmService = false;
  Future<void>? _filmLibraryLoading;
  var _filmLibraryOpened = false;

  /// 当前库文件指纹（路径 + mtime + 大小，见 [NvkuEntryCache.dbStamp]）：
  /// 文件夹/标签/分类缓存的 key 成分，库文件一变就自然失效、重查。
  /// [_loadFilmLibrary] 开库后记下；开库失败时为空，缓存只按路径分。
  var _dbStamp = '';

  /// 作品缓存 scope 备忘（2026-11-30 列表缓存令）：库指纹
  /// ＋挂载集合戳，页实例内第一次算好后全程用同一个——保
  /// 证读写同 key（_dbStamp 在 _loadFilmLibrary 后才到位，
  /// 不备忘会出现同页两套 key）。库真变了走 _boot
  /// (refresh: true) 全清，不靠 scope 换代。
  String? _worksScope;
  var _mountsStamp = '';

  Future<String> _loadMountsStamp() async {
    try {
      final entries = await MountedLibraryStore.instance.load();
      return [
        for (final e in entries) '${e.path}|${e.sizeBytes}|${e.mountedAtMs}',
      ].join(';');
    } catch (_) {
      return '';
    }
  }

  Future<String>? _mountsStampFuture;

  Future<String> _cacheScope() async {
    final memo = _worksScope;
    if (memo != null) return memo;
    // 挂载戳走平台通道（应用文档目录）：真机毫秒级回，
    // 但首屏取数不能被它拖住——300ms 没回就按无挂载戳
    // 算（挂载增删的失效另有管理页返回全清兜底）。
    _mountsStamp = await (_mountsStampFuture ??= _loadMountsStamp()).timeout(
      const Duration(milliseconds: 300),
      onTimeout: () => '',
    );
    // v2:148补丁1首屏接MissAV在线段,旧缓存纯本地首屏须失效,否则存量机永远只见本地库
    // v3:尾段取数失败曾被当取空整链判死并落盘(tailDone=true),存量缓存须失效重取在线段
    // v4:库分类(main:)首屏曾被挂载段整库混排污染(国产视频混日本有码),存量缓存须失效重取
    // v5:人妻斩/一本道/东京热等厂商分类本地段曾恒空、首屏
    // 缓存只有在线段(2026-12-21用户令分开显示本地在线都要),
    // 厂商证据本地取数上线后存量缓存须失效重取本地+在线
    // v6:「类型」类别改摆数据库标签(2026-12-21用户令把
    // 标签更新上去/点标签当前页出卡),旧缓存里存的是在线
    // 类型索引文件夹,存量缓存须失效重取
    // v7:「最近更新」改本地最近合并+站点在线混合显示
    // (2026-12-21用户令),旧缓存里存的是本地番号序整段
    // +在线沉底的分段首屏,存量缓存须失效重取混合首屏
    // v8:最近合并来源改非静态来源自动认+按来源轮转交错
    // (2026-12-22用户令每次合并新增都要在最近更新体现,
    // 瑟瑟漏名单整批看不见),旧缓存首屏没有瑟瑟等新合
    // 并来源,存量缓存须失效重取
    return _worksScope = 'v8|$_dbStamp|$_mountsStamp';
  }

  /// 把当前首屏（主流＋已接尾段）连分页状态落进缓存。
  /// 空结果不落盘：取数失败/真空都不能把空屏钉进缓存，
  /// 否则下次打开命中空缓存、重试也绕不出去。
  void _persistWorksScreen() {
    if (_drillId != null) return;
    // 「类型」标签态不落首屏缓存：缓存 key 没有选中标签，
    // 落了会把某标签的卡串给没选标签/别的标签。
    if (_isGenresCategory) return;
    if (_works.isEmpty) return;
    NvkuEntryCache.putWorksFirstPage(
      _category,
      _query,
      scope: _worksScope ?? '',
      rows: List.of(_works),
      hasMore: _hasMore,
      tailStage: _tailStage,
      tailPage: _tailPage,
      tailDone: _tailDone,
      primaryDone: _primaryDone,
      shownCodes: _shownCodes.toList(),
    );
  }

  /// 女优 tab 是不是已经打开过（2026-11-24 进库不重载）：页签
  /// 用 IndexedStack 常驻，列表页状态才不会在切走时被释放；但
  /// 列表页首次构建就会跑它的 _bootstrap（开库、读分类、读第一页），
  /// 不能在进库首页时就替用户提前跑——第一次点到女优 tab 时才建，
  /// 建好后常驻、再切回来不再重跑。
  var _actressTabVisited = false;

  /// 本地数据库页签同理（2026-12-04 本页内切换令）：第一次
  /// 点到才建（建时才读挂载登记、开库），建好后常驻。
  var _localDbVisited = false;

  /// 女优榜单页签同理（2026-12-21 用户令点击榜单不跳转
  /// 页面）：第一次点到才建，建好后常驻当前页下方。
  var _rankingVisited = false;

  /// 2026榜单与女优榜单合并（2026-12-31 用户令）：入口行不再
  /// 单列2026榜单件，点女优榜单直达榜单页签首位2026年子榜，
  /// 与女优榜/作品榜并列可见。tabRequest 每次点入口递增。
  var _rankingInitialTab = 0;
  var _rankingTabRequest = 0;

  /// 女优名单页报上来的左上角信息（2026-11-29 版式令）：
  /// 「演员库/人数 + 地球站点筛选」摆进本页搜索框那一行的
  /// 左侧，只在女优 tab 显示；名单页没建/已销毁时为空。
  ActressLeadingInfo? _actressLeading;

  /// 女优名单页报上来的设置弹窗打开函数（2026-11-29 去
  /// 重令）：本页齿轮弹层里并作「导入数据库」一行，名单
  /// 页性别行不再另摆齿轮；名单页没建时为空（那行不出）。
  VoidCallback? _actressSettingsOpener;

  void _onActressLeadingChanged(ActressLeadingInfo? info) {
    if (!mounted) return;
    setState(() => _actressLeading = info);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.initialQuery.trim().isNotEmpty) {
      _query = widget.initialQuery.trim();
      _search.text = widget.initialQuery.trim();
    }
    _scroll.addListener(_onScroll);
    // 磁力补全回来后重建列表，卡片原地带上封面/标题（见
    // _workCard 的补全覆盖层）。
    MagnetEnrichService.instance.addListener(_onMagnetEnrich);
    // 挂载/导入库实时更新（2026-12-12 用户令）：从「我的」
    // 数据库管理添加/取消挂载、导入激活/删除后，本页保活
    // 在 IndexedStack 里也要立即认——订阅两处 revision，
    // 防抖合并后清作品缓存 scope 备忘并全量重查（挂载作
    // 品并入总流、本地数据库页自带订阅另行刷新）。
    MountedLibraryStore.instance.revision.addListener(_onMountsChanged);
    ActressDbSource.instance.revision.addListener(_onLibrarySourceChanged);
    _filmService = widget.filmService;
    _ownsFilmService = _filmService == null;
    if (_filmService == null) {
      _filmService = FilmLibraryService(
        database: widget.database ?? SqfliteActressDatabase.instance,
      );
    }
    unawaited(_boot());
    // 在线数据库自动加载（2026-12-15 用户令：不用导入）：
    // 进演员库就查——没库自动下载激活、在线版有新版自动
    // 更新、自导入库不覆盖。激活后 revision 监听自动刷新
    // 本页（_onLibrarySourceChanged），不用手动重进。
    final productionShape =
        widget.database == null &&
        widget.localLibrary == null &&
        widget.filmService == null;
    if (widget.onlineDbAutoLoader != null || productionShape) {
      unawaited(_ensureOnlineDb());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回前台再查在线库（2027-01-02 没自动更新修复）：本页
    // 保活在 IndexedStack，initState 只跑一次，合并推送后
    // 切回来不查就永远停在旧库；节流在 ensure 内（15分钟）。
    if (state == AppLifecycleState.resumed) {
      unawaited(_ensureOnlineDb());
    }
  }

  Future<void> _ensureOnlineDb({
    bool force = false,
    bool overrideCustom = false,
  }) async {
    if (_onlineDbAutoRunning) return;
    // 导入任务已在跑（切后台回来）：只接续显示进度，不再
    // 发起新一轮检查/下载，进度不重来。
    if (ImportJobService.instance.isRunning) {
      setState(() {
        _onlineDbAutoRunning = true;
        _onlineDbAutoFailed = false;
        _onlineDbAutoMessage = '正在导入数据库，切后台也会继续…';
      });
      void onJob() {
        if (ImportJobService.instance.isRunning || !mounted) return;
        ImportJobService.instance.state.removeListener(onJob);
        setState(() {
          _onlineDbAutoRunning = false;
          _onlineDbAutoMessage = null;
        });
        _scheduleLibraryRefresh(sourceChanged: true);
      }

      ImportJobService.instance.state.addListener(onJob);
      return;
    }
    setState(() {
      _onlineDbAutoRunning = true;
      _onlineDbAutoFailed = false;
      _onlineDbAutoMessage = '正在加载在线数据库，不用导入…';
    });
    final loader = widget.onlineDbAutoLoader;
    final result = loader != null
        ? await loader(force: force)
        : await ActressDbOnlineAutoLoad.ensure(
            force: force,
            overrideCustom: overrideCustom,
          );
    if (!mounted) return;
    switch (result.outcome) {
      case ActressDbOnlineAutoOutcome.alreadyCurrent:
      case ActressDbOnlineAutoOutcome.remoteOnly:
        setState(() {
          _onlineDbAutoRunning = false;
          _onlineDbAutoMessage = null;
          _onlineDbCustomUpdateAvailable = false;
        });
      case ActressDbOnlineAutoOutcome.customKept:
        setState(() {
          _onlineDbAutoRunning = false;
          _onlineDbAutoFailed = false;
          _onlineDbAutoMessage = result.message.isEmpty
              ? null
              : result.message;
          _onlineDbCustomUpdateAvailable = result.message.isNotEmpty;
        });
      case ActressDbOnlineAutoOutcome.loaded:
      case ActressDbOnlineAutoOutcome.updated:
        // 加载完立即更新显示（2026-12-15 用户报：加载完没
        // 有立即加载出来、小退重进才好）：不只靠 revision
        // 监听（通知可能赶在主连接重读前、或本页进页首查
        // 已落超时/空态），自动加载一落终局就显式排一轮
        // 全量刷新（代次 bump 女优/本地页签换 key 重读）。
        _scheduleLibraryRefresh(sourceChanged: true);
        setState(() {
          _onlineDbAutoRunning = false;
          _onlineDbAutoMessage = result.message;
        });
        Timer(const Duration(seconds: 4), () {
          if (mounted && !_onlineDbAutoRunning) {
            setState(() => _onlineDbAutoMessage = null);
          }
        });
      case ActressDbOnlineAutoOutcome.unavailable:
      case ActressDbOnlineAutoOutcome.blocked:
      case ActressDbOnlineAutoOutcome.failed:
      case ActressDbOnlineAutoOutcome.busy:
        setState(() {
          _onlineDbAutoRunning = false;
          _onlineDbAutoFailed =
              result.outcome != ActressDbOnlineAutoOutcome.busy;
          _onlineDbAutoMessage = result.message;
        });
    }
  }

  /// 在线数据库自动加载状态条（顶栏下）：进度走导入任务机
  /// 的实时状态，失败带重试（force 跳过节流）。
  Widget _onlineDbAutoStrip() {
    final message = _onlineDbAutoMessage;
    if (message == null) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('nvku-online-db-auto'),
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: AvStyle.fieldFill,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(
            _onlineDbAutoFailed
                ? Icons.cloud_off_rounded
                : Icons.cloud_download_rounded,
            size: 16,
            color: AvStyle.accent,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: AvStyle.text),
                ),
                if (_onlineDbAutoRunning)
                  ValueListenableBuilder<ImportJobState>(
                    valueListenable: ImportJobService.instance.state,
                    builder: (context, job, _) {
                      final progress = job.progress;
                      if (!job.running || progress == null) {
                        return const SizedBox.shrink();
                      }
                      // 真实进度（2027-01-02 卡十几分钟修复）：
                      // 阶段名+已下字节上屏，总量未知走不确定
                      // 条，不再一条假满/假空进度看不出死活。
                      final detail = progress.kind == 'download'
                          ? '${progress.phaseLabel} '
                                '${(progress.statements / 1048576).toStringAsFixed(1)} MB'
                          : progress.phaseLabel;
                      return Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              detail,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: AvStyle.dim,
                              ),
                            ),
                            const SizedBox(height: 3),
                            LinearProgressIndicator(
                              value: progress.fraction > 0
                                  ? progress.fraction.clamp(0, 1).toDouble()
                                  : null,
                              minHeight: 3,
                            ),
                          ],
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
          if (_onlineDbAutoFailed)
            TextButton(
              key: const ValueKey('nvku-online-db-retry'),
              onPressed: () => unawaited(_ensureOnlineDb(force: true)),
              child: const Text('重试', style: TextStyle(fontSize: 12)),
            ),
          if (_onlineDbCustomUpdateAvailable && !_onlineDbAutoRunning)
            TextButton(
              key: const ValueKey('nvku-online-db-update-custom'),
              onPressed: () => unawaited(
                _ensureOnlineDb(force: true, overrideCustom: true),
              ),
              child: const Text('更新', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    MagnetEnrichService.instance.removeListener(_onMagnetEnrich);
    MountedLibraryStore.instance.revision.removeListener(_onMountsChanged);
    ActressDbSource.instance.revision.removeListener(_onLibrarySourceChanged);
    _libraryChangeDebounce?.cancel();
    _scroll.dispose();
    _search.dispose();
    _localDbTopBarActions.dispose();
    final service = _filmService;
    _filmService = null;
    if (_ownsFilmService && service != null) {
      unawaited(service.close());
    }
    super.dispose();
  }

  Timer? _libraryChangeDebounce;
  var _librarySourceChangedPending = false;

  void _onMountsChanged() => _scheduleLibraryRefresh(sourceChanged: false);

  void _onLibrarySourceChanged() =>
      _scheduleLibraryRefresh(sourceChanged: true);

  /// 库变更防抖刷新：管理页里连着几步操作（导入＋激活等）
  /// 只重查一轮。导入库变了还要 bump 代次让女优列表/本地
  /// 数据库页换 key 重读；只挂载变了不动代次（本地页自带
  /// 订阅刷新），只重查作品流让挂载作品并入/退出总流。
  void _scheduleLibraryRefresh({required bool sourceChanged}) {
    if (sourceChanged) _librarySourceChangedPending = true;
    _libraryChangeDebounce?.cancel();
    _libraryChangeDebounce = Timer(const Duration(milliseconds: 600), () {
      if (!mounted) return;
      final bumpEpoch = _librarySourceChangedPending;
      _librarySourceChangedPending = false;
      // 作品缓存 scope 备忘含挂载戳：清掉重算，新挂载的
      // 作品才进得了总流、取消的才退得出去。
      _worksScope = null;
      _mountsStampFuture = null;
      if (bumpEpoch) setState(() => _dbEpoch++);
      unawaited(_refreshAfterLibraryChange(resetLocalLibrary: bumpEpoch));
    });
  }

  /// 库变更后的全量刷新：导入库换动时先重置本地库单例
  /// （它加载过一次就恒认旧模式：没库时内置索引顶上、
  /// 数据库加载完作品流仍吃内置索引，2026-12-15 立即
  /// 更新定根），再走 _boot(refresh) 重查作品/分类。
  /// 测试注入的 localLibrary 不重置（假库数据不在文件里）。
  Future<void> _refreshAfterLibraryChange({
    required bool resetLocalLibrary,
  }) async {
    if (resetLocalLibrary && widget.localLibrary == null) {
      await WhosLocalLibrary.shared.resetForReload();
      if (!mounted) return;
    }
    await _boot(refresh: true);
  }

  Future<void> _boot({bool refresh = false}) async {
    // 手动刷新（下拉刷新、顶栏刷新钮）才清会话缓存、重查全部；
    // 平常进库走缓存（见 [NvkuEntryCache]），第二次进不再全量重查。
    if (refresh) {
      NvkuEntryCache.clear();
      // 库可能已换：影视库重开、类型标签重读（选中标签
      // 保留，取数时按新库重筛）。
      _filmLibraryOpened = false;
      _filmLibraryLoading = null;
      _genreTagsLoaded = false;
      _genreTagsLoading = null;
      _genreTags = const [];
      _genreTagCovers = const {};
    }
    // 作品首屏先行（2026-11-29 用户令「最新上架要自动加载」）：
    // 此前首屏作品串行排在收藏、影视库开库、分类取数之后——
    // 分类首入要走蜘蛛取分类（真机上慢），作品请求迟迟发不
    // 出，这段时间 _loading 没置真、列表停在空态，看着像没
    // 加载，非要点分类胶囊（直接调 _loadWorks）才出。作品
    // 取数（站点目录＋本地兜底）不依赖那三步，进页面先发；
    // 库名标题、分类胶囊随后补齐，不挡列表。切
    // 库/导入完成回首页走的也是本方法（refresh），同理。
    await _loadWorks(reset: true);
    // 女优框头像轮播的数据（人气前十头像）：不挡首屏，
    // 回来后自己刷新入口行。
    unawaited(_loadRankAvatars());
    // 影视库随后开（库名标题要用）；库打不开时这里直接
    // 回空，不挡已出的作品列表。
    await _loadFilmLibrary();
    // 类型标签随后读（不挡首屏）：点「类型」时直接摆，
    // 没读完点进去取数路会等它（见 _ensureGenreTags）。
    unawaited(_ensureGenreTags());
    await _loadCategories();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 600) {
      unawaited(_loadWorks());
    }
  }

  Future<void> _loadCategories() async {
    // 本地先行（2026-11-29 真机失效定案）：MissAV 映射只
    // 依赖本地库清单（主分类＋厂牌），先算先落——此前串行
    // 先等在线站点目录（真机上慢/挂几十秒），映射迟迟不
    // 到位，那段时间点任何映射类都只有空列表。在线目录
    // 在本页只喂「离线」标记，放到最后慢慢来。
    // 进库不重载：本地/主分类清单在会话缓存里（按库文件
    // 指纹），命中直接用，不跑 GROUP BY。落盘份先读进来
    // （2026-12-15 加载慢：厂牌聚合全表扫不再每冷启重跑）。
    await NvkuEntryCache.ensureDiskLoaded();
    if (!mounted) return;
    var local = NvkuEntryCache.localCategories(_dbStamp);
    var mainCats = NvkuEntryCache.mainCategories(_dbStamp);
    if (local == null || mainCats == null) {
      final library = _localLibrary;
      final loaded = await library.ensureLoaded();
      local = loaded
          ? await whosLocalCategoriesAsync(library)
          : const <CatalogCategory>[];
      // 库里视频主分类（有码/无码/国产/4K…）：站点分类取不到时（站被挡）
      // 也能摆出全部主分类标签；站点已有的主分类不重复摆。
      final mains = loaded
          ? await library.mainCategoriesAsync()
          : const <({String name, int count})>[];
      mainCats = [
        for (final row in mains)
          CatalogCategory('main:${row.name}', '${row.name} · ${row.count}'),
      ];
      // 库没加载成时不许把空清单写进会话缓存：写了进程内
      // 后续一直命中空映射、整场假空（失败不缓存、下次重
      // 试，与凡人侧同型定案）。
      if (loaded) {
        NvkuEntryCache.putLocalCategories(_dbStamp, local);
        NvkuEntryCache.putMainCategories(_dbStamp, mainCats);
      }
    }
    if (!mounted) return;
    _applyCategories(local: local, mains: mainCats, offline: _offline);
    // 在线站点目录随后到，只更新离线标记，不重算映射。
    final siteCached = NvkuEntryCache.siteCategories(nvkuSourceId);
    if (siteCached != null) {
      if (siteCached.offline != _offline) {
        setState(() => _offline = siteCached.offline);
      }
      return;
    }
    try {
      final online = await widget.repository.categories(nvkuSourceId);
      NvkuEntryCache.putSiteCategories(
        nvkuSourceId,
        online,
        offline: online.isEmpty,
      );
      if (!mounted) return;
      if (online.isEmpty != _offline) {
        setState(() => _offline = online.isEmpty);
      }
    } catch (_) {
      NvkuEntryCache.putSiteCategories(nvkuSourceId, const [], offline: true);
      if (!mounted) return;
      if (!_offline) setState(() => _offline = true);
    }
  }

  /// 三份分类落到状态里（取数与缓存共用同一份落点，别各写一份）：
  /// 分类行只出 MissAV 框架（见 _allCategories），这里只把
  /// 当前库的主分类/厂牌清单换算成 MissAV 映射（点分类时
  /// 本地主体按映射取数）；选中分类不在框架里时回落到
  /// 「新作上市」，不留一个指不到的分类。
  void _applyCategories({
    required List<CatalogCategory> local,
    required List<CatalogCategory> mains,
    required bool offline,
  }) {
    final newMapping = _mappingFromCategories(mains: mains, locals: local);
    final changed = newMapping.signature != _mapping.signature;
    final mainRows = [
      for (final cat in mains)
        if (cat.id.startsWith('main:'))
          (
            name: cat.id.substring('main:'.length).trim(),
            count: _countOfName(cat.name),
          ),
    ];
    final hsckCats = hsckDbCategoryRow(mainRows);
    final dbCats = dbHomeCategoryRow(mainRows);
    setState(() {
      _offline = offline;
      _mapping = newMapping;
      _hsckCats = hsckCats;
      _dbCats = dbCats;
      if (_category.isEmpty ||
          (missavCategoryOf(_category) == null &&
              !hsckCats.any((cat) => cat.id == _category) &&
              !dbCats.any((cat) => cat.id == _category))) {
        _category = 'missav:release';
      }
    });
    if (!changed) return;
    // 映射实质变化（首次就绪/换库/兜底接管）：旧映射下缓
    // 存的作品第一页作废——里面可能是映射没就绪时的空页
    // 或只有在线尾段的页，不许再端出来冒充新映射结果。
    NvkuEntryCache.clearWorks();
    // 当前分类靠映射取本地作品时，列表按新映射自愈重刷：
    // 此前映射迟到/变化后只换 _mapping 不重查，用户正停
    // 在映射类上就一直看空列表、同类再点又是同 id 空转。
    // 时间轴/热门类不靠映射（总流/榜单），不触发。
    final category = missavCategoryOf(_category);
    if (((category != null &&
                !kMissavTimeTids.contains(category.tid) &&
                !kMissavHotTids.contains(category.tid)) ||
            _category.startsWith('main:') ||
            _category.startsWith('dbcat:')) &&
        _query.isEmpty) {
      unawaited(_loadWorks(reset: true));
    }
  }

  /// 展示名尾巴上的计数（「有码 · 251865」→ 251865；没尾
  /// 数回 0）：只作映射账目用，分类行不显示计数。
  static int _countOfName(String name) {
    final index = name.lastIndexOf(' · ');
    if (index <= 0) return 0;
    return int.tryParse(name.substring(index + 3).trim()) ?? 0;
  }

  /// 由分类清单现算 MissAV 映射：主分类名在 mains 的 id
  /// 里（main:<名>），厂牌键在 locals 的 id 里（brand:<键>），
  /// 计数在各自展示名尾巴上。
  MissavMapping _mappingFromCategories({
    required List<CatalogCategory> mains,
    required List<CatalogCategory> locals,
  }) {
    return buildMissavMapping(
      mains: [
        for (final cat in mains)
          if (cat.id.startsWith('main:'))
            (
              name: cat.id.substring('main:'.length).trim(),
              count: _countOfName(cat.name),
            ),
      ],
      brands: [
        for (final cat in locals)
          if (cat.id.startsWith('brand:'))
            (
              brand: cat.id.substring('brand:'.length).trim(),
              count: _countOfName(cat.name),
            ),
      ],
    );
  }

  /// 打开影视库服务并记下库文件指纹：库打不开（没绑库/文件
  /// 不存在）时不抛错、不挡后面的作品加载。（原先这里还顺
  /// 带取库文件名给顶栏标题用；标题行已按 2026-12-01 用户
  /// 令整行删除，库名不再有展示面，指纹逻辑保留。类型文件
  /// 夹视图已随底部「分类」页签撤下，2026-11-26 用户令，
  /// 本方法不再加载文件夹。）
  Future<void> _loadFilmLibrary() {
    if (_filmLibraryOpened) return Future.value();
    return _filmLibraryLoading ??= () async {
      final service = _filmService;
      if (service == null) {
        _filmLibraryOpened = true;
        return;
      }
      final result = await service.open();
      // 开库后记下库文件指纹：文件夹/标签/分类缓存的 key 成分，库文件
      // 一变（同步写库、用户换文件）缓存就自然失效、重查。
      _dbStamp = NvkuEntryCache.dbStamp(result.dbPath);
      _filmLibraryOpened = true;
    }();
  }

  /// 读数据库标签给「类型」类别（2026-12-21 用户令）：
  /// 走影视库 tags()（瘦身库 videos.tags 行内列聚合 /
  /// video_tag 表，同一口径），脏标签（日期码/时长/纯长
  /// 数字）清洗掉、按作品数倒序只摆前 120 个。读不到回
  /// 空清单并记已读——「类型」据此回落 MissAV 在线索引，
  /// 不留白页。换库刷新时 _boot(refresh) 清标记重读。
  Future<void> _ensureGenreTags() {
    if (_genreTagsLoaded) return Future.value();
    return _genreTagsLoading ??= () async {
      try {
        await _loadFilmLibrary();
        final service = _filmService;
        final result = service == null
            ? (key: '', values: const <(String, int)>[])
            : await service.tags();
        _genreTags = [
          for (final tag in result.values)
            if (tag.$1.trim().isNotEmpty && !isDirtyActressTag(tag.$1)) tag,
        ].take(120).toList();
      } catch (_) {
        _genreTags = const [];
      }
      _genreTagsLoaded = true;
      if (mounted && _isGenresCategory) setState(() {});
      // 标签卡代表作品封面随后补齐（不挡卡列表先出画）。
      if (_genreTags.isNotEmpty) {
        unawaited(_loadGenreTagCovers());
      }
    }();
  }

  Future<void> _loadGenreTagCovers() async {
    try {
      final service = _filmService;
      if (service == null) return;
      final covers = await service.tagWorkCovers([
        for (final tag in _genreTags) tag.$1,
      ]);
      if (!mounted || covers.isEmpty) return;
      setState(() => _genreTagCovers = covers);
    } catch (_) {
      // 封面补不到卡片走占位，不挡点标签进视频列表。
    }
  }

  /// 主流作品的番号登记（JavDB 合并段去重用）。
  void _registerCodes(Iterable<Drama> rows) {
    for (final drama in rows) {
      final code = actressCodeOfDrama(drama);
      if (code == null || code.isEmpty) continue;
      // 序号前缀兼容（2026-11-29）：等价键全登记，去重跨写法。
      _shownCodes.addAll(avCodeMatchKeys(code));
    }
  }

  /// 主流一页到手后的落账：登记番号、按页长更新主流翻完
  /// 标记、重算还有没有下一页（主流或 JavDB 段任一有都算有）。
  void _absorbPrimary(List<Drama> rows) {
    _registerCodes(rows);
    _primaryDone = rows.length < _pageSize;
  }

  bool _mergedHasMore(bool primaryHasMore) =>
      primaryHasMore || (_mergeEligible && !_tailDone);

  /// MissAV 在线取一段的一页：走仓库目录问 MissAV 站
  /// （内置 py 蜘蛛，分类 id 就是蜘蛛的 type_id），与
  /// JavDB 段同一条取数路。尾段链第一段的回落方（见
  /// [_fetchPrimaryStagePage]）。
  Future<(List<Drama>, bool, bool)> _fetchMissavStagePage(
    MissavCategory category,
    int page,
  ) async {
    // 直写真注册站 id（seed_missav）：裸 id 'missav' 靠
    // backing 兜底间接命中，全新装站点库没抽取完/名单兜底
    // 行路径空时兜底落空、在线段静默取空，用户只看见本地
    // 数据库（2026-12-17 用户报演员库首页 MissAV 打不开）。
    final result = await widget.repository.catalog(
      ActressPyBridge.missavSiteId,
      page: page,
      category: category.tid,
    );
    if (result.items.isEmpty) return (const <Drama>[], false, false);
    return (
      [
        for (final drama in result.items)
          if (!_isShown(drama)) drama,
      ],
      result.hasMore,
      false,
    );
  }

  /// MJV 在线取一段的一页（尾段链第一段的优先供数方，
  /// 2026-11-30 演员库站点更新批）：问潮流蜘蛛（站点 id
  /// 'chaoliu'）的 MJV 分类，[mjvTid] 是映射表
  /// （actress_mjv_mapping.dart）给的分类 id。回法与
  /// [_fetchMissavStagePage] 同形；取数失败在本层吞成取
  /// 空（调度方据空回落 MissAV，不让 MJV 的失败把整段
  /// 提前收尾）。
  Future<(List<Drama>, bool, bool)> _fetchMjvStagePage(
    int page,
    String mjvTid,
  ) async {
    try {
      final result = await widget.repository.catalog(
        ActressPyBridge.chaoliuSiteId,
        page: page,
        category: mjvTid,
      );
      if (result.items.isEmpty) return (const <Drama>[], false, false);
      return (
        [
          for (final drama in result.items)
            if (!_isShown(drama)) drama,
        ],
        result.hasMore,
        false,
      );
    } catch (_) {
      // 失败与真取空分开回：调度方据失败回落/重试，不许
      // 把一次网络失败当整段取空判死。
      return (const <Drama>[], false, true);
    }
  }

  /// 尾段链第一段的调度（2026-11-30 演员库站点更新批，
  /// 照火蚁现行换法）：当前分类能映射到 MJV 且本次浏览
  /// 还没回落时先问 MJV；MJV 第一页没出货（空或失败）置
  /// 回落旗、整段改走 MissAV；映射不上的分类直接走
  /// MissAV。后段（JavDB）不经这里、不受影响。
  Future<(List<Drama>, bool, bool)> _fetchPrimaryStagePage(
    MissavCategory category,
    int page,
    int generation,
  ) async {
    final mjvTid = mjvTailCategoryFor(category.tid);
    if (mjvTid != null && !_tailMjvFellBack) {
      if (page > 1) return _fetchMjvStagePage(page, mjvTid);
      final (rows, hasMore, _) = await _fetchMjvStagePage(page, mjvTid);
      if (rows.isNotEmpty) return (rows, hasMore, false);
      // MJV 第一页空/失败回落 MissAV；回落旗只在 MissAV
      // 真出货/真取空后才置——MissAV 也失败时下次重试还
      // 能再试 MJV，不把两边一次失败钉成整段判死。置旗
      // 只认当前代际，旧代际回包不许污染新分类状态。
      final missav = await _fetchMissavStagePage(category, page);
      if (!missav.$3 && generation == _generation) {
        _tailMjvFellBack = true;
      }
      return missav;
    }
    return _fetchMissavStagePage(category, page);
  }

  /// 尾段链取一段的一页（不改页面状态）：回 (作品, 本段是
  /// 否还有下一页, 是否取数失败)。失败与真取空必须分开：
  /// 失败不推进段/页、不判整链尽，调度方停在本段等下次
  /// 翻页/重开重试（此前失败吞成取空，整链判死还落盘，
  /// 在线段从此永远轮不到）。分类/链形由调用方在取数前
  /// 捕获传入，取数途中切分类不串到新分类。各段都按已
  /// 摆番号去重。
  Future<(List<Drama>, bool, bool)> _fetchTailStagePage(
    _TailKind kind,
    MissavCategory category,
    int stage,
    int page,
    int generation,
  ) async {
    try {
      switch (kind) {
        case _TailKind.missavOnly:
          return await _fetchPrimaryStagePage(category, page, generation);
        case _TailKind.missavIndex:
          final (rows, hasMore, failed) = await _fetchMissavStagePage(
            category,
            page,
          );
          return ([for (final d in rows) _asIndexEntry(d)], hasMore, failed);
        case _TailKind.missavThenJavdbLatest:
          if (stage == 0) {
            return await _fetchPrimaryStagePage(category, page, generation);
          }
          final client = _javdbClient ??=
              widget.javdbClient ?? JavdbApiClient();
          final movies = await client.latestMovies(page: page);
          if (movies.isEmpty) return (const <Drama>[], false, false);
          final fresh = javdbMoviesNotInLocal(movies, _shownCodes);
          return (
            [for (final movie in fresh) javdbMovieToDrama(movie)],
            true,
            false,
          );
        case _TailKind.missavThenJavdbUncensored:
          if (stage == 0) {
            return await _fetchPrimaryStagePage(category, page, generation);
          }
          // JavDB 对应分类（Go 核 JavDB 站的 uncensored
          // 分类，走仓库目录同一条路）：上一批给无码建的
          // JavDB 对应段保留，挂在无码流出名下。
          final result = await widget.repository.catalog(
            'javdb',
            page: page,
            category: 'uncensored',
          );
          if (result.items.isEmpty) return (const <Drama>[], false, false);
          return (
            [
              for (final drama in result.items)
                if (!_isShown(drama)) drama,
            ],
            result.hasMore,
            false,
          );
        case _TailKind.none:
          return (const <Drama>[], false, false);
      }
    } catch (_) {
      return (const <Drama>[], false, true);
    }
  }

  /// 索引条目再标记（2026-11-30 MissAV 三修①）：站点条
  /// 目模型没有文件夹标记，索引页（类型/发行商）回来的
  /// 子分类条目到页面时 kind 恒是 video——不补标记，点
  /// 卡会被当作品打开、落到无集数的死胡同，下钻永远触
  /// 发不了（真机「分类点开没有作品」的断链点）。口径：
  /// 索引语境里提不出番号的条目就是子分类文件夹（点开
  /// 下钻），带番号的是真作品、原样保留。
  Drama _asIndexEntry(Drama drama) {
    if (drama.isFolder) return drama;
    if (actressCodeOfDrama(drama) != null) return drama;
    return Drama(
      id: drama.id,
      source: drama.source,
      sourceId: drama.sourceId,
      title: drama.title,
      description: drama.description,
      cover: drama.cover,
      category: drama.category,
      kind: 'folder',
      folderId: drama.id,
      sourceLabel: drama.sourceLabel,
    );
  }

  /// 这部作品的番号是不是已经摆出来了（尾段去重判定）。
  bool _isShown(Drama drama) {
    final code = actressCodeOfDrama(drama);
    if (code == null || code.isEmpty) return false;
    return avCodeMatchKeys(code).any(_shownCodes.contains);
  }

  /// 尾段链取下一批：按段序取，单段真取空自动进下一段；
  /// 取数失败停在本段本页（不推进、不判尽、不落盘判死），
  /// 下次翻页/重开从同一点重试。一次最多试 4 页（防整页
  /// 都是已摆番号时空转）。回 (作品, 整链是否已尽)；状态
  /// （段/页/尽/已摆番号）只在代际仍是取数发起代际时才
  /// 落账——旧代际回包整批丢弃，绝不把旧分类的段位/番号
  /// 写进新分类（跨代际污染定根）。
  Future<(List<Drama>, bool)> _fetchTailBatch(int generation) async {
    final kind = _tailKind;
    final category = missavCategoryOf(_category);
    if (category == null || kind == _TailKind.none) {
      return (const <Drama>[], false);
    }
    final stageCount = switch (kind) {
      _TailKind.none => 0,
      _TailKind.missavOnly => 1,
      _TailKind.missavIndex => 1,
      _TailKind.missavThenJavdbLatest => 2,
      _TailKind.missavThenJavdbUncensored => 2,
    };
    var attempts = 0;
    while (attempts < 4) {
      attempts++;
      if (generation != _generation) return (const <Drama>[], false);
      if (_tailStage >= stageCount) {
        _tailDone = true;
        return (const <Drama>[], true);
      }
      final (rows, stageHasMore, failed) = await _fetchTailStagePage(
        kind,
        category,
        _tailStage,
        _tailPage,
        generation,
      );
      if (generation != _generation) return (const <Drama>[], false);
      if (failed) return (const <Drama>[], false);
      if (rows.isNotEmpty) {
        _registerCodes(rows);
        if (stageHasMore) {
          _tailPage++;
        } else {
          _tailStage++;
          _tailPage = 1;
        }
        _tailDone = _tailStage >= stageCount;
        return (rows, _tailDone);
      }
      if (stageHasMore) {
        _tailPage++;
        continue;
      }
      _tailStage++;
      _tailPage = 1;
    }
    _tailDone = _tailStage >= stageCount;
    return (const <Drama>[], _tailDone);
  }

  /// 挂载段（2026-11-30 追加令三）：导入库之后、在线尾
  /// 段之前。浏览态按当前 MissAV 分类对账取挂载作品，
  /// 搜索态按关键词取；番号归一去重（导入库已出的不
  /// 重复出）。取不到/没挂载就静默跳过，不挡主流。
  Future<void> _appendMounted(int generation) async {
    if (_drillId != null) return;
    // 「类型」标签页只出带该标签的库内作品，挂载段不混。
    if (_isGenresCategory) return;
    // 库分类（main:国产视频等黄色仓库 8 子分类）挂载段必须
    // 按分类名对账：此前只传 MissAV 分类、库分类时传 null
    // 整库混排，东岛影集日本有码作品整批混进「国产视频」
    // （2026-12-21 用户截图令）。搜索态在库分类里同筛。
    final mainName = _category.startsWith('main:')
        ? _category.substring('main:'.length).trim()
        : _category.startsWith('dbcat:')
        ? _category.substring('dbcat:'.length).trim()
        : '';
    try {
      final loader = widget.mountedWorksLoader;
      final rows = loader != null
          ? await loader(
              missavCategory: missavCategoryOf(_category),
              categoryName: mainName,
              query: _query,
            )
          : await fetchMountedWorks(
              missavCategory: missavCategoryOf(_category),
              categoryName: mainName,
              query: _query,
              perMountLimit: 30,
            );
      if (!mounted || generation != _generation || rows.isEmpty) return;
      final dramas = <Drama>[];
      for (final row in rows) {
        final item = row.item;
        // 页面侧守卫（与取数对账双保险）：库分类里挂载条目
        // 分类对不上账的不摆，取数层漏过滤也不混类。
        if (mainName.isNotEmpty &&
            !hsckDbCategoryMatches(mainName, item.category)) {
          continue;
        }
        final key = '${row.entry.path}|${item.rowKey}';
        final drama = Drama(
          id: item.code.isNotEmpty ? item.code : key,
          source: 'mounted',
          sourceId: key,
          title: item.displayTitle,
          cover: item.displayCover,
          category: item.category,
          description: item.rawPlay,
          // 挂载本地数据库卡标那个库（条目无逐条 play_from）。
          sourceLabel: row.entry.name,
        );
        if (_isShown(drama)) continue;
        _mountedById[key] = row;
        dramas.add(drama);
      }
      if (dramas.isEmpty) return;
      _registerCodes(dramas);
      setState(() {
        _works = [..._works, ...dramas];
        _hasMore = _mergedHasMore(!_primaryDone);
      });
    } catch (_) {
      // 挂载段失败不挡主流与尾段。
    }
  }

  /// 增量磁力段（2026-12-09 磁力增量入库）：增量覆盖层
  /// 作品与导入库混排（导入库已出的番号不重复出），搜索
  /// 态按番号/标题过滤。点卡走统一详情，磁力行在详情页
  /// 并入可播。
  Future<void> _appendMagnetImports(int generation) async {
    if (_drillId != null) return;
    // 磁力入库条目没有分类归属：库分类（main:）里不混排，
    // 免得日本番号磁力混进「国产视频」同类污染；总流/搜索
    // 照常混排。「类型」标签页同理不混。
    if (_category.startsWith('main:') ||
        _category.startsWith('dbcat:') ||
        _isGenresCategory) {
      return;
    }
    try {
      final store = MagnetImportStore.instance;
      await store.ensureLoaded();
      if (!mounted || generation != _generation) return;
      final query = _query.trim().toLowerCase();
      final dramas = <Drama>[];
      for (final record in store.records) {
        if (query.isNotEmpty &&
            !record.code.toLowerCase().contains(query) &&
            !record.title.toLowerCase().contains(query)) {
          continue;
        }
        final drama = Drama(
          id: record.code.isNotEmpty ? record.code : record.hash,
          source: 'magnet-import',
          sourceId: record.hash,
          title: record.displayTitle,
          cover: record.cover,
          category: '磁力入库',
          description: record.magnet,
          sourceLabel: '磁力入库',
        );
        if (_isShown(drama)) continue;
        dramas.add(drama);
      }
      if (dramas.isEmpty) return;
      _registerCodes(dramas);
      setState(() {
        _works = [..._works, ...dramas];
        _hasMore = _mergedHasMore(!_primaryDone);
      });
    } catch (_) {}
  }

  /// 磁力入库弹层：粘贴磁力（可多条）→自动提番号补全→
  /// 落增量覆盖层，导入库本体不动。
  Future<void> _openMagnetImport() async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('磁力入库'),
        content: TextField(
          key: const ValueKey('nvku-magnet-import-input'),
          controller: controller,
          maxLines: 6,
          decoration: const InputDecoration(
            hintText: '粘贴磁力链接，可多条\n自动提番号补封面标题女优，增量入库',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('入库'),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty || !mounted) return;
    final outcome = await MagnetImportStore.instance.importText(text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          outcome.added > 0
              ? '已入库 ${outcome.added} 部（补全 ${outcome.enriched}，重复 ${outcome.duplicate}）'
              : '没入库：重复 ${outcome.duplicate}，未识别磁力',
        ),
      ),
    );
    if (outcome.added > 0) unawaited(_loadWorks(reset: true));
  }

  /// 落盘缓存恢复时重建挂载回查表：条目从 Drama 的暂存
  /// 字段还原（播放走 description 里暂存的原始链接）。
  void _rebuildMountedLookup(List<Drama> rows) {
    _mountedById.clear();
    for (final drama in rows) {
      if (drama.source != 'mounted') continue;
      final key = drama.sourceId;
      final sep = key.indexOf('|');
      if (sep <= 0) continue;
      final path = key.substring(0, sep);
      final rowKey = key.substring(sep + 1);
      _mountedById[key] = (
        entry: MountedLibraryEntry(
          path: path,
          name: path.split('/').last,
          sizeBytes: 0,
          mountedAtMs: 0,
        ),
        item: MountedLibraryItem(
          rowKey: rowKey,
          title: drama.title,
          cover: drama.cover,
          category: drama.category,
          rawPlay: drama.description,
          code: actressCodeOfDrama(drama) ?? '',
        ),
      );
    }
  }

  /// 把尾段链下一批接上。翻页时等主流翻完才接；重置
  /// 首屏（[firstBatch]）不等——本地库 65 万部主流永远
  /// 翻不完，MissAV 在线段压在尾段等于永远轮不到，用户
  /// 只看见本地数据库、报「MissAV 站点打不开」（2026-
  /// 12-17）。首屏先接一批在线段（按番号去重，本地已摆
  /// 的不重复），后续翻页照旧本地优先、翻完再续尾段。
  /// 「最近更新」例外（2026-12-21 用户令混合显示）：在线
  /// 段到达时与已摆的本地最近合并段逐张交错重排，本地
  /// 先出画、在线到了再混排，不等在线拖住首屏；翻页混
  /// 合在 _loadWorks 的混合支路（每页本地+在线各一批交
  /// 错接上）。
  Future<void> _appendTail(int generation, {bool firstBatch = false}) async {
    if (!_mergeEligible ||
        (!firstBatch && !_primaryDone) ||
        _tailDone ||
        _tailFetchingGen == generation) {
      return;
    }
    _tailFetchingGen = generation;
    try {
      final (rows, _) = await _fetchTailBatch(generation);
      if (!mounted || generation != _generation) return;
      setState(() {
        if (rows.isNotEmpty) {
          _works = _isRecentMixed
              ? interleaveRecentMixed(_works, rows)
              : [..._works, ...rows];
        }
        _hasMore = _mergedHasMore(!_primaryDone);
      });
    } finally {
      // 只清自己代际的在飞标记：旧代际迟到收尾不许清掉
      // 新代际正在取的标记（清掉会让新代际重复取同一段）。
      if (_tailFetchingGen == generation) _tailFetchingGen = null;
    }
  }

  /// 作品分页：在线优先，站挂了/取不到就换本地库（分类 id 在两边的
  /// 命名一致：new / rank / brand:xxx，站点分类是 c0/c1/c2/c7）。
  /// 默认浏览态主流翻完后接尾段链（见 [_appendTail]）：
  /// 本地在前、各段独有作品按段序接后。
  Future<void> _loadWorks({bool reset = false}) async {
    if (reset) {
      final generation = ++_generation;
      _mountedById.clear();
      _tailStage = 0;
      _tailPage = 1;
      _tailDone = false;
      _tailMjvFellBack = false;
      _primaryDone = false;
      _shownCodes.clear();
      // 进库不重载（2026-11-30 列表缓存令改版）：落盘缓
      // 存命中即出、不自动重拉（旧 5 分钟过期后台刷新已
      // 撤）——分页状态（尾段段/页/尽、已摆番号）连行一
      // 起恢复，往下翻从断点续；强刷走顶栏/下拉刷新
      // （_boot(refresh: true) 全清后重取）。下钻态不走
      // 缓存（key 里没有下钻 id，混了会串列表）；「类型」
      // 标签态同理不走（key 里没有选中标签，且旧缓存里
      // 存的是在线类型索引文件夹）。
      if (_drillId == null) {
        // 落盘缓存加载照常等（只绕「类型」的缓存读写）：
        // 不等的话落盘份迟到会把旧首屏塞回内存、串到后
        // 面的分类。
        await NvkuEntryCache.ensureDiskLoaded();
        if (!_isGenresCategory) {
          final scope = await _cacheScope();
          if (!mounted || generation != _generation) return;
          final cached = NvkuEntryCache.worksFirstPage(
            _category,
            _query,
            scope: scope,
          );
          if (cached != null && cached.rows.isNotEmpty) {
            _shownCodes
              ..clear()
              ..addAll(cached.shownCodes);
            if (cached.shownCodes.isEmpty) _registerCodes(cached.rows);
            _tailStage = cached.tailStage;
            _tailPage = cached.tailPage;
            _tailDone = cached.tailDone;
            _primaryDone = cached.primaryDone;
            _rebuildMountedLookup(cached.rows);
            setState(() {
              _works = cached.rows;
              _page = 2;
              _hasMore = cached.hasMore;
              _loading = false;
              // 2026-11-25 防卡死：reset 是代际唯一入口，
              // 在这里清翻页标志（旧代际翻页回来顶掉时新分
              // 类滑到底不被假标志挡住）。
              _loadingMore = false;
            });
            // 缓存首屏尾段从未出过货（段0页1且未尽：上次首
            // 屏在线段取数失败/没轮到）：恢复后补接一批，否
            // 则本地主流翻不完、在线段永远轮不到（失败落盘
            // 后重开也不重试的定根）。接上后回写缓存。
            if (_mergeEligible &&
                !_tailDone &&
                _tailStage == 0 &&
                _tailPage == 1) {
              unawaited(() async {
                await _appendTail(generation, firstBatch: true);
                if (!mounted || generation != _generation) return;
                _persistWorksScreen();
              }());
            }
            return;
          }
        }
      }
      setState(() {
        _loading = true;
        _works = [];
        _page = 1;
        _hasMore = true;
        _loadingMore = false;
      });
      final rows = await _fetchPage(1);
      if (!mounted || generation != _generation) return;
      _absorbPrimary(rows);
      setState(() {
        _works = rows;
        _page = 2;
        _hasMore = _mergedHasMore(rows.length >= _pageSize);
        _loading = false;
      });
      await _appendMounted(generation);
      if (!mounted || generation != _generation) return;
      await _appendMagnetImports(generation);
      if (!mounted || generation != _generation) return;
      await _appendTail(generation, firstBatch: true);
      if (!mounted || generation != _generation) return;
      _persistWorksScreen();
      return;
    }
    if (_loadingMore || !_hasMore || _loading) return;
    final generation = _generation;
    setState(() => _loadingMore = true);
    // 2026-11-25 防卡死：_fetchPage 抛错（本地库取数失败）会直接
    // 穿出本方法，_loadingMore 停在 true、之后滑到底再也翻不了页。
    // 抛错只复位本代际的标志，不碰已切走的新代际。
    try {
      if (_isRecentMixed && !_primaryDone) {
        // 最近更新翻页混合（2026-12-21 用户令）：每页本地
        // 最近合并一批 + 在线尾段一批，逐张交错接上——不
        // 等本地主流翻完（几十万部永远翻不完），在线段每
        // 页都混进来；在线链取尽后只接本地、本地翻完后走
        // 下面的尾段支路。本地先落账再取在线，在线按已摆
        // 番号去重不重复出卡。
        final rows = await _fetchPage(_page);
        if (!mounted || generation != _generation) return;
        final fresh = [
          for (final r in rows)
            if (!_isShown(r)) r,
        ];
        _absorbPrimary(rows);
        var tailRows = const <Drama>[];
        if (!_tailDone && _tailFetchingGen != generation) {
          _tailFetchingGen = generation;
          try {
            tailRows = (await _fetchTailBatch(generation)).$1;
          } finally {
            if (_tailFetchingGen == generation) _tailFetchingGen = null;
          }
        }
        if (!mounted || generation != _generation) return;
        setState(() {
          _works = [..._works, ...interleaveRecentMixed(fresh, tailRows)];
          _page += 1;
          _hasMore = _mergedHasMore(!_primaryDone);
          _loadingMore = false;
        });
        if (_works.length <= 120) _persistWorksScreen();
        return;
      }
      if (!_primaryDone) {
        final rows = await _fetchPage(_page);
        if (!mounted || generation != _generation) return;
        // 首屏已先接MissAV在线段:本地翻页翻到同番号不重复出卡。
        final fresh = [
          for (final r in rows)
            if (!_isShown(r)) r,
        ];
        _absorbPrimary(rows);
        setState(() {
          _works = [..._works, ...fresh];
          _page += 1;
          _hasMore = _mergedHasMore(!_primaryDone);
          _loadingMore = false;
        });
        // 主流刚翻完：同一步把尾段第一批接上，免得用户
        // 多滑一次才看见合并段。
        await _appendTail(generation);
        return;
      }
      // 主流已翻完，只剩尾段链。
      final (rows, _) = await _fetchTailBatch(generation);
      if (!mounted || generation != _generation) return;
      setState(() {
        _works = [..._works, ...rows];
        _hasMore = _mergeEligible && !_tailDone;
        _loadingMore = false;
      });
      // 已展示部分随翻页增量落盘（上限 120 行，防缓存膨
      // 胀）：下次打开直接恢复到已翻到的深度。
      if (_works.length <= 120) _persistWorksScreen();
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _loadingMore = false);
      }
      return;
    }
  }

  static const _pageSize = 30;

  Future<List<Drama>> _fetchPage(int page) async {
    // 索引下钻态：整段就是该条目的 MissAV 在线作品列表
    // （本地库不参与），取不到回空（空态带重试）。
    final drillId = _drillId;
    if (drillId != null && _query.isEmpty) {
      try {
        final result = await widget.repository.catalog(
          ActressPyBridge.missavSiteId,
          page: page,
          category: drillId,
        );
        // 下钻结果里可能还有一层索引（子分类下再分小
        // 类）：无番号条目同样再标记成文件夹、继续下钻；
        // 带番号的才是真作品。
        return [for (final d in result.items) _asIndexEntry(d)];
      } catch (_) {
        return const [];
      }
    }
    // 「类型」类别（2026-12-21 用户令）：先摆数据库标签，
    // 没选标签主流回空（标签卡片列表在当前页摆，见
    // _genreTagCards）；选了标签当前页按标签出视频卡，
    // 不跳转、不挂在线尾段。库里没标签主流也回空，尾段
    // 回落 MissAV 在线类型索引（见 _tailKind）。
    if (_isGenresCategory) {
      await _ensureGenreTags();
      if (_genreTags.isEmpty || _genreTag.isEmpty) return const [];
      return _fetchGenreTagPage(page);
    }
    // 搜索态维持原有取数（在线目录搜索优先；抛错才落本地
    // 兜底，回空就是回空），MissAV 框架不参与搜索。
    if (_query.isNotEmpty) {
      // 黄色仓库库分类搜索走本地库（分类+关键词同筛），
      // 在线目录不认 main: 分类 id。
      if (_category.startsWith('main:') || _category.startsWith('dbcat:')) {
        return _fetchLocalPage(page);
      }
      try {
        final result = await widget.repository.catalog(
          nvkuSourceId,
          page: page,
          query: _query,
          category: _category,
        );
        return result.items;
      } catch (_) {
        if (mounted && !_offline) setState(() => _offline = true);
        return _fetchLocalPage(page);
      }
    }
    // MissAV 框架分类：本地库是主体，一律本地先行（在线
    // MissAV 只作尾段补充，见 _fetchTailStagePage）。这正
    // 是「点分类列表不变」的修法：旧框架先问在线 who's 目
    // 录，蜘蛛对不认识的分类 id（main:/brand:）静默回落
    // 最新列表、非空就直接当结果返回，本地按分类筛库的路
    // 永远轮不到，点哪个分类都是最新那几部。
    return _fetchLocalPage(page);
  }

  /// 「类型」选定标签取一页（2026-12-21 用户令）：走影视
  /// 库 listFilms 的 videoTag 筛（瘦身库行内标签整段匹
  /// 配、完整库 video_tag 表，有播放链接才出同口径），
  /// 条目转本地库卡形态摆当前页网格，点卡走统一详情。
  Future<List<Drama>> _fetchGenreTagPage(int page) async {
    try {
      await _loadFilmLibrary();
      final service = _filmService;
      if (service == null) return const [];
      final entries = await service.listFilms(
        videoTag: _genreTag,
        offset: (page - 1) * _pageSize,
        limit: _pageSize,
      );
      return [
        for (final entry in entries)
          whosLocalToDrama(
            WhosLocalWork(
              id: entry.vodId,
              title: entry.title,
              cover: entry.coverUrl,
              playUrl: entry.playUrl,
              code: entry.code,
              brand: WhosLocalWork.brandOfCode(entry.code),
              year: entry.date.length >= 4 ? entry.date.substring(0, 4) : '',
              playFroms: entry.sites.isNotEmpty
                  ? entry.sites
                  : [if (entry.site.isNotEmpty) entry.site],
              // 标签/番号/女优关联（2026-12-21 用户令）：
              // 标签列表卡带番号与关联女优、作品标签同链。
              actress: entry.actress,
              tags: entry.tags,
            ),
            source: nvkuSourceId,
          ),
      ];
    } catch (_) {
      if (mounted && !_offline) setState(() => _offline = true);
      return const [];
    }
  }

  /// 本地主体取一页：按当前 MissAV 分类把映射口径翻成本地
  /// 查询——时间轴分类（最近更新/新作上市）走库内总流
  /// （发行日期倒序）、热门分类走本地排行榜、其余分类走
  /// 映射到的库主分类名 + 厂牌键集合（两组都空 = 本地没
  /// 有这类作品，回空、尾段接 MissAV 在线段）。
  /// 2026-11-25 防卡死：本地取数抛错（库文件坏/表缺失）
  /// 不能穿出 _fetchPage——reset 支路会留 _loading 永久真、
  /// 整页无限转圈；这里吞掉记离线、回空列表，让界面出空
  /// 态/重试而不是转圈。
  Future<List<Drama>> _fetchLocalPage(int page) async {
    try {
      final library = _localLibrary;
      if (!await library.ensureLoaded()) return const [];
      final category = missavCategoryOf(_category);
      var localCategory = '';
      var videoCategories = const <String>[];
      var brands = const <String>[];
      var titleKeywords = const <String>[];
      var tagKeywords = const <String>[];
      if (_category.startsWith('main:')) {
        // 黄色仓库库分类：按库分类名直筛（搜索态同筛）。
        videoCategories = [_category.substring('main:'.length)];
      } else if (_category.startsWith('dbcat:')) {
        // 数据库标签/分类首页分类（2026-12-21 截图令）：
        // 分类名证据 OR 标签关键词证据本地取数，搜索态同筛。
        final dbCat = dbHomeCategoryOf(_category);
        videoCategories = dbCat?.categoryNames ?? const [];
        tagKeywords = dbCat?.tagKeywords ?? const [];
      } else if (_query.isNotEmpty) {
        // 搜索的本地兜底：不带分类过滤（与改前同一口径）。
      } else if (category == null || kMissavTimeTids.contains(category.tid)) {
        localCategory = whosLocalNewCategory;
      } else if (kMissavHotTids.contains(category.tid)) {
        localCategory = whosLocalRankCategory;
      } else {
        videoCategories = _mapping.mainsFor(category.tid);
        // 厂商证据并入（2026-12-21 分类数据库批）：一本道/
        // Caribbeancom/东京热这类日期码厂商主分类与厂牌
        // facets 都映射不上，库里（素人桶名下也一样）明明
        // 有上千部却取不出来；番号前缀+标题厂商名证据与
        // 映射 OR，本地先行不再整页空等在线尾段。
        final evidence = missavMakerEvidence(category.tid);
        brands = {
          ..._mapping.brandsFor(category.tid),
          ...evidence.brands,
        }.toList();
        titleKeywords = evidence.titleKeywords;
        if (videoCategories.isEmpty &&
            brands.isEmpty &&
            titleKeywords.isEmpty) {
          return const [];
        }
      }
      final rows = await library.pageAsync(
        category: localCategory,
        videoCategories: videoCategories,
        brands: brands,
        titleKeywords: titleKeywords,
        tagKeywords: tagKeywords,
        query: _query,
        // 最近更新本地段＝最近合并过来的（2026-12-21 用户
        // 令）：带最近合并来源线路的作品排前（瘦身库无发
        // 行日期/合并时间，线路来源是唯一信号，见影视库
        // recentMergedFirst）；新作上市同走总流但不改序。
        recentMergedFirst: _isRecentMixed,
        page: page,
        pageSize: _pageSize,
      );
      return [
        for (final work in rows) whosLocalToDrama(work, source: nvkuSourceId),
      ];
    } catch (_) {
      if (mounted && !_offline) setState(() => _offline = true);
      return const [];
    }
  }

  /// 合并视图分类行（2026-11-29 下午定版）：只出 MissAV
  /// 框架（蜘蛛原序、只带名字不带计数），库分类不单独成
  /// 行——库分类经名称模糊映射归进框架（见 _mapping）。
  List<CatalogCategory> _allCategories() => [
    // 黄色仓库 8 分类与下面分类平铺同一行横滑（2026-12-13
    // 用户令「你把黄色仓库分类放上面干嘛」「与下面的分类
    // 平铺啊」）：不再顶部单独占四行，并入首页分类胶囊行
    // 排最前（带条数），点切筛选不变。
    ..._hsckCats,
    ..._dbCats,
    ...missavCategoryRow(),
  ];

  /// 点卡落点（2026-11-29 统一详情页令）：首页网格（最新
  /// 上架/有码/无码各流）、搜索结果、收藏页签共用这一处。
  /// 能提出番号的作品改走作品形态详情（[openActressWorkDrama]，
  /// 与演员页本地卡同一条路）——此前走的是站源形态：取
  /// 「女优库在线」站点详情直进播放器，打开的是旧版站点
  /// 详情页，没有 JavDB 页签、没有跨站线路接入那套。提不
  /// 出番号的条目照旧走站源形态，不误伤普通条目。
  Future<void> _play(Drama drama) async {
    // 挂载汇总条目：落挂载详情（按需补全在详情页），播
    // 放走挂载库自己的链接（2026-11-30 追加令三）。
    if (drama.source == 'mounted') {
      final hit = _mountedById[drama.sourceId];
      if (hit != null) {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => MountedLibraryDetailPage(
              mountPath: hit.entry.path,
              mountName: hit.entry.name,
              item: hit.item,
              repository: widget.repository,
              store: widget.store,
            ),
          ),
        );
        return;
      }
    }
    // 索引条目（文件夹卡）：点开是下钻到它的作品列表，不
    // 是播放（Drama.isFolder 的目录下钻口径）。
    if (drama.isFolder) {
      setState(() {
        _drillId = drama.folderId.isNotEmpty ? drama.folderId : drama.id;
        _drillName = drama.title;
      });
      unawaited(_loadWorks(reset: true));
      return;
    }
    try {
      final opened = await openActressWorkDrama(
        context,
        drama: drama,
        database: widget.database ?? SqfliteActressDatabase.instance,
        repository: widget.repository,
        store: widget.store,
      );
      if (opened || !mounted) return;
      await _playSiteForm(drama);
    } catch (_) {
      // 打开链抛错要诚实提示，不许点了没反应（12.90）。
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这部暂时打不开，请重试')));
    }
  }

  /// 站源形态直进播放器（原点卡行为）：只剩提不出番号的
  /// 条目走这里。
  Future<void> _playSiteForm(Drama drama) async {
    try {
      final detail = await widget.repository.detail(drama);
      if (!mounted) return;
      if (detail.episodes.isEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('这条暂时没有可播地址')));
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
  }

  void _submitSearch(String value) {
    final next = value.trim();
    // 女优页签（2026-11-21）：这条搜索框由演员列表页接管（同一个
    // controller，列表自己 debounce 搜索），这里不再拿它搜作品，
    // 免得把「首页」那套作品列表也一起刷一遍。
    // 本地数据库页签（2026-12-04）同理：它的列表是挂载库分类
    // 浏览、没有文本搜索接管，提交不刷首页作品流，也别把
    // _query 置非空——那会把功能行整行藏掉、人困在页签里。
    if (_tab == 1 || _tab == 3) {
      setState(() {});
      return;
    }
    if (next == _query) return;
    setState(() {
      _query = next;
      _drillId = null;
      _drillName = '';
      _genreTag = '';
    });
    unawaited(_loadWorks(reset: true));
  }

  void _pickCategory(String id) {
    if (_category == id && _drillId == null) {
      // 已在「类型」且选了标签：再点类型回标签名录。
      if (id == 'missav:genres' && _genreTag.isNotEmpty) {
        _pickGenreTag('');
      }
      return;
    }
    setState(() {
      _category = id;
      _drillId = null;
      _drillName = '';
      _genreTag = '';
    });
    // 切分类网格回顶（固定区不动）。
    if (_scroll.hasClients) _scroll.jumpTo(0);
    unawaited(_loadWorks(reset: true));
  }

  /// 点「类型」里的标签（2026-12-21 用户令）：当前页出
  /// 该标签的视频列表卡片，不跳转页面；点「全部标签」
  /// 回标签卡片列表。当前标签行留在列表上方，可直接换标签。
  void _pickGenreTag(String tag) {
    if (_genreTag == tag) return;
    setState(() => _genreTag = tag);
    if (_scroll.hasClients) _scroll.jumpTo(0);
    unawaited(_loadWorks(reset: true));
  }

  /// 退出索引下钻：回到当前分类的本地＋尾段合并流。
  void _exitDrill() {
    if (_drillId == null) return;
    setState(() {
      _drillId = null;
      _drillName = '';
    });
    unawaited(_loadWorks(reset: true));
  }

  /// 管理弹层（2026-11-26 16:55 用户令「设置不能少」）：顶栏
  /// 设置齿轮打开，挂齐数据库管理整套入口——数据库管理页（导
  /// 入 .sql / 表格更新 / 导出 / 备份恢复 / 删除数据库都在
  /// 里面）、重新加载数据库。2026-11-29 去重令后这是演员库
  /// 唯一的设置入口：女优名单页原先在性别行还有一个齿轮
  /// （打开它自己的设置弹窗：.sql 导入区 + 数据库管理入
  /// 口），同屏两个齿轮重复——名单页齿轮已删，它独有的导
  /// 入区并进本弹层作一行（见 _actressSettingsOpener），设
  /// 置项一件不丢。管理页回来后 bump 库代次重建女优列表
  /// 页，导入/换库结果立刻可见。
  /// 影片库入口已按 2026-11-26 23:00 用户令删除（原在搜索框
  /// 旁的药丸钮与本弹层里各一份，一并撤下；FilmLibraryPage
  /// 本身与影视库数据加载 _loadFilmLibrary 不动）。
  Future<void> _openManageSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AvStyle.bg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                '管理',
                style: TextStyle(
                  color: AvStyle.text,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            _manageRow(
              icon: Icons.storage_rounded,
              title: '数据库管理',
              subtitle: '导入 .sql、表格更新、导出、备份恢复、删除数据库',
              onTap: () {
                Navigator.of(sheetContext).pop();
                unawaited(_openDbManagePage());
              },
            ),
            _manageRow(
              icon: Icons.refresh_rounded,
              title: '重新加载数据库',
              subtitle: '库文件换了或刚导入完，点这里重读',
              onTap: () {
                Navigator.of(sheetContext).pop();
                unawaited(_reloadDatabase());
              },
            ),
            // 女优名单页的设置（.sql 导入）并进这一个入口
            // （2026-11-29 去重令）：名单页性别行的齿轮已
            // 删，它独有的导入区从这里进（弹窗里不再重复
            // 摆数据库管理，见名单页 fromHost 口径）；名单
            // 页还没建过（没点过女优页签）时这一行不出。
            if (_actressSettingsOpener != null)
              _manageRow(
                icon: Icons.upload_file_outlined,
                title: '导入数据库',
                subtitle: '选 .sql / .sql.gz 文件导入演员库',
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _actressSettingsOpener!();
                },
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Widget _manageRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(icon, color: AvStyle.accent),
      title: Text(
        title,
        style: TextStyle(
          color: AvStyle.text,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(color: AvStyle.dim, fontSize: 12),
      ),
      onTap: onTap,
    );
  }

  /// 数据库管理页（与女优列表页齿轮里同一个页、同一套回调
  /// 口径）：库变化后经 onLibraryChanged 重读，回到本页再
  /// bump 代次让女优列表重读。
  Future<void> _openDbManagePage() async {
    final db = widget.database ?? SqfliteActressDatabase.instance;
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ActressDbManagePage(
          onLibraryChanged: () async {
            await db.reloadIfChanged();
          },
          repository: widget.repository,
          store: widget.store,
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _dbEpoch++);
  }

  /// 重新加载数据库（顶栏管理弹层直达）：库文件戳变了才真
  /// 重读，结果用提示条如实报（已重载/没变化/失败原因）。
  Future<void> _reloadDatabase() async {
    final db = widget.database ?? SqfliteActressDatabase.instance;
    final result = await db.reloadIfChanged();
    if (!mounted) return;
    if (result.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(actressReloadErrorText(result.error!))),
      );
      return;
    }
    setState(() => _dbEpoch++);
    unawaited(_boot(refresh: true));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.reloaded ? '已重新加载数据库' : '数据库没有变化')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 2026-12-01 用户令：背景改用 App 同款魔蚁深紫蓝渐变
      // （MoyiPageBackground，全 App 页面背景的正路取法），
      // 不再用 AvPlay 浅色白底；Scaffold 本体透明、渐变铺在
      // body 外层。
      backgroundColor: Colors.transparent,
      body: MoyiPageBackground(
        child: SafeArea(
          bottom: false,
          child: Column(
            children: [
              if (!widget.embedded) _topBar(),
              if (!widget.embedded) _onlineDbAutoStrip(),
              // 入口行提升到页面级常驻（2026-11-29 用户令删底部
              // 导航后，这里是唯一的页签切换入口）：它原来埋在
              // 首页列表内部，切到女优页就看不见，先对齐
              // 再删底栏。
              // 源切换条已撤（2026-11-29 合并令）：合并视图是
              // 唯一门面，顶部不再有按来源切换的入口。
              // 入口行常驻：搜索态也不藏整行，全部/女优/女优榜单/
              // 本地数据库恒可见可点（2026榜单已并入女优榜单）。
              if (!widget.embedded) _entranceRow(),
              Expanded(
                // 进库不重载（内层）：三个页签用 IndexedStack 常驻，切走
                // 再回来状态还在——女优列表页不再每次重跑 _bootstrap，
                // 首页的滚动位置也保住。女优 tab 第一次点到时才建
                // （_actressTabVisited），不提前跑它的开库流程；
                // 本地数据库 tab 同理（_localDbVisited）。
                child: IndexedStack(
                  index: _tab,
                  children: [
                    TickerMode(enabled: (_tab) == 0, child: _homeTab()),
                    TickerMode(
                      enabled: (_tab) == 1,
                      child: _actressTabVisited
                          ? _actressTab()
                          : const SizedBox.shrink(),
                    ),
                    TickerMode(
                      enabled: (_tab) == 2,
                      child: _localDbVisited
                          ? _localDbTab()
                          : const SizedBox.shrink(),
                    ),
                    TickerMode(
                      enabled: (_tab) == 3,
                      child: _rankingVisited
                          ? _rankingTab()
                          : const SizedBox.shrink(),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 页签切换：点到女优/本地数据库 tab 时记下已访问（下次起常驻）。
  void _selectTab(int index) {
    setState(() {
      if (index == 1) _actressTabVisited = true;
      if (index == 2) _localDbVisited = true;
      if (index == 3) _rankingVisited = true;
      _tab = index;
    });
  }

  /// 点女优榜单入口（2026榜单已合并进来）：切到榜单页签并指定子榜，
  /// 已建好的榜单页也照切，不停在上次的子榜上装没入口。
  void _selectRanking(int subTab) {
    setState(() {
      _rankingVisited = true;
      _rankingInitialTab = subTab;
      _rankingTabRequest++;
      _tab = 3;
    });
  }

  /// 顶栏：只剩搜索行（+ 女优 tab 时左侧的演员库信息与搜索
  /// 行右侧的设置齿轮）。原第一行「库文件名标题 + 在线/本地
  /// 徽标 + 刷新钮」已按 2026-12-01 用户令整行删除——连同它
  /// 后面的 8dp 间隔一并去掉、不留空带，搜索行直接顶到页
  /// 首，顶栏容器只保留与同页一致的常规内边距（12/8/12/9）。
  /// 背景透明，透出身后的 App 同款渐变底（见 build 的
  /// MoyiPageBackground），只留一条底边线分隔。
  Widget _topBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 9),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AvStyle.border)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              // 女优 tab 的左上角信息（2026-11-29 版式令）：
              // 「演员库/人数」跟搜索框同行平铺，搜索框相应往右
              // 缩；只在女优 tab 且名单页已报到时出现。
              // 2027-01 用户令：左上角地球图标弹出的站点列表
              // 整个删掉（跟搜索框挨着、点开还串味），这里只剩
              // 人数文字，站点筛选不再有入口。
              if (_tab == 1 && _actressLeading != null) ...[
                // 演员/作品/总视频统计三行（2026-12-21 用户令
                // 左上角统计字体改 11 号、加总视频数量真实
                // 作品总数）：11 号三行，演员/作品/总视频各一行。
                Flexible(
                  child: Text(
                    _actressLeading!.countLabel,
                    maxLines: 3,
                    softWrap: true,
                    style: TextStyle(
                      color: AvStyle.text,
                      fontSize: 11,
                      height: 1.25,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: TextField(
                  key: const ValueKey('nvku-search'),
                  controller: _search,
                  onSubmitted: _submitSearch,
                  textInputAction: TextInputAction.search,
                  style: TextStyle(color: AvStyle.text, fontSize: 15),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: _tab == 1 ? '搜女优名 / 番号' : '搜索 番号、影片、演员',
                    hintStyle: TextStyle(color: AvStyle.dim, fontSize: 14),
                    prefixIcon: Icon(
                      Icons.search,
                      color: AvStyle.dim,
                      size: 20,
                    ),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            icon: Icon(
                              Icons.close,
                              color: AvStyle.dim,
                              size: 18,
                            ),
                            onPressed: () {
                              _search.clear();
                              if (_tab == 1) {
                                setState(() {});
                              } else {
                                _submitSearch('');
                              }
                            },
                          ),
                    filled: true,
                    fillColor: AvStyle.fieldFill,
                    contentPadding: const EdgeInsets.symmetric(vertical: 10),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: AvStyle.fieldFill),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: AvStyle.accent),
                    ),
                  ),
                ),
              ),
              // 本地数据库页签的分类图标＋⋮（原「全部分类」
              // 行整行删后挪到搜索框一侧，功能不丢）。
              if (_tab == 2)
                ValueListenableBuilder<List<Widget>>(
                  valueListenable: _localDbTopBarActions,
                  builder: (context, actions, _) =>
                      Row(mainAxisSize: MainAxisSize.min, children: actions),
                ),
              const SizedBox(width: 8),
              // 设置齿轮（2026-11-26 23:00 用户令：右上角只留
              // 设置，照 AvPlay 顶栏右上角齿轮）：原搜索框旁的
              // 「影片库」药丸钮删除，设置齿轮挪到这里——独立 /
              // 内嵌两种模式都看得见（标题行只在独立模式出现，
              // 齿轮放标题行时内嵌模式会没设置入口）。点开仍是
              // 管理弹层（数据库管理整页 + 重新加载数据库）。
              IconButton(
                key: const ValueKey('nvku-magnet-import-open'),
                tooltip: '磁力入库',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.link, color: AvStyle.dim, size: 22),
                onPressed: () => unawaited(_openMagnetImport()),
              ),
              IconButton(
                key: const ValueKey('nvku-manage-open'),
                tooltip: '设置',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.settings_outlined,
                  color: AvStyle.dim,
                  size: 22,
                ),
                onPressed: () => unawaited(_openManageSheet()),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String title, String note) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 16, 2, 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            title,
            style: TextStyle(
              color: AvStyle.text,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          const Spacer(),
          Text(note, style: TextStyle(color: AvStyle.dim, fontSize: 12)),
        ],
      ),
    );
  }

  /// 快捷入口行（2026-11-26 照 AvPlay 首页入口排的摆法）：
  /// 圆角方块（魔蚁卡片装饰）里图标在上、文字在下，一排四件：
  /// 全部 / 女优 / 影片榜 / 本地数据库（收藏随游戏摘除，
  /// 2026-12-10）。AvPlay 那排第四个是「磁力」，我们没有磁力
  /// 功能，不编——换成影片榜；「全部」回首页最新上架。除影片
  /// 榜是推页外其余三件都是本页内切页签：
  /// 本地数据库 2026-12-04 起也改本页内切换（原是推独立页）。
  /// 影片榜 2026-12-12 定版：原「排行榜」（排女优）一度删
  /// 除、用户改口恢复并改影片榜——按影片火热度排前 100 部。
  /// 2026-11-29 再缩小一档（用户令「框框还要缩小」）：内边
  /// 距 10→6、图标 23→20、图标与文字间隔 5→3、字号 12→11，
  /// 整框高约 65dp → 约 52dp。2026-12-12 再往上缩一点
  /// （用户令）：内边距 6→4、图标 20→18、间隔 3→2、女优框
  /// 头像轮播 22→20，整框高约 52dp → 约 44dp，四件同此紧凑
  /// 尺寸。女优框的图标位是人气前十头像轮播
  /// （见 _ActressAvatarCarousel），没数据时回落原人像图标。
  Widget _entranceRow() {
    Widget item({
      required String keyName,
      required Widget iconSlot,
      required String label,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: InkWell(
          key: ValueKey(keyName),
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 4),
            // 2026-12-01 背景同款化：入口卡改用 App 现成的魔蚁
            // 卡片装饰（白 alpha 填充 + 紫描边），替原浅色白卡 +
            // 浅边 + 黑影。
            decoration: moyiCardDecoration(radius: 14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                iconSlot,
                const SizedBox(height: 2),
                Text(
                  label,
                  style: TextStyle(color: AvStyle.text, fontSize: 11),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget iconOf(IconData icon) => Icon(icon, color: AvStyle.text, size: 18);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 6, 2, 2),
      child: Row(
        children: [
          item(
            keyName: 'nvku-entrance-all',
            iconSlot: iconOf(Icons.grid_view_rounded),
            label: '全部',
            onTap: () {
              _selectTab(0);
              if (_category != 'missav:release') {
                _pickCategory('missav:release');
              }
            },
          ),
          const SizedBox(width: 8),
          item(
            keyName: 'nvku-entrance-actress',
            iconSlot: _rankAvatars.isEmpty
                ? iconOf(Icons.face_retouching_natural_outlined)
                : _ActressAvatarCarousel(entries: _rankAvatars),
            label: '女优',
            onTap: () => _selectTab(1),
          ),
          const SizedBox(width: 8),
          item(
            keyName: 'nvku-entrance-film-ranking',
            iconSlot: iconOf(Icons.emoji_events_outlined),
            label: '女优榜单',
            onTap: () => _selectRanking(0),
          ),
          const SizedBox(width: 8),
          item(
            keyName: 'nvku-entrance-local-db',
            iconSlot: iconOf(Icons.storage_rounded),
            label: '本地数据库',
            onTap: () => _selectTab(2),
          ),
        ],
      ),
    );
  }

  /// 女优框头像轮播的数据（2026-11-29 用户令）：本地榜
  /// （allPersonsForRanking）在前、
  /// JavDB 演员榜（actors 三页）按名去重接后；只收有真头
  /// 像的，「素人」这类占位名直接跳过（它没有真头像），顺
  /// 延补位，凑满十张为止。全程吞错：取不到就留空，入口
  /// 框回落人像图标。
  Future<void> _loadRankAvatars() async {
    try {
      final database = widget.database ?? SqfliteActressDatabase.instance;
      final persons = await database.allPersonsForRanking(
        sex: ActressSexFilter.all,
      );
      final entries = <({String name, String url})>[];
      final seenNames = <String>{};
      void offer(String name, String avatarUrl) {
        if (entries.length >= 10) return;
        final url = avatarUrl.trim();
        if (url.isEmpty) return;
        final clean = name.trim();
        if (clean.isEmpty || actressPseudoNames.contains(clean)) return;
        entries.add((name: clean, url: url));
      }

      for (final person in persons) {
        seenNames.addAll({
          normalizeActressJsonName(person.displayName),
          for (final alias in person.aliases) normalizeActressJsonName(alias),
        });
        offer(person.displayName, person.avatarUrl);
        if (entries.length >= 10) break;
      }
      if (entries.length < 10) {
        final client = _javdbClient ??= widget.javdbClient ?? JavdbApiClient();
        for (var page = 1; page <= 3 && entries.length < 10; page++) {
          final actors = await client.actors(page: page);
          if (actors.isEmpty) break;
          for (final actor in actors) {
            final key = normalizeActressJsonName(actor.name);
            if (key.isNotEmpty && seenNames.contains(key)) continue;
            offer(actor.name, actor.avatarUrl);
            if (entries.length >= 10) break;
          }
        }
      }
      if (!mounted) return;
      setState(() => _rankAvatars = entries);
    } catch (_) {
      // 轮播只是入口框装饰，取不到不挡页面。
    }
  }

  /// 女优榜单本页内切换（2026-12-21 用户令「点击榜单还
  /// 跳转页面显示头像」）：不再推新页，榜单以内嵌形态当
  /// 页签摆进 IndexedStack，点入口只切下方内容，演员库
  /// 顶部搜索与入口行常驻；榜内点女优/头像/作品同样当前
  /// 页显示不跳转（JavRankingPage 页内下钻）。
  Widget _rankingTab() {
    return JavRankingPage(
      key: ValueKey('nvku-ranking-$_dbEpoch'),
      embedded: true,
      initialTab: _rankingInitialTab,
      tabRequest: _rankingTabRequest,
      repository: widget.repository,
      store: widget.store,
      database: widget.database ?? SqfliteActressDatabase.instance,
    );
  }

  /// 本地数据库页签（2026-12-04 用户令改本页内切换）：影片榜
  /// 旁边那颗入口不再跳页——把本机库页（ActressLocalDbPage）
  /// 以内嵌形态当第四个页签摆进 IndexedStack，点入口只切
  /// 下方列表成本地数据库的视频列表（已挂载库的分类条＋封
  /// 面卡网格，点卡进挂载库详情页），点其他功能件切回去。
  /// 挂载登记 key 随库代次走：管理页导入/换库回来代次 +1，
  /// 本页签重建重读（与女优页签同一本账）。
  Widget _localDbTab() {
    return ActressLocalDbPage(
      key: ValueKey('nvku-local-db-$_dbEpoch'),
      embedded: true,
      repository: widget.repository,
      store: widget.store,
      // 顶栏搜索框直通挂载库（2027-01 用户令：页里那条重复的
      // 搜索栏已撤，搜索统一走顶上这一条）。
      searchController: _search,
      topBarActions: _localDbTopBarActions,
    );
  }

  /// 首页胶卷带取样缓存：同小时+同作品池头稳定，跨小时换批；
  /// 翻页追加作品不重洗（池头不变），换分类/刷新池头变了重取。
  String? _homeStripKey;
  var _homeStripWorks = <Drama>[];

  Widget _homeFilmStrip() {
    final pool = nvkuHomeStripPool(_works);
    if (pool.length < 4) return const SizedBox.shrink();
    final key =
        '${hourlyBucket(DateTime.now())}:${pool.first.id}:${pool.length}';
    if (_homeStripKey != key) {
      _homeStripKey = key;
      _homeStripWorks = hourlySample(pool, 8, salt: 'nvku-home-strip');
    }
    final byId = {for (final drama in _homeStripWorks) drama.id: drama};
    return FilmStripPreview(
      items: [
        for (final drama in _homeStripWorks)
          FilmStripItem(
            id: drama.id,
            title: drama.title,
            cover: drama.cover,
            badge: drama.category,
          ),
      ],
      resolve: (stripItem) async {
        final drama = byId[stripItem.id];
        if (drama == null) return null;
        // 挂载作品：播放链接就在库里，首集非磁力直链直接
        // 卡内静音预览（旧口径整类跳过，挂载卡永远只剩海报）。
        if (drama.source == 'mounted') {
          final hit = _mountedById[drama.sourceId];
          for (final episode in hit?.item.episodes ?? const []) {
            final url = episode.url.trim();
            if (url.startsWith('http://') || url.startsWith('https://')) {
              return FilmStripSource(url);
            }
          }
          return null;
        }
        try {
          final detail = await widget.repository
              .detail(drama)
              .timeout(const Duration(seconds: 6));
          if (detail.episodes.isEmpty) return null;
          final plan = await widget.repository
              .resolve(detail.drama, detail.episodes.first)
              .timeout(const Duration(seconds: 6));
          return plan.url.isEmpty
              ? null
              : FilmStripSource(plan.url, keyHex: plan.decryptionKey);
        } catch (_) {
          return null;
        }
      },
      onTap: (stripItem) {
        final drama = byId[stripItem.id];
        if (drama != null) unawaited(_play(drama));
      },
    );
  }

  Widget _homeTab() {
    final cats = _allCategories();
    // 分类以上固定（2026-12-09 用户令，与影视区同口径）：胶卷带
    // +分类胶囊行固定在网格之外，滑动时只有下方作品网格滚动。
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          child: Column(
            children: [
              // 快捷入口行已提升到页面级常驻（见 build），这里不再重复。
              // 首页影片胶卷带（2026-12-09 用户令）：分类胶囊正上方，
              // 照影视区形态——竖版作品卡+标题+角标+圆点，从右到左
              // 滚动、可见卡静音预览播放，点卡进详情页内播。数据取
              // 首页作品池（导入库合并流）每小时轮换一批；搜索/下钻
              // 态不摆，未导入/无作品整条隐藏只给下方空态。
              // 「类型」标签页不摆胶卷带：标签名录/标签卡
              // 列表就是本页主体，不重复摆一排。
              if (_query.isEmpty && _drillId == null && !_isGenresCategory)
                _homeFilmStrip(),
              // 首页分类胶囊 + 作品；「类型」类别自
              // 2026-12-21 起摆数据库标签（见 _genreTagCards）。
              // 2026-11-22 用户令「分类不是卡片」：分类改成一条横向胶囊
              // 标签，置顶放在作品前面（原来是排在作品下面的两列卡片
              // 网格，既占地方又不像分类）。
              if (cats.isNotEmpty && _query.isEmpty)
                _categoryChips(
                  cats,
                  padding: const EdgeInsets.fromLTRB(0, 8, 0, 4),
                ),
            ],
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            color: AvStyle.accent,
            backgroundColor: AvStyle.bg,
            onRefresh: () => _boot(refresh: true),
            child: ListView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              children: [
                // 索引下钻态：返回行（回分类合并流）＋当前条目名。
                if (_drillId != null && _query.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(0, 6, 0, 0),
                    child: Row(
                      children: [
                        TextButton.icon(
                          key: const ValueKey('nvku-drill-back'),
                          onPressed: _exitDrill,
                          icon: const Icon(Icons.arrow_back, size: 18),
                          label: const Text('返回分类'),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            _drillName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: AvStyle.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                _sectionTitle(
                  _query.isEmpty
                      ? (_drillId != null
                            ? _drillName
                            : _isGenresCategory && _genreTag.isNotEmpty
                            ? _genreTag
                            : _currentCategoryLabel())
                      : '“$_query”的搜索结果',
                  _query.isEmpty ? _worksSubtitle : '',
                ),
                // 「类型」数据库标签卡片列表（照女优库卡：
                // 代表作品封面+标签名+作品数，点卡进该标
                // 签视频列表，2026-12-21 用户令）。
                if (_isGenresCategory && _genreTags.isNotEmpty)
                  _genreTagCards(),
                if (_isGenresCategory &&
                    _genreTags.isNotEmpty &&
                    _genreTag.isEmpty)
                  // 未选标签时卡片列表就是本页主体，下方不
                  // 再摆空态/转圈占位。
                  const SizedBox.shrink()
                else if (_loading)
                  Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Center(
                      child: CircularProgressIndicator(color: AvStyle.accent),
                    ),
                  )
                else if (_works.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 40),
                    child: Center(
                      child: _query.isEmpty
                          ? _emptyCategoryNote()
                          : Text(
                              '没有找到“$_query”',
                              style: TextStyle(color: AvStyle.dim),
                            ),
                    ),
                  )
                else
                  _workGrid(_works, height: null),
                if (_loadingMore)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: CircularProgressIndicator(color: AvStyle.accent),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 分类空态（看得见地降级，2026-11-29 真机定案）：分
  /// 类点开是空时把原因说清＋给重试，不许无声空置——本
  /// 地映射里有这个分类的作品却空，是本地取数没出来；
  /// 本地没有、在线也没取到，就两头都说清。重试连分类
  /// 映射一起重算（映射可能还没就绪）。
  Widget _emptyCategoryNote() {
    final category = missavCategoryOf(_category);
    final hasLocal = category != null && _mapping.hasLocal(category.tid);
    // 2026-11-30 10:56 口径：分类本地没有就在线补、两头都
    // 真没有才出空态；旧文案「本地库里没有「X」的作品，
    // 在线也暂时没取到」在本地为空但在线还没试完时是误导
    // （正是用户点名删的），不再用。
    final text = _isGenresCategory && _genreTag.isNotEmpty
        ? '「$_genreTag」暂时没有取到作品，可以点重试再试一次'
        : category == null
        ? '暂时取不到作品，可以点重试再试一次'
        : hasLocal
        ? '本地库里有这个分类的作品，但这次没取出来，可以点重试再试一次'
        : '「${category.name}」暂时没有取到作品，可以点重试再试一次';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          text,
          key: const ValueKey('nvku-empty-note'),
          textAlign: TextAlign.center,
          style: TextStyle(color: AvStyle.dim),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          key: const ValueKey('nvku-empty-retry'),
          onPressed: () {
            // 重试先失效本分类缓存（防命中空/旧缓存绕不
            // 出去），再连映射一起重取。
            NvkuEntryCache.invalidateWorks(
              _category,
              _query,
              scope: _worksScope ?? '',
            );
            unawaited(_loadCategories());
            unawaited(_loadWorks(reset: true));
          },
          child: const Text('重试'),
        ),
      ],
    );
  }

  /// 当前选中分类的展示名：MissAV 框架里查名；查不到（旧
  /// 状态残留）回落「新作上市」。
  String _currentCategoryLabel() =>
      missavCategoryOf(_category)?.name ??
      (_category.startsWith('main:')
          ? _category.substring('main:'.length)
          : _category.startsWith('dbcat:')
          ? _category.substring('dbcat:'.length)
          : '新作上市');

  /// 作品区副标题：热门分类按榜单顺序，无码流出标 MissAV
  /// 段，其余按发行日期。
  String get _worksSubtitle {
    if (_isGenresCategory && _genreTags.isNotEmpty) return '数据库标签';
    final category = missavCategoryOf(_category);
    if (category == null) return '按发行日期';
    if (kMissavHotTids.contains(category.tid)) return '榜单顺序';
    if (category.tid == 'uncensored-leak') return 'MissAV 无码流出';
    return '按发行日期';
  }

  /// 「类型」数据库标签卡片列表（2026-12-21 用户令「标
  /// 签改成女优库那种 卡片列表带作品 点击标签进入视频
  /// 列表」）：照女优库人物卡摆三列网格——代表作品封面
  /// 在上、标签名居中加粗、「约 N 部」+ 代表作品标题在
  /// 下，点卡进入该标签的视频列表（当前页出卡不跳转）。
  /// 选了标签就收起卡片列表、只留一行「全部标签 + 当前
  /// 标签」，视频列表紧跟其下直接出画；点「全部标签」
  /// 回卡片列表换标签。
  Widget _genreTagCards() {
    if (_genreTag.isNotEmpty) {
      final selected = _genreTags.where((tag) => tag.$1 == _genreTag);
      final tag = selected.isNotEmpty ? selected.first : (_genreTag, 0);
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            AvPill(
              key: const ValueKey('nvku-genre-tag-all'),
              label: '全部标签',
              selected: false,
              compact: true,
              onTap: () => _pickGenreTag(''),
            ),
            AvPill(
              key: ValueKey('nvku-genre-tag-${tag.$1}'),
              label: tag.$2 > 0 ? '${tag.$1} · ${tag.$2}' : tag.$1,
              selected: true,
              compact: true,
              onTap: () => _pickGenreTag(tag.$1),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: GridView.builder(
        key: const ValueKey('nvku-genre-tag-grid'),
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: _genreTags.length,
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 140,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 0.72,
        ),
        itemBuilder: (context, index) {
          final tag = _genreTags[index];
          final work = _genreTagCovers[tag.$1];
          return InkWell(
            key: ValueKey('nvku-genre-tag-${tag.$1}'),
            onTap: () => _pickGenreTag(tag.$1),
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
                      child: work == null || work.cover.isEmpty
                          ? Center(
                              child: Text(
                                tag.$1.characters.first,
                                style: TextStyle(
                                  color: AvStyle.dim,
                                  fontSize: 22,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            )
                          : Image.network(
                              work.cover,
                              fit: BoxFit.cover,
                              cacheWidth:
                                  (160 * MediaQuery.devicePixelRatioOf(context))
                                      .ceil(),
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) =>
                                  const SizedBox.shrink(),
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 7),
                Text(
                  tag.$1,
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
                  '约 ${tag.$2} 部',
                  maxLines: 1,
                  style: TextStyle(color: AvStyle.dim, fontSize: 11),
                ),
                Text(
                  work?.title ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AvStyle.dim, fontSize: 10.5),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 分类胶囊条（首页共用）：横向滚动的一排浅色胶囊
  /// （2026-11-26 照 AvPlay 截图：选中浅粉底 + 酒红字），
  /// 横向 ListView 里胶囊会被拉满 46 高，外面套 Center 定高。
  Widget _categoryChips(
    List<CatalogCategory> cats, {
    EdgeInsets padding = const EdgeInsets.fromLTRB(12, 8, 12, 6),
  }) {
    return SizedBox(
      height: 46,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: padding,
        itemCount: cats.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final cat = cats[index];
          final on = _category == cat.id;
          return Center(
            child: AvPill(
              key: ValueKey('nvku-chip-${cat.id}'),
              label: cat.name,
              selected: on,
              onTap: () => _pickCategory(cat.id),
            ),
          );
        },
      ),
    );
  }

  /// 作品网格（2026-11-26 照 AvPlay 截图改三列竖版卡，
  /// 卡片结构见 [AvWorkCard]）。
  Widget _workGrid(List<Drama> works, {double? height}) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: works.length,
      gridDelegate: avWorkGridDelegate,
      itemBuilder: (context, index) => _workCard(works[index]),
    );
  }

  /// 磁力补全有新结果：整页轻重建一次，出卡时从缓存带上
  /// 封面/标题（队列并发只有 2，完成是稀疏事件，不怕频繁）。
  void _onMagnetEnrich() {
    if (mounted) setState(() {});
  }

  /// 列表卡站点来源（2026-12-21 用户令）：本地数据库条目用
  /// 自带 sourceLabel（库里 play_from 的站点）；在线条目按
  /// source 查站点表站名（MissAV/JavDB 等已知 id 直标），
  /// 本地兜底无来源标记时不拿站 id 冒充、不显。
  String _cardSourceLabel(Drama drama) {
    if (drama.sourceLabel.trim().isNotEmpty) return drama.sourceLabel.trim();
    if (isWhosLocalDrama(drama)) return '';
    const known = {
      'seed_missav': 'MissAV',
      'missav': 'MissAV',
      'javdb': 'JavDB',
      'nvku': 'nvku',
      'whos': "who's",
      'mounted': '本地数据库',
      'magnet-import': '磁力入库',
    };
    final hit = known[drama.source];
    if (hit != null) return hit;
    for (final site in widget.store.visibleSources) {
      if (site.id == drama.source || site.coreSlotId == drama.source) {
        return site.name.replaceFirst('🔞', '').trim();
      }
    }
    return '';
  }

  /// 作品卡（2026-11-26 照 AvPlay 列表项摆法）：竖版封面 +
  /// 标题一行 + 番号酒红（本地库兜底来的带绿字「有资源」、
  /// 分类带字幕的带橙字「字幕」）+ 日期灰字。列表卡照截图
  /// 不放中央播放键（详情页海报播放键不动）。点卡行为不变
  /// （走 _play）。【整搬批切片 4】原卡片右上角的星标收藏
  /// 随凡人游戏收藏口径撤下（游戏已摘，收藏页签一并去掉，
  /// 2026-12-10），星标那套本地收藏不再有展示面。
  Widget _workCard(Drama drama) {
    var code = drama.tags.isNotEmpty ? drama.tags.first : '';
    var cover = drama.cover;
    var title = drama.title;
    if (isWhosLocalDrama(drama)) {
      // 磁力作品显示清洗（2026-11-29 用户令）：番号栏位是
      // 磁力哈希串时改显标题里提出来的真番号。补全缓存只
      // 读不触发（21:05 按需口径：获取只在用户打开这部作
      // 品时发生，列表滚动零站点请求）；此前在详情页修好
      // 的封面/正名在这里直接带上显示。
      final vodId = whosLocalWorkIdOf(drama);
      code = magnetCardDisplayCode(rawCode: code, title: title, id: vodId);
      if (cover.isEmpty) {
        final cached = MagnetEnrichService.instance.peekWork(
          vodId: vodId,
          title: title,
          rawCode: drama.tags.isNotEmpty ? drama.tags.first : '',
        );
        if (cached != null && cached.hasCover) {
          cover = cached.cover;
          if (cached.title.isNotEmpty) title = cached.title;
          if (cached.codeDisplay.isNotEmpty) code = cached.codeDisplay;
        }
      }
    }
    return AvWorkCard(
      key: ValueKey('nvku-work-${drama.id}'),
      cover: cover,
      title: title,
      code: code,
      date: drama.onlineDate,
      actress: drama.actress,
      sourceLabel: _cardSourceLabel(drama),
      hasResource: isWhosLocalDrama(drama),
      hasSubtitle:
          drama.category.contains('字幕') ||
          drama.tags.any((tag) => tag.contains('字幕')),
      hasHd:
          drama.category.contains('高清') ||
          drama.tags.any((tag) => tag.contains('高清')),
      previewId: 'nvku:${drama.id}',
      previewResolver: drama.source == 'mounted'
          ? null
          : () async {
              try {
                final detail = await widget.repository
                    .detail(drama)
                    .timeout(const Duration(seconds: 4));
                if (detail.episodes.isEmpty) return null;
                final plan = await widget.repository
                    .resolve(detail.drama, detail.episodes.first)
                    .timeout(const Duration(seconds: 4));
                return plan.url.isEmpty
                    ? null
                    : FilmStripSource(plan.url, keyHex: plan.decryptionKey);
              } catch (_) {
                return null;
              }
            },
      onTap: () => unawaited(_play(drama)),
    );
  }

  Widget _actressTab() {
    // 2026-12-01 背景同款化：原先给这一页签子树强套浅色
    // ThemeData（照 AvPlay 浅色观感统一）已撤——女优列表页
    // 直接吃 App 环境主题（深色），与本页渐变底同口径；它
    // 自带的深色霓虹小部件不在内嵌路径上。
    return ActressListPage(
      key: ValueKey('nvku-actress-list-$_dbEpoch'),
      repository: widget.repository,
      store: widget.store,
      database: widget.database,
      showTitle: false,
      // 2026-11-21 用户令：女优页签里不许再冒第二个搜索框——搜索只用
      // 顶栏那一条，本页监听同一个输入框（搜索框置顶、不随列表滚）。
      externalSearch: _search,
      // 左上角信息（演员库/人数 + 地球站点筛选）报给本页
      // 顶栏搜索行左侧摆（2026-11-29 版式令）。
      onLeadingChanged: _onActressLeadingChanged,
      // 设置去重（2026-11-29）：名单页把自己的设置弹窗
      // 打开函数报上来，本页齿轮弹层里并作一行，名单页
      // 性别行不再另摆齿轮。
      onSettingsOpener: (opener) => _actressSettingsOpener = opener,
    );
  }
}

class _ActressAvatarCarousel extends StatefulWidget {
  const _ActressAvatarCarousel({required this.entries});

  final List<({String name, String url})> entries;

  @override
  State<_ActressAvatarCarousel> createState() => _ActressAvatarCarouselState();
}

class _ActressAvatarCarouselState extends State<_ActressAvatarCarousel>
    with WidgetsBindingObserver {
  Timer? _timer;
  var _index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restart();
  }

  @override
  void didUpdateWidget(_ActressAvatarCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entries.length != widget.entries.length) {
      _index = 0;
      _restart();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _restart();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _restart() {
    _timer?.cancel();
    _timer = null;
    if (widget.entries.length < 2) return;
    _timer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted) return;
      setState(() => _index = (_index + 1) % widget.entries.length);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entries[_index % widget.entries.length];
    return SizedBox(
      key: const ValueKey('nvku-actress-carousel'),
      width: 20,
      height: 20,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 600),
        child: ClipOval(
          key: ValueKey(entry.url),
          child: ActressAvatarImage(
            name: entry.name,
            candidates: [entry.url],
            placeholder: Icon(
              Icons.face_retouching_natural_outlined,
              color: AvStyle.text,
              size: 18,
            ),
          ),
        ),
      ),
    );
  }
}

/// 首页胶卷带作品池（纯函数，可单测）：首页作品流前段里
/// 有封面、非文件夹的作品；取样轮换走 hourlySample。
List<Drama> nvkuHomeStripPool(List<Drama> works) => [
  for (final drama in works.take(60))
    if (!drama.isFolder && drama.cover.isNotEmpty) drama,
];
