// 网盘媒体库海报墙（pan_media_ui_20261130）：
// 1) 组墙纯函数：分组与组序、按稳定钥匙去重、范围过滤、
//    hero/最近更新取数与倒序、负记录兜底、虚拟处置摘组；
// 2) 墙视图：hero 评分角标只在有真评分时显、卡片点击与
//    组头「全部」回调；
// 3) 多媒体页：默认媒体库视图、与文件夹视图切换往返。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/cloud_drive/cloud_drive_client.dart';
import 'package:fqapp/cloud_drive/cloud_drive_types.dart';
import 'package:fqapp/cloud_drive/cloud_drive_models.dart';
import 'package:fqapp/cloud_drive/cloud_multimedia_body.dart';
import 'package:fqapp/cloud_drive/pan_media_wall.dart';
import 'package:fqapp/cloud_drive/pan_scrape_cache.dart';
import 'package:fqapp/cloud_drive/pan_scrape_models.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/source_picker_sheet.dart';

PanScrapedMeta meta({
  String title = '',
  String cover = '',
  String poster = '',
  String rating = '',
  String releaseDate = '',
  String code = '',
  int tmdbId = 0,
  List<String> tags = const [],
  int durationMinutes = 0,
}) => PanScrapedMeta(
  title: title,
  cover: cover,
  poster: poster,
  rating: rating,
  releaseDate: releaseDate,
  code: code,
  tmdbId: tmdbId,
  tags: tags,
  durationMinutes: durationMinutes,
);

PanScrapeCacheRecord record({
  required int at,
  required String idk,
  PanScrapedMeta? meta,
}) => PanScrapeCacheRecord(atMs: at, identityKey: idk, meta: meta);

/// 假网关（与 cloud_multimedia_entry_test 同款）：按
/// `source|category|query` 回夹具页。
class _FakeGateway implements CloudCatalogGateway {
  _FakeGateway(this.pages);
  final Map<String, CatalogPage> pages;

