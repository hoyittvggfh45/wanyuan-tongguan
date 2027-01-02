import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../auth/tg_group_auth.dart';
import '../services/fxp/plugin_market_store.dart';
import '../services/import_debug_log.dart';
import '../services/listening_session.dart';
import '../services/site_library.dart';
import 'actress_db_import.dart';
import 'actress_db_remote.dart';
import 'actress_db_package.dart';
import 'actress_db_source.dart';
import 'import_job_service.dart';

/// 女优库数据库在线导入（2026-12-05 用户令：各壳按凡人口径
/// 对齐）：官方瘦身库打成 data 数据包上架插件仓库（与插件市
/// 场同一份 index.json），数据库管理页点「在线导入」→ 后台
/// 下载 → sha256 校验 → 流式抽出库文件 → 汇入现行统一导入
/// 分发（[UnifiedImportDispatch]，与手动选文件导入同一条链、
/// 同一套校验、同一个导入库槽、同一本激活账），导完演员库
/// 即刻可用。
///
/// 任务本体走 [ImportJobService] 进程级单例：与手动导入同
/// 一台后台任务机——关窗、切页、退到后台都不中断，完成有
/// 前台服务提示，失败/取消不伤现行库（下载只写临时文件、
/// 校验不过直接删；导入尾段本身是先验后换）。
///
/// 「边下边导」口径说清：二进制库文件下完才能开（半截即
/// 损坏），不做真流式写入；用户体感就是点一下、进度走完、
/// 库已在位。
///
/// 范围硬线（与凡人 2026-12-03 划界一致）：本路只管官方瘦
/// 身库这一条分发，落账只进「导入库」槽；本地挂载的外部库
/// （mounted_library 那套）一字不碰。

/// 仓库索引里数据库包的一条（管理页在线行要展示与发起的
/// 全部字段；url 已按索引地址 resolve 成绝对地址）。
class ActressDbOnlineEntry {
  const ActressDbOnlineEntry({
    required this.name,
    required this.version,
    required this.url,
    required this.sha256,
    required this.size,
  });

  final String name;
  final String version;
  final Uri url;

  /// 索引登记的整包 sha256（小写；缺登记时为空串＝不验整包，
  /// 载荷段哈希在抽取时照验）。
  final String sha256;

  /// 索引登记的整包字节数（0＝未登记，不验大小）。
  final int size;

  /// 市场条目 → 在线条目：相对地址以索引地址为基 resolve
  /// （与市场下载同一口径）。
  factory ActressDbOnlineEntry.fromMarket(MarketPluginEntry entry) {
    final base = Uri.parse(kPluginMarketIndexUrl);
    return ActressDbOnlineEntry(
      name: entry.name,
      version: entry.version,
      url: base.resolve(entry.url),
      sha256: entry.sha256,
      size: entry.size,
    );
  }
}

/// 下载字节流提供者（测试注入假流；生产走 HTTP 流式下载）。
typedef DbPackageChunkFetcher = Stream<List<int>> Function(Uri uri);

/// 在线数据库自动加载结果（2026-12-15 用户令：演员库加载
/// 在线数据库、不用导入）。
enum ActressDbOnlineAutoOutcome {
  /// 当前已是在线最新版。
  alreadyCurrent,

  /// 当前是用户自己导入的库：不自动覆盖。
  customKept,

  /// 没库 → 已自动下载激活。
  loaded,

  /// 在线版库有新版 → 已自动更新。
  updated,

  /// 仓库里没有数据库包。
  unavailable,

  /// 版本/鉴权门挡住。
  blocked,

  /// 下载/激活失败，现有库没变。
  failed,

  /// 已有导入任务在跑，本轮不重复发起。
  busy,

  /// 远程读取模式：不自动加载整包，查询走远程分片。
  remoteOnly,
}

class ActressDbOnlineAutoResult {
  const ActressDbOnlineAutoResult(
    this.outcome, {
    this.message = '',
    this.version = '',
  });

  final ActressDbOnlineAutoOutcome outcome;
  final String message;
  final String version;

  bool get changed =>
      outcome == ActressDbOnlineAutoOutcome.loaded ||
      outcome == ActressDbOnlineAutoOutcome.updated;
}

/// 自动加载发起口（测试注入；生产走 [ActressDbMarketImport.start]，
/// 它在任务落终局后才返回，这里把终局一并带回）。
typedef ActressDbOnlineAutoStarter =
    Future<({bool started, bool ok, String? error})> Function(
      ActressDbOnlineEntry entry,
    );

/// 演员库在线数据库自动加载：进演员库即调 [ensure]——
/// 没可用库就自动下载官方在线包并激活，用户不用去数据库
/// 管理点导入；当前库本就是在线版（版号带 slim3）且仓库
/// 有更新版时自动更新；用户自己导入的库永不自动覆盖（想
/// 换在线版仍可去管理页点在线导入）。下载/校验/激活全走
/// 既有在线导入链（同一任务机、同一导入槽、失败不伤现库），
/// 本类只做「要不要下」的判定与单飞/节流。
class ActressDbOnlineAutoLoad {
  ActressDbOnlineAutoLoad._();

  static Future<ActressDbOnlineAutoResult>? _inFlight;
  static DateTime? _lastCheckedAt;
  static String _lastCheckedVersion = '';
  static DateTime? _lastFailedAt;

