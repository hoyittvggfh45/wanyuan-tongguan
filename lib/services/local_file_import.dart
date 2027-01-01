import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:path_provider/path_provider.dart';

import '../hiker/haikuo_codec.dart';
import '../hiker/haikuo_program.dart' show HaikuoFormatException;
import '../hiker/haikuo_store.dart';
import 'file_text_picker.dart';
import 'ds_binary_plugin.dart';
import 'vpm_module.dart';
import 'hope_plugin.dart';
import 'js_spider_package.dart';
import 'source_registry.dart';
import 'jar_bridge.dart';
import 'js_shun_runtime.dart';
import 'lx_music_source.dart';

/// 本地文件批量导入：统一入口的服务层（站源管理页“批量导入本地文件”
/// 按钮背后）。一次多选 py/json/html/js，逐个按扩展名 + 内容嗅探
/// 分流到注册表现成的解析器，单个失败不中断整批，最后汇总一次。
///
/// 分区文案与影视区切换弹窗的口径一致（video_page.dart 的
/// videoPagePlayableSites：video/mixed 的 py/jar/js/xbpq/自定义站
/// 与有探索地址的书源进影视区；小说/漫画/听书进阅读区）。这里按
/// 同一组判定复述，不直接引页面文件，避免服务层反向依赖页面；
/// 单测里用 videoPagePlayableSites 对同一批条目做一致性校验，
/// 判定漂移会被测试抓住。
/// 本地批量导入可选扩展名（统一口径，站源管理与切站弹窗共用）：
/// .vpm 是模块包（唱KTV 等），按内容嗅探装进 VpmModuleStore，
/// 不进站源登记表（2026-12-23 用户令「要支持导入格式vpm文件」）。
/// .bin 一并放行：电报/文件管理器常把 .vpm 改名成 .bin
/// （2026-12-23 22:17 用户截图 MusicK-v0.3.46.bin 导入失败），
/// 选完仍按内容验包，不是模块包照样中文报错。
const kLocalImportExtensions = [
  'py',
  'json',
  'html',
  'htm',
  'js',
  'xbpq',
  'zip',
  'jar',
  'vpm',
  'bin',
];

/// 安卓文件选择器按 MIME 筛：.vpm 不在系统 MIME 表里，只给扩展名
/// 会被 file_selector 丢弃、文件灰掉选不中（同 .db 的坑）。补
/// octet-stream（电报/文件管理器给 .vpm 的实际类型）与 zip
/// （.vpm 本体是 zip，部分管理器按 zip 标），选完仍按内容验包，
/// 错文件照样中文报错，不会把错包当模块装上。
const kLocalImportMimeTypes = ['application/octet-stream', 'application/zip'];

String zoneLabelForEntry(SourceEntry entry) {
  final videoKind =
      entry.kind == SourceKind.customMaccms ||
      entry.kind == SourceKind.pyImport ||
      entry.kind == SourceKind.jarImport ||
      entry.kind == SourceKind.jsImport ||
      entry.kind == SourceKind.xbpqImport ||
      (entry.kind == SourceKind.legadoImport &&
          entry.extra['hasExplore'] == true);
  if (videoKind &&
      entry.enabled &&
      (entry.contentType == ContentType.video ||
          entry.contentType == ContentType.mixed)) {
    return '影视区';
  }
  if (isBookSourceEntry(entry)) return '${entry.contentType.label}区';
  // 本地网页、TVBox 配置父条目等：不进任何区，只在站源管理里可见。
  return '站源管理可见';
}

/// 刚导进视频站后，影视区切换弹窗下一次打开时一次性切到导入区，
/// 让用户直接看到新站（读一次即清掉，不影响以后的默认区）。
/// 标记写在 SharedPreferences 里：站源管理页与影视页不在同一栈，
/// 靠内存变量传不过去。
const _openImportZoneOnceKey = 'juhe_site_grid_open_import_zone_once';

Future<void> markSiteGridOpenImportZoneOnce() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(_openImportZoneOnceKey, true);
  } catch (_) {}
}

Future<bool> consumeSiteGridOpenImportZoneOnce() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    final value = preferences.getBool(_openImportZoneOnceKey) ?? false;
    if (value) await preferences.remove(_openImportZoneOnceKey);
    return value;
  } catch (_) {
    return false;
  }
}

