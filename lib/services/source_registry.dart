import 'dart:async';
import 'hot_asset_override.dart';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cloud_drive/cloud_drive_client.dart';
import '../cloud_drive/cloud_drive_stations.dart';
import '../hiker/hiker_sites.dart';
import 'site_id_utils.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'engine_site_content.dart';
import 'js_shun_runtime.dart';
import 'jar_bridge.dart';
import 'local_db_site_content.dart';
import 'midnight_gate.dart';
import 'm3u_export_db.dart';
import 'site_health_tracking_client.dart';
import 'site_identity.dart';
import 'import_failure_record.dart';
import 'builtin_core_mode.dart';
import 'builtin_dr3_sanzhanheyi.dart';
import 'builtin_shun_audio.dart';
import 'builtin_native_book_sources.dart';
import 'native_book_source.dart';
import 'builtin_site_modules.dart';
import 'site_library.dart';
import 'sql_text_stream.dart' show importFailureZh;
import 'zakatv_builtin.dart';
import 'idj_plugin_store.dart';
import 'hope_plugin.dart';
import 'idj_runtime.dart';
import 'js_bridge.dart';
import 'js_spider_package.dart';
import 'py_bridge.dart';
import 'source_detect.dart';
import 'legado_content.dart';
import 'plugin_content_client.dart';
import 'plugin_manager.dart';
import 'rss_subscription.dart';
import 'tvbox_config.dart';
import 'xbpq_content.dart';

enum SourceKind {
  builtinDrama,
  customMaccms,
  remoteJson,
  pyImport,
  jsImport,
  jarImport,
  xbpqImport,
  legadoImport,
  // 本地 HTML 站源：只存文件、应用内浏览器打开看原文，不解析成站
  // （树里没有 HTML 解析器，见 addHtmlImport）。
  htmlImport,
  // idj1 插件站（.idjplugin）：包由 IdjPluginStore 管，登记行只是
  // 指针（extra['pluginId']），装/卸/启停后经 syncIdjPluginSites 对账。
  idjPlugin,
  // 网盘站（cloud:<网盘id>）：登录后的网盘当成一个站。条目只存
  // 内存（见 SourceRegistry.cloudDriveEntries），不落盘、不进
  // _custom 持久化，登录/退出后由 CloudDriveStations.refresh 重算。
  cloudDrive,
  // WASM 书源插件站（12.93 融合接入）：ZIP+WASM 插件由
  // PluginManager 管，登记行只是指针（extra['pluginId']），
  // 装/卸/启停后经 syncWasmPluginSites 对账，进小说区与原有
  // 书源并存，原有书源引擎/规则解析不动。
  wasmPlugin,
  // Hope 插件站（2026-12-15 用户令逆向 Hopeapp 后直接运行其
  // 插件）：zip 包（manifest.json + main.js）由 HopePluginStore
  // 管，登记行只是指针（extra['pluginId']），装/卸后经
  // syncHopePluginSites 对账；影视/短剧/直播进 video、小说进
  // novel、漫画/图片进 comic。
  hopePlugin,
}

extension SourceKindLabel on SourceKind {
  String get label => switch (this) {
    SourceKind.builtinDrama => '内置短剧',
    SourceKind.customMaccms => '自定义 MacCMS',
    SourceKind.remoteJson => '远程 JSON 配置',
    SourceKind.pyImport => 'Python 导入',
    SourceKind.jsImport => 'JS 导入',
    SourceKind.jarImport => 'Jar 导入',
    SourceKind.xbpqImport => 'XBPQ 规则',
    SourceKind.legadoImport => '阅读书源',
    SourceKind.htmlImport => '本地网页',
    SourceKind.idjPlugin => 'JS 插件',
    SourceKind.cloudDrive => '网盘',
    SourceKind.wasmPlugin => 'WASM 书源插件',
    SourceKind.hopePlugin => 'Hope 插件',
  };
}

enum ContentType { video, novel, comic, audio, mixed, music }

extension ContentTypeLabel on ContentType {
  String get label => switch (this) {
    ContentType.video => '影视',
    ContentType.novel => '小说',
    ContentType.comic => '漫画',
    ContentType.audio => '听书',
    ContentType.mixed => '综合',
    ContentType.music => '音乐',
  };

  String get key => switch (this) {
    ContentType.video => 'video',
    ContentType.novel => 'novel',
    ContentType.comic => 'comic',
    ContentType.audio => 'audio',
    ContentType.mixed => 'mixed',
    ContentType.music => 'music',
  };

  static ContentType fromKey(String? key) => switch (key) {
    'video' => ContentType.video,
    'novel' => ContentType.novel,
    'comic' => ContentType.comic,
    'audio' => ContentType.audio,
    'music' => ContentType.music,
    _ => ContentType.mixed,
  };
}

extension SourceEntryContentType on SourceEntry {
  ContentType get contentType =>
      ContentTypeLabel.fromKey(extra['contentType'] as String?);
}

/// 书源分流判据版本：判据扩充时递增，存量导入书源靠它在启动
/// 时按新判据复检一次（与 py 的 pyTypeDetectVersion 同口径）。
const int legadoTypeDetectVersion = 2;

/// 书源仓库/手动导入的 Legado 源自动匹配页签（用户 2026-12-20
/// 令「漫画是漫画 听书是听书 小说是小说 视频是视频同时要
/// 分流」）：bookSourceType 显式值优先（1 听书 / 2 漫画 /
/// 4 视频）；字段缺失或为 0 时仓库源常把类型留空，靠站名+
/// 分组+正文规则强信号补判——听书/有声→听书，漫画→漫画，
/// 站名带小说→小说，视频/影视/电影/电视剧/短剧→视频，
/// 规则里 .m3u8/.mp4→视频、.mp3/.m4a→听书；都判不出才落
/// [fallback]（导入所在区，2026-12-20 用户令「影视区导入
/// 小说py没有自动分流」合并口径：类型明确按实际类型分流，
/// 判不出才在哪个区导入就进哪个区），无 fallback 按阅读
/// 默认文本落小说。手动改类型打戳不被复检覆盖。
ContentType contentTypeForLegadoSource(
  LegadoSource source, {
  ContentType? fallback,
}) {
  switch (source.sourceType) {
    case 4:
      return ContentType.video;
    case 1:
      return ContentType.audio;
    case 2:
      return ContentType.comic;
  }
  final label = '${source.name} ${source.group}';
  if (label.contains('听书') || label.contains('有声')) {
    return ContentType.audio;
  }
  if (label.contains('漫画') || label.contains('漫畫')) {
    return ContentType.comic;
  }
  if (source.name.contains('小说')) return ContentType.novel;
  if (label.contains('视频') ||
      label.contains('影视') ||
      label.contains('电影') ||
      label.contains('电视剧') ||
      label.contains('短剧')) {
    return ContentType.video;
  }
  final rules = '${source.ruleContent['content'] ?? ''} ${source.jsLib}'
      .toLowerCase();
  if (rules.contains('.m3u8') || rules.contains('.mp4')) {
    return ContentType.video;
  }
  if (rules.contains('.mp3') || rules.contains('.m4a')) {
    return ContentType.audio;
  }
  return fallback ?? ContentType.novel;
}

/// py 内容自动分类的判据版本：判据扩充时递增，存量 mixed py
/// 靠它在启动时按新判据复检一次（旧口径 typeDetected=true 就
/// 永不复检，判据修了也救不回已导入的 py 书源）。
const int pyTypeDetectVersion = 3;

/// py 蜘蛛内容自动分类：只看源码里的类型信号，明确类型
/// 优先于导入所在区（resolveImportContentType 合并落位）：
/// 分类前缀单型 / novel:// → 小说；pics:// → 漫画；纯音频
/// 标记 → 听书；纯视频取流字面量 → 视频；混合源与无标记
/// → null（判不出，交导入区落位）。
/// 2026-12-20 py 书源核查扩充（用户问「阅读这边支持py书源吧」）：
/// 一是 novel/pics 显式标记不再被源码里顺带出现的音频扩展名
/// （朗读/TTS/注释里的 .mp3）顶掉——显式阅读标记比音频字面量
/// 可靠；二是没写 novel:// 的 py 书源（正文裸文本回 player、
/// 章节地址回 detail）靠分类/线路词认：听书/有声、漫画/图集、
/// 小说/书城/阅读线路，且无视频标记才认，影视蜘蛛带 .m3u8
/// 字面量不会被「小说改编」之类词误判进阅读区。
/// 混站（视频+小说同蜘蛛、视频地址走接口无字面量）可能误判为小说，
/// 此时用站源管理的改类型手动纠正一次即可（显式选型不再被覆盖）。
ContentType? detectPyContentType(String source) {
  final lower = source.toLowerCase();
  // 分类前缀是站方自报的类型（截图小说 py 分类全是「小说·
  // 校园言情」却落在影视区）：只出现一种前缀就是明确类型，
  // 不被源码里顺带的视频字面量顶掉；多前缀是混合源，判不出
  // 交导入区落位、分类条按前缀分流。
  final prefixTypes = <ContentType>{
    if (source.contains('小说·') || lower.contains('novel·')) ContentType.novel,
    if (source.contains('漫画·') || lower.contains('comic·')) ContentType.comic,
    if (source.contains('听书·') || lower.contains('audio·')) ContentType.audio,
    if (source.contains('视频·') ||
        source.contains('影视·') ||
        lower.contains('video·'))
      ContentType.video,
  };
  if (prefixTypes.length == 1) return prefixTypes.single;
  if (prefixTypes.length > 1) return null;
  final hasNovel = source.contains('novel://');
  final hasPics = source.contains('pics://');
  final hasVideo =
      lower.contains('.m3u8') ||
      lower.contains('.mp4') ||
      lower.contains('.flv') ||
      lower.contains('.mkv') ||
      lower.contains('.avi') ||
      lower.contains('.mov');
  final hasAudio =
      lower.contains('.mp3') ||
      lower.contains('.m4a') ||
      lower.contains('.aac') ||
      lower.contains('.flac') ||
      lower.contains('.ogg') ||
      lower.contains('.wav') ||
      lower.contains('audio_url') ||
      lower.contains('audiourl') ||
      lower.contains('audio/mpeg');
  // 明确阅读标记优先于视频/音频字面量（小说 py 源码常带
  // .m3u8 兜底字面量）；但同蜘蛛明说有视频线路（在线播放）
  // 又有阅读标记的是混合源，判不出。
  final hasVideoLine =
      source.contains('在线播放') ||
      source.contains('视频线路') ||
      source.contains('影视线路');
  if (hasNovel && hasPics) return null;
  if (hasNovel && !hasVideoLine) return ContentType.novel;
  if (hasPics && !hasVideoLine) return ContentType.comic;
  if (hasNovel || hasPics) return null;
  if (hasAudio && !hasVideo) {
    return ContentType.audio;
  }
  // 无显式取流标记的 py 书源：按站内分类/线路词认（顺序听书
  // 先于小说，「有声小说」是听书不是小说）。带视频字面量时
  // 小说词不认（影视站「小说改编」），落到下面视频判据外
  // 判不出，交导入区。
  if (!hasVideo) {
    if (source.contains('听书') ||
        source.contains('有声小说') ||
        source.contains('有声书')) {
      return ContentType.audio;
    }
    if (source.contains('漫画') || source.contains('图集')) {
      return ContentType.comic;
    }
    if (source.contains('小说') ||
        source.contains('书城') ||
        source.contains('书源') ||
        RegExp(
          r'''vod_play_from["']?\s*[:=][^\n]{0,40}(阅读|章节|正文)''',
        ).hasMatch(source)) {
      return ContentType.novel;
    }
  }
  // 明确视频：只有视频取流字面量、没有阅读词，是视频源，
  // 在小说区导入也要分流进影视区（判据 v3，旧口径回 null
  // 靠 mixed 落影视区，入口区强制后反而会被钉在小说区）。
  final hasReadingWord =
      source.contains('小说') ||
      source.contains('漫画') ||
      source.contains('听书') ||
      source.contains('书城') ||
      source.contains('书源');
  if (hasVideo && !hasReadingWord && !hasAudio) {
    return ContentType.video;
  }
  return null;
}

/// 导入落位合并口径（2026-12-20 用户两令合并）：内容类型
/// 明确（[detected] 非空）按实际类型自动分流，哪怕在别的
/// 区导入；类型判不出才按导入所在区落位（在哪个区导入就
/// 进哪个区）；无区入口判不出保持 mixed。
ContentType resolveImportContentType({
  required ContentType? detected,
  ContentType? importZone,
}) {
  if (detected != null) return detected;
  if (importZone != null && importZone != ContentType.mixed) {
    return importZone;
  }
  return ContentType.mixed;
}

/// 已提取分类的单一类型前缀（存量复检用）：分类全是
/// 「小说·」就是小说源，哪怕源码判据判不出。
ContentType? singleCategoryPrefixType(Iterable<String> labels) {
  final types = <ContentType>{};
  for (final label in labels) {
    if (label.startsWith('小说·') || label.startsWith('novel·')) {
      types.add(ContentType.novel);
    } else if (label.startsWith('漫画·') || label.startsWith('comic·')) {
      types.add(ContentType.comic);
    } else if (label.startsWith('听书·') || label.startsWith('audio·')) {
      types.add(ContentType.audio);
    } else if (label.startsWith('视频·') ||
        label.startsWith('影视·') ||
        label.startsWith('video·')) {
      types.add(ContentType.video);
    }
  }
  return types.length == 1 ? types.single : null;
}

/// 书源导入输入的判定：阅读（Legado）导入框同款——JSON 对象/数组
/// 直接导入，http(s) 链接走远程拉取，其他内容不认（不硬猜、不发请求）。
/// 2026-12-20 扩 py 书源（用户问「阅读这边支持py书源吧」）：此前
/// 书源导入框只认 JSON，py 书源只能绕道通用站源导入、分类判不出
/// 还进不了阅读区。现 py 源码（class Spider + CatVod 方法）与
/// .py 远程地址同走书源导入，导入后按 detectPyContentType 归
/// 小说/漫画/听书，判不出按小说兜底（用户从书源入口导的）。
enum BookSourceImportKind { remote, json, py, remotePy, remoteShunZip, invalid }

/// 一段文本是不是 py 蜘蛛源码：class Spider 且带 CatVod 协议
/// 方法（home/category/detail/search/player 任一 Content）。
bool looksLikePySpiderSource(String input) {
  final text = input.trim();
  if (!RegExp(r'class\s+Spider\b').hasMatch(text)) return false;
  return RegExp(
    r'def\s+(homeContent|categoryContent|detailContent|searchContent|playerContent)\s*\(',
  ).hasMatch(text);
}

BookSourceImportKind classifyBookSourceInput(String input) {
  final text = input.trim();
  if (text.isEmpty) return BookSourceImportKind.invalid;
  final lower = text.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    final path = lower.split('?').first.split('#').first;
    if (path.endsWith('.py')) return BookSourceImportKind.remotePy;
    if (path.endsWith('.zip')) return BookSourceImportKind.remoteShunZip;
    return BookSourceImportKind.remote;
  }
  if (text.startsWith('{') || text.startsWith('[')) {
    return BookSourceImportKind.json;
  }
  if (looksLikePySpiderSource(text)) return BookSourceImportKind.py;
  return BookSourceImportKind.invalid;
}

/// 书源与影视源的分界（只看内容类型，不看导入方式）：小说 / 漫画 / 听书
/// 是书源，影视与未分类（综合）是影视源。站源管理按此分两组列出，不再
/// 混在一个「自定义」里；py 小说源归书源、Legado 视频源归影视源。
bool isBookSourceEntry(SourceEntry entry) =>
    entry.contentType == ContentType.novel ||
    entry.contentType == ContentType.comic ||
    entry.contentType == ContentType.audio ||
    entry.contentType == ContentType.music;

class SourceEntry {
  const SourceEntry({
    required this.id,
    required this.name,
    required this.kind,
    this.address = '',
    this.detail = '',
    this.enabled = true,
    this.extra = const {},
  });

  final String id;
  final String name;
  final SourceKind kind;
  final String address;
  final String detail;
  final bool enabled;
  final Map<String, dynamic> extra;

  SourceEntry copyWith({bool? enabled, String? name, String? detail}) =>
      SourceEntry(
        id: id,
        name: name ?? this.name,
        kind: kind,
        address: address,
        detail: detail ?? this.detail,
        enabled: enabled ?? this.enabled,
        extra: extra,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    'address': address,
    'detail': detail,
    'enabled': enabled,
    'extra': extra,
  };

  static SourceEntry? fromJson(Map<String, dynamic> json) {
    final id = json['id'] as String? ?? '';
    final name = json['name'] as String? ?? '';
    if (id.isEmpty || name.isEmpty) return null;
    final kindName = json['kind'] as String? ?? '';
    SourceKind? kind;
    for (final candidate in SourceKind.values) {
      if (candidate.name == kindName) kind = candidate;
    }
    if (kind == null || kind == SourceKind.builtinDrama) return null;
    final extra = json['extra'];
    return SourceEntry(
      id: id,
      name: name,
      kind: kind,
      address: json['address'] as String? ?? '',
      detail: json['detail'] as String? ?? '',
      enabled: json['enabled'] != false,
      extra: extra is Map ? Map<String, dynamic>.from(extra) : const {},
    );
  }
}

List<String> parseRemoteJsonSiteNames(dynamic decoded) {
  final names = <String>[];
  List<dynamic>? rows;
  if (decoded is Map<String, dynamic>) {
    final sites = decoded['sites'];
    if (sites is List) rows = sites;
  } else if (decoded is List) {
    rows = decoded;
  }
  if (rows == null) return names;
  for (final entry in rows) {
    if (entry is! Map<String, dynamic>) continue;
    final name = (entry['name'] as String? ?? '').trim();
    if (name.isNotEmpty) names.add(name);
  }
  return names;
}

/// 午夜 jar 内置站：jar 内置批的视频站（含 YouTube）。
/// 这批归属午夜区，不进正常区列表（首页条带、搜索、短剧药丸）；
/// 午夜页单独列它们。音频听书站不是视频站，不在此列。
bool isMidnightJarBuiltin(SourceEntry entry) {
  if (entry.kind != SourceKind.jarImport) return false;
  if (entry.extra['builtin'] != true) return false;
  final type = entry.contentType;
  return type == ContentType.video || type == ContentType.mixed;
}

/// 站点库 jar 资产对位：jarAssetId（'jar:zakatv' 或 'zakatv'）→
/// (configId, asset 路径, md5)。md5 与 asset 取 zakatv_builtin.dart
/// 的三 jar 常量表（瘦身阶段总管把常量迁到 site_library 侧后，
/// 这里改从那边取；引用点就是本函数这一处）。
({String configId, String asset, String md5}) sqlJarSpecForAssetId(
  String jarAssetId,
) {
  final id = jarAssetId.startsWith('jar:')
      ? jarAssetId.substring('jar:'.length)
      : jarAssetId;
  return switch (id) {
    'zakatv' => (
      configId: zakatvJarId,
      asset: zakatvJarAsset,
      md5: zakatvJarMd5,
    ),
    'youtube' => (
      configId: youtubeJarId,
      asset: youtubeJarAsset,
      md5: youtubeJarMd5,
    ),
    'one' => (configId: oneJarId, asset: oneJarAsset, md5: oneJarMd5),
    'pan' => (configId: panJarId, asset: panJarAsset, md5: panJarMd5),
    _ => (configId: id, asset: 'assets/jars/$id.jar', md5: ''),
  };
}

/// 登记行所属区（2026-12-15 用户令：内置区与站点安装区隔
/// 开）：builtin=随包内置，plugin=插件市场安装，import=用户
/// 自导。extra['siteZone'] 是权威标记；老行没标记时按来源推：
/// idj/wasm 插件行与非打包站点库行归 plugin，打包站点库行与
/// builtin 行归 builtin，其余 import。
/// 站点列表显示分区（2026-12-17 用户令分区归位）：内置区只放
/// 内置站，插件市场安装与自导都进导入区，扩展区只放海阔规则
/// （海阔条目不走登记行、由 hikerPluginZoneEntries 单独组表）。
/// 内部 siteZone=plugin 仍是市场安装的来源标记（卸载/对账隔开
/// 靠它），显示时一律归导入区，不再把市场站堆进扩展区。
String siteDisplayZoneOfEntry(SourceEntry entry) {
  final zone = siteZoneOfEntry(entry);
  return zone == 'plugin' ? 'import' : zone;
}

String siteZoneOfEntry(SourceEntry entry) {
  final zone = entry.extra['siteZone'];
  if (zone == 'builtin' || zone == 'plugin' || zone == 'import') {
    return zone as String;
  }
  if (entry.kind == SourceKind.idjPlugin ||
      entry.kind == SourceKind.wasmPlugin ||
      entry.kind == SourceKind.hopePlugin ||
      entry.id.startsWith('plugin:')) {
    return 'plugin';
  }
  if (entry.extra['sqlManaged'] == true) {
    return entry.extra['bundled'] == true ? 'builtin' : 'plugin';
  }
  if (entry.extra['builtin'] == true) return 'builtin';
  return 'import';
}

