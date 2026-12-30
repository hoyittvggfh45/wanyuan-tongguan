import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../utils/json_utils.dart';

/// .exe 站点插件包（FXPK/fxp1）格式层（鸿蒙规格单第三节）：自凡人
/// apk_plugin_stations.dart 的格式层移植，接缝按 DS 换——JSON 统一走
/// JsonUtils（本仓纪律）、登记表/存储不在本层（见 fxp_loader.dart）。
///
/// 格式定版（与凡人现行包逐字节同构，仓库 fanren-apk-plugins 的包可
/// 直接装）：`[魔数 4B "FXPK"][格式版本 uint16 LE][头长 uint32 LE]
/// [头 JSON UTF-8][载荷区][文件尾 32B]`，文件尾 = 尾前全部字节的
/// SHA-256。头 JSON：{formatVersion, pluginId, name, version, stations,
/// payloads:[{type, name, offset, length, sha256}]}，offset 自文件首
/// 字节起算。扩展名 .exe 只是分发名，不是 Windows PE：魔数不过即拒。
///
/// DS 口径（规格单第三节＋第五节）：点播行收 py 载荷与 jar 载荷
/// （jarImport 站行＋type='jar' 载荷已放行，jar 蜘蛛运行时在
/// jar_plugin 域、装载器只做登记分发）；js(idj) 载荷仍拒装并给中文
/// 原因，不许装完假活；直播行走扩规格（kind=liveM3u/livePlatform、
/// zone/contentType 固定 live），只认 lives 地址形态（远程地址或
/// 包内 m3u 载荷二选一），py/jar 蜘蛛直播不做（DS 直播消费端只有拉
/// URL 解析一条路）；py/直播站行 10 键（id/name/zone/contentType/
/// adult/sort/kind/file/homeUrl/ext）强制齐全，jar 站行无 file 键、
/// 改走 jar 行必填键（…/homeUrl/ext/jarFile/className），缺任一键
/// 拒装整包（凡人打包模板钉死键集，缺字段是打包方漏写，静默补默认
/// 会把小说/听书站误归影视）。

/// .exe 包魔数（文件头 4 字节，与凡人 fxpMagic 同值）。
const List<int> fxpMagic = [0x46, 0x58, 0x50, 0x4B]; // 'FXPK'

/// .exe 格式版本（头 uint16 LE；v1 钉死）。
const int fxpFormatVersion = 1;

/// py 载荷在 files 映射里的目录（与凡人 pyDirOfFxp 同值）。
const String fxpPyDir = 'assets/stations/py';

/// jar 载荷在 files 映射里的目录（jarImport 站行的 jarFile 与
/// type='jar' 载荷按此目录拼相对路径交叉核对）。
const String fxpJarDir = 'assets/stations/jars';

/// 图标载荷在 files 映射里的目录（可选段，落盘不消费）。
const String fxpIconDir = 'assets/stations/icons';

/// 直播载荷（包内 m3u 内容）在 files 映射里的目录（规格单第五节）。
const String fxpLiveDir = 'assets/stations/live';

/// 海阔规则载荷（规则 JSON）在 files 映射里的目录（鸿蒙海阔批，
/// 规格单第六之二节）：海阔包与站点包同一套 .exe/FXPK 格式，类别
/// 字段 = hiker、载荷类型 = 'hiker'、载荷内容 = 规则 JSON 原文；
/// 至多一段，不建普通站行——解包后登记进海阔引擎账，由引擎账
/// 对账建站（见 fxp_loader 的 hikers 账段与 HikerStore）。
const String fxpHikerDir = 'assets/stations/hiker';

/// 模块载荷在 files 映射里的目录（鸿蒙演员库模块批，规格单第八节）：
/// 与海阔同为「非站行载荷」扩展，但模块是**多文件**形态——清单
/// module.json + py/*.py 源 + data/*.json 数据同目录分发；头部须带
/// module 声明（{"module": {"id": "actress", ...}}），id 决定壳里
/// 哪套预埋页面被激活。未知 id 拒装整包（壳里没有对应页面，装了
/// 也是死模块，不如当场说清）。
const String fxpModuleDir = 'assets/stations/module';

