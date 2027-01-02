// 在线导入对齐批测试（2026-12-05）：数据库管理页「在线数据
// 库（插件仓库）」——条目装载、整包/载荷双校验、抽载荷汇入
// 统一分发、任务互斥、管理页四态。假下载源全程本地跑，不
// 碰真网络。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_db_import.dart';
import 'package:fqapp/actress/actress_db_manage_page.dart';
import 'package:fqapp/actress/actress_db_market.dart';
import 'package:fqapp/actress/actress_db_package.dart';
import 'package:fqapp/actress/actress_db_remote.dart';
import 'package:fqapp/actress/actress_db_source.dart';
import 'package:fqapp/actress/actress_library_version.dart';
import 'package:fqapp/actress/import_job_service.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/site_library.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBridge implements ImportForegroundBridge {
  @override
  Future<void> start(String text, {String? title}) async {}

  @override
  Future<void> update(String text, double fraction) async {}

  @override
  Future<void> stop({
    required bool success,
    required String text,
    String? resultOk,
    String? resultFail,
  }) async {}

  @override
  Future<bool> confirmRunning() async => true;
}

/// 假分发器：只记账＋读走载荷字节，绝不碰真导入链。
class _FakeDispatch extends UnifiedImportDispatch {
  _FakeDispatch()
    : super(
        source: ActressDbSource(
          externalPath: () async => '',
          importedPath: () async => '',
          worksCounter: (_) async => 0,
        ),
        importService: ActressDbImportService(),
        siteLibrary: SiteLibraryService(),
      );

  var calls = 0;
  String? lastPath;
  List<int>? payloadBytes;

  @override
  Future<ImportJobOutcome> run({
    required String path,
    required String sourceName,
    required bool deleteAfter,
    required void Function(ImportJobProgress) onProgress,
    required bool Function() isCancelled,
    String origin = 'import',
  }) async {
    calls++;
    lastPath = path;
    payloadBytes = await File(path).readAsBytes();
    onProgress(
      const ImportJobProgress(
        kind: 'actress',
        phaseLabel: '正在导入数据库',
        statements: 1,
        fraction: 1,
      ),
    );
    return const ImportJobOutcome(ok: true, message: '导入成功');
  }
}

/// 拼一个 FXPK 包：10 字节头（魔数＋版本＋头长）＋头 JSON
/// （payloads 登记 data 载荷的偏移/长度/sha256）＋载荷字节。
List<int> buildFxpPackage(
  List<int> payload, {
  String? payloadShaOverride,
}) {
  final payloadSha =
      payloadShaOverride ?? sha256.convert(payload).toString();
  var offset = 0;
  late List<int> headerBytes;
  // offset 写在头 JSON 里、又决定头长：迭代到自洽。
  for (var i = 0; i < 4; i++) {
    final header = {
      'format': 'fxp1',
      'payloads': [
        {
          'type': 'data',
          'name': ActressDbPackage.payloadFileName,
          'offset': offset,
          'length': payload.length,
          'sha256': payloadSha,
        },
      ],
    };
    headerBytes = utf8.encode(jsonEncode(header));
    final next = 10 + headerBytes.length;
    if (next == offset) break;
    offset = next;
  }
  final head = <int>[
    0x46, 0x58, 0x50, 0x4B, // FXPK
    1, 0, // 格式版本 uint16 LE
    headerBytes.length & 0xFF,
    (headerBytes.length >> 8) & 0xFF,
    (headerBytes.length >> 16) & 0xFF,
    (headerBytes.length >> 24) & 0xFF,
  ];
  return [...head, ...headerBytes, ...payload];
}

