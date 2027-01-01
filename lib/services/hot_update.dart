// 热更新（2026-12-15 用户令「不用重装重启即生效」→「从仓库
// 热更新」，不用 Shorebird 账号）：补丁就是一份新的 Dart AOT
// libapp.so，清单与补丁文件都放公开仓库 fanren-apk-plugins
// （hotpatch/manifest.json + Release 资产，与插件市场/在线库/
// 核心市场同仓同镜像口径）。壳启动/回前台查清单，下载补丁验
// SHA-256 后经原生 fqapp/hot_patch 落到 filesDir，重启进程时
// 引擎优先加载补丁代码（--aot-shared-library-name，见
// HotPatch.kt），不用重装。
//
// 全版本热更新（2026-12-19 用户令「所有热更新版本要支持所有
// 版本，没有升级上来的版本可以通过热更新更新版本号」+「哪些
// 不能通过热更新的要让他通过热更新更新」）：
// - 条目可带适用基线范围 min/maxBaseVersionCode 与目标版
//   targetVersion/targetVersionCode，未升级的旧基线在范围内
//   直接吃最新补丁，重启后版本号显示与更新判定认目标版；
//   没吃到本机制的旧客户端靠发布侧逐基线条目（同 libapp、
//   各基线自己的补丁号，见 scripts/hotpatch_all_bases.mjs）。
// - kind=bundle 补丁包：zip 内可带 libapp.so、native/*.so
//   （引擎/插件/Rust/QuickJS 等原生库，启动前预加载）、
//   assets/**（资产覆盖层优先于包内）、python/**（Chaquopy
//   sys.path 优先，含纯 Python 包与扩展 .so）、dex/*.dex
//   （Kotlin/Java 新通道代码，入口类约定见 HotPatch.kt）、
//   exec/*（可执行工具）。整包下载验签+逐文件 SHA-256 后
//   原子落盘，任一必需件加载失败回滚包内并拉黑该补丁。
// - 唯一系统硬边界：AndroidManifest 新权限/新组件/启动器
//   图标是安装期声明，热更新改不了已装包的清单；条目带
//   permissions 时壳只核对已声明与否并明示，缺的仍须整包。
//   其余原生/assets/Python/dex 一律走补丁包热更，不发整包。
// 补丁启动崩两次原生自动回滚包内并拉黑。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:flutter/services.dart';
import 'package:archive/archive_io.dart';
import 'package:http/http.dart' as http;

import '../security/hardening.dart';
import 'hot_asset_override.dart';
import 'app_log.dart';
import 'listening_session.dart';

