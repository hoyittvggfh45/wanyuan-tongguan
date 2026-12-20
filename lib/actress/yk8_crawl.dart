import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

import 'actress_models.dart';
import 'whos_crawl_settings.dart';
import 'whos_library_builder.dart';

/// 8k影库壳内爬取（用户 2026-12-20 令）：照 whos 一键爬取
/// 口径进同一爬虫窗口——设置勾选范围、上下两区日志进度、
/// 最小化后台爬、单库固定名累积合并、保存路径可设、失败页
/// 不写完成标记断点续爬。逻辑按服务端 crawl.py 规格自写
/// （~/workspace/8kyingku_crawl_20261220/REPORT.md），数据
/// 两条线不互相覆盖：壳内自有库 [WhosSavePath.ykDbFileName]，
/// 不碰 whos女优库.db、不碰服务端 yk.sql。
///
/// 合并口径（用户 2026-12-20 追加令）：按导入女优库现行
/// 表结构字段对键合并——相同番号合并同一作品、女优按名字
/// 关联、片商关联、分类打标签、播放链接作新增解析线路
/// （video_play_urls play_from='8k影库'，同址不重复挂）。
/// 写入走临时库：复制现行库到 .merge-tmp 在独立连接上合并，
/// 成功后原子切换、原库留 .bak 可回退；读取全程读原库不
/// 锁死不闪空，中途被杀原库完好，不直接改导入原文件。

/// 不能爬的分类入口剔除词（crawl.py BAD_KEYWORDS 原样）：
/// 未成年指向/偷拍/外流/黑料/换脸/人兽/强奸等，壳里必须
/// 剔除、用户勾不到——分类清单只列能爬的，剔除的连入口
/// 都不进设置面，爬取阶段也硬跳过。
const yk8BadKeywords = <String>[
  '女童',
  '童妓',
  '少女',
  '萝莉',
  '学生',
  '校园',
  '童颜',
  '禁漫',
  '偷拍',
  '盗摄',
  '泄密',
  '外流',
  '网曝',
  '黑料',
  '吃瓜',
  '裸贷',
  '暗网',
  'x档案',
  '缅北',
  '探花',
  '私拍',
  '裸聊',
  '换脸',
  '人兽',
  '强奸',
  '迷奸',
  '特殊资源',
  '热点专题',
  '热门大瓜',
  '福利姬',
  '抖阴',
  '主播',
  '网红',
  '直播',
  '大秀',
  '自拍',
  '流出',
  '嫖娼',
  '酒店',
  '足浴',
  '狼友',
  '玉兔',
  '杏吧资源',
  '大奶资源',
  '顶级资源',
  '精品资源',
  '随机推荐',
  '最近加精',
  '收藏最多',
  '本月最热',
  '最近更新',
  '热门视频',
  '大众精品',
  '撸管必看',
  '颜值正义',
  'UU3000',
  '4K高清',
  '变态',
];

bool yk8CategoryExcluded(String name) =>
    yk8BadKeywords.any((bad) => name.contains(bad));

/// 8k 入口种子（用户给的地址）：域名是动态子域名形态，
/// 只作首次种子——每次爬取先取首页解析 canonical/站内
/// 8kyingku*.buzz 链接重定当前域名并落盘，失效自动重解析，
/// 不把子域名写死在爬取路径里。
const yk8SeedBaseUrl = 'https://8kyingku8218725.buzz';

String yk8NormCategoryName(String name) =>
    _unescape(name).replaceAll(RegExp(r'\s+'), '').trim();

String _unescape(String text) => text
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&nbsp;', ' ');

/// 番号提取（crawl.py extract_code 口径）。
String yk8ExtractCode(String title) {
  var m = RegExp(
    r'\b(FC2(?:PPV)?)[- ]?(\d{5,7})\b',
    caseSensitive: false,
  ).firstMatch(title);
  if (m != null) return 'FC2PPV-${m.group(2)}';
  m = RegExp(r'\b(\d{6})[_-](\d{3})\b').firstMatch(title);
  if (m != null) return '${m.group(1)}_${m.group(2)}';
  m = RegExp(
    r'(?<![A-Za-z0-9])([A-Za-z]{2,10})-?(\d{2,5})(?![0-9])',
  ).firstMatch(title);
  if (m != null) return '${m.group(1)!.toUpperCase()}-${m.group(2)}';
  return '';
}

/// 女优简介解析（crawl.py parse_intro 口径）：生日/身高/
/// 三围/罩杯/出道年/日文名，解析不到留空不编造。
({
  String jp,
  String birth,
  String height,
  String measurements,
  String cup,
  String debutYear,
})
yk8ParseIntro(String intro) {
  var birth = '', height = '', meas = '', cup = '', debut = '', jp = '';
  var m = RegExp(r'(\d{4})年(\d{1,2})月(\d{1,2})日').firstMatch(intro);
  if (m != null) {
    birth =
        '${m.group(1)}-${m.group(2)!.padLeft(2, '0')}-${m.group(3)!.padLeft(2, '0')}';
  }
  m = RegExp(r'身高\s*(\d{3})\s*(?:厘米|cm|CM)').firstMatch(intro);
  if (m != null) height = m.group(1)!;
  m = RegExp(
    r'B\s*(\d{2,3})\s*[-－—]\s*W\s*(\d{2,3})\s*[-－—]\s*H\s*(\d{2,3})',
  ).firstMatch(intro);
  if (m != null) meas = 'B${m.group(1)}-W${m.group(2)}-H${m.group(3)}';
  m = RegExp(r'([A-Z])\s*罩杯').firstMatch(intro);
  if (m != null) cup = m.group(1)!;
  m = RegExp(
    r'(\d{4})年[^。]{0,20}(?:出道|开始[^。]{0,10}生涯|踏入|正式出道)',
  ).firstMatch(intro);
  if (m != null) debut = m.group(1)!;
  m = RegExp(r'日语[：:]\s*([^，,）)]+)').firstMatch(intro);
  if (m != null) jp = m.group(1)!.trim();
  return (
    jp: jp,
    birth: birth,
    height: height,
    measurements: meas,
    cup: cup,
    debutYear: debut,
  );
}