/// 单个导入结果的文案：一个站写“站名（分区）”，多个站逗号连起来，
/// 超过 5 个只列前 5 个、后面写“等共 N 个站”。
String describeImportedEntries(List<SourceEntry> entries) {
  if (entries.isEmpty) return '已导入';
  const shownMax = 5;
  final shown = entries
      .take(shownMax)
      .map((e) => '${e.name}（${zoneLabelForEntry(e)}）');
  final tail = entries.length > shownMax ? '等共 ${entries.length} 个站' : '';
  return '已导入 ${entries.length} 个站：${[...shown, if (tail.isNotEmpty) tail].join('、')}';
}

/// JSON 内容嗅探出的种类：三种 JSON 长得不一样，不能只按扩展名分流。
enum LocalJsonKind { legado, tvbox, xbpq, hiker }

/// 海阔小程序规则的特征字段（2026-12-06 加）：这批规则是海阔视界
/// 导出的原生格式，靠 find_rule/col_type/class_name/detail_find_rule
/// 这类字段与 TVBox、XBPQ 区分；url 写成 hiker:// 也算铁证。
/// 只认特征、不认单个键：XBPQ 规则里也偶尔出现 class_name，
/// 单看它会把海阔规则错判进 XBPQ 链（跑出来是空站）。
bool _looksLikeHikerRule(Map map) {
  final url = '${map['url'] ?? ''}'.trim().toLowerCase();
  if (url.startsWith('hiker://')) return true;
  for (final key in const [
    'find_rule',
    'findRule',
    'detail_find_rule',
    'sdetail_find_rule',
    'searchFind',
    'searchfind',
    'col_type',
    'last_chapter_rule',
    'preRule',
    'pre_rule',
  ]) {
    if (map.containsKey(key)) return true;
  }
  // 有名称且分类声明成海阔口径（class_name + class_url 成对）也算。
  final hasName = map.containsKey('title') || map.containsKey('name');
  return hasName &&
      map.containsKey('class_name') &&
      map.containsKey('class_url');
}

/// 按内容嗅探 JSON 种类：Legado 书源认 bookSourceUrl/bookSourceName；
/// TVBox 配置认 sites 数组（或直接是带 api/key 的站点数组）；
/// 海阔小程序规则认 find_rule/col_type/hiker:// 等特征；
/// XBPQ 规则认 base/cateUrl/主页url/分类url/数组等规则字段。
/// 认不出返回 null，调用方按“无法识别”报错，不硬猜。
LocalJsonKind? sniffJsonKind(dynamic decoded) {
  bool hasAnyKey(Map map, List<String> keys) {
    for (final key in keys) {
      if (map.containsKey(key)) return true;
    }
    return false;
  }

  if (decoded is Map) {
    if (hasAnyKey(decoded, ['bookSourceUrl', 'bookSourceName']) ||
        decoded['sourceFormat'] == 'native') {
      return LocalJsonKind.legado;
    }
    // 包一层的 `{code:200, data:[...]}`：种类由 data 里决定。
    final wrapped = decoded['data'];
    if (wrapped is Map || wrapped is List) {
      final inner = sniffJsonKind(wrapped);
      if (inner != null) return inner;
    }
    if (decoded['sites'] is List) return LocalJsonKind.tvbox;
    // hgsrc 源记录（{id, name, base, channels, raw}）与
    // HGhubX 规则（{manifest, code}）：走海阔/HGhubX 导入链。
    if ((decoded['raw'] is String &&
            (decoded['raw'] as String).contains('module.exports')) ||
        (decoded['manifest'] is Map && decoded['code'] is String)) {
      return LocalJsonKind.hiker;
    }
    if (_looksLikeHikerRule(decoded)) return LocalJsonKind.hiker;
    if (hasAnyKey(decoded, [
      'base',
      'host',
      'homeUrl',
      '主页url',
      'cateUrl',
      '分类url',
      'classUrl',
      '数组',
      'listNode',
      'cateNode',
      '搜索url',
      'searchUrl',
      '线路数组',
      'lineNode',
    ])) {
      return LocalJsonKind.xbpq;
    }
    return null;
  }
  if (decoded is List) {
    var sawLegado = false;
    var sawTvbox = false;
    var sawHiker = 0;
    var maps = 0;
    for (final item in decoded) {
      if (item is! Map) continue;
      maps++;
      if (hasAnyKey(item, ['bookSourceUrl', 'bookSourceName']) ||
          item['sourceFormat'] == 'native') {
        sawLegado = true;
      }
      if (hasAnyKey(item, ['api', 'key'])) sawTvbox = true;
      if (_looksLikeHikerRule(item)) sawHiker++;
    }
    if (sawLegado) return LocalJsonKind.legado;
    // 数组里过半是海阔规则就当海阔规则包（单条 TVBox 站点对象
    // 不会被误认：它没有 find_rule/col_type，也没有 class_name 对）。
    if (sawHiker > 0 && sawHiker * 2 >= maps) {
      return LocalJsonKind.hiker;
    }
    if (sawTvbox) return LocalJsonKind.tvbox;
    return null;
  }
  return null;
}

