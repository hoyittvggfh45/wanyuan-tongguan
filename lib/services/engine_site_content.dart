import 'dart:convert';
import 'dart:io';

import 'drama_playback.dart';
import 'local_media_proxy.dart';
import 'maccms_play_page.dart';
import 'player_tracks.dart';
import 'drama_site_content.dart';
import 'drama_sites.dart';
import 'catlib_runtime.dart';
import 'jar_bridge.dart';
import 'js_bridge.dart';
import 'js_catvod_runtime.dart';
import 'js_dr3_runtime.dart';
import 'js_dr_rule_runtime.dart';
import 'js_shun_runtime.dart';
import 'js_spider_package.dart';
import 'js_xptv_runtime.dart';
import 'nonvideo_play.dart';
import 'py_bridge.dart';
import 'shell_proxy_url.dart';
import 'vpm_module.dart';
import 'web_sniff.dart';

String _text(Object? value) => '${value ?? ''}'.trim();

int _pageInt(Object? value) {
  if (value is num) return value.toInt();
  return int.tryParse(_text(value)) ?? 0;
}

List<Map<String, dynamic>> _rows(Object? value) {
  if (value is! List) return const [];
  return [
    for (final row in value)
      if (row is Map) Map<String, dynamic>.from(row),
  ];
}

List<DramaSiteCategory> parseTvboxCategories(Map<String, dynamic> home) {
  final categories = <DramaSiteCategory>[];
  for (final row in _rows(home['class'])) {
    final id = _text(row['type_id']);
    final name = _text(row['type_name']);
    if (id.isEmpty || name.isEmpty) continue;
    // 父分类 id（MacCMS type_pid 等）：父分类本身常回空列表、
    // 内容在子分类，丢了它网格阶梯兜底找不到子分类
    // （2026-12-23 点播黄色仓库首分类暂无内容）。
    var parentId = '';
    for (final key in const [
      'type_pid',
      'pid',
      'parent_id',
      'parentId',
      'type_parent_id',
    ]) {
      final value = _text(row[key]);
      if (value.isNotEmpty && value != '0' && value != id) {
        parentId = value;
        break;
      }
    }
    categories.add(DramaSiteCategory(id, name, parentId: parentId));
  }
  if (categories.isEmpty) {
    return const [DramaSiteCategory('all', '全部')];
  }
  return categories;
}

/// TVBox/py/Java 列表项映射。分类标签字段优先级：
/// `type_name` > `category` > `vod_class` > `vod_type_name`/`typeName`
/// （蜘蛛写任一即可，推荐写 `type_name`，与 class 表同名）。
/// folder 目录卡认 `kind=folder` 或 `vod_tag=folder`，下钻 id 认
/// `folder_id`/`drill_id`/`folderId`，缺失回落 vod_id 本身。
/// 封面老式头后缀（`@Referer=` 等）拆进 picHeaders、地址剥干净，
/// 不再把后缀原样当 URL 请求（女优封面大面积占位根因之一）。
List<DramaSiteItem> parseTvboxItems(Map<String, dynamic> json) {
  final items = <DramaSiteItem>[];
  for (final row in _rows(json['list'])) {
    final id = _text(row['vod_id']);
    if (id.isEmpty) continue;
    // 封面别名键全认（听书蜘蛛常只给 pic/thumb_url，旧口径只认
    // vod_pic 整卡没封面）；后缀头拆分在 dramaCoverOf 内。
    final pic = dramaCoverOf(row);
    final rawKind = _text(row['kind']).isNotEmpty
        ? _text(row['kind'])
        : _text(row['vod_tag']);
    final kind = rawKind == 'folder' ? 'folder' : '';
    var folderId = _text(row['folder_id']);
    if (folderId.isEmpty) folderId = _text(row['drill_id']);
    if (folderId.isEmpty) folderId = _text(row['folderId']);
    if (folderId.isEmpty && kind == 'folder') folderId = id;
    var category = _text(row['type_name']);
    if (category.isEmpty) category = _text(row['category']);
    if (category.isEmpty) category = _text(row['vod_class']);
    if (category.isEmpty) category = _text(row['vod_type_name']);
    if (category.isEmpty) category = _text(row['typeName']);
    items.add(
      DramaSiteItem(
        id: id,
        title: _text(row['vod_name']),
        cover: pic.url,
        remark: _text(row['vod_remarks']),
        picHeaders: pic.headers,
        kind: kind,
        folderId: folderId,
        category: category,
      ),
    );
  }
  return items;
}

DramaSiteCatalogPage parseTvboxCatalog(Map<String, dynamic> json) {
  final items = parseTvboxItems(json);
  final page = _pageInt(json['page']);
  final pageCount = _pageInt(json['pagecount']);
  // pagecount 缺失/为 0 = 总页数未知（AV研究院等 py 源回 0）：本页有货
  // 就允许翻下一页，空页自然停，与 XPTV 口径一致；有真实总页数才按
  // page<pagecount 收口。
  final hasMore = items.isNotEmpty && (pageCount <= 0 || page < pageCount);
  return DramaSiteCatalogPage(items: items, hasMore: hasMore);
}

/// 详情扩展字段键名归一：TVBox/MacCMS 回包用 vod_ 前缀长键，页面只读
/// 短键（actor/category/tags/year/area/remarks 等），不归一则分类标签、
/// 演员恒空、推荐同分类匹配失效。这里只改名不造值：原 vod_ 键保留，
/// 已有短键优先不覆盖；vod_class 与 vod_tag 同映射 tags，先到者占位。
Map<String, String> normalizeTvboxDetailExtra(Map<String, String> extra) {
  const aliases = <String, String>{
    'vod_actor': 'actor',
    'vod_actress': 'actress',
    'vod_director': 'director',
    'vod_year': 'year',
    'vod_area': 'area',
    'vod_remarks': 'remarks',
    'vod_lang': 'lang',
    'vod_score': 'score',
    'vod_play_from': 'play_from',
    'vod_type_name': 'category',
    'vod_class': 'tags',
    'vod_tag': 'tags',
  };
  final result = Map<String, String>.from(extra);
  for (final entry in extra.entries) {
    final shortKey = aliases[entry.key];
    if (shortKey == null || entry.value.isEmpty) continue;
    result.putIfAbsent(shortKey, () => entry.value);
  }
  return result;
}

