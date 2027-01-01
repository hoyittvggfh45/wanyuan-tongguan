import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'drama_playback.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart' show DramaSiteCategory;
import 'idj_runtime.dart' show idjHostPrelude;
import 'js_bridge.dart';

/// Hopeapp 插件运行时（2026-12-15 用户令逆向 Hopeapp 后直接运行
/// 其插件）：Hope 插件包 = zip（manifest.json + main.js），合包 =
/// zip 里套每站一个 zip。main.js 是同步 CommonJS
/// （module.exports = {categories, catalogPage, search, detail,
/// resolveMedia, novelText, comicPages, ...}），宿主 API 是同步
/// `host.*`（fetch/cache/state/编码/加密/parseHtml 等，逆向报告
/// ~/workspace/hope_reverse_20261215/REPORT.md）。
///
/// 本文件把同一份 main.js 原样跑在咱们的 QuickJS 桥上：垫片
/// [hopeHostPrelude] 在 idj 垫片的字节/加密底座上重建 Hope 的
/// host 形状，驱动按导出函数名调用、结果信封回 Dart 再映射到
/// [DramaSiteContentClient]。插件一个字节不改。
///
/// 诚实边界：browserFetch 的浏览器验证桥、library/rankings/
/// danmaku/seasons/devices 等能力本批不接 UI；account 浏览器
/// 登录已接（2026-12-27 用户报 91Porn 无法播放定根：站方近
/// 14 天影片游客锁死、模块抛登录错让去「我的›模組」浏览器
/// 验证，但壳里根本没有这条路，错误指向不存在的入口。现取流
/// 撞登录/CF 错时由 drama_site_play 打开站方 authUrl 登录页，
/// 收获 cookie 经 account setCookies 回流模块再重试）；
/// prepareWebMedia/finishMedia 直通（不做宿主侧清单去广告）。

class HopePluginFailure implements Exception {
  HopePluginFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class HopeManifest {
  const HopeManifest(this.raw);

  final Map<String, dynamic> raw;

  String get id => (raw['id'] ?? '').toString().trim();
  String get name {
    final value = (raw['name'] ?? '').toString().trim();
    return value.isEmpty ? id : value;
  }

  String get version => (raw['version'] ?? '').toString();
  String get description => (raw['description'] ?? '').toString();
  String get baseUrl => (raw['baseUrl'] ?? '').toString();

  /// 站方浏览器登录页（manifest authUrl 或 auth.url）：91Porn
  /// 这类近 14 天影片游客锁死的站，登录 cookie 是取流前置。
  String get authUrl {
    final direct = (raw['authUrl'] ?? '').toString().trim();
    if (direct.startsWith('http')) return direct;
    final auth = raw['auth'];
    if (auth is Map) {
      final nested = (auth['url'] ?? '').toString().trim();
      if (nested.startsWith('http')) return nested;
    }
    return '';
  }
  bool get adult => raw['adult'] == true;
  bool get novel => raw['novel'] == true;
  bool get comic => raw['comic'] == true || raw['image'] == true;
  bool get live => raw['live'] == true;
  bool get shortDrama => raw['shortDrama'] == true;
  List<String> get capabilities => [
    for (final value in (raw['capabilities'] as List? ?? const []))
      value.toString(),
  ];

  /// 登记成站时的内容类型：小说→novel、漫画/图片→comic、
  /// 直播→live、其余（影视/短剧）→video。直播标记此前被
  /// 吞成 video，Hope 直播站混进影视区（B6）；登记成 live
  /// 后影视/短剧/阅读组表一律排除——直播区只认随包内置
  /// 29 源（2026-12-17 定版），Hope 直播不进直播区、也不
  /// 许串影视区。短剧标记靠 extra['shortDrama'] 在组表侧
  /// 消费（contentType 仍 video，短剧本就是视频形态）。
  String get contentType =>
      novel ? 'novel' : (comic ? 'comic' : (live ? 'live' : 'video'));

  /// manifest settings 的默认值表（host.settings() 的初始值）。
  Map<String, dynamic> get settingDefaults {
    final out = <String, dynamic>{};
    for (final row in (raw['settings'] as List? ?? const [])) {
      if (row is Map && row['id'] != null) {
        out[row['id'].toString()] = row['default'];
      }
    }
    return out;
  }

  bool get isValid =>
      id.isNotEmpty &&
      RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(id) &&
      (raw['runtime'] ?? 'js').toString() == 'js';
}

class HopeBundle {
  const HopeBundle({required this.manifest, required this.script});
  final HopeManifest manifest;
  final String script;
}

/// 解析 Hope 插件包字节：单站 zip（manifest.json+main.js）或
/// 合包 zip（内层每站一个 zip）。认不出回空表。
List<HopeBundle> parseHopeBundles(List<int> bytes) {
  final bundles = <HopeBundle>[];
  void collect(List<int> zipBytes, int depth) {
    if (depth > 2 || bundles.length > 500) return;
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(zipBytes);
    } catch (_) {
      return;
    }
    ArchiveFile? manifestFile;
    ArchiveFile? scriptFile;
    final innerZips = <ArchiveFile>[];
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final base = p.basename(file.name).toLowerCase();
      if (base == 'manifest.json') manifestFile = file;
      if (base == 'main.js') scriptFile = file;
      if (base.endsWith('.zip')) innerZips.add(file);
    }
    if (manifestFile != null && scriptFile != null) {
      try {
        final decoded = jsonDecode(
          utf8.decode(manifestFile.content as List<int>),
        );
        if (decoded is Map) {
          final manifest = HopeManifest(
            Map<String, dynamic>.from(decoded),
          );
          final script = utf8.decode(
            scriptFile.content as List<int>,
            allowMalformed: true,
          );
          if (manifest.isValid && script.trim().isNotEmpty) {
            bundles.add(HopeBundle(manifest: manifest, script: script));
            return;
          }
        }
      } catch (_) {
        // 单包坏不挡合包里其他站。
      }
    }
    for (final inner in innerZips) {
      collect(inner.content as List<int>, depth + 1);
    }
  }

  collect(bytes, 0);
  // 同 id 后者覆盖前者（合包里重复站只留一份）。
  final byId = <String, HopeBundle>{};
  for (final bundle in bundles) {
    byId[bundle.manifest.id] = bundle;
  }
  return byId.values.toList();
}

bool looksLikeHopeBundle(List<int> bytes) =>
    bytes.length > 4 &&
    bytes[0] == 0x50 &&
    bytes[1] == 0x4b &&
    parseHopeBundles(bytes).isNotEmpty;

/// 已装 Hope 插件的落盘仓库：support 目录下 hope_plugins/站id/
/// manifest.json + main.js + state.json（cache/state/cookie 罐）。
class HopePluginStore {
  HopePluginStore({this._rootOverride});

  final Directory? _rootOverride;

  /// 装/卸后通知登记侧对账（main.dart 接线，与 idj 同口径）。
  static void Function()? onInstalledChanged;

  Future<Directory> _root() async {
    final root =
        _rootOverride ??
        Directory(
          p.join(
            (await getApplicationSupportDirectory()).path,
            'hope_plugins',
          ),
        );
    if (!await root.exists()) await root.create(recursive: true);
    return root;
  }

  Future<Directory> pluginDir(String pluginId) async =>
      Directory(p.join((await _root()).path, pluginId));

  /// 安装包字节（单站或合包）：逐站试加载（导出主干函数齐全）
  /// 后落盘，坏站跳过并计数。回 (装成清单, 跳过数)。
  Future<({List<HopeManifest> installed, int skipped})> installBytes(
    List<int> bytes, {
    bool probe = true,
  }) async {
    final bundles = parseHopeBundles(bytes);
    if (bundles.isEmpty) {
      throw HopePluginFailure('不是 Hope 插件包（zip 里没有 manifest.json + main.js）');
    }
    final installed = <HopeManifest>[];
    var skipped = 0;
    for (final bundle in bundles) {
      try {
        if (probe) await HopeRuntime(store: this).probe(bundle);
        final dir = await pluginDir(bundle.manifest.id);
        if (!await dir.exists()) await dir.create(recursive: true);
        await File(
          p.join(dir.path, 'manifest.json'),
        ).writeAsString(jsonEncode(bundle.manifest.raw), flush: true);
        await File(
          p.join(dir.path, 'main.js'),
        ).writeAsString(bundle.script, flush: true);
        installed.add(bundle.manifest);
      } catch (error) {
        skipped++;
        debugPrint('Hope 插件安装跳过 ${bundle.manifest.id}：$error');
      }
    }
    if (installed.isEmpty) {
      throw HopePluginFailure('插件试加载全部失败，可能是与当前版本不兼容');
    }
    onInstalledChanged?.call();
    return (installed: installed, skipped: skipped);
  }

