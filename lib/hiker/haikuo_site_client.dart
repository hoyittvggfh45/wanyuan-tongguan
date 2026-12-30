import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../services/shell_proxy_url.dart';
import '../services/drama_playback.dart';
import '../services/drama_site_content.dart';
import '../services/drama_sites.dart';
import '../services/js_bridge.dart';
import '../services/xbpq_content.dart';
import 'haikuo_js_prelude.dart';
import 'haikuo_program.dart';
import 'haikuo_store.dart';
import 'haikuo_text_clean.dart';
import 'hghubx_site_client.dart';

export 'haikuo_entities.dart' show decodeHaikuoEntities;

/// 海阔规则 → 壳站点数据接口（三期：零回落）。
///
/// 一期把规则关在 WebView 运行页里自成一页；二期把声明式规则
/// 适配成 [DramaSiteContentClient]（与 py/jar/js 站同一个接口），
/// 但探针把 JS 子页框架型、选择器链型、pages 小程序型、link 型、
/// HGhubX 挡回运行页——用户 2026-12-05 真机实报小汤圆短剧仍跳
/// 运行页后定版「零回落」：三期删探针分流，任何形态都走本客户
/// 端，分类（一级/二级/筛选）由规则数据驱动，点卡进同一个
/// SeriesDetailPage 页内起播；单项能力实在跑不了的只降级那一
/// 项并中文标明（[haikuoFormNote]），站点本体照常原生打开。
/// 列表/搜索/详情经 QuickJS 桥直跑规则代码（垫片见
/// haikuo_js_prelude.dart：$.require 本地子页、选择器链求值、
/// link 提取、Java 桥子集），播放走 lazy 解析。

/// 一次规则求值：生产走 QuickJS 桥，测试注入假实现。
/// 返回值是桥解出的 result（即垫片回传的结果信封 Map）。
typedef HaikuoEvalFn = Future<dynamic> Function(String script, {int timeoutMs});

Future<dynamic> _defaultHaikuoEval(String script, {int timeoutMs = 30000}) =>
    JsBridge.evalRaw(script, timeoutMs: timeoutMs);

/// 从程序里解析出的声明式规则数据（rawJson 优先，程序字段兜底）。
class HaikuoRuleData {
  const HaikuoRuleData({
    required this.title,
    required this.url,
    required this.findRule,
    required this.searchFind,
    required this.detailFindRule,
    required this.sdetailFindRule,
    required this.searchUrl,
    required this.preRule,
    required this.ua,
    required this.colType,
    required this.ruleType,
    required this.classes,
    required this.areas,
    required this.years,
    required this.sorts,
    required this.pages,
    required this.entryPagePath,
    required this.raw,
  });

  final String title;
  final String url;
  final String findRule;
  final String searchFind;
  final String detailFindRule;
  final String sdetailFindRule;
  final String searchUrl;
  final String preRule;
  final String ua;
  final String colType;
  final String ruleType;

  /// 分类（class_name/class_url 配对）；为空表示规则没声明分类。
  /// 名称/值带 `/` 路径写法的拆成父子层级（parentId/path），
  /// 壳分类面按规则数据出二级行。
  final List<DramaSiteCategory> classes;

  /// 筛选三件（area_name/area_url、year_*、sort_* 配对），
  /// 壳筛选行与 XBPQ 站同形态呈现（filterGroups/catalogFiltered）。
  final List<XbpqFilterOption> areas;
  final List<XbpqFilterOption> years;
  final List<XbpqFilterOption> sorts;

  /// pages 子页（path → 代码原文）；$.require 与小程序入口都查它。
  final Map<String, String> pages;

  /// 小程序型入口页 path：url 是 `hiker://page/<path>` 时取该页，
  /// 否则取 pages 第一页；没有 pages 时为空串。
  final String entryPagePath;

  /// 规则原始 Map（作 MY_RULE 注入脚本）。
  final Map<String, dynamic> raw;

  bool get isHghubx => ruleType == 'hghubX';

  /// find_rule 是选择器链形态（非 JS、非空）。
  bool get findRuleIsSelector =>
      findRule.isNotEmpty && !haikuoIsJsScript(findRule);

  /// find_rule 是 JS 形态。
  bool get findRuleIsJs => haikuoIsJsScript(findRule);

  /// link 型：没有列表脚本也没有 pages，只有网址本体。
  bool get isLinkForm => findRule.isEmpty && pages.isEmpty && !isHghubx;

  /// pages 小程序型：没有 find_rule、靠 pages 入口页出五面。
  bool get isPagesForm => findRule.isEmpty && pages.isNotEmpty;

  static HaikuoRuleData? tryParse(HaikuoProgram program) {
    var map = <String, dynamic>{};
    final rawText = program.rawJson.trim();
    if (rawText.startsWith('{')) {
      try {
        final decoded = jsonDecode(rawText);
        if (decoded is Map) {
          map = {for (final e in decoded.entries) '${e.key}': e.value};
        }
      } catch (_) {
        map = {};
      }
    }
    String text(String key, [String fallback = '']) {
      final value = map[key];
      if (value == null) return fallback;
      final s = '$value'.trim();
      return s.isEmpty ? fallback : s;
    }

    final names = text('class_name').split('&');
    final urls = text('class_url').split('&');
    final classes = <DramaSiteCategory>[];
    final seen = <String>{};
    final count = names.length > urls.length ? names.length : urls.length;
    for (var i = 0; i < count; i++) {
      final name = i < names.length ? names[i].trim() : '';
      final id = i < urls.length ? urls[i].trim() : '';
      if (name.isEmpty && id.isEmpty) continue;
      final realName = name.isEmpty ? id : name;
      final realId = id.isEmpty ? name : id;
      // 路径写法（名与值段数一致且 ≥2 段）：逐级合成父分类，
      // 叶子带 parentId 与完整 path，壳按层级出二级行。
      final nameSegs = realName.split('/').map((s) => s.trim()).toList();
      final idSegs = realId.split('/').map((s) => s.trim()).toList();
      if (nameSegs.length >= 2 && nameSegs.length == idSegs.length) {
        for (var depth = 1; depth <= nameSegs.length; depth++) {
          final subId = idSegs.sublist(0, depth).join('/');
          if (!seen.add(subId)) continue;
          classes.add(
            DramaSiteCategory(
              subId,
              nameSegs[depth - 1],
              parentId: depth == 1
                  ? ''
                  : idSegs.sublist(0, depth - 1).join('/'),
              path: nameSegs.sublist(0, depth).join('/'),
            ),
          );
        }
        continue;
      }
      if (!seen.add(realId)) continue;
      classes.add(DramaSiteCategory(realId, realName));
    }

    List<XbpqFilterOption> filterPairs(String nameKey, String urlKey) {
      final ns = text(nameKey).split('&');
      final vs = text(urlKey).split('&');
      final out = <XbpqFilterOption>[];
      final n = ns.length > vs.length ? ns.length : vs.length;
      for (var i = 0; i < n; i++) {
        final nm = i < ns.length ? ns[i].trim() : '';
        final vl = i < vs.length ? vs[i].trim() : '';
        if (nm.isEmpty && vl.isEmpty) continue;
        out.add(XbpqFilterOption(nm.isEmpty ? vl : nm, vl.isEmpty ? nm : vl));
      }
      return out;
    }

    final pages = _haikuoParsePages(map['pages']);
    final url = text('url', program.url);
    var entryPagePath = '';
    final pagePrefix = 'hiker://page/';
    if (url.startsWith(pagePrefix) &&
        pages.containsKey(url.substring(pagePrefix.length))) {
      entryPagePath = url.substring(pagePrefix.length);
    } else if (pages.isNotEmpty) {
      entryPagePath = pages.keys.first;
    }

    return HaikuoRuleData(
      title: program.name,
      url: url,
      findRule: text('find_rule', program.script),
      searchFind: text('searchFind', text('searchfind')),
      detailFindRule: text('detail_find_rule'),
      sdetailFindRule: text('sdetail_find_rule'),
      searchUrl: text('search_url'),
      preRule: text('preRule', text('pre_rule')),
      ua: text('ua'),
      colType: text('col_type'),
      ruleType: text('type', program.ruleType),
      classes: classes,
      areas: filterPairs('area_name', 'area_url'),
      years: filterPairs('year_name', 'year_url'),
      sorts: filterPairs('sort_name', 'sort_url'),
      pages: pages,
      entryPagePath: entryPagePath,
      raw: map,
    );
  }
}

/// 规则声明的一个小程序页面（pages 里的一页），供壳里顶部多 tab 用。
class HaikuoUiPage {
  const HaikuoUiPage({
    required this.path,
    required this.label,
    required this.isEntry,
  });

  final String path;

  /// 壳里显示的 tab 名（认得出的中文名，认不出就用 path 尾段）。
  final String label;

  /// 是不是规则入口页（入口页通常就是首页）。
  final bool isEntry;

  @override
  String toString() => 'HaikuoUiPage($path → $label)';
}

/// pages 里不该当成顶部 tab 的页：详情、播放、搜索、网页容器这些
/// 不是"换一面看列表"，列成 tab 只会点了空白。
const _haikuoNonTabPageSegments = {
  'detail',
  'details',
  'info',
  'play',
  'player',
  'playpage',
  'video',
  'read',
  'reader',
  'search',
  'webview',
  'web',
  'browser',
  'about',
  'setting',
  'settings',
};

/// path → tab 中文名。认不出就看 path 最后一段，首字母大写。
const _haikuoPageLabels = {
  'index': '首页',
  'home': '首页',
  'main': '首页',
  'first': '首页',
  'shouye': '首页',
  'category': '分类',
  'categories': '分类',
  'class': '分类',
  'classes': '分类',
  'type': '分类',
  'types': '分类',
  'fenlei': '分类',
  'rank': '排行',
  'ranking': '排行',
  'top': '排行',
  'paihang': '排行',
  'hot': '热播',
  'new': '最新',
  'latest': '最新',
  'zuixin': '最新',
  'topic': '专题',
  'topics': '专题',
  'special': '专题',
  'zt': '专题',
  'mine': '我的',
  'user': '我的',
  'my': '我的',
};

/// 这一页的名字是不是「首页」（index/home/main 这类别名）。
bool _haikuoPageIsHome(String path) =>
    _haikuoPageLabel(path, isEntry: false) == '首页';

