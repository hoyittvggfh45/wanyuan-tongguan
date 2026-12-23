import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'series detail strict failures preserve legacy best-effort callers',
    () async {
      for (final response in [
        http.Response('offline', 503),
        http.Response('{"code":0,"data":{}}', 200),
        http.Response('{"code":500,"message":"unavailable"}', 200),
      ]) {
        final transport = MockClient((_) async => response);
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          baseUrl: 'http://localhost:9000',
        );
        expect((await api.seriesDetail('s1')).isEmpty, isTrue);
        await expectLater(
          api.seriesDetail('s1', strict: true),
          throwsA(isA<ApiException>()),
        );
      }
    },
  );

  const special = 'id &mode=changed#+/中文%';

  test('段评计数请求带 item_version，缺版本上游回不可用码整批消失', () async {
    // 2026-12-22 反馈「番茄小说段评还是没回来」：计数请求只传
    // itemId 不带章节版本，上游回 103001 被当无段评静默吞掉。
    late Uri sent;
    final transport = MockClient((request) async {
      sent = request.url;
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'code': 0,
            'data': {
              'item_version': 'v9',
              'data': {
                '0': {
                  'count': 12,
                  'infos': [
                    {'comment_id': 'a1'},
                  ],
                },
              },
            },
          }),
        ),
        200,
      );
    });
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');
    final ideas = await api.chapterIdeas('chapter', itemVersion: 'v9');
    expect(sent.queryParameters['item_version'], 'v9');
    expect(ideas.paragraphs.single.count, 12);
    expect(ideas.paragraphs.single.commentIds, ['a1']);
  });

  test('段评第一页回空时按 comment_id 直取正文的请求口径', () async {
    // 2026-12-22 反馈「评论空白」：气泡计数在、面板第一页回空，
    // 阅读器改走 commentsByIds 兜底，这里锁住请求参数。
    late Uri sent;
    final transport = MockClient((request) async {
      sent = request.url;
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'code': 0,
            'data': {
              'common_list_info': {'total': 1},
              'data_list': [
                {
                  'comment': {
                    'comment_id': 'a1',
                    'common': {
                      'content': {'text': '兜底段评'},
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
    final page = await api.commentsByIds(
      'book',
      'chapter',
      ['a1', 'a2'],
      itemVersion: 'v9',
      paraIndex: 3,
    );
    expect(sent.queryParameters['group_id'], 'chapter');
    expect(sent.queryParameters['insert_comment_ids'], 'a1,a2');
    // 全套段评口径，缺一上游按书评回空（2026-12-23 132条暂无评论）。
    expect(sent.queryParameters['group_type'], '15');
    expect(sent.queryParameters['comment_source'], '2');
    expect(sent.queryParameters['comment_type'], '1');
    expect(sent.queryParameters['server_channel'], '38');
    expect(sent.queryParameters['para_index'], '3');
    expect(sent.queryParameters['item_version'], 'v9');
    expect(page.comments.single.text, '兜底段评');
  });

  group('paragraph comments from saved catalogues', () {
    for (final savedVersion in ['', 'saved-version']) {
      test(
        'resolves only missing versions before loading comments ($savedVersion)',
        () async {
          final requests = <Uri>[];
          final transport = MockClient((request) async {
            requests.add(request.url);
            final payload = request.url.path.endsWith('/directory')
                ? {
                    'code': 200,
                    'data': {
                      'item_data_list': [
                        {
                          'item_id': 'other',
                          'title': '第一章',
                          'version': 'other-version',
                        },
                        {
                          'item_id': 'chapter',
                          'title': '第二章',
                          'version': 'fresh-version',
                        },
                      ],
                    },
                  }
                : {
                    'code': 0,
                    'data': {
                      'common_list_info': {'total': 522},
                      'data_list': [
                        {
                          'comment': {
                            'comment_id': 'c1',
                            'common': {
                              'content': {'text': '实际段评'},
                            },
                          },
                        },
                      ],
                    },
                  };
            return http.Response.bytes(utf8.encode(jsonEncode(payload)), 200);
          });
          addTearDown(transport.close);
          final api = ApiClient(
            client: transport,
            baseUrl: 'http://localhost:9000',
          );
          final page = await api.paragraphComments(
            'book',
            'chapter',
            itemVersion: savedVersion,
            paraIndex: 4,
          );
          expect(requests.length, savedVersion.isEmpty ? 2 : 1);
          expect(
            requests.last.queryParameters['item_version'],
            savedVersion.isEmpty ? 'fresh-version' : savedVersion,
          );
          expect(requests.last.queryParameters['group_id'], 'chapter');
          expect(requests.last.queryParameters['para_index'], '4');
          // 38 is the paragraph-comment channel that matches the idea count
          // on every tested book; 43/39 are empty or partial.
          expect(requests.last.queryParameters['server_channel'], '38');
          // The first page sends no cursor: the request must stay byte for
          // byte identical with the verified recipe.
          expect(requests.last.queryParameters.containsKey('cursor'), isFalse);
          expect(page.totalCount, 522);
          expect(page.comments.single.text, '实际段评');
        },
      );
    }

    test(
      'a missing chapter version is retryable failure, not an empty list',
      () async {
        final requests = <Uri>[];
        final transport = MockClient((request) async {
          requests.add(request.url);
          return http.Response('{"code":200,"data":{}}', 200);
        });
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          baseUrl: 'http://localhost:9000',
        );
        await expectLater(
          api.paragraphComments(
            'book',
            'missing',
            itemVersion: '',
            paraIndex: 0,
          ),
          throwsA(isA<ApiException>()),
        );
        expect(requests.single.path, contains('/directory'));
      },
    );

    test('the cursor token is forwarded so the panel can page', () async {
      final requests = <Uri>[];
      final transport = MockClient((request) async {
        requests.add(request.url);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 0,
              'data': {
                'common_list_info': {
                  'total': 522,
                  'has_more': false,
                  'cursor': '40',
                },
                'data_list': [
                  {
                    'comment': {
                      'comment_id': 'c2',
                      'common': {
                        'content': {'text': '第二页的段评'},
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
      final api = ApiClient(
        client: transport,
        baseUrl: 'http://localhost:9000',
      );
      final page = await api.paragraphComments(
        'book',
        'chapter',
        itemVersion: 'v',
        paraIndex: 0,
        cursor: '20',
      );
      expect(requests.single.queryParameters['cursor'], '20');
      expect(page.comments.single.text, '第二页的段评');
      expect(page.hasMore, isFalse);
      expect(page.nextOffset, 40);
    });
  });

  for (final wrapped in [false, true]) {
    test(
      'typed search isolates its source before splitting manju ($wrapped)',
      () async {
        late Uri sent;
        final payload = {
          'code': 0,
          'search_tabs': [
            {
              'title': '综合',
              'tab_type': 1,
              'has_more': true,
              'next_offset': 99,
              'data': [
                {'video_id': 'other', 'title': '其他栏目的漫剧', 'kind': 'manju'},
              ],
            },
            {
              'title': '短剧',
              'tab_type': '11',
              'has_more': true,
              'next_offset': '27',
              'data': [
                {'video_id': 'live', 'title': '本栏短剧'},
                {'video_id': 'animated', 'title': '本栏漫剧', 'kind': 'manju'},
              ],
            },
          ],
        };
        final transport = MockClient((request) async {
          sent = request.url;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(wrapped ? {'code': 200, 'data': payload} : payload),
            ),
            200,
          );
        });
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          baseUrl: 'http://localhost:9000',
        );

        final tabs = await api.searchTabs('作品', tabType: 11, offset: 14);
        expect(sent.path, '/api/v1/search');
        expect(sent.queryParameters, {
          'query': '作品',
          'tab_type': '11',
          'offset': '14',
          'count': '10',
        });
        expect(tabs.map((tab) => tab.title), ['短剧', '漫剧']);
        expect(tabs[0].items.single.id, 'live');
        expect(tabs[1].items.single.id, 'animated');
        expect(
          tabs.every((tab) => tab.hasMore == true && tab.nextOffset == 27),
          isTrue,
        );
      },
    );
  }

  test('query values survive all API request builders unchanged', () async {
    late Uri sent;
    final transport = MockClient((request) async {
      sent = request.url;
      // homepagePage 的视频 tab 先走 fanqie-feed 新链路：空数据会让它
      // 落回老路再因无 tab/无卡片诚实抛错（见 homepagePage 注释），
      // 所以这里给新链路一张可用卡片，让它直接返回。
      if (request.url.path.endsWith('/recommend/fanqie-feed')) {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 0,
              'data': {
                'next_offset': 3,
                'session_id': 'feed-session',
                'cell_view': {
                  'cell_data': [
                    {
                      'video_data': [
                        {
                          'series_id': '1',
                          'video_detail': {'content_type': 1004},
                        },
                      ],
                    },
                  ],
                },
              },
            }),
          ),
          200,
        );
      }
      return http.Response('{"code":200,"data":{}}', 200);
    });
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');

    await api.search(special, page: 2);
    expect(sent.queryParameters, {
      'query': special,
      'offset': '10',
      'count': '10',
    });
    await api.searchTabs(special, page: 3);
    expect(sent.queryParameters['query'], special);
    await api.searchTabs(special, page: 3, tabType: 8);
    expect(sent.path, '/api/v1/search');
    expect(sent.queryParameters, {
      'query': special,
      'tab_type': '8',
      'offset': '20',
      'count': '10',
    });
    expect(sent.fragment, isEmpty);

    await api.searchTabs(special, page: 3, tabType: 11, offset: 17);
    expect(sent.path, '/api/v1/search');
    expect(sent.queryParameters, {
      'query': special,
      'tab_type': '11',
      'offset': '17',
      'count': '10',
    });

    // Detail and directory are addressed through the v1 routes that replaced
    // the removed Web bridge; the id travels in the path, so the query carries
    // nothing and the encoded id must survive intact.
    await api.detail(special);
    expect(sent.path, contains('/api/v1/books/'));
    expect(sent.pathSegments.last, 'detail');
    expect(sent.pathSegments[3], special);
    expect(sent.queryParameters, isEmpty);
    expect(sent.fragment, isEmpty);

    for (final action in [api.directory, api.directoryChapters]) {
      await action(special, tab: special);
      expect(sent.pathSegments[3], special);
      expect(sent.pathSegments.last, 'directory');
      expect(sent.fragment, isEmpty);
    }

    // Novel content goes to the chapter route.
    await api.content(special, tab: '小说', toneId: special, mode: special);
    expect(sent.pathSegments[3], special);
    expect(sent.queryParameters['tone_id'], special);
    await api.contentText(special, tab: '小说');
    expect(sent.pathSegments[3], special);
    expect(sent.fragment, isEmpty);

    // Each tab is a distinct route, not a query parameter.
    await api.content(special, tab: '漫画');
    expect(sent.path, contains('/api/v1/manga/'));
    await api.content(special, tab: '短剧', mode: special);
    expect(sent.path, contains('/api/v1/videos/'));
    expect(sent.queryParameters['mode'], special);
    await api.homepageRecommend(tabType: 8, offset: 2, sessionId: special);
    expect(sent.queryParameters, {
      'tab_type': '8',
      'offset': '2',
      'session_id': special,
    });
    await api.homepagePage(tabType: 8, offset: 2, sessionId: special);
    expect(sent.queryParameters['session_id'], special);
    expect(sent.fragment, isEmpty);
  });

  test('resource URLs resolve network paths and backend paths correctly', () {
    final transport = MockClient((_) async => http.Response('', 200));
    addTearDown(transport.close);
    final api = ApiClient(client: transport, baseUrl: 'http://localhost:9000');

    expect(api.absoluteUrl('  '), isEmpty);
    expect(
      api.absoluteUrl('/src/video.mp4'),
      'http://localhost:9000/src/video.mp4',
    );
    expect(
      api.absoluteUrl('src/video.mp4'),
      'http://localhost:9000/src/video.mp4',
    );
    expect(
      api.absoluteUrl('//cdn.example/video.mp4'),
      'http://cdn.example/video.mp4',
    );
    const signed = 'https://cdn.example/video.mp4?sign=a%2Fb+xyz';
    expect(api.absoluteUrl(' $signed '), signed);
  });

  test(
    'both supported envelopes preserve UTF-8 data through parsing',
    () async {
      for (final code in [0, 200]) {
        final transport = MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': code,
                'data': {
                  'search_tabs': [
                    {
                      'title': '小说',
                      'data': [
                        {'book_id': '1', 'book_name': '中文书名'},
                      ],
                    },
                  ],
                },
              }),
            ),
            200,
          ),
        );
        addTearDown(transport.close);
        final tabs = await ApiClient(client: transport).searchTabs('中文');
        expect(tabs.single.items.single.title, '中文书名');
      }
    },
  );

  test('unsuccessful envelopes surface as API errors', () async {
    for (final body in [
      {'code': 500, 'message': '失败'},
      {'success': false, 'error': '失败'},
    ]) {
      final transport = MockClient(
        (_) async => http.Response.bytes(utf8.encode(jsonEncode(body)), 200),
      );
      addTearDown(transport.close);
      await expectLater(
        ApiClient(client: transport).detail('1'),
        throwsA(isA<ApiException>().having((e) => e.message, 'message', '失败')),
      );
    }
  });

  for (final stallsBody in [false, true]) {
    test(
      'timeout aborts stalled ${stallsBody ? 'body' : 'headers'} only',
      () async {
        final transport = _AbortAwareClient(stallsBody: stallsBody);
        addTearDown(transport.close);
        final api = ApiClient(
          client: transport,
          timeout: const Duration(milliseconds: 20),
        );

        await expectLater(
          api.detail('stalled'),
          throwsA(isA<TimeoutException>()),
        );
        await transport.aborted.future.timeout(const Duration(seconds: 1));
        expect(await api.search('healthy'), {'code': 200});
      },
    );
  }

  group('HAR batch endpoints', () {
    ApiClient client(Future<http.Response> Function(http.Request) handler) =>
        ApiClient(
          client: MockClient((request) async {
            return handler(request);
          }),
          baseUrl: 'http://localhost:9000',
        );

    test('readerStrategy parses the end-of-book switch', () async {
      final requests = <http.Request>[];
      final api = client((request) async {
        requests.add(request);
        return http.Response(
          '{"code":0,"data":{"book_end_strategy":{"enable_recommend":true}}}',
          200,
        );
      });
      final strategy = await api.readerStrategy('7276384138653862966');
      expect(strategy.enableRecommend, isTrue);
      expect(requests.single.method, 'GET');
      expect(
        requests.single.url.path,
        '/api/v1/books/7276384138653862966/strategy',
      );
    });

    test('readerStrategy failures fall back to off', () async {
      final api = client((_) async => http.Response('offline', 503));
      final strategy = await api.readerStrategy('1');
      expect(strategy.enableRecommend, isFalse);
    });

    test(
      'readProgressRecommendation sends landing_tab_type and parses',
      () async {
        final requests = <http.Request>[];
        final api = client((request) async {
          requests.add(request);
          return http.Response(
            '{"code":0,"data":{"book_id":"42","book_name":"Book","author":"A",'
            '"read_count":"9","creation_status":"0"}}',
            200,
          );
        });
        final recommendation = await api.readProgressRecommendation();
        expect(recommendation, isNotNull);
        expect(recommendation!.bookId, '42');
        expect(recommendation.title, 'Book');
        expect(recommendation.readCount, 9);
        expect(recommendation.creationStatus, 0);
        expect(requests.single.url.path, '/api/v1/recommend/read-progress');
        expect(requests.single.url.queryParameters['landing_tab_type'], '16');
      },
    );

    test('readProgressRecommendation failures return null', () async {
      final api = client((_) async => http.Response('{"code":500}', 200));
      expect(await api.readProgressRecommendation(), isNull);
    });

    test('commentUserConfig sends the book and parses show', () async {
      final requests = <http.Request>[];
      final api = client((request) async {
        requests.add(request);
        return http.Response('{"code":0,"data":{"show":false}}', 200);
      });
      final config = await api.commentUserConfig('42', commentSource: 2);
      expect(config.show, isFalse);
      expect(requests.single.url.path, '/api/v1/comments/config');
      expect(requests.single.url.queryParameters['book_id'], '42');
      expect(requests.single.url.queryParameters['comment_source'], '2');
    });

    test('commentUserConfig failures stay visible', () async {
      final api = client((_) async => http.Response('offline', 503));
      expect((await api.commentUserConfig('1')).show, isTrue);
    });

    test('setCommentUserConfig POSTs the channel map as JSON', () async {
      final requests = <http.Request>[];
      final api = client((request) async {
        requests.add(request);
        return http.Response.bytes(
          utf8.encode('{"code":0,"message":"请求成功"}'),
          200,
        );
      });
      await api.setCommentUserConfig({4: 1, 1: 0});
      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/api/v1/comments/config/set');
      expect(jsonDecode(request.url.queryParameters['config']!), {
        '4': 1,
        '1': 0,
      });
    });
  });

  test('fanqie drama content defaults to the official ladder budget', () {
    // 官方签名阶梯最长约 45 秒：短剧/漫剧没给超时不能落回全局 20 秒，
    // 否则慢成功的官方取流被掐断误判失败。小说/听书单发签名保持默认，
    // 调用方显式超时永远优先。
    expect(ApiClient.contentTimeout('短剧', null), ApiClient.dramaPlayTimeout);
    expect(ApiClient.contentTimeout('漫剧', null), ApiClient.dramaPlayTimeout);
    expect(ApiClient.contentTimeout('小说', null), isNull);
    expect(ApiClient.contentTimeout('听书', null), isNull);
    const explicit = Duration(seconds: 6);
    expect(ApiClient.contentTimeout('短剧', explicit), explicit);
  });
}

class _AbortAwareClient extends http.BaseClient {
  _AbortAwareClient({required this.stallsBody});

  final bool stallsBody;
  final aborted = Completer<void>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (!request.url.path.endsWith('/detail')) {
      return Future.value(
        http.StreamedResponse(Stream.value(utf8.encode('{"code":200}')), 200),
      );
    }
    final pending = Completer<http.StreamedResponse>();
    final body = StreamController<List<int>>();
    if (stallsBody) pending.complete(http.StreamedResponse(body.stream, 200));
    (request as http.AbortableRequest).abortTrigger!.then((_) {
      aborted.complete();
      final error = http.RequestAbortedException(request.url);
      if (stallsBody) {
        body.addError(error);
        body.close().ignore();
      } else {
        pending.completeError(error);
        body.close().ignore();
      }
    });
    return pending.future;
  }
}
