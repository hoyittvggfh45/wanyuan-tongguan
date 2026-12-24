// DS 二进制插件页：拉起本地后端后 WebView 打开，并给前端
// 补 DS 宿主桥 window.ds.openVod（多聚短剧/多聚阅听，
// 2026-12-23 DS 插件适配 + 用户截图令多聚阅听打开不能阅读）。
//
// 定根：三模块前端点集/点章是把整部作品推给宿主原生
// 播放/阅读（openVod 载荷 episodes+mark+format），此前壳
// 只塞 WebView 没给桥，推送落空只剩页内预览兜底——小说
// 正文埋在千章目录尾巴下、橙色「阅读」只是模式页签，
// 用户看就是不能阅读。本页注入桥：小说进番茄阅读器
// （dlv:// 哨兵逐章回后端章节接口取正文）、漫画进漫画
// 阅读器、听书进听书页、短剧/影视进播放页，集表与起播
// 集照载荷走。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/chapter_media.dart';
import '../models/media_item.dart';
import '../services/ds_binary_plugin.dart';
import '../services/ds_server_plugin.dart';
import '../services/ds_vod_payload.dart';
import '../services/episode_source_cache.dart';
import '../services/fxp/plugin_market_store.dart';
import '../services/public_folder.dart';
import 'comic_reader_page.dart';
import 'listen_mode_page.dart';
import 'player_page.dart';
import 'reader_page.dart';

class DsPluginPage extends StatefulWidget {
  const DsPluginPage({
    super.key,
    required this.pluginId,
    required this.title,
    this.isServer = false,
  });

  final String pluginId;
  final String title;

  /// MuseTV 服务包（server.json + node/php 运行时）：拉起
  /// 走 DsServerPluginStore，其余同 DS 二进制页。
  final bool isServer;

  @override
  State<DsPluginPage> createState() => _DsPluginPageState();
}

class _DsPluginPageState extends State<DsPluginPage> {
  ({String homeUrl, int port})? _info;
  String? _error;
  bool _needsAllFiles = false;
  List<String> _configPaths = const [];

