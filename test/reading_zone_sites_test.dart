import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/reading_zone_sites.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/services/zone_source_gate.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

/// 小说 / 听书 / 漫画区站表组表测试（2026-12-02，漫画同日续补）：
/// 钉住「各有各的源都在各自区域显示站点列表」——
/// - 小说区站表 = 多源合并默认项 + 小说核心站全集（含成人小说站）
///   + 小说导入源；听书区、漫画区同理；
/// - 跨区源（听书站进小说表、小说站进听书表、漫画站进小说表、
///   小说站进漫画表）不串入；
/// - 成人核心站按境界分档锁过滤（与影视区同一把锁）：锁临时关闭
///   时全数在表、锁生效时未解锁的不出现；导入成人源不受境界控制；
/// - 被站源管理关掉的核心站不进表；
/// - 当前源持久化一区一把、互不干扰，选「多源合并」等价清键。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  SourceEntry entry({
    required String id,
    String name = '',
    SourceKind kind = SourceKind.legadoImport,
    String type = 'novel',
    bool enabled = true,
    Map<String, dynamic> extra = const {},
  }) => SourceEntry(
    id: id,
    name: name.isEmpty ? id : name,
    kind: kind,
    enabled: enabled,
    extra: {'contentType': type, ...extra},
  );

  List<String> idsOf(List<SiteGridEntry> entries) => [
    for (final entry in entries) entry.id,
  ];

  group('readingZoneSiteEntries 小说区', () {
    test('默认项打头 + 核心小说站全集（含 13 个成人站）', () {
      final entries = readingZoneSiteEntries(ReadingZone.novel, const []);
      final ids = idsOf(entries);
      expect(ids.first, readingZoneMergedSiteId);
      // 核心小说站 14 个全在（含成人站：锁临时关闭时不硬藏）。
      for (final id in [
        '1000novel',
        '69story',
        'aabook',
        'buliang',
        'canovel',
        'cheniyo',
        'cjg',
        'h528',
        'hwg4',
        'jywx2',
        'lbwen',
        'ssxxs',
        'ylxs',
        'yinse',
      ]) {
        expect(ids, contains(id), reason: '小说核心站 $id 应在小说区站表');
      }
      expect(ids.length, 1 + 14);
    });

    test('登记行按 siteZone 分区 + WASM 书源进小说表（全区检查）', () {
      final entries = readingZoneSiteEntries(ReadingZone.novel, [
        entry(
          id: 'seed_legado_a',
          extra: {'sqlManaged': true, 'bundled': true},
        ),
        entry(id: 'plugin:seed_legado_a'),
        entry(id: 'my_novel'),
        entry(id: 'wasm_book', kind: SourceKind.wasmPlugin),
      ]);
      SiteGridZone zoneOf(String id) =>
          entries.firstWhere((entry) => entry.id == id).zone;
      expect(zoneOf('seed_legado_a'), SiteGridZone.builtin);
      expect(zoneOf('plugin:seed_legado_a'), SiteGridZone.import);
      expect(zoneOf('my_novel'), SiteGridZone.import);
      expect(zoneOf('wasm_book'), SiteGridZone.import);
    });

    test('成人核心站进成人小说组、普通站进小说组', () {
      final entries = readingZoneSiteEntries(ReadingZone.novel, const []);
      SiteGridGroup groupOf(String id) =>
          entries.firstWhere((entry) => entry.id == id).group;
      expect(groupOf('aabook'), SiteGridGroup.adultNovel);
      expect(groupOf('ylxs'), SiteGridGroup.novel);
      expect(groupOf('yinse'), SiteGridGroup.adultNovel);
      expect(groupOf('1000novel'), SiteGridGroup.adultNovel);
      // 核心站都在内置区。
      expect(
        entries.firstWhere((entry) => entry.id == 'aabook').zone,
        SiteGridZone.builtin,
      );
    });

    test('听书/漫画/视频核心站不串入小说表', () {
      final ids = idsOf(readingZoneSiteEntries(ReadingZone.novel, const []));
      for (final id in [
        'tingyou',
        'hsvoice31',
        'hysxs',
        'ximalaya',
        'hongguo',
        'shuyinfm',
        'kuaikan',
        'tencent',
        'modu18',
      ]) {
        expect(ids, isNot(contains(id)), reason: '$id 不该进小说区站表');
      }
    });

    test('小说导入源进导入区，听书导入源不串入', () {
      final entries = readingZoneSiteEntries(ReadingZone.novel, [
        entry(id: 'my-novel', type: 'novel'),
        entry(id: 'my-audio', type: 'audio'),
        entry(id: 'my-video', kind: SourceKind.pyImport, type: 'video'),
        entry(id: 'my-adult-novel', name: '🔞深夜书屋', type: 'novel'),
      ]);
      final ids = idsOf(entries);
      expect(ids, contains('my-novel'));
      expect(ids, contains('my-adult-novel'));
      expect(ids, isNot(contains('my-audio')));
      expect(ids, isNot(contains('my-video')));
      final imported = entries.firstWhere((e) => e.id == 'my-novel');
      expect(imported.zone, SiteGridZone.import);
      expect(imported.group, SiteGridGroup.novel);
      final adult = entries.firstWhere((e) => e.id == 'my-adult-novel');
      expect(adult.group, SiteGridGroup.adultNovel);
    });
  });

  group('readingZoneSiteEntries 听书区', () {
    test('核心听书站全集（含 4 个成人站），分组正确', () {
      final entries = readingZoneSiteEntries(ReadingZone.audio, const []);
      final ids = idsOf(entries);
      expect(ids.first, readingZoneMergedSiteId);
      for (final id in [
        'tingyou',
        'hsvoice31',
        'hysxs',
        'ximalaya',
        'hongguo',
        'shuyinfm',
        'tingshuwang',
        'lrts',
        'bilibili',
        'yuntu',
        'bookan',
        'asmrmoon',
        'asmrhoney',
      ]) {
        expect(ids, contains(id), reason: '听书核心站 $id 应在听书区站表');
      }
      expect(ids.length, 1 + 14); // 多源合并 + 13 核心听书站 + 1 jar 飞卢听书
      SiteGridGroup groupOf(String id) =>
          entries.firstWhere((entry) => entry.id == id).group;
      expect(groupOf('ximalaya'), SiteGridGroup.audio);
      expect(groupOf('tingshuwang'), SiteGridGroup.audio);
      expect(groupOf('hsvoice31'), SiteGridGroup.adultAudio);
      expect(groupOf('hysxs'), SiteGridGroup.adultAudio);
      expect(groupOf('asmrmoon'), SiteGridGroup.adultAudio);
      expect(groupOf('asmrhoney'), SiteGridGroup.adultAudio);
    });

    test('小说核心站不串入听书表；music 导入源归听书', () {
      final entries = readingZoneSiteEntries(ReadingZone.audio, [
        entry(id: 'my-music', type: 'music'),
        entry(id: 'my-novel', type: 'novel'),
      ]);
      final ids = idsOf(entries);
      expect(ids, contains('my-music'));
      expect(ids, isNot(contains('my-novel')));
      expect(ids, isNot(contains('aabook')));
      expect(ids, isNot(contains('yinse')));
    });
  });

  group('readingZoneSiteEntries 漫画区', () {
    test('默认项打头 + 核心漫画站全集（含 4 个成人站）', () {
      final entries = readingZoneSiteEntries(ReadingZone.comic, const []);
      final ids = idsOf(entries);
      expect(ids.first, readingZoneMergedSiteId);
      // 核心漫画站 11 个全在（含成人站：锁临时关闭时不硬藏）。
      for (final id in [
        '55comics',
        'csmanhua',
        'dongmanla',
        'ho5ho',
        'kmh001',
        'kuaikan',
        'kxmanhua',
        'mhbl',
        'modu18',
        'nnhanman',
        'tencent',
      ]) {
        expect(ids, contains(id), reason: '漫画核心站 $id 应在漫画区站表');
      }
      expect(ids.length, 1 + 11);
    });

    test('成人核心站进成人漫画组、普通站进漫画组', () {
      final entries = readingZoneSiteEntries(ReadingZone.comic, const []);
      SiteGridGroup groupOf(String id) =>
          entries.firstWhere((entry) => entry.id == id).group;
      expect(groupOf('kuaikan'), SiteGridGroup.comic);
      expect(groupOf('tencent'), SiteGridGroup.comic);
      expect(groupOf('55comics'), SiteGridGroup.adultComic);
      expect(groupOf('csmanhua'), SiteGridGroup.adultComic);
      expect(groupOf('ho5ho'), SiteGridGroup.adultComic);
      expect(groupOf('modu18'), SiteGridGroup.adultComic);
      expect(
        entries.firstWhere((entry) => entry.id == 'kuaikan').zone,
        SiteGridZone.builtin,
      );
    });

    test('小说/听书核心站不串入漫画表', () {
      final ids = idsOf(readingZoneSiteEntries(ReadingZone.comic, const []));
      for (final id in [
        'aabook',
        'yinse',
        '1000novel',
        'tingyou',
        'hsvoice31',
        'ximalaya',
        'asmrhoney',
      ]) {
        expect(ids, isNot(contains(id)), reason: '$id 不该进漫画区站表');
      }
    });

    test('漫画导入源进导入区，小说/听书/music 导入源不串入', () {
      final entries = readingZoneSiteEntries(ReadingZone.comic, [
        entry(id: 'my-comic', type: 'comic'),
        entry(id: 'my-adult-comic', name: '🔞深夜漫画', type: 'comic'),
        entry(id: 'my-novel', type: 'novel'),
        entry(id: 'my-audio', type: 'audio'),
        entry(id: 'my-music', type: 'music'),
      ]);
      final ids = idsOf(entries);
      expect(ids, contains('my-comic'));
      expect(ids, contains('my-adult-comic'));
      expect(ids, isNot(contains('my-novel')));
      expect(ids, isNot(contains('my-audio')));
      expect(ids, isNot(contains('my-music')));
      final imported = entries.firstWhere((e) => e.id == 'my-comic');
      expect(imported.zone, SiteGridZone.import);
      expect(imported.group, SiteGridGroup.comic);
      final adult = entries.firstWhere((e) => e.id == 'my-adult-comic');
      expect(adult.group, SiteGridGroup.adultComic);
    });

    test('核心站表与组表口径一致：组表只用登记类型判区', () {
      final expected = {
        for (final id in coreReadingSiteIds)
          if (coreReadingKinds[id] == 'comic') id,
      };
      final entries = readingZoneSiteEntries(ReadingZone.comic, const []);
      final builtinIds = {
        for (final entry in entries)
          if (entry.zone == SiteGridZone.builtin &&
              entry.id != readingZoneMergedSiteId)
            entry.id,
      };
      expect(builtinIds, expected);
    });
  });

  group('无门禁：成人核心站全部进表（空壳版去游戏，2026-12-10）', () {
    test('小说区：成人核心站全部在表', () {
      final novelIds = idsOf(
        readingZoneSiteEntries(ReadingZone.novel, const []),
      );
      expect(novelIds, contains('aabook'));
      expect(novelIds, contains('1000novel'));
      expect(novelIds, contains('yinse'));
      expect(novelIds.length, 1 + 14);
    });

    test('听书区：成人核心站全部在表', () {
      final audioIds = idsOf(
        readingZoneSiteEntries(ReadingZone.audio, const []),
      );
      expect(audioIds, contains('ximalaya'));
      expect(audioIds, contains('tingshuwang'));
      expect(audioIds, contains('hsvoice31'));
      expect(audioIds, contains('hysxs'));
      expect(audioIds, contains('asmrmoon'));
      expect(audioIds, contains('asmrhoney'));
      expect(audioIds.length, 1 + 14); // 多源合并 + 13 核心听书站 + 1 jar 飞卢听书
    });

    test('导入成人源在表', () {
      final entries = readingZoneSiteEntries(ReadingZone.novel, [
        entry(id: 'imp-adult', name: '🔞导入成人书', type: 'novel'),
      ]);
      expect(idsOf(entries), contains('imp-adult'));
    });

    test('漫画区：成人漫画站全部在表', () {
      final at = idsOf(readingZoneSiteEntries(ReadingZone.comic, const []));
      expect(at, contains('kuaikan'));
      expect(at, contains('tencent'));
      for (final id in ['55comics', 'csmanhua', 'ho5ho', 'modu18']) {
        expect(at, contains(id), reason: '$id 应进漫画表');
      }
      expect(at.length, 1 + 11);
    });

    test('无回归：加漫画区后小说/听书表构成不变', () {
      // 两区表长与补漫画前一致（默认项 + 可见核心站）：小说 1 + 14、
      // 听书 1 + 13（门禁已删，成人站全数在表）。
      final novelIds = idsOf(
        readingZoneSiteEntries(ReadingZone.novel, const []),
      );
      expect(novelIds.length, 1 + 14);
      final audioIds = idsOf(
        readingZoneSiteEntries(ReadingZone.audio, const []),
      );
      expect(audioIds.length, 1 + 14); // 多源合并 + 13 核心听书站 + 1 jar 飞卢听书
      // 漫画核心站不因新区分流漏进这两张表。
      for (final id in ['kuaikan', '55comics', 'modu18']) {
        expect(novelIds, isNot(contains(id)));
        expect(audioIds, isNot(contains(id)));
      }
    });
  });

  group('站源管理开关与去重', () {
    test('被关掉的核心站不进表（注入判定）', () {
      final entries = readingZoneSiteEntries(
        ReadingZone.novel,
        const [],
        isBuiltinEnabled: (id) => id != 'aabook',
      );
      final ids = idsOf(entries);
      expect(ids, isNot(contains('aabook')));
      expect(ids, contains('ylxs'));
    });

    test('登记行与核心站撞 id 只出一行（核心优先）', () {
      final entries = readingZoneSiteEntries(ReadingZone.novel, [
        entry(id: 'aabook', type: 'novel'),
      ]);
      expect(idsOf(entries).where((id) => id == 'aabook').length, 1);
      expect(
        entries.firstWhere((e) => e.id == 'aabook').zone,
        SiteGridZone.builtin,
      );
    });

    test('被关掉的漫画核心站不进漫画表（注入判定）', () {
      final entries = readingZoneSiteEntries(
        ReadingZone.comic,
        const [],
        isBuiltinEnabled: (id) => id != 'kuaikan',
      );
      final ids = idsOf(entries);
      expect(ids, isNot(contains('kuaikan')));
      expect(ids, contains('tencent'));
    });

    test('站库漫画 legado 行与核心站同表共存（id 不撞、都出一行）', () {
      // 站库 zone='comic' 的 5 个 legado 书源进登记表后就是这种
      // 形态：与 11 个核心站同表、互不去重。
      final entries = readingZoneSiteEntries(ReadingZone.comic, [
        entry(id: 'seed_legado_7621_0', name: '🐸漫蛙', type: 'comic'),
      ]);
      final ids = idsOf(entries);
      expect(ids, contains('seed_legado_7621_0'));
      expect(ids.length, 1 + 11 + 1);
    });
  });

  group('当前源持久化', () {
    test('一区一把、互不干扰；选多源合并等价清键', () async {
      await saveReadingZoneSiteId(ReadingZone.novel, 'yinse');
      await saveReadingZoneSiteId(ReadingZone.audio, 'hsvoice31');
      await saveReadingZoneSiteId(ReadingZone.comic, 'kuaikan');
      expect(await savedReadingZoneSiteId(ReadingZone.novel), 'yinse');
      expect(await savedReadingZoneSiteId(ReadingZone.audio), 'hsvoice31');
      expect(await savedReadingZoneSiteId(ReadingZone.comic), 'kuaikan');

      await saveReadingZoneSiteId(ReadingZone.novel, readingZoneMergedSiteId);
      expect(await savedReadingZoneSiteId(ReadingZone.novel), isNull);
      expect(await savedReadingZoneSiteId(ReadingZone.audio), 'hsvoice31');
      expect(await savedReadingZoneSiteId(ReadingZone.comic), 'kuaikan');

      await saveReadingZoneSiteId(ReadingZone.audio, null);
      expect(await savedReadingZoneSiteId(ReadingZone.audio), isNull);
      expect(await savedReadingZoneSiteId(ReadingZone.comic), 'kuaikan');

      await saveReadingZoneSiteId(ReadingZone.comic, readingZoneMergedSiteId);
      expect(await savedReadingZoneSiteId(ReadingZone.comic), isNull);
    });

    test('没存过时回 null（默认合并态）', () async {
      expect(await savedReadingZoneSiteId(ReadingZone.novel), isNull);
      expect(await savedReadingZoneSiteId(ReadingZone.audio), isNull);
      expect(await savedReadingZoneSiteId(ReadingZone.comic), isNull);
    });

    test('核心站表与组表口径一致：组表只用登记类型判区', () {
      // 防回归：组表的小说核心站集合必须恰好等于登记类型为 novel
      // 的核心站集合，不多不少。
      final expected = {
        for (final id in coreReadingSiteIds)
          if (coreReadingKinds[id] == 'novel') id,
      };
      final entries = readingZoneSiteEntries(ReadingZone.novel, const []);
      final builtinIds = {
        for (final entry in entries)
          if (entry.zone == SiteGridZone.builtin &&
              entry.id != readingZoneMergedSiteId)
            entry.id,
      };
      expect(builtinIds, expected);
    });
  });
}
