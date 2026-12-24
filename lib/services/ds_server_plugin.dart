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

import 'ds_binary_plugin.dart' show expandDsPlaceholders;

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
    this.homePath = '',
    this.adult = false,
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

  /// 打开页路径（server.json homePath；iptv 管理台 /admin）。
  final String homePath;

  /// 成人源服务（hentai-node）：底栏/市场过成人门控。
  final bool adult;

  String homeUrlForPort(int actualPort) =>
      'http://127.0.0.1:$actualPort${homePath.isEmpty ? '/' : homePath}';

  String get homeUrl => homeUrlForPort(port);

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
    'homePath': homePath,
    'adult': adult,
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
      homePath: () {
        var path = '${raw['homePath'] ?? ''}'.trim();
        if (path.isNotEmpty && !path.startsWith('/')) path = '/$path';
        return path;
      }(),
      adult: raw['adult'] == true,
    );
  }
}

/// 解析服务包 zip 的 server.json；不是服务包返回 null，
/// 形态对但包坏抛 FormatException 给中文原因。
DsServerInfo? parseDsServerZip(List<int> bytes, {String synthId = ''}) {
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
  // hentai-node 形态（2026-12-24 审计）：无 server.json/
  // plugin.json 的 Node 源码树（根 index.js，--port/PORT），
  // 此前误放 binary 类装不了。市场条目明示 synthId 时合成
  // server.json 口径（port 13001/node/entry index.js），
  // 成人门控角色随 adult 标记。
  if (synthId == 'hentai-node') {
    final hasEntry = archive.files.any(
      (f) => f.isFile && f.name.replaceAll('\\', '/') == 'index.js',
    );
    if (!hasEntry) {
      throw const FormatException('hentai-node 包里缺根部 index.js，已拒装');
    }
    return const DsServerInfo(
      id: 'hentai-node',
      name: 'hentai-node 成人源',
      version: '',
      desc: '成人源 Node 服务（合成清单）',
      port: 13001,
      runtime: 'node',
      workDir: '.',
      entry: 'index.js',
      env: {},
      autoStart: false,
      adult: true,
    );
  }
  return null;
}

/// 运行时包解析结果：可执行相对路径 + python 专用字段。
class DsRuntimePackage {
  const DsRuntimePackage({
    required this.id,
    required this.binaryRel,
    this.pythonBinRel = '',
    this.env = const {},
  });
  final String id;
  final String binaryRel;

  /// pyRuntime.pythonBin（python 包 binaries.android 是
  /// musl 加载器，真解释器作首参传给加载器）。
  final String pythonBinRel;

  /// pyRuntime.env（PYTHONHOME/LD_LIBRARY_PATH 带
  /// __plugin:python__ 占位，拉起时替换成运行时目录）。
  final Map<String, String> env;
}

