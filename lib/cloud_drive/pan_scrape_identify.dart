/// 网盘刮削识别层：文件名 → 分型 + 钥匙（番号/cid/片名）。
///
/// 顺序照调查口径（xiuxian_scraper_survey_20261128 §3.1/§4.2）：
/// 先剥噪声（ignore 词表＋正则：分辨率/编码/发布组/站点广告
/// 域名），再按形态分型——FC2、无码、有码番号、连写 cid、
/// 国产、普通影视，各走各链。番号提取复用既有
/// [panCoverExtractCode]（星辰115 提取器等价实现＋窄口径救
/// 援），不另写第二套番号规则；本层只补它不覆盖的形态判别
/// （无码标记、连写 cid、国产前缀）与 DMM cid 换算。
library;

import '../actress/actress_models.dart';
import 'cloud_cover_scrape.dart';
import 'cloud_filename.dart';
import 'pan_scrape_actress.dart';

/// 刮削分型（决定走哪条站点链）。
enum PanScrapeKind {
  /// 普通影视（剧名+季集+年份，走 TMDB→豆瓣）。
  film,

  /// 有码番号（字母-数字）。
  coded,

  /// 无码（无码前缀厂牌或文件名带无码标记）。
  uncensored,

  /// FC2（FC2-PPV-数字）。
  fc2,

  /// 连写 cid（无横杠的 DMM content_id 形态，如 ssni00321、
  /// 259luxu0123、h_1234abcd00012）。
  cid,

  /// 国产（麻豆系等国产前缀/标记）。
  domestic,

  /// 裸女优名（文件夹名就是人名，如 麻美ゆま／桜空もも／
  /// Asami Yuma：无番号无片名特征——先走女优名匹配（演员
  /// 库→JavDB），匹配不上再当片名走影视链，见服务层）。
  actress,
}

/// 识别结果：分型 + 该型的刮削钥匙 + 影视解析（film 型用）。
class PanScrapeIdentity {
  const PanScrapeIdentity({
    required this.kind,
    required this.rawName,
    this.code,
    this.cid,
    this.parsed,
    this.actressName,
    this.studio,
  });

  final PanScrapeKind kind;

  /// 原始文件名/文件夹名（展示回落用，一个字不改）。
  final String rawName;

  /// 番号（coded/uncensored/fc2 型；大写横杠形态）。
  final String? code;

  /// DMM content_id（cid 型为识别出的连写值；coded 型可由
  /// [dmmCidForCode] 换算，不在此存）。
  final String? cid;

  /// 普通影视的文件名解析（film 型；其余型为 null）。
  final ParsedCloudFileName? parsed;

  /// 裸女优名（actress 型；剥噪声与编号后缀后的人名，匹配
  /// 与稳定钥匙都用它）。

  final String? actressName;

  /// 日期番号厂商（carib/1pon/paco/heyzo/10musume/kin8）：
  /// 092926-001-CARIB 这类后缀/前缀厂商词（12.92）。裸日期
  /// 番号同号不同厂商是不同作品，稳定钥匙与在线查询都靠它
  /// 区分；非日期番号为 null。
  final String? studio;

  /// 链键（对 PanScrapeSettings.chains 的键；actress 型不走
  /// 站点链——服务层先跑女优名匹配，匹配不上才转 film 链，
  /// 故本键只作标记，不对应 settings 里的链）。
  String get chainKey => switch (kind) {
    PanScrapeKind.film => 'film',
    PanScrapeKind.coded => 'coded',
    PanScrapeKind.uncensored => 'uncensored',
    PanScrapeKind.fc2 => 'fc2',
    PanScrapeKind.cid => 'cid',
    PanScrapeKind.domestic => 'domestic',
    PanScrapeKind.actress => 'actress',
  };

