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

  test('JSON 字符串节点：bookList 返回 JSON.stringify 数组时字段按 JSON 取', () async {
    // 书旗 APP 接口形：列表节点是 JSON 字符串，$.name 须先解析
    // 再取，旧实现把整串 JSON 当标题/封面上屏（2026-12-20 截图）。
    final client = MockClient((request) async {
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'data': [
              jsonEncode({
                'name': '村野乱事',
                'author': '作者甲',
                'coverUrl': 'https://img.test/1.jpg',
                'bookUrl': 'https://demo.test/book/1',
              }),
              jsonEncode({
                'name': '全球死考',
                'author': '作者乙',
                'coverUrl': 'https://img.test/2.jpg',
                'bookUrl': 'https://demo.test/book/2',
              }),
            ],
          }),
        ),
        200,
      );
    });
    final legado = LegadoContentClient(
      'json-string-demo',
      LegadoSource({
        'bookSourceName': 'APP接口源',
        'bookSourceUrl': 'https://demo.test',
        'exploreUrl': '榜单::https://demo.test/rank?page={{page}}',
        'ruleExplore': {
          'bookList': r'$.data[*]',
          'name': r'$.name',
          'author': r'$.author',
          'coverUrl': r'$.coverUrl',
          'bookUrl': r'$.bookUrl',
        },
      }),
      client: client,
    );
    final page = await legado.catalog('榜单', 1);
    expect(page.items.length, 2);
    expect(page.items.first.title, '村野乱事');
    expect(page.items.first.cover, 'https://img.test/1.jpg');
    expect(page.items.first.id, 'https://demo.test/book/1');
  });

  test('模板字段与 init：{{@@规则}}/{{\$.字段}} 与 ruleBookInfo.init', () async {
    final client = MockClient((request) async {
      final url = request.url.toString();
      if (url.contains('/detail')) {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'data': {
                'name': '详情书名',
                'coverUrl': 'https://img.test/d.jpg',
                'tocUrl': 'https://demo.test/toc',
              },
            }),
          ),
          200,
        );
      }
      if (url.contains('/toc')) {
        return http.Response.bytes(
          utf8.encode(
            '<ul class="chapters"><li><a href="/c/1">第1章</a></li></ul>',
          ),
          200,
        );
      }
      return http.Response.bytes(
        utf8.encode(
          '<div class="bookbox"><a href="/detail/1">列表书名</a>'
          '<span class="au">作者甲</span></div>',
        ),
        200,
      );
    });
    final legado = LegadoContentClient(
      'template-init-demo',
      LegadoSource({
        'bookSourceName': '模板源',
        'bookSourceUrl': 'https://demo.test',
        'exploreUrl': '全部::https://demo.test/list',
        'ruleExplore': {
          'bookList': 'class.bookbox',
          'name': '{{@@class.bookbox@tag.a@text}}',
          'author': '{{@@class.au@text}}',
          'bookUrl': 'tag.a@href',
        },
        'ruleBookInfo': {
          'init': r'$.data',
          'name': r'$.name',
          'coverUrl': r'$.coverUrl',
          'tocUrl': r'$.tocUrl',
        },
        'ruleToc': {
          'chapterList': 'class.chapters@tag.li',
          'chapterName': 'tag.a@text',
          'chapterUrl': 'tag.a@href',
        },
      }),
      client: client,
    );
    final page = await legado.catalog('全部', 1);
    expect(page.items.single.title, '列表书名');
    expect(page.items.single.remark, '作者甲');
    final detail = await legado.detail(page.items.single.id);
    expect(detail.title, '详情书名');
    expect(detail.cover, 'https://img.test/d.jpg');
    expect(detail.episodes.single.title, '第1章');
  });

  test('规则链段拆分：普通段后接 @js:/<js> 段', () {
    final segments = legadoSplitRuleSegments(
      'class.card-author@tag.a@text\n@js:\njava.t2s(result)',
    );
    expect(segments.length, 2);
    expect(segments.first.isJs, isFalse);
    expect(segments.last.isJs, isTrue);
    expect(segments.last.text, contains('java.t2s'));
    final tagged = legadoSplitRuleSegments(
      '.content > p@text<js>result.replace(/x/g, "y")</js>',
    );
    expect(tagged.length, 2);
    expect(tagged.last.isJs, isTrue);
    // 纯 JS 规则只有一段，段内 || 不拆。
    final pure = legadoSplitRuleSegments('@js:var a = x || y; a');
    expect(pure.length, 1);
    expect(pure.single.isJs, isTrue);
  });

  test('JSONPath 负下标与 @json: 前缀字段', () {
    final data = {
      'data': [
        {'name': '甲'},
        {'name': '乙'},
      ],
    };
    expect(legadoEvalJson(data, r'$.data[-1].name'), '乙');
    expect(legadoJsonSubValue(data, r'@json:$.data[0].name'), '甲');
    expect(legadoJsonSubValue(data['data']![0], 'name'), '甲');
  });

  test('JSONPath 备选：\$..content||\$.message 逐个试（得奇正文形）', () {
    expect(
      legadoEvalJson({
        'data': {'content': '正文甲'},
      }, r'$..content||$.message'),
      '正文甲',
    );
    expect(legadoEvalJson({'message': '提示乙'}, r'$..content||$.message'), '提示乙');
    expect(legadoJsonSubValue({'a': '', 'b': '乙'}, r'$.a||$.b'), '乙');
  });

  test('URL 选项 bodyJs 不丢弃', () {
    final options = legadoParseUrlOptions(
      'https://x.test/list?page=0,{"bodyJs":"fqDecL(result)"}',
    );
    expect(options.url, 'https://x.test/list?page=0');
    expect(options.bodyJs, 'fqDecL(result)');
  });

  test('番茄形发现：URL 里 JS 模板与 bodyJs 选项不原样发出', () async {
    // 番茄小说发现地址带 {{fqFilter(source.getLoginInfo())}}
    // 现算筛选 + ,{"bodyJs":...} 选项：旧实现 JS 模板字面
    // 发出、选项后缀被 Uri.resolve 编码进查询串，服务端 400。
    Uri? seen;
    final client = MockClient((request) async {
      seen = request.url;
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'data': {
              'book_list': [
                {
                  'book_name': '书名甲',
                  'author': '作者甲',
                  'thumb_url': 'https://img.test/1.jpg',
                  'book_id': '123',
                },
              ],
            },
          }),
        ),
        200,
      );
    });
    final legado = LegadoContentClient(
      'fanqie-shape-demo',
      LegadoSource({
        'bookSourceName': '番茄形源',
        'bookSourceUrl': 'https://demo.test',
        'exploreUrl':
            '全部::https://demo.test/api/book_list/?page_index={{page-1}}'
            '&gender=1&category_id=-1{{fqFilter(source.getLoginInfo())}},'
            '{"bodyJs":"fqDecL(result)"}',
        'ruleExplore': {
          'bookList': r'$.data.book_list[*]',
          'name': r'$.book_name',
          'author': r'$.author',
          'coverUrl': r'$.thumb_url',
          'bookUrl': r'https://demo.test/api/book/info?bookId={{$.book_id}}',
        },
      }),
      client: client,
    );
    final page = await legado.catalog('全部', 1);
    expect(page.items.single.title, '书名甲');
    expect(page.items.single.id, 'https://demo.test/api/book/info?bookId=123');
    final sent = seen.toString();
    expect(sent, contains('page_index=0'));
    expect(sent, isNot(contains('{{')));
    expect(sent, isNot(contains('%7B')));
    expect(sent, isNot(contains('bodyJs')));
  });

  test('得奇形全链：分类封面不算通，详情目录正文能看', () async {
    final client = MockClient((request) async {
      final url = request.url.toString();
      if (url.contains('/sort/')) {
        return http.Response.bytes(
          utf8.encode(
            '<div class="bookbox"><div class="bookname">'
            '<a href="/books/1/">重建修仙家族</a></div>'
            '<p class="author">作者甲</p></div>',
          ),
          200,
        );
      }
      if (url.contains('/books/1/1.html')) {
        // 正文接口回 JSON，规则 $..content||$.message 取正文。
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'data': {'content': '第1章正文内容'},
            }),
          ),
          200,
        );
      }
      if (url.contains('/books/1/')) {
        return http.Response.bytes(
          utf8.encode(
            '<html><head><title>重建修仙家族</title></head><body>'
            '<div id="list-chapterAll"><dd>'
            '<a href="/books/1/1.html">第1章 李家</a>'
            '</dd></div></body></html>',
          ),
          200,
        );
      }
      return http.Response('not found', 404);
    });
    final legado = LegadoContentClient(
      'deqi-shape-demo',
      LegadoSource({
        'bookSourceName': '得奇形源',
        'bookSourceUrl': 'https://demo.test',
        'exploreUrl': r'全部::https://demo.test/sort/0/{{page}}.html',
        'ruleSearch': {
          'bookList': '.bookbox',
          'name': '.bookname a@text',
          'author': '.author.0@text',
          'bookUrl': '.bookname a@href',
          'coverUrl': '.bookname a@href',
        },
        'ruleToc': {
          'chapterList': '#list-chapterAll dd a',
          'chapterName': 'text',
          'chapterUrl': 'href',
        },
        'ruleContent': {'content': r'$..content||$.message'},
      }),
      client: client,
    );
    final page = await legado.catalog('全部', 1);
    expect(page.items.single.title, '重建修仙家族');
    final detail = await legado.detail(page.items.single.id);
    expect(detail.episodes.single.title, '第1章 李家');
    final play = await legado.playSource(detail.episodes.single);
    expect(play.url, startsWith('novel://'));
    expect(play.url, contains('第1章正文内容'));
  });
}
