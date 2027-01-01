import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../hiker/haikuo_cloud6.dart';
import '../hiker/haikuo_codec.dart';
import '../hiker/haikuo_program.dart';
import 'source_registry.dart';

/// 站点短码分享（2026-12-15 用户令）：导入的站、市场安装的 py
/// 照海阔云 6 同一逻辑分享——站点本体编成长口令上传云剪贴板 6
/// （pasteme，与海阔官方同一个服务端），换回短码发给朋友；
/// 对方复制短码，剪贴板检测/粘贴口令自动取回并导入落导入区。
/// 上传失败回落长口令（粘贴照样能导），与海阔分享同口径。
///
/// 长口令形态与海阔 ￥ 口令同族，靠类型段区分，互不误认：
/// `鸿蒙视界站点分享，当前分享的是：站点￥hm_site￥<载荷>￥`
/// 载荷 = gzip(JSON) 的 base64（py 源码体积大，云 6 上传慢，
/// 压缩后再传）；解析侧也认未压缩的 base64 JSON。
const String siteShareCodeType = 'hm_site';

/// 能分享的站：本体是本地文件的导入/安装站。市场装的 py 与
/// 手动导入的 py/js/xbpq/书源都在内（extra['path'] 指本体）；
/// jar/原生/远程配置没有可搬的文本本体，不分享。
bool isShareableSiteEntry(SourceEntry entry) {
  switch (entry.kind) {
    case SourceKind.pyImport:
    case SourceKind.jsImport:
    case SourceKind.xbpqImport:
    case SourceKind.legadoImport:
      return (entry.extra['path'] as String? ?? '').trim().isNotEmpty;
    default:
      return false;
  }
}

/// 一份站点分享载荷（长口令解开后的内容）。
class SiteSharePayload {
  const SiteSharePayload({
    required this.kind,
    required this.name,
    required this.source,
    this.contentType = ContentType.mixed,
    this.fileBaseName = '',
  });

  final SourceKind kind;
  final String name;

  /// 站点本体原文（py/js 源码、xbpq/书源 JSON）。
  final String source;
  final ContentType contentType;

  /// 原文件名基（不带扩展名），导入落盘沿用，方便认站。
  final String fileBaseName;
}

/// 编长口令（纯函数）：载荷 JSON 带版本与类型，往后加字段不破旧版。
String buildSiteShareLongCode(SiteSharePayload payload) {
  final json = jsonEncode({
    'v': 1,
    'kind': payload.kind.name,
    'name': payload.name,
    'contentType': payload.contentType.key,
    if (payload.fileBaseName.isNotEmpty) 'file': payload.fileBaseName,
    'source': payload.source,
  });
  final packed = base64Encode(gzip.encode(utf8.encode(json)));
  return '鸿蒙视界站点分享，当前分享的是：站点￥$siteShareCodeType￥$packed￥';
}

/// 文本里有没有站点长口令（离线判定，不联网）。
bool looksLikeSiteShareCode(String text) =>
    text.contains('￥$siteShareCodeType￥');

/// 解长口令：认不出/载荷坏回 null，不抛错（调用方还要试海阔口令）。
SiteSharePayload? parseSiteShareLongCode(String text) {
  final at = text.indexOf('￥$siteShareCodeType￥');
  if (at < 0) return null;
  var packed = text.substring(at + siteShareCodeType.length + 2).trim();
  final end = packed.indexOf('￥');
  if (end >= 0) packed = packed.substring(0, end);
  packed = packed.replaceAll(RegExp(r'\s+'), '');
  if (packed.isEmpty) return null;
  try {
    final bytes = base64Decode(packed);
    List<int> raw;
    try {
      raw = gzip.decode(bytes);
    } catch (_) {
      raw = bytes;
    }
    final decoded = jsonDecode(utf8.decode(raw));
    if (decoded is! Map) return null;
    final kindName = '${decoded['kind'] ?? ''}';
    final kind = SourceKind.values.where((k) => k.name == kindName).firstOrNull;
    final source = '${decoded['source'] ?? ''}';
    if (kind == null || source.trim().isEmpty) return null;
    if (kind != SourceKind.pyImport &&
        kind != SourceKind.jsImport &&
        kind != SourceKind.xbpqImport &&
        kind != SourceKind.legadoImport) {
      return null;
    }
    return SiteSharePayload(
      kind: kind,
      name: '${decoded['name'] ?? ''}'.trim(),
      source: source,
      contentType: ContentTypeLabel.fromKey(decoded['contentType'] as String?),
      fileBaseName: '${decoded['file'] ?? ''}'.trim(),
    );
  } catch (_) {
    return null;
  }
}

/// 分享结果：分享文本 + 是不是云短码（决定提示怎么说）。
class SiteShareCode {
  const SiteShareCode({required this.text, required this.shortForm});
  final String text;
  final bool shortForm;
}

