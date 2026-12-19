import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'builtin_site_modules.dart';
import 'fxp/plugin_market_store.dart';
import 'public_folder.dart';
import 'source_detect.dart';
import 'source_registry.dart';

/// 源检测判死自动卸载（12.95 用户令「源检测 检测死链无法打开无法
/// 播放自动卸载删除」）。
///
/// 口径：
/// - 全链检测（2026-12-18 取流口径）：分类 → 列表 → 详情选集 →
///   取流 → 流验证，取流成功能播放才算成功，走
///   [SourceDetectService.detect] 验播放；
/// - 多轮复核：单轮失败不删，连续 [rounds] 轮全失败才判死；
///   任一轮取流成功即活，部分/未判不判死；
/// - 盾挡/验证类失败（403、Cloudflare、验证码…）判「无法判定」
///   不删——站还活着，只是挡检测；
/// - 整批多数站都是连接类失败时按断网论，整批不删（防断网
///   一键清库）；
/// - 判死站真卸载（2026-12-18 用户令）：内置站卸载摘登记记
///   墓碑、导入 py 连同手机根目录源文件一起删、扩展区海阔/
///   市场插件同理，出清单报告（删了哪些、原因），中途可停、
///   已删如实列。网盘站是登录态站、不卸载。
enum PurgeVerdict { alive, dead, unknown }

/// 单站多轮结果归类（纯函数，单测覆盖）。
PurgeVerdict purgeVerdictOf(List<DetectOutcome> rounds) {
  if (rounds.isEmpty) return PurgeVerdict.unknown;
  for (final outcome in rounds) {
    // 只有取流成功算活；部分（未算成功）不判死也不算活。
    if (outcome.state == DetectState.ok) {
      return PurgeVerdict.alive;
    }
  }
  // 盾挡/验证：任一轮命中就不判死。
  for (final outcome in rounds) {
    if (_looksShielded(outcome)) return PurgeVerdict.unknown;
  }
  // 壳侧失败（客户端建不出来/代码文件缺失/jar 指纹或类对不上/
  // 运行时未就绪）：这是 app 链路或装载状态坏，不是站点死了，
  // 任一轮命中就不判死——否则一次装载事故会被源检测放大成
  // 整批活站被卸载（2026-12-16 分片D定根）。
  for (final outcome in rounds) {
    if (purgeLooksShellFailure(outcome)) return PurgeVerdict.unknown;
  }
  if (rounds.every((o) => o.state == DetectState.dead)) {
    return PurgeVerdict.dead;
  }
  return PurgeVerdict.unknown;
}

bool _looksShielded(DetectOutcome outcome) {
  final text = [
    outcome.detail,
    for (final step in outcome.steps) step.detail,
  ].join(' ').toLowerCase();
  return text.contains('403') ||
      text.contains('429') ||
      text.contains('cloudflare') ||
      text.contains('captcha') ||
      text.contains('验证码') ||
      text.contains('人机') ||
      text.contains('盾') ||
      text.contains('过盾') ||
      text.contains('challenge') ||
      text.contains('just a moment') ||
      text.contains('attention required') ||
      text.contains('checking your browser') ||
      text.contains('verify you are human') ||
      text.contains('cf-challenge') ||
      text.contains('challenge-platform') ||
      text.contains('enable javascript');
}

/// 连接类失败（断网/抖动特征）：整批占比过高时不删。
bool purgeLooksNetworkFailure(DetectOutcome outcome) {
  final text = [
    outcome.detail,
    for (final step in outcome.steps) step.detail,
  ].join(' ').toLowerCase();
  return text.contains('socket') ||
      text.contains('connection') ||
      text.contains('timed out') ||
      text.contains('timeout') ||
      text.contains('超时') ||
      text.contains('network') ||
      text.contains('连接') ||
      text.contains('remote end closed') ||
      text.contains('handshake') ||
      text.contains('dns') ||
      text.contains('failed host lookup') ||
      text.contains('failed to resolve') ||
      text.contains('name or service not known') ||
      text.contains('ssl') ||
      text.contains('certificate') ||
      text.contains('proxyerror') ||
      text.contains('proxy error') ||
      text.contains('bad gateway') ||
      text.contains('service unavailable') ||
      text.contains('gateway timeout') ||
      text.contains('http 502') ||
      text.contains('http 503') ||
      text.contains('http 504') ||
      text.contains('remote disconnected') ||
      text.contains('broken pipe') ||
      text.contains('eof occurred') ||
      text.contains('请求不通') ||
      text.contains('无网络');
}

