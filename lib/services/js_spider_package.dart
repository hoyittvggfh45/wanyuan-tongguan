import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

/// CatVod / 猫影视 js 接口的形态。
///
/// 同名 `.js` 文件长得像，运行契约却完全不同，导入时必须先分清，否则
/// 装进去只会在点站时抛一句英文 ReferenceError：
///
/// - [classic]：TVBox 经典 js 蜘蛛，脚本里直接给 `homeContent` /
///   `categoryContent` / `detailContent` / `playerContent`，
///   由 `buildJsDriverScript` 找函数直接调。
/// - [catvodServer]：`meta:{key,name,type}` + `api:async app => { app.post('/homeVod', …) }`
///   的**路由型**接口（2026-12-08 用户发的「彩豆猫源」就是这种：一个文件里
///   打包了 ncat、guipian_pan 等多个站，各自注册路由）。
/// - [xptv]：XPTV App 单站蜘蛛（fangkuia/XPTV js/*.js 格式），
///   `getConfig/getCards/getTracks/getPlayinfo/search` 五函数 +
///   `createCheerio()`，由 js_xptv_runtime 的运行时垫 cheerio/CryptoJS。
/// - [dr3]：dr3 / drpy3 单站源，`export default {meta, init, home,
///   category, detail, play, search, proxy}` + 方法首参 `ctx`
///   注入（ctx.req / ctx.getProxyUrl），由 js_dr3_runtime 适配。
/// - [websiteBundle]：`globalThis.websiteBundle` 里包着整段网页应用源码，
///   是整站前端而不是接口，只能当网页开，不能当蜘蛛调。
/// - [unknown]：都认不出，按 classic 试着调，失败如实报。
enum JsSpiderForm {
  classic,
  catvodServer,
  xptv,
  dr3,
  websiteBundle,
  shunAudio,

  /// dr2/ds 规则对象（var rule={...}，lang dr2/ds）：
  /// 由 js_dr_rule_runtime 规则引擎适配（class_name/推荐/
  /// 一级/二级/搜索/lazy 桥接 TVBox 全链）。
  drRule,

  /// cat 形态（lang cat / __jsEvalReturn）：壳无此消费端。
  catRule,
  unknown,
}

/// 路由型接口里的一个站（对应一段 `meta:{key,name,type}`）。
class JsSpiderSite {
  const JsSpiderSite({required this.key, required this.name, this.type = 3});

  final String key;
  final String name;
  final int type;

  Map<String, dynamic> toJson() => {'key': key, 'name': name, 'type': type};

  static JsSpiderSite? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final key = '${raw['key'] ?? ''}'.trim();
    if (key.isEmpty) return null;
    final name = '${raw['name'] ?? ''}'.trim();
    final type = raw['type'] is num
        ? (raw['type'] as num).toInt()
        : int.tryParse('${raw['type'] ?? ''}') ?? 3;
    return JsSpiderSite(key: key, name: name.isEmpty ? key : name, type: type);
  }

  static List<JsSpiderSite> listFromJson(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (fromJson(row) case final site?) site,
    ];
  }
}

/// 一份 js 接口源码的静态分析结果（不执行）。
class JsSpiderPackage {
  const JsSpiderPackage({
    required this.form,
    required this.sites,
    this.title = '',
    this.needsNodeCrypto = false,
    this.needsCheerio = false,
    this.needsBuffer = false,
    this.needsDom = false,
  });

  final JsSpiderForm form;
  final List<JsSpiderSite> sites;

  /// dr3 源自报站名（`@header title` / `meta.title`），其余形态为空。
  /// 导入时优先用它当站名，不拿上传文件名糊弄（文件名常是乱码串，
  /// 且短剧分区判定靠站名含「短剧」）。
  final String title;

  /// 「跑起来会缺什么」的静态判定。壳里的 QuickJS 桥没有 Node 运行时，
  /// 也没有 cheerio：命中就说明这个包在当前引擎上跑不全，导入时先讲
  /// 清楚，别等用户点了站再报错。
  final bool needsNodeCrypto;
  final bool needsCheerio;
  final bool needsBuffer;
  final bool needsDom;

  bool get hasBlockingDependency => needsNodeCrypto || needsCheerio;

