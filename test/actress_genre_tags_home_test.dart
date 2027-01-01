// 演员库首页「类型」类别更新数据库标签验收（2026-12-21
// 用户令「演员库首页那些分类里有个类别把标签更新上去」
// 「点击标签类别是视频列表卡片不跳转页面」「标签改成
// 女优库那种 卡片列表带作品 点击标签进入视频列表」）：
// ① 点「类型」当前页摆数据库标签卡片列表（照女优库卡：
// 代表作品封面+标签名+约 N 部+代表作品标题，脏标签不
// 摆）；② 点标签卡当前页出该标签的视频列表卡片，不推
// 新页、不走 MissAV 在线类型索引；③ 点「全部标签」回
// 卡片列表。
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

class _FakeRepository extends AppRepository {
  final catalogCalls = <String>[];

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
    catalogCalls.add(category);
    return CatalogPage(const [], page: page);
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

/// 带标签的假影视库：标签含一个脏标签（日期码），按标签
/// 取作品只回对应标签那部。
class _TagFilmService extends FilmLibraryService {
  _TagFilmService({required super.database});

  final listTags = <String>[];

  @override
  Future<FilmLibraryOpenResult> open() async {
    return const FilmLibraryOpenResult(
      dbPath: '/fake/女优库.db',
      displayPath: '女优库.db',
      strict: true,
      total: 2,
      schema: GenericDbSchema(tables: [], fingerprint: 'test'),
      domain: '',
    );
  }

  @override
  Future<({String key, List<(String, int)> values})> tags() async => (
    key: 'video_tag.tag_name',
    values: const [('巨乳', 2), ('061224-001', 9), ('中文字幕', 1)],
  );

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
    required int offset,
    required int limit,
  }) async {
    listTags.add(videoTag);
    if (videoTag != '巨乳' || offset > 0) return const [];
    return const [
      FilmLibraryEntry(
        vodId: 'abcd-001',
        title: 'ABCD-001 标签作品',
        coverUrl: 'https://img.test/abcd001.jpg',
        playUrl: 'https://cdn.test/abcd001.m3u8',
        code: 'ABCD-001',
        site: '黄色仓库',
        sites: ['黄色仓库'],
      ),
    ];
  }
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

  testWidgets('类型：摆数据库标签 → 点标签当前页出视频卡不跳转', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = _FakeRepository();
    final filmService = _TagFilmService(database: MemoryActressDatabase());
    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: repository,
          store: LocalStore(),
          filmService: filmService,
          localLibrary: WhosLocalLibrary.fromWorks(const []),
        ),
      ),
    );
    await _until(tester, () => find.text('类型').evaluate().isNotEmpty);

    // 点「类型」：当前页摆数据库标签卡片列表（女优库那种
    // 卡：代表作品封面+标签名+约 N 部），脏标签不摆。
    await tester.tap(find.text('类型').first);
    await _until(
      tester,
      () =>
          find.byKey(const ValueKey('nvku-genre-tag-巨乳')).evaluate().isNotEmpty,
    );
    expect(
      find.byKey(const ValueKey('nvku-genre-tag-grid')),
      findsOneWidget,
      reason: '标签摆卡片列表不摆胶囊名录',
    );
    final grid = find.byKey(const ValueKey('nvku-genre-tag-grid'));
    expect(
      find.descendant(of: grid, matching: find.text('巨乳')),
      findsOneWidget,
    );
    expect(find.text('约 2 部'), findsOneWidget);
    expect(
      find.descendant(of: grid, matching: find.text('中文字幕')),
      findsOneWidget,
    );
    expect(find.text('约 1 部'), findsOneWidget);
    expect(find.textContaining('061224-001'), findsNothing, reason: '脏标签不摆');
    // 卡片带代表作品：封面图 + 代表作品标题随卡摆出。
    await _until(
      tester,
      () => find.text('ABCD-001 标签作品').evaluate().isNotEmpty,
    );
    expect(find.text('ABCD-001 标签作品'), findsOneWidget);
    expect(
      repository.catalogCalls,
      isNot(contains('genres')),
      reason: '有数据库标签时不走 MissAV 在线类型索引',
    );

    // 点标签：进入视频列表，分类行还在（没跳转页面），
    // 标题切到标签名，名录收起只留当前标签一行。
    await tester.ensureVisible(
      find.byKey(const ValueKey('nvku-genre-tag-巨乳')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('nvku-genre-tag-巨乳')));
    await _until(
      tester,
      () =>
          find.byKey(const ValueKey('nvku-genre-tag-grid')).evaluate().isEmpty &&
          find.textContaining('ABCD-001 标签作品').evaluate().isNotEmpty,
    );
    expect(find.textContaining('ABCD-001 标签作品'), findsWidgets);
    expect(find.text('类型'), findsWidgets, reason: '还在演员库首页当前页');
    expect(
      find.byKey(const ValueKey('nvku-genre-tag-巨乳')),
      findsOneWidget,
      reason: '当前标签留在视频列表上方一行',
    );
    // 点标签进入视频列表：名录收起，其余标签不再占满屏
    // 把视频列表压到最底下（2026-12-21 用户截图再令）。
    expect(
      find.byKey(const ValueKey('nvku-genre-tag-中文字幕')),
      findsNothing,
      reason: '选了标签收起名录直达视频列表',
    );
    expect(find.byKey(const ValueKey('nvku-drill-back')), findsNothing);
    expect(filmService.listTags, contains('巨乳'));

    // 点「全部标签」回标签卡片列表，视频列表收起。
    await tester.tap(find.byKey(const ValueKey('nvku-genre-tag-all')));
    await _until(
      tester,
      () => find
          .byKey(const ValueKey('nvku-genre-tag-grid'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.text('约 2 部'), findsOneWidget);
    expect(find.byKey(const ValueKey('nvku-genre-tag-中文字幕')), findsOneWidget);
  });
}
