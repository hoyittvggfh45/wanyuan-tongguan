/// 网盘刮削后台自动队列（2026-11-29 用户令）：进程级单例，
/// 脱离多媒体页的 Widget 生命周期——登录后/目录刷新发现新
/// 文件就自动在后台刮（识别＋补封面/演员落同一份刮削缓存，
/// 页面打开即命中）；发现自己翻页翻到底＋子夹递归；失败静
/// 默退避重试、不挡界面；终局未识别与番号夹内类型直判的
/// 文件走队列尾部低优先广告处置（见 pan_scrape_ad_disposal）。
///
/// 分工（与清点报告四层拆分对齐）：
/// - 信号：登录集合差分（起轮/清队）＋引擎目录刷新 diff 钩
///   子（[offerRefreshedFiles]）＋发现轮自己的翻页列取；
/// - 指纹：条目指纹＝网盘|文件id|文件名|大小|修改时间，刮
///   完落「已办指纹账」，同指纹永不重刮、改名/换内容（指
///   纹变）强制重刮；
/// - 队列：待刮队列落盘、进程被杀后 [restore] 续跑；执行
///   直接复用 [PanScrapeService]（与多媒体页共用同一份缓存
///   实例 [sharedCacheFor]，限速账在服务内）；
/// - 处置：刮削主队列全空才开工、一次一件串行，真移走
///   [PanDriveMoveExecutor] 同路（引擎建「广告·未识别」夹
///   再移），移不动转虚拟集中，账本防重复处置。
///
/// 五家（115/夸克/百度/阿里/移动139）共用这一条管线，队
/// 列层无任何按家分叉——差异全在 provider 的 listFolder/
/// moveFile 里，队列只认 [CloudDriveFile]。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/fair_memory.dart';
import '../services/listening_session.dart';
import '../tmdb/tmdb_config.dart';
import 'cloud_drive_engine.dart';
import 'cloud_drive_factory.dart';
import 'cloud_drive_types.dart';
import 'pan_scrape_adapter.dart';
import 'pan_scrape_ad_disposal.dart';
import 'pan_scrape_adapters_impl.dart';
import 'pan_scrape_cache.dart';
import 'pan_scrape_identify.dart';
import 'pan_scrape_foreground.dart';
import 'pan_scrape_move_executor.dart';
import 'pan_scrape_organize.dart';
import 'pan_scrape_service.dart';
import 'pan_scrape_settings.dart';
import 'pan_scrape_tg_notify.dart';

/// 条目键：与多媒体页 _PanEntry.key 同形（providerId|<网盘>:<文件id>），
/// 刮削缓存双索引才对得上。
String panAutoItemKey(String providerId, String fileId) =>
    '$providerId|${CloudDriveEngine.dramaId(providerId, fileId)}';

/// 条目指纹：身份（网盘+文件id）＋内容指纹（名/大小/修改
/// 时间）。改名不换 id 但刮削钥匙就是文件名，必须进指纹。
String panAutoFingerprint(String providerId, CloudDriveFile file) =>
    '$providerId|${file.id}|${file.name}|${file.sizeBytes}|${file.modifiedMs}';

/// 文件夹里有没有可播正片（2026-12-15 用户令：没有视频
/// 一个文件夹名就刮太草率）。确定性广告/小短 mp4/疑似广告
/// 都不算正片；只有图片、字幕、广告片的文件夹不刮成作品。
///
/// 祖先夹带番号时（2026-12-15 未识别 511 定根）：正片名常
/// 是站点域名＋乱码尾巴，品牌域名/裸域名/疑似评分会把真
/// 正片一并判广告，番号夹因此被判「没正片」整夹不刮。番
/// 号归属已明确时只认硬信号（广告关键词/小短 mp4），域名
/// 噪声不再否决正片。
bool panFolderHasPlayableVideo(
  List<CloudDriveFile> files, {
  String folderName = '',
  String folderPath = '',
}) {
  final hasCodeAncestor =
      panAncestorCodeIdentity(folderName, folderPath) != null;
  // 与文件夹详情/目录列表共用同一可播判定（panIsPlayableVideoFile）：
  // 闸认的正片详情必须也列得出来，不许刮好点开零集。
  return files.any(
    (file) => panIsPlayableVideoFile(file, codeAncestor: hasCodeAncestor),
  );
}

/// 识别代际戳（2026-12-11 女优名文件夹仍未识别批）：
/// 队列的已办指纹账（_doneFp）只认「指纹没变」，不认「识别逻辑变了」——
/// 识别／分型／匹配逻辑改了之后，旧账里已被判过的文件夹永远不再入队，
/// 服务层的重判根本跑不到，墙上就一直挂着旧的未识别。代际变了，旧已办
/// 账整批失效、下一轮重喂一次（刮削缓存本身不动：正记录走缓存不打站；
/// 负记录按现行逻辑重判）。识别／分型／匹配逻辑再改时把这个数 +1。
/// 代际：0 = 12.79 及以前（没写过代际戳的旧账）；1 = 刮削识别代际。
// 代际 2（12.92）：日期番号厂商识别＋文件名兜底归类＋非视频
// 不入队，旧已办账整批重喂一次。
// 代际 3（2026-12-15）：父/祖父夹番号透传给夹内乱码名正片＋
// 番号夹内域名噪声不再判广告跳过＋嵌套子夹正片向上确认父
// 夹。旧已办账里被广告筛跳过/判未识别的正片整批重喂一次。
const int kPanScrapeRecognitionEpoch = 3;

/// 限流判定（2026-11-30 镜像批件①，火蚁定版口径）：错误
/// 文案含「太频繁」/「429」/「rate limit」/「too many
/// requests」（大小写不敏感）即认限流。撞限流退避等待后
/// 自动续跑、不停死（12.117 用户令：刮削开着后台保活不
/// 自动停）；页面（文件夹视图友好文案）
/// 共用这一份，不许各写一份漂移。
bool isScrapeRateLimitError(Object error) => panScrapeIsRateLimitError(error);

/// 发现轮内部信号：列表请求撞限流——不走普通重试额度，
/// 由 _discover 接住后记退避截止，定时器到点自动续跑。
class _ScrapeRateLimited implements Exception {
  const _ScrapeRateLimited();
}

/// 番号夹内按类型直判广告的扩展名（用户原话点名四样）：
/// 广告类扩展名表在 cloud_drive_types.dart 的
/// [panAutoAdExtensions]（自动队列、多媒体页、刮削墙三处
/// 共用唯一来源，此处不再另立表）。

/// 目录列取（注入点）：按页取一家网盘一个文件夹的原始文件页。
typedef PanDriveFolderLister =
    Future<({List<CloudDriveFile> files, bool hasMore})> Function(
      String providerId,
      String folderId,
      int page,
    );

/// 广告真移（注入点）：把文件移进同盘根「广告·未识别」夹，
/// 成功回 true；移不动（分享/接口拒绝等）回 false 转虚拟。
typedef PanAdMover =
    Future<bool> Function({required String providerId, required String fileId});

/// 广告回退（注入点）：把文件移回原文件夹 id。
typedef PanAdRestorer =
    Future<bool> Function({
      required String providerId,
      required String fileId,
      required String targetFolderId,
    });

/// 一条待刮任务（落盘续跑的单位）。
class PanAutoJob {
  PanAutoJob({
    required this.providerId,
    required this.fileId,
    required this.name,
    required this.folderId,
    required this.fingerprint,
    required this.isFolder,
    this.folderName = '',
    this.folderPath = '',
    this.attempts = 0,
    this.errorStreak = 0,
    this.waitStreak = 0,
    this.nextAtMs = 0,
    this.forceFirst = false,
    this.ranChain = false,
    // 原始文件的大小/时长（入队时从原始文件带入）：跑任务时
    // 传给服务层写缓存，墙上 mp4 大小/时长广告口径用；
    // 0/null = 入队时未知（老存档任务），不按大小/时长拦。
    this.sizeBytes = 0,
    this.durationSeconds,
  });

  final String providerId;
  final String fileId;
  String name;
  String folderId;

  /// 所在夹的名与全路径（发现时带入；整理规划判「已在
  /// 现成女优专辑内」靠夹名、记录位置同步靠路径）。老存
  /// 档缺省空——规划按普通夹处理，安全侧。
  String folderName;
  String folderPath;
  String fingerprint;
  final bool isFolder;

  /// 链真跑过且没刮到的次数（终局判定只认这个数）。
  int attempts;

  /// 原始文件大小（字节），0 = 未知。
  int sizeBytes;

  /// 原始文件时长（秒），null = 未知。
  int? durationSeconds;

  /// 链抛错的连续次数（抛错不算走完，只退避、不判终局）。
  int errorStreak;

  /// 被负缓存顶住（链没真跑）的连续次数。
  int waitStreak;

  /// 下次可跑时间（退避）。
  int nextAtMs;

  /// 指纹变（改名/换内容）时首跑强制绕缓存。
  bool forceFirst;

  /// 本任务历史上链是否真跑过（终局处置的附加凭据）。
  bool ranChain;

  String get itemKey => panAutoItemKey(providerId, fileId);

  Map<String, dynamic> toJson() => {
    'p': providerId,
    'f': fileId,
    'n': name,
    'dir': folderId,
    if (folderName.isNotEmpty) 'dn': folderName,
    if (folderPath.isNotEmpty) 'dp': folderPath,
    'fp': fingerprint,
    if (isFolder) 'fo': 1,
    'a': attempts,
    'e': errorStreak,
    'w': waitStreak,
    'next': nextAtMs,
    if (forceFirst) 'ff': 1,
    if (ranChain) 'rc': 1,
    if (sizeBytes > 0) 'sz': sizeBytes,
    if (durationSeconds != null) 'dur': durationSeconds,
  };

  factory PanAutoJob.fromJson(Map<String, dynamic> json) {
    return PanAutoJob(
      providerId: json['p']?.toString() ?? '',
      fileId: json['f']?.toString() ?? '',
      name: json['n']?.toString() ?? '',
      folderId: json['dir']?.toString() ?? '',
      folderName: json['dn']?.toString() ?? '',
      folderPath: json['dp']?.toString() ?? '',
      fingerprint: json['fp']?.toString() ?? '',
      isFolder: json['fo'] == 1,
      attempts: (json['a'] as num?)?.toInt() ?? 0,
      errorStreak: (json['e'] as num?)?.toInt() ?? 0,
      waitStreak: (json['w'] as num?)?.toInt() ?? 0,
      nextAtMs: (json['next'] as num?)?.toInt() ?? 0,
      forceFirst: json['ff'] == 1,
      ranChain: json['rc'] == 1,
      sizeBytes: (json['sz'] as num?)?.toInt() ?? 0,
      durationSeconds: (json['dur'] as num?)?.toInt(),
    );
  }
}

/// 一条待处置任务（广告移走）：挂刮削队列尾部、低优先。
class PanAutoDisposalJob {
  const PanAutoDisposalJob({
    required this.providerId,
    required this.fileId,
    required this.name,
    required this.fromFolderId,
    required this.reason,
  });

  final String providerId;
  final String fileId;
  final String name;
  final String fromFolderId;

  /// 'unidentified' / 'type'（见 pan_scrape_ad_disposal）。
  final String reason;

  String get itemKey => panAutoItemKey(providerId, fileId);

  Map<String, dynamic> toJson() => {
    'p': providerId,
    'f': fileId,
    'n': name,
    'from': fromFolderId,
    'r': reason,
  };

  factory PanAutoDisposalJob.fromJson(Map<String, dynamic> json) {
    return PanAutoDisposalJob(
      providerId: json['p']?.toString() ?? '',
      fileId: json['f']?.toString() ?? '',
      name: json['n']?.toString() ?? '',
      fromFolderId: json['from']?.toString() ?? '',
      reason: json['r']?.toString() ?? 'unidentified',
    );
  }
}

/// 一条待整理任务（刮成后归入媒体库）：挂刮削＋处置之
/// 后、低优先。规划所需的元数据在入队时从刮削结果带入
/// （番号/标题/女优名单），执行时再按当时位置复算规划。
class PanAutoOrganizeJob {
  const PanAutoOrganizeJob({
    required this.providerId,
    required this.fileId,
    required this.name,
    required this.fromFolderId,
    required this.fromFolderName,
    required this.fromFolderPath,
    required this.code,
    required this.title,
    required this.actresses,
  });

  final String providerId;
  final String fileId;
  final String name;
  final String fromFolderId;
  final String fromFolderName;
  final String fromFolderPath;

  /// 刮削元数据（规划输入）：番号、标题、女优名单（有序，
  /// 第一位＝主女优）。
  final String code;
  final String title;
  final List<String> actresses;

  String get itemKey => panAutoItemKey(providerId, fileId);

  Map<String, dynamic> toJson() => {
    'p': providerId,
    'f': fileId,
    'n': name,
    'from': fromFolderId,
    'dn': fromFolderName,
    'dp': fromFolderPath,
    'code': code,
    't': title,
    'act': actresses,
  };

