import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/services/external_file_intake.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/local_file_import.dart';
import 'package:fqapp/services/vpm_module.dart';

// vpm 音乐模块（MusicBox，2026-12-23 用户令适配）：验包
// （kind/sdk/dex/逐文件哈希/越界）、落盘装卸、市场音乐
// 分类只对 vpm 豁免、底栏归属多媒体组。

List<int> _dex() {
  final bytes = List<int>.filled(256, 0);
  bytes.setRange(0, 8, utf8.encode('dex\n035\x00'));
  return bytes;
}

List<int> _elfArm64() {
  final bytes = List<int>.filled(64, 0);
  bytes.setRange(0, 4, [0x7F, 0x45, 0x4C, 0x46]);
  bytes[18] = 183; // e_machine EM_AARCH64
  return bytes;
}

List<int> _vpm({
  int sdk = 8,
  String kind = 'ui',
  bool tamperHash = false,
  bool traversal = false,
  bool nativeLib = false,
}) {
  final dex = _dex();
  final icon = utf8.encode('fake-png');
  final so = _elfArm64();
  final files = <String, String>{
    'classes.dex': sha256.convert(dex).toString(),
    'assets/module-icon.png': tamperHash
        ? sha256.convert(utf8.encode('other')).toString()
        : sha256.convert(icon).toString(),
    'lib/arm64-v8a/libmusick.so': sha256.convert(so).toString(),
  };
  final manifest = {
    'id': 'org.local.ktv',
    'name': '唱KTV',
    'version': '0.9.165',
    'versionCode': 235,
    'kind': kind,
    'sdk': sdk,
    'minSdk': 26,
    'abi': 'any',
    'entry': 'org.local.ktv.KtvModule',
    'desktopRoute': 'home',
    'icon': 'assets/module-icon.png',
    'files': files,
  };
  final archive = Archive()
    ..addFile(
      ArchiveFile(
        'manifest.json',
        utf8.encode(jsonEncode(manifest)).length,
        utf8.encode(jsonEncode(manifest)),
      ),
    )
    ..addFile(ArchiveFile('classes.dex', dex.length, dex))
    ..addFile(ArchiveFile('assets/module-icon.png', icon.length, icon))
    ..addFile(
      ArchiveFile('lib/arm64-v8a/libmusick.so', so.length, so),
    )
    ..addFile(ArchiveFile('signer.pub', 3, [1, 2, 3]))
    ..addFile(ArchiveFile('signature.sig', 3, [4, 5, 6]));
  if (traversal) {
    archive.addFile(ArchiveFile('../evil.txt', 4, utf8.encode('evil')));
  }
  return ZipEncoder().encode(archive);
}

