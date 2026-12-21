/// 自建网盘三家：WebDAV / Alist(OpenList) / Emby。
///
/// UI 口径照 DsPlayer 多媒体账号 sheet（类型选择 + 名称/地址/
/// 用户/密码/根目录/token + 测试/启停/删除，用户 2026-12-21
/// 令「他的 ui 能不能添加到网盘」），协议只学接口行为、Dart
/// 代码自写，不搬 nd_spider.py 原码。凭证字段统一：
/// url（服务器地址）、user、pass、root（根目录，WebDAV/Alist
/// 用）、token（Alist 令牌 / Emby API 密钥，可空）、
/// enabled（'0' 为停用，站表不挂，凭证保留）。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'cloud_credential_store.dart';
import 'cloud_drive_types.dart';
import 'cloud_providers.dart';

enum SelfHostedType { webdav, alist, emby }

extension SelfHostedTypeInfo on SelfHostedType {
  String get id => name;
  String get label => switch (this) {
    SelfHostedType.webdav => 'WebDAV',
    SelfHostedType.alist => 'Alist',
    SelfHostedType.emby => 'Emby',
  };
  String get urlHint => switch (this) {
    SelfHostedType.webdav => '如 https://dav.example.com/dav',
    SelfHostedType.alist => '如 https://alist.example.com',
    SelfHostedType.emby => '如 https://emby.example.com:8096',
  };
}

SelfHostedType? selfHostedTypeOf(String id) {
  for (final t in SelfHostedType.values) {
    if (t.id == id) return t;
  }
  return null;
}

bool selfHostedEnabled(CloudCredentials? creds) =>
    creds == null || creds.fields['enabled'] != '0';

class SelfHostedConfig {
  SelfHostedConfig(CloudCredentials creds)
    : baseUrl = _trimSlash(creds.fields['url'] ?? ''),
      user = creds.fields['user'] ?? '',
      pass = creds.fields['pass'] ?? '',
      root = _normRoot(creds.fields['root'] ?? ''),
      token = creds.fields['token'] ?? '';

  final String baseUrl;
  final String user;
  final String pass;
  final String root;
  final String token;

  static String _trimSlash(String v) {
    var s = v.trim();
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  static String _normRoot(String v) {
    var s = v.trim();
    if (s.isEmpty) return '/';
    if (!s.startsWith('/')) s = '/$s';
    while (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  void requireUrl(String label) {
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw CloudDriveException('$label 服务器地址不正确，请填 http(s) 地址');
    }
  }

  String get basicAuth => 'Basic ${base64Encode(utf8.encode('$user:$pass'))}';
}

/// 自然排序：文件夹在前，名字按数字段数值比（第2集 < 第10集）。
int selfHostedNaturalCompare(String a, String b) {
  final pa = _splitNums(a.toLowerCase());
  final pb = _splitNums(b.toLowerCase());
  for (var i = 0; i < pa.length && i < pb.length; i++) {
    final x = pa[i], y = pb[i];
    final xn = int.tryParse(x), yn = int.tryParse(y);
    final c = (xn != null && yn != null) ? xn.compareTo(yn) : x.compareTo(y);
    if (c != 0) return c;
  }
  return pa.length.compareTo(pb.length);
}

List<String> _splitNums(String s) =>
    RegExp(r'\d+|\D+').allMatches(s).map((m) => m.group(0)!).toList();

List<CloudDriveFile> selfHostedSort(List<CloudDriveFile> files) {
  final out = [...files];
  out.sort((a, b) {
    if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
    return selfHostedNaturalCompare(a.name, b.name);
  });
  return out;
}

abstract class SelfHostedProvider extends CloudDriveProvider {
  SelfHostedType get type;

  @override
  String get id => type.id;
  @override
  String get displayName => '${type.label}网盘';
  @override
  String get appName => type.label;
  @override
  String get rootFolderId => '/';

  @override
  void Function(String, CloudCredentials)? onCredentialsRefreshed;
  @override
  void Function(String, String)? onSessionExpired;

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) =>
      throw CloudDriveException('${type.label} 是自建网盘，填服务器地址登录，不走扫码');
  @override
  Future<QrPollResult> pollQrLogin(http.Client client, QrLoginSession s) =>
      throw CloudDriveException('${type.label} 不走扫码登录');

  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) => throw CloudDriveException('${type.label} 自建网盘只读浏览，不新建文件夹');

  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) => throw CloudDriveException('${type.label} 自建网盘只读浏览，不移动文件');

  /// 测试连接：列根目录，成功回条目数，失败抛中文原因。
  Future<int> testConnection(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final page = await listFolder(client, credentials, rootFolderId, 1);
    return page.files.length;
  }

  static const timeout = Duration(seconds: 20);

  Future<http.Response> send(http.Client client, http.Request request) async {
    try {
      final streamed = await client.send(request).timeout(timeout);
      return await http.Response.fromStream(streamed);
    } on CloudDriveException {
      rethrow;
    } catch (e) {
      throw CloudDriveException('${type.label} 连接失败：$e');
    }
  }

  void requireOk(http.Response r, String what) {
    if (r.statusCode == 401 || r.statusCode == 403) {
      throw CloudDriveException('${type.label} $what：账号或密码不对（${r.statusCode}）');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw CloudDriveException('${type.label} $what失败（HTTP ${r.statusCode}）');
    }
  }
}