String _haikuoPageLabel(String path, {required bool isEntry}) {
  final segments = path
      .split(RegExp(r'[/\\]'))
      .where((s) => s.trim().isNotEmpty)
      .toList();
  final last = segments.isEmpty ? path : segments.last;
  final key = last.replaceAll(RegExp(r'\.(js|json|html?)$'), '').toLowerCase();
  final known = _haikuoPageLabels[key];
  if (known != null) return known;
  if (isEntry) return '首页';
  final cleaned = key.replaceAll(RegExp(r'[_\-]+'), ' ').trim();
  if (cleaned.isEmpty) return path;
  return cleaned
      .split(' ')
      .where((w) => w.isNotEmpty)
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');
}

bool _haikuoPageIsNonTab(String path) {
  final segments = path
      .toLowerCase()
      .split(RegExp(r'[/\\_\-\.]'))
      .where((s) => s.isNotEmpty);
  return segments.any(_haikuoNonTabPageSegments.contains);
}

/// 规则 pages → 顶部 tab 清单（入口页在最前，详情/播放类页剔掉）。
///
/// 只有两页以上才有"多页"可言：一页时返回空表，浏览页照旧只出分类条。
List<HaikuoUiPage> haikuoUiPages(HaikuoRuleData rule) {
  final paths = rule.pages.keys.where((p) => !_haikuoPageIsNonTab(p)).toList();
  if (paths.length < 2) return const [];
  // 入口页可能是详情/播放页（被上面剔掉了），也可能规则就是按
  // 分类页打头写的。tab 条第一颗得是"首页"那一面：优先取名字认
  // 得出「首页」的页，认不出才退成第一个能当 tab 的页，别把分类
  // 顶到首页前面。
  final entry = paths.contains(rule.entryPagePath)
      ? rule.entryPagePath
      : paths.firstWhere(_haikuoPageIsHome, orElse: () => paths.first);
  paths.sort((a, b) {
    if (a == entry) return -1;
    if (b == entry) return 1;
    return a.compareTo(b);
  });
  return [
    for (final path in paths)
      HaikuoUiPage(
        path: path,
        label: _haikuoPageLabel(path, isEntry: path == entry),
        isEntry: path == entry,
      ),
  ];
}

/// 规则 pages 解析：数组形态与 JSON 字符串形态都认
/// （样本两种写法都有）；path → rule 代码原文。
Map<String, String> _haikuoParsePages(dynamic pagesRaw) {
  dynamic pages = pagesRaw;
  if (pages is String) {
    try {
      pages = jsonDecode(pages);
    } catch (_) {
      return const {};
    }
  }
  if (pages is! List) return const {};
  final out = <String, String>{};
  for (final page in pages) {
    if (page is! Map) continue;
    final path = '${page['path'] ?? ''}'.trim();
    if (path.isEmpty) continue;
    out[path] = '${page['rule'] ?? ''}';
  }
  return out;
}

/// 形态说明（三期零回落）：不再做「能不能进壳」的判定——任何
/// 形态都进壳原生打开；这里只给形态一个中文名与已知单项降级，
/// 供报告与日志点名用，不参与路由。
String haikuoFormNote(HaikuoProgram program) {
  if (program.ruleType == 'hghubX') {
    return 'HGhubX 格式：壳面已原生打开，五面数据等 HGhubX 运行宿主批补齐后逐面点亮';
  }
  final rule = HaikuoRuleData.tryParse(program);
  if (rule == null) return '规则数据解析不出来，按空规则打开';
  if (rule.isLinkForm) return 'link 型：按网址通用提取出卡，详情找不到直链时给中文说明';
  if (rule.isPagesForm) return 'pages 小程序型：入口页模块摊平为数据面';
  if (rule.pages.isNotEmpty && !rule.findRuleIsSelector) {
    return '子页框架型：入口脚本经 \$.require 本地子页执行';
  }
  if (rule.findRuleIsSelector) return '选择器链型：声明链经垫片求值映射';
  final type = rule.ruleType.trim().toLowerCase();
  const knownNonVideo = {
    'novel',
    'audio',
    'comic',
    'book',
    'text',
    'music',
    'listen',
    'reading',
  };
  if (knownNonVideo.contains(type)) {
    return '非影视类型（$type）：站点照常原生打开，内容按卡片/文本呈现';
  }
  return 'JS 驱动型：规则代码经垫片真执行';
}

// ---------------------------------------------------------------------------
// 地址模板（与一期运行时 reloadHome/buildSearchUrl 同口径）
// ---------------------------------------------------------------------------

bool _segmentHasEmbeddedPlaceholder(String base) {
  if (!base.contains('##')) return false;
  final segs = base.split('##');
  for (var i = 1; i < segs.length; i++) {
    final s = segs[i];
    if (RegExp(r'(fyclass|fypage|fyarea|fyyear|fysort|fyAll)').hasMatch(s) &&
        !RegExp(
          r'^(fyclass|fypage|fyarea|fyyear|fysort|fyAll)$',
        ).hasMatch(s.trim())) {
      return true;
    }
  }
  return false;
}

/// 模板代入（substituteTemplates 的 Dart 镜像，常用部分）：
/// [firstPage=…]、fypage@起值@*步长@、fypage@偏移、裸占位、
/// %%→**→关键词、{host}/{变量}。
String haikuoSubstituteTemplate(
  String template, {
  required String cls,
  required int page,
  String keyword = '',
  Map<String, dynamic> vars = const {},
  String hostSource = '',
  String area = '',
  String year = '',
  String sort = '',
}) {
  var out = template;
  if (RegExp(
    r'^(js|data|file|blob):',
    caseSensitive: false,
  ).hasMatch(out)) {
    return out;
  }
  // hiker://empty##fyclass##fypage 分段模板也要代入占位（代入后
  // 仍是 ##分类##页 分段形态，脚本按位自取不变）；其余 hiker://
  // 地址（page/子页）不是模板，原样返回。
  if (out.toLowerCase().startsWith('hiker://') &&
      !out.toLowerCase().startsWith('hiker://empty##')) {
    return out;
  }
  final fp = RegExp(r'\[firstPage=([^\]]*)\]').firstMatch(out);
  if (fp != null) {
    if (page == 1) {
      out = fp.group(1)!;
    } else {
      out = out.replaceAll(RegExp(r'\[firstPage=[^\]]*\]'), '');
    }
  }
  out = out.replaceAllMapped(
    RegExp(r'fypage@(-?\d+)@\*(-?\d+)@'),
    (m) => '${int.parse(m.group(1)!) + (page - 1) * int.parse(m.group(2)!)}',
  );
  out = out.replaceAllMapped(
    RegExp(r'fypage@(-?\d+)(?!@)'),
    (m) => '${page + int.parse(m.group(1)!)}',
  );
  out = out.replaceAll(RegExp(r'\bfypage\b'), '$page');
  out = out.replaceAll(RegExp(r'\bfyclass\b'), cls);
  out = out.replaceAll(RegExp(r'\bfyarea\b'), area);
  out = out.replaceAll(RegExp(r'\bfyyear\b'), year);
  out = out.replaceAll(RegExp(r'\bfysort\b'), sort);
  // fyAll 官方语义是四行筛选的合并槽：吃瓜类规则四行都是完整
  // category/ 路径互为备选，点哪行 fyAll 就是哪行的值；只代
  // fyclass 时点地区/年份/排序行列表永远不变（官方 App 正常）。
  final fyAll = area.isNotEmpty
      ? area
      : year.isNotEmpty
      ? year
      : sort.isNotEmpty
      ? sort
      : cls;
  out = out.replaceAll('fyAll', fyAll);
  out = out.replaceAll('%%', '**');
  if (out.contains('**')) out = out.split('**').join(keyword);
  out = out.replaceAllMapped(RegExp(r'\{([A-Za-z_][\w]*)\}'), (m) {
    final name = m.group(1)!;
    if (name == 'host') {
      final hostMatch = RegExp(r'^https?://([^/:?#]+)').firstMatch(hostSource);
      if (hostMatch != null) return hostMatch.group(1)!;
      final v = vars['host'];
      return v == null || '$v'.isEmpty ? m.group(0)! : '$v';
    }
    final v = vars[name];
    return v == null || '$v'.isEmpty ? m.group(0)! : '$v';
  });
  return out;
}

/// 列表页 MY_URL（一期 reloadHome＋翻页的形态）：分段形态重建
/// `基址##分类##页##排序##地区##年份`（运行时分段序：非空的
/// 筛选尾段才追加，脚本按位自取），模板形态整条代入，其余在
/// 原址后挂分段。规则脚本按分段自取分类/页码/筛选，与运行时
/// reloadHome 一致。
String haikuoCatalogUrl(
  HaikuoRuleData rule,
  String cls,
  int page, {
  Map<String, dynamic> vars = const {},
  String area = '',
  String year = '',
  String sort = '',
}) {
  final base = rule.url;
  // 模板型地址（官方最常见形态）：url 本体带 fyclass/fypage 等
  // 占位——无论嵌在路径里（https://站/list/fyclass/fypage.html）
  // 还是 ## 分段里——整条代入就是 MY_URL，绝不再挂 ##分类##页
  // 尾巴。以前只认 ## 段内嵌占位，路径模板被挂上尾巴后声明链
  // fetch(MY_URL) 把 ##尾巴 一起发给服务器，站方对这种地址一律
  // 回首页/同一页，于是每个分类列表都一样（官方 App 正常）。
  final hasPlaceholder = RegExp(
    r'(fyclass|fypage|fyarea|fyyear|fysort|fyAll|\[firstPage=)',
  ).hasMatch(base);
  if (hasPlaceholder || _segmentHasEmbeddedPlaceholder(base)) {
    return haikuoSubstituteTemplate(
      base,
      cls: cls,
      page: page,
      vars: vars,
      hostSource: rule.url,
      area: area,
      year: year,
      sort: sort,
    );
  }
  final tail = StringBuffer()..write('##$cls##$page');
  if (sort.isNotEmpty) tail.write('##$sort');
  if (area.isNotEmpty) tail.write('##$area');
  if (year.isNotEmpty) tail.write('##$year');
  if (base.contains('##') || base.isEmpty || base.startsWith('hiker://')) {
    return 'hiker://empty$tail';
  }
  return '$base$tail';
}

