// 演员库「本地数据库」本页内切换验收（2026-12-04 用户令）：
// 1. 点功能行「本地数据库」不推新页：导航栈不动、搜索行与
//    功能行都还在，下方列表切成本地数据库视图（测试环境没
//    挂载库 → 本页内中文空态，不白屏不跳页）。
// 2. 点「全部」切回首页作品流，本地数据库视图退场。
// 3. ActressLocalDbPage 内嵌形态单测：只出正文、不自带
//    Scaffold/AppBar；独立形态仍带 AppBar（双形态契约）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/actress_generic_db.dart';
import 'package:fqapp/actress/actress_local_db_page.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_nvku_page.dart';
import 'package:fqapp/actress/mounted_library.dart';
import 'package:fqapp/actress/whos_local_library.dart';

import 'actress_fixtures.dart';

class _FakeRepository extends AppRepository {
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
  }) async => CatalogPage(const [], page: page);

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
  Future<FilmLibraryOpenResult> open() async {
    return const FilmLibraryOpenResult(
      dbPath: '/fake/女优库.db',
      displayPath: '女优库.db',
      strict: true,
      total: 0,
      schema: GenericDbSchema(tables: [], fingerprint: 'test'),
      domain: '',
    );
  }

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

Future<void> _until(
  WidgetTester tester,
  bool Function() ready, {
  int rounds = 40,
}) async {
  for (var i = 0; i < rounds; i++) {
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    NvkuEntryCache.clearForTest();
    NvkuEntryCache.directoryResolver = null;
  });

  testWidgets('点本地数据库不跳页、本页内出空态；点全部切回', (tester) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const localWork = WhosLocalWork(
      id: 'w1',
      title: '本地作品 ABC-001',
      code: 'ABC-001',
      cover: 'https://img.test/local.jpg',
      playUrl: 'https://cdn.test/local.m3u8',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: _FakeRepository(),
          store: LocalStore(),
          filmService: _EmptyFilmService(database: MemoryActressDatabase()),
          localLibrary: WhosLocalLibrary.fromWorks(const [localWork]),
        ),
      ),
    );
    await _until(tester, () => find.text('本地作品 ABC-001').evaluate().isNotEmpty);
    expect(find.text('本地作品 ABC-001'), findsWidgets);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    expect(navigator.canPop(), isFalse);

    // 点「本地数据库」：不推页，本页内切成本地数据库视图。
    await tester.tap(find.byKey(const ValueKey('nvku-entrance-local-db')));
    await _until(
      tester,
      () => find.byKey(const ValueKey('local-db-empty')).evaluate().isNotEmpty,
    );

    // 没跳页：导航栈没多出页面，搜索行与功能行都还在原地。
    expect(navigator.canPop(), isFalse);
    expect(find.byKey(const ValueKey('nvku-search')), findsOneWidget);
    expect(find.byKey(const ValueKey('nvku-entrance-all')), findsOneWidget);
    // 2026榜单已与女优榜单合并：入口行不再单列2026榜单件。
    expect(
      find.byKey(const ValueKey('nvku-entrance-annual2026')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('nvku-entrance-film-ranking')),
      findsOneWidget,
    );
    // 列表已切换：首页作品退场（IndexedStack 未选页签为 offstage），
    // 本地数据库空态在本页内出中文说明与去处按钮，不白屏。
    expect(find.text('本地作品 ABC-001'), findsNothing);
    expect(find.byKey(const ValueKey('local-db-empty')), findsOneWidget);
    expect(find.text('还没有挂载库'), findsOneWidget);
    expect(find.byKey(const ValueKey('local-db-mount-add')), findsOneWidget);
    expect(find.byKey(const ValueKey('local-db-manage')), findsOneWidget);

    // 点「全部」切回：首页作品流回来，本地数据库视图退场。
    await tester.tap(find.byKey(const ValueKey('nvku-entrance-all')));
    await _until(tester, () => find.text('本地作品 ABC-001').evaluate().isNotEmpty);
    expect(find.text('本地作品 ABC-001'), findsWidgets);
    expect(find.byKey(const ValueKey('local-db-empty')), findsNothing);
    expect(navigator.canPop(), isFalse);
  });

  testWidgets('本地数据库页双形态：内嵌不出 AppBar、独立页带 AppBar', (tester) async {
    // 真实文件 IO 必须走 runAsync：在 testWidgets 的假时钟区里
    // 直接 await dart:io 会死锁（本测试第一版就死在这）。
    late final Directory tmp;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('local_db_embed_test');
    });
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final store = MountedLibraryStore(
      directoryResolver: () async => Directory(path.join(tmp.path, 'reg')),
    );
    final localStore = LocalStore();
    addTearDown(localStore.dispose);

    // 内嵌形态：套在宿主 Scaffold 里，只出正文空态，不自带 AppBar。
    // 本页刷新走真实文件 IO，落定等待用 _until（runAsync 放行
    // 真实异步），不用 pumpAndSettle（假时钟下等不到 IO 落定）。
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ActressLocalDbPage(
            repository: FixtureRepository(),
            store: localStore,
            mountStore: store,
            effectivePath: () async => '',
            openManagePage: () => const SizedBox.shrink(),
            embedded: true,
          ),
        ),
      ),
    );
    await _until(
      tester,
      () => find.byKey(const ValueKey('local-db-empty')).evaluate().isNotEmpty,
    );
    expect(find.byKey(const ValueKey('local-db-empty')), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);

    // 独立形态：仍是带 AppBar 的整页（老路不破）。
    await tester.pumpWidget(
      MaterialApp(
        home: ActressLocalDbPage(
          repository: FixtureRepository(),
          store: localStore,
          mountStore: store,
          effectivePath: () async => '',
          openManagePage: () => const SizedBox.shrink(),
        ),
      ),
    );
    // AppBar 在加载中就已渲染，等它没意义——等空态落定再断言。
    await _until(
      tester,
      () => find.byKey(const ValueKey('local-db-empty')).evaluate().isNotEmpty,
    );
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byKey(const ValueKey('local-db-empty')), findsOneWidget);
  });
}
