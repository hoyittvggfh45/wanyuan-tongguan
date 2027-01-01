import 'actress_adapter_models.dart';
import 'actress_models.dart';

/// MissAV 站点分类框架（2026-11-29 用户令：演员库分类全部
/// 按 MissAV 站点分类，数据库自有分类用名称模糊匹配归类进
/// 这个框架，分类行只出 MissAV 框架、库分类不单独成行；
/// 首页数据以数据库为本体，MissAV 是补进对应分类的补充）。
///
/// 分类集与顺序照本树 MissAV 蜘蛛（assets/py_spiders/
/// missav.py 的 CATS，34 个分类已逐类验过活站结构）原样搬，
/// 不许凭印象改名改序。tid 与蜘蛛 categoryContent 的 type_id
/// 一致，取 MissAV 在线内容时直接用。
class MissavCategory {
  const MissavCategory(this.tid, this.name);

  /// 蜘蛛分类 id（如 gana、uncensored-leak、genres/VR）。
  final String tid;

  /// 站内显示名（中文站名，与蜘蛛 CATS 的 type_name 一致）。
  final String name;

  /// 合并视图里的分类 id（带 missav: 前缀，与其它来源的
  /// 分类 id 隔开）。
  String get rowId => 'missav:$tid';
}

/// MissAV 全分类（蜘蛛 CATS 原序）。
const kMissavCategories = <MissavCategory>[
  MissavCategory('chinese-subtitle', '中文字幕'),
  MissavCategory('new', '最近更新'),
  MissavCategory('release', '新作上市'),
  MissavCategory('uncensored-leak', '无码流出'),
  MissavCategory('actresses', '女优一览'),
  MissavCategory('actresses/ranking', '女优排行'),
  MissavCategory('genres', '类型'),
  MissavCategory('makers', '发行商'),
  MissavCategory('genres/VR', 'VR'),
  MissavCategory('today-hot', '今日热门'),
  MissavCategory('weekly-hot', '本周热门'),
  MissavCategory('monthly-hot', '本月热门'),
  MissavCategory('siro', 'SIRO'),
  MissavCategory('luxu', 'LUXU'),
  MissavCategory('gana', 'GANA'),
  MissavCategory('maan', 'PRESTIGE PREMIUM'),
  MissavCategory('scute', 'S-CUTE'),
  MissavCategory('ara', 'ARA'),
  MissavCategory('fc2', 'FC2'),
  MissavCategory('heyzo', 'HEYZO'),
  MissavCategory('tokyohot', '东京热'),
  MissavCategory('1pondo', '一本道'),
  MissavCategory('caribbeancom', 'Caribbeancom'),
  MissavCategory('caribbeancompr', 'Caribbeancompr'),
  MissavCategory('10musume', '10musume'),
  MissavCategory('pacopacomama', 'pacopacomama'),
  MissavCategory('gachinco', 'Gachinco'),
  MissavCategory('xxxav', 'XXX-AV'),
  MissavCategory('marriedslash', '人妻斩'),
  MissavCategory('naughty4610', '顽皮4610'),
  MissavCategory('naughty0930', '顽皮0930'),
  MissavCategory('madou', '麻豆传媒'),
  MissavCategory('twav', 'TWAV'),
  MissavCategory('furuke', 'Furuke'),
];

/// 「最近更新」本地与在线混合显示（2026-12-21 用户令
/// 「把演员库首页那个最近更新分类显示本地数据库最近合并
/// 过来的和站点在线混合显示出来」）：本地最近合并段与站
/// 点在线段逐张交错（本地一张、在线一张），不再本地整
/// 段排完才接在线段——本地库几十万部主流永远翻不完，
/// 分段摆在线永远沉底。任一段先取完，另一段剩余照序接
/// 后，不丢卡。
List<T> interleaveRecentMixed<T>(List<T> local, List<T> online) {
  final out = <T>[];
  var i = 0;
  while (i < local.length || i < online.length) {
    if (i < local.length) out.add(local[i]);
    if (i < online.length) out.add(online[i]);
    i++;
  }
  return out;
}

/// 索引型分类：站内是女优/类型/发行商的索引页（蜘蛛
/// categoryContent 回的是文件夹条目、不是作品流），点开不
/// 走 MissAV 在线作品段；本地映射作品照常出（一般没有）。
const kMissavIndexTids = <String>{
  'actresses',
  'actresses/ranking',
  'genres',
  'makers',
};