/// 运行时包解析：plugin.json runtime=binary-runtime +
/// binaries.android 指向 bin/ 下可执行文件。返回
/// (运行时 id, 可执行相对路径)；不是运行时包返回 null。
DsRuntimePackage? parseDsRuntimeZip(List<int> bytes) {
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
      final py = decoded['pyRuntime'];
      final pyBin = py is Map ? '${py['pythonBin'] ?? ''}'.trim() : '';
      final pyEnv = py is Map && py['env'] is Map
          ? (py['env'] as Map).map((k, v) => MapEntry('$k', '$v'))
          : const <String, String>{};
      return DsRuntimePackage(
        id: id,
        binaryRel: rel.contains('/') ? rel : 'bin/$rel',
        pythonBinRel: pyBin,
        env: pyEnv,
      );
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

  /// 已装运行时完整信息（pythonBin/env/目录），拉起服务用。
  Future<({String exe, String dir, String pythonBin, Map<String, String> env})?>
  runtimeInfo(String runtimeMarketId) async {
    final dir = await _runtimeDir(runtimeMarketId);
    final marker = File('${dir.path}/runtime-info.json');
    if (!await marker.exists()) return null;
    try {
      final decoded = jsonDecode(await marker.readAsString());
      if (decoded is! Map) return null;
      final rel = '${decoded['binaryRel'] ?? ''}';
      final exe = File('${dir.path}/$rel');
      if (rel.isEmpty || !await exe.exists()) return null;
      final pyBin = '${decoded['pythonBinRel'] ?? ''}';
      return (
        exe: exe.path,
        dir: dir.path,
        pythonBin: pyBin.isEmpty ? '' : '${dir.path}/$pyBin',
        env: decoded['env'] is Map
            ? (decoded['env'] as Map).map((k, v) => MapEntry('$k', '$v'))
            : const <String, String>{},
      );
    } catch (_) {
      return null;
    }
  }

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
    // bin/ 下全部给可执行位：proot 的 loader/talloc/shmem、
    // python 的解释器本体只 chmod 主件拉不起来。
    final binDir = Directory('${dir.path}/bin');
    if (await binDir.exists()) {
      await for (final entity in binDir.list()) {
        if (entity is File) await _chmod755(entity.path);
      }
    }
    if (parsed.id == 'proot') {
      // libproot_exec.so NEEDED libtalloc.so.2，包内只有
      // libtalloc.so：补链接名副本（无 symlink 权限时复制），
      // 拉起 env 再给 LD_LIBRARY_PATH/PROOT_LOADER（见
      // prootRuntimeEnv）。沙盒 UI 本壳未适配，装完明示，
      // 不假报能开（市场文案口径）。
      final talloc = File('${dir.path}/bin/libtalloc.so');
      final talloc2 = File('${dir.path}/bin/libtalloc.so.2');
      if (await talloc.exists() && !await talloc2.exists()) {
        await talloc.copy(talloc2.path);
        await _chmod755(talloc2.path);
      }
    }
    await File('${dir.path}/runtime-info.json').writeAsString(
      jsonEncode({
        'id': parsed.id,
        'binaryRel': parsed.binaryRel,
        'pythonBinRel': parsed.pythonBinRel,
        'env': parsed.env,
      }),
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
  Future<DsServerInfo> installBytes(
    List<int> bytes, {
    String synthId = '',
  }) async {
    final info = parseDsServerZip(bytes, synthId: synthId);
    if (info == null) {
      throw const FormatException('不是 DS 服务包（缺根部 server.json）');
    }
    await stop(info.id);
    final dir = await _serverDir(info.id);
    // 覆盖装清旧文件（陈旧代码不留），数据/配置目录保留：
    // data、config、*-data（iptv-data/legado-shelf-data）、
    // jdd-data（djnode）等在服务根与 workDir 两层都认；
    // shelf 的 config/config.yaml 用户改动不被包内默认覆盖。
    final preserved = await _stashPreservedDirs(dir);
    if (await dir.exists()) await dir.delete(recursive: true);
    await _extractZipTo(bytes, dir);
    await _restorePreservedDirs(dir, preserved);
    await File(
      '${dir.path}/server-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
    installedRevision.value++;
    return info;
  }

  static bool _isPreservedName(String base) =>
      base == 'data' ||
      base == 'config' ||
      base == 'jdd-data' ||
      base.endsWith('-data');

  /// 把保留目录挪到服务根外暂存，返回 (原相对路径, 暂存路径)。
  Future<List<(String, String)>> _stashPreservedDirs(Directory dir) async {
    final out = <(String, String)>[];
    if (!await dir.exists()) return out;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    Future<void> scan(Directory parent, String prefix) async {
      await for (final entity in parent.list()) {
        if (entity is! Directory) continue;
        final base = entity.path.split('/').last;
        if (_isPreservedName(base)) {
          final stash = '${dir.path}.preserve-$stamp-${out.length}';
          try {
            await entity.rename(stash);
            out.add(('$prefix$base', stash));
          } catch (_) {}
        } else if (prefix.isEmpty) {
          await scan(entity, '$base/');
        }
      }
    }

    await scan(dir, '');
    return out;
  }

  Future<void> _restorePreservedDirs(
    Directory dir,
    List<(String, String)> preserved,
  ) async {
    for (final (rel, stash) in preserved) {
      final target = Directory('${dir.path}/$rel');
      try {
        if (await target.exists()) await target.delete(recursive: true);
        await target.parent.create(recursive: true);
        await Directory(stash).rename(target.path);
      } catch (_) {
        // 恢复失败不挡安装，暂存目录留盘可手动找回。
      }
    }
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

  /// 实际监听端口（djnode 端口被占自增并写 port.txt）：
  /// ensureRunning 成功后记下，打开页按实际端口走。
  final Map<String, int> _actualPorts = {};

  int actualPortOf(DsServerInfo info) => _actualPorts[info.id] ?? info.port;

  /// 启动扫已装 autoStart 服务拉起（epg/iptv/pan/shelf
  /// 声明 autoStart=true，此前壳不消费，重启 app 即停）。
  /// 运行时缺失经 [ensureRuntime] 自动补装（市场路注入），
  /// 单个失败不挡其余、不挡界面。
  Future<void> startAutoStartServices({
    Future<bool> Function(String runtimeId)? ensureRuntime,
  }) async {
    final services = await installed();
    for (final info in services.values) {
      if (!info.autoStart) continue;
      try {
        if (await runtimeExe(info.runtimeMarketId) == null &&
            ensureRuntime != null) {
          await ensureRuntime(info.runtimeMarketId);
        }
        await ensureRunning(info.id);
      } catch (_) {}
    }
  }

  /// 拉起服务并等端口监听；已在跑直接 true。
  Future<bool> ensureRunning(String id) async {
    final info = await infoOf(id);
    if (info == null) {
      lastError = '服务未安装';
      return false;
    }
    if (await _healthy(info.port)) {
      _actualPorts[id] = info.port;
      return true;
    }
    final runtime = await runtimeInfo(info.runtimeMarketId);
    if (runtime == null) {
      lastError =
          '「${info.name}」缺 ${info.runtimeMarketId} 运行时，'
          '回插件市场点更新/重装会自动补装';
      return false;
    }
    final dir = await _serverDir(id);
    final workDir = info.workDir == '.'
        ? dir
        : Directory('${dir.path}/${info.workDir}');
    await workDir.create(recursive: true);
    final dataDir = Directory('${dir.path}/data');
    await dataDir.create(recursive: true);
    final entryPath = '${workDir.path}/${info.entry}';
    // entry 预检：缺文件立刻明示，不等满 60 秒报超时。
    if (!await File(entryPath).exists()) {
      lastError = '「${info.name}」入口文件缺失（${info.entry}），重装服务包后再试';
      return false;
    }
    final exe = runtime.exe;
    final args = switch (info.runtime) {
      'php' => ['-S', '127.0.0.1:${info.port}', '-t', workDir.path, entryPath],
      // python：binaries.android 是 musl 加载器，真解释器
      // pythonBin 作首参（此前把 .py 当 ELF 加载必失败）。
      'python' => [
        if (runtime.pythonBin.isNotEmpty) runtime.pythonBin,
        entryPath,
      ],
      _ => [entryPath],
    };
    final phpExe = info.runtime == 'php' ? exe : await runtimeExe('php');
    final env = <String, String>{
      'HOME': dataDir.path,
      'TMPDIR': dataDir.path,
      'PORT': '${info.port}',
      'DS_PLUGIN_DIR': dir.path,
      // drpyS 类服务找 php 解释器走 PHP_PATH 桥。
      if (phpExe != null) 'PHP_PATH': phpExe,
      // 运行时自带 env（python PYTHONHOME/LD_LIBRARY_PATH
      // 的 __plugin:python__ 占位换运行时目录）。
      for (final e in runtime.env.entries)
        e.key: e.value
            .replaceAll('__plugin:${info.runtimeMarketId}__', runtime.dir)
            .replaceAll('__plugin:python__', runtime.dir),
      for (final e in info.env.entries)
        e.key: expandDsPlaceholders(
          e.value,
          port: info.port,
          dir: dataDir.path,
        ),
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
    _watchProcess(id, dir);
    // 首次启动可能要抓数据/建库（EPG/iPTV 约 1 分钟），
    // 等待窗放宽到 60 秒，端口一听立刻返回；djnode 端口
    // 被占自增写 port.txt，认实际端口不傻等声明端口。
    for (var i = 0; i < 120; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await _healthy(info.port)) {
        _actualPorts[id] = info.port;
        return true;
      }
      final actual = await _readPortFile(dir, workDir);
      if (actual != null && actual != info.port && await _healthy(actual)) {
        _actualPorts[id] = actual;
        return true;
      }
      if (!_processes.containsKey(id)) break;
    }
    final tail = await _logTail(dir);
    lastError =
        '「${info.name}」服务启动失败'
        '${tail.isEmpty ? '，稍后重试' : '：$tail'}';
    return false;
  }

  /// djnode 类服务实际端口文件：workDir/jdd-data/port.txt
  /// 等常见位置浅扫。
  Future<int?> _readPortFile(Directory dir, Directory workDir) async {
    for (final path in [
      '${workDir.path}/jdd-data/port.txt',
      '${workDir.path}/data/port.txt',
      '${workDir.path}/port.txt',
      '${dir.path}/data/port.txt',
      '${dir.path}/port.txt',
    ]) {
      try {
        final file = File(path);
        if (!await file.exists()) continue;
        final port = int.tryParse((await file.readAsString()).trim());
        if (port != null && port > 0 && port <= 65535) return port;
      } catch (_) {}
    }
    return null;
  }

  void _watchProcess(String id, Directory dir) {
    final process = _processes[id];
    if (process == null) return;
    unawaited(
      File('${dir.path}/server.pid')
          .writeAsString('${process.pid}', flush: true)
          .catchError((_) => File('${dir.path}/server.pid')),
    );
    final logFile = File('${dir.path}/server.log');
    void sink(List<int> chunk) {
      unawaited(
        logFile
            .writeAsBytes(chunk, mode: FileMode.append)
            .catchError((_) => logFile),
      );
    }

    process.stdout.listen(sink, onError: (_) {});
    process.stderr.listen(sink, onError: (_) {});
    unawaited(
      process.exitCode.then((_) {
        if (identical(_processes[id], process)) {
          _processes.remove(id);
        }
      }),
    );
  }

  Future<String> _logTail(Directory dir) async {
    try {
      final file = File('${dir.path}/server.log');
      if (!await file.exists()) return '';
      final lines = (await file.readAsString())
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (lines.isEmpty) return '';
      final tail = lines.length > 2 ? lines.sublist(lines.length - 2) : lines;
      final joined = tail.join(' ');
      return joined.length > 160
          ? joined.substring(joined.length - 160)
          : joined;
    } catch (_) {
      return '';
    }
  }

  Future<void> stop(String id) async {
    final process = _processes.remove(id);
    _actualPorts.remove(id);
    if (process != null) {
      await _killTree(process.pid);
      process.kill();
    }
    // app 重启后的孤儿服务按落盘 pid 杀（含子进程树）。
    try {
      final dir = await _serverDir(id);
      final pidFile = File('${dir.path}/server.pid');
      if (await pidFile.exists()) {
        final pid = int.tryParse((await pidFile.readAsString()).trim());
        if (pid != null && pid > 0 && pid != process?.pid) {
          await _killTree(pid);
        }
        await pidFile.delete();
      }
    } catch (_) {}
  }
}

Future<void> _killTree(int pid) async {
  try {
    await Process.run('pkill', ['-TERM', '-P', '$pid']);
  } catch (_) {}
  try {
    await Process.run('kill', ['-TERM', '$pid']);
  } catch (_) {}
}

/// proot 拉起 env（链接名已在装时补 libtalloc.so.2）：
/// LD_LIBRARY_PATH 指 bin/、PROOT_LOADER 指 loader 件。
/// 本壳暂无沙盒 UI 消费端，市场明示未适配不假报能开。
Map<String, String> prootRuntimeEnv(String runtimeDir) => {
  'LD_LIBRARY_PATH': '$runtimeDir/bin',
  'PROOT_LOADER': '$runtimeDir/bin/libproot_loader.so',
  'PROOT_TMP_DIR': '$runtimeDir/tmp',
};
