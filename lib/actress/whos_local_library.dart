import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'actress_database.dart';
import 'actress_film_library.dart';
import 'actress_json_fallback.dart';
import 'whos_json_index.dart';

/// whos 本地兜底库的一条作品。
///
/// 只留目录/搜索/播放要用到的字段：在线 whos.tv 前面挂着 Cloudflare，
/// 取页通道一断整站就是空的，这时全靠这份本地行把内容撑起来。
class WhosLocalWork {
  const WhosLocalWork({
    required this.id,
    required this.title,
    this.cover = '',
    this.playUrl = '',
    this.code = '',
    this.brand = '',
    this.area = '',
    this.year = '',
    this.playFroms = const [],
    this.actress = '',
    this.tags = const [],
  });

  final String id;
  final String title;
  final String cover;
  final String playUrl;
  final String code;
  final String brand;
  final String area;
  final String year;

  /// 库里播放线路的站点来源标记（video_play_urls.play_from
  /// 去重全集，2026-12-21 用户令列表标题标站点来源）；资产/
  /// JSON 模式无逐条来源时为空，卡片不显不编造。
  final List<String> playFroms;

  /// 关联女优名（video_actress 批量补齐，多人 ' / ' 连）：
  /// 标签/番号/女优都要关联（2026-12-21 用户令）——此前
  /// 本地作品转卡把女优名整段丢掉，标签列表与本地流卡片
  /// 只剩标题+番号，看不出是谁的作品。空 = 库里没关联，
  /// 不编造。
  final String actress;

  /// 关联标签（瘦身库 videos.tags 行内列 / 完整库
  /// video_tag 表）：与番号、女优同一条关联链带到卡片与
  /// 详情，脏标签清洗在显示层同口径。
  final List<String> tags;

  bool get playable =>
      playUrl.startsWith('http://') || playUrl.startsWith('https://');

  String get displayTitle => title.isNotEmpty ? title : code;

  /// 厂牌：番号里第一个 `-` 前面的字母段（fc2ppv-4913308 → fc2ppv，
  /// sdam-186 → sdam）。没有 `-` 时取开头的连续字母段。
  static String brandOfCode(String code) =>
      _brandFromCode(code.trim().toLowerCase());

  static String _brandFromCode(String code) {
    if (code.isEmpty) return '';
    // 番号形如 sdam-186 / fc2ppv-4913308 / ssis-001-uncensored：
    // 取第一个分隔符前的整段（可以是字母数字混合，FC2 这类就是要的）。
    var head = code;
    for (final sep in const ['-', '_', ' ', '.']) {
      final at = head.indexOf(sep);
      if (at > 0) head = head.substring(0, at);
    }
    if (head.isEmpty) return '';
    final first = head.codeUnitAt(0);
    final startsWithLetter = first >= 0x61 && first <= 0x7a;
    if (!startsWithLetter) return '';
    for (final rune in head.runes) {
      final ch = String.fromCharCode(rune);
      final isWord =
          (ch.codeUnitAt(0) >= 0x61 && ch.codeUnitAt(0) <= 0x7a) ||
          (ch.codeUnitAt(0) >= 0x30 && ch.codeUnitAt(0) <= 0x39);
      if (!isWord) return '';
    }
    return head.length >= 2 ? head : '';
  }
}

/// 站内分类 id：最新作品、排行榜、厂牌前缀。
const whosLocalNewCategory = 'new';
const whosLocalRankCategory = 'rank';
const whosLocalBrandPrefix = 'brand:';

/// 厂牌分类的展示名（不认识的按大写前缀显示）。
String whosBrandLabel(String brand) {
  const known = <String, String>{
    'fc2ppv': 'FC2',
    'fc2': 'FC2',
    'ssis': 'SSIS',
    'sdam': 'SDAM',
    'ipzz': 'IPZZ',
    'ipz': 'IPZ',
    'ipx': 'IPX',
    'midv': 'MIDV',
    'mide': 'MIDE',
    'miaa': 'MIAA',
    'sone': 'SONE',
    'soe': 'SOE',
    'sir': 'SIRO',
    'cnt': 'CNT',
    'sta': 'STARS',
    'prtd': 'PRTD',
    'hntd': 'HNTD',
    'cjvr': 'CJVR',
    'dsvr': 'DSVR',
    'vvvd': 'VVVD',
    'vr': 'VR',
    'juq': 'JUQ',
    'meyd': 'MEYD',
    'abw': 'ABW',
    'abp': 'ABP',
    'jul': 'JUL',
    'pred': 'PRED',
    'start': 'START',
    'fsts': 'FSTS',
    'gvh': 'GVH',
    'royd': 'ROYD',
    't28': 'T28',
  };
  final key = brand.toLowerCase();
  final label = known[key];
  if (label != null) return label;
  return brand.toUpperCase();
}