  /// 缓存/去重用的稳定钥匙：番号型用番号、cid 用 cid、
  /// film 用归一剧名+年份+季、actress 用剥后人名折叠键。
  String get stableKey {
    switch (kind) {
      case PanScrapeKind.coded:
      case PanScrapeKind.uncensored:
      case PanScrapeKind.fc2:
        return studio == null
            ? 'code:${code ?? ''}'
            : 'code:${code ?? ''}@$studio';
      case PanScrapeKind.cid:
        return 'cid:${cid ?? ''}';
      case PanScrapeKind.domestic:
        // 无番号的国产（只有厂牌词）：退到 film 形钥匙按
        // 标题区分——旧口径恒为 'code:'，所有无番号国产
        // 共用一把钥匙，墙上塌成一卡、缓存互相顶掉。
        if ((code ?? '').isEmpty) {
          return 'film:${parsed?.normalizedKey ?? ''}|${parsed?.year ?? ''}|${parsed?.season ?? ''}|${parsed?.episode ?? ''}';
        }
        return 'code:$code';
      case PanScrapeKind.actress:
        final keys = panActressNameKeys(actressName ?? rawName);
        return 'actress:${keys.isEmpty ? '' : keys.first}';
      case PanScrapeKind.film:
        // 带集号：同季每集各一把钥匙，不再塌成一卡/共用
        // 一份缓存（无集号的电影集段为空，与旧钥匙同形多
        // 一段空尾，墙面解析兼容）。
        return 'film:${parsed?.normalizedKey ?? ''}|${parsed?.year ?? ''}|${parsed?.season ?? ''}|${parsed?.episode ?? ''}';
    }
  }
}

/// 无码厂牌前缀（调查 §1.1/§3.2：AVSOX 无码专站覆盖的厂牌
/// 与 AVDC 无码路由表）。命中即无码型，不等「无码」字样。
const panUncensoredPrefixes = {
  '1PONDO',
  '1PON',
  'CARIBBEANCOM',
  'CARIB',
  'CARIBBEAN',
  'HEYZO',
  '10MUSUME',
  'PACOPACOMAMA',
  'PACO',
  'TOKYOHOT',
  'TOKYO-HOT',
  'XXXAV',
  'XXX-AV',
  'KIN8',
  'H4610',
  'H0930',
  'C0930',
  'H0930PLA',
  'MESUVI',
  'SM3D2DBD',
  'FC2',
};

/// 国产前缀/标记（MDCx 国产三站 cnmdb/madouqu/mdtv 覆盖的
/// 麻豆系番号形态）。
const panDomesticPrefixes = {'MD', 'MKY', 'PMC', 'MAD', 'MDX', 'MDHG'};

/// 国产成人厂牌词表（2026-11-28 20:16 追加令：国产多无番
/// 号，识别走中文标题/厂商特征）：收录的是公开可查的国产
/// 成人厂牌名（麻豆/天美/星空/果冻/兔子先生/蜜桃/香蕉/
/// 草莓/糖心/精东/皇家华人/爱豆/SWAG/JVID/91传媒 等），
/// 标题含其一即判国产成人型。词表来源＝业内公开厂牌名录
/// 与 MDCx 国产爬虫（madouqu/mdtv/cnmdb）的覆盖对象；查
/// 不到出处的野词不收，避免误判普通影视。
const panDomesticBrandWords = [
  '麻豆传媒',
  '麻豆',
  '天美传媒',
  '星空传媒',
  '果冻传媒',
  '兔子先生',
  '蜜桃传媒',
  '香蕉传媒',
  '草莓传媒',
  '糖心',
  '精东影业',
  '精东',
  '皇家华人',
  '爱豆传媒',
  '91传媒',
  'SWAG',
  'JVID',
  '西瓜传媒',
  '葡萄传媒',
  '乐播传媒',
];

/// 标题是否带国产厂牌特征。
bool panHasDomesticBrand(String name) {
  final upper = name.toUpperCase();
  for (final word in panDomesticBrandWords) {
    if (upper.contains(word.toUpperCase())) return true;
  }
  return false;
}

/// 站点广告/噪声域名正则（JavSP 的 ignore 思路，调查 §1.2：
/// 番号提取前先剥站点广告）。匹配独立出现的域名片段。
final _adDomainPattern = RegExp(
  r'[\w-]+(?:\.[\w-]+)*\.(?:com|net|org|cc|xyz|tv|la|app|club|site|info|io|me|co)(?:\.cn)?',
  caseSensitive: false,
);

