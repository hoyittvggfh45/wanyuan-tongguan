import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'cf_fetch_bridge.dart';
import 'fixad_m3u8.dart';
import 'hls_ad_filter.dart';
import 'local_proxy_preferences.dart';
import 'page_line_playback.dart' show isMadouCdnUrl;
import 'shield_cdn.dart';
import 'shell_proxy_url.dart';

export 'shield_cdn.dart'
    show isMissavShieldCdnUrl, shieldCdnLast, isGetAvCdnUrl, getAvCdnHeaders;
import 'token_signer.dart';

/// 单个已取回的分片/密钥：整包字节 + 上游类型 + 状态码，供缓存直出。
class _CachedSegment {
  const _CachedSegment(this.body, this.contentType, this.status);

  final List<int> body;
  final String? contentType;
  final int status;
}

/// 预取并发门：同时最多 4 路上游拉取；播放器当次请求不走这道门，
/// 永远直接拉，预取排队绝不拖住正在播的分片。
class _PrefetchGate {
  _PrefetchGate(this.maxConcurrent);

  final int maxConcurrent;
  int _running = 0;
  final _waiters = <Completer<void>>[];

  bool get isIdle => _running == 0 && _waiters.isEmpty;

  Future<void> acquire() {
    if (_running < maxConcurrent) {
      _running++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      // 名额直接转给下一个排队者，_running 不变。
      _waiters.removeAt(0).complete();
    } else {
      _running--;
    }
  }
}

/// 蜘蛛本地代理一次调用的回包：状态码、类型、字节与头。
class LocalProxyResponse {
  const LocalProxyResponse({
    required this.status,
    required this.mime,
    required this.body,
    this.headers = const {},
  });

  final int status;
  final String mime;
  final List<int> body;
  final Map<String, String> headers;
}

typedef LocalProxyHandler = Future<LocalProxyResponse?> Function(Uri uri);

class _ProxySession {
  _ProxySession(this.headers, {this.handler, this.signer});

  final Map<String, String> headers;

  /// 短签名 token 的续签器（规则在地址尾巴上挂了 `#fqtoken=` 才有）。
  /// 没挂的会话行为与以前完全一致。
  final TokenSigner? signer;

  /// 非空时为蜘蛛本地代理会话：不再向上游取数，改调蜘蛛的 localProxy。
  final LocalProxyHandler? handler;

  /// 这条会话的上游确认「必须换客户端取」（Cloudflare 按客户端指纹挡）
  /// 之后置真：后续分片直接走过盾通道，不再先白跑一次注定 403 的直连
  /// —— 4 秒一个分片，每次多一趟 403 往返会把播放拖成幻灯片。
  bool cfFallback = false;
}

/// 上游回包是不是 Cloudflare 的拦截页（可单测）。
///
/// 判据取「状态码 + CF 特征头 + 盾页正文」三件齐全里的一条：
/// - 有 `cf-ray` 或 `server: cloudflare`，且状态是 403/429/503；
/// - 状态是 403/429/503 且正文带 Attention Required / Just a moment 等
///   盾页字样（有些边缘节点不回 cf-ray 头，只看头会漏）。
///
/// 只看状态码不行：正常的 403（签名过期、地区限制）不该被当盾去换通道。
bool looksLikeCloudflareBlocked(
  int status,
  Map<String, String> headers, [
  List<int>? body,
]) {
  if (status != 403 && status != 429 && status != 503) return false;
  var cfHeader = false;
  for (final entry in headers.entries) {
    final key = entry.key.toLowerCase();
    final value = entry.value.toLowerCase();
    if (key == 'cf-ray' || (key == 'server' && value.contains('cloudflare'))) {
      cfHeader = true;
      break;
    }
  }
  final text = body == null || body.isEmpty
      ? ''
      : utf8
            .decode(
              body.length > 8192 ? body.sublist(0, 8192) : body,
              allowMalformed: true,
            )
            .toLowerCase();
  final marker =
      text.contains('attention required') ||
      text.contains('just a moment') ||
      text.contains('cf_chl') ||
      text.contains('challenge-platform') ||
      text.contains('enable javascript and cookies') ||
      text.contains('checking your browser');
  if (marker) return true;
  return cfHeader;
}

/// surrit 中转默认头：调用方已带的不覆盖。Referer/Origin
/// 对齐现行站域名 missav123.nl（与 actress_py_bridge 的
/// site 同口径；旧 missav.ws 已非现行域名，2027-01-01
/// MissAV 线修复批）。调用方自带 Referer 时 Origin 按其
/// 来源补，不硬塞另一域名造成 Referer/Origin 不一致。
Map<String, String> missavShieldHeaders(Map<String, String> headers) {
  final out = Map<String, String>.from(headers);
  String? get(String name) {
    for (final e in out.entries) {
      if (e.key.toLowerCase() == name.toLowerCase()) return e.value;
    }
    return null;
  }

  final referer = get('Referer');
  if (referer == null || referer.trim().isEmpty) {
    out['Referer'] = 'https://www.missav123.nl/';
  }
  if (get('Origin') == null) {
    final refUri = Uri.tryParse(out['Referer'] ?? referer ?? '');
    out['Origin'] = (refUri != null && refUri.host.isNotEmpty)
        ? '${refUri.scheme}://${refUri.host}'
        : 'https://www.missav123.nl';
  }
  if (get('User-Agent') == null) {
    out['User-Agent'] =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';
  }
  return out;
}

class LocalMediaProxy {
  LocalMediaProxy._();

  static final LocalMediaProxy instance = LocalMediaProxy._();

  /// FongMiTV 的本地代理从 9978 起找空闲端口（9978–9998）：jar 蜘蛛包出
  /// 的 `http://127.0.0.1:9978/proxy?...` 地址就是按这个约定写的，本应用
  /// 以前随机端口、9978 上没有服务在听，那类地址只能靠各处解包绕过。
  /// 这里跟 FongMiTV 对齐：先试 9978–9998，全占才回落随机端口。
  static const int _firstPort = 9978;
  static const int _lastPort = 9998;

  HttpServer? _server;
  Future<void>? _starting;
  final _sessions = <String, _ProxySession>{};
  final _order = <String>[];
  http.Client _client = http.Client();

  /// FongMiTV 形态的代理分发：`proxy://do=py&siteKey=xxx&u=...` 这类
  /// 地址（见 danai.py）没有蜘蛛上下文可解，交给调用方按 siteKey 找
  /// 客户端再调蜘蛛 localProxy；未接线时 /proxy 回 404，不猜。
  /// 由 local_proxy_route.dart 的 bindLocalProxyRoutes 接线。
  LocalProxyHandler? onProxyRequest;

