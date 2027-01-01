import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/hot_update.dart';
import 'package:fqapp/services/listening_restore.dart';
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
///
/// 2026-12-25 二报仍重启返回首页：防护口径认 playing 不认
/// 会话，换章/缓冲/暂停间隙 playing 短暂变 false，预览整批
/// 回潮、补丁与站点库更新照跑；进程真被杀后冷启动一律回
/// 首页。修复：防护改认会话 active、听书播放器整个生命周期
/// 压预览、站点库更新同样延后、在播落恢复标记冷启动自动
/// 回听书页续播。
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

  test('paused listening session still blocks hot patch prompt', () async {
    // 换章/缓冲/暂停间隙 playing=false 但会话还在：旧口径这
    // 一瞬就弹重启框/放开下载，正是二报仍重启的漏口。
    ListeningSession.instance.update(
      bookId: 'book',
      chapterId: '1',
      chapterTitle: '第一章',
      position: const Duration(seconds: 10),
      duration: const Duration(minutes: 5),
      playing: false,
    );
    expect(ListeningSession.instance.playing, isFalse);
    expect(ListeningSession.instance.active, isTrue);
    HotUpdateService.instance.state.value = const HotUpdateState(
      phase: HotUpdatePhase.restartRequired,
      currentPatch: 81,
      nextPatch: 82,
      nextTargetVersionCode: 202612154,
    );
    expect(HotUpdateService.instance.needsRestartPrompt, isTrue);
  });

  test('restore marker auto-restores only fresh same-book deaths', () {
    const now = 1000000000000;
    ListeningRestoreMarker marker({int ageMs = 60000, int? restoredAgeMs}) =>
        ListeningRestoreMarker(
          bookId: 'book',
          atMs: now - ageMs,
          restoredAtMs: restoredAgeMs == null ? null : now - restoredAgeMs,
        );
    // 在播被杀、冷启动紧接着回来：自动回听书页。
    expect(
      shouldAutoRestoreListening(marker(), recentBookId: 'book', nowMs: now),
      isTrue,
    );
    // 没标记（正常暂停/关闭已清）不恢复。
    expect(
      shouldAutoRestoreListening(null, recentBookId: 'book', nowMs: now),
      isFalse,
    );
    // 书对不上不恢复。
    expect(
      shouldAutoRestoreListening(marker(), recentBookId: 'other', nowMs: now),
      isFalse,
    );
    // 切桌面后心跳被冻结、听了几小时才重新打开：标记虽旧
    // 仍在 6 小时窗内，照常自动回听书页（问题一）。
    expect(
      shouldAutoRestoreListening(
        marker(ageMs: const Duration(hours: 3).inMilliseconds),
        recentBookId: 'book',
        nowMs: now,
      ),
      isTrue,
    );
    // 标记太旧（隔天打开）不自动开页。
    expect(
      shouldAutoRestoreListening(
        marker(ageMs: const Duration(hours: 7).inMilliseconds),
        recentBookId: 'book',
        nowMs: now,
      ),
      isFalse,
    );
    // 恢复后没听满 2 分钟就又死（开页就崩）：防循环只亮胶囊。
    expect(
      shouldAutoRestoreListening(
        marker(
          ageMs: const Duration(minutes: 4).inMilliseconds,
          restoredAgeMs: const Duration(minutes: 5).inMilliseconds,
        ),
        recentBookId: 'book',
        nowMs: now,
      ),
      isFalse,
    );
    // 恢复后真听了几分钟再被杀：不是崩溃循环，照常自动回
    // 听书页（旧口径 15 分钟内一律挡，用户听一段时间被杀
    // 回来再听一段时间又被杀就只剩首页，三报）。
    expect(
      shouldAutoRestoreListening(
        marker(restoredAgeMs: const Duration(minutes: 5).inMilliseconds),
        recentBookId: 'book',
        nowMs: now,
      ),
      isTrue,
    );
    // 上次恢复已是半小时前、这次又在播被杀：照常恢复。
    expect(
      shouldAutoRestoreListening(
        marker(restoredAgeMs: const Duration(minutes: 30).inMilliseconds),
        recentBookId: 'book',
        nowMs: now,
      ),
      isTrue,
    );
  });

  test('restore marker json round-trips and rejects junk', () {
    const marker = ListeningRestoreMarker(
      bookId: 'book',
      atMs: 123,
      restoredAtMs: 456,
    );
    final parsed = ListeningRestoreMarker.parse(
      '{"bookId":"book","atMs":123,"restoredAtMs":456}',
    );
    expect(parsed?.bookId, marker.bookId);
    expect(parsed?.atMs, marker.atMs);
    expect(parsed?.restoredAtMs, marker.restoredAtMs);
    expect(ListeningRestoreMarker.parse(null), isNull);
    expect(ListeningRestoreMarker.parse(''), isNull);
    expect(ListeningRestoreMarker.parse('not json'), isNull);
    expect(ListeningRestoreMarker.parse('{"bookId":"","atMs":1}'), isNull);
  });

  test('chapter switch gap keeps previews suppressed by session', () {
    // 换章：旧播放器 dispose、新播放器取流数秒后才 create，
    // 按播放器计数 listeningActive 间隙掉 0，首页预览整批
    // 回潮重建解码器，听一章回潮一次（三报听一段时间重启）。
    final budget = PreviewPlayerBudget.instance;
    ListeningSession.instance.begin('book');
    expect(ListeningSession.instance.active, isTrue);
    expect(budget.listeningActive.value, 1);
    expect(budget.coverCap, 0);
    expect(budget.filmStripCap, 0);

    final oldPlayer = Object();
    budget.listeningStarted(oldPlayer);
    budget.listeningStopped(oldPlayer);
    // 间隙：没有播放器在册，会话还在，名额仍全收回。
    expect(budget.listeningActive.value, 1);
    expect(budget.coverCap, 0);

    ListeningSession.instance.clear();
    expect(budget.listeningActive.value, 0);
    expect(budget.coverCap, greaterThan(0));
  });

  test('session begin registers before first chapter loads', () {
    expect(ListeningSession.instance.active, isFalse);
    ListeningSession.instance.begin('book');
    expect(ListeningSession.instance.active, isTrue);
    expect(ListeningSession.instance.playing, isFalse);
    // 听视频页退出只清自己的会话，不误清小说听书。
    ListeningSession.instance.clearIfBook('listen-mode:剧');
    expect(ListeningSession.instance.active, isTrue);
    ListeningSession.instance.clearIfBook('book');
    expect(ListeningSession.instance.active, isFalse);
  });

  test('resume brings listening page back only while playing', () {
    // 问题一：听书时返回桌面，听着听着重新打开进首页。
    // 切走时听书页是当前页：回来必须还是听书页。
    expect(
      shouldRestoreListeningPageOnResume(
        sessionActive: true,
        wantPlay: true,
        pageCurrent: false,
        pageWasCurrent: true,
        backgrounded: const Duration(seconds: 5),
      ),
      isTrue,
    );
    // 边听边逛首页、短暂切出去：不拽人。
    expect(
      shouldRestoreListeningPageOnResume(
        sessionActive: true,
        wantPlay: true,
        pageCurrent: false,
        pageWasCurrent: false,
        backgrounded: const Duration(seconds: 5),
      ),
      isFalse,
    );
    // 后台听满一分钟再打开：进听书界面。
    expect(
      shouldRestoreListeningPageOnResume(
        sessionActive: true,
        wantPlay: true,
        pageCurrent: false,
        pageWasCurrent: false,
        backgrounded: const Duration(minutes: 2),
      ),
      isTrue,
    );
    // 已暂停/已在听书页/无会话：不带页。
    expect(
      shouldRestoreListeningPageOnResume(
        sessionActive: true,
        wantPlay: false,
        pageCurrent: false,
        pageWasCurrent: true,
        backgrounded: const Duration(minutes: 2),
      ),
      isFalse,
    );
    expect(
      shouldRestoreListeningPageOnResume(
        sessionActive: true,
        wantPlay: true,
        pageCurrent: true,
        pageWasCurrent: true,
        backgrounded: const Duration(minutes: 2),
      ),
      isFalse,
    );
    expect(
      shouldRestoreListeningPageOnResume(
        sessionActive: false,
        wantPlay: false,
        pageCurrent: false,
        pageWasCurrent: true,
        backgrounded: const Duration(minutes: 2),
      ),
      isFalse,
    );
  });
}