/// 详情扩展字段文本归一：蜘蛛把数组字段原样塞进字符串字段时
/// （香蕉 actor_tags 是 JSONArray，optString 后成 "[]" 或
/// "[{tagname:…}]"），详情页会显「主演：[]」「【 】」。
/// 这里把 JSON 数组串/真数组解开：对象取 tagname/name/title，
/// 字符串直接取，join 成人话；空数组/空对象/null 串一律丢弃。
String _detailExtraText(Object? value) {
  Object? decoded = value;
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed == '[]' || trimmed == '{}' || trimmed == 'null') return '';
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      try {
        decoded = jsonDecode(trimmed);
      } catch (_) {
        return trimmed;
      }
    } else {
      return trimmed;
    }
  }
  if (decoded is List) {
    final names = <String>[];
    for (final item in decoded) {
      if (item is Map) {
        final name = _text(
          item['tagname'] ?? item['name'] ?? item['title'] ?? item['actor'],
        );
        if (name.isNotEmpty && !names.contains(name)) names.add(name);
      } else {
        final name = _text(item);
        if (name.isNotEmpty && name != 'null' && !names.contains(name)) {
          names.add(name);
        }
      }
    }
    return names.join('、');
  }
  if (decoded is Map) return '';
  final text = _text(decoded);
  return text == 'null' ? '' : text;
}

/// 按分隔符拆 vod_play_from / vod_play_url，但不拆 novel://
/// 正文载荷内部的分隔符：py 书源把整章正文 JSON 直接塞进
/// 选集地址（`第1章$novel://{"title":…,"content":"…#…$$$…"}`），
/// 正文里的 # 与 $$$ 是正文不是选集/线路分隔，旧口径一律
/// split 会把一章截成几段假集、正文解不开。扫描时遇
/// novel://{ 按 JSON 大括号配平（认字符串与转义）整段跳过。
List<String> splitPlayFieldOutsideNovelPayload(String value, String separator) {
  final parts = <String>[];
  var start = 0;
  var i = 0;
  while (i < value.length) {
    if (value.startsWith('novel://{', i)) {
      var depth = 0;
      var inString = false;
      var escaped = false;
      var j = i + 'novel://'.length;
      for (; j < value.length; j++) {
        final ch = value[j];
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (ch == '"') {
            inString = false;
          }
          continue;
        }
        if (ch == '"') {
          inString = true;
        } else if (ch == '{') {
          depth++;
        } else if (ch == '}') {
          depth--;
          if (depth == 0) {
            j++;
            break;
          }
        }
      }
      i = j;
      continue;
    }
    if (value.startsWith(separator, i)) {
      parts.add(value.substring(start, i));
      i += separator.length;
      start = i;
      continue;
    }
    i++;
  }
  parts.add(value.substring(start));
  return parts;
}

DramaSiteDetail parseTvboxDetail(Map<String, dynamic> json) {
  final rows = _rows(json['list']);
  if (rows.isEmpty) {
    throw StateError('详情为空');
  }
  final row = rows.first;
  final vodId = _text(row['vod_id']);
  final title = _text(row['vod_name']);
  final pic = dramaCoverOf(row);
  final flags = splitPlayFieldOutsideNovelPayload(
    _text(row['vod_play_from']),
    '\$\$\$',
  );
  final groups = splitPlayFieldOutsideNovelPayload(
    _text(row['vod_play_url']),
    '\$\$\$',
  );
  final episodes = <DramaSiteEpisode>[];
  for (var g = 0; g < groups.length; g++) {
    final group = groups[g].trim();
    if (group.isEmpty) continue;
    final flag = g < flags.length ? flags[g].trim() : '';
    for (final part in splitPlayFieldOutsideNovelPayload(group, '#')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final dollar = trimmed.indexOf('\$');
      final name = dollar < 0 ? trimmed : trimmed.substring(0, dollar);
      final playId = dollar < 0 ? trimmed : trimmed.substring(dollar + 1);
      if (playId.isEmpty) continue;
      episodes.add(
        DramaSiteEpisode(
          videoId: '$flag\u0001$playId',
          title: groups.length > 1 && flag.isNotEmpty ? '$flag-$name' : name,
          seriesId: vodId,
        ),
      );
    }
  }
  final extra = <String, String>{};
  for (final entry in row.entries) {
    final key = entry.key.toString();
    if (const {
      'vod_id',
      'vod_name',
      'vod_pic',
      'vod_content',
      'vod_play_url',
      'stills',
      'vod_stills',
      'vod_pic_screenshot',
    }.contains(key)) {
      continue;
    }
    final value = _detailExtraText(entry.value);
    if (value.isNotEmpty) extra[key] = value;
  }
  return DramaSiteDetail(
    id: vodId,
    title: title,
    cover: pic.url,
    picHeaders: pic.headers,
    synopsis: _text(row['vod_content']),
    extra: normalizeTvboxDetailExtra(extra),
    stills: parseDetailStills(
      row['stills'] ?? row['vod_stills'] ?? row['vod_pic_screenshot'],
    ),
    episodes: episodes,
  );
}

/// 蜘蛛本地代理回包（py host 的 proxy 动作与 jar 的 jarProxy 共用此形）：
/// {status, mime, bodyBase64, headers?}。base64 解不开时如实抛错。
LocalProxyResponse parseLocalProxyResponse(Map<String, dynamic> json) {
  final encoded = _text(json['bodyBase64']);
  List<int> body;
  try {
    body = base64Decode(encoded);
  } catch (_) {
    throw StateError('本地代理回包的 bodyBase64 解不开');
  }
  final headers = <String, String>{};
  final headerRaw = json['headers'];
  if (headerRaw is Map) {
    for (final entry in headerRaw.entries) {
      headers[entry.key.toString()] = entry.value.toString();
    }
  }
  return LocalProxyResponse(
    status: int.tryParse(_text(json['status'])) ?? 200,
    mime: _text(json['mime']),
    body: body,
    headers: headers,
  );
}

