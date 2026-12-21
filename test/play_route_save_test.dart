// 播放线路按来源保存单测（2026-12-13 用户令 + AV01 定根）：
// 本地/网盘/在线各存各的，打开按原来源原线路，不漂移不串。
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart' show Chapter;
import 'package:fqapp/services/history_shelf_sync.dart';
import 'package:fqapp/services/play_route_save.dart';

void main() {
  group('来源类别判定', () {
    test('本地线路：local-* / localdb / actress:local', () {
      expect(
        classifyPlayRouteOrigin(routeId: 'local-0'),
        PlayRouteOrigin.local,
      );
      expect(
        classifyPlayRouteOrigin(routeId: 'local-by-code'),
        PlayRouteOrigin.local,
      );
      expect(
        classifyPlayRouteOrigin(source: 'engine:localdb:abc'),
        PlayRouteOrigin.local,
      );
      expect(
        classifyPlayRouteOrigin(source: 'actress:local:292MY-997'),
        PlayRouteOrigin.local,
      );
    });

    test('网盘线路：cloud-pan115 / cloud: / 网盘 provider', () {
      expect(
        classifyPlayRouteOrigin(routeId: 'cloud-pan115'),
        PlayRouteOrigin.cloud,
      );
      expect(
        classifyPlayRouteOrigin(source: 'cloud:pan115'),
        PlayRouteOrigin.cloud,
      );
      expect(
        classifyPlayRouteOrigin(source: 'engine:cloud:pikpak'),
        PlayRouteOrigin.cloud,
      );
      expect(
        classifyPlayRouteOrigin(routeId: 'pan115-magnet'),
        PlayRouteOrigin.cloud,
      );
    });

    test('在线线路：dart-/py-/xsite-/站内 flag', () {
      expect(
        classifyPlayRouteOrigin(routeId: 'dart-av01'),
        PlayRouteOrigin.online,
      );
      expect(
        classifyPlayRouteOrigin(routeId: 'cache:dart-av01'),
        PlayRouteOrigin.online,
      );
      expect(
        classifyPlayRouteOrigin(routeId: 'xsite-jar:zakatv:zakav01|AV01|0'),
        PlayRouteOrigin.online,
      );
      expect(
        classifyPlayRouteOrigin(routeId: '线路1', source: 'somesite'),
        PlayRouteOrigin.online,
      );
    });
  });

  group('保存记录往返', () {
    test('toFields/fromFields 原样读回，缓存前缀剥掉', () {
      final record = PlayRouteRecord.of(
        routeId: 'cache:dart-av01',
        label: 'AV01',
      );
      expect(record.routeId, 'dart-av01');
      expect(record.origin, PlayRouteOrigin.online);
      final back = PlayRouteRecord.fromFields(record.toFields());
      expect(back, record);
    });

    test('老记录没线路字段回 null，不编造', () {
      expect(PlayRouteRecord.fromFields({'id': 'x'}), isNull);
      expect(PlayRouteRecord.fromFields(null), isNull);
    });

    test('历史自动入架带线路进书架卡', () {
      final item = HistoryShelfSync.itemFromHistory({
        'id': 'actress:work:292MY-997',
        'title': '292MY-997',
        'kind': 'video',
        'source': 'actress:local:292MY-997',
        'playRouteOrigin': 'local',
        'playRouteId': 'local-0',
        'playRouteLabel': '女优库',
      });
      expect(item, isNotNull);
      expect(item!.playRouteOrigin, 'local');
      expect(item.playRouteId, 'local-0');
      expect(item.playRouteLabel, '女优库');
    });
  });

  group('挑保存线路不串来源', () {
    final candidates = [
      PlayRouteRecord.of(routeId: 'local-0', label: '女优库'),
      PlayRouteRecord.of(routeId: 'cloud-pan115', label: '115网盘'),
      PlayRouteRecord.of(routeId: 'dart-av01', label: 'AV01'),
      PlayRouteRecord.of(routeId: 'dart-123av', label: '123AV'),
    ];

    test('原线路在场认原线路（网盘存的回网盘）', () {
      expect(
        pickSavedPlayRouteIndex(
          candidates,
          PlayRouteRecord.of(routeId: 'cloud-pan115'),
        ),
        1,
      );
    });

    test('D31 原线路不在不串站（在线存的 AV01 没了不退 123AV）', () {
      final withoutAv01 = [candidates[0], candidates[1], candidates[3]];
      expect(
        pickSavedPlayRouteIndex(
          withoutAv01,
          PlayRouteRecord.of(routeId: 'dart-av01', label: 'AV01'),
        ),
        -1,
      );
    });

    test('D31 同站换形态可退（py-av01 认 AV01 同站）', () {
      expect(
        pickSavedPlayRouteIndex(
          [
            candidates[0],
            PlayRouteRecord.of(routeId: 'py-av01', label: 'AV01'),
            candidates[3],
          ],
          PlayRouteRecord.of(routeId: 'dart-av01', label: 'AV01'),
        ),
        1,
      );
    });

    test('D31 网盘只退同家（115 没了不退 PikPak）', () {
      expect(
        pickSavedPlayRouteIndex(
          [
            PlayRouteRecord.of(routeId: 'cloud-pikpak', label: 'PikPak网盘'),
          ],
          PlayRouteRecord.of(routeId: 'cloud-pan115', label: '115网盘'),
        ),
        -1,
      );
      expect(
        pickSavedPlayRouteIndex(
          [
            PlayRouteRecord.of(routeId: 'cloud-pikpak', label: 'PikPak网盘'),
            PlayRouteRecord.of(routeId: 'pan115-magnet', label: '115网盘'),
          ],
          PlayRouteRecord.of(routeId: 'cloud-pan115', label: '115网盘'),
        ),
        1,
      );
    });

    test('同来源一条都没有回 -1，不跨来源串', () {
      expect(
        pickSavedPlayRouteIndex([
          candidates[2],
          candidates[3],
        ], PlayRouteRecord.of(routeId: 'cloud-pan115')),
        -1,
      );
      expect(pickSavedPlayRouteIndex(candidates, null), -1);
    });
  });

  group('影视站线路续播兜底', () {
    final episodes = [
      Chapter(itemId: '线路A\u0001a1', title: '线路A-第1集', volumeName: ''),
      Chapter(itemId: '线路A\u0001a2', title: '线路A-第2集', volumeName: ''),
      Chapter(itemId: '线路B\u0001b1', title: '线路B-第1集', volumeName: ''),
      Chapter(itemId: '线路B\u0001b2', title: '线路B-第2集', volumeName: ''),
    ];

    test('集 id 对不上时按保存线路+集名找，不串到别线路同名集', () {
      final index = resumeEpisodeIndexForSavedRoute(
        episodes: episodes,
        saved: PlayRouteRecord.of(routeId: '线路B', source: 'somesite'),
        savedEpisodeTitle: '线路B-第2集',
        savedEpisodeIndex: 1,
      );
      expect(index, 3);
    });

    test('保存线路不在集表回 null', () {
      expect(
        resumeEpisodeIndexForSavedRoute(
          episodes: episodes,
          saved: PlayRouteRecord.of(routeId: '线路C', source: 'somesite'),
          savedEpisodeTitle: '第1集',
        ),
        isNull,
      );
    });

    test('集 id 线路名提取：flag 与演员库线路池 id 都认', () {
      expect(playRouteIdOfEpisodeItemId('线路A\u0001a1'), '线路A');
      expect(playRouteIdOfEpisodeItemId('local-0'), 'local-0');
      expect(playRouteIdOfEpisodeItemId('cloud-pan115'), 'cloud-pan115');
      expect(playRouteIdOfEpisodeItemId('12345'), '');
    });
  });

  group('详情页线路真实来源标注', () {
    test('网盘显具体网盘名，本地显本地，在线显站点名', () {
      expect(playLineSourceLabel(routeId: 'cloud-pan115'), '115网盘');
      expect(
        playLineSourceLabel(url: 'cloud://pikpak/file1', source: 'cloud'),
        'PikPak网盘',
      );
      expect(playLineSourceLabel(source: 'engine:cloud:guangya'), '光鸭云盘');
      expect(playLineSourceLabel(source: 'telegram:123'), 'TG网盘');
      expect(playLineSourceLabel(routeId: 'local-0', rawLabel: '女优库'), '本地');
      expect(
        playLineSourceLabel(routeId: 'local-1', rawLabel: '女优库 · 线路2'),
        '本地 · 线路2',
      );
      expect(
        playLineSourceLabel(routeId: 'dart-av01', rawLabel: 'AV01'),
        'AV01',
      );
      expect(playLineSourceLabel(routeId: '线路1', source: 'somesite'), '线路1');
      expect(playLineSourceLabel(source: 'somesite'), '在线');
    });

    test('不串标：网盘线不标在线，在线线不标网盘', () {
      expect(
        playLineSourceLabel(routeId: 'cloud-pan115', rawLabel: '在线播放'),
        '115网盘',
      );
      expect(
        playLineSourceLabel(routeId: 'dart-123av', rawLabel: '123AV'),
        '123AV',
      );
    });
  });

  group('网盘登录才显示线路', () {
    test('对应网盘未登录不显示，登录了才显示', () {
      expect(
        playLineVisible(routeId: 'cloud-pan115', loggedInProviders: const {}),
        isFalse,
      );
      expect(
        playLineVisible(
          routeId: 'cloud-pan115',
          loggedInProviders: const {'pikpak'},
        ),
        isFalse,
      );
      expect(
        playLineVisible(
          routeId: 'cloud-pan115',
          loggedInProviders: const {'pan115'},
        ),
        isTrue,
      );
      expect(
        playLineVisible(
          url: 'cloud://guangya/f1',
          source: 'cloud',
          loggedInProviders: const {'guangya'},
        ),
        isTrue,
      );
    });

    test('本地与在线线路不受网盘登录影响', () {
      expect(
        playLineVisible(routeId: 'local-0', loggedInProviders: const {}),
        isTrue,
      );
      expect(
        playLineVisible(routeId: 'dart-av01', loggedInProviders: const {}),
        isTrue,
      );
      // 国产原创多只有磁力线：磁力不是网盘线，未登录网盘
      // 也不能把磁力线吃掉；带具体网盘名的仍按网盘判。
      expect(
        playLineVisible(
          routeId: 'magnet-000000f6',
          loggedInProviders: const {},
        ),
        isTrue,
      );
      expect(
        classifyPlayRouteOrigin(routeId: 'magnet-000000f6'),
        PlayRouteOrigin.online,
      );
      expect(
        playLineVisible(routeId: 'pan115-magnet', loggedInProviders: const {}),
        isFalse,
      );
    });
  });

  group('库内直链判定（AV01 定根）', () {
    test('http(s) m3u8/mp4 是直链，磁力与相对地址不是', () {
      expect(
        isDirectPlayUrl('https://cdn.example.test/292my-997/index.m3u8'),
        isTrue,
      );
      expect(isDirectPlayUrl('http://cdn.example.test/a.mp4'), isTrue);
      expect(isDirectPlayUrl('magnet:?xt=urn:btih:abc'), isFalse);
      expect(isDirectPlayUrl('/play/292MY-997'), isFalse);
      expect(isDirectPlayUrl(''), isFalse);
    });
  });

  test('保存实际链接往返，代理地址不落盘原始地址优先', () {
    final record = PlayRouteRecord.of(
      routeId: '线路1',
      label: '线路1',
      source: 'engine:filmsite',
      url: 'http://127.0.0.1:8899/proxy?u=x',
      originalUrl: 'https://cdn.example.com/a/index.m3u8',
      headers: {'Referer': 'https://filmsite.example.com/'},
      episodeId: '线路1\u0001ep1',
    );
    expect(record.url, 'https://cdn.example.com/a/index.m3u8');
    expect(record.hasSavedUrl, isTrue);
    final back = PlayRouteRecord.fromFields(record.toFields())!;
    expect(back.url, record.url);
    expect(back.headers, record.headers);
    expect(back.episodeId, record.episodeId);
    // 只有本地代理地址：不保存（重启失效）。
    final proxyOnly = PlayRouteRecord.of(
      routeId: '线路1',
      url: 'http://localhost:8899/x.m3u8',
    );
    expect(proxyOnly.url, isEmpty);
    expect(proxyOnly.hasSavedUrl, isFalse);
  });

  group('数据库站点来源标记', () {
    test('hsck 显黄色仓库、8k 显 8k影库', () {
      expect(dbPlaySourceDisplayName('hsck'), '黄色仓库');
      expect(dbPlaySourceDisplayName('69ck'), '黄色仓库');
      expect(dbPlaySourceDisplayName('8k影库'), '8k影库');
      expect(dbPlaySourceDisplayName('whos.tv'), "who's");
      expect(dbPlaySourceDisplayName(''), '');
    });
    test('本地线路来源标签原样显不退本地', () {
      expect(
        playLineSourceLabel(routeId: 'local-0', rawLabel: '黄色仓库'),
        '黄色仓库',
      );
      expect(
        playLineSourceLabel(routeId: 'local-1', rawLabel: '8k影库'),
        '8k影库',
      );
      expect(playLineSourceLabel(routeId: 'local-0', rawLabel: '本地'), '本地');
    });
  });
}
// 数据库来源标记（2026-12-21 用户令）：黄色仓库/8k 来源名映射与本地标签不被吃掉，见 play_route_save_test 末尾组。
