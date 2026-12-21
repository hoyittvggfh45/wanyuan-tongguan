import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_adult_channel.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';

class _FakeClient extends DramaSiteContentClient {
  final bool alive;
  _FakeClient(this.alive);
  @override
  Future<List<DramaSiteCategory>> categories() async => const [
    DramaSiteCategory('all', '全部'),
  ];
  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async =>
      DramaSiteCatalogPage(
        items: alive
            ? const [DramaSiteItem(id: '1', title: '活站剧', cover: '')]
            : const [],
        hasMore: false,
      );
  @override
  Future<DramaSiteDetail> detail(String seriesId) => throw UnimplementedError();
  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) =>
      throw UnimplementedError();
}

void main() {
  test('内置短剧清单完整：46 站无重 id、分类非空、短剧区 21 成人短剧 25', () {
    final raw =
        jsonDecode(File('assets/builtin_sites/modules.json').readAsStringSync())
            as Map<String, dynamic>;
    final sites = (raw['sites'] as List).cast<Map<String, dynamic>>();
    expect(sites.length, 46);
    expect(sites.map((s) => s['id']).toSet().length, 46);
    expect(sites.where((s) => s['zone'] == 'short').length, 21);
    expect(sites.where((s) => s['zone'] == 'drama').length, 25);
    for (final site in sites) {
      final cats = (site['categories'] as List?) ?? const [];
      expect(cats, isNotEmpty, reason: '${site['id']} 分类为空');
    }
    // 番茄/红果/红果镜像在短剧区清单内。
    final shortIds = {
      for (final s in sites)
        if (s['zone'] == 'short') s['id'],
    };
    expect(shortIds, containsAll(['original', 'hongguo', 'hgtvmirror']));
  });

  test('短剧区 Dart 直连站工厂不回 null（其余走 SourceRegistry 种子链）', () {
    const dartSites = [
      'original',
      'hongguo',
      'hgtv',
      'hgtvmirror',
      'huangdou',
      'huangju',
      'yeguo',
      'yaguo',
      'maoguo',
      'fanguo',
      'guanguo',
      'heguo',
      'xingguo',
      'huaguo',
      'niuguo',
      'wangguo',
      'faguo',
      'wuguo',
      'huangdou_yh',
    ];
    for (final id in dartSites) {
      expect(dramaSiteContentClient(id), isNotNull, reason: id);
    }
  });

  test('成人档活站优先：前 8 站全死仍继续换站到活站', () async {
    final sites = [
      for (var i = 0; i < 12; i++) DramaSite('site$i', '🔞成人短剧$i'),
    ];
    final entries = await fetchAdultDramaMix(
      sites: sites,
      random: Random(1),
      clientForSite: (id) async => _FakeClient(int.parse(id.substring(4)) >= 8),
    );
    // 洗牌后死活顺序不定，但试满六波内必轮到活站，不整档空。
    expect(entries, isNotEmpty);
  });
}
