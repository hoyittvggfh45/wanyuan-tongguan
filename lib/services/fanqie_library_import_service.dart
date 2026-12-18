import 'platform_channel.dart';
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';

import '../models/fanqie_library_capture.dart';
import '../models/fanqie_library_import.dart';
import '../models/media_item.dart';
import 'api_client.dart';
import 'backend_transport.dart';
import 'library_store.dart';
import 'shelf_store.dart';

class FanqieImportPreview {
  final List<Map<String, dynamic>> records;
  final int matched;
  final int unresolved;
  final int skipped;
  final Set<String> shelfIds;
  final bool hasShelfSource;
  final bool shelfSourceFailed;
  final FanqieShelfCoverage? shelfCoverage;

  const FanqieImportPreview(
    this.records,
    this.matched,
    this.unresolved,
    this.skipped, {
    this.shelfIds = const {},
    this.hasShelfSource = false,
    this.shelfSourceFailed = false,
    this.shelfCoverage,
  });

  bool get shelfWritable =>
      !shelfSourceFailed && shelfCoverage?.incomplete != true;

  List<Map<String, dynamic>> get shelfRecords => [
    for (final record in records)
      if (shelfIds.contains(record['id'])) record,
  ];

  int get shelfCount => shelfWritable ? shelfRecords.length : 0;

  List<Map<String, dynamic>> get previewRecords => [
    for (final record in records)
      if (shelfIds.contains(record['id'])) record,
    for (final record in records)
      if (!shelfIds.contains(record['id'])) record,
  ];
}

class FanqieLibraryImportService {
  static const _files = AppMethodChannel('fqapp/library_backup');

  Future<FanqieImportPreview> prepare(
    FanqieLibraryCapture capture,
    BackendRequest request,
    void Function(String) progress, {
    // 仅测试注入；生产缺省走 ApiClient.directoryChapters。
    Future<List<List<Chapter>>> Function(String bookId)? directoryLoader,
    // 从导出的采集 zip 导回时，分卷字节直接来自 zip 条目，
    // 不再只认本机私有目录（卸载/换机后私有目录已不在）。
    Map<String, Uint8List>? partBytes,
  }) async {
    final parser = FanqieLibraryImport();
    void checkCancelled() {
      if (request.isCancelled) throw BackendRequestAborted('请求已取消');
    }

    if (capture.parts.isEmpty) {
      for (final source in capture.sources) {
        parser.addSource(source);
      }
    } else {
      var totalBytes = 0;
      for (final name in capture.parts.toSet()) {
        checkCancelled();
        final bytes =
            partBytes?[name] ??
            await _files.invokeMethod<Uint8List>('readFanqieCapturePart', {
              'name': name,
            });
        if (bytes == null) throw const FormatException('原始分卷缺失，未导入');
        totalBytes += bytes.length;
        if (totalBytes > 128 * 1024 * 1024) {
          throw const FormatException('采集分卷总量超过 128 MB，未导入');
        }
        final part = jsonDecode(utf8.decode(bytes));
        if (part is! Map ||
            part['format'] != 'fqapp.fanqie-library-part' ||
            part['version'] != 1 ||
            part['sources'] is! List) {
          throw const FormatException('原始分卷格式不兼容，未导入');
        }
        for (final source in part['sources'] as List) {
          if (source is! Map<String, dynamic>) {
            throw const FormatException('原始响应格式不兼容，未导入');
          }
          parser.addSource(source);
        }
      }
    }
    final records = parser.records;
    if (records.length > 10000) throw const FormatException('小说超过 10000 本，未导入');
    var matched = 0;
    var unresolved = 0;
    var done = 0;
    final load = directoryLoader ?? ApiClient.instance.directoryChapters;
    await ApiClient.instance.withCancellation(request, () async {
      // 有界并发：最多 4 个目录请求同时在途，避免对一万本书一次性发起请求
      // 风暴，同时比原来的串行快一个数量级。第一个请求失败（取消或超时）后
      // 不再领取新书，等在途请求收尾再把错误抛给调用方。
      const maxConcurrent = 4;
      var next = 0;
      (Object, StackTrace)? failure;
      Future<void> worker() async {
        while (failure == null) {
          final index = next++;
          if (index >= records.length) return;
          try {
            checkCancelled();
            final record = records[index];
            progress('解析小说 ${++done}/${records.length}，已匹配 $matched 个章节');
            final chapterId = record['chapterId'];
            if (chapterId == null) continue;
            final chapters = (await load(
              record['id'] as String,
            )).expand((volume) => volume).toList();
            if (resolveFanqieChapter(record, chapters)) {
              matched++;
            } else {
              unresolved++;
            }
          } on BackendRequestAborted catch (error, stack) {
            failure ??= (error, stack);
            return;
          } on Exception {
            // Keep the stable chapter ID. The normal reader resolves it again
            // against the current directory when this book is opened.
            unresolved++;
          }
        }
      }

      await Future.wait([for (var i = 0; i < maxConcurrent; i++) worker()]);
      if (failure case (final error, final stack)) {
        Error.throwWithStackTrace(error, stack);
      }
    });
    checkCancelled();
    return FanqieImportPreview(
      records,
      matched,
      unresolved,
      parser.skipped,
      shelfIds: parser.shelfIds,
      hasShelfSource: parser.hasShelfSource,
      shelfSourceFailed: parser.shelfSourceFailed,
      shelfCoverage: parser.observedCoverage,
    );
  }

