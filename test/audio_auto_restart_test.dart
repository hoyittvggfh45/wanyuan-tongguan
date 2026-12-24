import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/hot_update.dart';
import 'package:fqapp/services/listening_session.dart';
import 'package:fqapp/services/preview_player_budget.dart';

/// 听书听着听着软件自动重启回归（用户 2026-12-24 20:46 报）。
///
/// 定根：纯音频此前明确不压制预览，听书页盖住首页后 8 个预览
/// 解码器仍在后台解码；热补丁又每分钟轮询、后台下载 19MB
/// bundle 并弹窗重启。两者叠加把进程推过查杀线，进程被杀后
/// 听书前台服务把软件拉起，看着就是自动重启。修复：听书在播
/// 预览名额全收回；听书在播不查不下补丁、不弹重启框，停下后
/// 补查补弹。
void main() {
  setUp(() {
    PreviewPlayerBudget.instance.resetForTest();
    ListeningSession.instance.clear();
    HotUpdateService.instance.state.value = const HotUpdateState();
  });

  tearDown(() {
    PreviewPlayerBudget.instance.resetForTest();
    ListeningSession.instance.clear();
    HotUpdateService.instance.state.value = const HotUpdateState();
  });

  test('listening playback revokes all preview slots until it stops', () {
    final budget = PreviewPlayerBudget.instance;
    expect(budget.coverCap, greaterThan(0));
    expect(budget.filmStripCap, greaterThan(0));

    final player = Object();
    budget.listeningStarted(player);
    expect(budget.listeningActive.value, 1);
    expect(budget.coverCap, 0);
    expect(budget.filmStripCap, 0);

    // 同一播放器重复登记不重复计数（create 与 play 两路都会报）。
    budget.listeningStarted(player);
    expect(budget.listeningActive.value, 1);

    budget.listeningStopped(player);
    expect(budget.listeningActive.value, 0);
    expect(budget.coverCap, greaterThan(0));
  });

  testWidgets('hot patch restart prompt never interrupts listening', (
    tester,
  ) async {
    ListeningSession.instance.update(
      bookId: 'book',
      chapterId: '1',
      chapterTitle: '第一章',
      position: const Duration(seconds: 10),
      duration: const Duration(minutes: 5),
      playing: true,
    );
    HotUpdateService.instance.state.value = const HotUpdateState(
      phase: HotUpdatePhase.restartRequired,
      currentPatch: 80,
      nextPatch: 81,
      nextTargetVersionCode: 202612154,
    );
    expect(HotUpdateService.instance.needsRestartPrompt, isTrue);

    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final restarted = await HotUpdateService.instance.promptRestartIfNeeded(
      ctx,
    );
    await tester.pump();
    expect(restarted, isFalse);
    expect(find.text('热更新已自动下载'), findsNothing);
    // 没弹过不记已弹：听书停下后还能补弹。
    expect(HotUpdateService.instance.needsRestartPrompt, isTrue);
  });
}
