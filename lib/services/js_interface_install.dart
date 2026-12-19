import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'js_catvod_runtime.dart';
import 'js_spider_package.dart';
import 'source_registry.dart';

/// 取一个接口文件（可注入，单测不联网）。
typedef JsInterfaceFetcher = Future<Uint8List?> Function(String url);

const _interfaceUserAgent =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120.0 Mobile Safari/537.36';

/// 默认取文件：http GET，非 200 或空包都当失败（返回 null 由调用方报中文错）。
Future<Uint8List?> httpJsInterfaceFetcher(String url) async {
  try {
    final response = await http
        .get(Uri.parse(url), headers: const {'User-Agent': _interfaceUserAgent})
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
      return null;
    }
    return response.bodyBytes;
  } catch (_) {
    return null;
  }
}

/// 一个 js 接口安装完之后的结果。
class JsInterfaceInstallResult {
  const JsInterfaceInstallResult({
    required this.entries,
    required this.summary,
    this.warnings = const [],
  });

  final List<SourceEntry> entries;

  /// 一行给人看的结论（形态、站数、校验结果）。
  final String summary;

  final List<String> warnings;

  bool get ok => entries.isNotEmpty;
}

/// 按「接口地址」装一个 CatVod / 猫影视 js 接口。
///
/// 支持用户实际会贴的四种：
/// - `…/index.js.md5`（彩豆猫源那种）→ 取同名 `.js` 并校验 md5；
/// - `…/index.js` → 直接取，同目录 `.md5` 有就一并校验；
/// - 目录或裸域名 → 补 `index.js` + `index.js.md5`；
/// - `…/xxx.zip` → 从包里取 `index.js`（同包 `.md5` 有就校验）。
///
/// 一个文件里打多个站（路由型接口常见）时，按 `meta.key` 逐站注册，
/// 名字取 `meta.name`，站名不重复加后缀。
Future<JsInterfaceInstallResult> installJsInterface({
  required SourceRegistry registry,
  required String rawUrl,
  ContentType contentType = ContentType.video,
  JsInterfaceFetcher fetch = httpJsInterfaceFetcher,
}) async {
  final target = resolveJsInterfaceTarget(rawUrl);
  if (target.kind == JsInterfaceTargetKind.tvboxConfig) {
    throw const FormatException(
      '这是 TVBox 的 config.json，不是 js 接口；请把它当「远程 JSON 配置」导入',
    );
  }

  final warnings = <String>[];
  String source;
  String? expectedMd5;
  String jsUrl = target.jsUrl;

  if (target.kind == JsInterfaceTargetKind.archive) {
    final bytes = await fetch(target.jsUrl);
    if (bytes == null) {
      throw const FormatException('压缩包下载失败，检查一下地址能不能直接打开');
    }
    final archive = extractJsInterfaceFromArchive(bytes);
    source = archive.js;
    jsUrl = '${target.jsUrl}#${archive.jsName}';
    expectedMd5 = archive.md5HexValue;
    if (archive.configJs.isNotEmpty) {
      warnings.add('包里带 ${archive.configName}（界面主题配置），本壳不套用');
    }
  } else {
    if (target.md5Url.isNotEmpty) {
      final md5Bytes = await fetch(target.md5Url);
      if (md5Bytes == null) {
        warnings.add('没取到 .md5 校验文件，跳过校验');
      } else {
        expectedMd5 = parseMd5File(
          utf8.decode(md5Bytes, allowMalformed: true),
        );
        if (expectedMd5 == null) {
          warnings.add('.md5 文件内容不是 32 位摘要，跳过校验');
        }
      }
    }
    final jsBytes = await fetch(jsUrl);
    if (jsBytes == null) {
      throw const FormatException('接口文件下载失败，检查一下地址能不能直接打开');
    }
    final check = verifyJsMd5(jsBytes, expectedMd5);
    if (!check.ok) {
      throw FormatException(check.failureText);
    }
    source = utf8.decode(jsBytes, allowMalformed: true);
  }

  return installJsInterfaceSource(
    registry: registry,
    source: source,
    fallbackName: _nameFromUrl(jsUrl),
    interfaceUrl: rawUrl.trim(),
    expectedMd5: expectedMd5,
    contentType: contentType,
    warnings: warnings,
  );
}

