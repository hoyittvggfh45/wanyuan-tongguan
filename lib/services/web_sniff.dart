import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'sanji91_playback.dart';

/// 站点播放页通用静态嗅探（对比唐三果糖果取流后补齐，自研实现）：
/// playerContent 回 parse=1、地址是播放网页而不是直链时，拉页面
/// 静态提取媒体直链（HTML/JS 里的 m3u8/mp4 等、iframe 递归）。
/// 此前站点线只有 MacCMS 一种播放页能救，其余 parse=1 直接报错。
///
/// 安全口径：播放页地址由站源脚本给出、不可信——私网/回环/链路
/// 本地等字面量主机不拉（防拿壳打内网），Cookie/Authorization
/// 只发给与原始页面同 host 的请求，跨 host 的 iframe/重定向剥离。
/// 域名解析到私网（DNS rebinding）字面量判定拦不住，如实留残余。

const _mediaExts = [
  '.m3u8',
  '.mp4',
  '.mkv',
  '.flv',
  '.mov',
  '.webm',
  '.m4v',
  '.mpd',
];

/// 分片/图片/脚本等绝不当正片命中（页面里这类地址最多）。
const _rejectExts = [
  '.ts',
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.svg',
  '.js',
  '.css',
  '.woff',
  '.woff2',
  '.ttf',
  '.ico',
  '.vtt',
  '.srt',
];

/// 主机是不是非公网字面量（私网/回环/链路本地/CGNAT/组播/保留）。
bool isNonPublicSniffHost(String host) {
  final h = host.trim().toLowerCase();
  if (h.isEmpty || h == 'localhost' || h.endsWith('.local')) return true;
  if (h == '::1' ||
      h.startsWith('fe80:') ||
      h.startsWith('fc') ||
      h.startsWith('fd')) {
    // IPv6 回环/链路本地/唯一本地（粗判字面量前缀）。
    if (h.contains(':')) return true;
  }
  final parts = h.split('.');
  if (parts.length != 4) return false;
  final nums = [for (final p in parts) int.tryParse(p)];
  if (nums.any((n) => n == null || n < 0 || n > 255)) return false;
  final a = nums[0]!, b = nums[1]!;
  if (a == 0 || a == 10 || a == 127) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  if (a == 192 && b == 168) return true;
  if (a == 169 && b == 254) return true;
  if (a == 100 && b >= 64 && b <= 127) return true;
  if (a >= 224) return true;
  return false;
}

bool _sniffablePageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  return !isNonPublicSniffHost(uri.host);
}

/// 是不是可直接播放的媒体直链（嗅探命中判定）。
bool isSniffMediaUrl(String url) {
  final lower = url.trim().toLowerCase();
  if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
    return false;
  }
  final path = lower.split(RegExp(r'[?#]')).first;
  if (_rejectExts.any(path.endsWith)) return false;
  if (_mediaExts.any(path.endsWith)) return true;
  // 无扩展名特征流（抖音/头条系、mime 标注）。
  return lower.contains('video/tos/') ||
      lower.contains('videoplayback') ||
      lower.contains('mime=video') ||
      lower.contains('mime_type=video');
}

String _unescapePageText(String text) => text
    .replaceAll(r'\/', '/')
    .replaceAll('&amp;', '&')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\u003d', '=');

/// 从页面文本提取媒体直链候选：m3u8 优先、去重保序，相对地址
/// 按页面地址补全，私网主机候选丢弃。
List<String> extractSniffMediaUrls(String html, String pageUrl) {
  final text = _unescapePageText(html);
  final base = Uri.tryParse(pageUrl);
  final seen = <String>{};
  final found = <String>[];
  void add(String candidate) {
    var url = candidate.trim();
    if (url.isEmpty) return;
    if (url.startsWith('//')) url = 'https:$url';
    if (!url.startsWith('http')) {
      if (base == null) return;
      url = base.resolve(url).toString();
    }
    if (!isSniffMediaUrl(url)) return;
    final uri = Uri.tryParse(url);
    if (uri == null || isNonPublicSniffHost(uri.host)) return;
    if (seen.add(url)) found.add(url);
  }

  for (final m in RegExp(r'''https?://[^\s"'<>\\)]+''').allMatches(text)) {
    add(m.group(0)!);
  }
  // 相对媒体路径（src="/hls/x.m3u8"、'video/a.mp4?tok=…'）。
  for (final m in RegExp(
    r'''["']((?:/|\./|\.\./)[^"'\s<>]+?\.(?:m3u8|mp4|mkv|flv|mov|webm|m4v|mpd)(?:\?[^"'\s<>]*)?)["']''',
    caseSensitive: false,
  ).allMatches(text)) {
    add(m.group(1)!);
  }
  int rank(String url) =>
      url.toLowerCase().split('?').first.endsWith('.m3u8') ? 0 : 1;
  // 稳定排序：m3u8 组在前，组内保出现顺序。
  final indexed = [for (var i = 0; i < found.length; i++) (i, found[i])];
  indexed.sort((a, b) {
    final r = rank(a.$2).compareTo(rank(b.$2));
    return r != 0 ? r : a.$1.compareTo(b.$1);
  });
  return [for (final e in indexed) e.$2];
}

