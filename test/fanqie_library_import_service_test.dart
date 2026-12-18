import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/fanqie_library_capture.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/fanqie_library_import_service.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_store.dart';

Map<String, dynamic> _source(String resource, dynamic data) => {
  'resource': resource,
  'status': 'received',
  'payload': {'code': 0, 'data': data},
};

/// [books] 本小说，每本都带一个已知 chapterId，预览阶段会去拉目录核对。
FanqieLibraryCapture _capture(int books) {
  final ids = [for (var i = 1; i <= books; i++) '$i'];
  return FanqieLibraryCapture({
    'parts': <String>[],
    'sources': <Map<String, dynamic>>[
      _source('history', {
        'data_list': [
          for (final id in ids)
            {
              'book_id': id,
              'book_type': 0,
              'book_name': 'Book $id',
              'read_timestamp_ms': 1,
            },
        ],
      }),
      _source('progress_list', [
        for (final id in ids)
          {
            'book_id': id,
            'book_type': 0,
            // item_id 必须是纯数字，导入模型才会把它当作章节 ID。
            'item_id': '80$id',
            'read_timestamp_ms': 1,
          },
      ]),
    ],
  });
}

List<List<Chapter>> _chapters(String bookId) => [
  [Chapter(itemId: '80$bookId', title: 'Chapter', volumeName: '')],
];

