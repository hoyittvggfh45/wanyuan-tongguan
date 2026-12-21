import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/cloud_drive/cloud_credential_store.dart';
import 'package:fqapp/cloud_drive/cloud_drive_stations.dart';
import 'package:fqapp/cloud_drive/cloud_provider_selfhosted.dart';
import 'package:fqapp/cloud_drive/cloud_selfhosted_sheet.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

CloudCredentials creds(Map<String, String> fields, {String label = ''}) =>
    CloudCredentials(fields: fields, savedAtMs: 1, label: label);

void main() {
  test('WebDAV PROPFIND 解析：跳自身、文件夹在前、自然排序', () async {
    final client = MockClient((req) async {
      expect(req.method, 'PROPFIND');
      expect(req.headers['Depth'], '1');
      expect(req.headers['Authorization'], startsWith('Basic '));
      return http.Response(
        '''<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">
<d:response><d:href>/dav/</d:href><d:propstat><d:prop><d:displayname>dav</d:displayname><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
<d:response><d:href>/dav/%E7%94%B5%E5%BD%B1/</d:href><d:propstat><d:prop><d:displayname>电影</d:displayname><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
<d:response><d:href>/dav/%E7%AC%AC10%E9%9B%86.mp4</d:href><d:propstat><d:prop><d:getcontentlength>100</d:getcontentlength></d:prop></d:propstat></d:response>
<d:response><d:href>/dav/%E7%AC%AC2%E9%9B%86.mp4</d:href><d:propstat><d:prop><d:getcontentlength>200</d:getcontentlength></d:prop></d:propstat></d:response>
</d:multistatus>''',
        207,
        headers: {'content-type': 'application/xml; charset=utf-8'},
      );
    });
    final provider = WebDavProvider();
    final c = creds({
      'url': 'https://dav.example.com/dav',
      'user': 'u',
      'pass': 'p',
    });
    final page = await provider.listFolder(client, c, '/', 1);
    expect(page.files.map((f) => f.name), ['电影', '第2集.mp4', '第10集.mp4']);
    expect(page.files.first.isFolder, isTrue);
    final link = await provider.directLink(client, c, page.files[1]);
    expect(link.url, contains('%E7%AC%AC2%E9%9B%86.mp4'));
    expect(link.headers['Authorization'], startsWith('Basic '));
  });

  test('Alist 令牌列目录与取直链', () async {
    final client = MockClient((req) async {
      expect(req.headers['Authorization'], 'tok123');
      final body = jsonDecode(req.body) as Map;
      if (req.url.path == '/api/fs/list') {
        expect(body['path'], '/影视');
        return http.Response(
          jsonEncode({
            'code': 200,
            'data': {
              'content': [
                {'name': 'a.mp4', 'size': 10, 'is_dir': false},
                {'name': '剧集', 'size': 0, 'is_dir': true},
              ],
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response(
        jsonEncode({
          'code': 200,
          'data': {'raw_url': 'https://cdn.example.com/a.mp4'},
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final provider = AlistProvider();
    final c = creds({
      'url': 'https://alist.example.com',
      'root': '/影视',
      'token': 'tok123',
    });
    final page = await provider.listFolder(client, c, '/', 1);
    expect(page.files.map((f) => f.name), ['剧集', 'a.mp4']);
    final link = await provider.directLink(client, c, page.files.last);
    expect(link.url, 'https://cdn.example.com/a.mp4');
  });

  test('Emby 登录信封、媒体库、海报与直链', () async {
    final client = MockClient((req) async {
      if (req.url.path.endsWith('/AuthenticateByName')) {
        expect(req.headers['X-Emby-Authorization'], contains('MediaBrowser'));
        return http.Response(
          jsonEncode({
            'AccessToken': 'at1',
            'User': {'Id': 'u1'},
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      expect(req.headers['X-Emby-Token'], 'at1');
      return http.Response(
        jsonEncode({
          'Items': [
            {
              'Id': 'm1',
              'Name': '电影一',
              'Type': 'Movie',
              'IsFolder': false,
              'RunTimeTicks': 36000000000,
              'ImageTags': {'Primary': 'x'},
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final provider = EmbyProvider();
    final c = creds({
      'url': 'https://emby.example.com:8096',
      'user': 'me',
      'pass': 'pw',
    });
    final page = await provider.listFolder(client, c, '/', 1);
    expect(page.files.single.name, '电影一');
    expect(page.files.single.durationSeconds, 3600);
    expect(
      page.files.single.thumbnailUrl,
      contains('/Items/m1/Images/Primary'),
    );
    final link = await provider.directLink(client, c, page.files.single);
    expect(link.url, contains('/emby/Videos/m1/stream'));
    expect(link.url, contains('api_key=at1'));
  });

  test('站表：停用不挂站、自定义名显示', () async {
    SharedPreferences.setMockInitialValues({});
    final store = CloudCredentialStore(await SharedPreferences.getInstance());
    await store.save(
      'emby',
      creds({'url': 'https://e.example.com', 'enabled': '1'}, label: '家里Emby'),
    );
    await store.save(
      'alist',
      creds({'url': 'https://a.example.com', 'enabled': '0'}),
    );
    final entries = CloudDriveStations.entriesFor(store);
    expect(entries.map((e) => e.id), ['cloud:emby']);
    expect(entries.single.name, '家里Emby');
  });

  testWidgets('sheet：类型选择/高级项/测试/保存', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = CloudCredentialStore(await SharedPreferences.getInstance());
    final client = MockClient(
      (req) async => http.Response(
        jsonEncode({
          'code': 200,
          'data': {'content': []},
        }),
        200,
      ),
    );
    SelfHostedSheetResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () async {
                result = await showSelfHostedSheet(
                  context,
                  initialType: SelfHostedType.alist,
                  client: client,
                  store: store,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('添加自建网盘'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('selfhosted_type_webdav')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('selfhosted_type_emby')), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextField, '服务器地址'),
      'https://alist.example.com',
    );
    await tester.tap(find.text('高级项'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '根目录'), findsOneWidget);
    expect(find.widgetWithText(TextField, '令牌'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('selfhosted_test')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('selfhosted_test')));
    await tester.pumpAndSettle();
    expect(find.textContaining('连接成功'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('selfhosted_save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('selfhosted_save')));
    await tester.pumpAndSettle();
    expect(result?.providerId, 'alist');
    expect(result?.credentials.fields['url'], 'https://alist.example.com');
  });
}
