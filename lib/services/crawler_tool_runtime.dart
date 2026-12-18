import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// 爬虫工具运行时（2026-12-16 用户令：Termux 源码整合进壳爬虫、
/// 自动安装依赖、与爬虫合并改善）。
///
/// 不搬 Termux 代码（GPLv3、包名写死、完整用户空间过大）：借它
/// 「工具包 + 依赖仓库」模型做受控运行时——白名单工具、清单校验、
/// 依赖拓扑自动安装、原生统一执行（超时/限长/目录隔离/无 shell）。
/// 现有 Chaquopy/QuickJS 爬虫是主链，本运行时只补真 curl/Node/
/// sqlite3/git 这类系统工具能力，失败降级回原链。
class CrawlerToolSpec {
  const CrawlerToolSpec({
    required this.name,
    required this.license,
    required this.purpose,
    this.dependencies = const [],
  });
  final String name;
  final String license;
  final String purpose;
  final List<String> dependencies;
}

/// 白名单工具目录：只有这里的工具能装、能跑；依赖也是白名单内
/// 的支撑包（证书/加密库），自动安装按拓扑序先装依赖。
const Map<String, CrawlerToolSpec> kCrawlerToolCatalog = {
  'ca-certificates': CrawlerToolSpec(
    name: 'ca-certificates',
    license: 'MPL-2.0',
    purpose: 'TLS 根证书',
  ),
  'openssl': CrawlerToolSpec(
    name: 'openssl',
    license: 'Apache-2.0',
    purpose: 'TLS/加密库',
    dependencies: ['ca-certificates'],
  ),
  'curl': CrawlerToolSpec(
    name: 'curl',
    license: 'curl',
    purpose: '完整 TLS/重定向/Cookie 取页与大文件下载',
    dependencies: ['openssl', 'ca-certificates'],
  ),
  'sqlite3': CrawlerToolSpec(
    name: 'sqlite3',
    license: 'Public Domain',
    purpose: '合库/查库/修库',
  ),
  'node': CrawlerToolSpec(
    name: 'node',
    license: 'MIT',
    purpose: '真 Node.js 跑站点脚本',
    dependencies: ['openssl', 'ca-certificates'],
  ),
  'python': CrawlerToolSpec(
    name: 'python',
    license: 'PSF-2.0',
    purpose: '真 Python 跑 Termux 通用脚本（TVBox 蜘蛛走随包 Chaquopy）',
    dependencies: ['openssl', 'ca-certificates'],
  ),
  'git': CrawlerToolSpec(
    name: 'git',
    license: 'GPL-2.0',
    purpose: '拉规则仓库',
    dependencies: ['openssl', 'ca-certificates'],
  ),
};

bool isCrawlerToolName(String name) => kCrawlerToolCatalog.containsKey(name);

/// Termux 式命令解析（2026-12-18 用户令：Termux 爬虫工具
/// 合并进 app 爬虫工具）：爬取窗口终端里敲的命令在这里拆成
/// 白名单工具 + 参数数组，原生侧不拼 shell。只认白名单工具
/// 打头（可带 ./ 或 bin/ 前缀），引号内空格不拆，shell 元
/// 字符（; | & > < ` $ 换行）一律拒——要管道重定向的活
/// 走爬虫本体，不在终端里拼。
({String tool, List<String> args}) parseCrawlerToolCommand(String input) {
  final text = input.trim();
  if (text.isEmpty) throw const FormatException('命令是空的');
  if (RegExp(r'[;|&><`$\n\r]').hasMatch(text)) {
    throw const FormatException('终端只跑单个白名单工具，不支持管道/重定向/拼接');
  }
  final parts = <String>[];
  final buf = StringBuffer();
  String? quote;
  var escaped = false;
  for (final ch in text.split('')) {
    if (escaped) {
      buf.write(ch);
      escaped = false;
    } else if (ch == r'\' && quote != "'") {
      escaped = true;
    } else if (quote != null) {
      if (ch == quote) {
        quote = null;
      } else {
        buf.write(ch);
      }
    } else if (ch == "'" || ch == '"') {
      quote = ch;
    } else if (ch == ' ' || ch == '\t') {
      if (buf.isNotEmpty) {
        parts.add(buf.toString());
        buf.clear();
      }
    } else {
      buf.write(ch);
    }
  }
  if (quote != null) throw const FormatException('引号没闭合');
  if (buf.isNotEmpty) parts.add(buf.toString());
  if (parts.isEmpty) throw const FormatException('命令是空的');
  var tool = parts.first;
  if (tool.startsWith('./')) tool = tool.substring(2);
  if (tool.startsWith('bin/')) tool = tool.substring(4);
  if (!isCrawlerToolName(tool)) {
    throw FormatException(
      '不在白名单的爬虫工具：${parts.first}（可用：${kCrawlerToolCatalog.keys.join('、')}）',
    );
  }
  return (tool: tool, args: parts.sublist(1));
}