/// 播放地址多候选（同步批 A2 核查补缺）：playerContent 的 url 除
/// 字符串外，TVBox 约定里还有数组形态——[名, 址, 名, 址…] 成对、
/// 纯地址列表、或 [{name, url}…] 对象列表。此前 _text 会把数组
/// 拼成 "[名, 址, …]" 的垃圾串直接播不了，这里归一成候选列表：
/// 第一条作主址，其余作 variants（与换变体/回退链的候选同路）。
List<({String name, String url, Map<String, String> headers})>
playUrlCandidates(Object? raw) {
  if (raw is! List) return const [];
  final objects = <({String name, String url, Map<String, String> headers})>[];
  final strings = <String>[];
  for (final entry in raw) {
    if (entry is Map) {
      final url = _text(
        entry['url'] ?? entry['v'] ?? entry['src'] ?? entry['address'],
      );
      if (url.isEmpty) continue;
      final name = _text(entry['name'] ?? entry['n'] ?? entry['title']);
      // 变体自带 header 不再丢弃（多线路各带 Referer/Cookie）。
      objects.add((
        name: name,
        url: url,
        headers: parseTvboxHeaders({
          'header': entry['header'] ?? entry['headers'],
        }),
      ));
    } else {
      final text = _text(entry);
      if (text.isNotEmpty) strings.add(text);
    }
  }
  if (objects.isNotEmpty) {
    return <({String name, String url, Map<String, String> headers})>[
      for (var i = 0; i < objects.length; i++)
        (
          name: objects[i].name.isEmpty ? '线路${i + 1}' : objects[i].name,
          url: objects[i].url,
          headers: objects[i].headers,
        ),
    ];
  }
  if (strings.isEmpty) return const [];
  bool looksLikeUrl(String text) =>
      text.contains('://') || text.startsWith('//');
  final urlsOnly = strings.every(looksLikeUrl);
  final paired =
      strings.length >= 2 &&
      strings.length.isEven &&
      <int>[
        for (var i = 1; i < strings.length; i += 2) i,
      ].every((i) => looksLikeUrl(strings[i]));
  if (urlsOnly) {
    return <({String name, String url, Map<String, String> headers})>[
      for (var i = 0; i < strings.length; i++)
        (name: '线路${i + 1}', url: strings[i], headers: const {}),
    ];
  }
  if (paired) {
    return <({String name, String url, Map<String, String> headers})>[
      for (var i = 0; i < strings.length; i += 2)
        (name: strings[i], url: strings[i + 1], headers: const {}),
    ];
  }
  // 形状不明时只取像地址的串，宁少勿错。
  final urls = strings.where(looksLikeUrl).toList();
  return <({String name, String url, Map<String, String> headers})>[
    for (var i = 0; i < urls.length; i++)
      (name: '线路${i + 1}', url: urls[i], headers: const {}),
  ];
}

/// playerContent header 四形态归一（dict/JSON 串/单元素列表/
/// "Key: Value" 串），parse 失败兜底时也能先把头拿出来透传。
Map<String, String> parseTvboxHeaders(Map<String, dynamic> json) {
  final headers = <String, String>{};
  // header 形态都认：dict（协议标准）、JSON 字符串（香蕉 H5 等
  // jar 蜘蛛把头拼成 "{\"User-Agent\":…}" 串回，旧解析整批丢掉，
  // 播放不带 Referer/UA 被 CDN 拒、MPV 播放失败）、单元素列表包
  // dict、"Key: Value" 字符串列表/单串（导入 py 常见写法）。
  var headerRaw = json['header'] ?? json['headers'];
  if (headerRaw is List && headerRaw.isNotEmpty && headerRaw.first is Map) {
    headerRaw = headerRaw.first;
  }
  if (headerRaw is String && headerRaw.trim().startsWith('{')) {
    try {
      headerRaw = jsonDecode(headerRaw);
    } catch (_) {
      headerRaw = null;
    }
  }
  if (headerRaw is Map) {
    for (final entry in headerRaw.entries) {
      final value = _text(entry.value);
      if (value.isNotEmpty) headers[entry.key.toString()] = value;
    }
  } else {
    final lines = headerRaw is List
        ? [for (final row in headerRaw) _text(row)]
        : _text(headerRaw).split(RegExp(r'[\r\n]+'));
    for (final line in lines) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final key = line.substring(0, colon).trim();
      final value = line.substring(colon + 1).trim();
      if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
    }
  }
  return headers;
}

