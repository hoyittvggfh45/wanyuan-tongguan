/// 网盘登录共享层（修仙版）：对某一家网盘发起登录的统一入口，
/// 网盘页（cloud_drive_screen）与登入中心（红果账号页的网盘账号
/// 区）共用，不各写一套弹窗。
///
/// 包含：扫码登录弹窗、移动云盘短信登录弹窗、滑块验证内嵌页，
/// 115 五种登录弹窗（账号密码 / 手机号验证码 / 开放平台 OAuth /
/// 电视端登录码，扫码仍走 [CloudQrLoginDialog]），
/// 以及三个共享动作——[startCloudDriveLogin]（按 provider 能力
/// 分发：移动云盘走短信、其余走扫码）、[startCloudDriveManualLogin]
/// （手动粘贴凭证）、[refreshCloudDriveCredentials]（移动云盘刷新）。
/// 115 另有四个专用入口：[startPan115PasswordLogin]、
/// [startPan115SmsLogin]、[startPan115OpenLogin]、
/// [startPan115TvCodeLogin]。
/// 登录成功统一落盘 + [CloudDriveStations.refresh] 刷新网盘站表；
/// 返回 true 表示已登录成功，失败/取消返回 false，失败原因由
/// 函数经 [onError] 回调交给调用方显示（不在这里弹 SnackBar，
/// 两个调用方的提示口径各自保留）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart';

import 'cloud_credential_store.dart';
import 'cloud_drive_factory.dart';
import 'cloud_drive_stations.dart';
import 'cloud_provider_139.dart';
import 'cloud_provider_pikpak.dart';
import 'cloud_provider_selfhosted.dart';
import 'cloud_selfhosted_sheet.dart';
import 'cloud_provider_telegram.dart';
import 'cloud_providers.dart';
import 'qr_code_widget.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';

/// 对某一家网盘发起登录：移动云盘走短信登录，其余走扫码登录。
/// 成功落盘并刷新站表后返回 true。
Future<bool> startCloudDriveLogin(
  BuildContext context, {
  required CloudDriveProvider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,

  /// 115 先弹登录方式选择（扫码/账号密码/短信/开放平台/
  /// 电视端/手动粘贴六种全露出，2026-12-12 用户令：
  /// 登入中心此前只有扫码）。网盘管理页卡片已有五钮
  /// 直达时传 false，扫码钮直达扫码不绕一层。
  bool pan115Chooser = true,
}) async {
  if (provider is Pan115Provider && pan115Chooser) {
    return _startPan115LoginChooser(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
    );
  }
  CloudCredentials? credentials;
  if (provider is PikPakProvider) {
    credentials = await showDialog<CloudCredentials>(
      context: context,
      barrierDismissible: false,
      builder: (context) =>
          PikPakLoginDialog(provider: provider, client: client),
    );
  } else if (provider is TelegramProvider) {
    credentials = await showDialog<CloudCredentials>(
      context: context,
      barrierDismissible: false,
      builder: (context) => TelegramLoginDialog(provider: provider),
    );
  } else if (provider is GuangyaProvider) {
    credentials = await showDialog<CloudCredentials>(
      context: context,
      barrierDismissible: false,
      builder: (context) =>
          GuangyaOAuthLoginDialog(provider: provider, client: client),
    );
  } else if (provider is Yun139Provider) {
    credentials = await showDialog<CloudCredentials>(
      context: context,
      barrierDismissible: false,
      builder: (context) =>
          CloudSmsLoginDialog(provider: provider, client: client),
    );
  } else if (provider is SelfHostedProvider) {
    // 自建网盘走 DsPlayer 式账号 sheet（类型/地址/账号/高级项/
    // 测试），sheet 内可切类型，保存落到所选类型名下。
    final result = await showSelfHostedSheet(
      context,
      initialType: provider.type,
      client: client,
      store: store,
    );
    if (result == null) return false;
    await store.save(result.providerId, result.credentials);
    await CloudDriveStations.refresh(store);
    return true;
  } else {
    QrLoginSession session;
    try {
      session = await provider.startQrLogin(client);
    } catch (e) {
      onError?.call(cloudDriveErrorMessage(e, '获取二维码失败，请检查网络后重试'));
      return false;
    }
    if (!context.mounted) return false;
    credentials = await showDialog<CloudCredentials>(
      context: context,
      barrierDismissible: false,
      builder: (context) => CloudQrLoginDialog(
        provider: provider,
        session: session,
        client: client,
      ),
    );
  }
  if (credentials == null) return false;
  await store.save(provider.id, credentials);
  await CloudDriveStations.refresh(store);
  return true;
}

/// 申请口径：用户先在光鸭开放平台（app.guangyapan.com/pan/docs/open-api）
/// 申请开发者应用，拿到 Client ID 并登记 redirect_uri，再到这里填入；
/// 壳内不内置 Client ID、不编造默认值，空着点授权会直接提示先填。
/// 流程：填 Client ID + redirect_uri →「打开授权页」在内嵌 WebView 里
/// 打开 www.guangyapan.com/oauth/，用户登录并确认授权后，WebView 拦截
/// 跳回 redirect_uri 的请求、校验 state、取 code 换 Token；换到 Token
/// 后再调一次 get_user_info 拿昵称当凭证 label。code_verifier 只存在
/// 弹窗这次流程的内存里，换成功后立即丢弃（文档 5.1/5.3 要求）。
/// 兜底两条：① 授权页在外部浏览器完成时，从浏览器地址栏复制 code 粘贴
/// 到「授权码」栏再点换取（粘贴的 code 不校验 state，地址栏里的 state
/// 可自行核对）；② 已有 refresh_token 时直接粘贴登录（先刷新再验活）。
/// Device Code 路不走：取码要接入方应用服务器用 sign_secret 签名，
/// App 内没有服务器、没有密钥，弹窗里如实写明、不提供假入口。
class GuangyaOAuthLoginDialog extends StatefulWidget {
  const GuangyaOAuthLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final GuangyaProvider provider;
  final http.Client client;

  @override
  State<GuangyaOAuthLoginDialog> createState() =>
      GuangyaOAuthLoginDialogState();
}

class GuangyaOAuthLoginDialogState extends State<GuangyaOAuthLoginDialog> {
  final _clientIdController = TextEditingController();
  final _redirectUriController = TextEditingController();
  final _codeController = TextEditingController();
  final _refreshTokenController = TextEditingController();
  String _status =
      '先在光鸭开放平台申请开发者应用（app.guangyapan.com/pan/docs/open-api），拿到 Client ID 并登记回调地址，再到这里登录。sign_secret 只放你自己的服务器，绝不要填进 App。';
  String _codeVerifier = '';
  bool _busy = false;

  @override
  void dispose() {
    _clientIdController.dispose();
    _redirectUriController.dispose();
    _codeController.dispose();
    _refreshTokenController.dispose();
    super.dispose();
  }

  String get _clientId => _clientIdController.text.trim();
  String get _redirectUri => _redirectUriController.text.trim();

  /// 换到 Token 后补一次账号信息拿昵称当凭证 label；昵称拿不到
  /// 也不挡登录（label 为空时登入中心只显示“已登录”）。
  Future<CloudCredentials> _withLabel(CloudCredentials credentials) async {
    try {
      final info = await widget.provider.accountInfo(
        widget.client,
        credentials,
      );
      if (info.nickname.isEmpty) return credentials;
      return CloudCredentials(
        fields: credentials.fields,
        savedAtMs: credentials.savedAtMs,
        label: info.nickname,
      );
    } catch (_) {
      return credentials;
    }
  }

