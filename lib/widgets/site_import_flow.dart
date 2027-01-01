import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../hiker/haikuo_backup_import.dart';
import '../hiker/haikuo_clipboard.dart';
import '../hiker/haikuo_codec.dart';
import '../hiker/haikuo_program.dart';
import '../hiker/haikuo_store.dart';
import '../hiker/hiker_sites.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../actress/all_files_access_prompt.dart';
import '../services/file_text_picker.dart';
import '../services/js_interface_install.dart';
import '../services/local_file_import.dart';
import '../services/source_registry.dart';
import '../services/sql_text_stream.dart' show importFailureZh;

import 'package:fqapp/widgets/hiker_import_progress_dialog.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import 'package:fqapp/widgets/xp/xp_window_kit.dart';

/// 切站弹窗 + 钮的导入分流（2026-11-29 用户令，照魔蚁站点列表
/// 同位钮的形态）：点 + 先关切站弹窗 → 本框选路（本地多选 /
/// 远程配置）→ 导完由调用方重开切站弹窗、落到新站所在区并
/// 滚动定位。全程不跳任何管理页。
///
/// 机器全是现行已有件，不另造解析器：
/// - 本地多选走 [LocalFileImportService]（与站源管理页「批量
///   导入本地文件」同一条链：按扩展名 + 内容嗅探分流到登记表
///   既有解析器、逐个登记、单个失败不中断、最后汇总）；
/// - 远程配置走登记表的 TVBox 配置导入器：地址 →
///   [SourceRegistry.addRemoteJson]（拉取后按站整批展开），
///   本地文件 → [SourceRegistry.addLocalTvboxConfig]（同一套
///   展开循环，来源换成文件文本）。
/// 失败一律给中文原因（[importFailureZh] 清洗），不露英文原文。

/// 一次导入流的结果：新登记的站 id（按登记顺序）。
/// 调用方拿它在重算的弹窗条目表里找第一个命中的站，落区定位。
class SiteImportFlowResult {
  const SiteImportFlowResult(this.importedSiteIds);

  final List<String> importedSiteIds;

  bool get hasImported => importedSiteIds.isNotEmpty;
}