/// 一份 js 接口源码登记成站源：地址取回来的、本地文件读进来的共用这一条。
///
/// 路由型接口（一个文件里打多个站）按 `meta.key` 逐站注册，名字取
/// `meta.name`；其余形态只登记一条，名字优先 `meta.name`，没有就用
/// [fallbackName]（地址推出来的目录名 / 文件名）。
Future<JsInterfaceInstallResult> installJsInterfaceSource({
  required SourceRegistry registry,
  required String source,
  String fallbackName = '',
  String interfaceUrl = '',
  String? expectedMd5,
  ContentType contentType = ContentType.video,
  List<String> warnings = const [],
}) async {
  if (source.trim().isEmpty) {
    throw const FormatException('接口文件是空的');
  }

  final notes = List<String>.of(warnings);
  final analyzed = analyzeJsSpider(source);
  var sites = analyzed.sites;
  // 路由型接口导入时整包真加载枚举一遍对账静态抽取：打包形态
  // （Fastify 整包、module.exports 挂站）静态正则可能漏站/错名，
  // 真枚举为准。枚举失败不挡导入（静态站单照登记），但把诊断
  // 写进 warnings，不静默——点站时还会再报同一错误。
  if (analyzed.form == JsSpiderForm.catvodServer) {
    try {
      final enumerated = await enumerateCatVodSites(script: source);
      final runtimeSites = JsSpiderSite.listFromJson(enumerated);
      if (runtimeSites.isNotEmpty) sites = runtimeSites;
    } catch (error) {
      notes.add('接口整包加载枚举失败（先按静态站单登记）：$error');
    }
  }
  final summaryBits = <String>[
    analyzed.formLabel,
    if (sites.length > 1) '${sites.length} 个站',
    if (expectedMd5 != null) 'md5 已校验',
  ];
  if (analyzed.runtimeNote.isNotEmpty) {
    notes.add(analyzed.runtimeNote);
  }
  if (analyzed.form == JsSpiderForm.websiteBundle) {
    notes.add('这份文件是网页应用包，不是接口，装上也不会出分类列表');
  }

  final entries = <SourceEntry>[];
  if (analyzed.form == JsSpiderForm.catvodServer && sites.isNotEmpty) {
    for (final site in sites) {
      final entry = await registry.addJsImport(
        site.name,
        source,
        contentType: contentType,
        siteKey: site.key,
        form: analyzed.form,
        interfaceUrl: interfaceUrl,
        md5: expectedMd5 ?? '',
      );
      entries.add(entry);
    }
  } else {
    final name = sites.isNotEmpty
        ? sites.first.name
        : (analyzed.title.isNotEmpty
              ? analyzed.title
              : (fallbackName.trim().isEmpty ? 'js 接口' : fallbackName.trim()));
    final entry = await registry.addJsImport(
      name,
      source,
      contentType: contentType,
      siteKey: sites.isNotEmpty ? sites.first.key : '',
      form: analyzed.form,
      interfaceUrl: interfaceUrl,
      md5: expectedMd5 ?? '',
    );
    entries.add(entry);
  }

  return JsInterfaceInstallResult(
    entries: entries,
    summary: summaryBits.join(' · '),
    warnings: notes,
  );
}

/// 一个「添加接口」导入完的结果：远程 JSON 配置、猫源 js、压缩包都
/// 走这一种返回，UI 只认它（站 id 在前、配置容器兜底）。
class InterfaceImportResult {
  const InterfaceImportResult({
    required this.ids,
    required this.name,
    required this.summary,
    this.warnings = const [],
  });

  /// 可落区定位的站 id：js 接口按站给的在前，配置容器兜底在最后。
  final List<String> ids;

  /// 落区提示用的展示名（用户填的名称优先）。
  final String name;

  /// 一行给人看的结论。
  final String summary;

  final List<String> warnings;

  bool get ok => ids.isNotEmpty;
}

/// 按「接口地址」装一个接口，自己认形态，不管用户贴的是哪种：
/// - `…/config.json` → TVBox 远程配置，按站整批展开；
/// - `…/index.js` / `…/index.js.md5` / `…/xxx.zip` / 目录 / 裸域名 →
///   猫源 js 接口（见 [installJsInterface]）；
/// - 认不出扩展名 → 先按远程配置试一次，不行再按 js 接口试。
///
/// 原来「添加接口」只吃 JSON，用户贴彩豆猫源那种 `.js.md5` 直接被
/// jsonDecode 打成「不是有效的 JSON」，就是这里补上分流。
Future<InterfaceImportResult> installInterfaceAddress({
  required SourceRegistry registry,
  String name = '',
  required String rawUrl,
  ContentType contentType = ContentType.video,
  JsInterfaceFetcher fetch = httpJsInterfaceFetcher,
}) async {
  final trimmed = rawUrl.trim();
  if (!trimmed.toLowerCase().startsWith('http')) {
    throw const FormatException('接口地址要带 http:// 或 https://');
  }
  final path = Uri.tryParse(trimmed)?.path.toLowerCase() ?? '';
  final explicitJson = path.endsWith('.json');
  final explicitJs =
      path.endsWith('.js') ||
      path.endsWith('.md5') ||
      path.endsWith('.zip');

  if (explicitJson) {
    return _importTvboxRemoteConfig(registry, name, trimmed);
  }
  if (explicitJs) {
    return _importJsInterface(
      registry: registry,
      name: name,
      rawUrl: trimmed,
      contentType: contentType,
      fetch: fetch,
    );
  }
  try {
    return await _importTvboxRemoteConfig(registry, name, trimmed);
  } catch (_) {
    return _importJsInterface(
      registry: registry,
      name: name,
      rawUrl: trimmed,
      contentType: contentType,
      fetch: fetch,
    );
  }
}

