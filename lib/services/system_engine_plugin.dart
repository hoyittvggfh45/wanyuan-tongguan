// 系统引擎仓（用户 2026-12-24 09:24 令「有的是系统
// 引擎安装了就要适配支持」「系统是系统的」）：MuseTV
// 市场的 mpv/qjs/jar/magnet/ffmpeg/catlib 此前被当
// 「已内置同类引擎」整类不列，装不了也无从支持。现
// 列进市场「系统引擎」分类，装进 ds_engines/id/
// 并登记能力，壳按能力消费：
// - catlib：cat 源库文件落盘，catLibDir 供 JS 源
//   assets://js/lib/ 导入解析；
// - jar：dex 载体落盘登记，jar 爬虫源走既有 JarBridge；
// - magnet：so 落盘登记，磁力边下边播走既有磁力引擎；
// - mpv/qjs/ffmpeg：apk 组件形态，落盘后调系统安装器，
//   能力登记为播放内核/JS 爬虫引擎/软解兜底。
// 引擎不占内容底栏、不进音乐模块区。

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 系统引擎诚实口径（2026-12-24 审计：六件此前只登记
/// 不消费却报「已登记生效」）：catlib 真消费（JS 运行时
/// assets:// 解析，见 catlib_runtime.dart）；其余五件壳
/// 已内置同类引擎（media_kit libmpv / huoyi_quickjs /
/// JarBridge / libhmagnet / media3），此包落盘登记但不
/// 替换内置引擎，文案明示不假报生效。
const Map<String, String> kSystemEngineHonestNote = {
  'mpv': '壳已内置同类播放内核（media_kit libmpv），此包应用内解压登记，不替换内置内核',
  'qjs': '壳已内置同类 JS 引擎（QuickJS 桥），此包应用内解压登记，不替换内置引擎',
  'jar': '壳已内置 JAR 爬虫引擎（JarBridge 按站 jar 加载），此包 dex/so 登记备用',
  'magnet': '壳已内置磁力边下边播引擎，此包 so 登记备用（缺 libc++_shared 亦无法直载）',
  'ffmpeg': '壳播放器为 media3 原版无 ffmpeg 软解扩展，此包登记不生效，软解走系统解码器',
  'catlib': 'cat 源库已接入 JS 运行时：assets://js/lib 导入与 cheerio/crypto-js 解析走此库',
};

/// 引擎 apk 系统包名（ffmpeg installMode=apk 走系统
/// 安装器，卸载走系统；mpv/qjs installMode=import 应用
/// 内解压不调系统安装器、不留无图标 Stub 应用）。
const Map<String, String> kSystemEngineApkPkg = {
  'mpv': 'com.dsplayer.plugin.mpv',
  'qjs': 'com.dsplayer.plugin.qjs',
  'ffmpeg': 'com.dsplayer.plugin.ffmpeg',
};

/// 系统引擎能力名（装后壳按此认消费端）。
const Map<String, String> kSystemEngineCapabilities = {
  'mpv': '播放内核',
  'qjs': 'JS爬虫引擎',
  'jar': 'JAR爬虫引擎',
  'magnet': '磁力边下边播',
  'ffmpeg': '软解兜底',
  'catlib': 'cat源库',
};

class SystemEngineInfo {
  const SystemEngineInfo({
    required this.id,
    required this.version,
    required this.capability,
    required this.dirPath,
    this.installMode = '',
    this.pkg = '',
  });

  final String id;
  final String version;
  final String capability;
  final String dirPath;

  /// import=应用内解压 / apk=系统安装器 / 空=zip 落盘。
  final String installMode;
  final String pkg;

  String get honestNote => kSystemEngineHonestNote[id] ?? '';

  Map<String, dynamic> toJson() => {
    'id': id,
    'version': version,
    'capability': capability,
    'installMode': installMode,
    'pkg': pkg,
  };

  static SystemEngineInfo? fromJson(Map<String, dynamic> json, String dirPath) {
    final id = '${json['id'] ?? ''}'.trim();
    if (id.isEmpty) return null;
    return SystemEngineInfo(
      id: id,
      version: '${json['version'] ?? ''}'.trim(),
      capability: '${json['capability'] ?? ''}'.trim(),
      dirPath: dirPath,
      installMode: '${json['installMode'] ?? ''}'.trim(),
      pkg: '${json['pkg'] ?? ''}'.trim(),
    );
  }
}

class SystemEngineStore {
  SystemEngineStore({Directory? rootOverride}) : _rootOverride = rootOverride;

  static final SystemEngineStore instance = SystemEngineStore();
  final Directory? _rootOverride;

  final ValueNotifier<int> installedRevision = ValueNotifier<int>(0);

  Future<Directory> _base() async {
    final base = _rootOverride ?? await getApplicationSupportDirectory();
    await base.create(recursive: true);
    return base;
  }

