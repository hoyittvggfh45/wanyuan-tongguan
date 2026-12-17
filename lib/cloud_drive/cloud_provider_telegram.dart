/// Telegram 网盘 provider（2026-12-12 用户令「接」）。
///
/// 路子参考 caamer20/Telegram-Drive（MIT）：MTProto 直连、
/// 收藏夹/频道当文件夹；协议层自写（telegram_mtproto.dart），
/// 不搬成品。登录：手机号验证码（+两步验证密码），api_id/
/// api_hash 用户自填不内置。浏览：根目录 = 收藏夹 + 对话列表
/// （频道/群/用户）当文件夹，夹内 = 历史消息里的文件/图片；
/// 搜索走 messages.searchGlobal；播放走本地回环流式代理
/// （Range 分片向 upload.getFile 取流，页内播不落盘）。
/// 刮削走通用链（listFolder/search/directLink 同口径）；
/// 建夹/移动/删除/磁力离线 TG 无此概念，如实不支持。
///
/// 账号风险（界面与 RELEASE_NOTES 同步明示）：这是第三方
/// 客户端登录，Telegram 条款下自动化/滥用可能限流或封号；
/// 正常浏览自己文件风险低但不为零。凭证（auth_key 等）只存
/// 本机混淆存储，不上传。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'cloud_credential_store.dart';
import 'cloud_drive_types.dart';
import 'cloud_providers.dart';
import 'telegram_mtproto.dart';

const telegramProviderId = 'telegram';

/// 登录风险提示（登录弹窗与网盘卡共用，口径一致不夸大不隐瞒）。
const telegramRiskNote =
    '第三方客户端登录：Telegram 条款下自动化或滥用可能被限流甚至封号；'
    '只浏览播放自己收藏夹/频道文件风险较低，但不为零。'
    'api_id/api_hash 在 my.telegram.org 自己申请填入，壳内不内置；'
    '凭证只存本机。';

/// 凭证字段：api_id/api_hash/phone/dc_id/auth_key(base64)/
/// server_salt/user_id/label 外加 dc_keys（JSON：dc→{key,salt}）。
class TelegramSession {
  TelegramSession(this.credentials);
  CloudCredentials credentials;
  final Map<int, TelegramMtprotoClient> _clients = {};

  int get apiId => int.tryParse(credentials.fields['api_id'] ?? '') ?? 0;
  String get apiHash => credentials.fields['api_hash'] ?? '';
  int get homeDc => int.tryParse(credentials.fields['dc_id'] ?? '') ?? 2;

  Map<String, dynamic> _dcKeys() {
    final raw = credentials.fields['dc_keys'] ?? '';
    if (raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : {};
    } catch (_) {
      return {};
    }
  }

  ({Uint8List key, int salt})? _storedKey(int dc) {
    if (dc == homeDc) {
      final key = credentials.fields['auth_key'] ?? '';
      if (key.isNotEmpty) {
        return (
          key: base64Decode(key),
          salt: int.tryParse(credentials.fields['server_salt'] ?? '') ?? 0,
        );
      }
    }
    final entry = _dcKeys()['$dc'];
    if (entry is Map) {
      final key = entry['key'] as String? ?? '';
      if (key.isNotEmpty) {
        return (
          key: base64Decode(key),
          salt: (entry['salt'] as num?)?.toInt() ?? 0,
        );
      }
    }
    return null;
  }

  /// 凭证有变化（新 DC auth_key/盐）时回调，provider 落盘。
  void Function(CloudCredentials credentials)? onChanged;

  void _persistClient(int dc, TelegramMtprotoClient client) {
    final key = client.authKey;
    if (key == null) return;
    final fields = Map<String, String>.of(credentials.fields);
    var changed = false;
    if (dc == homeDc) {
      final encoded = base64Encode(key);
      if (fields['auth_key'] != encoded) {
        fields['auth_key'] = encoded;
        changed = true;
      }
      if (fields['server_salt'] != '${client.serverSalt}') {
        fields['server_salt'] = '${client.serverSalt}';
        changed = true;
      }
    } else {
      final keys = _dcKeys();
      final encoded = base64Encode(key);
      final existing = keys['$dc'];
      if (existing is! Map ||
          existing['key'] != encoded ||
          existing['salt'] != client.serverSalt) {
        keys['$dc'] = {'key': encoded, 'salt': client.serverSalt};
        fields['dc_keys'] = jsonEncode(keys);
        changed = true;
      }
    }
    if (changed) {
      credentials = CloudCredentials(
        fields: fields,
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
        label: credentials.label,
      );
      onChanged?.call(credentials);
    }
  }

