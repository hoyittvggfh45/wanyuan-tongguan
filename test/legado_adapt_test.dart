import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/gbk_codec.dart';
import 'package:fqapp/services/legado_content.dart';

/// 书源适配批（用户 2026-12-17 截图书源仓库导入 100 个小说源
/// 打不开无法阅读、域名无法解析）：老式 JSoup 选择器、&& 拼接、
/// XPath、正则模式、URL 选项/GBK 搜索、页码算术、发现开关、
/// cookie 会话、死域名换形与明示。
void main() {
  const listHtml = '''
<div class="bookbox"><a href="/book/1.html">书名一</a><span class="au">作者甲</span></div>
<div class="bookbox"><a href="/book/2.html">书名二</a><span class="au">作者乙</span></div>
<ul id="chapters"><li><a href="/c/1.html">第1章</a></li><li><a href="/c/2.html">第2章</a></li></ul>
''';

  test('老式 JSoup 选择器：class/tag/id/下标/排除', () {
    final doc = html_parser.parse(listHtml);
    expect(legadoEvalCssList(doc, 'class.bookbox').length, 2);
    expect(legadoEvalCssText(doc, 'class.bookbox.0@tag.a@text'), '书名一');
    expect(legadoEvalCssText(doc, 'class.bookbox.-1@tag.a@text'), '书名二');
    expect(legadoEvalCssList(doc, 'class.bookbox!0').length, 1);
    expect(legadoEvalCssList(doc, 'id.chapters@tag.li').length, 2);
    expect(legadoEvalCssText(doc, 'id.chapters@tag.li[1]@tag.a@text'), '第2章');
    expect(legadoEvalCssText(doc, '@css:div.bookbox@a@text'), '书名一\n书名二');
  });

  test('&& 是拼接不是链步', () {
    final doc = html_parser.parse(listHtml);
    expect(
      legadoEvalCssText(
        doc,
        'class.bookbox.0@tag.a@text&&class.bookbox.0@span.au@text',
      ),
      '书名一\n作者甲',
    );
    expect(
      legadoEvalCssList(doc, 'class.bookbox&&id.chapters@tag.li').length,
      4,
    );
  });

  test('XPath 子集：后代/属性谓词/下标/尾段属性', () {
    final doc = html_parser.parse(listHtml);
    expect(legadoEvalXPathList(doc, '//div[@class="bookbox"]').length, 2);
    expect(
      legadoEvalXPathText(doc, '//div[contains(@class,"book")][1]/a/text()'),
      '书名一',
    );
    expect(
      legadoEvalXPathText(doc, '//ul[@id="chapters"]/li[2]/a/@href'),
      '/c/2.html',
    );
  });

  test('URL 模板：页码算术与页码备选', () {
    expect(
      legadoFillUrl('https://x.test/list?start={{(page-1)*20}}', page: 3),
      'https://x.test/list?start=40',
    );
    expect(
      legadoFillUrl('https://x.test/<index,page2,page3>.html', page: 2),
      'https://x.test/page2.html',
    );
    expect(
      legadoFillUrl('https://x.test/<index,page2>.html', page: 9),
      'https://x.test/page2.html',
    );
  });

  test('GBK 编码：关键词往返', () {
    expect(gbkDecode(gbkEncode('斗破苍穹')), '斗破苍穹');
    expect(gbkEncodeQueryComponent('斗'), isNot(contains('斗')));
  });

  test('bookSourceUrl 注释尾巴与发现开关', () {
    final source = LegadoSource({
      'bookSourceName': '甲',
      'bookSourceUrl': 'https://a.test##备注',
      'exploreUrl': '玄幻::https://a.test/list',
      'enabledExplore': false,
      'searchUrl': 'https://a.test/s?k={{key}}',
    });
    expect(source.url, 'https://a.test');
    final client = LegadoContentClient('x', source);
    expect(client.searchOnly, isTrue);
  });

  test('全链：老式选择器目录、正则模式目录、GBK POST 搜索、cookie、replaceRegex', () async {
    final seenCookies = <String?>[];
    final seenBodies = <String>[];
    final client = MockClient((request) async {
      seenCookies.add(request.headers['Cookie']);
      final url = request.url.toString();
      if (url.contains('/search')) {
        seenBodies.add(request.body);
        return http.Response.bytes(
          utf8.encode(listHtml),
          200,
          headers: {'set-cookie': 'sid=abc123; Path=/'},
        );
      }
      if (url.contains('/book/1.html')) {
        return http.Response.bytes(
          utf8.encode(
            '<html><body><a class="toc" href="/toc.html">目录</a></body></html>',
          ),
          200,
        );
      }
      if (url.contains('/toc.html')) {
        return http.Response.bytes(
          utf8.encode(
            '<a href="/c/1.html">第1章 开始</a><a href="/c/2.html">第2章 继续</a>',
          ),
          200,
        );
      }
      return http.Response.bytes(
        utf8.encode('<div id="content"><p>正文第一段。</p><p>广告：加微信看全本</p></div>'),
        200,
      );
    });
    final legado = LegadoContentClient(
      'adapt-demo',
      LegadoSource({
        'bookSourceName': '适配测试源',
        'bookSourceUrl': 'https://demo.test',
        'exploreUrl': '全部::https://demo.test/list/{{page}}',
        'searchUrl':
            'https://demo.test/search,{"method":"POST","body":"keyword={{key}}","charset":"gbk"}',
        'ruleExplore': {
          'bookList': 'class.bookbox',
          'name': 'tag.a@text',
          'author': 'class.au@text',
          'bookUrl': 'tag.a@href',
        },
        'ruleSearch': {
          'bookList': 'class.bookbox',
          'name': 'tag.a@text',
          'bookUrl': 'tag.a@href',
        },
        'ruleBookInfo': {'tocUrl': 'class.toc@href'},
        'ruleToc': {
          'chapterList': r':<a href="([^"]+)">([^<]+)</a>',
          'chapterName': r'$2',
          'chapterUrl': r'$1',
        },
        'ruleContent': {
          'content': 'id.content@tag.p@text',
          'replaceRegex': r'广告：[^\n]*##',
        },
      }),
      client: client,
    );
    final found = await legado.search('斗破');
    expect(found.length, 2);
    expect(found.first.title, '书名一');
    // GBK 编码后的关键词不是 UTF-8 百分号形。
    expect(seenBodies.single, contains('keyword=%'));
    expect(seenBodies.single, isNot(contains('%E6%96%97')));
    final detail = await legado.detail(found.first.id);
    expect(detail.episodes.length, 2);
    expect(detail.episodes.first.title, '第1章 开始');
    // 搜索首响的 cookie 后续请求带上。
    expect(
      seenCookies.where((c) => c != null && c.contains('sid=abc123')),
      isNotEmpty,
    );
    final play = await legado.playSource(detail.episodes.first);
    final payload = jsonDecode(play.url.substring('novel://'.length)) as Map;
    expect(payload['content'], '正文第一段。');
  });

  test('死域名：www 形解析失败换裸域成功；全死明示域名失效', () async {
    var calls = 0;
    final flaky = MockClient((request) async {
      calls++;
      if (request.url.host.startsWith('www.')) {
        throw http.ClientException(
          'Failed host lookup: \'${request.url.host}\'',
          request.url,
        );
      }
      return http.Response.bytes(utf8.encode(listHtml), 200);
    });
    final legado = LegadoContentClient(
      'dead-demo',
      LegadoSource({
        'bookSourceName': '死域名源',
        'bookSourceUrl': 'https://www.dead.test',
        'exploreUrl': '全部::https://www.dead.test/list',
        'ruleExplore': {
          'bookList': 'class.bookbox',
          'name': 'tag.a@text',
          'bookUrl': 'tag.a@href',
        },
      }),
      client: flaky,
    );
    final page = await legado.catalog('全部', 1);
    expect(page.items.length, 2);
    expect(calls, greaterThan(1));

    final dead = LegadoContentClient(
      'dead-demo2',
      LegadoSource({
        'bookSourceName': '全死源',
        'bookSourceUrl': 'https://www.xiashu9.test',
        'exploreUrl': '全部::https://www.xiashu9.test/class/1/',
        'ruleExplore': {
          'bookList': 'class.bookbox',
          'name': 'tag.a@text',
          'bookUrl': 'tag.a@href',
        },
      }),
      client: MockClient((request) async {
        throw http.ClientException(
          'Failed host lookup: \'${request.url.host}\'',
          request.url,
        );
      }),
    );
    await expectLater(
      dead.catalog('全部', 1),
      throwsA(predicate((e) => e is StateError && e.message.contains('域名已失效'))),
    );
  });

  test('DramaSiteEpisode 占位引用防未用导入', () {
    expect(const DramaSiteEpisode(videoId: 'x', title: 'y').title, 'y');
  });
}
