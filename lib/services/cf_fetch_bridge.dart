import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 取流一次的结果：状态码、内容类型与原始字节。
class CfFetchResult {
  const CfFetchResult({
    required this.status,
    required this.contentType,
    required this.body,
    required this.url,
  });

  final int status;
  final String contentType;
  final Uint8List body;
  final String url;
}

/// 取流过盾通道（2026-12-07，通道 `fqapp/cf_fetch`）。
///
/// 为什么需要它：MissAV 这类站的片源 CDN 会按**客户端指纹**判「是不是
/// 浏览器」，Dart 的 `HttpClient`/OkHttp 无论带不带 Referer、UA 写成什么
/// 都拿 403（实测：同一地址 requests 一律 403，cloudscraper 会话 200）。
/// 请求头这条路走不通，只能换客户端去取——原生侧转到 Python 的
/// cloudscraper 会话（挑战解一次、cookie 留在会话里），把原始字节
/// base64 回传（文本通道会把二进制分片解坏）。
///
/// 非 Android（单测/桌面预览）一律回 null，调用方按「没有这条通道」
/// 处理，走原来的直连路径，不改变既有行为。
class CfFetchBridge {
  CfFetchBridge._();

  static const MethodChannel _channel = MethodChannel('fqapp/cf_fetch');

  /// 单测注入：给了就替代平台通道，返回 Python 侧同款 JSON 串。
  @visibleForTesting
  static Future<String?> Function(String url, String headersJson)? debugInvoke;

  /// 单测注入：OkHttp 通道（补丁 dex Entry.okhttpFetch）。
  /// 回同款 JSON 串；给了就替代 fqapp/hotpatch_dex 通道。
  @visibleForTesting
  static Future<String?> Function(String url, String headersJson)?
  debugOkHttpInvoke;

  static bool get supported =>
      debugInvoke != null || debugOkHttpInvoke != null || Platform.isAndroid;

  static const MethodChannel _dexChannel = MethodChannel('fqapp/hotpatch_dex');

  /// 取一次；拿不到（通道不存在 / Python 侧失败 / 非 2xx）回 null。
  /// 注意：非 2xx 也回 null——调用方已经在处理「上游 403」，这里只负责
  /// 回答「换通道能不能取到」，取不到就保持原来的失败语义。
  static Future<CfFetchResult?> fetchBytes(
    String url,
    Map<String, String> headers, {
    bool preferOkHttp = false,
  }) async {
    if (!supported) return null;
    final headersJson = jsonEncode(headers);
    // surrit 专用 OkHttp 先行（2027-01-01 MissAV 线修复）：
    // 树内实证 OkHttp 客户端能过 missav 系盾（5d97d498，
    // OK 影视 net 走 OkHttp 能开、urllib 指纹被认死），且
    // 补丁 dex 已带 okhttp 通用运行时（补丁120），Entry
    // 加 okhttpFetch 即可热更带入、不须整包。OkHttp 取不
    // 到（旧 dex 无此方法/回非 2xx/异常）再落 cloudscraper
    // 原路，不改变既有失败语义。非 surrit 不走这条。
    if (preferOkHttp) {
      final viaOkHttp = await _fetchViaOkHttp(url, headersJson);
      if (viaOkHttp != null) return viaOkHttp;
    }
    try {
      final raw = await _invoke(url, headersJson);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['ok'] != true) return null;
      final status = (decoded['status'] as num?)?.toInt() ?? 0;
      if (status < 200 || status >= 400) return null;
      final b64 = decoded['b64'];
      if (b64 is! String || b64.isEmpty) return null;
      final body = base64Decode(b64);
      if (body.isEmpty) return null;
      return CfFetchResult(
        status: status,
        contentType: '${decoded['ct'] ?? ''}',
        body: body,
        url: '${decoded['url'] ?? url}',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<CfFetchResult?> _fetchViaOkHttp(
    String url,
    String headersJson,
  ) async {
    try {
      final custom = debugOkHttpInvoke;
      final String? raw;
      if (custom != null) {
        raw = await custom(url, headersJson);
      } else if (Platform.isAndroid) {
        raw = await _dexChannel
            .invokeMethod<String>('okhttpFetch', {
              'url': url,
              'headers': headersJson,
            })
            .timeout(const Duration(seconds: 35));
      } else {
        return null;
      }
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['ok'] != true) return null;
      final status = (decoded['status'] as num?)?.toInt() ?? 0;
      if (status < 200 || status >= 400) return null;
      final b64 = decoded['b64'];
      if (b64 is! String || b64.isEmpty) return null;
      final body = base64Decode(b64);
      if (body.isEmpty) return null;
      return CfFetchResult(
        status: status,
        contentType: '${decoded['ct'] ?? ''}',
        body: body,
        url: '${decoded['url'] ?? url}',
      );
    } catch (_) {
      // 旧补丁 dex 没有 okhttpFetch（MissingPlugin/未实现）
      // 或取流失败：回 null 落 cloudscraper，不抛错。
      return null;
    }
  }

  static Future<String?> _invoke(String url, String headersJson) {
    final custom = debugInvoke;
    if (custom != null) return custom(url, headersJson);
    return _channel.invokeMethod<String>('fetch', {
      'url': url,
      'headers': headersJson,
    });
  }
}