  Future<void> _exchangeCode(String code) async {
    if (_clientId.isEmpty || _redirectUri.isEmpty) {
      setState(() => _status = '请先填 Client ID 和回调地址（须与平台登记一致）');
      return;
    }
    if (_codeVerifier.isEmpty) {
      setState(() => _status = '本次授权的 PKCE 校验串已失效，请重新点“打开授权页”');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在换取令牌…';
    });
    try {
      final credentials = await widget.provider.exchangeCode(
        widget.client,
        clientId: _clientId,
        code: code.trim(),
        codeVerifier: _codeVerifier,
        redirectUri: _redirectUri,
      );
      // 换成功立即丢弃 code_verifier（文档 5.3 要求）。
      _codeVerifier = '';
      if (!mounted) return;
      Navigator.of(context).pop(await _withLabel(credentials));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '换取令牌失败，请检查网络后重试');
      });
    }
  }

  Future<void> _openAuthPage() async {
    if (_clientId.isEmpty || _redirectUri.isEmpty) {
      setState(() => _status = '请先填 Client ID 和回调地址（须与平台登记一致）');
      return;
    }
    final verifier = guangyaPkceVerifier();
    final state = guangyaPkceVerifier();
    final url = guangyaAuthorizeUrl(
      clientId: _clientId,
      codeChallenge: guangyaCodeChallenge(verifier),
      redirectUri: _redirectUri,
      state: state,
    );
    _codeVerifier = verifier;
    if (!mounted) return;
    final code = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (_) => GuangyaAuthWebViewPage(
          url: url.toString(),
          redirectUri: _redirectUri,
          expectedState: state,
        ),
      ),
    );
    if (code == null || code.isEmpty || !mounted) return;
    await _exchangeCode(code);
  }

  Future<void> _loginWithRefreshToken() async {
    final refreshToken = _refreshTokenController.text.trim();
    if (_clientId.isEmpty) {
      setState(() => _status = '粘贴 refresh_token 登录也要先填 Client ID');
      return;
    }
    if (refreshToken.isEmpty) {
      setState(() => _status = '请先粘贴 refresh_token');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在刷新并验证令牌…';
    });
    try {
      final credentials = await widget.provider.credentialsFromRefreshToken(
        widget.client,
        clientId: _clientId,
        refreshToken: refreshToken,
        redirectUri: _redirectUri,
      );
      if (credentials == null) {
        throw CloudDriveException('refresh_token 无效或已过期，换取凭证失败');
      }
      if (!mounted) return;
      Navigator.of(context).pop(await _withLabel(credentials));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '登录失败，请检查网络后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('登录光鸭云盘（OAuth 授权）'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_status),
            const SizedBox(height: 12),
            TextField(
              controller: _clientIdController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'Client ID（开发者应用 ID）',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _redirectUriController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '回调地址 redirect_uri（须与平台登记一致）',
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _busy ? null : _openAuthPage,
                child: const Text('打开授权页'),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _codeController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '授权码 code（外部浏览器完成授权后粘贴）',
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _exchangeCode(_codeController.text),
                child: const Text('用授权码换取令牌'),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _refreshTokenController,
              maxLines: 2,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'refresh_token（已有令牌时粘贴登录）',
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: _busy ? null : _loginWithRefreshToken,
                child: const Text('用 refresh_token 登录'),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '说明：Device 设备码授权要你自己的服务器用 sign_secret 签名才能取码，App 里没有这一步，本版不走该路；写能力（建夹/移动）需平台为应用开通，未开通会如实报错。',
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

/// 光鸭 OAuth 授权内嵌页：打开授权页，用户在页内登录并确认授权；
/// 平台回调 redirect_uri 时拦截该次导航、校验 state、取 code 返回。
/// 拦截不到（redirect_uri 不可达）时用户也可以自己从地址栏复制
/// code 回弹窗粘贴，不卡死。
class GuangyaAuthWebViewPage extends StatefulWidget {
  const GuangyaAuthWebViewPage({
    super.key,
    required this.url,
    required this.redirectUri,
    required this.expectedState,
  });

  final String url;
  final String redirectUri;
  final String expectedState;

  @override
  State<GuangyaAuthWebViewPage> createState() => GuangyaAuthWebViewPageState();
}

class GuangyaAuthWebViewPageState extends State<GuangyaAuthWebViewPage> {
  late final WebViewController _controller;
  String _status = '请在页内登录光鸭账号并确认授权。';

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (request.url.startsWith(widget.redirectUri)) {
              try {
                final code = guangyaParseCallbackQuery(
                  Uri.parse(request.url).queryParameters,
                  widget.expectedState,
                );
                Navigator.of(context).pop(code);
              } on CloudDriveException catch (e) {
                setState(() => _status = e.message);
              }
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onWebResourceError: (error) {
            // 回调地址本身可能不可达（登记的是占位地址时）：只要
            // 导航请求已拦截到 code 就走通了；这里只提示，不自动关页。
            if (mounted) {
              setState(
                () => _status =
                    '页面加载失败（${error.errorCode}）：若已完成授权，请从浏览器地址栏复制 code 回弹窗粘贴。',
              );
            }
          },
        ),
      );
    unawaited(_controller.loadRequest(Uri.parse(widget.url)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('光鸭授权')),
      body: Column(
        children: [
          Expanded(child: WebViewWidget(controller: _controller)),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(_status),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消授权'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 手动粘贴凭证登录（扫码之外的兜底）：阿里粘 refresh_token
/// 换凭证，其余粘整串 Cookie。成功返回 true；失败经 [onError]
/// 报原因，空输入/取消返回 false 不报错。

/// 115 登录方式选择：六种全露出可点，选哪种走哪种既有
/// 弹窗（扫码走 [startCloudDriveLogin] 本体关选择器）。
Future<bool> _startPan115LoginChooser(
  BuildContext context, {
  required Pan115Provider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) async {
  final method = await showDialog<String>(
    context: context,
    builder: (context) => XpAlertDialog(
      title: const Text('115网盘登录'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (key, label) in const [
            ('qr', '扫码登录'),
            ('password', '账号密码登录'),
            ('sms', '短信验证码登录'),
            ('open', '开放平台 OAuth'),
            ('tv', '电视端登录（扫码）'),
            ('manual', '手动粘贴凭证'),
          ])
            ListTile(
              key: ValueKey('pan115-login-method-$key'),
              title: Text(label),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).pop(key),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    ),
  );
  if (method == null || !context.mounted) return false;
  return switch (method) {
    'password' => startPan115PasswordLogin(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
    ),
    'sms' => startPan115SmsLogin(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
    ),
    'open' => startPan115OpenLogin(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
    ),
    'tv' => startPan115TvCodeLogin(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
    ),
    'manual' => startCloudDriveManualLogin(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
    ),
    _ => startCloudDriveLogin(
      context,
      provider: provider,
      client: client,
      store: store,
      onError: onError,
      pan115Chooser: false,
    ),
  };
}

/// 手动粘贴凭证登录（扫码之外的兜底）：阿里粘 refresh_token
/// 换凭证，其余粘整串 Cookie。成功返回 true；失败经 [onError]
/// 报原因，空输入/取消返回 false 不报错。
Future<bool> startCloudDriveManualLogin(
  BuildContext context, {
  required CloudDriveProvider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) async {
  final controller = TextEditingController();
  final isAliyun = provider.id == 'aliyun';
  final isPikPak = provider is PikPakProvider;
  final pasted = await showDialog<String>(
    context: context,
    builder: (context) => XpAlertDialog(
      title: Text('手动登录${provider.displayName}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isAliyun
                ? '粘贴 refresh_token（从阿里云盘网页版登录态里取）。'
                : isPikPak
                ? '粘贴 refresh_token（PikPak 网页版登录后从浏览器存储里取；邮箱登录触发滑块时用这个兜底）。'
                : '粘贴登录后的 Cookie（从浏览器/抓包里取整串 Cookie）。',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: controller,
            maxLines: 4,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: '粘贴到这里',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(controller.text.trim()),
          child: const Text('保存'),
        ),
      ],
    ),
  );
  if (pasted == null || pasted.isEmpty) return false;
  try {
    if (isPikPak) {
      final credentials = await provider.credentialsFromRefreshToken(
        client,
        pasted,
      );
      await store.save(provider.id, credentials);
    } else if (isAliyun) {
      final aliyun = provider as AliyunProvider;
      final credentials = await aliyun.credentialsFromRefreshToken(
        client,
        pasted,
      );
      if (credentials == null) {
        throw CloudDriveException('refresh_token 无效，换取凭证失败');
      }
      await store.save(provider.id, credentials);
    } else if (provider is Pan115Provider) {
      // 115 手动 Cookie 与扫码路同口径：规范化 + 验活，
      // 残缺/过期凭证当场报错不落盘。
      final normalized = normalizePan115Cookie(pasted);
      if (normalized == null) {
        throw CloudDriveException('Cookie 不完整（缺 UID/CID/SEID），请粘贴整串');
      }
      final verdict = await provider.validateCookies(
        client,
        CloudCredentials(fields: {'cookie': normalized}, savedAtMs: 0),
      );
      if (verdict == Pan115CookieVerdict.expired) {
        throw CloudDriveException('Cookie 已过期或无效，请重新取整串');
      }
      if (verdict == Pan115CookieVerdict.networkError) {
        throw CloudDriveException('Cookie 验活时网络异常，请稍后重试');
      }
      await store.save(
        provider.id,
        CloudCredentials(
          fields: {'cookie': normalized},
          savedAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    } else {
      await store.save(
        provider.id,
        CloudCredentials(
          fields: {'cookie': pasted},
          savedAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
  } catch (e) {
    onError?.call('保存失败：$e');
    return false;
  }
  await CloudDriveStations.refresh(store);
  return true;
}

/// 115 登录的瞬时网络错（轮询可重试）：连接被断/重置、Socket/Http
/// 层错误、请求超时。其余异常不是网络抖动，不重试，立即判失败。
bool isTransientCloudPollError(Object error) {
  return error is TimeoutException ||
      error is SocketException ||
      error is HttpException ||
      error is http.ClientException;
}

/// 115 五种登录的共享收尾：弹窗返回凭证后落盘 + 刷新站表。
Future<bool> _savePan115Credentials(
  BuildContext context, {
  required Pan115Provider provider,
  required CloudCredentialStore store,
  required Widget Function(BuildContext context) dialogBuilder,
}) async {
  final credentials = await showDialog<CloudCredentials>(
    context: context,
    barrierDismissible: false,
    builder: dialogBuilder,
  );
  if (credentials == null) return false;
  await store.save(provider.id, credentials);
  await CloudDriveStations.refresh(store);
  return true;
}

/// 115 账号密码登录入口：弹窗走完账号密码（+短信二步）全程。
/// 成功落盘并刷新站表后返回 true；失败经 [onError] 报原因。
Future<bool> startPan115PasswordLogin(
  BuildContext context, {
  required Pan115Provider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) {
  return _savePan115Credentials(
    context,
    provider: provider,
    store: store,
    dialogBuilder: (context) =>
        Pan115PasswordLoginDialog(provider: provider, client: client),
  );
}

/// 115 手机号验证码登录入口。
Future<bool> startPan115SmsLogin(
  BuildContext context, {
  required Pan115Provider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) {
  return _savePan115Credentials(
    context,
    provider: provider,
    store: store,
    dialogBuilder: (context) =>
        Pan115SmsLoginDialog(provider: provider, client: client),
  );
}

/// 115 官方开放平台 OAuth 登录入口（扫码授权 / 粘贴 refresh_token）。
Future<bool> startPan115OpenLogin(
  BuildContext context, {
  required Pan115Provider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) {
  return _savePan115Credentials(
    context,
    provider: provider,
    store: store,
    dialogBuilder: (context) =>
        Pan115OpenLoginDialog(provider: provider, client: client),
  );
}

/// 115 电视端登录码登录入口（壳出 5 位码，手机 App 设备管理里输入）。
Future<bool> startPan115TvCodeLogin(
  BuildContext context, {
  required Pan115Provider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) {
  return _savePan115Credentials(
    context,
    provider: provider,
    store: store,
    dialogBuilder: (context) =>
        Pan115TvCodeLoginDialog(provider: provider, client: client),
  );
}

/// 115 账号密码登录弹窗：账号 + 密码登录；账号开了二次验证时自动
/// 转短信二步（发码 → 输码校验），全程在同一个弹窗里完成。
class Pan115PasswordLoginDialog extends StatefulWidget {
  const Pan115PasswordLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final Pan115Provider provider;
  final http.Client client;

  @override
  State<Pan115PasswordLoginDialog> createState() =>
      _Pan115PasswordLoginDialogState();
}

class _Pan115PasswordLoginDialogState extends State<Pan115PasswordLoginDialog> {
  final _accountController = TextEditingController();
  final _passwordController = TextEditingController();
  final _codeController = TextEditingController();
  Timer? _cooldownTimer;
  int _cooldownSeconds = 0;
  bool _busy = false;
  bool _smsSent = false;
  bool _needsTwoStep = false;
  String _twoStepUserId = '';
  String _twoStepCodeId = '';
  String _twoStepSsoMode = '';
  String _status = '输入 115 账号和密码登录。';

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _accountController.dispose();
    _passwordController.dispose();
    _codeController.dispose();
    super.dispose();
  }

  void _startCooldown() {
    _cooldownTimer?.cancel();
    setState(() => _cooldownSeconds = 60);
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_cooldownSeconds <= 1) {
        timer.cancel();
        setState(() => _cooldownSeconds = 0);
      } else {
        setState(() => _cooldownSeconds--);
      }
    });
  }

  Future<void> _login() async {
    final account = _accountController.text.trim();
    final password = _passwordController.text;
    if (account.isEmpty || password.isEmpty) {
      setState(() => _status = '请先输入账号和密码');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在登录…';
    });
    final ({
      bool ok,
      CloudCredentials? credentials,
      bool needsTwoStep,
      String userId,
      String codeId,
      String ssoMode,
      String message,
    })
    result;
    try {
      result = await widget.provider.loginWithPassword(
        widget.client,
        account,
        password,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '登录失败：${cloudDriveErrorMessage(e, '请检查网络后重试')}';
      });
      return;
    }
    if (!mounted) return;
    if (result.ok && result.credentials != null) {
      Navigator.of(context).pop(result.credentials);
      return;
    }
    if (result.needsTwoStep) {
      setState(() {
        _busy = false;
        _needsTwoStep = true;
        _twoStepUserId = result.userId;
        _twoStepCodeId = result.codeId;
        _twoStepSsoMode = result.ssoMode;
        _status = result.message;
      });
      return;
    }
    setState(() {
      _busy = false;
      _status = result.message;
    });
  }

  Future<void> _sendSms() async {
    setState(() {
      _busy = true;
      _status = '正在发送验证码…';
    });
    try {
      final result = await widget.provider.sendTwoStepSms(
        widget.client,
        _twoStepUserId,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _smsSent = true;
        if (result.codeId.isNotEmpty) _twoStepCodeId = result.codeId;
        if (result.ssoMode.isNotEmpty) _twoStepSsoMode = result.ssoMode;
        _status = result.ok ? result.message : '发送失败：${result.message}';
      });
      if (result.ok) _startCooldown();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '发送失败：${cloudDriveErrorMessage(e, '请检查网络后重试')}';
      });
    }
  }

  Future<void> _verifySms() async {
    final code = _codeController.text.trim();
    if (code.isEmpty) {
      setState(() => _status = '请先输入短信验证码');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在验证…';
    });
    try {
      final credentials = await widget.provider.verifyTwoStepSms(
        widget.client,
        userId: _twoStepUserId,
        code: code,
        codeId: _twoStepCodeId,
        ssoMode: _twoStepSsoMode,
      );
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '短信验证失败，请重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('115 账号密码登录'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!_needsTwoStep) ...[
              TextField(
                controller: _accountController,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: '115 账号',
                  hintText: '手机号 / 邮箱 / 用户名',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _passwordController,
                obscureText: true,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: '密码',
                ),
              ),
            ] else ...[
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _codeController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        labelText: '短信验证码',
                        hintText: '6 位数字',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: (_busy || _cooldownSeconds > 0)
                        ? null
                        : _sendSms,
                    child: Text(
                      _cooldownSeconds > 0 ? '$_cooldownSeconds 秒后重发' : '获取验证码',
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Text(_status),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy
              ? null
              : (_needsTwoStep ? (_smsSent ? _verifySms : null) : _login),
          child: Text(_needsTwoStep ? '验证并登录' : '登录'),
        ),
      ],
    );
  }
}

/// 115 手机号验证码登录弹窗：手机号 + 获取验证码 + 验证码 + 登录。
/// 发短信后 60 秒内不重复发送，避免连点刷接口。
/// 口径：该路走与二次验证同一对接口（见 provider 注释），若服务端
/// 提示账号未绑定，请改用扫码或账号密码登录。
class Pan115SmsLoginDialog extends StatefulWidget {
  const Pan115SmsLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final Pan115Provider provider;
  final http.Client client;

  @override
  State<Pan115SmsLoginDialog> createState() => _Pan115SmsLoginDialogState();
}

class _Pan115SmsLoginDialogState extends State<Pan115SmsLoginDialog> {
  final _phoneController = TextEditingController();
  final _codeController = TextEditingController();
  Timer? _cooldownTimer;
  int _cooldownSeconds = 0;
  bool _busy = false;
  bool _smsSent = false;
  String _codeId = '';
  String _ssoMode = '';
  String _status = '输入手机号获取验证码登录；若提示账号未绑定，请改用扫码或账号密码登录。';

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _phoneController.dispose();
    _codeController.dispose();
    super.dispose();
  }

  void _startCooldown() {
    _cooldownTimer?.cancel();
    setState(() => _cooldownSeconds = 60);
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_cooldownSeconds <= 1) {
        timer.cancel();
        setState(() => _cooldownSeconds = 0);
      } else {
        setState(() => _cooldownSeconds--);
      }
    });
  }

  Future<void> _sendSms() async {
    final phone = _phoneController.text.trim();
    if (phone.isEmpty) {
      setState(() => _status = '请先输入手机号');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在发送验证码…';
    });
    try {
      final result = await widget.provider.sendSmsCode(widget.client, phone);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _smsSent = result.ok;
        _codeId = result.codeId;
        _ssoMode = result.ssoMode;
        _status = result.ok ? result.message : '发送失败：${result.message}';
      });
      if (result.ok) _startCooldown();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '发送失败：${cloudDriveErrorMessage(e, '请检查网络后重试')}';
      });
    }
  }

  Future<void> _login() async {
    final phone = _phoneController.text.trim();
    final code = _codeController.text.trim();
    if (phone.isEmpty || code.isEmpty) {
      setState(() => _status = '请先输入手机号和验证码');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在登录…';
    });
    try {
      final credentials = await widget.provider.loginWithSmsCode(
        widget.client,
        phone: phone,
        code: code,
        codeId: _codeId,
        ssoMode: _ssoMode,
      );
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '登录失败，请重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('115 手机号验证码登录'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _phoneController,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '手机号',
                hintText: '11 位手机号',
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _codeController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '短信验证码',
                      hintText: '6 位数字',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: (_busy || _cooldownSeconds > 0) ? null : _sendSms,
                  child: Text(
                    _cooldownSeconds > 0 ? '$_cooldownSeconds 秒后重发' : '获取验证码',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(_status),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: (_busy || !_smsSent) ? null : _login,
          child: const Text('登录'),
        ),
      ],
    );
  }
}

