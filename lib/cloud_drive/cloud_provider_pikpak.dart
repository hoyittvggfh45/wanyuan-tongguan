/// PikPak 网盘的邮箱登录 + 文件列表 + 直链 + 分享解析 + 离线客户端。
///
/// 协议来源：PikPak 无官方开放 API，走网页端私有接口。接口地址、
/// 请求字段、captcha_sign 盐链对齐 Alist/OpenList pikpak 驱动与
/// Gopeed 扩展 TeamBreakerr/gopeed-extension-pikpak 的现行实现
/// （协议事实），本文件按协议自己实现，不抄它们代码。主聊实测
/// （2026-12-12 探针）：captcha/init 与免登录 share/detail 递归
/// 列文件已实测通（用户示例分享），file_info 取链与真账号登录/
/// 列表/离线未实测完，列为真机/真账号待验。
///
/// 登录口径（用户定版）：邮箱+密码（用户在 PikPak 绑定邮箱设
/// 密码后在壳里自己输，密码不落盘、不进日志）；refresh_token
/// 粘贴兜底（登录触发滑块时用）。滑块触发（captcha/init 回
/// url）诚实报错引导走兜底，不假装能过。
///
/// 凭证字段：access_token / refresh_token / user_id /
/// expires_at_ms / device_id / email。device_id 随凭证持久化，
/// 登录态与设备绑定，换设备易触发验证，所以不每次重随机。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'cloud_credential_store.dart';
import 'cloud_drive_types.dart';
import 'cloud_providers.dart';
import 'magnet_offline.dart' show normalizeMagnetForOffline;

// ---------------------------------------------------------------------------
// 常量：网页端公开客户端参数（Alist/Gopeed 现行值，官方改过几轮盐链）
// ---------------------------------------------------------------------------

const pikpakClientId = 'YUMx5nI8ZU8Ap8pm';
const pikpakClientVersion = '2.0.0';
const pikpakPackageName = 'mypikpak.com';

/// captcha_sign 盐链（顺序敏感，逐个 md5 串联）。
const pikpakCaptchaAlgorithms = <String>[
  'C9qPpZLN8ucRTaTiUMWYS9cQvWOE',
  '+r6CQVxjzJV6LCV',
  'F',
  'pFJRC',
  '9WXYIDGrwTCz2OiVlgZa90qpECPD6olt',
  '/750aCr4lm/Sly/c',
  'RB+DT/gZCrbV',
  '',
  'CyLsf7hdkIRxRm215hl',
  '7xHvLi2tOYP0Y92b',
  'ZGTXXxu8E/MIWaEDB+Sm/',
  '1UI3',
  'E7fP5Pfijd+7K+t6Tg/NhuLq0eEUVChpJSkrKxpO',
  'ihtqpG6FMt65+Xk+tWUH2',
  'NhXXU9rg4XXdzo7u5o',
];

const _userHost = 'user.mypikpak.com';
const _apiHost = 'api-drive.mypikpak.com';
const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/117.0.0.0 Safari/537.36';
const _requestTimeout = Duration(seconds: 25);

/// 请求控速：PikPak 对频繁请求/多 IP 易 429，相邻请求最小间隔。
const _minRequestGap = Duration(milliseconds: 350);

/// captcha_sign：md5(clientId+version+package+deviceId+ts) 后
/// 逐盐 md5 串联，前缀 `1.`。纯函数，单测钉死样本。
String pikpakCaptchaSign({
  required String deviceId,
  required String timestampMs,
}) {
  var s =
      '$pikpakClientId$pikpakClientVersion$pikpakPackageName'
      '$deviceId$timestampMs';
  for (final salt in pikpakCaptchaAlgorithms) {
    s = md5.convert(utf8.encode(s + salt)).toString();
  }
  return '1.$s';
}

/// 分享链接解析结果。
class PikPakShareRef {
  const PikPakShareRef({required this.shareId, this.parentId = ''});
  final String shareId;

  /// 链接第二段直达的子目录 id（不是提取码令牌）。
  final String parentId;
}

