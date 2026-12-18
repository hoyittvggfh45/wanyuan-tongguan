import 'dart:async';

import 'package:flutter/material.dart';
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

/// TG 鉴权绑定页（恢复原方式，2026-12-17 用户令）：打开软件
/// 未绑定即自动走一键自动注册——带本机 device_id 打开机器人
/// 面板，面板里自动绑定，回来轮询自动解锁；机器人只负责下载
/// 官方签名整包，不再签名出个人包。手动注册 ID 保留兜底。
///
/// 分步说明 + 注册 ID 输入框 + 2 分钟退出倒计时明示。未验证通过时
/// 倒计时走完 App 直接退出，验证通过倒计时消失。
class TgGroupAuthPage extends StatefulWidget {
  const TgGroupAuthPage({super.key, this.launchUriOverride});

  /// 单测注入：替掉真跳 Telegram 的 launchUrl，断言自动注册
  /// 带 device_id 打开机器人面板且每进程只自动跳一次。
  @visibleForTesting
  final Future<bool> Function(Uri uri)? launchUriOverride;

  /// 本进程是否已自动跳过一次 TG 注册：防鉴权页重建/状态反复
  /// 把用户反复拽去 Telegram。自动跳失败不重试自动跳，手动
  /// 「一键自动注册」按钮保留，用户自己点照常能跳。
  static bool _autoLaunchedThisProcess = false;

  @visibleForTesting
  static void resetAutoLaunchForTest() => _autoLaunchedThisProcess = false;

  @override
  State<TgGroupAuthPage> createState() => _TgGroupAuthPageState();
}

class _TgGroupAuthPageState extends State<TgGroupAuthPage>
    with WidgetsBindingObserver {
  final _regIdController = TextEditingController();
  bool _busy = false;
  String? _hint;

  /// 自动认绑定（12.118）：验证页只要还盖着就每 5 秒查一次，
  /// 不管绑定是从一键自动注册、面板菜单还是机器人私聊办的，
  /// 面板显已绑定壳就自动解锁撤页，不用手点「重新检查」、
  /// 不用重启。旧口径只在点过一键自动注册后才轮询，面板里
  /// 绑好的人回来对着弹窗干等（重复弹窗定根）。
  Timer? _autoTimer;
  bool _autoWaiting = false;

  /// 正在拉起 Telegram（点按钮到跳出之间）：界面明示进度、
  /// 按钮防重复点，旧口径这段无任何状态、跳出过渡整屏黑
  /// 像卡死（2026-12-18 录屏）。
  bool _launching = false;

  /// 已跳出到 TG/浏览器等回前台：切后台时暂停退出倒计时，
  /// 回前台续走+立即复查，不因注册耗时误退黑屏。
  bool _externalJumpPending = false;
  DateTime? _waitingSince;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TgGroupAuth.instance.fetchLatestUpdate();
    TgGroupAuth.instance.state.addListener(_maybeAutoRegister);
    // 旧 ID 自动写入输入框（激活码口径）：绑定过/服务端下发过
    // 的 ID 自动填好，重装不用手填，点验证即可激活。
    final savedAct = TgGroupAuth.instance.activationId.value;
    if (savedAct != null && savedAct.isNotEmpty) {
      _regIdController.text = savedAct;
    }
    TgGroupAuth.instance.activationId.addListener(_fillActivationId);
    TgGroupAuth.instance.lastBindMessage.addListener(_showBindMessage);
    _scheduleAutoCheck();
    // 打开软件自动注册（原方式）：鉴权页一打开、未绑定就自动
    // 带 device_id 跳机器人面板绑定，不用先点按钮。首帧后触发，
    // 让鉴权页先露出来说明去向；每进程只自动跳一次。
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeAutoRegister());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    TgGroupAuth.instance.state.removeListener(_maybeAutoRegister);
    TgGroupAuth.instance.activationId.removeListener(_fillActivationId);
    TgGroupAuth.instance.lastBindMessage.removeListener(_showBindMessage);
    _autoTimer?.cancel();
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
      _scheduleAutoCheck();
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

  void _maybeAutoRegister() {
    if (!mounted || TgGroupAuthPage._autoLaunchedThisProcess) return;
    final auth = TgGroupAuth.instance;
    if (!auth.enforced) return;
    final state = auth.state.value;
    if (state != TgAuthState.unbound && state != TgAuthState.locked) return;
    TgGroupAuthPage._autoLaunchedThisProcess = true;
    unawaited(_autoRegister());
  }

  void _scheduleAutoCheck() {
    _autoTimer?.cancel();
    _autoTimer = Timer(const Duration(seconds: 5), () async {
      if (!mounted) return;
      final auth = TgGroupAuth.instance;
      if (!auth.enforced) return;
      if (auth.state.value != TgAuthState.unlocked) {
        await auth.checkNow();
      }
      if (!mounted) return;
      if (auth.state.value == TgAuthState.unlocked) {
        setState(() {
          _autoWaiting = false;
          _waitingSince = null;
          _hint = '已自动注册并解锁，直接使用即可。';
        });
        return;
      }
      // 等待超时明示可重试（不黑屏干等）：跳过去没绑好/没
      // 跳成功，60 秒还没解锁就提示再点一键或手动填 ID。
      final since = _waitingSince;
      if (_autoWaiting &&
          since != null &&
          DateTime.now().difference(since) > const Duration(seconds: 60)) {
        setState(
          () => _hint =
              '还没等到绑定完成：确认已在 Telegram 面板点过注册，'
              '没跳过去就再点「一键自动注册」重试，或手动填注册 ID 验证。',
        );
      }
      _scheduleAutoCheck();
    });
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
      _waitingSince = DateTime.now();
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
        _waitingSince = null;
        _hint =
            '自动打开 Telegram 没成功：确认已装 TG 后点下面'
            '「一键自动注册」再试，或手动填注册 ID 验证。';
      });
      return;
    }
    setState(() {
      _launching = false;
      _autoWaiting = true;
      _hint =
          '已打开 Telegram：点面板里的「直接注册/打开面板」，绑好回来自动解锁'
          '（本页每 5 秒自动查一次，不用手点；注册期间倒计时暂停，不会误退）。';
    });
    _scheduleAutoCheck();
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
                '绑定说明（打开软件自动注册，一次即可）：\n'
                '① 未绑定时软件会自动跳到 Telegram 机器人面板，'
                '在面板里点一下就绑好，回来自动解锁——不用复制、'
                '不用粘贴注册 ID。没自动跳过去的点下面'
                '「一键自动注册」。\n'
                '② 也可以手动：私聊机器人 $kTgAuthBotUsername 点「直接注册」，'
                '把注册 ID 复制回下面输入框点验证。\n\n'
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
                              : '等待自动绑定：绑好切回软件自动解锁，'
                                    '注册期间倒计时暂停。',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _busy || _launching || !auth.enforced
                    ? null
                    : _autoRegister,
                child: Text(
                  _launching
                      ? '正在打开 Telegram…'
                      : _autoWaiting
                      ? '等待自动绑定…（点这里重试）'
                      : '一键自动注册（不用填 ID）',
                ),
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
                child: Text(_busy ? '验证中…' : '填好注册 ID，验证'),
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

