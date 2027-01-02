/// 网盘刮削编排服务：识别 → 查缓存 → 按分型站点链逐站
/// 回退 → 字段级合并 → 成功门槛判定 → 落缓存 → 分类。
///
/// 纪律（调查 §4.5/§4.6 与用户令）：
/// - 单站限速（2026-12-15 多线程刮削批改站门）：同站两次
///   请求的**起始**间隔不低于设置档（JavDB 2 秒防封 IP），
///   但取数本身多路并行——旧口径站锁罩住整段取数＋重试，
///   3 个工人打同一站实际串成 1 路（本地库零间隔也被锁串
///   行）。新站门＝槽位预订（起始时刻排队、等待在锁外）＋
///   单站在途上限（在线站至多 4 路、本地库按并发数）；失
///   败重试有上限且带退避（适配器抛错才重试，查不到不重
///   试、不空打站点），撞限流（429/太频繁）整站槽位后推，
///   所有工人一起退避、不连环撞墙；
/// - 增量刮：正缓存认住、不按龄过期（2026-12-04 用户
///   报障定版：已刮条目只有本身变了才重刮——变没变由后
///   台队列的指纹账判定、指纹变才 force，本层不再拿时间
///   作废已刮成果）；负缓存 6 小时内不重试；手动重刮
///   （force）绕过缓存；
/// - 刮成即停：合并结果封面＋标题齐（成功门槛）立刻停链，
///   不再打扰后面的站；
/// - 成人链总开关关时，番号/无码/FC2/cid/国产型直接落
///   未刮（不发任何请求），影视型不受影响。
library;

import 'dart:async';
import 'dart:io';

import '../actress/actress_film_library.dart';
import '../actress/actress_working_db.dart';
import 'pan_scrape_adapter.dart';
import 'pan_scrape_adapters_impl.dart';
import 'pan_scrape_archive.dart';
import 'pan_scrape_cache.dart';
import 'pan_scrape_actress.dart';
import 'cloud_drive_types.dart';
import 'pan_scrape_identify.dart';
import 'pan_scrape_log.dart';
import 'pan_scrape_models.dart';
import 'pan_scrape_settings.dart';

/// 女优头像补数（合并后按名补缺，测试注入点）。
typedef PanAvatarFiller = Future<String> Function(String name);

/// 导入库在某时刻之后换过没有（换库后负缓存复核的探针，
/// 测试注入点）：生产缺省比工作库文件 mtime——mtime 比
/// 记录写下时间新＝换过库；文件不在／读不到／任何异常都
/// 回 false（旧负照认，不因探针失败多打站）。
typedef PanLocalDbChangedSince = Future<bool> Function(int atMs);

/// 限流判定（与自动队列 isScrapeRateLimitError 同口径，
/// 队列侧转调本函数防漂移）：错误文案含「太频繁」/「429」/
/// 「rate limit」/「too many requests」即认限流。服务层撞
/// 限流整站退避（见站门），队列层撞限流整盘退避。
bool panScrapeIsRateLimitError(Object error) {
  final text = error.toString().toLowerCase();
  return text.contains('太频繁') ||
      text.contains('429') ||
      text.contains('rate limit') ||
      text.contains('too many requests');
}

/// 一次刮削的结局。
class PanScrapeOutcome {
  const PanScrapeOutcome({
    required this.identity,
    required this.meta,
    required this.complete,
    required this.categoryId,
    required this.fromCache,
    required this.visitedSites,
    this.chainErrored = false,
    this.reason = '',
  });

  final PanScrapeIdentity identity;

  /// 合并后的元数据；全链落空为 null。
  final PanScrapedMeta? meta;

  /// 是否刮成（成功门槛：封面＋标题齐）。
  final bool complete;

  /// 归档分类 id（pan_scrape_archive 定稿名单）。
  final String categoryId;

  final bool fromCache;

  /// 本次实际打过的站（记账/排障用）。
  final List<String> visitedSites;

  /// 本次链上有没有站是「抛错重试用尽」而非「查不到」：
  /// 后台队列判「终局未识别」时用——抛错不算链走完，
  /// 不能据此判广告（2026-11-29 广告处置口径）。
  final bool chainErrored;

  /// 未识别/失败原因（负缓存与刮削日志共用；成功为空）。
  final String reason;
}

class PanScrapeService {
  PanScrapeService({
    required this.settings,
    PanScrapeDeps? deps,
    Map<String, PanScrapeAdapter>? adapters,
    PanScrapeCache? cache,
    PanAvatarFiller? avatarFiller,
    PanActressNameMatcher? actressMatcher,
    PanLocalDbChangedSince? localDbChangedSince,
    PanScrapeLog? scrapeLog,
    Future<void> Function(Duration)? sleeper,
    int Function()? nowMs,
    // 等单站在途名额的上限：名额 holder 悬住（底层取数永
    // 不返回）时后来者会永远等下去、整站堵死。合法最长持
    // 有约 25 秒（单次取数超时），取 180 秒余量：到时强行
    // 越过名额继续（不占名额跑完不释放）。
    this.lockWaitTimeout = const Duration(seconds: 180),
    this.chainTimeout = const Duration(seconds: 25),
  }) : deps = deps ?? PanScrapeDeps(),
       adapters = adapters ?? panBuildAdapters(),
       cache =
           cache ?? PanScrapePrefsCache(maxEntries: settings.maxCacheEntries),
       _avatarFiller = avatarFiller,
       _actressMatcher = actressMatcher,
       _localDbChangedSince =
           localDbChangedSince ?? _defaultLocalDbChangedSince,
       _scrapeLog = scrapeLog ?? PanScrapeLog.instance,
       _sleeper = sleeper ?? ((d) => Future<void>.delayed(d)),
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// 导入库换过没有（生产缺省，见 [PanLocalDbChangedSince]）：
  /// 工作库文件 mtime 比记录写下时间新＝换过库。导入换库
  /// 是同路径改名顶替，mtime 就是导入时刻，旧记录的 atMs
  /// 一定比它早；mtime 不新＝没换过。
  static Future<bool> _defaultLocalDbChangedSince(int atMs) async {
    try {
      final signature = filmDbFileSignature(File(await actressWorkingDbPath()));
      final modifiedMs = signature?.modifiedMs;
      if (modifiedMs == null) return false;
      return modifiedMs > atMs;
    } catch (_) {
      return false;
    }
  }