/// 解析 `mypikpak.com/s/<share_id>[/<parent_id>]`（带提取码的
/// 链接常带 `?pwd=`/`?pass_code=`，由调用方另取）。不是分享
/// 链接返回 null。
PikPakShareRef? parsePikPakShareLink(String raw) {
  final text = raw.trim();
  final uri = Uri.tryParse(text);
  if (uri == null) return null;
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length < 2 || segments[0] != 's') return null;
  return PikPakShareRef(
    shareId: segments[1],
    parentId: segments.length >= 3 ? segments[2] : '',
  );
}

/// 从粘贴文本里抽提取码（`?pwd=xxxx` / `?pass_code=xxxx` /
/// 「提取码: xxxx」），没有返回空串。
String pikPakSharePassCodeOf(String raw) {
  final uri = Uri.tryParse(raw.trim());
  final fromQuery =
      uri?.queryParameters['pwd'] ?? uri?.queryParameters['pass_code'] ?? '';
  if (fromQuery.isNotEmpty) return fromQuery;
  final match = RegExp(r'提取码[:：\s]*([A-Za-z0-9]{4,8})').firstMatch(raw);
  return match?.group(1) ?? '';
}

/// 离线任务一条（界面展示用）。
class PikPakOfflineTask {
  const PikPakOfflineTask({
    required this.id,
    required this.name,
    required this.phase,
    this.progress = 0,
    this.fileId = '',
    this.message = '',
  });
  final String id;
  final String name;

  /// PHASE_TYPE_RUNNING / PENDING / COMPLETE / ERROR 原样。
  final String phase;
  final int progress;
  final String fileId;
  final String message;
}

class PikPakProvider implements CloudDriveProvider {
  PikPakProvider({String? deviceId, DateTime Function()? now})
    : _deviceId = deviceId ?? _newDeviceId(),
      _now = now ?? DateTime.now;

  final DateTime Function() _now;
  String _deviceId;
  String _captchaToken = '';
  String _userId = '';

  /// 最近一次刷新后的凭证（引擎落盘有延迟时本实例先认新值，
  /// 避免拿旧 refresh_token 重复刷新把新令牌顶掉）。
  CloudCredentials? _sessionCredentials;

  /// 分页 page_token 缓存：folderId -> 按页存的 token。
  final Map<String, List<String>> _pageTokens = {};

  /// 直链短缓存（防频繁取链撞 429）：fileId -> (链, 过期毫秒)。
  final Map<String, ({CloudDirectLink link, int expiresAtMs})> _linkCache = {};

  DateTime _lastRequestAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _throttleChain = Future.value();

