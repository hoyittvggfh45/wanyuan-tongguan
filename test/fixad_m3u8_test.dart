// FIXAD 智能去广告测试：交接 11 例移植到本树形状（wrap 往返、
// 电视判定、收口守卫、/fixad 路由）+ 算法夹具例（期望值取自
// 原版 JS 在 node 下的金标准实测，见 juhe_fixad_20261203/
// golden_run.mjs 与 golden_*.json）。
//
// 说明：本机无 Dart SDK，本文件只写未跑，待 CI 的 dart-gate 跑。
// 与 local_media_proxy_test 同口径：不初始化
// TestWidgetsFlutterBinding（它装的假 HttpClient 会拦真回环
// 请求），SharedPreferences 只用内存打桩。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/services/fixad_algorithm.dart';
import 'package:fqapp/services/fixad_m3u8.dart';
import 'package:fqapp/services/local_media_proxy.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 内存喂数的取数桩：routes 的键是 URL，值是正文（200）或抛错。
FixAdFetcher _stubFetch(Map<String, String> routes) {
  return (url, headers, {required followRedirects}) async {
    final body = routes[url];
    if (body == null) throw StateError('no route: $url');
    return (statusCode: 200, headers: const <String, String>{}, body: body);
  };
}

/// 真 HttpClient（flutter_test 假 HttpClient 回 400，既有路由
/// 用例在本机同败）：新用例走 runZoned 拿真客户端打回环。
HttpClient _realClient() => HttpOverrides.runZoned(
  () => HttpClient(),
  createHttpClient: (context) => _RealHttpOverrides().createHttpClient(context),
);

class _RealHttpOverrides extends HttpOverrides {}

int _segCount(String m3u8) =>
    m3u8.split('\n').where((l) => l.contains('#EXTINF')).length;

