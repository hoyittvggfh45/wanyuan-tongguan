// 短剧/成人视频流落盘缓存 + 合并混刷（2027-01-02 用户令）：
// 第一次加载保存，下次打开直接出缓存不重新加载；短剧流混入
// 成人卡一起刷，成人档保留分类筛选入口。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/drama_adult_cache.dart';
import 'package:fqapp/services/drama_adult_channel.dart';
import 'package:fqapp/services/drama_feed_adult_mix.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/section_refresh_gate.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';

MediaItem _item(String id) => MediaItem(
  id: id,
  title: id,
  cover: 'https://img.example/$id.jpg',
  author: '',
  badge: '',
  ep: '',
  kind: 'video',
  categories: const ['测试站'],
);

void main() {
  setUpAll(() async {
    final directory = await Directory.systemTemp.createTemp(
      'fqapp-drama-adult-cache-test-',
    );
    Hive.init(directory.path);
    SectionRefreshGate.hiveReady = true;
    await SectionRefreshGate.instance.warmUp();
  });

  test('成人档条目落盘往返：下次打开直接读缓存', () async {
    await DramaAdultCache.saveAdultDrama([
      AdultDramaEntry(
        item: _item('adultdrama:s1:v1'),
        siteId: 's1',
        siteItem: const DramaSiteItem(
          id: 'v1',
          title: '成人片一',
          cover: 'https://img.example/v1.jpg',
          remark: '更新至1集',
        ),
      ),
    ]);
    final loaded = await DramaAdultCache.loadAdultDrama();
    expect(loaded, isNotNull);
    expect(loaded!.entries, hasLength(1));
    expect(loaded.entries.single.siteId, 's1');
    expect(loaded.entries.single.siteItem.title, '成人片一');
    expect(loaded.entries.single.item.cover, contains('adultdrama'));
    expect(
      DramaAdultCache.isFresh(loaded.savedAt, DramaAdultCache.adultDramaTtl),
      isTrue,
    );
  });

  test('混入条目落盘往返：播放地址与原站条目都在', () async {
    await DramaAdultCache.saveAdultMix([
      AdultMixEntry(
        item: _item('adultmix:s2:v2'),
        siteId: 's2',
        siteItem: const DramaSiteItem(id: 'v2', title: '混入片', cover: ''),
        playUrl: 'https://cdn.example/v2.m3u8',
      ),
    ]);
    final loaded = await DramaAdultCache.loadAdultMix();
    expect(loaded, isNotNull);
    expect(loaded!.entries.single.playUrl, 'https://cdn.example/v2.m3u8');
    expect(loaded.entries.single.siteItem.id, 'v2');
  });

  test('TTL 判定：过期不新鲜，时钟回拨不新鲜', () {
    final now = DateTime(2027, 1, 2, 18);
    expect(
      DramaAdultCache.isFresh(
        now.subtract(const Duration(hours: 5)),
        DramaAdultCache.adultMixTtl,
        now: now,
      ),
      isTrue,
    );
    expect(
      DramaAdultCache.isFresh(
        now.subtract(const Duration(hours: 7)),
        DramaAdultCache.adultMixTtl,
        now: now,
      ),
      isFalse,
    );
    expect(
      DramaAdultCache.isFresh(
        now.add(const Duration(hours: 1)),
        DramaAdultCache.adultMixTtl,
        now: now,
      ),
      isFalse,
    );
  });

  test('合并混刷密度：全屏流每 2 条短剧插 1 条成人', () {
    final dramas = [for (var i = 0; i < 6; i++) _item('d$i')];
    final mixed = [_item('a0'), _item('a1'), _item('a2')];
    final out = interleaveAdultMix(dramas, mixed, stride: 2);
    expect([for (final e in out) e.id], [
      'd0',
      'd1',
      'a0',
      'd2',
      'd3',
      'a1',
      'd4',
      'd5',
      'a2',
    ]);
  });
}
