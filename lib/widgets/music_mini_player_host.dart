// 音乐迷你播放器全局宿主（用户 2026-12-23 20:07 令
// 「音乐播放支持迷你播放器不管在哪个界面都可以播放」、
// 20:08 续令「退出音乐模块没有停止音乐就要播放」）：
//
// 挂在 MaterialApp builder 最外层（Navigator 之上），所以
// 迷你条在任何界面都在。vpm 音乐模块的 PlatformView 归
// 这里保活：展开时全屏盖住界面，收起时整幅移出屏幕外
// （不销毁、不改尺寸，模块页不 destroy，音乐照播），
// 底部留一条迷你条——点条回模块，播放/暂停/下一首走
// 原生媒体键（模块播放器若注册了 MediaSession/音频焦点
// 即生效），关闭钮才真停真关模块。
//
// 模块推给壳的 play{url,title} 也归这里收（此前模块页收，
// 页一退就没人收）：音频链进壳迷你音频（逛哪都不停），
// 视频链进全页播放器；closePage（唱KTV 的 X）改收起成
// 迷你条不停播，并请模块页路由自己退栈。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/media_item.dart';
import '../pages/player_page.dart';
import '../services/music_mini_player.dart';
import '../services/actress_plugin_host.dart'
    show VpmPlayRequest, actressPlayLineUrl;
import '../services/midnight_gate.dart';
import '../services/module_role.dart';
import '../services/vpm_module.dart';

/// 首页之上路由观察：推详情/播放/弹窗时挂起内嵌模块
/// 视图（移出屏幕外不停播），退回首页恢复。模块视图
/// 永驻宿主层在 Navigator 之上，不挂起会盖住新页。
class MusicInlineRouteObserver extends NavigatorObserver {
  final List<Route<dynamic>> _stack = [];

  void _sync() {
    MusicMiniPlayerController.instance.setRouteState(
      suspended: _stack.length > 1,
      popupOnTop: _stack.isNotEmpty && _stack.last is PopupRoute,
    );
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.add(route);
    _sync();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    _sync();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    _sync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _stack.indexOf(oldRoute);
    if (index >= 0) _stack.removeAt(index);
    if (newRoute != null) {
      _stack.insert(index >= 0 ? index : _stack.length, newRoute);
    }
    _sync();
  }
}

class MusicMiniPlayerHost extends StatefulWidget {
  const MusicMiniPlayerHost({
    super.key,
    required this.child,
    required this.navigatorKey,
    this.controller,
  });

  final Widget child;
  final GlobalKey<NavigatorState> navigatorKey;

  /// 测试注入；缺省走单例。
  final MusicMiniPlayerController? controller;

  @override
  State<MusicMiniPlayerHost> createState() => _MusicMiniPlayerHostState();
}

class _MusicMiniPlayerHostState extends State<MusicMiniPlayerHost> {
  static const MethodChannel _channel = MethodChannel(kVpmModuleChannel);

  MusicMiniPlayerController get _c =>
      widget.controller ?? MusicMiniPlayerController.instance;

