import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/live_subscriptions.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LiveSources.resetBuiltinForTest();
    LiveSources.sqlSources = [];
    LiveSubscriptionStore.instance.resetForTest();
  });

  test('parseStationCodeRow 解析转义引号与 ext', () {
    const sql =
        "INSERT INTO \"station_code\" VALUES('a','a.m3u','#EXTM3U\n"
        "#EXTINF:-1,it''s\nhttp://x/1.m3u8','sha',NULL,NULL,0);"
        "INSERT INTO \"station_code\" VALUES('b',NULL,NULL,'sha2',"
        "'{\"protocol\":\"pingtai\",\"endpoints\":[\"http://h/mf\"]}',NULL,0);";
    final a = LiveSources.parseStationCodeRow(sql, 'a');
    expect(a?.file, 'a.m3u');
    expect(a?.code, contains("it's"));
    final b = LiveSources.parseStationCodeRow(sql, 'b');
    expect(b?.ext, contains('pingtai'));
    expect(LiveSources.parseStationCodeRow(sql, 'zzz'), isNull);
  });

  test('parseStationCodeRow 认新版转储格式（无引号表名+replace裹代码）', () {
    // 2026-12-16 直播内置恢复定根：随包库换新格式后旧解析器
    // 抽不到 27 源，直播内置整表消失。
    const sql =
        "INSERT INTO station_code VALUES('m','m.m3u',"
        "replace('#EXTM3U\\n#EXTINF:-1,频道\\nhttp://x/1.m3u8',"
        "'\\n',char(10)),'sha',NULL,NULL,0);"
        "INSERT INTO station_code VALUES('p',NULL,NULL,'sha2',"
        '\'{"protocol":"pingtai","endpoints":["http://h/mf"]}\',NULL,0);';
    final m = LiveSources.parseStationCodeRow(sql, 'm');
    expect(m?.file, 'm.m3u');
    expect(m?.code, contains('#EXTINF:-1,频道\nhttp://x/1.m3u8'));
    final p = LiveSources.parseStationCodeRow(sql, 'p');
    expect(p?.ext, contains('pingtai'));
  });

  test('ensureBuiltinLoaded 直读随包资产抽 27 源且自愈', () async {
    final dir = await Directory.systemTemp.createTemp('live_builtin_test');
    addTearDown(() => dir.delete(recursive: true));
    Future<String> textLoader(String asset) => File(asset).readAsString();
    Future<List<int>> bytesLoader(String asset) => File(asset).readAsBytes();

    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: textLoader,
      assetBytesLoader: bytesLoader,
      supportDirProvider: () async => dir,
    );
    expect(LiveSources.assetBuiltin, hasLength(27));
    expect(LiveSources.builtin, hasLength(29));
    expect(LiveSources.defaultSource.id, 'xiuguo');
    final m3u = LiveSources.assetBuiltin.firstWhere(
      (s) => s.protocol == LiveProtocol.list,
    );
    final channels = await LiveSources.loadBuiltinListChannels(m3u);
    expect(channels, isNotEmpty);

    // 自愈：删清单与一个 m3u 文件，重抽找回。
    LiveSources.assetBuiltin = [];
    await File('${dir.path}/live_builtin/manifest.json').delete();
    await File(m3u.endpoint).delete();
    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: textLoader,
      assetBytesLoader: bytesLoader,
      supportDirProvider: () async => dir,
    );
    expect(LiveSources.assetBuiltin, hasLength(27));
    expect(await File(m3u.endpoint).exists(), isTrue);
  });

  test('覆盖装残留旧清单与旧 m3u 时仍抽齐 27 源', () async {
    // 2026-12-17 真机截图：切换直播源只剩内置片库+哔哩哔哩。
    // 覆盖装后 live_builtin 目录留着旧清单（指纹对不上）与
    // 旧 m3u 文件，抽取须覆盖残留整表找回，不许整表缺席。
    final dir = await Directory.systemTemp.createTemp('live_cover_test');
    addTearDown(() => dir.delete(recursive: true));
    final liveDir = Directory('${dir.path}/live_builtin');
    await liveDir.create(recursive: true);
    await File('${liveDir.path}/manifest.json').writeAsString(
      '{"version":2,"roster":"stale","sources":[]}',
    );
    await File('${liveDir.path}/user_m3u.m3u').writeAsString('#EXTM3U\n');
    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: (a) => File(a).readAsString(),
      assetBytesLoader: (a) => File(a).readAsBytes(),
      supportDirProvider: () async => dir,
      force: true,
    );
    expect(LiveSources.assetBuiltin, hasLength(27));
    expect(LiveSources.builtin, hasLength(29));
    final m3u = LiveSources.assetBuiltin.firstWhere(
      (s) => s.id == 'user_m3u',
    );
    final channels = await LiveSources.loadBuiltinListChannels(m3u);
    expect(channels, isNotEmpty);
  });

  test('市场直播包可装且登记订阅不重复', () async {
    SharedPreferences.setMockInitialValues({});
    const entry = MarketPluginEntry(
      pluginId: 'com.fanren.plugin.live.demo',
      name: '演示直播',
      version: '1.0.0',
      url: 'x.exe',
      format: 'fxp1',
      sha256: '',
      size: 0,
      stations: 1,
      category: '直播',
      updatedAt: '',
    );
    expect(entry.installable, isTrue);
    expect(entry.unsupportedReason, isEmpty);

    final store = LiveSubscriptionStore.instance;
    await store.upsertMarket(
      id: 'market_demo',
      name: '演示直播',
      kind: LiveSubscription.kindFile,
      content: '#EXTM3U\n#EXTINF:-1,频道1\nhttp://x/1.m3u8\n',
      adult: true,
    );
    await store.upsertMarket(
      id: 'market_demo',
      name: '演示直播',
      kind: LiveSubscription.kindPlatform,
      url: 'http://h/mf',
      adult: true,
    );
    expect(store.items, hasLength(1));
    final src = liveSourceForSubscription(store.items.single);
    expect(src.protocol, LiveProtocol.pingtai);
    expect(src.endpoint, 'http://h/mf');
    expect(src.adult, isTrue);
    // 落盘 JSON 可还原平台型。
    final restored = LiveSubscription.fromJson(
      jsonDecode(jsonEncode(store.items.single.toJson()))
          as Map<String, dynamic>,
    );
    expect(restored.isPlatform, isTrue);
  });
}