  factory PanAutoOrganizeJob.fromJson(Map<String, dynamic> json) {
    return PanAutoOrganizeJob(
      providerId: json['p']?.toString() ?? '',
      fileId: json['f']?.toString() ?? '',
      name: json['n']?.toString() ?? '',
      fromFolderId: json['from']?.toString() ?? '',
      fromFolderName: json['dn']?.toString() ?? '',
      fromFolderPath: json['dp']?.toString() ?? '',
      code: json['code']?.toString() ?? '',
      title: json['t']?.toString() ?? '',
      actresses: [
        if (json['act'] is List)
          for (final e in json['act'] as List)
            if (e != null && e.toString().isNotEmpty) e.toString(),
      ],
    );
  }
}

/// 队列持久状态存取（待刮＋待处置＋待整理＋已办指纹账＋识别代际戳）。
abstract class PanAutoQueueStore {
  Future<
    ({
      List<PanAutoJob> pending,
      List<PanAutoDisposalJob> disposals,
      List<PanAutoOrganizeJob> organizes,
      Map<String, String> done,
      // 识别代际（见 [kPanScrapeRecognitionEpoch]）：没写过代际戳
      // 的旧账读作 0，restore 时按代际决定已办账要不要。
      int epoch,
    })
  >
  load();
  Future<void> save({
    required List<PanAutoJob> pending,
    required List<PanAutoDisposalJob> disposals,
    required List<PanAutoOrganizeJob> organizes,
    required Map<String, String> done,
  });
}

/// SharedPreferences 实现：单键 JSON。
class PanAutoQueuePrefsStore implements PanAutoQueueStore {
  PanAutoQueuePrefsStore({Future<SharedPreferences> Function()? prefsProvider})
    : _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  static const String storageKey = 'fanren_pan_scrape_auto_queue_v1';

  /// 已办指纹账上限（超出丢最旧）：指纹账只是增量跳过的凭
  /// 据，丢了最旧的至多让老文件被重刮一遍，不伤正确性。
  static const int doneCap = 4000;

  final Future<SharedPreferences> Function() _prefsProvider;

  @override
  Future<
    ({
      List<PanAutoJob> pending,
      List<PanAutoDisposalJob> disposals,
      List<PanAutoOrganizeJob> organizes,
      Map<String, String> done,
      int epoch,
    })
  >
  load() async {
    try {
      final prefs = await _prefsProvider();
      final raw = prefs.getString(storageKey);
      if (raw == null || raw.isEmpty) {
        return (
          pending: <PanAutoJob>[],
          disposals: <PanAutoDisposalJob>[],
          organizes: <PanAutoOrganizeJob>[],
          done: <String, String>{},
          epoch: 0,
        );
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return (
          pending: <PanAutoJob>[],
          disposals: <PanAutoDisposalJob>[],
          organizes: <PanAutoOrganizeJob>[],
          done: <String, String>{},
          epoch: 0,
        );
      }
      return (
        pending: [
          for (final row in decoded['pending'] as List? ?? const [])
            if (row is Map<String, dynamic>) PanAutoJob.fromJson(row),
        ],
        disposals: [
          for (final row in decoded['disposals'] as List? ?? const [])
            if (row is Map<String, dynamic>) PanAutoDisposalJob.fromJson(row),
        ],
        // 老存档没有 organizes 键 → 空（整理是新功能，无旧账）。
        organizes: [
          for (final row in decoded['organizes'] as List? ?? const [])
            if (row is Map<String, dynamic>) PanAutoOrganizeJob.fromJson(row),
        ],
        done: {
          for (final entry in (decoded['done'] as Map? ?? const {}).entries)
            entry.key.toString(): entry.value.toString(),
        },
        // 没写过代际戳的旧账读作 0（见 kPanScrapeRecognitionEpoch）。
        epoch: decoded['epoch'] is int ? decoded['epoch'] as int : 0,
      );
    } catch (_) {
      return (
        pending: <PanAutoJob>[],
        disposals: <PanAutoDisposalJob>[],
        organizes: <PanAutoOrganizeJob>[],
        done: <String, String>{},
        epoch: 0,
      );
    }
  }

  @override
  Future<void> save({
    required List<PanAutoJob> pending,
    required List<PanAutoDisposalJob> disposals,
    required List<PanAutoOrganizeJob> organizes,
    required Map<String, String> done,
  }) async {
    try {
      var doneTrimmed = done;
      if (done.length > doneCap) {
        final keys = done.keys.toList();
        doneTrimmed = {
          for (final key in keys.sublist(keys.length - doneCap))
            key: done[key]!,
        };
      }
      final prefs = await _prefsProvider();
      await prefs.setString(
        storageKey,
        jsonEncode({
          'pending': [for (final job in pending) job.toJson()],
          'disposals': [for (final job in disposals) job.toJson()],
          'organizes': [for (final job in organizes) job.toJson()],
          'done': doneTrimmed,
          // 识别代际戳（见 kPanScrapeRecognitionEpoch）：每次落盘都
          // 写当前代际，旧账下次读回时按代际决定已办账要不要。
          'epoch': kPanScrapeRecognitionEpoch,
        }),
      );
    } catch (_) {
      // 落盘失败不挡队列（内存状态继续跑，下次变更再试）。
    }
  }
}

/// 内存实现（测试用）。
class PanAutoQueueMemoryStore implements PanAutoQueueStore {
  List<PanAutoJob> savedPending = [];
  List<PanAutoDisposalJob> savedDisposals = [];
  List<PanAutoOrganizeJob> savedOrganizes = [];
  Map<String, String> savedDone = {};
  // 预置的识别代际：默认当前代际（现行测试预置的已办账按当前
  // 代际算）；要模拟 12.79 及以前的旧账时显式置 0。
  int savedEpoch = kPanScrapeRecognitionEpoch;

  @override
  Future<
    ({
      List<PanAutoJob> pending,
      List<PanAutoDisposalJob> disposals,
      List<PanAutoOrganizeJob> organizes,
      Map<String, String> done,
      int epoch,
    })
  >
  load() async => (
    pending: [...savedPending],
    disposals: [...savedDisposals],
    organizes: [...savedOrganizes],
    done: {...savedDone},
    epoch: savedEpoch,
  );

  @override
  Future<void> save({
    required List<PanAutoJob> pending,
    required List<PanAutoDisposalJob> disposals,
    required List<PanAutoOrganizeJob> organizes,
    required Map<String, String> done,
  }) async {
    savedPending = [...pending];
    savedDisposals = [...disposals];
    savedOrganizes = [...organizes];
    savedDone = {...done};
    savedEpoch = kPanScrapeRecognitionEpoch;
  }
}

/// 一家网盘的进度真计数（进度条数据源，见
/// pan_scrape_progress_bar.dart）：发现与刮削分开记账。
class PanScrapeProviderProgress {
  const PanScrapeProviderProgress({
    required this.providerId,
    required this.discovering,
    required this.discoveryCapped,
    required this.discovered,
    required this.scrapeDone,
    required this.scrapeTotal,
    required this.disposing,
    this.rateLimited = false,
    this.rateLimitedUntilMs = 0,
  });

  final String providerId;

  /// 发现轮是否在跑（翻页查找中）。
  final bool discovering;

  /// 发现是否撞了保险上限（撞顶不静默吞，进度里如实标）。
  final bool discoveryCapped;

  /// 本轮已发现条目数（发现阶段计数，与刮削分开）。
  final int discovered;

  /// 刮削已完成数（真正离队的才计，重试回队不重复计）。
  final int scrapeDone;

  /// 刮削总数＝已完成＋待刮＋在途（随发现推进会涨）。
  final int scrapeTotal;

  /// 待处置＋处置中的广告数。
  final int disposing;

  /// 是否撞限流退避等待中（12.117 起：退避到点自动续跑、
  /// 前台保活不撤，不再停死等手动）：进度条如实显等待态，
  /// 不显故障，「继续」可立即续跑。
  final bool rateLimited;

  /// 限流退避截止时刻（毫秒）；不在退避为 0。
  final int rateLimitedUntilMs;

  bool get active =>
      discovering || scrapeDone < scrapeTotal || disposing > 0 || rateLimited;
}

/// 全队列进度快照（按网盘分＋汇总）。
class PanScrapeProgressSnapshot {
  const PanScrapeProgressSnapshot(this.byProvider);

  final Map<String, PanScrapeProviderProgress> byProvider;

  PanScrapeProviderProgress? operator [](String providerId) =>
      byProvider[providerId];

  /// 全部网盘汇总（providerId 为空串）。
  PanScrapeProviderProgress get aggregate {
    var discovering = false;
    var capped = false;
    var discovered = 0;
    var done = 0;
    var total = 0;
    var disposing = 0;
    var rateLimited = false;
    var rateLimitedUntilMs = 0;
    for (final progress in byProvider.values) {
      discovering = discovering || progress.discovering;
      capped = capped || progress.discoveryCapped;
      discovered += progress.discovered;
      done += progress.scrapeDone;
      total += progress.scrapeTotal;
      disposing += progress.disposing;
      // 任一家限流停下即汇总限流停下。
      rateLimited = rateLimited || progress.rateLimited;
      if (progress.rateLimitedUntilMs > 0 &&
          (rateLimitedUntilMs == 0 ||
              progress.rateLimitedUntilMs < rateLimitedUntilMs)) {
        rateLimitedUntilMs = progress.rateLimitedUntilMs;
      }
    }
    return PanScrapeProviderProgress(
      providerId: '',
      discovering: discovering,
      discoveryCapped: capped,
      discovered: discovered,
      scrapeDone: done,
      scrapeTotal: total,
      disposing: disposing,
      rateLimited: rateLimited,
      rateLimitedUntilMs: rateLimitedUntilMs,
    );
  }

  bool get active => byProvider.values.any((p) => p.active);
}

/// 后台自动刮削队列本体。所有依赖可注入（测试用假列取/
/// 假服务/内存存储跑全链）；生产装配见 [PanScrapeAutoBootstrap]。
class PanScrapeAutoQueue {
  PanScrapeAutoQueue({
    required PanScrapeService service,
    required this.lister,
    required this.rootFolderIdOf,
    required this.disposalStore,
    required this.stateStore,
    required this.adMover,
    required this.adRestorer,
    Future<void> Function(Duration)? sleeper,
    int Function()? nowMs,
    int concurrency = 6,
    this.discoveryConcurrency = 3,
    this.maxAttempts = 3,
    this.maxErrorStreak = 4,
    this.maxWaitStreak = 10,
    // 单件看门狗（2026-12-10 切页续跑批）：刮削链每段取数
    // 都有 15–25 秒超时，但站门名额／本地库／头像索引仍可
    // 能悬住——一件悬住占一个并发槽，槽占满整队冻住。
    // 15 分钟是合法最坏链（约 8 站 ×
    // 3 次 × 25 秒 ≈ 10 分钟）之上的余量：到时按抛错退
    // 避、重试耗尽后掉队由 resumeUnfinished 再喂。
    this.jobTimeout = const Duration(minutes: 15),
    this.backoffs = const [
      Duration(seconds: 30),
      Duration(minutes: 2),
      Duration(minutes: 10),
    ],
    this.pageDelay = const Duration(milliseconds: 300),
    this.pageRetryDelay = const Duration(seconds: 2),
    this.listerTimeout = const Duration(seconds: 30),
    this.maxPagesPerFolder = 200,
    this.maxFoldersPerRound = 3000,
    this.maxDiscoveredPerRound = 5000,
    this.rateLimitBackoff = const Duration(minutes: 5),
    this.rateLimitBackoffCap = const Duration(minutes: 30),
    this.discoveryRetryDelay = const Duration(minutes: 2),
    PanOrganizeMover? organizeMover,
    PanOrganizeStore? organizeStore,
    PanAdRestorer? organizeRestorer,
    this.organizeDelay = const Duration(seconds: 2),
    bool organizeEnabled = true,
  }) : _service = service,
       _sleeper = sleeper ?? ((d) => Future<void>.delayed(d)),
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       _organizeMover = organizeMover,
       _organizeStore = organizeStore ?? PanOrganizeMemoryStore(),
       _organizeRestorer = organizeRestorer,
       _organizeEnabled = organizeEnabled,
       concurrency = panScrapeClampConcurrency(concurrency);

  PanScrapeService _service;
  final PanDriveFolderLister lister;
  final String Function(String providerId) rootFolderIdOf;
  final PanAdDisposalStore disposalStore;
  final PanAutoQueueStore stateStore;
  final PanAdMover adMover;
  final PanAdRestorer adRestorer;
  final Future<void> Function(Duration) _sleeper;
  final int Function() _nowMs;

  /// 整理移动（注入点）：未注入＝本实例不做整理（页面手
  /// 动路径与旧测试装配不受影响）；生产装配走引擎
  /// organizeMoveToFolderPath。
  final PanOrganizeMover? _organizeMover;

  /// 整理账本（移动日志/回退凭据/防重复整理）。
  final PanOrganizeStore _organizeStore;

  /// 整理回退（注入点）：把文件移回原夹 id，复用广告回
  /// 退同形签名（引擎 moveDriveFileToFolderById）。
  final PanAdRestorer? _organizeRestorer;