  /// 取某 DC 的已连接客户端；跨 DC 时先 export/import 授权。
  Future<TelegramMtprotoClient> clientFor(int dc) async {
    final existing = _clients[dc];
    if (existing != null && existing.isConnected) return existing;
    final stored = _storedKey(dc);
    final client = TelegramMtprotoClient(
      dcId: dc,
      apiId: apiId,
      apiHash: apiHash,
      authKey: stored?.key,
      serverSalt: stored?.salt ?? 0,
    );
    await client.connect();
    _clients[dc] = client;
    _persistClient(dc, client);
    if (dc != homeDc && stored == null) {
      // 新 DC 的 auth_key 还没授权：从主 DC 导出授权导入。
      try {
        final home = await clientFor(homeDc);
        final exported = await home.invoke(
          (TlWriter()
                ..uint32(0xe5bfffcd) // auth.exportAuthorization
                ..int32(dc))
              .build(),
        );
        await client.invoke(
          (TlWriter()
                ..uint32(0xa57a7dad) // auth.importAuthorization
                ..int64(exported.intOf('id'))
                ..bytes(exported.bytesOf('bytes') ?? Uint8List(0)))
              .build(),
        );
        _persistClient(dc, client);
      } on TelegramRpcException catch (e) {
        if (!e.text.contains('AUTH_KEY_UNREGISTERED') &&
            !e.text.contains('USER_ALREADY')) {
          rethrow;
        }
      }
    }
    return client;
  }

  Future<TlObject> invokeHome(Uint8List body) async {
    final client = await clientFor(homeDc);
    final result = await client.invoke(body);
    _persistClient(homeDc, client);
    return result;
  }
}

// ---------------------------------------------------------------------------
// 登录流程
// ---------------------------------------------------------------------------

class TelegramLoginFlow {
  TelegramLoginFlow({
    required this.apiId,
    required this.apiHash,
    required this.phone,
  });

  final int apiId;
  final String apiHash;
  final String phone;

  int dcId = 2;
  TelegramMtprotoClient? _client;
  String _phoneCodeHash = '';
  String codeHint = '';

  Future<TelegramMtprotoClient> _connect(int dc) async {
    dcId = dc;
    final client = TelegramMtprotoClient(
      dcId: dc,
      apiId: apiId,
      apiHash: apiHash,
    );
    await client.connect();
    _client = client;
    return client;
  }

  /// 发验证码。PHONE_MIGRATE_X 时自动切 DC 重发。
  Future<void> sendCode() async {
    var client = _client ?? await _connect(dcId);
    try {
      await _sendCodeOn(client);
    } on TelegramRpcException catch (e) {
      final migrate = RegExp(r'PHONE_MIGRATE_(\d+)').firstMatch(e.text);
      if (migrate == null) rethrow;
      await client.close();
      client = await _connect(int.parse(migrate.group(1)!));
      await _sendCodeOn(client);
    }
  }

  Future<void> _sendCodeOn(TelegramMtprotoClient client) async {
    final result = await client.invoke(
      (TlWriter()
            ..uint32(0xa677244f) // auth.sendCode
            ..string(phone)
            ..int32(apiId)
            ..string(apiHash)
            ..uint32(0xad253d78) // codeSettings
            ..int32(0))
          .build(),
    );
    if (result.id == 0x2390fe44) {
      throw CloudDriveException('已在其他设备确认登录，请重试');
    }
    _phoneCodeHash = result.stringOf('phone_code_hash');
    final type = result.objectOf('type');
    codeHint = switch (type?.id) {
      0x3dbb5986 => '验证码已发到你的 Telegram 应用内',
      0xc000bba2 => '验证码已通过短信发送',
      0x5353e5a7 => 'Telegram 会打电话报验证码',
      _ => '验证码已发送',
    };
  }

  /// 验证码登录。返回凭证；SESSION_PASSWORD_NEEDED 时抛
  /// [TelegramPasswordNeeded]，调用方收密码后调 [checkPassword]。
  Future<CloudCredentials> signIn(String code) async {
    final client = _client;
    if (client == null) throw CloudDriveException('请先发送验证码');
    try {
      final result = await client.invoke(
        (TlWriter()
              ..uint32(0x8d52a951) // auth.signIn
              ..int32(1) // flags: phone_code
              ..string(phone)
              ..string(_phoneCodeHash)
              ..string(code.trim()))
            .build(),
      );
      return _credentialsFromAuthorization(client, result);
    } on TelegramRpcException catch (e) {
      if (e.text.contains('SESSION_PASSWORD_NEEDED')) {
        throw const TelegramPasswordNeeded();
      }
      final migrate = RegExp(r'USER_MIGRATE_(\d+)').firstMatch(e.text);
      if (migrate != null) {
        return _migrateSignIn(client, int.parse(migrate.group(1)!));
      }
      throw CloudDriveException(telegramErrorMessage(e));
    }
  }

  Future<CloudCredentials> _migrateSignIn(
    TelegramMtprotoClient from,
    int toDc,
  ) async {
    final exported = await from.invoke(
      (TlWriter()
            ..uint32(0xe5bfffcd)
            ..int32(toDc))
          .build(),
    );
    final client = await _connect(toDc);
    final result = await client.invoke(
      (TlWriter()
            ..uint32(0xa57a7dad)
            ..int64(exported.intOf('id'))
            ..bytes(exported.bytesOf('bytes') ?? Uint8List(0)))
          .build(),
    );
    return _credentialsFromAuthorization(client, result);
  }

