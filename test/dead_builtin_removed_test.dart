import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_site_modules.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/site_id_utils.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:fqapp/services/source_registry.dart';

// 2026-12-21 用户令「失效的删除不带进去」：内置审计失效 7 站
// （huangdou/huangdou_yh/yaguo/aidj/duanjuone/aiyinhang/ningguo）
// 从随包清单、站点名单、统一分类删行，旧热套/站点库 sql 行/
// 存量登记行带回来也不复活。无法判定站（超时/无宿主）保留。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('随包清单与名单无失效站，无法判定站保留', () {
    final modules =
        jsonDecode(File('assets/builtin_sites/modules.json').readAsStringSync())
            as Map<String, dynamic>;
    final moduleIds = {
      for (final s in modules['sites'] as List) (s as Map)['id'],
    };
    expect(moduleIds.length, 46);
    expect(moduleIds.intersection(removedDeadBuiltinSiteIds), isEmpty);
    // 无法判定不判死：yeguo 超时、huaguo WebView、dj91 超时保留。
    expect(moduleIds, containsAll(['yeguo', 'huaguo', 'dj91', 'uudj']));

    final roster =
        jsonDecode(File('assets/site_library/roster.json').readAsStringSync())
            as Map<String, dynamic>;
    final rosterIds = {
      for (final s in roster['stations'] as List) (s as Map)['id'],
    };
    expect(rosterIds.intersection(removedDeadBuiltinSiteIds), isEmpty);

    final unified =
        jsonDecode(
              File('assets/unified_video_categories.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    for (final section in ['categories', 'tags']) {
      for (final entries in (unified[section] as Map).values) {
        for (final entry in entries as List) {
          expect(
            removedDeadBuiltinSiteIds.contains((entry as Map)['siteId']),
            isFalse,
          );
        }
      }
    }
    expect(shortDramaSiteIds.intersection(removedDeadBuiltinSiteIds), isEmpty);
  });

  test('旧清单/旧名单带回失效站也拦下', () {
    BuiltinSiteModules.loadFromJson(
      jsonEncode({
        'sites': [
          {'id': 'huangdou', 'name': '黄豆', 'zone': 'short'},
          {'id': 'aidj', 'name': '🔞AI短剧AV', 'zone': 'drama'},
          {'id': 'huangju', 'name': '黄剧', 'zone': 'short'},
        ],
      }),
    );
    expect(BuiltinSiteModules.contains('huangdou'), isFalse);
    expect(BuiltinSiteModules.contains('aidj'), isFalse);
    expect(BuiltinSiteModules.contains('huangju'), isTrue);

    final rosterText = jsonEncode({
      'stations': [
        {'id': 'yaguo', 'siteId': 'seed_yaguo', 'name': '芽果'},
        {'id': 'ningguo', 'siteId': 'seed_ningguo', 'name': '🔞柠果'},
        {'id': 'huangju', 'siteId': 'seed_huangju', 'name': '黄剧'},
      ],
    });
    expect(parseSiteLibraryRoster(rosterText).map((e) => e.id), ['huangju']);
    expect(parseBundledRosterStations(rosterText).map((e) => e.canonId), [
      'huangju',
    ]);
  });

  test('站点库 sql 失效行内置区不建登记行，插件区不受闸', () {
    SiteLibraryStation station(String siteId, String canonId, String kind) =>
        SiteLibraryStation(
          siteId: siteId,
          canonId: canonId,
          name: canonId,
          kind: kind,
          zone: 'video',
          contentType: 'video',
          isAdult: false,
          sortOrder: 0,
        );
    final stations = [
      station('seed_aidj', 'aidj', 'pyImport'),
      station('jar:zakatv:ZakaYaguo', 'yaguo', 'jarImport'),
      station('seed_huangju', 'huangju', 'pyImport'),
    ];
    final builtin = buildSqlSiteEntries(stations, bundled: true);
    expect(builtin.map((e) => e.id), ['seed_huangju']);
    final plugin = buildSqlSiteEntries(stations, zone: 'plugin');
    expect(plugin.length, 3);
  });
}
