/// JavBus 网页资料路（2026-12-12 详情信息卡定根补）：
/// 详情补全的元数据此前只有 JavDB 接口（内置账号已封）/
/// 本地库/JavLibrary（盾挡）三路，全空时信息卡只剩番号
/// 一行。JavBus 详情页按番号直达、信息块齐全（发行日期/
/// 长度/导演/制作商/发行商/系列/类别/演员），补作网页
/// 兜底路，只填空位。解析纯函数，繁简标签都认；取不到
/// 回空不编造。真网版式待真机验。
library;

import 'actress_onewk_web.dart' show OnewkFetch;
import 'actress_stills_web_sources.dart' show javbusBaseUrl, javbusStillsOf;
import 'javdb_api.dart' show javdbHtmlUnescape;

class JavbusInfo {
  const JavbusInfo({
    this.cover = '',
    this.releaseDate = '',
    this.durationText = '',
    this.director = '',
    this.maker = '',
    this.publisher = '',
    this.series = '',
    this.genres = const <String>[],
    this.cast = const <String>[],
    this.stills = const <String>[],
  });

  final String cover;
  final String releaseDate;
  final String durationText;
  final String director;
  final String maker;
  final String publisher;
  final String series;
  final List<String> genres;
  final List<String> cast;
  final List<String> stills;

  bool get isEmpty =>
      cover.isEmpty &&
      releaseDate.isEmpty &&
      durationText.isEmpty &&
      director.isEmpty &&
      maker.isEmpty &&
      publisher.isEmpty &&
      series.isEmpty &&
      genres.isEmpty &&
      cast.isEmpty &&
      stills.isEmpty;
}

String _stripTags(String html) => javdbHtmlUnescape(
      html.replaceAll(RegExp(r'<[^>]+>'), ' '),
    ).replaceAll(RegExp(r'\s+'), ' ').trim();

/// 信息块单字段：`<span class="header">發行日期:</span> 值`
/// 形态，值取到下一个标签/段落结束；值里有链接时取链接文。
String _fieldOf(String html, List<String> labels) {
  for (final label in labels) {
    final pattern = RegExp(
      '${RegExp.escape(label)}\\s*[:：]\\s*(?:</span>)?\\s*([^<]+)',
      caseSensitive: false,
    );
    final match = pattern.firstMatch(html);
    if (match != null) {
      final value = _stripTags(match.group(1)!);
      if (value.isNotEmpty) return value;
    }
    // 值是链接形态：标签后第一个 <a>…</a> 的文案。
    final linkPattern = RegExp(
      '${RegExp.escape(label)}\\s*[:：]\\s*(?:</span>)?\\s*<a[^>]*>([^<]+)</a>',
      caseSensitive: false,
    );
    final linkMatch = linkPattern.firstMatch(html);
    if (linkMatch != null) {
      final value = _stripTags(linkMatch.group(1)!);
      if (value.isNotEmpty) return value;
    }
  }
  return '';
}

/// 链接组字段（类别）：只认信息块表头形态「類別:」后到
/// 段落结束之间的 /genre/ 链接文案，去重保序。裸找「類別」
/// 会先撞上 JavBus 顶部导航的「有碼類別/無碼類別…字幕…
/// 首頁」整排菜单（查不到番号回首页时国产作品详情类别全
/// 变导航、还带字幕——2026-12-21 用户截图定根），表头冒号
/// + genre 链接两道尺把导航挡在外面。
List<String> _linkGroupOf(String html, List<String> labels) {
  for (final label in labels) {
    final header = RegExp(
      '${RegExp.escape(label)}\\s*[:：]',
    ).firstMatch(html);
    if (header == null) continue;
    var section = html.substring(header.end);
    final end = section.indexOf('</p>');
    if (end > 0) section = section.substring(0, end);
    final values = <String>[];
    final seen = <String>{};
    for (final m in RegExp(
      r'<a[^>]+href="[^"]*/genre/[^"]*"[^>]*>([^<]+)</a>',
    ).allMatches(section)) {
      final value = _stripTags(m.group(1)!);
      if (value.isNotEmpty && seen.add(value)) values.add(value);
    }
    if (values.isNotEmpty) return values;
  }
  return const [];
}

/// JavBus 顶部导航菜单词（查不到番号回首页时曾被整排当
/// 类别落盘覆盖层）。单看「歐美/高清/字幕」可能是真类别，
/// 只在整排导航形态（带「首頁/首页」且含导航专属词）出现
/// 时整组剔除，真类别不动。
const _javbusNavTags = <String>{
  '有碼類別', '有码类别', '無碼類別', '无码类别',
  '有碼女優', '有码女优', '無碼女優', '无码女优',
  '歐美', '欧美', '高清', '字幕',
  'English', '日本語', '한국의', '中文', '首頁', '首页',
};

