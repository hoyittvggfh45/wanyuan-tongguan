/// MP 式自动化离线（2026-12-14 用户定版：照 MoviePilot
/// 自动化逻辑，演员库磁力订阅自动化离线 + TG 通知入库；
/// 段德收磁力建任务、壳拉任务落网盘；Telegram-115bot
/// 功能全集口径）。
///
/// 链路：订阅女优/番号 → 后台查新磁力（库内磁力+增量层+
/// JavDB 磁力站补）→ 自动提交已登录网盘离线（115 优先、
/// PikPak 备选，额度上限 1500、按番号去重、已离线跳过）
/// → 离线完成自动清广告垃圾 → 触发网盘刮削（智能分类+
/// STRM 虚拟库既有链）→ TG 群入库通知（刮削通知链复用）。
/// 段德/面板建的云端任务（磁力/ed2k/迅雷/FTP/HTTPS、番号
/// 下载、RSS、目录同步）壳拉下来同路执行并回报状态。
/// 没登录网盘不跑、任务留等待并明示原因。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../actress/actress_adapter_http.dart' show ContentHttp;
import '../actress/actress_database.dart';
import '../actress/actress_film_library.dart';
import '../actress/actress_magnet_import.dart';
import '../actress/actress_magnet_web_sources.dart';
import '../actress/actress_models.dart' show avCodesMatch, canonicalAvCodeKey;
import '../actress/javdb_api.dart';
import '../auth/tg_group_auth.dart';
import '../services/listening_session.dart';
import 'auto_offline.dart';
import 'cloud_115_offline.dart';
import 'cloud_drive_factory.dart';
import 'cloud_drive_types.dart';
import 'cloud_provider_pikpak.dart' show PikPakOfflineTask;
import 'cloud_providers.dart' show CloudDriveException;
import 'magnet_offline.dart';
import 'pan_scrape_auto_queue.dart';
import 'pan_scrape_tg_notify.dart';

enum MpSubKind { actress, code }

class MpSubscription {
  const MpSubscription({
    required this.kind,
    required this.key,
    required this.name,
    this.personId = 0,
    this.code = '',
    this.enabled = true,
    this.createdMs = 0,
    this.lastCheckMs = 0,
    this.movieId = '',
    this.cover = '',
  });
  final MpSubKind kind;
  final String key;
  final String name;
  final int personId;
  final String code;
  final bool enabled;
  final int createdMs;
  final int lastCheckMs;

  /// 磁力站（JavDB）作品 id：发现列表卡片订阅时带上，查新
  /// 按 id 直取该作磁力，不靠番号重搜（重搜会搜不到/串作）。
  final String movieId;
  final String cover;
  MpSubscription copyWith({
    bool? enabled, int? lastCheckMs, String? movieId, String? cover,
    String? name,
  }) => MpSubscription(
    kind: kind, key: key, name: name ?? this.name, personId: personId,
    code: code,
    enabled: enabled ?? this.enabled, createdMs: createdMs,
    lastCheckMs: lastCheckMs ?? this.lastCheckMs,
    movieId: movieId ?? this.movieId, cover: cover ?? this.cover,
  );
  Map<String, dynamic> toJson() => {
    'kind': kind.name, 'key': key, 'name': name, 'personId': personId,
    'code': code, 'enabled': enabled, 'createdMs': createdMs,
    'lastCheckMs': lastCheckMs, 'movieId': movieId, 'cover': cover,
  };
  factory MpSubscription.fromJson(Map<String, dynamic> j) => MpSubscription(
    kind: j['kind'] == 'code' ? MpSubKind.code : MpSubKind.actress,
    key: '${j['key'] ?? ''}', name: '${j['name'] ?? ''}',
    personId: (j['personId'] as num?)?.toInt() ?? 0,
    code: '${j['code'] ?? ''}', enabled: j['enabled'] != false,
    createdMs: (j['createdMs'] as num?)?.toInt() ?? 0,
    lastCheckMs: (j['lastCheckMs'] as num?)?.toInt() ?? 0,
    movieId: '${j['movieId'] ?? ''}', cover: '${j['cover'] ?? ''}',
  );
}

enum MpTaskStatus { waiting, offlining, ingested, failed }

extension MpTaskStatusLabel on MpTaskStatus {
  String get label => switch (this) {
    MpTaskStatus.waiting => '等待',
    MpTaskStatus.offlining => '离线中',
    MpTaskStatus.ingested => '已入库',
    MpTaskStatus.failed => '失败',
  };
}

class MpAutoTask {
  const MpAutoTask({
    required this.id,
    required this.code,
    required this.title,
    this.actress = '',
    this.cover = '',
    this.link = '',
    this.provider = '',
    this.status = MpTaskStatus.waiting,
    this.message = '',
    this.retries = 0,
    this.source = 'subscribe',
    this.cloudId = '',
    this.updatedMs = 0,
    this.adCleaned = 0,
    this.failedLink = '',
    this.candidateLinks = const [],
    this.triedLinks = const [],
    this.unknownRejects = 0,
    this.ingestPending = false,
    this.ingestAttempts = 0,
  });
  final String id;
  final String code;
  final String title;
  final String actress;
  final String cover;
  final String link;
  final String provider;
  final MpTaskStatus status;
  final String message;
  final int retries;
  final String source;
  final String cloudId;
  final int updatedMs;
  final int adCleaned;

  /// 上次离线失败的那条链接：重试时优先换一条别的磁力，
  /// 不拿死磁力反复交（2026-12-15 用户截图等待 29 条全是
  /// 「离线失败，自动重试」）。
  final String failedLink;

  /// 该番号已知的全部候选链接（多磁力池，2026-12-15 用户
  /// 令：一个番号多磁力自动切换离线直到成功入库）：查新/
  /// 详情取到的磁力全存进任务，当前这条提交被拒或离线
  /// 失败就从池里换下一条，不必等下一轮查新、也不只记
  /// 一条死链来回乒乓重交。
  final List<String> candidateLinks;

  /// 已试过且失败的链接指纹（offlineLinkFingerprint）：
  /// 换磁力时全部避开，试过的永不重交；池里全试完就等
  /// 新磁力出现再试，不落失败终局（订阅任务）。
  final List<String> triedLinks;

  /// 提交被拒但原因不明（115 只回通用失败/错误码、网络
  /// 超时等）的累计次数：这类拒绝分不清是名额墙还是死
  /// 磁力，不许当死磁力把候选池整池烧掉（2026-12-15 晚
  /// 截图离线中 218、等待 60、失败 10：218 条在飞时继
  /// 续提交被拒，旧口径凡不认识的原因一律记已试换下一
  /// 条，一轮烧光整池）。间隔够久累计满 3 次才判这条磁
  /// 力有问题换下一条。
  final int unknownRejects;

  /// 入库后续（刮削触发+TG 入库通知+云端回报）还没成功
  /// （D27：旧口径先落盘 ingested 再调 ingest，失败被吞、
  /// 任务已是终局永不重试，通知丢了没人知道；进程在攒批
  /// 窗口内被杀同理）。落盘带此标记，每轮 runOnce 对
  /// ingested+pending 的任务重试 ingest（收集器按番号去
  /// 重、重刮幂等），成功才清标记。
  final bool ingestPending;

  /// 入库后续已重试次数，封顶后停重试并在文案明示。
  final int ingestAttempts;
  String get codeKey => canonicalAvCodeKey(code);

  /// 已试失败指纹全集（旧账本只有 failedLink 的一并认）。
  Set<String> get triedFingerprints => {
        ...triedLinks,
        if (failedLink.isNotEmpty) offlineLinkFingerprint(failedLink),
      };

  /// 池里还没试过的候选条数。
  int get untriedCount => candidateLinks
      .where((l) => !triedFingerprints.contains(offlineLinkFingerprint(l)))
      .length;

  /// 池里下一条没试过的优选链接，没有回 null。
  String? nextUntriedLink() => pickBestOfflineLink([
        for (final l in candidateLinks)
          if (!triedFingerprints.contains(offlineLinkFingerprint(l)))
            (name: title, url: l),
      ])?.url;
  MpAutoTask copyWith({
    String? link, String? provider, MpTaskStatus? status, String? message,
    int? retries, int? updatedMs, int? adCleaned, String? failedLink,
    List<String>? candidateLinks, List<String>? triedLinks,
    int? unknownRejects, bool? ingestPending, int? ingestAttempts,
  }) => MpAutoTask(
    id: id, code: code, title: title, actress: actress, cover: cover,
    link: link ?? this.link, provider: provider ?? this.provider,
    status: status ?? this.status, message: message ?? this.message,
    retries: retries ?? this.retries, source: source, cloudId: cloudId,
    updatedMs: updatedMs ?? this.updatedMs,
    adCleaned: adCleaned ?? this.adCleaned,
    failedLink: failedLink ?? this.failedLink,
    candidateLinks: candidateLinks ?? this.candidateLinks,
    triedLinks: triedLinks ?? this.triedLinks,
    unknownRejects: unknownRejects ?? this.unknownRejects,
    ingestPending: ingestPending ?? this.ingestPending,
    ingestAttempts: ingestAttempts ?? this.ingestAttempts,
  );
  Map<String, dynamic> toJson() => {
    'id': id, 'code': code, 'title': title, 'actress': actress,
    'cover': cover, 'link': link, 'provider': provider,
    'status': status.name, 'message': message, 'retries': retries,
    'source': source, 'cloudId': cloudId, 'updatedMs': updatedMs,
    'adCleaned': adCleaned, 'failedLink': failedLink,
    'candidateLinks': candidateLinks, 'triedLinks': triedLinks,
    'unknownRejects': unknownRejects,
    'ingestPending': ingestPending, 'ingestAttempts': ingestAttempts,
  };
  factory MpAutoTask.fromJson(Map<String, dynamic> j) => MpAutoTask(
    id: '${j['id'] ?? ''}', code: '${j['code'] ?? ''}',
    title: '${j['title'] ?? ''}', actress: '${j['actress'] ?? ''}',
    cover: '${j['cover'] ?? ''}', link: '${j['link'] ?? ''}',
    provider: '${j['provider'] ?? ''}',
    status: MpTaskStatus.values.firstWhere(
      (e) => e.name == j['status'], orElse: () => MpTaskStatus.waiting),
    message: '${j['message'] ?? ''}',
    retries: (j['retries'] as num?)?.toInt() ?? 0,
    source: '${j['source'] ?? 'subscribe'}',
    cloudId: '${j['cloudId'] ?? ''}',
    updatedMs: (j['updatedMs'] as num?)?.toInt() ?? 0,
    adCleaned: (j['adCleaned'] as num?)?.toInt() ?? 0,
    failedLink: '${j['failedLink'] ?? ''}',
    candidateLinks: [
      for (final e in (j['candidateLinks'] as List? ?? const [])) '$e',
    ],
    triedLinks: [
      for (final e in (j['triedLinks'] as List? ?? const [])) '$e',
    ],
    unknownRejects: (j['unknownRejects'] as num?)?.toInt() ?? 0,
    ingestPending: j['ingestPending'] == true,
    ingestAttempts: (j['ingestAttempts'] as num?)?.toInt() ?? 0,
  );
}

