import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/cloud_drive/cloud_drive_client.dart';
import 'package:fqapp/cloud_drive/cloud_drive_models.dart';
import 'package:fqapp/cloud_drive/cloud_drive_types.dart';
import 'package:fqapp/models/media_item.dart' hide Episode;
import 'package:fqapp/pages/kernel_player_page.dart';
import 'package:fqapp/pages/mdk_player_page.dart';
import 'package:fqapp/pages/mpv_player_page.dart';
import 'package:fqapp/pages/player_page.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/player_display_preferences.dart';
import 'package:fqapp/services/player_kernel.dart';
import 'package:fqapp/services/player_panel_preferences.dart';
import 'package:fqapp/services/player_preferences.dart';
import 'package:fqapp/widgets/player/player_video_layout.dart';

class _FakeStore implements ReaderStore {
  Map<String, dynamic>? entry;

  @override
  Future<Map<String, dynamic>?> historyEntry(String id) async =>
      entry == null ? null : Map<String, dynamic>.from(entry!);

  @override
  Future<void> addHistory(Map<String, dynamic> value) async {
    entry = Map<String, dynamic>.from(value);
  }

  @override
  Future<void> updateProgress(
    String id,
    int episode,
    double progress, {
    String? chapterId,
    double? position,
    double? maxScroll,
  }) async {}

  @override
  Future<void> accumulateReadTime(
    String bookId,
    String kind,
    double seconds, {
    DateTime? at,
  }) async {}

  @override
  Future<Set<String>> watchedEpisodeIds(String id) async => <String>{};

  @override
  Future<void> markEpisodeWatched(String id, Iterable<String> ids) async {}

  @override
  Future<void> forgetWatchedEpisodes(String id) async {}
}

List<Chapter> _eps() => [
  for (var i = 0; i < 2; i++)
    Chapter(itemId: 'ep-$i', title: '第 ${i + 1} 集', volumeName: ''),
];

/// 假网盘引擎接缝：resolve 按集 id 回带/不带 forceMpv 的计划。
class _ForceGateway implements CloudCatalogGateway {
  @override
  Future<CatalogPage> catalog({
    required String source,
    required int page,
    required String query,
    required String category,
  }) async => CatalogPage(const [], hasMore: false, page: 1);

  @override
  Future<DramaDetail> detail(Drama drama) async => DramaDetail(drama, const []);

  @override
  Future<PlaybackPlan> resolve(Drama drama, Episode episode) async {
    if (episode.id == 'disc1') {
      return const PlaybackPlan(
        url: 'https://cdn.example/disc.iso',
        forceMpv: true,
      );
    }
    return const PlaybackPlan(url: 'https://cdn.example/movie.mp4');
  }

  @override
  Future<bool> seedFileEntry({
    required String providerId,
    required CloudDriveFile file,
  }) async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('铺满默认（PlayerPanelPreferences.loadFillScreen）', () {
    test('未存过值 → 默认完整显示 false（2026-12-19 用户报拉伸）', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await PlayerPanelPreferences.loadFillScreen(), isFalse);
      expect(
        await PlayerPanelPreferences.loadFillScreen(portrait: false),
        isFalse,
      );
    });

    test('旧键存过 true → 作废，仍完整显示', () async {
      SharedPreferences.setMockInitialValues({'is_fill_screen': true});
      expect(await PlayerPanelPreferences.loadFillScreen(), isFalse);
    });

