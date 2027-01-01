// 内置站点热更新（2026-12-16 用户令「内置站点也要支持热
// 更新来更新」）：内置站点库是随包资产，热补丁（libapp.so）
// 带不了资产，此前修站点只能等整包。改走与热补丁/整包更新
// 同仓远程通道：公开仓 fanren-apk-plugins 的
// builtin-sites/manifest.json 清单 + Release 资产
// （site_library.sql.gz + roster.json 成套），壳启动/回前台/
// 前台定时自动查，下载后验大小/SHA-256/站点库签名/名单对
// 平，原子落盘顶替随包资产（随包留作兜底），当场重装站点
// +登记对账+直播重抽，不用重装、不用重启。发布走
// scripts/publish_builtin_sites.py。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'app_log.dart';
import '../security/hardening.dart';
import 'app_update.dart';
import 'listening_session.dart';
import 'live_sources.dart';
import 'site_library.dart';
import 'site_library_hot_files.dart';
import 'source_registry.dart';

enum BuiltinSiteUpdatePhase {
  /// 还没查过/已是最新。
  upToDate,

  /// 正在检查/下载/安装。
  checking,

  /// 本轮已装上新内置站点并当场生效。
  updated,

  /// 本轮失败，下轮自动再试，不打扰用户。
  failed,
}

class BuiltinSiteUpdateState {
  const BuiltinSiteUpdateState({
    this.phase = BuiltinSiteUpdatePhase.upToDate,
    this.installedVersion,
    this.stationCount,
    this.message = '',
  });

  final BuiltinSiteUpdatePhase phase;

  /// 已装热更新版本号，null=还没装过热更新（用随包库）。
  final int? installedVersion;

  /// 已装热库站数（没装过为 null）。
  final int? stationCount;
  final String message;

  BuiltinSiteUpdateState copyWith({
    BuiltinSiteUpdatePhase? phase,
    int? installedVersion,
    int? stationCount,
    String? message,
  }) {
    return BuiltinSiteUpdateState(
      phase: phase ?? this.phase,
      installedVersion: installedVersion ?? this.installedVersion,
      stationCount: stationCount ?? this.stationCount,
      message: message ?? this.message,
    );
  }
}

/// 清单里一个可下载文件（sql.gz / roster.json 同形）。
class BuiltinSiteUpdateFile {
  const BuiltinSiteUpdateFile({
    required this.urls,
    required this.sha256,
    required this.size,
  });

  final List<String> urls;
  final String sha256;
  final int size;

  static BuiltinSiteUpdateFile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = raw['url'];
    final sha = raw['sha256'];
    final size = raw['size'];
    if (url is! String || url.isEmpty || sha is! String || size is! num) {
      return null;
    }
    final mirrors = raw['mirrors'];
    return BuiltinSiteUpdateFile(
      urls: <String>[
        url,
        if (mirrors is List)
          ...mirrors.whereType<String>().where((u) => u.isNotEmpty),
      ],
      sha256: sha.toLowerCase(),
      size: size.toInt(),
    );
  }

  bool get isValid => urls.isNotEmpty && sha256.length == 64 && size > 0;
}

/// 清单里的一套内置站点热更新。格式（builtin-sites/
/// manifest.json）：{"version":1,"updates":[{version,
/// stationCount,notes,publishedAt,minShellVersionCode,
/// maxShellVersionCode,sql:{url,mirrors,sha256,size},
/// roster:{...}}]}。双版共用同一套内置站点，不分 flavor。
class BuiltinSiteUpdateEntry {
  const BuiltinSiteUpdateEntry({
    required this.version,
    required this.stationCount,
    required this.sql,
    required this.roster,
    this.notes = '',
    this.minShellVersionCode = 0,
    this.maxShellVersionCode = 0,
  });

  /// 单调递增版本号，只装比已装大的，不倒退。
  final int version;
  final int stationCount;
  final BuiltinSiteUpdateFile sql;
  final BuiltinSiteUpdateFile roster;
  final String notes;