  /// 模块内是否在出声（原生 isMusicActive 轮询）；旧 dex
  /// 没这口时回落 true（收起即假设在播，图标不误导成暂停
  /// 待播）。只影响迷你条图标，不挡控制。
  bool _modulePlaying = true;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _c.hostAttached = true;
    _c.addListener(_onController);
    // 通道统一分发（批1）：play/closePage 登记给
    // vpm_module 的唯一 handler，不再各设一份互相覆盖。
    registerVpmPlayHandler(_onHostCall);
    _syncPolling();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    registerVpmPlayHandler(null);
    _c.removeListener(_onController);
    _c.hostAttached = false;
    super.dispose();
  }

  void _onController() {
    _syncPolling();
    if (mounted) setState(() {});
  }

  void _syncPolling() {
    final want = _c.miniVisible && _c.hasModule && !_c.hasShellMedia;
    if (want && _pollTimer == null) {
      _pollMusicActive();
      _pollTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _pollMusicActive(),
      );
    } else if (!want && _pollTimer != null) {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  Future<void> _pollMusicActive() async {
    try {
      final active = await _channel
          .invokeMethod<bool>('musicActive')
          .timeout(const Duration(seconds: 2));
      if (mounted && active != null && active != _modulePlaying) {
        setState(() => _modulePlaying = active);
      }
    } catch (_) {
      // 旧 dex 无此口：保持假设在播，不刷错误。
    }
  }

  Future<void> _mediaKey(String action) async {
    try {
      await _channel
          .invokeMethod<bool>('mediaKey', {'action': action})
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    // 媒体键生效有延迟，稍后回读出声状态刷图标。
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 600), _pollMusicActive),
    );
  }

  /// native->Dart：模块推播 / 页内关闭。
  Future<dynamic> _onHostCall(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return null;
    final moduleId = '${args['moduleId'] ?? ''}'.trim();
    if (moduleId.isNotEmpty && _c.hasModule && moduleId != _c.moduleId) {
      return null;
    }
    if (call.method == 'closePage') {
      // 退出模块不停播：收起成迷你条，模块页路由退栈。
      // 只收起：模块页路由监听到收起后自己退栈，不在这里
      // 盲 pop（栈顶未必是模块页）。
      _c.minimize();
      return true;
    }
    if (call.method != 'play') return null;
    // play 契约扩容（批1）：多线路/headers/cover/bookId/
    // 起播位置；旧单 url+标题解析成单线，旧模块不回归。
    // http 明文链升 https，否则播放器回 2007 等不到首帧。
    final request = VpmPlayRequest.parse(Map<String, dynamic>.from(args));
    final url = request.firstUrl;
    if (url.isEmpty) return null;
    final title = request.title.isEmpty ? _c.moduleTitle : request.title;
    final cover = request.cover;
    if (request.lines.length == 1 &&
        MusicMiniPlayerController.isAudioUrl(url)) {
      // 音频进迷你条：收起模块，逛任何界面照播。
      _c.minimize();
      try {
        await _c.playShellMedia(url: url, title: title, cover: cover);
        return true;
      } catch (_) {
        // 迷你起播失败回落全页播放，不让歌无声消失。
      }
    }
    final nav = widget.navigatorKey.currentState;
    if (nav == null) return null;
    // 视频链进全页播放器前先收起模块成迷你条，免得展开/
    // 内嵌的宿主层盖住播放页。
    _c.minimize();
    final effectiveModuleId = _c.moduleId ?? moduleId;
    final bookId = request.bookId.isNotEmpty
        ? request.bookId
        : 'vpm:$effectiveModuleId:$url';
    await nav.push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          bookId: bookId,
          title: title,
          cover: cover,
          // 多线路成集表：线路名即集名，用户可手动换线；
          // 其余线路同时作 variants，起播失败播放器自动
          // 换下一条（失败回调另通知插件 onPlayFailed）。
          eps: [
            for (var i = 0; i < request.lines.length; i++)
              Chapter(
                itemId: '$i',
                title: request.lines[i].label,
                volumeName: '',
              ),
          ],
          startIndex: request.startIndex,
          startPosition: request.startPositionMs > 0
              ? Duration(milliseconds: request.startPositionMs)
              : null,
          onSourceFailed: (chapter) {
            final index = int.tryParse(chapter.itemId) ?? 0;
            unawaited(
              _channel
                  .invokeMethod<bool>('playFailed', {
                    'moduleId': effectiveModuleId,
                    'bookId': bookId,
                    'lineIndex': index,
                    'url': index < request.lines.length
                        ? request.lines[index].url
                        : '',
                  })
                  .catchError((_) => false),
            );
          },
          contentLoader: (chapter) async {
            final index = (int.tryParse(chapter.itemId) ?? 0).clamp(
              0,
              request.lines.length - 1,
            );
            final line = request.lines[index];
            // headers 经本地代理带上（prepCrossPlayUrl 同
            // 演员库详情口径），不裸链触发机器人拦截。
            final playUrl = await actressPlayLineUrl(line);
            return {
              'video_url': playUrl,
              'headers': line.headers,
              'original_url': line.url,
              'variants': [
                for (var i = 0; i < request.lines.length; i++)
                  if (i != index)
                    {
                      'name': request.lines[i].label,
                      'url': await actressPlayLineUrl(request.lines[i]),
                    },
              ],
            };
          },
        ),
      ),
    );
    return true;
  }

  void _expandModule() {
    final id = _c.moduleId;
    if (id == null) return;
    // vpm 核心模块区（用户 2026-12-23 21:20 令）：迷你条
    // 点开也回首页「模块」档内嵌展开，不推模块页。
    _c.requestInlineTab(id, _c.moduleTitle);
  }

  Future<void> _expandShellMedia() async {
    final url = _c.shellUrl;
    if (url == null) return;
    final title = _c.shellTitle;
    final cover = _c.shellCover;
    final position = _c.shellPosition;
    final nav = widget.navigatorKey.currentState;
    await _c.stopShellMedia();
    if (nav == null) return;
    await nav.push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          bookId: 'vpm-mini:$url',
          title: title,
          cover: cover,
          eps: [Chapter(itemId: url, title: title, volumeName: '')],
          startIndex: 0,
          startPosition: position,
          contentLoader: (chapter) async => {'video_url': chapter.itemId},
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    // 模块视图永驻全局宿主一处，只改摆放位置，绝不在
    // 首页内容区与宿主之间搬家：两处重建不在同一帧时
    // GlobalKey 旧视图会先卸载，AndroidView dispose
    // destroy 模块页，MusicK 返回影视就停播（用户
    // 2026-12-23 21:56 报）。展开=全屏；内嵌=摆进首页
    // 核心模块区量好的内容槽矩形；收起=整幅移出屏幕外
    // 成迷你条。三态同一视图不卸载、不重建，音乐照播。
    final inlineRect = _c.inline && !_c.inlineRouteSuspended
        ? _c.inlineRect
        : null;
    final inlineVisible =
        inlineRect != null && inlineRect.width > 0 && inlineRect.height > 0;
    final visible = _c.expanded || inlineVisible;
    final rect = _c.expanded
        ? Rect.fromLTWH(0, 0, size.width, size.height)
        : inlineVisible
        ? inlineRect
        : Rect.fromLTWH(0, 0, size.width, size.height);
    return Stack(
      children: [
        widget.child,
        if (_c.hasModule)
          Positioned(
            left: rect.left,
            top: rect.top,
            width: rect.width,
            height: rect.height,
            child: Transform.translate(
              offset: visible ? Offset.zero : Offset(0, size.height),
              child: IgnorePointer(
                ignoring: !visible,
                child: MusicModuleKeptView(
                  key: musicModuleKeptViewKey,
                  moduleId: _c.moduleId!,
                  title: _c.moduleTitle,
                  controller: _c,
                ),
              ),
            ),
          ),
        if (_c.miniVisible)
          Positioned(
            left: 12,
            right: 12,
            bottom: MediaQuery.paddingOf(context).bottom + 84,
            child: _MiniBar(
              controller: _c,
              modulePlaying: _modulePlaying,
              onExpand: _c.hasShellMedia ? _expandShellMedia : _expandModule,
              onToggle: _c.hasShellMedia
                  ? () => unawaited(_c.toggleShellMedia())
                  : () => unawaited(_mediaKey('playPause')),
              onNext: _c.hasShellMedia
                  ? null
                  : () => unawaited(_mediaKey('next')),
              onClose: () => unawaited(
                _c.hasShellMedia ? _c.stopShellMedia() : _c.closeModule(),
              ),
            ),
          ),
      ],
    );
  }
}