  /// 相邻两件整理之间的间隔（防封控：整理与刮削同一节
  /// 流口径、串行慢走，不为整理猛刷接口）。测试可注入零。
  final Duration organizeDelay;

  bool _organizeEnabled;

  /// 刮削并发（与设置档 concurrency 对齐）：同时在刮的条
  /// 目数。2026-12-15 多线程批起可运行时改（设置页档位
  /// 改完经 [setConcurrency] 立即生效，不用重启）；旧口径
  /// final 且 reloadSettings 不更新，改了也不生效。
  int concurrency;

  /// 发现列目录并发（2026-12-15 多线程批）：同时列几个夹。
  /// 列取请求起始仍按 [pageDelay] 全局排开（防 115 限
  /// 流），并行只吃掉单请求延迟，不加密请求率。
  final int discoveryConcurrency;

  /// 链真跑没刮到几次判终局未识别（判广告）。
  final int maxAttempts;

  /// 链抛错连续几次放弃本轮（不判终局，下轮发现再喂）。
  final int maxErrorStreak;

  /// 单件刮削最长耗时（看门狗，见构造器注释）：超时按
  /// 抛错退避，不让悬住的任务永久占并发槽。
  final Duration jobTimeout;

  /// 被负缓存连续顶住几次放弃本轮（链始终没真跑，不判终局）。
  final int maxWaitStreak;

  /// 退避表（按连续失败次数取，超表长用最后一档）。
  final List<Duration> backoffs;

  /// 翻页请求间隔（节流）。
  final Duration pageDelay;

  /// 单页请求失败后的重试等待（只重试一次）。
  final Duration pageRetryDelay;

  /// 单页列取超时：接口悬住不返回时按列取失败走重试/
  /// 放弃本夹记续轮账，不无限占发现工人槽。
  final Duration listerTimeout;

  /// 保险上限：单夹最大页数（200 页×页长 20–100 远超真实
  /// 单夹规模；撞顶停本夹本轮、记 capped、下轮续翻）。
  final int maxPagesPerFolder;

  /// 保险上限：单轮最多遍历的文件夹数。
  final int maxFoldersPerRound;

  /// 保险上限：单轮最多发现的新条目数（已办指纹跳过的不
  /// 计——计了续轮从根重列会立刻再撞顶、余量永远刮不到）。
  final int maxDiscoveredPerRound;

  /// 撞限流退避基数：连撞翻倍、封顶 [rateLimitBackoffCap]，
  /// 到点由 30 秒定时器自动续跑，不停死等手动（12.117）。
  final Duration rateLimitBackoff;
  final Duration rateLimitBackoffCap;

  /// 发现轮未走完（列取失败／撞保险上限）后的自动续轮
  /// 间隔：到点且本家待刮排空时起新轮，不用等回页/重登。
  final Duration discoveryRetryDelay;

  /// 进度真计数（进度条订阅）。
  final ValueNotifier<PanScrapeProgressSnapshot> progress = ValueNotifier(
    const PanScrapeProgressSnapshot({}),
  );

  /// 处置账本变更计数（页面据此重读虚拟集中集合）。
  final ValueNotifier<int> disposalVersion = ValueNotifier(0);

  /// 整理账本变更计数（页面据此重读海报墙——记录位置已
  /// 随移动同步更新）。
  final ValueNotifier<int> organizeVersion = ValueNotifier(0);

  final _pending = <PanAutoJob>[];
  final _inFlight = <String, PanAutoJob>{};
  final _disposals = <PanAutoDisposalJob>[];
  final _organizes = <PanAutoOrganizeJob>[];
  final _doneFp = <String, String>{};
  final _disposedKeys = <String>{};
  final _loggedIn = <String>{};
  final _discoveryGen = <String, int>{};
  final _discovering = <String>{};
  final _discoveredCount = <String, int>{};
  final _discoveryCapped = <String, bool>{};

  /// 本轮掉队的任务键（条目键集合）：连错耗尽／负缓存顶住
  /// 耗尽时记一笔，[resumeUnfinished] 靠它知道还有活没轮
  /// 可续。起新轮时整批挪进 [_refeedKeys]（轮内再掉重新记）；
  /// 登出清队时连同清掉。手动停不记——设置相关那条分支
  /// （链没配）不进这本账。
  final _droppedKeys = <String>{};

  /// 本轮正在重喂的掉队任务键：起轮时从 [_droppedKeys] 挪
  /// 过来，入队时消费（重喂首跑强制绕缓存——上次链错也写
  /// 了负记录，不绕就永远被顶住）；轮结束时剩下的（文件
  /// 已不在，没喂到）清掉，不留 futile 账。
  final _refeedKeys = <String>{};
  final _scrapeDoneCount = <String, int>{};
  final _folderNames = <String, String>{};
  final _folderPaths = <String, String>{};

  /// 待确认文件夹：父目录里露面只登记、不刮；发现轮下钻
  /// 列完夹内、确认有可播正片才入刮削队，没正片清旧记录。
  final _folderOffers =
      <
        String,
        ({
          String providerId,
          CloudDriveFile file,
          String parentId,
          String parentName,
          String parentPath,
        })
      >{};

  /// 已确认有正片的文件夹键：恢复出来的旧文件夹任务没确认
  /// 前不许跑（旧版按名刮的存量任务同此闸）。
  final _confirmedFolderKeys = <String>{};
  final _latestOffer =
      <
        String,
        ({
          CloudDriveFile file,
          String folderId,
          String folderName,
          String folderPath,
        })
      >{};

  /// 撞限流退避等待中的网盘 id 集合（12.117 起）：退避
  /// 到点 30 秒定时器自动续跑，前台保活不撤；用户点
  /// 「继续」可立即续跑。登出清队时一并清掉。
  final _rateLimited = <String>{};
  final _rateLimitedUntilMs = <String, int>{};
  final _rateLimitStreak = <String, int>{};

  /// 发现轮没走完的网盘 → 自动续轮时刻：列取失败放弃的
  /// 夹、撞保险上限的余量都记这里，定时器到点续轮——
  /// 此前轮一结束就没下文，刮削看着像自动停了。
  final _discoveryRetryAtMs = <String, int>{};

  /// 撞限流停下的网盘 id（只读快照，进度条/页面据此显
  /// 停下态与「继续」入口）。
  Set<String> get rateLimitedProviders => Set.unmodifiable(_rateLimited);

  /// 立即继续：清掉某家网盘的限流退避、起新一轮从根重
  /// 列（已办件靠指纹跳过，不重复刮）。用户点「继续」调；
  /// 不点也会退避到点自动续跑。
  void resumeRateLimited(String providerId) {
    if (!_rateLimited.remove(providerId)) return;
    _rateLimitedUntilMs.remove(providerId);
    _rateLimitStreak.remove(providerId);
    _emitProgress();
    unawaited(startRound(providerId));
  }

  /// 记一笔限流退避：连撞翻倍封顶，截止时刻落账，进度
  /// 如实显等待态；到点由 [resumeUnfinished] 自动续跑。
  void _markRateLimited(String providerId) {
    final streak = (_rateLimitStreak[providerId] ?? 0) + 1;
    _rateLimitStreak[providerId] = streak;
    var delay = rateLimitBackoff * (1 << (streak - 1).clamp(0, 4));
    if (delay > rateLimitBackoffCap) delay = rateLimitBackoffCap;
    _rateLimited.add(providerId);
    _rateLimitedUntilMs[providerId] = _nowMs() + delay.inMilliseconds;
    _emitProgress();
  }

  /// 记一笔发现未走完：自动续轮时刻落账（已有更早的保留）。
  void _markDiscoveryIncomplete(String providerId) {
    final at = _nowMs() + discoveryRetryDelay.inMilliseconds;
    final existing = _discoveryRetryAtMs[providerId];
    if (existing == null || at < existing) {
      _discoveryRetryAtMs[providerId] = at;
    }
  }

  /// 待处理的全量重刮请求（2026-12-11 手动启动批）：开关
  /// 打开时由 [requestRescrape] 置位；已登录盘当场消费，
  /// 还没登录盘时留到登录时由 [onLoggedInProviders] 补消费，
  /// 只消费一次。进程内有效，不落盘——开关状态本身已落盘，
  /// 杀进程重进后开关仍开着但重刮请求不补跑（已重刮过的
  /// 不必再重刮）。
  var _rescanPending = false;

  /// 正在走全量重刮的网盘 id（2026-12-11 手动启动批）：
  /// [prepareRescrape] 置位，本轮发现到的条目一律首跑绕
  /// 缓存——只靠重喂集不够：负缓存顶住、等待次数未满、仍
  /// 在待刮队里的条目不在已办账也不在掉队账，重刮轮不强
  /// 制就会被 6 小时负记录继续顶住。轮尾由 [startRound]
  /// 的 finally（代号守卫）清掉；重刮时恰有旧轮在跑，旗
  /// 子会留到下一轮才清——多强制一轮而已，仍是重刮口径，
  /// 不是错。
  final _rescanProviders = <String>{};

  /// 手动启动全量重刮（设置页「启动刮削」开关打开时调）：
  /// 清已办指纹账、把已办键挪进重喂集（首跑强制绕缓存）、
  /// 回退未识别处置，再为每个已登录网盘起新轮。旧结果不
  /// 先清：重刮写回时按 put 口径覆盖（钥匙不变时归档标记
  /// 与位置保留），负记录 6h 期限由 force 绕过；广告类仍
  /// 按原口径跳过、不占刮削次数。开关没开时不做任何事；
  /// 还没登录盘时只记下请求，登录时补消费。
  /// 选盘把关（2026-12-15 选网盘刮削批）：没勾选的网盘
  /// 不发现、不刮削、不处置、不整理。
  bool _driveEnabled(String providerId) =>
      _service.settings.scrapeDriveEnabled(providerId);

  void requestRescrape() {
    if (!_service.settings.autoScrape) return;
    _rescanPending = true;
    final targets = _loggedIn.where(_driveEnabled).toSet();
    if (targets.isEmpty) return;
    _rescanPending = false;
    unawaited(_rescan(targets));
  }

  /// 全量重刮的执行步（异步）：先同步准备（杀轮、清已办账、
  /// 置重刮旗），再回退未识别处置，最后为每个已登录网盘起
  /// 新轮。回退与起轮必须串行——起轮发现前文件须已移回原
  /// 夹，否则发现轮到不了它（「广告·未识别」夹不进发现）。
  Future<void> _rescan(Set<String> providerIds) async {
    prepareRescrape(providerIds);
    await _restoreUnidentified(providerIds);
    for (final providerId in providerIds) {
      if (_loggedIn.contains(providerId) && _driveEnabled(providerId)) {
        unawaited(startRound(providerId));
      }
    }
  }

  /// 回退本轮重刮范围内的未识别处置（2026-12-11 手动启动
  /// 批）：链跑完落空的条目处置时被移进「广告·未识别」夹、
  /// 发现轮不到，不回退就永远重刮不到——而未识别正是用户
  /// 要重刮的那堆。只回退 reason == 'unidentified' 的；
  /// 'type'（类型直判的广告文件）不动，广告仍是广告。走现
  /// 成的 [restoreDisposed]：真移的移回原夹、虚拟的只销账，
  /// 销账后清已办，本轮发现到就重刮。移不回来的（回退失败）
  /// 留在处置账里，本轮跳过，下次重刮再试。
  Future<void> _restoreUnidentified(Set<String> providerIds) async {
    final List<PanAdDisposalRecord> records;
    try {
      records = await disposalStore.all();
    } catch (_) {
      return;
    }
    for (final record in records) {
      if (record.restored) continue;
      if (record.reason != 'unidentified') continue;
      if (!providerIds.contains(record.providerId)) continue;
      await restoreDisposed(record.itemKey);
    }
  }

  /// 全量重刮的准备步（同步，不新起轮）：杀掉在跑的发现轮（代
  /// 号+1，旧轮在页边界自停；其 finally 因代号不符不再清
  /// 理 _discovering，这里手动移除）、置重刮旗、清已办指纹
  /// 账、把已办键挪进重喂集、清计数与首轮账、落盘。供 [_rescan]
  /// 调用（回退未识别处置与起轮在 _rescan 里串行接上）。
  void prepareRescrape(Set<String> providerIds) {
    for (final providerId in providerIds) {
      _discoveryGen[providerId] = (_discoveryGen[providerId] ?? 0) + 1;
      _discovering.remove(providerId);
      _rescanProviders.add(providerId);
      final done = _doneFp.keys
          .where((key) => key.startsWith('$providerId|'))
          .toList();
      _refeedKeys.addAll(done);
      for (final key in done) {
        _doneFp.remove(key);
      }
      _scrapeDoneCount.remove(providerId);
      _discoveredCount.remove(providerId);
      _discoveryCapped.remove(providerId);
    }
    unawaited(_persist());
    _emitProgress();
  }

  var _disposing = false;
  var _organizing = false;
  var _restored = false;

  /// 待整理任务数（测试与记账用）。
  int get pendingOrganizeCount => _organizes.length;