/// 候选作品（订阅查新产出）。
typedef MpCandidate = ({
  String code, String title, String actress, String cover,
  List<String> links,
});

/// 广告垃圾判定（用户口径）：uu 网址类 mp4（域名文件名/
/// 品牌域名）、txt/html/apk/exe、mp4<80M 或 ≤30 秒。
/// 只清广告不动正片：带真番号的正片名不因域名前缀判。
bool mpIsAdGarbage(CloudDriveFile file) {
  if (file.isFolder) return false;
  final ext = fileExtension(file.name);
  if (panAutoAdExtensions.contains(ext)) return true;
  if (panFileIsSmallOrShortMp4Ad(file)) return true;
  if (panNameIsAdDomainFile(file.name)) return true;
  if (panNameHasAdBrandDomain(file.name)) return true;
  if (panNameHasAdKeyword(file.name) && ext == 'mp4' &&
      file.sizeBytes > 0 && file.sizeBytes < panSmallMp4AdMaxBytes) {
    return true;
  }
  return false;
}

/// 迅雷链接解码：thunder://base64(AA+url+ZZ) → 原 url。
String mpDecodeThunder(String link) {
  final t = link.trim();
  if (!t.toLowerCase().startsWith('thunder://')) return t;
  try {
    var b64 = t.substring('thunder://'.length);
    b64 = b64.padRight((b64.length + 3) ~/ 4 * 4, '=');
    var decoded = utf8.decode(base64.decode(b64));
    if (decoded.startsWith('AA')) decoded = decoded.substring(2);
    if (decoded.endsWith('ZZ')) {
      decoded = decoded.substring(0, decoded.length - 2);
    }
    return decoded.trim();
  } catch (_) {
    return t;
  }
}

/// 提交被拒是不是「等一等就好」的瞬时原因（115/PikPak
/// 离线并发/额度满、限流、登录失效、空间满）：这类不烧
/// 重试次数、不落失败——旧口径一律烧重试，离线中 68 条
/// 占满名额时后面几十条连交 3 轮全被判死（2026-12-15
/// 截图失败 33 条，文案还停在「磁力已获取等待提交」）。
bool mpSubmitFailureIsTransient(String message) {
  final m = message.toLowerCase();
  return [
    '额度', '配额', '上限', '任务数', '任务过多', '过多', '频繁',
    '限流', '繁忙', '登录', '登陆', '空间不足', '容量不足',
    '稍后', '请重试', '网络', '超时', '连接', '服务器', '维护',
    'quota', 'limit', 'too many', 'rate', 'concurrent',
    'timeout', 'socket', 'connection', 'unavailable', '429',
    '502', '503',
  ].any(m.contains);
}

/// 提交被拒是不是「这条链接本身不行」（磁力无效/不支持/
/// 资源不存在/违规屏蔽）：只有这类才记已试换下一条磁
/// 力。分不清的原因（通用「添加任务失败」、只有错误码、
/// 接口未给原因）不进这里，走原因不明累计，防名额墙/
/// 网络抖动把好磁力整池烧掉。目录/路径不存在是保存位
/// 置问题不是链接问题，不判链接死。
bool mpSubmitFailureIsLinkInvalid(String message) {
  final m = message.toLowerCase();
  if (m.contains('目录') || m.contains('路径') || m.contains('文件夹')) {
    return false;
  }
  return [
    '无效', '不支持', '格式', '链接错误', '地址错误', '资源不存在',
    '不存在', '违规', '版权', '敏感', '屏蔽', '无法识别',
    '解析失败', 'invalid', 'unsupported', 'not support',
  ].any(m.contains);
}

/// 提交被拒是不是「任务已在网盘离线列表里」：这不是失
/// 败，继续轮询即可，不重复交、不烧重试。
bool mpSubmitFailureIsDuplicate(String message) {
  final m = message.toLowerCase();
  return [
    '已存在', '重复', '已添加', '已经添加', '已在离线',
    'already', 'duplicate',
  ].any(m.contains);
}

/// 合并候选链接进磁力池：按指纹去重（同一磁力换写法只
/// 留一条）、迅雷链先解码、上限 60 条防账本膨胀。
List<String> mpMergeCandidateLinks(
  List<String> existing, Iterable<String> incoming,
) {
  final seen = <String>{};
  final out = <String>[];
  for (final raw in [...existing, ...incoming]) {
    final url = mpDecodeThunder(raw).trim();
    if (url.isEmpty) continue;
    if (!seen.add(offlineLinkFingerprint(url))) continue;
    out.add(url);
    if (out.length >= 60) break;
  }
  return out;
}

class MpRunResult {
  const MpRunResult({
    this.newTasks = 0, this.submitted = 0, this.ingested = 0,
    this.failed = 0, this.message = '',
  });
  final int newTasks;
  final int submitted;
  final int ingested;
  final int failed;
  final String message;
}

/// 等待任务的短周期重试间隔（2026-12-15 用户令订阅优化：
/// 订阅 189、等待 29，不能等 30 分钟定时才动）：已有磁力
/// 等提交的 5 分钟后再跑一轮；只等磁力出现的 15 分钟查
/// 一次；在途额度已满的等在飞任务腾名额（D25 在途口径，
/// 15 分钟后重试，不再终身停摆不排）。无等待回 null。
Duration? mpWaitingRetryDelay(List<MpAutoTask> tasks) {
  var waitingLink = false;
  var wallBlocked = false;
  var waitingMagnet = false;
  for (final t in tasks) {
    // 入库后续待重试（D27）也要排一轮，不能等 30 分钟定时。
    if (t.status == MpTaskStatus.ingested && t.ingestPending) {
      wallBlocked = true;
      continue;
    }
    if (t.status != MpTaskStatus.waiting) continue;
    if (t.link.isEmpty) {
      waitingMagnet = true;
    } else if (t.message.contains('在途已达上限') ||
        t.message.contains('额度已达上限')) {
      wallBlocked = true;
    } else if (t.message.contains('等待再交')) {
      // 刚撞名额/限流/原因不明墙：5 分钟一轮反复撞墙只
      // 会加重限流，放宽到 15 分钟等在飞任务腾名额。
      wallBlocked = true;
    } else {
      waitingLink = true;
    }
  }
  if (waitingLink) return const Duration(minutes: 5);
  if (wallBlocked || waitingMagnet) {
    return const Duration(minutes: 15);
  }
  return null;
}

