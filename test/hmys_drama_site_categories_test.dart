import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/homepage_page.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/drama_page.dart';
import 'package:fqapp/pages/home_page.dart';
import 'package:fqapp/pages/home_provider.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/widgets/home/home_moyi_carousel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('全屏流只有一个成人（删第一个），保留后面成人入口', () {
    final channels = hmysFullscreenChannels();
    expect([for (final c in channels) c.label], ['短剧', '成人', '最近', '收藏']);
    expect(channels.where((c) => c.label == '成人'), hasLength(1));
    expect(channels[0].source, DramaChannelSource.feed);
    expect(channels[1].source, DramaChannelSource.adult);
    expect(channels[0].playsInline, isTrue);
    expect(channels[1].playsInline, isFalse);
    // 门禁插入逻辑不得再补第二个成人。
    final gated = adultGatedChannels(channels, true);
    expect(gated.where((c) => c.label == '成人'), hasLength(1));
  });

  test('短剧页签频道条是当前站点分类', () {
    final channels = hmysSiteCategoryChannels(const [
      DramaSiteCategory('a', '精选短剧'),
      DramaSiteCategory('b', '热播漫剧'),
    ]);
    expect([for (final c in channels) c.label], ['精选短剧', '热播漫剧']);
    expect(channels.first.siteCategoryId, 'a');
    expect(channels.first.playsInline, isFalse);
  });

  testWidgets('实验版短剧页签顶部头像行+站点分类，不显全屏流分类', (tester) async {
    SharedPreferences.setMockInitialValues({});
    DramaSitePreferences.reset();
    final site = dramaSiteById(DramaSitePreferences.selectedId);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dramaProvider.overrideWith(
            () => HomeNotifier(
              initialTabIndex: dramaTabIndex,
              homepageLoader:
                  ({
                    int tabType = 2,
                    int offset = 0,
                    String? sessionId,
                  }) async => const HomepagePage(
                    items: <MediaItem>[],
                    nextOffset: null,
                    sessionId: null,
                  ),
              searchLoader: (query, {int page = 1}) async => const [],
            ),
          ),
        ],
        child: MaterialApp(
          home: DramaPage(hmysTestOverride: true, active: true),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 头像行整行：头像+品牌+搜索/刷新/宫格
    expect(find.byKey(const Key('home_brand_avatar')), findsOneWidget);
    expect(find.byKey(const Key('home_brand_search')), findsOneWidget);
    expect(find.byKey(const Key('home_brand_refresh')), findsOneWidget);
    expect(find.byKey(const Key('home_brand_category')), findsOneWidget);
    expect(find.text(site.name), findsWidgets);
    // 分类条是站点分类
    final stripTexts = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byKey(const Key('drama_channel_strip')),
            matching: find.byType(Text),
          ),
        )
        .map((t) => t.data)
        .toList();
    expect(stripTexts, [for (final c in site.categories) c.displayName]);
  });

  testWidgets('实验版首页顶部头像行整行删除', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          homeProvider.overrideWith(
            () => HomeNotifier(
              homepageLoader:
                  ({int tabType = 2, int offset = 0, String? sessionId}) async =>
                      const HomepagePage(
                        items: <MediaItem>[],
                        nextOffset: null,
                        sessionId: null,
                      ),
              searchLoader: (query, {int page = 1}) async => const [],
            ),
          ),
        ],
        child: MaterialApp(
          home: HomePage(hmysTestOverride: true, lockedZoneLabel: '推荐'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('home_brand_avatar')), findsNothing);
    expect(find.byKey(const Key('home_brand_search')), findsNothing);
    expect(find.byKey(const Key('home_brand_refresh')), findsNothing);
    expect(find.byKey(const Key('home_brand_category')), findsNothing);
  });

  testWidgets('实验版首页大轮播卡宽占视口86%', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final item = MediaItem(
      id: 'a',
      title: '作品',
      cover: '',
      author: '',
      badge: '',
      ep: '',
      kind: 'video',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MoyiHeroCarousel(items: [item], onOpen: _noop, large: true),
        ),
      ),
    );
    await tester.pump();
    final card = tester.getRect(find.byKey(const ValueKey('moyi-hero-a')));
    expect(card.width, greaterThan(400 * 0.8));
    expect(card.height, greaterThan(170));
  });
}

void _noop(MediaItem item) {}
