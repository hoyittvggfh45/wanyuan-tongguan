import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/services/hongguo_fallback.dart';

void main() {
  group('剧名归一', () {
    test('去掉全角括号注释与营销后缀', () {
      expect(
        normalizeDramaTitle('闪婚老公是首富（全集）短剧版'),
        '闪婚老公是首富',
      );
      expect(normalizeDramaTitle('【高清】重生之我在古代当皇帝 完整版'), '重生之我在古代当皇帝');
    });

    test('去掉集号后缀（播放页标题常带集号）', () {
      expect(normalizeDramaTitle('闪婚老公是首富 第12集'), '闪婚老公是首富');
      expect(normalizeDramaTitle('重生之我在古代当皇帝 EP08'), '重生之我在古代当皇帝');
    });

    test('兜底命中记在剧上，换一集也认', () {
      expect(hongguoProvenFor('重生之我在古代当皇帝'), isFalse);
      markHongguoProven('重生之我在古代当皇帝 第3集');
      expect(hongguoProvenFor('重生之我在古代当皇帝'), isTrue);
      expect(hongguoProvenFor('总裁夫人马甲掉了'), isFalse);
    });

    test('只留文字与数字', () {
      expect(normalizeDramaTitle('Long Love 星辰 - 2024'), 'longlove星辰2024');
    });
  });

  group('剧名相似度', () {
    test('完全一致为 1', () {
      expect(titleSimilarity('闪婚老公是首富', '闪婚老公是首富'), 1);
    });

    test('加后缀仍算同一部', () {
      expect(
        titleSimilarity('闪婚老公是首富', '闪婚老公是首富短剧版'),
        greaterThan(HongguoFallback.titleThreshold),
      );
    });

    test('不同剧不过线（不串台）', () {
      expect(
        titleSimilarity('闪婚老公是首富', '重生之我在古代当皇帝'),
        lessThan(HongguoFallback.titleThreshold),
      );
      expect(
        titleSimilarity('总裁夫人马甲掉了', '都市神医下山'),
        lessThan(HongguoFallback.titleThreshold),
      );
    });

    test('空串视为不匹配', () {
      expect(titleSimilarity('', '任何剧名'), 0);
      expect(titleSimilarity('任何剧名', '   '), 0);
    });
  });

  group('自带核心统一取流兜底', () {
    test('番茄主线失败走红果兜上（内嵌/MPV/MDK 同口径）', () async {
      HongguoFallback.clearSeriesCacheForTests();
      final source = await episodeSourceWithHongguoFallback(
        primary: () async => throw StateError('匿名空回'),
        seriesTitle: '分家被赶出门，我捞空大海养妻女',
        episodeIndex: 0,
        fallback: HongguoFallback(client: _FakeHongguoClient()),
      );
      expect(source.url, 'https://cdn.example/ep1.mp4');
    });

    test('红果兜不到原错上抛不冒充', () async {
      HongguoFallback.clearSeriesCacheForTests();
      await expectLater(
        episodeSourceWithHongguoFallback(
          primary: () async => throw StateError('匿名空回'),
          seriesTitle: '查无此剧xyz',
          episodeIndex: 0,
          fallback: HongguoFallback(client: _FakeHongguoClient()),
        ),
        throwsStateError,
      );
    });

    test('主线成功不问红果', () async {
      final source = await episodeSourceWithHongguoFallback(
        primary: () async => const EpisodeSource('https://a/b.mp4'),
        seriesTitle: '另一部主线直通的剧',
        episodeIndex: 0,
        fallback: HongguoFallback(client: _FakeHongguoClient()),
      );
      expect(source.url, 'https://a/b.mp4');
    });
  });
}

class _FakeHongguoClient extends DramaSiteContentClient {
  @override
  Future<List<DramaSiteCategory>> categories() async => const [];
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async =>
      throw UnimplementedError();
  @override
  Future<List<DramaSiteItem>> search(String query) async => const [
    DramaSiteItem(id: 's1', title: '分家被赶出门，我捞空大海养妻女', cover: ''),
  ];
  @override
  Future<DramaSiteDetail> detail(String seriesId) async =>
      const DramaSiteDetail(
        id: 's1',
        title: '分家被赶出门，我捞空大海养妻女',
        cover: '',
        episodes: [DramaSiteEpisode(videoId: 'v1', title: '第1集')],
      );
  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      const DramaPlaySource(url: 'https://cdn.example/ep1.mp4');
}