/// 跑完整条分流：分流框 → 本地多选或远程配置（含各自的进度 /
/// 汇总 / 成功提示框）。用户取消或没导成任何站时返回空结果。
/// [includeHikerRoute] 只在影视区两个调用点传 true：分流框多出
/// 「导入海阔规则」一路（文件/口令/链接），导完的海阔站 id 带
/// `hiker:` 前缀回给调用方落插件区定位；其余区不传、行为不变。
Future<SiteImportFlowResult> runSiteImportFlow(
  BuildContext context, {
  bool includeHikerRoute = false,
  HaikuoStore? haikuoStoreOverride,

  /// 导入入口所在区（2026-12-20 用户定版「应该要在那个区
  /// 导入就进那个区」）：小说区导入 py 进小说区、漫画/听书/
  /// 影视区同理，入口上下文优先于自动判据。
  ContentType? importZone,
}) async {
  final route = await showDialog<String>(
    context: context,
    builder: (dialogContext) => XpAlertDialog(
      key: const ValueKey('site-import-route-dialog'),
      title: const Text(
        '导入站点',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      // 入口行数变多后小屏会溢出，内容区可滚动。
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 站点分享的导入口（2026-12-15 用户令「有分享没有导入口」，
            // 同日又令 py 分享/导入与海阔区分开）：站点短码入口在一级
            // 菜单明摆着且文案只说站点，海阔口令只走下面「导入海阔
            // 规则」一路，两边入口不混写。
            ListTile(
              key: const ValueKey('site-import-route-code'),
              leading: Icon(Icons.content_paste, color: XpPalette.iconAccent),
              title: const Text('粘贴站点短码导入', style: TextStyle(fontSize: 15)),
              subtitle: const Text(
                '朋友分享的站点云6短码/长口令（带「站点：站名」那行）粘贴进来就能导',
                style: TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(dialogContext, 'code'),
            ),
            ListTile(
              key: const ValueKey('site-import-route-local'),
              leading: Icon(Icons.folder_open, color: XpPalette.iconAccent),
              title: const Text('导入本地文件', style: TextStyle(fontSize: 15)),
              subtitle: const Text(
                '从手机里选 .py/.json/.html/.zip/.vpm/.bin 文件，可多选批量导入',
                style: TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(dialogContext, 'local'),
            ),
            ListTile(
              key: const ValueKey('site-import-route-pyfolder'),
              leading: Icon(
                Icons.folder_copy_outlined,
                color: XpPalette.iconAccent,
              ),
              title: const Text('绑定文件夹批量导入', style: TextStyle(fontSize: 15)),
              subtitle: const Text(
                '扫描绑定文件夹里的 .py 批量注册站点，同名替换（默认 $kDefaultPyFolderPath）',
                style: TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(dialogContext, 'pyfolder'),
            ),
            if (includeHikerRoute)
              ListTile(
                key: const ValueKey('site-import-route-hiker'),
                leading: Icon(
                  Icons.waves_outlined,
                  color: XpPalette.iconAccent,
                ),
                title: const Text('导入海阔规则', style: TextStyle(fontSize: 15)),
                subtitle: const Text(
                  '海阔小程序规则：选文件、粘贴口令或填链接，导入后进站点列表「扩展区」',
                  style: TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(dialogContext, 'hiker'),
              ),
            ListTile(
              key: const ValueKey('site-import-route-remote'),
              leading: Icon(
                Icons.cloud_download_outlined,
                color: XpPalette.iconAccent,
              ),
              title: const Text('添加远程配置', style: TextStyle(fontSize: 15)),
              subtitle: const Text(
                '填 TVBox 配置或猫源 js 地址，也能选本地文件',
                style: TextStyle(fontSize: 12),
              ),
              onTap: () => Navigator.pop(dialogContext, 'remote'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('site-import-route-cancel'),
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('取消'),
        ),
      ],
    ),
  );
  if (route == null || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  if (route == 'code') {
    return runSiteShareCodeImportFlow(
      context,
      haikuoStoreOverride: haikuoStoreOverride,
    );
  }
  if (route == 'local') {
    return _importLocalFilesFlow(context, importZone: importZone);
  }
  if (route == 'pyfolder') {
    return _importPyFolderFlow(context, importZone: importZone);
  }
  if (route == 'hiker') {
    return _importHikerFlow(context, storeOverride: haikuoStoreOverride);
  }
  return _importRemoteConfigFlow(context);
}

/// 一次粘贴导入的结果汇总（站点短码/长口令与海阔口令共用一条链）。
class _PastedCodeOutcome {
  final importedIds = <String>[];
  final failures = <String>[];
  final replacedNames = <String>[];
  final batchSummaries = <String>[];
  var importedCount = 0;
}

/// 把粘贴文本导进仓库：成段多条走批量（逐条同名替换、一条失败
/// 不挡其余），单条走整段导入。站点云6短码取回后判站点载荷落
/// 导入区、海阔口令落扩展区，分流在 [importHaikuoCandidates] 里。
Future<_PastedCodeOutcome> _importPastedCode(
  HaikuoStore store,
  String text,
) async {
  final outcome = _PastedCodeOutcome();
  final candidates = HaikuoClipboardScan.extract(text);
  if (candidates.isNotEmpty) {
    final report = await importHaikuoCandidates(
      store,
      candidates,
      origin: '口令',
    );
    outcome.importedCount += report.importedTotal;
    for (final program in report.importedPrograms) {
      outcome.importedIds.add(hikerSiteIdOf(program));
    }
    outcome.importedIds.addAll(report.importedSiteIds);
    outcome.replacedNames.addAll(report.replacedNames);
    outcome.batchSummaries.add(report.summaryText);
  } else {
    final result = await store.importText(text, origin: '口令');
    outcome.importedCount += result.total;
    for (final program in [...result.added, ...result.updated]) {
      outcome.importedIds.add(hikerSiteIdOf(program));
    }
    outcome.replacedNames.addAll(result.replacedNames);
    outcome.failures.addAll(result.notes);
  }
  return outcome;
}

/// 粘贴站点短码导入（2026-12-15 用户令「有分享没有导入口」＋
/// py 分享/导入与海阔区分开）：站点
/// 长按分享出云6短码，接收方要有明摆着的导入口——切站弹窗
/// 「导入站点」一级菜单与站源管理页都挂这个入口。剪贴板里已经
/// 有短码/口令时自动预填，点导入即可；空粘贴明说不静默。
Future<SiteImportFlowResult> runSiteShareCodeImportFlow(
  BuildContext context, {
  HaikuoStore? haikuoStoreOverride,
}) async {
  final store = haikuoStoreOverride ?? haikuoStore;
  var prefill = '';
  try {
    final data = await Clipboard.getData(
      Clipboard.kTextPlain,
    ).timeout(const Duration(seconds: 2));
    final clip = data?.text?.trim() ?? '';
    if (clip.isNotEmpty && HaikuoClipboardScan.extract(clip).isNotEmpty) {
      prefill = clip;
    }
  } catch (_) {
    // 剪贴板读不到就手粘，不挡导入。
  }
  if (!context.mounted) return const SiteImportFlowResult([]);
  final text = await _promptHikerText(
    context,
    title: '粘贴站点短码导入',
    hint: '把朋友分享的站点云6短码粘贴到这里（连同「站点：站名」那行一起），站点长口令也能导',
    actionLabel: '导入',
    initialText: prefill,
  );
  if (text == null || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  if (text.trim().isEmpty) {
    await _showImportMessageDialog(context, '没导成', '先把短码粘贴进来再点导入');
    return const SiteImportFlowResult([]);
  }
  _PastedCodeOutcome outcome;
  try {
    outcome = await _importPastedCode(store, text);
  } on HaikuoFormatException catch (e) {
    outcome = _PastedCodeOutcome()..failures.add(e.message);
  } catch (_) {
    outcome = _PastedCodeOutcome()..failures.add('导入失败，请确认短码复制完整再试');
  }
  if (!context.mounted) return SiteImportFlowResult(outcome.importedIds);
  if (outcome.importedCount > 0) {
    await _showImportMessageDialog(
      context,
      '导入完成',
      '已导入 ${outcome.importedCount} 个站，在站点列表里'
          '${outcome.replacedNames.isEmpty || outcome.batchSummaries.isNotEmpty ? '' : '\n已替换同名规则 ${outcome.replacedNames.join('、')}'}'
          '${outcome.batchSummaries.isEmpty ? '' : '\n${outcome.batchSummaries.join('\n')}'}'
          '${outcome.failures.isEmpty ? '' : '\n另有 ${outcome.failures.length} 条没导成：${outcome.failures.first}'}',
    );
  } else if (outcome.batchSummaries.isNotEmpty) {
    await _showImportMessageDialog(
      context,
      '没导成',
      outcome.batchSummaries.join('\n'),
    );
  } else if (outcome.failures.isNotEmpty) {
    await _showImportMessageDialog(context, '没导成', outcome.failures.first);
  } else {
    await _showImportMessageDialog(context, '没导成', '没认出短码或口令，请确认复制完整再试');
  }
  return SiteImportFlowResult(outcome.importedIds);
}

/// 海阔规则支路：子选（选文件 / 粘贴口令 / 填链接）→ 海阔仓库
/// 同一条导入链 → 汇总框。导成的站 id 带 `hiker:` 前缀返回，
/// 调用方重开弹窗时落插件区定位。storeOverride 仅测试注入用。
Future<SiteImportFlowResult> _importHikerFlow(
  BuildContext context, {
  HaikuoStore? storeOverride,
}) async {
  final store = storeOverride ?? haikuoStore;
  final sub = await showDialog<String>(
    context: context,
    builder: (dialogContext) => XpAlertDialog(
      key: const ValueKey('hiker-import-route-dialog'),
      title: const Text(
        '导入海阔规则',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            key: const ValueKey('hiker-import-route-file'),
            leading: Icon(Icons.folder_open, color: XpPalette.iconAccent),
            title: const Text('选文件', style: TextStyle(fontSize: 15)),
            subtitle: const Text(
              '规则 JSON / 口令文本 / zip 备份包 / hiker_*.db 数据库',
              style: TextStyle(fontSize: 12),
            ),
            onTap: () => Navigator.pop(dialogContext, 'file'),
          ),
          ListTile(
            key: const ValueKey('hiker-import-route-code'),
            leading: Icon(Icons.content_paste, color: XpPalette.iconAccent),
            title: const Text('粘贴口令', style: TextStyle(fontSize: 15)),
            subtitle: const Text(
              '海阔云6短码（带「小程序：名称」那行）、海阔 ￥ 口令、rule:// 或规则 JSON 文本',
              style: TextStyle(fontSize: 12),
            ),
            onTap: () => Navigator.pop(dialogContext, 'code'),
          ),
          ListTile(
            key: const ValueKey('hiker-import-route-url'),
            leading: Icon(Icons.link, color: XpPalette.iconAccent),
            title: const Text('填链接', style: TextStyle(fontSize: 15)),
            subtitle: const Text(
              '规则文件的 http(s) 地址',
              style: TextStyle(fontSize: 12),
            ),
            onTap: () => Navigator.pop(dialogContext, 'url'),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('hiker-import-route-cancel'),
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('取消'),
        ),
      ],
    ),
  );
  if (sub == null || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  final importedIds = <String>[];
  final failures = <String>[];
  final replacedNames = <String>[];
  final batchSummaries = <String>[];
  var importedCount = 0;

  void collect(HaikuoImportResult result) {
    importedCount += result.total;
    for (final program in [...result.added, ...result.updated]) {
      importedIds.add(hikerSiteIdOf(program));
    }
    replacedNames.addAll(result.replacedNames);
    failures.addAll(result.notes);
  }

  void collectBatch(HaikuoBatchImportReport report) {
    importedCount += report.importedTotal;
    for (final program in report.importedPrograms) {
      importedIds.add(hikerSiteIdOf(program));
    }
    importedIds.addAll(report.importedSiteIds);
    replacedNames.addAll(report.replacedNames);
    batchSummaries.add(report.summaryText);
  }

  try {
    switch (sub) {
      case 'file':
        // 选文件不过滤类型：`.db` 在安卓 MIME 表里没有对应项，按扩展名
        // 过滤会让备份库整片灰掉、根本选不中；也不在这里读字节，
        // 一百多 MB 的备份包一读就闪退（只回路径，下面流式导入）。
        final picked = await pickRawFiles(label: '海阔规则 / 备份包');
        if (picked.isEmpty) break;
        final progress = ValueNotifier<HikerImportProgress>(
          const HikerImportProgress(),
        );
        var cancelRequested = false;
        final navigator = Navigator.of(context);
        unawaited(
          showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (_) => HikerImportProgressDialog(
              progress: progress,
              fileName: picked.length == 1 ? picked.first.name : null,
              onCancel: () {
                cancelRequested = true;
                progress.value = progress.value.copyWith(
                  stage: '正在取消…',
                  cancelling: true,
                );
              },
            ),
          ),
        );
        final importer = HaikuoBackupImporter(store: store);
        try {
          for (final file in picked) {
            if (cancelRequested) break;
            try {
              final result = await importer.importPath(
                file.path,
                origin: '文件：${file.name}',
                onProgress: (stage, done, total) {
                  progress.value = progress.value.copyWith(
                    stage: stage,
                    done: done,
                    total: total,
                  );
                },
                cancelled: () => cancelRequested,
              );
              collect(result);
            } on HaikuoImportCancelled {
              cancelRequested = true;
            } on HaikuoFormatException catch (e) {
              // 整文件解析不成时再试成段口令批量：文本里有多条口令
              // （小程序：名称＋口令成段）就逐条导，一条失败不挡其余。
              var handled = false;
              try {
                final size = await File(file.path).length();
                if (size <= 8 * 1024 * 1024) {
                  final bytes = await File(file.path).readAsBytes();
                  final candidates = HaikuoClipboardScan.extract(
                    HaikuoCodec.decodeText(bytes),
                  );
                  if (candidates.isNotEmpty) {
                    collectBatch(
                      await importHaikuoCandidates(
                        store,
                        candidates,
                        origin: '文件',
                      ),
                    );
                    handled = true;
                  }
                }
              } catch (_) {
                // 读不动就当整文件导入失败处理
              }
              if (!handled) failures.add('「${file.name}」${e.message}');
            } catch (e) {
              failures.add('「${file.name}」导入失败');
            }
          }
        } finally {
          navigator.pop();
          progress.dispose();
        }
        if (cancelRequested && importedCount == 0) {
          failures.add('已取消导入');
        }
      case 'code':
        final text = await _promptHikerText(
          context,
          title: '粘贴口令',
          hint: '把海阔云6短码（连同「小程序：名称」那行一起）、￥ 口令、rule:// 或规则 JSON 粘贴到这里',
          actionLabel: '导入',
        );
        if (text != null && text.trim().isNotEmpty) {
          final outcome = await _importPastedCode(store, text);
          importedCount += outcome.importedCount;
          importedIds.addAll(outcome.importedIds);
          replacedNames.addAll(outcome.replacedNames);
          batchSummaries.addAll(outcome.batchSummaries);
          failures.addAll(outcome.failures);
        }
      case 'url':
        final url = await _promptHikerText(
          context,
          title: '填规则链接',
          hint: 'https://… 规则文件地址',
          actionLabel: '导入',
        );
        if (url != null && url.trim().isNotEmpty) {
          collect(await store.importUrl(url.trim()));
        }
    }
  } on HaikuoFormatException catch (e) {
    failures.add(e.message);
  } catch (_) {
    failures.add('导入失败，请换个文件或口令再试');
  }
  if (!context.mounted) return SiteImportFlowResult(importedIds);
  if (importedCount > 0) {
    await _showImportMessageDialog(
      context,
      '导入完成',
      '已导入 $importedCount 个站，在站点列表里'
          '${replacedNames.isEmpty || batchSummaries.isNotEmpty ? '' : '\n已替换同名规则 ${replacedNames.join('、')}'}'
          '${batchSummaries.isEmpty ? '' : '\n${batchSummaries.join('\n')}'}'
          '${failures.isEmpty ? '' : '\n另有 ${failures.length} 条没导成：${failures.first}'}',
    );
  } else if (batchSummaries.isNotEmpty) {
    await _showImportMessageDialog(context, '没导成', batchSummaries.join('\n'));
  } else if (failures.isNotEmpty) {
    await _showImportMessageDialog(context, '没导成', failures.first);
  }
  return SiteImportFlowResult(importedIds);
}

/// 口令/链接共用的单行（口令多行）输入框：确认回文本、取消回 null。
Future<String?> _promptHikerText(
  BuildContext context, {
  required String title,
  required String hint,
  required String actionLabel,
  String initialText = '',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _HikerTextPromptDialog(
      title: title,
      hint: hint,
      actionLabel: actionLabel,
      initialText: initialText,
    ),
  );
}

/// 输入框弹窗本体：controller 归 State 管、随弹窗真正销毁才
/// dispose。旧写法 showDialog 一返回就 dispose，退场动画还在
/// build TextField 时撞「used after being disposed」。
class _HikerTextPromptDialog extends StatefulWidget {
  const _HikerTextPromptDialog({
    required this.title,
    required this.hint,
    required this.actionLabel,
    required this.initialText,
  });

  final String title;
  final String hint;
  final String actionLabel;
  final String initialText;

  @override
  State<_HikerTextPromptDialog> createState() => _HikerTextPromptDialogState();
}

class _HikerTextPromptDialogState extends State<_HikerTextPromptDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialText,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      key: const ValueKey('hiker-import-text-dialog'),
      title: Text(
        widget.title,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: TextField(
        key: const ValueKey('hiker-import-text-field'),
        controller: _controller,
        maxLines: 5,
        minLines: 1,
        style: const TextStyle(fontSize: 14),
        decoration: InputDecoration(
          hintText: widget.hint,
          hintStyle: const TextStyle(fontSize: 13),
          border: const OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('hiker-import-text-cancel'),
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('hiker-import-text-ok'),
          onPressed: () => Navigator.pop(context, _controller.text),
          child: Text(widget.actionLabel),
        ),
      ],
    );
  }
}

/// 进度文案节流（12.95 导入加速）：901 个文件逐个刷进度框会把
/// UI 线程耗在重建上；最多约每 120ms 刷一次，最后一项必刷。
class _ProgressThrottle {
  _ProgressThrottle(this.label);

  final ValueNotifier<String> label;
  int _lastMs = 0;

  void update(int index, int total, String fileName) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (index + 1 < total && now - _lastMs < 120) return;
    _lastMs = now;
    label.value = '正在导入 第 ${index + 1}/$total 个：$fileName';
  }
}

/// 本地多选支路：选文件（多选）→ 进度框（第 i/N 个：文件名）→
/// 逐个登记 → 汇总框（成功/失败计数 + 未成功文件名与原因）。
Future<SiteImportFlowResult> _importLocalFilesFlow(
  BuildContext context, {
  ContentType? importZone,
}) async {
  List<PickedTextFile> files;
  try {
    files = await pickTextFiles(
      label: '本地源文件',
      extensions: kLocalImportExtensions,
      mimeTypes: kLocalImportMimeTypes,
    );
  } catch (e) {
    if (context.mounted) {
      await _showImportMessageDialog(context, '选文件失败', importFailureZh(e));
    }
    return const SiteImportFlowResult([]);
  }
  if (files.isEmpty || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  final progressLabel = ValueNotifier<String>(
    '正在导入 第 1/${files.length} 个：${files.first.name}',
  );
  final navigator = Navigator.of(context);
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => XpAlertDialog(
        key: const ValueKey('site-import-progress-dialog'),
        content: Row(
          children: [
            CircularProgressIndicator(color: XpPalette.iconAccent),
            const SizedBox(width: 16),
            Expanded(
              child: ValueListenableBuilder<String>(
                valueListenable: progressLabel,
                builder: (_, label, _) =>
                    Text(label, style: const TextStyle(fontSize: 14)),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  final throttle = _ProgressThrottle(progressLabel);
  LocalImportBatchResult batch;
  try {
    batch = await LocalFileImportService.instance.importPickedFiles(
      files,
      onProgress: throttle.update,
      forcedContentType: importZone,
    );
  } finally {
    // 关进度框（它在导航栈顶）。
    navigator.pop();
  }
  if (!context.mounted) return SiteImportFlowResult(batch.importedSiteIds);
  await _showImportMessageDialog(context, '批量导入结果', batch.summaryText);
  return SiteImportFlowResult(batch.importedSiteIds);
}

/// 绑定文件夹支路：路径框（预填上次绑定、默认 MYTV/py）→
/// 扫描 .py 批量导入（进度框第 i/N 个）→ 汇总框。读不到
/// 文件夹时先弹既有全部文件访问权限提醒，再报原因。
Future<SiteImportFlowResult> _importPyFolderFlow(
  BuildContext context, {
  ContentType? importZone,
}) async {
  final prefs = await SharedPreferences.getInstance();
  if (!context.mounted) return const SiteImportFlowResult([]);
  final controller = TextEditingController(
    text: prefs.getString(kPyFolderImportPathKey) ?? kDefaultPyFolderPath,
  );
  final folderPath = await showDialog<String>(
    context: context,
    builder: (dialogContext) => XpAlertDialog(
      key: const ValueKey('site-import-pyfolder-dialog'),
      title: const Text(
        '绑定文件夹批量导入',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: TextField(
        key: const ValueKey('site-import-pyfolder-path'),
        controller: controller,
        style: const TextStyle(fontSize: 14),
        decoration: const InputDecoration(
          labelText: 'py 文件夹路径',
          hintText: kDefaultPyFolderPath,
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('site-import-pyfolder-cancel'),
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('site-import-pyfolder-ok'),
          onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
          child: const Text('导入'),
        ),
      ],
    ),
  );
  controller.dispose();
  if (folderPath == null || folderPath.isEmpty || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  await prefs.setString(kPyFolderImportPathKey, folderPath);
  // 先扫描出文件列表勾选（默认全选，可全选/反选），再导入选中。
  List<String> scanned;
  try {
    scanned = await LocalFileImportService.instance.scanPyFolder(folderPath);
  } catch (e) {
    if (context.mounted && isAllFilesAccessDeniedError(e)) {
      await AllFilesAccessPromptCoordinator.instance.maybeShow(
        context,
        scene: AllFilesAccessPromptScene.externalLibrary,
      );
    }
    if (context.mounted) {
      await _showImportMessageDialog(
        context,
        '导入失败',
        e is StateError ? e.message : importFailureZh(e),
      );
    }
    return const SiteImportFlowResult([]);
  }
  if (!context.mounted) return const SiteImportFlowResult([]);
  final selected = await showDialog<List<String>>(
    context: context,
    builder: (_) => _PyFolderPickDialog(paths: scanned),
  );
  if (selected == null || selected.isEmpty || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  final progressLabel = ValueNotifier<String>('正在导入…');
  final navigator = Navigator.of(context);
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => XpAlertDialog(
        key: const ValueKey('site-import-pyfolder-progress'),
        content: Row(
          children: [
            CircularProgressIndicator(color: XpPalette.iconAccent),
            const SizedBox(width: 16),
            Expanded(
              child: ValueListenableBuilder<String>(
                valueListenable: progressLabel,
                builder: (_, label, _) =>
                    Text(label, style: const TextStyle(fontSize: 14)),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  LocalImportBatchResult? batch;
  Object? failure;
  try {
    batch = await LocalFileImportService.instance.importPyFiles(
      selected,
      onProgress: _ProgressThrottle(progressLabel).update,
      forcedContentType: importZone,
    );
  } catch (e) {
    failure = e;
  } finally {
    navigator.pop();
  }
  if (!context.mounted) {
    return SiteImportFlowResult(batch?.importedSiteIds ?? const []);
  }
  if (failure != null) {
    if (isAllFilesAccessDeniedError(failure)) {
      await AllFilesAccessPromptCoordinator.instance.maybeShow(
        context,
        scene: AllFilesAccessPromptScene.externalLibrary,
      );
    }
    if (context.mounted) {
      await _showImportMessageDialog(
        context,
        '导入失败',
        failure is StateError ? failure.message : importFailureZh(failure),
      );
    }
    return const SiteImportFlowResult([]);
  }
  await _showImportMessageDialog(context, '批量导入结果', batch!.summaryText);
  return SiteImportFlowResult(batch.importedSiteIds);
}

/// py 文件列表勾选框：默认全选，全选/反选一键切换，确认回
/// 选中路径列表、取消回 null。
class _PyFolderPickDialog extends StatefulWidget {
  const _PyFolderPickDialog({required this.paths});

  final List<String> paths;

  @override
  State<_PyFolderPickDialog> createState() => _PyFolderPickDialogState();
}

class _PyFolderPickDialogState extends State<_PyFolderPickDialog> {
  late final Set<String> _selected = {...widget.paths};

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      key: const ValueKey('site-import-pyfolder-pick-dialog'),
      title: Text(
        '选择要导入的 py（已选 ${_selected.length}/${widget.paths.length}）',
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                TextButton(
                  key: const ValueKey('site-import-pyfolder-select-all'),
                  onPressed: () =>
                      setState(() => _selected.addAll(widget.paths)),
                  child: const Text('全选'),
                ),
                TextButton(
                  key: const ValueKey('site-import-pyfolder-invert'),
                  onPressed: () => setState(() {
                    final inverted = widget.paths
                        .where((p) => !_selected.contains(p))
                        .toSet();
                    _selected
                      ..clear()
                      ..addAll(inverted);
                  }),
                  child: const Text('反选'),
                ),
              ],
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: widget.paths.length,
                itemBuilder: (_, i) {
                  final path = widget.paths[i];
                  return CheckboxListTile(
                    key: ValueKey('site-import-pyfolder-item-$i'),
                    dense: true,
                    value: _selected.contains(path),
                    title: Text(
                      path.split('/').last,
                      style: const TextStyle(fontSize: 14),
                    ),
                    subtitle: Text(
                      path,
                      style: const TextStyle(fontSize: 11),
                      overflow: TextOverflow.ellipsis,
                    ),
                    onChanged: (checked) => setState(() {
                      if (checked ?? false) {
                        _selected.add(path);
                      } else {
                        _selected.remove(path);
                      }
                    }),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('site-import-pyfolder-pick-cancel'),
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('site-import-pyfolder-pick-ok'),
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, [
                  for (final path in widget.paths)
                    if (_selected.contains(path)) path,
                ]),
          child: const Text('导入选中'),
        ),
      ],
    );
  }
}

/// 远程配置支路：「添加接口」框（配置名称选填 + 接口地址 +
/// 选择本地文件二选一）→ 整批登记 → 成功弹「已导入「{名}」」；
/// 失败原因写回框内（弹窗层级上 SnackBar 会被盖住），不关框、
/// 可改了重试。
Future<SiteImportFlowResult> _importRemoteConfigFlow(
  BuildContext context,
) async {
  final outcome =
      await showDialog<
        ({List<String> ids, String name, String summary, List<String> warnings})
      >(context: context, builder: (_) => const _RemoteConfigDialog());
  if (outcome == null || !context.mounted) {
    return const SiteImportFlowResult([]);
  }
  final lines = <String>[
    '已导入「${outcome.name}」',
    if (outcome.summary.isNotEmpty) outcome.summary,
    for (final warning in outcome.warnings) '· $warning',
  ];
  await _showImportMessageDialog(context, '导入完成', lines.join('\n'));
  return SiteImportFlowResult(outcome.ids);
}

Future<void> _showImportMessageDialog(
  BuildContext context,
  String title,
  String message,
) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => XpAlertDialog(
      key: const ValueKey('site-import-message-dialog'),
      title: Text(
        title,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: Text(message, style: const TextStyle(fontSize: 14)),
      actions: [
        TextButton(
          key: const ValueKey('site-import-message-ok'),
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}

/// 「添加接口」专用的失败原因：接口这条链抛的 FormatException /
/// StateError 里带的就是给人看的中文（「接口文件下载失败」「md5 校验
/// 不通过」…），不能过 [importFailureZh]——那个对 FormatException 一律
/// 回「文件内容有损坏或编码不对」，用户贴个网址看到这句只会更懵。
String _interfaceFailureZh(Object error) {
  if (error is FormatException) {
    final message = error.message.toString().trim();
    if (message.isNotEmpty) return message;
  }
  if (error is StateError) {
    final message = error.message.trim();
    if (message.isNotEmpty) return message;
  }
  return importFailureZh(error);
}

/// 「添加接口」框（远程配置）：三口——配置名称（选填）、接口
/// 地址、选择本地文件（与地址二选一，选后显示文件名）；底部
/// 说明同时讲清四种能用的地址（JSON 配置 / 猫源 js / .js.md5 /
/// 本地 JSON 与 js 文件）。提交走 [installInterfaceAddress] /
/// [installInterfaceLocalFile] 自动认形态：JSON 配置按站展开，
/// js 猫源按 `meta.key` 逐站登记，不再一律按 JSON 解析。
class _RemoteConfigDialog extends StatefulWidget {
  const _RemoteConfigDialog();

  @override
  State<_RemoteConfigDialog> createState() => _RemoteConfigDialogState();
}

class _RemoteConfigDialogState extends State<_RemoteConfigDialog> {
  final _nameController = TextEditingController();
  final _urlController = TextEditingController();

  /// 选到的本地文件（与接口地址二选一，选了文件就用文件）。
  ({String name, String content})? _pickedFile;
  String _error = '';
  bool _submitting = false;

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _pickLocalFile() async {
    try {
      final picked = await pickTextFile(
        label: '配置文件或接口文件',
        extensions: const ['json', 'txt', 'js', 'md5'],
      );
      if (picked == null || !mounted) return;
      setState(() {
        _pickedFile = picked;
        _urlController.clear();
        _error = '';
      });
    } catch (e) {
      if (mounted) {
        setState(() => _error = '选文件失败：${_interfaceFailureZh(e)}');
      }
    }
  }

  Future<void> _submit() async {
    final url = _urlController.text.trim();
    final picked = _pickedFile;
    if (picked == null && url.isEmpty) {
      setState(() => _error = '填一个配置地址，或选一个本地配置文件');
      return;
    }
    setState(() {
      _submitting = true;
      _error = '';
    });
    try {
      final registry = SourceRegistry.instance;
      final name = _nameController.text.trim();
      final result = picked != null
          ? await installInterfaceLocalFile(
              registry: registry,
              name: name,
              content: picked.content,
              fileName: picked.name,
            )
          : await installInterfaceAddress(
              registry: registry,
              name: name,
              rawUrl: url,
            );
      if (!mounted) return;
      Navigator.pop(context, (
        ids: result.ids,
        name: result.name,
        summary: result.summary,
        warnings: result.warnings,
      ));
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = _interfaceFailureZh(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final picked = _pickedFile;
    return XpAlertDialog(
      key: const ValueKey('site-import-remote-dialog'),
      title: const Text(
        '添加接口',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('site-import-remote-name'),
              controller: _nameController,
              style: const TextStyle(fontSize: 14),
              decoration: const InputDecoration(labelText: '配置名称（选填）'),
            ),
            TextField(
              key: const ValueKey('site-import-remote-url'),
              controller: _urlController,
              style: const TextStyle(fontSize: 14),
              decoration: const InputDecoration(
                labelText: '接口地址',
                hintText: '配置地址 / 猫源 js 地址',
              ),
              onChanged: (value) {
                // 地址与本地文件二选一：手填地址后清掉已选文件。
                if (value.trim().isNotEmpty && _pickedFile != null) {
                  setState(() => _pickedFile = null);
                }
              },
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                OutlinedButton(
                  key: const ValueKey('site-import-remote-pick'),
                  onPressed: _submitting ? null : _pickLocalFile,
                  child: const Text('选择本地文件'),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    picked?.name ?? '',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '在线可填 TVBox 配置（config.json）、猫源 js 地址（index.js）、'
              '校验地址（index.js.md5）或整包 .zip；也能选本地 JSON、js 文件。',
              style: TextStyle(fontSize: 12),
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                _error,
                key: const ValueKey('site-import-remote-error'),
                style: TextStyle(color: XpPalette.destructiveInk, fontSize: 13),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('site-import-remote-cancel'),
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('site-import-remote-submit'),
          onPressed: _submitting ? null : _submit,
          child: Text(_submitting ? '添加中…' : '添加'),
        ),
      ],
    );
  }
}
