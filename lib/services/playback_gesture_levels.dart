import 'package:flutter/services.dart';

import 'platform_channel.dart';

/// 播放页上下滑手势的设备档位：窗口亮度与媒体音量，都归一化到 0..1。
///
/// 手势本身在 [VideoPlayerChrome] 里识别（分屏视频盒左半 = 亮度、右半 =
/// 音量），这里只负责读写 Android 侧的窗口/音频档位。没有原生桥（桌面、
/// 测试环境未 mock）时全部退化为 null / no-op，界面不会报错。
class PlaybackGestureLevels {
  static const _channel = AppMethodChannel('fqapp/native_player');

  /// 窗口亮度下限：0 等于关屏，手势停在这里。档位换算策略归 Dart
  /// （热更新可改），原生只读写设备原值（原生移出批 2026-12-21）。
  static const brightnessFloor = 0.02;

  static int? _lastVolumeSteps;

  /// 系统亮度原始值按面板量程归一化：标准 0..255，12bit 面板到 4095。
  static double normaliseRawBrightness(int raw) {
    final value = raw < 0 ? 0 : raw;
    final scale = value <= 255
        ? 255.0
        : value <= 1023
        ? 1023.0
        : value <= 2047
        ? 2047.0
        : 4095.0;
    return clampBrightness(value / scale);
  }

  static double clampBrightness(double value) =>
      value.clamp(brightnessFloor, 1.0).toDouble();

  /// 档位下标 → 0..1 百分比。
  static double volumeFraction(int index, int maxIndex) {
    if (maxIndex <= 0) return 0;
    return index.clamp(0, maxIndex) / maxIndex;
  }

  /// 0..1 百分比 → 档位下标（四舍五入，和系统音量面板同一取整）。
  static int volumeIndex(double value, int maxIndex) {
    if (maxIndex <= 0) return 0;
    return (value.clamp(0.0, 1.0) * maxIndex).round();
  }

  /// 读当前档位；拿不到时返回 null。
  ///
  /// `volumeSteps` 是设备的音量档数（本机 160），HUD 用它把连续百分比量化
  /// 成同一档位，避免「显示 37% 实际落在第 59 档」的偏差；老版本原生桥不带
  /// 这个字段时回 0，Dart 侧退化为按百分比显示。
  static Future<({double brightness, double volume, int volumeSteps})?>
  read() async {
    try {
      final value = await _channel.invokeMapMethod<String, dynamic>(
        'gestureLevels',
      );
      final steps = value?['volumeSteps'];
      final volumeSteps = steps is num && steps > 0 ? steps.toInt() : 0;
      if (volumeSteps > 0) _lastVolumeSteps = volumeSteps;
      // 新原生只回原值，换算在 Dart；老原生（151/152 基线）回已换算值，
      // 热补丁先行下发时走老字段兼容。
      final windowBrightness = value?['windowBrightness'];
      final rawBrightness = value?['rawBrightness'];
      final volumeIdx = value?['volumeIndex'];
      final double brightness;
      if (windowBrightness is num && windowBrightness >= 0) {
        brightness = clampBrightness(windowBrightness.toDouble());
      } else if (rawBrightness is num) {
        brightness = normaliseRawBrightness(rawBrightness.toInt());
      } else if (value?['brightness'] is num) {
        brightness = (value!['brightness'] as num)
            .toDouble()
            .clamp(0.0, 1.0)
            .toDouble();
      } else {
        return null;
      }
      final double volume;
      if (volumeIdx is num && volumeSteps > 0) {
        volume = volumeFraction(volumeIdx.toInt(), volumeSteps);
      } else if (value?['volume'] is num) {
        volume = (value!['volume'] as num)
            .toDouble()
            .clamp(0.0, 1.0)
            .toDouble();
      } else {
        return null;
      }
      return (brightness: brightness, volume: volume, volumeSteps: volumeSteps);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 覆盖当前窗口亮度（0..1）。
  static Future<void> setBrightness(double value) =>
      _invokeQuietly('setScreenBrightness', clampBrightness(value));

  /// 还原进入播放页前的窗口亮度。
  static Future<void> resetBrightness() =>
      _invokeQuietly('resetScreenBrightness', null);

  /// 设置媒体音量档位（0..1）。
  static Future<void> setVolume(double value) {
    final steps = _lastVolumeSteps;
    if (steps == null || steps <= 0) {
      return _invokeQuietly('setMediaVolume', value);
    }
    // Dart 先量化到设备档位再下发下标；value 同步给量化后百分比，
    // 老原生只认 value 也落同一档。
    final index = volumeIndex(value, steps);
    return _invokeQuietly(
      'setMediaVolume',
      volumeFraction(index, steps),
      extra: {'volumeIndex': index, 'volumeSteps': steps},
    );
  }

  static Future<void> _invokeQuietly(
    String method,
    double? value, {
    Map<String, int>? extra,
  }) async {
    try {
      // reset 不需要 value；其余方法一律带一个 0..1 的档位。
      final arguments = value == null
          ? null
          : <String, num>{'value': value, ...?extra};
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // 没有原生桥：手势无效但不影响播放。
    } on PlatformException {
      // Activity 重建等瞬时失败：下一次手势会重新下发。
    }
  }
}