/// 本地文件分流到的解析器。
enum LocalImportKind {
  py,
  js,

  /// 洛雪（LX）音源脚本（.js 形态，给音乐模块解析播放地址，
  /// 不是 JS 蜘蛛站；2026-12-23 用户上传 ikun 音源令适配）。
  lxMusicSource,
  jsonLegado,
  jsonTvbox,
  jsonXbpq,

  /// 海阔小程序规则（JSON 形态；口令走海阔自己那条导入链）。
  jsonHiker,
  html,
}

/// 扩展名 + 内容嗅探分流：.py 走 py 蜘蛛；.js 走 js 蜘蛛；.json 按
/// 内容嗅探三种 JSON；.html/.htm 走本地网页；扩展名不在表里或没有
/// 扩展名时按内容嗅探（{ 或 [ 开头走 JSON，含 class Spider 走 py，
/// 含 <html 走 html）。都认不出抛 StateError，写清文件名与原因，
/// 不硬猜、不静默跳过。
LocalImportKind classifyLocalImportFile(String name, String text) {
  final lowerName = name.toLowerCase();
  final ext = lowerName.contains('.') ? lowerName.split('.').last : '';
  final trimmed = text.trimLeft();
  if (ext == 'py') return LocalImportKind.py;
  // LX 音源先于 JS 蜘蛛认：同为 .js，误登记成站打不开。
  if (looksLikeLxMusicSource(text)) return LocalImportKind.lxMusicSource;
  if (ext == 'js') return LocalImportKind.js;
  if (ext == 'html' || ext == 'htm') return LocalImportKind.html;
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    // 大 JSON 先按特征串嗅探，不整份 jsonDecode：海阔规则包动辄
    // 几 MB，主线程整份解码再解析一遍是导入闪退的一环
    // （2026-12-22 反馈）。特征明确才走捷径，含糊的照旧整份解码。
    if (trimmed.length > 512 * 1024 && !trimmed.contains('bookSourceUrl')) {
      final head = trimmed.length > 65536
          ? trimmed.substring(0, 65536)
          : trimmed;
      if (head.contains('"find_rule"') ||
          head.contains('"detail_find_rule"') ||
          head.contains('hiker://')) {
        return LocalImportKind.jsonHiker;
      }
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      throw StateError('$name：不是有效的 JSON');
    }
    return switch (sniffJsonKind(decoded)) {
      LocalJsonKind.legado => LocalImportKind.jsonLegado,
      LocalJsonKind.tvbox => LocalImportKind.jsonTvbox,
      LocalJsonKind.xbpq => LocalImportKind.jsonXbpq,
      LocalJsonKind.hiker => LocalImportKind.jsonHiker,
      null => throw StateError('$name：JSON 内容无法识别（不是书源、TVBox 配置、XBPQ 规则或海阔规则）'),
    };
  }
  if (text.contains('class Spider') || text.contains('def homeContent')) {
    return LocalImportKind.py;
  }
  if (text.contains('function homeContent')) return LocalImportKind.js;
  if (trimmed.toLowerCase().contains('<html')) {
    return LocalImportKind.html;
  }
  throw StateError('$name：无法识别的文件类型（只认 .py / .js / .json / .html，内容也对不上）');
}

/// 单个文件的导入结果：成功时列出导进来的站（站名 + 分区），
/// 失败时 error 写清原因。
class LocalImportFileResult {
  const LocalImportFileResult({
    required this.fileName,
    required this.ok,
    this.sites = const [],
    this.siteIds = const [],
    this.error = '',
  });

  final String fileName;
  final bool ok;

