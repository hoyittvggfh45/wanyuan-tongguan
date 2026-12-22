import 'package:flutter/foundation.dart';

import 'audio_downloader.dart';
import 'chapter_download.dart';
import 'drama_downloader.dart';

/// Unified status of a grouped download task in the download manager UI.
/// (Upstream de1cbae4ae + 3b3986bb72, sync30 adapted: local has no comic
/// downloader / cached-library aggregator, so sources are novel/audio/drama
/// and the novel side reads the single [WholeBookDownload.active] batch.)
enum DownloadTaskStatus { waiting, downloading, paused, completed, failed }

/// Backing downloader source for a [DownloadTaskItem].
enum DownloadTaskSource { novel, audio, drama }

/// Immutable snapshot of one grouped work in the download management screen.
@immutable
class DownloadTaskItem {
  const DownloadTaskItem({
    required this.id,
    required this.kind,
    required this.title,
    required this.cover,
    required this.status,
    required this.completedUnits,
    required this.totalUnits,
    required this.unitLabel,
    required this.detailText,
    this.progress,
    this.failedUnits = 0,
    this.errorMessage,
    this.canPause = false,
    this.canResume = false,
    this.canCancel = false,
    this.canDismiss = false,
    this.source = DownloadTaskSource.novel,
    this.targetId = '',
    this.toneId,
  });

  final String id;
  final String kind;
  final String title;
  final String cover;
  final DownloadTaskStatus status;
  final int completedUnits;
  final int totalUnits;
  final String unitLabel;
  final double? progress;
  final int failedUnits;
  final String detailText;
  final String? errorMessage;
  final bool canPause;
  final bool canResume;
  final bool canCancel;
  final bool canDismiss;
  final DownloadTaskSource source;
  final String targetId;
  final String? toneId;

  int? get percent =>
      progress == null ? null : (progress! * 100).round().clamp(0, 100);

  bool get isActive =>
      status == DownloadTaskStatus.downloading ||
      status == DownloadTaskStatus.waiting;

  bool get isTerminal =>
      status == DownloadTaskStatus.completed ||
      status == DownloadTaskStatus.failed;

  String get statusText => switch (status) {
    DownloadTaskStatus.waiting => '排队中',
    DownloadTaskStatus.downloading => '下载中',
    DownloadTaskStatus.paused => '已暂停',
    DownloadTaskStatus.completed => '已完成',
    DownloadTaskStatus.failed => '下载失败',
  };

  String get kindLabel => switch (kind) {
    'book' => '小说',
    'manga' => '漫画',
    'audio' => '听书',
    'manju' => '漫剧',
    'video' => '短剧',
    _ => '内容',
  };
}

/// Aggregates live download tasks across novel, audio, and drama downloaders
/// into work-level entries with unified pause/resume/cancel.
class DownloadManager {
  DownloadManager({
    AudioDownloader? audioDownloader,
    DramaDownloader? dramaDownloader,
    ChapterDownload? Function()? novelTask,
  }) : audioDownloader = audioDownloader ?? AudioDownloader.instance,
       dramaDownloader = dramaDownloader ?? DramaDownloader.instance,
       _novelTask = novelTask ?? (() => WholeBookDownload.active);

  final AudioDownloader audioDownloader;
  final DramaDownloader dramaDownloader;
  final ChapterDownload? Function() _novelTask;

  Listenable get changes =>
      Listenable.merge([audioDownloader, dramaDownloader, ?_novelTask()]);

  List<DownloadTaskItem> get tasks {
    final items = <DownloadTaskItem>[
      ..._novelTasks(),
      ..._audioTasks(),
      ..._dramaTasks(),
    ];
    items.sort((a, b) => _sortRank(a.status).compareTo(_sortRank(b.status)));
    return List.unmodifiable(items);
  }

  static int _sortRank(DownloadTaskStatus status) => switch (status) {
    DownloadTaskStatus.downloading => 0,
    DownloadTaskStatus.waiting => 1,
    DownloadTaskStatus.paused => 2,
    DownloadTaskStatus.failed => 3,
    DownloadTaskStatus.completed => 4,
  };

  List<DownloadTaskItem> _novelTasks() {
    final download = _novelTask();
    if (download == null) return const [];
    final state = download.value;
    if (!state.running && state.message == null) return const [];
    final failed =
        !state.running &&
        state.message != null &&
        state.completed < state.total &&
        !state.message!.startsWith('已停止');
    final status = state.running
        ? DownloadTaskStatus.downloading
        : failed
        ? DownloadTaskStatus.failed
        : DownloadTaskStatus.completed;
    final progress = state.total > 0
        ? state.fraction.clamp(0.0, 1.0)
        : (status == DownloadTaskStatus.completed ? 1.0 : 0.0);
    final percent = (progress * 100).round().clamp(0, 100);
    return [
      DownloadTaskItem(
        id: 'book:${download.book.id}',
        kind: 'book',
        title: download.book.title,
        cover: download.book.cover,
        status: status,
        completedUnits: state.completed,
        totalUnits: state.total,
        unitLabel: '章',
        progress: progress,
        detailText: switch (status) {
          DownloadTaskStatus.downloading =>
            state.total > 0
                ? '已下 ${state.completed}/${state.total} 章 · $percent%'
                : '准备下载…',
          DownloadTaskStatus.failed =>
            state.message ?? '已保存 ${state.completed}/${state.total} 章',
          _ => state.message ?? '下载完成 · 共 ${state.completed} 章，可离线阅读',
        },
        errorMessage: failed ? state.message : null,
        canCancel: state.running,
        canDismiss: !state.running,
        source: DownloadTaskSource.novel,
        targetId: download.book.id,
      ),
    ];
  }

