import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/builtin_core_mode.dart';
import 'package:fqapp/services/builtin_site_modules.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/source_registry.dart';

/// 2026-12-19 用户报「我的壳核心短剧去哪里了」：番茄短剧不在
/// 站点库短剧列表里。定根短剧区模块可卸载口径能把核心站摘掉
/// 且墓碑残留永不自愈、站表扫盘顺序把番茄埋在几十站中间。
/// 修复核心三站（番茄/红果/镜像）常驻不可卸、站表恒置顶。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BuiltinCoreMode.debugHmysTestOverride = true;
    BuiltinCoreMode.debugSetInstalled(true);
    SourceRegistry.instance.debugResetForTest();
    // 故意把核心三站排在清单最后，模拟扫盘乱序。
    BuiltinSiteModules.loadFromJson(
      jsonEncode({
        'sites': [
          {'id': 'hgtv', 'name': 'HGTV', 'zone': 'short'},
          {'id': 'huangdou', 'name': '黄豆', 'zone': 'short'},
          {'id': 'hgtvmirror', 'name': '红果镜像', 'zone': 'short'},
          {'id': 'hongguo', 'name': '红果', 'zone': 'short'},
          {'id': 'original', 'name': '番茄短剧', 'zone': 'short'},
        ],
      }),
    );
  });

  tearDown(() {
    BuiltinCoreMode.debugHmysTestOverride = null;
    BuiltinCoreMode.debugSetInstalled(false);
    SourceRegistry.instance.debugResetForTest();
  });

  test('核心短剧恒排站表最前，番茄第一', () {
    final ids = [for (final s in dramaSites) s.id];
    expect(ids.take(3), ['original', 'hongguo', 'hgtvmirror']);
    expect(dramaSites.first.name, '番茄短剧');
  });

  test('核心短剧不可卸载，卸载后仍在站表', () async {
    await BuiltinSiteModules.uninstall('original');
    await SourceRegistry.instance.uninstallBuiltinSite('original');
    expect(BuiltinSiteModules.contains('original'), isTrue);
    expect(BuiltinSiteModules.isUninstalled('original'), isFalse);
    expect(
      SourceRegistry.instance
          .visibleShortDramaSites()
          .map((s) => s.id),
      contains('original'),
    );
  });

  test('非核心短剧模块照常可卸载', () async {
    await BuiltinSiteModules.uninstall('huangdou');
    expect(BuiltinSiteModules.contains('huangdou'), isFalse);
    expect(BuiltinSiteModules.isUninstalled('huangdou'), isTrue);
  });
}
