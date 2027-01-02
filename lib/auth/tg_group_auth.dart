import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_update.dart';
import '../services/platform_channel.dart';
import '../services/app_variant.dart';
import '../services/shell_only.dart';
import 'auth_gate.dart';
import 'package_auth.dart';
import 'tg_auth_config.dart';

export 'tg_auth_config.dart';

/// TG 鉴权（2026-12-12 用户连令定版）——唯一鉴权。
///
/// 原签名鉴权链（仓库 feed.txt 验签 → CF hmauth → 24h 缓存）已整项
/// 移除。流程：用户私聊机器人 [kTgAuthBotUsername] 要一次性注册 ID
/// （在鸿蒙群内才发，无需关注频道），回软件绑定页填 ID，Worker 校验后绑
/// device ↔ tg 并下发签名凭证 + 内置源密钥。
///
/// 硬门（用户令「鉴权 2 分钟没有验证就闪退」）：未通过验证时启动后
/// [kTgAuthVerifyWindow] 内没验证通过直接退出 App，绑定页倒计时
/// 明示，验证通过取消计时。无有效凭证一律退出——断网不宽限，
/// 只有未过期且验签通过的凭证才免退出（凭证 24h 过期，过期须
/// 联网复查在鸿蒙群续期）。
///
/// 运行时多点触发（用户令「运行时触发，反编译都不能修改删除鉴权」）：
/// 启动 / 进内置源装载 / 播放 / 定时随机复查都走 [guardRuntime]，
/// 每次重新验凭证签名+过期+设备+密钥指纹，并与承重启动链绑死：
/// 内置源装载要求 [runtimeKey] 非空，它由服务器下发密钥 + 鉴权
/// 核心 boot seed + TG 公钥指纹三路派生；删改鉴权常量核心先解
/// 不开（见 AuthGate.deriveKeys），伪造/删凭证则装载门与倒计时
/// 立即生效。边界见报告：客户端校验挡不住有完整逆向能力的改包者
/// 逐点摘除，真正的硬锁是内置源 .bin 加密（本批未切，理由见报告）。
enum TgAuthState {
  /// 未启用（空壳版 / 非 Android，不锁不退出）。
  dormant,

  /// 已解锁（凭证有效，或刚联网确认在鸿蒙群）。
  unlocked,

  /// 未绑定 TG 号。
  unbound,

  /// 已绑定但不在鸿蒙群 / 凭证过期且复查不过。
  locked,
}

class TgGroupAuth {
  TgGroupAuth._();
  static final TgGroupAuth instance = TgGroupAuth._();

  final ValueNotifier<TgAuthState> state = ValueNotifier(TgAuthState.dormant);

  /// 退出倒计时剩余秒数；null = 没在计时（已验证或未启用）。
  final ValueNotifier<int?> remainingSeconds = ValueNotifier(null);

  /// 只对内置版 Android 生效：空壳版不鉴权，桌面/测试无包签名概念。
  /// 测试版免鉴权休眠（身份开关 kHmysTest）：TG 群鉴权/签到门/
  /// 内置源装载门全不锁。正式版整树换测试版界面后鉴权保留，
  /// 不带此 define 照常锁（2026-12-15 用户令）。
  bool get enforced =>
      _debugEnforcedOverride ??
      (!kShellOnly && !kHmysTest && Platform.isAndroid);
  bool? _debugEnforcedOverride;

  bool get configured =>
      kTgAuthServerUrl.isNotEmpty && kTgAuthPublicKeyJwk.isNotEmpty;

  /// 内置源是否锁定（休眠/解锁都不锁）。今日没签到盖签到提示页
  /// 期间同样锁内置源（签到后才能进软件界面，用户令）。
  bool get builtinLocked =>
      enforced &&
      (state.value == TgAuthState.unbound ||
          state.value == TgAuthState.locked ||
          checkinGate.value);

  /// 今日签到门（2026-12-14 用户令「没有签到提示群里签到才能
  /// 进软件界面」）：已绑定但今天没签到 → true，main 盖签到
  /// 提示页（去群签到/打开面板签到），签完轮询 /check 自动
  /// 放行不用重启不用重输 ID；已签到当天不再提示。
  /// 取舍（不把人锁死）：服务端明确回 signed_today=false 才盖；
  /// 字段缺失（旧服务端/CF 兜底旧代码）、连不上、额度满时
  /// 状态未知不盖——已绑定凭证有效期内不因签到接口故障锁死。
  /// 一旦明确未签到盖页，断网不撤页（防关网绕签到），页内
  /// 每 10 秒轮询+回前台复查，签完自动撤。退群照常锁
  /// （state locked），哈希第四路无 TG 身份不适用签到门。
  final ValueNotifier<bool> checkinGate = ValueNotifier(false);

  /// app 内自动签到状态明示（2026-12-18 用户令「新增在 app
  /// 里面自动签到」）：打开软件已绑定未签到自动调
  /// /api/app-checkin 完成签到保活，不用去群/面板手动签；
  /// 状态文案显正在签/已签连签积分/失败原因，签到页与鉴权
  /// 状态页共用。失败限次重试后放行不锁人，手动面板兜底。
  final ValueNotifier<String?> checkinStatusText = ValueNotifier(null);

  /// 签到积分兑换保活天数（2026-12-20 用户令「新增签到积分
  /// 兑换保活天数」「24积分兑换一天」）：服务端回执带可兑换
  /// 余额/保活到期/剩余天数，我的页显积分与可兑换天数并给
  /// 兑换入口；作者免签到 exempt 不兑换。字段缺失（旧服务端）
  /// 恒 null，我的页不显兑换行不误导。
  final ValueNotifier<
    ({int balance, String? keepaliveUntil, int daysLeft, bool exempt})?
  >
  checkinExchangeInfo = ValueNotifier(null);

  void _applyExchangeInfo(Map ck) {
    final balance = (ck['balance'] as num?)?.toInt();
    if (balance == null) return;
    checkinExchangeInfo.value = (
      balance: balance,
      keepaliveUntil: ck['keepalive_until']?.toString(),
      daysLeft: (ck['keepalive_days_left'] as num?)?.toInt() ?? 0,
      exempt: ck['exempt'] == true,
    );
  }

  /// 积分兑换保活天数：24 积分=1 天，档位 1/7/30 天，带
  /// request_id 防重复扣分；成功更新余额/到期并撤签到门。
  /// 回 null 成功，否则回人话失败原因。
  Future<String?> exchangeKeepalive(int days) async {
    final prefs = await SharedPreferences.getInstance();
    final credential = _credentialRaw ?? prefs.getString(_kCredential);
    if (credential == null || credential.isEmpty) return '还没绑定，先手动绑定后再兑换';
    final res = await _post(
      '/api/app-checkin-exchange',
      {
        'device_id': await deviceId(),
        'credential': credential,
        'days': days,
        'request_id': 'app-${DateTime.now().microsecondsSinceEpoch}-$days',
      },
      continueReasons: const {
        'bad_credential',
        'unbound',
        'not_member',
        'insufficient_points',
        'bad_days',
        'quota_exceeded',
        'lookup_failed',
      },
    );
    final ex = res?['exchange'];
    if (res?['ok'] == true && ex is Map) {
      _applyExchangeInfo(ex);
      if (ex['exempt'] == true) {
        checkinStatusText.value = '作者免签到';
        return null;
      }
      await prefs.setString(_kCheckinSignedDay, checkinToday());
      checkinGate.value = false;
      _checkinPending = false;
      final until = ex['keepalive_until']?.toString() ?? '';
      final left = (ex['keepalive_days_left'] as num?)?.toInt() ?? 0;
      checkinStatusText.value = '保活期内 · 到期 $until（剩 $left 天）';
      return null;
    }
    return switch ('${res?['reason'] ?? ''}') {
      'insufficient_points' =>
        '积分不够：兑 $days 天要 ${days * 24} 分，当前余额 ${res?['balance'] ?? 0} 分',
      'not_member' => '不在鸿蒙群内，进群后再兑换',
      'unbound' || 'bad_credential' => '绑定记录对不上，手动重新绑定后再兑换',
      'quota_exceeded' => '服务器今日额度满，稍后再兑换',
      _ => '兑换失败（网络/服务器忙），再点一次或去机器人面板兑换',
    };
  }

  Future<bool>? _autoCheckinInFlight;
  Timer? _autoCheckinRetryTimer;
  DateTime? _autoCheckinLastFailAt;

  /// 自动签到重试间隔/失败冷却（单测可调小）。
  @visibleForTesting
  Duration debugAutoCheckinRetryDelay = const Duration(seconds: 3);
  @visibleForTesting
  Duration debugAutoCheckinCooldown = const Duration(minutes: 5);

  /// 有新版本提示（2026-12-14 用户令「每次发新版本鉴权弹窗要
  /// 新增提示更新软件」）：服务端下发最新版 tag，壳与本机版本
  /// 比，更新时鉴权页/签到页显「提示更新软件」入口跳面板下载。
  /// 拉不到/已是最新恒 null，不显不锁。
  final ValueNotifier<({String tag, String? apkUrl, String pageUrl})?>
  latestUpdate = ValueNotifier(null);

  /// tag（v2026.12.122）是否比本机版本（2026.12.121）新：
  /// 只比主.次.修订，解析不出不提示。
  static bool authTagNewerThan(String currentVersion, String? tag) {
    final cur = AppVersion.tryParse(currentVersion);
    final latest = AppVersion.tryParse(tag);
    if (cur == null || latest == null) return false;
    return AppVersion(latest.major, latest.minor, latest.patch) >
        AppVersion(cur.major, cur.minor, cur.patch);
  }