/// 115 官方开放平台 OAuth 登录弹窗：两种方式——扫码授权（取设备码
/// → 115 App 扫码确认 → 换令牌）、粘贴 refresh_token（刷新 + 验活）。
class Pan115OpenLoginDialog extends StatefulWidget {
  const Pan115OpenLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final Pan115Provider provider;
  final http.Client client;

  @override
  State<Pan115OpenLoginDialog> createState() => _Pan115OpenLoginDialogState();
}

class _Pan115OpenLoginDialogState extends State<Pan115OpenLoginDialog> {
  final _appIdController = TextEditingController(
    text: Pan115Provider.openAppIdDefault,
  );
  final _refreshTokenController = TextEditingController();
  Timer? _timer;
  QrLoginSession? _session;
  String _verifier = '';
  bool _busy = false;
  bool _failed = false;
  bool _pasteMode = false;
  int _consecutivePollFailures = 0;
  bool _pollInFlight = false;
  String _status = '输入开放平台 AppID，获取授权码后用 115 App 扫码确认。';

  @override
  void dispose() {
    _timer?.cancel();
    _appIdController.dispose();
    _refreshTokenController.dispose();
    super.dispose();
  }

  Future<void> _startDeviceCode() async {
    final clientId = _appIdController.text.trim();
    if (clientId.isEmpty) {
      setState(() => _status = '请先输入 AppID');
      return;
    }
    setState(() {
      _busy = true;
      _failed = false;
      _session = null;
      _status = '正在获取授权码…';
    });
    try {
      final code = await widget.provider.startOpenDeviceCode(
        widget.client,
        clientId,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _verifier = code.verifier;
        _session = QrLoginSession(
          qrContent: code.qrcode,
          qrImageUrl: '',
          message: '请用 115 App 扫码确认授权',
          state: {'uid': code.uid, 'time': code.time, 'sign': code.sign},
          expiresAt: code.expiresAt,
        );
        _status = '请用 115 App 扫码确认授权';
      });
      _startPolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _failed = true;
        _status = cloudDriveErrorMessage(e, '获取授权码失败，请检查网络后重试');
      });
    }
  }

  void _startPolling() {
    _timer?.cancel();
    _consecutivePollFailures = 0;
    _pollInFlight = false;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _pollOnce());
  }

  Future<void> _pollOnce() async {
    final session = _session;
    if (session == null || _pollInFlight) return;
    if (DateTime.now().isAfter(session.expiresAt)) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _failed = true;
          _status = '授权码已过期，请重新获取';
        });
      }
      return;
    }
    _pollInFlight = true;
    QrPollResult result;
    try {
      result = await widget.provider.pollOpenDeviceCode(widget.client, session);
    } catch (e) {
      if (!mounted) return;
      if (isTransientCloudPollError(e)) {
        _consecutivePollFailures++;
        if (_consecutivePollFailures >= 5) {
          _timer?.cancel();
          setState(() {
            _failed = true;
            _status = '网络不稳定，获取授权状态失败，请重新获取';
          });
        } else {
          setState(() => _status = '网络波动，正在重试…');
        }
        return;
      }
      _timer?.cancel();
      setState(() {
        _failed = true;
        _status = cloudDriveErrorMessage(e, '获取授权状态失败，请重新获取');
      });
      return;
    } finally {
      _pollInFlight = false;
    }
    if (!mounted) return;
    _consecutivePollFailures = 0;
    switch (result.status) {
      case QrPollStatus.success:
        _timer?.cancel();
        await _exchangeToken();
      case QrPollStatus.expired:
        _timer?.cancel();
        setState(() {
          _failed = true;
          _status = result.message;
        });
      case QrPollStatus.failed:
        _timer?.cancel();
        setState(() {
          _failed = true;
          _status = result.message;
        });
      case QrPollStatus.scanned:
        setState(() => _status = '已扫码，请在 115 App 内确认授权');
      case QrPollStatus.waiting:
        setState(() => _status = result.message);
    }
  }

  Future<void> _exchangeToken() async {
    final session = _session;
    if (session == null) return;
    setState(() {
      _busy = true;
      _status = '已确认，正在换取令牌…';
    });
    try {
      final credentials = await widget.provider.exchangeOpenDeviceCode(
        widget.client,
        session.state['uid'] ?? '',
        _verifier,
        clientId: _appIdController.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _failed = true;
        _status = cloudDriveErrorMessage(e, '换取令牌失败，请重新获取授权码');
      });
    }
  }

  Future<void> _loginWithRefreshToken() async {
    final token = _refreshTokenController.text.trim();
    if (token.isEmpty) {
      setState(() => _status = '请先粘贴 refresh_token');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在换取令牌…';
    });
    try {
      final credentials = await widget.provider.credentialsFromOpenRefreshToken(
        widget.client,
        token,
      );
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '换取令牌失败，请检查 refresh_token');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return XpAlertDialog(
      title: const Text('115 开放平台登录'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() => _pasteMode = false),
                    child: const Text('扫码授权'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() => _pasteMode = true),
                    child: const Text('粘贴 refresh_token'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (!_pasteMode) ...[
              TextField(
                controller: _appIdController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: '开放平台 AppID',
                ),
              ),
              if (session != null) ...[
                const SizedBox(height: 12),
                Center(
                  child: QrCodeWidget(
                    content: session.qrContent,
                    size: 220,
                    fallback: const SizedBox(
                      width: 220,
                      height: 220,
                      child: Center(child: Text('二维码内容过长，无法生成图片')),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Center(
                  child: Text(
                    session.qrContent,
                    style: Theme.of(context).textTheme.bodySmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Text(_status),
            ] else ...[
              TextField(
                controller: _refreshTokenController,
                maxLines: 3,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: 'refresh_token',
                  hintText: '从开放平台授权后得到的 refresh_token',
                ),
              ),
              const SizedBox(height: 12),
              Text(_status),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (!_pasteMode && _failed)
          TextButton(onPressed: _startDeviceCode, child: const Text('重新获取')),
        if (!_pasteMode && !_failed)
          FilledButton(
            onPressed: (_busy || session != null) ? null : _startDeviceCode,
            child: const Text('获取授权码'),
          ),
        if (_pasteMode)
          FilledButton(
            onPressed: _busy ? null : _loginWithRefreshToken,
            child: const Text('登录'),
          ),
      ],
    );
  }
}

/// 115 电视端登录码弹窗：壳显示 5 位登录码，用户在 115 App
/// “生活→设备管理→登录码”里输入确认；服务端本次没下发登录码时
/// 改显示电视端二维码（同一会话，扫码一样能确认），绝不编造号码。
class Pan115TvCodeLoginDialog extends StatefulWidget {
  const Pan115TvCodeLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final Pan115Provider provider;
  final http.Client client;

  @override
  State<Pan115TvCodeLoginDialog> createState() =>
      _Pan115TvCodeLoginDialogState();
}

class _Pan115TvCodeLoginDialogState extends State<Pan115TvCodeLoginDialog> {
  Timer? _timer;
  String _code = '';
  String _qrImageUrl = '';
  QrLoginSession? _session;
  bool _busy = false;
  bool _failed = false;
  int _consecutivePollFailures = 0;
  bool _pollInFlight = false;
  String _status = '正在获取登录码…';

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _failed = false;
      _code = '';
      _qrImageUrl = '';
      _session = null;
      _status = '正在获取登录码…';
    });
    try {
      final tv = await widget.provider.startTvCodeLogin(widget.client);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _code = tv.code;
        _qrImageUrl = tv.qrImageUrl;
        _session = QrLoginSession(
          qrContent: '',
          qrImageUrl: tv.qrImageUrl,
          message: tv.code.isNotEmpty
              ? '请在 115 App 设备管理里输入登录码确认'
              : '请用 115 App 扫码确认',
          state: {'uid': tv.uid, 'time': tv.time, 'sign': tv.sign},
          expiresAt: tv.expiresAt,
        );
        _status = tv.code.isNotEmpty
            ? '请在 115 App“生活→设备管理→登录码”里输入下方 5 位登录码'
            : '本次未下发登录码，请用 115 App 扫码确认（同一会话）';
      });
      _startPolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _failed = true;
        _status = cloudDriveErrorMessage(e, '获取登录码失败，请检查网络后重试');
      });
    }
  }

  void _startPolling() {
    _timer?.cancel();
    _consecutivePollFailures = 0;
    _pollInFlight = false;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _pollOnce());
  }

  Future<void> _pollOnce() async {
    final session = _session;
    if (session == null || _pollInFlight) return;
    if (DateTime.now().isAfter(session.expiresAt)) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _failed = true;
          _status = '登录码已过期，请重新获取';
        });
      }
      return;
    }
    _pollInFlight = true;
    QrPollResult result;
    try {
      result = await widget.provider.pollTvCodeLogin(widget.client, session);
    } catch (e) {
      if (!mounted) return;
      if (isTransientCloudPollError(e)) {
        _consecutivePollFailures++;
        if (_consecutivePollFailures >= 5) {
          _timer?.cancel();
          setState(() {
            _failed = true;
            _status = '网络不稳定，获取登录状态失败，请重新获取';
          });
        } else {
          setState(() => _status = '网络波动，正在重试…');
        }
        return;
      }
      _timer?.cancel();
      setState(() {
        _failed = true;
        _status = cloudDriveErrorMessage(e, '获取登录状态失败，请重新获取');
      });
      return;
    } finally {
      _pollInFlight = false;
    }
    if (!mounted) return;
    _consecutivePollFailures = 0;
    switch (result.status) {
      case QrPollStatus.success:
        _timer?.cancel();
        Navigator.of(context).pop(result.credentials);
      case QrPollStatus.expired:
        _timer?.cancel();
        setState(() {
          _failed = true;
          _status = result.message;
        });
      case QrPollStatus.failed:
        _timer?.cancel();
        setState(() {
          _failed = true;
          _status = result.message;
        });
      case QrPollStatus.scanned:
        setState(() => _status = '已确认一半，请在 115 App 内完成登录码确认');
      case QrPollStatus.waiting:
        setState(() => _status = result.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('115 电视端登录码'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_code.isNotEmpty) ...[
              Text(
                _code,
                style: const TextStyle(
                  fontSize: 44,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 12,
                ),
              ),
              const SizedBox(height: 12),
            ] else if (_qrImageUrl.isNotEmpty) ...[
              Image.network(
                _qrImageUrl,
                width: 220,
                height: 220,
                errorBuilder: (_, _, _) => const SizedBox(
                  width: 220,
                  height: 220,
                  child: Center(child: Text('二维码图片加载失败')),
                ),
              ),
              const SizedBox(height: 12),
            ],
            Text(_status, textAlign: TextAlign.center),
          ],
        ),
      ),
      actions: [
        if (_failed) TextButton(onPressed: _start, child: const Text('重新获取')),
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

/// 移动云盘刷新登录态。成功返回 true；失败经 [onError] 报原因。
Future<bool> refreshCloudDriveCredentials({
  required Yun139Provider provider,
  required http.Client client,
  required CloudCredentialStore store,
  void Function(String message)? onError,
}) async {
  final current = store.load(provider.id);
  if (current == null) return false;
  try {
    final refreshed = await provider.refreshCredentials(client, current);
    await store.save(provider.id, refreshed);
    await CloudDriveStations.refresh(store);
    return true;
  } catch (e) {
    onError?.call('刷新失败：$e，请清除后重新登录');
    return false;
  }
}

/// 退出一家网盘：清凭证 + 刷新站表。确认弹窗由调用方负责。
Future<void> logoutCloudDrive(
  CloudCredentialStore store,
  String providerId,
) async {
  await store.clear(providerId);
  await CloudDriveStations.refresh(store);
}

/// 扫码流程里给用户看的错误文案：网盘侧抛的中文说明（[CloudDriveException]，
/// 文案是写死的中文、不含地址）直接显示；其余异常一律用干净的通用文案，
/// 绝不把异常原文（可能含完整请求地址与凭证参数）显示出来。
String cloudDriveErrorMessage(Object error, String fallback) =>
    error is CloudDriveException ? error.message : fallback;

/// 扫码登录弹窗：二维码 + 轮询 + 过期重取 + 内容链接复制。
class CloudQrLoginDialog extends StatefulWidget {
  const CloudQrLoginDialog({
    super.key,
    required this.provider,
    required this.session,
    required this.client,
  });

  final CloudDriveProvider provider;
  final QrLoginSession session;
  final http.Client client;

  @override
  State<CloudQrLoginDialog> createState() => CloudQrLoginDialogState();
}

class CloudQrLoginDialogState extends State<CloudQrLoginDialog> {
  /// 连续瞬时网络失败达到这么多次才判失败（轮询间隔 2 秒，5 次约
  /// 10 秒，盖住一次网络抖动；超过就是真断网，没必要再等）。
  static const _maxConsecutivePollFailures = 5;

  Timer? _timer;
  String _status = '';
  bool _expired = false;
  bool _failed = false;
  QrLoginSession? _currentSession;
  int _consecutivePollFailures = 0;

  /// 一次轮询请求在途时跳过后续 tick：请求超时 20 秒、tick 间隔
  /// 2 秒，不加这个网络一挂就会叠起一串并发请求。
  bool _pollInFlight = false;

  @override
  void initState() {
    super.initState();
    _currentSession = widget.session;
    _status = widget.session.message;
    _startPolling();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startPolling() {
    _timer?.cancel();
    _consecutivePollFailures = 0;
    _pollInFlight = false;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _pollOnce());
  }

  Future<void> _pollOnce() async {
    final session = _currentSession;
    if (session == null || _pollInFlight) return;
    if (DateTime.now().isAfter(session.expiresAt)) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _expired = true;
          _status = '二维码已过期，请重新获取';
        });
      }
      return;
    }
    _pollInFlight = true;
    QrPollResult result;
    try {
      result = await widget.provider.pollQrLogin(widget.client, session);
    } catch (e) {
      if (!mounted) return;
      // 瞬时网络错（连接被断/重置/超时）不终结轮询：继续等下一个
      // tick，只提示“正在重试”；连续失败到上限才判失败。一次抖动
      // 就停轮询是 2026-11-18 用户手机上 115 扫码报障的根因。
      if (_isTransientPollError(e)) {
        _consecutivePollFailures++;
        if (_consecutivePollFailures >= _maxConsecutivePollFailures) {
          _timer?.cancel();
          setState(() {
            _failed = true;
            _status = '网络不稳定，获取扫码状态失败，请重新获取';
          });
        } else {
          setState(() {
            _status = '网络波动，正在重试…';
          });
        }
        return;
      }
      _timer?.cancel();
      setState(() {
        _failed = true;
        _status = cloudDriveErrorMessage(e, '获取扫码状态失败，请重新获取');
      });
      return;
    } finally {
      _pollInFlight = false;
    }
    if (!mounted) return;
    // 拿到任何一次正常结果都清零：只数“连续”失败。
    _consecutivePollFailures = 0;
    switch (result.status) {
      case QrPollStatus.success:
        _timer?.cancel();
        Navigator.of(context).pop(result.credentials);
      case QrPollStatus.expired:
        _timer?.cancel();
        setState(() {
          _expired = true;
          _status = result.message;
        });
      case QrPollStatus.failed:
        _timer?.cancel();
        setState(() {
          _failed = true;
          _status = result.message;
        });
      case QrPollStatus.scanned:
        setState(() => _status = '已扫码，请在 ${widget.provider.appName} 内确认登录');
      case QrPollStatus.waiting:
        setState(() => _status = result.message);
    }
  }

  /// 轮询里可重试的瞬时网络错：连接被断/重置（http 客户端包成
  /// [http.ClientException]，用户截图里就是这一种）、Socket/Http 层
  /// 错误、请求超时。其余异常（返回解析失败、不支持的操作等）不是
  /// 网络抖动，不重试，立即判失败。
  bool _isTransientPollError(Object error) {
    return error is TimeoutException ||
        error is SocketException ||
        error is HttpException ||
        error is http.ClientException;
  }

  Future<void> _refreshQr() async {
    setState(() {
      _expired = false;
      _failed = false;
      _status = '正在获取二维码…';
    });
    try {
      final session = await widget.provider.startQrLogin(widget.client);
      if (!mounted) return;
      setState(() {
        _currentSession = session;
        _status = session.message;
      });
      _startPolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _status = cloudDriveErrorMessage(e, '获取二维码失败，请检查网络后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _currentSession ?? widget.session;
    final qr = session.qrImageUrl.isNotEmpty
        ? Image.network(
            session.qrImageUrl,
            width: 220,
            height: 220,
            errorBuilder: (_, _, _) => const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: Text('二维码图片加载失败')),
            ),
          )
        : QrCodeWidget(
            content: session.qrContent,
            size: 220,
            fallback: const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: Text('二维码内容过长，无法生成图片，请复制链接')),
            ),
          );
    return XpAlertDialog(
      title: Text('${widget.provider.displayName}扫码登录'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            qr,
            const SizedBox(height: 12),
            Text(_status, textAlign: TextAlign.center),
            if (session.qrContent.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                session.qrContent,
                style: Theme.of(context).textTheme.bodySmall,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              TextButton(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: session.qrContent));
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('二维码链接已复制')));
                },
                child: const Text('复制二维码链接'),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (_expired || _failed)
          TextButton(onPressed: _refreshQr, child: const Text('重新获取')),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