const _smoke1 = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:0
#EXTINF:5,
aaa.ts
#EXTINF:5,
bbb.ts
#EXT-X-DISCONTINUITY
#EXTINF:5,
ccc.ts
#EXTINF:5,
ddd.ts
#EXT-X-DISCONTINUITY
#EXTINF:5,
eee.ts
#EXTINF:5,
fff.ts
#EXT-X-ENDLIST
''';

const _realistic = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:10
#EXT-X-MEDIA-SEQUENCE:0
#EXTINF:3.75,
https://ads.example.com/pre/a1.ts
#EXTINF:3.75,
https://ads.example.com/pre/a2.ts
#EXTINF:10,
https://cdn.example.com/show/s01.ts
#EXTINF:10,
https://cdn.example.com/show/s02.ts
#EXTINF:10,
https://cdn.example.com/show/s03.ts
#EXTINF:10,
https://cdn.example.com/show/s04.ts
#EXTINF:10,
https://cdn.example.com/show/s05.ts
#EXTINF:10,
https://cdn.example.com/show/s06.ts
#EXTINF:10,
https://cdn.example.com/show/s07.ts
#EXTINF:10,
https://cdn.example.com/show/s08.ts
#EXTINF:10,
https://cdn.example.com/show/s09.ts
#EXTINF:10,
https://cdn.example.com/show/s10.ts
#EXTINF:10,
https://cdn.example.com/show/s11.ts
#EXTINF:10,
https://cdn.example.com/show/s12.ts
#EXT-X-ENDLIST
''';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FixAdService.instance.resetForTest();
    FixAdService.fetchOverride = _stubFetch(const {});
  });

  group('算法夹具（金标准对照）', () {
    test('smoke1：等大块不误删（防误删总闸）', () async {
      const url = 'http://h/v.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: _smoke1}),
      );
      expect(r.removedTs, 0);
      expect(_segCount(r.text), 6);
      expect(r.text, contains('ccc.ts'));
    });

    test('smoke2：master 嵌套跟进 + 相对分片绝对化', () async {
      const master = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000
sub/list.m3u8
''';
      const url = 'http://h/master.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: master, 'http://h/sub/list.m3u8': _smoke1}),
      );
      expect(r.removedTs, 0);
      expect(_segCount(r.text), 6);
      expect(r.text, contains('http://h/sub/ccc.ts'));
    });

    test('smoke3：加密清单 KEY URI 绝对化', () async {
      const body = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-KEY:METHOD=AES-128,URI="key1.bin",IV=0x00000000000000000000000000000001
#EXTINF:3,
seg1.ts
#EXTINF:3,
seg2.ts
#EXT-X-KEY:METHOD=AES-128,URI="key2.bin",IV=0x00000000000000000000000000000002
#EXTINF:6,
seg3.ts
#EXTINF:6,
seg4.ts
#EXTINF:6,
seg5.ts
#EXTINF:6,
seg6.ts
#EXTINF:6,
seg7.ts
#EXT-X-ENDLIST
''';
      const url = 'https://cdn.example.com/v/playlist.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: body}),
      );
      expect(_segCount(r.text), 7 - r.removedTs);
      expect(r.text, contains('URI="https://cdn.example.com/v/key2.bin"'));
    });

    test('真实形态：跨 host 前贴 2 段被删，正片 12 段全留', () async {
      const url = 'https://cdn.example.com/show/ep1.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: _realistic}),
      );
      expect(r.removedTs, 2);
      expect(r.removedSec, 7.5);
      expect(_segCount(r.text), 12);
      expect(r.text, isNot(contains('ads.example.com')));
    });

    test('8k同目录拼接贴片：断点短块整数时长被删，正片全留', () async {
      // 2026-12-21 用户截图 081326-100 的8k线路：广告与正片
      // 同host同目录顺序命名、整数时长、6段——旧四级全漏。
      final b = StringBuffer(
        '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n'
        '#EXT-X-MEDIA-SEQUENCE:0\n',
      );
      for (var i = 0; i < 6; i++) {
        b.writeln('#EXTINF:2.500000,');
        b.writeln('https://cdn.example.com/20261217/abc/${1000 + i}.ts');
      }
      b.writeln('#EXT-X-DISCONTINUITY');
      for (var i = 0; i < 200; i++) {
        b.writeln('#EXTINF:6.000000,');
        b.writeln('https://cdn.example.com/20261217/abc/${2000 + i}.ts');
      }
      b.writeln('#EXT-X-ENDLIST');
      const url = 'https://cdn.example.com/20261217/abc/index.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: b.toString()}),
      );
      expect(r.removedTs, 6);
      expect(r.removedSec, 15);
      expect(_segCount(r.text), 200);
      expect(r.text, isNot(contains('/1000.ts')));
      expect(r.text, contains('/2000.ts'));
    });

    test('8k无断点拼接贴片：片头异时长段被删', () async {
      final b = StringBuffer(
        '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:0\n',
      );
      for (var i = 0; i < 3; i++) {
        b.writeln('#EXTINF:4.000000,');
        b.writeln('https://cdn.example.com/v/${100 + i}.ts');
      }
      for (var i = 0; i < 200; i++) {
        b.writeln('#EXTINF:6.000000,');
        b.writeln('https://cdn.example.com/v/${1000 + i}.ts');
      }
      b.writeln('#EXT-X-ENDLIST');
      const url = 'https://cdn.example.com/v/index.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: b.toString()}),
      );
      expect(r.removedTs, 3);
      expect(_segCount(r.text), 200);
    });

    test('拼接级守卫：正片时长天然多变不误删片头', () async {
      final b = StringBuffer(
        '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:0\n',
      );
      for (var i = 0; i < 100; i++) {
        b.writeln('#EXTINF:${4 + (i % 5)}.000000,');
        b.writeln('https://cdn.example.com/v/${1000 + i}.ts');
      }
      b.writeln('#EXT-X-ENDLIST');
      const url = 'https://cdn.example.com/v/index.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: b.toString()}),
      );
      expect(r.removedTs, 0);
      expect(_segCount(r.text), 100);
    });

    test('8k截图型：master嵌套+广告块前后重复夹正片全删', () async {
      // 2026-12-22用户截图8k-5609771实取结构：master只指子
      // 清单，子清单广告块9段25.76s、正片20段60s、同广告块
      // 原样重复、正片61段181.8s，总293s。旧拼接门槛300/240
      // 全卡住、清洗整体30s超时慢CDN降级透传，广告原样播。
      String seg(String dir, String name) =>
          'https://2612.example.com/$dir/hls/$name.ts';
      final b = StringBuffer(
        '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n'
        '#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MEDIA-SEQUENCE:0\n'
        '#EXT-X-KEY:METHOD=NONE\n',
      );
      void adBlock() {
        for (var i = 0; i < 8; i++) {
          b.writeln('#EXTINF:3,');
          b.writeln(seg('20261009/ad', 'a$i'));
        }
        b.writeln('#EXTINF:1.76,');
        b.writeln(seg('20261009/ad', 'a8'));
      }

      void mainBlock(int start, int count, double last) {
        for (var i = 0; i < count - 1; i++) {
          b.writeln('#EXTINF:${2.8 + (i % 5) * 0.2},');
          b.writeln(seg('20261218/main', 'm${start + i}'));
        }
        b.writeln('#EXTINF:$last,');
        b.writeln(seg('20261218/main', 'm${start + count - 1}'));
      }

      adBlock();
      b.writeln('#EXT-X-DISCONTINUITY\n#EXT-X-KEY:METHOD=NONE');
      mainBlock(0, 20, 3.0);
      b.writeln('#EXT-X-DISCONTINUITY\n#EXT-X-KEY:METHOD=NONE');
      adBlock();
      b.writeln('#EXT-X-DISCONTINUITY\n#EXT-X-KEY:METHOD=NONE');
      mainBlock(20, 61, 3.0);
      b.writeln('#EXT-X-ENDLIST');
      const master =
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1500000\n'
          '/20261218/main/hls/index.m3u8\n';
      const url = 'https://2612.example.com/20261218/main/index.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({
          url: master,
          'https://2612.example.com/20261218/main/hls/index.m3u8': b.toString(),
        }),
      );
      expect(r.removedTs, 18);
      expect(_segCount(r.text), 81);
      expect(r.text, isNot(contains('/ad/')));
      expect(r.text, contains('/main/'));
    });

    test('直播滚动清单（无 ENDLIST）原样返回', () async {
      const live = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:100
#EXTINF:6,
live100.ts
#EXTINF:6,
live101.ts
#EXTINF:6,
live102.ts
''';
      const url = 'http://h/live.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: live}),
      );
      expect(r.removedTs, 0);
      expect(_segCount(r.text), 3);
      expect(r.text, contains('live100.ts'));
    });

    test('哈希命名清单（≥20 字符十六进制名）白名单不清洗', () async {
      final hashBody = StringBuffer('#EXTM3U\n#EXT-X-TARGETDURATION:10\n');
      for (var i = 0; i < 10; i++) {
        hashBody.writeln('#EXTINF:10,');
        hashBody.writeln('a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d${i}ab.ts');
      }
      hashBody.writeln('#EXT-X-ENDLIST');
      const url = 'http://h/hash.m3u8';
      final r = await fixAdM3u8Ai(
        url,
        const {},
        fetch: _stubFetch({url: hashBody.toString()}),
      );
      expect(r.removedTs, 0);
      expect(_segCount(r.text), 10);
    });
  });

  group('wrap 往返（交接例 1、2）', () {
    test('m3u8 包裹：query 可解回原 url 与 headers', () {
      final wrapped = FixAdService.wrapFixAdUrl(
        'https://cdn.example.com/v/1.m3u8?token=ab',
        {'User-Agent': 'UA', 'Referer': 'https://r.example.com/'},
        9978,
      );
      expect(wrapped, isNotNull);
      final uri = Uri.parse(wrapped!);
      expect(uri.path, '/fixad');
      expect(
        uri.queryParameters['url'],
        'https://cdn.example.com/v/1.m3u8?token=ab',
      );
      final headers =
          jsonDecode(uri.queryParameters['headers']!) as Map<String, dynamic>;
      expect(headers['User-Agent'], 'UA');
      expect(headers['Referer'], 'https://r.example.com/');
    });

    test('非 m3u8 返回 null', () {
      expect(
        FixAdService.wrapFixAdUrl(
          'https://cdn.example.com/v/1.mp4',
          const {},
          9978,
        ),
        isNull,
      );
      expect(FixAdService.isM3u8Url('https://x/v.M3U8?a=1'), isTrue);
      expect(FixAdService.isM3u8Url('https://x/v.mp4'), isFalse);
    });
  });

  group('isLivePlaylist（交接例 3、4、5）', () {
    test('点播清单（有 ENDLIST）不是直播', () {
      expect(FixAdService.isLivePlaylist(_smoke1), isFalse);
    });

    test('滚动清单（无 ENDLIST）是直播', () {
      expect(
        FixAdService.isLivePlaylist('#EXTM3U\n#EXTINF:6,\na.ts\n'),
        isTrue,
      );
    });

    test('master（无 EXTINF）不是直播', () {
      expect(
        FixAdService.isLivePlaylist(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nsub.m3u8\n',
        ),
        isFalse,
      );
    });
  });

  group('applyToSource 收口（交接例 6、7、8 + 终端兜底）', () {
    EpisodeSource src(String url) => EpisodeSource(
      url,
      '',
      [
        EpisodeVariant(
          name: '高清',
          url: url.replaceFirst('1.m3u8', '1-hd.m3u8'),
          keyHex: '',
          height: 720,
        ),
      ],
      false,
      const [],
      const {'User-Agent': 'UA'},
      '',
      false,
    );

    test('开关显式关：原样返回同一实例（零变化自证）', () async {
      await FixAdPreference.setEnabled(false);
      final source = src('https://cdn.example.com/v/1.m3u8');
      final out = await FixAdService.instance.applyToSource(source);
      expect(identical(out, source), isTrue);
    });

    test('默认开：没设过开关也包 /fixad（广告字幕定根）', () async {
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      final out = await FixAdService.instance.applyToUrl(
        'https://cdn.example.com/v/1.m3u8',
        const {},
      );
      expect(Uri.parse(out).path, '/fixad');
      final mp4 = await FixAdService.instance.applyToUrl(
        'https://cdn.example.com/v/1.mp4',
        const {},
      );
      expect(mp4, 'https://cdn.example.com/v/1.mp4');
    });

    test('内嵌终端兜底：包裹地址失败回告后同址一次性直连原链', () async {
      await FixAdPreference.setEnabled(true);
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      const raw = 'https://cdn.example.com/v/embedded.m3u8';
      final wrapped = await FixAdService.instance.applyToUrl(raw, const {});
      expect(Uri.parse(wrapped).path, '/fixad');
      expect(FixAdService.instance.noteWrappedFailed(wrapped), isTrue);
      // 下一次同址收口放行原链（带广告但能播），只放一次。
      expect(await FixAdService.instance.applyToUrl(raw, const {}), raw);
      final rewrapped = await FixAdService.instance.applyToUrl(raw, const {});
      expect(Uri.parse(rewrapped).path, '/fixad');
      // 非包裹地址不认，调用方照旧换线。
      expect(FixAdService.instance.noteWrappedFailed(raw), isFalse);
      expect(FixAdService.instance.noteWrappedFailed(null), isFalse);
    });

    test('开关开 + 非 m3u8：原样返回', () async {
      await FixAdPreference.setEnabled(true);
      final source = src('https://cdn.example.com/v/1.mp4');
      final out = await FixAdService.instance.applyToSource(source);
      expect(identical(out, source), isTrue);
    });

    test('开关开 + 回环地址：原样返回（不二次包裹）', () async {
      await FixAdPreference.setEnabled(true);
      final source = src('http://127.0.0.1:9978/r/tok/v/1.m3u8');
      final out = await FixAdService.instance.applyToSource(source);
      expect(identical(out, source), isTrue);
    });

    test('开关开 + m3u8：主地址与 variant 同包，originalUrl 存档', () async {
      await FixAdPreference.setEnabled(true);
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      final source = src('https://cdn.example.com/v/1.m3u8');
      final out = await FixAdService.instance.applyToSource(source);
      expect(identical(out, source), isFalse);
      final uri = Uri.parse(out.url);
      expect(uri.path, '/fixad');
      expect(uri.queryParameters['url'], 'https://cdn.example.com/v/1.m3u8');
      expect(out.originalUrl, 'https://cdn.example.com/v/1.m3u8');
      expect(out.headers, source.headers);
      final variantUri = Uri.parse(out.variants.single.url);
      expect(variantUri.path, '/fixad');
      expect(
        variantUri.queryParameters['url'],
        'https://cdn.example.com/v/1-hd.m3u8',
      );
    });

    test('带 Referer 防盗链头：照DS也包 fixad，头保留不放行广告', () async {
      await FixAdPreference.setEnabled(true);
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      final source = EpisodeSource(
        'https://cdn.example.com/v/1.m3u8',
        '',
        const [],
        false,
        const [],
        const {'Referer': 'https://site.example.com/'},
        '',
        false,
      );
      final out = await FixAdService.instance.applyToSource(source);
      expect(Uri.parse(out.url).path, '/fixad');
      expect(out.headers, source.headers);
    });

    test('终端兜底：被包裹源失败回告后，下一次取源一次性直连原地址', () async {
      await FixAdPreference.setEnabled(true);
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      final source = src('https://cdn.example.com/v/1.m3u8');
      final wrapped = await FixAdService.instance.applyToSource(source);
      expect(Uri.parse(wrapped.url).path, '/fixad');
      FixAdService.instance.noteInvalidated(wrapped);
      final bypassed = await FixAdService.instance.applyToSource(source);
      expect(identical(bypassed, source), isTrue);
      // 标记一次性：再下一次恢复包裹。
      final rewrapped = await FixAdService.instance.applyToSource(source);
      expect(Uri.parse(rewrapped.url).path, '/fixad');
    });
  });

  group('/fixad 路由（交接例 9、10、11 + 降级）', () {
    Future<HttpClientResponse> getFixAd(String path) async {
      await LocalMediaProxy.instance.start();
      final port = LocalMediaProxy.instance.port!;
      final client = HttpClient();
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      request.followRedirects = false;
      return request.close();
    }

    tearDown(() => LocalMediaProxy.instance.stop());

    test('缺 url 参数 → 400', () async {
      final response = await getFixAd('/fixad');
      expect(response.statusCode, 400);
    });

    test('非 http(s) url → 400', () async {
      final response = await getFixAd(
        '/fixad?url=${Uri.encodeComponent('file:///etc/passwd')}',
      );
      expect(response.statusCode, 400);
    });

    test('取数失败 → 302 透传（路由闸，去广告不阻断播放）', () async {
      FixAdService.fetchOverride = _stubFetch(const {});
      final response = await getFixAd(
        '/fixad?url=${Uri.encodeComponent('https://up.example.com/v.m3u8')}',
      );
      expect(response.statusCode, 302);
      expect(response.headers.value('location'), contains('/r/'));
    });

    test('清洗清单带头重写：分片与密钥都进本机代理会话', () async {
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      const text =
          '#EXTM3U\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/k.key"\n'
          '#EXTINF:6,\nhttps://cdn.example.com/v/s01.ts\n#EXT-X-ENDLIST\n';
      final out = LocalMediaProxy.instance.rewriteCleanedPlaylist(text, const {
        'Referer': 'https://site.example.com/',
      }, 'https://cdn.example.com/v/index.m3u8');
      expect(out, contains('/r/'));
      expect(out, isNot(contains('https://cdn.example.com/v/s01.ts')));
      expect(out, isNot(contains('https://cdn.example.com/k.key')));
    });

    test('带头清洗：分片重写本机代理带头转发，不裸链不放行广告', () async {
      const up = 'https://cdn.example.com/show/ep2.m3u8';
      FixAdService.fetchOverride = _stubFetch({up: _realistic});
      final headers = Uri.encodeComponent(
        jsonEncode({'Referer': 'https://site.example.com/'}),
      );
      final response = await getFixAd(
        '/fixad?url=${Uri.encodeComponent(up)}&headers=$headers',
      );
      expect(response.statusCode, 200);
      final body = await response.transform(utf8.decoder).join();
      expect(_segCount(body), 12);
      expect(body, isNot(contains('ads.example.com')));
      expect(body, contains('/r/'));
      expect(body, isNot(contains('https://cdn.example.com/show/s01.ts')));
    });

    test('ADN-424 型：master 嵌套+异目录贴片9段26秒全删', () async {
      // 2026-12-22 用户截图：作品榜 ADN-424 lsp 线片头
      // 开元棋牌贴片没跳过。实取清单形态：master 指子清单，
      // 子清单头 9 段异目录（/20261216/…）共 26.067 秒，
      // DISCONTINUITY 后正片同目录 3 秒段。算法本体须全删。
      const master = 'https://lsbbf2.example.com/20230910/oS7JEHPJ/index.m3u8';
      const subUrl =
          'https://lsbbf2.example.com/20230910/oS7JEHPJ/1000kb/hls/index.m3u8';
      final adDurs = [5.0, 2.5, 2.5, 2.5, 2.5, 5.0, 2.5, 2.5, 1.067];
      final b = StringBuffer(
        '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n',
      );
      for (var i = 0; i < adDurs.length; i++) {
        b.writeln('#EXTINF:${adDurs[i]},');
        b.writeln('/20261216/Mfknki3X/870kb/hls/ad$i.ts');
      }
      b.writeln('#EXT-X-DISCONTINUITY');
      for (var i = 0; i < 120; i++) {
        b.writeln('#EXTINF:3.0,');
        b.writeln('/20230910/oS7JEHPJ/1000kb/hls/main$i.ts');
      }
      b.writeln('#EXT-X-ENDLIST');
      final r = await fixAdM3u8Ai(
        master,
        const {},
        fetch: _stubFetch({
          master:
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\n'
              '/20230910/oS7JEHPJ/1000kb/hls/index.m3u8\n',
          subUrl: b.toString(),
        }),
      );
      expect(r.removedTs, 9);
      expect(r.removedSec, closeTo(26.1, 0.05));
      expect(r.text, isNot(contains('Mfknki3X')));
      expect(_segCount(r.text), 120);
    });

    test('取清单失败重试一次：首取抛错次取成功照常清洗', () async {
      const up = 'https://cdn.example.com/show/retry.m3u8';
      var calls = 0;
      final r = await fixAdM3u8Ai(
        up,
        const {},
        fetch: (url, headers, {required followRedirects}) async {
          calls++;
          if (calls == 1) throw StateError('boom');
          return (
            statusCode: 200,
            headers: const <String, String>{},
            body: _realistic,
          );
        },
      );
      expect(calls, greaterThanOrEqualTo(2));
      expect(r.text, isNot(contains('ads.example.com')));
    });

    test('HEAD 探针不透传原链：跑清洗回头、随后 GET 命中缓存', () async {
      const up = 'https://cdn.example.com/show/head.m3u8';
      FixAdService.fetchOverride = _stubFetch({up: _realistic});
      await LocalMediaProxy.instance.start();
      final port = LocalMediaProxy.instance.port!;
      final client = _realClient();
      final headReq = await client.headUrl(
        Uri.parse(
          'http://127.0.0.1:$port/fixad?url=${Uri.encodeComponent(up)}',
        ),
      );
      headReq.followRedirects = false;
      final headRes = await headReq.close();
      expect(headRes.statusCode, 200);
      expect(headRes.headers.value('location'), isNull);
      final getReq = await client.getUrl(
        Uri.parse(
          'http://127.0.0.1:$port/fixad?url=${Uri.encodeComponent(up)}',
        ),
      );
      getReq.followRedirects = false;
      final response = await getReq.close();
      expect(response.statusCode, 200);
      final body = await response.transform(utf8.decoder).join();
      expect(body, isNot(contains('ads.example.com')));
    });

    test('预清洗：applyToUrl prewarmFirst 先清洗进缓存', () async {
      await FixAdPreference.setEnabled(true);
      await LocalMediaProxy.instance.start();
      addTearDown(() => LocalMediaProxy.instance.stop());
      const up = 'https://cdn.example.com/show/prewarm.m3u8';
      var fetches = 0;
      FixAdService.fetchOverride =
          (url, headers, {required followRedirects}) async {
            fetches++;
            return (
              statusCode: 200,
              headers: const <String, String>{},
              body: _realistic,
            );
          };
      final wrapped = await FixAdService.instance.applyToUrl(
        up,
        const {},
        prewarmFirst: true,
      );
      expect(FixAdService.isWrappedUrl(wrapped), isTrue);
      expect(FixAdService.isWrappedUrl(up), isFalse);
      expect(fetches, greaterThanOrEqualTo(1));
      // 预清洗已进缓存：路由请求不再取上游。
      final before = fetches;
      final port = LocalMediaProxy.instance.port!;
      final client = _realClient();
      final req = await client.getUrl(Uri.parse(wrapped));
      req.followRedirects = false;
      final res = await req.close();
      expect(res.statusCode, 200);
      final body = await res.transform(utf8.decoder).join();
      expect(body, isNot(contains('ads.example.com')));
      expect(fetches, before);
      expect(port, isPositive);
    });

    test('正常路径：200 回清洗后清单（前贴已删）', () async {
      const up = 'https://cdn.example.com/show/ep1.m3u8';
      FixAdService.fetchOverride = _stubFetch({up: _realistic});
      final response = await getFixAd('/fixad?url=${Uri.encodeComponent(up)}');
      expect(response.statusCode, 200);
      final body = await response.transform(utf8.decoder).join();
      expect(_segCount(body), 12);
      expect(body, isNot(contains('ads.example.com')));
    });
  });
}
