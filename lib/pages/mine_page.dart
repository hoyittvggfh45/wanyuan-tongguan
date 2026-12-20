import 'dart:async';

import 'package:flutter/material.dart';

import '../auth/tg_group_auth.dart';
import '../auth/tg_group_auth_page.dart';
import '../models/media_item.dart';
import '../models/reading_stats.dart';
import '../services/book_open_preferences.dart';
import '../services/app_update.dart';
import '../services/hot_update.dart';
import '../services/library_store.dart';
import '../services/media_history_store.dart';
import '../widgets/home/home_shelf.dart';
import '../widgets/mine/mine_entries.dart';
import '../widgets/mine/mine_heatmap.dart';
import '../widgets/mine/plugin_market_xp.dart';
import '../widgets/mine/rainbow_gear_button.dart';
import '../widgets/mine/mine_summary.dart';
import '../widgets/mine/mine_top_books.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'app_update_page.dart';
import 'detail_page.dart';
import 'hongguo_login_page.dart';
import 'settings_page.dart';

/// 我的：修仙档案卡下面内嵌插件市场（鸿蒙市场的观感：搜索 + 分类 +
/// 卡片网格 + 已装列表，装完直接进站点表；原凡人那套折叠插件管理
/// 已下线），再往下是阅读统计（今日阅读已挪到读得最多下面、入口列
/// 表上面，内容不变）、热力图、读得最多，最后是离线缓存 /
/// 备份与导入 / 数据库导入。应用设置在标题栏齿轮。
///
/// 统计来自本地阅读历史与实测阅读时长；页面在 tab 隐藏或被不透明路由盖住
/// 时不跟着存储刷新，下次可见时一次追上。
class MinePage extends StatefulWidget {
  const MinePage({super.key});

  @override
  State<MinePage> createState() => _MinePageState();
}

class _MinePageState extends State<MinePage> {
  ReadingStats _stats = ReadingStats.empty;
  bool _loading = true;
  late final Listenable _historyChanges;
  late final Listenable _readTimeChanges;
  Timer? _reloadTimer;
  bool _visible = false;
  bool _storeDirty = true;

  @override
  void initState() {
    super.initState();
    _historyChanges = LibraryStore.instance.historyListenable
      ..addListener(_scheduleStoreReload);
    _readTimeChanges = LibraryStore.instance.readTimeListenable
      ..addListener(_scheduleStoreReload);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasVisible = _visible;
    _visible = TickerMode.valuesOf(context).enabled;
    if (!_visible) {
      _reloadTimer?.cancel();
      _reloadTimer = null;
    } else if (!wasVisible || _storeDirty) {
      _reloadFromStore();
    }
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    _historyChanges.removeListener(_scheduleStoreReload);
    _readTimeChanges.removeListener(_scheduleStoreReload);
    super.dispose();
  }

  void _scheduleStoreReload() {
    _storeDirty = true;
    _reloadTimer?.cancel();
    _reloadTimer = null;
    if (!_visible) return;
    _reloadTimer = Timer(const Duration(milliseconds: 250), _reloadFromStore);
  }

  void _reloadFromStore() {
    if (!mounted || !_visible) return;
    _reloadTimer?.cancel();
    _reloadTimer = null;
    _storeDirty = false;
    final store = LibraryStore.instance;
    final history = store.historySnapshot();
    final stats = ReadingStats.from(
      history: history,
      readTime: store.readTimeSnapshot(),
      readTimeKinds: store.readTimeKindSnapshot(),
    );
    setState(() {
      _stats = stats;
      _loading = false;
    });
  }

  void _openEntry(Map<String, dynamic> entry) {
    openBookDetail(
      context,
      MediaItem(
        id: historyContentId(entry),
        title: '${entry['title'] ?? ''}',
        cover: '${entry['cover'] ?? ''}',
        author: '${entry['author'] ?? ''}',
        badge: '',
        ep: '',
        kind: '${entry['kind'] ?? 'book'}',
        seriesId: entry['seriesId']?.toString(),
        episodeId: entry['episodeId']?.toString(),
      ),
      entry: BookOpenEntry.shelf,
    );
  }

