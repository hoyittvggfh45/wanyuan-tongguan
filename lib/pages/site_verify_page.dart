import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/site_cookie_store.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';

/// 当前站源内浏览器验证页（2026-12-20 用户发图：輕小說文庫
/// CF_CHALLENGE 让去「我的›模組」验证——不绕模组，在当前
/// 站源错误态直接打开本站验证，完成后收获 cookie 回流
/// 引擎并自动重试）。
class SiteVerifyPage extends StatefulWidget {
  const SiteVerifyPage({
    super.key,
    required this.title,
    required this.url,
    this.hint = '',
  });

  final String title;
  final String url;

  /// 顶部说明（登录类传登录口径；空走人机验证默认文案）。
  final String hint;

  @override
  State<SiteVerifyPage> createState() => _SiteVerifyPageState();
}

class _SiteVerifyPageState extends State<SiteVerifyPage> {
  WebViewController? _controller;
  String? _error;
  bool _finishing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.loadRequest(Uri.parse(widget.url));
      if (mounted) setState(() => _controller = controller);
    } catch (e) {
      if (mounted) setState(() => _error = '验证页打不开：$e');
    }
  }

  Future<void> _finish() async {
    if (_finishing) return;
    _finishing = true;
    // 收获 WebView cookie 回流引擎（cf_clearance / 登录态等），
    // UA 一并存（cf_clearance 与 UA 绑定，回流须同 UA）。
    try {
      final uri = Uri.parse(widget.url);
      final cookies = await WebViewCookieManager().getCookies(domain: uri);
      await SiteCookieStore.save(uri.host, {
        for (final cookie in cookies) cookie.name: cookie.value,
      });
      final ua = await _controller?.runJavaScriptReturningResult(
        'navigator.userAgent',
      );
      final uaText = ua?.toString().replaceAll('"', '').trim() ?? '';
      if (uaText.isNotEmpty) {
        await SiteCookieStore.saveUserAgent(uri.host, uaText);
      }
    } catch (_) {}
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return MoyiPageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          title: Text('${widget.title} · 浏览器验证'),
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          foregroundColor: Colors.white,
          actions: [
            TextButton(
              key: const ValueKey('site-verify-done'),
              onPressed: _finish,
              child: const Text('完成验证', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
        body: _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    _error!,
                    style: TextStyle(color: moyiBodyOnDark),
                    textAlign: TextAlign.center,
                  ),
                ),
              )
            : _controller == null
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: Text(
                      widget.hint.isNotEmpty
                          ? widget.hint
                          : '在下面完成本站的人机验证，完成后点右上角「完成验证」，回到站源自动重试。',
                      style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
                    ),
                  ),
                  Expanded(child: WebViewWidget(controller: _controller!)),
                ],
              ),
      ),
    );
  }
}
