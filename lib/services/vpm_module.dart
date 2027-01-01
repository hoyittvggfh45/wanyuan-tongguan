// vpm 音乐模块适配（用户 2026-12-23 12:30 上传 MusicBox
// v0.9.165 .vpm 令「适配添加这种音乐模块」，13:20 又上传
// MusicK v0.3.46 .vpm 令适配上市场做成音乐模块）：最新令
// 覆盖此前音乐全删对本模块的限制——只放行这种 vpm 音乐
// 模块，不复活音乐站点/市场音乐站源。包形态：zip 内
// manifest.json（kind 含 ui，如 ui 或 engine,native,ui；
// sdk、entry 入口类、desktopRoute、files 逐文件 sha256）+
// classes.dex + assets/* + 可选 lib/arm64-v8a/*.so 原生
// 后端（MusicK 内置 Go 后端端口 2591）+ signer 件。
// 原生宿主并行实现（DexClassLoader 加载 dex、PlatformView
// 渲染模块 UI），本服务只管验包与落盘：装到
// appSupport/vpm_modules/<id>/（classes.dex 只读、assets/、
// module-info.json、data/ 数据目录更新保留），打开走
// VpmModulePage 的 PlatformView + MethodChannel 契约。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'music_mini_player.dart';
import 'musick_lx_seed.dart';
import 'source_registry.dart';
import 'hot_asset_override.dart';
import 'ktv_cleartext_proxy.dart';
import 'listening_session.dart';
import 'local_media_proxy.dart';

/// 本壳支持的 vpm 模块 sdk 上限：清单 sdk 高于它拒装，
/// 不装完打不开假活。
const int kVpmHostSdk = 12;

/// 原生宿主通道：ping / back{viewId} / close{moduleId}，
/// native->Dart play{url,title}（MV 进壳播放器）。
const String kVpmModuleChannel = 'fqapp/vpm_module';

/// 模块页 PlatformView 类型，creationParams
/// {moduleId, dexPath, entry, route, dataDir}。
const String kVpmModuleViewType = 'fqapp/vpm_module_page';

/// 现行音乐模块唱KTV：曲库内置自动加载只认它。
const String kKtvModuleId = 'org.local.ktv';

/// 演员库插件（2026-12-31 用户批准整套插件化批1定版）：
/// 市场条目 id 与模块本体 id 分开登记（同 MusicK 口径）——
/// 市场只给这一条 vpm 开收录例外（category 模块、名称
/// 🔞演员库），其余 app/env/工具/引擎/数据条目继续隐藏；
/// 数据库条目 com.fanren.plugin.data.actress_db 不放行、
/// 继续市场面隐藏，148MB 库不打进插件包。模块 id 尾段
/// actress 与市场条目尾段一致，已装对账/卸载兜底同路。
const String kActressPluginId = 'com.fanren.plugin.vpm.actress';
const String kActressModuleId = 'com.fanren.actress';

/// 存量用户自动安装的卸载墓碑键：用户主动卸载演员库插件
/// 后记账，自动安装不再把插件装回（手动市场安装清墓碑）。
const String kActressPluginUninstalledKey =
    'actress_plugin_user_uninstalled_v1';

/// dr引擎更新包（2026-12-30 用户上传 drengine.vpm 令
/// 「引擎更新一下」）：v1.7.15（versionCode 61、sdk12、
/// kind engine,ui,native），比市场旧版 1.7.7 新。随补丁
/// 资产下发，已装旧版启动自动更新（data/ 保留、装好即
/// 加载登记站源），未装不强装，用户装了更新版不降级。
const String kDrEngineModuleId = 'org.local.drengine';
const String kDrEngineAsset = 'assets/modules/drengine.vpm';
const int kDrEngineVersionCode = 61;
const String kDrEnginePackageSha256 =
    'd5e4eabf5b4d2bc1297ad5e4a011341551f0918f331fd19d7d4d16af7b96a584';

/// 唱KTV 合并内置（用户 2026-12-23 20:43 上传 KTV vpm +
/// pan jar 令「模块加这个jar一起用的合并内置进去」、20:44
/// 续令「在线数据库也要」）：唱KTV v3.5（versionCode 27，
/// 与 pan-v1282 同源）随包 assets 内置，热补丁 bundle 带
/// assets/modules/ktv.vpm + assets/jars/pan.jar 下发；
/// 启动自动装模块（缺失或旧版才装，用户已装更新版不动），
/// 装好即后台预载在线曲库到 files/song.db，与 pan jar 的
/// FeimaoKtv 站共用同一份库。不用去市场装、不用导入文件。
const String kBuiltinKtvAsset = 'assets/modules/ktv.vpm';

/// v3.6（versionCode 28，用户 2026-12-23 22:06 报 ktv 没有
/// 歌曲数据）：dex 内 mysoto 明文域名同长度改指本机代理
/// 127.0.0.1:1899（壳明文禁令挡模块直连，见
/// ktv_cleartext_proxy.dart），升版让已装旧版自动替换。
const int kBuiltinKtvVersionCode = 28;

/// 内置唱KTV 包本体哈希与兜底下载路（用户 2026-12-24
/// 09:16 截图曲库下载失败「数据库地址呢」：界面还是
/// vpm2.7 旧版，曲库接口明文直连被壳明文禁令挡下，
/// 报「曲库接口无响应」、song.db 不存在）。定根：旧版
/// versionCode 19 本应被 ensureBuiltin 用内置 v3.6 资产
/// 替换，但 154 整包还没带 ktv.vpm 资产、补丁 67 起
/// 瘦身包又省略 assets 靠继承，跳过过渡包 66 的手机
/// 继承链断了、资产永远到不了，ensure 静默失败、旧版
/// 一直留着。兜底：资产读不到/版本不够时从仓库补丁
/// 分支下载同一份内置包，sha256 钉死验过才装；下一
/// 合并补丁另须强制带 assets 两件关闭跳包洞。
const String kBuiltinKtvPackageSha256 =
    '4f21f111c06e47f7fc4990a812e78ef69971178d1eb4fedbd9e9d3f4b4563ef0';
const List<String> kBuiltinKtvPackageUrls = [
  'https://raw.githubusercontent.com/hoyittvggfh45/'
      'wanyuan-tongguan/hotpatch-151-patch71/'
      'assets/modules/ktv.vpm',
  'https://cdn.jsdelivr.net/gh/hoyittvggfh45/'
      'wanyuan-tongguan@hotpatch-151-patch71/'
      'assets/modules/ktv.vpm',
  'https://gh-proxy.com/https://raw.githubusercontent.com/'
      'hoyittvggfh45/wanyuan-tongguan/hotpatch-151-patch71/'
      'assets/modules/ktv.vpm',
];

/// 模块 dex 完整性校验（用户 2026-12-24 01:23 截图
/// 「音乐模块打开失败 Didn't find class
/// org.local.ktv.KtvModule on path: DexPathList[[],...]」）：
/// DexPathList 为空说明 DexClassLoader 根本没打开 dex——
/// 手机上已装 classes.dex 已损坏/半装（装卸竞态、进程被
/// 杀、旧版残留），而此前 installed() 只看文件存在、
/// ensureBuiltin 只看版本号，坏 dex 永远不重装自愈。
/// 校验 dex 头：魔数、file_size 与实际长度一致、
/// header_size=112、SHA-1 签名（偏移 32 起）、adler32
/// 校验和（偏移 12 起），任一不过即损坏。
bool isValidModuleDexBytes(List<int> bytes) {
  if (bytes.length < 112) return false;
  if (bytes[0] != 0x64 ||
      bytes[1] != 0x65 ||
      bytes[2] != 0x78 ||
      bytes[3] != 0x0A ||
      bytes[7] != 0) {
    return false;
  }
  int u32(int off) =>
      bytes[off] |
      (bytes[off + 1] << 8) |
      (bytes[off + 2] << 16) |
      (bytes[off + 3] << 24);
  if (u32(32) != bytes.length || u32(36) != 112) return false;
  final sig = sha1.convert(bytes.sublist(32)).bytes;
  for (var i = 0; i < 20; i++) {
    if (bytes[12 + i] != sig[i]) return false;
  }
  var a = 1;
  var b = 0;
  for (var i = 12; i < bytes.length; i++) {
    a = (a + bytes[i]) % 65521;
    b = (b + a) % 65521;
  }
  return u32(8) == ((b << 16) | a);
}

