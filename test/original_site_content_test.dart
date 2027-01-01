import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/homepage_page.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/original_site_content.dart';

MediaItem feedItem(String id, String title) => MediaItem(
  id: id,
  title: title,
  cover: '',
  author: '',
  badge: '',
  ep: '',
  kind: 'video',
);

void main() {
  test('番茄短剧分类：全部推荐看剧漫剧齐全', () async {
    final client = OriginalContentClient();
    final categories = await client.categories();
    expect(categories.map((c) => c.id), ['all', 'recommend', 'watch', 'manju']);
    expect(categories.map((c) => c.name), ['全部', '推荐', '看剧', '漫剧']);
  });

  test('番茄短剧分类：各分类走自己的流且游标互不串', () async {
    final calls = <String>[];
    final client = OriginalContentClient(
      homepageLoader:
          ({
            int tabType = 8,
            int tabIndex = 2,
            int offset = 0,
            String? sessionId,
          }) async {
            calls.add('$tabType/$tabIndex/$offset/${sessionId ?? ''}');
            return HomepagePage(
              items: [feedItem('s$tabType-$offset', '剧')],
              nextOffset: offset + 10,
              sessionId: 'sess$tabType',
            );
          },
    );
    await client.catalog('recommend', 1);
    await client.catalog('manju', 1);
    await client.catalog('recommend', 2);
    await client.catalog('watch', 1);
    expect(calls, ['16/7/0/', '24/4/0/', '16/7/10/sess16', '8/2/0/']);
  });

  test('番茄短剧翻页：上游不回游标也续页，整页重复才到底', () async {
    final offsets = <int>[];
    final client = OriginalContentClient(
      homepageLoader:
          ({
            int tabType = 8,
            int tabIndex = 2,
            int offset = 0,
            String? sessionId,
          }) async {
            offsets.add(offset);
            if (offset == 0) {
              return HomepagePage(
                items: [feedItem('s1', '剧一'), feedItem('s2', '剧二')],
                nextOffset: null,
                sessionId: null,
              );
            }
            if (offset == 2) {
              return HomepagePage(
                items: [feedItem('s3', '剧三')],
                nextOffset: null,
                sessionId: null,
              );
            }
            return HomepagePage(
              items: [feedItem('s3', '剧三')],
              nextOffset: null,
              sessionId: null,
            );
          },
    );
    final first = await client.catalog('all', 1);
    expect(first.hasMore, isTrue);
    final second = await client.catalog('all', 2);
    expect(second.items.map((e) => e.id), ['s3']);
    expect(second.hasMore, isTrue);
    final third = await client.catalog('all', 3);
    expect(third.hasMore, isFalse);
    expect(offsets, [0, 2, 3]);
  });

  test('番茄短剧目录：按游标顺序翻页，到流尾回空页不再请求', () async {
    final calls = <String>[];
    final client = OriginalContentClient(
      homepageLoader:
          ({
            int tabType = 8,
            int tabIndex = 2,
            int offset = 0,
            String? sessionId,
          }) async {
            calls.add('$offset/${sessionId ?? ''}');
            if (offset == 0) {
              return HomepagePage(
                items: [feedItem('s1', '剧一'), feedItem('s2', '剧二')],
                nextOffset: 20,
                sessionId: 's1',
              );
            }
            return const HomepagePage(
              items: [],
              nextOffset: null,
              sessionId: null,
            );
          },
    );
    final first = await client.catalog('all', 1);
    expect(first.items.map((item) => item.id), ['s1', 's2']);
    expect(first.hasMore, isTrue);
    final second = await client.catalog('all', 2);
    expect(second.items, isEmpty);
    expect(second.hasMore, isFalse);
    final third = await client.catalog('all', 3);
    expect(third.items, isEmpty);
    expect(calls, ['0/', '20/s1']);
  });

  test('番茄短剧翻页：跳页顺序走游标补齐不抛错', () async {
    final offsets = <int>[];
    final client = OriginalContentClient(
      homepageLoader:
          ({
            int tabType = 8,
            int tabIndex = 2,
            int offset = 0,
            String? sessionId,
          }) async {
            offsets.add(offset);
            return HomepagePage(
              items: [feedItem('s$offset', '剧$offset')],
              nextOffset: offset + 20,
              sessionId: 'sess',
            );
          },
    );
    await client.catalog('all', 1);
    final third = await client.catalog('all', 3);
    expect(third.items.map((e) => e.id), ['s40']);
    expect(offsets, [0, 0, 20, 40]);
  });

  test('番茄短剧翻页：缓存首屏新客户端直接要第2页能翻', () async {
    // 网格 24 小时缓存命中时首屏不出网络、只备新客户端，
    // 点加载更多直接 catalog(all, 2)：旧口径游标在第 0 页
    // 跳页抛 StateError，网格记加载更多失败后重试永远失败，
    // 用户实报全部分类不能翻页。
    final offsets = <int>[];
    final client = OriginalContentClient(
      homepageLoader:
          ({
            int tabType = 8,
            int tabIndex = 2,
            int offset = 0,
            String? sessionId,
          }) async {
            offsets.add(offset);
            return HomepagePage(
              items: [feedItem('s$offset', '剧$offset')],
              nextOffset: offset + 20,
              sessionId: 'sess',
            );
          },
    );
    final second = await client.catalog('all', 2);
    expect(second.items.map((e) => e.id), ['s20']);
    expect(second.hasMore, isTrue);
    final third = await client.catalog('all', 3);
    expect(third.items.map((e) => e.id), ['s40']);
    expect(offsets, [0, 20, 40]);
  });

  test('番茄短剧翻页：同页并发重复要只取一次', () async {
    final offsets = <int>[];
    final client = OriginalContentClient(
      homepageLoader:
          ({
            int tabType = 8,
            int tabIndex = 2,
            int offset = 0,
            String? sessionId,
          }) async {
            offsets.add(offset);
            return HomepagePage(
              items: [feedItem('s$offset', '剧$offset')],
              nextOffset: offset + 20,
              sessionId: 'sess',
            );
          },
    );
    await client.catalog('all', 1);
    // 预取与点加载更多并发要同一页：串行后第二路回已取页。
    final both = await Future.wait([
      client.catalog('all', 2),
      client.catalog('all', 2),
    ]);
    expect(both[0].items.map((e) => e.id), ['s20']);
    expect(both[1].items.map((e) => e.id), ['s20']);
    expect(offsets, [0, 20]);
  });

  test('番茄短剧详情：目录成选集，书详情宽松取标题封面简介', () async {
    final client = OriginalContentClient(
      directoryLoader: (_) async => [
        [
          Chapter(itemId: 'c1', title: '第1集', volumeName: ''),
          Chapter(itemId: 'c2', title: '第2集', volumeName: ''),
        ],
      ],
      detailLoader: (_) async => {
        'data': {'book_name': '剧名', 'cover': 'cover.jpg', 'abstract': '简介'},
      },
    );
    final detail = await client.detail('s1');
    expect(detail.title, '剧名');
    expect(detail.cover, 'cover.jpg');
    expect(detail.synopsis, '简介');
    expect(detail.episodes.map((e) => e.videoId), ['\u0001c1', '\u0001c2']);
    expect(detail.episodes.map((e) => e.title), ['第1集', '第2集']);
  });

  test('番茄短剧详情：书详情拿不到也不影响目录与选集', () async {
    final client = OriginalContentClient(
      directoryLoader: (_) async => [
        [Chapter(itemId: 'c1', title: '第1集', volumeName: '')],
      ],
      detailLoader: (_) async => throw StateError('详情挂了'),
    );
    final detail = await client.detail('s1');
    expect(detail.title, isEmpty);
    expect(detail.episodes.length, 1);
  });

  test('番茄短剧取流：章节 itemId 走 content，地址与清晰度原样回', () async {
    final client = OriginalContentClient(
      contentLoader: (_) async => {
        'data': {
          'video_url': 'https://cdn.example.com/v.m3u8',
          'key_hex': 'aabbcc',
          'variants': [
            {
              'name': '高清',
              'url': 'https://cdn.example.com/v_hd.m3u8',
              'key_hex': 'ddeeff',
              'height': 720,
            },
          ],
        },
      },
    );
    final source = await client.playSource(
      const DramaSiteEpisode(videoId: '\u0001c1', title: '第1集'),
    );
    expect(source.url, 'https://cdn.example.com/v.m3u8');
    expect(source.keyHex, 'aabbcc');
    expect(source.variants.single.name, '高清');
    expect(source.variants.single.url, 'https://cdn.example.com/v_hd.m3u8');
    expect(source.variants.single.height, 720);
    expect(
      () => client.playSource(
        const DramaSiteEpisode(videoId: 'c1', title: '第1集'),
      ),
      throwsStateError,
    );
  });
}
