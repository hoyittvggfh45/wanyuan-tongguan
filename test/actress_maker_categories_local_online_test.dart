// 人妻斩/一本道/东京热分开显示、本地在线都要
// （2026-12-21 用户令）：三家是三个独立分类胶囊，各自
// 本地段按厂商证据取库里作品、在线段走潮流 MJV 对应
// 厂商类，同屏都要出，不许只剩在线或整页空。
// yk90 实查本地： 一本道 1751 部、东京热 368 部、
// 人妻斩 56 部（厂牌榜前 40 三家都不在，旧映射本地恒空）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/actress_generic_db.dart';
import 'package:fqapp/actress/actress_mjv_mapping.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/actress_nvku_page.dart';
import 'package:fqapp/actress/missav_categories.dart';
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
  }) async {
    // 在线段：潮流 MJV 厂商类各回一部独有在线作品。
    final online = switch (category) {
      final c when c.contains('一本道') => const Drama(
        id: 'online-1pondo',
        source: 'seed_chaoliu',
        title: '在线一本道 ONP-001',
        cover: 'https://img.test/onp.jpg',
        tags: ['ONP-001'],
      ),
      final c when c.contains('東京熱') => const Drama(
        id: 'online-tokyohot',
        source: 'seed_chaoliu',
        title: '在线东京热 N9999',
        cover: 'https://img.test/n9999.jpg',
        tags: ['N9999'],
      ),
      final c when c.contains('人妻斬り') => const Drama(
        id: 'online-marriedslash',
        source: 'seed_chaoliu',
        title: '在线人妻斩 KI-999999',
        cover: 'https://img.test/ki.jpg',
        tags: ['KI-999999'],
      ),
      _ => null,
    };
    return CatalogPage(online == null ? const [] : [online], page: page);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    NvkuEntryCache.clearForTest();
    NvkuEntryCache.directoryResolver = null;
  });

  test('三家分开：独立分类、独立本地证据、独立在线映射', () {
    final row = missavCategoryRow();
    final ids = row.map((c) => c.id).toList();
    expect(ids, contains('missav:marriedslash'));
    expect(ids, contains('missav:1pondo'));
    expect(ids, contains('missav:tokyohot'));
    // 本地证据互不串：东京热认东热简称、人妻斩认斩り写法。
    expect(
      missavMakerEvidence('tokyohot').titleKeywords,
      containsAll(['东京热', '东热']),
    );
    expect(
      missavMakerEvidence('marriedslash').titleKeywords,
      containsAll(['人妻斩', '人妻斩り']),
    );
    expect(missavMakerEvidence('1pondo').brands, contains('pondo'));
    // 在线映射三家各走各的潮流厂商类。
    final online = {
      mjvTailCategoryFor('marriedslash'),
      mjvTailCategoryFor('1pondo'),
      mjvTailCategoryFor('tokyohot'),
    };
    expect(online.length, 3);
    expect(online, isNot(contains(null)));
  });

  testWidgets('点东京热/一本道/人妻斩：本地与在线同屏都要', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: ActressNvkuPage(
          repository: _FakeRepository(),
          store: LocalStore(),
          filmService: _EmptyFilmService(database: MemoryActressDatabase()),
          localLibrary: WhosLocalLibrary.fromWorks(const [
            WhosLocalWork(
              id: 'lsp-1',
              title: '1Pondo 一本道 041323_001 本地一本道',
              code: 'lsp-1',
              cover: 'https://img.test/lp.jpg',
              playUrl: 'https://cdn.test/lp.m3u8',
            ),
            WhosLocalWork(
              id: 'n1006',
              title: 'n1006 东热本地作品',
              code: 'n1006',
              cover: 'https://img.test/n1006.jpg',
              playUrl: 'https://cdn.test/n1006.m3u8',
            ),
            WhosLocalWork(
              id: 'ki-190905',
              title: '人妻斩りki190905 本地人妻斩',
              code: 'ki-190905',
              cover: 'https://img.test/ki190905.jpg',
              playUrl: 'https://cdn.test/ki190905.m3u8',
            ),
            WhosLocalWork(
              id: 'abc-001',
              title: '无关本地 ABC-001',
              code: 'ABC-001',
              cover: 'https://img.test/abc.jpg',
              playUrl: 'https://cdn.test/abc.m3u8',
            ),
          ]),
          mountedWorksLoader:
              ({missavCategory, categoryName = '', query = ''}) async =>
                  const [],
        ),
      ),
    );

    Future<void> pickChip(String label) async {
      final chip = find.byKey(ValueKey('nvku-chip-missav:$label'));
      // 分类胶囊横滑行：拖到目标胶囊建出来再点。
      for (var i = 0; i < 20 && chip.evaluate().isEmpty; i++) {
        await tester.drag(find.byType(ListView).first, const Offset(-300, 0));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(chip, findsOneWidget, reason: label);
      await tester.ensureVisible(chip);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(chip);
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 东京热：本地东热简称命中 + 在线潮流同屏，无关不混。
    await _until(tester, () => find.byType(ListView).evaluate().isNotEmpty);
    await pickChip('tokyohot');
    await _until(
      tester,
      () =>
          find.textContaining('东热本地作品').evaluate().isNotEmpty &&
          find.textContaining('在线东京热').evaluate().isNotEmpty,
    );
    expect(find.textContaining('东热本地作品'), findsWidgets);
    expect(find.textContaining('在线东京热'), findsWidgets);
    expect(find.textContaining('本地一本道'), findsNothing);
    expect(find.textContaining('无关本地'), findsNothing);

    // 一本道：本地标题证据命中 + 在线同屏。
    await pickChip('1pondo');
    await _until(
      tester,
      () =>
          find.textContaining('本地一本道').evaluate().isNotEmpty &&
          find.textContaining('在线一本道').evaluate().isNotEmpty,
    );
    expect(find.textContaining('本地一本道'), findsWidgets);
    expect(find.textContaining('在线一本道'), findsWidgets);
    expect(find.textContaining('东热本地作品'), findsNothing);

    // 人妻斩：本地斩り写法命中 + 在线同屏。
    await pickChip('marriedslash');
    await _until(
      tester,
      () =>
          find.textContaining('本地人妻斩').evaluate().isNotEmpty &&
          find.textContaining('在线人妻斩').evaluate().isNotEmpty,
    );
    expect(find.textContaining('本地人妻斩'), findsWidgets);
    expect(find.textContaining('在线人妻斩'), findsWidgets);
    expect(find.textContaining('本地一本道'), findsNothing);

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
  });
}