  String get formLabel => switch (form) {
    JsSpiderForm.classic => '经典 JS 蜘蛛',
    JsSpiderForm.catvodServer => '路由型 js 接口',
    JsSpiderForm.xptv => 'XPTV 单站蜘蛛',
    JsSpiderForm.dr3 => 'dr3 JS 源',
    JsSpiderForm.websiteBundle => '网页应用包',
    JsSpiderForm.shunAudio => '听书插件包',
    JsSpiderForm.drRule => 'dr2/ds 规则源',
    JsSpiderForm.catRule => 'cat 形态源',
    JsSpiderForm.unknown => 'JS 源码',
  };

  /// 跑不全时的一句话结论（写进条目 detail，给用户看）。
  String get runtimeNote {
    // 路由型接口有 Node 核心垫片、XPTV 蜘蛛有 cheerio/CryptoJS 垫片、
    // dr3 源有 ctx 适配层，这三形态不再报依赖缺口；
    // 经典/未知形态命中才提示跑不全。
    if (form == JsSpiderForm.catvodServer ||
        form == JsSpiderForm.xptv ||
        form == JsSpiderForm.shunAudio ||
        form == JsSpiderForm.dr3 ||
        form == JsSpiderForm.drRule) {
      return '';
    }
    if (form == JsSpiderForm.catRule) {
      return 'cat 形态本壳没有消费端，登记了也打不开';
    }
    if (needsNodeCrypto && needsCheerio) {
      return '依赖 Node 运行时（node:crypto / cheerio），当前引擎跑不全';
    }
    if (needsNodeCrypto) {
      return '依赖 Node 的 crypto 模块，当前引擎跑不全';
    }
    if (needsCheerio) {
      return '依赖 cheerio 解析网页，当前引擎跑不全';
    }
    return '';
  }
}

final _serverRoutePattern = RegExp(
  '''(?:\\bapp|\\bt|\\bserver|\\bthis)\\s*\\.\\s*(?:post|get)\\s*\\(\\s*['"]/''',
);

final _classicFnPattern = RegExp(
  r'\b(?:homeContent|categoryContent|detailContent|playerContent|searchContent)\b',
);

final _metaPattern = RegExp(
  '''meta\\s*:\\s*\\{[^{}]*?key\\s*:\\s*['"]([^'"]+)['"][^{}]*?\\}''',
  dotAll: true,
);

final _metaNamePattern = RegExp('''name\\s*:\\s*['"]([^'"]*)['"]''');
final _metaTypePattern = RegExp(r'type\s*:\s*(\d+)');

/// 静态分析一份 js 源码：认形态、抽站点、判运行依赖。
JsSpiderPackage analyzeJsSpider(String source) {
  final code = source;
  final hasMeta =
      _metaPattern.hasMatch(code) || extractJsSpiderSites(code).isNotEmpty;
  final hasRoutes = _serverRoutePattern.hasMatch(code);
  final hasClassic = _classicFnPattern.hasMatch(code);
  final hasWebBundle = code.contains('websiteBundle');

  final langMatch = RegExp(
    r'''lang\s*:\s*['"](dr2|ds|cat)['"]''',
  ).firstMatch(code);
  final form = switch (true) {
    _ when langMatch != null && langMatch.group(1) == 'cat' =>
      JsSpiderForm.catRule,
    _ when langMatch != null => JsSpiderForm.drRule,
    _ when code.contains('__jsEvalReturn') => JsSpiderForm.catRule,
    _ when RegExp(r'\bvar\s+rule\s*=\s*\{').hasMatch(code) && !hasClassic =>
      JsSpiderForm.drRule,
    _
        when code.contains('registerSource') &&
            (code.contains('categoryMenus') || code.contains('bookDetail')) =>
      JsSpiderForm.shunAudio,
    _ when looksLikeDr3SpiderSource(code) => JsSpiderForm.dr3,
    _ when hasMeta && (hasRoutes || code.contains('api:')) =>
      JsSpiderForm.catvodServer,
    _ when looksLikeXptvSpiderSource(code) => JsSpiderForm.xptv,
    _ when hasClassic => JsSpiderForm.classic,
    _ when hasWebBundle => JsSpiderForm.websiteBundle,
    _ => JsSpiderForm.unknown,
  };

  return JsSpiderPackage(
    form: form,
    sites: extractJsSpiderSites(code),
    title: form == JsSpiderForm.dr3 || form == JsSpiderForm.drRule
        ? extractDr3SpiderTitle(code)
        : '',
    needsNodeCrypto:
        code.contains("require('node:crypto')") ||
        code.contains('require("node:crypto")') ||
        code.contains("require('crypto')") ||
        code.contains('require("crypto")'),
    needsCheerio:
        code.contains("require('cheerio')") ||
        code.contains('require("cheerio")') ||
        code.contains('cheerio.load'),
    needsBuffer: code.contains('Buffer.from') || code.contains('Buffer.alloc'),
    needsDom:
        code.contains('document.') ||
        code.contains('window.') ||
        code.contains('localStorage.'),
  );
}