  /// 两步验证密码（SRP）。
  Future<CloudCredentials> checkPassword(String password) async {
    final client = _client;
    if (client == null) throw CloudDriveException('请先发送验证码');
    final account = await client.invoke(
      (TlWriter()..uint32(0x548a30f5)).build(), // account.getPassword
    );
    final algo = account.objectOf('current_algo');
    final srpB = account.bytesOf('srp_B');
    if (algo == null || srpB == null) {
      throw CloudDriveException('账号未设置两步验证密码');
    }
    final proof = telegramSrpProof(
      password: password,
      salt1: algo.bytesOf('salt1') ?? Uint8List(0),
      salt2: algo.bytesOf('salt2') ?? Uint8List(0),
      g: algo.intOf('g'),
      pBytes: algo.bytesOf('p') ?? Uint8List(0),
      srpB: srpB,
    );
    try {
      final result = await client.invoke(
        (TlWriter()
              ..uint32(0xd18b4d16) // auth.checkPassword
              ..uint32(0xd27ff082) // inputCheckPasswordSRP
              ..int64(account.intOf('srp_id'))
              ..bytes(proof.a)
              ..bytes(proof.m1))
            .build(),
      );
      return _credentialsFromAuthorization(client, result);
    } on TelegramRpcException catch (e) {
      throw CloudDriveException(telegramErrorMessage(e));
    }
  }

  CloudCredentials _credentialsFromAuthorization(
    TelegramMtprotoClient client,
    TlObject authorization,
  ) {
    if (authorization.id == 0x44747e9a) {
      throw CloudDriveException('该手机号尚未注册 Telegram，请先在官方应用注册');
    }
    final user = authorization.objectOf('user');
    final firstName = user?.stringOf('first_name') ?? '';
    final lastName = user?.stringOf('last_name') ?? '';
    final username = user?.stringOf('username') ?? '';
    final label = [
      if (firstName.isNotEmpty) firstName,
      if (lastName.isNotEmpty) lastName,
    ].join(' ');
    return CloudCredentials(
      fields: {
        'api_id': '$apiId',
        'api_hash': apiHash,
        'phone': phone,
        'dc_id': '$dcId',
        'auth_key': base64Encode(client.authKey ?? Uint8List(0)),
        'server_salt': '${client.serverSalt}',
        'user_id': '${user?.intOf('id') ?? 0}',
        if (username.isNotEmpty) 'username': username,
      },
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
      label: label.isEmpty ? phone : label,
    );
  }

  Future<void> dispose() async {
    await _client?.close();
  }
}

class TelegramPasswordNeeded implements Exception {
  const TelegramPasswordNeeded();
}

/// rpc_error → 人话。
String telegramErrorMessage(TelegramRpcException e) {
  final text = e.text;
  if (text.contains('PHONE_NUMBER_INVALID')) return '手机号格式不对（带国家码，如 +86…）';
  if (text.contains('PHONE_CODE_INVALID')) return '验证码不对';
  if (text.contains('PHONE_CODE_EXPIRED')) return '验证码已过期，请重新发送';
  if (text.contains('PASSWORD_HASH_INVALID')) return '两步验证密码不对';
  if (text.contains('API_ID_INVALID')) return 'api_id/api_hash 不对';
  if (text.contains('AUTH_KEY_UNREGISTERED') ||
      text.contains('SESSION_REVOKED') ||
      text.contains('USER_DEACTIVATED')) {
    return 'Telegram 登录已失效，请重新登录';
  }
  final flood = RegExp(r'FLOOD_WAIT_(\d+)').firstMatch(text);
  if (flood != null) return '操作太频繁，Telegram 要求等 ${flood.group(1)} 秒';
  if (text.contains('FILE_REFERENCE_EXPIRED')) return '文件引用已过期，请刷新列表重试';
  return 'Telegram 错误：$text';
}

// ---------------------------------------------------------------------------
// Peer / 文件映射（纯函数，单测覆盖）
// ---------------------------------------------------------------------------

/// 文件夹 id：`peer:<kind>:<id>:<accessHash>`，收藏夹 `peer:self:0:0`。
String telegramFolderId(String kind, int id, int accessHash) =>
    'peer:$kind:$id:$accessHash';

({String kind, int id, int accessHash})? telegramParseFolderId(String value) {
  final parts = value.split(':');
  if (parts.length != 4 || parts[0] != 'peer') return null;
  return (
    kind: parts[1],
    id: int.tryParse(parts[2]) ?? 0,
    accessHash: int.tryParse(parts[3]) ?? 0,
  );
}

void _writeInputPeer(TlWriter writer, String kind, int id, int accessHash) {
  switch (kind) {
    case 'self':
      writer.uint32(0x7da07ec9); // inputPeerSelf
    case 'user':
      writer
        ..uint32(0xdde8a54c)
        ..int64(id)
        ..int64(accessHash);
    case 'chat':
      writer
        ..uint32(0x35a95cb9)
        ..int64(id);
    case 'channel':
      writer
        ..uint32(0x27bcbbfc)
        ..int64(id)
        ..int64(accessHash);
    default:
      writer.uint32(0x7f3b18ea); // inputPeerEmpty
  }
}