/// 壳侧失败特征：失败在 app 链路/装载状态，不在站点本身。
/// 这类结果一律「无法判定」不判死（见 purgeVerdictOf）。
bool purgeLooksShellFailure(DetectOutcome outcome) {
  final text = [
    outcome.detail,
    for (final step in outcome.steps) step.detail,
  ].join(' ').toLowerCase();
  return text.contains('客户端建不出来') ||
      text.contains('站源当前不可用') ||
      text.contains('py 文件不存在') ||
      text.contains('js 文件不存在') ||
      text.contains('书源文件不存在') ||
      text.contains('缺少 jar 规格') ||
      text.contains('缺少插件指针') ||
      text.contains('jar md5') ||
      text.contains('jar 文件不存在') ||
      text.contains('未找到站点类') ||
      text.contains('运行时未就绪') ||
      text.contains('桥未就绪') ||
      text.contains('检测出错') ||
      text.contains('检测异常');
}

/// 回收站 zone 口径：内置站 builtin（清空真删模块）、指针型
/// 插件站 plugin（清空卸插件本体防对账复活）、其余 import。
String purgeRecycleZoneOf(SourceEntry? entry) {
  if (entry == null) return 'import';
  // zone 以登记行权威标记为准（siteZoneOfEntry）：插件库装的
  // sqlManaged 行归 plugin，不许按「sqlManaged=内置」误归
  // builtin——误归后清空回收站会走 uninstallBuiltinSite 真删
  // 内置同站模块，连累内置区（2026-12-16 分片D定根）。
  final zone = siteZoneOfEntry(entry);
  if (zone != 'import') return zone;
  if (entry.kind == SourceKind.builtinDrama || entry.extra['seedId'] != null) {
    return 'builtin';
  }
  return 'import';
}

/// 市场已装插件登记行判定（2026-12-19 用户令自动删除）：
/// 插件区行且带 pluginId 才算。站点合集 sqlManaged 行无
/// pluginId 的不算市场单站插件，不整包动（合集护栏）。
bool isMarketPluginEntry(SourceEntry entry) {
  final pluginId = entry.extra['pluginId'] as String? ?? '';
  return pluginId.isNotEmpty &&
      siteZoneOfEntry(entry) == 'plugin' &&
      entry.kind != SourceKind.cloudDrive;
}

enum MarketAutoDeleteMode { none, wholePlugin, rowOnly }

/// 市场插件自动删除方式（纯函数，单测覆盖）：同插件全部登记
/// 行都在本批确认判死集合里才整包删除（卸登记+删包文件+摘
/// 已装记录）；还有同插件站未判死只摘死站行，不连累活站；
/// 合集/核心/工具/模块包永不整包删。
MarketAutoDeleteMode marketAutoDeleteModeOf(
  SourceEntry entry, {
  required Set<String> siblingIds,
  required Set<String> confirmedIds,
}) {
  if (!isMarketPluginEntry(entry)) return MarketAutoDeleteMode.none;
  final pluginId = entry.extra['pluginId'] as String;
  if (marketAutoPurgeWholeRefused(pluginId)) {
    return MarketAutoDeleteMode.rowOnly;
  }
  final siblings = siblingIds.isEmpty ? {entry.id} : siblingIds;
  return siblings.every(confirmedIds.contains)
      ? MarketAutoDeleteMode.wholePlugin
      : MarketAutoDeleteMode.rowOnly;
}

