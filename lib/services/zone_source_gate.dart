import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'source_registry.dart';

/// 源按区域区分的切换决策（2026-12-01 用户定版，游戏版同批；
/// 2026-12-02 补小说 / 听书两区，用户重申「各区域的源都可以切换、
/// 各有各的源都在各自区域显示站点列表」；同日续补漫画区——
/// 用户点名「漫画没有站点列表弹窗切换」，按小说 / 听书同一套接法
/// 补齐，不另造形态）。
///
/// 定版原话：影视、小说、听书、短剧源要区分，哪个区域就显示哪个
/// 区域的源；没有源的区，点头像切换源不弹列表。
///
/// 本文件是**全仓唯一的区判据单点**：哪个源属于哪个区、某区要不要
/// 弹切换列表、头像点按去哪个区的切换面，都在这里判，调用点不许
/// 各写一套（切换名单与各区站点列表共用同一份判据）。这里只放
/// 决策与判据（纯函数，可单测），不碰切换的持久化与高亮本身
/// （那些各调用点按既有形态保留）。
///
/// 1. [shouldOpenZoneSourcePicker]——某区要不要弹切换列表：
///    可切换的源数为 0、或只有当前在用这一个时不弹空列表，
///    但必须明示原因（[zoneSourcePickerUnavailableHint]），不许
///    点了没反应（2026-12-14 鸿蒙群反馈：影视区恒停默认站、
///    点切换无反应，用户无从知道是没站可切还是坏了）；
///    ≥2 才有「切」可言。计数口径必须是弹窗实际要列的整张
///    站表（含海阔插件区站），只数登记表那部分会在空壳模式
///    （内置影视站摘除、只剩海阔站）误判「没站可切」把弹窗
///    吞掉——首页影视入口曾漏数海阔站，影视页同弹窗数的是
///    整表，两处口径不许再分叉。
/// 2. [homeAvatarSiteActionForTabLabel]——首页头像点按按当前分类
///    分流到哪个区的切换面：影视 / 短剧 / 小说 / 听书 / 漫画五区
///    各有自己的切换面（站表在组表处按本文件的区判据过滤好）；
///    推荐 / 漫剧的内容源就是短剧站，沿用短剧切换面；网盘无站源
///    切换概念，头像弹离线面板（2026-12-12 用户令：网盘弹窗
///    与各区站点列表不一样，里面是离线输入框）。
/// 3. 阅读区判据（[ReadingZone] 起）：核心阅读站按登记类型
///    （coreReadingKinds）归区、登记条目按 contentType 归区；成人
///    源不硬藏——核心成人阅读站全部可见（门禁已删，空壳版去游戏，
///    2026-12-10），导入条目照影视区规矩全数进名单。

/// 某区的切换列表要不要弹：可切换源数 ≥2 才弹。
///
/// 「可切换源数」由调用点按本区过滤后的站表长度传进来（影视走
/// `videoZoneSiteEntries`、短剧走 `_shortDramaPickerSites`、小说 /
/// 听书 / 漫画走 `readingZoneSiteEntries`，阅读区站表含「多源合并」
/// 默认项、算一个可选项），这里只做计数决策，不猜站名、不查登记表。
bool shouldOpenZoneSourcePicker(int switchableCount) => switchableCount > 1;

/// 切换列表弹不了时给用户看的原因（纯函数）：站数为 0 与只有
/// 当前一站分开说清，并指路去插件市场装站 / 导入站源。调用点
/// 在 [shouldOpenZoneSourcePicker] 为假时必须把这句亮出来
/// （SnackBar 即可），不许静默返回。
String zoneSourcePickerUnavailableHint({
  required String zoneLabel,
  required int switchableCount,
  String? currentSiteName,
}) {
  const guide = '去「我的」插件市场安装站点（或内置核心），或导入站源后再切换';
  if (switchableCount <= 0) {
    return '$zoneLabel区还没有可切换的站点，$guide';
  }
  final name = currentSiteName?.trim();
  if (name != null && name.isNotEmpty) {
    return '$zoneLabel区现在只有「$name」一个站点，没有其他站可切，$guide';
  }
  return '$zoneLabel区现在只有一个站点，没有其他站可切，$guide';
}

/// 首页头像点按的去向：切影视站 / 切短剧站 / 切小说源 / 切听书源 /
/// 切漫画源 / 网盘离线面板 / 不弹（无切换面）。
enum HomeAvatarSiteAction { film, drama, novel, audio, comic, pan, none }

