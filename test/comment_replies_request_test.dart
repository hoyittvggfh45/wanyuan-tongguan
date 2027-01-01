import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('段评回复使用评论组，旧列表缺组时也可按章节查找', () async {
    final groups = <String>[];
    final transport = MockClient((request) async {
      final query = request.url.queryParameters;
      expect(query['comment_source'], '503');
      expect(query['book_id'], 'book-1');
      final group = query['group_id']!;
      groups.add(group);
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'code': 0,
            'data': {
              'data_list': [
                if (group != 'book-1')
                  {
                    'reply': {
                      'reply_id': 'reply-1',
                      'common': {
                        'content': {'text': '段评回复'},
                      },
                    },
                  },
              ],
            },
          }),
        ),
        200,
      );
    });
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');
    final withGroup = await api.paragraphCommentReplies(
      'book-1',
      'chapter-1',
      const BookComment(id: 'comment-1', groupId: 'comment-group'),
    );
    expect(withGroup.replies.single.text, '段评回复');
    expect(groups, ['comment-group']);
    groups.clear();

    final fallback = await api.paragraphCommentReplies(
      'book-1',
      'chapter-1',
      const BookComment(id: 'comment-1'),
    );
    expect(fallback.replies.single.text, '段评回复');
    expect(groups, ['book-1', 'chapter-1']);
  });

  test('首组报错不截断阶梯，503全空再试501', () async {
    final seen = <String>[];
    final transport = MockClient((request) async {
      final query = request.url.queryParameters;
      final key = '${query['comment_source']}/${query['group_id']}';
      seen.add(key);
      if (key == '503/comment-group') {
        return http.Response(
          jsonEncode({'code': 110001, 'message': 'unknown'}),
          200,
        );
      }
      final hit = key == '501/chapter-1';
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'code': 0,
            'data': {
              'data_list': [
                if (hit)
                  {
                    'reply': {
                      'reply_id': 'reply-2',
                      'common': {
                        'content': {'text': '兜底回复'},
                      },
                    },
                  },
              ],
            },
          }),
        ),
        200,
      );
    });
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');
    final page = await api.paragraphCommentReplies(
      'book-1',
      'chapter-1',
      const BookComment(id: 'comment-1', groupId: 'comment-group'),
    );
    expect(page.replies.single.text, '兜底回复');
    expect(seen.first, '503/comment-group');
    expect(seen.last, '501/chapter-1');
  });
}
