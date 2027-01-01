// MuseTV 市场逐个适配批单测（用户 2026-12-24 10:21 令
// 「把这个市场上的能安装的插件给我一个一个的适配好」）：
// binary 往返/占位/clash homePath/落盘 id、市场打开分发、
// hentai 合成、python pyRuntime、proot 链接名、源形态、
// catlib 前导、apk pkg、引擎 import 解压、vpm 缺类扫描。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/catlib_runtime.dart';
import 'package:fqapp/services/ds_binary_plugin.dart';
import 'package:fqapp/services/ds_server_plugin.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/js_spider_package.dart';
import 'package:fqapp/services/module_role.dart';
import 'package:fqapp/services/system_engine_plugin.dart';
import 'package:fqapp/services/vpm_module.dart';

List<int> zipOf(Map<String, Object> files) {
  final archive = Archive();
  for (final e in files.entries) {
    final bytes = e.value is List<int>
        ? e.value as List<int>
        : utf8.encode('${e.value}');
    archive.addFile(ArchiveFile(e.key, bytes.length, bytes));
  }
  return ZipEncoder().encode(archive);
}

List<int> elfBytes() {
  final elf = List<int>.filled(64, 0);
  elf[0] = 0x7F;
  elf[1] = 0x45;
  elf[2] = 0x4C;
  elf[3] = 0x46;
  elf[18] = 183;
  return elf;
}

