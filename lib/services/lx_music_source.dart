import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 洛雪（LX）音源脚本适配（2026-12-23 用户上传 ikun 音源 js 令适配）。
///
/// LX 音源是给音乐模块解析播放地址用的自定义源脚本（kg/kw/tx/wy
/// 四源 musicUrl），不是 TVBox JS 蜘蛛站。此前本地导入把 .js 一律
/// 当 JS 蜘蛛登记，LX 脚本会被误登记成打不开的坏站。现按内容识别
/// 后落盘到 lx_music_sources/ 并登记索引，导入汇总明示洛雪音源；
/// 脚本本体不进站源登记表、不进点播区。
class LxMusicSourceInfo {
  const LxMusicSourceInfo({
    required this.name,
    required this.version,
    required this.author,
    required this.description,
    required this.qualities,
    required this.fileName,
    this.path = '',
  });

  final String name;
  final String version;
  final String author;
  final String description;

  /// 源 id（kg/kw/tx/wy 等）→ 支持音质列表（脚本 MUSIC_QUALITY 声明）。
  final Map<String, List<String>> qualities;
  final String fileName;
  final String path;

  List<String> get sources => qualities.keys.toList();

  Map<String, dynamic> toJson() => {
    'name': name,
    'version': version,
    'author': author,
    'description': description,
    'qualities': qualities,
    'fileName': fileName,
    'path': path,
  };

  static LxMusicSourceInfo fromJson(Map<String, dynamic> json) {
    final rawQualities = json['qualities'];
    return LxMusicSourceInfo(
      name: '${json['name'] ?? ''}',
      version: '${json['version'] ?? ''}',
      author: '${json['author'] ?? ''}',
      description: '${json['description'] ?? ''}',
      qualities: {
        if (rawQualities is Map)
          for (final entry in rawQualities.entries)
            '${entry.key}': [
              if (entry.value is List)
                for (final q in entry.value as List) '$q',
            ],
      },
      fileName: '${json['fileName'] ?? ''}',
      path: '${json['path'] ?? ''}',
    );
  }
}

/// 内容识别：LX 音源脚本的铁证组合——头部 @name 注释 + MUSIC_QUALITY
/// 声明，或 globalThis.lx / EVENT_NAMES 契约引用。普通 JS 蜘蛛
/// （homeContent 等）不命中。
bool looksLikeLxMusicSource(String text) {
  final head = text.length > 8192 ? text.substring(0, 8192) : text;
  final hasQuality = text.contains('MUSIC_QUALITY');
  final hasHeader = head.contains('@name');
  final hasContract =
      text.contains('globalThis.lx') ||
      text.contains('EVENT_NAMES') ||
      text.contains('lx.on(') ||
      text.contains('lx.send(');
  if (hasQuality && (hasHeader || hasContract)) return true;
  return hasContract && head.contains('音源');
}

/// 解析头部注释与 MUSIC_QUALITY；认不出名字时回落文件名。
LxMusicSourceInfo parseLxMusicSource(String text, {String fileName = ''}) {
  String field(String key) {
    final match = RegExp(
      '@$key\\s+([^\\r\\n*]+)',
    ).firstMatch(text.length > 4096 ? text.substring(0, 4096) : text);
    return match?.group(1)?.trim() ?? '';
  }

  final qualities = <String, List<String>>{};
  final qualityMatch = RegExp(
    r'MUSIC_QUALITY\s*=\s*(\{[^;]*\})',
  ).firstMatch(text);
  if (qualityMatch != null) {
    try {
      final decoded = jsonDecode(qualityMatch.group(1)!);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          qualities['${entry.key}'] = [
            if (entry.value is List)
              for (final q in entry.value as List) '$q',
          ];
        }
      }
    } catch (_) {}
  }
  final name = field('name');
  return LxMusicSourceInfo(
    name: name.isNotEmpty ? name : fileName,
    version: field('version'),
    author: field('author'),
    description: field('description'),
    qualities: qualities,
    fileName: fileName,
  );
}

/// LX 音源落盘仓：脚本原样存 lx_music_sources/<安全名>.js，
/// index.json 登记元数据；同名覆盖（新版脚本替换旧版）。
class LxMusicSourceStore {
  LxMusicSourceStore({Directory? rootOverride}) : _rootOverride = rootOverride;

  static final LxMusicSourceStore instance = LxMusicSourceStore();

  final Directory? _rootOverride;

  Future<Directory> _root() async {
    final dir =
        _rootOverride ??
        Directory(
          '${(await getApplicationSupportDirectory()).path}/lx_music_sources',
        );
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  String _safeFileName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_');
    return cleaned.isEmpty ? 'lx_source' : cleaned;
  }

  Future<List<LxMusicSourceInfo>> installed() async {
    final root = await _root();
    final indexFile = File('${root.path}/index.json');
    if (!await indexFile.exists()) return const [];
    try {
      final decoded = jsonDecode(await indexFile.readAsString());
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map<String, dynamic>)
            LxMusicSourceInfo.fromJson(item),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<LxMusicSourceInfo> install(String text, {String fileName = ''}) async {
    if (!looksLikeLxMusicSource(text)) {
      throw StateError('不是洛雪音源脚本（缺 @name/MUSIC_QUALITY 或 lx 契约）');
    }
    final parsed = parseLxMusicSource(text, fileName: fileName);
    final root = await _root();
    final file = File('${root.path}/${_safeFileName(parsed.name)}.js');
    await file.writeAsString(text);
    final info = LxMusicSourceInfo(
      name: parsed.name,
      version: parsed.version,
      author: parsed.author,
      description: parsed.description,
      qualities: parsed.qualities,
      fileName: parsed.fileName,
      path: file.path,
    );
    final existing = await installed();
    final next = [
      for (final item in existing)
        if (item.name != info.name) item,
      info,
    ];
    await File(
      '${root.path}/index.json',
    ).writeAsString(jsonEncode([for (final item in next) item.toJson()]));
    return info;
  }
}