/// 时间轴分类：站内按时间排的新作流，本地对应物就是库内
/// 作品按发行日期倒序的总流（不按分类名过滤）。
const kMissavTimeTids = <String>{'new', 'release'};

/// 热门分类：站内按热度排，本地对应物是库内排行榜
/// （video_ranking）。
const kMissavHotTids = <String>{'today-hot', 'weekly-hot', 'monthly-hot'};

/// 名单页（女优名单）里一个 MissAV 分类的筛人语义：分类行
/// 是全库共用的一行，但「分类」在名单页不是只有「按作品
/// 分类筛人」一种意思——索引/榜单/时间轴类在站内本来就
/// 不是作品分类，硬套作品分类筛人只会筛出空名单（2026-
/// 11-29 真机实报：女优一览/女优排行/今日热门全是「暂无
/// 人物」）。四种语义：
/// - [content]：普通内容分类——有该映射分类作品的女优
///   （女优-作品关联现算）；
/// - [roster]：女优一览——名单本体，不筛；
/// - [ranking]：女优排行与热门类——名单本体按作品数倒序
///   （本地的人气序就是作品数序，与排行榜同口径）；
/// - [recent]：时间轴类（最近更新/新作上市）——名单本体
///   按最近更新倒序（每人最新作品日期，库里没日期时退化
///   排序、不筛空）。
enum MissavPersonsSemantics { content, roster, ranking, recent }

/// 按 tid 取名单页筛人语义（见 [MissavPersonsSemantics]）。
MissavPersonsSemantics missavPersonsSemanticsOf(String tid) {
  if (tid == 'actresses') return MissavPersonsSemantics.roster;
  if (tid == 'actresses/ranking' || kMissavHotTids.contains(tid)) {
    return MissavPersonsSemantics.ranking;
  }
  if (kMissavTimeTids.contains(tid)) return MissavPersonsSemantics.recent;
  return MissavPersonsSemantics.content;
}

/// 按 tid 查分类（rowId 形如 `missav:<tid>` 也认）。
MissavCategory? missavCategoryOf(String id) {
  final tid = id.startsWith('missav:') ? id.substring('missav:'.length) : id;
  for (final category in kMissavCategories) {
    if (category.tid == tid) return category;
  }
  return null;
}

/// 分类行里不出的两个分类（2026-11-30 10:56 用户澄清钉
/// 死）：只删「女优一览」「女优排行」这两项——它们是名册/
/// 榜单页、不是作品分类（女优名单与排行榜在模块里另有本
/// 体页面）；其余分类（类型/发行商/VR/热门等）全部恢复显
/// 示，本地库取不到时用在线视频列表补、不许空态。分类定
/// 义本身保留（[missavCategoryOf] 等按 tid 的解析不断链）。
const kMissavRowExcludedTids = <String>{'actresses', 'actresses/ranking'};

/// 分类行实际出的分类集（框架全集减去 [kMissavRowExcludedTids]，
/// 顺序＝蜘蛛原序）。
List<MissavCategory> get kMissavRowCategories => [
  for (final category in kMissavCategories)
    if (!kMissavRowExcludedTids.contains(category.tid)) category,
];

/// 分类行（只出 MissAV 框架，顺序＝蜘蛛原序，胶囊只带名字
/// 不带计数——2026-11-29 用户令；2026-11-30 10:56 起行内
/// 不含女优一览/女优排行，见 [kMissavRowExcludedTids]）。
List<CatalogCategory> missavCategoryRow() => [
  for (final category in kMissavRowCategories)
    CatalogCategory(category.rowId, category.name),
];

/// 黄色仓库合库 8 子分类（2026-12-13 用户令）：合库后落
/// 库 videos.category，分类行此前只出 MissAV 框架、库自有
/// 分类被模糊归类吞掉，用户导入新库找不到这 8 类。分类
/// 行尾直接摆库里实有的这 8 类（带条数，id 用 main:<名>
/// 与库主分类同一口径，点开按库分类取作品）；老库没有
/// 就不摆空类。
const kHsckDbCategories = <String>[
  '日本有码',
  '国产视频',
  '欧美高清',
  '骑兵破解',
  '有码中文字幕',
  '日本无码',
  '无码中文字幕',
  '动漫剧情',
];