/// 保活的模块视图本体：装载逻辑同旧模块页（查已装、验
/// 宿主、摆 AndroidView），但生命周期归全局宿主，退出
/// 模块页不销毁它。
/// 保活视图的 GlobalKey：视图永驻全局宿主，只改位置
/// 不搬家，State/PlatformView 不重建，播放不中断。
final GlobalKey musicModuleKeptViewKey = GlobalKey(debugLabel: 'vpm-kept-view');

class MusicModuleKeptView extends StatefulWidget {
  const MusicModuleKeptView({
    super.key,
    required this.moduleId,
    required this.title,
    required this.controller,
  });

  final String moduleId;
  final String title;
  final MusicMiniPlayerController controller;

  @override
  State<MusicModuleKeptView> createState() => _MusicModuleKeptViewState();
}

class _MusicModuleKeptViewState extends State<MusicModuleKeptView> {
  VpmModuleInfo? _info;
  String? _dexPath;
  String? _dataDir;
  String? _error;
  int _viewGeneration = 0;

  @override
  void initState() {
    super.initState();
    VpmModuleStore.instance.installedRevision.addListener(_onInstalledRevision);
    _load();
  }

  @override
  void dispose() {
    VpmModuleStore.instance.installedRevision.removeListener(
      _onInstalledRevision,
    );
    super.dispose();
  }