/// 依赖解析：给定想要的工具与已装集合，返回自动安装顺序
/// （依赖在前、已装跳过、去重）。未知工具/循环依赖抛错明示，
/// 不静默装一半。
List<String> crawlerToolInstallPlan(
  Iterable<String> wanted, {
  Set<String> installed = const {},
}) {
  final plan = <String>[];
  final visiting = <String>{};
  final done = <String>{...installed};
  void visit(String name) {
    if (done.contains(name)) return;
    final spec = kCrawlerToolCatalog[name];
    if (spec == null) throw FormatException('不在白名单的爬虫工具：$name');
    if (!visiting.add(name)) {
      throw FormatException('爬虫工具依赖成环：$name');
    }
    for (final dep in spec.dependencies) {
      visit(dep);
    }
    visiting.remove(name);
    done.add(name);
    plan.add(name);
  }

  for (final name in wanted) {
    visit(name.trim());
  }
  return plan;
}

/// 工具包清单（插件市场 format=crawler-tool 的 zip 内 manifest.json）。
class CrawlerToolManifest {
  const CrawlerToolManifest({
    required this.name,
    required this.version,
    required this.license,
    required this.entry,
    required this.sha256,
    this.dependencies = const [],
  });
  final String name;
  final String version;
  final String license;

  /// 包内入口相对路径，恒 `bin/<name>`，不许穿越/绝对路径。
  final String entry;
  final String sha256;
  final List<String> dependencies;

  factory CrawlerToolManifest.fromJson(Map<String, dynamic> json) {
    final name = '${json['name'] ?? ''}'.trim();
    final entry = '${json['entry'] ?? ''}'.trim();
    final sha = '${json['sha256'] ?? ''}'.trim().toLowerCase();
    if (!isCrawlerToolName(name)) {
      throw FormatException('工具包不在白名单：$name');
    }
    if (entry != 'bin/$name') {
      throw FormatException('工具包入口不合规：$entry（应为 bin/$name）');
    }
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) {
      throw const FormatException('工具包清单缺合法 sha256');
    }
    final deps = (json['dependencies'] as List? ?? const [])
        .map((e) => '$e'.trim())
        .toList();
    for (final dep in deps) {
      if (!isCrawlerToolName(dep)) {
        throw FormatException('工具包依赖不在白名单：$dep');
      }
    }
    return CrawlerToolManifest(
      name: name,
      version: '${json['version'] ?? ''}'.trim(),
      license: '${json['license'] ?? ''}'.trim(),
      entry: entry,
      sha256: sha,
      dependencies: deps,
    );
  }
}

