// 聚多星页：拉起本地 Go 后端（127.0.0.1:2577）后 WebView 打开，
// 刷剧/阅听页内播放走后端流代理。音乐模式已剔除。
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/juduoxing_service.dart';

class JuduoxingPage extends StatefulWidget {
  const JuduoxingPage({super.key});

  @override
  State<JuduoxingPage> createState() => _JuduoxingPageState();
}

class _JuduoxingPageState extends State<JuduoxingPage> {
  WebViewController? _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final ok = await JuduoxingService.instance.ensureRunning();
    if (!mounted) return;
    if (!ok) {
      setState(() => _error = JuduoxingService.instance.lastError ?? '聚多星启动失败');
      return;
    }
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black);
    await controller.loadRequest(Uri.parse(JuduoxingService.homeUrl));
    if (mounted) setState(() => _controller = controller);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: const Text('聚多星')),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_error!, textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: () {
                        setState(() => _error = null);
                        _load();
                      },
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            )
          : _controller == null
              ? const Center(child: CircularProgressIndicator())
              : WebViewWidget(controller: _controller!),
    );
  }
}
