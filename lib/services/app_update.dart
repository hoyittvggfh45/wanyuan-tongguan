import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_variant.dart';

/// 软件内远程更新（魔蚁同步批 B8）：按魔蚁设计在修仙版重写——
/// 更新源是修仙版自己的发布仓，选版跳过草稿/预发布/核发布标签
/// 取版本最大者，启动弹窗带「稍后再说只跳本版」与发布说明里的
/// 强制更新窗口，安卓框内断点续传下载 + SHA-256 校验 + 系统
/// 安装器调起；非安卓打开发布页。

/// 发布仓按版分流（2026-12-16 用户令软件版本更新自动热更新时
/// 定根：此前恒查旧仓 huoyi-juhe，软件更新页永远查不到新版）：
/// 鉴权版鸿蒙视界查 wanyuan-tongguan，测试版鸿蒙影视查
/// hongmeng-yingshi，两版整包更新不串。
String get kAppUpdateRepoSlug => kHmysTest
    ? 'hoyittvggfh45/hongmeng-yingshi'
    : 'hoyittvggfh45/wanyuan-tongguan';

/// 核发布与整包发布同仓分流：整包选版跳过此前缀的标签。
const String kCoreReleaseTagPrefix = 'core-';

String get appUpdateReleasesApiUrl =>
    'https://api.github.com/repos/$kAppUpdateRepoSlug/releases?per_page=100';

String get appUpdateReleasesPageUrl =>
    'https://github.com/$kAppUpdateRepoSlug/releases';

/// 整包更新通道标识：auth=鉴权版鸿蒙视界，test=测试版鸿蒙
/// 影视（与热补丁清单 flavor 同口径，两版不串）。
String get kAppUpdateFlavor => kHmysTest ? 'test' : 'auth';

/// 整包更新公开清单：只放鉴权版。测试版已转私有（用户
/// 2026-12-16 令「赶紧把测试版转私有」），测试 APK 不再进
/// 公开仓 fanren-apk-plugins，整包走私发；测试版热更新走
/// 鉴权版通道（见 hot_update.dart kHotPatchFlavor）。鉴权仓
/// API 限流/连不上时走清单兜底。发布走
/// scripts/publish_app_update.py（只许 auth）。
const List<String> kAppUpdateManifestUrls = <String>[
  'https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/app-update/manifest.json',
  'https://cdn.jsdelivr.net/gh/hoyittvggfh45/fanren-apk-plugins@main/app-update/manifest.json',
  'https://gh-proxy.com/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/app-update/manifest.json',
  'https://gh-proxy.playdreamer.cn/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/app-update/manifest.json',
];

const String _dismissedVersionKey = 'app_update_dismissed_version';
const String _lastCheckMsKey = 'app_update_last_check_ms';
const String _latestVersionKey = 'app_update_latest_version';

/// 版本号：主.次.修订+构建。正则从任意文本里抠第一组，所以
/// `v1.0.12+37`、`1.0.12-37`、标签与发布名都能解析，缺构建号按 0。
@immutable
class AppVersion implements Comparable<AppVersion> {
  const AppVersion(this.major, this.minor, this.patch, [this.build = 0]);

  final int major;
  final int minor;
  final int patch;
  final int build;

  static final RegExp _pattern = RegExp(r'(\d+)\.(\d+)\.(\d+)(?:[+-](\d+))?');

  static AppVersion? tryParse(String? text) {
    if (text == null) return null;
    final match = _pattern.firstMatch(text);
    if (match == null) return null;
    return AppVersion(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4) ?? '0'),
    );
  }

  @override
  int compareTo(AppVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);
    return build.compareTo(other.build);
  }

  bool operator >(AppVersion other) => compareTo(other) > 0;
  bool operator <=(AppVersion other) => compareTo(other) <= 0;

  /// 只输出主.次.修订（不含构建号）：「稍后再说」的存储与比较
  /// 都用这个字符串，同主版本不同构建号视为同一版。
  @override
  String toString() => '$major.$minor.$patch';

  @override
  bool operator ==(Object other) =>
      other is AppVersion &&
      major == other.major &&
      minor == other.minor &&
      patch == other.patch &&
      build == other.build;

  @override
  int get hashCode => Object.hash(major, minor, patch, build);
}

