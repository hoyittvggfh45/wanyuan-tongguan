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
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// 本壳支持的 vpm 模块 sdk 上限：清单 sdk 高于它拒装，
/// 不装完打不开假活。
const int kVpmHostSdk = 11;

/// 原生宿主通道：ping / back{viewId} / close{moduleId}，
/// native->Dart play{url,title}（MV 进壳播放器）。
const String kVpmModuleChannel = 'fqapp/vpm_module';

/// 模块页 PlatformView 类型，creationParams
/// {moduleId, dexPath, entry, route, dataDir}。
const String kVpmModuleViewType = 'fqapp/vpm_module_page';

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
/// engine,native,ui），含 ui 才算可打开的音乐模块。
bool _kindHasUi(Object? raw) => '${raw ?? ''}'
    .split(',')
    .map((e) => e.trim().toLowerCase())
    .contains('ui');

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
  if (!_kindHasUi(manifest['kind'])) {
    throw const FormatException('音乐模块清单 kind 不含 ui，已拒装');
  }
  // 路径越界先查全包：任一文件越界整包拒。
  final files = <String, List<int>>{};
  for (final file in opened.archive.files) {
    if (!file.isFile) continue;
    final rel = _safeRelPath(file.name);
    if (rel == null) {
      throw const FormatException('音乐模块包里有越界路径，已拒装');
    }
    if (rel == 'manifest.json') continue;
    files[rel] = file.content as List<int>;
  }
  final id = '${manifest['id'] ?? ''}'.trim();
  if (!_isDottedId(id)) {
    throw const FormatException('音乐模块清单 id 不合法，已拒装');
  }
  final entry = '${manifest['entry'] ?? ''}'.trim();
  if (!_isDottedId(entry)) {
    throw const FormatException('音乐模块清单没声明入口类 entry，已拒装');
  }
  final version = '${manifest['version'] ?? ''}'.trim();
  if (version.isEmpty) {
    throw const FormatException('音乐模块清单没声明版本，已拒装');
  }
  final sdkRaw = manifest['sdk'];
  final sdk = sdkRaw is num ? sdkRaw.toInt() : int.tryParse('$sdkRaw') ?? 0;
  if (sdk <= 0) {
    throw const FormatException('音乐模块清单没声明 sdk，已拒装');
  }
  if (sdk > kVpmHostSdk) {
    throw FormatException('音乐模块需要更新的壳（模块 sdk $sdk，本壳支持到 $kVpmHostSdk），升级后再装');
  }
  final dex = files['classes.dex'];
  if (dex == null) {
    throw const FormatException('音乐模块包里缺 classes.dex，已拒装');
  }
  // dex 魔数：'dex\n' + 三位版本号 + '\0'，头长 112 字节。
  if (dex.length < 112 ||
      dex[0] != 0x64 ||
      dex[1] != 0x65 ||
      dex[2] != 0x78 ||
      dex[3] != 0x0A ||
      dex[7] != 0) {
    throw const FormatException('音乐模块 classes.dex 不是合法 dex，已拒装');
  }
  // files 逐文件 sha256 核对：清单声明的每个文件必须在包内
  // 且哈希对上；包内载荷（manifest/签名件除外）也必须被
  // 清单覆盖，不许夹带未校验文件。
  final declared = manifest['files'];
  if (declared is! Map || declared.isEmpty) {
    throw const FormatException('音乐模块清单缺 files 校验表，已拒装');
  }
  final declaredHashes = <String, String>{};
  for (final e in declared.entries) {
    final rel = _safeRelPath('${e.key}');
    if (rel == null) {
      throw const FormatException('音乐模块清单 files 里有越界路径，已拒装');
    }
    declaredHashes[rel] = '${e.value}'.trim().toLowerCase();
  }
  if (!declaredHashes.containsKey('classes.dex')) {
    throw const FormatException('音乐模块清单 files 没覆盖 classes.dex，已拒装');
  }
  for (final e in declaredHashes.entries) {
    final content = files[e.key];
    if (content == null) {
      throw FormatException('音乐模块包里缺清单声明的文件 ${e.key}，已拒装');
    }
    if (sha256.convert(content).toString() != e.value) {
      throw FormatException('音乐模块文件 ${e.key} 校验没通过，已拒装');
    }
  }
  for (final rel in files.keys) {
    if (rel == 'signer.pub' || rel == 'signature.sig') continue;
    if (!declaredHashes.containsKey(rel)) {
      throw FormatException('音乐模块包里有清单未覆盖的文件 $rel，已拒装');
    }
  }
  final icon = '${manifest['icon'] ?? ''}'.trim();
  if (icon.isNotEmpty && !files.containsKey(icon)) {
    throw const FormatException('音乐模块包里缺清单声明的图标，已拒装');
  }
  // 原生后端（lib/<abi>/*.so，如 MusicK libmusick.so）：
  // 只收 arm64-v8a ELF，本机单架构，错架构装了也拉不起来。
  for (final e in files.entries) {
    if (!e.key.startsWith('lib/')) continue;
    final parts = e.key.split('/');
    if (parts.length != 3 || parts[1] != 'arm64-v8a' ||
        !parts[2].endsWith('.so')) {
      throw FormatException('音乐模块原生库路径不支持 ${e.key}，已拒装');
    }
    final so = e.value;
    final machine = so.length >= 20 ? so[18] | (so[19] << 8) : 0;
    if (so.length < 20 ||
        so[0] != 0x7F ||
        so[1] != 0x45 ||
        so[2] != 0x4C ||
        so[3] != 0x46 ||
        machine != 183) {
      throw FormatException('音乐模块原生库 ${e.key} 不是 arm64 ELF，已拒装');
    }
  }
  final info = VpmModuleInfo.fromJson(manifest);
  if (info == null) {
    throw const FormatException('音乐模块清单不完整，已拒装');
  }
  return VpmPackage(info, files);
}