/// 发布噪声词（在 cloud_filename 的发布标签之外，补成人资源
/// 圈常见词：素人/无码/流出/广告尾巴等——只剥独立成词者）。
final _noiseTokens = <RegExp>[
  RegExp(
    r'(?:^|[\s._\-－—\[\]()（）])(uncensored|leak|leaked|无码|有码|破解|流出|字幕|中文字幕|中文配音|高清|超清|原版|完整版|未删减)(?=$|[\s._\-－—\[\]()（）])',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(720p|1080p|2160p|480p|4k|8k|fhd|uhd|hd|sd)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(x264|x265|h264|h265|hevc|avc|aac|mp4|mkv|avi|wmv|ts|rmvb)\b',
    caseSensitive: false,
  ),
  // @域名才剥（@后带点）：@SNOS-397 / @OFJE588 是 @+番号，
  // 要留给提码；以前 `@[\w.-]+` 把 @番号整个吃掉。
  RegExp(r'[@＠][\w-]+\.[\w.-]+'),
];

/// 剥噪声：去扩展名、广告域名、方括号段、噪声词。番号提取与
/// 分型都在剥后文本上做（调查 §3.1「ignore 词表先剥」）。
String panStripNoise(String name) {
  var text = name.trim();
  final dot = text.lastIndexOf('.');
  if (dot > 0) text = text.substring(0, dot);
  text = text.replaceAll(RegExp(r'\[[^\[\]]*\]'), ' ');
  text = text.replaceAll(RegExp(r'【[^】]*】'), ' ');
  text = text.replaceAll(_adDomainPattern, ' ');
  for (final token in _noiseTokens) {
    text = text.replaceAll(token, ' ');
  }
  return text.replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// 连写 cid 识别：无横杠的字母数字连写，且符合 DMM
/// content_id 常见形态——
/// 1. `h_` 前缀型：h_1234abcd00012（厂商数字码+字母+数字）；
/// 2. 数字前缀系列：259luxu0123、300mium-…（3 位数字+字母+
/// 数字，MGStage 素人系）；
/// 3. 字母前缀连写：ssni00321、midv00123（字母 2–8 位+数字
/// 4–6 位、数字带前导零或总长 ≥7）——与普通英文单词区分
/// 的关键是尾部数字长度与前导零。
String? panExtractCid(String strippedName) {
  final compact = strippedName.toUpperCase().replaceAll(
    RegExp(r'[\s._-]+'),
    '',
  );
  final hForm = RegExp(
    r'^(H_\d{3,5}[A-Z]{2,8}\d{3,6})$',
  ).firstMatch(strippedName.toUpperCase().replaceAll(RegExp(r'[\s.]+'), ''));
  if (hForm != null) return hForm.group(1)!.toLowerCase();
  final numericPrefix = RegExp(
    r'^(\d{3}[A-Z]{3,8}\d{3,5})(?!\d)',
  ).firstMatch(compact);
  if (numericPrefix != null) return numericPrefix.group(1)!.toLowerCase();
  final alphaPrefix = RegExp(
    r'^([A-Z]{2,8})(0\d{3,5}|\d{5,6})$',
  ).firstMatch(compact);
  if (alphaPrefix != null) {
    return '${alphaPrefix.group(1)!.toLowerCase()}${alphaPrefix.group(2)!}';
  }
  return null;
}

/// 渠道前缀救援：名字以「0 开头 3 位序号＋字母」打头时，用
/// [actressCanonicalCode] 的规范形作番号候选；规范形不是标准
/// 番号形态（字母头-数字尾 / FC2 形）时不认，回 null 交回后
/// 续分型。本函数只决定「要不要问规范形」，归一规则全在规
/// 范形函数里，刮削侧不另立规则。
String? _prefixedCanonicalRescue(String stripped) {
  final upper = stripped.toUpperCase();
  if (!RegExp(r'^0\d{2}[A-Z]').hasMatch(upper)) return null;
  final canon = actressCanonicalCode(upper);
  if (canon.startsWith('FC2-')) return canon;
  if (RegExp(r'^[A-Z][A-Z0-9]*-\d{2,8}$').hasMatch(canon)) return canon;
  return null;
}


/// 系统/分类文件夹名（12.92）：云下载/全部/最近接收这类是网盘
/// 系统夹或分类夹，绝不是女优名——日志里 partial 的
/// actresses=云下载 就是父夹名被当女优。识别与父夹兜底共用。
const panSystemFolderNames = {
  '云下载', '全部', '最近接收', '影音娱乐', '有码', '无码', '欧美',
  '国产', '合辑', '合集', '电影', '电视剧', '动漫', '综艺', '纪录片',
  '短剧', '直播', '我的收藏', '收藏', '最近观看', '继续观看',
  '最近加入', '未识别', '广告', '其他', '文件夹', '下载', '云盘',
  '网盘', '视频', '影视', '素人', '女优', '女优作品', 'fc2',
  'all', 'downloads', 'download', 'movies', 'movie', 'videos',
  'video', 'recent', 'favorites', 'favorite',
};

bool panIsSystemFolderName(String name) =>
    panSystemFolderNames.contains(name.trim().toLowerCase());

/// 日期番号厂商词 → 厂商键（12.92 加勒比/一本道/Paco）：
/// 文件名后缀（092926-001-CARIB）或前缀（1PONDO-092226_001、
/// Carib-072915-932）都认。JavDB 番号形态带厂商全名
/// （CARIBBEANCOM-092926-001 / 1PONDO-092226_001 /
/// PACOPACOMAMA-092926_100），查询变体见适配器。
const panDateCodeStudios = <String, String>{
  'CARIBBEANCOM': 'carib',
  'CARIBBEAN': 'carib',
  'CARIB': 'carib',
  '1PONDO': '1pon',
  '1PON': '1pon',
  'PACOPACOMAMA': 'paco',
  'PACO': 'paco',
  'HEYZO': 'heyzo',
  '10MUSUME': '10musume',
  'KIN8': 'kin8',
};

/// 厂商键 → 显示名（partial 进墙的 maker 字段）。
const panStudioLabels = <String, String>{
  'carib': '加勒比',
  '1pon': '一本道',
  'paco': 'Paco',
  'heyzo': 'HEYZO',
  '10musume': '天然むすめ',
  'kin8': '金8天国',
};

/// 日期番号形态：MMDDYY-XXX 或 MMDDYY_XXX（6 位日期+3 位序号）。
final panDateCodePattern = RegExp(r'(\d{6})[-_](\d{3})(?!\d)');

/// 从文件名认日期番号厂商：必须同时有日期番号形态与厂商词
/// （独立成词，前缀/后缀均可），只有日期没厂商不猜。
String? panDateCodeStudio(String rawName) {
  if (!panDateCodePattern.hasMatch(rawName)) return null;
  final upper = rawName.toUpperCase();
  for (final entry in panDateCodeStudios.entries) {
    if (RegExp(
      '(?<![A-Z0-9])${entry.key}(?![A-Z0-9])',
    ).hasMatch(upper)) {
      return entry.value;
    }
  }
  return null;
}

/// 主识别：文件名/文件夹名 → 分型与钥匙。
PanScrapeIdentity panIdentify(String rawName) {
  final stripped = panStripNoise(rawName);
  final upper = stripped.toUpperCase();

  // 1) 番号提取（既有提取器，内含 FC2/HEYZO/日期素人等形态）。
  // 归一收敛（2026-11-29 番号归一批口径）：提取到的番号一律
  // 过唯一的 [actressCanonicalCode] 定形为 bare 形（渠道序号
  // 前缀 001hmnf-071 → HMNF-071），刮削侧不自写第二份归一；
  // 提取器提不到时走 [_prefixedCanonicalRescue]（连写前缀形
  // 001HMNF071 提取器不认）。连写 cid 文法（259luxu 等数字
  // 厂牌本体）不经此口——其判别在下方 panExtractCid，不受
  // 归一影响（与番号归一批报告 §三⑦ 口径一致）。
  // 0) 日期番号＋厂商词（12.92）：092926-001-CARIB /
  // 092226_001-1PON / 092926_100-PACO。后缀厂商以前被剥掉、
  // 只剩裸日期走有码链 139 站全落空；现认厂商、走无码链，
  // code 保留裸日期形（本地库键），厂商进 studio 区分同号。
  final studio = panDateCodeStudio(rawName);
  if (studio != null) {
    final m = panDateCodePattern.firstMatch(rawName)!;
    return PanScrapeIdentity(
      kind: PanScrapeKind.uncensored,
      rawName: rawName,
      code: '${m.group(1)}-${m.group(2)}',
      studio: studio,
    );
  }
  var code = panCoverExtractCode(rawName);
  if (code != null && code.isNotEmpty) {
    code = actressCanonicalCode(code);
  } else {
    code = _prefixedCanonicalRescue(stripped);
  }
  if (code != null && code.isNotEmpty) {
    if (code.startsWith('FC2')) {
      return PanScrapeIdentity(
        kind: PanScrapeKind.fc2,
        rawName: rawName,
        code: code,
      );
    }
    // 国产厂牌词优先于番号前缀分型：带厂牌的国产片哪怕
    // 有自编番号（星空 XK- 等）也归国产成人链，不串有码链。
    if (panHasDomesticBrand(rawName)) {
      return PanScrapeIdentity(
        kind: PanScrapeKind.domestic,
        rawName: rawName,
        code: code,
        parsed: parseCloudFileName(rawName),
      );
    }
    final prefix = code.split('-').first;
    if (panDomesticPrefixes.contains(prefix)) {
      return PanScrapeIdentity(
        kind: PanScrapeKind.domestic,
        rawName: rawName,
        code: code,
        parsed: parseCloudFileName(rawName),
      );
    }
    // 无码判别：厂牌前缀命中，或原名带无码标记（-U/UC 后缀、
    // UNCENSORED/无码 字样——提取器会把 -UC 吃掉，故查原名）。
    final uncensoredMarked =
        RegExp(r'uncensored|无码', caseSensitive: false).hasMatch(rawName) ||
        RegExp(
          r'[-_](UC|U)(?=[-_\s.]|$)',
          caseSensitive: false,
        ).hasMatch(upper);
    if (panUncensoredPrefixes.contains(prefix) || uncensoredMarked) {
      return PanScrapeIdentity(
        kind: PanScrapeKind.uncensored,
        rawName: rawName,
        code: code,
      );
    }
    return PanScrapeIdentity(
      kind: PanScrapeKind.coded,
      rawName: rawName,
      code: code,
    );
  }

  // 2) 连写 cid（番号提取器不认无横杠形态）。
  final cid = panExtractCid(stripped);
  if (cid != null) {
    return PanScrapeIdentity(
      kind: PanScrapeKind.cid,
      rawName: rawName,
      cid: cid,
    );
  }

  // 3) 国产标记（无标准番号形态时按词判）。
  if (panHasDomesticBrand(rawName)) {
    return PanScrapeIdentity(
      kind: PanScrapeKind.domestic,
      rawName: rawName,
      parsed: parseCloudFileName(rawName),
    );
  }

  // 4) 裸女优名：无番号无 cid、不是国产，也不是带年份／季集
  // 的影视——先认人名（演员库→JavDB），认不出服务层再当片
  // 名走影视链。文件夹名是人名的报障（2026-12-10）就卡在
  // 这里：以前没有这一型，人名直接掉进下面的 film。
  final parsed = parseCloudFileName(rawName);
  if (!panIsSystemFolderName(stripped) &&
      panLooksLikeBarePersonName(stripped, parsed)) {
    return PanScrapeIdentity(
      kind: PanScrapeKind.actress,
      rawName: rawName,
      parsed: parsed,
      actressName: panStripActressName(rawName),
    );
  }

  // 5) 普通影视：文件名解析（剧名/季集/年份）。
  return PanScrapeIdentity(
    kind: PanScrapeKind.film,
    rawName: rawName,
    parsed: parsed,
  );
}

/// 祖先文件夹里的番号身份（2026-12-15 未识别 511 定根）：
/// 离线入库的正片文件名常是站点域名＋乱码尾巴
/// （`hhd800.com@498DDHP123.mp4`），番号只在父/祖父文件夹名
/// 里（`SNOS-472-C …/hash子夹/正片.mp4`）。只按文件名识别会
/// 把正片判 film/广告品牌、终局未识别甚至被处置移走；父夹
/// 番号是用户/离线任务自己分的归属，与父夹女优名同口径透
/// 传。由近到远查 folderName 与 folderPath 各段，首个带
/// code/cid 的非 film/actress 身份即认；都没有回 null。
PanScrapeIdentity? panAncestorCodeIdentity(
  String folderName,
  String folderPath,
) {
  final candidates = <String>[
    folderName,
    ...folderPath.split('/').reversed,
  ];
  final seen = <String>{};
  for (final candidate in candidates) {
    final name = candidate.trim();
    if (name.isEmpty || !seen.add(name)) continue;
    if (panIsSystemFolderName(name)) continue;
    final identity = panIdentify(name);
    if (identity.kind == PanScrapeKind.film ||
        identity.kind == PanScrapeKind.actress) {
      continue;
    }
    if ((identity.code ?? '').isNotEmpty ||
        (identity.cid ?? '').isNotEmpty) {
      return identity;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// 番号 → DMM cid 换算（DMM 高清封面升级链的钥匙，调查 §3.3）
// ---------------------------------------------------------------------------

/// 特殊前缀映射：默认规则（小写前缀＋数字补零至 5 位）不成立
/// 的系列。结构照 MDCx dmm 爬虫的 cid 生成口径建表：值是
/// 「cid 前缀」，数字段仍按补零规则拼。未逐字取到 MDCx 全量
/// 前缀表（其表内嵌在各爬虫代码里、无独立数据文件），本表
/// 收录的是可由公开样本验证的常见系列＋规则推导，报告里已
/// 标注来源口径。
const panDmmCidPrefixOverrides = <String, String>{
  // S1 系旧作 cid 用 ssni/ssni 数字段 3 位起，样本 SSIS-001 →
  // ssis00001 已实拉验证（2026-11-28 本机 pics.dmm.co.jp 200）。
  'SSIS': 'ssis',
  // TMA/民间连写系：数字段不补到 5 位、保持 3 位的已知系列。
  'T28': 't28',
  'MKBD': 'mkbd',
};

/// 数字段补零位数特例（默认 5 位）。
const panDmmCidDigitWidthOverrides = <String, int>{'T28': 3, 'MKBD': 4};

/// 番号 → DMM content_id。换算不出（无标准番号形态）回 null。
/// 规则：前缀小写（或查特例表）＋数字段补零至 5 位（或特例
/// 位数）。例：SSIS-001 → ssis00001、MIDV-123 → midv00123
/// （调查 §1.1 的 DMM 映射例）。
String? dmmCidForCode(String code) {
  final match = RegExp(
    r'^([A-Z]+)-(\d+)$',
  ).firstMatch(code.trim().toUpperCase());
  if (match == null) return null;
  final prefix = match.group(1)!;
  final digits = match.group(2)!;
  final cidPrefix = panDmmCidPrefixOverrides[prefix] ?? prefix.toLowerCase();
  final width = panDmmCidDigitWidthOverrides[prefix] ?? 5;
  final padded = digits.length >= width ? digits : digits.padLeft(width, '0');
  return '$cidPrefix$padded';
}

/// DMM 官方图床封面地址（调查 §3.3：awsimgsrc/pics 直链，
/// 竖版 ps/pl 与横版 pl 的命名口径——pl=大图横版约
/// 2184×1469 级、ps=竖版海报）。
String dmmCoverUrl(String cid) =>
    'https://pics.dmm.co.jp/digital/video/$cid/${cid}pl.jpg';

String dmmPosterUrl(String cid) =>
    'https://pics.dmm.co.jp/digital/video/$cid/${cid}ps.jpg';

/// 占位图过滤（MDCx 口径，调查 §3.3）：宽 < 700 的图视为
/// 占位/低清，不认作真封面。
const int panMinRealCoverWidth = 700;

/// 从图片字节头读宽高（JPEG SOF / PNG IHDR / GIF 头，纯解析
/// 不解码整图）：读不出回 null。供 DMM 直链图的占位过滤用。
({int width, int height})? panImageSizeOf(List<int> bytes) {
  if (bytes.length >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    final width =
        (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
    final height =
        (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
    return (width: width, height: height);
  }
  if (bytes.length >= 10 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
    var i = 2;
    while (i + 8 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = bytes[i + 1];
      if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) {
        final height = (bytes[i + 5] << 8) | bytes[i + 6];
        final width = (bytes[i + 7] << 8) | bytes[i + 8];
        return (width: width, height: height);
      }
      final length = (bytes[i + 2] << 8) | bytes[i + 3];
      if (length < 2) break;
      i += 2 + length;
    }
  }
  return null;
}