  Future<List<HopeManifest>> listInstalled() async {
    final root = await _root();
    final out = <HopeManifest>[];
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final bundle = await readBundle(p.basename(entity.path));
      if (bundle != null) out.add(bundle.manifest);
    }
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  Future<HopeBundle?> readBundle(String pluginId) async {
    try {
      final dir = await pluginDir(pluginId);
      final manifestFile = File(p.join(dir.path, 'manifest.json'));
      final scriptFile = File(p.join(dir.path, 'main.js'));
      if (!await manifestFile.exists() || !await scriptFile.exists()) {
        return null;
      }
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map) return null;
      final manifest = HopeManifest(Map<String, dynamic>.from(decoded));
      if (!manifest.isValid) return null;
      return HopeBundle(
        manifest: manifest,
        script: await scriptFile.readAsString(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> uninstall(String pluginId) async {
    final dir = await pluginDir(pluginId);
    if (await dir.exists()) await dir.delete(recursive: true);
    onInstalledChanged?.call();
  }

  Future<Map<String, dynamic>> loadState(String pluginId) async {
    try {
      final file = File(p.join((await pluginDir(pluginId)).path, 'state.json'));
      if (!await file.exists()) return {};
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return {};
  }

  Future<void> saveState(String pluginId, Map<String, dynamic> state) async {
    try {
      final encoded = jsonEncode(state);
      if (encoded.length > 2 * 1024 * 1024) return;
      final dir = await pluginDir(pluginId);
      if (!await dir.exists()) await dir.create(recursive: true);
      await File(
        p.join(dir.path, 'state.json'),
      ).writeAsString(encoded, flush: true);
    } catch (_) {}
  }
}

/// 组装一次 Hope 插件调用脚本：idj 垫片（字节/加密底座）+
/// Hope host 垫片 + 插件 main.js（包进 CommonJS 函数作用域）+
/// 驱动。args 是位置参数表。
String buildHopeDriverScript({
  required HopeBundle bundle,
  required String op,
  required List<dynamic> args,
  required Map<String, dynamic> state,
}) {
  return [
    'var __idjDomains = [];',
    'var __idjStorageAllowed = true;',
    'var __idjStorage = {};',
    'var __idjCaps = [];',
    idjHostPrelude,
    'var __hopeSource = ${jsonEncode(bundle.manifest.id)};',
    'var __hopeSettings = ${jsonEncode(bundle.manifest.settingDefaults)};',
    'var __hopeState = ${jsonEncode(state)};',
    hopeHostPrelude,
    'var __hopeModule = { exports: {} };',
    '(function (module, exports) {',
    bundle.script,
    '})(__hopeModule, __hopeModule.exports);',
    hopeDriverTemplate
        .replaceAll('__HOPE_OP__', op)
        .replaceAll('__HOPE_ARGS__', jsonEncode(args)),
  ].join('\n');
}

const String hopeDriverTemplate = r'''
;(function () {
  try {
    var plugin = __hopeModule.exports || {};
    if ('__HOPE_OP__' === '__probe__') {
      var names = Object.keys(plugin).filter(function (k) {
        return typeof plugin[k] === 'function';
      });
      setResult(JSON.stringify({ ok: true, result: names, state: __hopeState }));
      return;
    }
    var fn = plugin['__HOPE_OP__'];
    if (typeof fn !== 'function') {
      throw { code: 'E_NO_CAPABILITY', message: '插件没有实现 __HOPE_OP__' };
    }
    var r = fn.apply(null, __HOPE_ARGS__);
    setResult(JSON.stringify({
      ok: true,
      result: r === undefined ? null : r,
      state: __hopeState,
    }));
  } catch (e) {
    setResult(JSON.stringify({
      ok: false,
      code: (e && e.code) || 'E_PLUGIN',
      message: String((e && e.message) || e),
      state: __hopeState,
    }));
  }
})();
''';

typedef HopeEvalFn = Future<dynamic> Function(String script, int timeoutMs);

class HopeRuntime {
  HopeRuntime({required this.store, HopeEvalFn? evalFn})
    : _evalFn = evalFn ?? _defaultEval,
      _checkBridge = evalFn == null;

  final HopePluginStore store;
  final HopeEvalFn _evalFn;
  final bool _checkBridge;

  static Future<dynamic> _defaultEval(String script, int timeoutMs) =>
      JsBridge.evalRaw(script, timeoutMs: timeoutMs);

  /// 试加载：只核导出主干（categories/catalogPage/detail 至少
  /// 一项 + resolveMedia/novelText/comicPages 至少一项），不联网。
  Future<void> probe(HopeBundle bundle) async {
    final names = await _invoke(bundle, '__probe__', const []);
    final exports = [
      for (final value in (names as List? ?? const [])) value.toString(),
    ];
    final hasCatalog =
        exports.contains('catalogPage') || exports.contains('categories');
    final hasPlay =
        exports.contains('resolveMedia') ||
        exports.contains('novelText') ||
        exports.contains('comicPages');
    if (!hasCatalog || !hasPlay) {
      throw HopePluginFailure('插件缺少分类/列表或播放/阅读导出');
    }
  }

  Future<dynamic> call(
    HopeBundle bundle,
    String op,
    List<dynamic> args,
  ) async {
    if (_checkBridge) {
      final status = await JsBridge.status();
      if (!status.available) {
        throw HopePluginFailure(
          '当前平台暂不支持插件引擎${status.detail.isEmpty ? '' : '（${status.detail}）'}',
        );
      }
    }
    return _invoke(bundle, op, args);
  }

  Future<dynamic> _invoke(
    HopeBundle bundle,
    String op,
    List<dynamic> args,
  ) async {
    final state = await store.loadState(bundle.manifest.id);
    final script = buildHopeDriverScript(
      bundle: bundle,
      op: op,
      args: args,
      state: state,
    );
    final timeoutMs = op == 'resolveMedia' ? 90000 : 60000;
    dynamic raw;
    try {
      raw = await _evalFn(script, timeoutMs);
    } catch (error) {
      debugPrint('Hope 插件调用失败（${bundle.manifest.id}/$op）：$error');
      throw HopePluginFailure('插件执行失败');
    }
    Map<String, dynamic>? envelope;
    if (raw is Map) {
      envelope = Map<String, dynamic>.from(raw);
    } else if (raw is String) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) envelope = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    if (envelope == null) throw HopePluginFailure('插件没有返回结果');
    if (envelope['state'] is Map) {
      await store.saveState(
        bundle.manifest.id,
        Map<String, dynamic>.from(envelope['state'] as Map),
      );
    }
    if (envelope['ok'] != true) {
      final message = (envelope['message'] ?? '插件调用失败').toString();
      debugPrint('Hope 插件报错（${bundle.manifest.id}/$op）：$message');
      // 插件自抛多为中文人话（Hope 生态口径），原样透传；纯英文
      // 引擎原文收成通用文案。
      final hasCjk = RegExp(r'[\u4e00-\u9fff]').hasMatch(message);
      throw HopePluginFailure(hasCjk ? message : '插件执行失败');
    }
    return envelope['result'];
  }
}

/// Hope 插件站内容客户端：把插件导出映射到壳的标准取数口径。
class HopeContentClient extends DramaSiteContentClient {
  HopeContentClient({required this.store, required this.pluginId})
    : _runtime = HopeRuntime(store: store);

  final HopePluginStore store;
  final String pluginId;
  final HopeRuntime _runtime;
  HopeBundle? _bundle;
  List<DramaSiteCategory>? _categoriesCache;

  Future<HopeBundle> _load() async {
    final cached = _bundle;
    if (cached != null) return cached;
    final bundle = await store.readBundle(pluginId);
    if (bundle == null) throw HopePluginFailure('插件已卸载或包损坏');
    _bundle = bundle;
    return bundle;
  }

  Future<dynamic> _call(String op, List<dynamic> args) async =>
      _runtime.call(await _load(), op, args);

  /// 站方浏览器登录页地址（manifest authUrl）；没有回空串。
  Future<String> authUrl() async => (await _load()).manifest.authUrl;

  /// 浏览器登录收获的 cookie 回流模块（account setCookies）：
  /// 91Porn 近 14 天影片游客锁死，没这一步取流恒抛登录错，
  /// 而模块文案指的「我的›模組›浏览器验证」壳里此前不存在。
  /// UA 一并交（cf_clearance 与 UA 绑定，模块存下后请求照用）。
  Future<void> applyBrowserLogin(String cookie, String userAgent) async {
    if (cookie.trim().isEmpty) {
      throw HopePluginFailure('没有收获到登录 Cookie，请在登录页完成登录后再点完成');
    }
    await _call('account', [
      'setCookies',
      {'cookie': cookie.trim(), 'ua': userAgent.trim()},
    ]);
  }

  /// 取流错误是不是「要先浏览器登录/验证」类（模块 loginError
  /// 与 CF_CHALLENGE 自抛文案）：是才弹站方登录页重试，
  /// 普通网络/解析错不弹，免得误导用户去登录。
  static bool isLoginOrChallengeError(Object error) {
    final text = error.toString();
    final lower = text.toLowerCase();
    return lower.contains('cf_challenge') ||
        text.contains('需登入') ||
        text.contains('需登录') ||
        text.contains('浏览器验证') ||
        text.contains('瀏覽器驗證') ||
        text.contains('人机验证') ||
        text.contains('人機驗證');
  }

  static String _str(dynamic value) => (value ?? '').toString().trim();

  static Map<String, dynamic> _map(dynamic value) =>
      value is Map ? Map<String, dynamic>.from(value) : const {};

  static List<dynamic> _list(dynamic value) =>
      value is List ? value : const [];

  /// Hope 原生 ID 形状（133 插件实证，2026-12-17 定根）：插件
  /// 一律按冒号切 ID——dramaId=`源:sourceId`（sourceId 自带冒号
  /// 时为`源:type:id`），chapterId=`源:sourceId:key`，取流时
  /// split(':') 取尾段/parts[1]/slice(2)。旧垫片 dramaId 给裸
  /// sourceId、chapterId 用 '|' 拼接，插件切不出播放参数：
  /// 4k影视把 `sourceId|dataid` 当播放 ID 发给站点接口，回
  /// 「无效的播放ID参数」，其余 Hope 站同病全不能播。
  static String hopeDramaId(String pluginId, String sourceId) =>
      sourceId.startsWith('$pluginId:') ? sourceId : '$pluginId:$sourceId';

  /// 壳内只存裸 sourceId（detail 入参口径），带源前缀的 id
  /// （插件只回 id 没回 sourceId 时）剥掉前缀再用。
  static String hopeSourceId(String pluginId, String id) =>
      id.startsWith('$pluginId:') ? id.substring(pluginId.length + 1) : id;

  /// 章节 id 归一到 Hope 原生形状；旧版存量（书架/历史里
  /// 'a|b' 拼接的章节 id）迁移成 `源:a:b`，不用重进详情。
  static Map<String, dynamic> normalizeHopeChapter(
    String pluginId,
    Map<String, dynamic> chapter,
  ) {
    final id = _str(chapter['id']);
    if (id.isEmpty || id.startsWith('$pluginId:')) return chapter;
    if (!id.contains('|')) return chapter;
    return {...chapter, 'id': '$pluginId:${id.replaceAll('|', ':')}'};
  }

  /// resolveMedia/novelText/comicPages 的 task：dramaId 带源
  /// 前缀、chapter 原样（id 归一）、drama 带 id/sourceId/source，
  /// 另补一批插件读的 task.chapterId 与 task.index。
  static Map<String, dynamic> buildHopeTask(
    String pluginId,
    String dramaId,
    Map<String, dynamic> chapter,
  ) {
    final sourceId = hopeSourceId(pluginId, dramaId);
    final normalized = normalizeHopeChapter(pluginId, chapter);
    final episode = normalized['currentEpisode'];
    return {
      'dramaId': hopeDramaId(pluginId, sourceId),
      'chapterId': _str(normalized['id']),
      if (episode is num) 'index': episode.toInt(),
      'chapter': normalized,
      'drama': {
        'id': hopeDramaId(pluginId, sourceId),
        'sourceId': sourceId,
        'source': pluginId,
      },
    };
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    final cached = _categoriesCache;
    if (cached != null) return cached;
    final bundle = await _load();
    try {
      final raw = await _call('categories', const []);
      final categories = <DramaSiteCategory>[];
      // 个别插件回 {items:[...], incomplete:true}（分类拉取
      // 部分失败时的降级形状），与裸数组同认。
      for (final row in _list(_map(raw)['items'] ?? raw)) {
        final map = _map(row);
        final id = _str(map['id'] ?? map['categoryId'] ?? map['name']);
        final name = _str(map['name'] ?? map['title'] ?? id);
        if (name.isEmpty) continue;
        categories.add(DramaSiteCategory(id, name));
      }
      if (categories.isNotEmpty) return _categoriesCache = categories;
    } on HopePluginFailure catch (error) {
      if (!error.message.contains('没有实现')) rethrow;
    }
    // 没分类导出的插件给单分类入口，列表照常可进。
    return _categoriesCache = [DramaSiteCategory('', bundle.manifest.name)];
  }

  /// 伪分类归一纯函数：'all'/'' 且分类表里没有该 id 时换
  /// 首个真实分类；分类表真有 'all' 的站原样保留。
  static String resolveHopeCatalogCategoryId(
    String categoryId,
    List<DramaSiteCategory> categories,
  ) {
    if (categoryId != 'all' && categoryId.isNotEmpty) return categoryId;
    if (categories.any((c) => c.id == categoryId)) return categoryId;
    final usable = categories.where((c) => c.id != 'all').toList();
    return usable.isEmpty ? categoryId : usable.first.id;
  }

  DramaSiteItem _item(Map<String, dynamic> map) {
    // 壳内 id 只存裸 sourceId；插件只回 id（host.dramaId 的
    // `源:sourceId`）时剥前缀，detail 入参才是插件认的口径。
    final sourceId = hopeSourceId(
      pluginId,
      _str(map['sourceId'] ?? map['id']),
    );
    // 封面别名键/协议相对/相对地址全认（旧口径只认 http 开头，
    // `//图床/…` 与相对路径整张丢弃，听书/小说插件大面积没封面）。
    final pic = dramaCoverOf(map, baseUrl: _bundle?.manifest.baseUrl ?? '');
    final episodeCount = map['episodeCount'] ?? map['totalEpisode'];
    final remark = _str(map['remark'] ?? map['channelName']);
    return DramaSiteItem(
      id: sourceId,
      title: _str(map['title'] ?? map['name']),
      cover: pic.url,
      picHeaders: pic.headers,
      remark: episodeCount is num && episodeCount > 1
          ? [if (remark.isNotEmpty) remark, '共${episodeCount.toInt()}集'].join(' · ')
          : remark,
      category: _str(map['categoryName']),
    );
  }

  ({List<DramaSiteItem> items, bool hasMore}) _page(dynamic raw) {
    final map = _map(raw);
    final items = [
      for (final row in _list(map['items'] ?? map['list'] ?? raw))
        if (_map(row).isNotEmpty) _item(_map(row)),
    ].where((item) => item.id.isNotEmpty && item.title.isNotEmpty).toList();
    return (items: items, hasMore: map['hasMore'] == true);
  }

  final Map<String, Map<String, dynamic>> _filterDefaults = {};

  /// 插件 filters(category) 的默认筛选值：每组取 default 或
  /// 首选项。catalogPage/search 的第三参在 Hope 里就是这张表，
  /// 传空表会让一批插件走错分支。
  Future<Map<String, dynamic>> _defaultFilters(String categoryId) async {
    final cached = _filterDefaults[categoryId];
    if (cached != null) return cached;
    var defaults = <String, dynamic>{};
    try {
      final raw = await _call('filters', [categoryId]);
      for (final row in _list(raw)) {
        final group = _map(row);
        final id = _str(group['id']);
        if (id.isEmpty) continue;
        final options = _list(group['options']);
        final fallback = options.isEmpty ? '' : _str(_map(options.first)['id']);
        defaults[id] = group['default'] ?? fallback;
      }
    } catch (_) {
      defaults = {};
    }
    _filterDefaults[categoryId] = defaults;
    return defaults;
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    // 伪分类归一（2026-12-18 市场短剧全打不开定根）：短剧区
    // 切站先给回落分类 'all'，多数 Hope 插件分类表里没有
    // 'all'，catalogPage 对未知分类直接抛「没有分类 all」。
    // py/jar/idj 客户端都把 'all' 转首页，唯独 Hope 原样喂。
    // 分类表里真有 'all' 的站保留，其余换首个真实分类。
    var resolvedCategoryId = categoryId;
    if (categoryId == 'all' || categoryId.isEmpty) {
      try {
        resolvedCategoryId = resolveHopeCatalogCategoryId(
          categoryId,
          await categories(),
        );
      } catch (_) {
        // 分类取不到保持原入参，错误照常上屏不吞。
      }
    }
    final raw = await _call('catalogPage', [
      page,
      resolvedCategoryId,
      await _defaultFilters(resolvedCategoryId),
    ]);
    final result = _page(raw);
    return DramaSiteCatalogPage(items: result.items, hasMore: result.hasMore);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    try {
      final raw = await _call('search', [1, query, await _defaultFilters('')]);
      return _page(raw).items;
    } on HopePluginFailure catch (error) {
      if (error.message.contains('没有实现')) return const [];
      rethrow;
    }
  }

  /// 章节对象整体编码进集的 videoId，取流时原样组 task 回插件
  /// （resolveMedia 认 chapter 的 pageUrl/videoUrl/currentEpisode
  /// 等字段，丢字段会让一批插件取不到流）。
  static String encodeChapter(String dramaId, Map<String, dynamic> chapter) =>
      'hopeplay:${base64Url.encode(utf8.encode(jsonEncode({'dramaId': dramaId, 'chapter': chapter})))}';

  static ({String dramaId, Map<String, dynamic> chapter})? decodeChapter(
    String videoId,
  ) {
    if (!videoId.startsWith('hopeplay:')) return null;
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(videoId.substring('hopeplay:'.length))),
      );
      if (decoded is Map) {
        return (
          dramaId: (decoded['dramaId'] ?? '').toString(),
          chapter: _map(decoded['chapter']),
        );
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    // 存量条目 id 可能带源前缀，detail 入参统一裸 sourceId。
    seriesId = hopeSourceId(pluginId, seriesId);
    final raw = _map(await _call('detail', [seriesId]));
    final drama = _map(raw['drama'] ?? raw);
    final chapters = _list(raw['chapters'] ?? raw['episodes']);
    final episodes = <DramaSiteEpisode>[];
    for (var i = 0; i < chapters.length; i++) {
      final chapter = _map(chapters[i]);
      if (chapter.isEmpty) continue;
      final title = _str(chapter['title'] ?? chapter['name']);
      episodes.add(
        DramaSiteEpisode(
          videoId: encodeChapter(seriesId, chapter),
          title: title.isEmpty ? '第${i + 1}集' : title,
          seriesId: seriesId,
        ),
      );
    }
    final pic = dramaCoverOf(drama, baseUrl: _bundle?.manifest.baseUrl ?? '');
    final tags = [
      for (final tag in _list(drama['tags']))
        if (_str(tag).isNotEmpty) _str(tag),
    ];
    return DramaSiteDetail(
      id: seriesId,
      title: _str(drama['title'] ?? drama['name']),
      cover: pic.url,
      picHeaders: pic.headers,
      synopsis: _str(drama['intro'] ?? drama['desc'] ?? drama['description']),
      extra: {
        if (_str(drama['categoryName']).isNotEmpty)
          '分类': _str(drama['categoryName']),
        if (_str(drama['channelName']).isNotEmpty)
          '频道': _str(drama['channelName']),
        if (_str(drama['onlineDate']).isNotEmpty)
          '日期': _str(drama['onlineDate']),
        if (_str(drama['score']).isNotEmpty) '评分': _str(drama['score']),
        if (tags.isNotEmpty) '标签': tags.join(' / '),
      },
      episodes: episodes,
    );
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final bundle = await _load();
    final decoded = decodeChapter(episode.videoId);
    if (decoded == null) {
      throw HopePluginFailure('集标识损坏，无法取流');
    }
    final task = buildHopeTask(pluginId, decoded.dramaId, decoded.chapter);
    if (bundle.manifest.novel) {
      final raw = _map(await _call('novelText', [task]));
      final paragraphs = [
        for (final row in _list(raw['paragraphs']))
          if (_str(row).isNotEmpty) _str(row),
      ];
      final content = paragraphs.isNotEmpty
          ? paragraphs.join('\n\n')
          : _str(raw['text'] ?? raw['content']);
      if (content.isEmpty) throw HopePluginFailure('该章节正文为空');
      return DramaPlaySource(
        url:
            'novel://${jsonEncode({'title': _str(raw['title']).isEmpty ? episode.title : _str(raw['title']), 'content': content})}',
      );
    }
    if (bundle.manifest.comic) {
      final raw = _map(await _call('comicPages', [task]));
      final urls = <String>[];
      for (final row in _list(raw['pages'])) {
        final url = row is Map ? _str(row['url']) : _str(row);
        if (url.startsWith('http')) urls.add(url);
      }
      if (urls.isEmpty) throw HopePluginFailure('该章节没有取到图片');
      return DramaPlaySource(url: 'pics://${urls.join('&&')}');
    }
    final raw = _map(await _call('resolveMedia', [task]));
    return hopeMediaToPlaySource(raw);
  }
}

/// resolveMedia 回包 → 播放源：主 url + variants 备选线路，
/// credentials/referer 透传成请求头。
DramaPlaySource hopeMediaToPlaySource(Map<String, dynamic> media) {
  Map<String, String> headersOf(Map<String, dynamic> row) {
    final headers = <String, String>{};
    final credentials = row['credentials'];
    if (credentials is Map) {
      final ua = (credentials['userAgent'] ?? '').toString();
      final referer = (credentials['referer'] ?? '').toString();
      final cookie = (credentials['cookie'] ?? '').toString();
      // origin 此前被丢：91Porn 模块 credentials 带页面 origin
      // （CDN 认浏览器形请求），丢了与模块探流口径不一致。
      final origin = (credentials['origin'] ?? '').toString();
      if (ua.isNotEmpty) headers['User-Agent'] = ua;
      if (referer.isNotEmpty) headers['Referer'] = referer;
      if (cookie.isNotEmpty) headers['Cookie'] = cookie;
      if (origin.isNotEmpty) headers['Origin'] = origin;
    }
    final referer = (row['referer'] ?? '').toString();
    if (referer.isNotEmpty) headers.putIfAbsent('Referer', () => referer);
    final rawHeaders = row['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((key, value) {
        headers[key.toString()] = value.toString();
      });
    }
    return headers;
  }

