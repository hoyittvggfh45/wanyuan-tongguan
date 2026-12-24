// DS 服务包宿主（用户 2026-12-24 07:32 发 MuseTV 模块市场
// market.json 令适配进插件市场）：MuseTV/DsPlayer 市场的
// type=server 包是 zip 根部 server.json（serviceId/workDir/
// entry/port/runtime=node|php/env）+ 服务源码目录，靠
// nodejs/php 运行时插件（plugin.json runtime=binary-runtime
// + bin/<exe>）拉起。此前壳里只有 DS 二进制（runtime=binary
// 单文件后端）与 vpm 宿主，服务包没有消费端。本服务补齐：
// 运行时包落 ds_runtimes/<id>/、服务包落 ds_servers/<id>/，
// 打开时按 runtime 拉起（node <entry> / php -S 本机端口
// -t workDir <entry>），健康检查过后 WebView 打开本地页，
// 与 DS 二进制页同一宿主桥。依赖运行时缺失时由市场安装路
// 自动补装（不让用户先去市场手动装、不输命令）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// server.json 解析结果。
class DsServerInfo {
  const DsServerInfo({
    required this.id,
    required this.name,
    required this.version,
    required this.desc,
    required this.port,
    required this.runtime,
    required this.workDir,
    required this.entry,
    required this.env,
    required this.autoStart,
  });

  final String id;
  final String name;
  final String version;
  final String desc;
  final int port;

  /// node / php / python。
  final String runtime;

  /// zip 内服务源码目录（相对服务落盘根）。
  final String workDir;

  /// 入口文件（相对 workDir）。
  final String entry;
  final Map<String, String> env;
  final bool autoStart;

  String get homeUrl => 'http://127.0.0.1:$port/';

  /// 依赖的运行时市场条目 id（MuseTV 市场口径）。
  String get runtimeMarketId => switch (runtime) {
    'php' => 'php',
    'python' => 'python',
    _ => 'nodejs',
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'version': version,
    'desc': desc,
    'port': port,
    'runtime': runtime,
    'workDir': workDir,
    'entry': entry,
    'env': env,
    'autoStart': autoStart,
  };

  static DsServerInfo? fromJson(Map<String, dynamic> raw) {
    // epg-tool 的 server.json 没写 serviceId：拿 workDir
    // 当 id（落盘目录同名），不因缺字段整包拒装。
    var id = '${raw['id'] ?? raw['serviceId'] ?? ''}'.trim();
    if (id.isEmpty) id = '${raw['workDir'] ?? ''}'.trim();
    final port = raw['port'] is num ? (raw['port'] as num).toInt() : 0;
    if (id.isEmpty || port <= 0 || port > 65535) return null;
    final envRaw = raw['env'];
    return DsServerInfo(
      id: id,
      name: '${raw['name'] ?? raw['serviceName'] ?? id}'.trim().isEmpty
          ? id
          : '${raw['name'] ?? raw['serviceName']}'.trim(),
      version: '${raw['version'] ?? ''}'.trim(),
      desc: '${raw['desc'] ?? ''}'.trim(),
      port: port,
      runtime: () {
        final r = '${raw['runtime'] ?? ''}'.trim().toLowerCase();
        return r.isEmpty ? 'node' : r;
      }(),
      workDir: '${raw['workDir'] ?? id}'.trim(),
      entry: '${raw['entry'] ?? 'index.js'}'.trim(),
      env: envRaw is Map
          ? envRaw.map((k, v) => MapEntry('$k', '$v'))
          : const <String, String>{},
      autoStart: raw['autoStart'] == true,
    );
  }
}

/// 解析服务包 zip 的 server.json；不是服务包返回 null，
/// 形态对但包坏抛 FormatException 给中文原因。
DsServerInfo? parseDsServerZip(List<int> bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) return null;
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    return null;
  }
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.replaceAll('\\', '/');
    if (name.contains('..')) {
      throw const FormatException('服务包里有越界路径，已拒装');
    }
    if (name == 'server.json' || name.endsWith('/server.json')) {
      // 只认根部（或单层目录）server.json，源码里嵌套的同名
      // 配置不算服务清单。
      if (name.split('/').length > 2) continue;
      try {
        final decoded = jsonDecode(utf8.decode(file.content as List<int>));
        if (decoded is Map<String, dynamic>) {
          final info = DsServerInfo.fromJson(decoded);
          if (info == null) {
            throw const FormatException('服务包 server.json 缺 serviceId/端口，已拒装');
          }
          return info;
        }
      } on FormatException {
        rethrow;
      } catch (_) {
        throw const FormatException('服务包 server.json 解析失败，已拒装');
      }
    }
  }
  return null;
}

