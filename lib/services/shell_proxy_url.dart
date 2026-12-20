import 'dart:convert';
import 'dart:typed_data';

/// 旧壳本地代理地址解包：jar 蜘蛛常把封面/图片包成
/// `http://127.0.0.1:9978/proxy?type=img&site=<站>&p=<base64 JSON>`，
/// 其中 `p` 解开是 `{"u": <真实图片地址>, "r": <Referer>, "s": <站>}`。
/// 本应用里 9978 端口没有服务在听，这类地址直接交给图片组件永远
/// 加载失败（棕色占位图）；解包后用真实地址 + Referer 直取。
/// 非壳代理地址、解不开的地址一律返回 null，调用方原样用原地址。
({String url, Map<String, String> headers})? unwrapShellProxyUrl(
  String raw,
) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return null;
  if (uri.host != '127.0.0.1' &&
      uri.host != 'localhost' &&
      uri.host != '::1' &&
      uri.host != '[::1]') {
    return null;
  }
  if (!uri.path.contains('proxy')) return null;
  final packed = uri.queryParameters['p'];
  if (packed == null || packed.isEmpty) return null;
  final decoded = _decodePayload(packed);
  if (decoded == null) return null;
  final target = decoded['u'];
  if (target is! String || target.isEmpty) return null;
  if (!target.startsWith('http://') && !target.startsWith('https://')) {
    return null;
  }
  final headers = <String, String>{};
  final referer = decoded['r'];
  if (referer is String && referer.isNotEmpty) {
    headers['Referer'] = referer;
  }
  return (url: target, headers: headers);
}

Map<String, dynamic>? _decodePayload(String packed) {  for (final candidate in _base64Candidates(packed)) {
    try {
      final text = utf8.decode(base64.decode(candidate));
      final parsed = jsonDecode(text);
      if (parsed is Map<String, dynamic>) return parsed;
      if (parsed is Map) {
        return {
          for (final entry in parsed.entries)
            entry.key.toString(): entry.value,
        };
      }
    } catch (_) {
      // 换一种 base64 形态再试。
    }
  }
  return null;
}

/// base64 的几种写法都试一遍：标准 / URL 安全、带 / 不带补位；
/// 查询串里 `+` 可能被转成空格，也还原回去再试。
List<String> _base64Candidates(String packed) {
  final out = <String>[];
  void add(String value) {
    if (value.isNotEmpty && !out.contains(value)) out.add(value);
  }

  for (final base in [packed, packed.replaceAll(' ', '+')]) {
    add(base);
    add(base.replaceAll('-', '+').replaceAll('_', '/'));
  }
  final normalized = <String>[];
  for (final value in out) {
    var v = value;
    final pad = (4 - v.length % 4) % 4;
    if (pad > 0) v += '=' * pad;
    normalized.add(v);
  }
  return [...out, ...normalized];
}

/// 打包一条本地代理取图载荷：`{"u": 真实地址, "r": Referer}` 的
/// URL 安全 base64（无补位），与 [unwrapShellProxyUrl] 互为逆操作。
/// 本地代理的 /proxy?p= 入口收到后带 Referer 与图片 Accept 头取回
/// （见 LocalMediaProxy._serveProxiedFetch）。
String packShellProxyPayload(String url, {String? referer}) {
  final payload = <String, String>{'u': url};
  if (referer != null && referer.isNotEmpty) payload['r'] = referer;
  return base64Url
      .encode(utf8.encode(jsonEncode(payload)))
      .replaceAll('=', '');
}

bool _isLoopbackHost(String host) =>
    host == '127.0.0.1' ||
    host == 'localhost' ||
    host == '::1' ||
    host == '[::1]';


/// 海阔图片后缀标记：官方 GlideUtil 的图片地址协议（`@Referer=` /
/// `@User-Agent=` / `@Cookie=` / `@headers={JSON}` / `@js=`），外加
/// `#originalSize#` 这类旗标。真库里 977 条规则用这套给封面补请求头
/// （2026-12-07 指南 3.7）。壳里以前只剥 `@headers=` 一种，其余后缀
/// 原样进图片 URL → 图床 404 或被拒 → 封面空白。
const _hikerPicSuffixMarkers = <String>[
  '@headers=',
  '@Referer=',
  '@User-Agent=',
  '@Cookie=',
  '@js=',
];