  /// 整理账本（页面/回退入口读）。
  PanOrganizeStore get organizeStore => _organizeStore;

  /// 设置变更后改整理开关（关了不再新入队，在队任务执行
  /// 时也会再查一次）。
  void setOrganizeEnabled(bool enabled) {
    _organizeEnabled = enabled;
    if (enabled) unawaited(_maybeRunOrganizes());
  }

  /// 夹外同类（exe/apk/html/txt）观察计数：不扩判、只上报
  /// （实现批报告取数；真机实数待真账号跑一轮后才有）。
  var outsideTypeHitCount = 0;

  /// 夹外同类样本（「夹名/文件名」，上限 20 条）。
  final outsideTypeHitSamples = <String>[];

  PanScrapeService get service => _service;

  /// 正在刮的文件名（顶栏进度视图用，12.89）。
  List<String> get inFlightNames => [
    for (final job in _inFlight.values) job.name,
  ];

  /// 排队待刮条数（顶栏进度视图用，12.89）。
  int get pendingCount => _pending.length;

  /// 设置变更后换服务（缓存实例不变，见 [sharedCacheFor]）；
  /// 并发档一并对齐新设置并催泵（调高立即多起工人，调低
  /// 在途跑完自然收敛，不杀在途任务）。
  void reloadSettings(PanScrapeService next) {
    final before = _service.settings.enabledDriveIds;
    _service = next;
    // 选盘变更立即生效：取消勾选的盘停发现轮、待刮留队暂
    // 停（不丢任务）；新勾上的盘已登录且开关开着就起发现
    // 轮续刮，不用等回网盘页或重启。
    for (final providerId in before.difference(next.settings.enabledDriveIds)) {
      _pauseProvider(providerId);
    }
    setConcurrency(next.settings.concurrency);
    if (next.settings.autoScrape) {
      for (final providerId in next.settings.enabledDriveIds.difference(
        before,
      )) {
        if (_loggedIn.contains(providerId)) {
          unawaited(startRound(providerId));
        }
      }
      // 重刮请求此前因没选盘/没登录挂着：现在有可选已登
      // 录盘就补消费，只消费一次。
      if (_rescanPending) {
        final targets = _loggedIn.where(_driveEnabled).toSet();
        if (targets.isNotEmpty) {
          _rescanPending = false;
          unawaited(_rescan(targets));
        }
      }
    }
    _emitProgress();
    _pump();
  }

  /// 暂停一家网盘（取消勾选）：发现轮代号+1 在页边界自停，
  /// 限流/续轮账清掉；待刮/处置/整理任务留队不丢，重新
  /// 勾上后泵与发现轮会接着跑。在途任务跑完只落缓存，
  /// 不再触发通知/整理（见 _afterScrapeSuccess 把关）。
  void _pauseProvider(String providerId) {
    _discoveryGen[providerId] = (_discoveryGen[providerId] ?? 0) + 1;
    _discovering.remove(providerId);
    _rescanProviders.remove(providerId);
    _rateLimited.remove(providerId);
    _rateLimitedUntilMs.remove(providerId);
    _rateLimitStreak.remove(providerId);
    _discoveryRetryAtMs.remove(providerId);
  }

  /// 运行时改刮削并发（设置页档位）：夹到 1–12，改完催泵。
  void setConcurrency(int value) {
    concurrency = panScrapeClampConcurrency(value);
    _pump();
  }

  /// 全应用共用一份刮削缓存实例：队列与多媒体页的服务同
  /// 写同读一份，免得两个 PrefsCache 实例整表互覆。
  /// 首次创建时把缓存的退出刷盘登记进 FairMemoryService：
  /// KILL 广播／桌面退出前把 trailing 写落盘（写节流把
  /// 122 次全表重写压到几次，尾写不刷盘就可能丢在杀进程时）。
  static bool _sharedCacheFlushRegistered = false;
  static PanScrapeCache sharedCacheFor(PanScrapeSettings settings) {
    final cache = PanScrapePrefsCache.shared(
      maxEntries: settings.maxCacheEntries,
    );
    if (!_sharedCacheFlushRegistered) {
      _sharedCacheFlushRegistered = true;
      FairMemoryService.instance.registerFlushHandler(cache.flush);
    }
    return cache;
  }

  // -------------------------------------------------------------------------
  // 生命周期
  // -------------------------------------------------------------------------

  /// 进程启动后续跑：读回落盘的待刮/待处置/已办指纹账，
  /// 处置账本里的条目同步进内存防重复集，然后开泵。
  /// 识别代际变了（见 [kPanScrapeRecognitionEpoch]）时旧已办账
  /// 整批失效、不读回——下一轮发现重喂一次；刮削缓存本身不动，
  /// 正记录走缓存不打站，负记录按现行逻辑重判。
  /// 缓存判损坏（见 PanScrapeCache.loadFailed）时已办账也整批
  /// 失效：落盘 JSON 截断后缓存读作空，已办账若还留着，队列会
  /// 按指纹跳过、墙永不恢复——与代际失效同口径，下一轮发现重
  /// 喂一次（缓存本身不动，正记录走缓存不打站）。
  Future<void> restore() async {
    if (_restored) return;
    _restored = true;
    try {
      final state = await stateStore.load();
      _pending.addAll(state.pending);
      _disposals.addAll(state.disposals);
      _organizes.addAll(state.organizes);
      var cacheBroken = false;
      try {
        await _service.cache.allRecords();
        cacheBroken = _service.cache.loadFailed;
      } catch (_) {
        // 缓存读不到时不拿已办账冒险：丢掉重喂比墙永久空着强。
        cacheBroken = true;
      }
      if (state.epoch == kPanScrapeRecognitionEpoch && !cacheBroken) {
        _doneFp.addAll(state.done);
      }
    } catch (_) {
      // 状态读不回就从空起：发现轮靠指纹会把没刮的重新喂回。
    }
    try {
      final records = await disposalStore.all();
      for (final record in records) {
        if (!record.restored) _disposedKeys.add(record.itemKey);
      }
    } catch (_) {}
    _emitProgress();
    _pump();
  }

  /// 登录集合差分：新登录的起发现轮，退出的清队（待刮/待
  /// 处置/发现轮全清；在途的跑完只落缓存、不回队不判处置）。
  /// 同集重调（切页回来复挂）也走这里：掉队的活由末尾的
  /// [resumeUnfinished] 续跑，不靠新登录才起轮。
  void onLoggedInProviders(Set<String> ids) {
    final added = ids.difference(_loggedIn);
    final removed = _loggedIn.difference(ids);
    _loggedIn
      ..clear()
      ..addAll(ids);
    for (final providerId in removed) {
      _purgeProvider(providerId);
    }
    final addedEnabled = added.where(_driveEnabled).toSet();
    if (_rescanPending && addedEnabled.isNotEmpty) {
      // 开关打开时还没登录盘：登录补消费重刮请求（清已办账、
      // 回退未识别、重喂强制首跑），只消费一次；起轮由 _rescan
      // 负责——重刮旗在 _rescan 同步准备步里已置位，下面循环
      // 认得出来、跳过这些网盘，不重复起轮。
      _rescanPending = false;
      unawaited(_rescan(addedEnabled));
    }
    for (final providerId in addedEnabled) {
      if (_rescanProviders.contains(providerId)) continue;
      unawaited(startRound(providerId));
    }
    _emitProgress();
    resumeUnfinished();
  }

  /// 续跑未完成的工作（切页回来复挂／后台 30 秒定时器
  /// 共用）：已登录的网盘里，没在跑发现轮、且本轮有掉队
  /// 任务的，起新一轮重新喂——掉队任务不在已办指纹里，
  /// 重喂会再刮；已办的靠指纹跳过，不重复。手动停
  /// （autoScrape 关）时不续跑；在途／退避中的任务由泵
  /// 与定时器自己接，不用新轮。
  void resumeUnfinished() {
    if (!_service.settings.autoScrape) return;
    final now = _nowMs();
    for (final providerId in _loggedIn) {
      if (!_driveEnabled(providerId)) continue;
      if (_discovering.contains(providerId)) continue;
      // 限流退避：没到点不续（不去撞限流），到点自动续跑
      // ——刮削开着就不停死（12.117）。
      if (_rateLimited.contains(providerId)) {
        if (now < (_rateLimitedUntilMs[providerId] ?? 0)) continue;
        _rateLimited.remove(providerId);
        _rateLimitedUntilMs.remove(providerId);
        unawaited(startRound(providerId));
        continue;
      }
      if (_hasUnfinishedWork(providerId)) {
        unawaited(startRound(providerId));
        continue;
      }
      // 发现轮没走完（列取失败／撞上限）：到点且本家待刮
      // 排空后自动续轮，余量不用等回页才刮。
      final retryAt = _discoveryRetryAtMs[providerId];
      if (retryAt != null && now >= retryAt && !_hasQueuedWork(providerId)) {
        _discoveryRetryAtMs.remove(providerId);
        unawaited(startRound(providerId));
      }
    }
  }

  bool _hasQueuedWork(String providerId) =>
      _pending.any((job) => job.providerId == providerId) ||
      _inFlight.values.any((job) => job.providerId == providerId);

  /// 还有没有轮可续的活：本轮掉队的任务（连错耗尽／负缓存
  /// 顶住耗尽）。待刮／在途的由泵接，不算；撞顶余量走
  /// [_discoveryRetryAtMs] 自动续轮（发现计数只计新条目，
  /// 续轮不会立刻再撞顶）。
  bool _hasUnfinishedWork(String providerId) =>
      _droppedKeys.any((k) => k.startsWith('$providerId|'));

  void _purgeProvider(String providerId) {
    _discoveryGen[providerId] = (_discoveryGen[providerId] ?? 0) + 1;
    _discovering.remove(providerId);
    _droppedKeys.removeWhere((k) => k.startsWith('$providerId|'));
    _refeedKeys.removeWhere((k) => k.startsWith('$providerId|'));
    _rescanProviders.remove(providerId);
    _pending.removeWhere((job) => job.providerId == providerId);
    _disposals.removeWhere((job) => job.providerId == providerId);
    _organizes.removeWhere((job) => job.providerId == providerId);
    _scrapeDoneCount.remove(providerId);
    _discoveredCount.remove(providerId);
    _discoveryCapped.remove(providerId);
    // 限流退避与发现续轮账一并清：登出后不再算数，
    // 下次登录重新起轮。
    _rateLimited.remove(providerId);
    _rateLimitedUntilMs.remove(providerId);
    _rateLimitStreak.remove(providerId);
    _discoveryRetryAtMs.remove(providerId);
    unawaited(_persist());
  }

  /// 退避到点的任务靠它催泵（生产装配挂了 30 秒定时器；
  /// 测试直接调）。
  void pumpNow() => _pump();

  // -------------------------------------------------------------------------
  // 发现（多路列夹＋流水线喂刮）
  // -------------------------------------------------------------------------

  /// 起一轮发现：从根目录广度优先、多路并行列夹（见
  /// [_discover] 流水线口径），逐夹翻到底、子夹递归。
  /// 已在跑的轮不重起；登出/新轮靠代号让旧轮在页边界自停。
  /// 手动停（autoScrape 关）不新起轮——关开关就是停。
  Future<void> startRound(String providerId) async {
    // no-op 分支逐条记日志:刮削「没动静」时能从日志看出
    // 卡在哪一闸,不再静默 return 查无可查。
    if (!_service.settings.autoScrape) {
      debugPrint('[pan-scrape] startRound 跳过 $providerId: 自动刮削开关关');
      return;
    }
    if (!_loggedIn.contains(providerId)) {
      debugPrint('[pan-scrape] startRound 跳过 $providerId: 未登录');
      return;
    }
    if (!_driveEnabled(providerId)) {
      debugPrint('[pan-scrape] startRound 跳过 $providerId: 未在刮削设置勾选');
      return;
    }
    if (_discovering.contains(providerId)) {
      debugPrint('[pan-scrape] startRound 跳过 $providerId: 发现轮已在跑');
      return;
    }
    final root = rootFolderIdOf(providerId);
    if (root.isEmpty) {
      debugPrint('[pan-scrape] startRound 跳过 $providerId: 根目录 id 为空');
      return;
    }
    final gen = (_discoveryGen[providerId] ?? 0) + 1;
    _discoveryGen[providerId] = gen;
    _discovering.add(providerId);
    _discoveryRetryAtMs.remove(providerId);
    _rateLimited.remove(providerId);
    _rateLimitedUntilMs.remove(providerId);
    // 掉队账挪进本轮重喂集：入队时消费（强制绕缓存），
    // 轮内再掉的重新记进主账，不会被轮尾清理误清。
    final refeed = _droppedKeys
        .where((k) => k.startsWith('$providerId|'))
        .toSet();
    _refeedKeys.addAll(refeed);
    _droppedKeys.removeAll(refeed);
    _discoveredCount[providerId] = 0;
    _discoveryCapped[providerId] = false;
    _folderNames['$providerId|$root'] = '';
    _emitProgress();
    try {
      await _discover(providerId, root, gen);
    } catch (_) {
      // 发现轮任何异常都不冒泡：记续轮账，定时器到点自动
      // 再来，不停死等回页。
      if (_discoveryGen[providerId] == gen) {
        _markDiscoveryIncomplete(providerId);
      }
    } finally {
      if (_discoveryGen[providerId] == gen) {
        _discovering.remove(providerId);
        // 本轮没喂到的重喂键（文件已不在）清掉，不留 futile 账。
        _refeedKeys.removeWhere((k) => k.startsWith('$providerId|'));
        // 重刮轮结束：本轮旗子清掉，后续轮次恢复正常口径
        // （只重喂集里的键强制绕缓存）。
        _rescanProviders.remove(providerId);
        _emitProgress();
      }
    }
  }

