import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/site_id_utils.dart';
import 'package:fqapp/widgets/home/home_film_zone.dart';

import 'embedded_test_entries.dart';

/// 推荐页全局「影视」区：门禁已删（空壳版去游戏，2026-12-10），站表
/// 全部可见；视频站与阅读站按登记表顺序拼在一起（纯函数
/// [visibleFilmZoneSites] 不分池，widget 层只取其中视频站平铺推荐，
/// 阅读站走各自的分站区）。
///
/// 影视区不含短剧：短剧站已在统一表里摘掉。视频行 377 行；阅读 38 站。
/// 行数与 video_page_tier_test 的统一表一致（382 行）——该文件已随
/// 门禁删除；2026-11-27 站点库批：测试条目改按随包名单搭（真实分区
/// 口径），行数 382→377（差额见 embedded_test_entries.dart 文件头注）。
void main() {
  /// 内嵌站测试条目（种子 + jar），与生产登记一致。
  final entries = embeddedTestEntries();

  /// 非成人阅读站 id。
  final nonAdultReading = coreReadingSiteIds
      .where((id) => !coreAdultReadingSiteIds.contains(id))
      .toList();

  /// 全部成人阅读站（登记表里的成人站全集，不再分档）。
  const allAdultReading = <String>[
    '1000novel',
    '69story',
    'buliang',
    'canovel',
    'cheniyo',
    'cjg',
    'h528',
    'hwg4',
    'jywx2',
    'lbwen',
    'ssxxs',
    'yinse',
    '55comics',
    'csmanhua',
    'ho5ho',
    'modu18',
    'hsvoice31',
    'hysxs',
    'asmrmoon',
    'asmrhoney',
  ];

  test('无门禁：全部站都可见（分档表站 + 不分档站 + 阅读站全量）', () {
    final sites = visibleFilmZoneSites(entries);
    final video = [
      for (final s in sites)
        if (s.kind == 'video') s,
    ];
    // 376（内置版 12.82，2026-12-11 校准）：空壳批在空壳树上校准为
    // 377，用的是当时空壳工作树里临时放的 roster.json（事后已不在
    // 树上，空壳报告亦记 roster.json 缺失）；内置版 12.82 的
    // roster.json（638 站、video 471 行）实测出 376。已逐项核对：
    // visibleFilmZoneSites / visibleVideoZoneSites /
    // unifiedVideoZoneSites / 各路 helper / drama_sites 登记表与
    // 空壳批 48912f3 完全一致，主线 12.80→12.82 的 roster 也完全
    // 一致——差 1 是校准用 roster 不同，不是本批漏站。
    expect(video.length, 376);
    expect(video.any((s) => s.id == 'seed_missav'), isTrue);
    expect(video.any((s) => s.id == 'jar:zakatv:ZakaJavrate'), isTrue);
    // 视频侧露出的分档站全部都在成人登记表里（只做分类，不再分档）。
    for (final s in video) {
      final inTable = adultVideoSiteOrder.any(
        (id) => adultSiteIdForUnifiedId(s.id) == id,
      );
      expect(inTable || !isAdultVideoSiteId(s.id), isTrue, reason: s.id);
    }
    final reading = [
      for (final s in sites)
        if (s.kind != 'video') s,
    ];
    expect(reading.map((s) => s.id).toSet(), {
      ...nonAdultReading,
      ...allAdultReading,
    });
    expect(sites.any((s) => s.id == '1000novel'), isTrue);
    expect(sites.any((s) => s.id == 'hsvoice31'), isTrue);
    // 总数 376 + 阅读站（与上方视频数同源，见 377→376 校准说明）。
    expect(sites.length, 376 + coreReadingSiteIds.length);
    final kinds = <String, int>{};
    for (final s in sites) {
      kinds[s.kind] = (kinds[s.kind] ?? 0) + 1;
    }
    final readingKinds = <String, int>{};
    for (final kind in coreReadingKinds.values) {
      readingKinds[kind] = (readingKinds[kind] ?? 0) + 1;
    }
    expect(kinds['video'], 376); // 同上，377→376 校准说明见本测试上方。
    expect(kinds['novel'], readingKinds['novel']);
    expect(kinds['comic'], readingKinds['comic']);
    expect(kinds['audio'], readingKinds['audio']);
    final ids = sites.map((s) => s.id).toList();
    expect(ids.toSet().length, ids.length);
    expect(ids.contains('seed_missav'), isTrue);
    expect(ids.contains('jar:zakatv:ZakaJavrate'), isTrue);
  });

  group('影视区 widget', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    /// 表面 360 宽时网格区宽 328（360 - 两侧各 16 边距），与传入
    /// HomeFilmZone 的 gridWidth 一致；不一致时卡片按窄算、按宽排，
    /// 会报 RenderFlex 溢出。
    Future<void> setPhoneSurface(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    }

    testWidgets('打开即自动取首窗推荐平铺，阅读站不进池', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'video1', name: '测试视频站', kind: 'video'),
        (id: 'novel1', name: '测试小说站', kind: 'novel'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  clientForSite: (id) => _FakeFilmClient(
                    title: id == 'video1' ? '视频站作品' : '小说站作品',
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 区头内限定：卡片 kind 标签也是「点播」，不限定会命中两处。
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('film-zone-header')),
          matching: find.text('点播'),
        ),
        findsOneWidget,
      );
      // 打开就自动取数挂网格，不用点站；池子只留视频站，小说站不进。
      expect(find.text('视频站作品'), findsOneWidget);
      expect(find.text('小说站作品'), findsNothing);
      // 池子只有 1 站，不到 3 站窗口，没有「换一批」。
      expect(find.byKey(const ValueKey('film-zone-next-batch')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('首页推荐必须视频：目录卡不进影视区推荐', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'video1', name: '测试视频站', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  clientForSite: (id) => _FakeFilmClient(
                    title: '',
                    items: const [
                      DramaSiteItem(
                        id: 'f1',
                        title: '女优目录卡',
                        cover: '',
                        kind: 'folder',
                        folderId: 'f1',
                      ),
                      DramaSiteItem(id: 'v1', title: '真视频作品', cover: ''),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('真视频作品'), findsOneWidget);
      expect(find.text('女优目录卡'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('池子超过 3 站时「换一批」换下 3 个站', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        for (var i = 1; i <= 6; i++)
          (id: 'video$i', name: '测试视频站$i', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  // 每站 3 张：首窗 3 站凑够一屏 9 张，不续取。
                  clientForSite: (id) => _FakeFilmClient(
                    title: '',
                    items: [
                      for (var i = 1; i <= 3; i++)
                        DramaSiteItem(
                          id: '$id-$i',
                          title: '作品${id.substring('video'.length)}-$i',
                          cover: '',
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('作品1-1'), findsOneWidget);
      expect(find.text('作品3-3'), findsOneWidget);
      expect(find.text('作品4-1'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('film-zone-next-batch')));
      await tester.pumpAndSettle();
      // 窗口滑到第 4 站起：作品4 出现，作品3 换出。
      expect(find.text('作品4-1'), findsOneWidget);
      expect(find.text('作品3-1'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('首窗只回占位垃圾卡时续取后续站补推荐', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        for (var i = 1; i <= 4; i++)
          (id: 'video$i', name: '测试视频站$i', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  clientForSite: (id) => switch (id) {
                    // 首窗三站：占位垃圾卡 / 回空 / 抛错，一个真作品都没有。
                    'video1' => _FakeFilmClient(
                      title: '',
                      items: const [
                        DramaSiteItem(
                          id: 'junk',
                          title: '分类暂时打不开，请稍后重试',
                          cover: '',
                        ),
                      ],
                    ),
                    'video2' => _FakeFilmClient(
                      title: '空站作品',
                      emptyCatalog: true,
                    ),
                    'video3' => _FakeFilmClient(
                      title: '失败站作品',
                      throwCatalog: true,
                    ),
                    _ => _FakeFilmClient(title: '补齐的推荐作品'),
                  },
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 垃圾卡不摆，自动续取第 4 站补上真推荐。
      expect(find.text('分类暂时打不开，请稍后重试'), findsNothing);
      expect(find.text('补齐的推荐作品'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('回空的站不记失败：有内容的站出卡，不显示“取不到”', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'video1', name: '测试视频站1', kind: 'video'),
        (id: 'video2', name: '测试视频站2', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  clientForSite: (id) => id == 'video2'
                      ? _FakeFilmClient(title: '空站作品', emptyCatalog: true)
                      : _FakeFilmClient(title: '视频站作品'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('视频站作品'), findsOneWidget);
      // 回空的站不算失败：不显示「N 个站取不到」。
      expect(find.textContaining('取不到'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('全失败时显示取不到、可重试', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'video1', name: '测试视频站', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  clientForSite: (id) =>
                      _FakeFilmClient(title: '视频站作品', throwCatalog: true),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('推荐点播暂时取不到，稍后再试一次。'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    // 2026-12-27 用户截图首页点播区推荐「正在刷新内容」卡住：
    // 慢站/挂站不许挡住已取到的推荐，整轮到点必须停转圈。
    testWidgets('慢站挂住不挡快站推荐先上屏', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'slow', name: '挂住的站', kind: 'video'),
        (id: 'fast', name: '快站', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  stationTimeout: const Duration(milliseconds: 300),
                  overallTimeout: const Duration(milliseconds: 600),
                  clientForSite: (id) => id == 'slow'
                      ? _FakeFilmClient(title: '慢站作品', hangCatalog: true)
                      : _FakeFilmClient(title: '快站作品'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      // 慢站还没回来（也没超时），快站作品已经上屏、不再转圈。
      expect(find.text('快站作品'), findsOneWidget);
      expect(find.text('正在刷新内容'), findsNothing);
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('快站作品'), findsOneWidget);
      expect(find.textContaining('1 个站取不到'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('全站挂住整轮到点停转圈摆重试', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'slow1', name: '挂站1', kind: 'video'),
        (id: 'slow2', name: '挂站2', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  stationTimeout: const Duration(milliseconds: 300),
                  overallTimeout: const Duration(milliseconds: 600),
                  clientForSite: (id) =>
                      _FakeFilmClient(title: '挂站作品', hangCatalog: true),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('正在刷新内容'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(find.text('正在刷新内容'), findsNothing);
      expect(find.text('推荐点播暂时取不到，稍后再试一次。'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('换一批新站全挂保留旧推荐不打回转圈', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        for (var i = 1; i <= 6; i++)
          (id: 'video$i', name: '测试视频站$i', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  stationTimeout: const Duration(milliseconds: 300),
                  overallTimeout: const Duration(milliseconds: 600),
                  clientForSite: (id) => int.parse(id.substring(5)) <= 3
                      ? _FakeFilmClient(
                          title: '',
                          items: [
                            for (var i = 1; i <= 3; i++)
                              DramaSiteItem(
                                id: '$id-$i',
                                title: '旧作品$id-$i',
                                cover: '',
                              ),
                          ],
                        )
                      : _FakeFilmClient(title: '新作品', hangCatalog: true),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('旧作品video1-1'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('film-zone-next-batch')));
      await tester.pump(const Duration(milliseconds: 100));
      // 新一批还没回来：旧推荐照常摆，不整区转圈。
      expect(find.text('旧作品video1-1'), findsOneWidget);
      expect(find.text('正在刷新内容'), findsNothing);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      // 新一批全挂：旧推荐保留，只记失败数。
      expect(find.text('旧作品video1-1'), findsOneWidget);
      expect(find.textContaining('个站取不到'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('全回空时显示暂无内容，不说取不到', (tester) async {
      await setPhoneSurface(tester);
      final sites = <({String id, String name, String kind})>[
        (id: 'video1', name: '测试视频站', kind: 'video'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                HomeFilmZone(
                  gridWidth: 328,
                  sites: sites,
                  clientForSite: (id) =>
                      _FakeFilmClient(title: '空站作品', emptyCatalog: true),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 核心正常回空：如实显示暂无内容，不说「取不到」。
      expect(find.text('推荐点播暂无内容。'), findsOneWidget);
      expect(find.text('推荐点播暂时取不到，稍后再试一次。'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

class _FakeFilmClient extends DramaSiteContentClient {
  _FakeFilmClient({
    required this.title,
    this.throwCatalog = false,
    this.emptyCatalog = false,
    this.hangCatalog = false,
    this.items,
  });

  final String title;

  /// 指定 catalog 条目（目录卡过滤测试用）；为空时按 [title] 出一条。
  final List<DramaSiteItem>? items;

  /// catalog 抛错：模拟超时/报错的站（记失败）。
  final bool throwCatalog;

  /// catalog 回空列表：模拟核心正常回空的站（不记失败）。
  final bool emptyCatalog;

  /// catalog 永不返回：模拟挂住的慢站（靠预算超时跳过）。
  final bool hangCatalog;

  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('all', '全部'),
  ];

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    if (hangCatalog) return Completer<DramaSiteCatalogPage>().future;
    if (throwCatalog) throw StateError('模拟取数失败');
    if (emptyCatalog) {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    return DramaSiteCatalogPage(
      items: items ?? [DramaSiteItem(id: 'v1', title: title, cover: '')],
      hasMore: false,
    );
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async =>
      const DramaSiteDetail(id: '', title: '', cover: '', episodes: []);

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      const DramaPlaySource(url: '');
}