  static String _newDeviceId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return md5.convert(bytes).toString();
  }

  @override
  String get id => 'pikpak';
  @override
  String get displayName => 'PikPak网盘';
  @override
  String get appName => 'PikPak App';

  /// 根目录 parent_id 为空串。
  @override
  String get rootFolderId => '';

  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;
  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  // -------------------------------------------------------------------------
  // 基础请求层：控速 + captcha + 令牌刷新重试
  // -------------------------------------------------------------------------

  Future<void> _throttle() {
    final run = _throttleChain.then((_) async {
      final wait = _minRequestGap - _now().difference(_lastRequestAt);
      if (wait > Duration.zero) await Future<void>.delayed(wait);
      _lastRequestAt = _now();
    });
    _throttleChain = run.catchError((_) {});
    return run;
  }

  Map<String, String> _headers({String accessToken = ''}) => {
    'User-Agent': _ua,
    'Content-Type': 'application/json',
    'X-Client-ID': pikpakClientId,
    'X-Device-ID': _deviceId,
    'X-Captcha-Token': _captchaToken,
    if (accessToken.isNotEmpty) 'Authorization': 'Bearer $accessToken',
  };

  /// 换 captcha_token。回包带 url = 触发滑块人机验证，抛
  /// [CloudDriveException] 诚实提示走 refresh_token 兜底。
  Future<void> _refreshCaptcha(
    http.Client client,
    String action, {
    Map<String, String> extraMeta = const {},
  }) async {
    final ts = '${_now().millisecondsSinceEpoch}';
    final body = {
      'action': action,
      'captcha_token': _captchaToken,
      'client_id': pikpakClientId,
      'device_id': _deviceId,
      'meta': {
        'captcha_sign': pikpakCaptchaSign(deviceId: _deviceId, timestampMs: ts),
        'client_version': pikpakClientVersion,
        'package_name': pikpakPackageName,
        'timestamp': ts,
        if (extraMeta.isEmpty) 'user_id': _userId,
        ...extraMeta,
      },
      'redirect_uri': 'xlaccsdk01://xbase.cloud/callback?state=harbor',
    };
    await _throttle();
    final response = await client
        .post(
          Uri.https(_userHost, '/v1/shield/captcha/init', {
            'client_id': pikpakClientId,
          }),
          headers: _headers(),
          body: jsonEncode(body),
        )
        .timeout(_requestTimeout);
    final data = _decode(response, 'PikPak 人机校验初始化');
    final url = _str(data['url']);
    if (url.isNotEmpty) {
      throw CloudDriveException(
        'PikPak 要求滑块人机验证，壳内过不了；'
        '请改用 refresh_token 粘贴登录（在 PikPak 网页版登录后取）',
      );
    }
    final token = _str(data['captcha_token']);
    if (token.isEmpty) {
      throw CloudDriveException('PikPak 人机校验初始化失败：没有返回令牌');
    }
    _captchaToken = token;
  }

  Map<String, dynamic> _decode(http.Response response, String what) {
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('not object');
      }
      data = decoded;
    } catch (_) {
      throw CloudDriveException(
        '$what失败（HTTP ${response.statusCode}，返回不是 JSON）',
      );
    }
    return data;
  }

  String _errorText(Map<String, dynamic> data, int status) {
    final code = data['error_code'];
    final desc = _str(data['error_description']).isNotEmpty
        ? _str(data['error_description'])
        : _str(data['error']);
    if (status == 429 || code == 429) {
      return 'PikPak 请求太频繁被限流（429），请稍等一会儿再试；'
          '免费账号限速更严';
    }
    return 'PikPak 接口错误${code != null ? ' $code' : ''}'
        '${desc.isNotEmpty ? '：$desc' : '（HTTP $status）'}';
  }

  /// 业务请求：自动带 captcha；error_code 9 换 captcha 重试，
  /// 16/4121/4122（access_token 过期）刷新令牌重试，429 延迟
  /// 重试一次后诚实报错。credentials 为 null = 免登录（分享）。
  Future<Map<String, dynamic>> _request(
    http.Client client,
    String method,
    String path, {
    CloudCredentials? credentials,
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
  }) async {
    final action = '$method:$path';
    var accessToken = '';
    if (credentials != null) {
      accessToken = await _ensureAccessToken(client, credentials);
    }
    for (var attempt = 0; attempt < 4; attempt++) {
      if (_captchaToken.isEmpty) await _refreshCaptcha(client, action);
      await _throttle();
      final uri = Uri.https(_apiHost, path, {
        for (final e in query.entries)
          if (e.value.isNotEmpty) e.key: e.value,
      });
      final response =
          await (method == 'GET'
                  ? client.get(uri, headers: _headers(accessToken: accessToken))
                  : client.post(
                      uri,
                      headers: _headers(accessToken: accessToken),
                      body: jsonEncode(body ?? const {}),
                    ))
              .timeout(_requestTimeout);
      final data = _decode(response, 'PikPak 请求');
      final code = data['error_code'];
      if (code == 9 && attempt < 3) {
        _captchaToken = '';
        await _refreshCaptcha(client, action);
        continue;
      }
      if ((code == 16 || code == 4121 || code == 4122) &&
          credentials != null &&
          attempt < 3) {
        accessToken = await _forceRefresh(client, credentials);
        continue;
      }
      if ((response.statusCode == 429 || code == 429) && attempt == 0) {
        await Future<void>.delayed(const Duration(seconds: 3));
        continue;
      }
      if (code != null && code != 0) {
        throw CloudDriveException(_errorText(data, response.statusCode));
      }
      if (response.statusCode != 200) {
        throw CloudDriveException(_errorText(data, response.statusCode));
      }
      return data;
    }
    throw CloudDriveException('PikPak 请求重试多次仍失败，请稍后再试');
  }

  // -------------------------------------------------------------------------
  // 登录：邮箱+密码 / refresh_token 兜底 / 自动刷新
  // -------------------------------------------------------------------------

  CloudCredentials _credentialsFromTokenData(
    Map<String, dynamic> data, {
    String email = '',
    String deviceId = '',
  }) {
    final access = _str(data['access_token']);
    final refresh = _str(data['refresh_token']);
    if (access.isEmpty || refresh.isEmpty) {
      throw CloudDriveException('PikPak 登录失败：没有拿到登录令牌');
    }
    final expiresIn = _int(data['expires_in'], 7200);
    _userId = _str(data['sub']).isNotEmpty ? _str(data['sub']) : _userId;
    // 匿名阶段的 captcha 不带 user_id，登录后重取。
    _captchaToken = '';
    final credentials = CloudCredentials(
      fields: {
        'access_token': access,
        'refresh_token': refresh,
        'user_id': _userId,
        'expires_at_ms':
            '${_now().millisecondsSinceEpoch + (expiresIn - 300) * 1000}',
        'device_id': deviceId.isNotEmpty ? deviceId : _deviceId,
        if (email.isNotEmpty) 'email': email,
      },
      savedAtMs: _now().millisecondsSinceEpoch,
      label: email,
    );
    _sessionCredentials = credentials;
    return credentials;
  }

  Future<Map<String, dynamic>> _authPost(
    http.Client client,
    String path,
    Map<String, dynamic> body,
  ) async {
    await _throttle();
    // 网页端公开客户端带浏览器 UA 时不能传 client_secret（报 7）。
    final response = await client
        .post(
          Uri.https(_userHost, path, {'client_id': pikpakClientId}),
          headers: {
            'User-Agent': _ua,
            'Content-Type': 'application/json',
            'X-Client-ID': pikpakClientId,
            'X-Device-ID': _deviceId,
          },
          body: jsonEncode(body),
        )
        .timeout(_requestTimeout);
    final data = _decode(response, 'PikPak 登录');
    final code = data['error_code'];
    if (code != null && code != 0) {
      throw CloudDriveException(_errorText(data, response.statusCode));
    }
    return data;
  }

  /// 邮箱+密码登录。密码只用一次发请求，不落盘不进日志。
  Future<CloudCredentials> loginWithEmail(
    http.Client client, {
    required String email,
    required String password,
  }) async {
    final account = email.trim();
    if (account.isEmpty || password.isEmpty) {
      throw CloudDriveException('请输入 PikPak 邮箱和密码');
    }
    _captchaToken = '';
    await _refreshCaptcha(
      client,
      'POST:/v1/auth/signin',
      extraMeta: {'email': account},
    );
    final data = await _authPost(client, '/v1/auth/signin', {
      'captcha_token': _captchaToken,
      'client_id': pikpakClientId,
      'username': account,
      'password': password,
    });
    return _credentialsFromTokenData(data, email: account);
  }

  /// refresh_token 粘贴兜底：换一对新令牌验证有效性。
  Future<CloudCredentials> credentialsFromRefreshToken(
    http.Client client,
    String refreshToken,
  ) async {
    final token = refreshToken.trim().replaceAll(
      RegExp(r'''^['"]+|['"]+$'''),
      '',
    );
    if (token.isEmpty) throw CloudDriveException('请粘贴 refresh_token');
    final data = await _authPost(client, '/v1/auth/token', {
      'client_id': pikpakClientId,
      'grant_type': 'refresh_token',
      'refresh_token': token,
    });
    return _credentialsFromTokenData(data);
  }

  Future<String> _forceRefresh(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final current = _sessionCredentials ?? credentials;
    final refresh = current.fields['refresh_token'] ?? '';
    if (refresh.isEmpty) {
      throw CloudDriveException('PikPak 登录已过期，请重新登录');
    }
    final data = await _authPost(client, '/v1/auth/token', {
      'client_id': pikpakClientId,
      'grant_type': 'refresh_token',
      'refresh_token': refresh,
    });
    final renewed = _credentialsFromTokenData(
      data,
      email: current.fields['email'] ?? '',
      deviceId: current.fields['device_id'] ?? '',
    );
    onCredentialsRefreshed?.call(id, renewed);
    return renewed.fields['access_token'] ?? '';
  }

  Future<String> _ensureAccessToken(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final storedDevice = credentials.fields['device_id'] ?? '';
    if (storedDevice.isNotEmpty) _deviceId = storedDevice;
    final current =
        (_sessionCredentials != null &&
            _sessionCredentials!.savedAtMs >= credentials.savedAtMs)
        ? _sessionCredentials!
        : credentials;
    _userId = current.fields['user_id'] ?? _userId;
    final access = current.fields['access_token'] ?? '';
    final expiresAt = int.tryParse(current.fields['expires_at_ms'] ?? '') ?? 0;
    if (access.isNotEmpty &&
        _now().millisecondsSinceEpoch < expiresAt - 60000) {
      return access;
    }
    return _forceRefresh(client, current);
  }

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    throw CloudDriveException('PikPak 不支持扫码登录，请用邮箱登录');
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    return const QrPollResult(
      status: QrPollStatus.failed,
      message: 'PikPak 不支持扫码登录，请用邮箱登录',
    );
  }

  // -------------------------------------------------------------------------
  // 文件浏览 / 直链 / 建夹 / 移动
  // -------------------------------------------------------------------------

  CloudDriveFile _parseItem(Map<String, dynamic> item) {
    final isFolder = _str(item['kind']) == 'drive#folder';
    final name = _str(item['name']);
    final mime = _str(item['mime_type']);
    CloudFileKind? hint;
    if (mime.startsWith('video/')) {
      hint = CloudFileKind.video;
    } else if (mime.startsWith('audio/')) {
      hint = CloudFileKind.audio;
    } else if (mime.startsWith('image/')) {
      hint = CloudFileKind.image;
    }
    final modified = _str(item['modified_time']);
    return CloudDriveFile(
      id: _str(item['id']),
      name: name,
      isFolder: isFolder,
      kind: classifyCloudFile(
        name: name,
        isFolder: isFolder,
        providerHint: hint,
      ),
      sizeBytes: _int(item['size']),
      modifiedMs: modified.isEmpty
          ? 0
          : DateTime.tryParse(modified)?.millisecondsSinceEpoch ?? 0,
      thumbnailUrl: _str(item['thumbnail_link']),
      extra: {
        if (_str(item['parent_id']).isNotEmpty)
          'parent_id': _str(item['parent_id']),
        if (mime.isNotEmpty) 'mime_type': mime,
      },
    );
  }

  List<CloudDriveFile> _parseFiles(Map<String, dynamic> data) {
    final files = data['files'];
    return [
      if (files is List)
        for (final item in files)
          if (item is Map<String, dynamic>) _parseItem(item),
    ];
  }

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final parentId = folderId == 'root' ? '' : folderId;
    final tokens = _pageTokens.putIfAbsent(parentId, () => []);
    final pageToken = page > 1 && tokens.length >= page - 1
        ? tokens[page - 2]
        : '';
    final data = await _request(
      client,
      'GET',
      '/drive/v1/files',
      credentials: credentials,
      query: {
        'parent_id': parentId,
        'thumbnail_size': 'SIZE_LARGE',
        'limit': '100',
        'with_audit': 'true',
        'page_token': pageToken,
        'filters':
            '{"phase":{"eq":"PHASE_TYPE_COMPLETE"},"trashed":{"eq":false}}',
      },
    );
    final next = _str(data['next_page_token']);
    if (next.isNotEmpty) {
      while (tokens.length < page) {
        tokens.add('');
      }
      tokens[page - 1] = next;
    }
    return CloudFolderPage(files: _parseFiles(data), hasMore: next.isNotEmpty);
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    // 无站方全盘搜索接口，走引擎“取列表后按名过滤”兜底。
    throw UnsupportedError('PikPak 没有站方搜索接口');
  }

  /// 从文件详情回包挑播放地址：直链 web_content_link 优先，
  /// 转码流 medias 备选（原画 media 优先）。都没有返回 null。
  CloudDirectLink? linkFromFileInfo(Map<String, dynamic> info) {
    final wcl = _str(info['web_content_link']);
    if (wcl.isNotEmpty) {
      return CloudDirectLink(
        url: wcl,
        headers: const {'User-Agent': _ua, 'Referer': 'https://mypikpak.com/'},
      );
    }
    final medias = info['medias'];
    if (medias is List) {
      Map<String, dynamic>? chosen;
      for (final media in medias) {
        if (media is! Map<String, dynamic>) continue;
        final link = media['link'];
        final url = link is Map ? _str(link['url']) : '';
        if (url.isEmpty) continue;
        chosen ??= media;
        if (media['is_origin'] == true) {
          chosen = media;
          break;
        }
      }
      if (chosen != null) {
        final link = chosen['link'] as Map;
        return CloudDirectLink(
          url: _str(link['url']),
          headers: const {
            'User-Agent': _ua,
            'Referer': 'https://mypikpak.com/',
          },
          isTranscoded: chosen['is_origin'] != true,
        );
      }
    }
    return null;
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final cached = _linkCache[file.id];
    if (cached != null && _now().millisecondsSinceEpoch < cached.expiresAtMs) {
      return cached.link;
    }
    final data = await _request(
      client,
      'GET',
      '/drive/v1/files/${file.id}',
      credentials: credentials,
      query: const {
        '_magic': '2021',
        'usage': 'FETCH',
        'thumbnail_size': 'SIZE_LARGE',
      },
    );
    final link = linkFromFileInfo(data);
    if (link == null) {
      throw CloudDriveException(
        'PikPak 取直链失败：没有返回可播地址'
        '（免费账号可能限速/限时长，或文件还在转码）',
      );
    }
    _linkCache[file.id] = (
      link: link,
      expiresAtMs: _now().millisecondsSinceEpoch + 10 * 60 * 1000,
    );
    return link;
  }

  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    final data = await _request(
      client,
      'POST',
      '/drive/v1/files',
      credentials: credentials,
      body: {
        'kind': 'drive#folder',
        'name': name,
        if (parentId.isNotEmpty && parentId != 'root') 'parent_id': parentId,
      },
    );
    final file = data['file'];
    if (file is Map<String, dynamic> && _str(file['id']).isNotEmpty) {
      return _parseItem(file);
    }
    throw CloudDriveException('PikPak 创建文件夹失败：没有返回新文件夹');
  }

  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    await _request(
      client,
      'POST',
      '/drive/v1/files:batchMove',
      credentials: credentials,
      body: {
        'ids': [file.id],
        'to': {
          if (targetFolderId.isNotEmpty && targetFolderId != 'root')
            'parent_id': targetFolderId,
        },
      },
    );
  }

  @override
  bool get supportsDeleteFolder => true;

  /// 删除文件夹：POST /drive/v1/files:batchTrash，入
  /// PikPak 垃圾箱（可恢复），不是永久删除。
  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    await _request(
      client,
      'POST',
      '/drive/v1/files:batchTrash',
      credentials: credentials,
      body: {
        'ids': [folder.id],
      },
    );
  }

  // -------------------------------------------------------------------------
  // 离线下载（磁力/种子/直链；额度与 115 分开记，界面侧区分）
  // -------------------------------------------------------------------------

  /// 提交离线下载，返回任务/文件 id（服务端给了哪个记哪个）。
  Future<String> submitOffline(
    http.Client client,
    CloudCredentials credentials,
    String url, {
    String? name,
    String? parentId,
  }) async {
    final data = await _request(
      client,
      'POST',
      '/drive/v1/files',
      credentials: credentials,
      body: {
        'kind': 'drive#file',
        if (name != null && name.isNotEmpty) 'name': name,
        'upload_type': 'UPLOAD_TYPE_URL',
        'url': {'url': normalizeMagnetForOffline(url) ?? url},
        'folder_type': (parentId == null || parentId.isEmpty) ? 'DOWNLOAD' : '',
        if (parentId != null && parentId.isNotEmpty) 'parent_id': parentId,
      },
    );
    final task = data['task'];
    final file = data['file'];
    final id = task is Map
        ? _str(task['id'])
        : file is Map
        ? _str(file['id'])
        : '';
    if (id.isEmpty) {
      throw CloudDriveException(
        'PikPak 离线提交失败：没有返回任务'
        '（免费账号空间小/离线额度有限，可能已用完）',
      );
    }
    return id;
  }

  Future<List<PikPakOfflineTask>> offlineTasks(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final data = await _request(
      client,
      'GET',
      '/drive/v1/tasks',
      credentials: credentials,
      query: const {
        'type': 'offline',
        'thumbnail_size': 'SIZE_SMALL',
        'limit': '100',
        'filters':
            '{"phase":{"in":"PHASE_TYPE_RUNNING,PHASE_TYPE_PENDING,'
            'PHASE_TYPE_ERROR,PHASE_TYPE_COMPLETE"}}',
        'with': 'reference_resource',
      },
    );
    final tasks = data['tasks'];
    return [
      if (tasks is List)
        for (final task in tasks)
          if (task is Map<String, dynamic>)
            PikPakOfflineTask(
              id: _str(task['id']),
              name: _str(task['name']).isNotEmpty
                  ? _str(task['name'])
                  : _str((task['params'] as Map?)?['url']),
              phase: _str(task['phase']),
              progress: _int(task['progress']),
              fileId: _str(task['file_id']),
              message: _str(task['message']),
            ),
    ];
  }

  // -------------------------------------------------------------------------
  // 分享解析：免登录列视频直接播；已登录可转存
  // -------------------------------------------------------------------------

  /// 分享首屏信息：有提取码时换 pass_code_token；分享失效/
  /// 需提取码诚实报错。返回 (passCodeToken, 首屏文件)。
  Future<({String passCodeToken, List<CloudDriveFile> files, bool hasMore})>
  shareFirstPage(
    http.Client client,
    PikPakShareRef ref, {
    String passCode = '',
    CloudCredentials? credentials,
  }) async {
    var passCodeToken = '';
    if (passCode.isNotEmpty) {
      final info = await _request(
        client,
        'GET',
        '/drive/v1/share',
        credentials: credentials,
        query: {
          'share_id': ref.shareId,
          'pass_code': passCode,
          'thumbnail_size': 'SIZE_LARGE',
          'limit': '100',
        },
      );
      passCodeToken = _str(info['pass_code_token']);
      final status = _str(info['share_status']);
      if (status == 'PASS_CODE_ERROR') {
        throw CloudDriveException('PikPak 分享提取码不对');
      }
      if (passCodeToken.isEmpty && status.isNotEmpty && status != 'OK') {
        throw CloudDriveException(
          'PikPak 分享打不开：${_str(info['share_status_text']).isNotEmpty ? _str(info['share_status_text']) : status}',
        );
      }
    }
    final page = await shareDetailPage(
      client,
      ref,
      parentId: ref.parentId,
      passCodeToken: passCodeToken,
      credentials: credentials,
    );
    return (
      passCodeToken: passCodeToken,
      files: page.files,
      hasMore: page.hasMore,
    );
  }

  Future<CloudFolderPage> shareDetailPage(
    http.Client client,
    PikPakShareRef ref, {
    required String parentId,
    String passCodeToken = '',
    String pageToken = '',
    CloudCredentials? credentials,
  }) async {
    final data = await _request(
      client,
      'GET',
      '/drive/v1/share/detail',
      credentials: credentials,
      query: {
        'share_id': ref.shareId,
        'parent_id': parentId,
        'pass_code_token': passCodeToken,
        'thumbnail_size': 'SIZE_LARGE',
        'with_audit': 'true',
        'limit': '100',
        'page_token': pageToken,
        'filters':
            '{"phase":{"eq":"PHASE_TYPE_COMPLETE"},"trashed":{"eq":false}}',
      },
    );
    final status = _str(data['share_status']);
    if (status == 'PASS_CODE_EMPTY' || status == 'PASS_CODE_ERROR') {
      throw CloudDriveException('这个 PikPak 分享需要提取码，请带提取码重新粘贴');
    }
    if (status.isNotEmpty && status != 'OK') {
      throw CloudDriveException(
        'PikPak 分享打不开：${_str(data['share_status_text']).isNotEmpty ? _str(data['share_status_text']) : status}',
      );
    }
    final files = [
      for (final file in _parseFiles(data))
        CloudDriveFile(
          id: file.id,
          name: file.name,
          isFolder: file.isFolder,
          kind: file.kind,
          sizeBytes: file.sizeBytes,
          modifiedMs: file.modifiedMs,
          thumbnailUrl: file.thumbnailUrl,
          extra: {...file.extra, 'share_id': ref.shareId},
        ),
    ];
    // 分页 token 借 extra 回传给界面翻页（CloudFolderPage 无此字段）。
    final next = _str(data['next_page_token']);
    return CloudFolderPage(
      files: [
        ...files,
        if (next.isNotEmpty)
          CloudDriveFile(
            id: '__next_page_token__',
            name: '',
            isFolder: false,
            kind: CloudFileKind.other,
            extra: {'next_page_token': next},
          ),
      ],
      hasMore: next.isNotEmpty,
    );
  }

  /// 分享内文件取播放地址。视频免登录可播；非视频分享里不给
  /// 直链（登录转存后取），诚实报错不静默。
  Future<CloudDirectLink> shareFileLink(
    http.Client client,
    PikPakShareRef ref,
    CloudDriveFile file, {
    String passCodeToken = '',
    CloudCredentials? credentials,
  }) async {
    final data = await _request(
      client,
      'GET',
      '/drive/v1/share/file_info',
      credentials: credentials,
      query: {
        'share_id': ref.shareId,
        'file_id': file.id,
        'pass_code_token': passCodeToken,
      },
    );
    final info = data['file_info'];
    final link = linkFromFileInfo(info is Map<String, dynamic> ? info : data);
    if (link == null) {
      throw CloudDriveException(
        file.kind == CloudFileKind.video
            ? 'PikPak 分享视频取不到播放地址'
                  '（免登录播放疑似有大小/时长限制，大文件请登录转存后播）'
            : 'PikPak 分享里的非视频文件不给直链，登录后转存到自己网盘再取',
      );
    }
    return link;
  }

  /// 转存分享文件到自己网盘，返回自己盘里的文件 id。
  /// 异步任务轮询上限 60 秒，超时诚实报错（任务可能仍在跑）。
  Future<String> restoreShareFile(
    http.Client client,
    CloudCredentials credentials,
    PikPakShareRef ref,
    CloudDriveFile file, {
    String passCodeToken = '',
    List<String> ancestorIds = const [],
  }) async {
    final data = await _request(
      client,
      'POST',
      '/drive/v1/share/restore',
      credentials: credentials,
      body: {
        'share_id': ref.shareId,
        'pass_code_token': passCodeToken,
        'file_ids': [file.id],
        'params': {'trace_file_ids': file.id},
        if (ancestorIds.isNotEmpty) 'ancestor_ids': ancestorIds,
      },
    );
    String traceId(Map<String, dynamic> resp) {
      final params = resp['params'];
      final raw = params is Map ? _str(params['trace_file_ids']) : '';
      if (raw.isEmpty) return '';
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return _str(decoded[file.id]);
      } catch (_) {
        // trace 不是 JSON 时按空处理，走任务轮询。
      }
      return '';
    }

    if (_str(data['restore_status']) == 'RESTORE_COMPLETE') {
      final ownId = traceId(data);
      if (ownId.isNotEmpty) return ownId;
    }
    final taskId = _str(data['restore_task_id']);
    if (taskId.isEmpty) {
      throw CloudDriveException('PikPak 转存失败：服务端没有受理');
    }
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final task = await _request(
        client,
        'GET',
        '/drive/v1/tasks/$taskId',
        credentials: credentials,
      );
      final phase = _str(task['phase']);
      if (phase == 'PHASE_TYPE_ERROR') {
        throw CloudDriveException(
          'PikPak 转存失败：${_str(task['message']).isNotEmpty ? _str(task['message']) : '任务出错'}',
        );
      }
      if (phase == 'PHASE_TYPE_COMPLETE') {
        final ownId = traceId(task);
        if (ownId.isNotEmpty) return ownId;
        throw CloudDriveException('PikPak 转存完成但没拿到自己盘里的文件 id');
      }
    }
    throw CloudDriveException('PikPak 转存超时（任务可能仍在后台跑，稍后在网盘里看）');
  }
}

String _str(Object? value) => value == null ? '' : value.toString();

int _int(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is double) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}
