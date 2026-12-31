import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';

import '../actress/actress_db_import.dart';
import '../actress/actress_db_source.dart';
import '../actress/import_job_service.dart';
import 'enc_plugin_store.dart';
import 'file_text_picker.dart';
import 'hope_plugin.dart';
import 'idj_plugin_store.dart';
import 'local_file_import.dart';
import 'site_category.dart';
import 'site_recycle_bin.dart';
import 'site_library.dart';
import 'vpm_module.dart';
import 'source_registry.dart';
import 'sql_text_stream.dart' show importFailureZh;

/// 外部打开导入分流（导入核查第二卷）：用户在电报/文件管理器里
/// 点开站源文件、选本 App 打开时，原生层（ExternalIntakePlugin，
/// 通道 fqapp/external_intake）保留原始文件名把文件交到这里。
/// 本服务只做一件事——**分流**：按扩展名＋文件头把文件送进现行
/// 各条导入链落账，不新造第二套账：
/// - 文本类（py/js/json/html/xbpq…）→ [LocalFileImportService]
///   （与站源管理页批量导入同一条链：判型、登记、汇总同口径）；
/// - .idjplugin → 登记表持有的 [IdjPluginStore.installBundleBytes]
///   （与插件区本地安装同一条链）；
/// - .sql/.db/.gz（或文件头就是 SQLite/gzip）→ 统一导入分发
///   [UnifiedImportDispatch]，由 [ImportJobService] 驱动（与
///   数据库管理页「选其他文件」同一条链：认库＋分段导入）；
/// - 本地 .jar → 落盘 imported_jars、枚举 Spider 类逐个登记
///   （importLocalJarBytes，与批量导入同一条链）；
/// - 文本链认不出的内容 → 保留原名＋中文报错（importFailureZh
///   清洗），不改名、不露英文原文。
///
/// py 站点特例（2026-12-16 用户令「py文件外部分享打开 自动打开
/// 该py站点并在站点列表置顶」）：外部打开/分享进来的 py 导入
/// 成功后，该站置顶到站点列表最前（摘同名隐藏、移出回收站），
/// 结果带 openSiteId/openSiteName，呈现层直接打开该站浏览页，
/// 不再只弹「导入完成」等用户自己去站点列表里找。
///
/// vpm 模块特例（2026-12-23 用户令「vpm要外部分享打开」）：
/// 外部点开/分享进来的 .vpm 装完，结果带
/// openVpmModuleId/openVpmModuleName，呈现层直接切顶部核心
/// 模块区内嵌打开该模块（不跳转页面），不再只弹「已安装」
/// 让用户自己去市场/底栏找。其余格式保持原口径（结果框告知）。

/// 外部文件分流到的现行导入链。
enum ExternalIntakeRoute {
  /// 文本类：走批量导入链按扩展名＋内容嗅探判型落账。
  text,

  /// .idjplugin 插件包：走插件商店安装链。
  idjPlugin,

  /// .webox.enc 插件包：走 enc 插件店安装登记。
  encPlugin,

  /// Hope 插件包（单站 zip / 133 合包 zip）：走 Hope 插件仓
  /// 安装登记（2026-12-15 用户令直接运行 Hope 插件）。
  hopePlugin,

  /// vpm 模块包：走 VpmModuleStore 安装，装完直接切顶部
  /// 核心模块区内嵌打开（2026-12-23 用户令外部分享打开）。
  vpmModule,

  /// 数据库文件：走统一导入认库分发链。
  library,

  /// 本地 .jar：落盘枚举登记（importLocalJarBytes）。
  localJar,
}

/// 分流判定（纯函数，单测钉住）：先看扩展名——idjplugin、jar、
/// sql/db/gz 各归其路；扩展名不在表里时再看文件头，SQLite 魔数
/// 或 gzip 魔数直接归数据库链（改了后缀的库文件也能进对路）；
/// 其余一律交文本链判型（文本链自己有内容嗅探与中文报错）。
ExternalIntakeRoute routeExternalIntakeFile(
  String name, {
  List<int> head = const [],
}) {
  final lowerName = name.toLowerCase();
  final ext = lowerName.contains('.') ? lowerName.split('.').last : '';
  if (ext == 'vpm') return ExternalIntakeRoute.vpmModule;
  if (ext == 'idjplugin') return ExternalIntakeRoute.idjPlugin;
  if (looksLikeEncPlugin(lowerName, head)) {
    return ExternalIntakeRoute.encPlugin;
  }
  if (ext == 'jar') return ExternalIntakeRoute.localJar;
  if (ext == 'sql' || ext == 'db' || ext == 'gz') {
    return ExternalIntakeRoute.library;
  }
  if (_looksLikeLibraryBytes(head)) return ExternalIntakeRoute.library;
  return ExternalIntakeRoute.text;
}