  @override
  Future<CatalogPage> catalog({
    required String source,
    required int page,
    required String query,
    required String category,
  }) async => pages['$source|$category|$query'] ?? CatalogPage(const []);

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
  group('组墙纯函数 buildPanMediaWall', () {
    test('按分类分组、组序照定稿序，组内时间倒序', () {
      final data = buildPanMediaWall(
        records: {
          'pan115|f-movie': record(
            at: 100,
            idk: 'film:desheng||',
            meta: meta(title: '得胜', cover: 'https://x/c.jpg', tmdbId: 11),
          ),
          'pan115|f-tv': record(
            at: 300,
            idk: 'film:mushenji|2024|1',
            meta: meta(title: '牧神记', cover: 'https://x/t.jpg'),
          ),
          'pan115|f-coded': record(
            at: 200,
            idk: 'code:SSIS-001',
            meta: meta(
              title: '有码作',
              cover: 'https://x/a.jpg',
              code: 'SSIS-001',
            ),
          ),
          'pan115|f-fc2': record(
            at: 400,
            idk: 'code:FC2-PPV-1234567',
            meta: meta(
              title: 'FC2作',
              cover: 'https://x/f.jpg',
              code: 'FC2-PPV-1234567',
            ),
          ),
          'pan115|f-cid': record(
            at: 500,
            idk: 'cid:ssni00321',
            meta: meta(title: '素人作', cover: 'https://x/s.jpg'),
          ),
        },
        providerScope: {'pan115'},
      );
      expect(data.groups.map((g) => g.id).toList(), [
        'movie',
        'tv',
        'coded',
        'fc2',
        'amateur',
      ]);
      expect(data.groups.first.entries.single.title, '得胜');
      expect(data.scrapedCount, 5);
      // 最近更新：全体正记录按落缓存时间倒序。
      expect(data.recent.map((e) => e.title).toList(), [
        '素人作',
        'FC2作',
        '牧神记',
        '有码作',
        '得胜',
      ]);
    });

    test('同稳定钥匙多文件去重，只留最新一条', () {
      final data = buildPanMediaWall(
        records: {
          'pan115|old': record(
            at: 100,
            idk: 'code:SSIS-001',
            meta: meta(
              title: '旧文件',
              cover: 'https://x/1.jpg',
              code: 'SSIS-001',
            ),
          ),
          'pan115|new': record(
            at: 900,
            idk: 'code:SSIS-001',
            meta: meta(
              title: '新文件',
              cover: 'https://x/2.jpg',
              code: 'SSIS-001',
            ),
          ),
        },
        providerScope: {'pan115'},
      );
      expect(data.scrapedCount, 1);
      expect(data.recent.single.itemKey, 'pan115|new');
      expect(data.recent.single.title, '新文件');
    });

    test('范围外网盘不进墙；hero 只收有图者且按时间倒序、限 8', () {
      final records = <String, PanScrapeCacheRecord>{
        'quark|q1': record(
          at: 9999,
          idk: 'code:SSIS-999',
          meta: meta(title: '别盘的', cover: 'https://x/q.jpg', code: 'SSIS-999'),
        ),
      };
      for (var i = 0; i < 10; i++) {
        records['pan115|h$i'] = record(
          at: 100 + i,
          idk: 'code:CODE-$i',
          meta: meta(title: '片$i', cover: 'https://x/$i.jpg', code: 'CODE-$i'),
        );
      }
      records['pan115|noimg'] = record(
        at: 5000,
        idk: 'code:NOIMG-1',
        meta: meta(title: '没图的', code: 'NOIMG-1'),
      );
      final data = buildPanMediaWall(
        records: records,
        providerScope: {'pan115'},
      );
      expect(data.scrapedCount, 11);
      expect(data.hero, hasLength(8));
      expect(data.hero.first.title, '片9');
      expect(data.hero.any((e) => e.title == '没图的'), isFalse);
      expect(data.hero.any((e) => e.title == '别盘的'), isFalse);
      // 最近更新限 12 且倒序：没图的虽无图仍是成果、居首。
      expect(data.recent.first.title, '没图的');
    });

    test('负记录进未识别兜底组，标题回落番号/片名键', () {
      final data = buildPanMediaWall(
        records: {
          'pan115|n1': record(at: 100, idk: 'code:CWPBD-079'),
          'pan115|n2': record(at: 200, idk: 'film:佚名之作||'),
        },
        providerScope: {'pan115'},
      );
      expect(data.groups, isEmpty);
      expect(data.unidentified.map((e) => e.title).toList(), [
        '佚名之作',
        'CWPBD-079',
      ]);
      expect(data.unidentified.every((e) => !e.scraped), isTrue);
      expect(data.unidentified.every((e) => e.cover.isEmpty), isTrue);
    });

    test('虚拟处置条目只进广告组，不进分组/未识别/hero', () {
      final data = buildPanMediaWall(
        records: {
          'pan115|ad1': record(
            at: 100,
            idk: 'code:SSIS-001',
            meta: meta(
              title: '广告片',
              cover: 'https://x/ad.jpg',
              code: 'SSIS-001',
            ),
          ),
          'pan115|ad2': record(at: 200, idk: 'code:ADS-002'),
          'pan115|ok': record(
            at: 300,
            idk: 'code:SSIS-002',
            meta: meta(
              title: '正常片',
              cover: 'https://x/ok.jpg',
              code: 'SSIS-002',
            ),
          ),
        },
        providerScope: {'pan115'},
        virtualDisposedKeys: {'pan115|ad1', 'pan115|ad2'},
      );
      expect(data.ads.map((e) => e.itemKey).toList(), [
        'pan115|ad2',
        'pan115|ad1',
      ]);
      expect(data.scrapedCount, 1);
      expect(data.unidentified, isEmpty);
      expect(data.hero.single.title, '正常片');
    });

    test('文件夹记录带文件夹标记；正记录判不出分类落「其他」组', () {
      final data = buildPanMediaWall(
        records: {
          'pan115|folder:fld1': record(
            at: 100,
            idk: 'code:SSIS-001',
            meta: meta(
              title: '番号夹',
              cover: 'https://x/d.jpg',
              code: 'SSIS-001',
            ),
          ),
          'pan115|partial': record(
            at: 200,
            idk: '',
            meta: meta(cover: 'https://x/p.jpg'),
          ),
        },
        providerScope: {'pan115'},
      );
      final folderEntry = data.recent.firstWhere(
        (e) => e.itemId == 'folder:fld1',
      );
      expect(folderEntry.isFolder, isTrue);
      final other = data.groups.singleWhere(
        (g) => g.id == panMediaWallOtherGroupId,
      );
      expect(other.entries.single.itemKey, 'pan115|partial');
    });
  });

