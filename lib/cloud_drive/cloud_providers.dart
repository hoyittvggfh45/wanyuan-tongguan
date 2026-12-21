/// 五家网盘的登录 + 文件列表 + 直链客户端。
///
/// 协议来源：115/夸克/百度三家的 QR 流程与接口地址是从 TVBox_Web
/// 的 index.js 混淆包里抽出的协议事实（本文件按协议自己实现，不抄
/// 它的代码）；阿里云盘在 TVBox_Web 里没有扫码登录，按公开的阿里云盘
/// OpenAPI 协议实现；移动云盘（139 云盘）走手机号 + 短信验证码登录，
/// 实现在 cloud_provider_139.dart 里（同源头的 new139 协议）。2026-11-14 已实测四家的二维码参数接口均可匿名
/// 调通（见 ~/workspace/moyi_tvboxweb_port/DESIGN.md）；轮询、登录、
/// 列表、直链四步需真账号，均未实测，列为手机待验。
///
/// 115 登录（2026-12-10 补五种登入，见 [Pan115Provider] 内各方法注释）：
/// 扫码（QR token + 轮询 + 换凭证）、账号密码（115 官网 login-api.js
/// 的 getKey RSA + /login/login）、手机号验证码（/code/sms/login 发码 +
/// /login/vip 校验）、开放平台 OAuth（PKCE 设备码 + refresh_token 粘贴）、
/// 电视端登录码（tv token + 轮询 + tv 换凭证）。协议出处：115 官网
/// login-api.js（cdnassets.115.com）、p115client（ChenyangGao）、
/// 115-sdk-go（xhofe）。实测记录见 ~/workspace/hongmeng/REPORT_115_LOGIN_1280.md：
/// QR token/轮询/换凭证、OAuth 设备码、密码登录报错口径均已匿名实测；
/// 密码/短信/登录码/开放令牌的真账号全链仍待真机验。
///
/// 所有请求都走注入的 [http.Client]，便于单测用假客户端替换。
/// 凭证只存在 [CloudCredentialStore] 里，不进日志、不出本机。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;

import 'cloud_115_upload.dart';
import 'cloud_credential_store.dart';
import 'cloud_drive_types.dart';
import 'cloud_m115_crypto.dart';
import 'cloud_provider_139.dart';
import 'cloud_provider_pikpak.dart';
import 'cloud_provider_selfhosted.dart';
import 'cloud_provider_telegram.dart';

/// 网盘侧的错误（面向用户的中文消息，由引擎转成 AppFailure）。
class CloudDriveException implements Exception {
  CloudDriveException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 二维码登录会话（一次扫码流程的状态）。
class QrLoginSession {
  const QrLoginSession({
    required this.qrContent,
    required this.qrImageUrl,
    required this.message,
    required this.state,
    required this.expiresAt,
  });

  /// 二维码内容（URL 字符串，应用内用二维码编码器画成图）。
  /// 走图片地址的网盘（百度）这里为空。
  final String qrContent;

  /// 二维码图片地址（百度直接给图）；不用图片的网盘这里为空。
  final String qrImageUrl;

  /// 提示文案（“请用 XX App 扫码确认”）。
  final String message;

  /// 轮询用的不透明状态（各家自己解释，引擎不解析）。
  final Map<String, String> state;

  /// 会话过期时间（界面据此停轮询、显示“二维码已过期”）。
  final DateTime expiresAt;
}

enum QrPollStatus {
  /// 等待扫码。
  waiting,

  /// 已扫码、等待在 App 内确认。
  scanned,

  /// 登录成功（带凭证）。
  success,

  /// 二维码已过期。
  expired,

  /// 流程失败（带原因）。
  failed,
}

class QrPollResult {
  const QrPollResult({
    required this.status,
    this.credentials,
    this.message = '',
  });

  final QrPollStatus status;
  final CloudCredentials? credentials;
  final String message;
}

/// 文件夹一页的列表结果。
class CloudFolderPage {
  const CloudFolderPage({
    required this.files,
    required this.hasMore,
    this.total = -1,
  });

  final List<CloudDriveFile> files;
  final bool hasMore;

  /// 总数；网盘没给时为 -1（未知）。
  final int total;
}

/// 直链结果：播放器直接用的地址 + 请求头。
class CloudDirectLink {
  const CloudDirectLink({
    required this.url,
    this.headers = const {},
    this.isTranscoded = false,
    this.downloadCookie,
    this.expiresAtMs = 0,
    this.linkF,
    this.fetchUserAgent,
  });

  final String url;
  final Map<String, String> headers;

  /// 是否转码流（夸克 v2/play 兜底）；仍是直链数据，不嵌网页播放器。
  final bool isTranscoded;

  /// 115：取链响应 Set-Cookie 里那对下载会话 Cookie（单对
  /// `32 位 hex=32 位 hex`），直链 f=3 时取文件必须带它。
  /// 不是账号 Cookie，账号 Cookie 绝不发给 CDN。
  final String? downloadCookie;

  /// 115：直链过期时间（URL 里 `t` 参数换算的毫秒时间戳）；0 = 未知。
  final int expiresAtMs;

  /// 115：直链 URL 里 `f` 参数（取文件时的请求头要求）：null = 没给，
  /// 0 = 无要求，1 = UA 必须与取链时一致，3 = UA 一致 + 带
  /// [downloadCookie]。[headers] 已按这个契约组装好，这里留作记录。
  final int? linkF;

  /// 取链时用的 UA；null = 不适用。115 取链 UA 置空，所以这里的
  /// 空串是有效值：播放器侧必须同样发空 UA（发不出空 UA 的播放器核
  /// 需要各自的字面量兜底，见 REPORT 的问题 6 清单）。
  final String? fetchUserAgent;
}

/// 115 账号信息（provider 层读取；网盘页账号信息位展示）。
class Pan115AccountInfo {
  const Pan115AccountInfo({
    required this.userId,
    this.nickname = '',
    this.avatarUrl = '',
    this.vipExpireSeconds = 0,
    this.vipForever = false,
  });

  /// 账号数字 id（转码安卓路的请求体必须带它）。
  final String userId;
  final String nickname;
  final String avatarUrl;

  /// VIP 到期时间（epoch 秒）；0 = 没拿到/不是 VIP。
  final int vipExpireSeconds;

  /// 是否永久 VIP。
  final bool vipForever;
}

/// 是不是在期会员（纯判定，夹具可测）：永久 VIP 恒真；
/// 否则看到期时间——到期为 0 是「没拿到/不是 VIP」的
/// 口径（见 [Pan115AccountInfo.vipExpireSeconds]），算非
/// 会员，不臆造。会员权益（下载速度/离线秒下）是 115 服
/// 务端按账号执行的，取链请求本身没有会员分流（见
/// [Pan115Provider.directLink]，全账号同一条），本判定
/// 只用于如实展示，不驱动任何假开关。
bool pan115IsVip(Pan115AccountInfo info, {int? nowSeconds}) {
  if (info.vipForever) return true;
  final now = nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return info.vipExpireSeconds > now;
}

/// 115 容量信息（字节）。
class Pan115SpaceInfo {
  const Pan115SpaceInfo({
    required this.totalBytes,
    required this.usedBytes,
    required this.remainBytes,
  });

  final int totalBytes;
  final int usedBytes;
  final int remainBytes;
}

/// 115 上传信息（files/uploadinfo）：userkey 是 initupload 签名的
/// 必需品；sizeLimit 是单文件上限（字节），0 = 接口没给。
class Pan115UploadInfo {
  const Pan115UploadInfo({
    required this.userId,
    required this.userKey,
    this.sizeLimit = 0,
    this.uploadAllowed = true,
    this.uploadAllowedMsg = '',
  });

  final String userId;
  final String userKey;
  final int sizeLimit;
  final bool uploadAllowed;
  final String uploadAllowedMsg;
}

/// initupload 的结果（响应是扁平 JSON，没有 data 包裹）。
/// status：1 需要上传（走 OSS），2 秒传成功，7 需要二次校验
/// （带 signKey/signCheck 再 init 一次）。
class Pan115UploadInit {
  const Pan115UploadInit({
    required this.status,
    this.signKey = '',
    this.signCheck = '',
    this.bucket = '',
    this.objectKey = '',
    this.callback = '',
    this.callbackVar = '',
  });

  final int status;
  final String signKey;
  final String signCheck;
  final String bucket;
  final String objectKey;
  final String callback;
  final String callbackVar;
}

/// 转码安卓路取地址与播放共用的 UA：m3u8 里的链接绑取它时的 UA，
/// 两边不一致会被拒（f=1/3 校验）。
const pan115TranscodeUserAgent = 'Mozilla/5.0';

/// 转码响应 data 解密后的明文 → 直链（纯函数，单测直接覆盖：
/// RSA 剥壳的正确性由 cloud_m115_crypto 的交叉向量背书，服务端
/// 密文要私钥才能造、单测里造不出来）。video_url 按 height 取
/// 最高档，拼 &id={fid}；没有可用地址时按 queue_url 区分
/// 「正在转码 / 没有转码版本」如实报错。
CloudDirectLink buildPan115TranscodeLink(
  Map<String, dynamic> dataObj, {
  required String fileId,
  String? downloadCookie,
}) {
  String? bestUrl;
  var bestHeight = -1;
  final variants = dataObj['video_url'];
  if (variants is List) {
    for (final variant in variants) {
      if (variant is! Map<String, dynamic>) continue;
      final url = _asString(variant['url']);
      final height = _asInt(variant['height']);
      if (url.isNotEmpty && height > bestHeight) {
        bestHeight = height;
        bestUrl = url;
      }
    }
  }
  if (bestUrl == null) {
    if (_asString(dataObj['queue_url']).isNotEmpty) {
      throw CloudDriveException('视频正在转码，请稍后再试');
    }
    throw CloudDriveException('这个视频没有转码版本');
  }
  var url = bestUrl;
  if (fileId.isNotEmpty) {
    url = url.contains('?') ? '$url&id=$fileId' : '$url?id=$fileId';
  }
  final query = Uri.tryParse(url)?.queryParameters ?? const {};
  final linkF = int.tryParse(query['f'] ?? '');
  final expiresAtMs = (int.tryParse(query['t'] ?? '') ?? 0) * 1000;
  final headers = <String, String>{'User-Agent': pan115TranscodeUserAgent};
  if ((linkF == null || linkF == 3) && downloadCookie != null) {
    headers['Cookie'] = downloadCookie;
  }
  return CloudDirectLink(
    url: url,
    headers: headers,
    isTranscoded: true,
    downloadCookie: downloadCookie,
    expiresAtMs: expiresAtMs,
    linkF: linkF,
    fetchUserAgent: pan115TranscodeUserAgent,
  );
}

/// 网盘客户端的统一接口。
abstract class CloudDriveProvider {
  /// 网盘 id：pan115 / quark / aliyun / baidu / yun139 / pikpak。
  String get id;

  /// 显示名：115网盘 / 夸克网盘 / 阿里云盘 / 百度网盘 / 移动云盘 / PikPak网盘。
  String get displayName;

  /// 扫码用的 App 名（提示文案用）。
  String get appName;

  /// 根文件夹 id（115/夸克=0，阿里=root，百度=/）。
  String get rootFolderId;

  /// 开始扫码登录：取二维码参数。
  Future<QrLoginSession> startQrLogin(http.Client client);

  /// 轮询一次扫码状态。
  Future<QrPollResult> pollQrLogin(http.Client client, QrLoginSession session);

  /// 列文件夹一页（page 从 1 起）。
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  );

  /// 在指定文件夹内搜索。没有站方搜索接口的网盘抛
  /// [UnsupportedError]，引擎改用“取列表后按名过滤”兜底。
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  );

  /// 取文件的直链（视频/音频/图片都走直链，不嵌网页播放器）。
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  );

  /// 在 [parentId] 文件夹下新建名为 [name] 的文件夹，返回新建
  /// 文件夹条目（2026-11-28 网盘刮削归档补移动批：五家逐家按
  /// 各自已在用的鉴权/域名体系补上，接口出处见各家实现注释）。
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  );

  /// 把 [file] 移进 [targetFolderId] 文件夹（只移动，不改名、
  /// 不删除）。[targetFolderPath] 仅百度用：它的文件管理按
  /// 完整路径寻址，目标文件夹的路径由调用方（引擎）从建夹/
  /// 列表返回的 extra['path'] 传入；其余四家忽略此参数。
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  });

  /// 是否支持删除文件夹（清理空文件夹用）。缺省不支持，
  /// 界面如实标注；支持的网盘覆写为 true 并实现
  /// [deleteFolder]。
  bool get supportsDeleteFolder => false;

  /// 删除一个文件夹（连同夹内内容，入回收站/垃圾箱口径，
  /// 不是永久粉碎）。[parentId] 是父文件夹 id（115 删除
  /// 接口要带）。缺省抛 [UnsupportedError]。
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    throw UnsupportedError('$displayName 不支持删除文件夹');
  }

  /// 凭证被刷新时的回调（阿里 access_token 续期用，引擎负责落盘）。
  void Function(String providerId, CloudCredentials credentials)?
  get onCredentialsRefreshed;
  set onCredentialsRefreshed(
    void Function(String providerId, CloudCredentials credentials)? value,
  );

  /// 凭证被判定过期失效时的回调（115 用，引擎负责清掉存下的凭证）。
  /// 带上失效时用的 cookie：引擎只在存着的 cookie 与它一致时才清，
  /// 防止在途旧请求的过期报错清掉刚重新登录的新凭证（世代保护在
  /// provider 内部另有一层，见 Pan115Provider._sessionGeneration）。
  void Function(String providerId, String expiredCookie)? get onSessionExpired;
  set onSessionExpired(
    void Function(String providerId, String expiredCookie)? value,
  );
}

// ---------------------------------------------------------------------------
// 通用小工具
// ---------------------------------------------------------------------------

const _requestTimeout = Duration(seconds: 20);

String _uuidV4() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0F) | 0x40;
  bytes[8] = (bytes[8] & 0x3F) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

Map<String, dynamic> _jsonObject(String body, String what) {
  final decoded = jsonDecode(body);
  if (decoded is Map<String, dynamic>) return decoded;
  throw CloudDriveException('$what：返回的不是 JSON 对象');
}

int _asInt(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is double) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

String _asString(Object? value, [String fallback = '']) {
  if (value == null) return fallback;
  return value.toString();
}

/// 从 set-cookie 头里抽 name=value（跳过 Expires 里的逗号干扰）。
Map<String, String> parseSetCookies(String? setCookieHeader) {
  final result = <String, String>{};
  if (setCookieHeader == null || setCookieHeader.isEmpty) return result;
  // 按“逗号 + 名字=”切分（Expires=Wed, 21 Oct ... 里的逗号后跟的不是 名字=）。
  final parts = setCookieHeader.split(
    RegExp(r",\s*(?=[A-Za-z0-9_!#\$%&'*+\-.^`|~]+=[^;,]*)"),
  );
  for (final part in parts) {
    final first = part.split(';').first.trim();
    final eq = first.indexOf('=');
    if (eq <= 0) continue;
    final name = first.substring(0, eq).trim();
    final value = first.substring(eq + 1).trim();
    if (name.isEmpty || name.toLowerCase() == 'expires') continue;
    result[name] = value;
  }
  return result;
}

/// 把 set-cookie 合并进已有的 Cookie 头（同名覆盖）。
String mergeCookieHeader(String existing, String? setCookieHeader) {
  final jar = <String, String>{};
  for (final part in existing.split(';')) {
    final trimmed = part.trim();
    final eq = trimmed.indexOf('=');
    if (eq > 0)
      jar[trimmed.substring(0, eq).trim()] = trimmed.substring(eq + 1).trim();
  }
  jar.addAll(parseSetCookies(setCookieHeader));
  return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
}

/// 手动跟随重定向（不下载正文），返回最终地址与沿途 set-cookie。
/// [maxHops] 跳后仍是重定向则返回最后一次的 Location（调用方决定）。
Future<({String url, String setCookie})> resolveRedirects(
  http.Client client,
  http.Request request, {
  int maxHops = 5,
}) async {
  var current = request;
  var cookies = '';
  for (var hop = 0; hop <= maxHops; hop++) {
    current.followRedirects = false;
    final response = await client.send(current).timeout(_requestTimeout);
    final location = response.headers['location'];
    final setCookie = response.headers['set-cookie'];
    if (setCookie != null && setCookie.isNotEmpty) {
      cookies = mergeCookieHeader(cookies, setCookie);
    }
    final status = response.statusCode;
    if (status >= 300 &&
        status < 400 &&
        location != null &&
        location.isNotEmpty) {
      // 302 正文极小，直接取消流，不下载。
      await response.stream.listen(null).cancel().catchError((_) {});
      final next = current.url.resolve(location);
      final follow = http.Request('GET', next);
      follow.headers.addAll(current.headers);
      current = follow;
      continue;
    }
    await response.stream.listen(null).cancel().catchError((_) {});
    return (url: current.url.toString(), setCookie: cookies);
  }
  return (url: current.url.toString(), setCookie: cookies);
}

Future<http.Response> _get(
  http.Client client,
  Uri uri, {
  Map<String, String> headers = const {},
}) async {
  final response = await client
      .get(uri, headers: headers)
      .timeout(_requestTimeout);
  return response;
}

Future<http.Response> _postJson(
  http.Client client,
  Uri uri,
  Map<String, dynamic> body, {
  Map<String, String> headers = const {},
}) async {
  return client
      .post(
        uri,
        headers: {'Content-Type': 'application/json', ...headers},
        body: jsonEncode(body),
      )
      .timeout(_requestTimeout);
}

Future<http.Response> _postForm(
  http.Client client,
  Uri uri,
  Map<String, String> fields, {
  Map<String, String> headers = const {},
}) async {
  return client
      .post(
        uri,
        headers: {
          'Content-Type': 'application/x-www-form-urlencoded',
          ...headers,
        },
        body: fields.entries
            .map(
              (e) =>
                  '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
            )
            .join('&'),
      )
      .timeout(_requestTimeout);
}

// ---------------------------------------------------------------------------
// 115 网盘
// ---------------------------------------------------------------------------

/// 115 Cookie 验活结论。
enum Pan115CookieVerdict {
  /// 凭证有效。
  valid,

  /// 凭证失效（过期三码或服务端明确拒绝）。
  expired,

  /// 网络/限频/服务端问题，Cookie 可能没事。
  networkError,
}

/// 开放接口 401/令牌过期信号（内部用，[_runOpen] 捕获后刷新重试）。
class _OpenUnauthorized implements Exception {
  const _OpenUnauthorized();
}

/// 解析 "a=1; b=2" 形式的 Cookie 文本（键名统一大写；浏览器复制时
/// 常带整行 "Cookie: " 前缀，先去掉）。
Map<String, String> parsePan115CookieString(String raw) {
  final result = <String, String>{};
  var text = raw.trim();
  if (text.toLowerCase().startsWith('cookie:')) {
    text = text.substring('cookie:'.length).trim();
  }
  for (final part in text.split(';')) {
    final trimmed = part.trim();
    final eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final key = trimmed.substring(0, eq).trim().toUpperCase();
    final value = trimmed.substring(eq + 1).trim();
    if (key.isNotEmpty && value.isNotEmpty) result[key] = value;
  }
  return result;
}

/// 115 登录三件套里缺的键（UID/CID/SEID）；齐全时为空列表。
List<String> missingPan115CookieKeys(String cookie) {
  final parsed = parsePan115CookieString(cookie);
  return [
    for (final key in ['UID', 'CID', 'SEID'])
      if ((parsed[key] ?? '').isEmpty) key,
  ];
}

/// 规范化 115 Cookie：UID/CID/SEID 缺一返回 null；齐全时只保留
/// UID/CID/SEID/KID 并按固定键序拼回。
String? normalizePan115Cookie(String cookie) {
  final parsed = parsePan115CookieString(cookie);
  if (missingPan115CookieKeys(cookie).isNotEmpty) return null;
  return [
    for (final key in ['UID', 'CID', 'SEID', 'KID'])
      if ((parsed[key] ?? '').isNotEmpty) '$key=${parsed[key]}',
  ].join('; ');
}

class Pan115Provider implements CloudDriveProvider {
  @override
  String get id => 'pan115';
  @override
  String get displayName => '115网盘';
  @override
  String get appName => '115 App';
  @override
  String get rootFolderId => '0';

  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;

  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/111.0.0.0 Safari/537.36 115Browser/26.0.7.2';
  static const _referer = 'https://cdnassets.115.com/';
  // 扫码绑 qandroid（安卓端）：115 的视频接口按会话绑定的设备认人，
  // 绑错设备会被接口拒绝（公开实现 p115client 的实测结论）；旧实现绑
  // alipaymini 不在公开实现支持的绑定集合里。取凭证走 passportapi 的
  // qandroid 路径（p115client、py115、115driver 三家一致：POST
  // https://passportapi.115.com/app/1.0/{app}/1.0/login/qrcode/，
  // 表单 account + app；旧实现错发到 qrcodeapi 且缺 app 字段，是
  // 2026-12-10 用户扫码确认后登不上的根因）、UA 固定 Mozilla/5.0、
  // 凭证在响应体 data.cookie。
  static const _qrTokenUrl = 'https://qrcodeapi.115.com/api/1.0/web/1.0/token/';
  static const _qrStatusUrl = 'https://qrcodeapi.115.com/get/status/';