  /// 成功时导进来的站：站名 + 分区。
  final List<({String name, String zone})> sites;

  /// 成功时导进来的站 id（与 [sites] 同序）：切站弹窗导入流
  /// 靠它重开弹窗时落区定位（site_import_flow.dart）。
  final List<String> siteIds;
  final String error;
}

/// 一批的导入结果：成功几个、失败几个、失败的是哪几个文件与原因、
/// 每个站分到哪个区；成功与失败都写清，不留“没反应”。
class LocalImportBatchResult {
  const LocalImportBatchResult({required this.results});

  final List<LocalImportFileResult> results;

  int get successCount => results.where((r) => r.ok).length;

  int get failureCount => results.where((r) => !r.ok).length;

  bool get hasVideoZoneSite =>
      results.any((r) => r.sites.any((s) => s.zone == '影视区'));

  /// 本批全部新站 id（按文件与登记顺序），供调用方重开切站弹窗
  /// 时落区定位。
  List<String> get importedSiteIds => [
    for (final result in results) ...result.siteIds,
  ];

  /// 汇总行：首行成功/失败数，后面每文件一行。大批量（>30 个）
  /// 只列失败文件，成功逐行列 901 行弹窗没法看也拖慢渲染。
  List<String> get summaryLines {
    final lines = <String>[
      failureCount == 0
          ? '全部导入成功，共 $successCount 个文件'
          : '成功 $successCount 个，失败 $failureCount 个',
    ];
    final shown = results.length > 30
        ? results.where((r) => !r.ok).toList()
        : results;
    for (final result in shown) {
      if (result.ok) {
        final sites = result.sites.map((s) => '${s.name}（${s.zone}）').join('、');
        lines.add('成功：${result.fileName} → $sites');
      } else {
        lines.add('失败：${result.fileName}（${result.error}）');
      }
    }
    return lines;
  }

  String get summaryText => summaryLines.join('\n');
}

/// py 文件夹批量导入的默认绑定路径（2026-12-09 用户令）。
const kDefaultPyFolderPath = '/storage/emulated/0/MYTV/py/';

/// 绑定路径的持久化键：用户改过路径后下次打开预填改过的。
const kPyFolderImportPathKey = 'py_folder_import_path';

/// 从一堆路径里挑 .py（大小写不敏感、跳过隐藏文件），按路径排序
/// 保证每批顺序稳定。纯函数，单测覆盖。
List<String> selectPyFolderPaths(Iterable<String> paths) {
  final selected = [
    for (final path in paths)
      if (path.toLowerCase().endsWith('.py') &&
          !path.split('/').last.startsWith('.'))
        path,
  ]..sort();
  return selected;
}

/// 本地文件批量导入服务：单例，背后是 SourceRegistry.instance。
class LocalFileImportService {
  LocalFileImportService._();

  static final LocalFileImportService instance = LocalFileImportService._();