/// 由当前库主分类清单（名+条数）挑出实有的黄色仓库分类
/// 行：只出条数>0 的，顺序照 [kHsckDbCategories]。
List<CatalogCategory> hsckDbCategoryRow(
  Iterable<({String name, int count})> mains,
) {
  final counts = {for (final row in mains) row.name.trim(): row.count};
  return [
    for (final name in kHsckDbCategories)
      if ((counts[name] ?? 0) > 0)
        CatalogCategory('main:$name', '$name · ${counts[name]}'),
  ];
}

/// 数据库标签/分类首页分类（2026-12-21 用户截图令「演员
/// 库首页根据数据库标签和分类新增这些分类」）：截图是别
/// 库（actress-db）的 type_name 21 分类，瘦身库没有
/// type_name 维度，按现库实查的分类名 + 标签关键词证据重
/// 建同名分类摆进首页分类行——点开本地取数走分类名集合
/// OR 标签关键词（有播放链接才出同口径）。「中文字幕」
/// 首页 MissAV 框架里已有，不重复摆。证据全无的库不摆
/// 空类（见 [dbHomeCategoryRow]）。
class DbHomeCategory {
  const DbHomeCategory(this.name, this.categoryNames, this.tagKeywords);

  /// 首页显示名（截图分类名）。
  final String name;

  /// 库分类名证据（videos.category / 主分类，任一命中归属）。
  final List<String> categoryNames;

  /// 标签关键词证据（videos.tags / video_tag 含关键词归属）。
  final List<String> tagKeywords;

  /// 首页分类行 id（dbcat: 前缀，与 main:/missav: 隔开）。
  String get rowId => 'dbcat:$name';
}

/// 截图分类集（原序，中文字幕已在框架里不重复）。
/// 「成人AI短剧」置首（2027-01-01 用户令演员库首页新增
/// 成人AI短剧分类）：91三级合并带入主分类 AI成人短剧
/// （2621部），点开严格按主分类 AI成人短剧 筛作品，
/// 不带标签关键词扩围（免得 AI漫剧/带AI标签的普通作品
/// 混进来）；旧库没有该主分类时不摆（dbHomeCategoryRow
/// 证据口径），不崩不摆空类。
const kDbHomeCategories = <DbHomeCategory>[
  DbHomeCategory('成人AI短剧', ['AI成人短剧'], []),
  DbHomeCategory('成人影片', ['有码', '无码', '日本有码', '日本无码', '有码中文字幕', '无码中文字幕'], []),
  DbHomeCategory(
    '国产精品',
    ['国产精品', '国产视频', '国产原创', '国产', '国产剧情', '国产自拍'],
    ['国产精品'],
  ),
  DbHomeCategory('无码专区', ['无码专区', '无码', '日本无码', '无码中文字幕', '中字无码'], ['无码专区']),
  DbHomeCategory(
    '卡通动漫',
    ['卡通动漫', '动漫', '动漫剧情', '激情动漫', '成人动漫', '动漫原创'],
    ['卡通动漫', '动漫'],
  ),
  DbHomeCategory('伦理三级', ['伦理三级', '三级', '三级伦理', '伦理影片'], ['伦理三级']),
  DbHomeCategory('巨乳美乳', ['巨乳美乳', '巨乳', '巨乳系列', '童颜巨乳', '美乳巨乳'], ['巨乳', '美乳']),
  DbHomeCategory('群交淫乱', ['群交淫乱', '多人群交'], ['群交', '淫乱']),
  DbHomeCategory('欧美性爱', ['欧美性爱', '欧美高清', '欧美', '欧美无码'], ['欧美性爱']),
  DbHomeCategory('亚洲有码', ['日本有码', '有码中文字幕', '亚洲有码原创', '日韩精品'], ['亚洲有码']),
  DbHomeCategory('制服丝袜', ['制服丝袜', '丝袜', '丝袜OL', '长腿丝袜', '制服诱惑'], ['制服', '丝袜']),
  DbHomeCategory(
    '国产传媒',
    [
      '国产传媒',
      '麻豆传媒',
      '杏吧传媒',
      '糖心VLOG',
      '星空无限传媒',
      '蜜桃传媒',
      '果冻传媒',
      '天美传媒',
      '爱豆传媒',
    ],
    ['国产传媒'],
  ),
  DbHomeCategory('角色扮演', ['cosplay', '角色剧情'], ['角色扮演', 'cosplay', 'コスプレ']),
];

