import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/ds_binary_plugin.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';

List<int> _zip(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encode(archive);
}

List<int> _elf(int machine) {
  final bytes = List<int>.filled(64, 0);
  bytes[0] = 0x7F;
  bytes[1] = 0x45;
  bytes[2] = 0x4C;
  bytes[3] = 0x46;
  bytes[18] = machine & 0xFF;
  bytes[19] = machine >> 8;
  return bytes;
}

void main() {
  test('DS 二进制 zip 解析：多聚短剧形态', () {
    final bytes = _zip({
      'plugin.json': utf8.encode(
        jsonEncode({
          'runtime': 'binary',
          'name': '多聚短剧',
          'title': '多聚短剧',
          'version': '0.1.1',
          'binaries': {'android': 'duojudrama-安卓'},
          'params': '-port 2593',
          'healthCheck': {'type': 'http', 'path': '/health', 'port': 2593},
        }),
      ),
      'duojudrama-安卓': _elf(183),
    });
    expect(looksLikeDsBinaryZip(bytes), isTrue);
    final pkg = parseDsBinaryZip(bytes)!;
    expect(pkg.info.id, 'duojudrama');
    expect(pkg.info.port, 2593);
    expect(pkg.info.homeUrl, 'http://127.0.0.1:2593/');
  });

  test('非 DS zip 不认、坏架构拒装', () {
    expect(looksLikeDsBinaryZip(utf8.encode('hello')), isFalse);
    final bad = _zip({
      'plugin.json': utf8.encode(
        jsonEncode({
          'runtime': 'binary',
          'name': 'x',
          'binaries': {'android': 'x-安卓'},
          'healthCheck': {'port': 2593},
        }),
      ),
      'x-安卓': _elf(40),
    });
    expect(() => parseDsBinaryZip(bad), throwsFormatException);
  });

  test('市场 ds 条目可装、idj 不误认', () {
    const entry = MarketPluginEntry(
      pluginId: 'com.fanren.plugin.ds.duojudrama',
      name: '多聚短剧',
      version: '0.1.1',
      url: 'packages/duojudrama-v0.1.1.zip',
      format: 'ds-binary',
      sha256: '',
      size: 1,
      stations: 1,
      category: '短剧',
      updatedAt: '2026-12-23',
    );
    expect(entry.isDsBinary, isTrue);
    expect(entry.isIdj, isFalse);
    // 市场清理（2026-12-24 17:57 只留站点+MusicK）：DS 模块市场不列不可装。
    expect(entry.isMarketPurged, isTrue);
    expect(entry.installable, isFalse);
    expect(entry.dsId, 'duojudrama');
    expect(entry.matchesMarketCategory('短剧'), isFalse);
  });

  test('装卸落盘往返', () async {
    final root = await Directory.systemTemp.createTemp('ds_plugin_test');
    addTearDown(() => root.delete(recursive: true));
    final store = DsBinaryPluginStore(rootOverride: root);
    final bytes = _zip({
      'plugin.json': utf8.encode(
        jsonEncode({
          'runtime': 'binary',
          'name': '多聚阅听',
          'version': '0.1.0',
          'binaries': {'android': 'duojuyuetting-安卓'},
          'healthCheck': {'port': 2595},
        }),
      ),
      'duojuyuetting-安卓': _elf(183),
    });
    final info = await store.installBytes(bytes);
    expect(info.id, 'duojuyuetting');
    expect((await store.installed()).keys, contains('duojuyuetting'));
    await store.uninstall('duojuyuetting');
    expect(await store.installed(), isEmpty);
  });

  test('聚多星已删除：市场不列不可装、拒装、已装扫除', () async {
    const entry = MarketPluginEntry(
      pluginId: 'com.fanren.plugin.ds.juduoxing',
      name: '聚多星',
      version: '0.7.3',
      url: 'packages/juduoxing-v0.7.3.zip',
      format: 'ds-binary',
      sha256: '',
      size: 1,
      stations: 1,
      category: '短剧',
      updatedAt: '2026-12-23',
    );
    expect(entry.isRemovedJuduoxing, isTrue);
    expect(entry.installable, isFalse);
    expect(entry.matchesMarketCategory('全部插件'), isFalse);
    expect(entry.matchesMarketCategory('短剧'), isFalse);
    expect(isRemovedJuduoxing('juduoxing', '聚多星', '聚多星'), isTrue);
    expect(isRemovedJuduoxing('duojudrama', '多聚短剧', '多聚短剧'), isFalse);

    final root = await Directory.systemTemp.createTemp('ds_juduoxing_test');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final store = DsBinaryPluginStore(rootOverride: root);
    final bytes = _zip({
      'plugin.json': utf8.encode(
        jsonEncode({
          'runtime': 'binary',
          'name': '聚多星',
          'title': '聚多星',
          'version': '0.7.3',
          'binaries': {'android': 'juduoxing-安卓'},
          'healthCheck': {'port': 2577},
        }),
      ),
      'juduoxing-安卓': _elf(183),
    });
    await expectLater(
      store.installBytes(bytes),
      throwsA(isA<FormatException>()),
    );
    // 存量已装落盘：installed() 扫到即删、不进已装表。
    final dir = Directory('${root.path}/juduoxing');
    await dir.create(recursive: true);
    await File('${dir.path}/plugin-info.json').writeAsString(
      jsonEncode({
        'id': 'juduoxing',
        'name': '聚多星',
        'title': '聚多星',
        'version': '0.7.3',
        'desc': '',
        'port': 2577,
        'binaryName': 'juduoxing-安卓',
      }),
    );
    expect(await store.installed(), isEmpty);
    expect(await dir.exists(), isFalse);
  });
}