/// 搜索页 MY_URL（一期 buildSearchUrl 形态）。
String haikuoSearchUrl(HaikuoRuleData rule, String keyword, int page) {
  final searchUrl = rule.searchUrl;
  if (searchUrl.isEmpty) {
    return 'hiker://empty?word=${Uri.encodeComponent(keyword)}&page=$page';
  }
  var out = searchUrl.split('**').join(keyword);
  out = out.replaceAll(RegExp(r'\bfypage\b'), '$page');
  out = out.replaceAll('fyAll', '');
  out = out.replaceAll(RegExp(r'\bfyclass\b'), '');
  if (out.startsWith('/') && !out.startsWith('//')) {
    final origin = RegExp(r'^https?://[^/]+').firstMatch(rule.url);
    if (origin != null) out = '${origin.group(0)}$out';
  }
  return out;
}

// ---------------------------------------------------------------------------
// 条目字段（一期运行时 itemPic/itemTitle/itemDesc/colTypeOf 同口径）
// ---------------------------------------------------------------------------

String haikuoItemTitle(Map item) =>
    _cleanText('${item['title'] ?? item['name'] ?? ''}');

String haikuoItemDesc(Map item) =>
    _cleanText('${item['desc'] ?? item['remarks'] ?? item['note'] ?? ''}');

/// 条目封面的原始值（含 `@Referer=` / `@headers={…}` 之类的后缀）。
String haikuoItemPicRaw(Map item) =>
    '${item['pic'] ?? item['img'] ?? item['cover'] ?? item['pic_url'] ?? ''}'
        .trim();

/// 封面本体地址：后缀（图片头 / `@js=` 加工 / `#旗标#`）一律剥干净。
///
/// 以前只剥 `@headers=` 一种，`@Referer=`、`@User-Agent=`、`@Cookie=`、
/// `@js=` 全留在地址里——图片组件拿着这种地址去请求，图床必 404 或
/// 被挡（指南 3.7：977 条规则用这套给封面补头）。
String haikuoItemPic(Map item) {
  final raw = haikuoItemPicRaw(item);
  if (raw.isEmpty) return '';
  if (raw.contains('#ignoreImg=true#')) return '';
  return splitHikerPicSuffix(raw).url;
}

/// 封面要带的请求头（与 [haikuoItemPic] 同源解析）。
Map<String, String> haikuoItemPicHeaders(Map item) {
  final raw = haikuoItemPicRaw(item);
  if (raw.isEmpty) return const {};
  return splitHikerPicSuffix(raw).headers;
}

String haikuoItemUrl(Map item) => '${item['url'] ?? item['link'] ?? ''}'.trim();

String haikuoItemColType(Map item) =>
    '${item['col_type'] ?? item['colType'] ?? ''}'.trim();

String _cleanText(String raw) => cleanHaikuoText(raw);


/// 海阔取流兜底 UA：规则没声明 UA、也没给 `@headers` 时用它去要分片。
const defaultHaikuoPlayUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

/// 是不是媒体直链（路径段以常见媒体扩展名结尾，查询/标记前判定）。
bool haikuoIsMediaUrl(String url) {
  var u = url.trim();
  if (u.isEmpty) return false;
  final hash = u.indexOf('#');
  if (hash > 0) u = u.substring(0, hash);
  final at = u.indexOf('@');
  if (at > 0) u = u.substring(0, at);
  return RegExp(
    r'\.(m3u8|mp4|mkv|avi|mov|flv|webm|mp3|m4a|aac|flac|wav|ts)(\?|$)',
    caseSensitive: false,
  ).hasMatch(u);
}

/// 海阔/TVBox 的页面旗标名（与壳内运行时的 PAGE_FLAG_RE 同一份口径）。
const haikuoPageFlags = <String>{
  'noLoading',
  'noHistory',
  'noRecordHistory',
  'noRefresh',
  'noPre',
  'autoPage',
  'autoCache',
  'cacheOnly',
  'background',
  'pre',
  'immersiveTheme',
  'fullTheme',
  'readTheme',
  'gameTheme',
  'originalSize',
  'ignoreVideo=true',
  'isVideo=true',
  'ignoreImg=true',
  'isMusic=true',
  'ignoreMusic=true',
  'ignoreM3U8',
  'isM3u8',
  'm3u8',
  // 官方 8.83 `UrlDetector.clearTag` 里我们此前没认的旗标（按官方同名
  // 口径补全）：自动阅读、内存分页、极速播放、元数据校验、线程数。
  // 只认官方表里的名字，规则自造的旗标原样保留，免得把真锚点吃掉
  // （官方表里也没有的 `noCookie`/`isVertical` 一律不认）。
  'autoReader',
  'memoryPage',
  'fastPlayMode',
  'checkMetadata=false',
};

/// 把地址里的页面旗标（`#isVideo=true#`、`#immersiveTheme#` 等）剥掉。
///
/// 旗标只影响壳内渲染，不是地址的一部分；带着它们去取流会让播放器
/// 把 `#` 之后的签名参数当锚点丢掉。只认 [haikuoPageFlags] 里的名字，
/// 地址自身的哈希锚点保持原样。
({String url, Set<String> flags}) haikuoSplitPageFlags(String raw) {
  final flags = <String>{};
  var url = raw.trim();
  if (url.isEmpty || !url.contains('#')) return (url: url, flags: flags);
  // 官方写法是「地址#旗标1#旗标2#」，旗标之间共用一个 `#`。早先按单旗标
  // 正则逐个替换，连续写第二个旗标时前导 `#` 已被上一次匹配吃掉，会留下
  // `…v/1isVideo=true` 这种坏地址（实测再现）。改成按 `#` 切段判定，
  // 段与段互不影响，未知段（地址自己的锚点、规则自造片段）原顺序保留。
  final firstHash = url.indexOf('#');
  final head = url.substring(0, firstHash);
  final tail = url.substring(firstHash + 1);
  final parts = tail.split('#');
  final endsWithHash = parts.isNotEmpty && parts.last.isEmpty;
  if (endsWithHash) parts.removeLast();
  final kept = <String>[];
  for (final part in parts) {
    if (part.isEmpty) continue;
    final eq = part.indexOf('=');
    final name = eq < 0 ? part : part.substring(0, eq);
    // `#threads=3#` 是官方表里的正则旗标（并发数），值不固定，按名认。
    final isThreads = name == 'threads' && eq > 0 && part.length > eq + 1;
    if (haikuoPageFlags.contains(part) || isThreads) {
      flags.add(part);
      continue;
    }
    kept.add(part);
  }
  if (kept.isEmpty) return (url: head.trim(), flags: flags);
  final rebuilt = '$head#${kept.join('#')}${endsWithHash ? '#' : ''}'.trim();
  return (url: rebuilt, flags: flags);
}

/// 播放 JSON（{urls:[...]} 形态）解析；不是该形态回 null。
Map<String, dynamic>? haikuoParsePlayJson(String text) {
  final t = text.trim();
  if (!t.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(t);
    if (decoded is! Map) return null;
    final urls = decoded['urls'];
    if (urls is! List || urls.isEmpty) return null;
    if ('${urls.first}'.isEmpty) return null;
    return {for (final e in decoded.entries) '${e.key}': e.value};
  } catch (_) {
    return null;
  }
}

/// 是不是播放入口地址（lazy/直链/播放 JSON）——详情选集判定用，
/// 与一期 isPlayLinkUrl 同口径（x5/嗅探类不算，壳内解析不了）。
bool haikuoIsPlayEntry(String url) {
  final u = url.trim();
  if (u.isEmpty) return false;
  if (u.contains('@lazyRule=') || u.contains('hiker://lazy#')) return true;
  if (haikuoParsePlayJson(u) != null) return true;
  return haikuoIsMediaUrl(u);
}

/// 条目是不是「声明分类的导航项冒充卡片」：规则已在 class_name/
/// class_url 里声明过这个分类，find_rule 又把同名导航项混进
/// 列表输出（无 col_type、无封面、地址指向该分类的列表页）。
/// 分类已有自己的分类条，这一形态只许在那里出现；判定要求
/// 标题与声明分类同名、且地址里带该分类的 id 段（或就是声明
/// 的分类地址），不误伤有型卡片与同名真内容。
bool _haikuoIsDeclaredClassNav(
  String title,
  String url,
  List<DramaSiteCategory> classes,
) {
  if (classes.isEmpty || title.isEmpty) return false;
  var decoded = url;
  try {
    decoded = Uri.decodeComponent(url);
  } catch (_) {
    // 解不开就按原文比。
  }
  final tokens = decoded.split(RegExp(r'[^A-Za-z0-9]+')).toSet();
  for (final cls in classes) {
    if (cls.name.trim() != title) continue;
    final id = cls.id.trim();
    if (id.isEmpty) continue;
    if (id.startsWith('http')) {
      if (url == id || decoded.contains(id)) return true;
    } else if (tokens.contains(id) || (id == title && decoded.contains(id))) {
      return true;
    }
  }
  return false;
}

/// 条目的 folder/分类元信息：目录卡认 `kind=folder` / `vod_tag=folder`
/// / `extra.kind=folder`，下钻 id 认 `folder_id`/`drill_id`/
/// `extra.folderId`/`extra.drillId`，缺失回落条目 url 本身（@rule
/// 子页地址即下钻址）。真实分类优先级与 TVBox 路一致：
/// `type_name` > `category` > `vod_class`（extra 内同名键兜底）。
({String kind, String folderId, String category}) _haikuoItemFolderMeta(
  Map raw,
  String url,
) {
  final extra = raw['extra'];
  final extraMap = extra is Map ? extra : const {};
  String pick(List<Object?> values) {
    for (final v in values) {
      final s = '${v ?? ''}'.trim();
      if (s.isNotEmpty) return s;
    }
    return '';
  }

  final rawKind = pick([raw['kind'], raw['vod_tag'], extraMap['kind']]);
  final kind = rawKind == 'folder' ? 'folder' : '';
  var folderId = pick([
    raw['folder_id'],
    raw['drill_id'],
    raw['folderId'],
    extraMap['folderId'],
    extraMap['folder_id'],
    extraMap['drillId'],
  ]);
  if (folderId.isEmpty && kind == 'folder') folderId = url;
  final category = pick([
    raw['type_name'],
    raw['category'],
    raw['vod_class'],
    extraMap['type_name'],
    extraMap['category'],
    extraMap['vod_class'],
  ]);
  return (kind: kind, folderId: folderId, category: category);
}

