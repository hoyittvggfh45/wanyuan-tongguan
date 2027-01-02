import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/page_line_playback.dart';

void main() {
  test('黄果页面地址判定', () {
    expect(isHuangguoPageUrl('https://hgduanju2.com/video/11734/'), isTrue);
    expect(
      isHuangguoPageUrl('https://hgduanju2.com/video/11734/ep-2/'),
      isTrue,
    );
    expect(isHuangguoPageUrl('/video/11734/ep-2/'), isFalse);
    expect(isHuangguoPageUrl('https://91sanji.com/video/11734/'), isFalse);
    expect(
      isHuangguoPageUrl('https://hgduanju2.com/video/11734/episode/2/'),
      isFalse,
    );
  });

  test('591AV 页面地址判定', () {
    expect(is591AvPageUrl('https://591av.ws/v/1lsfw5/'), isTrue);
    expect(is591AvPageUrl('https://591av.ws/v/1lsfw5'), isTrue);
    expect(is591AvPageUrl('https://591av.ws/pp1/'), isFalse);
    expect(is591AvPageUrl('https://example.com/v/1lsfw5/'), isFalse);
  });

  test('页面线路统一判定与请求头', () {
    expect(isPageLineUrl('https://91sanji.com/video/40916/'), isTrue);
    expect(isPageLineUrl('https://hgduanju2.com/video/11734/ep-2/'), isTrue);
    expect(isPageLineUrl('https://591av.ws/v/1lsfw5/'), isTrue);
    expect(isPageLineUrl('https://cdn.example.com/a.m3u8'), isFalse);
    expect(
      pageLineHeaders('https://hgduanju2.com/video/11734/')['Referer'],
      'https://hgduanju2.com/',
    );
    expect(
      pageLineHeaders('https://591av.ws/v/1lsfw5/')['Referer'],
      'https://591av.ws/',
    );
  });

  test('黄果 playback 响应抽直链', () {
    expect(
      huangguoStreamFromBody(
        '{"data":{"ep":2,"streams":{"main":"https://cdn.example.com/e2.m3u8?auth_key=1","preview":""}}}',
      ),
      'https://cdn.example.com/e2.m3u8?auth_key=1',
    );
    expect(
      huangguoStreamFromBody('{"data":[],"status":0,"msg":"播放参数无效"}'),
      isNull,
    );
    expect(huangguoStreamFromBody('not json'), isNull);
  });

  test('591AV 页面抽直链', () {
    expect(
      av591StreamFromHtml(
        "<script>var stream = 'https://591av.ws/jmpres/x/stream/y/1/2/3.m3u8';</script>",
      ),
      'https://591av.ws/jmpres/x/stream/y/1/2/3.m3u8',
    );
    expect(av591StreamFromHtml('<html>no stream</html>'), isNull);
  });

  test('过期换链预算:进度前进重置,原地连死判死', () {
    final budget = PageLineRefreshBudget();
    const at10 = Duration(seconds: 10);
    expect(budget.tryRefresh('line-a', at10), isTrue);
    // 换链后进度没前进又死:再给一次,第三次判死。
    expect(budget.tryRefresh('line-a', at10), isTrue);
    expect(budget.tryRefresh('line-a', at10), isFalse);
    // 进度前进说明续上了:预算重置,签名再过期还能换。
    expect(
      budget.tryRefresh('line-a', const Duration(minutes: 30)),
      isTrue,
    );
    // 换一条线重新计。
    expect(budget.tryRefresh('line-b', at10), isTrue);
  });

  test('麻豆/撸撸番剧线路判定与请求头', () {
    expect(isMadouLineUrl('https://rou07.com/api/hls/cmxble3tk0006'), isTrue);
    expect(isMadouLineUrl('https://rou07.com/api/hls/eyny-7726472'), isTrue);
    expect(isMadouLineUrl('https://example.com/api/hls/x'), isFalse);
    expect(
      isMadouCdnUrl('https://jre8.vcislqhao.sbs/hls/abc/abc-720/index.png'),
      isTrue,
    );
    expect(isMadouCdnUrl('https://cdn.example.com/hls/a.m3u8'), isFalse);
    expect(
      isQuzuanbaPageUrl('https://quzuanba.com/play/702229-1.html'),
      isTrue,
    );
    expect(isQuzuanbaPageUrl('https://quzuanba.com/play/702229.html'), isFalse);
    expect(isPageLineUrl('https://rou07.com/api/hls/49304'), isTrue);
    expect(isPageLineUrl('https://quzuanba.com/play/1-1.html'), isTrue);
    expect(pageLineHeaders('https://rou07.com/api/hls/49304'), isEmpty);
    expect(
      pageLineHeaders('https://quzuanba.com/play/1-1.html')['Referer'],
      'https://quzuanba.com/',
    );
  });

  test('撸撸番剧 play 页抽直链,验证门回 null', () {
    const html =
        "<script>var player=unescape('%3Ciframe%20src%3D%22https%3A%2F%2Fquzuanba.com%2Fartplayer%2F%3Furl%3D68747470733a2f2f63646e2e6578616d706c652e636f6d2f762f696e6465782e6d3375383f7369676e3d61626326743d313233%22%3E%3C%2Fiframe%3E');</script>";
    expect(
      quzuanbaStreamFromHtml(html),
      'https://cdn.example.com/v/index.m3u8?sign=abc&t=123',
    );
    expect(quzuanbaStreamFromHtml('<html>verify</html>'), isNull);
  });
}