  /// 批量导入已选到的文件：每个文件各自 try/catch，单个失败不中断
  /// 整批、继续导后面的；最后返回汇总结果（调用方弹一次）。
  /// 读不到字节的文件（error 已记）也照常进汇总，不掀整批。
  /// 这一批里有视频区新站时，写一次“下次打开切换弹窗切导入区”
  /// 标记，让用户导完直接看到新站。
  /// [onProgress] 在每个文件开导前回调一次（下标从 0 起），供
  /// 调用方显示「第 i/N 个：文件名」进度（切站弹窗导入流用；
  /// 站源管理页旧调用不传、行为不变）。
  Future<LocalImportBatchResult> importPickedFiles(
    List<PickedTextFile> files, {
    void Function(int index, int total, String fileName)? onProgress,

    /// 导入入口所在区（2026-12-20 用户两令合并）：内容
    /// 类型明确按实际类型自动分流（影视区导入小说 py 进
    /// 小说区），类型判不出才在哪个区导入就进哪个区。
    /// 不传（站源管理等无区入口）判不出保持 mixed。
    ContentType? forcedContentType,
  }) async {
    final results = <LocalImportFileResult>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      onProgress?.call(i, files.length, file.name);
      try {
        if (file.bytes == null) {
          throw StateError(file.error ?? '读取文件失败');
        }
        // 听书插件包 zip（manifest+registerSource）按内容认，
        // 逐源登记听书区（2026-12-20 ShunSources/ebook）。
        if (looksLikeShunBundle(file.bytes!)) {
          final entries = await SourceRegistry.instance.addShunBundleImport(
            file.bytes!,
          );
          results.add(
            LocalImportFileResult(
              fileName: file.name,
              ok: true,
              sites: [
                for (final entry in entries)
                  (name: entry.name, zone: zoneLabelForEntry(entry)),
              ],
              siteIds: [for (final entry in entries) entry.id],
            ),
          );
          continue;
        }
        // vpm 音乐模块（MusicBox）按内容认、先于文本判型：
        // 装进 VpmModuleStore，装完在插件市场/底栏多媒体组
        // 点开（2026-12-23 用户令适配这种音乐模块）。
        if (looksLikeVpm(file.bytes!)) {
          final info = await VpmModuleStore.instance.installBytes(file.bytes!);
          results.add(
            LocalImportFileResult(
              fileName: file.name,
              ok: true,
              sites: [
                (
                  name: info.name,
                  zone: info.isEngineOnly
                      ? '引擎模块，已加载登记站源，去模块区打开'
                      : '模块，去插件市场或底栏打开',
                ),
              ],
              siteIds: ['vpm_module:${info.id}'],
            ),
          );
          continue;
        }
        // DS 二进制插件 zip（多聚短剧/阅听等）按内容认：装进
        // DsBinaryPluginStore，市场已装列表点打开播放。
        if (looksLikeDsBinaryZip(file.bytes!)) {
          final info = await DsBinaryPluginStore.instance.installBytes(
            file.bytes!,
          );
          results.add(
            LocalImportFileResult(
              fileName: file.name,
              ok: true,
              sites: [(name: info.title, zone: '插件区')],
              siteIds: ['ds_plugin:${info.id}'],
            ),
          );
          continue;
        }
        // Hope 插件包（单站/合包 zip）按内容认，先于文本判型
        // （2026-12-15 用户令直接运行 Hope 插件）。
        if (looksLikeHopeBundle(file.bytes!)) {
          final installed = await SourceRegistry.instance.hopeStore
              .installBytes(file.bytes!);
          results.add(
            LocalImportFileResult(
              fileName: file.name,
              ok: true,
              sites: [
                for (final manifest in installed.installed)
                  (name: manifest.name, zone: '插件区'),
              ],
              siteIds: [
                for (final manifest in installed.installed)
                  'hope_plugin:${manifest.id}',
              ],
            ),
          );
          continue;
        }
        // 本地 .jar：落盘 imported_jars、枚举可实例化 Spider
        // 类逐个登记（此前只认网址导入，本地 jar 文件导不了）。
        if (file.name.toLowerCase().endsWith('.jar')) {
          final entries = await importLocalJarBytes(file.bytes!, file.name);
          results.add(
            LocalImportFileResult(
              fileName: file.name,
              ok: true,
              sites: [
                for (final entry in entries)
                  (name: entry.name, zone: zoneLabelForEntry(entry)),
              ],
              siteIds: [for (final entry in entries) entry.id],
            ),
          );
          continue;
        }
        // zip 整包源（hghubx/hgsrc 源包、海阔规则包）：包内逐条
        // JSON 认源批量登记。此前 zip 只在海阔小程序区能导，
        // 主导入口把 zip 当文本解码必然失败。只认得出
        // HGhubX/hgsrc 源时才走这条，其余 zip 照旧落文本判型
        // 报错，不把 TVBox 配置包误登记成链接条目。
        if (file.bytes!.length > 4 &&
            file.bytes![0] == 0x50 &&
            file.bytes![1] == 0x4B) {
          final zipResult = await _importHghubxZip(file.name, file.bytes!);
          if (zipResult != null) {
            results.add(zipResult);
            continue;
          }
        }
        final text = decodePickedText(file.bytes!);
        final kind = classifyLocalImportFile(file.name, text);
        final base = _fileBase(file.name);
        if (kind == LocalImportKind.lxMusicSource) {
          final info = await LxMusicSourceStore.instance.install(
            text,
            fileName: file.name,
          );
          final sources = info.sources.join('/');
          results.add(
            LocalImportFileResult(
              fileName: file.name,
              ok: true,
              sites: [
                (
                  name: info.name,
                  zone: '洛雪音源${sources.isEmpty ? '' : '（$sources）'}，音乐模块内使用',
                ),
              ],
              siteIds: ['lx_music_source:${info.name}'],
            ),
          );
          continue;
        }
        if (kind == LocalImportKind.jsonHiker) {
          results.add(await _importHikerRule(file.name, text));
          continue;
        }
        final entries = await _importOne(
          kind,
          base,
          file.name,
          text,
          forcedContentType: forcedContentType,
        );
        results.add(
          LocalImportFileResult(
            fileName: file.name,
            ok: true,
            sites: [
              for (final entry in entries)
                (name: entry.name, zone: zoneLabelForEntry(entry)),
            ],
            siteIds: [for (final entry in entries) entry.id],
          ),
        );
      } catch (e) {
        results.add(
          LocalImportFileResult(
            fileName: file.name,
            ok: false,
            error: e.toString(),
          ),
        );
      }
    }
    final batch = LocalImportBatchResult(results: results);
    if (batch.hasVideoZoneSite) {
      await markSiteGridOpenImportZoneOnce();
    }
    return batch;
  }

  /// py 文件夹批量导入（2026-12-09 用户令，站点列表「+」菜单
  /// 「绑定文件夹批量导入」背后）：递归扫描绑定文件夹里的 .py，
  /// 逐个注册站点；同名旧 py 站先删后导（替换不追加）；单个
  /// 失败跳过进汇总报数、不中断整批。文件夹不存在/读不到时
  /// 抛 StateError，文案带权限签名，调用方据此弹全部文件
  /// 访问权限提醒（既有弹窗）。
  /// 扫描绑定文件夹里的 .py 路径（递归、排序），供导入前
  /// 文件列表全选/反选勾选。读不到时抛带权限签名的 StateError。
  Future<List<String>> scanPyFolder(String folderPath) async {
    final dir = Directory(folderPath.trim());
    try {
      if (!await dir.exists()) {
        throw StateError('文件夹不存在或没有全部文件访问权限：${dir.path}');
      }
      final pyPaths = selectPyFolderPaths([
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        ))
          if (entity is File) entity.path,
      ]);
      if (pyPaths.isEmpty) {
        throw StateError('文件夹里没有 .py 文件：${dir.path}');
      }
      return pyPaths;
    } on FileSystemException catch (e) {
      throw StateError('读不到文件夹（没有全部文件访问权限）：${e.message}');
    }
  }

  Future<LocalImportBatchResult> importPyFolder(
    String folderPath, {
    void Function(int index, int total, String fileName)? onProgress,
    ContentType? forcedContentType,
  }) async {
    final pyPaths = await scanPyFolder(folderPath);
    return importPyFiles(
      pyPaths,
      onProgress: onProgress,
      forcedContentType: forcedContentType,
    );
  }

  /// 导入勾选的 .py 文件列表（全选/反选后调用）：同名替换、
  /// 失败跳过报数。
  ///
  /// 12.95 加速：旧链逐个文件读盘→删同名旧站（逐个落盘）→单文件
  /// 导入（再落盘+全站重注册+分类联网提取），901 个文件就是上千
  /// 次全表写盘。现在并行读文件（限并发）、形态先验、整批一次
  /// 登记落盘（[SourceRegistry.addPyImportBatch]），同名同内容
  /// 未变化的直接跳过。
  Future<LocalImportBatchResult> importPyFiles(
    List<String> pyPaths, {
    void Function(int index, int total, String fileName)? onProgress,
    ContentType? forcedContentType,
  }) async {
    final results = List<LocalImportFileResult?>.filled(pyPaths.length, null);
    final items = <PyImportBatchItem>[];
    final itemIndex = <int>[];

    // 并行读文件 + 形态先验（坏文件不许把同名好站顶掉）。
    var cursor = 0;
    Future<void> readWorker() async {
      while (true) {
        final i = cursor++;
        if (i >= pyPaths.length) return;
        final path = pyPaths[i];
        final fileName = path.split('/').last;
        try {
          final bytes = await File(path).readAsBytes();
          final text = decodePickedText(bytes);
          if (classifyLocalImportFile(fileName, text) != LocalImportKind.py ||
              text.trim().isEmpty) {
            throw StateError('不是可用的 py 蜘蛛文件');
          }
          final base = _fileBase(fileName);
          items.add(
            PyImportBatchItem(
              name: base,
              source: text,
              fileBaseName: base,
              contentType: forcedContentType,
            ),
          );
          itemIndex.add(i);
        } catch (e) {
          results[i] = LocalImportFileResult(
            fileName: fileName,
            ok: false,
            error: e.toString(),
          );
        }
      }
    }

    final lanes = pyPaths.length < 8 ? pyPaths.length : 8;
    if (lanes > 0) {
      await Future.wait([for (var i = 0; i < lanes; i++) readWorker()]);
    }
    // 并行读完顺序乱了，按原序排回，汇总与勾选顺序一致。
    final order = List<int>.generate(items.length, (i) => i)
      ..sort((a, b) => itemIndex[a].compareTo(itemIndex[b]));
    final sortedItems = [for (final at in order) items[at]];
    final sortedIndex = [for (final at in order) itemIndex[at]];

    final outcomes = await SourceRegistry.instance.addPyImportBatch(
      sortedItems,
      onProgress: (done, total, name) {
        // 进度按整批文件数报（含读盘失败的），调用方节流刷 UI。
        final failed = results.where((r) => r != null).length;
        onProgress?.call(
          (done + failed - 1).clamp(0, pyPaths.length - 1),
          pyPaths.length,
          name,
        );
      },
    );
    for (var at = 0; at < outcomes.length; at++) {
      final i = sortedIndex[at];
      final fileName = pyPaths[i].split('/').last;
      final outcome = outcomes[at];
      if (outcome.ok) {
        final entry = outcome.entry!;
        results[i] = LocalImportFileResult(
          fileName: fileName,
          ok: true,
          sites: [(name: entry.name, zone: zoneLabelForEntry(entry))],
          siteIds: [entry.id],
        );
      } else {
        results[i] = LocalImportFileResult(
          fileName: fileName,
          ok: false,
          error: outcome.error ?? '导入失败',
        );
      }
    }
    final batch = LocalImportBatchResult(
      results: [
        for (var i = 0; i < pyPaths.length; i++)
          results[i] ??
              LocalImportFileResult(
                fileName: pyPaths[i].split('/').last,
                ok: false,
                error: '导入未完成',
              ),
      ],
    );
    if (batch.hasVideoZoneSite) {
      await markSiteGridOpenImportZoneOnce();
    }
    return batch;
  }

  /// zip 整包源批量登记：包内认得出 HGhubX/hgsrc 源才导入
  /// （逐条落海阔仓库、影视区出现条目），认不出回 null 交回
  /// 文本判型。包内服务端件（server.js/package.json/
  /// tvbox.local.json 等）由 codec 跳过，不登记假站。
  Future<LocalImportFileResult?> _importHghubxZip(
    String fileName,
    List<int> bytes,
  ) async {
    final dropped = <String>[];
    final List<dynamic> programs;
    try {
      programs = HaikuoCodec.parseBytes(
        bytes,
        origin: '文件：$fileName',
        dropped: dropped,
      );
    } on HaikuoFormatException {
      return null;
    }
    final hgCount = programs.where((p) => p.ruleType == 'hghubX').length;
    if (hgCount == 0) return null;
    final result = await HaikuoStore().importBytes(
      bytes,
      origin: '文件：$fileName',
    );
    final imported = [
      ...result.added,
      ...result.updated,
    ].where((p) => p.ruleType == 'hghubX').toList();
    if (imported.isEmpty) {
      throw StateError('压缩包里没有识别到可用的 HGhubX 源');
    }
    return LocalImportFileResult(
      fileName: fileName,
      ok: true,
      sites: [
        for (final program in imported) (name: program.name, zone: '影视区'),
      ],
      siteIds: [for (final program in imported) 'hiker:${program.id}'],
    );
  }

  /// 海阔小程序规则文件（2026-12-06 加）：走海阔自己的导入链——与
  /// 站源管理里的「导入海阔规则」同一条（同名默认替换、规则落海阔
  /// 仓库、影视区插件区出现条目），这里只是把它接进统一的批量导入
  /// 结果口径：分区一律「影视区」，站 id 带 `hiker:` 前缀（与
  /// [hikerSiteIdPrefix] 一致），选站弹窗靠它落区定位。
  Future<LocalImportFileResult> _importHikerRule(
    String fileName,
    String text,
  ) async {
    final result = await HaikuoStore().importText(text, origin: '文件');
    final programs = [...result.added, ...result.updated];
    if (programs.isEmpty) {
      throw StateError('海阔规则文件里没有识别到可用的小程序');
    }
    return LocalImportFileResult(
      fileName: fileName,
      ok: true,
      sites: [
        for (final program in programs) (name: program.name, zone: '影视区'),
      ],
      siteIds: [for (final program in programs) 'hiker:${program.id}'],
    );
  }

  Future<List<SourceEntry>> _importOne(
    LocalImportKind kind,
    String base,
    String fileName,
    String text, {
    ContentType? forcedContentType,
  }) async {
    final registry = SourceRegistry.instance;
    switch (kind) {
      case LocalImportKind.py:
        return [
          await registry.addPyImport(
            base,
            text,
            fileBaseName: base,
            importZone: forcedContentType,
          ),
        ];
      case LocalImportKind.js:
        // dr3 源用自报站名，不拿上传文件名（常是乱码串，且短剧
        // 分区判定靠站名含「短剧」）。
        final analyzed = analyzeJsSpider(text);
        return [
          await registry.addJsImport(
            analyzed.title.isNotEmpty ? analyzed.title : base,
            text,
            importZone: forcedContentType,
          ),
        ];
      case LocalImportKind.jsonLegado:
        return await registry.addLegadoImport(
          text,
          importZone: forcedContentType,
        );
      case LocalImportKind.jsonTvbox:
        final parent = await registry.addLocalTvboxConfig(
          text,
          fileName: fileName,
        );
        // 父条目是配置容器，子站才是可播的站：汇总里父子都列出来，
        // 子站按登记表里 remoteConfigId == 父条目 id 找回。
        final children = [
          for (final entry in registry.custom)
            if (entry.extra['remoteConfigId'] == parent.id) entry,
        ];
        return [parent, ...children];
      case LocalImportKind.jsonXbpq:
        return [
          await registry.addXbpqImport(
            base,
            text,
            importZone: forcedContentType,
          ),
        ];
      case LocalImportKind.jsonHiker:
        // 海阔规则不进登记表（它在海阔仓库里，条目 id 带 hiker: 前缀），
        // 由 importPickedFiles 里的分支直接落账，不走这里。
        throw StateError('海阔规则文件应走海阔导入链，不进站源登记表');
      case LocalImportKind.html:
        return [await registry.addHtmlImport(base, text, fileBaseName: base)];
      case LocalImportKind.lxMusicSource:
        // LX 音源不进站源登记表，由 importPickedFiles 分支落盘。
        throw StateError('洛雪音源脚本应走音源仓，不进站源登记表');
    }
  }

  /// 文件名去目录、去扩展名：'a/b/c.py' → 'c'，作默认站名与
  /// 落盘文件名前缀。
  String _fileBase(String name) {
    final base = name.split('/').last.split('\\').last;
    final dot = base.lastIndexOf('.');
    return dot > 0 ? base.substring(0, dot) : base;
  }
}

