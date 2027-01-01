import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/services/fxp/fxp_package.dart';
import 'package:fqapp/services/fxp/plugin_market_store.dart';

/// 用仓库真实索引与真实插件包做解析验证：市场能不能列出条目、包能不能
/// 解出站点与 py 载荷。不联网、不起 App，纯解析。
void main() {
  test('分区别名归一：short 进短剧区、未知值归点播不拒装', () {
    expect(normalizeFxpZone('short'), 'drama');
    expect(normalizeFxpZone('shortDrama'), 'drama');
    expect(normalizeFxpZone('短剧'), 'drama');
    expect(normalizeFxpZone('vod'), 'video');
    expect(normalizeFxpZone('影视'), 'video');
    expect(normalizeFxpZone('book'), 'novel');
    expect(normalizeFxpZone('manga'), 'comic');
    expect(normalizeFxpZone('audiobook'), 'audio');
    expect(normalizeFxpZone('music'), 'music');
    expect(normalizeFxpZone('没见过的分区'), 'video');
    final manifest = parseFxpManifest({
      'pluginId': 'apk_languo',
      'version': '1.0.0',
      'stations': [
        {
          'id': 'apk_languo',
          'name': '蓝果短剧',
          'zone': 'short',
          'contentType': 'video',
          'adult': false,
          'sort': 0,
          'kind': 'pyImport',
          'file': 'languo.py',
          'homeUrl': '',
          'ext': '',
        },
      ],
    });
    expect(manifest.stations.single.zone, 'drama');
  });

  test('仓库索引能全部解析成市场条目', () {
    final text = File('test/fixtures/market_index.json').readAsStringSync();
    final decoded = jsonDecode(text) as Map<String, dynamic>;
    final rows = decoded['plugins'] as List;
    final entries = <MarketPluginEntry>[];
    for (final row in rows) {
      if (row is! Map) continue;
      final entry = MarketPluginEntry.fromJson(Map<String, dynamic>.from(row));
      if (entry != null) entries.add(entry);
    }
    expect(entries.length, greaterThan(150));
    expect(entries.where((e) => e.isFxp).isNotEmpty, isTrue);
    expect(entries.where((e) => e.installable).isNotEmpty, isTrue);
    // 分类与版本都要读出来，否则界面卡片是空壳。
    expect(entries.first.name.isNotEmpty, isTrue);
    expect(entries.any((e) => e.category == '影视'), isTrue);
  });

  test('真实 FXPK 包能解出站点行与 py 载荷', () {
    final bytes = File('test/fixtures/sample_plugin.fxp').readAsBytesSync();
    final parsed = parseFxpPackage(bytes);
    expect(parsed.manifest.pluginId.isNotEmpty, isTrue);
    expect(parsed.manifest.stations.isNotEmpty, isTrue);
    final row = parsed.manifest.stations.first;
    expect(row.kind, 'pyImport');
    final payload = parsed.files['$fxpPyDir/${row.file}'];
    expect(payload, isNotNull);
    final source = utf8.decode(payload!, allowMalformed: true);
    expect(source.contains('def '), isTrue, reason: 'py 载荷应是真正的蜘蛛源码');
  });

  test('漏写文件尾校验的包：市场整文件哈希背书放行、本地拒、真篡改拒', () {
    // 2026-12-21 潮流AV/91三级 1.0.1 打包漏写 32B 文件尾，
    // 手机市场点更新/安装报「插件包校验失败」。
    final full = File('test/fixtures/sample_plugin.fxp').readAsBytesSync();
    final missingTrailer = full.sublist(0, full.length - 32);
    // 本地导入无索引哈希背书：照旧拒。
    expect(
      () => parseFxpPackage(missingTrailer),
      throwsA(isA<FormatException>()),
    );
    // 市场路整文件 sha256 已验：逐载荷哈希全验后放行。
    final parsed = parseFxpPackage(
      missingTrailer,
      wholeFileShaVerified: true,
    );
    expect(parsed.manifest.stations.isNotEmpty, isTrue);
    expect(
      parsed.files['$fxpPyDir/${parsed.manifest.stations.first.file}'],
      isNotNull,
    );
    // 尾在但内容被改：背书也不放行。
    final tampered = List<int>.from(full);
    tampered[tampered.length - 40] ^= 0xFF;
    expect(
      () => parseFxpPackage(tampered, wholeFileShaVerified: true),
      throwsA(isA<FormatException>()),
    );
  });

  test('市场索引多源兜底齐全', () {
    expect(kPluginMarketIndexMirrors.length, greaterThanOrEqualTo(2));
    expect(kPluginMarketProxies.length, greaterThanOrEqualTo(3));
  });

  test('索引拉取新鲜源优先，jsDelivr 旧缓存只作最后兜底', () {
    final candidates = kPluginMarketIndexCandidates;
    expect(candidates.first, kPluginMarketIndexUrl);
    // 加速前缀排在 jsDelivr 前：jsDelivr @main 长缓存会回旧
    // 索引，在线导入版本号倒退就是它抢先（2026-12-15 定根）。
    final jsdelivrAt = candidates.indexWhere((u) => u.contains('jsdelivr'));
    expect(jsdelivrAt, candidates.length - 1);
    expect(
      candidates
          .sublist(1, jsdelivrAt)
          .every((u) => u.endsWith(kPluginMarketIndexUrl)),
      isTrue,
    );
  });

  test('Hope 插件条目可装、不误判 idj、按内容分类归区', () {
    MarketPluginEntry entry(String category) => MarketPluginEntry.fromJson({
      'pluginId': 'com.fanren.plugin.hope.jable',
      'name': '🔞Jable（Hope）',
      'version': '1.2.12',
      'url': 'packages/hope/jable.zip',
      'format': 'hope',
      'sha256': '',
      'size': 13023,
      'stations': 1,
      'category': category,
      'updatedAt': '2026-12-15',
    })!;
    final film = entry('影视');
    expect(film.isHope, isTrue);
    expect(film.isIdj, isFalse);
    expect(film.isFxp, isFalse);
    expect(film.installable, isTrue);
    expect(film.hopeId, 'jable');
    expect(film.zone, '影视');
    expect(entry('小说').zone, '小说');
    expect(entry('直播').zone, '直播');
    // 新插件分类（2026-12-15 用户令）：Hope 专区与内容分类
    // 双归属，专区只收 Hope、内容分类里照常出现。
    expect(film.matchesMarketCategory(kMarketHopeCategory), isTrue);
    expect(film.matchesMarketCategory('影视'), isTrue);
    expect(film.matchesMarketCategory('全部插件'), isTrue);
    expect(film.matchesMarketCategory('小说'), isFalse);
    expect(entry('小说').matchesMarketCategory(kMarketHopeCategory), isTrue);
    final py = MarketPluginEntry.fromJson({
      'pluginId': 'com.fanren.plugin.py.demo',
      'name': '演示站',
      'version': '1.0.0',
      'url': 'packages/demo.exe',
      'format': 'fxp1',
      'sha256': '',
      'size': 1,
      'stations': 1,
      'category': '影视',
      'updatedAt': '2026-12-15',
    })!;
    expect(py.matchesMarketCategory(kMarketHopeCategory), isFalse);
    expect(py.matchesMarketCategory('影视'), isTrue);
  });

  test('镜像回旧索引判旧不倒退，空日期不误判', () {
    expect(marketIndexIsStale('2026-12-14', '2026-12-15'), isTrue);
    expect(marketIndexIsStale('2026-12-15', '2026-12-15'), isFalse);
    expect(marketIndexIsStale('2026-12-15', '2026-12-14'), isFalse);
    expect(marketIndexIsStale('', '2026-12-15'), isFalse);
    expect(marketIndexIsStale('2026-12-14', ''), isFalse);
  });

  group('插件更新全部自动安装（2026-12-16 用户令）', () {
    MarketPluginEntry entry(String id, String version) =>
        MarketPluginEntry.fromJson({
          'pluginId': 'com.fanren.plugin.hope.$id',
          'name': id,
          'version': version,
          'url': 'packages/hope/$id.zip',
          'format': 'hope',
          'sha256': '',
          'size': 1,
          'stations': 1,
          'category': '影视',
          'updatedAt': '2026-12-16',
        })!;

    test('只收已装且有更新的：没装/同版/旧版不自动装', () {
      final entries = [
        entry('upd', '2.0.0'),
        entry('fresh', '2.0.0'),
        entry('same', '1.0.0'),
        entry('older', '0.9.0'),
      ];
      final targets = marketAutoUpdateTargets(entries, {
        'com.fanren.plugin.hope.upd': '1.0.0',
        'com.fanren.plugin.hope.same': '1.0.0',
        'com.fanren.plugin.hope.older': '1.0.0',
      });
      expect(targets.map((e) => e.name), ['upd']);
    });

    test('全部串行自动装完，失败退避期内不重复下载', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({
        'fxp_market_installed_v1': jsonEncode({
          'com.fanren.plugin.hope.good': '1.0.0',
          'com.fanren.plugin.hope.bad': '1.0.0',
          'com.fanren.plugin.hope.same': '2.0.0',
        }),
      });
      final attempted = <String>[];
      PluginMarketStore.autoUpdateInstallForTest = (entry) async {
        attempted.add(entry.name);
        if (entry.name == 'bad') {
          return const MarketInstallOutcome(ok: false, message: '下载失败');
        }
        // 真 install 会把已装账升到市场版，假动作同口径。
        final prefs = await SharedPreferences.getInstance();
        final installed =
            jsonDecode(prefs.getString('fxp_market_installed_v1')!)
                as Map<String, dynamic>;
        installed[entry.pluginId] = entry.version;
        await prefs.setString('fxp_market_installed_v1', jsonEncode(installed));
        return const MarketInstallOutcome(ok: true, message: '已更新');
      };
      addTearDown(() => PluginMarketStore.autoUpdateInstallForTest = null);
      final entries = [
        entry('good', '2.0.0'),
        entry('bad', '2.0.0'),
        entry('same', '2.0.0'),
        entry('fresh', '2.0.0'),
      ];
      final store = PluginMarketStore.instance;
      final first = await store.autoInstallUpdates(entries: entries);
      expect(first.updatedNames, ['good']);
      expect(first.failedNames, ['bad']);
      expect(attempted, ['bad', 'good']); // 按名称稳定序串行全装
      // 紧接着再触发：good 已是新版、bad 在退避期，不重复下载。
      final second = await store.autoInstallUpdates(entries: entries);
      expect(second.updated, 0);
      expect(second.failed, 0);
      expect(second.skipped, 1);
      expect(attempted, ['bad', 'good']);
    });
  });
}
