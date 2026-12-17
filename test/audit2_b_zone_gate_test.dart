import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/drama_page.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/hope_plugin.dart';
import 'package:fqapp/services/idj_plugin_store.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/site_library_hot_files.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/plugin_zone_view.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

/// 全维度核查 B 组（2026-12-17）：分区串区、idj 串阅读区、
/// Hope 直播/短剧标记、没开 18 成人漏、市场单站成年标记与
/// 重装重复登记、旧热更新站点库顶替新随包库。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = SourceRegistry.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    registry.debugResetForTest();
  });

  group('B9 热更新站点库作废判据', () {
    BuiltinSiteHotMeta meta({
      int maxShell = 0,
      String bundledSha = '',
      String libraryVersion = '',
    }) => BuiltinSiteHotMeta(
      version: 202612170100,
      sqlSha256: 'a' * 64,
      rosterSha256: 'b' * 64,
      stationCount: 1,
      maxShellVersionCode: maxShell,
      bundledSqlSha256: bundledSha,
      libraryVersion: libraryVersion,
    );

    test('越过适用上限作废，未越过可用', () {
      expect(
        builtinSiteHotUsable(meta(maxShell: 148), shellVersionCode: 149),
        isFalse,
      );
      expect(
        builtinSiteHotUsable(meta(maxShell: 148), shellVersionCode: 148),
        isTrue,
      );
      expect(builtinSiteHotUsable(meta(), shellVersionCode: 999), isTrue);
    });

    test('整包换了随包库（sha 不同）旧热套作废', () {
      expect(
        builtinSiteHotUsable(
          meta(bundledSha: 'old'),
          bundledSqlSha256: 'new',
        ),
        isFalse,
      );
      expect(
        builtinSiteHotUsable(
          meta(bundledSha: 'same'),
          bundledSqlSha256: 'SAME',
        ),
        isTrue,
      );
    });

    test('旧 meta 无随包 sha：随包库版本不低于热套即作废', () {
      expect(
        builtinSiteHotUsable(
          meta(libraryVersion: '20261127'),
          bundledLibraryVersion: '20261217',
        ),
        isFalse,
      );
      expect(
        builtinSiteHotUsable(
          meta(libraryVersion: '20261217'),
          bundledLibraryVersion: '20261127',
        ),
        isTrue,
      );
      // 判据缺失不误杀。
      expect(builtinSiteHotUsable(meta()), isTrue);
    });

    test('版本比较与 roster 版本摘取', () {
      expect(compareSiteLibraryVersions('20261217', '20261127'), greaterThan(0));
      expect(compareSiteLibraryVersions('1.2', '1.10'), lessThan(0));
      expect(compareSiteLibraryVersions('2026.12', '2026.12.0'), 0);
      expect(
        siteLibraryRosterVersionOf('{"library_version":"20261127"}'),
        '20261127',
      );
      expect(siteLibraryRosterVersionOf('不是 json'), '');
    });

    test('meta 新字段往返，旧 meta 缺字段回落', () {
      final round = BuiltinSiteHotMeta.fromJson(
        meta(maxShell: 148, bundledSha: 'x', libraryVersion: '20261127')
            .toJson(),
      )!;
      expect(round.maxShellVersionCode, 148);
      expect(round.bundledSqlSha256, 'x');
      expect(round.libraryVersion, '20261127');
      final legacy = BuiltinSiteHotMeta.fromJson({
        'version': 1,
        'sqlSha256': 'a' * 64,
        'rosterSha256': 'b' * 64,
        'stationCount': 2,
      })!;
      expect(legacy.maxShellVersionCode, 0);
      expect(legacy.bundledSqlSha256, '');
    });
  });

  group('B7 直播成人门控', () {
    test('没开 18 内置只剩非成人源，默认源落非成人', () {
      final visible = LiveSources.visibleBuiltin(adultEnabled: false);
      expect(visible, isNotEmpty);
      expect(visible.every((s) => !s.adult), isTrue);
      expect(LiveSources.defaultSourceFor(adultEnabled: false).adult, isFalse);
      // 开 18 全集 29 源不变（直播只是直播内置定版）。
      expect(LiveSources.visibleBuiltin(adultEnabled: true), hasLength(29));
    });

    test('全屏成人档与成人档同摘', () {
      final channels = hmysFullscreenChannels();
      expect(
        channels.any((c) => c.source == DramaChannelSource.adultFeed),
        isTrue,
      );
      final gated = adultGatedChannels(channels, false);
      expect(
        gated.any(
          (c) =>
              c.source == DramaChannelSource.adultFeed ||
              c.source == DramaChannelSource.adult,
        ),
        isFalse,
      );
      expect(gated, isNotEmpty);
    });
  });

  group('B5 idj 类型白名单', () {
    IdjInstalledPlugin plugin(String id, String type) => IdjInstalledPlugin(
      entry: IdjPluginIndexEntry(
        pluginId: id,
        name: id,
        version: '1',
        type: type,
        adult: false,
        enabled: true,
        origin: 'test',
        fileHash: '',
        siteKey: 'idj_$id',
        installedAt: 0,
      ),
      manifest: IdjPluginManifest.fromJson({
        'id': id,
        'name': id,
        'version': '1',
        'type': type,
      }),
      damaged: false,
    );

    test('阅读区空集不并 idj，影视/短剧各认各的', () {
      final installed = [plugin('v1', 'video'), plugin('d1', 'shortdrama')];
      expect(pluginZoneEntriesFromInstalled(installed, types: const {}), isEmpty);
      expect(
        pluginZoneEntriesFromInstalled(installed, types: const {'video'})
            .map((e) => e.id),
        ['idj_v1'],
      );
      final drama = pluginZoneEntriesFromInstalled(
        installed,
        types: const {'shortdrama'},
      );
      expect(drama.map((e) => e.id), ['idj_d1']);
      expect(drama.single.group, SiteGridGroup.shortDrama);
    });
  });

  group('B6/B7 短剧站表标记与成人门', () {
    SourceEntry row(
      String id,
      String name, {
      Map<String, dynamic> extra = const {},
    }) => SourceEntry(
      id: id,
      name: name,
      kind: SourceKind.hopePlugin,
      extra: {'contentType': 'video', 'siteZone': 'plugin', ...extra},
    );

    test('Hope 短剧标记进短剧表，直播行不进点播表', () {
      registry.debugSetCustomForTest([
        row('hope_plugin:d1', '无名小站', extra: {'shortDrama': true}),
        row(
          'hope_plugin:l1',
          '直播站',
          extra: {'live': true, 'contentType': 'live'},
        ),
        row('hope_plugin:v1', '普通影视站'),
      ]);
      final drama = registry.visibleShortDramaSites(adultEnabled: true);
      expect(drama.map((s) => s.id), contains('hope_plugin:d1'));
      expect(drama.map((s) => s.id), isNot(contains('hope_plugin:l1')));
      final film = registry.visibleDramaSites();
      expect(film.map((s) => s.id), isNot(contains('hope_plugin:l1')));
      expect(film.map((s) => s.id), contains('hope_plugin:v1'));
    });

    test('没开 18：isAdult 标记短剧站不进表，开 18 恢复', () {
      registry.debugSetCustomForTest([
        row(
          'hope_plugin:a1',
          '夜色小站',
          extra: {'shortDrama': true, 'isAdult': true},
        ),
        row('hope_plugin:d2', '清爽短剧', extra: {'shortDrama': true}),
      ]);
      final off = registry.visibleShortDramaSites(adultEnabled: false);
      expect(off.map((s) => s.id), isNot(contains('hope_plugin:a1')));
      expect(off.map((s) => s.id), contains('hope_plugin:d2'));
      final on = registry.visibleShortDramaSites(adultEnabled: true);
      expect(on.map((s) => s.id), contains('hope_plugin:a1'));
    });

    test('Hope manifest 直播标记映射 live 不吞成 video', () {
      final manifest = {
        'id': 'live1',
        'name': '直播站',
        'version': '1',
        'runtime': 'js',
        'api': 1,
        'live': true,
        'baseUrl': 'https://example.com',
      };
      final archive = Archive()
        ..addFile(ArchiveFile.string('manifest.json', jsonEncode(manifest)))
        ..addFile(ArchiveFile.string('main.js', 'module.exports = {};'));
      final bundles = parseHopeBundles(ZipEncoder().encode(archive));
      expect(bundles.single.manifest.contentType, 'live');
    });
  });

  group('B7 弹窗成人判定认登记标记', () {
    test('站名无关键词但登记 isAdult，没开 18 不显示', () {
      final entries = <SiteGridEntry>[
        (
          id: 'x1',
          name: '夜色小站',
          zone: SiteGridZone.import,
          group: SiteGridGroup.shortDrama,
        ),
        (
          id: 'x2',
          name: '清爽站',
          zone: SiteGridZone.import,
          group: SiteGridGroup.shortDrama,
        ),
      ];
      final visible = visibleSiteGridEntries(
        entries,
        adultEnabled: false,
        isAdultEntry: (e) => e.id == 'x1',
      );
      expect(visible.map((e) => e.id), ['x2']);
      expect(
        visibleSiteGridEntries(
          entries,
          adultEnabled: true,
          isAdultEntry: (e) => e.id == 'x1',
        ),
        hasLength(2),
      );
    });
  });

  group('B8 市场重装清扫', () {
    SourceEntry marketRow(
      String id, {
      String pluginId = 'pkg1',
      String? stationId,
      String name = '站',
      SourceKind kind = SourceKind.pyImport,
    }) => SourceEntry(
      id: id,
      name: name,
      kind: kind,
      extra: {
        'pluginId': pluginId,
        'siteZone': 'plugin',
        if (stationId != null) 'marketStationId': stationId,
      },
    );

    test('同站重复只留最新，新版已删站扫掉，别人行不动', () {
      final rows = [
        marketRow('old1', stationId: 's1'),
        marketRow('gone', stationId: 's2'),
        marketRow('other', pluginId: 'pkg2', stationId: 's1'),
        marketRow('new1', stationId: 's1'),
      ];
      final stale = marketStaleRowIds(
        rows,
        pluginId: 'pkg1',
        keepStationIds: {'s1'},
      );
      expect(stale, containsAll(['old1', 'gone']));
      expect(stale, isNot(contains('new1')));
      expect(stale, isNot(contains('other')));
    });

    test('旧行无站身份按 kind+站名去重', () {
      final rows = [
        marketRow('legacy1', name: '同名站'),
        marketRow('legacy2', name: '同名站'),
        marketRow('jar1', name: '同名站', kind: SourceKind.jarImport),
      ];
      final stale = marketStaleRowIds(
        rows,
        pluginId: 'pkg1',
        keepStationIds: const {},
      );
      expect(stale, ['legacy1']);
    });
  });
}
