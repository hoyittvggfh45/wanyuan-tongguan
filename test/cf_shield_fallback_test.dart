import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/cf_fetch_bridge.dart';
import 'package:fqapp/services/local_media_proxy.dart';

/// 取流过盾兜底（2026-12-07，用户实报 MissAV「等待首帧 403 / 2004」）。
///
/// 片源 CDN 按客户端指纹挡请求：Dart/OkHttp 带什么 Referer、UA 都回
/// Cloudflare 403（真网实测：同一地址 requests 一律 403、cloudscraper
/// 会话 200）。这里验三件事：
/// 1. 盾页判定不把普通 403 误当盾；
/// 2. 过盾通道的回包解析（base64 → 字节、状态、类型）；
/// 3. 本地代理真跑一遍：上游 403 盾页 → 换通道拿回分片字节，且第二条
///    请求不再重复打上游（会话已记住）。
void main() {
  group('盾页判定', () {
    test('403 + cf-ray 且正文是盾页：判定为盾', () {
      expect(
        looksLikeCloudflareBlocked(
          403,
          {'cf-ray': '8a1b2c'},
          utf8.encode('<html><title>Attention Required! | Cloudflare</title>'),
        ),
        isTrue,
      );
    });

    test('503 + server: cloudflare：判定为盾', () {
      expect(
        looksLikeCloudflareBlocked(503, {'server': 'cloudflare'}, null),
        isTrue,
      );
    });

    test('403 但没有任何盾特征：不当盾（别把签名过期也拿去换通道）', () {
      expect(
        looksLikeCloudflareBlocked(403, {
          'content-type': 'application/json',
        }, utf8.encode('{"code":403,"msg":"token expired"}')),
        isFalse,
      );
    });

    test('200 永远不是盾', () {
      expect(
        looksLikeCloudflareBlocked(200, {
          'server': 'cloudflare',
          'cf-ray': 'x',
        }, utf8.encode('Attention Required')),
        isFalse,
      );
    });

    test('没 cf-ray 头但正文是 Just a moment：仍判定为盾', () {
      expect(
        looksLikeCloudflareBlocked(
          403,
          {},
          utf8.encode('<html><title>Just a moment...</title>'),
        ),
        isTrue,
      );
    });
  });

  group('过盾通道回包解析', () {
    tearDown(() {
      CfFetchBridge.debugInvoke = null;
      CfFetchBridge.debugOkHttpInvoke = null;
    });

    test('成功回包：base64 解回原始字节', () async {
      final payload = List<int>.generate(64, (i) => i);
      CfFetchBridge.debugInvoke = (url, headers) async => jsonEncode({
        'ok': true,
        'status': 200,
        'ct': 'video/mp2t',
        'b64': base64Encode(payload),
        'url': url,
      });
      final result = await CfFetchBridge.fetchBytes(
        'https://cdn.test/a.ts',
        {},
      );
      expect(result, isNotNull);
      expect(result!.status, 200);
      expect(result.contentType, 'video/mp2t');
      expect(result.body, payload);
    });

    test('对端非 2xx：回 null（保持原来的失败语义）', () async {
      CfFetchBridge.debugInvoke = (url, headers) async => jsonEncode({
        'ok': true,
        'status': 403,
        'ct': 'text/html',
        'b64': base64Encode([1, 2, 3]),
      });
      expect(
        await CfFetchBridge.fetchBytes('https://cdn.test/a.ts', {}),
        isNull,
      );
    });

    test('preferOkHttp：OkHttp 先行取到就不走 cloudscraper', () async {
      var cloudCalls = 0;
      CfFetchBridge.debugOkHttpInvoke = (url, headers) async => jsonEncode({
        'ok': true,
        'status': 200,
        'ct': 'application/vnd.apple.mpegurl',
        'b64': base64Encode(utf8.encode('#EXTM3U')),
        'url': url,
      });
      CfFetchBridge.debugInvoke = (url, headers) async {
        cloudCalls++;
        return null;
      };
      final result = await CfFetchBridge.fetchBytes(
        'https://c.surrit.com/x/playlist.m3u8',
        const {},
        preferOkHttp: true,
      );
      expect(result, isNotNull);
      expect(utf8.decode(result!.body), '#EXTM3U');
      expect(cloudCalls, 0);
    });

    test('preferOkHttp 取不到回落 cloudscraper；不 prefer 不碰 OkHttp', () async {
      var okHttpCalls = 0;
      CfFetchBridge.debugOkHttpInvoke = (url, headers) async {
        okHttpCalls++;
        return null;
      };
      CfFetchBridge.debugInvoke = (url, headers) async => jsonEncode({
        'ok': true,
        'status': 200,
        'ct': 'video/mp2t',
        'b64': base64Encode([9, 9]),
        'url': url,
      });
      final fallen = await CfFetchBridge.fetchBytes(
        'https://c.surrit.com/x/a.ts',
        const {},
        preferOkHttp: true,
      );
      expect(fallen!.body, [9, 9]);
      expect(okHttpCalls, 1);
      await CfFetchBridge.fetchBytes('https://cdn.test/a.ts', const {});
      expect(okHttpCalls, 1, reason: '非 surrit 不走 OkHttp 通道');
    });

    test('通道不存在 / 回包坏掉：回 null，不抛错', () async {
      CfFetchBridge.debugInvoke = (url, headers) async => null;
      expect(
        await CfFetchBridge.fetchBytes('https://cdn.test/a.ts', {}),
        isNull,
      );
      CfFetchBridge.debugInvoke = (url, headers) async => 'not json';
      expect(
        await CfFetchBridge.fetchBytes('https://cdn.test/a.ts', {}),
        isNull,
      );
    });
  });

  group('本地代理：上游盾页 → 换通道取回', () {
    late HttpServer upstream;
    var upstreamHits = 0;
    late List<int> shieldPayload;

    setUp(() async {
      LocalMediaProxy.instance.debugResetForTest();
      await LocalMediaProxy.instance.ensureStarted();
      upstreamHits = 0;
      shieldPayload = List<int>.generate(128, (i) => (i * 7) % 251);
      // 假 CDN：一律回 Cloudflare 盾页（真网同款形态）。
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((request) async {
        upstreamHits++;
        request.response.statusCode = 403;
        request.response.headers.set('cf-ray', '8a1b2c3d');
        request.response.headers.set('server', 'cloudflare');
        request.response.headers.contentType = ContentType.html;
        request.response.write(
          '<html><title>Attention Required! | Cloudflare</title></html>',
        );
        await request.response.close();
      });
      CfFetchBridge.debugInvoke = (url, headers) async {
        // 只有真过盾通道认得这个地址，直连永远 403。
        if (!url.startsWith('http://127.0.0.1:${upstream.port}/')) return null;
        return jsonEncode({
          'ok': true,
          'status': 200,
          'ct': 'video/mp2t',
          'b64': base64Encode(shieldPayload),
          'url': url,
        });
      };
    });

    tearDown(() async {
      CfFetchBridge.debugInvoke = null;
      await upstream.close(force: true);
      await LocalMediaProxy.instance.stop();
    });

    Future<List<int>> fetchProxied(String url) async {
      final client = HttpClient();
      try {
        final request = await client.getUrl(Uri.parse(url));
        final response = await request.close();
        final bytes = await response.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        expect(response.statusCode, 200);
        return bytes;
      } finally {
        client.close(force: true);
      }
    }

    test('分片被盾挡：换通道取回原始字节，且不留 403 给播放器', () async {
      final target = 'http://127.0.0.1:${upstream.port}/seg0.ts';
      final proxied = await LocalMediaProxy.instance.register(
        targetUrl: target,
        headers: {'Referer': 'https://missav.live/cn/yoch-037'},
      );
      expect(proxied, isNot(target), reason: '有头必须进本地代理');
      final bytes = await fetchProxied(proxied);
      expect(bytes, shieldPayload);
      expect(upstreamHits, greaterThan(0), reason: '直连确认过一次盾');
    });

    test('会话记住之后，后续分片不再白跑一趟上游 403', () async {
      final target = 'http://127.0.0.1:${upstream.port}/seg1.ts';
      final proxied = await LocalMediaProxy.instance.register(
        targetUrl: target,
        headers: {'Referer': 'https://missav.live/cn/yoch-037'},
      );
      await fetchProxied(proxied);
      final afterFirst = upstreamHits;
      await fetchProxied(proxied);
      expect(upstreamHits, afterFirst, reason: '会话已确认必须换客户端，第二次应直接走通道');
    });
  });
  group('surrit 中转代理', () {
    test('surrit 及子域认盾 CDN，其余不认', () {
      expect(
        isMissavShieldCdnUrl('https://surrit.com/x/playlist.m3u8'),
        isTrue,
      );
      expect(
        isMissavShieldCdnUrl('https://c.surrit.com/x/842x480/video.m3u8'),
        isTrue,
      );
      expect(isMissavShieldCdnUrl('https://example.com/x.m3u8'), isFalse);
      expect(isMissavShieldCdnUrl('https://notsurrit.com/x.m3u8'), isFalse);
    });
    test('中转补现行域名 Referer/Origin/UA，已带不覆盖', () {
      final h = missavShieldHeaders(const {});
      expect(h['Referer'], 'https://www.missav123.nl/');
      expect(h['Origin'], 'https://www.missav123.nl');
      expect(h['User-Agent'], contains('Chrome'));
      final kept = missavShieldHeaders(const {'referer': 'https://a/'});
      expect(kept['referer'], 'https://a/');
      expect(kept.containsKey('Referer'), isFalse);
      // 自带 Referer 时 Origin 按其来源补，不串域名。
      expect(kept['Origin'], 'https://a');
      final keptOrigin = missavShieldHeaders(const {
        'Origin': 'https://missav.live',
      });
      expect(keptOrigin['Origin'], 'https://missav.live');
    });
    test('surrit 沉队尾：非盾保序在前，单线/全盾不变', () {
      const whos = 'https://v.hersav.me/h/h.m3u8';
      const k8 = 'https://cdn8k.test/x.m3u8';
      const miss = 'https://c.surrit.com/x/playlist.m3u8';
      expect(shieldCdnLast([miss, whos, k8], (u) => u), [whos, k8, miss]);
      expect(shieldCdnLast([miss], (u) => u), [miss]);
      expect(shieldCdnLast([miss, 'https://surrit.com/y.m3u8'], (u) => u), [
        miss,
        'https://surrit.com/y.m3u8',
      ]);
      expect(shieldCdnLast([whos, k8], (u) => u), [whos, k8]);
    });
  });
}