/// 移动云盘短信登录弹窗：手机号 + 获取验证码 + 验证码 + 登录。
///
/// 触发风控时打开内嵌滑块页（[CloudCaptchaWebViewPage]），用户在页内完成
/// 滑块后返回本弹窗等短信、输验证码登录；登录时带上发短信时返回的
/// 滑块头。发短信后 60 秒内不重复发送，避免连点刷接口。
class CloudSmsLoginDialog extends StatefulWidget {
  const CloudSmsLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final Yun139Provider provider;
  final http.Client client;

  @override
  State<CloudSmsLoginDialog> createState() => CloudSmsLoginDialogState();
}

class CloudSmsLoginDialogState extends State<CloudSmsLoginDialog> {
  final _phoneController = TextEditingController();
  final _codeController = TextEditingController();
  Timer? _cooldownTimer;
  int _cooldownSeconds = 0;
  bool _busy = false;
  bool _smsSent = false;
  String _status = '输入手机号获取验证码，触发验证时会打开滑块页。';
  Map<String, String> _sliderHeaders = const {};

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _phoneController.dispose();
    _codeController.dispose();
    super.dispose();
  }

  void _startCooldown() {
    _cooldownTimer?.cancel();
    setState(() => _cooldownSeconds = 60);
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_cooldownSeconds <= 1) {
        timer.cancel();
        setState(() => _cooldownSeconds = 0);
      } else {
        setState(() => _cooldownSeconds--);
      }
    });
  }

  Future<void> _sendSms() async {
    final phone = _phoneController.text.trim();
    if (phone.isEmpty) {
      setState(() => _status = '请先输入手机号');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在发送验证码…';
    });
    Yun139SmsResult result;
    try {
      result = await widget.provider.sendSms(widget.client, phone);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '发送失败：$e';
      });
      return;
    }
    if (!mounted) return;
    if (result.requiresCaptcha) {
      setState(() {
        _busy = false;
        _status = '需要完成滑块验证，正在打开验证页…';
      });
      final completed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => CloudCaptchaWebViewPage(url: result.captchaUrl),
        ),
      );
      if (!mounted) return;
      if (completed == true) {
        setState(() {
          _sliderHeaders = result.sliderHeaders;
          _smsSent = true;
          _status = '滑块已完成，请查收短信验证码并输入，60 秒后可重发。';
        });
        _startCooldown();
      } else {
        setState(() => _status = '滑块验证未完成，请重新获取验证码。');
      }
      return;
    }
    setState(() {
      _busy = false;
      _smsSent = true;
      _status = result.message;
    });
    _startCooldown();
  }

  Future<void> _login() async {
    setState(() {
      _busy = true;
      _status = '正在登录…';
    });
    try {
      final credentials = await widget.provider.loginWithSms(
        widget.client,
        _phoneController.text,
        _codeController.text,
        sliderHeaders: _sliderHeaders,
      );
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '登录失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('移动云盘短信登录'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _phoneController,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '手机号',
                hintText: '11 位移动手机号',
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _codeController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: '短信验证码',
                      hintText: '6 位数字',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: (_busy || _cooldownSeconds > 0) ? null : _sendSms,
                  child: Text(
                    _cooldownSeconds > 0 ? '$_cooldownSeconds 秒后重发' : '获取验证码',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(_status),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: (_busy || !_smsSent) ? null : _login,
          child: const Text('登录'),
        ),
      ],
    );
  }
}