/// 自动删除记录落盘键（删了哪些/原因，事后可查不静默删）。
const String marketAutoPurgeLogKey = 'market_auto_purge_log_v1';

/// 删除记录编码（纯函数）：新记录在前，上限 200 条。
String encodeMarketAutoPurgeLog(
  List<Map<String, String>> existing,
  List<Map<String, String>> added,
) {
  final merged = [...added, ...existing];
  return jsonEncode(merged.take(200).toList());
}

Future<void> _recordAutoPurgeLog(DetectCleanupResult result) async {
  if (result.removed.isEmpty) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(marketAutoPurgeLogKey);
    var existing = <Map<String, String>>[];
    if (raw != null && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        existing = [
          for (final row in decoded)
            if (row is Map)
              row.map((k, v) => MapEntry('$k', '$v')),
        ];
      }
    }
    final now = DateTime.now().toIso8601String();
    await prefs.setString(
      marketAutoPurgeLogKey,
      encodeMarketAutoPurgeLog(existing, [
        for (final r in result.removed)
          {
            'at': now,
            'id': r.id,
            'name': r.name,
            'action': r.action,
            'detail': r.detail,
          },
      ]),
    );
  } catch (_) {
    // 记录落盘失败不挡删除结论，报告清单照常给调用方提示。
  }
}

/// 一轮检测确认失败自动卸载/删除结果（报告列明清单计数）。
class DetectCleanupResult {
  const DetectCleanupResult({
    required this.removed,
    required this.networkAbort,
    required this.shieldedSkipped,
    required this.retestKept,
  });

  /// 已卸载/删除清单：站名 + 动作（内置卸载/删 py 文件/插件卸载
  /// 等）+ 明细（失败原因、删掉的文件路径）。
  final List<({String id, String name, String action, String detail})> removed;

  /// 整批连接失败占比过高按断网论，一个没动。
  final bool networkAbort;

  /// 盾挡/壳侧失败跳过数（未判，不卸载）。
  final int shieldedSkipped;

  /// 复测后活了/未判、保留的失败站数。
  final int retestKept;

  List<String> get removedIds => [for (final r in removed) r.id];
}

/// 导入 py 源文件可删路径校验（纯函数，单测覆盖）：只删登记指向
/// 的 .py 文件本身——绝对路径、扩展名 .py、规范化后落在允许根
/// 目录内（手机根目录/应用目录）、不是根目录本身。目录、非 py、
/// 路径穿越出根一律不删。
bool isDeletableImportedPyPath(String path, List<String> allowedRoots) {
  final trimmed = path.trim();
  if (trimmed.isEmpty || !trimmed.toLowerCase().endsWith('.py')) return false;
  if (!trimmed.startsWith('/')) return false;
  final normalized = _normalizePath(trimmed);
  if (normalized == null) return false;
  for (final root in allowedRoots) {
    final normalizedRoot = _normalizePath(root.trim());
    if (normalizedRoot == null) continue;
    if (normalized.startsWith('$normalizedRoot/')) return true;
  }
  return false;
}

/// 路径规范化：折叠 . 与 ..，穿越到根外回 null。
String? _normalizePath(String path) {
  final parts = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
      continue;
    }
    parts.add(part);
  }
  if (parts.isEmpty) return null;
  return '/${parts.join('/')}';
}

