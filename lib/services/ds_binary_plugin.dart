// DS 二进制插件适配（用户 2026-12-23 发段德一堆 zip 令适配播放）：
// 多聚短剧/多聚阅听这类 DS 版 zip（根部 plugin.json
// runtime=binary + 安卓 arm64 Go 二进制，后端监听 127.0.0.1:端口
// 自带 Web UI）此前壳里没有消费端，段德自动推也拒 zip。本服务把
// 它接成市场可装、本地可导入的形态：验清单+ELF 架构后落盘到
// ds_plugins/<id>/，打开时拉起后端（直接 exec 被 W^X/SELinux 拒
// 走 /system/bin/linker64，同 CrawlerToolPlugin 一路），健康检查通过后 WebView 打开本地页页内播放。不是自动加
// 模块——模块包（fxp module）只认 actress/hiker 预埋页面，DS
// 二进制是独立进程+本地 Web 服务，靠本运行时拉起。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

class DsBinaryPluginInfo {
  const DsBinaryPluginInfo({
    required this.id,
    required this.name,
    required this.title,
    required this.version,
    required this.desc,
    required this.port,
    required this.binaryName,
  });

  /// ascii 标识（取二进制名前缀，如 duojudrama），落盘目录名。
  final String id;
  final String name;
  final String title;
  final String version;
  final String desc;
  final int port;
  final String binaryName;

  String get homeUrl => 'http://127.0.0.1:$port/';

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'title': title,
    'version': version,
    'desc': desc,
    'port': port,
    'binaryName': binaryName,
  };

  static DsBinaryPluginInfo? fromJson(Map<String, dynamic> raw) {
    final id = '${raw['id'] ?? ''}'.trim();
    final port = raw['port'] is num ? (raw['port'] as num).toInt() : 0;
    if (id.isEmpty || port <= 0) return null;
    return DsBinaryPluginInfo(
      id: id,
      name: '${raw['name'] ?? id}',
      title: '${raw['title'] ?? raw['name'] ?? id}',
      version: '${raw['version'] ?? ''}',
      desc: '${raw['desc'] ?? ''}',
      port: port,
      binaryName: '${raw['binaryName'] ?? id}',
    );
  }
}

/// 解析结果：清单 + 二进制字节（+图标，可空）。
class DsBinaryPackage {
  const DsBinaryPackage(this.info, this.binary, this.icon);
  final DsBinaryPluginInfo info;
  final List<int> binary;
  final List<int>? icon;
}

String _asciiId(String raw) =>
    raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]+'), '');

/// 聚多星已删除（用户 2026-12-23 18:30 令「聚多星删除」，
/// 18:31 令「包括市场那边」）：市场条目已下架，壳内设置入口/
/// 专页/后端服务全摘；已装存量由 [DsBinaryPluginStore.installed]
/// 扫到即停进程删落盘，本地导入/市场缓存再装一律拒，不复活。
bool isRemovedJuduoxing(String id, String name, String title) {
  final text = '$id $name'.toLowerCase();
  return text.contains('juduoxing') || title.contains('聚多星') || name.contains('聚多星');
}

/// 是不是 DS 二进制插件 zip（根部或单层目录内 plugin.json 且
/// runtime=binary）。本地导入按内容认，先于文本判型。
bool looksLikeDsBinaryZip(List<int> bytes) {
  try {
    return parseDsBinaryZip(bytes) != null;
  } catch (_) {
    return false;
  }
}

