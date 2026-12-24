// 卸载连页签一起卸载（用户 2026-12-24 00:32 令）：
// 最后一个 vpm 卸掉顶部「模块」页签消失；内置唱KTV
// 卸掉记墓碑，启动扫装/进模块区不再自动装回复活页签；
// 手动再装清墓碑。DS/vpm 卸载事件带模块 id，底栏当场
// 摘钮不等异步重扫。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/ds_binary_plugin.dart';
import 'package:fqapp/services/vpm_module.dart';
import 'package:fqapp/widgets/home/home_tab_bar.dart';

List<int> _validDex() {
  final bytes = List<int>.filled(256, 0);
  bytes.setRange(0, 8, utf8.encode('dex\n035\x00'));
  void put32(int off, int v) {
    for (var i = 0; i < 4; i++) {
      bytes[off + i] = (v >> (8 * i)) & 0xff;
    }
  }

  put32(32, bytes.length);
  put32(36, 112);
  put32(40, 0x12345678);
  // 真定义入口类 Lorg/local/ktv/Entry;（parse 验入口在 dex）。
  put32(56, 1);
  put32(60, 112);
  put32(64, 1);
  put32(68, 116);
  put32(96, 1);
  put32(100, 120);
  put32(112, 152);
  const descriptor = 'Lorg/local/ktv/Entry;';
  bytes[152] = descriptor.length;
  bytes.setRange(153, 153 + descriptor.length, utf8.encode(descriptor));
  bytes.setRange(12, 32, sha1.convert(bytes.sublist(32)).bytes);
  var a = 1;
  var b = 0;
  for (final x in bytes.sublist(12)) {
    a = (a + x) % 65521;
    b = (b + a) % 65521;
  }
  put32(8, (b << 16) | a);
  return bytes;
}

List<int> _vpm({String id = kKtvModuleId, String name = '唱KTV'}) {
  final dex = _validDex();
  final manifest = {
    'id': id,
    'name': name,
    'version': '3.6',
    'versionCode': kBuiltinKtvVersionCode,
    'sdk': 8,
    'entry': 'org.local.ktv.Entry',
    'desktopRoute': 'home',
    'kind': 'ui',
    'files': {'classes.dex': sha256.convert(dex).toString()},
  };
  final archive = Archive()
    ..addFile(
      ArchiveFile(
        'manifest.json',
        utf8.encode(jsonEncode(manifest)).length,
        utf8.encode(jsonEncode(manifest)),
      ),
    )
    ..addFile(ArchiveFile('classes.dex', dex.length, dex));
  return ZipEncoder().encode(archive);
}

List<int> _dsZip() {
  final elf = Uint8List(64);
  elf[0] = 0x7f;
  elf[1] = 0x45;
  elf[2] = 0x4c;
  elf[3] = 0x46;
  elf[4] = 2;
  elf[5] = 1;
  elf[18] = 183;
  final manifest = utf8.encode(
    jsonEncode({
      'runtime': 'binary',
      'name': '多聚阅听',
      'title': '多聚阅听',
      'version': '0.1.0',
      'binaries': {'android': 'duojuyuetting-arm64'},
      'healthCheck': {'port': 2595},
    }),
  );
  final archive = Archive()
    ..addFile(ArchiveFile('plugin.json', manifest.length, manifest))
    ..addFile(ArchiveFile('duojuyuetting-arm64', elf.length, elf));
  return ZipEncoder().encode(archive);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('顶部模块页签随已装 vpm 显隐：最后一个卸掉页签消失', () {
    final withModule = visibleHomeCategories(hasVpmModules: true);
    expect(withModule.last.label, coreModuleHomeCategoryLabel);
    final withoutModule = visibleHomeCategories(hasVpmModules: false);
    expect(
      withoutModule.map((c) => c.label),
      isNot(contains(coreModuleHomeCategoryLabel)),
    );
    // 模块恒在表尾，摘页签不移位其余分类下标。
    expect(
      withoutModule.map((c) => c.label),
      withModule.take(withModule.length - 1).map((c) => c.label),
    );
  });

  test('内置唱KTV 卸载记墓碑：不自动装回，手动再装清墓碑', () async {
    final root = await Directory.systemTemp.createTemp('vpm_uninstall_tab');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: root, closeModule: (_) async {});
    var loads = 0;
    Future<ByteData> loader(String path) async {
      loads++;
      return ByteData.sublistView(Uint8List.fromList(_vpm()));
    }

    final installed = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(installed?.id, kKtvModuleId);
    expect(store.hasInstalledModules.value, isTrue);
    expect(loads, 1);

    await store.uninstall(kKtvModuleId);
    expect(await store.installed(), isEmpty);
    expect(store.hasInstalledModules.value, isFalse);
    expect(store.lastInstalledChange.value?.moduleId, kKtvModuleId);
    expect(store.lastInstalledChange.value?.installed, isFalse);
    expect(
      store.lastInstalledChange.value?.revision,
      store.installedRevision.value,
    );

    // 卸载触发的导航重扫/重启扫装都不能把唱KTV 与页签装回。
    final again = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(again, isNull);
    expect(loads, 1, reason: '墓碑在，自动装连资产都不读');
    expect(await store.installed(), isEmpty);
    expect(store.hasInstalledModules.value, isFalse);

    // 用户手动再装：清墓碑，页签回来，之后自动保活照常。
    await store.installBytes(_vpm());
    expect(store.hasInstalledModules.value, isTrue);
    final kept = await store.ensureBuiltinKtvModule(
      assetLoader: (_) async => throw StateError('已装同版不应读资产'),
    );
    expect(kept?.id, kKtvModuleId);
  });

  test('卸一个还剩别的 vpm：顶部页签保留，只摘被卸模块', () async {
    final root = await Directory.systemTemp.createTemp('vpm_uninstall_one');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: root, closeModule: (_) async {});
    await store.installBytes(_vpm());
    await store.installBytes(_vpm(id: 'org.jmwpower.musick', name: 'MusicK'));
    await store.uninstall('org.jmwpower.musick');
    expect((await store.installed()).keys, [kKtvModuleId]);
    expect(store.hasInstalledModules.value, isTrue);
    expect(store.lastInstalledChange.value?.moduleId, 'org.jmwpower.musick');
    expect(store.lastInstalledChange.value?.installed, isFalse);
  });

  test('DS 模块卸载事件带 id：底栏可当场摘页签', () async {
    final root = await Directory.systemTemp.createTemp('ds_uninstall_tab');
    addTearDown(() => root.delete(recursive: true));
    final store = DsBinaryPluginStore(rootOverride: root);
    final info = await store.installBytes(_dsZip());
    expect(store.lastInstalledChange.value?.installed, isTrue);
    await store.uninstall(info.id);
    expect(await store.installed(), isEmpty);
    expect(store.lastInstalledChange.value?.moduleId, info.id);
    expect(store.lastInstalledChange.value?.installed, isFalse);
    expect(
      store.lastInstalledChange.value?.revision,
      store.installedRevision.value,
    );
  });

  test('导航接线：底栏卸载当场摘钮、首页顶部页签随 presence 显隐', () {
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('lastInstalledChange'));
    expect(main, contains('_removeUninstalledModuleTab'));
    final home = File('lib/pages/home_page.dart').readAsStringSync();
    expect(home, contains('hasInstalledModules'));
    expect(home, contains('visibleHomeCategories'));
  });
}
