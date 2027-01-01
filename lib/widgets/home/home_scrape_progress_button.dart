import 'dart:async';

import 'package:flutter/material.dart';

import '../../cloud_drive/pan_scrape_auto_queue.dart';
import '../../cloud_drive/pan_scrape_log.dart';
import '../../cloud_drive/pan_scrape_settings.dart';

/// 网盘档顶栏刮削进度钮（2026-12-12 用户令，12.89）：顶替
/// 原刷新钮位置。刮削中环形进度旋转（有总数定值＋百分比，
/// 发现阶段不定值转），静止时云下载图标表明是刮削入口；
/// 点击弹进度视图。数据接现有刮削队列快照与刮削日志，
/// 不新造计数；后台刮削（前台服务）在跑时一样转。
class HomeScrapeProgressButton extends StatelessWidget {
  const HomeScrapeProgressButton({super.key, this.onlyWhenActive = false});

  /// 网盘底栏页用：刮削时显旋转圆圈，停了整钮消失，
  /// 不留静止入口占顶部位置。
  final bool onlyWhenActive;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PanScrapeProgressSnapshot>(
      valueListenable: PanScrapeAutoBootstrap.progressListenable,
      builder: (context, snapshot, _) {
        return ValueListenableBuilder<({int done, int total})?>(
          valueListenable: PanScrapeAutoBootstrap.pageScrapeProgress,
          builder: (context, page, _) {
            final aggregate = snapshot.aggregate;
            // 页内补刮也算在刮：后台队列没开时圆圈照样转
            // （2027-01-01 用户令右上角圆圈在转），百分比
            // 优先页内计数，其次队列聚合。
            final active = snapshot.active || page != null;
            final fraction = page != null && page.total > 0
                ? (page.done / page.total).clamp(0.0, 1.0)
                : aggregate.scrapeTotal > 0
                ? (aggregate.scrapeDone / aggregate.scrapeTotal).clamp(0.0, 1.0)
                : null;
            if (onlyWhenActive && !active) return const SizedBox.shrink();
            return Tooltip(
              message: '刮削进度',
              child: GestureDetector(
                key: const Key('home_brand_scrape_progress'),
                behavior: HitTestBehavior.opaque,
                onTap: () => unawaited(_showProgress(context)),
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withValues(alpha: 0.12),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.35),
                    ),
                  ),
                  child: active
                      ? Stack(
                          alignment: Alignment.center,
                          children: [
                            SizedBox(
                              width: 26,
                              height: 26,
                              // 不定值才真旋转；定值弧静止不动，
                              // 用户要的是刮削时圆圈转，百分比照显。
                              child: CircularProgressIndicator(
                                value: null,
                                strokeWidth: 2.5,
                                color: Colors.white,
                                backgroundColor: Colors.white.withValues(
                                  alpha: 0.25,
                                ),
                              ),
                            ),
                            if (fraction != null &&
                                (page != null || !aggregate.discovering))
                              Text(
                                '${(fraction * 100).round()}',
                                style: const TextStyle(
                                  fontSize: 9,
                                  height: 1,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                          ],
                        )
                      : const Icon(
                          Icons.cloud_download_outlined,
                          size: 19,
                          color: Colors.white,
                        ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showProgress(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (context) => const _ScrapeProgressDialog(),
    );
  }
}

/// 进度视图：先打开再异步补未识别数/开关状态（日志与设置
/// 读取慢不挡弹窗出现）。
class _ScrapeProgressDialog extends StatefulWidget {
  const _ScrapeProgressDialog();

  @override
  State<_ScrapeProgressDialog> createState() => _ScrapeProgressDialogState();
}

class _ScrapeProgressDialogState extends State<_ScrapeProgressDialog> {
  int _unidentified = -1;
  bool? _autoScrape;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final text = await PanScrapeLog.instance.readText();
      if (mounted) {
        setState(() {
          // 按条目最新结果计数，不数历史行（旧口径 511 条
          // 多是历次重刮与已刮成的旧账）。
          _unidentified = panScrapeLogUnidentifiedCount(text);
        });
      }
    } catch (_) {}
    try {
      final auto = (await PanScrapeSettingsStore().load()).autoScrape;
      if (mounted) setState(() => _autoScrape = auto);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final queue = PanScrapeAutoBootstrap.queueOrNull;
    final snapshot = PanScrapeAutoBootstrap.progressListenable.value;
    final aggregate = snapshot.aggregate;
    final inFlight = queue?.inFlightNames ?? const <String>[];
    final pending = queue?.pendingCount ?? 0;
    // 限流本身就算 active，旧条件 rateLimited && !active
    // 永不成立，限流等待被误显「后台刮削中 已刮 0/0」。
    final status = _autoScrape == false
        ? '刮削开关已关闭（设置里打开后开始刮削）'
        : aggregate.rateLimited
        ? '请求太频繁，稍后自动继续刮削'
        : snapshot.active
        ? (PanScrapeAutoBootstrap.foregroundRunning
              ? '后台刮削中（前台服务保活，退出应用继续刮）'
              : '刮削中')
        : '刮削已完成或暂无待刮';
    return AlertDialog(
      title: const Text('刮削进度'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(status),
          const SizedBox(height: 8),
          if (aggregate.discovering)
            Text('正在发现网盘视频，已发现 ${aggregate.discovered} 条')
          else
            Text('已刮 ${aggregate.scrapeDone} / ${aggregate.scrapeTotal}'),
          if (pending > 0) Text('排队待刮 $pending 条'),
          if (aggregate.disposing > 0)
            Text('正在整理未识别/广告条目 ${aggregate.disposing} 条'),
          if (inFlight.isNotEmpty) Text('当前在刮：${inFlight.take(3).join('、')}'),
          if (_unidentified >= 0) Text('未识别 $_unidentified 条（见刮削日志）'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('知道了'),
        ),
      ],
    );
  }
}