SelfHostedProvider selfHostedProviderOf(SelfHostedType type) => switch (type) {
  SelfHostedType.webdav => WebDavProvider(),
  SelfHostedType.alist => AlistProvider(),
  SelfHostedType.emby => EmbyProvider(),
};

// ---------------------------------------------------------------- WebDAV
class WebDavProvider extends SelfHostedProvider {
  @override
  SelfHostedType get type => SelfHostedType.webdav;

  String _urlFor(SelfHostedConfig cfg, String path) {
    final encoded = path.split('/').map(Uri.encodeComponent).join('/');
    return '${cfg.baseUrl}$encoded';
  }


  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('WebDAV');
    if (page > 1) {
      return const CloudFolderPage(files: [], hasMore: false, total: 0);
    }
    final path = (folderId.isEmpty || folderId == '/') ? cfg.root : folderId;
    final req = http.Request('PROPFIND', Uri.parse(_urlFor(cfg, path)))
      ..headers['Depth'] = '1'
      ..headers['Content-Type'] = 'application/xml; charset=utf-8'
      ..body =
          '<?xml version="1.0"?><propfind xmlns="DAV:"><prop>'
          '<displayname/><resourcetype/><getcontentlength/>'
          '<getlastmodified/></prop></propfind>';
    if (cfg.user.isNotEmpty) req.headers['Authorization'] = cfg.basicAuth;
    final r = await send(client, req);
    requireOk(r, '列目录');
    final files = parseWebDavMultistatus(r.body, path, cfg);
    return CloudFolderPage(
      files: selfHostedSort(files),
      hasMore: false,
      total: files.length,
    );
  }

  /// 解析 PROPFIND multistatus（纯函数单测）。[selfPath] 是请求
  /// 的目录本身，跳过；href 可能是绝对 URL 或绝对路径，统一
  /// 剥掉服务器地址前缀后解码成站内路径。
  static List<CloudDriveFile> parseWebDavMultistatus(
    String body,
    String selfPath,
    SelfHostedConfig cfg,
  ) {
    XmlDocument doc;
    try {
      doc = XmlDocument.parse(body);
    } catch (_) {
      throw CloudDriveException('WebDAV 列目录：服务器返回的不是 WebDAV 目录');
    }
    final basePath = Uri.tryParse(cfg.baseUrl)?.path ?? '';
    final files = <CloudDriveFile>[];
    for (final resp in doc.findAllElements('response', namespaceUri: '*')) {
      final href = resp
          .findElements('href', namespaceUri: '*')
          .firstOrNull
          ?.innerText
          .trim();
      if (href == null || href.isEmpty) continue;
      var path = href;
      final asUri = Uri.tryParse(href);
      if (asUri != null && asUri.hasScheme) path = asUri.path;
      path = Uri.decodeComponent(path);
      if (basePath.isNotEmpty && path.startsWith(basePath)) {
        path = path.substring(basePath.length);
      }
      if (!path.startsWith('/')) path = '/$path';
      while (path.length > 1 && path.endsWith('/')) {
        path = path.substring(0, path.length - 1);
      }
      final selfNorm = selfPath == '/' ? '/' : selfPath;
      if (path == selfNorm || path == '/') continue;
      final isFolder = resp
          .findAllElements('collection', namespaceUri: '*')
          .isNotEmpty;
      var name = resp
          .findAllElements('displayname', namespaceUri: '*')
          .firstOrNull
          ?.innerText
          .trim();
      if (name == null || name.isEmpty) {
        name = path.split('/').last;
      }
      final size =
          int.tryParse(
            resp
                    .findAllElements('getcontentlength', namespaceUri: '*')
                    .firstOrNull
                    ?.innerText
                    .trim() ??
                '',
          ) ??
          0;
      final modified = DateTime.tryParse(
        resp
                .findAllElements('getlastmodified', namespaceUri: '*')
                .firstOrNull
                ?.innerText
                .trim() ??
            '',
      );
      files.add(
        CloudDriveFile(
          id: path,
          name: name,
          isFolder: isFolder,
          kind: classifyCloudFile(name: name, isFolder: isFolder),
          sizeBytes: size,
          modifiedMs: modified?.millisecondsSinceEpoch ?? 0,
        ),
      );
    }
    return files;
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) => throw UnsupportedError('WebDAV 无站方搜索');

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('WebDAV');
    return CloudDirectLink(
      url: _urlFor(cfg, file.id),
      headers: cfg.user.isEmpty ? const {} : {'Authorization': cfg.basicAuth},
    );
  }
}