void main() {
  test('真包 MusicBox 解析（文件在时）', () {
    final candidates = [
      '../../user/files/MusicBox-v0.9.165_181_l7mf.vpm',
      '${Platform.environment['HOME']}/workspace/user/files/'
          'MusicBox-v0.9.165_181_l7mf.vpm',
    ];
    File? real;
    for (final path in candidates) {
      final file = File(path);
      if (file.existsSync()) {
        real = file;
        break;
      }
    }
    if (real == null) return; // 读不到真包时 fixture 覆盖同口径。
    final bytes = real.readAsBytesSync();
    expect(looksLikeVpm(bytes), isTrue);
    final pkg = parseVpmPackage(bytes)!;
    expect(pkg.info.id, 'com.blanktimeline.musicbox');
    expect(pkg.info.name, 'MusicBox');
    expect(pkg.info.version, '0.9.165');
    expect(pkg.info.versionCode, 235);
    expect(pkg.info.sdk, 8);
    expect(pkg.info.entry, 'com.blanktimeline.musicbox.MusicModule');
    expect(pkg.info.desktopRoute, 'home');
    expect(pkg.files.keys, contains('assets/module-icon.png'));
  });

  test('MusicK 形态 sdk11 复合 kind 原生后端解析+落盘', () async {
    final bytes = _vpm(sdk: 11, kind: 'engine,native,ui', nativeLib: true);
    expect(looksLikeVpm(bytes), isTrue);
    final pkg = parseVpmPackage(bytes)!;
    expect(pkg.info.sdk, 11);
    expect(pkg.files.keys, contains('lib/arm64-v8a/libmusick.so'));
    final root = await Directory.systemTemp.createTemp('vpm_musick_test');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(
      rootOverride: root,
      closeModule: (_) async {},
    );
    final info = await store.installBytes(bytes);
    final dir = Directory('${root.path}/${info.id}');
    expect(
      await File('${dir.path}/lib/arm64-v8a/libmusick.so').exists(),
      isTrue,
    );
    expect(await File('${dir.path}/package.vpm').exists(), isTrue);
    final mode =
        (await File('${dir.path}/lib/arm64-v8a/libmusick.so').stat()).mode;
    expect(mode & 0x49, isNonZero, reason: '原生后端应有可执行位');
  });

  test('真包 MusicK 解析（文件在时）', () {
    final file = File(
      '${Platform.environment['HOME']}/workspace/user/files/'
      'MusicK-v0.3.46_188_pghv.vpm',
    );
    if (!file.existsSync()) return;
    final bytes = file.readAsBytesSync();
    expect(looksLikeVpm(bytes), isTrue);
    final pkg = parseVpmPackage(bytes)!;
    expect(pkg.info.id, 'org.jmwpower.musick');
    expect(pkg.info.name, 'MusicK');
    expect(pkg.info.version, '0.3.46');
    expect(pkg.info.sdk, 11);
    expect(pkg.info.entry, 'org.jmwpower.musick.MusickModule');
    expect(pkg.files.keys, contains('lib/arm64-v8a/libmusick.so'));
    // 沉浸首页（用户 2026-12-23 截图「要这个的界面」）：
    // 清单 navigation=immersive+homeRoute=home 必须认，
    // 壳不摆顶栏、打开走 homeRoute。
    expect(pkg.info.navigation, 'immersive');
    expect(pkg.info.immersive, isTrue);
    expect(pkg.info.homeRoute, 'home');
    expect(pkg.info.openRoute, 'home');
    final roundTrip = VpmModuleInfo.fromJson(pkg.info.toJson())!;
    expect(roundTrip.immersive, isTrue);
    expect(roundTrip.openRoute, 'home');
  });

  test('真包唱KTV 解析（文件在时，替换音乐模块）', () {
    final file = File(
      '${Platform.environment['HOME']}/workspace/user/files/'
      '_KTV_196_85a8.vpm',
    );
    if (!file.existsSync()) return;
    final bytes = file.readAsBytesSync();
    expect(looksLikeVpm(bytes), isTrue);
    final pkg = parseVpmPackage(bytes)!;
    expect(pkg.info.id, 'org.local.ktv');
    expect(pkg.info.name, '唱KTV');
    expect(pkg.info.version, '2.7');
    expect(pkg.info.sdk, 8);
    expect(pkg.info.entry, 'org.local.ktv.KtvModule');
    expect(pkg.info.openRoute, 'home');
    expect(pkg.files.keys, contains('assets/module-icon.png'));
    // 宿主契约：KTV dex 引用 ModuleEnvironment.moduleId()
    // 与 PageHost.back()，此前宿主缺这两法打开必崩，须在树。
    final env = File(
      'android/hotpatch-dex/src/com/fongmi/vodplus/module/'
      'ModuleEnvironment.java',
    ).readAsStringSync();
    final pageHost = File(
      'android/hotpatch-dex/src/com/fongmi/vodplus/module/'
      'PageHost.java',
    ).readAsStringSync();
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    final page = File('lib/pages/vpm_module_page.dart').readAsStringSync();
    expect(env, contains('default String moduleId()'));
    expect(pageHost, contains('default void back()'));
    expect(host, contains('public String moduleId()'));
    expect(host, contains('public void back()'));
    expect(host, contains('invokeMethod("closePage"'));
    expect(page, contains("call.method == 'closePage'"));
  });

  test('无 navigation/homeRoute 旧账不沉浸、路由回落 desktopRoute', () {
    final info = VpmModuleInfo.fromJson({
      'id': 'com.blanktimeline.musicbox',
      'entry': 'com.blanktimeline.musicbox.MusicModule',
      'desktopRoute': 'home',
    })!;
    expect(info.immersive, isFalse);
    expect(info.openRoute, 'home');
  });

  test('fixture 解析成功、非 vpm 不认', () {
    final bytes = _vpm();
    expect(looksLikeVpm(bytes), isTrue);
    final pkg = parseVpmPackage(bytes)!;
    expect(pkg.info.id, 'org.local.ktv');
    expect(pkg.info.name, '唱KTV');
    expect(looksLikeVpm(utf8.encode('hello')), isFalse);
    expect(parseVpmPackage(utf8.encode('hello')), isNull);
    // Hope 形态（manifest+main.js、无 dex、kind 非 ui）不误认。
    final hope = Archive()
      ..addFile(
        ArchiveFile(
          'manifest.json',
          utf8.encode('{"id":"x","name":"x"}').length,
          utf8.encode('{"id":"x","name":"x"}'),
        ),
      )
      ..addFile(ArchiveFile('main.js', 2, utf8.encode('//')));
    expect(looksLikeVpm(ZipEncoder().encode(hope)), isFalse);
  });

  test('哈希篡改/sdk 过高/越界/kind 不对都拒装', () {
    expect(
      () => parseVpmPackage(_vpm(tamperHash: true)),
      throwsFormatException,
    );
    expect(() => parseVpmPackage(_vpm(sdk: 12)), throwsFormatException);
    expect(() => parseVpmPackage(_vpm(traversal: true)), throwsFormatException);
    expect(() => parseVpmPackage(_vpm(kind: 'service')), throwsFormatException);
    // 形态对但包坏：looksLike 仍认，导入链报中文原因不落文本判型。
    expect(looksLikeVpm(_vpm(sdk: 12)), isTrue);
  });

  test('store 装卸落盘：dex 只读、data 保留、卸载先关模块', () async {
    final root = await Directory.systemTemp.createTemp('vpm_module_test');
    addTearDown(() => root.delete(recursive: true));
    final closed = <String>[];
    final store = VpmModuleStore(
      rootOverride: root,
      closeModule: (id) async => closed.add(id),
    );
    final info = await store.installBytes(_vpm());
    expect(info.id, 'org.local.ktv');
    expect((await store.installed()).keys, contains(info.id));
    expect((await store.infoOf(info.id))?.version, '0.9.165');
    final dir = Directory('${root.path}/${info.id}');
    expect(await File('${dir.path}/classes.dex').exists(), isTrue);
    expect(await File('${dir.path}/assets/module-icon.png').exists(), isTrue);
    expect(await File('${dir.path}/module-info.json').exists(), isTrue);
    // dex 只读（无写位）。
    final mode = (await File('${dir.path}/classes.dex').stat()).mode;
    expect(mode & 0x92, 0, reason: 'dex 应为只读 444');
    expect(await store.dexPathOf(info.id), '${dir.path}/classes.dex');
    expect(await store.dataDirOf(info.id), '${dir.path}/data');

    // 覆盖更新保留 data/。
    await File('${dir.path}/data/keep.txt').writeAsString('keep');
    final revision = store.installedRevision.value;
    await store.installBytes(_vpm());
    expect(store.installedRevision.value, revision + 1);
    expect(await File('${dir.path}/data/keep.txt').exists(), isTrue);

    await store.uninstall(info.id);
    expect(closed, contains(info.id));
    expect(await store.installed(), isEmpty);
    expect(await dir.exists(), isFalse);
  });

  test('市场 vpm 条目：音乐区可装，音乐站源照删', () {
    const entry = MarketPluginEntry(
      pluginId: 'org.local.ktv',
      name: '唱KTV',
      version: '2.7',
      url: 'packages/ktv-v2.7.vpm',
      format: 'vpm',
      sha256: '',
      size: 1,
      stations: 0,
      category: '音乐',
      updatedAt: '2026-12-23',
    );
    expect(entry.isVpm, isTrue);
    expect(entry.isIdj, isFalse);
    expect(entry.zone, '音乐');
    expect(entry.isRemovedCategory, isFalse);
    expect(entry.isMusicEntry, isFalse);
    expect(entry.installable, isTrue);
    expect(entry.matchesMarketCategory('音乐'), isTrue);
    expect(entry.matchesMarketCategory('全部插件'), isTrue);
    expect(marketHasUpdate(entry, '2.6'), isTrue);

    const musicSite = MarketPluginEntry(
      pluginId: 'com.fanren.plugin.jar.music1',
      name: '音乐站',
      version: '1.0.0',
      url: 'https://example.com/a.exe',
      format: 'fxp1',
      sha256: '',
      size: 1,
      stations: 1,
      category: '音乐',
      updatedAt: '',
    );
    expect(musicSite.isVpm, isFalse);
    expect(musicSite.isRemovedCategory, isTrue);
    expect(musicSite.installable, isFalse);
    expect(musicSite.matchesMarketCategory('全部插件'), isFalse);
  });

  test('底栏归属：唱KTV 进多媒体组排多聚短剧后', () {
    expect(bottomNavModuleGroupFor('x.music', '音乐盒'), 'media');
    expect(bottomNavModuleGroupFor('org.local.ktv', '唱KTV'), 'media');
    final tabs = bottomNavModuleTabs([
      (id: 'org.local.ktv', title: '唱KTV'),
      (id: 'duojudrama', title: '多聚短剧'),
      (id: 'duojuyuetting', title: '多聚阅听'),
    ]);
    expect(tabs['media']!.map((t) => t.id), [
      'duojudrama',
      'org.local.ktv',
    ]);
    expect(tabs['reading']!.map((t) => t.id), ['duojuyuetting']);
  });

  test('沉浸首页口径在树：宿主调 homeRoute、页不摆顶栏', () {
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('module.entry.homeRoute(instanceId())'));
    final page = File(
      'lib/pages/vpm_module_page.dart',
    ).readAsStringSync();
    expect(page, contains('info?.immersive'));
    expect(page, contains('appBar: immersive ? null'));
    expect(page, contains("'route': info.openRoute"));
  });

  test('外部打开 .vpm 分流到音乐模块链', () {
    expect(
      routeExternalIntakeFile('MusicBox-v0.9.165.vpm'),
      ExternalIntakeRoute.vpmModule,
    );
  });

  test('本地导入支持 .vpm：选择器放行且批量导入真装', () async {
    // 选择器口径：扩展名含 vpm，MIME 补 octet-stream/zip
    // （.vpm 不在安卓 MIME 表，只给扩展名会被丢弃灰掉）。
    expect(kLocalImportExtensions, contains('vpm'));
    expect(kLocalImportMimeTypes, contains('application/octet-stream'));
    expect(kLocalImportMimeTypes, contains('application/zip'));
    // 三个入口都接同一口径：切站弹窗、站源管理、市场「+」。
    final flow = File('lib/widgets/site_import_flow.dart').readAsStringSync();
    final mgmt = File(
      'lib/pages/source_management_page.dart',
    ).readAsStringSync();
    final market = File(
      'lib/widgets/mine/plugin_market_xp.dart',
    ).readAsStringSync();
    expect(flow, contains('kLocalImportExtensions'));
    expect(mgmt, contains("extensions: ['zip', 'vpm']"));
    expect(market, contains('本地导入 .vpm 模块文件'));
    expect(market, contains('VpmModuleStore.instance.installBytes'));
    // 批量导入链真装 fixture .vpm（path_provider 假通道指临时目录）。
    TestWidgetsFlutterBinding.ensureInitialized();
    final support = await Directory.systemTemp.createTemp('vpm_import_');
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
    final batch = await LocalFileImportService.instance.importPickedFiles([
      (name: 'ktv.vpm', bytes: _vpm(), error: null),
    ]);
    expect(batch.successCount, 1, reason: batch.summaryText);
    expect(batch.summaryText, contains('唱KTV'));
    final installed = await VpmModuleStore.instance.installed();
    expect(installed.keys, contains('org.local.ktv'));
  });

  test('唱KTV 曲库走在线 DB 整包下载，误填仓库地址宿主清除', () {
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    // 在线 DB 下载口径与误填清理都在宿主加载前执行。
    expect(host, contains('sanitizeKtvDbConfig(moduleId);'));
    expect(host, contains('feimao_ktv_prefs'));
    expect(host, contains('github.com/ktv668899/maidong-ktv'));
    expect(host, contains('.putString("db_online_url", "")'));
    expect(host, contains('.putString("db_source", "online")'));
    // 真填的 .db 直链不误伤。
    expect(host, contains('!lower.endsWith(".db")'));
  });

  test('模块推 http 明文 MV 链升 https 防播放器 2007', () {
    // 2026-12-23 20:01 诊断：酷狗 MV http 链被明文禁令
    // 挡下，ExoPlayer 回 2007 等不到首帧。
    expect(
      vpmPlayableUrl('http://fsmvpc.tx.kugou.com/a/b.mp4?k=1'),
      'https://fsmvpc.tx.kugou.com/a/b.mp4?k=1',
    );
    expect(vpmPlayableUrl('https://a.b/c.mp4'), 'https://a.b/c.mp4');
    // 本机后端明文放行不动。
    expect(
      vpmPlayableUrl('http://127.0.0.1:2591/x.mp4'),
      'http://127.0.0.1:2591/x.mp4',
    );
    expect(vpmPlayableUrl(''), '');
  });
}