String _peerKindOf(TlObject peer) => switch (peer.id) {
  0x59511722 => 'user',
  0x36c6019a => 'chat',
  0xa2a5371e => 'channel',
  _ => '',
};

int _peerIdOf(TlObject peer) =>
    peer.intOf('user_id') + peer.intOf('chat_id') + peer.intOf('channel_id');

String _mimeExtension(String mime) => switch (mime) {
  'video/mp4' => 'mp4',
  'video/x-matroska' => 'mkv',
  'video/quicktime' => 'mov',
  'video/webm' => 'webm',
  'audio/mpeg' => 'mp3',
  'audio/flac' => 'flac',
  'audio/ogg' => 'ogg',
  'image/jpeg' => 'jpg',
  'image/png' => 'png',
  'image/webp' => 'webp',
  'image/gif' => 'gif',
  'application/pdf' => 'pdf',
  _ => 'bin',
};

/// 一条消息 → 网盘文件（无媒体/媒体不支持回 null）。
/// [peerKind]/[peerId]/[peerAccessHash] 是消息所在对话。
CloudDriveFile? telegramFileFromMessage(
  TlObject message, {
  required String peerKind,
  required int peerId,
  required int peerAccessHash,
}) {
  final media = message.objectOf('media');
  if (media == null) return null;
  final msgId = message.intOf('id');
  final date = message.intOf('date');
  final caption = message.stringOf('message').trim();
  final extraBase = <String, String>{
    'tg_peer_kind': peerKind,
    'tg_peer_id': '$peerId',
    'tg_peer_access_hash': '$peerAccessHash',
    'tg_msg_id': '$msgId',
  };
  if (media.id == 0x4cf4d72d) {
    // messageMediaDocument
    final document = media.objectOf('document');
    if (document == null || document.id == 0x36f8c871) return null;
    final mime = document.stringOf('mime_type');
    var fileName = '';
    int? duration;
    var isVideoAttr = false;
    var isAudioAttr = false;
    for (final attr in document.objectsOf('attributes')) {
      if (attr.id == 0x15590068) fileName = attr.stringOf('file_name');
      if (attr.id == 0xd38ff1c2) {
        isVideoAttr = true;
        duration = (attr.fields['duration'] as num?)?.round();
      }
      if (attr.id == 0x9852f9c6) {
        isAudioAttr = true;
        duration = attr.intOf('duration');
        final title = attr.stringOf('title');
        if (fileName.isEmpty && title.isNotEmpty) {
          fileName = '$title.${_mimeExtension(mime)}';
        }
      }
    }
    if (fileName.isEmpty) {
      final base = caption.isEmpty
          ? 'TG文件_$msgId'
          : caption.split('\n').first.trim();
      fileName = '$base.${_mimeExtension(mime)}';
    }
    var kind = classifyCloudFile(name: fileName, isFolder: false);
    if (kind == CloudFileKind.other && mime.startsWith('video/')) {
      kind = CloudFileKind.video;
    } else if (kind == CloudFileKind.other && mime.startsWith('audio/')) {
      kind = CloudFileKind.audio;
    } else if (kind == CloudFileKind.other && mime.startsWith('image/')) {
      kind = CloudFileKind.image;
    }
    if (isVideoAttr) kind = CloudFileKind.video;
    if (isAudioAttr && kind == CloudFileKind.other) {
      kind = CloudFileKind.audio;
    }
    // 缩略图：取 document.thumbs 里最大的 photoSize type。
    var thumbType = '';
    var thumbArea = -1;
    for (final thumb in document.objectsOf('thumbs')) {
      final area = thumb.intOf('w') * thumb.intOf('h');
      if (area > thumbArea && thumb.stringOf('type').isNotEmpty) {
        thumbArea = area;
        thumbType = thumb.stringOf('type');
      }
    }
    return CloudDriveFile(
      id: 'tg:$peerKind:$peerId:$msgId:${document.intOf('id')}',
      name: fileName,
      isFolder: false,
      kind: kind,
      sizeBytes: document.intOf('size'),
      modifiedMs: date * 1000,
      durationSeconds: duration,
      extra: {
        ...extraBase,
        'tg_doc_id': '${document.intOf('id')}',
        'tg_access_hash': '${document.intOf('access_hash')}',
        'tg_file_reference': base64Encode(
          document.bytesOf('file_reference') ?? Uint8List(0),
        ),
        'tg_dc_id': '${document.intOf('dc_id')}',
        'tg_mime': mime,
        if (thumbType.isNotEmpty) 'tg_thumb_type': thumbType,
      },
    );
  }
  if (media.id == 0x695150d7) {
    // messageMediaPhoto
    final photo = media.objectOf('photo');
    if (photo == null || photo.id == 0x2331b22d) return null;
    var bestType = '';
    var bestArea = -1;
    var bestSize = 0;
    for (final size in photo.objectsOf('sizes')) {
      final area = size.intOf('w') * size.intOf('h');
      if (area > bestArea && size.stringOf('type').isNotEmpty) {
        bestArea = area;
        bestType = size.stringOf('type');
        bestSize = size.intOf('size');
      }
    }
    if (bestType.isEmpty) return null;
    final base = caption.isEmpty
        ? 'TG图片_$msgId'
        : caption.split('\n').first.trim();
    return CloudDriveFile(
      id: 'tg:$peerKind:$peerId:$msgId:${photo.intOf('id')}',
      name: '$base.jpg',
      isFolder: false,
      kind: CloudFileKind.image,
      sizeBytes: bestSize,
      modifiedMs: date * 1000,
      extra: {
        ...extraBase,
        'tg_photo_id': '${photo.intOf('id')}',
        'tg_access_hash': '${photo.intOf('access_hash')}',
        'tg_file_reference': base64Encode(
          photo.bytesOf('file_reference') ?? Uint8List(0),
        ),
        'tg_dc_id': '${photo.intOf('dc_id')}',
        'tg_mime': 'image/jpeg',
        'tg_thumb_type': bestType,
      },
    );
  }
  return null;
}

