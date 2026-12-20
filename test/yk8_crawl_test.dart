// 8k影库壳内爬取单测：解析/剔除/域名重解析、暂存断点、
// 按导入库字段对键合并（同番号合并/女优名字关联/片商关联/
// 分类标签/播放线路去重）、临时库原子切换原库 .bak 回退、
// 服务全链（假取页）与失败页不写标记。
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/actress/actress_profile_info.dart';
import 'package:fqapp/actress/whos_crawl_service.dart';
import 'package:fqapp/actress/whos_crawl_settings.dart';
import 'package:fqapp/actress/whos_library_builder.dart';
import 'package:fqapp/actress/yk8_crawl.dart';

// libsqlite3 最小 FFI（本机无 sqflite_common_ffi，与树内既有
// 测试同路：只绑 exec/prepare/step/column 这一小集）。
// ---------------------------------------------------------------------------

typedef _OpenNative = Int32 Function(Pointer<Utf8>, Pointer<Pointer<Void>>);
typedef _OpenDart = int Function(Pointer<Utf8>, Pointer<Pointer<Void>>);
typedef _CloseNative = Int32 Function(Pointer<Void>);
typedef _CloseDart = int Function(Pointer<Void>);
typedef _ExecNative =
    Int32 Function(
      Pointer<Void>,
      Pointer<Utf8>,
      Pointer<Void>,
      Pointer<Void>,
      Pointer<Pointer<Utf8>>,
    );
typedef _ExecDart =
    int Function(
      Pointer<Void>,
      Pointer<Utf8>,
      Pointer<Void>,
      Pointer<Void>,
      Pointer<Pointer<Utf8>>,
    );
typedef _PrepareNative =
    Int32 Function(
      Pointer<Void>,
      Pointer<Utf8>,
      Int32,
      Pointer<Pointer<Void>>,
      Pointer<Pointer<Utf8>>,
    );
typedef _PrepareDart =
    int Function(
      Pointer<Void>,
      Pointer<Utf8>,
      int,
      Pointer<Pointer<Void>>,
      Pointer<Pointer<Utf8>>,
    );
typedef _StepNative = Int32 Function(Pointer<Void>);
typedef _StepDart = int Function(Pointer<Void>);
typedef _FinalizeNative = Int32 Function(Pointer<Void>);
typedef _FinalizeDart = int Function(Pointer<Void>);
typedef _ColCountNative = Int32 Function(Pointer<Void>);
typedef _ColCountDart = int Function(Pointer<Void>);
typedef _ColNameNative = Pointer<Utf8> Function(Pointer<Void>, Int32);
typedef _ColNameDart = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _ColTypeNative = Int32 Function(Pointer<Void>, Int32);
typedef _ColTypeDart = int Function(Pointer<Void>, int);
typedef _ColTextNative = Pointer<Utf8> Function(Pointer<Void>, Int32);
typedef _ColTextDart = Pointer<Utf8> Function(Pointer<Void>, int);
typedef _ColIntNative = Int64 Function(Pointer<Void>, Int32);
typedef _ColIntDart = int Function(Pointer<Void>, int);
typedef _ColDoubleNative = Double Function(Pointer<Void>, Int32);
typedef _ColDoubleDart = double Function(Pointer<Void>, int);
typedef _ErrmsgNative = Pointer<Utf8> Function(Pointer<Void>);
typedef _ErrmsgDart = Pointer<Utf8> Function(Pointer<Void>);