/// 一条整包发布（从 GitHub 发布 JSON 解析）。
@immutable
class AppReleaseInfo {
  const AppReleaseInfo({
    required this.version,
    required this.tag,
    required this.name,
    required this.notes,
    required this.htmlUrl,
    this.apkUrl,
    this.apkName,
    this.apkSize,
    this.apkSha256,
    this.publishedAt,
  });

  final AppVersion version;
  final String tag;
  final String name;
  final String notes;
  final String htmlUrl;
  final String? apkUrl;
  final String? apkName;
  final int? apkSize;
  final String? apkSha256;

  /// Release 发布时间（GitHub `published_at`）；解析不出为 null，
  /// 界面整行隐藏不编造。
  final DateTime? publishedAt;

  bool get hasApk => apkUrl != null && apkName != null;
}

/// 手动下载安装钮显隐（2026-12-21 用户令要支持手动下载
/// 可以安装）：安卓且最新版带安装包就显，不以有无更新为
/// 门——补丁不改整包版本号，没装整包照实能手动下整包
/// 覆盖安装，同版也能手动重装。
bool showManualDownloadInstall({
  required bool isAndroid,
  required AppReleaseInfo? latest,
}) => isAndroid && latest != null && latest.hasApk;

/// 整包更新走哪条路（2026-12-21 用户令「整包更新能不能不用
/// 安装直接和热更新那样更新」）：整包内容（Dart 代码/原生库/
/// 资产/Python/dex）本就能由补丁包热更下发，重启生效不用
/// 安装；只有 AndroidManifest 新权限/新组件/图标是安装期
/// 声明、热更新改不了。判定口径：仓库最新/已下载/在跑补丁
/// 的目标版号覆盖到最新整包版号，即整包内容已走热更新，
/// 不再把下载安装当主路（手动下载安装保留为可选，上一令
/// 不变）；热更新还没查完先查热更新，不抢先弹安装；查完
/// 仍未覆盖（补丁未发或含系统声明变更）才回手动安装整包。
enum WholePackageUpdateRoute {
  /// 无新整包。
  upToDate,

  /// 热更新已覆盖最新整包内容：下载补丁/重启生效，不用安装。
  hotUpdate,

  /// 热更新还没查完：先查热更新，别抢先让用户装整包。
  checkHotFirst,

  /// 热更新查完未覆盖：手动下载安装整包兜底。
  manualInstall,
}

WholePackageUpdateRoute wholePackageUpdateRoute({
  required AppVersion? current,
  required AppReleaseInfo? latest,
  required int hotCoveredTargetVersionCode,
  required bool hotCheckFinished,
}) {
  if (current == null || latest == null || latest.version <= current) {
    return WholePackageUpdateRoute.upToDate;
  }
  final latestCode = latest.version.build;
  if (latestCode > 0 && hotCoveredTargetVersionCode >= latestCode) {
    return WholePackageUpdateRoute.hotUpdate;
  }
  if (!hotCheckFinished) return WholePackageUpdateRoute.checkHotFirst;
  return WholePackageUpdateRoute.manualInstall;
}

/// 整包下载候选路（2026-12-19 用户令「软件更新也要从 app
/// 里面更新」）：GitHub 直链在国内常慢/断，app 内下载按
/// 直链→gh-proxy 两路镜像依次试，.part 断点跨路续传，
/// 全程不跳浏览器。非 GitHub 链接只试原链。
List<String> apkDownloadCandidates(AppReleaseInfo release) {
  final url = release.apkUrl?.trim() ?? '';
  if (url.isEmpty) return const <String>[];
  final candidates = <String>[url];
  if (url.startsWith('https://github.com/')) {
    candidates.add('https://gh-proxy.com/$url');
    candidates.add('https://gh-proxy.playdreamer.cn/$url');
  }
  return candidates;
}