/// 库里混进的脏标签（2026-12-21 用户问标签标记了吗实查）：
/// 原 db 标签本身有标记（tags 表 + videos.tags 行内列，
/// 详情类别行与标签筛选都在用），但混有日期码
/// （061224-001）、时长（2:24:34）、纯长数字、容量/分钟
/// 这类不是类别的标记，显示与筛选前剔掉；3P/4K/69
/// 这类真类别不误杀。
bool isDirtyActressTag(String tag) {
  final value = tag.trim();
  if (value.isEmpty) return true;
  if (RegExp(r'^\d{6}[-_]\d+$').hasMatch(value)) return true;
  if (RegExp(r'^\d{1,2}:\d{2}(:\d{2})?$').hasMatch(value)) return true;
  if (RegExp(r'^\d{5,}$').hasMatch(value)) return true;
  if (RegExp(
    r'^\d+(\.\d+)?\s*(分钟|分|秒|MB|GB|KB)$',
    caseSensitive: false,
  ).hasMatch(value)) {
    return true;
  }
  return false;
}

/// 详情标签清洗：已落盘的导航污染标签与脏标签显示前
/// 剔掉（国产作品不再冒出字幕等导航词），其余标签
/// 原样保序去重。
List<String> cleanActressDetailTags(Iterable<String> tags) {
  final list = [for (final tag in tags) tag.trim()]
    ..removeWhere(isDirtyActressTag);
  final polluted =
      (list.contains('首頁') || list.contains('首页')) &&
      list.any(
        (tag) =>
            tag == '有碼類別' ||
            tag == '有码类别' ||
            tag == '無碼類別' ||
            tag == '无码类别',
      );
  final seen = <String>{};
  return [
    for (final tag in list)
      if ((!polluted || !_javbusNavTags.contains(tag)) && seen.add(tag)) tag,
  ];
}

/// 8k 影库无番号作品的内部编号（8k-数字）：不是真番号，
/// 不走 JavDB/JavBus/磁力网页补全（查不到回首页导航污染
/// 类别，国产作品更不该补出字幕类别）。
bool isInternal8kCode(String code) =>
    RegExp(r'^8k-\d+$', caseSensitive: false).hasMatch(code.trim());

/// 演员：JavBus 版式演员链接在「演員」标签的下一段
/// （/star/ 链接），取标签后一段范围内的 star 链接文案。
List<String> _castOf(String html) {
  for (final label in const ['演員', '演员', '出演者']) {
    final at = html.indexOf(label);
    if (at < 0) continue;
    var section = html.substring(at + label.length);
    if (section.length > 3000) section = section.substring(0, 3000);
    final values = <String>[];
    final seen = <String>{};
    for (final m in RegExp(
      r'<a[^>]+href="[^"]*/star/[^"]*"[^>]*>([^<]+)</a>',
    ).allMatches(section)) {
      final value = _stripTags(m.group(1)!);
      if (value.isNotEmpty && seen.add(value)) values.add(value);
    }
    if (values.isNotEmpty) return values;
  }
  return const [];
}

/// JavBus 详情页资料解析（纯函数）。查不到番号时 JavBus 回
/// 首页/导航页：没有識別碼信息块就不是详情页，整份回空，
/// 不拿导航菜单编类别/演员。
JavbusInfo javbusInfoOf(String html, {String cover = ''}) {
  if (!RegExp(r'(識別碼|识别码|品番)\s*[:：]').hasMatch(html)) {
    return const JavbusInfo();
  }
  var coverUrl = '';
  final big = RegExp(
    r'''<a[^>]+class="[^"]*bigImage[^"]*"[^>]+href\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  ).firstMatch(html);
  if (big != null) {
    final raw = javdbHtmlUnescape(big.group(1)!.trim());
    coverUrl = raw.startsWith('http')
        ? raw
        : '$javbusBaseUrl${raw.startsWith('/') ? '' : '/'}$raw';
  }
  final durationRaw = _fieldOf(html, const ['長度', '长度']);
  final minutes = RegExp(r'(\d+)').firstMatch(durationRaw)?.group(1);
  return JavbusInfo(
    cover: coverUrl,
    releaseDate: _fieldOf(html, const ['發行日期', '发行日期', '発売日']),
    durationText: minutes == null ? '' : '$minutes 分钟',
    director: _fieldOf(html, const ['導演', '导演']),
    maker: _fieldOf(html, const ['製作商', '制作商', 'メーカー']),
    publisher: _fieldOf(html, const ['發行商', '发行商', 'レーベル']),
    series: _fieldOf(html, const ['系列', 'シリーズ']),
    genres: _linkGroupOf(html, const ['類別', '类别', 'ジャンル']),
    cast: _castOf(html),
    stills: javbusStillsOf(html, cover: cover.isNotEmpty ? cover : coverUrl),
  );
}

Future<JavbusInfo> javbusInfoForCode(
  OnewkFetch fetch,
  String code, {
  String cover = '',
}) async {
  final html = await fetch(
    '$javbusBaseUrl/${Uri.encodeComponent(code.trim().toUpperCase())}',
  );
  if (html.isEmpty) return const JavbusInfo();
  return javbusInfoOf(html, cover: cover);
}