  bool _roundAlive(String providerId, int gen) =>
      _discoveryGen[providerId] == gen &&
      _loggedIn.contains(providerId) &&
      _driveEnabled(providerId) &&
      // 手动停：轮在页边界自停，在途刮完只落缓存、不回队。
      _service.settings.autoScrape;

  /// 发现一轮（2026-12-15 多线程刮削批流水线化）：旧口径
  /// 单线广度优先列夹，且每列完一页要等本页条目首轮刮完
  /// ＋本页处置办完才许发下一页请求——发现与刮削互相等，
  /// 工人闲时发现停、发现忙时工人饿，整链实际单线。新口
  /// 径：[discoveryConcurrency] 路工人并行列夹，列到就喂
  /// 刮削队（泵在另一边并行刮），不再等页单位；列取请求
  /// 起始仍按 [pageDelay] 全局槽位排开（防 115 限流的请
  /// 求率不变，并行只吃单请求延迟）；撞限流整轮停下退避
  /// （在途页列完即停、不丢已喂任务），到点自动续轮。广
  /// 告处置/整理仍是队列尾部单件串行（移动打网盘接口，
  /// 不并行撞限流），且只在刮削排空后开工——发现不再等
  /// 它们，处置不会再被发现轮悬住。
  Future<void> _discover(String providerId, String rootId, int gen) async {
    final queue = <({String id, String name, String path})>[
      (id: rootId, name: '', path: ''),
    ];
    _folderPaths['$providerId|$rootId'] = '';
    final visited = <String>{};
    // 列取起始槽位（全局排开，见上）：预订在同步段完成。
    var nextListSlotMs = 0;
    var stopAll = false;
    var rateLimited = false;
    var activeFolders = 0;
    final wakeWaiters = <Completer<void>>[];
    void wake() {
      for (final waiter in wakeWaiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
      wakeWaiters.clear();
    }

    // 嵌套文件夹确认账（2026-12-15 未识别 511 定根）：父夹
    // 本层只有子夹、正片在子夹里时，旧口径列完父夹就判
    // 「没正片」清记录，番号父夹永远不刮、子夹乱码名判未
    // 识别。本层无正片但有子夹的先挂起，轮尾按子夹实况向
    // 上确认；子夹没列完（撞上限/限流/列取失败）不判死、
    // 不清记录，留待续轮。
    final directPlayableIds = <String>{};
    final completedFolderIds = <String>{};
    final childFolderIds = <String, Set<String>>{};
    final deferredFolderIds = <String>{};
    final settledFolderIds = <String>{};

    bool subtreePlayable(String folderId, Set<String> visiting) {
      if (directPlayableIds.contains(folderId)) return true;
      if (!visiting.add(folderId)) return false;
      final playable = (childFolderIds[folderId] ?? const <String>{}).any(
        (child) => subtreePlayable(child, visiting),
      );
      visiting.remove(folderId);
      return playable;
    }

    bool subtreeComplete(String folderId, Set<String> visiting) {
      if (!completedFolderIds.contains(folderId)) return false;
      if (!visiting.add(folderId)) return false;
      final complete = (childFolderIds[folderId] ?? const <String>{}).every(
        (child) => subtreeComplete(child, visiting),
      );
      visiting.remove(folderId);
      return complete;
    }

    void settleDeferredFolders() {
      for (final folderId in deferredFolderIds.toList()) {
        if (settledFolderIds.contains(folderId)) continue;
        if (subtreePlayable(folderId, <String>{})) {
          settledFolderIds.add(folderId);
          _settleFolderOffer(providerId, folderId, true);
        } else if (subtreeComplete(folderId, <String>{})) {
          settledFolderIds.add(folderId);
          _settleFolderOffer(providerId, folderId, false);
        }
        // 子树没列完：offer 留着，续轮列完再结算，不清记录。
      }
    }

    Future<({List<CloudDriveFile> files, bool hasMore})?> listPage(
      String folderId,
      int page,
    ) async {
      for (var attempt = 0; attempt < 2; attempt++) {
        if (!_roundAlive(providerId, gen)) return null;
        // 起始槽位：与站门同法，请求起始按 pageDelay 排开，
        // 等待在锁外、多个列夹工人各自等各自的槽位。
        final now = _nowMs();
        final start = now > nextListSlotMs ? now : nextListSlotMs;
        nextListSlotMs = start + pageDelay.inMilliseconds;
        if (start > now) {
          await _sleeper(Duration(milliseconds: start - now));
        }
        if (!_roundAlive(providerId, gen)) return null;
        try {
          // 单页列取 30 秒超时:某家接口悬住不返回时,发现
          // 工人不能无限占槽——超时按普通列取失败走重试/
          // 放弃本夹记续轮账的既有路径。
          return await lister(providerId, folderId, page)
              .timeout(listerTimeout);
        } catch (e) {
          // 限流不消耗普通重试额度：信号上抛，整轮退避后
          // 续跑（见 worker 页循环）。
          if (isScrapeRateLimitError(e)) throw const _ScrapeRateLimited();
          if (attempt == 0) await _sleeper(pageRetryDelay);
        }
      }
      return null;
    }

    Future<void> listFolder(
      ({String id, String name, String path}) current,
    ) async {
      var folderHasPlayable = false;
      final currentChildIds = childFolderIds.putIfAbsent(
        current.id,
        () => <String>{},
      );
      // 广告夹本身不下钻：已移走的别再发现再判。
      if (current.name == panAdFolderName) return;
      for (var page = 1; page <= maxPagesPerFolder; page++) {
        if (stopAll || !_roundAlive(providerId, gen)) return;
        // 一页列取：撞限流→整轮退避等待、到点自动续跑（不
        // 停死）；其余失败放弃本夹但记续轮账自动再来。
        ({List<CloudDriveFile> files, bool hasMore})? result;
        try {
          result = await listPage(current.id, page);
        } on _ScrapeRateLimited {
          if (!rateLimited) {
            rateLimited = true;
            _markRateLimited(providerId);
          }
          stopAll = true;
          wake();
          return;
        }
        if (result == null) {
          if (!_roundAlive(providerId, gen)) return;
          // 本夹本轮放弃：记续轮账，定时器到点自动续轮，
          // 不再轮结束就没下文（看着像自动停了）。
          _markDiscoveryIncomplete(providerId);
          return;
        }
        if (!_roundAlive(providerId, gen)) return; // 登出后不再回写计数
        _rateLimitStreak.remove(providerId); // 列通了，连撞账清零
        // 发现计数只计新条目：已办指纹跳过的不计，撞上限
        // 续轮时不会被已办件立刻顶满、余量刮得到。
        _discoveredCount[providerId] =
            (_discoveredCount[providerId] ?? 0) +
            result.files
                .where(
                  (f) =>
                      _doneFp[panAutoItemKey(providerId, f.id)] !=
                      panAutoFingerprint(providerId, f),
                )
                .length;
        if (panFolderHasPlayableVideo(
          result.files,
          folderName: current.name,
          folderPath: current.path,
        )) {
          folderHasPlayable = true;
          directPlayableIds.add(current.id);
        }
        // 列到就喂：刮削泵并行开刮，发现不等本页刮完。
        offerFiles(
          providerId,
          folderId: current.id,
          folderName: current.name,
          folderPath: current.path,
          files: result.files,
        );
        for (final file in result.files) {
          if (!file.isFolder) continue;
          _folderNames['$providerId|${file.id}'] = file.name;
          final childPath = current.path.isEmpty
              ? file.name
              : '${current.path}/${file.name}';
          _folderPaths['$providerId|${file.id}'] = childPath;
          if (file.name != panAdFolderName) {
            currentChildIds.add(file.id);
            queue.add((id: file.id, name: file.name, path: childPath));
          }
        }
        wake();
        _emitProgress();
        if ((_discoveredCount[providerId] ?? 0) >= maxDiscoveredPerRound) {
          _discoveryCapped[providerId] = true;
          _markDiscoveryIncomplete(providerId);
          _emitProgress();
          stopAll = true;
          wake();
          return;
        }
        if (!result.hasMore) {
          completedFolderIds.add(current.id);
          if (folderHasPlayable || currentChildIds.isEmpty) {
            settledFolderIds.add(current.id);
            _settleFolderOffer(providerId, current.id, folderHasPlayable);
          } else {
            // 本层没正片但有子夹：挂起等轮尾向上确认。
            deferredFolderIds.add(current.id);
          }
          return;
        }
        if (page == maxPagesPerFolder) {
          _discoveryCapped[providerId] = true;
          _markDiscoveryIncomplete(providerId);
          _emitProgress();
          // 已见正片就先确认入刮；没见到的不判死，续轮再列。
          if (folderHasPlayable) {
            settledFolderIds.add(current.id);
            _settleFolderOffer(providerId, current.id, true);
          } else {
            deferredFolderIds.add(current.id);
          }
          return; // 已到页数上限：不再发下一页请求，余量续轮
        }
      }
    }

    Future<void> worker() async {
      while (true) {
        if (stopAll || !_roundAlive(providerId, gen)) return;
        if (queue.isEmpty) {
          if (activeFolders == 0) return;
          final waiter = Completer<void>();
          wakeWaiters.add(waiter);
          await waiter.future;
          continue;
        }
        if (visited.length >= maxFoldersPerRound) {
          _discoveryCapped[providerId] = true;
          _markDiscoveryIncomplete(providerId);
          _emitProgress();
          stopAll = true;
          wake();
          return;
        }
        final current = queue.removeAt(0);
        if (!visited.add(current.id)) continue;
        activeFolders++;
        try {
          await listFolder(current);
        } finally {
          activeFolders--;
          wake();
        }
      }
    }

    try {
      final workers = discoveryConcurrency.clamp(1, 6);
      await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    } finally {
      settleDeferredFolders();
    }
  }

  // -------------------------------------------------------------------------
  // 喂入（发现轮与引擎刷新钩子共用同一条入队筛）
  // -------------------------------------------------------------------------

  /// 引擎目录刷新 diff 的喂入口：新出现的文件按其所在夹喂
  /// 入（夹名靠发现轮记下的 folderId→名映射，查不到按普通
  /// 夹处理——不做类型直判，安全侧）。
  void offerRefreshedFiles(
    String providerId,
    String folderId,
    List<CloudDriveFile> newFiles,
  ) {
    final folderName = _folderNames['$providerId|$folderId'] ?? '';
    offerFiles(
      providerId,
      folderId: folderId,
      folderName: folderName,
      folderPath: _folderPaths['$providerId|$folderId'] ?? '',
      files: newFiles,
    );
  }

  /// 一批文件过入队筛：指纹跳过 → 广告类型判定 → 刮削入队。
  /// 返回本批新入队（或已在待刮/在途）的刮削条目键集合——
  /// 返回值供调用方记账（发现轮流水线化后不再等它）。
  Set<String> offerFiles(
    String providerId, {
    required String folderId,
    required String folderName,
    String folderPath = '',
    required List<CloudDriveFile> files,
  }) {
    if (!_loggedIn.contains(providerId)) return const {};
    if (!_driveEnabled(providerId)) return const {};
    if (folderName == panAdFolderName) return const {}; // 广告夹内不再处理
    final enqueued = <String>{};
    final parentIdentity = folderName.isEmpty ? null : panIdentify(folderName);
    final parentIsCodeFolder =
        parentIdentity != null &&
        parentIdentity.kind != PanScrapeKind.film &&
        (parentIdentity.code != null || parentIdentity.cid != null);
    // 祖先番号（父夹或更上层）：夹内乱码名正片靠它识别，
    // 域名噪声不许在入队筛就把正片跳过（未识别 511 定根）。
    final ancestorCode = panAncestorCodeIdentity(folderName, folderPath);
    for (final file in files) {
      final itemKey = panAutoItemKey(providerId, file.id);
      if (_disposedKeys.contains(itemKey)) continue;
      if (file.isFolder) {
        // 文件夹不按名直接刮：登记待确认，发现轮列完夹内
        // 有可播正片才刮（见 _settleFolderOffer）。
        if (file.name != panAdFolderName) {
          _folderOffers[itemKey] = (
            providerId: providerId,
            file: file,
            parentId: folderId,
            parentName: folderName,
            parentPath: folderPath,
          );
        }
        continue;
      }
      final fingerprint = panAutoFingerprint(providerId, file);
      if (!file.isFolder &&
          panAutoAdExtensions.contains(fileExtension(file.name))) {
        if (parentIsCodeFolder) {
          // 番号夹内非视频按类型直判：不等识别、直接进处置。
          _enqueueDisposal(
            PanAutoDisposalJob(
              providerId: providerId,
              fileId: file.id,
              name: file.name,
              fromFolderId: folderId,
              reason: 'type',
            ),
          );
          _doneFp[itemKey] = fingerprint;
          continue;
        }
        // 夹外同类不扩判：只计数＋留样本，文件也不入刮削
        // 队列（这类扩展名本就不进多媒体列表）。
        outsideTypeHitCount++;
        if (outsideTypeHitSamples.length < 20) {
          outsideTypeHitSamples.add(
            '${folderName.isEmpty ? '（根目录）' : folderName}/${file.name}',
          );
        }
        continue;
      }
      // 非视频文件不入刮削队列（12.92 日志：未识别 751 里
      // 459 条是 jpg/png/url 图片网址文件被当影视刮）。广告
      // 扩展名已在上面处置；字幕/音频/图片等已知非视频类
      // 直接跳过，不刮、不记账、不计未识别。文件夹照刮。
      if (!file.isFolder) {
        if (panIsKnownNonVideoFile(file.name)) continue;
      }
      if (_doneFp[itemKey] == fingerprint) {
        // 指纹增量跳过（识别代际见 kPanScrapeRecognitionEpoch：
        // 代际变了时旧已办账在 restore 里已整批丢掉，不会走到这里）。
        continue;
      }
      // 明确广告关键词（2026-12-11）或品牌域名（2026-12-11
      // vip1129 报障）或文件名本身就是广告域名（2026-12-11
      // xuu62.com.mp4 报障）：不入刮削队列、不占刮削
      // 次数；指纹记下，改名前不再反复入队。
      if (panNameHasAdKeyword(file.name) ||
          (ancestorCode == null &&
              (panNameHasAdBrandDomain(file.name) ||
                  panNameIsAdDomainFile(file.name)))) {
        _doneFp[itemKey] = fingerprint;
        continue;
      }
      if (_enqueueScrape(
        providerId,
        file,
        folderId,
        fingerprint,
        folderName: folderName,
        folderPath: folderPath,
      )) {
        enqueued.add(itemKey);
      }
    }
    unawaited(_persist());
    _emitProgress();
    _pump();
    return enqueued;
  }

  /// 文件夹确认结算：夹内列完后调用。有正片才入刮削队；
  /// 没正片清掉旧版按名刮出的记录与待刮任务，海报墙不再
  /// 挂一个点开没视频的作品卡。
  void _settleFolderOffer(
    String providerId,
    String folderId,
    bool hasPlayable,
  ) {
    final itemKey = panAutoItemKey(providerId, folderId);
    final offer = _folderOffers.remove(itemKey);
    if (offer == null) return;
    if (!hasPlayable) {
      _confirmedFolderKeys.remove(itemKey);
      _pending.removeWhere((job) => job.itemKey == itemKey);
      _doneFp.remove(itemKey);
      unawaited(_service.cache.remove(itemKey));
      unawaited(_persist());
      _emitProgress();
      return;
    }
    _confirmedFolderKeys.add(itemKey);
    final fingerprint = panAutoFingerprint(providerId, offer.file);
    if (_doneFp[itemKey] == fingerprint) return;
    _enqueueScrape(
      providerId,
      offer.file,
      offer.parentId,
      fingerprint,
      folderName: offer.parentName,
      folderPath: offer.parentPath,
    );
    unawaited(_persist());
    _emitProgress();
    _pump();
  }

  /// 入队一条刮削任务；返回该条目是否处于待刮/在途。
  bool _enqueueScrape(
    String providerId,
    CloudDriveFile file,
    String folderId,
    String fingerprint, {
    String folderName = '',
    String folderPath = '',
  }) {
    final itemKey = panAutoItemKey(providerId, file.id);
    final inFlight = _inFlight[itemKey];
    if (inFlight != null) {
      // 在途期间又喂到新指纹：记下，完事后补一单新的。
      if (inFlight.fingerprint != fingerprint) {
        _latestOffer[itemKey] = (
          file: file,
          folderId: folderId,
          folderName: folderName,
          folderPath: folderPath,
        );
      }
      return true;
    }
    for (final job in _pending) {
      if (job.itemKey != itemKey) continue;
      if (job.fingerprint != fingerprint) {
        // 同 id 改名/换内容：更新任务并强制首跑绕缓存。
        job.name = file.name;
        job.folderId = folderId;
        job.folderName = folderName;
        job.folderPath = folderPath;
        job.fingerprint = fingerprint;
        job.sizeBytes = file.sizeBytes;
        job.durationSeconds = file.durationSeconds;
        job.forceFirst = true;
        job.attempts = 0;
        job.errorStreak = 0;
        job.waitStreak = 0;
        job.ranChain = false;
        job.nextAtMs = 0;
      }
      if (_rescanProviders.contains(providerId)) {
        // 重刮轮又喂到已在队里的条目：同样强制首跑绕缓存、
        // 立即跑——否则负缓存顶住的条目要等退避耗尽才重刮，
        // 重刮就不是「从头重刮一遍」。
        job.forceFirst = true;
        job.attempts = 0;
        job.errorStreak = 0;
        job.waitStreak = 0;
        job.ranChain = false;
        job.nextAtMs = 0;
      }
      return true;
    }
    // 掉队重喂：本轮重喂集里的键，首跑强制绕缓存——上次
    // 链错也写了负记录，不绕就永远被顶住、链再也不跑。
    final forceDropped = _refeedKeys.remove(itemKey);
    _pending.add(
      PanAutoJob(
        providerId: providerId,
        fileId: file.id,
        name: file.name,
        folderId: folderId,
        folderName: folderName,
        folderPath: folderPath,
        fingerprint: fingerprint,
        isFolder: file.isFolder,
        sizeBytes: file.sizeBytes,
        durationSeconds: file.durationSeconds,
        // 已办账里有旧指纹、这次指纹变了（改名/换内容）：
        // 首跑强制绕缓存——刮削钥匙是文件名，旧结果作废。
        // 重刮轮：本轮发现到的条目一律首跑绕缓存（见
        // _rescanProviders）。
        forceFirst:
            (_doneFp.containsKey(itemKey) && _doneFp[itemKey] != fingerprint) ||
            forceDropped ||
            _rescanProviders.contains(providerId),
      ),
    );
    return true;
  }

  // -------------------------------------------------------------------------
  // 刮削泵
  // -------------------------------------------------------------------------

  void _pump() {
    // 手动停：不新取任务（在途的跑完落缓存，待刮的留队落盘、
    // 开关重开后由定时器／复挂续跑）。
    if (!_service.settings.autoScrape) return;
    while (_inFlight.length < concurrency) {
      final job = _takeDueJob();
      if (job == null) break;
      _inFlight[job.itemKey] = job;
      unawaited(_runJob(job));
    }
    unawaited(_maybeRunDisposals());
    // 整理排在处置之后：处置非空时本调用会被其守卫挡下，
    // 处置排空后由其 finally 再链过来。
    unawaited(_maybeRunOrganizes());
  }

  /// 限流退避是否还在生效（到点自动清账）：只约束打网
  /// 盘接口的活（发现列取、广告处置/整理移动），已入队
  /// 刮削打元数据站不受它停泵。
  bool _rateLimitActive(String providerId) {
    if (!_rateLimited.contains(providerId)) return false;
    if (_nowMs() < (_rateLimitedUntilMs[providerId] ?? 0)) return true;
    _rateLimited.remove(providerId);
    _rateLimitedUntilMs.remove(providerId);
    return false;
  }

  PanAutoJob? _takeDueJob() {
    final now = _nowMs();
    for (var i = 0; i < _pending.length; i++) {
      final job = _pending[i];
      // 没勾选的盘待刮留队暂停，不占并发槽、不挡别家。
      if (!_driveEnabled(job.providerId)) continue;
      // 限流退避只停发现、不停已入队刮削:刮削打的是元数
      // 据站,不打网盘接口,停泵只会让已发现的成果迟迟不
      // 上墙(发现列取/移动处置打网盘接口,仍受退避约束)。
      if (job.isFolder && !_confirmedFolderKeys.contains(job.itemKey)) {
        continue;
      }
      if (job.nextAtMs <= now && !_inFlight.containsKey(job.itemKey)) {
        _pending.removeAt(i);
        return job;
      }
    }
    return null;
  }

  Future<void> _runJob(PanAutoJob job) async {
    try {
      var identity = panIdentify(job.name);
      // 夹内文件自身认不出番号、祖先夹带番号：按祖先番号刮
      // （正片名是域名＋乱码尾巴、番号只在文件夹名里）。
      // rawName 保留文件名，日志/墙种子仍是真名。
      if ((identity.code ?? '').isEmpty && (identity.cid ?? '').isEmpty) {
        final ancestor = panAncestorCodeIdentity(
          job.folderName,
          job.folderPath,
        );
        if (ancestor != null) {
          identity = PanScrapeIdentity(
            kind: ancestor.kind,
            rawName: job.name,
            code: ancestor.code,
            cid: ancestor.cid,
            parsed: ancestor.parsed,
            studio: ancestor.studio,
          );
        }
      }
      // 父文件夹是纯女优名时把人名透传给服务层（2026-12-11）：
      // 夹内文件链查不到时按文件夹归属关联，不进未识别。
      final parent = job.folderName.isEmpty
          ? null
          : panIdentify(job.folderName);
      final parentActressName =
          parent != null && parent.kind == PanScrapeKind.actress
          ? parent.actressName
          : null;
      // 看门狗：单件刮削到时按抛错退避（超时本身不取消底层
      // 取数，结果丢弃、只记一次错；耗尽后掉队由续跑再喂）。
      final outcome = await _service
          .scrape(
            identity,
            itemKey: job.itemKey,
            parentActressName: parentActressName,
            parentFolderName: job.folderName,
            // 大小/时长随任务带入服务层写缓存（墙上 mp4 大小/
            // 时长广告口径用）；小 mp4 不在入队时跳过——用户令
            // 是“判广告、归广告组”，得有记录墙才能归组，跳过
            // 就没记录了（关键词/域名广告仍按 1284 口径入队跳过）。
            sizeBytes: job.sizeBytes,
            durationSeconds: job.durationSeconds,
            isFolder: job.isFolder,
            // 首跑绕缓存：新指纹。链真跑过后的重试也绕：服务
            // 的负缓存只说明「上次没刮到」，队列的终局判定要
            // 的是链真跑的次数，不能被负缓存顶成无限等待。
            force: job.forceFirst || job.ranChain,
          )
          .timeout(jobTimeout);
      _handleOutcome(job, outcome);
    } catch (_) {
      // 服务本体抛错（其内部本应全吞）：按抛错口径退避。
      _handleErrored(job);
    } finally {
      _inFlight.remove(job.itemKey);
      final dirty = _latestOffer.remove(job.itemKey);
      if (dirty != null && _loggedIn.contains(job.providerId)) {
        _enqueueScrape(
          job.providerId,
          dirty.file,
          dirty.folderId,
          panAutoFingerprint(job.providerId, dirty.file),
          folderName: dirty.folderName,
          folderPath: dirty.folderPath,
        );
      }
      unawaited(_persist());
      _emitProgress();
      _pump();
    }
  }

  void _markDone(PanAutoJob job) {
    _doneFp[job.itemKey] = job.fingerprint;
    if (_loggedIn.contains(job.providerId)) {
      _scrapeDoneCount[job.providerId] =
          (_scrapeDoneCount[job.providerId] ?? 0) + 1;
    }
  }

  void _handleOutcome(PanAutoJob job, PanScrapeOutcome outcome) {
    if (outcome.meta != null) {
      _markDone(job);
      _afterScrapeSuccess(job, outcome);
      return;
    }
    // 文件夹只刮名补封面、永不处置：没刮到也算本轮办完。
    if (job.isFolder) {
      _markDone(job);
      return;
    }
    // 登出后跑完的在途：结果已落缓存，不回队、不判处置。
    if (!_loggedIn.contains(job.providerId)) return;
    if (outcome.chainErrored) {
      _handleErrored(job);
      return;
    }
    if (outcome.visitedSites.isNotEmpty) {
      // 链真跑完了、没刮到：计一次终局进度。
      job.ranChain = true;
      job.attempts++;
      job.errorStreak = 0;
      job.waitStreak = 0;
      // 全链真跑一遍即终局（12.92）：真取数站都查过还查不
      // 到，再跑两遍全链只是重复刮+重复记账（日志同条目
      // 3 次）。链上真站不足 3 个（用户只勾一两站）时仍按
      // maxAttempts 给足机会。抛错走 chainErrored 另一路。
      if (job.attempts >= maxAttempts || outcome.visitedSites.length >= 3) {
        _markDone(job);
        _enqueueDisposal(
          PanAutoDisposalJob(
            providerId: job.providerId,
            fileId: job.fileId,
            name: job.name,
            fromFolderId: job.folderId,
            reason: 'unidentified',
          ),
        );
      } else {
        job.nextAtMs = _nowMs() + _backoffFor(job.attempts).inMilliseconds;
        _pending.add(job);
      }
      return;
    }
    if (outcome.fromCache) {
      // 负缓存顶着、链没真跑：退避后再来；等太久放弃本轮
      // （没真跑过就不判终局，下轮发现靠指纹再喂）。
      job.waitStreak++;
      if (job.waitStreak > maxWaitStreak) {
        // 掉队记账：续跑（resumeUnfinished）靠它知道还有活。
        _droppedKeys.add(job.itemKey);
        return;
      }
      job.nextAtMs = _nowMs() + backoffs.last.inMilliseconds;
      _pending.add(job);
      return;
    }
    // 没打站也没命中缓存（成人链总开关关等）：本轮放弃，
    // 不记已办——设置改回来后下轮发现会重新喂。
  }

  void _handleErrored(PanAutoJob job) {
    if (!_loggedIn.contains(job.providerId)) return;
    job.ranChain = true; // 抛错也是链真跑过（重试绕负缓存）
    job.errorStreak++;
    if (job.errorStreak >= maxErrorStreak) {
      // 放弃本轮，掉队记账：续跑（resumeUnfinished）靠它
      // 知道还有活，下轮发现靠指纹再喂。
      _droppedKeys.add(job.itemKey);
      return;
    }
    job.nextAtMs = _nowMs() + _backoffFor(job.errorStreak).inMilliseconds;
    _pending.add(job);
  }

  Duration _backoffFor(int streak) =>
      backoffs[(streak - 1).clamp(0, backoffs.length - 1)];

  // -------------------------------------------------------------------------
  // 广告处置（队列尾部低优先：无在途＋无已到期待刮才开工、
  // 一次一件；未到期的退避任务不挡）
  // -------------------------------------------------------------------------

  void _enqueueDisposal(PanAutoDisposalJob job) {
    if (_disposedKeys.contains(job.itemKey)) return;
    if (_disposals.any((d) => d.itemKey == job.itemKey)) return;
    _disposals.add(job);
    unawaited(_persist());
    _emitProgress();
    unawaited(_maybeRunDisposals());
  }

  /// 是否有已到期可跑的待刮（在途中的不算待刮）。处置开
  /// 工门按它判：未到期的退避任务不挡处置（退避中的条目
  /// 刮不刮不影响已判广告的处置先行）。
  bool _hasDuePending() {
    final now = _nowMs();
    return _pending.any(
      (job) =>
          _driveEnabled(job.providerId) &&
          // 与_takeDueJob同口径(限流不停已入队刮削):未确认文件夹不算到期可跑,
          // 否则一个挂着就堵死广告处置永不开工。
          !(job.isFolder && !_confirmedFolderKeys.contains(job.itemKey)) &&
          job.nextAtMs <= now &&
          !_inFlight.containsKey(job.itemKey),
    );
  }

  Future<void> _maybeRunDisposals() async {
    if (_disposing) return;
    if (_inFlight.isNotEmpty || _hasDuePending()) return;
    if (!_disposals.any(
      (job) =>
          _loggedIn.contains(job.providerId) && _driveEnabled(job.providerId),
    )) {
      return;
    }
    _disposing = true;
    try {
      while (_inFlight.isEmpty && !_hasDuePending()) {
        // 只处置勾选且已登录的盘；没勾的留队，不挡别家。
        final idx = _disposals.indexWhere(
          (job) =>
              _loggedIn.contains(job.providerId) &&
              _driveEnabled(job.providerId) &&
              // 处置移动打网盘接口，限流退避期内不跑。
              !_rateLimitActive(job.providerId),
        );
        if (idx < 0) break;
        final job = _disposals.removeAt(idx);
        await _runDisposal(job);
        unawaited(_persist());
      }
    } finally {
      _disposing = false;
      _emitProgress();
      // 处置排空后轮到整理（刮削→处置→整理的低优先序）。
      unawaited(_maybeRunOrganizes());
    }
  }

  Future<void> _runDisposal(PanAutoDisposalJob job) async {
    try {
      if (_disposedKeys.contains(job.itemKey)) return;
      if (!_loggedIn.contains(job.providerId)) return;
      var mode = 'virtual';
      try {
        final moved = await adMover(
          providerId: job.providerId,
          fileId: job.fileId,
        );
        if (moved) mode = 'real';
      } catch (_) {
        mode = 'virtual'; // 移不动转虚拟集中，不硬移
      }
      await disposalStore.record(
        PanAdDisposalRecord(
          itemKey: job.itemKey,
          providerId: job.providerId,
          fileId: job.fileId,
          name: job.name,
          fromFolderId: job.fromFolderId,
          mode: mode,
          reason: job.reason,
          atMs: _nowMs(),
        ),
      );
      _disposedKeys.add(job.itemKey);
      disposalVersion.value++;
      _emitProgress();
    } finally {}
  }

  /// 回退一条处置：virtual 只销账；real 走引擎移回原夹，
  /// 移不回去回 false、账本保留（文件仍在广告夹可人工移）。
  /// 销账后该条目恢复正常呈现，并允许重新被刮/被判。
  Future<bool> restoreDisposed(String itemKey) async {
    PanAdDisposalRecord? target;
    for (final record in await disposalStore.all()) {
      if (record.itemKey == itemKey && !record.restored) target = record;
    }
    if (target == null) return false;
    if (target.mode == 'real') {
      var moved = false;
      try {
        moved = await adRestorer(
          providerId: target.providerId,
          fileId: target.fileId,
          targetFolderId: target.fromFolderId,
        );
      } catch (_) {
        moved = false;
      }
      if (!moved) return false;
    }
    await disposalStore.markRestored(itemKey);
    _disposedKeys.remove(itemKey);
    _doneFp.remove(itemKey);
    disposalVersion.value++;
    return true;
  }

  // -------------------------------------------------------------------------
  // 自动整理（刮削＋处置之后低优先：两队列全空才开工、一次一件、件间间隔）
  // -------------------------------------------------------------------------

  /// 刮成后的整理入队＋位置对齐：记录先按发现位置对齐
  /// （整理移动后再按新位置改写）；带番号的视频才入队，
  /// 规划判「已在目标夹」的不入队。文件夹只刮名补封面、
  /// 永不整理；非视频文件不整理。
  void _afterScrapeSuccess(PanAutoJob job, PanScrapeOutcome outcome) {
    // 在途期间取消勾选：结果已落缓存，不再发通知/整理移动。
    if (!_driveEnabled(job.providerId)) return;
    final meta = outcome.meta!;
    // 新入库群通知（2026-12-14 用户令「发群里」；20:29
    // 「刮削好的和磁力离线成功的都是入库成功」两路都报）：
    // 文件夹刮成也报，只报真新刮成（缓存命中不报），开关
    // 关不报；收集器同番号合并（文件夹/文件/离线两路不重
    // 复）、已报记账去重，未绑定服务端不发。入库卡字段
    // 全带：年份/标签/时长/版本大小/字幕标注，取不到隐藏。
    if (!outcome.fromCache &&
        _loggedIn.contains(job.providerId) &&
        _service.settings.tgNotifyGroup) {
      unawaited(
        PanScrapeTgNotify.instance.offer(
          PanScrapeNotifyItem(
            itemKey: job.itemKey,
            title: meta.title,
            code: meta.code.isNotEmpty
                ? meta.code
                : (outcome.identity.code ?? ''),
            actresses: meta.actresses,
            cover: meta.cover.isNotEmpty ? meta.cover : meta.poster,
            panName: panNotifyPanName(job.providerId),
            year: panNotifyYear(meta.releaseDate),
            tags: meta.tags,
            durationMinutes: meta.durationMinutes > 0
                ? meta.durationMinutes
                : ((job.durationSeconds ?? 0) / 60).round(),
            versionSizes: job.sizeBytes > 0 ? [job.sizeBytes] : const [],
            subtitles: panNotifySubtitles('${job.folderName} ${job.name}'),
          ),
        ),
      );
    }
    if (job.isFolder) return;
    if (!_loggedIn.contains(job.providerId)) return;
    unawaited(
      _service.cache.markLocation(job.itemKey, job.folderId, job.folderPath),
    );
    if (!_organizeEnabled || _organizeMover == null) return;
    if (kindFromExtension(job.name) != CloudFileKind.video) return;
    final code = meta.code.isNotEmpty
        ? meta.code
        : (outcome.identity.code ?? '');
    final plan = panOrganizePlanFor(
      code: code,
      title: meta.title,
      actresses: meta.actresses,
      currentFolderId: job.folderId,
      currentFolderName: job.folderName,
    );
    if (plan.action != PanOrganizeAction.move) return;
    if (_organizes.any((o) => o.itemKey == job.itemKey)) return;
    _organizes.add(
      PanAutoOrganizeJob(
        providerId: job.providerId,
        fileId: job.fileId,
        name: job.name,
        fromFolderId: job.folderId,
        fromFolderName: job.folderName,
        fromFolderPath: job.folderPath,
        code: code,
        title: meta.title,
        actresses: meta.actresses,
      ),
    );
    unawaited(_persist());
    unawaited(_maybeRunOrganizes());
  }

  Future<void> _maybeRunOrganizes() async {
    if (_organizing) return;
    if (!_organizeEnabled || _organizeMover == null) return;
    if (_pending.any((job) => _driveEnabled(job.providerId)) ||
        _inFlight.isNotEmpty) {
      return;
    }
    if (_disposing || _disposals.any((job) => _driveEnabled(job.providerId))) {
      return;
    }
    if (_organizes.isEmpty) return;
    _organizing = true;
    try {
      while (!_pending.any((job) => _driveEnabled(job.providerId)) &&
          _inFlight.isEmpty &&
          !_disposals.any((job) => _driveEnabled(job.providerId)) &&
          !_disposing) {
        // 只取已登录网盘的任务：落盘续跑时登录集合可能还
        // 没喂进来，未登录的留在队里等登录差分到达再跑，
        // 不许静默丢掉。
        final idx = _organizes.indexWhere(
          (job) =>
              _loggedIn.contains(job.providerId) &&
              _driveEnabled(job.providerId) &&
              // 整理移动打网盘接口，限流退避期内不跑。
              !_rateLimitActive(job.providerId),
        );
        if (idx < 0) break;
        final job = _organizes.removeAt(idx);
        await _runOrganize(job);
        unawaited(_persist());
        if (_organizes.isNotEmpty) await _sleeper(organizeDelay);
      }
    } finally {
      _organizing = false;
      _emitProgress();
    }
  }

  Future<void> _runOrganize(PanAutoOrganizeJob job) async {
    if (!_loggedIn.contains(job.providerId)) return;
    if (!_organizeEnabled) return;
    // 已整理过且未回退：不重复移（账本是防重复的凭据）。
    if (await _organizeStore.hasActiveOrganized(job.itemKey)) return;
    final plan = panOrganizePlanFor(
      code: job.code,
      title: job.title,
      actresses: job.actresses,
      currentFolderId: job.fromFolderId,
      currentFolderName: job.fromFolderName,
    );
    if (plan.action == PanOrganizeAction.skip) return;
    if (plan.action == PanOrganizeAction.alreadyInPlace) {
      unawaited(
        _service.cache.markLocation(
          job.itemKey,
          job.fromFolderId,
          job.fromFolderPath,
        ),
      );
      return;
    }
    PanOrganizeMoveResult result;
    try {
      result = await _organizeMover!(
        providerId: job.providerId,
        fileId: job.fileId,
        anchorFolderId: plan.anchorFolderId,
        segments: plan.segments,
      );
    } catch (e) {
      result = PanOrganizeMoveResult(moved: false, reason: '移动失败：$e');
    }
    await _organizeStore.record(
      PanOrganizeRecord(
        itemKey: job.itemKey,
        providerId: job.providerId,
        fileId: job.fileId,
        name: job.name,
        fromFolderId: job.fromFolderId,
        fromFolderPath: job.fromFolderPath,
        toFolderId: result.targetFolderId,
        toFolderPath: result.targetFolderPath,
        ok: result.moved,
        reason: result.moved ? result.reason : '跳过：${result.reason}',
        atMs: _nowMs(),
      ),
    );
    if (result.moved) {
      // 移动后同步更新刮削记录的位置：海报墙凭记录组墙、
      // 点卡凭条目键直达，位置跟上新夹才对得上账。
      await _service.cache.markLocation(
        job.itemKey,
        result.targetFolderId,
        result.targetFolderPath,
      );
      organizeVersion.value++;
    }
    _emitProgress();
  }

  /// 回退一条整理：走引擎移回原夹，成功才销账并把记录
  /// 位置改回原位置；移不回去回 false、账本保留（文件仍
  /// 在媒体库里可人工移回）。
  Future<bool> restoreOrganized(String itemKey) async {
    PanOrganizeRecord? target;
    for (final record in await _organizeStore.all()) {
      if (record.itemKey == itemKey && record.ok && !record.restored) {
        target = record;
      }
    }
    if (target == null) return false;
    final restorer = _organizeRestorer;
    if (restorer == null) return false;
    var moved = false;
    try {
      moved = await restorer(
        providerId: target.providerId,
        fileId: target.fileId,
        targetFolderId: target.fromFolderId,
      );
    } catch (_) {
      moved = false;
    }
    if (!moved) return false;
    await _organizeStore.markRestored(itemKey);
    await _service.cache.markLocation(
      itemKey,
      target.fromFolderId,
      target.fromFolderPath,
    );
    organizeVersion.value++;
    return true;
  }

  // -------------------------------------------------------------------------
  // 记账
  // -------------------------------------------------------------------------

  /// 落盘单飞合并（2026-12-15 多线程批）：发现流水线＋多
  /// 工人后 _persist 调用密度大增，旧口径每次都全量编码
  /// 待刮＋已办账（done 上限 4000 条）且可重叠跑。改为单
  /// 飞：写盘期间的新请求只记 dirty，写完再补一轮最新快
  /// 照；快照先拷贝，编码期间队列增删不串账。首写不延
  /// 迟，落盘时机口径不变。
  Future<void>? _persisting;
  var _persistDirty = false;

  Future<void> _persist() async {
    if (_persisting != null) {
      _persistDirty = true;
      return _persisting;
    }
    final run = () async {
      do {
        _persistDirty = false;
        try {
          await stateStore.save(
            pending: [..._pending],
            disposals: [..._disposals],
            organizes: [..._organizes],
            done: {..._doneFp},
          );
        } catch (_) {}
      } while (_persistDirty);
    }();
    _persisting = run;
    try {
      await run;
    } finally {
      if (identical(_persisting, run)) _persisting = null;
    }
  }

  void _emitProgress() {
    // 没勾选的盘不进进度：待刮留队暂停若还计数，进度条与
    // 前台保活会永远显在跑。重新勾上后计数自然回来。
    final providers = <String>{
      ..._loggedIn.where(_driveEnabled),
      ..._discoveredCount.keys.where(_driveEnabled),
      ..._scrapeDoneCount.keys.where(_driveEnabled),
      ..._rateLimited.where(_driveEnabled),
    };
    final map = <String, PanScrapeProviderProgress>{};
    for (final providerId in providers) {
      final pendingCount = _pending
          .where((job) => job.providerId == providerId)
          .length;
      final inFlightCount = _inFlight.values
          .where((job) => job.providerId == providerId)
          .length;
      final done = _scrapeDoneCount[providerId] ?? 0;
      map[providerId] = PanScrapeProviderProgress(
        providerId: providerId,
        discovering: _discovering.contains(providerId),
        discoveryCapped: _discoveryCapped[providerId] ?? false,
        discovered: _discoveredCount[providerId] ?? 0,
        scrapeDone: done,
        scrapeTotal: done + pendingCount + inFlightCount,
        disposing: _disposals
            .where((job) => job.providerId == providerId)
            .length,
        rateLimited: _rateLimited.contains(providerId),
        rateLimitedUntilMs: _rateLimitedUntilMs[providerId] ?? 0,
      );
    }
    progress.value = PanScrapeProgressSnapshot(map);
  }
}

/// 生产装配：引擎单例当列取/移动，设置档当服务参数，与多
/// 媒体页共用同一份缓存实例。启动点＝多媒体页首次打开
/// （登录中心从多媒体页进出，登录集合变化由页的
/// [_syncDrives] 同路通知 [onLoggedInProviders]）；进程被杀
/// 后靠 [PanScrapeAutoQueue.restore] 落盘续跑。
class PanScrapeAutoBootstrap {
  PanScrapeAutoBootstrap._();

