import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 站内浏览器验证后收获的 cookie 仓（2026-12-20 用户发图：
/// 輕小說文庫 CF_CHALLENGE 提示去「我的›模組」浏览器验证，
/// 不该让用户绕模组）。当前站源错误态里直接打开浏览器验证，
/// 验证完把 WebView cookie 按域名存这里，书源引擎取页时
/// 并入请求头，回来自动重试。
class SiteCookieStore {
  SiteCookieStore._();

  static const _key = 'site_verify_cookies_v1';
  static const _uaKey = 'site_verify_ua_v1';
  static Map<String, String>? _cache;
  static Map<String, String>? _uaCache;

  static Future<Map<String, String>> _load() async {
    if (_cache != null) return _cache!;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      final decoded = raw == null ? null : jsonDecode(raw);
      _cache = decoded is Map
          ? {for (final e in decoded.entries) '${e.key}': '${e.value}'}
          : {};
    } catch (_) {
      _cache = {};
    }
    return _cache!;
  }

  /// 某域名的验证 cookie 头（无则空串）。www/裸域互认。
  static Future<String> cookieHeaderFor(String host) async {
    final map = await _load();
    final bare = host.startsWith('www.') ? host.substring(4) : host;
    return map[host] ?? map[bare] ?? map['www.$bare'] ?? '';
  }

  /// 存入验证后收获的 cookie（name=value 对），与旧值合并。
  static Future<void> save(String host, Map<String, String> cookies) async {
    if (host.isEmpty || cookies.isEmpty) return;
    final map = await _load();
    final merged = <String, String>{};
    for (final part in (map[host] ?? '').split(';')) {
      final kv = part.trim().split('=');
      if (kv.length >= 2 && kv.first.isNotEmpty) {
        merged[kv.first] = kv.sublist(1).join('=');
      }
    }
    merged.addAll(cookies);
    map[host] = merged.entries.map((e) => '${e.key}=${e.value}').join('; ');
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(map));
    } catch (_) {}
  }

  /// 验证页 WebView 的 UA（cf_clearance 与 UA 绑定，cookie
  /// 回流引擎时必须同 UA 用；91Porn 登录 cookie 同理）。
  static Future<String> userAgentFor(String host) async {
    if (_uaCache == null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final decoded = jsonDecode(prefs.getString(_uaKey) ?? '{}');
        _uaCache = decoded is Map
            ? {for (final e in decoded.entries) '${e.key}': '${e.value}'}
            : {};
      } catch (_) {
        _uaCache = {};
      }
    }
    final bare = host.startsWith('www.') ? host.substring(4) : host;
    return _uaCache![host] ?? _uaCache![bare] ?? _uaCache!['www.$bare'] ?? '';
  }

  static Future<void> saveUserAgent(String host, String userAgent) async {
    if (host.isEmpty || userAgent.isEmpty) return;
    await userAgentFor(host);
    _uaCache![host] = userAgent;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_uaKey, jsonEncode(_uaCache));
    } catch (_) {}
  }

  /// 错误文案是不是 CF/浏览器验证类（源自己抛的 CF_CHALLENGE
  /// 与引擎验证页文案都认）。
  static bool isVerifyChallengeError(String error) {
    final lower = error.toLowerCase();
    return lower.contains('cf_challenge') ||
        lower.contains('cloudflare') ||
        error.contains('验证页') ||
        error.contains('浏览器挑战') ||
        error.contains('浏览器验证') ||
        error.contains('人机验证');
  }
}
