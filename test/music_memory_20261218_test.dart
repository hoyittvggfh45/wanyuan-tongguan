import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/drama_site_play.dart';
import 'package:fqapp/services/drama_site_search.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/pages/source_management_page.dart';
import 'package:fqapp/services/nonvideo_play.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:fqapp/services/source_registry.dart';

// 2026-12-18 用户报：第一删音乐又添加回来；添加的小说/听书/漫画
// 没有记忆播放。本文件钉两件事：
// 1. 音乐残留全摘——市场 music 分类不可装、综合搜索不收 music 站、
//    music 不再按听书形态打开、入架 kind 落隐藏桶不冒充听书。
// 2. 添加源记忆播放的章节定位——history chapterId 先认、episode 兜底。

MarketPluginEntry _marketEntry(String category) => MarketPluginEntry(
  pluginId: 'com.fanren.plugin.jar.music1',
  name: '音乐站',
  version: '1.0.0',
  url: 'https://example.com/a.exe',
  format: 'fxp1',
  sha256: '',
  size: 0,
  stations: 1,
  category: category,
  updatedAt: '',
);

SourceEntry _entry(String id, ContentType type) => SourceEntry(
  id: id,
  name: id,
  kind: SourceKind.pyImport,
  extra: {'contentType': type.key},
);

void main() {
  test('市场音乐分类已删：不可装、不进自动更新目标', () {
    for (final category in ['音乐', 'music']) {
      final entry = _marketEntry(category);
      expect(entry.isRemovedCategory, isTrue, reason: category);
      expect(entry.installable, isFalse, reason: category);
      expect(
        marketAutoUpdateTargets([entry], {entry.pluginId: '0.9.0'}),
        isEmpty,
        reason: category,
      );
    }
  });

  test('综合搜索不收 music 站，其余类型照常', () {
    final targets = globalSearchTargets(
      dramaSiteRows: const <DramaSite>[],
      customEntries: [
        _entry('music1', ContentType.music),
        _entry('novel1', ContentType.novel),
        _entry('audio1', ContentType.audio),
        _entry('comic1', ContentType.comic),
      ],
      isBuiltinEnabled: (_) => true,
      includeReadingCore: false,
    );
    expect(targets.map((t) => t.id), ['novel1', 'audio1', 'comic1']);
  });

  test('music 不按听书打开、入架不冒充听书', () {
    expect(registeredPlayTypeFor(ContentType.music), isNull);
    expect(registeredPlayTypeFor(ContentType.audio), RegisteredPlayType.audio);
    expect(engineShelfKindFor(ContentType.music), 'music');
    expect(engineShelfKindFor(ContentType.audio), 'audio');
  });

  test('音乐存量清理：市场全部/已装判据/站源管理/站点库建行全不露脸', () {
    // 「全部插件」也不列已删分类与音乐工具包。
    for (final category in ['音乐', 'music', 'app', 'env']) {
      expect(
        _marketEntry(category).matchesMarketCategory('全部插件'),
        isFalse,
        reason: category,
      );
    }
    // 挂 app 分类的音乐工具（存量已装）按名字认出。
    MarketPluginEntry named(String name, String id) => MarketPluginEntry(
      pluginId: id,
      name: name,
      version: '1.0.0',
      url: 'https://example.com/a.exe',
      format: '',
      sha256: '',
      size: 0,
      stations: 0,
      category: 'app',
      updatedAt: '',
    );
    expect(named('洛雪同步', 'com.fanren.app.lx').isMusicEntry, isTrue);
    expect(named('Go Music DL 音乐下载', 'com.fanren.app.gmd').isMusicEntry, isTrue);
    expect(named('文件管理器', 'com.fanren.app.fm').isMusicEntry, isFalse);
    // 站源管理分组不收 music 行。
    final groups = managementTechGroups([
      _entry('music1', ContentType.music),
      _entry('audio1', ContentType.audio),
    ]);
    final ids = [for (final g in groups) ...g.entries.map((e) => e.id)];
    expect(ids, ['audio1']);
    // 站点库建行跳过 music 站，听书站照常。
    SiteLibraryStation station(String id, String type) => SiteLibraryStation(
      siteId: id,
      canonId: id,
      name: id,
      kind: 'pyImport',
      zone: 'audio',
      contentType: type,
      isAdult: false,
      sortOrder: 0,
    );
    final built = buildSqlSiteEntries([
      station('music1', 'music'),
      station('audio1', 'audio'),
    ]);
    expect(built.map((e) => e.id), ['plugin:audio1']);
  });

  test('记忆播放章节定位：chapterId 先认，episode 兜底，都没有回 -1', () {
    final chapters = [
      for (var i = 0; i < 5; i++)
        Chapter(itemId: 'c$i', title: '第${i + 1}章', volumeName: ''),
    ];
    // 目录变过：chapterId 在新目录第 3 位，episode 旧下标 1——认 id。
    expect(
      engineHistoryChapterIndex({'chapterId': 'c3', 'episode': 1}, chapters),
      3,
    );
    // chapterId 对不上（站方换 id 形）：退回 episode 下标。
    expect(
      engineHistoryChapterIndex({'chapterId': 'gone', 'episode': 2}, chapters),
      2,
    );
    // episode 越界钳位，不漂出目录。
    expect(engineHistoryChapterIndex({'episode': 99}, chapters), 4);
    expect(engineHistoryChapterIndex(null, chapters), -1);
    expect(engineHistoryChapterIndex(const {}, chapters), -1);
    expect(engineHistoryChapterIndex({'episode': 1}, const []), -1);
  });
}
