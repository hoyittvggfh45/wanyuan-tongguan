import 'shell_only.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/tg_group_auth.dart';
import 'app_log.dart';
import 'site_id_utils.dart';
import '../security/hardening.dart';

/// 内置站点模块层（2026-12-07 用户令，2026-12-08 改「真删」）：
///
/// ```text
/// 「影视/短剧的内置站点从核心摘出来，通过桥嫁接播放；卸载要真从里面删掉，
///  也能从外部安装、更新、替换。」
/// ```
///
/// 分四层：
/// - **清单层**：`assets/builtin_sites/modules.json` 是随包快照——第一次
///   启动时整份复制到应用目录下的 `site_modules/bundled.json`，之后**只读**，
///   用来「恢复内置站」「导出模板」。
/// - **存储层**：一个站模块 = 应用目录 `site_modules/sites/<id>.json`
///   一个文件。装 = 写文件，卸载 = **删文件**（真删，重启不复活）；
///   用户把模块 json 丢进这个目录，下次启动也算装上（外部安装的口子）。
/// - **桥层**（`drama_site_content.dart` 的 `builtinSiteBridgeClient`）：
///   按模块声明的 `bridge` 造内容客户端——`core` / `maccms` / `coreOnly` /
///   `coreFallback`。新增一个苹果 CMS 站只要写一份 json。
/// - **装卸层（本文件）**：`installFromText()` 接外部文件（单站对象、
///   `{sites:[…]}` 包、数组都能吃），同 id 已存在即**替换更新**。
///
/// 失败姿态：随包快照读不到时 `_bundled` 为空，恢复/导出功能不可用但已装
/// 的模块照常跑；单个模块文件坏了只跳过那一个并留日志，不掀整张表。

/// 一条内置站点模块。
class BuiltinSiteModule {
  const BuiltinSiteModule({
    required this.id,
    required this.name,
    required this.zone,
    required this.categories,
    this.bridge = 'core',
    this.params = const {},
    this.version = '',
    this.description = '',
  });

  final String id;
  final String name;

  /// `short` = 短剧区；`drama` = 影视区（含午夜）。
  final String zone;

  final List<BuiltinSiteCategory> categories;

  /// 内容客户端桥名，见 [BuiltinSiteModules.bridgeNames]。
  final String bridge;

  /// 桥参数（`maccms` 用 `base`；`coreOnly`/`coreFallback` 用 `siteId`、
  /// `fallback`）。
  final Map<String, String> params;

  final String version;
  final String description;

  bool get isShortZone => zone == 'short';

  /// 影视区固定内置（2026-12-13 用户令）：不搞模块区域安装/卸载，
  /// 入口常驻不可摘，卸载/批量删除一律跳过影视区模块。
  bool get isFilmZone => zone != 'short';

  /// 落盘 / 导出用的 JSON（与随包清单同形，装回去能原样认）。
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'zone': zone,
    if (version.isNotEmpty) 'version': version,
    if (description.isNotEmpty) 'description': description,
    if (bridge != 'core') 'bridge': bridge,
    if (params.isNotEmpty) 'params': params,
    'categories': [
      for (final category in categories)
        {
          'id': category.id,
          'name': category.name,
          if (category.path.isNotEmpty) 'path': category.path,
        },
    ],
  };

  BuiltinSiteModule copyWith({String? version, String? description}) =>
      BuiltinSiteModule(
        id: id,
        name: name,
        zone: zone,
        categories: categories,
        bridge: bridge,
        params: params,
        version: version ?? this.version,
        description: description ?? this.description,
      );
}

class BuiltinSiteCategory {
  const BuiltinSiteCategory(this.id, this.name, {this.path = ''});

  final String id;
  final String name;
  final String path;
}

/// 一次外部安装 / 更新的结果（界面按它报账，不吹成功）。
class BuiltinSiteImportResult {
  const BuiltinSiteImportResult({
    required this.installed,
    required this.replaced,
    required this.failed,
    this.messages = const [],
  });

  /// 新装上的站数。
  final int installed;

  /// 覆盖更新的站数（同 id 已存在）。
  final int replaced;

  /// 没吃下的条目数。
  final int failed;

