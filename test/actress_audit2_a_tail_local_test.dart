// 全维度核查 A 组回归（2026-12-17）：
// A3 尾段取数失败不整链判死落盘、重开补接在线段；
// A4/D17 尾段跨代际不污染（旧分类回包不串新分类、新分
// 类尾段不被旧在飞挡住）；
// A7 本地直链在场不搜在线（含后补线与竞速 resolve）；
// A8 手动重试真重搜失败/探空线（含后补线），期约不永久
// 缓存拒绝/空结果。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_http.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/actress_generic_db.dart';
import 'package:fqapp/actress/actress_javdb_api.dart';
import 'package:fqapp/actress/actress_library_db.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_nvku_page.dart';
import 'package:fqapp/actress/actress_work_detail_page.dart';
import 'package:fqapp/actress/whos_local_library.dart';
import 'package:fqapp/cloud_drive/cloud_providers.dart' show CloudDirectLink;
import 'package:fqapp/cloud_drive/drive_code_play.dart';

import 'support/controlled_player.dart';

Future<void> _until(
  WidgetTester tester,
  bool Function() ready, {
  int rounds = 60,
}) async {
  for (var i = 0; i < rounds; i++) {
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

// ---------- nvku 尾段假件 ----------

class _TailRepository extends AppRepository {
  _TailRepository(this.onCatalog);

  final Future<CatalogPage> Function(String source, String category, int page)
  onCatalog;
  final calls = <String>[];

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async => const [];

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
    Map<String, String> filters = const {},
  }) {
    calls.add('$source|$category|$page');
    return onCatalog(source, category, page);
  }

  @override
  Future<CatalogPage> searchAcross(List<String> sources, String query) async =>
      CatalogPage(const []);

  @override
  Future<void> searchAcrossProgressive(
    List<String> sources,
    String query, {
    required void Function(String source, List<Drama> items) onSite,
    bool Function()? shouldStop,
  }) async {}

  @override
  Future<String> cover(Drama drama, {bool force = false}) async => drama.cover;

  @override
  Future<DramaDetail> detail(Drama drama) async => DramaDetail(drama, const []);

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
    int route = 0,
    bool adBlock = true,
  }) async => const PlaybackPlan(url: '');
}

class _EmptyFilmService extends FilmLibraryService {
  _EmptyFilmService({required super.database});

  @override
  Future<FilmLibraryOpenResult> open() async => const FilmLibraryOpenResult(
    dbPath: '/fake/女优库.db',
    displayPath: '女优库.db',
    strict: true,
    total: 0,
    schema: GenericDbSchema(tables: [], fingerprint: 'test'),
    domain: '',
  );

  @override
  Future<List<(String, int)>> categories() async => const [];

  @override
  Future<({String key, List<(String, int)> values})> tags() async =>
      (key: '', values: const <(String, int)>[]);

  @override
  Future<List<(String, int)>> typeFolders({
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
  }) async => const [];

  @override
  Future<Map<String, String>> typeFolderCovers({
    required List<String> typeNames,
    String videoTag = '',
    String category = '',
    String genericTagKey = '',
  }) async => const {};

  @override
  Future<List<FilmLibraryEntry>> listFilms({
    String category = '',
    String site = '',
    String actress = '',
    String query = '',
    String typeName = '',
    String videoTag = '',
    String genericTagKey = '',
    String letter = '',
    String sort = '',
    int offset = 0,
    int limit = 60,
  }) async => const [];
}

Widget _nvkuPage(_TailRepository repository, {int localCount = 35}) {
  return MaterialApp(
    home: ActressNvkuPage(
      repository: repository,
      store: LocalStore(),
      filmService: _EmptyFilmService(database: MemoryActressDatabase()),
      localLibrary: WhosLocalLibrary.fromWorks([
        for (var i = 0; i < localCount; i++)
          WhosLocalWork(
            id: 'local$i',
            title: 'LOCAL-${100 + i} 本地作品$i',
            code: 'LOCAL-${100 + i}',
          ),
      ]),
    ),
  );
}

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

// ---------- 详情页假件 ----------

