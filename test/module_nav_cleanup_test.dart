import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/services/ds_binary_plugin.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';
import 'package:fqapp/services/vpm_module.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';
import 'package:fqapp/widgets/module_builtin_icons.dart';

// 导航栏清理（用户 2026-12-23 19:29 报：聚多星没有删除、
// 两个音乐模块没有删除、模块图标没有美化）：聚多星墓碑已有
// ds_binary_plugin_test 覆盖；本文件钉 MusicBox 已装扫除+
// 拒装+市场缓存不列、MusicK 同日 21:19 令恢复上架保留、
// 多聚包 icons/ 图标兜底解析、已装存量内嵌真图标上底栏。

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

List<int> _zip(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encode(archive);
}

List<int> _elfArm64() {
  final bytes = List<int>.filled(64, 0);
  bytes[0] = 0x7F;
  bytes[1] = 0x45;
  bytes[2] = 0x4C;
  bytes[3] = 0x46;
  bytes[18] = 183;
  return bytes;
}

void main() {
  test('MusicBox 已删除、MusicK 恢复上架：判定与市场列装', () {
    expect(
      isRemovedMusicModule('com.blanktimeline.musicbox', 'MusicBox'),
      isTrue,
    );
    expect(isRemovedMusicModule('org.jmwpower.musick', 'MusicK'), isFalse);
    expect(isRemovedMusicModule('org.local.ktv', '唱KTV'), isFalse);
    for (final (id, name, url) in [
      (
        'com.blanktimeline.musicbox',
        'MusicBox',
        'packages/MusicBox-v0.9.165.vpm',
      ),
    ]) {
      final entry = MarketPluginEntry(
        pluginId: id,
        name: name,
        version: '1.0.0',
        url: url,
        format: 'vpm',
        sha256: '',
        size: 1,
        stations: 0,
        category: '音乐',
        updatedAt: '2026-12-23',
      );
      expect(entry.isRemovedMusicModule, isTrue);
      expect(entry.installable, isFalse);
      expect(entry.matchesMarketCategory('全部插件'), isFalse);
      expect(entry.matchesMarketCategory('音乐'), isFalse);
    }
    const musick = MarketPluginEntry(
      pluginId: 'com.fanren.plugin.vpm.musick',
      name: 'MusicK',
      version: '0.3.46',
      url: 'packages/musick-v0.3.46.vpm',
      format: 'vpm',
      sha256: '',
      size: 1,
      stations: 0,
      category: '音乐',
      updatedAt: '2026-12-23',
    );
    expect(musick.isRemovedMusicModule, isFalse);
    expect(musick.installable, isTrue);
    expect(musick.matchesMarketCategory('全部插件'), isTrue);
    expect(musick.matchesMarketCategory('音乐'), isTrue);
    const ktv = MarketPluginEntry(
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
    expect(ktv.isRemovedMusicModule, isFalse);
    // 市场清理（2026-12-24 17:57）：唱KTV 市场条目删除，只留 MusicK。
    expect(ktv.isMarketPurged, isTrue);
    expect(ktv.installable, isFalse);
    expect(ktv.matchesMarketCategory('音乐'), isFalse);
  });

  test('MusicBox 已装存量扫除拒装、MusicK 存量保留', () async {
    final root = await Directory.systemTemp.createTemp('vpm_removed_test');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final closed = <String>[];
    final store = VpmModuleStore(
      rootOverride: root,
      closeModule: (id) async => closed.add(id),
    );
    // 存量已装落盘（module-info.json + classes.dex）。
    for (final (id, name) in [
      ('com.blanktimeline.musicbox', 'MusicBox'),
      ('org.jmwpower.musick', 'MusicK'),
      ('org.local.ktv', '唱KTV'),
    ]) {
      final dir = Directory('${root.path}/$id');
      await dir.create(recursive: true);
      await File('${dir.path}/module-info.json').writeAsString(
        jsonEncode({
          'id': id,
          'name': name,
          'version': '1.0.0',
          'versionCode': 1,
          'sdk': 8,
          'entry': '$id.Entry',
          'desktopRoute': 'home',
        }),
      );
      // MusicBox 故意不写 dex：删除扫除按落盘目录名先行，
      // 残留目录也不能留在手机里。MusicK 恢复上架，清单与
      // dex 齐全的存量照常保留。
      if (id != 'com.blanktimeline.musicbox') {
        await File('${dir.path}/classes.dex').writeAsBytes(_validDex());
      }
    }
    final installed = await store.installed();
    expect(
      installed.keys,
      containsAll(['org.local.ktv', 'org.jmwpower.musick']),
    );
    expect(installed.keys, isNot(contains('com.blanktimeline.musicbox')));
    expect(closed, contains('com.blanktimeline.musicbox'));
    expect(closed, isNot(contains('org.jmwpower.musick')));
    expect(
      await Directory('${root.path}/com.blanktimeline.musicbox').exists(),
      isFalse,
    );
    expect(
      await Directory('${root.path}/org.jmwpower.musick').exists(),
      isTrue,
    );
    // 再装拒：真包在时用真包验拒装原因。
    final real = File(
      '${Platform.environment['HOME']}/workspace/user/files/'
      'MusicBox-v0.9.165_181_l7mf.vpm',
    );
    if (real.existsSync()) {
      await expectLater(
        store.installBytes(real.readAsBytesSync()),
        throwsA(isA<FormatException>()),
      );
    }
  });

  test('多聚包清单无 icon 字段时兜底认 icons/*.png', () {
    final icon = [0x89, 0x50, 0x4E, 0x47, 1, 2, 3];
    final bytes = _zip({
      'plugin.json': utf8.encode(
        jsonEncode({
          'runtime': 'binary',
          'name': '多聚短剧',
          'title': '多聚短剧',
          'version': '0.1.1',
          'binaries': {'android': 'duojudrama-安卓'},
          'healthCheck': {'port': 2593},
        }),
      ),
      'duojudrama-安卓': _elfArm64(),
      'icons/duojudrama.png': icon,
    });
    final pkg = parseDsBinaryZip(bytes)!;
    expect(pkg.icon, icon);
  });

  testWidgets('已装多聚模块底栏用内嵌真图标', (tester) async {
    expect(
      kBuiltinModuleIcons.keys,
      containsAll(['duojudrama', 'duojuyuetting']),
    );
    // PNG 魔数，防内嵌字节写坏。
    for (final bytes in kBuiltinModuleIcons.values) {
      expect(bytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
    }
    tester.view.physicalSize = const Size(420, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: GroupedBottomNavBar(
            selectedId: 'home',
            selectedColor: Colors.red,
            unselectedColor: Colors.grey,
            indicatorColor: Colors.red.withValues(alpha: 0.12),
            onSelect: (_) {},
            moduleTabs: bottomNavModuleTabs([
              (id: 'duojudrama', title: '多聚短剧'),
              (id: 'org.local.ktv', title: '唱KTV'),
            ]),
            onSelectModule: (_) {},
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('grouped_nav_group_media')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('grouped_nav_module_icon_duojudrama')),
      findsOneWidget,
    );
    // 2026-12-30 用户令：模块图标与原生导航图标同尺寸。
    // 原生 ColorfulNavIcon size=26、底形视觉占比 40/48；
    // 模块图容器同为 26x26 占位，内图按 26*40/48 内缩，
    // 视觉大小与原生一致不大不小。
    final iconBox = tester.getSize(
      find.byKey(const Key('grouped_nav_module_icon_duojudrama')),
    );
    expect(iconBox, const Size(26, 26));
    final innerImage = tester.widget<Image>(
      find.descendant(
        of: find.byKey(const Key('grouped_nav_module_icon_duojudrama')),
        matching: find.byType(Image),
      ),
    );
    expect(innerImage.width, closeTo(26 * 40 / 48, 0.01));
    expect(innerImage.height, closeTo(26 * 40 / 48, 0.01));
    // 底栏不再有聚多星/旧音乐模块钮。
    expect(find.byKey(const Key('grouped_nav_module_juduoxing')), findsNothing);
    expect(
      find.byKey(const Key('grouped_nav_module_com.blanktimeline.musicbox')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('grouped_nav_module_org.jmwpower.musick')),
      findsNothing,
    );
  });
}