  /// 在线版判定（旧口径兼容）：官方瘦身库版号恒带 slim3。
  /// 批1起主判定走激活记录 origin（见
  /// [ActressDbActivation.isOnlineManaged]），本函数只
  /// 留作旧记录/测试兼容，手动 slim3 不再靠它顶替。
  static bool isOnlineManagedVersion(String version) =>
      version.contains('slim3') || yykVersionNumber(version) != null;

  /// yyk 版号（2027-01-02 用户令改名：官方库文件 yyk.sql、
  /// 版号 v1/v2 递增）：认整串 v<数字>，回数字；非此形态
  /// 回 null。v10 必须大于 v2，字典序做不到，故数值比。
  static int? yykVersionNumber(String version) {
    final m = RegExp(r'^v(\d+)$').firstMatch(version.trim());
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// 版号比较：yyk vN 数值比，且 vN 恒新于旧长版号（改名
  /// 迁移后第一版 v1 就要能顶掉现行长版号）；旧长版号之间
  /// 字典序（前缀延伸即更新，实测现行各版成立）。
  static int compareDbVersions(String a, String b) {
    final av = yykVersionNumber(a);
    final bv = yykVersionNumber(b);
    if (av != null && bv != null) return av.compareTo(bv);
    if (av != null) return 1;
    if (bv != null) return -1;
    return a.compareTo(b);
  }

  static bool isNewerVersion(String online, String current) =>
      online.isNotEmpty && compareDbVersions(online, current) > 0;

  /// 测试清节流/单飞状态。
  @visibleForTesting
  static void resetForTest() {
    _inFlight = null;
    _lastCheckedAt = null;
    _lastCheckedVersion = '';
    _lastFailedAt = null;
  }

  static Future<ActressDbOnlineAutoResult> ensure({
    bool force = false,
    bool overrideCustom = false,
    ActressDbSource? source,
    Future<ActressDbOnlineEntry?> Function()? entryLoader,
    ActressDbOnlineAutoStarter? starter,
    DateTime Function()? now,
    Future<ActressDbAccessMode> Function()? modeLoader,
  }) {
    final running = _inFlight;
    if (running != null) return running;
    final future = _ensure(
      force: force,
      overrideCustom: overrideCustom,
      source: source ?? ActressDbSource.instance,
      entryLoader: entryLoader ?? ActressDbMarketImport.loadOnlineEntry,
      starter: starter ?? _defaultStarter,
      now: now ?? DateTime.now,
      modeLoader: modeLoader ?? ActressDbAccessModeStore.load,
    );
    _inFlight = future;
    return future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    });
  }

  static Future<({bool started, bool ok, String? error})> _defaultStarter(
    ActressDbOnlineEntry entry,
  ) async {
    final service = ImportJobService.instance;
    if (service.isRunning) return (started: false, ok: false, error: null);
    service.clearCancel();
    final started = await ActressDbMarketImport.start(entry: entry);
    if (!started) return (started: false, ok: false, error: null);
    final state = service.state.value;
    return (
      started: true,
      ok: state.phase == ImportJobPhase.succeeded,
      error: state.error,
    );
  }

  static Future<ActressDbOnlineAutoResult> _ensure({
    required bool force,
    bool overrideCustom = false,
    required ActressDbSource source,
    required Future<ActressDbOnlineEntry?> Function() entryLoader,
    required ActressDbOnlineAutoStarter starter,
    required DateTime Function() now,
    required Future<ActressDbAccessMode> Function() modeLoader,
  }) async {
    // 听书会话在场不自动下 145MB 整包（三报仍重启）：进演员
    // 库触发的自动更新若与听书重叠，下载+解包+激活的峰值
    // 足以把进程推过查杀线；下次进演员库再查，手动导入不受限。
    if (!force && ListeningSession.instance.active) {
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.busy,
        message: '听书中，在线数据库更新延后',
      );
    }
    final mode = await modeLoader();
    // 双路：远程读取模式不自动加载整包（手动在线导入仍可用）。
    if (!mode.allowsAutoLoad) {
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.remoteOnly,
        message: '远程读取模式：不加载整包，查询只拉命中的分片',
      );
    }
    final status = await source.status();
    final currentVersion = status.activation?.libraryVersion ?? '';
    final hasLibrary = status.hasUsableLibrary;
    // origin 判据（批1）：自导入不自动覆盖；但不再静默——
    // 先查在线版，有新版明确提示并给一键更新口（2027-01-02
    // 用户报合并了数据库没自动更新：自导入状态下旧逻辑直接
    // 返回、界面无声无息，用户以为自动更新坏了）。
    // 远程秒开（2027-01-02 用户令：别人远程加载不用走
    // 进度秒开）：自动模式没本地库不后台下整包，名单走
    // 远程分片/缓存直接出；整包只在加载模式或手动更新
    // （force）时下。有本地库走下方静默增量同步。
    if (!force && mode == ActressDbAccessMode.auto && !hasLibrary) {
      unawaited(ActressDbRemoteClient.instance.warmUp());
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.remoteOnly,
        message: '',
      );
    }
    final customKept =
        hasLibrary &&
        !overrideCustom &&
        !(status.activation?.isOnlineManaged ?? false);
    final at = now();
    if (!force && hasLibrary) {
      // 节流 15 分钟（原 6 小时：合并推送后几小时内进演员
      // 库都不查，是「没自动更新」主因之一；索引拉取有缓存
      // 兜底，15 分钟一查成本可控）。
      final last = _lastCheckedAt;
      if (last != null &&
          _lastCheckedVersion == currentVersion &&
          at.difference(last) < const Duration(minutes: 5)) {
        return ActressDbOnlineAutoResult(
          ActressDbOnlineAutoOutcome.alreadyCurrent,
          version: currentVersion,
        );
      }
    }
    if (!force && !hasLibrary) {
      // 没库且刚失败过：2 分钟内不重试，免得进出页面反复下。
      final failed = _lastFailedAt;
      if (failed != null &&
          at.difference(failed) < const Duration(minutes: 2)) {
        return const ActressDbOnlineAutoResult(
          ActressDbOnlineAutoOutcome.failed,
          message: '在线数据库刚加载失败，稍后进演员库会自动重试',
        );
      }
    }
    final ActressDbOnlineEntry? entry;
    try {
      entry = await entryLoader().timeout(const Duration(seconds: 60));
    } on StateError catch (e) {
      return ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.blocked,
        message: e.message,
      );
    } catch (_) {
      _lastFailedAt = at;
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.failed,
        message: '在线数据库信息没读到，检查网络后进演员库会自动重试',
      );
    }
    if (entry == null) {
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.unavailable,
        message: '仓库里暂时没有在线数据库包',
      );
    }
    if (hasLibrary && !isNewerVersion(entry.version, currentVersion)) {
      _lastCheckedAt = at;
      _lastCheckedVersion = currentVersion;
      return ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.alreadyCurrent,
        version: currentVersion,
      );
    }
    if (customKept) {
      return ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.customKept,
        message: '在线数据库有新版 ${entry.version}，你当前是自己导入的库，点更新换成在线版',
        version: entry.version,
      );
    }
    // 五小时递增导入（2027-01-02 用户拍板）：有本地库且
    // 版号为 yyk vM、在线 vN 时，逐版拉增量包
    // yyk-v{k+1}-delta-from-v{k}.sql.gz（同 Release tag
    // actress-db-yyk-v{k+1}）秒级合并；任一版增量缺失/
    // 失败回落整包兜底。整包低频发布只作首装/兜底。
    var effectiveEntry = entry;
    final currentNum = yykVersionNumber(currentVersion);
    final targetNum = yykVersionNumber(entry.version);
    if (hasLibrary &&
        currentNum != null &&
        targetNum != null &&
        targetNum > currentNum) {
      var step = currentNum;
      var deltaOk = true;
      while (step < targetNum) {
        final next = step + 1;
        final deltaEntry = ActressDbOnlineEntry(
          name: '官方数据库增量包 v$next',
          version: 'v$next',
          url: Uri.parse(
            'https://github.com/hoyittvggfh45/fanren-apk-plugins/'
            'releases/download/actress-db-yyk-v$next/'
            'yyk-v$next-delta-from-v$step.sql.gz',
          ),
          sha256: '',
          size: 0,
        );
        try {
          final deltaOutcome = await starter(deltaEntry);
          if (!deltaOutcome.started || !deltaOutcome.ok) {
            deltaOk = false;
            break;
          }
        } catch (_) {
          deltaOk = false;
          break;
        }
        step = next;
      }
      if (deltaOk && step == targetNum) {
        _lastCheckedAt = at;
        _lastCheckedVersion = entry.version;
        _lastFailedAt = null;
        return ActressDbOnlineAutoResult(
          ActressDbOnlineAutoOutcome.updated,
          message: '在线数据库已增量更新到 ${entry.version}',
          version: entry.version,
        );
      }
      // 增量链断：已合并的步数不回滚（幂等）。自动模式
      // 不整包兜底走进度（远程秒开令）：本地旧库照常查、
      // 远程分片是新版，下轮增量再试；加载模式/手动
      // force 才整包补齐。
      if (!force && mode == ActressDbAccessMode.auto) {
        _lastCheckedAt = at;
        _lastCheckedVersion = currentVersion;
        return ActressDbOnlineAutoResult(
          ActressDbOnlineAutoOutcome.remoteOnly,
          message: '',
          version: currentVersion,
        );
      }
      effectiveEntry = entry;
    }
    if (!force && mode == ActressDbAccessMode.auto && hasLibrary) {
      // 自动模式只静默增量，整包更新不自动走进度；本地
      // 库可用、远程分片追新，手动更新可整包。
      _lastCheckedAt = at;
      _lastCheckedVersion = currentVersion;
      return ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.remoteOnly,
        message: '',
        version: currentVersion,
      );
    }
    final ({bool started, bool ok, String? error}) outcome;
    try {
      outcome = await starter(effectiveEntry);
    } on StateError catch (e) {
      return ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.blocked,
        message: e.message,
      );
    } catch (_) {
      _lastFailedAt = at;
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.failed,
        message: '在线数据库加载失败，现有数据库没变',
      );
    }
    if (!outcome.started) {
      return const ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.busy,
        message: '已有导入正在进行，导完演员库自动可用',
      );
    }
    if (!outcome.ok) {
      _lastFailedAt = at;
      return ActressDbOnlineAutoResult(
        ActressDbOnlineAutoOutcome.failed,
        message: outcome.error ?? '在线数据库加载失败，现有数据库没变',
      );
    }
    _lastCheckedAt = at;
    _lastCheckedVersion = entry.version;
    _lastFailedAt = null;
    return ActressDbOnlineAutoResult(
      hasLibrary
          ? ActressDbOnlineAutoOutcome.updated
          : ActressDbOnlineAutoOutcome.loaded,
      message: hasLibrary ? '在线数据库已更新到 ${entry.version}' : '在线数据库已加载',
      version: entry.version,
    );
  }
}

