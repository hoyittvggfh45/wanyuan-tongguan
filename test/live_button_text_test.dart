import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/live_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/platform_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 2026-12-14 用户截图：红色主题直播页选中格黄底黄字看不见；
// 「站点」两字加在线路上面电视图标钮上（信息行右侧），悬浮
// + 恢复纯 +。本测试在中国红主题下真渲染直播页，断言选中格
// 字色为深色 onAccent、电视图标钮带「站点」、+ 钮无字。
void main() {
  late StreamController<dynamic> playerEvents;
  var nextPlayerId = 0;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    backgroundNotifier.value = const AppBackground(id: 'china_red');
    playerEvents = StreamController<dynamic>.broadcast();
    PlatformChannels.invoke = (channel, method, args) async {
      if (method == 'create') {
        final id = ++nextPlayerId;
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
    livePlatformsFetcherForTest = (_) async => const [
      LivePlatform(id: 'p1', name: '央视卫视', count: 2),
    ];
    liveChannelsFetcherForTest = (_, _) async => [
      LiveChannel(
        title: '综合频道',
        url: 'https://example.test/one.m3u8',
        urls: const [
          'https://example.test/one.m3u8',
          'https://example.test/one-alt.m3u8',
        ],
        group: '央视卫视',
        sourceId: 'xiuguo',
        number: '001',
      ),
      LiveChannel(
        title: '新闻频道',
        url: 'https://example.test/two.m3u8',
        group: '央视卫视',
        sourceId: 'xiuguo',
        number: '002',
      ),
    ];
  });

  tearDown(() async {
    backgroundNotifier.value = const AppBackground(id: 'default');
    livePlatformsFetcherForTest = null;
    liveChannelsFetcherForTest = null;
    await playerEvents.close();
    PlatformChannels.invoke = null;
    PlatformChannels.events = null;
  });

  Future<bool> pumpUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 120; i++) {
      if (finder.evaluate().isNotEmpty) return true;
      await tester.pump(const Duration(milliseconds: 100));
    }
    return finder.evaluate().isNotEmpty;
  }

  testWidgets('中国红主题：选中格深色字、站点按钮带字', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: LivePage()));
    expect(
      await pumpUntil(tester, find.byKey(const ValueKey('live-channel-0'))),
      true,
    );
    await tester.pump(const Duration(milliseconds: 200));

    final palette = activeBackgroundPalette()!;
    // 选中频道格（正在播的综合频道）字色 = onAccent 深色，
    // 不是与黄底同色的 accent 金黄。
    final selectedText = tester.widget<Text>(find.text('综合频道').last);
    expect(selectedText.style?.color, palette.onAccent);
    expect(selectedText.style?.color, isNot(palette.accent));
    // 选中分组格同理（线路格与分组/频道共用 _gridCellText）。
    final groupText = tester.widget<Text>(find.text('央视卫视'));
    expect(groupText.style?.color, palette.onAccent);
    // 未选中频道仍是浅色正文。
    final idleText = tester.widget<Text>(find.text('新闻频道'));
    expect(idleText.style?.color, palette.muted);

    // 「站点」两字在信息行右侧电视图标钮上，图标与字都在。
    final sourceButton = find.byKey(const ValueKey('live-source-button'));
    expect(sourceButton, findsOneWidget);
    expect(
      find.descendant(of: sourceButton, matching: find.text('站点')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: sourceButton,
        matching: find.byIcon(Icons.tv_rounded),
      ),
      findsOneWidget,
    );
    // 刷剧直播与「站点」平铺一排（2026-12-18 23:15 用户
    // 截图令：不好看，刷剧看看能不能和站点平铺一排）：
    // 同排同高同宽，刷剧在站点左侧、间隔 8，不再下方小钮。
    final shuajuButton = find.byKey(const ValueKey('live-shuaju-button'));
    expect(shuajuButton, findsOneWidget);
    expect(
      find.descendant(of: shuajuButton, matching: find.text('刷剧直播')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: shuajuButton,
        matching: find.byIcon(Icons.swipe_vertical_rounded),
      ),
      findsOneWidget,
    );
    final sourceRect = tester.getRect(sourceButton);
    final shuajuRect = tester.getRect(shuajuButton);
    expect(shuajuRect.top, closeTo(sourceRect.top, 1));
    expect(shuajuRect.bottom, closeTo(sourceRect.bottom, 1));
    expect(shuajuRect.height, closeTo(sourceRect.height, 1));
    expect(shuajuRect.width, closeTo(sourceRect.width, 1));
    expect(shuajuRect.right, closeTo(sourceRect.left - 8, 1));
    // 悬浮 + 恢复纯 +：只有图标、没有「站点」字。
    final addButton = find.byKey(const ValueKey('live-import-add'));
    expect(addButton, findsOneWidget);
    expect(
      find.descendant(of: addButton, matching: find.byIcon(Icons.add)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: addButton, matching: find.text('站点')),
      findsNothing,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 31));
  });
}
