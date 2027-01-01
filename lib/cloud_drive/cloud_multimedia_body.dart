/// 网盘多媒体主体（修仙版）：已登录网盘的媒体库浏览，对齐主聊
/// 魔蚁 MultimediaScreen 的形态与语义，按修仙版既有链路落地：
///
/// - 数据走 [CloudDriveContentClient]（站号 `cloud:<网盘id>`）：
///   网盘源切换（全部网盘聚合 + 逐家）、文件夹下钻（条目 id 的
///   `folder:` 前缀）、搜索（根目录走 [CloudDriveContentClient.search]、
///   下钻后走 [CloudDriveContentClient.searchIn]），与网盘当站的
///   片库流同一套引擎、同一份目录缓存；
/// - 卡片是海报墙（复用首页 [HomeMediaCard]）：文件夹与视频同格，
///   文件夹带「文件夹」角标；点文件夹下钻，点视频走
///   [openDramaSiteItem] 既有详情/播放链，不另开播放路径；
/// - 后台刮削补数（不阻塞列表、失败静默回落、不编数据）：文件名
///   解析后走 TMDB（[TmdbService]，自魔蚁 lib/tmdb 移植）补海报/
///   标题/简介与年份·类型副题；带番号的条目（含文件夹）另走
///   [PanCoverScrapeService] 按番号补真封面（本地女优库 → JavDB）。
///   魔蚁那条「成人刮削优先」前置链依赖魔蚁仓储的站源可见性
///   存储，修仙版没有对应物，未搬——番号作品由番号封面链兜底；
/// - 刮后真实归档（2026-11-28 补移动批）：刮出结果后经
///   [PanScrapeArchiver] 过三道闸，把刮成且分类明确的文件
///   移进网盘根下的分类文件夹（五家引擎建夹/移动已点亮，
///   逐条记账、失败不连坐、缓存归档标记防重复移）；
/// - 视图缓存与静默刷新、聚合去重都照魔蚁口径；未登录时
///   是空态，提示去设置页登录。
///
/// 首页「网盘」档的内容区用它（轮播＋爆米花式分类段）；
/// 刮削设置与网盘登入统一在设置页，首页不再挂入口。
library;

// ignore_for_file: unused_field

import 'dart:async';

import 'package:flutter/material.dart';

import '../pages/site_browse_page.dart';
import '../services/drama_site_content.dart';
import '../services/midnight_gate.dart';
import '../source_picker_sheet.dart';
import '../widgets/film_strip/film_strip_preview.dart' show FilmStripSource;
import '../services/film_detail_fill.dart' show seedFilmFillOverlayFromScrape;
import '../services/library_store.dart';
import '../services/drama_site_play.dart';
import '../services/source_registry.dart';
import '../tmdb/tmdb_config.dart';
import '../tmdb/tmdb_metadata.dart';
import '../tmdb/tmdb_service.dart';
import 'cloud_cover_scrape.dart';
import 'cloud_drive_client.dart';
import 'cloud_drive_engine.dart';
import 'cloud_drive_factory.dart';
import 'cloud_drive_types.dart';
import 'pan_scrape_actress.dart';
import 'pan_scrape_adapter.dart';
import 'pan_scrape_archiver.dart';
import 'pan_scrape_auto_queue.dart';
import 'mp_auto_offline.dart';
import 'pan_scrape_move_executor.dart';
import 'pan_actress_works.dart';
import 'pan_media_wall.dart';
import 'pan_strm_virtual_library.dart';
import 'pan_scrape_adapters_impl.dart';
import 'pan_scrape_archive.dart';
import 'pan_scrape_cache.dart';
import 'pan_scrape_identify.dart';
import 'pan_scrape_models.dart';
import 'pan_scrape_service.dart';
import 'pan_scrape_settings.dart';
import 'cloud_drive_stations.dart';

/// 网盘客户端工厂（测试注入假网关的客户端；缺省按网盘 id 现建，
/// 与站表 clientFor 的 cloud 分支同一构造）。
typedef PanMediaClientFactory =
    CloudDriveContentClient Function(String providerId);

/// 番号封面取数（测试注入；缺省走 [PanCoverScrapeService] 真链）。
typedef PanMediaCoverFetcher = Future<String> Function(String code);

/// TMDB 元数据取数（测试注入；缺省走 [TmdbService] 真链）。
typedef PanMediaMetadataFetcher =
    Future<TmdbMetadata?> Function({
      required String title,
      String? year,
      String? typeHint,
    });

/// 点视频卡的打开动作（测试注入；缺省走 [openDramaSiteItem]）。
typedef PanMediaOpenItem =
    void Function(BuildContext context, String siteId, DramaSiteItem item);

/// 已登录网盘条目读取（测试注入；缺省读 [CloudDriveStations.entries]）。
typedef PanMediaDriveEntries = List<SourceEntry> Function();

class CloudMultimediaBody extends StatefulWidget {
  const CloudMultimediaBody({
    super.key,
    this.clientFactory,
    this.coverFetcher,
    this.metadataFetcher,
    this.onOpenItem,
    this.driveEntries,
    this.onOpenCloudLogin,
    this.scrapeSettings,
  });

  final PanMediaClientFactory? clientFactory;
  final PanMediaCoverFetcher? coverFetcher;
  final PanMediaMetadataFetcher? metadataFetcher;
  final PanMediaOpenItem? onOpenItem;
  final PanMediaDriveEntries? driveEntries;

  /// 历史跳转注入点（12.88 首页已无登入口，保留兼容）。
  final VoidCallback? onOpenCloudLogin;

  /// 刮削设置覆盖（测试/外层指定时用；缺省读设置存取，
  /// 读不到用出厂默认档）。
  final PanScrapeSettings? scrapeSettings;

  @override
  State<CloudMultimediaBody> createState() => _CloudMultimediaBodyState();
}

/// 一条带归属网盘的条目（聚合视图里点卡/下钻要知道回哪个网盘）。
class _PanEntry {
  const _PanEntry(this.providerId, this.item);
  final String providerId;
  final DramaSiteItem item;
  String get key => '$providerId|${item.id}';
  bool get isFolder => CloudDriveContentClient.isFolderItemId(item.id);

  /// 引擎聚合的虚拟「全部」夹：点了是聚合视图，不参与刮削。
  bool get isAggregateFolder =>
      item.id == '${CloudDriveContentClient.folderItemPrefix}__all__';
}