  /// 开关状态（偏好里的实时值）：FongMiTV 常驻无开关，等价默认开。
  bool get enabled => LocalProxyPreferences.instance.enabled.value;

  /// 服务跑没跑、监听端口、对外地址（设置页直接读这三项）。
  bool get isRunning => _server != null;

  int? get port => _server?.port;

  String get baseUrl =>
      _server == null ? '' : 'http://127.0.0.1:${_server!.port}';

  /// 显式启动（设置开关打开、应用启动时开关开着）：已在跑直接回 true。
  Future<bool> start() async {
    if (_server != null) return true;
    if (_starting != null) {
      await _starting;
      return _server != null;
    }
    _starting = () async {
      _server = await _bindServer();
      _server!.listen(_handle);
    }();
    try {
      await _starting;
    } catch (_) {
      _starting = null;
      return false;
    }
    _starting = null;
    return _server != null;
  }

  /// 显式停止（设置开关关闭）：正在播的代理流会断一次；会话里记的
  /// 地址都带旧端口，停掉即失效，下次启动重建，不留僵尸地址。
  /// 正在起服务时先等它起完再关：否则起服务的闭包随后把 _server
  /// 重新赋值，关完又活过来（测试里 AppBootstrap 异步起服务、
  /// 体末调 stop() 时正好撞上此竞态）。
  Future<void> stop() async {
    final starting = _starting;
    _starting = null;
    if (starting != null) {
      try {
        await starting;
      } catch (_) {}
    }
    final server = _server;
    _server = null;
    _sessions.clear();
    _order.clear();
    _playlistSegments.clear();
    if (server != null) {
      await server.close(force: true);
    }
  }

  /// 按开关起服务：关着就绝不偷偷起来，回 false 让调用方走直连或报错。
  Future<bool> ensureStarted() async {
    if (!enabled) return false;
    return start();
  }

  Future<HttpServer> _bindServer() async {
    for (var port = _firstPort; port <= _lastPort; port++) {
      try {
        return await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      } catch (_) {
        // 端口被占就试下一个，9978–9998 全占才回落随机端口。
      }
    }
    return HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  }

  // 多线程拉流（B 路：中继侧并发预取分片）：ExoPlayer 的 HLS 分片是
  // 顺序拉取的，改原生 ChunkSource 风险大、本机也验不了；本地代理
  // 改写播放列表后全部变体/分片/密钥本来就走 /r/ 地址，所以在代理
  // 侧做——播放列表下发后并发拉取随后 4 个分片进缓存，播放器随后取
  // 分片时直接命中缓存；取到某分片后滑动窗口再往后预取 4 个。只预取
  // 媒体分片：变体播放列表（.m3u8/.mpd 行）不预取、不缓存，避免未经
  // 改写的播放列表被直接回给播放器；/h/ 蜘蛛会话（localProxy 回包
  // 不透明）不动。预取失败一律静默丢弃，绝不拦播放。
  static const int _prefetchWindow = 4;
  static const int _prefetchMaxEntries = 64;
  static const int _prefetchMaxBytes = 64 * 1024 * 1024;
  final _segmentCache = <String, _CachedSegment>{};
  final _segmentInflight = <String, Future<_CachedSegment?>>{};
  final _playlistSegments = <String, List<String>>{};
  int _segmentCacheBytes = 0;
  int _prefetchStarted = 0;
  int _prefetchCompleted = 0;
  int _cacheHits = 0;
  int _epoch = 0;
  final _prefetchGate = _PrefetchGate(4);

  /// 预取统计（单测/诊断用）：发起数、完成数、缓存命中数、缓存现况。
  Map<String, int> prefetchStatsForTest() => {
    'started': _prefetchStarted,
    'completed': _prefetchCompleted,
    'cacheHits': _cacheHits,
    'cachedEntries': _segmentCache.length,
    'cachedBytes': _segmentCacheBytes,
  };

