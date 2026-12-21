import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';

import 'package:fqapp/widgets/detail/detail_download_confirm_dialog.dart';

// 上游 4e4fad2 适配测试：上游整页测试依赖本地没有的
// cancelAndWait/offlineIllustration 等基底，这里钉住弹窗本身的
// 勾选/取消/确认返回值。
void main() {
  Future<bool?> pumpAndOpen(
    WidgetTester tester, {
    required bool initial,
    required Future<void> Function(WidgetTester tester) act,
  }) async {
    bool? result;
    var completed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showDetailDownloadConfirmDialog(
                  context,
                  chapterCount: 12,
                  chapterUnit: '章',
                  showIllustrationOption: true,
                  initialIncludeIllustrations: initial,
                );
                completed = true;
              },
              child: const Text('下载'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('detail_download_confirm_dialog')),
      findsOneWidget,
    );
    expect(find.text('将缓存全部 12章，下载后可离线阅读。'), findsOneWidget);
    await act(tester);
    await tester.pumpAndSettle();
    expect(completed, isTrue);
    return result;
  }

  testWidgets('confirm returns the remembered checkbox state', (tester) async {
    final result = await pumpAndOpen(
      tester,
      initial: true,
      act: (tester) async {
        await tester.tap(
          find.byKey(const Key('detail_download_confirm_submit')),
        );
      },
    );
    expect(result, isTrue);
  });

  testWidgets('toggling the checkbox flips the confirmed value', (
    tester,
  ) async {
    final result = await pumpAndOpen(
      tester,
      initial: false,
      act: (tester) async {
        await tester.tap(
          find.byKey(const Key('detail_download_include_illustrations')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('detail_download_confirm_submit')),
        );
      },
    );
    expect(result, isTrue);
  });

  testWidgets('cancel returns null', (tester) async {
    final result = await pumpAndOpen(
      tester,
      initial: true,
      act: (tester) async {
        await tester.tap(
          find.byKey(const Key('detail_download_confirm_cancel')),
        );
      },
    );
    expect(result, isNull);
  });
}