/// 从源码里抽全部 `meta:{key,name,type}`（去重、保序）。
List<JsSpiderSite> extractJsSpiderSites(String code) {
  final seen = <String>{};
  final out = <JsSpiderSite>[];
  for (final match in _metaPattern.allMatches(code)) {
    final key = (match.group(1) ?? '').trim();
    if (key.isEmpty || !seen.add(key)) continue;
    final block = match.group(0) ?? '';
    final rawName = _metaNamePattern.firstMatch(block)?.group(1)?.trim() ?? '';
    final name = decodeJsStringLiteral(rawName);
    final type =
        int.tryParse(_metaTypePattern.firstMatch(block)?.group(1) ?? '') ?? 3;
    out.add(
      JsSpiderSite(key: key, name: name.isEmpty ? key : name, type: type),
    );
  }
  return out;
}

/// 把源码里的 JS 字符串字面量还原成真实文本。
///
/// 猫源的 meta.name 常写成 `'\\u300C\\u76D8\\u300D\\u591A\\u591A'`（避免
/// 打包器把中文转义丢掉），直接拿来当站名，界面上就是一片 `\\u300C`。
/// 这里只处理真正的字面量转义：`\\uXXXX`、`\\u{XXXXX}`、`\\xXX`、
/// `\\n`/`\\t`/`\\r`、引号与反斜杠。
const backslash = '\\';

String decodeJsStringLiteral(String raw) {
  if (raw.isEmpty || !raw.contains(backslash)) return raw;
  final out = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final char = raw[i];
    if (char != backslash || i == raw.length - 1) {
      out.write(char);
      continue;
    }
    final next = raw[i + 1];
    if (next == 'u' && i + 5 < raw.length) {
      final hex = raw.substring(i + 2, i + 6);
      final code = int.tryParse(hex, radix: 16);
      if (code != null) {
        out.writeCharCode(code);
        i += 5;
        continue;
      }
    }
    if (next == 'x' && i + 3 < raw.length) {
      final code = int.tryParse(raw.substring(i + 2, i + 4), radix: 16);
      if (code != null) {
        out.writeCharCode(code);
        i += 3;
        continue;
      }
    }
    const simple = {'n': '\n', 't': '\t', 'r': '\r', 'b': '\b', 'f': '\f'};
    if (simple.containsKey(next)) {
      out.write(simple[next]);
      i += 1;
      continue;
    }
    if (next == backslash || next == "'" || next == '"' || next == '/') {
      out.write(next);
      i += 1;
      continue;
    }
    out.write(next);
    i += 1;
  }
  return out.toString();
}

enum JsInterfaceTargetKind {
  /// js 蜘蛛 / 路由型接口源码。
  spider,

  /// TVBox 多仓或单仓 config.json，交给 parseTvboxConfig。
  tvboxConfig,

  /// 压缩包（zip），里面装 index.js 那一套。
  archive,
}

/// 用户可能粘贴的几种地址形态，统一折算成「去哪拿 js、去哪拿 md5」。
class JsInterfaceTarget {
  const JsInterfaceTarget({
    required this.jsUrl,
    this.md5Url = '',
    this.kind = JsInterfaceTargetKind.spider,
  });

  /// js 文件地址（`index.js`）。
  final String jsUrl;

  /// 校验文件地址（`index.js.md5`），没有就空串。
  final String md5Url;

