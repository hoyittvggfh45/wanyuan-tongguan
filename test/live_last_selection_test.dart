import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/live_page.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/live_store.dart';
import 'package:fqapp/services/live_subscriptions.dart';
import 'package:fqapp/services/midnight_gate.dart';
import 'package:fqapp/services/platform_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 直播记忆播放（2026-12-27 用户令「直播源要记忆播放，
/// 上一次打开那个直播源下次自动记忆那个直播源」）：
/// ① 存储层：上次选择落盘/读回/删源清记忆，频道多路对位；
/// ② 进页恢复记着的平台源+分组+频道（主播改名靠 token
/// 对）+线路起播，不落默认源第一条；
/// ③ 进页恢复记着的导入源清单频道；
/// ④ 用户点选频道写记忆；默认源自动起播不写；
/// ⑤ 记着的频道这次不在表里（下播）先播第一条出画，
/// 记忆不被顶掉。
void main() {
  late StreamController<dynamic> playerEvents;
  var nextPlayerId = 0;
  final createdUrls = <String>[];
  final fetchedSources = <String>[];

  LiveChannel channel(
    String title, {
    String group = '分组二',
    String sourceId = 'maiyoux',
    String token = '',
    List<String>? urls,
  }) => LiveChannel(
    title: title,
    url: urls?.first ?? 'https://live.example/$title.m3u8',
    urls: urls,
    group: group,
    sourceId: sourceId,
    token: token,
  );

  setUp(() async {
    LiveSources.sqlSources = const [
      LiveSource(
        id: 'xiuguo',
        name: '秀果',
        description: '',
        protocol: LiveProtocol.pingtai,
        endpoints: ['http://api.example/xcdsw'],
        adult: true,
      ),
      LiveSource(
        id: 'maiyoux',
        name: '欲火聚合',
        description: '',
        protocol: LiveProtocol.pingtai,
        endpoints: ['http://api.example/mf'],
        adult: true,
      ),
    ];
    LiveSubscriptionStore.instance.resetForTest();
    MidnightGate.resetForTest();
    createdUrls.clear();
    fetchedSources.clear();
    nextPlayerId = 0;
    playerEvents = StreamController<dynamic>.broadcast();
    PlatformChannels.invoke = (channelName, method, args) async {
      if (method == 'create') {
        final id = ++nextPlayerId;
        final map = args as Map<dynamic, dynamic>?;
        createdUrls.add('${map?['cdnUrl'] ?? ''}');
        scheduleMicrotask(() {
          playerEvents.add({'playerId': id, 'type': 'created', 'value': 1});
          playerEvents.add({
            'playerId': id,
            'type': 'videoSize',
            'width': 1280,
            'height': 720,
          });
          playerEvents.add({'playerId': id, 'type': 'firstFrame'});
        });
        return <String, dynamic>{'playerId': id};
      }
      return null;
    };
    PlatformChannels.events = (_) => playerEvents.stream;
    livePlatformsFetcherForTest = (source) async {
      fetchedSources.add(source.id);
      return const [
        LivePlatform(id: 'p1', name: '分组一', count: 1),
        LivePlatform(id: 'p2', name: '分组二', count: 2),
      ];
    };
    liveChannelsFetcherForTest = (source, platform) async {
      if (platform.id == 'p1') {
        return [
          channel(
            '甲台',
            group: '分组一',
            sourceId: source.id,
            urls: ['https://live.example/a.m3u8'],
          ),
        ];
      }
      return [
        channel(
          '主播乙改名后',
          sourceId: source.id,
          token: 'tok-b',
          urls: [
            'https://live.example/b-line1.m3u8',
            'https://live.example/b-line2.m3u8',
          ],
        ),
        channel(
          '丙台',
          sourceId: source.id,
          urls: ['https://live.example/c.m3u8'],
        ),
      ];
    };
  });

  tearDown(() async {
    LiveSources.sqlSources = <LiveSource>[];
    livePlatformsFetcherForTest = null;
    liveChannelsFetcherForTest = null;
    await playerEvents.close();
  });

  Future<void> pumpLive(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: LivePage()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
  }

  Future<void> drain(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 31));
  }

  String lastSelectionJson(LiveLastSelection selection) =>
      jsonEncode(selection.toJson());

  test('存储层：落盘读回、频道多路对位、删源清记忆', () async {
    SharedPreferences.setMockInitialValues({});
    const selection = LiveLastSelection(
      sourceId: 'maiyoux',
      groupId: 'p2',
      channelKey: 'maiyoux\u0000分组二\u0000主播乙',
      channelTitle: '主播乙',
      channelGroup: '分组二',
      channelToken: 'tok-b',
      channelUrl: 'https://live.example/old.m3u8',
      route: 1,
    );
    await LiveStore.instance.saveLastSelection(selection);
    final read = await LiveStore.instance.loadLastSelection();
    expect(read?.sourceId, 'maiyoux');
    expect(read?.groupId, 'p2');
    expect(read?.route, 1);

    final channels = [
      channel('别人', token: 'tok-x'),
      // 改名+换地址，只剩 token 对得上。
      channel('主播乙改名后', token: 'tok-b', urls: ['https://x/new.m3u8']),
    ];
    expect(selection.matchIndex(channels), 1);
    // token 也没了时按标题+分组对。
    const byTitle = LiveLastSelection(
      sourceId: 'maiyoux',
      channelTitle: '同名台',
      channelGroup: '分组二',
    );
    expect(
      byTitle.matchIndex([
        channel('同名台', group: '分组一'),
        channel('同名台', group: '分组二'),
      ]),
      1,
    );
    expect(byTitle.matchIndex([channel('不在表里')]), -1);

    // 收藏起播记频道自己的源与分组。
    final fromFav = LiveLastSelection.forPlayback(
      sourceId: 'xiuguo',
      groupId: '',
      channel: channel('收藏台', group: '央视', sourceId: 'm3u:sub9'),
      fromFavourites: true,
    );
    expect(fromFav.sourceId, 'm3u:sub9');
    expect(fromFav.groupId, '央视');

    await LiveStore.instance.clearLastSelectionIfSource('xiuguo');
    expect((await LiveStore.instance.loadLastSelection())?.sourceId, 'maiyoux');
    await LiveStore.instance.clearLastSelectionIfSource('maiyoux');
    expect(await LiveStore.instance.loadLastSelection(), isNull);
  });

  testWidgets('进页恢复记着的源+分组+频道+线路起播', (tester) async {
    SharedPreferences.setMockInitialValues({
      'adultContentEnabled': true,
      LiveStore.lastSelectionPrefsKey: lastSelectionJson(
        const LiveLastSelection(
          sourceId: 'maiyoux',
          groupId: 'p2',
          channelTitle: '主播乙',
          channelGroup: '分组二',
          channelToken: 'tok-b',
          route: 1,
        ),
      ),
    });
    await pumpLive(tester);

    // 首源是记着的欲火聚合，不是默认秀果；起播的是记着的
    // 频道（改名后靠 token 对上）的线路 2。
    expect(fetchedSources.first, 'maiyoux');
    expect(createdUrls, contains('https://live.example/b-line2.m3u8'));
    expect(find.text('主播乙改名后'), findsWidgets);
    final prefs = await SharedPreferences.getInstance();
    final saved = LiveLastSelection.fromJson(
      jsonDecode(prefs.getString(LiveStore.lastSelectionPrefsKey)!),
    );
    expect(saved?.sourceId, 'maiyoux');
    expect(saved?.groupId, 'p2');
    expect(saved?.route, 1);
    await drain(tester);
  });

  testWidgets('进页恢复记着的导入源清单频道', (tester) async {
    SharedPreferences.setMockInitialValues({
      'adultContentEnabled': true,
      'juhe_live_subscriptions': jsonEncode([
        {
          'id': 'sub1',
          'name': '我的导入源',
          'kind': 'file',
          'content':
              '#EXTM3U\n'
              '#EXTINF:-1 group-title="新闻",新闻一台\n'
              'https://live.example/news1.m3u8\n'
              '#EXTINF:-1 group-title="新闻",新闻二台\n'
              'https://live.example/news2.m3u8\n',
          'channelCount': 2,
        },
      ]),
      LiveStore.lastSelectionPrefsKey: lastSelectionJson(
        const LiveLastSelection(
          sourceId: 'm3u:sub1',
          channelTitle: '新闻二台',
          channelGroup: '新闻',
          channelUrl: 'https://live.example/news2.m3u8',
        ),
      ),
    });
    await pumpLive(tester);

    expect(createdUrls, contains('https://live.example/news2.m3u8'));
    expect(find.text('新闻二台'), findsWidgets);
    await drain(tester);
  });

  testWidgets('用户点选频道写记忆，默认源自动起播不写', (tester) async {
    SharedPreferences.setMockInitialValues({'adultContentEnabled': true});
    await pumpLive(tester);

    // 没记过：默认源秀果第一分组第一条自动起播，不写记忆。
    expect(fetchedSources.first, 'xiuguo');
    var prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(LiveStore.lastSelectionPrefsKey), isNull);

    // 切到分组二再点丙台：源+分组+频道落盘。
    await tester.tap(find.byKey(const ValueKey('live-group-p2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('live-channel-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();

    prefs = await SharedPreferences.getInstance();
    final saved = LiveLastSelection.fromJson(
      jsonDecode(prefs.getString(LiveStore.lastSelectionPrefsKey)!),
    );
    expect(saved?.sourceId, 'xiuguo');
    expect(saved?.groupId, 'p2');
    expect(saved?.channelTitle, '丙台');
    await drain(tester);
  });

  testWidgets('记着的频道下播不在表里：先播第一条，记忆不被顶掉', (tester) async {
    SharedPreferences.setMockInitialValues({
      'adultContentEnabled': true,
      LiveStore.lastSelectionPrefsKey: lastSelectionJson(
        const LiveLastSelection(
          sourceId: 'maiyoux',
          groupId: 'p2',
          channelTitle: '已下播主播',
          channelGroup: '分组二',
          channelToken: 'tok-gone',
        ),
      ),
    });
    await pumpLive(tester);

    expect(fetchedSources.first, 'maiyoux');
    expect(createdUrls, contains('https://live.example/b-line1.m3u8'));
    final prefs = await SharedPreferences.getInstance();
    final saved = LiveLastSelection.fromJson(
      jsonDecode(prefs.getString(LiveStore.lastSelectionPrefsKey)!),
    );
    expect(saved?.channelToken, 'tok-gone');
    expect(saved?.channelTitle, '已下播主播');
    await drain(tester);
  });
}
