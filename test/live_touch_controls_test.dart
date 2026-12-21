import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/live_page.dart';
import 'package:fqapp/services/live_epg.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/platform_channel.dart';
import 'package:fqapp/widgets/live_video_surface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 直播触控层（用户 2026-12-15 截图令「直播是这么点大，
/// 把直播加上这些触控按钮」，指点播详情页那套）：
/// ① 内嵌画面叠触控层：顶栏收藏/睡眠/旋转/全屏，中央
/// 上一频道/播放暂停/下一频道，底栏倍速/线路/静音/铺满/
/// 刷新/全屏，个个接真功能；
/// ② 点画面显隐触控层（不再一点就进全屏），3 秒自动隐藏，
/// 暂停时常显；
/// ③ 竖屏流舞台加高放大画面，铺满档等比裁剪不拉伸。
void main() {
  late StreamController<dynamic> playerEvents;
  var nextPlayerId = 0;
  final createdUrls = <String>[];
  final calls = <String>[];
  var videoWidth = 720;
  var videoHeight = 1280;

  setUp(() async {
    LiveSources.sqlSources = const [
      LiveSource(
        id: 'xiuguo',
        name: '秀果',
        description: '主播直播 · 实时开播',
        protocol: LiveProtocol.pingtai,
        endpoints: ['http://api.vipmisss.com:81/xcdsw'],
        adult: true,
      ),
    ];
    SharedPreferences.setMockInitialValues({});
    createdUrls.clear();
    calls.clear();
    nextPlayerId = 0;
    videoWidth = 720;
    videoHeight = 1280;
    playerEvents = StreamController<dynamic>.broadcast();
    PlatformChannels.invoke = (channel, method, args) async {
      calls.add(method);
      if (method == 'create') {
        final id = ++nextPlayerId;
        final map = args as Map<dynamic, dynamic>?;
        createdUrls.add('${map?['cdnUrl'] ?? ''}');
        scheduleMicrotask(() {
          playerEvents.add({'playerId': id, 'type': 'created', 'value': 1});
          playerEvents.add({
            'playerId': id,
            'type': 'videoSize',
            'width': videoWidth,
            'height': videoHeight,
          });
          playerEvents.add({'playerId': id, 'type': 'firstFrame'});
        });
        return <String, dynamic>{'playerId': id};
      }
      return null;
    };
    PlatformChannels.events = (_) => playerEvents.stream;
    livePlatformsFetcherForTest = (_) async => const [
      LivePlatform(id: 'p1', name: '测试分组', count: 2),
    ];
    liveEpgLoaderForTest = (_) async => LiveEpgGuide.empty;
    liveChannelsFetcherForTest = (_, _) async => [
      LiveChannel(
        title: '频道一',
        url: 'https://example.test/one.m3u8',
        urls: const [
          'https://example.test/one.m3u8',
          'https://example.test/one-alt.m3u8',
        ],
        group: '测试分组',
        sourceId: 'xiuguo',
        number: '001',
      ),
      LiveChannel(
        title: '频道二',
        url: 'https://example.test/two.m3u8',
        group: '测试分组',
        sourceId: 'xiuguo',
        number: '002',
      ),
    ];
  });

  tearDown(() async {
    LiveSources.sqlSources = <LiveSource>[];
    livePlatformsFetcherForTest = null;
    liveChannelsFetcherForTest = null;
    liveEpgLoaderForTest = null;
    await playerEvents.close();
    PlatformChannels.invoke = null;
    PlatformChannels.events = null;
  });

  Future<void> pumpLive(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: LivePage()));
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (find
          .byKey(const ValueKey('live-touch-controls'))
          .evaluate()
          .isNotEmpty) {
        return;
      }
    }
  }

  Future<void> drain(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 31));
  }

  testWidgets('触控层按钮齐全，竖屏流舞台加高', (tester) async {
    await pumpLive(tester);
    for (final key in const [
      'live-control-favourite',
      'live-sleep-timer',
      'live-control-rotate',
      'live-control-prev',
      'live-control-play',
      'live-control-next',
      'live-control-rate',
      'live-control-route',
      'live-control-mute',
      'live-control-fill',
      'live-control-refresh',
      'live-control-fullscreen',
    ]) {
      expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
    }
    // 全屏只留底栏一个，顶栏那个删除（2026-12-21 用户令）。
    expect(
      find.byKey(const ValueKey('live-control-fullscreen-top')),
      findsNothing,
    );
    expect(find.text('1.0x'), findsOneWidget);
    expect(find.text('线路 1/2'), findsOneWidget);
    // 竖屏流（720x1280）舞台不再恒 16:9：宽 390 时高应
    // 明显大于 390*9/16=219（加高到 390/0.85≈459）。
    final stage = tester.getSize(find.byKey(const ValueKey('live-stage')));
    expect(stage.height, greaterThan(400));
    await drain(tester);
  });

  testWidgets('点画面显隐触控层，3 秒自动隐藏，暂停常显', (tester) async {
    await pumpLive(tester);
    // 起播后 3 秒无操作自动隐藏，只留频道名小字。
    await tester.pump(const Duration(seconds: 4));
    expect(find.byKey(const ValueKey('live-touch-controls')), findsNothing);
    // 点画面唤回（不再一点进全屏；避开中央播放钮点左上空处）。
    final stageTopLeft = tester.getTopLeft(
      find.byKey(const ValueKey('live-stage')),
    );
    final blank = stageTopLeft + const Offset(24, 120);
    await tester.tapAt(blank);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('live-touch-controls')), findsOneWidget);
    // 再点隐藏。
    await tester.tapAt(blank);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('live-touch-controls')), findsNothing);
    // 唤回后点暂停：触控层常显不自动隐藏。
    await tester.tapAt(blank);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('live-control-play')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, contains('pause'));
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('live-touch-controls')), findsOneWidget);
    await drain(tester);
  });

  testWidgets('下一频道/静音/铺满/倍速都接真功能', (tester) async {
    await pumpLive(tester);
    await tester.tap(find.byKey(const ValueKey('live-control-next')));
    await tester.pump(const Duration(milliseconds: 600));
    expect(createdUrls.last, contains('two.m3u8'));

    await tester.tap(find.byKey(const ValueKey('live-control-mute')));
    await tester.pump(const Duration(milliseconds: 200));
    expect(calls, contains('setVolume'));

    await tester.tap(find.byKey(const ValueKey('live-control-fill')));
    await tester.pump(const Duration(milliseconds: 200));
    final surface = tester.widget<LiveVideoSurface>(
      find.byType(LiveVideoSurface).first,
    );
    expect(surface.fill, isTrue);

    await tester.tap(find.byKey(const ValueKey('live-control-rate')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(
      find.byKey(const ValueKey('live-inline-rate-1.5')),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const ValueKey('live-inline-rate-1.5')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, contains('setRate'));
    expect(find.text('1.5x'), findsOneWidget);
    await drain(tester);
  });

  test('舞台比例与铺满尺寸口径', () {
    expect(liveStageAspectRatio(0), 16 / 9);
    expect(liveStageAspectRatio(16 / 9), 16 / 9);
    expect(liveStageAspectRatio(21 / 9), 16 / 9);
    expect(liveStageAspectRatio(9 / 16), 0.85);
    expect(liveStageAspectRatio(1), 1);
    // cover：竖屏流填横舞台，宽齐平、高超出裁剪，比例不变。
    final cover = liveCoverSize(const Size(390, 219), 9 / 16);
    expect(cover.width, 390);
    expect(cover.width / cover.height, closeTo(9 / 16, 0.001));
    expect(cover.height, greaterThan(219));
    // 横屏流填竖舞台，高齐平、宽超出。
    final cover2 = liveCoverSize(const Size(390, 459), 16 / 9);
    expect(cover2.height, closeTo(459, 0.001));
    expect(cover2.width, greaterThan(390));
  });
}
