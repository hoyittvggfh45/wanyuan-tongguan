import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/widgets/colorful_nav_icon.dart';
import 'package:fqapp/widgets/editable_bottom_nav_bar.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';

void main() {
  testWidgets('全部现有页签都有彩色立体图标且无更多页签', (tester) async {
    const ids = [
      'home',
      'drama',
      'film',
      'actress',
      'cloud',
      'live',
      'novel',
      'comic',
      'listen',
      'library',
      'mine',
      'media',
      'reading',
      'return',
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Wrap(
            children: [
              for (final id in ids)
                ColorfulNavIcon(id: id, size: 26, selected: id == 'film'),
            ],
          ),
        ),
      ),
    );
    for (final id in ids) {
      expect(find.byKey(Key('colorful_nav_icon_$id')), findsOneWidget);
      expect(ColorfulNavIcon.palette.containsKey(id), isTrue);
    }
    expect(ColorfulNavIcon.palette.containsKey('more'), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分组底栏主栏与组内都用彩色图标', (tester) async {
    var selected = 'home';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: StatefulBuilder(
            builder: (context, setState) => GroupedBottomNavBar(
              selectedId: selected,
              selectedColor: Colors.blue,
              unselectedColor: Colors.grey,
              indicatorColor: Colors.blue.withValues(alpha: 0.2),
              onSelect: (id) => setState(() => selected = id),
            ),
          ),
        ),
      ),
    );
    for (final id in ['home', 'media', 'reading', 'mine']) {
      expect(find.byKey(Key('colorful_nav_icon_$id')), findsOneWidget);
    }
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    for (final id in ['return', 'drama', 'film', 'actress', 'cloud', 'live']) {
      expect(find.byKey(Key('colorful_nav_icon_$id')), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('可编辑底栏全页签彩色图标不挤压文字', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: EditableBottomNavBar(
            tabs: bottomNavTabDefs(const [
              'home',
              'drama',
              'actress',
              'live',
              'library',
              'cloud',
              'mine',
            ]),
            selectedId: 'drama',
            editing: false,
            selectedColor: Colors.blue,
            unselectedColor: Colors.grey,
            indicatorColor: Colors.blue.withValues(alpha: 0.2),
            onSelect: (_) {},
            onEnterEdit: () {},
            onHide: (_) {},
            onMove: (_, _) {},
          ),
        ),
      ),
    );
    for (final label in ['首页', '短剧', '演员库', '直播', '书架', '网盘', '我的']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.byType(ColorfulNavIcon), findsNWidgets(7));
    expect(tester.takeException(), isNull);
  });
}
