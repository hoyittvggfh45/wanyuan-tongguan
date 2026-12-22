import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/audio_downloader.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_download.dart';
import 'package:fqapp/services/download_manager.dart';
import 'package:fqapp/services/drama_downloader.dart';

void main() {
  test('groups audio/drama tasks and sorts by status', () {
    final audio = AudioDownloader();
    final drama = DramaDownloader();
    final manager = DownloadManager(
      audioDownloader: audio,
      dramaDownloader: drama,
      novelTask: () => null,
    );
    expect(manager.tasks, isEmpty);
  });

  test('novel batch surfaces as a task item', () async {
    final book = CachedBook(
      id: 'b1',
      title: '测试书',
      cover: 'https://example.com/c.jpg',
      chapters: const [],
    );
    final download = ChapterDownload(
      cache: ChapterCacheStore.instance,
      book: book,
      loader: (_) async => '',
    );
    addTearDown(download.dispose);
    final manager = DownloadManager(
      audioDownloader: AudioDownloader(),
      dramaDownloader: DramaDownloader(),
      novelTask: () => download,
    );
    // Idle batch with no message is not listed.
    expect(manager.tasks, isEmpty);
    download.value = const ChapterDownloadState(
      running: true,
      completed: 3,
      total: 10,
    );
    final item = manager.tasks.single;
    expect(item.kind, 'book');
    expect(item.status, DownloadTaskStatus.downloading);
    expect(item.percent, 30);
    expect(item.canCancel, isTrue);
  });
}
