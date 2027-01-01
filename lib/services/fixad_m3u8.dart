import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'episode_source_cache.dart';
import 'fixad_algorithm.dart';
import 'local_media_proxy.dart';
import 'system_proxy.dart';

/// 智能去广告开关（FIXAD）：全局单布尔，键名与 DS 侧 Pref 键
/// 逐字一致（`m3u8FixAd`），**默认开**（2026-12-17 用户报每个视频都有广告字幕：本地库 m3u8 贴片广告段烧在画面里，默认关等于没去广告；用户显式关过才关）。规则全内置于
/// [fixAdM3u8Ai] 的 Dart 移植（指纹表硬编码），无远程下发、
/// 无用户可编辑规则、无分站开关——与交接口径一致。
/// 形态照本树 AdBlockPreference：SharedPreferences 持久化 +
/// ValueNotifier 同步可读（播放菜单/设置页/收口共用一份）。
class FixAdPreference {
  FixAdPreference._();

  static const String enabledKey = 'm3u8FixAd';

  /// 智能去广告强度（鲸落式五级流水，2026-12-30 移植）：
  /// 0 保守（只删广告标记段）/ 1 标准（五级全跑，默认）/
  /// 2 强力（放宽主导占比与短块阈值）。误杀先降档，再关总开关。
  static const String strengthKey = 'm3u8FixAdStrength';

  static final ValueNotifier<bool> enabledListenable = ValueNotifier<bool>(
    true,
  );

  static final ValueNotifier<int> strengthListenable = ValueNotifier<int>(1);

  static AdCleanStrength get strength => switch (strengthListenable.value) {
    0 => AdCleanStrength.conservative,
    2 => AdCleanStrength.aggressive,
    _ => AdCleanStrength.standard,
  };

  static Future<bool> load() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getBool(enabledKey) ?? true;
    enabledListenable.value = value;
    strengthListenable.value = (prefs.getInt(strengthKey) ?? 1).clamp(0, 2);
    return value;
  }

  static Future<void> setEnabled(bool enabled) async {
    enabledListenable.value = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(enabledKey, enabled);
  }

  static Future<void> setStrength(int value) async {
    strengthListenable.value = value.clamp(0, 2);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(strengthKey, strengthListenable.value);
  }
}

/// m3u8 智能去广告服务（DS FIXAD 的本树等价实现，机制照
/// 鸿蒙交接 FIXAD-M3U8-DESIGN，宿主换成本树件）：
/// - 清单清洗走 [fixAdM3u8Ai] 的 Dart 移植（不用 QJS：本树
///   QuickJS 桥的同步 request 只回正文串、无响应头无跳转控制，
///   算法的 302 探针安全阀会失效；且桥仅 Android 可用）；
/// - 路由挂在本树既有本机网关 [LocalMediaProxy] 上（/fixad），
///   端口随网关漂移（9978–9998）、永不落盘；
/// - 播放收口在 [EpisodeSourceCache] 的取源出口统一过
///   [applyToSource]（全播放面共用一处，下载链不经缓存、不套）。
///
/// 降级三级（去广告永不阻断播放）：
/// 1. 收口闸：开关关/非 http/回环本机地址/非显式 .m3u8/网关
///    未起 → 原样返回，不改写；
/// 2. 路由闸：算法失败/超时/结果非法/非 GET → 302 到本机代理
///    的 /r/ 会话透传原清单；
/// 3. 终端兜底：被包裹的源经播放页失败路径 invalidate 后，
///    下一次取源对该原始地址一次性免包裹直连（放带广告原片），
///    标记用后即销（见 [noteInvalidated]）。
class FixAdService {
  FixAdService._();
  static final FixAdService instance = FixAdService._();

  /// 本树取流默认 UA（与 drama_site_content 的站点取数口径一致）：
  /// 调用方请求头没带 UA 时补上，带了的以调用方为准。
  static const _defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0 Safari/537.36';