  /// 选一个此前导出的采集包（fanqie-library-*.zip，或无分卷的
  /// 采集 JSON）导回：解析 manifest + 全部分卷后走同一预览流程。
  /// 取消选择回 null。
  Future<FanqieImportPreview?> pickAndPrepare(
    BackendRequest request,
    void Function(String) progress, {
    Future<List<List<Chapter>>> Function(String bookId)? directoryLoader,
  }) async {
    final bytes = await _files.invokeMethod<Uint8List>('openBackup', {
      'maxBytes': FanqieLibraryCapture.maxZipBytes,
    });
    if (bytes == null) return null;
    if (request.isCancelled) throw BackendRequestAborted('请求已取消');
    progress('正在解析采集包…');
    final parsed = parseCaptureBytes(bytes);
    return prepare(
      parsed.capture,
      request,
      progress,
      directoryLoader: directoryLoader,
      partBytes: parsed.partBytes,
    );
  }

  /// 解析采集 zip / JSON 字节。zip 必须含 manifest.json，且清单
  /// 列出的每个分卷都在包内；条目名只认包根的 manifest 与
  /// part-*.json，拒绝路径穿越与重复条目。分卷总量沿用 128 MB
  /// 上限，单分卷沿用 16 MB 上限，zip 本体 160 MB，防 zip 炸弹爆内存。
  static ({FanqieLibraryCapture capture, Map<String, Uint8List> partBytes})
  parseCaptureBytes(Uint8List bytes) {
    final isZip = bytes.length > 4 && bytes[0] == 0x50 && bytes[1] == 0x4B;
    if (!isZip) {
      final capture = FanqieLibraryCapture.decode(bytes);
      if (capture.parts.isNotEmpty) {
        throw const FormatException('这份采集清单带分卷，请选择导出的 zip 采集包');
      }
      return (capture: capture, partBytes: const {});
    }
    if (bytes.length > FanqieLibraryCapture.maxZipBytes) {
      throw const FormatException('采集包超过 160 MB，未导入');
    }
    Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } on Exception {
      throw const FormatException('采集包损坏或不是有效的 zip，未导入');
    }
    final entries = <String, ArchiveFile>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final name = file.name;
      if (name != 'manifest.json' &&
          !RegExp(r'^part-[0-9]+-[a-fA-F0-9-]+\.json$').hasMatch(name)) {
        throw FormatException('采集包含不支持的条目 $name，未导入');
      }
      if (entries.containsKey(name)) {
        throw FormatException('采集包条目重复 $name，未导入');
      }
      entries[name] = file;
    }
    final manifest = entries['manifest.json'];
    if (manifest == null) {
      throw const FormatException('采集包缺少 manifest.json，未导入');
    }
    if (manifest.size > FanqieLibraryCapture.maxBytes) {
      throw const FormatException('采集清单超过 16 MB，未导入');
    }
    final capture = FanqieLibraryCapture.decode(
      Uint8List.fromList(manifest.content as List<int>),
    );
    final partBytes = <String, Uint8List>{};
    var total = 0;
    for (final name in capture.parts.toSet()) {
      final file = entries[name];
      if (file == null) {
        throw FormatException('采集包缺少分卷 $name，未导入');
      }
      if (file.size > FanqieLibraryCapture.maxBytes) {
        throw const FormatException('采集分卷超过 16 MB，未导入');
      }
      total += file.size;
      if (total > FanqieLibraryCapture.maxPartBytes) {
        throw const FormatException('采集分卷总量超过 128 MB，未导入');
      }
      partBytes[name] = Uint8List.fromList(file.content as List<int>);
    }
    return (capture: capture, partBytes: partBytes);
  }

  Future<({int shelf, int history})> merge(FanqieImportPreview preview) async {
    final shelfRecords = preview.shelfWritable
        ? preview.shelfRecords
        : const <Map<String, dynamic>>[];
    if (shelfRecords.isNotEmpty && !ShelfStore.instance.isReady) {
      throw StateError('书架尚未初始化');
    }
    final history = await LibraryStore.instance.mergeFanqie(preview.records);
    final shelf = shelfRecords.isEmpty
        ? 0
        : await ShelfStore.instance.mergeFanqie([
            for (final record in shelfRecords)
              ShelfRecord(
                item: MediaItem(
                  id: record['id'] as String,
                  title: (record['title'] as String).isEmpty
                      ? '未知作品'
                      : record['title'] as String,
                  cover: record['cover'] as String,
                  author: record['author'] as String,
                  ep: record['ep'] as String? ?? '',
                  kind: 'book',
                  badge: '',
                ),
                addedAt: DateTime.fromMillisecondsSinceEpoch(
                  record['time'] as int,
                ),
              ),
          ]);
    return (shelf: shelf, history: history);
  }
}
