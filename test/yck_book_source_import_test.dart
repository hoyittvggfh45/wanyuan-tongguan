import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/source_registry.dart';
import 'package:fqapp/services/yck_book_source_import.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 书源仓库第一页一键导入：列表页解析、逐条拉 JSON、去重/无效/
/// 失败计数、重复点不重复导入。网络全走 MockClient，不真发请求。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('yck_import_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getApplicationSupportDirectory') {
            return temp.path;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('第一页 id 解析：保序去重、两种链接形都认', () {
    final ids = YckBookSourceImporter.parseFirstPageIds('''
      <a href="/yuedu/shuyuan/content/id/8138.html">a</a>
      <a href="/yuedu/shuyuan/content/id/8141.html">b</a>
      <a href="/yuedu/shuyuan/content/id/8138.html">dup</a>
      <a href="/yuedu/shuyuan/json/id/9001.json">c</a>
      <a href="/yuedu/shuyuans/content/id/780.html">合集不算单源</a>
    ''');
    expect(ids, ['8138', '8141', '9001']);
  });

  test('明确未成年指向不导入', () {
    expect(
      YckBookSourceImporter.isBlockedSource({
        'bookSourceName': '未成年小说',
        'bookSourceUrl': 'https://example.test',
      }),
      isTrue,
    );
    expect(
      YckBookSourceImporter.isBlockedSource({
        'bookSourceName': '普通小说网',
        'bookSourceUrl': 'https://example.test',
      }),
      isFalse,
    );
  });

  test('第一页全部导入：计数对、重复点不重复导', () async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path == '/yuedu/shuyuan/index.html') {
        return http.Response(
          [
            for (final id in [1, 2, 3, 4, 5, 1])
              '<a href="/yuedu/shuyuan/content/id/$id.html">s$id</a>',
          ].join(),
          200,
        );
      }
      Map<String, dynamic> source(String name, String url, int type) => {
        'bookSourceName': name,
        'bookSourceUrl': url,
        'bookSourceType': type,
        'exploreUrl': '玄幻::https://example.test/list',
        'ruleContent': {'content': 'text'},
      };
      switch (path) {
        case '/yuedu/shuyuan/json/id/1.json':
          return http.Response.bytes(
            utf8.encode(jsonEncode(source('甲小说', 'https://a.example.test', 0))),
            200,
          );
        case '/yuedu/shuyuan/json/id/2.json':
          return http.Response.bytes(
            utf8.encode(jsonEncode(source('乙漫画', 'https://b.example.test', 2))),
            200,
          );
        case '/yuedu/shuyuan/json/id/3.json':
          // 与 1 同名同址：批内重复跳过。
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(source('甲小说', 'https://a.example.test/', 0)),
            ),
            200,
          );
        case '/yuedu/shuyuan/json/id/4.json':
          return http.Response.bytes(
            utf8.encode(jsonEncode({'bookSourceName': '缺地址'})),
            200,
          );
        default:
          return http.Response('not found', 404);
      }
    });
    final importer = YckBookSourceImporter(
      client: client,
      bases: const ['https://yck.example.test'],
    );
    final registry = SourceRegistry.instance;

    var lastProgress = '';
    final first = await importer.importFirstPage(
      registry: registry,
      onProgress: (done, total) => lastProgress = '$done/$total',
    );
    expect(first.listed, 5);
    expect(first.imported, 2);
    expect(first.skippedExisting, 1);
    expect(first.skippedInvalid, 1);
    expect(first.failed, 1);
    expect(lastProgress, '5/5');

    final imported = registry.custom
        .where((e) => e.kind == SourceKind.legadoImport)
        .toList();
    expect(imported.map((e) => e.name), containsAll(['甲小说', '乙漫画']));
    expect(
      imported.firstWhere((e) => e.name == '乙漫画').extra['contentType'],
      'comic',
    );
    // 导入自动匹配页签：小说进小说、漫画进漫画，计数明示。
    expect(
      imported.firstWhere((e) => e.name == '甲小说').extra['contentType'],
      'novel',
    );
    expect(first.importedByType, {'小说': 1, '漫画': 1});
    expect(first.summary, contains('小说1'));
    expect(first.summary, contains('漫画1'));

    final second = await importer.importFirstPage(registry: registry);
    expect(second.imported, 0);
    expect(second.skippedExisting, 3);
    expect(second.skippedInvalid, 1);
    expect(second.failed, 1);
  });
}