  /// 适用整包 versionCode 区间，0=不限。max 挡整包升级后
  /// 旧热库倒退覆盖新随包库：新整包随包已含更新站点时，
  /// 旧条目自动失效，等下一套热更新发布。
  final int minShellVersionCode;
  final int maxShellVersionCode;

  static BuiltinSiteUpdateEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = raw['version'];
    final count = raw['stationCount'];
    final sql = BuiltinSiteUpdateFile.fromJson(raw['sql']);
    final roster = BuiltinSiteUpdateFile.fromJson(raw['roster']);
    if (version is! num || count is! num || sql == null || roster == null) {
      return null;
    }
    int intOf(Object? value) => value is num ? value.toInt() : 0;
    return BuiltinSiteUpdateEntry(
      version: version.toInt(),
      stationCount: count.toInt(),
      sql: sql,
      roster: roster,
      notes: raw['notes'] is String ? raw['notes'] as String : '',
      minShellVersionCode: intOf(raw['minShellVersionCode']),
      maxShellVersionCode: intOf(raw['maxShellVersionCode']),
    );
  }
}

/// 从清单挑本机能装的最新一套：版本比已装大、整包版本在
/// 适用区间内、两文件字段齐全。随包资产已是同一份 sql
/// （整包已含这套站点）时不重复下载，挑不到回 null。
BuiltinSiteUpdateEntry? selectBuiltinSiteUpdate(
  List<BuiltinSiteUpdateEntry> entries, {
  required int installedVersion,
  required int shellVersionCode,
  String? bundledSqlSha256,
}) {
  BuiltinSiteUpdateEntry? best;
  for (final entry in entries) {
    if (entry.version <= installedVersion) continue;
    if (entry.stationCount <= 0) continue;
    if (!entry.sql.isValid || !entry.roster.isValid) continue;
    if (shellVersionCode > 0) {
      if (entry.minShellVersionCode > 0 &&
          shellVersionCode < entry.minShellVersionCode) {
        continue;
      }
      if (entry.maxShellVersionCode > 0 &&
          shellVersionCode > entry.maxShellVersionCode) {
        continue;
      }
    }
    if (bundledSqlSha256 != null &&
        entry.sql.sha256 == bundledSqlSha256.toLowerCase()) {
      continue;
    }
    if (best == null || entry.version > best.version) best = entry;
  }
  return best;
}