  static Future<PanScrapeAutoQueue>? _starting;
  static PanScrapeAutoQueue? _queue;
  static Timer? _tickTimer;
  static PanScrapeForegroundBridge _foreground =
      MethodChannelPanScrapeForegroundBridge();
  static bool _foregroundRunning = false;
  static void Function()? _progressListener;

  static PanScrapeAutoQueue? get queueOrNull => _queue;

  /// 刮削进度镜像（12.89 顶栏旋转进度钮订阅）：队列未建时
  /// 为空快照，按钮静止显示刮削入口；_syncForeground 每次
  /// 同步前台服务时一并镜像，后台刮削一样转。
  static final progressListenable = ValueNotifier<PanScrapeProgressSnapshot>(
    const PanScrapeProgressSnapshot({}),
  );

  /// 页内补刮进度（多媒体页 _enrichAll）：后台队列没开
  /// （autoScrape 关）时页内照样在刮，右上角圆圈此前只认
  /// 队列快照、刮着也不转（2027-01-01 用户令右上角应有
  /// 圆圈在转）。null＝页内没在刮。
  static final pageScrapeProgress = ValueNotifier<({int done, int total})?>(
    null,
  );

  /// 后台刮削前台服务是否在跑（进度视图显示用）。
  static bool get foregroundRunning => _foregroundRunning;