  @override
  Widget build(BuildContext context) {
    final today = DateUtils.dateOnly(DateTime.now());
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        title: const Text('我的'),
        centerTitle: false,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        foregroundColor: moyiInkNow,
        actions: [
          // 设置齿轮旋转发光七彩祥云圈：默认原始主题浅底下
          // 白齿轮撞色看不见（2026-12-12 用户报障），深盘垫底
          // + 七彩光圈，任何背景都看得见。
          RainbowGearButton(
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: _loading
          ? const MoyiPageBackground(
              child: Center(child: CircularProgressIndicator()),
            )
          : MoyiPageBackground(
              child: ListView(
                padding: EdgeInsets.only(bottom: homeBottomClearance(context)),
                children: [
                  const HongguoAccountTile(),
                  const SizedBox(height: 8),
                  // 自动签到在「我的」里面（2026-12-18 用户令）：
                  // 入口+状态放我的页顶部，打开软件自动签，
                  // 这里明示今日状态/连签积分，也可立即签到。
                  const MineCheckinTile(),
                  const SizedBox(height: 8),
                  // 机器人面板行在红果账号/自动签到下面、插件市场
                  // 上面（2026-12-18 用户截图澄清+「插件市场往下
                  // 移」）：列表内插入，市场自然下移不遮挡。
                  const BotPanelRow(),
                  // 软件更新行（2026-12-19 用户令「软件更新也要
                  // 从 app 里面更新」）：机器人面板下面、插件市场
                  // 上面，点开 app 内检查/下载整包/弹窗安装，
                  // 不用去面板或浏览器下载。
                  const SoftwareUpdateRow(),
                  const PluginMarketSection(key: Key('mine-plugin-section')),
                  MineHeatmap(stats: _stats, today: today),
                  MineTopBooks(rank: _stats.rank, onOpen: _openEntry),
                  MineSummary(stats: _stats, today: today),
                  const MineEntries(),
                ],
              ),
            ),
    );
  }
}

/// 「我的」页自动签到卡（2026-12-18 用户令「自动签到在我的
/// 里面」）：打开软件已绑定未签到自动签到保活，本卡明示
/// 今日状态（正在签/已签连签积分/失败原因），点按钮立即
/// 自动签到；失败放行不锁人，面板手动签兜底口径不变。
class MineCheckinTile extends StatefulWidget {
  const MineCheckinTile({super.key});

  @override
  State<MineCheckinTile> createState() => _MineCheckinTileState();
}

class _MineCheckinTileState extends State<MineCheckinTile> {
  bool _busy = false;
  bool _exchanging = false;
  String? _exchangeHint;

  Future<void> _exchange(int days) async {
    if (_exchanging) return;
    setState(() {
      _exchanging = true;
      _exchangeHint = '兑换中…';
    });
    final err = await TgGroupAuth.instance.exchangeKeepalive(days);
    if (!mounted) return;
    setState(() {
      _exchanging = false;
      _exchangeHint = err ?? '兑换成功，保活到期已顺延';
    });
  }

