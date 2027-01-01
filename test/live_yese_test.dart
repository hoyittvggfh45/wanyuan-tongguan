import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_yese.dart';

void main() {
  group('夜色聚合解析', () {
    test('平台表 31 个，多彩第一', () {
      expect(yeseLivePlatforms.length, 31);
      expect(yeseLivePlatforms.first.name, '多彩');
    });

    test('房间排序：能播在前、在线人数降序，分页 30', () {
      final json = {
        'rooms': [
          {
            'list_id': '1',
            'name': '离线房',
            'watched': '999999',
            'image': '',
            'flv_url': '',
            'cdn_hls_url': '',
            'rtmp_url': 'None',
          },
          {
            'list_id': '2',
            'name': '热房',
            'watched': '246316',
            'image': 'https://x/cover.jpg',
            'flv_url': 'http://h/live/flv?app=live&stream=2',
          },
          {
            'list_id': '3',
            'name': '小房',
            'watched': 100,
            'flv_url': 'http://h/live/flv?app=live&stream=3',
          },
        ],
      };
      final channels = parseYeseChannels(
        json,
        const LivePlatform(id: '273', name: '多彩'),
      );
      expect(channels.map((c) => c.token).toList(), ['2', '3', '1']);
      expect(channels.first.subtitle, '🔥24.6万');
      expect(channels.first.cover, 'https://x/cover.jpg');
      expect(channels.last.subtitle, '离线');
      expect(
        parseYeseChannels(
          json,
          const LivePlatform(id: '273', name: '多彩'),
          page: 2,
        ),
        isEmpty,
      );
    });

    test('FLV 直连带本站 Referer', () {
      final (url, headers) = resolveYeseRoom({
        'platform_code': 'dc',
        'flv_url': 'http://cdn.example.com/live/flv?app=live&stream=1',
      });
      expect(url, startsWith('http://cdn.example.com/live/flv'));
      expect(headers['Referer'], 'http://cdn.example.com/');
      expect(headers['User-Agent'], contains('Chrome'));
    });

    test('cdn_hls_url 还原原始 HLS 并按平台带 Referer', () {
      final raw = 'https://edge.live.mmcdn.com/v1/edge/stream.m3u8?token=x';
      final proxied =
          'http://206.187.216.139/api.php?r=live/hls&u=${Uri.encodeComponent(raw)}';
      expect(extractYeseRawHls(proxied), raw);
      final (url, headers) = resolveYeseRoom({
        'platform_code': 'chaturbate',
        'flv_url': '',
        'cdn_hls_url': proxied,
      });
      expect(url, raw);
      expect(headers['Referer'], 'https://chaturbate.com/');
    });

    test('rtmp 兜底、自家 hls 仅 ready、无流回空', () {
      expect(
        resolveYeseRoom({'rtmp_url': 'rtmp://h/live/1'}).$1,
        'rtmp://h/live/1',
      );
      expect(
        resolveYeseRoom({
          'hls_ready': false,
          'hls_url': 'https://h/hls/1.m3u8',
        }).$1,
        isEmpty,
      );
      expect(
        resolveYeseRoom({
          'hls_ready': true,
          'hls_url': 'https://h/hls/1.m3u8',
        }).$1,
        'https://h/hls/1.m3u8',
      );
      expect(resolveYeseRoom({'flv_url': '', 'rtmp_url': 'None'}).$1, isEmpty);
    });
  });
}