  final JsInterfaceTargetKind kind;
}

/// 解析用户输入的接口地址。
///
/// 认这几种（「彩豆猫源」发的是第一种）：
/// - `…/index.js.md5` → js 取 `…/index.js`，md5 取该文件内容
/// - `…/index.js`      → 直接当 js，同目录试 `index.js.md5`
/// - `…/` 或裸域名      → 按目录补 `index.js` + `index.js.md5`
/// - `…/config.json`   → 交给 TVBox 配置解析
/// - `…/xxx.zip`       → 压缩包
///
/// 认不出的（`.txt` / 无扩展名目录）按目录处理：多试一次比直接拒绝好。
JsInterfaceTarget resolveJsInterfaceTarget(String raw) {
  final text = raw.trim();
  if (text.isEmpty) {
    throw const FormatException('接口地址不能为空');
  }
  final uri = Uri.tryParse(text);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    throw const FormatException('接口地址要带 http:// 或 https://');
  }
  final path = uri.path.toLowerCase();
  if (path.endsWith('.json')) {
    return JsInterfaceTarget(
      jsUrl: text,
      kind: JsInterfaceTargetKind.tvboxConfig,
    );
  }
  if (path.endsWith('.zip')) {
    return JsInterfaceTarget(jsUrl: text, kind: JsInterfaceTargetKind.archive);
  }
  if (path.endsWith('.js.md5')) {
    return JsInterfaceTarget(
      jsUrl: text.substring(0, text.length - 4),
      md5Url: text,
    );
  }
  if (path.endsWith('.md5')) {
    final stripped = text.substring(0, text.length - 4);
    final js = stripped.toLowerCase().endsWith('.js')
        ? stripped
        : '$stripped.js';
    return JsInterfaceTarget(jsUrl: js, md5Url: text);
  }
  if (path.endsWith('.js')) {
    return JsInterfaceTarget(jsUrl: text, md5Url: '$text.md5');
  }
  final base = text.endsWith('/') ? text : '$text/';
  return JsInterfaceTarget(
    jsUrl: '${base}index.js',
    md5Url: '${base}index.js.md5',
  );
}

/// 32 位小写 md5（接口文件的 .md5 里常见大写，比对前统一小写）。
String md5Hex(List<int> bytes) => md5.convert(bytes).toString();

/// md5 文件内容里可能带文件名（`d41d8…  index.js`），也可能只有裸值。
/// 取第一段 32 位十六进制，认不出返回 null。
String? parseMd5File(String raw) {
  final match = RegExp(r'[0-9a-fA-F]{32}').firstMatch(raw);
  return match?.group(0)?.toLowerCase();
}

/// 校验结果：除了 ok 还留期望值/实际值，失败文案要能看出谁对不上。
class JsMd5Check {
  const JsMd5Check({required this.ok, this.expected = '', this.actual = ''});

  final bool ok;
  final String expected;
  final String actual;

  String get failureText => 'md5 校验不通过（期望 $expected，实际 $actual）';
}

/// [expected] 为空视为不校验（很多接口根本不带 md5 文件）。
JsMd5Check verifyJsMd5(List<int> bytes, String? expected) {
  final want = (expected ?? '').trim().toLowerCase();
  if (want.isEmpty) return const JsMd5Check(ok: true);
  final actual = md5Hex(bytes);
  return JsMd5Check(ok: actual == want, expected: want, actual: actual);
}

/// 从压缩包里取出来的 js 接口那一套文件。
class JsInterfaceArchive {
  const JsInterfaceArchive({
    required this.js,
    this.jsName = 'index.js',
    this.md5 = '',
    this.configJs = '',
    this.configName = '',
  });

  final String js;
  final String jsName;

  /// `.md5` 文件原文（可能空）。
  final String md5;

  /// `index.config.js` 原文（可能空）。
  final String configJs;
  final String configName;

  String? get md5HexValue => parseMd5File(md5);
}

