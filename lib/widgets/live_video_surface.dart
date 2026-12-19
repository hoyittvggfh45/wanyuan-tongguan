import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/native_player.dart';
import '../services/player_display_preferences.dart';

/// 直播画面层（内嵌页与全屏页共用）：完整显示保比例留黑边，
/// 铺满显示按 cover 裁剪填满舞台（竖屏流在横向舞台里不再
/// 只占中间一小条，用户 2026-12-15 截图令「直播是这么点大」）。
/// 两种形态都不拉伸、不压扁：铺满只是把画面等比放大后裁掉
/// 超出舞台的部分。
class LiveVideoSurface extends StatelessWidget {
  const LiveVideoSurface({
    super.key,
    required this.player,
    required this.textureKey,
    this.fill = false,
  });

  final NativePlayer player;
  final Key textureKey;

  /// true=铺满裁剪，false=完整显示（默认，铺满是手动档）。
  final bool fill;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PlayerDisplayMode>(
      valueListenable: PlayerDisplayPreferences.modeNotifier,
      builder: (context, _, _) => _buildSurface(context),
    );
  }

  Widget _buildSurface(BuildContext context) {
    final texture = player.textureId;
    if (texture == null) return const SizedBox.expand();
    final aspect = player.displayAspectRatio;
    final video = RotatedBox(
      quarterTurns: player.videoRotationCorrection ~/ 90,
      child: Texture(key: textureKey, textureId: texture),
    );
    // 全局拉伸档：直播也拉满舞台（用户令所有区域可拉伸）。
    if (PlayerDisplayPreferences.modeNotifier.value == PlayerDisplayMode.fill) {
      return SizedBox.expand(child: video);
    }
    if (!fill || aspect <= 0) {
      return Center(
        child: AspectRatio(aspectRatio: aspect, child: video),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = liveCoverSize(
          Size(constraints.maxWidth, constraints.maxHeight),
          aspect,
        );
        return ClipRect(
          child: Center(
            child: SizedBox(
              width: size.width,
              height: size.height,
              child: video,
            ),
          ),
        );
      },
    );
  }
}

/// 铺满裁剪时画面等比放大后的尺寸：宽高比恒等于视频宽高比，
/// 至少一边与舞台齐平、另一边超出被裁。
Size liveCoverSize(Size stage, double aspect) {
  if (stage.width <= 0 || stage.height <= 0 || aspect <= 0) return stage;
  final width = math.max(stage.width, stage.height * aspect);
  return Size(width, width / aspect);
}

/// 内嵌舞台宽高比：横屏流 16:9；竖屏流把舞台加高（下限
/// 0.85，约 17:20），画面跟着放大近一倍，不再在 16:9 盒子
/// 里只占中间一小条；再高会把下方频道面板挤没，故封顶。
/// 尺寸还没报上来（aspect<=0）时回落 16:9。
double liveStageAspectRatio(double displayAspect) {
  if (displayAspect <= 0) return 16 / 9;
  return displayAspect.clamp(0.85, 16 / 9);
}