/// 滑块验证内嵌页：最小 WebView（与清关桥同款 WebViewController 用法，
/// 不复用清关页——那页绑的是 cf_clearance 回填逻辑，与滑块无关）。
///
/// 滑块完成没有可监听的可靠信号（源头前端也是 iframe + 用户自行返回
/// 等短信），所以这里不猜“完成了”：用户在页内完成滑块后自己点
/// “我已完成验证”返回；点返回不代表服务端已通过，短信没来就重发。
class CloudCaptchaWebViewPage extends StatefulWidget {
  const CloudCaptchaWebViewPage({super.key, required this.url});

  final String url;

  @override
  State<CloudCaptchaWebViewPage> createState() =>
      CloudCaptchaWebViewPageState();
}

class CloudCaptchaWebViewPageState extends State<CloudCaptchaWebViewPage> {
  late final WebViewController _controller;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted);
    unawaited(_controller.loadRequest(Uri.parse(widget.url)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('滑块验证')),
      body: Column(
        children: [
          Expanded(child: WebViewWidget(controller: _controller)),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('请在上方页面内完成滑块验证，完成后点下面按钮返回，等待短信验证码。'),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.of(context).pop(false),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton(
                          onPressed: () => Navigator.of(context).pop(true),
                          child: const Text('我已完成验证'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 登入中心的网盘账号区：六家各一行（显示名 + 状态 + 登录/退出钮）。
///
/// 状态现读凭证存储：未登录 / 已登录（凭证带 label 昵称时显示
/// 昵称）。登录走 [startCloudDriveLogin] 共享入口，退出走
/// [logoutCloudDrive]（清凭证 + 刷新站表）；动作后重读状态自刷新。
/// 存储与 provider 列表可注入（单测用假存储渲染未登录态）。
class CloudDriveAccountSection extends StatefulWidget {
  const CloudDriveAccountSection({
    super.key,
    this.store,
    this.providers,
    this.titleStyle,
    this.textColor,
    this.subTextColor,
  });

  /// 注入凭证存储（单测用）；为空时走 [CloudDriveFactory] 单例。
  final CloudCredentialStore? store;

  /// 注入网盘列表（单测用）；为空时用六家真实 provider。
  final List<CloudDriveProvider>? providers;

  final TextStyle? titleStyle;
  final Color? textColor;
  final Color? subTextColor;

  @override
  State<CloudDriveAccountSection> createState() =>
      _CloudDriveAccountSectionState();
}

class _CloudDriveAccountSectionState extends State<CloudDriveAccountSection> {
  final _client = http.Client();
  late final List<CloudDriveProvider> _providers =
      widget.providers ?? createCloudDriveProviders();
  CloudCredentialStore? _store;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  Future<void> _init() async {
    final store = widget.store ?? await CloudDriveFactory.credentialStore();
    if (!mounted) return;
    setState(() {
      _store = store;
      _loading = false;
    });
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _login(CloudDriveProvider provider) async {
    final store = _store;
    if (store == null) return;
    final ok = await startCloudDriveLogin(
      context,
      provider: provider,
      client: _client,
      store: store,
      onError: _snack,
    );
    if (!mounted) return;
    if (ok) _snack('${provider.displayName}登录成功，已加入站源列表');
    setState(() {});
  }

  Future<void> _logout(CloudDriveProvider provider) async {
    final store = _store;
    if (store == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => XpAlertDialog(
        title: Text('退出${provider.displayName}？'),
        content: const Text('退出后该网盘会从站源列表里消失，文件本身不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await logoutCloudDrive(store, provider.id);
    if (!mounted) return;
    _snack('已退出${provider.displayName}');
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 8),
          child: Text(
            '网盘账号',
            style:
                widget.titleStyle ??
                const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
          ),
        ),
        if (_loading || store == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Center(child: CircularProgressIndicator()),
          )
        else
          for (final provider in _providers)
            _row(provider, store.load(provider.id)),
      ],
    );
  }

  Widget _row(CloudDriveProvider provider, CloudCredentials? credentials) {
    final loggedIn = credentials != null;
    final label = credentials?.label ?? '';
    final textColor = widget.textColor ?? Colors.white;
    final subColor = widget.subTextColor ?? Colors.white70;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  provider.displayName,
                  style: TextStyle(color: textColor, fontSize: 15),
                ),
                const SizedBox(height: 2),
                Text(
                  loggedIn
                      ? (label.isNotEmpty ? '已登录 · $label' : '已登录')
                      : '未登录',
                  style: TextStyle(color: subColor, fontSize: 13),
                ),
              ],
            ),
          ),
          if (loggedIn)
            OutlinedButton(
              onPressed: () => _logout(provider),
              child: const Text('退出'),
            )
          else
            FilledButton(
              onPressed: () => _login(provider),
              child: const Text('登录'),
            ),
        ],
      ),
    );
  }
}