/// 运行时包解析：plugin.json runtime=binary-runtime +
/// binaries.android 指向 bin/ 下可执行文件。返回
/// (运行时 id, 可执行相对路径)；不是运行时包返回 null。
({String id, String binaryRel})? parseDsRuntimeZip(List<int> bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) return null;
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    return null;
  }
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.replaceAll('\\', '/');
    if (name.split('/').last != 'plugin.json' || name.split('/').length > 2) {
      continue;
    }
    try {
      final decoded = jsonDecode(utf8.decode(file.content as List<int>));
      if (decoded is! Map<String, dynamic>) return null;
      if ('${decoded['runtime'] ?? ''}'.trim() != 'binary-runtime') {
        return null;
      }
      final binaries = decoded['binaries'];
      final rel = binaries is Map ? '${binaries['android'] ?? ''}'.trim() : '';
      final id = '${decoded['name'] ?? ''}'.trim();
      if (id.isEmpty || rel.isEmpty) {
        throw const FormatException('运行时包清单缺 name/binaries，已拒装');
      }
      return (id: id, binaryRel: rel.contains('/') ? rel : 'bin/$rel');
    } on FormatException {
      rethrow;
    } catch (_) {
      return null;
    }
  }
  return null;
}

Future<void> _extractZipTo(List<int> bytes, Directory dir) async {
  final archive = ZipDecoder().decodeBytes(bytes);
  await dir.create(recursive: true);
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.replaceAll('\\', '/');
    if (name.contains('..') || name.startsWith('/')) {
      throw const FormatException('插件包里有越界路径，已拒装');
    }
    final target = File('${dir.path}/$name');
    await target.parent.create(recursive: true);
    await target.writeAsBytes(file.content as List<int>, flush: true);
  }
}

Future<void> _chmod755(String path) async {
  try {
    await Process.run('chmod', ['755', path]);
  } catch (_) {
    // chmod 不可用时靠 linker64 拉起（只需可读）。
  }
}

/// DS 运行时 + 服务包仓库。
class DsServerPluginStore {
  DsServerPluginStore({this._rootOverride});

  static final DsServerPluginStore instance = DsServerPluginStore();
  final Directory? _rootOverride;
  final Map<String, Process> _processes = {};
  String? lastError;

  final ValueNotifier<int> installedRevision = ValueNotifier<int>(0);

  Future<Directory> _base() async {
    final base = _rootOverride ?? await getApplicationSupportDirectory();
    await base.create(recursive: true);
    return base;
  }

  Future<Directory> _runtimeDir(String id) async =>
      Directory('${(await _base()).path}/ds_runtimes/$id');

  Future<Directory> _serverDir(String id) async =>
      Directory('${(await _base()).path}/ds_servers/$id');