/// 列表条目 → 壳卡片。纯 UI 行（标题行/分割/输入框等）与站内
/// 导航模板（hiker://empty 分段址）不进网格；@rule= 子页条目
/// 保留（点开走 detail 的子页脚本路）。已声明分类的同名导航项
/// （无型无封面、地址指向分类页）不进网格——分类串进视频列表
/// 的同病自查（2026-12-05）实证：这类条目混进来会被当成视频
/// 卡片，点开又解析不出详情。
List<DramaSiteItem> haikuoMapCatalogItems(
  List<dynamic> rawItems, {
  required bool fromSearch,
  List<DramaSiteCategory> declaredClasses = const [],
}) {
  // 一份列表里能画出来的版式：原来的名片白名单只认网格/竖卡，
  // 规则把 banner、单列横条、纯文字行混在同一个列表里时，那些条目
  // 会被整条丢掉，于是"混排"根本无从谈起（2026-12-07 补）。
  // 这里扩到「网格 n 列 / 单列大图 / 横条 / 文字行」四族；按钮类
  // （scroll_button 等）与导航条目仍按下面的规则挡掉。
  const cardCols = {
    '',
    'card',
    'film',
    // 网格与单列
    'movie_4',
    'movie_5',
    'movie_3',
    'movie_2',
    'movie_1',
    'movie_1_left_pic',
    'movie_1_vertical_pic',
    'movie_1_vertical_pic_blur',
    'movie_1_center',
    'movie_h_1',
    'movie_h_2',
    'movie_h_3',
    'movie_h_4',
    'movie_h_5',
    'novel_1',
    'novel_2',
    'novel_3',
    'novel_4',
    'book_1',
    'book_2',
    'book_3',
    'read_1',
    'read_2',
    'read_3',
    // 图集
    'pic_1',
    'pic_1_full',
    'pic_1_center',
    'pic_1_card',
    'pic_2',
    'pic_2_card',
    'pic_3',
    'pic_3_square',
    'movie_3_marquee',
    'video_1',
    'video_2',
    'card_pic_1',
    'card_pic_2',
    'card_pic_3',
    'pic_4',
    'pic_5',
    'image_1',
    'image_2',
    'image_3',
    // banner / 轮播（单列宽幅）
    'banner',
    'banner_1',
    'banner_2',
    'slide',
    'slide_1',
    'carousel',
    'swiper',
    // 纯文字行 / 单列列表
    'text_1',
    'text_2',
    'text_3',
    'text_4',
    'text_5',
    'list_1',
    'line_1',
  };
  final items = <DramaSiteItem>[];
  final seen = <String>{};
  for (final raw in rawItems) {
    if (raw is! Map) continue;
    final col = haikuoItemColType(raw);
    if (!cardCols.contains(col)) continue;
    final url = haikuoItemUrl(raw);
    if (url.isEmpty) continue;
    if (url.startsWith('hiker://empty') && !url.contains('@rule=')) continue;
    if (url.startsWith('toast://')) continue;
    final title = haikuoItemTitle(raw);
    final pic = haikuoItemPic(raw);
    if (title.isEmpty && pic.isEmpty) continue;
    if (col.isEmpty &&
        pic.isEmpty &&
        !url.contains('@rule=') &&
        _haikuoIsDeclaredClassNav(title, url, declaredClasses)) {
      continue;
    }
    final id = '${fromSearch ? '\u0002' : ''}$url';
    if (!seen.add(id)) continue;
    final meta = _haikuoItemFolderMeta(raw, url);
    items.add(
      DramaSiteItem(
        id: id,
        title: title.isEmpty ? '未命名' : title,
        cover: pic,
        remark: haikuoItemDesc(raw),
        colType: col,
        picHeaders: haikuoItemPicHeaders(raw),
        kind: meta.kind,
        folderId: meta.folderId,
        category: meta.category,
      ),
    );
  }
  return items;
}

/// 详情条目 → 壳详情（一期 renderDetail 的形态判定镜像）：
/// 头项给标题/海报，rich_text 给简介，text_1 与 playlist 分组
/// 给线路名，播放入口条目给选集，pic_1* 给剧照。
DramaSiteDetail haikuoMapDetailItems(
  List<dynamic> rawItems, {
  required String fallbackId,
  required String fallbackTitle,
  required String fallbackCover,
}) {
  final maps = [
    for (final raw in rawItems)
      if (raw is Map) raw,
  ];
  Map? head;
  var headIndex = -1;
  if (maps.length > 1) {
    final first = maps.first;
    final col = haikuoItemColType(first);
    if (haikuoItemPic(first).isNotEmpty &&
        !RegExp(r'^text_[2-9]$').hasMatch(col) &&
        col != 'rich_text') {
      head = first;
      headIndex = 0;
    }
  }

  final synopsisParts = <String>[];
  final stills = <String>[];
  final lines = <String>[];
  final episodes = <DramaSiteEpisode>[];
  // 作品区：详情脚本里的网格卡（非播放入口）全量收下，不设上限。
  final works = <DramaSiteItem>[];
  final workIds = <String>{};

  void noteLine(String name) {
    final cleaned = name
        .replaceFirst(RegExp(r'^播放线路\s*[：:]?\s*'), '')
        .replaceFirst(RegExp(r'^线路\s*[：:]?\s*'), '')
        .trim();
    if (cleaned.isEmpty) return;
    if (!lines.contains(cleaned)) lines.add(cleaned);
  }

  for (var i = 0; i < maps.length; i++) {
    if (i == headIndex) continue;
    final item = maps[i];
    final col = haikuoItemColType(item);
    final url = haikuoItemUrl(item);
    final title = haikuoItemTitle(item);
    if (col == 'rich_text') {
      final body = cleanHaikuoRichText(
        '${item['title'] ?? item['desc'] ?? ''}',
      );
      if (body.isNotEmpty) synopsisParts.add(body);
      continue;
    }
    if (col == 'pic_1' || col == 'pic_1_full' || col == 'pic_1_center') {
      final pic = haikuoItemPic(item);
      if (pic.isNotEmpty && !stills.contains(pic)) stills.add(pic);
      continue;
    }
    // playlist 分组：extra.cls 含 playlist 的连续段是一条线路。
    final extra = item['extra'];
    final cls = extra is Map ? '${extra['cls'] ?? ''}' : '';
    if (RegExp(r'(^|\s)playlist(\s|$)').hasMatch(cls)) {
      noteLine(cls.replaceAll('playlist', '').trim());
    }
    final isEpisodeCol = RegExp(r'^text_[2-9]$').hasMatch(col);
    if (col == 'text_1' && !haikuoIsPlayEntry(url)) {
      noteLine(title);
      continue;
    }
    // 网格卡且不是播放入口 → 作品（点卡进它的详情页，不在这里当选集）。
    final isGridCol =
        col.startsWith('movie_') || col == 'card' || col == 'film';
    if (isGridCol && url.isNotEmpty && !haikuoIsPlayEntry(url)) {
      final pic = haikuoItemPic(item);
      if (title.isNotEmpty || pic.isNotEmpty) {
        final id = url;
        if (workIds.add(id)) {
          works.add(
            DramaSiteItem(
              id: id,
              title: title.isEmpty ? '未命名' : title,
              cover: pic,
              remark: haikuoItemDesc(item),
              colType: col,
              picHeaders: haikuoItemPicHeaders(item),
              kind: _haikuoItemFolderMeta(item, url).kind,
              folderId: _haikuoItemFolderMeta(item, url).folderId,
              category: _haikuoItemFolderMeta(item, url).category,
            ),
          );
        }
      }
      continue;
    }
    if ((isEpisodeCol || haikuoIsPlayEntry(url)) &&
        url.isNotEmpty &&
        !url.startsWith('hiker://empty')) {
      final epTitle = title.isEmpty ? '选集' : title;
      episodes.add(
        DramaSiteEpisode(videoId: url, title: epTitle, seriesId: fallbackId),
      );
      continue;
    }
  }

  // 无选集时头项本身可播 → 头项作唯一一集（运行时海报播放键同口径）。
  if (episodes.isEmpty && head != null) {
    final headUrl = haikuoItemUrl(head);
    if (haikuoIsPlayEntry(headUrl)) {
      episodes.add(
        DramaSiteEpisode(videoId: headUrl, title: '正片', seriesId: fallbackId),
      );
    }
  }

  // 多线路时集名拼「线路-集名」（与 TVBox 详情解析同口径，
  // 标准详情页按此前缀与 play_from 展示线路）。
  var namedEpisodes = episodes;
  if (lines.length > 1) {
    // 选集在收集时已按出现顺序归属线路；此处只在集名未带线路名
    // 时补前缀——归属信息已随 noteLine 的时序丢失，改在收集期处理
    // 不现实，故多线路集名保持原样、线路名只进 play_from 展示。
    namedEpisodes = episodes;
  }

  return DramaSiteDetail(
    id: fallbackId,
    title: head != null && haikuoItemTitle(head).isNotEmpty
        ? haikuoItemTitle(head)
        : fallbackTitle,
    cover: head != null && haikuoItemPic(head).isNotEmpty
        ? haikuoItemPic(head)
        : fallbackCover,
    synopsis: synopsisParts.isNotEmpty
        ? synopsisParts.join('\n')
        : (head != null ? haikuoItemDesc(head) : ''),
    extra: {if (lines.isNotEmpty) 'play_from': lines.join('\$\$\$')},
    stills: stills,
    episodes: namedEpisodes,
    works: works,
  );
}

// ---------------------------------------------------------------------------
// 变量存储（getVar/putVar/storage0 的落盘点，按规则一份文件）
// ---------------------------------------------------------------------------

class HaikuoVarsStore {
  HaikuoVarsStore({this.file});

  final File? file;
  Map<String, dynamic> _cache = {};
  bool _loaded = false;

  Future<Map<String, dynamic>> read() async {
    if (_loaded) return Map.of(_cache);
    _loaded = true;
    final f = file;
    if (f != null) {
      try {
        if (await f.exists()) {
          final decoded = jsonDecode(await f.readAsString());
          if (decoded is Map) {
            _cache = {for (final e in decoded.entries) '${e.key}': e.value};
          }
        }
      } catch (_) {
        // 变量文件损坏不拦规则：当空表用。
        _cache = {};
      }
    }
    return Map.of(_cache);
  }

  Future<void> write(Map<String, dynamic> vars) async {
    _cache = Map.of(vars);
    _loaded = true;
    final f = file;
    if (f == null) return;
    try {
      await f.parent.create(recursive: true);
      await f.writeAsString(jsonEncode(_cache));
    } catch (_) {
      // 写不进只丢本次持久化，不拦规则。
    }
  }
}

