import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/engine_reading_detail_page.dart';
import 'package:fqapp/services/drama_site_content.dart';

void main() {
  testWidgets('小说详情有听书钮并回调当前章', (tester) async {
    int? listened;
    await tester.pumpWidget(
      MaterialApp(
        home: EngineReadingDetailPage(
          kind: 'book',
          siteId: 's1',
          siteName: '8k影库',
          seriesId: 'b1',
          title: '测试小说',
          cover: '',
          initialEpisodes: const [
            DramaSiteEpisode(videoId: 'c1', title: '第一章'),
            DramaSiteEpisode(videoId: 'c2', title: '第二章'),
          ],
          onPlay: (_, _) async {},
          onListen: (_, index) async => listened = index,
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('engine-detail-listen-button')), findsOneWidget);
    expect(find.text('听书'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('engine-detail-listen-button')));
    await tester.pump();
    expect(listened, 0);
  });

  testWidgets('漫画详情不显听书钮', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: EngineReadingDetailPage(
          kind: 'manga',
          siteId: 's1',
          siteName: '站',
          seriesId: 'b1',
          title: '漫画',
          cover: '',
          initialEpisodes: const [
            DramaSiteEpisode(videoId: 'c1', title: '第一话'),
          ],
          onPlay: (_, _) async {},
          onListen: (_, _) async {},
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('engine-detail-listen-button')), findsNothing);
    expect(Chapter(itemId: 'x', title: 't', volumeName: '').itemId, 'x');
  });
}