/// 本地选的文件（JSON 配置 / js 源码）走这条：按文件内容认，不只看扩展名。
Future<InterfaceImportResult> installInterfaceLocalFile({
  required SourceRegistry registry,
  String name = '',
  required String content,
  required String fileName,
  ContentType contentType = ContentType.video,
}) async {
  final trimmedName = fileName.split('/').last.split('\\').last;
  final lower = trimmedName.toLowerCase();
  final looksJson = content.trimLeft().startsWith('{');
  final looksJs =
      !looksJson &&
      (lower.endsWith('.js') || content.contains('meta:') || content.contains('let rule'));

  if (!looksJson && (looksJs || lower.endsWith('.js'))) {
    final result = await installJsInterfaceSource(
      registry: registry,
      source: content,
      fallbackName: _nameFromFile(trimmedName),
      interfaceUrl: trimmedName,
      contentType: contentType,
    );
    return InterfaceImportResult(
      ids: [for (final entry in result.entries) entry.id],
      name: name.trim().isEmpty ? result.entries.first.name : name.trim(),
      summary: result.summary,
      warnings: result.warnings,
    );
  }

  final parent = await registry.addLocalTvboxConfig(
    content,
    fileName: trimmedName,
  );
  final children = [
    for (final entry in registry.custom)
      if (entry.extra['remoteConfigId'] == parent.id) entry.id,
  ];
  return InterfaceImportResult(
    ids: [...children, parent.id],
    name: name.trim().isEmpty ? parent.name : name.trim(),
    summary: children.isEmpty
        ? '已加配置容器（暂无可展开的站）'
        : '已展开 ${children.length} 个站点',
  );
}

Future<InterfaceImportResult> _importTvboxRemoteConfig(
  SourceRegistry registry,
  String name,
  String url,
) async {
  final parent = await registry.addRemoteJson(name, url);
  final children = [
    for (final entry in registry.custom)
      if (entry.extra['remoteConfigId'] == parent.id) entry.id,
  ];
  return InterfaceImportResult(
    ids: [...children, parent.id],
    name: name.trim().isEmpty ? parent.name : name.trim(),
    summary: children.isEmpty
        ? '已加配置容器（暂无可展开的站）'
        : '已展开 ${children.length} 个站点',
  );
}

Future<InterfaceImportResult> _importJsInterface({
  required SourceRegistry registry,
  required String name,
  required String rawUrl,
  required ContentType contentType,
  required JsInterfaceFetcher fetch,
}) async {
  final result = await installJsInterface(
    registry: registry,
    rawUrl: rawUrl,
    contentType: contentType,
    fetch: fetch,
  );
  if (!result.ok) {
    throw const FormatException('这个接口里没认出站点，检查一下地址对不对');
  }
  return InterfaceImportResult(
    ids: [for (final entry in result.entries) entry.id],
    name: name.trim().isEmpty ? result.entries.first.name : name.trim(),
    summary: result.summary,
    warnings: result.warnings,
  );
}

/// 本地文件名取默认站名：`xptv.js` → `xptv`。
String _nameFromFile(String fileName) {
  final stem = fileName.contains('.')
      ? fileName.substring(0, fileName.lastIndexOf('.'))
      : fileName;
  final cleaned = stem.trim();
  return cleaned.isEmpty ? 'js 接口' : cleaned;
}

/// 从地址里取个像样的默认站名：`.../cat/index.js` → `cat`。
String _nameFromUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return 'js 接口';
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length >= 2) {
    final dir = segments[segments.length - 2];
    if (dir.isNotEmpty && dir != 'main' && dir != 'master') return dir;
  }
  final host = uri.host.split('.').first;
  return host.isEmpty ? 'js 接口' : host;
}

/// 判一段源码是不是「一个文件打多个站」的路由型接口（UI 预览用）。
List<JsSpiderSite> previewJsInterfaceSites(String source) =>
    extractJsSpiderSites(source);
