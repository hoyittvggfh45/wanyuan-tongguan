// 首启装库自愈（2026-11-29 站点全失修复批）：
// 用户真机切站三区全 0 的定案链是「戳对得上 + 库文件在、但
// 库读不出站」时旧实现直接 return，坏库配好戳永久全 0。本
// 组钉死新口径：
// ① 戳在 + 文件在 + 读不出站 → 穿落重装、装出站、戳保留；
// ② 戳在 + 文件在 + 读得出站 → 快路不重装；
// ③ 导入 ok 但实读站数与自报对不平 → 验数不过、不写戳、
//    失败原因落「最近一次失败」记录（范围=内置站点装载）；
// ④ 导入失败 → 不写戳、失败记录落盘。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/import_failure_record.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 可参数化的假执行器：meta/manifest/stations/codes/assets
/// 全部由夹具给，导入校验与 load() 共用同一份回答。
class _FakeExec implements SiteLibrarySqlExecutor {
  _FakeExec(this.data);

  final _FixtureData data;

  @override
  Future<void> execute(String sql) async {}

  @override
  Future<void> executeBatch(List<String> statements) async {}

  @override
  Future<List<Map<String, Object?>>> query(String sql) async {
    if (sql.contains('FROM schema_meta')) {
      return [
        for (final e in data.meta.entries) {'key': e.key, 'value': e.value},
      ];
    }
    if (sql.contains('FROM station_assets')) {
      // 合集/旧库无资产表：真机 sqflite 在此抛 no such table。
      if (data.omitAssetsTable) {
        throw StateError('no such table: station_assets');
      }
      return data.assets;
    }
    if (sql.contains('FROM manifest')) {
      if (data.omitManifestVersionColumns && sql.contains('format_version')) {
        throw StateError('no such column: format_version');
      }
      return [data.manifest];
    }
    if (sql.contains('FROM station_code')) {
      if (data.omitCodeTable) {
        throw StateError('no such table: station_code');
      }
      return data.codes;
    }
    if (sql.contains('FROM stations')) return data.stations;
    return [];
  }

  @override
  Future<void> close() async {}
}

class _FixtureData {
  _FixtureData({
    this.stationCount = 2,
    this.badSignature = false,
    this.omitAssetsTable = false,
    this.omitManifestVersionColumns = false,
    this.omitCodeTable = false,
  }) {
    final demoCode = "# demo spider\nprint('hi')\n";
    final m3uCode = '#EXTM3U\n#EXTINF:-1,台一\nhttp://x/1.m3u8\n';
    final allStations = <Map<String, Object?>>[
      {
        'site_id': 'demo',
        'canon_id': 'demo',
        'name': '演示站',
        'kind': 'pyImport',
        'zone': 'video',
        'content_type': 'video',
        'is_adult': 0,
        'sort_order': 1,
        'verify_note': null,
      },
      {
        'site_id': 'livem3u1',
        'canon_id': 'livem3u1',
        'name': '直播清单一',
        'kind': 'liveM3u',
        'zone': 'live',
        'content_type': null,
        'is_adult': 1,
        'sort_order': 2,
        'verify_note': null,
      },
    ];
    final allCodes = <Map<String, Object?>>[
      {
        'site_id': 'demo',
        'file_name': 'demo.py',
        'code_text': demoCode,
        'code_sha256': sha256.convert(utf8.encode(demoCode)).toString(),
        'ext': null,
        'class_name': null,
        'jar_asset_id': null,
      },
      {
        'site_id': 'livem3u1',
        'file_name': 'livem3u1.m3u',
        'code_text': m3uCode,
        'code_sha256': sha256.convert(utf8.encode(m3uCode)).toString(),
        'ext': null,
        'class_name': null,
        'jar_asset_id': null,
      },
    ];
    stations = allStations.take(stationCount).toList();
    codes = omitCodeTable ? [] : allCodes.take(stationCount).toList();
    assets = omitAssetsTable
        ? []
        : [
            {
              'asset_id': 'jar:zakatv',
              'md5': 'fd800a963fde845dd0a5fe797d7d7516',
            },
          ];
    final payload = computeSiteLibraryPayloadSha256(
      stations: [
        for (final r in stations)
          (
            siteId: '${r['site_id']}',
            kind: '${r['kind']}',
            name: '${r['name']}',
          ),
      ],
      codes: [
        for (final r in codes)
          (siteId: '${r['site_id']}', codeSha256: '${r['code_sha256']}'),
      ],
      assets: [
        for (final r in assets)
          (assetId: '${r['asset_id']}', md5: '${r['md5']}'),
      ],
      manifest: (
        formatVersion: omitManifestVersionColumns ? '' : '1',
        coreVersion: omitManifestVersionColumns ? '' : '2026.11.27',
        libraryVersion: '20261128',
      ),
    );
    manifest = {
      'library_version': '20261128',
      'station_count': stations.length,
      'payload_sha256': payload,
      'signature': badSignature
          ? 'deadbeef'
          : computeSiteLibrarySignature(payload),
      if (!omitManifestVersionColumns) 'format_version': '1',
      if (!omitManifestVersionColumns) 'core_version': '2026.11.27',
    };
    meta = {
      'format': 'site_library',
      'schema_version': '1',
      'station_count': '${stations.length}',
      'library_version': '20261128',
    };
  }