// ---------------------------------------------------------------------------
// 本地流式代理（Range 分片 → upload.getFile）
// ---------------------------------------------------------------------------

/// Range 头解析：回 (start, endInclusive)；无/非法回 null（整文件）。
(int, int)? telegramParseRange(String? header, int total) {
  if (header == null || total <= 0) return null;
  final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(header.trim());
  if (match == null) return null;
  final startText = match.group(1)!;
  final endText = match.group(2)!;
  if (startText.isEmpty && endText.isEmpty) return null;
  if (startText.isEmpty) {
    final suffix = int.tryParse(endText) ?? 0;
    if (suffix <= 0) return null;
    return (max(0, total - suffix), total - 1);
  }
  final start = int.tryParse(startText) ?? -1;
  if (start < 0 || start >= total) return null;
  final end = endText.isEmpty
      ? total - 1
      : min(total - 1, int.tryParse(endText) ?? total - 1);
  if (end < start) return null;
  return (start, end);
}

class _TelegramStreamEntry {
  _TelegramStreamEntry({
    required this.session,
    required this.file,
    required this.thumbOnly,
  });
  final TelegramSession session;
  CloudDriveFile file;
  final bool thumbOnly;
  int chunkOffset = -1;
  Uint8List chunk = Uint8List(0);
}

/// 回环流服务器单例：token 路径防猜，Range 支持拖动进度。
class TelegramStreamServer {
  TelegramStreamServer._();
  static final TelegramStreamServer instance = TelegramStreamServer._();

  HttpServer? _server;
  final Map<String, _TelegramStreamEntry> _entries = {};
  static const chunkSize = 512 * 1024;

