// 书源分流 + 数据库检测（2026-12-19 用户令）：
// 书源走阅读链（正文/首图/音频验真、搜索兜底书单），
// db/sql 数据库验完整性/表/播放链接，含导入库同口径。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/database_detect.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/local_source_scan.dart';
import 'package:fqapp/services/nonvideo_play.dart';
import 'package:fqapp/services/source_detect.dart';
import 'package:fqapp/services/source_registry.dart';

class _FakeClient extends DramaSiteContentClient {
  _FakeClient({
    this.categoryList = const [DramaSiteCategory('book', '书城')],
    this.items = const [DramaSiteItem(id: 'b1', title: '书一', cover: '')],
    this.searchItems = const [],
    this.playUrl = '',
  });

  final List<DramaSiteCategory> categoryList;
  final List<DramaSiteItem> items;
  final List<DramaSiteItem> searchItems;
  final String playUrl;

  @override
  Future<List<DramaSiteCategory>> categories() async => categoryList;

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async =>
      DramaSiteCatalogPage(items: items, hasMore: false);

  @override
  Future<List<DramaSiteItem>> search(String query) async => searchItems;

  @override
  Future<DramaSiteDetail> detail(String seriesId) async => DramaSiteDetail(
    id: seriesId,
    title: '书一',
    cover: '',
    synopsis: '',
    episodes: const [DramaSiteEpisode(videoId: 'c1', title: '第1章')],
  );

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async =>
      DramaPlaySource(url: playUrl);
}

SourceEntry _bookEntry(String type) => SourceEntry(
  id: 'book-$type',
  name: '测试书源',
  kind: SourceKind.builtinDrama,
  extra: {'contentType': type},
);

Future<DetectOutcome> _runBook(String type, _FakeClient client) =>
    SourceDetectService.detect(
      _bookEntry(type),
      deep: true,
      withRisk: false,
      verifyPlay: true,
      keyword: '影',
      stepTimeout: const Duration(seconds: 2),
      clientOverride: client,
    );

