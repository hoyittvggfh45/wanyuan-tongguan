import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/widgets/arc_bottom_nav_bar.dart';
import 'package:fqapp/widgets/editable_bottom_nav_bar.dart';

void main() {
  test('弧上页签是底栏三页签之外的全部页签', () {
    expect(kArcNavTabIds, [
      'drama',
      'film',
      'actress',
      'cloud',
      'live',
      'novel',
      'comic',
      'listen',
      'library',
    ]);
    expect(arcNavLabel('film'), '点播');
    expect(arcNavLabel('novel'), '小说');
  });

  test('每页签都有专属图标与图标色（用户令加图标美化）', () {
    const all = ['home', ...kArcNavTabIds, 'mine'];
    final icons = all.map((id) => bottomNavTabDef(id).icon).toSet();
    final colors = all.map(arcNavTabColor).toSet();
    expect(icons.length, all.length, reason: '每签图标不重样');
    expect(colors.length, all.length, reason: '每签图标色不重样');
  });

  /// 长按住中间圆钮打开弧形导航：取消松手消失，松手后
  /// 弧留着手动滑动选页签。
  Future<TestGesture> holdArc(WidgetTester tester) async {
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const Key('arc_nav_drama_center'))),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    return gesture;
  }

  Widget host({
    String initial = 'home',
    void Function(String)? onPicked,
    void Function(bool)? onDrama,
  }) {
    return MaterialApp(
      home: _Host(initial: initial, onPicked: onPicked, onDrama: onDrama),
    );
  }

  testWidgets('底栏三页签：首页短剧流我的，点中间圆钮进全屏流', (tester) async {
    String? picked;
    bool? dramaFullscreen;
    await tester.pumpWidget(
      host(onPicked: (id) => picked = id, onDrama: (f) => dramaFullscreen = f),
    );
    for (final label in ['首页', '短剧流', '我的']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('多媒体'), findsNothing);
    expect(find.text('阅读'), findsNothing);
    expect(tester.getSize(find.byType(ArcBottomNavBar)).height, 64);

    await tester.tap(find.byKey(const Key('arc_nav_drama_center')));
    await tester.pumpAndSettle();
    expect(dramaFullscreen, isTrue);
    expect(picked, isNull);

    await tester.tap(find.byKey(const Key('arc_nav_mine')));
    await tester.pumpAndSettle();
    expect(picked, 'mine');
  });

  test('弧两端与导航栏两边齐、不靠屏幕边缘（用户令）', () {
    // 浮动导航栏左右留白 16：半径=(390-32)/2=179，
    // 两端落在 x=16 与 x=374，与导航栏两边齐。
    expect(arcNavRadiusForWidth(390), 179);
    expect(390 / 2 - arcNavRadiusForWidth(390), kArcNavSideInset);
    expect(390 / 2 + arcNavRadiusForWidth(390), 390 - kArcNavSideInset);
    // 通栏导航内缩 0 时两端与栏边（屏边）齐。
    expect(arcNavRadiusForWidth(390, sideInset: 0), 195);
    // 两边弧度稍微圆一点：压扁比比此前 0.62 大、仍浅于正半圆。
    expect(kArcNavVerticalScale, greaterThan(0.62));
    expect(kArcNavVerticalScale, lessThan(0.85));
  });

  test('360度来回旋转取模绕回（用户令）', () {
    // 顶心下标取模：转过尾绕回头、反向转过头绕回尾。
    expect(arcNavApexIndex(0), 0);
    expect(arcNavApexIndex(8), 8);
    expect(arcNavApexIndex(9), 0);
    expect(arcNavApexIndex(18), 0);
    expect(arcNavApexIndex(-1), 8);
    expect(arcNavApexIndex(-9), 0);
    // 环形差折到半圈内：转一整圈位置不变。
    expect(arcNavWrappedDelta(0, 0), 0);
    expect(arcNavWrappedDelta(0, 9), 0);
    expect(arcNavWrappedDelta(8, 0), -1);
    expect(arcNavWrappedDelta(0, -1), 1);
    expect(arcNavWrappedDelta(4, 0), 4);
  });

  testWidgets('长按弹出与导航栏两边齐的弧形导航，松手不消失手动滑动选页签', (tester) async {
    // 手机尺寸面：弧半径=179 两端与导航栏两边齐（x=16/374），
    // 两侧稍圆（压扁比 0.74）后顶心仍低。
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? picked;
    bool? dramaFullscreen;
    await tester.pumpWidget(
      host(onPicked: (id) => picked = id, onDrama: (f) => dramaFullscreen = f),
    );
    final gesture = await holdArc(tester);
    // 图标上方不显页签大字（用户令），弧上页签在。
    expect(find.byKey(const Key('arc_dial_apex_label')), findsNothing);
    expect(find.byKey(const Key('arc_dial_drama')), findsOneWidget);
    // 全部透明不模糊（用户令）：转盘背景无毛玻璃模糊层，
    // 底下页面原样清晰透出。
    expect(find.byType(BackdropFilter), findsNothing);
    // 两边稍圆但仍浅弧：顶心离屏底约 64+179*0.74≈196，
    // 844 高面上 y≈648，明显低于正半圆（y≈601）的位置。
    expect(kArcNavVerticalScale, greaterThan(0.62));
    expect(kArcNavVerticalScale, lessThan(0.85));
    final apexCenter = tester.getCenter(
      find.byKey(const Key('arc_dial_drama')),
    );
    expect(apexCenter.dy, greaterThan(620));
    expect(apexCenter.dx, closeTo(195, 1));
    for (final id in ['drama', 'film', 'actress', 'cloud']) {
      expect(find.byKey(Key('arc_dial_$id')), findsOneWidget, reason: id);
    }
    expect(find.text('点播'), findsOneWidget);

    // 长按向左滑约三个页签位：滑到网盘，页面实时显示网盘；
    // 取消松手消失：松手弧留着、吸附顶心，不误触全屏流。
    await gesture.moveBy(const Offset(-100, 0));
    await tester.pump();
    expect(picked, 'cloud');
    expect(find.text('page:cloud'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('arc_dial_cloud')), findsOneWidget);
    expect(find.text('page:cloud'), findsOneWidget);
    expect(dramaFullscreen, isNull);
    // 手动滑动弧面选页签：沿弧向左拖，顶心换页、页面跟着变，
    // 松手弧仍不消失。
    await tester.drag(
      find.byKey(const Key('arc_dial_backdrop')),
      const Offset(-160, -40),
    );
    await tester.pumpAndSettle();
    expect(picked, isNot('cloud'));
    expect(find.text('page:$picked'), findsOneWidget);
    expect(find.byKey(Key('arc_dial_$picked')), findsOneWidget);
    // 点弧上页签直达收起。
    await tester.tap(find.byKey(Key('arc_dial_$picked')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('arc_dial_$picked')), findsNothing);
    expect(find.text('page:$picked'), findsOneWidget);
  });

  test('页签名称内圈几何：中心朝圆心内收、转角沿弧切线（用户令）', () {
    const center = Offset(195, 780);
    const iconPos = Offset(195, 780 - 195 * kArcNavVerticalScale);
    final label = arcNavInnerLabelCenter(center, iconPos);
    expect((label - center).distance, lessThan((iconPos - center).distance));
    expect((iconPos - label).distance, closeTo(kArcNavLabelInnerOffset, 0.001));
    expect(label.dy, greaterThan(iconPos.dy), reason: '顶心名称在图标下方内侧');
    // 转角沿切线：顶心水平，两侧渐转竖排且不倒置。
    expect(arcNavLabelRotation(-math.pi / 2, 195, 121), closeTo(0, 0.001));
    expect(arcNavLabelRotation(0, 195, 121).abs(), closeTo(math.pi / 2, 0.001));
    expect(
      arcNavLabelRotation(math.pi, 195, 121).abs(),
      closeTo(math.pi / 2, 0.001),
    );
    for (var a = -math.pi; a <= 0; a += 0.1) {
      expect(
        arcNavLabelRotation(a, 195, 121).abs(),
        lessThanOrEqualTo(math.pi / 2),
      );
    }
  });

  testWidgets('页签名称按弧度排在内圈、外圈无名称（用户令）', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(host());
    final gesture = await holdArc(tester);
    // 圆心在底栏中间圆钮处：(195, 844-64)。
    const center = Offset(195, 780);
    for (final id in ['drama', 'film', 'actress', 'cloud']) {
      final iconCenter = tester.getCenter(find.byKey(Key('arc_dial_$id')));
      final labelFinder = find.byKey(Key('arc_dial_label_$id'));
      expect(labelFinder, findsOneWidget, reason: id);
      final labelCenter = tester.getCenter(labelFinder);
      expect(
        (labelCenter - center).distance,
        lessThan((iconCenter - center).distance),
        reason: '$id 名称在图标内侧内圈',
      );
      // 名称只出现一份（内圈那份），外圈不另显。
      expect(find.text(arcNavLabel(id)), findsOneWidget, reason: id);
    }
    await gesture.up();
    await tester.pumpAndSettle();
    // 松手不消失，点空白收起。
    expect(find.byKey(const Key('arc_dial_drama')), findsOneWidget);
    await tester.tapAt(const Offset(195, 200));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('arc_dial_drama')), findsNothing);
  });

  testWidgets('弧形导航滑动到哪个页签页面就显示哪个，松手不消失', (tester) async {
    final pickedLog = <String>[];
    await tester.pumpWidget(host(initial: 'film', onPicked: pickedLog.add));
    final gesture = await holdArc(tester);
    // 当前页点播在顶心，图标上方无大字。
    expect(find.byKey(const Key('arc_dial_apex_label')), findsNothing);
    expect(find.text('page:film'), findsOneWidget);

    // 不松手向左滑：顶心换页签，页面实时跟着显示，弧还在。
    await gesture.moveBy(const Offset(-90, 0));
    await tester.pump();
    expect(pickedLog, isNotEmpty);
    expect(pickedLog.last, isNot('film'));
    expect(find.text('page:film'), findsNothing);
    expect(find.byKey(Key('arc_dial_${pickedLog.last}')), findsOneWidget);

    // 取消松手消失：松手弧留着，页面停在滑到的页签，
    // 点空白才收起。
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byKey(Key('arc_dial_${pickedLog.last}')), findsOneWidget);
    expect(find.text('page:${pickedLog.last}'), findsOneWidget);
    await tester.tapAt(const Offset(400, 100));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('arc_dial_${pickedLog.last}')), findsNothing);
  });

  testWidgets('长按横拖转动弧形导航，松手不消失', (tester) async {
    final pickedLog = <String>[];
    bool? dramaFullscreen;
    await tester.pumpWidget(
      host(
        initial: 'novel',
        onPicked: pickedLog.add,
        onDrama: (f) => dramaFullscreen = f,
      ),
    );
    final gesture = await holdArc(tester);
    expect(find.byKey(const Key('arc_dial_novel')), findsOneWidget);
    // 向左滑：顶心从小说往后转，页面跟着切。
    await gesture.moveBy(const Offset(-120, 0));
    await tester.pump();
    expect(pickedLog, isNotEmpty);
    await gesture.up();
    await tester.pumpAndSettle();
    // 松手弧不消失、停在滑到的页签，不误触全屏流；
    // 手动点弧上页签收起。
    expect(find.byKey(Key('arc_dial_${pickedLog.last}')), findsOneWidget);
    expect(find.text('page:${pickedLog.last}'), findsOneWidget);
    expect(dramaFullscreen, isNull);
    await tester.tap(find.byKey(Key('arc_dial_${pickedLog.last}')));
    await tester.pumpAndSettle();
    expect(find.byKey(Key('arc_dial_${pickedLog.last}')), findsNothing);
  });
  testWidgets('360度来回滑动旋转：转过头尾绕回、反向滑转回', (tester) async {
    final pickedLog = <String>[];
    await tester.pumpWidget(host(initial: 'drama', onPicked: pickedLog.add));
    final gesture = await holdArc(tester);
    // 默认面宽 800，约 66.7 像素一位。向右滑一位：从头
    // （短剧）反向转过头，绕回尾（书架），不顶头卡住。
    await gesture.moveBy(const Offset(70, 0));
    await tester.pump();
    expect(pickedLog.last, 'library');
    expect(find.text('page:library'), findsOneWidget);
    // 来回：向左滑回原点，顶心转回短剧。
    await gesture.moveBy(const Offset(-70, 0));
    await tester.pump();
    expect(find.text('page:drama'), findsOneWidget);
    // 一直向左滑一整圈（9 位，分步滑模拟真手）：绕回短剧，
    // 途中页签逐个过。
    for (var i = 0; i < 9; i++) {
      await gesture.moveBy(const Offset(-67, 0));
      await tester.pump();
    }
    expect(find.text('page:drama'), findsOneWidget);
    expect(pickedLog, containsAll(['film', 'cloud', 'library']));
    // 再向右滑五位反向转：顶心退到直播（多媒体组尾）。
    await gesture.moveBy(const Offset(335, 0));
    await tester.pump();
    expect(pickedLog.last, 'live');
    expect(find.text('page:live'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    // 松手不消失，点顶心页签收起、停在直播页。
    expect(find.byKey(const Key('arc_dial_live')), findsOneWidget);
    expect(find.text('page:live'), findsOneWidget);
    await tester.tap(find.byKey(const Key('arc_dial_live')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('arc_dial_live')), findsNothing);
  });

  group('测试版导航核心（核心替换散状态）', () {
    test('开合与顶心：打开以选中页签为顶心，关闭不丢旋转', () {
      final core = TestNavCore(selectedId: 'novel');
      expect(core.isOpen, isFalse);
      expect(core.apexId, 'novel');
      core.open('film');
      expect(core.isOpen, isTrue);
      expect(core.apexId, 'film');
      core.close();
      expect(core.isOpen, isFalse);
      expect(core.apexId, 'film');
      // 底栏页签打开：顶心停在上次位置不跳。
      core.open('home');
      expect(core.apexId, 'film');
      core.dispose();
    });

    test('长按横移转动：换顶心才回报，360绕回，松手吸附不关', () {
      final core = TestNavCore(selectedId: 'drama')..open('drama');
      // 屏宽 390 约 32.5 像素一位：左滑一位到点播。
      expect(core.rotateByLongPressPixels(-33, 390), 'film');
      // 没跨顶心不回报。
      expect(core.rotateByLongPressPixels(-40, 390), isNull);
      // 右滑过头绕回尾（书架）。
      expect(core.rotateByLongPressPixels(33, 390), 'library');
      // 松手吸附到书架、弧不消失。
      core.snapToApex();
      expect(core.apexId, 'library');
      expect(core.rotation, -1);
      expect(core.isOpen, isTrue);
      core.dispose();
    });

    test('外部切页同步：回声不吸附，外部切签就近转不跳圈', () {
      final core = TestNavCore(selectedId: 'drama')..open('drama');
      core.rotateByLongPressPixels(-50, 390); // 旋转约 1.54，顶心演员库
      expect(core.apexId, 'actress');
      final before = core.rotation;
      core.syncSelected('actress'); // 滑动切页回声
      expect(core.rotation, before, reason: '回声不动连续旋转');
      core.syncSelected('home'); // 底栏页签不进弧
      expect(core.rotation, before);
      // 转一整圈后外部切到小说：就近等价位置，不跳回 0 圈。
      for (var i = 0; i < 10; i++) {
        core.rotateByLongPressPixels(-33.0 * (i + 2), 390);
      }
      core.snapToApex();
      core.syncSelected('novel');
      expect(core.apexId, 'novel');
      expect(core.rotation, greaterThan(9), reason: '留在当前圈数就近转');
      core.dispose();
    });

    test('拖弧转动与几何：核心算位置，超出可见区不画', () {
      final core = TestNavCore(selectedId: 'drama')..open('drama');
      const center = Offset(195, 780);
      final geo = core.itemGeometry(0, center, 179, 179 * 0.74);
      expect(geo, isNotNull);
      expect(geo!.pos.dx, closeTo(195, 0.001), reason: '顶心居中');
      expect(
        core.itemGeometry(4, center, 179, 179 * 0.74),
        isNull,
        reason: '半圈外不画',
      );
      core.panStart(const Offset(195, 600), center);
      final changed = core.panUpdate(const Offset(120, 640), center);
      expect(changed, isNotNull);
      expect(core.apexId, changed);
      core.dispose();
    });
  });
}

class _Host extends StatefulWidget {
  const _Host({required this.initial, this.onPicked, this.onDrama});

  final String initial;
  final void Function(String)? onPicked;
  final void Function(bool)? onDrama;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late String _selected = widget.initial;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(child: Text('page:$_selected')),
      bottomNavigationBar: ArcBottomNavBar(
        selectedId: _selected,
        selectedColor: Colors.red,
        unselectedColor: Colors.grey,
        indicatorColor: Colors.red.withValues(alpha: 0.2),
        onSelect: (id) {
          setState(() => _selected = id);
          widget.onPicked?.call(id);
        },
        onSelectDrama: (fullscreen) {
          setState(() => _selected = 'drama');
          widget.onDrama?.call(fullscreen);
        },
      ),
    );
  }
}