DramaPlaySource parseTvboxPlay(Map<String, dynamic> json) {
  final headers = parseTvboxHeaders(json);
  // url 键名兜底：协议是 url，导入蜘蛛也有写 playUrl/video_url/src
  // 的，旧解析只认 url 直接判「没有可播地址」。
  Object? rawUrl;
  for (final key in const [
    'url',
    'playUrl',
    'play_url',
    'video_url',
    'src',
    'address',
    'link',
  ]) {
    final value = json[key];
    if (value is List && value.isNotEmpty) {
      rawUrl = value;
      break;
    }
    if (value is Map && value.isNotEmpty) {
      rawUrl = value;
      break;
    }
    if (value is! List &&
        value is! Map &&
        value != null &&
        _text(value).isNotEmpty) {
      rawUrl = value;
      break;
    }
  }
  var url = '';
  var variants = const <DramaPlayVariant>[];
  void takeCandidates(
    List<({String name, String url, Map<String, String> headers})> candidates,
  ) {
    if (candidates.isEmpty) return;
    url = candidates.first.url;
    headers.addAll(candidates.first.headers);
    variants = <DramaPlayVariant>[
      for (var i = 1; i < candidates.length; i++)
        DramaPlayVariant(
          name: candidates[i].name,
          url: candidates[i].url,
          headers: candidates[i].headers,
        ),
    ];
  }

  if (rawUrl is List) {
    takeCandidates(playUrlCandidates(rawUrl));
  } else if (rawUrl is Map) {
    takeCandidates(playUrlCandidates([rawUrl]));
  } else {
    url = _text(rawUrl);
    // url 是 JSON 数组串（"[\"720P\",\"https://…\"]"）：解开按
    // 数组形态归一，别把整串当地址。
    if (url.startsWith('[')) {
      try {
        final decoded = jsonDecode(url);
        if (decoded is List) {
          url = '';
          takeCandidates(playUrlCandidates(decoded));
        }
      } catch (_) {
        // 解不开就保留原串，下游形态检查如实报失败。
      }
    }
    // url 是详情集表形态 "720P$https://…#1080P$https://…"：取第一
    // 条的地址段。只在整串不是地址本身时才拆，签名直链里的 $ 不动。
    if (url.isNotEmpty &&
        !RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(url) &&
        !url.startsWith('//')) {
      final dollar = url.indexOf(r'$');
      if (dollar > 0) {
        final rest = url.substring(dollar + 1).split('#').first.trim();
        if (rest.contains('://') || rest.startsWith('//')) url = rest;
      }
    }
  }
  // py 书源/漫画源正文形态直认（2026-12-20 用户报小说区 py
  // 直接不支持小说阅读）：playerContent 把正文放 content/text/
  // body 字段、或 url 本身就是正文纯文本/图址串时，组 novel://
  // /pics:// 载荷直达阅读器，不再按 parse=1 判死走嗅探。
  final bodyText = _text(json['content']).isNotEmpty
      ? _text(json['content'])
      : _text(json['text']).isNotEmpty
      ? _text(json['text'])
      : _text(json['body']);
  if (bodyText.isNotEmpty && (url.isEmpty || _text(json['parse']) == '1')) {
    return DramaPlaySource(
      url:
          'novel://${jsonEncode({'title': _text(json['title']), 'content': bodyText})}',
      headers: headers,
      subs: parseExternalSubtitles(json['subs']),
    );
  }
  if (url.isNotEmpty && !url.contains('://') && !url.startsWith('//')) {
    final images = splitComicImageUrls(url);
    if (images != null && images.isNotEmpty) {
      return DramaPlaySource(
        url: 'pics://${images.join('&&')}',
        headers: headers,
        subs: parseExternalSubtitles(json['subs']),
      );
    }
    final looksLikeText =
        url.contains('\n') ||
        RegExp(r'[\u4e00-\u9fff]').hasMatch(url) && url.length > 40;
    if (looksLikeText) {
      return DramaPlaySource(
        url:
            'novel://${jsonEncode({'title': _text(json['title']), 'content': url})}',
        headers: headers,
        subs: parseExternalSubtitles(json['subs']),
      );
    }
  }
  // parse=1 但 url 本身是图/音频直链（8k 图集每张 web:图址）：
  // 直认 pics/音频，不进嗅探判死。
  if (RegExp(
    r'\.(?:jpe?g|png|webp|gif|avif)(?:\?[^#]*)?$',
    caseSensitive: false,
  ).hasMatch(url)) {
    return DramaPlaySource(
      url: 'pics://$url',
      headers: headers,
      subs: parseExternalSubtitles(json['subs']),
    );
  }
  if (url.isEmpty) {
    throw StateError('该集没有可播地址');
  }
  // parse=1 是「回的是播放页、要壳嗅探」；但不少导入蜘蛛 parse 恒
  // 写 1、url 却已是直链/本地代理地址（proxy://、.m3u8/.mp4 等），
  // 旧口径一律判死。地址本身可直播就放行，真播放页仍抛给解析兜底。
  final hasDrm =
      _text(json['drm']).isNotEmpty ||
      _text(json['clearkey']).isNotEmpty ||
      _text(json['key']).isNotEmpty;
  if (_text(json['parse']) == '1' && !_looksDirectPlayUrl(url) && !hasDrm) {
    throw StateError('该集需要壳解析，当前播放合同只支持直链');
  }
  return DramaPlaySource(
    url: url,
    headers: headers,
    variants: variants,
    // 外挂字幕（A8）：playerContent 的 subs 在此归一，全引擎站共用。
    subs: parseExternalSubtitles(json['subs']),
  );
}

/// 地址本身是不是可直播形态（本地代理/磁力等异 scheme、或路径带
/// 媒体后缀）：parse=1 时据此决定放行还是走解析兜底。
bool _looksDirectPlayUrl(String url) {
  final lower = url.trim().toLowerCase();
  if (lower.startsWith('proxy://') ||
      // py 书源/漫画源的阅读载荷本身就是产物，parse 恒写 1
      // 也不能判死走嗅探（嗅探只会把正文/图集当网页丢掉）。
      lower.startsWith('novel://') ||
      lower.startsWith('pics://') ||
      lower.startsWith('magnet:') ||
      lower.startsWith('ed2k://') ||
      lower.startsWith('thunder://') ||
      lower.startsWith('ftp://')) {
    return true;
  }
  final path = lower.split(RegExp(r'[?#;]')).first;
  return const [
    '.m3u8',
    '.mp4',
    '.mkv',
    '.flv',
    '.mov',
    '.ts',
    '.mpd',
    '.mp3',
    '.aac',
  ].any(path.endsWith);
}

/// parseTvboxPlay + 解析兜底：parse=1/播放页地址时先走 MacCMS
/// player_aaaa 直解，再走通用静态嗅探（页面直链提取 + iframe
/// 递归，见 web_sniff.dart）；嗅探候选其余作 variants，Referer
/// 缺省补播放页。全失败回原错误/原址，不假装成功。
/// [sniffer] 仅供单测注入。
Future<DramaPlaySource> parseTvboxPlayResolved(
  Map<String, dynamic> json, {
  String pageUrl = '',
  Future<List<String>> Function(String url, Map<String, String> headers)?
  sniffer,
  Future<String> Function(String url, Map<String, String> headers)? htmlFetcher,
}) async {
  final cover = _text(json['pic']);
  final headers = parseTvboxHeaders(json);
  final sniff =
      sniffer ??
      (String url, Map<String, String> h) =>
          sniffPlayPageMedia(url, headers: h);

  Future<DramaPlaySource?> resolvePage(
    String candidate, {
    List<DramaPlayVariant> variants = const [],
    List<ExternalSubtitle> subs = const [],
  }) async {
    if (!candidate.startsWith('http')) return null;
    if (isMacCmsPlayUrl(candidate)) {
      final url = await resolveMacCmsPlayPage(
        candidate,
        coverUrl: cover,
        headers: headers,
      );
      if (url.isNotEmpty) {
        return DramaPlaySource(
          url: url,
          headers: headers,
          variants: variants,
          subs: subs,
        );
      }
    }
    final found = await sniff(candidate, headers);
    if (found.isEmpty) {
      // 播放器支持阅读（2026-12-20 用户令进播放器也要播放器
      // 支持阅读）：parse=1 的页嗅不到媒体时抓页抽正文/图集，
      // 组 novel:// / pics:// 载荷，播放器改道阅读器/看图页，
      // 不再报需要壳解析只支持直链。门槛防视频播放页菜单误判：
      // 正文够长才认小说，图够多且正文短才认漫画。
      final html = await sniffPageHtml(
        candidate,
        headers: headers,
        fetcher: htmlFetcher,
      );
      if (html.isNotEmpty) {
        final text = extractNovelTextFromHtml(html);
        final images = extractComicImageUrlsFromHtml(html, candidate);
        if (text.length >= 100 && looksLikeNovelText(text)) {
          return DramaPlaySource(
            url:
                'novel://${jsonEncode({'title': _text(json['title']), 'content': text})}',
            headers: headers,
            variants: variants,
            subs: subs,
          );
        }
        if (images.length >= 3) {
          return DramaPlaySource(
            url: 'pics://${images.join('&&')}',
            headers: headers,
            variants: variants,
            subs: subs,
          );
        }
      }
      return null;
    }
    final merged = <String, String>{
      if (!headers.keys.any((k) => k.toLowerCase() == 'referer'))
        'Referer': candidate,
      ...headers,
    };
    return DramaPlaySource(
      url: found.first,
      headers: merged,
      variants: [
        for (var i = 1; i < found.length; i++)
          DramaPlayVariant(name: '嗅探${i + 1}', url: found[i]),
        ...variants,
      ],
      subs: subs,
    );
  }

  try {
    final source = parseTvboxPlay(json);
    // 地址本身是播放页（MacCMS 或 parse 未声明的网页播放器页）：
    // 直解/嗅探，解不出保留原址（不比现在更差）。
    if (source.url.startsWith('http') && !_looksDirectPlayUrl(source.url)) {
      final resolved = await resolvePage(
        source.url,
        variants: source.variants,
        subs: source.subs,
      );
      if (resolved != null) return resolved;
    }
    return source;
  } on StateError {
    // 章节页地址优先认 playerContent 回的 url（春色集 id 是相对
    // 路径、只有回的 url 带 host），其次集 id 剥 web: 前缀
    // （8k「开始阅读$web:https://…」）。解不出把章节页与头
    // 随错误带给阅读器取章链抽正文/WebView 兜底，不再丢地址。
    final fromJson = stripWebPlayPrefix(_text(json['url']));
    final fromPage = stripWebPlayPrefix(pageUrl);
    final candidate = fromJson.startsWith('http')
        ? fromJson
        : fromPage.startsWith('http')
        ? fromPage
        : '';
    if (candidate.isEmpty) rethrow;
    final resolved = await resolvePage(candidate);
    if (resolved != null) return resolved;
    throw ShellParseNeededError(candidate, headers: headers);
  }
}