/// 选整包最新版：跳过草稿、预发布、`core-` 标签、版本号解析不出
/// 的，余下取版本号最大的一条（不是列表第一条）。
AppReleaseInfo? selectAppRelease(List<dynamic> releasesJson) {
  AppReleaseInfo? best;
  for (final raw in releasesJson) {
    if (raw is! Map) continue;
    if (raw['draft'] == true || raw['prerelease'] == true) continue;
    final tag = raw['tag_name']?.toString() ?? '';
    if (tag.startsWith(kCoreReleaseTagPrefix)) continue;
    // 热补丁 Release 与整包同仓：补丁名里带基线版本号，绝不能
    // 当整包新版选出来（2026-12-19 app 内更新批）。
    if (tag.startsWith('hotpatch-')) continue;
    final name = raw['name']?.toString() ?? '';
    final version = AppVersion.tryParse(tag) ?? AppVersion.tryParse(name);
    if (version == null) continue;
    String? apkUrl;
    String? apkName;
    int? apkSize;
    String? apkSha256;
    final assets = raw['assets'];
    if (assets is List) {
      // 官方签名包挑选与机器人直下同口径：测试/未签名/debug
      // 资产不作整包更新，其余 hmfq 前缀+arm64 打分取最高，
      // 不取资产列表第一个（混包时防下错包）。
      Map? chosen;
      var chosenScore = -1 << 30;
      for (final asset in assets) {
        if (asset is! Map) continue;
        final assetName = (asset['name']?.toString() ?? '').toLowerCase();
        if (!assetName.endsWith('.apk')) continue;
        if (RegExp(r'unsigned|hmys|yingshi|test|debug').hasMatch(assetName)) {
          continue;
        }
        var score = 0;
        if (assetName.startsWith('hmfq-')) score += 10;
        if (assetName.contains('arm64')) score += 5;
        if (RegExp(r'(^|[-_.])tv([-_.]|$)|leanback').hasMatch(assetName)) {
          score -= 3;
        }
        if (RegExp(r'armeabi|arm[-_]?v7|x86').hasMatch(assetName)) {
          score -= 3;
        }
        if (score > chosenScore) {
          chosenScore = score;
          chosen = asset;
        }
      }
      if (chosen != null) {
        apkName = chosen['name']?.toString();
        apkUrl = chosen['browser_download_url']?.toString();
        final size = chosen['size'];
        apkSize = size is int ? size : null;
        final digest = chosen['digest']?.toString() ?? '';
        if (digest.toLowerCase().startsWith('sha256:')) {
          apkSha256 = digest.substring(7).toLowerCase();
        }
      }
    }
    final info = AppReleaseInfo(
      version: version,
      tag: tag,
      name: name,
      notes: raw['body']?.toString() ?? '',
      htmlUrl: raw['html_url']?.toString() ?? appUpdateReleasesPageUrl,
      apkUrl: apkUrl,
      apkName: apkName,
      apkSize: apkSize,
      apkSha256: apkSha256,
      publishedAt: DateTime.tryParse(raw['published_at']?.toString() ?? ''),
    );
    if (best == null || info.version > best.version) best = info;
  }
  return best;
}

