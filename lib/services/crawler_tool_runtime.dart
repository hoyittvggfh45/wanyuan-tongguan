import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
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
  'abc',
  'ast',
  'asyncio',
  'base64',
  'binascii',
  'collections',
  'concurrent',
  'contextlib',
  'copy',
  'csv',
  'dataclasses',
  'datetime',
  'decimal',
  'enum',
  'functools',
  'gzip',
  'hashlib',
  'hmac',
  'html',
  'http',
  'importlib',
  'io',
  'itertools',
  'json',
  'logging',
  'math',
  'os',
  'pathlib',
  'pickle',
  'queue',
  'random',
  're',
  'shutil',
  'socket',
  'sqlite3',
  'ssl',
  'string',
  'struct',
  'sys',
  'threading',
  'time',
  'traceback',
  'types',
  'typing',
  'unicodedata',
  'urllib',
  'uuid',
  'xml',
  'zipfile',
  'zlib',
  'inspect',
  'operator',
  'pprint',
  'secrets',
  'subprocess',
  'tempfile',
  'textwrap',
  'warnings',
  'weakref',
  'ctypes',
  'multiprocessing',
  'platform',
  'signal',
  'stat',
  'tarfile',
  'unittest',
  'glob',
  'email',
  'zipimport',
  'argparse',
  'codecs',
  'locale',
  'mimetypes',
  'numbers',
  'sched',
  'select',
  'smtplib',
  'stringprep',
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
    this.savedFiles = const [],
  });
  final bool ok;
  final int exitCode;
  final String output;

  /// 本次运行落到统一保存目录的文件（相对保存目录的路径）：
  /// 相对输出参数改绝对后直落的、以及旧原生把文件写进
  /// 工具内部目录后被扫回统一目录的，都记在这里明示。
  final List<String> savedFiles;
}

