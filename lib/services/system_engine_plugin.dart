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
  });

  final String id;
  final String version;
  final String capability;
  final String dirPath;

  Map<String, dynamic> toJson() => {
    'id': id,
    'version': version,
    'capability': capability,
  };

  static SystemEngineInfo? fromJson(Map<String, dynamic> json, String dirPath) {
    final id = '${json['id'] ?? ''}'.trim();
    if (id.isEmpty) return null;
    return SystemEngineInfo(
      id: id,
      version: '${json['version'] ?? ''}'.trim(),
      capability: '${json['capability'] ?? ''}'.trim(),
      dirPath: dirPath,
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
    if (isApk) {
      await File('${dir.path}/engine.apk').writeAsBytes(bytes, flush: true);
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
    );
    await File(
      '${dir.path}/engine-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
    installedRevision.value++;
    return info;
  }

  Future<void> uninstall(String id) async {
    final dir = await _engineDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    installedRevision.value++;
  }
}