  /// 每条失败 / 提示一行（截断给界面看）。
  final List<String> messages;

  int get total => installed + replaced;

  String get summary {
    final parts = <String>[];
    if (installed > 0) parts.add('新装 $installed 个');
    if (replaced > 0) parts.add('更新 $replaced 个');
    if (failed > 0) parts.add('失败 $failed 条');
    if (parts.isEmpty) parts.add('没有可用的站点模块');
    return parts.join('，');
  }
}

/// 内置站点模块注册处。
class BuiltinSiteModules {
  BuiltinSiteModules._();

  static const assetPath = 'assets/builtin_sites/modules.json';

  /// 已卸载内置模块的墓碑键（JSON id 列表）：卸载写入、装回移除，
  /// 持续维护。启动播种/内存降级/残留文件清理都认它——只删模块
  /// 文件不够，平行登记行与升级播种会把站带回来（2026-12-08
  /// 用户报「卸载的站点下次启动又回来了」定根）。
  static const uninstalledKey = 'builtin_site_modules_uninstalled';

  /// 壳核心短剧常驻站（与 BuiltinCoreMode.keepSiteIds 同一份名单）：
  /// 番茄短剧/红果/红果镜像是壳自带核心入口，不可卸载、不可被
  /// 源检测判死删除、墓碑残留启动自愈重铺（2026-12-19 用户报
  /// 「我的壳核心短剧去哪里了」：短剧区模块可卸载口径把番茄摘掉
  /// 后站表里再也找不回来）。其余短剧模块照常可装卸。
  static const residentCoreSiteIds = <String>{
    'original',
    'hongguo',
    'hgtvmirror',
    // 三站合一短剧 dr3 内置源（源码内嵌本体、登记行播种，
    // 不是模块文件站）：同常驻口径不可卸载、检测判死不删。
    'builtin_dr3_sanzhanheyi',
  };

  static bool isResidentCoreSite(String id) =>
      residentCoreSiteIds.contains(id) ||
      // 听书插件包内置源（ebook/Sources 两包播种登记）同常驻
      // 口径不可卸载、检测判死不删（2026-12-20 用户令内置）。
      id.startsWith('builtin_shun_');

  /// 上次见过的随包模块 id 集（JSON 列表）：与本次随包清单 diff，
  /// 新出现的 id 才是「升级新增站」，自动播种；不在新集里又没
  /// 文件的，是用户卸掉的，不许铺回来。
  static const knownBundledKey = 'builtin_site_modules_known_bundled';

  /// 清单变更计数：装卸 / 重载后自增，页面可监听它重建站表。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 已安装（= 磁盘上有模块文件）的模块。
  static final Map<String, BuiltinSiteModule> _byId = {};

  /// 随包快照（bundled.json）里的模块：用来恢复 / 导出 / 列「可安装」。
  static final Map<String, BuiltinSiteModule> _bundled = {};

  /// 清单里的桥名 → 一句说明（给维护者看，也用于校验拼写）。
  static const Map<String, String> bridgeNames = {
    'core': '核心按站点 id 分派（默认）',
    'maccms': '苹果CMS 接口站（params.base 必填）',
    'coreOnly': '只走核心路由（params.siteId 可覆盖）',
    'coreFallback': '核心优先、失败回落 Dart 实现（params.fallback 必填）',
  };

  static bool _loaded = false;
  static String _formatVersion = '';
  static String _updated = '';

  /// 内存模式（测试 / loadFromJson）：不做文件读写，装卸只改内存。
  static bool _memoryMode = false;

  /// 测试注入的存储根目录。
  static Directory? _rootOverride;

  static Set<String> _uninstalled = <String>{};

  /// 清单是否已成功装载。false 时调用方用兜底表。
  static bool get isLoaded => _loaded;

  static String get formatVersion => _formatVersion;
  static String get updated => _updated;

  /// 已安装模块（清单顺序，稳定）。
  static List<BuiltinSiteModule> get all => List.unmodifiable(_byId.values);

  /// 随包快照里的全部模块（含已卸载的）——站源管理用它列「可安装」。
  static List<BuiltinSiteModule> get bundled =>
      List.unmodifiable(_bundled.values);

