// 详情页两态分开验收（2026-11-30 自查 #3）：全线查找失败
// （网络/站点异常）时报「线路查找失败…点播放键重试」，不
// 许冒充「暂无可播线路」（那是全部线探空、确实没有时才
// 用的）。与 autosearch 文件分开：两页的后台补全链互不
// 污染。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_http.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_library_db.dart';
import 'package:fqapp/actress/actress_work_detail_page.dart';

import 'support/controlled_player.dart';
import 'dart:convert';

class _EmptyDb {
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? args,
  ]) async => const [];
}

class _FakeRepository extends AppRepository {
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

Future<FeedProbeResponse> _probeOk(
  String url,
  Map<String, String> headers,
  Duration timeout,
) async {
  return FeedProbeResponse(
    statusCode: 200,
    headers: const {},
    headBytes: utf8.encode('#EXTM3U\n#EXT-X-VERSION:3\n'),
  );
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

  testWidgets('全线查找失败不报在线被墙原因、只报暂无可播线路', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(420, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Future<String> failingFetch(String url, Map<String, String> headers) {
      throw StateError('网络不可达（测试注入）');
    }

    final player = ControlledNativePlayer();
    final db = _EmptyDb();
    await tester.pumpWidget(
      MaterialApp(
        home: ActressWorkDetailPage.byCode(
          code: '003T28-276',
          title: '003T28-276',
          fallback: ActressLibraryDbFallback(
            pathResolver: () async => '/fake/女优库.db',
            opener: (path) async => db.query,
          ),
          repository: _FakeRepository(),
          onlineFetch: failingFetch,
          probeFetch: _probeOk,
          playerFactory: () => player,
          playUrlPrep: (url, headers) async => url,
          raceGate: const Duration(seconds: 6),
          lateLineWindow: const Duration(seconds: 1),
        ),
      ),
    );

    // 竞速全灭后（2026-12-17 本地优先令）：在线被墙原因不上屏，
    // 只报「暂无可播线路，点播放键重试」。
    await _until(
      tester,
      () => find.textContaining('暂无可播线路').evaluate().isNotEmpty,
      rounds: 120,
    );
    expect(find.textContaining('暂无可播线路'), findsWidgets);
    expect(find.textContaining('线路查找失败'), findsNothing);
    expect(
      player.calls.any((c) => c.startsWith('create:')),
      isFalse,
      reason: '全线失败不许起播',
    );
  });
}
