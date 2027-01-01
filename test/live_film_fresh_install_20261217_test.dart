import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/midnight_gate.dart';
import 'package:fqapp/services/source_registry.dart';

// 2026-12-17 17:31-17:35 用户截图现装 147：点播页「暂无影视
// 站源」、直播切换只剩内置片库+哔哩哔哩，称安装完打开直播没
// 有内置源。定根：全新装首启 614 站导入+32MB 转储抽取在容器
// 里慢/失败，直播表与影视表都押在装载完成上，页面超时弃选
// 且无人重试；装完市场插件时插件行先登记、内置副槽未对账，
// 名单兜底又被「已有 sql 行」判据挡住。本测锁新口径：直播
// 同步目录恒 31 源、影视名单兜底不被市场行挡住。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LiveSources.resetBuiltinForTest();
    LiveSources.sqlSources = [];
    SourceRegistry.instance.debugResetForTest();
    MidnightGate.activated.value = false;
  });

  test('目录与随包名单直播行逐条对齐', () async {
    final roster =
        jsonDecode(await File('assets/site_library/roster.json').readAsString())
            as Map<String, dynamic>;
    final liveRows = [
      for (final row in roster['stations'] as List)
        if (row is Map && (row['kind'] == 'liveM3u' || row['kind'] == 'livePlatform')) row,
    ];
    expect(bundledLiveCatalog, hasLength(27));
    expect(bundledLiveCatalog.map((s) => s.id), [for (final row in liveRows) row['siteId']]);
    expect(bundledLiveCatalog.map((s) => s.name), [for (final row in liveRows) row['name']]);
    expect(builtinLiveSourceIds, bundledLiveCatalog.map((s) => s.id).toSet());
  });

  test('全新装抽取未跑：直播表同步恒 31 源', () {
    LiveSources.assetBuiltin = [];
    LiveSources.assetBuiltinExpected = 0;
    LiveSources.sqlSources = [];
    final ids = LiveSources.builtin.map((s) => s.id).toList();
    expect(ids, hasLength(31));
    expect(ids.first, 'qingcheng_live');
    expect(ids.last, 'bilibili');
    // B7：没开 18 默认源落非成人的哔哩哔哩（内置表本身
    // 仍恒 31 源）；开 18 默认源仍是秀果。
    expect(LiveSources.defaultSource.id, 'bilibili');
    expect(LiveSources.defaultSourceFor(adultEnabled: true).id, 'xiuguo');
    // 目录 m3u 行是占位端点，点开走资产内存解析/抽取落盘。
    expect(LiveSources.byId('m3u_zhubo')?.endpoint, 'bundledlive://m3u_zhubo');
  });

  test('装完市场插件站点表被覆盖：直播 31 源常在不混市场行', () {
    // 市场装完：sqlSources 被清零或换成插件库行，抽取内存态
    // 也可能被重置——直播内置表必须原样 31 源。
    LiveSources.assetBuiltin = [];
    LiveSources.assetBuiltinExpected = 27;
    LiveSources.sqlSources = const [
      LiveSource(
        id: 'plugin:market_film',
        name: '市场影视',
        description: '',
        protocol: LiveProtocol.list,
        endpoints: ['/tmp/market.m3u'],
        adult: true,
      ),
    ];
    final ids = LiveSources.builtin.map((s) => s.id).toList();
    expect(ids, hasLength(31));
    expect(ids, isNot(contains('plugin:market_film')));
    // B7：没开 18 默认源落非成人的哔哩哔哩（内置表本身
    // 仍恒 31 源）；开 18 默认源仍是秀果。
    expect(LiveSources.defaultSource.id, 'bilibili');
    expect(LiveSources.defaultSourceFor(adultEnabled: true).id, 'xiuguo');
  });

  test('抽取残缺时目录补缺、已抽出行优先', () {
    LiveSources.assetBuiltin = const [
      LiveSource(
        id: 'm3u_zhubo',
        name: '主播网红',
        description: '',
        protocol: LiveProtocol.list,
        endpoints: ['/data/live_builtin/m3u_zhubo.m3u'],
        adult: true,
      ),
    ];
    LiveSources.assetBuiltinExpected = 27;
    expect(LiveSources.builtin, hasLength(31));
    expect(LiveSources.byId('m3u_zhubo')?.endpoint, '/data/live_builtin/m3u_zhubo.m3u');
    expect(LiveSources.byId('xiuguo')?.protocol, LiveProtocol.pingtai);
  });

  test('抽取认打包摊平的明文资产（不写死 gzip）', () async {
    final dir = await Directory.systemTemp.createTemp('live_plain_asset');
    addTearDown(() => dir.delete(recursive: true));
    const rosterText =
        '{"stations":[{"siteId":"m3u_x","name":"清单源","kind":"liveM3u","adult":true}]}';
    const sqlText =
        "INSERT INTO station_code VALUES('m3u_x','m3u_x.m3u',"
        "'#EXTM3U\n#EXTINF:-1,频道甲\nhttp://x/1.m3u8','sha',NULL,NULL,0);";
    // 明文形态：aapt 把 .gz 摊平进包时 rootBundle 拿到的是
    // 明文字节，旧写法 gzip.decode 必抛、整表抽不到。
    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: (_) async => rosterText,
      assetBytesLoader: (_) async => utf8.encode(sqlText),
      supportDirProvider: () async => dir,
    );
    expect(LiveSources.assetBuiltin.map((s) => s.id), ['m3u_x']);
    final channels = await LiveSources.loadBuiltinListChannels(LiveSources.assetBuiltin.single);
    expect(channels, hasLength(1));
  });

  test('市场行先登记时影视名单兜底仍补内置站', () async {
    MidnightGate.activated.value = true;
    // 装完市场插件：登记表只有 plugin 区 sql 行，随包内置
    // 副槽还没装载对账。旧判据有 sql 行就不兜底，点播影视
    // 区整表空；新口径只认内置行，名单兜底照常补。
    SourceRegistry.instance.debugSetCustomForTest(const [
      SourceEntry(
        id: 'plugin:seed_market',
        name: '市场影视站',
        kind: SourceKind.pyImport,
        extra: {'contentType': 'video', 'sqlManaged': true, 'siteZone': 'plugin', 'isAdult': false},
      ),
    ]);
    final entries = await SourceRegistry.instance.customWithBundledRosterFallback();
    expect(entries.any((e) => e.extra['sqlManaged'] == true && e.extra['bundled'] == true), isTrue);
    final sites = visibleVideoZoneSites(entries);
    expect(sites, isNotEmpty);
    // 直播内置 id 不混进影视区。
    expect(sites.map((s) => s.id).toSet().intersection(builtinLiveSourceIds), isEmpty);
  });
}