/// 壳内预埋页面认领的模块 id 集：actress = 演员库（演员库模块批）；
/// hiker = 海阔小程序（海阔模块批，用户 2026-12-02 裁定按模块口径
/// 与演员库同格扩例）。两模块的清单格式与管理器各走各的解析器
/// （见装载器模块段按 moduleId 分流），本集合只管「认不认」。
const Set<String> fxpKnownModuleIds = {'actress', 'hiker'};

/// 直播站行 kind 词表（规格单第五节）：liveM3u = m3u 地址或包内 m3u
/// 载荷；livePlatform = 平台地址。两者都只认 lives 地址形态，校验见
/// parseFxpManifest 的直播行分支。
const Set<String> fxpLiveKinds = {'liveM3u', 'livePlatform'};

/// 点播可装的分区词表（zone）：点播 video / 短剧 drama / 小说 novel /
/// 听书 audio / 漫画 comic。live 不在此列（直播行 zone 固定 live、
/// 走 fxpLiveKinds 校验，不经此词表）。
const Set<String> fxpInstallableZones = {
  'video',
  'drama',
  'novel',
  'audio',
  'comic',
  'music',
};

/// 分区别名归一（2026-12-30 用户截图：蓝果短剧 zone=short
/// 被拒装）：市场索引各包分区写法不一，short/shortDrama
/// 等别名映射到规范分区，未知值归点播 video 不报错拒装；
/// live 原样保留（蜘蛛直播拒装口径在解析处另判）。
String normalizeFxpZone(String raw) {
  final zone = raw.trim().toLowerCase();
  return switch (zone) {
    'video' || 'vod' || 'movie' || 'film' || 'tv' || '影视' ||
    '点播' || '电影' || '电视剧' => 'video',
    'drama' || 'short' || 'shortdrama' || 'short_drama' ||
    'duanju' || '短剧' => 'drama',
    'novel' || 'book' || 'xiaoshuo' || '小说' || '阅读' => 'novel',
    'audio' || 'audiobook' || 'listen' || 'tingshu' ||
    '听书' || '有声' => 'audio',
    'comic' || 'manga' || 'manhua' || '漫画' => 'comic',
    'music' || 'song' || '音乐' => 'music',
    'live' || '直播' => 'live',
    _ => 'video',
  };
}

/// 站行 10 键模板（打包方钉死，缺一拒装；py/直播行用）。
const List<String> fxpStationRequiredKeys = [
  'id',
  'name',
  'zone',
  'contentType',
  'adult',
  'sort',
  'kind',
  'file',
  'homeUrl',
  'ext',
];

/// jar 站行必填键模板：真包 jar 行没有 file 键，代之以
/// jarFile/className/jarMd5 三键（jarMd5 落账用、不在必填内——
/// 校验口径见 parseFxpManifest 的 jar 分支）。
const List<String> fxpJarStationRequiredKeys = [
  'id',
  'name',
  'zone',
  'contentType',
  'adult',
  'sort',
  'kind',
  'homeUrl',
  'ext',
  'jarFile',
  'className',
];

/// 插件包清单顶层。
class FxpManifest {
  const FxpManifest({
    required this.pluginId,
    required this.name,
    required this.version,
    required this.stations,
    this.filesSha256 = const {},
    this.hikerFile = '',
    this.moduleId = '',
    this.moduleFiles = const [],
  });

  /// 插件专用 id（一站一包口径：com.fanren.plugin.<形态>.<canon>）。
  final String pluginId;
  final String name;

  /// 插件包版本（semver 文本，升级判定以此为准）。
  final String version;
  final List<FxpStationRow> stations;

  /// 海阔规则载荷文件名（相对 [fxpHikerDir]，如 rule.json）：
  /// 包内有 type='hiker' 载荷时非空（由 payloads 登记推导，
  /// parseFxpPackage 交叉核对实存）。纯海阔包 stations 为空、
  /// 只凭本字段分发（类别字段口径见市场层 kMarketCategoryHiker）。
  final String hikerFile;

  /// 逐文件完整性：包内相对路径 → sha256 hex（小写）。由 payloads
  /// 登记回填（py 载荷），parseFxpPackage 已逐段验过哈希。
  final Map<String, String> filesSha256;