  final PanScrapeSettings settings;
  final PanScrapeDeps deps;
  final Map<String, PanScrapeAdapter> adapters;
  final PanScrapeCache cache;

  /// 等单站在途名额的上限（见构造器注释）。
  final Duration lockWaitTimeout;

  /// 适配器链总时限：单件刮削整链最多跑这么久，超时带
  /// 已刮到的部分结果收尾（没刮到按链出错退避重试），不
  /// 让一件在冷门站上拖住整个泵。
  final Duration chainTimeout;
  final PanAvatarFiller? _avatarFiller;
  final PanActressNameMatcher? _actressMatcher;
  final PanLocalDbChangedSince _localDbChangedSince;
  final PanScrapeLog _scrapeLog;
  final Future<void> Function(Duration) _sleeper;
  final int Function() _nowMs;

  /// 站门账（2026-12-15 多线程刮削批）：每站下一个可起始
  /// 时刻＋当前在途数＋等名额的队伍。槽位预订在同步段完
  /// 成（单 isolate 内原子），等待与取数都在锁外并行。
  final _nextSiteSlotMs = <String, int>{};
  final _siteInFlight = <String, int>{};
  final _siteWaiters = <String, List<Completer<void>>>{};

  bool get _adultAllowed => settings.adultChainEnabled;

  bool _isAdultKind(PanScrapeKind kind) => kind != PanScrapeKind.film;

  /// 女优名匹配器（测试注入假件；缺省生产装配，JavDB 请求
  /// 走本服务的站限速——与站点链共用同一本槽位账）。
  PanActressNameMatcher get _matcher =>
      _actressMatcher ??
      (_productionMatcher ??= PanActressNameMatcher.production(
        throttleSite: _throttleSite,
      ));

  PanActressNameMatcher? _productionMatcher;

  /// 单站在途上限：在线站至多 4 路（起始间隔已由槽位排
  /// 开，在途再多只会堆在站点限流上）；并发档调低时跟
  /// 着低。本地库零间隔不设站上限（12＝并发档上限）：实
  /// 际并行由工人总数（队列泵/墙面 worker）决定，本地读
  /// 并行不打任何外部站，队列运行时改档也不被旧服务设置
  /// 里的并发数卡住。
  int _siteParallelCap(String siteId) {
    if (settings.rateFor(siteId).minInterval <= Duration.zero) {
      return 12;
    }
    final workers = panScrapeClampConcurrency(settings.concurrency);
    return workers < 4 ? workers : 4;
  }

  /// 占一个单站在途名额：满了排队等释放；等超
  /// [lockWaitTimeout] 强行越过（回 false，跑完不释放，
  /// 免得悬住的 holder 把整站堵死）。
  Future<bool> _acquireSite(String siteId) async {
    final cap = _siteParallelCap(siteId);
    while ((_siteInFlight[siteId] ?? 0) >= cap) {
      final completer = Completer<void>();
      _siteWaiters.putIfAbsent(siteId, () => []).add(completer);
      try {
        await completer.future.timeout(lockWaitTimeout);
      } on TimeoutException {
        _siteWaiters[siteId]?.remove(completer);
        return false;
      }
    }
    _siteInFlight[siteId] = (_siteInFlight[siteId] ?? 0) + 1;
    return true;
  }

  void _releaseSite(String siteId) {
    final left = (_siteInFlight[siteId] ?? 1) - 1;
    if (left <= 0) {
      _siteInFlight.remove(siteId);
    } else {
      _siteInFlight[siteId] = left;
    }
    final waiters = _siteWaiters[siteId];
    if (waiters != null && waiters.isNotEmpty) {
      final next = waiters.removeAt(0);
      if (!next.isCompleted) next.complete();
    }
  }

  /// 预订本站下一个起始槽位并等到点：起始时刻按最小间隔
  /// 逐个排开（防封口径不变），但等待不占任何锁——多个工
  /// 人各自等各自的槽位、到点并行取数。预订在同步段完成，
  /// 并发调用不会订到同一槽位。
  Future<void> _awaitSiteSlot(String siteId) async {
    final interval = settings.rateFor(siteId).minInterval;
    if (interval <= Duration.zero) return;
    final now = _nowMs();
    final next = _nextSiteSlotMs[siteId] ?? 0;
    final start = now > next ? now : next;
    _nextSiteSlotMs[siteId] = start + interval.inMilliseconds;
    final wait = start - now;
    if (wait > 0) await _sleeper(Duration(milliseconds: wait));
  }