Stream<List<int>> chunked(List<int> bytes, [int size = 7]) async* {
  for (var i = 0; i < bytes.length; i += size) {
    final end = i + size > bytes.length ? bytes.length : i + size;
    yield bytes.sublist(i, end);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() {
    ActressDbOnlineAutoLoad.resetForTest();
    SharedPreferences.setMockInitialValues({});
    tempDir = Directory.systemTemp.createTempSync('online_import_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  ImportJobService makeService() => ImportJobService(
    supportDirectoryProvider: () async => tempDir,
    foreground: _FakeBridge(),
  );

  ActressDbOnlineEntry entryFor(
    List<int> packageBytes, {
    String? shaOverride,
    int? sizeOverride,
  }) => ActressDbOnlineEntry(
    name: '官方数据库包',
    version: ActressDbPackage.libraryVersion,
    url: Uri.parse('https://example.invalid/packages/actress_db.exe'),
    sha256: shaOverride ?? sha256.convert(packageBytes).toString(),
    size: sizeOverride ?? packageBytes.length,
  );

  group('条目装载', () {
    test('命中数据库包：相对地址 resolve、登记字段原样带回', () async {
      final entry = await ActressDbMarketImport.loadOnlineEntry(
        entriesLoader: () async => [
          const MarketPluginEntry(
            pluginId: 'com.example.other',
            name: '别的包',
            version: '1',
            url: 'packages/other.exe',
            format: 'fxp1',
            sha256: 'aa',
            size: 1,
            stations: 0,
            category: '影视',
            updatedAt: '',
          ),
          const MarketPluginEntry(
            pluginId: ActressDbPackage.packageId,
            name: '官方数据库包',
            version: ActressDbPackage.libraryVersion,
            url: 'packages/actress_db.exe',
            format: 'fxp1',
            sha256: 'bbcc',
            size: 79482000,
            stations: 0,
            category: '模块',
            updatedAt: '',
          ),
        ],
      );
      expect(entry, isNotNull);
      expect(entry!.version, ActressDbPackage.libraryVersion);
      expect(entry.sha256, 'bbcc');
      expect(entry.size, 79482000);
      expect(
        entry.url.toString(),
        'https://raw.githubusercontent.com/hoyittvggfh45/'
        'fanren-apk-plugins/main/packages/actress_db.exe',
      );
    });

    test('index 旧版 v1、分片 manifest v4 → 以分片为准报 v4', () async {
      final entry = await ActressDbMarketImport.loadOnlineEntry(
        entriesLoader: () async => [
          const MarketPluginEntry(
            pluginId: ActressDbPackage.packageId,
            name: '官方数据库包',
            version: 'v1',
            url: 'https://example.invalid/yyk-v1.sql',
            format: 'fxp1',
            sha256: 'aa',
            size: 339400000,
            stations: 0,
            category: '模块',
            updatedAt: '2027-01-02',
          ),
        ],
        remoteVersionLoader: () async => 'v4',
      );
      expect(entry, isNotNull);
      expect(entry!.version, 'v4');
      expect(entry.url.toString(), contains('actress-db-yyk-v4/yyk-v4.sql'));
    });

    test('仓库里没这一条 → null', () async {
      final entry = await ActressDbMarketImport.loadOnlineEntry(
        entriesLoader: () async => const [],
      );
      expect(entry, isNull);
    });
  });

  group('下载导入任务', () {
    test('整包 sha 对不上 → 失败、中文原因、分发零调用', () async {
      final payload = List<int>.generate(2048, (i) => i % 251);
      final pkg = buildFxpPackage(payload);
      final service = makeService();
      final dispatch = _FakeDispatch();
      final ok = await ActressDbMarketImport.start(
        entry: entryFor(pkg, shaOverride: 'deadbeef'),
        jobService: service,
        dispatch: dispatch,
        chunkFetcher: (_) => chunked(pkg),
        workDirectoryProvider: () async => tempDir,
      );
      expect(ok, isTrue); // 任务被接下（终局是失败，不是没发起）
      final state = service.state.value;
      expect(state.phase, ImportJobPhase.failed);
      expect(state.error, contains('校验'));
      expect(state.error, contains('现有数据库没变'));
      expect(dispatch.calls, 0);
    });

    test('半截流（大小对不上）→ 失败「没下完整」、分发零调用', () async {
      final payload = List<int>.generate(1024, (i) => i % 241);
      final pkg = buildFxpPackage(payload);
      final service = makeService();
      final dispatch = _FakeDispatch();
      await ActressDbMarketImport.start(
        entry: entryFor(pkg, sizeOverride: pkg.length + 100),
        jobService: service,
        dispatch: dispatch,
        chunkFetcher: (_) => chunked(pkg),
        workDirectoryProvider: () async => tempDir,
      );
      final state = service.state.value;
      expect(state.phase, ImportJobPhase.failed);
      expect(state.error, contains('没下完整'));
      expect(dispatch.calls, 0);
    });

    test('载荷 sha 对不上 → 失败「数据库文件校验没通过」、分发零调用', () async {
      final payload = List<int>.generate(1024, (i) => i % 239);
      final pkg = buildFxpPackage(payload, payloadShaOverride: 'cafebabe');
      final service = makeService();
      final dispatch = _FakeDispatch();
      await ActressDbMarketImport.start(
        entry: entryFor(pkg),
        jobService: service,
        dispatch: dispatch,
        chunkFetcher: (_) => chunked(pkg),
        workDirectoryProvider: () async => tempDir,
      );
      final state = service.state.value;
      expect(state.phase, ImportJobPhase.failed);
      expect(state.error, contains('数据库文件校验没通过'));
      expect(dispatch.calls, 0);
    });

    test('验包通过 → 载荷逐字节抽出、分发恰一次、任务成功', () async {
      final payload = List<int>.generate(5000, (i) => (i * 7) % 253);
      final pkg = buildFxpPackage(payload);
      final service = makeService();
      final dispatch = _FakeDispatch();
      final fractions = <double>[];
      service.state.addListener(() {
        final p = service.state.value.progress;
        if (p != null) fractions.add(p.fraction);
      });
      final ok = await ActressDbMarketImport.start(
        entry: entryFor(pkg),
        jobService: service,
        dispatch: dispatch,
        chunkFetcher: (_) => chunked(pkg, 997),
        workDirectoryProvider: () async => tempDir,
      );
      expect(ok, isTrue);
      expect(service.state.value.phase, ImportJobPhase.succeeded);
      expect(dispatch.calls, 1);
      expect(dispatch.lastPath, endsWith(ActressDbPackage.payloadFileName));
      expect(dispatch.payloadBytes, payload);
      // 下载阶段进度真推进过（不是恒 0 一把跳完）。
      expect(fractions.where((f) => f > 0 && f < 0.8), isNotEmpty);
      // 临时件清干净：工作目录里不留整包/载荷。
      final workDir = Directory(
        '${tempDir.path}/${ActressDbMarketImport.workDirName}',
      );
      final leftovers = workDir.existsSync()
          ? workDir.listSync().whereType<File>().toList()
          : const <File>[];
      expect(leftovers, isEmpty);
    });

    test('任务在跑时再发起 → 回 false、状态机不动', () async {
      final service = makeService();
      final gate = Completer<void>();
      final first = service.start(
        sourceName: '占位任务',
        runner: (onProgress, isCancelled) async {
          await gate.future;
          return const ImportJobOutcome(ok: true);
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(service.isRunning, isTrue);
      final payload = List<int>.generate(64, (i) => i);
      final pkg = buildFxpPackage(payload);
      final second = await ActressDbMarketImport.start(
        entry: entryFor(pkg),
        jobService: service,
        dispatch: _FakeDispatch(),
        chunkFetcher: (_) => chunked(pkg),
        workDirectoryProvider: () async => tempDir,
      );
      expect(second, isFalse);
      gate.complete();
      await first;
    });
  });

  group('管理页在线块', () {
    ActressDbSource fakeSource() => ActressDbSource(
      externalPath: () async => '${tempDir.path}/external.db',
      importedPath: () async => '${tempDir.path}/imported.db',
      worksCounter: (_) async => 42,
    );

    ActressDbImportService pageService(ActressDbSource source) =>
        ActressDbImportService(
          source: source,
          dbValidator: (_) async =>
              const ActressDbValidation(ok: true, works: 1),
          dbVersionChecker: (_) async => (
            info: const ActressLibraryVersionInfo(
              format: 'actress_library',
              formatVersion: '1',
              coreVersion: '2026.11.27',
              libraryVersion: '20261127v5',
            ),
            error: null,
          ),
        );

    Future<void> pumpPage(
      WidgetTester tester, {
      required Future<ActressDbOnlineEntry?> Function() loader,
      Future<bool> Function(ActressDbOnlineEntry entry)? starter,
    }) async {
      tester.view.physicalSize = const Size(800, 2800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      File('${tempDir.path}/external.db').writeAsStringSync('EXTDB');
      File('${tempDir.path}/imported.db').writeAsStringSync('IMPDB');
      final source = fakeSource();
      await tester.pumpWidget(
        MaterialApp(
          home: ActressDbManagePage(
            source: source,
            importService: pageService(source),
            importJobService: makeService(),
            onLibraryChanged: () async {},
            onlineEntryLoader: loader,
            onlineImportStarter: starter,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    ActressDbOnlineEntry fakeEntry() => ActressDbOnlineEntry(
      name: '官方数据库包',
      version: ActressDbPackage.libraryVersion,
      url: Uri.parse('https://example.invalid/packages/actress_db.exe'),
      sha256: 'bbcc',
      size: 79482000,
    );

    testWidgets('条目显示版号与大小、在线与本地两路并存', (tester) async {
      await pumpPage(tester, loader: () async => fakeEntry());
      expect(
        find.byKey(const ValueKey('db-online-section')),
        findsOneWidget,
      );
      final info = tester.widget<Text>(
        find.byKey(const ValueKey('db-online-entry-info')),
      );
      expect(info.data, contains('官方数据库包 20261129slim3'));
      expect(info.data, contains('75.8 MB'));
      expect(
        find.byKey(const ValueKey('db-online-import-button')),
        findsOneWidget,
      );
      // 本地两路照常在。
      expect(find.byKey(const ValueKey('dual-import-button')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('one-tap-import-button')),
        findsOneWidget,
      );
    });

    testWidgets('点在线导入 → 发起拿到正确条目', (tester) async {
      ActressDbOnlineEntry? startedWith;
      await pumpPage(
        tester,
        loader: () async => fakeEntry(),
        starter: (entry) async {
          startedWith = entry;
          return true;
        },
      );
      await tester.tap(
        find.byKey(const ValueKey('db-online-import-button')),
      );
      await tester.pump();
      expect(startedWith, isNotNull);
      expect(startedWith!.version, ActressDbPackage.libraryVersion);
    });

    testWidgets('装载失败 → 中文原因＋重试钮、本地导入照常', (tester) async {
      await pumpPage(
        tester,
        loader: () async => throw Exception('网络不通'),
      );
      expect(find.byKey(const ValueKey('db-online-retry')), findsOneWidget);
      final info = tester.widget<Text>(
        find.byKey(const ValueKey('db-online-entry-info')),
      );
      expect(info.data, contains('在线导入暂时不可用'));
      expect(info.data, contains('本地导入不受影响'));
      expect(find.byKey(const ValueKey('dual-import-button')), findsOneWidget);
    });

    testWidgets('已激活正是这一版 → 明示不用重复导入', (tester) async {
      SharedPreferences.setMockInitialValues({
        actressDbActivationPrefsKey: jsonEncode({
          'origin': 'import',
          'libraryVersion': ActressDbPackage.libraryVersion,
          'formatVersion': '1',
          'coreVersion': '2026.11.29',
          'activatedAtMs': 1,
        }),
      });
      await pumpPage(tester, loader: () async => fakeEntry());
      expect(find.text('当前导入的就是这一版，不用重复导入'), findsOneWidget);
    });
  });

  group('在线数据库自动加载（不用导入）', () {
    ActressDbSource autoSource({
      required bool hasLibrary,
      String version = '',
    }) {
      if (hasLibrary) {
        File('${tempDir.path}/imported.db').writeAsStringSync('IMPDB');
        SharedPreferences.setMockInitialValues({
          actressDbActivationPrefsKey: jsonEncode({
            'origin': 'import',
            'libraryVersion': version,
            'formatVersion': '1',
            'coreVersion': '2026.12.15',
            'activatedAtMs': 1,
          }),
        });
      }
      return ActressDbSource(
        externalPath: () async => '',
        importedPath: () async => '${tempDir.path}/imported.db',
        worksCounter: (_) async => 42,
      );
    }

    ActressDbOnlineEntry autoEntry(String version) => ActressDbOnlineEntry(
      name: '官方数据库包',
      version: version,
      url: Uri.parse('https://example.invalid/packages/actress_db.exe'),
      sha256: 'bbcc',
      size: 100,
    );

    test('加载模式没库 → 自动下载激活（loaded）', () async {
      var started = 0;
      final result = await ActressDbOnlineAutoLoad.ensure(
        modeLoader: () async => ActressDbAccessMode.load,
        source: autoSource(hasLibrary: false),
        entryLoader: () async => autoEntry('20261215slim3lyt3suren'),
        starter: (entry) async {
          started++;
          return (started: true, ok: true, error: null);
        },
      );
      expect(result.outcome, ActressDbOnlineAutoOutcome.loaded);
      expect(started, 1);
    });

    test('自导入库 → 不自动覆盖，但查在线版并明确提示', () async {
      var loaded = 0;
      final result = await ActressDbOnlineAutoLoad.ensure(
        source: autoSource(hasLibrary: true, version: '20261213custom'),
        entryLoader: () async {
          loaded++;
          return autoEntry('20261215slim3lyt3suren');
        },
        starter: (entry) async => (started: true, ok: true, error: null),
      );
      expect(result.outcome, ActressDbOnlineAutoOutcome.customKept);
      expect(loaded, 1);
      expect(result.message, contains('有新版'));
    });

    test('在线旧版 → 自动更新；同版/仓库更旧 → 不下不降级', () async {
      var started = 0;
      Future<({bool started, bool ok, String? error})> starter(
        ActressDbOnlineEntry entry,
      ) async {
        started++;
        return (started: true, ok: true, error: null);
      }

      final updated = await ActressDbOnlineAutoLoad.ensure(
        modeLoader: () async => ActressDbAccessMode.load,
        source: autoSource(hasLibrary: true, version: '20261214slim3lyt2suren'),
        entryLoader: () async => autoEntry('20261215slim3lyt3suren'),
        starter: starter,
      );
      expect(updated.outcome, ActressDbOnlineAutoOutcome.updated);
      expect(started, 1);

      ActressDbOnlineAutoLoad.resetForTest();
      final same = await ActressDbOnlineAutoLoad.ensure(
        source: autoSource(hasLibrary: true, version: '20261215slim3lyt3suren'),
        entryLoader: () async => autoEntry('20261215slim3lyt3suren'),
        starter: starter,
      );
      expect(same.outcome, ActressDbOnlineAutoOutcome.alreadyCurrent);
      expect(started, 1);

      ActressDbOnlineAutoLoad.resetForTest();
      final older = await ActressDbOnlineAutoLoad.ensure(
        source: autoSource(hasLibrary: true, version: '20261215slim3lyt3suren'),
        entryLoader: () async => autoEntry('20261214slim3lyt2suren'),
        starter: starter,
      );
      expect(older.outcome, ActressDbOnlineAutoOutcome.alreadyCurrent);
      expect(started, 1);
    });

    test('yyk vN 版号：数值比且恒新于旧长版号', () {
      expect(ActressDbOnlineAutoLoad.isNewerVersion('v1', '20270101slim3x'), isTrue);
      expect(ActressDbOnlineAutoLoad.isNewerVersion('v10', 'v2'), isTrue);
      expect(ActressDbOnlineAutoLoad.isNewerVersion('v2', 'v10'), isFalse);
      expect(ActressDbOnlineAutoLoad.isNewerVersion('v1', 'v1'), isFalse);
      expect(
        ActressDbOnlineAutoLoad.isNewerVersion(
          '20270101slim3hg1885getav67309',
          '20270101slim3hg1885',
        ),
        isTrue,
      );
    });

    test('在线库卡死修复：超时有界、size=0条目认续传、进度不假满', () {
      expect(
        ActressDbMarketImport.downloadConnectTimeout,
        lessThan(const Duration(seconds: 60)),
      );
      expect(
        ActressDbMarketImport.downloadIdleTimeout,
        lessThan(const Duration(seconds: 180)),
      );
      // 分片 manifest 合成条目 sha/size 皆空：sidecar 绑 uri 认续传
      expect(
        ActressDbMarketImport.partMetaMatches(
          {'uri': 'https://x/yyk-v8.sql', 'sha256': '', 'size': 0},
          uri: 'https://x/yyk-v8.sql',
          sha256: '',
          size: 0,
        ),
        isTrue,
      );
      expect(
        ActressDbMarketImport.partMetaMatches(
          {'uri': 'https://x/yyk-v7.sql', 'sha256': '', 'size': 0},
          uri: 'https://x/yyk-v8.sql',
          sha256: '',
          size: 0,
        ),
        isFalse,
      );
      // 旧 sidecar 无 uri 回落 sha/size
      expect(
        ActressDbMarketImport.partMetaMatches(
          {'sha256': 'abc', 'size': 10},
          uri: 'https://x/yyk-v8.sql',
          sha256: 'abc',
          size: 10,
        ),
        isTrue,
      );
      expect(ActressDbMarketImport.downloadFraction(50, 0), 0);
      expect(ActressDbMarketImport.downloadFraction(50, 100), 0.4);
      expect(ActressDbMarketImport.downloadFraction(100, 100), 0.8);
    });

    test('自动模式没库 → 远程秒开不下整包不走进度', () async {
      var started = 0;
      final result = await ActressDbOnlineAutoLoad.ensure(
        modeLoader: () async => ActressDbAccessMode.auto,
        source: autoSource(hasLibrary: false),
        entryLoader: () async => autoEntry('v8'),
        starter: (entry) async {
          started++;
          return (started: true, ok: true, error: null);
        },
      );
      expect(result.outcome, ActressDbOnlineAutoOutcome.remoteOnly);
      expect(started, 0);
    });

    test('下载失败 → failed 带中文原因', () async {
      final result = await ActressDbOnlineAutoLoad.ensure(
        modeLoader: () async => ActressDbAccessMode.load,
        source: autoSource(hasLibrary: false),
        entryLoader: () async => autoEntry('20261215slim3lyt3suren'),
        starter: (entry) async =>
            (started: true, ok: false, error: '数据库包没下完整，现有数据库没变'),
      );
      expect(result.outcome, ActressDbOnlineAutoOutcome.failed);
      expect(result.message, contains('没下完整'));
    });
  });
}