    test('新键手动开撑满 → true，铺满是手动档', () async {
      SharedPreferences.setMockInitialValues({
        'is_fill_screen_contain_v2': true,
      });
      expect(await PlayerPanelPreferences.loadFillScreen(), isTrue);
    });
  });

  group('铺满布局（PlayerVideoLayout）', () {
    test('fitFor 只看撑满开关：全屏也不再强制完整显示', () {
      expect(
        PlayerVideoLayout.fitFor(fillScreen: true, fullScreen: true),
        VideoFit.fillFrame,
      );
      expect(
        PlayerVideoLayout.fitFor(fillScreen: true, fullScreen: false),
        VideoFit.fillFrame,
      );
      expect(
        PlayerVideoLayout.fitFor(fillScreen: false, fullScreen: true),
        VideoFit.contain,
      );
      expect(
        PlayerVideoLayout.fitFor(fillScreen: false, fullScreen: false),
        VideoFit.contain,
      );
    });

    test('calculate：16:9 宽片源不传 forceFill 降级、传了真铺满', () {
      const window = Size(800, 400);
      const videoSize = Size(1920, 1080); // 16:9，宽高比 1.778 ≥ 1.666
      final demoted = PlayerVideoLayout.calculate(
        window: window,
        insets: EdgeInsets.zero,
        videoSize: videoSize,
        fit: VideoFit.fillFrame,
        fullScreen: true,
      );
      // 降级＝整幅塞进视口：宽 711 < 视口 800，画面没有铺满画框
      // （留带形态随画框比例而变，用户截图里是上下带）。
      expect(demoted.video.width, lessThan(demoted.viewport.width));
      final filled = PlayerVideoLayout.calculate(
        window: window,
        insets: EdgeInsets.zero,
        videoSize: videoSize,
        fit: VideoFit.fillFrame,
        fullScreen: true,
        forceFill: true,
      );
      expect(filled.video.width, greaterThanOrEqualTo(window.width));
      expect(filled.video.height, greaterThanOrEqualTo(window.height));
    });
  });

  group('MPV 画面模式映射', () {
    test('等比铺满 → cover，完整画面 → contain', () {
      expect(mpvVideoFitForMode(PlayerDisplayMode.zoom), BoxFit.cover);
      expect(mpvVideoFitForMode(PlayerDisplayMode.fit), BoxFit.contain);
    });
  });

  group('件③ forceMpv 透传', () {
    test('DramaPlaySource.toResponse：forceMpv 才出 force_mpv 键', () {
      const forced = DramaPlaySource(url: 'https://a/v.iso', forceMpv: true);
      expect(forced.toResponse()['force_mpv'], isTrue);
      const plain = DramaPlaySource(url: 'https://a/v.mp4');
      expect(plain.toResponse().containsKey('force_mpv'), isFalse);
    });

    test('EpisodeSource.fromResponse 解析 force_mpv，缺省 false', () {
      final forced = EpisodeSource.fromResponse({
        'video_url': 'https://example.com/v.iso',
        'force_mpv': true,
      });
      expect(forced.forceMpv, isTrue);
      final plain = EpisodeSource.fromResponse({
        'video_url': 'https://example.com/v.mp4',
      });
      expect(plain.forceMpv, isFalse);
      // withVariant / withSubs 不丢 forceMpv。
      expect(
        forced
            .withVariant(
              const EpisodeVariant(
                name: '低清',
                url: 'https://example.com/v2.iso',
                keyHex: '',
                height: 480,
              ),
            )
            .forceMpv,
        isTrue,
      );
      expect(forced.withSubs(const []).forceMpv, isTrue);
    });
  });

  group('件③ 网盘客户端 playSource 透传 forceMpv', () {
    test('引擎计划 forceMpv=true → DramaPlaySource.forceMpv=true', () async {
      final client = CloudDriveContentClient(
        providerId: 'pan115',
        gateway: _ForceGateway(),
      );
      final forced = await client.playSource(
        const DramaSiteEpisode(
          videoId: 'disc1',
          title: 'disc.iso',
          seriesId: 'pan115:disc1',
        ),
      );
      expect(forced.forceMpv, isTrue);
      expect(forced.toResponse()['force_mpv'], isTrue);
      final plain = await client.playSource(
        const DramaSiteEpisode(
          videoId: 'file1',
          title: 'movie.mp4',
          seriesId: 'pan115:file1',
        ),
      );
      expect(plain.forceMpv, isFalse);
    });
  });

  group('件③ KernelPlayerPage forceKernel 路由', () {
    setUp(() {
      PlayerPreferences.resetKernelForTest();
      debugPlatformIsAndroidOverride = null;
    });
    tearDown(() {
      debugPlatformIsAndroidOverride = null;
      PlayerPreferences.kernel.value = PlaybackKernel.exo;
    });

    testWidgets('偏好 EXO＋forceKernel MPV（安卓）→ 构建 MPV 页', (tester) async {
      debugPlatformIsAndroidOverride = true;
      await tester.pumpWidget(
        MaterialApp(
          home: KernelPlayerPage(
            bookId: 'b1',
            title: '测试剧',
            eps: _eps(),
            startIndex: 0,
            historyStore: _FakeStore(),
            contentLoader: (_) async => {
              'video_url': 'https://example.invalid/v.mp4',
            },
            forceKernel: PlaybackKernel.mpv,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(MpvPlayerPage), findsOneWidget);
      expect(find.byType(PlayerPage), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('forceExo 优先于 forceKernel → 构建 PlayerPage', (tester) async {
      debugPlatformIsAndroidOverride = true;
      await tester.pumpWidget(
        MaterialApp(
          home: KernelPlayerPage(
            bookId: 'b1',
            title: '测试剧',
            eps: _eps(),
            startIndex: 0,
            historyStore: _FakeStore(),
            contentLoader: (_) async => {
              'video_url': 'https://example.invalid/v.mp4',
            },
            forceExo: true,
            forceKernel: PlaybackKernel.mpv,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(find.byType(MpvPlayerPage), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('D37 强制 MPV 切 MDK 带目标内核，不靠偏好兜底', (tester) async {
      debugPlatformIsAndroidOverride = true;
      // 偏好停在 EXO：旧口径 _replaceWith 丢 forceKernel，切 MDK
      // 会按偏好落回 EXO 页。
      PlayerPreferences.kernel.value = PlaybackKernel.exo;
      await tester.pumpWidget(
        MaterialApp(
          home: KernelPlayerPage(
            bookId: 'b1',
            title: '测试剧',
            eps: _eps(),
            startIndex: 0,
            historyStore: _FakeStore(),
            contentLoader: (_) async => {
              'video_url': 'https://example.invalid/v.mp4',
            },
            forceKernel: PlaybackKernel.mpv,
          ),
        ),
      );
      await tester.pump();
      final mpvPage = tester.widget<MpvPlayerPage>(
        find.byType(MpvPlayerPage),
      );
      mpvPage.onSwitchToMdk!(0, null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(MdkPlayerPage), findsOneWidget);
      expect(find.byType(PlayerPage), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('forceKernel MPV 在非安卓仍回 EXO（平台门口径不变）', (
      tester,
    ) async {
      debugPlatformIsAndroidOverride = false;
      await tester.pumpWidget(
        MaterialApp(
          home: KernelPlayerPage(
            bookId: 'b1',
            title: '测试剧',
            eps: _eps(),
            startIndex: 0,
            historyStore: _FakeStore(),
            contentLoader: (_) async => {
              'video_url': 'https://example.invalid/v.mp4',
            },
            forceKernel: PlaybackKernel.mpv,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(find.byType(MpvPlayerPage), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });
  });
}
