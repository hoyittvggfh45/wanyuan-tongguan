import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/widgets/mine/plugin_market_xp.dart';

/// 插件市场顶栏（2026-12-14 用户截图：一键安装太大了，
/// 「插件市场」被挤成「插…」）。
///
/// 一键安装收小后：标题四字完整、已装数/搜索/一键安装/刷新/+
/// 全在且互不重叠，窄屏同样不截断。
void main() {
  late Directory directory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('fqapp-market-header-');
    Hive.init(directory.path);
    await LibraryStore.instance.init();
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  for (final width in [320.0, 360.0]) {
    testWidgets('market header fits ${width.toInt()}dp without truncation', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(Size(width, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: PluginMarketSection()),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      final title = find.byKey(const Key('mine-market-title'));
      expect(title, findsOneWidget);
      // 标题四字完整：渲染宽度不小于 15 号字四字应有宽度，
      // 没被 ellipsis 截成「插…」。
      expect(tester.getSize(title).width, greaterThanOrEqualTo(54));

      final label = find.byKey(const Key('mine-market-install-all-label'));
      expect(label, findsOneWidget);
      expect(find.text('一键安装'), findsOneWidget);
      expect(find.textContaining('已装 '), findsOneWidget);
      expect(find.byTooltip('搜插件'), findsOneWidget);
      expect(find.byTooltip('刷新市场'), findsOneWidget);
      expect(find.byTooltip('导入插件（链接 / 本地 .vpm）'), findsOneWidget);

      // 顶栏各件从左到右互不重叠、都在屏内。
      final rects = [
        tester.getRect(title),
        tester.getRect(find.textContaining('已装 ')),
        tester.getRect(find.byTooltip('搜插件')),
        tester.getRect(find.byKey(const Key('mine-market-install-all'))),
        tester.getRect(find.byTooltip('刷新市场')),
        tester.getRect(find.byTooltip('导入插件（链接 / 本地 .vpm）')),
      ];
      for (var i = 0; i + 1 < rects.length; i++) {
        expect(
          rects[i].right,
          lessThanOrEqualTo(rects[i + 1].left + 0.5),
          reason: '顶栏第 $i 件与下一件重叠',
        );
      }
      expect(rects.last.right, lessThanOrEqualTo(width));
      // 「已装 N」完整显示不被挤没。
      expect(rects[1].width, greaterThan(30));
      expect(tester.takeException(), isNull);
    });
  }
}