/// 站点库行 → 登记条目的纯函数构建（syncSqlSites 的对账 wanted
/// 来源，单测直接测这里）：内置区条目 id 就用 station.siteId
/// （seed_/jar: 形态，与旧 ensure* 产出一致，老墓碑/禁用键无
/// 缝衔接）；插件区条目 id 带 `plugin:` 前缀命名空间——同站
/// 内置与插件各注册各的、互不覆盖（2026-12-15 用户令）。
/// 只动 extra['sqlManaged'] == true 的行由 syncSqlSites 负责。
/// 代码本体不进 extra（只存路径指针，见评估报告第 2 节铁律）。
/// [bundled] 为真（包内打包站点库）时给每行加
/// `extra['bundled']=true` 标记；不改 `builtin`（会撞 load()
/// 一次性迁移摘行与第四路排除逻辑）。
List<SourceEntry> buildSqlSiteEntries(
  List<SiteLibraryStation> stations, {
  bool bundled = false,
  String? zone,
}) {
  final effectiveZone = zone ?? (bundled ? 'builtin' : 'plugin');
  String entryId(String siteId) =>
      effectiveZone == 'plugin' ? 'plugin:$siteId' : siteId;
  final entries = <SourceEntry>[];
  for (final station in stations) {
    // 音乐全删（2026-12-18 用户再报没删）：站点库里的音乐站
    // 不建登记行，热更新站点库带回来也不复活。
    if (station.contentType == 'music') continue;
    // 失效删除站（2026-12-21 用户令）：随包站点库 sql 里还有
    // 旧行（签名库不改），内置区不建登记行；插件区是用户装的
    // 合集，不受闸。
    if (effectiveZone != 'plugin' &&
        (isRemovedDeadBuiltinSiteId(station.canonId) ||
            isRemovedDeadBuiltinSiteId(
              adultSiteIdForUnifiedId(station.siteId),
            ))) {
      continue;
    }
    final rawType = station.contentType;
    // content_type 缺失时按站点库 zone 归位（novel/comic/audio/
    // video），旧口径一律落 video，缺类型的书源会串进影视区。
    final contentType = (rawType == null || rawType.isEmpty)
        ? (const {'novel', 'comic', 'audio', 'video'}.contains(station.zone)
              ? station.zone
              : 'video')
        : rawType;
    final verifyNote = station.verifyNote;
    switch (station.kind) {
      case 'pyImport':
      case 'legadoImport':
        final kind = station.kind == 'pyImport'
            ? SourceKind.pyImport
            : SourceKind.legadoImport;
        entries.add(
          SourceEntry(
            id: entryId(station.siteId),
            name: station.name,
            kind: kind,
            address: station.fileName ?? '',
            detail: verifyNote != null && verifyNote.isNotEmpty
                ? '站点库 · 未验通：$verifyNote'
                : '站点库导入站',
            extra: {
              'path': station.codeFilePath ?? '',
              'ext': '',
              'contentType': contentType,
              'builtin': false,
              'sqlManaged': true,
              'siteZone': effectiveZone,
              if (bundled) 'bundled': true,
              'sqlCanon': station.canonId,
              // 站点库自带的成人标记：内置站自动分类（site_category）
              // 以此为准，不靠旧成人分档表反推（两边口径有差，见
              // xiuxian_station_list_cats_20261128 报告）。
              'isAdult': station.isAdult,
              if (kind == SourceKind.legadoImport) 'hasExplore': true,
              if (verifyNote != null && verifyNote.isNotEmpty)
                'verifyNote': verifyNote,
            },
          ),
        );
      case 'jarImport':
        final jar = sqlJarSpecForAssetId(station.jarAssetId ?? '');
        final extPath = station.extFilePath;
        entries.add(
          SourceEntry(
            id: entryId(station.siteId),
            name: station.name,
            kind: SourceKind.jarImport,
            address: jar.asset,
            detail: '站点库 jar · ${station.className ?? ''}',
            extra: {
              'configId': jar.configId,
              'className': station.className ?? '',
              'jarUrl': 'asset:${jar.asset}',
              'md5': jar.md5,
              // 小 ext 直带；大 ext（如 YouTube 配置）只存文件路径，
              // clientFor 取数时现读（extra['extPath'] 分支）。
              'ext': extPath != null && extPath.isNotEmpty
                  ? ''
                  : (station.ext ?? ''),
              if (extPath != null && extPath.isNotEmpty) 'extPath': extPath,
              'contentType': contentType,
              'builtin': false,
              'sqlManaged': true,
              'siteZone': effectiveZone,
              if (bundled) 'bundled': true,
              'sqlCanon': station.canonId,
              // 站点库自带的成人标记：内置站自动分类（site_category）
              // 以此为准，不靠旧成人分档表反推（两边口径有差，见
              // xiuxian_station_list_cats_20261128 报告）。
              'isAdult': station.isAdult,
              if (verifyNote != null && verifyNote.isNotEmpty)
                'verifyNote': verifyNote,
            },
          ),
        );
      default:
        // 原生站（kind 非导入型）不建登记行：它们只有名单，
        // 取数仍走工厂回落。
        break;
    }
  }
  return entries;
}

/// 批量 py 导入的一项（12.95 导入加速）：站名 + 源码 + 文件名基。
class PyImportBatchItem {
  const PyImportBatchItem({
    required this.name,
    required this.source,
    this.fileBaseName,
    this.contentType,
  });

  final String name;
  final String source;
  final String? fileBaseName;

  /// 导入入口所在区（判不出类型时的落位区：在哪个区导入
  /// 就进哪个区）；源码类型明确时按实际类型自动分流、
  /// 不受入口区钉住。null 无区入口，判不出保持 mixed。
  final ContentType? contentType;
}

/// 批量 py 导入单项结果：成功带登记行；同名同内容未变化时
/// [skipped] 为真、登记行是原有那条；失败带中文原因。
class PyImportBatchOutcome {
  const PyImportBatchOutcome({this.entry, this.skipped = false, this.error});

  final SourceEntry? entry;
  final bool skipped;
  final String? error;

  bool get ok => entry != null;
}

class SourceRegistry {
  SourceRegistry._();

  static final SourceRegistry instance = SourceRegistry._();

  /// 插件仓库（登记对账与插件站客户端共用一个实例）。
  final IdjPluginStore idjStore = IdjPluginStore();

  /// Hope 插件仓库（登记对账与插件站客户端共用一个实例）。
  final HopePluginStore hopeStore = HopePluginStore();

  /// 影视区站点解锁键（2026-12-08 用户令：影视区站点整批剥离到插件市场）。
  ///
  /// 这版随包不铺影视区内置站、站点库里 `type=video` 的影视站也不登记；
  /// 用户在「我的 → 插件市场」装完「影视站点合集」后置真，对账再把它们
  /// 全部登记回来。短剧 / 小说 / 漫画 / 听书四区不受影响。
  static const filmSitesUnlockKey = 'film_sites_unlocked_v1';

  bool _filmSitesUnlocked = false;

  /// 影视区站点是否已解锁（装过「影视站点合集」插件）。
  bool get filmSitesUnlocked => _filmSitesUnlocked;

