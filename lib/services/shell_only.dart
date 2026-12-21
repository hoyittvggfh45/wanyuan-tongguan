import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 空壳版编译期门控（双版本定版 2026-12-09）：
/// `flutter build apk --dart-define=SHELL_ONLY=true` 出空壳版——
/// 不打包内置站点资产、站表只留番茄短剧/红果/镜像、隐藏内置区与
/// 核心切换入口、不鉴权；市场安装/18开关/听读保留。
/// 内置版不带此 define，行为零变化。
const bool kShellOnly = bool.fromEnvironment('SHELL_ONLY');

/// 空壳版内置站表（资产不打包，清单内嵌）：只番茄核心三站。
const String kShellModulesJson =
    r'''{"formatVersion": 1, "bridges": {"core": "由核心按站点 id 分派（默认）", "maccms": "苹果CMS接口站，params.base 填接口基址", "coreOnly": "只走核心路由（params.siteId 可覆盖）", "coreFallback": "核心优先，失败回落 Dart 实现（params.fallback 指定）"}, "sites": [{"id": "original", "name": "番茄短剧", "categories": [{"id": "all", "name": "全部"}, {"id": "recommend", "name": "推荐"}, {"id": "watch", "name": "看剧"}, {"id": "manju", "name": "漫剧"}], "zone": "short"}, {"id": "hongguo", "name": "红果", "categories": [{"id": "all", "name": "全部"}, {"id": "real-drama", "name": "真人剧"}, {"id": "comic-drama", "name": "漫剧"}, {"id": "ai-drama", "name": "AI剧"}, {"id": "comic", "name": "动漫"}], "zone": "short"}, {"id": "hgtvmirror", "name": "红果镜像", "categories": [{"id": "all", "name": "全部"}, {"id": "real-drama", "name": "真人剧"}, {"id": "comic-drama", "name": "漫剧"}, {"id": "ai-drama", "name": "AI剧"}, {"id": "comic", "name": "动漫"}], "zone": "short"}]}''';

/// 空壳版演员库模块门：装了市场演员库插件才有演员库（用户定版
/// 两版界面功能一样，空壳只是演员库要装插件）。内置版恒开。
class ActressModuleGate {
  ActressModuleGate._();
  static const installedKey = 'actress_module_installed_v1';
  static final ValueNotifier<bool> installed = ValueNotifier<bool>(false);

  static bool get available => !kShellOnly || installed.value;

  static Future<void> load() async {
    if (!kShellOnly) {
      installed.value = true;
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      installed.value = prefs.getBool(installedKey) == true;
    } catch (_) {
      installed.value = false;
    }
  }

  static Future<void> setInstalled(bool value) async {
    installed.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(installedKey, value);
    } catch (_) {}
  }
}