  void _applyLatest(Map<String, dynamic> res) {
    final latest = res['latest'];
    if (latest is! Map) return;
    final tag = latest['tag']?.toString();
    if (tag == null || tag.isEmpty) return;
    // 本机版本异步读（平台桥），读到再判新旧落 notifier。
    AppUpdateBridge.instance
        .currentVersion()
        .then((cur) {
          if (authTagNewerThan(cur.toString(), tag)) {
            latestUpdate.value = (
              tag: tag,
              apkUrl: latest['apk_url']?.toString(),
              pageUrl:
                  latest['page_url']?.toString() ??
                  'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/latest',
            );
          }
        })
        .catchError((_) {});
  }

  /// 个人分发包自动鉴权状态文案（机器人下载注入个人标识的包
  /// 首启免输入自动绑定）：null=本包无个人标识或已解锁不用提示；
  /// 有值时鉴权页明示正在自动鉴权/失败原因，不让用户对着填 ID
  /// 页猜。普通包恒 null，页面照旧。
  final ValueNotifier<String?> packageAuthHint = ValueNotifier(null);
  Map<String, dynamic>? _packageAuth;
  bool _packageAuthLoaded = false;

  /// 本包签名证书指纹（鉴权签名30万：本人证书即鉴权，claim 时
  /// 上报服务端与绑定 TG 的证书对账，转发包证书对不上拒绑）。
  String _ownCertFp = '';
  bool _packageClaimDead = false;
  int _packageClaimLastTrySec = 0;

  /// 单测注入个人标识（真机读本机安装包签名块）。
  @visibleForTesting
  Future<Map<String, dynamic>?> Function()? debugPackageAuthOverride;

