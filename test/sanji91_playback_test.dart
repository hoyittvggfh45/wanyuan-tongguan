import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/sanji91_playback.dart';

void main() {
  test('91三级页面地址判定', () {
    expect(isSanji91PageUrl('https://91sanji.com/video/40916/'), isTrue);
    expect(isSanji91PageUrl('https://91sanji.com/video/40916'), isTrue);
    expect(isSanji91PageUrl('/video/40916/episode/2/'), isTrue);
    expect(
      isSanji91PageUrl('https://91sanji.com/video/40916/episode/2/'),
      isTrue,
    );
    expect(isSanji91PageUrl('https://example.com/video/40916/'), isFalse);
    expect(isSanji91PageUrl('https://91sanji.com/video/abc/'), isFalse);
    expect(
      isSanji91PageUrl('https://cdn.example.com/a/b.m3u8?auth_key=1'),
      isFalse,
    );
  });

  test('playback 响应抽直链', () {
    expect(
      sanji91StreamFromBody(
        '{"data":{"streams":{"main":"https://cdn.example.com/a.m3u8?auth_key=1","preview":""}},"status":1}',
        episode: false,
      ),
      'https://cdn.example.com/a.m3u8?auth_key=1',
    );
    expect(
      sanji91StreamFromBody(
        '{"data":{"video_url":"https://cdn.example.com/e.m3u8"},"status":1}',
        episode: true,
      ),
      'https://cdn.example.com/e.m3u8',
    );
    expect(
      sanji91StreamFromBody('{"data":[],"status":0}', episode: true),
      isNull,
    );
    expect(sanji91StreamFromBody('not json', episode: false), isNull);
  });
}
