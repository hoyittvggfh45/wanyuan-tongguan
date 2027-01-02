import '../shell_only.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';

import '../../hiker/haikuo_store.dart';
import '../app_update.dart';
import '../builtin_core_mode.dart';
import '../crawler_tool_runtime.dart';
import '../ds_binary_plugin.dart';
import '../ds_server_plugin.dart';
import '../module_role.dart';
import '../system_engine_plugin.dart';
import '../vpm_module.dart';
import '../builtin_site_modules.dart';
import '../enc_plugin_store.dart';
import '../hope_plugin.dart';
import '../idj_plugin_store.dart';
import '../jar_bridge.dart';
import '../js_spider_package.dart';
import '../live_sources.dart';
import '../live_subscriptions.dart';
import '../site_library.dart';
import '../source_registry.dart';
import 'fxp_package.dart';

/// 插件市场（鸿蒙口径的市场界面 + 凡人自己的落地方式）。
///
/// 市场索引只有一个来源：凡人/火蚁共用的 apk 插件仓库
/// `fanren-apk-plugins`，条目是 FXPK（fxp1）包或 `.idjplugin` 文本包。
/// 安装不另起运行时——把包里的载荷翻译成本树已有的东西：
///
/// - py 载荷（`assets/stations/py/*.py`）→ [SourceRegistry.addPyImport]，
///   装完即进站点列表，直接能选源、能播放（Python 桥在本包内已具备）。
/// - jar 载荷（`assets/stations/jars/*.jar`）→ 落盘到包目录后经
///   [SourceRegistry.addJarImportFromFile] 登记成本地 jar 站，装完
///   同样进站点列表（JarBridge 吃本地路径，内置 jar 同口径）。
/// - `.idjplugin`（JSON 脚本包）→ idj 插件仓库，装完由 idj 运行时接管。
/// - 直播载荷（liveM3u/livePlatform）→ 登记进直播订阅，直播页显示。
/// - 模块载荷无消费端时条目级判定给中文原因，不装完假活。
///
/// 索引缓存落 SharedPreferences，断网时用上一次的；下载按条目 sha256
/// 校验，哈希不符拒装（损坏包不落盘）。

/// 市场索引地址（单一来源，与插件仓库同仓）。
const String kPluginMarketIndexUrl =
    'https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/index.json';

/// GitHub 加速前缀候选：直连失败按顺序重试（与市场同口径）。
const List<String> kPluginMarketProxies = <String>[
  'https://gh-proxy.com/',
  'https://gh-proxy.playdreamer.cn/',
  'https://gh-proxy.org/',
];

/// 索引镜像候选：直连 raw → jsDelivr CDN，失败自动换源。
const List<String> kPluginMarketIndexMirrors = <String>[
  kPluginMarketIndexUrl,
  'https://cdn.jsdelivr.net/gh/hoyittvggfh45/fanren-apk-plugins@main/index.json',
];

/// 索引实际拉取顺序（2026-12-15 在线导入版本号不对定根）：
/// jsDelivr 对 @main 有长缓存，仓库刚更新时它还回旧索引
/// （女优库显旧版 20261214slim3lyt、真版已是 …lyt2suren），
/// 原顺序 raw 失败就落 jsDelivr、把旧版当新版显还写进缓存。
/// 改新鲜源优先：直连 raw → 加速前缀（实测回新版）→
/// jsDelivr 只作最后兜底。
List<String> get kPluginMarketIndexCandidates => <String>[
  kPluginMarketIndexUrl,
  for (final proxy in kPluginMarketProxies) '$proxy$kPluginMarketIndexUrl',
  ...kPluginMarketIndexMirrors.skip(1),
];

/// 拉到的索引比缓存还旧（镜像缓存未刷新）时判旧：顶层
/// updatedAt 是 ISO 日期串，字典序即时间序；任一为空不判旧
/// （没登记日期的老索引照常接纳）。
/// MuseTV 模块市场（用户 2026-12-24 07:32 发
/// raw.githubusercontent.com/kuby007/musetv-modules/main/market.json
/// 令适配进插件市场）：第二索引源，与自家市场合并列出。
/// 条目 type=import/server/source/apk/live、category=env/app，
/// 转换口径见 [museTvEntryFromJson]：binary 包走 DS 二进制
/// 宿主、.vpm 走 vpm 宿主、server 包走 DS 服务宿主（依赖
/// nodejs/php 运行时自动补装）、source 包抽 py/js 源登记、
/// apk 走系统安装器；下架/32 位/聚多星/音乐服务源/wanyuan
/// 不列。分类按角色对应（2026-12-24 用户令不能全部都
/// 是音乐模块、系统是系统的工具是工具）：系统引擎/系统
/// 运行时/工具/听书/短剧/阅读/网盘/直播/影视各归各，
/// 音乐只认唱KTV/MusicK，MuseTV模块只作来源双归属。
const String kMuseTvMarketUrl =
    'https://raw.githubusercontent.com/kuby007/musetv-modules/main/market.json';

const String kMuseTvMarketCategory = 'MuseTV模块';

List<String> get kMuseTvMarketCandidates => <String>[
  kMuseTvMarketUrl,
  for (final proxy in kPluginMarketProxies) '$proxy$kMuseTvMarketUrl',
  'https://cdn.jsdelivr.net/gh/kuby007/musetv-modules@main/market.json',
];

bool marketIndexIsStale(String fetchedUpdatedAt, String cachedUpdatedAt) {
  final fetched = fetchedUpdatedAt.trim();
  final cached = cachedUpdatedAt.trim();
  if (fetched.isEmpty || cached.isEmpty) return false;
  return fetched.compareTo(cached) < 0;
}

/// FXPK 条目的载荷形态（pluginId 结构段）：一站一包口径
/// `com.fanren.plugin.<形态>.<canon>`，形态段就是包内站行 kind
/// 的条目级投影（py/jar/live/module/hiker/idj/data…）。结构
/// 对不上（无 plugin 锚点或锚后无段）返回空串。市场判定据此
/// 看形态，不再只看仓库类目猜——与兄弟线 market_compat 同一
/// 取法，判定与分发同源。
String fxpKindOfPluginId(String pluginId) {
  final segments = pluginId.split('.');
  final anchor = segments.indexOf('plugin');
  if (anchor < 0 || anchor + 1 >= segments.length) return '';
  return segments[anchor + 1].trim();
}

/// 市场里的一个插件条目。
class MarketPluginEntry {
  const MarketPluginEntry({
    required this.pluginId,
    required this.name,
    required this.version,
    required this.url,
    required this.format,
    required this.sha256,
    required this.size,
    required this.stations,
    required this.category,
    required this.updatedAt,
    this.desc = '',
    this.author = '',
    this.sourceMarket = '',
    this.tags = const [],
    this.pkg = '',
    this.adult = false,
  });

  final String pluginId;
  final String name;
  final String version;
  final String url;
  final String format;
  final String sha256;
  final int size;
  final int stations;

  /// 仓库分类（影视 / 直播 / 听书 / 短剧 / 模块 / idj / app / env …）。
  final String category;
  final String updatedAt;

  /// 条目说明/作者（MuseTV 市场条目带，自家索引可空）。
  final String desc;
  final String author;

  /// 来源市场：空=自家市场，'musetv'=MuseTV 模块市场。
  final String sourceMarket;

  /// 市场标签（MuseTV 条目带，角色判定用）。
  final List<String> tags;

  /// apk 系统包名（MuseTV 条目 pkg 字段）：查包真记账/
  /// 卡片打开调起/卸载走系统，缺了只能假记账。
  final String pkg;

  /// 成人条目（hentai-node）：市场/底栏过成人门控。
  final bool adult;

  bool get isMuseTv => sourceMarket == 'musetv';

  /// 模块角色（分类/分组对应，见 module_role.dart）。
  ModuleRole get role => moduleRoleFor(id: pluginId, name: name, tags: tags);

  /// FXPK 二进制包（市场里的 `.exe` 分发名）。
  bool get isFxp => format == 'fxp1' || url.endsWith('.exe');

  /// 站点合集包（sitemod，2026-12-08 影视站点剥离批）：一个 zip，里面是
  /// `sites.json`（内置站点模块包，形如 `{formatVersion, sites:[…]}`）＋
  /// `site_library.sql.gz`（站点库转储，带原签名）。装完影视区站点直接回来。
  /// 内置核心包（内核类条目，2026-12-09 定版）：sitemod 形态
  /// （sites.json 全量内置模块＋站点库），装上内置站全开、
  /// 卸载回空壳（只番茄红果）。认类目「内核」或 pluginId
  /// 尾段 core。
  bool get isCorePackage =>
      category == '内核' ||
      pluginId.split('.').last == 'core' ||
      format == 'core';

  bool get isSiteModule =>
      !isFxp &&
      (isCorePackage ||
          format == 'sitemod' ||
          url.endsWith('.sitemod.zip') ||
          fxpKindOfPluginId(pluginId) == 'sitemod');

  /// Hope 插件包（2026-12-15 用户令 133 个 Hope 插件通过
  /// 插件市场安装）：原样 zip（manifest.json + main.js），
  /// format='hope'、pluginId 形态段 hope，装进 Hope 仓库
  /// 由 QuickJS 桥原样运行，登记成站口径与本地导入一致。
  bool get isHope => format == 'hope' || fxpKindOfPluginId(pluginId) == 'hope';

  /// 爬虫工具包（2026-12-16 Termux 整合批）：zip 内 manifest.json
  /// + bin/<tool>，format='crawler-tool' 或形态段 tool，装进
  /// 爬虫工具运行时（白名单校验后原子落盘），依赖自动安装。
  bool get isCrawlerTool =>
      format == 'crawler-tool' || fxpKindOfPluginId(pluginId) == 'tool';

  /// Hope 包的站 id（pluginId 尾段 = manifest id）。
  String get hopeId => pluginId.split('.').last;

  /// DS 二进制插件包（2026-12-23 用户发段德多聚短剧/阅听等 zip
  /// 令适配播放）：zip 内 plugin.json runtime=binary + 安卓 arm64
  /// 后端，format='ds-binary'、pluginId 形态段 ds，装进
  /// DsBinaryPluginStore，打开拉起本地服务 WebView 页内播放。
  bool get isDsBinary =>
      format == 'ds-binary' || fxpKindOfPluginId(pluginId) == 'ds';

  /// DS 插件 id（pluginId 尾段 = 落盘目录名）。
  String get dsId => pluginId.split('.').last;

  /// vpm 音乐模块包（2026-12-23 用户上传 MusicBox .vpm 令
  /// 适配添加这种音乐模块）：zip 内 manifest.json kind=ui +
  /// classes.dex，format='vpm'、pluginId 形态段 vpm 或
  /// .vpm 直链，装进 VpmModuleStore，打开进模块页。最新令
  /// 只放行这种 vpm 音乐模块，音乐站点/市场音乐站源仍全删。
  bool get isVpm =>
      format == 'vpm' ||
      fxpKindOfPluginId(pluginId) == 'vpm' ||
      url.toLowerCase().endsWith('.vpm');

  /// vpm 模块 id 尾段（pluginId 尾段，如 musicbox；完整
  /// 模块 id 以包内清单为准，装后记账）。
  String get vpmTail => pluginId.split('.').last;

  /// DS 服务包（MuseTV type=server，server.json + node/php
  /// 运行时拉起）：format='ds-server'。
  bool get isDsServer => format == 'ds-server';

  /// DS 源包（MuseTV type=source，spider/js|hipy 抽源登记）：
  /// format='ds-source'。
  bool get isDsSource => format == 'ds-source';

  /// DS 运行时包（nodejs/php/python/proot，binary-runtime）：
  /// format='ds-runtime'，装进运行时仓库供服务包引用。
  bool get isDsRuntime => format == 'ds-runtime';

  /// 独立 apk 应用（MuseTV type=apk）：下载验哈希后调系统
  /// 安装器，format='apk'。
  bool get isApk => format == 'apk';

  /// 系统引擎包（mpv/qjs/jar/magnet/ffmpeg/catlib）：
  /// format='ds-engine'，装进系统引擎仓登记能力。
  bool get isDsEngine => format == 'ds-engine';

  /// 文本插件包（`.idjplugin`）。
  bool get isIdj =>
      !isFxp &&
      !isSiteModule &&
      !isEnc &&
      !isHope &&
      !isCrawlerTool &&
      !isDsBinary &&
      !isDsServer &&
      !isDsSource &&
      !isDsRuntime &&
      !isDsEngine &&
      !isApk &&
      !isVpm;

  /// enc 插件包（`.webox.enc`，2026-12-09 用户令新增 enc 区）。
  bool get isEnc =>
      format == 'enc' ||
      category == 'enc' ||
      url.toLowerCase().endsWith('.webox.enc') ||
      url.toLowerCase().endsWith('.enc');

  /// 市场分区（2026-12-09 用户令）：删 app/env 分类，新增 idj/enc
  /// 插件区，条目按类型归位——idj 文本包进 idj 区、enc 包进 enc
  /// 区，其余按仓库分类。订阅导入的 idj 插件同进 idj 区。
  String get zone {
    // vpm 不再全是音乐模块：dr引擎/猫源引擎归系统引擎、
    // Mihomo 归系统引擎、劳动光荣归工具，只有唱KTV/
    // MusicK 归音乐（2026-12-24 用户令）。
    // 演员库插件市场分类定版「模块」（批1/批4上架口径），
    // 不进成人/音乐等角色分类；成人门控另按 isAdultEntry。
    if (isActressPluginEntry) return '模块';
    if (isVpm) return role.category;
    if (isMuseTv) return role.category;
    if (isEnc) return 'enc';
    if (isIdj || category == 'idj' || url.endsWith('.idjplugin')) {
      return 'idj';
    }
    return category;
  }

  /// app/env 是运行时组件不是插件，市场不再列出（分类已删）。
  // 音乐 2026-12-17 用户令全删、2026-12-18 报又添加回来：
  // 市场 music/音乐分类同 app/env 已删分类，不列不可装不自动
  // 更新。2026-12-23 最新令只放行 vpm 音乐模块（MusicBox）：
  // vpm 条目豁免音乐分类删除，音乐站源照删不复活。
  bool get isRemovedCategory =>
      (!isMuseTv && (category == 'app' || category == 'env')) ||
      (!isVpm && (category == '音乐' || category == 'music'));

  /// 市场分类筛选（2026-12-15 用户令「新的插件要分类」）：
  /// Hope 新插件单开「Hope插件」专区，与内容分类双归属——
  /// 在专区里能集中找 133 个新插件，卡片仍标影视/短剧/
  /// 小说/漫画/直播内容类；切到内容分类时它们也照常出现，
  /// 不因单开专区从原分类消失。
  /// 音乐条目判据（已装列表清理用）：分类是音乐，或名字/id
  /// 明示音乐工具（洛雪同步、Go Music DL 音乐下载这类挂 app
  /// 分类的存量已装包）——音乐全删后已装列表也不许露脸。
  bool get isMusicEntry =>
      !isVpm &&
      (category == '音乐' ||
          category == 'music' ||
          name.contains('音乐') ||
          name.contains('洛雪') ||
          name.contains('酷我') ||
          name.contains('网易云') ||
          pluginId.toLowerCase().contains('music'));

  /// 聚多星已删除（用户 2026-12-23 18:30 令删除、18:31 令
  /// 包括市场那边）：市场条目已下架，手机缓存的旧索引里
  /// 也不列不可装，已装存量由 DsBinaryPluginStore 扫除。
  bool get isRemovedJuduoxing =>
      pluginId.toLowerCase().contains('juduoxing') ||
      name.contains('聚多星') ||
      url.toLowerCase().contains('juduoxing');