class _CloudMultimediaBodyState extends State<CloudMultimediaBody> {
  static const _pageCacheCap = 32;

  final _clients = <String, CloudDriveContentClient>{};

  List<SourceEntry> _drives = const [];
  String _driveIdsStamp = '';
  String _selectedSource = '';
  final _drillStack =
      <({String providerId, String categoryId, String title})>[];
  var _entries = const <_PanEntry>[];
  var _loading = false;
  var _error = '';
  var _warning = '';

  /// _error 是否为限流友好提示（普通文字色、不是故障红字）。
  var _errorIsNotice = false;

  /// 刮削后的展示副本（条目 key → 副本），原条目身份不变。
  final _display = <String, DramaSiteItem>{};

  /// 刮削管线（pan_scrape_*）：合并元数据与归档分类按条目
  /// key 存，卡面/副题/分类筛选都读它。
  final _scrapeMeta = <String, PanScrapedMeta>{};
  final _scrapeCategory = <String, String>{};
  PanScrapeService? _scrapeService;

  /// 刮后真实归档编排器（补移动批）：与刮削服务共用同一
  /// 份缓存（归档标记打在那里）；服务重建时一并作废。
  PanScrapeArchiver? _archiver;

  /// 后台自动刮削队列（2026-11-29 后台自动批）：进程级单
  /// 例，登录起轮发现＋后台刮＋广告处置；本页只挂它的进
  /// 度条与虚拟集中呈现，页面生死不影响队列。
  PanScrapeAutoQueue? _autoQueue;

  /// 虚拟集中（移不动转虚拟）的条目键集合：正常列表里隐
  /// 藏、只在「广告·未识别」集合里露面。
  var _virtualDisposedKeys = const <String>{};

  /// 海报墙数据（刮削缓存组墙结果）；null＝还没组过。
  PanMediaWallData? _wallData;
  var _wallLoading = false;

  /// 当前页看作品（2026-12-16 用户令：点女优头像不跳转）：
  /// 点墙上女优头像卡把她的作品网格内嵌覆盖墙面，返回行/
  /// 系统返回关覆盖层回墙，不推新路由。null = 没打开。
  ({PanMediaWallEntry person, List<PanMediaWallEntry> works})? _inlineActress;

  /// 后台队列上一帧是否在跑（由活转闲＝一轮刮完，重组墙）。
  var _queueWasActive = false;

  /// 上次因队列进度组墙时的已刮数与时刻（节流重组：刮削
  /// 一轮可能跑一小时，只等转闲才组墙，推荐段整轮只有旧
  /// 成果——每多刮 10 条或隔 10 秒有新成果就重组一次）。
  var _lastWallScrapeDone = 0;
  DateTime? _lastWallAt;

  /// 组墙 in-flight 合并：组墙未完又来请求只记 pending，
  /// 本轮组完再补组一次，不叠跑多份全量读缓存。
  var _wallLoadInFlight = false;
  var _wallLoadPending = false;
  final _pageCache = <String, ({List<_PanEntry> entries, String warning})>{};
  var _generation = 0;
  var _tmdbConfig = const TmdbConfig();

  late PanScrapeSettings _scrapeSettings =
      widget.scrapeSettings ?? PanScrapeDefaults.settings;

  bool get _fakePipeline =>
      widget.coverFetcher != null || widget.metadataFetcher != null;

  PanScrapeService get _service {
    final existing = _scrapeService;
    if (existing != null) return existing;
    final PanScrapeService built;
    if (_fakePipeline) {
      built = PanScrapeService(
        settings: _scrapeSettings,
        adapters: {
          'local': _FakeCoverAdapter(widget.coverFetcher ?? (_) async => ''),
          'tmdb': _FakeTmdbAdapter(
            widget.metadataFetcher ??
                ({
                  required String title,
                  String? year,
                  String? typeHint,
                }) async => null,
            _tmdbConfig,
          ),
          for (final spec in panScrapeSiteSpecs.values)
            if (spec.id != 'local' && spec.id != 'tmdb')
              spec.id: PanSpecOnlyAdapter(spec),
        },
        cache: PanScrapeMemoryCache(),
        // 假管线不许碰真网络/真库（2026-12-11 女优名匹配批后：
        // 裸名刮削先走生产匹配器，本地 sqflite 与 JavDB 请求
        // 在 widget 测试里永不返回，刮削挂死、墙不出卡、拆
        // 树时还留 180 秒站锁定时器；生产管线仍走缺省生产
        // 匹配器，这里只改假管线）。
        actressMatcher: PanActressNameMatcher.none(),
        sleeper: (_) async {},
      );
    } else {
      final gfriends = PanGfriendsAvatarSource();
      final deps = PanScrapeDeps(tmdbConfig: _tmdbConfig);
      built = PanScrapeService(
        settings: _scrapeSettings,
        deps: deps,
        // 与后台队列共用同一份缓存实例：两边同写同读一份，
        // 免得两个 PrefsCache 实例整表互覆（后台自动批）。
        cache: PanScrapeAutoQueue.sharedCacheFor(_scrapeSettings),
        avatarFiller: (name) => gfriends.avatarFor(name, deps),
      );
    }
    _scrapeService = built;
    return built;
  }

  CloudDriveContentClient _client(String providerId) => _clients.putIfAbsent(
    providerId,
    () =>
        widget.clientFactory?.call(providerId) ??
        CloudDriveContentClient(providerId: providerId),
  );

  static String _providerIdOf(SourceEntry entry) =>
      entry.id.startsWith('cloud:') ? entry.id.substring(6) : entry.id;

  /// 登录集合变更（账号管理页登录/退出、启动刷新晚到）：
  /// 本页在 IndexedStack 里保活不重建，必须订阅站表信号
  /// 重读，否则账号页已登录、多媒体永远报没登录
  /// （2027-01-01 用户真机）。测试注入 driveEntries 时不订。
  void _onCloudEntriesChanged() {
    if (!mounted) return;
    final changed = _syncDrives();
    if (!changed) return;
    setState(() {});
    if (_drives.isNotEmpty) {
      unawaited(_load());
      unawaited(_loadWall());
    }
  }

