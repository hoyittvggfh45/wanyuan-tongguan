import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/widgets/reader/settings/reader_text_color_picker.dart';

void main() {
  test('hex format/parse round-trip', () {
    expect(formatReaderHexColor(const Color(0xFF1F3552)), '#1F3552');
    expect(parseReaderHexColor('#1f3552'), const Color(0xFF1F3552));
    expect(parseReaderHexColor('abc'), const Color(0xFFAABBCC));
    expect(parseReaderHexColor('not-a-color'), isNull);
  });

  testWidgets('picker sheet opens with palette and hex field', (tester) async {
    ReaderColorPickerResult? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                picked = await showReaderColorPickerSheet(
                  context,
                  title: '高亮颜色',
                  initialColor: const Color(0x66FFD54F),
                  allowAlpha: true,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('高亮颜色'), findsWidgets);
    expect(
      find.byKey(const ValueKey('reader-color-picker-preview')),
      findsOneWidget,
    );
    expect(picked, isNull);
  });
}
