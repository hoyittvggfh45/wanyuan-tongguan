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
    this.params = '',
    this.env = const <String, String>{},
    this.healthPath = '',
    this.homePath = '',
  });

  /// ascii 标识（取二进制名前缀，如 duojudrama），落盘目录名。
  final String id;
  final String name;
  final String title;
  final String version;
  final String desc;
  final int port;
  final String binaryName;

  /// plugin.json params（MuseTV 市场 binary 包口径，如
  /// `-port 8999 -bind 127.0.0.1`）：拉起时原样拆参数，
  /// 不再硬塞 -port/-dir（mediaProxy 等不认 -dir 会起不来）。
  final String params;
  final Map<String, String> env;

  /// plugin.json healthCheck.path（如 `/`）；空走 /health 兜底。
  final String healthPath;

  /// 打开页路径（plugin.json homePath/homeUrl 路径段；
  /// clash-meta 面板在 /ui，根路径只是 REST 接口）。
  final String homePath;

  String get homeUrl =>
      'http://127.0.0.1:$port${homePath.isEmpty ? '/' : homePath}';

  /// params/env 写死 sdcard 路径（OpenList 数据、frp/clash
  /// 配置、filebrowser 根目录）：打开前须查所有文件访问
  /// 权限，没授子进程写失败只报启动超时，用户无从下手。
  bool get needsAllFilesAccess {
    final text = '$params ${env.values.join(' ')}';
    return text.contains('/storage/emulated/0') || text.contains('/sdcard/');
  }

  /// params 里声明的配置文件路径（frp -c / clash -f）：
  /// 打开页明示并给编辑入口，不让用户自己翻 sdcard。
  List<String> get configPaths {
    final args = splitDsBinaryParams(params);
    final out = <String>[];
    for (var i = 0; i + 1 < args.length; i++) {
      if (args[i] == '-c' || args[i] == '-f' || args[i] == '--config') {
        out.add(args[i + 1]);
      }
    }
    return out;
  }

  // params/env/healthPath/homePath 必须落盘（2026-12-24
  // MuseTV 审计定根：toJson 漏写三字段，装完读回全空，
  // ensureRunning 永远走 -port/-dir 兜底，OpenList/frp/
  // clash/filebrowser/mediaProxy 等不认 -dir 的包全起不来）。
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'title': title,
    'version': version,
    'desc': desc,
    'port': port,
    'binaryName': binaryName,
    'params': params,
    'env': env,
    'healthPath': healthPath,
    'homePath': homePath,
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
      params: '${raw['params'] ?? ''}',
      env: raw['env'] is Map
          ? (raw['env'] as Map).map((k, v) => MapEntry('$k', '$v'))
          : const <String, String>{},
      healthPath: '${raw['healthPath'] ?? ''}',
      homePath: '${raw['homePath'] ?? ''}',
    );
  }
}

/// 解析结果：清单 + 二进制字节（+图标，可空）。
class DsBinaryPackage {
  const DsBinaryPackage(
    this.info,
    this.binary,
    this.icon, [
    this.extraFiles = const <String, List<int>>{},
  ]);
  final DsBinaryPluginInfo info;
  final List<int> binary;
  final List<int>? icon;

  /// 包内除清单/二进制外的附带文件（相对路径→字节）：MuseTV
  /// 市场 binary 包常带网页资产/GeoIP/配置模板，只落二进制
  /// 打开是空页/缺数据，装时一并落到插件目录。
  final Map<String, List<int>> extraFiles;
}

/// 拆 plugin.json params 成 argv（支持双引号包住的整段）。
List<String> splitDsBinaryParams(String params) {
  final out = <String>[];
  final re = RegExp(r'"([^"]*)"|(\S+)');
  for (final m in re.allMatches(params.trim())) {
    out.add(m.group(1) ?? m.group(2) ?? '');
  }
  return out.where((e) => e.isNotEmpty).toList();
}

String _asciiId(String raw) =>
    raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]+'), '');

/// params/env 占位符统一替换：{port}/{dir}/__filesDir__
/// 三种两边都认（此前 params 不认 __filesDir__、env 不认
/// {dir}，包作者写哪种都可能原样传给子进程）。
String expandDsPlaceholders(
  String value, {
  required int port,
  required String dir,
}) => value
    .replaceAll('{port}', '$port')
    .replaceAll('{dir}', dir)
    .replaceAll('__filesDir__', dir);

