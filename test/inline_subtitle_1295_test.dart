// 网盘刮削/演员库详情内嵌播放器字幕层（12.95 重构版批）：
// 内嵌面此前零字幕接线，自动搜挂的字幕无处渲染。钉死：
// mountedSubtitle 有当前 cue 时内嵌面显示，总开关关时不显示；
// 首帧前（启动转圈）不显示，启动播放不先挂字幕。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_inline_player.dart';
import 'package:fqapp/services/player_menu_preferences.dart';
import 'package:fqapp/services/subtitle_online.dart';

import 'support/controlled_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    mountedSubtitle.value = null;
    PlayerMenuPreferences.subtitleVisible.value = true;
  });

  testWidgets('内嵌面渲染已挂字幕 cue，总开关关不渲染', (tester) async {
    AutoSubtitle.enabled.value = false; // 不触发真网搜挂
    mountedSubtitle.value = const MountedSubtitle(
      name: 'TEST-001',
      cues: [
        SubtitleCue(Duration.zero, Duration(seconds: 5), '字幕测试行'),
      ],
    );
    AutoSubtitle.noteMountedForTitle('TEST-001');
    late ControlledNativePlayer player;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 800,
            height: 450,
            child: ActressInlinePlayer(
              url: 'https://example.invalid/a.mp4',
              title: 'TEST-001',
              playerFactory: () => player = ControlledNativePlayer(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    // 首帧还没出来（启动转圈）：字幕不先挂上黑屏。
    expect(find.text('字幕测试行'), findsNothing);
    player.emitFirstFrame();
    await tester.pump();
    expect(find.text('字幕测试行'), findsOneWidget);

    PlayerMenuPreferences.subtitleVisible.value = false;
    await tester.pump();
    expect(find.text('字幕测试行'), findsNothing);
  });
}