/// 随包已有的 Python 模块（chaquopy pip 清单 + 标准库常用项）：
/// 蜘蛛 import 到这些不算缺依赖。
const Set<String> kBundledPyModules = {
  // 框架垫片（宿主注入，261/261 自家站必 import，2026-12-18 统计）
  'base', 'spider',
  // chaquopy 随包 pip 直装
  'requests', 'Crypto', 'Cryptodome', 'bs4', 'lxml', 'pyquery',
  'cloudscraper', 'websocket', 'httpx',
  // 上面随包包的传递依赖
  'urllib3', 'certifi', 'charset_normalizer', 'idna', 'soupsieve',
  'cssselect',
  // 注：curl_cffi 不在此列——Android 无轮子装不了，宿主 try 降级，
  // 指纹取页走 curl 工具包+cloudscraper（旧表谎报随包已摘）。
};

/// 模块名 → PyPI 包名（纯 Python 可自动装的才进表；带原生扩展
/// 的不在表内，缺了明示走随包/工具运行时，不假装能 pip 装）。
const Map<String, String> kPyModulePackages = {
  'yaml': 'pyyaml',
  'fake_useragent': 'fake-useragent',
  'demjson3': 'demjson3',
  'jsonpath': 'jsonpath',
  'parsel': 'parsel',
  'w3lib': 'w3lib',
  'tldextract': 'tldextract',
  'rsa': 'rsa',
  'pyDes': 'pyDes',
};

/// 原生/运行时类依赖：pip 自动装解决不了，明示走哪条路，
/// 不假装能装（2026-12-18 站点 py 依赖统计定版）。
const Map<String, String> kPyNativeOnlyModules = {
  'PIL': 'pillow 须随整包 chaquopy 集成',
  'execjs': '要 JS 引擎：装 node 工具包或走壳内 QuickJS',
  'curl_cffi': 'Android 无轮子：指纹取页走 curl 工具包',
  'cryptography': '原生扩展须随整包集成',
};

/// 常用依赖环境清单（爬取窗口展示）：随包 Python 模块 +
/// 工具包 + JS 引擎，用户一眼看清环境齐不齐。
const List<String> kCrawlerCommonEnv = [
  'Python 3.11 随包：requests/pycryptodome/bs4/lxml/pyquery/'
      'cloudscraper/websocket/httpx + base.spider 框架垫片',
  '工具包：curl/sqlite3/git/openssl/ca-certificates/node/python',
  'JS：壳内 QuickJS（Hope/海阔）+ node 工具包（真 Node API）',
];

const Set<String> _pyStdlib = {
  'abc', 'ast', 'asyncio', 'base64', 'binascii', 'collections', 'concurrent',
  'contextlib', 'copy', 'csv', 'dataclasses', 'datetime', 'decimal', 'enum',
  'functools', 'gzip', 'hashlib', 'hmac', 'html', 'http', 'importlib', 'io',
  'itertools', 'json', 'logging', 'math', 'os', 'pathlib', 'pickle', 'queue',
  'random', 're', 'shutil', 'socket', 'sqlite3', 'ssl', 'string', 'struct',
  'sys', 'threading', 'time', 'traceback', 'types', 'typing', 'unicodedata',
  'urllib', 'uuid', 'xml', 'zipfile', 'zlib', 'inspect', 'operator',
  'pprint', 'secrets', 'subprocess', 'tempfile', 'textwrap', 'warnings',
  'weakref', 'ctypes', 'multiprocessing', 'platform', 'signal', 'stat',
  'tarfile', 'unittest', 'glob', 'email', 'zipimport', 'argparse',
  'codecs', 'locale', 'mimetypes', 'numbers', 'sched', 'select',
  'smtplib', 'stringprep',
};

class PyDependencyPlan {
  const PyDependencyPlan({
    required this.bundled,
    required this.autoInstall,
    required this.unknown,
    this.nativeOnly = const [],
  });

  /// 已随包/标准库，什么都不用装。
  final List<String> bundled;

  /// 可自动安装的 PyPI 包名（去重排序）。
  final List<String> autoInstall;

