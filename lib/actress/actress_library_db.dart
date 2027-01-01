import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../services/import_debug_log.dart';
import '../services/shield_cdn.dart';
import 'actress_database.dart' show applyActressDbReadPragmas;
import 'actress_db_remote.dart';
import 'actress_db_source.dart';
import 'actress_library_version.dart';
import 'actress_search_match.dart';
import 'actress_magnet_library.dart' show backfillMagnetAutoRegistration;
import 'actress_models.dart'
    show
        actressCanonicalCode,
        actressCodeQueryKey,
        actressNameKey,
        avCodeBareForm,
        canonicalAvCodeKey;

/// 合并演员库页的本地女优库兜底查询：参数化只读 SQL 的形态。
/// 测试注入假实现，真机走 sqflite 独立只读连接。
typedef ActressLibRawQuery =
    Future<List<Map<String, Object?>>> Function(
      String sql, [
      List<Object?>? arguments,
    ]);

/// 库路径解析：回可读库文件的绝对路径；没有可用库回 null。
typedef ActressLibPathResolver = Future<String?> Function();

/// 合并演员库页（assets/actress_library.html）whos 板块的数据库
/// 兜底：在线 whos.tv 取不到/无结果时，网页经宿主桥落到这里查
/// 本地女优库。查询口径照《数据库兜底对接说明》：
///
/// - 操作集：list（latest / rank）、search、works（actress / tag）、
///   actresses、tags、detail，返回字段与页面协议一致；
/// - 分类只按 whos 官方五维组织（最新 / 排行榜 / 演员 / 标签 /
///   厂牌前缀），映射全在查询层做，库文件本体一字不改；库里的
///   主分类、类型名、cate 三套非官方名目不进分类栏；
/// - 硬线排除：类型名明确指向未成年题材的那一类，在所有查询里
///   整体过滤（只过滤结果，不删库数据）。
///
/// 路径由 [ActressDbSource] 生效路径解析——只认导入版
/// （2026-11-29 用户令、2026-11-30 整搬批收口）：只有 imported
/// 槽里经导入激活的库才有路径，外置 MYTV/db 直读兜底已摘除，
/// 未导入时本服务回未就绪、页面出导入引导。开库纪律与
/// 原生库页同款：openDatabase 只读、不传 version、无
/// onCreate/onUpgrade、只读 PRAGMA 组（见
/// [applyActressDbReadPragmas]），独立连接（singleInstance:
/// false），不碰原生页的连接。库文件戳（路径+大小+mtime）变了
/// 就关连接、重开、清表缓存三件一起做，换库后不读旧连接。
class ActressLibraryDbFallback {
  ActressLibraryDbFallback({
    ActressLibPathResolver? pathResolver,
    Future<ActressLibRawQuery?> Function(String path)? opener,
    ActressDbRemoteClient? remoteClient,
    Future<ActressDbAccessMode> Function()? modeLoader,
  }) : _pathResolver = pathResolver ?? _resolveBoundDbPath,
       _opener = opener ?? _openReadOnlyAt,
       _remoteClient = remoteClient,
       _modeLoader = modeLoader,
       // 存量补登记只挂生产默认装配（页面无参构造 / shared）：
       // 注入假路径/假开库的调用方（测试与探库）不许被真实
       // 环境的文件戳检查与补登记拖住或改动。
       _backfillOnOpen = pathResolver == null && opener == null;

  /// 进程级共享实例（桥每次调用复用同一连接）。
  static final ActressLibraryDbFallback shared = ActressLibraryDbFallback();

  final ActressLibPathResolver _pathResolver;
  final Future<ActressLibRawQuery?> Function(String path) _opener;

  /// 远程读取路（双路批）：注入假件供测试；生产默认装配才
  /// 启用（注入假路径/假开库的探库调用方不许被远程路改道）。
  final ActressDbRemoteClient? _remoteClient;
  final Future<ActressDbAccessMode> Function()? _modeLoader;

  bool get _remoteEnabled =>
      _remoteClient != null ||
      (_backfillOnOpen && _modeLoader == null) ||
      _modeLoader != null;

  Future<ActressDbAccessMode> _mode() =>
      (_modeLoader ?? ActressDbAccessModeStore.load)();

  ActressDbRemoteClient get _remote =>
      _remoteClient ?? ActressDbRemoteClient.instance;

  /// 打开前是否先跑一次导入槽磁力分类存量补登记（见
  /// _ensureQuery）。仅默认装配为 true。
  final bool _backfillOnOpen;

  ActressLibRawQuery? _query;
  String? _openStamp;
  Future<ActressLibRawQuery?>? _opening;
  Set<String>? _tables;

  /// 当前打开的库是不是瘦身结构（2026-11-29 瘦身批）：开库
  /// 时按 schema_meta format（缺失时按结构特征）探一次，
  /// _reset 时清。瘦身口径与完整库的差异：videos 没有
  /// m3u8_url/vod_play_url/vod_pubdate/type_name/vod_content
  /// 列，分类在 videos.category、标签在 videos.tags 行内
  /// 文本（'|' 分隔）、剧照在 videos.stills；四张主表
  /// WITHOUT ROWID，排序/取序不许用 rowid。
  bool _isSlim = false;

  /// 瘦身标签计数缓存（一遍扫 videos.tags 在 Dart 侧聚合，
  /// 见 _slimTagCounts）：挂在本次开库上，_reset 时清。
  Map<String, int>? _slimTagCountsCache;

  /// 瘦身探针是否已探过（2026-12-05 加载优化）：每次开库只
  /// 探一次，_reset 时清。
  bool _slimDetected = false;

  /// 瘦身名单合并结果缓存（2026-12-05 加载优化）：_actresses
  /// 无搜索词时要拉全名单（3.2 万行）＋ 60 万行计数现算再在
  /// Dart 侧合并排序，旧实现每翻一页全量重算（本机实测每页
  /// 0.7–1.0 秒）。合并结果挂在本次开库上（库只读、开库内
  /// 不会变），翻页只切片；_reset 时清。
  List<Map<String, dynamic>>? _slimActressRosterCache;

  /// 瘦身演员作品计数缓存（2026-12-05 全局搜索提速）：瘦身库
  /// 没有 index_categories，计数只能 JOIN video_actress（60 万行）
  /// 现算 GROUP BY。旧实现每敲一次搜索、每翻一页都跑一遍，
  /// 是「搜索慢」的主因。库只读、开库内不变，算一次挂到本次
  /// 开库上，_reset 时清。
  Map<String, int>? _slimActressCountsCache;

  /// 分类面结果缓存（2026-12-05 加载优化）：categoryFacets
  /// 无入参、结果只取决于库内容，旧实现每次调用都全表扫一
  /// 遍（厂牌段 SUBSTR/INSTR 扫 51 万行）。挂本次开库，
  /// _reset 时清。
  Map<String, dynamic>? _categoryFacetsCache;

  /// 硬线排除名单：该类型名明确指向未成年题材，查询层整体不
  /// 返回（魔蚁侧同口径：1 个类型名、3,115 部）。
  static const List<String> excludedTypeNames = ['少女萝莉'];

  /// 默认路径解析：走 MYTV 绑定（安卓四路阶梯 / iOS 导入库都在
  /// 绑定层收敛），dbPath 为空 = 没有可用库。
  static Future<String?> _resolveBoundDbPath() async {
    try {
      // 激活批：走来源层生效路径——只有 imported 槽里经导入
      // 激活的库才有路径；未激活（或存量未补记）为空 = 演员库
      // 未激活，本服务回未就绪、页面出导入引导。本服务自带
      // 文件戳失效（路径+大小+mtime），换库必然重开。
      final effective = await ActressDbSource.instance.effectiveDbPath();
      if (effective.isEmpty) return null;
      return effective;
    } catch (_) {
      return null;
    }
  }

  /// 默认开库：独立只读连接，开库纪律与原生库页一致。
  static Future<ActressLibRawQuery?> _openReadOnlyAt(String path) async {
    final file = File(path);
    if (!file.existsSync() || file.lengthSync() == 0) return null;
    final db = await openDatabase(
      path,
      readOnly: true,
      singleInstance: false,
      onOpen: applyActressDbReadPragmas,
    );
    try {
      await db.rawQuery('SELECT COUNT(*) FROM sqlite_master');
    } catch (_) {
      await db.close();
      rethrow;
    }
    return (sql, [arguments]) => db.rawQuery(sql, arguments);
  }

