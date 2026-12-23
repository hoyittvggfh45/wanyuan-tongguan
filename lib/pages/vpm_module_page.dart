// vpm 音乐模块页（用户 2026-12-23 令适配 MusicBox 这类
// 音乐模块；20:07 续令迷你播放器、20:08 续令退出模块
// 不停播）：模块视图本体归全局宿主 MusicMiniPlayerHost
// 保活（挂在 MaterialApp builder，任何界面都在），本页
// 只是承接系统返回的占位路由——返回先问模块消费子页，
// 没消费就收起成底部迷你条并退栈，音乐照播、视图不
// 销毁；迷你条点开再推本页展开。宿主未挂载（异常路径）
// 时显中文提示，不假活。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/music_mini_player.dart';
import '../services/vpm_module.dart';

class VpmModulePage extends StatefulWidget {
  const VpmModulePage({super.key, required this.moduleId, required this.title});

  final String moduleId;
  final String title;

  @override
  State<VpmModulePage> createState() => _VpmModulePageState();
}

class _VpmModulePageState extends State<VpmModulePage> {
  static const MethodChannel _channel = MethodChannel(kVpmModuleChannel);
  final MusicMiniPlayerController _mini = MusicMiniPlayerController.instance;
  bool _backAsking = false;
  bool _popped = false;

  @override
  void initState() {
    super.initState();
    _mini.addListener(_onMiniChanged);
    // 打开即展开保活视图（同模块复用，不重建、播放不断）。
    _mini.openModule(widget.moduleId, widget.title);
  }

  @override
  void dispose() {
    _mini.removeListener(_onMiniChanged);
    super.dispose();
  }

  /// 宿主侧收起（模块 closePage/音频进迷你条）
  /// 时本路由退栈回原界面；音乐与视图保活不受影响。
  void _onMiniChanged() {
    if (_popped || !mounted) return;
    if (!_mini.expanded && _mini.moduleId == widget.moduleId) {
      _popped = true;
      Navigator.of(context).maybePop();
    }
  }

  /// 返回先问模块：模块内有子页时 back{viewId} 回 true
  /// 消费掉、不收起；没消费才收起成迷你条（不停播）。
  Future<void> _handleBack() async {
    if (_backAsking) return;
    _backAsking = true;
    var consumed = false;
    final viewId = _mini.viewId;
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
    if (!consumed) _mini.minimize();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: _mini.hostAttached
            // 保活视图在宿主层全屏盖住本占位页，正常看不到。
            ? const SizedBox.expand()
            : Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '音乐模块宿主未就绪，等热更新补丁到账或升级到最新整包后再打开「${widget.title}」',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white),
                      ),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () => Navigator.of(context).maybePop(),
                        child: const Text('返回'),
                      ),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}
