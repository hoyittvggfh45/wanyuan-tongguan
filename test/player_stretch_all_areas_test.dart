import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/player_display_preferences.dart';
import 'package:fqapp/widgets/player/display_mode_surface.dart';
import 'package:fqapp/widgets/player/player_video_layout.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlayerDisplayPreferences.modeNotifier.value = PlayerDisplayMode.fit;
  });

  test('拉伸档可立即生效，触控循环完整→铺满→拉伸→完整', () {
    expect(PlayerDisplayMode.fill.appliableNow, isTrue);
    expect(PlayerDisplayPreferences.cycleMode(), PlayerDisplayMode.zoom);
    expect(PlayerDisplayPreferences.cycleMode(), PlayerDisplayMode.fill);
    expect(PlayerDisplayPreferences.cycleMode(), PlayerDisplayMode.fit);
  });

  test('双指外张进拉伸、内收回完整', () {
    expect(PlayerDisplayPreferences.applyPinchStretch(1.3), isTrue);
    expect(
      PlayerDisplayPreferences.modeNotifier.value,
      PlayerDisplayMode.fill,
    );
    expect(PlayerDisplayPreferences.applyPinchStretch(1.3), isFalse);
    expect(PlayerDisplayPreferences.applyPinchStretch(0.7), isTrue);
    expect(PlayerDisplayPreferences.modeNotifier.value, PlayerDisplayMode.fit);
  });

  test('VideoFit.fill 画面矩形恒等于视口（横竖源都拉满）', () {
    for (final source in [const Size(1920, 1080), const Size(1080, 1920)]) {
      final result = PlayerVideoLayout.calculate(
        window: const Size(400, 800),
        insets: EdgeInsets.zero,
        videoSize: source,
        fit: VideoFit.fill,
        fullScreen: true,
      );
      expect(result.video, result.viewport);
    }
  });

  testWidgets('共用画面面拉伸档撑满舞台、完整档保比例', (tester) async {
    Widget app() => const MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 400,
          height: 225,
          child: DisplayModeVideoSurface(
            aspectRatio: 9 / 16,
            child: ColoredBox(
              key: ValueKey('surface-child'),
              color: Colors.red,
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(app());
    var size = tester.getSize(find.byKey(const ValueKey('surface-child')));
    expect(size.width / size.height, closeTo(9 / 16, .01));

    PlayerDisplayPreferences.modeNotifier.value = PlayerDisplayMode.fill;
    await tester.pump();
    size = tester.getSize(find.byKey(const ValueKey('surface-child')));
    expect(size, const Size(400, 225));
  });

  testWidgets('触控画面钮点按循环切档并显当前档', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: DisplayModeCycleButton(
            buttonKey: ValueKey('display-mode-btn'),
          ),
        ),
      ),
    );
    expect(find.text('完整'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('display-mode-btn')));
    await tester.pump();
    expect(find.text('铺满'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('display-mode-btn')));
    await tester.pump();
    expect(find.text('拉伸'), findsOneWidget);
  });
}
