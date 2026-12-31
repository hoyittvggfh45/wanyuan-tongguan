import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_db_source.dart';
import 'package:fqapp/services/actress_plugin_host.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/services/module_role.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/music_mini_player.dart';
import 'package:fqapp/services/vpm_module.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 演员库插件化批1壳宿主接口：市场收录例外、成人门三面
/// 判定、origin 判据、play 扩容解析、非音乐收起、存量
/// 自动安装判定、卸载保留数据、契约白名单。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  MarketPluginEntry entry(
    String pluginId, {
    String name = 'x',
    String format = 'vpm',
    String category = '模块',
    String url = 'packages/x.vpm',
    bool adult = false,
  }) => MarketPluginEntry(
    pluginId: pluginId,
    name: name,
    version: '1.0.0',
    url: url,
    format: format,
    sha256: '',
    size: 1,
    stations: 0,
    category: category,
    updatedAt: '2026-12-31',
    adult: adult,
  );

  test('演员库插件给Koreplay用：鸿蒙视界市场不露不可装', () {
    final actress = entry(kActressPluginId, name: '🔞演员库');
    expect(actress.isActressPluginEntry, isTrue);
    expect(actress.isMarketPurged, isTrue);
    expect(actress.installable, isFalse);
    expect(actress.matchesMarketCategory('全部插件'), isFalse);
    expect(actress.matchesMarketCategory('模块'), isFalse);
  });

  test('演员库插件底栏不摆入口：已装存量也隐藏、其余模块照旧', () {
    expect(isActressPluginModuleId(kActressModuleId), isTrue);
    expect(isActressPluginModuleId(kActressPluginId), isTrue);
    expect(isActressPluginModuleId('org.jmwpower.musick'), isFalse);
    final tabs = bottomNavModuleTabs(const [
      (id: kActressModuleId, title: '🔞演员库'),
      (id: kActressPluginId, title: '🔞演员库'),
      (id: 'org.jmwpower.musick', title: 'MusicK'),
    ]);
    final ids = [for (final list in tabs.values) ...list.map((t) => t.id)];
    expect(ids, ['org.jmwpower.musick']);
  });

  test('其余隐藏继续隐藏：数据库data/app/env/工具/引擎/其它vpm', () {
    final hidden = [
      // 数据库通用链条目：市场面隐藏不放行。
      entry(
        'com.fanren.plugin.data.actress_db',
        name: '女优库',
        format: 'fxp1',
        category: '数据库',
        url: 'packages/actress_db.exe',
      ),
      entry('com.fanren.plugin.app.foo', category: 'app'),
      entry('com.fanren.plugin.env.bar', category: 'env'),
      entry('com.fanren.plugin.tool.baz', category: '工具'),
      entry('com.fanren.plugin.vpm.other', name: '别的模块'),
    ];
    for (final e in hidden) {
      expect(e.isActressPluginEntry, isFalse, reason: e.pluginId);
      expect(e.isMarketPurged, isTrue, reason: e.pluginId);
      expect(e.installable, isFalse, reason: e.pluginId);
      expect(e.matchesMarketCategory('全部插件'), isFalse, reason: e.pluginId);
    }
    // MusicK 与站点照旧保留。
    expect(entry('com.fanren.plugin.vpm.musick').isMarketPurged, isFalse);
  });

  test('成人门三面判定：门关成人不见、非成人恒见', () {
    expect(actressGateVisible(adult: true, gateOn: false), isFalse);
    expect(actressGateVisible(adult: true, gateOn: true), isTrue);
    expect(actressGateVisible(adult: false, gateOn: false), isTrue);
    // 清单 adult 与演员库本体恒成人。
    final info = VpmModuleInfo.fromJson({
      'id': kActressModuleId,
      'name': '演员库',
      'entry': 'com.fanren.actress.ActressModule',
    });
    expect(info!.isAdultModule, isTrue);
    final adultInfo = VpmModuleInfo.fromJson({
      'id': 'com.example.adult',
      'name': 'x',
      'entry': 'com.example.Main',
      'adult': true,
    });
    expect(adultInfo!.adult, isTrue);
    expect(adultInfo.toJson()['adult'], isTrue);
    final music = VpmModuleInfo.fromJson({
      'id': 'org.jmwpower.musick',
      'name': 'MusicK',
      'entry': 'org.jmwpower.musick.Main',
    });
    expect(music!.isAdultModule, isFalse);
  });

  test('origin判据：手动slim3不顶替、在线托管、旧记录兼容', () {
    const manualSlim3 = ActressDbActivation(
      origin: 'import',
      libraryVersion: '20261231slim3yk154',
      originV2: true,
    );
    expect(manualSlim3.isOnlineManaged, isFalse);
    const online = ActressDbActivation(
      origin: 'online',
      libraryVersion: '20261231slim3yk154',
      originV2: true,
    );
    expect(online.isOnlineManaged, isTrue);
    const legacyOnline = ActressDbActivation(
      origin: 'import',
      libraryVersion: '20261215slim3lyt3suren',
    );
    expect(legacyOnline.isOnlineManaged, isTrue, reason: '旧在线记录兼容');
    const custom = ActressDbActivation(
      origin: 'import',
      libraryVersion: 'myown2026',
      originV2: true,
    );
    expect(custom.isOnlineManaged, isFalse);
    // JSON 往返保留 origin/originV2。
    final round = ActressDbActivation.fromJson(jsonEncode(online.toJson()));
    expect(round!.origin, 'online');
    expect(round.originV2, isTrue);
  });

  test('play扩容解析：多线路/headers/cover/bookId/起播位置', () {
    final request = VpmPlayRequest.parse({
      'requestJson': jsonEncode({
        'title': 'ABC-123',
        'cover': 'https://img.example/c.jpg',
        'bookId': 'actress:ABC-123',
        'startIndex': 1,
        'startPositionMs': 42000,
        'lines': [
          {
            'label': '本地数据库 · 8k影库',
            'url': 'https://cdn.example/a.m3u8',
            'headers': {'Referer': 'https://ref.example/'},
          },
          {'label': '在线 · MissAV', 'url': 'https://cdn.example/b.m3u8'},
        ],
      }),
    });
    expect(request.title, 'ABC-123');
    expect(request.cover, 'https://img.example/c.jpg');
    expect(request.bookId, 'actress:ABC-123');
    expect(request.lines.length, 2);
    expect(request.lines.first.headers['Referer'], 'https://ref.example/');
    expect(request.startIndex, 1);
    expect(request.startPositionMs, 42000);
  });

  test('play旧契约兼容：单url+标题成单线', () {
    final request = VpmPlayRequest.parse({
      'url': 'https://cdn.example/mv.mp4',
      'title': 'MV',
    });
    expect(request.lines.length, 1);
    expect(request.firstUrl, 'https://cdn.example/mv.mp4');
    expect(request.startIndex, 0);
  });

  test('非音乐收起不留迷你条、状态保留；音乐照旧迷你条', () {
    final c = MusicMiniPlayerController.forTest();
    c.openInline(kActressModuleId, '🔞演员库');
    expect(c.moduleIsMusic, isFalse);
    c.leaveInline();
    expect(c.hasModule, isTrue, reason: '单活动视图保活待恢复');
    expect(c.miniVisible, isFalse, reason: '非音乐不留迷你条');
    c.openInline(kActressModuleId, '🔞演员库');
    expect(c.inline, isTrue, reason: '再打开恢复');
    final music = MusicMiniPlayerController.forTest();
    music.openInline('org.jmwpower.musick', 'MusicK');
    music.leaveInline();
    expect(music.miniVisible, isTrue, reason: 'MusicK 不回归');
    final ktv = MusicMiniPlayerController.forTest();
    ktv.openModule(kKtvModuleId, '唱KTV');
    ktv.minimize();
    expect(ktv.miniVisible, isTrue, reason: '唱KTV 不回归');
  });

  test('存量判定与自动安装判定', () {
    expect(
      actressLegacyUser(
        hasActivation: true,
        hasImportedDb: false,
        mountedCount: 0,
        favCount: 0,
      ),
      isTrue,
    );
    expect(
      actressLegacyUser(
        hasActivation: false,
        hasImportedDb: false,
        mountedCount: 0,
        favCount: 0,
      ),
      isFalse,
      reason: '新用户走市场',
    );
    expect(
      actressAutoInstallWanted(
        legacy: true,
        pluginInstalled: false,
        userUninstalled: false,
        marketEntryAvailable: true,
      ),
      isTrue,
    );
    expect(
      actressAutoInstallWanted(
        legacy: true,
        pluginInstalled: false,
        userUninstalled: false,
        marketEntryAvailable: false,
      ),
      isFalse,
      reason: '插件未上架静默',
    );
    expect(
      actressAutoInstallWanted(
        legacy: true,
        pluginInstalled: false,
        userUninstalled: true,
        marketEntryAvailable: true,
      ),
      isFalse,
      reason: '主动卸载不装回',
    );
  });

  test('卸载文案写明保留约148MB库', () {
    expect(
      actressUninstallOptionLabel(ActressUninstallDataOption.keepData),
      contains('148MB'),
    );
    expect(
      actressUninstallOptionLabel(ActressUninstallDataOption.deleteAll),
      contains('删除全部数据'),
    );
  });

  test('契约白名单：真实现放行、桩口不放行', () {
    expect(kVpmHostClasses, contains('ModuleTasks'));
    expect(kVpmHostClasses, contains('actress/ActressHost'));
    expect(kVpmHostClasses, isNot(contains('catalog/CatalogHost')));
    expect(kVpmHostClasses, isNot(contains('settings/SettingsHost')));
    expect(kVpmHostClasses, isNot(contains('slot/SlotHost')));
    expect(kVpmHostClasses, isNot(contains('navigation/NavigationHost')));
  });

  test('卸载保留data并重装认回的保留区口径', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('actress_retained');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: root, closeModule: (_) async {});
    // 造已装演员库插件目录 + data 文件。
    final dir = await store.moduleDir(kActressModuleId);
    await Directory('${dir.path}/data/cache').create(recursive: true);
    await File('${dir.path}/data/overlay.json').writeAsString('{"a":1}');
    await File('${dir.path}/data/cache/x.bin').writeAsString('x');
    await File('${dir.path}/module-info.json').writeAsString('{}');
    await store.uninstall(kActressModuleId);
    expect(await dir.exists(), isFalse, reason: '模块目录删、页签摘');
    expect(await store.hasRetainedData(kActressModuleId), isTrue);
    final retained = await store.retainedDataDir(kActressModuleId);
    expect(
      await File('${retained.path}/overlay.json').readAsString(),
      '{"a":1}',
    );
    // 删缓存只清 cache，保留数据不动。
    final removed = await store.clearRetainedCache(kActressModuleId);
    expect(removed, greaterThan(0));
    expect(await Directory('${retained.path}/cache').exists(), isFalse);
    expect(await File('${retained.path}/overlay.json').exists(), isTrue);
    // 主动卸载墓碑已记。
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(kActressPluginUninstalledKey), isTrue);
  });

  test('宿主桥只对演员库插件开放', () async {
    final denied =
        jsonDecode(
              await ActressPluginHost.handle({
                'moduleId': 'org.jmwpower.musick',
                'method': 'db.status',
                'argsJson': '{}',
              }),
            )
            as Map;
    expect(denied['ok'], isFalse);
    final unknown =
        jsonDecode(
              await ActressPluginHost.handle({
                'moduleId': kActressModuleId,
                'method': 'no.such',
                'argsJson': '{}',
              }),
            )
            as Map;
    expect(unknown['ok'], isFalse);
    expect('${unknown['error']}', contains('不存在'));
  });
}