  /// 文件戳：路径 + 大小 + 修改时间。取不到回 null（按未开处理）。
  static String? _stampOf(String path) {
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      final stat = file.statSync();
      return '$path|${stat.size}|${stat.modified.millisecondsSinceEpoch}';
    } catch (_) {
      return null;
    }
  }

  /// 拿到当前可用查询函数：未开则开；戳变则关旧开新。
  /// 测试注入 opener 时不开真库，戳记按路径常量处理。
  Future<ActressLibRawQuery?> _ensureQuery() async {
    final path = await _pathResolver();
    if (path == null || path.isEmpty) {
      _reset();
      return null;
    }
    // 存量补登记（2026-11-28 用户令）：导入槽里有磁力作品却
    // 没登记的库（旧版走女优库激活路导入的合并库等），打开
    // 前自动补一次，用户不用重导。失败不挡开库（补登记函数
    // 内部已吞错）。补登记会改文件，放在文件戳计算之前，戳
    // 按补完后的文件算。仅生产默认装配启用（见
    // _backfillOnOpen）。2026-11-30 整搬批切片 2B 改接搬运
    // 后的 backfillMagnetAutoRegistration：入参就是本次解析
    // 出的生效路径——只认导入版口径下生效路径恒为导入槽
    // 库，与旧 backfillImportedSlot「只写导入槽」同义。
    if (_backfillOnOpen) {
      await backfillMagnetAutoRegistration(path);
    }
    final stamp = _stampOf(path) ?? path;
    if (_query != null && _openStamp == stamp) return _query;
    final opening = _opening;
    if (opening != null && _openStamp == stamp) return opening;
    _reset();
    _openStamp = stamp;
    final future = _opener(path);
    _opening = future;
    final query = await future;
    if (identical(_opening, future)) {
      _opening = null;
      _query = query;
      if (query == null) _openStamp = null;
    }
    return query;
  }

  void _reset() {
    _query = null;
    _opening = null;
    _openStamp = null;
    _tables = null;
    _isSlim = false;
    _slimDetected = false;
    _slimTagCountsCache = null;
    _slimActressRosterCache = null;
    _slimActressCountsCache = null;
    _categoryFacetsCache = null;
    _columnCache.clear();
  }

  /// 瘦身结构探针：schema_meta format 优先；读不到标记时按
  /// 结构特征兜底（videos 有 category+tags 列且无
  /// video_category 表）。探不动按非瘦身（完整库口径）。
  Future<bool> _detectSlim(ActressLibRawQuery query, Set<String> tables) async {
    try {
      if (tables.contains('schema_meta')) {
        final info = await readActressLibraryVersion(query);
        if (info.format.isNotEmpty) return isSlimActressFormat(info.format);
      }
      if (tables.contains('video_category')) return false;
      final cols = await _columnSet(query, 'videos');
      return cols.contains('category') && cols.contains('tags');
    } catch (_) {
      return false;
    }
  }

  Future<Set<String>> _tableSet(ActressLibRawQuery query) async {
    final cached = _tables;
    if (cached != null) return cached;
    final rows = await query(
      "SELECT name FROM sqlite_master WHERE type IN ('table','view')",
    );
    return _tables = {for (final row in rows) row['name']?.toString() ?? ''};
  }

  /// 桥入口：按 op 分发。任何失败回 {ok:false, error}，不抛错。
  Future<Map<String, dynamic>> handle(Map<String, dynamic> params) async {
    try {
      // 双路（2026-12-15 用户令）：远程模式直接远程读；自动
      // 模式本地有库走本地、没库先远程读（整包后台加载完
      // 自动切本地）；加载模式只走本地。
      if (_remoteEnabled) {
        final mode = await _mode();
        if (mode == ActressDbAccessMode.remote) {
          return await _remote.handleOp(params);
        }
        if (mode == ActressDbAccessMode.auto) {
          final local = await _ensureQuery();
          if (local == null) return await _remote.handleOp(params);
          return await _handleLocal(local, params);
        }
      }
      final query = await _ensureQuery();
      if (query == null) {
        return {'ok': false, 'error': '演员库还没激活：请到数据库管理页导入女优库完成激活'};
      }
      return await _handleLocal(query, params);
    } catch (error, stack) {
      return _handleError(error, stack);
    }
  }

  Future<Map<String, dynamic>> _handleLocal(
    ActressLibRawQuery query,
    Map<String, dynamic> params,
  ) async {
    try {
      final tables = await _tableSet(query);
      if (!tables.contains('videos')) {
        return {'ok': false, 'error': '本地女优库结构不完整（缺 videos 表）'};
      }
      // 瘦身探针每开库只探一次（2026-12-05 加载优化）：旧实现
      // 每次 handle 都重查 schema_meta/列集，库结构在一次开
      // 库内不会变，探完缓存到 _reset 为止。
      if (!_slimDetected) {
        _isSlim = await _detectSlim(query, tables);
        _slimDetected = true;
      }
      final op = (params['op'] ?? '').toString();
      switch (op) {
        case 'list':
          return await _list(query, tables, params);
        case 'search':
          return await _search(query, tables, params);
        case 'globalSearch':
          return await _globalSearch(query, tables, params);
        case 'works':
          return await _works(query, tables, params);
        case 'actresses':
          return await _actresses(query, tables, params);
        case 'dropPool':
          return await _dropPool(query, tables);
        case 'tags':
          return await _tags(query, tables);
        case 'detail':
          return await _detail(query, tables, params);
        case 'sameCode':
          return await _sameCode(query, tables, params);
        case 'magnetCategories':
          return await _magnetCategories(query, tables);
        case 'categoryFacets':
          return await _categoryFacets(query, tables);
        case 'categoryWorks':
          return await _categoryWorks(query, tables, params);
        case 'magnetWorks':
          return await _magnetWorks(query, tables, params);
        case 'magnetUrls':
          return await _magnetUrls(query, tables, params);
        default:
          return {'ok': false, 'error': '未知 op：$op'};
      }
    } catch (error, stack) {
      return _handleError(error, stack);
    }
  }

  Map<String, dynamic> _handleError(Object error, StackTrace stack) {
    {
      _reset();
      // 不可用留证（2026-11-28 取消激活批 C4）：异常原文不
      // 上屏（2026-11-27 错误文案中文化令，只回中文），但
      // 必须落定点日志——旧实现把开库/查询异常全吞成一句
      // 「不可用」，真机故障无从定点（诊断 §3）。写日志永
      // 不抛错、不挡本次回话：**不 await**——日志是真文件
      // IO，等它写完才回话会把中文错误呈现卡在文件系统后
      // 面（2026-11-30 回归修复定案：测试假时钟等不到 IO
      // 落定即表现为错误文案不上屏，真机慢盘/目录不可写
      // 时同理拖住上屏；site_library 同组件已有不等待的
      // 记法先例）。
      unawaited(
        ImportDebugLog.record(
          stage: '读库层 ActressLibraryDbFallback.handle',
          error: error,
          stack: stack,
        ).catchError((_) {}),
      );
      return {'ok': false, 'error': '本地女优库不可用，请重新加载数据库'};
    }
  }

  int _page(Map<String, dynamic> params) {
    final page = int.tryParse('${params['page'] ?? 1}') ?? 1;
    return page < 1 ? 1 : page;
  }

  int _limit(Map<String, dynamic> params, {int fallback = 24}) {
    final limit = int.tryParse('${params['limit'] ?? fallback}') ?? fallback;
    return limit < 1 ? 1 : (limit > 50 ? 50 : limit);
  }

  /// 硬线排除谓词。完整库按 type_name 排；瘦身库没有
  /// type_name 列（被排除的那批作品在母库里的主分类是
  /// 「有码」这种大类，按分类排会误伤整类）——瘦身格式
  /// 本身没有可用的排除尺，谓词置空（此事已在批次报告里
  /// 单列为数据格式代价，待主会话裁决，不在本层假装排了）。
  String get _exclusionSql => _isSlim
      ? '1=1'
      : '(v.type_name IS NULL OR v.type_name NOT IN '
            '(${List.filled(excludedTypeNames.length, '?').join(',')}))';

  List<Object?> get _exclusionArgs =>
      _isSlim ? const [] : [...excludedTypeNames];

  /// 列表「最新」排序：完整库按发行日期；瘦身库没有日期
  /// 列，按主键倒序（导入序即新旧序的近似，口径如实）。
  String get _latestOrder =>
      _isSlim ? 'v.vod_id DESC' : 'v.vod_pubdate DESC, v.vod_id DESC';

  /// 播放地址取序：完整库 video_play_urls 是 rowid 表按
  /// rowid（写入序）；瘦身库 WITHOUT ROWID 无 rowid，按
  /// (vod_id, play_url) 主键序里的 play_url 序取。
  /// surrit 盾 CDN 线恒沉队尾（2027-01-01 MissAV 线修复：
  /// 瘦身库字母序让 surrit 永远排 who's 前抢首选，本地线
  /// 免验活、用户每次先撞死线等报错才换线）：非盾线保原
  /// 序先播，MissAV 作备选；只有 surrit 时仍取它。
  String get _playUrlOrder =>
      "(CASE WHEN LOWER(play_url) LIKE '%://surrit.com/%' "
      "OR LOWER(play_url) LIKE '%://%.surrit.com/%' "
      "OR LOWER(play_url) LIKE '%://surrit.com?%' "
      "OR LOWER(play_url) LIKE '%://%.surrit.com?%' "
      'THEN 1 ELSE 0 END), ${_isSlim ? 'play_url' : 'rowid'}';

  String get _itemColumns => _isSlim
      ? 'v.vod_id AS vodId, v.title AS title, v.pic_url AS pic, '
            "'' AS play, '' AS playAlt, '' AS date, "
            'v.category AS typeName, v.category AS category, '
            'v.stills AS stills, v.tags AS tagsText'
      : 'v.vod_id AS vodId, v.title AS title, v.pic_url AS pic, '
            'v.m3u8_url AS play, v.vod_play_url AS playAlt, '
            'v.vod_pubdate AS date, v.type_name AS typeName';

  /// '|' 分隔文本拆列表（瘦身 tags/stills 的行内存法）：
  /// 去空白段、去重、保序。
  static List<String> _splitPipe(Object? raw) {
    final text = raw?.toString() ?? '';
    if (text.isEmpty) return const [];
    final out = <String>[];
    for (final part in text.split('|')) {
      final value = part.trim();
      if (value.isNotEmpty && !out.contains(value)) out.add(value);
    }
    return out;
  }

  /// 瘦身标签命中谓词（videos.tags 是 '|' 分隔文本）：整段
  /// 相等或处于首/中/尾段，四种形态拼 OR，标签名按 LIKE
  /// 转义。返回 (sql, args)，sql 里的别名固定 v。
  (String, List<Object?>) _tagsTextPredicate(String tag) {
    final escaped = _escapeLike(tag);
    return (
      "(v.tags = ? OR v.tags LIKE ? ESCAPE '\\' "
          "OR v.tags LIKE ? ESCAPE '\\' "
          "OR v.tags LIKE ? ESCAPE '\\')",
      [tag, '$escaped|%', '%|$escaped', '%|$escaped|%'],
    );
  }

  Map<String, dynamic> _itemRow(Map<String, Object?> row) {
    final vodId = row['vodId']?.toString() ?? '';
    return {
      'vodId': vodId,
      'title': row['title']?.toString() ?? '',
      'pic': row['pic']?.toString() ?? '',
      'play': row['play']?.toString() ?? '',
      'actress': row['actress']?.toString() ?? '',
      'code': vodId,
      'date': row['date']?.toString() ?? '',
      'typeName': row['typeName']?.toString() ?? '',
      // 瘦身行才带的键（完整库行没有这些键，协议不变）：
      if (row.containsKey('category'))
        'category': row['category']?.toString() ?? '',
      if (row.containsKey('stills')) 'stills': _splitPipe(row['stills']),
      if (row.containsKey('tagsText')) 'tags': _splitPipe(row['tagsText']),
    };
  }

  /// 有播放链接才显示（2026-12-20 用户令「没有播放链接先不要
  /// 显示有播放链接才显示出来」）：8k 新合并进库的作品播放链接
  /// 还没爬下来时整批挂在女优作品列表里，点开全是暂无可播
  /// 线路。作品列表/搜索/相关一律只回带非空播放链接的行
  /// （video_play_urls 任一行非空，磁力行也算有链接、详情
  /// 能走网盘；完整库另认 m3u8_url/vod_play_url 列），链接
  /// 爬到合并进库后自动出现，不删库数据。磁力视图
  /// （_magnetWorks）本身按磁力线路圈作品，不叠这道。
  String _hasPlayLinkSql(Set<String> tables) {
    final parts = <String>[
      if (tables.contains('video_play_urls'))
        'EXISTS (SELECT 1 FROM video_play_urls pu '
            'WHERE pu.vod_id = v.vod_id '
            "AND TRIM(COALESCE(pu.play_url, '')) <> '')",
      if (!_isSlim) ...[
        "TRIM(COALESCE(v.m3u8_url, '')) <> ''",
        "TRIM(COALESCE(v.vod_play_url, '')) <> ''",
      ],
    ];
    return parts.isEmpty ? '1=0' : '(${parts.join(' OR ')})';
  }

  /// 女优作品数表达式（名单/搜索 count）：只数有播放链接的
  /// 可见作品，与详情 countWorks 同一口径。index_categories
  /// 的 video_count 数全部关联作品（含无链接），不再用作
  /// 显示数（2026-12-21 列表 4743 对详情 3045 定根）。
  String _actressPlayableCountExpr(Set<String> tables) {
    if (!tables.contains('videos') || !tables.contains('video_actress')) {
      return '0';
    }
    return '(SELECT COUNT(DISTINCT v.vod_id) FROM actresses a2 '
        'JOIN video_actress va ON va.cate_id = a2.cate_id '
        'JOIN videos v ON v.vod_id = va.vod_id '
        'WHERE a2.name = a.name AND $_exclusionSql '
        'AND ${_hasPlayLinkSql(tables)})';
  }

  /// 作品行查询：带第一女优名；m3u8_url 为空的行依次用播放地址
  /// 表第一条、vod_play_url 兜底出 play。默认只回有播放链接
  /// 的作品（见 [_hasPlayLinkSql]），磁力视图传
  /// [onlyWithPlayLink] false。
  Future<List<Map<String, dynamic>>> _videoRows(
    ActressLibRawQuery query,
    Set<String> tables, {
    required String where,
    required List<Object?> whereArgs,
    required String orderBy,
    List<Object?> orderArgs = const [],
    required int limit,
    required int offset,
    bool onlyWithPlayLink = true,
  }) async {
    if (onlyWithPlayLink) {
      where = '($where) AND ${_hasPlayLinkSql(tables)}';
    }
    final actressExpr =
        tables.contains('video_actress') && tables.contains('actresses')
        ? '(SELECT a.name FROM video_actress va '
              'JOIN actresses a ON a.cate_id = va.cate_id '
              'WHERE va.vod_id = v.vod_id LIMIT 1) AS actress'
        : "'' AS actress";
    final rows = await query(
      'SELECT $_itemColumns, $actressExpr FROM videos v '
      'WHERE $where ORDER BY $orderBy LIMIT ? OFFSET ?',
      [...whereArgs, ...orderArgs, limit, offset],
    );
    final items = <Map<String, dynamic>>[];
    final altByIndex = <int, String>{};
    for (var i = 0; i < rows.length; i++) {
      items.add(_itemRow(rows[i]));
      altByIndex[i] = rows[i]['playAlt']?.toString() ?? '';
    }
    if (tables.contains('video_play_urls')) {
      for (var i = 0; i < items.length; i++) {
        final current = items[i]['play'] as String;
        // play 列本身是 surrit 盾线时也要查表：表里有非盾
        // 线就换它首选（只剩盾线则保留原样仍播 MissAV）。
        if (current.isNotEmpty && !isMissavShieldCdnUrl(current)) continue;
        final urls = await query(
          'SELECT play_url FROM video_play_urls WHERE vod_id = ? '
          'ORDER BY $_playUrlOrder LIMIT 1',
          [items[i]['vodId']],
        );
        if (urls.isNotEmpty) {
          final first = urls.first['play_url']?.toString() ?? '';
          if (first.isNotEmpty &&
              (current.isEmpty || !isMissavShieldCdnUrl(first))) {
            items[i]['play'] = first;
          }
        }
      }
    }
    for (var i = 0; i < items.length; i++) {
      if ((items[i]['play'] as String).isEmpty &&
          (altByIndex[i] ?? '').isNotEmpty) {
        items[i]['play'] = altByIndex[i];
      }
    }
    return items;
  }

  Future<Map<String, dynamic>> _list(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final kind = (params['kind'] ?? 'latest').toString();
    if (kind == 'rank') {
      if (!tables.contains('video_ranking')) {
        return {'ok': false, 'error': '本地库无排行榜数据'};
      }
      final rows = await query(
        'SELECT $_itemColumns FROM video_ranking r '
        'JOIN videos v ON v.vod_id = r.vod_id '
        'WHERE $_exclusionSql AND ${_hasPlayLinkSql(tables)} '
        'ORDER BY r.rowid LIMIT 50',
        _exclusionArgs,
      );
      return {
        'ok': true,
        'items': [for (final row in rows) _itemRow(row)],
      };
    }
    final page = _page(params);
    final limit = _limit(params);
    // 厂牌前缀：vod_id 是小写番号 slug，前缀即厂牌码（官方五维
    // 之一，站上靠 /videos?q=<前缀> 实现，库侧走前缀匹配）。
    final prefix = (params['q'] ?? '').toString().trim().toLowerCase();
    var where = _exclusionSql;
    final args = [..._exclusionArgs];
    if (prefix.isNotEmpty) {
      where += " AND v.vod_id LIKE ? ESCAPE '\\'";
      args.add('${_escapeLike(prefix)}%');
    }
    final items = await _videoRows(
      query,
      tables,
      where: where,
      whereArgs: args,
      orderBy: _latestOrder,
      limit: limit,
      offset: (page - 1) * limit,
    );
    return {'ok': true, 'items': items};
  }

  Future<Map<String, dynamic>> _search(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final raw = (params['q'] ?? '').toString().trim();
    if (raw.isEmpty) return {'ok': true, 'items': const []};
    final page = _page(params);
    final limit = _limit(params);
    final code = raw.toLowerCase();
    final contains = '%${_escapeLike(code)}%';
    // 带渠道序号前缀的番号（001hmnf-071）：库里存的是正番号，
    // 原词对 vod_id 的包含匹配永远落空——输入像番号时把规范
    // 形（小写，见 actressCanonicalCode）也加进 vod_id 匹配，
    // 并与原词同列精确档（排最前）。
    final canon = actressCodeQueryKey(raw) != null
        ? actressCanonicalCode(raw).toLowerCase()
        : '';
    final hasCanon = canon.isNotEmpty && canon != code;
    final items = await _videoRows(
      query,
      tables,
      where:
          "$_exclusionSql AND (v.vod_id LIKE ? ESCAPE '\\' "
          "${hasCanon ? "OR v.vod_id LIKE ? ESCAPE '\\' " : ''}"
          "OR v.title LIKE ? ESCAPE '\\')",
      whereArgs: [
        ..._exclusionArgs,
        contains,
        if (hasCanon) '%${_escapeLike(canon)}%',
        '%${_escapeLike(raw)}%',
      ],
      // 番号精确 > 番号前缀 > 其余包含（接口说明口径）。
      orderBy:
          'CASE WHEN v.vod_id = ? THEN 0 '
          "${hasCanon ? 'WHEN v.vod_id = ? THEN 0 ' : ''}"
          "WHEN v.vod_id LIKE ? ESCAPE '\\' THEN 1 ELSE 2 END, "
          '${_isSlim ? 'v.vod_id DESC' : 'v.vod_pubdate DESC, v.vod_id DESC'}',
      orderArgs: [code, if (hasCanon) canon, '${_escapeLike(code)}%'],
      limit: limit,
      offset: (page - 1) * limit,
    );
    return {'ok': true, 'items': items};
  }

  /// 搜索词的前缀拼写变体（2026-12-05 模糊搜索令）：用户敲
  /// `ssis001`、`ssis 001`、`SSIS_001` 时，库里存的是
  /// `SSIS-001`，前缀索引查不到。这里按字母/数字交界处补出
  /// 常见分隔符拼写一起查（最多 4 条，全走主键前缀，很快）。
  List<String> _searchPrefixVariants(String raw) {
    final lower = raw.trim().toLowerCase();
    if (lower.isEmpty) return const [];
    final variants = <String>[];
    void add(String value) {
      if (value.isEmpty || variants.contains(value)) return;
      if (variants.length >= 4) return;
      variants.add(value);
    }

    add(lower);
    // 抹掉分隔符后的连写、以及字母数字交界补 `-` / `_`。
    final compact = normalizeSearchText(lower);
    add(compact);
    for (final base in [lower, compact]) {
      final match = RegExp(r'^([a-z]+)[-_]?(\d+)$').firstMatch(base);
      if (match == null) continue;
      final letters = match.group(1)!;
      final digits = match.group(2)!;
      add('$letters-$digits');
      add('${letters}_$digits');
    }
    return variants;
  }

  int _cap(Object? value, {required int fallback, required int max}) {
    final parsed = int.tryParse('${value ?? ''}') ?? fallback;
    return parsed < 1 ? 1 : (parsed > max ? max : parsed);
  }

  /// 首页全局搜索专用：一次调用回「演员」与「作品」两段（各自
  /// 带上限与 hasMore）。查的库就是来源层当前生效的那一本
  /// （路径解析与其它 op 同路：外置/导入二选一，不混查）。
  ///
  /// 查询策略（真库 448,277 部实测打底，数字见批次报告）：
  /// - 番号候选精确命中走 vod_id 主键 IN（亚毫秒）；
  /// - vod_id 前缀 LIKE 走主键索引补齐（十毫秒级）；
  /// - 前两步没填满才做包含兜底（vod_id/title 的 %q% LIKE）：
  ///   无命中时是全表扫（秒级），只作最后一段、词长 < 2 不跑；
  ///   旧 search op 的 OR 写法恒全表扫，不在这里沿用。
  /// - 演员按名包含查（actresses 约 3.2 万行小表）：精确 >
  ///   前缀 > 包含，同档按作品数降序；显示层同名合并与演员
  ///   页同口径（actressNameKey 归一、计数取大、头像取首个
  ///   非空），合并在取够候选后做，hasMore 按合并后判。
  /// 硬线排除与其它 op 同口径；actresses 表不在时演员段回空
  /// （不拖垮作品段）。
  Future<Map<String, dynamic>> _globalSearch(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final raw = (params['q'] ?? '').toString().trim();
    if (raw.isEmpty) {
      return {
        'ok': true,
        'actresses': const [],
        'works': const [],
        'actressesHasMore': false,
        'worksHasMore': false,
      };
    }
    final actressLimit = _cap(params['actressLimit'], fallback: 8, max: 24);
    final workLimit = _cap(params['workLimit'], fallback: 12, max: 50);

    // ---- 演员段 ----
    var actresses = <Map<String, dynamic>>[];
    var actressesHasMore = false;
    if (tables.contains('actresses')) {
      final countExpr = _actressPlayableCountExpr(tables);
      // 多取候选给同名合并留余量；合并后仍超上限才算 hasMore，
      // 原始行取满请求数时也按有更多处理（合并只减不会增）。
      final want = (actressLimit + 1) * 2;
      // 人名段也走多词 + 归一（2026-12-05 模糊搜索令：
      // `三上 悠亚` 要能搜到 `三上悠亚`，`三上-悠亚` 同理）。
      final nameClause = buildSearchMatch(columns: ['a.name'], query: raw);
      final rows = await query(
        'SELECT a.name AS name, a.avatar AS avatar'
        ', $countExpr AS cnt '
        'FROM actresses a '
        'WHERE ${nameClause.sql} '
        'ORDER BY CASE WHEN a.name = ? THEN 0 '
        "WHEN a.name LIKE ? ESCAPE '\\' THEN 1 ELSE 2 END"
        ', cnt DESC, a.name ASC '
        'LIMIT ?',
        [
          if (tables.contains('videos') && tables.contains('video_actress'))
            ..._exclusionArgs,
          ...nameClause.args,
          raw,
          '${_escapeLike(raw)}%',
          want,
        ],
      );
      final merged = <Map<String, dynamic>>[];
      final byKey = <String, Map<String, dynamic>>{};
      for (final row in rows) {
        final name = row['name']?.toString() ?? '';
        final key = actressNameKey(name);
        if (key.isEmpty) continue;
        final count = (row['cnt'] as num?)?.toInt() ?? 0;
        final existing = byKey[key];
        if (existing == null) {
          final entry = <String, dynamic>{
            'name': name,
            'avatar': row['avatar']?.toString() ?? '',
            'count': count,
          };
          byKey[key] = entry;
          merged.add(entry);
          continue;
        }
        if (count > ((existing['count'] as num?)?.toInt() ?? 0)) {
          existing['count'] = count;
        }
        if ((existing['avatar'] ?? '').toString().isEmpty) {
          existing['avatar'] = row['avatar']?.toString() ?? '';
        }
      }
      if (_isSlim && merged.isNotEmpty) {
        // 瘦身没有 index_categories 计数：按人名从关联表现算
        // 补进合并结果（同键不同拼写相加，与 _actresses 同
        // 口径）。
        final rawCounts = await _slimActressCounts(query, tables);
        final countsByKey = <String, int>{};
        for (final entry in rawCounts.entries) {
          final key = actressNameKey(entry.key);
          if (key.isEmpty) continue;
          countsByKey[key] = (countsByKey[key] ?? 0) + entry.value;
        }
        for (final entry in merged) {
          entry['count'] =
              countsByKey[actressNameKey(entry['name']?.toString() ?? '')] ?? 0;
        }
      }
      actressesHasMore = merged.length > actressLimit || rows.length >= want;
      actresses = merged.take(actressLimit).toList();
    }

    // ---- 作品段 ----
    final works = <Map<String, dynamic>>[];
    final found = <String>{};
    var seen = 0;
    Future<void> stage(
      Future<List<Map<String, dynamic>>> Function(int want) run,
    ) async {
      if (works.length >= workLimit) return;
      final want = workLimit - works.length + 1;
      final rows = await run(want);
      seen += rows.length;
      for (final row in rows) {
        final id = (row['vodId'] ?? '').toString();
        if (id.isNotEmpty) found.add(id);
        if (works.length < workLimit) works.add(row);
      }
    }

    String notInClause() => found.isEmpty
        ? ''
        : ' AND v.vod_id NOT IN (${List.filled(found.length, '?').join(',')})';

    // 第一段：番号候选精确命中（主键 IN）。
    final candidates = actressSameCodeCandidateIds(vodId: '', code: raw);
    if (candidates.isNotEmpty) {
      final marks = List.filled(candidates.length, '?').join(',');
      await stage(
        (want) => _videoRows(
          query,
          tables,
          where: '$_exclusionSql AND v.vod_id IN ($marks)',
          whereArgs: [..._exclusionArgs, ...candidates],
          orderBy: _latestOrder,
          limit: want,
          offset: 0,
        ),
      );
    }
    // 第二段：vod_id 前缀（主键索引，快）。带分隔符的模糊写法
    // （`ssis001` / `SSIS 001`）先补出 `ssis-001` 这类常见拼写
    // 一起走前缀，命中就不用掉进下面的全表扫。
    final prefixes = _searchPrefixVariants(raw);
    if (prefixes.isNotEmpty) {
      final ors = List.filled(prefixes.length, "v.vod_id LIKE ? ESCAPE '\\'");
      await stage(
        (want) => _videoRows(
          query,
          tables,
          where:
              "$_exclusionSql AND (${ors.join(' OR ')})"
              '${notInClause()}',
          whereArgs: [
            ..._exclusionArgs,
            for (final prefix in prefixes) '${_escapeLike(prefix)}%',
            ...found,
          ],
          orderBy: 'v.vod_id ASC',
          limit: want,
          offset: 0,
        ),
      );
    }
    // 第三段：模糊兜底（一次全表扫，只在没填满且词够长时跑）。
    // 多词 AND + 分隔符归一（`ssis 001`、`三上 あや` 都算），
    // 番号与标题两列的归一形一起比。
    if (raw.length >= 2) {
      final fuzzy = buildSearchMatch(
        columns: ['v.vod_id', 'v.title'],
        query: raw,
      );
      if (fuzzy.sql.isNotEmpty) {
        await stage(
          (want) => _videoRows(
            query,
            tables,
            where: '$_exclusionSql AND ${fuzzy.sql}${notInClause()}',
            whereArgs: [..._exclusionArgs, ...fuzzy.args, ...found],
            orderBy: _latestOrder,
            limit: want,
            offset: 0,
          ),
        );
      }
    }
    // 第四段：按女优名搜作品（2026-12-12 全剧搜索令）：此前
    // 作品段只比番号/标题，输女优名作品段出不来她的片（只有
    // 演员段入口）。video_actress.cate_id 存的就是人名，走
    // EXISTS 关联包含查；idx_va_cate 索引在导入时已落，包含
    // LIKE 走不了索引但只扫关联表一列、命中即停（LIMIT）。
    if (raw.length >= 2 && tables.contains('video_actress')) {
      final byActress = buildSearchMatch(columns: ['va.cate_id'], query: raw);
      if (byActress.sql.isNotEmpty) {
        await stage(
          (want) => _videoRows(
            query,
            tables,
            where:
                '$_exclusionSql AND EXISTS '
                '(SELECT 1 FROM video_actress va '
                'WHERE va.vod_id = v.vod_id AND ${byActress.sql})'
                '${notInClause()}',
            whereArgs: [..._exclusionArgs, ...byActress.args, ...found],
            orderBy: _latestOrder,
            limit: want,
            offset: 0,
          ),
        );
      }
    }
    return {
      'ok': true,
      'actresses': actresses,
      'works': works,
      'actressesHasMore': actressesHasMore,
      'worksHasMore': seen > workLimit,
    };
  }

  Future<Map<String, dynamic>> _works(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final page = _page(params);
    final limit = _limit(params);
    final actress = (params['actress'] ?? '').toString().trim();
    final tag = (params['tag'] ?? '').toString().trim();
    if (actress.isNotEmpty) {
      if (!tables.contains('video_actress') || !tables.contains('actresses')) {
        return {'ok': false, 'error': '本地库无演员关联数据'};
      }
      // 页面传女优名或 cate_id 都收；同名多 cate_id 行（库里同人
      // 常拆两行）按 name 一起命中，不漏作品。
      final items = await _videoRows(
        query,
        tables,
        where:
            '$_exclusionSql AND v.vod_id IN '
            '(SELECT va.vod_id FROM video_actress va '
            'JOIN actresses a ON a.cate_id = va.cate_id '
            'WHERE a.name = ? OR a.cate_id = ?)',
        whereArgs: [..._exclusionArgs, actress, actress],
        orderBy: _latestOrder,
        limit: limit,
        offset: (page - 1) * limit,
      );
      return {'ok': true, 'items': items};
    }
    if (tag.isNotEmpty) {
      if (_isSlim) {
        // 瘦身：标签在 videos.tags 行内文本里，按段命中。
        final (predicate, predicateArgs) = _tagsTextPredicate(tag);
        final items = await _videoRows(
          query,
          tables,
          where: '$_exclusionSql AND $predicate',
          whereArgs: [..._exclusionArgs, ...predicateArgs],
          orderBy: _latestOrder,
          limit: limit,
          offset: (page - 1) * limit,
        );
        return {'ok': true, 'items': items};
      }
      if (!tables.contains('video_tag')) {
        return {'ok': false, 'error': '本地库无标签关联数据'};
      }
      final items = await _videoRows(
        query,
        tables,
        where:
            '$_exclusionSql AND v.vod_id IN '
            '(SELECT vod_id FROM video_tag WHERE tag_name = ?)',
        whereArgs: [..._exclusionArgs, tag],
        orderBy: _latestOrder,
        limit: limit,
        offset: (page - 1) * limit,
      );
      return {'ok': true, 'items': items};
    }
    return {'ok': false, 'error': 'works 需要 actress 或 tag 参数'};
  }

  Future<Map<String, dynamic>> _actresses(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    if (!tables.contains('actresses')) {
      return {'ok': false, 'error': '本地库无演员表'};
    }
    final page = _page(params);
    final limit = _limit(params);
    final q = (params['q'] ?? '').toString().trim();
    if (_isSlim) {
      // 无搜索词的名单合并结果走开库缓存（2026-12-05 加载
      // 优化）：翻页只切片，不再每页全量重算（见
      // _slimActressRosterCache 的说明）。带搜索词的仍现算
      // （SQL 已按名过滤，量级小）。
      if (q.isEmpty && _slimActressRosterCache != null) {
        final merged = _slimActressRosterCache!;
        final start = (page - 1) * limit;
        if (start >= merged.length) {
          return {'ok': true, 'actresses': const []};
        }
        final end = (start + limit).clamp(0, merged.length);
        return {'ok': true, 'actresses': merged.sublist(start, end)};
      }
      // 瘦身：没有 index_categories 计数表，计数从
      // video_actress 按人名现算（同名多 cate_id 行相加，
      // 与原生名单汇总的归并口径一致）；同名合并、头像取
      // 首个非空、按计数倒序在 Dart 侧做（3.2 万行小表）。
      final where = q.isEmpty ? '' : "WHERE a.name LIKE ? ESCAPE '\\'";
      final rows = await query(
        'SELECT a.name AS name, a.avatar AS avatar FROM actresses a '
        '$where ORDER BY a.name ASC',
        [if (q.isNotEmpty) '%${_escapeLike(q)}%'],
      );
      final counts = await _slimActressCounts(query, tables);
      final merged = <Map<String, dynamic>>[];
      final byKey = <String, Map<String, dynamic>>{};
      final countedNames = <String, Set<String>>{};
      for (final row in rows) {
        final name = row['name']?.toString() ?? '';
        final key = actressNameKey(name);
        if (key.isEmpty) continue;
        final existing = byKey[key];
        if (existing == null) {
          final entry = <String, dynamic>{
            'name': name,
            'avatar': row['avatar']?.toString() ?? '',
            'count': counts[name] ?? 0,
          };
          byKey[key] = entry;
          countedNames[key] = {name};
          merged.add(entry);
          continue;
        }
        // 同键不同拼写的名字：计数相加（同一拼写只加一次，
        // counts 已按精确名聚合过）。
        if (countedNames[key]!.add(name)) {
          existing['count'] =
              ((existing['count'] as num?)?.toInt() ?? 0) + (counts[name] ?? 0);
        }
        if ((existing['avatar'] ?? '').toString().isEmpty) {
          existing['avatar'] = row['avatar']?.toString() ?? '';
        }
      }
      merged.sort((a, b) {
        final byCount = ((b['count'] as num?)?.toInt() ?? 0).compareTo(
          (a['count'] as num?)?.toInt() ?? 0,
        );
        return byCount != 0
            ? byCount
            : (a['name'] as String).compareTo(b['name'] as String);
      });
      if (q.isEmpty) {
        _slimActressRosterCache = merged;
      }
      final start = (page - 1) * limit;
      if (start >= merged.length) {
        return {'ok': true, 'actresses': const []};
      }
      final end = (start + limit).clamp(0, merged.length);
      return {'ok': true, 'actresses': merged.sublist(start, end)};
    }
    // 显示数只数有播放链接的可见作品，与详情同一口径。
    final countExpr = _actressPlayableCountExpr(tables);
    final where = q.isEmpty ? '' : "WHERE a.name LIKE ? ESCAPE '\\'";
    final args = <Object?>[
      if (tables.contains('videos') && tables.contains('video_actress'))
        ..._exclusionArgs,
      if (q.isNotEmpty) '%${_escapeLike(q)}%',
      limit,
      (page - 1) * limit,
    ];
    final rows = await query(
      'SELECT a.name AS name, a.avatar AS avatar'
      ', $countExpr AS cnt '
      'FROM actresses a $where '
      'ORDER BY cnt DESC, a.name ASC '
      'LIMIT ? OFFSET ?',
      args,
    );
    return {
      'ok': true,
      'actresses': [
        for (final row in rows)
          {
            'name': row['name']?.toString() ?? '',
            'avatar': row['avatar']?.toString() ?? '',
            'count': (row['cnt'] as num?)?.toInt() ?? 0,
          },
      ],
    };
  }

  /// 游戏掉落池（2026-11-29 游戏爆女优男优批）：全名册一次
  /// 读全——每位演员给登记名、头像、性别、实际作品数，外加
  /// 「本人作品封面候选」（只给没头像的人凑：联表扫她名下
  /// 作品的 pic_url，Dart 侧蓄水池抽样每人最多 8 张；图只
  /// 出自她本人作品，不许串人）。同名合并口径与 _actresses
  /// 一致：归一键合并、计数按不同拼写各加一次、头像/性别
  /// 取首个非空。通用标注行「素人」不是真人，不入池。
  Future<Map<String, dynamic>> _dropPool(
    ActressLibRawQuery query,
    Set<String> tables,
  ) async {
    if (!tables.contains('actresses')) {
      return {'ok': false, 'error': '本地库无演员表'};
    }
    final actressCols = await _columnSet(query, 'actresses');
    final sexExpr = actressCols.contains('sex') ? 'a.sex' : "''";
    final rows = await query(
      'SELECT a.name AS name, a.avatar AS avatar, $sexExpr AS sex '
      'FROM actresses a ORDER BY a.name ASC',
    );
    // 作品数：瘦身走关联表现算；完整库有 index_categories
    // 计数表就走索引表（与 _actresses 同口径）。
    // 没有关联表 = 这个库根本算不出作品数，那给的是「未知」
    // （-1），不是「0 部」——服务层的「作品 0 部不爆」只认
    // 真数出来的 0（2026-12-03 用户令）。
    final countsKnown =
        tables.contains('video_actress') && tables.contains('videos');
    final counts = <String, int>{};
    if (countsKnown) {
      final countRows = await query(
        'SELECT a.name AS name, COUNT(DISTINCT v.vod_id) AS c '
        'FROM video_actress va '
        'JOIN actresses a ON a.cate_id = va.cate_id '
        'JOIN videos v ON v.vod_id = va.vod_id '
        'WHERE $_exclusionSql AND ${_hasPlayLinkSql(tables)} '
        'GROUP BY a.name',
        _exclusionArgs,
      );
      for (final row in countRows) {
        counts[row['name']?.toString() ?? ''] =
            (row['c'] as num?)?.toInt() ?? 0;
      }
    }
    // 没头像者的本人作品封面候选（蓄水池抽样，种子固定只为
    // 单测可复现；抽谁在服务层出卡/绑定时再随机）。
    final imagesByName = <String, List<String>>{};
    if (tables.contains('video_actress') && tables.contains('videos')) {
      final coverRows = await query(
        'SELECT a.name AS name, v.pic_url AS pic FROM video_actress va '
        'JOIN actresses a ON a.cate_id = va.cate_id '
        'JOIN videos v ON v.vod_id = va.vod_id '
        "WHERE (a.avatar IS NULL OR a.avatar = '') "
        "AND v.pic_url IS NOT NULL AND v.pic_url <> ''",
      );
      final seen = <String, int>{};
      final rng = math.Random(20261129);
      for (final row in coverRows) {
        final name = row['name']?.toString() ?? '';
        final pic = row['pic']?.toString() ?? '';
        if (name.isEmpty || pic.isEmpty) continue;
        final list = imagesByName.putIfAbsent(name, () => <String>[]);
        final n = seen[name] = (seen[name] ?? 0) + 1;
        if (list.length < 8) {
          list.add(pic);
        } else if (rng.nextInt(n) < 8) {
          list[rng.nextInt(list.length)] = pic;
        }
      }
    }
    final merged = <String, Map<String, dynamic>>{};
    final countedNames = <String, Set<String>>{};
    for (final row in rows) {
      final name = row['name']?.toString() ?? '';
      final key = actressNameKey(name);
      if (key.isEmpty || name == '素人') continue;
      final entry = merged.putIfAbsent(
        key,
        () => <String, dynamic>{
          'name': name,
          'avatar': '',
          'sex': '',
          'count': 0,
          'images': <String>[],
        },
      );
      if ((entry['avatar'] as String).isEmpty) {
        entry['avatar'] = row['avatar']?.toString() ?? '';
      }
      if ((entry['sex'] as String).isEmpty) {
        entry['sex'] = row['sex']?.toString() ?? '';
      }
      if (countedNames.putIfAbsent(key, () => <String>{}).add(name)) {
        entry['count'] = countsKnown
            ? (entry['count'] as int) + (counts[name] ?? 0)
            : -1;
        final imgs = imagesByName[name];
        if (imgs != null) {
          final mergedImgs = entry['images'] as List<String>;
          for (final img in imgs) {
            if (mergedImgs.length < 8 && !mergedImgs.contains(img)) {
              mergedImgs.add(img);
            }
          }
        }
      }
    }
    return {'ok': true, 'pool': merged.values.toList()};
  }

  /// 瘦身演员作品计数（2026-12-05 全局搜索提速）：按精确名
  /// 聚合 video_actress 的行数，算一次挂本次开库（见
  /// _slimActressCountsCache）。搜索、名单页共用这一份。
  Future<Map<String, int>> _slimActressCounts(
    ActressLibRawQuery query,
    Set<String> tables,
  ) async {
    final cached = _slimActressCountsCache;
    if (cached != null) return cached;
    final rows = await query(
      'SELECT a.name AS name, COUNT(DISTINCT v.vod_id) AS c '
      'FROM video_actress va '
      'JOIN actresses a ON a.cate_id = va.cate_id '
      'JOIN videos v ON v.vod_id = va.vod_id '
      'WHERE $_exclusionSql AND ${_hasPlayLinkSql(tables)} '
      'GROUP BY a.name',
      _exclusionArgs,
    );
    final counts = <String, int>{
      for (final row in rows)
        row['name']?.toString() ?? '': (row['c'] as num?)?.toInt() ?? 0,
    };
    return _slimActressCountsCache = counts;
  }

  /// 瘦身标签计数：一遍扫 videos.tags（'|' 分隔文本）在
  /// Dart 侧聚合（数据批实测单条 LIKE 计数 292ms，逐标签
  /// 扫不可行；一遍聚合后缓存到本次开库）。
  Future<Map<String, int>> _slimTagCounts(ActressLibRawQuery query) async {
    final cached = _slimTagCountsCache;
    if (cached != null) return cached;
    final rows = await query(
      "SELECT tags FROM videos WHERE tags IS NOT NULL AND tags <> ''",
    );
    final counts = <String, int>{};
    for (final row in rows) {
      for (final tag in _splitPipe(row['tags'])) {
        counts[tag] = (counts[tag] ?? 0) + 1;
      }
    }
    return _slimTagCountsCache = counts;
  }

  Future<Map<String, dynamic>> _tags(
    ActressLibRawQuery query,
    Set<String> tables,
  ) async {
    final excluded = excludedTypeNames;
    final placeholders = List.filled(excluded.length, '?').join(',');
    if (_isSlim) {
      final counts = await _slimTagCounts(query);
      final entries =
          [
            for (final entry in counts.entries)
              if (!excluded.contains(entry.key)) entry,
          ]..sort((a, b) {
            final byCount = b.value.compareTo(a.value);
            return byCount != 0 ? byCount : a.key.compareTo(b.key);
          });
      return {
        'ok': true,
        'tags': [
          for (final entry in entries.take(120))
            {'name': entry.key, 'count': entry.value},
        ],
      };
    }
    if (tables.contains('index_categories')) {
      final rows = await query(
        'SELECT category_name AS name, video_count AS cnt '
        'FROM index_categories '
        "WHERE category_type = 'tag' AND category_name NOT IN "
        '($placeholders) '
        'ORDER BY video_count DESC LIMIT 120',
        [...excluded],
      );
      return {
        'ok': true,
        'tags': [
          for (final row in rows)
            {
              'name': row['name']?.toString() ?? '',
              'count': (row['cnt'] as num?)?.toInt() ?? 0,
            },
        ],
      };
    }
    if (tables.contains('video_tag')) {
      final rows = await query(
        'SELECT tag_name AS name, COUNT(*) AS cnt FROM video_tag '
        'WHERE tag_name NOT IN ($placeholders) '
        'GROUP BY tag_name ORDER BY cnt DESC LIMIT 120',
        [...excluded],
      );
      return {
        'ok': true,
        'tags': [
          for (final row in rows)
            {
              'name': row['name']?.toString() ?? '',
              'count': (row['cnt'] as num?)?.toInt() ?? 0,
            },
        ],
      };
    }
    return {'ok': false, 'error': '本地库无标签数据'};
  }

  /// 磁力登记表在场探针：合并只写导入槽，登记表只可能出现在
  /// 导入槽库里；生效库不是导入槽时这两张表不存在、磁力分类
  /// 自然为空——页面侧的「仅导入槽生效时显示」靠这一条成立。
  bool _hasMagnetTables(Set<String> tables) =>
      tables.contains('magnet_libraries') &&
      tables.contains('magnet_library_works');

  /// 「带磁力线路的作品」子查询谓词（磁力视图的成员尺，与
  /// _magnetUrls 的判定同口径：play_from = 'magnet' 或地址以
  /// magnet: 开头；play_from 列不在的库只走地址尺）。没有
  /// video_play_urls 表回 null（该库无从谈磁力视图）。
  Future<String?> _magnetUrlScopeSql(
    ActressLibRawQuery query,
    Set<String> tables,
  ) async {
    if (!tables.contains('video_play_urls')) return null;
    final playUrlCols = await _columnSet(query, 'video_play_urls');
    final magnetWhere = playUrlCols.contains('play_from')
        ? "(LOWER(TRIM(COALESCE(play_from, ''))) = 'magnet' "
              "OR LOWER(TRIM(play_url)) LIKE 'magnet:%')"
        : "LOWER(TRIM(play_url)) LIKE 'magnet:%'";
    return 'v.vod_id IN (SELECT vod_id FROM video_play_urls '
        'WHERE $magnetWhere)';
  }

  /// 磁力视图的范围谓词（分类/计数/列表共用一把尺）：成员 =
  /// 带磁力线路的作品 ∪ 磁力登记作品（登记表在场时）。数据源
  /// 抽象点在这里：现行导入槽靠登记表 + 磁力线路双尺；将来
  /// 磁力按女优库字段并入合并库（无登记表）时只剩磁力线路一
  /// 尺，谓词自动收敛、页面不用改。category 非空时再叠分类：
  /// 主分类命中且是成员，或登记在本分类下。
  Future<({String sql, List<Object?> args})> _magnetScope(
    ActressLibRawQuery query,
    Set<String> tables, {
    String category = '',
  }) async {
    final hasMagnet = await _magnetUrlScopeSql(query, tables);
    final hasReg = _hasMagnetTables(tables);
    final membershipTerms = <String>[
      if (hasMagnet != null) hasMagnet,
      if (hasReg) 'v.vod_id IN (SELECT vod_id FROM magnet_library_works)',
    ];
    final membership = membershipTerms.isEmpty
        ? null
        : '(${membershipTerms.join(' OR ')})';
    if (category.isEmpty) {
      return (sql: membership ?? '1=0', args: const <Object?>[]);
    }
    final terms = <String>[];
    final args = <Object?>[];
    if (membership != null && tables.contains('video_category')) {
      terms.add(
        '(v.vod_id IN (SELECT vod_id FROM video_category '
        'WHERE main_category = ?) AND $membership)',
      );
      args.add(category);
    }
    if (membership != null && _isSlim) {
      // 瘦身：分类在 videos.category 行内列上。
      terms.add('(v.category = ? AND $membership)');
      args.add(category);
    }
    if (hasReg) {
      terms.add(
        'v.vod_id IN (SELECT mlw.vod_id FROM magnet_library_works mlw '
        'JOIN magnet_libraries ml ON ml.id = mlw.library_id '
        'WHERE ml.category = ?)',
      );
      args.add(category);
    }
    return (sql: terms.isEmpty ? '1=0' : '(${terms.join(' OR ')})', args: args);
  }

  /// 磁力分类组（演员库分类栏 + 磁力列表页筛选共用）：分类名
  /// 与计数同走 _magnetScope 一把尺（计数 = 该分类下磁力成员
  /// 去重数）。登记表在场且有切片时分类名以登记为准；不在场
  /// （合并库口径）时从磁力成员的主分类现算。登记表在场但一
  /// 个切片都没有（别的流程建出的空表、或登记被删空）时不能
  /// 让空登记把现算堵死——同样落到现算（2026-11-28 补登记批
  /// 查实：整库导入路不写登记，空表短路是分类不显示的口子
  /// 之一；正路是导入/打开时把登记补上，见数据层
  /// ensureAutoRegistered）。
  Future<Map<String, dynamic>> _magnetCategories(
    ActressLibRawQuery query,
    Set<String> tables,
  ) async {
    if (_hasMagnetTables(tables)) {
      final rows = await query(
        'SELECT category AS name FROM magnet_libraries '
        "WHERE TRIM(category) <> '' GROUP BY category ORDER BY category",
      );
      final categories = <Map<String, dynamic>>[];
      for (final row in rows) {
        final name = row['name']?.toString() ?? '';
        if (name.isEmpty) continue;
        final scope = await _magnetScope(query, tables, category: name);
        final counted = await query(
          'SELECT COUNT(DISTINCT vod_id) AS c FROM ('
          'SELECT v.vod_id AS vod_id FROM videos v WHERE ${scope.sql})',
          scope.args,
        );
        categories.add({
          'name': name,
          'count': counted.isEmpty
              ? 0
              : (counted.first['c'] as num?)?.toInt() ?? 0,
        });
      }
      if (categories.isNotEmpty) {
        return {'ok': true, 'categories': categories};
      }
      // 空登记：落到下面的现算，不回空列表。
    }
    final hasMagnet = await _magnetUrlScopeSql(query, tables);
    if (hasMagnet == null) {
      return {'ok': true, 'categories': const []};
    }
    if (_isSlim) {
      // 瘦身现算：分类读 videos.category。
      final rows = await query(
        'SELECT v.category AS name, COUNT(DISTINCT v.vod_id) AS c '
        'FROM videos v '
        "WHERE TRIM(COALESCE(v.category, '')) <> '' AND $hasMagnet "
        'GROUP BY v.category ORDER BY v.category',
      );
      return {
        'ok': true,
        'categories': [
          for (final row in rows)
            if ((row['name']?.toString() ?? '').isNotEmpty)
              {
                'name': row['name'].toString(),
                'count': (row['c'] as num?)?.toInt() ?? 0,
              },
        ],
      };
    }
    if (!tables.contains('video_category')) {
      return {'ok': true, 'categories': const []};
    }
    final rows = await query(
      'SELECT vc.main_category AS name, COUNT(DISTINCT vc.vod_id) AS c '
      'FROM video_category vc JOIN videos v ON v.vod_id = vc.vod_id '
      "WHERE TRIM(vc.main_category) <> '' AND $hasMagnet "
      'GROUP BY vc.main_category ORDER BY vc.main_category',
    );
    return {
      'ok': true,
      'categories': [
        for (final row in rows)
          if ((row['name']?.toString() ?? '').isNotEmpty)
            {
              'name': row['name'].toString(),
              'count': (row['c'] as num?)?.toInt() ?? 0,
            },
      ],
    };
  }

  /// 磁力作品列表（演员库磁力分类的数据源；2026-11-28 起
  /// 磁力不单独成页，这是「带磁力的作品」这一视图的查询）：
  /// 范围走 _magnetScope（磁力视图：带磁力线路 ∪ 登记）。
  /// 参数：
  /// - category 非空 = 单个分类；为空 = 全部磁力作品；
  /// - q 非空 = 按番号/标题包含搜索（叠加在范围之上）；
  /// - page/limit 分页同全仓口径。结果带 total（同谓词去重
  ///   计数），页面显示「共 N 部」与判尾页用。
  /// MissAV 框架映射输入（2026-11-29 自火蚁合并批搬入的凡
  /// 人桥等价物）：当前库的主分类清单 + 厂牌清单，与
  /// ActressDatabase 的 mainCategoryFacets/brandFacets 同
  /// 口径（原生页经桥取数，映射在页内现算、换库重算）。
  Future<Map<String, dynamic>> _categoryFacets(
    ActressLibRawQuery query,
    Set<String> tables,
  ) async {
    // 结果只取决于库内容、无入参：本次开库内算一次就缓存
    // （2026-12-05 加载优化，见 _categoryFacetsCache）。
    final cached = _categoryFacetsCache;
    if (cached != null) return cached;
    final mains = <Map<String, dynamic>>[];
    if (_isSlim) {
      final rows = await query(
        "SELECT COALESCE(category, '') AS name, COUNT(*) AS c "
        'FROM videos GROUP BY 1 ORDER BY c DESC',
      );
      for (final row in rows) {
        mains.add({
          'name': row['name']?.toString() ?? '',
          'count': (row['c'] as num?)?.toInt() ?? 0,
        });
      }
    } else if (tables.contains('video_category')) {
      final rows = await query(
        "SELECT COALESCE(main_category, '') AS name, COUNT(*) AS c "
        'FROM video_category GROUP BY 1 ORDER BY c DESC',
      );
      for (final row in rows) {
        mains.add({
          'name': row['name']?.toString() ?? '',
          'count': (row['c'] as num?)?.toInt() ?? 0,
        });
      }
    }
    final brands = <Map<String, dynamic>>[];
    final brandRows = await query(
      "SELECT SUBSTR(vod_id, 1, INSTR(vod_id, '-') - 1) AS brand, "
      'COUNT(*) AS c FROM videos '
      "WHERE INSTR(vod_id, '-') > 1 "
      'GROUP BY brand ORDER BY c DESC, brand ASC LIMIT 60',
    );
    for (final row in brandRows) {
      final brand = row['brand']?.toString() ?? '';
      if (brand.length < 2) continue;
      brands.add({
        'brand': brand.toLowerCase(),
        'count': (row['c'] as num?)?.toInt() ?? 0,
      });
    }
    return _categoryFacetsCache = {
      'ok': true,
      'mains': mains,
      'brands': brands,
    };
  }

  /// MissAV 框架分类的本地作品段（映射口径）：一组库主分
  /// 类名（mains）+ 一组厂牌键（brands），主分类命中任一
  /// 名或番号厂牌命中任一键即归属，两组 OR；谓词与影视库
  /// listLibraryFilms 的 videoCategories/brands 同语义（含
  /// 硬线排除）。两组皆空回空列表（本地没有这类作品，页
  /// 面接在线尾段）。
  Future<Map<String, dynamic>> _categoryWorks(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final mains = <String>[
      for (final value in (params['mains'] as List? ?? const []))
        if (value.toString().trim().isNotEmpty) value.toString().trim(),
    ];
    final brands = <String>[
      for (final value in (params['brands'] as List? ?? const []))
        if (value.toString().trim().isNotEmpty)
          value.toString().trim().toLowerCase(),
    ];
    // 厂商标题证据（2026-12-21 分类数据库批）：日期码厂商
    // （一本道/Caribbeancom/东京热）标题或番号带厂商名即
    // 归属，与主分类/厂牌 OR，口径见 missavMakerEvidence。
    final titleKeywords = <String>[
      for (final value in (params['titleKeywords'] as List? ?? const []))
        if (value.toString().trim().isNotEmpty)
          value.toString().trim().toLowerCase(),
    ];
    if (mains.isEmpty && brands.isEmpty && titleKeywords.isEmpty) {
      return {'ok': true, 'items': const []};
    }
    final branches = <String>[];
    final args = <Object?>[..._exclusionArgs];
    for (final name in mains) {
      if (_isSlim) {
        branches.add('(v.category = ?)');
        args.add(name);
      } else if (tables.contains('video_category')) {
        branches.add(
          '(v.vod_id IN (SELECT vod_id FROM video_category '
          'WHERE main_category = ?))',
        );
        args.add(name);
      }
    }
    if (brands.isNotEmpty) {
      branches.add(
        '(${List.filled(brands.length, "v.vod_id LIKE ? ESCAPE '\\\\'").join(' OR ')})',
      );
      args.addAll([for (final brand in brands) '${_escapeLike(brand)}-%']);
    }
    if (titleKeywords.isNotEmpty) {
      branches.add(
        '(${List.filled(titleKeywords.length, "(LOWER(v.title) LIKE ? ESCAPE '\\\\' OR LOWER(v.vod_id) LIKE ? ESCAPE '\\\\')").join(' OR ')})',
      );
      for (final keyword in titleKeywords) {
        final like = '%${_escapeLike(keyword)}%';
        args.addAll([like, like]);
      }
    }
    if (branches.isEmpty) return {'ok': true, 'items': const []};
    final page = _page(params);
    final limit = _limit(params);
    final items = await _videoRows(
      query,
      tables,
      where: '$_exclusionSql AND (${branches.join(' OR ')})',
      whereArgs: args,
      orderBy: _latestOrder,
      limit: limit,
      offset: (page - 1) * limit,
    );
    return {'ok': true, 'items': items};
  }

  Future<Map<String, dynamic>> _magnetWorks(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final category = (params['category'] ?? '').toString().trim();
    final scope = await _magnetScope(query, tables, category: category);
    var where = '$_exclusionSql AND ${scope.sql}';
    final args = <Object?>[..._exclusionArgs, ...scope.args];
    final q = (params['q'] ?? '').toString().trim();
    if (q.isNotEmpty) {
      where +=
          " AND (v.vod_id LIKE ? ESCAPE '\\' "
          "OR v.title LIKE ? ESCAPE '\\')";
      args.add('%${_escapeLike(q.toLowerCase())}%');
      args.add('%${_escapeLike(q)}%');
    }
    final counted = await query(
      'SELECT COUNT(DISTINCT v.vod_id) AS c FROM videos v WHERE $where',
      args,
    );
    final total = counted.isEmpty
        ? 0
        : (counted.first['c'] as num?)?.toInt() ?? 0;
    if (total == 0) {
      return {'ok': true, 'items': const [], 'total': 0};
    }
    final page = _page(params);
    final limit = _limit(params);
    final items = await _videoRows(
      query,
      tables,
      where: where,
      whereArgs: args,
      orderBy: _latestOrder,
      limit: limit,
      offset: (page - 1) * limit,
      // 磁力视图按磁力线路圈作品，本身即有链接口径。
      onlyWithPlayLink: false,
    );
    return {'ok': true, 'items': items, 'total': total};
  }

  /// 一批作品的磁力地址（卡片三态徽标合成用）：只回带磁力
  /// 线路的作品，键是 vod_id。判定两道尺与数据层同口径：
  /// play_from = 'magnet' 或地址本身以 magnet: 开头。
  Future<Map<String, dynamic>> _magnetUrls(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final raw = params['vodIds'];
    final vodIds = <String>[
      if (raw is List)
        for (final value in raw)
          if (value.toString().isNotEmpty) value.toString(),
    ];
    if (vodIds.isEmpty || !tables.contains('video_play_urls')) {
      return {'ok': true, 'urls': const <String, List<String>>{}};
    }
    final urls = <String, List<String>>{};
    // play_from 列不在的库只走地址尺（列在场判定与 _detail 同
    // 口径，免得可选列把整批查询打挂）。
    final playUrlCols = await _columnSet(query, 'video_play_urls');
    final magnetWhere = playUrlCols.contains('play_from')
        ? "(LOWER(TRIM(COALESCE(play_from, ''))) = 'magnet' "
              "OR LOWER(TRIM(play_url)) LIKE 'magnet:%')"
        : "LOWER(TRIM(play_url)) LIKE 'magnet:%'";
    // 分批查，避开 SQLite 变量上限（与魔蚁侧同为 400 一批）。
    for (var start = 0; start < vodIds.length; start += 400) {
      final batch = vodIds.sublist(
        start,
        start + 400 > vodIds.length ? vodIds.length : start + 400,
      );
      final marks = List.filled(batch.length, '?').join(',');
      final rows = await query(
        'SELECT vod_id, play_url FROM video_play_urls '
        'WHERE vod_id IN ($marks) AND $magnetWhere '
        'ORDER BY $_playUrlOrder',
        batch,
      );
      for (final row in rows) {
        final vodId = row['vod_id']?.toString() ?? '';
        final url = row['play_url']?.toString() ?? '';
        if (vodId.isEmpty || url.isEmpty) continue;
        final list = urls.putIfAbsent(vodId, () => <String>[]);
        if (!list.contains(url)) list.add(url);
      }
    }
    return {'ok': true, 'urls': urls};
  }

  Future<Map<String, dynamic>> _detail(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final vodId = (params['vodId'] ?? '').toString().trim().toLowerCase();
    if (vodId.isEmpty) return {'ok': false, 'error': '缺少 vodId'};
    final rows = await query(
      'SELECT $_itemColumns FROM videos v WHERE v.vod_id = ? '
      'AND $_exclusionSql LIMIT 1',
      [vodId, ..._exclusionArgs],
    );
    if (rows.isEmpty) return {'ok': false, 'error': '本地库无此番号'};
    final item = _itemRow(rows.first);

    // 播放地址以 video_play_urls 为准（多条 = 多线路），本表无行
    // 时退 m3u8_url / vod_play_url（接口说明口径）。
    final playUrls = <String>[];
    // 与 playUrls 平行的站点来源标记（play_from：黄色仓库
    // hsck / 8k影库等），详情站源卡按它显示来源。
    final playSources = <String>[];
    final columnExpiryByUrl = <String, String>{};
    void addUrl(String url, [String source = '']) {
      final trimmed = url.trim();
      if (trimmed.isNotEmpty && !playUrls.contains(trimmed)) {
        playUrls.add(trimmed);
        playSources.add(source.trim());
      }
    }

    if (tables.contains('video_play_urls')) {
      final playUrlCols = await _columnSet(query, 'video_play_urls');
      final fromCol = playUrlCols.contains('play_from')
          ? 'play_from'
          : "'' AS play_from";
      // 瘦身库（2027-01-02）：到期日回填进 video_play_urls.expires_at，
      // meta 附属表不再存 play_url 全文；有列就优先读列。
      final expiryCol = playUrlCols.contains('expires_at')
          ? 'expires_at'
          : "'' AS expires_at";
      final urls = await query(
        'SELECT play_url, $fromCol, $expiryCol FROM video_play_urls '
        'WHERE vod_id = ? ORDER BY $_playUrlOrder LIMIT 8',
        [vodId],
      );
      for (final row in urls) {
        final url = row['play_url']?.toString().trim() ?? '';
        addUrl(url, row['play_from']?.toString() ?? '');
        final expiresAt = row['expires_at']?.toString().trim() ?? '';
        if (url.isNotEmpty && expiresAt.isNotEmpty) {
          columnExpiryByUrl[url] = expiresAt;
        }
      }
    }
    addUrl(item['play'] as String);
    addUrl(rows.first['playAlt']?.toString() ?? '');
    // play/playAlt 列补进来的 surrit 也沉队尾（SQL 取序只
    // 管表内行，列里那条可能排在 who's 前）：与来源标记
    // 成对稳定分区，非盾先播、MissAV 备选、单线不变。
    if (playUrls.length > 1) {
      final paired = shieldCdnLast([
        for (var i = 0; i < playUrls.length; i++)
          (url: playUrls[i], source: playSources[i]),
      ], (e) => e.url);
      playUrls
        ..clear()
        ..addAll([for (final e in paired) e.url]);
      playSources
        ..clear()
        ..addAll([for (final e in paired) e.source]);
    }
    if (playUrls.isNotEmpty) item['play'] = playUrls.first;

    // 线路时效附属表（2027-01-01 详情页到期显示）：爬虫合并
    // 进来的 `<站>_play_url_meta(vod_id, play_url, expires_at)`
    // 按 play_url 对齐回与 playUrls 平行的 playExpiries。表/列
    // 不在（旧库）就整段跳过回空串，绝不让可选附属表把详情
    // 查询打挂。
    final expiryByUrl = <String, String>{...columnExpiryByUrl};
    for (final table in tables) {
      if (!table.endsWith('_play_url_meta')) continue;
      try {
        final metaCols = await _columnSet(query, table);
        if (!metaCols.contains('expires_at') ||
            !metaCols.contains('play_url') ||
            !metaCols.contains('vod_id')) {
          continue;
        }
        final metaRows = await query(
          'SELECT play_url, expires_at FROM $table WHERE vod_id = ?',
          [vodId],
        );
        for (final row in metaRows) {
          final url = row['play_url']?.toString().trim() ?? '';
          final expiresAt = row['expires_at']?.toString().trim() ?? '';
          if (url.isNotEmpty && expiresAt.isNotEmpty) {
            expiryByUrl.putIfAbsent(url, () => expiresAt);
          }
        }
      } catch (_) {
        // 附属表结构对不上就当没有时效信息，详情照常回。
      }
    }
    final playExpiries = [
      for (final url in playUrls) expiryByUrl[url] ?? '',
    ];

    // 库内磁力线路（详情页「磁力（库内）」区用）：单独全量取，
    // 不受上面多线路 8 条上限影响；判定两道尺同 _magnetUrls。
    var magnetUrls = <String>[];
    if (tables.contains('video_play_urls')) {
      final single = await _magnetUrls(query, tables, {
        'vodIds': [vodId],
      });
      final byWork = single['urls'];
      if (byWork is Map && byWork[vodId] is List) {
        magnetUrls = [for (final url in byWork[vodId] as List) url.toString()];
      }
    }

    var actresses = <String>[];
    var actressInfo = <Map<String, dynamic>>[];
    if (tables.contains('video_actress') && tables.contains('actresses')) {
      final names = await query(
        'SELECT a.name AS name FROM video_actress va '
        'JOIN actresses a ON a.cate_id = va.cate_id '
        'WHERE va.vod_id = ? ORDER BY a.name',
        [vodId],
      );
      actresses = [
        for (final row in names)
          if ((row['name']?.toString() ?? '').isNotEmpty)
            row['name'].toString(),
      ];
      // 演员头像（详情页演员区用）：actresses.avatar 列在才查，
      // 没有该列就只回名字、头像留空（详情页回落首字占位）。
      final actressCols = await _columnSet(query, 'actresses');
      if (actressCols.contains('avatar')) {
        final rows = await query(
          'SELECT a.name AS name, a.avatar AS avatar FROM video_actress va '
          'JOIN actresses a ON a.cate_id = va.cate_id '
          'WHERE va.vod_id = ? ORDER BY a.name',
          [vodId],
        );
        actressInfo = [
          for (final row in rows)
            if ((row['name']?.toString() ?? '').isNotEmpty)
              {
                'name': row['name'].toString(),
                'avatar': row['avatar']?.toString() ?? '',
              },
        ];
      } else {
        actressInfo = [
          for (final name in actresses) {'name': name, 'avatar': ''},
        ];
      }
    }

    // 简介（详情页用）：videos.content 列在才查，没有就留空，
    // 详情页不显示简介区（不编内容）。
    final videoCols = await _columnSet(query, 'videos');
    if (videoCols.contains('content')) {
      final rows = await query(
        'SELECT content AS content FROM videos WHERE vod_id = ? LIMIT 1',
        [vodId],
      );
      if (rows.isNotEmpty) {
        item['content'] = rows.first['content']?.toString() ?? '';
      }
    }

    var tags = <String>[];
    if (tables.contains('video_tag')) {
      final names = await query(
        'SELECT tag_name AS name FROM video_tag WHERE vod_id = ? '
        'ORDER BY tag_name LIMIT 20',
        [vodId],
      );
      tags = [
        for (final row in names)
          if ((row['name']?.toString() ?? '').isNotEmpty)
            row['name'].toString(),
      ];
    } else if (_isSlim) {
      // 瘦身：标签已随 _itemColumns 的 tagsText 拆进 item。
      final rawTags = item['tags'];
      if (rawTags is List) {
        tags = [for (final tag in rawTags) tag.toString()];
      }
    }

    var related = <Map<String, dynamic>>[];
    if (actresses.isNotEmpty) {
      related = await _videoRows(
        query,
        tables,
        where:
            '$_exclusionSql AND v.vod_id <> ? AND v.vod_id IN '
            '(SELECT va.vod_id FROM video_actress va '
            'JOIN actresses a ON a.cate_id = va.cate_id '
            'WHERE a.name = ?)',
        whereArgs: [..._exclusionArgs, vodId, actresses.first],
        orderBy: _latestOrder,
        limit: 12,
        offset: 0,
      );
    }
    if (related.isEmpty && (item['typeName'] as String).isNotEmpty) {
      related = await _videoRows(
        query,
        tables,
        // 瘦身库的 typeName 就是 videos.category 行内列。
        where: _isSlim
            ? '$_exclusionSql AND v.vod_id <> ? AND v.category = ?'
            : '$_exclusionSql AND v.vod_id <> ? AND v.type_name = ?',
        whereArgs: [..._exclusionArgs, vodId, item['typeName']],
        orderBy: _latestOrder,
        limit: 12,
        offset: 0,
      );
    }

    return {
      'ok': true,
      'item': {
        ...item,
        'playUrls': playUrls,
        'playSources': playSources,
        'playExpiries': playExpiries,
        'magnetUrls': magnetUrls,
        'actresses': actresses,
        'actressInfo': actressInfo,
        'tags': tags,
        'related': related,
      },
    };
  }

  /// 同番号互补（详情页专用）：本行简介为空、同行演员没头像
  /// 时，按归一化番号找库里**其他同番号行**借数据——简介取
  /// 最长的一份非空 content，同番号行演员头像原样回（名字
  /// 匹配与地址可用判定在详情页/头像链做）。来源只限库内同
  /// 番号行，不外呼、不编造；全程只读，不回写库。
  ///
  /// 查询口径：候选 slug 集（见 [actressSameCodeCandidateIds]，
  /// ≤24 个）走 vod_id 主键 IN 命中，不全表扫；简介只取 1
  /// 行（按 LENGTH 降序），头像最多 64 行；硬线排除与其它
  /// 操作同口径（$_exclusionSql）在每条查询里都在。
  Future<Map<String, dynamic>> _sameCode(
    ActressLibRawQuery query,
    Set<String> tables,
    Map<String, dynamic> params,
  ) async {
    final vodId = (params['vodId'] ?? '').toString().trim().toLowerCase();
    final code = (params['code'] ?? '').toString().trim();
    if (vodId.isEmpty && code.isEmpty) {
      return {'ok': false, 'error': '缺少番号'};
    }
    final candidates = actressSameCodeCandidateIds(vodId: vodId, code: code);
    if (candidates.isEmpty) {
      return {'ok': true, 'content': '', 'avatars': const []};
    }
    final inMarks = List.filled(candidates.length, '?').join(',');
    // 本行自己排除（按番号入口没有本行 id 时不排除：借到
    // 「自己」的内容/头像也是正解）。
    final selfSql = vodId.isEmpty ? '' : ' AND v.vod_id <> ?';
    List<Object?> scopeArgs() => [
      ...candidates,
      if (vodId.isNotEmpty) vodId,
      ..._exclusionArgs,
    ];

    var content = '';
    final videoCols = await _columnSet(query, 'videos');
    if (videoCols.contains('content')) {
      final rows = await query(
        'SELECT v.content AS content FROM videos v '
        'WHERE v.vod_id IN ($inMarks)$selfSql AND $_exclusionSql '
        "AND v.content IS NOT NULL AND TRIM(v.content) <> '' "
        'ORDER BY LENGTH(v.content) DESC LIMIT 1',
        scopeArgs(),
      );
      if (rows.isNotEmpty) {
        content = rows.first['content']?.toString().trim() ?? '';
      }
    }

    var avatars = <Map<String, dynamic>>[];
    if (tables.contains('video_actress') && tables.contains('actresses')) {
      final actressCols = await _columnSet(query, 'actresses');
      if (actressCols.contains('avatar')) {
        final rows = await query(
          'SELECT a.name AS name, a.avatar AS avatar FROM video_actress va '
          'JOIN actresses a ON a.cate_id = va.cate_id '
          'JOIN videos v ON v.vod_id = va.vod_id '
          'WHERE va.vod_id IN ($inMarks)$selfSql AND $_exclusionSql '
          "AND a.avatar IS NOT NULL AND TRIM(a.avatar) <> '' "
          'LIMIT 64',
          scopeArgs(),
        );
        avatars = [
          for (final row in rows)
            if ((row['name']?.toString() ?? '').isNotEmpty)
              {
                'name': row['name'].toString(),
                'avatar': row['avatar']?.toString() ?? '',
              },
        ];
      }
    }
    return {'ok': true, 'content': content, 'avatars': avatars};
  }

  /// 表的列名集（PRAGMA table_info）：给可选列（content /
  /// avatar 这类不是每版库都有的列）做在场判定，查不到/出
  /// 错按无列处理，绝不让可选列把主查询打挂。结果按表缓存，
  /// _reset 时一并清。
  final _columnCache = <String, Set<String>>{};

  Future<Set<String>> _columnSet(ActressLibRawQuery query, String table) async {
    final cached = _columnCache[table];
    if (cached != null) return cached;
    try {
      final rows = await query('PRAGMA table_info($table)');
      return _columnCache[table] = {
        for (final row in rows) row['name']?.toString() ?? '',
      };
    } catch (_) {
      return _columnCache[table] = const {};
    }
  }

  static String _escapeLike(String value) => value
      .replaceAll('\\', '\\\\')
      .replaceAll('%', '\\%')
      .replaceAll('_', '\\_');
}

