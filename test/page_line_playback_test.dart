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
}
