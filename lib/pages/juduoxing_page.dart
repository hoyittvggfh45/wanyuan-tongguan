// 聚多星页：拉起本地 Go 后端（127.0.0.1:2577）后 WebView 打开，
// 刷剧/阅听点集点章走 DS 宿主桥进原生播放/阅读（见
// ds_plugin_page.dart DsBackendWebView）。音乐模式已剔除。
import 'package:flutter/material.dart';

import '../services/juduoxing_service.dart';
import 'ds_plugin_page.dart';

class JuduoxingPage extends StatefulWidget {
  const JuduoxingPage({super.key});

  @override
  State<JuduoxingPage> createState() => _JuduoxingPageState();
}

class _JuduoxingPageState extends State<JuduoxingPage> {
  bool _ready = false;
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
    setState(() {
      _ready = true;
      _error = null;
    });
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
          : !_ready
          ? const Center(child: CircularProgressIndicator())
          : const DsBackendWebView(
              homeUrl: JuduoxingService.homeUrl,
              backendOrigin: 'http://127.0.0.1:2577',
              bridgeId: 'juduoxing',
            ),
    );
  }
}