class Yk8Actress {
  const Yk8Actress({
    required this.id,
    required this.name,
    this.avatar = '',
    this.intro = '',
    this.jpName = '',
    this.birth = '',
    this.height = '',
    this.measurements = '',
    this.cup = '',
    this.debutYear = '',
    this.workCount = 0,
  });
  final int id;
  final String name;
  final String avatar;
  final String intro;
  final String jpName;
  final String birth;
  final String height;
  final String measurements;
  final String cup;
  final String debutYear;
  final int workCount;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'avatar': avatar,
    'intro': intro,
    'jp': jpName,
    'birth': birth,
    'height': height,
    'measurements': measurements,
    'cup': cup,
    'debut': debutYear,
    'works': workCount,
  };
  static Yk8Actress fromJson(Map<String, Object?> j) => Yk8Actress(
    id: (j['id'] as num?)?.toInt() ?? 0,
    name: '${j['name'] ?? ''}',
    avatar: '${j['avatar'] ?? ''}',
    intro: '${j['intro'] ?? ''}',
    jpName: '${j['jp'] ?? ''}',
    birth: '${j['birth'] ?? ''}',
    height: '${j['height'] ?? ''}',
    measurements: '${j['measurements'] ?? ''}',
    cup: '${j['cup'] ?? ''}',
    debutYear: '${j['debut'] ?? ''}',
    workCount: (j['works'] as num?)?.toInt() ?? 0,
  );
}

class Yk8Studio {
  const Yk8Studio({
    required this.id,
    required this.name,
    this.logo = '',
    this.workCount = 0,
  });
  final int id;
  final String name;
  final String logo;
  final int workCount;
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'logo': logo,
    'works': workCount,
  };
  static Yk8Studio fromJson(Map<String, Object?> j) => Yk8Studio(
    id: (j['id'] as num?)?.toInt() ?? 0,
    name: '${j['name'] ?? ''}',
    logo: '${j['logo'] ?? ''}',
    workCount: (j['works'] as num?)?.toInt() ?? 0,
  );
}

class Yk8Category {
  const Yk8Category({required this.typeId, required this.name});
  final int typeId;
  final String name;
  bool get excluded => yk8CategoryExcluded(name);
  Map<String, Object?> toJson() => {'typeId': typeId, 'name': name};
  static Yk8Category fromJson(Map<String, Object?> j) => Yk8Category(
    typeId: (j['typeId'] as num?)?.toInt() ?? 0,
    name: '${j['name'] ?? ''}',
  );
}

/// 一部作品的暂存事实：vid 去重、分类打标签、播放链接
/// vid+url 去重（合并时再按番号对键进导入库字段）。
class Yk8Work {
  Yk8Work({
    required this.vid,
    this.code = '',
    this.title = '',
    this.cover = '',
    this.category = '',
    this.date = '',
    Set<String>? actressNames,
    Set<String>? studioNames,
    Set<String>? tags,
    Set<String>? playUrls,
    this.detailDone = false,
  }) : actressNames = actressNames ?? {},
       studioNames = studioNames ?? {},
       tags = tags ?? {},
       playUrls = playUrls ?? {};
  final int vid;
  String code;
  String title;
  String cover;
  String category;
  String date;
  final Set<String> actressNames;
  final Set<String> studioNames;
  final Set<String> tags;
  final Set<String> playUrls;
  bool detailDone;

  /// 对键键：有番号按番号（相同番号合并），无番号按 vid
  /// 兜底不与别人串。
  String get mergeKey => code.isNotEmpty ? code : 'yk8:$vid';

  Map<String, Object?> toJson() => {
    'vid': vid,
    'code': code,
    'title': title,
    'cover': cover,
    'category': category,
    'date': date,
    'actresses': actressNames.toList(),
    'studios': studioNames.toList(),
    'tags': tags.toList(),
    'playUrls': playUrls.toList(),
    'detailDone': detailDone,
  };
  static Yk8Work fromJson(Map<String, Object?> j) => Yk8Work(
    vid: (j['vid'] as num?)?.toInt() ?? 0,
    code: '${j['code'] ?? ''}',
    title: '${j['title'] ?? ''}',
    cover: '${j['cover'] ?? ''}',
    category: '${j['category'] ?? ''}',
    date: '${j['date'] ?? ''}',
    actressNames: {for (final e in (j['actresses'] as List? ?? [])) '$e'},
    studioNames: {for (final e in (j['studios'] as List? ?? [])) '$e'},
    tags: {for (final e in (j['tags'] as List? ?? [])) '$e'},
    playUrls: {for (final e in (j['playUrls'] as List? ?? [])) '$e'},
    detailDone: j['detailDone'] == true,
  );
}