  /// 同模块被重装（坏 dex 自动修复重装、市场覆盖更新）：
  /// 旧 AndroidView 已是报错页/旧入口，装好后必须换代
  /// 重建，不然 dex 修好了界面还停在「打开失败」
  /// （用户 2026-12-24 01:23 截图）。
  void _onInstalledRevision() {
    final change = VpmModuleStore.instance.lastInstalledChange.value;
    if (change == null ||
        change.moduleId != widget.moduleId ||
        !change.installed ||
        !mounted) {
      return;
    }
    setState(() {
      _info = null;
      _error = null;
      _viewGeneration++;
    });
    _load();
  }

  @override
  void didUpdateWidget(MusicModuleKeptView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 页签里切换 vpm 模块：同一保活位换模块重装载。
    if (oldWidget.moduleId != widget.moduleId) {
      _info = null;
      _error = null;
      _load();
    }
  }

  Future<void> _load() async {
    if (!Platform.isAndroid) {
      setState(() => _error = '音乐模块只能在安卓上打开，本机暂时用不了');
      return;
    }
    final store = VpmModuleStore.instance;
    // 打开前先修复 dex：唱KTV 与内置资产比对重装/清
    // dex-opt，其余模块 dex 损坏从原包重装。07:18 截图
    // 同错还在，是旧宿主+旧 oat 没被清；这里保证每次
    // 打开前落盘 dex 与缓存都是新口径，宿主再内存兜底。
    if (widget.moduleId == kKtvModuleId) {
      await store.ensureBuiltinKtvModule();
    } else {
      await store.repairModuleDex(widget.moduleId);
    }
    if (!mounted) return;
    final info = await store.infoOf(widget.moduleId);
    if (!mounted) return;
    if (info == null) {
      setState(() => _error = '「${widget.title}」还没安装，先到插件市场安装后再打开');
      return;
    }
    if (!await vpmHostAvailable()) {
      if (!mounted) return;
      setState(() => _error = '音乐模块宿主没加载上，已清旧缓存，完全退出软件重开后再打开「${info.name}」');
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

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final immersive = info?.immersive ?? false;
    final Widget body;
    if (_error != null) {
      body = ColoredBox(
        color: Colors.black,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white),
                ),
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
        ),
      );
    } else if (info == null) {
      body = const ColoredBox(
        color: Colors.black,
        child: Center(child: CircularProgressIndicator()),
      );
    } else {
      body = AndroidView(
        key: ValueKey('vpm-${info.id}-$_viewGeneration'),
        viewType: kVpmModuleViewType,
        creationParams: <String, dynamic>{
          'moduleId': info.id,
          'dexPath': _dexPath,
          'entry': info.entry,
          'route': info.openRoute,
          'dataDir': _dataDir,
          'lifecycle': info.lifecycle,
          'sdk': info.sdk,
          'versionCode': info.versionCode,
          'moduleName': info.name,
        },
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: widget.controller.setViewId,
      );
    }
    // 音乐模块一律不摆壳顶栏（用户 2026-12-23 20:57 令
    // 「顶部 musi 删除标题返回按钮通过手机触屏返回即可
    // 按钮不要，空白区域删除下面的往上移」）：标题/返回钮
    // 与顶部空白全删，模块界面整页上移到屏顶；返回走
    // 手机手势/系统返回，由占位路由 VpmModulePage 承接
    // （先问模块消费子页、没消费收起成迷你条不停播）。
    // 不再按清单 immersive 分档——旧装模块信息可能没带
    // navigation，照样摆顶栏与模块自家界面重复。
    return Scaffold(
      backgroundColor: immersive ? const Color(0xFFA8C4EA) : Colors.black,
      body: body,
    );
  }
}

