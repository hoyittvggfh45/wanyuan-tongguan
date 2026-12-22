import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/models/comment_identity.dart';
import 'package:fqapp/models/comment_reply.dart';

void main() {
  group('comment identity (sync30 upstream 34f85ef/5c61ca7/f0062b6)', () {
    test('commentUserId ignores user_id_str and prefers numeric outer', () {
      expect(commentUserId({'user_id_str': '999'}, {'user_id': '42'}), '42');
      expect(commentUserId({'user_id': '#masked'}, {'user_id': '42'}), '42');
      expect(
        commentUserId({'user_id': '#masked'}, {'user_id': '#other'}),
        '#masked',
      );
      expect(commentUserId({'user_id': '2_42'}, const {}), '42');
      expect(commentUserId({'user_id': '0'}, const {}), '');
    });

    test('sameCommentAccount normalizes namespace', () {
      expect(sameCommentAccount('2_42', '42'), isTrue);
      expect(sameCommentAccount('42', '43'), isFalse);
      expect(sameCommentAccount('', ''), isFalse);
    });

    test('paragraph comment does not take author id from user_id_str', () {
      final page = parseParagraphComments({
        'code': 0,
        'data': {
          'data_list': [
            {
              'comment': {
                'comment_id': 'c1',
                'common': {
                  'content': {'text': '好看'},
                  'user_info': {
                    'base_info': {
                      'user_name': '读者甲',
                      'user_id_str': '999',
                      'user_id': '42',
                    },
                    'user_id': '42',
                  },
                },
              },
            },
          ],
        },
      });
      expect(page.comments.single.userId, '42');
    });

    test('reply thread owner + default avatar exclusion', () {
      const comment = BookComment(
        id: 'c1',
        userName: '读者甲',
        userId: '#masked',
        userAvatar:
            'https://p3.example.test/img/novel-static/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.png',
      );
      const impostor = CommentReply(
        id: 'r1',
        text: '冒充',
        userName: '读者甲',
        userId: '777',
        userAvatar:
            'https://p3.example.test/img/novel-static/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.png',
      );
      expect(impostor.isByCommenter(comment), isFalse);

      const ownerComment = BookComment(id: 'c2', userName: '读者乙', userId: '42');
      const page = CommentReplyPage(
        replies: [
          CommentReply(id: 'r2', text: '楼主回复', userName: '读者乙', userId: '2_42'),
          CommentReply(id: 'r3', text: '路人', userName: '读者丙', userId: '43'),
        ],
      );
      expect(page.threadOwnerId(ownerComment), '42');
    });

    test('book detail author id falls back and rejects masked/1_', () {
      final detail = BookDetail.fromPayload({
        'book_id': 'b1',
        'book_name': '书',
        'author': '作者名',
        'author_id': '2_123',
        'author_info': {'user_name': '作者名', 'user_id': '#masked'},
      });
      expect(detail.author.id, '2_123');
      final manga = BookDetail.fromPayload({
        'book_id': 'b2',
        'book_name': '漫',
        'author': '作者名',
        'author_id': '1_123',
      });
      expect(manga.author.id, '');
      expect(manga.author.name, '作者名');
    });
  });
}