void main() {
  test('binary toJson/fromJson 往返保留 params/env/health/home', () {
    const info = DsBinaryPluginInfo(
      id: 'clash-meta',
      name: 'clash-meta',
      title: 'Clash Meta',
      version: '1.0.0',
      desc: '',
      port: 9090,
      binaryName: 'clash',
      params: '-f /storage/emulated/0/dsplayer/server/clash-meta/config.yaml',
      env: {'A': '{port}'},
      healthPath: '/version',
      homePath: '/ui',
    );
    final back = DsBinaryPluginInfo.fromJson(info.toJson())!;
    expect(back.params, info.params);
    expect(back.env['A'], '{port}');
    expect(back.healthPath, '/version');
    expect(back.homePath, '/ui');
    expect(back.homeUrl, 'http://127.0.0.1:9090/ui');
    expect(back.needsAllFilesAccess, isTrue);
    expect(back.configPaths, [
      '/storage/emulated/0/dsplayer/server/clash-meta/config.yaml',
    ]);
  });

  test('占位符三口径统一替换', () {
    expect(
      expandDsPlaceholders(
        '-p {port} -d {dir} -f __filesDir__/x',
        port: 1234,
        dir: '/d',
      ),
      '-p 1234 -d /d -f /d/x',
    );
  });

  test('binary 落盘 id 优先市场 id，clash 默认 /ui', () async {
    final bytes = zipOf({
      'plugin.json': jsonEncode({
        'name': 'clash',
        'title': 'Clash Meta',
        'version': '1.0.0',
        'runtime': 'binary',
        'params': '-ext-ctl 127.0.0.1:9090 -ext-ui ui',
        'healthCheck': {'type': 'http', 'path': '/version', 'port': 9090},
        'binaries': {'android': 'clash-android'},
      }),
      'clash-android': elfBytes(),
    });
    final pkg = parseDsBinaryZip(bytes, preferredId: 'clash-meta')!;
    expect(pkg.info.id, 'clash-meta');
    expect(pkg.info.homePath, '/ui');

    final root = await Directory.systemTemp.createTemp('ds_bin_test_');
    addTearDown(() => root.delete(recursive: true));
    final store = DsBinaryPluginStore(rootOverride: root);
    final info = await store.installBytes(bytes, preferredId: 'clash-meta');
    expect(info.id, 'clash-meta');
    final installed = await store.installed();
    expect(installed['clash-meta']!.params, contains('-ext-ctl'));
    expect(installed['clash-meta']!.homePath, '/ui');
  });

  test('module_role 大小写与旧落盘 id', () {
    expect(moduleRoleFor(id: 'mediaproxy', name: '').category, '系统引擎');
    expect(moduleRoleFor(id: 'mediaProxy', name: '').category, '系统引擎');
    expect(moduleRoleFor(id: 'duoju', name: '').category, '听书');
    expect(moduleRoleFor(id: 'xjpan', name: '').category, '网盘');
    expect(moduleRoleFor(id: 'hg', name: '').category, '短剧');
    expect(moduleRoleFor(id: 'hentai-node', name: '').category, '成人');
  });

  test('市场打开分发：ds-server 不走 vpm，apk/runtime/engine 有打开', () {
    MarketPluginEntry entry(String format) => MarketPluginEntry(
      pluginId: 'musetv.x',
      name: 'x',
      version: '1',
      format: format,
      url: 'https://e/x.zip',
      sha256: '',
      size: 1,
      stations: 0,
      category: '工具',
      updatedAt: '',
      sourceMarket: 'musetv',
    );
    expect(marketOpenActionFor(entry('ds-server')), MarketOpenAction.dsPlugin);
    expect(marketOpenActionFor(entry('ds-binary')), MarketOpenAction.dsPlugin);
    expect(marketOpenActionFor(entry('vpm')), MarketOpenAction.vpm);
    expect(marketOpenActionFor(entry('apk')), MarketOpenAction.apk);
    expect(marketOpenActionFor(entry('ds-runtime')), MarketOpenAction.info);
    expect(marketOpenActionFor(entry('ds-engine')), MarketOpenAction.info);
  });

  test('hentai-node 合成 ds-server + 成人标记', () {
    final entry = museTvEntryFromJson({
      'id': 'hentai-node',
      'name': 'hentai-node',
      'version': '1.0.0',
      'type': 'import',
      'category': 'app',
      'url': 'https://e/h.zip',
      'platforms': ['android'],
    })!;
    expect(entry.isDsServer, isTrue);
    expect(entry.adult, isTrue);
    final info = parseDsServerZip(
      zipOf({'index.js': 'console.log(1)'}),
      synthId: 'hentai-node',
    )!;
    expect(info.id, 'hentai-node');
    expect(info.port, 13001);
    expect(info.runtimeMarketId, 'nodejs');
    expect(info.adult, isTrue);
    expect(
      () => parseDsServerZip(zipOf({'a.txt': 'x'}), synthId: 'hentai-node'),
      throwsFormatException,
    );
  });

  test('python 运行时认 pyRuntime', () {
    final runtime = parseDsRuntimeZip(
      zipOf({
        'plugin.json': jsonEncode({
          'name': 'python',
          'runtime': 'binary-runtime',
          'binaries': {'android': 'ld-musl-aarch64.so.1'},
          'pyRuntime': {
            'pythonBin': 'bin/python3.12',
            'env': {
              'PYTHONHOME': '__plugin:python__',
              'LD_LIBRARY_PATH': '__plugin:python__/lib',
            },
          },
        }),
        'bin/ld-musl-aarch64.so.1': elfBytes(),
      }),
    )!;
    expect(runtime.id, 'python');
    expect(runtime.pythonBinRel, 'bin/python3.12');
    expect(runtime.env['PYTHONHOME'], '__plugin:python__');
  });

  test('proot 装后补 libtalloc.so.2 且 env 口径齐', () async {
    final root = await Directory.systemTemp.createTemp('proot_test_');
    addTearDown(() => root.delete(recursive: true));
    final store = DsServerPluginStore(rootOverride: root);
    await store.installRuntimeBytes(
      zipOf({
        'plugin.json': jsonEncode({
          'name': 'proot',
          'runtime': 'binary-runtime',
          'binaries': {'android': 'libproot_exec.so'},
        }),
        'bin/libproot_exec.so': elfBytes(),
        'bin/libproot_loader.so': elfBytes(),
        'bin/libtalloc.so': elfBytes(),
      }),
    );
    final exe = await store.runtimeExe('proot');
    expect(exe, isNotNull);
    final binDir = File(exe!).parent;
    expect(File('${binDir.path}/libtalloc.so.2').existsSync(), isTrue);
    final env = prootRuntimeEnv(binDir.parent.path);
    expect(env['LD_LIBRARY_PATH'], contains('bin'));
    expect(env['PROOT_LOADER'], endsWith('libproot_loader.so'));
  });

  test('源形态判定 dr2/ds/cat/dr3/classic', () {
    expect(
      analyzeJsSpider("var rule={lang:'dr2',host:'https://e'}").form,
      JsSpiderForm.drRule,
    );
    expect(analyzeJsSpider("var rule={lang:'ds'}").form, JsSpiderForm.drRule);
    expect(
      analyzeJsSpider("export default {lang:'cat'}").form,
      JsSpiderForm.catRule,
    );
    expect(analyzeJsSpider('__jsEvalReturn = {}').form, JsSpiderForm.catRule);
    expect(
      analyzeJsSpider(
        'export default {meta:{title:"x"},init(ctx){},home(ctx){}}',
      ).form,
      JsSpiderForm.dr3,
    );
  });

  test('catlib 前导与 ESM import 改写', () {
    final prelude = buildModuleRegistryPrelude({
      'cheerio.min.js': 'function load(){}export{load as load};',
    });
    expect(prelude, contains('__hmLibModules'));
    expect(prelude, contains('module.exports={load:load}'));
    expect(
      rewriteEsmImports(
        "import cheerio from 'assets://js/lib/cheerio.min.js';",
      ),
      contains('require("assets://js/lib/cheerio.min.js")'),
    );
    expect(scriptNeedsCatLib("require('cheerio')"), isTrue);
    expect(scriptNeedsCatLib('var a=1'), isFalse);
  });

  test('apk 条目保留 pkg', () {
    final entry = museTvEntryFromJson({
      'id': 'aigw',
      'name': 'AI 网关',
      'version': '1.0.0',
      'type': 'apk',
      'category': 'app',
      'url': 'https://e/a.apk',
      'pkg': 'dev.aigw.app',
      'platforms': ['android'],
    })!;
    expect(entry.pkg, 'dev.aigw.app');
    expect(entry.isApk, isTrue);
  });

  test('系统引擎 import apk 应用内解压 + 诚实文案', () async {
    final apkBytes = zipOf({
      'assets/plugin.json': jsonEncode({'installMode': 'import'}),
      'lib/arm64-v8a/libmpv.so': elfBytes(),
      'assets/note.txt': 'x',
    });
    final root = await Directory.systemTemp.createTemp('engine_apk_');
    addTearDown(() => root.delete(recursive: true));
    final store = SystemEngineStore(rootOverride: root);
    final info = await store.installBytes(
      id: 'mpv',
      version: '1.0.0',
      bytes: apkBytes,
      isApk: true,
    );
    expect(info.installMode, 'import');
    expect(info.honestNote, contains('已内置'));
    final installed = await store.installed();
    expect(installed['mpv']!.installMode, 'import');
  });

  test('vpm dex 宿主引用扫描缺类明示', () {
    // 构造最小 dex：header + string_ids 两条。
    final strings = [
      'Lcom/fongmi/vodplus/module/ModuleEntry;',
      'Lcom/fongmi/vodplus/module/NoSuchHost;',
    ];
    final header = List<int>.filled(112, 0);
    final stringIdsOff = 112;
    final dataOff = stringIdsOff + strings.length * 4;
    final data = <int>[];
    final offsets = <int>[];
    for (final text in strings) {
      offsets.add(dataOff + data.length);
      data.add(text.length);
      data.addAll(utf8.encode(text));
      data.add(0);
    }
    void put32(List<int> buf, int off, int value) {
      buf[off] = value & 0xFF;
      buf[off + 1] = (value >> 8) & 0xFF;
      buf[off + 2] = (value >> 16) & 0xFF;
      buf[off + 3] = (value >> 24) & 0xFF;
    }

    put32(header, 56, strings.length);
    put32(header, 60, stringIdsOff);
    final dex = <int>[...header];
    for (final off in offsets) {
      final buf = List<int>.filled(4, 0);
      put32(buf, 0, off);
      dex.addAll(buf);
    }
    dex.addAll(data);
    expect(missingVpmHostClasses(dex), ['NoSuchHost']);
  });
}
