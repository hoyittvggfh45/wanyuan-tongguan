import '../models/book_detail.dart';
import '../models/media_item.dart';
import 'api_client.dart';

typedef BookDirectoryLoader = Future<List<Chapter>> Function(String bookId);
typedef BookChapterCountLoader = Future<int> Function(String bookId);
typedef BookUpdateBatchLoader =
    Future<Map<String, BookUpdateSnapshot>> Function(List<String> bookIds);
typedef BookUpdateSnapshotLoader =
    Future<BookUpdateSnapshot> Function(String bookId);

Future<List<Chapter>> loadBookDirectory(String bookId) async =>
    (await ApiClient.instance.directoryChapters(
      bookId,
    )).expand((volume) => volume).toList(growable: false);

class BookUpdateSnapshot {
  const BookUpdateSnapshot({
    this.chapterCount = 0,
    this.title = '',
    this.cover = '',
    this.author = '',
  });

  final int chapterCount;
  final String title;
  final String cover;
  final String author;
}

Future<BookUpdateSnapshot> loadBookUpdateSnapshot(String bookId) async {
  final detail = BookDetail.fromPayload(
    await ApiClient.instance.detail(bookId),
  );
  return BookUpdateSnapshot(
    chapterCount: detail.serialCount,
    title: detail.title,
    cover: detail.cover,
    author: detail.author.name,
  );
}

/// 一轮批量更新探测（上游 a0222e93 适配）：`bookapi/multi-detail` 一次
/// 问一批，替代逐本打 `/detail`。本地核心与上游预编译核心版本体系不同、
/// 可能还没有 `/api/v1/books/batch` 路由，所以批量失败或整批无结果时
/// 回落逐本（3 并发，与旧书架探测同口径），更新检测不因缺路由而失效；
/// 批量成功但缺个别 id 时只对缺项逐本补。
Future<Map<String, BookUpdateSnapshot>> loadBookUpdateSnapshots(
  List<String> bookIds,
) async {
  final ids = [
    for (final id in bookIds)
      if (id.isNotEmpty) id,
  ];
  if (ids.isEmpty) return const {};
  final out = <String, BookUpdateSnapshot>{};
  try {
    final rows = await ApiClient.instance.bookDetailsBatch(ids);
    for (final row in rows) {
      final detail = BookDetail.fromPayload(row);
      if (detail.bookId.isEmpty) continue;
      out[detail.bookId] = BookUpdateSnapshot(
        chapterCount: detail.serialCount,
        title: detail.title,
        cover: detail.cover,
        author: detail.author.name,
      );
    }
  } catch (_) {
    out.clear();
  }
  final missing = [
    for (final id in ids)
      if (!out.containsKey(id)) id,
  ];
  for (var i = 0; i < missing.length; i += 3) {
    await Future.wait(
      missing.skip(i).take(3).map((id) async {
        try {
          out[id] = await loadBookUpdateSnapshot(id);
        } catch (_) {
          // 单本失败不阻塞其它书的更新检测。
        }
      }),
    );
  }
  return out;
}

Future<int> loadBookChapterCount(String bookId) async =>
    (await loadBookUpdateSnapshot(bookId)).chapterCount;