  static Future<PanScrapeAutoQueue> start() => _starting ??= _start();

  /// 设置页「启动刮削」开关打开时调：确保队列已启动，再发
  /// 起全量重刮。队列启动本身不挡设置页（失败静默，开关状
  /// 态已落盘，下次进网盘页起轮时再跑；开关没开则
  /// [PanScrapeAutoQueue.requestRescrape] 自身是空操作）。
  static Future<void> startScrape() async {
    try {
      final queue = await start();
      queue.requestRescrape();
      _syncForeground(queue);
    } catch (_) {}
  }

  /// 应用启动时调：刮削开关开着才装配队列续刮（进程被杀后
  /// 重进不用先进网盘页）；关着什么都不做。
  static Future<void> startIfEnabled() async {
    try {
      final settings = await PanScrapeSettingsStore().load();
      if (!settings.autoScrape) return;
      await start();
    } catch (_) {}
  }

  /// 前台服务同步：开关开且队列有活（含限流退避等待）→
  /// 常驻通知保活不撤，退避到点定时器在进程里自动续跑；
  /// 刮完 → 完成通知撤服务；关开关 → 直接撤。
  static void _syncForeground(PanScrapeAutoQueue queue) {
    final settings = queue.service.settings;
    final snapshot = queue.progress.value;
    progressListenable.value = snapshot;
    final aggregate = snapshot.aggregate;
    // 限流退避等待也算在跑：保活不撤，否则进程被回收、
    // 退避到点没人续跑，刮削就真自动停了（12.117 定根）。
    final anyRunning = snapshot.byProvider.values.any((p) => p.active);
    final running = settings.autoScrape && anyRunning;
    if (running) {
      final text = aggregate.rateLimited && !aggregate.discovering
          ? '请求太频繁，稍后自动继续刮削'
          : aggregate.discovering
          ? '正在发现网盘视频，已发现 ${aggregate.discovered} 条'
          : '已刮 ${aggregate.scrapeDone}/${aggregate.scrapeTotal}';
      final fraction = aggregate.scrapeTotal > 0
          ? aggregate.scrapeDone / aggregate.scrapeTotal
          : -1.0;
      if (!_foregroundRunning) {
        _foregroundRunning = true;
        unawaited(_foreground.start(text));
      } else {
        unawaited(_foreground.update(text, fraction));
      }
      return;
    }
    if (!_foregroundRunning) return;
    _foregroundRunning = false;
    if (!settings.autoScrape) {
      unawaited(_foreground.stop(success: true, text: '刮削开关已关闭'));
    } else {
      unawaited(
        _foreground.stop(
          success: true,
          text: '共刮 ${aggregate.scrapeDone} 条，结果已保存',
        ),
      );
    }
  }

