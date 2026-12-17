import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/midnight_gate.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

/// 市场安装不显示定根（2026-12-17 用户报装 333 个一个没看见）：
/// ①没开 18 影视站表整表回空；②Hope 插件站 kind 不在影视站表
/// 白名单；③市场站全在扩展区、弹窗打开落在空导入区。
void main() {
  tearDown(() => MidnightGate.activated.value = false);

  const market = [
    SourceEntry(
      id: 'market-py',
      name: '市场影视站',
      kind: SourceKind.pyImport,
      extra: {'contentType': 'video', 'siteZone': 'plugin'},
    ),
    SourceEntry(
      id: 'market-hope',
      name: 'Hope影视站',
      kind: SourceKind.hopePlugin,
      extra: {'contentType': 'video', 'siteZone': 'plugin', 'pluginId': 'h1'},
    ),
    SourceEntry(
      id: 'market-adult',
      name: '🔞市场成人站',
      kind: SourceKind.pyImport,
      extra: {'contentType': 'video', 'siteZone': 'plugin', 'isAdult': true},
    ),
  ];

  test('没开18只藏成人站，市场非成人站照常进表且落导入区', () {
    MidnightGate.activated.value = false;
    final entries = videoZoneSiteEntries(market);
    final byId = {for (final e in entries) e.id: e};
    expect(byId.keys, containsAll(['market-py', 'market-hope']));
    expect(byId.containsKey('market-adult'), isFalse);
    expect(byId['market-py']!.zone, SiteGridZone.import);
    expect(byId['market-hope']!.zone, SiteGridZone.import);
    final visible = visibleSiteGridEntries(entries, adultEnabled: false);
    expect(visible.map((e) => e.id),
        containsAll(['market-py', 'market-hope']));
  });

  test('开了18市场成人站进表且归成人组', () {
    MidnightGate.activated.value = true;
    final entries = videoZoneSiteEntries(market);
    final adult = entries.where((e) => e.id == 'market-adult').single;
    expect(adult.zone, SiteGridZone.import);
    expect(adult.group, SiteGridGroup.midnight);
  });
}