  /// 市场装完站点合集后调用：置位 + 立刻对账，影视区站点当场回来。
  Future<void> setFilmSitesUnlocked(bool value) async {
    _filmSitesUnlocked = value;
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setBool(filmSitesUnlockKey, value);
    } catch (_) {}
    await syncSqlSites();
  }

  /// 核心包装/卸后即时生效：模式已由市场链落账，这里重注册
  /// 定制站＋站点库对账，站表当场按新模式增减，不重启、
  /// 不动已装市场包与用户数据。
  Future<void> refreshAfterCoreModeChange() async {
    await load();
    _registerCustomSites();
    await syncSqlSites();
    _registerCustomSites();
  }

  /// 备份恢复后重读 prefs 里的登记表（自定义站/墓碑/解锁位），
  /// 再走完整 load 对账：恢复的插件与站点当场生效、不用重装，
  /// 也不用重启。load 本身有 _loaded 守卫，这里先放开再调。
  Future<void> reloadFromPrefs() async {
    _loaded = false;
    await load();
    _registerCustomSites();
  }

  /// 站点库对账的测试接缝：非 null 时 syncSqlSites 用注入值
  /// 代替 SiteLibraryService 单例（生产恒为 null）。
  List<SiteLibraryStation>? debugSqlStationsOverride;
  bool? debugSqlImportedOverride;
  bool? debugSqlBundledOverride;

  /// 对账撤行护栏的测试接缝：非 null 时 syncSqlSites 用它代替
  /// SiteLibraryService 的「盘上库还在但本程装载失败」实值。
  bool? debugSqlLoadFailedOverride;

  /// 冷启兜底等待的共用一程：搜索扇出几十路 clientFor 同时等
  /// 站点库装载时，共用同一个带超时的等待，不每路各挂一个
  /// 120 秒定时器。等待结束（装完或超时）即清空，下一程装载
  /// 重新建等待。
  Future<void>? _libraryLoadWait;

  Future<void> _waitForLibraryLoad(Future<void> inFlight) {
    return _libraryLoadWait ??= inFlight
        .timeout(const Duration(seconds: 120))
        .whenComplete(() => _libraryLoadWait = null);
  }

  /// 测试专用重置：清掉已加载状态与全部登记行，让单测能模拟
  /// 全新安装态重新 load。生产代码不调。
  /// 测试专用：直接注入登记行（书架分区判据要认来源站分型，
  /// 单测不走完整 load 链）。生产代码不调。
  void debugSetCustomForTest(List<SourceEntry> entries) {
    _custom = List.unmodifiable(entries);
  }

  void debugResetForTest() {
    _loaded = false;
    _custom = const [];
    _disabledBuiltin = {};
    _deletedBuiltin = {};
    _deletedSeeds = {};
    _deletedSql = {};
    _sqlMigrationRemoved = false;
    debugSqlStationsOverride = null;
    debugSqlImportedOverride = null;
    debugSqlBundledOverride = null;
    debugSqlLoadFailedOverride = null;
  }

  static const _customKey = 'juhe_custom_sources';
  static const _disabledKey = 'juhe_disabled_builtin_sites';
  static const _deletedBuiltinKey = 'juhe_deleted_builtin_jar';
  static const _deletedSeedKey = 'juhe_deleted_builtin_seeds';
  static const _sqlMigrationKey = 'juhe_sql_builtin_migration_v1';

  /// 站点库（sqlManaged）行的人工删除墓碑（2026-12-06 用户令：站点
  /// 列表弹窗批量删除／卸载后不许下次对账又复活）。站点库对账按
  /// stations 重建全表，不记墓碑的话删掉的站下次 load 一定回来——
  /// 这是「删了又冒出来」的根。记 id；导入的新库里不再有这个 id 时
  /// 墓碑自动清掉，不影响以后装别的库。
  static const _deletedSqlKey = 'juhe_deleted_sql_sites';

  bool _sqlMigrationRemoved = false;

  List<SourceEntry> _custom = const [];

  /// 网盘站内存条目（kind=cloudDrive）：只存内存、不落盘，
  /// 由 CloudDriveStations.refresh 按登录状态重算后整表替换。
  List<SourceEntry> _cloudEntries = const [];

  List<SourceEntry> get cloudDriveEntries => List.unmodifiable(_cloudEntries);

  /// 网盘登录集合变更信号（2027-01-01 用户真机：账号管理
  /// 115 已登录、多媒体仍报「还没有登录任何网盘」）：站表
  /// 此前整表替换不通知，IndexedStack 保活的多媒体页
  /// initState 时读到空表就永远停在空态。集合真变才递增，
  /// 保活页订阅后重读重刮。
  final ValueNotifier<int> cloudDriveEntriesVersion = ValueNotifier<int>(0);

  void setCloudDriveEntries(List<SourceEntry> entries) {
    final before = _cloudEntries.map((e) => e.id).join(',');
    _cloudEntries = List.unmodifiable(entries);
    if (before != entries.map((e) => e.id).join(',')) {
      cloudDriveEntriesVersion.value++;
    }
  }

  Set<String> _disabledBuiltin = {};
  Set<String> _deletedBuiltin = {};
  Set<String> _deletedSeeds = {};
  Set<String> _deletedSql = {};
  bool _loaded = false;

  List<SourceEntry> get custom => List.unmodifiable(_custom);

  /// 弹窗组表用的条目表：登记表本体 [custom] 已含站点库行时
  /// 原样返回；一行 sql 行都没有时（首启静默装库失败/未成，
  /// 登记表里没有内置站行），并上包内资产直读的打包行兜底
  /// （仅内存拼表，不进登记表、不落盘）——内置站显示不再押
  /// 在装库成败上（2026-11-29 考古定案＋用户「内置站零数据
  /// 库依赖」令）。兜底行与登记行同 id 时以登记行为准。站点
  /// 真正打开走登记行：装库链之外还有资产直读装载
  /// （SiteLibraryService 的纯 Dart 直读，2026-11-30 治本）
  /// 产出带落盘代码文件的真登记行；本兜底只在直读也失败时
  /// 作显示保底（那种行点开仍可能无客户端，失败原因会上
  /// 屏，不再无声）。
  Future<List<SourceEntry>> customWithBundledRosterFallback() async {
    final base = custom;
    // 只认内置区 sql 行：市场装完插件库先登记、随包内置副槽
    // 还没装载对账时，登记表里只有 plugin 区 sql 行——旧判据
    // 「有任一 sql 行就不兜底」让内置影视站整表缺席，点播页
    // 只剩暂无影视站源（2026-12-17 147 真机定根，装完市场
    // 插件内置不见同源）。内置行真齐了才不拼兜底。
    if (base.any(
      (entry) =>
          entry.extra['sqlManaged'] == true && entry.extra['bundled'] == true,
    )) {
      return base;
    }
    try {
      final stations = await SiteLibraryService.instance
          .bundledRosterStations();
      if (stations.isEmpty) return base;
      final existingIds = {for (final entry in base) entry.id};
      return [
        ...base,
        for (final entry in buildSqlSiteEntries(stations, bundled: true))
          if (!existingIds.contains(entry.id) &&
              !_isUninstalledBuiltinRow(entry) &&
              !_isShellStrippedRow(entry))
            entry,
      ];
    } catch (_) {
      return base;
    }
  }

  Future<void> load() async {
    if (_loaded) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_customKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _custom = [
            for (final entry in decoded)
              if (entry is Map<String, dynamic>) SourceEntry.fromJson(entry),
          ].whereType<SourceEntry>().toList();
        }
      }
      _filmSitesUnlocked = preferences.getBool(filmSitesUnlockKey) == true;
      final disabledRaw = preferences.getString(_disabledKey);
      if (disabledRaw != null && disabledRaw.isNotEmpty) {
        final decoded = jsonDecode(disabledRaw);
        if (decoded is List) {
          _disabledBuiltin = {
            for (final entry in decoded)
              if (entry is String) entry,
          };
        }
      }
      final deletedRaw = preferences.getString(_deletedBuiltinKey);
      if (deletedRaw != null && deletedRaw.isNotEmpty) {
        final decoded = jsonDecode(deletedRaw);
        if (decoded is List) {
          _deletedBuiltin = {
            for (final entry in decoded)
              if (entry is String) entry,
          };
        }
      }
      final deletedSeedRaw = preferences.getString(_deletedSeedKey);
      if (deletedSeedRaw != null && deletedSeedRaw.isNotEmpty) {
        final decoded = jsonDecode(deletedSeedRaw);
        if (decoded is List) {
          _deletedSeeds = {
            for (final entry in decoded)
              if (entry is String) entry,
          };
        }
      }
      final deletedSqlRaw = preferences.getString(_deletedSqlKey);
      if (deletedSqlRaw != null && deletedSqlRaw.isNotEmpty) {
        final decoded = jsonDecode(deletedSqlRaw);
        if (decoded is List) {
          _deletedSql = {
            for (final entry in decoded)
              if (entry is String) entry,
          };
        }
      }
      // 一次性迁移清理（站点库新口径）：旧内置行（builtin==true 且
      // 带 seedId 的种子行、全部 jarImport 内置行）从登记表摘除——
      // 新口径下它们只能由站点库导入激活（syncSqlSites 建行）。
      // 用户自导站 builtin 不为 true、不受影响；墓碑集
      // （_deletedSeeds/_deletedBuiltin）与禁用集保留不动，用户按
      // id 记的关/删状态继续生效。标记存 prefs 防重复执行。
      if (preferences.getBool(_sqlMigrationKey) != true) {
        final before = _custom.length;
        _custom = [
          for (final entry in _custom)
            if (!(entry.extra['builtin'] == true &&
                (entry.extra['seedId'] != null ||
                    entry.kind == SourceKind.jarImport)))
              entry,
        ];
        _sqlMigrationRemoved = _custom.length != before;
        await preferences.setBool(_sqlMigrationKey, true);
      }
    } catch (_) {}
    _loaded = true;
    if (_sqlMigrationRemoved) {
      _sqlMigrationRemoved = false;
      await _persist();
    }
    // 站点库服务先行加载（读名单资产＋库状态，fail-soft）：后面的
    // syncSqlSites 对账读它的内存状态。
    try {
      await SiteLibraryService.instance.load();
    } catch (_) {}
    // 2026-12-06 用户令：tdtg（TG短剧）整套下线——不再随包内置任何 py 站点
    // 源，老版本已经写进持久化的那条条目这里一次性清掉，影视区不再出现。
    try {
      await _purgeLegacyTdtg();
    } catch (_) {}
    // 存量迁移：旧版卸载只删模块文件、平行登记行还躺在持久化里。
    // 模块表已装载时，把已卸载模块的平行行一次性摘掉记墓碑，
    // 否则升级后第一次启动它们还会露脸。
    if (BuiltinSiteModules.isLoaded) {
      final before = _custom.length;
      for (final id in BuiltinSiteModules.uninstalledIds) {
        _tombstoneParallelRows(id);
      }
      if (_custom.length != before) {
        await _persist();
      }
    }
    // 失效删除站存量清理（2026-12-21 用户令）：老版本登记的
    // seed/jar/sql 平行行真摘并记墓碑，重启/对账不复活；插件
    // 区与用户自导同名行不动（_tombstoneParallelRows 同口径）。
    {
      final before = _custom.length;
      for (final id in removedDeadBuiltinSiteIds) {
        _tombstoneParallelRows(id);
      }
      if (_custom.length != before) {
        await _persist();
      }
    }
    // 三站合一短剧 dr3 源内置（2026-12-19 用户令）：源码内嵌
    // 本体、启动落盘登记进内置区，不导入短剧区也有这个站。
    try {
      await _ensureBuiltinDr3Sanzhanheyi();
    } catch (_) {}
    // 听书插件包内置（2026-12-20 用户令把听书包内置进去打
    // 补丁自动带进去）：ebook + Sources 两包内嵌本体，启动
    // 播种登记听书区常驻，不导入也有。
    try {
      await _ensureBuiltinShunAudio();
    } catch (_) {}
    // native 书源内置（2026-12-23 用户上传两包令内置+自动
    // 分流）：58 源内嵌本体逐源登记内置区，text/comic/audio
    // 自动进小说/漫画/听书区。
    try {
      await _ensureBuiltinNativeBookSources();
    } catch (_) {}
    // 唱KTV 合并内置（2026-12-23 用户令模块+pan jar 一起
    // 用合并内置、在线数据库也要）：pan jar 内置资产登记
    // FeimaoKtv 蜘蛛站进内置区，与唱KTV vpm 模块共用
    // files/song.db 在线曲库，不导入也有。
    try {
      await _ensureBuiltinPanKtvJarSite();
    } catch (_) {}
    _registerCustomSites();
    await _autoClassifyMixedPy();
    await syncIdjPluginSites();
    await syncWasmPluginSites();
    await syncHopePluginSites();
    // 走对账本体不走共飞口：本体开头会 await load()，若这里走
    // 共飞口、对账在飞时 load 尾链会等一程正在等 load 的对账，
    // 自等死锁。本体内部的 load() 此时已 _loaded、直接返回。
    await _syncSqlSitesImpl();
    // 存量导入书源分流复检（2026-12-20 用户令书源自动匹配
    // 页签）：旧判据只认 bookSourceType，仓库源类型留空全落
    // 小说区，漫画/听书/视频源串区。按新判据读源文件复检
    // 一次归位，手动改过类型的打了戳不覆盖。
    try {
      await _autoClassifyLegadoEntries();
    } catch (_) {}
    // 音乐全删存量清理（2026-12-18 用户再报没删）：补丁6只挡
    // 显示与打开，存量登记行还在站源管理/已装列表露脸。对账
    // 全跑完后把 music 行真摘掉并记墓碑，重启不复活。
    try {
      await _purgeMusicEntries();
    } catch (_) {}
    // 网盘当站：启动加载后按登录状态刷新内存站表（登录/退出后
    // 由登录界面另行调用 refresh）。fail-soft 在 refresh 内部。
    unawaited(CloudDriveStations.refresh());
  }

  /// 三站合一短剧 dr3 源内置播种：源码内嵌 Dart 本体（热补丁
  /// 换 libapp 即到手机），启动落盘 imported_js/ 并登记一条
  /// 内置区 jsImport 行（jsForm=dr3、站名带「短剧」进短剧区、
  /// isAdult 认 18 门控）。常驻口径同核心短剧：不可卸载、源
  /// 检测判死不删（residentCoreSiteIds 同 id）。用户此前手动
  /// 导入的同一份源（内容逐字相同）摘行去重，不留两个同站；
  /// 改过的副本内容不同、不动。源码更新后落盘文件按内容对账
  /// 重写，登记行就地刷新。
  Future<void> _ensureBuiltinDr3Sanzhanheyi() async {
    final source = builtinDr3SanzhanheyiSource();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_js');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/$builtinDr3SanzhanheyiId.js');
    var fileChanged = true;
    try {
      fileChanged = !await file.exists() || await file.readAsString() != source;
    } catch (_) {}
    if (fileChanged) await file.writeAsString(source);
    final entry = SourceEntry(
      id: builtinDr3SanzhanheyiId,
      name: builtinDr3SanzhanheyiName,
      kind: SourceKind.jsImport,
      address: '$builtinDr3SanzhanheyiId.js',
      detail: 'dr3 JS 源 · 内置',
      extra: {
        'path': file.path,
        'contentType': ContentType.video.key,
        'jsForm': JsSpiderForm.dr3.name,
        'siteKey': '',
        'builtin': true,
        'siteZone': 'builtin',
        'isAdult': true,
        'shortDrama': true,
      },
    );
    var changed = fileChanged;
    final next = <SourceEntry>[];
    var placed = false;
    for (final row in _custom) {
      if (row.id == builtinDr3SanzhanheyiId) {
        next.add(entry);
        placed = true;
        if (row.name != entry.name ||
            row.detail != entry.detail ||
            row.extra['path'] != file.path ||
            row.extra['jsForm'] != JsSpiderForm.dr3.name ||
            row.extra['siteZone'] != 'builtin') {
          changed = true;
        }
        continue;
      }
      // 手动导入的同一份源去重：内容逐字相同才摘行，文件留盘。
      if (row.kind == SourceKind.jsImport &&
          row.name == builtinDr3SanzhanheyiName) {
        final path = row.extra['path'] as String? ?? '';
        var same = false;
        try {
          same =
              path.isNotEmpty &&
              path != file.path &&
              await File(path).readAsString() == source;
        } catch (_) {}
        if (same) {
          changed = true;
          continue;
        }
      }
      next.add(row);
    }
    if (!placed) {
      next.add(entry);
      changed = true;
    }
    _custom = next;
    // 旧墓碑/禁用残留清账：常驻站不许被历史删除状态挡住。
    if (_deletedBuiltin.remove(builtinDr3SanzhanheyiId) ||
        _deletedSeeds.remove(builtinDr3SanzhanheyiId) ||
        _disabledBuiltin.remove(builtinDr3SanzhanheyiId)) {
      changed = true;
    }
    if (changed) await _persist();
  }

  /// 听书插件包内置播种：两包 zip 内嵌本体解包，逐源登记
  /// 听书区（contentType=audio、siteZone=builtin、常驻不可
  /// 卸载）。音乐组按全删不登记。手动导入的同 siteKey 行
  /// 摘掉去重（内置行顶替，不留两个同源）。包哈希戳对上
  /// 且行齐时跳过枚举，不拖启动；JS 桥不可用时本轮不播种
  /// （静态抽取抽不全循环注册源），下次启动再试。
  Future<void> _ensureBuiltinShunAudio() async {
    final bundles = builtinShunAudioBundles();
    bool seeded(String bundleId, String sha) => _custom.any(
      (e) =>
          e.id.startsWith('$builtinShunAudioIdPrefix${bundleId}_') &&
          e.extra['builtinShunHash'] == sha,
    );
    if (bundles.every((b) => seeded(b.bundleId, b.sha256))) return;
    final status = await JsBridge.status();
    if (!status.available) return;
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_js');
    if (!await dir.exists()) await dir.create(recursive: true);
    var changed = false;
    for (final item in bundles) {
      if (seeded(item.bundleId, item.sha256)) continue;
      final bundle = parseShunBundle(item.bytes);
      if (bundle == null) continue;
      final sources = await enumerateShunSources(bundle.script);
      final usable = [
        for (final source in sources)
          if (source.group != '音乐' && !source.name.contains('音乐')) source,
      ];
      if (usable.isEmpty) continue;
      final file = File(
        '${dir.path}/$builtinShunAudioIdPrefix${item.bundleId}.js',
      );
      var fileChanged = true;
      try {
        fileChanged =
            !await file.exists() || await file.readAsString() != bundle.script;
      } catch (_) {}
      if (fileChanged) await file.writeAsString(bundle.script);
      final wantedIds = <String>{};
      final entries = <SourceEntry>[];
      for (final source in usable) {
        final safeKey = source.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
        final id = '$builtinShunAudioIdPrefix${item.bundleId}_$safeKey';
        if (!wantedIds.add(id)) continue;
        entries.add(
          SourceEntry(
            id: id,
            name: source.name,
            kind: SourceKind.jsImport,
            address: '$builtinShunAudioIdPrefix${item.bundleId}.js',
            detail: '听书插件包 · 内置',
            extra: {
              'path': file.path,
              'contentType': ContentType.audio.key,
              'jsForm': JsSpiderForm.shunAudio.name,
              'siteKey': source.id,
              'builtin': true,
              'siteZone': 'builtin',
              'builtinShunHash': item.sha256,
            },
          ),
        );
      }
      final usableKeys = {for (final s in usable) s.id};
      final next = <SourceEntry>[];
      for (final row in _custom) {
        // 本包旧内置行整批换新（包更新/源增减对账）。
        if (row.id.startsWith('$builtinShunAudioIdPrefix${item.bundleId}_')) {
          changed = true;
          continue;
        }
        // 手动导入同源去重：同 siteKey 的 shun 行摘掉，内置顶替。
        if (row.kind == SourceKind.jsImport &&
            row.extra['jsForm'] == JsSpiderForm.shunAudio.name &&
            row.extra['builtin'] != true &&
            usableKeys.contains(row.extra['siteKey'])) {
          changed = true;
          continue;
        }
        next.add(row);
      }
      _custom = [...next, ...entries];
      for (final entry in entries) {
        _deletedBuiltin.remove(entry.id);
        _deletedSeeds.remove(entry.id);
        _disabledBuiltin.remove(entry.id);
      }
      changed = true;
    }
    if (changed) await _persist();
  }

  /// native 书源内置播种：内嵌 58 源逐源落盘登记内置区
  /// 常驻，contentType 按源 type 自动分流（小说/漫画/听书），
  /// 18+ 组打 isAdult 认门控。包哈希戳对上且行齐跳过；
  /// 手动导入同名同址 native 行摘掉去重，内置顶替。
  Future<void> _ensureBuiltinNativeBookSources() async {
    final seeded = _custom
        .where(
          (e) =>
              e.id.startsWith(builtinNativeBookIdPrefix) &&
              e.extra['builtinNativeHash'] == builtinNativeBookSha256,
        )
        .length;
    if (seeded >= builtinNativeBookCount) return;
    final sources = builtinNativeBookSources();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_legado');
    if (!await dir.exists()) await dir.create(recursive: true);
    final entries = <SourceEntry>[];
    for (final raw in sources) {
      if (!isNativeBookSource(raw)) continue;
      final name = '${raw['name']}';
      final url = '${raw['url']}';
      final digest = sha256
          .convert(utf8.encode('$name|$url'))
          .toString()
          .substring(0, 16);
      final id = '$builtinNativeBookIdPrefix$digest';
      final file = File('${dir.path}/$id.json');
      final text = jsonEncode(raw);
      var fileChanged = true;
      try {
        fileChanged = !await file.exists() || await file.readAsString() != text;
      } catch (_) {}
      if (fileChanged) await file.writeAsString(text);
      entries.add(
        SourceEntry(
          id: id,
          name: name,
          kind: SourceKind.legadoImport,
          address: url,
          detail: 'native书源 · 内置',
          extra: {
            'path': file.path,
            'contentType': nativeBookContentTypeKey(raw),
            'nativeBook': true,
            'builtin': true,
            'siteZone': 'builtin',
            'isAdult': nativeBookIsAdult(raw),
            'hasExplore': true,
            'builtinNativeHash': builtinNativeBookSha256,
          },
        ),
      );
    }
    if (entries.isEmpty) return;
    final wantedKeys = {for (final e in entries) '${e.name}|${e.address}'};
    final next = <SourceEntry>[];
    for (final row in _custom) {
      if (row.id.startsWith(builtinNativeBookIdPrefix)) continue;
      if (row.kind == SourceKind.legadoImport &&
          row.extra['nativeBook'] == true &&
          row.extra['builtin'] != true &&
          wantedKeys.contains('${row.name}|${row.address}')) {
        continue;
      }
      next.add(row);
    }
    _custom = [...next, ...entries];
    for (final entry in entries) {
      _deletedBuiltin.remove(entry.id);
      _deletedSeeds.remove(entry.id);
      _disabledBuiltin.remove(entry.id);
    }
    await _persist();
  }

  /// 唱KTV 手动装/卸后即时对账 pan jar 站行：卸载墓碑
  /// 在就摘站行、不在就恢复登记，站表当场增减不重启。
  Future<void> syncBuiltinPanKtvJarSite() async {
    await load();
    await _ensureBuiltinPanKtvJarSite();
    _registerCustomSites();
  }

  /// 内置唱KTV 是否已被用户卸载：墓碑文件与
  /// VpmModuleStore._builtinKtvUninstalledMarker 同一落点
  /// （appSupport/vpm_modules/.builtin_ktv_uninstalled），
  /// 卸载时记、手动再装时清。
  Future<bool> _builtinKtvUninstalled() async {
    try {
      final support = await getApplicationSupportDirectory();
      return await File(
        '${support.path}/vpm_modules/.builtin_ktv_uninstalled',
      ).exists();
    } catch (_) {
      return false;
    }
  }

  /// 唱KTV 合并内置的 pan jar 站播种：登记一条内置区
  /// jarImport 行（FeimaoKtv 蜘蛛，pan jar 资产落盘走
  /// JarBridge 内置 jar 路），与唱KTV vpm 模块共用
  /// files/song.db 在线曲库。contentType 记 video（蜘蛛
  /// 回 vod 列表），不记 music 免被音乐全删清理误摘——
  /// 音乐例外只开 vpm 模块与本 KTV 站。已登记且指纹
  /// 一致不重复落盘；用户开关状态保留。用户卸掉唱KTV
  /// 模块后（墓碑在）站行连同一起摘、不再播种复活，
  /// 免得模块卸了内置区还留同名「唱KTV」站看着卸不掉
  /// （用户 2026-12-24 00:34 报「ktv也卸载不了」）。
  Future<void> _ensureBuiltinPanKtvJarSite() async {
    if (await _builtinKtvUninstalled()) {
      if (_custom.any((e) => e.id == panKtvSiteId)) {
        _custom = [
          for (final row in _custom)
            if (row.id != panKtvSiteId) row,
        ];
        await _persist();
      }
      return;
    }
    final existing = _custom.where((e) => e.id == panKtvSiteId).toList();
    if (existing.length == 1 &&
        existing.single.extra['md5'] == panJarMd5 &&
        existing.single.extra['className'] == panKtvSpiderClass) {
      return;
    }
    final enabled = existing.isEmpty ? true : existing.single.enabled;
    _custom = [
      for (final row in _custom)
        if (row.id != panKtvSiteId) row,
      SourceEntry(
        id: panKtvSiteId,
        name: '唱KTV',
        kind: SourceKind.jarImport,
        address: panJarAsset,
        detail: '内置 jar · $panKtvSpiderClass',
        enabled: enabled,
        extra: {
          'configId': panJarId,
          'className': panKtvSpiderClass,
          'jarUrl': 'asset:$panJarAsset',
          'md5': panJarMd5,
          'ext': '',
          'contentType': 'video',
          'builtin': true,
          'siteZone': 'builtin',
          'isAdult': false,
        },
      ),
    ];
    _deletedBuiltin.remove(panKtvSiteId);
    _deletedSeeds.remove(panKtvSiteId);
    await _persist();
  }

  /// 2026-12-06 用户令：tdtg（TG短剧）整套下线。
  ///
  /// 内置源不再随包，老版本已经写进持久化的那条 pyImport 条目在这里
  /// 一次性摘掉（并记进墓碑，以后不会再冒出来）；导入目录里那份脚本
  /// 也顺手删掉，不留残骸。
  Future<void> _purgeLegacyTdtg() async {
    const legacyId = 'tdtg_tg';
    final hit =
        _custom.any((entry) => entry.id == legacyId) ||
        !_deletedSeeds.contains(legacyId);
    if (!hit) return;
    if (_custom.any((entry) => entry.id == legacyId)) {
      _custom = _custom.where((entry) => entry.id != legacyId).toList();
    }
    _deletedSeeds = {..._deletedSeeds, legacyId};
    try {
      final directory = await getApplicationSupportDirectory();
      final file = File('${directory.path}/imported_py/tdtg_tg.py');
      if (await file.exists()) await file.delete();
    } catch (_) {}
    await _persist();
  }

  /// 音乐全删存量清理：登记表里 contentType=music 的行整批
  /// 摘除（removeCustomBatch 同口径记墓碑、删 py/html 文件），
  /// 指针型插件行下次对账若再登记，load 尾链每次都会再清，
  /// 显示面永远看不到。无音乐行时零开销。
  Future<void> _purgeMusicEntries() async {
    final ids = [
      for (final entry in _custom)
        if (entry.contentType == ContentType.music) entry.id,
    ];
    if (ids.isEmpty) return;
    await removeCustomBatch(ids);
  }

  /// 存量 py 站的自动分类复检：读已导入文件跑检测，明确
  /// 类型与登记类型不一致就改类型并持久化；未命中也打版本
  /// 标记，避免每次启动重复读文件。判据版本递增后旧标记
  /// 失效、复检一次。2026-12-20 用户令「影视区导入小说py
  /// 没有自动分流」：复检范围从 mixed 扩到全部导入 py——
  /// 补丁9入口区无条件强制时误落影视区的小说 py（带
  /// importZone 戳）靠这条启动自动归位。手动改过类型的
  /// （typeManual 戳；旧手动行是版本2+无 typeDetected+无
  /// importZone 的形态）与市场/站点库行不覆盖。文件读不到
  /// 时不动、不打标记，下次启动再试。整体 fail-soft。
  Future<void> _autoClassifyMixedPy() async {
    try {
      var touched = false;
      var typeChanged = false;
      final next = <SourceEntry>[];
      for (final entry in _custom) {
        final extra0 = entry.extra;
        final oldManualShape =
            extra0['typeDetectVersion'] == 2 &&
            extra0['typeDetected'] != true &&
            extra0['importZone'] == null &&
            entry.contentType != ContentType.mixed;
        if (entry.kind != SourceKind.pyImport ||
            extra0['typeManual'] == true ||
            extra0['pluginId'] != null ||
            extra0['marketStationId'] != null ||
            extra0['sqlManaged'] == true ||
            extra0['siteZone'] == 'plugin' ||
            extra0['siteZone'] == 'builtin' ||
            oldManualShape ||
            extra0['typeDetectVersion'] == pyTypeDetectVersion) {
          next.add(entry);
          continue;
        }
        final path = entry.extra['path'];
        String? text;
        if (path is String && path.isNotEmpty) {
          try {
            text = await File(path).readAsString();
          } catch (_) {}
        }
        if (text == null) {
          next.add(entry);
          continue;
        }
        // 源码判据优先；判不出再看已提取分类的单一前缀
        // （截图站分类全「小说·」但登记影视）。
        final rawCategories = entry.extra['extractedCategories'];
        final detected =
            detectPyContentType(text) ??
            singleCategoryPrefixType([
              if (rawCategories is List)
                for (final item in rawCategories)
                  if (item is Map) '${item['name'] ?? ''}',
            ]);
        final extra = Map<String, dynamic>.from(entry.extra)
          ..['typeDetected'] = true
          ..['typeDetectVersion'] = pyTypeDetectVersion;
        if (detected != null && detected != entry.contentType) {
          extra['contentType'] = detected.key;
          typeChanged = true;
        }
        touched = true;
        next.add(
          SourceEntry(
            id: entry.id,
            name: entry.name,
            kind: entry.kind,
            address: entry.address,
            detail: entry.detail,
            enabled: entry.enabled,
            extra: extra,
          ),
        );
      }
      if (!touched) return;
      _custom = next;
      if (typeChanged) _registerCustomSites();
      await _persist();
    } catch (_) {}
  }

  /// 存量导入书源分流复检：读已导入的源 JSON 按
  /// [contentTypeForLegadoSource] 新判据归位（漫画进漫画、
  /// 听书进听书、小说进小说、视频进视频），判据版本戳防
  /// 每次启动重复读文件；站点库行（sqlManaged）类型以库为
  /// 准不复检，手动改类型的行打了戳不覆盖。文件读不到/
  /// 解析不了不动不打戳，下次启动再试。整体 fail-soft。
  Future<void> _autoClassifyLegadoEntries() async {
    var touched = false;
    final next = <SourceEntry>[];
    for (final entry in _custom) {
      if (entry.kind != SourceKind.legadoImport ||
          entry.extra['sqlManaged'] == true ||
          entry.extra['typeManual'] == true ||
          entry.extra['nativeBook'] == true ||
          entry.extra['legadoTypeVersion'] == legadoTypeDetectVersion) {
        next.add(entry);
        continue;
      }
      final path = entry.extra['path'];
      LegadoSource? source;
      if (path is String && path.isNotEmpty) {
        try {
          final decoded = jsonDecode(await File(path).readAsString());
          if (decoded is Map<String, dynamic>) {
            source = LegadoSource(decoded);
          }
        } catch (_) {}
      }
      if (source == null) {
        next.add(entry);
        continue;
      }
      final extra = Map<String, dynamic>.from(entry.extra)
        ..['contentType'] = contentTypeForLegadoSource(
          source,
          fallback: entry.contentType == ContentType.mixed
              ? ContentType.novel
              : entry.contentType,
        ).key
        ..['legadoTypeVersion'] = legadoTypeDetectVersion
        ..['hasExplore'] =
            source.enabledExplore && source.exploreUrl.trim().isNotEmpty;
      touched = true;
      next.add(
        SourceEntry(
          id: entry.id,
          name: entry.name,
          kind: entry.kind,
          address: entry.address,
          detail: entry.detail,
          enabled: entry.enabled,
          extra: extra,
        ),
      );
    }
    if (!touched) return;
    _custom = next;
    _registerCustomSites();
    await _persist();
  }

  /// 定制站的注册分类：优先读导入/注册时提取后持久化在
  /// entry.extra['extractedCategories'] 里的真实分类（[{id, name}]），
  /// 没提取到时才回落到只有「全部」。extra 随 toJson/fromJson 持久化，
  /// 故注册分类在重启后仍是真实分类，不用每次重新提取。
  static List<DramaSiteCategory> categoriesFromExtra(
    Map<String, dynamic> extra,
  ) {
    final raw = extra['extractedCategories'];
    if (raw is! List) return [const DramaSiteCategory('all', '全部')];
    final out = <DramaSiteCategory>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final id = '${item['id'] ?? ''}'.trim();
      final name = '${item['name'] ?? ''}'.trim();
      if (id.isEmpty || name.isEmpty) continue;
      out.add(DramaSiteCategory(id, name));
    }
    if (out.isEmpty) return [const DramaSiteCategory('all', '全部')];
    return out;
  }

  void _registerCustomSites() {
    registerExtraDramaSites([
      for (final entry in _custom)
        if (!_isUninstalledBuiltinRow(entry) &&
            !_isShellStrippedRow(entry) &&
            (entry.kind == SourceKind.customMaccms ||
                entry.kind == SourceKind.pyImport ||
                entry.kind == SourceKind.jarImport ||
                entry.kind == SourceKind.jsImport ||
                entry.kind == SourceKind.xbpqImport ||
                entry.kind == SourceKind.idjPlugin ||
                // Hope 站漏登记（2026-12-18 市场短剧定根）：
                // 进不了 allDramaSites，选中 id 经 dramaSiteById
                // 回落首站，点了像没点、分类也是首站的。
                entry.kind == SourceKind.hopePlugin ||
                entry.kind == SourceKind.legadoImport))
          DramaSite(entry.id, entry.name, categoriesFromExtra(entry.extra)),
    ]);
  }

  /// 站点分类提取：拿该站客户端调 categories()，结果写进
  /// entry.extra['extractedCategories'] 并持久化，同时刷新注册。
  /// 任何一步失败都静默回落到现有分类，绝不打断导入与打开流程。
  /// 调用方在导入完成后 fire-and-forget 触发一次；分类页打开影视
  /// tab 时若本站仍只有「全部」，也会现场调一次。
  Future<List<DramaSiteCategory>> extractSiteCategories(String siteId) async {
    final current = categoriesFromExtra(customById(siteId)?.extra ?? const {});
    try {
      final client = await clientFor(siteId);
      if (client == null) return current;
      final cats = await client.categories().timeout(
        const Duration(seconds: 30),
      );
      final valid = [
        for (final c in cats)
          if (c.id.trim().isNotEmpty && c.name.trim().isNotEmpty) c,
      ];
      if (valid.isEmpty) return current;
      await load();
      final index = _custom.indexWhere((e) => e.id == siteId);
      if (index < 0) return valid;
      final old = _custom[index];
      final extra = Map<String, dynamic>.from(old.extra)
        ..['extractedCategories'] = [
          for (final c in valid) {'id': c.id, 'name': c.name},
        ];
      _custom = [
        for (var i = 0; i < _custom.length; i++)
          if (i == index)
            SourceEntry(
              id: old.id,
              name: old.name,
              kind: old.kind,
              address: old.address,
              detail: old.detail,
              enabled: old.enabled,
              extra: extra,
            )
          else
            _custom[i],
      ];
      _registerCustomSites();
      await _persist();
      return valid;
    } catch (_) {
      return current;
    }
  }

  /// 导入完成后的提取触发：fire-and-forget，不阻塞导入返回。
  void _triggerCategoryExtraction(String siteId) {
    unawaited(extractSiteCategories(siteId));
  }

  Future<void> _persist() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(
        _customKey,
        jsonEncode([for (final entry in _custom) entry.toJson()]),
      );
      await preferences.setString(
        _disabledKey,
        jsonEncode(_disabledBuiltin.toList()),
      );
      await preferences.setString(
        _deletedBuiltinKey,
        jsonEncode(_deletedBuiltin.toList()),
      );
      await preferences.setString(
        _deletedSeedKey,
        jsonEncode(_deletedSeeds.toList()),
      );
      await preferences.setString(
        _deletedSqlKey,
        jsonEncode(_deletedSql.toList()),
      );
    } catch (_) {}
  }

  /// 内置站是否可用。
  ///
  /// 2026-12-08 用户令后，内置站是**可装卸模块**（一个站一个模块文件，见
  /// `builtin_site_modules.dart`）：卸载 = 删文件（真删），装回 = 按随包
  /// 快照或外部导入写回文件。所以「装没装」只看磁盘上有没有这份模块——
  /// 不再另外记一份「关掉」名单，装回来就立刻可用，不会残留旧标记。
  bool isBuiltinEnabled(String siteId) {
    if (BuiltinSiteModules.isKnownModule(siteId)) {
      // 空壳模式：随包内置站只留番茄/红果，其余不可达
      // （装市场核心包后全开）；市场装的模块不在随包快照里，
      // 不受此闸。
      if (BuiltinSiteModules.isInstalledBundled(siteId) &&
          !BuiltinCoreMode.allowsBundledModule(siteId)) {
        return false;
      }
      return BuiltinSiteModules.contains(siteId);
    }
    // 不在模块体系里的老 id（种子 py / jar 内置条目）：照旧看开关。
    return !_disabledBuiltin.contains(siteId);
  }

  /// 这条登记行是不是某个已卸载内置模块的平行表示（seed_/jar:/sql
  /// 行与裸行同站多形）。归一 id、seedId、sqlCanon 任一命中已卸载
  /// 模块即算。模块表未装载时 isUninstalled 恒假，行为与旧版一致。
  /// 失效删除站的内置平行行（2026-12-21 用户令失效的删除不带
  /// 进去）：存量登记行/旧热套带回来的 seed/jar/sql 行整站不
  /// 露脸不可达；插件区与用户自导同名行不受闸。
  bool _isRemovedDeadBuiltinRow(SourceEntry entry) {
    if (siteZoneOfEntry(entry) == 'plugin') return false;
    final isParallelForm =
        entry.extra['sqlManaged'] == true ||
        entry.extra['seedId'] != null ||
        entry.extra['builtin'] == true ||
        entry.id.startsWith('seed_') ||
        entry.id.startsWith('jar:');
    if (!isParallelForm && siteZoneOfEntry(entry) != 'builtin') {
      return false;
    }
    if (isRemovedDeadBuiltinSiteId(adultSiteIdForUnifiedId(entry.id))) {
      return true;
    }
    final seedId = entry.extra['seedId'];
    if (seedId is String && isRemovedDeadBuiltinSiteId(seedId)) return true;
    final sqlCanon = entry.extra['sqlCanon'];
    if (sqlCanon is String && isRemovedDeadBuiltinSiteId(sqlCanon)) {
      return true;
    }
    return false;
  }

  bool _isUninstalledBuiltinRow(SourceEntry entry) {
    // 失效删除站同已卸载口径：平行行不露脸、对账不重建。
    if (_isRemovedDeadBuiltinRow(entry)) return true;
    // 插件区行与内置区隔开：内置模块卸载不连累插件同站。
    if (siteZoneOfEntry(entry) == 'plugin') return false;
    if (BuiltinSiteModules.isUninstalled(adultSiteIdForUnifiedId(entry.id))) {
      return true;
    }
    final seedId = entry.extra['seedId'];
    if (seedId is String &&
        seedId.isNotEmpty &&
        BuiltinSiteModules.isUninstalled(seedId)) {
      return true;
    }
    final sqlCanon = entry.extra['sqlCanon'];
    if (sqlCanon is String &&
        sqlCanon.isNotEmpty &&
        BuiltinSiteModules.isUninstalled(sqlCanon)) {
      return true;
    }
    return false;
  }

  /// 空壳模式下这条登记行是不是被摘除的内置站平行行
  /// （sql/seed/jar 形态）：不显示、不可达，装核心包后恢复。
  /// 用户自导/市场安装行（无 sql/seed/builtin 平行标记）不受闸；
  /// 听读行照常（听读不动）；影视合集解锁后影视行照常。
  bool _isShellStrippedRow(SourceEntry entry) {
    if (siteZoneOfEntry(entry) == 'plugin') return false;
    if (BuiltinCoreMode.isCoreInstalled) return false;
    final isParallelForm =
        entry.extra['sqlManaged'] == true ||
        entry.extra['seedId'] != null ||
        entry.extra['builtin'] == true ||
        entry.id.startsWith('seed_') ||
        entry.id.startsWith('jar:');
    if (!isParallelForm) return false;
    final bareId = adultSiteIdForUnifiedId(entry.id);
    if (BuiltinCoreMode.keepSiteIds.contains(bareId)) return false;
    final seedId = entry.extra['seedId'];
    if (seedId is String && BuiltinCoreMode.keepSiteIds.contains(seedId)) {
      return false;
    }
    return !BuiltinCoreMode.allowsLibraryContentType(
      entry.contentType.key,
      filmUnlocked: _filmSitesUnlocked,
    );
  }

  /// 平行行是不是属于 [siteId] 这个内置站（归一匹配，不写死形态）。
  bool _isParallelRowOf(SourceEntry entry, String siteId) {
    if (adultSiteIdForUnifiedId(entry.id) == siteId) return true;
    final seedId = entry.extra['seedId'];
    if (seedId is String && seedId == siteId) return true;
    final sqlCanon = entry.extra['sqlCanon'];
    if (sqlCanon is String && sqlCanon == siteId) return true;
    return false;
  }

  /// 卸载内置站时把同站平行登记行一并摘掉并记墓碑：只删模块文件
  /// 不够——sql 行会在下次启动对账时按站点库全表重建，seed/jar
  /// 行会在可见表里顶替裸行露脸（2026-12-08 用户报「卸载的站点
  /// 下次启动又回来了」主因）。只摘登记行，收藏/历史等用户数据
  /// 存储不动。
  void _tombstoneParallelRows(String siteId) {
    final kept = <SourceEntry>[];
    for (final entry in _custom) {
      // 只摘平行表示形态的行（sql/seed/jar/builtin 标记）；用户自导
      // 行即使 id 撞名也不动。
      final isParallelForm =
          entry.extra['sqlManaged'] == true ||
          entry.extra['seedId'] != null ||
          entry.extra['builtin'] == true ||
          entry.id.startsWith('seed_') ||
          entry.id.startsWith('jar:');
      if (siteZoneOfEntry(entry) == 'plugin' ||
          !isParallelForm ||
          !_isParallelRowOf(entry, siteId)) {
        kept.add(entry);
        continue;
      }
      if (entry.extra['sqlManaged'] == true) {
        _deletedSql.add(entry.id);
      }
      final seedId = entry.extra['seedId'];
      if (seedId is String && seedId.isNotEmpty) {
        _deletedSeeds.add(seedId);
      } else if (entry.id.startsWith('seed_')) {
        _deletedSeeds.add(siteId);
      }
      if (entry.extra['builtin'] == true || entry.id.startsWith('jar:')) {
        _deletedBuiltin.add(entry.id);
      }
    }
    // 平行行此刻可能不在登记表里（还没对账建行），墓碑也要预记：
    // seed 形态与裸 id 先记上，sql 行形态在对账过滤处按已卸载
    // 模块再拦一道，不靠猜 id。
    _deletedSeeds.add(siteId);
    _custom = kept;
    _registerCustomSites();
  }

  /// 装回内置站时清掉它的全部墓碑（平行行随后由对账重建）。
  void _clearParallelTombstones(String siteId) {
    _deletedSql.removeWhere(
      (id) => adultSiteIdForUnifiedId(id) == siteId || id == siteId,
    );
    _deletedSeeds.remove(siteId);
    _deletedBuiltin.removeWhere(
      (id) => adultSiteIdForUnifiedId(id) == siteId || id == siteId,
    );
  }

  Future<void> setBuiltinEnabled(String siteId, bool enabled) async {
    await load();
    _disabledBuiltin.remove(siteId);
    if (enabled) {
      _clearParallelTombstones(siteId);
      await BuiltinSiteModules.install(siteId);
      await _persist();
      await syncSqlSites();
    } else {
      await BuiltinSiteModules.uninstall(siteId);
      _tombstoneParallelRows(siteId);
      await _persist();
    }
  }

  /// 卸载内置站：删模块文件 + 记墓碑 + 摘同站平行登记行，
  /// 重启对账不复活。
  Future<void> uninstallBuiltinSite(String siteId) async {
    // 壳核心短剧常驻站不可卸载：不删模块、不记平行行墓碑。
    if (BuiltinSiteModules.isResidentCoreSite(siteId)) return;
    await load();
    _disabledBuiltin.remove(siteId);
    await BuiltinSiteModules.uninstall(siteId);
    _tombstoneParallelRows(siteId);
    await _persist();
  }

  /// 装回一个已卸载的内置站模块（按随包快照写回文件），清墓碑
  /// 并触发站点库对账重建平行行。
  Future<void> installBuiltinSite(String siteId) async {
    await load();
    _disabledBuiltin.remove(siteId);
    _clearParallelTombstones(siteId);
    await BuiltinSiteModules.install(siteId);
    await _persist();
    await syncSqlSites();
  }

  /// 短剧区裸站 id 的后备登记条目：种子 py / jar 内置站只在登记表里
  /// 以 `seed_<id>` / `jar:<jarId>:<key>` 形式存在，短剧区站表
  /// （dramaSites）里却是裸 id。短剧区加载代码走这条通用兜底找条目，
  /// 不给单个站写特判——新站（种子 py / jar）只要进了 dramaSites
  /// 与登记表，裸 id 就能取到客户端。
  ///
  /// 顺序：直连条目 → 种子条目 → jar 内置条目（key 按
  /// site_id_utils.dart 的 adultJarKeyToCoreId 归一化，如
  /// `ZakaHgdj`→`hgdj`、`ZakaHddj`→`hddj`）。用户自导的 jar 也算，
  /// 不只认 builtin。调用前须已 load（clientFor 内已 load；
  /// 同步调用方须保证登记表已加载，与 customById 同款约定）。
  /// 登记行能不能真建出客户端：py/legado/js/xbpq 行靠落盘文件
  /// 路径，路径为空（名单兜底行、代码落盘失败行）建不出客户端；
  /// jar 行靠 className/jarUrl/configId 三件，缺一不可。平行行
  /// 互备时先过这一关，不让一条残行挡住另一条好行（2026-12-15
  /// 短剧区 95% 打不开定根：种子行残缺时旧逻辑直接回 null，
  /// 同站 jar 行明明可用也轮不到）。
  static bool entryCanBuildClient(SourceEntry entry) {
    switch (entry.kind) {
      case SourceKind.pyImport:
      case SourceKind.jsImport:
      case SourceKind.legadoImport:
      case SourceKind.xbpqImport:
        return (entry.extra['path'] as String? ?? '').isNotEmpty;
      case SourceKind.jarImport:
        return (entry.extra['className'] as String? ?? '').isNotEmpty &&
            (entry.extra['jarUrl'] as String? ?? '').isNotEmpty &&
            (entry.extra['configId'] as String? ?? '').isNotEmpty;
      case SourceKind.idjPlugin:
      case SourceKind.wasmPlugin:
      case SourceKind.hopePlugin:
        return (entry.extra['pluginId'] as String? ?? '').isNotEmpty;
      default:
        return true;
    }
  }

  SourceEntry? backingEntryForDramaSite(String siteId) {
    bool usable(SourceEntry? entry) =>
        entry != null &&
        entry.enabled &&
        !_isShellStrippedRow(entry) &&
        entryCanBuildClient(entry);
    final direct = customById(siteId);
    if (usable(direct)) return direct;
    final seed = customById('seed_$siteId');
    if (usable(seed)) return seed;
    // 站点库行按 sqlCanon 归一认站（库里 canon_id 是权威映射，
    // seed_/jar: 形态只是行 id）：py 行优先、jar 行兜底，
    // 残行跳过不挡路。
    SourceEntry? jarFallback;
    for (final entry in _custom) {
      if (!usable(entry)) continue;
      if (entry.extra['siteZone'] == 'plugin' ||
          entry.id.startsWith('plugin:')) {
        continue;
      }
      final canon = entry.extra['sqlCanon'];
      final isCanon = canon is String && canon == siteId;
      final isJarKey =
          entry.kind == SourceKind.jarImport &&
          entry.id.startsWith('jar:') &&
          adultJarKeyToCoreId(entry.id.split(':').last) == siteId;
      if (!isCanon && !isJarKey) continue;
      if (entry.kind == SourceKind.pyImport) return entry;
      jarFallback ??= entry;
    }
    return jarFallback;
  }

  /// 短剧区裸站 id 有没有取数客户端（同步判断，供首页短剧页
  /// “有客户端画网格、没客户端走原站流”的分流用）：Dart/核心客户端、
  /// 直连条目、种子条目、jar 内置条目任一能取到即为真。
  bool hasDramaContentClient(String siteId) {
    // 空壳模式摘除的内置站不可达（番茄/红果与市场站除外）。
    if (BuiltinSiteModules.isInstalledBundled(siteId) &&
        !BuiltinCoreMode.allowsBundledModule(siteId)) {
      return false;
    }
    // 激活门禁已随 2026-11-28 取消激活令摘除（2026-11-29 复
    // 盘落实）：工厂客户端有就认，不再按「站点库未导入」拦。
    if (dramaSiteContentClient(siteId) != null) {
      return true;
    }
    return backingEntryForDramaSite(siteId) != null;
  }

  List<DramaSite> visibleDramaSites({Set<ContentType>? types}) {
    final sites = <DramaSite>[];
    final listedBareIds = <String>{
      for (final site in dramaSites)
        if (isBuiltinEnabled(site.id)) site.id,
    };
    for (final site in dramaSites) {
      if (isBuiltinEnabled(site.id)) sites.add(site);
    }
    for (final entry in _custom) {
      if (!entry.enabled) continue;
      // 已卸载内置模块的平行行不露脸：裸行没了不等于平行行可以
      // 顶替出现，卸载就是整站消失（装回走站源管理/模块页）。
      if (_isUninstalledBuiltinRow(entry)) continue;
      // 空壳模式摘除的内置平行行不露脸（装核心包后恢复）。
      if (_isShellStrippedRow(entry)) continue;
      if (isMidnightJarBuiltin(entry)) continue;
      // 直播行不进点播站表（B6：Hope 直播标记此前无人消费，
      // contentType 被吞成 video 混进影视/短剧；现登记成
      // live，contentType 枚举无 live 会落 mixed，必须按
      // extra 原值硬排除。直播区只认随包内置 29 源定版）。
      if (entry.extra['contentType'] == 'live' || entry.extra['live'] == true) {
        continue;
      }
      // 音乐全删（2026-12-18 用户报又添加回来）：music 站不进
      // 点播/短剧站表，存量登记只作哨兵不露脸。
      if (entry.contentType == ContentType.music) continue;
      if (types != null && !types.contains(entry.contentType)) continue;
      if (entry.kind != SourceKind.customMaccms &&
          entry.kind != SourceKind.pyImport &&
          entry.kind != SourceKind.jarImport &&
          entry.kind != SourceKind.jsImport &&
          entry.kind != SourceKind.xbpqImport &&
          entry.kind != SourceKind.idjPlugin &&
          entry.kind != SourceKind.hopePlugin &&
          entry.kind != SourceKind.legadoImport) {
        continue;
      }
      // 种子/内置 jar 行若已有裸站行代表（seedId 或 jar key 归一化后
      // 与 dramaSites 里的裸 id 相同），不重复列出：短剧区药丸里一个站
      // 只出现一次，点裸行走 backingEntryForDramaSite 取客户端。
      // 裸行被用户关掉（非卸载）时对应条目不跟着藏；卸载的平行行
      // 已在上面按墓碑过滤掉。
      // 插件区行与内置同站各列各的，不被裸行去重吞掉。
      final isPluginRow =
          entry.extra['siteZone'] == 'plugin' || entry.id.startsWith('plugin:');
      final seedId = entry.extra['seedId'] as String?;
      if (!isPluginRow &&
          seedId != null &&
          seedId.isNotEmpty &&
          listedBareIds.contains(seedId)) {
        continue;
      }
      // 站点库行不带 seedId、带 sqlCanon：同站裸行已列出时
      // seed_/jar: 平行行不重复露脸（2026-12-15 短剧站表
      // 同名站出现两遍定根）。
      final sqlCanon = entry.extra['sqlCanon'] as String?;
      if (!isPluginRow &&
          sqlCanon != null &&
          sqlCanon.isNotEmpty &&
          listedBareIds.contains(sqlCanon)) {
        continue;
      }
      if (!isPluginRow &&
          entry.kind == SourceKind.jarImport &&
          entry.id.startsWith('jar:') &&
          listedBareIds.contains(
            adultJarKeyToCoreId(entry.id.split(':').last),
          )) {
        continue;
      }
      if (listedBareIds.contains(entry.id)) continue;
      sites.add(
        DramaSite(entry.id, entry.name, [const DramaSiteCategory('all', '全部')]),
      );
    }
    return sites;
  }

  /// 短剧区站表：只留短剧站，影视站不进。
  ///
  /// 在 [visibleDramaSites] 之上按短剧判据过滤：裸 id 在短剧集里
  /// 或名字带「短剧」的才留；种子/jar 行先归一化成裸 id 再判
  /// （`seed_yaguo`→`yaguo`、`jar:zakatv:ZakaHddj`→`hddj`）。
  /// [visibleDramaSites] 本身不动：站源搜索要搜全部站。
  /// [adultEnabled] 缺省读 18 开关：没开 18 成人短剧站不进
  /// 短剧站表（B7：此前站表不分成人，切站弹窗只靠站名关键
  /// 词过滤，isAdult 标记站名不带关键词就漏，当前选中成人
  /// 站时内容也照常出）。成人判据认登记行 isAdult/adult
  /// 标记与 🔞 站名。Hope 短剧标记 extra['shortDrama']
  /// 在这里消费（B6：名字不带「短剧」的 Hope 短剧站此前
  /// 进不了短剧区、反混影视区）。
  List<DramaSite> visibleShortDramaSites({
    Set<ContentType>? types,
    bool? adultEnabled,
  }) {
    final gateOn = adultEnabled ?? MidnightGate.activated.value;
    final out = <DramaSite>[];
    for (final site in visibleDramaSites(types: types)) {
      final bareId = adultSiteIdForUnifiedId(site.id);
      final row = customById(site.id);
      final isShort =
          isShortDramaSite(bareId, site.name) ||
          row?.extra['shortDrama'] == true;
      if (!isShort) continue;
      if (!gateOn &&
          (site.name.trimLeft().startsWith('🔞') ||
              row?.extra['isAdult'] == true ||
              row?.extra['adult'] == true)) {
        continue;
      }
      out.add(site);
    }
    return out;
  }

  /// 内置站条目（站源管理用）：含**已卸载**的模块——卸载后行不能消失，
  /// 否则用户没有地方把它装回来。已卸载的行 `enabled == false`，
  /// 打开开关即安装。
  List<SourceEntry> builtinEntries() {
    final listedIds = {for (final site in dramaSites) site.id};
    return [
      for (final site in dramaSites)
        SourceEntry(
          id: site.id,
          name: site.name,
          kind: SourceKind.builtinDrama,
          enabled: isBuiltinEnabled(site.id),
        ),
      // 已卸载段遍历随包快照（bundled），不遍历已装表——旧写法遍历
      // 已装表再判 isUninstalled 恒为空，卸掉的站在站源管理里没行
      // 可装回。
      for (final module in BuiltinSiteModules.bundled)
        if (!listedIds.contains(module.id) &&
            BuiltinCoreMode.allowsBundledModule(module.id))
          SourceEntry(
            id: module.id,
            name: module.name,
            kind: SourceKind.builtinDrama,
            enabled: BuiltinSiteModules.contains(module.id),
          ),
    ];
  }

  SourceEntry? customById(String id) {
    for (final entry in _custom) {
      if (entry.id == id) return entry;
    }
    // 网盘站只存内存列表，名字/类型解析也要认它（网格卡片种类、
    // 详情页站名都走这个口）。
    for (final entry in _cloudEntries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  static String customIdForUrl(String url) {
    var hash = 0;
    for (final code in url.codeUnits) {
      hash = ((hash << 5) - hash + code) & 0x7fffffff;
    }
    return 'custom_$hash';
  }

  static String _sanitizeFileBase(String raw) {
    final cleaned = raw
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_]+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return cleaned.isEmpty ? 'site' : cleaned;
  }

  static int _importSequence = 0;

  /// 导入站 id：毫秒时间戳后跟进程内自增序号。批量导入同毫秒内连调
  /// 多次会撞 id（原来只有毫秒时间戳），同毫秒也不重；沿用 import_
  /// 前缀，不动既有 id 形态。
  String _nextImportId([String? suffix]) {
    final base =
        'import_${DateTime.now().millisecondsSinceEpoch}_${++_importSequence}';
    return suffix == null ? base : '${base}_$suffix';
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  Future<SourceEntry> addCustomMaccms(
    String name,
    String baseUrl, {
    ContentType contentType = ContentType.mixed,
  }) async {
    await load();
    final trimmed = baseUrl.trim();
    if (!trimmed.toLowerCase().startsWith('http')) {
      throw StateError('MacCMS 地址需要以 http 开头');
    }
    final normalized = trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
    final entry = SourceEntry(
      id: customIdForUrl(normalized),
      name: name.trim().isEmpty ? normalized : name.trim(),
      kind: SourceKind.customMaccms,
      address: normalized,
      extra: {'contentType': contentType.key},
    );
    _custom = [
      for (final existing in _custom)
        if (existing.id != entry.id) existing,
      entry,
    ];
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(entry.id);
    return entry;
  }

  Future<SourceEntry> addRemoteJson(String name, String url) async {
    await load();
    final trimmed = url.trim();
    if (!trimmed.toLowerCase().startsWith('http')) {
      throw StateError('远程 JSON 地址需要以 http 开头');
    }
    final response = await http
        .get(Uri.parse(trimmed))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw StateError('远程 JSON 拉取失败：HTTP ${response.statusCode}');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw StateError('远程 JSON 不是有效的 JSON');
    }
    final parsed = parseTvboxConfig(decoded);
    if (parsed.sites.isEmpty) {
      throw StateError('远程配置里没有可展开的站点');
    }
    return _expandTvboxConfig(
      configId: customIdForUrl(trimmed),
      displayName: name.trim().isEmpty ? trimmed : name.trim(),
      address: trimmed,
      parsed: parsed,
      originDetail: '来自远程配置',
    );
  }

  /// 本地 TVBox 配置 JSON 文件版：与 addRemoteJson 共用同一套按站展开
  /// 循环（见 [_expandTvboxConfig]），只差来源是文件内容不是 URL 拉取。
  /// 文件名定配置号：同名文件重导会替换上一次展开的子站，不重复建站。
  Future<SourceEntry> addLocalTvboxConfig(
    String jsonText, {
    String? fileName,
  }) async {
    await load();
    final dynamic decoded;
    try {
      decoded = jsonDecode(jsonText.trim());
    } on FormatException {
      throw StateError('本地配置不是有效的 JSON');
    }
    final parsed = parseTvboxConfig(decoded);
    if (parsed.sites.isEmpty) {
      throw StateError('本地配置里没有可展开的站点');
    }
    final rawBase = (fileName ?? 'tvbox').split('/').last.split('\\').last;
    final stem = rawBase.contains('.')
        ? rawBase.substring(0, rawBase.lastIndexOf('.'))
        : rawBase;
    final slug = _sanitizeFileBase(stem);
    final display = fileName?.trim() ?? '';
    return _expandTvboxConfig(
      configId: 'localtvbox_$slug',
      displayName: display.isEmpty ? '本地 TVBox 配置' : display,
      address: display,
      parsed: parsed,
      originDetail: '来自本地 JSON 配置',
    );
  }

  /// TVBox 配置按站展开（远程与本地共用）：先清掉同一配置号的上一次
  /// 展开，再按 xbpq/jar/api/py 四种逐站展开；单个子站失败只记进
  /// skipped、不掀整批；全部展开失败才抛错。
  Future<SourceEntry> _expandTvboxConfig({
    required String configId,
    required String displayName,
    required String address,
    required TvboxConfigParse parsed,
    required String originDetail,
  }) async {
    final skipped = [...parsed.skipped];
    _custom = [
      for (final existing in _custom)
        if (existing.extra['remoteConfigId'] != configId &&
            existing.id != configId)
          existing,
    ];
    final usedIds = <String>{};
    String childId(String slug) {
      var id = '${configId}_$slug';
      var suffix = 2;
      while (usedIds.contains(id)) {
        id = '${configId}_${slug}_$suffix';
        suffix++;
      }
      usedIds.add(id);
      return id;
    }

    final children = <SourceEntry>[];
    for (final site in parsed.sites) {
      switch (site.kind) {
        case TvboxSiteKind.xbpq:
          try {
            var ruleText = site.ext.trim();
            if (ruleText.toLowerCase().startsWith('http')) {
              final ruleResponse = await http
                  .get(Uri.parse(ruleText))
                  .timeout(const Duration(seconds: 20));
              if (ruleResponse.statusCode != 200) {
                throw StateError('HTTP ${ruleResponse.statusCode}');
              }
              ruleText = utf8.decode(
                ruleResponse.bodyBytes,
                allowMalformed: true,
              );
            }
            final decoded = jsonDecode(ruleText);
            if (decoded is! Map<String, dynamic>) {
              throw StateError('规则不是 JSON 对象');
            }
            final rule = XbpqRule(decoded);
            if (rule.base.isEmpty && rule.cateUrl.isEmpty) {
              throw StateError('规则缺少主页地址与分类地址');
            }
            final id = childId(site.key);
            final directory = await getApplicationSupportDirectory();
            final dir = Directory('${directory.path}/imported_xbpq');
            if (!await dir.exists()) await dir.create(recursive: true);
            final file = File('${dir.path}/$id.json');
            await file.writeAsString(ruleText);
            children.add(
              SourceEntry(
                id: id,
                name: site.name,
                kind: SourceKind.xbpqImport,
                address: '$id.json',
                detail: originDetail,
                extra: {
                  'path': file.path,
                  'remoteConfigId': configId,
                  'contentType': 'video',
                },
              ),
            );
          } catch (error) {
            skipped.add('${site.name}：XBPQ 规则无效（$error），已跳过');
          }
        case TvboxSiteKind.jar:
          children.add(
            SourceEntry(
              id: childId(site.key),
              name: site.name,
              kind: SourceKind.jarImport,
              address: site.jarUrl,
              detail: originDetail,
              extra: {
                'configId': configId,
                'className': site.className,
                'jarUrl': site.jarUrl,
                'md5': site.md5,
                'ext': site.ext,
                'remoteConfigId': configId,
                'contentType': 'video',
              },
            ),
          );
        case TvboxSiteKind.api:
          children.add(
            SourceEntry(
              id: childId(site.key),
              name: site.name,
              kind: SourceKind.customMaccms,
              address: site.apiUrl,
              detail: '$originDetail · 接口地址已转站首页抓取',
              extra: {'remoteConfigId': configId, 'contentType': 'video'},
            ),
          );
        case TvboxSiteKind.py:
          try {
            final pyResponse = await http
                .get(Uri.parse(site.apiUrl))
                .timeout(const Duration(seconds: 20));
            if (pyResponse.statusCode != 200) {
              throw StateError('HTTP ${pyResponse.statusCode}');
            }
            final id = childId(site.key);
            final directory = await getApplicationSupportDirectory();
            final dir = Directory('${directory.path}/imported_py');
            if (!await dir.exists()) await dir.create(recursive: true);
            final file = File('${dir.path}/$id.py');
            await file.writeAsString(pyResponse.body);
            children.add(
              SourceEntry(
                id: id,
                name: site.name,
                kind: SourceKind.pyImport,
                address: site.apiUrl,
                detail: originDetail,
                extra: {
                  'path': file.path,
                  'ext': site.ext,
                  'remoteConfigId': configId,
                  'contentType': 'video',
                },
              ),
            );
          } catch (error) {
            skipped.add('${site.name}：py 下载失败（$error），已跳过');
          }
      }
    }
    if (children.isEmpty) {
      throw StateError('配置里的站点全部展开失败');
    }
    final entry = SourceEntry(
      id: configId,
      name: displayName,
      kind: SourceKind.remoteJson,
      address: address,
      detail:
          '已展开 ${children.length} 个站'
          '${skipped.isEmpty ? '' : '，跳过 ${skipped.length} 个'}',
    );
    _custom = [..._custom, entry, ...children];
    await _persist();
    for (final child in children) {
      _triggerCategoryExtraction(child.id);
    }
    return entry;
  }

  Future<SourceEntry> addJsImport(
    String name,
    String source, {
    ContentType contentType = ContentType.mixed,

    /// 导入入口所在区：源码类型明确按实际类型分流，判不出
    /// 才落入口区（contentType 显式指定时以显式为准）。
    ContentType? importZone,
    String siteKey = '',
    JsSpiderForm? form,
    String interfaceUrl = '',
    String md5 = '',

    /// 市场源包登记带 pluginId（源检测自动删对账，py 同口径；
    /// 此前 js 行不带，自动删对不上账）。
    Map<String, dynamic> extra = const {},

    /// _lib/worker 依赖文件（文件名→源码）：随源落盘到
    /// imported_js/<id>_lib/，运行时注入模块注册表解析
    /// 相对 import 与 ctx.lib（央视频 worker 同路）。
    Map<String, String> libFiles = const {},
  }) async {
    await load();
    final text = source.trim();
    if (text.isEmpty) {
      throw StateError('蜘蛛源码不能为空');
    }
    final analyzed = form == null ? analyzeJsSpider(text) : null;
    final effectiveForm = form ?? analyzed!.form;
    final id = _nextImportId();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_js');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/$id.js');
    await file.writeAsString(text);
    var libDirPath = '';
    if (libFiles.isNotEmpty) {
      final libDir = Directory('${dir.path}/${id}_lib');
      await libDir.create(recursive: true);
      for (final e in libFiles.entries) {
        final base = e.key.split('/').last;
        if (base.isEmpty || base.contains('..')) continue;
        await File('${libDir.path}/$base').writeAsString(e.value);
      }
      libDirPath = libDir.path;
    }
    final label = switch (effectiveForm) {
      JsSpiderForm.catvodServer => '路由型 js 接口',
      JsSpiderForm.xptv => 'XPTV 单站蜘蛛',
      JsSpiderForm.dr3 => 'dr3 JS 源',
      JsSpiderForm.classic => 'JS 蜘蛛',
      JsSpiderForm.websiteBundle => '网页应用包',
      JsSpiderForm.shunAudio => '听书插件包',
      JsSpiderForm.drRule => 'dr2/ds 规则源',
      JsSpiderForm.catRule => 'cat 形态源',
      JsSpiderForm.unknown => 'JS 源码',
    };
    var detail = '$label · 已导入';
    final note = analyzed?.runtimeNote ?? '';
    if (note.isNotEmpty) {
      detail = '$label · 已导入，$note';
    }
    final status = await JsBridge.status();
    if (!status.available) {
      detail = '$detail（当前安装包无 JS 桥，暂不可播放）';
    }
    // dr3 源自报站名优先于空名/文件名：上传文件名常是乱码串，
    // 且短剧分区判定靠站名含「短剧」，拿文件名登记就进错区。
    final dr3Title =
        effectiveForm == JsSpiderForm.dr3 ||
            effectiveForm == JsSpiderForm.drRule
        ? (analyzed?.title ?? extractDr3SpiderTitle(text))
        : '';
    final trimmedName = name.trim();
    final entryName =
        (trimmedName.isEmpty || trimmedName.toLowerCase().endsWith('.js')) &&
            dr3Title.isNotEmpty
        ? dr3Title
        : (trimmedName.isEmpty ? '$id.js' : trimmedName);
    final entry = SourceEntry(
      id: id,
      name: entryName,
      kind: SourceKind.jsImport,
      address: '$id.js',
      detail: detail,
      extra: {
        'path': file.path,
        'contentType':
            (contentType != ContentType.mixed
                    ? contentType
                    : resolveImportContentType(
                        detected: detectPyContentType(text),
                        importZone: importZone,
                      ))
                .key,
        if (importZone != null) 'importZone': importZone.key,
        'jsForm': effectiveForm.name,
        'siteKey': siteKey,
        if (libDirPath.isNotEmpty) 'libDir': libDirPath,
        ...extra,
        if (interfaceUrl.isNotEmpty) 'interfaceUrl': interfaceUrl,
        if (md5.isNotEmpty) 'md5': md5,
      },
    );
    _custom = [..._custom, entry];
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(entry.id);
    return entry;
  }

  /// vpm 引擎模块 registerSource 登记真进站源列表
  /// （dr引擎/猫源引擎，2026-12-24 审计：此前只记日志存
  /// map 无消费端）。同 moduleId+api 重复注册覆盖旧行；
  /// 打开走 JsSiteContentClient 的 vpmEngine 分支经宿主
  /// engineCall 调模块 CrawlerEngine.create 的 Spider。
  Future<SourceEntry> addVpmEngineSource({
    required String moduleId,
    required String instanceId,
    required String name,
    required String api,
    String extension = '',
  }) async {
    await load();
    SourceEntry? existing;
    for (final entry in _custom) {
      if (entry.extra['vpmEngineModuleId'] == moduleId &&
          entry.extra['vpmEngineApi'] == api) {
        existing = entry;
        break;
      }
    }
    final id = existing?.id ?? _nextImportId();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_js');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/$id.js');
    if (!await file.exists()) {
      await file.writeAsString('// vpm engine source $moduleId $api');
    }
    final entry = SourceEntry(
      id: id,
      name: name.trim().isEmpty ? api : name.trim(),
      kind: SourceKind.jsImport,
      address: '$id.js',
      detail: '引擎模块源 · 已登记',
      enabled: existing?.enabled ?? true,
      extra: {
        'path': file.path,
        'contentType': ContentType.video.key,
        'jsForm': JsSpiderForm.classic.name,
        'siteKey': instanceId,
        'vpmEngineModuleId': moduleId,
        'vpmEngineApi': api,
        'ext': extension,
        'pluginId': moduleId,
      },
    );
    _custom = [
      for (final old in _custom)
        if (old.id != id) old,
      entry,
    ];
    _registerCustomSites();
    await _persist();
    return entry;
  }

  /// vpm 引擎 removeSource：按 moduleId+instanceId/api 摘行。
  Future<void> removeVpmEngineSource(String moduleId, String instanceId) async {
    await load();
    final removed = <String>[];
    _custom = [
      for (final entry in _custom)
        if (entry.extra['vpmEngineModuleId'] == moduleId &&
            (entry.extra['siteKey'] == instanceId ||
                entry.extra['vpmEngineApi'] == instanceId))
          () {
            removed.add(entry.id);
            return null;
          }()
        else
          entry,
    ].whereType<SourceEntry>().toList();
    if (removed.isEmpty) return;
    _registerCustomSites();
    await _persist();
  }

  /// 市场单站行身份（B8）：extra 带 pluginId+marketStationId
  /// 的行重装/更新时就地替换旧行（沿用旧 id 与启用状态），
  /// 不再每次重装都新登记一条、站表越装越多重复站。
  SourceEntry? _marketRowToReplace(
    SourceKind kind,
    Map<String, dynamic> extra,
  ) {
    final pluginId = extra['pluginId'];
    final stationId = extra['marketStationId'];
    if (pluginId is! String ||
        pluginId.isEmpty ||
        stationId is! String ||
        stationId.isEmpty) {
      return null;
    }
    for (final entry in _custom) {
      if (entry.kind == kind &&
          entry.extra['pluginId'] == pluginId &&
          entry.extra['marketStationId'] == stationId) {
        return entry;
      }
    }
    return null;
  }

  Future<SourceEntry> addPyImport(
    String name,
    String source, {
    ContentType contentType = ContentType.mixed,

    /// 导入入口所在区：源码类型明确（小说 py 在影视区导入）
    /// 按实际类型自动分流，判不出才落入口区。contentType
    /// 显式指定（手动选型/市场分区/书源入口兜底）时以显式
    /// 为准、不走分流。
    ContentType? importZone,
    String? fileBaseName,
    bool oneClick = false,
    String? downloadPath,
    Map<String, dynamic> extra = const {},
  }) async {
    await load();
    final text = source.trim();
    if (text.isEmpty) {
      throw StateError('蜘蛛源码不能为空');
    }
    final replacing = _marketRowToReplace(SourceKind.pyImport, extra);
    final id = replacing?.id ?? _nextImportId();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_py');
    if (!await dir.exists()) await dir.create(recursive: true);
    var base = _sanitizeFileBase(fileBaseName ?? id);
    var fileName = '$base.py';
    var counter = 2;
    while (await File('${dir.path}/$fileName').exists()) {
      fileName = '${base}_$counter.py';
      counter++;
    }
    final file = File('${dir.path}/$fileName');
    await file.writeAsString(text);
    final effectiveType = contentType == ContentType.mixed
        ? resolveImportContentType(
            detected: detectPyContentType(text),
            importZone: importZone,
          )
        : contentType;
    var detail = 'Python 蜘蛛 · 已导入';
    final validation = await PyBridge.validate(text);
    if (validation == null) {
      detail = 'Python 蜘蛛 · 已导入，当前安装包无 Python 桥，暂不可播放';
    } else if (!validation.ok) {
      detail = 'Python 蜘蛛 · 校验未通过：${validation.error}';
    }
    final entry = SourceEntry(
      id: id,
      name: name.trim().isEmpty ? fileName : name.trim(),
      kind: SourceKind.pyImport,
      address: fileName,
      detail: detail,
      enabled: replacing?.enabled ?? true,
      extra: {
        'path': file.path,
        'ext': '',
        'contentType': effectiveType.key,
        if (importZone != null) 'importZone': importZone.key,
        if (contentType == ContentType.mixed) 'typeDetected': true,
        'typeDetectVersion': pyTypeDetectVersion,
        if (oneClick) 'oneClick': true,
        'downloadPath': ?downloadPath,
        'contentHash': sha256.convert(utf8.encode(text)).toString(),
        ...extra,
      },
    );
    _custom = [
      for (final old in _custom)
        if (old.id != id) old,
      entry,
    ];
    // 替换掉的旧 py 文件与新文件不同名时清掉，不留孤儿源码。
    final oldPath = replacing?.extra['path'];
    if (oldPath is String && oldPath.isNotEmpty && oldPath != file.path) {
      unawaited(_deleteQuietly(oldPath));
    }
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(entry.id);
    return entry;
  }

  /// 批量 py 导入（12.95 导入加速，用户报 901 个逐个导入太慢）。
  ///
  /// 旧链逐个文件走 [addPyImport] + 逐个删同名旧站：每文件一次
  /// 全表 JSON 落盘（登记表越导越大、O(n²)）、一次全站重注册、
  /// 一次分类提取联网（901 个站同时打分类接口）、删旧再落一次盘。
  /// 本方法整批只 load / 注册 / 落盘各一次；校验限并发并行；
  /// 同名同内容（sha256 比对）直接跳过不写文件不校验；同名新内容
  /// 就地替换旧站（站号沿用旧行，历史/收藏不断链）；分类不在导入
  /// 时逐个联网提取，首次打开该站时按既有口径现场提取。
  /// 单项失败不中断整批，结果与入参同序返回。
  Future<List<PyImportBatchOutcome>> addPyImportBatch(
    List<PyImportBatchItem> items, {
    void Function(int done, int total, String name)? onProgress,
    int validateConcurrency = 4,
  }) async {
    await load();
    final outcomes = List<PyImportBatchOutcome?>.filled(items.length, null);
    if (items.isEmpty) return const [];

    // 同名旧 py 站索引（同名多条时取最后一条为替换对象，其余
    // 同名旧行一并摘除，与旧链「同名先删后导」口径一致）。
    final existingByName = <String, SourceEntry>{};
    for (final entry in _custom) {
      if (entry.kind == SourceKind.pyImport) {
        existingByName[entry.name] = entry;
      }
    }

    // 第一遍（纯本地）：算哈希、判跳过、定替换对象。
    final pending = <int>[];
    final hashes = <int, String>{};
    final texts = <int, String>{};
    // 每项落位类型：源码明确类型自动分流，判不出落入口区
    // （item.contentType 是入口区，不是强制类型）。
    final effectiveTypes = <int, ContentType>{};
    var done = 0;
    void reportProgress(String name) {
      done++;
      onProgress?.call(done, items.length, name);
    }

    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final text = item.source.trim();
      if (text.isEmpty) {
        outcomes[i] = const PyImportBatchOutcome(error: '蜘蛛源码不能为空');
        reportProgress(item.name);
        continue;
      }
      texts[i] = text;
      effectiveTypes[i] = resolveImportContentType(
        detected: detectPyContentType(text),
        importZone: item.contentType,
      );
      final hash = sha256.convert(utf8.encode(text)).toString();
      hashes[i] = hash;
      final existing = existingByName[item.name];
      if (existing != null) {
        var unchanged = existing.extra['contentHash'] == hash;
        if (!unchanged && existing.extra['contentHash'] == null) {
          // 老登记行没存哈希：读旧文件比一次，相同就跳过并回填哈希。
          final path = existing.extra['path']?.toString() ?? '';
          if (path.isNotEmpty) {
            try {
              final oldText = (await File(path).readAsString()).trim();
              unchanged =
                  sha256.convert(utf8.encode(oldText)).toString() == hash;
            } catch (_) {}
          }
        }
        if (unchanged && existing.contentType == effectiveTypes[i]) {
          outcomes[i] = PyImportBatchOutcome(entry: existing, skipped: true);
          reportProgress(item.name);
          continue;
        }
      }
      pending.add(i);
    }

    // 第二遍：校验限并发并行（桥调用是主要耗时，串行 901 次最慢）。
    final validations = <int, PyValidation?>{};
    final validateErrors = <int, String>{};
    var cursor = 0;
    Future<void> validateWorker() async {
      while (true) {
        final at = cursor++;
        if (at >= pending.length) return;
        final i = pending[at];
        try {
          validations[i] = await PyBridge.validate(texts[i]!);
        } catch (e) {
          validateErrors[i] = e.toString();
        }
      }
    }

    final lanes = validateConcurrency < 1
        ? 1
        : (validateConcurrency > pending.length
              ? pending.length
              : validateConcurrency);
    if (lanes > 0) {
      await Future.wait([for (var i = 0; i < lanes; i++) validateWorker()]);
    }

    // 第三遍：写文件 + 组装登记行（内存里一次完成）。
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_py');
    if (!await dir.exists()) await dir.create(recursive: true);
    final usedFileNames = <String>{
      for (final entry in _custom)
        if (entry.kind == SourceKind.pyImport) entry.address,
    };
    try {
      await for (final entity in dir.list()) {
        if (entity is File) usedFileNames.add(entity.path.split('/').last);
      }
    } catch (_) {}

    final replacedIds = <String>{};
    final stalePaths = <String>[];
    final newEntries = <SourceEntry>[];
    // 本批内同名重复：后者覆盖前者，前者结果改记跳过。
    final pendingByName = <String, int>{};
    for (final i in pending) {
      final item = items[i];
      final earlier = pendingByName[item.name];
      if (earlier != null && outcomes[earlier] == null) {
        outcomes[earlier] = PyImportBatchOutcome(
          entry: existingByName[item.name],
          skipped: true,
        );
        reportProgress(items[earlier].name);
      }
      pendingByName[item.name] = i;
    }

    for (final i in pending) {
      if (outcomes[i] != null) continue;
      final item = items[i];
      final text = texts[i]!;
      try {
        if (validateErrors.containsKey(i)) {
          throw StateError(validateErrors[i]!);
        }
        final existing = existingByName[item.name];
        final String fileName;
        final String filePath;
        final existingPath = existing?.extra['path']?.toString() ?? '';
        if (existing != null && existingPath.isNotEmpty) {
          // 同名替换：覆写原文件、沿用站号，历史/收藏不断链。
          filePath = existingPath;
          fileName = existing.address;
        } else {
          var base = _sanitizeFileBase(item.fileBaseName ?? item.name);
          var candidate = '$base.py';
          var counter = 2;
          while (usedFileNames.contains(candidate)) {
            candidate = '${base}_$counter.py';
            counter++;
          }
          fileName = candidate;
          filePath = '${dir.path}/$fileName';
          usedFileNames.add(fileName);
        }
        await File(filePath).writeAsString(text);
        final validation = validations[i];
        var detail = 'Python 蜘蛛 · 已导入';
        if (validation == null) {
          detail = 'Python 蜘蛛 · 已导入，当前安装包无 Python 桥，暂不可播放';
        } else if (!validation.ok) {
          detail = 'Python 蜘蛛 · 校验未通过：${validation.error}';
        }
        final entry = SourceEntry(
          id: existing?.id ?? _nextImportId(),
          name: item.name,
          kind: SourceKind.pyImport,
          address: fileName,
          detail: detail,
          enabled: existing?.enabled ?? true,
          extra: {
            ...?existing?.extra,
            'path': filePath,
            'ext': '',
            'contentType': effectiveTypes[i]!.key,
            'typeDetected': true,
            'typeDetectVersion': pyTypeDetectVersion,
            if (item.contentType != null) 'importZone': item.contentType!.key,
            'contentHash': hashes[i],
          }..remove('typeManual'),
        );
        if (existing != null) {
          replacedIds.add(existing.id);
          // 同名其余旧行一并摘除（旧链口径），文件稍后清理。
          for (final old in _custom) {
            if (old.kind == SourceKind.pyImport &&
                old.name == item.name &&
                old.id != existing.id) {
              replacedIds.add(old.id);
              final oldPath = old.extra['path']?.toString() ?? '';
              if (oldPath.isNotEmpty && oldPath != filePath) {
                stalePaths.add(oldPath);
              }
            }
          }
        }
        newEntries.add(entry);
        outcomes[i] = PyImportBatchOutcome(entry: entry);
      } catch (e) {
        outcomes[i] = PyImportBatchOutcome(error: e.toString());
      }
      reportProgress(item.name);
    }

    // 跳过项回填哈希（老行没存哈希时），下次整批可直接跳过。
    var backfilled = false;
    final skippedIds = <String>{
      for (final outcome in outcomes)
        if (outcome != null && outcome.skipped && outcome.entry != null)
          outcome.entry!.id,
    };
    if (skippedIds.isNotEmpty) {
      _custom = [
        for (final entry in _custom)
          if (skippedIds.contains(entry.id) &&
              entry.extra['contentHash'] == null)
            () {
              backfilled = true;
              final index = items.indexWhere((item) => item.name == entry.name);
              return SourceEntry(
                id: entry.id,
                name: entry.name,
                kind: entry.kind,
                address: entry.address,
                detail: entry.detail,
                enabled: entry.enabled,
                extra: {
                  ...entry.extra,
                  if (index >= 0 && hashes[index] != null)
                    'contentHash': hashes[index],
                },
              );
            }()
          else
            entry,
      ];
    }

    if (newEntries.isNotEmpty || replacedIds.isNotEmpty || backfilled) {
      _custom = [
        for (final entry in _custom)
          if (!replacedIds.contains(entry.id)) entry,
        ...newEntries,
      ];
      _registerCustomSites();
      await _persist();
    }
    for (final path in stalePaths) {
      await PyBridge.dispose(path);
      await _deleteQuietly(path);
    }
    return [
      for (final outcome in outcomes)
        outcome ?? const PyImportBatchOutcome(error: '导入未完成'),
    ];
  }

  /// 换域名重生成用的就地更新：只改 py 站，不新建站。
  /// 先校验源码再覆写原文件：校验不过时原文件与登记一字不动；
  /// 校验过（或当前包无桥时）才覆写 extra['path'] 指向的文件，
  /// 并把新下载路径、模板代号、新域名记进 extra。
  /// 站号（entry.id）不变，故本地库里该站的新旧数据天然共用
  /// 同一个站身份（py 站按登记编号归一），不重复建站。
  Future<SourceEntry> updatePyImportContent({
    required String id,
    required String source,
    String? downloadPath,
    String? templateCode,
    String? siteOrigin,
  }) async {
    await load();
    final index = _custom.indexWhere((entry) => entry.id == id);
    if (index < 0) {
      throw StateError('找不到要更新的站点');
    }
    final old = _custom[index];
    if (old.kind != SourceKind.pyImport) {
      throw StateError('只有 py 站能就地更新');
    }
    final text = source.trim();
    if (text.isEmpty) {
      throw StateError('蜘蛛源码不能为空');
    }
    final path = old.extra['path'];
    if (path is! String || path.isEmpty) {
      throw StateError('该站没有已导入的 py 文件路径，无法就地更新');
    }
    var detail = 'Python 蜘蛛 · 已导入';
    final validation = await PyBridge.validate(text);
    if (validation == null) {
      detail = 'Python 蜘蛛 · 已导入，当前安装包无 Python 桥，暂不可播放';
    } else if (!validation.ok) {
      throw StateError('新源码校验未通过：${validation.error}，旧站未动');
    }
    await File(path).writeAsString(text);
    final extra = Map<String, Object?>.from(old.extra);
    final wasAuto = old.extra['typeDetected'] == true;
    if (old.contentType == ContentType.mixed || wasAuto) {
      final detected = detectPyContentType(text);
      if (detected != null) {
        extra['contentType'] = detected.key;
      }
      extra['typeDetected'] = true;
      extra['typeDetectVersion'] = pyTypeDetectVersion;
    }
    if (downloadPath != null) {
      extra['downloadPath'] = downloadPath;
    }
    if (templateCode != null) {
      extra['templateCode'] = templateCode;
    }
    if (siteOrigin != null) {
      extra['siteOrigin'] = siteOrigin;
    }
    final updated = SourceEntry(
      id: old.id,
      name: old.name,
      kind: old.kind,
      address: old.address,
      detail: detail,
      extra: extra,
    );
    _custom = [
      for (var i = 0; i < _custom.length; i++)
        if (i == index) updated else _custom[i],
    ];
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(id);
    return updated;
  }

  Future<SourceEntry> addJarImport(
    String name,
    String jarUrl,
    String className,
    String md5,
    String ext, {
    ContentType contentType = ContentType.mixed,
  }) async {
    await load();
    final url = jarUrl.trim();
    if (!url.toLowerCase().startsWith('http')) {
      throw StateError('jar 地址需要以 http 开头');
    }
    if (!JarBridge.supported) {
      throw StateError('jar 桥仅支持 Android，当前平台无法导入 jar 站点');
    }
    final configId = customIdForUrl(url);
    var resolvedClass = className.trim();
    if (resolvedClass.isEmpty) {
      final jarPath = await JarBridge.ensureJarPath(
        configId: configId,
        url: url,
        md5: md5.trim(),
      );
      final classes = await JarBridge.enumerate(jarPath);
      JarClassInfo? first;
      for (final candidate in classes) {
        if (candidate.instantiable) {
          first = candidate;
          break;
        }
      }
      if (first == null) {
        throw StateError('jar 里没有可实例化的 Spider 类，请手动填类名');
      }
      resolvedClass = first.className;
    }
    final id = _nextImportId();
    final entry = SourceEntry(
      id: id,
      name: name.trim().isEmpty ? resolvedClass.split('.').last : name.trim(),
      kind: SourceKind.jarImport,
      address: url,
      detail: 'Jar 蜘蛛 · $resolvedClass',
      extra: {
        'configId': configId,
        'className': resolvedClass,
        'jarUrl': url,
        'md5': md5.trim(),
        'ext': ext.trim(),
        'contentType': contentType.key,
      },
    );
    _custom = [..._custom, entry];
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(entry.id);
    return entry;
  }

  /// 本地 jar 文件登记（市场 FXPK jar 包分发用）：jar 已由调用
  /// 方落盘到 [jarPath]（包内载荷原样），登记成 jarImport 站行
  /// ——与 TVBox 配置的 jar 子行同形（configId/jarUrl/md5/ext/
  /// className），运行时 JarBridge.ensureJarPath 吃本地路径
  /// （内置 jar 同口径）。address 记 jarPath 本身：市场按
  /// 「address 含 pluginId」摘站卸载，jarPath 含包目录段即对齐。
  Future<SourceEntry> addJarImportFromFile(
    String name,
    String jarPath,
    String className,
    String md5,
    String ext, {
    required String configId,
    ContentType contentType = ContentType.mixed,
    Map<String, dynamic> extra = const {},
  }) async {
    await load();
    if (!JarBridge.supported) {
      throw StateError('jar 桥仅支持 Android，当前平台无法导入 jar 站点');
    }
    final resolvedClass = JarSiteSpec.classNameForApi(className.trim());
    final replacing = _marketRowToReplace(SourceKind.jarImport, extra);
    final id = replacing?.id ?? _nextImportId();
    final entry = SourceEntry(
      id: id,
      name: name.trim().isEmpty ? resolvedClass.split('.').last : name.trim(),
      kind: SourceKind.jarImport,
      address: jarPath,
      detail: 'Jar 蜘蛛 · $resolvedClass',
      enabled: replacing?.enabled ?? true,
      extra: {
        'configId': configId,
        'className': resolvedClass,
        'jarUrl': jarPath,
        'md5': md5.trim(),
        'ext': ext.trim(),
        'contentType': contentType.key,
        ...extra,
      },
    );
    _custom = [
      for (final old in _custom)
        if (old.id != id) old,
      entry,
    ];
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(entry.id);
    return entry;
  }

  Future<SourceEntry> addXbpqImport(
    String name,
    String ruleJson, {
    ContentType contentType = ContentType.mixed,

    /// 导入入口所在区：规则类型明确按实际类型分流，判不出
    /// 才落入口区（contentType 显式指定时以显式为准）。
    ContentType? importZone,
  }) async {
    await load();
    final text = ruleJson.trim();
    if (text.isEmpty) {
      throw StateError('XBPQ 规则 JSON 不能为空');
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw StateError('XBPQ 规则必须是单个 JSON 对象');
    }
    final rule = XbpqRule(decoded);
    if (rule.base.isEmpty && rule.cateUrl.isEmpty) {
      throw StateError('XBPQ 规则缺少主页地址与分类地址，无法使用');
    }
    final id = _nextImportId();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_xbpq');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/$id.json');
    await file.writeAsString(text);
    final entry = SourceEntry(
      id: id,
      name: name.trim().isEmpty ? '$id.json' : name.trim(),
      kind: SourceKind.xbpqImport,
      address: '$id.json',
      detail: 'XBPQ 规则 · 已导入',
      extra: {
        'path': file.path,
        'contentType':
            (contentType != ContentType.mixed
                    ? contentType
                    : resolveImportContentType(
                        detected: detectPyContentType(text),
                        importZone: importZone,
                      ))
                .key,
        if (importZone != null) 'importZone': importZone.key,
      },
    );
    _custom = [..._custom, entry];
    _registerCustomSites();
    await _persist();
    _triggerCategoryExtraction(entry.id);
    return entry;
  }

  /// 本地 HTML 站源：树里没有 HTML 解析器，也没有“本地文件当站首页”
  /// 的现成能力（WebView 只在 web_page_fetch 里离屏取远程页，从没
  /// 读过本地文件），所以最小可用版只做两件事：文件存进
  /// imported_html，登记一条本地网页条目，站源管理里点“打开”用
  /// 应用内浏览器看原文。不解析成站、不进影视区、不提供分类与播放。
  Future<SourceEntry> addHtmlImport(
    String name,
    String htmlText, {
    String? fileBaseName,
  }) async {
    await load();
    final text = htmlText.trim();
    if (text.isEmpty) {
      throw StateError('HTML 文件内容为空');
    }
    final id = _nextImportId();
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_html');
    if (!await dir.exists()) await dir.create(recursive: true);
    var base = _sanitizeFileBase(fileBaseName ?? id);
    var fileName = '$base.html';
    var counter = 2;
    while (await File('${dir.path}/$fileName').exists()) {
      fileName = '${base}_$counter.html';
      counter++;
    }
    final file = File('${dir.path}/$fileName');
    await file.writeAsString(text);
    final entry = SourceEntry(
      id: id,
      name: name.trim().isEmpty ? fileName : name.trim(),
      kind: SourceKind.htmlImport,
      address: fileName,
      detail: '本地网页 · 已保存，点“打开”在应用内查看',
      extra: {'path': file.path, 'contentType': 'mixed'},
    );
    _custom = [..._custom, entry];
    _registerCustomSites();
    await _persist();
    return entry;
  }

  Future<List<SourceEntry>> addLegadoImport(
    String jsonText, {
    ContentType contentType = ContentType.mixed,

    /// 导入入口所在区：书源类型明确按实际类型分流，判不出
    /// 才落入口区（contentType 显式指定时以显式为准）。
    ContentType? importZone,

    /// 批量导入（书源仓库第一页约 100 条）传 false：不逐条触发
    /// 分类提取，100 路齐发会拖死导入；分类打开该源时现场提取。
    bool extractCategories = true,
  }) async {
    await load();
    final decoded = jsonDecode(jsonText.trim());
    final raws = <Map<String, dynamic>>[];
    if (decoded is Map<String, dynamic>) {
      raws.add(decoded);
    } else if (decoded is List) {
      for (final item in decoded) {
        if (item is Map<String, dynamic>) raws.add(item);
      }
    } else {
      throw StateError('阅读书源 JSON 必须是对象或对象数组');
    }
    final entries = <SourceEntry>[];
    final directory = await getApplicationSupportDirectory();
    final dir = Directory('${directory.path}/imported_legado');
    if (!await dir.exists()) await dir.create(recursive: true);
    for (final raw in raws) {
      // native 书源（sourceFormat=native）：按 type 自动分流
      // 小说/漫画/听书，显式选型才覆盖；音乐源照删不登记。
      if (isNativeBookSource(raw)) {
        final name = '${raw['name']}';
        if (name.contains('音乐')) continue;
        final type = contentType == ContentType.mixed
            ? ContentTypeLabel.fromKey(nativeBookContentTypeKey(raw))
            : contentType;
        final id = _nextImportId('${entries.length}');
        final file = File('${dir.path}/$id.json');
        await file.writeAsString(jsonEncode(raw));
        entries.add(
          SourceEntry(
            id: id,
            name: name,
            kind: SourceKind.legadoImport,
            address: '${raw['url']}',
            detail: 'native书源 · 已导入',
            extra: {
              'path': file.path,
              'contentType': type.key,
              if (importZone != null) 'importZone': importZone.key,
              'nativeBook': true,
              'isAdult': nativeBookIsAdult(raw),
              'hasExplore': true,
            },
          ),
        );
        continue;
      }
      final source = LegadoSource(raw);
      if (source.name.isEmpty || source.url.isEmpty) continue;
      final type = contentType == ContentType.mixed
          ? contentTypeForLegadoSource(
              source,
              fallback: importZone == ContentType.mixed ? null : importZone,
            )
          : contentType;
      final id = _nextImportId('${entries.length}');
      final file = File('${dir.path}/$id.json');
      await file.writeAsString(jsonEncode(raw));
      entries.add(
        SourceEntry(
          id: id,
          name: source.name,
          kind: SourceKind.legadoImport,
          address: source.url,
          detail: '阅读书源 · 已导入',
          extra: {
            'path': file.path,
            'contentType': type.key,
            if (importZone != null) 'importZone': importZone.key,
            'legadoTypeVersion': legadoTypeDetectVersion,
            'hasExplore':
                source.enabledExplore && source.exploreUrl.trim().isNotEmpty,
          },
        ),
      );
    }
    if (entries.isEmpty) {
      throw StateError('没有可用的书源：每条须含书源名与书源地址');
    }
    _custom = [..._custom, ...entries];
    _registerCustomSites();
    await _persist();
    if (extractCategories) {
      for (final entry in entries) {
        _triggerCategoryExtraction(entry.id);
      }
    }
    return entries;
  }

  Future<List<SourceEntry>> addLegadoRemote(String url) async {
    final trimmed = url.trim();
    if (!trimmed.toLowerCase().startsWith('http')) {
      throw StateError('远程书源地址需要以 http 开头');
    }
    final response = await http
        .get(Uri.parse(trimmed))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode}');
    }
    return addLegadoImport(
      utf8.decode(response.bodyBytes, allowMalformed: true),
    );
  }

  /// py 书源导入（2026-12-20 用户问「阅读这边支持py书源吧」）：
  /// 与 JSON 书源同一入口。类型先按源码标记判（小说/漫画/听书），
  /// 判不出按小说兜底——用户从书源入口导的，不该落 mixed 进
  /// 影视区、阅读区又看不见。站名缺省从源码里找 name/title
  /// 字面量，再缺省「py书源」。
  Future<SourceEntry> addPyBookImport(
    String source, {
    String name = '',
    String? fileBaseName,
  }) async {
    final text = source.trim();
    if (!looksLikePySpiderSource(text)) {
      throw StateError('不是 py 书源源码（缺 class Spider 或协议方法）');
    }
    var siteName = name.trim();
    if (siteName.isEmpty) {
      final match = RegExp(
        r'''(?:name|title|siteName|bookSourceName)\s*=\s*["']([^"'\n]{1,40})["']''',
      ).firstMatch(text);
      siteName = match?.group(1)?.trim() ?? '';
    }
    if (siteName.isEmpty) siteName = 'py书源';
    return addPyImport(
      siteName,
      text,
      contentType: detectPyContentType(text) ?? ContentType.novel,
      fileBaseName: fileBaseName,
    );
  }

  /// 远程 .py 书源：拉源码后走 [addPyBookImport] 同口径登记。
  Future<SourceEntry> addPyBookRemote(String url) async {
    final trimmed = url.trim();
    if (!trimmed.toLowerCase().startsWith('http')) {
      throw StateError('远程 py 书源地址需要以 http 开头');
    }
    final response = await http
        .get(Uri.parse(trimmed))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode}');
    }
    final base = Uri.parse(trimmed).pathSegments.isEmpty
        ? ''
        : Uri.parse(trimmed).pathSegments.last.replaceAll(
            RegExp(r'\.py$', caseSensitive: false),
            '',
          );
    return addPyBookImport(
      utf8.decode(response.bodyBytes, allowMalformed: true),
      name: base,
      fileBaseName: base.isEmpty ? null : base,
    );
  }

  /// 听书插件包导入（2026-12-20 用户发 ShunSources/ebook 直链
  /// 问这种听书可以支持吗）：zip 整包按源逐个登记听书区，
  /// 同 siteKey 旧行先摘（同名 ZIP 更新插件包口径）；音乐组
  /// 源按音乐全删定版不登记。电子书朗读源同进听书区，
  /// 章节正文经 host.speak 映射 novel 载荷朗读。
  Future<List<SourceEntry>> addShunBundleImport(List<int> bytes) async {
    final bundle = parseShunBundle(bytes);
    if (bundle == null) {
      throw StateError('不是听书插件包（缺 manifest.json 或 registerSource 脚本）');
    }
    final sources = await enumerateShunSources(bundle.script);
    final usable = [
      for (final source in sources)
        if (source.group != '音乐' && !source.name.contains('音乐')) source,
    ];
    if (usable.isEmpty) {
      throw StateError('听书插件包里没有可登记的源');
    }
    await load();
    // 内置同源去重：已内置登记的 siteKey 手动导入不再重复
    // 登记（内置行常驻顶替），只登记内置没有的新源。
    final builtinKeys = {
      for (final entry in _custom)
        if (entry.extra['builtin'] == true &&
            entry.extra['jsForm'] == JsSpiderForm.shunAudio.name)
          entry.extra['siteKey'],
    };
    final fresh = [
      for (final source in usable)
        if (!builtinKeys.contains(source.id)) source,
    ];
    for (final source in fresh) {
      final stale = [
        for (final entry in _custom)
          if (entry.kind == SourceKind.jsImport &&
              entry.extra['builtin'] != true &&
              entry.extra['jsForm'] == JsSpiderForm.shunAudio.name &&
              entry.extra['siteKey'] == source.id)
            entry.id,
      ];
      for (final id in stale) {
        await removeCustom(id);
      }
    }
    final entries = <SourceEntry>[];
    for (final source in fresh) {
      entries.add(
        await addJsImport(
          source.name,
          bundle.script,
          contentType: ContentType.audio,
          siteKey: source.id,
          form: JsSpiderForm.shunAudio,
        ),
      );
    }
    return entries;
  }

  /// 远程听书插件包直链（.zip）：拉包后走 [addShunBundleImport]。
  Future<List<SourceEntry>> addShunBundleRemote(String url) async {
    final trimmed = url.trim();
    if (!trimmed.toLowerCase().startsWith('http')) {
      throw StateError('远程听书插件包地址需要以 http 开头');
    }
    final response = await http
        .get(Uri.parse(trimmed))
        .timeout(const Duration(seconds: 60));
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode}');
    }
    return addShunBundleImport(response.bodyBytes);
  }

  /// 插件站对账：按插件仓库的已装清单，把 _custom 里的 idjPlugin
  /// 行增/改/删并重新登记。装/卸/启停后由 IdjPluginStore 的
  /// onInstalledChanged 回调触发（main.dart 接线）；load 末尾也调
  /// 一次兜底。整体 fail-soft：仓库读失败不动现有行。
  /// 只登记能当站点用的类型：video / shortdrama（走 home/category/
  /// detail/play 全链）；comic（走 pages）与 live 本批未接内容链，
  /// 装得上、市场里可见，但不登记成假站。
  Future<void> syncIdjPluginSites() async {
    try {
      await load();
      final installed = await idjStore.listInstalled();
      final wanted = <String, SourceEntry>{};
      for (final plugin in installed) {
        if (plugin.damaged || !plugin.entry.enabled) continue;
        final manifest = plugin.manifest;
        if (manifest == null) continue;
        if (manifest.type != 'video' && manifest.type != 'shortdrama') {
          continue;
        }
        final siteKey = plugin.entry.siteKey;
        if (siteKey.isEmpty) continue;
        wanted[siteKey] = SourceEntry(
          id: siteKey,
          name: manifest.name,
          kind: SourceKind.idjPlugin,
          enabled: true,
          extra: {
            'pluginId': manifest.id,
            'contentType': 'video',
            'adult': manifest.adult,
            'isAdult': manifest.adult,
            'shortDrama': manifest.type == 'shortdrama',
            'pluginVersion': manifest.version,
          },
        );
      }
      final oldPlugins = <String, SourceEntry>{
        for (final entry in _custom)
          if (entry.kind == SourceKind.idjPlugin) entry.id: entry,
      };
      var changed = oldPlugins.length != wanted.length;
      if (!changed) {
        for (final item in wanted.entries) {
          final old = oldPlugins[item.key];
          if (old == null ||
              old.name != item.value.name ||
              old.extra['pluginId'] != item.value.extra['pluginId'] ||
              old.extra['adult'] != item.value.extra['adult'] ||
              old.extra['isAdult'] != item.value.extra['isAdult'] ||
              old.extra['shortDrama'] != item.value.extra['shortDrama'] ||
              old.extra['contentType'] != item.value.extra['contentType'] ||
              old.extra['pluginVersion'] != item.value.extra['pluginVersion']) {
            changed = true;
            break;
          }
        }
      }
      if (!changed) return;
      _custom = [
        for (final entry in _custom)
          if (entry.kind != SourceKind.idjPlugin) entry,
        ...wanted.values,
      ];
      _registerCustomSites();
      await _persist();
    } catch (_) {
      // 对账失败不打断启动与选站；下次装/卸/启停会再触发。
    }
  }

  /// WASM 书源插件站对账（12.93 融合接入，仿 syncIdjPluginSites
  /// wanted-map 模式）：已安装启用的 ZIP+WASM 插件登记成小说区
  /// 站点（contentType=novel），与原有书源并存；原有书源引擎/
  /// 规则解析一行不动。只登记声明了 discover/search 至少一项
  /// 的插件（能进列表才登记，不登记假站）；详情/目录/正文能力
  /// 缺失时点开诚实报错。装/卸/启停后由插件管理页与 load 尾
  /// 链触发。整体 fail-soft。
  Future<void> syncWasmPluginSites() async {
    try {
      await load();
      await PluginManager.instance.init();
      final wanted = <String, SourceEntry>{};
      for (final plugin in PluginManager.instance.plugins) {
        if (!plugin.enabled || plugin.isRevoked) continue;
        if (!plugin.capabilities.contains('discover') &&
            !plugin.capabilities.contains('search')) {
          continue;
        }
        final siteId = 'wasm_plugin:${plugin.id}';
        wanted[siteId] = SourceEntry(
          id: siteId,
          name: plugin.name,
          kind: SourceKind.wasmPlugin,
          enabled: true,
          extra: {
            'pluginId': plugin.id,
            'contentType': 'novel',
            'pluginVersion': plugin.version,
            'capabilities': plugin.capabilities,
          },
        );
      }
      final oldPlugins = <String, SourceEntry>{
        for (final entry in _custom)
          if (entry.kind == SourceKind.wasmPlugin) entry.id: entry,
      };
      var changed = oldPlugins.length != wanted.length;
      if (!changed) {
        for (final item in wanted.entries) {
          final old = oldPlugins[item.key];
          if (old == null ||
              old.name != item.value.name ||
              old.extra['pluginVersion'] != item.value.extra['pluginVersion']) {
            changed = true;
            break;
          }
        }
      }
      if (!changed) return;
      _custom = [
        for (final entry in _custom)
          if (entry.kind != SourceKind.wasmPlugin) entry,
        ...wanted.values,
      ];
      _registerCustomSites();
      await _persist();
    } catch (_) {
      // 对账失败不打断启动与选站；下次装/卸/启停会再触发。
    }
  }

  /// Hope 插件站对账（2026-12-15，仿 syncIdjPluginSites
  /// wanted-map 模式）：已装插件按 manifest 形态登记成站
  /// （影视/短剧/直播 video、小说 novel、漫画/图片 comic），
  /// 成人标记照 manifest；装/卸后由 HopePluginStore 的
  /// onInstalledChanged 回调触发（main.dart 接线），load 末尾
  /// 也调一次兜底。整体 fail-soft。
  Future<void> syncHopePluginSites() async {
    try {
      await load();
      final installed = await hopeStore.listInstalled();
      final wanted = <String, SourceEntry>{};
      for (final manifest in installed) {
        final siteId = 'hope_plugin:${manifest.id}';
        wanted[siteId] = SourceEntry(
          id: siteId,
          name: manifest.name,
          kind: SourceKind.hopePlugin,
          enabled: true,
          extra: {
            'pluginId': manifest.id,
            'contentType': manifest.contentType,
            'adult': manifest.adult,
            'isAdult': manifest.adult,
            'shortDrama': manifest.shortDrama,
            'live': manifest.live,
            'pluginVersion': manifest.version,
            'siteZone': 'plugin',
          },
        );
      }
      final oldPlugins = <String, SourceEntry>{
        for (final entry in _custom)
          if (entry.kind == SourceKind.hopePlugin) entry.id: entry,
      };
      var changed = oldPlugins.length != wanted.length;
      if (!changed) {
        for (final item in wanted.entries) {
          final old = oldPlugins[item.key];
          if (old == null ||
              old.name != item.value.name ||
              old.extra['pluginVersion'] != item.value.extra['pluginVersion'] ||
              old.extra['adult'] != item.value.extra['adult'] ||
              old.extra['isAdult'] != item.value.extra['isAdult'] ||
              old.extra['shortDrama'] != item.value.extra['shortDrama'] ||
              old.extra['live'] != item.value.extra['live'] ||
              old.extra['contentType'] != item.value.extra['contentType']) {
            changed = true;
            break;
          }
        }
      }
      if (!changed) return;
      _custom = [
        for (final entry in _custom)
          if (entry.kind != SourceKind.hopePlugin) entry,
        ...wanted.values,
      ];
      _registerCustomSites();
      await _persist();
    } catch (_) {
      // 对账失败不打断启动与选站；下次装/卸会再触发。
    }
  }

  Future<void>? _syncSqlFlight;

  /// 站点库对账（公开口）：并发调用共飞——冷启链、登记表
  /// load() 尾链、切站弹窗、导入任务四路都可能同时调到，只跑
  /// 一程，其余等同一程的结果（2026-11-29 复查：真机上多程
  /// 交错时，其中一程若在装载中途读到 imported=false，会把
  /// 已建好的 SQL 行按「未导入」全撤并落盘，桌面窗口窄测不出、
  /// 真机重装耗时秒级窗口宽）。load() 尾链调本体
  /// [_syncSqlSitesImpl]，不走此口（防自等死锁，见 load 内注）。
  Future<void> syncSqlSites() {
    final inFlight = _syncSqlFlight;
    if (inFlight != null) return inFlight;
    final flight = _syncSqlSitesImpl().whenComplete(() {
      _syncSqlFlight = null;
    });
    _syncSqlFlight = flight;
    return flight;
  }

  /// 站点库对账本体：仿 syncIdjPluginSites 的 wanted-map 模式，
  /// 只动 extra['sqlManaged'] == true 的行，用户自导站/插件站
  /// 不碰。已导入 → 按站点库 stations 建行
  /// （buildSqlSiteEntries）；未导入 → wanted 为空、SQL 行全撤
  /// （删库回名单态靠这条）——**例外（撤行护栏）**：未导入是
  /// 「盘上库还在、本程装载失败」且存量行非空时保留存量行、
  /// 不落盘清除（见本体注释）。整体 fail-soft：站点库服务读
  /// 失败不动现有行。load 末尾调一次；导入/删除站点库后由数
  /// 据库管理页再调。已存在行的 enabled（用户开关）按 id 保
  /// 留，不因对账复活。
  Future<void> _syncSqlSitesImpl() async {
    try {
      await load();
      // 双区对账（2026-12-15 用户令：内置区与站点安装区隔
      // 开）：随包库站登记内置区、插件库站登记插件区（id 带
      // plugin: 前缀），同站各注册各的。本程只对账实际装载到
      // 的区，另一区的存量行原样保留、不被本程撤掉或覆盖；
      // 两区都没装载（未导入）才全撤回名单态。
      final Map<String, List<SiteLibraryStation>> stationsByZone;
      final bool imported;
      final bool loadFailed;
      // 副槽是否已判定（B4）：已判定且某区不在本程站表里，
      // 该区存量行是幽灵（卸合集/同内容合集只登记一份），
      // 对账撤掉；未判定（ensure 还没跑）才保留另一区行。
      var secondaryDetermined = false;
      if (debugSqlStationsOverride != null ||
          debugSqlImportedOverride != null ||
          debugSqlBundledOverride != null ||
          debugSqlLoadFailedOverride != null) {
        final bundled = debugSqlBundledOverride ?? false;
        stationsByZone = {
          bundled ? 'builtin' : 'plugin': debugSqlStationsOverride ?? const [],
        };
        imported = debugSqlImportedOverride ?? false;
        loadFailed = debugSqlLoadFailedOverride ?? false;
      } else {
        final service = SiteLibraryService.instance;
        await service.load();
        imported = service.imported;
        secondaryDetermined = service.secondaryDetermined;
        // 主槽区认站表实际来源（B3/B4：origin 与站表同生
        // 共死，见 SiteLibraryService._adoptStations）：
        // bundled 归内置区，plugin/import 归导入区（内部
        // plugin 区标记，显示归导入区）。
        final primaryZone = service.libraryOrigin == 'bundled'
            ? 'builtin'
            : 'plugin';
        stationsByZone = {primaryZone: service.stations};
        if (service.secondaryStations.isNotEmpty &&
            service.secondaryOrigin.isNotEmpty) {
          stationsByZone[service.secondaryOrigin == 'plugin'
                  ? 'plugin'
                  : 'builtin'] =
              service.secondaryStations;
        }
        // 装载正在飞时读到的未导入是中途态（换名窗口/副槽未
        // 装），与装载失败同口径护栏：存量行保留不撤，等装载
        // 收尾那程对账再按真站表增减。
        loadFailed =
            !imported &&
            (service.loadFailedWithLibraryOnDisk || service.loadInFlight);
      }
      final wanted = <String, SourceEntry>{};
      final presentZones = <String>{};
      if (imported) {
        final oldById = {for (final entry in _custom) entry.id: entry};
        final builtEntries = <SourceEntry>[];
        for (final zoneEntry in stationsByZone.entries) {
          presentZones.add(zoneEntry.key);
          builtEntries.addAll(
            buildSqlSiteEntries(
              zoneEntry.value,
              bundled: zoneEntry.key == 'builtin',
              zone: zoneEntry.key,
            ).where((entry) {
              // 空壳模式：内置区影视/短剧行没装核心包或影视合
              // 集前不登记，听读照常；插件区是用户装的，不受
              // 空壳闸（装了就该在插件区出现）。
              if (zoneEntry.key == 'plugin') return true;
              final type = '${entry.extra['contentType'] ?? ''}'.trim();
              return BuiltinCoreMode.allowsLibraryContentType(
                type,
                filmUnlocked: _filmSitesUnlocked,
              );
            }),
          );
        }
        // 人工删除的站点库行不许对账复活（墓碑按带区 id 记，
        // 删插件行不连累内置同站，反之亦然）；本程装载到的区
        // 里已不存在的墓碑顺手清掉，另一区墓碑不动。
        if (_deletedSql.isNotEmpty) {
          final presentIds = {for (final entry in builtEntries) entry.id};
          final stale = [
            for (final id in _deletedSql)
              if (!presentIds.contains(id) &&
                  presentZones.contains(
                    id.startsWith('plugin:') ? 'plugin' : 'builtin',
                  ) &&
                  !BuiltinSiteModules.isUninstalled(
                    adultSiteIdForUnifiedId(id),
                  ))
                id,
          ];
          if (stale.isNotEmpty) {
            _deletedSql = {..._deletedSql}..removeAll(stale);
          }
        }
        for (final entry in builtEntries) {
          if (_deletedSql.contains(entry.id)) continue;
          // 已卸载内置模块的平行 sql 行不许对账重建；插件区行
          // 不受内置卸载连累（隔开）。
          if (siteZoneOfEntry(entry) == 'builtin' &&
              _isUninstalledBuiltinRow(entry)) {
            continue;
          }
          final old = oldById[entry.id];
          var merged = entry;
          final extracted = old?.extra['extractedCategories'];
          if (extracted != null) {
            merged = SourceEntry(
              id: entry.id,
              name: entry.name,
              kind: entry.kind,
              address: entry.address,
              detail: entry.detail,
              enabled: entry.enabled,
              extra: {...entry.extra, 'extractedCategories': extracted},
            );
          }
          wanted[entry.id] = old != null && !old.enabled
              ? merged.copyWith(enabled: false)
              : merged;
        }
      }
      final oldSql = <String, SourceEntry>{
        for (final entry in _custom)
          if (entry.extra['sqlManaged'] == true) entry.id: entry,
      };
      if (imported && wanted.isEmpty && oldSql.isNotEmpty) {
        // 空表护栏（2026-12-18 短剧全打不开定根）：imported
        // 为真但站表为空（装载半程/副槽失败）时 wanted 为
        // 空，此前无护栏把 sql 行整批撤掉落盘。真删库走
        // imported=false 路，不受影响。
        return;
      }
      if (!imported && loadFailed && oldSql.isNotEmpty) {
        // 撤行护栏：盘上库还在、只是本程装载失败——保留存量
        // 行原样，不许把一程失败放大成永久全空。
        return;
      }
      // 本程没装载到的区的存量行保留（隔开：插件库没装载的
      // 一程不许撤内置行，反之亦然）；与 wanted 同 id 的老行
      // 以 wanted 为准（老单槽插件行裸 id 与内置行撞 id 时
      // 摘老行，插件行按 plugin: 前缀重新登记）。
      final preserved = <SourceEntry>[
        for (final entry in oldSql.values)
          if (imported &&
              !secondaryDetermined &&
              !presentZones.contains(siteZoneOfEntry(entry)) &&
              !wanted.containsKey(entry.id))
            entry,
      ];
      final nextSql = <String, SourceEntry>{
        for (final entry in preserved) entry.id: entry,
        ...wanted,
      };
      var changed = oldSql.length != nextSql.length;
      if (!changed) {
        for (final item in nextSql.entries) {
          final old = oldSql[item.key];
          if (old == null ||
              old.name != item.value.name ||
              old.kind != item.value.kind ||
              old.address != item.value.address ||
              old.enabled != item.value.enabled ||
              !_sqlExtraEquals(old.extra, item.value.extra)) {
            changed = true;
            break;
          }
        }
      }
      if (!changed) return;
      _custom = [
        for (final entry in _custom)
          if (entry.extra['sqlManaged'] != true) entry,
        ...nextSql.values,
      ];
      _registerCustomSites();
      await _persist();
    } catch (e) {
      // 对账失败不打断启动与选站；下次导入/删库/启动会再触发。
      // 2026-11-29 复查补：失败必须可见——落盘一条中文记录，
      // 站源管理页顶部失败卡会展示，不再全吞无痕（三区全 0
      // 时至少能看到为什么）。
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '站点登记同步失败：${importFailureZh(e)}',
      );
    }
  }

  /// SQL 行对账的 extra 比较：只比 syncSqlSites 自己写的那批键，
  /// 分类提取后来补的 extractedCategories 不算变化（否则每次对账
  /// 都会把提取出的分类冲掉再重写）。
  static bool _sqlExtraEquals(Map<String, dynamic> a, Map<String, dynamic> b) {
    const keys = [
      'path',
      'ext',
      'extPath',
      'contentType',
      'builtin',
      'sqlManaged',
      'siteZone',
      'bundled',
      'sqlCanon',
      'hasExplore',
      'verifyNote',
      'configId',
      'className',
      'jarUrl',
      'md5',
    ];
    for (final key in keys) {
      if (a[key] != b[key]) return false;
    }
    return true;
  }

  /// 真卸载一个登记站（2026-12-16 用户报短剧区站点不能长按
  /// 卸载定根：短剧站多落扩展区，旧口径扩展区长按只提示去
  /// 插件管理、弹窗里卸不了）。指针型插件站（Hope/idj/WASM）
  /// 登记行只是指针，只摘行会被对账复活——必须卸插件本体再
  /// 对账摘行；其余形态走 [removeCustom]（删登记/文件/墓碑）。
  Future<void> uninstallSiteEntry(String id) async {
    await load();
    if (id.startsWith(hikerSiteIdPrefix)) {
      // 海阔规则不在登记表，真删规则仓库那条（重启不复活）。
      await uninstallHikerSite(id);
      return;
    }
    final row = customById(id);
    final pluginId = row?.extra['pluginId'] as String? ?? '';
    switch (row?.kind) {
      case SourceKind.hopePlugin:
        if (pluginId.isNotEmpty) await hopeStore.uninstall(pluginId);
        await syncHopePluginSites();
        // 对账没摘干净（pluginId 缺失等）时兜底摘行，不留野行。
        if (customById(id) != null) await removeCustom(id);
      case SourceKind.idjPlugin:
        if (pluginId.isNotEmpty) await idjStore.uninstall(pluginId);
        await syncIdjPluginSites();
        if (customById(id) != null) await removeCustom(id);
      case SourceKind.wasmPlugin:
        if (pluginId.isNotEmpty) {
          await PluginManager.instance.uninstall(pluginId);
        }
        await syncWasmPluginSites();
        if (customById(id) != null) await removeCustom(id);
      default:
        await removeCustom(id);
    }
  }

  Future<void> removeCustom(String id) async {
    // 常驻内置站（核心短剧+三站合一）长按删也摘不掉。
    if (BuiltinSiteModules.isResidentCoreSite(id)) return;
    await load();
    final removed = customById(id);
    _custom = [
      for (final entry in _custom)
        if (entry.id != id && entry.extra['remoteConfigId'] != id) entry,
    ];
    if (removed?.extra['builtin'] == true) {
      // 内置 jar 站删后记墓碑，下次补齐不再复活；下载文件夹原文件不在此处处理。
      _deletedBuiltin.add(id);
    }
    final removedSeedId = removed?.extra['seedId'];
    if (removedSeedId is String && removedSeedId.isNotEmpty) {
      // 内置导入站删后记种子墓碑，下次补齐不再复活。
      _deletedSeeds.add(removedSeedId);
    }
    if (removed?.extra['sqlManaged'] == true) {
      // 站点库行删后记墓碑，下次 syncSqlSites 对账不再复活。
      _deletedSql.add(id);
    }
    _registerCustomSites();
    await _persist();
    if (removed?.kind == SourceKind.pyImport) {
      final path = removed?.extra['path'] as String? ?? '';
      if (path.isNotEmpty) {
        await PyBridge.dispose(path);
        await _deleteQuietly(path);
      }
    }
    if (removed?.kind == SourceKind.htmlImport) {
      final path = removed?.extra['path'] as String? ?? '';
      if (path.isNotEmpty) {
        await _deleteQuietly(path);
      }
    }
    if (removed?.kind == SourceKind.jarImport) {
      unawaited(JarBridge.release(id));
    }
  }

  /// 批量删除登记表条目（2026-12-06 用户令：站点列表弹窗批量选择后
  /// 一键删除／卸载）。一次 load、一次落盘——几百条站点库行也不会卡
  /// 在逐条写盘上；清理口径与 [removeCustom] 逐条删完全一致（Python
  /// 站删本地脚本、本地网页删文件、jar 释放、内置/种子/站点库行记
  /// 墓碑）。返回真正删掉的条数。
  Future<int> removeCustomBatch(
    Iterable<String> ids, {
    bool deletePyFiles = true,
  }) async {
    final targets = {
      for (final id in ids)
        // 常驻内置站批量删也摘不掉（同 removeCustom 口径）。
        if (id.isNotEmpty && !BuiltinSiteModules.isResidentCoreSite(id)) id,
    };
    if (targets.isEmpty) return 0;
    await load();
    final removed = <SourceEntry>[];
    final kept = <SourceEntry>[];
    for (final entry in _custom) {
      final remoteId = entry.extra['remoteConfigId'];
      final hit =
          targets.contains(entry.id) ||
          (remoteId is String && targets.contains(remoteId));
      if (hit) {
        removed.add(entry);
      } else {
        kept.add(entry);
      }
    }
    if (removed.isEmpty) return 0;
    _custom = kept;
    final pyFiles = <String>[];
    final htmlFiles = <String>[];
    final jarIds = <String>[];
    for (final entry in removed) {
      if (entry.extra['builtin'] == true) _deletedBuiltin.add(entry.id);
      final seedId = entry.extra['seedId'];
      if (seedId is String && seedId.isNotEmpty) _deletedSeeds.add(seedId);
      if (entry.extra['sqlManaged'] == true) _deletedSql.add(entry.id);
      if (entry.kind == SourceKind.pyImport) {
        final path = entry.extra['path'] as String? ?? '';
        if (path.isNotEmpty) pyFiles.add(path);
      } else if (entry.kind == SourceKind.htmlImport) {
        final path = entry.extra['path'] as String? ?? '';
        if (path.isNotEmpty) htmlFiles.add(path);
      } else if (entry.kind == SourceKind.jarImport) {
        jarIds.add(entry.id);
      }
    }
    _registerCustomSites();
    await _persist();
    for (final path in pyFiles) {
      await PyBridge.dispose(path);
      // 检测清理路自己做路径校验后删文件（只删登记指向的 py
      // 本身），这里可关掉默认删防绕过校验。
      if (deletePyFiles) await _deleteQuietly(path);
    }
    for (final path in htmlFiles) {
      await _deleteQuietly(path);
    }
    for (final id in jarIds) {
      unawaited(JarBridge.release(id));
    }
    return removed.length;
  }

  Future<void> setCustomEnabled(String id, bool enabled) async {
    await load();
    _custom = [
      for (final entry in _custom)
        if (entry.id == id) entry.copyWith(enabled: enabled) else entry,
    ];
    await _persist();
  }

  Future<void> setCustomContentType(String id, ContentType type) async {
    await load();
    _custom = [
      for (final entry in _custom)
        if (entry.id == id)
          SourceEntry(
            id: entry.id,
            name: entry.name,
            kind: entry.kind,
            address: entry.address,
            detail: entry.detail,
            enabled: entry.enabled,
            // 手动改类型是显式选型：打当前判据版本戳，存量复检
            // 不许把用户手动纠正的类型又改回去。
            extra: {
              ...entry.extra,
              'contentType': type.key,
              'typeManual': true,
              'typeDetectVersion': pyTypeDetectVersion,
              'legadoTypeVersion': legadoTypeDetectVersion,
            }..remove('typeDetected'),
          )
        else
          entry,
    ];
    await _persist();
  }

  /// 归一键反查原站客户端：本地库播放现取地址时用。
  /// 先按登记条目（内置/采集/书源）的归一键匹配，再按内置剧站匹配；
  /// 找不到或原站不可用时回 null（播放保持旧报错）。
  Future<DramaSiteContentClient?> _liveClientForCanonicalKey(String key) async {
    await load();
    for (final entry in custom) {
      if (!entry.enabled) continue;
      final entryKey = canonicalSiteKey(
        siteId: entry.id,
        address: entry.address,
        addressIsSiteAddress: addressIsSiteAddressForKind(entry.kind.name),
      );
      if (entryKey == key) return clientFor(entry.id);
    }
    for (final site in allDramaSites) {
      if (canonicalSiteKey(siteId: site.id) != key) continue;
      if (!isBuiltinEnabled(site.id)) continue;
      final client = dramaSiteContentClient(site.id);
      if (client != null) return client;
    }
    return null;
  }

  /// 全树唯一的站点客户端出口（魔蚁同步批 A3 打点落点）：拿到
  /// 客户端后统一包一层 [SiteHealthTrackingClient]，详情 / 搜索 /
  /// 播放（取流）的最终成败在这里记一次。包装透明：返回值、异常、
  /// LocalProxyCapable 语义都原样透传。本类内部的递归调用也走这
  /// 个出口，一并打点。
  Future<DramaSiteContentClient?> clientFor(String siteId) async {
    final client = await _clientForRaw(siteId);
    if (client == null) return null;
    if (client is SiteHealthTrackingClient) return client;
    return SiteHealthTrackingClient(siteId: siteId, inner: client);
  }

  /// 站点库自愈装载的共飞程与上次尝试时刻：点站查不到登记行
  /// 时真跑一程 ensure+对账再查（2026-12-15 短剧区 95% 打
  /// 不开定根：旧逻辑只等「已在飞」那一程，启动那程一旦失败
  /// 或没跑，整场会话点任何种子/jar 站都是「该站源当前不可
  /// 用」，重试按钮也只是重复查同一张空表）。单飞共用、失败
  /// 后冷却 60 秒再试，搜索扇出几十路也只跑一程。
  Future<void>? _libraryHealFlight;
  DateTime? _libraryHealLastAttempt;

  Future<void> _healSiteLibrary() {
    final inFlight = _libraryHealFlight;
    if (inFlight != null) return inFlight;
    final last = _libraryHealLastAttempt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 60)) {
      return Future.value();
    }
    _libraryHealLastAttempt = DateTime.now();
    final flight = () async {
      try {
        await SiteLibraryService.instance.ensureLoadedForRead().timeout(
          const Duration(seconds: 120),
        );
        await syncSqlSites();
      } catch (_) {}
    }().whenComplete(() => _libraryHealFlight = null);
    _libraryHealFlight = flight;
    return flight;
  }

  Future<DramaSiteContentClient?> _clientForRaw(String siteId) async {
    if (isRssSiteId(siteId)) {
      // RSS 订阅站（内置预置 + 用户自加）：扩展区站点列表同路。
      final sub = await RssSubscriptionStore.instance.bySiteId(siteId);
      return sub == null ? null : RssSiteContentClient(sub);
    }
    if (siteId.startsWith(hikerSiteIdPrefix)) {
      // 海阔规则站（三期零回落）：任何形态的规则都适配成壳站点
      // 客户端，与普通站走同一条浏览/详情/搜索路；只有规则
      // 不存在才回 null。
      return haikuoClientForSiteId(siteId);
    }
    if (siteId.startsWith('cloud:')) {
      // 网盘当站：cloud:<网盘id> 走网盘内容客户端（与
      // dramaSiteContentClient 工厂同一条分支，两处解析一致）。
      return CloudDriveContentClient(
        providerId: siteId.substring('cloud:'.length),
      );
    }
    if (siteId.startsWith('localdb:')) {
      // 本地库入口按归一键读库：同一站点的多入口（内置、采集、
      // 书源）读同一批记录；localdb: 后已是归一键时直接透传
      // （搜索分组就是按记录的归一键建组的）。
      final raw = siteId.substring('localdb:'.length);
      await load();
      final custom = customById(raw);
      final dbSiteId = canonicalSiteKey(
        siteId: raw,
        address: custom?.address ?? '',
        addressIsSiteAddress:
            custom != null && addressIsSiteAddressForKind(custom.kind.name),
      );
      return LocalDbContentClient(
        dbSiteId: dbSiteId,
        dbSink: HiveM3uExportDb.instance,
        // 播放自动爬取：库里只有浏览存下的元数据、没有地址时，
        // 现取原站地址并回写进库。
        liveResolver: (videoId) async {
          final live = custom != null
              ? await clientFor(raw)
              : await _liveClientForCanonicalKey(dbSiteId);
          if (live == null) return null;
          try {
            final detail = await live.detail(videoId);
            if (detail.episodes.isEmpty) return null;
            return await live.playSource(detail.episodes.first);
          } catch (_) {
            return null;
          }
        },
      );
    }
    await load();
    var custom = customById(siteId);
    // 已知站判定：模块站/短剧名表/seed_/jar: 之外，插件区行
    // （plugin: 前缀剥掉同判）与裸 canon id（分类页/旧收藏直达，
    // 在随包 roster 名单里）也算已知——此前这两类查不到行直接
    // 回 null 不自愈（2026-12-15 全区检查）。
    final bareSiteId = siteId.startsWith('plugin:')
        ? siteId.substring('plugin:'.length)
        : siteId;
    var knownLibrarySite =
        BuiltinSiteModules.isKnownModule(siteId) ||
        dramaSiteNameOrNull(siteId) != null ||
        bareSiteId.startsWith('seed_') ||
        bareSiteId.startsWith('jar:');
    if (!knownLibrarySite &&
        custom == null &&
        !siteId.contains(':') &&
        dramaSiteContentClient(siteId) == null &&
        backingEntryForDramaSite(siteId) == null) {
      final roster = await SiteLibraryService.instance.bundledRosterStations();
      knownLibrarySite = roster.any(
        (station) => station.canonId == siteId || station.siteId == siteId,
      );
    }
    if (custom == null &&
        dramaSiteContentClient(siteId) == null &&
        backingEntryForDramaSite(siteId) == null &&
        knownLibrarySite) {
      // 已知站查不到登记行：站点库没装上/没对账。先等已在飞
      // 的装载程（冷启竞态，2026-11-30 口径），没有在飞或等
      // 完仍无行就自愈真跑一程 ensure+对账再查——启动那程
      // 失败不许整场会话永久不可用（2026-12-15 短剧区 95%
      // 打不开定根）。未知站不触发，搜索扇出不被拖进装载。
      final inFlight = SiteLibraryService.instance.inFlightReadLoad;
      if (inFlight != null) {
        try {
          await _waitForLibraryLoad(inFlight);
        } catch (_) {}
        if (SiteLibraryService.instance.imported) {
          await syncSqlSites();
          custom = customById(siteId);
        }
      }
      if (custom == null && backingEntryForDramaSite(siteId) == null) {
        await _healSiteLibrary();
        custom = customById(siteId);
      }
    }
    if (custom != null &&
        custom.enabled &&
        !_isShellStrippedRow(custom) &&
        !entryCanBuildClient(custom)) {
      // 直达行残缺（路径空/类名缺）：换同站平行好行，不直接
      // 回 null（种子行残缺时 jar 行兜底，反之亦然）。
      final canon = custom.extra['sqlCanon'];
      final bare = canon is String && canon.isNotEmpty
          ? canon
          : adultSiteIdForUnifiedId(siteId);
      final backing = backingEntryForDramaSite(bare);
      if (backing != null && backing.id != custom.id) {
        return clientFor(backing.id);
      }
      // 平行行也没有：自愈装载一程再查一次。
      await _healSiteLibrary();
      final healed = customById(siteId);
      if (healed != null && entryCanBuildClient(healed)) {
        custom = healed;
      } else {
        final healedBacking = backingEntryForDramaSite(bare);
        if (healedBacking != null && healedBacking.id != siteId) {
          return clientFor(healedBacking.id);
        }
      }
      // 残缺平行行不许挡住核心工厂站（2026-12-18 定根）：
      // 番茄/红果躺一条 path 为空的平行行就整站回 null。
      final factory = dramaSiteContentClient(siteId);
      if (factory != null) return factory;
    }
    if (custom != null) {
      if (!custom.enabled) return null;
      // 空壳模式摘除的内置平行行不可达（历史/收藏直达也拦）。
      if (_isShellStrippedRow(custom)) return null;
      if (custom.kind == SourceKind.customMaccms) {
        return MaccmsContentClient(siteId, custom.address);
      }
      if (custom.kind == SourceKind.pyImport) {
        final path = custom.extra['path'] as String? ?? '';
        if (path.isEmpty) return null;
        return PySiteContentClient(
          path,
          ext: custom.extra['ext'] as String? ?? '',
          siteKey: custom.id,
        );
      }
      if (custom.kind == SourceKind.jsImport) {
        final path = custom.extra['path'] as String? ?? '';
        if (path.isEmpty) return null;
        final file = File(path);
        if (!await file.exists()) return dramaSiteContentClient(siteId);
        final rawSiteKey = custom.extra['siteKey'] as String? ?? '';
        final rawForm = custom.extra['jsForm'] as String? ?? '';
        return JsSiteContentClient(
          await file.readAsString(),
          siteKey: rawSiteKey,
          form: JsSpiderForm.values.firstWhere(
            (value) => value.name == rawForm,
            orElse: () => JsSpiderForm.classic,
          ),
          // dr3 封面/播放列表代理靠登记 id 分发回本站；
          // ext 给 dr3 init(ctx, ext)。
          registryId: custom.id,
          ext: custom.extra['ext'] as String? ?? '',
          libDir: custom.extra['libDir'] as String? ?? '',
          vpmEngineModuleId: custom.extra['vpmEngineModuleId'] as String? ?? '',
          vpmEngineApi: custom.extra['vpmEngineApi'] as String? ?? '',
        );
      }
      if (custom.kind == SourceKind.legadoImport) {
        final path = custom.extra['path'] as String? ?? '';
        if (path.isEmpty) return null;
        final file = File(path);
        if (!await file.exists()) return dramaSiteContentClient(siteId);
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map<String, dynamic>) return null;
        if (custom.extra['nativeBook'] == true || isNativeBookSource(decoded)) {
          return NativeBookSourceClient(siteId, decoded);
        }
        return LegadoContentClient(siteId, LegadoSource(decoded));
      }
      if (custom.kind == SourceKind.xbpqImport) {
        final path = custom.extra['path'] as String? ?? '';
        if (path.isEmpty) return null;
        final file = File(path);
        if (!await file.exists()) return dramaSiteContentClient(siteId);
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map<String, dynamic>) return null;
        return XbpqContentClient(siteId, decoded);
      }
      if (custom.kind == SourceKind.idjPlugin) {
        final pluginId = custom.extra['pluginId'] as String? ?? '';
        if (pluginId.isEmpty) return null;
        return IdjSiteContentClient(pluginId: pluginId, store: idjStore);
      }
      if (custom.kind == SourceKind.hopePlugin) {
        final pluginId = custom.extra['pluginId'] as String? ?? '';
        if (pluginId.isEmpty) return null;
        return HopeContentClient(store: hopeStore, pluginId: pluginId);
      }
      if (custom.kind == SourceKind.wasmPlugin) {
        final pluginId = custom.extra['pluginId'] as String? ?? '';
        if (pluginId.isEmpty) return null;
        await PluginManager.instance.init();
        for (final plugin in PluginManager.instance.plugins) {
          if (plugin.id == pluginId && plugin.enabled && !plugin.isRevoked) {
            return PluginContentClient(plugin);
          }
        }
        return null;
      }
      if (custom.kind == SourceKind.jarImport) {
        final className = custom.extra['className'] as String? ?? '';
        var jarUrl = custom.extra['jarUrl'] as String? ?? '';
        final configId = custom.extra['configId'] as String? ?? '';
        if (className.isEmpty || jarUrl.isEmpty || configId.isEmpty) {
          return null;
        }
        if (jarUrl.startsWith('asset:')) {
          // 内置 jar 站：asset 不是文件路径，播放时现拷到应用目录再走本地路径。
          jarUrl = await JarBridge.resolveBuiltinJarAsset(
            assetPath: jarUrl.substring('asset:'.length),
            configId: configId,
            md5: custom.extra['md5'] as String? ?? '',
          );
        }
        var ext = custom.extra['ext'] as String? ?? '';
        final extPath = custom.extra['extPath'] as String? ?? '';
        if (ext.isEmpty && extPath.isNotEmpty) {
          // 站点库 jar 行的大 ext 只存文件路径，取数时现读该文件
          // 作 ext（替代原 youtubeConfig 现读 asset 的路）。
          try {
            ext = await File(extPath).readAsString();
          } catch (_) {}
        }
        if (custom.extra['youtubeConfig'] == true) {
          // YouTube 站的 ext 是 84KB 的 youtube3.json，使用时现取，不进登记表。
          try {
            ext = await HotAssets.loadString(youtubeConfigAsset);
          } catch (_) {}
        }
        return JarSiteContentClient(
          JarSiteSpec(
            siteId: custom.id,
            configId: configId,
            name: custom.name,
            className: className,
            jarUrl: jarUrl,
            jarMd5: custom.extra['md5'] as String? ?? '',
            ext: ext,
          ),
        );
      }
      return null;
    }
    if (!isBuiltinEnabled(siteId)) return null;
    // 工厂回落直通（激活门禁已摘除，见 hasDramaContentClient）。
    final dartClient = dramaSiteContentClient(siteId);
    if (dartClient != null) return dartClient;
    // 短剧区裸站 id 的通用兜底：Dart/核心里没有的站，按种子 py /
    // jar 内置条目取客户端（backingEntryForDramaSite）。只补原来
    // 回 null 的站，已有客户端的站行为不变；hddj（只剩 jar 版）与
    // 种子 py 短剧站（ai2026/ai4k/aidj/aiduanju/aimove/aisxpc、
    // aihi/aipornx）走这条路进短剧区。
    final backing = backingEntryForDramaSite(siteId);
    if (backing != null) return clientFor(backing.id);
    return null;
  }

  /// 单站检测（2026-12-18 取流口径）：分类 → 列表 → 详情选集 →
  /// 取流 → 流验证，取流成功能播放才回 null（成功）；其余回失败
  /// 原因（分类空/列表空/详情空/取流空/流不可播/超时未判）。
  /// 单站手动检测不自动卸载，批量检测确认失败才卸载。
  Future<String?> checkSite(String siteId) async {
    await load();
    final entry =
        customById(siteId) ??
        builtinEntries().where((e) => e.id == siteId).firstOrNull ??
        SourceEntry(
          id: siteId,
          name: siteId,
          kind: SourceKind.builtinDrama,
          extra: siteId.startsWith(hikerSiteIdPrefix)
              ? const {'hiker': true}
              : const {},
        );
    final outcome = await SourceDetectService.detect(
      entry,
      deep: false,
      withRisk: false,
      verifyPlay: true,
    );
    if (outcome.state == DetectState.ok) return null;
    return outcome.failReason.isEmpty ? outcome.detail : outcome.failReason;
  }
}
