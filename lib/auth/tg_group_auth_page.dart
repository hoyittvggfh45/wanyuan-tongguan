import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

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

  static bool _autoLaunchedThisProcess = false;

  @visibleForTesting
  static void resetAutoLaunchForTest() =>
      _autoLaunchedThisProcess = false;

  @override
  State<TgGroupAuthPage> createState() => _TgGroupAuthPageState();
}

class _TgGroupAuthPageState extends State<TgGroupAuthPage>
    with WidgetsBindingObserver {
  final _regIdController = TextEditingController();
  bool _busy = false;
  String? _hint;

  bool _autoWaiting = false;

  /// 正在拉起 Telegram（点按钮到跳出之间）：界面明示进度、
  /// 按钮防重复点，旧口径这段无任何状态、跳出过渡整屏黑
  /// 像卡死（2026-12-18 录屏）。
  bool _launching = false;

  /// 已跳出到 TG/浏览器等回前台：切后台时暂停退出倒计时，
  /// 回前台续走+立即复查，不因注册耗时误退黑屏。
  bool _externalJumpPending = false;
  Timer? _pollTimer;
  int _pollCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TgGroupAuth.instance.fetchLatestUpdate();
    // 旧 ID 自动写入输入框（激活码口径）：绑定过/服务端下发过
    // 的 ID 自动填好，重装不用手填，点验证即可激活。
    final savedAct = TgGroupAuth.instance.activationId.value;
    if (savedAct != null && savedAct.isNotEmpty) {
      _regIdController.text = savedAct;
    }
    TgGroupAuth.instance.activationId.addListener(_fillActivationId);
    TgGroupAuth.instance.lastBindMessage.addListener(_showBindMessage);
    // 打开自动注册/自动激活：先联网认绑定（重装同设备
    // /check 自动认回解锁），没认回才自动跳面板一次，
    // 限次轮询等绑定结果；失败停轮询明示手动兜底，
    // 不循环跳转不闪退。
    unawaited(_autoActivateOnOpen());
  }

  Future<void> _autoActivateOnOpen() async {
    final before = TgGroupAuth.instance.state.value;
    if (before == TgAuthState.unlocked ||
        before == TgAuthState.dormant) {
      return;
    }
    await TgGroupAuth.instance.checkNow();
    if (!mounted) return;
    final st = TgGroupAuth.instance.state.value;
    if (st == TgAuthState.unlocked || st == TgAuthState.dormant) return;
    _startBoundedPoll();
    if (TgGroupAuthPage._autoLaunchedThisProcess) {
      setState(() => _hint =
          '自动注册没完成：点「一键自动注册」重试，或手动复制 ID 粘贴绑定。');
      return;
    }
    TgGroupAuthPage._autoLaunchedThisProcess = true;
    await Future<void>.delayed(const Duration(milliseconds: 800));
    if (!mounted ||
        TgGroupAuth.instance.state.value == TgAuthState.unlocked) {
      return;
    }
    await _autoRegister();
  }

  void _startBoundedPoll() {
    _pollTimer?.cancel();
    _pollCount = 0;
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (t) async {
      _pollCount++;
      await TgGroupAuth.instance.checkNow();
      if (!mounted ||
          TgGroupAuth.instance.state.value == TgAuthState.unlocked ||
          _pollCount >= 36) {
        t.cancel();
        if (mounted &&
            TgGroupAuth.instance.state.value != TgAuthState.unlocked &&
            _pollCount >= 36) {
          setState(() => _hint =
              '自动激活等待超时：确认面板已绑定/已点激活本机后点重新检查，'
              '或手动复制 ID 粘贴绑定。');
        }
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    TgGroupAuth.instance.activationId.removeListener(_fillActivationId);
    TgGroupAuth.instance.lastBindMessage.removeListener(_showBindMessage);
    _pollTimer?.cancel();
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
    // 从 Telegram 面板绑完切回软件：续走倒计时+立即复查
    // 自动解锁，不等下一轮 5 秒轮询（后台定时器可能被暂停）。
    if (state == AppLifecycleState.resumed) {
      _externalJumpPending = false;
      TgGroupAuth.instance.resumeCountdownAfterExternalAuth();
      unawaited(TgGroupAuth.instance.checkNow());
    }
  }

  /// 未绑定/锁定且本进程还没自动跳过：自动走一键自动注册。
  /// 已解锁/未启用不跳；自动跳过一次后状态再变也不重复跳，
  /// 失败保留手动按钮与手动注册 ID 兜底。
  void _fillActivationId() {
    final act = TgGroupAuth.instance.activationId.value;
    if (!mounted || act == null || act.isEmpty) return;
    if (_regIdController.text.trim().isEmpty) {
      _regIdController.text = act;
    }
  }

  void _showBindMessage() {
    final msg = TgGroupAuth.instance.lastBindMessage.value;
    if (!mounted || msg == null || msg.isEmpty) return;
    if (TgGroupAuth.instance.state.value == TgAuthState.unlocked) return;
    setState(() => _hint = msg);
  }

  /// 一键自动注册：带上本机 device_id 打开机器人面板（Mini App），
  /// 面板内自动绑定 -> 这里轮询到已绑定即解锁。全程不用复制粘贴 ID。
  Future<void> _autoRegister() async {
    if (_launching) return;
    final auth = TgGroupAuth.instance;
    // 先上等待界面再跳转：点下去立即明示「正在打开」，
    // 跳出过渡不再整屏黑像卡死（2026-12-18 录屏）。
    setState(() {
      _launching = true;
      _autoWaiting = true;
      _hint = '正在打开 Telegram 机器人面板…';
    });
    var opened = false;
    try {
      final deviceId = await auth.deviceId().timeout(
        const Duration(seconds: 5),
      );
      final secretHash = await auth.deviceSecretHash().timeout(
        const Duration(seconds: 5),
      );
      _externalJumpPending = true;
      // tg:// 深链直达 TG app，https 只兜底（浏览器抢链接定根）。
      opened = await launchTelegramUri(
        tgAuthAutoBindDeepLinkUri(deviceId, secretHash),
        tgAuthAutoBindUri(deviceId, secretHash),
        override: widget.launchUriOverride,
      );
    } catch (_) {
      opened = false;
    }
    if (!mounted) return;
    if (!opened) {
      _externalJumpPending = false;
      auth.resumeCountdownAfterExternalAuth();
      setState(() {
        _launching = false;
        _autoWaiting = false;
        _hint =
            '自动打开 Telegram 没成功：确认已装 TG 后点下面'
            '「一键自动注册」再试，或改手动复制 ID 粘贴绑定。';
      });
      return;
    }
    setState(() {
      _launching = false;
      _autoWaiting = true;
      _hint =
          '已打开 Telegram：点面板里的「直接注册/打开面板」，绑好切回软件点重新检查；'
          '自动没通就复制鉴权 ID 回本页手动粘贴绑定（期间倒计时暂停）。';
    });
  }

  /// 手动绑定第一步：打开机器人面板复制鉴权 ID（不带 device
  /// 参数、不触发自动绑定），复制后切回本页粘贴验证。
  Future<void> _openPanelForCopy() async {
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
    setState(
      () => _hint = opened
          ? '已打开机器人面板：在面板点「复制注册 ID」，切回软件点「粘贴 ID」再点验证绑定。'
          : '打不开 Telegram，确认已装 TG 后再点一次，或私聊机器人复制鉴权 ID。',
    );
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
              Text(
                '自动注册/自动激活（打开软件自动进行）：\n'
                '① 重装同设备打开即自动认回旧 ID 激活解锁；\n'
                '② 没认回会自动打开机器人面板绑定，绑好切回软件'
                '自动解锁；面板提示本机未激活时点「激活本机」。\n'
                '自动没通再手动兜底：面板复制鉴权 ID 回本页粘贴验证。'
                '鉴权 ID 与本机设备 ID 一一绑定，别的设备填同一 ID '
                '会明示已绑定其他设备。\n\n'
                '之后每次启动自动查在不在鸿蒙群：在群正常用，'
                '退鸿蒙群内置源锁死；凭证 24 小时过期，过期联网自动续期，'
                '没续上同样 2 分钟后退出。',
              ),
              if (_launching || _autoWaiting) ...[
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
                      Expanded(
                        child: Text(
                          _launching
                              ? '正在打开 Telegram 机器人面板…'
                              : '等待绑定结果：切回软件后点「重新检查验证状态」，'
                                    '或复制 ID 手动验证；期间倒计时暂停。',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _busy || !auth.enforced ? null : _openPanelForCopy,
                child: const Text('手动兜底：打开面板复制鉴权 ID'),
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
              const SizedBox(height: 8),
              TextButton(
                onPressed: _busy || _launching || !auth.enforced
                    ? null
                    : _autoRegister,
                child: Text(
                  _launching
                      ? '正在打开 Telegram…'
                      : '一键自动注册',
                ),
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

class _TgCheckinGatePageState extends State<TgCheckinGatePage>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _checking = false;
  String? _hint;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TgGroupAuth.instance.fetchLatestUpdate();
    // 打开即 app 内自动签到（单飞，启动路已触发则共用同一轮）。
    TgGroupAuth.instance.autoCheckin();
    _schedule();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从 Telegram 签完切回软件：立即复查，签过自动撤页进界面。
    if (state == AppLifecycleState.resumed) _check();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 10), () async {
      await _check();
      if (mounted && TgGroupAuth.instance.checkinGate.value) _schedule();
    });
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      // 先 app 内自动签到，签通直接撤页；没通再 /check 对账
      // （可能已在面板手动签过）。
      if (!await TgGroupAuth.instance.autoCheckin(force: true)) {
        await TgGroupAuth.instance.checkNow();
      }
    } finally {
      _checking = false;
    }
    if (!mounted) return;
    setState(() {
      _hint = TgGroupAuth.instance.checkinGate.value
          ? '自动签到还没通，正在重试；也可以打开面板点「今日签到」手动兜底，签完回来自动进界面。'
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
          ? '已打开 Telegram：点「打开面板」进面板点「今日签到」，签完切回软件自动进界面。也可以在鸿蒙群里点签到卡的「直接签到」。'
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
          Text('📅 今日自动签到', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          const TgAuthUpdateBanner(),
          const SizedBox(height: 12),
          ValueListenableBuilder<String?>(
            valueListenable: TgGroupAuth.instance.checkinStatusText,
            builder: (context, ck, _) =>
                Text(ck ?? '正在 app 内自动签到…'),
          ),
          const SizedBox(height: 12),
          const Text(
            '打开软件自动完成今日签到，不用去鸿蒙群或机器人面板'
            '手动签。签到保活鉴权 ID，还能攒积分、连签升级上'
            '积分榜；已签到当天不再提示。\n\n'
            '自动签到失败会重试，仍失败放行不锁人、稍后自动再试；'
            '也可以点下面打开面板手动签到兜底。',
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _checking ? null : _check,
            child: Text(_checking ? '自动签到中…' : '立即自动签到'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(onPressed: _openPanel, child: const Text('打开面板手动签到')),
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
                '老版本鉴权进不去的装最新版后打开机器人面板自动注册。',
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