  /// 按绑定设备拼换凭证地址（见 [_qrLoginUrl] 上方注释）。
  static String _qrLoginUrlFor(String app) =>
      'https://passportapi.115.com/app/1.0/$app/1.0/login/qrcode/';
  static const _qrBindUa = 'Mozilla/5.0';
  static const _filesUrl = 'https://webapi.115.com/files';
  static const _categoryUrl = 'https://webapi.115.com/category/get';
  static const _downloadUrl = 'https://webapi.115.com/files/download';
  static const _indexInfoUrl = 'https://webapi.115.com/files/index_info';
  static const _userInfoUrl = 'https://webapi.115.com/user/info';
  static const _navUrl = 'https://my.115.com/';
  static const _uploadInfoUrl = 'https://webapi.115.com/files/uploadinfo';
  static const _initUploadUrl = 'https://uplb.115.com/4.0/initupload.php';
  static const _ossTokenUrl = 'https://uplb.115.com/3.0/gettoken.php';
  // 转码安卓路：官方安卓 App 的视频接口，只认安卓绑定的会话——扫码
  // 已改绑 qandroid（一期），配套成立。web 路要 web 绑会话、我们没有，
  // 不做。取地址与播放必须用同一个 UA（Mozilla/5.0）。
  static const _videoPlayUrl = 'https://proapi.115.com/android/2.0/video/play';
  // 分页大小（2026-11-27 问题 6）：40 条/页时大文件夹要拉很多
  // 页才出齐，改 200 条/页（网页口实测可承受的量级，开源实现
  // 常用 200-1000）；hasMore/offset 都按本常量推导，自动跟随。
  static const _pageSize = 200;

  /// 登录过期三码：凭证无效 / 已退出 / 会话已退出。命中才算凭证失效；
  /// HTTP 405 是限频信号，不当凭证失效。
  static const _expiredErrnos = {40101032, 40101035, 40101037};

  /// 下载会话 Cookie 的形状：32 位 hex 名 = 32 位 hex 值。
  static final _downloadCookiePattern = RegExp(r'[0-9a-f]{32}=[0-9a-f]{32}');

