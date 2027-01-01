import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';

/// 市场清理（用户 2026-12-24 17:57 令「插件市场除了站点
/// 只要 music ck 其他全部删除」）：市场只列可装站点条目
/// 与 MusicK，模块/引擎/工具/服务/运行时/apk/MuseTV
/// 第二源全删，缓存旧索引也不复活。
void main() {
  MarketPluginEntry entry(
    String pluginId, {
    String name = 'x',
    String format = 'fxp1',
    String category = '影视',
    String url = 'packages/x.exe',
    String sourceMarket = '',
  }) => MarketPluginEntry(
    pluginId: pluginId,
    name: name,
    version: '1.0.0',
    url: url,
    format: format,
    sha256: '',
    size: 1,
    stations: 1,
    category: category,
    updatedAt: '2026-12-24',
    sourceMarket: sourceMarket,
  );

  test('站点条目保留：py/jar/hiker/idj/enc/Hope/sitemod', () {
    final sites = [
      entry('com.fanren.plugin.py.abc'),
      entry('com.fanren.plugin.jar.abc'),
      entry('com.fanren.plugin.hiker.abc', category: 'hiker'),
      entry('com.fanren.plugin.live.abc', category: '直播'),
      entry(
        'com.fanren.plugin.hope.abc',
        format: 'hope',
        url: 'packages/abc.zip',
      ),
      entry(
        'com.fanren.plugin.sitemod.filmsites',
        format: 'sitemod',
        url: 'packages/film.zip',
      ),
      entry(
        'com.fanren.plugin.sitemod.core',
        format: 'sitemod',
        category: '内核',
        url: 'packages/core.zip',
      ),
      entry('some.enc', format: 'enc', category: 'enc', url: 'x.webox.enc'),
      entry('some.idj', format: '', category: 'idj', url: 'x.idjplugin'),
    ];
    for (final e in sites) {
      expect(e.isSiteEntry, isTrue, reason: e.pluginId);
      expect(e.isMarketPurged, isFalse, reason: e.pluginId);
      expect(e.installable, isTrue, reason: e.pluginId);
      expect(
        e.matchesMarketCategory('全部插件'),
        isTrue,
        reason: e.pluginId,
      );
    }
    // fxp 形态 idj（MissAV）是站点条目不清理，但 JS 载荷
    // 本版无消费端、此前就不可装，口径不变。
    final missav = entry('com.fanren.plugin.idj.missav', category: 'idj');
    expect(missav.isSiteEntry, isTrue);
    expect(missav.isMarketPurged, isFalse);
    expect(missav.installable, isFalse);
  });

  test('MusicK 保留，唱KTV 与其它 vpm 删除', () {
    final musick = entry(
      'com.fanren.plugin.vpm.musick',
      name: 'MusicK',
      format: 'vpm',
      category: '音乐',
      url: 'packages/musick-v0.3.46.vpm',
    );
    expect(musick.isMusicKEntry, isTrue);
    expect(musick.isMarketPurged, isFalse);
    expect(musick.installable, isTrue);
    expect(musick.matchesMarketCategory('音乐'), isTrue);

    for (final e in [
      entry(
        'com.fanren.plugin.vpm.ktv',
        name: '唱KTV',
        format: 'vpm',
        category: '音乐',
        url: 'packages/ktv-v2.7.vpm',
      ),
      entry(
        'org.local.ktv',
        name: '唱KTV',
        format: 'vpm',
        category: '音乐',
        url: 'https://e/ktv.vpm',
        sourceMarket: 'musetv',
      ),
      entry(
        'org.local.drengine',
        name: 'dr引擎',
        format: 'vpm',
        category: '系统引擎',
        url: 'https://e/dr.vpm',
        sourceMarket: 'musetv',
      ),
    ]) {
      expect(e.isMarketPurged, isTrue, reason: e.pluginId);
      expect(e.installable, isFalse, reason: e.pluginId);
      expect(
        e.matchesMarketCategory('全部插件'),
        isFalse,
        reason: e.pluginId,
      );
    }
  });

  test('非站点全删：DS/服务/运行时/引擎/apk/工具/app-env/模块数据', () {
    final purged = [
      entry(
        'com.fanren.plugin.ds.duojudrama',
        format: 'ds-binary',
        category: '短剧',
        url: 'packages/duojudrama.zip',
      ),
      entry(
        'musetv.danmu-api',
        format: 'ds-server',
        category: '工具',
        url: 'https://e/danmu.zip',
        sourceMarket: 'musetv',
      ),
      entry(
        'musetv.nodejs',
        format: 'ds-runtime',
        category: '系统运行时',
        url: 'https://e/node.zip',
        sourceMarket: 'musetv',
      ),
      entry(
        'musetv.mpv',
        format: 'ds-engine',
        category: '系统引擎',
        url: 'https://e/mpv.apk',
        sourceMarket: 'musetv',
      ),
      entry(
        'musetv.aigw',
        format: 'apk',
        category: '工具',
        url: 'https://e/aigw.apk',
        sourceMarket: 'musetv',
      ),
      entry(
        'musetv.demo-sources',
        format: 'ds-source',
        category: '影视',
        url: 'https://e/demo.zip',
        sourceMarket: 'musetv',
      ),
      entry(
        'com.fanren.plugin.tool.curl',
        format: 'crawler-tool',
        category: '爬虫工具',
        url: 'packages/tool.zip',
      ),
      entry('nodejs', format: '', category: 'env', url: 'packages/node.zip'),
      entry('OpenList', format: '', category: 'app', url: 'packages/ol.zip'),
      entry(
        'com.fanren.plugin.module.actress',
        category: '模块',
        url: 'packages/actress.exe',
      ),
      entry(
        'com.fanren.plugin.data.actress_db',
        category: '数据库',
        url: 'https://e/actress_db.exe',
      ),
    ];
    for (final e in purged) {
      expect(e.isMarketPurged, isTrue, reason: e.pluginId);
      expect(e.installable, isFalse, reason: e.pluginId);
      expect(
        e.matchesMarketCategory('全部插件'),
        isFalse,
        reason: e.pluginId,
      );
      expect(e.unsupportedReason, contains('只保留站点、MusicK 与演员库插件'));
    }
  });

  test('自动更新目标不含已删条目', () {
    final ktv = entry(
      'com.fanren.plugin.vpm.ktv',
      name: '唱KTV',
      format: 'vpm',
      category: '音乐',
      url: 'packages/ktv.vpm',
    );
    final py = entry('com.fanren.plugin.py.abc', name: '站点');
    final targets = marketAutoUpdateTargets(
      [ktv, py],
      {ktv.pluginId: '0.1.0', py.pluginId: '0.1.0'},
    );
    expect(targets.map((e) => e.pluginId), [py.pluginId]);
  });
}
