// 无播放链接自动补链保存（2026-12-21 用户令：新增女优
// 番号无播放链接，详情自动补播放链接写入保存、下次能看）。
//
// 两层断言：
// ① 写回器本体（内存假执行器）：无链接写入 video_play_urls
//    标来源、磁力行不动、已有 http 行/播放列拒写、作品
//    不在库拒写、vod_id 大小写不敏感命中用库内原形落行、
//    完整库播放列为空一并填。
// ② 详情页接线：库内有作品无链接时开页自动搜线验活后
//    调写回（番号/地址/来源对位）；库内已有直链时不写。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'package:fqapp/actress/actress_adapter_http.dart';
import 'package:fqapp/actress/actress_adapter_models.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/actress_library_db.dart';
import 'package:fqapp/actress/actress_play_url_backfill.dart';
import 'package:fqapp/actress/actress_work_detail_page.dart';

import 'support/controlled_player.dart';

/// 内存假执行器：只认写回器的几条 SQL，状态真存真改，
/// 断言落在最终行集上（不碰真 sqlite，同树内既有口径）。
class _FakeExecutor implements DatabaseExecutor {
  _FakeExecutor({
    required this.videos,
    List<Map<String, String>> playRows = const [],
    this.videoColumns = const {'vod_id', 'title'},
    this.hasPlayTable = true,
  }) : playRows = [...playRows];

  /// vod_id -> 播放列值（m3u8_url / vod_play_url）。
  final Map<String, Map<String, String>> videos;
  final List<Map<String, String>> playRows;
  final Set<String> videoColumns;
  final bool hasPlayTable;

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    if (sql.contains('sqlite_master')) {
      return [
        {'name': 'videos'},
        if (hasPlayTable) {'name': 'video_play_urls'},
      ];
    }
    if (sql.contains('PRAGMA table_info("videos")')) {
      return [
        for (final column in videoColumns) {'name': column},
      ];
    }
    if (sql.contains('PRAGMA table_info("video_play_urls")')) {
      return [
        {'name': 'vod_id'},
        {'name': 'play_url'},
        {'name': 'play_from'},
      ];
    }
    if (sql.contains('SELECT vod_id FROM videos')) {
      final candidate = arguments!.first.toString().toLowerCase();
      for (final vodId in videos.keys) {
        if (vodId.toLowerCase() == candidate) {
          return [
            {'vod_id': vodId},
          ];
        }
      }
      return const [];
    }
    if (sql.contains('FROM video_play_urls')) {
      final vodId = arguments!.first.toString();
      return [
        for (final row in playRows)
          if (row['vod_id'] == vodId &&
              row['play_url']!.toLowerCase().startsWith('http'))
            {'play_url': row['play_url']},
      ];
    }
    if (sql.contains('AS value FROM videos')) {
      final column = sql.contains('"m3u8_url"') ? 'm3u8_url' : 'vod_play_url';
      final vodId = arguments!.first.toString();
      return [
        {'value': videos[vodId]?[column] ?? ''},
      ];
    }
    return const [];
  }

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) async {
    final vodId = arguments![0].toString();
    final url = arguments[1].toString();
    if (playRows.any(
      (row) => row['vod_id'] == vodId && row['play_url'] == url,
    )) {
      return 0;
    }
    playRows.add({
      'vod_id': vodId,
      'play_url': url,
      'play_from': arguments.length > 2 ? arguments[2].toString() : '',
    });
    return 1;
  }

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) async {
    final vodId = arguments!.last.toString();
    final row = videos[vodId];
    if (row == null) return 0;
    var index = 0;
    for (final column in ['m3u8_url', 'vod_play_url']) {
      if (sql.contains('"$column" = ?')) {
        row[column] = arguments[index++].toString();
      }
    }
    return 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _FakeFallback extends ActressLibraryDbFallback {
  _FakeFallback(this._handler)
    : super(
        pathResolver: () async => '/fake/女优库.db',
        opener: (path) async =>
            (String sql, [List<Object?>? args]) async =>
                const <Map<String, Object?>>[],
      );

  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) _handler;

  @override
  Future<Map<String, dynamic>> handle(Map<String, dynamic> params) =>
      _handler(params);
}

