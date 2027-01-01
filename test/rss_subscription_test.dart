import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/rss_subscription.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('内置预置 46 站条目齐全且无硬线分类', () {
    final subs = rssPresetSubscriptions();
    expect(subs.length, 46);
    expect(subs.fold<int>(0, (sum, s) => sum + s.items.length), 1991);
    final names = subs.map((s) => s.name).join(' ');
    expect(names.contains('偷拍'), isFalse);
    expect(names.contains('乱伦'), isFalse);
    expect(names.contains('萝莉'), isFalse);
    expect(subs.every((s) => s.items.isNotEmpty), isTrue);
  });

  test('RSS 解析 enclosure/封面/正文直链', () {
    final sub = parseRssFeed('''
<?xml version="1.0"?><rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
<channel><title>测试站</title><link>https://example.com/</link>
<item><title>第一集</title><link>https://example.com/1</link>
<description>时长 10:00 &lt;img src="https://example.com/c.jpg" /&gt;</description>
<enclosure url="https://example.com/a.mp3" type="audio/mpeg"/>
<media:thumbnail url="https://example.com/t.jpg"/></item>
<item><title>第二集</title><link>https://example.com/2</link>
<description>看 https://example.com/v.m3u8?x=1</description></item>
</channel></rss>''', url: 'https://example.com/feed');
    expect(sub.name, '测试站');
    expect(sub.items.length, 2);
    expect(sub.items.first.mediaUrl, 'https://example.com/a.mp3');
    expect(sub.items.first.cover, 'https://example.com/t.jpg');
    expect(sub.items.first.remark, '10:00');
    expect(sub.items.last.mediaUrl, 'https://example.com/v.m3u8?x=1');
  });

  test('条目页 data-video_id 走播放接口取 m3u8', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/watch/abc/') {
        return http.Response(
          '<div class="dplayer" data-video_id="18409"></div>',
          200,
        );
      }
      if (request.url.path == '/videos/18409/playback') {
        return http.Response(
          jsonEncode({
            'code': 200,
            'data': {
              'streams': {'main': 'https://cdn.example.com/x.m3u8?a=1'},
            },
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });
    final resolved = await resolveRssItemPlay(
      const RssItem(title: 't', link: 'https://example.com/watch/abc/'),
      client: client,
    );
    expect(resolved.url, 'https://cdn.example.com/x.m3u8?a=1');
    expect(resolved.headers['Referer'], 'https://example.com/');
  });

  test('RSS 站客户端分类列表详情搜索', () async {
    final client = RssSiteContentClient(
      const RssSubscription(
        id: 'x',
        name: '测试站',
        items: [
          RssItem(title: '抗战第一集', link: 'https://e/1', cover: 'c'),
          RssItem(title: '都市剧', link: 'https://e/2'),
        ],
      ),
    );
    expect((await client.categories()).single.name, '全部');
    final page = await client.catalog('all', 1);
    expect(page.items.length, 2);
    expect(page.hasMore, isFalse);
    final detail = await client.detail('https://e/1');
    expect(detail.episodes.single.videoId, 'https://e/1');
    expect((await client.search('抗战')).single.title, '抗战第一集');
  });
}