class PySiteContentClient extends DramaSiteContentClient
    implements LocalProxyCapable {
  PySiteContentClient(this.pyPath, {this.ext = '', this.siteKey = ''});

  final String pyPath;
  final String ext;

  /// 站点注册 id：py 桥注入 self.net 的同时靠它生成 proxyUrl
  /// （proxy://do=py&siteKey=…），本地代理按 siteKey 分发回本站
  /// proxy/localProxy。不传则蜘蛛生成的代理地址回不了站。
  final String siteKey;

  Future<Map<String, dynamic>> _call(Map<String, dynamic> request) =>
      PyBridge.call(pyPath, {...request, 'extend': ext, 'siteKey': siteKey});

  /// 首页分类/列表缓存（12.95 py 加载失败韧性）：catalog 连接被
  /// 远端断开时先重试一轮，仍失败回退首页缓存列表不整页报错；
  /// 分类取不到回退上次分类。真死的站由源检测判死口径处理，
  /// 这里只兜瞬时抖动。
  static final Map<String, List<DramaSiteCategory>> _categoryCache = {};
  static final Map<String, List<DramaSiteItem>> _homeItemCache = {};

  @override
  Future<List<DramaSiteCategory>> categories() async {
    try {
      final home = await _call({'action': 'categories'});
      final categories = parseTvboxCategories(home);
      _categoryCache[pyPath] = categories;
      final items = parseTvboxItems(home);
      if (items.isNotEmpty) _homeItemCache[pyPath] = items;
      return categories;
    } catch (_) {
      final cached = _categoryCache[pyPath];
      if (cached != null && cached.isNotEmpty) return cached;
      rethrow;
    }
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final json = await _call({
          'action': 'catalog',
          'category': categoryId == 'all' ? '' : categoryId,
          'page': page,
        });
        final result = parseTvboxCatalog(json);
        if (page == 1 && result.items.isNotEmpty) {
          _homeItemCache[pyPath] = result.items;
        }
        return result;
      } catch (error) {
        lastError = error;
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 600));
        }
      }
    }
    final cached = _homeItemCache[pyPath];
    if (page == 1 && cached != null && cached.isNotEmpty) {
      return DramaSiteCatalogPage(items: cached, hasMore: false);
    }
    throw lastError ?? StateError('列表加载失败');
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final json = await _call({'action': 'detail', 'vodId': seriesId});
    return parseTvboxDetail(json);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    final json = await _call({'action': 'search', 'query': query, 'page': 1});
    return parseTvboxItems(json);
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final parts = episode.videoId.split('\u0001');
    if (parts.length < 2) {
      throw StateError('选集缺少播放线路信息');
    }
    final playId = parts.sublist(1).join('\u0001');
    final json = await _call({
      'action': 'resolve',
      'flag': parts[0],
      'playId': playId,
    });
    return parseTvboxPlayResolved(json, pageUrl: playId);
  }

  @override
  Future<LocalProxyResponse?> localProxy(Uri uri) async {
    final json = await _call({'action': 'proxy', 'param': uri.queryParameters});
    return parseLocalProxyResponse(json);
  }
}