// ---------------------------------------------------------------------------
// 客户端
// ---------------------------------------------------------------------------

/// 顶部多 tab 的分类 id 前缀：`page:<path>`。
const String haikuoPageTabPrefix = 'page:';

const String _pageTabPrefix = haikuoPageTabPrefix;

class HaikuoSiteContentClient extends DramaSiteContentClient {
  HaikuoSiteContentClient({
    required this.program,
    required this.rule,
    HaikuoEvalFn? evalFn,
    HaikuoVarsStore? varsStore,
    String? cryptoFactorySource,
  }) : _evalFn = evalFn ?? _defaultHaikuoEval,
       _varsStore = varsStore ?? HaikuoVarsStore(),
       _cryptoFactorySource =
           cryptoFactorySource ?? haikuoCryptoFactorySource();

  final HaikuoProgram program;
  final HaikuoRuleData rule;
  final HaikuoEvalFn _evalFn;
  final HaikuoVarsStore _varsStore;
  final String _cryptoFactorySource;

  /// 详情缓存：同一客户端实例内 detail 只跑一次（详情页的目录与
  /// 简介加载器共用，与 openDramaSiteItem 的缓存口径一致）。
  final Map<String, DramaSiteDetail> _detailCache = {};

  /// 模块内分类的收割缓存(顶层未声明分类时才用,见 categories)。
  List<DramaSiteCategory>? _harvestedCategories;

  /// 「点一下换分类」型分类钮(地址里没有分类 id,动作全靠 lazyRule):
  /// 分类 id -> 那次点击要跑的代码。选分类时原样重放一遍。
  final Map<String, ({String code, String base})> _navTaps = {};
  int _navTapSeq = 0;

  Future<Map<String, dynamic>> _runScript({
    required String script,
    required String myUrl,
    required int page,
    required String cls,
    String keyword = '',
    String lazyCode = '',
    String lazyInput = '',
    String area = '',
    String year = '',
    String sort = '',
    // 60 秒：慢站规则首页要连取数页+封面批（多啪 cover-batch 单次
    // 就给 45 秒超时），30 秒整页被杀只剩加载失败（2026-12-30）。
    int timeoutMs = 60000,
  }) async {
    final vars = await _varsStore.read();
    final assembled = buildHaikuoEvalScript(
      cryptoFactorySource: _cryptoFactorySource,
      vars: vars,
      myUrl: myUrl,
      page: page,
      cls: cls,
      keyword: keyword,
      rule: rule.raw,
      ua: rule.ua,
      preRule: rule.preRule,
      mainScript: script,
      lazyCode: lazyCode,
      lazyInput: lazyInput,
      pages: rule.pages,
      area: area,
      year: year,
      sort: sort,
    );
    dynamic result;
    try {
      result = await _evalFn(assembled, timeoutMs: timeoutMs);
    } catch (e) {
      debugPrint('海阔规则执行失败（${program.name}）：$e');
      // 云盾是站点侧的限制，不是壳缺能力、也不是规则写错：原样给中文
      // 原因，别让用户拿「规则执行失败」去反复改一条本来对的规则。
      if ('$e'.contains('Cloudflare')) {
        throw StateError('这个站被 Cloudflare 盾挡住了（不是规则本身的问题），需要过盾中转才能取到内容');
      }
      // 放宽口径：缺哪项宿主能力就中文点名，不给一句没头没尾的
      // 「执行失败」——用户/日志能直接看出是壳缺能力还是规则
      // 本身的问题。认不出具体能力的仍走通用说法。
      final missing = RegExp(
        r'(\$?\w+) is not defined|(\$?\w+) is not a function',
      ).firstMatch('$e');
      if (missing != null) {
        final name = missing.group(1) ?? missing.group(2) ?? '';
        if (name.isNotEmpty) {
          throw StateError('规则执行失败：壳内暂未提供「$name」，这条规则的这一面先用不了');
        }
      }
      throw StateError('规则执行失败，请稍后重试');
    }
    if (result is! Map) {
      throw StateError('规则没有返回数据');
    }
    final envelope = {for (final e in result.entries) '${e.key}': e.value};
    if (envelope['__hkEnvelope'] != 1) {
      throw StateError('规则没有返回数据');
    }
    final newVars = envelope['vars'];
    if (newVars is Map) {
      await _varsStore.write({
        for (final e in newVars.entries) '${e.key}': e.value,
      });
    }
    return envelope;
  }

  List<dynamic> _itemsOf(Map<String, dynamic> envelope) {
    final items = envelope['items'];
    if (items is List) return items;
    if (items is Map) return [items];
    return const [];
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    // 只有一颗「全部」的声明等于没声明分类：杏色吧这类规则把分类放在
    // 子页模块的首页输出里，class_name 只留「全部」占位。以前这里
    // 见到非空就直接返回，影视区分类条于是只剩一颗「全部」——真实
    // 分类永远出不来。有真实分类才直接返回；只有占位的先照模块内
    // 分类去收，收不到再退回声明值（行为与改前一致）。
    final declared = rule.classes;
    final hasRealDeclared = declared.any(
      (c) => c.id != 'all' && c.displayName.trim() != '全部',
    );
    if (hasRealDeclared) return declared;
    if (rule.isHghubx || rule.isLinkForm) {
      return declared.isNotEmpty
          ? declared
          : const [DramaSiteCategory('all', '全部')];
    }
    final harvested = _harvestedCategories;
    if (harvested != null) return harvested;
    // 模块内分类（杏色吧型，顶层 class_name 为空、分类全在子页
    // 模块的首页输出里）：跑一次首页脚本，把输出中的导航条目
    // （分类按钮）收成壳分类——分类归分类条、卡片归列表，
    // 两边永不相加（防 DS 式摊平：66＝30 分类＋36 卡片）。
    var result = const [DramaSiteCategory('all', '全部')];
    try {
      final vars = await _varsStore.read();
      final myUrl = haikuoCatalogUrl(rule, '', 1, vars: vars);
      final Map<String, dynamic> envelope;
      if (rule.isPagesForm) {
        envelope = await _runScript(
          script: _entryScript('home'),
          myUrl: myUrl,
          page: 1,
          cls: '',
        );
      } else if (rule.findRuleIsSelector) {
        envelope = await _runScript(
          script: '__hkRunDeclarative(${jsonEncode(rule.findRule)}, "catalog")',
          myUrl: myUrl,
          page: 1,
          cls: '',
        );
      } else {
        envelope = await _runScript(
          script: rule.findRule,
          myUrl: myUrl,
          page: 1,
          cls: '',
        );
      }
      final cats = <DramaSiteCategory>[];
      final seen = <String>{};
      for (final raw in _itemsOf(envelope)) {
        if (raw is! Map) continue;
        final cat = _navCategoryOf(raw);
        if (cat != null && seen.add(cat.id)) cats.add(cat);
      }
      if (cats.isNotEmpty) result = cats;
    } catch (_) {
      // 首页脚本跑不通时不拦站：分类面退声明值（没有就「全部」），
      // 列表面照常。
      result = declared.isNotEmpty
          ? declared
          : const [DramaSiteCategory('all', '全部')];
    }
    _harvestedCategories = result;
    return result;
  }

  /// 首页输出里的导航条目 → 壳分类：只认带分段分类地址
  /// （hiker://empty##<分类id>##…）的条目；有型的只认导航型
  /// （scroll_button 等），@rule= 详情入口不算分类。
  DramaSiteCategory? _navCategoryOf(Map item) {
    final url = haikuoItemUrl(item);
    if (url.contains('@rule=')) return null;
    // `$('#...').lazyRule(fn, arg)` 型的分类钮:地址里没有分类 id,
    // 换分类全靠点一下跑函数(putMyVar 改分类 + 刷新)。Jable 这类
    // 小程序的一级分类全是这个形态,以前整条被判成「不是分类入口」,
    // 分类条就只剩一颗「全部」。这里把那次点击的动作存下来,
    // 选分类时原样重放。
    final tap = _lazyTapOf(url);
    if (tap != null) {
      if (_navCardCols.contains(haikuoItemColType(item).trim())) return null;
      final tapName = haikuoItemTitle(
        item,
      ).replaceFirst(RegExp(r'^[\u2713\u2714\u221A]\s*'), '').trim();
      if (tapName.isEmpty) return null;
      final tapId = 'hknav:${_navTapSeq++}';
      _navTaps[tapId] = tap;
      return DramaSiteCategory(tapId, tapName);
    }
    String? cls;
    if (url.startsWith('hiker://empty##')) {
      // hiker://empty##<分类id> / ##<分类id>##<分页>
      final segs = url.split('##');
      if (segs.length < 2) return null;
      cls = segs[1].trim();
    } else if (url.contains('?')) {
      // 链接型的分类入口：hiker://page/xx?cls=yy、hiker://empty?class=yy
      // （规则里写 tid/type/category 的也认）。以前只认 ## 形态，
      // 这类规则的真实分类全被漏掉，分类条只剩一颗「全部」。
      final query = url.substring(url.indexOf('?') + 1);
      for (final pair in query.split('&')) {
        final eq = pair.indexOf('=');
        if (eq <= 0) continue;
        final key = pair.substring(0, eq).trim().toLowerCase();
        if (const {'cls', 'class', 'category', 'type', 'tid'}.contains(key)) {
          cls = pair.substring(eq + 1).trim();
          break;
        }
      }
    }
    if (cls == null) return null;
    cls = Uri.decodeComponent(cls).trim();
    if (cls.isEmpty || cls == 'fypage' || cls == 'fyclass' || cls == 'all') {
      return null;
    }
    final col = haikuoItemColType(item).trim();
    if (_navCardCols.contains(col)) return null;
    final name = haikuoItemTitle(item);
    if (name.isEmpty) return null;
    return DramaSiteCategory(cls, name);
  }

  /// 卡片型列不可能是分类入口(那些是内容格子):黑名单比白名单稳,
  /// 规则里分类按钮的型五花八门(button/text/grid/自定义名),
  /// 白名单会把它们全挡掉。
  static const Set<String> _navCardCols = {
    'movie_1',
    'movie_2',
    'movie_3',
    'movie_4',
    'list',
    'video_1',
    'video_2',
    'pic_1',
    'pic_2',
    'pic_3',
    'grid_1',
    'grid_2',
    'grid_3',
    'long_text',
  };