  /// 不认识的模块：明示，不猜包名乱装。
  final List<String> unknown;

  /// 原生/运行时类：明示走随包整包或工具包，见
  /// [kPyNativeOnlyModules]。
  final List<String> nativeOnly;
}

/// 扫 py 蜘蛛源码 import，给自动安装依赖计划（爬虫改善：
/// 装站前先算缺什么，能自动装的自动装、随包的不重复装、
/// 不认识的明示而不是运行时 ImportError 才发现）。
PyDependencyPlan pyDependencyPlanOf(String source) {
  final modules = <String>{};
  for (final line in source.split('\n')) {
    final text = line.trim();
    var m = RegExp(r'^import\s+([\w\.]+)').firstMatch(text);
    if (m != null) modules.add(m.group(1)!.split('.').first);
    m = RegExp(r'^from\s+([\w\.]+)\s+import').firstMatch(text);
    if (m != null) modules.add(m.group(1)!.split('.').first);
    // import a, b as c
    if (text.startsWith('import ')) {
      for (final part in text.substring(7).split(',')) {
        final name = part.trim().split(RegExp(r'\s+')).first.split('.').first;
        if (RegExp(r'^\w+$').hasMatch(name)) modules.add(name);
      }
    }
  }
  final bundled = <String>[];
  final auto = <String>{};
  final unknown = <String>[];
  final nativeOnly = <String>[];
  for (final mod in modules) {
    if (_pyStdlib.contains(mod) || kBundledPyModules.contains(mod)) {
      bundled.add(mod);
    } else if (kPyNativeOnlyModules.containsKey(mod)) {
      nativeOnly.add('$mod（${kPyNativeOnlyModules[mod]}）');
    } else if (kPyModulePackages.containsKey(mod)) {
      auto.add(kPyModulePackages[mod]!);
    } else {
      unknown.add(mod);
    }
  }
  bundled.sort();
  unknown.sort();
  nativeOnly.sort();
  return PyDependencyPlan(
    bundled: bundled,
    autoInstall: auto.toList()..sort(),
    unknown: unknown,
    nativeOnly: nativeOnly,
  );
}

/// 取页降级链（与现有爬虫合并口径）：装了 curl 工具优先真 curl
/// 指纹，其次 cloudscraper 过盾，再 urllib 保底；没装工具时
/// 与改造前完全一致，不因新运行时改变既有行为。
List<String> crawlerFetchChain({required Set<String> installedTools}) => [
  if (installedTools.contains('curl')) 'curl-tool',
  'cloudscraper',
  'urllib',
];

class CrawlerToolResult {
  const CrawlerToolResult({
    required this.ok,
    required this.exitCode,
    required this.output,
  });
  final bool ok;
  final int exitCode;
  final String output;
}

/// 运行时本体：安装（zip 校验+原子落盘）与执行（原生通道）。
class CrawlerToolRuntime {
  CrawlerToolRuntime({MethodChannel? channel, Directory? rootOverride})
    : _channel = channel ?? const MethodChannel('fqapp/crawler_tools'),
      _rootOverride = rootOverride;

  final MethodChannel _channel;
  final Directory? _rootOverride;

  Future<Directory> root() async {
    final base = _rootOverride ?? await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/crawler_tools');
    await dir.create(recursive: true);
    return dir;
  }

  Future<Set<String>> installedTools() async {
    final dir = await root();
    final bin = Directory('${dir.path}/bin');
    if (!await bin.exists()) return {};
    final names = <String>{};
    await for (final e in bin.list()) {
      if (e is File) {
        final name = e.uri.pathSegments.last;
        if (isCrawlerToolName(name)) names.add(name);
      }
    }
    return names;
  }

