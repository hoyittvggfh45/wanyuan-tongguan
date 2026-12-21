import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/chapter_ideas.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/widgets/comment_images.dart';
import 'package:fqapp/widgets/reader/reader_ideas_sheet.dart';

// 上游 46d35cc 适配测试：本地无 reader_preferences_page，设置行在更多设置里，
// 这里钉住三态判定、持久化与段评面板隐藏/单条展开行为。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('tri-state: automatic hides only on eink, show/hide force', () {
    const automatic = ReaderPreferences();
    expect(
      automatic.hideParagraphCommentImagesFor(ReaderThemePreset.eink),
      isTrue,
    );
    expect(
      automatic.hideParagraphCommentImagesFor(ReaderThemePreset.light),
      isFalse,
    );
    const show = ReaderPreferences(
      paragraphCommentImageMode: ReaderParagraphCommentImageMode.show,
    );
    expect(show.hideParagraphCommentImagesFor(ReaderThemePreset.eink), isFalse);
    const hide = ReaderPreferences(
      paragraphCommentImageMode: ReaderParagraphCommentImageMode.hide,
    );
    expect(hide.hideParagraphCommentImagesFor(ReaderThemePreset.light), isTrue);
  });

  test('mode persists through save/load', () async {
    await const ReaderPreferences(
      paragraphCommentImageMode: ReaderParagraphCommentImageMode.hide,
    ).save();
    final loaded = await ReaderPreferences.load();
    expect(
      loaded.paragraphCommentImageMode,
      ReaderParagraphCommentImageMode.hide,
    );
  });

  ChapterIdeas ideas() => ChapterIdeas.fromPayload(const {
    'code': 0,
    'data': {
      'data': {
        '0': {
          'count': 1,
          'infos': [
            {'comment_id': 'a1'},
          ],
        },
      },
    },
  });

  const page = BookCommentPage(
    comments: [
      BookComment(
        id: 'a1',
        text: '带图评论',
        userName: '读者甲',
        userAvatar: 'https://example.test/avatar.jpg',
        imageUrls: ['https://example.test/comment.jpg'],
      ),
    ],
    totalCount: 1,
  );

  Future<void> pumpSheet(
    WidgetTester tester, {
    required bool hideImages,
    ValueChanged<bool>? onHideImagesChanged,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReaderIdeasSheet(
            ideas: ideas(),
            preset: ReaderThemePreset.light,
            hideImages: hideImages,
            onHideImagesChanged: onHideImagesChanged,
            loadComments: (_, _) async => page,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('hidden mode builds no avatar/image, placeholder reveals one', (
    tester,
  ) async {
    await pumpSheet(tester, hideImages: true);
    expect(find.text('带图评论'), findsOneWidget);
    expect(find.byType(CommentImages), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(find.text('[1 张图片已隐藏，点击查看]'), findsOneWidget);
    await tester.tap(find.text('[1 张图片已隐藏，点击查看]'));
    await tester.pumpAndSettle();
    expect(find.byType(CommentImages), findsOneWidget);
    // 单条展开不带回头像（头像是 ClipOval 圆形裁剪）。
    expect(find.byType(ClipOval), findsNothing);
  });

  testWidgets('toggle reports the new hidden state', (tester) async {
    bool? reported;
    await pumpSheet(
      tester,
      hideImages: false,
      onHideImagesChanged: (hide) => reported = hide,
    );
    expect(find.byType(CommentImages), findsOneWidget);
    await tester.tap(find.byKey(const Key('reader-ideas-toggle-media')));
    await tester.pumpAndSettle();
    expect(reported, isTrue);
    expect(find.byType(CommentImages), findsNothing);
    expect(find.text('[1 张图片已隐藏，点击查看]'), findsOneWidget);
  });
}
