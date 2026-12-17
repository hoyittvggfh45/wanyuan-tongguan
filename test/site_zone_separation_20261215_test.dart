import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

/// 内置区与站点安装区隔开（2026-12-15 用户令）：同站内置与
/// 插件各注册各的、互不覆盖，列表分区显示；一区对账不撤另
/// 一区行；删一区行不连累另一区同站。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = SourceRegistry.instance;

  SiteLibraryStation station(String siteId, String canon, String name) =>
      SiteLibraryStation(
        siteId: siteId,
        canonId: canon,
        name: name,
        kind: 'pyImport',
        zone: 'video',
        contentType: 'video',
        isAdult: false,
        sortOrder: 0,
        fileName: '$canon.py',
        codeFilePath: '/tmp/$canon.py',
      );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    registry.debugResetForTest();
  });

  test('同站双区建行：id 命名空间隔开、区标记各归各', () {
    final stations = [station('seed_missav', 'missav', 'MissAV')];
    final builtin = buildSqlSiteEntries(stations, bundled: true);
    final plugin = buildSqlSiteEntries(stations, bundled: false);
    expect(builtin.single.id, 'seed_missav');
    expect(siteZoneOfEntry(builtin.single), 'builtin');
    expect(plugin.single.id, 'plugin:seed_missav');
    expect(siteZoneOfEntry(plugin.single), 'plugin');
    expect(plugin.single.extra['sqlCanon'], 'missav');
  });

  test('双区同表：影视列表内置区与导入区各一份同站', () {
    final stations = [station('seed_zzplain1', 'zzplain1', '普通站')];
    final rows = [
      ...buildSqlSiteEntries(stations, bundled: true),
      ...buildSqlSiteEntries(stations, bundled: false),
    ];
    final entries = videoZoneSiteEntries(rows);
    final builtin = entries.where((e) => e.zone == SiteGridZone.builtin);
    final plugin = entries.where((e) => e.zone == SiteGridZone.import);
    expect(builtin.map((e) => e.id), contains('seed_zzplain1'));
    expect(plugin.map((e) => e.id), contains('plugin:seed_zzplain1'));
  });

  test('对账隔开：插件区一程不撤内置行，内置区一程不撤插件行', () async {
    final stations = [station('seed_missav', 'missav', 'MissAV')];
    registry.debugSqlStationsOverride = stations;
    registry.debugSqlImportedOverride = true;
    registry.debugSqlBundledOverride = true;
    await registry.syncSqlSites();
    expect(registry.customById('seed_missav'), isNotNull);

    // 下一程只装载到插件库：内置行保留，插件行另登记。
    registry.debugSqlBundledOverride = false;
    await registry.syncSqlSites();
    expect(registry.customById('seed_missav'), isNotNull);
    expect(registry.customById('plugin:seed_missav'), isNotNull);

    // 再回内置区一程：插件行保留。
    registry.debugSqlBundledOverride = true;
    await registry.syncSqlSites();
    expect(registry.customById('seed_missav'), isNotNull);
    expect(registry.customById('plugin:seed_missav'), isNotNull);

    // 删插件行：内置同站还在，且对账不复活插件行。
    await registry.removeCustom('plugin:seed_missav');
    registry.debugSqlBundledOverride = false;
    await registry.syncSqlSites();
    expect(registry.customById('plugin:seed_missav'), isNull);
    expect(registry.customById('seed_missav'), isNotNull);
  });
}