/// dex 里有没有定义声明的入口类：扫 class_defs 经
/// type_ids 还原描述符比对，不只扫 string_ids 引用——
/// 只引用不定义的串包 dex 此前会被判完好放行，宿主
/// loadClass 照样入口类找不到（2026-12-24 审计）。
/// dex 结构完好、哈希标记也对，但落盘 dex 不是这个
/// 模块的（串包/旧账 entry 对不上）时入口不在即损坏重装。
bool dexContainsEntryClass(List<int> dex, String entry) {
  final want = 'L${entry.trim().replaceAll('.', '/')};';
  if (want.length <= 2 || dex.length < 112) return false;
  int u32(int off) =>
      dex[off] |
      (dex[off + 1] << 8) |
      (dex[off + 2] << 16) |
      (dex[off + 3] << 24);
  final stringCount = u32(56);
  final stringOff = u32(60);
  final typeCount = u32(64);
  final typeOff = u32(68);
  final classCount = u32(96);
  final classOff = u32(100);
  if (stringCount <= 0 ||
      stringCount > 200000 ||
      typeCount <= 0 ||
      typeCount > 200000 ||
      classCount <= 0 ||
      classCount > 200000 ||
      stringOff + stringCount * 4 > dex.length ||
      typeOff + typeCount * 4 > dex.length ||
      classOff + classCount * 32 > dex.length) {
    return false;
  }
  String? stringAt(int idx) {
    if (idx < 0 || idx >= stringCount) return null;
    var pos = u32(stringOff + idx * 4);
    if (pos >= dex.length) return null;
    while (pos < dex.length && (dex[pos] & 0x80) != 0) {
      pos++;
    }
    pos++;
    final start = pos;
    while (pos < dex.length && dex[pos] != 0) {
      pos++;
    }
    if (pos - start != want.length) return null;
    return String.fromCharCodes(dex.sublist(start, pos));
  }

  for (var i = 0; i < classCount; i++) {
    final classIdx = u32(classOff + i * 32);
    if (classIdx >= typeCount) continue;
    final descriptorIdx = u32(typeOff + classIdx * 4);
    if (stringAt(descriptorIdx) == want) return true;
  }
  return false;
}

class VpmModuleInfo {
  const VpmModuleInfo({
    required this.id,
    required this.name,
    required this.version,
    required this.versionCode,
    required this.entry,
    required this.desktopRoute,
    this.homeRoute = '',
    this.navigation = '',
    required this.icon,
    required this.description,
    required this.developer,
    required this.sdk,
    required this.minSdk,
    required this.abi,
    this.kind = '',
    this.lifecycle = false,
    this.categories = const [],
    this.inheritHostTheme = false,
    this.adult = false,
  });

  /// 模块 id（清单 id，如 com.blanktimeline.musicbox），落盘目录名。
  final String id;
  final String name;
  final String version;
  final int versionCode;

  /// dex 入口类全名（如 com.blanktimeline.musicbox.MusicModule）。
  final String entry;

  /// 桌面路由（清单 desktopRoute，缺省 home），打开时传给宿主。
  final String desktopRoute;

  /// 首页路由（清单 homeRoute，MusicK=home）：打开优先走它，
  /// 宿主还会调入口 homeRoute() 触发模块后端拉起。
  final String homeRoute;

  /// 导航形态（清单 navigation，MusicK=immersive）：immersive
  /// 时壳不摆顶栏、模块界面全屏（用户 2026-12-23 截图
  /// 「要这个的界面」——首页/本地/搜索+现在就听整页）。
  final String navigation;

  bool get immersive => navigation.trim().toLowerCase() == 'immersive';

  /// 打开路由：homeRoute 优先，缺省 desktopRoute。
  String get openRoute =>
      homeRoute.trim().isEmpty ? desktopRoute : homeRoute.trim();

  /// 图标相对路径（assets/module-icon.png，可空）。
  final String icon;
  final String description;
  final String developer;
  final int sdk;
  final int minSdk;
  final String abi;

  /// 清单 kind（ui / engine,ui,native / ui,vpn,native,proxy）。
  final String kind;

  /// 清单 lifecycle（sdk11+）：true 时宿主随主功能启动加载、
  /// 派发 onInstall/onEnable/onHostReady 与 sdk12 前后台/内存事件。
  final bool lifecycle;

  /// 清单 categories（sdk11+，如 source/handler/skin）。
  final List<String> categories;

  /// 清单 inheritHostTheme（sdk11+）：沉浸页继承宿主色板。
  final bool inheritHostTheme;

  /// 清单 adult：成人模块标记（演员库插件批1）。底栏/
  /// 模块区/市场三面按 MidnightGate 过滤；演员库插件本体
  /// 即使清单漏写也恒成人（[isAdultModule]），不靠清单自报。
  final bool adult;

  bool get isAdultModule =>
      adult || id == kActressModuleId || name.startsWith('🔞');

  Set<String> get kindTokens => kind
      .split(',')
      .map((e) => e.trim().toLowerCase())
      .where((e) => e.isNotEmpty)
      .toSet();
  bool get hasUi => kindTokens.contains('ui');
  bool get isEngine => kindTokens.contains('engine');
  bool get isService => kindTokens.contains('service');
  bool get isVpn => kindTokens.contains('vpn');

  /// 纯引擎/服务模块（kind 无 ui，如海阔引擎 kind=engine
  /// sdk10，2026-12-30 用户上传导入被「kind 不含 ui」拒装
  /// 令添加适配）：不按音乐模块要求 ui，装后 lifecycle 式
  /// 加载 attach+engine+registerSource，模块区照常显示可
  /// 打开其入口页（有 pages 时）。
  bool get isEngineOnly => !hasUi && (isEngine || isService);

  /// 装完/启动即加载：lifecycle、引擎、服务类都不等打开页。
  bool get autoLoad => lifecycle || isEngine || isService;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'version': version,
    'versionCode': versionCode,
    'entry': entry,
    'desktopRoute': desktopRoute,
    'homeRoute': homeRoute,
    'navigation': navigation,
    'icon': icon,
    'description': description,
    'developer': developer,
    'sdk': sdk,
    'minSdk': minSdk,
    'abi': abi,
    'kind': kind,
    'lifecycle': lifecycle,
    'categories': categories,
    'inheritHostTheme': inheritHostTheme,
    'adult': adult,
  };

  static VpmModuleInfo? fromJson(Map<String, dynamic> raw) {
    final id = '${raw['id'] ?? ''}'.trim();
    final entry = '${raw['entry'] ?? ''}'.trim();
    if (!_isDottedId(id) || entry.isEmpty) return null;
    int asInt(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
    return VpmModuleInfo(
      id: id,
      name: '${raw['name'] ?? id}'.trim().isEmpty
          ? id
          : '${raw['name']}'.trim(),
      version: '${raw['version'] ?? ''}'.trim(),
      versionCode: asInt(raw['versionCode']),
      entry: entry,
      desktopRoute: '${raw['desktopRoute'] ?? ''}'.trim().isEmpty
          ? 'home'
          : '${raw['desktopRoute']}'.trim(),
      homeRoute: '${raw['homeRoute'] ?? ''}'.trim(),
      navigation: '${raw['navigation'] ?? ''}'.trim(),
      icon: '${raw['icon'] ?? ''}'.trim(),
      description: '${raw['description'] ?? ''}'.trim(),
      developer: '${raw['developer'] ?? ''}'.trim(),
      sdk: asInt(raw['sdk']),
      minSdk: asInt(raw['minSdk']),
      abi: '${raw['abi'] ?? ''}'.trim(),
      kind: '${raw['kind'] ?? ''}'.trim(),
      lifecycle: raw['lifecycle'] == true,
      categories: raw['categories'] is List
          ? [
              for (final e in raw['categories'] as List)
                if ('$e'.trim().isNotEmpty) '$e'.trim(),
            ]
          : const [],
      inheritHostTheme: raw['inheritHostTheme'] == true,
      adult: raw['adult'] == true,
    );
  }
}

/// 解析结果：清单信息 + 包内载荷文件（相对路径 → 字节，
/// 不含 manifest.json 本身）。
class VpmPackage {
  const VpmPackage(this.info, this.files);
  final VpmModuleInfo info;
  final Map<String, List<int>> files;
}

