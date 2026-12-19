import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/chapter_media.dart';
import 'package:fqapp/models/comic_reading_mode.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/comic_reader_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/comic_page_layout.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/widgets/comic/comic_image_tile.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ui.Image portrait;
  late ui.Image landscape;

  setUpAll(() async {
    portrait = await createTestImage(width: 100, height: 200, cache: false);
    landscape = await createTestImage(width: 400, height: 40, cache: false);
  });
  tearDownAll(() {
    portrait.dispose();
    landscape.dispose();
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
  });
  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  test('page positions survive independent image height and width changes', () {
    final original = ComicPageLayout([100, 200, 300]);
    expect(original.positionAtOffset(150), 1.25);
    expect(original.offsetForPosition(1.25), 150);
    final resized = ComicPageLayout([250, 400, 150]);
    expect(resized.offsetForPosition(1.25), 350);
    expect(resized.positionAtOffset(350), 1.25);
    expect(resized.positionAtOffset(800), 3);
    expect(resized.offsetForPosition(3), 800);
  });

  test('invalid saved positions cannot produce an invalid scroll offset', () {
    final layout = ComicPageLayout([100, 200]);
    expect(layout.offsetForPosition(double.nan), 0);
    expect(layout.offsetForPosition(-4), 0);
    expect(layout.offsetForPosition(200), 300);
    expect(layout.positionAtOffset(-1), 0);
    expect(ComicPageLayout([]).positionAtOffset(50), 0);
    expect(() => ComicPageLayout([double.infinity]), throwsArgumentError);
  });

  // P2-2：默认漫画图提供方必须是内存缓存（NetworkImage + fit 的
  // ResizeImage），绝不能是带磁盘持久化的 CachedNetworkImageProvider，
  // 否则含 per-launch capability 的 URL 会随缓存落盘。
  test('default comic provider is memory-only with the old decode bound', () {
    final provider = defaultComicImageProvider(
      const ComicImage(
        url: 'http://127.0.0.1:9/_session/cap-1/src/p.jpg',
        headers: {'x-test': '1'},
      ),
    );
    expect(provider, isA<ResizeImage>());
    final resized = provider as ResizeImage;
    expect(resized.width, 2048);
    expect(resized.height, 8192);
    expect(resized.policy, ResizeImagePolicy.fit);
    expect(resized.imageProvider, isA<NetworkImage>());
    final network = resized.imageProvider as NetworkImage;
    expect(network.url, 'http://127.0.0.1:9/_session/cap-1/src/p.jpg');
    expect(network.headers, {'x-test': '1'});
    final noHeaders =
        defaultComicImageProvider(
              const ComicImage(
                url: 'http://127.0.0.1:9/_session/cap-1/src/p.jpg',
              ),
            )
            as ResizeImage;
    expect((noHeaders.imageProvider as NetworkImage).headers, isNull);
  });

  testWidgets('comic tile rebuilds its provider when the image changes', (
    tester,
  ) async {
    var calls = 0;
    ImageProvider<Object> factory(ComicImage image) {
      calls++;
      return MemoryImage(_onePixelPng);
    }

    Widget tile(String url) => MaterialApp(
      home: Scaffold(
        body: ComicImageTile(
          image: ComicImage(url: url),
          pageNumber: 1,
          providerFactory: factory,
        ),
      ),
    );

    await tester.pumpWidget(tile('https://images.test/page-1.png'));
    await tester.pump();
    expect(calls, 1);
    await tester.pumpWidget(tile('https://images.test/page-2.png'));
    await tester.pump();
    expect(calls, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('default provider fetches capability URLs and displays them', (
    tester,
  ) async {
    final requested = <Uri>[];
    final previous = HttpOverrides.current;
    HttpOverrides.global = _FakeImageHttpOverrides(requested);
    addTearDown(() => HttpOverrides.global = previous);
    await tester.pumpWidget(
      MaterialApp(
        home: ComicReaderPage(
          bookId: 'comic-test',
          title: '漫画',
          chapters: _chapters,
          startIndex: 0,
          readerStore: _ComicStore(),
          chapterLoader: (chapter) async => [
            const ComicImage(
              url: 'http://127.0.0.1:9/_session/cap-launch-1/src/page-1.jpg',
            ),
          ],
        ),
      ),
    );
    // 图片编解码走真实异步：fake-async 的 pumpAndSettle 等不到它
    // （且占位里的 CircularProgressIndicator 会让 pumpAndSettle 超时），
    // 必须用 runAsync 放行真实解码。
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
    // 近章尾预取下一章可能再暖一张图，这里只断言首图走了能力 URL。
    expect(requested, isNotEmpty);
    expect(requested.first.path, contains('/_session/cap-launch-1/'));
    expect(find.text('正在加载第 1 页'), findsNothing);
    expect(find.text('第 1 页加载失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('images are lazy and displayed progress has manga page units', (
    tester,
  ) async {
    final store = _ComicStore();
    final requested = <String>{};
    final providers = <String, ImageProvider<Object>>{};
    await tester.pumpWidget(
      _app(
        store: store,
        loader: (chapter) async => _images(chapter, count: 30),
        provider: (image) {
          requested.add(image.url);
          return providers.putIfAbsent(
            image.url,
            () => _TestImageProvider(Future.value(portrait)),
          );
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第一章'), findsOneWidget);
    expect(requested.length, lessThan(10));
    final record = store.records['manga:comic-test']!;
    expect(record['kind'], 'manga');
    expect(record['contentId'], 'comic-test');
    expect(record['positionUnit'], 'comic-page');
    expect(record['maxScroll'], 30.0);
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });

  testWidgets(
    'resuming a page waits for images and preserves its fractional position',
    (tester) async {
      final store = _ComicStore()
        ..records['manga:comic-test'] = _saved(position: 2.3);
      await tester.pumpWidget(
        _app(
          store: store,
          loader: (chapter) async => _images(chapter, dimensions: false),
          provider: _providerFor(portrait),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        store.records['manga:comic-test']!['position'],
        closeTo(2.3, .001),
      );
      expect(find.text('第 3 / 6 页'), findsOneWidget);
      final before = _scroll(tester).offset;
      await tester.binding.setSurfaceSize(const Size(400, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpAndSettle();
      expect(_scroll(tester).offset, lessThan(before));
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        store.records['manga:comic-test']!['position'],
        closeTo(2.3, .001),
      );
      expect(tester.takeException(), isNull);
      await _leave(tester);
    },
  );

  testWidgets('scrolling stores the current page and reopening restores it', (
    tester,
  ) async {
    final store = _ComicStore();
    final provider = _providerFor(portrait);
    await tester.pumpWidget(_app(store: store, provider: provider));
    await tester.pumpAndSettle();
    _scroll(
      tester,
    ).jumpTo(2400); // 800-wide pages are 1600 high: page 2, halfway.
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 600));
    expect(store.records['manga:comic-test']!['position'], closeTo(1.5, .001));
    await _leave(tester);
    await tester.pumpWidget(_app(store: store, provider: provider));
    await tester.pumpAndSettle();
    expect(_scroll(tester).offset, closeTo(2400, 1));
    expect(find.text('第 2 / 6 页'), findsOneWidget);
    await _leave(tester);
  });

  testWidgets(
    'a pending exit write completes before a reopened reader restores',
    (tester) async {
      final store = _ComicStore();
      final provider = _providerFor(portrait);
      await tester.pumpWidget(_app(store: store, provider: provider));
      await tester.pumpAndSettle();
      _scroll(tester).jumpTo(2200);
      await tester.pumpAndSettle();
      final delayed = Completer<void>();
      store.writeDelay = delayed.future;
      await _leave(tester);
      store.writeDelay = null;
      await tester.pumpWidget(_app(store: store, provider: provider));
      await tester.pump();
      expect(find.byKey(const ValueKey('comic-reader-pages')), findsNothing);
      delayed.complete();
      await tester.pumpAndSettle();
      expect(_scroll(tester).offset, closeTo(2200, 1));
      await _leave(tester);
    },
  );

  testWidgets('paged mode restores the saved page and saves page progress', (
    tester,
  ) async {
    final store = _ComicStore()
      ..records['manga:comic-test'] = _saved(position: 2.3);
    await tester.pumpWidget(
      _app(store: store, provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('切换为翻页模式'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<PageView>(
            find.byKey(const ValueKey('comic-reader-paged-view')),
          )
          .controller!
          .page,
      closeTo(2, .001),
    );
    expect(find.text('第 3 / 6 页'), findsOneWidget);

    // A page change must move the durable position like a scroll does.
    await tester.drag(
      find.byKey(const ValueKey('comic-reader-paged-view')),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();
    expect(find.text('第 4 / 6 页'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(store.records['manga:comic-test']!['position'], closeTo(3, .001));
    expect(tester.takeException(), isNull);
    await _leave(tester);

    // The page recorded in paged mode is where the reader resumes, and
    // the paged mode itself is remembered for this book on reopen.
    await tester.pumpWidget(
      _app(store: store, provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('comic-reader-paged-view')),
      findsOneWidget,
    );
    expect(find.text('第 4 / 6 页'), findsOneWidget);
    await _leave(tester);
  });

  testWidgets('switching between strip and paged modes keeps the page', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(store: _ComicStore(), provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    _scroll(tester).jumpTo(2400); // 800-wide, 1600-high pages: page 2.
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 6 页'), findsOneWidget);

    await tester.tap(find.byTooltip('切换为翻页模式'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<PageView>(
            find.byKey(const ValueKey('comic-reader-paged-view')),
          )
          .controller!
          .page,
      closeTo(1, .001),
    );
    expect(find.text('第 2 / 6 页'), findsOneWidget);

    await tester.tap(find.byTooltip('切换为条漫模式'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('comic-reader-pages')), findsOneWidget);
    expect(_scroll(tester).offset, closeTo(1600, 1));
    expect(find.text('第 2 / 6 页'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });

  testWidgets('paged mode records progress and time after a chapter change', (
    tester,
  ) async {
    final store = _ComicStore();
    await tester.pumpWidget(
      _app(store: store, provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('切换为翻页模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一章'));
    await tester.pumpAndSettle();
    expect(find.text('第二章'), findsOneWidget);
    final readSeconds = store.readSeconds;
    // Reading time uses the wall clock, so give the new session a real second.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1100)),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(store.readSeconds - readSeconds, greaterThanOrEqualTo(1));
    expect(store.records['manga:comic-test']!['chapterId'], 'chapter-2');
    expect(tester.takeException(), isNull);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _leave(tester);
  });

  for (final state in [
    'pending chapter',
    'failed chapter',
    'pending image',
    'failed image',
  ]) {
    testWidgets('leaving a $state preserves the last displayed history', (
      tester,
    ) async {
      final saved = _saved(chapterId: 'chapter-2', position: 1.2);
      final store = _ComicStore()..records['manga:comic-test'] = Map.of(saved);
      final chapter = Completer<List<ComicImage>>();
      final image = Completer<ui.Image>();
      final pendingProvider = _TestImageProvider(image.future);
      await tester.pumpWidget(
        _app(
          store: store,
          loader: state.endsWith('chapter') ? (_) => chapter.future : null,
          provider: state.endsWith('image')
              ? (_) => pendingProvider
              : _providerFor(portrait),
        ),
      );
      await tester.pump();
      if (state == 'failed chapter') {
        chapter.completeError(StateError('chapter unavailable'));
      }
      if (state == 'failed image') {
        image.completeError(StateError('image unavailable'));
      }
      await tester.pump();
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      await _leave(tester);
      if (!chapter.isCompleted) chapter.complete(_images(_chapters.first));
      if (!image.isCompleted) image.complete(portrait);
      await tester.pumpAndSettle();
      expect(store.records['manga:comic-test'], saved);
      expect(tester.takeException(), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  }

  testWidgets('a failed next chapter retains the previous visible page', (
    tester,
  ) async {
    final store = _ComicStore();
    await tester.pumpWidget(
      _app(
        store: store,
        loader: (chapter) async {
          if (chapter.itemId == 'chapter-2') {
            throw StateError('chapter unavailable');
          }
          return _images(chapter);
        },
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    _scroll(tester).jumpTo(1800);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一章'));
    await tester.pumpAndSettle();
    // The raw loader error (StateError('chapter unavailable')) must not reach
    // the screen; the mapped user-facing text proves the error view rendered.
    expect(find.text('加载失败，请稍后重试'), findsOneWidget);
    expect(store.records['manga:comic-test']!['chapterId'], 'chapter-1');
    expect(
      store.records['manga:comic-test']!['position'],
      closeTo(1.125, .001),
    );
    await _leave(tester);
    expect(store.records['manga:comic-test']!['chapterId'], 'chapter-1');
  });

  testWidgets('later chapter selection wins over an earlier pending request', (
    tester,
  ) async {
    final store = _ComicStore();
    final pending = Completer<List<ComicImage>>();
    await tester.pumpWidget(
      _app(
        store: store,
        loader: (chapter) => chapter.itemId == 'chapter-2'
            ? pending.future
            : Future.value(_images(chapter)),
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一章'));
    await tester.pump();
    await tester.tap(find.byTooltip('下一章'));
    await tester.pumpAndSettle();
    pending.complete(_images(_chapters[1]));
    await tester.pumpAndSettle();
    expect(find.text('第三章'), findsOneWidget);
    expect(store.records['manga:comic-test']!['chapterId'], 'chapter-3');
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });

  testWidgets('directory and previous chapter controls work', (tester) async {
    final store = _ComicStore();
    await tester.pumpWidget(
      _app(store: store, provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('目录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第三章'));
    await tester.pumpAndSettle();
    expect(find.text('第三章'), findsOneWidget);
    await tester.tap(find.byTooltip('上一章'));
    await tester.pumpAndSettle();
    expect(find.text('第二章'), findsOneWidget);
    expect(store.records['manga:comic-test']!['chapterId'], 'chapter-2');
    await _leave(tester);
  });

  testWidgets('a failed chapter can be retried', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        loader: (chapter) async {
          if (++attempts == 1) throw StateError('temporarily unavailable');
          return _images(chapter);
        },
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新加载本章'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.byKey(const ValueKey('comic-reader-pages')), findsOneWidget);
    await _leave(tester);
  });

  testWidgets(
    'a short failed image auto-retries on a narrow large-text screen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(280, 560));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var attempts = 0;
      await tester.pumpWidget(
        _app(
          store: _ComicStore(),
          scale: 2.3,
          chapters: [_chapters.first],
          loader: (_) async => const [
            ComicImage(
              url: 'https://images.test/wide.png',
              width: 400,
              height: 40,
            ),
          ],
          provider: (_) => _TestImageProvider(
            ++attempts == 1
                ? Future.error(StateError('image unavailable'))
                : Future.value(landscape),
          ),
        ),
      );
      // 首次失败后自动退避重试，不用用户点，第二次成功图就出来。
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.text('第 1 页加载失败'), findsNothing);
      expect(find.text('重试图片'), findsNothing);
      expect(tester.takeException(), isNull);
      await _leave(tester);
    },
  );

  testWidgets('manual retry appears after auto retries are exhausted', (
    tester,
  ) async {
    var attempts = 0;
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        chapters: [_chapters.first],
        loader: (_) async => const [
          ComicImage(
            url: 'https://images.test/wide.png',
            width: 400,
            height: 40,
          ),
        ],
        provider: (_) => _TestImageProvider(() {
          attempts++;
          return Future<ui.Image>.error(StateError('image unavailable'));
        }()),
      ),
    );
    await tester.pumpAndSettle();
    // 首试 + 两次自动重试都失败，才露手动重试钮。
    expect(attempts, 3);
    expect(find.text('第 1 页加载失败'), findsOneWidget);
    await tester.ensureVisible(find.text('重试图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重试图片'));
    await tester.pumpAndSettle();
    expect(attempts, 6);
    expect(find.text('第 1 页加载失败'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });

  testWidgets('an image opens a viewer that responds to a pinch gesture', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(store: _ComicStore(), provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    final imageTop = tester.getTopLeft(find.byType(Image).first);
    await tester.tapAt(imageTop + const Offset(80, 80));
    await tester.pumpAndSettle();
    final viewer = find.byKey(const ValueKey('comic-image-zoom'));
    expect(viewer, findsOneWidget);
    final center = tester.getCenter(viewer);
    final left = await tester.startGesture(
      center + const Offset(-30, 0),
      pointer: 1,
    );
    final right = await tester.startGesture(
      center + const Offset(30, 0),
      pointer: 2,
    );
    await tester.pump();
    await left.moveTo(center + const Offset(-90, 0));
    await right.moveTo(center + const Offset(90, 0));
    await tester.pump();
    final transforms = tester.widgetList<Transform>(
      find.descendant(of: viewer, matching: find.byType(Transform)),
    );
    expect(
      transforms.any(
        (transform) => transform.transform.getMaxScaleOnAxis() > 1,
      ),
      isTrue,
    );
    await left.up();
    await right.up();
    await tester.tap(find.byTooltip('关闭大图'));
    await tester.pumpAndSettle();
    expect(viewer, findsNothing);
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });

  testWidgets('empty chapters and out-of-range start indices are safe', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        chapters: const [],
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('暂无可阅读章节'), findsOneWidget);
    await _leave(tester);
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        startIndex: 99,
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第三章'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });

  testWidgets('storage failure leaves images and chapter navigation usable', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        store: _ComicStore()..failWrites = true,
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一章'));
    await tester.pumpAndSettle();
    expect(find.text('第二章'), findsOneWidget);
    expect(find.byKey(const ValueKey('comic-reader-pages')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _leave(tester);
  });
  test('comic reading mode storage values parse strictly', () {
    expect(ComicReadingMode.parse('strip'), ComicReadingMode.strip);
    expect(ComicReadingMode.parse('paged'), ComicReadingMode.paged);
    expect(ComicReadingMode.parse('scroll'), isNull);
    expect(ComicReadingMode.parse(null), isNull);
    expect(ComicReadingMode.keyForBook('b1'), 'comic_reader_mode.b1');
    expect(ComicReadingMode.defaultKey, 'comic_reader_default_reading_mode');
  });

  testWidgets('saved per-book mode opens paged, default applies otherwise', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'comic_reader_mode.comic-test': 'paged',
    });
    await tester.pumpWidget(
      _app(store: _ComicStore(), provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('comic-reader-paged-view')),
      findsOneWidget,
    );
    await _leave(tester);

    SharedPreferences.setMockInitialValues({
      'comic_reader_default_reading_mode': 'paged',
    });
    await tester.pumpWidget(
      _app(store: _ComicStore(), provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('comic-reader-paged-view')),
      findsOneWidget,
    );
    await _leave(tester);
  });

  testWidgets('toggling mode persists per-book and default values', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(store: _ComicStore(), provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('切换为翻页模式'));
    await tester.pumpAndSettle();
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('comic_reader_mode.comic-test'), 'paged');
    expect(preferences.getString('comic_reader_default_reading_mode'), 'paged');
    await _leave(tester);
  });

  testWidgets('neighbor pages are precached around the visible page', (
    tester,
  ) async {
    final requested = <String>{};
    final providers = <String, ImageProvider<Object>>{};
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        loader: (chapter) async => _images(chapter, count: 30),
        provider: (image) {
          requested.add(image.url);
          return providers.putIfAbsent(
            image.url,
            () => _TestImageProvider(Future.value(portrait)),
          );
        },
      ),
    );
    await tester.pumpAndSettle();
    // 还停在第 1 页，紧邻的第 2、3 页图已被预加载请求过。
    expect(requested, contains('https://images.test/chapter-1/1.png'));
    expect(requested, contains('https://images.test/chapter-1/2.png'));
    expect(requested.length, lessThan(10));
    await _leave(tester);
  });

  testWidgets('near the end the next chapter is prefetched and reused', (
    tester,
  ) async {
    final loads = <String, int>{};
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        loader: (chapter) async {
          loads[chapter.itemId] = (loads[chapter.itemId] ?? 0) + 1;
          return _images(chapter);
        },
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads['chapter-2'], isNull);
    _scroll(tester).jumpTo(6400); // 第 5 页，进入近章尾。
    await tester.pumpAndSettle();
    expect(loads['chapter-2'], 1);
    expect(find.text('第一章'), findsOneWidget);
    await tester.tap(find.byTooltip('下一章'));
    await tester.pumpAndSettle();
    expect(find.text('第二章'), findsOneWidget);
    // 切章复用预取结果，不再重复请求下一章列表。
    expect(loads['chapter-2'], 1);
    await _leave(tester);
  });

  testWidgets('a failed next-chapter prefetch falls back on switch', (
    tester,
  ) async {
    var chapter2Loads = 0;
    await tester.pumpWidget(
      _app(
        store: _ComicStore(),
        loader: (chapter) async {
          if (chapter.itemId == 'chapter-2' && ++chapter2Loads == 1) {
            throw StateError('prefetch unavailable');
          }
          return _images(chapter);
        },
        provider: _providerFor(portrait),
      ),
    );
    await tester.pumpAndSettle();
    _scroll(tester).jumpTo(6400);
    await tester.pumpAndSettle();
    // 预取失败静默：还停在本章、无错误上屏。
    expect(chapter2Loads, 1);
    expect(find.text('第一章'), findsOneWidget);
    expect(find.text('加载失败，请稍后重试'), findsNothing);
    await tester.tap(find.byTooltip('下一章'));
    await tester.pumpAndSettle();
    // 切章时正常请求兜底重拉并成功进入。
    expect(chapter2Loads, 2);
    expect(find.text('第二章'), findsOneWidget);
    await _leave(tester);
  });

  testWidgets('strip chapter tail offers the next chapter', (tester) async {
    await tester.pumpWidget(
      _app(store: _ComicStore(), provider: _providerFor(portrait)),
    );
    await tester.pumpAndSettle();
    final scroll = _scroll(tester);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('comic-chapter-tail')), findsOneWidget);
    expect(find.text('本章完'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('comic-chapter-tail-next')));
    await tester.pumpAndSettle();
    expect(find.text('第二章'), findsOneWidget);
    await _leave(tester);
  });
}

final _chapters = [
  Chapter(itemId: 'chapter-1', title: '第一章', volumeName: ''),
  Chapter(itemId: 'chapter-2', title: '第二章', volumeName: ''),
  Chapter(itemId: 'chapter-3', title: '第三章', volumeName: ''),
];

List<ComicImage> _images(
  Chapter chapter, {
  int count = 6,
  bool dimensions = true,
}) => List.generate(
  count,
  (index) => ComicImage(
    url: 'https://images.test/${chapter.itemId}/$index.png',
    width: dimensions ? 100 : null,
    height: dimensions ? 200 : null,
  ),
);

Map<String, dynamic> _saved({
  String chapterId = 'chapter-1',
  double position = 0,
}) => {
  'id': 'manga:comic-test',
  'contentId': 'comic-test',
  'kind': 'manga',
  'chapterId': chapterId,
  'episode': chapterId == 'chapter-1' ? 0 : 1,
  'position': position,
  'maxScroll': 6.0,
  'positionUnit': 'comic-page',
  'progress': .25,
  'title': '漫画',
};

ComicImageProviderFactory _providerFor(ui.Image image) {
  final providers = <String, ImageProvider<Object>>{};
  return (comic) => providers.putIfAbsent(
    comic.url,
    () => _TestImageProvider(Future.value(image)),
  );
}

Widget _app({
  required ReaderStore store,
  required ComicImageProviderFactory provider,
  ComicChapterLoader? loader,
  bool useDefaultLoader = true,
  ApiClient? apiClient,
  List<Chapter>? chapters,
  int startIndex = 0,
  double scale = 1,
}) => MaterialApp(
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: child!,
  ),
  home: ComicReaderPage(
    bookId: 'comic-test',
    title: '漫画',
    chapters: chapters ?? _chapters,
    startIndex: startIndex,
    readerStore: store,
    chapterLoader: useDefaultLoader
        ? (loader ?? (chapter) async => _images(chapter))
        : null,
    imageProviderFactory: provider,
    apiClient: apiClient,
  ),
);

ScrollController _scroll(WidgetTester tester) => tester
    .widget<ListView>(find.byKey(const ValueKey('comic-reader-pages')))
    .controller!;

Future<void> _leave(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

/// The local comic path parses inside a real isolate (Isolate.run), which
/// fake-async pumpAndSettle cannot drive; release real async time first,
/// then settle (same pattern as the capability-URL provider test above).
class _TestImageProvider extends ImageProvider<_TestImageProvider> {
  final Future<ui.Image> future;
  _TestImageProvider(this.future);

  @override
  Future<_TestImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _TestImageProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(
    future.then((image) => ImageInfo(image: image.clone())),
  );
}

class _ComicStore implements ReaderStore {
  final records = <String, Map<String, dynamic>>{};
  double readSeconds = 0;
  Future<void>? writeDelay;
  bool failWrites = false;

  @override
  Future<Map<String, dynamic>?> historyEntry(String id) async =>
      records[id] == null ? null : Map.of(records[id]!);

  @override
  Future<void> addHistory(Map<String, dynamic> entry) async {
    final copy = Map<String, dynamic>.from(entry);
    await writeDelay;
    if (failWrites) throw StateError('storage unavailable');
    records[copy['id'] as String] = copy;
  }

  @override
  Future<void> updateProgress(
    String id,
    int episode,
    double progress, {
    String? chapterId,
    double? position,
    double? maxScroll,
  }) async {
    await writeDelay;
    if (failWrites) throw StateError('storage unavailable');
    if (records[id] case final entry?) {
      records[id] = {
        ...entry,
        'episode': episode,
        'progress': progress,
        'chapterId': ?chapterId,
        'position': ?position,
        'maxScroll': ?maxScroll,
      };
    }
  }

  @override
  Future<void> accumulateReadTime(
    String bookId,
    String kind,
    double seconds, {
    DateTime? at,
  }) async {
    readSeconds += seconds;
  }

  @override
  Future<Set<String>> watchedEpisodeIds(String id) async => <String>{};

  @override
  Future<void> markEpisodeWatched(
    String id,
    Iterable<String> episodeIds,
  ) async {}

  @override
  Future<void> forgetWatchedEpisodes(String id) async {}
}

/// Minimal in-memory HTTP stack for the default comic provider test:
/// answers every image request with a valid 1x1 PNG so `NetworkImage`
/// can decode without touching the network or any disk cache.
class _FakeImageHttpOverrides extends HttpOverrides {
  _FakeImageHttpOverrides(this.requested);

  final List<Uri> requested;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FakeImageHttpClient(requested, _onePixelPng);
}

class _FakeImageHttpClient implements HttpClient {
  _FakeImageHttpClient(this.requested, this.body);

  final List<Uri> requested;
  final Uint8List body;
  bool _autoUncompress = true;

  @override
  bool get autoUncompress => _autoUncompress;

  @override
  set autoUncompress(bool value) => _autoUncompress = value;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requested.add(url);
    return _FakeImageHttpRequest(body, <String, List<String>>{});
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null; // Unused members: null is fine (e.g. compressionState means uncompressed).
}

class _FakeImageHttpRequest implements HttpClientRequest {
  _FakeImageHttpRequest(this._body, Map<String, List<String>> values)
    : _headers = _FakeImageHttpHeaders(values);

  final Uint8List _body;
  final _FakeImageHttpHeaders _headers;

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<HttpClientResponse> close() async => _FakeImageHttpResponse(_body);

  @override
  dynamic noSuchMethod(Invocation invocation) => null; // Unused members: null is fine (e.g. compressionState means uncompressed).
}

class _FakeImageHttpHeaders implements HttpHeaders {
  _FakeImageHttpHeaders(this._values);

  final Map<String, List<String>> _values;

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _values.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null; // Unused members: null is fine (e.g. compressionState means uncompressed).
}

class _FakeImageHttpResponse implements HttpClientResponse {
  _FakeImageHttpResponse(this._bytes);

  final Uint8List _bytes;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => _bytes.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(_bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError ?? false,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null; // Unused members: null is fine (e.g. compressionState means uncompressed).
}

/// A valid 1x1 transparent PNG.
final _onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);
