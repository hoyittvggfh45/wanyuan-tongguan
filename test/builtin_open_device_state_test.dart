// 内置站「显示＋打开」治本验收（2026-11-30）：
//
// 设备态夹具：sqflite 装库链全程抛错——模拟用户鸿蒙容器里
// 首启静默装载每程必败（回放/读盘都走不通、盘上没有可用
// .db）的真实状态。此前 popup 批的资产直读兜底只救了显示：
// 弹窗有站、点开走 clientFor 在登记表里查不到行（兜底行从
// 没进登记表），站打不开；直播 sqlSources 也只在 load()
// 成功时组装，四区内置站全缺。
//
// 本组验证纯 Dart 直读装载（SiteLibraryService 的
// _loadBundledDirect：解包内 .sql.gz、全量校验、落盘代码
// 文件、组装直播源）在此设备态下让五区（影视/直播/小说/
// 漫画/听书）内置站既显示又能打开：
// - 服务层：639 站全量、五区分区计数对账、直播 27 源组装；
// - 登记层：syncSqlSites 建真行，影视弹窗 xp=0 内置区 138；
// - 打开层：逐区至少一站 clientFor 拿到真客户端（py/legado
//   内层类型＋代码文件在盘），直播清单源真解析出频道；
// - 直读态不被顺手 load() 冲掉；直读戳落盘、二次冷启走快路
//   不再撞装库链；资产被篡改时直读拒绝且中文原因可见。
import 'dart:convert';
import 'dart:io';

import 'support/stripped_site_library.dart';