class _Sqlite {
  _Sqlite._() {
    final lib = DynamicLibrary.open('libsqlite3.so.0');
    open = lib.lookupFunction<_OpenNative, _OpenDart>('sqlite3_open');
    close = lib.lookupFunction<_CloseNative, _CloseDart>('sqlite3_close');
    exec = lib.lookupFunction<_ExecNative, _ExecDart>('sqlite3_exec');
    prepare = lib.lookupFunction<_PrepareNative, _PrepareDart>(
      'sqlite3_prepare_v2',
    );
    step = lib.lookupFunction<_StepNative, _StepDart>('sqlite3_step');
    finalize = lib.lookupFunction<_FinalizeNative, _FinalizeDart>(
      'sqlite3_finalize',
    );
    colCount = lib.lookupFunction<_ColCountNative, _ColCountDart>(
      'sqlite3_column_count',
    );
    colName = lib.lookupFunction<_ColNameNative, _ColNameDart>(
      'sqlite3_column_name',
    );
    colType = lib.lookupFunction<_ColTypeNative, _ColTypeDart>(
      'sqlite3_column_type',
    );
    colText = lib.lookupFunction<_ColTextNative, _ColTextDart>(
      'sqlite3_column_text',
    );
    colInt = lib.lookupFunction<_ColIntNative, _ColIntDart>(
      'sqlite3_column_int64',
    );
    colDouble = lib.lookupFunction<_ColDoubleNative, _ColDoubleDart>(
      'sqlite3_column_double',
    );
    errmsg = lib.lookupFunction<_ErrmsgNative, _ErrmsgDart>('sqlite3_errmsg');
  }

  static final _Sqlite instance = _Sqlite._();

  late final _OpenDart open;
  late final _CloseDart close;
  late final _ExecDart exec;
  late final _PrepareDart prepare;
  late final _StepDart step;
  late final _FinalizeDart finalize;
  late final _ColCountDart colCount;
  late final _ColNameDart colName;
  late final _ColTypeDart colType;
  late final _ColTextDart colText;
  late final _ColIntDart colInt;
  late final _ColDoubleDart colDouble;
  late final _ErrmsgDart errmsg;
}

class FfiWhosDbExecutor implements WhosDbExecutor {
  FfiWhosDbExecutor._(this._db);

  final Pointer<Void> _db;

  static Future<FfiWhosDbExecutor> open(String dbPath) async {
    final s = _Sqlite.instance;
    final pathPtr = dbPath.toNativeUtf8();
    final dbPtr = calloc<Pointer<Void>>();
    final rc = s.open(pathPtr, dbPtr);
    calloc.free(pathPtr);
    if (rc != 0) {
      throw StateError('sqlite 打开失败 rc=$rc: $dbPath');
    }
    final db = dbPtr.value;
    calloc.free(dbPtr);
    return FfiWhosDbExecutor._(db);
  }

  String get _err => _Sqlite.instance.errmsg(_db).toDartString();

  @override
  Future<void> execute(String sql) async {
    final s = _Sqlite.instance;
    final sqlPtr = sql.toNativeUtf8();
    final errPtr = calloc<Pointer<Utf8>>();
    final rc = s.exec(_db, sqlPtr, nullptr, nullptr, errPtr);
    calloc.free(sqlPtr);
    calloc.free(errPtr);
    if (rc != 0) throw StateError('sqlite 执行失败: $_err << $sql');
  }

