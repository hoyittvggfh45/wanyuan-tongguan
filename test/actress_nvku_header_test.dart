// 演员库页头部改版验收（2026-12-01 用户令两件）：
// ①顶栏「库文件名标题（女优库.db）+ 在线/本地徽标 + 刷新钮」
//   整行删除、右边刷新一并删；删行后不留空带——搜索框直接
//   顶到页首（只剩顶栏常规内边距）。搜索框与设置齿轮保留。
// ②页面背景改用 App 同款魔蚁渐变（MoyiPageBackground），
//   Scaffold 本体透明，不再是 AvPlay 浅色白底。
// 假影视库服务的 displayPath 故意给 '女优库.db'：旧版顶栏
// 会把这个文件名当标题渲染出来，新版必须全页搜不到。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/actress_generic_db.dart';
import 'package:fqapp/actress/actress_list_page.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_nvku_page.dart';
import 'package:fqapp/actress/whos_local_library.dart';
import 'package:fqapp/widgets/series_detail/moyi_detail_theme.dart';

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

  test('左上角统计含总视频真实作品总数三行', () {
    const overview = ActressSyncOverview(
      persons: 37193,
      personsWithWorks: 35268,
      works: 680524,
      sources: {},
      lastUpdatedAt: 0,
    );
    expect(
      actressLeadingCountLabel(overview),
      '演员 37193（有作品 35268）\n作品 680524\n总视频 680524',
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    NvkuEntryCache.clearForTest();
    NvkuEntryCache.directoryResolver = null;
  });

  testWidgets('顶栏标题行与刷新已删、搜索框顶到页首、背景走 App 同款渐变', (
    tester,
  ) async {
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
    // 等作品流落定（页面进入稳态后断言，避免开机瞬间假象）。
    await _until(
      tester,
      () => find.text('本地作品 ABC-001').evaluate().isNotEmpty,
    );
    expect(find.text('本地作品 ABC-001'), findsWidgets);

    // ① 标题行整行不存在：库文件名标题、在线/本地徽标都没了。
    expect(find.text('女优库.db'), findsNothing);
    expect(find.text('在线 + 本地'), findsNothing);
    expect(find.text('本地库'), findsNothing);
    // 右边刷新钮不存在（顶栏那颗；首页下拉刷新不是钮、不在此列）。
    expect(find.byTooltip('刷新'), findsNothing);
    expect(find.byIcon(Icons.refresh_rounded), findsNothing);

    // 搜索框与设置齿轮保留（删行没误伤同栏其他元素）。
    final search = find.byKey(const ValueKey('nvku-search'));
    expect(search, findsOneWidget);
    expect(find.byKey(const ValueKey('nvku-manage-open')), findsOneWidget);

    // 删行不留空带：搜索框顶边只剩顶栏常规上内边距（8dp）+
    // 安全区（测试环境为 0），离页首应在一个小带内；旧版带
    // 标题行时搜索框要再往下约一整行（≥44dp）。
    final searchTop = tester.getTopLeft(search).dy;
    expect(searchTop, lessThan(24));

    // ③ 演员库顶部没有黑底白字「返回选择页签」条（用户
    // 2026-12-14 18:37 令「演员库有黑条也删，没有就不动」：
    // 核查演员库从未挂过该条，页面不动，此断言锁住不回潮）。
    expect(find.byKey(const Key('tab_picker_return')), findsNothing);
    expect(find.text('返回选择页签'), findsNothing);
    expect(find.textContaining('当前：'), findsNothing);

    // ② 背景：Scaffold 透明 + MoyiPageBackground 渐变层在场。
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
    expect(scaffold.backgroundColor, Colors.transparent);
    expect(find.byType(MoyiPageBackground), findsOneWidget);
  });
}
