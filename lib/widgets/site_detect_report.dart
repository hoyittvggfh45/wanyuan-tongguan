// 一键检测报告弹窗（2026-12-08 用户令「检测完弹报告」）。
//
// 检测是后台静默跑的，站点库弹窗可能已经关了，所以报告走
// **根导航**：主程序首帧后把导航键 bind 进来（main.dart，与
// ExternalIntakePresenter 同点位），弹窗从根上出，不依赖是谁点的。
// 没有根键时（测试/单页）退回调用方给的 context。

import 'package:flutter/material.dart';

import '../services/site_detect_batch.dart';
import '../services/source_detect.dart';
import 'xp/xp_dialog.dart';

class SiteDetectReportPresenter {
  SiteDetectReportPresenter._();

  static final SiteDetectReportPresenter instance =
      SiteDetectReportPresenter._();

  /// 测试用新实例（生产只用 [instance] 单例）。
  @visibleForTesting
  factory SiteDetectReportPresenter.testInstance() =>
      SiteDetectReportPresenter._();

  GlobalKey<NavigatorState>? _navigatorKey;

  /// 绑定根导航键（幂等，只认第一次）。
  void bind(GlobalKey<NavigatorState> navigatorKey) {
    _navigatorKey ??= navigatorKey;
  }

  Future<void> show(
    List<DetectOutcome> outcomes, {
    BuildContext? fallbackContext,
  }) async {
    if (outcomes.isEmpty) return;
    final navigatorContext = _navigatorKey?.currentState?.overlay?.context;
    final context = navigatorContext ?? fallbackContext;
    if (context == null || !context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => SiteDetectReportDialog(outcomes: outcomes),
    );
  }
}

/// 检测报告（取流口径）：取流成功几个、未算成功几个、检测失败
/// 几个、未判几个；确认失败已自动卸载/删除的逐条列清单计数，
/// 失败未卸载的逐条列名带原因。
class SiteDetectReportDialog extends StatelessWidget {
  const SiteDetectReportDialog({super.key, required this.outcomes});

  final List<DetectOutcome> outcomes;

  @override
  Widget build(BuildContext context) {
    final usable = [
      for (final outcome in outcomes)
        if (outcome.state == DetectState.ok) outcome,
    ];
    final partial = [
      for (final outcome in outcomes)
        if (outcome.state == DetectState.part) outcome,
    ];
    final dead = [
      for (final outcome in outcomes)
        if (outcome.state == DetectState.dead) outcome,
    ];
    final unknown = [
      for (final outcome in outcomes)
        if (outcome.state == DetectState.none) outcome,
    ];
    final cleanup = SiteDetectResults.instance.lastCleanup;
    final removedIds = cleanup?.removedIds.toSet() ?? const <String>{};
    final keptDead = [
      for (final outcome in dead)
        if (!removedIds.contains(outcome.siteId)) outcome,
    ];
    return XpAlertDialog(
      key: const ValueKey('site-detect-report'),
      title: const Text('检测完成'),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '共检测 ${outcomes.length} 个站：取流成功 ${usable.length} · '
                '未算成功 ${partial.length} · 检测失败 ${dead.length}'
                '${unknown.isEmpty ? '' : ' · 未判 ${unknown.length}'}',
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 4),
              const Text(
                '口径：取流成功能播放才算成功；超时未判不卸载不删除。',
                style: TextStyle(fontSize: 12),
              ),
              if (cleanup != null && cleanup.networkAbort) ...[
                const SizedBox(height: 10),
                const Text(
                  '多数站点连接失败，疑似断网，本轮未卸载任何站。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
              if (cleanup != null && cleanup.removed.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  '确认失败已自动卸载/删除 ${cleanup.removed.length} 个'
                  '（复测共三轮全失败）：',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                for (final removed in cleanup.removed)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '· ${removed.name}　${removed.action}　${removed.detail}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (keptDead.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  '检测失败未卸载 ${keptDead.length} 个'
                  '（复测活了/盾挡/壳侧未判，保留标记）：',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                for (final outcome in keptDead)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '· ${outcome.name}　'
                      '${outcome.failReason.isEmpty ? outcome.detail : outcome.failReason}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (unknown.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  '未判 ${unknown.length} 个（慢网超时/盾挡，不卸载）：'
                  '${unknown.map((o) => o.name).join('、')}',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
              if (usable.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  '取流成功站已置顶：${usable.map((o) => o.name).join('、')}',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (keptDead.isNotEmpty)
          TextButton(
            key: const ValueKey('site-detect-report-clear-dead'),
            onPressed: () {
              SiteDetectResults.instance.clearDead();
              Navigator.of(context).pop();
            },
            child: const Text('清掉失败标记'),
          ),
        TextButton(
          key: const ValueKey('site-detect-report-ok'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('知道了'),
        ),
      ],
    );
  }
}