final _cardRe = RegExp(
  r'<a href="/type/(actor|studio)/(\d+)\.html"[^>]*title="([^"]*)"><img src="([^"]*)" alt="([^"]*)"',
  dotAll: true,
);
final _countRe = RegExp(r'作品数[:：]\s*(\d+)');

/// 女优索引页（actor.html 单页全量卡）。
List<Yk8Actress> yk8ParseActressIndex(String html) {
  final counts = _countRe.allMatches(html).toList();
  final seen = <int, Yk8Actress>{};
  var i = 0;
  for (final m in _cardRe.allMatches(html)) {
    final index = i++;
    if (m.group(1) != 'actor') continue;
    final id = int.parse(m.group(2)!);
    if (seen.containsKey(id)) continue;
    final intro = _unescape(m.group(5)!);
    final p = yk8ParseIntro(intro);
    seen[id] = Yk8Actress(
      id: id,
      name: _unescape(m.group(3)!),
      avatar: m.group(4)!,
      intro: intro,
      jpName: p.jp,
      birth: p.birth,
      height: p.height,
      measurements: p.measurements,
      cup: p.cup,
      debutYear: p.debutYear,
      workCount: index < counts.length ? int.parse(counts[index].group(1)!) : 0,
    );
  }
  return seen.values.toList();
}

/// 片商索引页（studio.html，卡去重）。
List<Yk8Studio> yk8ParseStudioIndex(String html) {
  final counts = _countRe.allMatches(html).toList();
  final seen = <int, Yk8Studio>{};
  var i = 0;
  for (final m in _cardRe.allMatches(html)) {
    final index = i++;
    if (m.group(1) != 'studio') continue;
    final id = int.parse(m.group(2)!);
    if (seen.containsKey(id)) continue;
    seen[id] = Yk8Studio(
      id: id,
      name: _unescape(m.group(3)!),
      logo: m.group(4)!,
      workCount: index < counts.length ? int.parse(counts[index].group(1)!) : 0,
    );
  }
  return seen.values.toList();
}

final _catLinkRe = RegExp(r'href="/video/type/(\d+)\.html"[^>]*>([^<]{1,30})<');

/// 首页分类入口全量（含剔除的，调用方分开计数；设置面与
/// 爬取只用能爬的）。同 id 多名取排序首名（crawl.py 口径），
/// 任一名命中剔除词整入口剔除。
List<Yk8Category> yk8ParseCategories(String html) {
  final byId = <int, Set<String>>{};
  for (final m in _catLinkRe.allMatches(html)) {
    final name = yk8NormCategoryName(m.group(2)!);
    if (name.isEmpty) continue;
    byId.putIfAbsent(int.parse(m.group(1)!), () => {}).add(name);
  }
  return [
    for (final e in byId.entries)
      Yk8Category(
        typeId: e.key,
        // 剔除判定看全部别名：任一别名命中就把那个名字作
        // 代表名，excluded 自然为真，不靠调用方另查。
        name: e.value.firstWhere(
          yk8CategoryExcluded,
          orElse: () => (e.value.toList()..sort()).first,
        ),
      ),
  ]..sort((a, b) => a.typeId.compareTo(b.typeId));
}

final _listCardRe = RegExp(
  r"""<a id="content\d+" href='/video/info/(\d+)\.html' title="([^"]*)"[^>]*>\s*<div class="cover">\s*<img[^>]*src="([^"]*)"[^>]*>.*?<span class="type">([^<]*)</span><span class="time">([^<]*)</span>""",
  dotAll: true,
);
final _tailRe = RegExp(r'/(\d+)\.html">尾页');

/// 列表页卡片（女优/片商/分类列表同形，16 条/页）。
List<Yk8Work> yk8ParseListCards(String html) => [
  for (final m in _listCardRe.allMatches(html))
    Yk8Work(
      vid: int.parse(m.group(1)!),
      code: yk8ExtractCode(_unescape(m.group(2)!)),
      title: _unescape(m.group(2)!),
      cover: m.group(3)!,
      category: _unescape(m.group(4)!),
      date: m.group(5)!,
    ),
];

int? yk8ParseTotalPages(String html) {
  final m = _tailRe.firstMatch(html);
  return m == null ? null : int.parse(m.group(1)!);
}

/// 详情页主演/番号/片商（crawl.py do_detail_play 口径）。
({String actress, String code, String studio}) yk8ParseDetail(String html) {
  var plain = html.replaceAll(RegExp(r'<script.*?</script>', dotAll: true), '');
  plain = plain.replaceAll(RegExp(r'<style.*?</style>', dotAll: true), '');
  plain = _unescape(
    plain.replaceAll(RegExp(r'<[^>]+>'), ' ').replaceAll(RegExp(r'\s+'), ' '),
  );
  var actress = '', code = '', studio = '';
  var m = RegExp(r'主演[：:]\s*([^\s]+(?:\s[^\s]+)?)\s+番号').firstMatch(plain);
  if (m != null) actress = m.group(1)!.trim();
  m = RegExp(r'番号[：:]\s*([A-Za-z0-9_-]+)').firstMatch(plain);
  if (m != null) code = m.group(1)!.toUpperCase();
  m = RegExp(r'片商[：:]\s*(.+?)\s+相关推荐').firstMatch(plain);
  if (m != null) studio = m.group(1)!.trim();
  return (actress: actress, code: code, studio: studio);
}