/// 解析 DS 二进制 zip；不是该形态返回 null，形态对但包坏抛
/// FormatException 给中文原因（不装完假活）。
DsBinaryPackage? parseDsBinaryZip(List<int> bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) return null;
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    return null;
  }
  ArchiveFile? manifestFile;
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.replaceAll('\\', '/');
    if (name.contains('..')) {
      throw const FormatException('插件包里有越界路径，已拒装');
    }
    final base = name.split('/').last;
    if (base == 'plugin.json' && name.split('/').length <= 2) {
      manifestFile = file;
      break;
    }
  }
  if (manifestFile == null) return null;
  final Map<String, dynamic> manifest;
  try {
    final decoded = jsonDecode(utf8.decode(manifestFile.content as List<int>));
    if (decoded is! Map<String, dynamic>) return null;
    manifest = decoded;
  } catch (_) {
    return null;
  }
  if ('${manifest['runtime'] ?? ''}'.trim() != 'binary') return null;
  final binaries = manifest['binaries'];
  final binaryRel = binaries is Map
      ? '${binaries['android'] ?? ''}'.trim()
      : '';
  if (binaryRel.isEmpty) {
    throw const FormatException('DS 插件清单没声明安卓二进制，已拒装');
  }
  final prefix = manifestFile.name.contains('/')
      ? manifestFile.name.substring(0, manifestFile.name.lastIndexOf('/') + 1)
      : '';
  ArchiveFile? binaryFile;
  ArchiveFile? iconFile;
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.replaceAll('\\', '/');
    final rel = name.startsWith(prefix) ? name.substring(prefix.length) : name;
    // binaries 值先按原样、再按 bin/<值>、最后按裸名兜底（DS 口径）。
    if (rel == binaryRel ||
        rel == 'bin/$binaryRel' ||
        rel.split('/').last == binaryRel.split('/').last) {
      binaryFile = file;
    }
    final iconRel = '${manifest['icon'] ?? ''}'.trim();
    if (iconRel.isNotEmpty && rel == iconRel) iconFile = file;
  }
  if (iconFile == null) {
    // 多聚短剧/多聚阅听包内图标在 icons/<id>.png 但清单没写
    // icon 字段（2026-12-23 实查两包 plugin.json 均无 icon，
    // 只有聚多星写了）：旧口径只认清单字段，已装落盘没有
    // icon.png，底栏图标美化落空。兜底认 icons/*.png、
    // icon.png、根部 png，icons/ 优先。
    ArchiveFile? fallback;
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final name = file.name.replaceAll('\\', '/');
      final rel = name.startsWith(prefix) ? name.substring(prefix.length) : name;
      final lower = rel.toLowerCase();
      if (!lower.endsWith('.png')) continue;
      if (lower.startsWith('icons/')) {
        fallback = file;
        break;
      }
      fallback ??= file;
    }
    iconFile = fallback;
  }
  if (binaryFile == null) {
    // 原包中文二进制名可能 GBK 乱码（段德原 zip 实测）：兜底认
    // 包内最大的 ELF 文件，架构校验在下面照做。
    ArchiveFile? largest;
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final content = file.content as List<int>;
      if (content.length > 20 &&
          content[0] == 0x7F &&
          content[1] == 0x45 &&
          (largest == null || content.length > (largest.content as List<int>).length)) {
        largest = file;
      }
    }
    binaryFile = largest;
  }
  if (binaryFile == null) {
    throw FormatException('DS 插件包里找不到二进制 $binaryRel，已拒装');
  }
  final binary = binaryFile.content as List<int>;
  // ELF 魔数 + 架构：arm64(183) 为手机基线，x86_64(62) 桌面调试放行。
  if (binary.length < 20 ||
      binary[0] != 0x7F ||
      binary[1] != 0x45 ||
      binary[2] != 0x4C ||
      binary[3] != 0x46) {
    throw const FormatException('DS 插件二进制不是 ELF，已拒装');
  }
  final machine = binary[18] | (binary[19] << 8);
  if (machine != 183 && machine != 62) {
    throw FormatException('DS 插件二进制架构不支持（e_machine=$machine），已拒装');
  }
  var port = 0;
  final health = manifest['healthCheck'];
  if (health is Map && health['port'] is num) {
    port = (health['port'] as num).toInt();
  }
  if (port <= 0) {
    final params = '${manifest['params'] ?? ''}';
    final m = RegExp(r'-port\s+(\d+)').firstMatch(params);
    if (m != null) port = int.parse(m.group(1)!);
  }
  if (port <= 0 || port > 65535) {
    throw const FormatException('DS 插件清单没声明端口，已拒装');
  }
  final binaryBase = binaryRel.split('/').last;
  var id = _asciiId(binaryBase.split('-').first.split('.').first);
  if (id.isEmpty) id = _asciiId('${manifest['name'] ?? ''}');
  if (id.isEmpty) {
    throw const FormatException('DS 插件取不出英文标识，已拒装');
  }
  final name = '${manifest['name'] ?? id}'.trim();
  return DsBinaryPackage(
    DsBinaryPluginInfo(
      id: id,
      name: name.isEmpty ? id : name,
      title: '${manifest['title'] ?? name}'.trim().isEmpty
          ? name
          : '${manifest['title']}'.trim(),
      version: '${manifest['version'] ?? ''}'.trim(),
      desc: '${manifest['desc'] ?? ''}'.trim(),
      port: port,
      binaryName: binaryBase,
    ),
    binary,
    iconFile?.content as List<int>?,
  );
}

class DsBinaryPluginStore {
  DsBinaryPluginStore({this._rootOverride});

  static final DsBinaryPluginStore instance = DsBinaryPluginStore();
  final Directory? _rootOverride;
  final Map<String, Process> _processes = {};
  String? lastError;

  /// 已装集合变更计数：装/卸后底栏模块钮即时增减
  /// （2026-12-23 用户令模块装了在导航栏新增），不用重启。
  final ValueNotifier<int> installedRevision = ValueNotifier<int>(0);

  /// 最近一次装/卸的模块 id（与 [installedRevision] 同步）：
  /// 卸载时底栏据此当场摘掉该模块页签/钮，不等异步重扫
  /// （用户 2026-12-24 00:32 令「卸载就要连页签一起卸载」）。
  final ValueNotifier<({int revision, String moduleId, bool installed})?>
  lastInstalledChange = ValueNotifier(null);

  /// 装/卸串行链：在飞安装不许在卸载后把模块与页签复活。
  Future<void> _mutationTail = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final run = _mutationTail.then((_) => action());
    _mutationTail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  void _notifyInstalledChange(String moduleId, bool installed) {
    lastInstalledChange.value = (
      revision: installedRevision.value + 1,
      moduleId: moduleId,
      installed: installed,
    );
    installedRevision.value++;
  }