import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/engine_site_content.dart';
import 'package:fqapp/services/legado_content.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/site_health_tracking_client.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  // 站点库已剥离到插件市场：没有随包资产时整组跳过（见
  // test/support/stripped_site_library.dart）。
  if (!hasBundledSiteLibrary) {
    test('站点库已剥离到插件市场', () {}, skip: strippedLibrarySkipReason);
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Uint8List assetBytes;
  late String assetSha;
  var brokenFactoryCalls = 0;

  /// 模拟设备上不可用的 sqflite：任何执行器打开都抛错。
  Future<SiteLibrarySqlExecutor> brokenFactory(String path) async {
    brokenFactoryCalls++;
    throw StateError('模拟设备 SQL 引擎不可用');
  }

  SiteLibraryService makeBrokenChainService() {
    return SiteLibraryService(
      supportDirectoryProvider: () async => root,
      readExecutorFactory: brokenFactory,
      importer: SiteLibraryImporter(executorFactory: brokenFactory),
      assetLoader: (path) async => File(path).readAsString(),
      assetBytesLoader: (path) async {
        final bytes = await File(path).readAsBytes();
        return ByteData.view(Uint8List.fromList(bytes).buffer);
      },
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('builtin_open_');
    LiveSources.sqlSources = [];
    brokenFactoryCalls = 0;
    SourceRegistry.instance.debugResetForTest();
    assetBytes = await File(bundledSiteLibraryAssetPath).readAsBytes();
    assetSha = sha256.convert(assetBytes).toString();
  });

  tearDown(() {
    LiveSources.sqlSources = [];
    SourceRegistry.instance.debugResetForTest();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test('设备态（装库链全坏）：直读装出五区内置站，显示与打开都成立', () async {
    final service = makeBrokenChainService();
    await service.ensureLoadedForRead();

    // ── 服务层：全量与分区对账 ─────────────────────────
    expect(service.imported, isTrue, reason: '直读应装成');
    expect(service.isBundledLoad, isTrue);
    expect(service.stations, hasLength(639));
    final byZone = <String, int>{};
    for (final station in service.stations) {
      byZone[station.zone] = (byZone[station.zone] ?? 0) + 1;
    }
    expect(byZone['video'], 471, reason: '影视区站点数');
    expect(byZone['novel'], 100, reason: '小说区站点数');
    expect(byZone['comic'], 16, reason: '漫画区站点数');
    expect(byZone['audio'], 8, reason: '听书区站点数');
    expect(byZone['live'], 26, reason: '直播区站点数');
    expect(byZone['drama'], 17, reason: '短剧区站点数');

    // 直读戳落盘：后续冷启走直读快路。
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString('site_library_bundled_direct_sha256_v1'),
      assetSha,
      reason: '直读装成后必须落直读戳',
    );

    // ── 直播：26 源组装、内置共 29 源 ─────────────────
    expect(LiveSources.sqlSources, hasLength(27));
    expect(LiveSources.builtin, hasLength(30));

    // ── 直读态不被顺手 load() 冲掉（syncSqlSites 会调）──
    await service.load();
    expect(service.imported, isTrue, reason: 'load() 不许冲掉直读态');
    expect(service.stations, hasLength(639));

    // ── 登记层：对账建真行、影视弹窗计数对账 ───────────
    final registry = SourceRegistry.instance;
    registry.debugSqlStationsOverride = service.stations;
    registry.debugSqlImportedOverride = service.imported;
    registry.debugSqlBundledOverride = service.isBundledLoad;
    registry.debugSqlLoadFailedOverride = false;
    await registry.syncSqlSites();
    final sqlRows = registry.custom
        .where((entry) => entry.extra['sqlManaged'] == true)
        .toList();
    expect(sqlRows, hasLength(552), reason: '可建登记行的站点数（失效 7 站 9 行已删）');
    final dialog = videoZoneSiteEntries(
      registry.custom,
      isBuiltinEnabled: (_) => true,
    );
    final builtinCount = dialog
        .where((entry) => entry.zone == SiteGridZone.builtin)
        .length;
    expect(builtinCount, 138, reason: 'xp=0 影视弹窗内置区基线');

    // ── 打开层：逐区至少一站真打开到取内容入口 ─────────
    // 影视（py 站）：客户端内层是 py 客户端、代码文件在盘。
    final yaguo = registry.customById('seed_aiduanju');
    expect(yaguo, isNotNull);
    final yaguoPath = yaguo!.extra['path'] as String;
    expect(yaguoPath, isNotEmpty);
    expect(File(yaguoPath).existsSync(), isTrue, reason: 'py 代码文件应已由直读落盘');
    final videoClient = await registry.clientFor('seed_aiduanju');
    expect(videoClient, isNotNull, reason: '影视 py 站应能打开');
    expect(
      (videoClient as SiteHealthTrackingClient).inner,
      isA<PySiteContentClient>(),
    );

    // 小说（legado 站）：建客户端即读盘解析书源 JSON，
    // 文件不在/坏了这里就是 null。
    final novelClient = await registry.clientFor('seed_legado_8059_0');
    expect(novelClient, isNotNull, reason: '小说 legado 站应能打开');
    expect(
      (novelClient as SiteHealthTrackingClient).inner,
      isA<LegadoContentClient>(),
    );

    // 漫画（legado 站）。
    final comicClient = await registry.clientFor('seed_legado_8079_0');
    expect(comicClient, isNotNull, reason: '漫画 legado 站应能打开');
    expect(
      (comicClient as SiteHealthTrackingClient).inner,
      isA<LegadoContentClient>(),
    );

    // 听书（legado 站）。
    final audioClient = await registry.clientFor('seed_legado_8089_0');
    expect(audioClient, isNotNull, reason: '听书 legado 站应能打开');
    expect(
      (audioClient as SiteHealthTrackingClient).inner,
      isA<LegadoContentClient>(),
    );

    // 听书 jar 站登记行齐全（类名/资产口径与装库产出一致）。
    final jarAudio = registry.customById('jar:zakatv:go_tingshu');
    expect(jarAudio, isNotNull);
    expect(jarAudio!.kind, SourceKind.jarImport);
    expect(
      jarAudio.extra['className'],
      'com.github.catvod.spider.TingShu',
      reason: '类名取自资产代码行的 class_name 全名',
    );

    // 直播（清单源）：端点文件在盘、真解析出频道。
    final m3u = LiveSources.byId('user_m3u');
    expect(m3u, isNotNull, reason: '直播清单源应在内置源表里');
    expect(File(m3u!.endpoint).existsSync(), isTrue);
    final channels = await LiveSources.loadBuiltinListChannels(m3u);
    expect(channels, isNotEmpty, reason: '直播清单应真解析出频道');
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('二次冷启：直读戳命中走快路，不再撞装库链', () async {
    // 预置直读戳（模拟上一程已靠直读装成）。
    SharedPreferences.setMockInitialValues({
      'site_library_bundled_direct_sha256_v1': assetSha,
    });
    final service = makeBrokenChainService();
    await service.ensureLoadedForRead();
    expect(service.imported, isTrue);
    expect(service.stations, hasLength(639));
    expect(brokenFactoryCalls, 0, reason: '直读快路不应再调用任何 SQL 执行器工厂');
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('资产被篡改：直读拒绝、中文原因可见、不装上', () async {
    // 改一个站名 → payload 哈希必对不上（签名覆盖站名）。
    final sqlText = utf8.decode(gzip.decode(assetBytes));
    expect(sqlText.contains('芽果'), isTrue);
    final tampered = gzip.encode(utf8.encode(sqlText.replaceFirst('芽果', '芽菓')));
    final service = SiteLibraryService(
      supportDirectoryProvider: () async => root,
      readExecutorFactory: brokenFactory,
      importer: SiteLibraryImporter(executorFactory: brokenFactory),
      assetLoader: (path) async => File(path).readAsString(),
      assetBytesLoader: (_) async =>
          ByteData.view(Uint8List.fromList(tampered).buffer),
    );
    await service.ensureLoadedForRead();
    expect(service.imported, isFalse, reason: '篡改资产不许装上');
    expect(service.stations, isEmpty);
    // 失败记录是异步落盘的，稍等它落定再读。
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final hint = await service.bundledLoadFailureHintZh();
    expect(hint, isNotNull, reason: '失败原因必须能上屏');
    expect(hint, contains('直读装载失败'));
    expect(hint, contains('哈希对不上'));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('解析器字面量边界：转义引号/串内逗号括号/NULL/负数', () async {
    final sql = '''
CREATE TABLE stations(site_id TEXT);
INSERT INTO "schema_meta" VALUES('format','site_library');
INSERT INTO manifest VALUES(1, 'v1', 1, 'p', 's', '1', 'c');
INSERT INTO "stations" VALUES('seed_a','a','名,含(括号)与''引号','pyImport','video',NULL,0,-3,NULL,NULL,1);
INSERT INTO "station_code" VALUES('seed_a','a.py','print(''x,y'')', 'sha', NULL, NULL, NULL, 12);
INSERT INTO "station_assets" VALUES('jar:z','jar','z.jar','md5x','shax',42,NULL);
''';
    final dump = await parseSiteLibrarySqlDump(
      Stream.value(gzip.encode(utf8.encode(sql))),
    );
    expect(dump.meta['format'], 'site_library');
    expect(dump.manifest?['station_count'], 1);
    expect(dump.stationRows, hasLength(1));
    final station = dump.stationRows.single;
    expect(station['name'], "名,含(括号)与'引号");
    expect(station['content_type'], isNull);
    expect(station['sort_order'], -3);
    expect(dump.codeRows.single['code_text'], "print('x,y')");

    // 随包库 code_text 真形态：replace('...\\n...','\\n',char(10))
    // 此前解析器不认，直读兜底对真随包库恒失败（2026-12-18
    // 截图内置站点装载失败定根）。
    final replaceSql = '''
INSERT INTO "station_code" VALUES('seed_b','b.py',replace('line1\\nline2, with comma\\nprint(1)','\\n',char(10)), 'sha', NULL, NULL, NULL, 12);
''';
    final replaceDump = await parseSiteLibrarySqlDump(
      Stream.value(gzip.encode(utf8.encode(replaceSql))),
    );
    expect(
      replaceDump.codeRows.single['code_text'],
      'line1\nline2, with comma\nprint(1)',
    );
    expect(dump.assetRows.single['size_bytes'], 42);
  });
}
