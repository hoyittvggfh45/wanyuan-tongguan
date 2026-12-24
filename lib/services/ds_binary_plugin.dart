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
    this.declaredPort = 0,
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

  /// 实际使用端口（用户改过/冲突自动换过后落盘保存，
  /// 打开页与健康检查都认它）。
  final int port;

  /// 清单声明端口（plugin.json healthCheck/params）；
  /// 0 表示与 [port] 相同（旧落盘无此字段）。
  final int declaredPort;
  final String binaryName;

  int get manifestPort => declaredPort > 0 ? declaredPort : port;

  /// 端口被改过（手动改或冲突自动换），与清单不一致。
  bool get portChanged => port != manifestPort;

  DsBinaryPluginInfo copyWithPort(int newPort) => DsBinaryPluginInfo(
    id: id,
    name: name,
    title: title,
    version: version,
    desc: desc,
    port: newPort,
    declaredPort: manifestPort,
    binaryName: binaryName,
    params: params,
    env: env,
    healthPath: healthPath,
    homePath: homePath,
  );

  String homeUrlForPort(int actualPort) =>
      'http://127.0.0.1:$actualPort${homePath.isEmpty ? '/' : homePath}';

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

  String get homeUrl => homeUrlForPort(port);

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
    'declaredPort': manifestPort,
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
      declaredPort: raw['declaredPort'] is num
          ? (raw['declaredPort'] as num).toInt()
          : port,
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

/// 端口冲突与改端口（2026-12-24 鸿蒙群反馈「请支持更改
/// 端口。现在端口有冲突，打不开」）：此前每个模块端口
/// 写死在清单里，端口被别的服务/应用占了就永远打不开，
/// 健康检查还会把占口的服务误认成自己的。现口径：
/// 打开时发现端口被占（且不是自己已在跑的进程）自动
/// 换一个空闲端口并落盘，启动参数/环境里的旧端口同步
/// 改写；打开页也可手动改端口（见 DsPluginPage），
/// 改后落盘、覆盖装保留。
Future<bool> dsPortIsFree(int port) async {
  if (port <= 0 || port > 65535) return false;
  try {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    await socket.close();
    return true;
  } catch (_) {
    return false;
  }
}

/// 进程是否还活着（kill -0 探活）：detached 进程不能
/// 读 exitCode（抛 Bad state），秒退判定走这里。
Future<bool> dsProcessAlive(int pid) async {
  if (pid <= 0) return false;
  try {
    final result = await Process.run('kill', ['-0', '$pid']);
    return result.exitCode == 0;
  } catch (_) {
    return true;
  }
}

/// 从 [preferred] 的下一个起找空闲端口（避开 [avoid] 里
/// 其它已装模块的端口），找不到回 null。
Future<int?> findFreeDsPort(int preferred, {Set<int> avoid = const {}}) async {
  for (var i = 1; i <= 200; i++) {
    final candidate = preferred + i;
    if (candidate > 65535) break;
    if (avoid.contains(candidate)) continue;
    if (await dsPortIsFree(candidate)) return candidate;
  }
  for (var candidate = 1024; candidate < preferred; candidate++) {
    if (avoid.contains(candidate)) continue;
    if (await dsPortIsFree(candidate)) return candidate;
  }
  return null;
}

/// 把参数文本里的旧端口改写成新端口：只认 -port/--port/
/// -p 后跟端口、127.0.0.1:端口/0.0.0.0:端口/localhost:端口
/// 三种明确形态，不误伤路径/密码里的同串数字。
String rewriteDsPortText(String text, int from, int to) {
  if (from == to || text.isEmpty) return text;
  var out = text.replaceAllMapped(
    RegExp('(--port|-port|-p)(\\s+|=)$from\\b'),
    (m) => '${m[1]}${m[2]}$to',
  );
  // --listen :8999 / --addr 0.0.0.0:8999 / --bind=:8999 形态。
  out = out.replaceAllMapped(
    RegExp(
      '(--listen|-listen|--addr|--address|--bind)(\\s+|=)([^\\s]*:)$from\\b',
    ),
    (m) => '${m[1]}${m[2]}${m[3]}$to',
  );
  out = out.replaceAllMapped(
    RegExp('(--listen|-listen|--addr|--address|--bind)(\\s+|=)$from\\b'),
    (m) => '${m[1]}${m[2]}$to',
  );
  // port=8999 / listen=8999 键值形态（词界防误伤 mport 等）。
  out = out.replaceAllMapped(
    RegExp(
      r'(?<![\w.-])(port|listen|addr|address)(\s*=\s*)'
      '$from\\b',
    ),
    (m) => '${m[1]}${m[2]}$to',
  );
  out = out.replaceAllMapped(
    RegExp('(127\\.0\\.0\\.1|0\\.0\\.0\\.0|localhost):$from\\b'),
    (m) => '${m[1]}:$to',
  );
  return out;
}