/// whos 本地兜底库。
///
/// 数据只来自本地文件（2026-11-22 用户令最终口径：不内置任何
/// JSON 种子，随包的 whos.json 已删）：
/// `documents/actress_json/whos.json` 与现爬落库的 `mjv011.json`
/// 里 `vod_play_from == whos` 的行（用户自己爬到的更新内容）。
///
/// 目录维度全在本地算（最新 / 排行榜 / 厂牌 + 关键词），所以在线取不到
/// 内容时，分类页、搜索、详情、直链播放都不至于空着。
class WhosLocalLibrary {
  WhosLocalLibrary._(this._works, {this.sourceNote = ''});

  /// 测试/注入用：直接拿现成条目建库。
  factory WhosLocalLibrary.fromWorks(
    List<WhosLocalWork> works, {
    String sourceNote = 'test',
  }) =>
      WhosLocalLibrary._(List<WhosLocalWork>.of(works), sourceNote: sourceNote);

  /// 全局单例：桥层在没有网络时拿它出内容。
  static final WhosLocalLibrary shared = WhosLocalLibrary._(
    <WhosLocalWork>[],
    sourceNote: 'shared',
  );

  static const localDirName = 'actress_json';

  final List<WhosLocalWork> _works;
  final String sourceNote;

  /// 数据库模式（2026-11-23）：读本地数据库时不把 34 万行全读进内存，
  /// 按页懒查（见 pageAsync / categoriesAsync / byIdAsync）。
  FilmLibraryService? _dbService;

  /// 数据库模式下的作品总数（打开时一次 COUNT 拿到，见 _loadFromDb）。
  int? _dbTotal;

  /// 数据库模式下的厂牌维度（一次聚合后缓存，见 _dbFacets）。
  List<({String brand, int count})>? _dbFacets;

  /// 内置 who's JSON 模式（2026-11-26 无库顶首页）：DB 与本地
  /// JSON 都落空时接随包索引（见 [WhosJsonIndex]），作品流/厂牌
  /// 分组都从它懒取，不物化全量列表。
  WhosJsonIndex? _assetIndex;
  Map<String, List<WhosVideo>>? _assetByBrand;

  Map<String, List<WhosLocalWork>>? _byBrand;
  Map<String, WhosLocalWork>? _byCode;
  Future<bool>? _loading;

  /// 加载代次：[resetForReload] 抬一格，在途的旧加载回来
  /// 时认出自己已过期，清掉半成品状态按新库重加载，不把
  /// 换库前的模式（无库时内置索引顶上/旧库连接）钉回去。
  var _loadGeneration = 0;

  /// 最近一次加载失败的真实原因（打开库时底层给出的原话，如
  /// “未找到外置数据库：MYTV/db/女优库.db”）。上层报错直接透出它，
  /// 不再拿一句笼统的“没读出来”盖住真原因（魔蚁 5523531 同款修法，
  /// 文案按修仙版 .db 口径）。
  String? _loadFailureNote;

  String? get loadFailureNote => _loadFailureNote;

  /// 测试注入点：非空时 _load 用它代替真实读库（真库在测试环境
  /// 打不开，只能在这一层验加载状态机）。
  Future<bool> Function()? loadOverrideForTest;

  /// 测试注入点：把内置 who's 索引直接挂上走 asset 模式
  /// （与 [loadOverrideForTest] 同性质，只供测试，免得真读
  /// 随包资产）。
  void useAssetIndexForTest(WhosJsonIndex index) {
    _assetIndex = index;
  }

  bool get isLoaded =>
      _works.isNotEmpty || _dbService != null || _assetIndex != null;

  int get count => _dbService != null
      ? (_dbTotal ?? 0)
      : _assetIndex != null
      ? _assetIndex!.videoCount
      : _works.length;

  /// 是不是在读本地数据库（而不是 JSON 文件）。
  bool get isDbBacked => _dbService != null;

  /// 是不是内置 who's JSON 在顶（无库无本地 JSON 时）。
  bool get isAssetBacked => _assetIndex != null;

  /// 首次调用时加载；已加载直接返回。失败（资源缺失之类）返回 false，
  /// 但不抛异常——降级失败也要让上层照常走在线报错，不掩盖真问题。
  /// 失败不缓存：以前 _load 返回 false（不抛错）时 _loading 永远不
  /// 清，第一次没读出来就一整个进程都读不出来，用户把库放好后也
  /// 必须重启 App 才恢复——与文件夹翻页标志卡死同类。现在失败
  /// 落地就清掉 _loading，下次调用重新真读（魔蚁 5523531 同款）。
  Future<bool> ensureLoaded() {
    if (isLoaded) return Future.value(true);
    final generation = _loadGeneration;
    return _loading ??= _load()
        .then((ok) async {
          if (generation != _loadGeneration) {
            // 加载途中库被换掉并重置：这轮结果是旧库/无库时
            // 的模式，清掉后按新库重加载（2026-12-15 立即
            // 更新定根）。
            _loading = null;
            await _clearLoadedState();
            return ensureLoaded();
          }
          if (!ok) _loading = null;
          return ok;
        })
        .catchError((Object _) {
          _loading = null;
          return false;
        });
  }