  /// 撞限流整站退避：本站后续槽位整体后推，所有工人一起
  /// 等，不让没撞墙的工人继续往墙上撞。
  void _penalizeSite(String siteId, Duration penalty) {
    final until = _nowMs() + penalty.inMilliseconds;
    final next = _nextSiteSlotMs[siteId] ?? 0;
    if (until > next) _nextSiteSlotMs[siteId] = until;
  }

  /// 单站限速（只占槽位）：与 [_fetchWithRateLimit] 共用同
  /// 一本槽位账，JavDB 女优名匹配的 search／详情各占一次
  /// （JavDB 2 秒档）。取数在调用方手里、不占在途名额。
  Future<void> _throttleSite(String siteId) => _awaitSiteSlot(siteId);

  /// 刮一个条目。[itemKey] 是网盘条目唯一键（providerId|
  /// 条目 id），缓存按它与识别钥匙双索引。
  Future<PanScrapeOutcome> scrape(
    PanScrapeIdentity identity, {
    required String itemKey,
    bool force = false,
    String? parentActressName,
    String parentFolderName = '',
    int sizeBytes = 0,
    int? durationSeconds,
    bool? isFolder,
  }) async {
    try {
      final outcome = await _scrapeInternal(
        identity,
        itemKey: itemKey,
        force: force,
        parentActressName: parentActressName,
        parentFolderName: parentFolderName,
        sizeBytes: sizeBytes,
        durationSeconds: durationSeconds,
        isFolder: isFolder,
      );
      // 缓存命中不重复记账（12.92：同一条目日志出现 9 次，
      // 多是墙重建反复读缓存）——只记真跑链/手动强刮。
      if (!outcome.fromCache) {
        unawaited(
          _recordLog(
            identity,
            itemKey,
            outcome,
            sizeBytes: sizeBytes,
            durationSeconds: durationSeconds,
          ),
        );
      }
      return outcome;
    } catch (error) {
      unawaited(
        _scrapeLog.record(
          providerId: _providerOf(itemKey),
          itemKey: itemKey,
          rawName: identity.rawName,
          result: 'error',
          kind: identity.kind.name,
          code: identity.code ?? '',
          reason: '刮削异常：$error',
        ),
      );
      rethrow;
    }
  }

  static String _providerOf(String itemKey) {
    final split = itemKey.indexOf('|');
    return split > 0 ? itemKey.substring(0, split) : '';
  }

  Future<void> _recordLog(
    PanScrapeIdentity identity,
    String itemKey,
    PanScrapeOutcome outcome, {
    required int sizeBytes,
    required int? durationSeconds,
  }) async {
    final name = identity.rawName;
    // 已认出番号的条目（番号在父夹、文件名是域名乱码）不因
    // 域名噪声记广告——它刮的是真作品。
    final hasCode =
        (outcome.identity.code ?? '').isNotEmpty ||
        (outcome.identity.cid ?? '').isNotEmpty;
    final isAd =
        panNameHasAdKeyword(name) ||
        (!hasCode &&
            (panNameHasAdBrandDomain(name) || panNameIsAdDomainFile(name))) ||
        panAutoAdExtensions.contains(fileExtension(name)) ||
        panMp4IsSmallOrShortAd(
          name: name,
          sizeBytes: sizeBytes,
          durationSeconds: durationSeconds,
        );
    final meta = outcome.meta;
    final result = isAd
        ? 'ad'
        : meta == null
        ? (outcome.chainErrored ? 'error' : 'unidentified')
        : (outcome.complete ? 'identified' : 'partial');
    var reason = outcome.reason;
    if (result == 'ad' && reason.isEmpty) {
      reason = '命中广告判定（关键词/品牌域名/裸域名/广告扩展名/小或短 mp4）';
    } else if (result == 'unidentified' && reason.isEmpty) {
      reason = outcome.fromCache
          ? '负缓存记录：此前刮削未识别（旧记录未带原因）'
          : _unidentifiedReason(
              identity: outcome.identity,
              visited: outcome.visitedSites,
              chainErrored: outcome.chainErrored,
              actressMissed: false,
              actressName: identity.actressName ?? identity.rawName,
            );
    } else if (result == 'error' && reason.isEmpty) {
      reason = '站点请求失败（网络或限流），后台会重试';
    }
    await _scrapeLog.record(
      providerId: _providerOf(itemKey),
      itemKey: itemKey,
      rawName: name,
      result: result,
      kind: outcome.identity.kind.name,
      code: meta?.code.isNotEmpty == true
          ? meta!.code
          : (outcome.identity.code ?? ''),
      title: meta?.title ?? '',
      actresses: meta?.actresses ?? const [],
      categoryId: outcome.categoryId,
      visitedSites: outcome.visitedSites,
      fromCache: outcome.fromCache,
      complete: outcome.complete,
      reason: reason,
    );
  }