/// 同番号候选 slug 集（sameCode 操作用）：库里同番号多行只是
/// 写法不同——分隔符（`-` / `_` / 无）× 数字尾零填充宽度不
/// 同（如 ssis-1 / ssis-01 / ssis-001 / ssis_0001）。从本行
/// vodId、入口番号、归一化键三处拆「头＋数字尾」生成有限候
/// 选（≤24 个、去重、含原拼法），供 vod_id 主键 IN 查询命
/// 中——不做全表扫、不做前缀 LIKE。覆盖不到的拼法（分隔符
/// 三种与宽度 +4 之外）如实漏检，不冒充全覆盖。
List<String> actressSameCodeCandidateIds({
  required String vodId,
  required String code,
}) {
  final out = <String>[];
  final seen = <String>{};
  void add(String slug) {
    final text = slug.trim().toLowerCase();
    if (text.isNotEmpty && seen.add(text) && out.length < 24) {
      out.add(text);
    }
  }

  // 一个「头＋数字尾」拆法：头去尾部分隔符后，分隔符三种 ×
  // 数字宽度（归一宽..归一宽+4、上限 8）全组合；头内部带分
  // 隔符的原形态（fc2-ppv- 这类）另按原头补一轮窄宽。
  void expand(String head, String digits) {
    final core = digits.replaceFirst(RegExp(r'^0+'), '');
    final coreDigits = core.isEmpty ? '0' : core;
    final baseHead = head.replaceAll(RegExp(r'[-_]+$'), '');
    if (baseHead.isEmpty && coreDigits.isEmpty) return;
    for (final sep in const ['-', '_', '']) {
      for (
        var w = coreDigits.length;
        w <= coreDigits.length + 4 && w <= 8;
        w++
      ) {
        add('$baseHead$sep${coreDigits.padLeft(w, '0')}');
      }
    }
    if (head != baseHead) {
      for (
        var w = coreDigits.length;
        w <= coreDigits.length + 2 && w <= 8;
        w++
      ) {
        add('$head${coreDigits.padLeft(w, '0')}');
      }
    }
  }

  void expandFrom(String raw) {
    final text = raw.trim().toLowerCase();
    if (text.isEmpty) return;
    add(text);
    final match = RegExp(r'^(.*?)(\d+)$').firstMatch(text);
    if (match != null) expand(match.group(1)!, match.group(2)!);
  }

  expandFrom(vodId);
  // bare 形（剥序号前缀的正番号）先展开：查询带前缀
  //（001hmnf-071）时，正番号一族候选（hmnf-071 等）靠它进
  // 集——候选集有 24 个上限，前缀原形一族放后面补。
  final bare = avCodeBareForm(code);
  if (bare != null) expandFrom(bare);
  expandFrom(code);
  // 规范键再拆一次：入口番号带多余符号时与 slug 拆法互补
  //（如 'SSIS-001' 归一 SSIS1 → ssis-1/ssis-001/... 一族）；
  // 走正番号规范键，前缀形的键拆解与正番号同族。
  final key = canonicalAvCodeKey(code.isNotEmpty ? code : vodId);
  final keyMatch = RegExp(r'^([A-Z]+)(\d+)$').firstMatch(key);
  if (keyMatch != null) {
    expand(keyMatch.group(1)!.toLowerCase(), keyMatch.group(2)!);
  }
  return out;
}