  /// MusicBox 已被唱KTV 替换删除（用户 2026-12-23
  /// 18:29/19:29/19:35 令）：市场条目已撤，手机缓存旧索引
  /// 里也不列不可装，已装存量由 VpmModuleStore 扫除。
  /// MusicK 于同日 21:19 用户令「music ck上架」恢复上架，
  /// 照常列可装；唱KTV 不受影响。
  bool get isRemovedMusicModule {
    final text = '$pluginId $name $url'.toLowerCase();
    return text.contains('musicbox');
  }

  /// MusicK 本体（用户 2026-12-24 17:57 令「插件市场除了
  /// 站点只要 music ck 其他全部删除」）：自家条目
  /// com.fanren.plugin.vpm.musick（v0.3.46）保留，MuseTV
  /// 旧版 org.jmwpower.musick 只作自家索引拉不到时兜底
  /// （合并去重自家优先，不出双条）。
  bool get isMusicKEntry =>
      pluginId == 'com.fanren.plugin.vpm.musick' ||
      pluginId == 'org.jmwpower.musick';

  /// 演员库插件条目（2026-12-31 批准整套插件化批1）：
  /// 市场清仓只给这一条 vpm 开收录例外，精确认市场条目
  /// id 且必须是 vpm 形态——同名 data/数据库条目
  /// （com.fanren.plugin.data.actress_db）与其它 app/env/
  /// 工具/引擎条目一律不放行、继续市场面隐藏。名称定版
  /// 🔞演员库、category 模块（上架批4），壳侧不靠名称
  /// 猜、只认 id+形态。
  bool get isActressPluginEntry =>
      pluginId == kActressPluginId && isVpm && !isMuseTv;

  /// 成人条目判定（市场面门控）：索引 adult 字段或演员库
  /// 插件本体恒成人，清单/索引漏写也不露脸。
  bool get isAdultEntry => adult || isActressPluginEntry;

  /// 站点条目：py/jar/hiker/live/idj/enc/Hope 站点包与
  /// 站点合集/内置核心（sitemod）。MuseTV 第二索引源整源
  /// 已删（模块/引擎/工具/服务/源包全不列），其条目一律
  /// 不算站点；app/env 运行时、爬虫工具、DS 二进制/服务/
  /// 运行时/引擎、apk、vpm 模块（MusicK 除外）、演员库
  /// 模块/数据条目都不算站点。
  bool get isSiteEntry {
    if (isMuseTv) return false;
    if (isSiteModule || isHope || isEnc) return true;
    if (url.toLowerCase().endsWith('.idjplugin')) return true;
    return const {
      'py',
      'jar',
      'hiker',
      'live',
      'idj',
    }.contains(fxpKindOfPluginId(pluginId));
  }

  /// 市场清理判定（2026-12-24 17:57 用户令）：插件市场
  /// 只留站点与 MusicK，其余全部删除——不列、不可装、
  /// 不自动更新，手机缓存的旧索引与 MuseTV 缓存也不
  /// 复活。条目本体仍留在索引解析结果里供内部查找
  /// （女优库自动更新认 actress_db 条目），只是市场面
  /// 不露脸；已装存量模块的打开/卸载走底栏与模块区，
  /// 不受市场清理影响，本地导入也不受影响。
  // 演员库插件给 Koreplay 用（2026-12-31 用户澄清），
  // 鸿蒙视界市场不露条目、不可装、不自动更新。
  bool get isMarketPurged => !isSiteEntry && !isMusicKEntry;

  bool matchesMarketCategory(String marketCategory) {
    // 已删分类（app/env/音乐）任何筛选都不列，「全部插件」
    // 也不例外（2026-12-18 用户再报音乐没删）。
    if (isRemovedCategory ||
        isMusicEntry ||
        isRemovedJuduoxing ||
        isRemovedMusicModule ||
        isMarketPurged) {
      return false;
    }
    if (marketCategory == '全部插件') return true;
    if (marketCategory == kMuseTvMarketCategory) return isMuseTv;
    if (marketCategory == kMarketHopeCategory) return isHope;
    if (marketCategory == kMarketCrawlerToolCategory) return isCrawlerTool;
    return zone == marketCategory;
  }

  /// FXPK 包的载荷形态（见 [fxpKindOfPluginId]）；idj 文本包
  /// 不是 FXPK、返回空串。
  String get fxpKind => isFxp ? fxpKindOfPluginId(pluginId) : '';

  /// 本树能不能真的用上：判定看包内形态——py 站点包与 jar 站点
  /// 包都有完整分发路（py 登记、jar 落盘＋登记），idj 文本包由
  /// idj 运行时接管；其余形态没有消费端，条目级就判不可装并给
  /// 原因，不许类目对得上就假绿放行、让用户下载完才撞墙。
  bool get installable {
    if (isRemovedCategory ||
        isRemovedJuduoxing ||
        isRemovedMusicModule ||
        isMarketPurged) {
      return false;
    }
    if (isSiteModule) return true;
    if (isEnc) return true;
    if (isHope) return true;
    if (isCrawlerTool) return true;
    if (isDsBinary) return true;
    if (isDsServer) return true;
    if (isDsSource) return true;
    if (isDsRuntime) return true;
    if (isDsEngine) return true;
    if (isApk) return true;
    if (isVpm) return true;
    if (isIdj) return true;
    return switch (fxpKind) {
      'py' => const {'影视', '听书', '短剧', '小说', '漫画'}.contains(category),
      'jar' => true,
      // 海阔规则包：载荷进海阔仓库，站表零回落同路。
      'hiker' => true,
      // 直播包：liveM3u/livePlatform 行登记进直播订阅（2026-12-13
      // 用户反馈市场全部安装也没有直播源，此前判不可装整类跳过）。
      'live' => true,
      // 空壳版演员库走市场模块包安装。
      'module' => kShellOnly,
      _ => false,
    };
  }

  /// 给人看的不支持原因（可装的条目返回空串）。
  String get unsupportedReason {
    if (installable) return '';
    if (isMarketPurged) return '已下架：插件市场只保留站点与 MusicK';
    return switch (fxpKind) {
      'module' => '这是模块包（演员库/海阔），本版没有对应页面',
      'idj' => '包里是 JS 载荷，本版暂不支持随包 JS 插件',
      _ => switch (category) {
        '模块' => '这是模块包（演员库/海阔），本版没有对应页面',
        _ => '这类插件本版没有对应的运行入口',
      },
    };
  }

  static MarketPluginEntry? fromJson(Map<String, dynamic> raw) {
    final id = '${raw['pluginId'] ?? raw['id'] ?? ''}'.trim();
    final url = '${raw['url'] ?? ''}'.trim();
    if (id.isEmpty || url.isEmpty) return null;
    return MarketPluginEntry(
      pluginId: id,
      name: '${raw['name'] ?? id}'.trim(),
      version: '${raw['version'] ?? ''}'.trim(),
      url: url,
      format: '${raw['format'] ?? ''}'.trim(),
      sha256: '${raw['sha256'] ?? ''}'.trim().toLowerCase(),
      size: raw['size'] is num ? (raw['size'] as num).toInt() : 0,
      stations: raw['stations'] is num ? (raw['stations'] as num).toInt() : 0,
      category: '${raw['category'] ?? ''}'.trim(),
      updatedAt: '${raw['updatedAt'] ?? ''}'.trim(),
      desc: '${raw['desc'] ?? ''}'.trim(),
      author: '${raw['author'] ?? ''}'.trim(),
      pkg: '${raw['pkg'] ?? ''}'.trim(),
      adult: raw['adult'] == true,
    );
  }
}

/// 市场卡「打开」分发（2026-12-24 审计定根：卡片双钮
/// 只判 isDsBinary、ds-server 误走 vpm 报模块没装好；
/// apk/runtime/engine 已装只有卸载没有打开）。
enum MarketOpenAction { dsPlugin, vpm, apk, info, none }

MarketOpenAction marketOpenActionFor(MarketPluginEntry entry) {
  if (entry.isVpm) return MarketOpenAction.vpm;
  if (entry.isDsBinary || entry.isDsServer) return MarketOpenAction.dsPlugin;
  if (entry.isApk) return MarketOpenAction.apk;
  if (entry.isDsRuntime || entry.isDsEngine) return MarketOpenAction.info;
  return MarketOpenAction.none;
}

/// MuseTV 系统引擎条目（2026-12-24 用户令有的是系统
/// 引擎、安装了就要适配支持）：mpv/qjs/jar/magnet/
/// ffmpeg/catlib 列进「系统引擎」分类，装进系统引擎仓
/// 登记能力供壳消费，不再整类不列。32 位专用包仍按
/// abi 口径不列（只出 arm64）。
const Set<String> kMuseTvSystemEngineIds = {
  'mpv',
  'qjs',
  'jar',
  'magnet',
  'ffmpeg',
  'catlib',
};

/// MuseTV 音乐服务/源（洛雪同步、音乐下载、MusicK 后台与
/// 配套源）：音乐站源照删定版只放行 vpm 音乐模块，这几件
/// 是音乐服务/源形态，不列不可装（MusicK vpm 本体照常）。
const Set<String> kMuseTvMusicServiceIds = {
  'lx-sync',
  'go-music-dl',
  'music-api',
  'musick-source',
};

/// MuseTV html Web 源包（spider/html 单文件，靠 DsPlayer
/// fm 桥）：本壳没有 WebHome 消费端，不列不可装；后端
/// binary/服务包打开的本地页不受影响。
const Set<String> kMuseTvHtmlSourceIds = {
  'web-rules',
  'douban-pansou',
  'tgdrama-source',
  'my-home',
};

/// MuseTV binary 包 id（type=import zip、plugin.json
/// runtime=binary 子进程后端）：走 DS 二进制宿主。
const Set<String> kMuseTvBinaryIds = {
  'mediaProxy',
  'OpenList',
  'frp',
  'filebrowser',
  'clash-meta',
  'duoju-ting',
  'duojupan',
  'hgdj',
  'tgdrama',
  'chinaciv',
  'huangli',
};

/// 无 server.json 的 Node 源码树服务（hentai-node）：
/// 合成 server.json 走 ds-server + 自动补 nodejs，
/// 成人门控角色（2026-12-24 审计误分类装不了）。
const Set<String> kMuseTvSynthServerIds = {'hentai-node'};

/// MuseTV 运行时包 id（binary-runtime）：走运行时仓库。
const Set<String> kMuseTvRuntimeIds = {'nodejs', 'php', 'python', 'proot'};

/// MuseTV 市场条目转本市场条目；不列的返回 null（下架、
/// 非安卓、32 位专用、聚多星、音乐服务源、wanyuan、
/// 已内置引擎、html Web 源）。[marketUpdatedAt] 为市场
/// 顶层 updatedAt，条目没自带日期时用它打新标签/排序。
MarketPluginEntry? museTvEntryFromJson(
  Map<String, dynamic> raw, {
  String marketUpdatedAt = '',
}) {
  final id = '${raw['id'] ?? ''}'.trim();
  final url = '${raw['url'] ?? ''}'.trim();
  if (id.isEmpty || url.isEmpty) return null;
  if (raw['delisted'] == true) return null;
  final platforms = raw['platforms'];
  if (platforms is List &&
      platforms.isNotEmpty &&
      !platforms.map((e) => '$e').contains('android')) {
    return null;
  }
  final abis = raw['abis'];
  if (abis is List && abis.isNotEmpty) {
    final abiNames = abis.map((e) => '$e').toSet();
    // 只出 arm64 单架构：32 位专用包（armeabi-v7a）不列。
    if (!abiNames.contains('arm64-v8a')) return null;
  }
  final lowerId = id.toLowerCase();
  if (lowerId.contains('juduoxing') || '${raw['name']}'.contains('聚多星')) {
    return null;
  }
  if (lowerId == 'wanyuan') return null;
  if (kMuseTvMusicServiceIds.contains(id) ||
      kMuseTvHtmlSourceIds.contains(id)) {
    return null;
  }
  final type = '${raw['type'] ?? ''}'.trim();
  final isVpmUrl = url.toLowerCase().endsWith('.vpm');
  final String format;
  final String pluginId;
  if (isVpmUrl) {
    format = 'vpm';
    // vpm 条目 id 即模块 id（org.local.ktv 等），与自家市场
    // 同 id 时合并去重自家优先（唱KTV/MusicK 自家版更新）。
    pluginId = id;
  } else if (kMuseTvSystemEngineIds.contains(id)) {
    format = 'ds-engine';
    pluginId = 'musetv.$id';
  } else if (type == 'server' || kMuseTvSynthServerIds.contains(id)) {
    format = 'ds-server';
    pluginId = 'musetv.$id';
  } else if (type == 'source') {
    format = 'ds-source';
    pluginId = 'musetv.$id';
  } else if (type == 'apk') {
    format = 'apk';
    pluginId = 'musetv.$id';
  } else if (kMuseTvRuntimeIds.contains(id)) {
    format = 'ds-runtime';
    pluginId = 'musetv.$id';
  } else if (kMuseTvBinaryIds.contains(id)) {
    format = 'ds-binary';
    pluginId = 'musetv.$id';
  } else {
    // 认不出的形态（live 已下架、未知 import）不列不可装。
    return null;
  }
  return MarketPluginEntry(
    pluginId: pluginId,
    name: '${raw['name'] ?? id}'.trim(),
    version: '${raw['version'] ?? ''}'.trim(),
    url: url,
    format: format,
    sha256: '${raw['sha256'] ?? ''}'.trim().toLowerCase(),
    size: raw['size'] is num ? (raw['size'] as num).toInt() : 0,
    stations: 0,
    category: moduleRoleFor(
      id: id,
      name: '${raw['name'] ?? id}',
      tags: [
        if (raw['tags'] is List)
          for (final t in raw['tags'] as List) '$t',
      ],
    ).category,
    updatedAt: '${raw['updatedAt'] ?? marketUpdatedAt}'.trim(),
    desc: '${raw['desc'] ?? ''}'.trim(),
    author: '${raw['author'] ?? ''}'.trim(),
    sourceMarket: 'musetv',
    pkg: '${raw['pkg'] ?? ''}'.trim(),
    adult: id == 'hentai-node' || raw['adult'] == true,
    tags: [
      if (raw['tags'] is List)
        for (final t in raw['tags'] as List) '$t',
    ],
  );
}

/// 解析 MuseTV market.json 全文成条目表（过滤口径同上）。
List<MarketPluginEntry> parseMuseTvMarketText(String text) {
  try {
    final decoded = jsonDecode(text);
    if (decoded is! Map) return const [];
    final rows = decoded['plugins'];
    if (rows is! List) return const [];
    final updatedAt = '${decoded['updatedAt'] ?? ''}'.trim();
    return [
      for (final row in rows)
        if (row is Map)
          if (museTvEntryFromJson(
                Map<String, dynamic>.from(row),
                marketUpdatedAt: updatedAt,
              )
              case final entry?)
            entry,
    ];
  } catch (_) {
    return const [];
  }
}

/// 同一模块在两市场的别名 id（2026-12-24 鸿蒙群反馈
/// 「插件市场里头有2个版本的music k和ktv，请剔除一个」）：
/// 自家索引条目 id 是 com.fanren.plugin.vpm.musick/ktv，
/// MuseTV 条目 id 是模块本体 id org.jmwpower.musick/
/// org.local.ktv，两边 pluginId 不撞车，旧合并口径只认
/// pluginId 撞车，于是 MusicK 0.3.46 与 0.3.2、唱KTV
/// 2.7 与 1.8 各出两条。合并去重认别名归一：自家版
/// （MusicK v0.3.46 恢复上架版、唱KTV 市场现行版）保留，
/// MuseTV 旧版丢弃；自家索引没拉到时 MuseTV 条目照列
/// 兜底，不把模块整条弄没。
const Map<String, String> kMarketEntryIdAliases = {
  'com.fanren.plugin.vpm.musick': 'org.jmwpower.musick',
  'com.fanren.plugin.vpm.ktv': 'org.local.ktv',
  kActressPluginId: kActressModuleId,
};