/// 按站 id 分享：读本体文件 → 编长口令 → 上传云 6 换短码；
/// 上传失败回落长口令。站不存在/不可分享/本机文件读不到回 null。
/// [upload] 仅供测试注入假传输。
Future<SiteShareCode?> siteCloudShareCodeForSite(
  String siteId, {
  SourceRegistry? registry,
  Future<HaikuoCloud6Upload> Function(String content)? upload,
}) async {
  final reg = registry ?? SourceRegistry.instance;
  await reg.load();
  final entry = reg.customById(siteId);
  if (entry == null || !isShareableSiteEntry(entry)) return null;
  final path = (entry.extra['path'] as String).trim();
  String source;
  try {
    source = await File(path).readAsString();
  } catch (_) {
    return null;
  }
  if (source.trim().isEmpty) return null;
  final fileName = path.split('/').last;
  final dot = fileName.lastIndexOf('.');
  final longCode = buildSiteShareLongCode(
    SiteSharePayload(
      kind: entry.kind,
      name: entry.name,
      source: source,
      contentType: entry.contentType,
      fileBaseName: dot > 0 ? fileName.substring(0, dot) : fileName,
    ),
  );
  try {
    final uploaded = await (upload ?? uploadCloud6ShareCode)(longCode);
    return SiteShareCode(
      text: buildCloud6ShareText(
        path: uploaded.path,
        password: uploaded.password,
        title: entry.name,
        label: '站点',
      ),
      shortForm: true,
    );
  } catch (_) {
    return SiteShareCode(text: longCode, shortForm: false);
  }
}

/// 云 6 短码取回原文（只取一次）：不是云短码回 null；取回失败
/// 抛 [HaikuoFormatException]（中文原因），与海阔取回同口径。
/// 调用方拿原文先判站点分享、不是再走海阔原链，不重复取回
/// （带读数上限的条子重复取会烧次数）。
Future<String?> fetchCloudShareText(String text, {http.Client? client}) async {
  final cloudUrl = HaikuoCodec.cloudApiUrl(text);
  if (cloudUrl == null) return null;
  final owned = client == null;
  final httpClient = client ?? http.Client();
  try {
    // 取回与海阔原链同口径带浏览器 UA；网络层失败/5xx 重试一次
    // （2026-12-15 短码不能导入：pasteme 慢、单次超时就整条失败，
    // 且剪贴板摘要已落、复制同一条再也不重试）。业务错误
    // （密码不对/已过期）不重试。
    HaikuoFormatException? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
      try {
        final response = await httpClient
            .get(
              Uri.parse(cloudUrl),
              headers: const {
                'User-Agent':
                    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
                    '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
                'Accept': 'application/json, text/plain, */*',
              },
            )
            // pasteme 大载荷取回慢（2026-12-30 实测 129KB 口令），30 秒在
            // 手机网络上不够整条失败；放宽到 60 秒，失败仍重试一次。
            .timeout(const Duration(seconds: 60));
        if (response.statusCode != 200) {
          throw HaikuoFormatException(
            '云剪贴板 6 取回失败：HTTP ${response.statusCode}',
            retryable: response.statusCode >= 500,
          );
        }
        return HaikuoCodec.parseCloudApiResponse(
          utf8.decode(response.bodyBytes, allowMalformed: true),
        );
      } on HaikuoFormatException catch (error) {
        if (!error.retryable) rethrow;
        lastError = error;
      } catch (error) {
        lastError = HaikuoFormatException(
          '云剪贴板 6 取回失败：$error',
          retryable: true,
        );
      }
    }
    throw lastError ?? const HaikuoFormatException('云剪贴板 6 取回失败');
  } finally {
    if (owned) httpClient.close();
  }
}

/// 把分享文本解析成载荷：长口令离线解；云 6 短码联网取回再解。
/// 不是站点分享（海阔口令等）回 null，调用方继续走原链。
Future<SiteSharePayload?> resolveSiteSharePayload(
  String text, {
  http.Client? client,
}) async {
  final direct = parseSiteShareLongCode(text);
  if (direct != null) return direct;
  if (looksLikeSiteShareCode(text)) return null;
  final resolved = await fetchCloudShareText(text, client: client);
  if (resolved == null) return null;
  return parseSiteShareLongCode(resolved);
}

/// 导入一份站点分享：落导入区（对方没从市场装，不冒充插件区），
/// 同名 py 走批量导入的同名替换口径，不堆重复站。
Future<List<SourceEntry>> importSiteSharePayload(
  SiteSharePayload payload, {
  SourceRegistry? registry,
}) async {
  final reg = registry ?? SourceRegistry.instance;
  final name = payload.name.isEmpty ? '分享站点' : payload.name;
  switch (payload.kind) {
    case SourceKind.pyImport:
      final outcomes = await reg.addPyImportBatch([
        PyImportBatchItem(
          name: name,
          source: payload.source,
          fileBaseName: payload.fileBaseName.isEmpty
              ? null
              : payload.fileBaseName,
        ),
      ]);
      final entry = outcomes.firstOrNull?.entry;
      if (entry == null) {
        throw StateError(outcomes.firstOrNull?.error ?? '站点导入失败');
      }
      return [entry];
    case SourceKind.jsImport:
      return [
        await reg.addJsImport(
          name,
          payload.source,
          contentType: payload.contentType,
        ),
      ];
    case SourceKind.xbpqImport:
      return [
        await reg.addXbpqImport(
          name,
          payload.source,
          contentType: payload.contentType,
        ),
      ];
    case SourceKind.legadoImport:
      return reg.addLegadoImport(
        payload.source,
        contentType: payload.contentType,
      );
    default:
      throw StateError('这种站点不能分享导入');
  }
}
