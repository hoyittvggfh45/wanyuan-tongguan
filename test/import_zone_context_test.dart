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
/// 影视区了」+定版「应该要在那个区导入就进那个区」）：
/// 入口区强制、混合源分类前缀分流、CF 验证判定。
const _videoPy = '''
class Spider:
    def homeContent(self, filter):
        return {"class": [{"type_id": "1", "type_name": "电影"}], "list": []}
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "https://example.test/a.m3u8", "header": {}}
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

  test('小说区导入带视频标记的 py 必须进小说区，不进影视区', () async {
    final result = await LocalFileImportService.instance.importPickedFiles([
      (name: '春色小说.py', bytes: utf8.encode(_videoPy), error: null),
    ], forcedContentType: ContentType.novel);
    expect(result.successCount, 1);
    expect(result.summaryText, contains('春色小说（小说区）'));
    final entry = SourceRegistry.instance.custom.firstWhere(
      (e) => e.name == '春色小说',
    );
    expect(entry.contentType, ContentType.novel);
    expect(readingZoneAcceptsEntry(ReadingZone.novel, entry), isTrue);
  });

  test('漫画区导入 py 进漫画区', () async {
    final result = await LocalFileImportService.instance.importPickedFiles([
      (name: '某漫画.py', bytes: utf8.encode(_videoPy), error: null),
    ], forcedContentType: ContentType.comic);
    expect(result.summaryText, contains('某漫画（漫画区）'));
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