/// 按名查数据库首页分类（rowId 形如 `dbcat:<名>` 也认）。
DbHomeCategory? dbHomeCategoryOf(String id) {
  final name = id.startsWith('dbcat:') ? id.substring('dbcat:'.length) : id;
  for (final category in kDbHomeCategories) {
    if (category.name == name) return category;
  }
  return null;
}

/// 由当前库主分类清单挑出实有的数据库首页分类行：证据分
/// 类名任一在库里条数>0 才摆（标签证据只扩取数、不单独
/// 决定摆不摆，免得为摆行先跑全库标签聚合）；只带名字不
/// 带计数——分类+标签并集条数要全库现算才准，不拿两份
/// 聚合相加冒充。
List<CatalogCategory> dbHomeCategoryRow(
  Iterable<({String name, int count})> mains,
) {
  final counts = {for (final row in mains) row.name.trim(): row.count};
  return [
    for (final category in kDbHomeCategories)
      if (category.categoryNames.any((name) => (counts[name] ?? 0) > 0))
        CatalogCategory(category.rowId, category.name),
  ];
}

/// 黄色仓库 8 子分类在挂载库里的别名（2026-12-21 用户
/// 截图令「国产里面怎么会混进日本电影」）：点库分类时挂
/// 载段此前不带分类名、整库混排，东岛影集的日本有码作
/// 品（分类「高清」）整批塞进「国产视频」。挂载库分类
/// 名与库分类名对账只认本名＋这组明确别名，不做包含式
/// 模糊——「高清」这类通用词包含在「欧美高清」里不是归
/// 属证据，认了日本片照样混进欧美。没别名的两类（有码/
/// 无码中文字幕）只认本名，不拿「中文字幕」冒充（分不清
/// 有码无码）。
const kHsckDbCategoryAliases = <String, List<String>>{
  '日本有码': ['有码'],
  '国产视频': ['国产', '国产原创', '国产剧情', '国产自拍', '国产精品'],
  '欧美高清': ['欧美'],
  '骑兵破解': ['骑兵'],
  '日本无码': ['无码'],
  '动漫剧情': ['动漫'],
};

/// 库分类在挂载库里可对账的分类名集合（归一化后）。
Set<String> hsckDbCategoryMatchNames(String categoryName) {
  final name = categoryName.trim();
  return {
    normalizeAvCategoryName(name),
    for (final alias in kHsckDbCategoryAliases[name] ?? const <String>[])
      normalizeAvCategoryName(alias),
    // 数据库首页分类（dbcat:）挂载段同口径对账：证据分类
    // 名任一命中即归属，不整库混排。
    for (final evidence
        in dbHomeCategoryOf(name)?.categoryNames ?? const <String>[])
      normalizeAvCategoryName(evidence),
  }..remove('');
}

/// 挂载条目的分类串属不属于库分类 [categoryName]：分类
/// 串可能是「一级 · 二级」拼形，任一段命中对账名即归属；
/// 空分类不归属（不编造，宁可不进具体分类）。
bool hsckDbCategoryMatches(String categoryName, String itemCategory) {
  final names = hsckDbCategoryMatchNames(categoryName);
  if (names.isEmpty) return false;
  for (final part in itemCategory.split(RegExp(r'[·/|、,，;；]'))) {
    if (names.contains(normalizeAvCategoryName(part))) return true;
  }
  return false;
}

/// 分类名归一化（模糊匹配前处理）：小写、去掉空白与常见
/// 标点符号，只留字母数字与汉字，让「S-CUTE」与「scute」、
/// 「高清中字字幕」与「中文字幕」能在同一口径下比。
String normalizeAvCategoryName(String name) {
  final buffer = StringBuffer();
  for (final rune in name.trim().toLowerCase().runes) {
    final ch = String.fromCharCode(rune);
    final code = ch.codeUnitAt(0);
    final isWord =
        (code >= 0x30 && code <= 0x39) || // 0-9
        (code >= 0x61 && code <= 0x7a) || // a-z
        (code >= 0x4e00 && code <= 0x9fff); // 汉字
    if (isWord) buffer.write(ch);
  }
  return buffer.toString();
}

