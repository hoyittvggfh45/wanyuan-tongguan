// 鸿蒙群反馈（2026-12-24 12:19 群友 piaoran/yuyun）：
// 「插件市场里头有2个版本的music k和ktv，请剔除一个。
// 另外，请支持更改端口。现在端口有冲突，打不开。」
// 定根：自家 MusicK/KTV 条目 id 是 com.fanren.plugin.vpm.*，
// MuseTV 条目 id 是模块本体 org.*，合并只认 pluginId
// 撞车所以双条；模块端口写死清单、被占永远打不开且
// 健康检查误认占口服务。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/ds_binary_plugin.dart';
import 'package:fqapp/services/ds_server_plugin.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';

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

MarketPluginEntry ownVpm(String pluginId, String name, String version) =>
    MarketPluginEntry.fromJson({
      'pluginId': pluginId,
      'name': name,
      'version': version,
      'url': 'packages/x.vpm',
      'format': 'vpm',
      'category': '音乐',
    })!;

Map<String, dynamic> museRow(String id, String name, String version) => {
  'id': id,
  'name': name,
  'version': version,
  'type': 'import',
  'category': 'app',
  'url': 'https://e/$id-$version.vpm',
  'platforms': ['android'],
};

void main() {
  test('市场去重：MusicK/KTV 两市场各只留自家一条', () {
    final own = [
      ownVpm('com.fanren.plugin.vpm.musick', 'MusicK', '0.3.46'),
      ownVpm('com.fanren.plugin.vpm.ktv', '唱KTV', '2.7'),
    ];
    final museTv = parseMuseTvMarketText(
      jsonEncode({
        'plugins': [
          museRow('org.jmwpower.musick', 'MusicK', '0.3.2'),
          museRow('org.local.ktv', '唱KTV', '1.8'),
          museRow('org.local.drengine', 'dr引擎', '1.7.7'),
        ],
      }),
    );
    final merged = mergeMarketEntries(own, museTv);
    expect(merged.where((e) => e.name == 'MusicK').length, 1);
    expect(merged.where((e) => e.name == 'MusicK').single.version, '0.3.46');
    expect(merged.where((e) => e.name == '唱KTV').length, 1);
    expect(merged.where((e) => e.name == '唱KTV').single.version, '2.7');
    // 其它 MuseTV 模块照常追加。
    expect(merged.where((e) => e.name == 'dr引擎').length, 1);
    // 自家索引没拉到时 MuseTV 条目兜底照列，不整条弄没。
    final fallback = mergeMarketEntries(const [], museTv);
    expect(fallback.where((e) => e.name == 'MusicK').length, 1);
    expect(fallback.where((e) => e.name == '唱KTV').length, 1);
  });

  test('市场去重残余：自家索引内部双条+MuseTV非vpm形态不双条', () {
    // 自家索引/缓存本身含别名双条：只留自家条目 id 形态。
    final ownDup = mergeMarketEntries([
      ownVpm('org.jmwpower.musick', 'MusicK', '0.3.2'),
      ownVpm('com.fanren.plugin.vpm.musick', 'MusicK', '0.3.46'),
      ownVpm('com.fanren.plugin.vpm.ktv', '唱KTV', '2.7'),
      ownVpm('com.fanren.plugin.vpm.ktv', '唱KTV', '2.7'),
    ], const []);
    expect(ownDup.where((e) => e.name == 'MusicK').length, 1);
    expect(ownDup.where((e) => e.name == 'MusicK').single.version, '0.3.46');
    expect(ownDup.where((e) => e.name == '唱KTV').length, 1);
    // MuseTV 以后改 server 形态（pluginId 带 musetv. 前缀）
    // 别名归一仍撞自家条目，不出双条。
    final museServer = parseMuseTvMarketText(
      jsonEncode({
        'plugins': [
          {
            'id': 'org.jmwpower.musick',
            'name': 'MusicK',
            'version': '0.3.2',
            'type': 'server',
            'url': 'https://e/musick.zip',
            'platforms': ['android'],
          },
        ],
      }),
    );
    final merged = mergeMarketEntries([
      ownVpm('com.fanren.plugin.vpm.musick', 'MusicK', '0.3.46'),
    ], museServer);
    expect(merged.where((e) => e.name == 'MusicK').length, 1);
    // 别名账集合覆盖全部形态，装卸一并清。
    expect(
      marketEntryAliasIds('com.fanren.plugin.vpm.musick'),
      containsAll([
        'com.fanren.plugin.vpm.musick',
        'org.jmwpower.musick',
        'musetv.org.jmwpower.musick',
      ]),
    );
  });

  test('端口改写：参数/环境明确形态换口，不误伤同串数字', () {
    expect(
      rewriteDsPortText('-port 8999 -bind 127.0.0.1', 8999, 9001),
      '-port 9001 -bind 127.0.0.1',
    );
    expect(
      rewriteDsPortText('web --port=37777', 37777, 37778),
      'web --port=37778',
    );
    expect(
      rewriteDsPortText('-a 0.0.0.0 -p 8080 -r /x8080', 8080, 8081),
      '-a 0.0.0.0 -p 8081 -r /x8080',
    );
    expect(
      rewriteDsPortText('-ext-ctl 127.0.0.1:9090 -ext-ui ui', 9090, 9091),
      '-ext-ctl 127.0.0.1:9091 -ext-ui ui',
    );
    final env = rewriteDsPortEnv(
      {
        'HTTP_PORT': '5244',
        'HOME': '/data/5244',
        'URL': 'http://127.0.0.1:5244/',
      },
      5244,
      5245,
    );
    expect(env['HTTP_PORT'], '5245');
    expect(env['HOME'], '/data/5244');
    expect(env['URL'], 'http://127.0.0.1:5245/');
    // frp 端口只在配置文件：参数改写换不掉，判不可自动换。
    const frp = DsBinaryPluginInfo(
      id: 'frp',
      name: 'frp',
      title: 'frp',
      version: '1',
      desc: '',
      port: 7400,
      binaryName: 'frpc',
      params: '-c /storage/emulated/0/dsplayer/server/frpc/frpc.toml',
    );
    expect(dsBinaryCanRewritePort(frp), isFalse);
    const openlist = DsBinaryPluginInfo(
      id: 'OpenList',
      name: 'OpenList',
      title: 'OpenList',
      version: '1',
      desc: '',
      port: 5244,
      binaryName: 'openlist',
      params: 'server --data /storage/emulated/0/dsplayer/server/openlist',
      env: {'HTTP_PORT': '5244'},
    );
    expect(dsBinaryCanRewritePort(openlist), isTrue);
  });

  test('找空闲端口避开占用与其它模块端口', () async {
    final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(blocker.close);
    final occupied = blocker.port;
    expect(await dsPortIsFree(occupied), isFalse);
    final free = await findFreeDsPort(occupied - 1, avoid: {occupied + 1});
    expect(free, isNotNull);
    expect(free, isNot(occupied));
    expect(free, isNot(occupied + 1));
    expect(await dsPortIsFree(free!), isTrue);
  });

  test('binary 手动改端口落盘，覆盖装保留，占用拒绝', () async {
    final root = await Directory.systemTemp.createTemp('ds_port_test_');
    addTearDown(() => root.delete(recursive: true));
    final store = DsBinaryPluginStore(rootOverride: root);
    List<int> pkg(String version) {
      final elf = List<int>.filled(64, 0);
      elf[0] = 0x7F;
      elf[1] = 0x45;
      elf[2] = 0x4C;
      elf[3] = 0x46;
      elf[18] = 183;
      return zipOf({
        'plugin.json': jsonEncode({
          'name': 'duoju-ting',
          'title': '多聚听书',
          'version': version,
          'runtime': 'binary',
          'params': '-port 8999 -bind 127.0.0.1',
          'healthCheck': {'type': 'http', 'path': '/', 'port': 8999},
          'binaries': {'android': 'duoju-ting-android'},
        }),
        'duoju-ting-android': elf,
      });
    }

    final info = await store.installBytes(
      pkg('1.0'),
      preferredId: 'duoju-ting',
    );
    expect(info.port, 8999);
    expect(info.manifestPort, 8999);
    // 找一个真空闲口改过去。
    final free = await findFreeDsPort(18999);
    final updated = await store.setPort('duoju-ting', free!);
    expect(updated.port, free);
    expect(updated.manifestPort, 8999);
    expect(updated.portChanged, isTrue);
    expect((await store.infoOf('duoju-ting'))!.port, free);
    // 覆盖装新版不打回清单端口。
    final reinstalled = await store.installBytes(
      pkg('1.1'),
      preferredId: 'duoju-ting',
    );
    expect(reinstalled.port, free);
    expect(reinstalled.manifestPort, 8999);
    // 被占端口拒绝改。
    final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(blocker.close);
    await expectLater(
      store.setPort('duoju-ting', blocker.port),
      throwsFormatException,
    );
    await expectLater(store.setPort('duoju-ting', 80), throwsFormatException);
  });

  test('binary 端口被占自动换口拉起并落盘', () async {
    final python = File('/usr/bin/python3');
    if (!python.existsSync()) {
      markTestSkipped('无 python3，跳过真拉起');
      return;
    }
    final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(blocker.close);
    final root = await Directory.systemTemp.createTemp('ds_port_run_');
    addTearDown(() => root.delete(recursive: true));
    final store = DsBinaryPluginStore(rootOverride: root);
    final bytes = zipOf({
      'plugin.json': jsonEncode({
        'name': 'pyhttp',
        'title': 'PyHttp',
        'version': '1.0',
        'runtime': 'binary',
        'params': '-m http.server {port} --bind 127.0.0.1',
        'healthCheck': {'type': 'http', 'path': '/', 'port': blocker.port},
        'binaries': {'android': 'pyhttp-android'},
      }),
      'pyhttp-android': python.readAsBytesSync(),
    });
    await store.installBytes(bytes, preferredId: 'pyhttp');
    final ok = await store.ensureRunning('pyhttp');
    expect(ok, isTrue, reason: store.lastError ?? '');
    final info = (await store.infoOf('pyhttp'))!;
    expect(info.port, isNot(blocker.port));
    expect(info.manifestPort, blocker.port);
    expect(store.actualPortOf(info), info.port);
    expect(store.lastPortNotice, contains('自动改用'));
    await store.stop('pyhttp');
  });

  test('server 端口被占自动换口拉起，PORT 环境同步', () async {
    final python = File('/usr/bin/python3');
    if (!python.existsSync()) {
      markTestSkipped('无 python3，跳过真拉起');
      return;
    }
    final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(blocker.close);
    final root = await Directory.systemTemp.createTemp('ds_srv_port_');
    addTearDown(() => root.delete(recursive: true));
    final store = DsServerPluginStore(rootOverride: root);
    await store.installRuntimeBytes(
      zipOf({
        'plugin.json': jsonEncode({
          'name': 'nodejs',
          'runtime': 'binary-runtime',
          'binaries': {'android': 'node'},
        }),
        'bin/node': python.readAsBytesSync(),
      }),
    );
    await store.installBytes(
      zipOf({
        'server.json': jsonEncode({
          'serviceId': 'pysvc',
          'serviceName': 'PySvc',
          'workDir': 'svc',
          'entry': 'main.py',
          'port': blocker.port,
          'runtime': 'node',
          'env': {'PORT': '${blocker.port}'},
        }),
        'svc/main.py': '''
import os
from http.server import HTTPServer, BaseHTTPRequestHandler
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b'ok')
    def log_message(self, *a): pass
HTTPServer(('127.0.0.1', int(os.environ['PORT'])), H).serve_forever()
''',
      }),
    );
    final ok = await store.ensureRunning('pysvc');
    expect(ok, isTrue, reason: store.lastError ?? '');
    final info = (await store.infoOf('pysvc'))!;
    expect(info.port, isNot(blocker.port));
    expect(info.manifestPort, blocker.port);
    expect(store.actualPortOf(info), info.port);
    expect(store.lastPortNotice, contains('自动改用'));
    // 手动改口落盘。
    final free = await findFreeDsPort(28999);
    await store.setPort('pysvc', free!);
    expect((await store.infoOf('pysvc'))!.port, free);
    await store.stop('pysvc');
  });

  test('端口残余：改写形态/配置第二处/跨家族避让/pid验活', () async {
    expect(rewriteDsPortText('--listen :8999', 8999, 9001), '--listen :9001');
    expect(
      rewriteDsPortText('--addr=0.0.0.0:8999', 8999, 9001),
      '--addr=0.0.0.0:9001',
    );
    expect(
      rewriteDsPortText('port=8999 mport=8999', 8999, 9001),
      'port=9001 mport=8999',
    );
    expect(
      rewriteDsPortEnv(
        {'LISTEN': ':8999', 'APP_ADDR': '127.0.0.1:8999'},
        8999,
        9001,
      ),
      {'LISTEN': ':9001', 'APP_ADDR': '127.0.0.1:9001'},
    );
    // 配置文件第二处：json/yaml/frp/clash 形态一并同步。
    final tmp = await Directory.systemTemp.createTemp('ds_cfg_port_');
    addTearDown(() => tmp.delete(recursive: true));
    await File(
      '${tmp.path}/config.json',
    ).writeAsString('{"port": 8999, "name": "x"}');
    await File(
      '${tmp.path}/config.yaml',
    ).writeAsString('port: 8999\nexternal-controller: 127.0.0.1:7777\n');
    await File('${tmp.path}/frpc.toml').writeAsString('adminPort = 7777\n');
    final synced = await syncDsConfigPortFiles(
      roots: [tmp],
      from: 8999,
      to: 9001,
    );
    expect(synced.length, 3);
    expect(
      await File('${tmp.path}/config.json').readAsString(),
      contains('"port": 9001'),
    );
    expect(
      await File('${tmp.path}/config.yaml').readAsString(),
      contains('external-controller: 127.0.0.1:9001'),
    );
    expect(
      await File('${tmp.path}/frpc.toml').readAsString(),
      contains('adminPort = 9001'),
    );
    // 跨家族注册表+壳保留口避让。
    dsRegisterModulePort('other-family-mod', 19001);
    expect(dsAvoidPortsFor('me'), containsAll([19001, 1899, 9978]));
    expect(dsAvoidPortsFor('other-family-mod'), isNot(contains(19001)));
    dsRegisterModulePort('other-family-mod', 0);
    // pid 文件已死不认孤儿。
    final pidFile = File('${tmp.path}/x.pid');
    await pidFile.writeAsString('999999');
    expect(await dsPidFileAlive(pidFile), isFalse);
  });
}
