// 演员库插件宿主接口（2026-12-31 用户批准整套插件化批1）：
// 壳侧宿主面定版，插件本体（批2/3 vpm dex）只经本文件
// 暴露的桥与契约调壳能力，不直读壳私有存储形状。
//
// 分工定版：
// - 库文件原地共用 documents/actress/女优库.db（导入槽），
//   零迁移；壳交接生效路径/激活记录/挂载登记给插件。
// - 在线导入认通用链同一条：索引条目
//   com.fanren.plugin.data.actress_db（市场面隐藏），
//   手动/在线共用同一导入槽/分发/激活账；origin 判据
//   见 actress_db_source（手动 slim3 不被自动更新顶替）。
// - 收藏按名键、历史壳级、计数服务端：插件经桥读写，
//   卸载不丢；磁力 P2P 引擎与 115 账号留壳，插件调桥。
// - 原生 ActressStoragePlugin.kt 留壳（SAF 通道
//   fqapp/actress_storage），插件经桥 storage.* 调用。
// - dex 侧入口：ModuleEnvironment.actress() ->
//   ActressHost.call(method, argsJson, callback)，Java
//   宿主转发 MethodChannel actressHostCall 到本桥，
//   仅演员库插件（com.fanren.actress）可调。
// 接口清单文档：工地报告 HOST_API.md（批2/3照此实现）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../actress/actress_db_import.dart';
import '../actress/actress_db_market.dart';
import '../actress/actress_db_package.dart';
import '../actress/actress_db_source.dart';
import '../actress/cross_play_fallback.dart';
import '../actress/import_job_service.dart';
import '../actress/mounted_library.dart';
import '../actress/actress_storage_access.dart';
import '../auth/tg_group_auth.dart';
import '../cloud_drive/cloud_drive_factory.dart';
import '../cloud_drive/magnet_p2p_engine.dart';
import 'actress_fav_store.dart';
import 'fav_dashboard.dart' show ActressFav;
import 'fxp/plugin_market_store.dart';
import 'library_store.dart';
import 'media_history_store.dart';
import 'midnight_gate.dart';
import 'site_library.dart';
import 'vpm_module.dart';

/// 卸载数据选项（默认保留）：文案写明保留约148MB库。
enum ActressUninstallDataOption {
  /// 只卸插件，数据库/挂载/收藏/历史全保留（默认）。
  keepData,

  /// 卸插件并删插件缓存，数据库等仍保留。
  deleteCache,

  /// 卸插件并删全部数据（库/挂载登记/收藏/历史/保留区）。
  deleteAll,
}

String actressUninstallOptionLabel(ActressUninstallDataOption option) =>
    switch (option) {
      ActressUninstallDataOption.keepData => '仅卸载插件（保留约148MB数据库、挂载、收藏与历史，重装认回）',
      ActressUninstallDataOption.deleteCache =>
        '卸载并删除插件缓存（保留约148MB数据库、挂载、收藏与历史）',
      ActressUninstallDataOption.deleteAll => '卸载并删除全部数据（数据库、挂载登记、收藏、历史一并删除）',
    };

/// 存量用户判定（纯函数）：有激活记录/导入库文件/挂载
/// 登记/女优收藏任一即存量，升级后自动下载安装演员库
/// 插件视为已装；全无是新用户，走插件市场自己装。
bool actressLegacyUser({
  required bool hasActivation,
  required bool hasImportedDb,
  required int mountedCount,
  required int favCount,
}) => hasActivation || hasImportedDb || mountedCount > 0 || favCount > 0;

/// 自动安装判定（纯函数）：存量 + 未装 + 没主动卸载过 +
/// 市场已有演员库插件条目才自动装；插件未上架（条目
/// 不在）静默不报错不弹窗，新用户永不自动装。
bool actressAutoInstallWanted({
  required bool legacy,
  required bool pluginInstalled,
  required bool userUninstalled,
  required bool marketEntryAvailable,
}) => legacy && !pluginInstalled && !userUninstalled && marketEntryAvailable;

/// 成人门三面可见判定（纯函数）：成人模块/条目门关时
/// 底栏、模块区、市场三面都不见；非成人恒可见。
bool actressGateVisible({required bool adult, required bool gateOn}) =>
    !adult || gateOn;

/// 一条插件推播线路（play 契约扩容）。
class VpmPlayLine {
  const VpmPlayLine({
    required this.label,
    required this.url,
    this.headers = const {},
  });

