import 'dart:async';

import 'package:flutter/material.dart';

import '../actress/all_files_access_prompt.dart';
import '../actress/import_job_service.dart';
import '../services/file_text_picker.dart';
import '../services/import_failure_record.dart';
import '../services/live_sources.dart';
import '../services/local_file_import.dart';
import '../services/builtin_site_modules.dart';
import '../services/site_library.dart';
import '../services/js_interface_install.dart';
import '../services/source_detect_runner.dart';
import '../services/source_registry.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/site_import_flow.dart';
import 'builtin_site_modules_page.dart';
import 'local_html_viewer_page.dart';
import 'site_browse_page.dart';
import 'source_detect_page.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import '../widgets/xp/xp_window_kit.dart';

/// 站源管理「添加」失败提示：接口链抛的中文原因直接给，别让
/// `FormatException: ` / `Bad state: ` 这种英文壳挡在前面。
String plainAddSourceError(Object error) {
  final text = error.toString().trim();
  return text
      .replaceFirst(RegExp(r'^(Bad state|FormatException|Exception): '), '')
      .trim();
}

/// 站源管理的一级技术分组：按技术分，空组也保留（页里显示“暂无…”）。
/// 预置内置站（extra['builtin'] == true）不在此表里，页里另起 jar 内置组；
/// 混合技术组不按类型再拆组，行内类型标区分。
List<({String title, String emptyTitle, List<SourceEntry> entries})>
managementTechGroups(List<SourceEntry> custom) {
  // 音乐全删：存量音乐站不在站源管理露脸（登记行另有启动清理）。
  final own = custom
      .where(
        (e) => e.extra['builtin'] != true && e.contentType != ContentType.music,
      )
      .toList();
  List<SourceEntry> byKind(SourceKind kind) =>
      own.where((e) => e.kind == kind).toList();
  List<SourceEntry> jsonSources() => own
      .where(
        (e) =>
            e.kind == SourceKind.customMaccms ||
            e.kind == SourceKind.remoteJson,
      )
      .toList();
  return [
    (title: 'JSON 网页源', emptyTitle: '暂无 JSON 网页源', entries: jsonSources()),
    (
      title: 'JS 内容源',
      emptyTitle: '暂无 JS 内容源',
      entries: byKind(SourceKind.jsImport),
    ),
    (
      title: 'Python 内容源',
      emptyTitle: '暂无 Python 内容源',
      entries: byKind(SourceKind.pyImport),
    ),
    (
      title: 'Jar 内容源',
      emptyTitle: '暂无 Jar 内容源',
      entries: byKind(SourceKind.jarImport),
    ),
    (
      title: 'XBPQ',
      emptyTitle: '暂无 XBPQ 规则',
      entries: byKind(SourceKind.xbpqImport),
    ),
    (
      title: '本地网页',
      emptyTitle: '暂无本地网页',
      entries: byKind(SourceKind.htmlImport),
    ),
    (
      title: '阅读书源',
      emptyTitle: '暂无阅读书源',
      entries: byKind(SourceKind.legadoImport),
    ),
    // 站点 zip 插件（2026-12-15 用户报「没有入口」）：Hope 单站/合包
    // zip 装好的站此前不在任何技术组里，管理页看不见也卸不掉。
    (
      title: '站点 zip 插件',
      emptyTitle: '暂无站点 zip 插件，点上方「导入站点 zip 插件」选 zip 包安装',
      entries: own
          .where(
            (e) =>
                e.kind == SourceKind.hopePlugin ||
                e.kind == SourceKind.idjPlugin ||
                e.kind == SourceKind.wasmPlugin,
          )
          .toList(),
    ),
  ];
}

/// 导入/添加弹窗里的输入框：深紫半透明底 + 白字 + 提示字白 55% + 可见描边。
InputDecoration _moyiDialogField({
  required String labelText,
  String? hintText,
}) => InputDecoration(
  labelText: labelText,
  hintText: hintText,
  border: OutlineInputBorder(
    borderSide: BorderSide(color: XpPalette.panelBorder),
  ),
  enabledBorder: OutlineInputBorder(
    borderSide: BorderSide(color: XpPalette.panelBorder),
  ),
  focusedBorder: OutlineInputBorder(
    borderSide: BorderSide(color: XpPalette.frameBlue),
  ),
);

class SourceManagementPage extends StatefulWidget {
  const SourceManagementPage({super.key});

  @override
  State<SourceManagementPage> createState() => _SourceManagementPageState();
}