  Future<PanScrapeOutcome> _scrapeInternal(
    PanScrapeIdentity identity, {
    required String itemKey,
    bool force = false,
    // 父文件夹是纯女优名时传该女优名（自动队列从文件夹名识别后
    // 传入）：链查不到时据此关联，不编造。
    String? parentActressName,
    String parentFolderName = '',
    // 原始文件的大小/时长（自动队列手里有原始文件时传入）：
    // 写缓存时随记录落盘，墙上 mp4 大小/时长广告口径用；
    // 没给时（多媒体页手动重刮手里没有原始文件）put 按旧值
    // 保留口径处理，不清掉。
    int sizeBytes = 0,
    int? durationSeconds,
    bool? isFolder,
  }) async {
    // 成人链总开关：关了就不刮成人型（不发请求、不写负
    // 缓存——开关重开后应能立即刮）。
    if (_isAdultKind(identity.kind) && !_adultAllowed) {
      return PanScrapeOutcome(
        identity: identity,
        meta: null,
        complete: false,
        categoryId: 'unidentified',
        fromCache: false,
        visitedSites: const [],
        reason: '成人（番号）链开关关闭，未刮削',
      );
    }

    if (!force) {
      final byItem = await cache.byItem(itemKey);
      final cached = byItem ?? await cache.byIdentity(identity.stableKey);
      if (cached != null) {
        // 正记录认住：刮到过就是刮到过，不看记录年龄——
        // 过期重刮的正当理由只有条目本身变了（队列指纹
        // 变→force 进来）或用户手动重刮（force），时间
        // 流逝本身不作废已刮成果。
        if (!cached.isNegative) {
          final meta = cached.meta!;
          final isFallback = meta.fieldSources['fallback'] == 'file';
          final staleFallback =
              isFallback &&
              _nowMs() - cached.atMs >=
                  settings.negativeCacheTtl.inMilliseconds;
          // 识别口径变了的旧正记录不认（12.92 日期番号旧记录
          // kind=coded、actresses=云下载）：厂商钥匙对不上或
          // 女优是系统夹名时重刮。
          final staleIdentity =
              (identity.studio != null &&
                  cached.identityKey != identity.stableKey) ||
              // 识别钥匙变了（旧记录按文件名判 film/兜底、这次
              // 靠父夹番号认出 code）：旧兜底正记录不认，重刮
              // 补真资料（未识别 511 定根）。
              (isFallback && cached.identityKey != identity.stableKey) ||
              meta.actresses.any(panIsSystemFolderName);
          // TG 套字段补刮（12.92）：12.91 及以前刮的番号型
          // 正记录没有发行商/类别/磁力字段（metaVersion 0），
          // 不认缓存、重刮一次补齐；新刮盖戳 1，刮不到也
          // 不反复重刮。兜底记录走 staleFallback 口径不叠加。
          final staleMetaFields =
              !isFallback &&
              meta.metaVersion < 1 &&
              (identity.kind == PanScrapeKind.coded ||
                  identity.kind == PanScrapeKind.uncensored ||
                  identity.kind == PanScrapeKind.fc2 ||
                  identity.kind == PanScrapeKind.cid);
          if (!staleFallback && !staleIdentity && !staleMetaFields) {
            // 同番号另一条目刮成的记录命中时，给本条目也落一
            // 条绑定记录：墙按条目键查、条目名又是乱码认不出
            // 番号时，不落绑定卡面就一直挂未识别。
            if (byItem == null || byItem.identityKey != identity.stableKey) {
              await cache.put(
                itemKey,
                identity.stableKey,
                meta,
                fileName: identity.rawName,
                sizeBytes: sizeBytes,
                durationSeconds: durationSeconds,
                isFolder: isFolder,
              );
            }
            return _outcome(identity, meta, fromCache: true, visited: const []);
          }
        } else if (cached.identityKey != identity.stableKey) {
          // 识别钥匙变了的旧负记录不认：它回答的是旧识别
          // （文件名乱码判 film 查不到），这次靠父夹番号/新
          // 识别认出 code，须真跑链——否则负缓存 6 小时把
          // 正片继续钉在未识别（未识别 511 定根）。日期番号
          // 裸日期旧负同此口径。
        } else {
          // 负记录只是「上次没刮到」：仍按负缓存时长到期
          // 重试，新片入库/站点恢复后能补上。
          final age = _nowMs() - cached.atMs;
          // 女优名文件夹（2026-12-11 报障：大橋未久等夹名在
          // 「未识别」里出不来）：film 钥匙的负记录回答的是
          // 「按片名查不到」，不能否决「是不是人名」——女优
          // 名匹配（演员库→JavDB）没跑过时不认这条负记录，
          // 放行到下面的女优分支重跑匹配；actress 钥匙的负
          // 记录才是「人名也查过、影视链也查过」的终局结论，
          // 照旧认住。film 钥匙的负记录主要来自女优分型落地
          // 前（2026-12-10 前）的刮削，那时裸人名全走 film。
          final filmNegativeVeto =
              identity.kind == PanScrapeKind.actress &&
              cached.identityKey.startsWith('film:');
          if (age < settings.negativeCacheTtl.inMilliseconds &&
              !filmNegativeVeto) {
            // 换库后负缓存复核（2026-12-11 追补令）：库换过时旧负
            // 不能否决本地，只重查本地——命中就覆盖旧负回正，
            // 仍查不到就认旧负、不走在线。
            final localMeta = await _recheckLocalAfterDbChange(
              identity,
              cached.atMs,
            );
            if (localMeta != null) {
              await cache.put(
                itemKey,
                identity.stableKey,
                localMeta,
                fileName: identity.rawName,
                isFolder: isFolder,
              );
              return _outcome(
                identity,
                localMeta,
                fromCache: false,
                visited: [
                  identity.kind == PanScrapeKind.actress
                      ? 'actress:${localMeta.sourceSite}'
                      : 'local',
                ],
              );
            }
            return _outcome(
              identity,
              null,
              fromCache: true,
              visited: const [],
              reason: cached.reason,
            );
          }
        }
      }
    }

    // 裸女优名（2026-12-10 报障修）：先跑女优名匹配（本地
    // 演员库→JavDB），命中直接落缓存归「女优作品」；没命中
    // 转 film 链按片名查——两边都落空才记负缓存、带原因。
    var effective = identity;
    var actressMissed = false;
    if (identity.kind == PanScrapeKind.actress) {
      final name = identity.actressName ?? identity.rawName;
      if (!force) {
        // actress 钥匙的负记录（2026-12-11 起落空记 actress
        // 钥匙，见下面 cache.put）：人名匹配与影视链都跑过、
        // 都落空，6h 内直接认负，不重复打演员库/JavDB。
        // film 钥匙的负记录不认——它只说明按片名查不到（见
        // 上面顶层注释），认它会把女优分型落地前已刮成 film
        // 负的夹名永远钉在未识别里。identityKey 须与钥匙本
        // 身一致（缓存索引残留会把别的钥匙的记录指过来）。
        final actressNeg = await cache.byIdentity(identity.stableKey);
        if (actressNeg != null &&
            actressNeg.isNegative &&
            actressNeg.identityKey == identity.stableKey &&
            _nowMs() - actressNeg.atMs <
                settings.negativeCacheTtl.inMilliseconds) {
          // 换库后复核（同上）：库换过时只重查本地，命中回正、
          // 仍查不到认旧负，不重打 JavDB。
          final localMeta = await _recheckLocalAfterDbChange(
            identity,
            actressNeg.atMs,
          );
          if (localMeta != null) {
            await cache.put(
              itemKey,
              identity.stableKey,
              localMeta,
              fileName: identity.rawName,
              isFolder: isFolder,
            );
            return _outcome(
              identity,
              localMeta,
              fromCache: false,
              visited: ['actress:${localMeta.sourceSite}'],
            );
          }
          return _outcome(
            identity,
            null,
            fromCache: true,
            visited: const [],
            reason: actressNeg.reason,
          );
        }
      }
      final matched = await _matchActress(name);
      if (matched != null) {
        final meta = _metaOfActressMatch(matched);
        await cache.put(
          itemKey,
          identity.stableKey,
          meta,
          fileName: identity.rawName,
          sizeBytes: sizeBytes,
          durationSeconds: durationSeconds,
          isFolder: isFolder,
        );
        return _outcome(
          identity,
          meta,
          fromCache: false,
          visited: ['actress:${matched.sourceSite}'],
        );
      }
      actressMissed = true;
      effective = PanScrapeIdentity(
        kind: PanScrapeKind.film,
        rawName: identity.rawName,
        parsed: identity.parsed,
      );
    }

    final chain = settings.chainFor(effective.chainKey);
    final bySite = <String, PanScrapedMeta>{};
    final visited = <String>[];
    var chainErrored = false;
    PanScrapedMeta? merged;
    final chainStartMs = _nowMs();
    // 已完整但缺 TG 套字段时只续走 JavDB 一站（见下），
    // 中间站不再陪跑。
    var onlyJavdbAhead = false;
    for (var chainIndex = 0; chainIndex < chain.length; chainIndex++) {
      final siteId = chain[chainIndex];
      if (onlyJavdbAhead && siteId != 'javdb') continue;
      if (_nowMs() - chainStartMs >= chainTimeout.inMilliseconds) {
        // 链总时限到：有部分结果就带它收尾；还没有结果
        // 按链出错处理（队列退避重试），不记负缓存终局。
        if (merged == null) chainErrored = true;
        break;
      }
      final adapter = adapters[siteId];
      if (adapter == null) continue;
      // B 层登记站只有规格无真取数（12.92）：逐个走只占站锁
      // 与限速间隔、全链 139 站耗时主因——直接跳过，不记
      // visited、不占锁。真取数站全走完仍查不到即终局。
      if (adapter is PanSpecOnlyAdapter) continue;
      visited.add(siteId);
      final fetched = await _fetchWithRateLimit(adapter, effective);
      if (fetched.errored) chainErrored = true;
      final meta = fetched.meta;
      if (meta != null && !meta.isEmpty) {
        bySite[siteId] = meta;
        merged = PanScrapeMerger.merge(bySite, settings);
        if (_isComplete(merged)) {
          // TG 套字段（12.92）：番号型本地命中标题+封面就
          // 断链的话，发行商/类别/磁力永远刮不到（只有
          // JavDB 给）。这两类字段还空且 JavDB 还在链后
          // 面时不断链，走到 JavDB 再断；JavDB 没启用/
          // 已走过照旧断，不全链陪跑。
          // 数据库参照命中即停（2027-01-02 用户令：库里有
          // 参照就从库里刮）：本地完整命中不再去 JavDB 补
          // 发行商/磁力，外部只在库里没有时才走。
          final wantTgFields =
              !bySite.containsKey('local') &&
              (effective.kind == PanScrapeKind.coded ||
                  effective.kind == PanScrapeKind.uncensored ||
                  effective.kind == PanScrapeKind.fc2 ||
                  effective.kind == PanScrapeKind.cid) &&
              merged.publisher.isEmpty &&
              merged.tags.isEmpty &&
              !visited.contains('javdb') &&
              chain.skip(chainIndex + 1).contains('javdb');
          // 先 provisional 落缓存再续补（头像/TG 字段）：
          // 墙面节流重组能立刻读到这件成果，不等整链+头像
          // 补完；终局 cache.put 会以更全的版本覆盖。
          await cache.put(
            itemKey,
            effective.stableKey,
            merged,
            fileName: identity.rawName,
            sizeBytes: sizeBytes,
            durationSeconds: durationSeconds,
            isFolder: isFolder,
          );
          if (!wantTgFields) break;
          // JavDB 已试过（visited 含）且已完整走上面 break；
          // 还没试时只续走 JavDB，DMM/JavBus 等中间站跳过。
          onlyJavdbAhead = true;
        }
      }
    }
    merged ??= bySite.isEmpty ? null : PanScrapeMerger.merge(bySite, settings);
    if (merged != null && merged.isEmpty) merged = null;

    // 父文件夹是纯女优名（2026-12-11 报障）：文件夹名是用户
    // 自己分的归属，不是编的数据——链查不到 / 查到了没女优
    // 时按文件夹归属关联，不让它掉进「未识别」。
    var parentName = (parentActressName ?? '').trim();
    // 系统/分类夹名不许当女优（12.92：云下载当女优）。
    if (panIsSystemFolderName(parentName)) parentName = '';
    if (parentName.isNotEmpty) {
      if (merged == null) {
        merged = PanScrapedMeta(
          title: effective.rawName,
          actresses: [parentName],
          sourceSite: 'folder',
          fieldSources: const {'title': 'file', 'actresses': 'folder'},
        );
      } else if (merged.actresses.isEmpty) {
        merged = merged.copyWith(
          actresses: [parentName],
          fieldSources: {...merged.fieldSources, 'actresses': 'folder'},
        );
      }
    }

    // 文件名兜底进墙（12.92）：链全落空但条目本身可归类时，
    // 用文件名当标题、按分型/文件名特征归类，partial 正常进
    // 墙可点播，不永久挂未识别。fieldSources 标记 fallback，
    // 负缓存周期后可重刮补真资料（见缓存读口径）。
    if (merged == null && !chainErrored) {
      merged = _fallbackMeta(
        effective,
        parentFolderName: parentFolderName,
        actressMissed: actressMissed,
        originalIdentity: identity,
        sizeBytes: sizeBytes,
        durationSeconds: durationSeconds,
      );
    } else if (merged != null &&
        panClassify(effective, merged) == 'unidentified') {
      final category = panFallbackCategory(
        rawName: effective.rawName,
        parentFolderName: parentFolderName,
      );
      if (category != null) {
        merged = _withFallbackCategory(merged, category);
      }
    }

    // 头像补缺：合并后仍缺头像的女优名，按 gFriends 等
    // 头像源补（注入了 filler 才做；补不到留空不编造）。
    if (merged != null &&
        _avatarFiller != null &&
        merged.actresses.isNotEmpty) {
      final avatars = Map<String, String>.from(merged.actressAvatars);
      var changed = false;
      // 缺头像的女优名并行补（2026-12-15 多线程批：旧口径
      // 逐个 await 串行，几个女优就多等几轮网络）。
      await Future.wait([
        for (final name in merged.actresses)
          if (!avatars.containsKey(name))
            () async {
              try {
                final url = await _avatarFiller(name);
                if (url.isNotEmpty) {
                  avatars[name] = url;
                  changed = true;
                }
              } catch (_) {}
            }(),
      ]);
      if (changed) {
        merged = merged.copyWith(actressAvatars: avatars);
      }
    }

    // 正负结果都带上原始文件名：海报墙点卡直达靠它种条目。
    // 负记录带原因：认不出的不再只丢进未识别（2026-12-10）。
    final reason = merged == null
        ? _unidentifiedReason(
            identity: effective,
            visited: visited,
            chainErrored: chainErrored,
            actressMissed: actressMissed,
            actressName: identity.actressName ?? identity.rawName,
          )
        : '';
    // 落空记 actress 钥匙（2026-12-11）：女优名匹配与影视链
    // 都落空的终局结论，记在女优名自己的钥匙下——下次同名
    // 条目（换个夹/换个盘）直接认负，不重复打匹配；若记 film
    // 钥匙，女优分支认不到自己的负记录、还会把这条 film 负
    // 当成「按片名查不到」放行重跑，负缓存对女优名失效。
    // 只改落空（merged == null）时；影视链刮到的正记录仍
    // 按 film 钥匙记，墙按钥匙重建的分型才不会串。
    await cache.put(
      itemKey,
      actressMissed && merged == null
          ? identity.stableKey
          : effective.stableKey,
      merged,
      fileName: identity.rawName,
      reason: reason,
      sizeBytes: sizeBytes,
      durationSeconds: durationSeconds,
      isFolder: isFolder,
    );
    return _outcome(
      effective,
      merged,
      fromCache: false,
      visited: visited,
      chainErrored: chainErrored,
      reason: reason,
    );
  }

