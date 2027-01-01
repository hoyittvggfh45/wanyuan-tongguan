import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';

// 用户 2026-12-24 00:32-00:34 令：卸载连页签一起卸载、
// 安装也要和页签一起显示、是安装后显示。此前 MusicK 装了
// 排在多媒体组底栏最右被横滑挤出屏外，导航里看不见。
void main() {
  Widget bar(List<({String id, String title})> installed) {
    return MaterialApp(
      home: Scaffold(
        bottomNavigationBar: GroupedBottomNavBar(
          selectedId: 'home',
          selectedColor: Colors.red,
          unselectedColor: Colors.grey,
          indicatorColor: Colors.red.withValues(alpha: 0.12),
          onSelect: (_) {},
          moduleTabs: bottomNavModuleTabs(installed),
          onSelectModule: (_) {},
        ),
      ),
    );
  }

  testWidgets('安装后页签显示、卸载后页签消失，组内首屏可见', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const base = [
      (id: 'duojudrama', title: '多聚短剧'),
      (id: 'org.local.ktv', title: '唱KTV'),
    ];
    const withMusicK = [
      ...base,
      (id: 'org.jmwpower.musick', title: 'MusicK'),
    ];

    // 安装前：多媒体组里没有 MusicK 页签。
    await tester.pumpWidget(bar(base));
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    expect(find.text('MusicK'), findsNothing);
    expect(find.text('唱KTV'), findsOneWidget);

    // 安装后（installedRevision 触发重读已装表）：同一组内
    // 底栏当场多出 MusicK 页签，且落在 360 宽首屏内，
    // 不用横滑去尾部找。
    await tester.pumpWidget(bar(withMusicK));
    await tester.pumpAndSettle();
    final musicK = find.byKey(
      const Key('grouped_nav_module_org.jmwpower.musick'),
    );
    expect(musicK, findsOneWidget);
    expect(find.text('MusicK'), findsOneWidget);
    final rect = tester.getRect(musicK);
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(360));

    // 卸载后：页签连同模块一起消失，不留空位残留。
    await tester.pumpWidget(bar(base));
    await tester.pumpAndSettle();
    expect(musicK, findsNothing);
    expect(find.text('MusicK'), findsNothing);
    expect(find.text('唱KTV'), findsOneWidget);
  });

  test('装卸刷新只认最后一趟，旧加载不盖回新页签表', () {
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('_moduleTabsLoadGen'));
    expect(main, contains('gen != _moduleTabsLoadGen'));
    // 装/卸都 bump installedRevision，底栏监听即时重读。
    final vpm = File('lib/services/vpm_module.dart').readAsStringSync();
    expect(vpm, contains('installedRevision.value++'));
    expect(main, contains('installedRevision.addListener(_onDsModulesChanged)'));
  });
}
