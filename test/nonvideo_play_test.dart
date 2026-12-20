import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/nonvideo_play.dart';

void main() {
  test('播放地址分类：小说、图片、音频、视频', () {
    expect(
      classifyPlayUrl('novel://{"title":"t","content":"c"}'),
      PlayUrlKind.novel,
    );
    expect(classifyPlayUrl('pics://a.jpg&&b.jpg'), PlayUrlKind.pics);
    expect(classifyPlayUrl('https://x.com/a.mp3'), PlayUrlKind.audio);
    expect(classifyPlayUrl('https://x.com/a.m4a?token=1'), PlayUrlKind.audio);
    expect(classifyPlayUrl('https://x.com/a.m3u8'), PlayUrlKind.video);
    expect(classifyPlayUrl('https://x.com/a.mp4'), PlayUrlKind.video);
  });

  test('小说载荷解析：标题与正文', () {
    final payload = parseNovelPayload('novel://{"title":"第一章","content":"正文"}');
    expect(payload.title, '第一章');
    expect(payload.content, '正文');
    expect(() => parseNovelPayload('novel://not-json'), throwsA(anything));
    // py 书源形态：URL 编码 JSON、content 段落数组、纯文本正文。
    final encoded = parseNovelPayload(
      'novel://${Uri.encodeComponent('{"title":"第一章","content":"正文"}')}',
    );
    expect(encoded.content, '正文');
    final listed = parseNovelPayload(
      'novel://{"title":"第一章","content":["第一段","第二段"]}',
    );
    expect(listed.content, '第一段\n第二段');
    final plain = parseNovelPayload('novel://第一章 正文从这里开始，继续往下读。');
    expect(plain.content, contains('正文从这里开始'));
    // 章节 id 形态不把 id 当正文，容错入口回空不抛。
    expect(novelTextOfPlayUrl('novel://book/1'), '');
  });

  test('图片地址解析：按 && 拆分并去空', () {
    expect(parsePicsUrls('pics://a.jpg&&b.jpg&&'), ['a.jpg', 'b.jpg']);
    expect(parsePicsUrls('pics://'), isEmpty);
    expect(parsePicsUrls('pics://["https://x/1.jpg","https://x/2.jpg"]'), [
      'https://x/1.jpg',
      'https://x/2.jpg',
    ]);
  });

  group('按登记类型兜底分流 adaptPlayKindForEntry', () {
    test('登记为空：一切原判不变（核心站/未登记站零变化）', () {
      expect(
        adaptPlayKindForEntry('https://x.com/a.mp4', registeredType: null).kind,
        PlayUrlKind.video,
      );
      expect(
        adaptPlayKindForEntry('纯文本正文', registeredType: null).kind,
        PlayUrlKind.video,
      );
    });

    test('形态已明确：任何登记类型都不许改判', () {
      const novelUrl = 'novel://{"title":"t","content":"c"}';
      expect(
        adaptPlayKindForEntry(
          novelUrl,
          registeredType: RegisteredPlayType.comic,
        ),
        (kind: PlayUrlKind.novel, url: novelUrl),
      );
      expect(
        adaptPlayKindForEntry(
          'pics://a.jpg&&b.jpg',
          registeredType: RegisteredPlayType.novel,
        ).kind,
        PlayUrlKind.pics,
      );
      expect(
        adaptPlayKindForEntry(
          'https://x.com/a.mp3',
          registeredType: RegisteredPlayType.novel,
        ).kind,
        PlayUrlKind.audio,
      );
    });

    test('小说兜底：纯文本正文包成 novel:// 载荷、可解回', () {
      final adapted = adaptPlayKindForEntry(
        '第一章正文\n第二段正文',
        registeredType: RegisteredPlayType.novel,
        chapterTitle: '第一章',
      );
      expect(adapted.kind, PlayUrlKind.novel);
      final payload = parseNovelPayload(adapted.url);
      expect(payload.title, '第一章');
      expect(payload.content, '第一章正文\n第二段正文');
    });

    test('小说兜底：裸 http 章节页地址不硬抓、维持 video（残留口径）', () {
      expect(
        adaptPlayKindForEntry(
          'https://x.com/chapter/1.html',
          registeredType: RegisteredPlayType.novel,
        ).kind,
        PlayUrlKind.video,
      );
      expect(
        adaptPlayKindForEntry(
          '',
          registeredType: RegisteredPlayType.novel,
        ).kind,
        PlayUrlKind.video,
      );
    });

    test('漫画兜底：图址裸拼接组 pics://（&& 与 # 两种分隔）', () {
      final joined = adaptPlayKindForEntry(
        'https://img.x.com/1.jpg&&https://img.x.com/2.png?token=1',
        registeredType: RegisteredPlayType.comic,
      );
      expect(joined.kind, PlayUrlKind.pics);
      expect(parsePicsUrls(joined.url), [
        'https://img.x.com/1.jpg',
        'https://img.x.com/2.png?token=1',
      ]);
      final hashed = adaptPlayKindForEntry(
        'https://img.x.com/1.jpg#https://img.x.com/2.jpg',
        registeredType: RegisteredPlayType.comic,
      );
      expect(hashed.kind, PlayUrlKind.pics);
      expect(parsePicsUrls(hashed.url).length, 2);
      final single = adaptPlayKindForEntry(
        'https://img.x.com/only.webp',
        registeredType: RegisteredPlayType.comic,
      );
      expect(single.kind, PlayUrlKind.pics);
    });

    test('漫画兜底：非图址不硬组（登记漫画却回视频地址维持 video）', () {
      expect(
        adaptPlayKindForEntry(
          'https://x.com/a.mp4',
          registeredType: RegisteredPlayType.comic,
        ).kind,
        PlayUrlKind.video,
      );
      expect(
        adaptPlayKindForEntry(
          'https://img.x.com/1.jpg&&https://x.com/a.mp4',
          registeredType: RegisteredPlayType.comic,
        ).kind,
        PlayUrlKind.video,
      );
      expect(
        adaptPlayKindForEntry(
          'https://x.com/play/123',
          registeredType: RegisteredPlayType.comic,
        ).kind,
        PlayUrlKind.video,
      );
    });

    test('听书兜底：不再看扩展名（治 legado 音频丢类型）', () {
      expect(
        adaptPlayKindForEntry(
          'https://x.com/stream?id=42',
          registeredType: RegisteredPlayType.audio,
        ),
        (kind: PlayUrlKind.audio, url: 'https://x.com/stream?id=42'),
      );
      expect(
        adaptPlayKindForEntry(
          'https://x.com/a.m3u8',
          registeredType: RegisteredPlayType.audio,
        ).kind,
        PlayUrlKind.audio,
      );
    });
  });

  group('漫画图址拆分 splitComicImageUrls', () {
    test('全图址才认、混杂/空串回 null', () {
      expect(splitComicImageUrls('https://a.com/1.jpg'), [
        'https://a.com/1.jpg',
      ]);
      expect(splitComicImageUrls('https://a.com/1.jpg&&段落文本'), isNull);
      expect(splitComicImageUrls(''), isNull);
      expect(splitComicImageUrls('https://a.com/1.jpg#frag'), isNull);
    });
  });

  group('章节页抽取（py 书源 parse=1 章节页）', () {
    test('正文容器优先、剥导航与脚本', () {
      final body = '这是正文段落，故事继续展开。' * 12;
      final html =
          '<html><head><title>x</title></head><body><nav>首页 目录</nav>'
          '<div class="chapter-content"><p>$body</p><p>第二段内容。</p></div>'
          '<script>var x=1;</script><footer>上一章 下一章</footer></body></html>';
      final text = extractNovelTextFromHtml(html);
      expect(text, contains('这是正文段落'));
      expect(text, contains('第二段内容'));
      expect(text, isNot(contains('var x')));
      expect(text, isNot(contains('上一章')));
    });

    test('漫画图集：data-src 认、相对补全、去 logo 去重', () {
      final html =
          '<img src="/logo.png"><img data-src="/p/1.jpg">'
          '<img src="https://cdn.x.com/2.jpg"><img data-original="/p/1.jpg">';
      expect(
        extractComicImageUrlsFromHtml(html, 'https://site.com/chapter/9'),
        ['https://site.com/p/1.jpg', 'https://cdn.x.com/2.jpg'],
      );
    });
  });
}