  final url = (media['url'] ?? '').toString().trim();
  if (!url.startsWith('http')) {
    throw HopePluginFailure('插件没有返回可播放地址');
  }
  final variants = <DramaPlayVariant>[];
  final seen = <String>{url};
  for (final row in (media['variants'] as List? ?? const [])) {
    if (row is! Map) continue;
    final map = Map<String, dynamic>.from(row);
    final variantUrl = (map['url'] ?? '').toString().trim();
    if (!variantUrl.startsWith('http') || !seen.add(variantUrl)) continue;
    variants.add(
      DramaPlayVariant(
        name: (map['label'] ?? map['quality'] ?? '备选').toString(),
        url: variantUrl,
        headers: headersOf(map),
      ),
    );
  }
  return DramaPlaySource(
    url: url,
    headers: headersOf(media),
    variants: variants,
  );
}

/// Hope host 垫片 JS（node 对照 crypto/zlib 全项验过：sha512/
/// AES-CBC/GCM/HKDF/ECDH-P256/gzip/zlib/parseHtml/URL/fetch
/// 信封/cookie 罐/cache/state）。
const String hopeHostPrelude = r'''
// ---- Hope host 垫片（在 idj 垫片底座上重建 Hopeapp 的 host.*）----
function __hopeArr(v) {
  if (v === null || v === undefined) return [];
  if (typeof v === 'string') return __idjStrToBytes(v);
  if (v instanceof Uint8Array) return Array.prototype.slice.call(v);
  if (Array.isArray(v)) return v.slice();
  if (v && typeof v.length === 'number') return Array.prototype.slice.call(v);
  return __idjStrToBytes(String(v));
}
function __hopeU8(arr) { return new Uint8Array(arr); }
if (typeof atob === 'undefined') {
  var atob = function (s) { return __idjBytesToStr(__idjB64ToBytes(String(s))); };
}
if (typeof btoa === 'undefined') {
  var btoa = function (s) { return __idjBytesToB64(__idjStrToBytes(String(s))); };
}
if (typeof TextEncoder === 'undefined') {
  var TextEncoder = function () {};
  TextEncoder.prototype.encode = function (s) {
    return __hopeU8(__idjStrToBytes(String(s === undefined ? '' : s)));
  };
}
if (typeof TextDecoder === 'undefined') {
  var TextDecoder = function () {};
  TextDecoder.prototype.decode = function (b) {
    return __idjBytesToStr(__hopeArr(b));
  };
}
function __hopeParseUrlParts(url) {
  var m = /^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/
    .exec(String(url));
  if (!m) return null;
  var authority = m[2];
  var at = authority.lastIndexOf('@');
  if (at >= 0) authority = authority.slice(at + 1);
  var hostPort = authority;
  var hostname = authority;
  var port = '';
  var colon = authority.lastIndexOf(':');
  if (colon > 0 && /^\d+$/.test(authority.slice(colon + 1))) {
    hostname = authority.slice(0, colon);
    port = authority.slice(colon + 1);
  }
  return {
    scheme: m[1].toLowerCase(), protocol: m[1].toLowerCase() + ':',
    host: hostPort, hostname: hostname, port: port,
    path: m[3] || '/', pathname: m[3] || '/',
    query: (m[4] || '').slice(1), search: m[4] || '', hash: m[5] || '',
    origin: m[1].toLowerCase() + '://' + hostPort,
  };
}
function __hopeQueryPairs(query) {
  var pairs = [];
  if (!query) return pairs;
  var parts = String(query).split('&');
  for (var i = 0; i < parts.length; i++) {
    if (!parts[i]) continue;
    var eq = parts[i].indexOf('=');
    var k = eq >= 0 ? parts[i].slice(0, eq) : parts[i];
    var v = eq >= 0 ? parts[i].slice(eq + 1) : '';
    try { k = decodeURIComponent(k.replace(/\+/g, ' ')); } catch (e) {}
    try { v = decodeURIComponent(v.replace(/\+/g, ' ')); } catch (e2) {}
    pairs.push([k, v]);
  }
  return pairs;
}
function __hopeSearchParams(query, owner) {
  var pairs = __hopeQueryPairs(query);
  var self = {
    get: function (k) {
      for (var i = 0; i < pairs.length; i++) if (pairs[i][0] === k) return pairs[i][1];
      return null;
    },
    getAll: function (k) {
      var out = [];
      for (var i = 0; i < pairs.length; i++) if (pairs[i][0] === k) out.push(pairs[i][1]);
      return out;
    },
    has: function (k) { return self.get(k) !== null; },
    set: function (k, v) {
      var done = false;
      var next = [];
      for (var i = 0; i < pairs.length; i++) {
        if (pairs[i][0] === k) {
          if (!done) { next.push([k, String(v)]); done = true; }
        } else next.push(pairs[i]);
      }
      if (!done) next.push([k, String(v)]);
      pairs = next; owner._syncSearch();
    },
    append: function (k, v) { pairs.push([k, String(v)]); owner._syncSearch(); },
    delete: function (k) {
      pairs = pairs.filter(function (p) { return p[0] !== k; });
      owner._syncSearch();
    },
    toString: function () {
      return pairs.map(function (p) {
        return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
      }).join('&');
    },
    forEach: function (fn) { pairs.forEach(function (p) { fn(p[1], p[0]); }); },
    entries: function () { return pairs.slice(); },
    keys: function () { return pairs.map(function (p) { return p[0]; }); },
    values: function () { return pairs.map(function (p) { return p[1]; }); },
  };
  self._pairs = function () { return pairs; };
  return self;
}
if (typeof URL === 'undefined') {
  var URL = function (url, base) {
    var resolved = base ? __idjResolveUrl(String(base), String(url)) : String(url);
    var parts = __hopeParseUrlParts(resolved);
    if (!parts) throw new TypeError('Invalid URL: ' + resolved);
    this.protocol = parts.protocol;
    this.host = parts.host;
    this.hostname = parts.hostname;
    this.port = parts.port;
    this.pathname = parts.pathname;
    this.hash = parts.hash;
    this.origin = parts.origin;
    this._query = parts.query;
    var self = this;
    this.searchParams = __hopeSearchParams(parts.query, {
      _syncSearch: function () { self._query = self.searchParams.toString(); },
    });
  };
  Object.defineProperty(URL.prototype, 'search', {
    get: function () { return this._query ? '?' + this._query : ''; },
    set: function (v) {
      this._query = String(v || '').replace(/^\?/, '');
      var self = this;
      this.searchParams = __hopeSearchParams(this._query, {
        _syncSearch: function () { self._query = self.searchParams.toString(); },
      });
    },
  });
  Object.defineProperty(URL.prototype, 'href', {
    get: function () {
      return this.origin + this.pathname +
        (this._query ? '?' + this._query : '') + this.hash;
    },
    set: function (v) { URL.call(this, v); },
  });
  URL.prototype.toString = function () { return this.href; };
  URL.prototype.toJSON = function () { return this.href; };
}
if (typeof URLSearchParams === 'undefined') {
  var URLSearchParams = function (init) {
    var query = '';
    if (typeof init === 'string') query = init.replace(/^\?/, '');
    var params = __hopeSearchParams(query, { _syncSearch: function () {} });
    if (init && typeof init === 'object' && !Array.isArray(init)) {
      Object.keys(init).forEach(function (k) { params.append(k, init[k]); });
    } else if (Array.isArray(init)) {
      init.forEach(function (p) { params.append(p[0], p[1]); });
    }
    return params;
  };
}
// SHA-512（BigInt 实现，QuickJS 支持）。
function __hopeSha512Bytes(input) {
  var K = [
    0x428a2f98d728ae22n,0x7137449123ef65cdn,0xb5c0fbcfec4d3b2fn,0xe9b5dba58189dbbcn,
    0x3956c25bf348b538n,0x59f111f1b605d019n,0x923f82a4af194f9bn,0xab1c5ed5da6d8118n,
    0xd807aa98a3030242n,0x12835b0145706fben,0x243185be4ee4b28cn,0x550c7dc3d5ffb4e2n,
    0x72be5d74f27b896fn,0x80deb1fe3b1696b1n,0x9bdc06a725c71235n,0xc19bf174cf692694n,
    0xe49b69c19ef14ad2n,0xefbe4786384f25e3n,0x0fc19dc68b8cd5b5n,0x240ca1cc77ac9c65n,
    0x2de92c6f592b0275n,0x4a7484aa6ea6e483n,0x5cb0a9dcbd41fbd4n,0x76f988da831153b5n,
    0x983e5152ee66dfabn,0xa831c66d2db43210n,0xb00327c898fb213fn,0xbf597fc7beef0ee4n,
    0xc6e00bf33da88fc2n,0xd5a79147930aa725n,0x06ca6351e003826fn,0x142929670a0e6e70n,
    0x27b70a8546d22ffcn,0x2e1b21385c26c926n,0x4d2c6dfc5ac42aedn,0x53380d139d95b3dfn,
    0x650a73548baf63den,0x766a0abb3c77b2a8n,0x81c2c92e47edaee6n,0x92722c851482353bn,
    0xa2bfe8a14cf10364n,0xa81a664bbc423001n,0xc24b8b70d0f89791n,0xc76c51a30654be30n,
    0xd192e819d6ef5218n,0xd69906245565a910n,0xf40e35855771202an,0x106aa07032bbd1b8n,
    0x19a4c116b8d2d0c8n,0x1e376c085141ab53n,0x2748774cdf8eeb99n,0x34b0bcb5e19b48a8n,
    0x391c0cb3c5c95a63n,0x4ed8aa4ae3418acbn,0x5b9cca4f7763e373n,0x682e6ff3d6b2b8a3n,
    0x748f82ee5defb2fcn,0x78a5636f43172f60n,0x84c87814a1f0ab72n,0x8cc702081a6439ecn,
    0x90befffa23631e28n,0xa4506cebde82bde9n,0xbef9a3f7b2c67915n,0xc67178f2e372532bn,
    0xca273eceea26619cn,0xd186b8c721c0c207n,0xeada7dd6cde0eb1en,0xf57d4f7fee6ed178n,
    0x06f067aa72176fban,0x0a637dc5a2c898a6n,0x113f9804bef90daen,0x1b710b35131c471bn,
    0x28db77f523047d84n,0x32caab7b40c72493n,0x3c9ebe0a15c9bebcn,0x431d67c49c100d4cn,
    0x4cc5d4becb3e42b6n,0x597f299cfc657e2an,0x5fcb6fab3ad6faecn,0x6c44198c4a475817n];
  var H = [0x6a09e667f3bcc908n,0xbb67ae8584caa73bn,0x3c6ef372fe94f82bn,0xa54ff53a5f1d36f1n,0x510e527fade682d1n,0x9b05688c2b3e6c1fn,0x1f83d9abfb41bd6bn,0x5be0cd19137e2179n];
  var M = (1n << 64n) - 1n;
  function rotr(x, n) { return ((x >> BigInt(n)) | (x << BigInt(64 - n))) & M; }
  var bytes = input.slice();
  var bitLen = BigInt(bytes.length) * 8n;
  bytes.push(0x80);
  while (bytes.length % 128 !== 112) bytes.push(0);
  for (var i = 15; i >= 0; i--) {
    bytes.push(Number((bitLen >> BigInt(i * 8)) & 0xffn));
  }
  var w = new Array(80);
  for (var off = 0; off < bytes.length; off += 128) {
    for (var t = 0; t < 16; t++) {
      var v = 0n;
      for (var j = 0; j < 8; j++) v = (v << 8n) | BigInt(bytes[off + t * 8 + j]);
      w[t] = v;
    }
    for (var t2 = 16; t2 < 80; t2++) {
      var s0 = rotr(w[t2 - 15], 1) ^ rotr(w[t2 - 15], 8) ^ (w[t2 - 15] >> 7n);
      var s1 = rotr(w[t2 - 2], 19) ^ rotr(w[t2 - 2], 61) ^ (w[t2 - 2] >> 6n);
      w[t2] = (w[t2 - 16] + s0 + w[t2 - 7] + s1) & M;
    }
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
    for (var t3 = 0; t3 < 80; t3++) {
      var S1 = rotr(e, 14) ^ rotr(e, 18) ^ rotr(e, 41);
      var ch = (e & f) ^ ((~e & M) & g);
      var temp1 = (h + S1 + ch + K[t3] + w[t3]) & M;
      var S0 = rotr(a, 28) ^ rotr(a, 34) ^ rotr(a, 39);
      var maj = (a & b) ^ (a & c) ^ (b & c);
      var temp2 = (S0 + maj) & M;
      h = g; g = f; f = e; e = (d + temp1) & M;
      d = c; c = b; b = a; a = (temp1 + temp2) & M;
    }
    H = [(H[0] + a) & M, (H[1] + b) & M, (H[2] + c) & M, (H[3] + d) & M,
      (H[4] + e) & M, (H[5] + f) & M, (H[6] + g) & M, (H[7] + h) & M];
  }
  var out = [];
  H.forEach(function (v) {
    for (var i2 = 7; i2 >= 0; i2--) out.push(Number((v >> BigInt(i2 * 8)) & 0xffn));
  });
  return out;
}
function __hopeAesCbc(key, iv, data, encrypt) {
  var expanded = __idjAesExpandKey(key);
  var out = [];
  var prev = iv.slice();
  for (var off = 0; off + 16 <= data.length; off += 16) {
    var block = data.slice(off, off + 16);
    if (encrypt) {
      var xored = block.map(function (b, i) { return b ^ prev[i]; });
      var enc = __idjAesCryptBlock(xored, expanded, true);
      out = out.concat(enc);
      prev = enc;
    } else {
      var dec = __idjAesCryptBlock(block, expanded, false)
        .map(function (b, i) { return b ^ prev[i]; });
      out = out.concat(dec);
      prev = block;
    }
  }
  return out;
}
function __hopeAesBlockEncrypt(key, block) {
  return __idjAesCryptBlock(block, __idjAesExpandKey(key), true);
}
function __hopeGhash(h, data) {
  // GF(2^128) 乘法（GCM 约定：位序反转）。
  function toBig(bytes) {
    var v = 0n;
    for (var i = 0; i < 16; i++) v = (v << 8n) | BigInt(bytes[i] || 0);
    return v;
  }
  function mul(x, y) {
    var R = 0xe1000000000000000000000000000000n;
    var z = 0n;
    var v = y;
    for (var i = 0; i < 128; i++) {
      if ((x >> BigInt(127 - i)) & 1n) z ^= v;
      if (v & 1n) v = (v >> 1n) ^ R; else v >>= 1n;
    }
    return z;
  }
  var hBig = toBig(h);
  var y = 0n;
  for (var off = 0; off < data.length; off += 16) {
    var block = data.slice(off, off + 16);
    while (block.length < 16) block.push(0);
    y = mul(y ^ toBig(block), hBig);
  }
  var out = [];
  for (var i2 = 15; i2 >= 0; i2--) out.push(Number((y >> BigInt(i2 * 8)) & 0xffn));
  return out;
}
function __hopeAesGcm(key, iv, data, aad, seal) {
  var h = __hopeAesBlockEncrypt(key, new Array(16).fill(0));
  var j0;
  if (iv.length === 12) {
    j0 = iv.concat([0, 0, 0, 1]);
  } else {
    var lenBlock = new Array(16).fill(0);
    var bits = iv.length * 8;
    for (var i = 0; i < 8; i++) lenBlock[15 - i] = Math.floor(bits / Math.pow(2, i * 8)) % 256;
    j0 = __hopeGhash(h, iv.concat(lenBlock));
  }
  function inc32(block) {
    var out = block.slice();
    var counter = ((out[12] << 24) | (out[13] << 16) | (out[14] << 8) | out[15]) >>> 0;
    counter = (counter + 1) >>> 0;
    out[12] = (counter >>> 24) & 0xff;
    out[13] = (counter >>> 16) & 0xff;
    out[14] = (counter >>> 8) & 0xff;
    out[15] = counter & 0xff;
    return out;
  }
  function crypt(input) {
    var out = [];
    var counter = j0;
    for (var off = 0; off < input.length; off += 16) {
      counter = inc32(counter);
      var stream = __hopeAesBlockEncrypt(key, counter);
      var block = input.slice(off, off + 16);
      for (var j = 0; j < block.length; j++) out.push(block[j] ^ stream[j]);
    }
    return out;
  }
  function tagFor(cipher) {
    var lenBlock = new Array(16).fill(0);
    var aadBits = (aad || []).length * 8;
    var cipherBits = cipher.length * 8;
    for (var i2 = 0; i2 < 8; i2++) {
      lenBlock[7 - i2] = Math.floor(aadBits / Math.pow(2, i2 * 8)) % 256;
      lenBlock[15 - i2] = Math.floor(cipherBits / Math.pow(2, i2 * 8)) % 256;
    }
    var paddedAad = (aad || []).slice();
    while (paddedAad.length % 16) paddedAad.push(0);
    var paddedCipher = cipher.slice();
    while (paddedCipher.length % 16) paddedCipher.push(0);
    var s = __hopeGhash(h, paddedAad.concat(paddedCipher).concat(lenBlock));
    var mask = __hopeAesBlockEncrypt(key, j0);
    return s.map(function (b, idx) { return b ^ mask[idx]; });
  }
  if (seal) {
    var cipher = crypt(data);
    return cipher.concat(tagFor(cipher));
  }
  if (data.length < 16) throw new Error('GCM 密文过短');
  var cipherPart = data.slice(0, data.length - 16);
  var givenTag = data.slice(data.length - 16);
  var expectTag = tagFor(cipherPart);
  for (var t = 0; t < 16; t++) {
    if (givenTag[t] !== expectTag[t]) throw new Error('GCM 校验失败');
  }
  return crypt(cipherPart);
}
function __hopeHkdf(secret, salt, info, length) {
  var prk = __idjHmacBytes('sha256', salt.length ? salt : new Array(32).fill(0), secret);
  var out = [];
  var prev = [];
  var counter = 1;
  while (out.length < length) {
    prev = __idjHmacBytes('sha256', prk, prev.concat(info).concat([counter]));
    out = out.concat(prev);
    counter++;
  }
  return out.slice(0, length);
}
// P-256 ECDH（BigInt 点运算）。
var __hopeP256 = {
  p: BigInt('0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff'),
  a: BigInt('0xffffffff00000001000000000000000000000000fffffffffffffffffffffffc'),
  b: BigInt('0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b'),
  gx: BigInt('0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296'),
  gy: BigInt('0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5'),
  n: BigInt('0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551'),
};
function __hopeModPow(base, exp, mod) {
  var result = 1n;
  var b = ((base % mod) + mod) % mod;
  var e = exp;
  while (e > 0n) {
    if (e & 1n) result = (result * b) % mod;
    b = (b * b) % mod;
    e >>= 1n;
  }
  return result;
}
function __hopePointAdd(p1, p2) {
  var P = __hopeP256.p;
  if (!p1) return p2;
  if (!p2) return p1;
  var lambda;
  if (p1.x === p2.x) {
    if ((p1.y + p2.y) % P === 0n) return null;
    lambda = ((3n * p1.x * p1.x + __hopeP256.a) *
      __hopeModPow(2n * p1.y, P - 2n, P)) % P;
  } else {
    lambda = ((p2.y - p1.y) * __hopeModPow(p2.x - p1.x, P - 2n, P)) % P;
  }
  lambda = ((lambda % P) + P) % P;
  var x = ((lambda * lambda - p1.x - p2.x) % P + P) % P;
  var y = ((lambda * (p1.x - x) - p1.y) % P + P) % P;
  return { x: x, y: y };
}
function __hopePointMul(k, point) {
  var result = null;
  var addend = point;
  var scalar = k;
  while (scalar > 0n) {
    if (scalar & 1n) result = __hopePointAdd(result, addend);
    addend = __hopePointAdd(addend, addend);
    scalar >>= 1n;
  }
  return result;
}
function __hopeBigToBytes(v, length) {
  var out = [];
  for (var i = length - 1; i >= 0; i--) {
    out.push(Number((v >> BigInt(i * 8)) & 0xffn));
  }
  return out;
}
function __hopeBytesToBig(bytes) {
  var v = 0n;
  for (var i = 0; i < bytes.length; i++) v = (v << 8n) | BigInt(bytes[i]);
  return v;
}
// DEFLATE 解压 + 存储块压缩（gzip/zlib 插件用）。
function __hopeInflate(data) {
  var pos = 0;
  var bitBuf = 0;
  var bitCnt = 0;
  function bits(n) {
    while (bitCnt < n) {
      bitBuf |= (data[pos++] || 0) << bitCnt;
      bitCnt += 8;
    }
    var v = bitBuf & ((1 << n) - 1);
    bitBuf >>= n;
    bitCnt -= n;
    return v;
  }
  function huffman(lengths) {
    var maxBits = 0;
    lengths.forEach(function (l) { if (l > maxBits) maxBits = l; });
    var blCount = new Array(maxBits + 1).fill(0);
    lengths.forEach(function (l) { if (l) blCount[l]++; });
    var code = 0;
    var nextCode = new Array(maxBits + 1).fill(0);
    for (var i = 1; i <= maxBits; i++) {
      code = (code + blCount[i - 1]) << 1;
      nextCode[i] = code;
    }
    var table = {};
    lengths.forEach(function (l, symbol) {
      if (l) {
        table[l + ':' + nextCode[l]] = symbol;
        nextCode[l]++;
      }
    });
    return { table: table, maxBits: maxBits };
  }
  function decode(huff) {
    var code = 0;
    for (var len = 1; len <= huff.maxBits; len++) {
      code = (code << 1) | bits(1);
      var symbol = huff.table[len + ':' + code];
      if (symbol !== undefined) return symbol;
    }
    throw new Error('DEFLATE 码表损坏');
  }
  var lengthBase = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
  var lengthExtra = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
  var distBase = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
  var distExtra = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
  var out = [];
  var finalBlock = false;
  while (!finalBlock) {
    finalBlock = bits(1) === 1;
    var type = bits(2);
    if (type === 0) {
      bitBuf = 0; bitCnt = 0;
      var len = data[pos] | (data[pos + 1] << 8);
      pos += 4;
      for (var i = 0; i < len; i++) out.push(data[pos++]);
    } else {
      var litHuff;
      var distHuff;
      if (type === 1) {
        var litLengths = [];
        for (var s = 0; s < 288; s++) {
          litLengths.push(s < 144 ? 8 : s < 256 ? 9 : s < 280 ? 7 : 8);
        }
        litHuff = huffman(litLengths);
        distHuff = huffman(new Array(32).fill(5));
      } else if (type === 2) {
        var hlit = bits(5) + 257;
        var hdist = bits(5) + 1;
        var hclen = bits(4) + 4;
        var order = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
        var codeLengths = new Array(19).fill(0);
        for (var c = 0; c < hclen; c++) codeLengths[order[c]] = bits(3);
        var codeHuff = huffman(codeLengths);
        var lengths = [];
        while (lengths.length < hlit + hdist) {
          var symbol = decode(codeHuff);
          if (symbol < 16) lengths.push(symbol);
          else if (symbol === 16) {
            var repeat = 3 + bits(2);
            var prev = lengths[lengths.length - 1];
            for (var r = 0; r < repeat; r++) lengths.push(prev);
          } else if (symbol === 17) {
            var repeat17 = 3 + bits(3);
            for (var r2 = 0; r2 < repeat17; r2++) lengths.push(0);
          } else {
            var repeat18 = 11 + bits(7);
            for (var r3 = 0; r3 < repeat18; r3++) lengths.push(0);
          }
        }
        litHuff = huffman(lengths.slice(0, hlit));
        distHuff = huffman(lengths.slice(hlit, hlit + hdist));
      } else {
        throw new Error('DEFLATE 块类型无效');
      }
      while (true) {
        var sym = decode(litHuff);
        if (sym < 256) {
          out.push(sym);
        } else if (sym === 256) {
          break;
        } else {
          var idx = sym - 257;
          var length = lengthBase[idx] + bits(lengthExtra[idx]);
          var distSym = decode(distHuff);
          var dist = distBase[distSym] + bits(distExtra[distSym]);
          var start = out.length - dist;
          for (var k = 0; k < length; k++) out.push(out[start + k]);
        }
      }
    }
  }
  return out;
}
function __hopeDeflateStored(data) {
  var out = [];
  var pos = 0;
  do {
    var chunk = data.slice(pos, pos + 65535);
    var isFinal = pos + chunk.length >= data.length;
    out.push(isFinal ? 1 : 0);
    out.push(chunk.length & 0xff, (chunk.length >> 8) & 0xff);
    var nlen = (~chunk.length) & 0xffff;
    out.push(nlen & 0xff, (nlen >> 8) & 0xff);
    out = out.concat(chunk);
    pos += chunk.length;
  } while (pos < data.length);
  return out;
}
function __hopeCrc32(data) {
  var crc = 0xffffffff;
  for (var i = 0; i < data.length; i++) {
    crc ^= data[i];
    for (var j = 0; j < 8; j++) {
      crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1));
    }
  }
  return (crc ^ 0xffffffff) >>> 0;
}
function __hopeAdler32(data) {
  var a = 1;
  var b = 0;
  for (var i = 0; i < data.length; i++) {
    a = (a + data[i]) % 65521;
    b = (b + a) % 65521;
  }
  return ((b << 16) | a) >>> 0;
}
function __hopeGunzip(data) {
  if (data.length < 18 || data[0] !== 0x1f || data[1] !== 0x8b) {
    throw new Error('不是 gzip 数据');
  }
  var flags = data[3];
  var pos = 10;
  if (flags & 4) {
    var xlen = data[pos] | (data[pos + 1] << 8);
    pos += 2 + xlen;
  }
  if (flags & 8) { while (data[pos++] !== 0) {} }
  if (flags & 16) { while (data[pos++] !== 0) {} }
  if (flags & 2) pos += 2;
  return __hopeInflate(data.slice(pos, data.length - 8));
}
function __hopeGzip(data) {
  var body = __hopeDeflateStored(data);
  var crc = __hopeCrc32(data);
  var trailer = [
    crc & 0xff, (crc >> 8) & 0xff, (crc >> 16) & 0xff, (crc >> 24) & 0xff,
    data.length & 0xff, (data.length >> 8) & 0xff,
    (data.length >> 16) & 0xff, (data.length >> 24) & 0xff,
  ];
  return [0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255].concat(body).concat(trailer);
}
function __hopeZlibDecompress(data) {
  return __hopeInflate(data.slice(2, data.length - 4));
}
function __hopeZlibCompress(data) {
  var adler = __hopeAdler32(data);
  return [0x78, 0x01].concat(__hopeDeflateStored(data)).concat([
    (adler >> 24) & 0xff, (adler >> 16) & 0xff,
    (adler >> 8) & 0xff, adler & 0xff,
  ]);
}
// 简易 HTML 解析：{tag, attrs, children:[node|{text}]}。
function __hopeParseHtml(html) {
  var voidTags = { area:1, base:1, br:1, col:1, embed:1, hr:1, img:1,
    input:1, link:1, meta:1, param:1, source:1, track:1, wbr:1 };
  var root = { tag: '#document', attrs: {}, children: [] };
  var stack = [root];
  var text = String(html || '');
  var i = 0;
  function pushText(chunk) {
    if (chunk) {
      stack[stack.length - 1].children.push({
        text: __idjDecodeEntities(chunk),
      });
    }
  }
  while (i < text.length) {
    var lt = text.indexOf('<', i);
    if (lt < 0) { pushText(text.slice(i)); break; }
    if (lt > i) pushText(text.slice(i, lt));
    if (text.slice(lt, lt + 4) === '<!--') {
      var commentEnd = text.indexOf('-->', lt + 4);
      i = commentEnd < 0 ? text.length : commentEnd + 3;
      continue;
    }
    var gt = text.indexOf('>', lt);
    if (gt < 0) { pushText(text.slice(lt)); break; }
    var inside = text.slice(lt + 1, gt);
    i = gt + 1;
    if (inside.charAt(0) === '!' || inside.charAt(0) === '?') continue;
    if (inside.charAt(0) === '/') {
      var closeName = inside.slice(1).trim().toLowerCase().split(/\s/)[0];
      for (var s = stack.length - 1; s > 0; s--) {
        if (stack[s].tag === closeName) { stack.length = s; break; }
      }
      continue;
    }
    var selfClose = /\/\s*$/.test(inside);
    var nameMatch = /^([a-zA-Z][a-zA-Z0-9-]*)/.exec(inside);
    if (!nameMatch) continue;
    var tag = nameMatch[1].toLowerCase();
    var attrs = {};
    var attrText = inside.slice(nameMatch[0].length);
    var attrRe = /([^\s=\/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/g;
    var attrMatch;
    while ((attrMatch = attrRe.exec(attrText)) !== null) {
      var attrName = attrMatch[1].toLowerCase();
      if (attrName === '/') continue;
      attrs[attrName] = __idjDecodeEntities(
        attrMatch[2] !== undefined ? attrMatch[2]
          : attrMatch[3] !== undefined ? attrMatch[3]
          : attrMatch[4] !== undefined ? attrMatch[4] : '');
    }
    var node = { tag: tag, attrs: attrs, children: [] };
    stack[stack.length - 1].children.push(node);
    if (tag === 'script' || tag === 'style') {
      var closeTag = '</' + tag;
      var closeAt = text.toLowerCase().indexOf(closeTag, i);
      var rawText = closeAt < 0 ? text.slice(i) : text.slice(i, closeAt);
      if (rawText) node.children.push({ text: rawText });
      if (closeAt < 0) { i = text.length; }
      else {
        var closeGt = text.indexOf('>', closeAt);
        i = closeGt < 0 ? text.length : closeGt + 1;
      }
      continue;
    }
    if (!selfClose && !voidTags[tag]) stack.push(node);
  }
  return root;
}
function __hopeStateBucket(name) {
  if (!__hopeState[name] || typeof __hopeState[name] !== 'object') {
    __hopeState[name] = {};
  }
  return __hopeState[name];
}
function __hopeFetch(opts) {
  opts = opts || {};
  var url = String(opts.url || '');
  if (!url) throw new Error('host.fetch 缺少 url');
  var headers = {};
  var rawHeaders = opts.headers || {};
  Object.keys(rawHeaders).forEach(function (k) {
    headers[k] = String(rawHeaders[k]);
  });
  var cookies = __hopeStateBucket('__cookies');
  var parts = __hopeParseUrlParts(url);
  var hostname = parts ? parts.hostname : '';
  var hasCookie = Object.keys(headers).some(function (k) {
    return k.toLowerCase() === 'cookie';
  });
  if (!hasCookie && hostname && cookies[hostname]) {
    headers['Cookie'] = cookies[hostname];
  }
  var body = opts.body;
  var request = {
    url: url,
    method: String(opts.method || (body !== undefined && body !== null ? 'POST' : 'GET')),
    headers: headers,
    __hopeEnvelope: 1,
    timeoutMs: opts.timeoutMs || 0,
    limit: opts.limit || 0,
    binary: opts.binary === true,
    followRedirects: opts.followRedirects !== false,
  };
  if (body !== undefined && body !== null) {
    if (typeof body === 'string') request.body = body;
    else request.bodyBase64 = __idjBytesToB64(__hopeArr(body));
  }
  var raw = __idjNative.request(request);
  var envelope;
  try { envelope = JSON.parse(raw); } catch (e) { envelope = null; }
  if (!envelope || envelope.ok !== true) {
    var rawError = (envelope && envelope.error) || '';
    // 原生超限文案是「响应过大」，Hope 模块探流认的是
    // 「数据过大/oversized」（91Porn verifyVideoUrl：Range 被
    // CDN 无视回整包时靠这句判可播）。不映射探流恒假，
    // 登录页 VLK 门下直接死在 CF_CHALLENGE 假错上。
    var fail = new Error(
      (rawError.indexOf('响应过大') >= 0 || rawError.indexOf('数据过大') >= 0)
        ? '数据过大：' + url
        : (rawError || '网络请求失败：' + url));
    fail.code = 'E_NETWORK';
    throw fail;
  }
  var responseHeaders = envelope.headers || {};
  var setCookie = responseHeaders['set-cookie'];
  if (setCookie && hostname) {
    var jar = {};
    String(cookies[hostname] || '').split(';').forEach(function (pair) {
      var eq = pair.indexOf('=');
      if (eq > 0) jar[pair.slice(0, eq).trim()] = pair.slice(eq + 1).trim();
    });
    String(setCookie).split(/,(?=[^;,=]+=)/).forEach(function (cookie) {
      var first = cookie.split(';')[0];
      var eq = first.indexOf('=');
      if (eq > 0) jar[first.slice(0, eq).trim()] = first.slice(eq + 1).trim();
    });
    cookies[hostname] = Object.keys(jar).map(function (k) {
      return k + '=' + jar[k];
    }).join('; ');
  }
  var status = envelope.status || 0;
  var accept = opts.acceptStatus || [];
  if (status >= 400 && opts.anyStatus !== true &&
      accept.indexOf(status) < 0) {
    var httpError = new Error('HTTP ' + status + '：' + url);
    httpError.status = status;
    httpError.body = envelope.body || '';
    httpError.headers = responseHeaders;
    throw httpError;
  }
  return {
    status: status,
    body: opts.binary === true
      ? __hopeU8(__idjB64ToBytes(envelope.bodyBase64 || ''))
      : (envelope.body || ''),
    headers: responseHeaders,
    url: envelope.url || url,
    blocked: envelope.blocked === true,
    oversized: envelope.oversized === true,
  };
}
var host = {
  source: __hopeSource,
  // Hope 原生 ID 形状：dramaId=源:sourceId、chapterId=源:a:b，
  // 插件取流一律 split(':') 切参数（见 Dart 侧 buildHopeTask
  // 注释）；分隔符写错整批插件取不到播放 ID。
  dramaId: function (sourceId) {
    var id = String(sourceId);
    return id.indexOf(__hopeSource + ':') === 0 ? id : __hopeSource + ':' + id;
  },
  chapterId: function () {
    var parts = [__hopeSource];
    for (var i = 0; i < arguments.length; i++) parts.push(String(arguments[i]));
    return parts.join(':');
  },
  settings: function () { return __hopeSettings || {}; },
  fetch: __hopeFetch,
  fetchText: function (opts) {
    if (typeof opts === 'string') opts = { url: opts };
    opts = opts || {};
    var headers = {};
    Object.keys(opts.headers || {}).forEach(function (k) {
      headers[k] = opts.headers[k];
    });
    if (opts.referer) headers['Referer'] = opts.referer;
    if (opts.credentials && opts.credentials.userAgent) {
      headers['User-Agent'] = opts.credentials.userAgent;
    }
    var result = __hopeFetch({
      url: opts.url, method: opts.method, headers: headers,
      body: opts.body, timeoutMs: opts.timeoutMs, limit: opts.limit,
      anyStatus: opts.anyStatus, acceptStatus: opts.acceptStatus,
    });
    return result.body;
  },
  fetchPlaylist: function (opts) {
    opts = opts || {};
    var headers = {};
    if (opts.referer) headers['Referer'] = opts.referer;
    var credentials = opts.credentials || {};
    if (credentials.userAgent) headers['User-Agent'] = credentials.userAgent;
    if (credentials.referer) headers['Referer'] = credentials.referer;
    if (credentials.cookie) headers['Cookie'] = credentials.cookie;
    if (credentials.origin) headers['Origin'] = credentials.origin;
    var result = __hopeFetch({
      url: opts.url, headers: headers, anyStatus: true,
      limit: 8 * 1024 * 1024,
    });
    var durationMs = 0;
    var match;
    var re = /#EXTINF:([0-9.]+)/g;
    while ((match = re.exec(result.body)) !== null) {
      durationMs += Math.round(parseFloat(match[1]) * 1000);
    }
    return { url: result.url, playlist: result.body, durationMs: durationMs };
  },
  reserve: function () { return null; },
  prepareWebMedia: function (media) { return media; },
  finishMedia: function (media) { return media; },
  cacheGet: function (key) {
    var cache = __hopeStateBucket('cache');
    var entry = cache[String(key)];
    if (!entry) return null;
    if (entry.exp && entry.exp < Date.now()) {
      delete cache[String(key)];
      return null;
    }
    return entry.value === undefined ? null : entry.value;
  },
  cacheSet: function (key, value, ttlMs) {
    var cache = __hopeStateBucket('cache');
    cache[String(key)] = {
      value: value,
      exp: ttlMs ? Date.now() + Number(ttlMs) : 0,
    };
  },
  loadState: function (key) {
    var state = __hopeStateBucket('state');
    var value = state[String(key)];
    return value === undefined ? null : value;
  },
  saveState: function (key, value) {
    __hopeStateBucket('state')[String(key)] = value;
  },
  exclusive: function (fn) { return fn(); },
  log: function () {
    var parts = [];
    for (var i = 0; i < arguments.length; i++) parts.push(String(arguments[i]));
    if (typeof print === 'function') print('[hope] ' + parts.join(' '));
  },
  error: function (code, message) {
    var e = new Error(String(message || code || '插件错误'));
    e.code = String(code || 'E_PLUGIN');
    throw e;
  },
  sleep: function (ms) {
    var end = Date.now() + Math.min(Number(ms) || 0, 30000);
    while (Date.now() < end) {}
  },
  utf8Encode: function (text) { return __hopeU8(__idjStrToBytes(String(text))); },
  utf8Decode: function (bytes) { return __idjBytesToStr(__hopeArr(bytes)); },
  hexEncode: function (bytes) { return __idjBytesToHex(__hopeArr(bytes)); },
  hexDecode: function (text) { return __hopeU8(__idjHexToBytes(String(text))); },
  base64Encode: function (bytes) { return __idjBytesToB64(__hopeArr(bytes)); },
  base64Decode: function (text) { return __hopeU8(__idjB64ToBytes(String(text))); },
  randomBytes: function (n) {
    var out = [];
    for (var i = 0; i < Number(n || 0); i++) {
      out.push(Math.floor(Math.random() * 256));
    }
    return __hopeU8(out);
  },
  md5: function (bytes) { return __hopeU8(__idjHashBytes('md5', __hopeArr(bytes))); },
  sha256: function (bytes) {
    return __hopeU8(__idjHashBytes('sha256', __hopeArr(bytes)));
  },
  sha512: function (bytes) { return __hopeU8(__hopeSha512Bytes(__hopeArr(bytes))); },
  aesCbcEncrypt: function (key, iv, data) {
    return __hopeU8(__hopeAesCbc(__hopeArr(key), __hopeArr(iv), __hopeArr(data), true));
  },
  aesCbcDecrypt: function (key, iv, data) {
    return __hopeU8(__hopeAesCbc(__hopeArr(key), __hopeArr(iv), __hopeArr(data), false));
  },
  aesGcmSeal: function (key, iv, data, aad) {
    return __hopeU8(__hopeAesGcm(
      __hopeArr(key), __hopeArr(iv), __hopeArr(data),
      aad ? __hopeArr(aad) : [], true));
  },
  aesGcmOpen: function (key, iv, data, aad) {
    return __hopeU8(__hopeAesGcm(
      __hopeArr(key), __hopeArr(iv), __hopeArr(data),
      aad ? __hopeArr(aad) : [], false));
  },
  hkdfSha256: function (secret, salt, info, length) {
    return __hopeU8(__hopeHkdf(
      __hopeArr(secret), __hopeArr(salt), __hopeArr(info), Number(length)));
  },
  ecdhP256KeyPair: function () {
    var privateBytes = [];
    for (var i = 0; i < 32; i++) privateBytes.push(Math.floor(Math.random() * 256));
    var scalar = __hopeBytesToBig(privateBytes) % (__hopeP256.n - 1n) + 1n;
    var point = __hopePointMul(scalar, { x: __hopeP256.gx, y: __hopeP256.gy });
    return {
      publicKey: __hopeU8([4].concat(
        __hopeBigToBytes(point.x, 32)).concat(__hopeBigToBytes(point.y, 32))),
      privateKey: __hopeU8(__hopeBigToBytes(scalar, 32)),
    };
  },
  ecdhP256: function (privateKey, publicKey) {
    var pub = __hopeArr(publicKey);
    if (pub.length !== 65 || pub[0] !== 4) throw new Error('P-256 公钥格式无效');
    var point = {
      x: __hopeBytesToBig(pub.slice(1, 33)),
      y: __hopeBytesToBig(pub.slice(33, 65)),
    };
    var shared = __hopePointMul(__hopeBytesToBig(__hopeArr(privateKey)), point);
    if (!shared) throw new Error('ECDH 协商失败');
    return __hopeU8(__hopeBigToBytes(shared.x, 32));
  },
  gzip: function (bytes) { return __hopeU8(__hopeGzip(__hopeArr(bytes))); },
  gunzip: function (bytes) { return __hopeU8(__hopeGunzip(__hopeArr(bytes))); },
  zlibCompress: function (bytes) {
    return __hopeU8(__hopeZlibCompress(__hopeArr(bytes)));
  },
  zlibDecompress: function (bytes) {
    return __hopeU8(__hopeZlibDecompress(__hopeArr(bytes)));
  },
  parseHtml: __hopeParseHtml,
  parseUrl: function (url) {
    var parts = __hopeParseUrlParts(url);
    if (!parts) throw new Error('URL 无效：' + url);
    parts.queryParameters = {};
    __hopeQueryPairs(parts.query).forEach(function (pair) {
      if (!parts.queryParameters[pair[0]]) parts.queryParameters[pair[0]] = [];
      parts.queryParameters[pair[0]].push(pair[1]);
    });
    return parts;
  },
  resolveUrl: function (base, rel) {
    return __idjResolveUrl(String(base), String(rel));
  },
  preserveIntegers: function (text) {
    // 大整数保真：16 位以上整数转字符串再 JSON.parse，避免精度丢失。
    var guarded = String(text).replace(
      /([:\[,]\s*)(-?\d{16,})(?=\s*[,}\]])/g, '$1"$2"');
    return JSON.parse(guarded);
  },
  catalogContext: function () { return {}; },
  maxPages: function () { return 50; },
  retries: function () { return 1; },
  isKnown: function () { return false; },
  preferredSite: function () { return ''; },
  reportProgress: function () {},
};
''';