/// 播放页明文 m3u8（去重排序）。
List<String> yk8ParsePlayUrls(String html) => (RegExp(
  r"""https?://[^\s"'<>]+\.m3u8[^\s"'<>]*""",
).allMatches(html).map((m) => m.group(0)!).toSet().toList()..sort());

/// 首页重解析当前域名：canonical 优先，其次 og:url，再次
/// 站内任意 8kyingku*.buzz 链接。解析不到回 null（沿用
/// 上次落盘域名/种子）。
String? yk8ResolveBaseUrl(String html) {
  String? hostOf(String? url) {
    if (url == null) return null;
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.host.contains('8kyingku')) return null;
    return '${uri.scheme.isEmpty ? 'https' : uri.scheme}://${uri.host}';
  }

  final canonical = RegExp(
    r'<link[^>]+rel="canonical"[^>]+href="([^"]+)"',
  ).firstMatch(html);
  final fromCanonical = hostOf(canonical?.group(1));
  if (fromCanonical != null) return fromCanonical;
  final og = RegExp(
    r'<meta[^>]+property="og:url"[^>]+content="([^"]+)"',
  ).firstMatch(html);
  final fromOg = hostOf(og?.group(1));
  if (fromOg != null) return fromOg;
  final any = RegExp(r'https://8kyingku[0-9a-z]*\.buzz').firstMatch(html);
  return any?.group(0);
}

/// 8k 暂存工作区（断点层，与 whos 工作区分开目录）：
/// JSONL 事实文件 + 完成标记，取页成功才写、失败不写标记。
class Yk8CrawlStore {
  Yk8CrawlStore(this.workDir);
  final Directory workDir;

  final Set<String> pagesDone = {}; // 'kind|ownerId|page'
  final Map<String, int> ownerTotals = {}; // 'kind|ownerId' -> total
  final Set<int> detailDone = {};
  final Set<int> detailDead = {};
  String baseUrl = '';
  List<Yk8Category> categories = const [];

  File _file(String name) => File(path.join(workDir.path, name));
  static String pageKey(String kind, int owner, int page) =>
      '$kind|$owner|$page';
  static String ownerKey(String kind, int owner) => '$kind|$owner';

  Future<void> open() async {
    await workDir.create(recursive: true);
    await _forEachLine('pages_done.jsonl', (j) {
      final k = '${j['key'] ?? ''}';
      if (k.isNotEmpty) pagesDone.add(k);
    });
    await _forEachLine('detail_done.jsonl', (j) {
      final vid = (j['vid'] as num?)?.toInt();
      if (vid != null) detailDone.add(vid);
    });
    await _forEachLine('detail_dead.jsonl', (j) {
      final vid = (j['vid'] as num?)?.toInt();
      if (vid != null) detailDead.add(vid);
    });
    try {
      final meta = _file('meta.json');
      if (await meta.exists()) {
        final decoded = jsonDecode(await meta.readAsString());
        if (decoded is Map) {
          baseUrl = '${decoded['baseUrl'] ?? ''}';
          final totals = decoded['ownerTotals'];
          if (totals is Map) {
            for (final e in totals.entries) {
              final v = (e.value as num?)?.toInt();
              if (v != null) ownerTotals['${e.key}'] = v;
            }
          }
          final cats = decoded['categories'];
          if (cats is List) {
            categories = [
              for (final e in cats)
                if (e is Map) Yk8Category.fromJson(e.cast<String, Object?>()),
            ];
          }
        }
      }
    } catch (_) {
      // meta 损坏不挡爬取：域名回种子、总量重探。
    }
  }