  List<DownloadTaskItem> _audioTasks() {
    final groups = <String, List<AudioDownloadTask>>{};
    for (final task in audioDownloader.value) {
      groups.putIfAbsent('${task.bookId}|${task.toneId}', () => []).add(task);
    }
    return [
      for (final entry in groups.entries)
        _groupItem(
          id: 'audio:${entry.key}',
          kind: 'audio',
          title: entry.value.first.title,
          unitLabel: '章',
          statuses: [for (final t in entry.value) t.status.name],
          completed: entry.value
              .where((t) => t.status == AudioDownloadStatus.completed)
              .length,
          total: entry.value.length,
          failed: entry.value
              .where((t) => t.status == AudioDownloadStatus.failed)
              .length,
          error: entry.value
              .map((t) => t.error)
              .whereType<String>()
              .firstOrNull,
          source: DownloadTaskSource.audio,
          targetId: entry.value.first.bookId,
          toneId: entry.value.first.toneId,
        ),
    ];
  }

  List<DownloadTaskItem> _dramaTasks() {
    final groups = <String, List<DramaDownloadTask>>{};
    for (final task in dramaDownloader.value) {
      groups.putIfAbsent(task.seriesId, () => []).add(task);
    }
    return [
      for (final entry in groups.entries)
        _groupItem(
          id: 'drama:${entry.key}',
          kind: 'video',
          title: entry.value.first.title,
          unitLabel: '集',
          statuses: [for (final t in entry.value) t.status.name],
          completed: entry.value
              .where((t) => t.status == DramaDownloadStatus.completed)
              .length,
          total: entry.value.length,
          failed: entry.value
              .where((t) => t.status == DramaDownloadStatus.failed)
              .length,
          error: entry.value
              .map((t) => t.error)
              .whereType<String>()
              .firstOrNull,
          source: DownloadTaskSource.drama,
          targetId: entry.key,
        ),
    ];
  }

  DownloadTaskItem _groupItem({
    required String id,
    required String kind,
    required String title,
    required String unitLabel,
    required List<String> statuses,
    required int completed,
    required int total,
    required int failed,
    required String? error,
    required DownloadTaskSource source,
    required String targetId,
    String? toneId,
  }) {
    final status = statuses.contains('downloading')
        ? DownloadTaskStatus.downloading
        : statuses.contains('waiting')
        ? DownloadTaskStatus.waiting
        : statuses.contains('paused')
        ? DownloadTaskStatus.paused
        : failed > 0 && completed < total
        ? DownloadTaskStatus.failed
        : DownloadTaskStatus.completed;
    final progress = total > 0 ? completed / total : null;
    final percent = progress == null ? 0 : (progress * 100).round();
    return DownloadTaskItem(
      id: id,
      kind: kind,
      title: title,
      cover: '',
      status: status,
      completedUnits: completed,
      totalUnits: total,
      unitLabel: unitLabel,
      progress: progress,
      failedUnits: failed,
      detailText: switch (status) {
        DownloadTaskStatus.downloading =>
          '已下 $completed/$total $unitLabel · $percent%',
        DownloadTaskStatus.waiting => '排队中 · $completed/$total $unitLabel',
        DownloadTaskStatus.paused => '已暂停 · 已下 $completed/$total $unitLabel',
        DownloadTaskStatus.failed =>
          '已保存 $completed/$total $unitLabel，$failed $unitLabel失败，可重试',
        DownloadTaskStatus.completed => '下载完成 · 共 $completed $unitLabel',
      },
      errorMessage: error,
      canPause:
          status == DownloadTaskStatus.downloading ||
          status == DownloadTaskStatus.waiting,
      canResume:
          status == DownloadTaskStatus.paused ||
          status == DownloadTaskStatus.failed,
      source: source,
      targetId: targetId,
      toneId: toneId,
    );
  }

  void pause(DownloadTaskItem item) {
    switch (item.source) {
      case DownloadTaskSource.novel:
        _novelTask()?.cancel();
      case DownloadTaskSource.audio:
        for (final t in audioDownloader.value) {
          if (t.bookId == item.targetId && t.toneId == item.toneId) {
            audioDownloader.pause(t.itemId, toneId: t.toneId);
          }
        }
      case DownloadTaskSource.drama:
        for (final t in dramaDownloader.value) {
          if (t.seriesId == item.targetId) dramaDownloader.pause(t.itemId);
        }
    }
  }

  void resume(DownloadTaskItem item) {
    switch (item.source) {
      case DownloadTaskSource.novel:
        break; // 本地整本批次无暂停续下，失败后从详情页重新发起。
      case DownloadTaskSource.audio:
        for (final t in audioDownloader.value) {
          if (t.bookId == item.targetId && t.toneId == item.toneId) {
            audioDownloader.resume(t.itemId, toneId: t.toneId);
          }
        }
      case DownloadTaskSource.drama:
        for (final t in dramaDownloader.value) {
          if (t.seriesId == item.targetId) dramaDownloader.resume(t.itemId);
        }
    }
  }

  void cancel(DownloadTaskItem item) => pause(item);

  void dismiss(DownloadTaskItem item) {
    if (item.source == DownloadTaskSource.novel) {
      final download = _novelTask();
      if (download != null) WholeBookDownload.release(download);
    }
  }

  void pauseAll() {
    audioDownloader.pauseAll();
    dramaDownloader.pauseAll();
  }

  void resumeAll() {
    audioDownloader.resumeAll();
    dramaDownloader.resumeAll();
  }
}