/// 聚多星已删除（用户 2026-12-23 18:30 令「聚多星删除」，
/// 18:31 令「包括市场那边」）：市场条目已下架，壳内设置入口/
/// 专页/后端服务全摘；已装存量由 [DsBinaryPluginStore.installed]
/// 扫到即停进程删落盘，本地导入/市场缓存再装一律拒，不复活。
bool isRemovedJuduoxing(String id, String name, String title) {
  final text = '$id $name'.toLowerCase();
  return text.contains('juduoxing') ||
      title.contains('聚多星') ||
      name.contains('聚多星');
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
DsBinaryPackage? parseDsBinaryZip(List<int> bytes, {String preferredId = ''}) {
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
      final rel = name.startsWith(prefix)
          ? name.substring(prefix.length)
          : name;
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
          (largest == null ||
              content.length > (largest.content as List<int>).length)) {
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
  var healthPath = '';
  final health = manifest['healthCheck'];
  if (health is Map && health['port'] is num) {
    port = (health['port'] as num).toInt();
  }
  if (health is Map) healthPath = '${health['path'] ?? ''}'.trim();
  if (port <= 0) {
    final params = '${manifest['params'] ?? ''}';
    final m = RegExp(r'-port\s+(\d+)').firstMatch(params);
    if (m != null) port = int.parse(m.group(1)!);
  }
  if (port <= 0 || port > 65535) {
    throw const FormatException('DS 插件清单没声明端口，已拒装');
  }
  final extraFiles = <String, List<int>>{};
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.replaceAll('\\', '/');
    final rel = name.startsWith(prefix) ? name.substring(prefix.length) : name;
    if (rel.isEmpty || rel == 'plugin.json' || identical(file, binaryFile)) {
      continue;
    }
    if (rel.contains('..') || rel.startsWith('/')) continue;
    extraFiles[rel] = file.content as List<int>;
  }
  final binaryBase = binaryRel.split('/').last;
  // 落盘 id 优先市场 id（2026-12-24 审计：二进制名推导
  // duoju/xjpan/hg/frpc 与市场 id 对不上，记账一丢打开/
  // 卸载找错目录、角色表也对不上）；本地导入无市场 id
  // 再按清单 name 全量、最后二进制名推导。
  var id = _asciiId(preferredId);
  if (id.isEmpty) id = _asciiId('${manifest['name'] ?? ''}');
  if (id.isEmpty) {
    id = _asciiId(binaryBase.split('-').first.split('.').first);
  }
  if (id.isEmpty) {
    throw const FormatException('DS 插件取不出英文标识，已拒装');
  }
  final name = '${manifest['name'] ?? id}'.trim();
  var homePath = '${manifest['homePath'] ?? ''}'.trim();
  if (homePath.isEmpty) {
    final homeUrl = '${manifest['homeUrl'] ?? ''}'.trim();
    final uri = Uri.tryParse(homeUrl);
    if (uri != null && uri.path.isNotEmpty && uri.path != '/') {
      homePath = uri.path;
    }
  }
  // clash-meta 面板在 /ui（包说明明示），根路径是 REST
  // 接口打开只见 JSON；清单没声明 homePath 时按已知包补。
  if (homePath.isEmpty &&
      (id == 'clash-meta' || name.toLowerCase().contains('clash'))) {
    homePath = '/ui';
  }
  if (homePath.isNotEmpty && !homePath.startsWith('/')) {
    homePath = '/$homePath';
  }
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
      params: '${manifest['params'] ?? ''}'.trim(),
      env: manifest['env'] is Map
          ? (manifest['env'] as Map).map((k, v) => MapEntry('$k', '$v'))
          : const <String, String>{},
      healthPath: healthPath,
      homePath: homePath,
    ),
    binary,
    iconFile?.content as List<int>?,
    extraFiles,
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
    final root =
        _rootOverride ??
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
  /// [preferredId] 为市场 id，落盘目录优先用它（见 parse）。
  Future<DsBinaryPluginInfo> installBytes(
    List<int> bytes, {
    String preferredId = '',
  }) => _serialized(() => _installBytes(bytes, preferredId: preferredId));

  Future<DsBinaryPluginInfo> _installBytes(
    List<int> bytes, {
    String preferredId = '',
  }) async {
    final pkg = parseDsBinaryZip(bytes, preferredId: preferredId);
    if (pkg == null) {
      throw const FormatException('不是 DS 二进制插件包（缺 plugin.json runtime=binary）');
    }
    final info = pkg.info;
    if (isRemovedJuduoxing(info.id, info.name, info.title)) {
      throw const FormatException('聚多星已删除，不再安装');
    }
    await stop(info.id);
    final dir = await _pluginDir(info.id);
    // 覆盖装清旧文件（陈旧网页资产/旧二进制不留），只保留
    // data/ 数据目录；config 模板在 sdcard 的包不受影响。
    if (await dir.exists()) {
      await for (final entity in dir.list()) {
        final base = entity.path.split('/').last;
        if (base == 'data') continue;
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    }
    await dir.create(recursive: true);
    final binaryFile = File('${dir.path}/bin/${info.binaryName}');
    await binaryFile.parent.create(recursive: true);
    await binaryFile.writeAsBytes(pkg.binary, flush: true);
    try {
      await Process.run('chmod', ['755', binaryFile.path]);
    } catch (_) {
      // chmod 不可用时靠 linker64 拉起（只需可读）。
    }
    for (final extra in pkg.extraFiles.entries) {
      final target = File('${dir.path}/${extra.key}');
      await target.parent.create(recursive: true);
      await target.writeAsBytes(extra.value, flush: true);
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

  Future<bool> _healthy(int port, [String healthPath = '']) async {
    // 清单声明的健康路径优先，其次 /health；HTTP 任意状态码
    // 都算活着（根路径 404/401 也是服务在听），最后 TCP 兜底
    // （MuseTV 市场 binary 包健康口径不一，只认 /health 200
    // 会把已起来的服务判超时）。
    final paths = <String>{
      if (healthPath.isNotEmpty)
        healthPath.startsWith('/') ? healthPath : '/$healthPath',
      '/health',
    };
    for (final path in paths) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      try {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        final resp = await req.close().timeout(const Duration(seconds: 3));
        await resp.drain<void>();
        return true;
      } catch (_) {
        // 换下一条路径/TCP 兜底。
      } finally {
        client.close(force: true);
      }
    }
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

  /// 拉起后端并等健康检查；已在跑直接 true。失败原因进 [lastError]。
  Future<bool> ensureRunning(String id) async {
    final info = await infoOf(id);
    if (info == null) {
      lastError = '插件未安装';
      return false;
    }
    if (await _healthy(info.port, info.healthPath)) return true;
    final dir = await _pluginDir(id);
    final binaryPath = '${dir.path}/bin/${info.binaryName}';
    if (!await File(binaryPath).exists()) {
      lastError = '「${info.title}」二进制缺失，重装插件后再试';
      return false;
    }
    final dataDir = Directory('${dir.path}/data');
    await dataDir.create(recursive: true);
    // 清单 params 原样拆 argv（{port}/{dir} 占位替换）；
    // 没声明 params 的老包（多聚）照旧 -port/-dir。
    final args = info.params.trim().isEmpty
        ? ['-port', '${info.port}', '-dir', dataDir.path]
        : splitDsBinaryParams(info.params)
              .map(
                (a) =>
                    expandDsPlaceholders(a, port: info.port, dir: dataDir.path),
              )
              .toList();
    final env = {
      'HOME': dataDir.path,
      'TMPDIR': dataDir.path,
      'DS_PLUGIN_DIR': dir.path,
      for (final e in info.env.entries)
        e.key: expandDsPlaceholders(
          e.value,
          port: info.port,
          dir: dataDir.path,
        ),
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
    _watchProcess(id, dir);
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await _healthy(info.port, info.healthPath)) return true;
      if (!_processes.containsKey(id)) break;
    }
    final tail = await _logTail(dir);
    lastError =
        '「${info.title}」后端启动失败'
        '${tail.isEmpty ? '，稍后重试' : '：$tail'}'
        '${info.needsAllFilesAccess ? '（此插件要写手机根目录，请确认已授予所有文件访问权限）' : ''}';
    return false;
  }

  /// 进程日志落盘 + pid 落盘 + 秒退监听：启动失败能看
  /// 到子进程原话，不再只有一句「启动超时」；pid 供
  /// app 重启后杀孤儿后端。
  void _watchProcess(String id, Directory dir) {
    final process = _processes[id];
    if (process == null) return;
    unawaited(
      File('${dir.path}/plugin.pid')
          .writeAsString('${process.pid}', flush: true)
          .catchError((_) => File('${dir.path}/plugin.pid')),
    );
    final logFile = File('${dir.path}/plugin.log');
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
      final file = File('${dir.path}/plugin.log');
      if (!await file.exists()) return '';
      final text = await file.readAsString();
      final lines = text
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
    if (process != null) {
      await _killTree(process.pid);
      process.kill();
    }
    // app 重启后的孤儿后端：按落盘 pid 杀（含子进程），
    // 卸载删目录时不再有进程占端口/写文件。
    try {
      final dir = await _pluginDir(id);
      final pidFile = File('${dir.path}/plugin.pid');
      if (await pidFile.exists()) {
        final pid = int.tryParse((await pidFile.readAsString()).trim());
        if (pid != null && pid > 0 && pid != process?.pid) {
          await _killTree(pid);
        }
        await pidFile.delete();
      }
    } catch (_) {}
    // 进程可能是上次启动留下的：走后端自带 shutdown 口（有则关）。
    final info = await infoOf(id);
    if (info == null) return;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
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

/// 杀进程树：先子进程后本体（detached 后端常再拉子进程，
/// 只 kill 本体子进程还占端口）。pkill 不可用静默。
Future<void> _killTree(int pid) async {
  try {
    await Process.run('pkill', ['-TERM', '-P', '$pid']);
  } catch (_) {}
  try {
    await Process.run('kill', ['-TERM', '$pid']);
  } catch (_) {}
}