  @override
  void initState() {
    super.initState();
    _syncDrives();
    if (widget.driveEntries == null) {
      SourceRegistry.instance.cloudDriveEntriesVersion.addListener(
        _onCloudEntriesChanged,
      );
      // 首开主动按凭证库刷新站表：启动尾链的 refresh 是
      // unawaited 且排在长对账后，本页先开就读到空表；
      // 刷新落表后由上面的信号补 load/组墙/喂队列。
      if (!_fakePipeline) unawaited(CloudDriveStations.refresh());
    }
    if (!_fakePipeline) MpAutoOfflineService.instance.startBackground();
    unawaited(_loadTmdbConfig());
    if (widget.scrapeSettings == null && !_fakePipeline) {
      unawaited(_loadScrapeSettings());
    }
    if (_drives.isNotEmpty) unawaited(_load());
    if (_drives.isNotEmpty) unawaited(_loadWall());
    if (!_fakePipeline) {
      // 2026-12-11 重启丢失批：initState 时 drives 为空（注册表
      // 刷新还没填表）就先不读墙／不读列表，等后台队列挂上后再复
      // 核一次——由空变非空就补调 _load() 与 _loadWall()，不另起
      // 定时器轮询。_load() 与 _loadWall() 开头都自带 _syncDrives()。
      final drivesWereEmpty = _drives.isEmpty;
      unawaited(
        _attachAutoQueue().then((_) {
          if (!mounted || !drivesWereEmpty) return;
          _syncDrives();
          if (_drives.isNotEmpty) {
            unawaited(_load());
            unawaited(_loadWall());
          }
        }),
      );
    }
  }

  /// 挂上后台自动队列：起单例（首开本页时装配）、订阅处置
  /// 变更、把当前登录集合喂给它。队列起不来不挡浏览。
  Future<void> _attachAutoQueue() async {
    try {
      final queue = await PanScrapeAutoBootstrap.start();
      if (!mounted) return;
      _autoQueue = queue;
      queue.disposalVersion.addListener(_onDisposalChanged);
      queue.organizeVersion.addListener(_onDisposalChanged);
      _queueWasActive = queue.progress.value.active;
      _lastWallScrapeDone = queue.progress.value.aggregate.scrapeDone;
      _lastWallAt = DateTime.now();
      queue.progress.addListener(_onQueueProgress);
      await _reloadVirtualDisposed();
      queue.onLoggedInProviders(_drives.map(_providerIdOf).toSet());
      if (mounted) setState(() {});
    } catch (_) {
      // 后台队列是补数设施，装配失败静默、页面照常浏览。
    }
  }

  void _onDisposalChanged() {
    unawaited(_reloadVirtualDisposed());
    unawaited(_loadWall());
  }

  /// 后台队列进度 → 重组海报墙：转闲必组；还在跑时节流
  /// 组（已刮数较上次组墙多 ≥10 条，或距上次组墙 ≥10 秒
  /// 且有新成果），新刮到的不用等整轮刮完/切页就上墙。
  void _onQueueProgress() {
    final queue = _autoQueue;
    if (queue == null) return;
    final snapshot = queue.progress.value;
    final active = snapshot.active;
    final done = snapshot.aggregate.scrapeDone;
    final now = DateTime.now();
    final lastAt = _lastWallAt;
    final throttledDue =
        active &&
        panWallRefreshDue(
          scrapeDone: done,
          lastWallScrapeDone: _lastWallScrapeDone,
          lastWallAt: lastAt,
          now: now,
        );
    if ((_queueWasActive && !active) || throttledDue) {
      _lastWallScrapeDone = done;
      _lastWallAt = now;
      unawaited(_loadWall());
    }
    _queueWasActive = active;
  }

  Future<void> _reloadVirtualDisposed() async {
    final queue = _autoQueue;
    if (queue == null) return;
    try {
      final keys = await queue.disposalStore.virtualItemKeys();
      if (!mounted) return;
      setState(() => _virtualDisposedKeys = keys);
    } catch (_) {
      // 账本读不到时不藏任何条目（防误藏，与处置口径一致）。
    }
  }

  Future<void> _loadScrapeSettings() async {
    try {
      final loaded = await PanScrapeSettingsStore().load();
      if (!mounted) return;
      setState(() {
        _scrapeSettings = loaded;
        _scrapeService = null;
        _archiver = null;
      });
      unawaited(_loadWall());
      unawaited(PanScrapeAutoBootstrap.reloadSettings(loaded));
    } catch (_) {
      // 读不到就用出厂默认档，刮削是补数、不挡列表。
    }
  }

  Future<void> _loadTmdbConfig() async {
    try {
      final config = await TmdbConfig.load();
      if (mounted) setState(() => _tmdbConfig = config);
    } catch (_) {
      // 配置读不到就用缺省配置：刮削是补数，失败静默不挡列表。
    }
  }

  /// 重读已登录网盘条目；集合变了（登录/退出回来）就重置视图，
  /// 与魔蚁 didUpdateWidget 的口径一致。返回是否发生重置。
  bool _syncDrives() {
    final entries = widget.driveEntries?.call() ?? CloudDriveStations.entries;
    final stamp = entries.map((e) => e.id).join(',');
    if (stamp == _driveIdsStamp && _drives.isNotEmpty) return false;
    final changed = stamp != _driveIdsStamp;
    _drives = entries;
    _driveIdsStamp = stamp;
    if (changed) {
      _selectedSource = '';
      _drillStack.clear();
      _display.clear();
      _scrapeMeta.clear();
      _scrapeCategory.clear();
      _pageCache.clear();
      _entries = const [];
      _wallData = null;
      // 登录集合变了同步给后台队列：新登录起发现轮、退出清队。
      _autoQueue?.onLoggedInProviders(entries.map(_providerIdOf).toSet());
    }
    return changed;
  }

  @override
  void dispose() {
    _generation++;
    if (widget.driveEntries == null) {
      SourceRegistry.instance.cloudDriveEntriesVersion.removeListener(
        _onCloudEntriesChanged,
      );
    }
    _autoQueue?.disposalVersion.removeListener(_onDisposalChanged);
    _autoQueue?.organizeVersion.removeListener(_onDisposalChanged);
    _autoQueue?.progress.removeListener(_onQueueProgress);
    super.dispose();
  }

  String _pageKey(String query) {
    if (_drillStack.isNotEmpty) {
      final top = _drillStack.last;
      return 'drill|${top.providerId}|${top.categoryId}|$query';
    }
    return 'root|$_selectedSource|$query';
  }

  void _cachePage(String key, List<_PanEntry> entries, String warning) {
    _pageCache.remove(key);
    _pageCache[key] = (entries: entries, warning: warning);
    while (_pageCache.length > _pageCacheCap) {
      _pageCache.remove(_pageCache.keys.first);
    }
  }