  @override
  Future<void> executeBatch(List<String> statements) async {
    if (statements.isEmpty) return;
    await execute('BEGIN');
    try {
      for (final sql in statements) {
        await execute(sql);
      }
      await execute('COMMIT');
    } catch (_) {
      try {
        await execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    final s = _Sqlite.instance;
    final sqlPtr = sql.toNativeUtf8();
    final stmtPtr = calloc<Pointer<Void>>();
    final rc = s.prepare(_db, sqlPtr, -1, stmtPtr, nullptr);
    calloc.free(sqlPtr);
    if (rc != 0) {
      calloc.free(stmtPtr);
      throw StateError('sqlite 预备失败: $_err << $sql');
    }
    final stmt = stmtPtr.value;
    calloc.free(stmtPtr);
    final rows = <Map<String, Object?>>[];
    try {
      while (true) {
        final stepRc = s.step(stmt);
        if (stepRc == 100) {
          final count = s.colCount(stmt);
          final row = <String, Object?>{};
          for (var i = 0; i < count; i++) {
            final name = s.colName(stmt, i).toDartString();
            row[name] = switch (s.colType(stmt, i)) {
              1 => s.colInt(stmt, i),
              2 => s.colDouble(stmt, i),
              3 => s.colText(stmt, i).toDartString(),
              _ => null,
            };
          }
          rows.add(row);
        } else if (stepRc == 101) {
          break;
        } else {
          throw StateError('sqlite 取行失败: $_err << $sql');
        }
      }
    } finally {
      s.finalize(stmt);
    }
    return rows;
  }

  @override
  Future<void> close() async {
    _Sqlite.instance.close(_db);
  }
}

String _pad(String s) => s.padRight(6000, 'x');

void main() {
  group('解析与剔除', () {
    test('女优索引简介字段与片商去重', () {
      final html = _pad(
        '<a href="/type/actor/11.html" title="三上悠亚"><img src="a.jpg" '
        'alt="三上悠亚，日语：三上悠亜，1993年8月16日出生，身高159厘米，'
        'B85-W57-H88，F罩杯，2015年正式出道。">作品数：123</a>'
        '<a href="/type/actor/11.html" title="三上悠亚"><img src="a.jpg" '
        'alt="dup">作品数：123</a>',
      );
      final rows = yk8ParseActressIndex(html);
      expect(rows, hasLength(1));
      expect(rows.single.birth, '1993-08-16');
      expect(rows.single.height, '159');
      expect(rows.single.measurements, 'B85-W57-H88');
      expect(rows.single.cup, 'F');
      expect(rows.single.debutYear, '2015');
      expect(rows.single.workCount, 123);
      final line = actressProfileInfoLine({
        '生日': rows.single.birth,
        '出道': rows.single.debutYear,
        '身高': rows.single.height,
        '三围': rows.single.measurements,
      }, now: DateTime(2026, 12, 20));
      expect(line, contains('2015年出道'));
      expect(line, contains('159cm'));
    });

    test('分类剔除94口径：坏词入口 excluded 且别名命中整入口剔', () {
      final html = _pad(
        '<a href="/video/type/1.html">日本有码</a>'
        '<a href="/video/type/2.html">萝莉少女</a>'
        '<a href="/video/type/3.html">偷拍外流</a>'
        '<a href="/video/type/3.html">国产精品</a>'
        '<a href="/video/type/4.html">日本有码</a>',
      );
      final cats = yk8ParseCategories(html);
      expect(cats.where((c) => !c.excluded).map((c) => c.typeId), [1, 4]);
      expect(cats.where((c) => c.excluded).map((c) => c.typeId), [2, 3]);
      // 归一：1 与 4 同名一个分类名。
      expect(cats.where((c) => !c.excluded).map((c) => c.name).toSet(), {
        '日本有码',
      });
    });

    test('列表卡/尾页/详情/播放链接/域名重解析', () {
      final list = _pad(
        """<a id="content1" href='/video/info/99.html' title="SSIS-001 标题" """
        '><div class="cover"><img src="c.jpg"></div>'
        '<span class="type">日本有码</span><span class="time">2026-01-01</span></a>'
        '<a href="/video/type/actor/11/7.html">尾页</a>',
      );
      final cards = yk8ParseListCards(list);
      expect(cards.single.vid, 99);
      expect(cards.single.code, 'SSIS-001');
      expect(yk8ParseTotalPages(list), 7);
      final detail = yk8ParseDetail(_pad('主演：三上悠亚 番号：SSIS-001 片商：S1 相关推荐'));
      expect(detail.actress, '三上悠亚');
      expect(detail.studio, 'S1');
      expect(
        yk8ParsePlayUrls(
          'x https://a.example/1.m3u8 y https://a.example/1.m3u8',
        ),
        ['https://a.example/1.m3u8'],
      );
      expect(
        yk8ResolveBaseUrl(
          '<link rel="canonical" href="https://8kyingku999.buzz/">',
        ),
        'https://8kyingku999.buzz',
      );
    });
  });

  group('合并对键与原子切换', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('yk8'));
    tearDown(() async => tmp.delete(recursive: true));

    Future<Yk8CrawlStore> seedStore() async {
      final store = Yk8CrawlStore(Directory(path.join(tmp.path, 'work')));
      await store.open();
      store.categories = const [
        Yk8Category(typeId: 1, name: '日本有码'),
        Yk8Category(typeId: 2, name: '萝莉少女'),
      ];
      await store.appendActresses(const [
        Yk8Actress(
          id: 11,
          name: '三上悠亚',
          avatar: 'a.jpg',
          birth: '1993-08-16',
          height: '159',
          measurements: 'B85-W57-H88',
          debutYear: '2015',
        ),
      ]);
      await store.appendStudios(const [
        Yk8Studio(id: 5, name: 'S1', workCount: 10),
      ]);
      // 同番号两 vid + 同址播放链接：合并成一部、线路不重复挂。
      await store.appendWorks([
        Yk8Work(
          vid: 99,
          code: 'SSIS-001',
          title: '标题',
          cover: 'c.jpg',
          category: '日本有码',
          actressNames: {'三上悠亚'},
          studioNames: {'S1'},
          tags: {'日本有码'},
          playUrls: {'https://a.example/1.m3u8'},
        ),
        Yk8Work(
          vid: 100,
          code: 'SSIS-001',
          playUrls: {'https://a.example/1.m3u8', 'https://a.example/2.m3u8'},
        ),
      ]);
      return store;
    }

    test('同番号合并/线路去重/资料列/剔除标签不打/原库.bak', () async {
      final store = await seedStore();
      final merger = Yk8LibraryMerger(executorFactory: FfiWhosDbExecutor.open);
      final first = await merger.merge(
        store: store,
        saveDir: tmp.path,
        scopeLabel: 'test',
      );
      expect(first.ok, isTrue, reason: first.error ?? '');
      expect(first.videosAdded, 1);
      expect(first.playLinesAdded, 2);
      final dbPath = WhosSavePath.ykDbPathOf(tmp.path);
      var exec = await FfiWhosDbExecutor.open(dbPath);
      expect(
        (await exec.query('SELECT COUNT(*) c FROM videos')).single['c'],
        1,
      );
      expect(
        (await exec.query(
          'SELECT COUNT(*) c FROM video_play_urls',
        )).single['c'],
        2,
      );
      final actress = (await exec.query(
        'SELECT debut_year, height, birth FROM actresses',
      )).single;
      expect(actress['debut_year'], '2015');
      expect(actress['height'], '159');
      expect(
        (await exec.query('SELECT COUNT(*) c FROM video_actress')).single['c'],
        1,
      );
      expect(
        (await exec.query('SELECT COUNT(*) c FROM yk_work_studio')).single['c'],
        1,
      );
      await exec.close();
      // 再合并：不重复建作品不重复挂同址，原库留 .bak。
      final second = await merger.merge(
        store: store,
        saveDir: tmp.path,
        scopeLabel: 'test2',
      );
      expect(second.ok, isTrue);
      expect(second.videosAdded, 0);
      expect(second.playLinesAdded, 0);
      expect(await File('$dbPath.bak').exists(), isTrue);
      expect(await File('$dbPath.merge-tmp').exists(), isFalse);
      exec = await FfiWhosDbExecutor.open(dbPath);
      expect(
        (await exec.query('SELECT COUNT(*) c FROM videos')).single['c'],
        1,
      );
      await exec.close();
    });

    test('取消合并原库未动', () async {
      final store = await seedStore();
      final merger = Yk8LibraryMerger(executorFactory: FfiWhosDbExecutor.open);
      await merger.merge(store: store, saveDir: tmp.path, scopeLabel: 'a');
      final dbPath = WhosSavePath.ykDbPathOf(tmp.path);
      final before = await File(dbPath).readAsBytes();
      final cancelled = await merger.merge(
        store: store,
        saveDir: tmp.path,
        scopeLabel: 'b',
        isCancelled: () => true,
      );
      expect(cancelled.ok, isFalse);
      expect(await File(dbPath).readAsBytes(), before);
    });

    test('合并进导入区数据库：同番号关联新增播放线路不建单独库', () async {
      final store = await seedStore();
      // 导入区库预置同番号作品 + 一条旧线路。
      final importedPath = path.join(tmp.path, 'imported', '女优库.db');
      await Directory(path.dirname(importedPath)).create(recursive: true);
      var exec = await FfiWhosDbExecutor.open(importedPath);
      for (final ddl in WhosLibraryMerger.standardDdl) {
        await exec.execute(ddl);
      }
      await exec.execute(
        "INSERT INTO videos (vod_id, title) VALUES ('SSIS-001', '旧标题')",
      );
      await exec.execute(
        "INSERT INTO video_play_urls (vod_id, play_url, play_from) "
        "VALUES ('SSIS-001', 'https://old.example/0.m3u8', 'whos')",
      );
      await exec.close();

      final merger = Yk8LibraryMerger(executorFactory: FfiWhosDbExecutor.open);
      final result = await merger.merge(
        store: store,
        saveDir: tmp.path,
        scopeLabel: 'test-imported',
        targetDbPath: importedPath,
      );
      expect(result.ok, isTrue, reason: result.error ?? '');
      expect(result.dbPath, importedPath);
      expect(result.videosAdded, 0);
      expect(result.videosMerged, 1);
      expect(result.playLinesAdded, 2);
      expect(result.linksAdded, 1);
      // 单独 8k 库不建，导入库原位更新且留 .bak。
      expect(await File(WhosSavePath.ykDbPathOf(tmp.path)).exists(), isFalse);
      expect(await File('$importedPath.bak').exists(), isTrue);
      exec = await FfiWhosDbExecutor.open(importedPath);
      expect(
        (await exec.query(
          "SELECT COUNT(*) c FROM video_play_urls WHERE vod_id = 'SSIS-001'",
        )).single['c'],
        3,
      );
      expect(
        (await exec.query(
          "SELECT COUNT(*) c FROM video_play_urls WHERE play_from = '8k影库'",
        )).single['c'],
        2,
      );
      expect(
        (await exec.query('SELECT COUNT(*) c FROM video_actress')).single['c'],
        1,
      );
      await exec.close();
    });
  });