class _SourceManagementPageState extends State<SourceManagementPage> {
  bool _loading = true;
  final Set<String> _collapsedSections = {};
  final Map<String, String?> _checkResults = {};
  final Set<String> _checking = {};
  int? _liveChannelCount;

  /// 最近一次导入/装库失败的落盘记录（2026-11-29 失败可见
  /// 化批）：进页读、页顶展示，重启后仍在——用户截图即可
  /// 报障，不再依赖翻日志文件。
  ImportFailureRecord? _lastFailure;

  ImportJobService get _jobService => ImportJobService.instance;
  ImportJobPhase _lastJobPhase = ImportJobPhase.idle;

  @override
  void initState() {
    super.initState();
    _jobService.state.addListener(_onJobState);
    _lastJobPhase = _jobService.state.value.phase;
    _jobService.ensureStartupChecked();
    unawaited(_loadInitial());
    unawaited(_loadLiveChannelCount());
  }

  @override
  void dispose() {
    _jobService.state.removeListener(_onJobState);
    super.dispose();
  }

  /// 进页先按登记表＋失败记录出首屏（不挡在装载上），随后补
  /// 装一程（2026-11-29 复盘）：冷启那程若没装上，本页不再
  /// 拿冷内存状态整场假空——补装完对账并刷新，名单与计数
  /// 随之变准。
  Future<void> _loadInitial() async {
    await SourceRegistry.instance.load();
    _lastFailure = await ImportFailureStore.read();
    if (mounted) setState(() => _loading = false);
    await SiteLibraryService.instance.ensureLoadedForRead();
    await SourceRegistry.instance.syncSqlSites();
    await _refresh();
  }

  /// 统一导入任务状态变化：跑完（成功）后重对账＋刷新本页，
  /// 与数据库管理页同款订阅法；任务本体在服务里，离开本页
  /// 照常跑。
  void _onJobState() {
    if (!mounted) return;
    final state = _jobService.state.value;
    final phase = state.phase;
    final wasRunning = _lastJobPhase == ImportJobPhase.running;
    if (phase == ImportJobPhase.succeeded && wasRunning) {
      unawaited(_afterImportSucceeded());
    }
    if (phase == ImportJobPhase.failed &&
        wasRunning &&
        (isAllFilesAccessDeniedText(state.error) ||
            isAllFilesAccessDeniedText(state.detailError))) {
      unawaited(
        AllFilesAccessPromptCoordinator.instance.maybeShow(
          context,
          scene: AllFilesAccessPromptScene.databaseImport,
        ),
      );
    }
    _lastJobPhase = phase;
    setState(() {});
  }

  Future<void> _afterImportSucceeded() async {
    await SourceRegistry.instance.syncSqlSites();
    await _refresh();
  }

  /// 欲火直播内置频道表的条数：只作展示，读不到就只显示直播源个数。
  Future<void> _loadLiveChannelCount() async {
    try {
      final source = LiveSources.byId('yuhuo_live');
      if (source == null) return;
      final channels = await LiveSources.loadBuiltinListChannels(source);
      if (!mounted) return;
      setState(() => _liveChannelCount = channels.length);
    } catch (_) {
      // 读不到频道表不影响站源管理，静默只显示源个数。
    }
  }

  Future<void> _refresh() async {
    await SourceRegistry.instance.load();
    _lastFailure = await ImportFailureStore.read();
    if (mounted) setState(() {});
  }

  Future<void> _check(String siteId) async {
    if (_checking.contains(siteId)) return;
    setState(() {
      _checking.add(siteId);
      _checkResults.remove(siteId);
    });
    final error = await SourceRegistry.instance.checkSite(siteId);
    if (!mounted) return;
    setState(() {
      _checking.remove(siteId);
      _checkResults[siteId] = error;
    });
  }