  PanScrapedMeta _withFallbackCategory(PanScrapedMeta meta, String category) =>
      meta.copyWith(
        fieldSources: {...meta.fieldSources, 'fallbackCategory': category},
      );

  /// 链落空的文件名兜底（见调用处注释）。非视频文件、广告
  /// 形、真判不出类别的回 null 留未识别。
  PanScrapedMeta? _fallbackMeta(
    PanScrapeIdentity effective, {
    required String parentFolderName,
    required bool actressMissed,
    required PanScrapeIdentity originalIdentity,
    int sizeBytes = 0,
    int? durationSeconds,
  }) {
    final name = effective.rawName.trim();
    if (name.isEmpty || panIsSystemFolderName(name)) return null;
    final ext = fileExtension(name);
    if (panIsKnownNonVideoFile(name)) return null;
    final hasCode =
        (effective.code ?? '').isNotEmpty || (effective.cid ?? '').isNotEmpty;
    if (panNameHasAdKeyword(name) ||
        (!hasCode &&
            (panNameHasAdBrandDomain(name) || panNameIsAdDomainFile(name))) ||
        panMp4IsSmallOrShortAd(
          name: name,
          sizeBytes: sizeBytes,
          durationSeconds: durationSeconds,
        )) {
      return null;
    }
    final title = ext.isEmpty
        ? name
        : name.substring(0, name.length - ext.length - 1);
    if (title.trim().length < 2) return null;
    String? category;
    var actresses = const <String>[];
    switch (effective.kind) {
      case PanScrapeKind.coded:
        category = 'coded';
      case PanScrapeKind.uncensored:
        category = 'uncensored';
      case PanScrapeKind.fc2:
        category = 'fc2';
      case PanScrapeKind.cid:
        category = 'amateur';
      case PanScrapeKind.domestic:
        category = 'domestic_adult';
      case PanScrapeKind.actress:
        category = 'actress';
      case PanScrapeKind.film:
        if (actressMissed) {
          final person = originalIdentity.actressName ?? name;
          // 欧美演员名（Parker Ambrose 类）归欧美；日文/中文
          // 人名库里查不到不编造女优，留未识别（旧口径）。
          if (RegExp(r'^[A-Za-z ]+$').hasMatch(person)) {
            actresses = [person];
            category = 'western';
          }
        } else {
          category = panFallbackCategory(
            rawName: name,
            parentFolderName: parentFolderName,
          );
          // 视频文件且标题像真片名（非乱码串）时归电影进墙；
          // 无扩展名裸串（BTRGFJF 类）判不出留未识别。
          if (category == null &&
              ext.isNotEmpty &&
              title.trim().length >= 4 &&
              RegExp(
                r'[A-Za-z\u4E00-\u9FFF\u3040-\u30FF]{4}',
              ).hasMatch(title)) {
            category = 'movie';
          }
        }
    }
    if (category == null) return null;
    return PanScrapedMeta(
      title: title,
      actresses: actresses,
      maker: panStudioLabels[effective.studio] ?? '',
      code: effective.code ?? effective.cid ?? '',
      sourceSite: 'file',
      fieldSources: {
        'title': 'file',
        'fallback': 'file',
        'fallbackCategory': category,
        if (actresses.isNotEmpty) 'actresses': 'file',
      },
    );
  }