class _DbJobCancelled implements Exception {
  const _DbJobCancelled();
}

/// 服务端忽略 Range 回整包 200：调用方截断 .part 从头下。
class _RangeIgnored implements Exception {
  const _RangeIgnored();
}

/// FXPK 头里一条 data 载荷的定位（绝对偏移 + 长度 + 登记哈希）。
class _DataPayloadRef {
  const _DataPayloadRef({
    required this.offset,
    required this.length,
    required this.sha256,
  });

  final int offset;
  final int length;
  final String sha256;
}

/// sha256 增量喂入的接收端（与 site_library_bundle 同款小件）。
class _Sha256DigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) => _digest = data;

  @override
  void close() {}
}

class ActressDbMarketImport {
  ActressDbMarketImport._();

  /// 下载连接超时（2027-01-02 在线库卡十几分钟定根）：
  /// 此前 client.send 无超时，候选路连接挂住就无限死等，
  /// 状态条永不落终局、重试钮永不出现。连接 30 秒、
  /// 流空闲 90 秒（原 600 秒×5 路×3 轮最长拖数小时），
  /// 超时换下一路续传，全失败落终局回退本地库可用。
  static const downloadConnectTimeout = Duration(seconds: 30);
  static const downloadIdleTimeout = Duration(seconds: 90);