  /// 登录世代：登录成功、判定过期各 +1。请求发出时记下世代，回来时
  /// 若世代已变，说明登录已经换过，旧请求的过期报错不许清掉新登录。
  int _sessionGeneration = 0;

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    final response = await _get(
      client,
      Uri.parse(_qrTokenUrl),
      headers: {'User-Agent': _ua, 'Referer': _referer},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('115 二维码参数获取失败（HTTP ${response.statusCode}）');
    }
    final data = _jsonObject(response.body, '115 二维码参数')['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('115 二维码参数获取失败：返回格式不对');
    }
    final uid = _asString(data['uid']);
    if (uid.isEmpty) {
      throw CloudDriveException('115 二维码参数获取失败：缺少 uid');
    }
    // 二维码由 115 直接出图（web 通道的 qrcode 字段就是图片地址）；
    // 字段是 /scan/ 内容时才当二维码内容本地绘制，没有字段时用
    // qrcodeapi 的出图地址兜底。
    final qrcode = _asString(data['qrcode']);
    var qrContent = '';
    var qrImageUrl = '';
    if (qrcode.contains('/scan/')) {
      qrContent = qrcode;
    } else if (qrcode.isNotEmpty) {
      qrImageUrl = qrcode;
    } else {
      qrImageUrl = 'https://qrcodeapi.115.com/api/1.0/web/1.0/qrcode?uid=$uid';
    }
    return QrLoginSession(
      qrContent: qrContent,
      qrImageUrl: qrImageUrl,
      message: '请用 115 App 扫码确认',
      state: {
        'uid': uid,
        'time': _asString(data['time']),
        'sign': _asString(data['sign']),
      },
      expiresAt: DateTime.now().add(const Duration(seconds: 120)),
    );
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    final read = await _readQrStatus(client, session);
    if (read.status != QrPollStatus.success) return read;
    return _finishLogin(client, session.state['uid'] ?? '');
  }

  /// 轮询一次扫码状态（只读状态，不换凭证）：扫码、电视端登录码、
  /// 开放平台设备码三路共用。status==2 时返回 success（不带凭证，
  /// 由各路自己换凭证）；非 200/格式不对时按等待处理，不判失败。
  Future<QrPollResult> _readQrStatus(
    http.Client client,
    QrLoginSession session,
  ) async {
    final uid = session.state['uid'] ?? '';
    final time = session.state['time'] ?? '';
    final sign = session.state['sign'] ?? '';
    final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final uri = Uri.parse(_qrStatusUrl).replace(
      queryParameters: {
        'uid': uid,
        'time': time,
        'sign': sign,
        '_': '$seconds.112',
      },
    );
    final response = await _get(
      client,
      uri,
      headers: {'User-Agent': _ua, 'Referer': _referer},
    );
    if (response.statusCode != 200) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待 115 App 扫码确认',
      );
    }
    final root = _jsonObject(response.body, '115 扫码状态');
    final data = root['data'];
    if (data is! Map<String, dynamic>) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待 115 App 扫码确认',
      );
    }
    // 按 data.status 数值判读：0 等待、1 已扫、2 已确认、-1 过期、
    // -2 取消。status 缺失时保留旧启发式（有 version 且没有 msg 视为
    // 已确认）兜底，避免个别返回形状没有 status 时卡死在等待态。
    final msg = _asString(data['msg']);
    final statusValue = data['status'];
    final status = statusValue == null ? null : _asInt(statusValue, 0);
    if (status == 2 ||
        (status == null && data['version'] != null && msg.isEmpty)) {
      return const QrPollResult(
        status: QrPollStatus.success,
        message: '已确认，正在换取凭证',
      );
    }
    if (status == -1) {
      return const QrPollResult(
        status: QrPollStatus.expired,
        message: '二维码已过期，请重新获取',
      );
    }
    if (status == -2) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '扫码已取消，请重新获取二维码',
      );
    }
    return QrPollResult(
      status: status == 1 ? QrPollStatus.scanned : QrPollStatus.waiting,
      message: msg.isEmpty ? '等待 115 App 扫码确认' : msg,
    );
  }

  Future<QrPollResult> _finishLogin(
    http.Client client,
    String uid, {
    String app = 'qandroid',
  }) async {
    final response = await _postForm(
      client,
      Uri.parse(_qrLoginUrlFor(app)),
      {'app': app, 'account': uid},
      headers: {'User-Agent': _qrBindUa},
    );
    // 服务端先判 state：state 为假直接按它的 error/message 报错，
    // 不再往下走 set-cookie 兜底——兜底会把网关的 acw_tc 之类
    // 非账号 Cookie 当成凭证，再报一句误导的“凭证不完整”。
    Map<String, dynamic>? root;
    try {
      root = _jsonObject(response.body, '115 扫码登录');
    } catch (_) {
      root = null;
    }
    if (root != null && !_stateOk(root)) {
      final message = _asString(root['error'] ?? root['message'], '登录失败，请重新扫码');
      return QrPollResult(
        status: QrPollStatus.failed,
        message: message.startsWith('115') ? message : '115 登录失败：$message',
      );
    }
    // 凭证在响应体 data.cookie（字符串或键值对象两种形状都认）；
    // 响应体没有时才退回 set-cookie 拼装兜底。
    var cookie = '';
    final data = root?['data'];
    if (data is Map<String, dynamic>) {
      final raw = data['cookie'];
      if (raw is String) {
        cookie = raw;
      } else if (raw is Map) {
        cookie = raw.entries.map((e) => '${e.key}=${e.value}').join('; ');
      }
    }
    if (cookie.isEmpty) {
      cookie = mergeCookieHeader('', response.headers['set-cookie']);
    }
    if (cookie.isEmpty) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '115 登录失败：服务器没有返回凭证',
      );
    }
    // 三件套校验：UID/CID/SEID 缺一不算登录成功（残缺 Cookie 存下来
    // 只会让后续接口全挂且报不出原因）。通过后规范化成固定键序。
    final normalized = normalizePan115Cookie(cookie);
    if (normalized == null) {
      final missing = missingPan115CookieKeys(cookie);
      return QrPollResult(
        status: QrPollStatus.failed,
        message: '115 登录失败：凭证不完整（缺少 ${missing.join('、')}），请重新扫码',
      );
    }
    // 落盘前验活：凭证被服务端判过期就不报成功；网络类失败（含限频
    // 405）不拦登录——Cookie 可能没事，后续请求会再判。
    final verdict = await _validateCookie(client, normalized);
    if (verdict == Pan115CookieVerdict.expired) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '115 登录失败：凭证已失效，请重新扫码',
      );
    }
    // 新登录成立：世代 +1，在途旧请求的过期报错从此清不掉这份登录。
    _sessionGeneration++;
    return QrPollResult(
      status: QrPollStatus.success,
      credentials: CloudCredentials(
        fields: {'cookie': normalized},
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
      message: '115网盘登录成功',
    );
  }

  // -- 账号密码登录 -------------------------------------------------------
  // 115 官网登录页 login-api.js（cdnassets.115.com，2026-12-10 实取）：
  // 先 GET getKey 取 RSA 公钥（10 分钟有效，errno 40101060 表示过期
  // 重取一次），密码按下式处理后 POST /login/login：
  //   passwd = RSAES-PKCS1-v1_5( sha1(密码) + "_" + 当前秒 )，公钥是
  //     getKey 回包 data.key（base64 后的 PEM 文本）；
  //   login[ssopw] = sha1( sha1( transform(密码) + sha1(账号) ) +
  //     ssoext大写 )，transform 见 [passwordTransform]；
  //   其余字段见 [_loginWithPasswordKey]。成功后会话 Cookie 在
  //   Set-Cookie 里（与扫码同一套 UID/CID/SEID），走同一校验落盘。
  //   errno 40101009 用户名或密码错误（已匿名实测回包口径）；
  //   errno 40101010/70128 表示账号开了二次验证，需走短信二步。
  static const _passwordGetKeyUrl =
      'https://passportapi.115.com/app/1.0/web/5.0.1/login/getKey';
  static const _passwordLoginUrl =
      'https://passportapi.115.com/app/1.0/web/1.0/login/login';
  static const _twoStepSmsSendUrl =
      'https://passportapi.115.com/app/1.0/web/1.0/code/sms/login';
  static const _twoStepSmsVerifyUrl =
      'https://passportapi.115.com/app/1.0/web/1.0/login/vip';

  /// 账号密码登录。返回 ok 时 credentials 已验活可直接落盘；
  /// needsTwoStep 时 message 说明原因，userId/codeId/ssoMode 供
  /// 短信二步继续用；其余失败 message 即服务端原话或中文兜底。
  Future<
    ({
      bool ok,
      CloudCredentials? credentials,
      bool needsTwoStep,
      String userId,
      String codeId,
      String ssoMode,
      String message,
    })
  >
  loginWithPassword(http.Client client, String account, String password) async {
    final key = await _fetchPasswordKey(client);
    return _loginWithPasswordKey(
      client,
      account,
      password,
      key,
      allowKeyRetry: true,
    );
  }

  Future<({String key, int keyTimeSeconds})> _fetchPasswordKey(
    http.Client client,
  ) async {
    final response = await _get(
      client,
      Uri.parse(_passwordGetKeyUrl),
      headers: {'User-Agent': _ua, 'Referer': _referer},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('获取登录密钥失败（HTTP ${response.statusCode}）');
    }
    final data = _jsonObject(response.body, '115 登录密钥')['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('获取登录密钥失败：返回格式不对');
    }
    final key = _asString(data['key']);
    if (key.isEmpty) {
      throw CloudDriveException('获取登录密钥失败：服务器没有返回密钥');
    }
    return (
      key: key,
      keyTimeSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
  }

  Future<
    ({
      bool ok,
      CloudCredentials? credentials,
      bool needsTwoStep,
      String userId,
      String codeId,
      String ssoMode,
      String message,
    })
  >
  _loginWithPasswordKey(
    http.Client client,
    String account,
    String password,
    ({String key, int keyTimeSeconds}) key, {
    required bool allowKeyRetry,
  }) async {
    final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final ssoext = _newSsoExt();
    final passwd = rsaEncryptPassword(
      key.key,
      '${_sha1Hex(password)}_$nowSeconds',
    );
    final response = await _postForm(
      client,
      Uri.parse(_passwordLoginUrl),
      {
        'account': account,
        'passwd': passwd,
        'country': 'CN',
        'time': '${key.keyTimeSeconds}',
        'from_browser': '1',
        'cipher_ver': '2',
        'goto': 'https://115.com/',
        'login[ssoln]': account,
        'login[ssovcode]': ssoext,
        'login[ssoext]': ssoext,
        'login[ssopw]': ssoPassword(password, account, ssoext),
        // 官网 JS：48 位 hex 口令不发 pwd_level。
        if (password.length != 48)
          'login[pwd_level]': '${passwordLevel(password)}',
        'login[ssoent]': 'A1',
        'login[safe]': '0',
        'login[time]': '0',
        'login[safe_login]': '0',
      },
      headers: {'User-Agent': _ua, 'Referer': 'https://115.com/'},
    );
    if (response.statusCode != 200) {
      return (
        ok: false,
        credentials: null,
        needsTwoStep: false,
        userId: '',
        codeId: '',
        ssoMode: '',
        message: '账号密码登录失败（HTTP ${response.statusCode}）',
      );
    }
    final root = _jsonObject(response.body, '115 账号密码登录');
    final errno = _errnoOf(root);
    // 二次验证优先于“成功”判读（官网 JS 同款顺序）。
    if (errno == 40101010 ||
        errno == 70128 ||
        (root['data'] is Map<String, dynamic> &&
            (root['data'] as Map<String, dynamic>)['is_two'] == true)) {
      final data = root['data'];
      final dataMap = data is Map<String, dynamic> ? data : const {};
      return (
        ok: false,
        credentials: null,
        needsTwoStep: true,
        userId: _asString(dataMap['user_id']).isNotEmpty
            ? _asString(dataMap['user_id'])
            : account,
        codeId: _asString(dataMap['code_id']),
        ssoMode: _asString(dataMap['sso_mode']),
        message: '该账号开启了二次验证，请用短信验证码继续，或改用扫码登录',
      );
    }
    if (errno == 40101060 && allowKeyRetry) {
      // 密钥过期：重取一次再登录（官网 JS 同款重试）。
      final freshKey = await _fetchPasswordKey(client);
      return _loginWithPasswordKey(
        client,
        account,
        password,
        freshKey,
        allowKeyRetry: false,
      );
    }
    if (!_stateOk(root)) {
      return (
        ok: false,
        credentials: null,
        needsTwoStep: false,
        userId: '',
        codeId: '',
        ssoMode: '',
        message:
            '账号密码登录失败：${_asString(root['error'] ?? root['message'], '用户名或密码错误')}',
      );
    }
    final data = root['data'];
    if (data is! Map<String, dynamic> || _asString(data['user_id']).isEmpty) {
      return (
        ok: false,
        credentials: null,
        needsTwoStep: false,
        userId: '',
        codeId: '',
        ssoMode: '',
        message: '账号密码登录失败：服务器没有返回账号信息',
      );
    }
    try {
      final credentials = await _credentialsFromSetCookie(
        client,
        response,
        '账号密码登录',
      );
      return (
        ok: true,
        credentials: credentials,
        needsTwoStep: false,
        userId: '',
        codeId: '',
        ssoMode: '',
        message: '115网盘登录成功',
      );
    } on CloudDriveException catch (e) {
      return (
        ok: false,
        credentials: null,
        needsTwoStep: false,
        userId: '',
        codeId: '',
        ssoMode: '',
        message: e.message,
      );
    }
  }

  /// 从登录响应的 Set-Cookie 里取 UID/CID/SEID 三件套：规范化 +
  /// 验活（index_info），缺件/验活不过都抛中文原因，不存残缺凭证。
  Future<CloudCredentials> _credentialsFromSetCookie(
    http.Client client,
    http.Response response,
    String what,
  ) async {
    final cookie = mergeCookieHeader('', response.headers['set-cookie']);
    if (cookie.isEmpty) {
      throw CloudDriveException('$what失败：服务器没有返回凭证');
    }
    final normalized = normalizePan115Cookie(cookie);
    if (normalized == null) {
      final missing = missingPan115CookieKeys(cookie);
      throw CloudDriveException('$what失败：凭证不完整（缺少 ${missing.join('、')}）');
    }
    final verdict = await _validateCookie(client, normalized);
    if (verdict == Pan115CookieVerdict.expired) {
      throw CloudDriveException('$what失败：凭证已失效，请重新登录');
    }
    _sessionGeneration++;
    return CloudCredentials(
      fields: {'cookie': normalized},
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 二次验证发短信：POST /code/sms/login（p115client
  /// login_two_step_sms）。userId 是密码登录二步回包里的 user_id。
  /// 成功回包的 data 可能带 code_id/sso_mode，供 [/login/vip] 用。
  Future<({bool ok, String codeId, String ssoMode, String message})>
  sendTwoStepSms(http.Client client, String userId) async {
    final response = await _postForm(
      client,
      Uri.parse(_twoStepSmsSendUrl),
      {'account': userId},
      headers: {'User-Agent': _ua, 'Referer': _referer},
    );
    if (response.statusCode != 200) {
      return (
        ok: false,
        codeId: '',
        ssoMode: '',
        message: '发送验证码失败（HTTP ${response.statusCode}）',
      );
    }
    final root = _jsonObject(response.body, '115 短信验证码');
    if (!_stateOk(root)) {
      return (
        ok: false,
        codeId: '',
        ssoMode: '',
        message:
            '发送验证码失败：${_asString(root['error'] ?? root['message'], '请稍后再试')}',
      );
    }
    final data = root['data'];
    final dataMap = data is Map<String, dynamic> ? data : const {};
    return (
      ok: true,
      codeId: _asString(dataMap['code_id']),
      ssoMode: _asString(dataMap['sso_mode']),
      message: '验证码已发送到绑定手机',
    );
  }

  /// 二次验证校验短信码：POST /login/vip（官网 login-api.js 的
  /// loginVerify 同款字段）。成功后会话 Cookie 在 Set-Cookie 里。
  Future<CloudCredentials> verifyTwoStepSms(
    http.Client client, {
    required String userId,
    required String code,
    String codeId = '',
    String ssoMode = '',
  }) async {
    final response = await _postForm(
      client,
      Uri.parse(_twoStepSmsVerifyUrl),
      {'account': userId, 'code': code, 'code_id': codeId, 'sso_mode': ssoMode},
      headers: {'User-Agent': _ua, 'Referer': _referer},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('短信验证失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 短信验证');
    if (!_stateOk(root)) {
      throw CloudDriveException(
        '短信验证失败：${_asString(root['error'] ?? root['message'], '验证码错误或已过期')}',
      );
    }
    return _credentialsFromSetCookie(client, response, '短信验证');
  }

  // -- 手机号验证码登录 -----------------------------------------------------
  // 115 网页/ App 的短信登录没有独立的公开接口文档；本实现走已验证
  // 存在的同一对接口：/code/sms/login 发码 + /login/vip 校验（与二
  // 次验证同一对，见上）。发码接口对未登录会话的回包是“本账号未绑
  // 定，请重新登录”（已匿名实测），即服务端要求账号已绑定该手机；
  // 独立手机号登录是否被服务端接受、/login/vip 的 account 是否认
  // 手机号，均未用真账号实测——失败时原样显示服务端文案，不静默。
  Future<({bool ok, String codeId, String ssoMode, String message})>
  sendSmsCode(http.Client client, String phone) =>
      sendTwoStepSms(client, phone);

  /// 手机号 + 短信验证码登录（见 [sendSmsCode] 的口径说明）。
  Future<CloudCredentials> loginWithSmsCode(
    http.Client client, {
    required String phone,
    required String code,
    String codeId = '',
    String ssoMode = '',
  }) => verifyTwoStepSms(
    client,
    userId: phone,
    code: code,
    codeId: codeId,
    ssoMode: ssoMode,
  );

  // -- 账号密码的密码学 -----------------------------------------------------
  static String _sha1Hex(String text) =>
      crypto.sha1.convert(utf8.encode(text)).toString();

  static String _newSsoExt() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 官网 login-api.js 的 e(t)：48 位 hex 口令按 g=[0,2,4,16] 做
  /// 换位变换，否则取 sha1。逐句对照原 JS：先按全部 48 位 hex 之
  /// 和的奇偶改首位（减 (sum%2)*2，负了加 16），再从 g 尾到头
  /// 循环——每次先整体反转，取 g[o] 位置的字符当步长 splice 出
  /// 一位，与队尾 pop 出的一位比对，相等才继续（不等即停；splice
  /// 越界时取出的 undefined 也判不等停）。每轮净减 2 位，全过
  /// 剩 40 位。只影响 ssopw 的计算（passwd 字段固定用
  /// sha1(密码)，见 [_loginWithPasswordKey]）。
  static String passwordTransform(String password) {
    if (password.length == 48 &&
        RegExp(r'^[0-9a-fA-F]{48}$').hasMatch(password)) {
      final chars = password.toLowerCase().split('');
      var sum = 0;
      for (final c in chars) {
        sum += int.parse(c, radix: 16);
      }
      var first = int.parse(chars[0], radix: 16) - (sum % 2) * 2;
      if (first < 0) first += 16;
      chars[0] = first.toRadixString(16);
      const g = [0, 2, 4, 16];
      for (var o = g.length - 1; o >= 0; o--) {
        for (var i = 0, j = chars.length - 1; i < j; i++, j--) {
          final tmp = chars[i];
          chars[i] = chars[j];
          chars[j] = tmp;
        }
        final a = g[o];
        final digit = int.parse(chars[a], radix: 16);
        final at = a + digit;
        final removed = at >= 0 && at < chars.length
            ? chars.removeAt(at)
            : null;
        final popped = chars.removeLast();
        if (removed != popped) break;
      }
      return chars.join();
    }
    return _sha1Hex(password);
  }

  /// 官网 login-api.js 的 n(t)：口令强度档（字符种类数 + 长度>8 加 1，
  /// 长度<=5 为 0）。
  static int passwordLevel(String password) {
    if (password.length <= 5) return 0;
    var bits = 0;
    for (var i = 0; i < password.length; i++) {
      final c = password.codeUnitAt(i);
      if (c >= 48 && c <= 57) {
        bits |= 1;
      } else if (c >= 65 && c <= 90) {
        bits |= 2;
      } else if (c >= 97 && c <= 122) {
        bits |= 4;
      } else {
        bits |= 8;
      }
    }
    var count = 0;
    var rest = bits;
    for (var k = 0; k < 4; k++) {
      if ((rest & 1) == 1) count++;
      rest >>= 1;
    }
    return count + (password.length > 8 ? 1 : 0);
  }

  /// 官网 login-api.js 的 sha1_pwd：sha1( sha1( transform(密码) +
  /// sha1(账号) ) + ssoext大写 )。
  static String ssoPassword(String password, String account, String ssoext) {
    final inner = _sha1Hex(
      '${passwordTransform(password)}${_sha1Hex(account)}',
    );
    return _sha1Hex('$inner${ssoext.toUpperCase()}');
  }

  /// JSEncrypt 同款：RSAES-PKCS1-v1_5 加密后 base64。公钥是 getKey
  /// 回包的 base64 后 PEM 文本（也接受原始 PEM）。
  static String rsaEncryptPassword(String base64Key, String plain) {
    final key = _parseRsaPublicKey(base64Key);
    final engine = pc.PKCS1Encoding(pc.RSAEngine());
    engine.init(true, pc.PublicKeyParameter<pc.RSAPublicKey>(key));
    final cipher = engine.process(Uint8List.fromList(utf8.encode(plain)));
    return base64Encode(cipher);
  }

  /// 解析 PEM 格式 RSA 公钥（SubjectPublicKeyInfo DER，手写步进，
  /// 不依赖 ASN.1 解析器的具体 API 形态）。
  static pc.RSAPublicKey _parseRsaPublicKey(String keyText) {
    var text = keyText.trim();
    if (!text.contains('-----BEGIN')) {
      text = utf8.decode(base64Decode(text));
    }
    final derB64 = text
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('-----'))
        .join();
    final der = base64Decode(derB64);
    final top = _readDerTlv(der, 0);
    if (top.tag != 0x30) {
      throw const FormatException('RSA 公钥格式不对');
    }
    final alg = _readDerTlv(top.value, 0);
    final bitString = _readDerTlv(top.value, alg.next);
    if (bitString.tag != 0x03 || bitString.value.isEmpty) {
      throw const FormatException('RSA 公钥格式不对');
    }
    // BIT STRING 首字节是未用比特数（0），其余是内层 SEQ 的 DER。
    final innerDer = bitString.value.sublist(1);
    final innerTop = _readDerTlv(innerDer, 0);
    final modulusTlv = _readDerTlv(innerTop.value, 0);
    final exponentTlv = _readDerTlv(innerTop.value, modulusTlv.next);
    return pc.RSAPublicKey(
      _derInt(modulusTlv.value),
      _derInt(exponentTlv.value),
    );
  }

  static ({int tag, Uint8List value, int next}) _readDerTlv(
    Uint8List bytes,
    int start,
  ) {
    var offset = start;
    final tag = bytes[offset++];
    var length = bytes[offset++];
    if (length & 0x80 != 0) {
      final count = length & 0x7f;
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | bytes[offset++];
      }
    }
    final value = Uint8List.fromList(bytes.sublist(offset, offset + length));
    return (tag: tag, value: value, next: offset + length);
  }

  static BigInt _derInt(Uint8List bytes) {
    final hex = StringBuffer();
    for (final b in bytes) {
      hex.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return BigInt.parse(hex.toString(), radix: 16);
  }

  // -- 官方开放平台 OAuth 令牌（PKCE 设备码流）---------------------------
  // 开放平台文档（p115client 常量 + 2026-12-10 实测）：
  //   POST https://passportapi.115.com/open/authDeviceCode
  //     {client_id, code_challenge, code_challenge_method=sha256}
  //     → data {uid, time, sign, qrcode}；AppID 100195125 实测
  //     state=1（旧默认 100195123 回 40140109 账号权益已暂停）；
  //     challenge_method 必须是 sha256/sha1/md5 之一，S256 被拒；
  //   扫码确认后 POST /open/deviceCodeToToken {uid, code_verifier}
  //     → data {access_token, refresh_token, expires_in}；
  //   刷新 POST /open/refreshToken {refresh_token}。
  // 开放凭证与 Cookie 凭证走两条引擎分支：开放凭证无 UID/CID/
  // SEID，不经 _validateCookie；listFolder/accountInfo/directLink
  // 在 open 分支走 proapi.115.com/open/*，401 时用 refresh_token
  // 刷新一次再重试，刷新失败报“开放令牌已失效，请重新登录”。
  static const openAppIdDefault = '100195125';

  static const _openAuthDeviceCodeUrl =
      'https://passportapi.115.com/open/authDeviceCode';
  static const _openDeviceCodeToTokenUrl =
      'https://passportapi.115.com/open/deviceCodeToToken';
  static const _openRefreshTokenUrl =
      'https://passportapi.115.com/open/refreshToken';
  static const _openFilesUrl = 'https://proapi.115.com/open/ufile/files';
  static const _openUserInfoUrl = 'https://proapi.115.com/open/user/info';
  static const _openDownloadUrl = 'https://proapi.115.com/open/files/download';
  static const _openVideoPlayUrl = 'https://proapi.115.com/open/video/play';
  static const _openFileInfoUrl = 'https://proapi.115.com/open/ufile/fileinfo';

  /// 开始开放平台设备码授权：取 uid/qrcode/verifier，调用方把 qrcode
  /// 画出来给用户用 115 App 扫码，再用 [pollOpenDeviceCode] 轮询。
  Future<
    ({
      String uid,
      String time,
      String sign,
      String qrcode,
      String verifier,
      DateTime expiresAt,
    })
  >
  startOpenDeviceCode(http.Client client, String clientId) async {
    final verifier = _newCodeVerifier();
    final challenge = base64Url
        .encode(crypto.sha256.convert(utf8.encode(verifier)).bytes)
        .replaceAll('=', '');
    final response = await _postForm(
      client,
      Uri.parse(_openAuthDeviceCodeUrl),
      {
        'client_id': clientId,
        'code_challenge': challenge,
        'code_challenge_method': 'sha256',
      },
      headers: {'User-Agent': _ua},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('开放平台授权失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 开放平台设备码');
    if (!_stateOk(root)) {
      throw CloudDriveException(
        '开放平台授权失败：${_asString(root['error'] ?? root['message'], '请检查 AppID 是否有效')}',
      );
    }
    final data = root['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('开放平台授权失败：返回格式不对');
    }
    final uid = _asString(data['uid']);
    final qrcode = _asString(data['qrcode']);
    if (uid.isEmpty || qrcode.isEmpty) {
      throw CloudDriveException('开放平台授权失败：服务器没有返回授权码');
    }
    return (
      uid: uid,
      time: _asString(data['time']),
      sign: _asString(data['sign']),
      qrcode: qrcode,
      verifier: verifier,
      expiresAt: DateTime.now().add(const Duration(minutes: 10)),
    );
  }

  static String _newCodeVerifier() {
    final random = Random.secure();
    final bytes = List<int>.generate(48, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// 轮询开放设备码确认状态（只读状态，success 时再换令牌）。
  Future<QrPollResult> pollOpenDeviceCode(
    http.Client client,
    QrLoginSession session,
  ) => _readQrStatus(client, session);

  /// 扫码确认后换取开放令牌（access_token + refresh_token）。
  Future<CloudCredentials> exchangeOpenDeviceCode(
    http.Client client,
    String uid,
    String verifier, {
    String clientId = '',
  }) async {
    final response = await _postForm(
      client,
      Uri.parse(_openDeviceCodeToTokenUrl),
      {'uid': uid, 'code_verifier': verifier},
      headers: {'User-Agent': _ua},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('换取开放令牌失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 开放令牌');
    if (!_stateOk(root)) {
      throw CloudDriveException(
        '换取开放令牌失败：${_asString(root['error'] ?? root['message'], '授权未确认或已过期')}',
      );
    }
    final data = root['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('换取开放令牌失败：返回格式不对');
    }
    final accessToken = _asString(data['access_token']);
    final refreshToken = _asString(data['refresh_token']);
    if (accessToken.isEmpty || refreshToken.isEmpty) {
      throw CloudDriveException('换取开放令牌失败：服务器没有返回令牌');
    }
    return CloudCredentials(
      fields: {
        'auth_type': 'open',
        'access_token': accessToken,
        'refresh_token': refreshToken,
        'expires_in': _asString(data['expires_in']),
        if (clientId.isNotEmpty) 'client_id': clientId,
      },
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 用 refresh_token 换新 access_token：失败返回 null（调用方报
  /// “令牌已失效，请重新登录”），不抛异常。
  Future<CloudCredentials?> refreshOpenToken(
    http.Client client,
    String refreshToken,
  ) async {
    try {
      final response = await _postForm(
        client,
        Uri.parse(_openRefreshTokenUrl),
        {'refresh_token': refreshToken},
        headers: {'User-Agent': _ua},
      );
      if (response.statusCode != 200) return null;
      final root = _jsonObject(response.body, '115 开放令牌刷新');
      if (!_stateOk(root)) return null;
      final data = root['data'];
      if (data is! Map<String, dynamic>) return null;
      final accessToken = _asString(data['access_token']);
      if (accessToken.isEmpty) return null;
      final nextRefresh = _asString(data['refresh_token']);
      return CloudCredentials(
        fields: {
          'auth_type': 'open',
          'access_token': accessToken,
          'refresh_token': nextRefresh.isEmpty ? refreshToken : nextRefresh,
          'expires_in': _asString(data['expires_in']),
        },
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {
      return null;
    }
  }

  /// 粘贴 refresh_token 路径：先刷新一次，再调开放账号信息验活，
  /// 两步都过才返回可用凭证。
  Future<CloudCredentials> credentialsFromOpenRefreshToken(
    http.Client client,
    String refreshToken,
  ) async {
    final creds = await refreshOpenToken(client, refreshToken);
    if (creds == null) {
      throw CloudDriveException('refresh_token 无效或已过期，换取令牌失败');
    }
    if (!await validateOpenToken(client, creds)) {
      throw CloudDriveException('开放令牌校验失败，请重新授权');
    }
    return creds;
  }

  /// 开放令牌验活：调开放账号信息接口。
  Future<bool> validateOpenToken(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    try {
      final response = await _get(
        client,
        Uri.parse(_openUserInfoUrl),
        headers: _openHeaders(credentials),
      );
      if (response.statusCode != 200) return false;
      final root = _jsonObject(response.body, '115 开放账号信息');
      return _stateOk(root);
    } catch (_) {
      return false;
    }
  }

  bool _isOpenCredentials(CloudCredentials credentials) =>
      credentials.fields['auth_type'] == 'open' &&
      (credentials.fields['access_token'] ?? '').isNotEmpty;

  Map<String, String> _openHeaders(CloudCredentials credentials) => {
    'User-Agent': _ua,
    'Authorization': 'Bearer ${credentials.fields['access_token']}',
  };

  /// 刷新开放令牌并经 [onCredentialsRefreshed] 回写新凭证；刷新
  /// 失败返回 null。
  Future<CloudCredentials?> _refreshOpenCredentials(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final refreshToken = credentials.fields['refresh_token'] ?? '';
    if (refreshToken.isEmpty) return null;
    final next = await refreshOpenToken(client, refreshToken);
    if (next == null) return null;
    final merged = CloudCredentials(
      fields: {
        ...next.fields,
        if ((credentials.fields['client_id'] ?? '').isNotEmpty)
          'client_id': credentials.fields['client_id']!,
      },
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    onCredentialsRefreshed?.call(id, merged);
    return merged;
  }

  /// 开放接口调用模板：401（或开放错误码段）时刷新令牌重试一次，
  /// 刷新失败抛“开放令牌已失效，请重新登录”。
  Future<T> _runOpen<T>(
    http.Client client,
    CloudCredentials credentials,
    Future<T> Function(CloudCredentials creds) action,
  ) async {
    try {
      return await action(credentials);
    } on _OpenUnauthorized {
      final refreshed = await _refreshOpenCredentials(client, credentials);
      if (refreshed == null) {
        throw CloudDriveException('115 开放令牌已失效，请重新登录');
      }
      return await action(refreshed);
    }
  }

  void _throwIfOpenUnauthorized(
    http.Response response,
    Map<String, dynamic> root,
  ) {
    if (response.statusCode == 401) throw const _OpenUnauthorized();
    final code = _asInt(root['code'], 0);
    if (code >= 40140000 && code < 40150000) {
      throw const _OpenUnauthorized();
    }
  }

  Future<CloudFolderPage> _listFolderOpen(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final offset = (page - 1) * _pageSize;
    final uri = Uri.parse(_openFilesUrl).replace(
      queryParameters: {
        'cid': folderId,
        'limit': '$_pageSize',
        'offset': '$offset',
      },
    );
    final response = await _get(
      client,
      uri,
      headers: _openHeaders(credentials),
    );
    if (response.statusCode != 200) {
      if (response.statusCode == 401) throw const _OpenUnauthorized();
      throw CloudDriveException('115 文件列表获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 文件列表');
    _throwIfOpenUnauthorized(response, root);
    if (!_stateOk(root)) {
      throw CloudDriveException(
        '115 文件列表获取失败：${_asString(root['error'] ?? root['message'], '接口报错')}',
      );
    }
    final data = root['data'];
    if (data is! List) {
      throw CloudDriveException('115 文件列表获取失败：返回格式不对');
    }
    final files = <CloudDriveFile>[];
    for (final item in data) {
      if (item is Map<String, dynamic>) {
        files.add(_parseOpenItem(item));
      }
    }
    final total = _asInt(root['count'], -1);
    final hasMore = total >= 0
        ? offset + files.length < total
        : files.length >= _pageSize;
    return CloudFolderPage(files: files, hasMore: hasMore, total: total);
  }

  CloudDriveFile _parseOpenItem(Map<String, dynamic> item) {
    final id = _asString(item['file_id']).isNotEmpty
        ? _asString(item['file_id'])
        : _asString(item['fid']);
    final name = _asString(item['file_name']).isNotEmpty
        ? _asString(item['file_name'])
        : _asString(item['n']);
    final type = _asInt(item['file_type'], -1);
    final pickcode = _asString(item['pick_code']).isNotEmpty
        ? _asString(item['pick_code'])
        : _asString(item['pc']);
    // 开放接口文件夹 file_type=1（另认 is_dir）；文件带 pick_code。
    final isDir = type == 1 || item['is_dir'] == true || item['is_dir'] == 1;
    final size = _asInt(item['file_size'] ?? item['s']);
    final kind = classifyCloudFile(name: name, isFolder: isDir);
    return CloudDriveFile(
      id: id,
      name: name.replaceAll('|', ' '),
      isFolder: isDir,
      kind: kind,
      sizeBytes: size,
      modifiedMs: _asInt(item['update_time'] ?? item['t']) * 1000,
      durationSeconds: null,
      thumbnailUrl: _asString(item['thumb']),
      extra: {if (pickcode.isNotEmpty) 'pickcode': pickcode},
    );
  }

  Future<Pan115AccountInfo> _accountInfoOpen(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final response = await _get(
      client,
      Uri.parse(_openUserInfoUrl),
      headers: _openHeaders(credentials),
    );
    if (response.statusCode != 200) {
      if (response.statusCode == 401) throw const _OpenUnauthorized();
      throw CloudDriveException('115 账号信息获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 账号信息');
    _throwIfOpenUnauthorized(response, root);
    if (!_stateOk(root)) {
      throw CloudDriveException(
        '115 账号信息获取失败：${_asString(root['error'] ?? root['message'], '接口报错')}',
      );
    }
    final info = _parseAccountInfo(root);
    if (info == null) {
      throw CloudDriveException('115 账号信息获取失败：未获取到用户信息');
    }
    return info;
  }

  Future<CloudDirectLink> _directLinkOpen(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    var pickcode = file.extra['pickcode'] ?? '';
    if (pickcode.isEmpty) {
      pickcode = await _fetchOpenPickcode(client, credentials, file.id);
    }
    if (pickcode.isEmpty) {
      throw CloudDriveException('115 取直链失败：没有拿到文件提取码');
    }
    // 先试开放下载接口（POST /open/files/download），再试开放视频
    // 播放接口（GET /open/video/play）。
    final downloadResponse = await _postForm(
      client,
      Uri.parse(_openDownloadUrl),
      {'pick_code': pickcode},
      headers: _openHeaders(credentials),
    );
    if (downloadResponse.statusCode == 401) {
      throw const _OpenUnauthorized();
    }
    if (downloadResponse.statusCode == 200) {
      final root = _jsonObject(downloadResponse.body, '115 开放下载');
      _throwIfOpenUnauthorized(downloadResponse, root);
      final url = _pickOpenUrl(root);
      if (url.isNotEmpty) {
        return CloudDirectLink(
          url: url,
          headers: const {},
          expiresAtMs: DateTime.now()
              .add(const Duration(minutes: 30))
              .millisecondsSinceEpoch,
        );
      }
    }
    final playUri = Uri.parse(
      _openVideoPlayUrl,
    ).replace(queryParameters: {'pick_code': pickcode});
    final playResponse = await _get(
      client,
      playUri,
      headers: _openHeaders(credentials),
    );
    if (playResponse.statusCode == 401) {
      throw const _OpenUnauthorized();
    }
    if (playResponse.statusCode != 200) {
      throw CloudDriveException('115 取直链失败（HTTP ${playResponse.statusCode}）');
    }
    final playRoot = _jsonObject(playResponse.body, '115 开放视频播放');
    _throwIfOpenUnauthorized(playResponse, playRoot);
    final playUrl = _pickOpenUrl(playRoot);
    if (playUrl.isEmpty) {
      throw CloudDriveException('115 取直链失败：服务器没有返回播放地址');
    }
    return CloudDirectLink(
      url: playUrl,
      headers: const {},
      expiresAtMs: DateTime.now()
          .add(const Duration(minutes: 30))
          .millisecondsSinceEpoch,
    );
  }

  String _pickOpenUrl(Map<String, dynamic> root) {
    final data = root['data'];
    if (data is! Map<String, dynamic>) return '';
    for (final key in const ['url', 'file_url', 'video_url', 'play_url']) {
      final value = _asString(data[key]);
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  Future<String> _fetchOpenPickcode(
    http.Client client,
    CloudCredentials credentials,
    String fileId,
  ) async {
    if (fileId.isEmpty) return '';
    final uri = Uri.parse(
      _openFileInfoUrl,
    ).replace(queryParameters: {'file_id': fileId});
    final response = await _get(
      client,
      uri,
      headers: _openHeaders(credentials),
    );
    if (response.statusCode != 200) {
      if (response.statusCode == 401) throw const _OpenUnauthorized();
      return '';
    }
    final root = _jsonObject(response.body, '115 开放文件信息');
    _throwIfOpenUnauthorized(response, root);
    final data = root['data'];
    if (data is! Map<String, dynamic>) return '';
    return _asString(data['pick_code']).isNotEmpty
        ? _asString(data['pick_code'])
        : _asString(data['pc']);
  }

  // -- 电视端登录码 ---------------------------------------------------------
  // 115 客服帮助（115.com/115115/T404988.html）：电视端登录支持扫码
  // 与登录码两种方式，流程是手机 App“生活→设备管理→登录码→输入
  // 大屏版显示的登录码”。
  // 取码接口实测：GET https://qrcodeapi.115.com/api/1.0/tv/1.0/token/
  // 回包只有 uid/time/sign，**没有 code 字段**（又试了 POST、
  // 115Browser UA、client_version 参数、hnqrcodeapi host，均无
  // code）；TV 二维码图端点 /api/1.0/tv/1.0/qrcode?uid=... 实测返
  // 回 PNG；猜测的 /app/1.0/tv/1.0/login/code 404；公开实现里也
  // 没找到取码接口。**取码端点是本批最大未决点**：code 为空时弹窗
  // 改显示 TV 二维码图（同一会话，扫码一样能确认），绝不编造号码。
  static const _tvTokenUrl = 'https://qrcodeapi.115.com/api/1.0/tv/1.0/token/';

  /// 开始电视端登录码会话。code 为空表示服务端本次未下发登录码，
  /// 调用方用 qrImageUrl 画二维码兜底。
  Future<
    ({
      String code,
      String uid,
      String time,
      String sign,
      String qrImageUrl,
      DateTime expiresAt,
    })
  >
  startTvCodeLogin(http.Client client) async {
    final response = await _get(
      client,
      Uri.parse(_tvTokenUrl),
      headers: {'User-Agent': _ua, 'Referer': _referer},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('获取电视端登录码失败（HTTP ${response.statusCode}）');
    }
    final data = _jsonObject(response.body, '115 电视端登录码')['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('获取电视端登录码失败：返回格式不对');
    }
    final uid = _asString(data['uid']);
    if (uid.isEmpty) {
      throw CloudDriveException('获取电视端登录码失败：缺少 uid');
    }
    return (
      code: _asString(data['code']),
      uid: uid,
      time: _asString(data['time']),
      sign: _asString(data['sign']),
      qrImageUrl: 'https://qrcodeapi.115.com/api/1.0/tv/1.0/qrcode?uid=$uid',
      expiresAt: DateTime.now().add(const Duration(seconds: 120)),
    );
  }

  /// 轮询电视端登录码确认状态：已确认后用 app=tv 换凭证。
  Future<QrPollResult> pollTvCodeLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    final read = await _readQrStatus(client, session);
    if (read.status != QrPollStatus.success) return read;
    return _finishLogin(client, session.state['uid'] ?? '', app: 'tv');
  }

  /// Cookie 验活（调 files/index_info）：结构化分类，不靠文案匹配。
  /// 传输层失败 / HTTP 405（限频）/ 408 / 429 / 5xx 归网络问题，
  /// Cookie 可能没事；过期三码与服务端明确拒绝才归凭证失效。
  /// 本方法只判读不清登录态（清不清由统一响应处理按世代决定）。
  Future<Pan115CookieVerdict> validateCookies(
    http.Client client,
    CloudCredentials credentials,
  ) => _validateCookie(client, credentials.fields['cookie'] ?? '');

  Future<Pan115CookieVerdict> _validateCookie(
    http.Client client,
    String cookie,
  ) async {
    if (cookie.isEmpty) return Pan115CookieVerdict.expired;
    http.Response response;
    try {
      response = await _get(
        client,
        Uri.parse(_indexInfoUrl),
        headers: {'User-Agent': _ua, 'Referer': _referer, 'Cookie': cookie},
      );
    } catch (_) {
      return Pan115CookieVerdict.networkError;
    }
    final code = response.statusCode;
    if (code == 405 || code == 408 || code == 429 || code >= 500) {
      return Pan115CookieVerdict.networkError;
    }
    if (code != 200) return Pan115CookieVerdict.expired;
    try {
      final root = _jsonObject(response.body, '115 凭证校验');
      if (_stateOk(root)) return Pan115CookieVerdict.valid;
      return Pan115CookieVerdict.expired;
    } catch (_) {
      return Pan115CookieVerdict.networkError;
    }
  }

  bool _stateOk(Map<String, dynamic> root) {
    final state = root['state'];
    return state == true || state == 1 || state == '1' || state == 'true';
  }

  int? _errnoOf(Map<String, dynamic> root) {
    for (final key in ['errno', 'errNo', 'errcode']) {
      final value = root[key];
      if (value != null) return _asInt(value, -1);
    }
    return null;
  }

  /// 统一响应判读：state 为假时先分过期 / 限频 / 一般错误，再让调用方
  /// 解析 data。命中过期三码时按世代清登录态（世代已变则不清）。
  void _checkState(
    Map<String, dynamic> root, {
    required String cookieUsed,
    required int generation,
    required String what,
  }) {
    if (!root.containsKey('state') || _stateOk(root)) return;
    final errno = _errnoOf(root);
    if (errno != null && _expiredErrnos.contains(errno)) {
      _expireSession(cookieUsed, generation);
      throw CloudDriveException('115 登录已过期，请重新登录');
    }
    final message = _asString(
      root['error_msg'] ?? root['error'] ?? root['message'],
      errno == null ? '接口报错' : '接口报错（错误码 $errno）',
    );
    throw CloudDriveException('$what：$message');
  }

  void _expireSession(String cookieUsed, int generation) {
    // 世代对不上：登录已经换过，旧请求的过期报错不许清新登录。
    if (generation != _sessionGeneration) return;
    _sessionGeneration++;
    onSessionExpired?.call(id, cookieUsed);
  }

  void _throwIfRateLimited(http.Response response, String what) {
    if (response.statusCode == 405) {
      throw CloudDriveException('$what：请求太频繁，请稍后再试');
    }
  }

  Map<String, String> _authHeaders(CloudCredentials credentials) => {
    'User-Agent': _ua,
    'Referer': _referer,
    'Cookie': credentials.fields['cookie'] ?? '',
  };

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    if (_isOpenCredentials(credentials)) {
      return _runOpen(
        client,
        credentials,
        (creds) => _listFolderOpen(client, creds, folderId, page),
      );
    }
    final offset = (page - 1) * _pageSize;
    final uri = Uri.parse(_filesUrl).replace(
      queryParameters: {
        'aid': '1',
        'cid': folderId,
        'o': 'file_name',
        'asc': '1',
        'offset': '$offset',
        'show_dir': '1',
        'limit': '$_pageSize',
        'format': 'json',
        'natsort': '1',
      },
    );
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _get(
      client,
      uri,
      headers: _authHeaders(credentials),
    );
    _throwIfRateLimited(response, '115 文件列表获取失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 文件列表获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 文件列表');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 文件列表获取失败',
    );
    final data = root['data'];
    if (data is! List) {
      throw CloudDriveException('115 文件列表获取失败：返回格式不对');
    }
    final files = <CloudDriveFile>[];
    for (final item in data) {
      if (item is! Map<String, dynamic>) continue;
      files.add(_parseItem(item));
    }
    final total = _asInt(root['count'], -1);
    final hasMore = total >= 0
        ? offset + files.length < total
        : files.length >= _pageSize;
    return CloudFolderPage(files: files, hasMore: hasMore, total: total);
  }

  CloudDriveFile _parseItem(Map<String, dynamic> item) {
    final fid = _asString(item['fid']);
    final cid = _asString(item['cid']);
    final isFolder = fid.isEmpty;
    final name = _asString(item['n']).replaceAll('|', ' ');
    final size = _asInt(item['s']);
    final pickcode = _asString(item['pc']);
    final duration = item['play_long'] is num
        ? (item['play_long'] as num).toInt()
        : (item['duration'] is num ? (item['duration'] as num).toInt() : null);
    final thumb = _asString(item['thumb']);
    final kind = classifyCloudFile(name: name, isFolder: isFolder);
    return CloudDriveFile(
      id: isFolder ? cid : fid,
      name: name,
      isFolder: isFolder,
      kind: kind,
      sizeBytes: size,
      modifiedMs: _asInt(item['t']) * 1000,
      durationSeconds: duration,
      thumbnailUrl: thumb,
      extra: {if (pickcode.isNotEmpty) 'pickcode': pickcode},
    );
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    if (_isOpenCredentials(credentials)) {
      // 开放平台无站内搜索接口；引擎收到 UnsupportedError 会回落
      // 到只按列表浏览，不报错打断页面。
      throw UnsupportedError('115 开放令牌登录暂不支持站内搜索，可进文件夹浏览');
    }
    final uri = Uri.parse('https://webapi.115.com/files/search').replace(
      queryParameters: {
        'search_value': keyword,
        'aid': '1',
        'cid': folderId,
        'o': 'file_name',
        'asc': '1',
        'offset': '0',
        'limit': '$_pageSize',
        'format': 'json',
      },
    );
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _get(
      client,
      uri,
      headers: _authHeaders(credentials),
    );
    _throwIfRateLimited(response, '115 搜索失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 搜索失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 搜索');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 搜索失败',
    );
    final data = root['data'];
    if (data is! List) return const [];
    return [
      for (final item in data)
        if (item is Map<String, dynamic>) _parseItem(item),
    ];
  }

  static const _addFolderUrl = 'https://webapi.115.com/files/add';
  static const _moveFileUrl = 'https://webapi.115.com/files/move';

  /// 建夹：POST webapi.115.com/files/add，表单 pid（父目录
  /// cid）+ cname（文件夹名），回包顶层带新文件夹的 cid
  /// （115 网页端与公开实现 p115client 的同一接口）。
  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _postForm(client, Uri.parse(_addFolderUrl), {
      'pid': parentId,
      'cname': name,
    }, headers: _authHeaders(credentials));
    _throwIfRateLimited(response, '115 创建文件夹失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 创建文件夹失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 创建文件夹');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 创建文件夹失败',
    );
    var cid = _asString(root['cid']);
    if (cid.isEmpty && root['data'] is Map<String, dynamic>) {
      cid = _asString((root['data'] as Map<String, dynamic>)['cid']);
    }
    if (cid.isEmpty) {
      throw CloudDriveException('115 创建文件夹失败：没有返回新文件夹 id');
    }
    return CloudDriveFile(
      id: cid,
      name: name,
      isFolder: true,
      kind: CloudFileKind.folder,
    );
  }

  /// 移动：POST webapi.115.com/files/move，表单 pid（目标
  /// 文件夹 cid）+ fid（文件 id）+ move_proid（空串，网页端
  /// 同口径）。只移动本文件一个，不批量、不改名。
  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _postForm(client, Uri.parse(_moveFileUrl), {
      'pid': targetFolderId,
      'fid': file.id,
      'move_proid': '',
    }, headers: _authHeaders(credentials));
    _throwIfRateLimited(response, '115 移动文件失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 移动文件失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 移动文件');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 移动文件失败',
    );
  }

  @override
  bool get supportsDeleteFolder => true;

  /// 删除文件夹：POST webapi.115.com/rb/delete，表单
  /// fid[0]（文件夹 cid）+ pid（父文件夹 cid），入 115
  /// 回收站（可恢复），不是永久删除。
  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _postForm(
      client,
      Uri.parse('https://webapi.115.com/rb/delete'),
      {'fid[0]': folder.id, 'pid': parentId},
      headers: _authHeaders(credentials),
    );
    _throwIfRateLimited(response, '115 删除文件夹失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 删除文件夹失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 删除文件夹');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 删除文件夹失败',
    );
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    if (_isOpenCredentials(credentials)) {
      return _runOpen(
        client,
        credentials,
        (creds) => _directLinkOpen(client, creds, file),
      );
    }
    var pickcode = file.extra['pickcode'] ?? '';
    if (pickcode.isEmpty) {
      pickcode = await _fetchPickcode(client, credentials, file.id);
    }
    if (pickcode.isEmpty) {
      throw CloudDriveException('115 取直链失败：没有拿到文件提取码');
    }
    // 现行取链路（p115client 的 download_url_web）：POST files/download，
    // 请求体 {"pickcode": ...} 经 m115 加密作 data 字段（不传 dl——
    // dl≠0 返回的是一次性 302 地址），取链 UA 置空。响应三层剥壳：
    // 外层 AES-128-CBC + LZ4、data 字段 RSA 解密、取扁平结构 file_url
    // （{fid:{url:{url}}} 嵌套结构是 App 接口的形状，只作兜底）。
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final encrypted = m115RsaEncrypt(
      utf8.encode(jsonEncode({'pickcode': pickcode})),
    );
    final response = await _postForm(
      client,
      Uri.parse(_downloadUrl),
      {'data': encrypted},
      headers: {'User-Agent': '', 'Cookie': cookieUsed},
    );
    _throwIfRateLimited(response, '115 取直链失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 取直链失败（HTTP ${response.statusCode}）');
    }
    // 下载会话 Cookie：Set-Cookie 里 32 位 hex=32 位 hex 的那一对，
    // 有多个取最后一个；只取这一对，不带账号 Cookie。
    String? downloadCookie;
    final setCookie = response.headers['set-cookie'];
    if (setCookie != null) {
      for (final match in _downloadCookiePattern.allMatches(setCookie)) {
        downloadCookie = match.group(0);
      }
    }
    final Uint8List plainBytes;
    try {
      plainBytes = m115ContentMaybeDecrypt(response.bodyBytes);
    } catch (_) {
      throw CloudDriveException('115 取直链失败：响应解密失败');
    }
    final root = _jsonObject(utf8.decode(plainBytes), '115 取直链');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 取直链失败',
    );
    final rawData = root['data'];
    Map<String, dynamic> dataObj;
    if (rawData is String) {
      try {
        final decoded = jsonDecode(utf8.decode(m115RsaDecrypt(rawData)));
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('data 不是对象');
        }
        dataObj = decoded;
      } catch (_) {
        throw CloudDriveException('115 取直链失败：下载链接解析失败');
      }
    } else if (rawData is Map<String, dynamic>) {
      dataObj = rawData;
    } else {
      throw CloudDriveException('115 取直链失败：返回格式不对');
    }
    // 扁平结构优先，嵌套结构（App 接口形状）兜底。
    Map<String, dynamic>? entry;
    for (final value in dataObj.values) {
      if (value is Map<String, dynamic>) {
        entry = value;
        break;
      }
    }
    var url = _asString(dataObj['file_url']);
    if (url.isEmpty) {
      final nested = entry?['url'];
      if (nested is Map<String, dynamic>) url = _asString(nested['url']);
    }
    if (url.isEmpty) {
      throw CloudDriveException('115 取直链失败：服务器没有返回下载链接');
    }
    // 直链请求头契约（按 URL 的 f 参数）：取链 UA 是空，播放器必须
    // 同样发空 UA；f=3（或没给 f 时保守起见）才带下载会话 Cookie，
    // 且只带那一对——账号 Cookie 绝不发给 CDN。
    final query = Uri.tryParse(url)?.queryParameters ?? const {};
    final linkF = int.tryParse(query['f'] ?? '');
    final expiresAtMs = (int.tryParse(query['t'] ?? '') ?? 0) * 1000;
    final headers = <String, String>{'User-Agent': ''};
    if ((linkF == null || linkF == 3) && downloadCookie != null) {
      headers['Cookie'] = downloadCookie;
    }
    return CloudDirectLink(
      url: url,
      headers: headers,
      downloadCookie: downloadCookie,
      expiresAtMs: expiresAtMs,
      linkF: linkF,
      fetchUserAgent: '',
    );
  }

  Future<String> _fetchPickcode(
    http.Client client,
    CloudCredentials credentials,
    String fid,
  ) async {
    final uri = Uri.parse(_categoryUrl).replace(queryParameters: {'cid': fid});
    final response = await _get(
      client,
      uri,
      headers: _authHeaders(credentials),
    );
    if (response.statusCode != 200) return '';
    final root = _jsonObject(response.body, '115 文件信息');
    final pickcode = _asString(root['pick_code']);
    if (pickcode.isNotEmpty) return pickcode;
    // 文件夹 id 误传时返回的是夹内列表，取第一条的文件 id 再取一次。
    final data = root['data'];
    if (data is List && data.isNotEmpty) {
      final first = data.first;
      if (first is Map<String, dynamic>) {
        final innerFid = _asString(first['fid']);
        if (innerFid.isNotEmpty && innerFid != fid) {
          return _fetchPickcode(client, credentials, innerFid);
        }
      }
    }
    return '';
  }

  /// 账号信息：先走 my.115.com 的 nav 接口（115 网页版自己用的，
  /// user_id/昵称/头像/VIP 到期都在 data 里），解析不出再走
  /// webapi 的 user/info 备路。两路都拿不到才报错。
  Future<Pan115AccountInfo> accountInfo(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    if (_isOpenCredentials(credentials)) {
      return _runOpen(
        client,
        credentials,
        (creds) => _accountInfoOpen(client, creds),
      );
    }
    try {
      final response = await _get(
        client,
        Uri.parse(
          _navUrl,
        ).replace(queryParameters: {'ct': 'ajax', 'ac': 'nav'}),
        headers: _authHeaders(credentials),
      );
      if (response.statusCode == 200) {
        final info = _parseAccountInfo(_jsonObject(response.body, '115 账号信息'));
        if (info != null) return info;
      }
    } catch (_) {
      // 主路任何失败（网络/限频/返回不是 JSON/字段缺失）都往下试备路；
      // 凭证真过期的话备路的统一判读会给出过期报错并清登录态。
    }
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _get(
      client,
      Uri.parse(_userInfoUrl),
      headers: _authHeaders(credentials),
    );
    _throwIfRateLimited(response, '115 账号信息获取失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 账号信息获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 账号信息');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 账号信息获取失败',
    );
    final info = _parseAccountInfo(root);
    if (info == null) {
      throw CloudDriveException('115 账号信息获取失败：未获取到用户信息');
    }
    return info;
  }

  /// 从用户信息返回里宽容解析：data 下和顶层都找，字段名多候选。
  /// 昵称/头像/user_id 三者全空才算没拿到（转码只需要 user_id，
  /// 只有 user_id 也认）。
  Pan115AccountInfo? _parseAccountInfo(Map<String, dynamic> root) {
    final data = root['data'];
    final map = data is Map<String, dynamic> ? data : root;
    String pick(List<String> keys) {
      for (final key in keys) {
        final value = _asString(map[key]);
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    final nickname = pick([
      'user_name',
      'nick_name',
      'username',
      'user_nick_name',
    ]);
    var avatar = pick(['face', 'avatar', 'userface']);
    if (avatar.startsWith('//')) avatar = 'https:$avatar';
    final userId = pick(['user_id', 'uid']);
    if (nickname.isEmpty && avatar.isEmpty && userId.isEmpty) return null;
    final forever = map['forever'];
    return Pan115AccountInfo(
      userId: userId,
      nickname: nickname,
      avatarUrl: avatar,
      vipExpireSeconds: _asInt(map['expire']),
      vipForever: forever == true || forever == 1 || forever == '1',
    );
  }

  /// 容量信息（files/index_info 的 space_info）。
  Future<Pan115SpaceInfo> spaceInfo(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    if (_isOpenCredentials(credentials)) {
      // 开放平台无容量接口：容量条在网盘页只作展示，抛错由调用方
      // 折叠处理，不影响登录与浏览。
      throw CloudDriveException('115 开放令牌登录暂不支持查看容量');
    }
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _get(
      client,
      Uri.parse(_indexInfoUrl),
      headers: _authHeaders(credentials),
    );
    _throwIfRateLimited(response, '115 容量信息获取失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 容量信息获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 容量信息');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 容量信息获取失败',
    );
    final data = root['data'];
    final space = data is Map<String, dynamic> ? data['space_info'] : null;
    int sizeOf(Object? node) =>
        node is Map<String, dynamic> ? _asInt(node['size']) : 0;
    final spaceMap = space is Map<String, dynamic> ? space : null;
    final total = sizeOf(spaceMap?['all_total']);
    if (total <= 0) {
      throw CloudDriveException('115 容量信息获取失败：服务器没有返回容量');
    }
    return Pan115SpaceInfo(
      totalBytes: total,
      usedBytes: sizeOf(spaceMap?['all_use']),
      remainBytes: sizeOf(spaceMap?['all_remain']),
    );
  }

  /// 转码播放地址（安卓路，兜底用）：POST proapi 的
  /// android/2.0/video/play，请求体 {pickcode, user_id} 经 m115 加密
  /// 作 data 字段（与取直链同套加密）；响应同套剥壳，data 是 RSA
  /// 密文字符串，解开后 video_url 按 height 取最高档，再拼 &id={fid}。
  /// state 为假时只有 errno 409 也要解 data（服务端在 409 时仍给
  /// 地址）；video_url 为空时：有 queue_url 是正在转码、没有就是
  /// 没有转码版本，两种都如实报错，不假装能播。
  /// 播放契约与直链同规矩：播放 UA 必须与取地址 UA 一致
  /// （Mozilla/5.0）；f=3 时带响应 Set-Cookie 里那对下载会话 Cookie。
  Future<CloudDirectLink> transcodeLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    var pickcode = file.extra['pickcode'] ?? '';
    if (pickcode.isEmpty) {
      pickcode = await _fetchPickcode(client, credentials, file.id);
    }
    if (pickcode.isEmpty) {
      throw CloudDriveException('115 取转码地址失败：没有拿到文件提取码');
    }
    final info = await accountInfo(client, credentials);
    if (info.userId.isEmpty) {
      throw CloudDriveException('115 取转码地址失败：没能拿到账号信息，请重试');
    }
    final userIdNumber = int.tryParse(info.userId);
    final encrypted = m115RsaEncrypt(
      utf8.encode(
        jsonEncode({
          'pickcode': pickcode,
          'user_id': userIdNumber ?? info.userId,
        }),
      ),
    );
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _postForm(
      client,
      Uri.parse(_videoPlayUrl),
      {'data': encrypted},
      headers: {'User-Agent': pan115TranscodeUserAgent, 'Cookie': cookieUsed},
    );
    _throwIfRateLimited(response, '115 取转码地址失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 取转码地址失败（HTTP ${response.statusCode}）');
    }
    String? downloadCookie;
    final setCookie = response.headers['set-cookie'];
    if (setCookie != null) {
      for (final match in _downloadCookiePattern.allMatches(setCookie)) {
        downloadCookie = match.group(0);
      }
    }
    final Uint8List plainBytes;
    try {
      plainBytes = m115ContentMaybeDecrypt(response.bodyBytes);
    } catch (_) {
      throw CloudDriveException('115 取转码地址失败：响应解密失败');
    }
    final root = _jsonObject(utf8.decode(plainBytes), '115 取转码地址');
    if (!_stateOk(root) && _errnoOf(root) != 409) {
      // 过期三码在这里面会被判成过期并清登录态，其余按接口报错抛。
      _checkState(
        root,
        cookieUsed: cookieUsed,
        generation: generation,
        what: '115 取转码地址失败',
      );
      throw CloudDriveException('115 取转码地址失败：接口报错');
    }
    final rawData = root['data'];
    if (rawData is! String) {
      throw CloudDriveException('115 取转码地址失败：服务器没有返回转码地址');
    }
    Map<String, dynamic> dataObj;
    try {
      final decoded = jsonDecode(utf8.decode(m115RsaDecrypt(rawData)));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('data 不是对象');
      }
      dataObj = decoded;
    } catch (_) {
      throw CloudDriveException('115 取转码地址失败：转码地址解析失败');
    }
    return buildPan115TranscodeLink(
      dataObj,
      fileId: file.id,
      downloadCookie: downloadCookie,
    );
  }

  /// 上传信息：user_id/userkey 是 initupload 签名的必需品。
  /// 返回可能是 data 包裹也可能是扁平的，两种都认；
  /// upload_allowed 字段缺失时当允许（服务端真不让传时 init 会报错）。
  Future<Pan115UploadInfo> uploadInfo(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final generation = _sessionGeneration;
    final cookieUsed = credentials.fields['cookie'] ?? '';
    final response = await _get(
      client,
      Uri.parse(_uploadInfoUrl),
      headers: _authHeaders(credentials),
    );
    _throwIfRateLimited(response, '115 上传信息获取失败');
    if (response.statusCode != 200) {
      throw CloudDriveException('115 上传信息获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 上传信息');
    _checkState(
      root,
      cookieUsed: cookieUsed,
      generation: generation,
      what: '115 上传信息获取失败',
    );
    final data = root['data'];
    final map = data is Map<String, dynamic> ? data : root;
    final userId = _asString(map['user_id']);
    final userKey = _asString(map['userkey']);
    if (userId.isEmpty || userKey.isEmpty) {
      throw CloudDriveException('115 上传信息获取失败：服务器返回异常');
    }
    var allowed = true;
    if (map.containsKey('upload_allowed')) {
      final raw = map['upload_allowed'];
      allowed = raw == true || raw == 1 || raw == '1' || raw == 'true';
    }
    return Pan115UploadInfo(
      userId: userId,
      userKey: userKey,
      sizeLimit: _asInt(map['size_limit']),
      uploadAllowed: allowed,
      uploadAllowedMsg: _asString(map['upload_allowed_msg']),
    );
  }

  /// 秒传初始化：POST uplb 的 initupload，body 是 AES 加密后的表单
  /// （cloud_115_upload 的 buildPan115UploadPayload），k_ec 必须 URL
  /// 编码后拼进查询串（Base64 里的 + 裸拼会被当空格）。偶尔回
  /// HTTP 401，重试一次。statuscode 0 或 701 都算成功。
  Future<Pan115UploadInit> uploadInit(
    http.Client client,
    CloudCredentials credentials, {
    required Pan115UploadInfo info,
    required String fileId,
    required String fileName,
    required int fileSize,
    required String target,
    String signKey = '',
    String signVal = '',
    int? timestampSeconds,
  }) async {
    final payload = buildPan115UploadPayload(
      userId: info.userId,
      userKey: info.userKey,
      fileId: fileId,
      fileName: fileName,
      fileSize: fileSize,
      target: target,
      signKey: signKey,
      signVal: signVal,
      appVersion: pan115UploadAppVersion,
      timestampSeconds:
          timestampSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final uri = Uri.parse(
      '$_initUploadUrl?k_ec=${Uri.encodeQueryComponent(payload.kEc)}',
    );
    final headers = {
      'User-Agent': pan115UploadUserAgent,
      'Content-Type': 'application/x-www-form-urlencoded',
      'Cookie': credentials.fields['cookie'] ?? '',
    };
    var response = await client
        .post(uri, headers: headers, body: payload.body)
        .timeout(_requestTimeout);
    if (response.statusCode == 401) {
      response = await client
          .post(uri, headers: headers, body: payload.body)
          .timeout(_requestTimeout);
    }
    if (response.statusCode != 200) {
      throw CloudDriveException('115 上传初始化失败（HTTP ${response.statusCode}）');
    }
    final Uint8List plainBytes;
    try {
      plainBytes = m115ContentMaybeDecrypt(response.bodyBytes);
    } catch (_) {
      throw CloudDriveException('115 上传初始化失败：响应解密失败');
    }
    final root = _jsonObject(utf8.decode(plainBytes), '115 上传初始化');
    final statusCode = _asInt(root['statuscode']);
    if (statusCode != 0 && statusCode != 701) {
      final msg = _asString(root['statusmsg']);
      throw CloudDriveException(
        msg.isNotEmpty ? '115 上传初始化失败：$msg' : '115 上传初始化失败（错误码 $statusCode）',
      );
    }
    final callback = root['callback'];
    final callbackMap = callback is Map<String, dynamic> ? callback : null;
    return Pan115UploadInit(
      status: _asInt(root['status']),
      signKey: _asString(root['sign_key']),
      signCheck: _asString(root['sign_check']),
      bucket: _asString(root['bucket']),
      objectKey: _asString(root['object']),
      callback: _asString(callbackMap?['callback']),
      callbackVar: _asString(callbackMap?['callback_var']),
    );
  }

  /// OSS 临时凭证：不带任何鉴权头取（带了反而可能被拒），
  /// 有效期约 1 小时，上传会话里现取现用、403 时刷新。
  Future<Pan115OssToken> fetchOssToken(http.Client client) async {
    final response = await client
        .get(Uri.parse(_ossTokenUrl))
        .timeout(_requestTimeout);
    if (response.statusCode != 200) {
      throw CloudDriveException('115 上传凭证获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '115 上传凭证');
    if (_asString(root['StatusCode']) != '200') {
      throw CloudDriveException('115 上传凭证获取失败');
    }
    final token = Pan115OssToken(
      accessKeyId: _asString(root['AccessKeyId']),
      accessKeySecret: _asString(root['AccessKeySecret']),
      securityToken: _asString(root['SecurityToken']),
    );
    if (token.accessKeyId.isEmpty ||
        token.accessKeySecret.isEmpty ||
        token.securityToken.isEmpty) {
      throw CloudDriveException('115 上传凭证获取失败：服务器返回异常');
    }
    return token;
  }

  /// 上传一份内存字节到指定文件夹（小内容与单测用；界面层走
  /// [uploadLocalFile] 流式读本地文件）。编排与流式版共用
  /// [_uploadFromSource]。
  Future<void> uploadFile(
    http.Client client,
    CloudCredentials credentials, {
    required String fileName,
    required List<int> bytes,
    required String targetFolderId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) {
    return _uploadFromSource(
      client,
      credentials,
      fileName: fileName,
      source: MemoryPan115UploadSource(bytes),
      targetFolderId: targetFolderId,
      onProgress: onProgress,
    );
  }

  /// 上传本地文件到指定文件夹（界面层入口）：全程流式读——全文件
  /// SHA1 边读边算、二次校验只读校验区间、OSS 分片按片读，整文件
  /// 不进内存，几个 GB 的文件也能传。[fileName] 不给时用文件
  /// 本身的名字。文件读不到时抛干净的中文错，不带文件路径原文。
  Future<void> uploadLocalFile(
    http.Client client,
    CloudCredentials credentials, {
    required File file,
    String? fileName,
    required String targetFolderId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final int length;
    try {
      length = await file.length();
    } on FileSystemException {
      throw CloudDriveException('读取所选文件失败，请重新选择文件');
    }
    try {
      await _uploadFromSource(
        client,
        credentials,
        fileName: fileName ?? file.uri.pathSegments.last,
        source: FilePan115UploadSource(file, length),
        targetFolderId: targetFolderId,
        onProgress: onProgress,
      );
    } on FileSystemException {
      throw CloudDriveException('读取所选文件失败，请重新选择文件');
    }
  }

  /// 上传编排（内存/流式共用）：全文件 SHA1 → uploadinfo（不允许/
  /// 超限先拦）→ initupload（status 7 带 sign_check 区间 SHA1 再
  /// init 一次；status 2 秒传完成）→ OSS 分片（10MB 串行、单片
  /// 重试 3 次、403 刷新凭证）→ complete 带回调登记。任何一步
  /// 失败都如实抛错，不假成功；OSS 阶段失败会尽力 abort 已开的
  /// 分片会话。
  Future<void> _uploadFromSource(
    http.Client client,
    CloudCredentials credentials, {
    required String fileName,
    required Pan115UploadSource source,
    required String targetFolderId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    if (source.length == 0) {
      throw CloudDriveException('文件为空，无法上传');
    }
    final fileId = await source.sha1All();
    final info = await uploadInfo(client, credentials);
    if (!info.uploadAllowed) {
      throw CloudDriveException(
        info.uploadAllowedMsg.isNotEmpty ? info.uploadAllowedMsg : '当前账号不允许上传',
      );
    }
    if (info.sizeLimit > 0 && source.length > info.sizeLimit) {
      throw CloudDriveException('文件超过大小限制（上限 ${info.sizeLimit} 字节）');
    }
    final target = 'U_1_$targetFolderId';
    var init = await uploadInit(
      client,
      credentials,
      info: info,
      fileId: fileId,
      fileName: fileName,
      fileSize: source.length,
      target: target,
    );
    if (init.status == 7) {
      final range = _parseSignCheck(init.signCheck);
      if (range == null || range.$1 >= source.length) {
        throw CloudDriveException('115 上传初始化失败：服务器返回的校验区间无法解析');
      }
      final end = range.$2 >= source.length ? source.length - 1 : range.$2;
      final signVal = await source.sha1Range(range.$1, end);
      init = await uploadInit(
        client,
        credentials,
        info: info,
        fileId: fileId,
        fileName: fileName,
        fileSize: source.length,
        target: target,
        signKey: init.signKey,
        signVal: signVal,
      );
    }
    if (init.status == 2) return; // 秒传成功，文件已经在网盘里了。
    if (init.status != 1) {
      throw CloudDriveException('115 上传初始化失败：服务器返回了未知状态（${init.status}）');
    }
    if (init.bucket.isEmpty || init.objectKey.isEmpty) {
      throw CloudDriveException('115 上传初始化失败：服务器没有返回存储位置');
    }
    // 回调为空就算分片传完文件也不会登记进网盘，那种「成功」是假的。
    if (init.callback.isEmpty || init.callbackVar.isEmpty) {
      throw CloudDriveException('115 上传初始化失败：服务器没有返回上传回调');
    }
    final totalParts =
        (source.length + pan115OssPartSize - 1) ~/ pan115OssPartSize;
    if (totalParts > 10000) {
      throw CloudDriveException('文件太大，单次上传最多 10000 个分片');
    }
    final oss = Pan115OssClient(client);
    var token = await fetchOssToken(client);
    String? uploadId;
    try {
      uploadId = await oss.initMultipart(token, init.bucket, init.objectKey);
      final parts = <Pan115OssPart>[];
      for (var i = 0; i < totalParts; i++) {
        final start = i * pan115OssPartSize;
        final end = start + pan115OssPartSize > source.length
            ? source.length
            : start + pan115OssPartSize;
        final partBytes = await source.readRange(start, end);
        String? etag;
        Pan115OssException? lastError;
        var refreshed = false;
        for (var attempt = 0; attempt < 3 && etag == null; attempt++) {
          try {
            etag = await oss.uploadPart(
              token,
              init.bucket,
              init.objectKey,
              uploadId,
              i + 1,
              partBytes,
            );
          } on Pan115OssException catch (e) {
            lastError = e;
            if (e.httpCode == 403 && !refreshed) {
              refreshed = true;
              token = await fetchOssToken(client);
            }
          }
        }
        if (etag == null) {
          throw CloudDriveException(
            '115 上传分片 ${i + 1} 失败：${lastError?.message ?? '未知错误'}',
          );
        }
        parts.add(Pan115OssPart(partNumber: i + 1, etag: etag));
        onProgress?.call(end, source.length);
      }
      try {
        await oss.completeMultipart(
          token,
          init.bucket,
          init.objectKey,
          uploadId,
          parts,
          init.callback,
          init.callbackVar,
        );
      } on Pan115OssException catch (e) {
        if (e.httpCode != 403) rethrow;
        // 凭证可能刚好在 complete 前过期：刷新一次再试。
        token = await fetchOssToken(client);
        await oss.completeMultipart(
          token,
          init.bucket,
          init.objectKey,
          uploadId,
          parts,
          init.callback,
          init.callbackVar,
        );
      }
    } on Pan115OssException catch (e) {
      if (uploadId != null) {
        await oss.abortMultipart(token, init.bucket, init.objectKey, uploadId);
      }
      throw CloudDriveException(e.message);
    } catch (_) {
      if (uploadId != null) {
        await oss.abortMultipart(token, init.bucket, init.objectKey, uploadId);
      }
      rethrow;
    }
  }

  /// sign_check 的 "start-end"（闭区间）解析；解析不了返回 null。
  (int, int)? _parseSignCheck(String text) {
    final parts = text.split('-');
    if (parts.length != 2) return null;
    final start = int.tryParse(parts[0].trim());
    final end = int.tryParse(parts[1].trim());
    if (start == null || end == null || start < 0 || end < start) return null;
    return (start, end);
  }
}

// ---------------------------------------------------------------------------
// 夸克网盘
// ---------------------------------------------------------------------------

class QuarkProvider implements CloudDriveProvider {
  @override
  String get id => 'quark';
  @override
  String get displayName => '夸克网盘';
  @override
  String get appName => '夸克 App';
  @override
  String get rootFolderId => '0';

  @override
  bool get supportsDeleteFolder => false;

  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    throw UnsupportedError('$displayName 不支持删除文件夹');
  }

  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;

  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/111.0.0.0 Safari/537.36';
  static const _tokenUrl =
      'https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin';
  static const _ticketUrl =
      'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken';
  static const _loginUrl = 'https://pan.quark.cn/desktop/account/login';
  static const _fileListUrl =
      'https://drive-pc.quark.cn/1/clouddrive/file/sort';
  static const _downloadUrl =
      'https://drive-pc.quark.cn/1/clouddrive/file/download';
  static const _playUrl = 'https://drive-pc.quark.cn/1/clouddrive/file/v2/play';
  static const _pageSize = 50;

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    final requestId = _uuidV4();
    final uri = Uri.parse(_tokenUrl).replace(
      queryParameters: {
        'pr': 'ucpro',
        'fr': 'pc',
        'sys': 'win32',
        'client_id': '386',
        'v': '1.2',
        'request_id': requestId,
      },
    );
    final response = await _get(client, uri, headers: {'User-Agent': _ua});
    if (response.statusCode != 200) {
      throw CloudDriveException('夸克二维码参数获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '夸克二维码参数');
    final token = _asString(
      ((root['data'] as Map?)?['members'] as Map?)?['token'],
    );
    if (token.isEmpty) {
      throw CloudDriveException('夸克二维码参数获取失败：缺少 token');
    }
    final qrUrl =
        'https://su.quark.cn/4_eMHBJ?token=$token&client_id=386'
        '&sch=pckk@other_ch&sve=3.1.8&ssb=weblogin&uc_param_str='
        '&uc_biz_str=S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0';
    return QrLoginSession(
      qrContent: qrUrl,
      qrImageUrl: '',
      message: '请用夸克 App 扫码确认',
      state: {'requestId': requestId, 'token': token},
      expiresAt: DateTime.now().add(const Duration(seconds: 120)),
    );
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    final uri = Uri.parse(_ticketUrl).replace(
      queryParameters: {
        'pr': 'ucpro',
        'fr': 'pc',
        'sys': 'win32',
        'client_id': '386',
        'v': '1.2',
        'request_id': session.state['requestId'] ?? '',
        'token': session.state['token'] ?? '',
      },
    );
    final response = await _get(client, uri, headers: {'User-Agent': _ua});
    if (response.statusCode != 200) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待夸克 App 扫码确认',
      );
    }
    final root = _jsonObject(response.body, '夸克扫码状态');
    final message = _asString(root['message']);
    final ticket = _asString(
      ((root['data'] as Map?)?['members'] as Map?)?['service_ticket'],
    );
    if (!message.contains('ok') || ticket.isEmpty) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待夸克 App 扫码确认',
      );
    }
    final loginUri = Uri.parse(_loginUrl).replace(
      queryParameters: {
        'pr': 'ucpro',
        'fr': 'pc',
        'sys': 'win32',
        'st': ticket,
      },
    );
    final loginResponse = await _get(
      client,
      loginUri,
      headers: {'User-Agent': _ua},
    );
    final cookie = mergeCookieHeader('', loginResponse.headers['set-cookie']);
    if (cookie.isEmpty) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '夸克登录失败：没有拿到登录凭证',
      );
    }
    return QrPollResult(
      status: QrPollStatus.success,
      credentials: CloudCredentials(
        fields: {'cookie': cookie},
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
      message: '夸克网盘登录成功',
    );
  }

  Map<String, String> _authHeaders(CloudCredentials credentials) => {
    'User-Agent': _ua,
    'Cookie': credentials.fields['cookie'] ?? '',
  };

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final uri = Uri.parse(_fileListUrl).replace(
      queryParameters: {
        'pr': 'ucpro',
        'fr': 'pc',
        'uc_param_str': '',
        'pdir_fid': folderId,
        '_page': '$page',
        '_size': '$_pageSize',
        '_fetch_total': '1',
        '_fetch_sub_dirs': '0',
        '_sort': 'file_type:asc,updated_at:desc',
      },
    );
    final response = await _get(
      client,
      uri,
      headers: _authHeaders(credentials),
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('夸克文件列表获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '夸克文件列表');
    final data = root['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('夸克文件列表获取失败：返回格式不对');
    }
    final list = data['list'];
    final files = <CloudDriveFile>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map<String, dynamic>) files.add(_parseItem(item));
      }
    }
    final total = _asInt(data['total'], -1);
    final hasMore = total >= 0
        ? (page - 1) * _pageSize + files.length < total
        : files.length >= _pageSize;
    return CloudFolderPage(files: files, hasMore: hasMore, total: total);
  }

  CloudDriveFile _parseItem(Map<String, dynamic> item) {
    final isFolder = item['file'] == false;
    final name = _asString(item['file_name']);
    final duration = item['duration'] is num
        ? (item['duration'] as num).toInt()
        : null;
    final kind = classifyCloudFile(name: name, isFolder: isFolder);
    return CloudDriveFile(
      id: _asString(item['fid']),
      name: name,
      isFolder: isFolder,
      kind: kind,
      sizeBytes: _asInt(item['size']),
      modifiedMs: _asInt(item['updated_at']) * 1000,
      durationSeconds: duration,
      thumbnailUrl: _asString(item['thumbnail']),
    );
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    // 夸克没有公开的站内搜索接口，走引擎的“取列表后按名过滤”兜底。
    throw UnsupportedError('夸克网盘没有站方搜索接口');
  }

  static const _createFolderUrl = 'https://drive-pc.quark.cn/1/clouddrive/file';
  static const _moveFileUrl =
      'https://drive-pc.quark.cn/1/clouddrive/file/move';

  /// 夸克回包统一信封：status=200 且 code=0 才算成功，失败
  /// 把 message 如实带出。
  void _checkOk(Map<String, dynamic> root, String what) {
    final status = _asInt(root['status'], -1);
    final code = _asInt(root['code'], -1);
    if (status == 200 && code == 0) return;
    final message = _asString(root['message'], '接口报错');
    throw CloudDriveException('$what：$message');
  }

  /// 建夹：POST drive-pc.quark.cn/1/clouddrive/file，JSON
  /// {pdir_fid, file_name, dir_path:'', dir_init_lock:false}，
  /// 同步回包 data.fid 即新文件夹 id（夸克 PC 端同一接口）。
  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    final uri = Uri.parse(
      _createFolderUrl,
    ).replace(queryParameters: {'pr': 'ucpro', 'fr': 'pc'});
    final response = await _postJson(client, uri, {
      'pdir_fid': parentId,
      'file_name': name,
      'dir_path': '',
      'dir_init_lock': false,
    }, headers: _authHeaders(credentials));
    if (response.statusCode != 200) {
      throw CloudDriveException('夸克创建文件夹失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '夸克创建文件夹');
    _checkOk(root, '夸克创建文件夹失败');
    final data = root['data'];
    final fid = data is Map<String, dynamic> ? _asString(data['fid']) : '';
    if (fid.isEmpty) {
      throw CloudDriveException('夸克创建文件夹失败：没有返回新文件夹 id');
    }
    return CloudDriveFile(
      id: fid,
      name: name,
      isFolder: true,
      kind: CloudFileKind.folder,
    );
  }

  /// 移动：POST /1/clouddrive/file/move，JSON {action_type:1,
  /// filelist:[fid], to_pdir_fid, exclude_fids:[]}。回包带
  /// task_id 时是异步任务（服务端已受理），本层按已受理算
  /// 成功、如实记在报告里（真机终态待验）。
  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    final uri = Uri.parse(
      _moveFileUrl,
    ).replace(queryParameters: {'pr': 'ucpro', 'fr': 'pc'});
    final response = await _postJson(client, uri, {
      'action_type': 1,
      'filelist': [file.id],
      'to_pdir_fid': targetFolderId,
      'exclude_fids': <String>[],
    }, headers: _authHeaders(credentials));
    if (response.statusCode != 200) {
      throw CloudDriveException('夸克移动文件失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '夸克移动文件');
    _checkOk(root, '夸克移动文件失败');
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final headers = _authHeaders(credentials);
    // 先取原文件直链。
    final downloadUri = Uri.parse(
      _downloadUrl,
    ).replace(queryParameters: {'pr': 'ucpro', 'fr': 'pc'});
    try {
      final response = await _postJson(client, downloadUri, {
        'fids': [file.id],
      }, headers: headers);
      if (response.statusCode == 200) {
        final root = _jsonObject(response.body, '夸克直链');
        final data = root['data'];
        if (data is List && data.isNotEmpty) {
          final first = data.first;
          if (first is Map<String, dynamic>) {
            final url = _asString(first['download_url']);
            if (url.isNotEmpty) {
              return CloudDirectLink(url: url, headers: headers);
            }
          }
        }
      }
    } catch (_) {
      // 直链接口失败时落到转码流兜底。
    }
    // 兜底：转码播放接口（仍是直链数据，不嵌网页播放器）。
    final playUri = Uri.parse(
      _playUrl,
    ).replace(queryParameters: {'pr': 'ucpro', 'fr': 'pc'});
    final playResponse = await _postJson(client, playUri, {
      'fid': file.id,
    }, headers: headers);
    if (playResponse.statusCode != 200) {
      throw CloudDriveException('夸克取直链失败（HTTP ${playResponse.statusCode}）');
    }
    final root = _jsonObject(playResponse.body, '夸克转码播放');
    final videoList = (root['data'] as Map?)?['video_list'];
    if (videoList is List) {
      for (final entry in videoList) {
        if (entry is Map<String, dynamic>) {
          final info = entry['video_info'];
          if (info is Map<String, dynamic>) {
            final url = _asString(info['url']);
            if (url.isNotEmpty) {
              return CloudDirectLink(
                url: url,
                headers: headers,
                isTranscoded: true,
              );
            }
          }
        }
      }
    }
    throw CloudDriveException('夸克取直链失败：没有返回可播地址');
  }
}

// ---------------------------------------------------------------------------
// 百度网盘
// ---------------------------------------------------------------------------

class BaiduProvider implements CloudDriveProvider {
  @override
  String get id => 'baidu';
  @override
  String get displayName => '百度网盘';
  @override
  String get appName => '百度网盘 App';
  @override
  String get rootFolderId => '/';

  @override
  bool get supportsDeleteFolder => false;

  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    throw UnsupportedError('$displayName 不支持删除文件夹');
  }

  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;

  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/111.0.0.0 Safari/537.36';
  static const _qrCodeUrl = 'https://passport.baidu.com/v2/api/getqrcode';
  static const _channelUrl = 'https://passport.baidu.com/channel/unicast';
  static const _qrLoginUrl =
      'https://passport.baidu.com/v3/login/main/qrbdusslogin';
  static const _xpanUrl = 'https://pan.baidu.com/rest/2.0/xpan/file';
  static const _multimediaUrl =
      'https://pan.baidu.com/rest/2.0/xpan/multimedia';
  static const _pcsUrl = 'https://pcs.baidu.com/rest/2.0/pcs/file';
  static const _pageSize = 100;

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    final gid = _uuidV4().toUpperCase();
    final tangramGuid = DateTime.now().millisecondsSinceEpoch.toString();
    final tt = DateTime.now().millisecondsSinceEpoch.toString();
    final uri = Uri.parse(_qrCodeUrl).replace(
      queryParameters: {
        'lp': 'pc',
        'qrloginfrom': 'pc',
        'gid': gid,
        'callback': 'tangram_guid_$tangramGuid',
        'apiver': 'v3',
        'tt': tt,
        'tpl': 'netdisk',
        'logPage': '',
      },
    );
    final response = await _get(client, uri, headers: {'User-Agent': _ua});
    if (response.statusCode != 200) {
      throw CloudDriveException('百度二维码参数获取失败（HTTP ${response.statusCode}）');
    }
    // 返回是 JSONP：tangram_guid_xxx({...})，取括号里的 JSON。
    final body = response.body;
    final start = body.indexOf('{');
    final end = body.lastIndexOf('}');
    if (start < 0 || end <= start) {
      throw CloudDriveException('百度二维码参数获取失败：返回格式不对');
    }
    final root = _jsonObject(body.substring(start, end + 1), '百度二维码参数');
    final sign = _asString(root['sign']);
    final imgurl = _asString(root['imgurl']);
    if (sign.isEmpty || imgurl.isEmpty) {
      throw CloudDriveException('百度二维码参数获取失败：缺少 sign 或二维码图');
    }
    final cookie = mergeCookieHeader('', response.headers['set-cookie']);
    return QrLoginSession(
      qrContent: '',
      qrImageUrl: imgurl.startsWith('http') ? imgurl : 'https://$imgurl',
      message: '请用百度网盘 App 扫码确认',
      state: {
        'gid': gid,
        'sign': sign,
        'tangramGuid': tangramGuid,
        'cookie': cookie,
      },
      expiresAt: DateTime.now().add(const Duration(seconds: 120)),
    );
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    final nonce = (DateTime.now().millisecondsSinceEpoch * 1000 + 3000)
        .toString();
    final uri = Uri.parse(_channelUrl).replace(
      queryParameters: {
        'channel_id': session.state['sign'] ?? '',
        'gid': session.state['gid'] ?? '',
        'tpl': 'netdisk',
        '_sdkFrom': '1',
        'callback': 'tangram_guid_${session.state['tangramGuid'] ?? ''}',
        'apiver': 'v3',
        'tt': nonce,
        '_': nonce,
      },
    );
    final cookie = session.state['cookie'] ?? '';
    final response = await _get(
      client,
      uri,
      headers: {'User-Agent': _ua, if (cookie.isNotEmpty) 'Cookie': cookie},
    );
    if (response.statusCode != 200) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待百度网盘 App 扫码确认',
      );
    }
    final match = RegExp(
      r'\\"v\\":\\"([a-f0-9]{32})\\"',
    ).firstMatch(response.body);
    final bdussValue = match?.group(1) ?? '';
    if (bdussValue.isEmpty) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待百度网盘 App 扫码确认',
      );
    }
    return _finishLogin(client, session, bdussValue, nonce);
  }

  Future<QrPollResult> _finishLogin(
    http.Client client,
    QrLoginSession session,
    String bdussValue,
    String nonce,
  ) async {
    final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final uri = Uri.parse(_qrLoginUrl).replace(
      queryParameters: {
        'v': nonce,
        'bduss': bdussValue,
        'u':
            'https%3A%2F%2Fpan.baidu.com%2Fdisk%2Fmain%23%2Findex%3Fcategory%3Dall',
        'loginVersion': 'v5',
        'qrcode': '1',
        'tpl': 'netdisk',
        'maskId': '',
        'fileId': '',
        'apiver': 'v3',
        'tt': nonce,
        'traceid': '',
        'time': '$seconds',
        'alg': 'v3',
        'elapsed': '1',
        'callback': 'bd__cbs__tro4ll',
      },
    );
    final cookie = session.state['cookie'] ?? '';
    final request = http.Request('GET', uri)
      ..headers.addAll({
        'User-Agent': _ua,
        if (cookie.isNotEmpty) 'Cookie': cookie,
      })
      ..followRedirects = false;
    final streamed = await client.send(request).timeout(_requestTimeout);
    var body = '';
    if (streamed.statusCode == 302) {
      final location = streamed.headers['location'];
      await streamed.stream.listen(null).cancel().catchError((_) {});
      if (location != null && location.isNotEmpty) {
        final follow = await _get(
          client,
          uri.resolve(location),
          headers: {'User-Agent': _ua, if (cookie.isNotEmpty) 'Cookie': cookie},
        );
        body = follow.body;
      }
    } else {
      body = await streamed.stream.bytesToString().timeout(_requestTimeout);
    }
    final match = RegExp(r'bd__cbs__tro4ll\((.*?)\)').firstMatch(body);
    if (match == null) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '百度登录失败：没有拿到会话信息',
      );
    }
    final root = _jsonObject(match.group(1)!, '百度登录会话');
    final data = root['data'];
    final sessionMap = data is Map<String, dynamic> ? data['session'] : null;
    if (sessionMap is! Map<String, dynamic>) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '百度登录失败：会话格式不对',
      );
    }
    final ubi = _asString(sessionMap['ubi']);
    final stoken = _asString(sessionMap['stoken']);
    final bduss = _asString(sessionMap['bduss']);
    final ptoken = _asString(sessionMap['ptoken']);
    if (bduss.isEmpty) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '百度登录失败：缺少 BDUSS',
      );
    }
    final jar = <String, String>{};
    for (final part in cookie.split(';')) {
      final trimmed = part.trim();
      final eq = trimmed.indexOf('=');
      if (eq > 0)
        jar[trimmed.substring(0, eq).trim()] = trimmed.substring(eq + 1).trim();
    }
    jar.addAll({
      'newlogin': '1',
      'UBI': ubi,
      'STOKEN': stoken,
      'BDUSS': bduss,
      'PTOKEN': ptoken,
      'BDUSS_BFESS': bduss,
      'STOKEN_BFESS': stoken,
      'PTOKEN_BFESS': ptoken,
      'UBI_BFESS': ubi,
    });
    final fullCookie = jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
    return QrPollResult(
      status: QrPollStatus.success,
      credentials: CloudCredentials(
        fields: {'cookie': fullCookie},
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
      message: '百度网盘登录成功',
    );
  }

  Map<String, String> _authHeaders(CloudCredentials credentials) => {
    'User-Agent': _ua,
    'Cookie': credentials.fields['cookie'] ?? '',
  };

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final uri = Uri.parse(_xpanUrl).replace(
      queryParameters: {
        'method': 'list',
        'dir': folderId,
        'order': 'name',
        'desc': '0',
        'showempty': '0',
        'web': '1',
        'page': '$page',
        'num': '$_pageSize',
      },
    );
    final response = await _get(
      client,
      uri,
      headers: _authHeaders(credentials),
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('百度文件列表获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '百度文件列表');
    if (_asInt(root['errno'], 0) != 0) {
      throw CloudDriveException(
        '百度文件列表获取失败：${_asString(root['errmsg'], '接口报错')}',
      );
    }
    final list = root['list'];
    final files = <CloudDriveFile>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map<String, dynamic>) files.add(_parseItem(item));
      }
    }
    return CloudFolderPage(files: files, hasMore: files.length >= _pageSize);
  }

  CloudDriveFile _parseItem(Map<String, dynamic> item) {
    final isFolder = _asInt(item['isdir']) == 1;
    final name = _asString(item['server_filename']);
    // 百度 category：1 视频 / 2 音频 / 3 图片（最佳推测，扩展名兜底）。
    CloudFileKind? hint;
    switch (_asInt(item['category'])) {
      case 1:
        hint = CloudFileKind.video;
      case 2:
        hint = CloudFileKind.audio;
      case 3:
        hint = CloudFileKind.image;
    }
    final kind = classifyCloudFile(
      name: name,
      isFolder: isFolder,
      providerHint: hint,
    );
    var thumb = '';
    final thumbs = item['thumbs'];
    if (thumbs is Map<String, dynamic>) {
      thumb = _asString(thumbs['url3']);
      if (thumb.isEmpty) thumb = _asString(thumbs['url2']);
      if (thumb.isEmpty) thumb = _asString(thumbs['url1']);
    }
    return CloudDriveFile(
      id: _asString(item['fs_id']),
      name: name,
      isFolder: isFolder,
      kind: kind,
      sizeBytes: _asInt(item['size']),
      modifiedMs: _asInt(item['server_mtime']) * 1000,
      thumbnailUrl: thumb,
      extra: {'path': _asString(item['path'])},
    );
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    final uri = Uri.parse(_xpanUrl).replace(
      queryParameters: {
        'method': 'search',
        'key': keyword,
        'dir': folderId,
        'recursion': '1',
        'web': '1',
        'page': '1',
        'num': '$_pageSize',
      },
    );
    final response = await _get(
      client,
      uri,
      headers: _authHeaders(credentials),
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('百度搜索失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '百度搜索');
    final list = root['list'];
    if (list is! List) return const [];
    return [
      for (final item in list)
        if (item is Map<String, dynamic>) _parseItem(item),
    ];
  }

  /// 建夹：百度的文件夹按完整路径寻址——[parentId] 本身就
  /// 是父文件夹路径（根为 '/'）。POST xpan/file?method=
  /// create，表单 path（新文件夹完整路径）+ isdir=1 +
  /// size=0 + rtype=0（重名即失败；引擎先查列表确认不存在
  /// 才调这里）。回包 fs_id 与 path 一并带回（path 存
  /// extra，移动时要用）。
  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    final parentPath = parentId.isEmpty ? '/' : parentId;
    final path = parentPath.endsWith('/')
        ? '$parentPath$name'
        : '$parentPath/$name';
    final uri = Uri.parse(
      _xpanUrl,
    ).replace(queryParameters: {'method': 'create'});
    final response = await _postForm(client, uri, {
      'path': path,
      'size': '0',
      'isdir': '1',
      'rtype': '0',
    }, headers: _authHeaders(credentials));
    if (response.statusCode != 200) {
      throw CloudDriveException('百度创建文件夹失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '百度创建文件夹');
    if (_asInt(root['errno'], -1) != 0) {
      throw CloudDriveException(
        '百度创建文件夹失败：${_asString(root['errmsg'], '接口报错（errno ${_asInt(root['errno'], -1)}）')}',
      );
    }
    return CloudDriveFile(
      id: _asString(root['fs_id']),
      name: name,
      isFolder: true,
      kind: CloudFileKind.folder,
      extra: {'path': _asString(root['path'], path)},
    );
  }

  /// 移动：POST xpan/file?method=filemanager&opera=move，
  /// 表单 filelist 是 JSON 串 [{path, dest, newname,
  /// ondup:'fail'}]（百度开放平台文件管理同一形态，本树
  /// 走 Cookie 会话与列表同体系）。源路径取 file.extra
  /// ['path']（列表解析时带回），目标路径由引擎经
  /// [targetFolderPath] 传入；newname 保持原文件名（只移
  /// 不改名），ondup=fail 表示目标已有同名时如实失败、
  /// 不覆盖不改名。
  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    final sourcePath = file.extra['path'] ?? '';
    if (sourcePath.isEmpty) {
      throw CloudDriveException('百度移动文件失败：缺少文件路径，请刷新列表后重试');
    }
    final dest = targetFolderPath ?? '';
    if (dest.isEmpty) {
      throw CloudDriveException('百度移动文件失败：缺少目标文件夹路径');
    }
    final fileName = sourcePath.split('/').last;
    final uri = Uri.parse(
      _xpanUrl,
    ).replace(queryParameters: {'method': 'filemanager', 'opera': 'move'});
    final response = await _postForm(client, uri, {
      'async': '0',
      'filelist': jsonEncode([
        {
          'path': sourcePath,
          'dest': dest,
          'newname': fileName,
          'ondup': 'fail',
        },
      ]),
    }, headers: _authHeaders(credentials));
    if (response.statusCode != 200) {
      throw CloudDriveException('百度移动文件失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '百度移动文件');
    if (_asInt(root['errno'], -1) != 0) {
      throw CloudDriveException(
        '百度移动文件失败：${_asString(root['errmsg'], '接口报错（errno ${_asInt(root['errno'], -1)}）')}',
      );
    }
  }

  /// 按 fs_id 补文件路径（2026-11-30 镜像批件①）：种子条
  /// 目（海报墙直达）只有 id 没有 path 时，用 xpan
  /// multimedia 的 filemetas 单文件元数据接口按 fs_id 补
  /// ——这是单文件元数据、不是列表调用，不触发列表限流。
  /// 补不到回空串，调用方维持原报错。
  Future<String> _fetchPathByFsId(
    http.Client client,
    CloudCredentials credentials,
    String fsId,
  ) async {
    try {
      final uri = Uri.parse(_multimediaUrl).replace(
        queryParameters: {
          'method': 'filemetas',
          'fsids': '[$fsId]',
          'dlink': '0',
        },
      );
      final response = await _get(
        client,
        uri,
        headers: _authHeaders(credentials),
      );
      if (response.statusCode != 200) return '';
      final root = _jsonObject(response.body, '百度文件元数据');
      if (_asInt(root['errno'], -1) != 0) return '';
      final list = root['list'];
      if (list is List && list.isNotEmpty) {
        final first = list.first;
        if (first is Map<String, dynamic>) return _asString(first['path']);
      }
      return '';
    } catch (_) {
      return '';
    }
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    var path = file.extra['path'] ?? '';
    if (path.isEmpty) {
      // 缺路径先按 fs_id 自愈补一次（种子条目只有 id）；
      // 补不到维持原中文报错，文案不改。
      path = await _fetchPathByFsId(client, credentials, file.id);
    }
    if (path.isEmpty) {
      throw CloudDriveException('百度取直链失败：缺少文件路径');
    }
    final uri = Uri.parse(_pcsUrl).replace(
      queryParameters: {'method': 'download', 'app_id': '250528', 'path': path},
    );
    final request = http.Request('GET', uri)
      ..headers.addAll(_authHeaders(credentials));
    final resolved = await resolveRedirects(client, request);
    return CloudDirectLink(
      url: resolved.url,
      headers: _authHeaders(credentials),
    );
  }
}

// ---------------------------------------------------------------------------
// 阿里云盘（公开 OpenAPI 协议；TVBox_Web 里没有这家，全程标注未实测）
// ---------------------------------------------------------------------------

class AliyunProvider implements CloudDriveProvider {
  @override
  String get id => 'aliyun';
  @override
  String get displayName => '阿里云盘';
  @override
  String get appName => '阿里云盘 App';
  @override
  String get rootFolderId => 'root';

  @override
  bool get supportsDeleteFolder => false;

  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) async {
    throw UnsupportedError('$displayName 不支持删除文件夹');
  }

  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;

  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  static const _generateUrl =
      'https://passport.aliyundrive.com/newlogin/qrcode/generate.do';
  static const _queryUrl =
      'https://passport.aliyundrive.com/newlogin/qrcode/query.do';
  static const _tokenUrl = 'https://auth.aliyundrive.com/v2/account/token';
  static const _listUrl =
      'https://open.aliyundrive.com/adrive/v1.0/openFile/list';
  static const _downloadUrl =
      'https://open.aliyundrive.com/adrive/v1.0/openFile/getDownloadUrl';
  static const _createUrl =
      'https://open.aliyundrive.com/adrive/v1.0/openFile/create';
  static const _moveUrl =
      'https://open.aliyundrive.com/adrive/v1.0/openFile/move';
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/111.0.0.0 Safari/537.36';

  /// 分页 marker 缓存：folderId -> 按页存的 marker（第 N 页用第 N-1 个）。
  final Map<String, List<String>> _markers = {};

  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    final uri = Uri.parse(_generateUrl).replace(
      queryParameters: {
        'appName': 'aliyun_drive',
        'fromSite': '52',
        'appEntrance': 'web',
      },
    );
    final response = await _postJson(
      client,
      uri,
      {'appName': 'aliyun_drive', 'appEntrance': 'web'},
      headers: {'User-Agent': _ua},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('阿里二维码参数获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '阿里二维码参数');
    final data = (root['content'] as Map?)?['data'];
    if (data is! Map<String, dynamic>) {
      throw CloudDriveException('阿里二维码参数获取失败：返回格式不对');
    }
    final codeContent = _asString(data['codeContent']);
    if (codeContent.isEmpty) {
      throw CloudDriveException('阿里二维码参数获取失败：缺少二维码内容');
    }
    return QrLoginSession(
      qrContent: codeContent,
      qrImageUrl: '',
      message: '请用阿里云盘 App 扫码确认',
      state: {'t': _asString(data['t']), 'ck': _asString(data['ck'])},
      expiresAt: DateTime.now().add(const Duration(seconds: 120)),
    );
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    final uri = Uri.parse(
      _queryUrl,
    ).replace(queryParameters: {'appName': 'aliyun_drive', 'fromSite': '52'});
    // 取码回的 t 是数字（实测 generate.do 回 t:1797…），查询
    // 必须按数字发回去：转成字符串发服务端不认、状态永远
    // 不进 LOGINED，扫码确认了也登不进（2026-12-20 反馈）。
    final tRaw = session.state['t'] ?? '';
    final response = await _postJson(
      client,
      uri,
      {
        't': int.tryParse(tRaw) ?? tRaw,
        'ck': session.state['ck'] ?? '',
        'appName': 'aliyun_drive',
        'appEntrance': 'web',
      },
      headers: {'User-Agent': _ua},
    );
    if (response.statusCode != 200) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待阿里云盘 App 扫码确认',
      );
    }
    final root = _jsonObject(response.body, '阿里扫码状态');
    final data = (root['content'] as Map?)?['data'];
    if (data is! Map<String, dynamic>) {
      return const QrPollResult(
        status: QrPollStatus.waiting,
        message: '等待阿里云盘 App 扫码确认',
      );
    }
    final status = _asString(data['status']);
    switch (status) {
      case 'LOGINED':
        return _finishLogin(client, data);
      case 'EXPIRED':
        return const QrPollResult(
          status: QrPollStatus.expired,
          message: '二维码已过期，请重新获取',
        );
      case 'SCANED':
        return const QrPollResult(
          status: QrPollStatus.scanned,
          message: '已扫码，请在阿里云盘 App 内确认登录',
        );
      case 'CANCELED':
      case 'CANCELLED':
        return const QrPollResult(
          status: QrPollStatus.failed,
          message: '已在阿里云盘 App 内取消登录，请重新获取',
        );
      default:
        return const QrPollResult(
          status: QrPollStatus.waiting,
          message: '等待阿里云盘 App 扫码确认',
        );
    }
  }

  Future<QrPollResult> _finishLogin(
    http.Client client,
    Map<String, dynamic> data,
  ) async {
    // 登录结果形态（2026-12-20 反馈定根）：bizExt 是 JSON
    // 字符串、里面的 pds_login_result 是对象；旧实现只认
    // bizExt 为 Map，扫码确认后刷新凭证整段丢弃、必报
    // 「没有拿到刷新凭证」登不进。字符串/对象两种形态都认，
    // refreshToken 也可能直接挂在 data/bizExt 上，一并兜底。
    Map<String, dynamic>? asMap(Object? value) {
      if (value is Map<String, dynamic>) return value;
      if (value is Map) return value.cast<String, dynamic>();
      if (value is String && value.isNotEmpty) {
        try {
          final decoded = jsonDecode(value);
          if (decoded is Map<String, dynamic>) return decoded;
          if (decoded is Map) return decoded.cast<String, dynamic>();
        } on FormatException {
          return null;
        }
      }
      return null;
    }

    final bizExt = asMap(data['bizExt']);
    final loginResult = asMap(bizExt?['pds_login_result']) ?? bizExt;
    final refreshToken = _asString(
      loginResult?['refreshToken'] ?? data['refreshToken'],
    );
    if (refreshToken.isEmpty) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '阿里登录失败：没有拿到刷新凭证',
      );
    }
    var credentials = await _exchangeToken(client, refreshToken);
    if (credentials == null) {
      // 换取失败时登录结果里若已带 accessToken+driveId，
      // 直接用扫码拿到的凭证，不让一次换取抖动废掉整次登录。
      final accessToken = _asString(loginResult?['accessToken']);
      final driveId = _asString(
        loginResult?['defaultDriveId'] ?? loginResult?['driveId'],
      );
      if (accessToken.isNotEmpty && driveId.isNotEmpty) {
        credentials = CloudCredentials(
          fields: {
            'refresh_token': refreshToken,
            'access_token': accessToken,
            'drive_id': driveId,
          },
          savedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
      }
    }
    if (credentials == null) {
      return const QrPollResult(
        status: QrPollStatus.failed,
        message: '阿里登录失败：换取访问凭证失败',
      );
    }
    return QrPollResult(
      status: QrPollStatus.success,
      credentials: credentials,
      message: '阿里云盘登录成功',
    );
  }

  /// 手动粘贴 refresh_token 登录（单手机用户扫不了自己屏幕时的兜底）：
  /// 用 refresh_token 换 access_token + drive_id，失败返回 null。
  Future<CloudCredentials?> credentialsFromRefreshToken(
    http.Client client,
    String refreshToken,
  ) => _exchangeToken(client, refreshToken.trim());

  Future<CloudCredentials?> _exchangeToken(
    http.Client client,
    String refreshToken,
  ) async {
    final response = await _postJson(
      client,
      Uri.parse(_tokenUrl),
      {'grant_type': 'refresh_token', 'refresh_token': refreshToken},
      headers: {'User-Agent': _ua},
    );
    if (response.statusCode != 200) return null;
    final root = _jsonObject(response.body, '阿里换取凭证');
    final accessToken = _asString(root['access_token']);
    final newRefresh = _asString(root['refresh_token']);
    final driveId = _asString(root['default_drive_id']);
    if (accessToken.isEmpty || newRefresh.isEmpty || driveId.isEmpty) {
      return null;
    }
    return CloudCredentials(
      fields: {
        'refresh_token': newRefresh,
        'access_token': accessToken,
        'drive_id': driveId,
      },
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 带一次 401 续期重试的请求：续期成功后通知引擎落盘新凭证。
  Future<http.Response> _withAuth(
    http.Client client,
    CloudCredentials credentials,
    Future<http.Response> Function(String accessToken) run,
  ) async {
    var accessToken = credentials.fields['access_token'] ?? '';
    var response = await run(accessToken);
    if (response.statusCode == 401) {
      final refreshed = await _exchangeToken(
        client,
        credentials.fields['refresh_token'] ?? '',
      );
      if (refreshed != null) {
        onCredentialsRefreshed?.call(id, refreshed);
        accessToken = refreshed.fields['access_token'] ?? '';
        response = await run(accessToken);
      }
    }
    return response;
  }

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final driveId = credentials.fields['drive_id'] ?? '';
    final markers = _markers.putIfAbsent(folderId, () => []);
    final marker = page > 1 && markers.length >= page - 1
        ? markers[page - 2]
        : '';
    final body = <String, dynamic>{
      'drive_id': driveId,
      'parent_file_id': folderId,
      'limit': 100,
      'order_by': 'name',
      'order_direction': 'ASC',
      if (marker.isNotEmpty) 'marker': marker,
    };
    final response = await _withAuth(
      client,
      credentials,
      (token) => _postJson(
        client,
        Uri.parse(_listUrl),
        body,
        headers: {'Authorization': 'Bearer $token', 'User-Agent': _ua},
      ),
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('阿里文件列表获取失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '阿里文件列表');
    final items = root['items'];
    final files = <CloudDriveFile>[];
    if (items is List) {
      for (final item in items) {
        if (item is Map<String, dynamic>) files.add(_parseItem(item));
      }
    }
    final nextMarker = _asString(root['next_marker']);
    if (nextMarker.isNotEmpty) {
      while (markers.length < page) {
        markers.add('');
      }
      markers[page - 1] = nextMarker;
    }
    return CloudFolderPage(files: files, hasMore: nextMarker.isNotEmpty);
  }

  CloudDriveFile _parseItem(Map<String, dynamic> item) {
    final isFolder = _asString(item['type']) == 'folder';
    final name = _asString(item['name']);
    CloudFileKind? hint;
    switch (_asString(item['category'])) {
      case 'video':
        hint = CloudFileKind.video;
      case 'audio':
        hint = CloudFileKind.audio;
      case 'image':
        hint = CloudFileKind.image;
    }
    final kind = classifyCloudFile(
      name: name,
      isFolder: isFolder,
      providerHint: hint,
    );
    int? duration;
    final meta = item['video_media_metadata'];
    if (meta is Map<String, dynamic> && meta['duration'] is num) {
      duration = (meta['duration'] as num).toInt();
    }
    var modifiedMs = 0;
    final updated = _asString(item['updated_at']);
    if (updated.isNotEmpty) {
      modifiedMs = DateTime.tryParse(updated)?.millisecondsSinceEpoch ?? 0;
    }
    return CloudDriveFile(
      id: _asString(item['file_id']),
      name: name,
      isFolder: isFolder,
      kind: kind,
      sizeBytes: _asInt(item['size']),
      modifiedMs: modifiedMs,
      durationSeconds: duration,
      thumbnailUrl: _asString(item['thumbnail']),
    );
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    // 阿里 OpenAPI 没有搜索接口，走引擎的“取列表后按名过滤”兜底。
    throw UnsupportedError('阿里云盘没有站方搜索接口');
  }

  /// 建夹：阿里 OpenAPI POST /adrive/v1.0/openFile/create，
  /// {drive_id, parent_file_id, name, type:'folder',
  /// check_name_mode:'refuse'}（重名拒绝——引擎先查列表，
  /// 存在就不调这里）；成功回 201 带 file_id。
  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    final driveId = credentials.fields['drive_id'] ?? '';
    final response = await _withAuth(
      client,
      credentials,
      (token) => _postJson(
        client,
        Uri.parse(_createUrl),
        {
          'drive_id': driveId,
          'parent_file_id': parentId,
          'name': name,
          'type': 'folder',
          'check_name_mode': 'refuse',
        },
        headers: {'Authorization': 'Bearer $token', 'User-Agent': _ua},
      ),
    );
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw CloudDriveException('阿里创建文件夹失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '阿里创建文件夹');
    final fileId = _asString(root['file_id']);
    if (fileId.isEmpty) {
      throw CloudDriveException('阿里创建文件夹失败：没有返回新文件夹 id');
    }
    return CloudDriveFile(
      id: fileId,
      name: name,
      isFolder: true,
      kind: CloudFileKind.folder,
    );
  }

  /// 移动：POST /adrive/v1.0/openFile/move，{drive_id,
  /// file_id, to_parent_file_id}。回包可能带 async_task_id
  /// （服务端异步执行），本层按已受理算成功、如实记报告
  /// （真机终态待验）；同步完成时回 file_id。
  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    final driveId = credentials.fields['drive_id'] ?? '';
    final response = await _withAuth(
      client,
      credentials,
      (token) => _postJson(
        client,
        Uri.parse(_moveUrl),
        {
          'drive_id': driveId,
          'file_id': file.id,
          'to_parent_file_id': targetFolderId,
        },
        headers: {'Authorization': 'Bearer $token', 'User-Agent': _ua},
      ),
    );
    if (response.statusCode != 200 &&
        response.statusCode != 201 &&
        response.statusCode != 204) {
      throw CloudDriveException('阿里移动文件失败（HTTP ${response.statusCode}）');
    }
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final driveId = credentials.fields['drive_id'] ?? '';
    final response = await _withAuth(
      client,
      credentials,
      (token) => _postJson(
        client,
        Uri.parse(_downloadUrl),
        {'drive_id': driveId, 'file_id': file.id},
        headers: {'Authorization': 'Bearer $token', 'User-Agent': _ua},
      ),
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('阿里取直链失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '阿里直链');
    final url = _asString(root['url']);
    if (url.isEmpty) {
      throw CloudDriveException('阿里取直链失败：没有返回下载地址');
    }
    return CloudDirectLink(url: url);
  }
}

// ---------------------------------------------------------------------------
// 注册表
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// 光鸭云盘（开放平台 OAuth）
//
// 协议来源：官方开放平台 API 文档 v1.3（2026-09-20）+ v1.4 变更
// （2026-12-07，get_file_list 增加 updateAfter 参数），2026-12-10 实取
// app.guangyapan.com/pan/docs/open-api。只按文档实现，不抄第三方驱动。
//
// 授权口径（文档第 1/3/4/5 章，壳内必须遵守）：
// - 开发者应用由用户在开放平台申请，拿到 client_id（+ 登记 redirect_uri）；
//   壳内不内置任何 client_id / sign_secret，也不编造默认值。
// - 主路 Web OAuth 2.0 + PKCE：浏览器打开 www.guangyapan.com/oauth/，
//   回调带 code；凭 code + code_verifier 直接调 openapi-account 的
//   /v1/auth/token 换 Token，不经接入方应用服务器、不带 sign。
// - Device Code 取码须接入方应用服务器用 sign_secret 签名（MD5，见
//   [guangyaDeviceCodeSign]）并调用 /v1/auth/device/code，平台还校验
//   服务器出口 IP 白名单；App 内没有服务器、没有密钥，所以壳内不走
//   这条路——只提供签名纯函数与轮询 [GuangyaProvider.pollDeviceCode]，
//   供以后接了自有服务器时用，不在本版启用。
// - 业务接口一律 Header `x-client-id` + `Authorization: Bearer`，
//   域名 openapi.guangyapan.com/openapi/...；错误以 HTTP 200 回包的
//   JSON `code` 为准（0 成功；117 Token 无效→刷新重试一次；123 应用
//   未开通能力；430 用户非会员）。写能力（建夹/重命名/移动/上传）默认
//   关闭，未开通返回 123，本实现如实报错、不假装成功。
// - 三方接入请求都需要开通会员（文档第 16 章末尾注意事项）。
// - 凭证字段：access_token / refresh_token / expires_at_ms（本地算出，
//   = 保存时 + expires_in 秒）/ client_id / user_id；存 CloudCredentialStore
//  （与其它五家同一份混淆存储），不进日志。
// ---------------------------------------------------------------------------

/// 光鸭 PKCE verifier：32 随机字节的 base64url（无填充，43 字符）。
/// [random] 仅单测注入固定随机；不传用 [Random.secure]。
String guangyaPkceVerifier([Random? random]) {
  final rng = random ?? Random.secure();
  final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
  return base64UrlEncode(bytes).replaceAll('=', '');
}

/// 光鸭 PKCE challenge：SHA-256(verifier) 的 base64url（无填充）。
/// RFC 7636 附录 B 向量：verifier dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk
/// → E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM（单测钉死）。
String guangyaCodeChallenge(String verifier) {
  final digest = crypto.sha256.convert(utf8.encode(verifier)).bytes;
  return base64UrlEncode(digest).replaceAll('=', '');
}

/// 光鸭 Web OAuth 授权页地址（文档 5.2）：scope 固定 `user offline`，
/// code_challenge_method 固定 S256。
Uri guangyaAuthorizeUrl({
  required String clientId,
  required String codeChallenge,
  required String redirectUri,
  required String state,
}) {
  return Uri.parse('https://www.guangyapan.com/oauth/').replace(
    queryParameters: {
      'client_id': clientId,
      'response_type': 'code',
      'scope': 'user offline',
      'code_challenge': codeChallenge,
      'code_challenge_method': 'S256',
      'redirect_uri': redirectUri,
      'state': state,
    },
  );
}

/// 解析 OAuth 回调查询参数（文档 5.3）：先看 error，再校验 state，
/// 最后取 code。任一失败都抛 [CloudDriveException] 带中文原因，
/// 绝不拿 error 去换 Token。
String guangyaParseCallbackQuery(
  Map<String, String> query,
  String expectedState,
) {
  final error = query['error'] ?? '';
  if (error.isNotEmpty) {
    final description = query['error_description'] ?? '';
    throw CloudDriveException(
      '光鸭授权被拒绝或出错${description.isEmpty ? '' : '：$description'}（$error）',
    );
  }
  if ((query['state'] ?? '') != expectedState) {
    throw CloudDriveException('光鸭授权回调 state 不一致，可能是伪造回调，已拒绝');
  }
  final code = query['code'] ?? '';
  if (code.isEmpty) {
    throw CloudDriveException('光鸭授权回调里没有授权码 code');
  }
  return code;
}

/// Device 取码签名（文档 4.2，仅供接入方应用服务器用）：
/// sign = MD5(`client_id={id}&timestamp={ts}&secret={secret}`)。
/// 壳内不持有 sign_secret、不调用本函数取码；单测钉死一例向量。
String guangyaDeviceCodeSign(
  String clientId,
  String timestamp,
  String signSecret,
) {
  final plain = 'client_id=$clientId&timestamp=$timestamp&secret=$signSecret';
  return crypto.md5.convert(utf8.encode(plain)).toString();
}

/// 光鸭业务错误码 → 中文（文档第 9 章；只翻译文档列出的码，
/// 未列出的码原样带出 `msg`，不编造含义）。
String guangyaErrorMessage(int code, String msg) {
  final detail = msg.isEmpty ? '' : '：$msg';
  switch (code) {
    case 117:
      return '光鸭开放令牌已失效，请重新登录';
    case 111:
      return '光鸭拒绝访问（111）：应用权限或 IP 白名单未配置$detail';
    case 112:
      return '光鸭请求参数不合法（112）$detail';
    case 116:
      return '光鸭签名无效（116）：请检查接入方应用服务器的签名$detail';
    case 120:
      return '光鸭应用 ID 或参数错误（120）：请检查 Client ID$detail';
    case 123:
      return '该应用未开通此能力（123），请联系光鸭平台开通$detail';
    case 146:
      return '光鸭文件不存在（146）';
    case 164:
      return '当前清晰度需要光鸭会员（164）';
    case 167:
      return '该文件不能播放（167）：文件审核不通过';
    case 430:
      return '光鸭三方接入需要开通会员（430）';
    default:
      return '光鸭接口返回错误 $code$detail';
  }
}

/// Token 端点（/v1/auth/token）回包 → 凭证（纯函数，单测覆盖）。
/// 要求 access_token 与 refresh_token 都在；expires_in 缺失时
/// 按文档示例 7200 秒算过期时间（过期时间以实际响应为准的口径
/// 已在注释写明，不冒充精确值）。
CloudCredentials? guangyaCredentialsFromTokenJson(
  Map<String, dynamic> json, {
  required String clientId,
  String redirectUri = '',
  int? nowMs,
}) {
  final accessToken = json['access_token']?.toString() ?? '';
  final refreshToken = json['refresh_token']?.toString() ?? '';
  if (accessToken.isEmpty || refreshToken.isEmpty) return null;
  final expiresIn = json['expires_in'] is num
      ? (json['expires_in'] as num).toInt()
      : int.tryParse(json['expires_in']?.toString() ?? '') ?? 7200;
  final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  return CloudCredentials(
    fields: {
      'client_id': clientId,
      'access_token': accessToken,
      'refresh_token': refreshToken,
      'expires_at_ms': '${now + expiresIn * 1000}',
      'user_id': json['sub']?.toString() ?? '',
      if (redirectUri.isNotEmpty) 'redirect_uri': redirectUri,
    },
    savedAtMs: now,
  );
}

/// 光鸭账号信息（get_user_info 回包；vipStatus 2 = VIP）。
class GuangyaAccountInfo {
  const GuangyaAccountInfo({
    required this.userId,
    this.nickname = '',
    this.avatarUrl = '',
    this.vipStatus = 1,
    this.vipLeftSeconds = 0,
    this.totalBytes = 0,
    this.usedBytes = 0,
  });

  final String userId;
  final String nickname;
  final String avatarUrl;
  final int vipStatus;
  final int vipLeftSeconds;
  final int totalBytes;
  final int usedBytes;

  bool get isVip => vipStatus == 2;
}

/// 光鸭 Device Code 取码结果（/v1/auth/device/code 回包）。
class GuangyaDeviceCode {
  const GuangyaDeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.verificationUriComplete,
    required this.expiresIn,
    required this.interval,
  });

  final String deviceCode;
  final String userCode;
  final String verificationUrl;
  final String verificationUriComplete;
  final int expiresIn;
  final int interval;
}

/// 光鸭文件详情里取直链要用的字段（get_file_detail 回包）。
class GuangyaFileDetail {
  const GuangyaFileDetail({
    required this.fileId,
    this.bizId = '',
    this.durationSeconds,
  });

  final String fileId;
  final String bizId;
  final int? durationSeconds;
}

class GuangyaProvider implements CloudDriveProvider {
  @override
  String get id => 'guangya';
  @override
  String get displayName => '光鸭云盘';
  @override
  String get appName => '光鸭云盘 App';

  /// 根目录：文档里 parentId 为空串表示根目录；列表请求不带
  /// parentId 参数即根目录。引擎用 rootFolderId 做“是否根目录”
  /// 判定，空串与各处 `== rootFolderId` 比较一致（见引擎 950 行
  /// 附近 isRoot 判定），不用占位 id 冒充。
  @override
  String get rootFolderId => '';

  @override
  void Function(String providerId, CloudCredentials credentials)?
  onCredentialsRefreshed;

  @override
  void Function(String providerId, String expiredCookie)? onSessionExpired;

  static const _openApiBase = 'https://openapi.guangyapan.com';
  static const _accountBase = 'https://openapi-account.guangyapan.com';
  static const _tokenUrl = '$_accountBase/v1/auth/token';
  static const _deviceCodeUrl = '$_openApiBase/v1/auth/device/code';
  static const _listUrl = '$_openApiBase/openapi/v1/file/get_file_list';
  static const _detailUrl = '$_openApiBase/openapi/v1/file/get_file_detail';
  static const _vodUrl = '$_openApiBase/openapi/v1/file/get_vod_download_url';
  static const _resUrl = '$_openApiBase/openapi/v1/file/get_res_download_url';
  static const _userInfoUrl = '$_openApiBase/openapi/v1/user/get_user_info';
  static const _createDirUrl = '$_openApiBase/openapi/v1/file/create_dir';
  static const _moveUrl = '$_openApiBase/openapi/v1/file/move_file';
  static const _taskStatusUrl = '$_openApiBase/openapi/v1/file/get_task_status';

  /// 列表分页大小：文档限频 get_file_list 5 次/秒/IP，100 条/页
  /// 是文档示例 20 条的放大（仍在单次合理量级内），hasMore 按
  /// total 推导。
  static const _pageSize = 100;

  /// 刷新提前量：过期前 2 分钟即刷新，避免播到一半 117。
  static const _refreshMarginMs = 120 * 1000;

  /// 光鸭没有扫码登录：Device 码要服务器签名、Web OAuth 要浏览器，
  /// 两条路都不经过二维码。startCloudDriveLogin 会按 provider 类型
  /// 分发到 OAuth 弹窗，不会调这里；直接调则如实报错、不假装扫码。
  @override
  Future<QrLoginSession> startQrLogin(http.Client client) async {
    throw CloudDriveException('光鸭云盘不支持扫码登录，请用 OAuth 授权登录');
  }

  @override
  Future<QrPollResult> pollQrLogin(
    http.Client client,
    QrLoginSession session,
  ) async {
    throw UnsupportedError('光鸭云盘没有扫码轮询，请用 OAuth 授权登录');
  }

  // -- OAuth：换 Token / 刷新 / Device 码轮询（文档第 4/5 章）--

  /// Web PKCE 换 Token（文档 5.4）：POST /v1/auth/token，
  /// grant_type=authorization_code，Header 只有 x-client-id，
  /// 不带 timestamp/sign。成功返回凭证，失败抛中文原因。
  Future<CloudCredentials> exchangeCode(
    http.Client client, {
    required String clientId,
    required String code,
    required String codeVerifier,
    required String redirectUri,
  }) async {
    final response = await _postJson(
      client,
      Uri.parse(_tokenUrl),
      {
        'client_id': clientId,
        'grant_type': 'authorization_code',
        'code': code,
        'code_verifier': codeVerifier,
        'redirect_uri': redirectUri,
      },
      headers: {'x-client-id': clientId},
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('光鸭换取令牌失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '光鸭换取令牌');
    final credentials = guangyaCredentialsFromTokenJson(
      root,
      clientId: clientId,
      redirectUri: redirectUri,
    );
    if (credentials == null) {
      throw CloudDriveException('光鸭换取令牌失败：返回里没有 access_token');
    }
    return credentials;
  }

  /// 刷新 Access Token（文档 4.5）：grant_type=refresh_token，
  /// 只带 x-client-id。成功返回新凭证（含新 refresh_token 时一并
  /// 替换），失败返回 null（调用方按“请重新登录”处理）。
  Future<CloudCredentials?> refreshToken(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final clientId = credentials.fields['client_id'] ?? '';
    final refresh = credentials.fields['refresh_token'] ?? '';
    if (clientId.isEmpty || refresh.isEmpty) return null;
    try {
      final response = await _postJson(
        client,
        Uri.parse(_tokenUrl),
        {
          'client_id': clientId,
          'grant_type': 'refresh_token',
          'refresh_token': refresh,
        },
        headers: {'x-client-id': clientId},
      );
      if (response.statusCode != 200) return null;
      final root = _jsonObject(response.body, '光鸭刷新令牌');
      return guangyaCredentialsFromTokenJson(
        root,
        clientId: clientId,
        redirectUri: credentials.fields['redirect_uri'] ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  /// 粘贴 refresh_token 登录（115 开放登录同款兜底）：先刷新一次，
  /// 再调 get_user_info 验活；任一步失败返回 null。
  Future<CloudCredentials?> credentialsFromRefreshToken(
    http.Client client, {
    required String clientId,
    required String refreshToken,
    String redirectUri = '',
  }) async {
    final seed = CloudCredentials(
      fields: {
        'client_id': clientId,
        'refresh_token': refreshToken,
        'access_token': '',
        'expires_at_ms': '0',
        if (redirectUri.isNotEmpty) 'redirect_uri': redirectUri,
      },
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    // 注意：这里不能直写 refreshToken(...)——本方法的同名 String
    // 参数会遮住同名成员方法，必须显式 this. 调用。
    final refreshed = await this.refreshToken(client, seed);
    if (refreshed == null) return null;
    try {
      await accountInfo(client, refreshed);
    } catch (_) {
      return null;
    }
    return refreshed;
  }

  /// Device 取码（文档 4.1）：须由接入方应用服务器签名后调用，
  /// 本方法只负责“拿着签好的参数发请求”，不算签名、不存密钥。
  /// [timestamp] 与 [sign] 由服务器按 [guangyaDeviceCodeSign] 算好
  /// 传进来；平台按 client_id 校验服务器出口 IP（未报备返回 111）。
  Future<GuangyaDeviceCode> requestDeviceCode(
    http.Client client, {
    required String clientId,
    required String projectId,
    required String deviceId,
    required String timestamp,
    required String sign,
  }) async {
    final response = await _postJson(
      client,
      Uri.parse(_deviceCodeUrl),
      {'scope': '', 'client_id': clientId, 'project_id': projectId},
      headers: {
        'x-client-id': clientId,
        'timestamp': timestamp,
        'sign': sign,
        'x-device-id': deviceId,
        'x-project-id': projectId,
      },
    );
    if (response.statusCode != 200) {
      throw CloudDriveException('光鸭获取设备授权码失败（HTTP ${response.statusCode}）');
    }
    final root = _jsonObject(response.body, '光鸭设备授权码');
    final deviceCode = _asString(root['device_code']);
    if (deviceCode.isEmpty) {
      throw CloudDriveException('光鸭获取设备授权码失败：${_asString(root['msg'])}');
    }
    return GuangyaDeviceCode(
      deviceCode: deviceCode,
      userCode: _asString(root['user_code']),
      verificationUrl: _asString(root['verification_url']),
      verificationUriComplete: _asString(root['verification_uri_complete']),
      expiresIn: _asInt(root['expires_in'], 120),
      interval: _asInt(root['interval'], 3),
    );
  }

  /// Device 轮询取 Token（文档 4.4）：授权未完成时服务端返回
  /// 纯文本 `authorization_pending`（不是 JSON），此时返回 null
  /// 表示继续按 interval 轮询；授权成功返回凭证；其它失败抛错。
  Future<CloudCredentials?> pollDeviceCode(
    http.Client client, {
    required String clientId,
    required String projectId,
    required String deviceId,
    required String deviceCode,
  }) async {
    final response = await _postJson(
      client,
      Uri.parse(_tokenUrl),
      {
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
        'device_code': deviceCode,
        'client_id': clientId,
      },
      headers: {
        'x-client-id': clientId,
        'x-device-id': deviceId,
        'x-project-id': projectId,
      },
    );
    if (response.statusCode != 200) return null;
    final trimmed = response.body.trim();
    if (trimmed == 'authorization_pending') return null;
    final root = _jsonObject(response.body, '光鸭设备轮询');
    return guangyaCredentialsFromTokenJson(root, clientId: clientId);
  }

  // -- 业务接口（文档第 6/7 章；全部走 _businessJson）--

  /// 业务调用：先看本地过期时间（快过期先刷新），再发请求；
  /// 业务回包 code==117（或 HTTP 401）时刷新一次并重试一次；
  /// 刷新失败抛“请重新登录”。返回 data 对象（无 data 时为空 Map）。
  Future<Map<String, dynamic>> _businessJson(
    http.Client client,
    CloudCredentials credentials,
    Future<http.Response> Function(String accessToken) run,
  ) async {
    var creds = credentials;
    final expiresAt = int.tryParse(creds.fields['expires_at_ms'] ?? '') ?? 0;
    if (expiresAt > 0 &&
        DateTime.now().millisecondsSinceEpoch > expiresAt - _refreshMarginMs) {
      final refreshed = await refreshToken(client, creds);
      if (refreshed != null) {
        creds = refreshed;
        onCredentialsRefreshed?.call(id, refreshed);
      }
    }
    http.Response response = await run(creds.fields['access_token'] ?? '');
    var root = _tryBusinessRoot(response);
    var code = root == null ? -1 : _asInt(root['code']);
    if (code == 117 || response.statusCode == 401) {
      final refreshed = await refreshToken(client, creds);
      if (refreshed == null) {
        throw CloudDriveException('光鸭开放令牌已失效，请重新登录');
      }
      onCredentialsRefreshed?.call(id, refreshed);
      response = await run(refreshed.fields['access_token'] ?? '');
      root = _businessRoot(response, '光鸭业务接口');
      code = _asInt(root['code']);
    }
    if (root == null) {
      throw CloudDriveException('光鸭业务接口失败（HTTP ${response.statusCode}）');
    }
    if (code != 0) {
      throw CloudDriveException(
        guangyaErrorMessage(code, _asString(root['msg'])),
      );
    }
    final data = root['data'];
    if (data is Map<String, dynamic>) return data;
    return const {};
  }

  /// 业务回包必须是 JSON 对象；HTTP 非 200 且不是 JSON 时按
  /// HTTP 状态报错（文档说业务错误以 HTTP 200 + code 为准，
  /// 非 200 属于传输层问题，不猜 code）。
  Map<String, dynamic> _businessRoot(http.Response response, String what) {
    if (response.statusCode != 200) {
      throw CloudDriveException('$what失败（HTTP ${response.statusCode}）');
    }
    return _jsonObject(response.body, what);
  }

  /// 宽容版回包解析：HTTP 200 必须 JSON；非 200 时能解析出 JSON
  /// 对象就按它的 code 走（供 117 重试判定），解析不出返回 null，
  /// 调用方按 HTTP 状态报错。
  Map<String, dynamic>? _tryBusinessRoot(http.Response response) {
    if (response.statusCode == 200) {
      return _jsonObject(response.body, '光鸭业务接口');
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  Map<String, String> _authHeaders(CloudCredentials credentials) {
    final clientId = credentials.fields['client_id'] ?? '';
    return {
      'x-client-id': clientId,
      'Authorization': 'Bearer ${credentials.fields['access_token'] ?? ''}',
    };
  }

  /// 账号信息（文档 7.5）：GET get_user_info，无参数。
  Future<GuangyaAccountInfo> accountInfo(
    http.Client client,
    CloudCredentials credentials,
  ) async {
    final data = await _businessJson(
      client,
      credentials,
      (token) => _get(
        client,
        Uri.parse(_userInfoUrl),
        headers: _authHeaders(credentials),
      ),
    );
    return GuangyaAccountInfo(
      userId: _asString(data['userId']),
      nickname: _asString(data['nickName']),
      avatarUrl: _asString(data['avatar']),
      vipStatus: _asInt(data['vipStatus'], 1),
      vipLeftSeconds: _asInt(data['vipLeftSeconds']),
      totalBytes: _asInt(data['totalSpace']),
      usedBytes: _asInt(data['usedSpace']),
    );
  }

  /// 文件详情（文档 7.2）：取 bizId 与视频时长；直链缺 bizId 时
  /// 补查用。videoResource 只取默认分辨率那条的 duration。
  Future<GuangyaFileDetail> fileDetail(
    http.Client client,
    CloudCredentials credentials,
    String fileId,
  ) async {
    final data = await _businessJson(
      client,
      credentials,
      (token) => _get(
        client,
        Uri.parse(_detailUrl).replace(queryParameters: {'fileId': fileId}),
        headers: _authHeaders(credentials),
      ),
    );
    final info = data['fileInfo'];
    var bizId = '';
    if (info is Map<String, dynamic>) bizId = _asString(info['bizId']);
    int? duration;
    final resources = data['videoResource'];
    if (resources is List) {
      for (final resource in resources) {
        if (resource is! Map<String, dynamic>) continue;
        final resInfo = resource['info'];
        if (resInfo is Map<String, dynamic>) {
          final d = _asInt(resInfo['duration']);
          if (d > 0) {
            duration = d;
            if (resInfo['defaultResolution'] == true) break;
          }
        }
      }
    }
    return GuangyaFileDetail(
      fileId: fileId,
      bizId: bizId,
      durationSeconds: duration,
    );
  }

  @override
  Future<CloudFolderPage> listFolder(
    http.Client client,
    CloudCredentials credentials,
    String folderId,
    int page,
  ) async {
    final query = <String, String>{
      'page': '${page - 1}',
      'pageSize': '$_pageSize',
      if (folderId.isNotEmpty) 'parentId': folderId,
    };
    final data = await _businessJson(
      client,
      credentials,
      (token) => _get(
        client,
        Uri.parse(_listUrl).replace(queryParameters: query),
        headers: _authHeaders(credentials),
      ),
    );
    final total = _asInt(data['total']);
    final rawList = data['list'];
    final files = <CloudDriveFile>[];
    if (rawList is List) {
      for (final raw in rawList) {
        if (raw is! Map<String, dynamic>) continue;
        files.add(_mapListItem(raw));
      }
    }
    final hasMore = total > 0
        ? page * _pageSize < total
        : files.length >= _pageSize;
    return CloudFolderPage(files: files, hasMore: hasMore, total: total);
  }

  /// 列表条目归一（文档 7.1）：resType 2=文件夹；fileType 2=视频、
  /// 1=图片、3=音频、6=字幕；其余按扩展名。bizId 放 extra 供直链用，
  /// 不放 id 里（id 就是 fileId，详情/直链都按它寻址）。
  CloudDriveFile _mapListItem(Map<String, dynamic> raw) {
    final resType = _asInt(raw['resType']);
    final isFolder = resType == 2;
    final fileType = _asInt(raw['fileType']);
    CloudFileKind? hint;
    switch (fileType) {
      case 1:
        hint = CloudFileKind.image;
      case 2:
        hint = CloudFileKind.video;
      case 3:
        hint = CloudFileKind.audio;
      case 6:
        hint = CloudFileKind.subtitle;
    }
    final name = _asString(raw['fileName']);
    final ctime = _asInt(raw['ctime']);
    return CloudDriveFile(
      id: _asString(raw['fileId']),
      name: name,
      isFolder: isFolder,
      kind: classifyCloudFile(
        name: name,
        isFolder: isFolder,
        providerHint: hint,
      ),
      sizeBytes: _asInt(raw['fileSize']),
      modifiedMs: ctime > 0 ? ctime * 1000 : _asInt(raw['utime']) * 1000,
      thumbnailUrl: _asString(raw['thumbnail']),
      extra: {'bizId': _asString(raw['bizId'])},
    );
  }

  @override
  Future<List<CloudDriveFile>> search(
    http.Client client,
    CloudCredentials credentials,
    String keyword,
    String folderId,
  ) async {
    // 文档没有搜索接口：引擎改用“取列表后按名过滤”兜底（接口注释
    // 约定），这里不假装有搜索。
    throw UnsupportedError('光鸭开放平台没有搜索接口');
  }

  @override
  Future<CloudDirectLink> directLink(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
  ) async {
    final isVideo = file.kind == CloudFileKind.video;
    var bizId = file.extra['bizId'] ?? '';
    if (isVideo && bizId.isEmpty) {
      // 列表没给 bizId（旧缓存条目或详情页重建的最小条目）时补查
      // 一次详情；详情也没有就如实报错，不拼假地址。
      bizId = (await fileDetail(client, credentials, file.id)).bizId;
      if (bizId.isEmpty) {
        throw CloudDriveException('该视频缺少业务 ID，无法取点播地址');
      }
    }
    final Map<String, dynamic> data;
    if (isVideo) {
      data = await _businessJson(
        client,
        credentials,
        (token) => _get(
          client,
          Uri.parse(
            _vodUrl,
          ).replace(queryParameters: {'fileId': file.id, 'bizId': bizId}),
          headers: _authHeaders(credentials),
        ),
      );
    } else {
      data = await _businessJson(
        client,
        credentials,
        (token) => _get(
          client,
          Uri.parse(_resUrl).replace(queryParameters: {'fileId': file.id}),
          headers: _authHeaders(credentials),
        ),
      );
    }
    final url = _asString(data['signedURL']);
    if (url.isEmpty) {
      throw CloudDriveException('光鸭取直链失败：没有返回下载地址');
    }
    // signedURL 是带有效期的临时地址（vod 3600 秒、下载 21600 秒，
    // 文档 12.2.4）：不长期缓存，过期时间如实记下，播放器按它判断。
    final duration = _asInt(data['urlDuration']);
    return CloudDirectLink(
      url: url,
      expiresAtMs: duration > 0
          ? DateTime.now().millisecondsSinceEpoch + duration * 1000
          : 0,
    );
  }

  @override
  Future<CloudDriveFile> createFolder(
    http.Client client,
    CloudCredentials credentials,
    String parentId,
    String name,
  ) async {
    final data = await _businessJson(
      client,
      credentials,
      (token) => _postJson(client, Uri.parse(_createDirUrl), {
        'dirName': name,
        'parentId': parentId,
        'failIfNameExist': false,
      }, headers: _authHeaders(credentials)),
    );
    final fileId = _asString(data['fileId']);
    if (fileId.isEmpty) {
      throw CloudDriveException('光鸭新建文件夹失败：没有返回文件夹 ID');
    }
    return CloudDriveFile(
      id: fileId,
      name: _asString(data['fileName']).isEmpty
          ? name
          : _asString(data['fileName']),
      isFolder: true,
      kind: CloudFileKind.folder,
      modifiedMs: _asInt(data['ctime']) * 1000,
    );
  }

  @override
  Future<void> moveFile(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile file,
    String targetFolderId, {
    String? targetFolderPath,
  }) async {
    final data = await _businessJson(
      client,
      credentials,
      (token) => _postJson(client, Uri.parse(_moveUrl), {
        'fileIds': [file.id],
        'parentId': targetFolderId,
      }, headers: _authHeaders(credentials)),
    );
    final taskId = _asString(data['taskId']);
    if (taskId.isEmpty) return;
    // move_file 是异步任务（文档 7.9/7.10）：按 taskId 轮询
    // get_task_status，status 2 完成、3 失败；建议间隔 ≥1 秒。
    for (var attempt = 0; attempt < 15; attempt++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final statusData = await _businessJson(
        client,
        credentials,
        (token) => _postJson(client, Uri.parse(_taskStatusUrl), {
          'taskId': taskId,
        }, headers: _authHeaders(credentials)),
      );
      final status = _asInt(statusData['status']);
      if (status == 2) return;
      if (status == 3) {
        throw CloudDriveException('光鸭移动失败：任务执行失败');
      }
    }
    throw CloudDriveException('光鸭移动任务超时，请在网盘里确认是否已移动');
  }

  @override
  bool get supportsDeleteFolder => false;

  @override
  Future<void> deleteFolder(
    http.Client client,
    CloudCredentials credentials,
    CloudDriveFile folder, {
    required String parentId,
  }) {
    throw UnsupportedError('光鸭云盘暂不支持删除文件夹');
  }
}

/// 六家网盘客户端（每次调用新建实例；阿里实例带分页 marker 缓存，
/// 移动云盘实例带短信通道记忆与分页游标缓存，PikPak 实例带
/// captcha/分页/直链缓存，引擎内只建一次、复用到底）。
List<CloudDriveProvider> createCloudDriveProviders() => [
  Pan115Provider(),
  QuarkProvider(),
  AliyunProvider(),
  BaiduProvider(),
  Yun139Provider(),
  PikPakProvider(),
  GuangyaProvider(),
  TelegramProvider(),
  WebDavProvider(),
  AlistProvider(),
  EmbyProvider(),
];

/// 网盘 id → 显示名（界面与站点注册共用）。
const cloudDriveDisplayNames = <String, String>{
  'pan115': '115网盘',
  'quark': '夸克网盘',
  'aliyun': '阿里云盘',
  'baidu': '百度网盘',
  'yun139': '移动云盘',
  'guangya': '光鸭云盘',
  'pikpak': 'PikPak网盘',
  'telegram': 'TG网盘',
  'webdav': 'WebDAV网盘',
  'alist': 'Alist网盘',
  'emby': 'Emby网盘',
};