/// PikPak 邮箱登录弹窗：邮箱+密码（用户在 PikPak 绑定邮箱设
/// 密码后自己输，密码只发一次请求、不落盘）。触发滑块时弹窗
/// 内诚实报错，引导关掉后用「手动粘贴凭证」refresh_token 兜底。
class PikPakLoginDialog extends StatefulWidget {
  const PikPakLoginDialog({
    super.key,
    required this.provider,
    required this.client,
  });

  final PikPakProvider provider;
  final http.Client client;

  @override
  State<PikPakLoginDialog> createState() => _PikPakLoginDialogState();
}

class _PikPakLoginDialogState extends State<PikPakLoginDialog> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  String _status = '';

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '正在登录…';
    });
    try {
      final credentials = await widget.provider.loginWithEmail(
        widget.client,
        email: _email.text,
        password: _password.text,
      );
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '登录失败，请检查网络后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('邮箱登录PikPak网盘'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '用 PikPak 绑定的邮箱和密码登录（Telegram 登录的账号'
            '先在 PikPak 里绑定邮箱并设密码）。密码只用于这次登录，'
            '不保存；登录后靠令牌保持。免费账号空间小、限速，'
            '播放和离线都可能受限。',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            autofillHints: const [AutofillHints.email],
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: '邮箱',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _password,
            obscureText: true,
            autofillHints: const [AutofillHints.password],
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: '密码',
            ),
            onSubmitted: (_) => _login(),
          ),
          if (_status.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(_status, style: Theme.of(context).textTheme.bodySmall),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : _login,
          child: Text(_busy ? '登录中…' : '登录'),
        ),
      ],
    );
  }
}