/// 文件头是不是数据库链的东西：gzip 魔数 1F 8B（.sql.gz/.db.gz
/// 改名或无后缀时靠它认），或 SQLite 文件头「SQLite format 3」。
bool _looksLikeLibraryBytes(List<int> head) {
  if (head.length >= 2 && head[0] == 0x1f && head[1] == 0x8b) return true;
  if (head.length >= 15) {
    final magic = String.fromCharCodes(head.take(15));
    if (magic == 'SQLite format 3') return true;
  }
  return false;
}

/// 一次外部文件导入的结果：成功与否＋一句中文汇总（带原文件名
/// 的语境由呈现层补，message 本身只说导成了什么/为什么没成）。
class ExternalIntakeResult {
  const ExternalIntakeResult({
    required this.fileName,
    required this.ok,
    required this.message,
    this.siteIds = const [],
    this.openSiteId,
    this.openSiteName,
    this.openVpmModuleId,
    this.openVpmModuleName,
  });

  final String fileName;
  final bool ok;
  final String message;

  /// 文本链成功时新登记的站 id（其余链为空）。
  final List<String> siteIds;

  /// 导入成功后要自动打开的站（外部 py 站专用）：非空时呈现层
  /// 直接进该站浏览页、不弹结果框；其余格式恒为 null。
  final String? openSiteId;

  /// [openSiteId] 的站名（浏览页标题）。
  final String? openSiteName;

  /// 是不是「导入完直接打开该站」的结果（呈现层分流判定）。
  bool get shouldAutoOpenSite =>
      ok && openSiteId != null && openSiteId!.isNotEmpty;

  /// 导入成功后要自动打开的 vpm 模块（外部 .vpm 专用）：
  /// 非空时呈现层切顶部核心模块区内嵌打开、不弹结果框；
  /// 其余格式恒为 null。
  final String? openVpmModuleId;

  /// [openVpmModuleId] 的模块名（核心模块区切换钮标题）。
  final String? openVpmModuleName;

  /// 是不是「装完直接打开该 vpm 模块」的结果。
  bool get shouldAutoOpenVpmModule =>
      ok && openVpmModuleId != null && openVpmModuleId!.isNotEmpty;
}

/// 原生接收通道：待处理文件的推送（onExternalFile）与启动兜底
/// 取（takePendingFile）。非安卓环境没有原生侧，取为空、推送
/// 永不触发，整条外部打开链自然静默（桌面版无此入口）。
class ExternalFileIntakeChannel {
  ExternalFileIntakeChannel._();

  static const MethodChannel _channel = MethodChannel('fqapp/external_intake');

  /// 注册原生推送回调：App 运行中点开文件、原生拷好后推一次
  /// {name, path, ownedCopy, error?}。
  static void setPushHandler(
    void Function(Map<String, dynamic> payload) handler,
  ) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onExternalFile') {
        final payload = _asStringKeyedMap(call.arguments);
        if (payload != null) handler(payload);
      }
    });
  }

  /// 启动兜底取：冷启动的推送可能赶在回调注册之前，待处理项
  /// 在原生侧留着，启动后主动取一次。取回的项不自动清除——
  /// 处理完由 [clearPendingFile] 清，去重口径收在呈现层一处。
  static Future<Map<String, dynamic>?> takePendingFile() async {
    try {
      return _asStringKeyedMap(
        await _channel.invokeMethod<dynamic>('takePendingFile'),
      );
    } catch (_) {
      return null;
    }
  }

  /// 处理完清掉原生侧待处理项（连带删我们拷的临时副本；
  /// file URI 的原文件原生侧不会删）。带 [path] 只清那一份
  /// （多文件分享队列里还有别的）；不带清队首（旧口径）。
  static Future<void> clearPendingFile({String? path}) async {
    try {
      await _channel.invokeMethod<void>('clearPendingFile', {'path': ?path});
    } catch (_) {}
  }

  static Map<String, dynamic>? _asStringKeyedMap(dynamic raw) {
    if (raw is Map) {
      return raw.map((key, value) => MapEntry(key.toString(), value));
    }
    return null;
  }
}

/// 外部文件导入服务：单例，把一个（原名＋本地路径）分流落账。
class ExternalFileIntakeService {
  ExternalFileIntakeService._();

  static final ExternalFileIntakeService instance =
      ExternalFileIntakeService._();

