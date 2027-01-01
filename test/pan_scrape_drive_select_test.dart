// 选网盘刮削批（2026-12-15 用户令「刮削设置选择选择网盘
// 来刮削」）：
// - 设置：出厂全选、老存档无键全选、存过空集一家不刮、
//   勾选落盘往返；
// - 队列：只发现/刮削勾选且已登录的盘，没勾的不列目录不
//   入队；取消勾选待刮暂停不丢、进度不显在跑，重新勾上
//   起轮续刮；
// - 设置页：逐家勾选＋登录态标注，取消一家落盘。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/cloud_drive/cloud_drive_types.dart';
import 'package:fqapp/cloud_drive/pan_scrape_adapter.dart';
import 'package:fqapp/cloud_drive/pan_scrape_ad_disposal.dart';
import 'package:fqapp/cloud_drive/pan_scrape_auto_queue.dart';
import 'package:fqapp/cloud_drive/pan_scrape_cache.dart';
import 'package:fqapp/cloud_drive/pan_scrape_identify.dart';
import 'package:fqapp/cloud_drive/pan_scrape_models.dart';
import 'package:fqapp/cloud_drive/pan_scrape_service.dart';
import 'package:fqapp/cloud_drive/pan_scrape_settings.dart';
import 'package:fqapp/cloud_drive/pan_scrape_settings_page.dart';