  /// 女优名匹配（本地库→JavDB）：抛错一律按没匹配上处理，
  /// 调用方继续走影视链，不让匹配失败炸掉整次刮削。
  Future<PanActressMatch?> _matchActress(String name) async {
    try {
      return await _matcher.match(name);
    } catch (_) {
      return null;
    }
  }

  /// 没刮到的原因（写进负缓存记录，墙上未识别卡面直接给
  /// 原因）：先分「请求失败还是查不到」，再分「人名还是
  /// 片名」——查不到与请求失败、演员库与影视库各讲清楚。
  String _unidentifiedReason({
    required PanScrapeIdentity identity,
    required List<String> visited,
    required bool chainErrored,
    required bool actressMissed,
    String actressName = '',
  }) {
    if (chainErrored) {
      return '站点请求失败（网络或限流），不是查不到——后台会自动重试';
    }
    if (actressMissed) {
      if (visited.isNotEmpty) {
        return '「$actressName」在演员库查不到，JavDB 也没搜到同名女优；按片名查影视库也没结果';
      }
      return '「$actressName」在演员库查不到，JavDB 也没搜到同名女优；影视链没配站，没法按片名查';
    }
    if (visited.isNotEmpty) {
      final parsed = identity.parsed;
      final title = parsed != null && parsed.seriesTitle.isNotEmpty
          ? parsed.seriesTitle
          : identity.rawName;
      return '片名在影视库查不到：$title';
    }
    return '没有可用的刮削链（对应站点全关或未配）';
  }

