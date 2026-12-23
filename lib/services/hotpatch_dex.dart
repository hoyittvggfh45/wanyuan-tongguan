import 'package:flutter/services.dart';

/// 热补丁 dex 入口在位自检（2026-12-23 用户令「添加这样的
/// 热更新和原来的热更新合并」）：dex/classes.dex 与原 bundle
/// 热补丁同包下发，基线 HotPatchStore 动态加载
/// com.hongmeng.hotpatch.Entry 后注册 fqapp/hotpatch_dex 通道。
/// ping 通即 dex 原生件（高刷/导航栏 inset/书架多选扫描）
/// 已在手机生效；旧补丁没带 dex 时回 null，不报错不挡界面。
class HotPatchDex {
  HotPatchDex._();

  static const String channelName = 'fqapp/hotpatch_dex';
  static const MethodChannel _channel = MethodChannel(channelName);

  /// dex 版本号；未加载/通道不存在回 null。
  static Future<int?> ping() async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>('ping');
      final version = raw?['version'];
      return version is num && version > 0 ? version.toInt() : null;
    } catch (_) {
      return null;
    }
  }
}
