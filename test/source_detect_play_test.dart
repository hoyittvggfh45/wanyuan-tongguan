import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/cf_fetch_bridge.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/source_detect.dart';
import 'package:fqapp/services/source_registry.dart' hide ContentType;

/// 取流口径回归（2026-12-18 用户定版）：取流成功能播放才算检测
/// 成功，只连通/只出分类列表不算；失败原因分开记；超时未判。
class _FakeClient extends DramaSiteContentClient {
  _FakeClient({
    this.categoryList = const [DramaSiteCategory('movie', '电影')],
    this.items = const [DramaSiteItem(id: 'v1', title: '片一', cover: '')],
    this.episodes = const [DramaSiteEpisode(videoId: 'e1', title: '第1集')],
    this.playUrl = '',
    this.categoryDelay = Duration.zero,
  });

  final List<DramaSiteCategory> categoryList;
  final List<DramaSiteItem> items;
  final List<DramaSiteEpisode> episodes;
  final String playUrl;
  final Duration categoryDelay;

  @override
  Future<List<DramaSiteCategory>> categories() async {
    if (categoryDelay > Duration.zero)
      await Future<void>.delayed(categoryDelay);
    return categoryList;
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    if (categoryDelay > Duration.zero) {
      await Future<void>.delayed(categoryDelay);
    }
    return DramaSiteCatalogPage(items: items, hasMore: false);
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async => DramaSiteDetail(
    id: seriesId,
    title: '片一',
    cover: '',
    synopsis: '',
    episodes: episodes,
  );

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: playUrl);
}

SourceEntry _entry() => const SourceEntry(
  id: 'test-site',
  name: '测试站',
  kind: SourceKind.builtinDrama,
);

