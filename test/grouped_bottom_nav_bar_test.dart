import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';
import 'package:fqapp/pages/drama_page.dart';
import 'package:fqapp/widgets/drama_big_play_button.dart';

void main() {
  test('分组定版：多媒体含短剧点播演员库网盘直播，阅读含小说漫画听书，音乐已删', () {
    final media = kBottomNavGroups[0];
    final reading = kBottomNavGroups[1];
    expect(media.label, '多媒体');
    expect(media.tabIds, containsAll(['drama', 'film', 'actress', 'cloud', 'live']));
    expect(media.labelOverrides['film'], '点播');
    expect(reading.label, '阅读');
    expect(reading.tabIds, containsAll(['novel', 'comic', 'listen']));
    expect(media.tabIds, isNot(contains('music')));
    expect(reading.tabIds, isNot(contains('music')));
    expect(bottomNavGroupFor('music'), isNull);
    expect(kHmysTabPickerIds, containsAll(['home', 'mine', 'actress']));
    expect(bottomNavGroupFor('cloud')?.id, 'media');
    expect(bottomNavGroupFor('novel')?.id, 'reading');
    expect(bottomNavGroupFor('home'), isNull);
    expect(bottomNavGroupFor('mine'), isNull);
  });

  /// 模拟壳层：选中页签由外部持有，底栏回调切页。
  Widget host({
    String initial = 'home',
    void Function(String)? onPicked,
    void Function(bool)? onDrama,
  }) {
    return MaterialApp(
      home: _Host(initial: initial, onPicked: onPicked, onDrama: onDrama),
    );
  }

  testWidgets('主底栏五槽：首页多媒体阅读我的，中间圆播放钮无短剧字直达停主底栏',
      (tester) async {
    String? picked;
    await tester.pumpWidget(host(onPicked: (id) => picked = id));
    for (final label in ['首页', '多媒体', '阅读', '我的']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // 中间圆圆的播放按钮，没有「短剧」两个字。
    expect(find.text('短剧'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const Key('grouped_nav_drama_center')),
        matching: find.byIcon(LucideIcons.play),
      ),
      findsOneWidget,
    );
    // 中间圆钮上下间隙齐平居中：栏高 64、圆钮 52，上下各 6。
    final barRect = tester.getRect(find.byType(GroupedBottomNavBar));
    final circleRect = tester.getRect(
      find.byKey(const Key('grouped_nav_drama_center_circle')),
    );
    expect(circleRect.top - barRect.top, 6);
    expect(barRect.bottom - circleRect.bottom, 6);
    await tester.tap(find.byKey(const Key('grouped_nav_drama_center')));
    await tester.pumpAndSettle();
    expect(picked, 'drama');
    // 中间直达不停进多媒体组底栏，主底栏五槽不变。
    expect(find.text('多媒体'), findsOneWidget);
    expect(find.text('返回'), findsNothing);
  });

  testWidgets('进多媒体底栏跟着变：短剧点播演员库网盘直播无音乐，组内切页保持，返回回主底栏',
      (tester) async {
    String? picked;
    await tester.pumpWidget(host(onPicked: (id) => picked = id));
    final barTopBefore = tester
        .getTopLeft(find.byType(GroupedBottomNavBar))
        .dy;
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    expect(picked, 'drama');
    for (final label in ['返回', '短剧', '点播', '演员库', '网盘', '直播']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('多媒体'), findsNothing);
    expect(find.text('阅读'), findsNothing);
    // 首槽是返回按钮图标（彩色立体左箭头），不是宫格图标+长字。
    expect(
      find.descendant(
        of: find.byKey(const Key('grouped_nav_return')),
        matching: find.byKey(const Key('colorful_nav_icon_return')),
      ),
      findsOneWidget,
    );
    expect(find.byIcon(LucideIcons.layout_grid), findsNothing);
    expect(find.text('返回选择页签'), findsNothing);
    // 导航栏显示位置不变：同槽位同高度，只是页签内容变。
    expect(
      tester.getTopLeft(find.byType(GroupedBottomNavBar)).dy,
      barTopBefore,
    );
    expect(tester.getSize(find.byType(GroupedBottomNavBar)).height, 64);

    await tester.tap(find.byKey(const Key('grouped_nav_cloud')));
    await tester.pumpAndSettle();
    expect(picked, 'cloud');
    expect(find.text('返回'), findsOneWidget);
    expect(find.text('网盘'), findsOneWidget);

    await tester.tap(find.byKey(const Key('grouped_nav_return')));
    await tester.pumpAndSettle();
    for (final label in ['首页', '多媒体', '阅读', '我的']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // 返回只换底栏，当前页不动。
    expect(picked, 'cloud');
  });

  testWidgets('进阅读底栏显小说漫画听书；已在组内点分组不跳页', (tester) async {
    String? picked;
    await tester.pumpWidget(
      host(initial: 'novel', onPicked: (id) => picked = id),
    );
    await tester.tap(find.byKey(const Key('grouped_nav_group_reading')));
    await tester.pumpAndSettle();
    expect(picked, isNull);
    for (final label in ['返回', '小说', '漫画', '听书']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // 音乐已全删，阅读组里不出现。
    expect(find.text('音乐'), findsNothing);
    await tester.tap(find.byKey(const Key('grouped_nav_listen')));
    await tester.pumpAndSettle();
    expect(picked, 'listen');
    expect(find.text('返回'), findsOneWidget);
  });

  testWidgets('外部切到组内页签底栏跟随进组，切首页回主底栏', (tester) async {
    final key = GlobalKey<_HostState>();
    await tester.pumpWidget(
      MaterialApp(home: _Host(key: key, initial: 'home')),
    );
    key.currentState!.select('comic');
    await tester.pumpAndSettle();
    expect(find.text('返回'), findsOneWidget);
    expect(find.text('漫画'), findsOneWidget);
    key.currentState!.select('home');
    await tester.pumpAndSettle();
    expect(find.text('多媒体'), findsOneWidget);
    expect(find.text('返回'), findsNothing);
  });

  test('短剧双入口落点：全屏流落推荐，短剧区落看剧列表', () {
    expect(
      dramaChannels[dramaEntryChannelIndex(
        dramaChannels,
        fullscreenFeed: true,
      )]
          .label,
      '推荐',
    );
    expect(
      dramaChannels[dramaEntryChannelIndex(
        dramaChannels,
        fullscreenFeed: false,
      )]
          .label,
      '看剧',
    );
  });

  testWidgets('进多媒体第一个短剧是列表入口，中间圆钮才是全屏流', (tester) async {
    final entries = <bool>[];
    await tester.pumpWidget(host(onDrama: entries.add));
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    expect(entries, [false]);
    await tester.tap(find.byKey(const Key('grouped_nav_drama')));
    await tester.pumpAndSettle();
    expect(entries, [false, false]);
    await tester.tap(find.byKey(const Key('grouped_nav_return')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('grouped_nav_drama_center')));
    await tester.pumpAndSettle();
    expect(entries, [false, false, true]);
  });

  testWidgets('底栏全部透明玻璃：毛玻璃模糊+高透渐变，中间圆钮半透无实色', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: const ColoredBox(color: Colors.purple),
          bottomNavigationBar: GroupedGlassNavShell(
            borderRadius: BorderRadius.circular(28),
            child: GroupedBottomNavBar(
              selectedId: 'home',
              selectedColor: Colors.amber,
              unselectedColor: Colors.white70,
              indicatorColor: Colors.amber.withValues(alpha: 0.25),
              onSelect: (_) {},
            ),
          ),
        ),
      ),
    );
    // 毛玻璃模糊在场。
    expect(find.byType(BackdropFilter), findsOneWidget);
    // 外壳填充高透渐变：每档 alpha 都不许接近实色。
    final shell = tester.widget<Container>(
      find.byKey(const Key('grouped_glass_nav_shell')),
    );
    final decoration = shell.decoration! as BoxDecoration;
    final gradient = decoration.gradient! as LinearGradient;
    for (final color in gradient.colors) {
      expect(color.a, lessThanOrEqualTo(0.2));
    }
    expect(decoration.border, isNotNull);
    // 中间圆钮半透玻璃，不是实色。
    final center = tester.widget<Container>(
      find.descendant(
        of: find.byKey(const Key('grouped_nav_drama_center')),
        matching: find.byType(Container),
      ),
    );
    final centerDecoration = center.decoration! as BoxDecoration;
    expect(centerDecoration.color!.a, lessThan(0.5));
    expect(centerDecoration.border, isNotNull);
  });

  testWidgets('多媒体组装齐模块一排全显：MusicK 不被横滑藏到屏外', (tester) async {
    // 用户 2026-12-24 00:30 视频：MusicK 装了导航里没有——
    // 每槽 66 宽横滑，排最右的 MusicK 滑出屏幕外。
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? module;
    await tester.pumpWidget(
      MaterialApp(
        home: _Host(
          initial: 'film',
          moduleTabs: bottomNavModuleTabs(const [
            (id: 'duojudrama', title: '多聚短剧'),
            (id: 'org.local.ktv', title: '唱KTV'),
            (id: 'org.jmwpower.musick', title: 'MusicK'),
          ]),
          onSelectModule: (id) => module = id,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('grouped_nav_group_scroll')), findsNothing);
    for (final label in ['返回', '短剧', '点播', '演员库', '网盘', '直播', '多聚短剧', '唱KTV', 'MusicK']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    final musick = find.byKey(
      const Key('grouped_nav_module_org.jmwpower.musick'),
    );
    expect(tester.getRect(musick).right, lessThanOrEqualTo(360));
    await tester.tap(musick);
    expect(module, 'org.jmwpower.musick');
    await tester.tap(
      find.byKey(const Key('grouped_nav_module_org.local.ktv')),
    );
    expect(module, 'org.local.ktv');
  });

  testWidgets('底栏vpm插件长按卸载：长按模块钮回调id，内置原生页签长按不回调',
      (tester) async {
    // 2026-12-31 用户令「底部导航vpm插件支持长按卸载」：
    // 长按走卸载确认流（壳层弹名+版本），原生项不卸载。
    String? longPressed;
    await tester.pumpWidget(
      MaterialApp(
        home: _Host(
          initial: 'film',
          moduleTabs: bottomNavModuleTabs(const [
            (id: 'org.jmwpower.musick', title: 'MusicK'),
          ]),
          onLongPressModule: (id) => longPressed = id,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    // 内置原生「直播」长按不触发卸载回调。
    await tester.longPress(find.byKey(const Key('grouped_nav_live')));
    await tester.pumpAndSettle();
    expect(longPressed, isNull);
    await tester.longPress(
      find.byKey(const Key('grouped_nav_module_org.jmwpower.musick')),
    );
    await tester.pumpAndSettle();
    expect(longPressed, 'org.jmwpower.musick');
  });

  testWidgets('中间短剧大播放按钮：88dp，暂停显三角播放显双杠，点按回调', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: DramaBigPlayButton(playing: false, onTap: () => taps++),
          ),
        ),
      ),
    );
    final btn = find.byKey(const Key('drama_big_play_button'));
    expect(tester.getSize(btn), const Size(88, 88));
    await tester.tap(btn);
    expect(taps, 1);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: DramaBigPlayButton(playing: true, onTap: () => taps++),
          ),
        ),
      ),
    );
    await tester.tap(btn);
    expect(taps, 2);
  });
}

class _Host extends StatefulWidget {
  const _Host({
    super.key,
    required this.initial,
    this.onPicked,
    this.onDrama,
    this.moduleTabs = const {},
    this.onSelectModule,
    this.onLongPressModule,
  });

  final String initial;
  final void Function(String)? onPicked;
  final void Function(bool)? onDrama;
  final Map<String, List<BottomNavModuleTab>> moduleTabs;
  final void Function(String)? onSelectModule;
  final void Function(String)? onLongPressModule;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late String _selected = widget.initial;

  void select(String id) => setState(() => _selected = id);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      bottomNavigationBar: GroupedBottomNavBar(
        selectedId: _selected,
        selectedColor: Colors.red,
        unselectedColor: Colors.grey,
        indicatorColor: Colors.red.withValues(alpha: 0.12),
        onSelect: (id) {
          widget.onPicked?.call(id);
          select(id);
        },
        onSelectDrama: widget.onDrama == null
            ? null
            : (fullscreenFeed) {
                widget.onDrama!.call(fullscreenFeed);
                select('drama');
              },
        moduleTabs: widget.moduleTabs,
        onSelectModule: widget.onSelectModule,
        onLongPressModule: widget.onLongPressModule,
      ),
    );
  }
}