  Future<Directory> _engineDir(String id) async =>
      Directory('${(await _base()).path}/ds_engines/$id');

  /// 已装系统引擎：id → 信息（认 engine-info.json 标记）。
  Future<Map<String, SystemEngineInfo>> installed() async {
    final root = Directory('${(await _base()).path}/ds_engines');
    final out = <String, SystemEngineInfo>{};
    if (!await root.exists()) return out;
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final marker = File('${entity.path}/engine-info.json');
      if (!await marker.exists()) continue;
      try {
        final decoded = jsonDecode(await marker.readAsString());
        if (decoded is Map<String, dynamic>) {
          final info = SystemEngineInfo.fromJson(decoded, entity.path);
          if (info != null) out[info.id] = info;
        }
      } catch (_) {}
    }
    return out;
  }

  Future<bool> hasCapability(String capability) async =>
      (await installed()).values.any((e) => e.capability == capability);

  /// cat 源库目录（catlib 装后）：cat 生态源
  /// import 'assets://js/lib/<file>' 的落盘对应目录，
  /// 没装回 null。
  Future<String?> catLibDir() async {
    final info = (await installed())['catlib'];
    if (info == null) return null;
    final dir = Directory('${info.dirPath}/catLib');
    return await dir.exists() ? dir.path : info.dirPath;
  }

  /// 装引擎包：zip 整包解压落盘（catlib/jar/magnet），
  /// apk 原样落盘 engine.apk（mpv/qjs/ffmpeg，系统
  /// 安装器由市场路随后调起）。路径越界拒装。
  Future<SystemEngineInfo> installBytes({
    required String id,
    required String version,
    required List<int> bytes,
    required bool isApk,
  }) async {
    if (!kSystemEngineCapabilities.containsKey(id)) {
      throw FormatException('「$id」不是系统引擎，已拒装');
    }
    final dir = await _engineDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    var installMode = '';
    if (isApk) {
      // apk 也是 zip：先读 assets/plugin.json installMode。
      // import 形态（mpv/qjs）应用内解压 lib/assets 登记，
      // 不调系统安装器；apk 形态（ffmpeg）原样落盘由市场
      // 路调系统安装器，卸载走系统。
      installMode = 'apk';
      try {
        final archive = ZipDecoder().decodeBytes(bytes);
        for (final file in archive.files) {
          if (file.isFile && file.name == 'assets/plugin.json') {
            final decoded = jsonDecode(utf8.decode(file.content as List<int>));
            if (decoded is Map) {
              installMode = '${decoded['installMode'] ?? 'apk'}'.trim();
            }
          }
        }
        if (installMode == 'import') {
          for (final file in archive.files) {
            if (!file.isFile) continue;
            final rel = file.name.replaceAll('\\', '/');
            if (!rel.startsWith('lib/arm64-v8a/') &&
                !rel.startsWith('assets/')) {
              continue;
            }
            final out = File('${dir.path}/$rel');
            await out.parent.create(recursive: true);
            await out.writeAsBytes(file.content as List<int>, flush: true);
          }
        }
      } catch (_) {
        installMode = 'apk';
      }
      if (installMode != 'import') {
        await File('${dir.path}/engine.apk').writeAsBytes(bytes, flush: true);
      }
    } else {
      final Archive archive;
      try {
        archive = ZipDecoder().decodeBytes(bytes, verify: true);
      } catch (_) {
        throw const FormatException('系统引擎包打不开，文件可能没下全');
      }
      for (final file in archive.files) {
        if (!file.isFile) continue;
        final rel = file.name.replaceAll('\\', '/');
        if (rel.startsWith('/') || rel.split('/').contains('..')) {
          throw const FormatException('系统引擎包里有越界路径，已拒装');
        }
        final out = File('${dir.path}/$rel');
        await out.parent.create(recursive: true);
        await out.writeAsBytes(file.content as List<int>, flush: true);
      }
    }
    final info = SystemEngineInfo(
      id: id,
      version: version,
      capability: kSystemEngineCapabilities[id]!,
      dirPath: dir.path,
      installMode: installMode,
      pkg: kSystemEngineApkPkg[id] ?? '',
    );
    await File(
      '${dir.path}/engine-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
    installedRevision.value++;
    return info;
  }

  /// catlib 已装脚本表（文件名→源码），JS 运行时注入用；
  /// 没装回空表。
  Future<Map<String, String>> catLibScripts() async {
    final dirPath = await catLibDir();
    if (dirPath == null) return const {};
    final dir = Directory(dirPath);
    if (!await dir.exists()) return const {};
    final out = <String, String>{};
    await for (final entity in dir.list()) {
      if (entity is File && entity.path.endsWith('.js')) {
        try {
          out[entity.path.split('/').last] = await entity.readAsString();
        } catch (_) {}
      }
    }
    return out;
  }

  Future<void> uninstall(String id) async {
    final dir = await _engineDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    installedRevision.value++;
  }
}
