// 挂载汇总进演员库验收（2026-11-30 追加令三）：挂载库
// 作品并进 nvku 作品总流（导入库之后、在线之前），番
// 号归一去重；点挂载卡落挂载详情页（不走作品详情）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/actress_generic_db.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_nvku_page.dart';
import 'package:fqapp/actress/mounted_library.dart';
import 'package:fqapp/actress/whos_local_library.dart';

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

  testWidgets('挂载作品并进总流、与本地同番号去重、点卡落挂载详情', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const entry = MountedLibraryEntry(
      path: '/fake/外来库.db',
      name: '外来库',
      sizeBytes: 10,
      mountedAtMs: 0,
    );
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
          mountedWorksLoader: ({missavCategory, categoryName = '', query = ''}) async => [
            (
              entry: entry,
              item: const MountedLibraryItem(
                rowKey: 'id:1',
                title: '挂载同片 003ABC-001',
                cover: 'https://img.test/m1.jpg',
                category: '有码',
                rawPlay: 'https://cdn.test/m1.m3u8',
                code: '003ABC-001',
              ),
            ),
            (
              entry: entry,
              item: const MountedLibraryItem(
                rowKey: 'id:2',
                title: '挂载独有 DEF-002',
                cover: 'https://img.test/m2.jpg',
                category: '有码',
                rawPlay: 'https://cdn.test/m2.m3u8',
                code: 'DEF-002',
              ),
            ),
          ],
        ),
      ),
    );

    // 本地作品先出，挂载独有随后，同番号挂载份被去重。
    await _until(
      tester,
      () => find.text('挂载独有 DEF-002').evaluate().isNotEmpty,
    );
    expect(find.text('本地作品 ABC-001'), findsWidgets);
    expect(find.text('挂载独有 DEF-002'), findsOneWidget);
    expect(find.text('挂载同片 003ABC-001'), findsNothing);

    // 点挂载卡 → 挂载详情页（标题带库名）。
    await tester.tap(find.text('挂载独有 DEF-002'));
    await _until(
      tester,
      () => find.textContaining('挂载库').evaluate().isNotEmpty,
    );
    expect(find.textContaining('外来库'), findsWidgets);

    // 排掉详情页后台补全链的定时器（测试框架查待触发
    // 定时器）：退回上一页并推进假时钟。
    await tester.pageBack();
    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
  });

  testWidgets('库分类国产视频：挂载日本有码不混入、国产挂载照常出', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 种分类清单缓存：库里实有国产视频，分类行摆得出胶囊。
    final stamp = NvkuEntryCache.dbStamp('/fake/女优库.db');
    NvkuEntryCache.putLocalCategories(stamp, const []);
    NvkuEntryCache.putMainCategories(stamp, const [
      CatalogCategory('main:国产视频', '国产视频 · 47666'),
    ]);

    const entry = MountedLibraryEntry(
      path: '/fake/东岛影集.db',
      name: '东岛影集',
      sizeBytes: 10,
      mountedAtMs: 0,
    );
    String? seenCategoryName;
    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: _FakeRepository(),
          store: LocalStore(),
          filmService: _EmptyFilmService(database: MemoryActressDatabase()),
          localLibrary: WhosLocalLibrary.fromWorks(const [
            WhosLocalWork(
              id: 'w1',
              title: '本地作品 ABC-001',
              code: 'ABC-001',
              cover: 'https://img.test/local.jpg',
              playUrl: 'https://cdn.test/local.m3u8',
            ),
          ]),
          // 取数层故意回未过滤全集：页面守卫也须挡住混类。
          mountedWorksLoader:
              ({missavCategory, categoryName = '', query = ''}) async {
                seenCategoryName = categoryName;
                return [
                  (
                    entry: entry,
                    item: const MountedLibraryItem(
                      rowKey: 'id:9',
                      title: '挂载日本 EMAF-332',
                      cover: 'https://img.test/jp.jpg',
                      category: '高清',
                      rawPlay: 'https://cdn.test/jp.m3u8',
                      code: 'EMAF-332',
                    ),
                  ),
                  (
                    entry: entry,
                    item: const MountedLibraryItem(
                      rowKey: 'id:10',
                      title: '挂载国产 GC-001',
                      cover: 'https://img.test/gc.jpg',
                      category: '国产',
                      rawPlay: 'https://cdn.test/gc.m3u8',
                      code: 'GC-001',
                    ),
                  ),
                ];
              },
        ),
      ),
    );

    await _until(
      tester,
      () => find.text('国产视频 · 47666').evaluate().isNotEmpty,
    );
    // 总流里两部都在（挂载混排本体），点国产后日本那部须消失。
    await _until(
      tester,
      () => find.text('挂载日本 EMAF-332').evaluate().isNotEmpty,
    );
    await tester.tap(find.text('国产视频 · 47666').first);
    await _until(
      tester,
      () =>
          find.text('挂载国产 GC-001').evaluate().isNotEmpty &&
          find.text('挂载日本 EMAF-332').evaluate().isEmpty,
    );
    expect(seenCategoryName, '国产视频');
    expect(find.text('挂载国产 GC-001'), findsOneWidget);
    expect(find.text('挂载日本 EMAF-332'), findsNothing);
    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
  });
}
