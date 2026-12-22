import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../services/download_manager.dart';
import '../../services/poster_cache.dart';
import '../home/home_design.dart';

/// One grouped work in the download manager (upstream de1cbae4ae +
/// 3b3986bb72 card layout, sync30 adapted to local palette/cover stack).
class DownloadTaskCard extends StatelessWidget {
  const DownloadTaskCard({
    super.key,
    required this.item,
    required this.onPause,
    required this.onResume,
    required this.onCancel,
    required this.onDismiss,
  });

  final DownloadTaskItem item;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onCancel;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: 52,
              height: 70,
              child: item.cover.isEmpty
                  ? ColoredBox(
                      color: palette.soft,
                      child: Icon(
                        LucideIcons.download,
                        color: palette.muted,
                        size: 20,
                      ),
                    )
                  : CachedNetworkImage(
                      cacheManager: PosterCache.instance,
                      imageUrl: item.cover,
                      fit: BoxFit.cover,
                      memCacheWidth: 156,
                      errorWidget: (_, _, _) => ColoredBox(
                        color: palette.soft,
                        child: Icon(
                          LucideIcons.download,
                          color: palette.muted,
                          size: 20,
                        ),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        item.title.isEmpty ? '未命名' : item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: palette.ink,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _StatusChip(item: item),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${item.kindLabel} · ${item.detailText}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: palette.muted, fontSize: 12),
                ),
                if (item.progress != null && !item.isTerminal) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: item.progress!.clamp(0.0, 1.0),
                    minHeight: 4,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ],
                if (item.errorMessage != null &&
                    item.status == DownloadTaskStatus.failed) ...[
                  const SizedBox(height: 4),
                  Text(
                    item.errorMessage!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: palette.muted, fontSize: 11.5),
                  ),
                ],
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (item.canPause)
                      TextButton.icon(
                        key: ValueKey('download_pause_${item.id}'),
                        onPressed: onPause,
                        icon: const Icon(LucideIcons.pause, size: 15),
                        label: const Text('暂停'),
                      ),
                    if (item.canResume)
                      TextButton.icon(
                        key: ValueKey('download_resume_${item.id}'),
                        onPressed: onResume,
                        icon: const Icon(LucideIcons.play, size: 15),
                        label: Text(
                          item.status == DownloadTaskStatus.failed
                              ? '重试'
                              : '继续',
                        ),
                      ),
                    if (item.canCancel)
                      TextButton.icon(
                        key: ValueKey('download_cancel_${item.id}'),
                        onPressed: onCancel,
                        icon: const Icon(LucideIcons.x, size: 15),
                        label: const Text('停止'),
                      ),
                    if (item.canDismiss)
                      TextButton(
                        key: ValueKey('download_dismiss_${item.id}'),
                        onPressed: onDismiss,
                        child: const Text('清除记录'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.item});

  final DownloadTaskItem item;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final color = switch (item.status) {
      DownloadTaskStatus.downloading => HomePalette.accent,
      DownloadTaskStatus.waiting => palette.muted,
      DownloadTaskStatus.paused => palette.muted,
      DownloadTaskStatus.completed => Colors.green,
      DownloadTaskStatus.failed => Colors.redAccent,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        item.statusText,
        style: TextStyle(color: color, fontSize: 11),
      ),
    );
  }
}
