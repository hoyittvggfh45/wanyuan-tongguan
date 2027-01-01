// 音乐迷你播放器全局状态（用户 2026-12-23 20:07 令
// 「音乐播放支持迷你播放器不管在哪个界面都可以播放」、
// 20:08 续令「退出音乐模块没有停止音乐就要播放」）：
//
// 此前 vpm 音乐模块页一退出，PlatformView 就被销毁、模块页
// destroy，正在播的音乐跟着停；就算没停，别的界面也没有
// 任何控制入口。现在模块视图由全局宿主
// （MusicMiniPlayerHost，挂在 MaterialApp builder 最外层）
// 保活：退出模块页只是收起成底部迷你条，视图移出屏幕外
// 不销毁，音乐照播；迷你条在任何界面都在，点它回模块、
// 播放/暂停走媒体键、关闭钮才真停真关。
//
// 模块推给壳的音频链（play 通道）同样进迷你条：壳自己的
// NativePlayer 纯音频起播，逛任何界面都不停；视频链仍进
// 全页播放器（要画面），不塞进迷你条。
import 'dart:async';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'module_role.dart';
import 'musick_lx_seed.dart';
import 'native_player.dart';
import 'vpm_module.dart';

class MusicMiniPlayerController extends ChangeNotifier {
  MusicMiniPlayerController._();
  static final MusicMiniPlayerController instance =
      MusicMiniPlayerController._();

  /// 测试用独立实例（不碰单例状态）。
  @visibleForTesting
  MusicMiniPlayerController.forTest();

  // ---- 模块保活 ----
  String? moduleId;
  String moduleTitle = '';
  bool expanded = false;

  /// 内嵌在首页核心模块区（顶部分类「模块」档）内容区
  /// 展开（用户 2026-12-23 21:20 令 vpm 当做核心模块
  /// 区域）：视图由首页内容区渲染、顶栏分类条
  /// 照常在上方，不推新页面；切走分类只收起成迷你条，
  /// 视图回全局宿主保活不停播。
  bool inline = false;

  /// 核心模块区内容槽在屏幕上的位置。模块 PlatformView
  /// 永远只挂在全局宿主一处，内嵌时宿主把它摆到这个
  /// 矩形里，切回影视/点播时只移出屏幕外收成迷你条。
  /// 此前靠 GlobalKey 在首页内容区与宿主保活层之间搬家，
  /// 两处重建不在同一帧时旧视图先卸载，AndroidView
  /// dispose 会 destroy 模块页，MusicK 返回影视就停播
  /// （用户 2026-12-23 21:56 报）。永驻一处只改位置，
  /// 不卸载、不重建，播放不断。
  Rect? inlineRect;

  /// 首页之上推了详情/播放/弹窗等路由：内嵌视图先移出
  /// 屏幕外挂起（不卸载、不停播），免得宿主层盖住新页；
  /// 路由退回首页自动恢复内嵌。弹窗在顶时迷你条也先藏，
  /// 不压弹窗按钮。
  bool inlineRouteSuspended = false;
  bool routePopupOnTop = false;

  void setRouteState({required bool suspended, required bool popupOnTop}) {
    if (inlineRouteSuspended == suspended && routePopupOnTop == popupOnTop) {
      return;
    }
    inlineRouteSuspended = suspended;
    routePopupOnTop = popupOnTop;
    notifyListeners();
  }

  /// 「切到首页核心模块区内嵌打开」请求计数（用户
  /// 2026-12-23 21:20 令「vpm 当做核心模块区域」）：
  /// 市场/底栏/迷你条打开任何 vpm 模块都走这里，壳层
  /// 听计数变化切回首页、首页听计数变化选中顶部
  /// 「模块」档，模块在核心模块区内嵌展开，
  /// 全程不推新页面。
  int inlineTabRequest = 0;
  int? viewId;