// ----------------------------------------------------------------- Alist
class AlistProvider extends SelfHostedProvider {
  @override
  SelfHostedType get type => SelfHostedType.alist;

  String _cachedToken = '';
  String _cachedKey = '';

  Future<String> _token(http.Client client, SelfHostedConfig cfg) async {
    if (cfg.token.isNotEmpty) return cfg.token;
    if (cfg.user.isEmpty) return '';
    final key = '${cfg.baseUrl}|${cfg.user}';
    if (_cachedKey == key && _cachedToken.isNotEmpty) return _cachedToken;
    final r = await send(
      client,
      http.Request('POST', Uri.parse('${cfg.baseUrl}/api/auth/login'))
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode({'username': cfg.user, 'password': cfg.pass}),
    );
    requireOk(r, '登录');
    final data = _alistData(r.body, '登录');
    final token = (data as Map?)?['token']?.toString() ?? '';
    if (token.isEmpty) throw CloudDriveException('Alist 登录失败：没拿到令牌');
    _cachedKey = key;
    _cachedToken = token;
    return token;
  }

  Object? _alistData(String body, String what) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      throw CloudDriveException('Alist $what：服务器返回的不是 JSON');
    }
    if (decoded is! Map) throw CloudDriveException('Alist $what：返回格式不对');
    final code = decoded['code'];
    if (code != 200) {
      throw CloudDriveException('Alist $what失败：${decoded['message'] ?? code}');
    }
    return decoded['data'];
  }

  Future<Object?> _post(
    http.Client client,
    SelfHostedConfig cfg,
    String api,
    Map<String, Object?> payload,
    String what,
  ) async {
    final token = await _token(client, cfg);
    final req = http.Request('POST', Uri.parse('${cfg.baseUrl}$api'))
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(payload);
    if (token.isNotEmpty) req.headers['Authorization'] = token;
    final r = await send(client, req);
    requireOk(r, what);
    return _alistData(r.body, what);
  }

  static CloudDriveFile alistFile(Map item, String parent) {
    final name = item['name']?.toString() ?? '';
    final isDir = item['is_dir'] == true;
    final path = parent == '/' ? '/$name' : '$parent/$name';
    final modified = DateTime.tryParse(item['modified']?.toString() ?? '');
    return CloudDriveFile(
      id: path,
      name: name,
      isFolder: isDir,
      kind: classifyCloudFile(name: name, isFolder: isDir),
      sizeBytes: (item['size'] as num?)?.toInt() ?? 0,
      modifiedMs: modified?.millisecondsSinceEpoch ?? 0,
      thumbnailUrl: item['thumb']?.toString() ?? '',
    );
  }

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('Alist');
    if (page > 1) {
      return const CloudFolderPage(files: [], hasMore: false, total: 0);
    }
    final path = (folderId.isEmpty || folderId == '/') ? cfg.root : folderId;
    final data = await _post(client, cfg, '/api/fs/list', {
      'path': path,
      'password': '',
      'page': 1,
      'per_page': 0,
      'refresh': false,
    }, '列目录');
    final content = (data as Map?)?['content'];
    final files = <CloudDriveFile>[
      if (content is List)
        for (final item in content)
          if (item is Map) alistFile(item, path),
    ];
    return CloudFolderPage(
      files: selfHostedSort(files),
      hasMore: false,
      total: files.length,
    );
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('Alist');
    final parent = (folderId.isEmpty || folderId == '/') ? cfg.root : folderId;
    final data = await _post(client, cfg, '/api/fs/search', {
      'parent': parent,
      'keywords': keyword,
      'scope': 0,
      'page': 1,
      'per_page': 100,
    }, '搜索');
    final content = (data as Map?)?['content'];
    return selfHostedSort([
      if (content is List)
        for (final item in content)
          if (item is Map)
            alistFile(item, item['parent']?.toString() ?? parent),
    ]);
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('Alist');
    final data = await _post(client, cfg, '/api/fs/get', {
      'path': file.id,
      'password': '',
    }, '取直链');
    final raw = (data as Map?)?['raw_url']?.toString() ?? '';
    if (raw.isEmpty) throw CloudDriveException('Alist 取直链失败：没拿到地址');
    return CloudDirectLink(url: raw);
  }
}