  Future<void> saveMeta() async {
    final f = _file('meta.json');
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'baseUrl': baseUrl,
        'ownerTotals': ownerTotals,
        'categories': [for (final c in categories) c.toJson()],
      }),
      flush: true,
    );
    await tmp.rename(f.path);
  }

  Future<void> _forEachLine(
    String name,
    void Function(Map<String, Object?>) onLine,
  ) async {
    final f = _file(name);
    if (!await f.exists()) return;
    await for (final line
        in f
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final t = line.trim();
      if (t.isEmpty) continue;
      try {
        final decoded = jsonDecode(t);
        if (decoded is Map) onLine(decoded.cast<String, Object?>());
      } catch (_) {}
    }
  }

  /// 暂存写入串行链：列表工人与详情播放链接工人同时落盘
  /// 时逐行排队写，JSONL 不交错、不写出半行断点。
  Future<void> _appendTail = Future.value();

  Future<void> _append(String name, Map<String, Object?> json) {
    final task = _appendTail.then(
      (_) => _file(name).writeAsString(
        '${jsonEncode(json)}\n',
        mode: FileMode.append,
        flush: true,
      ),
    );
    _appendTail = task.then((_) {}, onError: (_) {});
    return task;
  }

  Future<void> appendActresses(List<Yk8Actress> rows) async {
    for (final r in rows) {
      await _append('actresses.jsonl', r.toJson());
    }
  }

  Future<void> appendStudios(List<Yk8Studio> rows) async {
    for (final r in rows) {
      await _append('studios.jsonl', r.toJson());
    }
  }

  Future<void> appendWorks(List<Yk8Work> rows) async {
    for (final r in rows) {
      await _append('works.jsonl', r.toJson());
    }
  }

  Future<void> markPageDone(String kind, int owner, int page) async {
    final key = pageKey(kind, owner, page);
    if (!pagesDone.add(key)) return;
    await _append('pages_done.jsonl', {'key': key});
  }

  Future<void> markDetailDone(int vid) async {
    if (!detailDone.add(vid)) return;
    await _append('detail_done.jsonl', {'vid': vid});
  }

  Future<void> markDetailDead(int vid) async {
    if (!detailDead.add(vid)) return;
    await _append('detail_dead.jsonl', {'vid': vid});
  }

  Future<List<Yk8Actress>> loadActresses() async {
    final byId = <int, Yk8Actress>{};
    await _forEachLine('actresses.jsonl', (j) {
      final a = Yk8Actress.fromJson(j);
      if (a.id > 0 && a.name.isNotEmpty) byId[a.id] = a;
    });
    return byId.values.toList();
  }

  Future<List<Yk8Studio>> loadStudios() async {
    final byId = <int, Yk8Studio>{};
    await _forEachLine('studios.jsonl', (j) {
      final s = Yk8Studio.fromJson(j);
      if (s.id > 0 && s.name.isNotEmpty) byId[s.id] = s;
    });
    return byId.values.toList();
  }

  /// 作品事实按 vid 折叠：后到事实补空字段、集合并集
  /// （女优/片商/标签/播放链接累积不丢）。
  Future<Map<int, Yk8Work>> loadWorks() async {
    final byVid = <int, Yk8Work>{};
    await _forEachLine('works.jsonl', (j) {
      final w = Yk8Work.fromJson(j);
      if (w.vid <= 0) return;
      final old = byVid[w.vid];
      if (old == null) {
        byVid[w.vid] = w;
        return;
      }
      if (old.code.isEmpty) old.code = w.code;
      if (old.title.isEmpty) old.title = w.title;
      if (old.cover.isEmpty) old.cover = w.cover;
      if (old.category.isEmpty) old.category = w.category;
      if (old.date.isEmpty) old.date = w.date;
      old.actressNames.addAll(w.actressNames);
      old.studioNames.addAll(w.studioNames);
      old.tags.addAll(w.tags);
      old.playUrls.addAll(w.playUrls);
      old.detailDone = old.detailDone || w.detailDone;
    });
    return byVid;
  }

  Future<bool> hasWork() async =>
      pagesDone.isNotEmpty ||
      detailDone.isNotEmpty ||
      await _file('works.jsonl').exists();

  String get summary {
    final parts = <String>[
      if (pagesDone.isNotEmpty) '列表 ${pagesDone.length} 页',
      if (detailDone.isNotEmpty) '详情 ${detailDone.length} 部',
    ];
    return parts.isEmpty ? '' : '8k影库已有断点：${parts.join(' · ')}';
  }

  Future<void> clearAll() async {
    pagesDone.clear();
    ownerTotals.clear();
    detailDone.clear();
    detailDead.clear();
    categories = const [];
    if (await workDir.exists()) {
      await for (final e in workDir.list()) {
        if (e is File) await e.delete();
      }
    }
  }
}

/// 8k 合并结果计数。
class Yk8MergeResult {
  const Yk8MergeResult({
    required this.ok,
    this.error,
    this.dbPath,
    this.videosAdded = 0,
    this.videosMerged = 0,
    this.playLinesAdded = 0,
    this.actressesAdded = 0,
    this.linksAdded = 0,
    this.tagsAdded = 0,
  });
  final bool ok;
  final String? error;
  final String? dbPath;
  final int videosAdded;
  final int videosMerged;
  final int playLinesAdded;
  final int actressesAdded;
  final int linksAdded;
  final int tagsAdded;
  String get summaryZh =>
      '作品新增 $videosAdded · 同番号合并 $videosMerged · '
      '播放线路新增 $playLinesAdded · 女优新增 $actressesAdded · '
      '关联新增 $linksAdded · 标签新增 $tagsAdded';
}

/// 8k 单库累积合并器：临时库合并 + 原子切换 + 原库 .bak
/// 回退。目标库是壳内自有固定名库，表结构照导入女优库
/// 现行标准六表 + actresses 资料列（debut_year 等，信息行
/// 有数据才显示）+ yk_* 附加表（片商/分类/元信息）。
class Yk8LibraryMerger {
  Yk8LibraryMerger({required this.executorFactory});
  final WhosDbExecutorFactory executorFactory;

  static const playFrom = '8k影库';

  static const extraDdl = <String>[
    'CREATE TABLE IF NOT EXISTS yk_studios (id INTEGER PRIMARY KEY, name TEXT, logo TEXT, work_count INTEGER, updated_at TEXT)',
    'CREATE TABLE IF NOT EXISTS yk_work_studio (vod_id TEXT, studio_name TEXT, PRIMARY KEY (vod_id, studio_name))',
    'CREATE TABLE IF NOT EXISTS yk_categories (type_id INTEGER PRIMARY KEY, name TEXT, total_pages INTEGER, excluded INTEGER DEFAULT 0, updated_at TEXT)',
    'CREATE TABLE IF NOT EXISTS yk_actress_meta (name TEXT PRIMARY KEY, yk_id INTEGER, jp_name TEXT, intro TEXT, cup TEXT, works_count INTEGER)',
    'CREATE TABLE IF NOT EXISTS yk_crawl_meta (key TEXT PRIMARY KEY, value TEXT)',
  ];