  /// 测试复位：停 30 秒定时器、清单例（下次 start 重建）。
  /// 与 ProxySettingsStore.resetForTest 同款口径——泵了真实
  /// 主体的用例收尾时调，否则定时器残留报 postTest。轮内
  /// 在途任务不受它管（测试里没登录盘时起不了轮）。
  static void resetForTest() {
    _tickTimer?.cancel();
    _tickTimer = null;
    final listener = _progressListener;
    if (listener != null) _queue?.progress.removeListener(listener);
    _progressListener = null;
    if (_foregroundRunning) {
      _foregroundRunning = false;
      unawaited(_foreground.stop(success: true, text: '刮削已停止'));
    }
    _queue = null;
    _starting = null;
    progressListenable.value = const PanScrapeProgressSnapshot({});
    pageScrapeProgress.value = null;
  }

  /// 测试注入前台服务桥（断言启停口径，不碰真通道）。
  static void setForegroundBridgeForTest(PanScrapeForegroundBridge bridge) {
    _foreground = bridge;
  }

  static Future<PanScrapeAutoQueue> _start() async {
    final engine = await CloudDriveFactory.engine();
    var settings = PanScrapeDefaults.settings;
    try {
      settings = await PanScrapeSettingsStore().load();
    } catch (_) {
      // 读不到用出厂默认档，队列是后台补数、不挡任何界面。
    }
    final cache = PanScrapeAutoQueue.sharedCacheFor(settings);
    final queue = PanScrapeAutoQueue(
      service: await _buildService(settings, cache),
      lister: (providerId, folderId, page) =>
          engine.listDriveFolderFiles(providerId, folderId, page),
      rootFolderIdOf: engine.driveRootFolderId,
      disposalStore: PanAdDisposalPrefsStore(),
      stateStore: PanAutoQueuePrefsStore(),
      adMover: ({required providerId, required fileId}) async {
        final executor = EnginePanDriveMoveExecutor(
          engineProvider: CloudDriveFactory.engine,
        );
        return executor.moveToCategoryFolder(
          providerId: providerId,
          itemId: fileId,
          folderName: panAdFolderName,
        );
      },
      adRestorer:
          ({
            required providerId,
            required fileId,
            required targetFolderId,
          }) async {
            final resolved = await CloudDriveFactory.engine();
            final result = await resolved.moveDriveFileToFolderById(
              providerId: providerId,
              fileId: fileId,
              targetFolderId: targetFolderId,
            );
            return result.moved;
          },
      organizeMover:
          ({
            required providerId,
            required fileId,
            required anchorFolderId,
            required segments,
          }) async {
            final resolved = await CloudDriveFactory.engine();
            final result = await resolved.organizeMoveToFolderPath(
              providerId: providerId,
              fileId: fileId,
              anchorFolderId: anchorFolderId,
              segments: segments,
            );
            return PanOrganizeMoveResult(
              moved: result.moved,
              targetFolderId: result.targetFolderId,
              targetFolderPath: result.targetFolderPath,
              reason: result.reason,
            );
          },
      organizeStore: PanOrganizePrefsStore(),
      organizeRestorer:
          ({
            required providerId,
            required fileId,
            required targetFolderId,
          }) async {
            final resolved = await CloudDriveFactory.engine();
            final result = await resolved.moveDriveFileToFolderById(
              providerId: providerId,
              fileId: fileId,
              targetFolderId: targetFolderId,
            );
            return result.moved;
          },
      organizeEnabled: settings.autoOrganize,
      concurrency: settings.concurrency,
    );
    engine.onFolderPageRefreshed = (providerId, folderId, newFiles) {
      queue.offerRefreshedFiles(providerId, folderId, newFiles);
    };
    _queue = queue;
    void listener() => _syncForeground(queue);
    _progressListener = listener;
    queue.progress.addListener(listener);
    await queue.restore();
    queue.onLoggedInProviders(engine.loggedInDriveIds().toSet());
    _syncForeground(queue);
    // 退避到点的任务靠定时器催泵（30 秒一档，队列空转无开销）。
    // 掉队／撞顶的活没轮可续时同档起新轮自愈，不用等用户回页。
    _tickTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
      // 听书中不泵刮削队列（三报仍重启）：30 秒一泵的网络/
      // 解图峰值叠在听书上；会话结束下一拍自动续泵。
      if (ListeningSession.instance.active) return;
      queue.pumpNow();
      queue.resumeUnfinished();
    });
    return queue;
  }

  /// 设置变更后重建队列服务（与多媒体页换服务同口径：缓存
  /// 实例不变、限速账随服务重建——页面服务本来也这样）。
  static Future<void> reloadSettings(PanScrapeSettings settings) async {
    final queue = _queue;
    if (queue == null) return;
    queue.setOrganizeEnabled(settings.autoOrganize);
    queue.reloadSettings(
      await _buildService(
        settings,
        PanScrapeAutoQueue.sharedCacheFor(settings),
      ),
    );
    // 开关重开后立刻续跑（待刮的泵起来、掉队的起新轮），
    // 不用等 30 秒定时器或回页；关着时两调用都是空操作。
    queue.pumpNow();
    queue.resumeUnfinished();
    _syncForeground(queue);
  }

  static Future<PanScrapeService> _buildService(
    PanScrapeSettings settings,
    PanScrapeCache cache,
  ) async {
    var tmdbConfig = const TmdbConfig();
    try {
      tmdbConfig = await TmdbConfig.load();
    } catch (_) {}
    final deps = PanScrapeDeps(tmdbConfig: tmdbConfig);
    final gfriends = PanGfriendsAvatarSource();
    return PanScrapeService(
      settings: settings,
      deps: deps,
      cache: cache,
      avatarFiller: (name) => gfriends.avatarFor(name, deps),
    );
  }
}