// ------------------------------------------------------------------ Emby
class EmbyProvider extends SelfHostedProvider {
  @override
  SelfHostedType get type => SelfHostedType.emby;

  String _accessToken = '';
  String _userId = '';
  String _sessionKey = '';

  static const _authHeader =
      'MediaBrowser Client="Hongmeng", Device="Android", '
      'DeviceId="hongmeng-shijie", Version="1.0.0"';

  Future<({String token, String userId})> _session(
    http.Client client,
    SelfHostedConfig cfg,
  ) async {
    final key = '${cfg.baseUrl}|${cfg.user}|${cfg.token}';
    if (_sessionKey == key && _accessToken.isNotEmpty) {
      return (token: _accessToken, userId: _userId);
    }
    if (cfg.token.isNotEmpty && cfg.user.isEmpty) {
      // API 密钥模式：无用户上下文，列媒体库走 /emby/Library/MediaFolders。
      _sessionKey = key;
      _accessToken = cfg.token;
      _userId = '';
      return (token: _accessToken, userId: '');
    }
    final r = await send(
      client,
      http.Request(
          'POST',
          Uri.parse('${cfg.baseUrl}/emby/Users/AuthenticateByName'),
        )
        ..headers['Content-Type'] = 'application/json'
        ..headers['X-Emby-Authorization'] = _authHeader
        ..body = jsonEncode({'Username': cfg.user, 'Pw': cfg.pass}),
    );
    requireOk(r, '登录');
    Object? decoded;
    try {
      decoded = jsonDecode(r.body);
    } catch (_) {
      throw CloudDriveException('Emby 登录：服务器返回的不是 JSON');
    }
    final map = decoded is Map ? decoded : const {};
    final token = map['AccessToken']?.toString() ?? '';
    final userId = (map['User'] as Map?)?['Id']?.toString() ?? '';
    if (token.isEmpty || userId.isEmpty) {
      throw CloudDriveException('Emby 登录失败：没拿到令牌');
    }
    _sessionKey = key;
    _accessToken = token;
    _userId = userId;
    return (token: token, userId: userId);
  }

