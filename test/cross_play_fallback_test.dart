import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_online_parse.dart';
import 'package:fqapp/actress/actress_online_sources.dart';
import 'package:fqapp/actress/cross_play_fallback.dart';

class _FakeSource extends ActressOnlineSource {
  const _FakeSource();

  @override
  String get id => 'fake';
  @override
  String get label => '假源';
  @override
  String get site => 'https://example.com';
  @override
  List<OnlineTabOption> get primaryTabs => const [];
  @override
  List<OnlineTabOption> get secondaryTabs => const [];
  @override
  String get defaultPrimaryId => '';
  @override
  String get defaultSecondaryId => '';

  @override
  Future<List<OnlineVideoCard>> fetchCards({
    required String primaryId,
    required String secondaryId,
    required String query,
    required int page,
    required ActressOnlineFetch fetch,
    ActressOnlinePostJsonFetch? postJsonFetch,
  }) async => [
    const OnlineVideoCard(
      pageUrl: 'https://example.com/v/other',
      title: 'ABCD-999 别的片',
    ),
    const OnlineVideoCard(
      pageUrl: 'https://example.com/v/hit',
      title: 'SSIS-123 命中片',
    ),
  ];

  @override
  Future<ActressOnlinePlay> resolvePlay(
    OnlineVideoCard card, {
    required ActressOnlineFetch fetch,
  }) async => const ActressOnlinePlay(
    streamUrl: 'https://cdn.example.com/online.m3u8',
    headers: {'Referer': 'https://example.com/'},
    detail: OnlineDetailInfo(title: 'SSIS-123'),
  );
}

void main() {
  test('标题提番号，无番号回 null 不串片', () {
    expect(crossPlayCode(title: 'SSIS-123 某作品'), 'SSIS-123');
    expect(crossPlayCode(title: '普通电视剧 第一集'), isNull);
  });

  test('按番号查演员库数据库线路逐条成线同址去重', () async {
    final lines = await actressDbCrossLines(
      'SSIS-123',
      handle: (request) async {
        if (request['op'] == 'search') {
          return {
            'ok': true,
            'items': [
              {'vodId': 'ABCD-999', 'title': '别的'},
              {'vodId': 'ssis-123', 'title': 'SSIS-123'},
            ],
          };
        }
        return {
          'ok': true,
          'item': {
            'playUrls': [
              {'url': 'https://cdn.example.com/db1.m3u8', 'play_from': '8k影库'},
              'https://cdn.example.com/db1.m3u8',
              'magnet:?xt=urn:btih:abc',
              'https://cdn.example.com/db2.mp4',
            ],
          },
        };
      },
    );
    expect(lines.map((line) => line.url), [
      'https://cdn.example.com/db1.m3u8',
      'https://cdn.example.com/db2.mp4',
    ]);
    expect(lines.first.label, contains('8k影库'));
  });

  test('在线搜索只认同番号卡，带原头', () async {
    final lines = await onlineCrossLines(
      'SSIS-123',
      sources: const [_FakeSource()],
      fetch: (url, headers) async => '',
    );
    expect(lines, hasLength(1));
    expect(lines.single.url, 'https://cdn.example.com/online.m3u8');
    expect(lines.single.headers['Referer'], 'https://example.com/');
  });

  test('互通全集数据库在前在线在后，已试地址不回锅', () async {
    final lines = await crossPlayLines(
      'SSIS-123',
      handle: (request) async => request['op'] == 'search'
          ? {
              'ok': true,
              'items': [
                {'vodId': 'SSIS-123', 'title': 'SSIS-123'},
              ],
            }
          : {
              'ok': true,
              'item': {
                'playUrls': ['https://cdn.example.com/db1.m3u8'],
              },
            },
      sources: const [_FakeSource()],
      fetch: (url, headers) async => '',
      excludeUrls: {'https://cdn.example.com/db1.m3u8'},
    );
    expect(lines.map((line) => line.url), [
      'https://cdn.example.com/online.m3u8',
    ]);
  });
}