  /// 模块 id（头部 module 声明）：非空 = 本包是模块包，壳内对应
  /// 预埋页面由模块管理器按此 id 激活（认领集见 fxpKnownModuleIds：
  /// actress 演员库 / hiker 海阔小程序）。纯站点/海阔规则包为空。
  final String moduleId;

  /// 模块载荷文件名表（相对 [fxpModuleDir]，可带子路径如
  /// py/missav.py）：由 payloads 登记推导，必含 module.json 清单
  /// 一段（parseFxpManifest 校验）。非模块包为空。
  final List<String> moduleFiles;
}

/// 清单一行 = 一个站（10 键模板的内存形态）。
class FxpStationRow {
  const FxpStationRow({
    required this.id,
    required this.name,
    required this.zone,
    required this.contentType,
    required this.adult,
    required this.sort,
    required this.kind,
    this.file = '',
    this.homeUrl = '',
    this.ext = '',
    this.icon,
    this.jarFile = '',
    this.className = '',
    this.jarMd5 = '',
  });

  /// 登记行 id（打包方钉死）：py 站如 `apk_chaoliu`。
  final String id;
  final String name;

  /// 分区：video/drama/novel/audio/comic；直播行固定 live（kind 为
  /// liveM3u/livePlatform、contentType 同步固定 live）。
  final String zone;
  final String contentType;
  final bool adult;
  final int sort;

  /// 点播行认 pyImport/jarImport；直播行认 liveM3u/livePlatform
  /// （见 parseFxpManifest）。
  final String kind;

  /// py 点播行 = py 文件名（相对 assets/stations/py/）；直播 liveM3u
  /// 行可为包内 m3u 载荷名（相对 assets/stations/live/），走远程
  /// 地址形态时为空；jar 行无 file（恒空）。
  final String file;
  final String homeUrl;
  final String ext;
  final String? icon;

  /// jar 行 = jar 文件名（相对 [fxpJarDir]）；非 jar 行为空。
  final String jarFile;

  /// jar 行 = 蜘蛛类简单名（全名 com.github.catvod.spider.<className>
  /// 的解析在 jar_plugin 域）；非 jar 行为空。
  final String className;

  /// jar 行 = jar 文件 md5（落账供 jar 运行时校验）；非 jar 行为空。
  final String jarMd5;

  /// 站点规范名（建 DS 站行 key 用）：剥登记命名空间前缀。
  String get canon {
    if (id.startsWith('jar:')) return id.split(':').last.toLowerCase();
    if (id.startsWith('apk_')) return id.substring('apk_'.length);
    return id;
  }
}