/// 最长公共子序列长度（名称模糊相似度用）。
int _lcsLength(String a, String b) {
  if (a.isEmpty || b.isEmpty) return 0;
  var prev = List<int>.filled(b.length + 1, 0);
  var curr = List<int>.filled(b.length + 1, 0);
  for (var i = 1; i <= a.length; i++) {
    for (var j = 1; j <= b.length; j++) {
      curr[j] = a[i - 1] == b[j - 1]
          ? prev[j - 1] + 1
          : (prev[j] > curr[j - 1] ? prev[j] : curr[j - 1]);
    }
    final swap = prev;
    prev = curr;
    curr = swap;
  }
  return prev[b.length];
}

/// 个别 MissAV 分类的业内别名（站内显示名之外、库分类名
/// 会用的叫法）：SIRO 是素人系厂牌，库里的「素人」类按这
/// 个别名归位（2026-11-29 用户令：分类里要有素人，MissAV
/// 框架里有素人类目就用它——框架里对应的就是 SIRO）。
const kMissavCategoryAliases = <String, List<String>>{
  'siro': ['素人'],
};

/// 每个 MissAV 分类的可匹配名（显示名 + tid 尾段 slug +
/// 别名，都归一化）：库分类名对着这组名做模糊匹配。
/// 分类的可匹配名全集（公开版，关联作品页给挂载库原生
/// 分类名对账用；口径与映射内部一致）。
List<String> missavMatchNames(MissavCategory category) =>
    _missavMatchNames(category);

List<String> _missavMatchNames(MissavCategory category) {
  final slug = category.tid.split('/').last;
  return {
    normalizeAvCategoryName(category.name),
    normalizeAvCategoryName(slug),
    for (final alias in kMissavCategoryAliases[category.tid] ?? const [])
      normalizeAvCategoryName(alias),
  }.where((name) => name.isNotEmpty).toList();
}

/// 「短名」集合（slug + 别名 + 归一化后不超过 8 字的显示
/// 名）：源名被候选名包含这一向只认短名——长拉丁显示名
/// （prestigepremium 这类）里偶然含着源名的子串（如
/// mium ⊂ premium）不是归属证据；h4610 ⊂ naughty4610
/// 走的是 slug、照样命中。
Set<String> _missavShortNames(MissavCategory category) {
  final slug = category.tid.split('/').last;
  return {
    normalizeAvCategoryName(slug),
    for (final alias in kMissavCategoryAliases[category.tid] ?? const [])
      normalizeAvCategoryName(alias),
    if (normalizeAvCategoryName(category.name).length <= 8)
      normalizeAvCategoryName(category.name),
  }.where((name) => name.isNotEmpty).toSet();
}

/// 名字里有没有汉字：相似度一步只对汉字名启用——汉字共
/// 字有语义，拉丁字母的公共子序纯属巧合（ssis 与
/// chinesesubtitle 的公共子序有 3 个字母，配过去就是
/// 乱塞，正是用户令禁的硬塞）。
bool _hasCjk(String value) =>
    value.runes.any((r) => r >= 0x4E00 && r <= 0x9FFF);

