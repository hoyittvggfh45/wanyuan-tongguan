import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/player_display_preferences.dart';

/// 所有区域共用的画面档位面（用户 2026-12-19 令：短剧/演员库/
/// 网盘多媒体都要、所有区域播放视频可以拉伸播放、播放器有触控）。
///
/// 三档共用全局 [PlayerDisplayPreferences.modeNotifier]，一处切档
/// 处处生效：完整画面保比例留黑边、等比铺满放大裁切、拉伸铺满
/// 不按比例拉满舞台。[aspectRatio] 是显示比例（旋转 90/270 已
/// 宽高互换），[quarterTurns] 叠加旋转修正。
class DisplayModeVideoSurface extends StatelessWidget {
  const DisplayModeVideoSurface({
    super.key,
    required this.aspectRatio,
    required this.child,
    this.quarterTurns = 0,
  });

  final double aspectRatio;
  final int quarterTurns;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    unawaited(PlayerDisplayPreferences.ensureLoaded());
    return ValueListenableBuilder<PlayerDisplayMode>(
      valueListenable: PlayerDisplayPreferences.modeNotifier,
      builder: (context, mode, _) {
        final video = RotatedBox(quarterTurns: quarterTurns, child: child);
        if (mode == PlayerDisplayMode.fill) {
          // 拉伸铺满：画面恒等于舞台，横竖都拉满。
          return SizedBox.expand(child: video);
        }
        return LayoutBuilder(
          builder: (context, constraints) {
            final stage = Size(constraints.maxWidth, constraints.maxHeight);
            final aspect = aspectRatio > 0 ? aspectRatio : 16 / 9;
            final scale = mode == PlayerDisplayMode.zoom
                ? math.max(stage.width / aspect, stage.height)
                : math.min(stage.width / aspect, stage.height);
            return ClipRect(
              child: Center(
                child: SizedBox(
                  width: aspect * scale,
                  height: scale,
                  child: video,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 触控画面钮：点按循环完整/铺满/拉伸，文案显当前档。
class DisplayModeCycleButton extends StatelessWidget {
  const DisplayModeCycleButton({super.key, this.buttonKey});

  final Key? buttonKey;

  @override
  Widget build(BuildContext context) {
    unawaited(PlayerDisplayPreferences.ensureLoaded());
    return ValueListenableBuilder<PlayerDisplayMode>(
      valueListenable: PlayerDisplayPreferences.modeNotifier,
      builder: (context, mode, _) => Material(
        color: Colors.transparent,
        child: InkWell(
          key: buttonKey,
          borderRadius: BorderRadius.circular(10),
          onTap: () {
            HapticFeedback.selectionClick();
            PlayerDisplayPreferences.cycleMode();
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
            child: Text(
              mode.shortLabel,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                shadows: [Shadow(color: Color(0x99000000), blurRadius: 4)],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 双指触控拉伸回调组：外张进拉伸、内收回完整，切档给触感。
/// 挂到各播放器既有手势层的 onScaleUpdate 上，与单指拖动共存。
void handlePinchStretch(ScaleUpdateDetails details) {
  if (details.pointerCount < 2) return;
  if (PlayerDisplayPreferences.applyPinchStretch(details.scale)) {
    HapticFeedback.selectionClick();
  }
}