  /// 已装运行时：id → 可执行文件绝对路径。
  Future<Map<String, String>> installedRuntimes() async {
    final root = Directory('${(await _base()).path}/ds_runtimes');
    final out = <String, String>{};
    if (!await root.exists()) return out;
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final marker = File('${entity.path}/runtime-info.json');
      if (!await marker.exists()) continue;
      try {
        final decoded = jsonDecode(await marker.readAsString());
        if (decoded is Map) {
          final id = '${decoded['id'] ?? ''}';
          final rel = '${decoded['binaryRel'] ?? ''}';
          if (id.isNotEmpty && rel.isNotEmpty) {
            final exe = File('${entity.path}/$rel');
            if (await exe.exists()) out[id] = exe.path;
          }
        }
      } catch (_) {}
    }
    return out;
  }

  Future<String?> runtimeExe(String runtimeMarketId) async =>
      (await installedRuntimes())[runtimeMarketId];

  /// 装运行时包（nodejs/php/python/proot）：整包解压落盘，
  /// 可执行文件 chmod。返回运行时 id。
  Future<String> installRuntimeBytes(List<int> bytes) async {
    final parsed = parseDsRuntimeZip(bytes);
    if (parsed == null) {
      throw const FormatException(
        '不是 DS 运行时包（缺 plugin.json runtime=binary-runtime）',
      );
    }
    final dir = await _runtimeDir(parsed.id);
    await _extractZipTo(bytes, dir);
    final exe = File('${dir.path}/${parsed.binaryRel}');
    if (!await exe.exists()) {
      throw FormatException('运行时包里找不到可执行文件 ${parsed.binaryRel}，已拒装');
    }
    await _chmod755(exe.path);
    await File('${dir.path}/runtime-info.json').writeAsString(
      jsonEncode({'id': parsed.id, 'binaryRel': parsed.binaryRel}),
      flush: true,
    );
    installedRevision.value++;
    return parsed.id;
  }

  Future<void> uninstallRuntime(String id) async {
    final dir = await _runtimeDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    installedRevision.value++;
  }

  /// 已装服务：id → 信息。
  Future<Map<String, DsServerInfo>> installed() async {
    final root = Directory('${(await _base()).path}/ds_servers');
    final out = <String, DsServerInfo>{};
    if (!await root.exists()) return out;
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final marker = File('${entity.path}/server-info.json');
      if (!await marker.exists()) continue;
      try {
        final decoded = jsonDecode(await marker.readAsString());
        if (decoded is Map<String, dynamic>) {
          final info = DsServerInfo.fromJson(decoded);
          if (info != null) out[info.id] = info;
        }
      } catch (_) {}
    }
    return out;
  }

  Future<DsServerInfo?> infoOf(String id) async => (await installed())[id];

  /// 装服务包：整包解压（数据目录 data/ 覆盖更新保留），
  /// 清单落 server-info.json。运行时依赖由市场路先补装。
  Future<DsServerInfo> installBytes(List<int> bytes) async {
    final info = parseDsServerZip(bytes);
    if (info == null) {
      throw const FormatException('不是 DS 服务包（缺根部 server.json）');
    }
    await stop(info.id);
    final dir = await _serverDir(info.id);
    await _extractZipTo(bytes, dir);
    await File(
      '${dir.path}/server-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
    installedRevision.value++;
    return info;
  }

  Future<void> uninstall(String id) async {
    await stop(id);
    final dir = await _serverDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    installedRevision.value++;
  }

  Future<bool> _healthy(int port) async {
    // TCP 能连上即视为服务在听（server.json healthType 多为
    // tcp；HTTP 根路径 404/401 也是活着，不拿状态码判死）。
    try {
      final socket = await Socket.connect(
        '127.0.0.1',
        port,
        timeout: const Duration(seconds: 2),
      );
      await socket.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 拉起服务并等端口监听；已在跑直接 true。
  Future<bool> ensureRunning(String id) async {
    final info = await infoOf(id);
    if (info == null) {
      lastError = '服务未安装';
      return false;
    }
    if (await _healthy(info.port)) return true;
    final exe = await runtimeExe(info.runtimeMarketId);
    if (exe == null) {
      lastError =
          '「${info.name}」缺 ${info.runtimeMarketId} 运行时，'
          '回插件市场点更新/重装会自动补装';
      return false;
    }
    final dir = await _serverDir(id);
    final workDir = Directory('${dir.path}/${info.workDir}');
    await workDir.create(recursive: true);
    final dataDir = Directory('${dir.path}/data');
    await dataDir.create(recursive: true);
    final entryPath = '${workDir.path}/${info.entry}';
    final args = switch (info.runtime) {
      'php' => ['-S', '127.0.0.1:${info.port}', '-t', workDir.path, entryPath],
      'python' => [entryPath],
      _ => [entryPath],
    };
    final env = <String, String>{
      'HOME': dataDir.path,
      'TMPDIR': dataDir.path,
      'PORT': '${info.port}',
      'DS_PLUGIN_DIR': dir.path,
      for (final e in info.env.entries)
        e.key: e.value
            .replaceAll('__filesDir__', dataDir.path)
            .replaceAll('{port}', '${info.port}'),
    };
    try {
      _processes[id] = await Process.start(
        exe,
        args,
        workingDirectory: workDir.path,
        environment: env,
        mode: ProcessStartMode.detachedWithStdio,
      );
    } catch (_) {
      try {
        _processes[id] = await Process.start(
          '/system/bin/linker64',
          [exe, ...args],
          workingDirectory: workDir.path,
          environment: env,
          mode: ProcessStartMode.detachedWithStdio,
        );
      } catch (e) {
        lastError = '「${info.name}」服务拉起失败：$e';
        return false;
      }
    }
    // 首次启动可能要抓数据/建库（EPG/iPTV 约 1 分钟），
    // 等待窗放宽到 60 秒，端口一听立刻返回。
    for (var i = 0; i < 120; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await _healthy(info.port)) return true;
    }
    lastError = '「${info.name}」服务启动超时，稍后重试';
    return false;
  }

  Future<void> stop(String id) async {
    _processes.remove(id)?.kill();
  }
}