  /// 导入一个外部打开送进来的文件。任何失败都收成中文结果
  /// 返回，不抛给呈现层——呈现层只负责把结果给用户看。
  Future<ExternalIntakeResult> importFile({
    required String name,
    required String path,
  }) async {
    final List<int> bytes;
    try {
      bytes = await File(path).readAsBytes();
    } catch (e) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: '读取文件失败：${importFailureZh(e)}',
      );
    }
    final head = bytes.length > 512 ? bytes.sublist(0, 512) : bytes;
    // vpm 音乐模块/Hope 包按内容认（zip 里 manifest.json），
    // 扩展名随便改也能进对路；认不出才走原分流。
    final route = looksLikeVpm(bytes)
        ? ExternalIntakeRoute.vpmModule
        : looksLikeHopeBundle(bytes)
        ? ExternalIntakeRoute.hopePlugin
        : routeExternalIntakeFile(name, head: head);
    return switch (route) {
      ExternalIntakeRoute.text => await _importText(name, bytes),
      ExternalIntakeRoute.idjPlugin => await _importIdjPlugin(name, bytes),
      ExternalIntakeRoute.encPlugin => await _importEncPlugin(name, bytes),
      ExternalIntakeRoute.hopePlugin => await _importHopePlugin(name, bytes),
      ExternalIntakeRoute.vpmModule => await _importVpmModule(name, bytes),
      ExternalIntakeRoute.library => await _importLibrary(name, path),
      ExternalIntakeRoute.localJar => await _importLocalJar(name, bytes),
    };
  }

  /// 本地 jar：与批量导入同一条落盘枚举登记链。
  Future<ExternalIntakeResult> _importLocalJar(
    String name,
    List<int> bytes,
  ) async {
    try {
      final entries = await importLocalJarBytes(bytes, name);
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message:
            '已导入 ${entries.length} 个 jar 站：'
            '${entries.map((e) => e.name).take(5).join('、')}'
            '${entries.length > 5 ? '等' : ''}',
        siteIds: [for (final entry in entries) entry.id],
      );
    } catch (e) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: importFailureZh(e),
      );
    }
  }

  /// 文本链：与站源管理页批量导入同一条——单文件成一批，
  /// 判型/登记/失败口径全复用，结果取批里唯一一条。
  /// py 站导入成功后置顶＋回传自动打开目标（见文件头特例）；
  /// 判型先在这里认一次只为分清是不是 py，认不出不拦——导入链
  /// 自己会给出中文失败结果。
  Future<ExternalIntakeResult> _importText(String name, List<int> bytes) async {
    var isPy = false;
    String? pyText;
    try {
      final text = decodePickedText(bytes);
      isPy = classifyLocalImportFile(name, text) == LocalImportKind.py;
      if (isPy) pyText = text;
    } catch (_) {}
    if (isPy && pyText != null) {
      // 同名同内容已导过：不重复登记堆重复站，直接置顶打开
      // 已有那站（内容哈希口径与 addPyImport 落盘一致：trim 后
      // sha256）。内容变了才走下面正常导入登记新站。
      final registry = SourceRegistry.instance;
      await registry.load();
      final base = _fileBase(name);
      final hash = sha256.convert(utf8.encode(pyText.trim())).toString();
      SourceEntry? existing;
      for (final entry in registry.custom) {
        if (entry.kind == SourceKind.pyImport &&
            entry.name == base &&
            entry.extra['contentHash'] == hash) {
          existing = entry;
        }
      }
      if (existing != null) {
        await SiteGridLayoutStore.pinSitesToTop([existing.id]);
        await SiteRecycleBin.instance.restore([existing.id]);
        return ExternalIntakeResult(
          fileName: name,
          ok: true,
          message: '已置顶：${existing.name}',
          siteIds: [existing.id],
          openSiteId: existing.id,
          openSiteName: existing.name,
        );
      }
    }
    final batch = await LocalFileImportService.instance.importPickedFiles([
      (name: name, bytes: bytes, error: null),
    ]);
    final result = batch.results.single;
    if (!result.ok) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: importFailureZh(result.error),
      );
    }
    final sites = result.sites.map((s) => '${s.name}（${s.zone}）').join('、');
    if (isPy && result.siteIds.isNotEmpty) {
      // 置顶到站点列表最前；同 id 若曾被卸载进回收站/同名隐藏，
      // 一并恢复显示——刚外部打开的站必须在列表顶上看得见。
      await SiteGridLayoutStore.pinSitesToTop(result.siteIds);
      await SiteRecycleBin.instance.restore(result.siteIds);
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message: sites.isEmpty ? '已导入并置顶' : '已导入并置顶：$sites',
        siteIds: result.siteIds,
        openSiteId: result.siteIds.first,
        openSiteName: result.sites.isEmpty ? name : result.sites.first.name,
      );
    }
    return ExternalIntakeResult(
      fileName: name,
      ok: true,
      message: sites.isEmpty ? '已导入' : '已导入：$sites',
      siteIds: result.siteIds,
    );
  }

  /// 插件链：与插件区本地安装同一条（登记表持有的商店实例，
  /// 装后通知登记侧对账的接线在商店静态回调上，各实例共用）。
  Future<ExternalIntakeResult> _importIdjPlugin(
    String name,
    List<int> bytes,
  ) async {
    try {
      final installed = await SourceRegistry.instance.idjStore
          .installBundleBytes(bytes);
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message: '已安装插件「${installed.entry.name}」',
      );
    } catch (e) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: idjPluginUserErrorText(e, '安装失败，请稍后重试'),
      );
    }
  }

  Future<ExternalIntakeResult> _importHopePlugin(
    String name,
    List<int> bytes,
  ) async {
    try {
      final result = await SourceRegistry.instance.hopeStore.installBytes(
        bytes,
      );
      final names = result.installed.map((m) => m.name).join('、');
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message:
            '已安装 ${result.installed.length} 个 Hope 插件站'
            '${result.skipped > 0 ? '（${result.skipped} 个试加载失败已跳过）' : ''}'
            '：$names',
        siteIds: [
          for (final manifest in result.installed) 'hope_plugin:${manifest.id}',
        ],
      );
    } catch (e) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: e is HopePluginFailure ? e.message : 'Hope 插件安装失败',
      );
    }
  }

  Future<ExternalIntakeResult> _importVpmModule(
    String name,
    List<int> bytes,
  ) async {
    try {
      final info = await VpmModuleStore.instance.installBytes(bytes);
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message: info.isEngineOnly
            ? '已安装引擎模块「${info.name}」，已加载登记站源'
            : '已安装模块「${info.name}」并打开',
        siteIds: ['vpm_module:${info.id}'],
        openVpmModuleId: info.id,
        openVpmModuleName: info.name,
      );
    } catch (e) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: e is FormatException ? e.message : '模块安装失败',
      );
    }
  }

  Future<ExternalIntakeResult> _importEncPlugin(
    String name,
    List<int> bytes,
  ) async {
    try {
      final info = await EncPluginStore.instance.installBytes(
        bytes,
        name: name.replaceAll(RegExp(r'\.webox\.enc$|\.enc$'), ''),
      );
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message: '已安装 enc 插件「${info.name}」',
      );
    } catch (e) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: e is FormatException ? e.message : 'enc 插件安装失败',
      );
    }
  }

  /// 数据库链：与数据库管理页「选其他文件」同一条——统一分发
  /// 认库＋分段导入，由导入任务服务驱动（切后台照常跑完）；
  /// 这里等它落终局后取统一口汇总行。这里的 path 是原生层备
  /// 好的本地副本（content 拷贝或 file 原路径），分发只读不删，
  /// 临时副本的清理在原生侧 clearPendingFile 时做。
  Future<ExternalIntakeResult> _importLibrary(String name, String path) async {
    final job = ImportJobService.instance;
    if (job.isRunning) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: '数据库正在导入中，请等当前导入完成后再打开这个文件',
      );
    }
    final dispatch = UnifiedImportDispatch(
      source: ActressDbSource.instance,
      importService: ActressDbImportService(source: ActressDbSource.instance),
      siteLibrary: SiteLibraryService.instance,
    );
    final started = await job.start(
      sourceName: name,
      runner: (onProgress, isCancelled) => dispatch.run(
        path: path,
        sourceName: name,
        deleteAfter: false,
        onProgress: onProgress,
        isCancelled: isCancelled,
      ),
    );
    if (!started) {
      return ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: '数据库正在导入中，请等当前导入完成后再打开这个文件',
      );
    }
    final state = job.state.value;
    if (state.phase == ImportJobPhase.succeeded) {
      // 外部 .db 入口留壳（批1）：过渡期壳内演员库保留，
      // 导入照走共用导入槽不断档；演员库插件未装时提示
      // 去市场安装（插件上架后装显页签，库原地共用）。
      var message = state.message ?? '数据库导入成功';
      try {
        final installed = await VpmModuleStore.instance.installed();
        if (!installed.containsKey(kActressModuleId)) {
          message = '$message\n演员库插件未安装，可到插件市场安装「🔞演员库」';
        }
      } catch (_) {}
      return ExternalIntakeResult(
        fileName: name,
        ok: true,
        message: message,
      );
    }
    return ExternalIntakeResult(
      fileName: name,
      ok: false,
      message: state.error ?? '数据库导入失败',
    );
  }

  /// 文件名去目录、去扩展名（与本地导入链默认站名同口径）：
  /// 同名同内容复用判定按这个名字对登记表。
  String _fileBase(String name) {
    final base = name.split('/').last.split('\\').last;
    final dot = base.lastIndexOf('.');
    return dot > 0 ? base.substring(0, dot) : base;
  }
}