  /// 算法整体超时：照鸿蒙DS原版 QJS 池 callTimeout 60s（本树
  /// 此前压到30s，8k的dadi系CDN实测取一份清单约7s、master+
  /// 子清单+探针三趟串行，手机上轻易撞30s整级降级透传，
  /// 广告原样播——2026-12-22用户截图8k-5609771去不了广告）。
  /// 超时即走路由闸透传，不让清洗拖住起播。
  static const _processTimeout = Duration(seconds: 60);

  // ============ 取数（算法 req 的 Dart 宿主实现） ============

  /// 默认取数：dart:io HttpClient（走应用级 HttpOverrides，与全树
  /// 取数同路）。单次 15s 超时；[followRedirects] 关时不跟随跳转
  /// 且保留响应头（302 探针用）。任何失败抛错，由算法/服务层
  /// 按降级口径接住。
  static Future<FixAdFetchResponse> _httpFetch(
    String url,
    Map<String, String> headers, {
    required bool followRedirects,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    SystemProxyService.applyToHttpClient(client);
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      request.followRedirects = followRedirects;
      request.maxRedirects = 5;
      var hasUa = false;
      headers.forEach((key, value) {
        if (key.toLowerCase() == 'user-agent') hasUa = true;
        request.headers.set(key, value);
      });
      if (!hasUa) {
        request.headers.set(HttpHeaders.userAgentHeader, _defaultUserAgent);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      // 清单体积上限 2MB：异常/恶意响应全量入内存是闪退叠加项，
      // 超限抛错走降级透传（正常 m3u8 远小于此）。
      final bytes = await response
          .fold<List<int>>(<int>[], (acc, chunk) {
            acc.addAll(chunk);
            if (acc.length > 2 * 1024 * 1024) {
              throw StateError('fixad playlist too large');
            }
            return acc;
          })
          .timeout(const Duration(seconds: 15));
      final flat = <String, String>{};
      response.headers.forEach((name, values) {
        if (values.isNotEmpty) flat[name.toLowerCase()] = values.first;
      });
      return (
        statusCode: response.statusCode,
        headers: flat,
        body: utf8.decode(bytes, allowMalformed: true),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// 测试注入口：替换取数实现（生产恒为 [_httpFetch]）。
  @visibleForTesting
  static FixAdFetcher fetchOverride = _httpFetch;

  static FixAdFetcher get _fetch => fetchOverride;

  // ============ /fixad 路由 ============

  /// 点播清单内容不变：LRU 结果缓存防重载/切内核重进全屏时重跑
  /// 算法（32 项 / 10 分钟 TTL，与 DS 同口径，无磁盘持久化）。
  static const _cacheMax = 32;
  static const _cacheTtl = Duration(minutes: 10);
  final _cache = <String, (DateTime, String)>{};

  /// 同 URL 并发去重（播放器重试/多请求窗口防重复计算）。
  final _inflight = <String, Future<FixAdCleanResult>>{};

  /// 处理一条 /fixad 请求。[passthroughUrlFor] 由网关注入：把
  /// 原始地址+请求头包成本机代理 /r/ 会话地址（降级 302 的去处），
  /// 网关未就绪时回 null（本服务退而 302 到原始地址直连）。
  Future<void> handle(
    HttpRequest req, {
    required String? Function(String url, Map<String, String> headers)
    passthroughUrlFor,
  }) async {
    final url = req.uri.queryParameters['url'] ?? '';
    final headersRaw = req.uri.queryParameters['headers'] ?? '{}';
    // 信任边界：网关绑回环，url 只放行 http(s)——防本地文件读取。
    if (url.isEmpty ||
        !(url.startsWith('http://') || url.startsWith('https://'))) {
      req.response.statusCode = 400;
      req.response.write('bad url');
      await req.response.close();
      return;
    }
    Map<String, String> headers;
    try {
      headers = _parseHeaders(headersRaw);
    } catch (_) {
      headers = const {};
    }
    // HEAD 探针（MPV/ffmpeg 起播前常见）不许 302 透传原链：
    // 播放器跟随跳转后可能直接拿原始地址播，广告整段回来
    // （2026-12-22 用户截图 ADN-424 MPV 播出开元棋牌贴片，
    // 151/152 去广告没问题）。HEAD 照常跑清洗进缓存、只回
    // 头不回体，随后 GET 命中缓存即出清洗清单。其他非 GET
    // 方法仍透传。
    final headOnly = req.method == 'HEAD';
    if (req.method != 'GET' && !headOnly) {
      await _redirectPassthrough(req, url, headers, passthroughUrlFor);
      return;
    }

    await FixAdPreference.load();
    final key =
        '$url\n${jsonEncode(headers)}\n${FixAdPreference.strengthListenable.value}';
    final hit = _cache[key];
    if (hit != null && DateTime.now().isBefore(hit.$1.add(_cacheTtl))) {
      await _writeM3u8(
        req,
        _withSegmentHeaders(hit.$2, headers, url),
        headOnly: headOnly,
      );
      return;
    }

    try {
      final result = await (_inflight[key] ??= _process(
        url,
        headers,
      )).whenComplete(() => _inflight.remove(key));
      final out = result.text;
      // 电视清单规避：无 #EXT-X-ENDLIST 的滚动窗口不缓存（每次
      // 必须拉实时清单，LRU 会把滚动窗口钉死）、不统计，原文直出
      // （算法侧同谓词已跳过清洗，这里决定不缓存）。
      if (isLivePlaylist(out)) {
        debugPrint('[fixad] live playlist, pass-through: $url');
        await _writeM3u8(
          req,
          _withSegmentHeaders(out, headers, url),
          headOnly: headOnly,
        );
        return;
      }
      _cache[key] = (DateTime.now(), out);
      while (_cache.length > _cacheMax) {
        _cache.remove(_cache.keys.first);
      }
      if (result.removedTs > 0) {
        // DS 侧此处弹 toast 感知拦截；本树无服务层可达的全局
        // toast（PlayerToast 需播放器 overlay），只记日志。
        debugPrint(
          '[fixad] 智能去广告：拦截 ${result.removedTs} 条，'
          '共 ${_fmtSec(result.removedSec)} 秒 ← $url',
        );
      }
      await _writeM3u8(
        req,
        _withSegmentHeaders(out, headers, url),
        headOnly: headOnly,
      );
    } catch (e) {
      debugPrint('[fixad] degrade to passthrough: $e');
      await _redirectPassthrough(req, url, headers, passthroughUrlFor);
    }
  }

  /// 带头线的清洗清单分片带头（照鸿蒙DS：带Referer/Cookie
  /// 也包fixad、头不丢；DS头注入播放器分片直连，本树内嵌
  /// 播放器不吃头，改分片/密钥地址重写本机代理会话带头
  /// 转发）。无头原样返回，缓存里存的仍是未重写清洗文本。
  String _withSegmentHeaders(
    String text,
    Map<String, String> headers,
    String baseUrl,
  ) {
    if (headers.isEmpty) return text;
    return LocalMediaProxy.instance.rewriteCleanedPlaylist(
      text,
      headers,
      baseUrl,
    );
  }

  /// 电视（滚动窗口）清单判定：媒体清单（有 #EXTINF）且无
  /// #EXT-X-ENDLIST。与算法内电视守卫同谓词（双端各判：算法端
  /// 决定跳过清洗、此处决定不缓存）。master（无 EXTINF）不算
  /// 电视：清洗层对其嵌套跟进/绝对化照常处理。
  static bool isLivePlaylist(String m3u8) =>
      m3u8.contains('#EXTINF') && !m3u8.contains('#EXT-X-ENDLIST');

  /// 全局清洗并发闸：换线/重试风暴时不同线路清洗全并行抢
  /// 带宽 CPU（2026-12-22 闪退反馈）。最多 2 路真清洗，
  /// 其余排队等名额（同 URL 已由 _inflight 去重）。
  static const _maxConcurrentClean = 2;
  int _cleaning = 0;
  final _cleanWaiters = <Completer<void>>[];

  Future<void> _acquireCleanSlot() async {
    if (_cleaning < _maxConcurrentClean) {
      _cleaning++;
      return;
    }
    final waiter = Completer<void>();
    _cleanWaiters.add(waiter);
    await waiter.future;
  }

  void _releaseCleanSlot() {
    if (_cleanWaiters.isNotEmpty) {
      _cleanWaiters.removeAt(0).complete();
    } else if (_cleaning > 0) {
      _cleaning--;
    }
  }

  Future<FixAdCleanResult> _process(
    String url,
    Map<String, String> headers,
  ) async {
    await _acquireCleanSlot();
    try {
      return await _processInner(url, headers);
    } finally {
      _releaseCleanSlot();
    }
  }

  Future<FixAdCleanResult> _processInner(
    String url,
    Map<String, String> headers,
  ) async {
    final result = await fixAdM3u8Ai(
      url,
      headers,
      fetch: _fetch,
      strength: FixAdPreference.strength,
    ).timeout(_processTimeout);
    if (result.text.isEmpty || !result.text.contains('#EXTM3U')) {
      throw StateError('fixad result invalid');
    }
    for (final line in result.logs) {
      debugPrint('[fixad] $line');
    }
    return result;
  }

  static String _fmtSec(double sec) =>
      sec % 1 == 0 ? '${sec.toInt()}' : sec.toStringAsFixed(1);

  Future<void> _writeM3u8(
    HttpRequest req,
    String body, {
    bool headOnly = false,
  }) async {
    req.response
      ..statusCode = 200
      ..headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      )
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..headers.set(HttpHeaders.contentLengthHeader, utf8.encode(body).length);
    if (!headOnly) req.response.write(body);
    await req.response.close();
  }

  /// 302 到本机代理透传（路由闸）；透传地址拿不到时退而 302 到
  /// 原始地址本身（播放器直连上游，带广告但能播）。
  Future<void> _redirectPassthrough(
    HttpRequest req,
    String url,
    Map<String, String> headers,
    String? Function(String url, Map<String, String> headers) passthroughUrlFor,
  ) async {
    final target = passthroughUrlFor(url, headers) ?? url;
    await req.response.redirect(Uri.parse(target), status: 302);
  }

  static Map<String, String> _parseHeaders(String raw) {
    if (raw.isEmpty) return const {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    return decoded.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
  }

  /// 测试收尾：清缓存与在途表，避免用例间串扰。
  @visibleForTesting
  void resetForTest() {
    _cache.clear();
    _inflight.clear();
    _bypassOnce.clear();
    _wrappedRaw.clear();
  }

  // ============ 播放收口（EpisodeSourceCache 取源出口消费） ============

  /// 上游地址是否显式 m3u8（口径与 DS applyProxy 的 _proxyTypeOf
  /// 一致：去 query 后缀判 .m3u8）。
  static bool isM3u8Url(String url) {
    final lower = url.toLowerCase().split('?').first;
    return lower.endsWith('.m3u8') || lower.contains('.m3u8');
  }

  /// 包裹任意播放 URL 为 /fixad 代理地址（不做 m3u8 判定）。静态
  /// 纯函数：收口与单测共用，端口运行期取值永不持久化。
  static String buildFixAdUrl(
    String url,
    Map<String, String> headers,
    int port,
  ) {
    return 'http://127.0.0.1:$port/fixad'
        '?url=${Uri.encodeComponent(url)}'
        '&headers=${Uri.encodeComponent(jsonEncode(headers))}';
  }

  /// 包裹单个播放 URL；**非 m3u8 返回 null**（调用方据此跳过）。
  static String? wrapFixAdUrl(
    String url,
    Map<String, String> headers,
    int port,
  ) => isM3u8Url(url) ? buildFixAdUrl(url, headers, port) : null;

  /// 地址是否本服务包裹的 /fixad 地址（播放器起播超时放宽
  /// 口径：清洗可能还在跑，不许 30 秒判死回退带广告原链）。
  static bool isWrappedUrl(String? url) {
    if (url == null) return false;
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.host == '127.0.0.1' || uri.host == 'localhost') &&
        uri.path == '/fixad';
  }

  /// 已包裹地址 → 原始地址（终端兜底的标记反查表，上限 64 条，
  /// 与取源缓存容量同量级，溢出淘汰最旧）。
  final _wrappedRaw = <String, String>{};

  /// 一次性免包裹标记（原始地址集）：被包裹的源播放失败后置入，
  /// 下一次该地址的收口直接放行原样，标记随用随销。
  final _bypassOnce = <String>{};

  /// 播放页失败路径的回告（终端兜底，三级降级之三）：[source] 是
  /// 刚被 invalidate 的已交付源；若它正是 /fixad 包裹形态，把其
  /// 原始地址记入一次性免包裹集——随后的 refresh 重取将直连原
  /// 地址播放（带广告原片），与 DS 的 rawUrl 直连自愈同义。
  void noteInvalidated(EpisodeSource? source) {
    if (source == null) return;
    final raw = _wrappedRaw[source.url];
    if (raw != null) _bypassOnce.add(raw);
    for (final variant in source.variants) {
      final variantRaw = _wrappedRaw[variant.url];
      if (variantRaw != null) _bypassOnce.add(variantRaw);
    }
  }

  /// 内嵌面终端兜底（2026-12-17 本地库不能播放同批）：
  /// 内嵌播放器播 /fixad 包裹地址报错时回告本方法——认出
  /// 包裹形态就把原始地址记入一次性免包裹集并清掉该地址
  /// 的清洗缓存（坏清单不许缓存 10 分钟反复喂），回 true
  /// 让调用方同线立刻以原链重试；非包裹地址回 false，调用
  /// 方照旧走换线。此前内嵌面无此兜底：清洗清单播不了就
  /// 把本地线判死切在线，在线被墙时整部不能播。
  bool noteWrappedFailed(String? playingUrl) {
    if (playingUrl == null) return false;
    final raw = _wrappedRaw[playingUrl];
    if (raw == null) return false;
    _bypassOnce.add(raw);
    _cache.removeWhere((key, _) => key.startsWith('$raw\n'));
    debugPrint('[fixad] embedded fallback, play raw once: $raw');
    return true;
  }

  /// 单地址收口（演员库/挂载库内嵌起播用）：此前这两面绕过
  /// EpisodeSourceCache、直链原样递播放器，本地库 m3u8 的贴片
  /// 广告段（棋牌广告+「下一个旋转手」烧字）每部都在。守卫与
  /// [applyToSource] 同口径，不命中原样回地址，绝不挡起播。
  /// 起播前预清洗：先把清洗跑完进缓存再把包裹地址递播放器。
  /// 此前包裹地址直接递播放器，清洗在播放器请求 /fixad 时
  /// 才跑，慢 CDN 取 master+子清单+探针三趟串行轻易超过
  /// 内嵌播放器 30 秒起播超时，超时报错走终端兜底同线回退
  /// 原始直链——广告整段回来（2026-12-22 用户截图 ADN-424，
  /// 并报 151/152 去广告没问题）。预清洗与播放器随后请求
  /// 共用 _inflight/_cache，不重复算；预算内没跑完也不挡
  /// 起播，播放器请求接同一在途清洗继续等（包裹地址起播
  /// 超时另已放宽）。清洗失败静默：路由闸透传口径不变。
  Future<void> prewarm(
    String url,
    Map<String, String> headers, {
    Duration budget = const Duration(seconds: 25),
  }) async {
    await FixAdPreference.load();
    final key =
        '$url\n${jsonEncode(headers)}\n${FixAdPreference.strengthListenable.value}';
    final hit = _cache[key];
    if (hit != null && DateTime.now().isBefore(hit.$1.add(_cacheTtl))) {
      return;
    }
    try {
      final result = await (_inflight[key] ??= _process(
        url,
        headers,
      )).timeout(budget).whenComplete(() => _inflight.remove(key));
      if (!isLivePlaylist(result.text)) {
        _cache[key] = (DateTime.now(), result.text);
        while (_cache.length > _cacheMax) {
          _cache.remove(_cache.keys.first);
        }
      }
    } catch (_) {
      // 预清洗失败/超预算不挡起播：播放器请求 /fixad 时
      // 路由闸按既有口径透传或接在途清洗。
    }
  }

  Future<String> applyToUrl(
    String url,
    Map<String, String> headers, {
    bool prewarmFirst = false,
  }) async {
    try {
      if (!await FixAdPreference.load()) return url;
      if (!url.startsWith('http')) return url;
      final uri = Uri.tryParse(url);
      if (uri == null) return url;
      if (uri.host == '127.0.0.1' || uri.host == 'localhost') return url;
      if (!isM3u8Url(url)) return url;
      if (isMissavShieldCdnUrl(url)) return url;
      // 带头线照鸿蒙DS也包fixad（2026-12-22）：头随包裹地址
      // 进清洗取数，清洗清单分片由路由重写本机代理带头转发，
      // 不再整段放行带广告（此前带头=不去广告）。
      if (_bypassOnce.remove(url)) return url;
      final proxy = LocalMediaProxy.instance;
      if (!await proxy.ensureStarted()) return url;
      final port = proxy.port;
      if (port == null) return url;
      final wrapped = buildFixAdUrl(url, headers, port);
      _wrappedRaw[wrapped] = url;
      while (_wrappedRaw.length > 64) {
        _wrappedRaw.remove(_wrappedRaw.keys.first);
      }
      if (prewarmFirst) await prewarm(url, headers);
      return wrapped;
    } catch (e) {
      debugPrint('[fixad] applyToUrl skipped: $e');
      return url;
    }
  }

  /// 取源收口：开关开 + 直链 http(s) + 非回环 + 显式 .m3u8 时，
  /// 把主地址与各 variant 包成本机 /fixad 地址；其余情形**原样
  /// 返回同一实例**（开关关时零变化，含对象恒等）。全程吞错：
  /// 收口自身任何异常都回原源，绝不让去广告挡住取源。
  Future<EpisodeSource> applyToSource(EpisodeSource source) async {
    try {
      if (!await FixAdPreference.load()) return source;
      final url = source.url;
      if (!url.startsWith('http')) return source;
      // 本机回环地址主动豁免：已是本机代理会话（/r/、/h/）或本地
      // 文件转出地址，再进 /fixad 只会多一跳且基准必错位；其清单
      // 由代理内的既有过滤层（B1）按其口径处理。
      final uri = Uri.tryParse(url);
      if (uri == null) return source;
      if (uri.host == '127.0.0.1' || uri.host == 'localhost') return source;
      if (!isM3u8Url(url)) return source;
      if (isMissavShieldCdnUrl(url)) return source;
      // 带防盗链头（Referer/Cookie）照鸿蒙DS也包fixad
      // （2026-12-22）：头保留在source.headers注入播放器，
      // 清洗清单分片另由路由重写本机代理带头转发，不403
      // 也不放行广告。
      // 一次性免包裹（终端兜底已触发）：放行原样并销标记。
      if (_bypassOnce.remove(url)) {
        debugPrint('[fixad] terminal fallback, play raw once: $url');
        return source;
      }
      final proxy = LocalMediaProxy.instance;
      if (!await proxy.ensureStarted()) return source;
      final port = proxy.port;
      if (port == null) return source;

      String wrap(String raw) {
        final wrapped = buildFixAdUrl(raw, source.headers, port);
        _wrappedRaw[wrapped] = raw;
        while (_wrappedRaw.length > 64) {
          _wrappedRaw.remove(_wrappedRaw.keys.first);
        }
        return wrapped;
      }

      final wrappedUrl = wrap(url);
      final wrappedVariants = [
        for (final variant in source.variants)
          EpisodeVariant(
            name: variant.name,
            url: variant.url.startsWith('http')
                ? wrap(variant.url)
                : variant.url,
            keyHex: variant.keyHex,
            height: variant.height,
          ),
      ];
      return EpisodeSource(
        wrappedUrl,
        source.keyHex,
        wrappedVariants,
        source.vertical,
        source.subs,
        source.headers,
        // 原始链接（播放地址弹窗展示）：已有值（站源代理映射留的）
        // 不覆盖，保持指向最原始直链；官方链为空时记本次包裹前
        // 的地址。
        source.originalUrl.isNotEmpty ? source.originalUrl : url,
        source.forceMpv,
      );
    } catch (e) {
      debugPrint('[fixad] applyToSource skipped: $e');
      return source;
    }
  }
}
