import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/legado_content.dart';

const _searchHtml = '''
<div class="books">
<div class="book"><a href="/book/1.html">书名一</a><span class="au">作者甲</span><img src="/c/1.jpg"></div>
<div class="book"><a href="/book/2.html">书名二</a><span class="au">作者乙</span><img src="/c/2.jpg"></div>
</div>
''';

const _bookHtml = '''
<html><head><title>书名一</title></head><body>
<a class="toc" href="/book/1/toc.html">目录</a>
</body></html>
''';

const _tocHtml = '''
<ul class="chapters">
<li><a href="/book/1/1.html">第1章 开始</a></li>
<li><a href="/book/1/2.html">第2章 继续</a></li>
</ul>
''';

const _contentHtml = '''
<div id="readerContent"><p>第一段正文。</p><p>第二段正文。</p></div>
<div><small>共1页</small></div>
''';

Map<String, dynamic> _sourceJson() => {
  'bookSourceName': '测试书源',
  'bookSourceUrl': 'https://demo.example.com/',
  'searchUrl': 'https://demo.example.com/search?keyword={{key}}&page={{page}}',
  'ruleSearch': {
    'bookList': 'div.book',
    'name': 'a@text',
    'author': 'span.au@text',
    'coverUrl': 'img@src',
    'bookUrl': 'a@href',
  },
  'ruleBookInfo': {
    'tocUrl': 'a.toc@href',
  },
  'ruleToc': {
    'chapterList': 'ul.chapters li',
    'chapterName': 'a@text',
    'chapterUrl': 'a@href',
  },
  'ruleContent': {
    'content': '#readerContent@p@text',
  },
};

