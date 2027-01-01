import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/actress/actress_adapter_store.dart';
import 'package:fqapp/actress/actress_database.dart';
import 'package:fqapp/actress/watch_rank.dart';

import 'actress_fixtures.dart';
import 'package:fqapp/actress/actress_annual2026_page.dart';
import 'package:fqapp/actress/actress_jav_ranking_page.dart';
import 'package:fqapp/actress/code_meta_section.dart';
import 'package:fqapp/actress/actress_avatar.dart' show ActressAvatarImage;
import 'package:fqapp/actress/actress_models.dart' show ActressPerson;
import 'package:fqapp/actress/javdb_api.dart';

void main() {
  test('2026年度榜入口与现有榜单并列在最前', () {
    expect(javRankingTabs.first, '2026年');
    expect(javRankingTabs.length, 9);
  });
  test('子榜条数照JavDB2026真数据', () {
    expect(annual2026WorkSections[0].codes.length, 20);
    expect(annual2026WorkSections[0].codes.first, 'SNOS-334');
    expect(annual2026WorkSections[1].codes.length, 10);
    expect(annual2026WorkSections[2].codes.length, 10);
    expect(annual2026ActressSections[0].names.length, 20);
    expect(annual2026ActressSections[0].names.first, '彩月七緒');
    expect(annual2026ActressSections[1].names.length, 10);
    expect(annual2026ActressSections[2].names.length, 10);
    expect(annual2026Makers.length, 10);
    expect(annual2026Makers.first, 'マドンナ');
    expect(annual2026MonthlyChampions.length, 12);
    expect(annual2026Overview.newFilms, 42776);
  });
  test('榜单封面解析:番号大小写不敏感加厂牌前缀齐全', () {
    const covers = {'SNOS-334': 'https://img.example/snos334.jpg'};
    expect(annualCoverFor(covers, 'snos-334'), covers['SNOS-334']);
    expect(annualCoverFor(covers, 'JUR-615'), '');
    expect(annual2026MakerPrefixes.length, annual2026Makers.length);
    for (final maker in annual2026Makers) {
      expect(annual2026MakerPrefixes[maker], isNotEmpty);
    }
  });
  test('库内封面批量查候选形:小写原形与补形', () {
    expect(dbCodeCandidates('SNOS-334'), contains('snos-334'));
    expect(dbCodeCandidates(''), isEmpty);
  });
  test('双线路组装:播放链接与磁力都要有互不冒充', () {
    final dual = assembleDualLines(
      [
        'https://a.example/1.m3u8',
        'magnet:?xt=urn:btih:AAA',
        'https://a.example/1.m3u8',
        'https://b.example/2.m3u8',
      ],
      [
        'magnet:?xt=urn:btih:AAA',
        'magnet:?xt=urn:btih:BBB',
        'https://c.example/3.m3u8',
      ],
    );
    expect(dual.playUrls.length, 2);
    expect(dual.magnetUrls.length, 2);
    expect(
      dualLineSummary(playCount: 2, magnetCount: 0, settled: true),
      contains('暂未补到磁力'),
    );
    expect(
      dualLineSummary(playCount: 0, magnetCount: 1, settled: true),
      contains('暂未补到播放链接'),
    );
  });
  test('在线库封面按番号精确挑不串图', () {
    final items = [
      {'vodId': 'jur-615', 'pic': 'https://img.example/jur.jpg'},
      {'vodId': 'SNOS-334', 'pic': 'https://img.example/snos.jpg'},
      {'vodId': 'MIDA-574', 'pic': ''},
    ];
    expect(
      annualRemoteCoverPick(items, 'snos-334'),
      'https://img.example/snos.jpg',
    );
    expect(annualRemoteCoverPick(items, 'MIDA-574'), '');
    expect(annualRemoteCoverPick(items, 'XXX-001'), '');
  });

  testWidgets('2026榜单与女优榜单合并:女优榜单直达2026年子榜页签首位可见', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = LocalStore();
    addTearDown(store.dispose);
    final request = ValueNotifier<(int, int)>((1, 0));
    addTearDown(request.dispose);
    Widget page() => MaterialApp(
      home: Scaffold(
        body: ValueListenableBuilder<(int, int)>(
          valueListenable: request,
          builder: (_, value, _) => JavRankingPage(
            repository: FixtureRepository(),
            store: store,
            database: MemoryActressDatabase(),
            embedded: true,
            initialTab: value.$1,
            tabRequest: value.$2,
            personsLoader: () async => const [],
            watchRankLoader: () async => WatchRankData(),
          ),
        ),
      ),
    );
    await tester.pumpWidget(page());
    await tester.pump();
    // 页签行首位恒是2026年入口。
    expect(find.byKey(const ValueKey('jav-ranking-tab-0')), findsOneWidget);
    expect(find.text('2026年'), findsOneWidget);
    // 入口行只剩女优榜单一件，点它(initialTab=0+request递增)直达2026子榜，
    // 与女优榜/作品榜同一页签行并列。
    request.value = (0, 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('annual2026-list')), findsOneWidget);
    expect(find.text('2026年'), findsOneWidget);
    expect(find.text('女优榜'), findsOneWidget);
    expect(find.text('作品榜'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });

  testWidgets('番号封面与女优头像走字节解密链真图组件', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Annual2026Page(
            repository: FixtureRepository(),
            persons: const [
              ActressPerson(
                displayName: '彩月七緒',
                avatarUrl: 'https://c0.jdbstatic.com/avatars/ab/cd.jpg',
              ),
            ],
            onOpenPerson: (_) {},
            coverLoader: () async => {
              'SNOS-334': 'https://c0.jdbstatic.com/covers/snos334.jpg',
              'JUR-615': 'https://img.example/jur615.jpg',
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 神作TOP20作品卡挂真封面组件（旧实现只画番号文本）。
    final workCard = find.byKey(const ValueKey('annual2026-work-SNOS-334-0')).first;
    expect(workCard, findsOneWidget);
    expect(
      find.descendant(of: workCard, matching: find.byType(ActressAvatarImage)),
      findsOneWidget,
    );
    // 五冠王人气女神走按名头像解析链（旧实现只认库内单地址网络图）。
    final champion = find.byKey(const ValueKey('annual2026-champion-1'));
    expect(champion, findsOneWidget);
    expect(
      find.descendant(of: champion, matching: find.byType(ActressAvatarImage)),
      findsOneWidget,
    );
    // 不再拿首字占位冒充头像。
    expect(find.text('彩'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });

  test('库内没有去JavDB补:演员搜索卡解析加简繁认人加番号挑封面', () {
    const actorHtml =
        '<div class="box actor-box"><a href="/actors/RdEb4" '
        'title="彩月七绪"><figure class="image">'
        '<img class="avatar" '
        'src="https://c0.jdbstatic.com/avatars/rd/RdEb4.jpg">'
        '</figure><strong>彩月七绪</strong></a></div>';
    final actors = javdbParseActorSearchHtml(actorHtml);
    expect(actors.single.id, 'RdEb4');
    expect(actors.single.avatarUrl, contains('/avatars/rd/RdEb4.jpg'));
    // 榜单名繁体形、站上简体形，归一认人。
    expect(javdbPickActorByName(actors, '彩月七緒')?.id, 'RdEb4');
    expect(javdbPickActorByName(const [], '彩月七緒'), isNull);
    const movies = [
      JavdbMovie(
        id: '5nNXqD',
        number: 'MD0250-1',
        title: 't',
        coverUrl: 'https://c0.jdbstatic.com/covers/5n/5nNXqD.jpg',
      ),
      JavdbMovie(
        id: 'Ww7WXQ',
        number: 'Blackedraw.2025.09.08',
        title: 't',
        coverUrl: 'https://c0.jdbstatic.com/covers/ww/Ww7WXQ.jpg',
      ),
    ];
    expect(javdbPickCoverByCode(movies, 'md0250-1'), contains('5nNXqD'));
    expect(
      javdbPickCoverByCode(movies, 'Blackedraw.2025.09.08'),
      contains('Ww7WXQ'),
    );
    expect(javdbPickCoverByCode(movies, 'MD0270-1'), '');
  });

  testWidgets('库内无女优点开走JavDB在线补进女优页不报库内暂无', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Annual2026Page(
            repository: FixtureRepository(),
            persons: const [],
            onOpenPerson: (_) {},
            coverLoader: () async => const {},
            actorSearch: (name) async => name == '彩月七緒'
                ? const JavdbActor(
                    id: 'RdEb4',
                    name: '彩月七绪',
                    avatarUrl:
                        'https://c0.jdbstatic.com/avatars/rd/RdEb4.jpg',
                  )
                : null,
            coverSearch: (_) async => '',
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 五冠王人气女神库内无人，点开在线补后进 JavDB 女优页。
    await tester.tap(find.byKey(const ValueKey('annual2026-champion-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('库内暂无'), findsNothing);
    expect(find.text('她的作品'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 61));
  });
}