/// 库分类名 → MissAV 分类 tid 的名称模糊匹配（与站内分类
/// 名模糊查找同一原理：归一化后先精确、再包含、最后按
/// 最长公共子序列算相似度取最佳，阈值 0.6）。
///
/// 匹配不到回 null（不硬塞，调用方记未命中清单）。
/// 马赛克护栏：名字带「有码」不带「无码」的，绝不映射到
/// 名字带「无码」的分类（有码与无码在名称模糊下只差一字，
/// 相似度会很高，但归属恰好相反）；反之亦然。
String? missavTidForDbName(String dbName) {
  final source = normalizeAvCategoryName(dbName);
  if (source.isEmpty) return null;
  final sourceCoded = source.contains('有码') && !source.contains('无码');
  final sourceUncoded = source.contains('无码');
  bool blocked(MissavCategory category) {
    if (sourceCoded && category.name.contains('无码')) return true;
    if (sourceUncoded && category.name.contains('有码')) return true;
    return false;
  }

  // 1) 精确命中（显示名或 slug）。
  for (final category in kMissavCategories) {
    if (blocked(category)) continue;
    if (_missavMatchNames(category).contains(source)) return category.tid;
  }
  // 2) 包含命中（任一方包含另一方，候选名至少 2 字；取
  //    命中的候选名最长者，同长取框架靠前者）。源名被候
  //    选名包含这一向只认短名（见 _missavShortNames）。
  String? bestTid;
  var bestLength = 0;
  for (final category in kMissavCategories) {
    if (blocked(category)) continue;
    final shorts = _missavShortNames(category);
    for (final candidate in _missavMatchNames(category)) {
      if (candidate.length < 2) continue;
      final contained = source.contains(candidate);
      final containing =
          shorts.contains(candidate) && candidate.contains(source);
      if (contained || containing) {
        if (candidate.length > bestLength) {
          bestLength = candidate.length;
          bestTid = category.tid;
        }
      }
    }
  }
  if (bestTid != null) return bestTid;
  // 2.5) 数字后缀命中（厂牌代号）：h4610 / h0930 / c0930
  //    这类代号的身份就是尾部数字，与 MissAV slug
  //    （naughty4610 / naughty0930）的尾部数字完全一致
  //    即同厂。源名须是「至多 2 个字母 + 至少 3 位数字」
  //    的代号形，防普通词误中。
  final codeForm = RegExp(r'^[a-z]{0,2}(\d{3,})$').firstMatch(source);
  if (codeForm != null) {
    final digits = codeForm.group(1)!;
    for (final category in kMissavCategories) {
      if (blocked(category)) continue;
      final slugDigits = RegExp(
        r'(\d+)$',
      ).firstMatch(category.tid.split('/').last.toLowerCase());
      if (slugDigits != null && slugDigits.group(1) == digits) {
        return category.tid;
      }
    }
  }
  // 3) 相似度命中（只对汉字名，理由见 _hasCjk）：LCS /
  //    较短名长 ≥ 0.6 且 LCS ≥ 2，取分数最高者，同分取
  //    框架靠前者。
  if (!_hasCjk(source)) return null;
  String? similarTid;
  var bestScore = 0.0;
  for (final category in kMissavCategories) {
    if (blocked(category)) continue;
    for (final candidate in _missavMatchNames(category)) {
      if (!_hasCjk(candidate)) continue;
      final lcs = _lcsLength(source, candidate);
      if (lcs < 2) continue;
      final shorter = source.length < candidate.length
          ? source.length
          : candidate.length;
      final score = lcs / shorter;
      if (score >= 0.6 && score > bestScore) {
        bestScore = score;
        similarTid = category.tid;
      }
    }
  }
  return similarTid;
}

/// 数据库分类 → MissAV 框架的映射结果（按当前库现算：
/// 换一份库、分类变了，映射跟着重算）。
class MissavMapping {
  const MissavMapping({
    required this.mainsByTid,
    required this.brandsByTid,
    required this.unmatchedMains,
    required this.unmatchedBrands,
  });

  /// tid → 映射到该类的库主分类名清单（库内原序）。
  final Map<String, List<String>> mainsByTid;

  /// tid → 映射到该类的库厂牌键清单（小写番号前缀）。
  final Map<String, List<String>> brandsByTid;

  /// 没映射上的库主分类（名字 + 作品数，库内原序）：不硬
  /// 塞、不单独成行，其作品仍在时间轴总流里出。
  final List<({String name, int count})> unmatchedMains;

  /// 没映射上的库厂牌（键 + 作品数，库内原序）。
  final List<({String brand, int count})> unmatchedBrands;

  /// 某 MissAV 分类映射到的库主分类名（没有回空）。
  List<String> mainsFor(String tid) => mainsByTid[tid] ?? const [];

  /// 某 MissAV 分类映射到的库厂牌键（没有回空）。
  List<String> brandsFor(String tid) => brandsByTid[tid] ?? const [];

  /// 有没有任一项映射（时间轴/热门/索引类不看这个）。
  bool hasLocal(String tid) =>
      mainsFor(tid).isNotEmpty || brandsFor(tid).isNotEmpty;

