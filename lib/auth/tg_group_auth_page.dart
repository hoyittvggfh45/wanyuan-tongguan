import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'tg_group_auth.dart';

/// 拉起 Telegram：tg:// 深链优先直达 TG app（装了 TG 不走
/// 浏览器，2026-12-18 录屏 vivo 浏览器抢 https://t.me 加载
/// 不出定根），深链拉不起（没装 TG/抛错/超时）才 https 兜底。
/// 每路带超时，launchUrl 挂死不黑屏死等。
Future<bool> launchTelegramUri(
  Uri deepLink,
  Uri httpsFallback, {
  Future<bool> Function(Uri uri)? override,
}) async {
  for (final uri in [deepLink, httpsFallback]) {
    try {
      final opened = override != null
          ? await override(uri).timeout(const Duration(seconds: 6))
          : await launchUrl(
              uri,
              mode: LaunchMode.externalApplication,
            ).timeout(const Duration(seconds: 6));
      if (opened) return true;
    } catch (_) {
      // 深链没人接/超时：切 https 兜底；https 也失败回 false 明示。
    }
  }
  return false;
}

/// TG 鉴权绑定页（2026-12-18 用户令）：打开自动注册、
/// 卸载重装同设备自动激活；自动跳每进程只一次+限次轮询
/// 防循环闪退，手动复制 ID 保留兜底，失败明示。
///
/// 分步说明 + 注册 ID 输入框 + 2 分钟退出倒计时明示。未验证通过时
/// 倒计时走完 App 直接退出，验证通过倒计时消失。
class TgGroupAuthPage extends StatefulWidget {
  const TgGroupAuthPage({super.key, this.launchUriOverride});

  /// 单测注入：替掉真跳 Telegram 的 launchUrl，断言自动注册
  /// 带 device_id 打开机器人面板且每进程只自动跳一次。
  @visibleForTesting
  final Future<bool> Function(Uri uri)? launchUriOverride;

  @visibleForTesting
  static void resetAutoLaunchForTest() {}

  @override
  State<TgGroupAuthPage> createState() => _TgGroupAuthPageState();
}