  group('继续观看组装 buildPanContinueWatching', () {
    Map<String, dynamic> hist({
      required String id,
      double position = 600,
      double duration = 3600,
      int time = 100,
      String title = '历史标题',
      String cover = 'https://x/h.jpg',
      Object? episode = 2,
    }) => {
      'id': id,
      'kind': 'video',
      'title': title,
      'cover': cover,
      'episode': episode,
      'position': position,
      'duration': duration,
      'time': time,
    };

    test('只收没看完的网盘条目，按历史时间倒序', () {
      final entries = buildPanContinueWatching(
        history: [
          // 现行真实形：播放历史落的就是 dramaId 本形。
          hist(id: 'pan115:f1', time: 100),
          hist(id: 'pan115:f2', time: 300),
          // 剩 3 秒：判看完，不进。
          hist(id: 'cloud:pan115:f3', position: 3597, time: 400),
          // 才看 2 秒：开头不算，不进。
          hist(id: 'cloud:pan115:f4', position: 2, time: 500),
          // 总长未知：不进。
          hist(id: 'cloud:pan115:f5', duration: 0, time: 600),
          // 非网盘条目：不进。
          hist(id: 'site-a:xyz', time: 700),
          // 范围外网盘：不进。
          hist(id: 'cloud:quark:q1', time: 800),
        ],
        providerScope: {'pan115'},
      );
      expect(entries.map((e) => e.itemId).toList(), ['pan115:f2', 'pan115:f1']);
      expect(entries.first.episodeIndex, 2);
      expect(entries.first.progress, closeTo(600 / 3600, 1e-9));
      expect(entries.first.itemKey, 'pan115|pan115:f2');
    });

    test('历史标题/封面缺时从刮削成果借', () {
      final entries = buildPanContinueWatching(
        history: [hist(id: 'pan115:f1', title: '', cover: '')],
        providerScope: {'pan115'},
        scrapedByItemKey: {
          'pan115|pan115:f1': PanMediaWallEntry(
            itemKey: 'pan115|pan115:f1',
            providerId: 'pan115',
            itemId: 'pan115:f1',
            identityKey: 'code:SSIS-001',
            categoryId: 'coded',
            title: '刮到的标题',
            cover: 'https://x/scraped.jpg',
            backdrop: '',
            rating: '',
            year: '',
            atMs: 1,
            scraped: true,
            isFolder: false,
          ),
        },
      );
      expect(entries.single.title, '刮到的标题');
      expect(entries.single.cover, 'https://x/scraped.jpg');
    });

    test('旧形 cloud: 前缀历史归一到 dramaId 形', () {
      final entries = buildPanContinueWatching(
        history: [hist(id: 'cloud:pan115:f9')],
        providerScope: {'pan115'},
      );
      expect(entries.single.itemId, 'pan115:f9');
      expect(entries.single.itemKey, 'pan115|pan115:f9');
    });
  });