String marketEntryCanonicalId(MarketPluginEntry entry) {
  // MuseTV 非 vpm 形态 pluginId 带 musetv. 前缀（如以后
  // MusicK 改 server 形态变 musetv.org.jmwpower.musick），
  // 剥前缀再认别名，形态变了也不出双条。
  final bare = entry.pluginId.startsWith('musetv.')
      ? entry.pluginId.substring('musetv.'.length)
      : entry.pluginId;
  return kMarketEntryIdAliases[bare] ?? bare;
}

/// 同一模块的全部别名 id（自家条目 id/模块本体 id/MuseTV
/// 前缀形态）：装卸时一并清账，防别名双账假已装——装自家
/// 版后从 MuseTV 兜底条目卸载，自家账残留会假显示已装、
/// 点打开找不到模块（2026-12-24 审计）。
Set<String> marketEntryAliasIds(String pluginId) {
  final bare = pluginId.startsWith('musetv.')
      ? pluginId.substring('musetv.'.length)
      : pluginId;
  final canonical = kMarketEntryIdAliases[bare] ?? bare;
  return {
    pluginId,
    bare,
    canonical,
    'musetv.$canonical',
    for (final e in kMarketEntryIdAliases.entries)
      if (e.value == canonical) ...[e.key, 'musetv.${e.key}'],
  };
}

/// 两市场合并：自家条目优先，MuseTV 条目与自家同模块
/// （pluginId 撞车或别名归一同 id，如唱KTV/MusicK vpm）
/// 丢弃 MuseTV 旧版；vpm 同名（归一小写去空白）也只留
/// 自家一条，防以后再出同名双版本。其余追加，MuseTV
/// 内部重复条目同样只留第一条。
List<MarketPluginEntry> mergeMarketEntries(
  List<MarketPluginEntry> own,
  List<MarketPluginEntry> museTv,
) {
  String vpmNameKey(MarketPluginEntry e) =>
      e.name.toLowerCase().replaceAll(RegExp(r'\s+'), '');
  // 自家索引内部也去重（索引/缓存本身含别名双条或同名
  // vpm 双条时全入口双条）：别名归一同 id 只留一条，
  // 自家条目 id 形态（com.fanren.*）优先于模块本体 id。
  final ownByCanonical = <String, MarketPluginEntry>{};
  for (final entry in own) {
    final canonical = marketEntryCanonicalId(entry);
    final prev = ownByCanonical[canonical];
    if (prev == null ||
        (kMarketEntryIdAliases.containsKey(entry.pluginId) &&
            !kMarketEntryIdAliases.containsKey(prev.pluginId))) {
      ownByCanonical[canonical] = entry;
    }
  }
  final seenVpmNames = <String>{};
  final out = <MarketPluginEntry>[];
  for (final entry in ownByCanonical.values) {
    if (entry.isVpm && !seenVpmNames.add(vpmNameKey(entry))) continue;
    out.add(entry);
  }
  final seenIds = out.map(marketEntryCanonicalId).toSet();
  for (final entry in museTv) {
    final canonical = marketEntryCanonicalId(entry);
    if (seenIds.contains(canonical)) continue;
    if (entry.isVpm && seenVpmNames.contains(vpmNameKey(entry))) continue;
    seenIds.add(canonical);
    if (entry.isVpm) seenVpmNames.add(vpmNameKey(entry));
    out.add(entry);
  }
  return out;
}

/// Hope 新插件在插件市场的专区名（与内容分类双归属，
/// 见 [MarketPluginEntry.matchesMarketCategory]）。
const String kMarketHopeCategory = 'Hope插件';

/// 爬虫工具专区（2026-12-17 用户令 app 内爬虫随热更新上架）：
/// 工具包单开专区集中找，与内容分类双归属同 Hope 口径。
const String kMarketCrawlerToolCategory = '爬虫工具';

/// 「新」标签的近期窗口：updatedAt 在最近这么多天内算新上架/新更新
/// （游戏商城口径，2026-12-09 用户令）。
const int kMarketNewWindowDays = 14;

/// 市场绑最新版（2026-12-12 用户令：「插件市场必须与最新版本
/// 绑定旧版本不能使用」「数据库也是」）：index 顶层标
/// minShellVersion（壳 versionCode），低于它的壳市场整页不能
/// 用、在线女优库不能导入/更新，提示升级。已装插件不受影响
/// （装好的照常跑，只锁市场与在线库两条新装/更新路）。
bool marketShellBlocked({
  required int minShellVersion,
  required int shellVersionCode,
}) =>
    minShellVersion > 0 &&
    shellVersionCode > 0 &&
    shellVersionCode < minShellVersion;

/// versionCode 转展示版号：20261296 → 2026.12.96。
String shellVersionNameOf(int code) {
  final rest = code % 10000;
  return '${code ~/ 10000}.${(rest ~/ 100).toString().padLeft(2, '0')}.'
      '${(rest % 100).toString().padLeft(2, '0')}';
}

String marketUpgradeMessage(int minShellVersion) =>
    '已绑定最新版：需升级到 v${shellVersionNameOf(minShellVersion)} '
    '才能使用，当前版本过旧，请先升级到最新版';

/// 解析条目 updatedAt（`2026-12-09` 或完整 ISO 时间）；解析不了返回
/// null，排序时沉底、不打「新」标签，不拿坏日期冒充新。
DateTime? marketUpdatedAtOf(MarketPluginEntry entry) {
  final raw = entry.updatedAt.trim();
  if (raw.isEmpty) return null;
  return DateTime.tryParse(raw.replaceFirst(' ', 'T'));
}

