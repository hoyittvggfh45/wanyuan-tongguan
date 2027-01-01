// 2027-01-01 用户真机三件：①账号管理 115 已登录、多媒体
// 报「还没有登录任何网盘」刮削不出；②网盘背景黑看不见字；
// ③刮削进度右上角应有圆圈在转。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/cloud_drive/cloud_drive_client.dart';
import 'package:fqapp/cloud_drive/cloud_drive_models.dart';
import 'package:fqapp/cloud_drive/cloud_drive_types.dart';
import 'package:fqapp/cloud_drive/cloud_multimedia_body.dart';
import 'package:fqapp/cloud_drive/cloud_tab_page.dart';
import 'package:fqapp/cloud_drive/pan_scrape_ad_disposal.dart';
import 'package:fqapp/cloud_drive/pan_scrape_adapter.dart';
import 'package:fqapp/cloud_drive/pan_scrape_auto_queue.dart';
import 'package:fqapp/cloud_drive/pan_scrape_cache.dart';
import 'package:fqapp/cloud_drive/pan_scrape_identify.dart';
import 'package:fqapp/cloud_drive/pan_scrape_models.dart';
import 'package:fqapp/cloud_drive/pan_scrape_service.dart';
import 'package:fqapp/cloud_drive/pan_scrape_settings.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/widgets/home/home_scrape_progress_button.dart';

class _FakeGateway implements CloudCatalogGateway {
  @override
  Future<CatalogPage> catalog({
    required String source,
    required int page,
    required String query,
    required String category,
  }) async => CatalogPage(const []);

  @override
  Future<DramaDetail> detail(Drama drama) => throw UnimplementedError();

  @override
  Future<PlaybackPlan> resolve(Drama drama, Episode episode) =>
      throw UnimplementedError();

  @override
  Future<bool> seedFileEntry({
    required String providerId,
    required CloudDriveFile file,
  }) async => false;
}

class _FakeAdapter extends PanScrapeAdapter {
  int calls = 0;
  @override
  PanScrapeSiteSpec get spec => const PanScrapeSiteSpec(
    id: 'fake',
    name: '假站',
    kinds: {PanScrapeKind.coded, PanScrapeKind.film},
    fields: {'title', 'cover'},
    method: 'api',
  );
  @override
  Future<PanScrapedMeta?> fetch(PanScrapeContext ctx) async {
    calls++;
    return const PanScrapedMeta(
      title: '刮到的标题',
      cover: 'https://img.example/c.jpg',
      sourceSite: 'fake',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    PanScrapeAutoBootstrap.resetForTest();
    SourceRegistry.instance.setCloudDriveEntries(const []);
  });