  /// 下载进度分数（封顶 0.8，余下留抽包/导入段）：
  /// 总量未知（分片 manifest 合成条目 size=0）回 0，
  /// 界面走不确定进度条，不假满也不假空。
  @visibleForTesting
  static double downloadFraction(int received, int total) =>
      total > 0 ? (received / total * 0.8).clamp(0, 0.8).toDouble() : 0;

  /// .part sidecar 是否认这份下载：新口径绑源地址（合成
  /// 条目 sha/size 皆空时旧口径恒不认、每路都删 .part
  /// 从头下，是卡死主因之一）；旧 sidecar 无 uri 时回落
  /// sha/size 绑定兼容。
  @visibleForTesting
  static bool partMetaMatches(
    Object? meta, {
    required String uri,
    required String sha256,
    required int size,
  }) {
    if (meta is! Map) return false;
    final metaUri = '${meta['uri'] ?? ''}';
    if (metaUri.isNotEmpty) return metaUri == uri;
    return '${meta['sha256'] ?? ''}' == sha256 &&
        (meta['size'] as num?)?.toInt() == size;
  }

  /// 测试注入鉴权放行与否（null = 走真鉴权状态）。
  static bool? authAllowedForTest;

  /// 在线库两道门（2026-12-12 用户令）：①绑最新版——旧版壳
  /// 不能在线导入/更新；②绑 TG 鉴权——未通过鉴权不能在线
  /// 导入/更新。两道都过才放行，挡住抛中文原因给界面。
  /// 本地导入/导出/已导入库使用不受影响。
  static Future<void> _checkGates() async {
    final blocked = PluginMarketStore.instance.blockedMessage;
    if (blocked.isNotEmpty) throw StateError(blocked);
    final bool allowed;
    try {
      allowed =
          authAllowedForTest ??
          await TgGroupAuth.instance
              .guardRuntime('actress_db_online')
              .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw StateError('鉴权检查超时，现有数据库照常可用，稍后进演员库会自动重试');
    }
    if (!allowed) {
      // 2026-12-16 用户令 app 内 tg 鉴权不要显示：报错文案不带 TG。
      throw StateError('未通过鉴权，不能在线导入/更新数据库');
    }
  }

  /// 工作目录名（应用支持目录下）：下载与抽取的临时文件都
  /// 落这里，任务结束清干净，不碰任何正式库文件。
  static const workDirName = 'db_market_import';

  /// 生产下载：HTTP 流式拉取（不整包进内存——80MB 级包走
  /// bodyBytes 会把整包驻留两份）。直连失败按市场同一组加
  /// 速前缀重试（只在还没吐出任何字节时换下一路，半截流
  /// 失败直接整单失败）。状态码不对直接中文失败。
  /// 下载候选路：签名直链优先，其后索引公开地址与加速
  /// 前缀。任一路下载内容与索引登记 size/sha 对不上（签名
  /// 链指向旧包、加速路缓存旧包）或中途断流，整路作废换
  /// 下一路重下，不再一错到底（2027-01-02 用户反馈在线库
  /// 无法导入：签名链旧包 sha 不符直接整单失败）。
  static Future<List<String>> _candidateUrls(Uri uri) async {
    String? signedUrl;
    // 官方包改名 yyk-vN.sql 后签名链仍按服务端 actress_db.exe
    // 取（服务端同步同内容时 sha 对得上；对不上逐路重试落
    // 公开地址）。
    if (uri.path.endsWith('actress_db.exe') ||
        RegExp(r'yyk-v\d+\.sql$').hasMatch(uri.path)) {
      try {
        signedUrl = await TgGroupAuth.instance
            .dbFileUrl('actress_db.exe')
            .timeout(const Duration(seconds: 15));
      } catch (_) {}
    }
    return <String>[
      if (signedUrl != null) signedUrl,
      uri.toString(),
      for (final proxy in kPluginMarketProxies) '$proxy$uri',
    ];
  }