  /// 库换动后重置（2026-12-15 立即更新定根）：本单例此前
  /// 加载过一次就恒 isLoaded——没库时内置 who's 索引顶上
  /// 也算加载成功，数据库随后加载/导入完成，作品流仍吃
  /// 内置索引/旧库连接，页面刷新多少次都不换新库。导入
  /// 激活通知到时调本方法清掉模式与缓存，下一次
  /// [ensureLoaded] 按当前库文件重新探（有库走库模式）。
  Future<void> resetForReload() async {
    _loadGeneration++;
    _loading = null;
    await _clearLoadedState();
  }

  Future<void> _clearLoadedState() async {
    final service = _dbService;
    _dbService = null;
    _dbTotal = null;
    _dbFacets = null;
    _assetIndex = null;
    _assetByBrand = null;
    _works.clear();
    _byBrand = null;
    _byCode = null;
    _loadFailureNote = null;
    try {
      await service?.close();
    } catch (_) {}
  }

  Future<bool> _load() async {
    final override = loadOverrideForTest;
    if (override != null) return override();
    // 2026-11-23 v58 验机：优先读本地数据库（MYTV/db/女优库.db）——
    // 原来只读 documents/actress_json/ 里的 whos.json / mjv011.json，
    // v58 删了包内 whos.json、用户 23:39 又定 App 里不内置任何 JSON，
    // 没那两个文件就确定性播不了（直播里报“内置片库没读出来”）。
    // 库里 34 万部、地址封面都有；没库/库打不开才读 JSON。
    // 绝不往包里加回内置种子。
    if (await _loadFromDb()) return true;
    final merged = <String, WhosLocalWork>{};
    void absorb(String? text, {required String origin}) {
      if (text == null || text.trim().isEmpty) return;
      for (final work in parseWorks(text, origin: origin)) {
        final key = work.id.toLowerCase();
        final existing = merged[key];
        if (existing == null) {
          merged[key] = work;
          continue;
        }
        // 同一条既有封面又有播放地址的版本优先。
        if (existing.cover.isEmpty && work.cover.isNotEmpty) {
          merged[key] = work;
        }
      }
    }

    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/$localDirName');
      if (await dir.exists()) {
        final files = <String>['whos.json', 'mjv011.json'];
        for (final name in files) {
          final file = File('${dir.path}/$name');
          if (!await file.exists()) continue;
          absorb(
            await file.readAsString(),
            origin: name == 'mjv011.json' ? 'local-mjv' : 'local',
          );
        }
      }
    } catch (_) {}