  final String label;
  final String url;
  final Map<String, String> headers;
}

/// play 契约扩容请求：多线路/headers/cover/bookId/起播
/// 位置。旧契约只有单 url+标题，解析兼容旧形（单线）。
class VpmPlayRequest {
  const VpmPlayRequest({
    required this.title,
    required this.cover,
    required this.bookId,
    required this.lines,
    required this.startIndex,
    required this.startPositionMs,
  });

  final String title;
  final String cover;
  final String bookId;
  final List<VpmPlayLine> lines;
  final int startIndex;
  final int startPositionMs;

  String get firstUrl => lines.isEmpty ? '' : lines.first.url;

  /// 从通道 args 解析：支持 requestJson（Java play(JSONObject)
  /// 透传）与平铺字段两形；lines 每条 {label/url/headers}，
  /// 缺 lines 时单 url 成一条线（旧模块不回归）。
  static VpmPlayRequest parse(Map<String, dynamic> args) {
    var raw = args;
    final requestJson = '${args['requestJson'] ?? ''}'.trim();
    if (requestJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(requestJson);
        if (decoded is Map) {
          raw = {...args, ...Map<String, dynamic>.from(decoded)};
        }
      } catch (_) {}
    }
    Map<String, String> headersOf(Object? value) {
      if (value is! Map) return const {};
      return {
        for (final e in value.entries)
          if ('${e.value}'.isNotEmpty) '${e.key}': '${e.value}',
      };
    }

    final lines = <VpmPlayLine>[];
    final rawLines = raw['lines'];
    if (rawLines is List) {
      for (final row in rawLines) {
        if (row is! Map) continue;
        final url = vpmPlayableUrl('${row['url'] ?? ''}');
        if (url.isEmpty) continue;
        lines.add(
          VpmPlayLine(
            label: '${row['label'] ?? row['name'] ?? '线路${lines.length + 1}'}',
            url: url,
            headers: headersOf(row['headers']),
          ),
        );
      }
    }
    if (lines.isEmpty) {
      final url = vpmPlayableUrl('${raw['url'] ?? ''}');
      if (url.isNotEmpty) {
        lines.add(
          VpmPlayLine(
            label: '${raw['lineLabel'] ?? '线路1'}',
            url: url,
            headers: headersOf(raw['headers']),
          ),
        );
      }
    }
    final startIndex = (raw['startIndex'] as num?)?.toInt() ?? 0;
    return VpmPlayRequest(
      title: '${raw['title'] ?? ''}'.trim(),
      cover: vpmPlayableUrl('${raw['cover'] ?? raw['poster'] ?? ''}'),
      bookId: '${raw['bookId'] ?? raw['id'] ?? ''}'.trim(),
      lines: lines,
      startIndex: lines.isEmpty ? 0 : startIndex.clamp(0, lines.length - 1),
      startPositionMs:
          (raw['startPositionMs'] as num?)?.toInt() ??
          (raw['positionMs'] as num?)?.toInt() ??
          0,
    );
  }
}

/// 线路起播地址加工：带原头经本地代理/去广告清洗，
/// 与演员库详情同口径（prepCrossPlayUrl），不裸链。
Future<String> actressPlayLineUrl(VpmPlayLine line) => prepCrossPlayUrl(
  CrossPlayLine(label: line.label, url: line.url, headers: line.headers),
);

