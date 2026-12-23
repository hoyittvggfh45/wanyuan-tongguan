// 音乐迷你播放器（用户 2026-12-23 20:07 令迷你播放器
// 任何界面可播、20:08 令退出模块不停播）：收起只藏视图
// 不关模块，迷你条在收起/壳音频时露面、展开时不叠，
// 音频链判定走迷你、视频链走全页。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/music_mini_player.dart';
import 'package:fqapp/services/vpm_module.dart';
import 'package:fqapp/widgets/music_mini_player_host.dart';
import 'package:fqapp/widgets/home/home_tab_bar.dart';
import 'dart:io';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('退出模块收起不停播：miniVisible 露面且模块仍保活', () {
    final c = MusicMiniPlayerController.forTest();
    c.openModule('org.local.ktv', '唱KTV');
    expect(c.expanded, isTrue);
    expect(c.miniVisible, isFalse, reason: '展开全屏不叠迷你条');
    c.minimize();
    expect(c.hasModule, isTrue, reason: '收起不关模块、视图保活');
    expect(c.miniVisible, isTrue, reason: '任何界面迷你条都在');
    c.expand();
    expect(c.expanded, isTrue);
    expect(c.miniVisible, isFalse);
  });

  test('vpm 当做核心模块区域：顶部模块档内嵌不跳转页面', () {
    // 顶部分类导航常驻核心模块区「模块」档、排听书之后，
    // 不再叫音乐档（所有 vpm 不分音乐/其它都进这一区）。
    final labels = [for (final c in homeCategories) c.label];
    expect(labels.last, coreModuleHomeCategoryLabel);
    expect(coreModuleHomeCategoryLabel, '模块');
    expect(labels, isNot(contains('音乐')));
    expect(labels.indexOf('模块'), labels.indexOf('听书') + 1);
    // 核心区本体在树：装/卸即时刷新、当前被卸切剩余模块。
    final host = File(
      'lib/widgets/music_mini_player_host.dart',
    ).readAsStringSync();
    expect(host, contains('class CoreModuleAreaView'));
    expect(host, contains("ValueKey('core-module-area')"));
    expect(host, contains('installedRevision.addListener'));
    expect(host, contains('核心模块区还没有 vpm 模块'));
    final c = MusicMiniPlayerController.forTest();
    c.requestInlineTab('org.local.ktv', '唱KTV');
    expect(c.inline, isTrue);
    expect(c.expanded, isFalse, reason: '内嵌页签不全屏推页');
    expect(c.miniVisible, isFalse, reason: '内嵌展开不叠迷你条');
    expect(c.inlineTabRequest, 1, reason: '壳层/首页据此切核心模块区');
    // 切走顶部分类：收起成迷你条保活不停播。
    c.leaveInline();
    expect(c.inline, isFalse);
    expect(c.hasModule, isTrue);
    expect(c.miniVisible, isTrue);
    // 页签里切换另一个 vpm 模块同样内嵌。
    c.requestInlineTab('com.example.other', '别的模块');
    expect(c.inline, isTrue);
    expect(c.moduleId, 'com.example.other');
    expect(c.inlineTabRequest, 2);
  });

  test('锁推荐首页也是核心模块区宿主：点唱KTV 不被锁区吞掉', () {
    // 用户 2026-12-24 00:30 视频：现行 UI 首页锁「推荐」
    // （tabId=home），此前内嵌请求只认无锁实例被吞、切回
    // 首页又被锁区对位打回推荐，唱KTV 点了打不开。
    final home = File('lib/pages/home_page.dart').readAsStringSync();
    expect(home, contains("widget.tabId == 'home'"));
    expect(home, contains('bool get _isModuleAreaHost'));
    expect(home, contains('if (!mounted || !_isModuleAreaHost) return;'));
    expect(home, contains('if (_isModuleAreaHost &&'));
    // 内嵌中锁区对位让路，不打回推荐。
    expect(
      home,
      contains('MusicMiniPlayerController.instance.inline'),
    );
  });

  testWidgets('MusicK 返回影视不停播：视图永驻宿主只移位不卸载', (tester) async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(kVpmModuleChannel), (
          call,
        ) async {
          calls.add(call);
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(kVpmModuleChannel),
            null,
          ),
    );
    final c = MusicMiniPlayerController.forTest();
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        builder: (context, child) => MusicMiniPlayerHost(
          navigatorKey: navKey,
          controller: c,
          child: child ?? const SizedBox.shrink(),
        ),
        home: const Scaffold(body: Text('影视这边')),
      ),
    );
    // 内嵌在核心模块区：宿主把永驻视图摆进内容槽矩形。
    c.openInline('org.jmwpower.musick', 'MusicK');
    c.setInlineRect(const Rect.fromLTWH(0, 100, 800, 400));
    await tester.pump();
    expect(find.byType(MusicModuleKeptView), findsOneWidget);
    expect(
      tester.getRect(find.byType(MusicModuleKeptView)),
      const Rect.fromLTWH(0, 100, 800, 400),
    );
    expect(find.byKey(const ValueKey('music-mini-bar')), findsNothing);
    // 切回影视分类/底栏影视区：只移出屏幕外收成迷你条，
    // 同一视图不卸载（AndroidView 不 dispose、不停播）。
    c.leaveInline();
    await tester.pump();
    expect(find.byType(MusicModuleKeptView), findsOneWidget);
    expect(c.hasModule, isTrue);
    expect(find.byKey(const ValueKey('music-mini-bar')), findsOneWidget);
    expect(
      tester.getRect(find.byType(MusicModuleKeptView)).top,
      greaterThanOrEqualTo(600),
    );
    // 推详情/播放页挂起内嵌不盖新页，退回恢复；弹窗在顶
    // 迷你条先藏不压按钮。
    c.openInline('org.jmwpower.musick', 'MusicK');
    c.setInlineRect(const Rect.fromLTWH(0, 100, 800, 400));
    c.setRouteState(suspended: true, popupOnTop: false);
    await tester.pump();
    expect(find.byType(MusicModuleKeptView), findsOneWidget);
    expect(find.byKey(const ValueKey('music-mini-bar')), findsOneWidget);
    c.setRouteState(suspended: true, popupOnTop: true);
    await tester.pump();
    expect(find.byKey(const ValueKey('music-mini-bar')), findsNothing);
    c.setRouteState(suspended: false, popupOnTop: false);
    await tester.pump();
    expect(
      tester.getRect(find.byType(MusicModuleKeptView)),
      const Rect.fromLTWH(0, 100, 800, 400),
    );
    // 源码口径：内容区只留占位槽量位置，模块视图只在
    // 宿主挂一处；底栏切非首页先 leaveInline。
    final host = File(
      'lib/widgets/music_mini_player_host.dart',
    ).readAsStringSync();
    expect(host, contains('class _InlineModuleSlot'));
    expect(host, contains('setInlineRect(origin & box.size)'));
    expect(
      'MusicModuleKeptView('.allMatches(host).length,
      2,
      reason: '宿主一处 + 构造定义，内容区不再挂第二份',
    );
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('MusicInlineRouteObserver'));
    expect(main, contains('MusicMiniPlayerController.instance.leaveInline()'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('音频链走迷你条、视频链走全页', () {
    expect(
      MusicMiniPlayerController.isAudioUrl('https://a.b/song.mp3?x=1'),
      isTrue,
    );
    expect(
      MusicMiniPlayerController.isAudioUrl('https://a.b/song.FLAC'),
      isTrue,
    );
    expect(MusicMiniPlayerController.isAudioUrl('https://a.b/mv.mp4'), isFalse);
    expect(
      MusicMiniPlayerController.isAudioUrl('https://a.b/live.m3u8'),
      isFalse,
    );
  });

  testWidgets('迷你条全局露面：标题/暂停/下一首/关闭钮都在，媒体键下发', (tester) async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(kVpmModuleChannel), (
          call,
        ) async {
          calls.add(call);
          if (call.method == 'musicActive') return true;
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(kVpmModuleChannel),
            null,
          ),
    );
    final c = MusicMiniPlayerController.forTest();
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        builder: (context, child) => MusicMiniPlayerHost(
          navigatorKey: navKey,
          controller: c,
          child: child ?? const SizedBox.shrink(),
        ),
        home: const Scaffold(body: Text('任意界面')),
      ),
    );
    expect(find.byKey(const ValueKey('music-mini-bar')), findsNothing);
    c.openModule('org.local.ktv', '唱KTV');
    await tester.pump();
    expect(find.byKey(const ValueKey('music-mini-bar')), findsNothing);
    // 顶部标题/返回钮/空白全删（用户 2026-12-23 20:57）：
    // 展开的模块视图不摆壳 AppBar，内容整页上移屏顶，
    // 返回走手机触屏/系统返回。
    expect(find.byType(AppBar), findsNothing);
    expect(find.text('唱KTV'), findsNothing);
    c.minimize();
    await tester.pump();
    expect(find.byKey(const ValueKey('music-mini-bar')), findsOneWidget);
    expect(find.textContaining('唱KTV'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('music-mini-toggle')));
    await tester.pump();
    expect(
      calls.any(
        (call) =>
            call.method == 'mediaKey' &&
            (call.arguments as Map)['action'] == 'playPause',
      ),
      isTrue,
    );
    await tester.tap(find.byKey(const ValueKey('music-mini-next')));
    await tester.pump();
    expect(
      calls.any(
        (call) =>
            call.method == 'mediaKey' &&
            (call.arguments as Map)['action'] == 'next',
      ),
      isTrue,
    );
    // 收尾展开停轮询、卸宿主取消定时器，不留 pending timer。
    c.expand();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