/// 拆海阔图片地址：`base@Referer=…@headers={…}` → 本体 + 请求头表。
///
/// - `@headers={JSON}` 里的键值逐项进头表（同键以后出现的为准）；
/// - `@Referer=` / `@User-Agent=` / `@Cookie=` 进同名头；
/// - `@js=` 是 Glide 侧字节加工脚本，壳里不执行（如实忽略，地址仍剥干净）；
/// - `#originalSize#` / `#ignoreImg=true#` 等 `#旗标#` 一并剥掉。
///
/// 没有后缀时原样返回，headers 为空表。
({String url, Map<String, String> headers}) splitHikerPicSuffix(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return (url: '', headers: const {});
  // 图片旗标：只剥不影响取址的那几个。
  for (final flag in const ['#originalSize#', '#ignoreVideo=true#']) {
    text = text.replaceAll(flag, '');
  }
  if (text.contains('#ignoreImg=true#')) {
    return (url: '', headers: const {});
  }
  final headers = <String, String>{};
  var first = -1;
  for (final marker in _hikerPicSuffixMarkers) {
    final index = text.indexOf(marker);
    if (index > 0 && (first < 0 || index < first)) first = index;
  }
  if (first <= 0) return (url: text, headers: headers);
  final base = text.substring(0, first);
  var rest = text.substring(first);
  while (rest.isNotEmpty) {
    String? matched;
    for (final marker in _hikerPicSuffixMarkers) {
      if (rest.startsWith(marker)) {
        matched = marker;
        break;
      }
    }
    if (matched == null) break;
    rest = rest.substring(matched.length);
    // 值到下一个标记为止；@js= 吃到结尾（脚本里可能带 @）。
    var cut = rest.length;
    if (matched != '@js=') {
      for (final marker in _hikerPicSuffixMarkers) {
        final index = rest.indexOf(marker);
        if (index >= 0 && index < cut) cut = index;
      }
    }
    final value = rest.substring(0, cut).trim();
    rest = rest.substring(cut);
    if (value.isEmpty || matched == '@js=') continue;
    if (matched == '@headers=') {
      try {
        final decoded = jsonDecode(value);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final key = '${entry.key}'.trim();
            final headerValue = '${entry.value}'.trim();
            if (key.isEmpty || headerValue.isEmpty) continue;
            headers[key] = headerValue;
          }
        }
      } catch (_) {
        // 头 JSON 坏了就只剥后缀：宁可少一个头，也别把整段塞进 URL。
      }
      continue;
    }
    headers[matched.substring(1, matched.length - 1)] = value;
  }
  return (url: base, headers: headers);
}

/// 播放地址尾部请求头剥离：导入 py/jar 蜘蛛的 playerContent 常把头
/// 拼在地址尾巴上回——`m3u8;{Referer@详情页&&User-Agent@x}`（海阔
/// 官方语法）、`m3u8;{"Referer":"…"}`（JSON 形）、
/// `m3u8@Referer=…@headers={…}`（老式后缀）。整串原样进播放器必
/// 取不到流；这里把本体与头表拆开，头由调用方经本地代理带上。
/// 协议相对地址 `//cdn/…` 一并补 https（无 scheme 的地址在内联
/// 播放器形态检查处直接报「获取播放地址失败」）。
/// 解析不出键值时原样返回，不猜。
({String url, Map<String, String> headers}) splitPlayUrlHeaders(String raw) {
  var text = raw.trim();
  final headers = <String, String>{};
  final brace = RegExp(r';\{([^{}]*)\}\s*$').firstMatch(text);
  if (brace != null) {
    final inner = brace.group(1)!.trim();
    if (inner.startsWith('"')) {
      try {
        final decoded = jsonDecode('{$inner}');
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final key = '${entry.key}'.trim();
            final value = '${entry.value}'.trim();
            if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
          }
        }
      } catch (_) {
        // JSON 形头坏了就当没有，不剥地址。
      }
    } else {
      for (final pair in inner.split('&&')) {
        final at = pair.indexOf('@');
        if (at <= 0) continue;
        final key = pair.substring(0, at).trim();
        final value = pair.substring(at + 1).replaceAll('；；', ';').trim();
        if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
      }
    }
    if (headers.isNotEmpty) text = text.substring(0, brace.start).trim();
  }
  final split = splitHikerPicSuffix(text);
  text = split.url;
  headers.addAll(split.headers);
  if (text.startsWith('//')) text = 'https:$text';
  return (url: text, headers: headers);
}