/// 环境变量改端口：键名带 PORT 且值就是旧端口的整值换，
/// 其余值走 [rewriteDsPortText] 明确形态。
Map<String, String> rewriteDsPortEnv(
  Map<String, String> env,
  int from,
  int to,
) {
  if (from == to) return env;
  return {
    for (final e in env.entries)
      e.key: _dsEnvPortValue(e.key, e.value, from, to),
  };
}

String _dsEnvPortValue(String key, String value, int from, int to) {
  final upper = key.toUpperCase();
  final trimmed = value.trim();
  final portKey =
      upper.contains('PORT') ||
      upper.contains('ADDR') ||
      upper.contains('LISTEN') ||
      upper.contains('BIND');
  if (portKey && trimmed == '$from') return '$to';
  if (portKey && trimmed == ':$from') return ':$to';
  return rewriteDsPortText(value, from, to);
}

/// 壳自己占的本机端口（KTV 明文代理 1899、本地媒体代理
/// 9978-9998）：模块改口/自动换口不许占上，代理没起时
/// 端口空闲检查挡不住。
const Set<int> kDsShellReservedPorts = {
  1899,
  9978,
  9979,
  9980,
  9981,
  9982,
  9983,
  9984,
  9985,
  9986,
  9987,
  9988,
  9989,
  9990,
  9991,
  9992,
  9993,
  9994,
  9995,
  9996,
  9997,
  9998,
};

/// 跨家族端口注册表（binary 与 server 两店共用）：撞口
/// 检查此前只看同家族，把模块改到另一家族停机模块的
/// 落盘端口上会持久化撞口。两店 installed/setPort/move
/// 时登记自家端口，避让集合读这里（owner 为模块 id）。
final Map<int, String> dsCrossFamilyPortOwners = {};

void dsRegisterModulePort(String owner, int port) {
  dsCrossFamilyPortOwners.removeWhere((_, o) => o == owner);
  if (port > 0) dsCrossFamilyPortOwners[port] = owner;
}

Set<int> dsAvoidPortsFor(String owner) => {
  ...kDsShellReservedPorts,
  for (final e in dsCrossFamilyPortOwners.entries)
    if (e.value != owner) e.key,
};

/// pid 文件里的进程是否还活着：孤儿复用先验身份——pid
/// 已死而端口还健康，听的是占口的别人服务，不许误认
/// 成自己（自动换口会被误认短路，2026-12-24 审计）。
Future<bool> dsPidFileAlive(File pidFile) async {
  try {
    if (!await pidFile.exists()) return false;
    final pid = int.tryParse((await pidFile.readAsString()).trim());
    if (pid == null || pid <= 0) return false;
    return await dsProcessAlive(pid);
  } catch (_) {
    return false;
  }
}