  Future<Directory> _root() async {
    final root = _rootOverride ??
        Directory(
          '${(await getApplicationSupportDirectory()).path}/ds_plugins',
        );
    await root.create(recursive: true);
    return root;
  }

  Future<Directory> _pluginDir(String id) async =>
      Directory('${(await _root()).path}/$id');

  Future<Map<String, DsBinaryPluginInfo>> installed() async {
    final root = await _root();
    final out = <String, DsBinaryPluginInfo>{};
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final file = File('${entity.path}/plugin-info.json');
      if (!await file.exists()) continue;
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) {
          final info = DsBinaryPluginInfo.fromJson(decoded);
          if (info == null) continue;
          if (isRemovedJuduoxing(info.id, info.name, info.title)) {
            // 聚多星存量已装：停进程删落盘，不进已装表，
            // 底栏模块钮与市场已装卡片随之消失。
            _processes.remove(info.id)?.kill();
            try {
              await entity.delete(recursive: true);
            } catch (_) {}
            continue;
          }
          out[info.id] = info;
        }
      } catch (_) {}
    }
    return out;
  }

  /// 模块自带图标落盘路径（底栏模块钮美化用），不在回空。
  Future<String> iconPathOf(String id) async {
    final file = File('${(await _pluginDir(id)).path}/icon.png');
    return await file.exists() ? file.path : '';
  }

  Future<DsBinaryPluginInfo?> infoOf(String id) async =>
      (await installed())[id];

  /// 装 DS 二进制 zip：同 id 覆盖更新（先停旧进程），数据目录保留。
  Future<DsBinaryPluginInfo> installBytes(List<int> bytes) =>
      _serialized(() => _installBytes(bytes));

  Future<DsBinaryPluginInfo> _installBytes(List<int> bytes) async {
    final pkg = parseDsBinaryZip(bytes);
    if (pkg == null) {
      throw const FormatException('不是 DS 二进制插件包（缺 plugin.json runtime=binary）');
    }
    final info = pkg.info;
    if (isRemovedJuduoxing(info.id, info.name, info.title)) {
      throw const FormatException('聚多星已删除，不再安装');
    }
    await stop(info.id);
    final dir = await _pluginDir(info.id);
    await dir.create(recursive: true);
    final binaryFile = File('${dir.path}/bin/${info.binaryName}');
    await binaryFile.parent.create(recursive: true);
    await binaryFile.writeAsBytes(pkg.binary, flush: true);
    try {
      await Process.run('chmod', ['755', binaryFile.path]);
    } catch (_) {
      // chmod 不可用时靠 linker64 拉起（只需可读）。
    }
    if (pkg.icon != null) {
      await File('${dir.path}/icon.png').writeAsBytes(pkg.icon!, flush: true);
    }
    await File(
      '${dir.path}/plugin-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
    _notifyInstalledChange(info.id, true);
    return info;
  }

  Future<void> uninstall(String id) => _serialized(() => _uninstall(id));

  Future<void> _uninstall(String id) async {
    await stop(id);
    final dir = await _pluginDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    _notifyInstalledChange(id, false);
  }

  Future<bool> _healthy(int port) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/health'),
      );
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 拉起后端并等健康检查；已在跑直接 true。失败原因进 [lastError]。
  Future<bool> ensureRunning(String id) async {
    final info = await infoOf(id);
    if (info == null) {
      lastError = '插件未安装';
      return false;
    }
    if (await _healthy(info.port)) return true;
    final dir = await _pluginDir(id);
    final binaryPath = '${dir.path}/bin/${info.binaryName}';
    if (!await File(binaryPath).exists()) {
      lastError = '「${info.title}」二进制缺失，重装插件后再试';
      return false;
    }
    final dataDir = Directory('${dir.path}/data');
    await dataDir.create(recursive: true);
    final args = ['-port', '${info.port}', '-dir', dataDir.path];
    final env = {
      'HOME': dataDir.path,
      'TMPDIR': dataDir.path,
      'DS_PLUGIN_DIR': dir.path,
    };
    try {
      _processes[id] = await Process.start(
        binaryPath,
        args,
        workingDirectory: dataDir.path,
        environment: env,
        mode: ProcessStartMode.detachedWithStdio,
      );
    } catch (_) {
      try {
        _processes[id] = await Process.start(
          '/system/bin/linker64',
          [binaryPath, ...args],
          workingDirectory: dataDir.path,
          environment: env,
          mode: ProcessStartMode.detachedWithStdio,
        );
      } catch (e) {
        lastError = '「${info.title}」后端拉起失败：$e';
        return false;
      }
    }
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await _healthy(info.port)) return true;
    }
    lastError = '「${info.title}」后端启动超时，稍后重试';
    return false;
  }

  Future<void> stop(String id) async {
    _processes.remove(id)?.kill();
    // 进程可能是上次启动留下的：走后端自带 shutdown 口（有则关）。
    final info = await infoOf(id);
    if (info == null) return;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 1);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${info.port}/api/backend/shutdown'),
      );
      final resp = await req.close().timeout(const Duration(seconds: 2));
      await resp.drain<void>();
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }
}