  /// 等预取全部落定（在途取完、门空闲），超时即返回，不抛错。
  Future<void> debugWaitForPrefetchIdle({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (_segmentInflight.isNotEmpty || !_prefetchGate.isIdle) {
      if (DateTime.now().isAfter(deadline)) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  void debugResetForTest() {
    _client.close();
    _client = http.Client();
    _sessions.clear();
    _order.clear();
    _segmentCache.clear();
    _segmentInflight.clear();
    _playlistSegments.clear();
    _segmentCacheBytes = 0;
    _prefetchStarted = 0;
    _prefetchCompleted = 0;
    _cacheHits = 0;
    onProxyRequest = null;
    // 世代 +1：在途的旧预取回包时按世代丢弃，不污染新缓存。
    _epoch++;
  }

  Future<String> register({
    required String targetUrl,
    required Map<String, String> headers,
  }) async {
    // 开关关着：不起服务，直接回原地址（直链原样，丢代理头——用户主动
    // 关的后果，设置页写明）；服务起不来也一样回原地址，不拦播放。
    if (!enabled) return targetUrl;
    final started = await ensureStarted();
    if (!started) return targetUrl;
    // 规则把续签材料挂在地址尾巴（`#fqtoken=…`）：拆出来存进会话，
    // 真正的上游地址去掉尾巴。没挂的原样走老路。
    final described = TokenSigner.parse(targetUrl);
    final effectiveUrl = described?.url ?? targetUrl;
    final shieldCdn = isMissavShieldCdnUrl(effectiveUrl);
    final sessionHeaders = shieldCdn
        ? missavShieldHeaders(headers)
        : isGetAvCdnUrl(effectiveUrl)
        ? getAvCdnHeaders()
        : headers;
    final token = _randomToken();
    _sessions[token] = _ProxySession(
      Map<String, String>.from(sessionHeaders),
      signer: described?.signer,
    )..cfFallback = shieldCdn;
    _order.add(token);
    while (_order.length > 200) {
      _sessions.remove(_order.removeAt(0));
    }
    // 无后缀 HLS：播放器只凭地址后缀认流类型，目标本身没后缀时先探一次
    // 上游（HEAD 看类型，类型含糊或 HEAD 失败时 Range GET 嗅首字节
    // #EXTM3U），探到是 HLS 就给代理地址补 .m3u8 后缀；探不到或探失败
    // 一律走老路（只按目标后缀），不拦播放。只探顶层播放地址，分片与
    // 密钥地址不走这里（_rewritePlaylist 直接调 _proxyUrl，不探不加）。
    // 麻豆签名 CDN 清单是 index.png 实为 mpegurl：直接钉
    // .m3u8 后缀，不走 Range 嗅探（Range 是陷阱，回真 PNG）。
    String? detectedSuffix = isMadouCdnUrl(effectiveUrl) ? '.m3u8' : null;
    // 已带 .m3u8/.mpd 后缀的目标不用探：_proxyUrl 本就按
    // 路径后缀留尾巴，探一趟只是多一次注定被盾挡的往返
    // （surrit 清单全是 .m3u8）。无后缀才探，且必须用补头
    // 后的会话头——裸头探 surrit 必 403、探活结论全废。
    final targetPath = Uri.tryParse(effectiveUrl)?.path.toLowerCase() ?? '';
    if (detectedSuffix == null &&
        !targetPath.endsWith('.m3u8') &&
        !targetPath.endsWith('.mpd')) {
      try {
        if (await _isHlsTarget(effectiveUrl, sessionHeaders)) {
          detectedSuffix = '.m3u8';
        }
      } catch (_) {
        detectedSuffix = null;
      }
    }
    return _proxyUrl(token, effectiveUrl, detectedSuffix: detectedSuffix);
  }

  /// 蜘蛛本地代理会话：播放器请求的路径与查询原样交给 handler（蜘蛛的
  /// localProxy），返回的地址形如 `http://127.0.0.1:端口/h/令牌?原查询`。
  /// 开关关着时不建会话、报诚实错误（调用方 _proxyIfNeeded 本来就会把
  /// StateError 往上抛，播放失败时报「本地代理已关闭」，不静默）。
  Future<String> registerHandler({required LocalProxyHandler handler}) async {
    if (!enabled) {
      throw StateError('本地代理已关闭，请在设置 → 服务 → 本地代理里开启');
    }
    final started = await ensureStarted();
    if (!started) throw StateError('本地代理启动失败');
    final token = _randomToken();
    _sessions[token] = _ProxySession(const {}, handler: handler);
    _order.add(token);
    while (_order.length > 200) {
      _sessions.remove(_order.removeAt(0));
    }
    return 'http://127.0.0.1:${_server!.port}/h/$token';
  }

  /// 该地址是不是本代理自己的会话地址（上游代理 /h 会话都算）。
  bool owns(String url) {
    final server = _server;
    if (server == null) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') return false;
    if (uri.port != server.port) return false;
    return uri.pathSegments.isNotEmpty &&
        (uri.pathSegments.first == 'r' || uri.pathSegments.first == 'h');
  }

  /// 发上游前给目标地址换上当前可用的 token。
  ///
  /// 只有规则在地址尾巴挂了续签材料（`#fqtoken=…`）的会话才动地址；
  /// 其余会话原样返回，行为与以前一字不差。
  Future<String> _signedTarget(TokenSigner? signer, String target) async {
    if (signer == null) return target;
    final query = await signer.tokenQuery();
    if (query == null) return target;
    return TokenSigner.applyQuery(target, query);
  }

  /// 上游回 403 时强制换一枚 token 再取一次；仍失败回 null。
  Future<http.Response?> _retryWithFreshToken(
    TokenSigner signer,
    String target,
    Map<String, String> headers,
  ) async {
    final query = await signer.tokenQuery(force: true);
    if (query == null) return null;
    final retryUrl = TokenSigner.applyQuery(target, query);
    if (retryUrl == target) return null;
    try {
      final res = await _client
          .get(Uri.parse(retryUrl), headers: headers)
          .timeout(const Duration(seconds: 30));
      return res.statusCode < 400 ? res : null;
    } catch (_) {
      return null;
    }
  }

  String _proxyUrl(String token, String targetUrl, {String? detectedSuffix}) {
    final encoded = base64Url
        .encode(utf8.encode(targetUrl))
        .replaceAll('=', '');
    // ExoPlayer 只凭地址后缀（或显式 mimeType）认流类型：/r/ 地址原来
    // 是纯 base64，没有 .m3u8，DefaultMediaSourceFactory 会把它当成
    // Progressive 流，拿 MP4 解析器读 #EXTM3U 文本必然失败（报
    // “视频解析失败”）。目标本身带 .m3u8/.mpd 时把后缀留在地址尾巴上，
    // 让播放器走 HLS/DASH；分片与密钥地址不靠后缀认类型，不加。
    // detectedSuffix 非空时是 register() 探到的结论（无后缀 HLS 补
    // .m3u8），它只能补后缀、不能去掉路径本身带出的后缀。
    final path = Uri.tryParse(targetUrl)?.path.toLowerCase() ?? '';
    final suffix =
        detectedSuffix ??
        (path.endsWith('.m3u8')
            ? '.m3u8'
            : path.endsWith('.mpd')
            ? '.mpd'
            : '');
    return 'http://127.0.0.1:${_server!.port}/r/$token/$encoded$suffix';
  }

  /// 是不是 HLS 的 Content-Type：大小写不敏感，
  /// application/vnd.apple.mpegurl 与 application/x-mpegURL 都算。
  bool _isHlsContentType(String? contentType) =>
      (contentType ?? '').toLowerCase().contains('mpegurl');

  /// 首字节是不是播放列表：允许 UTF-8 BOM 与前导空白，之后必须是
  /// #EXTM3U。只看前几个字节，不读全包；mp4（ftyp）与 ts（0x47 同步
  /// 字节）都不会误判。
  bool _startsWithExtM3u(List<int> bytes) {
    var i = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      i = 3;
    }
    while (i < bytes.length &&
        (bytes[i] == 0x20 ||
            bytes[i] == 0x09 ||
            bytes[i] == 0x0D ||
            bytes[i] == 0x0A)) {
      i++;
    }
    const marker = '#EXTM3U';
    if (bytes.length - i < marker.length) return false;
    for (var j = 0; j < marker.length; j++) {
      if (bytes[i + j] != marker.codeUnitAt(j)) return false;
    }
    return true;
  }

  /// 目标是不是 HLS 播放列表：只在 register() 时对顶层播放地址探一次。
  /// 先 HEAD 看 Content-Type；类型是明确的 video/audio 就直接否定，
  /// 类型含糊（text/plain、application/octet-stream、没给类型）或
  /// HEAD 失败时，再用 Range GET 只读首块嗅 #EXTM3U；任何失败都返回
  /// false，走老路。Range GET 只取首块就断开，绝不拉全包。
  Future<bool> _isHlsTarget(
    String targetUrl,
    Map<String, String> headers,
  ) async {
    final uri = Uri.tryParse(targetUrl);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    try {
      final head = await _client
          .head(uri, headers: headers)
          .timeout(const Duration(seconds: 8));
      if (head.statusCode >= 200 && head.statusCode < 300) {
        final type = (head.headers['content-type'] ?? '').toLowerCase();
        if (_isHlsContentType(type)) return true;
        if (type.startsWith('video/') || type.startsWith('audio/')) {
          return false;
        }
        // 类型含糊：HEAD 未必准，继续用 Range GET 嗅首字节。
      }
    } catch (_) {
      // HEAD 不通（405/超时等）不算结论，继续嗅首字节。
    }
    try {
      final request = http.Request('GET', uri);
      request.headers.addAll(headers);
      request.headers[HttpHeaders.rangeHeader] = 'bytes=0-1023';
      final streamed = await _client
          .send(request)
          .timeout(const Duration(seconds: 8));
      if (_isHlsContentType(streamed.headers['content-type'])) {
        await streamed.stream.drain<void>().catchError((_) {});
        return true;
      }
      if (streamed.statusCode != HttpStatus.ok &&
          streamed.statusCode != HttpStatus.partialContent) {
        await streamed.stream.drain<void>().catchError((_) {});
        return false;
      }
      final first = await streamed.stream.first.timeout(
        const Duration(seconds: 8),
      );
      // first 取完即取消订阅：只嗅首块，不拉后续正文。
      return _startsWithExtM3u(first);
    } catch (_) {
      return false;
    }
  }

  /// FIXAD 清洗后清单的带头重写（2026-12-22 照鸿蒙DS口径：
  /// 带Referer/Cookie的线也包fixad清洗，不再整段放行带广告；
  /// DS是头保留注入播放器分片直连，本树内嵌播放器不吃头，
  /// 改把清洗清单的分片/密钥地址重写成本机代理会话地址，
  /// 分片经代理带原头转发，防盗链CDN不403）。清单内地址
  /// 已由清洗层绝对化，base只作相对残留兜底。服务未起或
  /// 无头回原文。
  String rewriteCleanedPlaylist(
    String text,
    Map<String, String> headers,
    String baseUrl,
  ) {
    if (_server == null || headers.isEmpty) return text;
    final token = _randomToken();
    _sessions[token] = _ProxySession(Map<String, String>.from(headers));
    _order.add(token);
    while (_order.length > 200) {
      _sessions.remove(_order.removeAt(0));
    }
    return _rewritePlaylist(text, token, baseUrl);
  }

  String _rewritePlaylist(String text, String token, String baseUrl) {
    final lines = text.split('\n');
    final out = <String>[];
    final keyUri = RegExp(r'URI="([^"]+)"');
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        out.add(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        if (trimmed.startsWith('#EXT-X-KEY') ||
            trimmed.startsWith('#EXT-X-MAP')) {
          out.add(
            line.replaceAllMapped(keyUri, (match) {
              final resolved = _resolveUrl(baseUrl, match.group(1)!);
              return 'URI="${_proxyUrl(token, resolved)}"';
            }),
          );
        } else {
          out.add(line);
        }
        continue;
      }
      out.add(_proxyUrl(token, _resolveUrl(baseUrl, trimmed)));
    }
    return out.join('\n');
  }

  /// 解析播放列表里的子地址，并做 token 查询串继承。
  ///
  /// 一批片源 CDN（avking 这类，鉴黄师用的）把 token 挂在播放列表地址上：
  /// 分片自己也必须带 `?token=…&expires=…&token_path=…`，否则回 403。
  /// 但 m3u8 里的子行一律是相对路径、不带查询串，按 RFC 3986 解析出来
  /// 查询串就丢了（实测：带 token 取分片 200 / 226KB，不带 403 / 552B）。
  /// 所以子地址自己没有查询串、父级有、且同源时，把父级查询串继承下去。
  String _resolveUrl(String baseUrl, String ref) {
    if (ref.isEmpty) return baseUrl;
    final base = Uri.tryParse(baseUrl);
    final rel = Uri.tryParse(ref);
    if (base == null || rel == null) return ref;
    final resolved = base.resolveUri(rel);
    if (rel.query.isEmpty &&
        base.query.isNotEmpty &&
        resolved.host == base.host) {
      return resolved.replace(query: base.query).toString();
    }
    return resolved.toString();
  }

  /// 媒体目标才可缓存/预取：变体播放列表（.m3u8/.mpd）永远重新拉取
  /// 并改写，不进缓存。
  bool _isCacheableTarget(String target) {
    final path = target.split('?').first.toLowerCase();
    return !path.endsWith('.m3u8') && !path.endsWith('.mpd');
  }

  /// 播放列表里的媒体分片目标（按顺序）：# 标签行跳过，变体播放列表
  /// 行（.m3u8/.mpd）跳过，只留分片/密钥类相对或绝对地址。
  List<String> _playlistSegmentTargets(String text, String baseUrl) {
    final targets = <String>[];
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final resolved = _resolveUrl(baseUrl, trimmed);
      if (_isCacheableTarget(resolved)) targets.add(resolved);
    }
    return targets;
  }

