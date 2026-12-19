import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放页画面模式与旋转：对照 hongguoTV `VideoFrameMode` 与
/// `VideoRotation`（`kotlin-tv/core/.../ViewingTools.kt` 与
/// `PlaybackComfort.kt`）。
///
/// 对照的三档是 FIT（完整画面）/ ZOOM（等比铺满）/ FILL（拉伸铺满），
/// 旋转是 0 / 90 / 180 / 270 四档（`VideoRotation.normalize`：
/// 不在表里的值归 0）。
///
/// 本地落位情况：
/// - 适应（FIT）与等比铺满（ZOOM）已能走现有通道：分别对应
///   `is_fill_screen` 的关与开（`PlayerPanelPreferences`）；
///   2026-11-30 起 `fitFor` 只看撑满开关（用户令默认铺满，见
///   `PlayerVideoLayout.fitFor` 的偏离说明），全屏同样可铺满。
/// - 拉伸铺满（FILL）2026-12-19 用户令所有区域都要：`VideoFit.fill`
///   已接布局，各区播放器共用本档位（[modeNotifier] 全局一份，
///   一处切档处处生效），触控双指外张进拉伸、内收回完整。
/// - 旋转 0°/180° 可直接在播放页的 `RotatedBox` 上叠加元数据
///   修正角；90°/270° 要把旋转后的宽高交给
///   `PlayerVideoLayout.calculate` 重新排画面矩形，同样待 chrome
///   接线，弹层里置灰并注明。
class PlayerDisplayPreferences {
  const PlayerDisplayPreferences._();

  // 与 is_fill_screen_contain_v2 同批换键:旧 zoom 存值作废,默认完整画面。
  static const displayModeKey = 'player_display_mode_contain_v2';
  static const rotationKey = 'player_video_rotation';

  /// 没存过档位时返回 null，调用方按现有「画面撑满」开关推导。
  /// 全局当前档：所有区域播放器共用，一处切档处处生效。
  static final ValueNotifier<PlayerDisplayMode> modeNotifier =
      ValueNotifier<PlayerDisplayMode>(PlayerDisplayMode.fit);
  static bool _loaded = false;

  /// 首次用时读落盘档位进 [modeNotifier]（幂等）。
  static Future<PlayerDisplayMode> ensureLoaded() async {
    if (!_loaded) {
      _loaded = true;
      final saved = await loadMode();
      if (saved != null) modeNotifier.value = saved;
    }
    return modeNotifier.value;
  }

  static Future<PlayerDisplayMode?> loadMode() async {
    final preferences = await SharedPreferences.getInstance();
    final mode = PlayerDisplayMode.fromStored(
      preferences.getString(displayModeKey),
    );
    if (mode != null) modeNotifier.value = mode;
    return mode;
  }

  static Future<void> saveMode(PlayerDisplayMode mode) async {
    modeNotifier.value = mode;
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(displayModeKey, mode.name);
  }

  /// 触控循环切档：完整画面 → 等比铺满 → 拉伸铺满 → 完整画面。
  static PlayerDisplayMode cycleMode() {
    final values = PlayerDisplayMode.values;
    final next =
        values[(values.indexOf(modeNotifier.value) + 1) % values.length];
    saveMode(next);
    return next;
  }

  /// 双指触控拉伸：外张进拉伸铺满、内收回完整画面。
  /// 返回是否切了档（调用方据此给触感/HUD）。
  static bool applyPinchStretch(double scale) {
    if (scale > 1.15 && modeNotifier.value != PlayerDisplayMode.fill) {
      saveMode(PlayerDisplayMode.fill);
      return true;
    }
    if (scale < 0.87 && modeNotifier.value == PlayerDisplayMode.fill) {
      saveMode(PlayerDisplayMode.fit);
      return true;
    }
    return false;
  }

  static Future<int> loadRotation() async {
    final preferences = await SharedPreferences.getInstance();
    return PlayerRotation.normalize(preferences.getInt(rotationKey) ?? 0);
  }

  static Future<void> saveRotation(int degrees) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(rotationKey, PlayerRotation.normalize(degrees));
  }
}

/// 画面模式：对照 `VideoFrameMode` 的三档，文案照对照的中文。
enum PlayerDisplayMode {
  /// 完整画面：整幅画面都显示，黑边留着。
  fit('完整画面'),

  /// 等比铺满：按比例放大铺满画面，多余的裁掉。
  zoom('等比铺满'),

  /// 拉伸铺满：不按比例，直接拉满画面。
  fill('拉伸铺满');

  const PlayerDisplayMode(this.label);

  final String label;

  static PlayerDisplayMode? fromStored(String? value) {
    if (value == null) return null;
    for (final mode in PlayerDisplayMode.values) {
      if (mode.name == value) return mode;
    }
    return null;
  }

  /// 三档都已接布局（2026-12-19 拉伸铺满接通）。
  bool get appliableNow => true;

  /// 触控钮短文案。
  String get shortLabel => switch (this) {
    PlayerDisplayMode.fit => '完整',
    PlayerDisplayMode.zoom => '铺满',
    PlayerDisplayMode.fill => '拉伸',
  };
}

/// 旋转角：对照 `VideoRotation`，只认 0 / 90 / 180 / 270。
class PlayerRotation {
  const PlayerRotation._();

  static const options = <int>[0, 90, 180, 270];

  static int normalize(int degrees) => options.contains(degrees) ? degrees : 0;

  /// 本次归属内能立即生效的角度：只改 `RotatedBox` 的叠加角，
  /// 不动画面矩形排布，所以只有 0°/180°；90°/270° 待 chrome 接线。
  static bool appliableNow(int degrees) =>
      normalize(degrees) == 0 || normalize(degrees) == 180;
}
