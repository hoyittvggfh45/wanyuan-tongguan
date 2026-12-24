// 鸿蒙群反馈（2026-12-24 13:08 @Yiyun693）：MusicK 音乐
// 可以了，唱KTV 提示音乐模块打开失败、模块 dex 已损坏、
// 入口类找不到；IPTV 直播改端口也不行，需同步改另一处
// 端口，hentai node 成人源同理。
// 定根一：宿主内存加载用 wrap().asReadOnlyBuffer()，
// AOSP DexFile 对非 direct buffer 调 array()，只读堆
// buffer 的 array() 抛 ReadOnlyBufferException，兜底从没
// 成功过；文件加载被拒开的唱KTV 就报 dex 损坏。改
// direct buffer。Dart 侧另加入口类在 dex 内校验，串包/
// 旧账 entry 对不上也重装。
// 定根二：iptv bundle 读 system-config.json.port 优先于
// 宿主 PORT/mport，持久化旧端口不同步改口无效；hentai
// 入口 --port 优先于 PORT。拉起前同步配置、显式传
// --port、PORT/mport 环境最后强制覆盖。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/ds_server_plugin.dart';
import 'package:fqapp/services/vpm_module.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('宿主内存加载 direct buffer，不再只读堆 buffer', () {
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('ByteBuffer.allocateDirect(dexBytes.length)'));
    expect(host, isNot(contains('wrap(dexBytes).asReadOnlyBuffer()')));
    final entry = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/Entry.java',
    ).readAsStringSync();
    expect(entry, contains('DEX_VERSION = 7'));
  });

  test('入口类在 dex 内校验：真包在、错入口不在', () {
    final bytes = File('assets/modules/ktv.vpm').readAsBytesSync();
    final pkg = parseVpmPackage(bytes)!;
    final dex = pkg.files['classes.dex']!;
    expect(isValidModuleDexBytes(dex), isTrue);
    expect(dexContainsEntryClass(dex, 'org.local.ktv.KtvModule'), isTrue);
    expect(dexContainsEntryClass(dex, 'org.local.ktv.WrongModule'), isFalse);
    expect(dexContainsEntryClass(dex, ''), isFalse);
  });

  test('唱KTV 旧账 entry 对不上 dex 时 ensureBuiltin 重装', () async {
    final root = await Directory.systemTemp.createTemp('ktv_entry_');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: root);
    final bytes = File('assets/modules/ktv.vpm').readAsBytesSync();
    final installed = await store.installBytes(bytes);
    expect(installed.entry, 'org.local.ktv.KtvModule');
    // 模拟旧账：module-info entry 写错，dex 与哈希标记都完好。
    final infoFile = File('${root.path}/org.local.ktv/module-info.json');
    final info = jsonDecode(await infoFile.readAsString()) as Map;
    info['entry'] = 'org.local.ktv.WrongModule';
    await infoFile.writeAsString(jsonEncode(info));
    expect((await store.infoOf(kKtvModuleId))!.entry, contains('Wrong'));
    final fixed = await store.ensureBuiltinKtvModule(
      assetLoader: (_) async =>
          ByteData.view(Uint8List.fromList(bytes).buffer),
    );
    expect(fixed!.entry, 'org.local.ktv.KtvModule');
    expect((await store.infoOf(kKtvModuleId))!.entry, 'org.local.ktv.KtvModule');
  });

  test('IPTV system-config 旧端口同步保留其它字段', () async {
    final serverDir = await Directory.systemTemp.createTemp('iptv_cfg_');
    addTearDown(() => serverDir.delete(recursive: true));
    final workDir = Directory('${serverDir.path}/iptv');
    final dataDir = Directory('${serverDir.path}/iptv-data');
    await dataDir.create(recursive: true);
    final config = File('${dataDir.path}/system-config.json');
    await config.writeAsString(jsonEncode({'port': 1905, 'host': 'x'}));
    final synced = await syncIptvSystemConfigPort(
      serverDir: serverDir,
      workDir: workDir,
      port: 1906,
    );
    expect(synced, contains(config.path));
    final decoded = jsonDecode(await config.readAsString()) as Map;
    expect(decoded['port'], 1906);
    expect(decoded['host'], 'x');
  });

  test('IPTV 无配置时预写主数据目录钉住实际端口', () async {
    final serverDir = await Directory.systemTemp.createTemp('iptv_cfg2_');
    addTearDown(() => serverDir.delete(recursive: true));
    final synced = await syncIptvSystemConfigPort(
      serverDir: serverDir,
      workDir: Directory('${serverDir.path}/iptv'),
      port: 2911,
    );
    expect(synced.length, 1);
    final decoded =
        jsonDecode(await File(synced.single).readAsString()) as Map;
    expect(decoded['port'], 2911);
  });

  test('服务拉起两处端口同步在树：iptv 配置+hentai --port+强制覆盖', () {
    final src = File('lib/services/ds_server_plugin.dart').readAsStringSync();
    expect(src, contains('syncIptvSystemConfigPort('));
    expect(src, contains("if (info.id == 'hentai-node') '--port'"));
    expect(src, contains("'mport': '\${info.port}'"));
  });
}