  /// 从 `<flags>@lazyRule=.js:(function(s){...})("0")` 里取出可重放的代码。
  /// 前缀旗标(`#noLoading####noRecordHistory#`)原样留作 input。
  ({String code, String base})? _lazyTapOf(String url) {
    final idx = url.indexOf('@lazyRule=');
    if (idx <= 0) return null;
    final base = url.substring(0, idx).trim();
    var code = url.substring(idx + '@lazyRule='.length).trim();
    if (code.startsWith('.js:')) code = code.substring(4).trim();
    if (code.startsWith('js:')) code = code.substring(3).trim();
    if (code.isEmpty) return null;
    return (code: code, base: base);
  }

  /// 筛选组（与 XBPQ 客户端同签名，壳网格共用一套筛选行）：
  /// 规则声明了地区/年份/排序哪件就出哪件，壳里跟着规则变；
  /// 每组首项是壳筛选行惯例的「全部」（空值）。
  List<XbpqFilterGroup> filterGroups(String categoryId) {
    List<XbpqFilterOption> withAll(List<XbpqFilterOption> options) => [
      const XbpqFilterOption('全部', ''),
      ...options,
    ];
    return [
      if (rule.areas.isNotEmpty) XbpqFilterGroup('area', withAll(rule.areas)),
      if (rule.years.isNotEmpty) XbpqFilterGroup('year', withAll(rule.years)),
      if (rule.sorts.isNotEmpty) XbpqFilterGroup('sort', withAll(rule.sorts)),
    ];
  }

  /// pages 小程序型的入口页脚本：入口页是模块（写了 $.exports）
  /// 时经 $.require 取对应面方法跑；是纯脚本页时整页直跑。
  String _entryScript(String method) {
    final path = rule.entryPagePath;
    final code = rule.pages[path] ?? '';
    if (code.contains(r'$.exports')) {
      return '(function(){ var m = \$.require(${jsonEncode(path)}); '
          'if (m && typeof m.$method === "function") { m.$method(); } '
          'else { setResult([]); } })()';
    }
    return code;
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) =>
      catalogFiltered(categoryId, page, const {});

  /// 重放一次分类钮点击:跑它的 lazyRule(改 myVar + 刷新),跑完
  /// 变量由 _runScript 写回,后续列表请求就按新分类取。
  /// 翻页时顺手把规则里「页码」形态的变量推到目标页——这类规则
  /// 的分页也是读自己的 myVar,不推的话永远停在第 1 页。
  Future<void> _runCategoryTap(
    ({String code, String base}) tap,
    int page,
  ) async {
    try {
      await _runScript(
        script: '',
        myUrl: tap.base,
        page: page,
        cls: '',
        lazyCode: tap.code,
        lazyInput: tap.base,
        timeoutMs: 20000,
      );
      if (page > 1) {
        final vars = await _varsStore.read();
        var touched = false;
        for (final key in vars.keys.toList()) {
          if (RegExp(r'(^|_)page$').hasMatch(key)) {
            vars[key] = '$page';
            touched = true;
          }
        }
        if (touched) await _varsStore.write(vars);
      }
    } catch (e) {
      debugPrint('海阔分类钮执行失败(${program.name}):$e');
    }
  }

