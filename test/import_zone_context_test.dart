import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/local_file_import.dart';
import 'package:fqapp/services/site_cookie_store.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/services/zone_source_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 导入分流纠错（2026-12-20 用户发图「小说区导入py怎么进
/// 影视区了」+定版「应该要在那个区导入就进那个区」，同日
/// 再报「影视区导入小说py没有自动分流」合并口径）：内容
/// 类型明确按实际类型自动分流，判不出才落导入所在区；
/// 存量误落影视区的小说 py 启动复检归位。
const _videoPy = '''
class Spider:
    def homeContent(self, filter):
        return {"class": [{"type_id": "1", "type_name": "电影"}], "list": []}
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "https://example.test/a.m3u8", "header": {}}
''';

/// 类型判不出的 py：无取流标记、无类型词，落位只看导入区。
const _plainPy = '''
class Spider:
    def homeContent(self, filter):
        return {"class": [{"type_id": "1", "type_name": "全部"}], "list": []}
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 1, "url": id, "header": {}}
''';

/// 截图同形小说 py：分类全「小说·」、正文 novel://、源码
/// 带 .m3u8 兜底字面量。
const _novelPy = '''
class Spider:
    def homeContent(self, filter):
        return {"class": [{"type_id": "1", "type_name": "小说·校园言情"},
                          {"type_id": "2", "type_name": "小说·都市言情"}],
                "list": []}
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "novel://" + id,
                "fallback": "https://example.test/a.m3u8", "header": {}}
''';

const _comicPy = '''
class Spider:
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "pics://" + id, "header": {}}
''';

const _audioPy = '''
class Spider:
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "https://example.test/a.mp3", "header": {}}
''';

