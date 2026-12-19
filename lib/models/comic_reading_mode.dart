/// 漫画阅读模式：条漫（连续滚动）与翻页（单页卷页）。
///
/// 持久化口径（行为自研，键名与上游一致便于对照）：每本书一份
/// `comic_reader_mode.<bookId>`，另存一份全局默认
/// `comic_reader_default_reading_mode`，新书没存过时用默认，
/// 都没存过时条漫。切换模式时两份一起更新。
enum ComicReadingMode {
  strip('strip'),
  paged('paged');

  const ComicReadingMode(this.storageValue);

  final String storageValue;

  bool get isPaged => this == ComicReadingMode.paged;

  static ComicReadingMode? parse(Object? value) => switch (value) {
    'strip' => ComicReadingMode.strip,
    'paged' => ComicReadingMode.paged,
    _ => null,
  };

  static String keyForBook(String bookId) => 'comic_reader_mode.$bookId';

  static const String defaultKey = 'comic_reader_default_reading_mode';
}
