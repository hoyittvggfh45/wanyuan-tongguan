import 'dart:io';

/// 本地目录源扫描（2026-12-19 用户令源检测融合）：扫手机目录
/// （默认 MYTV）里的 py/json/js/php/html/m3u/txt 源文件，
/// 支持检测后删除失败文件。只删扫描根目录内的源文件本身，
/// 路径穿越/目录/非源扩展名一律不删。
class LocalSourceFile {
  const LocalSourceFile({
    required this.path,
    required this.name,
    required this.ext,
    required this.size,
  });
  final String path;
  final String name;
  final String ext;
  final int size;
  String get id => 'local:$path';
}

const localSourceExts = {
  '.py', '.json', '.js', '.php', '.html', '.m3u', '.txt',
  // 数据库（2026-12-19 用户令检测支持 db/sql 含导入的）。
  '.db', '.sql', '.db.gz', '.sql.gz', '.exe',
};

String normalizeLocalPath(String path) {
  final parts = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (parts.isEmpty) return '';
      parts.removeLast();
      continue;
    }
    parts.add(part);
  }
  return '/${parts.join('/')}';
}

bool isDeletableLocalSource(String path, List<String> roots) {
  final normalized = normalizeLocalPath(path.trim());
  if (normalized.isEmpty) return false;
  final lower = normalized.toLowerCase();
  if (!localSourceExts.any(lower.endsWith)) return false;
  for (final root in roots) {
    final r = normalizeLocalPath(root.trim());
    if (r.isNotEmpty && normalized.startsWith('$r/')) return true;
  }
  return false;
}

/// 尾巴规则：文件名尾部噪音（-终极完美/_v2/副本等）剥掉得站名。
String stripTailRules(String name, List<String> rules) {
  var result = name;
  for (final rule in rules) {
    final r = rule.trim();
    if (r.isEmpty) continue;
    if (result.endsWith(r))
      result = result.substring(0, result.length - r.length);
  }
  return result.replaceAll(RegExp(r'[-_ ]+$'), '').trim();
}

Future<List<LocalSourceFile>> scanLocalSources(
  List<String> roots, {
  int cap = 3000,
}) async {
  final out = <LocalSourceFile>[];
  for (final root in roots) {
    final dir = Directory(root);
    if (!await dir.exists()) continue;
    try {
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final lower = entity.path.toLowerCase();
        final ext =
            (localSourceExts.toList()
                  ..sort((a, b) => b.length.compareTo(a.length)))
                .firstWhere(lower.endsWith, orElse: () => '');
        if (ext.isEmpty) continue;
        final name = entity.uri.pathSegments.last;
        int size = 0;
        try {
          size = await entity.length();
        } catch (_) {}
        out.add(
          LocalSourceFile(
            path: entity.path,
            name: name.substring(0, name.length - ext.length),
            ext: ext,
            size: size,
          ),
        );
        if (out.length >= cap) return out;
      }
    } catch (_) {}
  }
  out.sort((a, b) => a.name.compareTo(b.name));
  return out;
}

Future<bool> deleteLocalSource(String path, List<String> roots) async {
  if (!isDeletableLocalSource(path, roots)) return false;
  try {
    final file = File(normalizeLocalPath(path));
    if (await file.exists()) await file.delete();
    return !await file.exists();
  } catch (_) {
    return false;
  }
}
