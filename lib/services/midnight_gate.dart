import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

/// 18 成人内容开关（用户 2026-12-09 令，设置页「18 成人内容」）。
///
/// - 默认关闭：成人站点、短剧成人档、演员库、搜索/推荐/轮播成人
///   条目全部隐藏。
/// - 开启后恢复现行显示（境界分档锁口径不变）。
/// - 切换即时生效（[activated] 通知）并持久化。
///
/// 历史：本类原为午夜区门禁兼容层（恒开），现复用为成人总开关，
/// 既有读点（站表/搜索/胶片带/本地库等）自动跟随。
class MidnightGate {
  MidnightGate._();

  static const key = 'adultContentEnabled';
  static const _legacyKey = 'midnightActivated';

  /// 成人内容是否开启。默认关，[load] 后为持久化值。
  static final ValueNotifier<bool> activated = ValueNotifier<bool>(false);
  static var _loaded = false;

  static Future<bool> load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.remove(_legacyKey);
      activated.value = preferences.getBool(key) ?? false;
    } catch (_) {
      activated.value = false;
    }
    _loaded = true;
    return activated.value;
  }

  static Future<void> ensureLoaded() async {
    if (!_loaded) await load();
  }

  /// 设置页开关：即时生效 + 持久化。
  static Future<void> setEnabled(bool value) async {
    activated.value = value;
    _loaded = true;
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setBool(key, value);
    } catch (_) {}
  }

  static bool isAdultName(String name) => name.startsWith('🔞');

  @visibleForTesting
  static void resetForTest() {
    activated.value = false;
    _loaded = false;
  }
}
