// DS 二进制插件页：拉起本地后端后 WebView 打开，页内播放走后端
// 流代理（多聚短剧/多聚阅听等，2026-12-23 DS 插件适配）。
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/ds_binary_plugin.dart';

class DsPluginPage extends StatefulWidget {
  const DsPluginPage({super.key, required this.pluginId, required this.title});

  final String pluginId;
  final String title;

  @override
  State<DsPluginPage> createState() => _DsPluginPageState();
}

class _DsPluginPageState extends State<DsPluginPage> {
  WebViewController? _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final store = DsBinaryPluginStore.instance;
    final info = await store.infoOf(widget.pluginId);
    final ok = await store.ensureRunning(widget.pluginId);
    if (!mounted) return;
    if (!ok || info == null) {
      setState(() => _error = store.lastError ?? '插件启动失败');
      return;
    }
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black);
    await controller.loadRequest(Uri.parse(info.homeUrl));
    if (mounted) setState(() => _controller = controller);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: Text(widget.title)),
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