  void _storeSegment(String target, _CachedSegment segment) {
    final old = _segmentCache.remove(target);
    if (old != null) _segmentCacheBytes -= old.body.length;
    while (_segmentCache.isNotEmpty &&
        (_segmentCache.length >= _prefetchMaxEntries ||
            _segmentCacheBytes + segment.body.length > _prefetchMaxBytes)) {
      final oldestKey = _segmentCache.keys.first;
      final evicted = _segmentCache.remove(oldestKey)!;
      _segmentCacheBytes -= evicted.body.length;
    }
    _segmentCache[target] = segment;
    _segmentCacheBytes += segment.body.length;
  }

  /// 单路预取拉取：过并发门、30 秒超时；非 200、播放列表正文、失败
  /// 一律回 null（不缓存、不抛错）。
  Future<_CachedSegment?> _fetchSegment(
    String target,
    Map<String, String> headers,
    int epoch, {
    bool viaShield = false,
    TokenSigner? signer,
  }) async {
    await _prefetchGate.acquire();
    try {
      // 预取也要换上当前可用的 token：预取窗口在播放头前面 4 个分片
      // （约 16 秒），不换签就会拿一枚快过期的 token 去预取，回 403。
      final signedTarget = await _signedTarget(signer, target);
      // 这条会话已确认上游只认「能过盾的客户端」：预取也直接走通道，
      // 否则每个分片先白跑一趟 403，预取窗口永远追不上播放。
      if (viaShield) {
        final cf = await CfFetchBridge.fetchBytes(
          signedTarget,
          headers,
          preferOkHttp: isMissavShieldCdnUrl(signedTarget),
        );
        if (cf == null || epoch != _epoch) return null;
        if (_isHlsContentType(cf.contentType) || _startsWithExtM3u(cf.body)) {
          return null;
        }
        return _CachedSegment(cf.body, cf.contentType, cf.status);
      }
      var res = await _client
          .get(Uri.parse(signedTarget), headers: headers)
          .timeout(const Duration(seconds: 30));
      if (res.statusCode == HttpStatus.forbidden && signer != null) {
        final retried = await _retryWithFreshToken(signer, target, headers);
        if (retried != null) res = retried;
      }
      if (res.statusCode != HttpStatus.ok) {
        // 盾站兜底：换个通道取一次，取到就照常进缓存。
        if (res.statusCode >= 400 &&
            (isMissavShieldCdnUrl(target) ||
                looksLikeCloudflareBlocked(
                  res.statusCode,
                  res.headers,
                  res.bodyBytes,
                ))) {
          final cf = await CfFetchBridge.fetchBytes(
            target,
            headers,
            preferOkHttp: isMissavShieldCdnUrl(target),
          );
          if (cf != null && epoch == _epoch) {
            if (_isHlsContentType(cf.contentType) ||
                _startsWithExtM3u(cf.body)) {
              return null;
            }
            return _CachedSegment(cf.body, cf.contentType, cf.status);
          }
        }
        return null;
      }
      if (_isHlsContentType(res.headers['content-type']) ||
          _startsWithExtM3u(res.bodyBytes)) {
        return null;
      }
      if (epoch != _epoch) return null;
      return _CachedSegment(
        res.bodyBytes,
        res.headers['content-type'],
        res.statusCode,
      );
    } catch (_) {
      return null;
    } finally {
      _prefetchGate.release();
    }
  }