  /// 全局宿主是否已挂载（main builder 里恒挂；未挂时模块页
  /// 回落旧的页内渲染，不假活）。
  bool hostAttached = false;

  bool get hasModule => moduleId != null && moduleId!.isNotEmpty;

  /// 当前模块是否音乐模块（唱KTV/MusicK）：收起语义分档
  /// （批1）——音乐模块收起成迷你条保活不停播；非音乐
  /// 模块（演员库插件等）收起不留迷你条，单活动视图
  /// 保活在宿主层移出屏幕外，状态不销毁，再打开同模块
  /// 直接恢复原页（不重建 PlatformView）。
  bool get moduleIsMusic =>
      hasModule &&
      moduleRoleFor(id: moduleId!, name: moduleTitle).isMusic;

  /// 打开 MusicK 即播种内置墨澜洛雪音源（2026-12-26
  /// 用户上传 v2.5.0 令内置）：后端随模块打开才起，
  /// 播种轮询等它起来后经导入接口自动导入一次；
  /// 已播种/用户删过不复活（见 musick_lx_seed.dart）。
  void _seedMusicKLx(String id) {
    if (id == kMusicKModuleId) {
      unawaited(ensureMusicKLxSeed(poll: true));
    }
  }

  /// 打开/回到模块：同模块保活视图直接展开（不重建页面、
  /// 播放不中断）；换模块则旧视图随 active 变更被宿主撤下
  /// 销毁、新模块新建。
  void openModule(String id, String title) {
    if (moduleId != id) {
      moduleId = id;
      viewId = null;
    }
    moduleTitle = title;
    expanded = true;
    inline = false;
    _seedMusicKLx(id);
    inlineRect = null;
    notifyListeners();
  }

  /// 在首页核心模块区内容区内嵌打开（不跳转页面）：同模块
  /// 保活视图直接内嵌展开，换模块旧视图撤下新模块新建。
  void openInline(String id, String title) {
    if (moduleId != id) {
      moduleId = id;
      viewId = null;
    }
    moduleTitle = title;
    expanded = false;
    _seedMusicKLx(id);
    if (!inline) inlineRect = null;
    inline = true;
    notifyListeners();
  }

  /// 所有 vpm 模块统一入口：请求切到首页核心模块区内嵌
  /// 打开，不跳转页面（市场已装卡、底栏模块钮、迷你条点开
  /// 全走这里）。
  void requestInlineTab(String id, String title) {
    inlineTabRequest++;
    openInline(id, title);
  }

  /// 离开核心模块区（切到别的顶部分类）：音乐模块内嵌
  /// 收起成迷你条保活不停播；非音乐模块只收起不留迷你
  /// 条，单活动视图保活待恢复（批1收起语义）。
  void leaveInline() {
    if (!inline) return;
    inline = false;
    inlineRect = null;
    notifyListeners();
  }

  /// 首页核心模块区内容槽量好位置后回填。只在位置真变时
  /// 通知，免得滚动/重建把全局宿主刷成循环。
  void setInlineRect(Rect? rect) {
    final old = inlineRect;
    if (old == rect) return;
    if (old != null &&
        rect != null &&
        (old.left - rect.left).abs() < 0.5 &&
        (old.top - rect.top).abs() < 0.5 &&
        (old.width - rect.width).abs() < 0.5 &&
        (old.height - rect.height).abs() < 0.5) {
      return;
    }
    inlineRect = rect;
    notifyListeners();
  }

  /// 退出模块页 = 收起（音乐成迷你条不停播；非音乐不留
  /// 迷你条），视图不销毁、状态可恢复。
  void minimize() {
    if (!expanded && !inline) return;
    expanded = false;
    inline = false;
    inlineRect = null;
    notifyListeners();
  }

  void expand() {
    if (!hasModule || expanded) return;
    expanded = true;
    inline = false;
    inlineRect = null;
    notifyListeners();
  }

  void setViewId(int? id) {
    viewId = id;
  }

