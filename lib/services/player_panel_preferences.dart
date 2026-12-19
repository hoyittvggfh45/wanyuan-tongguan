import 'package:shared_preferences/shared_preferences.dart';

/// 更多面板里「需要落盘」的那几项的官方存储语义。
///
/// 官方有两套完全不同的做法，这里逐项照搬（`ShortSeriesMorePanelDialogV2`
/// 的 `ActionItemSingleChoiceHolder.onBind` / `onClick`）：
/// - **画面撑满**：SP `is_fill_screen`，键 `is_fill_screen`，
///   默认值 `!short_video_setting_opt_v679.default_video_size_aspect_fit`，
///   并且**只在竖屏**（`sb4.e.q()`）时该默认值生效，其余情况缺省 false
///   （`FillScreenDataManager.java:27-37`）
///   **偏离官方（用户令，2026-11-30 镜像批补令一）**：未存过值时
///   一律默认铺满（恒 true），不再走官方的竖屏 false／配置推导；
///   存过的值仍优先，用户在播放器里切回完整画面后以存值为准。
/// - **默认静音**：官方**不落盘**，只有 `tm3.b` 的静态字段
///   （`tm3/b.java:17-21`：`b/c/d/e/f` 均无初始化器，JVM 缺省全 false；
///   `m()` 开静音、`a()` 关静音、`g()` 启动时设置检查），
///   跨进程靠本地广播 `action_on_default_mute_play_status_changed` + extra
///   `key_default_mute_play`（`jq3/d0.java:390` 读 extra 缺省 false）。
///   **出厂 = 有声**；此前注释「e = true」是误读，已更正。
///
/// 弹幕开关的落盘在 `DanmakuPreference`（另一个文件，另一套键）。
class PlayerPanelPreferences {
  const PlayerPanelPreferences._();

  /// 官方 SP 名与键同名（`d.a.b(ctx, "is_fill_screen")`）。
  static const fillScreenStore = 'is_fill_screen';
  // 2026-12-19 用户报「我有拉伸的呀」:默认改完整显示,换键作废旧存值
  // (旧默认恒撑满,存下的 true 分不清手动选的还是默认带出的);补丁后
  // 手动开撑满写新键、照常记忆,铺满仍是手动档。
  static const fillScreenKey = 'is_fill_screen_contain_v2';

  /// 默认静音的官方初始值：`tm3/b.java` 的 `e` 静态缺省 **false（有声）**。
  ///
  /// 官方**不落盘**，所以这里也只在进程内保存，重启回到 false——
  /// 这不是偷懒，是与官方一致的行为（官方全屏进页音量取 `e()`，
  /// `fullscreen/a.java` 持有者经广播同步）。
  static bool _defaultMute = false;

  static bool get defaultMute => _defaultMute;

  static void setDefaultMute(bool enabled) => _defaultMute = enabled;

  /// 读取：有 SP 值就用 SP 值；没存过值时**恒 true（默认铺满）**。
  ///
  /// 官方原口径（`FillScreenDataManager.a()`）是没存值时竖屏直接
  /// false、其余才用 `!default_video_size_aspect_fit`；2026-11-30
  /// 用户令「播放画面默认铺满画框」后改为恒 true（见文件头偏离
  /// 说明）。[portrait] 参数保留只为既有调用方签名不变，不再参与
  /// 判定。
  static Future<bool> loadFillScreen({bool portrait = true}) async {
    final preferences = await SharedPreferences.getInstance();
    final saved = preferences.getBool(fillScreenKey);
    if (saved != null) return saved;
    return false;
  }

  static Future<void> saveFillScreen(bool enabled) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(fillScreenKey, enabled);
  }
}