  /// 并发预取一批分片：已缓存/在途的去重跳过，其余各起一路拉取；
  /// 落定后进缓存。调用方不 await（fire-and-forget），内部绝不抛错。
  void _prefetchSegments(
    List<String> targets,
    Map<String, String> headers, {
    bool viaShield = false,
    TokenSigner? signer,
  }) {
    for (final target in targets) {
      if (_segmentCache.containsKey(target) ||
          _segmentInflight.containsKey(target)) {
        continue;
      }
      _prefetchStarted++;
      final epoch = _epoch;
      final future = _fetchSegment(
        target,
        headers,
        epoch,
        viaShield: viaShield,
        signer: signer,
      );
      _segmentInflight[target] = future;
      future
          .then((cached) {
            if (identical(_segmentInflight[target], future)) {
              _segmentInflight.remove(target);
            }
            if (cached != null && epoch == _epoch) {
              _prefetchCompleted++;
              _storeSegment(target, cached);
            }
          })
          .catchError((_) {});
    }
  }

  /// 滑动窗口：刚取到第 i 个分片，往后预取 i+1..i+4。
  void _prefetchFollowing(
    String token,
    String target,
    Map<String, String> headers, {
    bool viaShield = false,
  }) {
    final list = _playlistSegments[token];
    if (list == null) return;
    final index = list.indexOf(target);
    if (index < 0) return;
    final end = min(index + 1 + _prefetchWindow, list.length);
    if (index + 1 < end) {
      _prefetchSegments(
        list.sublist(index + 1, end),
        headers,
        viaShield: viaShield,
        signer: _sessions[token]?.signer,
      );
    }
  }