/// 解析插件清单（纯函数）：入参为已解码的头/清单 Map。
/// pluginId/version 缺失整份判无效；站行逐行强制校验键集与现行
/// 口径（kind/zone），任一行不过拒整包——抛 FormatException（中文
/// 原因），不静默跳行（跳行会装出残缺包且用户无从知晓）。
FxpManifest parseFxpManifest(Map<String, dynamic> decoded) {
  final pluginId = '${decoded['pluginId'] ?? ''}'.trim();
  final version = '${decoded['version'] ?? ''}'.trim();
  if (pluginId.isEmpty || version.isEmpty) {
    throw const FormatException('插件清单缺少 pluginId 或 version');
  }
  final shaRaw = decoded['filesSha256'];
  final filesSha256 = <String, String>{
    if (shaRaw is Map)
      for (final e in shaRaw.entries)
        '${e.key}': '${e.value}'.trim().toLowerCase(),
  };
  final stations = <FxpStationRow>[];
  final rawStations = decoded['stations'];
  if (rawStations is List) {
    for (final raw in rawStations) {
      if (raw is! Map) {
        throw const FormatException('插件清单站行不是 JSON 对象');
      }
      final row = Map<String, dynamic>.from(raw);
      final id = '${row['id'] ?? ''}'.trim();
      final label = id.isEmpty ? '（缺 id 的站行）' : '站「$id」';
      // kind 先判：jar 站行本就没有 file 键（带的是 jarFile/className/
      // jarMd5），键集与 py/直播行不同，先判 kind 再选键集校验，
      // 否则会把 jar 行误报成「打包方缺 file 字段」。
      if (!row.containsKey('kind')) {
        throw FormatException('站点包站行缺字段：$label 缺少 kind');
      }
      final kind = '${row['kind'] ?? ''}'.trim();
      final isJar = kind == 'jarImport';
      final isLiveKind = fxpLiveKinds.contains(kind);
      if (kind != 'pyImport' && !isJar && !isLiveKind) {
        throw FormatException('站「$id」的 kind 不支持：$kind');
      }
      for (final key
          in isJar ? fxpJarStationRequiredKeys : fxpStationRequiredKeys) {
        if (!row.containsKey(key)) {
          throw FormatException('站点包站行缺字段：$label 缺少 $key');
        }
      }
      if (id.isEmpty) {
        throw const FormatException('站点包站行缺字段：站行 id 为空');
      }
      final zone = normalizeFxpZone('${row['zone'] ?? ''}');
      final file = '${row['file'] ?? ''}'.trim();
      final jarFile = '${row['jarFile'] ?? ''}'.trim();
      final className = '${row['className'] ?? ''}'.trim();
      if (isJar) {
        // jar 行校验：zone=live 的 jar 行 = 蜘蛛直播，鸿蒙直播只认
        // 地址形态（规格单第五节），拒；其余 zone 必须可装分区。
        if (zone == 'live') {
          throw FormatException(
              '站「$id」是 jar 蜘蛛直播行，鸿蒙直播只认地址形态，已拒装整包');
        }
        if (!fxpInstallableZones.contains(zone)) {
          throw FormatException('站「$id」的分区不支持：$zone');
        }
        if (jarFile.isEmpty) {
          throw FormatException('站点包站行缺字段：站「$id」缺少 jarFile');
        }
        if (className.isEmpty) {
          throw FormatException('站点包站行缺字段：站「$id」缺少 className');
        }
      } else if (isLiveKind) {
        _validateLiveRow(
          id,
          kind,
          zone,
          '${row['contentType'] ?? ''}'.trim(),
          '${row['homeUrl'] ?? ''}'.trim(),
          file,
        );
      } else {
        // 点播行挂 zone=live = py 蜘蛛直播：DS 直播消费端只有拉 URL
        // 解析一条路、没有蜘蛛直播通道，不做（规格单第五节）。
        if (zone == 'live') {
          throw FormatException(
              '站「$id」是 py 蜘蛛直播行，鸿蒙直播只认地址形态'
              '（kind=liveM3u/livePlatform），已拒装整包');
        }
        if (!fxpInstallableZones.contains(zone)) {
          throw FormatException('站「$id」的分区不支持：$zone');
        }
        if (file.isEmpty) {
          throw FormatException('站点包站行缺字段：站「$id」缺少 file');
        }
      }
      final adultRaw = row['adult'];
      stations.add(
        FxpStationRow(
          id: id,
          name: '${row['name'] ?? id}',
          zone: zone,
          contentType: '${row['contentType'] ?? ''}'.trim(),
          adult: adultRaw == true || adultRaw == 1 || adultRaw == '1',
          sort: (row['sort'] as num?)?.toInt() ?? 0,
          kind: kind,
          file: file,
          homeUrl: '${row['homeUrl'] ?? ''}',
          ext: '${row['ext'] ?? ''}',
          jarFile: jarFile,
          className: className,
          jarMd5: '${row['jarMd5'] ?? ''}'.trim(),
          icon: (row['icon'] as String?)?.isNotEmpty == true
              ? row['icon'] as String
              : null,
        ),
      );
    }
  }
  // 海阔载荷文件名从 payloads 登记推导（peek 只读头同样可得，
  // 市场类别判定与 intake 确认框共用此口径）。
  var hikerFile = '';
  final rawPayloadsForHiker = decoded['payloads'];
  if (rawPayloadsForHiker is List) {
    for (final raw in rawPayloadsForHiker) {
      if (raw is Map && '${raw['type'] ?? ''}'.trim() == 'hiker') {
        hikerFile = '${raw['name'] ?? ''}'.trim();
        break;
      }
    }
  }
  // 模块声明 + 模块载荷文件名表（同从头部推导，peek 可得）：
  // 头部 module.id 声明与 type='module' 载荷必须成对出现——只声明
  // 没载荷 = 空模块，只带载荷没声明 = 壳不知道激活哪套页面，两头
  // 都拒（打包方漏写，不静默装出死模块）。
  var moduleId = '';
  final rawModule = decoded['module'];
  if (rawModule is Map) {
    moduleId = '${rawModule['id'] ?? ''}'.trim();
  }
  final moduleFiles = <String>[];
  if (rawPayloadsForHiker is List) {
    for (final raw in rawPayloadsForHiker) {
      if (raw is Map && '${raw['type'] ?? ''}'.trim() == 'module') {
        final name = '${raw['name'] ?? ''}'.trim();
        if (name.isNotEmpty) moduleFiles.add(name);
      }
    }
  }
  if (moduleId.isNotEmpty || moduleFiles.isNotEmpty) {
    if (moduleId.isEmpty) {
      throw const FormatException('模块包缺少 module.id 声明');
    }
    if (!fxpKnownModuleIds.contains(moduleId)) {
      throw FormatException(
          '暂不支持的模块：$moduleId（本版本只认 ${fxpKnownModuleIds.join('/')} 模块）');
    }
    if (moduleFiles.isEmpty) {
      throw const FormatException('模块包没有任何模块载荷');
    }
    if (!moduleFiles.contains('module.json')) {
      throw const FormatException('模块包缺少 module.json 清单');
    }
    for (final name in moduleFiles) {
      if (name.startsWith('/') || name.split('/').contains('..')) {
        throw FormatException('模块载荷路径不合法：$name');
      }
    }
  }
  return FxpManifest(
    pluginId: pluginId,
    name: '${decoded['name'] ?? pluginId}',
    version: version,
    stations: stations,
    filesSha256: filesSha256,
    hikerFile: hikerFile,
    moduleId: moduleId,
    moduleFiles: moduleFiles,
  );
}