/// 今日签到提示页（2026-12-14 用户令「没有签到提示群里签到
/// 才能进软件界面」）：已绑定但今天没签到时盖住主界面，提示
/// 去鸿蒙群签到；签到完成回软件自动检测放行——本页每 10 秒
/// 轮询 /check、回前台立即复查，不用重启不用重输 ID。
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
      await TgGroupAuth.instance.checkNow();
    } finally {
      _checking = false;
    }
    if (!mounted) return;
    setState(() {
      _hint = TgGroupAuth.instance.checkinGate.value
          ? '还没检测到今日签到：打开面板点「今日签到」，签完回来自动进界面（本页每 10 秒自动查一次）。'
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
          Text('📅 今天还没签到', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          const TgAuthUpdateBanner(),
          const SizedBox(height: 12),
          const Text(
            '去鸿蒙群签到后才能进软件界面。\n\n'
            '① 点下面「打开面板签到」，进机器人面板点「今日签到」；\n'
            '② 也可以在鸿蒙群里点签到卡的「直接签到」；\n'
            '③ 签到完成战绩卡发到群里，切回软件自动检测放行，'
            '不用重启、不用重输注册 ID。\n\n'
            '签到保活鉴权 ID，还能攒积分、连签升级上积分榜；'
            '已签到当天不再提示。',
          ),
          const SizedBox(height: 16),
          FilledButton(onPressed: _openPanel, child: const Text('打开面板签到')),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: () => launchTelegramUri(
              tgGroupInviteDeepLinkUri() ?? Uri.parse(kTgGroupInviteUrl),
              Uri.parse(kTgGroupInviteUrl),
            ),
            child: const Text('进鸿蒙群签到'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _checking ? null : _check,
            child: Text(_checking ? '检测中…' : '我签完了，重新检查'),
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