bool _isDottedId(String raw) =>
    RegExp(r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$').hasMatch(raw);

/// 包内路径规整：反斜杠转正斜杠、去 ./ 前缀；越界
/// （.. 段、绝对路径、盘符）返回 null。
String? _safeRelPath(String raw) {
  var name = raw.replaceAll('\\', '/').trim();
  while (name.startsWith('./')) {
    name = name.substring(2);
  }
  if (name.isEmpty || name.startsWith('/') || name.contains(':')) return null;
  final segments = name.split('/');
  if (segments.any((s) => s == '..' || s.isEmpty)) return null;
  return name;
}

/// 解 zip 并定位根部 manifest.json；不是 zip/无清单返回 null。
({
  Archive archive,
  Map<String, ArchiveFile> byName,
  Map<String, dynamic> manifest,
})?
_openVpmZip(List<int> bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) return null;
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    return null;
  }
  final byName = <String, ArchiveFile>{};
  for (final file in archive.files) {
    if (!file.isFile) continue;
    byName[file.name.replaceAll('\\', '/')] = file;
  }
  final manifestFile = byName['manifest.json'];
  if (manifestFile == null) return null;
  try {
    final decoded = jsonDecode(utf8.decode(manifestFile.content as List<int>));
    if (decoded is! Map<String, dynamic>) return null;
    return (archive: archive, byName: byName, manifest: decoded);
  } catch (_) {
    return null;
  }
}

/// 是不是 vpm 形态（根部 manifest.json 且 kind=ui 或带
/// classes.dex）：本地导入按内容认、先于文本判型。形态对
/// 但包坏也算认得——安装时 parse 抛中文原因，不落到文本
/// 判型报一串乱码。Hope 包（manifest+main.js、无 dex、
/// kind 非 ui）不误认。
/// kind 是逗号分隔的能力表（MusicBox=ui，MusicK=
/// engine,native,ui，海阔引擎=engine）：ui 类照旧打开，
/// engine/service 无 ui 类按引擎/服务模块装载，不再一律
/// 当音乐模块要求 kind 含 ui。
Set<String> _kindTokens(Object? raw) => '${raw ?? ''}'
    .split(',')
    .map((e) => e.trim().toLowerCase())
    .where((e) => e.isNotEmpty)
    .toSet();

bool _kindHasUi(Object? raw) => _kindTokens(raw).contains('ui');

/// 本壳认的模块形态：ui/engine/service 至少占一；
/// native/vpn/proxy 是修饰位，单独出现不算形态。
bool _kindRecognized(Object? raw) {
  final tokens = _kindTokens(raw);
  return tokens.contains('ui') ||
      tokens.contains('engine') ||
      tokens.contains('service');
}

bool looksLikeVpm(List<int> bytes) {
  final opened = _openVpmZip(bytes);
  if (opened == null) return false;
  return _kindHasUi(opened.manifest['kind']) ||
      opened.byName.containsKey('classes.dex');
}

/// 解析 vpm 包；不是该形态返回 null，形态对但包坏抛
/// FormatException 给中文原因（不装完假活）。
VpmPackage? parseVpmPackage(List<int> bytes) {
  final opened = _openVpmZip(bytes);
  if (opened == null) return null;
  final manifest = opened.manifest;
  if (!_kindHasUi(manifest['kind']) &&
      !opened.byName.containsKey('classes.dex')) {
    return null;
  }
  if (!_kindRecognized(manifest['kind'])) {
    final rawKind = '${manifest['kind'] ?? ''}'.trim();
    throw FormatException(
      rawKind.isEmpty
          ? '模块清单没声明 kind，已拒装（本壳认 ui/engine/service）'
          : '模块清单 kind「$rawKind」本壳不认，已拒装（本壳认 ui/engine/service）',
    );
  }
  // 路径越界先查全包：任一文件越界整包拒。
  final files = <String, List<int>>{};
  for (final file in opened.archive.files) {
    if (!file.isFile) continue;
    final rel = _safeRelPath(file.name);
    if (rel == null) {
      throw const FormatException('模块包里有越界路径，已拒装');
    }
    if (rel == 'manifest.json') continue;
    files[rel] = file.content as List<int>;
  }
  final id = '${manifest['id'] ?? ''}'.trim();
  if (!_isDottedId(id)) {
    throw const FormatException('模块清单 id 不合法，已拒装');
  }
  final entry = '${manifest['entry'] ?? ''}'.trim();
  if (!_isDottedId(entry)) {
    throw const FormatException('模块清单没声明入口类 entry，已拒装');
  }
  final version = '${manifest['version'] ?? ''}'.trim();
  if (version.isEmpty) {
    throw const FormatException('模块清单没声明版本，已拒装');
  }
  final sdkRaw = manifest['sdk'];
  final sdk = sdkRaw is num ? sdkRaw.toInt() : int.tryParse('$sdkRaw') ?? 0;
  if (sdk <= 0) {
    throw const FormatException('模块清单没声明 sdk，已拒装');
  }
  if (sdk > kVpmHostSdk) {
    throw FormatException('模块需要更新的壳（模块 sdk $sdk，本壳支持到 $kVpmHostSdk），升级后再装');
  }
  final dex = files['classes.dex'];
  if (dex == null) {
    throw const FormatException('模块包里缺 classes.dex，已拒装');
  }
  // dex 魔数：'dex\n' + 三位版本号 + '\0'，头长 112 字节。
  if (dex.length < 112 ||
      dex[0] != 0x64 ||
      dex[1] != 0x65 ||
      dex[2] != 0x78 ||
      dex[3] != 0x0A ||
      dex[7] != 0) {
    throw const FormatException('模块 classes.dex 不是合法 dex，已拒装');
  }
  // 入口类必须真在 dex class_defs 里定义：清单与 dex
  // 不一致的包装上也打不开、还会被自愈反复重装同一份
  // 坏包，装前拒掉明示。
  if (!dexContainsEntryClass(dex, entry)) {
    throw FormatException('模块入口类 $entry 不在包内 dex 里，已拒装');
  }
  // files 逐文件 sha256 核对：清单声明的每个文件必须在包内
  // 且哈希对上；包内载荷（manifest/签名件除外）也必须被
  // 清单覆盖，不许夹带未校验文件。
  final declared = manifest['files'];
  if (declared is! Map || declared.isEmpty) {
    throw const FormatException('模块清单缺 files 校验表，已拒装');
  }
  final declaredHashes = <String, String>{};
  for (final e in declared.entries) {
    final rel = _safeRelPath('${e.key}');
    if (rel == null) {
      throw const FormatException('模块清单 files 里有越界路径，已拒装');
    }
    declaredHashes[rel] = '${e.value}'.trim().toLowerCase();
  }
  if (!declaredHashes.containsKey('classes.dex')) {
    throw const FormatException('模块清单 files 没覆盖 classes.dex，已拒装');
  }
  for (final e in declaredHashes.entries) {
    final content = files[e.key];
    if (content == null) {
      throw FormatException('模块包里缺清单声明的文件 ${e.key}，已拒装');
    }
    if (sha256.convert(content).toString() != e.value) {
      throw FormatException('模块文件 ${e.key} 校验没通过，已拒装');
    }
  }
  for (final rel in files.keys) {
    if (rel == 'signer.pub' || rel == 'signature.sig') continue;
    if (!declaredHashes.containsKey(rel)) {
      throw FormatException('模块包里有清单未覆盖的文件 $rel，已拒装');
    }
  }
  final icon = '${manifest['icon'] ?? ''}'.trim();
  if (icon.isNotEmpty && !files.containsKey(icon)) {
    throw const FormatException('模块包里缺清单声明的图标，已拒装');
  }
  // 原生后端（lib/<abi>/*.so，如 MusicK libmusick.so）：
  // 只收 arm64-v8a ELF，本机单架构，错架构装了也拉不起来。
  for (final e in files.entries) {
    if (!e.key.startsWith('lib/')) continue;
    final parts = e.key.split('/');
    if (parts.length != 3 ||
        parts[1] != 'arm64-v8a' ||
        !parts[2].endsWith('.so')) {
      throw FormatException('模块原生库路径不支持 ${e.key}，已拒装');
    }
    final so = e.value;
    final machine = so.length >= 20 ? so[18] | (so[19] << 8) : 0;
    if (so.length < 20 ||
        so[0] != 0x7F ||
        so[1] != 0x45 ||
        so[2] != 0x4C ||
        so[3] != 0x46 ||
        machine != 183) {
      throw FormatException('模块原生库 ${e.key} 不是 arm64 ELF，已拒装');
    }
  }
  final info = VpmModuleInfo.fromJson(manifest);
  if (info == null) {
    throw const FormatException('模块清单不完整，已拒装');
  }
  if (info.abi.isNotEmpty && info.abi != 'arm64-v8a' && info.abi != 'any') {
    throw FormatException('模块架构 ${info.abi} 不支持（本机只出 arm64），已拒装');
  }
  // dex 宿主引用扫描（2026-12-24 审计：sdk 数字门挡不住
  // 低 sdk 模块引用更多宿主面，装完打开才 NoClassDefFound
  // 黑屏）：引用宿主没有的 com.fongmi.vodplus.module 类
  // 在 parse 阶段拒装并明示缺什么。
  final missing = missingVpmHostClasses(dex);
  if (missing.isNotEmpty) {
    throw FormatException('模块需要本壳还没有的宿主类 ${missing.join('、')}，已拒装（等宿主补齐再装）');
  }
  return VpmPackage(info, files);
}