/// 自动化离线编排器：依赖全注入（生产见 [MpAutoOfflineService]，
/// 测试注入假件）。
class MpAutoOfflineEngine {
  MpAutoOfflineEngine({
    required this.loadState,
    required this.saveState,
    required this.loggedProviders,
    required this.candidatesFor,
    required this.submit,
    required this.pollDone,
    required this.cleanAds,
    required this.ingest,
    this.wasSubmitted,
    this.markSubmitted,
    this.deletedKeys,
    this.quotaCap = 1500,
    this.maxRetries = 3,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Future<({List<MpSubscription> subs, List<MpAutoTask> tasks, int submittedTotal})>
  Function() loadState;
  final Future<void> Function(
    List<MpSubscription> subs, List<MpAutoTask> tasks, int submittedTotal)
  saveState;

  /// 已登录网盘 id 列表（pan115 在前优先）。
  final Future<List<String>> Function() loggedProviders;
  final Future<List<MpCandidate>> Function(MpSubscription sub) candidatesFor;

  /// 提交离线：回 true 成功，抛错/回 false 失败。
  final Future<bool> Function(String provider, String link, String title)
  submit;

  /// 轮询离线任务：done/failed/running/unknown。
  final Future<String> Function(MpAutoTask task) pollDone;

  /// 离线完成清广告：回清掉条数。
  final Future<int> Function(MpAutoTask task) cleanAds;

  /// 刮削入库+TG 群通知。
  final Future<void> Function(MpAutoTask task) ingest;
  final Future<bool> Function(String fingerprint)? wasSubmitted;
  final Future<void> Function(String fingerprint)? markSubmitted;

  /// 用户删掉的离线任务墓碑（番号键/任务 id，2026-12-15
  /// 用户令添加删除离线）：删了不能被订阅查新/云端任务
  /// 拉取复活，重新订阅该番号才解除。实时读，运行中途
  /// 删除也生效（不再提交/轮询该任务）。
  final Set<String> Function()? deletedKeys;

  bool _isDeleted(MpAutoTask t) {
    final deleted = deletedKeys?.call() ?? const <String>{};
    return deleted.contains(t.id) ||
        (t.codeKey.isNotEmpty && deleted.contains(t.codeKey));
  }

  /// 离线额度上限（用户口径 1500）：**在途**口径——同时离
  /// 线中的任务数达上限才暂停交新，入库/失败腾出名额自动
  /// 续交（D25：旧口径拿终身累计提交数当门，交满 1500
  /// 条后自动化永久停摆；且同番号换链重交反复烧额度，违
  /// 反「按番号去重、已离线跳过不占新额度」定版）。
  /// submittedTotal 只作累计统计展示，不再当门。
  final int quotaCap;

  /// 旧重试上限（保留参数兼容）：2026-12-15 用户令多磁力
  /// 自动切换直到成功入库后不再作终局上限——换磁力次数
  /// 由候选池条数决定，池里全试完等新磁力，不落失败。
  final int maxRetries;
  final DateTime Function() _now;

  Future<MpRunResult> runOnce({List<MpAutoTask> extraTasks = const []}) async {
    final state = await loadState();
    var subs = [...state.subs];
    var tasks = [...state.tasks];
    var submittedTotal = state.submittedTotal;
    var newTasks = 0, submitted = 0, ingested = 0, failed = 0;

    // 云端任务（段德/面板/RSS/同步）并入本地账本去重。
    for (final t in extraTasks) {
      if (_isDeleted(t)) continue;
      if (tasks.any((e) => e.id == t.id)) continue;
      tasks.insert(0, t);
      newTasks++;
    }

    final providers = await loggedProviders();

    // 增量落盘：129 实报订阅 13、等待 7、累计提交 0——旧链
    // 先逐个订阅串行查新（每号多源串行等满超时，一轮十几
    // 分钟跑不完），提交排在查新之后且全程只在轮末落盘，
    // 跑不完/被杀就永远提交 0。每步进展即落盘，界面实时
    // 看得到、进程被杀不丢。
    Future<void> persist() => saveState(subs, tasks, submittedTotal);

    // 本轮已交过的链接指纹不再重复交：一轮里 submitWaiting
    // 会被叫多次（先交存量、轮询失败换磁力、查新分批交），
    // 同一条磁力一轮只交一次；换到的新磁力同轮可立即交。
    final attemptedThisRun = <String>{};

    // 本轮已调过 ingest 的任务 id：pending 重试不与本轮刚
    // 入库的那次重复调（下轮再重试）。
    final ingestAttemptedThisRun = <String>{};

    // 任务有没有后续磁力来源（番号订阅/订阅建的任务）：
    // 有来源的池里磁力全试完也不落失败，等新磁力出现自动
    // 再试；云端单链任务无处换链，试完才落失败。
    bool hasMagnetSource(MpAutoTask t) =>
        t.source == 'subscribe' ||
        subs.any((sub) =>
            sub.enabled && sub.kind == MpSubKind.code &&
            canonicalAvCodeKey(sub.code) == t.codeKey);

    // 把当前链记进已试集（失败换磁力共用）。
    MpAutoTask markTried(MpAutoTask t) => t.link.isEmpty
        ? t
        : t.copyWith(
            failedLink: t.link,
            triedLinks: {
              ...t.triedFingerprints,
              offlineLinkFingerprint(t.link),
            }.toList(),
          );
    // 撞上名额/限流墙后本轮不再提交：submitWaiting 一轮
    // 被叫多次，只 break 当前一趟，后面几趟还会拿其余
    // 任务继续撞墙。
    var submitWallHit = false;

    // 提交等待任务（额度内、顺序交不并行轰）。已有磁力的
    // 等待任务先交，不许被订阅查新堵在后面。一条磁力提交
    // 被拒（非瞬时）立即记已试、从候选池换下一条同轮再
    // 交，直到交成或池里没未试过的（2026-12-15 用户令：
    // 一个番号多磁力自动切换离线直到成功入库）；池空但有
    // 订阅来源的留等待，本轮查新补新磁力后再交。
    Future<void> submitWaiting() async {
      if (providers.isEmpty || submitWallHit) return;
      for (var i = 0; i < tasks.length; i++) {
        var t = tasks[i];
        if (_isDeleted(t)) continue;
        if (t.status != MpTaskStatus.waiting) continue;
        // 当前链不在池里的（旧账本/详情直落）先并进池，
        // 换磁力时计数与避让才对得上。
        if (t.link.isNotEmpty) {
          t = t.copyWith(
              candidateLinks: mpMergeCandidateLinks(
                  t.candidateLinks, [t.link]));
          tasks[i] = t;
        }
        // 当前链已在已试集（旧账本残留）：先换池里未试过
        // 的，池空清链等查新，不重交试过的磁力。
        if (t.link.isNotEmpty &&
            t.triedFingerprints
                .contains(offlineLinkFingerprint(t.link))) {
          t = t.copyWith(
            link: t.nextUntriedLink() ?? '',
            message: '已试 ${t.triedFingerprints.length} 条磁力，'
                '等新磁力出现自动再试',
            updatedMs: _now().millisecondsSinceEpoch,
          );
          tasks[i] = t;
        }
        while (t.link.isNotEmpty) {
          if (_isDeleted(t)) break;
          final fp = offlineLinkFingerprint(t.link);
          if (!attemptedThisRun.add('${t.id}|$fp')) break;
          // 提交前对版校验（2027-01-01 用户报磁力链接对不
          // 上）：哈希形态非法、或 dn 提码与任务番号串号的
          // 磁力不交 115 建死任务，记已试明示原因换下一条。
          final decodedLink = mpDecodeThunder(t.link);
          final badMagnet = decodedLink.toLowerCase().startsWith('magnet:') &&
              normalizeMagnetForOffline(decodedLink) == null;
          if (badMagnet || magnetDnCodeMismatch(decodedLink, t.code)) {
            final reason = badMagnet
                ? '磁力哈希格式不对'
                : '磁力与番号 ${t.code} 对不上（dn 是别的番号）';
            t = markTried(t.copyWith(
              candidateLinks: mpMergeCandidateLinks(
                  t.candidateLinks, [t.link]),
            )).copyWith(retries: t.retries + 1);
            final next = t.nextUntriedLink();
            if (next != null) {
              t = t.copyWith(
                link: next,
                message: '$reason，自动换磁力再交'
                    '（已试 ${t.triedFingerprints.length} 条，'
                    '还剩 ${t.untriedCount} 条候选）',
                updatedMs: _now().millisecondsSinceEpoch,
              );
              tasks[i] = t;
              await persist();
              continue;
            }
            t = hasMagnetSource(t)
                ? t.copyWith(
                    link: '',
                    message: '$reason，已试 '
                        '${t.triedFingerprints.length} 条磁力，'
                        '等新磁力出现自动再试',
                    updatedMs: _now().millisecondsSinceEpoch,
                  )
                : t.copyWith(
                    status: MpTaskStatus.failed,
                    message: '$reason，可手动重试',
                    updatedMs: _now().millisecondsSinceEpoch,
                  );
            if (t.status == MpTaskStatus.failed) failed++;
            tasks[i] = t;
            await persist();
            break;
          }
          // 在途额度（D25）：只数当前离线中的任务（按任务
          // 去重，同番号只有一个任务行）；已入库/已离线的不
          // 占额度，终身累计再高也不挡新提交。
          final inFlight = tasks
              .where((e) => e.status == MpTaskStatus.offlining)
              .length;
          if (inFlight >= quotaCap) {
            t = t.copyWith(
              message: '离线在途已达上限 $quotaCap，暂停提交',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            tasks[i] = t;
            break;
          }
          // 115 优先、失败自动换 PikPak（都登录时），不让一
          // 家失败把任务卡死在等待。失败原因每轮现取现记、
          // 覆盖旧文案：旧口径提交回 false 时 message 不动，
          // 失败列表整排停在「磁力已获取，等待提交离线」，
          // 真因（额度/并发/登录/死链）全看不到。
          var provider = providers.first;
          var ok = false;
          var lastFailure = '';
          var duplicateProvider = '';
          for (final p in providers) {
            provider = p;
            final label = p == 'pan115' ? '115' : 'PikPak';
            try {
              // 标题带番号：115 任务名/dn 对版番号，刮削与
              // 轮询按名能对上（来源 dn 只有站名时全瞎）。
              ok = await submit(
                p,
                mpDecodeThunder(t.link),
                t.code.isEmpty || t.title.contains(t.code)
                    ? t.title
                    : '${t.code} ${t.title}',
              );
              if (!ok) lastFailure = '$label提交失败，接口未给原因';
            } catch (e) {
              ok = false;
              final raw = MagnetOfflineSubmitter.failureMessageOf(e)
                  .replaceFirst('提交失败：', '');
              lastFailure = '$label：$raw';
              if (mpSubmitFailureIsDuplicate(raw)) duplicateProvider = p;
            }
            if (ok) break;
          }
          if (ok) {
            submittedTotal++;
            submitted++;
            if (markSubmitted != null) {
              await markSubmitted!(offlineLinkFingerprint(t.link));
            }
            t = t.copyWith(
              provider: provider, status: MpTaskStatus.offlining,
              unknownRejects: 0,
              message: '已提交${provider == 'pan115' ? '115' : 'PikPak'}离线'
                  '${t.triedFingerprints.isEmpty ? '' : '（已换 ${t.triedFingerprints.length} 条磁力）'}',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            tasks[i] = t;
            await persist();
            break;
          }
          if (duplicateProvider.isNotEmpty) {
            // 任务已在网盘离线列表：转离线中继续轮询，不算
            // 新提交、不烧重试。
            t = t.copyWith(
              provider: duplicateProvider,
              status: MpTaskStatus.offlining,
              message: '已在${duplicateProvider == 'pan115' ? '115' : 'PikPak'}'
                  '离线任务中，继续轮询',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            tasks[i] = t;
            await persist();
            break;
          }
          if (mpSubmitFailureIsTransient(lastFailure)) {
            // 名额/额度/限流/登录/网络类瞬时拒绝：这条磁力
            // 没问题，不记已试、不换磁力，留等待本轮也不再
            // 拿后面的任务继续撞同一堵墙。
            t = t.copyWith(
              message: '等待再交：$lastFailure，自动再交',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            tasks[i] = t;
            submitWallHit = true;
            await persist();
            return;
          }
          if (!mpSubmitFailureIsLinkInvalid(lastFailure)) {
            // 原因不明（通用失败/只有错误码/未给原因）：分
            // 不清是 218 条在飞撞名额墙还是死磁力。旧口径
            // 一律记已试换下一条，一轮把候选池整池烧光、
            // 任务变等新磁力（云端单链直接落失败）。现保
            // 留磁力停本轮提交，间隔 30 分钟以上累计满 3
            // 次才判这条磁力有问题换下一条。
            final nowMs = _now().millisecondsSinceEpoch;
            final spaced = t.unknownRejects == 0 ||
                nowMs - t.updatedMs >=
                    const Duration(minutes: 30).inMilliseconds;
            final count = t.unknownRejects + (spaced ? 1 : 0);
            if (count < 3) {
              t = t.copyWith(
                unknownRejects: count,
                message: '等待再交：提交被拒原因不明（$lastFailure），'
                    '保留磁力稍后自动再交（第 $count 次）',
                updatedMs: nowMs,
              );
              tasks[i] = t;
              submitWallHit = true;
              await persist();
              return;
            }
            t = t.copyWith(unknownRejects: 0);
          }
          // 这条磁力被拒：记已试永不重交，换池里下一条同轮
          // 再交；池里没未试过的，有磁力来源的留等待等查新
          // 补新磁力（不落失败），单链云端任务才落失败。
          t = markTried(t).copyWith(retries: t.retries + 1);
          final next = t.nextUntriedLink();
          if (next != null) {
            t = t.copyWith(
              link: next,
              message: '提交失败：$lastFailure，自动换磁力再交'
                  '（已试 ${t.triedFingerprints.length} 条，'
                  '还剩 ${t.untriedCount} 条候选）',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            tasks[i] = t;
            await persist();
            continue;
          }
          if (hasMagnetSource(t)) {
            t = t.copyWith(
              link: '',
              message: '提交失败：$lastFailure，已试 '
                  '${t.triedFingerprints.length} 条磁力，'
                  '等新磁力出现自动再试',
              updatedMs: _now().millisecondsSinceEpoch,
            );
          } else {
            t = t.copyWith(
              status: MpTaskStatus.failed,
              message: '提交失败：$lastFailure，可手动重试',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            failed++;
          }
          tasks[i] = t;
          await persist();
          break;
        }
      }
    }

    // 轮询离线中：完成→清广告→刮削入库通知；失败→重试/落失败。
    Future<void> pollOfflining() async {
      if (providers.isEmpty) return;
      for (var i = 0; i < tasks.length; i++) {
        var t = tasks[i];
        if (_isDeleted(t)) continue;
        if (t.status != MpTaskStatus.offlining) continue;
        String poll;
        try {
          poll = await pollDone(t);
        } catch (_) {
          poll = 'unknown';
        }
        // 等待卡死超时（2027-01-01 截图整排等待中 0B）：
        // 提交超 72 小时还没完成/失败，多半是死磁力没源，
        // 判失败换池里下一条，不无限等。updatedMs 只在状
        // 态迁移时更新，running 轮询不刷新它。
        if (poll != 'done' &&
            !poll.startsWith('failed') &&
            t.updatedMs > 0 &&
            _now().millisecondsSinceEpoch - t.updatedMs >
                const Duration(hours: 72).inMilliseconds) {
          poll = 'failed:离线等待超72小时无进展（磁力可能没源）';
        }
        if (poll == 'done') {
          var cleaned = 0;
          try {
            cleaned = await cleanAds(t);
          } catch (_) {}
          // 先落盘 ingested+ingestPending 再调 ingest（D27）：
          // ingest（刮削触发/TG 通知/云端回报）失败或进程被
          // 杀，标记还在账本里，下轮 runOnce 重试，不再吞掉
          // 永不重试。成功才清标记落盘。
          t = t.copyWith(
            status: MpTaskStatus.ingested, adCleaned: cleaned,
            ingestPending: true, ingestAttempts: 0,
            message: cleaned > 0 ? '已入库，清广告 $cleaned 个' : '已入库',
            updatedMs: _now().millisecondsSinceEpoch,
          );
          tasks[i] = t;
          ingested++;
          await persist();
          ingestAttemptedThisRun.add(t.id);
          try {
            await ingest(t);
            t = t.copyWith(ingestPending: false);
            tasks[i] = t;
            await persist();
          } catch (_) {
            t = t.copyWith(
              ingestAttempts: 1,
              message: '${t.message}，入库通知待重试',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            tasks[i] = t;
            await persist();
          }
        } else if (poll == 'failed' || poll.startsWith('failed:')) {
          final reason = poll.length > 7 ? poll.substring(7).trim() : '';
          final reasonText = reason.isEmpty ? '' : '（$reason）';
          // 这条磁力离线失败：记已试永不重交，从候选池换下
          // 一条（本轮随后的 submitWaiting 立即提交）；池里
          // 没未试过的，有磁力来源的留等待等新磁力出现自动
          // 再试直到入库，不落失败终局；单链云端任务才失败。
          t = markTried(t.copyWith(
            candidateLinks: t.link.isEmpty
                ? t.candidateLinks
                : mpMergeCandidateLinks(t.candidateLinks, [t.link]),
          )).copyWith(retries: t.retries + 1);
          final next = t.nextUntriedLink();
          if (next != null) {
            tasks[i] = t.copyWith(
              status: MpTaskStatus.waiting, link: next,
              message: '离线失败$reasonText，自动换磁力再交'
                  '（已试 ${t.triedFingerprints.length} 条，'
                  '还剩 ${t.untriedCount} 条候选）',
              updatedMs: _now().millisecondsSinceEpoch,
            );
          } else if (hasMagnetSource(t)) {
            tasks[i] = t.copyWith(
              status: MpTaskStatus.waiting, link: '',
              message: '离线失败$reasonText，已试 '
                  '${t.triedFingerprints.length} 条磁力，'
                  '等新磁力出现自动再试',
              updatedMs: _now().millisecondsSinceEpoch,
            );
          } else {
            tasks[i] = t.copyWith(
              status: MpTaskStatus.failed,
              message: '离线失败$reasonText，可手动重试',
              updatedMs: _now().millisecondsSinceEpoch,
            );
            failed++;
          }
          await persist();
        }
      }
    }

    // 入库后续待重试（D27）：上轮 ingest 失败/进程被杀留
    // 下的 ingested+pending 任务，本轮再调 ingest（收集器
    // 按番号去重、重刮幂等，不重复发通知）；封顶 10 次后
    // 停重试并明示，不无限刷。
    Future<void> retryIngestPending() async {
      for (var i = 0; i < tasks.length; i++) {
        var t = tasks[i];
        if (_isDeleted(t)) continue;
        if (t.status != MpTaskStatus.ingested || !t.ingestPending) {
          continue;
        }
        if (ingestAttemptedThisRun.contains(t.id)) continue;
        if (t.ingestAttempts >= 10) {
          t = t.copyWith(
            ingestPending: false,
            message: '${t.message}（入库通知重试 10 次未成，已停）',
            updatedMs: _now().millisecondsSinceEpoch,
          );
          tasks[i] = t;
          await persist();
          continue;
        }
        ingestAttemptedThisRun.add(t.id);
        try {
          await ingest(t);
          t = t.copyWith(
            ingestPending: false,
            message: t.message.replaceAll('，入库通知待重试', ''),
            updatedMs: _now().millisecondsSinceEpoch,
          );
        } catch (_) {
          t = t.copyWith(
            ingestAttempts: t.ingestAttempts + 1,
            updatedMs: _now().millisecondsSinceEpoch,
          );
        }
        tasks[i] = t;
        await persist();
      }
    }

    // 先交已有磁力的等待任务、再轮询、轮询失败的本轮立即
    // 重交，最后才订阅查新——查新再慢也堵不住等待队列
    // （2026-12-15 用户截图订阅 189、等待 29 全卡重试）。
    await retryIngestPending();
    await submitWaiting();
    await pollOfflining();
    await submitWaiting();

    // 订阅查新（没登录网盘也先自动获取磁力建等待任务，
    // 登录后自动提交）：只查真正需要查的——番号订阅已有
    // 任务在离线中/已入库/等待且已有磁力时，再查磁力站
    // 纯属空跑，189 个订阅每轮全查一遍正是等待队列被堵
    // 的主因；只有没任务、等磁力、失败没链的才查。女优
    // 订阅要查新作品，恒查。各订阅并行查（上限 4 路），
    // 分批合并、每批合并完立即提交本批新建/补链任务，
    // 不等全部订阅查完才交。
    bool subNeedsCheck(MpSubscription sub) {
      if (sub.kind != MpSubKind.code) return true;
      final key = canonicalAvCodeKey(sub.code);
      if ((deletedKeys?.call() ?? const <String>{}).contains(key)) {
        return false;
      }
      final related = [for (final t in tasks) if (t.codeKey == key) t];
      if (related.isEmpty) return true;
      // 等磁力（池里全试完/还没出磁力）与旧版落失败的都
      // 要查：查到新磁力自动换上再试直到入库。
      return related.any((t) =>
          (t.status == MpTaskStatus.waiting && t.link.isEmpty) ||
          t.status == MpTaskStatus.failed);
    }

    final enabledIdx = [
      for (var i = 0; i < subs.length; i++)
        if (subs[i].enabled && subNeedsCheck(subs[i])) i,
    ];
    final knownCodes = {
      for (final t in tasks)
        if (t.codeKey.isNotEmpty) t.codeKey,
    };
    // 每批 4 个与并行路数对齐：批内最慢的查完就合并提交，
    // 不让后面几十个订阅的查新堵住本批已补好的磁力。
    const batchSize = 4;
    for (var start = 0; start < enabledIdx.length; start += batchSize) {
      final batch = enabledIdx.sublist(
          start,
          start + batchSize > enabledIdx.length
              ? enabledIdx.length
              : start + batchSize);
      final candByIdx = <int, List<MpCandidate>>{};
      var cursor = 0;
      Future<void> worker() async {
        while (cursor < batch.length) {
          final i = batch[cursor++];
          try {
            candByIdx[i] = await candidatesFor(subs[i])
                .timeout(const Duration(seconds: 90));
          } catch (_) {
            candByIdx[i] = const [];
          }
        }
      }

      await Future.wait([
        for (var w = 0; w < 4 && w < batch.length; w++) worker(),
      ]);
      for (final i in batch) {
        final sub = subs[i];
        subs[i] = sub.copyWith(lastCheckMs: _now().millisecondsSinceEpoch);
        for (final c in candByIdx[i] ?? const <MpCandidate>[]) {
          final key = canonicalAvCodeKey(c.code);
          if (key.isEmpty) continue;
          // 用户删过的番号不复活（女优订阅查到也跳过）。
          if ((deletedKeys?.call() ?? const <String>{}).contains(key)) {
            knownCodes.add(key);
            continue;
          }
          final links = [
            for (final l in c.links) mpDecodeThunder(l),
          ];
          if (knownCodes.contains(key)) {
            // 已有任务：这轮查到的磁力全并进候选池。等待没
            // 链/旧版失败的挑一条没试过的换上复活再交；查
            // 到的全是试过的就不重交，留等待等新磁力出现。
            final ti = tasks.indexWhere((t) =>
                t.codeKey == key &&
                (t.status == MpTaskStatus.waiting ||
                    t.status == MpTaskStatus.failed));
            if (ti >= 0 && links.isNotEmpty) {
              var t = tasks[ti].copyWith(
                candidateLinks: mpMergeCandidateLinks(
                    tasks[ti].candidateLinks, links),
              );
              if (t.link.isEmpty ||
                  t.status == MpTaskStatus.failed) {
                final next = t.nextUntriedLink();
                if (next != null) {
                  t = t.copyWith(
                    link: next, status: MpTaskStatus.waiting,
                    unknownRejects: 0,
                    retries: t.status == MpTaskStatus.failed
                        ? 0
                        : t.retries,
                    message: t.triedFingerprints.isEmpty
                        ? '磁力已获取，等待提交离线'
                        : '已换新磁力，等待提交离线'
                            '（已试 ${t.triedFingerprints.length} 条，'
                            '候选 ${t.untriedCount} 条）',
                    updatedMs: _now().millisecondsSinceEpoch,
                  );
                } else if (hasMagnetSource(t)) {
                  t = t.copyWith(
                    link: '', status: MpTaskStatus.waiting,
                    message: '已试 ${t.triedFingerprints.length} '
                        '条磁力全失败，等新磁力出现自动再试',
                    updatedMs: _now().millisecondsSinceEpoch,
                  );
                }
              }
              tasks[ti] = t;
            }
            continue;
          }
          // 新任务带全候选池落账：优选一条先交，失败逐条
          // 换池里下一条。优选链以前交过（指纹表）就记已
          // 试换下一条，不因一条交过整部跳过。
          final pool = mpMergeCandidateLinks(const [], links);
          var probe = MpAutoTask(
            id: 'probe', code: c.code,
            title: c.title.isEmpty ? c.code : c.title,
            candidateLinks: pool,
          );
          var best = probe.nextUntriedLink();
          while (best != null &&
              wasSubmitted != null &&
              await wasSubmitted!(offlineLinkFingerprint(best))) {
            probe = probe.copyWith(triedLinks: [
              ...probe.triedFingerprints,
              offlineLinkFingerprint(best),
            ]);
            best = probe.nextUntriedLink();
          }
          knownCodes.add(key);
          if (best == null && pool.isNotEmpty) {
            // 候选全是以前交过的：整部已离线过，不重复建。
            continue;
          }
          tasks.insert(0, MpAutoTask(
            id: 'mp_${key}_${_now().millisecondsSinceEpoch}',
            code: c.code, title: c.title.isEmpty ? c.code : c.title,
            actress: c.actress, cover: c.cover, link: best ?? '',
            candidateLinks: pool, triedLinks: probe.triedLinks,
            message: best == null ? '磁力站暂无磁力，自动等磁力出现' : '',
            updatedMs: _now().millisecondsSinceEpoch,
          ));
          newTasks++;
        }
        await persist();
      }
      // 本批新建/补链的任务立即提交，不等后面批次查新。
      await submitWaiting();
    }

    if (providers.isEmpty) {
      const msg = '未登录网盘（115/PikPak），磁力已备好，登录后自动离线';
      tasks = [
        for (final t in tasks)
          t.status == MpTaskStatus.waiting && t.link.isNotEmpty
              ? t.copyWith(message: msg, updatedMs: _now().millisecondsSinceEpoch)
              : t,
      ];
      await persist();
      return MpRunResult(newTasks: newTasks, message: msg);
    }

    // 兜底再交一次（本轮交过的不会重复交）。
    await submitWaiting();

    await persist();
    return MpRunResult(
      newTasks: newTasks, submitted: submitted, ingested: ingested,
      failed: failed,
      message: '新任务 $newTasks · 提交 $submitted · 入库 $ingested'
          '${tasks.any((t) => t.status == MpTaskStatus.waiting && t.link.isEmpty) ? ' · 等磁力 ${tasks.where((t) => t.status == MpTaskStatus.waiting && t.link.isEmpty).length}' : ''}',
    );
  }
}

/// 本地账本（SharedPreferences）：订阅+任务+累计提交数。
class MpAutoOfflineStore extends ChangeNotifier {
  MpAutoOfflineStore({Future<SharedPreferences> Function()? prefsLoader})
    : _prefsLoader = prefsLoader ?? SharedPreferences.getInstance;
  static final MpAutoOfflineStore instance = MpAutoOfflineStore();
  static const _kSubs = 'mp_auto_subs_v1';
  static const _kTasks = 'mp_auto_tasks_v1';
  static const _kSubmitted = 'mp_auto_submitted_total_v1';
  static const _kDeleted = 'mp_auto_deleted_keys_v1';
  final Future<SharedPreferences> Function() _prefsLoader;
  List<MpSubscription> subs = [];
  List<MpAutoTask> tasks = [];
  int submittedTotal = 0;

  /// 删除墓碑（番号键/无番号任务的 id）：删掉的离线任务
  /// 不被订阅查新、云端任务拉取复活；重新订阅该番号
  /// 解除。上限 2000 条，超了丢最旧的。
  final Set<String> deletedKeys = {};
  bool _loaded = false;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await _prefsLoader();
      final rawSubs = prefs.getString(_kSubs);
      if (rawSubs != null) {
        subs = [
          for (final e in jsonDecode(rawSubs) as List)
            MpSubscription.fromJson(Map<String, dynamic>.from(e as Map)),
        ];
      }
      final rawTasks = prefs.getString(_kTasks);
      if (rawTasks != null) {
        tasks = [
          for (final e in jsonDecode(rawTasks) as List)
            MpAutoTask.fromJson(Map<String, dynamic>.from(e as Map)),
        ];
      }
      submittedTotal = prefs.getInt(_kSubmitted) ?? 0;
      final rawDeleted = prefs.getString(_kDeleted);
      if (rawDeleted != null) {
        deletedKeys.addAll([
          for (final e in jsonDecode(rawDeleted) as List) '$e',
        ]);
      }
    } catch (_) {}
    // 旧版失败任务文案停在「磁力已获取，等待提交离线」
    // （提交真因被丢弃）：上屏改明说，点重试换磁力再交。
    tasks = [
      for (final t in tasks)
        t.status == MpTaskStatus.failed &&
                t.message.contains('等待提交')
            ? t.copyWith(
                message: '提交失败（旧版未记录原因），点重试换磁力')
            : t,
    ];
    notifyListeners();
  }

  Future<void> save() async {
    try {
      final prefs = await _prefsLoader();
      await prefs.setString(
        _kSubs, jsonEncode([for (final s in subs) s.toJson()]));
      await prefs.setString(_kTasks,
          // 上限 3000：旧 500 在订阅 340、任务逼近 500 时会
          // 静默丢尾部任务（已入库标记/等待任务重启消失）。
          jsonEncode([for (final t in tasks.take(3000)) t.toJson()]));
      await prefs.setInt(_kSubmitted, submittedTotal);
      await prefs.setString(
          _kDeleted, jsonEncode(deletedKeys.toList()));
    } catch (_) {}
    notifyListeners();
  }

  bool isSubscribed(String key) =>
      subs.any((s) => s.key == key && s.enabled);

  /// 该番号任务的代表状态（2026-12-15 用户令已订阅离线
  /// 成功要标记避免重新订阅）：同番号多任务取最靠前一档
  /// 已入库>离线中>等待>失败；无任务回 null。发现卡/详情
  /// 据此打标记，订阅入口据此拦截重复订阅。
  MpTaskStatus? taskStatusForCode(String code) {
    final key = canonicalAvCodeKey(code);
    if (key.isEmpty) return null;
    const rank = {
      MpTaskStatus.failed: 0, MpTaskStatus.waiting: 1,
      MpTaskStatus.offlining: 2, MpTaskStatus.ingested: 3,
    };
    MpTaskStatus? best;
    for (final t in tasks) {
      if (t.codeKey != key) continue;
      if (best == null || rank[t.status]! > rank[best]!) best = t.status;
      if (best == MpTaskStatus.ingested) break;
    }
    return best;
  }

  /// 已离线成功入库：不再接受重复订阅。
  bool isIngestedCode(String code) =>
      taskStatusForCode(code) == MpTaskStatus.ingested;

  Future<void> toggleActress({
    required int personId, required String name,
  }) async {
    await ensureLoaded();
    final key = 'actress:$personId';
    final i = subs.indexWhere((s) => s.key == key);
    if (i >= 0) {
      subs[i] = subs[i].copyWith(enabled: !subs[i].enabled);
    } else {
      subs.insert(0, MpSubscription(
        kind: MpSubKind.actress, key: key, name: name, personId: personId,
        createdMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    await save();
  }

  /// 订阅落账即建等待任务（2026-12-15 订阅优化）：旧口径
  /// 只记订阅、任务等查新扫到才建，订阅一大批时任务迟迟
  /// 不出现、等待数对不上；现在订阅完立刻进等待队列，
  /// 查新只负责补磁力。已有同番号任务不重复建。
  void _ensureWaitingTask(String code, {String title = '', String cover = ''}) {
    final key = canonicalAvCodeKey(code);
    if (key.isEmpty || tasks.any((t) => t.codeKey == key)) return;
    tasks.insert(0, MpAutoTask(
      id: 'mp_${key}_${DateTime.now().millisecondsSinceEpoch}',
      code: code, title: title.isEmpty ? code : title, cover: cover,
      message: '已订阅，等待获取磁力自动离线',
      updatedMs: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  Future<void> toggleCode(String code, {String title = ''}) async {
    await ensureLoaded();
    final key = 'code:${canonicalAvCodeKey(code)}';
    final i = subs.indexWhere((s) => s.key == key);
    if (i >= 0) {
      // 已入库不再开启订阅（避免重复订阅重复离线）。
      subs[i] = subs[i].copyWith(
          enabled: isIngestedCode(code) ? false : !subs[i].enabled);
    } else {
      subs.insert(0, MpSubscription(
        kind: MpSubKind.code, key: key,
        name: title.isEmpty ? code : title, code: code,
        createdMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    if (subs.firstWhere((s) => s.key == key).enabled) {
      // 重新开启订阅=用户改主意，解除删除墓碑。
      deletedKeys.remove(canonicalAvCodeKey(code));
      _ensureWaitingTask(code, title: title);
    }
    await save();
  }

  /// 点卡片/手动订阅番号：确保订阅开启（不翻转误关），并把
  /// 磁力站作品 id/封面/标题刷新进账本供直取磁力。已离线
  /// 成功入库的番号拒绝重复订阅（回 false，顺手关掉残留
  /// 订阅免查新空跑），页面据此明示已入库。
  Future<bool> subscribeCode(
    String code, {String title = '', String movieId = '', String cover = ''}
  ) async {
    await ensureLoaded();
    final key = 'code:${canonicalAvCodeKey(code)}';
    if (isIngestedCode(code)) {
      final i = subs.indexWhere((s) => s.key == key);
      if (i >= 0 && subs[i].enabled) {
        subs[i] = subs[i].copyWith(enabled: false);
        await save();
      }
      return false;
    }
    final i = subs.indexWhere((s) => s.key == key);
    if (i >= 0) {
      subs[i] = subs[i].copyWith(
        enabled: true,
        name: title.isEmpty ? null : title,
        movieId: movieId.isEmpty ? null : movieId,
        cover: cover.isEmpty ? null : cover,
      );
    } else {
      subs.insert(0, MpSubscription(
        kind: MpSubKind.code, key: key,
        name: title.isEmpty ? code : title, code: code,
        movieId: movieId, cover: cover,
        createdMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    // 重新订阅=用户改主意，解除删除墓碑再建等待任务。
    deletedKeys.remove(canonicalAvCodeKey(code));
    _ensureWaitingTask(code, title: title, cover: cover);
    await save();
    return true;
  }

  /// 详情页订阅（2026-12-15 用户令卡片进详情获取磁力
  /// 自动离线）：订阅开启的同时把详情已取到的优选磁力
  /// 直接落成等待任务，运行器先交已有磁力、不必再查一
  /// 遍；没取到磁力也订阅，后台查新等磁力出现自动补。
  /// 已入库回 false 不重复落任务。
  Future<bool> subscribeCodeWithMagnet(
    String code, {
    String title = '', String movieId = '', String cover = '',
    String link = '', List<String> links = const [],
  }) async {
    final ok = await subscribeCode(
        code, title: title, movieId: movieId, cover: cover);
    if (!ok) return false;
    // 详情页取到的全部磁力都进候选池（不只优选一条）：
    // 先交优选，失败自动逐条换池里下一条直到入库。
    final pool = mpMergeCandidateLinks(
        const [], [if (link.isNotEmpty) link, ...links]);
    if (pool.isEmpty) return true;
    final key = canonicalAvCodeKey(code);
    final ti = tasks.indexWhere(
        (t) => t.codeKey == key && t.status == MpTaskStatus.waiting);
    if (ti >= 0) {
      var t = tasks[ti].copyWith(
        candidateLinks:
            mpMergeCandidateLinks(tasks[ti].candidateLinks, pool),
      );
      if (t.link.isEmpty) {
        final next = t.nextUntriedLink();
        if (next != null) {
          t = t.copyWith(
            link: next, message: '磁力已获取，等待提交离线',
            updatedMs: DateTime.now().millisecondsSinceEpoch,
          );
        }
      }
      tasks[ti] = t;
      await save();
      return true;
    }
    if (tasks.any((t) => t.codeKey == key)) return true;
    final probe = MpAutoTask(
      id: 'probe', code: code, title: title.isEmpty ? code : title,
      candidateLinks: pool,
    );
    tasks.insert(0, MpAutoTask(
      id: 'mp_${key}_${DateTime.now().millisecondsSinceEpoch}',
      code: code, title: title.isEmpty ? code : title, cover: cover,
      link: probe.nextUntriedLink() ?? '', candidateLinks: pool,
      message: '磁力已获取，等待提交离线',
      updatedMs: DateTime.now().millisecondsSinceEpoch,
    ));
    await save();
    return true;
  }

  Future<void> retryTask(String id) async {
    await ensureLoaded();
    tasks = [
      for (final t in tasks)
        if (t.id != id)
          t
        else if (t.link.isNotEmpty &&
            subs.any((s) =>
                s.enabled &&
                s.kind == MpSubKind.code &&
                canonicalAvCodeKey(s.code) == t.codeKey))
          // 有订阅的手动重试换一条磁力：当前链记已试避开，
          // 其余试过的清掉可再试（手动重试多半是环境变了，
          // 如名额/登录恢复）；池里有未试过的直接换上，
          // 没有就清链等查新补新磁力。
          () {
            final reset = t.copyWith(
              status: MpTaskStatus.waiting, retries: 0,
              unknownRejects: 0,
              failedLink: t.link,
              triedLinks: [offlineLinkFingerprint(t.link)],
              candidateLinks: mpMergeCandidateLinks(
                  t.candidateLinks, [t.link]),
            );
            final next = reset.nextUntriedLink();
            return reset.copyWith(
              link: next ?? '',
              message: next != null
                  ? '等待换一条磁力重试'
                  : '等待换一条磁力重试（等新磁力出现）',
            );
          }()
        else
          t.copyWith(
            status: MpTaskStatus.waiting, retries: 0,
            unknownRejects: 0,
            triedLinks: const [], failedLink: '',
            message: '等待重试',
          ),
    ];
    await save();
  }

  void _tombstone(Iterable<MpAutoTask> removed) {
    for (final t in removed) {
      deletedKeys.add(t.codeKey.isNotEmpty ? t.codeKey : t.id);
      // 对应番号订阅一并关闭：只删任务不关订阅，下一轮
      // 查新立刻把任务建回来，删了等于没删。
      if (t.codeKey.isEmpty) continue;
      for (var i = 0; i < subs.length; i++) {
        if (subs[i].kind == MpSubKind.code &&
            canonicalAvCodeKey(subs[i].code) == t.codeKey &&
            subs[i].enabled) {
          subs[i] = subs[i].copyWith(enabled: false);
        }
      }
    }
    while (deletedKeys.length > 2000) {
      deletedKeys.remove(deletedKeys.first);
    }
  }

  /// 删除一条离线任务（2026-12-15 用户令添加删除离线）：
  /// 同番号的重复行（已入库+旧失败等）一并删，不然标记
  /// 还在、删了像没删；对应番号订阅关闭并记墓碑防复活，
  /// 重新订阅可再离线。只删本地账本，网盘已入库文件不
  /// 动；115 远端任务由页面先行尝试删除。回删掉的任务。
  Future<List<MpAutoTask>> deleteTask(String id) async {
    await ensureLoaded();
    final target = tasks.where((t) => t.id == id).firstOrNull;
    if (target == null) return const [];
    final removed = [
      for (final t in tasks)
        if (target.codeKey.isNotEmpty
            ? t.codeKey == target.codeKey
            : t.id == id)
          t,
    ];
    final removedIds = {for (final t in removed) t.id};
    tasks = [for (final t in tasks) if (!removedIds.contains(t.id)) t];
    _tombstone(removed);
    await save();
    return removed;
  }

  /// 清空一类离线任务（status 为 null 清全部）：失败/
  /// 等待攒了一堆时一键清，口径同 [deleteTask]。
  Future<List<MpAutoTask>> deleteTasks({MpTaskStatus? status}) async {
    await ensureLoaded();
    final removed = [
      for (final t in tasks)
        if (status == null || t.status == status) t,
    ];
    if (removed.isEmpty) return const [];
    final removedIds = {for (final t in removed) t.id};
    tasks = [for (final t in tasks) if (!removedIds.contains(t.id)) t];
    _tombstone(removed);
    await save();
    return removed;
  }

  /// 网盘离线弹窗「一键清除失败」连带清账本（2026-12-15
  /// 用户截图令）：115 远端失败任务删掉后，按 infohash
  /// （任务链接/失败链接/候选池）或任务名提取的番号，把
  /// 账本里对应的**失败**记录一并删并记墓碑，订阅查新
  /// 不会把它们建回来（重新订阅可再离线）。等待/离线中/
  /// 已入库的同番号行一概不动；同番号还有留存行时账本
  /// 本身挡查新重复建，不记墓碑、不关订阅。回删掉的任务。
  Future<List<MpAutoTask>> deleteFailedTasksMatching({
    required Set<String> infoHashes,
    required Set<String> codes,
  }) async {
    await ensureLoaded();
    final hashes = {
      for (final h in infoHashes) h.trim().toLowerCase(),
    }..remove('');
    bool matches(MpAutoTask t) {
      if (t.status != MpTaskStatus.failed) return false;
      final links = [t.link, t.failedLink, ...t.candidateLinks];
      if (links.any((l) => hashes.contains(pan115InfoHashOf(l)))) {
        return true;
      }
      return codes.any((c) => avCodesMatch(t.code, c));
    }

    final removed = [for (final t in tasks) if (matches(t)) t];
    if (removed.isEmpty) return const [];
    final removedIds = {for (final t in removed) t.id};
    tasks = [for (final t in tasks) if (!removedIds.contains(t.id)) t];
    final remainingKeys = {
      for (final t in tasks)
        if (t.codeKey.isNotEmpty) t.codeKey,
    };
    _tombstone([
      for (final t in removed)
        if (t.codeKey.isEmpty || !remainingKeys.contains(t.codeKey)) t,
    ]);
    await save();
    return removed;
  }

  /// 删除一条订阅（任务保留，要删任务去任务列表删）。
  Future<bool> deleteSubscription(String key) async {
    await ensureLoaded();
    final before = subs.length;
    subs = [for (final s in subs) if (s.key != key) s];
    if (subs.length == before) return false;
    await save();
    return true;
  }
}

/// 详情页一条磁力（带来源标注，页面照来源显示）。
typedef MpMagnetEntry = ({
  String source, String name, String url, String sizeLabel,
});

/// 生产服务：接引擎/演员库/刮削/云端任务，后台定时跑。
class MpAutoOfflineService {
  MpAutoOfflineService._();
  static final MpAutoOfflineService instance = MpAutoOfflineService._();
  Timer? _timer;
  Timer? _retryTimer;
  bool _running = false;
  bool _rerunQueued = false;
  String lastMessage = '';

  void startBackground() {
    _timer ??= Timer.periodic(
      const Duration(minutes: 30), (_) => unawaited(runOnce()));
    unawaited(runOnce());
  }

  /// 测试收尾停表（widget 测试泵真网盘页时 30 分钟周期
  /// 定时器残留会被判 pending timer）。
  void stopBackgroundForTest() {
    _timer?.cancel();
    _timer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// 一轮跑完还有等待任务：短周期排下一轮（已有磁力 5
  /// 分钟、等磁力 15 分钟），不等 30 分钟定时；没登录网
  /// 盘时放宽到 15 分钟免空跑查新。
  void _scheduleWaitingRetry() {
    _retryTimer?.cancel();
    var delay = mpWaitingRetryDelay(MpAutoOfflineStore.instance.tasks);
    if (delay == null) return;
    if (lastMessage.contains('未登录网盘') &&
        delay < const Duration(minutes: 15)) {
      delay = const Duration(minutes: 15);
    }
    _retryTimer = Timer(delay, () => unawaited(runOnce()));
  }

  /// 取磁力：本地库与在线多源全并行、合并成候选池（2026-
  /// 12-15 用户令多磁力自动切换直到入库：旧口径任一源先
  /// 出磁力就只用那一源，本地只有一条死磁力时永远换不
  /// 到在线站的别的磁力）。第一源出磁力后再等 3 秒收其
  /// 他源已回的，不等最慢源等满超时拖住提交（129 实报
  /// 串行查新一轮跑不完提交永远 0）；全源都空才 JavDB
  /// 按番号重搜兜底。单源超时封顶、失败只丢该源。
  Future<List<String>> _magnetsForCode(
    String code, {String movieId = ''}
  ) async {
    Future<List<String>> guard(
      Future<List<String>> f, int seconds,
    ) async {
      try {
        return await f.timeout(Duration(seconds: seconds));
      } catch (_) {
        return const [];
      }
    }

    final sources = <Future<List<String>>>[
      guard(MagnetImportStore.instance.magnetUrlsForCode(code), 10),
      guard(() async {
        final service = FilmLibraryService(
          database: SqfliteActressDatabase.instance);
        final out = <String>{};
        for (final e in await service.entriesForCode(code)) {
          out.addAll(extractOfflineLinks(e.vodPlayUrl));
        }
        return out.toList();
      }(), 10),
      if (movieId.isNotEmpty)
        guard(() async {
          return [
            for (final m in await JavdbApiClient().movieMagnets(movieId))
              m.url,
          ];
        }(), 20),
      if (movieId.isNotEmpty) guard(_javdbWebMagnets(movieId), 20),
      guard(() async {
        return [
          for (final hit in await MagnetWebClient().searchAll(code))
            hit.link.url,
        ];
      }(), 30),
    ];
    final merged = [
      for (final u in await _collectMagnets(sources))
        if (!magnetDnCodeMismatch(u, code)) u,
    ];
    if (merged.isNotEmpty) return merged;

    if (movieId.isEmpty) {
      // 无作品 id（手动订阅番号）：JavDB 按番号搜作品取磁力，
      // 同番号多条逐条试，第一条没磁力不放弃后面。
      return guard(() async {
        final client = JavdbApiClient();
        final out = <String>{};
        for (final movie in await client.searchMovies(code)) {
          if (canonicalAvCodeKey(movie.number) !=
              canonicalAvCodeKey(code)) {
            continue;
          }
          for (final m in await client.movieMagnets(movie.id)) {
            out.add(m.url);
          }
          if (out.isNotEmpty) break;
        }
        return out.toList();
      }(), 30);
    }
    return const [];
  }

  /// 并行收磁力：全部源一起跑，第一份非空回来后宽限 3 秒
  /// 收其他已回的源合并去重；全空等全部源回完（各源自带
  /// 超时封顶）。宽限内没回的源本轮放弃，下一轮查新再收。
  static Future<List<String>> _collectMagnets(
    List<Future<List<String>>> futures,
  ) {
    if (futures.isEmpty) return Future.value(const []);
    final completer = Completer<List<String>>();
    final out = <String>[];
    var remaining = futures.length;
    Timer? grace;
    void finish() {
      grace?.cancel();
      if (!completer.isCompleted) {
        completer.complete(mpMergeCandidateLinks(const [], out));
      }
    }

    for (final f in futures) {
      f.then((v) {
        out.addAll(v);
        remaining--;
        if (remaining == 0) {
          finish();
        } else if (v.isNotEmpty && grace == null) {
          grace = Timer(const Duration(seconds: 3), finish);
        }
      }, onError: (_) {
        if (--remaining == 0) finish();
      });
    }
    return completer.future;
  }

  /// JavDB 网页详情磁力：接口磁力要令牌、内置账号已被封
  /// 时的另一路——镜像站作品页 HTML 里的 magnet 明文提取
  /// （&amp; 转义还原、哈希验真），拿不到回空不编造。
  Future<List<String>> _javdbWebMagnets(String movieId) async {
    final out = <String>{};
    for (final mirror in javdbWebMirrors) {
      try {
        final html = await ContentHttp()
            .get(
              '$mirror/v/${Uri.encodeComponent(movieId)}',
              headers: const {
                'User-Agent':
                    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                    'AppleWebKit/537.36 (KHTML, like Gecko) '
                    'Chrome/126.0 Safari/537.36',
                'Accept-Language': 'zh-TW,zh;q=0.9,en;q=0.8',
              },
            )
            .timeout(const Duration(seconds: 12));
        for (final m in RegExp(r'magnet:\?xt=urn:btih:[^\s"<>\\]+')
            .allMatches(html.replaceAll('&amp;', '&'))) {
          final url = m.group(0)!;
          if (pan115InfoHashOf(url).isNotEmpty) out.add(url);
        }
        if (out.isNotEmpty) break;
      } catch (_) {}
    }
    return out.toList();
  }

  /// 详情页取磁力（2026-12-15 用户令）：本地库 + JavDB
  /// 接口/网页（有作品 id 时）+ 在线磁力站 LTXlib/JavPK/
  /// 1wk 全并行、按 infohash 合并去重、带来源标注回页面
  /// 显示；单源超时封顶、失败只丢该源。订阅时优选一条
  /// 落任务自动离线（见 store.subscribeCodeWithMagnet）。
  Future<List<MpMagnetEntry>> magnetsForDiscover(
    String code, {String movieId = ''}
  ) async {
    Future<List<MpMagnetEntry>> guard(
      Future<List<MpMagnetEntry>> Function() run, int seconds,
    ) async {
      try {
        return await run().timeout(Duration(seconds: seconds));
      } catch (_) {
        return const [];
      }
    }

    final perSource = await Future.wait([
      guard(() async => [
            for (final u
                in await MagnetImportStore.instance.magnetUrlsForCode(code))
              (source: '本地库', name: code, url: u, sizeLabel: ''),
          ], 10),
      guard(() async {
        final service =
            FilmLibraryService(database: SqfliteActressDatabase.instance);
        final out = <MpMagnetEntry>[];
        for (final e in await service.entriesForCode(code)) {
          for (final u in extractOfflineLinks(e.vodPlayUrl)) {
            out.add((source: '本地库',
                name: ed2kFileNameOf(u).isNotEmpty
                    ? ed2kFileNameOf(u) : code,
                url: u, sizeLabel: ''));
          }
        }
        return out;
      }, 10),
      if (movieId.isNotEmpty)
        guard(() async => [
              for (final m in await JavdbApiClient().movieMagnets(movieId))
                (source: 'JavDB', name: m.name, url: m.url,
                    sizeLabel: m.sizeLabel),
            ], 20),
      if (movieId.isNotEmpty)
        guard(() async => [
              for (final u in await _javdbWebMagnets(movieId))
                (source: 'JavDB', name: code, url: u, sizeLabel: ''),
            ], 20),
      guard(() async => [
            for (final hit in await MagnetWebClient().searchAll(code))
              (source: hit.sourceLabel, name: hit.link.name,
                  url: hit.link.url, sizeLabel: hit.link.sizeLabel),
          ], 35),
    ]);
    final seen = <String>{};
    return [
      for (final list in perSource)
        for (final e in list)
          if ((pan115InfoHashOf(e.url).isNotEmpty ||
                  ed2kHashOf(e.url).isNotEmpty) &&
              !magnetDnCodeMismatch(e.url, code) &&
              seen.add(offlineLinkFingerprint(e.url)))
            e,
    ];
  }

  Future<MpRunResult> runOnce() async {
    // 听书中不跑自动化离线整轮（三报仍重启）：多源搜磁力+
    // 云端拉任务是整轮网络峰值；5 分钟后重试，会话结束照跑。
    if (ListeningSession.instance.active) {
      _retryTimer?.cancel();
      _retryTimer = Timer(
        const Duration(minutes: 5),
        () => unawaited(runOnce()),
      );
      return const MpRunResult(message: '听书中，自动化离线延后');
    }
    if (_running) {
      // 连点订阅多张卡：本轮快照没带上新订阅，排一轮补跑，
      // 不许把后点的订阅吞掉等 30 分钟定时。
      _rerunQueued = true;
      return const MpRunResult(message: '自动化离线正在跑');
    }
    _running = true;
    try {
      final store = MpAutoOfflineStore.instance;
      await store.ensureLoaded();
      // 云端任务（段德收磁力/面板/RSS/番号/同步）拉下来并入。
      final extra = await _pullCloudTasks();
      // 轮询列表本轮只拉一次：旧口径每个离线中任务都重拉
      // 一遍 115/PikPak 任务列表，任务一多轮询本身就拖长
      // 整轮、等待队列跟着堵。
      Future<({List<Pan115OfflineTask> tasks, bool complete})>?
          pan115TasksFuture;
      Future<List<PikPakOfflineTask>>? pikPakTasksFuture;
      // 搜盘兜底每轮封顶：列表里找不到的任务逐个搜盘，
      // 离线中两百多条时一轮能搜上百次把整轮拖死、等待
      // 队列跟着堵。超额的留下一轮（轮询本身不收费）。
      var pan115SearchesLeft = 10;
      final engine = MpAutoOfflineEngine(
        loadState: () async => (
          subs: store.subs, tasks: store.tasks,
          submittedTotal: store.submittedTotal,
        ),
        saveState: (subs, tasks, total) async {
          // 运行中途用户删了任务/订阅：引擎快照落盘不许把
          // 删掉的复活——任务按墓碑过滤，订阅只留账本现存
          // 的且开关以账本现值为准。
          final liveSubs = {for (final s in store.subs) s.key: s};
          final engineSubKeys = {for (final s in subs) s.key};
          store.subs = [
            for (final s in subs)
              if (liveSubs.containsKey(s.key))
                s.copyWith(enabled: liveSubs[s.key]!.enabled),
            // 运行中途新订的订阅快照里没有，保留不吞。
            for (final s in store.subs)
              if (!engineSubKeys.contains(s.key)) s,
          ];
          bool deleted(MpAutoTask t) =>
              store.deletedKeys.contains(t.id) ||
              (t.codeKey.isNotEmpty &&
                  store.deletedKeys.contains(t.codeKey));
          final engineTaskIds = {for (final t in tasks) t.id};
          store.tasks = [
            for (final t in tasks)
              if (!deleted(t)) t,
            // 运行中途订阅新建的等待任务快照里没有，保留。
            for (final t in store.tasks)
              if (!engineTaskIds.contains(t.id) && !deleted(t)) t,
          ];
          store.submittedTotal = total;
          await store.save();
        },
        loggedProviders: () async {
          final e = await CloudDriveFactory.engine();
          return [
            if (e.pan115LoggedIn) 'pan115',
            if (e.pikPakLoggedIn) 'pikpak',
          ];
        },
        candidatesFor: (sub) async {
          if (sub.kind == MpSubKind.code) {
            // 番号订阅恒产候选：磁力还没出也建等待任务，
            // 后台每轮按磁力站作品 id 直取、出现自动离线。
            final links =
                await _magnetsForCode(sub.code, movieId: sub.movieId);
            return [(code: sub.code, title: sub.name, actress: '',
                cover: sub.cover, links: links)];
          }
          final works = await SqfliteActressDatabase.instance
              .worksForPerson(sub.personId, offset: 0, limit: 60);
          // 4 路并行取磁力：每部多源合并候选池带宽限等待，
          // 串行逐部取会把一轮查新拖过超时。
          final out = <MpCandidate>[];
          var cursor = 0;
          Future<void> worker() async {
            while (cursor < works.length) {
              final w = works[cursor++];
              final code =
                  w.codeDisplay.isNotEmpty ? w.codeDisplay : w.codeKey;
              if (code.isEmpty) continue;
              // 已有任务的只跳过不用补链的：等待没链（池里全
              // 试完/还没磁力）的要查新磁力换上再试。
              // 失败任务也要查：旧口径只放行等待没链的，女
              // 优订阅来源的失败任务永远查不到新磁力复活。
              if (store.tasks.any((t) =>
                  t.codeKey == canonicalAvCodeKey(code) &&
                  t.status != MpTaskStatus.failed &&
                  !(t.status == MpTaskStatus.waiting &&
                      t.link.isEmpty))) {
                continue;
              }
              final links = await _magnetsForCode(code);
              if (links.isEmpty) continue;
              out.add((code: code, title: w.displayTitle,
                  actress: sub.name, cover: w.coverUrl, links: links));
            }
          }

          await Future.wait([
            for (var i = 0; i < 4 && i < works.length; i++) worker(),
          ]);
          return out;
        },
        submit: (provider, link, title) async {
          final e = await CloudDriveFactory.engine();
          if (provider == 'pan115') {
            final client = e.pan115OfflineClient();
            if (client == null) {
              throw CloudDriveException('115未登录或登录已失效，请重新登录115');
            }
            final r = await client
                .submitOffline(link, displayName: title)
                .timeout(const Duration(seconds: 30));
            // 失败原因抛给引擎上屏/分类（额度并发类不烧重
            // 试），不再只回一个 false 把真因吞掉。
            if (!r.ok) {
              throw CloudDriveException(
                  r.message.isEmpty ? '115拒绝提交，未给原因' : r.message);
            }
            return true;
          }
          await e
              .submitPikPakOffline(link, name: title)
              .timeout(const Duration(seconds: 30));
          return true;
        },
        pollDone: (task) async {
          final e = await CloudDriveFactory.engine();
          if (task.provider == 'pikpak') {
            pikPakTasksFuture ??= e.pikPakOfflineTasks();
            final hits = [
              for (final t in await pikPakTasksFuture!)
                if (pan115ExtractCode(t.name) != null &&
                    canonicalAvCodeKey(pan115ExtractCode(t.name)!) ==
                        task.codeKey)
                  t,
            ];
            if (hits.isEmpty) return 'unknown';
            // 同番号多条（旧失败+新任务）：完成>进行中>失败，
            // 不许旧失败行把新任务判死。
            if (hits.any((t) => t.phase.contains('COMPLETE'))) {
              return 'done';
            }
            if (hits.any((t) => !t.phase.contains('ERROR'))) {
              return 'running';
            }
            final msg = hits.first.message.trim();
            return msg.isEmpty ? 'failed' : 'failed:$msg';
          }
          final client = e.pan115OfflineClient();
          if (client == null) return 'unknown';
          final hash = pan115InfoHashOf(task.link).isNotEmpty
              ? pan115InfoHashOf(task.link)
              : ed2kHashOf(task.link);
          pan115TasksFuture ??= client.listAllTasksComplete();
          final listing = await pan115TasksFuture!;
          final all = listing.tasks;
          // 有哈希只认哈希精确命中：旧口径哈希或番号任一命
          // 中就认，同番号旧失败任务排前面时新任务一轮询就
          // 被判失败、换链重交再被旧行判死，循环烧光重试。
          // 没哈希（直链等）才退回番号匹配。同档多条完成>
          // 进行中>失败。
          final hits = hash.isNotEmpty
              ? [for (final t in all) if (t.infoHash == hash) t]
              : [
                  for (final t in all)
                    if (pan115ExtractCode(t.name) != null &&
                        canonicalAvCodeKey(pan115ExtractCode(t.name)!) ==
                            task.codeKey)
                      t,
                ];
          if (hits.isNotEmpty) {
            if (hits.any((t) => t.done)) return 'done';
            if (hits.any((t) => !t.failed)) return 'running';
            final msg = hits.first.message.trim();
            return msg.isEmpty ? 'failed' : 'failed:$msg';
          }
          // 任务列表没有但盘里已有成品：算完成。刚提交的任
          // 务列表还没刷出来属正常，不逐个搜盘（搜盘贵）；
          // 提交已久还不在列表才搜盘兜底（每轮封顶次数）。
          final ageMs =
              DateTime.now().millisecondsSinceEpoch - task.updatedMs;
          if (listing.complete &&
              task.code.isEmpty &&
              ageMs > const Duration(days: 1).inMilliseconds) {
            return 'failed:115任务列表已无此任务';
          }
          if (task.code.isNotEmpty &&
              ageMs > const Duration(minutes: 5).inMilliseconds &&
              pan115SearchesLeft > 0) {
            pan115SearchesLeft--;
            final files = await e
                .searchPan115Files(task.code)
                .timeout(const Duration(seconds: 20));
            if (pan115FileForCode(files, task.code) != null) {
              return 'done';
            }
            // 列表完整拉完仍无此任务、盘里也没成品、且提交
            // 已超一天：115 远端任务已消失（过期/被删/失败
            // 被清），旧口径永远 unknown 卡离线中（218 条
            // 里混着这类）。判失败换池里下一条磁力重交。
            if (listing.complete &&
                ageMs > const Duration(days: 1).inMilliseconds) {
              return 'failed:115任务列表已无此任务且盘里没找到文件';
            }
          }
          return 'unknown';
        },
        cleanAds: (task) async {
          if (task.code.isEmpty) return 0;
          final e = await CloudDriveFactory.engine();
          final provider = task.provider.isEmpty ? 'pan115' : task.provider;
          var cleaned = 0;
          final files = await e.searchDriveFiles(provider, task.code);
          for (final f in files) {
            if (!mpIsAdGarbage(f)) continue;
            try {
              await e.deleteDriveFile(provider, f);
              cleaned++;
            } catch (_) {}
          }
          return cleaned;
        },
        ingest: (task) async {
          // 智能分类+STRM：触发网盘刮削重扫（既有链分类归档/
          // strm 虚拟库）；TG 群通知走刮削通知收集器同路。
          try {
            final queue = await PanScrapeAutoBootstrap.start();
            queue.requestRescrape();
          } catch (_) {}
          // 磁力离线成功即入库成功发群通知（2026-12-14
          // 20:29 用户令，与刮削路同收集器同番号合并去重，
          // 随后刮削补齐年份/标签/时长/大小不重复发）。
          await PanScrapeTgNotify.instance.offer(PanScrapeNotifyItem(
            itemKey: 'mp:${task.id}',
            title: task.title, code: task.code,
            actresses: task.actress.isEmpty ? const [] : [task.actress],
            cover: task.cover,
            panName: panNotifyPanName(
                task.provider.isEmpty ? 'pan115' : task.provider),
            subtitles: panNotifySubtitles(task.title),
          ));
          if (task.cloudId.isNotEmpty) {
            await TgGroupAuth.instance.mpTaskReport(
                task.cloudId, 'done', task.message);
          }
        },
        wasSubmitted: SubmittedOfflineLinks.contains,
        markSubmitted: SubmittedOfflineLinks.add,
        deletedKeys: () => store.deletedKeys,
      );
      // 番号/同步云端任务先补链/执行同步，再进编排。
      final prepared = await _prepareExtra(extra);
      final result = await engine.runOnce(extraTasks: prepared);
      // 云端任务提交/失败回报服务端（私发通知）。
      for (final t in store.tasks) {
        if (t.cloudId.isEmpty) continue;
        if (t.status == MpTaskStatus.offlining) {
          await TgGroupAuth.instance
              .mpTaskReport(t.cloudId, 'submitted', t.message);
        } else if (t.status == MpTaskStatus.failed) {
          await TgGroupAuth.instance
              .mpTaskReport(t.cloudId, 'failed', t.message);
        }
      }
      lastMessage = result.message;
      if (!_rerunQueued) _scheduleWaitingRetry();
      return result;
    } finally {
      _running = false;
      if (_rerunQueued) {
        _rerunQueued = false;
        unawaited(runOnce());
      }
    }
  }

  /// 删除任务时一并删网盘远端离线任务：115 有 task_del
  /// 接口（只删任务记录、不删已下载文件），按磁力
  /// infohash 删；PikPak/没提交过的没有远端可删回 null，
  /// 页面据此如实提示，不假装远端已删。
  Future<bool?> deleteRemoteTask(MpAutoTask task) async {
    if (task.provider != 'pan115') return null;
    final hash = pan115InfoHashOf(task.link);
    if (hash.isEmpty) return null;
    try {
      final e = await CloudDriveFactory.engine();
      final client = e.pan115OfflineClient();
      if (client == null) return false;
      return await client.deleteTask(hash);
    } catch (_) {
      return false;
    }
  }

  Future<List<MpAutoTask>> _pullCloudTasks() async {
    try {
      final rows = await TgGroupAuth.instance.mpPendingTasks();
      return [
        for (final r in rows)
          MpAutoTask(
            id: 'cloud_${r['id']}',
            code: '${r['code'] ?? ''}'.isNotEmpty
                ? '${r['code']}'
                : (pan115ExtractCode(
                        ed2kFileNameOf('${r['link'] ?? ''}')) ??
                    ''),
            title: '${r['title'] ?? ''}'.isNotEmpty
                ? '${r['title']}'
                : (ed2kFileNameOf('${r['link'] ?? ''}').isNotEmpty
                    ? ed2kFileNameOf('${r['link'] ?? ''}')
                    : '未命名资源'),
            link: '${r['link'] ?? ''}',
            source: '${r['from'] ?? 'bot'}',
            cloudId: '${r['id'] ?? ''}',
            message: r['kind'] == 'sync'
                ? '目录同步：重扫刮削生成 STRM（不删文件）'
                : '',
            updatedMs: DateTime.now().millisecondsSinceEpoch,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<List<MpAutoTask>> _prepareExtra(List<MpAutoTask> extra) async {
    final out = <MpAutoTask>[];
    for (final t in extra) {
      if (t.message.startsWith('目录同步')) {
        // 目录同步（非破坏版）：重扫网盘刮削+STRM 虚拟库，
        // 不删目标目录（原版 /sync 会删，这里不照搬危险口径）。
        try {
          final queue = await PanScrapeAutoBootstrap.start();
          queue.requestRescrape();
        } catch (_) {}
        out.add(t.copyWith(
          status: MpTaskStatus.ingested, message: '目录同步已触发刮削+STRM'));
        if (t.cloudId.isNotEmpty) {
          await TgGroupAuth.instance
              .mpTaskReport(t.cloudId, 'done', '目录同步已触发');
        }
        continue;
      }
      if (t.link.isEmpty && t.code.isNotEmpty) {
        // 番号下载：库内+磁力站补磁力再离线。
        final links = await _magnetsForCode(t.code);
        final best = pickBestOfflineLink([
          for (final l in links) (name: t.title, url: l),
        ]);
        out.add(best == null
            ? t.copyWith(
                status: MpTaskStatus.failed, message: '番号没找到磁力')
            : t.copyWith(
                link: best.url,
                candidateLinks:
                    mpMergeCandidateLinks(t.candidateLinks, links)));
        continue;
      }
      out.add(t);
    }
    return out;
  }
}