  static Stream<List<int>> _httpChunksFrom(
    String candidate, {
    int resumeFrom = 0,
    void Function(int total)? onTotal,
  }) async* {
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(candidate));
      if (resumeFrom > 0) {
        request.headers['Range'] = 'bytes=$resumeFrom-';
      }
      final response = await client
          .send(request)
          .timeout(downloadConnectTimeout);
      final contentLength = response.contentLength;
      if (contentLength != null && contentLength > 0) {
        onTotal?.call(resumeFrom + contentLength);
      }
      if (resumeFrom > 0 && response.statusCode == 200) {
        throw const _RangeIgnored();
      }
      if (resumeFrom > 0 && response.statusCode == 416) {
        // .part 已下满（合成条目 size=0 判不出）：当下完
        // 走载荷哈希校验，错包抽包段会拒并清临时件。
        return;
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw FormatException(
          '数据库包下载失败（HTTP ${response.statusCode}），现有数据库没变',
        );
      }
      yield* response.stream;
    } finally {
      client.close();
    }
  }

  static Stream<List<int>> _httpChunks(Uri uri) async* {
    Object? lastError;
    for (final candidate in await _candidateUrls(uri)) {
      var yielded = false;
      try {
        await for (final chunk in _httpChunksFrom(candidate)) {
          yielded = true;
          yield chunk;
        }
        return;
      } catch (e) {
        if (yielded) rethrow;
        lastError = e;
      }
    }
    throw lastError ?? const FormatException('数据库包下载失败，现有数据库没变');
  }

  /// 在线条目装载（数据库管理页「在线数据库」行用）：拉仓
  /// 库索引（与插件市场同一份、同一缓存与加速口径）、按包
  /// id 找数据库包条目；仓库里没这一条回 null（页面给中文
  /// 提示）。网络失败抛给调用方接住给提示，本地导入不受
  /// 影响。
  static Future<ActressDbOnlineEntry?> loadOnlineEntry({
    Future<List<MarketPluginEntry>> Function()? entriesLoader,
    Future<String> Function()? remoteVersionLoader,
  }) async {
    final entries =
        await (entriesLoader ??
            () => PluginMarketStore.instance.load(refresh: true))();
    await _checkGates();
    ActressDbOnlineEntry? found;
    for (final entry in entries) {
      if (entry.pluginId == ActressDbPackage.packageId) {
        found = ActressDbOnlineEntry.fromMarket(entry);
        break;
      }
    }
    // 远程分片 manifest 交叉核对（2027-01-02 用户截图定根：
    // 分片已 v4、官方包还显 v1「当前就是这一版」）：index
    // updatedAt 只有日期粒度，同日 v1→v4 多次推送时加速/
    // CDN 回旧索引判不出旧，首路成功即接受，版号比较拿
    // v1 比本地 v1 误判已最新，自动更新永不触发。分片
    // manifest 与整包同批发布、版号同源，它更新就以它为
    // 准：按 yyk 命名规律合成下载条目（Release tag
    // actress-db-yyk-vN / 资产 yyk-vN.sql），整包 sha 缺登
    // 记时抽载荷段哈希照验，不下错包。manifest 读不到不
    // 挡原路。测试注入 entriesLoader 时不打网络，除非同
    // 时注入 remoteVersionLoader。
    if (entriesLoader == null || remoteVersionLoader != null) {
      try {
        final remoteVersion = await (remoteVersionLoader ??
            () async =>
                (await ActressDbRemoteClient.instance
                        .manifest()
                        .timeout(const Duration(seconds: 20)))
                    .version)();
        if (ActressDbOnlineAutoLoad.yykVersionNumber(remoteVersion) !=
                null &&
            (found == null ||
                ActressDbOnlineAutoLoad.isNewerVersion(
                  remoteVersion,
                  found.version,
                ))) {
          return ActressDbOnlineEntry(
            name: found?.name ?? '官方数据库包',
            version: remoteVersion,
            url: Uri.parse(
              'https://github.com/hoyittvggfh45/fanren-apk-plugins/'
              'releases/download/actress-db-yyk-$remoteVersion/'
              'yyk-$remoteVersion.sql',
            ),
            sha256: '',
            size: 0,
          );
        }
      } catch (_) {
        // 分片清单读不到：回落 index 条目，原路照常。
      }
    }
    return found;
  }

  /// 发起一次在线下载导入任务。已在跑（任何导入任务）时
  /// [ImportJobService.start] 回 false、状态机不动，调用方
  /// 看现有任务进度即可。本 future 在任务落终局时才完成，
  /// 界面侧 unawaited 发起、靠状态订阅看进度。
  static Future<bool> start({
    required ActressDbOnlineEntry entry,
    ImportJobService? jobService,
    UnifiedImportDispatch? dispatch,
    DbPackageChunkFetcher? chunkFetcher,
    Future<Directory> Function()? workDirectoryProvider,
  }) async {
    await _checkGates();
    final service = jobService ?? ImportJobService.instance;
    final effectiveDispatch =
        dispatch ??
        UnifiedImportDispatch(
          source: ActressDbSource.instance,
          importService: ActressDbImportService(
            source: ActressDbSource.instance,
          ),
          siteLibrary: SiteLibraryService.instance,
        );
    return service.start(
      sourceName: entry.name,
      runner: (onProgress, isCancelled) => _run(
        sourceName: entry.name,
        sourceUri: entry.url,
        expectedSha256: entry.sha256,
        expectedSize: entry.size,
        dispatch: effectiveDispatch,
        chunkFetcher: chunkFetcher,
        useCandidateRetry: chunkFetcher == null,
        workDirectoryProvider:
            workDirectoryProvider ?? getApplicationSupportDirectory,
        onProgress: onProgress,
        isCancelled: isCancelled,
      ),
    );
  }

  static Future<ImportJobOutcome> _run({
    required String sourceName,
    required Uri sourceUri,
    required String expectedSha256,
    required int expectedSize,
    required UnifiedImportDispatch dispatch,
    required DbPackageChunkFetcher? chunkFetcher,
    bool useCandidateRetry = false,
    required Future<Directory> Function() workDirectoryProvider,
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
  }) async {
    final support = await workDirectoryProvider();
    final workDir = Directory('${support.path}/$workDirName');
    await workDir.create(recursive: true);
    final partFile = File('${workDir.path}/package.part');
    final packageFile = File('${workDir.path}/package.exe');
    final payloadFile = File(
      '${workDir.path}/${ActressDbPackage.payloadFileName}',
    );
    // 断点续传（2027-01-02 用户令：切后台/去其他软件界面
    // 不要中断导入）：.part 与登记 sha/size 绑定的 sidecar
    // 一起保留，断流/切后台被暂停/进程被杀后下一轮从已下
    // 字节续，不再整包重下；登记对不上（换版了）才清掉。
    final partMetaFile = File('${partFile.path}.meta');
    var keepPartForResume = false;
    for (final file in [packageFile, payloadFile]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    Future<int> resumableBytes() async {
      try {
        if (!await partFile.exists() || !await partMetaFile.exists()) {
          return 0;
        }
        final meta = jsonDecode(await partMetaFile.readAsString());
        if (!partMetaMatches(
          meta,
          uri: sourceUri.toString(),
          sha256: expectedSha256,
          size: expectedSize,
        )) {
          return 0;
        }
        final length = await partFile.length();
        if (length <= 0) return 0;
        // 合成条目 size=0 也认续传；已下满（进程在改名
        // 前被杀）回全长，下载段跳过流直接验哈希。
        return (expectedSize == 0 || length <= expectedSize) ? length : 0;
      } catch (_) {
        return 0;
      }
    }

    Future<void> writePartMeta() async {
      try {
        await partMetaFile.writeAsString(
          jsonEncode({
            'uri': sourceUri.toString(),
            'sha256': expectedSha256,
            'size': expectedSize,
          }),
        );
      } catch (_) {}
    }

    Future<void> discardPart() async {
      for (final file in [partFile, partMetaFile]) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }

    try {
      // ---- 1) 流式下载（边下边算 sha256，下完即验） ----
      // 逐候选重试＋断点续传：某路断流保留 .part，下一路
      // 带 Range 续下；内容与登记不符（旧包）整份作废重下。
      // 注入的测试 fetcher 只跑一遍、不续传。
      final candidates = useCandidateRetry
          ? await _candidateUrls(sourceUri)
          : const <String>[''];
      Object? lastDownloadError;
      var downloaded = false;
      // 切后台硬要求（2027-01-02 实测：切到别的 App 再回来
      // 导入从头开始）：断流不判死，候选路轮询重试 3 轮、
      // 每轮靠 .part 断点续传接续进度，进程活着就一直下；
      // 进程被系统杀掉时 .part+sidecar 落盘保留，回前台
      // ensure 触发后从已下字节续，不重来。
      for (var round = 0; round < 3 && !downloaded; round++) {
        if (round > 0) {
          await Future<void>.delayed(Duration(seconds: 5 * round));
          if (isCancelled()) throw const _DbJobCancelled();
        }
      for (final candidate in candidates) {
        var resumeFrom = useCandidateRetry ? await resumableBytes() : 0;
        if (resumeFrom == 0) await discardPart();
        // Range 被忽略时同候选截断重跑一次。
        for (var attempt = 0; attempt < 2; attempt++) {
          // 每路独立判成败：上一路的错误不能串到这一路
          // （size=0 合成条目下串错会让后续成功路也被
          // 判失败、五路三轮全废，状态条卡十几分钟）。
          lastDownloadError = null;
          onProgress(
            ImportJobProgress(
              kind: 'download',
              phaseLabel: resumeFrom > 0 ? '正在续传数据库' : '正在下载数据库',
              statements: resumeFrom,
              fraction: downloadFraction(resumeFrom, expectedSize),
            ),
          );
          var total = expectedSize;
          var received = resumeFrom;
          var lastDownloadReported = resumeFrom;
          final hashSink = _Sha256DigestSink();
          final hashInput = sha256.startChunkedConversion(hashSink);
          if (resumeFrom > 0) {
            await for (final chunk in partFile.openRead()) {
              hashInput.add(chunk);
            }
          }
          await writePartMeta();
          // 逐块 await 落盘（背压）：IOSink.add 不等落盘
          // 438MB 整包堆内存队列，低内存机被杀/假进度。
          final out = await partFile.open(
            mode: resumeFrom > 0 ? FileMode.append : FileMode.write,
          );
          var rangeIgnored = false;
          try {
            final alreadyComplete =
                expectedSize > 0 && resumeFrom >= expectedSize;
            final stream = alreadyComplete
                ? const Stream<List<int>>.empty()
                : useCandidateRetry
                ? _httpChunksFrom(
                    candidate,
                    resumeFrom: resumeFrom,
                    onTotal: (t) {
                      if (total == 0) total = t;
                    },
                  )
                : chunkFetcher!(sourceUri);
            await for (final chunk in stream.timeout(downloadIdleTimeout)) {
              if (isCancelled()) throw const _DbJobCancelled();
              await out.writeFrom(chunk);
              hashInput.add(chunk);
              received += chunk.length;
              if (total > 0 && received > total) {
                throw const FormatException(
                  '下载内容与登记大小对不上，现有数据库没变',
                );
              }
              if (received - lastDownloadReported >= 4 * 1024 * 1024) {
                lastDownloadReported = received;
                onProgress(
                  ImportJobProgress(
                    kind: 'download',
                    phaseLabel: '正在下载数据库',
                    statements: received,
                    fraction: downloadFraction(received, total),
                  ),
                );
              }
            }
          } on _RangeIgnored {
            rangeIgnored = true;
          } catch (e) {
            if (e is _DbJobCancelled) rethrow;
            lastDownloadError = e;
          } finally {
            await out.close();
          }
          if (rangeIgnored) {
            await discardPart();
            resumeFrom = 0;
            continue;
          }
          if (lastDownloadError != null &&
              (total == 0 || received < total) &&
              useCandidateRetry) {
            // 断流：保留 .part，换下一路续传；全失败也保留，
            // 下次进演员库/点导入接着下。
            keepPartForResume = received > 0;
            break;
          }
          if (isCancelled()) throw const _DbJobCancelled();
          hashInput.close();
          final digest = hashSink.digest.toString();
          if (total > 0 && received != total) {
            lastDownloadError = const FormatException(
              '数据库包没下完整，现有数据库没变，可以稍后重试',
            );
            keepPartForResume = received > 0 && received < total;
            break;
          }
          if (expectedSha256.isNotEmpty && digest != expectedSha256) {
            // 整份下完但内容不对（旧包/错包）：.part 有毒，
            // 作废后换下一路从头下，绝不续传拼错包。
            lastDownloadError = const FormatException(
              '下载内容校验没通过（和仓库登记对不上），现有数据库没变，可以稍后重试',
            );
            await discardPart();
            keepPartForResume = false;
            break;
          }
          downloaded = true;
          break;
        }
        if (downloaded) break;
      }
      }
      if (!downloaded) {
        throw lastDownloadError ??
            const FormatException('数据库包下载失败，现有数据库没变');
      }
      keepPartForResume = false;
      try {
        if (await partMetaFile.exists()) await partMetaFile.delete();
      } catch (_) {}
      await partFile.rename(packageFile.path);

      // ---- 2) 整包直达统一导入分发（2027-01-02 提速） ----
      // 旧路先抽载荷 .db.gz 文件（438MB 写盘）再分发解压
      // 复制；导入服务认 FXPK 魔数单趟流水线解压直落
      // staging 验载荷 sha，省一遍整包写盘。整包 sha 已在
      // 下载段验过，载荷 sha 在导入段同趟验。
      if (isCancelled()) throw const _DbJobCancelled();
      final outcome = await dispatch.run(
        path: packageFile.path,
        sourceName: sourceName,
        deleteAfter: true,
        // 在线通用链激活记 origin=online，自动更新只认它
        // 与旧 slim3 记录；手动导入同槽记 import 不顶替。
        origin: 'online',
        onProgress: (progress) {
          onProgress(
            ImportJobProgress(
              kind: progress.kind,
              phaseLabel: progress.phaseLabel,
              statements: progress.statements,
              fraction: 0.9 + progress.fraction.clamp(0, 1) * 0.09,
            ),
          );
        },
        isCancelled: isCancelled,
      );
      return outcome;
    } on _DbJobCancelled {
      return const ImportJobOutcome(ok: false, error: '下载已取消，现有数据库没变');
    } on FormatException catch (e, stack) {
      // 管理页失败文案说详细原因已存 import_debug.log，
      // 本路必须真写（2027-01-01 full 包偏移错校验失败
      // 没写日志，用户发回的是 12-18 旧日志）。
      await ImportDebugLog.record(
        stage: '在线数据库导入校验',
        error: e,
        stack: stack,
        detail: 'source=$sourceName uri=$sourceUri '
            'expectedSize=$expectedSize expectedSha256=$expectedSha256',
      );
      return ImportJobOutcome(ok: false, error: e.message);
    } catch (e, stack) {
      await ImportDebugLog.record(
        stage: '在线数据库导入',
        error: e,
        stack: stack,
        detail: 'source=$sourceName uri=$sourceUri',
      );
      return const ImportJobOutcome(ok: false, error: '下载或导入失败，现有数据库没变，可以稍后重试');
    } finally {
      // 临时件清理：整包/载荷一律清；.part 断点续传保留时
      // 不清（下次接着下），取消/成功时清。
      for (final file in [
        if (!keepPartForResume) partFile,
        if (!keepPartForResume) partMetaFile,
        packageFile,
        payloadFile,
      ]) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  /// 手动导入 FXPK 包（yyk-vN.sql）共用抽载荷口：与在线
  /// 导入同一校验（偏移/长度/载荷 sha），抽出的 .db.gz
  /// 交导入分发直激活，不走 SQL 逐条回放。
  static Future<void> extractFxpkPayload({
    required String packagePath,
    required String payloadPath,
    void Function(ImportJobProgress)? onProgress,
    bool Function()? isCancelled,
  }) => _extractPayload(
    packageFile: File(packagePath),
    payloadFile: File(payloadPath),
    onProgress: onProgress ?? (_) {},
    isCancelled: isCancelled ?? () => false,
  );

  /// 读 FXPK 头（魔数 + 头长 + 头 JSON）定位 data 载荷，再按
  /// 登记偏移流式拷出并验载荷 sha256。整包不进内存（市场装
  /// 载器的 parseFxpPackage 是全内存解析，80MB 包不走它）。
  static Future<void> _extractPayload({
    required File packageFile,
    required File payloadFile,
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
  }) async {
    final fileLength = await packageFile.length();
    final raf = await packageFile.open();
    try {
      if (fileLength < 10) {
        throw const FormatException('数据库包文件不完整，现有数据库没变');
      }
      final head = await _readExact(raf, 10);
      if (head[0] != 0x46 ||
          head[1] != 0x58 ||
          head[2] != 0x50 ||
          head[3] != 0x4B) {
        throw const FormatException('下载到的不是数据库包文件，现有数据库没变');
      }
      final headerLength =
          head[6] | (head[7] << 8) | (head[8] << 16) | (head[9] << 24);
      if (headerLength <= 0 || 10 + headerLength > fileLength) {
        throw const FormatException('数据库包文件不完整，现有数据库没变');
      }
      final headerBytes = await _readExact(raf, headerLength);
      final Object? header = jsonDecode(utf8.decode(headerBytes));
      if (header is! Map) {
        throw const FormatException('数据库包清单损坏，现有数据库没变');
      }
      _DataPayloadRef? ref;
      final payloads = header['payloads'];
      if (payloads is List) {
        for (final raw in payloads) {
          if (raw is! Map) continue;
          if ('${raw['type'] ?? ''}' == 'data' &&
              ('${raw['name'] ?? ''}' == ActressDbPackage.payloadFileName ||
                  '${raw['name'] ?? ''}' == 'yyk.sql')) {
            ref = _DataPayloadRef(
              offset: (raw['offset'] as num?)?.toInt() ?? -1,
              length: (raw['length'] as num?)?.toInt() ?? -1,
              sha256: '${raw['sha256'] ?? ''}'.toLowerCase(),
            );
            break;
          }
        }
      }
      if (ref == null ||
          ref.offset < 0 ||
          ref.length <= 0 ||
          ref.offset + ref.length > fileLength) {
        throw const FormatException('数据库包里没有数据库文件，现有数据库没变');
      }
      await raf.setPosition(ref.offset);
      final hashSink = _Sha256DigestSink();
      final hashInput = sha256.startChunkedConversion(hashSink);
      final out = await payloadFile.open(mode: FileMode.write);
      var copied = 0;
      try {
        var remaining = ref.length;
        while (remaining > 0) {
          if (isCancelled()) throw const _DbJobCancelled();
          final want = remaining > 1048576 ? 1048576 : remaining;
          final chunk = await raf.read(want);
          if (chunk.isEmpty) {
            throw const FormatException('数据库包文件不完整，现有数据库没变');
          }
          await out.writeFrom(chunk);
          hashInput.add(chunk);
          copied += chunk.length;
          remaining -= chunk.length;
          onProgress(
            ImportJobProgress(
              kind: 'download',
              phaseLabel: '正在准备数据库文件',
              statements: copied,
              fraction: 0.82 + (copied / ref.length) * 0.08,
            ),
          );
        }
      } finally {
        await out.close();
      }
      hashInput.close();
      final actualSha = hashSink.digest.toString();
      if (actualSha != ref.sha256) {
        throw FormatException(
          '数据库文件校验没通过，现有数据库没变',
          'payload offset=${ref.offset} length=${ref.length} '
          'headerSha256=${ref.sha256} actualSha256=$actualSha '
          'packageLength=$fileLength',
        );
      }
    } finally {
      await raf.close();
    }
  }

  /// RandomAccessFile.read 可能短读，循环读满 [count] 字节。
  static Future<List<int>> _readExact(RandomAccessFile raf, int count) async {
    final buffer = <int>[];
    while (buffer.length < count) {
      final chunk = await raf.read(count - buffer.length);
      if (chunk.isEmpty) break;
      buffer.addAll(chunk);
    }
    return buffer;
  }
}