/// 取流检测确认失败自动卸载/删除（2026-12-18 用户令：「检测失败
/// 内置的站点就卸载，导入的 py 站点根据路径连同手机根目录路径的
/// 文件一起删除」，扩展区海阔/市场插件同理）。
///
/// 安全口径：只有 [DetectState.dead]（取流链确定性失败）进复测，
/// 复测两轮（连首轮共三轮）全失败才动；超时未判、临时网络错误、
/// 盾挡、壳侧客户端建不出、网盘登录态站一律不动；整批连接失败
/// 占比过高按断网论整批不动。内置站卸载摘登记记墓碑（内置热
/// 更新不带回）；导入 py 按登记路径删源文件（路径校验只删登记
/// 指向的 py 本身，手机根目录 MYTV/py 同名同内容副本一并删，
/// 不删目录不误删其他文件），删后摘登记。
Future<DetectCleanupResult> cleanupConfirmedDeadOutcomes(
  List<DetectOutcome> outcomes, {
  SourceEntry? Function(String id)? lookup,
  Future<DetectOutcome> Function(SourceEntry entry)? detectOne,
  Future<({String action, String detail})> Function(SourceEntry entry)?
  uninstallOne,
  List<String>? allowedRoots,

  /// 只自动删除插件市场已装插件（2026-12-19 用户令）：源检测
  /// 跑完自动触发走这一口，内置/导入源仍走手动失败删除，
  /// 不扩大自动删除范围。断网占比仍按整批结果算。
  bool marketOnly = false,
}) async {
  final dead = [
    for (final outcome in outcomes)
      if (outcome.state == DetectState.dead) outcome,
  ];
  if (dead.isEmpty) {
    return const DetectCleanupResult(
      removed: [],
      networkAbort: false,
      shieldedSkipped: 0,
      retestKept: 0,
    );
  }
  final networkFails = outcomes.where(purgeLooksNetworkFailure).length;
  if (outcomes.length >= 5 &&
      networkFails / outcomes.length > SourcePurgeService.networkAbortRatio) {
    return const DetectCleanupResult(
      removed: [],
      networkAbort: true,
      shieldedSkipped: 0,
      retestKept: 0,
    );
  }
  SourceEntry? find(String id, String name) {
    if (lookup != null) return lookup(id);
    final registry = SourceRegistry.instance;
    final found =
        registry.customById(id) ??
        registry.builtinEntries().where((e) => e.id == id).firstOrNull;
    if (found != null) return found;
    if (id.startsWith('hiker:')) {
      return SourceEntry(
        id: id,
        name: name,
        kind: SourceKind.builtinDrama,
        extra: const {'hiker': true},
      );
    }
    return null;
  }

  var shielded = 0;
  final targets = <SourceEntry>[];
  final reasonOf = <String, String>{};
  final seen = <String>{};
  for (final outcome in dead) {
    if (_looksShielded(outcome) || purgeLooksShellFailure(outcome)) {
      shielded++;
      continue;
    }
    if (!seen.add(outcome.siteId)) continue;
    final entry = find(outcome.siteId, outcome.name);
    if (entry == null || entry.kind == SourceKind.cloudDrive) continue;
    // 壳核心短剧常驻站（番茄/红果/镜像）检测判死也不删。
    if (BuiltinSiteModules.isResidentCoreSite(entry.id)) continue;
    if (marketOnly && !isMarketPluginEntry(entry)) continue;
    targets.add(entry);
    reasonOf[entry.id] = outcome.failReason.isEmpty
        ? outcome.detail
        : outcome.failReason;
  }
  if (targets.isEmpty) {
    return DetectCleanupResult(
      removed: const [],
      networkAbort: false,
      shieldedSkipped: shielded,
      retestKept: 0,
    );
  }

  // 复测两轮（连首轮共三轮全失败才确认，慢网/临时错误任一轮
  // 出现即保留）。
  final report = await SourcePurgeService.run(
    targets,
    retestRounds: 2,
    detectOne: detectOne,
    deleteBatch: (_) async => 0,
  );
  if (report.networkAbort) {
    return DetectCleanupResult(
      removed: const [],
      networkAbort: true,
      shieldedSkipped: shielded,
      retestKept: targets.length,
    );
  }
  final confirmed = [for (final site in report.deleted) site.entry];
  final confirmedIds = {for (final entry in confirmed) entry.id};
  final removed = <({String id, String name, String action, String detail})>[];
  for (final entry in confirmed) {
    final result = uninstallOne != null
        ? await uninstallOne(entry)
        : await _uninstallConfirmedEntry(
            entry,
            allowedRoots: allowedRoots,
            confirmedIds: confirmedIds,
          );
    removed.add((
      id: entry.id,
      name: entry.name,
      action: result.action,
      detail: '${reasonOf[entry.id] ?? ''} · ${result.detail}',
    ));
  }
  final result = DetectCleanupResult(
    removed: removed,
    networkAbort: false,
    shieldedSkipped: shielded,
    retestKept: targets.length - confirmed.length,
  );
  await _recordAutoPurgeLog(result);
  return result;
}