void main() {
  test('preview resolves directories with bounded concurrency', () async {
    const books = 12;
    var active = 0;
    var peak = 0;
    final started = <String>[];
    final progress = <String>[];

    final preview = await FanqieLibraryImportService().prepare(
      _capture(books),
      BackendRequest(),
      progress.add,
      directoryLoader: (bookId) async {
        active++;
        if (active > peak) peak = active;
        started.add(bookId);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        active--;
        return _chapters(bookId);
      },
    );

    // 并发而不是串行，但最多 4 个目录请求同时在途。
    expect(peak, greaterThan(1));
    expect(peak, lessThanOrEqualTo(4));
    expect(started, hasLength(books));
    expect(preview.matched, books);
    expect(preview.unresolved, 0);
    expect(preview.records, hasLength(books));
    expect(progress, hasLength(books));
  });

  test('preview stops issuing directory requests when cancelled', () async {
    final request = BackendRequest();
    final started = <String>[];
    final fourStarted = Completer<void>();

    final future = FanqieLibraryImportService().prepare(
      _capture(50),
      request,
      (_) {},
      directoryLoader: (bookId) {
        started.add(bookId);
        if (started.length == 4 && !fourStarted.isCompleted) {
          fourStarted.complete();
        }
        return request.whenCancelled.then<List<List<Chapter>>>(
          (_) => throw BackendRequestAborted('请求已取消'),
        );
      },
    );

    await fourStarted.future;
    request.cancel();
    await expectLater(future, throwsA(isA<BackendRequestAborted>()));
    // 取消后不再领取新书：只有已经在途的 4 个请求。
    expect(started, hasLength(4));
  });

  group('exported capture zip imports back', () {
    Uint8List zipOf(Map<String, Object> entries) {
      final archive = Archive();
      entries.forEach((name, value) {
        final bytes = utf8.encode(jsonEncode(value));
        archive.addFile(ArchiveFile(name, bytes.length, bytes));
      });
      return Uint8List.fromList(ZipEncoder().encode(archive));
    }

    Map<String, dynamic> manifest(List<String> parts) => {
      'format': 'fqapp.fanqie-library-capture',
      'version': 2,
      'parts': parts,
      'sources': <Map<String, dynamic>>[],
    };

    test('manifest plus parts preview shelf and progress', () async {
      const part =
          'part-1797398928400-1fd10e10-af8a-4670-8d6b-1265a03e7683.json';
      final bytes = zipOf({
        'manifest.json': manifest([part]),
        part: {
          'format': 'fqapp.fanqie-library-part',
          'version': 1,
          'sources': [
            _source('shelf_list', {
              'is_all': true,
              'book_shelf_info_all': [
                {'book_id': '1', 'book_type': 0, 'book_name': 'Shelved 1'},
              ],
            }),
            _source('progress_list', [
              {
                'book_id': '1',
                'book_type': 0,
                'book_name': 'Shelved 1',
                'item_id': '801',
                'read_timestamp_ms': 1500,
              },
            ]),
          ],
        },
      });
      final parsed = FanqieLibraryImportService.parseCaptureBytes(bytes);
      final preview = await FanqieLibraryImportService().prepare(
        parsed.capture,
        BackendRequest(),
        (_) {},
        directoryLoader: (bookId) async => _chapters(bookId),
        partBytes: parsed.partBytes,
      );
      expect(preview.shelfCount, 1);
      expect(preview.records, hasLength(1));
      expect(preview.matched, 1);
      expect(preview.records.single['ep'], '第 1 章');
    });

    test('capture zip over old 16 MB picker limit parses', () {
      // 下一整包必带③：分卷总量允许 128 MB，zip 本体旧上限 16 MB
      // 让稍大的采集包选文件一步就被掐死；现放宽到 160 MB，
      // manifest/单分卷 16 MB 与总量 128 MB 的防炸弹上限不变。
      const part1 = 'part-1-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json';
      const part2 = 'part-2-bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.json';
      final archive = Archive();
      void addStored(String name, Object value) {
        final bytes = utf8.encode(jsonEncode(value));
        archive.addFile(
          ArchiveFile(name, bytes.length, bytes)..compression = CompressionType.none,
        );
      }

      addStored('manifest.json', manifest([part1, part2]));
      for (final part in [part1, part2]) {
        addStored(part, {
          'format': 'fqapp.fanqie-library-part',
          'version': 1,
          'sources': <Object>[],
          'pad': 'a' * (9 * 1024 * 1024),
        });
      }
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive));
      expect(bytes.length, greaterThan(FanqieLibraryCapture.maxBytes));
      expect(bytes.length, lessThan(FanqieLibraryCapture.maxZipBytes));
      final parsed = FanqieLibraryImportService.parseCaptureBytes(bytes);
      expect(parsed.partBytes.keys, containsAll([part1, part2]));
    });

    test('missing part and traversal entries are rejected', () {
      expect(
        () => FanqieLibraryImportService.parseCaptureBytes(
          zipOf({
            'manifest.json': manifest([
              'part-1797398928400-1fd10e10-af8a-4670-8d6b-1265a03e7683.json',
            ]),
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('缺少分卷'),
          ),
        ),
      );
      expect(
        () => FanqieLibraryImportService.parseCaptureBytes(
          zipOf({
            'manifest.json': manifest([]),
            '../evil.json': <String, dynamic>{},
          }),
        ),
        throwsA(isA<FormatException>()),
      );
      // 带分卷的清单 JSON 单独选进来导不回来，必须明示选 zip。
      expect(
        () => FanqieLibraryImportService.parseCaptureBytes(
          Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                manifest([
                  'part-1797398928400-1fd10e10-af8a-4670-8d6b-1265a03e7683.json',
                ]),
              ),
            ),
          ),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('zip'),
          ),
        ),
      );
    });
  });

  group('merge stores only shelved books into ShelfStore', () {
    late Directory directory;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      directory = await Directory.systemTemp.createTemp(
        'fqapp-fanqie-import-svc-',
      );
      Hive.init(directory.path);
      await LibraryStore.instance.init();
      await ShelfStore.instance.init();
    });

    tearDown(() async {
      await Hive.close().timeout(
        const Duration(seconds: 10),
        onTimeout: () => const <void>[],
      );
      try {
        await directory.delete(recursive: true);
      } catch (_) {}
    });

    test(
      'prepare and merge put only shelved books on shelf and all books in history',
      () async {
        final capture = FanqieLibraryCapture({
          'parts': <String>[],
          'sources': <Map<String, dynamic>>[
            _source('shelf_list', {
              'book_shelf_info_all': [
                {'book_id': '1', 'book_type': 0, 'book_name': 'Shelved 1'},
                {'book_id': '2', 'book_type': 0, 'book_name': 'Shelved 2'},
              ],
            }),
            _source('history', {
              'data_list': [
                {
                  'book_id': '1',
                  'book_type': 0,
                  'book_name': 'Shelved 1',
                  'read_timestamp_ms': 1000,
                },
                {
                  'book_id': '3',
                  'book_type': 0,
                  'book_name': 'History Only 3',
                  'read_timestamp_ms': 2000,
                },
              ],
            }),
            _source('progress_list', [
              {
                'book_id': '1',
                'book_type': 0,
                'item_id': '801',
                'read_timestamp_ms': 1500,
              },
              {
                'book_id': '4',
                'book_type': 0,
                'book_name': 'Progress Only 4',
                'item_id': '804',
                'read_timestamp_ms': 3000,
              },
            ]),
          ],
        });

        final service = FanqieLibraryImportService();
        final preview = await service.prepare(
          capture,
          BackendRequest(),
          (_) {},
          directoryLoader: (bookId) async => _chapters(bookId),
        );

        expect(preview.shelfIds, {'1', '2'});
        expect(preview.shelfCount, 2);
        expect(preview.records.map((r) => r['id']), ['1', '2', '3', '4']);
        expect(preview.matched, 2);

        final result = await service.merge(preview);
        expect(result.shelf, 2);
        expect(result.history, 4);

        final shelfRecords = ShelfStore.instance.records();
        expect(shelfRecords.map((r) => r.item.id), unorderedEquals(['1', '2']));
        expect(
          shelfRecords.singleWhere((r) => r.item.id == '1').item.ep,
          '第 1 章',
        );

        final historyIds = LibraryStore.instance
            .historySnapshot()
            .map((r) => r['id'])
            .toList();
        expect(historyIds, unorderedEquals(['1', '2', '3', '4']));
      },
    );

    test(
      'merging a history-only preview writes zero entries to ShelfStore',
      () async {
        final service = FanqieLibraryImportService();
        final preview = await service.prepare(
          _capture(3),
          BackendRequest(),
          (_) {},
          directoryLoader: (bookId) async => _chapters(bookId),
        );

        expect(preview.shelfIds, isEmpty);
        expect(preview.shelfCount, 0);

        final result = await service.merge(preview);
        expect(result.shelf, 0);
        expect(result.history, 3);
        expect(ShelfStore.instance.records(), isEmpty);
        expect(LibraryStore.instance.historySnapshot(), hasLength(3));
      },
    );

    test(
      'incomplete shelf coverage merges history without writing shelf',
      () async {
        final capture = FanqieLibraryCapture({
          'parts': <String>[],
          'sources': <Map<String, dynamic>>[
            _source('shelf_list', {
              'total_count': 5000,
              'book_shelf_info_all': [
                {'book_id': '1', 'book_type': 0, 'book_name': 'Shelved 1'},
              ],
            }),
            _source('history', {
              'data_list': [
                {
                  'book_id': '1',
                  'book_type': 0,
                  'book_name': 'Shelved 1',
                  'read_timestamp_ms': 1000,
                },
                {
                  'book_id': '2',
                  'book_type': 0,
                  'book_name': 'History Only 2',
                  'read_timestamp_ms': 2000,
                },
              ],
            }),
          ],
        });
        final service = FanqieLibraryImportService();
        final preview = await service.prepare(
          capture,
          BackendRequest(),
          (_) {},
          directoryLoader: (bookId) async => _chapters(bookId),
        );

        expect(preview.shelfCoverage, isNotNull);
        expect(preview.shelfCoverage!.expected, 5000);
        expect(preview.shelfCoverage!.received, 1);
        expect(preview.shelfCoverage!.incomplete, isTrue);
        expect(preview.shelfWritable, isFalse);
        expect(preview.shelfCount, 0);

        final result = await service.merge(preview);
        expect(result.shelf, 0);
        expect(result.history, 2);
        expect(ShelfStore.instance.records(), isEmpty);
        expect(
          LibraryStore.instance.historySnapshot().map((r) => r['id']),
          unorderedEquals(['1', '2']),
        );
      },
    );

    test('verified shelf coverage permits writing shelf entries', () async {
      final capture = FanqieLibraryCapture({
        'parts': <String>[],
        'sources': <Map<String, dynamic>>[
          _source('shelf_list', {
            'total_count': 2,
            'book_shelf_info_all': [
              {'book_id': '1', 'book_type': 0, 'book_name': 'Shelved 1'},
              {'book_id': '2', 'book_type': 0, 'book_name': 'Shelved 2'},
            ],
          }),
        ],
      });
      final service = FanqieLibraryImportService();
      final preview = await service.prepare(
        capture,
        BackendRequest(),
        (_) {},
        directoryLoader: (bookId) async => _chapters(bookId),
      );

      expect(preview.shelfCoverage!.verified, isTrue);
      expect(preview.shelfWritable, isTrue);
      expect(preview.shelfCount, 2);
      final result = await service.merge(preview);
      expect(result.shelf, 2);
      expect(
        ShelfStore.instance.records().map((r) => r.item.id),
        unorderedEquals(['1', '2']),
      );
    });
  });
}