  /// 当前实际端口与清单声明端口（改端口入口显示；
  /// 冲突自动换口后实际端口与声明不一致，明示）。
  int? _port;
  int? _declaredPort;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.isServer) {
      final store = DsServerPluginStore.instance;
      final info = await store.infoOf(widget.pluginId);
      // 打开时运行时自动补（装后运行时被卸/损坏不让用户
      // 回市场手动装，2026-12-24 审计）。
      if (info != null &&
          await store.runtimeExe(info.runtimeMarketId) == null) {
        await PluginMarketStore.instance.ensureDsRuntime(info.runtimeMarketId);
      }
      final ok = await store.ensureRunning(widget.pluginId);
      if (!mounted) return;
      // 端口冲突自动换口后落盘已更新，重读拿实际端口。
      final fresh = await store.infoOf(widget.pluginId) ?? info;
      if (!mounted) return;
      if (!ok || fresh == null) {
        setState(() {
          _error = store.lastError ?? '服务启动失败';
          _port = fresh?.port;
          _declaredPort = fresh?.manifestPort;
        });
        return;
      }
      final port = store.actualPortOf(fresh);
      setState(() {
        _info = (homeUrl: fresh.homeUrlForPort(port), port: port);
        _port = port;
        _declaredPort = fresh.manifestPort;
        _error = null;
      });
      _showPortNotice(store.lastPortNotice);
      store.lastPortNotice = null;
      return;
    }
    final store = DsBinaryPluginStore.instance;
    final info = await store.infoOf(widget.pluginId);
    // OpenList/filebrowser 要写手机根目录：打开前查所有
    // 文件访问权限，未授先引导授权页，不等启动失败猜。
    if (info != null && info.needsAllFilesAccess) {
      final granted = await PublicFolder.hasAllFilesAccess();
      if (!mounted) return;
      if (!granted) {
        setState(() {
          _needsAllFiles = true;
          _configPaths = info.configPaths;
          _port = info.port;
          _declaredPort = info.manifestPort;
        });
        return;
      }
    }
    final ok = await store.ensureRunning(widget.pluginId);
    if (!mounted) return;
    final fresh = await store.infoOf(widget.pluginId) ?? info;
    if (!mounted) return;
    if (!ok || fresh == null) {
      setState(() {
        _error = store.lastError ?? '插件启动失败';
        _port = fresh?.port;
        _declaredPort = fresh?.manifestPort;
        _configPaths = fresh?.configPaths ?? const [];
      });
      return;
    }
    final port = store.actualPortOf(fresh);
    setState(() {
      _info = (homeUrl: fresh.homeUrlForPort(port), port: port);
      _port = port;
      _declaredPort = fresh.manifestPort;
      _configPaths = fresh.configPaths;
      _error = null;
    });
    _showPortNotice(store.lastPortNotice);
    store.lastPortNotice = null;
  }

  void _showPortNotice(String? notice) {
    if (notice == null || notice.isEmpty || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(notice)));
  }

  /// 手动改端口（2026-12-24 群反馈「支持更改端口」）：
  /// 输入新端口落盘并按新端口重拉；可恢复清单默认端口。
  Future<void> _changePort() async {
    final current = _port;
    if (current == null) return;
    final controller = TextEditingController(text: '$current');
    final declared = _declaredPort;
    final chosen = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('更改端口'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '当前端口 $current'
              '${declared != null && declared != current ? '（清单默认 $declared，已改过）' : ''}。'
              '端口被别的服务占用打不开时换一个，改后自动按新端口重启。',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '新端口（1024-65535）',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          if (declared != null && declared != current)
            TextButton(
              onPressed: () => Navigator.of(context).pop(declared),
              child: Text('恢复默认 $declared'),
            ),
          FilledButton(
            onPressed: () {
              final value = int.tryParse(controller.text.trim());
              Navigator.of(context).pop(value);
            },
            child: const Text('保存并重启'),
          ),
        ],
      ),
    );
    if (chosen == null || chosen == current || !mounted) return;
    try {
      if (widget.isServer) {
        await DsServerPluginStore.instance.setPort(widget.pluginId, chosen);
      } else {
        await DsBinaryPluginStore.instance.setPort(widget.pluginId, chosen);
      }
    } on FormatException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
      return;
    }
    if (!mounted) return;
    setState(() {
      _info = null;
      _error = null;
      _port = chosen;
    });
    _load();
  }

  Future<void> _editConfig(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('配置文件还不存在：$path（首次启动后生成）')));
      return;
    }
    final controller = TextEditingController(text: await file.readAsString());
    if (!mounted) return;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(path.split('/').last),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(
            controller: controller,
            maxLines: 20,
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (saved == true) {
      await file.writeAsString(controller.text);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('配置已保存，重启服务后生效')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          if (_port != null)
            TextButton(
              onPressed: _changePort,
              child: Text('端口 $_port', style: const TextStyle(fontSize: 13)),
            ),
          // frp/clash 配置路径明示+编辑入口（改完重启生效）。
          for (final path in _configPaths)
            IconButton(
              icon: const Icon(Icons.settings_outlined),
              tooltip: '编辑配置 $path',
              onPressed: () => _editConfig(path),
            ),
        ],
      ),
      body: _needsAllFiles
          ? _DsErrorBody(
              error:
                  '「${widget.title}」要读写手机根目录，先授予所有文件访问权限再打开。\n'
                  '点下方按钮去系统设置开启，回来点重试。',
              onRetry: () async {
                await PublicFolder.requestAllFilesAccess();
                if (!mounted) return;
                setState(() => _needsAllFiles = false);
                _load();
              },
              retryLabel: '去授权',
            )
          : _error != null
          ? _DsErrorBody(
              error: _error!,
              onRetry: () {
                setState(() => _error = null);
                _load();
              },
              onChangePort: _port == null ? null : _changePort,
            )
          : info == null
          ? const Center(child: CircularProgressIndicator())
          : DsBackendWebView(
              homeUrl: info.homeUrl,
              backendOrigin: 'http://127.0.0.1:${info.port}',
              bridgeId: widget.pluginId,
            ),
    );
  }
}

class _DsErrorBody extends StatelessWidget {
  const _DsErrorBody({
    required this.error,
    required this.onRetry,
    this.retryLabel = '重试',
    this.onChangePort,
  });

  final String error;
  final VoidCallback onRetry;
  final String retryLabel;
  final VoidCallback? onChangePort;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(error, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(onPressed: onRetry, child: Text(retryLabel)),
            if (onChangePort != null) ...[
              const SizedBox(height: 12),
              OutlinedButton(onPressed: onChangePort, child: const Text('改端口')),
            ],
          ],
        ),
      ),
    );
  }
}

