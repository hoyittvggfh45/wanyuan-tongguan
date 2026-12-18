import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/app_update_page.dart';
import 'package:fqapp/pages/settings_page.dart';
import 'package:fqapp/widgets/settings/settings_glass_card.dart';

/// 设置分类两排玻璃卡片（2026-12-12 用户令）：不用列表行，两列
/// 马卡龙渐变卡，分类一件不丢，点卡进原分类页。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('palette rotates macaron gradients', () {
    expect(settingsGlassPalettes.length, 6);
    expect(settingsGlassPaletteAt(0), settingsGlassPalettes[0]);
    expect(settingsGlassPaletteAt(6), settingsGlassPalettes[0]);
    expect(settingsGlassPaletteAt(7), settingsGlassPalettes[1]);
    // 参考图色感：蓝粉首卡。
    expect(settingsGlassPalettes[0].gradientStart, const Color(0xFFCDE7F5));
    expect(settingsGlassPalettes[0].gradientEnd, const Color(0xFFF6C9DD));
  });

  testWidgets('glass card shows icon title subtitle and taps',
      (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 180,
            height: 136,
            child: SettingsGlassCard(
              icon: Icons.palette,
              title: '外观',
              subtitle: '主题风格、主题模式',
              palette: settingsGlassPaletteAt(0),
              onTap: () => tapped = true,
            ),
          ),
        ),
      ),
    );
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('主题风格、主题模式'), findsOneWidget);
    expect(find.byIcon(Icons.palette), findsOneWidget);
    await tester.tap(find.byType(SettingsGlassCard));
    expect(tapped, isTrue);
  });

  testWidgets('settings home is two-column glass grid, all categories',
      (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pump();

    final grid = tester.widget<GridView>(find.byType(GridView));
    final delegate =
        grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
    expect(delegate.crossAxisCount, 2);
    // 12 个分类一件不丢（原 11 个＋WASM 书源插件入口，大屏口径下全部构建）。
    expect(find.byType(SettingsGlassCard), findsNWidgets(12));
    for (final title in [
      '外观',
      '阅读',
      '听书',
      '短剧',
      '账号',
      '网盘',
      '站源',
      '书源',
      '数据',
      '书源插件（WASM）',
      '服务',
      '关于',
    ]) {
      expect(find.text(title), findsOneWidget, reason: title);
    }

    // 点卡进原分类页。
    await tester.tap(find.text('阅读'));
    await tester.pumpAndSettle();
    expect(find.text('书架点书直接进入阅读'), findsOneWidget);
  });

  testWidgets('about goes straight to app update page, no middle page',
      (tester) async {
    // 用户2026-12-18令：关于中间页只有一张软件更新卡多余，
    // 点关于直接显示软件更新页。
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pump();

    await tester.tap(find.text('关于'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(AppUpdatePage), findsOneWidget);
    expect(find.text('软件更新'), findsWidgets);
    expect(find.text('当前版本'), findsOneWidget);
    expect(find.text('热更新'), findsOneWidget);
    // 中间页那张卡的副标题不再出现。
    expect(find.text('检查新版本、下载并安装'), findsNothing);
  });
}