class JsSiteContentClient extends DramaSiteContentClient
    implements LocalProxyCapable {
  JsSiteContentClient(
    this.script, {
    this.siteKey = '',
    this.form = JsSpiderForm.classic,
    this.registryId = '',
    this.ext = '',
    this.libDir = '',
    this.vpmEngineModuleId = '',
    this.vpmEngineApi = '',
  });

  final String script;

  /// 路由型接口里挑哪个站（`meta.key`）。经典蜘蛛为空串。
  final String siteKey;

  final JsSpiderForm form;

  /// 登记表条目 id：dr3 源的 `ctx.getProxyUrl()` 靠它生成
  /// `proxy://do=js&siteKey=<登记 id>`，封面/播放列表请求
  /// 才能按站分发回本站 proxy 钩子。不传则封面代理回不了站
  /// （播放会话仍可走，因为客户端在手边）。
  final String registryId;

  /// 蜘蛛 ext（TVBox 配置里给的扩展参数），dr3 `init(ctx, ext)` 用。
  final String ext;

  /// _lib/worker 依赖目录（市场源包随源落盘）：注入模块
  /// 注册表解析相对 import，dr3 ctx.lib 同路。
  final String libDir;

  /// vpm 引擎模块源（dr引擎/猫源引擎 registerSource 登记）：
  /// 非空时调用走宿主 engineCall，不跑本地 JS。
  final String vpmEngineModuleId;
  final String vpmEngineApi;

  bool get _vpmEngineForm => vpmEngineModuleId.isNotEmpty;

  Future<Map<String, dynamic>> _vpm(
    String operation, {
    String tid = '',
    int page = 1,
    String query = '',
    String vodId = '',
    String flag = '',
    String playId = '',
    Map<String, String> params = const {},
  }) => vpmEngineCall(
    moduleId: vpmEngineModuleId,
    api: vpmEngineApi,
    extension: ext,
    operation: operation,
    tid: tid,
    page: page,
    query: query,
    vodId: vodId,
    flag: flag,
    playId: playId,
    params: params,
  );

  String? _scriptWithLibCache;

  /// 源脚本 + _lib 注册表前导（相对 import 改写 require）。
  String get _scriptWithLib {
    if (libDir.isEmpty) return script;
    final cached = _scriptWithLibCache;
    if (cached != null) return cached;
    final modules = <String, String>{};
    try {
      final dir = Directory(libDir);
      if (dir.existsSync()) {
        for (final entity in dir.listSync()) {
          if (entity is File && entity.path.endsWith('.js')) {
            modules[entity.path.split('/').last] = entity.readAsStringSync();
          }
        }
      }
    } catch (_) {}
    final out = modules.isEmpty
        ? script
        : '${buildModuleRegistryPrelude(modules)}\n'
              '${rewriteEsmImports(script)}';
    _scriptWithLibCache = out;
    return out;
  }

  bool get _serverForm => form == JsSpiderForm.catvodServer;

  bool get _xptvForm => form == JsSpiderForm.xptv;

  /// dr3 形态按源码再认一遍：补丁前导入的 dr3 源登记表里存的
  /// 是 unknown/classic，不按源码识别就得让用户删了重导。
  bool get _dr3Form => form == JsSpiderForm.dr3 || isDr3SpiderScript(script);

  /// dr2/ds 规则形态同理按源码再认一遍：补丁前导入的规则源
  /// 登记表里存的是 drRule/unknown，不按源码识别就得删了重导，
  /// 且旧链路落经典驱动必报 does not provide categoryContent。
  bool get _drRuleForm => form == JsSpiderForm.drRule || isDrRuleScript(script);

  Future<Map<String, dynamic>> _drRule(
    String operation, {
    String tid = '',
    int page = 1,
    String query = '',
    String vodId = '',
    String flag = '',
    String playId = '',
  }) => callDrRuleSpider(
    script: _scriptWithLib,
    operation: operation,
    tid: tid,
    page: page,
    query: query,
    vodId: vodId,
    flag: flag,
    playId: playId,
    ext: ext,
  );

  /// 听书插件包（ShunSources/ebook）：整包源码 + siteKey 挑源，
  /// 分类/列表/详情/取流走 js_shun_runtime 映射 TVBox 形状，
  /// 听书区详情目录与番茄听书播放器、记忆播放直接吃。
  bool get _shunForm =>
      form == JsSpiderForm.shunAudio || looksLikeShunScript(script);

  Future<Map<String, dynamic>> _shun(
    String operation, {
    String tid = '',
    int page = 1,
    String query = '',
    String vodId = '',
    String playId = '',
  }) => callShunSource(
    script: _scriptWithLib,
    sourceId: siteKey,
    operation: operation,
    tid: tid,
    page: page,
    query: query,
    vodId: vodId,
    playId: playId,
    registryId: registryId,
    timeoutMs: operation == 'detail' ? 120000 : 60000,
  );

  Future<Map<String, dynamic>> _dr3(
    String operation, {
    String tid = '',
    int page = 1,
    String query = '',
    String vodId = '',
    String flag = '',
    String playId = '',
    Map<String, String> params = const {},
  }) {
    final proxyKey = registryId.isNotEmpty ? registryId : siteKey;
    return callDr3Spider(
      script: _scriptWithLib,
      operation: operation,
      tid: tid,
      page: page,
      query: query,
      vodId: vodId,
      flag: flag,
      playId: playId,
      params: params,
      proxyBase: proxyKey.isEmpty
          ? 'proxy://do=js'
          : 'proxy://do=js&siteKey=${Uri.encodeQueryComponent(proxyKey)}',
      ext: ext,
    );
  }

  // ---- XPTV 单站蜘蛛映射 ----
  // getConfig.tabs 即分类，tab.ext 须原样回传 getCards：ext 编进
  // categoryId（base64url JSON），无状态跨页。卡片 ext 同理编进
  // vod_id 回传 getTracks，track ext 编进 playId 回传 getPlayinfo。
  static String _xptvEncode(Object? value) =>
      'xptv:${base64Url.encode(utf8.encode(jsonEncode(value ?? const {})))}';

  static Map<String, dynamic> _xptvDecode(String text) {
    if (!text.startsWith('xptv:')) return const {};
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(text.substring(5))),
      );
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return const {};
  }

  Future<Map<String, dynamic>> _xptv(
    String action, [
    Map<String, dynamic> ext = const {},
  ]) => callXptvSpider(script: _scriptWithLib, action: action, ext: ext);

  /// getCards/search 的卡片表归一：vod_id 换成 ext 编码（详情回传用），
  /// 其余字段与 TVBox 列表同名直接走 parseTvboxItems。
  Map<String, dynamic> _xptvCardsJson(Map<String, dynamic> json) {
    final rows = _rows(json['list']);
    return {
      'list': [
        for (final row in rows)
          () {
            // 别名键封面也带上（只带 vod_pic 时 pic/thumb_url
            // 形态的卡进详情就没封面）；头表随编码走详情回填。
            final pic = dramaCoverOf(row);
            return {
              ...row,
              'vod_id': _xptvEncode({
                'vod_id': _text(row['vod_id']),
                'vod_name': _text(row['vod_name']),
                'vod_pic': pic.url,
                if (pic.headers.isNotEmpty) 'pic_headers': pic.headers,
                'ext': row['ext'],
              }),
            };
          }(),
      ],
    };
  }

  bool _inited = false;

  /// Node 风格 JS 源（require/module.exports/Buffer/process）拼
  /// Node 兼容垫片再跑；普通源原样，垫片不进普通源免得改全局。
  String get _plainScript => isNodeStyleScript(_scriptWithLib)
      ? '$nodeCompatPrelude\n$_scriptWithLib'
      : _scriptWithLib;

  /// 路由型接口按 TVBox 协议先打一次 `/init`（不少包在里面做鉴权/预热），
  /// 失败不算致命——直接往下走，真取不到数再报。
  Future<void> _ensureInit() async {
    if (!_serverForm || _inited) return;
    _inited = true;
    try {
      await _route('/init', const {});
    } catch (_) {}
  }

  Future<Map<String, dynamic>> _route(
    String path,
    Map<String, dynamic> body,
  ) async {
    return callCatVodRoute(
      script: _scriptWithLib,
      siteKey: siteKey,
      route: path,
      body: body,
    );
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    if (_vpmEngineForm) {
      return parseTvboxCategories(await _vpm('home'));
    }
    if (_xptvForm) {
      final config = await _xptv('getConfig');
      final cats = [
        for (final tab in xptvCategories(config))
          if (_text(tab['name']).isNotEmpty)
            DramaSiteCategory(_xptvEncode(tab['ext']), _text(tab['name'])),
      ];
      return cats.isEmpty ? const [DramaSiteCategory('all', '全部')] : cats;
    }
    if (_serverForm) {
      await _ensureInit();
      return parseTvboxCategories(await _route('/home', const {}));
    }
    if (_shunForm) {
      return parseTvboxCategories(await _shun('home'));
    }
    if (_dr3Form) {
      return parseTvboxCategories(await _dr3('home'));
    }
    if (_drRuleForm) {
      return parseTvboxCategories(await _drRule('home'));
    }
    final home = await JsBridge.run(script: _plainScript, operation: 'home');
    return parseTvboxCategories(home);
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    if (_vpmEngineForm) {
      if (categoryId == 'all' || categoryId.isEmpty) {
        final items = parseTvboxItems(await _vpm('home'));
        return DramaSiteCatalogPage(items: items, hasMore: false);
      }
      return parseTvboxCatalog(
        await _vpm('category', tid: categoryId, page: page),
      );
    }
    if (_xptvForm) {
      final ext = _xptvDecode(categoryId);
      final json = await _xptv('getCards', {...ext, 'page': page});
      final items = parseTvboxItems(_xptvCardsJson(json));
      // XPTV 不回 pagecount：本页有货就允许翻下一页，空页自然停。
      return DramaSiteCatalogPage(items: items, hasMore: items.isNotEmpty);
    }
    if (_serverForm) {
      await _ensureInit();
      return parseTvboxCatalog(
        await _route('/category', {
          'id': categoryId == 'all' ? '' : categoryId,
          'page': '$page',
          'filters': const <String, String>{},
        }),
      );
    }
    if (_shunForm) {
      if (categoryId == 'all' || categoryId.isEmpty) {
        final home = await _shun('home');
        return DramaSiteCatalogPage(
          items: parseTvboxItems(home),
          hasMore: false,
        );
      }
      return parseTvboxCatalog(
        await _shun('category', tid: categoryId, page: page),
      );
    }
    if (_dr3Form) {
      // 「全部」没有对应分类 id：走 homeVod 首页推荐列表。
      if (categoryId == 'all' || categoryId.isEmpty) {
        final items = parseTvboxItems(await _dr3('homeVod'));
        return DramaSiteCatalogPage(items: items, hasMore: false);
      }
      return parseTvboxCatalog(
        await _dr3('category', tid: categoryId, page: page),
      );
    }
    if (_drRuleForm) {
      if (categoryId == 'all' || categoryId.isEmpty) {
        final items = parseTvboxItems(await _drRule('homeVod'));
        return DramaSiteCatalogPage(items: items, hasMore: false);
      }
      return parseTvboxCatalog(
        await _drRule('category', tid: categoryId, page: page),
      );
    }
    final json = await JsBridge.run(
      script: _plainScript,
      operation: 'category',
      tid: categoryId == 'all' ? '' : categoryId,
      page: page,
    );
    return parseTvboxCatalog(json);
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    if (_vpmEngineForm) {
      return parseTvboxDetail(await _vpm('detail', vodId: seriesId));
    }
    if (_xptvForm) {
      final card = _xptvDecode(seriesId);
      final ext = card['ext'];
      final json = await _xptv(
        'getTracks',
        ext is Map ? Map<String, dynamic>.from(ext) : const {},
      );
      final flags = <String>[];
      final groups = <String>[];
      for (final group in _rows(json['list'])) {
        final tracks = _rows(group['tracks']);
        if (tracks.isEmpty) continue;
        flags.add(_text(group['title']).isEmpty ? '播放' : _text(group['title']));
        groups.add(
          [
            for (final track in tracks)
              '${_text(track['name']).isEmpty ? '播放' : _text(track['name'])}\$'
                  '${_xptvEncode({'ext': track['ext'], 'pan': _text(track['pan'])})}',
          ].join('#'),
        );
      }
      if (groups.isEmpty) {
        throw StateError('XPTV 蜘蛛详情没有线路（getTracks 回空）');
      }
      final pic = dramaCoverOf(card);
      return parseTvboxDetail({
        'list': [
          {
            'vod_id': seriesId,
            'vod_name': _text(card['vod_name']),
            'vod_pic': pic.url,
            if (pic.headers.isNotEmpty) 'pic_headers': pic.headers,
            'vod_play_from': flags.join('\$\$\$'),
            'vod_play_url': groups.join('\$\$\$'),
          },
        ],
      });
    }
    if (_serverForm) {
      await _ensureInit();
      try {
        return parseTvboxDetail(
          await _route('/detail', {
            'id': [seriesId],
          }),
        );
      } catch (_) {
        // 打包型猫源（XPTV bundle 的 jable 等）detail 入参认字符串 id，
        // 数组形态直接抛错：换字符串再试一次，两次都失败抛第二次的诊断。
        return parseTvboxDetail(await _route('/detail', {'id': seriesId}));
      }
    }
    if (_shunForm) {
      return parseTvboxDetail(await _shun('detail', vodId: seriesId));
    }
    if (_dr3Form) {
      return parseTvboxDetail(await _dr3('detail', vodId: seriesId));
    }
    if (_drRuleForm) {
      return parseTvboxDetail(await _drRule('detail', vodId: seriesId));
    }
    final json = await JsBridge.run(
      script: _plainScript,
      operation: 'detail',
      vodId: seriesId,
    );
    return parseTvboxDetail(json);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    if (_vpmEngineForm) {
      return parseTvboxItems(await _vpm('search', query: query, page: 1));
    }
    if (_xptvForm) {
      final json = await _xptv('search', {'text': query, 'page': 1});
      return parseTvboxItems(_xptvCardsJson(json));
    }
    if (_serverForm) {
      await _ensureInit();
      return parseTvboxItems(
        await _route('/search', {'wd': query, 'page': '1'}),
      );
    }
    if (_shunForm) {
      return parseTvboxItems(await _shun('search', query: query, page: 1));
    }
    if (_dr3Form) {
      return parseTvboxItems(await _dr3('search', query: query, page: 1));
    }
    if (_drRuleForm) {
      return parseTvboxItems(await _drRule('search', query: query, page: 1));
    }
    final json = await JsBridge.run(
      script: _plainScript,
      operation: 'search',
      query: query,
      page: 1,
    );
    return parseTvboxItems(json);
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final parts = episode.videoId.split('\u0001');
    if (parts.length < 2) {
      throw StateError('选集缺少播放线路信息');
    }
    final playId = parts.sublist(1).join('\u0001');
    if (_vpmEngineForm) {
      return parseTvboxPlayResolved(
        await _vpm('player', flag: parts[0], playId: playId),
        pageUrl: playId,
      );
    }
    if (_xptvForm) {
      final track = _xptvDecode(playId);
      final pan = _text(track['pan']);
      if (pan.isNotEmpty) {
        throw StateError('该集是网盘分享链接，不走直链播放：$pan');
      }
      final ext = track['ext'];
      final json = await _xptv(
        'getPlayinfo',
        ext is Map ? Map<String, dynamic>.from(ext) : const {},
      );
      final urls = json['urls'];
      final headersRaw = json['headers'];
      return parseTvboxPlayResolved({
        'url': urls is List ? urls : _text(urls),
        'header': headersRaw is List && headersRaw.isNotEmpty
            ? headersRaw.first
            : headersRaw,
      });
    }
    if (_serverForm) {
      await _ensureInit();
      return parseTvboxPlayResolved(
        await _route('/play', {'flag': parts[0], 'id': playId}),
        pageUrl: playId,
      );
    }
    if (_shunForm) {
      return parseTvboxPlayResolved(
        await _shun('play', playId: playId),
        pageUrl: playId,
      );
    }
    if (_dr3Form) {
      return parseTvboxPlayResolved(
        await _dr3('play', flag: parts[0], playId: playId),
        pageUrl: playId,
      );
    }
    if (_drRuleForm) {
      return parseTvboxPlayResolved(
        await _drRule('play', flag: parts[0], playId: playId),
        pageUrl: playId,
      );
    }
    final json = await JsBridge.run(
      script: _plainScript,
      operation: 'player',
      flag: parts[0],
      playId: playId,
    );
    return parseTvboxPlayResolved(json, pageUrl: playId);
  }

  @override
  Future<LocalProxyResponse?> localProxy(Uri uri) async {
    // 路由型接口的本地代理是 `app.get('/proxy/:a/:b/…')` 那种路径参数
    // 形态，壳这边还没有对应的转接口径：如实回「未实现」，不拿空包糊弄。
    if (_serverForm || _xptvForm || _drRuleForm) return null;
    // 源检测探流会把 proxy:// 地址原样传进来：整串即查询，
    // Uri.queryParameters 解析不到，先抽查询串再拆参数。
    var params = uri.queryParameters;
    if (params.isEmpty) {
      final query = proxySchemeQuery(uri.toString());
      if (query != null && query.isNotEmpty) {
        params = Uri.splitQueryString(query);
      }
    }
    if (_vpmEngineForm) {
      return parseLocalProxyResponse(await _vpm('proxy', params: params));
    }
    if (_dr3Form) {
      // dr3 proxy 元组已在驱动层归一成 {status,mime,bodyBase64,headers}。
      // 查询串原样透传（含 do/siteKey 分发参数，源只认 do2/url）。
      final json = await _dr3('proxy', params: params);
      return parseLocalProxyResponse(json);
    }
    Map<String, dynamic> json;
    try {
      json = await JsBridge.run(
        script: _plainScript,
        operation: 'proxy',
        params: params,
      );
    } on StateError catch (error) {
      // 脚本根本没定义 localProxy：按“未实现”回空，让调用方
      // （drama_site_play 的会话转接）报统一的未实现错误，
      // 而不是把引擎的缺函数报错当成代理执行失败。
      if (error.message.contains('does not provide localProxy')) {
        return null;
      }
      rethrow;
    }
    return parseLocalProxyResponse(json);
  }
}

