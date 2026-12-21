// 演员库首页「最近更新」混合显示验收（2026-12-21 用户
// 令「把演员库首页那个最近更新分类显示本地数据库最近合
// 并过来的和站点在线混合显示出来」）：
// ① 交错纯函数本地/在线逐张混排、任一段先完另一段接后
// 不丢卡；② 点「最近更新」首屏本地段与站点在线段同屏
// 交错（在线第一张进第一行，不再本地整段排完在线沉
// 底）；③ 翻页继续混合（本地下一页+在线尾段下一批交
// 错接上）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_nvku_page.dart';
import 'package:fqapp/actress/javdb_api.dart';
import 'package:fqapp/actress/missav_categories.dart';
import 'package:fqapp/actress/whos_local_library.dart';

/// 在线段假仓库：潮流每日更新（content_news/all）回在线
/// 作品一页，其余分类回空。
class _OnlineRepository extends AppRepository {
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
    catalogCalls.add('$source/$category/$page');
    if (category == 'content_news/all' && page == 1) {
      return CatalogPage([
        for (var i = 1; i <= 6; i++)
          Drama(
            id: 'onla-00$i',
            source: source,
            sourceId: 'onla-00$i',
            title: 'ONLA-00$i 在线作品$i',
            cover: 'https://img.test/onla$i.jpg',
          ),
      ], page: page);
    }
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

/// JavDB 最新段假件：第一页回在线作品，后页取空收链。
class _FakeJavdb extends JavdbApiClient {
  @override
  Future<List<JavdbMovie>> latestMovies({int page = 1}) async {
    if (page > 1) return const [];
    return [
      for (var i = 1; i <= 4; i++)
        JavdbMovie(
          id: 'javd$i',
          number: 'JAVD-00$i',
          title: 'JAVD-00$i 在线作品$i',
          coverUrl: 'https://img.test/javd$i.jpg',
        ),
    ];
  }
}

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

/// 网格里该标题的纵坐标（首页轮播条也会摆同名作品，只
/// 认作品网格里的那张）。
double _dyOf(WidgetTester tester, String text) => tester
    .getTopLeft(
      find
          .descendant(
            of: find.byType(GridView),
            matching: find.textContaining(text),
          )
          .first,
    )
    .dy;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    NvkuEntryCache.clearForTest();
    NvkuEntryCache.directoryResolver = null;
  });

  test('交错混排：本地在线逐张交错，一段先完另一段接后不丢卡', () {
    expect(interleaveRecentMixed(['L1', 'L2', 'L3'], ['O1', 'O2']), [
      'L1',
      'O1',
      'L2',
      'O2',
      'L3',
    ]);
    expect(interleaveRecentMixed(['L1'], ['O1', 'O2', 'O3']), [
      'L1',
      'O1',
      'O2',
      'O3',
    ]);
    expect(interleaveRecentMixed(const <String>[], ['O1']), ['O1']);
    expect(interleaveRecentMixed(['L1'], const <String>[]), ['L1']);
  });

  testWidgets('最近更新：本地与站点在线首屏交错、翻页继续混合', (tester) async {
    // 手机尺寸 390x900：作品网格三列（maxCrossAxisExtent
    // 140），内容高过视口、能真滑到底触发翻页。
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = _OnlineRepository();
    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: repository,
          store: LocalStore(),
          javdbClient: _FakeJavdb(),
          localLibrary: WhosLocalLibrary.fromWorks([
            for (var i = 1; i <= 40; i++)
              WhosLocalWork(
                id: 'loca-${i.toString().padLeft(3, '0')}',
                title: 'LOCA-${i.toString().padLeft(3, '0')} 本地作品$i',
                cover: 'https://img.test/loca$i.jpg',
                playUrl: 'https://cdn.test/loca$i.m3u8',
                code: 'LOCA-${i.toString().padLeft(3, '0')}',
                brand: 'loca',
              ),
          ]),
        ),
      ),
    );
    await _until(tester, () => find.text('最近更新').evaluate().isNotEmpty);

    // 点「最近更新」：本地 30 张 + 在线 6 张交错首屏。
    await tester.tap(find.text('最近更新').first);
    await _until(
      tester,
      () => find.textContaining('ONLA-001').evaluate().isNotEmpty,
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 在线第一张与本地第一张同行（交错），不是本地整段
    // 排完在线沉底；本地第二张也在第一行（L1 O1 L2）。
    expect(
      (_dyOf(tester, 'ONLA-001') - _dyOf(tester, 'LOCA-001')).abs(),
      lessThan(4),
      reason: '在线段混进首屏第一行',
    );
    expect(
      (_dyOf(tester, 'LOCA-002') - _dyOf(tester, 'LOCA-001')).abs(),
      lessThan(4),
      reason: '本地在线逐张交错 L1 O1 L2',
    );
    expect(
      _dyOf(tester, 'ONLA-002'),
      greaterThan(_dyOf(tester, 'ONLA-001')),
      reason: '在线第二张在下一行交错',
    );

    // 翻页：滑到底触发下一页，本地第 31 张与 JavDB 在线
    // 段交错接上（在线不只首屏混、翻页继续混）。
    for (var i = 0; i < 12; i++) {
      final scrollable = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byWidgetPredicate(
                (w) => w is ListView && w.scrollDirection == Axis.vertical,
              ),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 120));
      if (find.textContaining('JAVD-001').evaluate().isNotEmpty) break;
    }
    await _until(
      tester,
      () => find.textContaining('JAVD-001').evaluate().isNotEmpty,
    );
    expect(find.textContaining('LOCA-031'), findsWidgets, reason: '本地翻到第二页');
    expect(find.textContaining('JAVD-001'), findsWidgets, reason: '翻页在线段继续混入');
  });
}