/// 保存文件统一（2026-12-18 用户令：爬虫工具怎么保存文件
/// 的都要统一）：原爬虫存用户选的保存路径（缺省 MYTV/db），
/// Termux 工具/脚本此前以工具内部目录为工作目录，相对路径
/// 写的文件全落在用户看不见的内部目录。统一口径：所有爬虫
/// 保存文件都落同一个保存目录——已知输出参数（curl -o/-O/
/// --output-dir、sqlite3 库文件、git clone 目标、openssl
/// -out/-keyout）的相对路径在这里改成保存目录下的绝对路径，
/// 热补丁即可生效；脚本/未知写法的相对落盘靠运行后扫回
/// （见 [CrawlerToolRuntime.run]），原生工作目录改保存目录
/// 随下一整包后扫回自动变空转。
List<String> unifyCrawlerSaveArgs(
  String tool,
  List<String> args,
  String saveDir,
) {
  if (saveDir.isEmpty) return args;
  String abs(String v) {
    if (v.isEmpty || v.startsWith('/') || v == ':memory:') return v;
    if (RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(v)) return v;
    final rel = v.startsWith('./') ? v.substring(2) : v;
    return '$saveDir/$rel';
  }

  final out = <String>[];
  var i = 0;
  while (i < args.length) {
    final a = args[i];
    final hasNext = i + 1 < args.length;
    if (tool == 'curl' &&
        hasNext &&
        (a == '-o' || a == '--output' || a == '--output-dir')) {
      out.addAll([a, abs(args[i + 1])]);
      i += 2;
      continue;
    }
    if (tool == 'curl' && (a == '-O' || a == '--remote-name')) {
      // -O 按 URL 文件名落当前目录：改成显式 -o 落统一目录。
      final url = args.firstWhere(
        (e) => e.startsWith('http://') || e.startsWith('https://'),
        orElse: () => '',
      );
      var name = url.split('?').first.split('/').last;
      if (name.isEmpty) name = 'download.bin';
      out.addAll(['-o', '$saveDir/$name']);
      i++;
      continue;
    }
    if (tool == 'openssl' && hasNext && (a == '-out' || a == '-keyout')) {
      out.addAll([a, abs(args[i + 1])]);
      i += 2;
      continue;
    }
    out.add(a);
    i++;
  }
  if (tool == 'sqlite3') {
    // 第一个非选项参数是库文件（相对路径改统一目录）；
    // :memory:/URI 不动，后面的 SQL 不动。
    for (var j = 0; j < out.length; j++) {
      if (out[j].startsWith('-')) continue;
      if (!out[j].startsWith('file:')) out[j] = abs(out[j]);
      break;
    }
  }
  if (tool == 'git' && out.isNotEmpty && out.first == 'clone') {
    final positional = <int>[
      for (var j = 1; j < out.length; j++)
        if (!out[j].startsWith('-') &&
            !(j > 1 &&
                (out[j - 1] == '--depth' ||
                    out[j - 1] == '-b' ||
                    out[j - 1] == '--branch')))
          j,
    ];
    if (positional.length >= 2) {
      out[positional[1]] = abs(out[positional[1]]);
    } else if (positional.length == 1) {
      var name = out[positional[0]].split('/').last;
      if (name.endsWith('.git')) name = name.substring(0, name.length - 4);
      if (name.isNotEmpty) out.add('$saveDir/$name');
    }
  }
  return out;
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
      await File('${dir.path}/${manifest.name}.json').writeAsString(
        jsonEncode({
          'name': manifest.name,
          'version': manifest.version,
          'license': manifest.license,
          'sha256': manifest.sha256,
          'dependencies': manifest.dependencies,
        }),
      );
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
  /// python 工具包。调用方先自动装齐工具（用户不会命令、
  /// 不该手动去市场装，2026-12-18 截图令）；这里仍缺工具
  /// 时抛人话错，不报 Bad state 让用户自己处理。
  /// TVBox 蜘蛛 py 不走这里（走随包 Chaquopy 桥）。
  Future<CrawlerToolResult> runScriptFile(
    String fileName,
    String source, {
    Duration timeout = const Duration(seconds: 300),
    String? workDir,
    List<String> args = const [],
    List<String> extraPyPaths = const [],
    void Function(String line)? onOutput,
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
      throw StateError('缺工具 $tool，自动安装没成功，脚本还没跑');
    }
    final dir = await root();
    final scripts = Directory('${dir.path}/scripts');
    await scripts.create(recursive: true);
    final safe = fileName
        .split('/')
        .last
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final file = File('${scripts.path}/$safe');
    var body = source;
    if (tool == 'python' && extraPyPaths.isNotEmpty) {
      final inject = [
        'import sys as _sys',
        for (final p in extraPyPaths) "_sys.path.insert(0, r'$p')",
      ].join('\n');
      final lines = body.split('\n');
      var at = 0;
      while (at < lines.length &&
          (lines[at].startsWith('#!') || lines[at].contains('coding'))) {
        at++;
      }
      lines.insert(at, inject);
      body = lines.join('\n');
    }
    await file.writeAsString(body, flush: true);
    return run(
      tool,
      [file.path, ...args],
      timeout: timeout,
      workDir: workDir,
      onOutput: onOutput,
    );
  }

  /// 跑白名单工具：参数数组直传不拼 shell，超时杀进程、
  /// 输出限长、环境隔离都在原生侧。[workDir] 是统一保存
  /// 目录（与原爬虫同一保存路径）：相对输出参数改绝对落
  /// 那里（[unifyCrawlerSaveArgs]），原生工作目录也传过去
  /// （新整包原生认、旧原生忽略）；旧原生仍以工具内部目录
  /// 为工作目录时，脚本相对落盘的文件运行后扫回统一目录，
  /// 不留在用户看不见的内部目录。不传 [workDir]（取页链
  /// 临时文件等内部用途）行为与统一前一致。
  /// 停止正在跑的工具进程（原生 cancel 随下一整包；旧原生
  /// 无此方法时静默，本轮跑完为止，不假装已停）。
  Future<void> cancelRunning() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }

  Future<CrawlerToolResult> run(
    String tool,
    List<String> args, {
    Duration timeout = const Duration(seconds: 30),
    String? workDir,
    void Function(String line)? onOutput,
  }) async {
    if (!isCrawlerToolName(tool)) {
      throw FormatException('不在白名单的爬虫工具：$tool');
    }
    final dir = await root();
    final saveDir = (workDir ?? '').trim();
    final effectiveArgs = saveDir.isEmpty
        ? args
        : unifyCrawlerSaveArgs(tool, args, saveDir);
    Map<String, ({int size, int mtime})> before = const {};
    if (saveDir.isNotEmpty) {
      await Directory(saveDir).create(recursive: true);
      before = await _outputSnapshot(dir);
    }
    File? outFile;
    var polled = 0;
    var polling = onOutput != null;
    if (onOutput != null) {
      final tmpDir = Directory('${dir.path}/tmp');
      await tmpDir.create(recursive: true);
      outFile = File(
        '${tmpDir.path}/run-${DateTime.now().microsecondsSinceEpoch}.log',
      );
      () async {
        while (polling) {
          await Future<void>.delayed(const Duration(seconds: 2));
          try {
            final file = outFile;
            if (file != null && await file.exists()) {
              final text = await file.readAsString();
              if (text.length > polled) {
                for (final line in text.substring(polled).split('\n')) {
                  if (line.trim().isNotEmpty) onOutput(line);
                }
                polled = text.length;
              }
            }
          } catch (_) {}
        }
      }();
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('run', {
      'root': dir.path,
      'tool': tool,
      'args': effectiveArgs,
      'timeoutMs': timeout.inMilliseconds.clamp(1000, 300000),
      if (saveDir.isNotEmpty) 'workDir': saveDir,
      if (outFile != null) 'outputFile': outFile.path,
    });
    polling = false;
    var saved = const <String>[];
    if (saveDir.isNotEmpty) {
      saved = await _sweepOutputs(dir, saveDir, before);
    }
    return CrawlerToolResult(
      ok: raw?['ok'] == true,
      exitCode: (raw?['exitCode'] as num?)?.toInt() ?? -1,
      output: '${raw?['output'] ?? ''}',
      savedFiles: saved,
    );
  }

  /// 官方优先装工具（2026-12-18 用户问「不能从官方拉取
  /// 吗」）：curl/sqlite3/git/openssl/ca-certificates/node/
  /// python 先从 Termux 官方仓库 packages.termux.dev 拉
  /// aarch64 deb（索引 SHA256 逐包校验、依赖闭包一并拉），
  /// 解出 bin 入口与 lib/ 支撑库落运行时；官方拉不到/解
  /// 不了才由调用方走自家市场镜像兜底。日志明示来源与版本。
  static const _termuxPackages = {
    'curl': 'curl',
    'sqlite3': 'sqlite',
    'git': 'git',
    'openssl': 'openssl',
    'ca-certificates': 'ca-certificates',
    'node': 'nodejs-lts',
    'python': 'python',
  };
  static const _termuxEntry = {
    'curl': 'curl',
    'sqlite3': 'sqlite3',
    'git': 'git',
    'openssl': 'openssl',
    'node': 'node',
    'python': 'python3.14',
  };

  Future<bool> installToolFromTermuxOfficial(
    String tool, {
    void Function(String line)? onLog,
  }) async {
    final pkgName = _termuxPackages[tool];
    if (pkgName == null) return false;
    const base = 'https://packages.termux.dev/apt/termux-main';
    try {
      onLog?.call('缺工具 $tool，正在从 Termux 官方仓库拉取…');
      final indexRes = await http
          .get(Uri.parse('$base/dists/stable/main/binary-aarch64/Packages.gz'))
          .timeout(const Duration(seconds: 60));
      if (indexRes.statusCode != 200) {
        onLog?.call('Termux 官方索引拉不到（HTTP ${indexRes.statusCode}），改走市场镜像');
        return false;
      }
      final indexText = utf8.decode(
        GZipDecoder().decodeBytes(indexRes.bodyBytes),
        allowMalformed: true,
      );
      final stanzas = <String, Map<String, String>>{};
      for (final block in indexText.split('\n\n')) {
        final fields = <String, String>{};
        for (final line in block.split('\n')) {
          final i = line.indexOf(': ');
          if (i > 0) fields[line.substring(0, i)] = line.substring(i + 2);
        }
        final name = fields['Package'];
        if (name != null) stanzas.putIfAbsent(name, () => fields);
      }
      // 依赖闭包（只认索引里有的包，版本约束剥掉）。
      final wanted = <String>[];
      final seen = <String>{};
      void visit(String name) {
        if (!seen.add(name)) return;
        final stanza = stanzas[name];
        if (stanza == null) return;
        for (final dep in (stanza['Depends'] ?? '').split(',')) {
          final depName = dep
              .trim()
              .split('|')
              .first
              .trim()
              .split(' ')
              .first
              .trim();
          if (depName.isNotEmpty) visit(depName);
        }
        wanted.add(name);
      }

      visit(pkgName);
      if (!stanzas.containsKey(pkgName) || wanted.isEmpty) {
        onLog?.call('Termux 官方索引里没有 $pkgName，改走市场镜像');
        return false;
      }
      final dir = await root();
      final binDir = Directory('${dir.path}/bin');
      final libDir = Directory('${dir.path}/lib');
      await binDir.create(recursive: true);
      await libDir.create(recursive: true);
      var entryWritten = tool == 'ca-certificates';
      for (final name in wanted) {
        final stanza = stanzas[name]!;
        final filename = stanza['Filename'] ?? '';
        final expectSha = (stanza['SHA256'] ?? '').toLowerCase();
        if (filename.isEmpty) continue;
        final res = await http
            .get(Uri.parse('$base/$filename'))
            .timeout(const Duration(seconds: 180));
        if (res.statusCode != 200 || res.bodyBytes.isEmpty) {
          onLog?.call('官方包 $name 下载失败（HTTP ${res.statusCode}），改走市场镜像');
          return false;
        }
        if (expectSha.isNotEmpty &&
            sha256.convert(res.bodyBytes).toString() != expectSha) {
          onLog?.call('官方包 $name 校验没通过，改走市场镜像');
          return false;
        }
        final files = _extractDebData(res.bodyBytes);
        if (files == null) {
          onLog?.call('官方包 $name 解不开，改走市场镜像');
          return false;
        }
        // 先建全量表解符号链接（installBytes 同口径不还原软链）。
        for (final entry in files.entries) {
          final rel = entry.key;
          String? dest;
          final entryName = _termuxEntry[tool];
          if (name == pkgName &&
              entryName != null &&
              rel.endsWith('/usr/bin/$entryName')) {
            dest = '${binDir.path}/$tool';
            entryWritten = true;
          } else if (tool == 'ca-certificates' &&
              (rel.endsWith('/etc/tls/cert.pem') ||
                  rel.endsWith('/share/ca-certificates/cacert.pem'))) {
            dest = '${libDir.path}/cacert.pem';
          } else {
            final libAt = rel.indexOf('/usr/lib/');
            if (libAt >= 0) {
              final libRel = rel.substring(libAt + 9);
              // 裁无用大件：python test/idle/tkinter、node 文档。
              if (libRel.contains('/test/') ||
                  libRel.contains('idlelib') ||
                  libRel.contains('tkinter') ||
                  libRel.endsWith('.a')) {
                continue;
              }
              dest = '${libDir.path}/$libRel';
            } else if (rel.contains('/usr/share/git-core/')) {
              dest =
                  '${libDir.path}/git-core/${rel.split('/usr/share/git-core/').last}';
            }
          }
          if (dest == null) continue;
          final out = File(dest);
          await out.parent.create(recursive: true);
          await out.writeAsBytes(entry.value, flush: true);
        }
        onLog?.call('官方包 $name ${stanza['Version'] ?? ''} 已拉取校验通过');
      }
      if (!entryWritten) {
        onLog?.call('官方包里没找到 $tool 入口，改走市场镜像');
        return false;
      }
      if (tool == 'ca-certificates') {
        // 证书包无可执行入口：落标记文件供已装判定。
        await File('${binDir.path}/ca-certificates').writeAsString('cert');
      }
      await File('${dir.path}/$tool.json').writeAsString(
        jsonEncode({
          'name': tool,
          'version': stanzas[pkgName]?['Version'] ?? '',
          'source': 'termux-official',
        }),
      );
      onLog?.call('工具 $tool 已从 Termux 官方装好');
      return true;
    } catch (e) {
      onLog?.call(
        'Termux 官方拉取 $tool 失败（${e.toString().split('\n').first}），改走市场镜像',
      );
      return false;
    }
  }

  /// 解 deb 的 data.tar.*（ar 容器 + xz/gz），回路径→字节
  /// （符号链接解引用到目标内容）。zstd 等不支持回 null。
  Map<String, List<int>>? _extractDebData(List<int> deb) {
    try {
      if (deb.length < 8 || utf8.decode(deb.sublist(0, 8)) != '!<arch>\n') {
        return null;
      }
      var offset = 8;
      List<int>? dataTar;
      String? dataName;
      while (offset + 60 <= deb.length) {
        final header = utf8.decode(deb.sublist(offset, offset + 60));
        final name = header.substring(0, 16).trim();
        final size = int.tryParse(header.substring(48, 58).trim()) ?? 0;
        final body = deb.sublist(offset + 60, offset + 60 + size);
        if (name.startsWith('data.tar')) {
          dataTar = body;
          dataName = name;
          break;
        }
        offset += 60 + size + (size.isOdd ? 1 : 0);
      }
      if (dataTar == null || dataName == null) return null;
      final List<int> tarBytes;
      if (dataName.endsWith('.xz')) {
        tarBytes = XZDecoder().decodeBytes(dataTar);
      } else if (dataName.endsWith('.gz')) {
        tarBytes = GZipDecoder().decodeBytes(dataTar);
      } else if (dataName == 'data.tar') {
        tarBytes = dataTar;
      } else {
        return null;
      }
      final archive = TarDecoder().decodeBytes(tarBytes);
      final raw = <String, ArchiveFile>{};
      for (final f in archive.files) {
        raw[f.name] = f;
      }
      final out = <String, List<int>>{};
      for (final f in archive.files) {
        if (f.isFile) {
          out[f.name] = f.content as List<int>;
        } else if (f.isSymbolicLink) {
          // 软链解引用：同目录目标优先，再按尾名找。
          final target = f.symbolicLink ?? '';
          final dirPart = f.name.contains('/')
              ? f.name.substring(0, f.name.lastIndexOf('/') + 1)
              : '';
          final hit = raw['$dirPart$target'] ?? raw[target];
          if (hit != null && hit.isFile) {
            out[f.name] = hit.content as List<int>;
          }
        }
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 自动装纯 Python 依赖（来源 PyPI，2026-12-18 用户令
  /// 要自动安装依赖）：下 py3-none-any wheel 解到工具根
  /// pydeps/，运行注入 sys.path。装不了（无纯 wheel/网络
  /// 失败）明示原因回空，不让用户自己装。
  Future<String?> ensurePyPackages(
    List<String> packages, {
    void Function(String line)? onLog,
  }) async {
    if (packages.isEmpty) return null;
    final dir = await root();
    final depsDir = Directory('${dir.path}/pydeps');
    await depsDir.create(recursive: true);
    var okAny = false;
    for (final pkg in packages) {
      if (await Directory('${depsDir.path}/$pkg').exists() ||
          await Directory(
            '${depsDir.path}/${pkg.replaceAll('-', '_')}',
          ).exists()) {
        okAny = true;
        continue;
      }
      onLog?.call('缺 Python 依赖 $pkg，正在从 PyPI 自动下载安装…');
      try {
        final meta = await http
            .get(Uri.parse('https://pypi.org/pypi/$pkg/json'))
            .timeout(const Duration(seconds: 30));
        if (meta.statusCode != 200) {
          onLog?.call('依赖 $pkg 在 PyPI 没找到（HTTP ${meta.statusCode}），装不了');
          continue;
        }
        final decoded = jsonDecode(meta.body) as Map<String, dynamic>;
        final urls = (decoded['urls'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e));
        final wheel = urls.where(
          (e) => '${e['filename']}'.endsWith('-py3-none-any.whl'),
        );
        if (wheel.isEmpty) {
          onLog?.call(
            '依赖 $pkg 没有纯 Python 包（带原生扩展），'
            '走随包集成或爬虫工具包，自动装不了',
          );
          continue;
        }
        final res = await http
            .get(Uri.parse('${wheel.first['url']}'))
            .timeout(const Duration(seconds: 120));
        if (res.statusCode != 200 || res.bodyBytes.isEmpty) {
          onLog?.call('依赖 $pkg 下载失败（HTTP ${res.statusCode}）');
          continue;
        }
        final archive = ZipDecoder().decodeBytes(res.bodyBytes);
        for (final f in archive.files) {
          if (!f.isFile) continue;
          if (f.name.startsWith('/') || f.name.split('/').contains('..')) {
            continue;
          }
          final out = File('${depsDir.path}/${f.name}');
          await out.parent.create(recursive: true);
          await out.writeAsBytes(f.content as List<int>, flush: true);
        }
        okAny = true;
        onLog?.call('依赖 $pkg 已从 PyPI 装好');
      } catch (e) {
        onLog?.call('依赖 $pkg 自动安装失败：${e.toString().split('\n').first}');
      }
    }
    return okAny ? depsDir.path : null;
  }

  /// 自动装纯 JS 依赖（来源 npm registry）：tarball 解到
  /// 保存目录 node_modules/，node 按脚本位置向上找得到。
  Future<bool> ensureNodeModules(
    List<String> modules,
    String saveDir, {
    void Function(String line)? onLog,
  }) async {
    var okAny = modules.isEmpty;
    for (final mod in modules) {
      final target = Directory('$saveDir/node_modules/$mod');
      if (await target.exists()) {
        okAny = true;
        continue;
      }
      onLog?.call('缺 JS 依赖 $mod，正在从 npm 自动下载安装…');
      try {
        final encoded = Uri.encodeComponent(mod);
        final meta = await http
            .get(Uri.parse('https://registry.npmjs.org/$encoded/latest'))
            .timeout(const Duration(seconds: 30));
        if (meta.statusCode != 200) {
          onLog?.call('依赖 $mod 在 npm 没找到（HTTP ${meta.statusCode}），装不了');
          continue;
        }
        final decoded = jsonDecode(meta.body) as Map<String, dynamic>;
        final tarball = (decoded['dist'] as Map?)?['tarball']?.toString() ?? '';
        if (tarball.isEmpty) {
          onLog?.call('依赖 $mod 没有可下载的包，装不了');
          continue;
        }
        final res = await http
            .get(Uri.parse(tarball))
            .timeout(const Duration(seconds: 120));
        if (res.statusCode != 200 || res.bodyBytes.isEmpty) {
          onLog?.call('依赖 $mod 下载失败（HTTP ${res.statusCode}）');
          continue;
        }
        final archive = TarDecoder().decodeBytes(
          GZipDecoder().decodeBytes(res.bodyBytes),
        );
        await target.create(recursive: true);
        for (final f in archive.files) {
          if (!f.isFile) continue;
          var name = f.name;
          if (name.startsWith('package/')) name = name.substring(8);
          if (name.isEmpty ||
              name.startsWith('/') ||
              name.split('/').contains('..')) {
            continue;
          }
          final out = File('${target.path}/$name');
          await out.parent.create(recursive: true);
          await out.writeAsBytes(f.content as List<int>, flush: true);
        }
        okAny = true;
        onLog?.call('依赖 $mod 已从 npm 装好');
      } catch (e) {
        onLog?.call('依赖 $mod 自动安装失败：${e.toString().split('\n').first}');
      }
    }
    return okAny;
  }

  /// 工具内部目录顶层产出快照（bin/lib/tmp/scripts 与工具
  /// 清单 json 是运行时本体，不算产出）。
  Future<Map<String, ({int size, int mtime})>> _outputSnapshot(
    Directory dir,
  ) async {
    final snap = <String, ({int size, int mtime})>{};
    if (!await dir.exists()) return snap;
    await for (final e in dir.list()) {
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (const {'bin', 'lib', 'tmp', 'scripts'}.contains(name) ||
          name.startsWith('.staging-') ||
          (e is File &&
              name.endsWith('.json') &&
              isCrawlerToolName(name.substring(0, name.length - 5)))) {
        continue;
      }
      try {
        final st = await e.stat();
        snap[name] = (
          size: e is File ? st.size : -1,
          mtime: st.modified.millisecondsSinceEpoch,
        );
      } catch (_) {}
    }
    return snap;
  }

  /// 把本次运行在工具内部目录新写/改写的文件扫回统一保存
  /// 目录（同名覆盖统一目录旧文件），回相对保存目录的路径
  /// 清单。跨文件系统改名失败时拷贝后删源。
  Future<List<String>> _sweepOutputs(
    Directory dir,
    String saveDir,
    Map<String, ({int size, int mtime})> before,
  ) async {
    final after = await _outputSnapshot(dir);
    final moved = <String>[];
    for (final entry in after.entries) {
      final prev = before[entry.key];
      final changed =
          prev == null ||
          prev.size != entry.value.size ||
          prev.mtime != entry.value.mtime;
      if (!changed) continue;
      final srcPath = '${dir.path}/${entry.key}';
      final dstPath = '$saveDir/${entry.key}';
      if (srcPath == dstPath) continue;
      try {
        final srcDir = Directory(srcPath);
        if (await srcDir.exists()) {
          // 目录产出（如 git clone）：整目录搬；统一目录已有
          // 同名目录时逐文件并入覆盖，不整删用户旧目录。
          final dstDir = Directory(dstPath);
          if (!await dstDir.exists()) {
            await _movePath(srcDir, dstDir);
          } else {
            await for (final e in srcDir.list(recursive: true)) {
              if (e is! File) continue;
              final rel = e.path.substring(srcDir.path.length + 1);
              final out = File('$dstPath/$rel');
              await out.parent.create(recursive: true);
              await e.copy(out.path);
            }
            await srcDir.delete(recursive: true);
          }
        } else {
          final dst = File(dstPath);
          await dst.parent.create(recursive: true);
          if (await dst.exists()) await dst.delete();
          await _movePath(File(srcPath), dst);
        }
        moved.add(entry.key);
      } catch (_) {
        // 扫回失败不把工具运行判死；文件仍在内部目录，
        // 下次运行快照比对还会再扫。
      }
    }
    moved.sort();
    return moved;
  }

  Future<void> _movePath(FileSystemEntity src, FileSystemEntity dst) async {
    try {
      await src.rename(dst.path);
    } on FileSystemException {
      if (src is File) {
        await src.copy(dst.path);
        await src.delete();
      } else if (src is Directory) {
        await Directory(dst.path).create(recursive: true);
        await for (final e in src.list(recursive: true)) {
          final rel = e.path.substring(src.path.length + 1);
          if (e is Directory) {
            await Directory('${dst.path}/$rel').create(recursive: true);
          } else if (e is File) {
            final out = File('${dst.path}/$rel');
            await out.parent.create(recursive: true);
            await e.copy(out.path);
          }
        }
        await src.delete(recursive: true);
      }
    }
  }
}