/// 原生宿主是否已到本版（ping 通道）：宿主未到（旧整包
/// 热补丁先行）时模块页显中文错误+重试，不假活。
Future<bool> vpmHostAvailable() async {
  if (!Platform.isAndroid) return false;
  try {
    final result = await const MethodChannel(
      kVpmModuleChannel,
    ).invokeMethod<dynamic>('ping').timeout(const Duration(seconds: 3));
    return result != false;
  } catch (_) {
    return false;
  }
}

/// MusicBox/MusicK 已被唱KTV 替换删除（用户 2026-12-23
/// 18:29 令用唱KTV 替换音乐模块、19:29 报导航栏两个音乐
/// 模块没有删除）：市场条目已撤，但已装存量此前不自动删、
/// 底栏钮还在。照聚多星墓碑口径：已装扫到即关模块删落盘
/// 不进已装表（底栏钮/市场已装卡随之消失），再装一律拒。
bool isRemovedMusicModule(String id, String name) {
  final text = '$id $name'.toLowerCase();
  return text.contains('musicbox') || text.contains('musick');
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
  return 'https${url.substring(4)}';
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
      // 损坏、缺失或 classes.dex 已丢，也不能把 MusicBox/
      // MusicK 的残留目录留在手机里（用户 2026-12-23
      // 19:35 再令删除截图里的 MusicBox）。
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
      // dex 缺失的半装目录不算已装，界面重新给「安装」。
      if (!await File('${entity.path}/classes.dex').exists()) continue;
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) {
          final info = VpmModuleInfo.fromJson(decoded);
          if (info == null) continue;
          out[info.id] = info;
        }
      } catch (_) {}
    }
    return out;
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

  /// 通知原生宿主关掉模块（卸载/覆盖更新前）：宿主未到或
  /// 模块没在跑都静默，不挡装卸。
  Future<void> closeModule(String id) async {
    try {
      final hook = _closeModule;
      if (hook != null) {
        await hook(id);
      } else {
        await const MethodChannel(
          kVpmModuleChannel,
        ).invokeMethod<void>('close', {'moduleId': id});
      }
    } catch (_) {}
  }

  /// 装 vpm 包：同 id 覆盖更新（先关旧模块、data/ 数据
  /// 目录保留），classes.dex 落盘后只读（DexClassLoader
  /// 要求 dex 不可写，安卓 14+ 强制）。
  Future<VpmModuleInfo> installBytes(List<int> bytes) async {
    final pkg = parseVpmPackage(bytes);
    if (pkg == null) {
      throw const FormatException('不是音乐模块包（缺 manifest.json kind 含 ui）');
    }
    final info = pkg.info;
    if (isRemovedMusicModule(info.id, info.name)) {
      throw const FormatException('MusicBox/MusicK 已被唱KTV 替换删除，不再安装');
    }
    await closeModule(info.id);
    final dir = await moduleDir(info.id);
    await dir.create(recursive: true);
    await Directory('${dir.path}/data').create(recursive: true);
    // dex 先写临时文件再改名替换：旧 dex 是只读 444，
    // 直接覆盖写会被拒，改名替换只看目录权限。
    final dexTmp = File('${dir.path}/classes.dex.tmp');
    await dexTmp.writeAsBytes(pkg.files['classes.dex']!, flush: true);
    final dexFile = File('${dir.path}/classes.dex');
    if (await dexFile.exists()) await dexFile.delete();
    await dexTmp.rename(dexFile.path);
    try {
      await Process.run('chmod', ['444', dexFile.path]);
    } catch (_) {
      // chmod 不可用时原生宿主加载前再收只读。
    }
    // assets 整目录换新：旧版残留资源不留。
    final assetsDir = Directory('${dir.path}/assets');
    if (await assetsDir.exists()) await assetsDir.delete(recursive: true);
    for (final e in pkg.files.entries) {
      if (!e.key.startsWith('assets/')) continue;
      final target = File('${dir.path}/${e.key}');
      await target.parent.create(recursive: true);
      await target.writeAsBytes(e.value, flush: true);
    }
    // 原生后端整目录换新并给可执行位：宿主 env
    // nativeDirectory() 指向 lib/arm64-v8a，模块直接拉起
    // 后端进程（如 MusicK libmusick.so 端口 2591）。
    final libDir = Directory('${dir.path}/lib');
    if (await libDir.exists()) await libDir.delete(recursive: true);
    for (final e in pkg.files.entries) {
      if (!e.key.startsWith('lib/')) continue;
      final target = File('${dir.path}/${e.key}');
      await target.parent.create(recursive: true);
      await target.writeAsBytes(e.value, flush: true);
      try {
        await Process.run('chmod', ['755', target.path]);
      } catch (_) {}
    }
    // 原包留档：宿主 env.archive() 给模块自解压原生件
    // 兜底（MusicK extractTo 读包内 lib 条目）。
    final archiveTmp = File('${dir.path}/package.vpm.tmp');
    await archiveTmp.writeAsBytes(bytes, flush: true);
    final archiveFile = File('${dir.path}/package.vpm');
    if (await archiveFile.exists()) await archiveFile.delete();
    await archiveTmp.rename(archiveFile.path);
    // 签名件原样留档，原生宿主需要时可验。
    for (final name in const ['signer.pub', 'signature.sig']) {
      final content = pkg.files[name];
      if (content != null) {
        await File('${dir.path}/$name').writeAsBytes(content, flush: true);
      }
    }
    await File(
      '${dir.path}/module-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
    installedRevision.value++;
    return info;
  }

  Future<void> uninstall(String id) async {
    await closeModule(id);
    final dir = await moduleDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    installedRevision.value++;
  }
}