  /// 缓存直出：整包 200 或按 Range 切 206，类型沿用上游回的类型。
  Future<void> _serveCachedSegment(
    HttpRequest request,
    _CachedSegment cached,
    String? rangeHeader,
  ) async {
    final response = request.response;
    var body = cached.body;
    var status = cached.status;
    if (rangeHeader != null) {
      final sliced = _sliceRange(body, rangeHeader);
      if (sliced != null) {
        body = sliced.body;
        status = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          sliced.contentRange,
        );
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      }
    }
    response.statusCode = status;
    if (cached.contentType != null) {
      response.headers.set(HttpHeaders.contentTypeHeader, cached.contentType!);
    }
    response.headers.contentLength = body.length;
    response.add(body);
    await response.close();
  }

  /// Range 切片：解析 bytes=a-b / bytes=a- / bytes=-n，非法时返回 null
  /// 走整包 200，不谎报 416。
  ({List<int> body, String contentRange})? _sliceRange(
    List<int> body,
    String range,
  ) {
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
    if (match == null) return null;
    final total = body.length;
    final startText = match.group(1)!;
    final endText = match.group(2)!;
    int start;
    int end;
    if (startText.isEmpty) {
      if (endText.isEmpty) return null;
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      start = total - suffix;
      if (start < 0) start = 0;
      end = total - 1;
    } else {
      start = int.tryParse(startText) ?? -1;
      if (start < 0 || start >= total) return null;
      end = endText.isEmpty ? total - 1 : (int.tryParse(endText) ?? total - 1);
      if (end >= total) end = total - 1;
      if (end < start) return null;
    }
    return (
      body: body.sublist(start, end + 1),
      contentRange: 'bytes $start-$end/$total',
    );
  }

  /// 蜘蛛本地代理回包的 m3u8 里残留的外壳代理地址（127.0.0.1:9978/proxy
  /// 之类）改写回本代理的 h 会话，否则播放器会去敲一个不存在的端口。
  String _rewriteForeignProxyUrls(String text, String token) {
    final pattern = RegExp(
      r'https?://(?:127\.0\.0\.1|localhost):\d+/proxy(\?[^\s"'
      '#]*)?',
    );
    return text.replaceAllMapped(pattern, (match) {
      final query = match.group(1) ?? '';
      return 'http://127.0.0.1:${_server!.port}/h/$token$query';
    });
  }

  /// 蜘蛛本地代理会话的播放列表改写：外壳代理地址改回本会话；相对
  /// 分片行（播放器会按会话地址解析，丢 token）也改成带 token 的
  /// 绝对地址，# 开头的标签行与绝对 http 行不动。
  String _rewriteHandlerPlaylist(String text, String token) {
    final rewritten = _rewriteForeignProxyUrls(text, token);
    final lines = rewritten.split('\n');
    final out = <String>[];
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('#') ||
          trimmed.startsWith('http://') ||
          trimmed.startsWith('https://')) {
        out.add(line);
        continue;
      }
      final path = trimmed.replaceFirst(RegExp(r'^/+'), '');
      out.add('http://127.0.0.1:${_server!.port}/h/$token/$path');
    }
    return out.join('\n');
  }

  /// FongMiTV 同款 `/proxy` 入口：蜘蛛包出的
  /// `http://127.0.0.1:9978/proxy?type=img&site=<站>&p=<base64 JSON>` 在
  /// 本应用以前没有服务接，播放器或图片组件直接拿它请求只会失败。
  /// 两形态：
  /// - `p=` 打包载荷：解出真实地址 + Referer，直接带头取回（蜘蛛
  ///   proxy() 里实际干的就是这件事，见 ZakaSex8Amns.proxy；解不出
  ///   `u` 的令牌型地址回 404，调用方走 /h/ 会话 + 蜘蛛 localProxy）。
  /// - `do`/`siteKey` 形态（`proxy://do=py&siteKey=xxx&u=...`，见
  ///   danai.py 的封面地址）：交给 onProxyRequest 按站找蜘蛛
  ///   localProxy（danai 的封面还要蜘蛛侧 AES 解密，Dart 侧取不来），
  ///   未接线回 404，不猜。
  Future<void> _handleProxy(HttpRequest request) async {
    final response = request.response;
    final query = request.uri.queryParameters;
    final packed = query['p'];
    if (packed != null && packed.isNotEmpty) {
      final unwrapped = unwrapShellProxyUrl(
        'http://127.0.0.1/proxy?${request.uri.query}',
      );
      if (unwrapped != null) {
        await _serveProxiedFetch(request, unwrapped.url, unwrapped.headers);
        return;
      }
      response
        ..statusCode = HttpStatus.notFound
        ..write('unknown proxy payload');
      await response.close();
      return;
    }
    final handler = onProxyRequest;
    if (handler != null &&
        (query.containsKey('do') || query.containsKey('siteKey'))) {
      final proxied = await handler(request.uri);
      if (proxied == null) {
        response
          ..statusCode = HttpStatus.notFound
          ..write('local proxy not implemented');
        await response.close();
        return;
      }
      await _serveProxiedResult(request, proxied);
      return;
    }
    response
      ..statusCode = HttpStatus.notFound
      ..write('unknown proxy request');
    await response.close();
  }

  /// 打包载荷的直取：带 Referer（图床没它就 406）与图片 Accept 头取回。
  Future<void> _serveProxiedFetch(
    HttpRequest request,
    String target,
    Map<String, String> headers,
  ) async {
    final response = request.response;
    final uri = Uri.tryParse(target);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      response
        ..statusCode = HttpStatus.badRequest
        ..write('bad target');
      await response.close();
      return;
    }
    try {
      final upstream = await _client
          .get(
            uri,
            headers: {
              ...headers,
              HttpHeaders.acceptHeader:
                  'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
            },
          )
          .timeout(const Duration(seconds: 30));
      if (upstream.statusCode != HttpStatus.ok) {
        response.statusCode = upstream.statusCode;
        await response.close();
        return;
      }
      // bodyBytes 是 Uint8List，Range 切片回的是 List<int>：显式声明
      // List<int>，否则切片赋值报类型错。
      List<int> body = upstream.bodyBytes;
      var status = HttpStatus.ok;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null) {
        final sliced = _sliceRange(body, rangeHeader);
        if (sliced != null) {
          body = sliced.body;
          status = HttpStatus.partialContent;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            sliced.contentRange,
          );
          response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        }
      }
      response.statusCode = status;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        _sniffMime(target, upstream.headers['content-type']),
      );
      response.headers.contentLength = body.length;
      response.add(body);
      await response.close();
    } catch (_) {
      try {
        response
          ..statusCode = HttpStatus.badGateway
          ..write('proxy error');
        await response.close();
      } catch (_) {}
    }
  }

  /// 蜘蛛 localProxy 回包的直出：类型与头沿用蜘蛛回的；Range 按需切 206；
  /// 是播放列表时相对行按查询里的 `u`（上游播放列表地址）解析成绝对
  /// 地址，否则播放器按 /proxy 地址解析分片行必 404。
  Future<void> _serveProxiedResult(
    HttpRequest request,
    LocalProxyResponse proxied,
  ) async {
    final response = request.response;
    var body = proxied.body;
    var status = proxied.status;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null) {
      final sliced = _sliceRange(body, rangeHeader);
      if (sliced != null) {
        body = sliced.body;
        status = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          sliced.contentRange,
        );
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      }
    }
    final isPlaylist =
        _isHlsContentType(proxied.mime) || _startsWithExtM3u(proxied.body);
    if (isPlaylist && status == 200) {
      final base = request.uri.queryParameters['u'] ?? '';
      final text = utf8.decode(body, allowMalformed: true);
      final lines = text.split('\n');
      final out = <String>[];
      for (final line in lines) {
        final trimmed = line.trim();
        if (trimmed.isEmpty ||
            trimmed.startsWith('#') ||
            trimmed.startsWith('http://') ||
            trimmed.startsWith('https://')) {
          out.add(line);
          continue;
        }
        out.add(base.isEmpty ? line : _resolveUrl(base, trimmed));
      }
      body = utf8.encode(out.join('\n'));
      response.headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
        charset: 'utf-8',
      );
    } else if (proxied.mime.isNotEmpty) {
      response.headers.set(HttpHeaders.contentTypeHeader, proxied.mime);
    }
    for (final entry in proxied.headers.entries) {
      response.headers.set(entry.key, entry.value);
    }
    response.statusCode = status;
    response.headers.contentLength = body.length;
    response.add(body);
    await response.close();
  }

  /// 按上游类型或地址后缀猜类型：上游给了明确类型就用上游的，否则按
  /// 后缀；都认不出回通用二进制，不谎报图片类型。
  String _sniffMime(String target, String? contentType) {
    final type = (contentType ?? '').split(';').first.trim().toLowerCase();
    if (type.isNotEmpty && type != 'application/octet-stream') return type;
    final path = target.split('?').first.toLowerCase();
    if (path.endsWith('.jpg') || path.endsWith('.jpeg')) return 'image/jpeg';
    if (path.endsWith('.png')) return 'image/png';
    if (path.endsWith('.gif')) return 'image/gif';
    if (path.endsWith('.webp')) return 'image/webp';
    if (path.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
    if (path.endsWith('.mp4')) return 'video/mp4';
    return 'application/octet-stream';
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final segments = request.uri.pathSegments;
      if (segments.isEmpty) {
        // 探活：设置页自测打这个地址，200 即服务在听。
        request.response
          ..statusCode = HttpStatus.ok
          ..write('local-proxy-ok');
        await request.response.close();
        return;
      }
      if (segments.first == 'proxy') {
        await _handleProxy(request);
        return;
      }
      if (segments.first == 'fixad') {
        // m3u8 智能去广告（FIXAD）：算法清洗清单，失败一律 302 到
        // 本代理 /r/ 会话透传——去广告永不阻断播放。透传地址经
        // _fixadPassthroughUrl 现场建会话（不走 register 的 HLS
        // 探测：降级路径不容多等一轮上游往返）。
        await FixAdService.instance.handle(
          request,
          passthroughUrlFor: _fixadPassthroughUrl,
        );
        return;
      }
      if (segments.length < 2) {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('not found');
        await request.response.close();
        return;
      }
      final token = segments[1];
      final session = _sessions[token];
      if (session == null) {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('session expired');
        await request.response.close();
        return;
      }
      if (session.handler != null) {
        final proxied = await session.handler!(request.uri);
        final response = request.response;
        if (proxied == null) {
          response
            ..statusCode = HttpStatus.notFound
            ..write('local proxy not implemented');
          await response.close();
          return;
        }
        var body = proxied.body;
        var status = proxied.status;
        final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
        if (rangeHeader != null) {
          final sliced = _sliceRange(body, rangeHeader);
          if (sliced != null) {
            body = sliced.body;
            status = HttpStatus.partialContent;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              sliced.contentRange,
            );
            response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          }
        }
        final isPlaylist =
            _isHlsContentType(proxied.mime) ||
            request.uri.path.toLowerCase().endsWith('.m3u8') ||
            _startsWithExtM3u(proxied.body);
        if (isPlaylist && status == 200) {
          final rewritten = _rewriteHandlerPlaylist(
            utf8.decode(body, allowMalformed: true),
            token,
          );
          body = utf8.encode(rewritten);
          response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
            charset: 'utf-8',
          );
        } else if (proxied.mime.isNotEmpty) {
          response.headers.set(HttpHeaders.contentTypeHeader, proxied.mime);
        }
        for (final entry in proxied.headers.entries) {
          response.headers.set(entry.key, entry.value);
        }
        response.statusCode = status;
        response.headers.contentLength = body.length;
        response.add(body);
        await response.close();
        return;
      }
      if (segments[0] != 'r') {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('not found');
        await request.response.close();
        return;
      }
      var target = '';
      if (segments.length > 2) {
        // _proxyUrl 给自适应流地址尾巴上留的 .m3u8/.mpd 后缀：base64url
        // 字母表里没有 '.'，从第一个 '.' 起截掉即还原出原始编码。
        final encoded = segments.sublist(2).join('/');
        final dot = encoded.indexOf('.');
        final clean = dot >= 0 ? encoded.substring(0, dot) : encoded;
        final padded = clean + ('=' * ((4 - clean.length % 4) % 4));
        target = utf8.decode(base64Url.decode(padded));
      } else {
        request.response
          ..statusCode = HttpStatus.badRequest
          ..write('missing target');
        await request.response.close();
        return;
      }
      final headers = Map<String, String>.from(session.headers);
      // 短签名 token 的 CDN（javrate / avking）：请求上游前换上当前可用
      // 的 token；过期前会自动换新的，不用等 403 才发现。
      target = await _signedTarget(session.signer, target);
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      // 麻豆签名 CDN Range 陷阱：转发 Range 上游回真 PNG/错位，
      // 不转发、全量拉取后本地切片（下面缓冲分支按 rangeHeader 切）。
      final madouCdn = isMadouCdnUrl(target);
      if (rangeHeader != null && !madouCdn) {
        headers[HttpHeaders.rangeHeader] = rangeHeader;
      }
      // 多线程拉流：媒体目标先查预取缓存，命中直接回（并滑动窗口往后
      // 预取）；在途的等它落定（比重新拉上游快）；都落空才走下面正常拉取。
      if (_isCacheableTarget(target)) {
        final cached = _segmentCache[target];
        if (cached != null) {
          _cacheHits++;
          _prefetchFollowing(
            token,
            target,
            session.headers,
            viaShield: session.cfFallback,
          );
          await _serveCachedSegment(request, cached, rangeHeader);
          return;
        }
        final inflight = _segmentInflight[target];
        if (inflight != null) {
          final done = await inflight;
          if (done != null) {
            _cacheHits++;
            _prefetchFollowing(token, target, session.headers);
            await _serveCachedSegment(request, done, rangeHeader);
            return;
          }
          // 预取失败：落到下面正常拉取，不拦播放。
        }
      }
      // 音频 / 视频（以及任何大包）走**流式直通**：以前这里是
      // `_client.get(...)` 整包缓冲，几十 MB 的有声书要等整份下完才回
      // 第一个字节，播放器就一直卡在「正在加载第 1 集」；超过 30 秒还会
      // 直接超时。这里改成 send + addStream，边下边回，Range 头照抄。
      final upstreamRequest = http.Request('GET', Uri.parse(target));
      upstreamRequest.headers.addAll(headers);
      final response = request.response;
      // 盾站取流兜底（2026-12-07）：MissAV 这类片的 CDN 会按**客户端
      // 指纹**判「是不是浏览器」，Dart 的 http / OkHttp 带什么 Referer、
      // UA 都回 403（用户实报「等待首帧 403、播放器错误码 2004」正是这
      // 一条）。这里先直连一次；确认拿回的是 Cloudflare 拦截页，就换
      // Python 那条 cloudscraper 会话取同一地址；成功后把这条会话记住，
      // 后面每个分片直接走通道——4 秒一个分片，每次多一趟 403 往返会把
      // 播放拖成幻灯片。
      http.StreamedResponse? upstream;
      Uint8List? shieldBody;
      var shieldType = '';
      var shieldStatus = 0;
      if (session.cfFallback) {
        final viaShield = await CfFetchBridge.fetchBytes(
          target,
          headers,
          preferOkHttp: isMissavShieldCdnUrl(target),
        );
        if (viaShield != null) {
          shieldBody = viaShield.body;
          shieldType = viaShield.contentType;
          shieldStatus = viaShield.status;
        }
      }
      if (shieldBody == null) {
        upstream = await _client
            .send(upstreamRequest)
            .timeout(const Duration(seconds: 30));
        if (upstream.statusCode >= 400) {
          // 错误页得读出来才判得出是不是盾（这几种状态不会是媒体流，
          // 缓冲没有代价）；读完就不再当流用，走下面统一缓冲分支。
          final probe = await upstream.stream.toBytes();
          var translated = false;
          if (isMissavShieldCdnUrl(target) ||
              looksLikeCloudflareBlocked(
                upstream.statusCode,
                upstream.headers,
                probe,
              )) {
            final viaShield = await CfFetchBridge.fetchBytes(
              target,
              headers,
              preferOkHttp: isMissavShieldCdnUrl(target),
            );
            if (viaShield != null) {
              session.cfFallback = true;
              shieldBody = viaShield.body;
              shieldType = viaShield.contentType;
              shieldStatus = viaShield.status;
              translated = true;
            }
          }
          if (!translated) {
            shieldBody = probe;
            shieldType = upstream.headers['content-type'] ?? '';
            shieldStatus = upstream.statusCode;
          }
        }
      }
      final upHeaders = shieldBody != null
          ? <String, String>{
              if (shieldType.isNotEmpty) 'content-type': shieldType,
            }
          : upstream!.headers;
      var upStatus = shieldBody != null ? shieldStatus : upstream!.statusCode;
      final upstreamType = upHeaders['content-type'] ?? '';
      final upstreamLength =
          int.tryParse(upHeaders['content-length'] ?? '') ?? 0;
      // 只给「音频」和「大包」走流式：HLS 的视频分片通常只有 1~2MB，
      // 继续走下面的缓冲 + 分片缓存 + 预取，不破坏原来的顺滑度。
      final streamMedia =
          upstream != null &&
          (upstreamType.startsWith('audio/') ||
              upstreamLength > 4 * 1024 * 1024 ||
              // chunked无content-length的视频整包缓冲会等整段下完才出画
              (upstreamLength == 0 &&
                  (upstreamType.startsWith('video/') ||
                      upstreamType == 'application/octet-stream')));
      if (streamMedia && upStatus < 400) {
        // 关输出缓冲：默认 bufferOutput=true 会把流式块攒满才发，
        // 播放器饿一阵涨一阵就是卡顿（2026-12-17 用户报卡顿，
        // 与直播中继同定根，本地实测默认缓冲小块全攒到关流）。
        response.bufferOutput = false;
        response.statusCode = upStatus;
        if (upstreamType.isNotEmpty) {
          response.headers.set(HttpHeaders.contentTypeHeader, upstreamType);
        }
        for (final key in const [
          HttpHeaders.contentRangeHeader,
          HttpHeaders.contentLengthHeader,
          HttpHeaders.acceptRangesHeader,
          HttpHeaders.contentEncodingHeader,
        ]) {
          final value = upstream.headers[key];
          if (value != null) response.headers.set(key, value);
        }
        await response.addStream(upstream.stream);
        await response.close();
        return;
      }
      var body = shieldBody ?? await upstream!.stream.toBytes();
      var effectiveHeaders = upHeaders;
      // token 过期（或刚好卡在换签窗口上）回的是 403：强制换一枚再取
      // 一次。签名接口一次 ~100ms，比重启整段播放代价小得多。
      if (upStatus == HttpStatus.forbidden && session.signer != null) {
        final retried = await _retryWithFreshToken(
          session.signer!,
          target,
          headers,
        );
        if (retried != null) {
          body = retried.bodyBytes;
          upStatus = retried.statusCode;
          effectiveHeaders = {
            if (retried.headers['content-type'] != null)
              'content-type': retried.headers['content-type']!,
            ...retried.headers,
          };
        }
      }
      final isPlaylist =
          _isHlsContentType(effectiveHeaders['content-type']) ||
          target.split('?').first.toLowerCase().endsWith('.m3u8') ||
          _startsWithExtM3u(body);
      response.statusCode = upStatus;
      final contentRange = effectiveHeaders['content-range'];
      if (contentRange != null) {
        response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
      }
      final acceptRanges = effectiveHeaders['accept-ranges'];
      if (acceptRanges != null) {
        response.headers.set(HttpHeaders.acceptRangesHeader, acceptRanges);
      }
      if (isPlaylist && upStatus == 200) {
        final playlistText = utf8.decode(body, allowMalformed: true);
        // 去广告（同步批 B1）：必须在改写成本代理地址之前、按原始
        // 分片地址做指纹过滤；改写后全是本机地址，指纹会塌成一个。
        // 预取目标同样按过滤后的清单算，不预取已删的广告分片。
        var effectiveText = playlistText;
        if (await AdBlockPreference.load()) {
          final cleaned = filterHlsAdSegments(playlistText, target);
          if (cleaned.removed > 0) effectiveText = cleaned.text;
        }
        final rewritten = _rewritePlaylist(effectiveText, token, target);
        // 播放列表下发即触发并发预取：取随后 4 个分片（变体播放列表行
        // 已在 _playlistSegmentTargets 里排除）。
        final segmentTargets = _playlistSegmentTargets(effectiveText, target);
        if (segmentTargets.isNotEmpty) {
          _playlistSegments[token] = segmentTargets;
          _prefetchSegments(
            segmentTargets.take(_prefetchWindow).toList(),
            session.headers,
            viaShield: session.cfFallback,
            signer: session.signer,
          );
        }
        final bytes = utf8.encode(rewritten);
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
          charset: 'utf-8',
        );
        response.headers.contentLength = bytes.length;
        response.add(bytes);
      } else {
        // 媒体直取也进缓存：下次同分片/密钥直接命中；取到后滑动窗口
        // 往后预取（播放器顺序取分片时窗口跟着走）。
        if (upStatus == HttpStatus.ok && _isCacheableTarget(target)) {
          _storeSegment(
            target,
            _CachedSegment(body, effectiveHeaders['content-type'], upStatus),
          );
          _prefetchFollowing(
            token,
            target,
            session.headers,
            viaShield: session.cfFallback,
          );
        }
        final contentType = effectiveHeaders['content-type'];
        if (contentType != null) {
          response.headers.set(HttpHeaders.contentTypeHeader, contentType);
        }
        List<int> outBody = body;
        if (madouCdn && rangeHeader != null && upStatus == HttpStatus.ok) {
          final sliced = _sliceRange(body, rangeHeader);
          if (sliced != null) {
            outBody = sliced.body;
            response.statusCode = HttpStatus.partialContent;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              sliced.contentRange,
            );
            response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          }
        }
        response.headers.contentLength = outBody.length;
        response.add(outBody);
      }
      await response.close();
    } catch (_) {
      try {
        request.response
          ..statusCode = HttpStatus.badGateway
          ..write('proxy error');
        await request.response.close();
      } catch (_) {}
    }
  }

  /// FIXAD 降级透传的会话地址：与 register 同款建会话（200 条
  /// 上限淘汰），但不做 HLS 探测——目标已由 /fixad 判定为 m3u8，
  /// 后缀直接钉 .m3u8 让播放器按 HLS 认流。服务未起回 null（本
  /// 请求能进来说明服务在听，理论不可达，兜底）。
  String? _fixadPassthroughUrl(String url, Map<String, String> headers) {
    if (_server == null) return null;
    final token = _randomToken();
    _sessions[token] = _ProxySession(Map<String, String>.from(headers));
    _order.add(token);
    while (_order.length > 200) {
      _sessions.remove(_order.removeAt(0));
    }
    return _proxyUrl(token, url, detectedSuffix: '.m3u8');
  }

  String _randomToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}