  Future<void> _load({bool clearFirst = false, bool dropCache = false}) async {
    if (_syncDrives() && _drives.isEmpty) {
      setState(() {
        _loading = false;
        _error = '';
        _errorIsNotice = false;
        _warning = '';
      });
      return;
    }
    const query = '';
    final key = _pageKey(query);
    if (dropCache) _pageCache.remove(key);
    if (!dropCache) {
      final cached = _pageCache[key];
      if (cached != null) {
        final generation = ++_generation;
        setState(() {
          _entries = cached.entries;
          _warning = cached.warning;
          _loading = false;
          _error = '';
          _errorIsNotice = false;
        });
        unawaited(_enrichThenWall(cached.entries, generation));
        unawaited(_refreshInBackground(key, query, generation));
        return;
      }
    }
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = '';
      _errorIsNotice = false;
      if (clearFirst) _entries = const [];
    });
    try {
      final result = await _fetchView(query);
      if (!mounted || generation != _generation) return;
      _cachePage(key, result.entries, result.warning);
      setState(() {
        _entries = result.entries;
        _warning = result.warning;
        _loading = false;
      });
      unawaited(_enrichThenWall(result.entries, generation));
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        if (isScrapeRateLimitError(error)) {
          // 限流不是故障：友好文案＋普通色，不许显成故障
          // 红字；其余失败原样不动。2026-12-11 起限流停下
          // 不再自动续跑，文案不许再写「自动放慢/稍后继续」。
          _error = '${_currentDriveName()} 请求太频繁，已停下，请稍后手动刷新重试';
          _errorIsNotice = true;
        } else {
          _error = _errorText(error);
          _errorIsNotice = false;
        }
      });
    }
  }

  /// 当前视图所属网盘名（限流文案用）：下钻中取所在盘、
  /// 否则取选中盘；聚合视图取第一家。
  String _currentDriveName() {
    if (_drillStack.isNotEmpty) return _driveName(_drillStack.last.providerId);
    if (_selectedSource.isNotEmpty) return _driveName(_selectedSource);
    if (_drives.isNotEmpty) return _driveName(_providerIdOf(_drives.first));
    return '网盘';
  }

  /// 缓存命中后的静默刷新：现拉与缓存比对，有变化才换上并回写；
  /// 没变化/失败都不动界面（照魔蚁口径）。
  Future<void> _refreshInBackground(
    String key,
    String query,
    int generation,
  ) async {
    try {
      final result = await _fetchView(query);
      if (!mounted || generation != _generation) return;
      final cached = _pageCache[key];
      if (cached == null || _sameEntries(cached.entries, result.entries)) {
        return;
      }
      _cachePage(key, result.entries, result.warning);
      setState(() {
        _entries = result.entries;
        _warning = result.warning;
      });
      unawaited(_enrichThenWall(result.entries, generation));
    } catch (_) {
      // 静默刷新失败：继续显示缓存页。
    }
  }

  bool _sameEntries(List<_PanEntry> a, List<_PanEntry> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].key != b[i].key ||
          a[i].item.title != b[i].item.title ||
          a[i].item.cover != b[i].item.cover) {
        return false;
      }
    }
    return true;
  }

  /// 取当前视图：下钻中只取所在夹；否则按选中网盘取，或聚合
  /// 全部网盘（去重、单盘失败落告警）。单目标失败抛给上层落错误态。
  Future<({List<_PanEntry> entries, String warning})> _fetchView(
    String query,
  ) async {
    if (_drillStack.isNotEmpty) {
      final top = _drillStack.last;
      final client = _client(top.providerId);
      final items = query.isEmpty
          ? (await client.catalog(top.categoryId, 1)).items
          : await client.searchIn(top.categoryId, query);
      return (
        entries: [for (final item in items) _PanEntry(top.providerId, item)],
        warning: '',
      );
    }
    final targets = _selectedSource.isEmpty
        ? _drives.map(_providerIdOf).toList()
        : [_selectedSource];
    if (targets.length == 1) {
      final client = _client(targets.first);
      final items = query.isEmpty
          ? (await client.catalog(
              CloudDriveContentClient.rootCategoryId,
              1,
            )).items
          : await client.search(query);
      return (
        entries: [for (final item in items) _PanEntry(targets.first, item)],
        warning: '',
      );
    }
    final entries = <_PanEntry>[];
    final seen = <String>{};
    final warnings = <String>[];
    for (final providerId in targets) {
      try {
        final client = _client(providerId);
        final items = query.isEmpty
            ? (await client.catalog(
                CloudDriveContentClient.rootCategoryId,
                1,
              )).items
            : await client.search(query);
        for (final item in items) {
          final entry = _PanEntry(providerId, item);
          if (seen.add(entry.key)) entries.add(entry);
        }
      } catch (error) {
        final name = _driveName(providerId);
        warnings.add('$name 加载失败：${_errorText(error)}');
      }
    }
    return (entries: entries, warning: warnings.join(' '));
  }

  String _driveName(String providerId) {
    for (final entry in _drives) {
      if (_providerIdOf(entry) == providerId) return entry.name;
    }
    return providerId;
  }

  String _errorText(Object error) {
    final text = error.toString();
    return text.isEmpty ? '加载失败，请检查网络后重试' : text;
  }

  // --------------------------------------------------------------------------
  // 刮削补数（后台、静默回落）
  // --------------------------------------------------------------------------

  DramaSiteItem _displayOf(_PanEntry entry) =>
      _display[entry.key] ?? entry.item;

  /// 刮削管线（pan_scrape_service）：识别分型 → 缓存 →
  /// 站点链回退 → 字段合并 → 分类，后台跑、不挡浏览与
  /// 播放；结果只改展示副本（标题/封面/副题），原条目身
  /// 份与打开链不动。未刮/刮不到时保持原文件名原样。
  Future<void> _enrichThenWall(List<_PanEntry> entries, int generation) async {
    await _enrichAll(entries, generation);
    if (mounted && generation == _generation) unawaited(_loadWall());
  }

  Future<void> _enrichAll(List<_PanEntry> entries, int generation) async {
    final candidates = entries
        .where((e) => !e.isAggregateFolder)
        .take(_scrapeSettings.perPageCap)
        .toList();
    if (candidates.isEmpty) return;
    final service = _service;
    var next = 0;
    var done = 0;
    // 右上角刮削圆圈认页内补刮（2027-01-01 用户令）：
    // 开刮即报 0/总数、逐条推进、刮完清掉圆圈消失。
    PanScrapeAutoBootstrap.pageScrapeProgress.value = (
      done: 0,
      total: candidates.length,
    );
    Future<void> worker() async {
      while (mounted && generation == _generation) {
        if (next >= candidates.length) return;
        final entry = candidates[next++];
        await _scrapeOne(service, entry, force: false);
        done++;
        if (generation == _generation) {
          PanScrapeAutoBootstrap.pageScrapeProgress.value = (
            done: done,
            total: candidates.length,
          );
        }
        if (!mounted || generation != _generation) return;
      }
    }

    try {
      await Future.wait([
        for (var i = 0; i < _scrapeSettings.concurrency; i++) worker(),
      ]);
    } finally {
      if (generation == _generation) {
        PanScrapeAutoBootstrap.pageScrapeProgress.value = null;
      }
    }
  }

  Future<void> _scrapeOne(
    PanScrapeService service,
    _PanEntry entry, {
    required bool force,
  }) async {
    // 文件夹不按名刮（2026-12-15 用户令：没视频一个文件夹
    // 名就刮太草率）：夹内正片文件自己刮，文件夹卡只在自动
    // 队列确认夹内有可播正片后才有刮削记录。
    if (entry.item.id.startsWith('folder:')) return;
    // 广告类扩展名（2026-12-11：txt/html/apk/exe 刮出来基本是
    // 游戏推广广告）：不发刮削请求、不写缓存记录，与自动队列
    // 入队筛同一口径。
    if (panAutoAdExtensions.contains(fileExtension(entry.item.title))) {
      return;
    }
    // 已知非视频文件（图片/字幕/音频/压缩包等）不刮：自动队
    // 列入队筛早就跳过，本页补数此前漏了这一道，浏览文件夹
    // 就把封面图/字幕按番号刮成作品卡上墙，点开没有 mp4
    // 不能播（2026-12-16 用户报）。无扩展名/未知扩展名不拦
    // （可能是无扩展名正片），与自动队列同口径。
    if (panIsKnownNonVideoFile(entry.item.title)) return;
    final identity = panIdentify(entry.item.title);
    final PanScrapeOutcome outcome;
    if ((!_scrapeSettings.autoScrape ||
            !_scrapeSettings.scrapeDriveEnabled(entry.providerId)) &&
        !force) {
      // 自动刮关或这个网盘没被选来刮削：只认缓存里已有的
      // 结果上墙，不发新刮削请求。长按单条手动重刮（force）
      // 是用户当场点名，仍可刮这一条。
      final cached =
          await service.cache.byItem(entry.key) ??
          await service.cache.byIdentity(identity.stableKey);
      if (cached == null) return; // 没刮过：不下分类结论
      if (cached.isNegative) {
        if (mounted) {
          setState(() => _scrapeCategory[entry.key] = 'unidentified');
        }
        return;
      }
      outcome = PanScrapeOutcome(
        identity: identity,
        meta: cached.meta,
        complete: cached.meta!.isComplete,
        categoryId: panClassify(identity, cached.meta),
        fromCache: true,
        visitedSites: const [],
      );
    } else {
      outcome = await service.scrape(
        identity,
        itemKey: entry.key,
        force: force,
      );
    }
    if (!mounted) return;
    setState(() {
      _scrapeCategory[entry.key] = outcome.categoryId;
      final meta = outcome.meta;
      if (meta == null) return;
      _scrapeMeta[entry.key] = meta;
      final base = _display[entry.key] ?? entry.item;
      final scrapedCover = meta.displayCover(
        preferVertical: _scrapeSettings.preferVerticalPoster,
      );
      _display[entry.key] = DramaSiteItem(
        id: base.id,
        title: meta.title.isNotEmpty ? meta.title : base.title,
        cover: scrapedCover.isNotEmpty ? scrapedCover : base.cover,
        remark: base.remark,
      );
    });
    _maybeArchive(entry, outcome, force: force);
  }

  PanScrapeArchiver get _archiverInstance {
    final existing = _archiver;
    if (existing != null) return existing;
    final built = PanScrapeArchiver(
      settings: _scrapeSettings,
      cache: _service.cache,
      executorFor: (_) =>
          EnginePanDriveMoveExecutor(engineProvider: CloudDriveFactory.engine),
    );
    _archiver = built;
    return built;
  }

  /// 刮后真实归档（补移动批）：开关开、非文件夹、非注入
  /// 假管线时，后台把刮成且分类明确的条目移进网盘分类
  /// 文件夹。三道闸与幂等都在归档器里把；这里失败全静
  /// 默（归档是补数动作、不挡浏览，逐条原因在归档器记账
  /// 里）。注意：条目移走后当前页的展示副本仍在，刷新/
  /// 重进文件夹后以网盘实况为准。
  void _maybeArchive(
    _PanEntry entry,
    PanScrapeOutcome outcome, {
    bool force = false,
  }) {
    if (!_scrapeSettings.realMoveEnabled) return;
    // 没选来刮削的网盘不因缓存命中就真实移动文件；长按手
    // 动重刮（force）同刮削口径放行。
    if (!force && !_scrapeSettings.scrapeDriveEnabled(entry.providerId)) {
      return;
    }
    if (_fakePipeline) return;
    if (entry.item.id.startsWith('folder:')) return;
    unawaited(_archive(entry, outcome));
  }

  /// 条目当前所在文件夹（记账用）：取下钻栈里该网盘最深
  /// 一层的文件夹 id；没下钻过就是根目录（记空串）。
  String _currentFolderIdOf(String providerId) {
    for (final level in _drillStack.reversed) {
      if (level.providerId != providerId) continue;
      const prefix = 'folder:';
      return level.categoryId.startsWith(prefix)
          ? level.categoryId.substring(prefix.length)
          : level.categoryId;
    }
    return '';
  }

  Future<void> _archive(_PanEntry entry, PanScrapeOutcome outcome) async {
    try {
      await _archiverInstance.archiveOne(
        PanArchiveJob(
          providerId: entry.providerId,
          itemKey: entry.key,
          itemId: entry.item.id,
          fileName: entry.item.title,
          fromFolderId: _currentFolderIdOf(entry.providerId),
          outcome: outcome,
        ),
      );
    } catch (_) {
      // 归档失败静默：原因在归档器记账里，文件仍在原地。
    }
  }

  void _showRescrapeResult(PanScrapeOutcome outcome) {
    final messenger = ScaffoldMessenger.of(context);
    if (outcome.meta != null && outcome.complete) {
      messenger.showSnackBar(
        SnackBar(content: Text('已刮到：${outcome.meta!.title}')),
      );
    } else if (outcome.meta != null) {
      messenger.showSnackBar(const SnackBar(content: Text('刮到部分信息，封面或标题仍缺')));
    } else {
      messenger.showSnackBar(const SnackBar(content: Text('没刮到，保持原文件名')));
    }
  }

  // --------------------------------------------------------------------------
  // 媒体库海报墙（默认视图）：主体是刮削缓存里的成果
  // --------------------------------------------------------------------------

  /// 读刮削缓存组墙：范围＝选中网盘（或全部已登录盘），
  /// 虚拟集中键摘去广告组。缓存读不到时保留旧墙、不报错
  /// （墙是呈现层，失败静默与全页补数口径一致）。
  /// 2026-12-11 重启丢失批：先重同步 drives 再读——冷启动
  /// 时注册表刷新还没填表，墙开头就因 drives 为空 return、
  /// 之后又没有任何路径补读，刮好的视频一直在缓存里、墙
  /// 就是不显示。_syncDrives 是同步纯函数，调用成本可忽略。
  Future<void> _loadWall() async {
    if (_wallLoadInFlight) {
      _wallLoadPending = true;
      return;
    }
    _wallLoadInFlight = true;
    try {
      await _loadWallOnce();
      while (_wallLoadPending && mounted) {
        _wallLoadPending = false;
        await _loadWallOnce();
      }
    } finally {
      _wallLoadInFlight = false;
      _wallLoadPending = false;
    }
  }

  Future<void> _loadWallOnce() async {
    _syncDrives();
    if (_drives.isEmpty) return;
    if (mounted) setState(() => _wallLoading = true);
    try {
      final records = await _service.cache.allRecords();
      if (!mounted) return;
      final scope = _selectedSource.isEmpty
          ? _drives.map(_providerIdOf).toSet()
          : {_selectedSource};
      var wall = buildPanMediaWall(
        records: records,
        providerScope: scope,
        virtualDisposedKeys: _virtualDisposedKeys,
        preferVerticalPoster: _scrapeSettings.preferVerticalPoster,
      );
      // 继续观看段：读既有播放历史（记忆播放同一份历史
      // 盒），只取网盘条目；历史读不到就没这段，不挡墙。
      try {
        final history = LibraryStore.instance.historySnapshot();
        final scrapedByItemKey = <String, PanMediaWallEntry>{
          for (final entry in [
            ...wall.recent,
            for (final group in wall.groups) ...group.entries,
            ...wall.unidentified,
          ])
            entry.itemKey: entry,
        };
        wall = wall.withContinueWatching(
          buildPanContinueWatching(
            history: history,
            providerScope: scope,
            scrapedByItemKey: scrapedByItemKey,
          ),
        );
      } catch (_) {
        // 历史盒未就绪（测试/首启）：继续观看段留空。
      }
      setState(() {
        _wallData = wall;
        _wallLoading = false;
      });
      // .strm 虚拟分类同步落 app 本地库（12.89）：不移动
      // 网盘文件、不改导入库原文件；全量重建清死条目。
      unawaited(PanStrmVirtualLibrary.instance.syncFromWall(wall));
    } catch (_) {
      if (mounted) setState(() => _wallLoading = false);
    }
  }

  /// 点继续观看卡：重建条目走既有打开链，播放器打开后
  /// 按历史自动续播（续播判定在播放侧，本页不重复实现）。
  /// 文件条目先按墙卡同口径种条目直达（见 [_openWallFile]）。
  void _onTapContinueWatching(PanContinueWatchingEntry entry) {
    final panEntry = _PanEntry(
      entry.providerId,
      DramaSiteItem(id: entry.itemId, title: entry.title, cover: entry.cover),
    );
    unawaited(
      _openWallFile(
        providerId: entry.providerId,
        itemId: entry.itemId,
        fileName: entry.fileName,
        panEntry: panEntry,
      ),
    );
  }

  /// 点墙上卡片（12.88 口径）：刮削到的视频/文件夹一律
  /// 直达详情/播放，禁止跳进网盘文件夹浏览。文件夹条目
  /// 种成文件夹真身后走详情页，详情页列子视频选集播放。
  /// 例外（2026-12-14 用户报障）：女优本人卡（头像）点开
  /// 先进她的作品网格列表，点网格卡才进播放详情页——此
  /// 前头像直达详情页、作品没数据。
  void _onTapWallEntry(PanMediaWallEntry entry) {
    if (panIsActressPersonEntry(entry)) {
      final wall = _wallData;
      final works = wall == null
          ? const <PanMediaWallEntry>[]
          : panActressWorksFor(wall, entry);
      // 当前页看作品：内嵌覆盖墙面，不推新路由。
      setState(() => _inlineActress = (person: entry, works: works));
      return;
    }
    // 刮好的 TG 套字段种进详情覆盖层（12.92）：详情页
    // 直接读刮好的，不每次现查；种失败不挡打开。
    final meta = entry.meta;
    if (meta != null) unawaited(seedFilmFillOverlayFromScrape(meta));
    final detailId = entry.isFolder
        ? CloudDriveEngine.dramaId(
            entry.providerId,
            entry.itemId.startsWith('folder:')
                ? CloudDriveContentClient.folderCategoryOf(entry.itemId)
                : _wallFileIdOf(entry.itemId),
          )
        : entry.itemId;
    final panEntry = _PanEntry(
      entry.providerId,
      DramaSiteItem(id: detailId, title: entry.title, cover: entry.cover),
    );
    unawaited(
      _openWallFile(
        providerId: entry.providerId,
        itemId: entry.itemId,
        fileName: entry.fileName,
        panEntry: panEntry,
        isFolder: entry.isFolder,
      ),
    );
  }

  /// 墙上文件条目的直达打开：文件名缺（老记录）→ 不导
  /// 航、留在墙面给原因；有文件名 → 经登记表取该站客户
  /// 端，是网盘客户端就先种条目，种成才走原打开链，种
  /// 不成（未登录等）同样留在墙面给原因。取不到网盘客
  /// 户端（测试注入打开链等情形）不误伤、直接走原链。
  Future<void> _openWallFile({
    required String providerId,
    required String itemId,
    required String fileName,
    required _PanEntry panEntry,
    bool isFolder = false,
  }) async {
    if (fileName.isEmpty) {
      _showWallNotice('这条记录是早先刮的，缺文件名没法直达，请重新刮削后再打开');
      return;
    }
    DramaSiteContentClient? client;
    try {
      client = await SourceRegistry.instance.clientFor('cloud:$providerId');
    } catch (_) {
      client = null;
    }
    if (!mounted) return;
    if (client is CloudDriveContentClient) {
      final seeded = await client.seedFileEntry(
        fileId: isFolder && itemId.startsWith('folder:')
            ? CloudDriveContentClient.folderCategoryOf(itemId)
            : _wallFileIdOf(itemId),
        fileName: fileName,
        isFolder: isFolder,
      );
      if (!mounted) return;
      if (!seeded) {
        _showWallNotice('${_driveName(providerId)} 还没登录或暂时取不到这条文件，请到设置里确认网盘登录');
        return;
      }
    }
    _onTapEntry(panEntry);
  }

  /// 条目 id → 网盘文件 id：墙条目是 dramaId 形
  /// （`<网盘>:<文件id>`），继续观看是历史 id 形
  /// （`cloud:<网盘>:<文件id>`），都归一到文件 id。
  String _wallFileIdOf(String itemId) {
    var id = itemId;
    if (id.startsWith('cloud:')) id = id.substring('cloud:'.length);
    return CloudDriveEngine.fileIdOf(id);
  }

  void _showWallNotice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  /// 墙上长按强刮：身份由稳定钥匙重建（缓存里没有原始
  /// 文件名），刮完重组墙并按既有口径报结果。
  Future<void> _rescrapeWallEntry(PanMediaWallEntry entry) async {
    // 存量非视频记录（旧版把字幕/图片刮上墙）不重刮：重刮只
    // 会再写一条没有 mp4 的卡。提示后留墙面，记录由组墙口径
    // 不再挂卡（见 pan_media_wall）。
    if (!entry.isFolder && panIsKnownNonVideoFile(entry.fileName)) {
      _showWallNotice('这条是字幕/图片等非视频文件，不刮削成作品');
      return;
    }
    final outcome = await _service.scrape(
      panIdentityFromStableKey(entry.identityKey, meta: entry.meta),
      itemKey: entry.itemKey,
      force: true,
    );
    if (!mounted) return;
    unawaited(_loadWall());
    _showRescrapeResult(outcome);
  }

  // --------------------------------------------------------------------------
  // 交互
  // --------------------------------------------------------------------------

  /// 墙条目预览取流：与点卡直达同口径先种条目，再走
  /// resolveSitePreviewSource 统一取流（本地网盘线路
  /// 优先、失败回 null 留封面，不报错上屏）。
  Future<FilmStripSource?> _previewSourceOf(PanMediaWallEntry entry) async {
    try {
      DramaSiteContentClient? client;
      try {
        client = await SourceRegistry.instance.clientFor(
          'cloud:${entry.providerId}',
        );
      } catch (_) {
        client = null;
      }
      if (client is CloudDriveContentClient) {
        final seeded = await client.seedFileEntry(
          fileId: _wallFileIdOf(entry.itemId),
          fileName: entry.fileName,
          isFolder: false,
        );
        if (!seeded) return null;
      }
      final source = await resolveSitePreviewSource(
        'cloud:${entry.providerId}',
        DramaSiteItem(id: entry.itemId, title: entry.title, cover: entry.cover),
      );
      return source == null
          ? null
          : FilmStripSource(source.url, keyHex: source.keyHex);
    } catch (_) {
      return null;
    }
  }

  /// 站源类型标签（录屏版式全部/猫源/PY/HTML/网盘…）：
  /// 按登记行真实形态映射，不编造。
  static String _sourceTypeLabel(SourceEntry entry) => switch (entry.kind) {
    SourceKind.cloudDrive => '网盘',
    SourceKind.pyImport => 'PY',
    SourceKind.htmlImport => 'HTML',
    SourceKind.jsImport || SourceKind.idjPlugin => '猫源',
    SourceKind.jarImport => 'Jar',
    SourceKind.xbpqImport => 'XBPQ',
    SourceKind.hopePlugin => 'Hope',
    SourceKind.customMaccms || SourceKind.remoteJson => '在线',
    _ => '本地',
  };

  /// 站源选择弹窗（搜索＋类型筛选＋列表打勾）：网盘选
  /// 范围过滤刮削墙（全部网盘/单盘），在线/本地站源点
  /// 选进站浏览。没登录的网盘不出现（登录才显定版）；
  /// 没开 18 成人站不进弹窗。
  Future<void> _pickSource() async {
    final adultOn = MidnightGate.activated.value;
    final online = <SourcePickerEntry>[];
    for (final entry in SourceRegistry.instance.custom) {
      if (!entry.enabled || isBookSourceEntry(entry)) continue;
      if (entry.contentType == ContentType.music) continue;
      if (!adultOn &&
          (entry.name.trimLeft().startsWith('🔞') ||
              entry.extra['isAdult'] == true ||
              entry.extra['adult'] == true)) {
        continue;
      }
      online.add(
        SourcePickerEntry(
          id: 'site:${entry.id}',
          name: entry.name,
          deletable: false,
          typeLabel: _sourceTypeLabel(entry),
        ),
      );
    }
    final picked = await showSitePickerDialog(
      context,
      sectionName: '多媒体',
      currentId: 'drive:$_selectedSource',
      groups: [
        SourcePickerGroup(
          title: '网盘刮削',
          entries: [
            const SourcePickerEntry(
              id: 'drive:',
              name: '全部网盘',
              deletable: false,
              typeLabel: '网盘',
            ),
            for (final drive in _drives)
              SourcePickerEntry(
                id: 'drive:${_providerIdOf(drive)}',
                name: drive.name,
                deletable: false,
                typeLabel: '网盘',
              ),
          ],
        ),
        if (online.isNotEmpty) SourcePickerGroup(title: '站源', entries: online),
      ],
    );
    if (!mounted || picked == null) return;
    if (picked.startsWith('drive:')) {
      final providerId = picked.substring('drive:'.length);
      if (providerId == _selectedSource) return;
      setState(() {
        _selectedSource = providerId;
        _drillStack.clear();
        _pageCache.clear();
      });
      unawaited(_load(dropCache: true));
      unawaited(_loadWall());
      return;
    }
    if (picked.startsWith('site:')) {
      final siteId = picked.substring('site:'.length);
      final entry = SourceRegistry.instance.customById(siteId);
      if (entry == null) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) =>
              SiteBrowsePage(siteId: entry.id, siteName: entry.name),
        ),
      );
    }
  }

  void _onTapEntry(_PanEntry entry) {
    // 12.88：刮削条目只进详情/播放，folder: 形条目不下钻浏览。
    if (entry.isFolder) return;
    final display = _displayOf(entry);
    final siteId = 'cloud:${entry.providerId}';
    final opener = widget.onOpenItem;
    if (opener != null) {
      opener(context, siteId, display);
    } else {
      unawaited(openDramaSiteItem(context, siteId, display));
    }
  }

  // --------------------------------------------------------------------------
  // 界面
  // --------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_drives.isEmpty) return _loggedOutView();
    // 网盘首页：轮播＋分类段（最近加入/继续观看/按类别/
    // 未识别/广告组）。页眉杂项不画（刮削进度、网盘 chip、
    // 搜索框、媒体库/文件夹切换、面包屑）；刮削设置与网盘
    // 登入在设置页，首页不挂入口。
    final inline = _inlineActress;
    return PopScope(
      canPop: inline == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _inlineActress = null);
      },
      // 墙面与作品同页切换（IndexedStack 保活墙面；
      // Visibility 保活层会挡上层点击，不用）。
      child: IndexedStack(
        key: const ValueKey('pan-multimedia-body'),
        index: inline == null ? 0 : 1,
        children: [
          Column(children: [Expanded(child: _wallBody())]),
          inline == null
              ? const SizedBox.shrink()
              : PanActressWorksPage(
                  person: inline.person,
                  works: inline.works,
                  onTapWork: _onTapWallEntry,
                  onLongPressWork: (work) =>
                      unawaited(_rescrapeWallEntry(work)),
                  embedded: true,
                  onClose: () => setState(() => _inlineActress = null),
                ),
        ],
      ),
    );
  }

  Widget _loggedOutView() {
    return Center(
      key: const ValueKey('pan-multimedia-empty'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.cloud_off_outlined,
              size: 48,
              color: Colors.white70,
            ),
            const SizedBox(height: 12),
            const Text(
              '还没有登录任何网盘',
              style: TextStyle(fontSize: 16, color: Colors.white),
            ),
            const SizedBox(height: 8),
            const Text(
              '请到「设置 → 网盘」登录 115 / 夸克 / 阿里 / 百度 / 移动云盘，'
              '刮削到的视频会在这里按分类显示',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }

  /// 媒体库墙：还没组过/组墙中先转圈；缓存里一点成果都
  /// 没有时给空态（后台在刮会自动上墙）。
  Widget _wallBody() {
    final data = _wallData;
    if (data == null || (_wallLoading && data.isEmpty)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (data.isEmpty) {
      return Center(
        key: const ValueKey('pan-media-wall-empty'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.movie_outlined, size: 48, color: Colors.white70),
              const SizedBox(height: 12),
              const Text(
                '还没有刮削成果',
                style: TextStyle(fontSize: 16, color: Colors.white),
              ),
              const SizedBox(height: 8),
              const Text(
                '在「设置 → 网盘刮削设置」打开启动刮削后，'
                '后台刮到的影片会自动出现在这里，按分类分组显示',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70),
              ),
            ],
          ),
        ),
      );
    }
    return PanMediaWallView(
      data: data,
      onTapEntry: _onTapWallEntry,
      onLongPressEntry: (entry) => unawaited(_rescrapeWallEntry(entry)),
      onTapContinue: _onTapContinueWatching,
      providerNameOf: _driveName,
      // 头像卡显关联作品数（2026-12-14）：关联纯本地算，
      // 存量记录直接补，不重刮网盘。
      actressWorkCounts: {
        for (final e in panActressWorksIndex(data).entries)
          e.key: e.value.length,
      },
      // 轮播/卡片自动预览：种条目后走统一取流链，取不到
      // 留封面；文件夹与缺文件名不预览。
      previewResolverFor: _fakePipeline
          ? null
          : (entry) => entry.isFolder || entry.fileName.isEmpty
                ? null
                : () => _previewSourceOf(entry),
      sourceLabel: _selectedSource.isEmpty
          ? '全部网盘'
          : _driveName(_selectedSource),
      onPickSource: () => unawaited(_pickSource()),
    );
  }
}