/// TG 网盘登录弹窗：api_id/api_hash（自填）+ 手机号验证码 +
/// 两步验证密码。风险提示常驻弹窗（telegramRiskNote）。
class TelegramLoginDialog extends StatefulWidget {
  const TelegramLoginDialog({super.key, required this.provider});

  final TelegramProvider provider;

  @override
  State<TelegramLoginDialog> createState() => _TelegramLoginDialogState();
}

class _TelegramLoginDialogState extends State<TelegramLoginDialog> {
  final _apiId = TextEditingController();
  final _apiHash = TextEditingController();
  final _phone = TextEditingController();
  final _code = TextEditingController();
  final _password = TextEditingController();
  TelegramLoginFlow? _flow;
  bool _busy = false;
  bool _codeSent = false;
  bool _needPassword = false;
  String _status = '';

  @override
  void dispose() {
    _apiId.dispose();
    _apiHash.dispose();
    _phone.dispose();
    _code.dispose();
    _password.dispose();
    unawaited(_flow?.dispose() ?? Future.value());
    super.dispose();
  }

  Future<void> _sendCode() async {
    if (_busy) return;
    final apiId = int.tryParse(_apiId.text.trim()) ?? 0;
    final apiHash = _apiHash.text.trim();
    final phone = _phone.text.trim();
    if (apiId <= 0 || apiHash.isEmpty) {
      setState(() => _status = '先填 api_id 和 api_hash（my.telegram.org 申请）');
      return;
    }
    if (!phone.startsWith('+') || phone.length < 8) {
      setState(() => _status = '手机号带国家码，如 +8613800000000');
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在连接 Telegram 并发送验证码…';
    });
    try {
      await _flow?.dispose();
      final flow = TelegramLoginFlow(
        apiId: apiId,
        apiHash: apiHash,
        phone: phone,
      );
      _flow = flow;
      await flow.sendCode();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _codeSent = true;
        _status = flow.codeHint;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '发送验证码失败，请检查网络后重试');
      });
    }
  }

  Future<void> _signIn() async {
    final flow = _flow;
    if (_busy || flow == null) return;
    setState(() {
      _busy = true;
      _status = '正在登录…';
    });
    try {
      final credentials = _needPassword
          ? await flow.checkPassword(_password.text)
          : await flow.signIn(_code.text);
      if (!mounted) return;
      Navigator.of(context).pop(credentials);
    } on TelegramPasswordNeeded {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _needPassword = true;
        _status = '账号开了两步验证，请输入两步验证密码';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = cloudDriveErrorMessage(e, '登录失败，请检查后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return XpAlertDialog(
      title: const Text('手机号登录TG网盘'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(telegramRiskNote),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('telegram-api-id'),
              controller: _apiId,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'api_id（自己申请）',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('telegram-api-hash'),
              controller: _apiHash,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'api_hash（自己申请）',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('telegram-phone'),
              controller: _phone,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '手机号（带国家码，如 +86…）',
              ),
            ),
            if (_codeSent && !_needPassword) ...[
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('telegram-code'),
                controller: _code,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: '验证码',
                ),
                onSubmitted: (_) => _signIn(),
              ),
            ],
            if (_needPassword) ...[
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('telegram-password'),
                controller: _password,
                obscureText: true,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: '两步验证密码',
                ),
                onSubmitted: (_) => _signIn(),
              ),
            ],
            if (_status.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(_status, style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (!_codeSent)
          FilledButton(
            key: const ValueKey('telegram-send-code'),
            onPressed: _busy ? null : _sendCode,
            child: Text(_busy ? '发送中…' : '发送验证码'),
          )
        else
          FilledButton(
            key: const ValueKey('telegram-sign-in'),
            onPressed: _busy ? null : _signIn,
            child: Text(_busy ? '登录中…' : '登录'),
          ),
      ],
    );
  }
}
