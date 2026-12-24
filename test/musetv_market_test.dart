import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/ds_binary_plugin.dart';
import 'package:fqapp/services/ds_server_plugin.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/module_role.dart';
import 'package:fqapp/services/system_engine_plugin.dart';

/// MuseTV 模块市场适配（用户 2026-12-24 07:32 发
/// kuby007/musetv-modules market.json 令适配进插件市场）：
/// 第二索引源合并、条目按形态映射到 DS 二进制/vpm/服务/
/// 源包/运行时/apk 宿主，下架/32 位/聚多星/音乐服务源/
/// 已内置引擎/html Web 源不列不可装。
void main() {
  Map<String, dynamic> row(
    String id, {
    String type = 'import',
    String category = 'env',
    String url = 'https://example.com/x.zip',
    List<String> platforms = const ['android'],
    List<String>? abis,
    bool delisted = false,
    String name = '',
  }) => {
    'id': id,
    'name': name.isEmpty ? id : name,
    'version': '1.0.0',
    'type': type,
    'category': category,
    'url': url,
    'size': 123,
    'sha256': 'abc',
    'platforms': platforms,
    if (abis != null) 'abis': abis,
    if (delisted) 'delisted': true,
    'desc': '说明',
    'author': '作者',
  };

  test('MuseTV 条目按形态映射宿主并按角色对应分类', () {
    final binary = museTvEntryFromJson(row('mediaProxy'))!;
    expect(binary.format, 'ds-binary');
    expect(binary.isDsBinary, isTrue);
    expect(binary.isMarketPurged, isTrue);
    expect(binary.installable, isFalse);
    // 媒体代理是系统引擎，不全堆 MuseTV模块/音乐。
    expect(binary.zone, '系统引擎');
    expect(binary.category, '系统引擎');
    expect(binary.matchesMarketCategory('系统引擎'), isFalse);
    expect(binary.matchesMarketCategory(kMuseTvMarketCategory), isFalse);
    expect(binary.pluginId, 'musetv.mediaProxy');

    final server = museTvEntryFromJson(
      row('danmu-api', type: 'server', category: 'app'),
    )!;
    expect(server.isDsServer, isTrue);
    expect(server.installable, isFalse);
    expect(server.isIdj, isFalse);

    final source = museTvEntryFromJson(
      row('legado-node-source', type: 'source', category: 'app'),
    )!;
    expect(source.isDsSource, isTrue);
    expect(source.installable, isFalse);

    final runtime = museTvEntryFromJson(row('nodejs'))!;
    expect(runtime.isDsRuntime, isTrue);
    expect(runtime.installable, isFalse);

    final apk = museTvEntryFromJson(
      row('aigw', type: 'apk', category: 'app', url: 'https://e/a.apk'),
    )!;
    expect(apk.isApk, isTrue);
    expect(apk.installable, isFalse);

    final vpm = museTvEntryFromJson(
      row(
        'org.local.drengine',
        category: 'app',
        url: 'https://e/drengine-1.7.7.vpm',
        name: 'dr引擎',
      ),
    )!;
    expect(vpm.isVpm, isTrue);
    expect(vpm.pluginId, 'org.local.drengine');
    // dr引擎是系统引擎，不能全部都是音乐模块。
    expect(vpm.zone, '系统引擎');
    expect(vpm.role.isMusic, isFalse);
  });

  test('MuseTV 不列：下架/32位/聚多星/音乐服务/html源/wanyuan', () {
    expect(
      museTvEntryFromJson(row('iptv-ccsh', type: 'live', delisted: true)),
      isNull,
    );
    expect(
      museTvEntryFromJson(row('nodejs-arm32', abis: ['armeabi-v7a'])),
      isNull,
    );
    expect(
      museTvEntryFromJson(row('org.jmwpower.juduoxing', name: '聚多星')),
      isNull,
    );
    expect(museTvEntryFromJson(row('juduoxing-ds', name: '聚多星 DS')), isNull);
    expect(museTvEntryFromJson(row('lx-sync', type: 'server')), isNull);
    expect(museTvEntryFromJson(row('go-music-dl')), isNull);
    expect(museTvEntryFromJson(row('music-api', type: 'server')), isNull);
    // 系统引擎照列进系统引擎分类、装进引擎仓。
    final mpv = museTvEntryFromJson(
      row('mpv', url: 'https://e/mpv.apk', abis: ['arm64-v8a']),
    )!;
    expect(mpv.isDsEngine, isTrue);
    expect(mpv.zone, '系统引擎');
    expect(mpv.installable, isFalse);
    expect(museTvEntryFromJson(row('jar'))!.isDsEngine, isTrue);
    expect(museTvEntryFromJson(row('magnet'))!.isDsEngine, isTrue);
    expect(
      museTvEntryFromJson(row('catlib', type: 'source'))!.isDsEngine,
      isTrue,
    );
    expect(museTvEntryFromJson(row('web-rules', type: 'source')), isNull);
    expect(museTvEntryFromJson(row('wanyuan')), isNull);
    expect(
      museTvEntryFromJson(row('mediaProxy', platforms: ['win32'])),
      isNull,
    );
  });

  test('两市场合并自家优先，MuseTV 旧版 vpm 撞车丢弃', () {
    final own = MarketPluginEntry.fromJson({
      'pluginId': 'org.local.ktv',
      'name': '唱KTV',
      'version': '3.6',
      'url': 'packages/ktv.vpm',
      'format': 'vpm',
      'category': '音乐',
    })!;
    final museTv = parseMuseTvMarketText(
      jsonEncode({
        'name': 'MuseTV 模块市场',
        'updatedAt': '2026-12-23',
        'plugins': [
          row(
            'org.local.ktv',
            category: 'app',
            url: 'https://e/ktv-1.8.vpm',
            name: '唱KTV',
          ),
          row('mediaProxy'),
          row('danmu-api', type: 'server', category: 'app'),
        ],
      }),
    );
    expect(museTv.length, 3);
    expect(museTv.first.updatedAt, '2026-12-23');
    final merged = mergeMarketEntries([own], museTv);
    expect(merged.length, 3);
    expect(merged.first.version, '3.6');
    expect(merged.where((e) => e.pluginId == 'org.local.ktv').length, 1);
  });

  test('DS 服务包/运行时包解析 server.json 与 binary-runtime', () {
    List<int> zipOf(Map<String, String> files) {
      final archive = Archive();
      for (final e in files.entries) {
        final bytes = utf8.encode(e.value);
        archive.addFile(ArchiveFile(e.key, bytes.length, bytes));
      }
      return ZipEncoder().encode(archive);
    }

    final server = parseDsServerZip(
      zipOf({
        'server.json': jsonEncode({
          'serviceId': 'danmu-api',
          'serviceName': '弹幕 API',
          'workDir': 'danmu-api',
          'entry': 'danmu_api/server.js',
          'port': 9321,
          'version': '1.0.2',
          'healthType': 'tcp',
        }),
        'danmu-api/danmu_api/server.js': 'console.log(1)',
      }),
    )!;
    expect(server.id, 'danmu-api');
    expect(server.port, 9321);
    expect(server.runtime, 'node');
    expect(server.runtimeMarketId, 'nodejs');
    expect(server.homeUrl, 'http://127.0.0.1:9321/');

    final phpServer = DsServerInfo.fromJson({
      'runtime': 'php',
      'workDir': 'epg-tool',
      'entry': 'router.php',
      'port': 5678,
      'serviceName': 'EPG 节目单服务',
    })!;
    expect(phpServer.runtimeMarketId, 'php');

    final runtime = parseDsRuntimeZip(
      zipOf({
        'plugin.json': jsonEncode({
          'name': 'nodejs',
          'runtime': 'binary-runtime',
          'binaries': {'android': 'node24-arm64'},
        }),
        'bin/node24-arm64': 'ELF',
      }),
    )!;
    expect(runtime.id, 'nodejs');
    expect(runtime.binaryRel, 'bin/node24-arm64');
  });

  test('DS binary 包 params/env/健康路径与附带文件解析', () {
    final elf = List<int>.filled(64, 0);
    elf[0] = 0x7F;
    elf[1] = 0x45;
    elf[2] = 0x4C;
    elf[3] = 0x46;
    elf[18] = 183; // arm64
    final archive = Archive()
      ..addFile(
        ArchiveFile.bytes(
          'plugin.json',
          utf8.encode(
            jsonEncode({
              'name': 'duoju-ting',
              'title': '多聚听书后台',
              'version': '1.9.3',
              'runtime': 'binary',
              'params': '-port 8999 -bind 127.0.0.1',
              'env': {'A': '1'},
              'binaries': {'android': 'duoju-ting-android'},
              'healthCheck': {'type': 'http', 'path': '/', 'port': 8999},
            }),
          ),
        ),
      )
      ..addFile(ArchiveFile('duoju-ting-android', elf.length, elf))
      ..addFile(ArchiveFile('assets/index.html', 5, utf8.encode('hello')));
    final bytes = ZipEncoder().encode(archive);
    final pkg = parseDsBinaryZip(bytes)!;
    expect(pkg.info.port, 8999);
    expect(pkg.info.params, '-port 8999 -bind 127.0.0.1');
    expect(pkg.info.env['A'], '1');
    expect(pkg.info.healthPath, '/');
    expect(pkg.extraFiles.keys, contains('assets/index.html'));
    expect(splitDsBinaryParams(pkg.info.params), [
      '-port',
      '8999',
      '-bind',
      '127.0.0.1',
    ]);
    expect(splitDsBinaryParams('-name "a b" -port 1'), [
      '-name',
      'a b',
      '-port',
      '1',
    ]);
  });

  test('模块角色对应：系统/工具/内容各归各，音乐只认 KTV/MusicK', () {
    expect(moduleRoleFor(id: 'org.local.ktv', name: '唱KTV').category, '音乐');
    expect(
      moduleRoleFor(id: 'org.jmwpower.musick', name: 'MusicK').category,
      '音乐',
    );
    expect(
      moduleRoleFor(id: 'org.local.catengine', name: '猫源引擎').category,
      '系统引擎',
    );
    expect(
      moduleRoleFor(id: 'org.vodplus.mihomo', name: 'Mihomo').category,
      '系统引擎',
    );
    expect(moduleRoleFor(id: 'nodejs', name: 'Node.js 运行时').category, '系统运行时');
    expect(moduleRoleFor(id: 'huangli', name: '老黄历').category, '工具');
    expect(moduleRoleFor(id: 'chinaciv', name: '文明中国').category, '工具');
    expect(moduleRoleFor(id: 'duoju-ting', name: '多聚听书').category, '听书');
    expect(moduleRoleFor(id: 'hgdj', name: '红果短剧').category, '短剧');
    expect(moduleRoleFor(id: 'legado-node', name: '阅读源').category, '阅读');
    expect(moduleRoleFor(id: 'duojupan', name: '多聚网盘').category, '网盘');
    // 底栏分组对应：听书/阅读进阅读组，系统不占底栏。
    expect(bottomNavModuleGroupFor('duoju-ting', '多聚听书'), 'reading');
    expect(bottomNavModuleGroupFor('legado-node', '阅读源·Node聚合'), 'reading');
    expect(bottomNavModuleGroupFor('hgdj', '红果短剧'), 'media');
    expect(bottomNavModuleGroupFor('org.local.drengine', 'dr引擎'), '');
    expect(bottomNavModuleGroupFor('nodejs', 'Node.js 运行时'), '');
    final tabs = bottomNavModuleTabs([
      (id: 'org.local.drengine', title: 'dr引擎'),
      (id: 'duoju-ting', title: '多聚听书'),
    ]);
    expect(tabs.keys, ['reading']);
  });

  test('系统引擎仓装卸与能力登记', () async {
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('catLib/cat.js', utf8.encode('//cat')));
    final bytes = ZipEncoder().encode(archive);
    final root = await Directory.systemTemp.createTemp('engine_test_');
    addTearDown(() => root.delete(recursive: true));
    final store = SystemEngineStore(rootOverride: root);
    final info = await store.installBytes(
      id: 'catlib',
      version: '1.0.1',
      bytes: bytes,
      isApk: false,
    );
    expect(info.capability, 'cat源库');
    expect(await store.hasCapability('cat源库'), isTrue);
    expect(await store.catLibDir(), endsWith('catLib'));
    await store.uninstall('catlib');
    expect(await store.installed(), isEmpty);
  });
}