    _works.addAll(merged.values);
    _byBrand = null;
    _byCode = null;
    if (_works.isNotEmpty) {
      _loadFailureNote = null;
      return true;
    }
    // 无库无本地 JSON：内置 who's JSON 顶上（2026-11-26 用户令）。
    // 只走读路（随包索引只读懒加载），索引也空（资源缺失/损坏）
    // 才算真没数据，失败原因这时才记。
    try {
      final index = await WhosJsonIndex.instance;
      if (!index.isEmpty) {
        _assetIndex = index;
        _loadFailureNote = null;
        return true;
      }
    } catch (_) {
      // 索引读不出来：按真没数据落失败原因。
    }
    _loadFailureNote ??=
        '片库没有数据：本地没读到女优库数据库（MYTV/db/女优库.db），'
        '也没有 actress_json 里的 whos.json / mjv011.json';
    return false;
  }

  /// 读本地数据库模式：打开 MYTV/db/女优库.db（只读连接），成功且
  /// 是严格结构、有作品就切到数据库模式（懒查，不把 34 万行全读进
  /// 内存）；失败回 false，调用方再读 JSON。2026-11-26 只读化：
  /// 不再给库补索引（那是开库自写，已删），查询吃库里现成索引。
  Future<bool> _loadFromDb() async {
    final service = FilmLibraryService(
      database: SqfliteActressDatabase.instance,
    );
    try {
      final opened = await service.open();
      if (opened.error != null || !opened.strict || opened.total <= 0) {
        // 失败原因原样记下给上层透出，不再吞掉：以前这里只回 false，
        // 直播页只能报一句“没读出来，退出重进”，用户根本不知道是
        // 库文件没放好还是结构对不上。
        _loadFailureNote =
            opened.error ??
            (!opened.strict
                ? '不是女优库数据库：MYTV/db/女优库.db 的表结构对不上'
                : '女优库数据库里没有作品，片库是空的');
        await service.close();
        return false;
      }
      _loadFailureNote = null;
      _dbService = service;
      _dbTotal = opened.total;
      _dbFacets = null;
      return true;
    } catch (error) {
      _loadFailureNote = error is StateError ? error.message : '$error';
      try {
        await service.close();
      } catch (_) {}
      return false;
    }
  }

  /// 数据库行 → 本地库条目。
  static WhosLocalWork _dbWork(FilmLibraryEntry entry) {
    final code = entry.code;
    final year = entry.date.length >= 4 ? entry.date.substring(0, 4) : '';
    return WhosLocalWork(
      id: entry.vodId,
      title: entry.title,
      cover: entry.coverUrl,
      playUrl: entry.playUrl,
      code: code,
      brand: WhosLocalWork.brandOfCode(code),
      area: '',
      year: year,
      playFroms: entry.sites.isNotEmpty
          ? entry.sites
          : [if (entry.site.isNotEmpty) entry.site],
      actress: entry.actress,
      tags: entry.tags,
    );
  }

  /// 兜底条目 → 本地库条目（byId 按番号回捞时用）。
  static WhosLocalWork _entryWork(ActressJsonEntry entry) {
    final code = entry.vodCode;
    return WhosLocalWork(
      id: entry.vodId,
      title: entry.vodName,
      cover: entry.vodPic,
      playUrl: entry.playUrl,
      code: code,
      brand: WhosLocalWork.brandOfCode(code),
      area: entry.vodArea,
      year: entry.vodYear,
      playFroms: [if (entry.vodPlayFrom.isNotEmpty) entry.vodPlayFrom],
      actress: entry.vodActor,
    );
  }

  /// 内置 who's 视频行 → 本地库条目（asset 模式用）。
  static WhosLocalWork _assetWork(WhosVideo video) => WhosLocalWork(
    id: video.code,
    title: video.title,
    cover: video.pic,
    playUrl: video.m3u8,
    code: video.code,
    brand: WhosLocalWork.brandOfCode(video.code),
  );

  /// asset 模式厂牌分组（首次按需建，之后缓存）。
  Map<String, List<WhosVideo>> get _assetBrands {
    final cached = _assetByBrand;
    if (cached != null) return cached;
    final map = <String, List<WhosVideo>>{};
    final index = _assetIndex;
    if (index != null) {
      for (final video in index.allVideos) {
        final brand = WhosLocalWork.brandOfCode(video.code);
        if (brand.isEmpty) continue;
        (map[brand] ??= []).add(video);
      }
    }
    _assetByBrand = map;
    return map;
  }

  /// asset 模式取一页：分类只有「最新/排行榜」（同一份目录顺序，
  /// 排行榜无热度数据照 JSON 模式口径顶上）与厂牌维度；主分类
  /// 只有「日本AV」一个值，选了别的主分类回空。
  List<WhosLocalWork> _assetPage({
    required String category,
    required String query,
    required String videoCategory,
    List<String> videoCategories = const [],
    List<String> brands = const [],
    List<String> titleKeywords = const [],
    required int page,
    required int pageSize,
  }) {
    final index = _assetIndex;
    if (index == null || page < 1 || pageSize <= 0) return const [];
    if (videoCategory.isNotEmpty && videoCategory != '日本AV') {
      return const [];
    }
    final offset = (page - 1) * pageSize;
    final brandKeys = {
      for (final key in brands)
        if (key.trim().isNotEmpty) key.trim().toLowerCase(),
    };
    // 主分类组诚实闸（与 pageAsync 函数头口径一致）：资产目录
    // 的作品主分类只有一个「日本AV」，映射给的主分类名里有
    // 别的值且没给厂牌键时，内存筛兑现不了——回空，不拿总
    // 流冒充该分类；给的全是「日本AV」时过滤天然成立、照常走。
    final keywordKeys = {
      for (final key in titleKeywords)
        if (key.trim().isNotEmpty) key.trim().toLowerCase(),
    };
    if (brandKeys.isEmpty &&
        keywordKeys.isEmpty &&
        videoCategories.any((name) {
          final clean = name.trim();
          return clean.isNotEmpty && clean != '日本AV';
        })) {
      return const [];
    }
    if (brandKeys.isNotEmpty || keywordKeys.isNotEmpty) {
      // MissAV 框架映射的资产模式口径：资产索引没有主分类
      // 数据，按厂牌键或厂商标题证据（一本道/Caribbeancom
      // 这类日期码厂商，2026-12-21 分类数据库批）在全量
      // 视频里筛（与 JSON 模式同口径）。
      var rows = [
        for (final video in index.allVideos)
          if (brandKeys.contains(WhosLocalWork.brandOfCode(video.code)) ||
              keywordKeys.any(
                (key) =>
                    video.title.toLowerCase().contains(key) ||
                    video.code.toLowerCase().contains(key),
              ))
            video,
      ];
      final q = query.trim().toLowerCase();
      if (q.isNotEmpty) {
        rows = [
          for (final video in rows)
            if (video.code.toLowerCase().contains(q) ||
                video.title.toLowerCase().contains(q))
              video,
        ];
      }
      if (offset >= rows.length) return const [];
      final end = (offset + pageSize).clamp(0, rows.length);
      return [for (final video in rows.sublist(offset, end)) _assetWork(video)];
    }
    if (category.startsWith(whosLocalBrandPrefix)) {
      final brand = category
          .substring(whosLocalBrandPrefix.length)
          .trim()
          .toLowerCase();
      var rows = _assetBrands[brand] ?? const <WhosVideo>[];
      final q = query.trim().toLowerCase();
      if (q.isNotEmpty) {
        rows = [
          for (final video in rows)
            if (video.code.toLowerCase().contains(q) ||
                video.title.toLowerCase().contains(q))
              video,
        ];
      }
      if (offset >= rows.length) return const [];
      final end = (offset + pageSize).clamp(0, rows.length);
      return [for (final video in rows.sublist(offset, end)) _assetWork(video)];
    }
    return [
      for (final video in index.videoPage(
        offset: offset,
        limit: pageSize,
        query: query,
      ))
        _assetWork(video),
    ];
  }

  int _assetCount({required String category, required String query}) {
    final index = _assetIndex;
    if (index == null) return 0;
    if (category.startsWith(whosLocalBrandPrefix)) {
      final brand = category
          .substring(whosLocalBrandPrefix.length)
          .trim()
          .toLowerCase();
      final rows = _assetBrands[brand] ?? const <WhosVideo>[];
      final q = query.trim().toLowerCase();
      if (q.isEmpty) return rows.length;
      return rows
          .where(
            (video) =>
                video.code.toLowerCase().contains(q) ||
                video.title.toLowerCase().contains(q),
          )
          .length;
    }
    return index.videoTotal(query: query);
  }

  /// 调用方有没有给主分类过滤（单值或组，任一非空即算给了）。
  static bool _hasMainFilter(
    String videoCategory,
    List<String> videoCategories,
  ) =>
      videoCategory.trim().isNotEmpty ||
      videoCategories.any((name) => name.trim().isNotEmpty);

  /// 调用方有没有给厂牌键（任一非空即算给了）。
  static bool _hasBrandKeys(List<String> brands) =>
      brands.any((key) => key.trim().isNotEmpty);

  /// 取一页（异步版）：数据库模式按页查库，JSON 模式走内存同步取。
  /// 同步版 page() 只服务 JSON 模式（测试与旧调用方），数据库模式
  /// 下它回空——调用方一律用这个。
  /// [videoCategories]/[brands] 是 MissAV 框架映射口径
  /// （2026-11-29 自火蚁合并批搬入）：一组库主分类名 + 一
  /// 组厂牌键，命中任一即归属（数据库模式走影视库的同名
  /// 参数）。JSON/资产模式没有逐条的主分类数据：给了厂牌键
  /// 时按厂牌在内存里筛（主分类组以厂牌近似，与 JSON 模式
  /// 既有口径一致）；只给主分类、没给厂牌时内存筛兑现不了
  /// 主分类条件——如实回空，绝不拿未过滤总流冒充该分类
  /// （2026-12-02 修复：此前两条兜底路都把主分类组静默丢
  /// 掉，只给主分类的分类整页端出总流，与数据库模式对同一
  /// 分类的结果完全对不上）。
  Future<List<WhosLocalWork>> pageAsync({
    String category = '',
    String query = '',
    String videoCategory = '',
    List<String> videoCategories = const [],
    List<String> brands = const [],
    List<String> titleKeywords = const [],
    List<String> tagKeywords = const [],
    bool recentMergedFirst = false,
    String videoTag = '',
    String letter = '',
    String sort = '',
    int page = 1,
    int pageSize = 24,
  }) async {
    final db = _dbService;
    if (db == null) {
      if (_assetIndex != null) {
        return _assetPage(
          category: category,
          query: query,
          videoCategory: videoCategory,
          videoCategories: videoCategories,
          brands: brands,
          titleKeywords: titleKeywords,
          page: page,
          pageSize: pageSize,
        );
      }
      // JSON 模式诚实闸：只给主分类、没给厂牌 → 回空（见函数头）。
      if (_hasMainFilter(videoCategory, videoCategories) &&
          !_hasBrandKeys(brands) &&
          !_hasBrandKeys(titleKeywords)) {
        return const [];
      }
      // pageAsync 的 page 参数会遮住同名方法 page()，必须显式用 this.page。
      return this.page(
        category: category,
        query: query,
        brands: brands,
        titleKeywords: titleKeywords,
        page: page,
        pageSize: pageSize,
      );
    }
    if (page < 1 || pageSize <= 0) return const [];
    var brand = '';
    if (category.startsWith(whosLocalBrandPrefix)) {
      brand = category
          .substring(whosLocalBrandPrefix.length)
          .trim()
          .toLowerCase();
    }
    final entries = await db.listLibraryFilms(
      brand: brand,
      query: query,
      videoCategory: videoCategory,
      videoCategories: videoCategories,
      brands: brands,
      titleKeywords: titleKeywords,
      tagKeywords: tagKeywords,
      // 最近合并优先只在数据库模式有信号（线路来源）；
      // JSON/资产模式文件序本就是爬取新旧序，不另排。
      recentMergedFirst: recentMergedFirst,
      videoTag: videoTag,
      letter: letter,
      sort: sort,
      offset: (page - 1) * pageSize,
      limit: pageSize,
    );
    return [for (final entry in entries) _dbWork(entry)];
  }

  /// 分类里有多少条（异步版，不含分页）。
  Future<int> countForAsync({
    String category = '',
    String query = '',
    String videoCategory = '',
    List<String> videoCategories = const [],
    List<String> brands = const [],
    List<String> titleKeywords = const [],
    List<String> tagKeywords = const [],
  }) async {
    final db = _dbService;
    if (db == null) {
      if (_assetIndex != null) {
        if (videoCategory.isNotEmpty && videoCategory != '日本AV') return 0;
        if (brands.isNotEmpty || titleKeywords.isNotEmpty) {
          return _assetPage(
            category: category,
            query: query,
            videoCategory: videoCategory,
            videoCategories: videoCategories,
            brands: brands,
            titleKeywords: titleKeywords,
            page: 1,
            pageSize: 1 << 30,
          ).length;
        }
        // 与 pageAsync 同口径的诚实闸：只给主分类（且不是资产
        // 目录唯一的「日本AV」）、没给厂牌时回 0，不拿总数
        // 冒充该分类的条数。
        if (titleKeywords.isEmpty &&
            videoCategories.any((name) {
              final clean = name.trim();
              return clean.isNotEmpty && clean != '日本AV';
            })) {
          return 0;
        }
        return _assetCount(category: category, query: query);
      }
      // JSON 模式诚实闸（与 pageAsync 同口径）：只给主分类、
      // 没给厂牌 → 0。
      if (_hasMainFilter(videoCategory, videoCategories) &&
          !_hasBrandKeys(brands) &&
          !_hasBrandKeys(titleKeywords)) {
        return 0;
      }
      return countFor(
        category: category,
        query: query,
        brands: brands,
        titleKeywords: titleKeywords,
      );
    }
    var brand = '';
    if (category.startsWith(whosLocalBrandPrefix)) {
      brand = category
          .substring(whosLocalBrandPrefix.length)
          .trim()
          .toLowerCase();
    }
    return db.countLibraryFilms(
      brand: brand,
      query: query,
      videoCategory: videoCategory,
      videoCategories: videoCategories,
      brands: brands,
      titleKeywords: titleKeywords,
      tagKeywords: tagKeywords,
    );
  }

  /// 目录分类（异步版）：最新、排行榜、厂牌前缀。
  Future<List<({String id, String name, int count})>> categoriesAsync({
    int brandLimit = 30,
  }) async {
    final db = _dbService;
    if (db == null) {
      final index = _assetIndex;
      if (index != null) {
        final total = index.videoCount;
        return [
          (id: whosLocalNewCategory, name: '最新作品', count: total),
          (id: whosLocalRankCategory, name: '排行榜', count: total),
          for (final facet in _assetBrandFacets().take(brandLimit))
            (
              id: '$whosLocalBrandPrefix${facet.brand}',
              name: whosBrandLabel(facet.brand),
              count: facet.count,
            ),
        ];
      }
      return categories(brandLimit: brandLimit);
    }
    final total = _dbTotal ?? 0;
    final facets = await _dbBrandFacets();
    return [
      (id: whosLocalNewCategory, name: '最新作品', count: total),
      (id: whosLocalRankCategory, name: '排行榜', count: total),
      for (final facet in facets.take(brandLimit))
        (
          id: '$whosLocalBrandPrefix${facet.brand}',
          name: whosBrandLabel(facet.brand),
          count: facet.count,
        ),
    ];
  }

  /// 只要厂牌维度（异步版）：直播首屏先用最新 / 排行榜出列表，
  /// 厂牌聚合（对 videos 全表 GROUP BY）挪到首屏之后异步补分类，
  /// 或用户点品牌筛选时才算，不再挡首屏。
  /// asset 模式厂牌维度（与 JSON 模式 brandFacets 同一口径：
  /// 按条目数倒序、只留 2 部以上）。
  List<({String brand, int count})> _assetBrandFacets() {
    final entries = _assetBrands.entries.toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    return [
      for (final entry in entries)
        if (entry.value.length >= 2)
          (brand: entry.key, count: entry.value.length),
    ];
  }

  Future<List<({String id, String name, int count})>> brandCategoriesAsync({
    int brandLimit = 30,
  }) async {
    final db = _dbService;
    if (db == null) {
      if (_assetIndex != null) {
        return [
          for (final facet in _assetBrandFacets().take(brandLimit))
            (
              id: '$whosLocalBrandPrefix${facet.brand}',
              name: whosBrandLabel(facet.brand),
              count: facet.count,
            ),
        ];
      }
      return [
        for (final facet in brandFacets(limit: brandLimit))
          (
            id: '$whosLocalBrandPrefix${facet.brand}',
            name: whosBrandLabel(facet.brand),
            count: facet.count,
          ),
      ];
    }
    final facets = await _dbBrandFacets();
    return [
      for (final facet in facets.take(brandLimit))
        (
          id: '$whosLocalBrandPrefix${facet.brand}',
          name: whosBrandLabel(facet.brand),
          count: facet.count,
        ),
    ];
  }

  /// 视频主分类（异步版）：数据库模式走库里 video_category 聚合
  /// （有码/无码/国产/4K…，按数量倒序）；JSON 模式没有主分类维度，
  /// 返回空。供分类页在站点分类取不到时也能摆出全部主分类标签。
  Future<List<({String name, int count})>> mainCategoriesAsync() async {
    final db = _dbService;
    if (db == null) {
      // asset 模式：who's 目录的分类只有一个「日本AV」（数据实话，
      // 见 whos_json_index 文件头），如实只回这一项。
      final index = _assetIndex;
      if (index != null) return [(name: '日本AV', count: index.videoCount)];
      return const [];
    }
    final rows = await db.categories();
    return [for (final (name, count) in rows) (name: name, count: count)];
  }

  /// 数据库模式的厂牌维度（一次聚合后缓存；只留 2 部以上的厂牌，
  /// 与 JSON 模式的 brandFacets 口径一致）。
  Future<List<({String brand, int count})>> _dbBrandFacets() async {
    final cached = _dbFacets;
    if (cached != null) return cached;
    final db = _dbService;
    if (db == null) return const [];
    final facets = await db.libraryBrandFacets(limit: 40);
    final kept = [
      for (final facet in facets)
        if (facet.count >= 2) facet,
    ];
    _dbFacets = kept;
    return kept;
  }

  /// 按 id 取一条（异步版）：数据库模式先主键查，查不到再按番号回捞。
  Future<WhosLocalWork?> byIdAsync(String id) async {
    final db = _dbService;
    if (db == null) {
      final index = _assetIndex;
      if (index != null) {
        final video = index.videoForCode(id);
        return video == null ? null : _assetWork(video);
      }
      return byId(id);
    }
    final entry = await db.libraryFilmById(id);
    if (entry != null) return _dbWork(entry);
    final byCode = await db.entriesForCode(id);
    if (byCode.isEmpty) return null;
    return _entryWork(byCode.first);
  }

  /// 解析一份 json 文本（数组，或 `{'list': [...]}` 包装）。
  ///
  /// 兼容 whos.json 的 `vod_*` 键与 m3u 条目的简写键；没有标题的行丢掉。
  static List<WhosLocalWork> parseWorks(String text, {String origin = ''}) {
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return const [];
    }
    List<Object?> rows;
    if (decoded is List) {
      rows = decoded;
    } else if (decoded is Map) {
      final list = decoded['list'] ?? decoded['items'] ?? decoded['data'];
      rows = list is List ? list : const [];
    } else {
      return const [];
    }

    final out = <WhosLocalWork>[];
    var index = 0;
    for (final row in rows) {
      if (row is! Map) continue;
      index++;
      final map = Map<String, dynamic>.from(row);
      final playFrom = (map['vod_play_from'] ?? map['play_from'] ?? '')
          .toString()
          .toLowerCase();
      final playUrl = _extractPlayUrl(
        (map['vod_play_url'] ?? map['play_url'] ?? map['url'] ?? '').toString(),
      );
      // mjv011.json 是混站大表：只收 whos 的行；没写来源又没地址的也丢。
      if (origin == 'local-mjv' && playFrom.isNotEmpty && playFrom != 'whos') {
        continue;
      }
      final code = (map['vod_code'] ?? map['code'] ?? '').toString().trim();
      final title = (map['vod_name'] ?? map['name'] ?? map['title'] ?? '')
          .toString()
          .trim();
      if (title.isEmpty && code.isEmpty) continue;
      final cover = (map['vod_pic'] ?? map['pic'] ?? map['cover'] ?? '')
          .toString()
          .trim();
      if (playUrl.isEmpty && cover.isEmpty) continue;
      final id =
          (map['vod_id'] ??
                  map['id'] ??
                  map['hash'] ??
                  (code.isNotEmpty ? code : 'local-$index'))
              .toString();
      out.add(
        WhosLocalWork(
          id: id,
          title: title,
          cover: cover,
          playUrl: playUrl,
          code: code.isNotEmpty ? code : _codeFromTitle(title),
          brand: WhosLocalWork.brandOfCode(
            code.isNotEmpty ? code : _codeFromTitle(title),
          ),
          area: (map['vod_area'] ?? map['area'] ?? '').toString(),
          year: (map['vod_year'] ?? map['year'] ?? '').toString(),
          playFroms: [if (playFrom.isNotEmpty) playFrom],
        ),
      );
    }
    return out;
  }

  /// `正片$https://…m3u8` / `第1集$url#第2集$url` 里取第一条 http 地址。
  static String _extractPlayUrl(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return '';
    for (final entry in text.split('#')) {
      var part = entry;
      final dollar = part.lastIndexOf(r'$');
      if (dollar >= 0) part = part.substring(dollar + 1);
      part = part.trim();
      if (part.startsWith('http://') || part.startsWith('https://')) {
        return part;
      }
    }
    return '';
  }

  /// 标题里带番号（全大写 2-6 字母 + 数字）时当番号用。
  static String _codeFromTitle(String title) {
    final match = RegExp(r'([A-Za-z]{2,6})[-_ ]?(\d{2,6})').firstMatch(title);
    if (match == null) return '';
    return '${match.group(1)}-${match.group(2)}'.toLowerCase();
  }

  List<WhosLocalWork> get _all => _works
      .where((work) => work.playable || work.cover.isNotEmpty)
      .toList(growable: false);

  Map<String, List<WhosLocalWork>> get _brands {
    final cached = _byBrand;
    if (cached != null) return cached;
    final map = <String, List<WhosLocalWork>>{};
    for (final work in _all) {
      if (work.brand.isEmpty) continue;
      map.putIfAbsent(work.brand, () => <WhosLocalWork>[]).add(work);
    }
    _byBrand = map;
    return map;
  }

  Map<String, WhosLocalWork> get _codes {
    final cached = _byCode;
    if (cached != null) return cached;
    final map = <String, WhosLocalWork>{};
    for (final work in _all) {
      final code = work.code.toLowerCase();
      if (code.isEmpty) continue;
      map.putIfAbsent(code, () => work);
    }
    _byCode = map;
    return map;
  }

  /// 厂牌分类：按条目数从多到少。
  List<({String brand, int count})> brandFacets({int limit = 40}) {
    final entries = _brands.entries.toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    return [
      for (final entry in entries.take(limit))
        if (entry.value.length >= 2)
          (brand: entry.key, count: entry.value.length),
    ];
  }

  /// 分类里有多少条（不含分页）。category 支持
  /// `new` / `rank` / `brand:<前缀>` / 空（= 全部）。
  int countFor({
    String category = '',
    String query = '',
    List<String> brands = const [],
    List<String> titleKeywords = const [],
  }) => _match(
    category: category,
    query: query,
    brands: brands,
    titleKeywords: titleKeywords,
  ).length;

  /// 取一页。page 从 1 开始。[brands] 非空时按厂牌键集合
  /// 在内存里筛（MissAV 框架映射的 JSON 模式口径，见
  /// [pageAsync]）。
  List<WhosLocalWork> page({
    String category = '',
    String query = '',
    List<String> brands = const [],
    List<String> titleKeywords = const [],
    int page = 1,
    int pageSize = 24,
  }) {
    if (page < 1 || pageSize <= 0) return const [];
    final rows = _match(
      category: category,
      query: query,
      brands: brands,
      titleKeywords: titleKeywords,
    );
    final start = (page - 1) * pageSize;
    if (start >= rows.length) return const [];
    final end = start + pageSize > rows.length ? rows.length : start + pageSize;
    return rows.sublist(start, end);
  }

  List<WhosLocalWork> _match({
    String category = '',
    String query = '',
    List<String> brands = const [],
    List<String> titleKeywords = const [],
  }) {
    var rows = _all;
    if (category.startsWith(whosLocalBrandPrefix)) {
      final brand = category
          .substring(whosLocalBrandPrefix.length)
          .trim()
          .toLowerCase();
      rows = _brands[brand] ?? const <WhosLocalWork>[];
    }
    final brandKeys = {
      for (final key in brands)
        if (key.trim().isNotEmpty) key.trim().toLowerCase(),
    };
    final keywordKeys = {
      for (final key in titleKeywords)
        if (key.trim().isNotEmpty) key.trim().toLowerCase(),
    };
    if (brandKeys.isNotEmpty || keywordKeys.isNotEmpty) {
      rows = rows
          .where(
            (work) =>
                brandKeys.contains(work.brand.toLowerCase()) ||
                keywordKeys.any(
                  (key) =>
                      work.title.toLowerCase().contains(key) ||
                      work.code.toLowerCase().contains(key) ||
                      work.id.toLowerCase().contains(key),
                ),
          )
          .toList(growable: false);
    }
    final keyword = query.trim().toLowerCase();
    if (keyword.isEmpty) return rows;
    final tokens = keyword
        .split(RegExp(r'[\s,，]+'))
        .where((token) => token.isNotEmpty)
        .toList();
    return rows
        .where((work) {
          final haystack =
              '${work.title} ${work.code} ${work.brand} ${work.area} ${work.year}'
                  .toLowerCase();
          return tokens.every(haystack.contains);
        })
        .toList(growable: false);
  }

  WhosLocalWork? byId(String id) {
    final key = id.trim().toLowerCase();
    if (key.isEmpty) return null;
    // 按 id 查全集不查 _all 子集：没地址没封面的作品不在
    // _all 里，按 id 查不到会误报取不到地址（详情应回空集
    // 报没有可播地址，而不是查无此条）。
    for (final work in _works) {
      if (work.id.toLowerCase() == key) return work;
    }
    return _codes[key];
  }

  /// 目录分类（本地维度）：最新、排行榜、厂牌前缀。
  ///
  /// 排行榜没有离线数据，按「有封面优先 + 条目顺序」顶上——离线时至少
  /// 有内容可看，不显示成空列表。
  List<({String id, String name, int count})> categories({
    int brandLimit = 30,
  }) {
    final newCount = _all.length;
    final out = <({String id, String name, int count})>[
      (id: whosLocalNewCategory, name: '最新作品', count: newCount),
      (id: whosLocalRankCategory, name: '排行榜', count: newCount),
    ];
    for (final facet in brandFacets(limit: brandLimit)) {
      out.add((
        id: '$whosLocalBrandPrefix${facet.brand}',
        name: whosBrandLabel(facet.brand),
        count: facet.count,
      ));
    }
    return out;
  }
}