/// 卸载确认弹窗（底栏长按/市场卸载共用）：默认保留
/// 数据，另给删缓存/删全部数据；选删全部且当前库是
/// 自导入（origin=import/legacy）时二次确认——自导入
/// 库删了找不回。回 null=取消。
Future<ActressUninstallDataOption?> showActressUninstallDialog(
  BuildContext context, {
  required String name,
  String version = '',
  required bool selfImportedDb,
}) async {
  var selected = ActressUninstallDataOption.keepData;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: const Text('卸载插件？'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                version.isEmpty
                    ? '卸载「$name」？页签会一起移除。'
                    : '卸载「$name」v$version？页签会一起移除。',
              ),
              const SizedBox(height: 8),
              for (final option in ActressUninstallDataOption.values)
                RadioListTile<ActressUninstallDataOption>(
                  key: ValueKey('actress-uninstall-${option.name}'),
                  value: option,
                  groupValue: selected,
                  onChanged: (value) =>
                      setState(() => selected = value ?? selected),
                  title: Text(actressUninstallOptionLabel(option)),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const Key('actress_uninstall_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('actress_uninstall_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('卸载'),
          ),
        ],
      ),
    ),
  );
  if (confirmed != true || !context.mounted) return null;
  if (selected == ActressUninstallDataOption.deleteAll && selfImportedDb) {
    final again = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('确认删除全部数据？'),
        content: const Text(
          '当前数据库是你自己导入的，删除后找不回（在线库可重新下载，'
          '自导入库不行）。挂载登记、收藏与历史也会一并删除。确定继续？',
        ),
        actions: [
          TextButton(
            key: const Key('actress_uninstall_delete_all_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('actress_uninstall_delete_all_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (again != true) return null;
  }
  return selected;
}

/// 当前库是否自导入（删全部数据二次确认判据）：有可用
/// 库且非在线托管即自导入（含 legacy 存量库）。
Future<bool> actressDbIsSelfImported() async {
  try {
    final status = await ActressDbSource.instance.status();
    return status.hasUsableLibrary &&
        !(status.activation?.isOnlineManaged ?? false);
  } catch (_) {
    return false;
  }
}

/// 按卸载选项清数据（插件本体卸载由调用方走
/// VpmModuleStore/Market uninstall，默认保留 data/）：
/// keepData 不动；deleteCache 只清插件缓存；deleteAll
/// 删导入库+激活记录、挂载登记、女优收藏、演员历史、
/// 插件保留区。挂载原文件不删（只取消登记）。
Future<void> applyActressUninstallDataOption(
  ActressUninstallDataOption option,
) async {
  switch (option) {
    case ActressUninstallDataOption.keepData:
      return;
    case ActressUninstallDataOption.deleteCache:
      await VpmModuleStore.instance.clearRetainedCache(kActressModuleId);
      return;
    case ActressUninstallDataOption.deleteAll:
      await ActressDbSource.instance.deleteImported();
      try {
        final mounted = await MountedLibraryStore.instance.load();
        for (final entry in mounted) {
          await MountedLibraryStore.instance.unmount(entry.path);
        }
      } catch (_) {}
      try {
        await ActressFavStore.instance.init();
        await ActressFavStore.instance.removeNames(
          ActressFavStore.instance.records().map((fav) => fav.name),
        );
      } catch (_) {}
      try {
        final store = scopedHistoryStore(LibraryStore.instance, 'actress');
        for (final row in await LibraryStore.instance.history()) {
          if (row['kind'] == 'actress') {
            await store.forgetWatchedEpisodes(
              '${row['contentId'] ?? row['id'] ?? ''}',
            );
          }
        }
      } catch (_) {}
      await VpmModuleStore.instance.deleteRetainedData(kActressModuleId);
      return;
  }
}

/// 存量用户自动安装接线：启动/模块表加载时调，单飞。
/// 插件未上架（市场无条目）静默返回，不报错不弹窗；
/// 新用户不装；用户主动卸载过不装回。装好走市场同一
/// 安装链（记账/页签刷新同口径），视为已装。
class ActressPluginAutoInstall {
  ActressPluginAutoInstall._();

  static Future<bool>? _inFlight;

  static Future<bool> ensure() {
    return _inFlight ??= _ensure().whenComplete(() => _inFlight = null);
  }

  static Future<bool> _ensure() async {
    try {
      final installed = await VpmModuleStore.instance.installed();
      if (installed.containsKey(kActressModuleId)) return true;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kActressPluginUninstalledKey) ?? false) {
        return false;
      }
      final status = await ActressDbSource.instance.status();
      var mountedCount = 0;
      try {
        mountedCount = (await MountedLibraryStore.instance.load()).length;
      } catch (_) {}
      var favCount = 0;
      try {
        await ActressFavStore.instance.init();
        favCount = ActressFavStore.instance.records().length;
      } catch (_) {}
      final legacy = actressLegacyUser(
        hasActivation: status.activation != null,
        hasImportedDb: status.imported.exists,
        mountedCount: mountedCount,
        favCount: favCount,
      );
      if (!legacy) return false;
      final entries = await PluginMarketStore.instance.load();
      MarketPluginEntry? entry;
      for (final candidate in entries) {
        if (candidate.isActressPluginEntry) {
          entry = candidate;
          break;
        }
      }
      if (!actressAutoInstallWanted(
        legacy: legacy,
        pluginInstalled: false,
        userUninstalled: false,
        marketEntryAvailable: entry != null && entry.installable,
      )) {
        return false;
      }
      final outcome = await PluginMarketStore.instance.install(entry!);
      return outcome.ok;
    } catch (_) {
      // 自动安装失败静默，下次启动再试，不打扰用户。
      return false;
    }
  }
}