/// 按首页分类名决定头像点按去向（纯函数）。
///
/// - 影视 → 影视区切换面（影视站表）；
/// - 短剧、推荐、漫剧 → 短剧区切换面：推荐页短剧流与漫剧内容都
///   来自当前短剧站，头像切的就是它，不算混区；
/// - 小说 → 小说区切换面（小说源站表，见 `readingZoneSiteEntries`）；
/// - 听书 → 听书区切换面（听书源站表）；
/// - 漫画 → 漫画区切换面（漫画源站表）；
/// - 网盘 → 离线面板弹窗：网盘没有站源切换概念，不弹站点列表
///   （绝不误弹短剧站表，旧实现除影视外一律弹短剧表是混列
///   根源），弹窗形态与站点列表同款，内容是离线输入框＋
///   种子扫描＋配额/任务（2026-12-12 用户令）；
/// - 其余（含 null / 未知标签）→ 不弹。
HomeAvatarSiteAction homeAvatarSiteActionForTabLabel(String? label) =>
    switch (label) {
      '影视' => HomeAvatarSiteAction.film,
      '短剧' || '推荐' || '漫剧' => HomeAvatarSiteAction.drama,
      '小说' => HomeAvatarSiteAction.novel,
      '听书' => HomeAvatarSiteAction.audio,
      '漫画' => HomeAvatarSiteAction.comic,
      '网盘' => HomeAvatarSiteAction.pan,
      _ => HomeAvatarSiteAction.none,
    };

/// 阅读形态的三区：小说区、听书区与漫画区（漫画 2026-12-02 续补，
/// 与小说 / 听书同一套判据、组表与消费形态）。
enum ReadingZone { novel, audio, comic }

extension ReadingZoneFacts on ReadingZone {
  /// 区显示名（与首页分类名一致）。
  String get label => switch (this) {
    ReadingZone.novel => '小说',
    ReadingZone.audio => '听书',
    ReadingZone.comic => '漫画',
  };

  /// 本区的代表内容类型（组表与卡片映射用）：小说是 novel、
  /// 听书是 audio、漫画是 comic。归区口径见
  /// [readingZoneAcceptsContentType]。
  ContentType get contentType => switch (this) {
    ReadingZone.novel => ContentType.novel,
    ReadingZone.audio => ContentType.audio,
    ReadingZone.comic => ContentType.comic,
  };

  /// 核心阅读站登记类型键（coreReadingKinds 的值）。
  String get coreKindKey => switch (this) {
    ReadingZone.novel => 'novel',
    ReadingZone.audio => 'audio',
    ReadingZone.comic => 'comic',
  };

  /// 本区「当前源」选择的持久化键（一区一把，互不干扰；影视走
  /// `video_zone_site_id`、短剧走 DramaSitePreferences，同款形态）。
  String get preferenceKey => switch (this) {
    ReadingZone.novel => 'novel_zone_site_id',
    ReadingZone.audio => 'audio_zone_site_id',
    ReadingZone.comic => 'comic_zone_site_id',
  };
}

/// 某内容类型属不属于这个阅读区（纯函数）：小说只收 novel；
/// 听书只收 audio；漫画只收 comic；其余（video / mixed / music
/// 等）不收——音乐 2026-12-17 用户令全删，music 分型只作哨兵
/// 把存量/市场音乐站挡在各区名单外，不再有音乐入口
/// ——mixed 不归任何阅读区：区名单按区归位，mixed 的归属判据不在
/// 类型上（详情页「换源」按内容找源是另一回事，那边口径不动）。
bool readingZoneAcceptsContentType(ReadingZone zone, ContentType type) =>
    switch (zone) {
      ReadingZone.novel => type == ContentType.novel,
      ReadingZone.audio => type == ContentType.audio,
      ReadingZone.comic => type == ContentType.comic,
    };

/// 登记条目属不属于这个阅读区的切换名单（纯函数）：
/// 已启用、内容类型归本区、且是引擎可消费的源（py / jar / js /
/// xbpq / legado 导入或远程配置行——与详情页换源的
/// `engineSwitchCandidates` 同一份可消费口径，保证名单里每个源
/// 点开都能真消费，不列只登记不能用的行）。
/// 混合源分类前缀判型（2026-12-20 用户发图：禁漫天堂
/// 「漫画小说视频」comic·分类出现在小说页签）：分类名/id 带
/// `comic·`/`novel·`/`audio·`/`video·`（或中文区名）前缀的，
/// 该分类只属于对应区。无前缀回 null（普通单型源）。
ContentType? categoryZoneType(String label) {
  final text = label.trim();
  final match = RegExp(
    r'^([A-Za-z]+|小说|漫画|听书|有声|视频|影视|短剧)\s*[·・:：]',
  ).firstMatch(text);
  if (match == null) return null;
  return switch (match.group(1)!.toLowerCase()) {
    'comic' || '漫画' => ContentType.comic,
    'novel' || '小说' => ContentType.novel,
    'audio' || '听书' || '有声' => ContentType.audio,
    'video' || '视频' || '影视' || '短剧' => ContentType.video,
    _ => null,
  };
}