class _DetailDb {
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? args,
  ]) async {
    if (sql.contains('sqlite_master')) {
      return [
        for (final t in [
          'videos',
          'video_play_urls',
          'video_actress',
          'actresses',
          'video_tag',
          'video_ranking',
          'index_categories',
        ])
          {'name': t},
      ];
    }
    if (sql.contains('PRAGMA table_info(actresses)')) {
      return [
        {'name': 'name'},
        {'name': 'avatar'},
      ];
    }
    if (sql.contains('PRAGMA table_info(videos)')) {
      return [
        {'name': 'content'},
      ];
    }
    if (sql.contains('PRAGMA')) return [];
    if (sql.contains('FROM video_play_urls')) {
      return [
        {'play_url': 'https://v.example.test/local.m3u8'},
      ];
    }
    if (sql.contains('FROM videos v') && sql.contains('WHERE v.vod_id = ?')) {
      return [
        {
          'vodId': 'sigl-020',
          'title': 'SIGL-020 样本标题',
          'pic': 'https://img.test/poster.jpg',
          'play': 'https://v.example.test/local.m3u8',
          'playAlt': '',
          'date': '2024-05-06',
          'typeName': '剧情',
          'actress': '演员甲',
        },
      ];
    }
    return [];
  }
}

class _DetailRepository extends AppRepository {
  var searchAcrossCalls = 0;

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async => const [CatalogCategory('all', '全部')];

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
    Map<String, String> filters = const {},
  }) async => CatalogPage(const [], page: page);

  @override
  Future<CatalogPage> searchAcross(List<String> sources, String query) async {
    searchAcrossCalls++;
    return CatalogPage(const []);
  }

  @override
  Future<void> searchAcrossProgressive(
    List<String> sources,
    String query, {
    required void Function(String source, List<Drama> items) onSite,
    bool Function()? shouldStop,
  }) async {}

  @override
  Future<String> cover(Drama drama, {bool force = false}) async => drama.cover;

  @override
  Future<DramaDetail> detail(Drama drama) async => DramaDetail(drama, const []);

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
    int route = 0,
    bool adBlock = true,
  }) async => const PlaybackPlan(url: '');
}

Future<String> _javdbEmpty(String url) async => jsonEncode({
  'success': true,
  'data': {'movies': [], 'magnets': []},
});