  /// 女优名匹配（只问本地库，换库后负缓存复核用）：抛错
  /// 按没匹配上处理，不问 JavDB、不走在线。
  Future<PanActressMatch?> _matchActressLocal(String name) async {
    try {
      return await _matcher.matchLocal(name);
    } catch (_) {
      return null;
    }
  }

  /// 女优匹配结果 → 刮削元数据（女优分支与换库复核共用）：
  /// 标题与 actresses 用库里规范名，卡面图头像优先。
  PanScrapedMeta _metaOfActressMatch(PanActressMatch matched) => PanScrapedMeta(
    title: matched.canonicalName,
    cover: matched.cover,
    poster: matched.displayCover,
    actresses: [matched.canonicalName],
    actressAvatars: matched.avatar.isNotEmpty
        ? {matched.canonicalName: matched.avatar}
        : const {},
    sourceSite: matched.sourceSite,
    fieldSources: {
      'title': matched.sourceSite,
      'cover': matched.sourceSite,
      'actresses': matched.sourceSite,
    },
  );

  /// 换库后负缓存复核（2026-12-11 追补令：刮削侧读导入库、
  /// 本地优先）：负记录只说明「写记录时本地＋在线都没查到」。
  /// 导入换库后本地数据变了，旧负不能再否决本地——库文件
  /// mtime 比记录写下时间新（＝换过库）时，只重查本地：
  /// - 女优名走匹配器本地路（演员库），带番号的走 local
  ///   适配器（演员库 entriesForCodes）；
  /// - 本地命中回元数据（调用方覆盖旧负回正）；本地仍查不
  ///   到回 null（调用方认旧负，不走在线——在线侧写记录时
  ///   已查过，6h 内不重复打）。
  /// 没本地源（普通影视／国产标题型：本地库是番号／人名
  /// 键的，查不了）或库没换过，直接回 null。
  Future<PanScrapedMeta?> _recheckLocalAfterDbChange(
    PanScrapeIdentity identity,
    int atMs,
  ) async {
    // 标题型（国产/影视）也有本地参照路（标题全等），换库
    // 后同样只重查本地、不认旧负。
    final hasLocalSource =
        identity.kind == PanScrapeKind.actress ||
        (identity.code != null && identity.code!.isNotEmpty) ||
        identity.kind == PanScrapeKind.domestic ||
        identity.kind == PanScrapeKind.film;
    if (!hasLocalSource) return null;
    bool changed;
    try {
      changed = await _localDbChangedSince(atMs);
    } catch (_) {
      changed = false;
    }
    if (!changed) return null;
    if (identity.kind == PanScrapeKind.actress) {
      final name = identity.actressName ?? identity.rawName;
      final matched = await _matchActressLocal(name);
      if (matched == null) return null;
      return _metaOfActressMatch(matched);
    }
    final localAdapter = adapters['local'];
    if (localAdapter == null) return null;
    final fetched = await _fetchWithRateLimit(localAdapter, identity);
    final meta = fetched.meta;
    if (meta == null || meta.isEmpty) return null;
    return meta;
  }

