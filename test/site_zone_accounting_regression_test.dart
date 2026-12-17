import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

/// 事故二复查的回归账（2026-11-29 本批）：真机截图 15609 弹窗
/// 内置 0 / 导入 0 / 插件 8。真 639 站夹具全量分账（探针，本批
/// 已跑）证明：站点库行只要进了登记表，xp=0 必有站进内置区
/// （打包态）或导入区（非打包态）——两区同为 0 只可能是行没
/// 进登记表（装载/对账未成），不是分类错位。本文件把这套分账
/// 用程序构造的代表性子集钉成长期回归，并覆盖对账共飞与
/// 「未导入撤行 / 已导入建行」的往返。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  SiteLibraryStation station({
    required String siteId,
    required String canonId,
    required String name,
    bool adult = false,
    String kind = 'pyImport',
  }) {
    return SiteLibraryStation(
      siteId: siteId,
      canonId: canonId,
      name: name,
      kind: kind,
      zone: 'video',
      contentType: 'video',
      isAdult: adult,
      sortOrder: 0,
      fileName: '$canonId.py',
    );
  }

  /// 代表性子集：一个不分档普通站、一个第 1 档成人站
  /// （mjv011 是分档表第 1 位）、一个钉第 4 档的 missav。
  List<SiteLibraryStation> sampleStations() => [
    station(siteId: 'seed_zzplain1', canonId: 'zzplain1', name: '普通站'),
    station(
      siteId: 'seed_mjv011',
      canonId: 'mjv011',
      name: '第一档站',
      adult: true,
    ),
    station(
      siteId: 'seed_missav',
      canonId: 'missav',
      name: 'MissAV',
      adult: true,
    ),
  ];

  Map<SiteGridZone, List<String>> zoneIds(List<SourceEntry> rows) {
    final out = <SiteGridZone, List<String>>{};
    for (final entry in videoZoneSiteEntries(rows)) {
      out.putIfAbsent(entry.zone, () => []).add(entry.id);
    }
    return out;
  }

  group('分账：站点库行在表里时必有区不为 0（门禁已删，2026-12-10）', () {
    test('打包态：普通站与成人站全进内置区（门禁已删，成人站不再分档藏）', () {
      final rows = buildSqlSiteEntries(sampleStations(), bundled: true);
      final at0 = zoneIds(rows);
      expect(
        at0[SiteGridZone.builtin],
        containsAll(['seed_zzplain1', 'seed_mjv011', 'seed_missav']),
      );
      expect(at0[SiteGridZone.import] ?? const [], isEmpty);
    });

    test('非打包态：同一批行全进导入区（2026-12-17 分区归位）', () {
      final rows = buildSqlSiteEntries(sampleStations(), bundled: false);
      final at0 = zoneIds(rows);
      expect(
        at0[SiteGridZone.import],
        containsAll(['plugin:seed_zzplain1', 'plugin:seed_mjv011']),
      );
      expect(at0[SiteGridZone.builtin] ?? const [], isEmpty);
      expect(at0[SiteGridZone.plugin] ?? const [], isEmpty);
    });

    test('插件行不吞站点库行：市场行进导入区，内置区数不变', () {
      final rows = buildSqlSiteEntries(sampleStations(), bundled: true);
      final plugin = SourceEntry(
        id: 'plug_1',
        name: '插件站',
        kind: SourceKind.idjPlugin,
        extra: const {'contentType': 'video'},
      );
      final at0 = zoneIds([...rows, plugin]);
      expect(at0[SiteGridZone.import], ['plug_1']);
      expect(
        at0[SiteGridZone.builtin],
        containsAll(['seed_zzplain1', 'seed_mjv011']),
      );
    });

    test('登记表里没有站点库行时三区全 0（真机事故态的成因面）', () {
      final plugin = SourceEntry(
        id: 'plug_1',
        name: '插件站',
        kind: SourceKind.idjPlugin,
        extra: const {'contentType': 'video'},
      );
      // 只剩插件行（= 截图 15609 的登记表形态）：内置/导入恒 0，
      // 与 xp 无关——问题在行没进来，不在分类。
      final at0 = zoneIds([plugin]);
      expect(at0[SiteGridZone.builtin] ?? const [], isEmpty);
      expect(at0[SiteGridZone.plugin] ?? const [], isEmpty);
      expect(at0[SiteGridZone.import], ['plug_1']);
      expect(videoZoneSiteEntries(const []), isEmpty);
    });
  });

  group('对账 syncSqlSites：共飞 + 建行/撤行往返', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      SourceRegistry.instance.debugResetForTest();
    });

    test('并发三调只落一份行；未导入撤行、再导入建行', () async {
      final registry = SourceRegistry.instance;
      registry.debugSqlStationsOverride = sampleStations();
      registry.debugSqlImportedOverride = true;
      registry.debugSqlBundledOverride = true;
      // 冷启链 / load 尾链 / 弹窗三路并发同调：共飞成一程，
      // 行只落一份（id 不重复）。
      await Future.wait([
        registry.syncSqlSites(),
        registry.syncSqlSites(),
        registry.syncSqlSites(),
      ]);
      final sqlRows = [
        for (final e in registry.custom)
          if (e.extra['sqlManaged'] == true) e,
      ];
      expect(sqlRows.length, 3);
      expect(sqlRows.map((e) => e.id).toSet().length, 3);
      // 未导入（删库/装载未成）→ SQL 行全撤（删库回名单态靠这条）。
      registry.debugSqlImportedOverride = false;
      await registry.syncSqlSites();
      expect(
        registry.custom.any((e) => e.extra['sqlManaged'] == true),
        isFalse,
      );
      // 再导入 → 行回来。
      registry.debugSqlImportedOverride = true;
      await registry.syncSqlSites();
      expect(
        registry.custom.where((e) => e.extra['sqlManaged'] == true).length,
        3,
      );
    });
  });
}