void main() {
  late HttpServer server;
  late String base;

  setUpAll(() async {
    // 本地真服务器探活：关掉 flutter_test 的 mock HttpClient（恒 400）。
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final path = request.uri.path;
      final response = request.response;
      if (path == '/list.m3u8') {
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg.ts\n',
        );
      } else if (path == '/seg.ts' || path == '/movie.mp4') {
        response.statusCode = 206;
        response.headers.contentType = ContentType('video', 'mp4');
        response.add(List<int>.filled(1024, 7));
      } else if (path == '/shield.m3u8') {
        response.statusCode = 403;
        response.headers.contentType = ContentType.html;
        response.write('<html>Just a moment... cloudflare</html>');
      } else if (path == '/page.html') {
        response.headers.contentType = ContentType.html;
        response.write('<html>verify</html>');
      } else {
        response.statusCode = 404;
        response.write('nope');
      }
      await response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  Future<DetectOutcome> run(_FakeClient client, {bool verifyPlay = true}) =>
      SourceDetectService.detect(
        _entry(),
        deep: false,
        withRisk: false,
        verifyPlay: verifyPlay,
        stepTimeout: const Duration(seconds: 2),
        clientOverride: client,
      );

  test('m3u8 首分片能播才算取流成功', () async {
    final outcome = await run(_FakeClient(playUrl: '$base/list.m3u8'));
    expect(outcome.state, DetectState.ok);
    expect(outcome.playVerified, isTrue);
    expect(outcome.failReason, isEmpty);
    expect(outcome.detail, contains('能播放'));
  });

  test('直链 206 能播算成功', () async {
    final outcome = await run(_FakeClient(playUrl: '$base/movie.mp4'));
    expect(outcome.state, DetectState.ok);
  });

  test('只出分类列表未验播放不算成功', () async {
    final outcome = await run(
      _FakeClient(playUrl: '$base/movie.mp4'),
      verifyPlay: false,
    );
    expect(outcome.state, DetectState.part);
    expect(outcome.failReason, '未验播放');
  });

  test('分类空与列表空分开记', () async {
    final noCategory = await run(
      _FakeClient(categoryList: const [], items: const []),
    );
    expect(noCategory.state, DetectState.dead);
    expect(noCategory.failReason, '分类空');

    final noItems = await run(_FakeClient(items: const []));
    expect(noItems.state, DetectState.dead);
    expect(noItems.failReason, '列表空');
  });

  test('详情空与取流空分开记', () async {
    final noEpisodes = await run(_FakeClient(episodes: const []));
    expect(noEpisodes.state, DetectState.dead);
    expect(noEpisodes.failReason, '详情空');

    final noUrl = await run(_FakeClient(playUrl: ''));
    expect(noUrl.state, DetectState.dead);
    expect(noUrl.failReason, '取流空');
  });

  test('流回网页或 404 算流不可播', () async {
    final html = await run(_FakeClient(playUrl: '$base/page.html'));
    expect(html.state, DetectState.dead);
    expect(html.failReason, '流不可播');

    final missing = await run(_FakeClient(playUrl: '$base/gone.mp4'));
    expect(missing.state, DetectState.dead);
    expect(missing.failReason, '流不可播');
  });

  test('慢站超时标未判不判死', () async {
    final outcome = await SourceDetectService.detect(
      _entry(),
      deep: false,
      withRisk: false,
      verifyPlay: true,
      stepTimeout: const Duration(milliseconds: 100),
      clientOverride: _FakeClient(
        categoryDelay: const Duration(seconds: 1),
        playUrl: '$base/movie.mp4',
      ),
    );
    expect(outcome.state, DetectState.none);
    expect(outcome.failReason, contains('未判'));
  });

  test('盾挡先过盾复测：过盾能播算成功，仍挡标未判不判死', () async {
    // 过盾通道取到播放列表 + 首分片能播 → 成功。
    CfFetchBridge.debugInvoke = (url, headersJson) async {
      expect(headersJson, contains('Cookie'));
      return jsonEncode({
        'ok': true,
        'status': 200,
        'ct': 'application/vnd.apple.mpegurl',
        'b64': base64Encode(
          utf8.encode('#EXTM3U\n#EXTINF:6,\nseg.ts\n'),
        ),
        'url': url,
      });
    };
    addTearDown(() => CfFetchBridge.debugInvoke = null);
    final ok = await SourceDetectService.probePlayableStream(
      '$base/shield.m3u8',
      const {'Cookie': 'cf_clearance=x', 'Referer': 'https://x.test/'},
    );
    expect(ok.ok, isTrue);
    expect(ok.detail, contains('过盾取流成功'));

    // 过盾仍挡 → transient 未判，绝不判死（不自动删除）。
    CfFetchBridge.debugInvoke = (url, headersJson) async => null;
    final blocked = await SourceDetectService.probePlayableStream(
      '$base/shield.m3u8',
      const {},
    );
    expect(blocked.ok, isFalse);
    expect(blocked.transient, isTrue);
    expect(blocked.detail, contains('盾挡未判'));
  });

  test('py 自带过盾逻辑识别', () {
    expect(
      SourceDetectService.pyHasShieldLogic('import cloudscraper\nclass Spider: pass'),
      isTrue,
    );
    expect(
      SourceDetectService.pyHasShieldLogic("headers={'Cookie':'cf_clearance=x'}"),
      isTrue,
    );
    expect(
      SourceDetectService.pyHasShieldLogic('class Spider:\n    pass'),
      isFalse,
    );
  });

  test('挑战页正文识别', () {
    expect(
      SourceDetectService.looksShieldBody('<title>Just a moment...</title>'),
      isTrue,
    );
    expect(SourceDetectService.looksShieldBody('#EXTM3U\nseg.ts'), isFalse);
  });

  test('磁力需离线不算能直接播放', () async {
    final outcome = await run(_FakeClient(playUrl: 'magnet:?xt=urn:btih:abc'));
    expect(outcome.state, DetectState.part);
    expect(outcome.failReason, contains('磁力'));
  });
}