/// 页面里的 iframe/frame 地址（解析站常用 iframe 嵌播放器）。
List<String> extractSniffFrameUrls(String html, String pageUrl) {
  final text = _unescapePageText(html);
  final base = Uri.tryParse(pageUrl);
  final seen = <String>{};
  final out = <String>[];
  for (final m in RegExp(
    r'''<(?:iframe|frame)[^>]+src=["']([^"']+)["']''',
    caseSensitive: false,
  ).allMatches(text)) {
    var url = m.group(1)!.trim();
    if (url.isEmpty || url.startsWith('about:') || url.startsWith('data:')) {
      continue;
    }
    if (url.startsWith('//')) url = 'https:$url';
    if (!url.startsWith('http')) {
      if (base == null) continue;
      url = base.resolve(url).toString();
    }
    if (!_sniffablePageUrl(url)) continue;
    if (seen.add(url)) out.add(url);
  }
  return out;
}

typedef SniffPageFetcher =
    Future<String> Function(String url, Map<String, String> headers);

const _defaultUa =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36';

/// 敏感头只发同 host：跨 host 时剥 Cookie/Authorization 与名字
/// 带 token/auth/secret 的自定义头。
Map<String, String> sniffHeadersForHost(
  Map<String, String> headers,
  String originalHost,
  String targetHost,
) {
  if (originalHost.toLowerCase() == targetHost.toLowerCase()) {
    return Map.of(headers);
  }
  return {
    for (final e in headers.entries)
      if (!_isSensitiveHeader(e.key)) e.key: e.value,
  };
}

bool _isSensitiveHeader(String key) {
  final k = key.toLowerCase();
  return k == 'cookie' ||
      k == 'authorization' ||
      k.contains('token') ||
      k.contains('auth') ||
      k.contains('secret');
}

Future<String> _defaultFetcher(String url, Map<String, String> headers) async {
  final client = http.Client();
  try {
    var current = Uri.parse(url);
    final originalHost = current.host;
    for (var hop = 0; hop <= 3; hop++) {
      final request = http.Request('GET', current)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': _defaultUa,
          ...sniffHeadersForHost(headers, originalHost, current.host),
        });
      final streamed = await client
          .send(request)
          .timeout(const Duration(seconds: 12));
      final location = streamed.headers['location'];
      if (streamed.statusCode >= 300 &&
          streamed.statusCode < 400 &&
          location != null &&
          location.isNotEmpty) {
        await streamed.stream.drain<void>();
        final next = current.resolve(location);
        if (!_sniffablePageUrl(next.toString())) return '';
        current = next;
        continue;
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 400) {
        await streamed.stream.drain<void>();
        return '';
      }
      final bytes = <int>[];
      await for (final chunk in streamed.stream) {
        bytes.addAll(chunk);
        if (bytes.length >= 2 * 1024 * 1024) break;
      }
      return utf8.decode(bytes, allowMalformed: true);
    }
    return '';
  } finally {
    client.close();
  }
}

/// 嗅探播放页 → 媒体直链候选（m3u8 优先）。本页没有就递归
/// iframe（深度 2、总页数封顶 6）。全失败回空表，调用方回原路。
Future<List<String>> sniffPlayPageMedia(
  String pageUrl, {
  Map<String, String> headers = const {},
  SniffPageFetcher? fetcher,
  Duration timeout = const Duration(seconds: 12),
}) async {
  if (!_sniffablePageUrl(pageUrl)) return const [];
  // 91三级播放页 videoSrc 已空，页面嗅不到直链：走站方
  // playback 接口现换签名链（sanji91_playback.dart）。
  if (isSanji91PageUrl(pageUrl)) {
    final resolved = await resolveSanji91PlayUrl(pageUrl);
    if (resolved != null) return [resolved];
  }
  final fetch = fetcher ?? _defaultFetcher;
  final originalHost = Uri.parse(pageUrl).host;
  var budget = 6;

  Future<List<String>> walk(String url, int depth) async {
    if (budget <= 0) return const [];
    budget--;
    String html;
    try {
      html = await fetch(
        url,
        sniffHeadersForHost(headers, originalHost, Uri.parse(url).host),
      ).timeout(timeout);
    } catch (_) {
      return const [];
    }
    if (html.isEmpty) return const [];
    final media = extractSniffMediaUrls(html, url);
    if (media.isNotEmpty) return media;
    if (depth >= 2) return const [];
    for (final frame in extractSniffFrameUrls(html, url)) {
      final found = await walk(frame, depth + 1);
      if (found.isNotEmpty) return found;
      if (budget <= 0) break;
    }
    return const [];
  }

  return walk(pageUrl, 0);
}

/// 拉一页 HTML 原文（阅读分流用：playerContent 回 parse=1 章节页
/// 时壳抓页抽正文/图集）。安全口径与媒体嗅探一致：私网字面量
/// 主机不拉，敏感头只发同 host。失败回空串。
Future<String> sniffPageHtml(
  String pageUrl, {
  Map<String, String> headers = const {},
  SniffPageFetcher? fetcher,
  Duration timeout = const Duration(seconds: 15),
}) async {
  if (!_sniffablePageUrl(pageUrl)) return '';
  final fetch = fetcher ?? _defaultFetcher;
  try {
    return await fetch(
      pageUrl,
      sniffHeadersForHost(
        headers,
        Uri.parse(pageUrl).host,
        Uri.parse(pageUrl).host,
      ),
    ).timeout(timeout);
  } catch (_) {
    return '';
  }
}
