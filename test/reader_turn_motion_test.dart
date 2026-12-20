import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/widgets/reader/reader_turn_motion.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('显式翻页方式不受无障碍浏览与关闭动画降级（6885e16b）', (tester) async {
    late BuildContext captured;
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(400, 800),
            disableAnimations: true,
            accessibleNavigation: true,
          ),
          child: Builder(
            builder: (context) {
              captured = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    const explicitStyles = [
      ReaderPageTurnStyle.curl,
      ReaderPageTurnStyle.cover,
      ReaderPageTurnStyle.slide,
    ];
    for (final style in explicitStyles) {
      expect(
        effectiveReaderTurnStyle(captured, style: style),
        style,
        reason: '${style.name} 应照常生效',
      );
      expect(
        readerTurnMotionSuppressionReason(captured, style: style),
        isNull,
        reason: '${style.name} 不应出现系统降级提示',
      );
      // 墨水屏模式与点击立即翻页仍保持零动画。
      expect(
        effectiveReaderTurnStyle(captured, style: style, eink: true),
        ReaderPageTurnStyle.none,
      );
      expect(
        effectiveReaderTurnStyle(captured, style: style, instantSwipe: true),
        ReaderPageTurnStyle.none,
      );
    }
    expect(
      readerTurnMotionSuppressionReason(
        captured,
        style: ReaderPageTurnStyle.curl,
        globalEink: true,
      ),
      contains('全局墨水屏'),
    );
    expect(
      readerTurnMotionSuppressionReason(
        captured,
        style: ReaderPageTurnStyle.curl,
        einkPreset: true,
      ),
      contains('墨水屏纸色'),
    );
    expect(
      readerTurnMotionSuppressionReason(
        captured,
        style: ReaderPageTurnStyle.none,
        globalEink: true,
      ),
      isNull,
    );
    expect(
      readerTurnMotionSuppressionReason(
        captured,
        style: ReaderPageTurnStyle.curl,
        globalEink: true,
        instantSwipe: true,
      ),
      isNull,
    );
  });
}