  /// 多页 tab 的列表取数：跑该页自己的脚本，条目仍走同一套映射。
  ///
  /// 页脚本是模块（写了 `$.exports`）时取它的 home/index 方法；是纯
  /// 脚本页就整页直跑。跑不出条目返回空页（不抛，页面显示"暂无内容"
  /// 比一句规则报错友好）。
  Future<DramaSiteCatalogPage> _catalogForPage(
    String pagePath,
    int page,
  ) async {
    final code = rule.pages[pagePath] ?? '';
    if (code.trim().isEmpty) {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    final script = code.contains(r'$.exports')
        ? '(function(){ var m = \$.require(${jsonEncode(pagePath)}); '
              'if (m && typeof m.home === "function") { m.home(); } '
              'else if (m && typeof m.index === "function") { m.index(); } '
              'else if (m && typeof m.onLoad === "function") { m.onLoad(); } '
              'else { setResult([]); } })()'
        : code;
    final envelope = await _runScript(
      script: script,
      myUrl: 'hiker://page/$pagePath',
      page: page,
      cls: '',
    );
    final items = haikuoMapCatalogItems(
      _itemsOf(envelope),
      fromSearch: false,
      declaredClasses: rule.classes,
    );
    return DramaSiteCatalogPage(items: items, hasMore: items.isNotEmpty);
  }

  /// 带筛选的列表：每次选择都把筛选值回灌进规则请求——分段序
  /// MY_URL（##分类##页##排序##地区##年份）、fyarea/fyyear/
  /// fysort 全局与模板代入三路同源（haikuoCatalogUrl＋组装脚本）。
  /// folder 下钻的 @rule 子页：folderId 是条目自带的 @rule 地址，
  /// 求值结果按目录网格映射，而不是进 detail 把作品列表误当单片
  /// 选集（点女优卡「暂无剧集」根因）。分页占位 fypage 在此替换。
  Future<DramaSiteCatalogPage> _catalogRuleSubpage(
    String categoryId,
    int page,
  ) async {
    final ruleIdx = categoryId.indexOf('@rule=');
    final base = categoryId.substring(0, ruleIdx).replaceAll('fypage', '$page');
    var code = categoryId.substring(ruleIdx + '@rule='.length);
    if (code.startsWith('.js:')) code = code.substring(4);
    if (code.startsWith('js:')) code = code.substring(3);
    code = code.replaceAll('＆', '&');
    final looksJs =
        haikuoIsJsScript(code) ||
        code.contains('function') ||
        code.contains('=>') ||
        code.contains('return') ||
        RegExp(r'\$\.\w+\s*\(').hasMatch(code);
    final script = code.contains('&&') && !looksJs
        ? '__hkRunDeclarative(${jsonEncode(code)}, "catalog")'
        : code;
    final envelope = await _runScript(
      script: script,
      myUrl: base,
      page: page,
      cls: '',
      timeoutMs: 45000,
    );
    final items = haikuoMapCatalogItems(
      _itemsOf(envelope),
      fromSearch: false,
      declaredClasses: rule.classes,
    );
    return DramaSiteCatalogPage(items: items, hasMore: items.isNotEmpty);
  }

  Future<DramaSiteCatalogPage> catalogFiltered(
    String categoryId,
    int page,
    Map<String, String> filters,
  ) async {
    if (rule.isHghubx) {
      return const DramaSiteCatalogPage(items: [], hasMore: false);
    }
    if (categoryId.contains('@rule=')) {
      return _catalogRuleSubpage(categoryId, page);
    }
    // 顶部多 tab 的小程序页：`page:<path>` 直接跑那一页自己的脚本，
    // 不套分类取数（那一页有自己的 myUrl 与 exports 方法）。
    if (categoryId.startsWith(_pageTabPrefix)) {
      return _catalogForPage(categoryId.substring(_pageTabPrefix.length), page);
    }
    // 分类钮型分类:没有能拼的地址,先把那次点击跑一遍(规则里是
    // 改 myVar 换分类 + 刷新,刷新在壳里是空实现),再按新的变量
    // 跑列表。这是 Jable 这类小程序唯一的换分类方式。
    final navTap = _navTaps[categoryId];
    if (navTap != null) await _runCategoryTap(navTap, page);
    final cls = categoryId == 'all' || navTap != null ? '' : categoryId;
    final area = filters['area'] ?? '';
    final year = filters['year'] ?? '';
    var sort = filters['sort'] ?? '';
    // 运行时口径：排序有声明时缺省取第一个值。
    // fyAll 规则四行互为备选，排序默认首项会冒充用户点了排序行，
    // 把分类行盖掉；这类规则排序缺省留空（界面显「全部」）。
    if (sort.isEmpty &&
        rule.sorts.isNotEmpty &&
        !rule.url.contains('fyAll')) {
      sort = rule.sorts.first.value;
    }
    final vars = await _varsStore.read();
    final myUrl = haikuoCatalogUrl(
      rule,
      cls,
      page,
      vars: vars,
      area: area,
      year: year,
      sort: sort,
    );
    final Map<String, dynamic> envelope;
    if (rule.isLinkForm) {
      envelope = await _runScript(
        script: '__hkRunLinkPage(${jsonEncode(rule.url)})',
        myUrl: rule.url,
        page: page,
        cls: cls,
        area: area,
        year: year,
        sort: sort,
      );
    } else if (rule.isPagesForm) {
      envelope = await _runScript(
        script: _entryScript('home'),
        myUrl: myUrl,
        page: page,
        cls: cls,
        area: area,
        year: year,
        sort: sort,
      );
    } else if (rule.findRuleIsSelector) {
      envelope = await _runScript(
        script: '__hkRunDeclarative(${jsonEncode(rule.findRule)}, "catalog")',
        myUrl: myUrl,
        page: page,
        cls: cls,
        area: area,
        year: year,
        sort: sort,
      );
    } else {
      envelope = await _runScript(
        script: rule.findRule,
        myUrl: myUrl,
        page: page,
        cls: cls,
        area: area,
        year: year,
        sort: sort,
      );
    }
    final items = haikuoMapCatalogItems(
      _itemsOf(envelope),
      fromSearch: false,
      declaredClasses: rule.classes,
    );
    return DramaSiteCatalogPage(items: items, hasMore: items.isNotEmpty);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    if (rule.isHghubx || rule.isLinkForm) return const [];
    final myUrl = haikuoSearchUrl(rule, query, 1);
    final Map<String, dynamic> envelope;
    if (rule.isPagesForm) {
      envelope = await _runScript(
        script: _entryScript('search'),
        myUrl: myUrl,
        page: 1,
        cls: '',
        keyword: query,
      );
    } else if (haikuoIsJsScript(rule.searchFind)) {
      envelope = await _runScript(
        script: rule.searchFind,
        myUrl: myUrl,
        page: 1,
        cls: '',
        keyword: query,
      );
    } else if (rule.searchFind.isNotEmpty) {
      envelope = await _runScript(
        script: '__hkRunDeclarative(${jsonEncode(rule.searchFind)}, "search")',
        myUrl: myUrl,
        page: 1,
        cls: '',
        keyword: query,
      );
    } else if (rule.findRuleIsSelector) {
      envelope = await _runScript(
        script: '__hkRunDeclarative(${jsonEncode(rule.findRule)}, "search")',
        myUrl: myUrl,
        page: 1,
        cls: '',
        keyword: query,
      );
    } else {
      envelope = await _runScript(
        script: rule.findRule,
        myUrl: myUrl,
        page: 1,
        cls: '',
        keyword: query,
      );
    }
    return haikuoMapCatalogItems(
      _itemsOf(envelope),
      fromSearch: true,
      declaredClasses: rule.classes,
    );
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final cached = _detailCache[seriesId];
    if (cached != null) return cached;
    if (rule.isHghubx) {
      // 壳面统一走原生：详情页照常打开，数据等 HGhubX 运行
      // 宿主批补齐——这一项单独降级，不整站回落。
      throw StateError('这条 HGhubX 规则的详情暂时打不开（运行宿主还没补齐）');
    }
    final fromSearch = seriesId.startsWith('\u0002');
    final detailUrl = fromSearch ? seriesId.substring(1) : seriesId;

    // @rule= 子页条目：地址里自带详情脚本，直接求值。
    final ruleIdx = detailUrl.indexOf('@rule=');
    if (ruleIdx >= 0) {
      final base = detailUrl.substring(0, ruleIdx);
      var code = detailUrl.substring(ruleIdx + '@rule='.length);
      if (code.startsWith('.js:')) code = code.substring(4);
      final envelope = await _runScript(
        script: code,
        myUrl: base,
        page: 1,
        cls: '',
        timeoutMs: 45000,
      );
      final detail = haikuoMapDetailItems(
        _itemsOf(envelope),
        fallbackId: seriesId,
        fallbackTitle: program.name,
        fallbackCover: '',
      );
      _detailCache[seriesId] = detail;
      return detail;
    }
    if (detailUrl.startsWith('hiker://empty')) {
      throw StateError('这条内容没有详情页');
    }

    // link 型：直链条目自身即一集；网页条目进页找媒体直链，
    // 找不到就开详情页给中文说明（单项降级，不整站回落）。
    if (rule.isLinkForm) {
      final DramaSiteDetail detail;
      if (haikuoIsMediaUrl(detailUrl)) {
        detail = DramaSiteDetail(
          id: seriesId,
          title: program.name,
          cover: '',
          episodes: [
            DramaSiteEpisode(
              videoId: detailUrl,
              title: '正片',
              seriesId: seriesId,
            ),
          ],
        );
      } else {
        final envelope = await _runScript(
          script: '__hkRunLinkDetail(${jsonEncode(detailUrl)})',
          myUrl: detailUrl,
          page: 1,
          cls: '',
          timeoutMs: 45000,
        );
        final mapped = haikuoMapDetailItems(
          _itemsOf(envelope),
          fallbackId: seriesId,
          fallbackTitle: program.name,
          fallbackCover: '',
        );
        detail = mapped.episodes.isNotEmpty
            ? mapped
            : DramaSiteDetail(
                id: seriesId,
                title: program.name,
                cover: '',
                synopsis: '这个链接打开的是网页内容，壳里没找到能直接播放的地址。',
                episodes: const [],
              );
      }
      _detailCache[seriesId] = detail;
      return detail;
    }

    // 详情脚本选择：JS 形态优先（搜索来路先看 sdetail），没有
    // JS 候选时用选择器链候选走声明式求值；pages 小程序型走
    // 入口页模块的 detail 面。
    var script = '';
    if (rule.isPagesForm) {
      script = _entryScript('detail');
    } else {
      final candidates = fromSearch
          ? [rule.sdetailFindRule, rule.detailFindRule, rule.findRule]
          : [rule.detailFindRule, rule.sdetailFindRule, rule.findRule];
      for (final c in candidates) {
        if (haikuoIsJsScript(c)) {
          script = c;
          break;
        }
      }
      if (script.isEmpty) {
        for (final c in candidates) {
          final chain = c.trim();
          if (chain.isNotEmpty && chain != '*') {
            script = '__hkRunDeclarative(${jsonEncode(chain)}, "detail")';
            break;
          }
        }
      }
      if (script.isEmpty) {
        // 没有任何详情脚本：用列表脚本以详情地址重跑（运行时
        // 对无二级脚本的规则同此形态），结果按详情形态解读。
        script = rule.findRule;
      }
    }
    final envelope = await _runScript(
      script: script,
      myUrl: detailUrl,
      page: 1,
      cls: '',
      timeoutMs: 45000,
    );
    final detail = haikuoMapDetailItems(
      _itemsOf(envelope),
      fallbackId: seriesId,
      fallbackTitle: program.name,
      fallbackCover: '',
    );
    if (detail.episodes.isEmpty && detail.title == program.name) {
      // 详情脚本跑通但没产出任何详情形态：如实报空，不冒充。
      throw StateError('该规则没有返回详情数据');
    }
    _detailCache[seriesId] = detail;
    return detail;
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final source = await _resolvePlayPayload(episode.videoId, depth: 0);
    return _withDefaultPlayHeaders(source);
  }

  /// 取流兜底请求头（2026-12-06 用户实报「有分类有列表但播不了」）：
  /// 海阔规则站多半是盗链型 CDN，规则没写头时壳里等于裸连，m3u8 直接
  /// 被 403/404——分类和列表都正常，一点播放就死。
  ///
  /// 逐项补齐（2026-12-07 再修）：规则自己给了 Referer 但没给 UA（
  /// `;{Referer@…}` 语法就是这种），旧写法「有头就整块不动」会把 UA
  /// 也放过——部分 CDN 两个都要，仍然 403。现在只补「缺的那一项」，
  /// 规则写了的头一个字节都不改。
  DramaPlaySource _withDefaultPlayHeaders(DramaPlaySource source) {
    if (!RegExp(r'^https?://').hasMatch(source.url)) return source;
    final headers = <String, String>{...source.headers};
    final lowerKeys = {for (final key in headers.keys) key.toLowerCase()};
    var changed = false;
    if (!lowerKeys.contains('user-agent')) {
      headers['User-Agent'] = rule.ua.isNotEmpty
          ? rule.ua
          : defaultHaikuoPlayUa;
      changed = true;
    }
    if (!lowerKeys.contains('referer')) {
      final referer = _siteOrigin();
      if (referer.isNotEmpty) {
        headers['Referer'] = referer;
        changed = true;
      }
    }
    if (!changed) return source;
    return DramaPlaySource(
      url: source.url,
      keyHex: source.keyHex,
      variants: source.variants,
      headers: headers,
      subs: source.subs,
      originalUrl: source.originalUrl,
      forceMpv: source.forceMpv,
    );
  }

  /// 规则自报的站点源（host / url / 入口页）取 scheme://host/，都给不出
  /// 来时返回空串（就不带 referer，只带 UA）。
  String _siteOrigin() {
    for (final candidate in [
      program.host,
      program.url,
      rule.url,
      // 规则自报的图标与搜索地址：MissAV 这类自定义规则 url 是
      // `hiker://empty##fyclass##fypage` 模板、host 为空，站点主域只
      // 出现在 icon / search_url 里。取流兜底非要站点 referer 不可
      // （surrit 这类盗链 CDN 裸取一律 403），所以这两处也要认。
      program.icon,
      rule.searchUrl,
    ]) {
      final origin = _haikuoOriginOf(candidate);
      if (origin.isNotEmpty) return origin;
    }
    return '';
  }

  Future<DramaPlaySource> _resolvePlayPayload(
    String payload, {
    required int depth,
  }) async {
    var raw = payload.trim();
    if (raw.isEmpty) throw StateError('该集没有播放地址');

    // 海阔官方链接尾部头语法：`地址;{Referer@页面地址}`（多对用 && 连）。
    // 官方 App 播放器按这段带头取流；壳里以前把整串当地址，播放器拿着
    // 带花括号的「地址」必然取不到——MissAV v2 这类规则正是靠它带
    // Referer 过 surrit 的来源校验（官方 App 能播、壳里播不了）。
    final suffix = splitHaikuoPlayHeaderSuffix(raw);
    raw = suffix.url;

    // @headers={...} 段：抽出请求头并从地址里摘掉。
    var headers = <String, String>{...suffix.headers};
    final headersIdx = raw.indexOf('@headers=');
    if (headersIdx >= 0) {
      final jsonStart = raw.indexOf('{', headersIdx);
      if (jsonStart > 0) {
        var depthBraces = 0;
        var end = -1;
        for (var i = jsonStart; i < raw.length; i++) {
          if (raw[i] == '{') depthBraces++;
          if (raw[i] == '}') {
            depthBraces--;
            if (depthBraces == 0) {
              end = i;
              break;
            }
          }
        }
        if (end > jsonStart) {
          try {
            final decoded = jsonDecode(raw.substring(jsonStart, end + 1));
            if (decoded is Map) {
              headers = {
                for (final e in decoded.entries) '${e.key}': '${e.value}',
              };
            }
          } catch (_) {}
          raw = (raw.substring(0, headersIdx) + raw.substring(end + 1)).trim();
        }
      }
    }

    if (raw.startsWith('toast://')) {
      final message = raw.substring('toast://'.length).trim();
      throw StateError(message.isEmpty ? '解析失败' : message);
    }

    final playJson = haikuoParsePlayJson(raw);
    if (playJson != null) return _playSourceFromJson(playJson, headers);

    final lazyIdx = raw.indexOf('@lazyRule=');
    if (lazyIdx >= 0) {
      if (depth >= 2) throw StateError('解析跳转太深，放弃');
      final base = raw.substring(0, lazyIdx);
      var code = raw
          .substring(lazyIdx + '@lazyRule='.length)
          .replaceAll('＆', '&');
      if (code.startsWith('.js:')) code = code.substring(4);
      if (code.startsWith('js:')) code = code.substring(3);
      if (RegExp(r'^https?://').hasMatch(code)) {
        return DramaPlaySource(url: code, headers: headers);
      }
      // 选择器链与 JS 的分界：链是 $.选择器&&$.选择器 的纯
      // 选择器拼接（无函数调用、无语句）；带 $.方法( 调用、
      // function/return/分号的一律是 JS，交给求值。早期口径把
      // 「含 $.」当 JS 证据，$.a&&$.b 这种纯链会被误放行。
      final looksJs =
          code.startsWith('(') ||
          code.contains('function') ||
          code.contains('=>') ||
          code.contains('return') ||
          code.contains(';') ||
          RegExp(r'\$\.\w+\s*\(').hasMatch(code);
      if (code.contains('&&') && !looksJs) {
        throw StateError('该集是选择器解析，壳内暂不支持');
      }
      final vars = await _varsStore.read();
      final assembled = buildHaikuoEvalScript(
        cryptoFactorySource: _cryptoFactorySource,
        vars: vars,
        myUrl: base,
        page: 1,
        cls: '',
        rule: rule.raw,
        ua: rule.ua,
        preRule: rule.preRule,
        lazyCode: code,
        lazyInput: base,
        pages: rule.pages,
      );
      dynamic result;
      try {
        result = await _evalFn(assembled, timeoutMs: 45000);
      } catch (e) {
        debugPrint('海阔 lazy 解析失败（${program.name}）：$e');
        throw StateError('播放解析失败，请稍后重试');
      }
      if (result is! Map) throw StateError('播放解析没有返回结果');
      final envelope = {for (final e in result.entries) '${e.key}': e.value};
      final newVars = envelope['vars'];
      if (newVars is Map) {
        await _varsStore.write({
          for (final e in newVars.entries) '${e.key}': e.value,
        });
      }
      final lazy = envelope['lazy'];
      if (lazy is Map) {
        final urls = lazy['urls'];
        if (urls is List && urls.isNotEmpty) {
          return _playSourceFromJson({
            for (final e in lazy.entries) '${e.key}': e.value,
          }, headers);
        }
        throw StateError('播放解析没有返回地址');
      }
      if (lazy is String && lazy.trim().isNotEmpty) {
        final next = await _resolvePlayPayload(lazy, depth: depth + 1);
        if (headers.isEmpty) return next;
        return DramaPlaySource(
          url: next.url,
          headers: {...headers, ...next.headers},
          variants: next.variants,
          subs: next.subs,
        );
      }
      throw StateError('播放解析没有返回地址');
    }

    if (raw.startsWith('hiker://lazy#')) {
      // 一期 WebView 内存 lazyMap 的产物：离开运行页无从解析。
      throw StateError('该集链接只在规则原页面里有效');
    }
    // 页面旗标（`#isVideo=true#`、`#immersiveTheme#`、`#m3u8#` 等）只是
    // 渲染提示，不属于地址本身。原样交给播放器会把直链读坏（取流层
    // 按整串做 URL，`#` 之后被当锚点丢掉时签名 query 也跟着错位），
    // 更会把「视频页」判成未知协议。Jable 这类小程序的选集正是
    // `https://…/x.m3u8#isVideo=true#` 与 `video://<播放页>` 两种形态。
    final flagSplit = haikuoSplitPageFlags(raw);
    if (flagSplit.url != raw) {
      raw = flagSplit.url;
      if (raw.isEmpty) throw StateError('该集没有播放地址');
    }

    // TVBox 内部协议：`video://` 只表示「后面这是视频页/直链」。
    // 剥掉前缀接着按地址走：直链直接播，视频页进下面的二次解析。
    if (raw.startsWith('video://')) {
      final inner = raw.substring('video://'.length).trim();
      if (inner.isEmpty) throw StateError('该集没有播放地址');
      if (depth >= 2) throw StateError('解析跳转太深，放弃');
      return _resolvePlayPayload(inner, depth: depth + 1);
    }

    if (haikuoIsMediaUrl(raw)) {
      return DramaPlaySource(url: raw, headers: headers);
    }
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      // 播放页二次解析（同病自查批移交）：选集给的是播放页
      // 网址时进页抓真地址（MacCMS 的 player_aaaa / 页内直链），
      // 杏色吧类规则靠这一环才播得了；抓不到才如实报空。
      if (depth >= 2) throw StateError('解析跳转太深，放弃');
      final envelope = await _runScript(
        script: headers.isEmpty
            ? '__hkResolvePlayPage(${jsonEncode(raw)})'
            : '__hkResolvePlayPage(${jsonEncode(raw)}, ${jsonEncode(headers)})',
        myUrl: raw,
        page: 1,
        cls: '',
        timeoutMs: 45000,
      );
      for (final item in _itemsOf(envelope)) {
        if (item is! Map) continue;
        final found = haikuoItemUrl(item);
        if (found.isEmpty || found == raw) continue;
        final next = await _resolvePlayPayload(found, depth: depth + 1);
        if (headers.isEmpty) return next;
        return DramaPlaySource(
          url: next.url,
          headers: {...headers, ...next.headers},
          variants: next.variants,
          subs: next.subs,
        );
      }
      throw StateError('该集的播放页里没找到能播的地址');
    }
    throw StateError('该集链接无法解析播放');
  }