/// DS 后端本地页 WebView + 宿主桥（DS 插件页用）。
class DsBackendWebView extends StatefulWidget {
  const DsBackendWebView({
    super.key,
    required this.homeUrl,
    required this.backendOrigin,
    required this.bridgeId,
  });

  final String homeUrl;
  final String backendOrigin;

  /// 桥身份（插件 id），拼原生阅读/播放的书 id 作用域。
  final String bridgeId;

  @override
  State<DsBackendWebView> createState() => _DsBackendWebViewState();
}

class _DsBackendWebViewState extends State<DsBackendWebView> {
  late final WebViewController _controller;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..addJavaScriptChannel(
        'HongmengDsBridge',
        onMessageReceived: (message) => _openVod(message.message),
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) => _controller.runJavaScript(_bridgeScript),
        ),
      )
      ..loadRequest(Uri.parse(widget.homeUrl));
  }

  /// 宿主桥注入：前端点集/点章时现读 window.ds.openVod，
  /// 页加载完注入即可；fm 两口同桥兜底（前端推送阶梯
  /// ds.openVod → fm.vodInline → __vpm.pushVod → fm.play）。
  static const String _bridgeScript = '''
(function () {
  if (window.__hongmengDsBridge) return;
  window.__hongmengDsBridge = true;
  var push = function (payload) {
    try {
      HongmengDsBridge.postMessage(
        typeof payload === 'string' ? payload : JSON.stringify(payload));
    } catch (e) {}
    return true;
  };
  window.ds = window.ds || {};
  window.ds.openVod = push;
  window.fm = window.fm || {};
  if (typeof window.fm.vodInline !== 'function') window.fm.vodInline = push;
  if (typeof window.fm.play !== 'function') window.fm.play = push;
})();
''';

  Future<void> _openVod(String raw) async {
    final payload = parseDsVodPayload(raw);
    if (payload == null || !mounted) return;
    final chapters = <Chapter>[
      for (final ep in payload.episodes)
        Chapter(itemId: ep.url, title: ep.name, volumeName: ''),
    ];
    final bookId = 'ds:${widget.bridgeId}:${payload.vodId}';
    final title = payload.title.isEmpty ? payload.playFrom : payload.title;
    final origin = widget.backendOrigin;
    final page = switch (payload.kind) {
      DsVodKind.novel => ReaderPage(
        bookId: bookId,
        title: title,
        cover: payload.cover,
        chapters: chapters,
        startIndex: payload.startIndex,
        localOnly: true,
        chapterLoader: (chapter) async =>
            (await fetchDsChapter(origin, chapter.itemId)).text,
        shelfItem: MediaItem(
          id: bookId,
          title: title,
          cover: payload.cover,
          author: '',
          badge: payload.playFrom,
          ep: '',
          kind: 'book',
          source: 'ds:${widget.bridgeId}',
          seriesId: payload.vodId,
        ),
      ),
      DsVodKind.comic => ComicReaderPage(
        bookId: bookId,
        title: title,
        cover: payload.cover,
        chapters: chapters,
        startIndex: payload.startIndex,
        chapterLoader: (chapter) async {
          final content = await fetchDsChapter(origin, chapter.itemId);
          return [for (final url in content.images) ComicImage(url: url)];
        },
        shelfItem: MediaItem(
          id: bookId,
          title: title,
          cover: payload.cover,
          author: '',
          badge: payload.playFrom,
          ep: '',
          kind: 'manga',
          source: 'ds:${widget.bridgeId}',
          seriesId: payload.vodId,
        ),
      ),
      DsVodKind.audio => ListenModePage(
        seriesTitle: title,
        coverUrl: payload.cover,
        episodes: chapters,
        initialIndex: payload.startIndex,
        historyId: bookId,
        resolveSource: (chapter) async => EpisodeSource(chapter.itemId),
      ),
      DsVodKind.video => PlayerPage(
        bookId: bookId,
        title: title,
        cover: payload.cover,
        eps: chapters,
        startIndex: payload.startIndex,
        contentLoader: (chapter) async => {'video_url': chapter.itemId},
      ),
    };
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  @override
  Widget build(BuildContext context) => WebViewWidget(controller: _controller);
}
