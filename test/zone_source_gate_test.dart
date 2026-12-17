import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/services/zone_source_gate.dart';

/// 源分区定版（2026-12-01）的决策级测试：
/// - 切换列表只在「有得切」时弹：可切换源数 0 / 只有当前一个 → 不弹；
/// - 首页头像按当前分类分流：影视切影视站、短剧/推荐/漫剧切短剧站，
///   网盘弹离线面板（2026-12-12 用户令：弹窗形态与站点列表
///   同款、内容是离线输入框；旧实现在小说/听书分类下点头像
///   误弹短剧站表是混列根源，本测试钉住不再回退）。
/// 2026-12-02 补：小说 / 听书两区有了自己的切换面（用户重申「各
/// 区域的源都可以切换」），头像分流改钉小说→小说源、听书→听书源；
/// 同日续补漫画区（用户点名「漫画没有站点列表弹窗切换」），分流
/// 改钉漫画→漫画源；阅读区判据（归区、成人分档可见性）在本文件
/// 一并钉住。
void main() {
  group('shouldOpenZoneSourcePicker', () {
    test('源数为 0 不弹', () {
      expect(shouldOpenZoneSourcePicker(0), isFalse);
    });

    test('只有当前在用这一个不弹', () {
      expect(shouldOpenZoneSourcePicker(1), isFalse);
    });

    test('两个起才弹', () {
      expect(shouldOpenZoneSourcePicker(2), isTrue);
      expect(shouldOpenZoneSourcePicker(17), isTrue);
    });

    test('负数按无源处理不弹', () {
      expect(shouldOpenZoneSourcePicker(-1), isFalse);
    });

    // 2026-12-14 鸿蒙群反馈定根：空壳模式下登记表影视站≈0、
    // 海阔插件区站十几个，首页影视入口曾只数登记表误判没站
    // 可切、点头像静默无反应恒停默认海阔站。闸门必须数弹窗
    // 整表（登记表＋海阔站），数整表时该场景必须弹。
    test('空壳场景：登记表 0 站＋海阔 18 站，数整表必须弹', () {
      const registryFilmCount = 0;
      const hikerCount = 18;
      expect(
        shouldOpenZoneSourcePicker(registryFilmCount + hikerCount),
        isTrue,
      );
      // 只数登记表正是旧 bug 的误判形态，钉住对照。
      expect(shouldOpenZoneSourcePicker(registryFilmCount), isFalse);
    });

    test('首页影视入口闸门数整表 entriesWithHiker，不许回退只数登记表', () {
      final home = File('lib/pages/home_page.dart').readAsStringSync();
      final filmOpener = home.substring(
        home.indexOf('_openFilmSiteListInner'),
        home.indexOf('弹窗里删/藏了当前影视站'),
      );
      expect(
        filmOpener,
        contains('shouldOpenZoneSourcePicker(entriesWithHiker.length)'),
      );
      expect(
        filmOpener,
        isNot(contains('shouldOpenZoneSourcePicker(entries.length)')),
      );
      // 初始区也按整表找当前站（当前站是海阔站时落扩展区）。
      expect(filmOpener, contains('entriesWithHiker\n              .where'));
    });
  });

  group('zoneSourcePickerUnavailableHint', () {
    test('0 站：明示还没有可切换站点并指路装站', () {
      final hint = zoneSourcePickerUnavailableHint(
        zoneLabel: '影视',
        switchableCount: 0,
      );
      expect(hint, contains('影视区还没有可切换的站点'));
      expect(hint, contains('插件市场'));
    });

    test('只剩当前一站：点名当前站并指路装站', () {
      final hint = zoneSourcePickerUnavailableHint(
        zoneLabel: '影视',
        switchableCount: 1,
        currentSiteName: '51黑料网',
      );
      expect(hint, contains('只有「51黑料网」一个站点'));
      expect(hint, contains('没有其他站可切'));
      expect(hint, contains('插件市场'));
    });

    test('只剩一站但站名未知：不编名，仍明示', () {
      final hint = zoneSourcePickerUnavailableHint(
        zoneLabel: '短剧',
        switchableCount: 1,
      );
      expect(hint, contains('短剧区现在只有一个站点'));
      expect(hint, contains('插件市场'));
    });
  });

  group('homeAvatarSiteActionForTabLabel', () {
    test('影视分类切影视站', () {
      expect(homeAvatarSiteActionForTabLabel('影视'), HomeAvatarSiteAction.film);
    });

    test('短剧分类切短剧站', () {
      expect(homeAvatarSiteActionForTabLabel('短剧'), HomeAvatarSiteAction.drama);
    });

    test('推荐与漫剧的内容源就是短剧站，沿用短剧切换面', () {
      expect(homeAvatarSiteActionForTabLabel('推荐'), HomeAvatarSiteAction.drama);
      expect(homeAvatarSiteActionForTabLabel('漫剧'), HomeAvatarSiteAction.drama);
    });

    test('小说切小说源、听书切听书源（各区切各区的源）', () {
      expect(homeAvatarSiteActionForTabLabel('小说'), HomeAvatarSiteAction.novel);
      expect(homeAvatarSiteActionForTabLabel('听书'), HomeAvatarSiteAction.audio);
    });

    test('漫画切漫画源（各区切各区的源）', () {
      expect(homeAvatarSiteActionForTabLabel('漫画'), HomeAvatarSiteAction.comic);
    });

    test('网盘弹离线面板（不是站点列表）', () {
      expect(homeAvatarSiteActionForTabLabel('网盘'), HomeAvatarSiteAction.pan);
    });

    test('null 与未知标签不弹', () {
      expect(homeAvatarSiteActionForTabLabel(null), HomeAvatarSiteAction.none);
      expect(
        homeAvatarSiteActionForTabLabel('不存在的分类'),
        HomeAvatarSiteAction.none,
      );
      expect(homeAvatarSiteActionForTabLabel(''), HomeAvatarSiteAction.none);
    });
  });

  group('readingZoneAcceptsContentType', () {
    test('小说区只收 novel', () {
      expect(
        readingZoneAcceptsContentType(ReadingZone.novel, ContentType.novel),
        isTrue,
      );
      for (final type in [
        ContentType.audio,
        ContentType.music,
        ContentType.comic,
        ContentType.video,
        ContentType.mixed,
      ]) {
        expect(
          readingZoneAcceptsContentType(ReadingZone.novel, type),
          isFalse,
          reason: '$type 不该进小说区',
        );
      }
    });

    test('听书区只收 audio，music 已删不收', () {
      expect(
        readingZoneAcceptsContentType(ReadingZone.audio, ContentType.audio),
        isTrue,
      );
      expect(
        readingZoneAcceptsContentType(ReadingZone.audio, ContentType.music),
        isFalse,
      );
      for (final type in [
        ContentType.novel,
        ContentType.comic,
        ContentType.video,
        ContentType.mixed,
      ]) {
        expect(
          readingZoneAcceptsContentType(ReadingZone.audio, type),
          isFalse,
          reason: '$type 不该进听书区',
        );
      }
    });

    test('漫画区只收 comic（music 不串入漫画）', () {
      expect(
        readingZoneAcceptsContentType(ReadingZone.comic, ContentType.comic),
        isTrue,
      );
      for (final type in [
        ContentType.novel,
        ContentType.audio,
        ContentType.music,
        ContentType.video,
        ContentType.mixed,
      ]) {
        expect(
          readingZoneAcceptsContentType(ReadingZone.comic, type),
          isFalse,
          reason: '$type 不该进漫画区',
        );
      }
    });
  });

  group('readingZoneAcceptsEntry', () {
    SourceEntry entry({
      required String id,
      SourceKind kind = SourceKind.legadoImport,
      String type = 'novel',
      bool enabled = true,
      Map<String, dynamic> extra = const {},
    }) => SourceEntry(
      id: id,
      name: id,
      kind: kind,
      enabled: enabled,
      extra: {'contentType': type, ...extra},
    );

    test('本区类型 + 引擎可消费 kind 进名单', () {
      expect(
        readingZoneAcceptsEntry(ReadingZone.novel, entry(id: 'a')),
        isTrue,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'b', kind: SourceKind.pyImport),
        ),
        isTrue,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.audio,
          entry(id: 'c', kind: SourceKind.jarImport, type: 'audio'),
        ),
        isTrue,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.audio,
          entry(id: 'd', kind: SourceKind.legadoImport, type: 'music'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.comic,
          entry(id: 'e', kind: SourceKind.legadoImport, type: 'comic'),
        ),
        isTrue,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.comic,
          entry(id: 'f', kind: SourceKind.pyImport, type: 'comic'),
        ),
        isTrue,
      );
    });

    test('跨区类型不串入', () {
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'a', type: 'audio'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.audio,
          entry(id: 'b', type: 'novel'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'c', type: 'mixed'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.audio,
          entry(id: 'd', type: 'video'),
        ),
        isFalse,
      );
      // 漫画条目不串入小说 / 听书，小说 / 听书条目不串入漫画。
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'e', type: 'comic'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.audio,
          entry(id: 'f', type: 'comic'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.comic,
          entry(id: 'g', type: 'novel'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.comic,
          entry(id: 'h', type: 'audio'),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.comic,
          entry(id: 'i', type: 'music'),
        ),
        isFalse,
      );
    });

    test('禁用条目与不可消费 kind 不进名单', () {
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'a', enabled: false),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'b', kind: SourceKind.customMaccms),
        ),
        isFalse,
      );
      expect(
        readingZoneAcceptsEntry(
          ReadingZone.novel,
          entry(id: 'c', kind: SourceKind.cloudDrive),
        ),
        isFalse,
      );
    });
  });

  group('readingZoneIsAdultEntry', () {
    test('isAdult 标记与 🔞 前缀都认，无标记不认', () {
      expect(
        readingZoneIsAdultEntry(
          const SourceEntry(
            id: 'a',
            name: '普通书源',
            kind: SourceKind.legadoImport,
            extra: {'contentType': 'novel', 'isAdult': true},
          ),
        ),
        isTrue,
      );
      expect(
        readingZoneIsAdultEntry(
          const SourceEntry(
            id: 'b',
            name: '🔞有声小说',
            kind: SourceKind.legadoImport,
            extra: {'contentType': 'audio'},
          ),
        ),
        isTrue,
      );
      expect(
        readingZoneIsAdultEntry(
          const SourceEntry(
            id: 'c',
            name: '普通书源',
            kind: SourceKind.legadoImport,
            extra: {'contentType': 'novel'},
          ),
        ),
        isFalse,
      );
    });
  });

  group('coreReadingSiteInZone', () {
    test('按核心登记类型归区，跨区不串', () {
      expect(coreReadingSiteInZone('aabook', ReadingZone.novel), isTrue);
      expect(coreReadingSiteInZone('yinse', ReadingZone.novel), isTrue);
      expect(coreReadingSiteInZone('hsvoice31', ReadingZone.audio), isTrue);
      expect(coreReadingSiteInZone('ximalaya', ReadingZone.audio), isTrue);
      expect(coreReadingSiteInZone('aabook', ReadingZone.audio), isFalse);
      expect(coreReadingSiteInZone('ximalaya', ReadingZone.novel), isFalse);
      // 漫画站不进小说 / 听书任何一区，只进漫画区。
      expect(coreReadingSiteInZone('kuaikan', ReadingZone.novel), isFalse);
      expect(coreReadingSiteInZone('kuaikan', ReadingZone.audio), isFalse);
      expect(coreReadingSiteInZone('kuaikan', ReadingZone.comic), isTrue);
      expect(coreReadingSiteInZone('55comics', ReadingZone.comic), isTrue);
      expect(coreReadingSiteInZone('modu18', ReadingZone.comic), isTrue);
      // 小说 / 听书站不进漫画区。
      expect(coreReadingSiteInZone('aabook', ReadingZone.comic), isFalse);
      expect(coreReadingSiteInZone('ximalaya', ReadingZone.comic), isFalse);
      expect(coreReadingSiteInZone('no-such-site', ReadingZone.novel), isFalse);
      expect(coreReadingSiteInZone('no-such-site', ReadingZone.comic), isFalse);
    });
  });
}