/// 解析公开整包清单 app-update/manifest.json：
/// {"version":1,"releases":[{flavor,version,versionCode,tag,
/// name,notes,htmlUrl,apkUrl,apkName,apkSize,apkSha256,
/// publishedAt}]}。只认本 flavor、版本号解析得出的，取最大
/// 版；字段缺失按空处理不编造（apkUrl 缺则只能打开发布页）。
AppReleaseInfo? parseAppUpdateManifest(Object? decoded, String flavor) {
  final releases = decoded is Map ? decoded['releases'] : null;
  if (releases is! List) return null;
  AppReleaseInfo? best;
  for (final raw in releases) {
    if (raw is! Map) continue;
    if (raw['flavor']?.toString() != flavor) continue;
    final versionText = raw['version']?.toString() ?? '';
    final parsed = AppVersion.tryParse(versionText);
    if (parsed == null) continue;
    final codeRaw = raw['versionCode'];
    final code = codeRaw is num
        ? codeRaw.toInt()
        : int.tryParse('${codeRaw ?? ''}') ?? parsed.build;
    final version = AppVersion(parsed.major, parsed.minor, parsed.patch, code);
    String? text(String key) {
      final value = raw[key]?.toString().trim() ?? '';
      return value.isEmpty ? null : value;
    }

    final sizeRaw = raw['apkSize'];
    final info = AppReleaseInfo(
      version: version,
      tag: text('tag') ?? 'v$version',
      name: text('name') ?? 'v$version',
      notes: text('notes') ?? '',
      htmlUrl: text('htmlUrl') ?? appUpdateReleasesPageUrl,
      apkUrl: text('apkUrl'),
      apkName: text('apkName'),
      apkSize: sizeRaw is num ? sizeRaw.toInt() : null,
      apkSha256: text('apkSha256')?.toLowerCase(),
      publishedAt: DateTime.tryParse(text('publishedAt') ?? ''),
    );
    if (best == null || info.version > best.version) best = info;
  }
  return best;
}

/// 更新错误人话：剥掉 StateError 的「Bad state:」英文外壳，
/// 界面只显中文结论（截图里「Bad state: 更新源返回 404」
/// 就是这么漏出去的）。
String appUpdateErrorText(Object error) {
  var text = error.toString().trim();
  for (final prefix in const ['Bad state: ', 'Exception: ']) {
    if (text.startsWith(prefix)) text = text.substring(prefix.length);
  }
  return text;
}

/// 强制更新窗口：藏在发布说明正文里，行首 `FORCE_AFTER:` /
/// `FORCE_UNTIL:` 后跟日期（纯日期或完整 ISO 时间）。解析不出
/// 的界视为无此界。
({DateTime? after, DateTime? until}) parseForceWindow(String notes) {
  DateTime? after;
  DateTime? until;
  for (final rawLine in notes.split('\n')) {
    final line = rawLine.trim();
    if (line.startsWith('FORCE_AFTER:')) {
      after = _parseForceDate(line.substring(12).trim(), endOfDay: false);
    } else if (line.startsWith('FORCE_UNTIL:')) {
      until = _parseForceDate(line.substring(13).trim(), endOfDay: true);
    }
  }
  return (after: after, until: until);
}

DateTime? _parseForceDate(String text, {required bool endOfDay}) {
  if (text.isEmpty) return null;
  final parsed = DateTime.tryParse(text);
  if (parsed == null) return null;
  final pureDate = RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(text);
  if (pureDate && endOfDay) {
    return DateTime(parsed.year, parsed.month, parsed.day, 23, 59, 59, 999);
  }
  return parsed;
}

/// 是否处于强制更新：最新版不高于当前版、或没有窗口、或当前
/// 时刻不在窗口内，都不强制；只给一个界时只查那一侧。
bool isForceUpdate({
  required AppVersion current,
  required AppReleaseInfo latest,
  required DateTime now,
}) {
  if (latest.version <= current) return false;
  final window = parseForceWindow(latest.notes);
  if (window.after == null && window.until == null) return false;
  if (window.after != null && now.isBefore(window.after!)) return false;
  if (window.until != null && now.isAfter(window.until!)) return false;
  return true;
}

