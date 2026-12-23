import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/widgets/colorful_nav_icon.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';

void main() {
  testWidgets('组内底栏模块多时等宽横滑不挤压，图标统一 26', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: GroupedBottomNavBar(
            selectedId: 'home',
            selectedColor: Colors.red,
            unselectedColor: Colors.grey,
            indicatorColor: Colors.red.withValues(alpha: 0.12),
            onSelect: (_) {},
            moduleTabs: bottomNavModuleTabs([
              (id: 'duojudrama', title: '多聚短剧'),
              (id: 'juduoxing', title: '聚多星'),
              (id: 'com.blanktimeline.musicbox', title: 'MusicBox'),
              (id: 'org.jmwpower.musick', title: 'MusicK'),
            ]),
            onSelectModule: (_) {},
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    // 返回 + 5 页签 + 4 模块 = 10 槽，360 宽装不下 66 槽宽，
    // 必须横滑而不是 Expanded 硬挤。
    expect(find.byKey(const Key('grouped_nav_group_scroll')), findsOneWidget);
    final slot = tester.getSize(
      find.byKey(const Key('grouped_nav_module_duojudrama')),
    );
    expect(slot.width, 66);
    // 模块图标与页签同套彩色立体图标、同尺寸 26。
    final icons = tester
        .widgetList<ColorfulNavIcon>(find.byType(ColorfulNavIcon))
        .toList();
    expect(icons.every((i) => i.size == 26), isTrue);
    expect(
      icons.map((i) => i.id),
      containsAll(['module_media', 'module_music']),
    );
  });

  test('补丁 dex 带原名 Spider，整包保名防 MusicK 打不开', () {
    final script = File('scripts/build_hotpatch_dex.sh').readAsStringSync();
    expect(script, contains('com/github/catvod/crawler/Spider'));
    expect(script, contains('-d "\$work/classes" "\$spider_src"'));
    final proguard = File('android/app/proguard-rules.pro').readAsStringSync();
    expect(proguard, contains('-keep class com.github.catvod.crawler.Spider'));
  });
}
