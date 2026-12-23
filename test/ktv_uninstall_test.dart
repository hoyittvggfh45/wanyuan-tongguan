// 唱KTV 卸载不了修复（用户 2026-12-24 00:34 令）：
// KTV 是合并内置自动装、没走市场记账，半装目录又被
// installed() 排除时市场卸载 moduleIds 为空、什么都没删
// 就假报已卸载，启动自动装又回来；且 pan jar 的同名
// FeimaoKtv 站行卸模块后残留、每次 load 重登记。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('市场卸唱KTV 恒带内置模块 id 真卸并验真删', () {
    final market = File(
      'lib/services/fxp/plugin_market_store.dart',
    ).readAsStringSync();
    expect(market, contains('moduleIds = [...moduleIds, kKtvModuleId]'));
    expect(market, contains('卸载没成功，模块文件还在'));
    // 卸/装唱KTV 同路对账 pan jar 站行。
    expect(
      'syncBuiltinPanKtvJarSite'.allMatches(market).length,
      greaterThanOrEqualTo(2),
    );
  });

  test('pan jar 站随唱KTV 卸载墓碑摘除、手动再装恢复', () {
    final registry = File(
      'lib/services/source_registry.dart',
    ).readAsStringSync();
    expect(registry, contains('.builtin_ktv_uninstalled'));
    expect(registry, contains('Future<void> syncBuiltinPanKtvJarSite()'));
    // 墓碑在时先摘站行并 return，不走播种登记。
    final ensure = registry.substring(
      registry.indexOf('Future<void> _ensureBuiltinPanKtvJarSite()'),
    );
    expect(
      ensure.indexOf('_builtinKtvUninstalled()'),
      lessThan(ensure.indexOf('panKtvSpiderClass')),
    );
  });

  test('内置唱KTV 卸载墓碑防自动装回在树', () {
    final vpm = File('lib/services/vpm_module.dart').readAsStringSync();
    expect(vpm, contains('_builtinKtvUninstalledMarker'));
    expect(vpm, contains('卸载后不自动装回'));
  });
}