/// `proxy://` 形态播放/封面地址的查询串提取。蜘蛛 proxyUrl() 回的
/// 形态五花八门：`proxy://do=py&siteKey=x&u=…`（整串即查询）、
/// `proxy://do=py&siteKey=x?u=…`、`proxy://127.0.0.1:9978/proxy?do=…`。
/// 统一抽出要交给蜘蛛 localProxy 的查询串；不是 proxy:// 回 null。
String? proxySchemeQuery(String raw) {
  final text = raw.trim();
  if (!text.toLowerCase().startsWith('proxy://')) return null;
  final rest = text.substring('proxy://'.length);
  final question = rest.indexOf('?');
  if (question >= 0) {
    final head = rest.substring(0, question);
    final tail = rest.substring(question + 1);
    // 头段本身就是 k=v 查询（do=py&siteKey=x?u=…）：拼回一条查询。
    if (head.contains('=') && !head.contains('/')) {
      return tail.isEmpty ? head : '$head&$tail';
    }
    return tail;
  }
  return rest.replaceFirst(RegExp(r'^/+'), '');
}

/// `data:image/...;base64,...` 封面解码（爱威奶 py 封面解密后脚本
/// 改回 data URI）：CachedNetworkImage/Image.network 都认不了 data
/// URI，整串交给它们必失败占位；显示层拿到字节走 Image.memory。
/// 只认光栅图（jpeg/png/webp/gif/bmp/avif 等），SVG 内存图渲染不了
/// 回 null 走占位；base64 里的空白/换行、URL 安全字母表、无补位
/// 都容忍。非 data:image、解不开回 null。
Uint8List? decodeDataImageUri(String raw) {
  final text = raw.trim();
  final comma = text.indexOf(',');
  if (comma <= 5) return null;
  final meta = text.substring(0, comma).toLowerCase();
  if (!meta.startsWith('data:image/')) return null;
  if (meta.contains('svg')) return null;
  final payload = text.substring(comma + 1).trim();
  if (payload.isEmpty) return null;
  if (!meta.contains(';base64')) {
    // 百分号编码的光栅图少见但有：解回字节。
    try {
      return Uint8List.fromList(Uri.decodeComponent(payload).codeUnits);
    } catch (_) {
      return null;
    }
  }
  final cleaned = payload.replaceAll(RegExp(r'\s+'), '');
  for (final candidate in _base64Candidates(cleaned)) {
    try {
      final bytes = base64.decode(candidate);
      if (bytes.isNotEmpty) return bytes;
    } catch (_) {
      // 换一种 base64 形态再试。
    }
  }
  return null;
}