/// 安卓更新桥（通道 fqapp/appupdate，宿主 AppUpdatePlugin）：
/// appInfo 读包版本、installApk 调系统安装器、openUrl 开浏览器。
/// 非安卓/桥缺失时各方法安全降级（appInfo 回 0.0.0、install 回
/// 错误码、openUrl 回 false）。
class AppUpdateBridge {
  AppUpdateBridge([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('fqapp/appupdate');

  final MethodChannel _channel;

  static final AppUpdateBridge instance = AppUpdateBridge();

  Future<AppVersion> currentVersion() async {
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('appInfo');
      final name = AppVersion.tryParse(info?['versionName']?.toString());
      final code = info?['versionCode'];
      final codeInt = code is int ? code : int.tryParse('${code ?? ''}') ?? 0;
      if (name != null) {
        return AppVersion(name.major, name.minor, name.patch, codeInt);
      }
      return AppVersion(0, 0, 0, codeInt);
    } catch (_) {
      return const AppVersion(0, 0, 0, 0);
    }
  }

  /// 成功回 null；失败回 (代码, 文案)。install_permission 表示已
  /// 跳去系统设置请用户授权，回来重点即可。
  Future<({String code, String message})?> installApk(String path) async {
    try {
      await _channel.invokeMethod<void>('installApk', {'path': path});
      return null;
    } on PlatformException catch (e) {
      return (code: e.code, message: e.message ?? '安装失败');
    } catch (e) {
      return (code: 'error', message: '安装失败：$e');
    }
  }

  /// apk 应用查包/拉起/卸载（MuseTV apk 条目 aigw/zhipu-gw，
  /// 2026-12-24 审计：pkg 字段被丢、已装假记账、市场内打
  /// 不开）。走热补丁 dex 通道 fqapp/hotpatch_dex 的
  /// packageInstalled/launchPackage/uninstallPackage，
  /// 旧 dex 无此口时回 null/false 明示，不假报。
  static const _dexChannel = MethodChannel('fqapp/hotpatch_dex');

  /// 真装才记账：包在系统里回版本号，不在/查不了回 null。
  Future<String?> packageInstalledVersion(String pkg) async {
    if (pkg.isEmpty) return null;
    try {
      final version = await _dexChannel.invokeMethod<String>(
        'packageInstalled',
        {'pkg': pkg},
      );
      return (version == null || version.isEmpty) ? null : version;
    } catch (_) {
      return null;
    }
  }

  Future<bool> launchPackage(String pkg) async {
    if (pkg.isEmpty) return false;
    try {
      return await _dexChannel.invokeMethod<bool>('launchPackage', {
            'pkg': pkg,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 调系统卸载确认页；true 只代表卸载页打开了。
  Future<bool> uninstallPackage(String pkg) async {
    if (pkg.isEmpty) return false;
    try {
      return await _dexChannel.invokeMethod<bool>('uninstallPackage', {
            'pkg': pkg,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openUrl(String url) async {
    try {
      final ok = await _channel.invokeMethod<bool>('openUrl', {'url': url});
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }
}

/// 断点续传的决策（纯函数，供测试锁住）：已有字节数与响应状态
/// 决定从 0 重下、续写、还是删掉重来。
enum ResumeAction { restart, append, discardAndFail }

ResumeAction resumeDecision({
  required int existingBytes,
  required int statusCode,
}) {
  if (statusCode == 416) return ResumeAction.discardAndFail;
  if (statusCode == 206 && existingBytes > 0) return ResumeAction.append;
  return ResumeAction.restart;
}

/// 断点续传下载器：先下到 `<目标>.part`，已有 .part 时带 Range
/// 续；200 从 0 重下、206 续写、416 删 .part 报错。最多 4 次
/// 尝试，间隔 1+attempt 秒；可 cancel。
class ResumableDownloader {
  ResumableDownloader({HttpClient Function()? clientFactory})
    : _clientFactory = clientFactory ?? HttpClient.new;

  final HttpClient Function() _clientFactory;
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  Future<File> download(
    Uri url,
    File target, {
    void Function(int received, int total)? onProgress,
  }) async {
    final part = File('${target.path}.part');
    await part.parent.create(recursive: true);
    Object? lastError;
    for (var attempt = 0; attempt < 4; attempt++) {
      if (_cancelled) throw StateError('下载已取消');
      try {
        await _attemptOnce(url, part, onProgress);
        await part.rename(target.path);
        return target;
      } catch (e) {
        lastError = e;
        if (_cancelled) throw StateError('下载已取消');
        if (attempt < 3) {
          await Future<void>.delayed(Duration(seconds: 1 + attempt));
        }
      }
    }
    throw StateError('下载失败：$lastError');
  }

  Future<void> _attemptOnce(
    Uri url,
    File part,
    void Function(int received, int total)? onProgress,
  ) async {
    final existing = await part.exists() ? await part.length() : 0;
    final client = _clientFactory();
    try {
      final request = await client.getUrl(url);
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(HttpHeaders.userAgentHeader, 'xiuxian-app-update');
      if (existing > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      final response = await request.close();
      final action = resumeDecision(
        existingBytes: existing,
        statusCode: response.statusCode,
      );
      if (action == ResumeAction.discardAndFail) {
        await response.drain<void>();
        if (await part.exists()) await part.delete();
        throw StateError('服务器拒绝续传（416），已清掉半截文件，请重试');
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        await response.drain<void>();
        throw StateError('下载返回 ${response.statusCode}');
      }
      var total = response.contentLength;
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      if (range != null && range.contains('/')) {
        total = int.tryParse(range.split('/').last.trim()) ?? total;
      }
      final append = action == ResumeAction.append;
      var received = append ? existing : 0;
      if (append && total < 0) total = existing + response.contentLength;
      final sink = part.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      try {
        await for (final chunk in response) {
          if (_cancelled) throw StateError('下载已取消');
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }
  }
}

/// 更新检查器：拉取、节流、「稍后再说」、下载与校验。
class AppUpdateChecker {
  AppUpdateChecker({
    AppUpdateBridge? bridge,
    HttpClient Function()? clientFactory,
    Future<SharedPreferences> Function()? prefsFactory,
    this._supportDirFactory,
    this._releasesApiUrl,
    this._manifestUrls,
    this._flavor,
  }) : _bridge = bridge ?? AppUpdateBridge.instance,
       _clientFactory = clientFactory ?? HttpClient.new,
       _prefsFactory = prefsFactory ?? SharedPreferences.getInstance;

  final AppUpdateBridge _bridge;
  final HttpClient Function() _clientFactory;
  final Future<SharedPreferences> Function() _prefsFactory;
  final Directory Function()? _supportDirFactory;
  final String? _releasesApiUrl;
  final List<String>? _manifestUrls;
  final String? _flavor;

  static final AppUpdateChecker instance = AppUpdateChecker();

  /// 一次启动最多弹一次：进程内静态标志，第一次尝试即置真。
  static bool _promptAttempted = false;

  /// 当前版本恒认已装整包版号（2026-12-21 用户令补丁不改
  /// 整包版本号）：补丁 target 只是适用范围上界，吃到目标
  /// 153 的补丁不等于装了 153 整包，没装整包前版本仍是
  /// 已装基线，更新页照实提示有新整包可装。
  Future<AppVersion> currentVersion() async {
    return _bridge.currentVersion();
  }

  /// 查整包最新版：先查本版发布仓 Releases API；鉴权版查不到
  /// （限流 403、断网）再走公开仓 app-update 清单兜底。
  /// 测试版已转私有，不走公开清单，整包私发。
  Future<AppReleaseInfo?> fetchLatest() async {
    Object? firstError;
    AppReleaseInfo? fromApi;
    try {
      final decoded = await _getJson(
        _releasesApiUrl ?? appUpdateReleasesApiUrl,
      );
      if (decoded is! List) throw StateError('更新源返回格式不对');
      fromApi = selectAppRelease(decoded);
    } catch (error) {
      firstError = error;
    }
    if ((_flavor ?? kAppUpdateFlavor) == 'test') {
      // 测试版私有：不查公开清单（公开仓已撤 test 条目与 APK）。
      if (fromApi != null) return _cacheLatest(fromApi);
      if (firstError != null) {
        throw StateError('测试版为私有版，整包走私发，热更新走鉴权版通道');
      }
      return null;
    }
    // API 与公开清单两路都查、取版本高者（2026-12-19 app 内
    // 更新批）：整包 Release 与热补丁 Release 同仓，API 列表
    // 可能被补丁条目挤掉整包；清单也可能陈旧（曾停在 139），
    // 取高者两头都不误报。清单比当前版还旧时不当最新版。
    final fromManifest = await _fetchLatestFromManifest();
    AppReleaseInfo? best = fromApi;
    if (fromManifest != null &&
        (best == null || fromManifest.version > best.version)) {
      final current = await currentVersion();
      if (fromManifest.version > current ||
          (current.major == 0 && current.minor == 0)) {
        best = fromManifest;
      }
    }
    if (best != null) return _cacheLatest(best);
    if (firstError != null) throw firstError;
    return null;
  }

  Future<AppReleaseInfo> _cacheLatest(AppReleaseInfo latest) async {
    final prefs = await _prefsFactory();
    await prefs.setString(_latestVersionKey, latest.version.toString());
    return latest;
  }

  Future<AppReleaseInfo?> _fetchLatestFromManifest() async {
    for (final url in _manifestUrls ?? kAppUpdateManifestUrls) {
      try {
        final decoded = await _getJson(url);
        final info = parseAppUpdateManifest(
          decoded,
          _flavor ?? kAppUpdateFlavor,
        );
        if (info != null) return info;
      } catch (_) {
        // 单个镜像失败换下一个；全失败回 null，由调用方
        // 决定抛第一路的错还是当没有新版。
        continue;
      }
    }
    return null;
  }

  Future<Object?> _getJson(String url) async {
    final client = _clientFactory();
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(HttpHeaders.userAgentHeader, 'hongmeng-app-update');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != 200) {
        await response.drain<void>();
        throw StateError('更新源返回 ${response.statusCode}');
      }
      final body = await response.transform(utf8.decoder).join();
      return jsonDecode(body);
    } finally {
      client.close(force: true);
    }
  }

  /// 「稍后再说」只跳本版：存版本字符串（主.次.修订），全等才算
  /// 跳过；更高版本字符串不等，照常再弹。无过期、无次数。
  Future<bool> isDismissed(AppVersion version) async {
    final prefs = await _prefsFactory();
    return prefs.getString(_dismissedVersionKey) == version.toString();
  }

  Future<void> dismiss(AppVersion version) async {
    final prefs = await _prefsFactory();
    await prefs.setString(_dismissedVersionKey, version.toString());
  }

  Future<String?> cachedLatestVersion() async {
    final prefs = await _prefsFactory();
    return prefs.getString(_latestVersionKey);
  }

  /// 启动弹窗用：返回 (当前版本, 最新发布) 或 null（不弹）。
  /// 缓存说有新版时仍实时拉完整信息（弹窗要说明与下载地址）；
  /// 每次启动都实时查一遍（不节流），失败静默。全程吞异常。
  Future<({AppVersion current, AppReleaseInfo latest})?>
  pendingUpdatePrompt() async {
    if (_promptAttempted) return null;
    _promptAttempted = true;
    try {
      final current = await currentVersion();
      final cached = await cachedLatestVersion();
      final cachedVersion = AppVersion.tryParse(cached);
      if (cachedVersion != null && cachedVersion > current) {
        if (await isDismissed(cachedVersion)) return null;
        final latest = await fetchLatest();
        if (latest == null || latest.version <= current) return null;
        if (await isDismissed(latest.version)) return null;
        return (current: current, latest: latest);
      }
      // 不再 24 小时节流（2026-12-19 用户令 app 内更新）：
      // 发版当天打开软件就要能弹新版；一次启动只弹一次、
      // 「稍后再说」只跳本版，防骚扰靠这两条。时刻照记，
      // 供以后排查上次检查时间。
      final prefs = await _prefsFactory();
      await prefs.setInt(
        _lastCheckMsKey,
        DateTime.now().millisecondsSinceEpoch,
      );
      final latest = await fetchLatest();
      if (latest == null || latest.version <= current) return null;
      if (await isDismissed(latest.version)) return null;
      return (current: current, latest: latest);
    } catch (_) {
      return null;
    }
  }

  /// 下载安装包到应用支持目录 app_update/，带断点续传与进度；
  /// 发布带了校验和时验 SHA-256，不符删文件并报错。
  Future<File> downloadApk(
    AppReleaseInfo release, {
    void Function(int received, int total)? onProgress,
    ResumableDownloader? downloader,
  }) async {
    if (!release.hasApk) throw StateError('该版本没有可下载的安装包');
    final support =
        _supportDirFactory?.call() ?? await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/app_update');
    final target = File('${dir.path}/${release.apkName}');
    final expected = release.apkSha256;
    // 已下载好的整包直接复用（授权安装未知应用回来重点安装
    // 不重下 95MB）：大小/校验和对得上才复用，对不上删掉重下。
    if (await target.exists()) {
      final sizeOk =
          release.apkSize == null || await target.length() == release.apkSize;
      var shaOk = true;
      if (expected != null && expected.isNotEmpty) {
        final digest = await sha256.bind(target.openRead()).first;
        shaOk = digest.toString().toLowerCase() == expected;
      }
      if (sizeOk && shaOk && await target.length() > 0) {
        onProgress?.call(await target.length(), await target.length());
        return target;
      }
      await target.delete();
    }
    // 直链→镜像依次试，.part 跨路续传；用户取消立即停不换路。
    final dl = downloader ?? ResumableDownloader();
    Object? lastError;
    File? file;
    for (final candidate in apkDownloadCandidates(release)) {
      try {
        file = await dl.download(
          Uri.parse(candidate),
          target,
          onProgress: (received, total) => onProgress?.call(
            received,
            total > 0 ? total : (release.apkSize ?? total),
          ),
        );
        break;
      } catch (error) {
        lastError = error;
        if (appUpdateErrorText(error).contains('已取消')) rethrow;
      }
    }
    if (file == null) {
      throw StateError('安装包下载失败：${appUpdateErrorText(lastError!)}');
    }
    if (expected != null && expected.isNotEmpty) {
      final digest = await sha256.bind(file.openRead()).first;
      if (digest.toString().toLowerCase() != expected) {
        await file.delete();
        throw StateError('安装包校验失败（SHA-256 不符），已删除');
      }
    }
    return file;
  }
}

/// 安装包大小人话格式（更新弹窗预显用）：85.5 MB / 512 KB / 900 B。
String formatApkSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
}

/// 更新弹窗的包大小+发布时间行；两样都缺返回 null 整行隐藏，
/// 只缺一样就只显有的一样（借鉴糖果更新弹窗，自研实现）。
String? appUpdateMetaLine(AppReleaseInfo info) {
  final parts = <String>[];
  final size = info.apkSize;
  if (size != null && size > 0) parts.add('安装包 ${formatApkSize(size)}');
  final at = info.publishedAt?.toLocal();
  if (at != null) {
    String two(int v) => v.toString().padLeft(2, '0');
    parts.add(
      '发布于 ${at.year}-${two(at.month)}-${two(at.day)} '
      '${two(at.hour)}:${two(at.minute)}',
    );
  }
  return parts.isEmpty ? null : parts.join(' · ');
}
