import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// 当前显示刷新率（Hz）与单帧预算口径（上游 6fcbec73a1 的 frame_stats
/// 部分适配，sync30；本地无 frame_stats，独立成服务）。
///
/// Dart 的 `Display.refreshRate` 是引擎启动快照，不随显示模式变化更新；
/// Android 侧经 `fqapp/display_refresh_rate` 通道回传当前模式并推送变化
/// （本窗口请求高刷生效、省电/温控降档、用户改系统设置）。原生件须随
/// 整包，热补丁先行时回落平台显示信息。
class DisplayRefreshRate {
  DisplayRefreshRate._();

  static const String channelName = 'fqapp/display_refresh_rate';
  static const MethodChannel _channel = MethodChannel(channelName);
  static const double _fallbackRefreshRate = 60;

  /// 当前刷新率（Hz）；读不到有效值时为 60。
  static final ValueNotifier<double> refreshRateHz = ValueNotifier<double>(
    _fallbackRefreshRate,
  );

  static bool _installed = false;

  /// 单帧预算（毫秒）：120Hz 约 8.33ms，60Hz 约 16.67ms。
  static double get budgetMs => budgetForRefreshRate(refreshRateHz.value);

  /// 把刷新率换算成单帧预算；非有限、非正或低于 30Hz 的异常值退回 60Hz。
  @visibleForTesting
  static double budgetForRefreshRate(double hz) =>
      hz.isFinite && hz >= 30 ? 1000 / hz : 1000 / _fallbackRefreshRate;

  static double? _usableRate(Object? value) {
    final hz = value is num ? value.toDouble() : null;
    return hz != null && hz.isFinite && hz >= 30 ? hz : null;
  }

  static void _apply(Object? value) {
    final hz = _usableRate(value);
    if (hz != null) refreshRateHz.value = hz;
  }

  static double _detectFromPlatform() {
    try {
      final views = SchedulerBinding.instance.platformDispatcher.views;
      if (views.isEmpty) return _fallbackRefreshRate;
      return _usableRate(views.first.display.refreshRate) ??
          _fallbackRefreshRate;
    } catch (_) {
      return _fallbackRefreshRate;
    }
  }

  /// 安装通道监听并取一次当前值；重复调用无副作用。
  static void install() {
    if (_installed) return;
    _installed = true;
    refreshRateHz.value = _detectFromPlatform();
    try {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'refreshRateChanged') _apply(call.arguments);
      });
    } catch (_) {
      // 没有 ServicesBinding 时忽略，退回平台显示信息。
    }
    _channel
        .invokeMethod<Object?>('getRefreshRate')
        .then(
          _apply,
          onError: (Object _) {
            // 测试 / 非 Android / 通道未注册：继续用平台显示信息。
          },
        );
  }

  @visibleForTesting
  static void resetForTest() {
    _installed = false;
    refreshRateHz.value = _fallbackRefreshRate;
  }
}
