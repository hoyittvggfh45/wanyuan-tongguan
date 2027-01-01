// MissAV 索引分类两级下钻验收（2026-11-30 追加令一①）：
// 类型/发行商是站内索引页——第一级回子分类名录（条目
// 没有文件夹标记），点子分类才出视频列表。此前条目模
// 型丢文件夹标记、页面把子分类当作品打开，下钻永远触
// 发不了（真机「分类点开没有作品」）。本测试钉：
// ① 点「类型」出子分类名录；② 点子分类按其 id 再取目
// 录、出真视频卡；③ 子分类卡不走作品打开路径。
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
import 'package:fqapp/actress/whos_local_library.dart';

/// 可编程仓库：MissAV 目录按 category 给固定回包，并记
/// 录每次目录请求的 category（验下钻参数）。
class _FakeRepository extends AppRepository {
  final catalogCalls = <String>[];
  final catalogSources = <String>[];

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
  }) async {
    catalogSources.add(source);
    if (source != 'seed_missav') return CatalogPage(const [], page: page);
    catalogCalls.add(category);
    switch (category) {
      case 'genres':
        // 索引页回的子分类名录：无番号、无文件夹标记
        // （站点条目模型的真实形态）。
        return CatalogPage(const [
          Drama(id: 'genres/vr', source: 'missav', title: 'VR'),
          Drama(id: 'genres/creampie', source: 'missav', title: '中出'),
        ], page: page);
      case 'genres/vr':
        return CatalogPage(const [
          Drama(
            id: 'vrwork1',
            source: 'missav',
            title: 'VR-001 示例作品',
            cover: 'https://img.test/vr1.jpg',
          ),
        ], page: page);
      case 'release':
        return CatalogPage(const [
          Drama(
            id: 'missavonline1',
            source: 'seed_missav',
            title: 'ONLINE-001 MissAV在线作品',
            cover: 'https://img.test/online1.jpg',
          ),
        ], page: page);
      default:
        return CatalogPage(const [], page: page);
    }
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

/// 空影视库服务（只覆写页面会走的几口，回空/零）。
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

  testWidgets('类型：子分类名录 → 点 VR → 出真视频列表', (tester) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = _FakeRepository();
    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: repository,
          store: LocalStore(),
          filmService: _EmptyFilmService(database: MemoryActressDatabase()),
          localLibrary: WhosLocalLibrary.fromWorks(const []),
        ),
      ),
    );
    await _until(tester, () => find.text('类型').evaluate().isNotEmpty);

    // 点「类型」分类行 → 第一级出子分类名录。
    await tester.tap(find.text('类型').first);
    await _until(
      tester,
      () =>
          find.text('VR').evaluate().isNotEmpty &&
          find.text('中出').evaluate().isNotEmpty,
    );
    expect(find.text('VR'), findsWidgets, reason: '子分类名录应出 VR');
    expect(find.text('中出'), findsWidgets, reason: '子分类名录应出 中出');
    expect(repository.catalogCalls, contains('genres'));

    // 点子分类 VR 卡（网格里的那张；分类行另有同名胶囊
    // 「VR」——取最后一个匹配，即网格卡）。
    await tester.tap(find.text('VR').last);
    await _until(
      tester,
      () => find.textContaining('VR-001').evaluate().isNotEmpty,
    );
    expect(
      find.textContaining('VR-001 示例作品'),
      findsWidgets,
      reason: '下钻后应出该子分类的视频列表',
    );
    expect(
      repository.catalogCalls,
      contains('genres/vr'),
      reason: '下钻应以子分类 id 再取目录',
    );
    // 下钻态有「返回分类」入口（整搬批既有形态）。
    expect(find.byKey(const ValueKey('nvku-drill-back')), findsOneWidget);
  });

  testWidgets('首页首屏：本地满页也接 MissAV 在线段（直写 seed id）', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = _FakeRepository();
    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: repository,
          store: LocalStore(),
          filmService: _EmptyFilmService(database: MemoryActressDatabase()),
          // 本地 35 部：首屏主流满页（30）未翻完——旧口径
          // 尾段永远轮不到，首页只剩本地数据库。
          localLibrary: WhosLocalLibrary.fromWorks([
            for (var i = 0; i < 35; i++)
              WhosLocalWork(
                id: 'local$i',
                title: 'LOCAL-${100 + i} 本地作品$i',
                code: 'LOCAL-${100 + i}',
              ),
          ]),
        ),
      ),
    );
    await _until(
      tester,
      () => repository.catalogCalls.contains('release'),
    );
    expect(
      repository.catalogSources,
      contains('seed_missav'),
      reason: 'MissAV 在线段须直写真注册站 id，不靠裸 id 兜底',
    );
    expect(
      repository.catalogCalls,
      contains('release'),
      reason: '本地满页未翻完，首屏也应接一批 MissAV 在线段',
    );
  });
}
