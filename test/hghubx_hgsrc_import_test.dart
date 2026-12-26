// hgsrc 源包适配（2026-12-26 用户上传 hghubx 整包更新）：
// {id, name, base, first, channels, raw} 记录认源、zip 整包批量
// 登记、包内服务端件不登记假站、分类走 channels、播放带头、
// 垫片补齐 host.info/htmlQuery/fetchAsync/crypto 面。
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/hiker/haikuo_codec.dart';
import 'package:fqapp/hiker/haikuo_site_client.dart' show HaikuoVarsStore;
import 'package:fqapp/hiker/hghubx_js_prelude.dart';
import 'package:fqapp/hiker/hghubx_site_client.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/jar_bridge.dart';
import 'package:fqapp/services/local_file_import.dart';

Map<String, dynamic> _record(String id, String base) => {
  'id': id,
  'name': id,
  'base': base,
  'first': 'latest',
  'channels': [
    {'id': 'latest', 'name': '最新'},
    {'id': 'movie', 'name': '电影'},
  ],
  'raw':
      'module.exports = { home: function (input, host) { return {items: []}; },'
      ' category: function (input, host) { return {items: []}; },'
      ' search: function (input, host) { return {items: []}; },'
      ' detail: function (input, host) { return {}; },'
      ' playback: function (input, host) { return {}; } };',
};

List<int> _zipBytes(Map<String, String> entries) {
  final archive = Archive();
  entries.forEach((name, content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encode(archive);
}

void main() {
  group('hgsrc 记录认源', () {
    test('单条记录合成 HGhubX 程序：短名、base、channels', () {
      final program = HaikuoCodec.parseText(
        jsonEncode(_record('com.zaka.huangguo', 'https://example.com')),
      ).single;
      expect(program.ruleType, 'hghubX');
      expect(program.name, 'zaka.huangguo');
      expect(hghubxShellBlockReason(program), isNull);
      final manifest = HghubxManifest.tryParse(program)!;
      expect(manifest.id, 'com.zaka.huangguo');
      expect(manifest.base, 'https://example.com');
      expect(manifest.channels.map((c) => c.id), ['latest', 'movie']);
      expect(manifest.firstChannel, 'latest');
    });

    test('zip 整包：源逐条登记，服务端件不登记假站', () {
      final bytes = _zipBytes({
        'sources/com.zaka.huangguo.json': jsonEncode(
          _record('com.zaka.huangguo', 'https://a.example.com'),
        ),
        'sources/com.bilibili.web.json': jsonEncode(
          _record('com.bilibili.web', 'https://b.example.com'),
        ),
        'sources/_index.json': jsonEncode([
          {'id': 'com.zaka.huangguo', 'name': 'com.zaka.huangguo'},
        ]),
        'package.json': jsonEncode({
          'name': 'zaka-movie-json-api',
          'version': '1.0.0',
          'main': 'server.js',
        }),
        'config.json': jsonEncode({'port': 3000}),
        'tvbox.local.json': jsonEncode({
          'name': 'Zaka 影视接口',
          'sites': [
            {
              'key': 'zaka_1',
              'name': 'huangguo',
              'type': 1,
              'api': 'http://127.0.0.1:3000/api/com.zaka.huangguo',
            },
          ],
        }),
        'server.js': 'const http = require("http");',
      });
      final programs = HaikuoCodec.parseBytes(bytes, origin: '文件：包.zip');
      expect(programs.length, 2);
      expect(programs.every((p) => p.ruleType == 'hghubX'), isTrue);
      expect(programs.map((p) => p.name), contains('zaka.huangguo'));
    });

    test('单条 hgsrc JSON 嗅探走海阔链', () {
      expect(
        sniffJsonKind(_record('com.zaka.huangguo', 'https://example.com')),
        LocalJsonKind.hiker,
      );
    });
  });

  group('客户端五面（hgsrc）', () {
    test('分类走 channels 不跑 tags；播放带 Referer 头', () async {
      final program = HaikuoCodec.parseText(
        jsonEncode(_record('com.zaka.huangguo', 'https://example.com')),
      ).single;
      final ops = <String>[];
      Future<dynamic> fakeEval(String script, {int timeoutMs = 30000}) async {
        final op = RegExp(r'ex\["(\w+)"\]').firstMatch(script)!.group(1)!;
        ops.add(op);
        // 驱动必须把 host 作为第二参传给源方法、info 带 base。
        expect(script, contains(', host)'));
        expect(script, contains('https://example.com'));
        return {
          '__hgEnvelope': 1,
          'ok': true,
          'result': switch (op) {
            'init' => {'ok': true},
            'category' => {
              'items': [
                {
                  'id': 7,
                  'title': '片甲',
                  'cover': 'https://img.example.com/7.jpg',
                },
              ],
              'pagination': {'page': 1, 'pages': 1},
            },
            'playback' => {
              'video_url': 'https://cdn.example.com/v.m3u8',
              'headers': {
                'Referer': 'https://example.com/videos/7',
                'User-Agent': 'UA',
              },
            },
            _ => null,
          },
          'storage': <String, String>{},
        };
      }

      final client = HghubxSiteContentClient(
        program: program,
        manifest: HghubxManifest.tryParse(program)!,
        evalFn: fakeEval,
        varsStore: HaikuoVarsStore(),
      );
      final categories = await client.categories();
      expect(categories.map((c) => c.id), ['all', 'cate:latest', 'cate:movie']);
      expect(ops, isNot(contains('tags')));
      final page = await client.catalog('cate:movie', 1);
      expect(page.items.single.title, '片甲');
      final source = await client.playSource(
        const DramaSiteEpisode(videoId: '7|1', title: '正片', seriesId: '7'),
      );
      expect(source.url, 'https://cdn.example.com/v.m3u8');
      expect(source.headers['Referer'], 'https://example.com/videos/7');
    });
  });

  group('垫片宿主面', () {
    test('组装脚本含 htmlQuery/fetchAsync/info/crypto 面', () {
      final script = buildHghubxEvalScript(
        code: 'module.exports = {};',
        storage: const {},
        op: 'home',
        input: const {'page': 1},
        info: const {
          'baseUrl': 'https://example.com',
          'origins': ['https://example.com'],
        },
      );
      for (final needle in [
        'htmlQuery',
        'fetchAsync',
        'browserFetch',
        '__hopeEnvelope',
        'md5Hex',
        'sha256Hex',
        'aesCbcDecrypt',
        'gzipDecompress',
        'getItem',
        'await r',
      ]) {
        expect(script, contains(needle), reason: needle);
      }
    });
  });

  group('本地 jar', () {
    test('全类名不叠默认包前缀，csp_ 短名照旧补包', () {
      expect(
        JarSiteSpec.classNameForApi('com.example.spider.Foo'),
        'com.example.spider.Foo',
      );
      expect(
        JarSiteSpec.classNameForApi('csp_Foo'),
        'com.github.catvod.spider.Foo',
      );
    });
    test('导入扩展名含 jar', () {
      expect(kLocalImportExtensions, contains('jar'));
    });
  });
}