  static BuiltinSiteModule? byId(String id) => _byId[id];

  static BuiltinSiteModule? bundledById(String id) => _bundled[id];

  static bool contains(String id) => _byId.containsKey(id);

  /// 这个 id 是不是「认识的内置模块」（随包快照里有，或现在还装着）。
  static bool isKnownModule(String id) =>
      _bundled.containsKey(id) || _byId.containsKey(id);

  /// 这个 id 是不是随包自带的模块（用于区分「外部导入的站」）。
  static bool isInstalledBundled(String id) => _bundled.containsKey(id);

  /// 已卸载 = 随包快照里有、且（记了墓碑或磁盘上没有）。
  /// 墓碑优先：残留文件还没清掉时也算已卸载，不许先露脸。
  static bool isUninstalled(String id) =>
      !isResidentCoreSite(id) &&
      _bundled.containsKey(id) &&
      (_uninstalled.contains(id) || !_byId.containsKey(id));

  /// 已卸载的模块 id。
  static Set<String> get uninstalledIds => {
    for (final id in _bundled.keys)
      if (isUninstalled(id)) id,
  };

  // ---------------------------------------------------------------------
  // 装载
  // ---------------------------------------------------------------------

  static bool _loading = false;

  /// 后台补装一次（幂等）：给「还没跑过 main 就有人读站点表」的入口兜底。
  static void ensureLoaded() {
    if (_loaded || _loading) return;
    _loading = true;
    load().whenComplete(() => _loading = false);
  }

