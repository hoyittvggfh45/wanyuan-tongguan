import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/tmdb/tmdb_config.dart';
import 'package:fqapp/tmdb/tmdb_service.dart';

String _searchBody() => jsonEncode({
  'results': [
    {
      'id': 42,
      'media_type': 'movie',
      'title': '凡人修仙传',
      'original_title': '凡人修仙传',
      'release_date': '2025-01-01',
      'vote_average': 9.0,
    },
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<SharedPreferences> freshPrefs() async {
    SharedPreferences.setMockInitialValues({});
    return SharedPreferences.getInstance();
  }

  test('内置池免填可用，available 不依赖用户 key', () {
    const config = TmdbConfig();
    expect(config.configured, isFalse);
    expect(config.available, isTrue);
    expect(TmdbConfig.builtinApiKeys.length, greaterThanOrEqualTo(2));
  });

  test('长 token 走 Bearer 头且 URI 不带 api_key', () {
    final token = TmdbConfig.builtinApiKeys.firstWhere(
      TmdbConfig.isBearerToken,
    );
    final config = TmdbConfig(apiKey: token);
    expect(config.authHeaders['Authorization'], startsWith('Bearer '));
    expect(
      config.searchMultiUri('凡人').queryParameters.containsKey('api_key'),
      isFalse,
    );
    const short = TmdbConfig(apiKey: 'short-key');
    expect(short.authHeaders, isEmpty);
    expect(short.searchMultiUri('凡人').queryParameters['api_key'], 'short-key');
  });

  test('Worker 形态 URI 与 worker 路由对齐且不带 api_key', () {
    const config = TmdbConfig(workerBase: 'https://w.example.dev');
    final worker = config.forWorker();
    expect(worker.searchMultiUri('凡人').path, '/tmdb/search/multi');
    expect(worker.detailUri('tv', 7).path, '/tmdb/tv/7');
    expect(worker.seasonUri(7, 2).path, '/tmdb/tv/7/season/2');
    expect(worker.configurationUri().path, '/tmdb/configuration');
    expect(
      worker.searchMultiUri('凡人').queryParameters.containsKey('api_key'),
      isFalse,
    );
  });

  test('无用户 key 时走内置池第一枚命中', () async {
    final seenKeys = <String?>[];
    final service = TmdbService(
      client: MockClient((request) async {
        seenKeys.add(request.url.queryParameters['api_key']);
        if (request.url.path.contains('/search/')) {
          return http.Response.bytes(utf8.encode(_searchBody()), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('{}', 200);
      }),
    );
    final meta = await service.fetchMetadata(
      title: '凡人修仙传',
      config: const TmdbConfig(),
      prefs: await freshPrefs(),
    );
    expect(meta?.tmdbId, 42);
    expect(seenKeys.first, TmdbConfig.builtinApiKeys.first);
  });

  test('内置池第一枚失效自动轮换下一枚', () async {
    final seenKeys = <String?>[];
    final service = TmdbService(
      client: MockClient((request) async {
        final key = request.url.queryParameters['api_key'];
        seenKeys.add(key);
        if (key == TmdbConfig.builtinApiKeys.first) {
          return http.Response('{}', 401);
        }
        if (request.url.path.contains('/search/')) {
          return http.Response.bytes(utf8.encode(_searchBody()), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('{}', 200);
      }),
    );
    final meta = await service.fetchMetadata(
      title: '凡人修仙传',
      config: const TmdbConfig(),
      prefs: await freshPrefs(),
    );
    expect(meta?.tmdbId, 42);
    expect(seenKeys, contains(TmdbConfig.builtinApiKeys[1]));
  });

  test('用户自填 key 优先覆盖内置池', () async {
    final seenKeys = <String?>[];
    final service = TmdbService(
      client: MockClient((request) async {
        seenKeys.add(request.url.queryParameters['api_key']);
        if (request.url.path.contains('/search/')) {
          return http.Response.bytes(utf8.encode(_searchBody()), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('{}', 200);
      }),
    );
    final meta = await service.fetchMetadata(
      title: '凡人修仙传',
      config: const TmdbConfig(apiKey: 'user-own-key'),
      prefs: await freshPrefs(),
    );
    expect(meta?.tmdbId, 42);
    expect(seenKeys.every((k) => k == 'user-own-key'), isTrue);
  });

  test('Worker 配置时优先走 Worker 且不带 key', () async {
    final hosts = <String>[];
    final service = TmdbService(
      client: MockClient((request) async {
        hosts.add(request.url.host);
        expect(request.url.queryParameters.containsKey('api_key'), isFalse);
        if (request.url.path.contains('/search/')) {
          return http.Response.bytes(utf8.encode(_searchBody()), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('{}', 200);
      }),
    );
    final meta = await service.fetchMetadata(
      title: '凡人修仙传',
      config: const TmdbConfig(workerBase: 'https://w.example.dev'),
      prefs: await freshPrefs(),
    );
    expect(meta?.tmdbId, 42);
    expect(hosts.every((h) => h == 'w.example.dev'), isTrue);
  });

  test('全池失效降级无 key 源，无果返回 null 不抛', () async {
    final service = TmdbService(
      client: MockClient((request) async => http.Response('{}', 500)),
    );
    final meta = await service.fetchMetadata(
      title: '凡人修仙传',
      config: const TmdbConfig(),
      prefs: await freshPrefs(),
    );
    expect(meta, isNull);
  });

  test('搜索无果不逐枚轮换内置 key，直接降级', () async {
    final searchKeys = <String?>[];
    final service = TmdbService(
      client: MockClient((request) async {
        if (request.url.path.contains('/search/')) {
          searchKeys.add(request.url.queryParameters['api_key']);
          return http.Response(
            jsonEncode({'results': <dynamic>[]}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{}', 500);
      }),
    );
    final meta = await service.fetchMetadata(
      title: '查无此片xyz',
      typeHint: 'movie',
      config: const TmdbConfig(),
      prefs: await freshPrefs(),
    );
    expect(meta, isNull);
    expect(searchKeys.length, 1);
  });

  test('内置池第一枚限流 429 轮换下一枚', () async {
    final seenKeys = <String?>[];
    final service = TmdbService(
      client: MockClient((request) async {
        final key = request.url.queryParameters['api_key'];
        seenKeys.add(key);
        if (key == TmdbConfig.builtinApiKeys.first) {
          return http.Response('{}', 429);
        }
        if (request.url.path.contains('/search/')) {
          return http.Response.bytes(utf8.encode(_searchBody()), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('{}', 200);
      }),
    );
    final meta = await service.fetchMetadata(
      title: '凡人修仙传',
      config: const TmdbConfig(),
      prefs: await freshPrefs(),
    );
    expect(meta?.tmdbId, 42);
    expect(seenKeys, contains(TmdbConfig.builtinApiKeys[1]));
  });
}
