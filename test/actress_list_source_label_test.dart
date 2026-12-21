// 视频列表标题站点来源（2026-12-21 用户令「视频列表标题
// 这里也添加站点来源 在线就是在线那个站点，本地数据库就
// 标那个站点的」）：
// ①本地库 play_from 映射展示名、多来源去重连显、空不编造；
// ②本地作品转列表卡带来源，缓存编解码不丢；
// ③作品卡标题下显示来源，在线卡标站点名、本地卡标库站点。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_av_style.dart';
import 'package:fqapp/actress/actress_film_library.dart';
import 'package:fqapp/actress/actress_film_ranking_page.dart';
import 'package:fqapp/actress/actress_models.dart';
import 'package:fqapp/actress/actress_nvku_cache.dart';
import 'package:fqapp/actress/whos_fallback.dart';
import 'package:fqapp/actress/whos_local_library.dart';
import 'package:fqapp/services/play_route_save.dart';

void main() {
  test('本地库来源映射多来源去重连显空不编造', () {
    expect(dbPlaySourceLabels(['hsck', '8k影库', '69ck', '']), '黄色仓库 · 8k影库');
    expect(dbPlaySourceLabels(['whos.tv']), "who's");
    expect(dbPlaySourceLabels(const []), '');
    expect(dbPlaySourceLabels(['', '  ']), '');
  });

  test('本地作品转列表卡带站点来源且缓存不丢', () {
    final drama = whosLocalToDrama(
      const WhosLocalWork(
        id: '003t28-556',
        title: '本地作品',
        code: '003t28-556',
        playFroms: ['hsck', '8k影库'],
      ),
    );
    expect(drama.sourceLabel, '黄色仓库 · 8k影库');
    final restored = dramaFromCacheJson(dramaToCacheJson(drama));
    expect(restored.sourceLabel, '黄色仓库 · 8k影库');
    // 无来源标记的本地作品不编造。
    final bare = whosLocalToDrama(
      const WhosLocalWork(id: 'x-1', title: '无来源', code: 'x-1'),
    );
    expect(bare.sourceLabel, '');
  });

  test('影片榜条目带本地库站点来源', () {
    final entries = buildFilmRanking(
      ranked: const [
        FilmLibraryEntry(
          vodId: 'abc-001',
          title: '榜单作品',
          site: 'hsck',
          sites: ['hsck', '8k影库'],
        ),
      ],
      candidates: [
        (
          person: const ActressPerson(localId: 1, displayName: '某女优'),
          works: const [
            ActressWork(
              personId: 1,
              codeKey: 'def-002',
              titleKey: 'def-002',
              site: 'whos.tv',
              title: '人气作品',
            ),
          ],
        ),
      ],
    );
    expect(entries[0].sourceLabel, '黄色仓库 · 8k影库');
    expect(entries[1].sourceLabel, "who's");
  });

  testWidgets('作品卡标题下显示站点来源', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              SizedBox(
                width: 120,
                child: AvWorkCard(
                  cover: '',
                  title: '本地作品标题',
                  code: '003t28-556',
                  date: '',
                  hasResource: true,
                  sourceLabel: '黄色仓库',
                  onTap: () {},
                ),
              ),
              SizedBox(
                width: 120,
                child: AvWorkCard(
                  cover: '',
                  title: '在线作品标题',
                  code: 'ABC-001',
                  date: '',
                  sourceLabel: 'MissAV',
                  onTap: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.text('黄色仓库'), findsOneWidget);
    expect(find.text('MissAV'), findsOneWidget);
    expect(find.text('有资源'), findsOneWidget);
  });
}
