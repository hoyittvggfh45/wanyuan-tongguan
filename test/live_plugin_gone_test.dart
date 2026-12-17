import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/fxp/fxp_package.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/live_subscriptions.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2026-12-14 用户报：软件安装打开直播有内置源，安装完
/// 插件直播源没有了。定根面：残缺抽取被 30 秒节流钉住、
/// 已抽齐后落盘文件被装插件链覆盖/清掉没人复验、装插件
/// 只有合集路验齐、订阅读盘竞态覆回旧表。本测锁强制
/// 复验三条 + 装直播包后内置 28 源常在。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LiveSources.resetBuiltinForTest();
    LiveSources.sqlSources = [];
    LiveSubscriptionStore.instance.resetForTest();
    PluginMarketStore.downloadBytesForTest = null;
  });

  String rosterFor(List<String> ids) => jsonEncode({
    'stations': [
      for (final id in ids)
        {'siteId': id, 'name': id, 'kind': 'liveM3u', 'adult': true},
    ],
  });
  String sqlFor(List<String> ids) => [
    for (final id in ids)
      'INSERT INTO "station_code" VALUES(\'$id\',\'$id.m3u\','
          '\'#EXTM3U\n#EXTINF:-1,台\nhttp://x/1.m3u8\',\'sha\',NULL,NULL,0);',
  ].join();

  test('残缺抽取节流内强制复验立即补齐', () async {
    final dir = await Directory.systemTemp.createTemp('live_gone_');
    addTearDown(() => dir.delete(recursive: true));
    var sql = sqlFor(['livea']);
    Future<void> ensure({bool force = false}) =>
        LiveSources.ensureBuiltinLoaded(
          assetTextLoader: (_) async => rosterFor(['livea', 'liveb']),
          assetBytesLoader: (_) async => gzip.encode(utf8.encode(sql)),
          supportDirProvider: () async => dir,
          force: force,
        );

    await ensure();
    expect(LiveSources.assetBuiltin, hasLength(1));
    expect(LiveSources.assetBuiltinComplete, isFalse);

    // 节流内普通 ensure 不重试（旧行为），强制复验立即补齐。
    sql = sqlFor(['livea', 'liveb']);
    await ensure();
    expect(LiveSources.assetBuiltin, hasLength(1));
    await ensure(force: true);
    expect(LiveSources.assetBuiltin, hasLength(2));
    expect(LiveSources.assetBuiltinComplete, isTrue);
  });

  test('已抽齐但落盘文件被清，强制复验重抽找回', () async {
    final dir = await Directory.systemTemp.createTemp('live_gone2_');
    addTearDown(() => dir.delete(recursive: true));
    Future<void> ensure({bool force = false}) =>
        LiveSources.ensureBuiltinLoaded(
          assetTextLoader: (_) async => rosterFor(['livea', 'liveb']),
          assetBytesLoader: (_) async =>
              gzip.encode(utf8.encode(sqlFor(['livea', 'liveb']))),
          supportDirProvider: () async => dir,
          force: force,
        );

    await ensure();
    expect(LiveSources.assetBuiltinComplete, isTrue);
    final endpoint = LiveSources.assetBuiltin.first.endpoint;
    await File(endpoint).delete();

    // 普通 ensure 认内存抽齐不复验；强制复验发现文件没了重抽。
    await ensure();
    expect(await File(endpoint).exists(), isFalse);
    await ensure(force: true);
    expect(LiveSources.assetBuiltin, hasLength(2));
    expect(await File(endpoint).exists(), isTrue);
    final channels = await LiveSources.loadBuiltinListChannels(
      LiveSources.assetBuiltin.first,
    );
    expect(channels, isNotEmpty);
  });

  test('装市场直播包后内置 29 源常在、导入源并存', () async {
    SharedPreferences.setMockInitialValues({});
    // 随包内置已抽齐（27 源）。
    LiveSources.assetBuiltin = [
      for (var i = 0; i < 27; i++)
        LiveSource(
          id: 'builtin$i',
          name: '内置直播$i',
          description: '内置',
          protocol: LiveProtocol.list,
          endpoints: ['/tmp/builtin$i.m3u'],
          adult: true,
        ),
    ];
    LiveSources.assetBuiltinExpected = 27;
    expect(LiveSources.builtin, hasLength(29));

    const m3u = '#EXTM3U\n#EXTINF:-1,频道甲\nhttps://example.com/a.m3u8\n';
    final bytes = buildFxpPackageBytes(
      pluginId: 'com.fanren.plugin.live.demo2',
      name: '演示直播二',
      version: '1.0.0',
      stations: const [
        {
          'id': 'demo2',
          'name': '演示直播二',
          'zone': 'live',
          'contentType': 'live',
          'adult': false,
          'sort': 1,
          'kind': 'liveM3u',
          'file': 'demo2.m3u',
          'homeUrl': '',
          'ext': '',
        },
      ],
      payloads: [(type: 'm3u', name: 'demo2.m3u', bytes: utf8.encode(m3u))],
    );
    PluginMarketStore.downloadBytesForTest = (_) async => bytes;
    final entry = MarketPluginEntry.fromJson({
      'pluginId': 'com.fanren.plugin.live.demo2',
      'name': '演示直播二',
      'version': '1.0.0',
      'url': 'packages/demo2.exe',
      'format': 'fxp1',
      'sha256': sha256.convert(bytes).toString(),
      'size': bytes.length,
      'stations': 1,
      'category': '直播',
      'updatedAt': '',
    })!;
    final outcome = await PluginMarketStore.instance.install(entry);
    expect(outcome.ok, isTrue, reason: outcome.message);
    // 内置不消失，插件直播源进导入源并存。
    expect(LiveSources.builtin, hasLength(29));
    expect(LiveSources.defaultSource.id, isNot('bilibili'));
    expect(LiveSubscriptionStore.instance.items, hasLength(1));
  });
}