class _TgGroupAuthPageState extends State<TgGroupAuthPage>
    with WidgetsBindingObserver {
  final _regIdController = TextEditingController();
  bool _busy = false;
  String? _hint;

  /// 正在拉起 Telegram（点按钮到跳出之间）：界面明示进度、
  /// 按钮防重复点，旧口径这段无任何状态、跳出过渡整屏黑
  /// 像卡死（2026-12-18 录屏）。
  bool _launching = false;

  /// 已跳出到 TG/浏览器等回前台：切后台时暂停退出倒计时，
  /// 回前台续走+立即复查，不因注册耗时误退黑屏。
  bool _externalJumpPending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TgGroupAuth.instance.fetchLatestUpdate();
    // 全手动（2026-12-19 用户令「自动鉴权一直过不了，全部
    // 改手动」）：打开鉴权页不自动跳、不轮询、不自动填 ID；
    // 用户手动打开面板复制 ID、粘贴、验证绑定。
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    TgGroupAuth.instance.lastBindMessage.removeListener(_showBindMessage);
    _regIdController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // 跳去 Telegram 注册：冻结退出倒计时，后台注册多久
      // 都不误退（旧口径倒计时后台照走、回来进程已死黑屏）。
      if (_externalJumpPending) {
        TgGroupAuth.instance.pauseCountdownForExternalAuth();
      }
      return;
    }
    // 全手动：从面板切回只续走倒计时，不自动复查；
    // 用户粘贴 ID 点验证绑定，或点重新检查。
    if (state == AppLifecycleState.resumed) {
      _externalJumpPending = false;
      TgGroupAuth.instance.resumeCountdownAfterExternalAuth();
    }
  }

  void _showBindMessage() {
    final msg = TgGroupAuth.instance.lastBindMessage.value;
    if (!mounted || msg == null || msg.isEmpty) return;
    if (TgGroupAuth.instance.state.value == TgAuthState.unlocked) return;
    setState(() => _hint = msg);
  }

  /// 手动绑定第一步：打开机器人面板复制鉴权 ID（不带 device
  /// 参数、不触发自动绑定），复制后切回本页粘贴验证。
  Future<void> _openPanelForCopy() async {
    if (_launching) return;
    setState(() {
      _launching = true;
      _hint = '正在打开 Telegram 机器人面板…';
    });
    _externalJumpPending = true;
    TgGroupAuth.instance.pauseCountdownForExternalAuth();
    final opened = await launchTelegramUri(
      tgBotPanelDeepLinkUri(),
      tgBotPanelUri(),
      override: widget.launchUriOverride,
    );
    if (!mounted) return;
    if (!opened) {
      _externalJumpPending = false;
      TgGroupAuth.instance.resumeCountdownAfterExternalAuth();
    }
    setState(() {
      _launching = false;
      _hint = opened
          ? '已打开机器人面板：在面板点「复制注册 ID」，切回软件点「粘贴 ID」再点验证绑定。'
          : '打不开 Telegram，确认已装 TG 后再点一次，或私聊机器人复制鉴权 ID。';
    });
  }

  Future<void> _pasteId() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = (data?.text ?? '').trim().toUpperCase();
    if (!mounted) return;
    if (text.isEmpty) {
      setState(() => _hint = '剪贴板是空的：先去机器人面板点「复制注册 ID」。');
      return;
    }
    setState(() {
      _regIdController.text = text;
      _hint = '已粘贴鉴权 ID，点下面「验证绑定」激活本机。';
    });
  }

  /// 进鸿蒙群：深链直达 TG，跳出期间同样暂停倒计时。
  Future<void> _openGroup() async {
    _externalJumpPending = true;
    final deep = tgGroupInviteDeepLinkUri();
    final opened = deep == null
        ? await launchTelegramUri(
            Uri.parse(kTgGroupInviteUrl),
            Uri.parse(kTgGroupInviteUrl),
            override: widget.launchUriOverride,
          )
        : await launchTelegramUri(
            deep,
            Uri.parse(kTgGroupInviteUrl),
            override: widget.launchUriOverride,
          );
    if (!mounted || opened) return;
    _externalJumpPending = false;
    TgGroupAuth.instance.resumeCountdownAfterExternalAuth();
    setState(() => _hint = '打不开 Telegram，确认已装 TG 后再点一次。');
  }

  Future<void> _run(Future<void> Function() task) async {
    setState(() => _busy = true);
    try {
      await task();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _countdownText(int seconds) =>
      '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final auth = TgGroupAuth.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('TG 鉴权')),
      body: ValueListenableBuilder<TgAuthState>(
        valueListenable: auth.state,
        builder: (context, state, _) {
          // 状态与实际放行一致：哪条路放行显哪条，已进软件
          // 不许显还没绑定（哈希路服务端无绑定记录、面板显
          // 未绑定时以本机状态为准）。
          final statusText = switch (state) {
            TgAuthState.dormant => '未启用（空壳版不鉴权）',
            TgAuthState.unlocked =>
              auth.unlockRoute == 'hash'
                  ? '已验证通过 · 注册 ID 本机绑定（软件已放行；'
                        '面板查不到服务端绑定记录属正常）'
                  : '已绑定设备 · 已验证通过'
                        '（TG ${auth.tgId ?? ''} 在鸿蒙群内'
                        '${auth.credentialExp == null ? '' : '，凭证有效至 ${DateTime.fromMillisecondsSinceEpoch(auth.credentialExp! * 1000).toLocal().toString().substring(0, 16)}'}）',
            TgAuthState.unbound => '还没绑定，内置源已锁定',
            TgAuthState.locked => '不在鸿蒙群内或凭证过期，内置源已锁定',
          };
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(statusText, style: Theme.of(context).textTheme.titleMedium),
              ValueListenableBuilder<String?>(
                valueListenable: auth.checkinStatusText,
                builder: (context, ck, _) => ck == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text('📅 $ck'),
                      ),
              ),
              const SizedBox(height: 12),
              const TgAuthUpdateBanner(),
              const SizedBox(height: 12),
              // 2 分钟退出倒计时明示（用户令）：未验证时常驻显示。
              ValueListenableBuilder<int?>(
                valueListenable: auth.remainingSeconds,
                builder: (context, remaining, _) {
                  if (remaining == null) return const SizedBox.shrink();
                  return Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '未验证通过，${_countdownText(remaining)} 后自动退出软件。'
                      '请在倒计时结束前完成下面三步验证。',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onErrorContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  );
                },
              ),
              // 旧个人包兼容状态（已装个人包的标识 claim 结果）：
              // 有提示才显，官方整包不占位、不作主口径。
              ValueListenableBuilder<String?>(
                valueListenable: auth.packageAuthHint,
                builder: (context, hint, _) => hint == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Theme.of(
                              context,
                            ).colorScheme.primaryContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(hint),
                        ),
                      ),
              ),
              const SizedBox(height: 16),
              const Text(
                '手动绑定（全部手动，不自动跳、不轮询）：\n'
                '① 点「打开面板复制鉴权 ID」，在机器人面板复制 ID；\n'
                '② 切回软件点「粘贴 ID」；\n'
                '③ 点「验证绑定」激活本机。失败会明示原因，'
                '改好再手动点一次，不会自动重试。\n'
                '鉴权 ID 与本机设备 ID 一一绑定，别的设备填同一 ID '
                '会明示已绑定其他设备；换设备在面板确认后手动重新绑定。\n\n'
                '之后每次启动查在不在鸿蒙群：在群正常用，'
                '退鸿蒙群内置源锁死；凭证 24 小时过期，过期手动重新验证。',
              ),
              if (_launching) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 12),
                      Expanded(child: Text('正在打开 Telegram 机器人面板…')),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _busy || !auth.enforced ? null : _openPanelForCopy,
                child: Text(_launching ? '正在打开 Telegram…' : '打开面板复制鉴权 ID'),
              ),
              const SizedBox(height: 8),
              OutlinedButton(onPressed: _openGroup, child: const Text('进鸿蒙群')),
              const SizedBox(height: 16),
              TextField(
                controller: _regIdController,
                textCapitalization: TextCapitalization.characters,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: '注册 ID',
                  hintText: '把机器人发的注册 ID 粘贴到这里',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _busy || !auth.enforced ? null : _pasteId,
                child: const Text('粘贴 ID'),
              ),
              if (_hint != null) ...[const SizedBox(height: 8), Text(_hint!)],
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _busy || !auth.enforced
                    ? null
                    : () => _run(() async {
                        setState(() => _hint = '正在验证，最多等约 30 秒，别重复点…');
                        final result = await auth.claimRegId(
                          _regIdController.text,
                        );
                        setState(() => _hint = result.message);
                      }),
                child: Text(_busy ? '验证中…' : '验证绑定'),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _busy || !auth.enforced
                    ? null
                    : () => _run(() async {
                        await auth.checkNow();
                        setState(
                          () => _hint = auth.state.value == TgAuthState.unlocked
                              ? '验证通过，内置源已解锁'
                              : '还没通过：确认在鸿蒙群内，并填机器人刚发的注册 ID',
                        );
                      }),
                child: const Text('重新检查验证状态'),
              ),
              if (state == TgAuthState.unlocked) ...[
                const SizedBox(height: 8),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _run(() async {
                          await auth.unbindLocal();
                          setState(() => _hint = '已解绑本机，2 分钟内重新验证');
                        }),
                  child: const Text('解绑本机'),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 今日签到页（2026-12-18 用户令 app 内自动签到）：已绑定
/// 今天没签到打开软件自动签，本页明示自动签到状态，成功
/// 自动撤页进界面；失败限次重试后放行不锁人，面板手动签
/// 兜底。本页每 10 秒轮询 /check、回前台立即复查。
/// 已签到当天不再提示（服务端 signed_today + 本机落盘双认）。
class TgCheckinGatePage extends StatefulWidget {
  const TgCheckinGatePage({super.key});

  @override
  State<TgCheckinGatePage> createState() => _TgCheckinGatePageState();
}

class _TgCheckinGatePageState extends State<TgCheckinGatePage> {
  bool _checking = false;
  String? _hint;

  @override
  void initState() {
    super.initState();
    TgGroupAuth.instance.fetchLatestUpdate();
    // 全手动：打开签到页不自动签、不轮询，等用户点按钮。
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      // 手动签到：用户点了才签；没通再 /check 对账一次
      // （可能已在面板签过），不自动重试。
      if (!await TgGroupAuth.instance.autoCheckin(force: true)) {
        await TgGroupAuth.instance.checkNow();
      }
    } finally {
      _checking = false;
    }
    if (!mounted) return;
    setState(() {
      _hint = TgGroupAuth.instance.checkinGate.value
          ? '手动签到还没通，原因见上方；再点一次「立即手动签到」，或打开面板点「今日签到」，签完回来点「重新检查」。'
          : '已签到，正在进软件界面…';
    });
  }

  Future<void> _openPanel() async {
    // tg:// 深链直达 TG app，https 兜底（浏览器抢链接定根）。
    final opened = await launchTelegramUri(
      tgBotPanelDeepLinkUri(),
      tgBotPanelUri(),
    );
    if (!mounted) return;
    setState(() {
      _hint = opened
          ? '已打开 Telegram：点「打开面板」进面板点「今日签到」，签完切回软件点「重新检查」。也可以在鸿蒙群里点签到卡的「直接签到」。'
          : '打不开 Telegram，确认已装 TG 后再点一次。';
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('今日签到')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('📅 今日手动签到', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          const TgAuthUpdateBanner(),
          const SizedBox(height: 12),
          ValueListenableBuilder<String?>(
            valueListenable: TgGroupAuth.instance.checkinStatusText,
            builder: (context, ck, _) => Text(ck ?? '今日未签到，点「立即手动签到」签到'),
          ),
          const SizedBox(height: 12),
          const Text(
            '全部手动签到：点「立即手动签到」在 app 内签，'
            '或打开机器人面板/进鸿蒙群签。签到保活鉴权 ID，'
            '还能攒积分、连签升级上积分榜；已签到当天不再提示。\n\n'
            '失败会明示原因，不会自动重试；改好再手动点一次。',
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _checking ? null : _check,
            child: Text(_checking ? '签到中…' : '立即手动签到'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(onPressed: _openPanel, child: const Text('打开面板手动签到')),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _checking
                ? null
                : () async {
                    setState(() => _checking = true);
                    await TgGroupAuth.instance.checkNow();
                    if (!mounted) return;
                    setState(() {
                      _checking = false;
                      _hint = TgGroupAuth.instance.checkinGate.value
                          ? '还没签到：点「立即手动签到」，或去面板签完再点重新检查。'
                          : '已签到，正在进软件界面…';
                    });
                  },
            child: const Text('重新检查'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: () => launchTelegramUri(
              tgGroupInviteDeepLinkUri() ?? Uri.parse(kTgGroupInviteUrl),
              Uri.parse(kTgGroupInviteUrl),
            ),
            child: const Text('进鸿蒙群签到'),
          ),

          if (_hint != null) ...[const SizedBox(height: 12), Text(_hint!)],
        ],
      ),
    );
  }
}

/// 有新版本提示横幅（2026-12-14 用户令「每次发新版本鉴权弹窗
/// 要新增提示更新软件」）：服务端下发最新版比本机新才显，入口
/// 跳机器人面板软件下载页签（或直接下安装包）；老版本鉴权进
/// 不去的装最新版，面板自动注册。已是最新/拉不到不显。
class TgAuthUpdateBanner extends StatelessWidget {
  const TgAuthUpdateBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<
      ({String tag, String? apkUrl, String pageUrl})?
    >(
      valueListenable: TgGroupAuth.instance.latestUpdate,
      builder: (context, update, _) {
        if (update == null) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '📦 有新版本 ${update.tag}，建议更新软件。'
                '老版本鉴权进不去的装最新版后手动复制 ID 绑定。',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: () {
                  TgGroupAuth.instance.pauseCountdownForExternalAuth();
                  launchTelegramUri(tgBotPanelDeepLinkUri(), tgBotPanelUri());
                },
                child: const Text('打开面板下载最新版'),
              ),
              if (update.apkUrl != null && update.apkUrl!.isNotEmpty) ...[
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: () => launchUrl(
                    Uri.parse(update.apkUrl!),
                    mode: LaunchMode.externalApplication,
                  ),
                  child: const Text('直接下载安装包'),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// 机器人网页面板内嵌页（2026-12-19 用户令「我要的机器人
/// 网页面板而不是跳转机器人」+面板截图「这个」）：app 内
/// WebView 直接打开鸿蒙视界鉴权中心网页面板（接口状态/
/// 线路测速/推荐软件），不跳转 Telegram 机器人。主路
/// Vercel /panel，加载失败自动切 CF 兜底路，仍失败明示
/// 原因可点刷新重试。
class BotPanelWebPage extends StatefulWidget {
  const BotPanelWebPage({super.key});

  @override
  State<BotPanelWebPage> createState() => _BotPanelWebPageState();
}

class _BotPanelWebPageState extends State<BotPanelWebPage> {
  late final WebViewController _controller;
  int _routeIndex = 0;
  bool _loading = true;
  String? _error;

  List<Uri> get _panelUrls =>
      kTgAuthServerUrls.map((u) => Uri.parse('$u/panel')).toList();

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (mounted) {
              setState(() {
                _loading = true;
                _error = null;
              });
            }
          },
          onPageFinished: (_) {
            if (mounted) setState(() => _loading = false);
          },
          onWebResourceError: (error) {
            if (!mounted || error.isForMainFrame != true) return;
            // 主路打不开切兜底路；两路都失败明示不白屏死等。
            if (_routeIndex + 1 < _panelUrls.length) {
              _routeIndex++;
              _controller.loadRequest(_panelUrls[_routeIndex]);
            } else {
              setState(() {
                _loading = false;
                _error = '面板加载失败（${error.description}），检查网络后点刷新重试。';
              });
            }
          },
        ),
      )
      ..loadRequest(_panelUrls.first);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('机器人面板'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新面板',
            onPressed: () {
              _routeIndex = 0;
              _controller.loadRequest(_panelUrls.first);
            },
          ),
        ],
      ),
      body: Column(
        children: [
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}
