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
  void put32(int off, int v) {
    for (var i = 0; i < 4; i++) {
      bytes[off + i] = (v >> (8 * i)) & 0xff;
    }
  }

  put32(32, bytes.length);
  put32(36, 112);
  put32(40, 0x12345678);
  // 真定义入口类 Lorg/local/ktv/KtvModule;：string_ids/
  // type_ids/class_defs 各一条，parse 验入口在 dex 内。
  put32(56, 1);
  put32(60, 112);
  put32(64, 1);
  put32(68, 116);
  put32(96, 1);
  put32(100, 120);
  put32(112, 152);
  put32(116, 0);
  put32(120, 0);
  const descriptor = 'Lorg/local/ktv/KtvModule;';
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
  int versionCode = 235,
  bool lifecycle = false,
  List<String>? categories,
  String? navigation,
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
    'versionCode': versionCode,
    'kind': kind,
    'sdk': sdk,
    'minSdk': 26,
    'abi': 'any',
    'entry': 'org.local.ktv.KtvModule',
    'desktopRoute': 'home',
    'icon': 'assets/module-icon.png',
    if (lifecycle) 'lifecycle': true,
    if (categories != null) 'categories': categories,
    if (navigation != null) 'navigation': navigation,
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
    ..addFile(ArchiveFile('lib/arm64-v8a/libmusick.so', so.length, so))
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
    final store = VpmModuleStore(rootOverride: root, closeModule: (_) async {});
    final info = await store.installBytes(bytes);
    final dir = Directory('${root.path}/${info.id}');
    expect(
      await File('${dir.path}/lib/arm64-v8a/libmusick.so').exists(),
      isTrue,
    );
    expect(await File('${dir.path}/package.vpm').exists(), isTrue);
    final mode = (await File(
      '${dir.path}/lib/arm64-v8a/libmusick.so',
    ).stat()).mode;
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
    // closePage 收起口径随迷你播放器移到全局宿主（退出不停播）。
    final page = File(
      'lib/widgets/music_mini_player_host.dart',
    ).readAsStringSync();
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
    expect(() => parseVpmPackage(_vpm(sdk: 13)), throwsFormatException);
    expect(() => parseVpmPackage(_vpm(traversal: true)), throwsFormatException);
    expect(
      () => parseVpmPackage(_vpm(kind: 'frobnicate')),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('frobnicate'),
        ),
      ),
    );
    // 形态对但包坏：looksLike 仍认，导入链报中文原因不落文本判型。
    expect(looksLikeVpm(_vpm(sdk: 13)), isTrue);
  });

  test('sdk12 lifecycle/immersive/categories 解析放行并往返', () {
    final pkg = parseVpmPackage(
      _vpm(
        sdk: 12,
        kind: 'engine,ui',
        lifecycle: true,
        categories: ['source'],
        navigation: 'immersive',
      ),
    );
    expect(pkg!.info.sdk, 12);
    expect(pkg.info.lifecycle, isTrue);
    expect(pkg.info.categories, ['source']);
    expect(pkg.info.navigation, 'immersive');
    final roundTrip = VpmModuleInfo.fromJson(pkg.info.toJson())!;
    expect(roundTrip.lifecycle, isTrue);
    expect(roundTrip.categories, ['source']);
    expect(kVpmHostSdk, 12);
  });

  test('海阔引擎形态 kind=engine 无 ui 放行按引擎模块装载', () async {
    // 用户 2026-12-30 上传海阔引擎-v1.4.59-any.vpm：
    // kind=engine、sdk10、categories[source,engine]，
    // 此前被「音乐模块清单 kind 不含 ui」拒装。
    final bytes = _vpm(
      sdk: 10,
      kind: 'engine',
      categories: ['source', 'engine'],
    );
    expect(looksLikeVpm(bytes), isTrue);
    final pkg = parseVpmPackage(bytes)!;
    expect(pkg.info.hasUi, isFalse);
    expect(pkg.info.isEngine, isTrue);
    expect(pkg.info.isEngineOnly, isTrue);
    expect(pkg.info.autoLoad, isTrue);
    expect(pkg.info.categories, ['source', 'engine']);
    // service 类同样放行，ui 类照旧。
    expect(parseVpmPackage(_vpm(kind: 'service'))!.info.isEngineOnly, isTrue);
    expect(parseVpmPackage(_vpm(kind: 'ui'))!.info.hasUi, isTrue);
    // 落盘装载与 ui 模块同路，installed 表里在。
    final root = await Directory.systemTemp.createTemp('vpm_engine_test');
    addTearDown(() => root.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: root);
    final info = await store.installBytes(bytes);
    expect(info.isEngineOnly, isTrue);
    expect((await store.installed()).keys, contains(info.id));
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
    // 2026-12-24 17:57 市场只留站点与 MusicK：唱KTV
    // 市场条目已删不可装（已装/内置打开不受影响）。
    expect(entry.installable, isFalse);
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
    expect(tabs['media']!.map((t) => t.id), ['duojudrama', 'org.local.ktv']);
    expect(tabs['reading']!.map((t) => t.id), ['duojuyuetting']);
  });

  test('沉浸首页口径在树：宿主调 homeRoute、音乐模块不摆顶栏', () {
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('module.entry.homeRoute(instanceId())'));
    // 保活视图本体在全局宿主。用户 2026-12-23 20:57 令
    // 顶部标题/返回钮/空白全删、内容上移、返回走手机
    // 触屏：音乐模块一律不摆壳顶栏，不再按 immersive
    // 分档（旧装信息没带 navigation 也照样无顶栏）。
    final page = File(
      'lib/widgets/music_mini_player_host.dart',
    ).readAsStringSync();
    expect(page, isNot(contains('appBar:')));
    expect(page, isNot(contains('AppBar(')));
    expect(page, contains("'route': info.openRoute"));
    // 返回承接在占位路由：系统返回先问模块、没消费收起。
    final route = File('lib/pages/vpm_module_page.dart').readAsStringSync();
    expect(route, contains('PopScope'));
    expect(route, contains('_handleBack'));
  });

  test('外部打开 .vpm 分流到音乐模块链', () {
    expect(
      routeExternalIntakeFile('MusicBox-v0.9.165.vpm'),
      ExternalIntakeRoute.vpmModule,
    );
  });

  test('vpm 外部分享打开：分享入口认 zip 类 MIME、装完自动打开', () async {
    // 分享/点开入口在 Manifest：.vpm 常被电报/文件管理器标
    // application/zip，只认 octet-stream 时分享列表里没有
    // 本 App；多文件分享走 SEND_MULTIPLE。
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    expect(manifest, contains('android.intent.action.SEND"'));
    expect(manifest, contains('android.intent.action.SEND_MULTIPLE'));
    expect(manifest, contains('application/zip'));
    expect(manifest, contains('application/x-zip-compressed'));
    // 原生接收多文件逐个入队，呈现层装完切核心模块区打开。
    final plugin = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/'
      'ExternalIntakePlugin.kt',
    ).readAsStringSync();
    expect(plugin, contains('ACTION_SEND_MULTIPLE'));
    expect(plugin, contains('pendingFiles'));
    final presenter = File(
      'lib/widgets/external_intake_presenter.dart',
    ).readAsStringSync();
    expect(presenter, contains('shouldAutoOpenVpmModule'));
    expect(presenter, contains('requestInlineTab'));

    // 外部送进来的 .vpm 真装且回传自动打开目标。
    TestWidgetsFlutterBinding.ensureInitialized();
    final support = await Directory.systemTemp.createTemp('vpm_share_');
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
    final shared = File('${support.path}/ktv.vpm');
    await shared.writeAsBytes(_vpm());
    final result = await ExternalFileIntakeService.instance.importFile(
      name: 'ktv.vpm',
      path: shared.path,
    );
    expect(result.ok, isTrue, reason: result.message);
    expect(result.shouldAutoOpenVpmModule, isTrue);
    expect(result.openVpmModuleId, 'org.local.ktv');
    expect(result.openVpmModuleName, '唱KTV');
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
    expect(mgmt, contains("extensions: ['zip', 'vpm', 'bin']"));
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

  test('音乐数据库内置自动加载：启动/装好后台预载曲库', () async {
    // 用户 2026-12-23 20:15 令「音乐数据库内置到自动
    // 加载」：不塞 110MB 进补丁，壳在启动扫到已装唱KTV
    // 与模块刚装好时，后台调模块自己的 ensureDb 预载。
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('case "ktvDbPreload"'));
    expect(host, contains('preloadKtvMusicDb(moduleId, dexPath, entry'));
    expect(host, contains('org.local.ktv.FeimaoDb'));
    expect(host, contains('getMethod("ensureDb", cbClass)'));
    // 只认唱KTV，别模块不触发曲库下载。
    expect(host, contains('!"org.local.ktv".equals(moduleId)'));
    final dart = File('lib/services/vpm_module.dart').readAsStringSync();
    expect(dart, contains("invokeMethod<bool>('ktvDbPreload'"));
    expect(dart, contains('if (info.id == kKtvModuleId)'));
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('vpmInstalled.containsKey(kKtvModuleId)'));
    expect(main, contains('preloadKtvMusicDb()'));
    // 测试注入根目录的 store 不真发通道、不抛。
    final dir = await Directory.systemTemp.createTemp('vpm_preload');
    addTearDown(() => dir.delete(recursive: true));
    await VpmModuleStore(rootOverride: dir).preloadKtvMusicDb();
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

  test('唱KTV+pan jar 合并内置：启动自动装模块、pan 站登记', () async {
    // 用户 2026-12-23 20:43 令模块+jar 合并内置、20:44
    // 在线数据库也要：内置资产在仓、启动自动装、已装
    // 不低于内置版不重装不降级、资产缺失静默。
    expect(File('assets/modules/ktv.vpm').existsSync(), isTrue);
    expect(File('assets/jars/pan.jar').existsSync(), isTrue);
    final real = parseVpmPackage(
      File('assets/modules/ktv.vpm').readAsBytesSync(),
    )!;
    expect(real.info.id, kKtvModuleId);
    // v3.6：dex 明文 mysoto 域名改指本机代理（22:06 无歌曲数据修复）
    expect(real.info.version, '3.6');
    expect(real.info.versionCode, kBuiltinKtvVersionCode);
    final dir = await Directory.systemTemp.createTemp('vpm_builtin_ktv');
    addTearDown(() => dir.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: dir);
    var loads = 0;
    Future<ByteData> loader(String path) async {
      loads++;
      expect(path, kBuiltinKtvAsset);
      final bytes = _vpm(versionCode: kBuiltinKtvVersionCode);
      return ByteData.sublistView(Uint8List.fromList(bytes));
    }

    final info = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(info?.id, kKtvModuleId);
    expect(loads, 1);
    // 已装同版：不再读资产重装。
    final again = await store.ensureBuiltinKtvModule(
      assetLoader: (_) async => throw StateError('不应再读资产'),
    );
    expect(again?.versionCode, kBuiltinKtvVersionCode);
    // 资产未到（旧补丁没带 assets）：静默 null 不抛。
    final dir2 = await Directory.systemTemp.createTemp('vpm_builtin_none');
    addTearDown(() => dir2.delete(recursive: true));
    final none = await VpmModuleStore(rootOverride: dir2)
        .ensureBuiltinKtvModule(
          assetLoader: (_) async => throw StateError('no asset'),
        );
    expect(none, isNull);
    // pan jar 站登记口径与启动接线在树。
    final registry = File(
      'lib/services/source_registry.dart',
    ).readAsStringSync();
    expect(registry, contains('_ensureBuiltinPanKtvJarSite'));
    expect(registry, contains("'contentType': 'video'"));
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('ensureBuiltinKtvModule()'));
    expect(main, contains('assetPath: panJarAsset'));
  });
  test('唱KTV 旧版资产缺失兜底下载升级（09:16 曲库下载失败截图）', () async {
    // 截图界面 vpm2.7（versionCode 19）曲库明文直连被
    // 挡报接口无响应：内置资产没到手机时 ensure 此前
    // 静默失败、旧版一直留着。现行口径资产读不到走
    // 兜底下载同一份内置包（sha256 钉死），升到 v3.6
    // 后 dex 改指本机代理，曲库才下得下来。
    expect(
      sha256
          .convert(File('assets/modules/ktv.vpm').readAsBytesSync())
          .toString(),
      kBuiltinKtvPackageSha256,
    );
    expect(kBuiltinKtvPackageUrls, isNotEmpty);
    final dir = await Directory.systemTemp.createTemp('vpm_ktv_old');
    addTearDown(() => dir.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: dir);
    await store.installBytes(_vpm(versionCode: 19));
    expect((await store.infoOf(kKtvModuleId))?.versionCode, 19);
    var fetches = 0;
    final info = await store.ensureBuiltinKtvModule(
      assetLoader: (_) async => throw StateError('no asset'),
      packageFetcher: () async {
        fetches++;
        return _vpm(versionCode: kBuiltinKtvVersionCode);
      },
    );
    expect(fetches, 1);
    expect(info?.versionCode, kBuiltinKtvVersionCode);
    expect(
      (await store.infoOf(kKtvModuleId))?.versionCode,
      kBuiltinKtvVersionCode,
    );
    // 兜底包不对（旧版）不装、旧版原样保留不假报升级。
    final dir2 = await Directory.systemTemp.createTemp('vpm_ktv_old2');
    addTearDown(() => dir2.delete(recursive: true));
    final store2 = VpmModuleStore(rootOverride: dir2);
    await store2.installBytes(_vpm(versionCode: 19));
    final kept = await store2.ensureBuiltinKtvModule(
      assetLoader: (_) async => throw StateError('no asset'),
      packageFetcher: () async => _vpm(versionCode: 19),
    );
    expect(kept?.versionCode, 19);
  });
  test('唱KTV dex 损坏自动重装自愈（01:23 入口类找不到截图）', () async {
    // DexPathList 为空=已装 classes.dex 损坏/半装；此前
    // 只看文件存在+版本号，坏 dex 永远打不开。现行口径：
    // installed 头校验排除截断 dex，ensureBuiltin 全校验
    // （签名+adler）不过就从内置资产重装。
    expect(isValidModuleDexBytes(_dex()), isTrue);
    final truncated = _dex().sublist(0, 200);
    expect(isValidModuleDexBytes(truncated), isFalse);
    final flipped = [..._dex()];
    flipped[200] ^= 0xff;
    expect(isValidModuleDexBytes(flipped), isFalse);

    final dir = await Directory.systemTemp.createTemp('vpm_ktv_heal');
    addTearDown(() => dir.delete(recursive: true));
    final store = VpmModuleStore(rootOverride: dir);
    var loads = 0;
    Future<ByteData> loader(String path) async {
      loads++;
      return ByteData.sublistView(
        Uint8List.fromList(_vpm(versionCode: kBuiltinKtvVersionCode)),
      );
    }

    final info = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(info?.id, kKtvModuleId);
    expect(loads, 1);
    final dexFile = File(await store.dexPathOf(kKtvModuleId));
    // 内容损坏但头完好：installed 仍列出，ensure 全校验重装。
    final corrupted = await dexFile.readAsBytes();
    corrupted[200] ^= 0xff;
    await Process.run('chmod', ['644', dexFile.path]);
    await dexFile.writeAsBytes(corrupted, flush: true);
    expect((await store.installed()).keys, contains(kKtvModuleId));
    final healed = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(healed?.id, kKtvModuleId);
    expect(loads, 2);
    expect(isValidModuleDexBytes(await dexFile.readAsBytes()), isTrue);
    // 截断 dex：installed 不再当已装，ensure 重装。
    await Process.run('chmod', ['644', dexFile.path]);
    await dexFile.writeAsBytes(truncated, flush: true);
    expect((await store.installed()).keys, isNot(contains(kKtvModuleId)));
    final healed2 = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(healed2?.id, kKtvModuleId);
    expect(loads, 3);
    expect(isValidModuleDexBytes(await dexFile.readAsBytes()), isTrue);
    // 装机哈希标记已写、dex-opt 旧缓存已清。
    final marker = File('${dir.path}/$kKtvModuleId/dex.sha256');
    expect(await marker.exists(), isTrue);
    final optDir = Directory('${dir.path}/$kKtvModuleId/data/dex-opt');
    await optDir.create(recursive: true);
    await File('${optDir.path}/stale.oat').writeAsString('stale');
    // 无标记旧装同版：与内置比对一致补标记清缓存不重装。
    await marker.delete();
    final loadsBefore = loads;
    final again = await store.ensureBuiltinKtvModule(assetLoader: loader);
    expect(again?.id, kKtvModuleId);
    expect(loads, loadsBefore + 1);
    expect(await marker.exists(), isTrue);
    expect(await optDir.exists(), isFalse);
    // 原生宿主清 dex-opt 重试与保活视图换代在树。
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('清 dex-opt 重试'));
    // 07:18 同错还在：宿主内存加载兜底+dex 版本 bump
    // 强制下包带 dex+整包子优先防遮蔽，口径在树。
    expect(host, contains('InMemoryDexClassLoader'));
    expect(host, contains('moduleDexByteCandidates'));
    final entry = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/Entry.java',
    ).readAsStringSync();
    expect(entry, contains('DEX_VERSION = 9'));
    final hotPatch = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/HotPatch.kt',
    ).readAsStringSync();
    expect(hotPatch, contains('PatchDexClassLoader'));
    final mainActivity = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/MainActivity.kt',
    ).readAsStringSync();
    expect(mainActivity, contains('if (!dexVpmHost)'));
    final kept = File(
      'lib/widgets/music_mini_player_host.dart',
    ).readAsStringSync();
    expect(kept, contains('_onInstalledRevision'));
    expect(kept, contains('_viewGeneration'));
  });
}
