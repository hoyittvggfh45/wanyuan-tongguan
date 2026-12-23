import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/services/ds_vod_payload.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';

void main() {
  test('模块分区：多聚短剧/聚多星进多媒体组，多聚阅听进阅读组', () {
    final tabs = bottomNavModuleTabs([
      (id: 'duojuyuetting', title: '多聚阅听'),
      (id: 'juduoxing', title: '聚多星'),
      (id: 'duojudrama', title: '多聚短剧'),
    ]);
    expect(tabs['media']!.map((t) => t.label), ['多聚短剧', '聚多星']);
    expect(tabs['reading']!.map((t) => t.label), ['多聚阅听']);
    expect(bottomNavModuleGroupFor('duojudrama', '多聚短剧'), 'media');
    expect(bottomNavModuleGroupFor('duojuyuetting', '多聚阅听'), 'reading');
  });

  test('openVod 载荷判型：小说 dlv/听书直链/短剧直链/漫画 format', () {
    String payload(Map<String, dynamic> extra, List<Map<String, String>> eps) =>
        jsonEncode({
          'vod_id': 'x',
          'vod_name': '透视赌石',
          'episodes': eps,
          'mark': eps.last['name'],
          ...extra,
        });
    final novel = parseDsVodPayload(
      payload(
        {'format': 'novel'},
        [
          {'name': '第1章 开了天眼', 'url': 'dlv://fq/123/456?o=1'},
          {'name': '第2章', 'url': 'dlv://fq/123/457?o=2'},
        ],
      ),
    )!;
    expect(novel.kind, DsVodKind.novel);
    expect(novel.startIndex, 1);

    final audio = parseDsVodPayload(
      payload({}, [
        {
          'name': '第1集',
          'url': 'http://127.0.0.1:2595/api/audio/stream?book_id=1&f=.m4a',
        },
      ]),
    )!;
    expect(audio.kind, DsVodKind.audio);

    final video = parseDsVodPayload(
      payload({}, [
        {
          'name': '第1集',
          'url': 'http://127.0.0.1:2593/api/theatre/stream/play.mp4?platform=x',
        },
      ]),
    )!;
    expect(video.kind, DsVodKind.video);

    final comic = parseDsVodPayload(
      payload(
        {'format': 'comic'},
        [
          {'name': '第1话', 'url': 'dlv://novel/manga/b1/c1'},
        ],
      ),
    )!;
    expect(comic.kind, DsVodKind.comic);
    expect(parseDsVodPayload('不是json'), isNull);
    expect(parseDsVodPayload('{"episodes":[]}'), isNull);
  });

  test('dlv 哨兵解析回后端章节接口，章节回包出正文', () {
    expect(
      dsChapterApiUri(
        'http://127.0.0.1:2595',
        'dlv://fq/123/456?o=1',
      ).toString(),
      'http://127.0.0.1:2595/api/chapter?book_id=123&item_id=456',
    );
    expect(
      dsChapterApiUri(
        'http://127.0.0.1:2595/',
        'dlv://novel/biquge/b1/c9',
      ).toString(),
      'http://127.0.0.1:2595/api/novel/chapter?platform=biquge&book=b1&id=c9',
    );
    expect(dsChapterApiUri('http://127.0.0.1:2595', 'https://x/y'), isNull);
    final content = parseDsChapterContent({
      'ok': true,
      'chapter': {
        'title': '第1章 开了天眼',
        'paragraphs': ['第一段。', '第二段。'],
      },
    });
    expect(content.title, '第1章 开了天眼');
    expect(content.text, contains('第一段。'));
    expect(content.text, contains('第二段。'));
  });

  testWidgets('分组底栏模块钮：多媒体组显多聚短剧/聚多星，阅读组显多聚阅听，点按开模块', (tester) async {
    String? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: GroupedBottomNavBar(
            selectedId: 'home',
            selectedColor: Colors.red,
            unselectedColor: Colors.grey,
            indicatorColor: Colors.red.withValues(alpha: 0.12),
            onSelect: (_) {},
            moduleTabs: bottomNavModuleTabs([
              (id: 'duojudrama', title: '多聚短剧'),
              (id: 'juduoxing', title: '聚多星'),
              (id: 'duojuyuetting', title: '多聚阅听'),
            ]),
            onSelectModule: (id) => opened = id,
          ),
        ),
      ),
    );
    // 主底栏不摆模块钮，进组才显。
    expect(find.text('多聚短剧'), findsNothing);
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    expect(find.text('多聚短剧'), findsOneWidget);
    expect(find.text('聚多星'), findsOneWidget);
    expect(find.text('多聚阅听'), findsNothing);
    await tester.tap(find.byKey(const Key('grouped_nav_module_duojudrama')));
    await tester.pumpAndSettle();
    expect(opened, 'duojudrama');

    await tester.tap(find.byKey(const Key('grouped_nav_return')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('grouped_nav_group_reading')));
    await tester.pumpAndSettle();
    expect(find.text('多聚阅听'), findsOneWidget);
    expect(find.text('多聚短剧'), findsNothing);
    await tester.tap(find.byKey(const Key('grouped_nav_module_duojuyuetting')));
    await tester.pumpAndSettle();
    expect(opened, 'duojuyuetting');
  });
}