  group('墙视图 PanMediaWallView', () {
    PanMediaWallEntry entry({
      required String itemKey,
      required String title,
      String rating = '',
      String cover = '',
      String backdrop = '',
      String categoryId = 'movie',
      List<String> tags = const [],
      int durationMinutes = 0,
      String releaseDate = '',
    }) => PanMediaWallEntry(
      itemKey: itemKey,
      providerId: 'pan115',
      itemId: itemKey.split('|').last,
      identityKey: '',
      categoryId: categoryId,
      title: title,
      cover: cover,
      backdrop: backdrop,
      rating: rating,
      year: '2024',
      atMs: 100,
      scraped: true,
      isFolder: false,
      meta: meta(
        title: title,
        rating: rating,
        tags: tags,
        durationMinutes: durationMinutes,
        releaseDate: releaseDate,
      ),
    );

    Widget scene(PanMediaWallData data, {PanMediaWallTap? onTap}) {
      return MaterialApp(
        home: Scaffold(
          body: PanMediaWallView(
            data: data,
            onTapEntry: onTap ?? (_) {},
            onLongPressEntry: (_) {},
          ),
        ),
      );
    }

    testWidgets('hero 有真评分才显角标，无评分不显', (tester) async {
      final withRating = entry(
        itemKey: 'pan115|h1',
        title: '高分片',
        rating: '8.0',
        backdrop: 'https://x/b.jpg',
      );
      await tester.pumpWidget(
        scene(
          PanMediaWallData(
            hero: [withRating],
            recent: const [],
            groups: const [],
            unidentified: const [],
            ads: const [],
            scrapedCount: 1,
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('pan-media-hero-rating')),
        findsOneWidget,
      );
      expect(find.text('★ 8.0'), findsOneWidget);
      expect(find.text('高分片'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());

      final noRating = entry(
        itemKey: 'pan115|h2',
        title: '无分片',
        backdrop: 'https://x/b2.jpg',
      );
      await tester.pumpWidget(
        scene(
          PanMediaWallData(
            hero: [noRating],
            recent: const [],
            groups: const [],
            unidentified: const [],
            ads: const [],
            scrapedCount: 1,
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('pan-media-hero-rating')), findsNothing);
      expect(find.text('无分片'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('hero 缺横图时竖封面模糊垫底＋前景海报，有横图不降级', (tester) async {
      final posterOnly = entry(
        itemKey: 'pan115|hp',
        title: '只有竖封面',
        cover: 'https://x/poster.jpg',
      );
      await tester.pumpWidget(
        scene(
          PanMediaWallData(
            hero: [posterOnly],
            recent: const [],
            groups: const [],
            unidentified: const [],
            ads: const [],
            scrapedCount: 1,
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('pan-media-hero-poster')),
        findsOneWidget,
      );
      expect(find.text('只有竖封面'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());

      final withBackdrop = entry(
        itemKey: 'pan115|hb',
        title: '有横图',
        cover: 'https://x/poster2.jpg',
        backdrop: 'https://x/back.jpg',
      );
      await tester.pumpWidget(
        scene(
          PanMediaWallData(
            hero: [withBackdrop],
            recent: const [],
            groups: const [],
            unidentified: const [],
            ads: const [],
            scrapedCount: 1,
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('pan-media-hero-poster')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('继续观看段渲染与点击回调', (tester) async {
      final continued = <PanContinueWatchingEntry>[];
      const cw = PanContinueWatchingEntry(
        itemKey: 'pan115|cloud:pan115:f1',
        providerId: 'pan115',
        itemId: 'cloud:pan115:f1',
        title: '看到一半的剧',
        cover: '',
        episodeIndex: 2,
        positionSec: 600,
        durationSec: 3600,
        timeMs: 100,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PanMediaWallView(
              data: const PanMediaWallData(
                hero: [],
                continueWatching: [cw],
                recent: [],
                groups: [],
                unidentified: [],
                ads: [],
                scrapedCount: 0,
              ),
              onTapEntry: (_) {},
              onLongPressEntry: (_) {},
              onTapContinue: continued.add,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('继续观看'), findsOneWidget);
      expect(find.text('看到一半的剧'), findsOneWidget);
      expect(find.text('第 3 集 · 看到 10:00 / 1:00:00'), findsOneWidget);
      await tester.tap(
        find.byKey(
          const ValueKey('pan-media-continue-wrap-pan115|cloud:pan115:f1'),
        ),
      );
      expect(continued.single.itemId, 'cloud:pan115:f1');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('分组卡片渲染与点击回调、未识别兜底卡显番号', (tester) async {
      final tapped = <PanMediaWallEntry>[];
      final coded = entry(
        itemKey: 'pan115|c1',
        title: '有码作品',
        cover: 'https://x/c.jpg',
        categoryId: 'coded',
      );
      const negative = PanMediaWallEntry(
        itemKey: 'pan115|n1',
        providerId: 'pan115',
        itemId: 'n1',
        identityKey: 'code:CWPBD-079',
        categoryId: 'unidentified',
        title: 'CWPBD-079',
        cover: '',
        backdrop: '',
        rating: '',
        year: '',
        atMs: 50,
        scraped: false,
        isFolder: false,
      );
      await tester.pumpWidget(
        scene(
          PanMediaWallData(
            hero: const [],
            recent: const [],
            groups: [
              PanMediaWallGroup(id: 'coded', label: '有码', entries: [coded]),
            ],
            unidentified: const [negative],
            ads: const [],
            scrapedCount: 1,
          ),
          onTap: tapped.add,
        ),
      );
      await tester.pump();
      // 分类页签版式：推荐页签双列网格先出有码作品，
      // 未识别在自己的页签里，点页签切换。
      expect(find.byKey(const ValueKey('pan-media-wall-tabs')), findsOneWidget);
      expect(find.text('有码作品'), findsWidgets);
      expect(find.text('CWPBD-079'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('pan-media-wall-tab-unidentified')),
      );
      await tester.pump();
      expect(find.text('CWPBD-079'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('pan-media-wall-tab-recommend')),
      );
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(const ValueKey('pan-media-wall-wrap-pan115|c1')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('pan-media-wall-wrap-pan115|c1')),
      );
      expect(tapped.single.itemKey, 'pan115|c1');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('分类页签版式：页签横排/双列网格/切换分类', (tester) async {
      final tapped = <PanMediaWallEntry>[];
      PanMediaWallEntry e(String k, String t, String c) =>
          entry(itemKey: k, title: t, cover: 'https://x/$k.jpg', categoryId: c);
      await tester.pumpWidget(
        scene(
          PanMediaWallData(
            hero: const [],
            recent: [e('pan115|r1', '最近的片', 'movie')],
            groups: [
              PanMediaWallGroup(
                id: 'movie',
                label: '电影',
                entries: [
                  e('pan115|m1', '电影一', 'movie'),
                  e('pan115|m2', '电影二', 'movie'),
                ],
              ),
              PanMediaWallGroup(
                id: 'tv',
                label: '电视剧',
                entries: [e('pan115|t1', '剧一', 'tv')],
              ),
            ],
            unidentified: [e('pan115|u1', '没刮到的', 'unidentified')],
            ads: [e('pan115|a1', '广告条目', 'unidentified')],
            scrapedCount: 5,
          ),
          onTap: tapped.add,
        ),
      );
      await tester.pump();
      // 页签：推荐/最近入库/电影/电视剧/未识别，默认推荐双列网格。
      expect(
        find.byKey(const ValueKey('pan-media-wall-tab-recommend')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pan-media-wall-tab-recent')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pan-media-wall-tab-group:movie')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pan-media-wall-grid-推荐')),
        findsOneWidget,
      );
      expect(find.text('最近的片'), findsWidgets);
      // 切电影页签：分类标题＋双列网格只显电影。
      await tester.tap(
        find.byKey(const ValueKey('pan-media-wall-tab-group:movie')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('pan-media-wall-grid-电影')),
        findsOneWidget,
      );
      expect(find.text('电影二'), findsOneWidget);
      expect(find.text('剧一'), findsNothing);
      await tester.ensureVisible(
        find.byKey(const ValueKey('pan-media-wall-wrap-pan115|m2')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('pan-media-wall-wrap-pan115|m2')),
      );
      expect(tapped.single.itemKey, 'pan115|m2');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('分类页签纯函数：中文字幕/新作上市只认真实数据', () {
      final sub = entry(
        itemKey: 'pan115|s1',
        title: '字幕作品',
        categoryId: 'coded',
        tags: const ['中文字幕'],
        releaseDate: '2026-12-01',
      );
      final plain = entry(
        itemKey: 'pan115|p1',
        title: '普通作品',
        categoryId: 'coded',
      );
      final tabs = panMediaWallTabs(
        PanMediaWallData(
          hero: const [],
          recent: [plain, sub],
          groups: [
            PanMediaWallGroup(id: 'coded', label: '有码', entries: [sub, plain]),
          ],
          unidentified: const [],
          ads: const [],
          scrapedCount: 2,
        ),
      );
      expect(
        tabs.map((t) => t.label),
        containsAll(['推荐', '中文字幕', '最近入库', '新作上市', '有码']),
      );
      expect(
        tabs
            .singleWhere((t) => t.id == 'chinese_subtitle')
            .entries
            .single
            .itemKey,
        'pan115|s1',
      );
      expect(
        tabs.singleWhere((t) => t.id == 'new_release').entries.single.itemKey,
        'pan115|s1',
      );
    });

    testWidgets('站源弹窗类型筛选：全部/PY/网盘带数量打勾', (tester) async {
      String? picked;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  picked = await showSitePickerDialog(
                    context,
                    sectionName: '多媒体',
                    currentId: 'drive:',
                    groups: const [
                      SourcePickerGroup(
                        title: '网盘刮削',
                        entries: [
                          SourcePickerEntry(
                            id: 'drive:',
                            name: '全部网盘',
                            deletable: false,
                            typeLabel: '网盘',
                          ),
                        ],
                      ),
                      SourcePickerGroup(
                        title: '站源',
                        entries: [
                          SourcePickerEntry(
                            id: 'site:py1',
                            name: 'PY站一',
                            deletable: false,
                            typeLabel: 'PY',
                          ),
                          SourcePickerEntry(
                            id: 'site:html1',
                            name: 'HTML站一',
                            deletable: false,
                            typeLabel: 'HTML',
                          ),
                        ],
                      ),
                    ],
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('site-picker-type-all')),
        findsOneWidget,
      );
      expect(find.text('全部 3'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('site-picker-type-PY')));
      await tester.pumpAndSettle();
      expect(find.text('PY站一'), findsOneWidget);
      expect(find.text('HTML站一'), findsNothing);
      await tester.tap(find.text('PY站一'));
      await tester.pumpAndSettle();
      expect(picked, 'site:py1');
    });
  });

  group('多媒体页视图切换', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    testWidgets('网盘首页无页眉杂项，无文件夹切换入口', (tester) async {
      final gateway = _FakeGateway({
        'cloud:pan115||': CatalogPage([
          Drama(
            id: 'cloud:pan115:folder:fld1',
            source: 'cloud:pan115',
            title: '电影收藏',
            kind: 'folder',
            folderId: 'fld1',
          ),
          Drama(
            id: 'cloud:pan115:f1',
            source: 'cloud:pan115',
            title: '某部电影.mkv',
          ),
        ]),
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CloudMultimediaBody(
              driveEntries: () => [
                SourceEntry(
                  id: 'cloud:pan115',
                  name: '115网盘',
                  kind: SourceKind.cloudDrive,
                  extra: const {'contentType': 'video'},
                ),
              ],
              clientFactory: (id) =>
                  CloudDriveContentClient(providerId: id, gateway: gateway),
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
      await settle(tester);
      expect(
        find.byKey(const ValueKey('pan-multimedia-view-folder')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('pan-multimedia-view-wall')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('pan-multimedia-search')), findsNothing);
      expect(
        find
                .byKey(const ValueKey('pan-media-wall-empty'))
                .evaluate()
                .isNotEmpty ||
            find.byKey(const ValueKey('pan-media-wall')).evaluate().isNotEmpty,
        isTrue,
      );
    });
  });

  group('刮削中节流重组判定', () {
    final t0 = DateTime(2027, 1, 1, 18, 0, 0);
    test('多刮满 10 条立刻重组', () {
      expect(
        panWallRefreshDue(
          scrapeDone: 11,
          lastWallScrapeDone: 1,
          lastWallAt: t0,
          now: t0.add(const Duration(seconds: 1)),
        ),
        isTrue,
      );
    });
    test('有新成果且隔满 10 秒重组，没满不重组', () {
      expect(
        panWallRefreshDue(
          scrapeDone: 3,
          lastWallScrapeDone: 1,
          lastWallAt: t0,
          now: t0.add(const Duration(seconds: 10)),
        ),
        isTrue,
      );
      expect(
        panWallRefreshDue(
          scrapeDone: 3,
          lastWallScrapeDone: 1,
          lastWallAt: t0,
          now: t0.add(const Duration(seconds: 9)),
        ),
        isFalse,
      );
    });
    test('没有新成果不重组', () {
      expect(
        panWallRefreshDue(
          scrapeDone: 5,
          lastWallScrapeDone: 5,
          lastWallAt: t0,
          now: t0.add(const Duration(minutes: 5)),
        ),
        isFalse,
      );
    });
  });
}