Future<FeedProbeResponse> _probeOk(
  String url,
  Map<String, String> headers,
  Duration timeout,
) async => FeedProbeResponse(
  statusCode: 200,
  headers: const {},
  headBytes: utf8.encode('#EXTM3U\n#EXT-X-VERSION:3\n'),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    NvkuEntryCache.clearForTest();
    NvkuEntryCache.directoryResolver = null;
  });

  testWidgets('A3 尾段取数失败不判死落盘：切回分类补接在线段', (tester) async {
    _tall(tester);
    var missavDown = true;
    final repository = _TailRepository((source, category, page) async {
      if (source == 'seed_chaoliu') return CatalogPage(const [], page: page);
      if (source == 'seed_missav' && category == 'release') {
        if (missavDown) throw StateError('网络不可达（测试注入）');
        return CatalogPage(const [
          Drama(
            id: 'online1',
            source: 'seed_missav',
            title: 'ONLINE-001 MissAV在线作品',
            cover: 'https://img.test/online1.jpg',
          ),
        ], page: page);
      }
      return CatalogPage(const [], page: page);
    });
    // 种一份「本地首屏已落盘、尾段从未出货」的缓存（上次
    // 首屏在线段取数失败的落盘形态）。
    NvkuEntryCache.putWorksFirstPage(
      'missav:release',
      '',
      scope: 'v4||',
      rows: const [
        Drama(
          id: 'local0',
          source: 'local',
          title: 'LOCAL-100 本地作品0',
          cover: 'https://img.test/local0.jpg',
        ),
      ],
      hasMore: true,
      tailStage: 0,
      tailPage: 1,
      tailDone: false,
      primaryDone: false,
      shownCodes: const ['LOCAL-100'],
    );

    await tester.pumpWidget(_nvkuPage(repository, localCount: 0));
    await _until(
      tester,
      () => repository.calls.contains('seed_missav|release|1'),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('LOCAL-100'), findsWidgets);
    expect(
      find.textContaining('ONLINE-001'),
      findsNothing,
      reason: 'MissAV 挂时只有本地',
    );
    final persisted = NvkuEntryCache.worksFirstPage(
      'missav:release',
      '',
      scope: 'v4||',
    );
    expect(persisted, isNotNull);
    expect(persisted!.tailDone, isFalse, reason: '失败不许整链判死落盘');
    expect(persisted.tailStage, 0, reason: '失败不许推进段位');

    // 切走再切回（MissAV 已恢复）：缓存恢复补接尾段。
    await _until(tester, () => find.text('中文字幕').evaluate().isNotEmpty);
    await tester.tap(find.text('中文字幕').first);
    await _until(
      tester,
      () => repository.calls.contains('seed_missav|chinese-subtitle|1'),
    );
    missavDown = false;
    await tester.tap(find.text('新作上市').first);
    await _until(
      tester,
      () => find.textContaining('ONLINE-001').evaluate().isNotEmpty,
    );
    expect(
      find.textContaining('ONLINE-001'),
      findsWidgets,
      reason: '尾段失败不判死，切回补接 MissAV 在线段',
    );
  });

  testWidgets('A4 尾段跨代际：旧分类迟到回包不串新分类、新尾段不被挡', (tester) async {
    _tall(tester);
    final releaseGate = Completer<CatalogPage>();
    final repository = _TailRepository((source, category, page) {
      if (source == 'seed_chaoliu') {
        return Future.value(CatalogPage(const [], page: page));
      }
      if (source == 'seed_missav' && category == 'release') {
        return releaseGate.future;
      }
      if (source == 'seed_missav' && category == 'chinese-subtitle') {
        return Future.value(
          CatalogPage(const [
            Drama(
              id: 'cn1',
              source: 'seed_missav',
              title: 'CN-001 中文字幕在线作品',
              cover: 'https://img.test/cn1.jpg',
            ),
          ], page: page),
        );
      }
      return Future.value(CatalogPage(const [], page: page));
    });

    await tester.pumpWidget(_nvkuPage(repository));
    await _until(
      tester,
      () => repository.calls.contains('seed_missav|release|1'),
    );

    // 旧分类尾段还在飞时切到中文字幕：新尾段照常取数出货。
    await _until(tester, () => find.text('中文字幕').evaluate().isNotEmpty);
    await tester.tap(find.text('中文字幕').first);
    await _until(
      tester,
      () => find.textContaining('CN-001').evaluate().isNotEmpty,
    );
    expect(
      find.textContaining('CN-001'),
      findsWidgets,
      reason: '新分类尾段不被旧代际在飞标记挡住',
    );

    // 旧分类回包迟到：整批丢弃，不许串进新分类列表。
    releaseGate.complete(
      CatalogPage(const [
        Drama(
          id: 'old1',
          source: 'seed_missav',
          title: 'OLD-001 旧分类在线作品',
          cover: 'https://img.test/old1.jpg',
        ),
      ], page: 1),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.textContaining('OLD-001'),
      findsNothing,
      reason: '旧代际尾段回包不许污染新分类',
    );
    expect(find.textContaining('CN-001'), findsWidgets);
  });

  testWidgets('A7 本地直链在场：在线线与后补线一次都不搜', (tester) async {
    _tall(tester);
    var onlineFetchCalls = 0;
    final repository = _DetailRepository();
    final player = ControlledNativePlayer();
    await tester.pumpWidget(
      MaterialApp(
        home: ActressWorkDetailPage.local(
          vodId: 'sigl-020',
          fallback: ActressLibraryDbFallback(
            pathResolver: () async => '/fake/女优库.db',
            opener: (path) async => _DetailDb().query,
          ),
          repository: repository,
          javdbClient: JavdbApiClient(fetch: _javdbEmpty),
          onlineFetch: (url, headers) async {
            onlineFetchCalls++;
            throw StateError('网络不可达（测试注入）');
          },
          probeFetch: _probeOk,
          playerFactory: () => player,
          playUrlPrep: (url, headers) async => url,
          raceGate: const Duration(seconds: 6),
          lateLineWindow: const Duration(seconds: 1),
        ),
      ),
    );
    await _until(
      tester,
      () => player.calls.any((c) => c.startsWith('create:')),
    );
    // 给后台搜/后补现拉留足作案时间。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 600)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      player.calls.any((c) => c.startsWith('create:')),
      isTrue,
      reason: '本地直链应起播',
    );
    expect(onlineFetchCalls, 0, reason: '本地在场不搜 Dart 在线线');
    expect(repository.searchAcrossCalls, 0, reason: '本地在场不搜 py 在线线/后补线');
  });

  testWidgets('A8 全灭后点重试：失败/探空线含后补线真重搜', (tester) async {
    _tall(tester);
    var onlineFetchCalls = 0;
    final repository = _DetailRepository();
    final player = ControlledNativePlayer();
    await tester.pumpWidget(
      MaterialApp(
        home: ActressWorkDetailPage.byCode(
          code: 'SIGL-020',
          title: 'SIGL-020',
          fallback: ActressLibraryDbFallback(
            pathResolver: () async => '/fake/女优库.db',
            opener: (path) async => _EmptyDetailDb().query,
          ),
          repository: repository,
          javdbClient: JavdbApiClient(fetch: _javdbEmpty),
          onlineFetch: (url, headers) async {
            onlineFetchCalls++;
            throw StateError('网络不可达（测试注入）');
          },
          probeFetch: _probeOk,
          // 云盘线注入未登入假件：不注入走生产 finder 真
          // IO 悬挂，竞速只能靠总闸超时落定、重试重置等
          // 待同样被它拖满，收尾 timer 排不空。
          drivePlayFinder: DriveCodePlayFinder(
            isLoggedIn: () async => false,
            search: (keyword) async => const [],
            directLink: (file) async =>
                const CloudDirectLink(url: 'https://x.test/none.m3u8'),
          ),
          playerFactory: () => player,
          playUrlPrep: (url, headers) async => url,
          raceGate: const Duration(seconds: 6),
          lateLineWindow: const Duration(seconds: 1),
        ),
      ),
    );
    await _until(
      tester,
      () => find.textContaining('暂无可播线路').evaluate().isNotEmpty,
      rounds: 120,
    );
    expect(find.textContaining('暂无可播线路'), findsWidgets);
    final fetchBefore = onlineFetchCalls;
    final searchBefore = repository.searchAcrossCalls;
    expect(fetchBefore, greaterThan(0));
    expect(searchBefore, greaterThan(0));

    // 点错误文案本身即重试：文案 IgnorePointer 穿透到海报
    // 手势层（整张海报可点），finder 本体不命中属预期。
    await tester.tap(
      find.textContaining('暂无可播线路').first,
      warnIfMissed: false,
    );
    await _until(
      tester,
      () =>
          onlineFetchCalls > fetchBefore &&
          repository.searchAcrossCalls > searchBefore,
      rounds: 80,
    );
    expect(
      onlineFetchCalls,
      greaterThan(fetchBefore),
      reason: '重试须真重搜失败的 Dart 线（期约不永久拒绝）',
    );
    expect(
      repository.searchAcrossCalls,
      greaterThan(searchBefore),
      reason: '重试须真重搜探空的 py/后补线（空结果不永久判死）',
    );
    // 等第二轮竞速落定重新落「暂无可播线路」，并排空假
    // 时钟（code-meta 4 秒超时 timer 等）：重试秒通时不
    // 等落定就收尾会报 Timer pending（此前点按被文案吃
    // 掉、空等轮次把假时钟耗过 4 秒，掩盖了这一点）。
    await _until(
      tester,
      () => find.textContaining('暂无可播线路').evaluate().isEmpty,
      rounds: 80,
    );
    await _until(
      tester,
      () => find.textContaining('暂无可播线路').evaluate().isNotEmpty,
      rounds: 120,
    );
    expect(find.textContaining('暂无可播线路'), findsWidgets);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
  });
}

class _EmptyDetailDb {
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? args,
  ]) async => const [];
}