  /// 自动安装：按依赖拓扑序逐个装缺的工具；[fetchPackage]
  /// 按工具名取市场包字节（市场分发/本地导入同路），取不到
  /// 明示哪个工具没装上，不假装全装好。
  Future<List<String>> ensureTools(
    Iterable<String> wanted, {
    required Future<List<int>?> Function(String tool) fetchPackage,
  }) async {
    final installed = await installedTools();
    final plan = crawlerToolInstallPlan(wanted, installed: installed);
    final done = <String>[];
    for (final tool in plan) {
      final bytes = await fetchPackage(tool);
      if (bytes == null || bytes.isEmpty) {
        throw StateError('爬虫工具 $tool 的包取不到，未自动安装');
      }
      await installBytes(bytes, expectTool: tool);
      done.add(tool);
    }
    return done;
  }

  /// 装一个工具包 zip：清单白名单+入口 sha256 校验、只释放
  /// bin/<tool> 与 lib/ 下文件、路径穿越拒装、暂存后原子改名。
  Future<CrawlerToolManifest> installBytes(
    List<int> bytes, {
    String? expectTool,
  }) async {
    final archive = ZipDecoder().decodeBytes(bytes);
    ArchiveFile? manifestFile;
    for (final f in archive.files) {
      if (f.name == 'manifest.json') manifestFile = f;
      if (f.name.startsWith('/') || f.name.split('/').contains('..')) {
        throw FormatException('工具包含非法路径：${f.name}');
      }
    }
    if (manifestFile == null) {
      throw const FormatException('工具包缺 manifest.json');
    }
    final manifest = CrawlerToolManifest.fromJson(
      Map<String, dynamic>.from(
        jsonDecode(utf8.decode(manifestFile.content as List<int>)) as Map,
      ),
    );
    if (expectTool != null && manifest.name != expectTool) {
      throw FormatException('工具包名对不上：要 $expectTool，包里是 ${manifest.name}');
    }
    ArchiveFile? entryFile;
    for (final f in archive.files) {
      if (f.name == manifest.entry) entryFile = f;
    }
    if (entryFile == null) {
      throw FormatException('工具包缺入口 ${manifest.entry}');
    }
    final entryBytes = entryFile.content as List<int>;
    if (sha256.convert(entryBytes).toString() != manifest.sha256) {
      throw const FormatException('工具包入口校验没通过，已放弃安装');
    }
    final dir = await root();
    final staging = Directory(
      '${dir.path}/.staging-${manifest.name}-${DateTime.now().microsecondsSinceEpoch}',
    );
    await staging.create(recursive: true);
    try {
      for (final f in archive.files) {
        if (!f.isFile) continue;
        final allowed =
            f.name == manifest.entry ||
            f.name.startsWith('lib/') ||
            f.name == 'manifest.json';
        if (!allowed) continue;
        final out = File('${staging.path}/${f.name}');
        await out.parent.create(recursive: true);
        await out.writeAsBytes(f.content as List<int>, flush: true);
      }
      final binDir = Directory('${dir.path}/bin');
      await binDir.create(recursive: true);
      final target = File('${binDir.path}/${manifest.name}');
      final staged = File('${staging.path}/${manifest.entry}');
      if (await target.exists()) await target.delete();
      await staged.rename(target.path);
      // lib/ 支撑库并入运行时 lib（同名覆盖，依赖先装口径）。
      final stagedLib = Directory('${staging.path}/lib');
      if (await stagedLib.exists()) {
        final libDir = Directory('${dir.path}/lib');
        await libDir.create(recursive: true);
        await for (final e in stagedLib.list(recursive: true)) {
          if (e is File) {
            final rel = e.path.substring(stagedLib.path.length + 1);
            final out = File('${libDir.path}/$rel');
            await out.parent.create(recursive: true);
            await e.copy(out.path);
          }
        }
      }
      await File(
        '${dir.path}/${manifest.name}.json',
      ).writeAsString(jsonEncode({
        'name': manifest.name,
        'version': manifest.version,
        'license': manifest.license,
        'sha256': manifest.sha256,
        'dependencies': manifest.dependencies,
      }));
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
    return manifest;
  }

  /// 真机执行探针：nativeLibraryDir/linker64/数据目录可执行性，
  /// 卓易通里能不能跑以探针为准，不预先宣称。
  Future<Map<String, dynamic>> probe() async {
    final dir = await root();
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('probe', {
        'root': dir.path,
      });
      return raw ?? {};
    } on MissingPluginException {
      return {'available': false, 'detail': '原生工具执行器未集成'};
    }
  }

