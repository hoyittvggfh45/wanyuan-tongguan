import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/site_grid_dialog.dart';
import 'drama_site_content.dart';
import 'source_registry.dart';
import 'zone_source_gate.dart';

/// 小说 / 听书 / 漫画三区的站表组表与「当前源」持久化（2026-12-02
/// 补小说 / 听书，用户重申「各区域的源都可以切换」；同日续补漫画，
/// 用户点名「漫画没有站点列表弹窗切换」，同一套接法）。
///
/// 归区判据一律走 [zone_source_gate] 单点（核心站按登记类型、
/// 登记条目按 contentType、成人分档过同一把境界锁），本文件只做
/// 组表与存取，不另判区。切换面（首页头像弹窗）与本区站点列表
/// 显示用的是同一份表，不许两处各组一份。
///
/// 三区的默认态是「多源合并」（小说 tab 的合并分类 + 番茄流、
/// 听书 tab 的番茄流 + 成人轨道、漫画 tab 的书城流 + 成人轨道，
/// 都是多源消费）：站表第一项就是它（[readingZoneMergedSiteId]），
/// 选中它即回到默认态；选中某个具体源后，本区 tab 改画该源自己
/// 的分类与目录（消费端在 home_page 的 ReadingSiteGrid），与
/// 影视 / 短剧「选站即换当前站」的口径一致。

/// 「多源合并（默认）」伪源 id：不是真站，只出现在阅读区站表里
/// 占一个可选项；持久化里选中它等价于无选择（存取时互相转换）。
const readingZoneMergedSiteId = '__merged__';

/// 内置区里的 jar 听书站（2026-12-03 用户令「飞卢听书怎么没有内置
/// 进来」）：站点库把这几个站的 kind 记成 jarImport，按区判据只
/// 进「导入区」——用户要它在听书区的内置区里直接看到。
///
/// id 与站点库登记行（`stations.site_id`）逐字一致，消费端照旧按
/// 登记表把该 id 解析成 jar 源，这里只改它出在哪一组，不动取数。
/// 成人站不在此列（成人区照旧按境界锁走导入区那一套）。
const List<({String id, String name, ReadingZone zone})>
builtinJarReadingStations = [
  (id: 'jar:zakatv:go_tingshu', name: '飞卢听书', zone: ReadingZone.audio),
];

/// 阅读区站表（纯函数，可单测）：「多源合并」默认项 + 本区内置
/// 核心站（内置区）+ 本区导入源（导入区），只列本区源，跨区源
/// 不串入。
///
/// - 内置区：核心阅读站按登记顺序出；被站源管理关掉的
///   （[isBuiltinEnabled] 为假）不列；成人站按区判据的分档可见性
///   过滤（[coreReadingSiteVisibleInZone]，与影视区同一把锁：
///   锁生效且修为不够时完全不出现，锁临时关闭时全数出现）。
///   分组按成人拆：普通进「小说 / 听书 / 漫画」组、成人进「成人
///   小说 / 成人听书 / 成人漫画」组。
/// - 导入区：登记条目按区判据（[readingZoneAcceptsEntry]）过滤
///   ——已启用、类型归本区、引擎可消费；照影视区规矩不受境界
///   控制，任何修为全数列出；分组同内置区按成人拆。
/// - 同 id 只出一行：核心站优先，登记行与核心站撞 id 时不重复列
///   （消费端按核心阅读客户端解析该 id，与核心站表口径一致）。
List<SiteGridEntry> readingZoneSiteEntries(
  ReadingZone zone,
  List<SourceEntry> customEntries, {
  bool Function(String siteId)? isBuiltinEnabled,
}) {
  final isEnabled =
      isBuiltinEnabled ?? SourceRegistry.instance.isBuiltinEnabled;
  final plainGroup = switch (zone) {
    ReadingZone.novel => SiteGridGroup.novel,
    ReadingZone.audio => SiteGridGroup.audio,
    ReadingZone.comic => SiteGridGroup.comic,
  };
  final adultGroup = switch (zone) {
    ReadingZone.novel => SiteGridGroup.adultNovel,
    ReadingZone.audio => SiteGridGroup.adultAudio,
    ReadingZone.comic => SiteGridGroup.adultComic,
  };
  final entries = <SiteGridEntry>[
    (
      id: readingZoneMergedSiteId,
      name: '多源合并（默认）',
      zone: SiteGridZone.builtin,
      group: plainGroup,
    ),
  ];
  final seen = <String>{readingZoneMergedSiteId};
  for (final id in coreReadingSiteIds) {
    if (!coreReadingSiteInZone(id, zone)) continue;
    if (!isEnabled(id)) continue;
    if (!seen.add(id)) continue;
    entries.add((
      id: id,
      name: coreReadingSiteNames[id] ?? id,
      zone: SiteGridZone.builtin,
      group: coreAdultReadingSiteIds.contains(id) ? adultGroup : plainGroup,
    ));
  }
  for (final entry in builtinJarReadingStations) {
    if (entry.zone != zone) continue;
    if (!seen.add(entry.id)) continue;
    entries.add((
      id: entry.id,
      name: entry.name,
      zone: SiteGridZone.builtin,
      group: plainGroup,
    ));
  }
  for (final entry in customEntries) {
    if (!readingZoneAcceptsEntry(zone, entry)) continue;
    if (!seen.add(entry.id)) continue;
    // 内置区与站点安装区隔开（2026-12-15 用户令，影视/短剧已接、
    // 阅读三区补齐）：登记行按 siteZone 分区——随包站点库行进
    // 内置区、插件库/市场装的行进扩展区、自导行进导入区，
    // 同站双行各在各区不挤一堆。
    final entryZone = switch (siteDisplayZoneOfEntry(entry)) {
      'plugin' => SiteGridZone.plugin,
      'builtin' => SiteGridZone.builtin,
      _ => SiteGridZone.import,
    };
    entries.add((
      id: entry.id,
      name: entry.name,
      zone: entryZone,
      group: readingZoneIsAdultEntry(entry) ? adultGroup : plainGroup,
    ));
  }
  return entries;
}

/// 读本区保存过的「当前源」：没存过、或存的就是「多源合并」时
/// 返回 null（= 默认合并态）。读不到（存储异常）按没存过处理，
/// 不让首页崩。
Future<String?> savedReadingZoneSiteId(ReadingZone zone) async {
  try {
    final preferences = await SharedPreferences.getInstance();
    final saved = preferences.getString(zone.preferenceKey);
    if (saved == null || saved.isEmpty || saved == readingZoneMergedSiteId) {
      return null;
    }
    return saved;
  } catch (_) {
    return null;
  }
}

/// 存本区「当前源」：传 null 或「多源合并」伪 id 都清键（回默认
/// 合并态）；写失败静默（下次进来按没存过处理，不崩）。
Future<void> saveReadingZoneSiteId(ReadingZone zone, String? siteId) async {
  try {
    final preferences = await SharedPreferences.getInstance();
    if (siteId == null || siteId == readingZoneMergedSiteId) {
      await preferences.remove(zone.preferenceKey);
    } else {
      await preferences.setString(zone.preferenceKey, siteId);
    }
  } catch (_) {}
}