class _MiniBar extends StatelessWidget {
  const _MiniBar({
    required this.controller,
    required this.modulePlaying,
    required this.onExpand,
    required this.onToggle,
    required this.onNext,
    required this.onClose,
  });

  final MusicMiniPlayerController controller;
  final bool modulePlaying;
  final VoidCallback onExpand;
  final VoidCallback onToggle;
  final VoidCallback? onNext;
  final VoidCallback onClose;

  static String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final shell = controller.hasShellMedia;
    final playing = shell ? controller.shellPlaying : modulePlaying;
    final title = shell
        ? controller.shellTitle
        : '${controller.moduleTitle} · 音乐播放中';
    final progress = shell && controller.shellDuration > Duration.zero
        ? (controller.shellPosition.inMilliseconds /
                  controller.shellDuration.inMilliseconds)
              .clamp(0.0, 1.0)
        : null;
    return Material(
      elevation: 8,
      borderRadius: BorderRadius.circular(16),
      color: const Color(0xF21C1C28),
      child: InkWell(
        key: const ValueKey('music-mini-bar'),
        borderRadius: BorderRadius.circular(16),
        onTap: onExpand,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      gradient: const LinearGradient(
                        colors: [Color(0xFFFF5E8A), Color(0xFF8A5CFF)],
                      ),
                    ),
                    child: shell && controller.shellCover.isNotEmpty
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.network(
                              controller.shellCover,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => const Icon(
                                Icons.music_note,
                                color: Colors.white,
                              ),
                            ),
                          )
                        : const Icon(Icons.music_note, color: Colors.white),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          shell
                              ? '${_fmt(controller.shellPosition)} / '
                                    '${_fmt(controller.shellDuration)}'
                              : '点开回音乐模块',
                          maxLines: 1,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('music-mini-toggle'),
                    icon: Icon(
                      playing ? Icons.pause : Icons.play_arrow,
                      color: Colors.white,
                    ),
                    onPressed: onToggle,
                  ),
                  if (onNext != null)
                    IconButton(
                      key: const ValueKey('music-mini-next'),
                      icon: const Icon(Icons.skip_next, color: Colors.white),
                      onPressed: onNext,
                    ),
                  IconButton(
                    key: const ValueKey('music-mini-close'),
                    icon: const Icon(Icons.close, color: Colors.white70),
                    onPressed: onClose,
                  ),
                ],
              ),
            ),
            if (progress != null)
              ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(16),
                ),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 3,
                  backgroundColor: Colors.white24,
                  valueColor: const AlwaysStoppedAnimation(Color(0xFFFF5E8A)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 核心模块区内容槽：只量自己在屏幕上的矩形回填给
/// 控制器，宿主据此把永驻的模块视图摆进来。槽本身
/// 不挂 PlatformView，分类切走槽消失也不销毁模块页。
class _InlineModuleSlot extends StatefulWidget {
  const _InlineModuleSlot({required this.controller});

  final MusicMiniPlayerController controller;

  @override
  State<_InlineModuleSlot> createState() => _InlineModuleSlotState();
}

class _InlineModuleSlotState extends State<_InlineModuleSlot> {
  final GlobalKey _slotKey = GlobalKey(debugLabel: 'vpm-inline-slot');
  bool _measureQueued = false;

  void _queueMeasure() {
    if (_measureQueued) return;
    _measureQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureQueued = false;
      if (!mounted) return;
      final box = _slotKey.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) return;
      final origin = box.localToGlobal(Offset.zero);
      widget.controller.setInlineRect(origin & box.size);
    });
  }

  @override
  Widget build(BuildContext context) {
    _queueMeasure();
    return NotificationListener<ScrollNotification>(
      onNotification: (_) {
        _queueMeasure();
        return false;
      },
      child: SizeChangedLayoutNotifier(
        child: NotificationListener<SizeChangedLayoutNotification>(
          onNotification: (_) {
            _queueMeasure();
            return false;
          },
          child: ColoredBox(
            key: _slotKey,
            color: Colors.black,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
  }
}

/// 首页 vpm 核心模块区（用户 2026-12-23 21:20 令
/// 「vpm 当做核心模块区域」）：所有已装 vpm 模块不分
/// 音乐/其它类别，统一常驻顶部分类「模块」档，直接在
/// 首页内容区内嵌展开，顶栏分类条照常在上方；装了多个
/// 时顶部一排模块切换钮，点谁内嵌谁；装/卸即时刷新，
/// 当前模块被卸自动切到剩余模块。切走顶部分类由首页
/// 收起成迷你条保活不停播。系统返回先问模块消费子页，
/// 没消费回「推荐」档并收起。
class CoreModuleAreaView extends StatefulWidget {
  const CoreModuleAreaView({super.key, required this.onLeaveTab});

  /// 返回没被模块消费时回到的动作（首页切回推荐档）。
  final VoidCallback onLeaveTab;

  @override
  State<CoreModuleAreaView> createState() => _CoreModuleAreaViewState();
}

class _CoreModuleAreaViewState extends State<CoreModuleAreaView> {
  static const MethodChannel _channel = MethodChannel(kVpmModuleChannel);
  final MusicMiniPlayerController _c = MusicMiniPlayerController.instance;
  List<VpmModuleInfo> _modules = const [];
  bool _loaded = false;
  bool _backAsking = false;
  bool _loading = false;
  bool _reloadQueued = false;

  @override
  void initState() {
    super.initState();
    _c.addListener(_onController);
    // 核心模块区装/卸即时刷新：市场装好/卸掉 vpm 不用
    // 重进模块档，切换钮与当前模块当场跟上。
    VpmModuleStore.instance.installedRevision.addListener(_onInstalledChanged);
    // 成人门三面过滤（批1）：门关时成人模块不进模块区，
    // 开关切换即时重扫。
    MidnightGate.activated.addListener(_onInstalledChanged);
    unawaited(MidnightGate.ensureLoaded());
    _loadModules();
  }

  @override
  void dispose() {
    _c.removeListener(_onController);
    VpmModuleStore.instance.installedRevision.removeListener(
      _onInstalledChanged,
    );
    MidnightGate.activated.removeListener(_onInstalledChanged);
    super.dispose();
  }

  void _onController() {
    if (mounted) setState(() {});
  }

  void _onInstalledChanged() => _loadModules();

  Future<void> _loadModules() async {
    if (_loading) {
      _reloadQueued = true;
      return;
    }
    _loading = true;
    try {
      do {
        _reloadQueued = false;
        try {
          // 唱KTV 合并内置：没装先自动装，核心模块区打开
          // 即有模块；其余 vpm 装了同样进这一区。
          await VpmModuleStore.instance.ensureBuiltinKtvModule();
          await MidnightGate.ensureLoaded();
          final installedAll = await VpmModuleStore.instance.installed();
          // 成人门关：成人模块（演员库插件）不进模块区
          // 切换钮，也不自动内嵌打开。
          final installed = {
            for (final e in installedAll.entries)
              // 演员库插件给 Koreplay 用，鸿蒙视界模块区不露
              // 入口（已装存量也隐藏）；成人门过滤照旧。
              if (!isActressPluginModuleId(e.key) &&
                  (!e.value.isAdultModule || MidnightGate.activated.value))
                e.key: e.value,
          };
          if (!mounted) return;
          const knownOrder = [kKtvModuleId, 'org.jmwpower.musick'];
          final modules = installed.values.toList()
            ..sort((a, b) {
              final ai = knownOrder.indexOf(a.id);
              final bi = knownOrder.indexOf(b.id);
              if (ai >= 0 || bi >= 0) {
                return (ai < 0 ? 99 : ai).compareTo(bi < 0 ? 99 : bi);
              }
              // 非音乐模块按角色排：内容、工具、系统引擎
              // 各归各，不全当音乐模块混排。
              final rank =
                  moduleRoleSortRank(
                    moduleRoleFor(id: a.id, name: a.name),
                  ).compareTo(
                    moduleRoleSortRank(moduleRoleFor(id: b.id, name: b.name)),
                  );
              return rank != 0 ? rank : a.name.compareTo(b.name);
            });
          setState(() {
            _modules = modules;
            _loaded = true;
          });
          final currentInstalled = modules.any((m) => m.id == _c.moduleId);
          if (modules.isEmpty) {
            // 当前模块被卸且区里没剩模块：清保活状态，
            // 不留指向已删模块的迷你条。
            if (_c.hasModule) unawaited(_c.closeModule());
          } else if (!_c.inline || !currentInstalled) {
            // 进核心模块区自动内嵌打开：已保活的模块优先
            // （播放不中断），否则唱KTV，再否则第一个已装
            // vpm；当前模块刚被卸则切到剩余模块。
            final pick = modules.firstWhere(
              (m) => m.id == _c.moduleId,
              orElse: () => modules.firstWhere(
                (m) => m.id == kKtvModuleId,
                orElse: () => modules.first,
              ),
            );
            _c.openInline(pick.id, pick.name);
          }
        } catch (_) {
          if (mounted) setState(() => _loaded = true);
        }
      } while (_reloadQueued && mounted);
    } finally {
      _loading = false;
    }
  }

  Future<void> _handleBack() async {
    if (_backAsking) return;
    _backAsking = true;
    var consumed = false;
    final viewId = _c.viewId;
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
    if (!consumed) {
      _c.leaveInline();
      widget.onLeaveTab();
    }
  }

  @override
  Widget build(BuildContext context) {
    final Widget body;
    if (!_loaded) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_modules.isEmpty) {
      body = const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            '核心模块区还没有 vpm 模块\n到插件市场安装后，这里直接打开，不用跳转页面',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white),
          ),
        ),
      );
    } else if (!_c.inline || !_c.hasModule) {
      body = Center(
        child: FilledButton(
          key: const ValueKey('core-module-open'),
          onPressed: () {
            final pick = _modules.firstWhere(
              (m) => m.id == _c.moduleId,
              orElse: () => _modules.first,
            );
            _c.openInline(pick.id, pick.name);
          },
          child: const Text('打开模块'),
        ),
      );
    } else {
      // 内容区只留量位置的占位槽，模块视图本体永驻全局
      // 宿主摆进这个矩形。切回影视/点播时占位槽随首页
      // 分类切换消失，但视图不卸载，只移出屏幕外收成
      // 迷你条，MusicK 不停播。
      body = _InlineModuleSlot(controller: _c);
    }
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack();
      },
      child: Column(
        key: const ValueKey('core-module-area'),
        children: [
          if (_modules.length > 1)
            SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                itemCount: _modules.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, i) {
                  final m = _modules[i];
                  final selected = _c.inline && _c.moduleId == m.id;
                  final role = moduleRoleFor(id: m.id, name: m.name);
                  return ChoiceChip(
                    key: ValueKey('core-module-${m.id}'),
                    label: Text(
                      role.isMusic ? m.name : '${m.name} · ${role.category}',
                    ),
                    selected: selected,
                    onSelected: (_) => _c.openInline(m.id, m.name),
                  );
                },
              ),
            ),
          Expanded(child: body),
        ],
      ),
    );
  }
}