  static String _q(String v) => "'${v.replaceAll("'", "''")}'";

  Future<Yk8MergeResult> merge({
    required Yk8CrawlStore store,
    required String saveDir,
    required String scopeLabel,
    bool Function()? isCancelled,

    /// 合并目标库（用户 2026-12-20 12:35 定版）：爬取保存
    /// 的数据进导入区数据库合并关联、新增播放链接线路——
    /// 服务层把已激活导入库路径传进来，临时库合并后原子
    /// 切换回导入库原位、原库留 .bak；没导入库才回落
    /// 单独的 8k影库女优库.db。
    String? targetDbPath,
  }) async {
    final dbPath = (targetDbPath != null && targetDbPath.isNotEmpty)
        ? targetDbPath
        : WhosSavePath.ykDbPathOf(saveDir);
    final tmpPath = '$dbPath.merge-tmp';
    final bakPath = '$dbPath.bak';
    WhosDbExecutor? executor;
    try {
      await Directory(saveDir).create(recursive: true);
      // 临时库：现行库复制一份再合并，读取全程读原库；
      // 没现行库就新建。合并失败/被杀只丢临时库。
      final tmpFile = File(tmpPath);
      if (await tmpFile.exists()) await tmpFile.delete();
      final current = File(dbPath);
      if (await current.exists()) {
        await current.copy(tmpPath);
      }
      executor = await executorFactory(tmpPath);
      await executor.execute('PRAGMA busy_timeout = 5000');
      for (final ddl in [...WhosLibraryMerger.standardDdl, ...extraDdl]) {
        await executor.execute(ddl);
      }
      // actresses 资料列（导入库现行可选列）：缺哪列补哪列，
      // 信息行读 debut_year/measurements/height/birth。
      final cols = <String>{
        for (final row in await executor.query('PRAGMA table_info(actresses)'))
          '${row['name']}',
      };
      for (final col in ['debut_year', 'measurements', 'height', 'birth']) {
        if (!cols.contains(col)) {
          await executor.execute('ALTER TABLE actresses ADD COLUMN $col TEXT');
        }
      }

      final actresses = await store.loadActresses();
      final studios = await store.loadStudios();
      final worksByVid = await store.loadWorks();
      // 同番号多 vid 折叠成一部（相同番号合并）：集合并集、
      // 播放链接 vid+url 去重后全挂这一部。
      final worksByKey = <String, Yk8Work>{};
      for (final w in worksByVid.values) {
        final old = worksByKey[w.mergeKey];
        if (old == null) {
          worksByKey[w.mergeKey] = w;
          continue;
        }
        if (old.title.isEmpty) old.title = w.title;
        if (old.cover.isEmpty) old.cover = w.cover;
        if (old.category.isEmpty) old.category = w.category;
        if (old.date.isEmpty) old.date = w.date;
        old.actressNames.addAll(w.actressNames);
        old.studioNames.addAll(w.studioNames);
        old.tags.addAll(w.tags);
        old.playUrls.addAll(w.playUrls);
      }

      // 已存集合只查本轮要合并的键（导入区库几十万作品/
      // 近百万播放链接，整表拉进内存既慢又吃内存，检查点
      // 合并更不能每轮整表扫）：按 vod_id 分片 IN 查询。
      Future<Set<String>> existingByKeys(
        String table,
        String keyCol,
        String? valCol,
        Iterable<String> keys,
      ) async {
        final out = <String>{};
        final keyList = keys.toSet().toList();
        for (var i = 0; i < keyList.length; i += 400) {
          final chunk = keyList.skip(i).take(400);
          final inList = chunk.map(_q).join(',');
          final cols = valCol == null ? keyCol : '$keyCol, $valCol';
          for (final row in await executor!.query(
            'SELECT $cols FROM $table WHERE $keyCol IN ($inList)',
          )) {
            out.add(
              valCol == null
                  ? '${row[keyCol]}'
                  : '${row[keyCol]}|${row[valCol]}',
            );
          }
        }
        return out;
      }

      final workKeys = worksByKey.keys;
      final existingVideos = await existingByKeys(
        'videos',
        'vod_id',
        null,
        workKeys,
      );
      // 女优简繁/异体归一对键（2026-12-20 用户令：简体繁体不
      // 一样不许又新建一行）：现行名册全量拉 cate/name/avatar
      // （三万多行小表），按归一键建图，8k 中文名/日文名都认
      // 同一键命中已有行（如波多野结衣/波多野 結衣→波多野結衣）。
      final existingCateByKey = <String, String>{};
      final existingAvatarByCate = <String, String>{};
      for (final row in await executor.query(
        'SELECT cate_id, name, avatar FROM actresses',
      )) {
        final cate = '${row['cate_id']}';
        final avatar = '${row['avatar'] ?? ''}';
        existingAvatarByCate[cate] = avatar;
        for (final n in ['${row['name'] ?? ''}', cate]) {
          final k = actressNameKey(n);
          if (k.isEmpty) continue;
          final prev = existingCateByKey[k];
          if (prev == null ||
              (!isLoadableAvatarUrl(existingAvatarByCate[prev] ?? '') &&
                  isLoadableAvatarUrl(avatar))) {
            existingCateByKey[k] = cate;
          }
        }
      }
      String? resolveCate(String name, [String jpName = '']) {
        for (final n in [name, jpName]) {
          final k = actressNameKey(n);
          final hit = existingCateByKey[k];
          if (hit != null) return hit;
        }
        return null;
      }
      final existingPlay = await existingByKeys(
        'video_play_urls',
        'vod_id',
        'play_url',
        workKeys,
      );
      final existingLinks = await existingByKeys(
        'video_actress',
        'vod_id',
        'cate_id',
        workKeys,
      );
      final existingTags = await existingByKeys(
        'video_tag',
        'vod_id',
        'tag_name',
        workKeys,
      );

      final nowIso = DateTime.now().toIso8601String();
      var videosAdded = 0, videosMerged = 0, playLinesAdded = 0;
      var actressesAdded = 0, linksAdded = 0, tagsAdded = 0;
      final batch = <String>[];
      Future<void> flush() async {
        if (batch.isEmpty) return;
        await executor!.executeBatch(batch);
        batch.clear();
      }

      // 女优按名字关联：cate_id 用名字本身（读库层口径），
      // 资料列只补空不覆盖已有真实资料，头像同理。
      final actressByName = {for (final a in actresses) a.name: a};
      final allActressNames = <String>{
        ...actressByName.keys,
        for (final w in worksByKey.values) ...w.actressNames,
      };
      final cateByIncomingName = <String, String>{};
      for (final name in allActressNames) {
        if (name.isEmpty) continue;
        final a = actressByName[name];
        // 归一命中已有行就挂已有行（资料只补空），不新建简繁
        // 重复行；没命中才以名字建行并登记归一键供本轮后续认。
        final resolved = resolveCate(name, a?.jpName ?? '');
        final cate = resolved ?? name;
        cateByIncomingName[name] = cate;
        if (resolved == null) {
          for (final n in [name, a?.jpName ?? '']) {
            final k = actressNameKey(n);
            if (k.isNotEmpty) existingCateByKey[k] = cate;
          }
          actressesAdded++;
        }
        batch.add(
          'INSERT INTO actresses (cate_id, name, avatar, created_at, sex, '
          'roster_id, claimed, debut_year, measurements, height, birth) '
          'VALUES (${_q(cate)}, ${_q(name)}, ${_q(a?.avatar ?? '')}, '
          '${_q(nowIso)}, ${_q('female')}, ${_q('')}, 0, '
          '${_q(a?.debutYear ?? '')}, ${_q(a?.measurements ?? '')}, '
          '${_q(a?.height ?? '')}, ${_q(a?.birth ?? '')}) '
          'ON CONFLICT(cate_id) DO UPDATE SET '
          "avatar = CASE WHEN actresses.avatar = '' THEN excluded.avatar "
          'ELSE actresses.avatar END, '
          "debut_year = CASE WHEN COALESCE(actresses.debut_year,'') = '' "
          'THEN excluded.debut_year ELSE actresses.debut_year END, '
          "measurements = CASE WHEN COALESCE(actresses.measurements,'') = '' "
          'THEN excluded.measurements ELSE actresses.measurements END, '
          "height = CASE WHEN COALESCE(actresses.height,'') = '' "
          'THEN excluded.height ELSE actresses.height END, '
          "birth = CASE WHEN COALESCE(actresses.birth,'') = '' "
          'THEN excluded.birth ELSE actresses.birth END',
        );
        if (a != null) {
          batch.add(
            'INSERT OR REPLACE INTO yk_actress_meta (name, yk_id, jp_name, '
            'intro, cup, works_count) VALUES (${_q(name)}, ${a.id}, '
            '${_q(a.jpName)}, ${_q(a.intro)}, ${_q(a.cup)}, ${a.workCount})',
          );
        }
        if (batch.length >= 4000) await flush();
      }
      await flush();

      for (final s in studios) {
        batch.add(
          'INSERT OR REPLACE INTO yk_studios (id, name, logo, work_count, '
          'updated_at) VALUES (${s.id}, ${_q(s.name)}, ${_q(s.logo)}, '
          '${s.workCount}, ${_q(nowIso)})',
        );
      }
      for (final c in store.categories) {
        batch.add(
          'INSERT INTO yk_categories (type_id, name, total_pages, excluded, '
          'updated_at) VALUES (${c.typeId}, ${_q(c.name)}, '
          '${store.ownerTotals[Yk8CrawlStore.ownerKey('category', c.typeId)] ?? 'NULL'}, '
          '${c.excluded ? 1 : 0}, ${_q(nowIso)}) '
          'ON CONFLICT(type_id) DO UPDATE SET name = excluded.name, '
          'excluded = excluded.excluded, '
          'total_pages = COALESCE(excluded.total_pages, yk_categories.total_pages), '
          'updated_at = excluded.updated_at',
        );
      }
      await flush();

      for (final entry in worksByKey.entries) {
        if (isCancelled != null && isCancelled()) {
          await executor!.close();
          executor = null;
          if (await tmpFile.exists()) await tmpFile.delete();
          return Yk8MergeResult(
            ok: false,
            error: '落库已取消：原库未动，断点保留，下次继续会自动补齐。',
            dbPath: dbPath,
          );
        }
        final key = entry.key;
        final w = entry.value;
        final isNew = !existingVideos.contains(key);
        if (isNew) {
          videosAdded++;
          final firstUrl = w.playUrls.isEmpty ? '' : w.playUrls.first;
          batch.add(
            'INSERT INTO videos (vod_id, title, pic_url, m3u8_url, '
            'vod_remarks, vod_pubdate, vod_area, vod_year, vod_content, '
            'vod_play_from, vod_play_url, type_name, created_at) VALUES '
            '(${_q(key)}, ${_q(w.title)}, ${_q(w.cover)}, ${_q(firstUrl)}, '
            "${_q('高清')}, ${_q(w.date)}, ${_q('日本')}, "
            '${_q(RegExp(r'(19|20)\d{2}').firstMatch(w.date)?.group(0) ?? '')}, '
            '${_q(WhosLibraryMerger.contentFor(key, w.title))}, '
            '${_q(playFrom)}, ${_q(firstUrl.isEmpty ? '' : '正片\$$firstUrl')}, '
            '${_q(w.category.isEmpty ? '日本AV' : w.category)}, '
            '${_q(nowIso)})',
          );
        } else {
          videosMerged++;
          // 同番号已在库：只补空字段，不覆盖原库已有事实。
          batch.add(
            'UPDATE videos SET '
            "title = CASE WHEN COALESCE(title,'') = '' THEN ${_q(w.title)} ELSE title END, "
            "pic_url = CASE WHEN COALESCE(pic_url,'') = '' THEN ${_q(w.cover)} ELSE pic_url END, "
            "vod_pubdate = CASE WHEN COALESCE(vod_pubdate,'') = '' THEN ${_q(w.date)} ELSE vod_pubdate END "
            'WHERE vod_id = ${_q(key)}',
          );
        }
        // 播放链接作新增解析线路：同址不重复挂。
        for (final url in w.playUrls) {
          if (existingPlay.contains('$key|$url')) continue;
          existingPlay.add('$key|$url');
          playLinesAdded++;
          batch.add(
            'INSERT OR IGNORE INTO video_play_urls (vod_id, play_url, '
            'play_from) VALUES (${_q(key)}, ${_q(url)}, ${_q(playFrom)})',
          );
        }
        // 主分类：新作品才定，已有作品不改主分类（标签另挂）。
        if (isNew && w.category.isNotEmpty) {
          batch.add(
            'INSERT OR IGNORE INTO video_category (vod_id, main_category) '
            'VALUES (${_q(key)}, ${_q(w.category)})',
          );
        }
        // 分类标签：归一后的分类名 + 列表卡分类，剔除词不打。
        final tagNames = <String>{
          ...w.tags,
          if (w.category.isNotEmpty) w.category,
        }.where((t) => t.isNotEmpty && !yk8CategoryExcluded(t));
        for (final tag in tagNames) {
          if (existingTags.contains('$key|$tag')) continue;
          existingTags.add('$key|$tag');
          tagsAdded++;
          batch.add(
            'INSERT OR IGNORE INTO video_tag (vod_id, tag_name) VALUES '
            '(${_q(key)}, ${_q(tag)})',
          );
        }
        for (final name in w.actressNames) {
          if (name.isEmpty) continue;
          final cate = cateByIncomingName[name] ?? resolveCate(name) ?? name;
          if (existingLinks.contains('$key|$cate')) continue;
          existingLinks.add('$key|$cate');
          linksAdded++;
          batch.add(
            'INSERT OR IGNORE INTO video_actress (vod_id, cate_id) VALUES '
            '(${_q(key)}, ${_q(cate)})',
          );
        }
        for (final studio in w.studioNames) {
          if (studio.isEmpty) continue;
          batch.add(
            'INSERT OR IGNORE INTO yk_work_studio (vod_id, studio_name) '
            'VALUES (${_q(key)}, ${_q(studio)})',
          );
        }
        if (batch.length >= 4000) await flush();
      }
      batch.add(
        'INSERT OR REPLACE INTO yk_crawl_meta (key, value) VALUES '
        "('last_merge_at', ${_q(nowIso)})",
      );
      batch.add(
        'INSERT OR REPLACE INTO yk_crawl_meta (key, value) VALUES '
        "('last_merge_scope', ${_q(scopeLabel)})",
      );
      batch.add(
        'INSERT OR REPLACE INTO yk_crawl_meta (key, value) VALUES '
        "('library_kind', 'yk8_cumulative')",
      );
      await flush();
      await executor!.close();
      executor = null;

      // 原子切换：原库先留 .bak（可回退），临时库换名上位。
      // 切换窗口极短且同目录 rename 原子，读取要么读旧库
      // 要么读新库，不读半成品。
      final bakFile = File(bakPath);
      if (await current.exists()) {
        if (await bakFile.exists()) await bakFile.delete();
        await current.rename(bakPath);
      }
      await tmpFile.rename(dbPath);
      return Yk8MergeResult(
        ok: true,
        dbPath: dbPath,
        videosAdded: videosAdded,
        videosMerged: videosMerged,
        playLinesAdded: playLinesAdded,
        actressesAdded: actressesAdded,
        linksAdded: linksAdded,
        tagsAdded: tagsAdded,
      );
    } catch (e) {
      try {
        await executor?.close();
      } catch (_) {}
      try {
        final tmpFile = File(tmpPath);
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      return Yk8MergeResult(
        ok: false,
        error: '落库失败：${e.toString().split('\n').first}（原库未动，断点保留）',
        dbPath: dbPath,
      );
    }
  }
}
