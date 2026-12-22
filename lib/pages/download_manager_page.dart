import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/download_manager.dart';
import '../widgets/cache/download_task_card.dart';
import '../widgets/home/home_design.dart';

/// 下载管理：小说整本 / 听书 / 短剧下载任务的统一列表（上游 de1cbae4ae
/// 「离线缓存屏升级下载管理器」+ 3b3986bb72 布局打磨，sync30 适配）。
/// 已完成内容的浏览/清理仍走各自离线缓存页。
enum _DownloadFilter { all, active, paused, failed, completed }

class DownloadManagerPage extends StatefulWidget {
  const DownloadManagerPage({super.key, this.manager});

  final DownloadManager? manager;

  @override
  State<DownloadManagerPage> createState() => _DownloadManagerPageState();
}

class _DownloadManagerPageState extends State<DownloadManagerPage> {
  late final DownloadManager _manager = widget.manager ?? DownloadManager();
  _DownloadFilter _filter = _DownloadFilter.all;

  bool _matches(DownloadTaskItem item) => switch (_filter) {
    _DownloadFilter.all => true,
    _DownloadFilter.active => item.isActive,
    _DownloadFilter.paused => item.status == DownloadTaskStatus.paused,
    _DownloadFilter.failed => item.status == DownloadTaskStatus.failed,
    _DownloadFilter.completed => item.status == DownloadTaskStatus.completed,
  };

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        title: const Text('下载管理'),
        actions: [
          IconButton(
            key: const ValueKey('download_pause_all'),
            tooltip: '全部暂停',
            icon: const Icon(LucideIcons.pause),
            onPressed: _manager.pauseAll,
          ),
          IconButton(
            key: const ValueKey('download_resume_all'),
            tooltip: '全部继续',
            icon: const Icon(LucideIcons.play),
            onPressed: _manager.resumeAll,
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: _manager.changes,
        builder: (context, _) {
          final all = _manager.tasks;
          final items = all.where(_matches).toList(growable: false);
          return Column(
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Row(
                  children: [
                    for (final (filter, label) in const [
                      (_DownloadFilter.all, '全部'),
                      (_DownloadFilter.active, '下载中'),
                      (_DownloadFilter.paused, '已暂停'),
                      (_DownloadFilter.failed, '失败'),
                      (_DownloadFilter.completed, '已完成'),
                    ]) ...[
                      ChoiceChip(
                        key: ValueKey('download_filter_${filter.name}'),
                        label: Text(label),
                        selected: _filter == filter,
                        onSelected: (_) => setState(() => _filter = filter),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ],
                ),
              ),
              Expanded(
                child: items.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              LucideIcons.download,
                              size: 36,
                              color: palette.muted,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              all.isEmpty ? '暂无下载任务' : '这一类暂无任务',
                              style: TextStyle(color: palette.muted),
                            ),
                          ],
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                        itemCount: items.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          final item = items[index];
                          return DownloadTaskCard(
                            key: ValueKey('download_task_${item.id}'),
                            item: item,
                            onPause: () => _manager.pause(item),
                            onResume: () => _manager.resume(item),
                            onCancel: () => _manager.cancel(item),
                            onDismiss: () => setState(() {
                              _manager.dismiss(item);
                            }),
                          );
                        },
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}