  DramaPlaySource _playSourceFromJson(
    Map<String, dynamic> json,
    Map<String, String> fallbackHeaders,
  ) {
    final urls = [
      for (final u in (json['urls'] as List)) '$u',
    ].where((u) => u.isNotEmpty).toList();
    if (urls.isEmpty) throw StateError('播放数据里没有地址');
    final names = json['names'];
    final headers = <String, String>{...fallbackHeaders};
    final rawHeaders = json['headers'];
    if (rawHeaders is Map) {
      for (final e in rawHeaders.entries) {
        headers['${e.key}'] = '${e.value}';
      }
    }
    return DramaPlaySource(
      url: urls.first,
      headers: headers,
      variants: [
        for (var i = 1; i < urls.length; i++)
          DramaPlayVariant(
            name: names is List && i < names.length && '${names[i]}'.isNotEmpty
                ? '${names[i]}'
                : '线路${i + 1}',
            url: urls[i],
          ),
      ],
    );
  }
}

/// 按 programId 建客户端的共享变量仓缓存：clientFor 每次调用都
/// 新建客户端，变量仓必须按规则共享，否则 getVar/storage0 跨
/// 调用即丢。
final Map<String, HaikuoVarsStore> _haikuoVarsStores = {};

/// 工厂：按 programId 从仓库取程序建客户端。三期零回落：
/// 不再过形态探针——任何形态都出客户端、走壳原生面；经典
/// 规则回 [HaikuoSiteContentClient]，HGhubX 规则回
/// [HghubxSiteContentClient]，同为 [DramaSiteContentClient]；
/// 只有仓库里没有这个程序、或规则数据读不出来时回 null。
Future<DramaSiteContentClient?> haikuoClientForProgramId(
  String programId, {
  required HaikuoStore store,
  HaikuoEvalFn? evalFn,
}) async {
  final programs = await store.list();
  HaikuoProgram? program;
  for (final p in programs) {
    if (p.id == programId) {
      program = p;
      break;
    }
  }
  if (program == null) return null;

  var varsStore = _haikuoVarsStores[program.id];
  if (varsStore == null) {
    File? varsFile;
    try {
      final root = await store.root;
      varsFile = File('${root.path}/site_vars/${program.id}.json');
    } catch (_) {
      varsFile = null;
    }
    varsStore = HaikuoVarsStore(file: varsFile);
    _haikuoVarsStores[program.id] = varsStore;
  }
  if (program.ruleType == 'hghubX') {
    final manifest = HghubxManifest.tryParse(program);
    if (manifest == null) return null;
    return HghubxSiteContentClient(
      program: program,
      manifest: manifest,
      evalFn: evalFn,
      varsStore: varsStore,
    );
  }
  final rule = HaikuoRuleData.tryParse(program);
  if (rule == null) return null;
  return HaikuoSiteContentClient(
    program: program,
    rule: rule,
    evalFn: evalFn,
    varsStore: varsStore,
  );
}

/// 剥海阔官方播放地址的尾部请求头：`地址;{Referer@页面地址&&User-Agent@x}`。
///
/// 官方 App（海阔 5.x）和社区规则库把这套当标准语法用，播放器按这里
/// 的头取流（MissAV v2 就是回 `m3u8;{Referer@详情页}`）。壳里前端运行
/// 页早有同款实现（haikuo_runtime_html.dart 的 extractPlayHeaderSuffix），
/// 但影视区走的壳内站点客户端没有——整串被当地址，播放器直接取不到。
/// 口径与运行页一致：只认最尾部一段花括号、成对用 `&&` 分隔、值里的
/// `；；` 还原成分号；解析不出键值就原样返回。
({String url, Map<String, String> headers}) splitHaikuoPlayHeaderSuffix(
  String text,
) {
  final match = RegExp(r';\{([^{}]*)\}\s*$').firstMatch(text);
  if (match == null) return (url: text, headers: const {});
  final headers = <String, String>{};
  for (final pair in match.group(1)!.split('&&')) {
    final at = pair.indexOf('@');
    if (at <= 0) continue;
    final key = pair.substring(0, at).trim();
    final value = pair.substring(at + 1).replaceAll('；；', ';');
    if (key.isEmpty || value.isEmpty) continue;
    headers[key] = value;
  }
  if (headers.isEmpty) return (url: text, headers: const {});
  return (url: text.substring(0, match.start), headers: headers);
}

/// 从规则里的地址推导站点 origin（`scheme://host/`），推导不出回空串。
///
/// 2026-12-06 修：绝大多数规则（备份库里 2431/2943 条）地址是
/// `hiker://empty##https://站点/…` 这种虚拟页前缀。旧实现直接
/// `Uri.tryParse` 拿到的是 `hiker` 协议 + `empty` 主机，于是给播放器
/// 补出来的 Referer 是 `hiker://empty/`——一个不存在的地址，盗链 CDN
/// 见到直接 403。表现就是「分类和列表都正常，一点播放就死」。
/// 这里只认真正的 http(s)：`##` 后面嵌着的真地址优先，裸域名补 https。
final RegExp _haikuoHttpInText = RegExp(r'''https?://[^\\s#'"]+''');

String _haikuoOriginOf(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return '';
  if (!text.contains('://') &&
      RegExp(
        r'^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}(:\d+)?(/|$)',
      ).hasMatch(text)) {
    text = 'https://$text';
  }
  if (text.startsWith('hiker://') ||
      text.startsWith('pics://') ||
      text.startsWith('video://')) {
    final embedded = _haikuoHttpInText.firstMatch(text);
    if (embedded == null) return '';
    text = embedded.group(0)!;
  }
  final uri = Uri.tryParse(text);
  if (uri == null) return '';
  if (uri.scheme != 'http' && uri.scheme != 'https') return '';
  if (uri.host.isEmpty) return '';
  return '${uri.scheme}://${uri.host}/';
}