/// 原生宿主是否已到本版（ping 通道）：宿主未到（旧整包
/// 热补丁先行）时模块页显中文错误+重试，不假活。
Future<bool> vpmHostAvailable() async {
  if (!Platform.isAndroid) return false;
  for (var attempt = 0; attempt < 3; attempt++) {
    try {
      final result = await const MethodChannel(
        kVpmModuleChannel,
      ).invokeMethod<dynamic>('ping').timeout(const Duration(seconds: 3));
      if (result != false) return true;
    } catch (_) {}
    if (attempt < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }
  // 宿主没注册多半是补丁 dex 被 dex-opt 旧 oat 拒开
  // （2026-12-24 10:19 MusicK 宿主缺失、KTV 同坏）：
  // 当场清掉旧 oat，下次重启 Entry 重新加载宿主回来，
  // 不用等下一补丁。清失败不抛，错误页照常明示。
  try {
    final override = HotAssetOverride.dir;
    if (override != null && override.isNotEmpty) {
      final optDir = Directory(
        '${Directory(override).parent.parent.path}/dex-opt',
      );
      if (await optDir.exists()) await optDir.delete(recursive: true);
    }
  } catch (_) {}
  return false;
}

/// MusicBox 已被唱KTV 替换删除（用户 2026-12-23 18:29 令
/// 用唱KTV 替换音乐模块、19:29 报导航栏两个音乐模块没有
/// 删除、19:35 再令删除截图里的 MusicBox）：市场条目已撤，
/// 已装存量照聚多星墓碑口径扫到即关模块删落盘不进已装表
/// （底栏钮/市场已装卡随之消失），再装一律拒。MusicK 于
/// 同日 21:19 用户令「music ck上架」恢复上架，不再墓碑，
/// 已装存量保留、市场可装。
bool isRemovedMusicModule(String id, String name) {
  final text = '$id $name'.toLowerCase();
  return text.contains('musicbox');
}

/// 模块推来的 MV/封面链升 https（用户 2026-12-23 20:01
/// 播放诊断错误码 2007）：MusicK 推的酷狗 MV 是 http 明文
/// 链，壳 network_security_config 只许本机明文，ExoPlayer
/// 直接回 ERROR_CODE_IO_CLEARTEXT_NOT_PERMITTED(2007) 等不到
/// 首帧。照评论头像既有口径只换 scheme、路径查询逐字节保留
/// 走 CDN 的 https 端点；本机后端 127.0.0.1/localhost 明文
/// 本就放行不动，非 http 链原样。
String vpmPlayableUrl(String raw) {
  final url = raw.trim();
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return url;
  if (uri.host == '127.0.0.1' || uri.host == 'localhost') return url;
  // 唱KTV mysoto 明文链上游未必有 TLS，改走本机代理
  // （ktv_cleartext_proxy.dart），不升 https 赌端点。
  final proxied = ktvProxiedUrl(url);
  if (proxied != url) return proxied;
  return 'https${url.substring(4)}';
}

/// 宿主契约类全集（android/hotpatch-dex 的
/// com.fongmi.vodplus.module 包）：dex 引用超出此集即缺类。
const Set<String> kVpmHostClasses = {
  'ModuleEntry',
  'ModuleEnvironment',
  'ModulePage',
  'ModuleTab',
  'PageHost',
  'PageProvider',
  'ExternalResult',
  'HostServices',
  'ModuleSource',
  'SourceRequest',
  'CrawlerEngine',
  'NativeLibraries',
  'ModuleUi',
  'ModuleUi\$Input',
  'PageWidgets',
  'PageWidgets\$Icon',
  'PageWidgets\$Text',
  'ProxyHost',
  'VpnControl',
  'VpnHost',
  'VpnSession',
  'media/MediaResolver',
  'media/ModuleMedia',
  'media/ModuleLine',
  'media/ModuleEpisode',
  'media/ModuleEpisode\$Builder',
  'media/ModuleLine\$Builder',
  'media/ModuleMedia\$Builder',
  // 批1契约白名单扩容（逐个核宿主实现）：ModuleTasks
  // 宿主真实现（TasksImpl 调度/网络监听/停用取消）；
  // actress/ActressHost 宿主真实现（转发 Dart 宿主桥，
  // 仅演员库插件可调）。catalog/settings/config/fonts/
  // navigation/slot/content/detail 等宿主口是桩或抛
  // UnsupportedOperationException，不放行——插件 dex
  // 引用它们装时即报缺类，不装完才撞墙。
  'ModuleTasks',
  'ModuleTasks\$Handle',
  'actress/ActressHost',
};

/// 扫 dex string_ids 里 com/fongmi/vodplus/module 引用，
/// 回宿主没有的类名表（空=契约齐）。
List<String> missingVpmHostClasses(List<int> dex) {
  if (dex.length < 112) return const [];
  int u32(int off) =>
      dex[off] |
      (dex[off + 1] << 8) |
      (dex[off + 2] << 16) |
      (dex[off + 3] << 24);
  final count = u32(56);
  final off = u32(60);
  if (count <= 0 || count > 200000 || off + count * 4 > dex.length) {
    return const [];
  }
  final missing = <String>{};
  const prefix = 'Lcom/fongmi/vodplus/module/';
  for (var i = 0; i < count; i++) {
    var pos = u32(off + i * 4);
    if (pos >= dex.length) continue;
    // uleb128 utf16 长度跳过，再读 MUTF-8 到 NUL。
    while (pos < dex.length && (dex[pos] & 0x80) != 0) {
      pos++;
    }
    pos++;
    final start = pos;
    while (pos < dex.length && dex[pos] != 0) {
      pos++;
    }
    if (pos - start < prefix.length) continue;
    final text = String.fromCharCodes(dex.sublist(start, pos));
    if (!text.startsWith(prefix) || !text.endsWith(';')) continue;
    final cls = text.substring(prefix.length, text.length - 1);
    if (!kVpmHostClasses.contains(cls)) missing.add(cls);
  }
  return missing.toList()..sort();
}

bool _vpmHostHandlerReady = false;

/// 模块推播/页内关闭回调（MusicMiniPlayerHost 登记）：
/// 与站源登记共用同一条通道同一份 handler——此前两处各
/// setMethodCallHandler 互相覆盖，后登记者把先登记者的
/// play/closePage 或 sourceRegistered 吞掉。批1统一分发：
/// 本文件是通道唯一 handler，play/closePage 转交这里。
Future<dynamic> Function(MethodCall call)? _vpmPlayHandler;

void registerVpmPlayHandler(
  Future<dynamic> Function(MethodCall call)? handler,
) {
  _vpmPlayHandler = handler;
  ensureVpmHostHandler();
}

/// 演员库宿主桥回调（actress_plugin_host 登记）：dex 侧
/// ActressHost.call 经 Java 宿主转发到这里，args 含
/// moduleId/method/argsJson，回 JSON 字符串。未登记时
/// 回错误 JSON，不假活。
Future<String> Function(Map<String, dynamic> args)? _actressHostHandler;

void registerActressHostHandler(
  Future<String> Function(Map<String, dynamic> args)? handler,
) {
  _actressHostHandler = handler;
  ensureVpmHostHandler();
}

/// 宿主→Dart 回调登记：registerSource 真进站源列表、
/// removeSource 摘行、showModulePage 切模块区打开、
/// play/closePage 转迷你播放器宿主、actressHostCall 转
/// 演员库宿主桥。启动/装引擎模块前调一次。
void ensureVpmHostHandler() {
  if (_vpmHostHandlerReady) return;
  _vpmHostHandlerReady = true;
  const MethodChannel(kVpmModuleChannel).setMethodCallHandler((call) async {
    final args = call.arguments is Map
        ? Map<String, dynamic>.from(call.arguments as Map)
        : const <String, dynamic>{};
    switch (call.method) {
      case 'play':
      case 'closePage':
        return _vpmPlayHandler?.call(call);
      case 'actressHostCall':
        final handler = _actressHostHandler;
        if (handler == null) {
          return '{"ok":false,"error":"演员库宿主桥未就绪"}';
        }
        return handler(args);
      case 'sourceRegistered':
        await SourceRegistry.instance.addVpmEngineSource(
          moduleId: '${args['moduleId'] ?? ''}',
          instanceId: '${args['instanceId'] ?? ''}',
          name: '${args['name'] ?? ''}',
          api: '${args['api'] ?? ''}',
          extension: '${args['extension'] ?? ''}',
        );
        return true;
      case 'sourceRemoved':
        await SourceRegistry.instance.removeVpmEngineSource(
          '${args['moduleId'] ?? ''}',
          '${args['instanceId'] ?? ''}',
        );
        return true;
      case 'showModulePage':
        MusicMiniPlayerController.instance.requestInlineTab(
          '${args['moduleId'] ?? ''}',
          '${args['title'] ?? ''}',
        );
        return true;
      default:
        return null;
    }
  });
}

/// 壳本地媒体代理实际端口（9978 起找空闲）：dr引擎
/// proxyUrl 兜底调宿主 com.github.catvod.Proxy.getPort()
/// 拼 /proxy?do=dr 地址，端口不对封面/播放代理全落空。
/// 起不来回 9978 约定值，地址解包层仍能接。
Future<int> _localProxyPort() async {
  try {
    await LocalMediaProxy.instance.ensureStarted();
    return LocalMediaProxy.instance.port ?? 9978;
  } catch (_) {
    return 9978;
  }
}

/// 通知宿主加载模块（attach + engine() + registerSource）：
/// 引擎模块装完/启动即登记站源，不等打开页面。宿主未到
/// 静默，下次启动再试。
Future<bool> vpmLoadModule(
  VpmModuleInfo info, {
  String event = '',
  int previousVersionCode = 0,
}) async {
  ensureVpmHostHandler();
  if (!Platform.isAndroid) return false;
  try {
    final store = VpmModuleStore.instance;
    final ok = await const MethodChannel(kVpmModuleChannel)
        .invokeMethod<bool>('loadModule', {
          'moduleId': info.id,
          'dexPath': await store.dexPathOf(info.id),
          'entry': info.entry,
          'dataDir': await store.dataDirOf(info.id),
          'lifecycle': info.lifecycle,
          'sdk': info.sdk,
          'versionCode': info.versionCode,
          'event': event,
          'previousVersionCode': previousVersionCode,
          'proxyPort': await _localProxyPort(),
        })
        .timeout(const Duration(seconds: 15));
    return ok ?? false;
  } catch (_) {
    return false;
  }
}

/// 引擎模块站源调用：宿主调 entry.engine().create(req)
/// 拿 Spider 再调 home/category/detail/search/player/proxy，
/// 回 TVBox JSON Map。模块未装/引擎不支持抛中文错。
Future<Map<String, dynamic>> vpmEngineCall({
  required String moduleId,
  required String api,
  String extension = '',
  required String operation,
  String tid = '',
  int page = 1,
  String query = '',
  String vodId = '',
  String flag = '',
  String playId = '',
  Map<String, String> params = const {},
}) async {
  final store = VpmModuleStore.instance;
  final info = await store.infoOf(moduleId);
  if (info == null) {
    throw StateError('引擎模块 $moduleId 未安装，回插件市场安装后再打开');
  }
  final raw = await const MethodChannel(kVpmModuleChannel)
      .invokeMethod<dynamic>('engineCall', {
        'moduleId': info.id,
        'dexPath': await store.dexPathOf(info.id),
        'entry': info.entry,
        'dataDir': await store.dataDirOf(info.id),
        'api': api,
        'extension': extension,
        'operation': operation,
        'tid': tid,
        'page': page,
        'query': query,
        'vodId': vodId,
        'flag': flag,
        'playId': playId,
        'params': params,
        'proxyPort': await _localProxyPort(),
      })
      .timeout(const Duration(seconds: 90));
  if (raw is Map) return Map<String, dynamic>.from(raw);
  if (raw is String && raw.trim().isNotEmpty) {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  }
  return <String, dynamic>{};
}

class VpmModuleStore {
  VpmModuleStore({this._rootOverride, this._closeModule});

  static final VpmModuleStore instance = VpmModuleStore();
  final Directory? _rootOverride;

  /// 测试注入的关闭动作；为空走原生通道 close{moduleId}。
  final Future<void> Function(String moduleId)? _closeModule;

  /// 已装集合变更计数：装/卸后底栏模块钮即时增减
  /// （同 DS store 口径），不用重启。
  final ValueNotifier<int> installedRevision = ValueNotifier<int>(0);

  /// 最近一次装/卸的模块 id（与 [installedRevision] 同步）：
  /// 卸载时导航据此当场摘掉该模块页签/钮，不等异步重扫
  /// 已装表（用户 2026-12-24 00:32 令「卸载就要连页签
  /// 一起卸载」）。
  final ValueNotifier<({int revision, String moduleId, bool installed})?>
  lastInstalledChange = ValueNotifier(null);

  /// 是否还有已装 vpm 模块：null=还没扫过。最后一个卸掉
  /// 变 false，首页顶部「模块」页签连同一起消失；再装
  /// 任一 vpm 变 true，页签回来。
  final ValueNotifier<bool?> hasInstalledModules = ValueNotifier(null);

  /// 装/卸/内置自动装串行链：卸载与自动装撞上时按先后
  /// 落地，自动装不许在卸载后把模块与页签复活。
  Future<void> _mutationTail = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final run = _mutationTail.then((_) => action());
    _mutationTail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  void _notifyInstalledChange(String moduleId, bool installed) {
    lastInstalledChange.value = (
      revision: installedRevision.value + 1,
      moduleId: moduleId,
      installed: installed,
    );
    installedRevision.value++;
  }

  /// 内置唱KTV 卸载墓碑：用户卸掉后启动扫装/进模块区
  /// 不再自动装回，导航页签不复活；用户手动再装唱KTV
  /// （市场/导入/分享）时清墓碑。
  Future<File> _builtinKtvUninstalledMarker() async =>
      File('${(await _root()).path}/.builtin_ktv_uninstalled');

  Future<Directory> _root() async {
    final root =
        _rootOverride ??
        Directory(
          '${(await getApplicationSupportDirectory()).path}/vpm_modules',
        );
    await root.create(recursive: true);
    return root;
  }

  Future<Directory> moduleDir(String id) async {
    if (!_isDottedId(id)) {
      throw const FormatException('音乐模块 id 不合法');
    }
    return Directory('${(await _root()).path}/$id');
  }

  Future<String> dexPathOf(String id) async =>
      '${(await moduleDir(id)).path}/classes.dex';

  Future<String> dataDirOf(String id) async =>
      '${(await moduleDir(id)).path}/data';

  Future<Map<String, VpmModuleInfo>> installed() async {
    final root = await _root();
    final out = <String, VpmModuleInfo>{};
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final dirId = entity.uri.pathSegments
          .where((segment) => segment.isNotEmpty)
          .last;
      final file = File('${entity.path}/module-info.json');
      // 已删除模块按落盘目录名先扫除：即使 module-info.json
      // 损坏、缺失或 classes.dex 已丢，也不能把 MusicBox
      // 的残留目录留在手机里（用户 2026-12-23 19:35 再令
      // 删除截图里的 MusicBox；MusicK 21:19 令恢复上架保留）。
      var removed = isRemovedMusicModule(dirId, '');
      if (!removed && await file.exists()) {
        try {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map<String, dynamic>) {
            removed = isRemovedMusicModule(
              '${decoded['id'] ?? ''} ${decoded['entry'] ?? ''}',
              '${decoded['name'] ?? ''}',
            );
          }
        } catch (_) {}
      }
      if (removed) {
        await closeModule(dirId);
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
        continue;
      }
      if (!await file.exists()) continue;
      // dex 缺失/损坏的半装目录不算已装，界面重新给
      // 「安装」，内置唱KTV 由 ensureBuiltin 自动重装
      // 自愈（01:23 截图 DexPathList 为空即坏 dex 被当
      // 已装打开）。这里只读头 44 字节查魔数与 file_size
      // 与实际长度一致，不整文件读；内容级损坏由
      // ensureBuiltin 全校验兜底。
      final dexFile = File('${entity.path}/classes.dex');
      if (!await _dexHeaderSane(dexFile)) continue;
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) {
          final info = VpmModuleInfo.fromJson(decoded);
          if (info == null) continue;
          out[info.id] = info;
        }
      } catch (_) {}
    }
    hasInstalledModules.value = out.isNotEmpty;
    return out;
  }

  Future<bool> _dexHeaderSane(File dexFile) async {
    try {
      final length = await dexFile.length();
      if (length < 112) return false;
      final raf = await dexFile.open();
      try {
        final head = await raf.read(44);
        if (head.length < 44) return false;
        if (head[0] != 0x64 ||
            head[1] != 0x65 ||
            head[2] != 0x78 ||
            head[3] != 0x0A ||
            head[7] != 0) {
          return false;
        }
        final fileSize =
            head[32] | (head[33] << 8) | (head[34] << 16) | (head[35] << 24);
        return fileSize == length;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// 模块自带图标落盘路径（底栏模块钮美化用）：清单 icon
  /// 相对路径优先，缺省 assets/module-icon.png；文件不在回空。
  Future<String> iconPathOf(VpmModuleInfo info) async {
    final dir = await moduleDir(info.id);
    for (final rel in [
      if (info.icon.isNotEmpty) info.icon,
      'assets/module-icon.png',
    ]) {
      final file = File('${dir.path}/$rel');
      if (await file.exists()) return file.path;
    }
    return '';
  }

  Future<VpmModuleInfo?> infoOf(String id) async => (await installed())[id];

  /// 内置唱KTV 自动装：已装且版本不低于内置版直接返回
  /// （用户市场装的更新版不降级）；缺失/旧版从内置资产
  /// （补丁包覆盖层优先、包内兜底）装，installBytes 装好
  /// 自动触发在线曲库后台预载。资产不在（旧补丁没带
  /// assets）静默返回 null，下次启动再试，不挡界面。
  /// [assetLoader] 供单测注入字节。
  Future<VpmModuleInfo?>? _builtinKtvInFlight;

  Future<VpmModuleInfo?> ensureBuiltinKtvModule({
    Future<ByteData> Function(String assetPath)? assetLoader,
    Future<List<int>?> Function()? packageFetcher,
  }) {
    // 启动扫装与装好回调会撞上：共飞一份，不并发重复装；
    // 与卸载串行，卸载后不自动装回。
    return _builtinKtvInFlight ??= _serialized(
      () => _ensureBuiltinKtvModule(assetLoader, packageFetcher),
    ).whenComplete(() => _builtinKtvInFlight = null);
  }

  /// dr引擎自动更新：只更新已装旧版，未装不强装（引擎
  /// 不是人人要装的内置件）；资产哈希钉死验过才装，
  /// 装好走 _installBytes 的 autoLoad 加载登记站源。
  /// [assetLoader] 供单测注入字节。
  Future<VpmModuleInfo?> ensureDrEngineUpdate({
    Future<ByteData> Function(String assetPath)? assetLoader,
  }) {
    return _serialized(() async {
      try {
        final current = (await installed())[kDrEngineModuleId];
        if (current == null || current.versionCode >= kDrEngineVersionCode) {
          return current;
        }
        final loader = assetLoader ?? HotAssets.load;
        final data = await loader(kDrEngineAsset);
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        if (sha256.convert(bytes).toString() != kDrEnginePackageSha256) {
          return current;
        }
        final pkg = parseVpmPackage(bytes);
        if (pkg == null ||
            pkg.info.id != kDrEngineModuleId ||
            pkg.info.versionCode < kDrEngineVersionCode) {
          return current;
        }
        return await _installBytes(bytes);
      } catch (_) {
        return null;
      }
    });
  }

  Future<VpmModuleInfo?> _ensureBuiltinKtvModule(
    Future<ByteData> Function(String assetPath)? assetLoader,
    Future<List<int>?> Function()? packageFetcher,
  ) async {
    // 打开模块/启动扫装都先起本机明文代理，模块曲库与
    // 播放接口（dex 已改指 127.0.0.1:1899）才有落点。
    if (_rootOverride == null && Platform.isAndroid) {
      unawaited(KtvCleartextProxy.instance.start());
    }
    try {
      if (await (await _builtinKtvUninstalledMarker()).exists()) {
        return null;
      }
      final current = (await installed())[kKtvModuleId];
      if (current != null && current.versionCode >= kBuiltinKtvVersionCode) {
        // 版本够也要验 dex 本体与落盘哈希：坏 dex（01:23
        // 与 07:18 两次截图 DexPathList 为空、入口类找不
        // 到）不重装就永远打不开。补丁67 只验 dex 字节
        // 结构，字节完好但 dex-opt 旧 oat 对不上/文件可写
        // 被系统拒开时不重装、不清缓存，同错原样还在；
        // 且 67/68 连发手机只下最新 68、68 省略 dex 继承
        // 66 旧宿主，清缓存重试根本没到手机。现行口径：
        // dex 哈希与装机标记一致才算完好；无标记（旧版
        // 装的）拿内置资产 dex 哈希比对，一致就补标记+
        // 清 dex-opt，不一致/损坏就从内置资产重装自愈，
        // data/ 保留。用户市场装的更新版不降级，损坏走
        // 原包 package.vpm 修复。
        final dexFile = File(await dexPathOf(kKtvModuleId));
        final dexBytes = await dexFile.readAsBytes();
        // 入口类不在 dex 里同样算损坏（串包/旧账 entry 对
        // 不上）：结构与哈希都对也落到下面重装，不放行。
        if (isValidModuleDexBytes(dexBytes) &&
            dexContainsEntryClass(dexBytes, current.entry)) {
          final dexHash = sha256.convert(dexBytes).toString();
          final marker = await _dexHashMarker(kKtvModuleId);
          if (marker == dexHash) return current;
          if (marker != null) {
            // 装后 dex 被改/截断：落到下面重装/原包修复。
          } else if (current.versionCode > kBuiltinKtvVersionCode) {
            await _writeDexHashMarker(kKtvModuleId, dexHash);
            await _clearDexOpt(kKtvModuleId);
            return current;
          } else {
            // 无标记同版：与内置 dex 比对，资产读不到时
            // dex 结构完好就先放行并补标记，不挡打开。
            try {
              final loader0 = assetLoader ?? HotAssets.load;
              final data0 = await loader0(kBuiltinKtvAsset);
              final pkg0 = parseVpmPackage(
                data0.buffer.asUint8List(
                  data0.offsetInBytes,
                  data0.lengthInBytes,
                ),
              );
              final builtinDex = pkg0?.files['classes.dex'];
              if (builtinDex != null &&
                  sha256.convert(builtinDex).toString() == dexHash) {
                await _writeDexHashMarker(kKtvModuleId, dexHash);
                await _clearDexOpt(kKtvModuleId);
                return current;
              }
              if (builtinDex == null) {
                await _writeDexHashMarker(kKtvModuleId, dexHash);
                await _clearDexOpt(kKtvModuleId);
                return current;
              }
              // 与内置 dex 不一致：落到下面重装内置版。
            } catch (_) {
              await _writeDexHashMarker(kKtvModuleId, dexHash);
              await _clearDexOpt(kKtvModuleId);
              return current;
            }
          }
        }
        if (current.versionCode > kBuiltinKtvVersionCode) {
          // 更新版损坏先原包修复不降级；原包缺失/修不好
          // 时落到下面装内置版降级修复——此前无路可退，
          // 每次打开都原样报入口类找不到，只能手动卸载
          // 重装（2026-12-24 审计）。能打开优先于版本新。
          if (await _repairModuleDex(kKtvModuleId)) {
            return (await installed())[kKtvModuleId] ?? current;
          }
        }
      }
      // 内置资产优先；读不到/包不对/版本不够（09:16
      // 截图旧版 v2.7 一直没被替换、曲库明文直连被挡）
      // 就走兜底下载同一份内置包，验哈希才装，不再
      // 静默失败把旧版留着。单测注入 assetLoader 时
      // 不真下载，packageFetcher 注入假包。
      List<int>? bytes;
      try {
        final loader = assetLoader ?? HotAssets.load;
        final data = await loader(kBuiltinKtvAsset);
        final candidate = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        final pkg = parseVpmPackage(candidate);
        if (pkg != null &&
            pkg.info.id == kKtvModuleId &&
            pkg.info.versionCode >= kBuiltinKtvVersionCode) {
          bytes = candidate;
        }
      } catch (_) {
        bytes = null;
      }
      if (bytes == null) {
        bytes = packageFetcher != null
            ? await packageFetcher()
            : (assetLoader == null ? await _downloadBuiltinKtvPackage() : null);
        final pkg = bytes == null ? null : parseVpmPackage(bytes);
        if (pkg == null ||
            pkg.info.id != kKtvModuleId ||
            pkg.info.versionCode < kBuiltinKtvVersionCode) {
          return current;
        }
      }
      final info = await _installBytes(bytes!);
      return info.id == kKtvModuleId ? info : null;
    } catch (_) {
      return null;
    }
  }

  /// 兜底下载内置唱KTV 包：三路镜像逐个试，大小封顶、
  /// sha256 与钉死值一致才认，防镜像塞别的包。
  Future<List<int>?> _downloadBuiltinKtvPackage() async {
    for (final url in kBuiltinKtvPackageUrls) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final request = await client
            .getUrl(Uri.parse(url))
            .timeout(const Duration(seconds: 20));
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode != 200) continue;
        final bytes = <int>[];
        await for (final chunk in response.timeout(
          const Duration(seconds: 30),
        )) {
          bytes.addAll(chunk);
          if (bytes.length > 2 * 1024 * 1024) break;
        }
        if (bytes.length > 2 * 1024 * 1024) continue;
        if (sha256.convert(bytes).toString() != kBuiltinKtvPackageSha256) {
          continue;
        }
        return bytes;
      } catch (_) {
        // 单路失败换下一镜像，全失败回 null 下次再试。
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  /// dex 装机哈希标记：装包时写 classes.dex 的 sha256，
  /// 打开/启动时比对，装后被改坏/截断立刻发现重装，
  /// 不再只看版本号与 dex 头。
  Future<String?> _dexHashMarker(String id) async {
    try {
      final file = File('${(await moduleDir(id)).path}/dex.sha256');
      if (!await file.exists()) return null;
      final text = (await file.readAsString()).trim().toLowerCase();
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeDexHashMarker(String id, String hash) async {
    try {
      await File(
        '${(await moduleDir(id)).path}/dex.sha256',
      ).writeAsString(hash, flush: true);
    } catch (_) {}
  }

  /// 清模块 dex-opt 旧 oat 缓存：dex 换过/系统拒开时旧
  /// oat 与现 dex 对不上会让 DexClassLoader 整份拒开
  /// （DexPathList 为空）。已加载模块的 oat 被删不影响
  /// 进程内已 mmap 的类，下次加载重新 dexopt。
  Future<void> _clearDexOpt(String id) async {
    try {
      final optDir = Directory('${await dataDirOf(id)}/dex-opt');
      if (await optDir.exists()) await optDir.delete(recursive: true);
    } catch (_) {}
  }

  /// 打开模块前修复 dex（所有 vpm 通用）：dex 损坏或与
  /// 装机哈希不一致时，从留档原包 package.vpm 重装
  /// （data/ 保留），并清 dex-opt。完好只清一次无标记
  /// 旧装的 dex-opt 并补标记。唱KTV 另走 ensureBuiltin
  /// 与内置资产比对。
  Future<bool> repairModuleDex(String id) =>
      _serialized(() => _repairModuleDex(id));

  /// 回 true=dex 完好或已修复；false=修不好（原包缺失/
  /// 损坏），调用方决定降级内置或明示，不静默放行坏 dex。
  Future<bool> _repairModuleDex(String id) async {
    try {
      final dexFile = File(await dexPathOf(id));
      if (!await dexFile.exists()) {
        // dex 被删但原包还在：从原包恢复，不报未安装了事。
        final archive = File('${(await moduleDir(id)).path}/package.vpm');
        if (!await archive.exists()) return false;
        final bytes = await archive.readAsBytes();
        final pkg = parseVpmPackage(bytes);
        if (pkg == null || pkg.info.id != id) return false;
        await _installBytes(bytes);
        return true;
      }
      final dexBytes = await dexFile.readAsBytes();
      final dexHash = sha256.convert(dexBytes).toString();
      final marker = await _dexHashMarker(id);
      // 入口类不在 dex 里不算完好：落到原包重装。
      final entry = (await installed())[id]?.entry ?? '';
      final entryOk = entry.isEmpty || dexContainsEntryClass(dexBytes, entry);
      if (isValidModuleDexBytes(dexBytes) && entryOk && marker == dexHash) {
        return true;
      }
      if (isValidModuleDexBytes(dexBytes) && entryOk && marker == null) {
        await _writeDexHashMarker(id, dexHash);
        await _clearDexOpt(id);
        return true;
      }
      final archive = File('${(await moduleDir(id)).path}/package.vpm');
      if (!await archive.exists()) return false;
      final bytes = await archive.readAsBytes();
      final pkg = parseVpmPackage(bytes);
      if (pkg == null || pkg.info.id != id) return false;
      await _installBytes(bytes);
      return true;
    } catch (_) {
      // 修复失败不挡打开，宿主内存加载兜底再试。
      return false;
    }
  }

  Future<void>? _ktvDbPreloadInFlight;

  /// 音乐数据库内置自动加载（用户 2026-12-23 20:15 令）：
  /// 唱KTV 已装时 app 启动/模块装好即通知原生宿主后台预载
  /// 曲库（模块自己的 ensureDb 在线 DB 整包下载到
  /// files/song.db，已就绪只探活、本地源选择不覆盖），
  /// 打开模块直接出歌，不再等用户进去手动点下载、更不
  /// 用导入数据库文件。约 110MB 曲库不塞进补丁包。宿主
  /// 未到/通道不通静默，下次启动再试；同批重复触发只跑
  /// 一份（启动扫装与装好回调会撞上）。
  Future<void> preloadKtvMusicDb() {
    // 听书中不预载曲库（121MB 下载，见听书重启三报）；打开
    // 唱KTV时模块自己 ensureDb，下次启动也会再预载。
    if (ListeningSession.instance.active) return Future<void>.value();
    if (_rootOverride != null || !Platform.isAndroid) {
      return Future<void>.value();
    }
    // 与装/卸串行：预载在 closeModule 后、文件替换完成前
    // 把旧 dex 加载进原生缓存，打开新版会命中旧入口实例。
    return _ktvDbPreloadInFlight ??= _serialized(() async {
      try {
        final info = (await installed())[kKtvModuleId];
        if (info == null) return;
        // 模块曲库接口是明文 mysoto、dex 已改指本机代理，
        // 预载前先把代理起好，不然 ensureDb 请求落空。
        await KtvCleartextProxy.instance.start();
        await const MethodChannel(kVpmModuleChannel)
            .invokeMethod<bool>('ktvDbPreload', {
              'moduleId': info.id,
              'dexPath': await dexPathOf(info.id),
              'entry': info.entry,
              'dataDir': await dataDirOf(info.id),
            })
            .timeout(const Duration(seconds: 5));
      } catch (_) {
        // 旧基线宿主还没这个口/通道未通：不挡界面，
        // 打开模块时模块自己 ensureDb 仍会下载。
      } finally {
        _ktvDbPreloadInFlight = null;
      }
    });
  }

  /// 通知原生宿主关掉模块（卸载/覆盖更新前）：宿主未到或
  /// 模块没在跑都静默，不挡装卸。
  Future<void> closeModule(String id, {bool uninstall = false}) async {
    try {
      final hook = _closeModule;
      if (hook != null) {
        await hook(id);
      } else {
        await const MethodChannel(
          kVpmModuleChannel,
        ).invokeMethod<void>('close', {'moduleId': id, 'uninstall': uninstall});
      }
    } catch (_) {}
  }

  /// 装 vpm 包：同 id 覆盖更新（先关旧模块、data/ 数据
  /// 目录保留），classes.dex 落盘后只读（DexClassLoader
  /// 要求 dex 不可写，安卓 14+ 强制）。
  Future<VpmModuleInfo> installBytes(List<int> bytes) =>
      _serialized(() => _installBytes(bytes));

  Future<VpmModuleInfo> _installBytes(List<int> bytes) async {
    final pkg = parseVpmPackage(bytes);
    if (pkg == null) {
      throw const FormatException('不是 vpm 模块包（缺 manifest.json 或 classes.dex）');
    }
    final info = pkg.info;
    if (isRemovedMusicModule(info.id, info.name)) {
      throw const FormatException('MusicBox 已被唱KTV 替换删除，不再安装');
    }
    final previous = (await installed())[info.id];
    await closeModule(info.id);
    final dir = await moduleDir(info.id);
    // staging 原子装：整包先备齐到同级 staging 目录再
    // 整体换名，失败/中途杀进程保留旧版可用。此前先删
    // dex 与 lib 再逐件写，MusicK 13.9MB .so 写一半半装，
    // installed() 当未装、页签消失（MusicK 又不行定根之一）。
    final stamp = '${DateTime.now().microsecondsSinceEpoch}';
    final staging = Directory('${dir.path}.staging-$stamp');
    final trash = Directory('${dir.path}.trash-$stamp');
    try {
      await staging.create(recursive: true);
      await Directory('${staging.path}/data').create(recursive: true);
      final dexFile = File('${staging.path}/classes.dex');
      await dexFile.writeAsBytes(pkg.files['classes.dex']!, flush: true);
      try {
        await Process.run('chmod', ['444', dexFile.path]);
      } catch (_) {}
      for (final e in pkg.files.entries) {
        if (!e.key.startsWith('assets/') && !e.key.startsWith('lib/')) {
          continue;
        }
        final target = File('${staging.path}/${e.key}');
        await target.parent.create(recursive: true);
        await target.writeAsBytes(e.value, flush: true);
        if (e.key.startsWith('lib/')) {
          try {
            await Process.run('chmod', ['755', target.path]);
          } catch (_) {}
        }
      }
      // 原包留档：宿主 env.archive() 给模块自解压原生件
      // 兜底（MusicK extractTo 读包内 lib 条目）。
      await File(
        '${staging.path}/package.vpm',
      ).writeAsBytes(bytes, flush: true);
      for (final name in const ['signer.pub', 'signature.sig']) {
        final content = pkg.files[name];
        if (content != null) {
          await File(
            '${staging.path}/$name',
          ).writeAsBytes(content, flush: true);
        }
      }
      await File(
        '${staging.path}/module-info.json',
      ).writeAsString(jsonEncode(info.toJson()), flush: true);
      // 保留旧 data（曲库/账号/配置）：整目录搬进 staging。
      final oldData = Directory('${dir.path}/data');
      final hadOldData = await oldData.exists();
      if (hadOldData) {
        final stagedData = Directory('${staging.path}/data');
        if (await stagedData.exists()) {
          await stagedData.delete(recursive: true);
        }
        await oldData.rename(stagedData.path);
      }
      // 演员库插件重装认回保留数据：卸载时搬走的 data/
      // 在没有旧 data 时搬回 staging（旧 data 在场说明是
      // 覆盖更新，照旧保留旧 data、保留区不叠加）。
      if (info.id == kActressModuleId && !hadOldData) {
        try {
          final retained = await retainedDataDir(info.id);
          if (await retained.exists()) {
            final stagedData = Directory('${staging.path}/data');
            if (await stagedData.exists()) {
              await stagedData.delete(recursive: true);
            }
            await retained.rename(stagedData.path);
          }
        } catch (_) {}
      }
      // 整体换名：旧目录先挪 trash，staging 上位，失败回滚。
      var movedOld = false;
      try {
        if (await dir.exists()) {
          await dir.rename(trash.path);
          movedOld = true;
        }
        await staging.rename(dir.path);
      } catch (_) {
        if (movedOld && !await dir.exists() && await trash.exists()) {
          await trash.rename(dir.path);
        }
        rethrow;
      }
      if (await trash.exists()) await trash.delete(recursive: true);
    } catch (_) {
      if (await staging.exists()) await staging.delete(recursive: true);
      rethrow;
    }
    await _writeDexHashMarker(
      info.id,
      sha256.convert(pkg.files['classes.dex']!).toString(),
    );
    await _clearDexOpt(info.id);
    if (info.id == kKtvModuleId) {
      try {
        final marker = await _builtinKtvUninstalledMarker();
        if (await marker.exists()) await marker.delete();
      } catch (_) {}
    }
    if (info.id == kActressModuleId) {
      // 手动/自动装好即清卸载墓碑：之后再卸载才重新记账。
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(kActressPluginUninstalledKey);
      } catch (_) {}
    }
    hasInstalledModules.value = true;
    _notifyInstalledChange(info.id, true);
    // MusicK 装好即播种内置墨澜洛雪音源（2026-12-26
    // 用户令内置）：后端随打开模块才起，播种轮询等它，
    // 打开模块页时还会再触发一趟兜底。
    if (info.id == kMusicKModuleId) {
      unawaited(ensureMusicKLxSeed(poll: true));
    }
    // 唱KTV 刚装好就后台预载曲库，不等第一次打开。
    if (info.id == kKtvModuleId) unawaited(preloadKtvMusicDb());
    // lifecycle/引擎/服务模块：装完即加载（attach+engine+
    // registerSource 登记站源，lifecycle 另派发 install/
    // update -> enable -> hostReady），不等打开页面。本地
    // 导入与市场安装同路，不再只有市场装才加载引擎。
    if (info.autoLoad) {
      unawaited(
        vpmLoadModule(
          info,
          event: previous == null ? 'install' : 'update',
          previousVersionCode: previous?.versionCode ?? 0,
        ),
      );
    }
    return info;
  }

  /// 卸载保留的模块数据目录（演员库插件默认保留数据）：
  /// vpm_modules/.retained/<id>/data，重装时搬回 data/，
  /// 插件私有数据（补全覆盖层/缓存）不随卸载丢失；壳级
  /// 数据库/挂载/收藏/历史本就不在模块目录里，卸载默认
  /// 一字不动（删全部数据走宿主桥显式选项）。
  Future<Directory> retainedDataDir(String id) async =>
      Directory('${(await _root()).path}/.retained/$id/data');

  Future<bool> hasRetainedData(String id) async =>
      (await retainedDataDir(id)).exists();

  /// 删保留数据里的缓存子目录（cache/tmp/dex-opt），
  /// 其余保留数据不动。回删掉的目录数。
  Future<int> clearRetainedCache(String id) async {
    var removed = 0;
    final data = await retainedDataDir(id);
    for (final name in const ['cache', 'tmp', 'dex-opt']) {
      final dir = Directory('${data.path}/$name');
      try {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
          removed++;
        }
      } catch (_) {}
    }
    // 已装状态下删缓存同口径清模块 data 里的缓存子目录。
    final live = Directory('${await dataDirOf(id)}/cache');
    try {
      if (await live.exists()) {
        await live.delete(recursive: true);
        removed++;
      }
    } catch (_) {}
    return removed;
  }

  /// 删保留的模块数据（删全部数据选项用）。
  Future<void> deleteRetainedData(String id) async {
    final dir = Directory('${(await _root()).path}/.retained/$id');
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 卸载模块。演员库插件默认保留数据（[keepData] 缺省
  /// 对演员库为 true、其余模块 false 照旧整目录删）：
  /// data/ 先搬进保留区再删模块目录，页签照常摘除，
  /// 重装认回。用户主动卸载演员库插件记墓碑，存量自动
  /// 安装不再装回；手动再装清墓碑（见 _installBytes）。
  Future<void> uninstall(String id, {bool? keepData}) =>
      _serialized(() => _uninstall(id, keepData: keepData));

  Future<void> _uninstall(String id, {bool? keepData}) async {
    await closeModule(id, uninstall: true);
    if (id == kActressModuleId) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(kActressPluginUninstalledKey, true);
      } catch (_) {}
    }
    final keep = keepData ?? id == kActressModuleId;
    if (keep) {
      try {
        final data = Directory(await dataDirOf(id));
        if (await data.exists()) {
          final retained = await retainedDataDir(id);
          await retained.parent.create(recursive: true);
          if (await retained.exists()) {
            await retained.delete(recursive: true);
          }
          await data.rename(retained.path);
        }
      } catch (_) {
        // 保留搬移失败不挡卸载摘页签；数据库等壳级数据
        // 不在模块目录里，不受影响。
      }
    }
    if (id == kKtvModuleId) {
      // 先记墓碑再删目录：卸载触发的导航重扫会调
      // ensureBuiltinKtvModule，墓碑在就不自动装回，
      // 页签连同模块一起消失、不复活。
      try {
        await (await _builtinKtvUninstalledMarker()).writeAsString(
          'uninstalled',
          flush: true,
        );
      } catch (_) {}
    }
    final dir = await moduleDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    // 重扫确认还剩不剩模块：最后一个卸掉 presence 变
    // false，顶部「模块」页签当场摘掉；还有别的模块
    // 页签保留、只摘被卸模块的切换钮与底栏钮。
    await installed();
    _notifyInstalledChange(id, false);
  }
}