/// 解 zip：优先取 `index.js`（根目录 > 子目录 > 体积大者），同包里的
/// `*.js.md5` 与 `index.config.js` 一并取出来。
JsInterfaceArchive extractJsInterfaceFromArchive(Uint8List bytes) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (error) {
    throw FormatException('压缩包打不开：$error');
  }
  String? js;
  var jsName = 'index.js';
  var md5Text = '';
  var configJs = '';
  var configName = '';
  var bestScore = -1;
  for (final file in archive) {
    if (!file.isFile) continue;
    final name = file.name;
    final lower = name.toLowerCase();
    // archive 4 的 `content` 静态类型已经是 `Uint8List`（可空性也在库里
    // 处理掉了），多一层 `is! List<int>` 只会被判成死代码。
    final content = file.content;
    if (lower.endsWith('index.config.js')) {
      configJs = utf8.decode(content, allowMalformed: true);
      configName = name;
      continue;
    }
    if (lower.endsWith('.md5')) {
      final text = utf8.decode(content, allowMalformed: true);
      if (md5Text.isEmpty && parseMd5File(text) != null) md5Text = text;
      continue;
    }
    if (!lower.endsWith('.js')) continue;
    final segments = name.split('/');
    var score = 0;
    if (segments.length == 1) score += 4;
    if (segments.last.toLowerCase() == 'index.js') score += 8;
    score += content.length ~/ (1024 * 1024);
    if (score > bestScore) {
      bestScore = score;
      js = utf8.decode(content, allowMalformed: true);
      jsName = name;
    }
  }
  if (js == null || js.trim().isEmpty) {
    throw const FormatException('压缩包里没有 .js 接口文件');
  }
  return JsInterfaceArchive(
    js: js,
    jsName: jsName,
    md5: md5Text,
    configJs: configJs,
    configName: configName,
  );
}

/// XPTV 单站蜘蛛识别（与 js_xptv_runtime.looksLikeXptvSpider 同口径，
/// 此处独立实现避免静态分析层依赖运行层）：含 createCheerio，
/// 或五函数约定齐全（getCards/getTracks/getPlayinfo + appConfig）。
bool looksLikeXptvSpiderSource(String script) {
  return script.contains('createCheerio') ||
      (script.contains('getCards') &&
          script.contains('getTracks') &&
          script.contains('getPlayinfo') &&
          script.contains('appConfig'));
}

/// dr3 / drpy3 单站源识别（与 js_dr3_runtime.isDr3SpiderScript
/// 同口径，此处独立实现避免静态分析层依赖运行层）：`@header`
/// 声明 `lang:'dr3'`，或 `export default` + `ctx.req` /
/// `ctx.getProxyUrl`，或 export default + 方法首参 ctx +
/// `meta.title` 三件套。idj 插件同为 export default 但走
/// host.* 不碰 ctx，不会被误认。
bool looksLikeDr3SpiderSource(String script) {
  final code = script;
  if (RegExp(r"""lang\s*:\s*['"]dr3['"]""").hasMatch(code)) return true;
  if (!RegExp(r'\bexport\s+default\b').hasMatch(code)) return false;
  if (code.contains('ctx.req') && code.contains('ctx.getProxyUrl')) {
    return true;
  }
  final hasCtxMethod = RegExp(
    r'\b(?:home|homeVod|category|detail|play|search|proxy)\s*\(\s*ctx\b',
  ).hasMatch(code);
  final hasMetaTitle = RegExp(
    r'''meta\s*:\s*\{[^}]*?title\s*:\s*['"]''',
    dotAll: true,
  ).hasMatch(code);
  return hasCtxMethod && hasMetaTitle;
}

/// dr3 源自报站名：先取 `@header({title:'…'})`，再取
/// `meta:{title:'…'}`；都取不到回空串。
String extractDr3SpiderTitle(String code) {
  final header = RegExp(
    r'''@header\s*\(\s*\{[^}]*?title\s*:\s*['"]([^'"]+)['"]''',
    dotAll: true,
  ).firstMatch(code);
  final headerTitle = decodeJsStringLiteral(header?.group(1)?.trim() ?? '');
  if (headerTitle.isNotEmpty) return headerTitle;
  final meta = RegExp(
    r'''meta\s*:\s*\{[^}]*?title\s*:\s*['"]([^'"]+)['"]''',
    dotAll: true,
  ).firstMatch(code);
  return decodeJsStringLiteral(meta?.group(1)?.trim() ?? '');
}