  /// 整份映射是不是空的（库分类清单没读到/一条都没映射
  /// 上时为真）：调用方据此区分「映射还没就绪」与「这个
  /// 分类本地真没作品」，别把没就绪当没作品渲染成空态。
  bool get isEmpty => mainsByTid.isEmpty && brandsByTid.isEmpty;

  /// 映射指纹：内容变了指纹就变（页面据此判断要不要作废
  /// 旧筛选结果重查——映射是每次按当前库现算的，换库/兜
  /// 底态切换/迟到就绪都会让指纹变）。
  String get signature {
    final tids = <String>{...mainsByTid.keys, ...brandsByTid.keys}.toList()
      ..sort();
    return [
      for (final tid in tids)
        '$tid=${mainsFor(tid).join(',')}|${brandsFor(tid).join(',')}',
    ].join(';');
  }
}

/// 按库的主分类清单与厂牌清单现算映射（纯函数，页面与
/// 测试共用）。空名主分类跳过（那是未归类作品，不是一个
/// 分类）。
MissavMapping buildMissavMapping({
  required List<({String name, int count})> mains,
  List<({String brand, int count})> brands = const [],
}) {
  final mainsByTid = <String, List<String>>{};
  final brandsByTid = <String, List<String>>{};
  final unmatchedMains = <({String name, int count})>[];
  final unmatchedBrands = <({String brand, int count})>[];
  for (final main in mains) {
    final name = main.name.trim();
    if (name.isEmpty) continue;
    final tid = missavTidForDbName(name);
    if (tid == null) {
      unmatchedMains.add((name: name, count: main.count));
    } else {
      mainsByTid.putIfAbsent(tid, () => []).add(name);
    }
  }
  for (final facet in brands) {
    final brand = facet.brand.trim().toLowerCase();
    if (brand.isEmpty) continue;
    // 厂牌按展示名与键各试一次（展示名带大小写/符号，键是
    // 番号前缀；任一命中即可）。
    final tid =
        missavTidForDbName(brand) ?? missavTidForDbName(brand.toUpperCase());
    if (tid == null) {
      unmatchedBrands.add((brand: brand, count: facet.count));
    } else {
      brandsByTid.putIfAbsent(tid, () => []).add(brand);
    }
  }
  return MissavMapping(
    mainsByTid: mainsByTid,
    brandsByTid: brandsByTid,
    unmatchedMains: unmatchedMains,
    unmatchedBrands: unmatchedBrands,
  );
}

/// 厂商型 MissAV 分类的本地证据（2026-12-21 用户截图令
/// 「像这种分类看看数据库有没有，看看素人那边有没有」）：
/// 一本道/Caribbeancom/东京热这类无码厂作品在库里番号是
/// 日期码（022716-106），主分类是「日本无码/无码」、
/// 厂牌 facets 前 60 名里也没有它们——只认主分类名+厂牌
/// 前缀的映射必然落空，本地明明有上千部（yk90 实查：
/// Caribbeancom 标题/番号命中 1711 部、素人桶关联 1029
/// 部；一本道 1173/539；东京热 336/298）却取不出来，
/// 在线尾段一断就整页空。证据口径与名单厂商筛选同一套
/// （kActressMakers 三路证据）：番号厂牌前缀 + 标题带厂
/// 商名，本地取数时与映射主分类/厂牌 OR 并入；素人桶名
/// 下的作品同样命中（不按演员关联过滤，库里有就出）。
({List<String> brands, List<String> titleKeywords}) missavMakerEvidence(
  String tid,
) {
  // 框架里有、厂商表里没有的几家补齐；Caribbeancompr 单
  // 独成类只认自己的证据，不与 Caribbeancom 混。
  const extra = <String, ({List<String> brands, List<String> titleKeywords})>{
    'caribbeancompr': (
      brands: ['caribbeancompr'],
      titleKeywords: ['caribbeancompr'],
    ),
    'madou': (brands: ['madou'], titleKeywords: ['麻豆传媒', 'madou']),
    'twav': (brands: ['twav'], titleKeywords: ['twav']),
    'furuke': (brands: ['furuke'], titleKeywords: ['furuke']),
  };
  final hit = extra[tid];
  if (hit != null) return hit;
  final maker = actressMakerOf(tid);
  if (maker == null) return (brands: const [], titleKeywords: const []);
  return (brands: maker.brandPrefixes, titleKeywords: maker.titleKeywords);
}