/// 配置文件第二处端口通用同步：模块把端口写进自己的
/// 配置文件并优先于参数/环境读时（iptv system-config
/// 同病），改口/自动换口/拉起前把 [roots] 下配置文件里
/// 的旧端口同步成实际端口。只碰常见配置扩展名、1MB
/// 内、明确形态（"port":旧 / port:旧 / port=旧 /
/// adminPort=任意 / external-controller host:任意 /
/// host:旧），不误伤数据库与二进制。返回同步过的文件。
Future<List<String>> syncDsConfigPortFiles({
  required List<Directory> roots,
  required int from,
  required int to,
  List<String> extraFiles = const [],
}) async {
  if (from == to) return const [];
  const exts = {
    '.json',
    '.yaml',
    '.yml',
    '.toml',
    '.ini',
    '.conf',
    '.cfg',
    '.txt',
    '.env',
    '.properties',
  };
  final synced = <String>[];
  final seen = <String>{};
  Future<void> syncFile(File file) async {
    if (!seen.add(file.path)) return;
    try {
      if (!await file.exists()) return;
      if (await file.length() > 1024 * 1024) return;
      var text = await file.readAsString();
      final before = text;
      // adminPort/external-controller 是 frp/clash 的第二处，
      // 配置值可能已偏离落盘口，认任意旧值直接钉实际口。
      text = text.replaceAllMapped(
        RegExp(r'(adminPort\s*=\s*)\d+'),
        (m) => '${m[1]}$to',
      );
      text = text.replaceAllMapped(
        RegExp(r'(external-controller\s*:\s*[^\s:]+:)\d+'),
        (m) => '${m[1]}$to',
      );
      text = text.replaceAllMapped(
        RegExp('("port"\\s*:\\s*)$from\\b'),
        (m) => '${m[1]}$to',
      );
      text = text.replaceAllMapped(
        RegExp(
          r'(?<![\w.-])(port\s*[:=]\s*)'
          '$from\\b',
        ),
        (m) => '${m[1]}$to',
      );
      text = rewriteDsPortText(text, from, to);
      if (text != before) {
        await file.writeAsString(text, flush: true);
        synced.add(file.path);
      }
    } catch (_) {}
  }

  for (final path in extraFiles) {
    await syncFile(File(path));
  }
  for (final root in roots) {
    try {
      if (!await root.exists()) continue;
      await for (final entity in root.list(recursive: true)) {
        if (entity is! File) continue;
        final lower = entity.path.toLowerCase();
        if (!exts.any(lower.endsWith)) continue;
        // 源码与日志不碰，只同步数据/配置目录文件。
        if (lower.endsWith('.log')) continue;
        await syncFile(entity);
      }
    } catch (_) {}
  }
  return synced;
}

