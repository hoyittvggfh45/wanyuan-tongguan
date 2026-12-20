import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/engine_site_content.dart';
import 'package:fqapp/services/nonvideo_play.dart';

void main() {
  test('TVBox 分类：class 列表转分类，空时退回全部', () {
    final categories = parseTvboxCategories({
      'class': [
        {'type_id': '1', 'type_name': '都市'},
        {'type_id': '', 'type_name': '无名'},
        {'type_id': '2', 'type_name': '古装'},
      ],
    });
    expect(categories.map((c) => c.id), ['1', '2']);
    expect(parseTvboxCategories({}).first.id, 'all');
  });

  test('TVBox 列表：页码与总数算 hasMore', () {
    final page = parseTvboxCatalog({
      'page': '1',
      'pagecount': 3,
      'list': [
        {
          'vod_id': 'v1',
          'vod_name': '剧一',
          'vod_pic': 'https://x/p.jpg',
          'vod_remarks': '全10集',
        },
      ],
    });
    expect(page.items.length, 1);
    expect(page.items.first.remark, '全10集');
    expect(page.hasMore, true);
    final last = parseTvboxCatalog({'page': 3, 'pagecount': 3, 'list': []});
    expect(last.hasMore, false);
    // pagecount=0（AV研究院 py 源）：总页数未知，有货可翻、空页停。
    final unknown = parseTvboxCatalog({
      'page': 1,
      'pagecount': 0,
      'list': [
        {'vod_id': 'v1', 'vod_name': '剧一', 'vod_pic': 'https://x/p.jpg'},
      ],
    });
    expect(unknown.hasMore, true);
    final empty = parseTvboxCatalog({'page': 2, 'pagecount': 0, 'list': []});
    expect(empty.hasMore, false);
  });

  test('TVBox 详情：多线路多集拆成选集，线路名前缀防重名', () {
    final detail = parseTvboxDetail({
      'list': [
        {
          'vod_id': 'v1',
          'vod_name': '剧一',
          'vod_pic': 'https://x/p.jpg',
          'vod_play_from': '线路A\$\$\$线路B',
          'vod_play_url': '第1集\$id1#第2集\$id2\$\$\$第1集\$id3',
        },
      ],
    });
    expect(detail.episodes.length, 3);
    expect(detail.episodes[0].videoId, '线路A\u0001id1');
    expect(detail.episodes[0].title, '线路A-第1集');
    expect(detail.episodes[2].videoId, '线路B\u0001id3');
    expect(detail.episodes[2].seriesId, 'v1');
  });

  test('TVBox 详情：通用列之外的原字段进扩展列，通用列与选集源不重复存', () {
    final detail = parseTvboxDetail({
      'list': [
        {
          'vod_id': 'v1',
          'vod_name': '剧一',
          'vod_pic': 'https://x/p.jpg',
          'vod_content': '简介',
          'vod_actor': '演员A',
          'vod_director': '导演B',
          'vod_year': '2024',
          'vod_area': '内地',
          'vod_remarks': '已完结',
          'vod_play_from': '线路A',
          'vod_play_url': '第1集\$id1',
        },
      ],
    });
    expect(detail.synopsis, '简介');
    expect(detail.extra['vod_actor'], '演员A');
    expect(detail.extra['vod_director'], '导演B');
    expect(detail.extra['vod_year'], '2024');
    expect(detail.extra['vod_area'], '内地');
    expect(detail.extra['vod_remarks'], '已完结');
    expect(detail.extra['vod_play_from'], '线路A');
    expect(detail.extra.containsKey('vod_content'), isFalse);
    expect(detail.extra.containsKey('vod_play_url'), isFalse);
    expect(detail.extra.containsKey('vod_id'), isFalse);
  });

  test('py 书源详情：正文载荷里的分隔符不拆集不拆线路', () {
    final payload1 = r'{"title":"第一章","content":"正文#一$$$段 \"引号#\""}';
    final payload2 = '{"title":"第二章","content":"正文二"}';
    final detail = parseTvboxDetail({
      'list': [
        {
          'vod_id': 'b1',
          'vod_name': '书一',
          'vod_play_from': '阅读',
          'vod_play_url': '第一章\$novel://$payload1#第二章\$novel://$payload2',
        },
      ],
    });
    expect(detail.episodes.length, 2);
    expect(detail.episodes.first.title, '第一章');
    expect(detail.episodes.first.videoId, contains(payload1));
    expect(detail.episodes.last.title, '第二章');
  });

  test('py 书源取流：parse=1 的 novel/pics 载荷不判死', () {
    expect(
      parseTvboxPlay({
        'parse': 1,
        'url': 'novel://{"title":"第一章","content":"正文"}',
      }).url,
      startsWith('novel://'),
    );
    expect(
      parseTvboxPlay({'parse': 1, 'url': 'pics://https://x/1.jpg'}).url,
      startsWith('pics://'),
    );
  });

  test('TVBox 取流：直链放行，需壳解析与空地址抛错', () {
    expect(
      parseTvboxPlay({'url': 'https://x/play.m3u8'}).url,
      'https://x/play.m3u8',
    );
    expect(
      () => parseTvboxPlay({'parse': '1', 'url': 'https://x/sniff'}),
      throwsStateError,
    );
    expect(() => parseTvboxPlay({}), throwsStateError);
  });

  test('TVBox 取流：header 是 JSON 字符串也认（香蕉 H5 形态）', () {
    final source = parseTvboxPlay({
      'url': 'https://x/play.m3u8',
      'header':
          '{"User-Agent":"Mozilla/5.0","Referer":"https://site.example/"}',
    });
    expect(source.headers['User-Agent'], 'Mozilla/5.0');
    expect(source.headers['Referer'], 'https://site.example/');
    final listed = parseTvboxPlay({
      'url': 'https://x/play.m3u8',
      'header': [
        {'Referer': 'https://site.example/'},
      ],
    });
    expect(listed.headers['Referer'], 'https://site.example/');
  });

  test('TVBox 详情：actor_tags 数组串归一，空数组不显 []', () {
    final detail = parseTvboxDetail({
      'list': [
        {
          'vod_id': '87330',
          'vod_name': '香蕉片',
          'vod_pic': 'https://x/p.jpg',
          'vod_actor': '[]',
          'vod_tag': '[{"tagname":"百合"},{"tagname":"制服"}]',
          'vod_play_from': '香蕉视频',
          'vod_play_url': '正片\$87330',
        },
      ],
    });
    expect(detail.extra.containsKey('vod_actor'), isFalse);
    expect(detail.extra.containsKey('actor'), isFalse);
    expect(detail.extra['vod_tag'], '百合、制服');
    expect(detail.episodes.single.videoId, '香蕉视频\u000187330');
  });

  test('JS 客户端实现本地代理：壳代理地址转接不再报未实现', () {
    expect(JsSiteContentClient(''), isA<LocalProxyCapable>());
  });

  test('本地代理回包：JS 脚本回包形状与 py/jar 共用解析器', () {
    final response = parseLocalProxyResponse({
      'status': 200,
      'mime': 'application/vnd.apple.mpegurl',
      'bodyBase64': 'I0VYVE0zVQ==',
      'headers': {'Cache-Control': 'no-cache'},
    });
    expect(response.status, 200);
    expect(response.mime, 'application/vnd.apple.mpegurl');
    expect(String.fromCharCodes(response.body), '#EXTM3U');
    expect(response.headers['Cache-Control'], 'no-cache');
  });

  test('py 书源取流：content 字段与正文 url 直认 novel', () {
    expect(
      parseTvboxPlay({
        'parse': 1,
        'url': 'https://x/ch/1',
        'content': '正文内容',
      }).url,
      startsWith('novel://'),
    );
    final longText = '第一章开始了，他推开门走了进去。\n' * 5;
    expect(
      parseTvboxPlay({'parse': 1, 'url': longText}).url,
      startsWith('novel://'),
    );
    expect(
      parseTvboxPlay({
        'parse': 1,
        'url': 'https://x/1.jpg&&https://x/2.jpg',
      }).url,
      startsWith('pics://'),
    );
  });

  test('parse=1 章节页：嗅不到媒体抽正文进阅读（播放器支持阅读）', () async {
    final body = '他站在山门前，望着远处的云海，心中默念着师父的话。' * 20;
    final source = await parseTvboxPlayResolved(
      {'parse': 1, 'url': 'https://x.com/chapter/1'},
      sniffer: (url, headers) async => const [],
      htmlFetcher: (url, headers) async =>
          '<div class="content"><p>$body</p></div>',
    );
    expect(source.url, startsWith('novel://'));
    expect(source.url, contains('山门前'));
  });

  test('parse=1 漫画页：嗅不到媒体抽图集', () async {
    final source = await parseTvboxPlayResolved(
      {'parse': 1, 'url': 'https://x.com/comic/1'},
      sniffer: (url, headers) async => const [],
      htmlFetcher: (url, headers) async =>
          '<img src="/1.jpg"><img src="/2.jpg"><img src="/3.jpg">',
    );
    expect(source.url, startsWith('pics://'));
    expect(source.url, contains('https://x.com/1.jpg'));
  });

  test('parse=1 章节页抽不到正文：错误带章节页地址与头供阅读器救援', () async {
    // 春色形态：集 id 相对路径，playerContent 回带 host 的章节页；
    // 正文 JS 混淆渲染，http 原文抽不到，错误须带回章节页。
    await expectLater(
      parseTvboxPlayResolved(
        {
          'parse': 1,
          'url': 'https://x.com/play?id=9',
          'header': {'User-Agent': 'UA', 'Referer': 'https://x.com/'},
        },
        pageUrl: '/play?id=9',
        sniffer: (url, headers) async => const [],
        htmlFetcher: (url, headers) async => '<script>var h="aGVsbG8="</script>',
      ),
      throwsA(
        isA<ShellParseNeededError>()
            .having((e) => e.pageUrl, 'pageUrl', 'https://x.com/play?id=9')
            .having((e) => e.headers['Referer'], 'Referer', 'https://x.com/'),
      ),
    );
    // 8k 形态：集 id web:https://…，回的 url 同页，剥前缀认章节页。
    await expectLater(
      parseTvboxPlayResolved(
        {'parse': 1, 'url': 'https://y.com/novel/1.html'},
        pageUrl: 'web:https://y.com/novel/1.html',
        sniffer: (url, headers) async => const [],
        htmlFetcher: (url, headers) async => '<html></html>',
      ),
      throwsA(
        isA<ShellParseNeededError>().having(
          (e) => e.pageUrl,
          'pageUrl',
          'https://y.com/novel/1.html',
        ),
      ),
    );
    expect(stripWebPlayPrefix('web:https://y.com/a'), 'https://y.com/a');
    expect(stripWebPlayPrefix('/play?id=9'), '/play?id=9');
  });
}
