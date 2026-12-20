import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/live_page.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/fxp/fxp_package.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/live_subscriptions.dart';
import 'package:fqapp/services/midnight_gate.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2026-12-14 群友报：安装最新版也没有直播，覆盖安装的新版
/// （12.123 已含装插件消失自愈+合集屏蔽修复，覆盖装存量仍
/// 无直播）。本测模拟覆盖装残留状态：旧版清单戳/残缺 m3u/
/// 清单 id 蒙混/抽取全空失败/底栏隐藏集吞直播/订阅表异型/
/// 默认平台源不通，验存量自动恢复、不清数据。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LiveSources.resetBuiltinForTest();
    LiveSources.sqlSources = [];
    LiveSubscriptionStore.instance.resetForTest();
    livePlatformsFetcherForTest = null;
    liveChannelsFetcherForTest = null;
    PluginMarketStore.downloadBytesForTest = null;
    SourceRegistry.instance.debugResetForTest();
    MidnightGate.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
  });

  String rosterFor(List<String> ids) => jsonEncode({
    'stations': [
      for (final id in ids)
        {'siteId': id, 'name': '源$id', 'kind': 'liveM3u', 'adult': true},
    ],
  });
  String sqlFor(List<String> ids) => [
    for (final id in ids)
      'INSERT INTO "station_code" VALUES(\'$id\',\'$id.m3u\','
          '\'#EXTM3U\n#EXTINF:-1,台$id\nhttp://x/$id.m3u8\','
          '\'sha\',NULL,NULL,0);',
  ].join();

  Future<void> ensureIn(
    Directory dir,
    List<String> ids, {
    bool force = false,
  }) => LiveSources.ensureBuiltinLoaded(
    assetTextLoader: (_) async => rosterFor(ids),
    assetBytesLoader: (_) async => gzip.encode(utf8.encode(sqlFor(ids))),
    supportDirProvider: () async => dir,
    force: force,
  );

  test('旧版清单戳（无指纹）+残缺 m3u：覆盖装首进重抽找回频道', () async {
    final dir = await Directory.systemTemp.createTemp('live_cover_');
    addTearDown(() => dir.delete(recursive: true));
    final builtinDir = Directory('${dir.path}/live_builtin')
      ..createSync(recursive: true);
    // 旧版残留：清单条数对得上、无指纹戳，m3u 只有头没频道。
    await File('${builtinDir.path}/livea.m3u')
        .writeAsString('#EXTM3U\n');
    await File('${builtinDir.path}/liveb.m3u')
        .writeAsString('#EXTM3U\n#EXTINF:-1,旧台\n');
    await File('${builtinDir.path}/manifest.json').writeAsString(
      jsonEncode({
        'sources': [
          {
            'id': 'livea',
            'name': '旧名甲',
            'kind': 'liveM3u',
            'adult': true,
            'file': 'livea.m3u',
          },
          {
            'id': 'liveb',
            'name': '旧名乙',
            'kind': 'liveM3u',
            'adult': true,
            'file': 'liveb.m3u',
          },
        ],
      }),
    );

    await ensureIn(dir, ['livea', 'liveb']);
    expect(LiveSources.assetBuiltinComplete, isTrue);
    expect(LiveSources.assetBuiltin.map((s) => s.name), ['源livea', '源liveb']);
    final channels = await LiveSources.loadBuiltinListChannels(
      LiveSources.assetBuiltin.first,
    );
    expect(channels, isNotEmpty);

    // 新清单带指纹戳：冷启（清内存）走快路仍齐。
    LiveSources.resetBuiltinForTest();
    await ensureIn(dir, ['livea', 'liveb']);
    expect(LiveSources.assetBuiltin, hasLength(2));
    expect(LiveSources.assetBuiltinComplete, isTrue);
  });

  test('清单条数对但 id 重复/已删源蒙混：不认快路、按名单重抽', () async {
    final dir = await Directory.systemTemp.createTemp('live_cover2_');
    addTearDown(() => dir.delete(recursive: true));
    await ensureIn(dir, ['livea', 'liveb']);
    expect(LiveSources.assetBuiltinComplete, isTrue);
    // 篡改成覆盖残留形态：两条都是 livea（liveb 缺席），
    // 指纹保留——只对条数的旧校验会放行，逐条对账须拦下。
    final manifestFile = File('${dir.path}/live_builtin/manifest.json');
    final manifest =
        jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final sources = manifest['sources'] as List;
    sources[1] = Map<String, dynamic>.from(sources[0] as Map);
    await manifestFile.writeAsString(jsonEncode(manifest));

    LiveSources.resetBuiltinForTest();
    await ensureIn(dir, ['livea', 'liveb']);
    expect(LiveSources.assetBuiltin.map((s) => s.id), ['livea', 'liveb']);
    expect(LiveSources.assetBuiltinComplete, isTrue);
  });

  test('已抽齐但 m3u 被写残（非空无频道）：强制复验重抽', () async {
    final dir = await Directory.systemTemp.createTemp('live_cover3_');
    addTearDown(() => dir.delete(recursive: true));
    await ensureIn(dir, ['livea', 'liveb']);
    final endpoint = LiveSources.assetBuiltin.first.endpoint;
    await File(endpoint).writeAsString('#EXTM3U\n#EXTINF:-1,残台\n');

    await ensureIn(dir, ['livea', 'liveb'], force: true);
    final channels = await LiveSources.loadBuiltinListChannels(
      LiveSources.assetBuiltin.first,
    );
    expect(channels, isNotEmpty);
  });

  test('抽取全空失败本程重试：资产头两次读不到、第三次抽齐', () async {
    final dir = await Directory.systemTemp.createTemp('live_cover4_');
    addTearDown(() => dir.delete(recursive: true));
    var rosterReads = 0;
    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: (_) async {
        rosterReads++;
        if (rosterReads < 3) throw StateError('资产一时读不到');
        return rosterFor(['livea']);
      },
      assetBytesLoader: (_) async =>
          gzip.encode(utf8.encode(sqlFor(['livea']))),
      supportDirProvider: () async => dir,
    );
    expect(rosterReads, 3);
    expect(LiveSources.assetBuiltinComplete, isTrue);
    expect(LiveSources.builtin, hasLength(3));
  });

  test('底栏隐藏集残留 live：直播入口常驻必显（18 开/关都显）', () {
    const state = BottomNavState(
      order: kBottomNavDefaultOrder,
      hidden: {'live', 'actress', 'drama'},
    );
    expect(
      bottomNavVisibleIdsFor(state, adultEnabled: true, hmysTest: false),
      containsAll(['live', 'actress']),
    );
    final adultOff = bottomNavVisibleIdsFor(state, adultEnabled: false, hmysTest: false);
    expect(adultOff, contains('live'));
    expect(adultOff, isNot(contains('actress')));
    expect(adultOff, isNot(contains('drama')));
  });

  test('订阅表异型存量（StringList+数字异型+坏条目）：整表不灭', () async {
    SharedPreferences.setMockInitialValues({
      'juhe_live_subscriptions': <String>[
        jsonEncode({
          'id': 'sub1',
          'name': '导入甲',
          'kind': 'file',
          'content': '#EXTM3U\n#EXTINF:-1,台\nhttp://x/1.m3u8\n',
          'channelCount': 1.0,
          'updatedAtMs': '123',
        }),
        '不是JSON的坏条目',
        jsonEncode({'id': 'sub1', 'name': '重复条目', 'kind': 'file'}),
      ],
    });
    final subs = await LiveSubscriptionStore.instance.load();
    expect(subs, hasLength(1));
    expect(subs.single.name, '导入甲');
    expect(subs.single.channelCount, 1);
    expect(
      LiveSubscriptionStore.instance.channelsFor(subs.single),
      isNotEmpty,
    );
  });

  testWidgets('默认平台源不通：进页自动回落随包本地清单源出频道', (tester) async {
    // testWidgets 假异步区里 await 真 IO 不回，一律同步 IO。
    final dir = Directory.systemTemp.createTempSync('live_cover_page_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final m3u = File('${dir.path}/local.m3u');
    m3u.writeAsStringSync('#EXTM3U\n#EXTINF:-1,本地台甲\nhttp://x/a.m3u8\n');
    LiveSources.assetBuiltin = [
      const LiveSource(
        id: 'xiuguo',
        name: '秀果',
        description: '平台源',
        protocol: LiveProtocol.pingtai,
        endpoints: ['http://x/mf'],
        adult: true,
      ),
      LiveSource(
        id: 'user_m3u',
        name: '成人点播',
        description: '本地清单',
        protocol: LiveProtocol.list,
        endpoints: [m3u.path],
        adult: true,
      ),
    ];
    LiveSources.assetBuiltinExpected = 2;
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('fqapp/native_player'),
      (call) async => null,
    );
    messenger.setMockStreamHandler(
      const EventChannel('fqapp/native_player/events'),
      MockStreamHandler.inline(onListen: (args, events) {}),
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        null,
      );
      messenger.setMockStreamHandler(
        const EventChannel('fqapp/native_player/events'),
        null,
      );
    });
    livePlatformsFetcherForTest = (_) async =>
        throw StateError('平台接口不通');

    // 回落链读本地 m3u 是真 IO：整页在 runAsync 真区起，
    // 假区起的 IO future 不回（flutter_test 假异步口径）。
    await tester.runAsync(() async {
      await tester.pumpWidget(const MaterialApp(home: LivePage()));
      await Future<void>.delayed(const Duration(milliseconds: 800));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(find.textContaining('本地台甲'), findsWidgets);
  });

  test('152覆盖装首进直播：门控落盘开但未读到时成人内置源恢复', () async {
    // 覆盖装存量 18 已开，启动链延后读门控，首进直播时
    // activated 仍默认关，成人内置源整表被藏只剩哔哩哔哩，
    // 用户报「152覆盖安装把直播源搞没了」。
    SharedPreferences.setMockInitialValues({'adultContentEnabled': true});
    MidnightGate.resetForTest();
    // 直播常驻：门控未读到/关着也恒 30 源，不只剩哔哩哔哩。
    expect(LiveSources.visibleBuiltin(), hasLength(30));
    await MidnightGate.ensureLoaded();
    expect(MidnightGate.activated.value, isTrue);
    expect(LiveSources.visibleBuiltin(), hasLength(30));
    expect(LiveSources.defaultSource.id, 'xiuguo');
  });

  test('装站点插件全链（市场收口）：装前装后内置 29 源+频道可读', () async {
    // 主症（2026-12-14 用户再报）：安装完站点插件直播源
    // 又没有了。走真实市场安装收口 PluginMarketStore.install
    // （一键全部/单装/批量同路），不是只调 ensure 函数。
    final support = await Directory.systemTemp.createTemp('live_cover_mkt_');
    addTearDown(() => support.delete(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => support.path,
        );
    SharedPreferences.setMockInitialValues({});
    SourceRegistry.instance.debugResetForTest();

    Future<void> expectBuiltin29(String stage) async {
      expect(LiveSources.builtin, hasLength(30), reason: stage);
      expect(LiveSources.assetBuiltinComplete, isTrue, reason: stage);
      final listSource = LiveSources.assetBuiltin.firstWhere(
        (s) => s.protocol == LiveProtocol.list,
      );
      final channels = await LiveSources.loadBuiltinListChannels(listSource);
      expect(channels, isNotEmpty, reason: '$stage 频道可读');
    }

    // 装前：随包内置真抽齐 29 源。
    await LiveSources.ensureBuiltinLoaded(force: true);
    await expectBuiltin29('装前');
    final victim = LiveSources.assetBuiltin
        .firstWhere((s) => s.protocol == LiveProtocol.list)
        .endpoint;

    MarketPluginEntry entryOf(String pluginId, List<int> bytes) =>
        MarketPluginEntry.fromJson({
          'pluginId': pluginId,
          'name': '全链测试包',
          'version': '1.0.0',
          'url': 'packages/${pluginId.split('.').last}.exe',
          'format': 'fxp1',
          'sha256': sha256.convert(bytes).toString(),
          'size': bytes.length,
          'stations': 1,
          'category': '影视',
          'updatedAt': '',
        })!;

    // 单站 py 插件：下载/装载期模拟合集装载冲表（sqlSources
    // 清空）+ 落盘 m3u 被覆盖清掉，装完收口必须验回 29 源。
    final pyBytes = await File(
      'test/fixtures/samples/com_fanren_plugin_py_ai2026.fxp',
    ).readAsBytes();
    final pyManifest = parseFxpPackage(pyBytes).manifest;
    PluginMarketStore.downloadBytesForTest = (_) async {
      LiveSources.sqlSources = [];
      final file = File(victim);
      if (await file.exists()) await file.delete();
      return pyBytes;
    };
    final pyOutcome = await PluginMarketStore.instance.install(
      entryOf(pyManifest.pluginId, pyBytes),
    );
    expect(pyOutcome.ok, isTrue, reason: pyOutcome.message);
    await expectBuiltin29('装单站 py 插件后');

    // 批量串装（一键全部同路逐个 install）：再装直播包，
    // 内置 29 源不消失、导入源并存。
    final liveBytes = buildFxpPackageBytes(
      pluginId: 'com.fanren.plugin.live.coverdemo',
      name: '覆盖演示直播',
      version: '1.0.0',
      stations: const [
        {
          'id': 'coverdemo',
          'name': '覆盖演示直播',
          'zone': 'live',
          'contentType': 'live',
          'adult': false,
          'sort': 1,
          'kind': 'liveM3u',
          'file': 'coverdemo.m3u',
          'homeUrl': '',
          'ext': '',
        },
      ],
      payloads: [
        (
          type: 'm3u',
          name: 'coverdemo.m3u',
          bytes: utf8.encode(
            '#EXTM3U\n#EXTINF:-1,演示台\nhttps://example.com/a.m3u8\n',
          ),
        ),
      ],
    );
    PluginMarketStore.downloadBytesForTest = (_) async => liveBytes;
    final liveOutcome = await PluginMarketStore.instance.install(
      entryOf('com.fanren.plugin.live.coverdemo', liveBytes),
    );
    expect(liveOutcome.ok, isTrue, reason: liveOutcome.message);
    await expectBuiltin29('批量串装直播包后');
    expect(LiveSubscriptionStore.instance.items, hasLength(1));
  });
}