  group('服务全链', () {
    test('假取页整站小样本：剔除分类不爬、失败页不写标记可续', () async {
      SharedPreferences.setMockInitialValues({});
      final tmp = await Directory.systemTemp.createTemp('yk8svc');
      addTearDown(() => tmp.delete(recursive: true));
      final saveDir = Directory(path.join(tmp.path, 'save'));
      await WhosSavePath.storeDir(saveDir.path);
      final fetched = <String>[];
      var failDetailOnce = true;
      Future<({int? status, String body})?> fetch(String url) async {
        fetched.add(url);
        String page(String body) => _pad(body);
        if (url.endsWith('/')) {
          return (
            status: 200,
            body: page(
              '<link rel="canonical" href="https://8kyingku999.buzz/">'
              '<a href="/video/type/1.html">日本有码</a>'
              '<a href="/video/type/2.html">偷拍外流</a>',
            ),
          );
        }
        if (url.endsWith('/actor.html')) {
          return (
            status: 200,
            body: page(
              '<a href="/type/actor/11.html" title="三上悠亚">'
              '<img src="a.jpg" alt="1993年8月16日出生，身高159厘米">作品数：1</a>',
            ),
          );
        }
        if (url.endsWith('/studio.html')) {
          return (
            status: 200,
            body: page(
              '<a href="/type/studio/5.html" title="S1">'
              '<img src="s.jpg" alt="S1">作品数：1</a>',
            ),
          );
        }
        if (url.contains('/video/type/actor/11/1.html') ||
            url.contains('/video/type/studio/5/1.html') ||
            url.contains('/video/type/1/1.html')) {
          return (
            status: 200,
            body: page(
              """<a id="content1" href='/video/info/99.html' title="SSIS-001 标题">"""
              '<div class="cover"><img src="c.jpg"></div>'
              '<span class="type">日本有码</span>'
              '<span class="time">2026-01-01</span></a>',
            ),
          );
        }
        if (url.contains('/video/info/99.html')) {
          if (failDetailOnce) {
            failDetailOnce = false;
            return null;
          }
          return (status: 200, body: page('主演：三上悠亚 番号：SSIS-001 片商：S1 相关推荐'));
        }
        if (url.contains('/video/play/99.html')) {
          return (status: 200, body: page('https://a.example/1.m3u8'));
        }
        return (status: 404, body: '');
      }

      final service = WhosCrawlService(
        executorFactory: FfiWhosDbExecutor.open,
        supportDirProvider: () async =>
            Directory(path.join(tmp.path, 'support')),
        yk8Fetch: fetch,
      );
      final settings = WhosCrawlSettings(
        targetSiteId: WhosCrawlTargetSite.yk8Default.id,
        targetSiteName: '8k影库',
        targetBaseUrl: WhosCrawlTargetSite.yk8Default.baseUrl,
        targetEngine: WhosCrawlEngine.yk8,
        threadCount: 1,
      );
      await service.start(settings);
      // 详情首取失败：本轮失败、断点保留；剔除分类从没被取。
      expect(service.state.value.runState, WhosCrawlRunState.failed);
      expect(fetched.any((u) => u.contains('/video/type/2/')), isFalse);
      expect(fetched.any((u) => u.contains('8kyingku999.buzz')), isTrue);
      // 续跑：已完成列表页不重取，详情补上后完成。
      fetched.clear();
      await service.start(settings);
      expect(
        service.state.value.runState,
        WhosCrawlRunState.completed,
        reason: service.logLines.value.join('\n'),
      );
      expect(fetched.any((u) => u.contains('/video/type/actor/')), isFalse);
      final dbPath = WhosSavePath.ykDbPathOf(saveDir.path);
      expect(await File(dbPath).exists(), isTrue);
      final exec = await FfiWhosDbExecutor.open(dbPath);
      expect(
        (await exec.query('SELECT COUNT(*) c FROM videos')).single['c'],
        1,
      );
      expect(
        (await exec.query(
          "SELECT COUNT(*) c FROM video_play_urls WHERE play_from = '8k影库'",
        )).single['c'],
        1,
      );
      await exec.close();
    });

    test('同时爬：列表第二页未完，第一页作品详情播放链接已取', () async {
      SharedPreferences.setMockInitialValues({});
      final tmp = await Directory.systemTemp.createTemp('yk8pipe');
      addTearDown(() => tmp.delete(recursive: true));
      final saveDir = Directory(path.join(tmp.path, 'save'));
      await WhosSavePath.storeDir(saveDir.path);
      final fetched = <String>[];
      final page2Gate = Completer<void>();
      var page2Started = false;
      String card(int vid, String code) =>
          """<a id="content1" href='/video/info/$vid.html' title="$code 标题">"""
          '<div class="cover"><img src="c.jpg"></div>'
          '<span class="type">日本有码</span>'
          '<span class="time">2026-01-01</span></a>';
      Future<({int? status, String body})?> fetch(String url) async {
        fetched.add(url);
        if (url.endsWith('/')) {
          return (
            status: 200,
            body: _pad(
              '<link rel="canonical" href="https://8kyingku999.buzz/">'
              '<a href="/video/type/1.html">日本有码</a>',
            ),
          );
        }
        if (url.endsWith('/actor.html')) {
          return (
            status: 200,
            body: _pad(
              '<a href="/type/actor/11.html" title="三上悠亚">'
              '<img src="a.jpg" alt="1993年8月16日出生">作品数：2</a>',
            ),
          );
        }
        if (url.contains('/video/type/actor/11/1.html')) {
          return (
            status: 200,
            body: _pad(
              '${card(99, 'SSIS-001')}'
              '<a href="/video/type/actor/11/2.html">尾页</a>',
            ),
          );
        }
        if (url.contains('/video/type/actor/11/2.html')) {
          page2Started = true;
          await page2Gate.future;
          return (status: 200, body: _pad(card(100, 'SSIS-002')));
        }
        if (url.contains('/video/info/99.html')) {
          return (status: 200, body: _pad('主演：三上悠亚 番号：SSIS-001 片商：S1 相关推荐'));
        }
        if (url.contains('/video/info/100.html')) {
          return (status: 200, body: _pad('主演：三上悠亚 番号：SSIS-002 片商：S1 相关推荐'));
        }
        if (url.contains('/video/play/99.html')) {
          return (status: 200, body: _pad('https://a.example/99.m3u8'));
        }
        if (url.contains('/video/play/100.html')) {
          return (status: 200, body: _pad('https://a.example/100.m3u8'));
        }
        return (status: 404, body: '');
      }

      final service = WhosCrawlService(
        executorFactory: FfiWhosDbExecutor.open,
        supportDirProvider: () async =>
            Directory(path.join(tmp.path, 'support')),
        yk8Fetch: fetch,
      );
      final settings = WhosCrawlSettings(
        targetSiteId: WhosCrawlTargetSite.yk8Default.id,
        targetSiteName: '8k影库',
        targetBaseUrl: WhosCrawlTargetSite.yk8Default.baseUrl,
        targetEngine: WhosCrawlEngine.yk8,
        threadCount: 3,
        ykStudios: false,
        ykCategories: false,
      );
      final running = service.start(settings);
      // 等详情工人取到第一页作品的播放链接：此时列表第二页
      // 还卡在闸上没爬完，证明不是等列表全完才取详情。
      for (var i = 0; i < 200; i++) {
        if (fetched.any((u) => u.contains('/video/play/99.html'))) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // 列表工人随后进第二页并卡在闸上：第二页没爬完，
      // 第一页作品的播放链接已经取到了。
      for (var i = 0; i < 200 && !page2Started; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(page2Started, isTrue, reason: fetched.join('\n'));
      expect(
        fetched.any((u) => u.contains('/video/play/99.html')),
        isTrue,
        reason: '列表未爬完时详情播放链接应已同时取：${fetched.join('\n')}',
      );
      expect(service.state.value.running, isTrue);
      expect(
        service.logLines.value.any((l) => l.contains('同时爬：列表工人 1')),
        isTrue,
        reason: service.logLines.value.join('\n'),
      );
      page2Gate.complete();
      await running;
      expect(
        service.state.value.runState,
        WhosCrawlRunState.completed,
        reason: service.logLines.value.join('\n'),
      );
      final exec = await FfiWhosDbExecutor.open(
        WhosSavePath.ykDbPathOf(saveDir.path),
      );
      expect(
        (await exec.query(
          "SELECT COUNT(*) c FROM video_play_urls WHERE play_from = '8k影库'",
        )).single['c'],
        2,
      );
      await exec.close();
    });

    test('服务全链并入导入区数据库：播放线路与新增统计落导入库', () async {
      SharedPreferences.setMockInitialValues({});
      final tmp = await Directory.systemTemp.createTemp('yk8imp');
      addTearDown(() => tmp.delete(recursive: true));
      final saveDir = Directory(path.join(tmp.path, 'save'));
      await WhosSavePath.storeDir(saveDir.path);
      // 导入区库预置同番号旧作品，爬取后应关联新增播放线路。
      final importedPath = path.join(tmp.path, 'imported', '女优库.db');
      await Directory(path.dirname(importedPath)).create(recursive: true);
      var exec = await FfiWhosDbExecutor.open(importedPath);
      for (final ddl in WhosLibraryMerger.standardDdl) {
        await exec.execute(ddl);
      }
      await exec.execute(
        "INSERT INTO videos (vod_id, title) VALUES ('SSIS-001', '旧标题')",
      );
      await exec.close();

      Future<({int? status, String body})?> fetch(String url) async {
        if (url.endsWith('/')) {
          return (
            status: 200,
            body: _pad(
              '<link rel="canonical" href="https://8kyingku999.buzz/">'
              '<a href="/video/type/1.html">日本有码</a>',
            ),
          );
        }
        if (url.endsWith('/actor.html')) {
          return (
            status: 200,
            body: _pad(
              '<a href="/type/actor/11.html" title="三上悠亚">'
              '<img src="a.jpg" alt="1993年8月16日出生">作品数：1</a>',
            ),
          );
        }
        if (url.contains('/video/type/actor/11/1.html')) {
          return (
            status: 200,
            body: _pad(
              """<a id="content1" href='/video/info/99.html' title="SSIS-001 标题">"""
              '<div class="cover"><img src="c.jpg"></div>'
              '<span class="type">日本有码</span>'
              '<span class="time">2026-01-01</span></a>',
            ),
          );
        }
        if (url.contains('/video/info/99.html')) {
          return (status: 200, body: _pad('主演：三上悠亚 番号：SSIS-001 片商：S1 相关推荐'));
        }
        if (url.contains('/video/play/99.html')) {
          return (status: 200, body: _pad('https://a.example/1.m3u8'));
        }
        return (status: 404, body: '');
      }

      final service = WhosCrawlService(
        executorFactory: FfiWhosDbExecutor.open,
        supportDirProvider: () async =>
            Directory(path.join(tmp.path, 'support')),
        yk8Fetch: fetch,
        ykImportedDbPath: () async => importedPath,
      );
      await service.start(
        WhosCrawlSettings(
          targetSiteId: WhosCrawlTargetSite.yk8Default.id,
          targetSiteName: '8k影库',
          targetBaseUrl: WhosCrawlTargetSite.yk8Default.baseUrl,
          targetEngine: WhosCrawlEngine.yk8,
          threadCount: 1,
          ykStudios: false,
          ykCategories: false,
        ),
      );
      expect(
        service.state.value.runState,
        WhosCrawlRunState.completed,
        reason: service.logLines.value.join('\n'),
      );
      // 统计实数：新增女优 1、同番号合并 1、新增播放线路 1。
      expect(service.state.value.mergeResult?.actressesAdded, 1);
      expect(service.state.value.mergeResult?.videosUpdated, 1);
      expect(
        service.logLines.value.any(
          (l) => l.contains('已并入导入区数据库') && l.contains('播放线路新增 1'),
        ),
        isTrue,
        reason: service.logLines.value.join('\n'),
      );
      expect(
        service.logLines.value.any(
          (l) => l.contains('本轮累计新增作品 0') && l.contains('新增女优 1'),
        ),
        isTrue,
        reason: service.logLines.value.join('\n'),
      );
      exec = await FfiWhosDbExecutor.open(importedPath);
      expect(
        (await exec.query(
          "SELECT COUNT(*) c FROM video_play_urls "
          "WHERE vod_id = 'SSIS-001' AND play_from = '8k影库'",
        )).single['c'],
        1,
      );
      expect(
        (await exec.query('SELECT COUNT(*) c FROM video_actress')).single['c'],
        1,
      );
      await exec.close();
      expect(await File(WhosSavePath.ykDbPathOf(saveDir.path)).exists(), isFalse);
    });
  });
}