/// 本地 .jar 文件导入：字节落盘到应用目录 imported_jars/
/// md5 命名的 .jar（与市场 jar 包同一落盘口径），枚举包内可实例化
/// Spider 类逐个登记成 jar 站。外部打开与批量导入共用。
Future<List<SourceEntry>> importLocalJarBytes(
  List<int> bytes,
  String fileName,
) async {
  if (!JarBridge.supported) {
    throw StateError('jar 桥仅支持 Android，当前平台无法导入 jar 站点');
  }
  final md5 = JarBridge.md5Hex(bytes);
  final directory = await getApplicationSupportDirectory();
  final dir = Directory('${directory.path}/imported_jars');
  if (!await dir.exists()) await dir.create(recursive: true);
  final target = File('${dir.path}/$md5.jar');
  if (!await target.exists()) {
    await target.writeAsBytes(bytes);
  }
  final classes = await JarBridge.enumerate(target.path);
  final instantiable = [
    for (final candidate in classes)
      if (candidate.instantiable) candidate,
  ];
  if (instantiable.isEmpty) {
    throw StateError('jar 里没有可实例化的 Spider 类，无法登记站点');
  }
  final entries = <SourceEntry>[];
  for (final candidate in instantiable) {
    entries.add(
      await SourceRegistry.instance.addJarImportFromFile(
        candidate.simpleName,
        target.path,
        candidate.className,
        md5,
        '',
        configId: 'local_$md5',
      ),
    );
  }
  return entries;
}
