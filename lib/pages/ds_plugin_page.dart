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
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/chapter_media.dart';
import '../models/media_item.dart';
import '../services/ds_binary_plugin.dart';
import '../services/ds_server_plugin.dart';
import '../services/ds_vod_payload.dart';
import '../services/episode_source_cache.dart';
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

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.isServer) {
      final store = DsServerPluginStore.instance;
      final info = await store.infoOf(widget.pluginId);
      final ok = await store.ensureRunning(widget.pluginId);
      if (!mounted) return;
      if (!ok || info == null) {
        setState(() => _error = store.lastError ?? '服务启动失败');
        return;
      }
      setState(() {
        _info = (homeUrl: info.homeUrl, port: info.port);
        _error = null;
      });
      return;
    }
    final store = DsBinaryPluginStore.instance;
    final info = await store.infoOf(widget.pluginId);
    final ok = await store.ensureRunning(widget.pluginId);
    if (!mounted) return;
    if (!ok || info == null) {
      setState(() => _error = store.lastError ?? '插件启动失败');
      return;
    }
    setState(() {
      _info = (homeUrl: info.homeUrl, port: info.port);
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: Text(widget.title)),
      body: _error != null
          ? _DsErrorBody(
              error: _error!,
              onRetry: () {
                setState(() => _error = null);
                _load();
              },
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
  const _DsErrorBody({required this.error, required this.onRetry});

  final String error;
  final VoidCallback onRetry;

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
            FilledButton(onPressed: onRetry, child: const Text('重试')),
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