class _FakeRepository extends AppRepository {
  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async => const [CatalogCategory('all', '全部')];

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
    Map<String, String> filters = const {},
  }) async => CatalogPage(const [], page: page);

  @override
  Future<CatalogPage> searchAcross(List<String> sources, String query) async =>
      CatalogPage(const []);

  @override
  Future<void> searchAcrossProgressive(
    List<String> sources,
    String query, {
    required void Function(String source, List<Drama> items) onSite,
    bool Function()? shouldStop,
  }) async {}

  @override
  Future<String> cover(Drama drama, {bool force = false}) async => drama.cover;

  @override
  Future<DramaDetail> detail(Drama drama) async => DramaDetail(drama, const []);

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
    int route = 0,
    bool adBlock = true,
  }) async => const PlaybackPlan(url: '');
}

/// 123AV 假取数：T28-276 搜索命中、详情内联 player、
/// /stream 回真流（同 actress_detail_autosearch_test 口径）。
Future<String> _fetch(String url, Map<String, String> headers) async {
  if (url.contains('/stream')) {
    return '{"media":{"stream":"https://cdn.test/t28-276.m3u8"}}';
  }
  if (url.contains('/cn/v/')) {
    return '<html><body><h1>T28-276 在线标题</h1><script>' +
        r'''player(JSON.parse('[{\u0022number\u0022:1,\u0022name\u0022:\u00221\u0022,\u0022url\u0022:\u0022https:\\/\\/embed.test\\/e\\/T28\u0022}]')''' +
        '</script></body></html>';
  }
  if (url.contains('/cn/search') && url.contains('T28-276')) {
    return '''
<div class="card">
  <a class="card__cover" href="/cn/v/t28-276"><img class="card__img" data-src="https://img.test/p1.jpg" alt=""></a>
  <div class="card__title">T28-276 在线标题</div>
</div>
''';
  }
  return '';
}

Future<FeedProbeResponse> _probeOk(
  String url,
  Map<String, String> headers,
  Duration timeout,
) async => FeedProbeResponse(
  statusCode: 200,
  headers: const {},
  headBytes: utf8.encode('#EXTM3U\n#EXT-X-VERSION:3\n'),
);

