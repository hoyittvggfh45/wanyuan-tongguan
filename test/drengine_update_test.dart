// dr引擎更新（2026-12-30 用户上传 drengine.vpm 令
// 「引擎更新一下」）：v1.7.15/sdk12/kind engine,ui,native
// 真包解析、已装旧版自动更新、未装不强装。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/vpm_module.dart';

List<int> _dexWithEntry(String descriptor) {
  final bytes = List<int>.filled(512, 0);
  bytes.setRange(0, 8, utf8.encode('dex\n035\x00'));
  void put32(int off, int v) {
    for (var i = 0; i < 4; i++) {
      bytes[off + i] = (v >> (8 * i)) & 0xff;
    }
  }

  put32(32, bytes.length);
  put32(36, 112);
  put32(56, 1);
  put32(60, 112);
  put32(64, 1);
  put32(68, 116);
  put32(96, 1);
  put32(100, 120);
  put32(112, 152);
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

List<int> _oldDrEngine() {
  final dex = _dexWithEntry('Lorg/local/drengine/DrEngineModule;');
  final manifest = utf8.encode(
    jsonEncode({
      'id': kDrEngineModuleId,
      'name': 'dr引擎',
      'version': '1.7.7',
      'versionCode': 53,
      'sdk': 11,
      'entry': 'org.local.drengine.DrEngineModule',
      'kind': 'engine,ui,native',
      'files': {'classes.dex': sha256.convert(dex).toString()},
    }),
  );
  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifest.length, manifest))
    ..addFile(ArchiveFile('classes.dex', dex.length, dex));
  return ZipEncoder().encode(archive);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dr引擎 v1.7.15 真包解析：sdk12 引擎形态原生库齐', () {
    final bytes = File('assets/modules/drengine.vpm').readAsBytesSync();
    expect(sha256.convert(bytes).toString(), kDrEnginePackageSha256);
    final pkg = parseVpmPackage(bytes);
    expect(pkg, isNotNull);
    expect(pkg!.info.id, kDrEngineModuleId);
    expect(pkg.info.version, '1.7.15');
    expect(pkg.info.versionCode, kDrEngineVersionCode);
    expect(pkg.info.sdk, 12);
    expect(pkg.info.isEngine, isTrue);
    expect(pkg.info.autoLoad, isTrue);
    expect(pkg.files.keys, contains('lib/arm64-v8a/libquickjs.so'));
    expect(pkg.files.keys, contains('lib/arm64-v8a/libdrpump.so'));
  });

  test('已装旧版自动更新到 61，未装不强装', () async {
    final root = await Directory.systemTemp.createTemp('drengine_test');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: root);
    final realBytes = File('assets/modules/drengine.vpm').readAsBytesSync();
    Future<ByteData> loader(String _) async =>
        ByteData.sublistView(Uint8List.fromList(realBytes));

    // 未装：不强装。
    expect(await store.ensureDrEngineUpdate(assetLoader: loader), isNull);
    expect((await store.installed()).containsKey(kDrEngineModuleId), isFalse);

    // 已装旧版 1.7.7：自动更新到 v1.7.15。
    await store.installBytes(_oldDrEngine());
    final updated = await store.ensureDrEngineUpdate(assetLoader: loader);
    expect(updated?.version, '1.7.15');
    expect(updated?.versionCode, kDrEngineVersionCode);
    expect(
      (await store.installed())[kDrEngineModuleId]?.versionCode,
      kDrEngineVersionCode,
    );

    // 已是新版：不重复装，原样返回。
    final again = await store.ensureDrEngineUpdate(assetLoader: loader);
    expect(again?.versionCode, kDrEngineVersionCode);
  });
}