  /// 用已装的 curl 工具取页（Termux 工具并入爬虫取页链）：
  /// 页面落工具目录临时文件再读回，绕开原生输出限长截断
  /// 页头；curl 没装/取不到/超时回 null，调用方降级原链，
  /// 不把工具失败当页面没数据。
  Future<String?> fetchUrlWithCurl(
    String url, {
    required String userAgent,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final installed = await installedTools();
    if (!installed.contains('curl')) return null;
    final dir = await root();
    final tmpDir = Directory('${dir.path}/tmp');
    await tmpDir.create(recursive: true);
    final out = File(
      '${tmpDir.path}/fetch-${DateTime.now().microsecondsSinceEpoch}.html',
    );
    try {
      final result = await run('curl', [
        '-sL',
        '--compressed',
        '--max-time',
        '${timeout.inSeconds}',
        '-A',
        userAgent,
        '-o',
        out.path,
        url,
      ], timeout: timeout + const Duration(seconds: 5));
      if (!result.ok || !await out.exists()) return null;
      final body = await out.readAsString();
      return body.isEmpty ? null : body;
    } catch (_) {
      return null;
    } finally {
      try {
        if (await out.exists()) await out.delete();
      } catch (_) {}
    }
  }

  /// 一键跑导入的脚本文件（免输命令）：源码落工具目录
  /// scripts/ 后用对应工具直接跑——.js 走 node、.py 走
  /// python 工具包；工具没装明示去市场装，不假装能跑。
  /// TVBox 蜘蛛 py 不走这里（走随包 Chaquopy 桥）。
  Future<CrawlerToolResult> runScriptFile(
    String fileName,
    String source, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    final lower = fileName.toLowerCase();
    final tool = lower.endsWith('.js')
        ? 'node'
        : lower.endsWith('.py')
        ? 'python'
        : null;
    if (tool == null) {
      throw FormatException('只支持 .py / .js 脚本一键运行：$fileName');
    }
    final installed = await installedTools();
    if (!installed.contains(tool)) {
      throw StateError(
        '工具 $tool 还没装：去插件市场「爬虫工具」专区装上再一键运行',
      );
    }
    final dir = await root();
    final scripts = Directory('${dir.path}/scripts');
    await scripts.create(recursive: true);
    final safe = fileName.split('/').last.replaceAll(
      RegExp(r'[^A-Za-z0-9._-]'),
      '_',
    );
    final file = File('${scripts.path}/$safe');
    await file.writeAsString(source, flush: true);
    return run(tool, [file.path], timeout: timeout);
  }

  /// 跑白名单工具：参数数组直传不拼 shell，超时杀进程、
  /// 输出限长、环境隔离都在原生侧。
  Future<CrawlerToolResult> run(
    String tool,
    List<String> args, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!isCrawlerToolName(tool)) {
      throw FormatException('不在白名单的爬虫工具：$tool');
    }
    final dir = await root();
    final raw = await _channel.invokeMapMethod<String, dynamic>('run', {
      'root': dir.path,
      'tool': tool,
      'args': args,
      'timeoutMs': timeout.inMilliseconds.clamp(1000, 300000),
    });
    return CrawlerToolResult(
      ok: raw?['ok'] == true,
      exitCode: (raw?['exitCode'] as num?)?.toInt() ?? -1,
      output: '${raw?['output'] ?? ''}',
    );
  }
}
