import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 新增模块卸载入口回归（2026-12-23 用户截图问「新增的模块
/// 不支持卸载吗」）：DS 二进制/vpm 音乐模块已装后，插件市场
/// 卡片此前单钮只显「打开」，卸载被顶掉。后端卸载本就齐全，
/// 卡片须摆「打开（有更新先更新）+ 卸载」双钮。
void main() {
  final xp = File('lib/widgets/mine/plugin_market_xp.dart').readAsStringSync();
  final store = File(
    'lib/services/fxp/plugin_market_store.dart',
  ).readAsStringSync();

  test('已装 DS/vpm 模块卡片双钮：打开与卸载都在', () {
    // 双钮分支认已装模块形态（2026-12-24 适配批扩到
    // apk/runtime/engine，统一走 marketOpenActionFor 分发，
    // ds-server 不再误走 vpm）。
    expect(
      xp.contains('marketOpenActionFor(entry) != MarketOpenAction.none'),
      isTrue,
    );
    expect(xp.contains('unawaited(_openEntry(entry))'), isTrue);
    // 双钮里一颗打开/更新、一颗卸载，卸载走同一 _uninstall。
    final dual = xp.substring(xp.indexOf('新增模块（DS 二进制/vpm 音乐）'));
    expect(dual.contains("label: hasUpdate ? '更新' : '打开'"), isTrue);
    expect(dual.contains("label: '卸载'"), isTrue);
    expect(dual.contains('unawaited(_uninstall(entry))'), isTrue);
    // 旧单钮口径（模块只显打开顶掉卸载）不再回来。
    expect(
      xp.contains("entry.isDsBinary || entry.isVpm ? '打开' : '卸载'"),
      isFalse,
    );
  });

  test('后端卸载真删模块：DS 停后端删目录、vpm 关模块删目录摘账', () {
    expect(store.contains('DsBinaryPluginStore.instance.uninstall'), isTrue);
    expect(store.contains('VpmModuleStore.instance.uninstall'), isTrue);
  });

  test('模块卸载确认文案说清删文件与入口，不提站点', () {
    expect(xp.contains('模块文件会删除，导航栏里的模块入口一起移除'), isTrue);
  });
}
