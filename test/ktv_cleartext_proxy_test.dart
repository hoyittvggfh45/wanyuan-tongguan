// 唱KTV 无歌曲数据修复单测（用户 2026-12-23 22:06 报
// 「ktv也没有歌曲数据怎么听」）：模块明文 mysoto 接口被壳
// 明文禁令挡下，dex 域名改指本机代理 127.0.0.1:1899，
// 代理路由/回包改写/真转发在此验。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/ktv_cleartext_proxy.dart';
import 'package:fqapp/services/vpm_module.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  test('代理路由认曲库/歌手图/整包直链并压双斜杠', () {
    expect(
      ktvProxyUpstream(
        Uri.parse('http://127.0.0.1:1899/lycoosong/client/v5/'
            'app_db_version/latest'),
      ).toString(),
      'http://song.mysoto.cc/lycoosong/client/v5/app_db_version/latest',
    );
    // dex 同长度替换拼出的双斜杠形态
    expect(
      ktvProxyUpstream(Uri.parse('http://127.0.0.1:1899//lycoosong/'))
          .toString(),
      'http://song.mysoto.cc/lycoosong/',
    );
    expect(
      ktvProxyUpstream(
        Uri.parse('http://127.0.0.1:1899/x//singers/10429.jpg'),
      ).toString(),
      'http://txysong.mysoto.cc/singers/10429.jpg',
    );
    expect(
      ktvProxyUpstream(
        Uri.parse('http://127.0.0.1:1899/r/cdn.example.com/db/song.db?v=1'),
      ).toString(),
      'http://cdn.example.com/db/song.db?v=1',
    );
    expect(ktvProxyUpstream(Uri.parse('http://127.0.0.1:1899/nope')), isNull);
  });

  test('meta 回包明文下载直链改走代理，https 不动', () {
    const body = '{"statusCode":1,"url":"http://cdn.example.com/a/song.db",'
        '"versionName":"20261201"}';
    expect(
      ktvRewriteMetaBody(body),
      '{"statusCode":1,"url":"http://127.0.0.1:1899/r/cdn.example.com/'
      'a/song.db","versionName":"20261201"}',
    );
    const httpsBody = '{"url":"https://cdn.example.com/a/song.db"}';
    expect(ktvRewriteMetaBody(httpsBody), httpsBody);
  });

  test('mysoto 播放链走代理不升 https，其它明文链照旧升 https', () {
    expect(
      vpmPlayableUrl('http://song.mysoto.cc/media/1.mkv'),
      'http://127.0.0.1:1899/r/song.mysoto.cc/media/1.mkv',
    );
    expect(
      vpmPlayableUrl('http://fsmvpc.tx.kugou.com/a/b.mp4'),
      'https://fsmvpc.tx.kugou.com/a/b.mp4',
    );
  });

  test('代理真转发 POST 头体并改写 meta 回包', () async {
    await HttpOverrides.runZoned(
      () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      expect(req.headers.value('validator'), 'test-validator');
      expect(body, '{}');
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        '{"statusCode":1,"url":"http://cdn.example.com/song.db"}',
      );
      await req.response.close();
    });
    final proxy = KtvCleartextProxy.instance;
    await proxy.start(
      testUpstream: (uri) => Uri.parse(
        'http://127.0.0.1:${upstream.port}${uri.path}',
      ),
    );
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.postUrl(
      Uri.parse(
        'http://127.0.0.1:${proxy.port}/lycoosong/client/v5/'
        'app_db_version/latest',
      ),
    );
    req.headers.set('validator', 'test-validator');
    req.write('{}');
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    expect(resp.statusCode, 200);
    expect(text, contains('http://127.0.0.1:1899/r/cdn.example.com/song.db'));
      },
      createHttpClient: (context) =>
          _RealHttpOverrides().createHttpClient(context),
    );
  });
}
