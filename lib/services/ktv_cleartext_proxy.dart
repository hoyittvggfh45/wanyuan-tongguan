// 唱KTV 明文接口本机代理（用户 2026-12-23 22:06 报
// 「ktv也没有歌曲数据怎么听」定根修复）。
//
// 定根：唱KTV 模块（org.local.ktv）与 pan jar 的 FeimaoDb
// 曲库/播放接口全是明文 http://song.mysoto.cc（备用
// song.mysoto.net、歌手图 txysong.mysoto.cc），模块 dex 在
// 壳进程内用 HttpURLConnection 拉曲库 meta、整包下载
// song.db、按 number 换播放地址。壳 network_security_config
// 明文只放行 127.0.0.1/localhost（targetSdk 35+ 系统强制），
// 模块的明文请求被 CleartextNotPermitted 直接挡下——曲库
// 永远下不下来、没有歌曲数据，热补丁也改不了 res/xml。
//
// 修法：壳内 Dart 起本机代理 127.0.0.1:1899（dart:io 不受
// Android 明文禁令管），内置 ktv.vpm 与 pan.jar 的 dex 里
// mysoto 域名同长度改指本机代理（见资产重打包记录），
// 模块请求落到本机（明文放行）再由代理转发上游：
//   /lycoosong/*        -> http://song.mysoto.cc/lycoosong/*
//                          （失败回落 song.mysoto.net）
//   /x/singers/*        -> http://txysong.mysoto.cc/singers/*
//   /r/<host>/<path>    -> http://<host>/<path>（曲库整包
//                          下载直链/播放媒体，Range 透传）
// 曲库 meta 回包里的下载 url 若是明文 http，改写成
// /r/<host>/... 再回模块，整包下载也走本机代理不被挡。
// 下一整包另在 network_security_config 放行 mysoto 域名，
// 市场原包模块也能直连；代理保留不冲突。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 本机代理端口：dex 内域名同长度替换写死
/// （song.mysoto.cc -> 127.0.0.1:1899），不可改。
const int kKtvProxyPort = 1899;
const String kKtvProxyBase = 'http://127.0.0.1:$kKtvProxyPort';

/// 请求路径 -> 上游地址（纯函数可单测）。认不出的路径
/// 回 null，代理回 404 不乱转发。
Uri? ktvProxyUpstream(Uri req) {
  // dex 同长度替换会拼出双斜杠（127.0.0.1:1899//lycoosong/、
  // /x//singers/），先压成单斜杠再认路。
  var path = req.path.replaceAll(RegExp(r'/+'), '/');
  if (path.startsWith('/lycoosong/')) {
    return Uri.parse('http://song.mysoto.cc$path')
        .replace(query: req.hasQuery ? req.query : null);
  }
  if (path.startsWith('/x/singers/')) {
    return Uri.parse('http://txysong.mysoto.cc${path.substring(2)}')
        .replace(query: req.hasQuery ? req.query : null);
  }
  if (path.startsWith('/r/')) {
    final rest = path.substring(3);
    final slash = rest.indexOf('/');
    if (slash <= 0) return null;
    final host = rest.substring(0, slash);
    if (!RegExp(r'^[a-zA-Z0-9.-]+(:\d+)?$').hasMatch(host)) return null;
    return Uri.parse('http://$host${rest.substring(slash)}')
        .replace(query: req.hasQuery ? req.query : null);
  }
  return null;
}

/// 曲库 meta 回包改写：明文下载直链改走本机代理 /r/，
/// https 直链不动（模块直连能下）。
String ktvRewriteMetaBody(String body) {
  return body.replaceAllMapped(
    RegExp(r'http://([a-zA-Z0-9.-]+(?::\d+)?)/'),
    (m) => '$kKtvProxyBase/r/${m.group(1)}/',
  );
}

/// 模块推给壳播放器的 mysoto 明文链改走本机代理
/// （升 https 怕上游不支持 TLS 出 2007，代理稳妥）。
/// 非 mysoto 链原样回，调用方再走既有升 https 口径。
String ktvProxiedUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.scheme != 'http') return raw;
  if (!uri.host.endsWith('mysoto.cc') && !uri.host.endsWith('mysoto.net')) {
    return raw;
  }
  final port = uri.hasPort ? ':${uri.port}' : '';
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '$kKtvProxyBase/r/${uri.host}$port${uri.path}$query';
}

class KtvCleartextProxy {
  KtvCleartextProxy._();
  static final KtvCleartextProxy instance = KtvCleartextProxy._();

  HttpServer? _server;
  Future<void>? _starting;

  /// 幂等启动：启动扫装/预载曲库/打开模块前调用。
  /// 端口被占（旧进程残留等）静默失败，下次再试，
  /// 不挡界面。testUpstream 仅单测注入假上游。
  Future<void> start({Uri Function(Uri req)? testUpstream}) {
    if (_server != null) return Future<void>.value();
    return _starting ??= () async {
      try {
        final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          testUpstream == null ? kKtvProxyPort : 0,
        );
        _server = server;
        server.listen(
          (req) => unawaited(_handle(req, testUpstream)),
          onError: (_) {},
        );
      } catch (_) {
        // 端口占用等：静默，下次 start 再试。
      } finally {
        _starting = null;
      }
    }();
  }

  int? get port => _server?.port;

  Future<void> _handle(
    HttpRequest req,
    Uri Function(Uri req)? testUpstream,
  ) async {
    try {
      final upstream = testUpstream?.call(req.uri) ??
          ktvProxyUpstream(req.uri);
      if (upstream == null) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final body = await req.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      var resp = await _forward(req, upstream, body);
      // 曲库主域名不通回落备用域名（模块原双域名口径，
      // dex 改指后两条基线都落本机，靠代理回落）。
      if (resp == null && upstream.host == 'song.mysoto.cc') {
        resp = await _forward(
          req,
          upstream.replace(host: 'song.mysoto.net'),
          body,
        );
      }
      if (resp == null) {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
        return;
      }
      final isMeta = req.uri.path.contains('app_db_version');
      req.response.statusCode = resp.statusCode;
      resp.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'content-length' ||
            lower == 'content-encoding' ||
            lower == 'transfer-encoding' ||
            lower == 'connection') {
          return;
        }
        for (final v in values) {
          req.response.headers.add(name, v);
        }
      });
      if (isMeta) {
        final text = await resp.transform(utf8.decoder).join();
        req.response.write(ktvRewriteMetaBody(text));
      } else {
        await req.response.addStream(resp);
      }
      await req.response.close();
    } catch (_) {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    }
  }

  Future<HttpClientResponse?> _forward(
    HttpRequest req,
    Uri upstream,
    List<int> body,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = true;
    try {
      final out = await client.openUrl(req.method, upstream);
      req.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'host' ||
            lower == 'content-length' ||
            lower == 'connection' ||
            lower == 'accept-encoding') {
          return;
        }
        for (final v in values) {
          out.headers.add(name, v);
        }
      });
      if (body.isNotEmpty) out.add(body);
      return await out.close().timeout(const Duration(seconds: 60));
    } catch (_) {
      client.close(force: true);
      return null;
    }
  }
}