Future<void> settle([int turns = 80]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _FakeAdapter extends PanScrapeAdapter {
  int calls = 0;

  @override
  PanScrapeSiteSpec get spec => const PanScrapeSiteSpec(
    id: 'fake',
    name: '假站',
    kinds: {
      PanScrapeKind.coded,
      PanScrapeKind.uncensored,
      PanScrapeKind.fc2,
      PanScrapeKind.cid,
      PanScrapeKind.film,
      PanScrapeKind.domestic,
    },
    fields: {'title', 'cover'},
    method: 'api',
  );

  @override
  Future<PanScrapedMeta?> fetch(PanScrapeContext ctx) async {
    calls++;
    return const PanScrapedMeta(
      title: '刮到的标题',
      cover: 'https://img.example/cover.jpg',
      sourceSite: 'fake',
    );
  }
}

PanScrapeSettings _settings(Set<String> drives) {
  final d = PanScrapeDefaults.settings;
  return PanScrapeSettings(
    autoScrape: true,
    adultChainEnabled: d.adultChainEnabled,
    chains: const {
      'coded': ['fake'],
      'uncensored': ['fake'],
      'fc2': ['fake'],
      'cid': ['fake'],
      'film': ['fake'],
      'domestic': ['fake'],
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
    enabledDriveIds: drives,
  );
}

CloudDriveFile _file(String id, String name) => CloudDriveFile(
  id: id,
  name: name,
  isFolder: false,
  kind: CloudFileKind.video,
  sizeBytes: 500 * 1024 * 1024,
  modifiedMs: 1,
);

class _Rig {
  _Rig(Set<String> drives) {
    queue = PanScrapeAutoQueue(
      service: _service(drives),
      lister: (providerId, folderId, page) async {
        listed.add(providerId);
        return (files: [_file('f-$providerId', 'IPX-123.mp4')], hasMore: false);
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
  }

  final adapter = _FakeAdapter();
  final cache = PanScrapeMemoryCache();
  final listed = <String>[];
  late final PanScrapeAutoQueue queue;

  PanScrapeService _service(Set<String> drives) => PanScrapeService(
    settings: _settings(drives),
    adapters: {'fake': adapter},
    cache: cache,
    sleeper: (_) async {},
  );

  void reloadDrives(Set<String> drives) =>
      queue.reloadSettings(_service(drives));
}

void main() {
  group('选盘设置值', () {
    test('出厂全选十一家，老存档无键全选，空集一家不刮', () {
      expect(PanScrapeDefaults.settings.enabledDriveIds, panScrapeAllDriveIds);
      expect(panScrapeDriveOptions.length, 11);
      expect(panScrapeAllDriveIds, containsAll(['webdav', 'alist', 'emby']));
      final legacy = PanScrapeSettings.fromJson(
        const {},
        defaults: PanScrapeDefaults.settings,
      );
      expect(legacy.enabledDriveIds, panScrapeAllDriveIds);
      final none = PanScrapeSettings.fromJson(const {
        'enabledDriveIds': <String>[],
      }, defaults: PanScrapeDefaults.settings);
      expect(none.enabledDriveIds, isEmpty);
      expect(none.scrapeDriveEnabled('pan115'), isFalse);
    });

    test('只选 115 落盘往返，未知 id 过滤', () {
      final saved = PanScrapeDefaults.settings.copyWith(
        enabledDriveIds: {'pan115', '不存在的盘'},
      );
      final restored = PanScrapeSettings.fromJson(
        saved.toJson(),
        defaults: PanScrapeDefaults.settings,
      );
      expect(restored.enabledDriveIds, {'pan115'});
      expect(restored.scrapeDriveEnabled('pan115'), isTrue);
      expect(restored.scrapeDriveEnabled('pikpak'), isFalse);
    });
  });

  group('队列按选盘刮削', () {
    test('只选 115：PikPak 不列目录不刮，115 正常刮', () async {
      final rig = _Rig({'pan115'});
      rig.queue.onLoggedInProviders({'pan115', 'pikpak'});
      await settle();
      expect(rig.listed, ['pan115']);
      expect(rig.adapter.calls, 1);
      expect(rig.queue.progress.value['pikpak'], isNull);
      // 引擎刷新钩子喂没勾的盘也不入队。
      final offered = rig.queue.offerFiles(
        'pikpak',
        folderId: 'root',
        folderName: '',
        files: [_file('x1', 'SSIS-001.mp4')],
      );
      expect(offered, isEmpty);
      await settle();
      expect(rig.adapter.calls, 1);
    });

    test('取消勾选待刮暂停不丢不显在跑，重新勾上续刮', () async {
      final rig = _Rig({'pan115', 'pikpak'});
      // 先关泵取任务：并发改 0 被夹到 1，改用未登录喂队不
      // 行——直接登录后立刻取消勾选，待刮应留队暂停。
      rig.queue.onLoggedInProviders({'pikpak'});
      rig.reloadDrives({'pan115'});
      await settle();
      final callsAfterPause = rig.adapter.calls;
      expect(rig.queue.progress.value['pikpak'], isNull);
      expect(rig.queue.progress.value.active, isFalse);
      // 重新勾上：起发现轮把没刮完的续上。
      rig.reloadDrives({'pan115', 'pikpak'});
      await settle();
      expect(rig.adapter.calls, greaterThanOrEqualTo(callsAfterPause));
      expect(rig.listed.where((id) => id == 'pikpak').length, greaterThan(0));
      final record = await rig.cache.byItem('pikpak|pikpak:f-pikpak');
      expect(record?.meta, isNotNull);
    });

    test('一家没选：登录也不发现不刮，重刮请求挂起待选盘', () async {
      final rig = _Rig(const {});
      rig.queue.onLoggedInProviders({'pan115'});
      rig.queue.requestRescrape();
      await settle();
      expect(rig.listed, isEmpty);
      expect(rig.adapter.calls, 0);
      // 选上 115 后挂起的重刮请求补消费。
      rig.reloadDrives({'pan115'});
      await settle();
      expect(rig.listed, contains('pan115'));
      expect(rig.adapter.calls, greaterThan(0));
    });
  });

  group('设置页选网盘', () {
    testWidgets('逐家勾选标登录态，取消 PikPak 落盘', (tester) async {
      tester.view.physicalSize = const Size(390, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final store = PanScrapeSettingsStore();
      await tester.pumpWidget(
        MaterialApp(
          home: PanScrapeSettingsPage(
            initial: PanScrapeDefaults.settings,
            store: store,
            loggedInDriveIdsOverride: const {'pan115'},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('选择要刮削的网盘'), findsOneWidget);
      CheckboxListTile tileOf(String id) => tester.widget<CheckboxListTile>(
        find.byKey(ValueKey('pan-setting-drive-$id')),
      );
      expect(tileOf('pan115').value, isTrue);
      expect(tileOf('pikpak').value, isTrue);
      expect(find.text('已登录，勾选后刮削这个网盘'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('pan-setting-drive-pikpak')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tileOf('pikpak').value, isFalse);
      final loaded = await store.load();
      expect(loaded.enabledDriveIds, isNot(contains('pikpak')));
      expect(loaded.enabledDriveIds, contains('pan115'));
      final prefs = await SharedPreferences.getInstance();
      final json =
          jsonDecode(prefs.getString(PanScrapeSettingsStore.storageKey)!)
              as Map<String, dynamic>;
      expect(json['enabledDriveIds'], isNot(contains('pikpak')));
    });
  });
}