/// lives 地址形态判定（纯函数）：http/https 且有 host——m3u 地址与
/// 平台地址同判。rtmp/裸串/相对路径一律不算（DS 直播消费端
/// LiveService.fetch 只走 T4Request 拉 URL 解析频道表）。
bool fxpIsLiveAddress(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  return (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// 直播行校验（parseFxpManifest 直播分支调用）：zone/contentType
/// 固定 live；地址只认 lives 形态——livePlatform 只认平台地址
/// （homeUrl，不带载荷文件）；liveM3u 二选一：homeUrl 是 m3u 地址，
/// 或 file 指包内 m3u 载荷（载荷实存由 parseFxpPackage 的行→载荷
/// 交叉核对把关）。双设/双空都拒，防打包方二义。形态不对抛中文原因。
void _validateLiveRow(
  String id,
  String kind,
  String zone,
  String contentType,
  String homeUrl,
  String file,
) {
  if (zone != 'live') {
    throw FormatException('站「$id」是直播行（$kind），zone 必须是 live');
  }
  if (contentType != 'live') {
    throw FormatException('站「$id」是直播行，contentType 必须是 live');
  }
  if (kind == 'livePlatform') {
    if (file.isNotEmpty) {
      throw FormatException('站「$id」是平台直播行，只认平台地址，不带载荷文件');
    }
    if (!fxpIsLiveAddress(homeUrl)) {
      throw FormatException(
          '站「$id」的平台地址不是直播地址形态（需 http/https 地址）');
    }
    return;
  }
  // liveM3u：地址与包内载荷二选一。
  final hasAddress = homeUrl.isNotEmpty;
  final hasPayload = file.isNotEmpty;
  if (hasAddress && hasPayload) {
    throw FormatException(
        '站「$id」的直播地址二义：homeUrl 地址与包内 m3u 载荷只能留一个');
  }
  if (!hasAddress && !hasPayload) {
    throw FormatException(
        '站「$id」缺少直播地址：需 homeUrl 直播地址或包内 m3u 载荷');
  }
  if (hasAddress && !fxpIsLiveAddress(homeUrl)) {
    throw FormatException(
        '站「$id」的地址不是直播地址形态（需 http/https 地址）');
  }
}

/// 直播行 ext → {ua, epg}（纯函数）：ext 是打包方 JSON 串
/// （{"ua":..,"epg":..}，照 V3-LIVE §3.1 的映射约定）；空/非 JSON/
/// 缺键一律空串（DS liveProfiles 条目 ua/epg 本就可空，源管理可后改）。
({String ua, String epg}) fxpLiveUaEpgOf(FxpStationRow row) {
  final ext = JsonUtils.parseMap(row.ext);
  if (ext == null) return (ua: '', epg: '');
  return (
    ua: ext['ua']?.toString() ?? '',
    epg: ext['epg']?.toString() ?? '',
  );
}

/// 只读头解析（纯函数）：只验魔数/版本/头长并解头 JSON，不验全文件
/// 与逐载荷哈希——供 intake 确认框展示包名与防重复对账用；**安装
/// 路径禁止用它做完整性依据**（安装走 [parseFxpPackage] 全校验）。
FxpManifest peekFxpManifest(List<int> bytes) {
  final header = _decodeFxpHeader(bytes);
  return parseFxpManifest(header);
}

/// 头解析共用段：魔数 → 版本 → 头长边界 → 头 JSON 解码。
Map<String, dynamic> _decodeFxpHeader(List<int> bytes) {
  if (bytes.length < 4 + 2 + 4 + 32) {
    throw const FormatException('插件包太小，不是完整的站点包');
  }
  for (var i = 0; i < 4; i++) {
    if (bytes[i] != fxpMagic[i]) {
      throw const FormatException('插件包魔数不对，不是凡人站点包');
    }
  }
  final version = bytes[4] | (bytes[5] << 8);
  if (version != fxpFormatVersion) {
    throw FormatException('插件包格式版本不支持：v$version');
  }
  final headerLength =
      bytes[6] | (bytes[7] << 8) | (bytes[8] << 16) | (bytes[9] << 24);
  final headerEnd = 10 + headerLength;
  if (headerLength <= 0 || headerEnd > bytes.length - 32) {
    throw const FormatException('插件包头长度不对，包已损坏');
  }
  final Map<String, dynamic>? header;
  try {
    header = JsonUtils.parseMap(utf8.decode(bytes.sublist(10, headerEnd)));
  } catch (_) {
    throw const FormatException('插件包头不是合法 JSON');
  }
  if (header == null) {
    throw const FormatException('插件包头不是合法 JSON');
  }
  final formatVersion = header['formatVersion'];
  if (formatVersion != null && formatVersion != fxpFormatVersion) {
    throw FormatException('插件包格式版本不支持：v$formatVersion');
  }
  return header;
}

/// 解析 .exe 包（纯函数，全校验）：校验顺序钉死——魔数 → 版本 →
/// 头长解析 → 全文件哈希 → 逐载荷哈希 → 行→载荷交叉核对，任一不过
/// 抛 FormatException（中文原因）。载荷类型收 py 与 jar（jar 蜘蛛
/// 运行时在 jar_plugin 域）与 m3u（直播内容，规格单第五节；icon
/// 可选段放行、落盘不消费）与 hiker（海阔规则 JSON，至多一段，
/// 规格单第六之二节）与 module（模块多文件载荷，规格单第八节，
/// 头部 module 声明与载荷成对校验）；idj 载荷拒装整包。
/// 纯远程地址的直播包可以零载荷。返回的 manifest/files 与
/// 凡人 zip 清单同形（filesSha256 由 payloads 登记回填）。
///
/// [wholeFileShaVerified] 只许市场安装路在索引 sha256 已对整文件
/// 验过时传 true：2026-12-21 潮流AV/91三级 1.0.1 打包漏写文件尾
/// 32B 校验（载荷直达文件尾），整文件哈希与索引一致、逐载荷哈希
/// 仍全验，这种漏尾包放行；本地导入没索引哈希背书照旧拒。尾在
/// 但对不上（真损坏/篡改）任何路都拒。
({FxpManifest manifest, Map<String, List<int>> files}) parseFxpPackage(
  List<int> bytes, {
  bool wholeFileShaVerified = false,
}) {
  final header = _decodeFxpHeader(bytes);
  final headerLength =
      bytes[6] | (bytes[7] << 8) | (bytes[8] << 16) | (bytes[9] << 24);
  final headerEnd = 10 + headerLength;
  final rawPayloads = header['payloads'];
  if (rawPayloads is! List) {
    throw const FormatException('插件包没有任何载荷');
  }
  var payloadEnd = headerEnd;
  for (final raw in rawPayloads) {
    if (raw is Map) {
      final end = ((raw['offset'] as num?)?.toInt() ?? 0) +
          ((raw['length'] as num?)?.toInt() ?? 0);
      if (end > payloadEnd) payloadEnd = end;
    }
  }
  final trailer = bytes.sublist(bytes.length - 32);
  final actualTrailer = sha256.convert(bytes.sublist(0, bytes.length - 32));
  final trailerOk = actualTrailer.toString() ==
      trailer.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  // 漏尾包：载荷恰好铺到文件尾、没有 32B 尾的位置。
  final missingTrailer = !trailerOk && payloadEnd == bytes.length;
  if (!trailerOk && !(wholeFileShaVerified && missingTrailer)) {
    throw const FormatException('插件包校验失败：文件已损坏或被篡改');
  }
  final contentEnd = missingTrailer ? bytes.length : bytes.length - 32;
  final files = <String, List<int>>{};
  final filesSha256 = <String, String>{};
  var iconPayloads = 0;
  var hikerPayloads = 0;
  for (final raw in rawPayloads) {
    if (raw is! Map) {
      throw const FormatException('插件包载荷登记不合法');
    }
    final type = '${raw['type'] ?? ''}'.trim();
    final name = '${raw['name'] ?? ''}'.trim();
    final offset = (raw['offset'] as num?)?.toInt() ?? -1;
    final length = (raw['length'] as num?)?.toInt() ?? -1;
    final sha = '${raw['sha256'] ?? ''}'.trim().toLowerCase();
    if (type == 'idj') {
      throw const FormatException(
          '插件包含 JS 载荷，鸿蒙一期暂不支持随包 JS 插件，已拒装整包');
    }
    final rel = switch (type) {
      'py' => '$fxpPyDir/$name',
      'jar' => '$fxpJarDir/$name',
      'm3u' => '$fxpLiveDir/$name',
      'icon' => '$fxpIconDir/$name',
      'hiker' => '$fxpHikerDir/$name',
      'module' => '$fxpModuleDir/$name',
      _ => null,
    };
    if (rel == null || name.isEmpty) {
      throw FormatException('插件包载荷类型不支持：$type');
    }
    if (type == 'icon') {
      iconPayloads++;
      if (iconPayloads > 1) {
        throw const FormatException('插件包图标载荷至多一段');
      }
    }
    if (type == 'hiker') {
      hikerPayloads++;
      if (hikerPayloads > 1) {
        throw const FormatException('插件包海阔规则载荷至多一段');
      }
    }
    if (offset < headerEnd || length < 0 || offset + length > contentEnd) {
      throw FormatException('插件包载荷范围不对：$name');
    }
    final payload = bytes.sublist(offset, offset + length);
    if (sha.isEmpty || sha256.convert(payload).toString() != sha) {
      throw FormatException('插件包载荷校验失败：$name');
    }
    files[rel] = payload;
    if (type == 'py') filesSha256[rel] = sha;
  }
  final manifest = parseFxpManifest({
    'pluginId': header['pluginId'],
    'name': header['name'],
    'version': header['version'],
    'filesSha256': filesSha256,
    'stations': header['stations'] ?? const [],
    'payloads': header['payloads'] ?? const [],
    'module': header['module'],
  });
  // 海阔载荷交叉核对：清单推导出的规则文件必须真在包内。
  if (manifest.hikerFile.isNotEmpty &&
      !files.containsKey('$fxpHikerDir/${manifest.hikerFile}')) {
    throw FormatException('插件包缺少文件：${manifest.hikerFile}');
  }
  // 模块载荷交叉核对：声明推导出的每个模块文件必须真在包内。
  for (final name in manifest.moduleFiles) {
    if (!files.containsKey('$fxpModuleDir/$name')) {
      throw FormatException('插件包缺少文件：$name');
    }
  }
  // 行→载荷交叉核对：点播行引用的 py、jar 行引用的 jar、直播行
  // 引用的包内 m3u 必须真在包内（引用落空 = 打包方漏登记）；纯
  // 远程地址直播行不引用文件、零载荷合法。安装层同口径再核一遍
  // （纵深防御）。
  for (final row in manifest.stations) {
    if (row.zone == 'live') {
      if (row.file.isNotEmpty &&
          !files.containsKey('$fxpLiveDir/${row.file}')) {
        throw FormatException('插件包缺少文件：${row.file}');
      }
    } else if (row.kind == 'jarImport') {
      if (!files.containsKey('$fxpJarDir/${row.jarFile}')) {
        throw FormatException('插件包缺少文件：${row.jarFile}');
      }
    } else if (!files.containsKey('$fxpPyDir/${row.file}')) {
      throw FormatException('插件包缺少文件：${row.file}');
    }
  }
  return (manifest: manifest, files: files);
}

/// 按 .exe 规格组包（打包侧与测试夹具共用）：载荷原样拼接不压缩
/// 不转码，offset/length/sha256 逐段实算，文件尾写全文件哈希。
List<int> buildFxpPackageBytes({
  required String pluginId,
  required String name,
  required String version,
  List<Map<String, dynamic>> stations = const [],
  required List<({String type, String name, List<int> bytes})> payloads,
  String? createdAt,
  Map<String, dynamic>? module,
}) {
  // 头长与载荷 offset 互相依赖：先用占位头算一版长度，头 JSON 的
  // 长度只由字段值决定（offset/length 都是数字、位数可变），迭代
  // 到头长稳定为止（最多 4 轮必收敛）。
  var headerLength = 0;
  late Map<String, dynamic> header;
  late List<int> headerBytes;
  for (var round = 0; round < 4; round++) {
    var offset = 10 + headerLength;
    final payloadMeta = <Map<String, dynamic>>[];
    for (final payload in payloads) {
      payloadMeta.add({
        'type': payload.type,
        'name': payload.name,
        'offset': offset,
        'length': payload.bytes.length,
        'sha256': sha256.convert(payload.bytes).toString(),
      });
      offset += payload.bytes.length;
    }
    header = {
      'formatVersion': fxpFormatVersion,
      'pluginId': pluginId,
      'name': name,
      'version': version,
      'createdAt': createdAt ?? DateTime.now().toIso8601String(),
      'stations': stations,
      'payloads': payloadMeta,
      if (module != null) 'module': module,
      'signature': null,
    };
    headerBytes = utf8.encode(JsonUtils.encode(header));
    if (headerBytes.length == headerLength) break;
    headerLength = headerBytes.length;
  }
  final out = <int>[
    ...fxpMagic,
    fxpFormatVersion & 0xFF,
    (fxpFormatVersion >> 8) & 0xFF,
    headerLength & 0xFF,
    (headerLength >> 8) & 0xFF,
    (headerLength >> 16) & 0xFF,
    (headerLength >> 24) & 0xFF,
    ...headerBytes,
    for (final payload in payloads) ...payload.bytes,
  ];
  out.addAll(sha256.convert(out).bytes);
  return out;
}

/// zone/contentType → DS 站点表 category（纯函数，装载器建行口径）：
/// zone 优先、contentType 兜底。**映射显式必填**——DS 导入链有空值
/// 默认补「影视」的分支，插件站行留空即混进视频名单（规格单第三节）。
/// live 不经此函数（直播行走 liveProfiles 分发、不建站行）。
String fxpCategoryFor(FxpStationRow row) {
  String? byToken(String token) => switch (token) {
        'video' => '影视',
        'drama' => '短剧',
        'novel' => '小说',
        'audio' => '听书',
        'comic' => '漫画',
        'music' => '音乐',
        _ => null,
      };
  return byToken(row.zone) ?? byToken(row.contentType) ?? '影视';
}

/// DS 站行 key 前缀（来源双保险之一，另一半是 pluginSiteKeys 键集）。
const String fxpSiteKeyPrefix = 'fxp_';

/// 站行 → DS 站行 key：`fxp_<canon>`（canon 已剥凡人登记前缀；
/// 行 id 本身带 fxp_ 前缀时不重复加）。
String fxpSiteKeyOf(FxpStationRow row) {
  final canon = row.canon;
  return canon.startsWith(fxpSiteKeyPrefix)
      ? canon
      : '$fxpSiteKeyPrefix$canon';
}

/// 站行字节转 Uint8List（通道字节直装入口用）。
Uint8List fxpBytesOf(List<int> bytes) =>
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