  Future<void> _signNow() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (!await TgGroupAuth.instance.autoCheckin(force: true)) {
        await TgGroupAuth.instance.checkNow();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final auth = TgGroupAuth.instance;
    return ValueListenableBuilder<String?>(
      valueListenable: auth.checkinStatusText,
      builder: (context, status, _) {
        final signed =
            status?.contains('已签到') == true ||
            status?.contains('免签到') == true ||
            status?.contains('今日已签到') == true;
        return Card(
          key: const ValueKey('mine-checkin-tile'),
          margin: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Text('📅', style: TextStyle(fontSize: 24)),
                title: const Text('手动签到'),
                subtitle: Text(status ?? '点「立即签到」手动签到保活'),
                trailing: FilledButton(
                  onPressed: _busy || signed ? null : _signNow,
                  child: Text(
                    _busy
                        ? '签到中…'
                        : signed
                        ? '今日已签'
                        : '立即签到',
                  ),
                ),
              ),
              ValueListenableBuilder<
                ({
                  int balance,
                  String? keepaliveUntil,
                  int daysLeft,
                  bool exempt,
                })?
              >(
                valueListenable: auth.checkinExchangeInfo,
                builder: (context, info, _) {
                  if (info == null) return const SizedBox.shrink();
                  final maxDays = info.balance ~/ 24;
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          info.exempt
                              ? '作者免签到，不用兑换保活'
                              : '可兑换积分 ${info.balance} 分 · '
                                    '24 积分兑换 1 天保活 · '
                                    '当前可兑换 $maxDays 天'
                                    '${info.keepaliveUntil != null && info.daysLeft > 0 ? ' · 保活到期 ${info.keepaliveUntil}（剩 ${info.daysLeft} 天）' : ''}',
                        ),
                        if (!info.exempt) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            children: [
                              for (final d in const [1, 7, 30])
                                OutlinedButton(
                                  onPressed:
                                      _exchanging || info.balance < d * 24
                                      ? null
                                      : () => _exchange(d),
                                  child: Text('兑 $d 天 · ${d * 24} 分'),
                                ),
                            ],
                          ),
                        ],
                        if (_exchangeHint != null) ...[
                          const SizedBox(height: 6),
                          Text(_exchangeHint!),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 机器人网页面板行（2026-12-18 用户截图澄清原话：「是红果账号
/// 下面 插件市场上面这一行」）：红果账号卡下面、插件市场卡上面
/// 整行入口，点开机器人面板签到/注册/下载/反馈，不上架市场
/// 条目。tg:// 深链直达，拉不起 https 兜底，失败明示。
class BotPanelRow extends StatelessWidget {
  const BotPanelRow({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: InkWell(
        key: const Key('mine-bot-panel-row'),
        borderRadius: BorderRadius.circular(14),
        onTap: () async {
          final opened = await launchTelegramUri(
            tgBotPanelDeepLinkUri(),
            tgBotPanelUri(),
          );
          if (!opened && context.mounted) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                const SnackBar(
                  content: Text('机器人面板打不开，检查是否安装 Telegram'),
                  duration: Duration(seconds: 2),
                ),
              );
          }
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: moyiPink.withValues(alpha: 0.18),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: moyiPink.withValues(alpha: 0.55)),
          ),
          child: Row(
            children: [
              Icon(Icons.smart_toy_outlined, size: 20, color: moyiPink),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '机器人面板',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: moyiInkNow,
                      ),
                    ),
                    // 面板行带自动签到状态（与自动签到批协调，
                    // 同一 checkinStatusText）。
                    ValueListenableBuilder<String?>(
                      valueListenable: TgGroupAuth.instance.checkinStatusText,
                      builder: (_, status, _) => Text(
                        status == null
                            ? '手动签到 · 注册 · 下载 · 反馈'
                            : '$status · 注册 · 下载 · 反馈',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: moyiMutedNow),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: 20, color: moyiMutedNow),
            ],
          ),
        ),
      ),
    );
  }
}

/// 「我的」页软件更新行（2026-12-19 用户令 app 内更新）：
/// 显当前版本，点开软件更新页在 app 内检查新版、下载整包、
/// 弹窗调系统安装器，全程不跳外部。
class SoftwareUpdateRow extends StatelessWidget {
  const SoftwareUpdateRow({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: InkWell(
        key: const Key('mine-software-update-row'),
        borderRadius: BorderRadius.circular(14),
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute<void>(builder: (_) => const AppUpdatePage()),
        ),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: moyiPink.withValues(alpha: 0.18),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: moyiPink.withValues(alpha: 0.55)),
          ),
          child: Row(
            children: [
              Icon(Icons.system_update_alt, size: 20, color: moyiPink),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '软件更新',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: moyiInkNow,
                      ),
                    ),
                    FutureBuilder<AppVersion>(
                      future: AppUpdateChecker.instance.currentVersion(),
                      builder: (_, snap) => Text(
                        snap.hasData
                            ? '当前 ${HotUpdateService.versionLabel(snap.data.toString(), HotUpdateService.instance.state.value.currentPatch, targetVersion: HotUpdateService.instance.state.value.currentTargetVersion)} · 点开在 app 内检查更新'
                            : '点开在 app 内检查更新',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: moyiMutedNow),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: 20, color: moyiMutedNow),
            ],
          ),
        ),
      ),
    );
  }
}
