import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/live_platform.dart';

void main() {
  // 本测走真回环网络：摘掉 flutter_test 的 HttpClient mock（恒回 400）。
  HttpOverrides.global = null;

  test('直播中继逐块即发：上游小块不等关流就到播放器（卡顿回归）', () async {
    // 上游：先发一小块，隔 800ms 再发第二块后关流。
    // 中继若开着 HttpResponse 默认输出缓冲，第一块会被攒到
    // 关流才送出，播放器饿一阵涨一阵就是卡顿。
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final response = request.response;
      response.bufferOutput = false;
      response.headers.contentType = ContentType('video', 'x-flv');
      response.add(List<int>.filled(1024, 1));
      await response.flush();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      response.add(List<int>.filled(1024, 2));
      await response.close();
    });

    final relayUrl = await playableLiveUrl(
      'http://127.0.0.1:${upstream.port}/live.flv',
    );
    // playableLiveUrl 对 127.0.0.1 原样返回，绕过中继就测不到；
    // 上游绑回环时须直接走 LiveRelay.relay。
    final url = relayUrl.contains('/live/')
        ? relayUrl
        : await LiveRelay.instance.relay(
            'http://127.0.0.1:${upstream.port}/live.flv',
          );

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final stopwatch = Stopwatch()..start();
    final response = await (await client.getUrl(Uri.parse(url))).close();
    final arrivals = <int>[];
    await for (final chunk in response) {
      if (chunk.isNotEmpty) arrivals.add(stopwatch.elapsedMilliseconds);
    }
    expect(arrivals, isNotEmpty);
    // 第一块应在上游第二块（800ms）之前到达；攒缓冲时首块
    // 要等关流（≥800ms）才到。
    expect(arrivals.first, lessThan(600));
  });
}