/// 源检测跑完自动删除失效的市场已装插件（2026-12-19 用户令
/// 「要自动删除」，不用再手动点失败删除）：只动市场插件，
/// 多轮复核全失败（域名通播放不通同判死）才删，盾挡/未判/
/// 网络异常/断网整批不删防误杀，删除清单落记录并回给调用方
/// 提示。内置/导入/本地源不在本口自动删，仍走手动失败删除。
Future<DetectCleanupResult> autoPurgeDeadMarketPlugins(
  List<DetectOutcome> outcomes, {
  SourceEntry? Function(String id)? lookup,
  Future<DetectOutcome> Function(SourceEntry entry)? detectOne,
  Future<({String action, String detail})> Function(SourceEntry entry)?
  uninstallOne,
}) {
  return cleanupConfirmedDeadOutcomes(
    outcomes,
    lookup: lookup,
    detectOne: detectOne,
    uninstallOne: uninstallOne,
    marketOnly: true,
  );
}

/// 真卸载一个确认失败站，按形态分路并回动作与明细。
Future<({String action, String detail})> _uninstallConfirmedEntry(
  SourceEntry entry, {
  List<String>? allowedRoots,
  Set<String>? confirmedIds,
}) async {
  final registry = SourceRegistry.instance;
  await registry.load();
  // 市场已装插件自动删除（2026-12-19 用户令）：同插件全站
  // 判死走市场整包卸载（摘登记+删包文件+摘已装记录，不复活）；
  // 同插件还有活站只摘死站行。整包对不上已装账（侧载/存量）
  // 落回下方按形态卸载并清包目录。
  if (isMarketPluginEntry(entry)) {
    final pluginId = entry.extra['pluginId'] as String;
    final siblingIds = {
      for (final row in registry.custom)
        if (row.extra['pluginId'] == pluginId) row.id,
    };
    final mode = marketAutoDeleteModeOf(
      entry,
      siblingIds: siblingIds,
      confirmedIds: confirmedIds ?? {entry.id},
    );
    if (mode == MarketAutoDeleteMode.rowOnly) {
      await registry.removeCustomBatch([entry.id]);
      return (
        action: '市场插件失效站删除',
        detail: '同插件其余站未判死，只摘本站登记与源文件，插件保留',
      );
    }
    if (mode == MarketAutoDeleteMode.wholePlugin) {
      final outcome = await PluginMarketStore.instance
          .uninstallByPluginIdForAutoPurge(pluginId, name: entry.name);
      if (outcome != null) {
        // 市场卸载后登记行仍残留（对账时序）时兜底摘净。
        if (registry.customById(entry.id) != null) {
          await registry.uninstallSiteEntry(entry.id);
        }
        return (
          action: '市场插件自动删除',
          detail: '${outcome.message}，包文件与已装记录已删，重启不复活',
        );
      }
    }
  }
  if (entry.id.startsWith('hiker:') || entry.extra['hiker'] == true) {
    await registry.uninstallSiteEntry(entry.id);
    return (action: '海阔规则卸载', detail: '扩展区规则已删，重启不复活');
  }
  switch (entry.kind) {
    case SourceKind.builtinDrama:
      // 内置站：删模块文件 + 记墓碑 + 摘平行登记行，内置热更新
      // 对账不带回。
      await registry.uninstallBuiltinSite(entry.id);
      if (registry.customById(entry.id) != null) {
        await registry.removeCustomBatch([entry.id]);
      }
      return (action: '内置站卸载', detail: '已摘登记记墓碑，热更新不带回');
    case SourceKind.hopePlugin:
    case SourceKind.idjPlugin:
    case SourceKind.wasmPlugin:
      await registry.uninstallSiteEntry(entry.id);
      await _deleteMarketPackageDir(entry);
      return (action: '插件卸载', detail: '市场插件本体已卸，登记已摘');
    case SourceKind.pyImport:
      final roots = allowedRoots ?? await _defaultAllowedRoots();
      final deletedPaths = await _deleteImportedPyFiles(entry, roots);
      // 摘登记记墓碑（内置/种子/站点库行不复活）；文件已按校验
      // 删完，登记摘除不再默认删文件防绕过校验。
      await registry.removeCustomBatch([entry.id], deletePyFiles: false);
      await _deleteMarketPackageDir(entry);
      return (
        action: isMarketPluginEntry(entry) ? '市场插件自动删除' : '导入 py 删除',
        detail: deletedPaths.isEmpty
            ? '登记已摘（源文件路径未过校验或已不在，未删文件）'
            : '登记已摘，源文件已删：${deletedPaths.join('、')}',
      );
    default:
      // 其余导入/站点库行：摘登记记墓碑（sqlManaged/seed/builtin
      // 行对账不复活）；站点库内置行同内置口径。
      final wasBuiltin =
          entry.extra['builtin'] == true ||
          entry.extra['seedId'] != null ||
          entry.extra['sqlManaged'] == true;
      await registry.removeCustomBatch([entry.id]);
      await _deleteMarketPackageDir(entry);
      return (
        action: wasBuiltin
            ? '内置站卸载'
            : (isMarketPluginEntry(entry) ? '市场插件自动删除' : '导入站卸载'),
        detail: '已摘登记记墓碑，重启/热更新不复活',
      );
  }
}