void main() {
  group('书源分流', () {
    test('小说正文非空才可用，步骤走书单/目录/正文', () async {
      final payload = jsonEncode({
        'title': '第1章',
        'content': '这是一段足够长的正文内容用来验证阅读链是否真的能读到字。',
      });
      final outcome = await _runBook(
        'novel',
        _FakeClient(playUrl: 'novel://$payload'),
      );
      expect(outcome.state, DetectState.ok);
      expect(outcome.detail, contains('正文验证成功'));
      expect(
        outcome.steps.map((s) => s.label),
        containsAll(['书单', '目录', '正文']),
      );
      expect(outcome.kindLabel, contains('小说'));
    });

    test('小说正文空判失效，不再取到即算可用', () async {
      final payload = jsonEncode({'title': '第1章', 'content': ''});
      final outcome = await _runBook(
        'novel',
        _FakeClient(playUrl: 'novel://$payload'),
      );
      expect(outcome.state, DetectState.dead);
      expect(outcome.failReason, '正文打不开');
    });

    test('小说只回章节页地址标部分不判死', () async {
      final outcome = await _runBook(
        'novel',
        _FakeClient(playUrl: 'https://example.com/chapter/1.html'),
      );
      expect(outcome.state, DetectState.part);
      expect(outcome.detail, contains('读不到正文'));
    });

    test('书源没分类靠搜索出书单', () async {
      final payload = jsonEncode({
        'title': '第1章',
        'content': '搜索兜底出来的书也要能验到正文内容才算检测成功啊。',
      });
      final outcome = await _runBook(
        'novel',
        _FakeClient(
          categoryList: const [],
          items: const [],
          searchItems: const [DramaSiteItem(id: 'b1', title: '书一', cover: '')],
          playUrl: 'novel://$payload',
        ),
      );
      expect(outcome.state, DetectState.ok);
    });

    test('漫画首图打不开不算可用', () async {
      final outcome = await SourceDetectService.probeBookContent(
        'pics://https://127.0.0.1:1/a.jpg&&https://127.0.0.1:1/b.jpg',
        const {},
        RegisteredPlayType.comic,
      );
      expect(outcome.ok, isFalse);
      expect(outcome.detail, contains('图片打不开'));
    });

    test('登记小说却回视频流标部分不误杀', () async {
      final outcome = await _runBook(
        'novel',
        _FakeClient(playUrl: 'https://example.com/movie.m3u8'),
      );
      expect(outcome.state, DetectState.part);
    });
  });

  group('数据库检测', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dbdetect');
    });
    tearDown(() async {
      await dir.delete(recursive: true);
    });

    LocalSourceFile local(String path, String ext) => LocalSourceFile(
      path: path,
      name: path.split('/').last,
      ext: ext,
      size: 0,
    );

    test('SQL 文本库：表/插入/播放链接探活可用', () async {
      final file = File('${dir.path}/lib.sql');
      await file.writeAsString('''
CREATE TABLE videos (id INTEGER, title TEXT);
CREATE TABLE video_play_urls (id INTEGER, url TEXT);
INSERT INTO videos VALUES (1, '片一');
INSERT INTO video_play_urls VALUES (1, 'https://example.com/a.m3u8');
''');
      final outcome = await DatabaseDetectService.detect(
        local(file.path, '.sql'),
        probeLink: (url) async =>
            (ok: true, transient: false, partial: false, detail: '能播'),
      );
      expect(outcome.state, DetectState.ok);
      expect(outcome.detail, contains('数据库可用'));
      expect(outcome.steps.map((s) => s.label), containsAll(['表', '播放链接']));
    });

    test('SQL 只有磁力标部分', () async {
      final file = File('${dir.path}/magnet.sql');
      await file.writeAsString('''
CREATE TABLE video_play_urls (id INTEGER, url TEXT);
INSERT INTO video_play_urls VALUES (1, 'magnet:?xt=urn:btih:abc');
''');
      final outcome = await DatabaseDetectService.detect(
        local(file.path, '.sql'),
      );
      expect(outcome.state, DetectState.part);
      expect(outcome.failReason, '只有磁力链接');
    });

    test('不是数据库文件判失效', () async {
      final file = File('${dir.path}/fake.sql');
      await file.writeAsString('hello world');
      final outcome = await DatabaseDetectService.detect(
        local(file.path, '.sql'),
      );
      expect(outcome.state, DetectState.dead);
    });

    test('SQLite 本体：完整性/表行数/链接抽样', () async {
      final file = File('${dir.path}/lib.db');
      await file.writeAsBytes([
        ...'SQLite format 3\u0000'.codeUnits,
        ...List.filled(100, 0),
      ]);
      Future<List<Map<String, Object?>>> query(String sql) async {
        if (sql.contains('quick_check')) {
          return [
            {'quick_check': 'ok'},
          ];
        }
        if (sql.contains('sqlite_master')) {
          return [
            {'name': 'videos'},
            {'name': 'video_play_urls'},
          ];
        }
        if (sql.contains('table_info')) {
          return [
            {'name': 'url'},
          ];
        }
        if (sql.contains("LIKE 'http%'") && sql.contains('COUNT')) {
          return [
            {'c': 10},
          ];
        }
        if (sql.contains("LIKE 'magnet:%'")) {
          return [
            {'c': 0},
          ];
        }
        if (sql.contains('SELECT "url"')) {
          return [
            {'u': 'https://example.com/a.m3u8'},
          ];
        }
        if (sql.contains('COUNT')) {
          return [
            {'c': 100},
          ];
        }
        return const [];
      }

      final outcome = await DatabaseDetectService.detect(
        local(file.path, '.db'),
        opener: (path) async => (query: query, close: () async {}),
        probeLink: (url) async =>
            (ok: true, transient: false, partial: false, detail: '能播'),
      );
      expect(outcome.state, DetectState.ok);
      expect(
        outcome.steps.map((s) => s.label),
        containsAll(['完整性', '表', '播放链接']),
      );
    });

    test('SQLite 完整性不过判损坏', () async {
      final file = File('${dir.path}/bad.db');
      await file.writeAsBytes([
        ...'SQLite format 3\u0000'.codeUnits,
        ...List.filled(100, 0),
      ]);
      final outcome = await DatabaseDetectService.detect(
        local(file.path, '.db'),
        opener: (path) async => (
          query: (sql) async => [
            {'quick_check': 'database disk image is malformed'},
          ],
          close: () async {},
        ),
      );
      expect(outcome.state, DetectState.dead);
      expect(outcome.failReason, '数据库损坏');
    });
  });
}
