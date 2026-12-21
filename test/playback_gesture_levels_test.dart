import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/playback_gesture_levels.dart';

// 原生移出批（2026-12-21）：档位换算从 NativeGestureLevels.kt 移到 Dart，
// 本测逐条对齐原 JVM 单测口径，今后改策略走热补丁不用整包。
void main() {
  group('PlaybackGestureLevels 换算（原原生口径）', () {
    test('亮度标准 8bit 量程', () {
      expect(PlaybackGestureLevels.normaliseRawBrightness(0), 0.02);
      expect(
        PlaybackGestureLevels.normaliseRawBrightness(128),
        closeTo(128 / 255, 0.0001),
      );
      expect(PlaybackGestureLevels.normaliseRawBrightness(255), 1.0);
    });

    test('亮度识别 12bit ROM 量程', () {
      expect(
        PlaybackGestureLevels.normaliseRawBrightness(2048),
        closeTo(0.5, 0.001),
      );
      expect(PlaybackGestureLevels.normaliseRawBrightness(4095), 1.0);
      expect(PlaybackGestureLevels.normaliseRawBrightness(99999), 1.0);
    });

    test('亮度不低于关屏下限', () {
      expect(PlaybackGestureLevels.normaliseRawBrightness(-5), 0.02);
      expect(PlaybackGestureLevels.clampBrightness(0), 0.02);
      expect(PlaybackGestureLevels.clampBrightness(2), 1.0);
    });

    test('音量百分比按设备档数夹取', () {
      expect(PlaybackGestureLevels.volumeFraction(80, 160), 0.5);
      expect(PlaybackGestureLevels.volumeFraction(200, 160), 1.0);
      expect(PlaybackGestureLevels.volumeFraction(-3, 160), 0.0);
      expect(PlaybackGestureLevels.volumeFraction(3, 0), 0.0);
    });

    test('音量下标四舍五入到系统面板同一档', () {
      expect(PlaybackGestureLevels.volumeIndex(0.5, 160), 80);
      expect(PlaybackGestureLevels.volumeIndex(1.2, 160), 160);
      expect(PlaybackGestureLevels.volumeIndex(-0.2, 160), 0);
      expect(PlaybackGestureLevels.volumeIndex(0.5, 0), 0);
    });
  });
}
