import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/whos_fetch.dart';
import 'package:fqapp/services/crawler_tool_runtime.dart';

List<int> toolZip(String name, List<int> entryBytes,
    {List<String> deps = const [], String? sha}) {
  final manifestBytes = utf8.encode(jsonEncode({
        'name': name,
        'version': '1.0.0',
        'license': 'curl',
        'entry': 'bin/$name',
        'sha256': sha ?? sha256.convert(entryBytes).toString(),
        'dependencies': deps,
      }));
  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
    ..addFile(ArchiveFile('bin/$name', entryBytes.length, entryBytes))
    ..addFile(ArchiveFile('../evil', 1, [1]));
  return ZipEncoder().encode(archive);
}

void main() {
  test('依赖拓扑自动安装计划：依赖在前已装跳过', () {
    expect(crawlerToolInstallPlan(['curl']),
        ['ca-certificates', 'openssl', 'curl']);
    expect(
        crawlerToolInstallPlan(['node', 'sqlite3'],
            installed: {'openssl', 'ca-certificates'}),
        ['node', 'sqlite3']);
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
    expect(crawlerFetchChain(installedTools: {'curl'}),
        ['curl-tool', 'cloudscraper', 'urllib']);
    expect(crawlerFetchChain(installedTools: {}),
        ['cloudscraper', 'urllib']);
  });

  test('工具包安装：校验落盘穿越拒装哈希拒装', () async {
    final tmp = await Directory.systemTemp.createTemp('crawler_tool_test');
    addTearDown(() => tmp.delete(recursive: true));
    final runtime = CrawlerToolRuntime(rootOverride: tmp);
    // 穿越路径整包拒装。
    await expectLater(runtime.installBytes(toolZip('curl', [1, 2, 3])),
        throwsFormatException);
    // 干净包正常装。
    final manifestBytes = utf8.encode(jsonEncode({
            'name': 'curl',
            'version': '8.0',
            'license': 'curl',
            'entry': 'bin/curl',
            'sha256': sha256.convert([9, 9]).toString(),
            'dependencies': ['openssl'],
          }));
    final archive = Archive()
      ..addFile(
          ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
      ..addFile(ArchiveFile('bin/curl', 2, [9, 9]));
    final manifest =
        await runtime.installBytes(ZipEncoder().encode(archive));
    expect(manifest.name, 'curl');
    expect(await runtime.installedTools(), {'curl'});
    // 哈希不对拒装。
    await expectLater(
        runtime.installBytes(toolZip('sqlite3', [1], sha: '0' * 64)),
        throwsFormatException);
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
      final manifestBytes = utf8.encode(jsonEncode({
              'name': name,
              'version': '1',
              'license': 'x',
              'entry': 'bin/$name',
              'sha256': sha256.convert([1]).toString(),
              'dependencies': <String>[],
            }));
      final a = Archive()
        ..addFile(
            ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
        ..addFile(ArchiveFile('bin/$name', 1, [1]));
      return ZipEncoder().encode(a);
    }

    final done = await runtime.ensureTools(['curl'],
        fetchPackage: (tool) async => pkg(tool));
    expect(done, ['ca-certificates', 'openssl', 'curl']);
    expect(await runtime.installedTools(),
        {'ca-certificates', 'openssl', 'curl'});
  });
}