  Future<Object?> _get(
    http.Client client,
    SelfHostedConfig cfg,
    String pathAndQuery,
    String what,
  ) async {
    final session = await _session(client, cfg);
    final r = await send(
      client,
      http.Request('GET', Uri.parse('${cfg.baseUrl}$pathAndQuery'))
        ..headers['X-Emby-Token'] = session.token
        ..headers['X-Emby-Authorization'] = _authHeader,
    );
    requireOk(r, what);
    try {
      return jsonDecode(r.body);
    } catch (_) {
      throw CloudDriveException('Emby $what：服务器返回的不是 JSON');
    }
  }

  static CloudDriveFile embyFile(Map item, SelfHostedConfig cfg, String token) {
    final id = item['Id']?.toString() ?? '';
    final name = item['Name']?.toString() ?? '';
    final isFolder =
        item['IsFolder'] == true ||
        const {
          'CollectionFolder',
          'Folder',
          'Series',
          'Season',
          'BoxSet',
        }.contains(item['Type']?.toString());
    final ticks = (item['RunTimeTicks'] as num?)?.toInt();
    final hasImage =
        (item['ImageTags'] as Map?)?.containsKey('Primary') == true;
    return CloudDriveFile(
      id: id,
      name: name,
      isFolder: isFolder,
      kind: isFolder
          ? CloudFileKind.folder
          : classifyCloudFile(
              name: name.contains('.') ? name : '$name.mp4',
              isFolder: false,
              providerHint: CloudFileKind.video,
            ),
      sizeBytes: (item['Size'] as num?)?.toInt() ?? 0,
      durationSeconds: ticks == null ? null : ticks ~/ 10000000,
      thumbnailUrl: hasImage && id.isNotEmpty
          ? '${cfg.baseUrl}/emby/Items/$id/Images/Primary?api_key=$token'
          : '',
    );
  }

  List<CloudDriveFile> _items(
    Object? data,
    SelfHostedConfig cfg,
    String token,
  ) {
    final items = (data as Map?)?['Items'];
    return selfHostedSort([
      if (items is List)
        for (final item in items)
          if (item is Map) embyFile(item, cfg, token),
    ]);
  }

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('Emby');
    if (page > 1) {
      return const CloudFolderPage(files: [], hasMore: false, total: 0);
    }
    final session = await _session(client, cfg);
    final String path;
    if (folderId.isEmpty || folderId == '/') {
      path = session.userId.isEmpty
          ? '/emby/Library/MediaFolders'
          : '/emby/Users/${session.userId}/Views';
    } else {
      final parent = Uri.encodeQueryComponent(folderId);
      path = session.userId.isEmpty
          ? '/emby/Items?ParentId=$parent&SortBy=SortName&Fields=Size'
          : '/emby/Users/${session.userId}/Items?ParentId=$parent'
                '&SortBy=SortName&Fields=Size';
    }
    final data = await _get(client, cfg, path, '列目录');
    final files = _items(data, cfg, session.token);
    return CloudFolderPage(files: files, hasMore: false, total: files.length);
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('Emby');
    final session = await _session(client, cfg);
    final term = Uri.encodeQueryComponent(keyword);
    final base = session.userId.isEmpty
        ? '/emby/Items'
        : '/emby/Users/${session.userId}/Items';
    final data = await _get(
      client,
      cfg,
      '$base?SearchTerm=$term&Recursive=true'
          '&IncludeItemTypes=Movie,Episode,Video&Fields=Size',
      '搜索',
    );
    return _items(data, cfg, session.token);
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final cfg = SelfHostedConfig(credentials)..requireUrl('Emby');
    final session = await _session(client, cfg);
    return CloudDirectLink(
      url:
          '${cfg.baseUrl}/emby/Videos/${file.id}/stream'
          '?static=true&api_key=${session.token}',
    );
  }
}