/// 清补丁 dex 的 dex-opt 旧 oat 缓存（2026-12-24 用户
/// 10:19 截图 MusicK「本版还没有音乐模块宿主」、10:20
/// 「ktv也坏的」）：每包 dex 都叫 classes.dex、共用
/// filesDir/hotpatch/dex-opt，旧 oat 与新 dex 对不上时
/// DexClassLoader 整份拒开，Entry（含 VpmModuleHost）
/// 没注册，唱KTV/MusicK 一起报宿主缺失——09:16 KTV
/// 还能打开、吃 72 重启后宿主没了就是这条。154 整包
/// 的 HotPatch.kt 改不了（补丁带不了包内 Kotlin），
/// Dart 在新补丁落盘后、重启前清掉 dex-opt，重启时
/// dex 重新优化加载，宿主回来。bundleDirPath 为原生
/// status 下发的 …/hotpatch/bundle-* 目录。
Future<bool> clearHotPatchDexOptAt(String bundleDirPath) async {
  if (bundleDirPath.isEmpty) return false;
  try {
    final optDir = Directory('${Directory(bundleDirPath).parent.path}/dex-opt');
    if (await optDir.exists()) {
      await optDir.delete(recursive: true);
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// 热补丁通道恒鉴权版：测试版转私有后走鉴权版热更新
/// （用户 2026-12-16 令），公开清单不再有 test 条目。
const String kHotPatchFlavor = 'auth';

/// 热补丁清单签名公钥（ECDSA P-256 JWK，2027-01-01 换钥：旧私钥备份丢失无从找回，自 2026.12.156 整包起换新钥匙，151-154 旧装机不再吃新补丁，须升整包；2026-12-17 核查
/// C-P1：清单无签名+第三方代理下发，代理/仓库被改即可下发
/// 任意 libapp.so 远程代码）。私钥只在发布机签名备份目录
/// （hotpatch-signing-key.pem，不入仓），发布走
/// scripts/sign_hotpatch_entry.mjs 给清单条目签名。镜像
/// （gh-proxy 等）保留只作传输——被墙用户靠镜像下补丁，
/// 完整性靠签名+SHA-256，代理改内容过不了验签。
const String kHotPatchPublicKeyJwk =
    '{"kty":"EC","crv":"P-256",'
    '"x":"oANJ6ya27htQFZN52IJOcMXspB9kDBOFFCfwM_V_zRI",'
    '"y":"-6_jLJFkD4y402mDG_tNv18S-8jU7IdH5eUPAhitw_s"}';

/// 过渡豁免：148 补丁4 是带验签代码的首个补丁，它自己的
/// 清单条目发布时旧壳不验签；新代码对 148 基线补丁≤4 的
/// 无签名条目放行（已装补丁号不小于它时本就不选），补丁5
/// 起及以后基线一律须签名，发布脚本已同步签名。
const int kHotPatchUnsignedBase = 202612148;
const int kHotPatchUnsignedMaxPatch = 4;

enum HotUpdatePhase {
  /// 本包不带更新器（非 Android）：静默。
  unavailable,

  /// 已是最新（或还没查过）。
  upToDate,

  /// 正在检查/下载补丁。
  checking,

  /// 补丁已下载落盘，重启进程即生效。
  restartRequired,

  /// 本轮检查/下载失败，下轮自动再试，不打扰用户。
  failed,
}

class HotUpdateState {
  const HotUpdateState({
    this.phase = HotUpdatePhase.unavailable,
    this.currentPatch,
    this.nextPatch,
    this.message = '',
    this.progressReceived = 0,
    this.progressTotal = 0,
    this.notes = '',
    this.latestPatch,
    this.lastCheckedAt,
    this.currentTargetVersionCode = 0,
    this.currentTargetVersion = '',
    this.nextTargetVersionCode = 0,
    this.nextTargetVersion = '',
    this.latestTargetVersionCode = 0,
  });

  final HotUpdatePhase phase;

  /// 当前正在跑的补丁号，null=基线原码。
  final int? currentPatch;

  /// 已下载、下次启动生效的补丁号。
  final int? nextPatch;
  final String message;

  /// 补丁下载进度（字节）：30MB 补丁慢网要下几分钟，没进度
  /// 界面恒显「正在检查」会被当成下载不了（2026-12-17 截图）。
  final int progressReceived;
  final int progressTotal;

  /// 已下载补丁的更新内容（清单 notes，签名覆盖防篡改）：
  /// 重启弹窗与软件更新页展示，用户要知道更新了什么
  /// （2026-12-17 用户令「热更新弹窗要加上更新了什么内容」）。
  final String notes;

  /// 仓库推送信号/清单里本基线最新补丁号（软件更新页可见）。
  final int? latestPatch;

  /// 上次自动/手动检查时间（软件更新页可见，证明后台在查）。
  final DateTime? lastCheckedAt;

  /// 在跑补丁带来的目标版（跨基线热更后版本号认它，不认
  /// 已装整包基线）：0/空=基线原码或同基线补丁。
  final int currentTargetVersionCode;
  final String currentTargetVersion;

  /// 已下载待重启补丁的目标版，重启后版本号更新到它。
  final int nextTargetVersionCode;
  final String nextTargetVersion;

  /// 仓库最新补丁的目标版号（与 latestPatch 配对排序）。
  final int latestTargetVersionCode;
  int? get progressPercent => progressTotal > 0
      ? (progressReceived * 100 ~/ progressTotal).clamp(0, 100)
      : null;

  /// 热更新已覆盖到的最高目标版号（在跑/已下载待重启/仓库
  /// 最新三者取大）：整包更新路由判定用，覆盖到最新整包即
  /// 整包内容走热更新、不用安装（2026-12-21 用户令）。
  int get coveredTargetVersionCode {
    var covered = currentTargetVersionCode;
    if (nextTargetVersionCode > covered) covered = nextTargetVersionCode;
    if (latestTargetVersionCode > covered) {
      covered = latestTargetVersionCode;
    }
    return covered;
  }

  HotUpdateState copyWith({
    HotUpdatePhase? phase,
    int? currentPatch,
    int? nextPatch,
    String? message,
    int? progressReceived,
    int? progressTotal,
    String? notes,
    int? latestPatch,
    DateTime? lastCheckedAt,
    int? currentTargetVersionCode,
    String? currentTargetVersion,
    int? nextTargetVersionCode,
    String? nextTargetVersion,
    int? latestTargetVersionCode,
  }) {
    return HotUpdateState(
      phase: phase ?? this.phase,
      currentPatch: currentPatch ?? this.currentPatch,
      nextPatch: nextPatch ?? this.nextPatch,
      message: message ?? this.message,
      progressReceived: progressReceived ?? this.progressReceived,
      progressTotal: progressTotal ?? this.progressTotal,
      notes: notes ?? this.notes,
      latestPatch: latestPatch ?? this.latestPatch,
      lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
      currentTargetVersionCode:
          currentTargetVersionCode ?? this.currentTargetVersionCode,
      currentTargetVersion: currentTargetVersion ?? this.currentTargetVersion,
      nextTargetVersionCode:
          nextTargetVersionCode ?? this.nextTargetVersionCode,
      nextTargetVersion: nextTargetVersion ?? this.nextTargetVersion,
      latestTargetVersionCode:
          latestTargetVersionCode ?? this.latestTargetVersionCode,
    );
  }
}

/// 补丁通道网关：仓库补丁实现见 [RepoHotUpdateGateway]。
abstract interface class HotUpdateGateway {
  bool get isAvailable;
  Future<int?> currentPatch();
  Future<bool> hasUpdate();
  Future<void> download({
    void Function(int received, int total)? onProgress,
    void Function(String stage)? onInstalling,
  });
  Future<int?> nextPatch();

  /// 已下载待重启补丁的更新内容（清单 notes），没有回空串。
  String get nextPatchNotes;

  /// 仓库最新补丁号（推送信号/清单所见），没查到回 null。
  int? get latestPatch;

  /// 只查仓库推送信号（hotpatch/latest.json 小文件）：发布脚本
  /// 上架补丁同批更新该信号，app 短周期轮询它实现等效推送
  /// （无 FCM 真推送通道，2026-12-18 用户令仓库要推送更新包）。
  /// 回信号里的最新补丁（目标版号+补丁号，跨基线补丁号会
  /// 重置、必须配对比较），查不到回 null 不抛错。
  Future<HotPatchSignal?> pollPushSignal();

  /// 在跑补丁的目标版（跨基线热更后的有效版本号），
  /// 基线原码回 targetVersionCode=基线、targetVersion 空。
  Future<({int targetVersionCode, String targetVersion})> currentTarget();

  /// 已下载待重启补丁的目标版，没有回 0/空。
  Future<({int targetVersionCode, String targetVersion})> nextTarget();

  /// 仓库最新补丁的目标版号，与 latestPatch 配对。
  int get latestTargetVersionCode;
}

/// 推送信号/补丁排序键：先比目标版号，再比补丁号。
typedef HotPatchSignal = ({int targetVersionCode, int patch});

/// 补丁排序比较：a 是否比 b 新（目标版优先于补丁号）。
bool hotPatchNewer(int aTarget, int aPatch, int bTarget, int bPatch) =>
    aTarget != bTarget ? aTarget > bTarget : aPatch > bPatch;

/// 黑名单键：目标版:补丁号（跨基线同补丁号不误杀）。
String hotPatchBlacklistKey(int targetVersionCode, int patch) =>
    '$targetVersionCode:$patch';

/// jsDelivr 清单/信号地址加 5 分钟桶 cache-buster：jsDelivr
/// @main 边缘缓存能滞后数小时（2026-12-24 实测 raw 已补丁78、
/// jsDelivr 还停补丁73，raw 不通的用户吃不到市场去重/端口/
/// 唱KTV dex 三件修复，群反馈原样还在）。带查询串绕过边缘
/// 旧缓存，5 分钟一桶不把 CDN 打穿；其余镜像不加。
String hotPatchCacheBustUrl(String url, DateTime now) {
  if (!url.contains('cdn.jsdelivr.net')) return url;
  final bucket = now.millisecondsSinceEpoch ~/ (5 * 60 * 1000);
  return url.contains('?') ? '$url&v=$bucket' : '$url?v=$bucket';
}

/// 非 Android 时的网关：恒不可用，全链静默。
class UnavailableHotUpdateGateway implements HotUpdateGateway {
  const UnavailableHotUpdateGateway();

  @override
  bool get isAvailable => false;
  @override
  Future<int?> currentPatch() async => null;
  @override
  Future<bool> hasUpdate() async => false;
  @override
  Future<void> download({
    void Function(int, int)? onProgress,
    void Function(String)? onInstalling,
  }) async {}
  @override
  Future<int?> nextPatch() async => null;
  @override
  String get nextPatchNotes => '';
  @override
  int? get latestPatch => null;
  @override
  Future<HotPatchSignal?> pollPushSignal() async => null;
  @override
  Future<({int targetVersionCode, String targetVersion})>
  currentTarget() async => (targetVersionCode: 0, targetVersion: '');
  @override
  Future<({int targetVersionCode, String targetVersion})> nextTarget() async =>
      (targetVersionCode: 0, targetVersion: '');
  @override
  int get latestTargetVersionCode => 0;
}

/// 仓库补丁清单里的一条补丁。清单格式（hotpatch/manifest.json）：
/// {"version":1,"patches":[{flavor,baseVersionCode,baseVersion,
/// patch,flutter,url,mirrors,sha256,size,notes}]}。发布走
/// scripts/hot_update.sh pack 打包后上传 Release 并更新清单。
class HotPatchEntry {
  const HotPatchEntry({
    required this.flavor,
    required this.baseVersionCode,
    required this.patch,
    required this.flutterVersion,
    required this.urls,
    required this.sha256,
    required this.size,
    this.baseVersion = '',
    this.notes = '',
    this.sig = '',
    this.enc = '',
    this.plainSha256 = '',
    this.plainSize = 0,
    this.minBaseVersionCode = 0,
    this.maxBaseVersionCode = 0,
    this.targetVersion = '',
    this.targetVersionCode = 0,
    this.kind = '',
    this.files = const <HotPatchBundleFile>[],
    this.permissions = const <String>[],
  });

  /// 恒 auth：测试版已转私有（用户 2026-12-16 令），走鉴权版
  /// 热更新通道，不再单独发测试版补丁进公开仓。
  final String flavor;

  /// 条目主基线整包 versionCode；带范围时只是目标版基线，
  /// 适用与否认 min/max 范围（见 appliesToBase）。
  final int baseVersionCode;

  /// 补丁序号，同一基线内递增。
  final int patch;

  /// 打补丁用的 Flutter 版本，须与基线包引擎一致。
  final String flutterVersion;

  /// 下载地址（Release 资产直链 + 加速镜像），依次试。
  final List<String> urls;
  final String sha256;
  final int size;
  final String baseVersion;
  final String notes;

  /// 清单条目签名（ECDSA P-256 raw r||s 的 base64url），
  /// 覆盖 flavor/基线/补丁号/flutter/sha256/size/全部 URL。
  final String sig;

  /// 补丁本体加密（2026-12-18 A 档）：'hmenc1'=下载文件是
  /// HMENC1 容器，sha256/size 指密文，plainSha256/plainSize
  /// 指解密后 libapp.so；空=旧明文补丁（双读过渡照常下）。
  /// 公开仓 Release 不再明文送样，签名覆盖本组字段防降级。
  final String enc;
  final String plainSha256;
  final int plainSize;
  bool get encrypted => enc == 'hmenc1';

  /// 全版本热更新：适用基线范围（0=不限该侧）。带范围的条目
  /// 任何在范围内的已装基线都能吃，不必先整包升级到目标版；
  /// 不带范围的旧条目仍只认 baseVersionCode 精确相等。
  final int minBaseVersionCode;
  final int maxBaseVersionCode;

  /// 本补丁把用户带到的版本号（如 2026.12.150）：重启后
  /// 版本号显示/更新判定认它。空/0=同基线补丁，认基线版。
  final String targetVersion;
  final int targetVersionCode;

  /// ''=单 libapp.so 补丁；'bundle'=补丁包 zip（原生库/
  /// 资产/Python/dex 一并热更，见文件头）。
  final String kind;
  bool get isBundle => kind == 'bundle';

  /// 补丁包内文件清单（路径+SHA-256+大小），签名覆盖，
  /// 解包后逐文件验，清单外文件一律不落盘。
  final List<HotPatchBundleFile> files;

  /// 本补丁需要的新权限（清单声明是安装期硬边界）：壳核对
  /// 已装包是否已声明，未声明的明示须整包，其余照常热更。
  final List<String> permissions;

  /// 有效目标版号：没带 target 的旧条目认基线版号。
  int get effectiveTargetVersionCode =>
      targetVersionCode > 0 ? targetVersionCode : baseVersionCode;

  /// 是否带全版本/补丁包新字段：带了必须 v3 签名覆盖，
  /// 镜像改范围/目标版/文件清单都过不了验签。
  bool get hasV3Fields =>
      minBaseVersionCode > 0 ||
      maxBaseVersionCode > 0 ||
      targetVersionCode > 0 ||
      targetVersion.isNotEmpty ||
      kind.isNotEmpty ||
      files.isNotEmpty ||
      permissions.isNotEmpty;

  /// 本条目是否适用于已装基线 [installedBase]：带范围认
  /// 范围（上界缺省认目标版号，已装比目标还新不降级吃旧
  /// 代码），不带范围认精确相等（旧条目口径不变）。
  bool appliesToBase(int installedBase) {
    if (minBaseVersionCode <= 0 && maxBaseVersionCode <= 0) {
      return baseVersionCode == installedBase;
    }
    if (minBaseVersionCode > 0 && installedBase < minBaseVersionCode) {
      return false;
    }
    final max = maxBaseVersionCode > 0
        ? maxBaseVersionCode
        : effectiveTargetVersionCode;
    return installedBase <= max;
  }

  static HotPatchEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final flavor = raw['flavor'];
    final base = raw['baseVersionCode'];
    final patch = raw['patch'];
    final flutter = raw['flutter'];
    final url = raw['url'];
    final sha = raw['sha256'];
    final size = raw['size'];
    if (flavor is! String ||
        base is! num ||
        patch is! num ||
        flutter is! String ||
        url is! String ||
        sha is! String ||
        size is! num) {
      return null;
    }
    final mirrors = raw['mirrors'];
    return HotPatchEntry(
      flavor: flavor,
      baseVersionCode: base.toInt(),
      patch: patch.toInt(),
      flutterVersion: flutter,
      urls: <String>[
        url,
        if (mirrors is List)
          ...mirrors.whereType<String>().where((u) => u.isNotEmpty),
      ],
      sha256: sha.toLowerCase(),
      size: size.toInt(),
      baseVersion: raw['baseVersion'] is String
          ? raw['baseVersion'] as String
          : '',
      notes: raw['notes'] is String ? raw['notes'] as String : '',
      sig: raw['sig'] is String ? raw['sig'] as String : '',
      enc: raw['enc'] is String ? raw['enc'] as String : '',
      plainSha256: raw['plainSha256'] is String
          ? (raw['plainSha256'] as String).toLowerCase()
          : '',
      plainSize: raw['plainSize'] is num
          ? (raw['plainSize'] as num).toInt()
          : 0,
      minBaseVersionCode: raw['minBaseVersionCode'] is num
          ? (raw['minBaseVersionCode'] as num).toInt()
          : 0,
      maxBaseVersionCode: raw['maxBaseVersionCode'] is num
          ? (raw['maxBaseVersionCode'] as num).toInt()
          : 0,
      targetVersion: raw['targetVersion'] is String
          ? raw['targetVersion'] as String
          : '',
      targetVersionCode: raw['targetVersionCode'] is num
          ? (raw['targetVersionCode'] as num).toInt()
          : 0,
      kind: raw['kind'] is String ? raw['kind'] as String : '',
      files: raw['files'] is List
          ? (raw['files'] as List)
                .map(HotPatchBundleFile.fromJson)
                .whereType<HotPatchBundleFile>()
                .toList()
          : const <HotPatchBundleFile>[],
      permissions: raw['permissions'] is List
          ? (raw['permissions'] as List).whereType<String>().toList()
          : const <String>[],
    );
  }
}

/// 补丁包内一个文件：相对路径决定落点与加载方式——
/// libapp.so=Dart 代码，native/*.so=启动前预加载，
/// assets/**=资产覆盖层，python/**=Chaquopy sys.path 优先，
/// dex/*.dex=Kotlin/Java 入口类，exec/*=可执行工具。
class HotPatchBundleFile {
  const HotPatchBundleFile({
    required this.path,
    required this.sha256,
    required this.size,
  });

  final String path;
  final String sha256;
  final int size;

  static HotPatchBundleFile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['path'];
    final sha = raw['sha256'];
    final size = raw['size'];
    if (path is! String || sha is! String || size is! num) return null;
    if (!hotPatchBundlePathAllowed(path)) return null;
    return HotPatchBundleFile(
      path: path,
      sha256: sha.toLowerCase(),
      size: size.toInt(),
    );
  }
}

/// 补丁包文件路径白名单：只认六类落点，拒绝绝对路径/穿越/
/// 任意文件写（签名再对也不许往包外写）。
bool hotPatchBundlePathAllowed(String path) {
  if (path.isEmpty || path.startsWith('/') || path.contains('\\')) {
    return false;
  }
  final parts = path.split('/');
  if (parts.any((e) => e.isEmpty || e == '.' || e == '..')) return false;
  if (path == 'libapp.so') return true;
  if (parts.length == 2 && parts[0] == 'native' && path.endsWith('.so')) {
    return true;
  }
  if (parts.length >= 2 && parts[0] == 'assets') return true;
  if (parts.length >= 2 && parts[0] == 'python') return true;
  if (parts.length == 2 && parts[0] == 'dex' && path.endsWith('.dex')) {
    return true;
  }
  if (parts.length == 2 && parts[0] == 'exec') return true;
  return false;
}

/// 补丁瘦身继承口径（2026-12-24 用户令「补丁不要那么大」
/// +「前面的补丁打进去了后面就不要合了」）：新补丁包只带
/// 本批真正变了的件，前面补丁已打进去且没变的 native 核心/
/// dex/资产不再重复合进包，落盘时从现行 bundle 原样继承。
/// 只继承 native/*.so、dex/*.dex、assets/** 三类持久件；
/// libapp 每批必带新件不继承，exec 工具不继承（聚多星
/// 已删，旧包的 exec/juduoxing 不许借继承复活），python
/// 不继承（删改频繁，带了才生效）。旧包资产双份
/// assets/assets/X 归一成单份 assets/X 继承，与新包单份
/// 口径一致；新包已带的同路径以新件为准不继承旧件。
/// 返回 归一后路径 -> 现行 bundle 内相对路径。
Map<String, String> hotPatchCarryOverPaths(
  Iterable<String> previousPaths,
  Set<String> newPaths,
) {
  final out = <String, String>{};
  for (final raw in previousPaths) {
    var path = raw.replaceAll('\\', '/');
    while (path.startsWith('assets/assets/')) {
      path = path.substring('assets/'.length);
    }
    if (!hotPatchBundlePathAllowed(path)) continue;
    final parts = path.split('/');
    final inherit =
        (parts.length == 2 && parts[0] == 'native') ||
        (parts.length == 2 && parts[0] == 'dex') ||
        (parts.length >= 2 && parts[0] == 'assets');
    if (!inherit) continue;
    if (newPaths.contains(path)) continue;
    // 同一归一路径旧包有双份时先到先得，内容本就一致。
    out.putIfAbsent(path, () => raw.replaceAll('\\', '/'));
  }
  return out;
}

/// 清单条目签名原文（与 scripts/sign_hotpatch_entry.mjs
/// 一字不差）：字段逐行，URL 顺序即清单顺序。
String hotPatchEntryCanonical(HotPatchEntry e) => <String>[
  'hotpatch-v1',
  e.flavor,
  '${e.baseVersionCode}',
  '${e.patch}',
  e.flutterVersion,
  e.sha256,
  '${e.size}',
  ...e.urls,
  // 更新内容进弹窗展示，签名一并覆盖，代理改不了文案。
  e.notes,
].join('\n');

/// 加密补丁签名原文（hotpatch-v2）：在 v1 基础上带 enc/
/// plainSha256/plainSize，代理把加密条目降级成明文/换明文
/// 哈希都过不了验签。发布脚本 sign_hotpatch_entry.mjs 同口径：
/// 条目带 enc 时签 v2，不带签 v1（旧明文补丁过渡）。
String hotPatchEntryCanonicalV2(HotPatchEntry e) => <String>[
  'hotpatch-v2',
  e.flavor,
  '${e.baseVersionCode}',
  '${e.patch}',
  e.flutterVersion,
  e.sha256,
  '${e.size}',
  ...e.urls,
  e.notes,
  e.enc,
  e.plainSha256,
  '${e.plainSize}',
].join('\n');

/// 全版本/补丁包签名原文（hotpatch-v3）：带适用范围、目标
/// 版、kind、包内文件清单与权限声明，镜像把范围改宽、把
/// 目标版改高、往包里塞文件都过不了验签。发布脚本
/// sign_hotpatch_entry.mjs 同口径：条目带任一新字段签 v3。
String hotPatchEntryCanonicalV3(HotPatchEntry e) => <String>[
  'hotpatch-v3',
  e.flavor,
  '${e.baseVersionCode}',
  '${e.patch}',
  e.flutterVersion,
  e.sha256,
  '${e.size}',
  ...e.urls,
  e.notes,
  e.enc,
  e.plainSha256,
  '${e.plainSize}',
  '${e.minBaseVersionCode}',
  '${e.maxBaseVersionCode}',
  e.targetVersion,
  '${e.targetVersionCode}',
  e.kind,
  ...e.files.map((f) => '${f.path}:${f.sha256}:${f.size}'),
  ...e.permissions.map((perm) => 'perm:$perm'),
].join('\n');

/// 旧签名原文（不含 notes）：148 补丁5 必须用旧原文签名，
/// 否则已装补丁4 的旧验签代码不认新原文、永远吃不到补丁5；
/// 补丁5 起代码双认，补丁6 起发布改新原文签名。
String hotPatchEntryCanonicalLegacy(HotPatchEntry e) => <String>[
  'hotpatch-v1',
  e.flavor,
  '${e.baseVersionCode}',
  '${e.patch}',
  e.flutterVersion,
  e.sha256,
  '${e.size}',
  ...e.urls,
].join('\n');

/// 验清单条目签名。无签名仅过渡豁免内放行（见
/// [kHotPatchUnsignedBase]），其余无签名/坏签名一律拒。
bool verifyHotPatchEntry(
  HotPatchEntry e, {
  String publicKeyJwk = kHotPatchPublicKeyJwk,
}) {
  if (e.sig.isEmpty) {
    return !e.hasV3Fields &&
        e.baseVersionCode == kHotPatchUnsignedBase &&
        e.patch <= kHotPatchUnsignedMaxPatch;
  }
  try {
    final jwk = jsonDecode(publicKeyJwk) as Map<String, dynamic>;
    List<int> b64(String v) =>
        base64Url.decode(v.padRight(v.length + (4 - v.length % 4) % 4, '='));
    String hex(List<int> bytes) =>
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final params = pc.ECDomainParameters('prime256v1');
    final q = params.curve.createPoint(
      BigInt.parse(hex(b64(jwk['x'] as String)), radix: 16),
      BigInt.parse(hex(b64(jwk['y'] as String)), radix: 16),
    );
    final sig = b64(e.sig);
    if (sig.length != 64) return false;
    final verifier = pc.ECDSASigner(pc.SHA256Digest())
      ..init(false, pc.PublicKeyParameter(pc.ECPublicKey(q, params)));
    final signature = pc.ECSignature(
      BigInt.parse(hex(sig.sublist(0, 32)), radix: 16),
      BigInt.parse(hex(sig.sublist(32)), radix: 16),
    );
    bool check(String canonical) => verifier.verifySignature(
      Uint8List.fromList(utf8.encode(canonical)),
      signature,
    );
    // 带全版本/补丁包字段只认 v3 原文（范围/目标版/文件
    // 清单签名覆盖）；加密条目只认 v2（防降级）；明文认 v1。
    if (e.hasV3Fields) return check(hotPatchEntryCanonicalV3(e));
    if (e.encrypted) return check(hotPatchEntryCanonicalV2(e));
    return check(hotPatchEntryCanonical(e)) ||
        check(hotPatchEntryCanonicalLegacy(e));
  } catch (_) {
    return false;
  }
}

/// 补丁 URL 白名单：https + 已知仓库/镜像主机 + 路径带本仓
/// 名。镜像保留（被墙靠它），但清单被改指向任意主机时即使
/// 有旧签名重放也下不了；签名本身覆盖 URL，双保险。
bool hotPatchUrlAllowed(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https') return false;
  const hosts = <String>{
    'github.com',
    'raw.githubusercontent.com',
    'cdn.jsdelivr.net',
    'gh-proxy.com',
    'gh-proxy.org',
    'gh-proxy.playdreamer.cn',
  };
  if (!hosts.contains(uri.host)) return false;
  return url.contains('hoyittvggfh45/fanren-apk-plugins') ||
      url.contains('hoyittvggfh45/wanyuan-tongguan');
}

/// 从清单里挑本机能用的最新补丁：flavor/Flutter 版本对上、
/// 已装基线在条目适用范围内（旧条目精确相等、范围条目认
/// 范围）、（目标版号,补丁号）比当前在跑/已下载的新、不在
/// 启动崩溃黑名单里。跨基线补丁号会重置（如 149 补丁7 →
/// 目标 150 补丁1），排序必须先比目标版号。挑不到回 null。
HotPatchEntry? selectHotPatch(
  List<HotPatchEntry> entries, {
  required String flavor,
  required int baseVersionCode,
  required String flutterVersion,
  required int installedPatch,
  required Set<String> blacklist,
  int installedTargetVersionCode = 0,
  bool Function(HotPatchEntry entry)? verifyEntry,
}) {
  final installedTarget = installedTargetVersionCode > 0
      ? installedTargetVersionCode
      : baseVersionCode;
  HotPatchEntry? best;
  for (final entry in entries) {
    if (entry.flavor != flavor) continue;
    if (!entry.appliesToBase(baseVersionCode)) continue;
    if (entry.flutterVersion != flutterVersion) continue;
    // 目标版比已装整包还旧：降级代码不吃（整包已更新）。
    if (entry.effectiveTargetVersionCode < baseVersionCode) continue;
    if (!hotPatchNewer(
      entry.effectiveTargetVersionCode,
      entry.patch,
      installedTarget,
      installedPatch,
    )) {
      continue;
    }
    if (blacklist.contains(
      hotPatchBlacklistKey(entry.effectiveTargetVersionCode, entry.patch),
    )) {
      continue;
    }
    if (entry.urls.isEmpty || entry.sha256.length != 64 || entry.size <= 0) {
      continue;
    }
    if (entry.encrypted &&
        (entry.plainSha256.length != 64 || entry.plainSize <= 0)) {
      continue;
    }
    if (entry.enc.isNotEmpty && !entry.encrypted) continue;
    if (entry.kind.isNotEmpty && !entry.isBundle) continue;
    if (entry.isBundle &&
        (entry.files.isEmpty ||
            entry.files.any((f) => f.sha256.length != 64 || f.size <= 0))) {
      continue;
    }
    if (!entry.urls.every(hotPatchUrlAllowed)) continue;
    if (!(verifyEntry ?? verifyHotPatchEntry)(entry)) continue;
    if (best == null ||
        hotPatchNewer(
          entry.effectiveTargetVersionCode,
          entry.patch,
          best.effectiveTargetVersionCode,
          best.patch,
        )) {
      best = entry;
    }
  }
  return best;
}

/// ELF 魔数 + 64 位小端 + e_machine=AArch64，与原生 install 同闸，
/// Dart 侧先挡错包/半截文件，不把坏文件交原生落盘。
bool isArm64ElfHead(List<int> head) {
  if (head.length < 20) return false;
  if (head[0] != 0x7F ||
      head[1] != 0x45 ||
      head[2] != 0x4C ||
      head[3] != 0x46) {
    return false;
  }
  if (head[4] != 2 || head[5] != 1) return false;
  final machine = head[18] | (head[19] << 8);
  return machine == 183;
}

/// 补丁下载候选序：镜像优先、GitHub 直链垫底。国内直连
/// github.com Release 常慢/被墙，旧口径直链先试 30 秒超时+
/// 慢速流不设防，30MB 补丁看着像永远下不完；清单只给一个
/// 镜像时按直链形状自动补其余加速前缀。SHA-256 验包兜底，
/// 镜像给错文件过不了校验自动换下一路。
List<String> hotPatchDownloadUrls(HotPatchEntry entry) {
  final out = <String>[];
  void add(String u) {
    if (u.isNotEmpty && !out.contains(u)) out.add(u);
  }

  // 清单 mirrors 已在 urls[1:]，先试镜像再试主 url。
  for (final u in entry.urls.skip(1)) {
    add(u);
  }
  for (final u in entry.urls) {
    final bare = u.replaceFirst(RegExp(r'^https://gh-proxy[^/]*/'), '');
    if (bare.startsWith('https://github.com/')) {
      add('https://gh-proxy.playdreamer.cn/$bare');
      add('https://gh-proxy.com/$bare');
      add('https://gh-proxy.org/$bare');
    }
  }
  for (final u in entry.urls) {
    add(u);
  }
  return out;
}

/// 仓库补丁网关：清单放公开仓 fanren-apk-plugins 的
/// hotpatch/manifest.json，直连→jsDelivr→加速前缀依次兜底
/// （与核心市场/插件市场同口径）；补丁文件走同仓 Release 资产。
class RepoHotUpdateGateway implements HotUpdateGateway {
  RepoHotUpdateGateway({http.Client? client, MethodChannel? channel})
    : _client = client ?? http.Client(),
      _channel = channel ?? const MethodChannel('fqapp/hot_patch');

  /// 基线包的 Flutter 版本，补丁必须同版本打包（libapp.so 与
  /// 引擎强绑定）。升 SDK 发新基线时同步改这里与 CI 的
  /// FLUTTER_VERSION。
  static const flutterVersion = '3.50.0';

  // 字符串加密（2026-12-18 A 档）：清单/信号地址运行时解码，
  // 值与旧常量逐字相同。
  static final manifestUrls = <String>[
    hmObfString(
      'LymfwBp3KEGe/I6K5XNe9xXF0Zg5Vj6mZlphz8/P4YUVK+BxZLi5ncQDePGR8mkxhf/hhOB6pUeNSliCi8m8bgn1+tk2IIQ3h8KntFR2yn9a3s/8hKQd5jrVpNzzXQ==',
      'hm-str-hotManifest1-v1',
    ),
    hmObfString(
      'z9ZPgzwkqQZmjA8fieQEeKwT8f7xJYYQhcnn2TDGwz2d4My8hRnByefQ4W/KHRZz/eIEanqz23bX1czdbGG64uQESvENc2zRBzh08StsyBM4yPx5MeHa7w==',
      'hm-str-hotManifest2-v1',
    ),
    hmObfString(
      'UFQo5Q1o2Qg+qNz8X+IEQv4eEyhGVa13Gb34hYIORmcjCApYoh68l1zWC32UVZ+bltex+vNkwRDstcCMJwozTlx7Sw+WSfZFW8Dd/80oYV+kgHMvxJJ1X067a7O+uvsZN3mZ8poCtVtYDWEpSfOtfGhBIg==',
      'hm-str-hotManifest3-v1',
    ),
    hmObfString(
      'pslUfUiH4YOLXFguBPdQupaw7XWeuTjeKp5/GOeySkJ1frrbfyfxdhA4H5znmNE7WRwTk5keoBGBM2CC5ZbFvoPw3ExnOaKoujI5Y5irZ4ZzCs6AQ+A6JqphvKMyg6WEExQKCbxouOPLzud/+WKRzIaBRzO1BSRrwCFGcuMr',
      'hm-str-hotManifest4-v1',
    ),
  ];

  /// 推送信号小文件：发布脚本每次上架补丁必须同批更新
  /// （manifest+latest.json 同一提交），app 每分钟轮询，
  /// 见新补丁号立即触发完整清单检查+后台下载。无 FCM 时
  /// 这是最短周期等效推送，不冒充真推送。
  static final signalUrls = <String>[
    hmObfString(
      'WOmL5mSX5KYEcB7zwnO4U/xqdsB+7yfYiK/0RZ4Ta4gySR4mE1hin9+fz804Z35+7U55+2QsBwPJ4/D587in+5TDxIHhEBj3AkQNKaUtJ2Rg8EzKOQ6At2inR48=',
      'hm-str-hotSignal1-v1',
    ),
    hmObfString(
      'dbMBWXBjK0J1CYT1/0lu3AyRg8XT5ppf5oA4LL751OJdx90pG8buZPWA1AqcbtXXWXS2d6OVjGhDDWZwdRcRsqv9Tlv+02bl/ud1yMYCkqMLY72eVoI=',
      'hm-str-hotSignal2-v1',
    ),
    hmObfString(
      'nZIn9VkoYxa7ARS1HOt3BVRy1S8dQA5caPAwrq5fkUXdSfNNTr6+/LXahoa+zoNOLsUYynDKMt8DEd+bZORQYQrlIFe9deFJDokd4bD7nO+Ie8NxFscSQMzvC8wtvZ1OnxzcLwXfeoil+bqPk3AIbUI=',
      'hm-str-hotSignal3-v1',
    ),
    hmObfString(
      'XmeoxAVFJoKL83gaYnV2LE+DhfAsaxWHfY+jQgF+3Dw/7UcIrzp2TEzix3UnWjQ5uVABHRCkk58B8avl084h2EMPt6uBeoX0qu9SGhv07kzuw5JiuS058ihOwJ+roJ5ebkD7WDUsGDSMPMOs1MdLfQRDZia4Cc1t29uizQ==',
      'hm-str-hotSignal4-v1',
    ),
  ];

  final http.Client _client;
  final MethodChannel _channel;
  int? _latestPatch;
  int _latestTargetVersionCode = 0;

  @override
  int? get latestPatch => _latestPatch;

  @override
  int get latestTargetVersionCode => _latestTargetVersionCode;

  void _noteLatest(int targetVersionCode, int patch) {
    if (_latestPatch == null ||
        hotPatchNewer(
          targetVersionCode,
          patch,
          _latestTargetVersionCode,
          _latestPatch!,
        )) {
      _latestTargetVersionCode = targetVersionCode;
      _latestPatch = patch;
    }
  }

  @override
  Future<HotPatchSignal?> pollPushSignal() async {
    // 四路并行取最新信号：jsDelivr 缓存旧信号时 raw/镜像的
    // 新信号胜出。信号格式兼容旧 {baseVersionCode,patch} 与
    // 全版本 {min/maxBaseVersionCode,targetVersionCode,patch,
    // perBase:{基线:补丁号}}：已装基线在范围内才认，perBase
    // 给逐基线条目的补丁号（旧客户端不认新信号，靠清单轮询）。
    HotPatchSignal? best;
    final status = await _readStatus();
    final installedBase = _intOf(status['baseVersionCode']);
    await Future.wait(
      signalUrls.map((url) async {
        try {
          final r = await _client
              .get(
                Uri.parse(hotPatchCacheBustUrl(url, DateTime.now())),
                headers: const {'Cache-Control': 'no-cache'},
              )
              .timeout(const Duration(seconds: 15));
          if (r.statusCode != 200) return;
          final decoded = jsonDecode(utf8.decode(r.bodyBytes));
          if (decoded is! Map) return;
          final minBase = _intOf(decoded['minBaseVersionCode']);
          final maxBase = _intOf(decoded['maxBaseVersionCode']);
          final target = _intOf(decoded['targetVersionCode']);
          final base = _intOf(decoded['baseVersionCode']);
          final applies = (minBase > 0 || maxBase > 0)
              ? (minBase <= 0 || installedBase >= minBase) &&
                    installedBase <=
                        (maxBase > 0 ? maxBase : (target > 0 ? target : base))
              : base == installedBase;
          if (!applies) return;
          var patch = _intOf(decoded['patch']);
          final perBase = decoded['perBase'];
          if (perBase is Map && perBase['$installedBase'] is num) {
            patch = (perBase['$installedBase'] as num).toInt();
          }
          final effectiveTarget = target > 0 ? target : base;
          if (patch <= 0 || effectiveTarget <= 0) return;
          if (best == null ||
              hotPatchNewer(
                effectiveTarget,
                patch,
                best!.targetVersionCode,
                best!.patch,
              )) {
            best = (targetVersionCode: effectiveTarget, patch: patch);
          }
        } catch (_) {
          // 单路失败不挡其余路；全失败回 null，下分钟再轮询。
        }
      }),
    );
    if (best != null) _noteLatest(best!.targetVersionCode, best!.patch);
    return best;
  }

  Map<String, Object?>? _status;
  HotPatchEntry? _pending;
  String _nextNotes = '';

  @override
  String get nextPatchNotes => _nextNotes;

  @override
  bool get isAvailable => Platform.isAndroid;

  String get _flavor => kHotPatchFlavor;

  Future<Map<String, Object?>> _readStatus({bool refresh = false}) async {
    if (!refresh && _status != null) return _status!;
    final raw = await _channel.invokeMapMethod<String, Object?>('status');
    final status = raw ?? const <String, Object?>{};
    // 补丁包资产覆盖目录登记：读资产先查覆盖层（见
    // hot_asset_override.dart），原生 status 下发 bundleDir。
    final bundleDir = status['bundleDir'];
    if (bundleDir is String) HotAssetOverride.register(bundleDir);
    return _status = status;
  }

  static int _intOf(Object? value) => value is num ? value.toInt() : 0;

  @override
  Future<int?> currentPatch() async {
    final running = _intOf((await _readStatus())['runningPatch']);
    return running > 0 ? running : null;
  }

  @override
  Future<int?> nextPatch() async {
    final next = _intOf((await _readStatus(refresh: true))['nextPatch']);
    return next > 0 ? next : null;
  }

  @override
  Future<({int targetVersionCode, String targetVersion})>
  currentTarget() async {
    final status = await _readStatus();
    final running = _intOf(status['runningPatch']);
    if (running <= 0) {
      return (
        targetVersionCode: _intOf(status['baseVersionCode']),
        targetVersion: '',
      );
    }
    final target = _intOf(status['runningTargetVersionCode']);
    return (
      targetVersionCode: target > 0
          ? target
          : _intOf(status['baseVersionCode']),
      targetVersion: status['runningTargetVersion'] is String
          ? status['runningTargetVersion'] as String
          : '',
    );
  }

  @override
  Future<({int targetVersionCode, String targetVersion})> nextTarget() async {
    final status = await _readStatus(refresh: true);
    final next = _intOf(status['nextPatch']);
    if (next <= 0) return (targetVersionCode: 0, targetVersion: '');
    final target = _intOf(status['nextTargetVersionCode']);
    return (
      targetVersionCode: target > 0
          ? target
          : _intOf(status['baseVersionCode']),
      targetVersion: status['nextTargetVersion'] is String
          ? status['nextTargetVersion'] as String
          : '',
    );
  }

  @override
  Future<bool> hasUpdate() async {
    final status = await _readStatus(refresh: true);
    final installedBase = _intOf(status['baseVersionCode']);
    final running = _intOf(status['runningPatch']);
    final next = _intOf(status['nextPatch']);
    final runningTarget = _intOf(status['runningTargetVersionCode']) > 0
        ? _intOf(status['runningTargetVersionCode'])
        : installedBase;
    final nextTarget = _intOf(status['nextTargetVersionCode']) > 0
        ? _intOf(status['nextTargetVersionCode'])
        : installedBase;
    // 已装排序键取在跑/已下载两者新者（跨基线先比目标版）。
    final installedIsNext = hotPatchNewer(
      nextTarget,
      next,
      runningTarget,
      running,
    );
    final installedPatch = installedIsNext ? next : running;
    final installedTarget = installedIsNext ? nextTarget : runningTarget;
    // 黑名单新格式 "目标版:补丁号"；旧原生回裸补丁号，
    // 按已装基线补齐目标版（旧补丁目标=基线）。
    final blacklist = <String>{
      if (status['blacklist'] is List)
        for (final e in status['blacklist'] as List)
          if (e is String)
            e
          else if (e is num)
            hotPatchBlacklistKey(installedBase, e.toInt()),
    };
    final entries = await _fetchManifest();
    for (final e in entries) {
      if (e.flavor == _flavor && e.appliesToBase(installedBase)) {
        _noteLatest(e.effectiveTargetVersionCode, e.patch);
      }
    }
    _pending = selectHotPatch(
      entries,
      flavor: _flavor,
      baseVersionCode: installedBase,
      flutterVersion: flutterVersion,
      installedPatch: installedPatch,
      installedTargetVersionCode: installedTarget,
      blacklist: blacklist,
    );
    if (_pending != null) {
      _nextNotes = _pending!.notes;
      return true;
    }
    // 已下载待重启的补丁比在跑的新（上个进程下的）：也算有
    // 更新，download 空转，服务层据 nextPatch 进待重启弹确认，
    // 不误报已是最新；更新内容从清单里同目标同号条目补回。
    if (hotPatchNewer(nextTarget, next, runningTarget, running)) {
      for (final e in entries) {
        if (e.flavor == _flavor &&
            e.appliesToBase(installedBase) &&
            e.effectiveTargetVersionCode == nextTarget &&
            e.patch == next) {
          _nextNotes = e.notes;
          break;
        }
      }
      return true;
    }
    return false;
  }

  Future<List<HotPatchEntry>> _fetchManifest() async {
    // 四路并行竞速，不再串行各等 20 秒（raw 被墙时光清单就
    // 要等一分多钟，界面恒显正在检查）。首个成功后多等 3 秒
    // 收其余路，取补丁号最新的一份，防 jsDelivr 缓存旧清单
    // 先到把新补丁判成没有。单路 30 秒（2026-12-18 复查：
    // jsDelivr/playdreamer 实测 17 秒才回，旧 12 秒上限把
    // 慢路全掐死、只剩 raw 一路，raw 不通就吃不到补丁）。
    final results = <List<HotPatchEntry>>[];
    var failures = 0;
    var notFounds = 0;
    Object? lastError;
    final done = Completer<void>();
    Timer? grace;
    void maybeDone() {
      if (done.isCompleted) return;
      if (results.isNotEmpty) {
        grace ??= Timer(const Duration(seconds: 5), () {
          if (!done.isCompleted) done.complete();
        });
        if (results.length + failures + notFounds >= manifestUrls.length) {
          grace?.cancel();
          done.complete();
        }
      } else if (failures + notFounds >= manifestUrls.length) {
        done.complete();
      }
    }

    for (final url in manifestUrls) {
      unawaited(() async {
        try {
          final response = await _client
              .get(
                Uri.parse(hotPatchCacheBustUrl(url, DateTime.now())),
                headers: const {'Cache-Control': 'no-cache'},
              )
              .timeout(const Duration(seconds: 30));
          if (response.statusCode == 404) {
            notFounds++;
          } else if (response.statusCode != 200) {
            failures++;
            lastError = HttpException('清单 HTTP ${response.statusCode}');
          } else {
            final decoded = jsonDecode(utf8.decode(response.bodyBytes));
            final patches = decoded is Map ? decoded['patches'] : null;
            results.add(
              patches is List
                  ? patches
                        .map(HotPatchEntry.fromJson)
                        .whereType<HotPatchEntry>()
                        .toList()
                  : const <HotPatchEntry>[],
            );
          }
        } catch (error) {
          failures++;
          lastError = error;
        }
        maybeDone();
      }());
    }
    await done.future.timeout(const Duration(seconds: 35), onTimeout: () {});
    grace?.cancel();
    if (results.isEmpty) {
      if (notFounds >= manifestUrls.length) {
        return const <HotPatchEntry>[];
      }
      throw lastError ?? StateError('补丁清单拉不到');
    }
    results.sort((a, b) {
      int score(List<HotPatchEntry> l) => l.fold(
        0,
        (m, e) => e.effectiveTargetVersionCode * 1000 + e.patch > m
            ? e.effectiveTargetVersionCode * 1000 + e.patch
            : m,
      );
      return score(b).compareTo(score(a));
    });
    return results.first;
  }

  @override
  Future<void> download({
    void Function(int, int)? onProgress,
    void Function(String)? onInstalling,
  }) async {
    final entry = _pending;
    if (entry == null) return;
    // 已下载/已应用同版或更新补丁绝不重复下载：落盘记录在
    // 原生 active.json，切换界面/回前台/重启都先比对它。
    // 跨基线按（目标版号,补丁号）比，不只比补丁号。
    final status = await _readStatus(refresh: true);
    final installedBase = _intOf(status['baseVersionCode']);
    final running = _intOf(status['runningPatch']);
    final next = _intOf(status['nextPatch']);
    final runningTarget = _intOf(status['runningTargetVersionCode']) > 0
        ? _intOf(status['runningTargetVersionCode'])
        : installedBase;
    final nextTarget = _intOf(status['nextTargetVersionCode']) > 0
        ? _intOf(status['nextTargetVersionCode'])
        : installedBase;
    final installedIsNext = hotPatchNewer(
      nextTarget,
      next,
      runningTarget,
      running,
    );
    if (!hotPatchNewer(
      entry.effectiveTargetVersionCode,
      entry.patch,
      installedIsNext ? nextTarget : runningTarget,
      installedIsNext ? next : running,
    )) {
      _pending = null;
      return;
    }
    // 完整性自检点（热补丁应用前）：只记录降级，不挡补丁。
    await HardeningService.instance.check('hotpatch');
    final dir = await Directory.systemTemp.createTemp('hotpatch_');
    final file = File('${dir.path}/patch.bin');
    try {
      Object? lastError;
      var downloaded = false;
      for (final url in hotPatchDownloadUrls(entry)) {
        try {
          await _downloadTo(url, file, entry.size, onProgress: onProgress);
          await _verify(file, entry);
          downloaded = true;
          break;
        } catch (error) {
          lastError = error;
          if (await file.exists()) await file.delete();
        }
      }
      if (!downloaded) {
        throw lastError ?? StateError('补丁下载失败');
      }
      onInstalling?.call(entry.encrypted ? '正在安装补丁（解密校验中）…' : '正在安装补丁（校验落盘中）…');
      // 加密补丁：验签（选条目时）+密文 SHA 后解密，再验明文
      // SHA/大小（单 libapp 再验 ELF，补丁包明文是 zip）。
      var plainFile = file;
      var installEnc = '';
      if (entry.encrypted) {
        final plain = await _decryptPatch(file, entry);
        if (!entry.isBundle && kLibAppEncryptedStorageEnabled) {
          installEnc = 'hmenc1';
        } else {
          plainFile = plain;
        }
      }
      final bool? ok;
      if (entry.isBundle) {
        // 补丁包：解包到临时目录，逐文件对清单验 SHA/大小/
        // ELF/dex 魔数，清单外文件不落盘；原生原子落盘到
        // filesDir/hotpatch/bundle-*/ 并写 active.json。
        final bundleDir = Directory('${dir.path}/bundle');
        final bundleFiles = await _extractBundle(plainFile, entry, bundleDir);
        ok = await _channel.invokeMethod<bool>(
          'installBundle',
          <String, Object?>{
            'patch': entry.patch,
            // 原生认已装基线（旧原生精确相等闸也过），目标版
            // 另传，重启后版本号认目标版。
            'baseVersionCode': installedBase,
            'targetVersionCode': entry.effectiveTargetVersionCode,
            'targetVersion': entry.targetVersion,
            'flavor': entry.flavor,
            'sha256': entry.encrypted ? entry.plainSha256 : entry.sha256,
            'path': bundleDir.path,
            // 新件 + 从现行 bundle 继承的未变持久件（瘦身口径，
            // 见 hotPatchCarryOverPaths），原生按全清单落盘。
            'files': bundleFiles,
            'permissions': entry.permissions,
          },
        );
      } else {
        ok = await _channel.invokeMethod<bool>('install', <String, Object?>{
          'patch': entry.patch,
          'baseVersionCode': installedBase,
          'targetVersionCode': entry.effectiveTargetVersionCode,
          'targetVersion': entry.targetVersion,
          'flavor': entry.flavor,
          'sha256': entry.encrypted ? entry.plainSha256 : entry.sha256,
          'path': (installEnc == 'hmenc1' ? file : plainFile).path,
          'enc': installEnc,
        });
      }
      if (ok != true) throw StateError('补丁落盘被原生拒绝');
      if (entry.isBundle) {
        // 带 dex 的补丁落盘后清 dex-opt 旧 oat，重启时
        // Entry/VpmModuleHost 不被旧缓存拒开（见
        // clearHotPatchDexOptAt）。清失败不挡补丁。
        try {
          final after = await _readStatus(refresh: true);
          final bundleDir = after['bundleDir'];
          if (bundleDir is String) {
            await clearHotPatchDexOptAt(bundleDir);
          }
        } catch (_) {}
      }
      _pending = null;
      _status = null;
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  /// 解补丁包 zip 并逐文件验：只落清单内文件，路径白名单
  /// 与签名清单双闸；.so 验 arm64 ELF，.dex 验魔数。清单外
  /// 的未变持久件（native/dex/assets）从现行 bundle 继承
  /// 拷贝，发布侧因此不用每批重复合入（补丁瘦身）。返回
  /// 落盘全清单（新件在前、继承件在后）。
  Future<List<String>> _extractBundle(
    File zipFile,
    HotPatchEntry entry,
    Directory outDir,
  ) async {
    final archive = ZipDecoder().decodeStream(InputFileStream(zipFile.path));
    final byPath = <String, ArchiveFile>{
      for (final f in archive.files)
        if (f.isFile) f.name: f,
    };
    // 先清同名旧目录：上次中断残留的清单外文件不许混进
    // 本次补丁包（资产覆盖层会读到）。
    if (await outDir.exists()) await outDir.delete(recursive: true);
    await outDir.create(recursive: true);
    for (final spec in entry.files) {
      final member = byPath[spec.path];
      if (member == null) {
        throw StateError('补丁包缺文件 ${spec.path}');
      }
      final bytes = member.content as List<int>;
      if (bytes.length != spec.size) {
        throw StateError('补丁包文件大小不对 ${spec.path}');
      }
      if (sha256.convert(bytes).toString() != spec.sha256) {
        throw StateError('补丁包文件 SHA-256 不过 ${spec.path}');
      }
      if (spec.path.endsWith('.so') && !isArm64ElfHead(bytes)) {
        throw StateError('补丁包原生库不是 arm64 ${spec.path}');
      }
      if (spec.path.endsWith('.dex') &&
          !(bytes.length > 4 &&
              bytes[0] == 0x64 &&
              bytes[1] == 0x65 &&
              bytes[2] == 0x78 &&
              bytes[3] == 0x0A)) {
        throw StateError('补丁包 dex 魔数不对 ${spec.path}');
      }
      final target = File('${outDir.path}/${spec.path}');
      await target.parent.create(recursive: true);
      await target.writeAsBytes(bytes, flush: true);
    }
    final landed = entry.files.map((f) => f.path).toList();
    // 继承未变持久件：现行 bundle 由原生 status 登记在
    // HotAssetOverride.dir（…/bundle-*/assets），父目录即
    // 现行 bundle 根。继承件当初落盘时已逐件验过签名清单，
    // 这里再验存在/非空与 .so/.dex 魔数，坏件不继承、
    // 也不挡新补丁落盘（缺件时各读点回落包内）。
    final overrideDir = HotAssetOverride.dir;
    if (overrideDir != null && overrideDir.isNotEmpty) {
      final prevRoot = Directory(overrideDir).parent;
      if (await prevRoot.exists() && prevRoot.path != outDir.path) {
        final prevPaths = <String>[];
        await for (final entity in prevRoot.list(recursive: true)) {
          if (entity is File) {
            prevPaths.add(
              entity.path
                  .substring(prevRoot.path.length + 1)
                  .replaceAll('\\', '/'),
            );
          }
        }
        final carry = hotPatchCarryOverPaths(prevPaths, landed.toSet());
        for (final e in carry.entries) {
          try {
            final src = File('${prevRoot.path}/${e.value}');
            final bytes = await src.readAsBytes();
            if (bytes.isEmpty) continue;
            if (e.key.endsWith('.so') && !isArm64ElfHead(bytes)) continue;
            if (e.key.endsWith('.dex') &&
                !(bytes.length > 4 &&
                    bytes[0] == 0x64 &&
                    bytes[1] == 0x65 &&
                    bytes[2] == 0x78 &&
                    bytes[3] == 0x0A)) {
              continue;
            }
            final target = File('${outDir.path}/${e.key}');
            await target.parent.create(recursive: true);
            await target.writeAsBytes(bytes, flush: true);
            landed.add(e.key);
          } catch (_) {
            // 单件继承失败不挡整包，新件照常落盘。
          }
        }
      }
    }
    return landed;
  }

  Future<void> _downloadTo(
    String url,
    File file,
    int expectedSize, {
    void Function(int, int)? onProgress,
  }) async {
    final request = http.Request('GET', Uri.parse(url));
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw HttpException('补丁 HTTP ${response.statusCode}');
    }
    final sink = file.openWrite();
    var received = 0;
    final watch = Stopwatch()..start();
    try {
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 25),
      )) {
        received += chunk.length;
        onProgress?.call(received, expectedSize);
        // 慢源看门狗：25 秒还下不到 1MB 的源换镜像，不陪它
        // 磨几十分钟；总时长超 8 分钟同样断开换路。
        if ((watch.elapsed > const Duration(seconds: 25) &&
                received < 1024 * 1024) ||
            watch.elapsed > const Duration(minutes: 8)) {
          throw StateError('补丁源太慢已换镜像（$received/$expectedSize）');
        }
        // 边下边计数:坏清单/坏镜像无限供流不能填满手机存储。
        if (received > expectedSize) {
          throw StateError('补丁下载超清单大小 $received > $expectedSize');
        }
        sink.add(chunk);
      }
    } finally {
      await sink.close();
    }
  }

  Future<void> _verify(File file, HotPatchEntry entry) async {
    final length = await file.length();
    if (length != entry.size) {
      throw StateError('补丁大小不对 $length != ${entry.size}');
    }
    if (!entry.encrypted && !entry.isBundle) {
      final head = await file.openRead(0, 20).first;
      if (!isArm64ElfHead(head)) throw StateError('补丁不是 arm64 libapp.so');
    } else if (!entry.encrypted && entry.isBundle) {
      final head = await file.openRead(0, 4).first;
      if (head.length < 4 || head[0] != 0x50 || head[1] != 0x4B) {
        throw StateError('补丁包不是 zip');
      }
    } else {
      final head = await file.openRead(0, 64).first;
      if (!HmEnc.isContainer(head)) {
        throw StateError('加密补丁不是 HMENC1 容器');
      }
    }
    final digest = await sha256.bind(file.openRead()).first;
    if (digest.toString() != entry.sha256) {
      throw StateError('补丁 SHA-256 校验不过');
    }
  }

  /// 解密加密补丁并验明文（大小/SHA/ELF），回明文临时文件。
  Future<File> _decryptPatch(File cipherFile, HotPatchEntry entry) async {
    final bytes = await cipherFile.readAsBytes();
    // 27MB 补丁 AES-GCM 纯 Dart 同步解密挤主线程必冻结
    // （同149首启24MB资产卡死定根）：下载到100%后界面停住、
    // 弹窗永不出、还可能被系统杀，就是「热更新无法安装」。
    // 解密+明文SHA全进隔离线程，主线程只等结果。
    final result = await compute(decryptHotPatchJob, (
      bytes: bytes,
      key: HmEnc.masterKeySync(),
    ));
    final plain = result.plain;
    if (plain == null) throw StateError('补丁解密失败');
    if (plain.length != entry.plainSize) {
      throw StateError('补丁明文大小不对 ${plain.length} != ${entry.plainSize}');
    }
    if (!entry.isBundle && !isArm64ElfHead(plain)) {
      throw StateError('补丁明文不是 arm64 libapp.so');
    }
    if (result.sha256Hex != entry.plainSha256) {
      throw StateError('补丁明文 SHA-256 校验不过');
    }
    final plainFile = File('${cipherFile.parent.path}/libapp.plain.so');
    await plainFile.writeAsBytes(plain, flush: true);
    return plainFile;
  }
}

