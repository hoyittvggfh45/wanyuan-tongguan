import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/local_file_import.dart';
import 'package:fqapp/services/vpm_module.dart';

// 用户 2026-12-23 22:17 截图：MusicK-v0.3.46.bin 批量导入
// 失败「MusicBox/MusicK 已被唱KTV 替换删除，不再安装」。
// 定根手机现行补丁 55/56 仍是旧墓碑（MusicK 21:19 已令
// 恢复上架，解除墓碑在合并补丁 65）；且电报把 .vpm 改名
// 成 .bin，本地选择器此前不放行 .bin。本测钉：选择器三
// 入口放行 .bin、改名 .bin 的 MusicK 包按内容真装成功。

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

List<int> _musickVpm() {
  final dex = _validDex();
  final manifest = {
    'id': 'org.jmwpower.musick',
    'name': 'MusicK',
    'version': '0.3.46',
    'versionCode': 46,
    'kind': 'engine,native,ui',
    'sdk': 11,
    'minSdk': 26,
    'abi': 'any',
    'entry': 'org.jmwpower.musick.MusicModule',
    'desktopRoute': 'home',
    'files': {'classes.dex': sha256.convert(dex).toString()},
  };
  final manifestBytes = utf8.encode(jsonEncode(manifest));
  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
    ..addFile(ArchiveFile('classes.dex', dex.length, dex))
    ..addFile(ArchiveFile('signer.pub', 3, [1, 2, 3]))
    ..addFile(ArchiveFile('signature.sig', 3, [4, 5, 6]));
  return ZipEncoder().encode(archive);
}

void main() {
  test('MusicK 改名 .bin 批量导入真装成功，不再墓碑拒装', () async {
    expect(kLocalImportExtensions, contains('bin'));
    final mgmt = File(
      'lib/pages/source_management_page.dart',
    ).readAsStringSync();
    expect(mgmt, contains("extensions: ['zip', 'vpm', 'bin']"));
    final market = File(
      'lib/widgets/mine/plugin_market_xp.dart',
    ).readAsStringSync();
    expect(market, contains("extensions: const ['vpm', 'zip', 'bin']"));

    TestWidgetsFlutterBinding.ensureInitialized();
    final support = await Directory.systemTemp.createTemp('musick_bin_');
    addTearDown(() => support.delete(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => support.path,
        );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
    });

    // 真包在时用真包（与截图同版 v0.3.46），不在用 fixture。
    final real = File(
      '${Platform.environment['HOME']}/workspace/user/files/'
      'MusicK-v0.3.46_188_pghv.vpm',
    );
    final bytes = real.existsSync() ? real.readAsBytesSync() : _musickVpm();
    final batch = await LocalFileImportService.instance.importPickedFiles([
      (name: 'MusicK-v0.3.46.bin', bytes: bytes, error: null),
    ]);
    expect(batch.successCount, 1, reason: batch.summaryText);
    expect(batch.summaryText, contains('MusicK'));
    final installed = await VpmModuleStore.instance.installed();
    expect(installed.keys, contains('org.jmwpower.musick'));
  });
}