/// 版本号比较：按点分段逐段比数字（`1.0.34` > `1.0.9`），段内
/// 非数字后缀忽略；比不出的段按 0。返回正数表示 [a] 更新。
int compareMarketVersions(String a, String b) {
  List<int> parts(String v) => v
      .trim()
      .replaceFirst(RegExp(r'^[vV]'), '')
      .split('.')
      .map(
        (s) => int.tryParse(RegExp(r'^\d+').firstMatch(s)?.group(0) ?? '') ?? 0,
      )
      .toList();
  final pa = parts(a);
  final pb = parts(b);
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

/// 已装且市场有更新版（可更新）。[installedVersion] 为空（未装）
/// 或与市场版相同/更新都不算。
bool marketHasUpdate(MarketPluginEntry entry, String? installedVersion) {
  final installed = (installedVersion ?? '').trim();
  if (installed.isEmpty || entry.version.trim().isEmpty) return false;
  return compareMarketVersions(entry.version, installed) > 0;
}

/// 自动更新目标（2026-12-16 用户令「插件市场里面的安装只要有
/// 更新插件全部自动安装」）：只认已装且市场版更新、可真正安装
/// 的条目，全部收齐（不分分类/搜索筛选）；没装的新插件不自动
/// 装（那是一键安装的事），同版/旧版/不可装不碰。按名称稳定
/// 排，串行逐个装时进度与日志都说得清。
List<MarketPluginEntry> marketAutoUpdateTargets(
  Iterable<MarketPluginEntry> entries,
  Map<String, String> installed,
) {
  final targets = entries
      .where(
        (entry) =>
            entry.installable &&
            marketHasUpdate(entry, installed[entry.pluginId]),
      )
      .toList();
  targets.sort((a, b) => a.name.compareTo(b.name));
  return targets;
}

/// 一轮自动更新的结果（界面据此刷新已装版本/给一句提示）。
class MarketAutoUpdateSummary {
  const MarketAutoUpdateSummary({
    this.updatedNames = const <String>[],
    this.failedNames = const <String>[],
    this.skipped = 0,
  });

  final List<String> updatedNames;
  final List<String> failedNames;

  /// 本轮因刚失败过（退避期内）跳过的个数，下轮再试。
  final int skipped;

  int get updated => updatedNames.length;
  int get failed => failedNames.length;
  bool get changed => updated > 0;
}

/// 是否打绿色「新」标签：已装可更新，或 updatedAt 在近期窗口内
/// （含今天；未来日期按新算，索引时钟偏差不惩罚条目）。
bool marketIsNew(
  MarketPluginEntry entry, {
  String? installedVersion,
  DateTime? now,
}) {
  if (marketHasUpdate(entry, installedVersion)) return true;
  final updated = marketUpdatedAtOf(entry);
  if (updated == null) return false;
  final today = now ?? DateTime.now();
  final cutoff = DateTime(
    today.year,
    today.month,
    today.day,
  ).subtract(const Duration(days: kMarketNewWindowDays));
  return !updated.isBefore(cutoff);
}

/// 市场列表排序（置顶口径）：已装可更新的置顶，其余按 updatedAt
/// 最近更新在前；无日期沉底，同日按名称稳定排。分类筛选/搜索
/// 之后再排，分类内同口径。索引没有置顶字段，靠客户端排。
List<MarketPluginEntry> sortMarketEntries(
  Iterable<MarketPluginEntry> entries, {
  Map<String, String> installed = const {},
}) {
  final list = entries.toList();
  list.sort((a, b) {
    final ua = marketHasUpdate(a, installed[a.pluginId]);
    final ub = marketHasUpdate(b, installed[b.pluginId]);
    if (ua != ub) return ua ? -1 : 1;
    final da = marketUpdatedAtOf(a);
    final db = marketUpdatedAtOf(b);
    if (da == null && db == null) return a.name.compareTo(b.name);
    if (da == null) return 1;
    if (db == null) return -1;
    final byDate = db.compareTo(da);
    return byDate != 0 ? byDate : a.name.compareTo(b.name);
  });
  return list;
}

/// 安装结果（界面据此给中文文案，不露技术原文）。
class MarketInstallOutcome {
  const MarketInstallOutcome({
    required this.ok,
    required this.message,
    this.addedSites = 0,
  });

  final bool ok;
  final String message;
  final int addedSites;
}

/// 安装进度回调：0..1 + 阶段文案。
typedef MarketProgress = void Function(double value, String label);

/// 市场数据层。
/// 市场包重装/更新后要扫掉的旧登记行 id（B8 纯函数）：
/// 同 pluginId 的 py/jar 行里——
/// - 带 marketStationId 且已不在新包站表里的（新版删掉的
///   站）扫掉；
/// - 同一站身份（marketStationId，旧行没记身份时按
///   kind+站名）重复登记的只留最后一条（最新装的），
///   其余扫掉。旧版每次重装都新登记一条，存量机上同站
///   可堆多条，装一次新版即清干净。
/// 内置区行与别的插件的行永不扫。
List<String> marketStaleRowIds(
  List<SourceEntry> rows, {
  required String pluginId,
  required Set<String> keepStationIds,
}) {
  final mine = [
    for (final row in rows)
      if (row.extra['pluginId'] == pluginId &&
          (row.kind == SourceKind.pyImport ||
              row.kind == SourceKind.jarImport) &&
          siteZoneOfEntry(row) != 'builtin')
        row,
  ];
  final stale = <String>[];
  final seen = <String>{};
  for (final row in mine.reversed) {
    final stationId = row.extra['marketStationId'];
    if (stationId is String &&
        stationId.isNotEmpty &&
        !keepStationIds.contains(stationId)) {
      stale.add(row.id);
      continue;
    }
    final identity = stationId is String && stationId.isNotEmpty
        ? 'id:$stationId'
        : 'name:${row.kind.name}:${row.name}';
    if (!seen.add(identity)) stale.add(row.id);
  }
  return stale;
}

/// 源检测自动删除市场插件的整包卸载护栏（2026-12-19 用户令
/// 「插件市场检测失效的在app里面支持插件市场删除插件/要自动
/// 删除」）：合集/核心/工具/模块包不是单站插件，一个站失效
/// 不许整包卸掉连累其余站与运行时，只摘死站行（调用方口径）。
bool marketAutoPurgeWholeRefused(String pluginId) {
  final kind = fxpKindOfPluginId(pluginId);
  return kind == 'sitemod' ||
      kind == 'tool' ||
      kind == 'module' ||
      kind == 'vpm' ||
      pluginId.split('.').last == 'core';
}

/// 已装账里按登记行 pluginId 找市场 pluginId（纯函数）：
/// py/jar 行 extra 记完整市场 pluginId，精确命中；Hope 行
/// extra 记 manifest id（= 市场 pluginId 尾段），只对形态段
/// hope 的已装键做尾段匹配，防同名尾段误卸别的包。
String? marketInstalledKeyFor(Iterable<String> installedKeys, String idOrTail) {
  final wanted = idOrTail.trim();
  if (wanted.isEmpty) return null;
  for (final key in installedKeys) {
    if (key == wanted) return key;
  }
  if (wanted.contains('.')) return null;
  for (final key in installedKeys) {
    if (fxpKindOfPluginId(key) == 'hope' && key.split('.').last == wanted) {
      return key;
    }
  }
  return null;
}

class PluginMarketStore {
  PluginMarketStore._();

  static final PluginMarketStore instance = PluginMarketStore._();

  static const String _cacheKey = 'fxp_market_cache_v1';
  static const String _installedKey = 'fxp_market_installed_v1';

  /// 自动更新失败退避账：`pluginId@version` → 上次尝试毫秒。
  /// 同一新版刚装失败（断网/包坏）半小时内不反复下载刷屏，
  /// 手动点「更新」不受退避限制；新版号一变立刻可再试。
  static const String _autoUpdateAttemptsKey =
      'fxp_market_auto_update_attempts_v1';
  static const Duration _autoUpdateRetryDelay = Duration(minutes: 30);

  /// 市场装/卸串行队列：自动更新在后台跑时，用户手动装/卸
  /// 同一插件不能并发抢同一落盘与已装账，全部排队逐个来。
  Future<void> _mutationTail = Future<void>.value();

  /// 正在跑的自动更新轮次（单飞：进市场/刷新重复触发只跑一轮）。
  Future<MarketAutoUpdateSummary>? _autoUpdateFuture;

  /// 测试注入自动更新的单装动作（免真下载）；为空走真 install。
  @visibleForTesting
  static Future<MarketInstallOutcome> Function(MarketPluginEntry entry)?
  autoUpdateInstallForTest;

  /// 测试注入当前时间（退避单测用）。
  @visibleForTesting
  static DateTime Function()? autoUpdateNowForTest;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _mutationTail.then((_) => action());
    _mutationTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// 合集/核心包装进来的模块 id 账：pluginId → [模块 id]，
  /// 卸载时按账删模块（随包内置模块只关模式不删文件）。
  static const String _siteModuleIdsKey = 'fxp_market_sitemod_ids_v1';

  /// 海阔包装进来的规则 id 账：pluginId → [规则 id]。
  static const String _hikerIdsKey = 'fxp_market_hiker_ids_v1';

  /// vpm 音乐模块装进来的模块 id 账：pluginId → [模块 id]
  /// （完整 id 以包内清单为准），卸载/打开按账找模块。
  static const String _vpmIdsKey = 'fxp_market_vpm_ids_v1';

  /// 直播包装进来的订阅 id 账：pluginId → [订阅 id]，
  /// 卸载时按账摘订阅（旧版没记账的按 id 尾段兜底匹配）。
  static const String _liveIdsKey = 'fxp_market_live_ids_v1';

  /// DS 二进制/服务包实装 id 账：pluginId → [实装 id]
  /// （MuseTV 条目 pluginId 是 musetv 点 id、实装 id 以包内
  /// 清单为准，打开/卸载按账找）。
  static const String _dsIdsKey = 'fxp_market_ds_ids_v1';

  /// DS 源包装进来的站点行 id 账：pluginId → [站点行 id]，
  /// 卸载时按账摘行。
  static const String _dsSourceIdsKey = 'fxp_market_ds_source_ids_v1';

  static const String _museTvCacheKey = 'fxp_market_musetv_cache_v1';

  Future<Map<String, List<String>>> _readIdLedger(String key) async {
    try {
      final raw = (await _prefs).getString(key);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map(
          (k, v) => MapEntry('$k', [
            if (v is List)
              for (final item in v) '$item',
          ]),
        );
      }
    } catch (_) {}
    return {};
  }

  Future<void> _writeIdLedger(
    String key,
    Map<String, List<String>> value,
  ) async {
    try {
      await (await _prefs).setString(key, jsonEncode(value));
    } catch (_) {}
  }

  /// 测试注入：非空时下载走它代替真实 HTTP。
  @visibleForTesting
  static Future<List<int>?> Function(MarketPluginEntry entry)?
  downloadBytesForTest;

  List<MarketPluginEntry> _entries = const <MarketPluginEntry>[];
  String _indexName = '';
  bool _loading = false;
  int _minShellVersion = 0;
  int? _shellVersionCode;

  /// 测试注入壳 versionCode（旧版门禁单测用）。
  @visibleForTesting
  static int? shellVersionCodeForTest;

  List<MarketPluginEntry> get entries => _entries;
  String get indexName => _indexName;
  bool get loading => _loading;

  /// 上次刷新是否没拉到新索引（回落缓存）：界面轻提示用。
  bool lastRefreshFailed = false;

  /// index 标的最低壳版本（0 = 未标/未拉到）。
  int get minShellVersion => _minShellVersion;

  /// 旧版门禁文案：非空 = 本壳低于市场绑定的最新版，市场与
  /// 在线女优库都不能用（条目已清空），界面显此文案提示升级。
  String get blockedMessage =>
      marketShellBlocked(
        minShellVersion: _minShellVersion,
        shellVersionCode: _shellVersionCode ?? 0,
      )
      ? marketUpgradeMessage(_minShellVersion)
      : '';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  /// 已装账原始记录：pluginId → 装上的版本（读改写走它，
  /// 对账视图见 [installedVersions]，不把对账结果写回账）。
  Future<Map<String, String>> _installedVersionsRaw() async {
    final prefs = await _prefs;
    final raw = prefs.getString(_installedKey);
    if (raw == null || raw.isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry('$k', '$v'));
      }
    } catch (_) {
      // 记录损坏当没装过：界面会重新给「安装」，不会卡在假已装。
    }
    return <String, String>{};
  }

  /// 已装记录 + vpm 模块实装对账：本地导入装的音乐模块
  /// 没走市场账，市场也要认已装（点打开/可更新/可卸载）；
  /// 按模块 id 与条目 pluginId/尾段对上，版本以实装为准。
  Future<Map<String, String>> installedVersions() async {
    final installed = await _installedVersionsRaw();
    try {
      final modules = await VpmModuleStore.instance.installed();
      for (final info in modules.values) {
        installed[info.id] = info.version;
        for (final entry in _entries) {
          if (entry.isVpm &&
              (entry.pluginId == info.id ||
                  entry.vpmTail == info.id.split('.').last)) {
            installed[entry.pluginId] = info.version;
          }
        }
      }
    } catch (_) {
      // 模块目录读不出不挡市场已装账。
    }
    // DS 二进制/服务/运行时实装对账：本地导入或依赖补装的
    // 没走市场账也认已装（打开/更新/卸载入口都在）。
    try {
      final dsLedger = await _readIdLedger(_dsIdsKey);
      final dsInstalled = await DsBinaryPluginStore.instance.installed();
      final serverInstalled = await DsServerPluginStore.instance.installed();
      final runtimes = await DsServerPluginStore.instance.installedRuntimes();
      for (final entry in _entries) {
        final recorded = dsLedger[entry.pluginId] ?? const <String>[];
        // 落盘 id 优先市场 id 后，记账丢了按尾段也能对上；
        // 旧版二进制名推导 id 靠记账兜底。
        final tail = entry.pluginId.split('.').last.toLowerCase();
        final candidates = {...recorded, tail};
        if (entry.isDsBinary) {
          for (final id in candidates) {
            final info = dsInstalled[id];
            if (info != null) installed[entry.pluginId] = info.version;
          }
        } else if (entry.isDsServer) {
          for (final id in candidates) {
            final info = serverInstalled[id] ?? serverInstalled[tail];
            if (info != null) installed[entry.pluginId] = info.version;
          }
        } else if (entry.isDsRuntime &&
            runtimes.containsKey(entry.pluginId.split('.').last)) {
          installed.putIfAbsent(entry.pluginId, () => entry.version);
        }
      }
      // apk 真装才记账：查系统包在不在，用户在安装器取消
      // 不显已装；账本旧假记账查不到包即摘掉。
      for (final entry in _entries) {
        if (!entry.isApk || entry.pkg.isEmpty) continue;
        final version = await AppUpdateBridge.instance.packageInstalledVersion(
          entry.pkg,
        );
        if (version != null) {
          installed[entry.pluginId] = entry.version.isEmpty
              ? version
              : entry.version;
        } else {
          installed.remove(entry.pluginId);
        }
      }
      final engines = await SystemEngineStore.instance.installed();
      for (final entry in _entries) {
        if (!entry.isDsEngine) continue;
        final info = engines[entry.pluginId.split('.').last];
        if (info != null) {
          installed[entry.pluginId] = info.version.isEmpty
              ? entry.version
              : info.version;
        }
      }
    } catch (_) {}
    return installed;
  }

  Future<void> _writeInstalled(Map<String, String> value) async {
    final prefs = await _prefs;
    await prefs.setString(_installedKey, jsonEncode(value));
  }

  /// 读索引：优先缓存，[refresh] 时走网络；网络失败回退缓存。
  Future<List<MarketPluginEntry>> load({bool refresh = false}) async {
    if (_loading) return _entries;
    _loading = true;
    try {
      _shellVersionCode =
          shellVersionCodeForTest ??
          (await AppUpdateBridge.instance.currentVersion()).build;
      final prefs = await _prefs;
      if (!refresh) {
        final cached = prefs.getString(_cacheKey);
        if (cached != null && cached.isNotEmpty) {
          final parsed = _parseIndexText(cached);
          if (parsed != null) {
            _applyParsed(parsed);
            return await _finishLoad(prefs, refresh: refresh);
          }
        }
      }
      final text = await _fetchIndexText();
      lastRefreshFailed = text == null;
      if (text != null) {
        final parsed = _parseIndexText(text);
        if (parsed != null) {
          // 镜像回旧索引不许倒退：缓存更新就留缓存（版本号
          // 显示倒退、在线导入下旧包都是这么来的）。
          final cachedText = prefs.getString(_cacheKey);
          final cachedParsed = (cachedText != null && cachedText.isNotEmpty)
              ? _parseIndexText(cachedText)
              : null;
          if (cachedParsed != null &&
              _compareIndexSignature(text, cachedText!) < 0) {
            _applyParsed(cachedParsed);
            return await _finishLoad(prefs, refresh: refresh);
          }
          _applyParsed(parsed);
          await prefs.setString(_cacheKey, text);
          return await _finishLoad(prefs, refresh: refresh);
        }
      }
      final cached = prefs.getString(_cacheKey);
      if (cached != null && cached.isNotEmpty) {
        final parsed = _parseIndexText(cached);
        if (parsed != null) {
          _applyParsed(parsed);
          return await _finishLoad(prefs, refresh: refresh);
        }
        // 坏缓存自清：解析不了就删，下次走网络重拉，不反复撞坏数据。
        await prefs.remove(_cacheKey);
      }
      return await _finishLoad(prefs, refresh: refresh);
    } finally {
      _loading = false;
    }
  }

  /// MuseTV 第二市场已删（用户 2026-12-24 17:57 令插件
  /// 市场除了站点只要 MusicK、其他全部删除）：不再拉取、
  /// 不再合并，旧缓存一并清掉防复活；市场只剩自家索引
  /// 的站点条目与 MusicK（列出/安装口径见 isMarketPurged）。
  Future<List<MarketPluginEntry>> _finishLoad(
    SharedPreferences prefs, {
    required bool refresh,
  }) async {
    if (prefs.containsKey(_museTvCacheKey)) {
      await prefs.remove(_museTvCacheKey);
    }
    _entries = _entries.where((e) => !e.isMuseTv).toList();
    return _entries;
  }

  ({
    String name,
    List<MarketPluginEntry> plugins,
    int minShellVersion,
    String updatedAt,
  })?
  _parseIndexText(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final rows = decoded['plugins'];
      if (rows is! List) return null;
      final plugins = <MarketPluginEntry>[];
      for (final row in rows) {
        if (row is! Map) continue;
        final entry = MarketPluginEntry.fromJson(
          Map<String, dynamic>.from(row),
        );
        if (entry != null) plugins.add(entry);
      }
      final rawMin = decoded['minShellVersion'];
      return (
        name: '${decoded['name'] ?? '插件市场'}',
        plugins: plugins,
        minShellVersion: rawMin is num
            ? rawMin.toInt()
            : int.tryParse('${rawMin ?? ''}') ?? 0,
        updatedAt: '${decoded['updatedAt'] ?? ''}'.trim(),
      );
    } catch (_) {
      return null;
    }
  }

  void _applyParsed(
    ({
      String name,
      List<MarketPluginEntry> plugins,
      int minShellVersion,
      String updatedAt,
    })
    parsed,
  ) {
    _indexName = parsed.name;
    _minShellVersion = parsed.minShellVersion;
    // 旧版整页锁：条目不下发，界面只显升级文案。
    _entries = blockedMessage.isEmpty
        ? parsed.plugins
        : const <MarketPluginEntry>[];
  }

  /// 索引新旧签名（2027-01-02 市场刷新定根）：updatedAt 只
  /// 有日期粒度，同日多次推送旧镜像判不出旧。签名 =
  /// (updatedAt, 条目数, id@version 全量串)，比大小先比日
  /// 期、再比条目数、最后比版本串字典序——新名新版必胜。
  static (String, int, String) _indexSignature(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return ('', 0, '');
      final rows = decoded['plugins'];
      if (rows is! List) return ('', 0, '');
      final sig = rows
          .whereType<Map>()
          .map((r) => '${r['pluginId'] ?? r['id'] ?? ''}@${r['version'] ?? ''}')
          .join('|');
      return ('${decoded['updatedAt'] ?? ''}'.trim(), rows.length, sig);
    } catch (_) {
      return ('', 0, '');
    }
  }

  static int _compareIndexSignature(String a, String b) {
    final sa = _indexSignature(a);
    final sb = _indexSignature(b);
    final byDate = sa.$1.compareTo(sb.$1);
    if (byDate != 0) return byDate;
    final byCount = sa.$2.compareTo(sb.$2);
    if (byCount != 0) return byCount;
    return sa.$3.compareTo(sb.$3);
  }

  Future<String?> _fetchIndexText() async {
    // 多路并行 + 选最新（2027-01-02 市场刷新定根）：旧法
    // raw→gh-proxy→jsDelivr 首路成功即接受，gh-proxy 断
    // 流/回同日旧缓存就把旧索引当新版，静默刷新签名没变
    // 界面永远旧缓存。改全部候选并行拉（每拉带时间戳穿
    // 透缓存），按新旧签名选最新一份；全失败自动重试一
    // 轮换路，再失败才回落缓存。
    for (var round = 0; round < 2; round++) {
      final bust = DateTime.now().millisecondsSinceEpoch;
      final results = await Future.wait([
        for (final url in kPluginMarketIndexCandidates)
          () async {
            try {
              final res = await http
                  .get(Uri.parse('$url?t=$bust'))
                  .timeout(const Duration(seconds: 20));
              if (res.statusCode == 200 && res.body.length > 64) {
                return res.body;
              }
            } catch (_) {}
            return null;
          }(),
      ]);
      String? best;
      for (final text in results) {
        if (text == null) continue;
        if (best == null || _compareIndexSignature(text, best) > 0) {
          best = text;
        }
      }
      if (best != null) return best;
    }
    return null;
  }

  /// 安装一个条目：下载 → 校验 → 解包 → 按载荷类型落进本树。
  /// 装完任何插件（合集/单站/直播包/idj/enc）都强制复验
  /// 随包内置直播 29 源：装插件不许把内置源弄没（2026-12-14
  /// 用户报装完插件直播源消失，此前只有合集路验齐）。
  /// 市场变更后验齐随包内置直播 29 源（装/卸/链接导入
  /// 统一收口）：装站点插件是直播源消失主症（2026-12-14
  /// 用户再报「安装完站点插件直播源又没有了」）——合集装
  /// 载会把 sqlSources 清空重组、单站登记会触发站表对账，
  /// 任一程把直播表冲空后都必须当场把随包内置验回来，
  /// 不等用户进直播页才发现。装失败也验：半程副作用
  /// （库已写入/站表已清）同样能冲掉直播表。
  Future<void> _verifyLiveBuiltinAfterMarketChange() async {
    try {
      await LiveSources.ensureBuiltinLoaded(force: true);
    } catch (_) {}
  }

  /// 自动装齐爬虫工具（2026-12-18 用户令：不会命令、要
  /// 自动安装依赖、依赖官方优先）：缺工具先从 Termux 官方
  /// 仓库拉（验 SHA），拉不到走自家市场镜像（爬虫工具专区
  /// 同源条目、下载验大小 SHA），装完调用方自动续跑，
  /// 用户不去市场手动装、不输命令。日志明示来源与版本。
  Future<({bool ok, String message})> ensureCrawlerTool(
    String tool, {
    void Function(String line)? onLog,
  }) async {
    final runtime = CrawlerToolRuntime();
    final installed = await runtime.installedTools();
    if (installed.contains(tool)) return (ok: true, message: '工具 $tool 已装');
    List<String> plan;
    try {
      plan = crawlerToolInstallPlan([tool], installed: installed);
    } on FormatException catch (e) {
      return (ok: false, message: e.message);
    }
    for (final name in plan) {
      if ((await runtime.installedTools()).contains(name)) continue;
      // 官方优先：Termux 官方 aarch64 包。
      if (await runtime.installToolFromTermuxOfficial(name, onLog: onLog)) {
        continue;
      }
      // 镜像兜底：自家市场仓爬虫工具专区。
      onLog?.call('改从自家插件市场镜像自动下载工具 $name…');
      final entries = await load(refresh: true);
      MarketPluginEntry? entry;
      for (final e in entries) {
        if (e.isCrawlerTool && e.pluginId.split('.').last == name) {
          entry = e;
          break;
        }
      }
      if (entry == null) {
        return (ok: false, message: '工具 $name 官方拉不到、市场镜像也还没上架，装不了');
      }
      final outcome = await install(
        entry,
        onProgress: (value, label) {
          if (label.isNotEmpty) onLog?.call('工具 $name：$label');
        },
      );
      if (!outcome.ok) {
        return (ok: false, message: '工具 $name 自动安装失败：${outcome.message}');
      }
      onLog?.call('工具 $name 已从市场镜像装好（版本 ${entry.version}，校验通过）');
    }
    final now = await runtime.installedTools();
    if (!now.contains(tool)) {
      return (ok: false, message: '工具 $tool 自动安装后仍不可用');
    }
    return (ok: true, message: '工具 $tool 已自动装好');
  }

  Future<MarketInstallOutcome> install(
    MarketPluginEntry entry, {
    MarketProgress? onProgress,
  }) {
    return _serialized(() async {
      final outcome = await _installInner(entry, onProgress: onProgress);
      await _verifyLiveBuiltinAfterMarketChange();
      return outcome;
    });
  }

  /// 自动安装全部插件更新（2026-12-16 用户令）：刷新索引后
  /// 已装插件只要市场有更新版，后台串行逐个装完，不等用户
  /// 逐个点「更新」。单飞（重复触发共用同一轮）；单个失败
  /// 不拖死整轮，记退避半小时后下轮再试；没装的新插件
  /// 不自动装。返回本轮装好/失败清单供界面刷新与提示。
  Future<MarketAutoUpdateSummary> autoInstallUpdates({
    List<MarketPluginEntry>? entries,
  }) {
    final running = _autoUpdateFuture;
    if (running != null) return running;
    final future = _autoInstallUpdatesInner(entries: entries);
    _autoUpdateFuture = future;
    return future.whenComplete(() {
      if (identical(_autoUpdateFuture, future)) _autoUpdateFuture = null;
    });
  }

  Future<MarketAutoUpdateSummary> _autoInstallUpdatesInner({
    List<MarketPluginEntry>? entries,
  }) async {
    final list = entries ?? await load(refresh: true);
    if (blockedMessage.isNotEmpty) return const MarketAutoUpdateSummary();
    final installed = await installedVersions();
    final targets = marketAutoUpdateTargets(list, installed);
    if (targets.isEmpty) return const MarketAutoUpdateSummary();
    final now = (autoUpdateNowForTest ?? DateTime.now)();
    final attempts = await _readAutoUpdateAttempts();
    final updatedNames = <String>[];
    final failedNames = <String>[];
    var skipped = 0;
    for (final entry in targets) {
      final attemptKey = '${entry.pluginId}@${entry.version}';
      final lastMs = attempts[attemptKey] ?? 0;
      if (lastMs > 0 &&
          now.millisecondsSinceEpoch - lastMs <
              _autoUpdateRetryDelay.inMilliseconds) {
        skipped++;
        continue;
      }
      attempts[attemptKey] = now.millisecondsSinceEpoch;
      await _writeAutoUpdateAttempts(attempts);
      MarketInstallOutcome outcome;
      try {
        final forTest = autoUpdateInstallForTest;
        outcome = forTest != null ? await forTest(entry) : await install(entry);
      } catch (_) {
        outcome = const MarketInstallOutcome(ok: false, message: '自动更新失败');
      }
      if (outcome.ok) {
        updatedNames.add(entry.name);
        attempts.remove(attemptKey);
        await _writeAutoUpdateAttempts(attempts);
      } else {
        failedNames.add(entry.name);
      }
    }
    return MarketAutoUpdateSummary(
      updatedNames: updatedNames,
      failedNames: failedNames,
      skipped: skipped,
    );
  }

  Future<Map<String, int>> _readAutoUpdateAttempts() async {
    try {
      final raw = (await _prefs).getString(_autoUpdateAttemptsKey);
      if (raw == null || raw.isEmpty) return <String, int>{};
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry('$k', v is num ? v.toInt() : 0));
      }
    } catch (_) {}
    return <String, int>{};
  }

  Future<void> _writeAutoUpdateAttempts(Map<String, int> value) async {
    try {
      await (await _prefs).setString(_autoUpdateAttemptsKey, jsonEncode(value));
    } catch (_) {}
  }

  Future<MarketInstallOutcome> _installInner(
    MarketPluginEntry entry, {
    MarketProgress? onProgress,
  }) async {
    if (blockedMessage.isNotEmpty) {
      return MarketInstallOutcome(ok: false, message: blockedMessage);
    }
    final reason = entry.unsupportedReason;
    if (reason.isNotEmpty) {
      return MarketInstallOutcome(ok: false, message: reason);
    }
    onProgress?.call(0.02, '正在连接插件源…');
    final bytes = await _download(entry, onProgress: onProgress);
    if (bytes == null) {
      return const MarketInstallOutcome(ok: false, message: '下载失败，检查网络后重试');
    }
    if (entry.sha256.isNotEmpty) {
      onProgress?.call(0.55, '正在校验文件…');
      final digest = sha256.convert(bytes).toString();
      if (digest != entry.sha256) {
        return const MarketInstallOutcome(ok: false, message: '文件校验没通过，已放弃安装');
      }
    }

    if (entry.isSiteModule) {
      onProgress?.call(0.62, '正在装站点合集…');
      return _installSiteModuleBytes(bytes, entry, onProgress: onProgress);
    }

    if (entry.isEnc) {
      onProgress?.call(0.65, '正在安装 enc 插件…');
      try {
        final info = await EncPluginStore.instance.installBytes(
          bytes,
          name: entry.name,
        );
        final installed = await _installedVersionsRaw();
        installed[entry.pluginId] = entry.version;
        await _writeInstalled(installed);
        return MarketInstallOutcome(
          ok: true,
          message: '已安装 enc 插件「${info.name}」',
        );
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : 'enc 插件安装失败',
        );
      }
    }

    if (entry.isHope) {
      onProgress?.call(0.65, '正在安装 Hope 插件…');
      return _installHopeBytes(bytes, entry);
    }

    if (entry.isCrawlerTool) {
      onProgress?.call(0.65, '正在安装爬虫工具…');
      try {
        final runtime = CrawlerToolRuntime();
        final manifest = await runtime.installBytes(bytes);
        // 依赖自动安装：清单声明的依赖若市场里有对应工具包，
        // 由 ensureTools 按拓扑序补齐；本包依赖缺失时明示，
        // 不假装装好能跑。
        final installed = await runtime.installedTools();
        final missing = manifest.dependencies
            .where((d) => !installed.contains(d))
            .toList();
        final versions = await _installedVersionsRaw();
        versions[entry.pluginId] = entry.version;
        await _writeInstalled(versions);
        return MarketInstallOutcome(
          ok: true,
          message: missing.isEmpty
              ? '已安装爬虫工具「${manifest.name}」'
              : '已安装爬虫工具「${manifest.name}」，还缺依赖 ${missing.join('、')}，装齐后可用',
        );
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : '爬虫工具安装失败',
        );
      }
    }

    if (entry.isDsBinary) {
      onProgress?.call(0.65, '正在安装 DS 插件…');
      try {
        final info = await DsBinaryPluginStore.instance.installBytes(
          bytes,
          preferredId: entry.isMuseTv ? entry.pluginId.split('.').last : '',
        );
        final ledger = await _readIdLedger(_dsIdsKey);
        ledger[entry.pluginId] = [info.id];
        await _writeIdLedger(_dsIdsKey, ledger);
        final installed = await _installedVersionsRaw();
        installed[entry.pluginId] = entry.version;
        await _writeInstalled(installed);
        return MarketInstallOutcome(
          ok: true,
          message:
              '已安装「${info.title}」，点打开即可使用'
              '${_dsBinaryNote(entry, info)}',
        );
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : 'DS 插件安装失败',
        );
      }
    }

    if (entry.isDsRuntime) {
      onProgress?.call(0.65, '正在安装运行时…');
      try {
        final id = await DsServerPluginStore.instance.installRuntimeBytes(
          bytes,
        );
        final installed = await _installedVersionsRaw();
        installed[entry.pluginId] = entry.version;
        await _writeInstalled(installed);
        return MarketInstallOutcome(
          ok: true,
          message: id == 'proot'
              ? '已安装运行时「${entry.name}」（链接名已补齐）；'
                    '本壳暂无 Linux 沙盒界面，此运行时未适配打开，不假报能用'
              : '已安装运行时「${entry.name}」（$id），服务包可直接引用',
        );
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : '运行时安装失败',
        );
      }
    }

    if (entry.isDsServer) {
      onProgress?.call(0.65, '正在安装服务包…');
      try {
        final synthId =
            kMuseTvSynthServerIds.contains(entry.pluginId.split('.').last)
            ? entry.pluginId.split('.').last
            : '';
        final info = parseDsServerZip(bytes, synthId: synthId);
        if (info == null) {
          return const MarketInstallOutcome(
            ok: false,
            message: '不是 DS 服务包（缺根部 server.json）',
          );
        }
        // 依赖运行时自动补装：缺 nodejs/php 先从 MuseTV
        // 市场同源条目下载装好，不让用户手动先装。
        if (!await ensureDsRuntime(info.runtimeMarketId)) {
          return MarketInstallOutcome(
            ok: false,
            message:
                '「${info.name}」需要 ${info.runtimeMarketId} 运行时，'
                '自动补装失败，检查网络后重试',
          );
        }
        final installedInfo = await DsServerPluginStore.instance.installBytes(
          bytes,
          synthId: synthId,
        );
        final ledger = await _readIdLedger(_dsIdsKey);
        ledger[entry.pluginId] = [installedInfo.id];
        await _writeIdLedger(_dsIdsKey, ledger);
        final installed = await _installedVersionsRaw();
        installed[entry.pluginId] = entry.version;
        await _writeInstalled(installed);
        final wireNote = await _wireDsServerConsumer(installedInfo);
        return MarketInstallOutcome(
          ok: true,
          message: '已安装服务「${installedInfo.name}」，点打开即可使用$wireNote',
        );
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : '服务包安装失败',
        );
      }
    }

    if (entry.isDsEngine) {
      onProgress?.call(0.65, '正在安装系统引擎…');
      try {
        final engineId = entry.pluginId.split('.').last;
        final info = await SystemEngineStore.instance.installBytes(
          id: engineId,
          version: entry.version,
          bytes: bytes,
          isApk: entry.url.toLowerCase().endsWith('.apk'),
        );
        var note = '已安装系统引擎「${entry.name}」：${info.honestNote}';
        if (info.installMode == 'apk') {
          final failure = await AppUpdateBridge.instance.installApk(
            '${info.dirPath}/engine.apk',
          );
          if (failure != null) {
            return MarketInstallOutcome(
              ok: false,
              message: '系统安装器没打开：${failure.message}',
            );
          }
          note = '已打开系统安装器安装引擎「${entry.name}」：${info.honestNote}';
        }
        final installed = await _installedVersionsRaw();
        installed[entry.pluginId] = entry.version;
        await _writeInstalled(installed);
        return MarketInstallOutcome(ok: true, message: note);
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : '系统引擎安装失败',
        );
      }
    }

    if (entry.isDsSource) {
      onProgress?.call(0.65, '正在安装源包…');
      return _installDsSourceBytes(bytes, entry);
    }

    if (entry.isApk) {
      onProgress?.call(0.65, '正在准备安装包…');
      try {
        final support = await getApplicationSupportDirectory();
        final dir = Directory('${support.path}/market_apks');
        await dir.create(recursive: true);
        final file = File(
          '${dir.path}/${entry.pluginId.replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '_')}.apk',
        );
        await file.writeAsBytes(bytes, flush: true);
        final failure = await AppUpdateBridge.instance.installApk(file.path);
        if (failure != null) {
          return MarketInstallOutcome(
            ok: false,
            message: '系统安装器没打开：${failure.message}',
          );
        }
        // 不假记账：安装器里取消不算装好；装完回市场按
        // pkg 查包自动认已装（installedVersions 对账）。
        return MarketInstallOutcome(
          ok: true,
          message: '已打开系统安装器安装「${entry.name}」，装完回市场自动认已装、点打开调起应用',
        );
      } catch (e) {
        return MarketInstallOutcome(ok: false, message: 'apk 安装失败：$e');
      }
    }

    if (entry.isVpm) {
      onProgress?.call(0.65, '正在安装${entry.role.category}模块…');
      try {
        final info = await VpmModuleStore.instance.installBytes(bytes);
        final ledger = await _readIdLedger(_vpmIdsKey);
        // 别名双账清理：同模块只留当前条目一本账。
        for (final alias in marketEntryAliasIds(entry.pluginId)) {
          if (alias != entry.pluginId) ledger.remove(alias);
        }
        ledger[entry.pluginId] = [info.id];
        await _writeIdLedger(_vpmIdsKey, ledger);
        final installed = await _installedVersionsRaw();
        for (final alias in marketEntryAliasIds(entry.pluginId)) {
          if (alias != entry.pluginId) installed.remove(alias);
        }
        installed[entry.pluginId] = entry.version.isEmpty
            ? info.version
            : entry.version;
        await _writeInstalled(installed);
        // 手动再装唱KTV 已清卸载墓碑：pan jar 站行同路
        // 恢复登记，不等重启（卸载时连站一起摘的对位）。
        if (info.id == kKtvModuleId) {
          try {
            await SourceRegistry.instance.syncBuiltinPanKtvJarSite();
          } catch (_) {}
        }
        // 引擎模块装完即加载登记站源（attach+engine+
        // registerSource），不等打开页面。
        if (info.autoLoad) {
          unawaited(vpmLoadModule(info));
        }
        return MarketInstallOutcome(
          ok: true,
          message:
              '已安装${entry.role.category}模块「${info.name}」，点打开即可使用'
              '${info.isVpn ? '；设备 VPN 须整包声明 VpnService，本版只开界面与本地代理，VPN 模式明示不支持' : ''}'
              '${info.isEngine ? '；引擎已加载，登记的站源进站点列表' : ''}',
        );
      } catch (e) {
        return MarketInstallOutcome(
          ok: false,
          message: e is FormatException ? e.message : '模块安装失败',
        );
      }
    }

    if (entry.isIdj) {
      onProgress?.call(0.65, '正在安装插件…');
      return _installIdjBytes(bytes, entry);
    }

    onProgress?.call(0.6, '正在解包…');
    final ({FxpManifest manifest, Map<String, List<int>> files}) parsed;
    try {
      // 索引 sha256 上面已对整文件验过（entry.sha256 非空且对上
      // 才走到这）：漏写文件尾校验的包（潮流AV/91三级 1.0.1）
      // 凭整文件哈希+逐载荷哈希放行，见 parseFxpPackage。
      parsed = parseFxpPackage(
        bytes,
        wholeFileShaVerified: entry.sha256.isNotEmpty,
      );
    } on FormatException catch (e) {
      // 解包失败明示真实原因，不许只报「格式不识别」。
      return MarketInstallOutcome(ok: false, message: e.message);
    } catch (_) {
      return const MarketInstallOutcome(ok: false, message: '这个包不是本机能识别的插件格式');
    }
    onProgress?.call(0.75, '正在释放文件…');
    return _installFxpPackage(
      parsed.manifest,
      parsed.files,
      entry,
      onProgress: onProgress,
    );
  }

  /// 运行时自动补装公用口：安装服务包与打开服务（运行时
  /// 后被卸载/损坏）共用，不让用户手动先装、不输命令。
  Future<bool> ensureDsRuntime(String runtimeId) async {
    if (await DsServerPluginStore.instance.runtimeExe(runtimeId) != null) {
      return true;
    }
    if (_entries.isEmpty) await load();
    MarketPluginEntry? runtimeEntry;
    for (final e in _entries) {
      if (e.isDsRuntime && e.pluginId == 'musetv.$runtimeId') {
        runtimeEntry = e;
        break;
      }
    }
    if (runtimeEntry == null) return false;
    final runtimeBytes = await _download(runtimeEntry);
    if (runtimeBytes == null ||
        (runtimeEntry.sha256.isNotEmpty &&
            sha256.convert(runtimeBytes).toString() != runtimeEntry.sha256)) {
      return false;
    }
    await DsServerPluginStore.instance.installRuntimeBytes(runtimeBytes);
    final versions = await _installedVersionsRaw();
    versions[runtimeEntry.pluginId] = runtimeEntry.version;
    await _writeInstalled(versions);
    return true;
  }

  String _dsBinaryNote(MarketPluginEntry entry, DsBinaryPluginInfo info) {
    final tail = entry.pluginId.split('.').last.toLowerCase();
    return switch (tail) {
      'mediaproxy' => '；这是媒体代理服务形态，播放链暂未走此代理，打开页看服务状态',
      'frp' ||
      'clash-meta' => '；配置文件 ${info.configPaths.join('、')}，打开页可编辑，改完重启服务生效',
      'openlist' || 'filebrowser' => '；要写手机根目录，打开前会检查所有文件访问权限并引导授权',
      _ => '',
    };
  }

  /// 服务消费端接线（2026-12-24 审计：服务能起页能开，
  /// 但弹幕/EPG/朗读/直播订阅没人接，用户自己抄地址）：
  /// 装完自动写对应设置/登记订阅，卸载时同路摘除。
  Future<String> _wireDsServerConsumer(DsServerInfo info) async {
    try {
      final prefs = await _prefs;
      switch (info.id) {
        case 'danmu-api':
          await prefs.setString(
            'danmu_api_url',
            'http://127.0.0.1:${info.port}',
          );
          unawaited(DsServerPluginStore.instance.ensureRunning(info.id));
          return '；弹幕接口已接入播放器（自动匹配弹幕）';
        case 'epg-tool':
          await prefs.setString(
            'live_epg_url',
            'http://127.0.0.1:${info.port}/t.xml',
          );
          unawaited(DsServerPluginStore.instance.ensureRunning(info.id));
          return '；直播节目单已接入本机 EPG 服务';
        case 'ra-tts':
          await prefs.setString(
            'ra_tts_url',
            'http://127.0.0.1:${info.port}/api/text-to-speech'
                '?voice=zh-CN-XiaoxiaoNeural&rate={{speakSpeedPct}}'
                '&volume=100&pitch=0&text={{speakText}}',
          );
          return '；网络朗读已接入听书朗读';
        case 'iptv':
        case 'iptv-service':
          await LiveSubscriptionStore.instance.upsertMarket(
            id: 'musetv_iptv_service',
            name: 'iPTV 直播源管理',
            kind: LiveSubscription.kindUrl,
            url: 'http://127.0.0.1:${info.port}/interface.m3u',
            epg: 'http://127.0.0.1:${info.port}/playback.xml',
          );
          unawaited(DsServerPluginStore.instance.ensureRunning(info.id));
          return '；直播订阅已登记（首次抓取约 1-2 分钟后频道可用）';
        case 'pan-driver':
          await prefs.setString(
            'pan_driver_url',
            'http://127.0.0.1:${info.port}',
          );
          return '；网盘驱动服务已起，本壳暂无 fm.pan 消费端，'
              '打开页可管理登录（明示，不假报已接网盘）';
        default:
          return '';
      }
    } catch (_) {
      return '';
    }
  }

  Future<void> _unwireDsServerConsumer(String id) async {
    try {
      final prefs = await _prefs;
      switch (id) {
        case 'danmu-api':
          await prefs.remove('danmu_api_url');
        case 'epg-tool':
          await prefs.remove('live_epg_url');
        case 'ra-tts':
          await prefs.remove('ra_tts_url');
        case 'iptv':
        case 'iptv-service':
          await LiveSubscriptionStore.instance.remove('musetv_iptv_service');
        case 'pan-driver':
          await prefs.remove('pan_driver_url');
      }
    } catch (_) {}
  }

  Future<List<int>?> _download(
    MarketPluginEntry entry, {
    MarketProgress? onProgress,
  }) async {
    final injected = downloadBytesForTest;
    if (injected != null) return injected(entry);
    final base = Uri.parse(kPluginMarketIndexUrl);
    final target = base.resolve(entry.url).toString();
    List<int>? hashMismatch;
    for (final url in <String>[
      target,
      // jsDelivr 单文件 20MB 上限：node 工具包 34MB 走它必失败，
      // 大包跳过该路直接走代理（2026-12-18 node 集成）。
      if (!entry.url.startsWith('http') && entry.size <= 20 * 1024 * 1024)
        'https://cdn.jsdelivr.net/gh/hoyittvggfh45/fanren-apk-plugins@main/${entry.url}',
      for (final proxy in kPluginMarketProxies) '$proxy$target',
    ]) {
      try {
        onProgress?.call(0.1, '正在下载…');
        final res = await http
            .get(Uri.parse(url))
            // 大包（node 34MB）45 秒下不完：按大小放宽，每 MB 多 3 秒。
            .timeout(Duration(seconds: 45 + (entry.size ~/ (1024 * 1024)) * 3));
        if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
          // 镜像/代理回旧缓存包时哈希对不上：不拿它判死，换下
          // 一路再下（jsDelivr @main 长缓存回旧包同病）。
          if (entry.sha256.isNotEmpty &&
              sha256.convert(res.bodyBytes).toString() != entry.sha256) {
            hashMismatch = res.bodyBytes;
            continue;
          }
          onProgress?.call(0.5, '下载完成');
          return res.bodyBytes;
        }
      } catch (_) {
        // 换下一个前缀。
      }
    }
    // 全路哈希都对不上：回最后一包让上层报「文件校验没通过」，
    // 不冒充下载失败。
    return hashMismatch;
  }

  /// 站点合集包（sitemod）：装站点库 + 装内置站点模块。
  ///
  /// 影视区站点剥离出版本后，随包既没有站点库、也没有影视站模块；用户从
  /// 市场点一次安装，这里把两样都放回去：
  /// * `site_library.sql.gz` → `<应用支持目录>/site_library/plugin_site_library.sql.gz`
  ///   （库装载链优先读它，库本身的签名与哈希原样保留）；
  /// * `sites.json` → [BuiltinSiteModules.installFromText]（同 id 覆盖更新）。
  Future<MarketInstallOutcome> _installSiteModuleBytes(
    List<int> bytes,
    MarketPluginEntry entry, {
    MarketProgress? onProgress,
  }) async {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes, verify: true);
    } catch (_) {
      return const MarketInstallOutcome(ok: false, message: '这个站点包打不开，文件可能没下全');
    }
    List<int>? libraryBytes;
    String? sitesJson;
    for (final file in archive) {
      if (!file.isFile) continue;
      final name = file.name.split('/').last;
      if (name == 'site_library.sql.gz' || name == 'site_library.sql') {
        libraryBytes = file.content as List<int>;
      } else if (name == 'sites.json') {
        sitesJson = utf8.decode(
          file.content as List<int>,
          allowMalformed: true,
        );
      }
    }
    if (libraryBytes == null && sitesJson == null) {
      return const MarketInstallOutcome(ok: false, message: '这个站点包里没有站点数据');
    }
    var added = 0;
    if (libraryBytes != null) {
      try {
        onProgress?.call(0.72, '正在写入站点库…');
        final support = await getApplicationSupportDirectory();
        final dir = Directory('${support.path}/site_library');
        await dir.create(recursive: true);
        final gzipped =
            libraryBytes.length > 2 &&
            libraryBytes[0] == 0x1f &&
            libraryBytes[1] == 0x8b;
        final target = File(
          '${dir.path}/plugin_site_library'
          '${gzipped ? '.sql.gz' : '.sql'}',
        );
        await target.writeAsBytes(libraryBytes, flush: true);
      } catch (_) {
        return const MarketInstallOutcome(
          ok: false,
          message: '站点库写入失败，检查存储空间后重试',
        );
      }
    }
    if (sitesJson != null) {
      onProgress?.call(0.85, '正在登记站点…');
      final imported = await BuiltinSiteModules.installFromText(sitesJson);
      added += imported.installed + imported.replaced;
      // 记账：卸载时按这份名单删模块，不误删用户自装站。
      try {
        final decoded = jsonDecode(sitesJson);
        final rows = decoded is Map ? decoded['sites'] : decoded;
        if (rows is List) {
          final ledger = await _readIdLedger(_siteModuleIdsKey);
          ledger[entry.pluginId] = [
            for (final row in rows)
              if (row is Map && '${row['id'] ?? ''}'.trim().isNotEmpty)
                '${row['id']}'.trim(),
          ];
          await _writeIdLedger(_siteModuleIdsKey, ledger);
        }
      } catch (_) {}
    }
    // 影视区站点解锁：站点库里 `type=video` 的影视站对账时才登记进站表，
    // 置位后立刻对账一次，用户不用重启就能在影视区看到站点。
    onProgress?.call(0.9, '正在放开影视站点…');
    try {
      await SourceRegistry.instance.setFilmSitesUnlocked(true);
    } catch (_) {}
    // 装好之后把「老库已清」的标记与装载戳清掉，下次启动走新库重新装。
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('site_library_stripped_purge_v1');
      await prefs.remove('site_library_bundled_asset_sha256_v1');
      await prefs.remove('site_library_bundled_direct_sha256_v1');
    } catch (_) {}
    onProgress?.call(0.95, '正在装载站点…');
    var loadTimedOut = false;
    try {
      // 已装载会话里 ensure 是快路返回；直播源缺失时必须
      // 走完整装载把刚写入的插件站点库真装进来（2026-12-12
      // 直播源消失定根：残缺装载＋ensure no-op 让新库本
      // 会话永不生效）。装载给 90 秒上限：超时不卡安装弹窗，
      // 装载单飞在后台继续，装完读点自动刷新（2026-12-13
      // 合集装载弹窗卡住不消失定根）。
      final library = SiteLibraryService.instance;
      // 装合集后必须真装新写入的插件库：此前已装载且直播
      // 组齐时走 ensureLoadedForRead 快路直接返回，新库本
      // 会话永不生效；重启后插件库优先于随包库，若插件库
      // 无直播行又触发自愈重装循环，直播看起来被合集屏蔽
      // （2026-12-14 群反馈）。ensure 两程：第一程若是装
      // 包前就在飞的旧装载，第二程把新库装进来（已装成
      // 时第二程是戳快路）。装完抽随包内置直播验齐，内置
      // 常驻不被任何插件库覆盖。
      Future<void> loadNewLibrary() async {
        await library.ensureBundledSiteLibraryLoaded();
        await library.ensureBundledSiteLibraryLoaded();
        await LiveSources.ensureBuiltinLoaded(force: true);
      }

      await loadNewLibrary().timeout(
        const Duration(seconds: 90),
        onTimeout: () => loadTimedOut = true,
      );
    } catch (_) {
      loadTimedOut = true;
    }
    // 装载完成后必须再对账:装载前那次对账时站表还是随包库,
    // origin已翻plugin,会把随包站复制一份进导入区串区重复;
    // 装完不对账重复态停到重启。超时则后台装完由读点对账。
    if (!loadTimedOut) {
      try {
        await SourceRegistry.instance.syncSqlSites();
      } catch (_) {}
    }
    // 内置核心包：装上即内置站全开，站表当场重建。
    if (entry.isCorePackage) {
      await BuiltinCoreMode.setInstalled(true);
      try {
        await SourceRegistry.instance.refreshAfterCoreModeChange();
      } catch (_) {}
    }
    final installed = await _installedVersionsRaw();
    installed[entry.pluginId] = entry.version;
    await _writeInstalled(installed);
    return MarketInstallOutcome(
      ok: true,
      message: loadTimedOut
          ? '合集已装好，站点库装载较慢在后台继续，稍后回首页自动刷新；仍无内容可重启软件重试'
          : entry.isCorePackage
          ? '已装好内置核心，内置站全开'
          : added > 0
          ? '已装好影视站点合集（$added 个内置站＋站点库）'
          : '已装好影视站点合集（站点库）',
      addedSites: added,
    );
  }

  /// Hope 插件包（zip）：交 Hope 仓库装（试加载后落盘），
  /// 对账登记成站，装完在对应区切站里能选、能播。
  Future<MarketInstallOutcome> _installHopeBytes(
    List<int> bytes,
    MarketPluginEntry entry,
  ) async {
    try {
      final registry = SourceRegistry.instance;
      await registry.load();
      final result = await registry.hopeStore.installBytes(bytes);
      await registry.syncHopePluginSites();
      final installed = await _installedVersionsRaw();
      installed[entry.pluginId] = entry.version;
      await _writeInstalled(installed);
      final names = result.installed.map((m) => m.name).join('、');
      return MarketInstallOutcome(
        ok: true,
        message:
            '已安装 Hope 插件「$names」'
            '${result.skipped > 0 ? '（${result.skipped} 个试加载失败已跳过）' : ''}',
        addedSites: result.installed.length,
      );
    } catch (error) {
      return MarketInstallOutcome(
        ok: false,
        message: error is HopePluginFailure ? error.message : 'Hope 插件安装失败',
      );
    }
  }

  /// 文本插件包（.idjplugin）：交 idj 仓库装，装完进插件区。
  Future<MarketInstallOutcome> _installIdjBytes(
    List<int> bytes,
    MarketPluginEntry entry,
  ) async {
    try {
      final text = utf8.decode(bytes, allowMalformed: true);
      final registry = SourceRegistry.instance;
      await registry.load();
      final plugin = await registry.idjStore.installBundleText(text);
      final installed = await _installedVersionsRaw();
      installed[entry.pluginId] = entry.version;
      await _writeInstalled(installed);
      return MarketInstallOutcome(
        ok: true,
        message: '${plugin.entry.name} 已安装',
        addedSites: 1,
      );
    } catch (error) {
      return MarketInstallOutcome(
        ok: false,
        message: '安装失败：${idjPluginUserErrorText(error, '插件包不完整')}',
      );
    }
  }

  /// FXPK 包分发：py 行 → py 站点；jar 行 → jar 载荷落盘＋
  /// jarImport 站行；其余行本版没有消费端，按不支持跳过并
  /// 如实计数。任一行落地即算装上，全落空才整单失败。
  Future<MarketInstallOutcome> _installFxpPackage(
    FxpManifest manifest,
    Map<String, List<int>> files,
    MarketPluginEntry entry, {
    MarketProgress? onProgress,
  }) async {
    final registry = SourceRegistry.instance;
    await registry.load();
    var added = 0;
    final skipped = <String>[];
    final skippedReasons = <String>[];
    final liveSubIds = <String>[];
    // 海阔规则载荷：进海阔仓库（同名替换口径），站表走
    // hiker: 零回落同路；规则 id 记账供卸载摘除。
    if (manifest.hikerFile.isNotEmpty) {
      final payload = files['$fxpHikerDir/${manifest.hikerFile}'];
      if (payload != null) {
        try {
          final store = HaikuoStore();
          final result = await store.importBytes(
            payload,
            origin: '插件市场：${entry.name}',
          );
          final ledger = await _readIdLedger(_hikerIdsKey);
          ledger[entry.pluginId] = [
            for (final p in [...result.added, ...result.updated]) p.id,
          ];
          await _writeIdLedger(_hikerIdsKey, ledger);
          added += result.added.length + result.updated.length;
        } catch (_) {
          skipped.add(entry.name);
        }
      }
    }
    if (manifest.moduleId == 'actress') {
      await ActressModuleGate.setInstalled(true);
      added++;
    }
    for (final row in manifest.stations) {
      if (row.kind == 'jarImport') {
        if (await _installFxpJarRow(manifest, files, row)) {
          added++;
        } else {
          skipped.add(row.name);
        }
        continue;
      }
      if (row.kind == 'liveM3u' || row.kind == 'livePlatform') {
        final reason = await _installFxpLiveRow(files, row);
        if (reason == null) {
          added++;
          liveSubIds.add('market_${row.id}');
        } else {
          skipped.add(row.name);
          skippedReasons.add(reason);
        }
        continue;
      }
      // 格式层里 py 站点行的 kind 值就是 pyImport（不是 py）。
      if (row.kind != 'pyImport' || row.file.isEmpty) {
        skipped.add(row.name);
        continue;
      }
      final payload = files['$fxpPyDir/${row.file}'];
      if (payload == null) {
        skipped.add(row.name);
        continue;
      }
      final source = utf8.decode(payload, allowMalformed: true);
      try {
        await registry.addPyImport(
          row.name,
          source,
          contentType: _contentTypeOf(row.zone),
          fileBaseName: '${manifest.pluginId}_${row.id}',
          extra: {
            'siteZone': 'plugin',
            'pluginId': manifest.pluginId,
            // B8：包内成年标记与站身份此前全丢——成人站没开
            // 18 也露脸，重装又认不出同站重复登记。
            'marketStationId': row.id,
            'isAdult': row.adult,
            'adult': row.adult,
            if (row.zone == 'drama') 'shortDrama': true,
          },
        );
        added++;
      } catch (_) {
        skipped.add(row.name);
      }
    }
    if (added == 0) {
      return MarketInstallOutcome(
        ok: false,
        message: skipped.isEmpty
            ? '包里没有能用的站点'
            : skippedReasons.isNotEmpty
            ? '装不上：${skippedReasons.first}'
            : '包里的内容本机装不上（${skipped.length} 项未导入）',
      );
    }
    if (liveSubIds.isNotEmpty) {
      final ledger = await _readIdLedger(_liveIdsKey);
      ledger[entry.pluginId] = liveSubIds;
      await _writeIdLedger(_liveIdsKey, ledger);
    }
    // B8：装成后扫本包的重复/过期登记行（旧版重装堆的同
    // 站多条、新版已删的站），只扫本 pluginId 的行。
    try {
      final staleIds = marketStaleRowIds(
        registry.custom,
        pluginId: manifest.pluginId,
        keepStationIds: {
          for (final row in manifest.stations)
            if (row.kind == 'pyImport' || row.kind == 'jarImport') row.id,
        },
      );
      for (final id in staleIds) {
        await registry.removeCustom(id);
      }
    } catch (_) {}
    onProgress?.call(0.95, '正在登记站点…');
    final installed = await _installedVersionsRaw();
    installed[entry.pluginId] = entry.version;
    await _writeInstalled(installed);
    return MarketInstallOutcome(
      ok: true,
      message: skipped.isEmpty
          ? '已装好 $added 个站点'
          : '已装好 $added 个站点，${skipped.length} 个跳过',
      addedSites: added,
    );
  }

  /// FXPK 直播行分发：登记进直播订阅，直播页「导入源」组常驻
  /// 显示（同 id 覆盖不重复）。liveM3u 包内载荷存快照、远程
  /// 地址只登记；livePlatform 登记平台地址。
  /// 返回 null = 装上；非空 = 没装上的真实原因（弹窗明示）。
  Future<String?> _installFxpLiveRow(
    Map<String, List<int>> files,
    FxpStationRow row,
  ) async {
    try {
      final uaEpg = fxpLiveUaEpgOf(row);
      final store = LiveSubscriptionStore.instance;
      final id = 'market_${row.id}';
      if (row.kind == 'livePlatform') {
        if (row.homeUrl.isEmpty) return '「${row.name}」缺少平台直播地址';
        await store.upsertMarket(
          id: id,
          name: row.name,
          kind: LiveSubscription.kindPlatform,
          url: row.homeUrl,
          epg: uaEpg.epg,
          adult: row.adult,
          ua: uaEpg.ua,
        );
        return null;
      }
      if (row.file.isNotEmpty) {
        final payload = files['$fxpLiveDir/${row.file}'];
        if (payload == null) return '「${row.name}」包里缺少直播文件 ${row.file}';
        await store.upsertMarket(
          id: id,
          name: row.name,
          kind: LiveSubscription.kindFile,
          content: utf8.decode(payload, allowMalformed: true),
          epg: uaEpg.epg,
          adult: row.adult,
          ua: uaEpg.ua,
        );
        return null;
      }
      if (row.homeUrl.isEmpty) return '「${row.name}」缺少直播地址';
      await store.upsertMarket(
        id: id,
        name: row.name,
        kind: LiveSubscription.kindUrl,
        url: row.homeUrl,
        epg: uaEpg.epg,
        adult: row.adult,
        ua: uaEpg.ua,
      );
      return null;
    } on FormatException catch (e) {
      return '「${row.name}」${e.message}';
    } catch (e) {
      return '「${row.name}」登记直播订阅失败：$e';
    }
  }

  /// FXPK jar 行分发：jar 载荷落盘到包目录 jars/（与模块同根
  /// `fxp_plugins/pluginId/`）→ jarMd5 声明了就验 → 登记
  /// jarImport 站行（运行时 JarBridge 吃本地路径，内置 jar
  /// 同口径）。失败返回 false（调用方计数跳过）。
  Future<bool> _installFxpJarRow(
    FxpManifest manifest,
    Map<String, List<int>> files,
    FxpStationRow row,
  ) async {
    final payload = files['$fxpJarDir/${row.jarFile}'];
    if (payload == null) return false;
    if (row.jarMd5.isNotEmpty &&
        JarBridge.md5Hex(payload) != row.jarMd5.toLowerCase()) {
      return false;
    }
    try {
      final support = await getApplicationSupportDirectory();
      final jarFile = File(
        '${support.path}/fxp_plugins/${manifest.pluginId}/jars/${row.jarFile}',
      );
      await jarFile.parent.create(recursive: true);
      await jarFile.writeAsBytes(payload, flush: true);
      final configId =
          'fxp_${manifest.pluginId.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_')}';
      await SourceRegistry.instance.addJarImportFromFile(
        row.name,
        jarFile.path,
        row.className,
        row.jarMd5,
        row.ext,
        configId: configId,
        contentType: _contentTypeOf(row.zone),
        extra: {
          'siteZone': 'plugin',
          'pluginId': manifest.pluginId,
          'marketStationId': row.id,
          'isAdult': row.adult,
          'adult': row.adult,
          if (row.zone == 'drama') 'shortDrama': true,
        },
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  ContentType _contentTypeOf(String zone) => switch (zone) {
    'novel' => ContentType.novel,
    'comic' => ContentType.comic,
    'audio' => ContentType.audio,
    'drama' => ContentType.video,
    'music' => ContentType.music,
    _ => ContentType.video,
  };

  /// DS 源包安装：抽 spider/js|dr2|dr3 的 js 源与
  /// spider/hipy 的 py 源逐个登记（同名重装先摘旧行），
  /// html Web 源本壳无消费端跳过并明示；dr2/ds/cat 规则
  /// 形态无引擎不登记坏站并明示个数与名字；_lib/worker
  /// 依赖随源落盘；js 登记带 pluginId 对账；配套主模块/
  /// 服务自动补装并拉起（legado-node-source→legado-node、
  /// duoju-ting-source→duoju-ting）。
  Future<MarketInstallOutcome> _installDsSourceBytes(
    List<int> bytes,
    MarketPluginEntry entry,
  ) async {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      return const MarketInstallOutcome(ok: false, message: '源包打不开，文件可能没下全');
    }
    final registry = SourceRegistry.instance;
    await registry.load();
    final ledger = await _readIdLedger(_dsSourceIdsKey);
    for (final id in ledger[entry.pluginId] ?? const <String>[]) {
      try {
        await registry.removeCustom(id);
      } catch (_) {}
    }
    // 先收 _lib/worker 依赖（按目录归组），登记源时随源落盘。
    final libByDir = <String, Map<String, String>>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final name = file.name.replaceAll('\\', '/');
      final base = name.split('/').last;
      if (!base.startsWith('_lib.') && !base.contains('.worker.')) continue;
      final dir = name.contains('/')
          ? name.substring(0, name.lastIndexOf('/'))
          : '';
      libByDir.putIfAbsent(dir, () => {})[base] = utf8.decode(
        file.content as List<int>,
        allowMalformed: true,
      );
    }
    final addedIds = <String>[];
    final skippedNames = <String>[];
    var skippedHtml = 0;
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final name = file.name.replaceAll('\\', '/');
      final lower = name.toLowerCase();
      final base = name.split('/').last;
      final isJs =
          lower.endsWith('.js') &&
          (lower.contains('spider/js/') ||
              lower.contains('spider/dr2/') ||
              lower.contains('spider/dr3/'));
      final isPy = lower.endsWith('.py') && lower.contains('spider/hipy/');
      if (lower.contains('spider/html/')) {
        skippedHtml++;
        continue;
      }
      if (!isJs && !isPy) continue;
      if (base.startsWith('_lib.') || base.contains('.worker.')) continue;
      final source = utf8.decode(
        file.content as List<int>,
        allowMalformed: true,
      );
      final title = base.replaceAll(RegExp(r'\.(js|py)$'), '');
      if (isJs) {
        // 形态判读：cat/unknown/网页包无引擎不登记坏站，
        // 明示跳过（dr2/ds 规则引擎已适配，与 dr3/经典/
        // XPTV/路由型照登记）。
        final form = analyzeJsSpider(source).form;
        if (form == JsSpiderForm.catRule ||
            form == JsSpiderForm.unknown ||
            form == JsSpiderForm.websiteBundle) {
          skippedNames.add(
            '$title（${form == JsSpiderForm.catRule ? 'cat形态无消费端' : '形态认不出'}）',
          );
          continue;
        }
      }
      final dir = name.contains('/')
          ? name.substring(0, name.lastIndexOf('/'))
          : '';
      try {
        final row = isPy
            ? await registry.addPyImport(
                title,
                source,
                extra: {'pluginId': entry.pluginId},
              )
            : await registry.addJsImport(
                title,
                source,
                extra: {'pluginId': entry.pluginId},
                libFiles: libByDir[dir] ?? const {},
              );
        addedIds.add(row.id);
      } catch (_) {
        skippedNames.add(title);
      }
    }
    // 配套主模块/服务自动补装+拉起（不让用户先去市场手动装）。
    final companionNote = await _ensureCompanionForSource(entry);
    if (addedIds.isEmpty) {
      return MarketInstallOutcome(
        ok: companionNote.isNotEmpty,
        message: [
          if (skippedHtml > 0) '这个源包只有 html Web 源，本版没有对应运行入口',
          if (skippedNames.isNotEmpty)
            '跳过 ${skippedNames.length} 个无引擎源：${skippedNames.join('、')}',
          if (companionNote.isNotEmpty) companionNote,
          if (skippedHtml == 0 && skippedNames.isEmpty && companionNote.isEmpty)
            '源包里没有能登记的 js/py 源',
        ].join('；'),
      );
    }
    ledger[entry.pluginId] = addedIds;
    await _writeIdLedger(_dsSourceIdsKey, ledger);
    final installed = await _installedVersionsRaw();
    installed[entry.pluginId] = entry.version;
    await _writeInstalled(installed);
    return MarketInstallOutcome(
      ok: true,
      message:
          '已安装源包「${entry.name}」：登记 ${addedIds.length} 个可用源'
          '${skippedNames.isNotEmpty ? '，跳过 ${skippedNames.length} 个无引擎源（${skippedNames.join('、')}）' : ''}'
          '${skippedHtml > 0 ? '，跳过 $skippedHtml 个 html Web 源' : ''}'
          '${companionNote.isEmpty ? '' : '；$companionNote'}',
      addedSites: addedIds.length,
    );
  }

  /// 配套关系：源包依赖的主服务/主模块自动补装并拉起。
  Future<String> _ensureCompanionForSource(MarketPluginEntry entry) async {
    final tail = entry.pluginId.split('.').last;
    final companionId = switch (tail) {
      'legado-node-source' => 'legado-node',
      'duoju-ting-source' => 'duoju-ting',
      _ => '',
    };
    if (companionId.isEmpty) return '';
    try {
      if (_entries.isEmpty) await load();
      MarketPluginEntry? companion;
      for (final e in _entries) {
        if (e.pluginId == 'musetv.$companionId') {
          companion = e;
          break;
        }
      }
      if (companion == null) return '配套 $companionId 市场里没找到条目';
      final installed = await installedVersions();
      if (!installed.containsKey(companion.pluginId)) {
        final outcome = await _installInner(companion);
        if (!outcome.ok) {
          return '配套「${companion.name}」自动补装失败：${outcome.message}';
        }
      }
      // 拉起配套服务/后台，打开源时数据口已在听。
      final dsId = await dsModuleIdFor(companion) ?? companionId;
      final ok = companion.isDsServer
          ? await DsServerPluginStore.instance.ensureRunning(dsId)
          : await DsBinaryPluginStore.instance.ensureRunning(dsId);
      return ok
          ? '配套「${companion.name}」已自动装好并启动'
          : '配套「${companion.name}」已自动装好，启动失败稍后点打开重试';
    } catch (e) {
      return '配套 $companionId 自动补装失败：$e';
    }
  }

  /// DS 二进制/服务条目对应的实装 id（打开用）：先认装时
  /// 记账，没账按 pluginId 尾段兜底。
  Future<String?> dsModuleIdFor(MarketPluginEntry entry) async {
    final ledger = await _readIdLedger(_dsIdsKey);
    final recorded = ledger[entry.pluginId] ?? const <String>[];
    if (recorded.isNotEmpty) return recorded.first;
    return entry.dsId.isEmpty ? null : entry.dsId;
  }

  /// 从链接/文本装插件（市场右上角「+」）：
  /// - http(s) 链接先当插件源（订阅列表）加；不是源再按远程插件包下载安装
  /// - 其它文本按 `.idjplugin` 包直接装
  Future<MarketInstallOutcome> installFromText(String raw) {
    // 链接/文本导入此前绕过装后复验（idj 站点插件同属
    // 装站点插件主症面），与 install 同收口；同走串行队列，
    // 不与后台自动更新并发抢落盘。
    return _serialized(() async {
      final outcome = await _installFromTextInner(raw);
      await _verifyLiveBuiltinAfterMarketChange();
      return outcome;
    });
  }

  Future<MarketInstallOutcome> _installFromTextInner(String raw) async {
    final text = raw.trim();
    if (text.isEmpty) {
      return const MarketInstallOutcome(ok: false, message: '内容为空');
    }
    final registry = SourceRegistry.instance;
    await registry.load();
    final store = registry.idjStore;
    if (text.startsWith('http://') || text.startsWith('https://')) {
      try {
        final subscription = await store.addSubscription(text);
        return MarketInstallOutcome(
          ok: true,
          message: '已添加插件源「${subscription.displayName}」',
        );
      } catch (_) {
        // 不是订阅列表：按远程插件包再试一次。
      }
      try {
        final body = await store.downloadText(
          Uri.parse(text),
          maxBytes: 8 * 1024 * 1024,
        );
        final plugin = await store.installBundleText(body);
        return MarketInstallOutcome(
          ok: true,
          message: '已安装插件「${plugin.entry.name}」',
          addedSites: 1,
        );
      } catch (error) {
        return MarketInstallOutcome(
          ok: false,
          message: idjPluginUserErrorText(error, '这个链接装不上，检查后再试'),
        );
      }
    }
    try {
      final plugin = await store.installBundleText(text);
      return MarketInstallOutcome(
        ok: true,
        message: '已安装插件「${plugin.entry.name}」',
        addedSites: 1,
      );
    } catch (error) {
      return MarketInstallOutcome(
        ok: false,
        message: idjPluginUserErrorText(error, '这段内容不是插件包'),
      );
    }
  }

  /// 卸载：把装进来的站点从站点表里摘掉（站点按插件前缀登记）。
  /// 卸合集/直播包同样可能冲直播表，卸后同收口验齐内置。
  Future<MarketInstallOutcome> uninstall(MarketPluginEntry entry) {
    return _serialized(() async {
      final outcome = await _uninstallInner(entry);
      await _verifyLiveBuiltinAfterMarketChange();
      return outcome;
    });
  }

  /// 源检测判死自动删除市场插件（2026-12-19 用户令）：只有
  /// 登记行 pluginId 能对上已装账才走市场整包卸载（摘登记行、
  /// 删 fxp_plugins 包目录、摘已装记录，市场不再显示已装、
  /// 自动更新不带回）。对不上账（侧载/存量无账）回 null，
  /// 调用方走登记行卸载兜底；合集/核心/工具/模块包整包护栏
  /// 拒绝同样回 null，只摘死站行不连累整包。
  Future<MarketInstallOutcome?> uninstallByPluginIdForAutoPurge(
    String pluginIdOrTail, {
    String name = '',
  }) async {
    final installed = await _installedVersionsRaw();
    final key = marketInstalledKeyFor(installed.keys, pluginIdOrTail);
    if (key == null || marketAutoPurgeWholeRefused(key)) return null;
    final kind = fxpKindOfPluginId(key);
    return uninstall(
      MarketPluginEntry(
        pluginId: key,
        name: name.isEmpty ? key.split('.').last : name,
        version: installed[key] ?? '',
        url: '',
        // 形态由 pluginId 段投影：hope 走 Hope 仓库卸载，
        // 其余 fxp 形态走通用支（摘行+删包目录+摘已装账）；
        // 无形态段的是 idj 文本包，通用支同样摘账。
        format: kind == 'hope' ? 'hope' : (kind.isEmpty ? '' : 'fxp1'),
        sha256: '',
        size: 0,
        stations: 1,
        category: '',
        updatedAt: '',
      ),
    );
  }

  /// vpm 条目对应的实装模块 id（打开模块页用）：先认装时
  /// 记账，本地导入装的按 pluginId/尾段对实装目录兜底；
  /// 没装返回 null，界面给中文提示不假活。
  Future<String?> vpmModuleIdFor(MarketPluginEntry entry) async {
    final ledger = await _readIdLedger(_vpmIdsKey);
    // 别名账并集：账记在别名 key 下（装 MuseTV 版后从
    // 自家条目打开）也要找到实装模块，不误报还没安装。
    for (final alias in marketEntryAliasIds(entry.pluginId)) {
      final recorded = ledger[alias] ?? const <String>[];
      if (recorded.isNotEmpty) return recorded.first;
    }
    try {
      final modules = await VpmModuleStore.instance.installed();
      for (final info in modules.values) {
        if (info.id == entry.pluginId ||
            info.id.split('.').last == entry.vpmTail) {
          return info.id;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<MarketInstallOutcome> _uninstallInner(MarketPluginEntry entry) async {
    if (entry.fxpKind == 'module') {
      await ActressModuleGate.setInstalled(false);
    }
    final registry = SourceRegistry.instance;
    await registry.load();
    // Hope 包卸载：摘 Hope 仓库落盘 + 对账摘站行。
    if (entry.isHope) {
      await registry.hopeStore.uninstall(entry.hopeId);
      await registry.syncHopePluginSites();
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      return MarketInstallOutcome(ok: true, message: '已卸载「${entry.name}」');
    }
    // DS 二进制插件卸载：停后端 + 删落盘目录（实装 id 先
    // 认记账，MuseTV 条目尾段与包内 id 可能对不上）。
    if (entry.isDsBinary || entry.isDsServer) {
      final ledger = await _readIdLedger(_dsIdsKey);
      final ids = ledger[entry.pluginId] ?? [entry.dsId];
      for (final id in ids) {
        if (entry.isDsServer) {
          await _unwireDsServerConsumer(id);
          await DsServerPluginStore.instance.uninstall(id);
        } else {
          await DsBinaryPluginStore.instance.uninstall(id);
        }
      }
      ledger.remove(entry.pluginId);
      await _writeIdLedger(_dsIdsKey, ledger);
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      return MarketInstallOutcome(ok: true, message: '已卸载「${entry.name}」');
    }
    // DS 运行时卸载：删运行时落盘（已装服务再打开会明示缺
    // 运行时、回市场重装自动补装）。
    if (entry.isDsRuntime) {
      await DsServerPluginStore.instance.uninstallRuntime(
        entry.pluginId.split('.').last,
      );
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      return MarketInstallOutcome(ok: true, message: '已卸载「${entry.name}」');
    }
    // 系统引擎卸载：删引擎仓落盘、摘能力登记；apk 形态
    // （ffmpeg）系统包走系统卸载页，不留残留假报。
    if (entry.isDsEngine) {
      final engineId = entry.pluginId.split('.').last;
      final info = (await SystemEngineStore.instance.installed())[engineId];
      await SystemEngineStore.instance.uninstall(engineId);
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      if (info != null && info.installMode == 'apk' && info.pkg.isNotEmpty) {
        final opened = await AppUpdateBridge.instance.uninstallPackage(
          info.pkg,
        );
        return MarketInstallOutcome(
          ok: true,
          message: opened
              ? '已删引擎仓并打开系统卸载页，请确认卸载「${entry.name}」系统包'
              : '已删引擎仓；系统包 ${info.pkg} 请到系统设置里卸载',
        );
      }
      return MarketInstallOutcome(ok: true, message: '已卸载系统引擎「${entry.name}」');
    }
    // DS 源包卸载：按账摘登记的站点行。
    if (entry.isDsSource) {
      final ledger = await _readIdLedger(_dsSourceIdsKey);
      var removed = 0;
      for (final id in ledger[entry.pluginId] ?? const <String>[]) {
        try {
          await registry.removeCustom(id);
          removed++;
        } catch (_) {}
      }
      ledger.remove(entry.pluginId);
      await _writeIdLedger(_dsSourceIdsKey, ledger);
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      return MarketInstallOutcome(
        ok: true,
        message: '已卸载「${entry.name}」（摘除 $removed 个源）',
      );
    }
    // apk 应用卸载走系统卸载页（pkg 查包口径），摘市场账；
    // 卸载页打不开明示去系统设置，不假报已删。
    if (entry.isApk) {
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      final opened =
          entry.pkg.isNotEmpty &&
          await AppUpdateBridge.instance.uninstallPackage(entry.pkg);
      return MarketInstallOutcome(
        ok: true,
        message: opened
            ? '已打开系统卸载页，请确认卸载「${entry.name}」'
            : '已从市场已装列表移除「${entry.name}」，应用本体请到系统设置里卸载',
      );
    }
    // vpm 音乐模块卸载：先关模块再删落盘目录，摘账。
    // 模块 id 先认装时记账，本地导入装的按 pluginId/尾段
    // 对实装目录兜底。
    if (entry.isVpm) {
      final ledger = await _readIdLedger(_vpmIdsKey);
      var moduleIds = <String>{
        for (final alias in marketEntryAliasIds(entry.pluginId))
          ...(ledger[alias] ?? const <String>[]),
      }.toList();
      if (moduleIds.isEmpty) {
        try {
          final modules = await VpmModuleStore.instance.installed();
          moduleIds = [
            for (final info in modules.values)
              if (info.id == entry.pluginId ||
                  info.id.split('.').last == entry.vpmTail)
                info.id,
          ];
        } catch (_) {}
      }
      // 唱KTV 是合并内置自动装的（用户 2026-12-24 00:34
      // 报「ktv也卸载不了」）：没走市场装就没有记账，半装
      // 目录（module-info/dex 缺失）又被 installed() 排除，
      // 上面两路都对不上时 moduleIds 为空，旧口径什么都
      // 没删就回「已卸载」，下次启动自动装又回来。KTV 条目
      // 恒带上内置模块 id 真卸（记卸载墓碑防自动装回）。
      if (entry.vpmTail == kKtvModuleId.split('.').last &&
          !moduleIds.contains(kKtvModuleId)) {
        moduleIds = [...moduleIds, kKtvModuleId];
      }
      // MusicK 同理恒带本体 id：半装时 installed() 排除、
      // 别名账又清掉会假卸载丢账（2026-12-24 审计）。
      if (entry.vpmTail == 'musick' &&
          !moduleIds.contains('org.jmwpower.musick')) {
        moduleIds = [...moduleIds, 'org.jmwpower.musick'];
      }
      // 演员库插件同理恒带本体 id，半装/账丢也真卸摘页签；
      // 数据默认保留由 VpmModuleStore.uninstall 对演员库
      // 本体定版（keepData 缺省 true），市场卸载不删库。
      if (entry.isActressPluginEntry && !moduleIds.contains(kActressModuleId)) {
        moduleIds = [...moduleIds, kActressModuleId];
      }
      for (final moduleId in moduleIds) {
        await VpmModuleStore.instance.uninstall(moduleId);
      }
      // 卸完验真删：目录还在就如实报失败，不假报已卸载
      // （假报后市场对账又把模块认回已装，看着卸不掉）。
      try {
        final remaining = await VpmModuleStore.instance.installed();
        if (moduleIds.any(remaining.containsKey)) {
          return MarketInstallOutcome(
            ok: false,
            message: '「${entry.name}」卸载没成功，模块文件还在，再试一次',
          );
        }
      } catch (_) {}
      // 唱KTV 卸掉连 pan jar 的 FeimaoKtv 站行一起摘，
      // 不留同名站残留（手动再装时同路恢复登记）。
      if (moduleIds.contains(kKtvModuleId)) {
        try {
          await registry.syncBuiltinPanKtvJarSite();
        } catch (_) {}
      }
      // 别名双账一并清：从任一别名条目卸载，另一别名账
      // 不残留假已装。
      for (final alias in marketEntryAliasIds(entry.pluginId)) {
        ledger.remove(alias);
      }
      await _writeIdLedger(_vpmIdsKey, ledger);
      final installed = await _installedVersionsRaw();
      for (final alias in marketEntryAliasIds(entry.pluginId)) {
        installed.remove(alias);
      }
      for (final moduleId in moduleIds) {
        installed.remove(moduleId);
        for (final alias in marketEntryAliasIds(moduleId)) {
          installed.remove(alias);
        }
      }
      await _writeInstalled(installed);
      return MarketInstallOutcome(ok: true, message: '已卸载「${entry.name}」');
    }
    // 合集/核心包卸载真消失：按账删市场装的模块（随包内置
    // 模块不删文件，只关核心模式回空壳）、摘站点库文件、
    // 关影视解锁，站表当场对账。已装其它市场包不动。
    if (entry.isSiteModule) {
      var removedModules = 0;
      final ledger = await _readIdLedger(_siteModuleIdsKey);
      for (final id in ledger[entry.pluginId] ?? const <String>[]) {
        if (BuiltinSiteModules.isInstalledBundled(id)) continue;
        try {
          await BuiltinSiteModules.uninstallExternal(id);
          removedModules++;
        } catch (_) {}
      }
      ledger.remove(entry.pluginId);
      await _writeIdLedger(_siteModuleIdsKey, ledger);
      // 站点库文件是单槽共用：还有别的站点合集/核心包在装
      // 时不删，删了另一包的站点与直播源一起消失。
      final installedNow = await _installedVersionsRaw();
      final otherSiteModuleInstalled = installedNow.keys.any(
        (id) =>
            id != entry.pluginId &&
            (fxpKindOfPluginId(id) == 'sitemod' ||
                id.split('.').last == 'core'),
      );
      if (!otherSiteModuleInstalled) {
        try {
          final support = await getApplicationSupportDirectory();
          for (final name in [
            'plugin_site_library.sql.gz',
            'plugin_site_library.sql',
          ]) {
            final file = File('${support.path}/site_library/$name');
            if (await file.exists()) await file.delete();
          }
        } catch (_) {}
      }
      if (entry.isCorePackage) {
        await BuiltinCoreMode.setInstalled(false);
      }
      try {
        // 先真装回随包库再对账:只删文件就对账,站表还是插件库
        // 的、origin却翻回bundled,插件站变内置幽灵留到重启。
        await SiteLibraryService.instance.ensureBundledSiteLibraryLoaded();
        await registry.setFilmSitesUnlocked(false);
        await registry.refreshAfterCoreModeChange();
      } catch (_) {}
      final installed = await _installedVersionsRaw();
      installed.remove(entry.pluginId);
      await _writeInstalled(installed);
      return MarketInstallOutcome(
        ok: true,
        message: entry.isCorePackage
            ? '已卸载内置核心，回到空壳（只番茄红果）'
            : '已卸载站点合集（$removedModules 个站点）',
      );
    }
    // 直播包卸载：按账摘订阅；旧版装的没记账，按订阅 id
    // 尾段含 pluginId 尾段兜底匹配（market_m3u_avxiongdi
    // 对 com.fanren.plugin.live.avxiongdi）。
    final liveLedger = await _readIdLedger(_liveIdsKey);
    final liveIds = liveLedger[entry.pluginId] ?? const <String>[];
    final liveStore = LiveSubscriptionStore.instance;
    await liveStore.load();
    final canonTail = entry.pluginId.split('.').last.toLowerCase();
    for (final sub in liveStore.items.toList()) {
      final byLedger = liveIds.contains(sub.id);
      final byTail =
          entry.fxpKind == 'live' &&
          sub.id.startsWith('market_') &&
          canonTail.isNotEmpty &&
          sub.id.toLowerCase().contains(canonTail);
      if (byLedger || byTail) {
        try {
          await liveStore.remove(sub.id);
        } catch (_) {}
      }
    }
    if (liveIds.isNotEmpty) {
      liveLedger.remove(entry.pluginId);
      await _writeIdLedger(_liveIdsKey, liveLedger);
    }
    // idj 文本包卸载：本体在 idj 仓库，只摘登记行会被对账
    // 复活，必须连本体一起卸（源检测自动删除同路）。
    if (entry.isIdj) {
      try {
        await registry.idjStore.uninstall(entry.pluginId);
        await registry.syncIdjPluginSites();
      } catch (_) {}
    }
    // 海阔包卸载：按账摘规则。
    final hikerLedger = await _readIdLedger(_hikerIdsKey);
    final hikerIds = hikerLedger[entry.pluginId] ?? const <String>[];
    if (hikerIds.isNotEmpty) {
      try {
        await HaikuoStore().removeMany(hikerIds);
      } catch (_) {}
      hikerLedger.remove(entry.pluginId);
      await _writeIdLedger(_hikerIdsKey, hikerLedger);
    }
    // 归属匹配认两种形态：jar 站地址是落盘路径、含 pluginId
    // 原形；py 站地址是落盘文件名，pluginId 里的点已被清洗成
    // 下划线（SourceRegistry._sanitizeFileBase 口径）——只认原形
    // 会让 py 站卸不掉（已装账摘了、站行残留）。
    final idForms = <String>{
      entry.pluginId,
      entry.pluginId.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_'),
    };
    final removed = <String>[];
    for (final source in registry.custom.toList()) {
      final address = source.address;
      // 只摘本插件区行，内置同站行永不连累（隔开）。
      if (source.extra['pluginId'] != entry.pluginId &&
          !idForms.any(address.contains)) {
        continue;
      }
      if (siteZoneOfEntry(source) == 'builtin') continue;
      try {
        await registry.removeCustom(source.id);
        removed.add(source.name);
      } catch (_) {
        // 单个删失败不影响其它站点。
      }
    }
    // jar 包的落盘载荷在包目录里（fxp_plugins/pluginId），
    // 登记摘掉后连文件一并摘净，与登记对称（py 路 removeCustom
    // 删源文件同口径）。
    try {
      final support = await getApplicationSupportDirectory();
      final packageDir = Directory(
        '${support.path}/fxp_plugins/${entry.pluginId}',
      );
      if (await packageDir.exists()) {
        await packageDir.delete(recursive: true);
      }
    } catch (_) {
      // 落盘目录删失败不挡卸载结论：登记与已装账已经摘除。
    }
    final installed = await _installedVersionsRaw();
    installed.remove(entry.pluginId);
    await _writeInstalled(installed);
    if (removed.isEmpty) {
      return const MarketInstallOutcome(ok: true, message: '已从已装列表移除');
    }
    return MarketInstallOutcome(ok: true, message: '已卸载 ${removed.length} 个站点');
  }
}