  /// 装载：刷新随包快照 → 读墓碑 → 播种新站/清墓碑残留 → 扫磁盘建表。
  /// 可重复调用。
  static Future<void> load() async {
    // TG 频道鉴权装载门（运行时触发点）：每次装载重新验凭证全套，
    // 且运行时密钥须能三路派生（下发密钥+核心 boot+TG 公钥指纹）。
    // 未验证/派生断裂 → 内置模块不装载；空壳/桌面休眠不锁。
    final tgAuth = TgGroupAuth.instance;
    if (tgAuth.enforced &&
        (!await tgAuth.guardRuntime('builtin') ||
            tgAuth.runtimeKey() == null)) {
      _byId.clear();
      _bundled.clear();
      _loaded = true;
      revision.value++;
      return;
    }
    _memoryMode = false;
    try {
      final dir = await storeDir();
      final bundledFile = File(p.join(dir.path, 'bundled.json'));
      // 2026-12-08 用户令：影视区站点剥离到插件市场。从老版本升上来时
      // 盘上的 bundled.json 还是带影视站的旧快照，必须按新资产重铺并清掉
      // 之前铺出来的影视站模块文件——否则「这版不带站点」在升级机器上
      // 根本不成立。只做一次（flag 记在 prefs 里）。
      await _stripFilmSitesOnce(dir: dir, bundledFile: bundledFile);

      // 快照刷新：随包资产与盘上快照不一致（升级换了清单）时以资产
      // 为准重写——旧版只在快照不存在时写，新版新增/下线模块永远
      // 进不了快照，恢复/播种都看不到。资产读不到时退回盘上快照。
      String? assetText;
      if (kShellOnly) {
        // 空壳版资产不打包：站表只留番茄短剧/红果/镜像（内嵌清单）。
        assetText = kShellModulesJson;
      }
      try {
        assetText ??= await HardeningAssets.loadString(assetPath);
      } catch (error) {
        AppLog.w('builtin-sites', '随包模块清单资产读取失败，用盘上快照', error: error);
      }
      var diskText = '';
      if (await bundledFile.exists()) {
        diskText = await bundledFile.readAsString();
      }
      // 刷新前的快照 id 集：known 集缺失（老版本升上来）时拿它当
      // 「上次见过」的基线，diff 出的才是升级新增站。
      final previousSnapshotIds = _idsInSnapshotText(diskText);
      if (assetText != null && assetText != diskText) {
        await bundledFile.writeAsString(assetText, flush: true);
        diskText = assetText;
      }
      _loadBundled(diskText);

      // 墓碑每次启动都读（老版本只在首铺时读一次，之后卸载不记账，
      // 平行登记行与播种就把站带回来）。
      await _loadUninstalledTombstones();
      final knownIds = await _loadKnownBundledIds() ?? previousSnapshotIds;
      // 升级摘除的随包模块：上版随包有、本版清单没有的站，
      // 盘上模块文件必须清掉——旧逻辑只播种新增、不清摘除，
      // 已摘站（2026-12-15 实报 ai2026/免费AI短剧）覆盖装后
      // 照样列在短剧区，点开却无登记行不可用。known 集随后
      // 刷新为本版清单，之后从市场装回同 id 不会被误清。
      for (final removedId in knownIds.difference(_bundled.keys.toSet())) {
        try {
          final file = await _moduleFile(removedId);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }

      // 首次（含从老版本升级过来）：把随包清单铺成一个个模块文件。
      //
      // 判据是「sites 目录还不存在」，**不是**「目录里没有文件」——用户把
      // 233 个站全删光（真删）之后，目录还在、只是空的，下次启动不能又
      // 把整张表铺回来，否则「删了就没了」这条就是假的。
      final sitesDir = Directory(p.join(dir.path, 'sites'));
      final firstRun = !await sitesDir.exists();
      if (firstRun) {
        await sitesDir.create(recursive: true);
        for (final module in _bundled.values) {
          if (_uninstalled.contains(module.id) &&
              !isResidentCoreSite(module.id)) {
            continue;
          }
          await _writeModuleFile(module);
        }
      } else {
        // 非首启：只播种「升级新增」的随包模块（不在 known 集、没记
        // 墓碑、盘上没文件）；墓碑站的残留模块文件防御性删掉。
        for (final module in _bundled.values) {
          final file = await _moduleFile(module.id);
          if (_uninstalled.contains(module.id) &&
              !isResidentCoreSite(module.id)) {
            if (await file.exists()) await file.delete();
            continue;
          }
          // 核心常驻站文件缺失（被删/墓碑残留）启动自愈重铺，
          // 不等升级新增 diff——known 集里有它就永远补不回来。
          if ((isResidentCoreSite(module.id) ||
                  !knownIds.contains(module.id)) &&
              !await file.exists()) {
            await _writeModuleFile(module);
          }
        }
        // 核心常驻站墓碑清账：旧版本卸掉留下的墓碑不再生效。
        final residentTombstones = _uninstalled.length;
        _uninstalled.removeAll(residentCoreSiteIds);
        if (_uninstalled.length != residentTombstones) {
          await _persistUninstalledTombstones();
        }
      }
      await _persistKnownBundledIds();
      await _reloadFromDisk();
      _loaded = true;
    } catch (error) {
      // 拿不到可写的应用目录（单元测试、没有存储插件的运行环境）：
      // 退回内存模式——清单照常从随包资源读，装卸只在本次运行内生效，
      // 不写盘也不报错。这样站表不会因为存储不可用整块空掉。
      AppLog.w('builtin-sites', '内置站点模块存储不可用，改用内存模式', error: error);
      await _loadFromAssetMemory(error);
    }
    revision.value++;
  }

  /// 影视站剥离的 prefs 标记（做一次就够）。
  static const _filmStripFlagKey = 'builtin_sites_film_strip_v1';

  /// 剥离名单资产：这些站不再随包，改由插件市场「影视站点合集」装回。
  static const _filmMovedAssetPath =
      'assets/builtin_sites/film_sites_moved.json';

  /// 一次性把影视站从老机器上清走（重铺快照 + 删已铺出来的模块文件）。
  ///
  /// 返回 true 表示这程已经按新快照重铺过（调用方不要再拿旧文件顶上）。
  static Future<bool> _stripFilmSitesOnce({
    required Directory dir,
    required File bundledFile,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_filmStripFlagKey) == true) return false;
      final asset = await HardeningAssets.loadString(assetPath);
      await dir.create(recursive: true);
      await bundledFile.writeAsString(asset, flush: true);
      // 名单读不到也要把快照换掉：宁愿少清几个文件，也不能让影视站整批
      // 继续躺在影视区里。
      try {
        final moved = jsonDecode(
          await HardeningAssets.loadString(_filmMovedAssetPath),
        );
        final sites = moved is Map ? moved['sites'] : moved;
        if (sites is List) {
          final sitesDir = Directory(p.join(dir.path, 'sites'));
          for (final entry in sites) {
            final id = entry is Map ? '${entry['id'] ?? ''}'.trim() : '';
            if (id.isEmpty) continue;
            final file = File(p.join(sitesDir.path, '$id.json'));
            if (await file.exists()) await file.delete();
          }
        }
      } catch (error) {
        AppLog.w('builtin-sites', '影视站剥离名单读取失败，仅重铺快照', error: error);
      }
      await prefs.setBool(_filmStripFlagKey, true);
      return true;
    } catch (error) {
      AppLog.w('builtin-sites', '影视站剥离迁移失败，本次按旧数据继续', error: error);
      return false;
    }
  }

  /// 纯内存装载（存储不可用时的降级）：随包清单进表，不写盘。
  /// 墓碑照样应用——降级不许把用户卸掉的站全量复活。
  static Future<void> _loadFromAssetMemory(Object error) async {
    _memoryMode = true;
    try {
      _loadBundled(await HardeningAssets.loadString(assetPath));
    } catch (assetError) {
      AppLog.w('builtin-sites', '内置站点模块清单读取失败，走兜底表', error: assetError);
      _loaded = false;
      return;
    }
    await _loadUninstalledTombstones();
    _byId
      ..clear()
      ..addEntries(
        _bundled.entries.where(
          (entry) =>
              isResidentCoreSite(entry.key) ||
              !_uninstalled.contains(entry.key),
        ),
      );
    _loaded = true;
  }

  /// 直接从 JSON 文本装载（测试与热更新共用）：只进内存，不落盘。
  static void loadFromJson(String text) {
    _memoryMode = true;
    final modules = _parseModules(text);
    _byId
      ..clear()
      ..addAll(modules);
    _bundled
      ..clear()
      ..addAll(modules);
    _loaded = true;
  }

  static void _loadBundled(String text) {
    final parsed = jsonDecode(text);
    if (parsed is! Map) {
      throw const FormatException('内置站点模块清单不是对象');
    }
    _formatVersion = '${parsed['formatVersion'] ?? ''}';
    _updated = '${parsed['updated'] ?? ''}';
    _bundled
      ..clear()
      ..addAll(_parseModules(text));
  }

  /// 扫 `sites/` 下的模块文件建表。单个坏文件只跳过。
  static Future<void> _reloadFromDisk() async {
    final sitesDir = await modulesDir();
    final next = <String, BuiltinSiteModule>{};
    await for (final entity in sitesDir.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      try {
        final text = await entity.readAsString();
        final modules = _parseModules(text);
        for (final module in modules.values) {
          // 墓碑站的残留文件不进表（load 已先删一遍，这里兜底）。
          if (!isResidentCoreSite(module.id) &&
              _uninstalled.contains(module.id) &&
              _bundled.containsKey(module.id)) {
            continue;
          }
          next[module.id] = module;
        }
      } catch (error) {
        AppLog.w(
          'builtin-sites',
          '站点模块文件读取失败，已跳过：${p.basename(entity.path)}',
          error: error,
        );
      }
    }
    // 核心常驻站盘上文件缺失/损坏时按随包快照进表，入口不消失；
    // 文件重铺在 load 播种段做，这里只保本次运行站表完整。
    for (final id in residentCoreSiteIds) {
      final bundled = _bundled[id];
      if (bundled != null) next.putIfAbsent(id, () => bundled);
    }
    _byId
      ..clear()
      ..addAll(next);
    // 墓碑是持久化账本，不拿「随包有、盘上没有」的差集覆盖它：
    // 差集里混着用户手动删文件、播种未到等情形，覆盖会把真墓碑
    // 洗掉或凭空造墓碑。isUninstalled 另有差集判据兜底。
  }

  /// 解析一段 JSON 成模块表：支持单站对象、`{sites:[…]}` 包、以及数组。
  static Map<String, BuiltinSiteModule> _parseModules(String text) {
    final parsed = jsonDecode(text);
    final rawList = <dynamic>[];
    if (parsed is List) {
      rawList.addAll(parsed);
    } else if (parsed is Map) {
      if (parsed['sites'] is List) {
        rawList.addAll(parsed['sites'] as List);
      } else if (parsed['id'] != null || parsed['name'] != null) {
        rawList.add(parsed);
      } else if (parsed['data'] is List) {
        rawList.addAll(parsed['data'] as List);
      }
    }
    final out = <String, BuiltinSiteModule>{};
    for (final raw in rawList) {
      final module = _moduleFromRaw(raw);
      // 失效删除站不进模块表：随包清单已删行，旧快照/热套/外部
      // 包带回来也拦下（2026-12-21 用户令失效的删除不带进去）。
      if (module != null && !isRemovedDeadBuiltinSiteId(module.id)) {
        out[module.id] = module;
      }
    }
    if (out.isEmpty) {
      throw const FormatException('没有找到站点模块（缺 id / name）');
    }
    return out;
  }

  static BuiltinSiteModule? _moduleFromRaw(dynamic raw) {
    if (raw is! Map) return null;
    final id = '${raw['id'] ?? ''}'.trim();
    if (id.isEmpty) return null;
    final name = '${raw['name'] ?? raw['title'] ?? ''}'.trim();
    final zone = '${raw['zone'] ?? 'drama'}'.trim() == 'short'
        ? 'short'
        : 'drama';
    final categories = <BuiltinSiteCategory>[];
    final rawCats = raw['categories'] ?? raw['category'];
    if (rawCats is List) {
      for (final cat in rawCats) {
        if (cat is Map) {
          final cid = '${cat['id'] ?? ''}'.trim();
          final cname = '${cat['name'] ?? ''}'.trim();
          if (cid.isEmpty && cname.isEmpty) continue;
          categories.add(
            BuiltinSiteCategory(
              cid.isEmpty ? cname : cid,
              cname.isEmpty ? cid : cname,
              path: '${cat['path'] ?? ''}',
            ),
          );
        } else if (cat != null && '$cat'.trim().isNotEmpty) {
          categories.add(BuiltinSiteCategory('$cat'.trim(), '$cat'.trim()));
        }
      }
    }
    if (categories.isEmpty) {
      categories.add(const BuiltinSiteCategory('all', '全部'));
    }
    var bridge = '${raw['bridge'] ?? 'core'}'.trim();
    if (bridge.isEmpty || !bridgeNames.containsKey(bridge)) bridge = 'core';
    final params = <String, String>{};
    final rawParams = raw['params'];
    if (rawParams is Map) {
      for (final entry in rawParams.entries) {
        params['${entry.key}'] = '${entry.value}';
      }
    }
    return BuiltinSiteModule(
      id: id,
      name: name.isEmpty ? id : name,
      zone: zone,
      categories: List.unmodifiable(categories),
      bridge: bridge,
      params: Map.unmodifiable(params),
      version: '${raw['version'] ?? ''}',
      description: '${raw['description'] ?? raw['desc'] ?? ''}',
    );
  }

  // ---------------------------------------------------------------------
  // 存储位置
  // ---------------------------------------------------------------------

  /// 测试注入：换存储根目录（不传就用应用支持目录）。
  @visibleForTesting
  static set rootOverride(Directory? dir) => _rootOverride = dir;

  /// 模块存储根目录：`<应用支持目录>/site_modules`。
  static Future<Directory> storeDir() async {
    final root = _rootOverride ?? await getApplicationSupportDirectory();
    final dir = Directory(p.join(root.path, 'site_modules'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 模块文件目录：`<存储根>/sites`——一个站一个 json，卸载就是删文件。
  static Future<Directory> modulesDir() async {
    final dir = Directory(p.join((await storeDir()).path, 'sites'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<File> _moduleFile(String id) async {
    final dir = await modulesDir();
    return File(p.join(dir.path, '${_safeFileName(id)}.json'));
  }

  static String _safeFileName(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  static Future<void> _writeModuleFile(BuiltinSiteModule module) async {
    final file = await _moduleFile(module.id);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(module.toJson()),
      flush: true,
    );
  }

  // ---------------------------------------------------------------------
  // 装卸
  // ---------------------------------------------------------------------

  /// 卸载：**删掉模块文件**（真删）并记墓碑，重启/升级播种都不复活。
  /// 模块已不在表里（文件早没了）时墓碑照记——平行登记行清理与
  /// 后续播种判断都靠它。
  static Future<void> uninstall(String id) async {
    // 壳核心短剧常驻：不可卸载（长按删/检测判死都摘不掉）。
    if (isResidentCoreSite(id)) return;
    // 影视区固定内置：不可卸载。
    if ((_byId[id] ?? _bundled[id])?.isFilmZone ?? false) return;
    if (!_memoryMode) {
      try {
        final file = await _moduleFile(id);
        if (await file.exists()) await file.delete();
      } catch (error) {
        AppLog.w('builtin-sites', '站点模块 $id 删除失败', error: error);
        rethrow;
      }
    }
    _byId.remove(id);
    if (_bundled.containsKey(id)) {
      _uninstalled.add(id);
      await _persistUninstalledTombstones();
    }
    revision.value++;
  }

  /// 安装单个站：从随包快照里把这一份重新写回磁盘。
  ///
  /// 快照里没有这个 id（纯外部站的旧记录）时什么也不做，返回 false。
  static Future<bool> install(String id) async {
    final module = _bundled[id];
    if (module == null) return false;
    if (!_byId.containsKey(id)) {
      if (!_memoryMode) {
        await _writeModuleFile(module);
      }
      _byId[id] = module;
    }
    if (_uninstalled.remove(id)) {
      await _persistUninstalledTombstones();
    }
    revision.value++;
    return true;
  }

  /// 批量安装 / 卸载（「全部恢复」/「全部删除」用）。
  static Future<void> setAllInstalled(bool installed) async {
    if (installed) {
      for (final module in _bundled.values) {
        if (_byId.containsKey(module.id)) continue;
        if (!_memoryMode) await _writeModuleFile(module);
        _byId[module.id] = module;
      }
      _uninstalled.clear();
      await _persistUninstalledTombstones();
    } else {
      final ids = [
        for (final m in _byId.values)
          if (!m.isFilmZone && !isResidentCoreSite(m.id)) m.id,
      ];
      for (final id in ids) {
        if (!_memoryMode) {
          try {
            final file = await _moduleFile(id);
            if (await file.exists()) await file.delete();
          } catch (error) {
            AppLog.w('builtin-sites', '站点模块 $id 删除失败，跳过', error: error);
          }
        }
        _byId.remove(id);
      }
      _uninstalled = {
        for (final m in _bundled.values)
          if (!m.isFilmZone && !isResidentCoreSite(m.id)) m.id,
      };
      await _persistUninstalledTombstones();
    }
    revision.value++;
  }

  /// 删掉所有「外部装进来」的站（随包快照里没有的那些）。
  static Future<int> removeExternalModules() async {
    final ids = [
      for (final id in _byId.keys)
        if (!_bundled.containsKey(id)) id,
    ];
    for (final id in ids) {
      await uninstallExternal(id);
    }
    return ids.length;
  }

  /// 删掉一个外部模块（不在随包快照里的）。
  static Future<void> uninstallExternal(String id) async {
    if (!_memoryMode) {
      try {
        final file = await _moduleFile(id);
        if (await file.exists()) await file.delete();
      } catch (error) {
        AppLog.w('builtin-sites', '外部站点模块 $id 删除失败', error: error);
        rethrow;
      }
    }
    _byId.remove(id);
    revision.value++;
  }

  /// 外部安装 / 更新：吃一段 JSON 文本（单站 / `{sites:[…]}` / 数组）。
  ///
  /// 同 id 已存在 = 替换更新（用新文件的桥、分类、版本覆盖），返回的
  /// [BuiltinSiteImportResult.replaced] 会把它算进去。
  static Future<BuiltinSiteImportResult> installFromText(String text) async {
    final Map<String, BuiltinSiteModule> parsed;
    try {
      parsed = _parseModules(text);
    } on FormatException catch (error) {
      return BuiltinSiteImportResult(
        installed: 0,
        replaced: 0,
        failed: 1,
        messages: [error.message],
      );
    }
    var installed = 0;
    var replaced = 0;
    var failed = 0;
    final messages = <String>[];
    for (final module in parsed.values) {
      try {
        final exists = _byId.containsKey(module.id);
        if (!_memoryMode) await _writeModuleFile(module);
        _byId[module.id] = module;
        _uninstalled.remove(module.id);
        if (exists) {
          replaced++;
        } else {
          installed++;
        }
      } catch (error) {
        failed++;
        messages.add('${module.name}：写入失败');
        AppLog.w('builtin-sites', '站点模块 ${module.id} 写入失败', error: error);
      }
    }
    if (installed + replaced > 0) {
      await _persistUninstalledTombstones();
    }
    revision.value++;
    return BuiltinSiteImportResult(
      installed: installed,
      replaced: replaced,
      failed: failed,
      messages: messages,
    );
  }

  // ---------------------------------------------------------------------
  // 导出
  // ---------------------------------------------------------------------

  /// 单个模块的 JSON 原文（已安装的优先，其次随包快照）。
  static String? moduleJson(String id) {
    final module = _byId[id] ?? _bundled[id];
    if (module == null) return null;
    return const JsonEncoder.withIndent('  ').convert(module.toJson());
  }

  /// 全部已安装模块打成一个 `{formatVersion, sites:[…]}` 包。
  static String exportBundleJson({bool installedOnly = true}) {
    final modules = installedOnly ? _byId.values : _bundled.values;
    return const JsonEncoder.withIndent('  ').convert({
      'formatVersion': 1,
      'updated': DateTime.now().toIso8601String().split('T').first,
      'note': '内置站点模块备份（导入时同 id 会覆盖更新）',
      'sites': [for (final module in modules) module.toJson()],
    });
  }

  // ---------------------------------------------------------------------
  // 墓碑与已知随包集（持久化账本）
  // ---------------------------------------------------------------------

  /// 快照文本里的模块 id 集（解析失败回空集，只作 known 基线用）。
  static Set<String> _idsInSnapshotText(String text) {
    if (text.trim().isEmpty) return <String>{};
    try {
      return _parseModules(text).keys.toSet();
    } catch (_) {
      return <String>{};
    }
  }

  static Future<Set<String>?> _readIdSetPref(String key) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(key);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      return {
        for (final item in decoded)
          if (item is String && item.isNotEmpty) item,
      };
    } catch (error) {
      AppLog.w('builtin-sites', '偏好 $key 读取失败', error: error);
      return null;
    }
  }

  static Future<void> _writeIdSetPref(String key, Set<String> ids) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(key, jsonEncode(ids.toList()..sort()));
    } catch (error) {
      AppLog.w('builtin-sites', '偏好 $key 写入失败', error: error);
    }
  }

  /// 读墓碑（与内存里已有的合并，不互相洗掉）。
  static Future<void> _loadUninstalledTombstones() async {
    final stored = await _readIdSetPref(uninstalledKey);
    if (stored != null) {
      _uninstalled = {..._uninstalled, ...stored};
    }
  }

  static Future<void> _persistUninstalledTombstones() =>
      _writeIdSetPref(uninstalledKey, _uninstalled);

  static Future<Set<String>?> _loadKnownBundledIds() =>
      _readIdSetPref(knownBundledKey);

  static Future<void> _persistKnownBundledIds() =>
      _writeIdSetPref(knownBundledKey, _bundled.keys.toSet());

  // ---------------------------------------------------------------------
  // 测试
  // ---------------------------------------------------------------------

  @visibleForTesting
  static void resetForTest() {
    _byId.clear();
    _bundled.clear();
    _loaded = false;
    _formatVersion = '';
    _updated = '';
    _uninstalled = <String>{};
    _memoryMode = true;
    revision.value++;
  }

  @visibleForTesting
  static void seedUninstalledForTest(Iterable<String> ids) {
    _uninstalled = ids.toSet();
    for (final id in _uninstalled) {
      _byId.remove(id);
    }
  }
}
