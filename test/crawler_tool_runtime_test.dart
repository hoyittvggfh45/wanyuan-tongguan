import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/whos_fetch.dart';
import 'package:fqapp/services/crawler_tool_runtime.dart';
import 'package:fqapp/services/generic_script_plan.dart';

List<int> toolZip(
  String name,
  List<int> entryBytes, {
  List<String> deps = const [],
  String? sha,
}) {
  final manifestBytes = utf8.encode(
    jsonEncode({
      'name': name,
      'version': '1.0.0',
      'license': 'curl',
      'entry': 'bin/$name',
      'sha256': sha ?? sha256.convert(entryBytes).toString(),
      'dependencies': deps,
    }),
  );
  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
    ..addFile(ArchiveFile('bin/$name', entryBytes.length, entryBytes))
    ..addFile(ArchiveFile('../evil', 1, [1]));
  return ZipEncoder().encode(archive);
}

void main() {
  test('依赖拓扑自动安装计划：依赖在前已装跳过', () {
    expect(crawlerToolInstallPlan(['curl']), [
      'ca-certificates',
      'openssl',
      'curl',
    ]);
    expect(
      crawlerToolInstallPlan(
        ['node', 'sqlite3'],
        installed: {'openssl', 'ca-certificates'},
      ),
      ['node', 'sqlite3'],
    );
    expect(() => crawlerToolInstallPlan(['bash']), throwsFormatException);
  });

  test('py 依赖计划：随包不重装可自动装未知明示', () {
    final plan = pyDependencyPlanOf('''
import requests, json
from bs4 import BeautifulSoup
import yaml
import some_unknown_lib
from Crypto.Cipher import AES
''');
    expect(plan.bundled, containsAll(['requests', 'bs4', 'Crypto', 'json']));
    expect(plan.autoInstall, ['pyyaml']);
    expect(plan.unknown, ['some_unknown_lib']);
    // 2026-12-18 统计定版：框架垫片不判 unknown、curl_cffi 不谎报随包、
    // PIL/execjs 走原生明示。
    final plan2 = pyDependencyPlanOf('''
from base.spider import BaseSpider
import curl_cffi
from PIL import Image
import execjs
import rsa
''');
    expect(plan2.bundled, contains('base'));
    expect(plan2.unknown, isEmpty);
    expect(plan2.autoInstall, ['rsa']);
    expect(plan2.nativeOnly.length, 3);
  });

  test('取页降级链：装 curl 优先没装与原链一致', () {
    expect(crawlerFetchChain(installedTools: {'curl'}), [
      'curl-tool',
      'cloudscraper',
      'urllib',
    ]);
    expect(crawlerFetchChain(installedTools: {}), ['cloudscraper', 'urllib']);
  });

  test('工具包安装：校验落盘穿越拒装哈希拒装', () async {
    final tmp = await Directory.systemTemp.createTemp('crawler_tool_test');
    addTearDown(() => tmp.delete(recursive: true));
    final runtime = CrawlerToolRuntime(rootOverride: tmp);
    // 穿越路径整包拒装。
    await expectLater(
      runtime.installBytes(toolZip('curl', [1, 2, 3])),
      throwsFormatException,
    );
    // 干净包正常装。
    final manifestBytes = utf8.encode(
      jsonEncode({
        'name': 'curl',
        'version': '8.0',
        'license': 'curl',
        'entry': 'bin/curl',
        'sha256': sha256.convert([9, 9]).toString(),
        'dependencies': ['openssl'],
      }),
    );
    final archive = Archive()
      ..addFile(
        ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
      )
      ..addFile(ArchiveFile('bin/curl', 2, [9, 9]));
    final manifest = await runtime.installBytes(ZipEncoder().encode(archive));
    expect(manifest.name, 'curl');
    expect(await runtime.installedTools(), {'curl'});
    // 哈希不对拒装。
    await expectLater(
      runtime.installBytes(toolZip('sqlite3', [1], sha: '0' * 64)),
      throwsFormatException,
    );
  });

  test('Termux 终端命令解析：白名单工具引号不拆元字符拒', () {
    final parsed = parseCrawlerToolCommand(
      'curl -sL "https://example.com/a b" -A \'x y\'',
    );
    expect(parsed.tool, 'curl');
    expect(parsed.args, ['-sL', 'https://example.com/a b', '-A', 'x y']);
    expect(parseCrawlerToolCommand('./bin/sqlite3 --version').tool, 'sqlite3');
    expect(() => parseCrawlerToolCommand('bash -c ls'), throwsFormatException);
    expect(
      () => parseCrawlerToolCommand('curl https://x | sh'),
      throwsFormatException,
    );
    expect(() => parseCrawlerToolCommand('curl "未闭合'), throwsFormatException);
  });

  test('curl 工具通道排取页链最前，取不到降级原链', () async {
    final page = 'x' * 6000;
    var toolCalls = 0;
    final fetcher = MultiChannelWhosFetcher(
      triesPerChannel: 1,
      sleep: (_) async {},
      toolFetch: (url, {required minLength}) async {
        toolCalls++;
        return page;
      },
    );
    expect(await fetcher.fetch('https://whos.tv/', minLength: 5000), page);
    expect(toolCalls, 1);
    // 工具取到挑战页不算真页：降级原通道（本机无网回 null，
    // 不把挑战页当数据返回）。
    final shielded = MultiChannelWhosFetcher(
      triesPerChannel: 1,
      sleep: (_) async {},
      toolFetch: (url, {required minLength}) async =>
          'Just a moment ${'x' * 6000}',
    );
    expect(
      await shielded.fetch('https://127.0.0.1:1/', minLength: 5000),
      isNull,
    );
  });

  test('一键跑脚本：没装 node/python 明示、后缀不对拒', () async {
    final tmp = await Directory.systemTemp.createTemp('crawler_script_test');
    addTearDown(() => tmp.delete(recursive: true));
    final runtime = CrawlerToolRuntime(rootOverride: tmp);
    await expectLater(
      runtime.runScriptFile('a.js', 'console.log(1)'),
      throwsStateError,
    );
    await expectLater(
      runtime.runScriptFile('a.txt', 'x'),
      throwsFormatException,
    );
  });

  test('ensureTools 按依赖序自动装齐', () async {
    final tmp = await Directory.systemTemp.createTemp('crawler_tool_test2');
    addTearDown(() => tmp.delete(recursive: true));
    final runtime = CrawlerToolRuntime(rootOverride: tmp);
    List<int> pkg(String name) {
      final manifestBytes = utf8.encode(
        jsonEncode({
          'name': name,
          'version': '1',
          'license': 'x',
          'entry': 'bin/$name',
          'sha256': sha256.convert([1]).toString(),
          'dependencies': <String>[],
        }),
      );
      final a = Archive()
        ..addFile(
          ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
        )
        ..addFile(ArchiveFile('bin/$name', 1, [1]));
      return ZipEncoder().encode(a);
    }

    final done = await runtime.ensureTools([
      'curl',
    ], fetchPackage: (tool) async => pkg(tool));
    expect(done, ['ca-certificates', 'openssl', 'curl']);
    expect(await runtime.installedTools(), {
      'ca-certificates',
      'openssl',
      'curl',
    });
  });

  test('保存文件统一：相对输出参数改统一保存目录', () {
    const dir = '/storage/emulated/0/MYTV/db';
    expect(
      unifyCrawlerSaveArgs('curl', [
        '-sL',
        '-o',
        'out.json',
        'https://x/y',
      ], dir),
      ['-sL', '-o', '$dir/out.json', 'https://x/y'],
    );
    expect(unifyCrawlerSaveArgs('curl', ['-O', 'https://x/a/b.zip?t=1'], dir), [
      '-o',
      '$dir/b.zip',
      'https://x/a/b.zip?t=1',
    ]);
    expect(
      unifyCrawlerSaveArgs('curl', ['-o', '/abs/out.json', 'https://x'], dir),
      ['-o', '/abs/out.json', 'https://x'],
    );
    expect(unifyCrawlerSaveArgs('sqlite3', ['库.db', '.tables'], dir), [
      '$dir/库.db',
      '.tables',
    ]);
    expect(unifyCrawlerSaveArgs('sqlite3', [':memory:', 'select 1'], dir), [
      ':memory:',
      'select 1',
    ]);
    expect(unifyCrawlerSaveArgs('git', ['clone', 'https://x/repo.git'], dir), [
      'clone',
      'https://x/repo.git',
      '$dir/repo',
    ]);
    expect(
      unifyCrawlerSaveArgs('git', [
        'clone',
        '--depth',
        '1',
        'https://x/r',
        'mine',
      ], dir),
      ['clone', '--depth', '1', 'https://x/r', '$dir/mine'],
    );
    expect(
      unifyCrawlerSaveArgs('openssl', [
        'req',
        '-out',
        'c.pem',
        '-keyout',
        'k.pem',
      ], dir),
      ['req', '-out', '$dir/c.pem', '-keyout', '$dir/k.pem'],
    );
  });

  test('保存文件统一：旧原生写内部目录的文件扫回统一目录', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final tmp = await Directory.systemTemp.createTemp('crawler_unify_test');
    addTearDown(() => tmp.delete(recursive: true));
    final saveDir = Directory('${tmp.path}/save');
    const channel = MethodChannel('fqapp/crawler_tools_test_unify');
    Map<dynamic, dynamic>? seenArgs;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          seenArgs = call.arguments as Map;
          // 模拟旧原生：工作目录=工具内部目录，脚本相对落盘。
          final root = seenArgs!['root'] as String;
          await File('$root/result.json').writeAsString('{"ok":1}');
          await Directory('$root/repo').create();
          await File('$root/repo/a.txt').writeAsString('a');
          return {'ok': true, 'exitCode': 0, 'output': 'done'};
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final runtime = CrawlerToolRuntime(channel: channel, rootOverride: tmp);
    final result = await runtime.run('node', ['x.js'], workDir: saveDir.path);
    expect(result.ok, isTrue);
    expect(seenArgs!['workDir'], saveDir.path);
    expect(result.savedFiles, ['repo', 'result.json']);
    expect(
      await File('${saveDir.path}/result.json').readAsString(),
      '{"ok":1}',
    );
    expect(await File('${saveDir.path}/repo/a.txt').readAsString(), 'a');
    expect(
      await File('${tmp.path}/crawler_tools/result.json').exists(),
      isFalse,
    );
  });

  test('Termux argparse 脚本一键计划：默认 update 带详情播放落统一库', () {
    final source = File('test/fixtures/reny_crawler_sample.py').existsSync()
        ? File('test/fixtures/reny_crawler_sample.py').readAsStringSync()
        : 'sub.add_parser("cats", help="拉分类目录")\n'
              'sub.add_parser("update", help="爬最近更新")\n'
              'sub.add_parser("search", help="搜索")\n'
              'p.add_argument("--db", default="reny.db")\n'
              'p.add_argument("--detail", action="store_true")\n'
              'p.add_argument("--play", action="store_true")\n'
              'p.add_argument("--delay", type=float, default=0.5)\n'
              'p.add_argument("--timeout", type=float, default=20)\n';
    final plan = genericScriptPlanOf(source);
    expect(plan.isArgparseCli, isTrue);
    expect(plan.defaultCommand, 'update');
    expect(plan.labelOf('cats'), '看分类');
    expect(plan.defaultArgs('/storage/emulated/0/MYTV/db'), [
      'update',
      '1',
      '--detail',
      '--play',
      '--db',
      '/storage/emulated/0/MYTV/db/reny.db',
      '--delay',
      '0.5',
      '--timeout',
      '60',
    ]);
    expect(
      plan.argsFor('search', '/db', pages: 3, keyword: '中文字幕'),
      containsAllInOrder(['search', '中文字幕', '3']),
    );
  });

  test('缺模块识别与 JS require 扫描供自动装依赖', () {
    expect(
      missingModuleOf("ModuleNotFoundError: No module named 'yaml'"),
      'yaml',
    );
    expect(missingModuleOf("Error: Cannot find module 'axios'"), 'axios');
    expect(missingModuleOf('正常输出'), isNull);
    expect(
      jsRequireModules(
        "const fs=require('fs');const a=require('axios');"
        "const b=require('@scope/pkg/sub');const c=require('./local');",
      ),
      ['@scope/pkg', 'axios'],
    );
    expect(kCrawlerDepSources, contains('Termux 官方'));
    expect(kCrawlerDepSources, contains('PyPI'));
  });
}