  final int stationCount;
  final bool badSignature;
  final bool omitAssetsTable;
  final bool omitManifestVersionColumns;
  final bool omitCodeTable;
  late final List<Map<String, Object?>> stations;
  late final List<Map<String, Object?>> codes;
  late final List<Map<String, Object?>> assets;
  late final Map<String, Object?> manifest;
  late final Map<String, String> meta;
}

/// 读不出站的坏库执行器：format 不对，load() 直接重置。
class _BrokenExec implements SiteLibrarySqlExecutor {
  @override
  Future<void> execute(String sql) async {}

  @override
  Future<void> executeBatch(List<String> statements) async {}

  @override
  Future<List<Map<String, Object?>>> query(String sql) async {
    if (sql.contains('FROM schema_meta')) {
      return [
        {'key': 'format', 'value': 'something_else'},
      ];
    }
    return [];
  }

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<int> gzBytes;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('site_self_heal_');
    LiveSources.sqlSources = [];
    gzBytes = gzip.encode(
      utf8.encode('CREATE TABLE stations(site_id TEXT);\n'),
    );
  });

  tearDown(() {
    LiveSources.sqlSources = [];
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  String assetSha() => sha256.convert(gzBytes).toString();

  Future<void> seedStampAndDbFile() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('site_library_bundled_asset_sha256_v1', assetSha());
    final dir = Directory('${root.path}/site_library');
    await dir.create(recursive: true);
    await File('${dir.path}/site_library.db').writeAsString('BROKENDB');
  }

  SiteLibraryService makeService({
    required Future<SiteLibrarySqlExecutor> Function(String) readFactory,
    required Future<SiteLibrarySqlExecutor> Function(String) importFactory,
  }) {
    return SiteLibraryService(
      supportDirectoryProvider: () async => root,
      readExecutorFactory: readFactory,
      assetLoader: (_) async => '[]',
      importer: SiteLibraryImporter(executorFactory: importFactory),
      assetBytesLoader: (_) async =>
          ByteData.view(Uint8List.fromList(gzBytes).buffer),
    );
  }

  Future<SiteLibrarySqlExecutor> Function(String) writingFactory(
    _FakeExec exec,
    void Function() onRun,
  ) {
    return (tempPath) async {
      onRun();
      await File(tempPath).writeAsString('NEWDB');
      return exec;
    };
  }

  test('戳在+文件在+读不出站：自愈重装出站', () async {
    await seedStampAndDbFile();
    final good = _FakeExec(_FixtureData());
    var readCalls = 0;
    var importRuns = 0;
    final service = makeService(
      readFactory: (_) async => ++readCalls == 1 ? _BrokenExec() : good,
      importFactory: writingFactory(good, () => importRuns++),
    );
    await service.ensureBundledSiteLibraryLoaded();
    expect(importRuns, 1, reason: '读不出站必须穿落重装一次');
    expect(service.imported, isTrue);
    expect(service.stations, hasLength(2));
    expect(service.isBundledLoad, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('site_library_bundled_asset_sha256_v1'), assetSha());
  });

  test('戳在+文件在+读得出站：快路不重装', () async {
    await seedStampAndDbFile();
    final good = _FakeExec(_FixtureData());
    var importRuns = 0;
    final service = makeService(
      readFactory: (_) async => good,
      importFactory: writingFactory(good, () => importRuns++),
    );
    await service.ensureBundledSiteLibraryLoaded();
    expect(importRuns, 0);
    expect(service.imported, isTrue);
    expect(service.stations, hasLength(2));
    expect(service.isBundledLoad, isTrue);
  });

  test('导入 ok 但实读站数对不平：不写戳+失败记录落盘', () async {
    final full = _FakeExec(_FixtureData());
    final partial = _FakeExec(_FixtureData(stationCount: 1));
    var importRuns = 0;
    final service = makeService(
      readFactory: (_) async => partial,
      importFactory: writingFactory(full, () => importRuns++),
    );
    await service.ensureBundledSiteLibraryLoaded();
    expect(importRuns, 1);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString('site_library_bundled_asset_sha256_v1'),
      isNull,
      reason: '验数不过绝不写戳，下次启动必须重试',
    );
    final record = await ImportFailureStore.read();
    expect(record, isNotNull);
    expect(record!.scopeZh, ImportFailureStore.scopeBundledLoad);
    expect(record.reasonZh, contains('验数不过'));
  });

  test('导入失败（验签不过）：不写戳+失败记录落盘', () async {
    final bad = _FakeExec(_FixtureData(badSignature: true));
    var importRuns = 0;
    final service = makeService(
      readFactory: (_) async => bad,
      importFactory: writingFactory(bad, () => importRuns++),
    );
    await service.ensureBundledSiteLibraryLoaded();
    expect(importRuns, 1);
    expect(service.imported, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('site_library_bundled_asset_sha256_v1'), isNull);
    final record = await ImportFailureStore.read();
    expect(record, isNotNull);
    expect(record!.scopeZh, ImportFailureStore.scopeBundledLoad);
    expect(record.reasonZh, isNot(contains('StateError')));
  });

  test('缺 station_assets 表与 manifest 版本列：容忍装载成功清旧失败卡', () async {
    // 2026-12-18 用户截图：合集/旧库缺可选表列被判「结构
    // 不完整」整库拒装，失败卡清了冷启又重记。验签材料按
    // 空资产/空版本列签的库应正常装成，旧失败记录自动清。
    await ImportFailureStore.record(
      scopeZh: ImportFailureStore.scopeBundledLoad,
      reasonZh: '导入失败（站点数据导入）：站点库结构不完整：缺表或缺列',
    );
    final slim = _FakeExec(
      _FixtureData(omitAssetsTable: true, omitManifestVersionColumns: true),
    );
    var importRuns = 0;
    final service = makeService(
      readFactory: (_) async => slim,
      importFactory: writingFactory(slim, () => importRuns++),
    );
    await service.ensureBundledSiteLibraryLoaded();
    expect(importRuns, 1);
    expect(service.imported, isTrue);
    expect(service.stations, hasLength(2));
    // 成功清记录是 unawaited，轮询等落盘。
    for (var i = 0; i < 50; i++) {
      if (await ImportFailureStore.read() == null) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await ImportFailureStore.read(), isNull);
  });

  test('缺 station_code 整表：容忍装载成功', () async {
    final slim = _FakeExec(_FixtureData(omitCodeTable: true));
    var importRuns = 0;
    final service = makeService(
      readFactory: (_) async => slim,
      importFactory: writingFactory(slim, () => importRuns++),
    );
    await service.ensureBundledSiteLibraryLoaded();
    expect(importRuns, 1);
    expect(service.imported, isTrue);
    expect(service.stations, hasLength(2));
  });
}
