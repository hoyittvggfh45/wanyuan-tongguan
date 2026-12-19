import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/engine_audio_page.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/engine_site_content.dart';
import 'package:fqapp/services/legado_content.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/widgets/audio/audio_cover_card.dart';

// 2026-12-16 用户报「听书获取不到封面」：封面在取数层被别名键/
// 相对地址/协议相对丢弃，显示层裸取 proxy/http/防盗链图，详情
// 封面从不回填，封面头在卡转换与落盘时被丢。本文件锁这几处。
void main() {
  group('dramaCoverOf 统一提取', () {
    test('别名键全认：pic/thumb_url/poster/image/album_cover', () {
      for (final key in [
        'pic',
        'thumb_url',
        'poster',
        'image',
        'album_cover',
        'coverUrl',
      ]) {
        final pic = dramaCoverOf({key: 'https://img.example.com/a.jpg'});
        expect(pic.url, 'https://img.example.com/a.jpg', reason: key);
      }
    });

    test('协议相对补 https，相对地址按站点域名补全', () {
      expect(
        dramaCoverOf({'cover': '//img.example.com/a.jpg'}).url,
        'https://img.example.com/a.jpg',
      );
      expect(
        dramaCoverOf({
          'cover': '/covers/a.jpg',
        }, baseUrl: 'https://ting.example.com/book/1').url,
        'https://ting.example.com/covers/a.jpg',
      );
    });

    test('@Referer 后缀拆进头表，pic_headers/referer 字段合并', () {
      final pic = dramaCoverOf({
        'vod_pic':
            'https://img.example.com/a.jpg@Referer=https://site.example.com/',
        'pic_headers': {'User-Agent': 'UA'},
      });
      expect(pic.url, 'https://img.example.com/a.jpg');
      expect(pic.headers['Referer'], 'https://site.example.com/');
      expect(pic.headers['User-Agent'], 'UA');
      final bare = dramaCoverOf({
        'cover': 'https://img.example.com/b.jpg',
        'referer': 'https://site.example.com/',
      });
      expect(bare.headers['Referer'], 'https://site.example.com/');
    });

    test('proxy:// 原样保留，data: 不当封面', () {
      expect(
        dramaCoverOf({'cover': 'proxy://do=py&siteKey=x&u=y'}).url,
        'proxy://do=py&siteKey=x&u=y',
      );
      expect(dramaCoverOf({'cover': 'data:image/png;base64,xx'}).url, '');
      // 黄果死中继拆包：hgimg.ystv.top 522，旧地址拆回原址直连。
      expect(
        dramaCoverOf({
          'cover':
              'https://hgimg.ystv.top/?u=https%3A%2F%2Fimg.example.com%2Fa.jpg',
        }).url,
        'https://img.example.com/a.jpg',
      );
    });
  });

  group('py/TVBox 听书源封面', () {
    test('列表只给 pic 也出封面，详情后缀拆头', () {
      final items = parseTvboxItems({
        'list': [
          {
            'vod_id': '1',
            'vod_name': '有声书',
            'pic': 'https://img.example.com/a.jpg',
          },
        ],
      });
      expect(items.single.cover, 'https://img.example.com/a.jpg');

      final detail = parseTvboxDetail({
        'list': [
          {
            'vod_id': '1',
            'vod_name': '有声书',
            'vod_pic':
                'https://img.example.com/a.jpg@Referer=https://site.example.com/',
            'vod_play_from': '线路',
            'vod_play_url': '第1集\$https://cdn.example.com/1.mp3',
          },
        ],
      });
      expect(detail.cover, 'https://img.example.com/a.jpg');
      expect(detail.picHeaders['Referer'], 'https://site.example.com/');
    });
  });

  group('WASM 插件封面', () {
    test('discover 只给 cover/pic 也出封面', () {
      final a = PluginDiscoverItem.fromJson({
        'bookId': '1',
        'title': '书',
        'cover': '//img.example.com/a.jpg',
      }, pluginId: 'p');
      expect(a.coverUrl, 'https://img.example.com/a.jpg');
      final b = PluginDiscoverItem.fromJson({
        'bookId': '1',
        'title': '书',
        'pic': 'https://img.example.com/b.jpg',
      }, pluginId: 'p');
      expect(b.coverUrl, 'https://img.example.com/b.jpg');
    });
  });

  group('Legado 书源封面', () {
    test('搜索封面带书源头与 Referer，相对地址补全', () async {
      final client = MockClient((request) async {
        return http.Response(
          '<div class="book"><a href="/book/1.html">书名</a>'
          '<img src="/c/1.jpg"></div>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      });
      final content = LegadoContentClient(
        'legado-test',
        LegadoSource({
          'bookSourceName': '测试听书源',
          'bookSourceUrl': 'https://demo.example.com/',
          'bookSourceType': 1,
          'searchUrl': 'https://demo.example.com/search?keyword={{key}}',
          'ruleSearch': {
            'bookList': 'div.book',
            'name': 'a@text',
            'coverUrl': 'img@src',
            'bookUrl': 'a@href',
          },
        }),
        client: client,
      );
      final items = await content.search('书');
      expect(items.single.cover, 'https://demo.example.com/c/1.jpg');
      expect(items.single.picHeaders['Referer'], 'https://demo.example.com/');
      expect(items.single.picHeaders['User-Agent'], isNotEmpty);
    });
  });

  group('核心听书流与落盘', () {
    test('MediaItem 只给 pic/album_cover 也出封面', () {
      final item = MediaItem.fromRaw({
        'audio_book_id': '42',
        'title': '有声书',
        'album_cover': 'https://img.example.com/a.jpg',
      });
      expect(item.cover, 'https://img.example.com/a.jpg');
    });

    test('coverHeaders 落盘往返不丢', () {
      final item = MediaItem(
        id: '1',
        title: '有声书',
        cover: 'https://img.example.com/a.jpg',
        coverHeaders: const {'Referer': 'https://site.example.com/'},
        author: '',
        badge: '',
        ep: '',
        kind: 'audio',
      );
      final restored = MediaItemJson.fromJson(item.toJson());
      expect(restored?.coverHeaders['Referer'], 'https://site.example.com/');
    });
  });

  testWidgets('听书详情列表没封面时详情回填，带头渲染', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: EngineAudioDetailPage(
          siteId: 'tingyou',
          siteName: '听友听书',
          seriesId: '1',
          title: '有声书',
          cover: '',
          loadEpisodes: () async => const [
            DramaSiteEpisode(videoId: 'e1', title: '第1集'),
          ],
          loadCover: () async => (
            url: 'https://img.example.com/a.jpg',
            headers: const {'Referer': 'https://site.example.com/'},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage),
    );
    expect(image.imageUrl, 'https://img.example.com/a.jpg');
    expect(image.httpHeaders?['Referer'], 'https://site.example.com/');
  });

  testWidgets('播放器封面组件换地址带头，不裸取', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AudioCoverImage(
            url:
                'https://img.example.com/a.jpg@Referer=https://site.example.com/',
            headers: {'User-Agent': 'UA'},
          ),
        ),
      ),
    );
    final image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage),
    );
    expect(image.imageUrl, 'https://img.example.com/a.jpg');
    expect(image.httpHeaders?['Referer'], 'https://site.example.com/');
    expect(image.httpHeaders?['User-Agent'], 'UA');
  });
}
