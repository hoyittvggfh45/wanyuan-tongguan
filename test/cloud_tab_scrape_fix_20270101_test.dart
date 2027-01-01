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
import 'package:fqapp/cloud_drive/pan_scrape_auto_queue.dart';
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
}