  /// 迷你条关闭钮：真停——撤下保活视图（页面销毁）并
  /// close 模块入口（停播放、放资源），迷你条消失。
  Future<void> closeModule() async {
    final id = moduleId;
    moduleId = null;
    moduleTitle = '';
    expanded = false;
    inline = false;
    inlineRect = null;
    viewId = null;
    notifyListeners();
    if (id != null && id.isNotEmpty) {
      await VpmModuleStore.instance.closeModule(id);
    }
  }

  // ---- 壳迷你音频（模块 play 通道推来的音频链）----
  NativePlayer? _shellPlayer;
  String? shellUrl;
  String shellTitle = '';
  String shellCover = '';
  bool shellPlaying = false;
  Duration shellPosition = Duration.zero;
  Duration shellDuration = Duration.zero;
  final List<StreamSubscription<dynamic>> _shellSubs = [];

  bool get hasShellMedia => shellUrl != null && shellUrl!.isNotEmpty;

  /// 音频链判定：常见音频扩展名走迷你条；mp4/m3u8 等视频
  /// 链回全页播放器。查询串不参与判定。
  static bool isAudioUrl(String raw) {
    final path = Uri.tryParse(raw.trim())?.path.toLowerCase() ?? '';
    return const [
      '.mp3',
      '.m4a',
      '.aac',
      '.flac',
      '.ogg',
      '.oga',
      '.wav',
      '.opus',
      '.ape',
      '.wma',
    ].any(path.endsWith);
  }

  /// 迷你条是否该露面：模块已收起，或壳音频在播/暂停待续。
  /// 模块展开全屏时不叠迷你条（模块自带播放界面）。
  bool get miniVisible =>
      !expanded &&
      (!inline || inlineRouteSuspended) &&
      !routePopupOnTop &&
      ((hasModule && moduleIsMusic) || hasShellMedia);

  Future<void> playShellMedia({
    required String url,
    required String title,
    String cover = '',
  }) async {
    await stopShellMedia(notify: false);
    shellUrl = url;
    shellTitle = title;
    shellCover = cover;
    shellPlaying = false;
    shellPosition = Duration.zero;
    shellDuration = Duration.zero;
    notifyListeners();
    final player = NativePlayer(audioOnly: true);
    _shellPlayer = player;
    _shellSubs.addAll([
      player.playingStream.listen((playing) {
        shellPlaying = playing;
        notifyListeners();
      }),
      player.positionStream.listen((position) {
        // 迷你条只显到秒，整秒变化才刷，免得全局重建。
        if (position.inSeconds != shellPosition.inSeconds) {
          shellPosition = position;
          notifyListeners();
        } else {
          shellPosition = position;
        }
      }),
      player.durationStream.listen((duration) {
        shellDuration = duration;
        notifyListeners();
      }),
      player.completedStream.listen((completed) {
        if (completed) {
          shellPlaying = false;
          notifyListeners();
        }
      }),
    ]);
    try {
      await player.create(url, '');
      await player.play();
    } catch (_) {
      // 起播失败不留死条：清掉，调用方按失败回落全页播放。
      await stopShellMedia();
      rethrow;
    }
  }

  Future<void> toggleShellMedia() async {
    final player = _shellPlayer;
    if (player == null) return;
    if (shellPlaying || player.playWhenReady) {
      await player.pause();
    } else {
      await player.play();
    }
  }

  Future<void> stopShellMedia({bool notify = true}) async {
    final player = _shellPlayer;
    _shellPlayer = null;
    shellUrl = null;
    shellTitle = '';
    shellCover = '';
    shellPlaying = false;
    shellPosition = Duration.zero;
    shellDuration = Duration.zero;
    for (final sub in _shellSubs) {
      await sub.cancel();
    }
    _shellSubs.clear();
    await player?.dispose();
    if (notify) notifyListeners();
  }
}