/// 演员库宿主桥：dex ActressHost.call 的 Dart 落点。
/// 方法表见 HOST_API.md；回 JSON 字符串
/// {ok:true,data:...} / {ok:false,error:"中文原因"}。
class ActressPluginHost {
  ActressPluginHost._();

  static bool _registered = false;

  static void ensureRegistered() {
    if (_registered) return;
    _registered = true;
    registerActressHostHandler(handle);
  }

  static Future<String> handle(Map<String, dynamic> args) async {
    final moduleId = '${args['moduleId'] ?? ''}';
    if (moduleId != kActressModuleId) {
      return _err('宿主桥只对演员库插件开放');
    }
    final method = '${args['method'] ?? ''}';
    var params = const <String, dynamic>{};
    final rawParams = args['argsJson'];
    if (rawParams is String && rawParams.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawParams);
        if (decoded is Map) params = Map<String, dynamic>.from(decoded);
      } catch (_) {
        return _err('参数不是合法 JSON');
      }
    } else if (args['params'] is Map) {
      params = Map<String, dynamic>.from(args['params'] as Map);
    }
    try {
      final data = await _dispatch(method, params);
      return jsonEncode({'ok': true, 'data': data});
    } on StateError catch (e) {
      return _err(e.message);
    } catch (e) {
      return _err('宿主接口失败：$e');
    }
  }

  static String _err(String message) =>
      jsonEncode({'ok': false, 'error': message});

  static Future<Object?> _dispatch(
    String method,
    Map<String, dynamic> p,
  ) async {
    switch (method) {
      // ---- 库路径交接 / 导入触发（通用链） ----
      case 'db.status':
        return _dbStatus();
      case 'db.importOnline':
        return _dbImportOnline(force: p['force'] == true);
      case 'db.importLocal':
        return _dbImportLocal(p);
      case 'db.mounted':
        return _mountedList();
      case 'db.mount':
        final path = '${p['path'] ?? ''}';
        if (path.isEmpty) throw StateError('挂载路径为空');
        await MountedLibraryStore.instance.mount(path);
        return _mountedList();
      case 'db.unmount':
        await MountedLibraryStore.instance.unmount('${p['path'] ?? ''}');
        return _mountedList();
      // ---- 收藏（按名键，壳级存储） ----
      case 'fav.list':
        await ActressFavStore.instance.init();
        return [
          for (final fav in ActressFavStore.instance.records()) _favJson(fav),
        ];
      case 'fav.contains':
        await ActressFavStore.instance.init();
        return ActressFavStore.instance.containsName('${p['name'] ?? ''}');
      case 'fav.toggle':
        await ActressFavStore.instance.init();
        final now = DateTime.now();
        final added = await ActressFavStore.instance.toggle(
          ActressFav(
            name: '${p['name'] ?? ''}',
            avatarUrl: '${p['avatarUrl'] ?? ''}',
            localId: (p['localId'] as num?)?.toInt() ?? 0,
            worksCount: (p['worksCount'] as num?)?.toInt() ?? 0,
            latestWorkTitle: '${p['latestWorkTitle'] ?? ''}',
            latestWorkDate: '${p['latestWorkDate'] ?? ''}',
            addedAt: now,
            updatedAt: now,
          ),
        );
        return {'faved': added};
      case 'fav.remove':
        await ActressFavStore.instance.init();
        await ActressFavStore.instance.removeNames(['${p['name'] ?? ''}']);
        return true;
      // ---- 历史（壳级，kind=actress 作用域） ----
      case 'history.list':
        final limit = (p['limit'] as num?)?.toInt() ?? 100;
        final rows = await LibraryStore.instance.history();
        return [
          for (final row in rows)
            if (row['kind'] == 'actress') row,
        ].take(limit.clamp(1, 1000)).toList();
      case 'history.get':
        return scopedHistoryStore(
          LibraryStore.instance,
          'actress',
        ).historyEntry('${p['id'] ?? ''}');
      case 'history.record':
        final entry = p['entry'];
        if (entry is! Map) throw StateError('history.record 缺 entry');
        await scopedHistoryStore(
          LibraryStore.instance,
          'actress',
        ).addHistory(Map<String, dynamic>.from(entry));
        return true;
      case 'history.progress':
        await scopedHistoryStore(
          LibraryStore.instance,
          'actress',
        ).updateProgress(
          '${p['id'] ?? ''}',
          (p['episode'] as num?)?.toInt() ?? 0,
          (p['progress'] as num?)?.toDouble() ?? 0,
          position: (p['position'] as num?)?.toDouble(),
        );
        return true;
      // ---- 计数（服务端聚合，不显示用户） ----
      case 'count.report':
        final actresses = <Map<String, String>>[
          for (final row in (p['actresses'] as List? ?? const []))
            if (row is Map)
              {for (final e in row.entries) '${e.key}': '${e.value}'},
        ];
        final work = p['work'] is Map
            ? Map<String, dynamic>.from(p['work'] as Map)
            : const <String, dynamic>{};
        return TgGroupAuth.instance.reportWatch(
          actresses: actresses,
          work: work,
          kind: '${p['kind'] ?? 'play'}',
        );
      case 'count.rank':
        return TgGroupAuth.instance.fetchWatchRank(
          limit: (p['limit'] as num?)?.toInt() ?? 1000,
        );
      // ---- 磁力 P2P（引擎留壳） ----
      case 'magnet.available':
        return MagnetP2pEngine.instance.available;
      case 'magnet.parse':
        final parsed = await MagnetP2pEngine.instance.parse(
          '${p['url'] ?? ''}',
        );
        return {
          'error': parsed.error,
          'files': [
            for (final f in parsed.files)
              {'index': f.index, 'name': f.name, 'size': f.size},
          ],
        };
      case 'magnet.start':
        final started = await MagnetP2pEngine.instance.start(
          '${p['url'] ?? ''}',
          fileIndex: (p['fileIndex'] as num?)?.toInt() ?? -1,
        );
        final session = started.session;
        return {
          'error': started.error,
          if (session != null) ...{
            'handle': session.handle,
            'url': session.url,
            'name': session.name,
            'size': session.size,
            'files': [
              for (final f in session.files)
                {'index': f.index, 'name': f.name, 'size': f.size},
            ],
          },
        };
      case 'magnet.stats':
        final stats = MagnetP2pEngine.instance.stats(
          (p['handle'] as num?)?.toInt() ?? 0,
        );
        if (stats == null) return null;
        return {
          'progress': stats.progress,
          'downRate': stats.downRate,
          'peers': stats.peers,
          'completed': stats.completed,
          'size': stats.size,
        };
      case 'magnet.stop':
        MagnetP2pEngine.instance.stop(
          (p['handle'] as num?)?.toInt() ?? 0,
          deleteMedia: p['deleteMedia'] != false,
        );
        return true;
      // ---- 115 账号（留壳，凭证不下发插件） ----
      case 'pan115.status':
        final engine = await CloudDriveFactory.engine();
        return {'loggedIn': engine.pan115LoggedIn};
      case 'pan115.submit':
        final engine = await CloudDriveFactory.engine();
        final client = engine.pan115OfflineClient();
        if (client == null) throw StateError('未登录 115 网盘');
        final result = await client.submitOffline('${p['url'] ?? ''}');
        return {'ok': result.ok, 'message': result.message};
      // ---- SAF 存储（ActressStoragePlugin.kt 留壳） ----
      case 'storage.pickTree':
        return ActressStorageAccess.instance.pickTree();
      case 'storage.pickFile':
        return ActressStorageAccess.instance.pickFile();
      case 'storage.listDbFiles':
        final docs = await ActressStorageAccess.instance.listDbFiles(
          '${p['treeUri'] ?? ''}',
        );
        return [
          for (final doc in docs)
            {
              'uri': doc.uri,
              'name': doc.name,
              'relPath': doc.relPath,
              'size': doc.size,
              'lastModifiedMs': doc.lastModifiedMs,
            },
        ];
      case 'storage.stat':
        return ActressStorageAccess.instance.statDocument('${p['uri'] ?? ''}');
      case 'storage.copy':
        return ActressStorageAccess.instance.copyDocument(
          '${p['uri'] ?? ''}',
          '${p['destPath'] ?? ''}',
        );
      case 'storage.hasGrant':
        return ActressStorageAccess.instance.hasGrant('${p['uri'] ?? ''}');
      // ---- 门控 / 环境 ----
      case 'gate.adultOn':
        await MidnightGate.ensureLoaded();
        return MidnightGate.activated.value;
      default:
        throw StateError('宿主接口不存在：$method');
    }
  }

  static Map<String, dynamic> _favJson(ActressFav fav) => {
    'name': fav.name,
    'nameKey': fav.nameKey,
    'avatarUrl': fav.avatarUrl,
    'localId': fav.localId,
    'worksCount': fav.worksCount,
    'latestWorkTitle': fav.latestWorkTitle,
    'latestWorkDate': fav.latestWorkDate,
    'addedAtMs': fav.addedAt.millisecondsSinceEpoch,
    'updatedAtMs': fav.updatedAt.millisecondsSinceEpoch,
  };

  static Future<List<Map<String, dynamic>>> _mountedList() async {
    final entries = await MountedLibraryStore.instance.load();
    return [
      for (final e in entries)
        {
          'path': e.path,
          'name': e.name,
          'sizeBytes': e.sizeBytes,
          'mountedAtMs': e.mountedAtMs,
        },
    ];
  }

  /// 库路径交接：生效路径/导入槽路径/激活记录/挂载登记
  /// 一并交插件，插件直读共用库文件（零迁移）。
  static Future<Map<String, dynamic>> _dbStatus() async {
    final source = ActressDbSource.instance;
    final status = await source.status();
    final activation = status.activation;
    return {
      'effectivePath': status.effectivePath,
      'importedPath': status.imported.dbPath,
      'hasUsableLibrary': status.hasUsableLibrary,
      'sizeBytes': status.imported.sizeBytes,
      'onlinePackageId': ActressDbPackage.packageId,
      'activation': activation == null
          ? null
          : {
              'origin': activation.origin,
              'libraryVersion': activation.libraryVersion,
              'formatVersion': activation.formatVersion,
              'coreVersion': activation.coreVersion,
              'activatedAtMs': activation.activatedAtMs,
              'onlineManaged': activation.isOnlineManaged,
            },
      'mounted': await _mountedList(),
    };
  }

  /// 在线导入触发口（通用链同一条）：force=false 走自动
  /// 加载判定（自导入不覆盖、只升不降）；force=true 是
  /// 用户在插件里明确点在线导入，拉通用链条目下载导入
  /// 同一导入槽，origin 记 online。
  static Future<Map<String, dynamic>> _dbImportOnline({
    required bool force,
  }) async {
    if (!force) {
      final result = await ActressDbOnlineAutoLoad.ensure(force: true);
      return {
        'outcome': result.outcome.name,
        'message': result.message,
        'version': result.version,
        'changed': result.changed,
      };
    }
    final entry = await ActressDbMarketImport.loadOnlineEntry();
    if (entry == null) {
      throw StateError('仓库里暂时没有在线数据库包');
    }
    final started = await ActressDbMarketImport.start(entry: entry);
    return {'started': started, 'version': entry.version};
  }

  /// 手动导入触发口：与壳内管理页同一导入任务机/分发/
  /// 激活账，origin 记 import（自导入不被自动更新顶替）。
  static Future<Map<String, dynamic>> _dbImportLocal(
    Map<String, dynamic> p,
  ) async {
    final path = '${p['path'] ?? ''}';
    if (path.isEmpty || !File(path).existsSync()) {
      throw StateError('导入文件不存在');
    }
    final job = ImportJobService.instance;
    if (job.isRunning) return {'started': false, 'busy': true};
    job.clearCancel();
    final dispatch = UnifiedImportDispatch(
      source: ActressDbSource.instance,
      importService: ActressDbImportService(source: ActressDbSource.instance),
      siteLibrary: SiteLibraryService.instance,
    );
    final started = await job.start(
      sourceName: '${p['sourceName'] ?? path.split('/').last}',
      runner: (onProgress, isCancelled) => dispatch.run(
        path: path,
        sourceName: '${p['sourceName'] ?? path.split('/').last}',
        deleteAfter: false,
        onProgress: onProgress,
        isCancelled: isCancelled,
        origin: 'import',
      ),
    );
    final state = job.state.value;
    return {
      'started': started,
      'phase': state.phase.name,
      'message': state.message,
      'error': state.error,
    };
  }
}