/// 一条登记行已提取分类里出现的区类型集合（混合源分流依据）。
Set<ContentType> entryCategoryZoneTypes(SourceEntry entry) {
  final raw = entry.extra['extractedCategories'];
  final types = <ContentType>{};
  if (raw is List) {
    for (final item in raw) {
      if (item is! Map) continue;
      for (final key in const ['name', 'id']) {
        final type = categoryZoneType('${item[key] ?? ''}');
        if (type != null) types.add(type);
      }
    }
  }
  return types;
}

/// 站名自报多区（如「禁漫天堂（漫画小说视频）」）的区集合：
/// 分类还没提取到时靠它让混合源在各区名单都出现，提取后
/// 以分类前缀为准。只认同时出现两个以上区词的站名。
Set<ContentType> entryNameZoneTypes(SourceEntry entry) {
  final types = <ContentType>{
    if (entry.name.contains('漫画')) ContentType.comic,
    if (entry.name.contains('小说')) ContentType.novel,
    if (entry.name.contains('听书') || entry.name.contains('有声'))
      ContentType.audio,
    if (entry.name.contains('视频') || entry.name.contains('影视'))
      ContentType.video,
  };
  return types.length >= 2 ? types : const {};
}

/// 混合源分类按区分流：分类带区前缀时只留本区分类（comic·
/// 只进漫画区、不进小说区）；无前缀的普通源原样返回。
List<DramaSiteCategory> filterCategoriesForContentType(
  List<DramaSiteCategory> categories,
  ContentType type,
) {
  final hasPrefixed = categories.any(
    (c) => categoryZoneType(c.name) != null || categoryZoneType(c.id) != null,
  );
  if (!hasPrefixed) return categories;
  return [
    for (final c in categories)
      if ((categoryZoneType(c.name) ?? categoryZoneType(c.id)) == type) c,
  ];
}

bool readingZoneAcceptsEntry(ReadingZone zone, SourceEntry entry) {
  if (!entry.enabled) return false;
  // 混合源按分类分流：已提取分类带区前缀时以分类为准
  // （有 comic· 分类就进漫画区，哪怕整行登记成小说）；
  // 分类未提取时站名自报多区也各区都列。
  final categoryTypes = entryCategoryZoneTypes(entry);
  if (categoryTypes.isNotEmpty) {
    if (!categoryTypes.contains(zone.contentType)) return false;
  } else if (!readingZoneAcceptsContentType(zone, entry.contentType) &&
      !entryNameZoneTypes(entry).contains(zone.contentType)) {
    return false;
  }
  return entry.kind == SourceKind.pyImport ||
      entry.kind == SourceKind.jarImport ||
      entry.kind == SourceKind.jsImport ||
      entry.kind == SourceKind.xbpqImport ||
      entry.kind == SourceKind.legadoImport ||
      // WASM/idj 插件书源登记成 novel 行（12.93 融合），白名单
      // 漏了它们就进不了小说区名单（2026-12-15 全区检查）。
      entry.kind == SourceKind.wasmPlugin ||
      entry.kind == SourceKind.hopePlugin ||
      entry.kind == SourceKind.idjPlugin ||
      entry.extra['remoteConfigId'] != null;
}

/// 登记条目是不是成人源（纯函数）：站点库行自带的 `isAdult` 标记
/// 优先（第一手口径，与影视区 builtinVideoCategoryGroup 同序），
/// 其次认站名 🔞 前缀（成人聚合页 adultRecommendSources 同款）。
/// 只决定名单里的分组，不决定可见性。
bool readingZoneIsAdultEntry(SourceEntry entry) =>
    entry.extra['isAdult'] == true || entry.name.startsWith('🔞');

/// 核心阅读站属不属于这个阅读区（纯函数）：只看核心登记类型
/// （coreReadingKinds），不看站名。
bool coreReadingSiteInZone(String siteId, ReadingZone zone) =>
    coreReadingKinds[siteId] == zone.coreKindKey;
