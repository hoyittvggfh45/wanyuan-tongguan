import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'gzip_sniff.dart';
import '../security/hardening.dart';
import 'builtin_bantang_live.dart';
import 'midnight_gate.dart';

enum LiveProtocol { pingtai, list, api }

/// 内置片库源 id：与 services/whos_live_bridge.dart 的桥层共用。
/// 常量放这里（源表要先用 id），避免 live_sources ↔ bridge 循环引用。
const whosLibSourceId = 'whos_lib';

/// 内置片库的直播源地址前缀：走本地库，不联网拉清单。
const whosLibScheme = 'whoslib://';

/// 随包直播内置源 id 全集（27 源，2026-12-17 用户令：直播
/// 只是直播内置、和影视区分开）。影视区组表按此集硬排除，
/// 市场/导入站撞这些 id 也不进影视区；直播弹窗只列这批
/// 随包内置＋用户订阅的导入源，不列影视站。
const builtinLiveSourceIds = <String>{
  'xiuguo', 'maiyoux', 'bnzb', 'user_m3u', 'm3u_zhubo',
  'm3u_luanlun', 'm3u_huayu', 'm3u_guochan', 'm3u_xuesheng',
  'm3u_tanhua', 'm3u_riben', 'm3u_oumei', 'm3u_heilian',
  'm3u_community10', 'm3u_community11', 'm3u_wuma',
  'm3u_wanghong', 'm3u_xingba', 'm3u_chengtou', 'm3u_zhifu',
  'm3u_qunjiao', 'm3u_mingxing', 'm3u_zipai', 'm3u_avxiongdi',
  'm3u_guochanse', 'm3u_riben2', 'm3u_adult_iptv',
};

class LiveSource {
  const LiveSource({
    required this.id,
    required this.name,
    required this.description,
    required this.protocol,
    this.endpoints = const [],
    this.script = '',
    this.headers = const {},
    this.epg = '',
    this.proxies = const [],
    this.group = '',
    this.adult = false,
    this.builtin = true,
    this.enabled = true,
  });

  final String id;
  final String name;
  final String description;
  final LiveProtocol protocol;
  final List<String> endpoints;
  final String script;
  final Map<String, String> headers;
  final String epg;
  final List<String> proxies;
  final String group;
  final bool adult;
  final bool builtin;
  final bool enabled;

  String get endpoint => endpoints.isEmpty ? '' : endpoints.first;

  bool get paginated => protocol != LiveProtocol.pingtai;
}