class BuiltinSiteUpdateService {
  BuiltinSiteUpdateService({
    http.Client? client,
    Future<Directory> Function()? supportDirectoryProvider,
    Future<int> Function()? shellVersionCodeProvider,
    Future<String?> Function()? bundledSqlShaProvider,
    Future<void> Function()? applyInstalled,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _supportDirectoryProvider =
           supportDirectoryProvider ?? getApplicationSupportDirectory,
       _shellVersionCodeProvider =
           shellVersionCodeProvider ??
           (() async =>
               (await AppUpdateBridge.instance.currentVersion()).build),
       _bundledSqlShaProvider = bundledSqlShaProvider ?? _bundledAssetSha,
       _applyInstalled = applyInstalled ?? _applyInstalledDefault,
       _now = now ?? DateTime.now;

  static final BuiltinSiteUpdateService instance = BuiltinSiteUpdateService();

  /// 自动检查节流与热补丁同口径：启动查一次，回前台/前台
  /// 定时距上次满 10 分钟再查；手动检查不受节流。清单只是
  /// 小 JSON，站点库本体只在真有新版时下一次。
  static const autoCheckInterval = Duration(minutes: 10);

  static const manifestUrls = <String>[
    'https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/builtin-sites/manifest.json',
    'https://cdn.jsdelivr.net/gh/hoyittvggfh45/fanren-apk-plugins@main/builtin-sites/manifest.json',
    'https://gh-proxy.com/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/builtin-sites/manifest.json',
    'https://gh-proxy.playdreamer.cn/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/builtin-sites/manifest.json',
  ];

  final http.Client _client;
  final Future<Directory> Function() _supportDirectoryProvider;
  final Future<int> Function() _shellVersionCodeProvider;
  final Future<String?> Function() _bundledSqlShaProvider;
  final Future<void> Function() _applyInstalled;
  final DateTime Function() _now;

  final ValueNotifier<BuiltinSiteUpdateState> state = ValueNotifier(
    const BuiltinSiteUpdateState(),
  );

  Future<void>? _inFlight;
  DateTime? _lastAutoCheck;

  static Future<String?> _bundledAssetSha() async {
    try {
      // 双读解密后算明文哈希，与远程清单明文口径一致。
      final data = await HardeningAssets.loadBytes(
        SiteLibraryService.bundledSiteLibraryAssetPath,
      );
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      if (bytes.isEmpty) return null;
      return sha256.convert(bytes).toString();
    } catch (_) {
      return null;
    }
  }

  /// 装完当场生效：重装内置站点（热库顶替随包/副槽换新）
  /// →登记对账。不用重启。直播与影视分开（2026-12-17
  /// 用户令）：影视热更新不重置、不重抽直播内置，只做一次
  /// 落盘复验，直播表不被影视装载清零。
  static Future<void> _applyInstalledDefault() async {
    await SiteLibraryService.instance.reloadAfterBuiltinHotUpdate();
    await SourceRegistry.instance.syncSqlSites();
    await LiveSources.ensureBuiltinLoaded(force: true);
  }

  /// 启动/回前台/前台定时自动检查：未到节流点直接返回。
  Future<void> checkAutomatically() {
    // 听书会话在场不查不装（2026-12-25 二报仍重启）：站点库
    // 下载+解包+重装登记+直播重抽是整套重活，每 10 分钟一轮
    // 叠在听书上同样能把进程推过查杀线；会话结束呈现器补查。
    // 手动检查不受此限。
    if (ListeningSession.instance.active) return Future.value();
    final last = _lastAutoCheck;
    if (last != null && _now().difference(last) < autoCheckInterval) {
      return Future.value();
    }
    _lastAutoCheck = _now();
    return _checkAndInstall();
  }

  /// 手动检查（软件更新页进页/点检查更新）：不受节流。
  Future<BuiltinSiteUpdateState> checkManually() async {
    await _checkAndInstall();
    return state.value;
  }

  Future<void> _checkAndInstall() {
    return _inFlight ??= _run().whenComplete(() => _inFlight = null);
  }

  Future<void> _run() async {
    try {
      final support = await _supportDirectoryProvider();
      final installed = await readBuiltinSiteHotMeta(support);
      state.value = state.value.copyWith(
        phase: BuiltinSiteUpdatePhase.checking,
        installedVersion: installed?.version,
        stationCount: installed?.stationCount,
        message: '',
      );
      final entries = await _fetchManifest();
      final shellVersionCode = await _shellVersionCodeProvider();
      final bundledSqlSha = await _bundledSqlShaProvider();
      // B9：已装热套对当前整包已作废（整包换了随包库/越过
      // 适用上限）时，选版基线归零——同一版热套若仍适用
      // 新整包可重装生效，不被「只装比已装大」永久挡住；
      // 与随包同内容的那套仍被 bundledSqlSha256 判据跳过。
      final installedUsable =
          installed == null ||
          builtinSiteHotUsable(
            installed,
            shellVersionCode: shellVersionCode,
            bundledSqlSha256: bundledSqlSha,
          );
      final entry = selectBuiltinSiteUpdate(
        entries,
        installedVersion: installedUsable ? (installed?.version ?? 0) : 0,
        shellVersionCode: shellVersionCode,
        bundledSqlSha256: bundledSqlSha,
      );
      if (entry == null) {
        state.value = state.value.copyWith(
          phase: BuiltinSiteUpdatePhase.upToDate,
          message: installed == null ? '已是最新（随包站点）' : '已是最新',
        );
        return;
      }
      // 在途轮次听书开始后才走到下载：下载+装载前再核会话，
      // 在场整轮延后不吃节流，会话结束呈现器补查（三报）。
      if (ListeningSession.instance.active) {
        _lastAutoCheck = null;
        state.value = state.value.copyWith(
          phase: BuiltinSiteUpdatePhase.upToDate,
          message: '听书中，站点库更新延后',
        );
        return;
      }
      final sqlBytes = await _downloadVerified(entry.sql, '内置站点库');
      final rosterBytes = await _downloadVerified(entry.roster, '内置站点名单');
      await _validatePair(entry, sqlBytes, rosterBytes);
      await installBuiltinSiteHotFiles(
        support,
        sqlBytes: sqlBytes,
        rosterBytes: rosterBytes,
        meta: BuiltinSiteHotMeta(
          version: entry.version,
          sqlSha256: entry.sql.sha256,
          rosterSha256: entry.roster.sha256,
          stationCount: entry.stationCount,
          notes: entry.notes,
          // B9：适用上限与安装时随包 sha 落进 meta，整包
          // 升级后装载链据此判旧热套作废，不顶替新随包库。
          maxShellVersionCode: entry.maxShellVersionCode,
          bundledSqlSha256: bundledSqlSha ?? '',
          libraryVersion: siteLibraryRosterVersionOf(utf8.decode(rosterBytes)),
        ),
      );
      await _applyInstalled();
      state.value = BuiltinSiteUpdateState(
        phase: BuiltinSiteUpdatePhase.updated,
        installedVersion: entry.version,
        stationCount: entry.stationCount,
        message: '内置站点已热更新（${entry.stationCount} 站），已生效不用重启',
      );
      AppLog.i(
        'builtin-site-update',
        '内置站点热更新已装 version=${entry.version} '
            'stations=${entry.stationCount}',
      );
    } catch (error) {
      // 失败不打扰、不动现有站点：旧热库/随包库照常能用。
      // 失败不吃满节流，2 分钟后回前台/定时轮再试。
      _lastAutoCheck = _now().subtract(
        autoCheckInterval - const Duration(minutes: 2),
      );
      state.value = state.value.copyWith(
        phase: BuiltinSiteUpdatePhase.failed,
        message: '内置站点热更新检查失败，稍后自动再试',
      );
      AppLog.w('builtin-site-update', '检查/下载/安装失败', error: error);
    }
  }

  Future<List<BuiltinSiteUpdateEntry>> _fetchManifest() async {
    Object? lastError;
    var allNotFound = true;
    for (final url in manifestUrls) {
      try {
        final response = await _client
            .get(Uri.parse(url), headers: const {'Cache-Control': 'no-cache'})
            .timeout(const Duration(seconds: 20));
        if (response.statusCode == 404) continue;
        allNotFound = false;
        if (response.statusCode != 200) {
          throw HttpException('清单 HTTP ${response.statusCode}');
        }
        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        final updates = decoded is Map ? decoded['updates'] : null;
        if (updates is! List) return const <BuiltinSiteUpdateEntry>[];
        return updates
            .map(BuiltinSiteUpdateEntry.fromJson)
            .whereType<BuiltinSiteUpdateEntry>()
            .toList();
      } catch (error) {
        allNotFound = false;
        lastError = error;
      }
    }
    // 清单还没上架：不是故障，当没有更新静默等发布。
    if (allNotFound) return const <BuiltinSiteUpdateEntry>[];
    throw lastError ?? StateError('内置站点清单拉不到');
  }

  /// 依次试各镜像下载并验大小+SHA，任一镜像验过即用；
  /// 全失败抛最后一个错，现有站点一字不动。
  Future<List<int>> _downloadVerified(
    BuiltinSiteUpdateFile file,
    String label,
  ) async {
    Object? lastError;
    for (final url in file.urls) {
      try {
        final response = await _client
            .get(Uri.parse(url))
            .timeout(const Duration(minutes: 3));
        if (response.statusCode != 200) {
          throw HttpException('$label HTTP ${response.statusCode}');
        }
        final bytes = response.bodyBytes;
        if (bytes.length != file.size) {
          throw StateError('$label 大小不对 ${bytes.length} != ${file.size}');
        }
        if (sha256.convert(bytes).toString() != file.sha256) {
          throw StateError('$label SHA-256 校验不过');
        }
        return bytes;
      } catch (error) {
        lastError = error;
      }
    }
    throw lastError ?? StateError('$label 下载失败');
  }

  /// 装前整套校验：站点库转储全量验签（与导入同口径，代码
  /// 分发不许只验传输哈希）+名单站数/id 与库内对平+清单
  /// 申报站数对平。任一不过整套拒装，旧站点照常能用。
  Future<void> _validatePair(
    BuiltinSiteUpdateEntry entry,
    List<int> sqlBytes,
    List<int> rosterBytes,
  ) async {
    final gzipped =
        sqlBytes.length > 2 && sqlBytes[0] == 0x1f && sqlBytes[1] == 0x8b;
    if (!gzipped) throw StateError('内置站点库不是 gzip 转储，已拒绝');
    final dump = await parseSiteLibrarySqlDump(
      Stream.value(sqlBytes),
      gzipped: true,
    );
    final validated = validateSiteLibraryDumpRows(dump);
    if (validated.count != entry.stationCount) {
      throw StateError(
        '内置站点站数对不上：清单写 ${entry.stationCount}、'
        '库内 ${validated.count}，已拒绝',
      );
    }
    final roster = parseBundledRosterStations(utf8.decode(rosterBytes));
    if (roster.length != validated.count) {
      throw StateError(
        '内置站点名单站数对不上：名单 ${roster.length}、'
        '库内 ${validated.count}，已拒绝',
      );
    }
    final dumpIds = <String>{
      for (final row in dump.stationRows) '${row['site_id']}',
    };
    final rosterIds = <String>{for (final station in roster) station.siteId};
    if (dumpIds.length != rosterIds.length || !dumpIds.containsAll(rosterIds)) {
      throw StateError('内置站点名单与库内站点对不上，已拒绝');
    }
  }
}

/// 根导航绑定：启动/回前台/前台每 10 分钟自动查内置站点
/// 热更新，装完当场生效并弹一句提示（不用重启，与热补丁
/// 弹窗重启区分）。与 HotUpdatePresenter 同点位绑定。
class BuiltinSiteUpdatePresenter with WidgetsBindingObserver {
  BuiltinSiteUpdatePresenter._();
  static final BuiltinSiteUpdatePresenter instance =
      BuiltinSiteUpdatePresenter._();

  GlobalKey<NavigatorState>? _navigatorKey;
  bool _listening = false;
  Timer? _timer;
  int? _announcedVersion;

  void bind(GlobalKey<NavigatorState> navigatorKey) {
    _navigatorKey = navigatorKey;
    if (_listening) return;
    _listening = true;
    BuiltinSiteUpdateService.instance.state.addListener(_onState);
    ListeningSession.instance.addListener(_onListeningChanged);
    WidgetsBinding.instance.addObserver(this);
    _timer ??= Timer.periodic(
      BuiltinSiteUpdateService.autoCheckInterval,
      (_) => unawaited(BuiltinSiteUpdateService.instance.checkAutomatically()),
    );
    unawaited(BuiltinSiteUpdateService.instance.checkAutomatically());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(BuiltinSiteUpdateService.instance.checkAutomatically());
    }
  }

  /// 听书会话结束后补上被延后的自动检查。
  void _onListeningChanged() {
    if (ListeningSession.instance.active) return;
    unawaited(BuiltinSiteUpdateService.instance.checkAutomatically());
  }

  void _onState() {
    final state = BuiltinSiteUpdateService.instance.state.value;
    if (state.phase != BuiltinSiteUpdatePhase.updated) return;
    final version = state.installedVersion;
    if (version == null || _announcedVersion == version) return;
    final context = _navigatorKey?.currentContext;
    if (context == null || !context.mounted) return;
    _announcedVersion = version;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _navigatorKey?.currentContext;
      if (ctx == null || !ctx.mounted) return;
      ScaffoldMessenger.maybeOf(
        ctx,
      )?.showSnackBar(SnackBar(content: Text(state.message)));
    });
  }
}
