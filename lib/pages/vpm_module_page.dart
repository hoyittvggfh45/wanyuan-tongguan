// vpm 音乐模块页（用户 2026-12-23 令适配 MusicBox 这类
// 音乐模块）：原生宿主把模块 dex 的 UI 渲染进 PlatformView
// （viewType=fqapp/vpm_module_page），本页只做三件事——
// 摆视图、把模块推来的 MV（通道 play{url,title}）送进壳
// 播放器、返回键先问模块消费（back{viewId}）再关页。
// 宿主未到本版（ping 不通）或非安卓显中文错误+重试，
// 不摆空视图假活。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/media_item.dart';
import '../services/vpm_module.dart';
import 'player_page.dart';

class VpmModulePage extends StatefulWidget {
  const VpmModulePage({super.key, required this.moduleId, required this.title});

  final String moduleId;
  final String title;

  @override
  State<VpmModulePage> createState() => _VpmModulePageState();
}

class _VpmModulePageState extends State<VpmModulePage> {
  static const MethodChannel _channel = MethodChannel(kVpmModuleChannel);

  VpmModuleInfo? _info;
  String? _dexPath;
  String? _dataDir;
  String? _error;
  int? _viewId;
  bool _backAsking = false;

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler(_onHostCall);
    _load();
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> _load() async {
    if (!Platform.isAndroid) {
      setState(() => _error = '音乐模块只能在安卓上打开，本机暂时用不了');
      return;
    }
    final store = VpmModuleStore.instance;
    final info = await store.infoOf(widget.moduleId);
    if (!mounted) return;
    if (info == null) {
      setState(() => _error = '「${widget.title}」还没安装，先到插件市场安装后再打开');
      return;
    }
    if (!await vpmHostAvailable()) {
      if (!mounted) return;
      setState(() => _error = '本版还没有音乐模块宿主，等热更新补丁到账或升级到最新整包后再打开「${info.name}」');
      return;
    }
    final dexPath = await store.dexPathOf(info.id);
    final dataDir = await store.dataDirOf(info.id);
    if (!mounted) return;
    setState(() {
      _info = info;
      _dexPath = dexPath;
      _dataDir = dataDir;
      _error = null;
    });
  }

  /// native->Dart：模块点 MV 播放推 play{url,title}，
  /// 进壳播放器页内播（同 DS 插件页 PlayerPage 构造）。
  Future<dynamic> _onHostCall(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return null;
    final moduleId = '${args['moduleId'] ?? ''}'.trim();
    if (moduleId.isNotEmpty && moduleId != widget.moduleId) return null;
    // 唱KTV 页内返回钮走 PageHost.back()，根页宿主回
    // closePage 关模块页；子页已在原生页栈弹掉不走到这。
    if (call.method == 'closePage') {
      if (mounted) Navigator.of(context).pop();
      return true;
    }
    if (call.method != 'play') return null;
    // http 明文 MV 链升 https，否则播放器回 2007 等不到首帧。
    final url = vpmPlayableUrl('${args['url'] ?? ''}');
    if (url.isEmpty || !mounted) return null;
    final title = '${args['title'] ?? ''}'.trim().isEmpty
        ? widget.title
        : '${args['title']}'.trim();
    final cover = vpmPlayableUrl('${args['cover'] ?? ''}');
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          bookId: 'vpm:${widget.moduleId}:$url',
          title: title,
          cover: cover,
          eps: [Chapter(itemId: url, title: title, volumeName: '')],
          startIndex: 0,
          contentLoader: (chapter) async => {'video_url': chapter.itemId},
        ),
      ),
    );
    return true;
  }

  /// 返回先问模块：模块内有子页时 back{viewId} 回 true
  /// 消费掉、不关页；没消费（或宿主无应答）才真关页。
  Future<void> _handleBack() async {
    if (_backAsking) return;
    _backAsking = true;
    var consumed = false;
    final viewId = _viewId;
    if (viewId != null) {
      try {
        consumed =
            await _channel
                .invokeMethod<dynamic>('back', {'viewId': viewId})
                .timeout(const Duration(seconds: 2)) ==
            true;
      } catch (_) {
        consumed = false;
      }
    }
    _backAsking = false;
    if (!consumed && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    // 清单 navigation=immersive（MusicK）：壳不摆顶栏，
    // 模块首页整页全屏——用户 2026-12-23 截图「要这个的
    // 界面」（首页/本地/搜索+现在就听+为你推荐+频道，
    // 底部迷你播放器），顶栏压着就不是这个界面。退出走
    // 系统返回（PopScope 先问模块消费）；错误态另摆返回钮。
    final immersive = info?.immersive ?? false;
    final body = _error != null
        ? _VpmErrorBody(
            error: _error!,
            onRetry: () {
              setState(() => _error = null);
              _load();
            },
          )
        : info == null
        ? const Center(child: CircularProgressIndicator())
        : AndroidView(
            viewType: kVpmModuleViewType,
            creationParams: <String, dynamic>{
              'moduleId': info.id,
              'dexPath': _dexPath,
              'entry': info.entry,
              'route': info.openRoute,
              'dataDir': _dataDir,
            },
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: (viewId) => _viewId = viewId,
          );
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        // 沉浸页底色贴模块首页渐变顶色，加载瞬间不闪黑。
        backgroundColor: immersive
            ? const Color(0xFFA8C4EA)
            : Colors.black,
        appBar: immersive ? null : AppBar(title: Text(widget.title)),
        body: immersive && _error != null
            ? Stack(
                children: [
                  Positioned.fill(child: body),
                  SafeArea(
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: IconButton(
                        icon: const Icon(Icons.arrow_back),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ),
                ],
              )
            : body,
      ),
    );
  }
}

class _VpmErrorBody extends StatelessWidget {
  const _VpmErrorBody({required this.error, required this.onRetry});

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