/// 这个模块的端口能不能靠改参数/环境换掉：没声明 params
/// 的老包走 -port 兜底可换；params/env 带 {port} 占位或
/// 写死旧端口可改写。frp 这类端口只写在配置文件里
/// （params 只有 -c 配置路径）改参数换不掉，自动换口
/// 不走它，手动改口时同步改配置文件（见 setPort）。
bool dsBinaryCanRewritePort(DsBinaryPluginInfo info) {
  if (info.params.trim().isEmpty) return true;
  if (info.params.contains('{port}')) return true;
  if (rewriteDsPortText(info.params, info.manifestPort, -1) != info.params) {
    return true;
  }
  final env = rewriteDsPortEnv(info.env, info.manifestPort, -1);
  return env.entries.any((e) => e.value != info.env[e.key]) ||
      info.env.values.any((v) => v.contains('{port}'));
}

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

  /// 最近一次端口自动更换说明（冲突换口后打开页明示，
  /// 不静默换口让用户找不到服务）。
  String? lastPortNotice;

  final Map<String, int> _actualPorts = {};

  int actualPortOf(DsBinaryPluginInfo info) =>
      _actualPorts[info.id] ?? info.port;

  Future<void> _persistInfo(DsBinaryPluginInfo info) async {
    final dir = await _pluginDir(info.id);
    await dir.create(recursive: true);
    await File(
      '${dir.path}/plugin-info.json',
    ).writeAsString(jsonEncode(info.toJson()), flush: true);
  }

  /// 手动改端口（打开页「改端口」）：校验范围与占用，
  /// 停旧进程后落盘，下次打开按新端口拉起（参数/环境
  /// 旧端口同步改写）。frp 这类端口写在配置文件里的，
  /// 同步改配置文件 adminPort。改回清单端口即恢复默认。
  Future<DsBinaryPluginInfo> setPort(String id, int newPort) async {
    if (newPort < 1024 || newPort > 65535) {
      throw const FormatException('端口要在 1024-65535 之间');
    }
    final info = await infoOf(id);
    if (info == null) throw const FormatException('插件未安装');
    if (newPort == info.port) return info;
    final others = await installed();
    for (final e in others.values) {
      dsRegisterModulePort(e.id, e.port);
    }
    if (others.values.any((e) => e.id != id && e.port == newPort) ||
        dsAvoidPortsFor(id).contains(newPort)) {
      throw FormatException('端口 $newPort 已被其它已装模块占用，换一个');
    }
    if (!await dsPortIsFree(newPort)) {
      throw FormatException('端口 $newPort 已被占用，换一个');
    }
    await stop(id);
    final updated = info.copyWithPort(newPort);
    // 配置文件第二处端口通用同步（不只 frp）：可改写
    // 参数的模块（clash/OpenList）配置里也可能写死旧口
    // 并优先读，改口当场同步数据目录+声明配置路径。
    final dir = await _pluginDir(id);
    await syncDsConfigPortFiles(
      roots: [Directory('${dir.path}/data')],
      from: info.port,
      to: newPort,
      extraFiles: info.configPaths,
    );
    await _persistInfo(updated);
    dsRegisterModulePort(id, newPort);
    _actualPorts.remove(id);
    lastPortNotice = '「${info.title}」端口已改为 $newPort';
    installedRevision.value++;
    return updated;
  }

  /// 冲突自动换口：找空闲端口（避开其它已装模块端口）
  /// 落盘保存，返回新信息；找不到回 null。
  Future<DsBinaryPluginInfo?> _moveToFreePort(DsBinaryPluginInfo info) async {
    final others = await installed();
    for (final e in others.values) {
      dsRegisterModulePort(e.id, e.port);
    }
    final free = await findFreeDsPort(
      info.port,
      avoid: dsAvoidPortsFor(info.id),
    );
    if (free == null) return null;
    final updated = info.copyWithPort(free);
    final dir = await _pluginDir(info.id);
    await syncDsConfigPortFiles(
      roots: [Directory('${dir.path}/data')],
      from: info.port,
      to: free,
      extraFiles: info.configPaths,
    );
    await _persistInfo(updated);
    dsRegisterModulePort(info.id, free);
    lastPortNotice = '「${info.title}」端口 ${info.port} 被占用，已自动改用 $free';
    installedRevision.value++;
    return updated;
  }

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
    var info = pkg.info;
    if (isRemovedJuduoxing(info.id, info.name, info.title)) {
      throw const FormatException('聚多星已删除，不再安装');
    }
    // 覆盖装保留用户改过的端口，不被新包清单端口打回
    // 冲突口（改端口落盘口径）。
    final oldInfo = await infoOf(info.id);
    if (oldInfo != null && oldInfo.portChanged) {
      info = info.copyWithPort(oldInfo.port);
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
    _actualPorts.remove(id);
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

  /// 拉起后端并等健康检查；已在跑直接 true。失败原因进
  /// [lastError]。端口被占（且不是自己已在跑的进程/孤儿
  /// 后端）时自动换空闲端口落盘再拉起，参数/环境旧端口
  /// 同步改写（2026-12-24 群反馈端口冲突打不开）。
  final Map<String, Future<bool>> _ensureInFlight = {};

  Future<bool> ensureRunning(String id) {
    // 并发拉起串行共飞：autoStart 与打开页/消费端撞上
    // 不重复起两份、不各自动换口竞相落盘。
    // whenComplete 回调必须回 void：回 remove 的 Future
    // 本身会等自己死锁。
    return _ensureInFlight[id] ??= _ensureRunning(id).whenComplete(() {
      _ensureInFlight.remove(id);
    });
  }

  Future<bool> _ensureRunning(String id) async {
    final loaded = await infoOf(id);
    if (loaded == null) {
      lastError = '插件未安装';
      return false;
    }
    var info = loaded;
    dsRegisterModulePort(id, info.port);
    final dir = await _pluginDir(id);
    // 自己拉起的进程还活着且健康：直接复用。进程已死
    // 而端口还健康是占口的别人服务，清记录走换口路。
    if (_processes.containsKey(id) &&
        await dsProcessAlive(_processes[id]!.pid) &&
        await _healthy(info.port, info.healthPath)) {
      _actualPorts[id] = info.port;
      return true;
    }
    _processes.remove(id);
    // app 重启后的孤儿后端：pid 还活着且健康才复用，
    // pid 已死不误认占口者（自动换口不被短路）。
    final pidFile = File('${dir.path}/plugin.pid');
    if (await dsPidFileAlive(pidFile) &&
        await _healthy(info.port, info.healthPath)) {
      _actualPorts[id] = info.port;
      return true;
    }
    final binaryPath = '${dir.path}/bin/${info.binaryName}';
    if (!await File(binaryPath).exists()) {
      lastError = '「${info.title}」二进制缺失，重装插件后再试';
      return false;
    }
    final dataDir = Directory('${dir.path}/data');
    await dataDir.create(recursive: true);
    for (var attempt = 0; attempt < 3; attempt++) {
      // 端口被别的服务占了：能改参数换口的自动换，
      // 不能的（frp 配置写死）明示改端口/改配置。
      if (!await dsPortIsFree(info.port)) {
        if (!dsBinaryCanRewritePort(info)) {
          lastError =
              '「${info.title}」端口 ${info.port} 被占用，'
              '点右上角改端口换一个（会同步改配置文件），或先关掉占口的服务';
          return false;
        }
        final moved = await _moveToFreePort(info);
        if (moved == null) {
          lastError = '「${info.title}」端口 ${info.port} 被占用且找不到空闲端口';
          return false;
        }
        info = moved;
      }
      // 拉起前同步配置第二处：覆盖装保留的旧配置端口
      // （清单口/上次实际口）钉到本轮实际端口。
      await syncDsConfigPortFiles(
        roots: [dataDir],
        from: info.manifestPort,
        to: info.port,
        extraFiles: info.configPaths,
      );
      // 清单 params 拆 argv：先把清单端口改写成实际端口，
      // 再替换 {port}/{dir} 占位；没声明 params 的老包
      // （多聚）照旧 -port/-dir。
      final args = info.params.trim().isEmpty
          ? ['-port', '${info.port}', '-dir', dataDir.path]
          : splitDsBinaryParams(
                  rewriteDsPortText(info.params, info.manifestPort, info.port),
                )
                .map(
                  (a) => expandDsPlaceholders(
                    a,
                    port: info.port,
                    dir: dataDir.path,
                  ),
                )
                .toList();
      final env = {
        'HOME': dataDir.path,
        'TMPDIR': dataDir.path,
        'DS_PLUGIN_DIR': dir.path,
        for (final e in rewriteDsPortEnv(
          info.env,
          info.manifestPort,
          info.port,
        ).entries)
          e.key: expandDsPlaceholders(
            e.value,
            port: info.port,
            dir: dataDir.path,
          ),
      };
      // 本轮日志从头记，绑定失败判定不吃上一轮旧日志。
      try {
        await File('${dir.path}/plugin.log').writeAsString('', flush: true);
      } catch (_) {}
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
      var exited = false;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!await dsProcessAlive(_processes[id]?.pid ?? -1)) {
          // 自己进程已退：日志是绑定失败说明端口被抢，
          // 健康的是占口者不许误认成功；无绑定失败且
          // 健康是守护化子进程在听，算起成功。
          final tail0 = await _logTail(dir);
          final bind0 =
              tail0.contains('address already in use') ||
              tail0.contains('EADDRINUSE') ||
              tail0.contains('bind:') ||
              tail0.contains('listen tcp');
          if (!bind0 && await _healthy(info.port, info.healthPath)) {
            _actualPorts[id] = info.port;
            return true;
          }
          _processes.remove(id);
          exited = true;
          break;
        }
        if (await _healthy(info.port, info.healthPath)) {
          _actualPorts[id] = info.port;
          return true;
        }
      }
      final tail = await _logTail(dir);
      final bindFailed =
          tail.contains('address already in use') ||
          tail.contains('EADDRINUSE') ||
          tail.contains('bind:') ||
          tail.contains('listen tcp');
      if (exited && bindFailed && dsBinaryCanRewritePort(info)) {
        // 拉起瞬间端口被抢（预检与绑定之间竞态）：换口重试。
        final moved = await _moveToFreePort(info);
        if (moved != null) {
          info = moved;
          continue;
        }
      }
      lastError =
          '「${info.title}」后端启动失败（端口 ${info.port}）'
          '${tail.isEmpty ? '，稍后重试' : '：$tail'}'
          '${info.needsAllFilesAccess ? '（此插件要写手机根目录，请确认已授予所有文件访问权限）' : ''}';
      return false;
    }
    lastError = '「${info.title}」端口冲突多次换口仍起不来，点右上角改端口手动换一个';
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
    // detachedWithStdio 进程读 exitCode 直接抛
    // Bad state: Process is detached（2026-12-24 端口
    // 单测真拉起抓到，打开模块当场崩）：秒退判定改
    // wait 循环里 kill -0 探活，不碰 exitCode。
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
    var hadPidFile = false;
    try {
      final dir = await _pluginDir(id);
      final pidFile = File('${dir.path}/plugin.pid');
      if (await pidFile.exists()) {
        hadPidFile = true;
        final pid = int.tryParse((await pidFile.readAsString()).trim());
        if (pid != null && pid > 0 && pid != process?.pid) {
          await _killTree(pid);
        }
        await pidFile.delete();
      }
    } catch (_) {}
    // 后端自带 shutdown 口只在确有自己进程（本会话拉起或
    // pid 落盘）时才打：端口被别的服务占时不能把关机
    // 请求打到别人服务上（端口冲突口径）。
    if (process == null && !hadPidFile) return;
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