  Future<String> register({
    required TelegramSession session,
    required CloudDriveFile file,
    bool thumbOnly = false,
  }) async {
    final server = _server ??= await _start();
    final rng = Random.secure();
    final token = base64Url
        .encode(List.generate(18, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
    _entries[token] = _TelegramStreamEntry(
      session: session,
      file: file,
      thumbOnly: thumbOnly,
    );
    if (_entries.length > 256) {
      _entries.remove(_entries.keys.first);
    }
    final name = Uri.encodeComponent(file.name);
    return 'http://127.0.0.1:${server.port}/tg/$token/$name';
  }

  Future<HttpServer> _start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    final entry = segments.length >= 2 ? _entries[segments[1]] : null;
    if (entry == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    try {
      final total = entry.thumbOnly ? 0 : entry.file.sizeBytes;
      final range = telegramParseRange(request.headers.value('range'), total);
      final start = range?.$1 ?? 0;
      final end = range?.$2 ?? (total > 0 ? total - 1 : -1);
      request.response.headers.set('Accept-Ranges', 'bytes');
      request.response.headers.contentType = ContentType.parse(
        entry.thumbOnly
            ? 'image/jpeg'
            : (entry.file.extra['tg_mime'] ?? 'application/octet-stream'),
      );
      if (range != null) {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          'Content-Range',
          'bytes $start-$end/$total',
        );
        request.response.contentLength = end - start + 1;
      } else if (total > 0) {
        request.response.contentLength = total;
      }
      if (request.method == 'HEAD') {
        await request.response.close();
        return;
      }
      request.response.bufferOutput = false;
      var offset = start;
      final limit = end >= 0 ? end + 1 : 1 << 62;
      while (offset < limit) {
        final want = min(chunkSize, limit - offset);
        final bytes = await _fetch(entry, offset, want);
        if (bytes.isEmpty) break;
        request.response.add(bytes);
        offset += bytes.length;
        if (entry.thumbOnly) break;
      }
      await request.response.close();
    } catch (e) {
      try {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.write('$e');
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<Uint8List> _fetch(
    _TelegramStreamEntry entry,
    int offset,
    int length,
  ) async {
    if (entry.thumbOnly) {
      return _getFile(entry, 0, chunkSize, thumb: true);
    }
    final aligned = offset - (offset % chunkSize);
    if (entry.chunkOffset != aligned || entry.chunk.isEmpty) {
      entry.chunk = await _getFile(entry, aligned, chunkSize);
      entry.chunkOffset = aligned;
    }
    final from = offset - aligned;
    if (from >= entry.chunk.length) return Uint8List(0);
    final to = min(entry.chunk.length, from + length);
    return Uint8List.sublistView(entry.chunk, from, to);
  }

  Future<Uint8List> _getFile(
    _TelegramStreamEntry entry,
    int offset,
    int limit, {
    bool thumb = false,
    bool retriedReference = false,
  }) async {
    final extra = entry.file.extra;
    final dc = int.tryParse(extra['tg_dc_id'] ?? '') ?? entry.session.homeDc;
    final client = await entry.session.clientFor(dc);
    final writer = TlWriter()
      ..uint32(0xbe5335be) // upload.getFile
      ..int32(2); // flags: cdn_supported
    final reference = base64Decode(extra['tg_file_reference'] ?? '');
    if (extra.containsKey('tg_photo_id')) {
      writer
        ..uint32(0x40181ffe) // inputPhotoFileLocation
        ..int64(int.parse(extra['tg_photo_id']!))
        ..int64(int.parse(extra['tg_access_hash'] ?? '0'))
        ..bytes(reference)
        ..string(extra['tg_thumb_type'] ?? 'x');
    } else {
      writer
        ..uint32(0xbad07584) // inputDocumentFileLocation
        ..int64(int.parse(extra['tg_doc_id'] ?? '0'))
        ..int64(int.parse(extra['tg_access_hash'] ?? '0'))
        ..bytes(reference)
        ..string(thumb ? (extra['tg_thumb_type'] ?? '') : '');
    }
    writer
      ..int64(offset)
      ..int32(limit);
    try {
      final result = await client.invoke(writer.build());
      if (result.id == 0xf18cda44) {
        throw CloudDriveException(
          '该文件在 Telegram CDN 上，当前版本暂不支持 CDN 取流；'
          '转发到自己收藏夹后可播',
        );
      }
      return result.bytesOf('bytes') ?? Uint8List(0);
    } on TelegramRpcException catch (e) {
      if (e.text.contains('FILE_REFERENCE_EXPIRED') && !retriedReference) {
        final refreshed = await _refreshReference(entry);
        if (refreshed) {
          return _getFile(
            entry,
            offset,
            limit,
            thumb: thumb,
            retriedReference: true,
          );
        }
      }
      throw CloudDriveException(telegramErrorMessage(e));
    }
  }

  /// file_reference 过期：按 peer+msg 重新取消息刷新引用。
  Future<bool> _refreshReference(_TelegramStreamEntry entry) async {
    final extra = entry.file.extra;
    final peerKind = extra['tg_peer_kind'] ?? '';
    final peerId = int.tryParse(extra['tg_peer_id'] ?? '') ?? 0;
    final peerHash = int.tryParse(extra['tg_peer_access_hash'] ?? '') ?? 0;
    final msgId = int.tryParse(extra['tg_msg_id'] ?? '') ?? 0;
    if (msgId == 0) return false;
    final writer = TlWriter();
    if (peerKind == 'channel') {
      writer
        ..uint32(0xad006c08) // channels.getMessages
        ..uint32(0xf35aec28) // inputChannel
        ..int64(peerId)
        ..int64(peerHash);
    } else {
      writer.uint32(0x63c66506); // messages.getMessages
    }
    writer
      ..vectorHeader(1)
      ..uint32(0x2116ec07) // inputMessageID
      ..int32(msgId);
    final result = await entry.session.invokeHome(writer.build());
    for (final message in result.objectsOf('messages')) {
      final file = telegramFileFromMessage(
        message,
        peerKind: peerKind,
        peerId: peerId,
        peerAccessHash: peerHash,
      );
      if (file != null && file.id == entry.file.id) {
        entry.file = file;
        entry.chunkOffset = -1;
        entry.chunk = Uint8List(0);
        return true;
      }
    }
    return false;
  }
}

// ---------------------------------------------------------------------------
// Provider 本体
// ---------------------------------------------------------------------------

class TelegramProvider implements CloudDriveProvider {
  TelegramProvider();

  TelegramSession? _session;
  String _sessionKey = '';

  /// 文件夹分页游标：folderId → 下一页 offset_id（顺序翻页口径）。
  final Map<String, int> _historyOffsets = {};
  final Map<String, ({int date, int id, String kind, int peerId, int hash})>
  _dialogOffsets = {};

  @override
  String get id => telegramProviderId;
  @override
  String get displayName => 'TG网盘';
  @override
  String get appName => 'Telegram';
  @override
  String get rootFolderId => '';
  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;
  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  TelegramSession _sessionFor(CloudCredentials credentials) {
    final key =
        '${credentials.fields['auth_key']}|${credentials.fields['dc_id']}';
    if (_session == null || _sessionKey != key) {
      _session = TelegramSession(credentials)
        ..onChanged = (updated) => onCredentialsRefreshed?.call(id, updated);
      _sessionKey = key;
    } else {
      _session!.credentials = credentials;
    }
    return _session!;
  }

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    throw CloudDriveException('TG网盘用手机号验证码登录，不走扫码');
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    throw CloudDriveException('TG网盘用手机号验证码登录，不走扫码');
  }

  Future<TlObject> _invoke(CloudCredentials credentials, Uint8List body) async {
    try {
      return await _sessionFor(credentials).invokeHome(body);
    } on TelegramRpcException catch (e) {
      if (e.text.contains('AUTH_KEY_UNREGISTERED') ||
          e.text.contains('SESSION_REVOKED')) {
        onSessionExpired?.call(id, credentials.fields['cookie'] ?? '');
      }
      throw CloudDriveException(telegramErrorMessage(e));
    } on TelegramProtocolException catch (e) {
      throw CloudDriveException('Telegram 连接失败：${e.message}');
    } on SocketException catch (e) {
      throw CloudDriveException('连不上 Telegram 服务器：${e.message}');
    }
  }

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    if (folderId.isEmpty || folderId == rootFolderId) {
      return _listDialogs(credentials, page);
    }
    final peer = telegramParseFolderId(folderId);
    if (peer == null) {
      throw CloudDriveException('TG 文件夹 id 不认识：$folderId');
    }
    return _listHistory(credentials, folderId, peer, page);
  }

  Future<CloudFolderPage> _listDialogs(
    CloudCredentials credentials,
    int page,
  ) async {
    final session = _sessionFor(credentials);
    var offsetDate = 0;
    var offsetId = 0;
    var offsetKind = '';
    var offsetPeerId = 0;
    var offsetHash = 0;
    if (page > 1) {
      final saved = _dialogOffsets['root'];
      if (saved != null) {
        offsetDate = saved.date;
        offsetId = saved.id;
        offsetKind = saved.kind;
        offsetPeerId = saved.peerId;
        offsetHash = saved.hash;
      }
    }
    final writer = TlWriter()
      ..uint32(0xa0f4cb4f) // messages.getDialogs
      ..int32(0) // flags
      ..int32(offsetDate)
      ..int32(offsetId);
    if (offsetKind.isEmpty) {
      writer.uint32(0x7f3b18ea); // inputPeerEmpty
    } else {
      _writeInputPeer(writer, offsetKind, offsetPeerId, offsetHash);
    }
    writer
      ..int32(100)
      ..int64(0);
    final result = await _invoke(credentials, writer.build());
    final users = <int, TlObject>{
      for (final user in result.objectsOf('users')) user.intOf('id'): user,
    };
    final chats = <int, TlObject>{
      for (final chat in result.objectsOf('chats')) chat.intOf('id'): chat,
    };
    final selfId = int.tryParse(credentials.fields['user_id'] ?? '') ?? 0;
    final folders = <CloudDriveFile>[];
    if (page == 1) {
      folders.add(
        CloudDriveFile(
          id: telegramFolderId('self', selfId, 0),
          name: '收藏夹',
          isFolder: true,
          kind: CloudFileKind.folder,
        ),
      );
    }
    TlObject? lastDialog;
    for (final dialog in result.objectsOf('dialogs')) {
      lastDialog = dialog;
      final peer = dialog.objectOf('peer');
      if (peer == null) continue;
      final kind = _peerKindOf(peer);
      final peerId = _peerIdOf(peer);
      if (kind == 'user' && peerId == selfId) continue; // 收藏夹已置顶
      String name;
      var accessHash = 0;
      if (kind == 'user') {
        final user = users[peerId];
        if (user == null || user.id == 0xd3bc4b7a) continue;
        accessHash = user.intOf('access_hash');
        name = [
          user.stringOf('first_name'),
          user.stringOf('last_name'),
        ].where((part) => part.isNotEmpty).join(' ');
        if (name.isEmpty) name = user.stringOf('username');
      } else {
        final chat = chats[peerId];
        if (chat == null) continue;
        accessHash = chat.intOf('access_hash');
        name = chat.stringOf('title');
      }
      if (name.isEmpty) name = 'TG对话_$peerId';
      folders.add(
        CloudDriveFile(
          id: telegramFolderId(kind, peerId, accessHash),
          name: name,
          isFolder: true,
          kind: CloudFileKind.folder,
        ),
      );
    }
    final total = result.intOf('count', folders.length);
    final hasMore = result.id == 0x71e094f3 && folders.length < total;
    if (hasMore && lastDialog != null) {
      final peer = lastDialog.objectOf('peer');
      final messages = result.objectsOf('messages');
      final topId = lastDialog.intOf('top_message');
      var date = 0;
      for (final message in messages) {
        if (message.intOf('id') == topId) date = message.intOf('date');
      }
      final kind = peer == null ? '' : _peerKindOf(peer);
      final peerId = peer == null ? 0 : _peerIdOf(peer);
      final hash = kind == 'user'
          ? (users[peerId]?.intOf('access_hash') ?? 0)
          : (chats[peerId]?.intOf('access_hash') ?? 0);
      _dialogOffsets['root'] = (
        date: date,
        id: topId,
        kind: kind,
        peerId: peerId,
        hash: hash,
      );
    }
    // session 变量防未用警告的真实用途：确保会话已建（凭证刷新回调）。
    session.credentials = credentials;
    return CloudFolderPage(files: folders, hasMore: hasMore, total: total);
  }

  Future<CloudFolderPage> _listHistory(
    CloudCredentials credentials,
    String folderId,
    ({String kind, int id, int accessHash}) peer,
    int page,
  ) async {
    var offsetId = page <= 1 ? 0 : (_historyOffsets[folderId] ?? 0);
    final files = <CloudDriveFile>[];
    var hasMore = false;
    // 一页凑满约 50 个媒体文件（历史里混着纯文本消息，多拉几批）。
    for (var batch = 0; batch < 10 && files.length < 50; batch++) {
      final writer = TlWriter()..uint32(0x4423e6c5); // getHistory
      _writeInputPeer(writer, peer.kind, peer.id, peer.accessHash);
      writer
        ..int32(offsetId)
        ..int32(0) // offset_date
        ..int32(0) // add_offset
        ..int32(100)
        ..int32(0) // max_id
        ..int32(0) // min_id
        ..int64(0); // hash
      final result = await _invoke(credentials, writer.build());
      final messages = result.objectsOf('messages');
      if (messages.isEmpty) {
        hasMore = false;
        break;
      }
      for (final message in messages) {
        final file = telegramFileFromMessage(
          message,
          peerKind: peer.kind,
          peerId: peer.id,
          peerAccessHash: peer.accessHash,
        );
        if (file != null) files.add(await _withThumbnail(credentials, file));
      }
      offsetId = messages.last.intOf('id');
      final count = result.intOf('count', messages.length);
      hasMore = messages.length >= 100 || count > messages.length;
      if (messages.length < 100) {
        hasMore = false;
        break;
      }
    }
    _historyOffsets[folderId] = offsetId;
    return CloudFolderPage(files: files, hasMore: hasMore);
  }

  Future<CloudDriveFile> _withThumbnail(
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    if ((file.extra['tg_thumb_type'] ?? '').isEmpty) return file;
    try {
      final url = await TelegramStreamServer.instance.register(
        session: _sessionFor(credentials),
        file: file,
        thumbOnly: true,
      );
      return CloudDriveFile(
        id: file.id,
        name: file.name,
        isFolder: file.isFolder,
        kind: file.kind,
        sizeBytes: file.sizeBytes,
        modifiedMs: file.modifiedMs,
        durationSeconds: file.durationSeconds,
        thumbnailUrl: url,
        extra: file.extra,
      );
    } catch (_) {
      return file;
    }
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    final writer = TlWriter()
      ..uint32(0x4bc6589a) // messages.searchGlobal
      ..int32(0) // flags
      ..string(keyword)
      ..uint32(0x57e2f66c) // inputMessagesFilterEmpty
      ..int32(0) // min_date
      ..int32(0) // max_date
      ..int32(0) // offset_rate
      ..uint32(0x7f3b18ea) // offset_peer empty
      ..int32(0) // offset_id
      ..int32(50);
    final result = await _invoke(credentials, writer.build());
    final users = <int, TlObject>{
      for (final user in result.objectsOf('users')) user.intOf('id'): user,
    };
    final chats = <int, TlObject>{
      for (final chat in result.objectsOf('chats')) chat.intOf('id'): chat,
    };
    final files = <CloudDriveFile>[];
    for (final message in result.objectsOf('messages')) {
      final peer = message.objectOf('peer_id');
      if (peer == null) continue;
      final kind = _peerKindOf(peer);
      final peerId = _peerIdOf(peer);
      final hash = kind == 'user'
          ? (users[peerId]?.intOf('access_hash') ?? 0)
          : (chats[peerId]?.intOf('access_hash') ?? 0);
      final file = telegramFileFromMessage(
        message,
        peerKind: kind,
        peerId: peerId,
        peerAccessHash: hash,
      );
      if (file != null) files.add(await _withThumbnail(credentials, file));
    }
    return files;
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    if (!file.extra.containsKey('tg_doc_id') &&
        !file.extra.containsKey('tg_photo_id')) {
      throw CloudDriveException('TG 文件信息不全，请刷新列表后重试');
    }
    final url = await TelegramStreamServer.instance.register(
      session: _sessionFor(credentials),
      file: file,
    );
    return CloudDirectLink(url: url);
  }

  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    throw CloudDriveException('TG网盘没有文件夹概念（收藏夹/频道当文件夹），不支持建夹');
  }

  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    throw CloudDriveException('TG网盘不支持移动文件（刮削归档移动跳过 TG）');
  }

  @override
  bool get supportsDeleteFolder => false;

  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    throw CloudDriveException('TG网盘不支持删除文件夹');
  }
}