  bool _isComplete(PanScrapedMeta meta) =>
      settings.successNeedsCoverAndTitle ? meta.isComplete : !meta.isEmpty;

  PanScrapeOutcome _outcome(
    PanScrapeIdentity identity,
    PanScrapedMeta? meta, {
    required bool fromCache,
    required List<String> visited,
    bool chainErrored = false,
    String reason = '',
  }) {
    return PanScrapeOutcome(
      identity: identity,
      meta: meta,
      complete: meta != null && _isComplete(meta),
      categoryId: panClassify(identity, meta),
      fromCache: fromCache,
      visitedSites: visited,
      chainErrored: chainErrored,
      reason: reason,
    );
  }

  /// 单站取数：占在途名额＋预订起始槽位＋并行取数＋重试
  /// 退避。返回 (meta, errored)：errored 表示本站是抛错重
  /// 试用尽（与「查不到」回 null 区分，见
  /// [PanScrapeOutcome.chainErrored]）。
  ///
  /// 2026-12-15 多线程刮削批：旧口径站锁罩住整段取数＋重
  /// 试（重试连最小间隔都不等、立即连打），多工人打同一
  /// 站实际 1 路。新口径每试一次重新占名额＋订槽位，退避
  /// 期间释放名额让别的条目先跑；普通抛错退避＝max(站间
  /// 隔, 500ms) 逐次翻倍封顶 8 秒，撞限流退避 5 秒起翻倍
  /// 封顶 30 秒且整站槽位后推——撞墙不丢任务（重试额度内
  /// 继续、额度外回 errored 由队列退避重喂）。
  Future<({PanScrapedMeta? meta, bool errored})> _fetchWithRateLimit(
    PanScrapeAdapter adapter,
    PanScrapeIdentity identity,
  ) async {
    final siteId = adapter.id;
    final rate = settings.rateFor(siteId);
    final ctx = PanScrapeContext(
      identity: identity,
      settings: settings,
      deps: deps,
    );
    var attempts = 0;
    while (true) {
      attempts++;
      final held = await _acquireSite(siteId);
      PanScrapedMeta? result;
      Object? error;
      try {
        await _awaitSiteSlot(siteId);
        result = await adapter.fetch(ctx);
      } catch (e) {
        error = e;
      } finally {
        if (held) _releaseSite(siteId);
      }
      if (error == null) return (meta: result, errored: false);
      if (attempts > rate.maxRetries) {
        return (meta: null, errored: true);
      }
      final rateLimited = panScrapeIsRateLimitError(error);
      final baseMs = rateLimited
          ? 5000
          : (rate.minInterval.inMilliseconds > 500
                ? rate.minInterval.inMilliseconds
                : 500);
      var backoffMs = baseMs * (1 << (attempts - 1));
      final capMs = rateLimited ? 30000 : 8000;
      if (backoffMs > capMs) backoffMs = capMs;
      if (rateLimited) {
        _penalizeSite(siteId, Duration(milliseconds: backoffMs));
      }
      await _sleeper(Duration(milliseconds: backoffMs));
    }
  }
}