SourceEntry _entry({
  String name = '禁漫天堂（漫画小说视频）',
  String type = 'novel',
  List<Map<String, String>>? categories,
}) {
  return SourceEntry(
    id: 'x1',
    name: name,
    kind: SourceKind.pyImport,
    address: 'x.py',
    detail: '',
    extra: {
      'contentType': type,
      if (categories != null) 'extractedCategories': categories,
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('import_zone_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async =>
          call.method == 'getApplicationSupportDirectory' ? temp.path : null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('juhe/pybridge'),
      (call) async => call.method == 'validate'
          ? jsonEncode({
              'ok': true,
              'hasSpider': true,
              'missing': [],
              'error': '',
            })
          : jsonEncode({'available': false}),
    );
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('判不出类型的 py 在哪个区导入就进哪个区', () async {
    final novel = await LocalFileImportService.instance.importPickedFiles([
      (name: '春色小说.py', bytes: utf8.encode(_plainPy), error: null),
    ], forcedContentType: ContentType.novel);
    expect(novel.successCount, 1);
    expect(novel.summaryText, contains('春色小说（小说区）'));
    final entry = SourceRegistry.instance.custom.firstWhere(
      (e) => e.name == '春色小说',
    );
    expect(entry.contentType, ContentType.novel);
    expect(readingZoneAcceptsEntry(ReadingZone.novel, entry), isTrue);

    final comic = await LocalFileImportService.instance.importPickedFiles([
      (name: '某站.py', bytes: utf8.encode(_plainPy), error: null),
    ], forcedContentType: ContentType.comic);
    expect(comic.summaryText, contains('某站（漫画区）'));
  });

  test('影视区导入明确小说 py 自动分流进小说区', () async {
    final result = await LocalFileImportService.instance.importPickedFiles([
      (name: '爱丽丝书屋.py', bytes: utf8.encode(_novelPy), error: null),
    ], forcedContentType: ContentType.video);
    expect(result.successCount, 1);
    expect(result.summaryText, contains('爱丽丝书屋（小说区）'));
    final entry = SourceRegistry.instance.custom.firstWhere(
      (e) => e.name == '爱丽丝书屋',
    );
    expect(entry.contentType, ContentType.novel);
    expect(readingZoneAcceptsEntry(ReadingZone.novel, entry), isTrue);
  });

  test('明确漫画/听书/视频 py 跨区导入按实际类型分流', () async {
    final comic = await LocalFileImportService.instance.importPickedFiles([
      (name: '跨区漫画.py', bytes: utf8.encode(_comicPy), error: null),
    ], forcedContentType: ContentType.video);
    expect(comic.summaryText, contains('跨区漫画（漫画区）'));

    final audio = await LocalFileImportService.instance.importPickedFiles([
      (name: '跨区听书.py', bytes: utf8.encode(_audioPy), error: null),
    ], forcedContentType: ContentType.video);
    expect(audio.summaryText, contains('跨区听书（听书区）'));

    final video = await LocalFileImportService.instance.importPickedFiles([
      (name: '跨区影视.py', bytes: utf8.encode(_videoPy), error: null),
    ], forcedContentType: ContentType.novel);
    expect(video.summaryText, contains('跨区影视（影视区）'));
  });

  test('存量误落影视区的小说 py 启动复检自动归位，手动行不覆盖', () async {
    final dir = Directory('${temp.path}/imported_py');
    await dir.create(recursive: true);
    final novelFile = File('${dir.path}/stock_novel.py');
    await novelFile.writeAsString(_novelPy);
    final manualFile = File('${dir.path}/stock_manual.py');
    await manualFile.writeAsString(_novelPy);
    Map<String, dynamic> row(
      String id,
      String name,
      File file,
      Map<String, dynamic> extra,
    ) => {
      'id': id,
      'name': name,
      'kind': 'pyImport',
      'address': file.path.split('/').last,
      'detail': '',
      'enabled': true,
      'extra': {'path': file.path, 'contentType': 'video', ...extra},
    };
    SharedPreferences.setMockInitialValues({
      'juhe_custom_sources': jsonEncode([
        // 补丁9入口区强制误落影视区：带 importZone 戳。
        row('stock1', '存量小说站', novelFile, {'importZone': 'video'}),
        // 用户手动改到影视区：复检不许改回去。
        row('stock2', '手动影视站', manualFile, {'typeManual': true}),
      ]),
    });
    SourceRegistry.instance.debugResetForTest();
    await SourceRegistry.instance.load();
    final stock = SourceRegistry.instance.custom.firstWhere(
      (e) => e.id == 'stock1',
    );
    expect(stock.contentType, ContentType.novel);
    final manual = SourceRegistry.instance.custom.firstWhere(
      (e) => e.id == 'stock2',
    );
    expect(manual.contentType, ContentType.video);
  });

  test('混合源分类前缀分流：comic 只进漫画区', () {
    final entry = _entry(
      categories: [
        {'id': 'c1', 'name': 'comic·全部'},
        {'id': 'c2', 'name': 'comic·爱情'},
        {'id': 'n1', 'name': 'novel·全部'},
        {'id': 'v1', 'name': 'video·全部'},
      ],
    );
    expect(readingZoneAcceptsEntry(ReadingZone.comic, entry), isTrue);
    expect(readingZoneAcceptsEntry(ReadingZone.novel, entry), isTrue);
    expect(readingZoneAcceptsEntry(ReadingZone.audio, entry), isFalse);

    final categories = [
      const DramaSiteCategory('c1', 'comic·全部'),
      const DramaSiteCategory('n1', 'novel·全部'),
      const DramaSiteCategory('v1', 'video·全部'),
    ];
    expect(
      filterCategoriesForContentType(
        categories,
        ContentType.novel,
      ).map((c) => c.id),
      ['n1'],
    );
    expect(
      filterCategoriesForContentType(
        categories,
        ContentType.comic,
      ).map((c) => c.id),
      ['c1'],
    );
    // 无前缀普通源不滤。
    const plain = [DramaSiteCategory('all', '全部')];
    expect(filterCategoriesForContentType(plain, ContentType.novel), plain);
  });

  test('分类未提取时站名自报多区各区都列', () {
    final entry = _entry();
    expect(readingZoneAcceptsEntry(ReadingZone.comic, entry), isTrue);
    expect(readingZoneAcceptsEntry(ReadingZone.novel, entry), isTrue);
  });

  test('CF 验证错误判定认源抛的 CF_CHALLENGE', () {
    expect(
      SiteCookieStore.isVerifyChallengeError(
        'CF_CHALLENGE：輕小說文庫觸發 Cloudflare 驗證，請在「我的›模組」驗證',
      ),
      isTrue,
    );
    expect(SiteCookieStore.isVerifyChallengeError('HTTP 400'), isFalse);
  });
}