  Future<void> _addDialog() async {
    final nameController = TextEditingController();
    final addressController = TextEditingController();
    var kind = SourceKind.customMaccms;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => XpAlertDialog(
          title: const Text('添加站源'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  decoration: InputDecoration(
                    labelText: '名称（可空，默认用地址）',
                    border: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.panelBorder),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.panelBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.frameBlue),
                    ),
                  ),
                ),
                TextField(
                  controller: addressController,
                  decoration: InputDecoration(
                    labelText: '地址',
                    hintText: 'MacCMS 站点地址 / 配置地址 / 猫源 js 地址',
                    border: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.panelBorder),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.panelBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.frameBlue),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButton<SourceKind>(
                  value: kind,
                  isExpanded: true,
                  dropdownColor: XpPalette.beige,
                  items: const [
                    DropdownMenuItem(
                      value: SourceKind.customMaccms,
                      child: Text('MacCMS 站点'),
                    ),
                    DropdownMenuItem(
                      value: SourceKind.remoteJson,
                      child: Text('远程配置 / 猫源 js'),
                    ),
                    DropdownMenuItem(
                      value: SourceKind.legadoImport,
                      child: Text('远程阅读书源 JSON'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) setDialogState(() => kind = value);
                  },
                ),
                const Text(
                  'MacCMS 站点按通用模板解析，个别模板可能不全；'
                  '远程配置支持 TVBox config.json，也支持猫源 js / .js.md5 / .zip；'
                  '远程阅读书源 JSON 展开为小说源。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('添加'),
            ),
          ],
        ),
      ),
    );
    if (result != true || !mounted) return;
    try {
      String message;
      if (kind == SourceKind.customMaccms) {
        final entry = await SourceRegistry.instance.addCustomMaccms(
          nameController.text,
          addressController.text,
        );
        message = '已添加站源：${entry.name}';
      } else if (kind == SourceKind.legadoImport) {
        final entries = await SourceRegistry.instance.addLegadoRemote(
          addressController.text,
        );
        message = '已导入 ${entries.length} 个书源';
      } else {
        final result = await installInterfaceAddress(
          registry: SourceRegistry.instance,
          name: nameController.text,
          rawUrl: addressController.text,
        );
        message = '已添加：${result.name}（${result.summary}）';
      }
      await _refresh();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(plainAddSourceError(e))));
      }
    }
  }

  Future<void> _addImportDialog() async {
    final nameController = TextEditingController();
    final sourceController = TextEditingController();
    final jarUrlController = TextEditingController();
    final classController = TextEditingController();
    final md5Controller = TextEditingController();
    final extController = TextEditingController();
    var kind = SourceKind.pyImport;
    var contentType = ContentType.mixed;
    // 选文件失败的文案：直接写在弹窗里（弹窗盖在页上，SnackBar 会被
    // 弹窗挡住看不见），与“选文件失败：原因”同款前缀。
    var pickError = '';
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => XpAlertDialog(
          title: const Text('导入蜘蛛'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  decoration: InputDecoration(
                    labelText: '名称',
                    border: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.panelBorder),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.panelBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: XpPalette.frameBlue),
                    ),
                  ),
                ),
                DropdownButton<SourceKind>(
                  value: kind,
                  isExpanded: true,
                  dropdownColor: XpPalette.beige,
                  items: const [
                    DropdownMenuItem(
                      value: SourceKind.pyImport,
                      child: Text('Python（选择 .py 文件，引擎直跑）'),
                    ),
                    DropdownMenuItem(
                      value: SourceKind.jarImport,
                      child: Text('Jar（填 jar 地址与类名）'),
                    ),
                    DropdownMenuItem(
                      value: SourceKind.jsImport,
                      child: Text('JS（接口链接 / 粘贴源码，引擎直跑）'),
                    ),
                    DropdownMenuItem(
                      value: SourceKind.xbpqImport,
                      child: Text('XBPQ（粘贴规则 JSON，声明式解析）'),
                    ),
                    DropdownMenuItem(
                      value: SourceKind.legadoImport,
                      child: Text('阅读书源（粘贴 JSON，可含多个源）'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) setDialogState(() => kind = value);
                  },
                ),
                DropdownButton<ContentType>(
                  value: contentType,
                  isExpanded: true,
                  dropdownColor: XpPalette.beige,
                  items: const [
                    DropdownMenuItem(
                      value: ContentType.mixed,
                      child: Text('类型：综合（影视与阅读都出现）'),
                    ),
                    DropdownMenuItem(
                      value: ContentType.video,
                      child: Text('类型：影视'),
                    ),
                    DropdownMenuItem(
                      value: ContentType.novel,
                      child: Text('类型：小说'),
                    ),
                    DropdownMenuItem(
                      value: ContentType.comic,
                      child: Text('类型：漫画'),
                    ),
                    DropdownMenuItem(
                      value: ContentType.audio,
                      child: Text('类型：听书'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      setDialogState(() => contentType = value);
                    }
                  },
                ),
                if (kind == SourceKind.pyImport) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        try {
                          final picked = await pickTextFile(
                            label: 'Python',
                            extensions: ['py'],
                          );
                          if (picked == null) return;
                          setDialogState(() {
                            sourceController.text = picked.content;
                            pickError = '';
                          });
                        } catch (e) {
                          setDialogState(() => pickError = '选文件失败：$e');
                        }
                      },
                      style: OutlinedButton.styleFrom(
                        side: BorderSide(color: XpPalette.panelBorder),
                      ),
                      icon: const Icon(Icons.folder_open),
                      label: const Text('选择 .py 文件'),
                    ),
                  ),
                  if (pickError.isNotEmpty)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        pickError,
                        style: TextStyle(
                          fontSize: 12,
                          color: XpPalette.destructiveInk,
                        ),
                      ),
                    ),
                  TextField(
                    controller: sourceController,
                    maxLines: 8,
                    decoration: _moyiDialogField(
                      labelText: '蜘蛛源码',
                      hintText: '选择 .py 文件后源码显示在这里（含 class Spider），也可直接粘贴',
                    ),
                  ),
                ],
                if (kind == SourceKind.jarImport) ...[
                  TextField(
                    controller: jarUrlController,
                    decoration: _moyiDialogField(labelText: 'jar 地址'),
                  ),
                  TextField(
                    controller: classController,
                    decoration: _moyiDialogField(
                      labelText: '类名（可空，自动枚举首个可实例化类）',
                    ),
                  ),
                  TextField(
                    controller: md5Controller,
                    decoration: _moyiDialogField(labelText: 'jar md5（可空）'),
                  ),
                  TextField(
                    controller: extController,
                    decoration: _moyiDialogField(labelText: 'ext（可空）'),
                  ),
                ],
                if (kind == SourceKind.jsImport) ...[
                  TextField(
                    controller: sourceController,
                    maxLines: 8,
                    decoration: _moyiDialogField(
                      labelText: '接口地址或蜘蛛源码',
                      hintText:
                          '填地址直接装：…/index.js.md5、…/index.js、…/xxx.zip（一个包打多个站会自动分开）；'
                          '也可以直接粘贴源码全文',
                    ),
                  ),
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '地址带 .js.md5 时先校验摘要再装，对不上就不装',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
                ],
                if (kind == SourceKind.xbpqImport)
                  TextField(
                    controller: sourceController,
                    maxLines: 8,
                    decoration: _moyiDialogField(
                      labelText: 'XBPQ 规则',
                      hintText: '粘贴规则 JSON 全文，含主页地址、分类、数组等字段',
                    ),
                  ),
                if (kind == SourceKind.legadoImport)
                  TextField(
                    controller: sourceController,
                    maxLines: 8,
                    decoration: _moyiDialogField(
                      labelText: '阅读书源 JSON',
                      hintText: '粘贴单个书源或书源数组，站名取源里自带的名字',
                    ),
                  ),
                const Text(
                  '引擎仅支持 Android；其他平台导入后暂不可播放。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('添加'),
            ),
          ],
        ),
      ),
    );
    if (result != true || !mounted) return;
    try {
      List<SourceEntry> added;
      var importSummary = '';
      if (kind == SourceKind.pyImport) {
        added = [
          await SourceRegistry.instance.addPyImport(
            nameController.text,
            sourceController.text,
            contentType: contentType,
          ),
        ];
      } else if (kind == SourceKind.jarImport) {
        added = [
          await SourceRegistry.instance.addJarImport(
            nameController.text,
            jarUrlController.text,
            classController.text,
            md5Controller.text,
            extController.text,
            contentType: contentType,
          ),
        ];
      } else if (kind == SourceKind.xbpqImport) {
        added = [
          await SourceRegistry.instance.addXbpqImport(
            nameController.text,
            sourceController.text,
            contentType: contentType,
          ),
        ];
      } else if (kind == SourceKind.legadoImport) {
        added = await SourceRegistry.instance.addLegadoImport(
          sourceController.text,
          contentType: contentType,
        );
      } else {
        final raw = sourceController.text.trim();
        if (raw.startsWith('http://') || raw.startsWith('https://')) {
          // 2026-12-08：JS 这一项从「粘贴源码」扩到「接口链接」——
          // 猫影视 / CatVod 的接口就是一条索引地址（…/index.js.md5），
          // 一个文件里可能打了好几个站，按 meta.key 逐站分开注册。
          final installed = await installJsInterface(
            registry: SourceRegistry.instance,
            rawUrl: raw,
            contentType: contentType,
          );
          added = installed.entries;
          importSummary = [
            installed.summary,
            if (installed.warnings.isNotEmpty) installed.warnings.join('；'),
            describeImportedEntries(added),
          ].where((part) => part.isNotEmpty).join(' · ');
        } else {
          added = [
            await SourceRegistry.instance.addJsImport(
              nameController.text,
              raw,
              contentType: contentType,
            ),
          ];
          importSummary = describeImportedEntries(added);
        }
      }
      // py/jar/xbpq/书源分支此前没给 importSummary，成功提示是空
      // SnackBar：统一用 describeImportedEntries 补齐（站名+分区）。
      if (importSummary.isEmpty) {
        importSummary = describeImportedEntries(added);
      }
      await _refresh();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(importSummary)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  /// 本地文件批量导入（统一入口）：一次多选 py/json/html/js，逐个按
  /// 扩展名 + 内容嗅探分流到现有解析器，单个失败不中断整批，最后
  /// 弹一次汇总（成功几个、失败几个、失败原因、每个站分到哪个区）。
  /// 选文件器本身起不来/读不到时弹“选文件失败：原因”，不静默。
  Future<void> _importLocalFiles() async {
    await _pickAndImport(
      label: '本地源文件',
      extensions: kLocalImportExtensions,
      mimeTypes: kLocalImportMimeTypes,
    );
  }

  /// 站点 zip 插件导入（2026-12-15 用户报「没有入口」）：明摆入口
  /// 只选 .zip，Hope 单站包与 133 合包都直接选，装完登记成站
  /// 进下方「站点 zip 插件」组与各区切站。
  Future<void> _importZipPlugins() async {
    await _pickAndImport(
      label: '站点 zip / vpm 模块',
      // .bin：电报常把 .vpm 改名成 .bin，按内容验包。
      extensions: ['zip', 'vpm', 'bin'],
      mimeTypes: kLocalImportMimeTypes,
    );
  }

  Future<void> _pickAndImport({
    required String label,
    required List<String> extensions,
    List<String> mimeTypes = const [],
  }) async {
    List<PickedTextFile> picked;
    try {
      picked = await pickTextFiles(
        label: label,
        extensions: extensions,
        mimeTypes: mimeTypes,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('选文件失败：$e')));
      return;
    }
    if (picked.isEmpty) return;
    final result = await LocalFileImportService.instance.importPickedFiles(
      picked,
    );
    await _refresh();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('批量导入结果'),
        content: SingleChildScrollView(child: Text(result.summaryText)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final registry = SourceRegistry.instance;
    final builtin = registry.builtinEntries();
    final builtinJar = registry.custom
        .where(
          (entry) =>
              entry.extra['builtin'] == true &&
              entry.contentType != ContentType.music,
        )
        .toList();
    final custom = registry.custom
        .where((entry) => entry.extra['builtin'] != true)
        .toList();
    // 一级分组按技术（见 managementTechGroups）；混合技术组不按类型
    // 再拆组，每行副标题里已有类型标（影视/小说/漫画/听书/综合）区分；
    // 阅读区与换源仍按类型过滤，那是行为，不随分组显示变。
    final techGroups = managementTechGroups(custom);
    final liveNames = LiveSources.builtin.map((s) => s.name).join('、');
    return MoyiPageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          title: const Text('站源管理'),
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          foregroundColor: Colors.white,
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                children: [
                  if (_lastFailure != null) _failureCard(_lastFailure!),
                  ..._section('import', '导入', [
                    _rowCard(
                      ListTile(
                        key: const ValueKey('source-management-import-zip'),
                        leading: Icon(
                          Icons.folder_zip_outlined,
                          color: moyiGold,
                        ),
                        title: Text(
                          '导入站点 zip 插件',
                          style: TextStyle(color: moyiBodyOnDark),
                        ),
                        subtitle: Text(
                          '选 Hope 单站 zip 或合包 zip（如 133 站合包），'
                          '装完自动登记成站；重复导入同站覆盖更新',
                          style: TextStyle(color: moyiMutedOnDark),
                        ),
                        trailing: Icon(
                          Icons.chevron_right,
                          color: moyiMutedOnDark,
                        ),
                        onTap: _importZipPlugins,
                      ),
                    ),
                    _rowCard(
                      ListTile(
                        key: const ValueKey('source-management-detect'),
                        leading: Icon(
                          Icons.health_and_safety_outlined,
                          color: moyiGold,
                        ),
                        title: Text(
                          '源检测',
                          style: TextStyle(color: moyiBodyOnDark),
                        ),
                        subtitle: ListenableBuilder(
                          listenable: SourceDetectRunner.instance,
                          builder: (context, _) {
                            final runner = SourceDetectRunner.instance;
                            return Text(
                              runner.running
                                  ? '后台检测中 ${runner.done}/${runner.total}'
                                        '${runner.current.isEmpty ? '' : ' · ${runner.current}'}，点开看进度'
                                  : (runner.lastSummary ??
                                        '对这里已登记的源做有效性四步检测（结构 / 可达 / 取样 / 播放）'
                                            '与 101 条风险扫描，出可用·部分·失效清单'),
                              style: TextStyle(color: moyiMutedOnDark),
                            );
                          },
                        ),
                        trailing: Icon(
                          Icons.chevron_right,
                          color: moyiMutedOnDark,
                        ),
                        onTap: () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const SourceDetectPage(),
                            ),
                          );
                          await _refresh();
                        },
                      ),
                    ),
                  ]),
                  ..._section('builtin-drama', '内置短剧', [
                    for (final entry in builtin) _builtinTile(entry),
                  ]),
                  ..._section('builtin-modules', '内置站点模块', [
                    _rowCard(
                      ListTile(
                        key: const ValueKey(
                          'source-management-builtin-modules',
                        ),
                        leading: Icon(
                          Icons.extension_outlined,
                          color: moyiGold,
                        ),
                        title: Text(
                          '管理内置站点模块',
                          style: TextStyle(color: moyiBodyOnDark),
                        ),
                        subtitle: Text(
                          '已装 ${BuiltinSiteModules.all.length} / 共 '
                          '${BuiltinSiteModules.bundled.length} 个 · 删除是真删文件，'
                          '可从 json / zip 外部安装、更新、替换',
                          style: TextStyle(color: moyiMutedOnDark),
                        ),
                        trailing: Icon(
                          Icons.chevron_right,
                          color: moyiMutedOnDark,
                        ),
                        onTap: () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const BuiltinSiteModulesPage(),
                            ),
                          );
                          await _refresh();
                        },
                      ),
                    ),
                  ]),
                  for (final group in techGroups)
                    ..._section('tech:${group.title}', group.title, [
                      if (group.entries.isEmpty)
                        _rowCard(
                          ListTile(
                            title: Text(
                              group.emptyTitle,
                              style: TextStyle(color: moyiMutedOnDark),
                            ),
                          ),
                        ),
                      for (final entry in group.entries) _customTile(entry),
                    ]),
                  ..._section('live', '直播源', [
                    _rowCard(
                      ListTile(
                        title: Text(
                          '直播源汇总',
                          style: TextStyle(color: moyiBodyOnDark),
                        ),
                        subtitle: Text(
                          _liveChannelCount == null
                              ? '${LiveSources.builtin.length} 个直播源：$liveNames'
                              : '${LiveSources.builtin.length} 个直播源：$liveNames'
                                    '，其中欲火直播频道表 $_liveChannelCount 条',
                          style: TextStyle(color: moyiMutedOnDark),
                        ),
                      ),
                    ),
                  ]),
                  ..._section('jar-builtin', 'jar 内置', [
                    if (builtinJar.isEmpty)
                      _rowCard(
                        ListTile(
                          title: Text(
                            '暂无 jar 内置站源',
                            style: TextStyle(color: moyiMutedOnDark),
                          ),
                        ),
                      ),
                    for (final entry in builtinJar) _customTile(entry),
                  ]),
                  ..._section('content', '内容源', [
                    _rowCard(
                      ListTile(
                        title: Text(
                          '小说 / 听书 / 漫画内容源',
                          style: TextStyle(color: moyiBodyOnDark),
                        ),
                        subtitle: Text(
                          '各组按技术分，行内带类型标（影视/小说/漫画/听书/综合）区分；'
                          '阅读区与换源仍按类型过滤',
                          style: TextStyle(color: moyiMutedOnDark),
                        ),
                      ),
                    ),
                  ]),
                  const SizedBox(height: 24),
                  // 站点分享的导入口（2026-12-15 用户令「有分享没有
                  // 导入口」）：长按分享出云6短码，站源管理也要有
                  // 明摆着的粘贴导入钮，与切站弹窗一级菜单同入口。
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: OutlinedButton(
                      key: const ValueKey('source-management-paste-code'),
                      onPressed: () async {
                        final result = await runSiteShareCodeImportFlow(
                          context,
                        );
                        if (result.hasImported && mounted) await _refresh();
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: moyiGold,
                        side: BorderSide(color: moyiDarkCardBorder),
                      ),
                      child: const Text('粘贴站点短码导入'),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: OutlinedButton(
                      onPressed: _addDialog,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: moyiGold,
                        side: BorderSide(color: moyiDarkCardBorder),
                      ),
                      child: const Text('添加 MacCMS / 远程 JSON 站源'),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: OutlinedButton(
                      onPressed: _addImportDialog,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: moyiGold,
                        side: BorderSide(color: moyiDarkCardBorder),
                      ),
                      child: const Text('导入 Python / Jar / JS / XBPQ'),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: OutlinedButton(
                      key: const ValueKey(
                        'source-management-import-zip-bottom',
                      ),
                      onPressed: _importZipPlugins,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: moyiGold,
                        side: BorderSide(color: moyiDarkCardBorder),
                      ),
                      child: const Text('导入站点 zip 插件 / .vpm 模块'),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: OutlinedButton(
                      onPressed: _importLocalFiles,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: moyiGold,
                        side: BorderSide(color: moyiDarkCardBorder),
                      ),
                      child: const Text(
                        '批量导入本地文件（.py / .json / .html / .zip / .vpm / .bin）',
                      ),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(16, 0, 16, 24),
                    child: Text(
                      '一次可选多个文件；单个失败不中断整批，导完汇总一次告诉你每个站分到了影视区还是小说区；导进影视区的站，下次打开影视区切换弹窗时直接切到导入区。',
                      style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
                    ),
                  ),
                ],
              ),
      ),
    );
  }

  /// 深底上的站源行：深紫半透明卡底 + 紫描边（与搜索页同款）。
  ///
  /// 卡里再包一层透明 Material：ListTile 的墨水溅画在最近的 Material
  /// 祖先上，没有这层会被外面的 DecoratedBox 底色盖住（Flutter 断言）。
  /// 最近一次失败卡（2026-11-29 失败可见化批）：范围 + 时间
  /// + 中文原因，重启后仍显示；原因写入时已清洗，绝不含英
  /// 文异常原文。用户确认无碍后可手动清除。
  Widget _failureCard(ImportFailureRecord failure) {
    final at = failure.at;
    String two(int v) => v.toString().padLeft(2, '0');
    final when =
        '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Container(
        key: const ValueKey('last-import-failure'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: moyiDarkCardFill,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.redAccent.withValues(alpha: .55)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '上次${failure.scopeZh}失败（$when）',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('last-import-failure-clear'),
                  onPressed: () async {
                    await ImportFailureStore.clear();
                    if (mounted) setState(() => _lastFailure = null);
                  },
                  child: const Text('清除', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            Text(
              failure.reasonZh,
              style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _rowCard(Widget child) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    decoration: BoxDecoration(
      color: moyiDarkCardFill,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: moyiDarkCardBorder),
    ),
    child: Material(
      type: MaterialType.transparency,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: child,
    ),
  );

  /// 金色开关：开态金 track + 白 thumb，未开态白 12% track（深底可读，
  /// 与原来主题金开关同色，不断开关逻辑）。
  Widget _goldSwitch({
    required bool value,
    required ValueChanged<bool> onChanged,
  }) => Switch(
    value: value,
    onChanged: onChanged,
    activeTrackColor: moyiGold,
    activeThumbColor: Colors.white,
    inactiveTrackColor: Colors.white.withValues(alpha: 0.12),
    inactiveThumbColor: Colors.white,
    trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
  );

  /// 分节折叠（2026-11-29 用户令恢复）：分节头可点，点一下
  /// 收起本节、再点展开；默认全展开（与平铺观感一致），状态
  /// 只记页内、不落盘——重进页面回到全展开。
  /// （代码考古：本页在可达历史里从未有过折叠实现，此为按
  /// 用户口径新增的同等交互，非旧代码复活。）
  List<Widget> _section(String key, String title, List<Widget> body) {
    final collapsed = _collapsedSections.contains(key);
    return [
      InkWell(
        key: ValueKey('source-management-section-$key'),
        onTap: () => setState(() {
          if (collapsed) {
            _collapsedSections.remove(key);
          } else {
            _collapsedSections.add(key);
          }
        }),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
              Icon(
                collapsed ? Icons.expand_more : Icons.expand_less,
                size: 18,
                color: moyiMutedOnDark,
              ),
            ],
          ),
        ),
      ),
      if (!collapsed) ...body,
    ];
  }

  Widget _builtinTile(SourceEntry entry) {
    final checking = _checking.contains(entry.id);
    final checkError = _checkResults[entry.id];
    // 内置站是随包模块（清单 assets/builtin_sites/modules.json）：
    // 关掉开关 = 卸载模块（站表消失、不可播），打开 = 从安装包装回。
    final uninstalled = BuiltinSiteModules.isUninstalled(entry.id);
    final clientExists =
        SourceRegistry.instance.hasDramaContentClient(entry.id) ||
        entry.id == 'original';
    return _rowCard(
      ListTile(
        title: Text(entry.name, style: TextStyle(color: moyiBodyOnDark)),
        subtitle: Text(
          checkError == null
              ? (uninstalled
                    ? '已卸载：模块文件已删除，到「内置站点模块」装回或从文件导入'
                    : (entry.enabled ? '已启用' : '已关闭，不出现在站点列表与全局搜索'))
              : '检测失败：$checkError',
          style: TextStyle(color: moyiMutedOnDark),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (clientExists)
              TextButton(
                onPressed: checking ? null : () => _check(entry.id),
                style: TextButton.styleFrom(foregroundColor: moyiGold),
                child: Text(checking ? '检测中…' : '检测'),
              ),
            _goldSwitch(
              value: entry.enabled,
              onChanged: (value) async {
                await SourceRegistry.instance.setBuiltinEnabled(
                  entry.id,
                  value,
                );
                await _refresh();
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 可浏览的导入源：有内容客户端的 legado/py/jar/js/xbpq 导入源；
  /// 预置内置站不走这里（影视与午夜页已有它们的浏览入口）。
  bool _browsable(SourceEntry entry) {
    if (entry.extra['builtin'] == true) return false;
    return entry.kind == SourceKind.legadoImport ||
        entry.kind == SourceKind.pyImport ||
        entry.kind == SourceKind.jarImport ||
        entry.kind == SourceKind.jsImport ||
        entry.kind == SourceKind.xbpqImport ||
        entry.kind == SourceKind.hopePlugin;
  }

  Widget _customTile(SourceEntry entry) {
    final checking = _checking.contains(entry.id);
    final checkError = _checkResults[entry.id];
    final playable = entry.kind == SourceKind.customMaccms;
    return _rowCard(
      ListTile(
        title: Text(entry.name, style: TextStyle(color: moyiBodyOnDark)),
        subtitle: Text(
          [
            '${entry.kind.label} · ${entry.contentType.label}',
            if (entry.address.isNotEmpty) entry.address,
            if (entry.detail.isNotEmpty) entry.detail,
            if (entry.extra['downloadPath'] is String &&
                (entry.extra['downloadPath'] as String).isNotEmpty)
              '下载文件：${entry.extra['downloadPath']}',
            if (checkError != null) '检测失败：$checkError',
          ].join('\n'),
          style: TextStyle(color: moyiMutedOnDark),
        ),
        isThreeLine: true,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_browsable(entry))
              TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) =>
                        SiteBrowsePage(siteId: entry.id, siteName: entry.name),
                  ),
                ),
                style: TextButton.styleFrom(foregroundColor: moyiGold),
                child: const Text('浏览'),
              ),
            if (entry.kind == SourceKind.htmlImport)
              TextButton(
                onPressed: () {
                  final path = entry.extra['path'] as String?;
                  if (path == null || path.isEmpty) return;
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => LocalHtmlViewerPage(
                        title: entry.name,
                        filePath: path,
                      ),
                    ),
                  );
                },
                style: TextButton.styleFrom(foregroundColor: moyiGold),
                child: const Text('打开'),
              ),
            PopupMenuButton<ContentType>(
              icon: Icon(Icons.category_outlined, color: moyiMutedOnDark),
              tooltip: '改类型',
              onSelected: (type) async {
                await SourceRegistry.instance.setCustomContentType(
                  entry.id,
                  type,
                );
                await _refresh();
              },
              itemBuilder: (_) => [
                // 音乐全删：改类型不再提供音乐选项。
                for (final type in ContentType.values)
                  if (type != ContentType.music)
                    PopupMenuItem(
                      value: type,
                      child: Text(
                        type == entry.contentType
                            ? '${type.label}（当前）'
                            : type.label,
                      ),
                    ),
              ],
            ),
            if (playable)
              TextButton(
                onPressed: checking ? null : () => _check(entry.id),
                style: TextButton.styleFrom(foregroundColor: moyiGold),
                child: Text(checking ? '检测中…' : '检测'),
              ),
            _goldSwitch(
              value: entry.enabled,
              onChanged: (value) async {
                await SourceRegistry.instance.setCustomEnabled(entry.id, value);
                await _refresh();
              },
            ),
            IconButton(
              icon: Icon(Icons.delete_outline, color: moyiMutedOnDark),
              onPressed: () async {
                if (entry.kind == SourceKind.hopePlugin) {
                  // Hope 站登记行只是指针，只删行会对账复活；
                  // 卸插件本体，装/卸回调自动撤登记。
                  final pluginId = entry.extra['pluginId'] as String? ?? '';
                  if (pluginId.isNotEmpty) {
                    await SourceRegistry.instance.hopeStore.uninstall(pluginId);
                    await SourceRegistry.instance.syncHopePluginSites();
                  }
                } else {
                  await SourceRegistry.instance.removeCustom(entry.id);
                }
                await _refresh();
              },
            ),
          ],
        ),
      ),
    );
  }
}
