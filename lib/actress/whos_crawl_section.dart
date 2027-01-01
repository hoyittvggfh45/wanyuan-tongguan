import 'dart:async';

import 'package:flutter/material.dart';

import '../widgets/xp/xp_whos_crawl_window.dart';
import 'whos_crawl_service.dart';
import 'whos_crawl_settings.dart';

/// 导入数据库设置处（女优库设置弹窗）的「一键爬取」入口区：
/// 只放状态与开窗钮——点开直接弹 XP 爬取窗口，设置全长在
/// 窗口里（2026-12-03 界面定版：钮之后只有那一个窗口，不许
/// 再套一层设置页）。保存路径与窗口里同一个值、两边同步
/// （同一个 prefs 键，窗口里改了这边跟着变）。
class WhosCrawlSection extends StatefulWidget {
  const WhosCrawlSection({
    super.key,
    this.service,
    this.popBeforeShow = true,
    this.initializeOnMount = true,
  });

  /// 测试注入用；缺省走进程级单例服务。
  final WhosCrawlService? service;

  /// 设置弹窗里打开时先收弹窗；数据库管理页内嵌时该页自己
  /// 挂着窗口宿主，不能把管理页也一起弹掉。
  final bool popBeforeShow;

  /// 管理页只借状态面与开窗钮，不在每次渲染管理页时主动
  /// 初始化爬取工作区；窗口打开后由窗口/服务自己初始化。
  final bool initializeOnMount;

  @override
  State<WhosCrawlSection> createState() => _WhosCrawlSectionState();
}

class _WhosCrawlSectionState extends State<WhosCrawlSection> {
  WhosCrawlService get _service => widget.service ?? WhosCrawlService.instance;

  @override
  void initState() {
    super.initState();
    if (widget.initializeOnMount) {
      unawaited(_service.ensureInitialized());
    }
  }

  @override
  Widget build(BuildContext context) {
    // who's/8k 壳内一键爬取入口隐藏（2026-12-31 批准
    // 演员库插件化批1：不进插件、入口隐藏）。只藏入口，
    // 爬取服务/窗口代码保留（服务端管线不受影响），
    // 过渡期演员库其余功能照常。
    return const SizedBox.shrink();
    // ignore: dead_code
    final colors = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
      child: ValueListenableBuilder<WhosCrawlState>(
        valueListenable: _service.state,
        builder: (context, state, _) {
          final status = _statusText(state);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 2),
                child: Icon(Icons.circle, size: 8),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('一键爬取（whos / 8k影库）', style: textStyle.titleSmall),
                    const SizedBox(height: 2),
                    Text(
                      '把 whos 全站或 8k影库整站（女优、片商、分类、详情播放链接）'
                      '爬进各自的累积库（${WhosSavePath.dbFileName} / '
                      '${WhosSavePath.ykDbFileName}，互不覆盖），断了能续。',
                      style: textStyle.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    if (state.saveDir.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        '保存到：${state.saveDir}',
                        style: textStyle.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (status.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        status,
                        style: textStyle.bodySmall?.copyWith(
                          color: state.running
                              ? colors.primary
                              : colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () {
                  // 设置弹窗里先收弹窗再开 XP 窗口（窗口宿主挂
                  // 在页面 Stack 里，弹窗不收会盖在窗口上）；管
                  // 理页内嵌时直接在本页宿主上开窗。
                  if (widget.popBeforeShow) Navigator.of(context).pop();
                  WhosCrawlWindowController.instance.show();
                },
                child: const Text('打开'),
              ),
            ],
          );
        },
      ),
    );
  }

  String _statusText(WhosCrawlState state) {
    if (state.running) {
      final phase = state.currentPhase?.label ?? '';
      final pct = state.runFraction == null
          ? ''
          : ' ${(state.runFraction! * 100).toStringAsFixed(0)}%';
      return '爬取中：$phase ${state.runDone}/${state.runTotal}$pct'
          '（关掉弹窗也继续跑）';
    }
    if (state.runState == WhosCrawlRunState.completed) {
      return '上次爬取已完成，库已更新。';
    }
    if (state.hasResumableWork) {
      return '${state.storeSummary}，点开可继续。';
    }
    return '';
  }
}