/// 市场包落盘目录兜底清理：整包卸载对不上已装账时，登记摘掉
/// 后包目录 fxp_plugins/pluginId 一并删，不留残包。pluginId
/// 须是完整市场 id（含点）才拼路径，尾段形态（Hope）不拼。
Future<void> _deleteMarketPackageDir(SourceEntry entry) async {
  if (!isMarketPluginEntry(entry)) return;
  final pluginId = entry.extra['pluginId'] as String;
  if (!pluginId.contains('.') || pluginId.contains('/')) return;
  try {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/fxp_plugins/$pluginId');
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
}

/// 删导入 py 源文件：登记路径本身（校验过才删）+ 手机根目录
/// MYTV/py 下同名同内容副本一并删。只删文件本身，不删目录，
/// 符号链接指向根外不跟删。
Future<List<String>> _deleteImportedPyFiles(
  SourceEntry entry,
  List<String> allowedRoots,
) async {
  final registeredPath = entry.extra['path']?.toString().trim() ?? '';
  final deleted = <String>[];
  List<int>? registeredBytes;
  if (registeredPath.isNotEmpty &&
      isDeletableImportedPyPath(registeredPath, allowedRoots)) {
    final file = File(registeredPath);
    final type = await FileSystemEntity.type(
      registeredPath,
      followLinks: false,
    );
    if (type == FileSystemEntityType.file) {
      try {
        registeredBytes = await file.readAsBytes();
      } catch (_) {}
      try {
        await file.delete();
        deleted.add(registeredPath);
      } catch (_) {}
    }
  }
  // 手机根目录副本：登记路径是应用内副本时，根目录 MYTV/py 下
  // 同名文件若与登记文件同内容，就是导入原件，一并删除；内容
  // 不同不误删。
  final baseName = registeredPath.split('/').last;
  if (baseName.toLowerCase().endsWith('.py') && registeredBytes != null) {
    for (final root in allowedRoots) {
      final candidate =
          '${root.replaceAll(RegExp(r'/+$'), '')}/MYTV/py/$baseName';
      if (candidate == registeredPath) continue;
      if (!isDeletableImportedPyPath(candidate, allowedRoots)) continue;
      final type = await FileSystemEntity.type(candidate, followLinks: false);
      if (type != FileSystemEntityType.file) continue;
      try {
        final bytes = await File(candidate).readAsBytes();
        if (!_bytesEqual(bytes, registeredBytes)) continue;
        await File(candidate).delete();
        deleted.add(candidate);
      } catch (_) {}
    }
  }
  return deleted;
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 允许删 py 的根目录：手机根目录 + 应用支持/文档目录。
Future<List<String>> _defaultAllowedRoots() async {
  final roots = <String>{'/storage/emulated/0', '/sdcard'};
  try {
    roots.add(await PublicFolder.publicRoot());
  } catch (_) {}
  try {
    roots.add((await getApplicationSupportDirectory()).path);
  } catch (_) {}
  try {
    roots.add((await getApplicationDocumentsDirectory()).path);
  } catch (_) {}
  return roots.toList();
}

/// 旧口兼容：一键检测报告「卸载失效站」按钮口径，现走确认失败
/// 真卸载（复测共三轮、内置卸载记墓碑、导入 py 删源文件），
/// 不再只进回收站。返回 (卸载数, 是否断网中止, 盾挡跳过数)。
Future<({int removed, bool networkAbort, int shieldedSkipped})>
uninstallDeadOutcomes(
  List<DetectOutcome> outcomes, {
  SourceEntry? Function(String id)? lookup,
  Future<DetectOutcome> Function(SourceEntry entry)? detectOne,
}) async {
  final result = await cleanupConfirmedDeadOutcomes(
    outcomes,
    lookup: lookup == null ? null : (id) => lookup(id),
    detectOne: detectOne,
  );
  return (
    removed: result.removed.length,
    networkAbort: result.networkAbort,
    shieldedSkipped: result.shieldedSkipped,
  );
}

class PurgeSiteReport {
  const PurgeSiteReport({
    required this.entry,
    required this.verdict,
    required this.rounds,
    required this.deleted,
    required this.reason,
  });

  final SourceEntry entry;
  final PurgeVerdict verdict;
  final int rounds;
  final bool deleted;
  final String reason;
}

class PurgeReport {
  const PurgeReport({
    required this.sites,
    required this.cancelled,
    required this.networkAbort,
  });

  final List<PurgeSiteReport> sites;
  final bool cancelled;

  /// 整批连接失败占比过高、按断网论整批不删。
  final bool networkAbort;

  List<PurgeSiteReport> get deleted => sites.where((s) => s.deleted).toList();

  String get summaryText {
    final lines = <String>[
      if (networkAbort) '多数站点连接失败，疑似断网，本轮不删除任何站点',
      if (cancelled) '检测已中途停止，以下为已完成部分',
      '共检测 ${sites.length} 个站，确认失败自动卸载 ${deleted.length} 个',
      for (final site in deleted) '已卸载：${site.entry.name}（${site.reason}）',
      for (final site in sites)
        if (!site.deleted && site.verdict == PurgeVerdict.dead)
          '判死未删：${site.entry.name}（${site.reason}）',
    ];
    return lines.join('\n');
  }
}

/// 判死清理跑批：限并发、带进度、可取消。
class SourcePurgeService {
  SourcePurgeService._();

  /// 判死所需连续失效轮数。
  static const int rounds = 3;

  /// 并发上限（源码类站要起运行时，压着跑）。
  static const int concurrency = 4;

  /// 整批连接失败占比超过此值按断网论、不删。
  static const double networkAbortRatio = 0.6;

  static Future<PurgeReport> run(
    List<SourceEntry> targets, {
    int? retestRounds,
    void Function(int done, int total, String name)? onProgress,
    bool Function()? isCancelled,
    Future<DetectOutcome> Function(SourceEntry entry)? detectOne,
    Future<int> Function(List<String> ids)? deleteBatch,
  }) async {
    final detect =
        detectOne ??
        (entry) => SourceDetectService.detect(
          entry,
          deep: true,
          withRisk: false,
          verifyPlay: true,
        );
    final outcomes = <String, List<DetectOutcome>>{};
    var done = 0;
    var cursor = 0;

    Future<void> checkOne(SourceEntry entry) async {
      final roundsOfSite = <DetectOutcome>[];
      outcomes[entry.id] = roundsOfSite;
      for (var round = 0; round < (retestRounds ?? rounds); round++) {
        if (isCancelled?.call() ?? false) return;
        DetectOutcome outcome;
        try {
          outcome = await detect(entry).timeout(
            const Duration(seconds: 120),
            onTimeout: () => DetectOutcome(
              siteId: entry.id,
              name: entry.name,
              kindLabel: entry.kind.label,
              state: DetectState.none,
              passed: 0,
              total: 0,
              detail: '检测超时',
              ms: 0,
              steps: const [],
            ),
          );
        } catch (error) {
          outcome = DetectOutcome(
            siteId: entry.id,
            name: entry.name,
            kindLabel: entry.kind.label,
            state: DetectState.none,
            passed: 0,
            total: 0,
            detail: '检测异常：$error',
            ms: 0,
            steps: const [],
          );
        }
        roundsOfSite.add(outcome);
        // 任一轮活/盾挡就不用再复核。
        if (purgeVerdictOf(roundsOfSite) != PurgeVerdict.dead &&
            outcome.state != DetectState.dead) {
          break;
        }
        if (_looksShielded(outcome) || purgeLooksShellFailure(outcome)) break;
      }
      done++;
      onProgress?.call(done, targets.length, entry.name);
    }

    Future<void> worker() async {
      while (true) {
        if (isCancelled?.call() ?? false) return;
        final index = cursor++;
        if (index >= targets.length) return;
        await checkOne(targets[index]);
      }
    }

    final lanes = targets.length < concurrency ? targets.length : concurrency;
    if (lanes > 0) {
      await Future.wait([for (var i = 0; i < lanes; i++) worker()]);
    }
    final cancelled = isCancelled?.call() ?? false;

    // 断网保护：已检站里连接类失败占比过高，整批不删。
    final checked = outcomes.values.where((r) => r.isNotEmpty).toList();
    final networkFails = checked
        .where((r) => r.every(purgeLooksNetworkFailure))
        .length;
    final networkAbort =
        checked.length >= 5 &&
        networkFails / checked.length > networkAbortRatio;

    final reports = <PurgeSiteReport>[];
    final toDelete = <String>[];
    for (final entry in targets) {
      final roundsOfSite = outcomes[entry.id] ?? const <DetectOutcome>[];
      if (roundsOfSite.isEmpty) continue;
      final verdict = purgeVerdictOf(roundsOfSite);
      final lastDetail = roundsOfSite.last.detail;
      // 内置/导入/插件站判死同口径真卸载（2026-12-18 用户令）；
      // 网盘站是登录态站不卸载。
      final willDelete =
          verdict == PurgeVerdict.dead &&
          entry.kind != SourceKind.cloudDrive &&
          !networkAbort;
      if (willDelete) toDelete.add(entry.id);
      reports.add(
        PurgeSiteReport(
          entry: entry,
          verdict: verdict,
          rounds: roundsOfSite.length,
          deleted: willDelete,
          reason: verdict == PurgeVerdict.dead
              ? '${roundsOfSite.length} 轮全链失败：$lastDetail'
              : lastDetail,
        ),
      );
    }
    if (toDelete.isNotEmpty) {
      if (deleteBatch != null) {
        await deleteBatch(toDelete);
      } else {
        // 默认真卸载：内置摘登记记墓碑、导入 py 删源文件、
        // 插件卸本体（2026-12-18 用户令，不再只进回收站）。
        for (final entry in targets) {
          if (!toDelete.contains(entry.id)) continue;
          await _uninstallConfirmedEntry(
            entry,
            confirmedIds: toDelete.toSet(),
          );
        }
      }
    }
    return PurgeReport(
      sites: reports,
      cancelled: cancelled,
      networkAbort: networkAbort,
    );
  }
}