  testWidgets('登录集合晚到：保活多媒体页由空态切到已登录墙', (tester) async {
    SourceRegistry.instance.setCloudDriveEntries(const []);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CloudMultimediaBody(
            clientFactory: (id) => CloudDriveContentClient(
              providerId: id,
              gateway: _FakeGateway(),
            ),
            coverFetcher: (_) async => '',
            metadataFetcher:
                ({
                  required String title,
                  String? year,
                  String? typeHint,
                }) async => null,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('还没有登录任何网盘'), findsOneWidget);

    // 账号管理页登录成功后站表刷新（refresh 落表同路）。
    SourceRegistry.instance.setCloudDriveEntries(const [
      SourceEntry(
        id: 'cloud:pan115',
        name: '115网盘',
        kind: SourceKind.cloudDrive,
        extra: {'contentType': 'video'},
      ),
    ]);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('还没有登录任何网盘'), findsNothing);
    expect(find.byKey(const ValueKey('pan-multimedia-empty')), findsNothing);
  });

  test('网盘页深底白字：浅色主题下也成套可读', () {
    final theme = CloudTabPage.readableTheme(ThemeData.light());
    expect(theme.colorScheme.brightness, Brightness.dark);
    expect(theme.colorScheme.onSurface, Colors.white);
    expect(theme.scaffoldBackgroundColor.computeLuminance(), lessThan(0.05));
    expect(theme.textTheme.bodyMedium?.color, Colors.white);
    expect(theme.cardTheme.color, theme.colorScheme.surface);
  });

  testWidgets('页内补刮右上角圆圈转并显百分比，刮完消失', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: HomeScrapeProgressButton(onlyWhenActive: true),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);

    PanScrapeAutoBootstrap.pageScrapeProgress.value = (done: 1, total: 4);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('25'), findsOneWidget);

    PanScrapeAutoBootstrap.pageScrapeProgress.value = null;
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  test('刮削开着选盘空集自愈全选，关着空集保留', () {
    final healed = PanScrapeSettings.fromJson(const {
      'scrapeStartVersion': 1,
      'autoScrape': true,
      'enabledDriveIds': <String>[],
    }, defaults: PanScrapeDefaults.settings);
    expect(healed.enabledDriveIds, panScrapeAllDriveIds);
    expect(healed.scrapeDriveEnabled('pan115'), isTrue);
    final off = PanScrapeSettings.fromJson(const {
      'scrapeStartVersion': 1,
      'autoScrape': false,
      'enabledDriveIds': <String>[],
    }, defaults: PanScrapeDefaults.settings);
    expect(off.enabledDriveIds, isEmpty);
  });

  test('同集登录催发现轮：列目录刮出落缓存', () async {
    final d = PanScrapeDefaults.settings;
    final settings = PanScrapeSettings(
      autoScrape: true,
      adultChainEnabled: d.adultChainEnabled,
      chains: const {
        'coded': ['fake'],
        'film': ['fake'],
      },
      enabledSites: const {'fake'},
      fieldPriority: d.fieldPriority,
      siteRate: const {'fake': (minInterval: Duration.zero, maxRetries: 0)},
      successNeedsCoverAndTitle: d.successNeedsCoverAndTitle,
      preferHdCover: d.preferHdCover,
      preferVerticalPoster: d.preferVerticalPoster,
      cacheTtl: d.cacheTtl,
      negativeCacheTtl: d.negativeCacheTtl,
      maxCacheEntries: d.maxCacheEntries,
      concurrency: d.concurrency,
      perPageCap: d.perPageCap,
      tmdbLanguage: d.tmdbLanguage,
      javdbCookie: d.javdbCookie,
      javdbImageCdnRewrite: d.javdbImageCdnRewrite,
      enabledCategories: d.enabledCategories,
      archiveViewEnabled: d.archiveViewEnabled,
      realMoveEnabled: false,
      enabledDriveIds: const {'pan115'},
    );
    final adapter = _FakeAdapter();
    final cache = PanScrapeMemoryCache();
    var listed = 0;
    final queue = PanScrapeAutoQueue(
      service: PanScrapeService(
        settings: settings,
        adapters: {'fake': adapter},
        cache: cache,
        sleeper: (_) async {},
      ),
      lister: (providerId, folderId, page) async {
        listed++;
        return (
          files: [
            CloudDriveFile(
              id: 'f1',
              name: 'IPX-123.mp4',
              isFolder: false,
              kind: CloudFileKind.video,
              sizeBytes: 500 * 1024 * 1024,
              modifiedMs: 1,
            ),
          ],
          hasMore: false,
        );
      },
      rootFolderIdOf: (_) => 'root',
      disposalStore: PanAdDisposalMemoryStore(),
      stateStore: PanAutoQueueMemoryStore(),
      adMover: ({required providerId, required fileId}) async => true,
      adRestorer:
          ({
            required providerId,
            required fileId,
            required targetFolderId,
          }) async => true,
      sleeper: (_) async {},
      pageDelay: Duration.zero,
    );
    // 登录集合先喂过一遍又清掉模拟同集保活：直接催轮。
    queue.onLoggedInProviders({'pan115'});
    for (var i = 0; i < 80; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(listed, greaterThan(0));
    expect(adapter.calls, 1);
    expect((await cache.allRecords()).isNotEmpty, isTrue);
    // 再催一次不重复刮已办件。
    queue.kickDiscovery();
    for (var i = 0; i < 80; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(adapter.calls, 1);
  });
}
