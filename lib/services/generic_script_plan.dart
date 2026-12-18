/// 通用脚本一键计划（2026-12-18 用户令：导入 Termux py
/// 直接自动运行爬虫、零命令、要自动安装依赖）。
///
/// 识别 argparse 子命令，默认选爬取动作（update 最近更新
/// 带详情+播放）立即开爬，不停在校验/缺工具/打印帮助；
/// --db 指向统一保存目录、--delay 不低于 0.4（站点限速）。
/// reny_crawler.py 原件口径：cats/update/cat/search/info/
/// play/export，纯标准库零依赖，导入直接跑不下载任何依赖。
class GenericScriptPlan {
  const GenericScriptPlan({
    required this.subcommands,
    required this.hasDbOption,
    required this.dbFile,
    required this.hasDelayOption,
    required this.hasDetailOption,
    required this.hasPlayOption,
    this.hasTimeoutOption = false,
  });

  /// 子命令名 → help 文案。
  final Map<String, String> subcommands;
  final bool hasDbOption;
  final String dbFile;
  final bool hasDelayOption;
  final bool hasDetailOption;
  final bool hasPlayOption;
  final bool hasTimeoutOption;

  bool get isArgparseCli => subcommands.isNotEmpty;

  static const _labels = {
    'cats': '看分类',
    'update': '爬最近更新',
    'cat': '爬分类',
    'search': '搜索爬取',
    'info': '抓详情',
    'play': '抓播放直链',
    'export': '导出',
  };

  String labelOf(String cmd) {
    final known = _labels[cmd];
    if (known != null) return known;
    final help = subcommands[cmd] ?? '';
    return help.isNotEmpty ? help : cmd;
  }

  /// 默认爬取动作：有 update 先爬最近更新，没有退 cats，
  /// 再没有退第一个子命令；无子命令脚本无参数直跑。
  String get defaultCommand {
    if (subcommands.containsKey('update')) return 'update';
    if (subcommands.containsKey('cats')) return 'cats';
    return subcommands.isEmpty ? '' : subcommands.keys.first;
  }

  List<String> argsFor(
    String cmd,
    String saveDir, {
    int pages = 1,
    String keyword = '',
  }) {
    if (cmd.isEmpty) return const [];
    final args = <String>[cmd];
    switch (cmd) {
      case 'update':
        args.add('$pages');
      case 'cat':
      case 'search':
        args.addAll([keyword, '$pages']);
      case 'info':
      case 'play':
        args.add(keyword);
      case 'export':
        args.add('$saveDir/${dbFile.replaceAll(RegExp(r'\.db$'), '')}.jsonl');
    }
    if (cmd == 'update' || cmd == 'cat' || cmd == 'search') {
      if (hasDetailOption) args.add('--detail');
      if (hasPlayOption) args.add('--play');
    }
    if (hasDbOption) args.addAll(['--db', '$saveDir/$dbFile']);
    // 站点限速：delay 恒 0.5，不低于 0.4。
    if (hasDelayOption) args.addAll(['--delay', '0.5']);
    // 慢站默认 20 秒常超时（reny 实测首取 26 秒）：放宽 60。
    if (hasTimeoutOption) args.addAll(['--timeout', '60']);
    return args;
  }

  List<String> defaultArgs(String saveDir, {int pages = 1}) =>
      argsFor(defaultCommand, saveDir, pages: pages);
}

GenericScriptPlan genericScriptPlanOf(String source) {
  final subs = <String, String>{};
  for (final pattern in [
    RegExp(r'add_parser\(\s*"([\w-]+)"(?:\s*,\s*help\s*=\s*"([^"]*)")?'),
    RegExp(r"add_parser\(\s*'([\w-]+)'(?:\s*,\s*help\s*=\s*'([^']*)')?"),
  ]) {
    for (final m in pattern.allMatches(source)) {
      subs[m.group(1)!] = m.group(2) ?? '';
    }
  }
  final dbDefault =
      RegExp(r'"--db"[^)]*default\s*=\s*"([^"]+)"').firstMatch(source) ??
      RegExp(r"'--db'[^)]*default\s*=\s*'([^']+)'").firstMatch(source);
  bool hasOpt(String opt) =>
      source.contains('"$opt"') || source.contains("'$opt'");
  return GenericScriptPlan(
    subcommands: subs,
    hasDbOption: hasOpt('--db'),
    dbFile: (dbDefault?.group(1) ?? 'crawler.db').split('/').last,
    hasDelayOption: hasOpt('--delay'),
    hasDetailOption: hasOpt('--detail'),
    hasPlayOption: hasOpt('--play'),
    hasTimeoutOption: hasOpt('--timeout'),
  );
}

/// 运行报错里缺的模块名（自动装依赖续跑用）：py 的
/// ModuleNotFoundError/ImportError、node 的 Cannot find module。
String? missingModuleOf(String output) {
  final py = RegExp(
    r"(?:ModuleNotFoundError|ImportError): No module named '([\w\.]+)'",
  ).firstMatch(output);
  if (py != null) return py.group(1)!.split('.').first;
  final js = RegExp(r"Cannot find module '([^']+)'").firstMatch(output);
  if (js != null && !js.group(1)!.startsWith('.')) return js.group(1);
  return null;
}

/// JS 脚本 require 的外部模块（node 内置与相对路径不算）。
List<String> jsRequireModules(String source) {
  const builtin = {
    'fs',
    'path',
    'http',
    'https',
    'url',
    'os',
    'crypto',
    'util',
    'events',
    'stream',
    'child_process',
    'zlib',
    'querystring',
    'buffer',
    'net',
    'tls',
    'dns',
    'readline',
    'assert',
    'process',
  };
  final mods = <String>{};
  for (final m in RegExp(
    r"""require\(\s*['"]([^'"]+)['"]\s*\)""",
  ).allMatches(source)) {
    var name = m.group(1)!;
    if (name.startsWith('.') || name.startsWith('/')) continue;
    if (name.startsWith('node:')) continue;
    final parts = name.split('/');
    name = name.startsWith('@') && parts.length > 1
        ? '${parts[0]}/${parts[1]}'
        : parts.first;
    if (!builtin.contains(name)) mods.add(name);
  }
  return mods.toList()..sort();
}

/// 依赖来源明示（2026-12-18 用户问「依赖从哪里来」）：
/// 随包内置不下载 / 自家市场仓工具包验 SHA / PyPI 纯
/// Python 包 / npm registry 纯 JS 包，日志逐项写清。
const String kCrawlerDepSources =
    '依赖来源（官方优先）：随包内置 Python 与常用库（不下载）；'
    '缺工具先从 Termux 官方仓库拉 aarch64 包并验 SHA，'
    '拉不到才走自家插件市场镜像；'
    '缺纯 Python 包从 PyPI 官方自动下载；'
    '缺 JS 包从 npm 官方自动下载。';