/// 封面地址统一解析：把蜘蛛给的各种形态都换成图片组件能直接取的地址。
///
/// 之前只有 `127.0.0.1:9978/proxy?p=` 这一种形态会被解包，其余形态
/// 原样交给 CachedNetworkImage，手机上必失败：
/// - `proxy://do=py&siteKey=danai&u=...`：不是合法 http(s) 地址，图片
///   组件根本发不出请求（danai 的加密图只有蜘蛛 localProxy 能解）；
/// - `http://...` 明文图：系统网络安全配置禁明文（只放行 127.0.0.1），
///   直取必被拦；
/// - 回环 `/proxy?do=...`（无 p 的不透明形态）：蜘蛛写死 9978 端口，
///   本地代理被占时绑到别的端口就敲错门。
/// 换法（proxyBase 为当前本地代理地址，如 `http://127.0.0.1:9978`；
/// 传空时退化为老行为，只解包、不改写）：
/// - `proxy://` → `$proxyBase/proxy?` + 原查询串，走蜘蛛 localProxy；
/// - 回环 proxy 地址 → p= 能解开时按老路直取（https）或改走代理打包
///   取回（http 明文图）；解不开时把 host/端口改写到当前 proxyBase；
/// - `http://` → `$proxyBase/proxy?p=` 打包取回；
/// - 其余（https 直链等）原样返回。
/// 返回的 headers 非空时调用方要把它传给图片组件（Referer 在里面）。
({String url, Map<String, String>? headers}) resolveCoverUrl(
  String raw, {
  String proxyBase = '',
  Map<String, String>? extraHeaders,
}) {
  // data:image 封面原样回：后缀拆分/地址改写都会把 base64 本体
  // 弄坏，显示层认出后走 Image.memory（decodeDataImageUri）。
  final rawTrimmed = raw.trim();
  if (rawTrimmed.toLowerCase().startsWith('data:image/')) {
    return (url: rawTrimmed, headers: null);
  }
  // 先拆海阔图片后缀（@Referer= / @headers= / @js= / #旗标#）：
  // 本体去取图，头表随返回交给图片组件；后缀原样留在地址里必 404。
  final split = splitHikerPicSuffix(raw);
  final trimmed = split.url;
  final suffixHeaders = <String, String>{
    ...?extraHeaders,
    ...split.headers,
  };
  if (trimmed.isEmpty) return (url: '', headers: null);
  Map<String, String>? mergeHeaders(Map<String, String>? base) {
    if (suffixHeaders.isEmpty) return base;
    return {...?base, ...suffixHeaders};
  }
  // proxy://do=py&siteKey=danai&u=...：Uri 会把整个查询串吞进
  // host，字符串处理更稳。形态五花八门（整串即查询、头段查询+
  // ?尾段、proxy://127.0.0.1:9978/proxy?do=…），统一经
  // proxySchemeQuery 抽查询串再拼本地 /proxy 派发蜘蛛 localProxy；
  // 老路直接拼前缀后整串，第三种形态会拼成 /proxy?127.0.0.1… 必 404。
  final proxyQuery = proxySchemeQuery(trimmed);
  if (proxyQuery != null) {
    if (proxyBase.isEmpty) return (url: trimmed, headers: mergeHeaders(null));
    return (url: '$proxyBase/proxy?$proxyQuery', headers: null);
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return (url: trimmed, headers: null);
  // 黄果死中继拆包（2026-12-19 用户报 151 黄果/51 没封面）：
  // hgimg.ystv.top 源站已死（实测 522），存量缓存/书架/核心回的
  // 中继地址在这里统一拆回原址直连，所有封面面一处生效。
  if (uri.host == 'hgimg.ystv.top') {
    final inner = uri.queryParameters['u'] ?? '';
    if (inner.startsWith('http://') || inner.startsWith('https://')) {
      return resolveCoverUrl(
        inner,
        proxyBase: proxyBase,
        extraHeaders: suffixHeaders,
      );
    }
  }
  if (_isLoopbackHost(uri.host) && uri.path.contains('proxy')) {
    final packed = uri.queryParameters['p'];
    if (packed != null && packed.isNotEmpty) {
      final unwrapped = unwrapShellProxyUrl(trimmed);
      if (unwrapped != null) {
        final merged = mergeHeaders(unwrapped.headers);
        if (unwrapped.url.startsWith('http://')) {
          if (proxyBase.isEmpty) {
            return (url: unwrapped.url, headers: merged);
          }
          return (
            url:
                '$proxyBase/proxy?p=${packShellProxyPayload(unwrapped.url, referer: merged?['Referer'])}',
            headers: null,
          );
        }
        return (url: unwrapped.url, headers: merged);
      }
    }
    if (proxyBase.isEmpty) return (url: trimmed, headers: mergeHeaders(null));
    final suffix = uri.hasQuery ? '?${uri.query}' : '';
    return (url: '$proxyBase${uri.path}$suffix', headers: mergeHeaders(null));
  }
  if (uri.scheme == 'http') {
    if (proxyBase.isEmpty) return (url: trimmed, headers: mergeHeaders(null));
    // 明文图走本地代理取回：代理侧支持 Referer，规则给的头里这一条最
    // 要紧（图床按来源校验），其它头代理不带（如实记账，不冒充）。
    return (
      url:
          '$proxyBase/proxy?p=${packShellProxyPayload(trimmed, referer: suffixHeaders['Referer'])}',
      headers: null,
    );
  }
  return (url: trimmed, headers: mergeHeaders(null));
}