Future<void> _until(
  WidgetTester tester,
  bool Function() ready, {
  int rounds = 60,
}) async {
  for (var i = 0; i < rounds; i++) {
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  group('写回器本体', () {
    test('无链接作品写入播放行并标来源，磁力行不动', () async {
      final db = _FakeExecutor(
        videos: {'t28-276': {}},
        playRows: [
          {
            'vod_id': 't28-276',
            'play_url': 'magnet:?xt=urn:btih:abc',
            'play_from': 'magnet',
          },
        ],
      );
      final wrote = await backfillPlayUrlWithExecutor(
        db,
        candidates: ['T28-276'],
        url: 'https://cdn.test/t28-276.m3u8',
        sourceLabel: '123AV',
      );
      expect(wrote, isTrue);
      expect(db.playRows, hasLength(2));
      expect(db.playRows.last, {
        'vod_id': 't28-276',
        'play_url': 'https://cdn.test/t28-276.m3u8',
        'play_from': '123AV',
      });
    });

    test('已有 http 播放行拒写，不追加搜线', () async {
      final db = _FakeExecutor(
        videos: {'t28-276': {}},
        playRows: [
          {
            'vod_id': 't28-276',
            'play_url': 'https://old.test/a.m3u8',
            'play_from': '8k影库',
          },
        ],
      );
      final wrote = await backfillPlayUrlWithExecutor(
        db,
        candidates: ['t28-276'],
        url: 'https://cdn.test/t28-276.m3u8',
        sourceLabel: '123AV',
      );
      expect(wrote, isFalse);
      expect(db.playRows, hasLength(1));
    });

    test('作品不在库拒写，不凭空建行', () async {
      final db = _FakeExecutor(videos: {'other-001': {}});
      final wrote = await backfillPlayUrlWithExecutor(
        db,
        candidates: ['T28-276'],
        url: 'https://cdn.test/t28-276.m3u8',
        sourceLabel: '123AV',
      );
      expect(wrote, isFalse);
      expect(db.playRows, isEmpty);
    });

    test('完整库播放列为空一并填，已有地址拒写', () async {
      final db = _FakeExecutor(
        videos: {
          't28-276': {'m3u8_url': '', 'vod_play_url': ''},
        },
        videoColumns: {'vod_id', 'title', 'm3u8_url', 'vod_play_url'},
      );
      expect(
        await backfillPlayUrlWithExecutor(
          db,
          candidates: ['t28-276'],
          url: 'https://cdn.test/t28-276.m3u8',
          sourceLabel: 'MissAV',
        ),
        isTrue,
      );
      expect(
        db.videos['t28-276']!['m3u8_url'],
        'https://cdn.test/t28-276.m3u8',
      );
      expect(
        db.videos['t28-276']!['vod_play_url'],
        'https://cdn.test/t28-276.m3u8',
      );

      final occupied = _FakeExecutor(
        videos: {
          't28-276': {'m3u8_url': 'https://old.test/a.m3u8'},
        },
        videoColumns: {'vod_id', 'title', 'm3u8_url', 'vod_play_url'},
        hasPlayTable: false,
      );
      expect(
        await backfillPlayUrlWithExecutor(
          occupied,
          candidates: ['t28-276'],
          url: 'https://cdn.test/t28-276.m3u8',
          sourceLabel: 'MissAV',
        ),
        isFalse,
      );
    });
  });

  group('详情页接线', () {
    testWidgets('库内有作品无链接：开页搜线验活后写回保存', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(420, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final calls =
          <({String vodId, String code, String url, String sourceLabel})>[];
      final player = ControlledNativePlayer();
      await tester.pumpWidget(
        MaterialApp(
          home: ActressWorkDetailPage.byCode(
            code: 'T28-276',
            title: 'T28-276',
            fallback: _FakeFallback((params) async {
              // 本地库反查：作品在库、没有任何播放链接。
              if (params['op'] == 'search') {
                return {
                  'ok': true,
                  'items': [
                    {'vodId': 't28-276', 'title': 'T28-276'},
                  ],
                };
              }
              if (params['op'] == 'detail') {
                return {
                  'ok': true,
                  'item': {
                    'vodId': 't28-276',
                    'title': 'T28-276',
                    'playUrls': const <String>[],
                    'magnetUrls': const <String>[],
                    'related': const [],
                  },
                };
              }
              return {'ok': false, 'error': '未知 op'};
            }),
            repository: _FakeRepository(),
            onlineFetch: _fetch,
            probeFetch: _probeOk,
            playerFactory: () => player,
            playUrlPrep: (url, headers) async => url,
            raceGate: const Duration(seconds: 10),
            playUrlBackfill:
                ({
                  required vodId,
                  required code,
                  required url,
                  required sourceLabel,
                }) async {
                  calls.add((
                    vodId: vodId,
                    code: code,
                    url: url,
                    sourceLabel: sourceLabel,
                  ));
                  return true;
                },
          ),
        ),
      );

      await _until(tester, () => calls.isNotEmpty);
      expect(calls, hasLength(1));
      expect(calls.single.vodId, 't28-276');
      expect(calls.single.url, 'https://cdn.test/t28-276.m3u8');
      expect(calls.single.sourceLabel, '123AV');
      // 补到的线照常自动开播。
      await _until(
        tester,
        () => player.calls.any((c) => c.contains('t28-276.m3u8')),
      );
      player.emitFirstFrame();
      await tester.pump();
      // 真出画钩子同址不重复写。
      await tester.pump(const Duration(seconds: 1));
      expect(calls, hasLength(1));
      // 等补全链后台定时器落定，不留 pending timer。
      await tester.pump(const Duration(minutes: 3));
    });

    testWidgets('库内已有直链：不写回', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(420, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var backfillCalls = 0;
      final player = ControlledNativePlayer();
      await tester.pumpWidget(
        MaterialApp(
          home: ActressWorkDetailPage.local(
            vodId: 't28-276',
            fallback: _FakeFallback((params) async {
              if (params['op'] == 'detail') {
                return {
                  'ok': true,
                  'item': {
                    'vodId': 't28-276',
                    'title': 'T28-276',
                    'pic': '',
                    'date': '',
                    'typeName': '',
                    'content': '',
                    'tags': const <String>[],
                    'actresses': const <String>[],
                    'playUrls': const ['https://old.test/a.m3u8'],
                    'playSources': const ['8k影库'],
                    'magnetUrls': const <String>[],
                    'related': const [],
                  },
                };
              }
              return {'ok': false, 'error': '未知 op'};
            }),
            repository: _FakeRepository(),
            onlineFetch: _fetch,
            probeFetch: _probeOk,
            playerFactory: () => player,
            playUrlPrep: (url, headers) async => url,
            raceGate: const Duration(seconds: 10),
            playUrlBackfill:
                ({
                  required vodId,
                  required code,
                  required url,
                  required sourceLabel,
                }) async {
                  backfillCalls++;
                  return true;
                },
          ),
        ),
      );

      await _until(
        tester,
        () => player.calls.any((c) => c.contains('old.test/a.m3u8')),
      );
      player.emitFirstFrame();
      await tester.pump(const Duration(seconds: 1));
      expect(backfillCalls, 0);
      await tester.pump(const Duration(minutes: 3));
    });
  });
}