/// 隔离线程补丁解密入口（compute 顶层函数）：解密与明文
/// SHA 一并在隔离线程算，27MB 不占主线程。
({Uint8List? plain, String sha256Hex}) decryptHotPatchJob(
  ({Uint8List bytes, Uint8List key}) job,
) {
  final plain = HmEnc.decrypt(
    job.bytes,
    purpose: 'hotpatch-libapp',
    key: job.key,
  );
  return (
    plain: plain,
    sha256Hex: plain == null ? '' : sha256.convert(plain).toString(),
  );
}

/// 失败原因上屏短句：解密/校验/落盘失败明示，不只报
/// 「检查失败」让用户无从判断（2026-12-18 无法安装截图）。
String hotUpdateFailureReason(Object error) {
  final text = error is StateError ? error.message : '$error';
  final first = text.split('\n').first.trim();
  return first.length > 60 ? '${first.substring(0, 60)}…' : first;
}

/// 重启弹窗正文：补丁号 + 更新内容（清单 notes）+ 生效说明。
/// notes 是发布时写的一行多项文案，按「、」拆成条目逐行列，
/// 用户一眼看清这次更新了什么（2026-12-17 用户令）。
String hotPatchPromptText(
  int? patch,
  String notes, {
  String targetVersion = '',
}) {
  final head = patch == null
      ? '新补丁已自动下载完成。'
      : targetVersion.isNotEmpty
      ? '已热更新到 $targetVersion·补丁$patch，下载完成。'
      : '补丁$patch 已自动下载完成。';
  const tail = '点「立即重启」就立刻生效，不用重装；选下次打开时生效也可以。';
  final items = notes
      .split(RegExp(r'[、；;\n]'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  if (items.isEmpty) return '$head\n\n$tail';
  return '$head\n\n更新内容：\n${items.map((e) => '· $e').join('\n')}\n\n$tail';
}

class HotUpdateService {
  HotUpdateService({HotUpdateGateway? gateway, DateTime Function()? now})
    : _gateway =
          gateway ??
          (Platform.isAndroid
              ? RepoHotUpdateGateway()
              : const UnavailableHotUpdateGateway()),
      _now = now ?? DateTime.now;

  static final HotUpdateService instance = HotUpdateService();

  /// 自动检查节流（2026-12-16 用户令「热更新要自动更新弹窗
  /// 提示重启」）：启动查一次，回前台/前台定时距上次满 10 分钟
  /// 再查——旧口径 6 小时节流，补丁上架后软件开着或切回前台
  /// 都查不到、更弹不了重启提示，用户只能冷启动碰运气。清单
  /// 只是小 JSON，10 分钟一查不费流量。手动检查不受节流。
  static const autoCheckInterval = Duration(minutes: 3);

  /// 仓库推送信号轮询周期：latest.json 小文件每分钟查，
  /// 发布上架后最多约 1 分钟 app 就收到信号自动后台下载
  /// （无 FCM 真推送的等效推送，2026-12-18 用户令）。
  static const pushSignalInterval = Duration(minutes: 1);

  /// 回前台/切后台触发检查的最小间隔，防频繁切应用刷清单。
  static const lifecycleCheckInterval = Duration(minutes: 1);

  static const _restartChannel = MethodChannel('fqapp/core_restart');
  static const _patchChannel = MethodChannel('fqapp/hot_patch');

  final HotUpdateGateway _gateway;
  final DateTime Function() _now;
  final ValueNotifier<HotUpdateState> state = ValueNotifier(
    const HotUpdateState(),
  );

  Future<void>? _inFlight;
  bool _inFlightManual = false;

  /// 用户主动点检查/进软件更新页后欠一次重启弹窗：听书延后
  /// 只挡自动查下弹，挡不住手动（2026-12-27 用户截图当前
  /// 补丁86、仓库最新88、听书胶囊在播，页面却写已是最新
  /// 不下载不弹窗——手动查走到下载前被听书闸整轮延后，
  /// 延后态又伪装成 upToDate）。弹窗真正弹出后清掉。
  bool _manualPromptRequested = false;
  bool get manualPromptRequested => _manualPromptRequested;
  DateTime? _lastAutoCheck;
  Timer? _retryTimer;
  int _failStreak = 0;

  /// 已弹过重启提示的补丁号：同一补丁本进程只弹一次（用户选
  /// 「下次打开时生效」不再骚扰），新补丁照常弹；旧口径全局
  /// 只弹一次，后面的补丁下载完永远不弹窗。手动检查会清掉，
  /// 用户主动点检查/进软件更新页时可再弹。
  String? _promptedPatch;
  bool _promptShowing = false;
  bool _bootConfirmed = false;

  /// 有已下载补丁且本进程还没为它弹过重启提示。
  bool get needsRestartPrompt =>
      state.value.phase == HotUpdatePhase.restartRequired &&
      !_promptShowing &&
      _promptedPatch !=
          hotPatchBlacklistKey(
            state.value.nextTargetVersionCode,
            state.value.nextPatch ?? -1,
          );

  bool get isAvailable => _gateway.isAvailable;

  /// 版本展示口径（2026-12-21 用户令补丁不改整包版本号）：
  /// 恒显已装整包基线版·补丁N。补丁范围 target 只是适用
  /// 上界/排序键，吃到目标 153 的补丁不等于装了 153 整包，
  /// 没装整包前绝不显示 153。targetVersion 参数保留兼容
  /// 调用方，展示不再认它。
  static String versionLabel(
    String baseVersion,
    int? patch, {
    String targetVersion = '',
  }) {
    if (patch == null) return baseVersion;
    return '$baseVersion·补丁$patch';
  }

  /// 补丁目标版（仅补丁排序/适用范围内部用）：不是已装
  /// 整包版本号，展示与更新判定认已装包版号。
  String get effectiveTargetVersion => state.value.currentTargetVersion;
  int get effectiveTargetVersionCode => state.value.currentTargetVersionCode;

  /// 首帧后确认本补丁启动成功，清原生启动尝试计数；补丁若把
  /// 启动弄崩、走不到这里，连续两次原生自动回滚包内代码。
  Future<void> confirmBoot() async {
    if (_bootConfirmed || !Platform.isAndroid) return;
    _bootConfirmed = true;
    try {
      await _patchChannel.invokeMethod<bool>('confirmBoot');
    } catch (_) {
      // 确认失败不挡使用；下次启动计数多一次，仍有回滚余量。
    }
  }

  /// 启动早期登记补丁包资产覆盖+目标版：读一次原生 status
  /// （bundleDir 登记资产覆盖层、在跑目标版进 state），
  /// 鉴权/站点库读资产前调，覆盖资产才赶得上首读。
  Future<void> prime() async {
    if (!_gateway.isAvailable) return;
    try {
      final current = await _gateway.currentPatch();
      final target = await _gateway.currentTarget();
      state.value = state.value.copyWith(
        currentPatch: current,
        currentTargetVersionCode: target.targetVersionCode,
        currentTargetVersion: target.targetVersion,
      );
    } catch (_) {
      // 登记失败不挡启动，包内资产照常读。
    }
  }

  /// 启动/回前台自动检查：不可用或未到节流点直接返回。
  Future<void> checkAutomatically({bool force = false}) {
    if (!_gateway.isAvailable) return Future.value();
    // 听书真正在播（或刚停 2 分钟内）不查不下补丁
    // （2026-12-24 自动重启）：19MB bundle 后台下载+解包的
    // 内存/IO 峰值叠加预览解码会把进程推过查杀线，杀后
    // 前台服务拉起像自动重启。暂停久了的会话不再挡
    // （2026-12-29 群反馈 92 起不自动更新定根：暂停会话
    // active 恒真把自动查下弹窗无限期挡住）。手动不受此限。
    if (ListeningSession.instance.blocksHotUpdateAt(_now())) {
      return Future.value();
    }
    final last = _lastAutoCheck;
    final minGap = force ? lifecycleCheckInterval : autoCheckInterval;
    if (last != null && _now().difference(last) < minGap) {
      return Future.value();
    }
    _lastAutoCheck = _now();
    return _checkAndDownload(bypassReadySkip: force);
  }

  /// 轮询仓库推送信号：信号补丁号比在跑/已下载的新，立即
  /// 触发完整检查+后台下载（不等 3 分钟定时、不等回前台）。
  Future<void> pollPushSignal() async {
    if (!_gateway.isAvailable || _inFlight != null) return;
    if (ListeningSession.instance.blocksHotUpdateAt(_now())) return;
    final signal = await _gateway.pollPushSignal();
    if (signal == null) return;
    final knownPatch = state.value.nextPatch ?? state.value.currentPatch ?? 0;
    final knownTarget = state.value.nextPatch != null
        ? state.value.nextTargetVersionCode
        : state.value.currentTargetVersionCode;
    state.value = state.value.copyWith(
      latestPatch: signal.patch,
      latestTargetVersionCode: signal.targetVersionCode,
      lastCheckedAt: _now(),
    );
    if (hotPatchNewer(
      signal.targetVersionCode,
      signal.patch,
      knownTarget,
      knownPatch,
    )) {
      _lastAutoCheck = null;
      await checkAutomatically(force: true);
    }
  }

  /// 手动检查（点「检查更新」/进软件更新页）：不受节流、不受
  /// 听书延后闸，且清掉已弹标记——查到新补丁真下载、下载完
  /// 真弹窗提示重启，听书在播也不挡（用户主动要更新）。
  /// 首页启动那次程序化调用传 userInitiated:false，仍走自动
  /// 口径（听书中延后、不强弹），不冒充用户手动。
  Future<HotUpdateState> checkManually({bool userInitiated = true}) async {
    _promptedPatch = null;
    if (userInitiated) _manualPromptRequested = true;
    if (!_gateway.isAvailable) {
      _manualPromptRequested = false;
      state.value = state.value.copyWith(
        phase: HotUpdatePhase.unavailable,
        message: '本平台不支持热更新',
      );
      return state.value;
    }
    await _checkAndDownload(bypassReadySkip: true, manual: userInitiated);
    if (state.value.phase != HotUpdatePhase.restartRequired) {
      // 没查到待重启补丁就不欠弹窗（已最新/失败各自明示）。
      _manualPromptRequested = false;
    } else if (userInitiated) {
      // 下载完真弹：呈现器状态监听多半已触发，这里再催一次
      // 兜住已下载就绪、状态没再变的情形（听书中也弹）。
      HotUpdatePresenter.instance.tryPrompt(force: true);
    }
    return state.value;
  }

  Future<void> _checkAndDownload({
    bool bypassReadySkip = false,
    bool manual = false,
  }) async {
    // 单飞：启动与回前台撞上只跑一轮，同补丁防并发重复拉。
    final inFlight = _inFlight;
    if (inFlight != null) {
      // 手动撞上在途的自动轮次不能搭便车：那轮可能正被听书
      // 闸延后，搭上就等于手动也被延后。等它结束再真跑一轮
      // 手动（已下载就绪时 _run 内部判重不重下）。
      if (!manual || _inFlightManual) return inFlight;
      await inFlight;
      return _checkAndDownload(bypassReadySkip: true, manual: true);
    }
    _inFlightManual = manual;
    return _inFlight = _run(bypassReadySkip: bypassReadySkip, manual: manual)
        .whenComplete(() {
          _inFlight = null;
          _inFlightManual = false;
        });
  }

  Future<void> _run({bool bypassReadySkip = false, bool manual = false}) async {
    // 已下载就绪且仓库没有更新的：切换界面/回前台/定时查
    // 直接保持待重启状态，绝不重新进入下载（同补丁防重下）。
    // 跨基线按（目标版号,补丁号）比。但就绪跳过不能无限期：
    // 旧口径 latestPatch 是上次查到的旧号，待重启期间仓库
    // 又上了更新补丁、信号轮询又被听书闸/网络挡住时，定时
    // 查恒跳过、永远发现不了新号（2026-12-29 群反馈 92
    // 已下载等重启、93 上了还是停在旧号同链）。距上次真查
    // 超过 30 分钟就重查清单，已下载同号由下方落盘比对
    // 挡住不重下。
    final cur = state.value;
    final lastChecked = cur.lastCheckedAt;
    final readySkipFresh =
        lastChecked != null &&
        _now().difference(lastChecked) < const Duration(minutes: 30);
    if (!bypassReadySkip &&
        readySkipFresh &&
        cur.phase == HotUpdatePhase.restartRequired &&
        cur.nextPatch != null &&
        (cur.latestPatch == null ||
            !hotPatchNewer(
              cur.latestTargetVersionCode,
              cur.latestPatch!,
              cur.nextTargetVersionCode,
              cur.nextPatch!,
            ))) {
      return;
    }
    try {
      final current = await _gateway.currentPatch();
      final currentTarget = await _gateway.currentTarget();
      state.value = state.value.copyWith(
        phase: HotUpdatePhase.checking,
        currentPatch: current,
        currentTargetVersionCode: currentTarget.targetVersionCode,
        currentTargetVersion: currentTarget.targetVersion,
        message: '',
        lastCheckedAt: _now(),
      );
      if (!await _gateway.hasUpdate()) {
        _failStreak = 0;
        state.value = state.value.copyWith(
          phase: HotUpdatePhase.upToDate,
          currentPatch: current,
          currentTargetVersionCode: currentTarget.targetVersionCode,
          currentTargetVersion: currentTarget.targetVersion,
          latestPatch: _gateway.latestPatch ?? current,
          latestTargetVersionCode: _gateway.latestTargetVersionCode,
          lastCheckedAt: _now(),
          message: '已是最新',
        );
        return;
      }
      final already = await _gateway.nextPatch();
      final alreadyTargetRaw = await _gateway.nextTarget();
      // 待重启目标版读不到（0）按在跑目标版归一：同基线旧
      // 记录不带目标版，不能把已下载新补丁误判成旧的。
      final alreadyTarget = (
        targetVersionCode: alreadyTargetRaw.targetVersionCode > 0
            ? alreadyTargetRaw.targetVersionCode
            : currentTarget.targetVersionCode,
        targetVersion: alreadyTargetRaw.targetVersion,
      );
      final latest = _gateway.latestPatch;
      final latestTarget = _gateway.latestTargetVersionCode;
      // 已装补丁正在跑（next 不比 current 新）绝不进待重启：
      // 防 running 读不到时每启动弹窗→无限重启循环。
      if (already != null &&
          current != null &&
          !hotPatchNewer(
            alreadyTarget.targetVersionCode,
            already,
            currentTarget.targetVersionCode,
            current,
          ) &&
          (latest == null ||
              !hotPatchNewer(
                latestTarget,
                latest,
                alreadyTarget.targetVersionCode,
                already,
              ))) {
        _failStreak = 0;
        state.value = state.value.copyWith(
          phase: HotUpdatePhase.upToDate,
          currentPatch: current,
          currentTargetVersionCode: currentTarget.targetVersionCode,
          currentTargetVersion: currentTarget.targetVersion,
          latestPatch: latest ?? current,
          latestTargetVersionCode: latestTarget,
          lastCheckedAt: _now(),
          message: '已是最新',
        );
        return;
      }
      if (already != null &&
          latest != null &&
          !hotPatchNewer(
            latestTarget,
            latest,
            alreadyTarget.targetVersionCode,
            already,
          )) {
        _failStreak = 0;
        state.value = state.value.copyWith(
          phase: HotUpdatePhase.restartRequired,
          currentPatch: current,
          currentTargetVersionCode: currentTarget.targetVersionCode,
          currentTargetVersion: currentTarget.targetVersion,
          nextPatch: already,
          nextTargetVersionCode: alreadyTarget.targetVersionCode,
          nextTargetVersion: alreadyTarget.targetVersion,
          latestPatch: latest,
          latestTargetVersionCode: latestTarget,
          lastCheckedAt: _now(),
          notes: _gateway.nextPatchNotes,
          message: '热更新已下载，重启软件即生效，不用重装',
        );
        return;
      }
      // 已启动的自动检查在听书开始后才走到下载：入口那道
      // active 闸拦不住在途轮次，下载 19MB 前再核一次，会话
      // 在场就整轮延后（不记失败、不吃节流，停下后呈现器
      // 补查）。手动检查不延后：用户点了就真下载。
      if (!manual &&
          ListeningSession.instance.blocksHotUpdateAt(_now())) {
        _lastAutoCheck = null;
        state.value = state.value.copyWith(
          phase: HotUpdatePhase.upToDate,
          currentPatch: current,
          currentTargetVersionCode: currentTarget.targetVersionCode,
          currentTargetVersion: currentTarget.targetVersion,
          latestPatch: latest ?? current,
          latestTargetVersionCode: latestTarget,
          message: '听书中，补丁下载延后',
        );
        return;
      }
      var lastPercent = -1;
      await _gateway.download(
        onInstalling: (stage) {
          state.value = state.value.copyWith(
            phase: HotUpdatePhase.checking,
            message: stage,
          );
        },
        onProgress: (received, total) {
          final percent = total > 0 ? received * 100 ~/ total : 0;
          if (percent == lastPercent) return;
          lastPercent = percent;
          state.value = state.value.copyWith(
            phase: HotUpdatePhase.checking,
            progressReceived: received,
            progressTotal: total,
            message: '正在下载补丁 $percent%',
          );
        },
      );
      final next = await _gateway.nextPatch();
      final nextTarget = await _gateway.nextTarget();
      _failStreak = 0;
      state.value = state.value.copyWith(
        phase: HotUpdatePhase.restartRequired,
        currentPatch: current,
        currentTargetVersionCode: currentTarget.targetVersionCode,
        currentTargetVersion: currentTarget.targetVersion,
        nextPatch: next,
        nextTargetVersionCode: nextTarget.targetVersionCode,
        nextTargetVersion: nextTarget.targetVersion,
        latestPatch: _gateway.latestPatch ?? next,
        latestTargetVersionCode: _gateway.latestTargetVersionCode,
        lastCheckedAt: _now(),
        notes: _gateway.nextPatchNotes,
        message: '热更新已下载，重启软件即生效，不用重装',
      );
      AppLog.i(
        'hot_update',
        '补丁已下载 current=$current next=$next '
            'target=${nextTarget.targetVersion}',
      );
    } catch (error) {
      _lastAutoCheck = _now().subtract(
        autoCheckInterval - const Duration(minutes: 1),
      );
      _failStreak++;
      _retryTimer?.cancel();
      final backoff = _failStreak <= 1
          ? const Duration(minutes: 1)
          : _failStreak == 2
          ? const Duration(minutes: 2)
          : const Duration(minutes: 5);
      _retryTimer = Timer(backoff, () {
        _lastAutoCheck = null;
        unawaited(checkAutomatically(force: true));
      });
      state.value = state.value.copyWith(
        phase: HotUpdatePhase.failed,
        latestPatch: _gateway.latestPatch,
        latestTargetVersionCode: _gateway.latestTargetVersionCode,
        lastCheckedAt: _now(),
        message:
            '热更新失败：${hotUpdateFailureReason(error)}，${backoff.inMinutes}分钟后自动重试（也可点检查更新）',
      );
      AppLog.w('hot_update', '检查/下载失败', error: error);
    }
  }

  /// 补丁落盘后自动弹窗提示重启（2026-12-16 用户令）：同一
  /// 补丁本进程弹一次，用户选稍后就下次打开自动生效；新补丁
  /// 再弹。导航没就绪/上下文已卸载时不记已弹，呈现器会重试，
  /// 不许把提示悄悄丢掉。返回是否已发起重启。
  Future<bool> promptRestartIfNeeded(
    BuildContext context, {
    bool force = false,
  }) async {
    if (!needsRestartPrompt || !context.mounted) return false;
    // 自动弹窗听书会话在场绝不弹重启框打断（更不许误触立即
    // 重启）；用户手动检查欠的弹窗 force 放行，真弹。
    if (!force &&
        !_manualPromptRequested &&
        ListeningSession.instance.blocksHotUpdateAt(_now())) {
      return false;
    }
    final patch = state.value.nextPatch;
    _promptShowing = true;
    bool? choice;
    try {
      choice = await showDialog<bool>(
        context: context,
        useRootNavigator: true,
        // 必须点「立即重启」或「下次打开时生效」，点空白/返回键
        // 不会把提示误关掉后就再也不弹。
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('热更新已自动下载'),
          content: SingleChildScrollView(
            child: Text(
              hotPatchPromptText(
                patch,
                state.value.notes,
                targetVersion: state.value.nextTargetVersion,
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('下次打开时生效'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('立即重启'),
            ),
          ],
        ),
      );
    } finally {
      _promptShowing = false;
    }
    // 弹窗真正显示并拿到选择才记已弹；异常/被系统收走下轮再弹。
    if (choice == null) return false;
    _manualPromptRequested = false;
    _promptedPatch = hotPatchBlacklistKey(
      state.value.nextTargetVersionCode,
      patch ?? -1,
    );
    if (!choice) return false;
    return restartNow();
  }

  /// 换进程重启（现成 CoreRestartActivity 桥，换核同路）。
  /// 刮削前台保活会让进程不死，必须走这里主动重启，
  /// 不能指望划掉重开。
  Future<bool> restartNow() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _restartChannel.invokeMethod<bool>('restart') ?? false;
    } catch (_) {
      return false;
    }
  }
}

/// 根导航绑定：启动/回前台/前台每 10 分钟自动查补丁并下载，
/// 下载完从根导航自动弹窗提示重启，任意页面都弹得到
/// （2026-12-16 用户令「热更新要自动更新弹窗提示重启」）。
class HotUpdatePresenter with WidgetsBindingObserver {
  HotUpdatePresenter._();
  static final HotUpdatePresenter instance = HotUpdatePresenter._();

  GlobalKey<NavigatorState>? _navigatorKey;
  bool _listening = false;
  Timer? _timer;
  Timer? _signalTimer;
  Timer? _promptRetry;
  int _promptAttempts = 0;

  void bind(GlobalKey<NavigatorState> navigatorKey) {
    _navigatorKey = navigatorKey;
    if (_listening) {
      _tryPrompt();
      return;
    }
    _listening = true;
    HotUpdateService.instance.state.addListener(_onState);
    ListeningSession.instance.addListener(_onListeningChanged);
    WidgetsBinding.instance.addObserver(this);
    // 软件一直开着也要自动更新：前台定时查（服务里 10 分钟
    // 节流），补丁上架后不用等冷启动/切后台，下载完自动弹窗。
    _timer ??= Timer.periodic(
      HotUpdateService.autoCheckInterval,
      (_) => unawaited(HotUpdateService.instance.checkAutomatically()),
    );
    // 仓库推送信号每分钟轮询：补丁一上架仓库，app 约 1 分钟
    // 内收到信号自动后台下载，不用打开软件更新页手动检查。
    _signalTimer ??= Timer.periodic(
      HotUpdateService.pushSignalInterval,
      (_) => unawaited(HotUpdateService.instance.pollPushSignal()),
    );
    // 补丁启动确认延后20秒稳定运行才清回滚计数（2026-12-18
    // 149卡完闪退定根之四）：旧口径首帧即确认，补丁若首装
    // 卡顿后闪退/被杀计数已被清，崩两次回滚永不触发、坏
    // 补丁钉死。延后确认后20秒内崩溃照常计数、两次回滚。
    Timer(const Duration(seconds: 20), () {
      unawaited(HotUpdateService.instance.confirmBoot());
    });
    unawaited(HotUpdateService.instance.checkAutomatically());
    _tryPrompt();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回前台再查（10 分钟节流在服务里），补丁不用等下次冷启动；
    // 已下载待重启但还没弹过的，回前台立刻补弹窗。
    if (state == AppLifecycleState.resumed) {
      unawaited(HotUpdateService.instance.checkAutomatically(force: true));
      unawaited(HotUpdateService.instance.pollPushSignal());
      _tryPrompt();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // 切后台立刻查一次并后台下载（进程还活着时），下载好
      // 回前台立即弹窗；进程被系统杀掉的靠原生闹钟随整包。
      unawaited(HotUpdateService.instance.pollPushSignal());
      unawaited(HotUpdateService.instance.checkAutomatically(force: true));
    }
  }

  void _onState() {
    if (HotUpdateService.instance.needsRestartPrompt) {
      _tryPrompt(force: HotUpdateService.instance.manualPromptRequested);
    }
  }

  /// 听书会话结束后补上被延后的补丁检查与重启弹窗。
  void _onListeningChanged() {
    if (ListeningSession.instance.blocksHotUpdateAt(DateTime.now())) {
      return;
    }
    unawaited(HotUpdateService.instance.pollPushSignal());
    unawaited(HotUpdateService.instance.checkAutomatically(force: true));
    _tryPrompt();
  }

  /// 手动检查下载完催弹入口（听书中也弹）；自动路径 force
  /// 为 false，听书在场照旧延后、停下后补弹。
  void tryPrompt({bool force = false}) => _tryPrompt(force: force);

  void _tryPrompt({bool force = false}) {
    if (!force &&
        !HotUpdateService.instance.manualPromptRequested &&
        ListeningSession.instance.blocksHotUpdateAt(DateTime.now())) {
      return;
    }
    if (!HotUpdateService.instance.needsRestartPrompt) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    // 在后台不弹窗（弹了用户也看不见还记成已弹），回前台再弹。
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    final context = _navigatorKey?.currentContext;
    if (context == null || !context.mounted) {
      // 导航还没就绪（启动竞态）：稍后重试，不丢提示。
      if (_promptAttempts >= 15) return;
      _promptAttempts++;
      _promptRetry?.cancel();
      _promptRetry = Timer(const Duration(seconds: 2), _tryPrompt);
      return;
    }
    _promptAttempts = 0;
    // 等当前帧画完再弹，避开启动/切页动画中 showDialog 被吞。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _navigatorKey?.currentContext;
      if (ctx == null || !ctx.mounted) {
        _tryPrompt();
        return;
      }
      unawaited(
        HotUpdateService.instance.promptRestartIfNeeded(ctx, force: force),
      );
    });
  }
}