  /// 鉴权页/签到页打开时查一次新版（未绑定老版本也提示更新）：
  /// GET /api/latest 三路兜底，失败静默不挡鉴权。
  /// 网盘刮削新入库私发通知（2026-12-14 用户令）：带本机
  /// 绑定凭证报服务端，服务端验签+查绑定+查在群后由机器
  /// 人私发绑定本人。未绑定（无凭证/哈希路无 TG 身份）直接
  /// 不发回 false；失败静默不挡刮削。
  Future<bool> notifyScrapeIngest(List<Map<String, dynamic>> items) async {
    if (items.isEmpty) return false;
    var credential = _credentialRaw;
    if (credential == null || credential.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        credential = prefs.getString(_kCredential);
      } catch (_) {}
    }
    if (credential == null || credential.isEmpty) return false;
    final res = await _post(
      '/api/scrape-notify',
      {'device_id': await deviceId(), 'credential': credential, 'items': items},
      continueReasons: const {'bad_credential', 'unbound', 'not_member'},
    );
    return res?['ok'] == true;
  }

  /// 源检测统一日志发机器人（2026-12-19 用户令）：带绑定凭证
  /// 报服务端，服务端落 detect:log 并由机器人私发管理员，
  /// 助手拿来分析哪个站域名哪步取不到。未绑定回 false 明示，
  /// 不静默假成功。日志分片由服务端处理，壳只发全文。
  Future<bool> sendDetectLog(String log, String summary) async {
    if (log.trim().isEmpty) return false;
    var credential = _credentialRaw;
    if (credential == null || credential.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        credential = prefs.getString(_kCredential);
      } catch (_) {}
    }
    if (credential == null || credential.isEmpty) return false;
    final res = await _post(
      '/api/detect-log',
      {
        'device_id': await deviceId(),
        'credential': credential,
        'log': log,
        'summary': summary,
      },
      continueReasons: const {'bad_credential', 'unbound', 'not_member'},
    );
    return res?['ok'] == true;
  }

  Future<String?> _boundCredential() async {
    var credential = _credentialRaw;
    if (credential == null || credential.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        credential = prefs.getString(_kCredential);
      } catch (_) {}
    }
    return (credential == null || credential.isEmpty) ? null : credential;
  }

  /// 观看排行上报（2026-12-20 用户令：机器人面板站点大厅改为
  /// 用户观看某某女优某某作品来排行，面板支持播放器播放）：
  /// 女优作品真出画后带绑定凭证上报女优/作品/库内播放线路，
  /// 面板按观看次数排行、点作品用库内线路在面板播放器直接播。
  /// 2026-12-21 用户令 app 排行榜按用户播放浏览量排：kind=play
  /// 真出画计播放、kind=browse 进详情计浏览，服务端聚合后
  /// app 女优榜/作品榜按播放+浏览合计排。未绑定/失败静默回
  /// false，不挡播放与浏览。
  Future<bool> reportWatch({
    required List<Map<String, String>> actresses,
    required Map<String, dynamic> work,
    String kind = 'play',
  }) async {
    final credential = await _boundCredential();
    if (credential == null) return false;
    final res = await _post(
      '/api/watch-report',
      {
        'device_id': await deviceId(),
        'credential': credential,
        'kind': kind,
        'actresses': actresses,
        'work': work,
      },
      continueReasons: const {'bad_credential', 'unbound', 'not_member'},
    );
    return res?['ok'] == true;
  }

  /// 拉全用户播放浏览聚合榜（app 排行榜排序用）：只回女优/作品
  /// 聚合次数，不带播放线路、不显示任何用户。未绑定/拉不到回
  /// null，榜单页回退每日随机。
  Future<Map<String, dynamic>?> fetchWatchRank({int limit = 1000}) async {
    final credential = await _boundCredential();
    if (credential == null) return null;
    final res = await _post(
      '/api/watch-rank',
      {'device_id': await deviceId(), 'credential': credential, 'limit': limit},
      continueReasons: const {'bad_credential', 'unbound', 'not_member'},
    );
    return res?['ok'] == true ? res : null;
  }

  /// 女优库只能走 app 下发（2026-12-23 用户令「不想让别人
  /// 下载，只能走 app」）：库文件在私有仓，app 带绑定凭证向
  /// 服务端要，服务端验签+绑定+在群三关全过才给。分片/
  /// manifest 回字节（[dbFileBytes]），整包回临时签名直链
  /// （[dbFileUrl]，短时有效立刻下）。未绑定/服务端没配好
  /// 回 null，调用方过渡期回落公开路、公开路撤下后明示失败。
  Future<List<int>?> dbFileBytes(String path) async {
    final credential = await _boundCredential();
    if (credential == null) return null;
    final body = {
      'device_id': await deviceId(),
      'credential': credential,
      'path': path,
    };
    for (final base in kTgAuthServerUrls) {
      try {
        final res = await http
            .post(
              Uri.parse('$base/api/db-file'),
              headers: const {'content-type': 'application/json'},
              body: jsonEncode(body),
            )
            .timeout(const Duration(seconds: 30));
        if (res.statusCode != 200) continue;
        final type = res.headers['content-type'] ?? '';
        if (type.contains('application/json')) continue;
        return res.bodyBytes;
      } catch (_) {
        // 切下一路。
      }
    }
    return null;
  }

  Future<String?> dbFileUrl(String path) async {
    final credential = await _boundCredential();
    if (credential == null) return null;
    final res = await _post(
      '/api/db-file',
      {'device_id': await deviceId(), 'credential': credential, 'path': path},
      continueReasons: const {'bad_credential', 'unbound', 'not_member'},
    );
    final url = '${res?['url'] ?? ''}';
    return (res?['ok'] == true && url.startsWith('https://')) ? url : null;
  }

  /// 自动化观影云端任务（段德收磁力/面板/RSS/番号/同步）：
  /// 带绑定凭证拉待执行任务，未绑定回空表。
  Future<List<Map<String, dynamic>>> mpPendingTasks() async {
    final res = await _mpPost({'action': 'pull'});
    final tasks = res?['tasks'];
    return [
      if (tasks is List)
        for (final t in tasks)
          if (t is Map) Map<String, dynamic>.from(t),
    ];
  }

  /// 回报云端任务状态（submitted/done/failed，服务端私发通知）。
  Future<bool> mpTaskReport(String id, String status, String note) async {
    final res = await _mpPost({
      'action': 'report',
      'id': id,
      'status': status,
      'note': note,
    });
    return res?['ok'] == true;
  }

  Future<Map<String, dynamic>?> _mpPost(Map<String, dynamic> body) async {
    var credential = _credentialRaw;
    if (credential == null || credential.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        credential = prefs.getString(_kCredential);
      } catch (_) {}
    }
    if (credential == null || credential.isEmpty) return null;
    return _post(
      '/api/mp-tasks',
      {'device_id': await deviceId(), 'credential': credential, ...body},
      continueReasons: const {'bad_credential', 'unbound'},
    );
  }

  Future<void> fetchLatestUpdate() async {
    if (debugPostOverride != null) return;
    for (final base in kTgAuthServerUrls) {
      try {
        final res = await http
            .get(Uri.parse('$base/api/latest'))
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) continue;
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        _applyLatest(decoded);
        return;
      } catch (_) {
        // 切下一路。
      }
    }
  }

  /// 启动时签到状态未知、正在联网确认：确认失败（连不上/额度
  /// 满）撤盖页放行，确认未签到保持盖页。
  bool _checkinPending = false;

  static const _kCheckinSignedDay = 'tg_auth_checkin_signed_day_v1';

  /// 北京时间「今天」（与服务端 checkinDay 同口径）。
  static String checkinToday([DateTime? at]) {
    final t = (at ?? DateTime.now()).toUtc().add(const Duration(hours: 8));
    return '${t.year.toString().padLeft(4, '0')}-'
        '${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')}';
  }

  /// 吃服务端回执里的 checkin 今日状态（/check 与 claim 成功
  /// 回执都带）。字段缺失不动门（旧服务端不锁人）。
  Future<void> _applyCheckinStatus(Map<String, dynamic> res) async {
    final ck = res['checkin'];
    if (ck is! Map) return;
    final signed = ck['signed_today'];
    if (signed is! bool) return;
    _applyExchangeInfo(ck);
    _checkinPending = false;
    final prefs = await SharedPreferences.getInstance();
    if (signed) {
      await prefs.setString(_kCheckinSignedDay, checkinToday());
      checkinGate.value = false;
      final streak = (ck['streak'] as num?)?.toInt() ?? 0;
      final points = (ck['points'] as num?)?.toInt() ?? 0;
      checkinStatusText.value = ck['exempt'] == true
          ? '作者免签到'
          : ck['keepalive_active'] == true
          ? '保活期内 · 到期 ${ck['keepalive_until']}（剩 ${ck['keepalive_days_left']} 天）'
          : '今日已签到${streak > 0 ? ' · 连签 $streak 天' : ''}'
                '${points > 0 ? ' · 积分 $points' : ''}';
    } else if (prefs.getString(_kCheckinSignedDay) == checkinToday()) {
      // 本机今天已确认签过（服务端数据抖动/换路读不到记录）：
      // 不重复盖页锁人，明天再按服务端判定。
      checkinGate.value = false;
      checkinStatusText.value = '今日已签到';
    } else {
      // 全手动（2026-12-19 用户令「自动鉴权一直过不了，全部
      // 改手动」）：未签到只盖页明示，等用户点手动签到按钮，
      // 不自动调签到接口、不自动重试。
      checkinGate.value = true;
      checkinStatusText.value = '今日未签到，点「立即手动签到」签到';
    }
  }

  /// app 内自动签到（打开软件自动完成，不用去群/面板手动签）：
  /// 带绑定凭证调 /api/app-checkin，服务端验凭证+绑定对账+
  /// 实时查群后走同一签到主路（连签/积分/保活/群战绩卡）。
  /// 单飞防并发重复签；瞬时失败最多试 3 次（间隔递增），
  /// 仍失败明示原因并撤签到门放行不锁人，冷却后下轮打开/
  /// 复查自动重试，面板手动签到保留兜底。已签到回 true。
  Future<bool> autoCheckin({bool force = false}) {
    final inFlight = _autoCheckinInFlight;
    if (inFlight != null) return inFlight;
    if (!force &&
        _autoCheckinLastFailAt != null &&
        DateTime.now().difference(_autoCheckinLastFailAt!) <
            debugAutoCheckinCooldown) {
      return Future.value(false);
    }
    final future = _autoCheckinInner().whenComplete(() {
      _autoCheckinInFlight = null;
    });
    _autoCheckinInFlight = future;
    return future;
  }

  Future<bool> _autoCheckinInner() async {
    if (!enforced || _unlockRoute == 'hash') return false;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_kCheckinSignedDay) == checkinToday()) {
      checkinGate.value = false;
      checkinStatusText.value = '今日已签到';
      return true;
    }
    var credential = _credentialRaw ?? prefs.getString(_kCredential);
    if (credential == null || credential.isEmpty) return false;
    checkinStatusText.value = '正在手动签到…';
    String? failReason;
    for (var attempt = 1; attempt <= 1; attempt++) {
      final res = await _post(
        '/api/app-checkin',
        {'device_id': await deviceId(), 'credential': credential},
        continueReasons: const {
          'bad_credential',
          'unbound',
          'not_member',
          'quota_exceeded',
          'lookup_failed',
        },
      );
      final ck = res?['checkin'];
      if (res?['ok'] == true && ck is Map) {
        await prefs.setString(_kCheckinSignedDay, checkinToday());
        checkinGate.value = false;
        _checkinPending = false;
        _autoCheckinLastFailAt = null;
        _applyExchangeInfo(ck);
        final streak = (ck['streak'] as num?)?.toInt() ?? 0;
        final gained = (ck['gained'] as num?)?.toInt() ?? 0;
        final points = (ck['points'] as num?)?.toInt() ?? 0;
        checkinStatusText.value =
            '今日已签到${streak > 0 ? ' · 连签 $streak 天' : ''}'
            '${gained > 0 && ck['already'] != true ? ' · +$gained 分' : ''}'
            '${points > 0 ? ' · 积分 $points' : ''}';
        return true;
      }
      failReason = '${res?['reason'] ?? ''}';
      // 定性失败不重试（退群/换绑由鉴权路处理）；瞬时失败重试。
      if (const {
        'not_member',
        'unbound',
        'bad_credential',
      }.contains(failReason)) {
        break;
      }
    }
    _autoCheckinLastFailAt = DateTime.now();
    // 全手动：失败明示原因，签到页保留，用户再点手动签到
    // 或去机器人面板签到；不自动重试、不循环。
    checkinGate.value = true;
    _checkinPending = false;
    checkinStatusText.value = switch (failReason) {
      'not_member' => '手动签到失败：不在鸿蒙群内，进群后再点手动签到',
      'unbound' || 'bad_credential' => '手动签到失败：绑定记录对不上，手动重新绑定后再签到',
      'quota_exceeded' => '手动签到失败：服务器今日额度满，稍后再点手动签到或去面板签到',
      'lookup_failed' => '手动签到失败：服务器查不到在群状态，稍后再点手动签到或去面板签到',
      _ => '手动签到失败（网络/服务器忙），再点一次手动签到，或去面板签到',
    };
    return false;
  }

  String? _tgId;
  String? get tgId => _tgId;

  /// 放行路线（状态显示与实际放行一致，2026-12-14 用户报
  /// 「鉴权状态显示还没绑定，软件也进去了」）：server=服务端
  /// 绑定凭证，hash=注册 ID 本机验证（服务端无绑定记录，
  /// 面板显未绑定时以本机状态为准）。状态页按路线显文案，
  /// 已放行不许显未绑定。
  String? _unlockRoute;
  String? get unlockRoute => _unlockRoute;

  /// 当前凭证过期时间（秒），状态页显绑定/验证有效期。
  int? _credentialExp;
  int? get credentialExp => _credentialExp;
  Uint8List? _sourceKey;

  /// 服务器下发的内置源解密密钥（在群才有）。
  Uint8List? get sourceKey => _sourceKey;

  String? _deviceId;
  String? _deviceSecret;
  String? _credentialRaw;

  static const _kDeviceId = 'tg_auth_device_id_v1';
  static const _kDeviceSecret = 'tg_auth_device_secret_v1';
  static const _kCredential = 'tg_auth_credential_v1';
  static const _kSourceKey = 'tg_auth_source_key_v1';
  static const _kTgId = 'tg_auth_tg_id_v1';
  static const _kActivationId = 'tg_auth_activation_id_v1';

  /// 激活码 ID（Windows 密匙口径，2026-12-18 用户令）：绑定成功
  /// 后服务端按绑定关系下发、壳自动写入本机；重装同设备 ID
  /// 自动认回旧 ID 激活，不用重新注册不用手填。换设备重绑
  /// 旧作废口径不变。
  final ValueNotifier<String?> activationId = ValueNotifier(null);

  /// 最近一次绑定检查失败原因明示（不静默不黑屏）。
  final ValueNotifier<String?> lastBindMessage = ValueNotifier(null);
  static const _kLastOnlineCheck = 'tg_auth_last_online_check_v1';
  // 第四路哈希兜底绑定：ID 哈希 + 手机型号 + 过期 + 报废名单。
  static const _kHashUnlock = 'tg_auth_hash_unlock_v1';
  static const _kHashVoided = 'tg_auth_hash_voided_v1';
  static const _kHashListCache = 'tg_auth_hash_list_cache_v1';
  String? _hashUnlockHash;
  String? _hashUnlockModel;
  int _hashUnlockExp = 0;
  int _hashUnlockClaimedAt = 0;
  String? _hashUnlockDeviceId;

  /// 哈希宽限最长 72 小时：到期必须服务端验证（查群/一号
  /// 一台），不许靠本地哈希永久绕过退群失效。
  static const hashGraceSeconds = 72 * 3600;

  // 倒计时与运行时复查
  void Function()? _onExpire;
  Duration _window = kTgAuthVerifyWindow;
  Timer? _tickTimer;
  DateTime? _deadline;

  /// 倒计时只算活跃时间（2026-12-18 用户报149卡完了还闪退
  /// 定根）：旧口径墙钟截止，首装卡顿冻结主线程几十秒把
  /// 2分钟窗口吃光，解冻第一帧 timer 发现已过期立即杀进程，
  /// 用户看到卡完就闪退。现每 tick 最多扣1秒，冻结/后台
  /// 间隙不计入，用户真在前台停留满窗口才退出。
  Duration? _activeRemaining;
  DateTime? _lastTickAt;

  /// 跳 Telegram 注册期间暂停的剩余倒计时（2026-12-18 录屏
  /// 定根）：旧口径墙钟倒计时在后台照走，用户在 TG/浏览器里
  /// 注册超过剩余时间，回 app 进程已被 kill、整屏黑屏卡死。
  /// 跳出注册时暂停、回前台按剩余续走，不因跳转误退。
  Duration? _pausedRemaining;
  Timer? _watchdogTimer;
  DateTime? _nextOnlineRecheck;
  Future<TgAuthState>? _checkInFlight;
  final Random _rnd = Random.secure();

  /// 解锁代次：每次成功解锁（claim/check/哈希）+1。复查在途
  /// 期间用户填 ID 验证通过时，在途那次复查读的是绑定落盘前
  /// 的旧状态（或 KV 读滞后），回 unbound/not_member 是旧账，
  /// 不许拿它清掉刚验证好的凭证把人打回鉴权页（用户报「验证
  /// 好了进入软件，一会又出现 TG 鉴权页面，一直反复」定根之一：
  /// 验证页 5 秒自动轮询的复查与手动 claim 竞态，旧复查后到
  /// 清凭证锁人，自动轮询又认绑定解锁，来回反复）。
  int _authGeneration = 0;

  /// 连续阴性复查计数：已解锁且本机凭证仍有效时，单次
  /// unbound/not_member 不立即清凭证锁人（服务端 KV 读滞后、
  /// 绑定刚写还没传播到读副本时复查会误报未绑定），隔
  /// [debugNegativeConfirmDelay] 自动复查确认，连续两次阴性
  /// 才锁（真退群/真换绑顶掉延迟一轮确认照样锁）。无有效
  /// 凭证时阴性照旧立即锁，2 分钟退出门不受影响。
  int _negativeStreak = 0;
  Timer? _negativeConfirmTimer;

  /// 阴性复查确认间隔（单测可调小）。
  @visibleForTesting
  Duration debugNegativeConfirmDelay = const Duration(seconds: 30);

  void _resetNegativeStreak() {
    _negativeStreak = 0;
    _negativeConfirmTimer?.cancel();
    _negativeConfirmTimer = null;
  }

  /// 解锁后回调（主批接内置源重装载）；每次进入 unlocked 触发。
  void Function()? onUnlocked;

  @visibleForTesting
  Future<Map<String, dynamic>?> Function(
    String path,
    Map<String, dynamic> body,
  )?
  debugPostOverride;

  @visibleForTesting
  set debugEnforcedOverride(bool? v) => _debugEnforcedOverride = v;

  /// 单测用测试密钥对签凭证时覆盖公钥；真机恒 null 走随包公钥。
  @visibleForTesting
  String? debugPublicKeyJwkOverride;

  @visibleForTesting
  void resetForTest() {
    _tickTimer?.cancel();
    _watchdogTimer?.cancel();
    _tickTimer = null;
    _watchdogTimer = null;
    _resetNegativeStreak();
    _authGeneration = 0;
    debugNegativeConfirmDelay = const Duration(seconds: 30);
    _onExpire = null;
    _deadline = null;
    _activeRemaining = null;
    _lastTickAt = null;
    _pausedRemaining = null;
    remainingSeconds.value = null;
    checkinGate.value = false;
    _checkinPending = false;
    checkinStatusText.value = null;
    _autoCheckinInFlight = null;
    _autoCheckinRetryTimer?.cancel();
    _autoCheckinRetryTimer = null;
    _autoCheckinLastFailAt = null;
    debugAutoCheckinRetryDelay = const Duration(seconds: 3);
    debugAutoCheckinCooldown = const Duration(minutes: 5);
    state.value = TgAuthState.dormant;
    _tgId = null;
    _unlockRoute = null;
    _credentialExp = null;
    _sourceKey = null;
    _credentialRaw = null;
    _deviceSecret = null;
    _hashUnlockHash = null;
    _hashUnlockModel = null;
    _hashUnlockExp = 0;
    _hashUnlockClaimedAt = 0;
    _hashUnlockDeviceId = null;
    _nextOnlineRecheck = null;
    _checkInFlight = null;
    debugPostOverride = null;
    debugPackageAuthOverride = null;
    _packageAuth = null;
    _packageAuthLoaded = false;
    _packageClaimDead = false;
    _packageClaimLastTrySec = 0;
    packageAuthHint.value = null;
    debugPublicKeyJwkOverride = null;
    _debugEnforcedOverride = null;
    onUnlocked = null;
  }

  void _setState(TgAuthState next) {
    final prev = state.value;
    state.value = next;
    if (next == TgAuthState.unlocked) {
      _cancelCountdown();
      if (prev != TgAuthState.unlocked) onUnlocked?.call();
    } else if (enforced && _onExpire != null) {
      _startCountdown();
    }
  }

  /// 武装 2 分钟退出计时 + 定时随机复查。启动时由 main 调用一次；
  /// 之后每次掉到未验证状态自动重新计时，验证通过自动取消。
  void armExitDeadline({
    required void Function() onExpire,
    Duration window = kTgAuthVerifyWindow,
  }) {
    if (!enforced) return;
    _onExpire = onExpire;
    _window = window;
    if (state.value != TgAuthState.unlocked) _startCountdown();
    _scheduleWatchdog();
  }

  void _startCountdown([Duration? duration]) {
    if (_tickTimer != null) return; // 已在计时，不重置（防刷续命）
    if (_pausedRemaining != null) return; // 跳 TG 注册暂停中，不偷跑
    final span = duration ?? _window;
    _activeRemaining = span;
    _lastTickAt = DateTime.now();
    _deadline = _lastTickAt!.add(span);
    remainingSeconds.value = (span.inMilliseconds / 1000).ceil();
    _tickTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final now = DateTime.now();
      var elapsed = now.difference(_lastTickAt ?? now);
      _lastTickAt = now;
      // 冻结/后台间隙封顶1秒：卡顿时间不吃验证窗口。
      if (elapsed > const Duration(seconds: 1)) {
        elapsed = const Duration(seconds: 1);
      }
      if (elapsed < Duration.zero) elapsed = Duration.zero;
      _activeRemaining = (_activeRemaining ?? span) - elapsed;
      final left = _activeRemaining!;
      if (left <= Duration.zero) {
        _cancelCountdown();
        _onExpire?.call();
        return;
      }
      remainingSeconds.value = (left.inMilliseconds / 1000).ceil();
    });
  }

  /// 跳 Telegram 注册/进群前调用：冻结剩余倒计时，后台停留
  /// 多久都不误退（录屏黑屏定根）。没在计时/已解锁无操作。
  void pauseCountdownForExternalAuth() {
    if (_tickTimer == null || _activeRemaining == null) return;
    final left = _activeRemaining!;
    _pausedRemaining = left <= Duration.zero
        ? const Duration(seconds: 1)
        : left;
    _tickTimer?.cancel();
    _tickTimer = null;
    _deadline = null;
    _activeRemaining = null;
    _lastTickAt = null;
    remainingSeconds.value = (_pausedRemaining!.inMilliseconds / 1000).ceil();
  }

  /// 回前台调用：按暂停时的剩余时间续走倒计时；已解锁则
  /// 直接取消（_setState 解锁路已清，这里兜底）。
  void resumeCountdownAfterExternalAuth() {
    final remaining = _pausedRemaining;
    if (remaining == null) return;
    _pausedRemaining = null;
    if (state.value == TgAuthState.unlocked) {
      remainingSeconds.value = null;
      return;
    }
    _startCountdown(remaining);
  }

  void _cancelCountdown() {
    _tickTimer?.cancel();
    _tickTimer = null;
    _deadline = null;
    _activeRemaining = null;
    _lastTickAt = null;
    _pausedRemaining = null;
    remainingSeconds.value = null;
  }

  /// 定时复查随机点：5~15 分钟随机一轮，防定点摘除/定点伪造。
  void _scheduleWatchdog() {
    _watchdogTimer?.cancel();
    final delay = Duration(minutes: 5 + _rnd.nextInt(11));
    _watchdogTimer = Timer(delay, () {
      unawaited(guardRuntime('periodic'));
      _scheduleWatchdog();
    });
  }

  Map<String, String>? _stableIdentity;
  bool _stableIdentityTried = false;

  /// 提取绑定设备 ID（2026-12-18 用户令）：原生 ANDROID_ID
  /// 双盐哈希，同签名重装不变。旧口径 device_id/密钥全随机
  /// 存 prefs，卸载即全丢，服务端认不出是同一台机、绑定
  /// 记录对不上，用户反馈卸载重装一直绑定不了。现新装先
  /// 按稳定设备标识派生，重装自动认回原绑定与旧 ID。
  Future<Map<String, String>?> _stableDeviceIdentity() async {
    if (_stableIdentityTried) return _stableIdentity;
    _stableIdentityTried = true;
    try {
      final info = await const AppMethodChannel('fqapp/auth')
          .invokeMapMethod<dynamic, dynamic>('packageInfo')
          .timeout(const Duration(seconds: 2));
      final keyHash = '${info?['deviceKeyHash'] ?? ''}';
      final seed = '${info?['deviceSecretSeed'] ?? ''}';
      if (RegExp(r'^[0-9a-f]{64}$').hasMatch(keyHash) &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(seed)) {
        _stableIdentity = {
          'keyHash': keyHash,
          'seed': seed,
          // 包名区分新旧版本绑定槽（稳定版/2027版），服务端
          // 一号最多两槽，面板按包名显哪个版本绑的。
          'packageName': '${info?['packageName'] ?? ''}',
        };
      }
    } catch (_) {
      _stableIdentity = null;
    }
    return _stableIdentity;
  }

  /// 稳定 device_id 派生（单测可验）：hm + 哈希前 30 位。
  static String stableDeviceIdFromKeyHash(String keyHash) =>
      'hm${keyHash.substring(0, 30)}';

  Future<String> deviceId() async {
    if (_deviceId != null) return _deviceId!;
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString(_kDeviceId);
    if (id == null || id.length < 16) {
      final stable = await _stableDeviceIdentity();
      if (stable != null) {
        id = stableDeviceIdFromKeyHash(stable['keyHash']!);
        await prefs.setString(_kDeviceId, id);
        _deviceId = id;
        return id;
      }
      final rnd = Random.secure();
      id = List.generate(
        32,
        (_) => 'abcdefghijklmnopqrstuvwxyz0123456789'[rnd.nextInt(36)],
      ).join();
      await prefs.setString(_kDeviceId, id);
    }
    _deviceId = id;
    return id;
  }

  /// 本机设备密钥（2026-12-17 核查 C-P1）：device_id 曾是
  /// 明文深链里的唯一凭据，泄漏即可冒充 /check 续期。密钥
  /// 只存本机 prefs、经 TLS 上报 claim/check，服务端只存
  /// hash；一键注册深链只带 hash16，泄漏深链推不出密钥。
  Future<String> deviceSecret() async {
    if (_deviceSecret != null) return _deviceSecret!;
    final prefs = await SharedPreferences.getInstance();
    var secret = prefs.getString(_kDeviceSecret);
    if (secret == null || secret.length < 32) {
      // 稳定设备密钥：与 device_id 同源双盐派生，重装同机
      // 自动对上服务端 secret_hash，不再 bad_device_secret。
      // 存量随机密钥在 prefs 里照旧用，不动已绑定用户。
      final stable = await _stableDeviceIdentity();
      if (stable != null) {
        secret = stable['seed']!;
        await prefs.setString(_kDeviceSecret, secret);
        _deviceSecret = secret;
        return secret;
      }
      final rnd = Random.secure();
      secret = List.generate(
        48,
        (_) =>
            'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'[rnd
                .nextInt(62)],
      ).join();
      await prefs.setString(_kDeviceSecret, secret);
    }
    _deviceSecret = secret;
    return secret;
  }

  /// 深链携带的密钥 hash（sha256 前 16 hex，与服务端一致）。
  static String deviceSecretHash16(String secret) =>
      sha256.convert(utf8.encode(secret)).toString().substring(0, 16);

  Future<String> deviceSecretHash() async =>
      deviceSecretHash16(await deviceSecret());

  /// 存量随机 device_id 迁移到稳定设备 ID（2026-12-18 用户
  /// 报卸载重装不能自动激活定根：稳定 ID 只给新装派生，
  /// 存量绑定还挂在随机 ID 上，卸载后新装派生稳定 ID 与
  /// 服务端记录对不上，/check 恒 unbound）。已绑定旧 ID
  /// 联网复查时带上稳定 ID+密钥 hash，服务端验旧绑定后
  /// 把绑定迁到稳定 ID，下次卸载重装同签名自动认回。
  /// 本包包名（稳定版 com.hongmeng.shijie / 新年版
  /// com.hongmeng.shijie2027），claim/check 上报服务端记绑定槽。
  Future<String> appPackage() async {
    final stable = await _stableDeviceIdentity();
    return stable?['packageName'] ?? '';
  }

  Future<Map<String, String>> _stableMigrationFields() async {
    final stable = await _stableDeviceIdentity();
    if (stable == null) return const {};
    final stableId = stableDeviceIdFromKeyHash(stable['keyHash']!);
    if (stableId == await deviceId()) return const {};
    return {
      'stable_device_id': stableId,
      'stable_secret_hash': deviceSecretHash16(stable['seed']!),
    };
  }

  String? _deviceName;

  /// 本机设备名（厂商+型号）：走既有 fqapp/reader 通道 deviceInfo，
  /// 供机器人面板显绑定设备；取不到回空，不挡鉴权。
  Future<String> deviceName() async {
    if (_deviceName != null) return _deviceName!;
    var name = '';
    try {
      final info = await const AppMethodChannel('fqapp/reader')
          .invokeMapMethod<dynamic, dynamic>('deviceInfo')
          .timeout(const Duration(seconds: 1));
      final manufacturer = '${info?['manufacturer'] ?? ''}'.trim();
      final model = '${info?['model'] ?? ''}'.trim();
      name = [manufacturer, model].where((e) => e.isNotEmpty).join(' ');
    } catch (_) {
      name = '';
    }
    _deviceName = name;
    return name;
  }

  Future<Map<String, dynamic>?> _post(
    String path,
    Map<String, dynamic> body, {
    Set<String> continueReasons = const {},
  }) async {
    final override = debugPostOverride;
    if (override != null) return override(path, body);
    // 超时+有限重试：实测鉴权接口经梯子常 9 秒才回，6 秒超时
    // 会在服务器已消费注册码后重试、把成功误报成无效（群反馈
    // 注册没反应/填了无效根因）。15 秒/次最多 2 次，claim 服务
    // 端幂等回放，重试安全；失败回 null 由上层明示。
    // 三路兜底验证（2026-12-13 用户令）：Vercel 主（预设池 TG 版
    // ID 在此认）→ CF 备，任一通即过。连不上/5xx 切路；业务回
    // invalid_reg/unbound/quota 等「这一路不认」也切下一路再判，
    // 不能第一路说不存在就判死（CF 发的码 Vercel 不认、预设池码
    // CF 不认，同理）。全路都回业务失败时回最后一路结果明示。
    Map<String, dynamic>? lastBusiness;
    // 任一路连不上/额度满（429/5xx）时，另一路的业务失败只是
    // 「这一路不认」，不是全路定论：绑定可能只在没通的那一路
    // （面板已绑定、壳却弹未验证定根，12.118）。标 _partial，
    // 上层不许拿它清凭证/锁人。
    var routeFailed = false;
    for (var i = 0; i < kTgAuthServerUrls.length; i++) {
      final base = kTgAuthServerUrls[i];
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final res = await http
              .post(
                Uri.parse('$base$path'),
                headers: const {'content-type': 'application/json'},
                body: jsonEncode(body),
              )
              .timeout(const Duration(seconds: 15));
          if (res.statusCode == 200) {
            final decoded = jsonDecode(res.body) as Map<String, dynamic>;
            final reason = '${decoded['reason'] ?? ''}';
            if (continueReasons.contains(reason) &&
                i + 1 < kTgAuthServerUrls.length) {
              lastBusiness = decoded;
              break; // 切下一路，不在本路重试业务失败。
            }
            return decoded;
          }
          routeFailed = true;
          if (res.statusCode < 500) break; // 4xx 切下一路。
        } catch (_) {
          routeFailed = true;
          // 网络失败走重试上限，耗尽切下一路。
        }
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
    }
    if (lastBusiness != null && routeFailed) {
      return {...lastBusiness, '_partial': true};
    }
    return lastBusiness;
  }

  /// 填注册 ID 完成绑定：Worker 校验一次性 ID → 绑 device↔tg →
  /// 查在鸿蒙群 → 回凭证+密钥。返回给用户看的结果文案。
  /// 从粘贴文本提取注册 ID：去空格/连字符转大写；整段消息粘进来
  /// 时抽其中 10 位码，不让用户手工挑。
  static String extractRegId(String input) {
    final cleaned = input.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
    if (RegExp(r'^[A-Z2-9]{10}$').hasMatch(cleaned)) return cleaned;
    final m = RegExp(r'[A-Z2-9]{10}').firstMatch(cleaned);
    return m?.group(0) ?? cleaned;
  }

  Future<({bool ok, String message})> claimRegId(String regId) async {
    final id = extractRegId(regId);
    if (id.isEmpty) return (ok: false, message: '先填注册 ID');
    if (!RegExp(r'^[A-Z2-9]{10}$').hasMatch(id)) {
      return (ok: false, message: '注册 ID 格式不对（10 位字母数字），重新复制机器人发的 ID');
    }
    final res = await _post(
      '/bind/claim',
      {
        'device_id': await deviceId(),
        'device_secret': await deviceSecret(),
        'reg_id': id,
        // 面板显绑定设备用（厂商+型号，取不到不带、面板显尾号）。
        if ((await deviceName()).isNotEmpty) 'device_name': await deviceName(),
        if ((await appPackage()).isNotEmpty) 'app_package': await appPackage(),
      },
      continueReasons: const {
        'invalid_reg',
        'expired_reg',
        'quota_exceeded',
        'lookup_failed',
      },
    );
    if (res == null ||
        res['reason'] == 'quota_exceeded' ||
        res['reason'] == 'lookup_failed') {
      // 第四路哈希宽限：只在服务端瞬时故障（连不上/额度满/
      // 查群失败）时本地比对放行。定性无效/过期/已用不再走
      // 哈希——旧口径未发放/已作废的预设 ID 也能本地解锁，
      // 绕退群与一号一台（2026-12-17 核查 C-P1）。宽限绑
      // 本机 device 且 72 小时到期，须回服务端验证续期。
      final hashOk = await _claimByHash(id);
      if (hashOk) return (ok: true, message: '验证通过，内置源已解锁');
      if (res == null) {
        return (ok: false, message: '连不上鉴权服务器（已重试），检查梯子/网络后点验证重试');
      }
    }
    if (res['in_group'] == true) {
      final ok = await _applyUnlock(res);
      if (ok) {
        activationId.value = id;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_kActivationId, id);
        return (ok: true, message: '验证通过，内置源已解锁（ID 已绑定本机，重装自动认回）');
      }
      // 服务端已认码放行、壳验凭证不过：明示哪一项不过
      // （2026-12-14 群反馈「机器人发的码软件说凭证校验失败」，
      // 只报这一句用户无从下手）。签名不过多为老版本壳不认
      // 新签发钥，装最新版即可，码不用重领（同设备幂等补发）。
      return (
        ok: false,
        message: switch (_lastUnlockFailReason) {
          'bad_signature' => '软件版本太旧，验不了新凭证：装最新版后填同一个注册 ID 即可（不用重新要码）',
          'expired' => '凭证已过期（或手机时间不对）：校准手机时间后填同一个注册 ID 重试',
          'device_mismatch' => '凭证绑的不是这台设备：私聊机器人重新要一个注册 ID',
          'key_mismatch' => '服务器下发密钥对不上：稍后填同一个注册 ID 重试，仍失败私聊机器人',
          _ => '服务器回包不完整：稍后填同一个注册 ID 重试',
        },
      );
    }
    return switch (res['reason']) {
      'bad_format' => (ok: false, message: '注册 ID 格式不对（10 位字母数字），重新复制机器人发的 ID'),
      'invalid_reg' => (ok: false, message: '注册 ID 不存在（可能已被新码顶掉），私聊机器人重新要一个'),
      'used_reg' => (
        ok: false,
        message: '这个注册 ID 已被使用，私聊机器人重新要一个（换设备走换设备重新绑定）',
      ),
      'expired_reg' => (ok: false, message: '注册 ID 已过期（24 小时有效），私聊机器人重新要一个'),
      'not_member' => (ok: false, message: '不在鸿蒙群内，进鸿蒙群后再重新要注册 ID（无需关注频道）'),
      'lookup_failed' => (ok: false, message: '服务器查不到在群状态，稍后重试'),
      'quota_exceeded' => (
        ok: false,
        message: '服务器今日额度满了，明早 8 点恢复后再验证（已绑定的不受影响）',
      ),
      'already_bound' => (
        ok: false,
        message: '这个 ID 已绑定其他设备：换设备在面板确认后手动复制 ID 重新绑定',
      ),
      _ => (ok: false, message: '验证失败，重新要一个注册 ID 再试'),
    };
  }

  static String regIdHash(String id) =>
      sha256.convert(utf8.encode('$kAuthIdHashSalt$id')).toString();

  /// 第四路哈希 claim：拉公开仓哈希清单比对；命中绑手机型号，
  /// 替换旧 ID 时旧 ID 进报废名单本机永不再认。
  Future<bool> _claimByHash(String id) async {
    final hash = regIdHash(id);
    final prefs = await SharedPreferences.getInstance();
    final voided = prefs.getStringList(_kHashVoided) ?? const <String>[];
    if (voided.contains(hash)) return false;
    // 节流：30 万条全清单约 20MB，只拉哈希首字符分片（约 1/16），
    // 分片拉不到才回落全清单（旧口径兼容）。
    var list = await _fetchHashShard(prefs, hash);
    list ??= await _fetchHashList(prefs);
    if (list == null) return false;
    final hashes = (list['hashes'] as List?)?.cast<String>() ?? const [];
    if (!hashes.contains(hash)) return false;
    final exp = (list['exp'] as num?)?.toInt() ?? 0;
    if (exp > 0 && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) {
      return false;
    }
    final model = await deviceName();
    final old =
        _hashUnlockHash ??
        (jsonDecode(prefs.getString(_kHashUnlock) ?? '{}')
                as Map<String, dynamic>)['hash']
            as String?;
    if (old != null && old != hash && !voided.contains(old)) {
      await prefs.setStringList(_kHashVoided, [...voided, old]);
    }
    _hashUnlockHash = hash;
    _hashUnlockModel = model;
    _hashUnlockExp = exp;
    _hashUnlockClaimedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _hashUnlockDeviceId = await deviceId();
    await prefs.setString(
      _kHashUnlock,
      jsonEncode({
        'hash': hash,
        'model': model,
        'exp': exp,
        'claimed_at': _hashUnlockClaimedAt,
        'device_id': _hashUnlockDeviceId,
      }),
    );
    // 哈希第四路无 TG 身份，签到门不适用。
    _unlockRoute = 'hash';
    checkinGate.value = false;
    _checkinPending = false;
    _authGeneration++;
    _resetNegativeStreak();
    _setState(TgAuthState.unlocked);
    return true;
  }

  Future<Map<String, dynamic>?> _fetchHashShard(
    SharedPreferences prefs,
    String hash,
  ) async {
    final cacheKey = '${_kHashListCache}_shard_${hash[0]}';
    try {
      final res = await http
          .get(Uri.parse('$kAuthIdHashesShardUrlPrefix${hash[0]}.json'))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        await prefs.setString(cacheKey, res.body);
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    final cached = prefs.getString(cacheKey);
    if (cached == null) return null;
    try {
      return jsonDecode(cached) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _fetchHashList(SharedPreferences prefs) async {
    try {
      final res = await http
          .get(Uri.parse(kAuthIdHashesUrl))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        await prefs.setString(_kHashListCache, res.body);
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    final cached = prefs.getString(_kHashListCache);
    if (cached == null) return null;
    try {
      return jsonDecode(cached) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// 哈希绑定是否仍有效：型号对得上（换型号旧 ID 报废）、未过期、
  /// 不在报废名单。型号取不到时不误杀（空型号不判）。
  Future<bool> _hashUnlockValid() async {
    final prefs = await SharedPreferences.getInstance();
    if (_hashUnlockHash == null) {
      final raw = prefs.getString(_kHashUnlock);
      if (raw == null) return false;
      try {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        _hashUnlockHash = m['hash'] as String?;
        _hashUnlockModel = m['model'] as String?;
        _hashUnlockExp = (m['exp'] as num?)?.toInt() ?? 0;
        _hashUnlockClaimedAt = (m['claimed_at'] as num?)?.toInt() ?? 0;
        _hashUnlockDeviceId = m['device_id'] as String?;
      } catch (_) {
        return false;
      }
    }
    final hash = _hashUnlockHash;
    if (hash == null) return false;
    if (_hashUnlockExp > 0 &&
        DateTime.now().millisecondsSinceEpoch ~/ 1000 > _hashUnlockExp) {
      return false;
    }
    final voided = prefs.getStringList(_kHashVoided) ?? const <String>[];
    if (voided.contains(hash)) return false;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (_hashUnlockClaimedAt <= 0) {
      // 存量哈希绑定迁移：首次按新口径检查起算 72 小时宽限
      // 并绑本机 device，不立即锁人；到期未服务端验证即失效。
      _hashUnlockClaimedAt = nowSec;
      _hashUnlockDeviceId = await deviceId();
      await prefs.setString(
        _kHashUnlock,
        jsonEncode({
          'hash': hash,
          'model': _hashUnlockModel ?? '',
          'exp': _hashUnlockExp,
          'claimed_at': _hashUnlockClaimedAt,
          'device_id': _hashUnlockDeviceId,
        }),
      );
    }
    if (nowSec - _hashUnlockClaimedAt > hashGraceSeconds) return false;
    final boundDevice = _hashUnlockDeviceId ?? '';
    if (boundDevice.isNotEmpty && boundDevice != await deviceId()) {
      return false;
    }
    final bound = _hashUnlockModel ?? '';
    final now = await deviceName();
    if (bound.isNotEmpty && now.isNotEmpty && bound != now) {
      // 换手机型号：旧 ID 报废，清绑定进报废名单。
      await prefs.setStringList(_kHashVoided, [...voided, hash]);
      await prefs.remove(_kHashUnlock);
      _hashUnlockHash = null;
      return false;
    }
    return true;
  }

  /// 启动时定状态：缓存凭证有效（验签+未过期+设备+密钥指纹）→
  /// 解锁免退出，后台联网复查；无有效凭证 → 未绑定/锁定，倒计时
  /// 已由 main 武装，联网查一次（已绑定设备可直接续期解锁）。
  Future<TgAuthState> ensureStartupState() async {
    if (!enforced) {
      state.value = TgAuthState.dormant;
      return state.value;
    }
    final prefs = await SharedPreferences.getInstance();
    _tgId = prefs.getString(_kTgId);
    activationId.value = prefs.getString(_kActivationId);
    final cachedOk = await _loadCachedCredential(prefs);
    if (cachedOk) {
      _setState(TgAuthState.unlocked);
      // 今日签到门：本机没记今天签过 → 先盖签到提示页并强制
      // 联网确认（不受 20 分钟节流），签过/确认失败撤页，
      // 明确没签到保持盖页去群里签。已签到当天不再提示。
      final signedToday = prefs.getString(_kCheckinSignedDay) == checkinToday();
      if (signedToday) checkinStatusText.value = '今日已签到';
      if (!signedToday) {
        // 全手动：盖签到页等用户点手动签到，不自动联网签。
        checkinGate.value = true;
        _checkinPending = false;
        checkinStatusText.value = '今日未签到，点「立即手动签到」签到';
      } else {
        // 省额度：20 分钟内刚联网复查过，启动不重复打 /check
        // （凭证 24h 有效，运行时随机复查 20~50 分钟照常）。
        final lastCheck = prefs.getInt(_kLastOnlineCheck) ?? 0;
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (nowSec - lastCheck >= 20 * 60) unawaited(checkNow());
      }
    } else if (await _hashUnlockValid()) {
      _unlockRoute = 'hash';
      _setState(TgAuthState.unlocked);
    } else {
      // 绑定恢复自动（2026-12-20 用户令「重装没有自动取回
      // 云端绑定信息」）：无缓存凭证先按稳定设备 ID 联网
      // /check 取回云端绑定（服务端认 device↔tg 下发凭证
      // 与 activation_id 自动写入），免每次更新/重装手动
      // 输入注册 ID。取回失败/真未绑定才出鉴权页手动绑定；
      // 不自动注册、不自动签到，全手动口径其余不变。
      _setState(_tgId == null ? TgAuthState.unbound : TgAuthState.locked);
      unawaited(checkNow());
    }
    return state.value;
  }

  Future<bool> _loadCachedCredential(SharedPreferences prefs) async {
    final cred = prefs.getString(_kCredential);
    final keyB64 = prefs.getString(_kSourceKey);
    if (cred == null || keyB64 == null) return false;
    Uint8List key;
    try {
      key = base64Decode(keyB64);
    } catch (_) {
      return false;
    }
    if (key.length != 32) return false;
    final payload = _validateCredential(cred, key, await deviceId());
    if (payload == null) return false;
    _credentialRaw = cred;
    _sourceKey = key;
    _unlockRoute = 'server';
    _credentialExp = (payload['exp'] as num?)?.toInt();
    _tgId = '${payload['tg_id'] ?? _tgId ?? ''}';
    return true;
  }

  /// 凭证全校验：签名 + 未过期 + 绑本设备 + 密钥指纹对得上。
  /// 任一不过 = 无有效凭证（2 分钟退出门按此判定）。
  /// 最近一次 _applyUnlock 失败原因（bad_signature/expired/
  /// device_mismatch/key_mismatch/malformed），供明示文案。
  String? _lastUnlockFailReason;

  Map<String, dynamic>? _validateCredential(
    String credential,
    Uint8List sourceKey,
    String deviceId,
  ) {
    // 双公钥：Vercel 新钥主路 / CF 旧钥兜底与缓存凭证，任一验通。
    final override = debugPublicKeyJwkOverride;
    final payload = override != null
        ? verifyCredential(credential, override)
        : verifyCredential(credential, kTgAuthPublicKeyJwkV2) ??
              verifyCredential(credential, kTgAuthPublicKeyJwk);
    if (payload == null) {
      _lastUnlockFailReason = 'bad_signature';
      return null;
    }
    final exp = (payload['exp'] as num?)?.toInt() ?? 0;
    if (DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) {
      _lastUnlockFailReason = 'expired';
      return null;
    }
    if (payload['device_id'] != deviceId) {
      _lastUnlockFailReason = 'device_mismatch';
      return null;
    }
    if (payload['key_fp'] != keyFingerprint(sourceKey)) {
      _lastUnlockFailReason = 'key_mismatch';
      return null;
    }
    _lastUnlockFailReason = null;
    return payload;
  }

  /// 内置源密钥指纹：Worker 签进凭证，壳侧对账，防单独伪造一侧。
  @visibleForTesting
  static String keyFingerprint(Uint8List sourceKey) =>
      sha256.convert(sourceKey).toString().substring(0, 16);

  /// 联网查在鸿蒙群。成功下发新凭证+密钥落缓存并解锁（取消倒计时）；
  /// 服务器明确说不在鸿蒙群/未绑定立即锁并清缓存；联网失败时只有
  /// 缓存凭证仍有效才保持解锁，否则保持未验证（倒计时继续）。
  Future<TgAuthState> checkNow() {
    // 单飞：启动/运行时多点/定时复查并发只打一次 /check，省额度。
    final inFlight = _checkInFlight;
    if (inFlight != null) return inFlight;
    final future = _checkNowInner().whenComplete(() {
      _checkInFlight = null;
    });
    _checkInFlight = future;
    return future;
  }

  /// 个人包自动鉴权：本包带机器人注入的个人标识且本机还没解锁
  /// 时，先拿标识令牌 claim 绑本设备（免输入）。成功解锁回 true；
  /// 无标识/标识已定性失效（已绑他机/退群/过期/已用）回 false
  /// 且本进程不再重试；瞬时失败（连不上/额度/查群失败）节流
  /// 30 秒后随下轮复查重试。已解锁/凭证有效不打扰。
  Future<bool> tryClaimPackageAuth() async {
    if (!enforced || _packageClaimDead) return false;
    if (state.value == TgAuthState.unlocked && _credentialStillValid()) {
      return false;
    }
    if (!_packageAuthLoaded) {
      _packageAuthLoaded = true;
      final override = debugPackageAuthOverride;
      if (override != null) {
        _packageAuth = await override();
      } else {
        try {
          final info = await const AppMethodChannel('fqapp/auth')
              .invokeMapMethod<dynamic, dynamic>('packageInfo')
              .timeout(const Duration(milliseconds: 500));
          _ownCertFp = '${info?['signature'] ?? ''}'.toLowerCase();
          _packageAuth = await readOwnPackageAuth(
            '${info?['sourceDir'] ?? ''}',
          );
        } catch (_) {
          _packageAuth = null;
        }
      }
    }
    final token = _packageAuth?['token'];
    if (token is! String || token.isEmpty) return false;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (nowSec - _packageClaimLastTrySec < 30 && _packageClaimLastTrySec != 0) {
      return false;
    }
    _packageClaimLastTrySec = nowSec;
    packageAuthHint.value = '正在自动鉴权（免输入）…';
    final res = await _post(
      '/bind/claim-package',
      {
        'device_id': await deviceId(),
        'device_secret': await deviceSecret(),
        'package_token': token,
        if (_ownCertFp.isNotEmpty) 'cert_fp': _ownCertFp,
        if ((await deviceName()).isNotEmpty) 'device_name': await deviceName(),
        if ((await appPackage()).isNotEmpty) 'app_package': await appPackage(),
      },
      continueReasons: const {
        'invalid_package',
        'expired_package',
        'used_package',
        'already_bound',
        'cert_mismatch',
        'quota_exceeded',
        'lookup_failed',
      },
    );
    if (res?['in_group'] == true && await _applyUnlock(res!)) {
      packageAuthHint.value = null;
      return true;
    }
    final reason = '${res?['reason'] ?? ''}';
    // 定性失效不再重试，鉴权页明示走机器人重下/换设备确认；
    // 手动填注册 ID 路照常可用，不把人锁死在自动路。
    if (const {
      'invalid_package',
      'expired_package',
      'used_package',
      'already_bound',
      'cert_mismatch',
      'not_member',
    }.contains(reason)) {
      _packageClaimDead = true;
      packageAuthHint.value = switch (reason) {
        'already_bound' =>
          '这个包的账号已绑定其他设备：点「一键自动注册」在机器人面板确认换设备后重新绑定，或填注册 ID 验证。',
        'cert_mismatch' => '这个包的签名证书与账号绑定的证书对不上：私聊机器人点「软件下载」下官方版，打开自动注册绑定。',
        'not_member' => '账号不在鸿蒙群内，进群后手动复制 ID 重新绑定。',
        'expired_package' => '包内鉴权标识已过期，点「一键自动注册」自动注册绑定即可。',
        'used_package' => '包内鉴权标识已被使用，点「一键自动注册」自动注册绑定即可。',
        _ => '包内鉴权标识无效，点「一键自动注册」自动注册，或填注册 ID 验证。',
      };
    } else {
      packageAuthHint.value = '自动鉴权暂时没通（网络/服务器忙），会自动重试；也可以点「一键自动注册」或填注册 ID 验证。';
    }
    return false;
  }

  Future<TgAuthState> _checkNowInner() async {
    if (!enforced) return state.value;
    // 全手动：checkNow 只由用户点重新检查/手动签到触发，
    // 不再自动 claim 个人包标识。
    final generationAtStart = _authGeneration;
    final prefs = await SharedPreferences.getInstance();
    final storedCredential = _credentialRaw ?? prefs.getString(_kCredential);
    final res = await _post(
      '/check',
      {
        'device_id': await deviceId(),
        'device_secret': await deviceSecret(),
        // 存量绑定首次登记设备密钥时作持有证明（服务端验签）。
        if (storedCredential != null && storedCredential.isNotEmpty)
          'credential': storedCredential,
        ...await _stableMigrationFields(),
        if ((await deviceName()).isNotEmpty) 'device_name': await deviceName(),
        if ((await appPackage()).isNotEmpty) 'app_package': await appPackage(),
      },
      continueReasons: const {
        'unbound',
        'bad_device_secret',
        // 一路说不在群不许短路：绑定可能在另一路（部署/存储
        // 分叉时第一路查到的 tg 与第二路不同），切下一路再判，
        // 任一路认绑定即解锁；全路阴性才进阴性确认计数。
        'not_member',
        'quota_exceeded',
        'lookup_failed',
      },
    );
    // 复查在途期间刚验证通过（代次变了）：本次结果读的是
    // 绑定落盘前的旧状态，整份作废，不许清新凭证锁人。
    if (_authGeneration != generationAtStart) return state.value;
    final reason = '${res?['reason'] ?? ''}';
    // 明确阴性只有未绑定/不在群两种；其余（连不上/额度满/
    // 查群失败/未知原因/一路阴性另一路没通）都是瞬时故障：
    // 不锁已有有效凭证，凭证过期才掉锁定。
    final definitiveNegative =
        res != null &&
        res['in_group'] != true &&
        (reason == 'unbound' ||
            reason == 'not_member' ||
            reason == 'bad_device_secret') &&
        res['_partial'] != true;
    if (res?['in_group'] != true) {
      lastBindMessage.value = switch (reason) {
        'bad_device_secret' => '本机绑定记录对不上（重装后设备标识变化）：手动打开面板复制鉴权 ID，回本页粘贴验证绑定',
        'unbound' => '还没绑定：手动打开面板复制鉴权 ID，回本页粘贴验证绑定',
        'not_member' => '不在鸿蒙群内，进群后手动复制 ID 重新绑定',
        'quota_exceeded' => '服务器今日额度满了，稍后再试（已绑定的不受影响）',
        'lookup_failed' => '服务器查不到在群状态，稍后手动重新检查',
        _ => res == null ? '连不上鉴权服务器，检查网络后手动重新检查' : null,
      };
    }
    if (!definitiveNegative && res?['in_group'] != true) {
      // 签到状态未知时接口故障不锁人：启动盖页确认失败撤页
      // 放行（凭证有效期内）；已明确未签到盖页的不撤，页内
      // 轮询等签完自动放行。
      if (_checkinPending) {
        _checkinPending = false;
        checkinGate.value = false;
      }
      if (state.value == TgAuthState.unlocked &&
          !_credentialStillValid() &&
          !await _hashUnlockValid()) {
        _setState(_tgId == null ? TgAuthState.unbound : TgAuthState.locked);
      }
      return state.value;
    }
    if (res!['in_group'] == true) {
      if (!await _applyUnlock(res)) {
        // 服务端认在群、回包凭证验不过（签发钥轮换/回包残缺）：
        // 本机旧凭证还有效就不降级锁人——旧口径直接 locked，
        // 运行时触发又凭旧凭证解锁，下轮复查再锁，鉴权页
        // 反复弹。旧凭证也无效才锁。
        if (!_credentialStillValid() && !await _hashUnlockValid()) {
          _setState(TgAuthState.locked);
        }
      }
    } else if (await _hashUnlockValid()) {
      _resetNegativeStreak();
      _setState(TgAuthState.unlocked); // 第四路哈希兜底不被服务器路锁。
    } else if (state.value == TgAuthState.unlocked &&
        _credentialStillValid() &&
        ++_negativeStreak < 2) {
      // 已验证进入软件后单次阴性：多为绑定 KV 读滞后/读副本
      // 还没传播到，不清凭证不弹鉴权页，隔一轮自动复查确认；
      // 连续第二次阴性才真锁（真退群/换绑顶掉照样锁）。
      _negativeConfirmTimer?.cancel();
      _negativeConfirmTimer = Timer(debugNegativeConfirmDelay, () {
        _negativeConfirmTimer = null;
        unawaited(checkNow());
      });
    } else {
      _resetNegativeStreak();
      await _clearCachedUnlock();
      _setState(reason == 'unbound' ? TgAuthState.unbound : TgAuthState.locked);
    }
    return state.value;
  }

  Future<bool> _applyUnlock(Map<String, dynamic> res) async {
    final cred = res['credential'];
    final keyB64 = res['source_key'];
    if (cred is! String || keyB64 is! String) {
      _lastUnlockFailReason = 'malformed';
      return false;
    }
    Uint8List key;
    try {
      key = base64Decode(keyB64);
    } catch (_) {
      _lastUnlockFailReason = 'malformed';
      return false;
    }
    if (key.length != 32) {
      _lastUnlockFailReason = 'malformed';
      return false;
    }
    // 服务端把绑定迁到稳定设备 ID：先认领新身份再验凭证
    // （凭证绑的是稳定 ID），落盘后重装自动认回。
    final migratedId = '${res['migrated_device_id'] ?? ''}';
    if (migratedId.isNotEmpty && migratedId != await deviceId()) {
      final stable = await _stableDeviceIdentity();
      if (stable != null &&
          stableDeviceIdFromKeyHash(stable['keyHash']!) == migratedId) {
        final prefs0 = await SharedPreferences.getInstance();
        await prefs0.setString(_kDeviceId, migratedId);
        await prefs0.setString(_kDeviceSecret, stable['seed']!);
        _deviceId = migratedId;
        _deviceSecret = stable['seed']!;
      }
    }
    final payload = _validateCredential(cred, key, await deviceId());
    if (payload == null) return false;
    _tgId = '${res['tg_id'] ?? payload['tg_id'] ?? ''}';
    _sourceKey = key;
    _credentialRaw = cred;
    _unlockRoute = 'server';
    _credentialExp = (payload['exp'] as num?)?.toInt();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCredential, cred);
    await prefs.setString(_kSourceKey, keyB64);
    if (_tgId!.isNotEmpty) await prefs.setString(_kTgId, _tgId!);
    // 旧 ID 自动写入：服务端按绑定关系下发 activation_id，
    // 落本机供鉴权页自动填、重装认回。
    final actId = '${res['activation_id'] ?? ''}'.trim().toUpperCase();
    if (RegExp(r'^[A-Z2-9]{10}$').hasMatch(actId)) {
      activationId.value = actId;
      await prefs.setString(_kActivationId, actId);
    }
    lastBindMessage.value = null;
    await prefs.setInt(
      _kLastOnlineCheck,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    _nextOnlineRecheck = DateTime.now().add(
      Duration(minutes: 20 + _rnd.nextInt(31)),
    );
    await _applyCheckinStatus(res);
    _applyLatest(res);
    _authGeneration++;
    _resetNegativeStreak();
    _setState(TgAuthState.unlocked);
    return true;
  }

  Future<void> _clearCachedUnlock() async {
    _sourceKey = null;
    _credentialRaw = null;
    _unlockRoute = null;
    _credentialExp = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kCredential);
    await prefs.remove(_kSourceKey);
  }

  bool _credentialStillValid() {
    final cred = _credentialRaw;
    final key = _sourceKey;
    final dev = _deviceId;
    if (cred == null || key == null || dev == null) return false;
    return _validateCredential(cred, key, dev) != null;
  }

  /// 运行时触发点（启动/内置源装载/播放/定时随机复查共用）：
  /// 每次重新验凭证全套；有效则按随机节流后台联网复查在鸿蒙群；
  /// 无效立即锁 + 倒计时（已武装时）+ 联网尝试恢复。
  /// 返回当前是否解锁。休眠（空壳/桌面）恒 true。
  Future<bool> guardRuntime(String point) async {
    if (!enforced) return true;
    if (state.value == TgAuthState.dormant) {
      await ensureStartupState();
    }
    if (_credentialStillValid()) {
      if (state.value != TgAuthState.unlocked) {
        _setState(TgAuthState.unlocked);
      }
      // 今日没签到：盖签到提示页期间运行时触发不放行内置源，
      // 签到页轮询 /check，签完自动撤页恢复。
      if (checkinGate.value) return false;
      final next = _nextOnlineRecheck;
      if (next == null || DateTime.now().isAfter(next)) {
        _nextOnlineRecheck = DateTime.now().add(
          Duration(minutes: 20 + _rnd.nextInt(31)),
        );
        unawaited(checkNow());
      }
      return true;
    }
    if (await _hashUnlockValid()) {
      _unlockRoute = 'hash';
      if (state.value != TgAuthState.unlocked) {
        _setState(TgAuthState.unlocked);
      }
      return true;
    }
    if (state.value == TgAuthState.unlocked) {
      _setState(_tgId == null ? TgAuthState.unbound : TgAuthState.locked);
    } else if (_onExpire != null) {
      _startCountdown();
    }
    unawaited(checkNow());
    return false;
  }

  /// 内置源运行时密钥：服务器下发密钥 + 核心 boot seed + TG 公钥
  /// 指纹三路派生。任一路缺失（没下发密钥 / 核心没解锁 / 鉴权
  /// 常量被改）→ null，内置源装载门拒绝装载。
  Uint8List? runtimeKey() {
    final boot = AuthGate.instance.boot;
    if (boot == null) return null;
    final key = _sourceKey;
    if (key == null) {
      // 第四路哈希解锁无服务器下发密钥：boot+ID哈希+公钥指纹派生。
      final hash = _hashUnlockHash;
      if (hash == null || state.value != TgAuthState.unlocked) return null;
      return Uint8List.fromList(
        sha256
            .convert(
              utf8.encode(
                '|$hash|${boot.seed}|${AuthGate.tgPublicKeyFingerprint()}',
              ),
            )
            .bytes,
      );
    }
    if (!_credentialStillValid()) return null;
    return Uint8List.fromList(
      sha256.convert([
        ...key,
        ...utf8.encode('|${boot.seed}|${AuthGate.tgPublicKeyFingerprint()}'),
      ]).bytes,
    );
  }

  /// 解绑本机（清缓存凭证与密钥；服务器侧绑定下次新绑顶掉）。
  /// 解绑后回到未验证，2 分钟倒计时重新武装。
  Future<void> unbindLocal() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kTgId);
    _tgId = null;
    if (_hashUnlockHash != null) {
      final voided = prefs.getStringList(_kHashVoided) ?? const <String>[];
      await prefs.setStringList(_kHashVoided, [...voided, _hashUnlockHash!]);
      await prefs.remove(_kHashUnlock);
      _hashUnlockHash = null;
    }
    await _clearCachedUnlock();
    checkinGate.value = false;
    _checkinPending = false;
    _authGeneration++;
    _resetNegativeStreak();
    _setState(enforced ? TgAuthState.unbound : TgAuthState.dormant);
  }

  /// 验 Worker 签发的凭证（ECDSA P-256，`bodyB64url.sigB64url`，
  /// 签名是 raw r||s）。公钥 JWK 随包，私钥只在 Worker secret。
  @visibleForTesting
  static Map<String, dynamic>? verifyCredential(
    String credential,
    String publicKeyJwk,
  ) {
    try {
      final parts = credential.split('.');
      if (parts.length != 2) return null;
      final jwk = jsonDecode(publicKeyJwk) as Map<String, dynamic>;
      final x = _b64urlDecode(jwk['x'] as String);
      final y = _b64urlDecode(jwk['y'] as String);
      final params = pc.ECDomainParameters('prime256v1');
      final q = params.curve.createPoint(
        BigInt.parse(_hex(x), radix: 16),
        BigInt.parse(_hex(y), radix: 16),
      );
      final sig = _b64urlDecode(parts[1]);
      if (sig.length != 64) return null;
      final r = BigInt.parse(_hex(sig.sublist(0, 32)), radix: 16);
      final s = BigInt.parse(_hex(sig.sublist(32)), radix: 16);
      final verifier = pc.ECDSASigner(pc.SHA256Digest())
        ..init(false, pc.PublicKeyParameter(pc.ECPublicKey(q, params)));
      final ok = verifier.verifySignature(
        Uint8List.fromList(utf8.encode(parts[0])),
        pc.ECSignature(r, s),
      );
      if (!ok) return null;
      return jsonDecode(utf8.decode(_b64urlDecode(parts[0])))
          as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// 用下发密钥解内置源加密包：AES-256-GCM，格式 nonce(12)+密文+tag(16)。
  /// 打包脚本 tools/tg_auth_worker/encrypt_builtin.mjs 同格式。
  /// 本批未切 .bin（理由见报告），解密路先备齐。
  @visibleForTesting
  static Uint8List? decryptBuiltinBlob(Uint8List blob, Uint8List key) {
    if (key.length != 32 || blob.length < 12 + 16) return null;
    try {
      final cipher = pc.GCMBlockCipher(pc.AESEngine())
        ..init(
          false,
          pc.AEADParameters(
            pc.KeyParameter(key),
            128,
            blob.sublist(0, 12),
            Uint8List(0),
          ),
        );
      return cipher.process(blob.sublist(12));
    } catch (_) {
      return null;
    }
  }

  static Uint8List _b64urlDecode(String s) =>
      base64Url.decode(base64Url.normalize(s));

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// 凭证指纹（诊断用，不含密钥本体）。
  String? get credentialFingerprint {
    final key = _sourceKey;
    if (key == null) return null;
    return sha256.convert(key).toString().substring(0, 8);
  }
}