void main() {
  test('CSS 链：选择器加 @text 取文本，多段落换行连接', () {
    final doc = html_parser.parse(_contentHtml);
    expect(
      legadoEvalCssText(doc, '#readerContent@p@text'),
      '第一段正文。\n第二段正文。',
    );
  });

  test('## 正则替换：从页码文本里抽数字', () {
    final doc = html_parser.parse(_contentHtml);
    expect(
      legadoEvalCssText(doc, r'small@text##(\d+)##$1'),
      '1',
    );
  });

  test('|| 兜底：前一条取空时走后一条', () {
    final doc = html_parser.parse(_contentHtml);
    expect(
      legadoEvalCssText(doc, 'div.missing@text||#readerContent@p@text'),
      '第一段正文。\n第二段正文。',
    );
  });

  test('JSONPath：列表展开与子键取值', () {
    final data = jsonDecode(
      '{"data":[{"title":"甲","url":"/a"},{"title":"乙","url":"/b"}]}',
    );
    final list = legadoEvalJson(data, r'$.data[*]');
    expect(list is List && list.length == 2, true);
    expect(legadoJsonSubValue((list as List).first, 'title'), '甲');
    expect(_jsonValueToStringForTest(legadoEvalJson(data, r'$.data[0].title')), '甲');
  });

  test('模板占位符：关键词与页码', () {
    expect(
      legadoFillUrl(
        'https://demo.example.com/s?k={{key}}&p={{page}}&q={{page-1}}',
        key: '斗破',
        page: 2,
      ),
      'https://demo.example.com/s?k=%E6%96%97%E7%A0%B4&p=2&q=1',
    );
  });

  test('源类型分流：音频直链、图片拼 pics、视频直链、文件源报错', () async {
    Future<LegadoContentClient> clientForType(int type, String contentBody) {
      final json = _sourceJson()
        ..['bookSourceType'] = type
        ..['ruleContent'] = {'content': 'div.c@text'};
      final client = MockClient((request) async {
        return http.Response.bytes(utf8.encode(contentBody), 200);
      });
      return Future.value(
        LegadoContentClient('legado-type', LegadoSource(json), client: client),
      );
    }

    final audio = await clientForType(1, '<div class="c">https://cdn.example.com/a.mp3</div>');
    final audioSource = await audio.playSource(
      const DramaSiteEpisode(videoId: 'https://demo.example.com/book/1/1.html', title: '第1章'),
    );
    expect(audioSource.url, 'https://cdn.example.com/a.mp3');

    final image = await clientForType(
      2,
      '<div class="c">https://cdn.example.com/1.jpg\nhttps://cdn.example.com/2.jpg</div>',
    );
    final imageSource = await image.playSource(
      const DramaSiteEpisode(videoId: 'https://demo.example.com/book/1/1.html', title: '第1章'),
    );
    expect(
      imageSource.url,
      'pics://https://cdn.example.com/1.jpg&&https://cdn.example.com/2.jpg',
    );

    final video = await clientForType(4, '<div class="c">https://cdn.example.com/v.m3u8</div>');
    final videoSource = await video.playSource(
      const DramaSiteEpisode(videoId: 'https://demo.example.com/book/1/1.html', title: '第1章'),
    );
    expect(videoSource.url, 'https://cdn.example.com/v.m3u8');

    final file = await clientForType(3, '<div class="c">https://cdn.example.com/f.zip</div>');
    await expectLater(
      file.playSource(const DramaSiteEpisode(videoId: 'https://demo.example.com/book/1/1.html', title: '第1章')),
      throwsA(isA<StateError>()),
    );
  });

  test('发现页：分类解析与目录取数', () async {
    final arraySource = LegadoSource(
      _sourceJson()
        ..['exploreUrl'] = jsonEncode([
          {'title': '玄幻', 'url': 'https://demo.example.com/xh'},
          {'title': '都市', 'url': 'https://demo.example.com/ds'},
        ]),
    );
    expect(arraySource.exploreEntries.map((e) => e.title), ['玄幻', '都市']);
    final singleSource = LegadoSource(
      _sourceJson()..['exploreUrl'] = 'https://demo.example.com/all',
    );
    expect(singleSource.exploreEntries.single.title, '全部');
    expect(LegadoSource(_sourceJson()).exploreEntries, isEmpty);

    final json = _sourceJson()
      ..['exploreUrl'] = 'https://demo.example.com/explore?page={{page}}'
      ..['ruleExplore'] = {
        'bookList': 'div.book',
        'name': 'h3@text',
        'bookUrl': 'a@href',
        'coverUrl': 'img@src',
      };
    final client = MockClient((request) async {
      expect(request.url.queryParameters['page'], '2');
      return http.Response.bytes(
        utf8.encode(
          '<div class="book"><h3>发现书</h3><a href="/book/9"></a>'
          '<img src="/c/9.jpg"></div>',
        ),
        200,
      );
    });
    final content = LegadoContentClient(
      'legado-explore',
      LegadoSource(json),
      client: client,
    );
    final page = await content.catalog('all', 2);
    expect(page.items.single.title, '发现书');
    expect(page.items.single.id, 'https://demo.example.com/book/9');
    expect(page.hasMore, isTrue);
  });

  test('发现页：ruleExplore 缺 bookList 回退 ruleSearch 列表规则', () async {
    // LissAV 类形态：只给分类地址，列表规则只写在 ruleSearch，
    // 旧实现整站报「该书源未给发现列表规则」打不开。
    final json = _sourceJson()
      ..['exploreUrl'] = '最新上架::https://demo.example.com/new/{{page}}'
      ..['ruleExplore'] = <String, String>{};
    final client = MockClient((request) async {
      expect(request.url.path, '/new/1');
      return http.Response.bytes(utf8.encode(_searchHtml), 200);
    });
    final content = LegadoContentClient(
      'legado-no-explore-rule',
      LegadoSource(json),
      client: client,
    );
    final page = await content.catalog('最新上架', 1);
    expect(page.items.map((e) => e.title), ['书名一', '书名二']);
    expect(page.items.first.id, 'https://demo.example.com/book/1.html');
  });

  test('发现页：分类名::地址 && 分隔（黄果短剧原串）不再整串当网址', () async {
    const explore =
        'AI成人短剧::https://thu.xxbgwypx.cc/ai-duanju/{{page}}/&&'
        'AI成人漫剧::https://thu.xxbgwypx.cc/ai-manju/{{page}}/&&'
        '热播排行榜::https://thu.xxbgwypx.cc/ranks/hot/';
    final source = LegadoSource(_sourceJson()..['exploreUrl'] = explore);
    expect(source.exploreEntries.map((e) => e.title), [
      'AI成人短剧',
      'AI成人漫剧',
      '热播排行榜',
    ]);
    expect(
      source.exploreEntries.first.url,
      'https://thu.xxbgwypx.cc/ai-duanju/{{page}}/',
    );

    // catalog 按分类选条并填页码；分类 id 为 all（旧静态分类）
    // 时落第一条，不再 Uri.parse 整串报 Illegal scheme。
    final requested = <String>[];
    final json = _sourceJson()
      ..['exploreUrl'] = explore
      ..['ruleExplore'] = {
        'bookList': 'div.book',
        'name': 'h3@text',
        'bookUrl': 'a@href',
        'coverUrl': 'img@src',
      };
    final client = MockClient((request) async {
      requested.add(request.url.toString());
      return http.Response.bytes(
        utf8.encode(
          '<div class="book"><h3>发现书</h3><a href="/book/9"></a>'
          '<img src="/c/9.jpg"></div>',
        ),
        200,
      );
    });
    final content = LegadoContentClient(
      'legado-huangguo',
      LegadoSource(json),
      client: client,
    );
    expect((await content.categories()).map((c) => c.name), [
      'AI成人短剧',
      'AI成人漫剧',
      '热播排行榜',
    ]);
    await content.catalog('all', 1);
    expect(requested.single, 'https://thu.xxbgwypx.cc/ai-duanju/1/');
    await content.catalog('AI成人漫剧', 2);
    expect(requested.last, 'https://thu.xxbgwypx.cc/ai-manju/2/');
  });

  test('发现页：分类名::地址 换行分隔与分组标题行', () {
    final source = LegadoSource(
      _sourceJson()
        ..['exploreUrl'] =
            ' 分 类 \n 全 部 ::/xclass/0/{{page}}.html\n'
            '海棠耽美::/xclass/1/{{page}}.html\n'
            ' 总 榜 \n 全 部 ::/ph/all_{{page}}.html',
    );
    expect(source.exploreEntries.map((e) => e.title), ['全 部', '海棠耽美', '全 部']);
    // 同名分类 id 去重，catalog 按 id 选得对条。
    expect(source.exploreEntries.map((e) => e.id), ['全 部', '海棠耽美', '全 部#2']);
    expect(source.exploreEntries.last.url, '/ph/all_{{page}}.html');
  });

  test('客户端全链：搜索、详情目录、正文进小说载荷', () async {
    final client = MockClient((request) async {
      final url = request.url.toString();
      if (url.contains('/search')) {
        return http.Response.bytes(utf8.encode(_searchHtml), 200);
      }
      if (url.contains('/toc.html')) {
        return http.Response.bytes(utf8.encode(_tocHtml), 200);
      }
      if (url.contains('/book/1.html')) {
        return http.Response.bytes(utf8.encode(_bookHtml), 200);
      }
      return http.Response.bytes(utf8.encode(_contentHtml), 200);
    });
    final legado = LegadoContentClient(
      'legado-demo',
      LegadoSource(_sourceJson()),
      client: client,
    );
    final found = await legado.search('书名');
    expect(found.length, 2);
    expect(found.first.title, '书名一');
    expect(found.first.remark, '作者甲');
    expect(found.first.id, 'https://demo.example.com/book/1.html');
    final detail = await legado.detail(found.first.id);
    expect(detail.episodes.length, 2);
    expect(detail.episodes.first.title, '第1章 开始');
    final source = await legado.playSource(detail.episodes.first);
    expect(source.url.startsWith('novel://'), true);
    final payload =
        jsonDecode(source.url.substring('novel://'.length)) as Map;
    expect(payload['title'], '第1章 开始');
    expect(payload['content'], '第一段正文。\n第二段正文。');
  });
}

String _jsonValueToStringForTest(dynamic value) {
  if (value is String) return value;
  return '$value';
}