/// 随包直播内置目录（同步兜底，2026-12-17 用户装完 147 打开
/// 直播只剩内置片库+哔哩哔哩定根）：27 源的 id/名/协议写死在
/// 代码里，直播表组装不等 32MB 站点库转储解压抽取、不等支持
/// 目录落盘、不等影视站点库装载——全新装/覆盖装/装完市场插件
/// 打开直播弹窗恒 29 源。m3u 清单本体仍在随包站点库资产里，
/// 端点用 bundledlive://加源id 占位，点开时先走抽取落盘文件，
/// 抽取失败再直读资产内存解析（loadBuiltinListChannels）。
/// 本表须与 assets/site_library/roster.json 的直播行逐条对齐，
/// 单测锁死（改名单必须同步改这里）。
const bundledLiveCatalog = <LiveSource>[
  LiveSource(id: 'xiuguo', name: '秀果', description: '主播直播 · 实时开播', protocol: LiveProtocol.pingtai, endpoints: ['http://api.vipmisss.com:81/xcdsw', 'http://api.hclyz.com:81/mf'], adult: true),
  LiveSource(id: 'maiyoux', name: '欲火聚合', description: '欲火移植 · 平台动态聚合 · 实时开播', protocol: LiveProtocol.pingtai, endpoints: ['http://api.maiyoux.com:81/mf', 'http://api.vipmisss.com:81/xcdsw'], adult: true),
  LiveSource(id: 'bnzb', name: '百年直播', description: '百年直播 · 多平台聚合 · 实时开播', protocol: LiveProtocol.pingtai, endpoints: ['http://api.vipmisss.com:81/xcdsw'], adult: true),
  LiveSource(id: 'user_m3u', name: '成人点播', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://user_m3u'], group: '成人点播', adult: true),
  LiveSource(id: 'm3u_zhubo', name: '主播网红', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_zhubo'], group: '主播网红', adult: true),
  LiveSource(id: 'm3u_luanlun', name: '乱伦精品', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_luanlun'], group: '乱伦精品', adult: true),
  LiveSource(id: 'm3u_huayu', name: '华语精品', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_huayu'], group: '华语精品', adult: true),
  LiveSource(id: 'm3u_guochan', name: '国产精品', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_guochan'], group: '国产精品', adult: true),
  LiveSource(id: 'm3u_xuesheng', name: '学生合集', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_xuesheng'], group: '学生合集', adult: true),
  LiveSource(id: 'm3u_tanhua', name: '探花约炮', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_tanhua'], group: '探花约炮', adult: true),
  LiveSource(id: 'm3u_riben', name: '日本有码', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_riben'], group: '日本有码', adult: true),
  LiveSource(id: 'm3u_oumei', name: '欧美大屌', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_oumei'], group: '欧美大屌', adult: true),
  LiveSource(id: 'm3u_heilian', name: '黑料吃瓜', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_heilian'], group: '黑料吃瓜', adult: true),
  LiveSource(id: 'm3u_community10', name: '社区合集 10', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_community10'], group: '社区合集 10', adult: true),
  LiveSource(id: 'm3u_community11', name: '社区合集 11', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_community11'], group: '社区合集 11', adult: true),
  LiveSource(id: 'm3u_wuma', name: '無碼專區', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_wuma'], group: '無碼專區', adult: true),
  LiveSource(id: 'm3u_wanghong', name: '網紅頭條', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_wanghong'], group: '網紅頭條', adult: true),
  LiveSource(id: 'm3u_xingba', name: '杏吧原創', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_xingba'], group: '杏吧原創', adult: true),
  LiveSource(id: 'm3u_chengtou', name: '成人頭條', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_chengtou'], group: '成人頭條', adult: true),
  LiveSource(id: 'm3u_zhifu', name: '制服絲襪', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_zhifu'], group: '制服絲襪', adult: true),
  LiveSource(id: 'm3u_qunjiao', name: '群交淫亂', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_qunjiao'], group: '群交淫亂', adult: true),
  LiveSource(id: 'm3u_mingxing', name: '明星換臉', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_mingxing'], group: '明星換臉', adult: true),
  LiveSource(id: 'm3u_zipai', name: '自拍偷拍', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_zipai'], group: '自拍偷拍', adult: true),
  LiveSource(id: 'm3u_avxiongdi', name: 'AV兄弟无码', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_avxiongdi'], group: 'AV兄弟无码', adult: true),
  LiveSource(id: 'm3u_guochanse', name: '国产色情', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_guochanse'], group: '国产色情', adult: true),
  LiveSource(id: 'm3u_riben2', name: '日本有码 2', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_riben2'], group: '日本有码 2', adult: true),
  LiveSource(id: 'm3u_adult_iptv', name: '成人直播合集', description: '内置直播清单 · 点开即播', protocol: LiveProtocol.list, endpoints: ['bundledlive://m3u_adult_iptv'], group: '成人直播合集', adult: true),
];

/// 目录兜底 m3u 端点前缀：清单本体在随包站点库资产里。
const bundledLiveScheme = 'bundledlive://';

/// 回看模板（m3u 的 catchup / catchup-source / catchup-replace）：
/// type 为 default 时 source 本身就是回看地址模板；为 append（或空）
/// 时先按 replace（「正则,替换」）改直播地址、再把 source 模板
/// 拼到地址后面。模板里 ${(b)格式} / ${(e)格式} 是节目起止时间。
/// 地址生成见 live_catchup.dart 的 formatLiveCatchupUrl。
class LiveCatchup {
  const LiveCatchup({this.type = '', this.source = '', this.replace = ''});

  final String type;
  final String source;
  final String replace;

  bool get isEmpty => source.isEmpty;

  Map<String, dynamic> toJson() => {
    'type': type,
    'source': source,
    'replace': replace,
  };

  static LiveCatchup? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final item = LiveCatchup(
      type: raw['type'] as String? ?? '',
      source: raw['source'] as String? ?? '',
      replace: raw['replace'] as String? ?? '',
    );
    return item.isEmpty ? null : item;
  }
}

class LiveChannel {
  LiveChannel({
    required this.title,
    required this.url,
    this.group = '',
    this.sourceId = '',
    this.token = '',
    this.subtitle = '',
    this.cover = '',
    this.number = '',
    this.tvgId = '',
    this.tvgName = '',
    this.headers = const {},
    this.catchup,
    this.licenseKey = '',
    this.licenseType = '',
    this.format = '',
    List<String>? urls,
  }) : urls = (urls == null || urls.isEmpty) ? [url] : List.unmodifiable(urls);

  final String title;
  final String url;
  final String group;
  final String sourceId;
  final String token;
  final String subtitle;
  final String cover;

  /// #EXTINF 的 tvg-id：节目单（EPG）对台的第一依据。
  final String tvgId;

  /// #EXTINF 的 tvg-name：节目单对台时 tvg-id 对不上用它按名匹配。
  final String tvgName;

  /// 播放请求头（#EXTVLCOPT / #EXTHTTP / 地址后 | 段攒出来的）。
  final Map<String, String> headers;

  /// 回看模板；null 表示该频道没声明回看。
  final LiveCatchup? catchup;

  /// #KODIPROP 的授权键与类型（原样存储）。是否带 DRM、属于哪类
  /// 由 live_drm.dart 的 liveDrmForChannel 判定归一化；本模型只存
  /// 原始值，不代表本应用能播放这类频道。
  final String licenseKey;
  final String licenseType;

  /// 清单类型提示（#KODIPROP manifest_type / txt 的 format 设置
  /// 行），如 hls / mpd；只存储，播放器按地址自动识别，不强制。
  final String format;

  /// 是否带 DRM 授权信息（licenseKey 非空即算；含 drm_legacy
  /// 整行存进 licenseKey 的形态，归一化时再拆）。
  bool get hasDrm => licenseKey.trim().isNotEmpty;

  LiveChannel copyWith({
    String? title,
    String? url,
    List<String>? urls,
    String? group,
    String? sourceId,
    String? token,
    String? subtitle,
    String? cover,
    String? number,
    String? tvgId,
    String? tvgName,
    Map<String, String>? headers,
    LiveCatchup? catchup,
    String? licenseKey,
    String? licenseType,
    String? format,
  }) {
    return LiveChannel(
      title: title ?? this.title,
      url: url ?? this.url,
      urls: urls ?? this.urls,
      group: group ?? this.group,
      sourceId: sourceId ?? this.sourceId,
      token: token ?? this.token,
      subtitle: subtitle ?? this.subtitle,
      cover: cover ?? this.cover,
      number: number ?? this.number,
      tvgId: tvgId ?? this.tvgId,
      tvgName: tvgName ?? this.tvgName,
      headers: headers ?? this.headers,
      catchup: catchup ?? this.catchup,
      licenseKey: licenseKey ?? this.licenseKey,
      licenseType: licenseType ?? this.licenseType,
      format: format ?? this.format,
    );
  }

  /// 火蚁TV 的 urls：直连型源（pingtai / list）单条地址时就是 [url]；
  /// 平台型源或带代理前缀的列表源可有多条，播放页「线路」按钮按它切线。
  /// 修仙版现有源都只给一条（见 live_platform 的取数），这里先把字段与
  /// 切线通路按火蚁TV 形态接好，有多条数据的源进来即能用。
  final List<String> urls;

  /// 火蚁TV 的频道序号：平台源按接口行序编号（rtmp 沉底前编，
  /// 展示顺序里编号不一定连续）；列表源按 m3u 行序编号，
  /// 有 tvg-chno 时用它。空时展示用显示位序兜底。
  final String number;

  /// 收藏去重键，与火蚁TV 的 makeKey 同形：源、分组、频道名。
  String get key => makeKey(sourceId, group, title);

  static String makeKey(String source, String group, String name) =>
      '$source\u0000$group\u0000$name';

  /// 火蚁TV 的 logo 就是房间图，与这里的 cover 同源。
  String get logo => cover;

  String get label => number.isEmpty ? title : '$number  $title';

  Map<String, dynamic> toJson() => {
    'title': title,
    'url': url,
    'urls': urls,
    'group': group,
    'sourceId': sourceId,
    'token': token,
    'subtitle': subtitle,
    'cover': cover,
    'number': number,
    'tvgId': tvgId,
    'tvgName': tvgName,
    'headers': headers,
    if (catchup != null) 'catchup': catchup!.toJson(),
    'licenseKey': licenseKey,
    'licenseType': licenseType,
    'format': format,
  };

  static LiveChannel? fromJson(Map<String, dynamic> json) {
    final title = json['title'] as String? ?? '';
    final url = json['url'] as String? ?? '';
    if (title.isEmpty || !url.contains('://')) return null;
    final urls = (json['urls'] as List?)
        ?.whereType<String>()
        .where((value) => value.isNotEmpty)
        .toList();
    return LiveChannel(
      title: title,
      url: url,
      urls: urls,
      group: json['group'] as String? ?? '',
      sourceId: json['sourceId'] as String? ?? '',
      token: json['token'] as String? ?? '',
      subtitle: json['subtitle'] as String? ?? '',
      cover: json['cover'] as String? ?? '',
      number: json['number'] as String? ?? '',
      tvgId: json['tvgId'] as String? ?? '',
      tvgName: json['tvgName'] as String? ?? '',
      headers: (json['headers'] as Map? ?? {}).map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      ),
      catchup: LiveCatchup.fromJson(json['catchup']),
      licenseKey: json['licenseKey'] as String? ?? '',
      licenseType: json['licenseType'] as String? ?? '',
      format: json['format'] as String? ?? '',
    );
  }
}

/// 地址是否属于直播可播协议（http/https 与各类推流协议）。
/// 与 live_platform.dart 的 isPlayableLiveUrl 同口径；那边已先有
/// 公开定义，本文件只留私有实现供解析器内部用，避免重名冲突。
bool _isPlayableLiveUrl(String url) {
  final text = url.trim();
  if (!text.contains('://')) return false;
  final scheme = text.split('://').first.toLowerCase();
  return const {
    'http',
    'https',
    'rtmp',
    'rtsp',
    'rtp',
    'udp',
    'rtmps',
    'rtmpe',
    'rtmpt',
  }.contains(scheme);
}

/// 解析请求头文本：JSON 对象，或 `名=值&名=值`（也认 `;` 分隔）。
Map<String, String> parseLiveHeaders(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return const {};
  final result = <String, String>{};
  dynamic decoded;
  if (text.startsWith('{')) {
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      decoded = null;
    }
  }
  if (decoded is Map) {
    for (final entry in decoded.entries) {
      result[entry.key.toString()] = entry.value.toString();
    }
    return result;
  }
  for (final pair in text.split(RegExp(r'[&;]'))) {
    final at = pair.indexOf('=');
    if (at <= 0) continue;
    final key = pair.substring(0, at).trim();
    final value = pair.substring(at + 1).trim();
    if (key.isEmpty || value.isEmpty) continue;
    result[key] = value;
  }
  return result;
}

String? _m3uAttribute(String line, String key) =>
    RegExp('$key="([^"]*)"').firstMatch(line)?.group(1)?.trim();

/// 回看三属性（#EXTM3U 头上是全源默认、#EXTINF 上是本频道覆盖）；
/// 本行没声明时用 [fallback]。
LiveCatchup? _catchupFromAttrs(String line, LiveCatchup? fallback) {
  final item = LiveCatchup(
    type: _m3uAttribute(line, 'catchup') ?? '',
    source: _m3uAttribute(line, 'catchup-source') ?? '',
    replace: _m3uAttribute(line, 'catchup-replace') ?? '',
  );
  return item.isEmpty ? fallback : item;
}

/// 附加行攒出来的待填设置（请求头 / 授权键 / 清单类型）：跟在
/// #EXTINF（或 txt 分组行）后面、地址行前面，落到紧接着的频道上。
/// 与魔蚁 _Setters 同口径，差别是本树在频道落位后清掉（按频道
/// 作用域），魔蚁是整表不清、后续频道会继承前一频道的设置。
class _LiveSetters {
  final Map<String, String> _headers = {};
  String _userAgent = '';
  String _referer = '';
  String _origin = '';
  String licenseKey = '';
  String licenseType = '';
  String format = '';

  static String _value(String line) {
    final at = line.indexOf('=');
    if (at < 0) return '';
    return line.substring(at + 1).trim();
  }

  void read(String line) {
    if (line.startsWith('#EXTHTTP:')) {
      _headers.addAll(parseLiveHeaders(line.substring(9)));
      return;
    }
    if (line.startsWith('#KODIPROP:inputstream.adaptive.stream_headers') ||
        line.startsWith('#KODIPROP:inputstream.adaptive.common_headers')) {
      readHeader(_value(line));
      return;
    }
    if (line.startsWith('#KODIPROP:inputstream.adaptive.license_key')) {
      licenseKey = _value(line);
      return;
    }
    if (line.startsWith('#KODIPROP:inputstream.adaptive.license_type')) {
      licenseType = _value(line);
      return;
    }
    if (line.startsWith('#KODIPROP:inputstream.adaptive.drm_legacy')) {
      // 老式合并写法（类型与键写在一行）：整行存进 licenseKey，
      // 类型能拆出来就拆（逗号/竖线前一段当类型）。
      final raw = _value(line);
      if (licenseKey.isEmpty) licenseKey = raw;
      if (licenseType.isEmpty) {
        final split = raw.split(RegExp(r'[,|]'));
        if (split.length > 1) licenseType = split.first.trim();
      }
      return;
    }
    if (line.startsWith('#KODIPROP:inputstream.adaptive.manifest_type')) {
      format = _value(line);
      return;
    }
    if (line.startsWith('format')) {
      format = _value(line);
      return;
    }
    if (line.startsWith('#EXTVLCOPT:http-cookie')) {
      _headers['Cookie'] = _value(line);
      return;
    }
    if (line.startsWith('#EXTVLCOPT:http-origin')) {
      _origin = _value(line);
      return;
    }
    if (line.startsWith('#EXTVLCOPT:http-user-agent')) {
      _userAgent = _value(line);
      return;
    }
    if (line.startsWith('#EXTVLCOPT:http-referrer')) {
      _referer = _value(line);
      return;
    }
    if (line.startsWith('ua')) {
      _userAgent = _value(line);
      return;
    }
    if (line.startsWith('referer')) {
      _referer = _value(line);
      return;
    }
    if (line.startsWith('origin')) {
      _origin = _value(line);
      return;
    }
    if (line.startsWith('header')) readHeader(_value(line));
  }

  void readHeader(String raw) {
    if (raw.trim().isEmpty) return;
    _headers.addAll(parseLiveHeaders(raw));
  }

  Map<String, String> headers() {
    final result = <String, String>{};
    if (_userAgent.isNotEmpty) result['User-Agent'] = _userAgent;
    if (_referer.isNotEmpty) result['Referer'] = _referer;
    if (_origin.isNotEmpty) result['Origin'] = _origin;
    result.addAll(_headers);
    return result;
  }

  void clear() {
    _headers.clear();
    _userAgent = '';
    _referer = '';
    _origin = '';
    licenseKey = '';
    licenseType = '';
    format = '';
  }
}

bool _isLiveDirective(String line) =>
    line.startsWith('#EXTVLCOPT:') ||
    line.startsWith('#KODIPROP:') ||
    line.startsWith('#EXTHTTP:');

const _txtMetaPrefixes = [
  '更新时间',
  '更新日期',
  'update time',
  'update date',
  'last update',
];

bool _isTxtMetaChannel(String name) {
  final text = name.trim().toLowerCase();
  if (text.isEmpty) return false;
  return _txtMetaPrefixes.any(text.startsWith);
}

List<LiveChannel> parseM3u(String text, {String sourceId = ''}) {
  final channels = <LiveChannel>[];
  String? pendingTitle;
  var pendingGroup = '';
  String? pendingNumber;
  var pendingTvgId = '';
  var pendingTvgName = '';
  LiveCatchup? pendingCatchup;
  LiveCatchup? globalCatchup;
  final setters = _LiveSetters();
  var number = 0;
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTM3U')) {
      globalCatchup = _catchupFromAttrs(line, globalCatchup);
      continue;
    }
    if (line.startsWith('#EXTINF')) {
      final groupMatch = RegExp(r'group-title="([^"]*)"').firstMatch(line);
      pendingGroup = groupMatch?.group(1) ?? '';
      final chnoMatch = RegExp(r'tvg-chno="([^"]*)"').firstMatch(line);
      final chno = chnoMatch?.group(1)?.trim() ?? '';
      pendingNumber = chno.isEmpty ? null : chno.padLeft(3, '0');
      pendingTvgId = _m3uAttribute(line, 'tvg-id') ?? '';
      pendingTvgName = _m3uAttribute(line, 'tvg-name') ?? '';
      // 频道自己的回看优先，没有才落全源默认。
      pendingCatchup = _catchupFromAttrs(line, null) ?? globalCatchup;
      final userAgent = _m3uAttribute(line, 'http-user-agent');
      if (userAgent != null && userAgent.isNotEmpty) {
        setters.readHeader('User-Agent=$userAgent');
      }
      final comma = line.indexOf(',');
      pendingTitle = comma >= 0 ? line.substring(comma + 1).trim() : '未命名频道';
      continue;
    }
    if (_isLiveDirective(line)) {
      setters.read(line);
      continue;
    }
    if (line.startsWith('#')) continue;
    // 非 http 行（22 个 m3u 清单里混进的 8 行杂文本，如 12_wuma 里的
    // 两行标题残句、20_avxiongdi 第 2 行的 `无码,#genre#`）只跳过，
    // 不清 pending：魔蚁 LiveParser 也是跳过不丢待填标题。旧写法清掉
    // pending 会让紧跟的地址行丢标题、频道名变成地址本身，实测 6 条
    // 受影响（12_wuma 2 条、16_zhifu 1 条、19_zipai 3 条）。
    if (!line.toLowerCase().startsWith('http')) continue;
    number++;
    channels.add(
      LiveChannel(
        title: pendingTitle ?? line,
        url: line,
        group: pendingGroup,
        sourceId: sourceId,
        number: pendingNumber ?? number.toString().padLeft(3, '0'),
        tvgId: pendingTvgId,
        tvgName: pendingTvgName,
        headers: setters.headers(),
        catchup: pendingCatchup,
        licenseKey: setters.licenseKey,
        licenseType: setters.licenseType,
        format: setters.format,
      ),
    );
    pendingTitle = null;
    pendingGroup = '';
    pendingNumber = null;
    pendingTvgId = '';
    pendingTvgName = '';
    pendingCatchup = null;
    setters.clear();
  }
  return channels;
}

class _TxtChannelBuilder {
  _TxtChannelBuilder(this.title, this.group);
  final String title;
  final String group;
  final List<String> urls = [];
  Map<String, String> headers = {};
  String licenseKey = '';
  String licenseType = '';
  String format = '';
}

/// TXT 播放列表解析（与魔蚁 LiveParser 的 TXT 口径一致）：
/// `分组名,#genre#` 是分组行；`ua=` / `referer=` / `origin=` /
/// `header=` / `format=` 是设置行，作用于其后频道、到下一分组行
/// 清掉；`频道名,地址` 是频道行，地址可用 `#` 拼多条线路，每条
/// 地址后可跟 `|请求头`（`名=值&名=值`）。同组同名频道合并线路。
/// 输出与 parseM3u 同模型（LiveChannel），分组写在 group 字段。
List<LiveChannel> parseTxtList(
  String text, {
  String sourceId = '',
  String defaultGroup = '其他',
}) {
  final groupOrder = <String>[];
  final groups = <String, Map<String, _TxtChannelBuilder>>{};
  final setters = _LiveSetters();
  var currentGroup = '';

  Map<String, _TxtChannelBuilder> groupMap(String name) {
    var map = groups[name];
    if (map == null) {
      map = <String, _TxtChannelBuilder>{};
      groups[name] = map;
      groupOrder.add(name);
    }
    return map;
  }

  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (RegExp(
      r'^(ua|parse|click|header|format|origin|referer|forceKey)=',
    ).hasMatch(line)) {
      setters.read(line);
      continue;
    }
    // 分隔宽容（2026-12-22 反馈「直播添加 txt 无法导入」）：用户手里的
    // txt 不全是标准「名,地址」——中文逗号、空格/Tab 分隔、纯地址行、
    // 地址在前名字在后都常见，旧解析只认半角逗号整份 0 频道报错。
    var comma = line.indexOf(',');
    if (comma < 0) comma = line.indexOf('，');
    if (line.contains('#genre#')) {
      setters.clear();
      final name = comma >= 0 ? line.substring(0, comma).trim() : '';
      currentGroup = name.isEmpty ? defaultGroup : name;
      groupMap(currentGroup);
      continue;
    }
    String name;
    String tail;
    if (comma >= 0) {
      name = line.substring(0, comma).trim();
      tail = line.substring(comma + 1).trim();
      // 地址在前、名字在后：首段是可播地址而尾段不是，交换过来。
      if (_isPlayableLiveUrl(name) && !_isPlayableLiveUrl(tail)) {
        final swapped = name;
        name = tail;
        tail = swapped;
      }
    } else {
      final spaced = RegExp(
        r'^(.+?)[\s\t]+((?:https?|rtmps?|rtsp|rtp|udp)://\S+.*)$',
        caseSensitive: false,
      ).firstMatch(line);
      if (spaced != null) {
        name = spaced.group(1)!.trim();
        tail = spaced.group(2)!.trim();
      } else if (_isPlayableLiveUrl(line)) {
        // 纯地址行：拿主机名当频道名，不整行丢掉。
        name = Uri.tryParse(line)?.host ?? '';
        if (name.isEmpty) name = '直播频道';
        tail = line;
      } else {
        continue;
      }
    }
    if (name.isEmpty || _isTxtMetaChannel(name)) continue;
    if (currentGroup.isEmpty) currentGroup = defaultGroup;
    final builder = groupMap(
      currentGroup,
    ).putIfAbsent(name, () => _TxtChannelBuilder(name, currentGroup));
    for (final entry in tail.split('#')) {
      final pipe = entry.indexOf('|');
      final url = (pipe >= 0 ? entry.substring(0, pipe) : entry).trim();
      if (!_isPlayableLiveUrl(url)) continue;
      var headers = setters.headers();
      if (pipe >= 0) {
        final extra = entry.substring(pipe + 1).trim();
        if (extra.isNotEmpty) {
          headers = {...headers, ...parseLiveHeaders(extra)};
        }
      }
      builder.urls.add(url);
      builder.headers = headers;
      if (setters.licenseKey.isNotEmpty) {
        builder.licenseKey = setters.licenseKey;
      }
      if (setters.licenseType.isNotEmpty) {
        builder.licenseType = setters.licenseType;
      }
      if (setters.format.isNotEmpty) builder.format = setters.format;
    }
  }

  final channels = <LiveChannel>[];
  var number = 0;
  for (final groupName in groupOrder) {
    for (final builder in groups[groupName]!.values) {
      if (builder.urls.isEmpty) continue;
      number++;
      channels.add(
        LiveChannel(
          title: builder.title,
          url: builder.urls.first,
          urls: builder.urls,
          group: builder.group,
          sourceId: sourceId,
          number: number.toString().padLeft(3, '0'),
          headers: builder.headers,
          licenseKey: builder.licenseKey,
          licenseType: builder.licenseType,
          format: builder.format,
        ),
      );
    }
  }
  return channels;
}

class LiveSources {
  LiveSources._();

  /// 原生直播行（不进站点库）：whos_lib 读用户外置女优库、没有包内
  /// 定义可搬；bilibili 走 Dart 专用接口代码（live_api.dart），
  /// 同样搬不动。原 23 个 m3u 清单源（含 user_m3u）与 3 个平台源
  /// （秀果/欲火聚合/百年直播）已改由站点库供数（sqlSources），
  /// 数据由生成器进库，本表不再保留那 26 行。
  static const _nativeBuiltin = <LiveSource>[
    // 夜色聚合（2027-01-01 用户令内置到直播并置顶）：Dart
    // 原生 api 源（live_yese.dart），31 平台分类、房间封面+
    // 在线人数、点播现拉 FLV/HLS 经本地代理带头中继，
    // adult 认 18 门控。置顶＝原生表第一位，builtin 列表
    // 第一、进直播页默认源（defaultSource 取首个非片库源）。
    LiveSource(
      id: 'yese_live',
      name: '夜色聚合',
      description: '31平台聚合 · 主播直播 · 实时开播',
      protocol: LiveProtocol.api,
      adult: true,
    ),
    // 内置片库（2026-11-24 与魔蚁对齐，登记表第 1 项）：优先读本地
    // 数据库 MYTV/db/女优库.db（34 万+，全是 m3u8 直链），没库才读
    // documents/actress_json/ 里的两个 JSON；包里不带任何种子。
    // 走 whoslib:// 由本地库出频道，不联网、不用订阅，分类是最新 /
    // 排行榜 / 厂牌、按页取频道（见 services/whos_live_bridge.dart）。
    // 魔蚁同款，id/端点/顺序一致；名字沿修仙版既有写法不带 🔞 前缀。
    LiveSource(
      id: whosLibSourceId,
      name: '内置片库',
      description: '装机自带片库 · 按厂牌分类 · 点开就播',
      protocol: LiveProtocol.list,
      endpoints: ['${whosLibScheme}all'],
      group: '内置片库',
      adult: true,
    ),
    // 青橙直播（2026-12-27 用户令逆向聚合资源、直播进直播区）：
    // Dart 原生 api 源（live_qingcheng.dart），分类/房间动态拉
    // 青橙后端、nplayFlv 解密出 FLV 直链，adult 认 18 门控。
    LiveSource(
      id: 'qingcheng_live',
      name: '青橙直播',
      description: '主播直播 · 分类房间 · 实时开播',
      protocol: LiveProtocol.api,
      adult: true,
    ),
    // 半糖直播（2026-12-20 用户令内置到直播区要能播放）：py 源
    // 本体内嵌（builtin_bantang_live.dart），走 LiveProtocol.api
    // 分发到 live_bantang.dart（分类公开房/收费房、房间列表、
    // 播放按房间号现取 FLV 直链），adult 认 18 门控。
    LiveSource(
      id: builtinBantangLiveId,
      name: builtinBantangLiveName,
      description: '主播直播 · 公开房/收费房 · 实时开播',
      protocol: LiveProtocol.api,
      adult: true,
    ),
    // 2026-11-22 魔蚁合入：哔哩哔哩（唯一非成人直播源，adult: false）。
    // 走 LiveProtocol.api：分类与房间列表调 B 站公开接口，播放时按
    // roomId 现取播放地址（见 lib/services/live_api.dart）。
    // 注意：直播页整页直接显示（门禁已删，空壳版去游戏，2026-12-10），
    // bilibili 与成人源同页显示。
    LiveSource(
      id: 'bilibili',
      name: '哔哩哔哩',
      description: 'B站直播 · 分区房间 · 列表已验活',
      protocol: LiveProtocol.api,
      adult: false,
    ),
  ];

  /// 站点库供数的直播源（SiteLibraryService.load() 组装）：
  /// liveM3u 行的端点是落盘后的本地文件路径，livePlatform 行按
  /// ext JSON 还原。未导入站点库时为空表。
  static List<LiveSource> sqlSources = <LiveSource>[];

  /// 随包内置直播源（2026-12-13 用户反馈「直播源没有内置」
  /// 「市场全部安装站点也没有直播源」）：27 源数据本就在随包
  /// assets/site_library/site_library.sql.gz 里，但此前只靠
  /// 站点库装载链组装——没装合集/覆盖装残留/市场直播包不可装
  /// 的人整表缺席。改由 [ensureBuiltinLoaded] 直读随包资产抽取
  /// 落盘，不依赖站点库导入、市场安装与鉴权，常驻显示；
  /// 落盘清单损坏/缺失时下次进页自愈重抽。
  static List<LiveSource> assetBuiltin = <LiveSource>[];

  /// 随包名单里直播行的总数（抽取时记下）：完整性以它为准，
  /// 不以「非空」为准——抽出一部分就当就绪，缺的那几源在
  /// 本会话再也补不回来（2026-12-14 导入合集后直播没了定根
  /// 之一：残缺抽取被早期返回永久钉住）。
  static int assetBuiltinExpected = 0;

  /// 内置直播是否抽齐：名单总数已知且逐个都在。
  static bool get assetBuiltinComplete =>
      assetBuiltinExpected > 0 && assetBuiltin.length >= assetBuiltinExpected;

  static Future<void>? _ensureBuiltinFlight;
  static DateTime? _lastBuiltinAttemptAt;

  @visibleForTesting
  static void resetBuiltinForTest() {
    assetBuiltin = <LiveSource>[];
    assetBuiltinExpected = 0;
    _lastBuiltinAttemptAt = null;
    _ensureBuiltinFlight = null;
  }

  /// 内置站点热更新装完后清内置直播内存态，下一程
  /// ensureBuiltinLoaded 按热库名单/内容重抽（名单指纹变了
  /// 落盘清单自动作废），直播源与内置站点同版生效。
  static void resetBuiltinForHotUpdate() {
    assetBuiltin = <LiveSource>[];
    assetBuiltinExpected = 0;
    _lastBuiltinAttemptAt = null;
  }

  /// 直播源内置就绪：单飞抽取随包 27 源。失败不抛（原生两源
  /// 仍可用），下次调用重试自愈。抽齐才算就绪；残缺时下次
  /// 调用重试（两次重试至少隔 30 秒，防永久残缺时每程重解
  /// 11MB 资产拖慢直播页；全空时不节流，立即重试）。
  static Future<void> ensureBuiltinLoaded({
    Future<String> Function(String asset)? assetTextLoader,
    Future<List<int>> Function(String asset)? assetBytesLoader,
    Future<Directory> Function()? supportDirProvider,

    /// 强制复验（装完插件/进直播页时用）：绕过 30 秒节流，
    /// 已抽齐也要验落盘 m3u 文件还在——装插件期间文件被
    /// 覆盖/清掉时内存里「抽齐」是假的，频道恒空看起来
    /// 就是内置源没了（2026-12-14 用户报装完插件直播源
    /// 消失）。文件缺失/为空即清内存态重抽。
    bool force = false,
  }) async {
    // 覆盖装存量（2026-12-14 群友「安装最新版也没有直播，
    // 覆盖安装的新版」）：在飞的那程可能是覆盖前/装插件前
    // 起的旧程，force 调用不许搭它的便车就返回——等它跑完
    // 再按本程口径复验一遍，旧程结果不算数。
    for (var round = 0; round < 4; round++) {
      final flight = _ensureBuiltinFlight;
      if (flight != null) {
        await flight;
        if (!force && assetBuiltinComplete) return;
        continue;
      }
      break;
    }
    if (assetBuiltinComplete) {
      if (!force) return;
      var intact = true;
      for (final src in assetBuiltin) {
        if (src.protocol != LiveProtocol.list) continue;
        // 只验存在+非空不够：覆盖装/进程被杀留下的残缺
        // m3u（只有头、没有频道地址）非空却 0 频道，源在
        // 表里、频道恒空，用户看到的就是「没有直播」。
        if (!await _m3uFileHasChannel(src.endpoint)) {
          intact = false;
          break;
        }
      }
      if (intact) return;
      assetBuiltin = <LiveSource>[];
    }
    final last = _lastBuiltinAttemptAt;
    if (!force &&
        assetBuiltin.isNotEmpty &&
        last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastBuiltinAttemptAt = DateTime.now();
    // 全空失败（资产读不到/支持目录一时不可用/落盘撞车）
    // 此前吞错返回、页面只剩原生两源且无人重试，用户停在
    // 直播页就一直没直播。本程内连试至多 3 次；残缺（已
    // 有部分源）不连试，仍走节流/force 复验口径。
    for (var attempt = 0; attempt < 3; attempt++) {
      final flight = _ensureBuiltinFlight ??= _ensureBuiltinLoadedInner(
        assetTextLoader: assetTextLoader,
        assetBytesLoader: assetBytesLoader,
        supportDirProvider: supportDirProvider,
      ).whenComplete(() => _ensureBuiltinFlight = null);
      await flight;
      if (assetBuiltinComplete || assetBuiltin.isNotEmpty) return;
    }
  }

  /// 落盘 m3u 是否真有频道地址：读文件头一段找 http(s)://。
  /// 空文件/只有 #EXTM3U 头的残缺文件判损坏，触发重抽。
  static Future<bool> _m3uFileHasChannel(String path) async {
    try {
      final file = File(path);
      if (!await file.exists() || await file.length() == 0) return false;
      final head = await file
          .openRead(0, 65536)
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      return head.contains('http://') || head.contains('https://');
    } catch (_) {
      return false;
    }
  }

  /// 随包名单指纹：清单戳与当前名单对不上（旧版清单/名单
  /// 已换）时不走快路，覆盖装后首进直播页重抽一次当前
  /// 随包内容，不拿旧戳残留当内置源。
  static String _rosterFingerprint(String rosterText) {
    var hash = 0x811c9dc5;
    for (final unit in rosterText.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16);
  }

  /// 原子落盘：先写临时文件再改名，进程被杀/覆盖装中断
  /// 不留写了一半的 m3u/清单残缺文件。
  static Future<void> _writeFileAtomic(File file, String content) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(content, flush: true);
    try {
      await tmp.rename(file.path);
    } on FileSystemException {
      // 覆盖装残留面（2026-12-17 真机只剩原生两源）：卓易通
      // 容器里 rename 覆盖已存在文件可能直接抛，旧版一抛整程
      // 被外层 catch 吞掉、27 源整表缺席且每程重试同死。
      // 先删旧文件再改名，仍失败就直写目标文件兜底。
      try {
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
      } on FileSystemException {
        await file.writeAsString(content, flush: true);
        try {
          await tmp.delete();
        } catch (_) {}
      }
    }
  }

  static Future<void> _ensureBuiltinLoadedInner({
    Future<String> Function(String asset)? assetTextLoader,
    Future<List<int>> Function(String asset)? assetBytesLoader,
    Future<Directory> Function()? supportDirProvider,
  }) async {
    try {
      final support =
          await (supportDirProvider ?? getApplicationSupportDirectory)();
      // 直播与影视分开（2026-12-17 用户令）：直播内置只认
      // 随包资产，不读影视内置站点热更新的热库——热库名单
      // 漏直播行/装载残套时曾把直播整表清零，装完市场插件
      // 直播不见正是这条耦合。影视热更新只管影视站。
      final loadText = assetTextLoader ?? (a) => HardeningAssets.loadString(a);
      final rosterText = await loadText('assets/site_library/roster.json');
      List<Map<String, dynamic>> liveRowsOf(String text) {
        final roster = jsonDecode(text);
        final rows = roster is Map ? roster['stations'] : null;
        return <Map<String, dynamic>>[
          if (rows is List)
            for (final r in rows)
              if (r is Map &&
                  (r['kind'] == 'liveM3u' || r['kind'] == 'livePlatform'))
                Map<String, dynamic>.from(r),
        ];
      }

      final liveRows = liveRowsOf(rosterText);
      if (liveRows.isEmpty) return;
      assetBuiltinExpected = liveRows.length;
      final dir = Directory('${support.path}/live_builtin');
      await dir.create(recursive: true);
      // 快路：上次抽取的清单齐全且 m3u 文件都在，直接还原。
      final manifestFile = File('${dir.path}/manifest.json');
      if (await manifestFile.exists()) {
        try {
          final cached = jsonDecode(await manifestFile.readAsString());
          final list = cached is Map ? cached['sources'] : null;
          // 清单戳严格对账（覆盖装残留面）：指纹须与当前
          // 随包名单一致（无指纹的旧版清单一律重抽一次）、
          // 条目须与名单逐条同 id 同 kind（只对条数时旧 id/
          // 重复 id 也能蒙混，缺的源跨重启继续缺席）、m3u
          // 文件须真有频道地址。名字/成人标记以当前名单
          // 为准，不用清单里的旧值。
          if (cached is Map &&
              cached['roster'] == _rosterFingerprint(rosterText) &&
              list is List &&
              list.length == liveRows.length) {
            final restored = <LiveSource>[];
            var ok = true;
            for (var i = 0; i < list.length; i++) {
              final e = list[i];
              final row = liveRows[i];
              if (e is! Map ||
                  '${e['id'] ?? ''}' != '${row['siteId'] ?? row['id'] ?? ''}' ||
                  '${e['kind'] ?? ''}' != '${row['kind'] ?? ''}') {
                ok = false;
                break;
              }
              final entry = Map<String, dynamic>.from(e)
                ..['name'] = '${row['name'] ?? row['siteId'] ?? ''}'
                ..['adult'] = row['adult'] == true;
              final src = _liveSourceFromManifest(entry, dir.path);
              if (src == null) {
                ok = false;
                break;
              }
              if (src.protocol == LiveProtocol.list &&
                  !await _m3uFileHasChannel(src.endpoint)) {
                // 空/残缺文件（落盘中途被杀/导入撞写）不算
                // 抽好，穿落慢路重抽，不拿空清单当内置源。
                ok = false;
                break;
              }
              restored.add(src);
            }
            if (ok) {
              assetBuiltin = restored;
              return;
            }
          }
        } catch (_) {}
      }
      // 慢路/自愈：直读随包站点库资产，只抽直播行。
      final loadBytes =
          assetBytesLoader ??
          (a) async {
            final data = await HardeningAssets.loadBytes(a);
            return data.buffer.asUint8List(
              data.offsetInBytes,
              data.lengthInBytes,
            );
          };
      final gz = await loadBytes(
        'assets/site_library/site_library.sql.gz',
      );
      // 按内容嗅探解压（同站点库装载口径）：打包链可能把 .gz
      // 资产摊平成明文进包，写死 gzip.decode 在真机拿到明文必
      // 抛、27 源整表抽不到只剩原生两源；仓库单测读磁盘真 .gz
      // 永远测不出这一条。
      final sql = utf8.decode(maybeGunzipBytes(gz));
      final sources = <LiveSource>[];
      final manifest = <Map<String, dynamic>>[];
      for (final row in liveRows) {
        try {
          final id = '${row['siteId'] ?? row['id'] ?? ''}';
          final name = '${row['name'] ?? id}';
          final adult = row['adult'] == true;
          final parsed = parseStationCodeRow(sql, id);
          if (parsed == null) continue;
          if (row['kind'] == 'livePlatform') {
            final ext = parsed.ext;
            if (ext == null) continue;
            final src = _liveSourceFromExt(id, name, adult, ext);
            if (src == null) continue;
            sources.add(src);
            manifest.add({
              'id': id,
              'name': name,
              'kind': 'livePlatform',
              'adult': adult,
              'ext': ext,
            });
          } else {
            final code = parsed.code;
            if (code == null ||
                (!code.contains('http://') && !code.contains('https://'))) {
              continue;
            }
            final file = File('${dir.path}/$id.m3u');
            await _writeFileAtomic(file, code);
            sources.add(
              LiveSource(
                id: id,
                name: name,
                description: '内置直播清单 · 点开即播',
                protocol: LiveProtocol.list,
                endpoints: [file.path],
                group: name,
                adult: adult,
              ),
            );
            manifest.add({
              'id': id,
              'name': name,
              'kind': 'liveM3u',
              'adult': adult,
              'file': '$id.m3u',
            });
          }
        } catch (e) {
          // 单源落盘/解析失败只缺这一源，不许拖垮整表
          // （旧版一抛外层 catch 吞掉，弹窗只剩原生两源）。
          debugPrint('[直播内置] 单源抽取失败 ${row['siteId']}: $e');
        }
      }
      if (sources.isEmpty) return;
      // 残缺抽取不写清单：清单是冷启快路的凭据，残缺清单
      // 会让缺的源跨重启继续缺席。残缺结果先上屏可用，
      // 下次 ensure（节流后）重试补齐。
      // 先上屏再写清单：清单落盘失败不许把已抽齐的源一起
      // 吞掉（弹窗只剩原生两源的又一条整表丢失路）。
      assetBuiltin = sources;
      if (sources.length >= liveRows.length) {
        try {
          await _writeFileAtomic(
            manifestFile,
            jsonEncode({
              'version': 2,
              'roster': _rosterFingerprint(rosterText),
              'sources': manifest,
            }),
          );
        } catch (e) {
          debugPrint('[直播内置] 清单落盘失败（源已上屏）: $e');
        }
      }
    } catch (e) {
      // 抽取失败不掀直播页；assetBuiltin 保持空，下次进页重试。
      // 不再静默吞错：真机只剩两源时日志能定根卡在哪一步。
      debugPrint('[直播内置] 抽取失败: $e');
    }
  }

  static LiveSource? _liveSourceFromManifest(
    Map<String, dynamic> e,
    String dirPath,
  ) {
    final id = '${e['id'] ?? ''}';
    final name = '${e['name'] ?? id}';
    final adult = e['adult'] == true;
    if (e['kind'] == 'livePlatform') {
      final ext = e['ext'];
      return ext is String ? _liveSourceFromExt(id, name, adult, ext) : null;
    }
    final file = '${e['file'] ?? ''}';
    // 文件名只认抽取时写下的 $id.m3u：旧清单里混进的绝对
    // 路径/上级目录一律不认，穿落慢路重抽到当前目录。
    if (id.isEmpty || file != '$id.m3u') return null;
    return LiveSource(
      id: id,
      name: name,
      description: '内置直播清单 · 点开即播',
      protocol: LiveProtocol.list,
      endpoints: ['$dirPath/$file'],
      group: name,
      adult: adult,
    );
  }

  static LiveSource? _liveSourceFromExt(
    String id,
    String name,
    bool adult,
    String extJson,
  ) {
    Object? decoded;
    try {
      decoded = jsonDecode(extJson);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final map = Map<String, dynamic>.from(decoded);
    final endpoints = (map['endpoints'] as List?)
        ?.whereType<String>()
        .where((e) => e.isNotEmpty)
        .toList();
    if (endpoints == null || endpoints.isEmpty) return null;
    final protocol = LiveProtocol.values.firstWhere(
      (p) => p.name == '${map['protocol'] ?? 'pingtai'}',
      orElse: () => LiveProtocol.pingtai,
    );
    final headersRaw = map['headers'];
    return LiveSource(
      id: id,
      name: '${map['name'] ?? name}',
      description: '${map['description'] ?? ''}',
      protocol: protocol,
      endpoints: endpoints,
      script: '${map['script'] ?? ''}',
      headers: headersRaw is Map
          ? headersRaw.map((k, v) => MapEntry(k.toString(), v.toString()))
          : const {},
      epg: '${map['epg'] ?? ''}',
      proxies:
          (map['proxies'] as List?)?.whereType<String>().toList() ?? const [],
      group: '${map['group'] ?? ''}',
      adult: map['adult'] == true || adult,
    );
  }

  /// 从站点库 SQL 文本抽一行 station_code（file/code/ext）。
  /// SQL 字符串字面量 '' 转义按标准解析；找不到回 null。
  /// 兼容新旧两版转储格式（2026-12-16 直播内置恢复定根）：
  /// 旧版表名带引号 `INSERT INTO "station_code"`，新版不带
  /// 引号且代码列裹 `replace('...\n...','\n',char(10))`——
  /// 旧解析器只认旧格式，随包库换新格式后 27 个内置直播源
  /// 全抽不到、直播内置整表消失。
  @visibleForTesting
  static ({String? file, String? code, String? ext})? parseStationCodeRow(
    String sql,
    String siteId,
  ) {
    var i = -1;
    for (final marker in [
      'INSERT INTO "station_code" VALUES(\'$siteId\',',
      'INSERT INTO station_code VALUES(\'$siteId\',',
    ]) {
      final at = sql.indexOf(marker);
      if (at >= 0) {
        i = at + marker.length;
        break;
      }
    }
    if (i < 0) return null;
    final values = <String?>[];
    while (values.length < 5) {
      // 新版代码列：replace('...\n...','\n',char(10))，取内层
      // 字面量并把字面 \n 还原成真换行。
      final isReplace = sql.startsWith('replace(', i);
      if (isReplace) i += 'replace('.length;
      if (sql.startsWith('NULL', i)) {
        values.add(null);
        i += 4;
      } else if (i < sql.length && sql[i] == "'") {
        i++;
        final buf = StringBuffer();
        while (true) {
          final j = sql.indexOf("'", i);
          if (j < 0) return null;
          buf.write(sql.substring(i, j));
          if (j + 1 < sql.length && sql[j + 1] == "'") {
            buf.write("'");
            i = j + 2;
          } else {
            i = j + 1;
            break;
          }
        }
        var value = buf.toString();
        if (isReplace) {
          // 跳过 replace 的后两参 ','\n',char(10))'。
          const suffix = ",'\\n',char(10))";
          if (sql.startsWith(suffix, i)) i += suffix.length;
          value = value.replaceAll('\\n', '\n');
        }
        values.add(value);
      } else {
        var j = i;
        while (j < sql.length && sql[j] != ',' && sql[j] != ')') {
          j++;
        }
        values.add(sql.substring(i, j));
        i = j;
      }
      if (i < sql.length && sql[i] == ',') {
        i++;
        continue;
      }
      break;
    }
    if (values.length < 5) return null;
    return (file: values[0], code: values[1], ext: values[3]);
  }

  /// 全部内置直播源＝原生行＋随包内置 27 源（2026-12-17
  /// 用户令直播与影视分开）：随包抽齐后只认这批，影视站点
  /// 库/市场合集装载组出的 sqlSources 不再并入——装市场站
  /// 覆盖站点库时 sqlSources 被清零/换表，旧写法直播表跟着
  /// 变、装完插件直播不见。sqlSources 只在随包抽取整表失败
  /// （assetBuiltin 为空）时作兜底供数，不与内置混排。
  /// 顺序：夜色聚合、青橙直播、半糖直播三源置顶（2027-01-01
  /// 用户令全部置顶），其后 27 源出厂序，内置片库与哔哩哔哩殿后。
  static List<LiveSource> get builtin {
    final seen = <String>{};
    final middle = <LiveSource>[];
    final rows = assetBuiltin.isNotEmpty ? assetBuiltin : sqlSources;
    // 抽取未齐（全新装首开/覆盖装残留/抽取失败/装市场插件后
    // 站点表被覆盖）时用同步目录补齐缺的内置源，顺序按目录
    // 出厂序、已抽出的同 id 源优先（落盘文件端点）；抽齐后
    // 只认抽取结果，不混目录行。直播表自此恒 29 源，不押在
    // 32MB 转储抽取成败与耗时上（2026-12-17 147 真机定根）。
    if (!assetBuiltinComplete) {
      final byId = {for (final src in rows) src.id: src};
      for (final catalog in bundledLiveCatalog) {
        if (seen.add(catalog.id)) middle.add(byId[catalog.id] ?? catalog);
      }
    }
    for (final src in rows) {
      // 未抽齐时目录外行不混入：影视站点库/市场合集组出的
      // 行不是直播内置，装完插件不许把直播表换成别的表。
      if (!assetBuiltinComplete && !builtinLiveSourceIds.contains(src.id)) {
        continue;
      }
      if (seen.add(src.id)) middle.add(src);
    }
    // 三源置顶：原生表前三位即夜色/青橙/半糖的相对序需要
    // 按置顶表重排（原生表里内置片库夹在夜色与青橙之间），
    // 其余原生源（内置片库/哔哩哔哩）殿后，中间 27 源序不变。
    const pinnedIds = ['yese_live', 'qingcheng_live', builtinBantangLiveId];
    final pinned = [
      for (final id in pinnedIds)
        ..._nativeBuiltin.where((src) => src.id == id),
    ];
    final restNative = [
      for (final src in _nativeBuiltin)
        if (!pinnedIds.contains(src.id)) src,
    ];
    return [...pinned, ...middle, ...restNative];
  }

  static LiveSource? byId(String id) {
    for (final source in builtin) {
      if (source.id == id) return source;
    }
    return null;
  }

  /// 当前 18 开关下能露脸的内置直播源（B7）：没开 18 不显示
  /// 成人站（2026-12-16 用户令）同样管直播——内置 27 源与
  /// 内置片库全是成人源、成人直播合集 177 频道在其中，没开
  /// 18 时只剩哔哩哔哩；开 18 后恒 30 源口径不变。[builtin]
  /// 本体仍是全集（抽取完整性/计数口径不随门禁变），显示与
  /// 默认选取一律走本口。
  static List<LiveSource> visibleBuiltin({bool? adultEnabled}) {
    // 直播常驻（2026-12-20 群反馈覆盖/卸载重装直播不出现
    // 只剩哔哩哔哩）：直播内置源不随 18 开关藏，覆盖装/
    // 重装/门控未读到恒 30 源。adultEnabled 参数保留兼容
    // 调用方口径，不再决定直播可见性；影视/短剧成人门控
    // 不受影响。
    return builtin;
  }

  /// 进页默认源：登记表里第一个真正的直播源，**不是内置片库**。
  /// 内置片库（whos_lib）进页要先开 44.9 万行的大库再做全表聚合，
  /// 压它当默认源时这条链任何一步慢/挂，直播页就永久「载入中…」
  /// （2026-11-26 诊断第 1 位根因）。片库仍留在登记表里，用户在
  /// 切换源弹窗里点选后才加载；这里只改默认选取，登记表不改。
  /// 没开 18 时默认源不许落成人源（B7），落哔哩哔哩。
  static LiveSource get defaultSource => defaultSourceFor();

  static LiveSource defaultSourceFor({bool? adultEnabled}) {
    final visible = visibleBuiltin(adultEnabled: adultEnabled);
    for (final source in visible) {
      // 置顶三源只置顶展示、不作默认源：成人聚合源当默认，
      // 进页即拉明文接口+成人内容，默认仍落秀果（27 源首位）。
      if (source.id != whosLibSourceId &&
          source.id != 'yese_live' &&
          source.id != 'qingcheng_live' &&
          source.id != builtinBantangLiveId) {
        return source;
      }
    }
    return visible.isNotEmpty ? visible.first : builtin.first;
  }

  static Future<List<LiveChannel>> loadBuiltinListChannels(
    LiveSource source,
  ) async {
    final endpoint = source.endpoint;
    if (endpoint.startsWith(bundledLiveScheme)) {
      // 目录兜底源（抽取未齐时上屏的占位行）：先触发抽取，
      // 抽出同 id 落盘源就走文件；抽取仍失败（支持目录不可
      // 写/资产形态异常）再直读随包资产、内存解析这一源的
      // 清单，不落盘也能播。
      await ensureBuiltinLoaded(force: true);
      for (final extracted in assetBuiltin) {
        if (extracted.id == source.id &&
            !extracted.endpoint.startsWith(bundledLiveScheme)) {
          return loadBuiltinListChannels(extracted);
        }
      }
      final data = await HardeningAssets.loadBytes(
        'assets/site_library/site_library.sql.gz',
      );
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final sql = utf8.decode(maybeGunzipBytes(bytes));
      final code = parseStationCodeRow(sql, source.id)?.code;
      if (code == null || code.isEmpty) {
        throw StateError('内置直播清单读不到：${source.name}');
      }
      return parseM3u(code, sourceId: source.id).map((channel) {
        return channel.copyWith(
          group: channel.group.isEmpty ? source.group : channel.group,
          sourceId: source.id,
        );
      }).toList();
    }
    final String text;
    if (endpoint.startsWith('asset://')) {
      text = await HardeningAssets.loadString(endpoint.substring('asset://'.length));
    } else if (endpoint.startsWith('/') || endpoint.startsWith('file://')) {
      // 本地文件端点：站点库 liveM3u 行落盘后的代码文件路径。
      final path = endpoint.startsWith('file://')
          ? endpoint.substring('file://'.length)
          : endpoint;
      text = await File(path).readAsString();
    } else {
      final response = await http
          .get(Uri.parse(endpoint), headers: source.headers)
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw StateError('频道表拉取失败：HTTP ${response.statusCode}');
      }
      text = response.body;
    }
    return parseM3u(text, sourceId: source.id).map((channel) {
      return channel.copyWith(
        group: channel.group.isEmpty ? source.group : channel.group,
        sourceId: source.id,
      );
    }).toList();
  }

  static List<LiveSource> get midnightSources => [
    for (final source in builtin)
      if (source.adult) source,
  ];

  // 旧单槽导入（loadImportedChannels / importM3uUrl 三件套）已由
  // 多槽订阅机件接管（services/live_subscriptions.dart）：老键
  // juhe_live_m3u_channels / juhe_live_m3u_url 由订阅机件在首次
  // 加载时迁成一条订阅记录后删除，不再有第二条导入通路。
}