/// 测试注入的假本地适配器：把 widget 的 coverFetcher 包成
/// 「本地库」一站（回封面即视为本地命中）。
class _FakeCoverAdapter extends PanScrapeAdapter {
  _FakeCoverAdapter(this._fetch);
  final PanMediaCoverFetcher _fetch;

  @override
  PanScrapeSiteSpec get spec => panScrapeSiteSpecs['local']!;

  @override
  Future<PanScrapedMeta?> fetch(PanScrapeContext ctx) async {
    final code = ctx.identity.code;
    if (code == null || code.isEmpty) return null;
    final cover = await _fetch(code);
    if (cover.isEmpty) return null;
    return PanScrapedMeta(
      cover: cover,
      poster: cover,
      code: code,
      sourceSite: 'local',
    );
  }
}

/// 测试注入的假 TMDB 适配器：把 widget 的 metadataFetcher
/// 包成 TMDB 一站，映射口径与 PanTmdbAdapter 一致。
class _FakeTmdbAdapter extends PanScrapeAdapter {
  _FakeTmdbAdapter(this._fetch, this._config);
  final PanMediaMetadataFetcher _fetch;
  final TmdbConfig _config;

  @override
  PanScrapeSiteSpec get spec => panScrapeSiteSpecs['tmdb']!;

  @override
  Future<PanScrapedMeta?> fetch(PanScrapeContext ctx) async {
    final parsed = ctx.identity.parsed;
    if (parsed == null) return null;
    final meta = await _fetch(title: parsed.searchTitle, year: parsed.year);
    if (meta == null) return null;
    return PanScrapedMeta(
      title: meta.title,
      originalTitle: meta.originalTitle,
      cover: meta.backdropUrl(_config),
      poster: meta.posterUrl(_config),
      overview: meta.overview,
      rating: meta.voteAverage?.toString() ?? '',
      releaseDate: meta.year,
      tmdbId: meta.tmdbId,
      sourceSite: 'tmdb',
    );
  }
}