class JarSiteContentClient extends DramaSiteContentClient
    implements LocalProxyCapable {
  JarSiteContentClient(this.spec);

  final JarSiteSpec spec;

  @override
  Future<List<DramaSiteCategory>> categories() async {
    final home = await JarBridge.callJson(spec, 'homeContent', {
      'filter': true,
    });
    return parseTvboxCategories(home);
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    if (categoryId == 'all') {
      final json = await JarBridge.callJson(spec, 'homeVideoContent');
      return DramaSiteCatalogPage(items: parseTvboxItems(json), hasMore: false);
    }
    final json = await JarBridge.callJson(spec, 'categoryContent', {
      'tid': categoryId,
      'pg': '$page',
      'filter': true,
      'extend': <String, dynamic>{},
    });
    return parseTvboxCatalog(json);
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final json = await JarBridge.callJson(spec, 'detailContent', {
      'ids': [seriesId],
    });
    return parseTvboxDetail(json);
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    final json = await JarBridge.callJson(spec, 'searchContent', {
      'key': query,
      'quick': false,
      'pg': '1',
    });
    return parseTvboxItems(json);
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    final parts = episode.videoId.split('\u0001');
    if (parts.length < 2) {
      throw StateError('选集缺少播放线路信息');
    }
    final playId = parts.sublist(1).join('\u0001');
    final json = await JarBridge.callJson(spec, 'playerContent', {
      'flag': parts[0],
      'id': playId,
      'vipFlags': <String>[],
    });
    return parseTvboxPlayResolved(json, pageUrl: playId);
  }

  @override
  Future<LocalProxyResponse?> localProxy(Uri uri) async {
    final json = await JarBridge.jarProxy(spec, uri.queryParameters);
    return parseLocalProxyResponse(json);
  }
}
